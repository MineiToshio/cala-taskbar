import AppKit
import Combine
import Foundation
import Network
import Security
import os

/// Latency instrumentation for the mail module: log lines only (prefix "mail-timing"), never credentials, addresses,
/// subjects or bodies. Durations are monotonic milliseconds; `op=` ties the lines of one operation together.
enum MailTiming {
    private static let counters = OSAllocatedUnfairLock(initialState: (ids: 0, webViews: 0))

    static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
    static func ms(since start: UInt64) -> Int { Int((now() &- start) / 1_000_000) }
    static func ms(from start: UInt64, to end: UInt64) -> Int { Int((end &- start) / 1_000_000) }
    static func nextID() -> Int { counters.withLock { $0.ids += 1; return $0.ids } }
    /// True only for the first web view created in this process.
    static func claimFirstWebView() -> Bool { counters.withLock { $0.webViews += 1; return $0.webViews == 1 } }
    static func line(_ text: String) { log("mail-timing " + text) }

    /// Operation identity carried through the queue.
    struct Op {
        let id: Int
        let kind: String
        let tapped: UInt64
        var enqueued: UInt64 = 0
    }

    /// The command verb only (never arguments such as mailbox names or credentials).
    static func verb(_ command: String) -> String {
        let words = command.split(separator: " ", maxSplits: 2).map(String.init)
        guard let first = words.first?.uppercased() else { return "?" }
        let name = first == "UID" && words.count > 1 ? "UID " + words[1].uppercased() : first
        guard name.hasSuffix("FETCH") else { return name }
        if command.contains("RFC822.SIZE") && command.contains("BODYSTRUCTURE") { return name + " RFC822.SIZE+BODYSTRUCTURE" }
        if command.contains("BODYSTRUCTURE") { return name + " BODYSTRUCTURE" }
        if command.contains(".MIME]") { return name + " PARTS" }
        if command.hasSuffix("(UID FLAGS)") { return name + " FLAGS" }
        if command.contains("RFC822.SIZE") { return name + " RFC822.SIZE" }
        if command.contains("HEADER.FIELDS") { return name + " HEADER+TEXT" }
        if command.contains("BODY.PEEK[]") { return name + " BODY.PEEK[]" }
        if command.contains("BODY.PEEK[TEXT]") { return name + " BODY.PEEK[TEXT]" }
        if command.contains("BODY.PEEK[") { return name + " PART-PREVIEW" }
        return name
    }

    static func describe(_ error: Error) -> String {
        if error is CancellationError { return "cancelled" }
        if let error = error as? MailIMAPError { return "\(error)" }
        if let error = error as? MailFailure { return error.logCode }
        return "other"
    }
}

enum MailAccountStatus: Equatable {
    case connecting, connected, paused
    case authFailed(String)
    case blocked(String)
    case offline(String)
    case operationFailed(String)
}

/// What the flyout's inbox area shows when it has no rows to list. Keeping it here (not in the view) lets the checks pin
/// down that "still waiting / still loading" is never mistaken for "the inbox is empty".
enum MailInboxPhase: Equatable {
    case noAccounts, waitingForKeychainNotice, paused, loading, problem, empty, messages

    /// `synced` holds the accounts that completed at least one inbox sync since sync started.
    static func of(accounts: [String], status: [String: MailAccountStatus], synced: Set<String>,
                   hasMessages: Bool, awaitingKeychainNotice: Bool) -> Self {
        guard !accounts.isEmpty else { return .noAccounts }
        if hasMessages { return .messages }
        if accounts.contains(where: { status[$0]?.problem != nil }) { return .problem }
        if awaitingKeychainNotice { return .waitingForKeychainNotice }
        if accounts.allSatisfy(synced.contains) { return .empty }
        if accounts.contains(where: { status[$0] == .paused || status[$0] == nil }) { return .paused }
        return .loading
    }
}

extension MailAccountStatus {
    var problem: String? {
        switch self {
        case let .authFailed(message), let .blocked(message), let .offline(message), let .operationFailed(message): message
        default: nil
        }
    }
}

struct MailMessage: Identifiable, Equatable {
    let id: String
    let accountID: String
    let uid: UInt32
    let fromName: String
    let fromAddress: String
    let subject: String
    let snippet: String
    let date: Date
    var unread: Bool
    let gmailThreadID: UInt64?
    let gmailMessageID: UInt64?
    var uidValidity: UInt32? = nil
    /// A row belongs to the account that published it, even when a replacement uses the same address.
    var accountSession: UUID? = nil
}

/// A dismissible message about an action the server did not carry out (the list already shows the row again).
struct MailNotice: Identifiable, Equatable {
    let id: Int
    let accountID: String
    let text: String
}

/// Which accounts already have their password in the helper's own Keychain item (see MailCredentialStore). One
/// UserDefaults key per account holds the helper identity (its cdhash) that made that item; it is written only after
/// the item was written or read back, so a missing or different value means macOS may still show its windows for that
/// account: up to two (one for the old item's access list, one for its partition) the first time.
struct MailKeychainGate {
    static let keyPrefix = "mailKeychainMigrated."
    let identity: String
    let defaults: UserDefaults
    /// Reads a Keychain item's access list (never its password; see MailKeychainAccess). nil: no prediction, every
    /// account not moved yet is announced as two windows.
    let inspect: ((String) -> MailItemAccess?)?

    init(identity: String = MailKeychain.helperIdentity ?? "helper-unknown", defaults: UserDefaults = .standard,
         inspect: ((String) -> MailItemAccess?)? = nil) {
        self.identity = identity
        self.defaults = defaults
        self.inspect = inspect
    }

    static func live() -> MailKeychainGate {
        let hashes = MailKeychainAccess.helperCDHashes()
        return MailKeychainGate(inspect: { MailKeychainAccess.inspect(account: $0, helperCDHashes: hashes) })
    }

    func isMigrated(_ id: String) -> Bool { defaults.string(forKey: Self.keyPrefix + id) == identity }
    func markMigrated(_ id: String) { if !isMigrated(id) { defaults.set(identity, forKey: Self.keyPrefix + id) } }
    func clearMigrated(_ id: String) { defaults.removeObject(forKey: Self.keyPrefix + id) }

    /// How many macOS windows to announce before reading `ids`: up to two per account not moved yet.
    func expectedPrompts(for ids: [String]) -> Int { 2 * ids.filter { !isMigrated($0) }.count }

    /// Windows one item will make macOS show: one for an access list that does not trust the helper, one for a
    /// partition list without it. nil: cannot tell (part unknown and nothing known to be missing).
    static func windows(for access: MailItemAccess) -> Int? {
        let parts = [access.aclTrustsHelper, access.partitionTrustsHelper]
        if parts.allSatisfy({ $0 == true }) { return 0 }
        if parts.contains(false) { return parts.filter { $0 != true }.count }
        return nil
    }

    /// Windows reading this account will show (pure, pinned by the checks). `own` and `old` are the helper's item
    /// and the pre-helper item; nil when they could not be inspected. nil result: unknown.
    static func expectedWindows(migrated: Bool, own: MailItemAccess?, old: MailItemAccess?) -> Int? {
        if migrated { return 0 }
        guard let own else { return nil }
        if own.exists { return windows(for: own) }   // the read uses the helper's item
        guard let old else { return nil }
        return old.exists ? windows(for: old) : 0
    }

    /// What to do before sync: `windows` to announce now (blocking explanation) and accounts whose first read is
    /// watched instead (the explanation appears only if that read is still waiting after a second: a window is up).
    struct Plan: Equatable { var windows: Int; var watch: [String] }

    func plan(for ids: [String]) -> Plan {
        var plan = Plan(windows: 0, watch: [])
        for id in ids where !isMigrated(id) {
            guard let inspect else { plan.windows += 2; continue }
            let own = inspect(MailCredentialStore.ownAccount(id))
            let old = own?.exists == false ? inspect(id) : nil
            switch Self.expectedWindows(migrated: false, own: own, old: old) {
            case let n? where n > 0: plan.windows += n
            default: plan.watch.append(id) // predicted silent, or unknown: watch the read as a backstop
            }
        }
        return plan
    }
}

/// Where an account's app password lives. Items saved before the Keychain helper (account = the email) trust only the
/// old Cala build that made them, and the helper can neither delete them (errSecInvalidOwnerEdit) nor change who they
/// trust. So the helper keeps its own item per account (account "v2:<email>", same service) and reads only that once
/// it exists. The old item is read at most until the copy succeeds and is never deleted (macOS refuses), so a failed
/// copy can never lose the password.
struct MailCredentialStore: @unchecked Sendable {
    /// Result of reading the helper's own item.
    enum OwnItem: Equatable { case found, missing, denied, broken, refused }
    /// What happens next (pure, pinned by the checks).
    enum Next: Equatable { case use, readOldThenCopy, readOldOnly, forgetAndExplain, fail }

    /// `migrated`: this account's password was already copied into the helper's item (MailKeychainGate). Once it was,
    /// the old item is never read again.
    static func next(after own: OwnItem, migrated: Bool) -> Next {
        switch own {
        case .found: return .use
        case .missing: return migrated ? .forgetAndExplain : .readOldThenCopy // the copy vanished: explain first
        case .denied, .refused: return .fail       // the person said no, or the helper refused this Cala (77/78)
        case .broken: return migrated ? .fail : .readOldOnly // keep mail working from the old item, copy nothing
        }
    }

    static let reservedPrefix = "v2:"
    static func ownAccount(_ id: String) -> String { reservedPrefix + id }
    /// Account ids that would collide with the helper's own items.
    static func isReserved(_ id: String) -> Bool { id.lowercased().hasPrefix(reservedPrefix) }

    /// Per-account generation, bumped by every write: a copy captured before a write (or removal) must not land after
    /// it. `state` also makes "compare, then copy" atomic with respect to writes.
    final class Generations: @unchecked Sendable {
        private var values: [String: UInt64] = [:]
        let state = NSLock()
        /// One account's old-item read and copy at a time, so macOS windows for several accounts do not stack.
        let migration = NSLock()
        func current(_ id: String) -> UInt64 { state.lock(); defer { state.unlock() }; return values[id, default: 0] }
        /// Caller holds `state`.
        func bumpLocked(_ id: String) { values[id, default: 0] &+= 1 }
        func valueLocked(_ id: String) -> UInt64 { values[id, default: 0] }
    }

    let get: (String) throws -> String?
    let set: (String?, String) throws -> Void
    let gate: MailKeychainGate
    let generations: Generations
    /// Test hook: runs after the old item was read, before the copy (simulates a slow macOS dialog).
    var afterOldRead: ((String) -> Void)?

    init(get: @escaping (String) throws -> String?, set: @escaping (String?, String) throws -> Void,
         gate: MailKeychainGate, generations: Generations = Generations(), afterOldRead: ((String) -> Void)? = nil) {
        self.get = get
        self.set = set
        self.gate = gate
        self.generations = generations
        self.afterOldRead = afterOldRead
    }

    static func live() -> MailCredentialStore {
        MailCredentialStore(get: { try MailKeychain.password(for: $0) }, set: { try MailKeychain.set($0, for: $1) },
                            gate: MailKeychainGate.live())
    }

    func read(_ id: String) throws -> String? {
        // Before anything else: a write that lands while this read waits (for the helper or for another account's
        // migration) must make the copy below stale.
        let generation = generations.current(id)
        var own: OwnItem
        var value: String?
        var failure: Error?
        do {
            value = try get(Self.ownAccount(id))
            own = value == nil ? .missing : .found
        } catch let error as MailFailure where error == .keychainRestart || error == .updateRestart || error == .keychainUnverified {
            own = .refused
            failure = error
        } catch let error as MailFailure where error == .keychainDenied {
            own = .denied
            failure = error
        } catch {
            own = .broken
            failure = error
        }
        let next = Self.next(after: own, migrated: gate.isMigrated(id))
        switch next {
        case .use:
            gate.markMigrated(id)
            return value
        case .fail:
            throw failure ?? MailFailure.keychain
        case .forgetAndExplain:
            // Settings or another read can save the item between the two checks above: look again before forgetting it.
            if let saved = try get(Self.ownAccount(id)) { return saved }
            let changed = generations.state.withLock {
                guard generations.valueLocked(id) == generation else { return true }
                gate.clearMigrated(id)
                return false
            }
            if changed { return try get(Self.ownAccount(id)) }
            log("mail: the helper's own Keychain item is gone; explaining before reading the old one")
            throw MailFailure.keychainNeedsNotice
        case .readOldOnly:
            log("mail: the helper's own Keychain item could not be read (\(MailFailure.from(failure ?? MailFailure.keychain).logCode)); using the old one")
            return try get(id)
        case .readOldThenCopy:
            generations.migration.lock()
            defer { generations.migration.unlock() }
            // Settings saved or removed this account while we waited, or sync was cancelled: the helper's own item is
            // now the answer, without touching (or asking about) the old one.
            if generations.current(id) != generation || Task.isCancelled { return try get(Self.ownAccount(id)) }
            guard let old = try get(id) else { return nil }
            afterOldRead?(id)
            generations.state.lock()
            defer { generations.state.unlock() }
            // Settings wrote or removed this account while macOS was asking: its value wins, copy nothing.
            guard generations.valueLocked(id) == generation, !Task.isCancelled else {
                log("mail: app password changed while copying; keeping the newer one")
                return old
            }
            do {
                try set(old, Self.ownAccount(id))
                gate.markMigrated(id)
                log("mail: app password copied into the helper's own Keychain item")
            } catch {
                log("mail: copying the app password into the helper's item failed (\(MailFailure.from(error).logCode)); will retry")
            }
            return old
        }
    }

    /// The helper's own item only, for rollback in Settings: never touches (or prompts for) the old item.
    func readOwn(_ id: String) throws -> String? { try get(Self.ownAccount(id)) }

    /// New and changed passwords go to the helper's own item only; removing deletes that item (the old one stays).
    func write(_ password: String?, _ id: String) throws {
        generations.state.lock()
        defer { generations.state.unlock() }
        generations.bumpLocked(id)
        try set(password, Self.ownAccount(id))
        if password != nil { gate.markMigrated(id) } else { gate.clearMigrated(id) }
    }
}

@MainActor
final class MailService: ObservableObject {
    static let shared = MailService()

    @Published private(set) var accounts: [MailAccount]
    @Published private(set) var status: [String: MailAccountStatus]
    @Published private(set) var messages: [MailMessage] = []
    @Published private(set) var unreadCount = 0
    /// Accounts whose inbox has been read at least once since sync started (an empty list is then really empty).
    @Published private(set) var syncedAccounts: Set<String> = []
    /// True while sync waits for the person to read the Keychain explanation after an update. Nothing is fetched
    /// until then, so the flyout must say so instead of showing an empty inbox.
    @Published private(set) var awaitingKeychainNotice = false
    /// Actions the server refused or could not confirm, newest last (see dismissNotice).
    @Published private(set) var notices: [MailNotice] = []
    /// Attachment lists of opened (or prefetched) messages, by message id.
    @Published private(set) var attachmentLists: [String: [MailAttachment]] = [:]
    /// Download state of attachments the person clicked, by attachmentKey(_:_:).
    @Published private(set) var attachmentStates: [String: MailAttachmentState] = [:]
    /// Accounts loading an older page right now.
    @Published private(set) var olderLoading: Set<String> = []
    /// Accounts with no older messages left to load (this epoch).
    @Published private(set) var olderExhausted: Set<String> = []
    /// Accounts whose last load-older attempt failed (offline, say): the list shows a retry; reconnecting retries.
    @Published private(set) var olderFailed: Set<String> = []
    /// Accounts that reached `olderLimit` loaded rows: the list says to open the web inbox for older mail.
    @Published private(set) var olderCapped: Set<String> = []

    private enum Operation {
        case content(MailMessage)
        case markRead(MailMessage)
        case markUnread(MailMessage)
        /// Every unseen message up to `through` (the newest UID shown when it was tapped), in UIDVALIDITY `validity`.
        case markAllRead(through: UInt32, validity: UInt32)
        case archive(MailMessage)
        case trash(MailMessage)
        /// A move whose answer was lost with the connection: read-only check whether the message is still in the inbox.
        /// `copied`: a UIDPLUS move had copied the message already (the check also asks for FLAGS). `recheck`: the
        /// answer was lost to a timeout, so the server may still finish it; a "still there" is checked once more later.
        case verifyMove(MailMessage, toTrash: Bool, copied: Bool, recheck: Bool)
        /// A UIDPLUS move flagged the original \Deleted but its UID EXPUNGE was refused: take the flag off again.
        case clearDeleted(MailMessage)
        /// An attachment the person clicked (BODY.PEEK[section]); `cancel` ends the wait without closing the connection
        /// (its late reply is skipped), `progress` hears how many bytes arrived.
        case attachment(MailMessage, MailAttachment, MailCancelFlag, progress: @Sendable (Int) -> Void)
        /// One 1 MB chunk of a large attachment, from `offset` of its encoded bytes (other work runs between chunks).
        case attachmentChunk(MailMessage, MailAttachment, offset: Int)
        /// The attachment list of a message whose body was cached before lists were kept.
        case structure(MailMessage)
        /// Current flags of rows loaded from older pages (ghosts deleted elsewhere go, \Seen is refreshed).
        case olderFlags(account: String, [MailMessage])
        /// Selected rows of one account, moved with one UID set.
        case moveMany([MailMessage], toTrash: Bool)
        /// Selected rows of one account, \Seen added (`seen`) or removed with one UID set.
        case flagMany([MailMessage], seen: Bool)
        /// The bulk counterparts of verifyMove and clearDeleted.
        /// `refused`: the server answered NO to a bulk MOVE, which may still have moved part of the set (RFC 6851 §3.3).
        case verifyMany([MailMessage], toTrash: Bool, copied: Bool, recheck: Bool, refused: Bool)
        case clearDeletedMany([MailMessage])
        /// The next page of older messages below UID `below` (and above `above`: 0 for paging, the newest older row to
        /// fill a gap the inbox window left when it moved up).
        case loadOlder(account: String, below: UInt32, above: UInt32, candidates: [UInt32]?)

        var kind: String {
            switch self {
            case .content: "open"
            case .markRead: "mark-read"
            case .markUnread: "mark-unread"
            case .markAllRead: "mark-all-read"
            case .archive: "archive"
            case .trash: "trash"
            case .verifyMove: "verify-move"
            case .clearDeleted: "clear-deleted"
            case .attachment: "attachment"
            case .attachmentChunk: "attachment-chunk"
            case .structure: "structure"
            case .olderFlags: "older-flags"
            case let .moveMany(_, toTrash): toTrash ? "trash-many" : "archive-many"
            case let .flagMany(_, seen): seen ? "mark-read-many" : "mark-unread-many"
            case .verifyMany: "verify-move-many"
            case .clearDeletedMany: "clear-deleted-many"
            case .loadOlder: "load-older"
            }
        }

        /// Something the person is looking at and waiting for: goes ahead of actions, and syncs step aside for it.
        var isContent: Bool {
            switch self {
            case let .loadOlder(_, _, above, _): above == 0   // paging the person scrolled to; gap fills are background
            case .content, .structure: true
            default: false
            }
        }
        /// Touches messages outside the snapshot: the inbox is read again before anything else is sent.
        var isBulk: Bool { if case .markAllRead = self { return true }; return false }
        /// Sending it twice leaves the server as sending it once, so a lost answer is answered by sending it again.
        /// Never true for MOVE/COPY (a second copy).
        var isRepeatable: Bool {
            switch self {
            case .archive, .trash, .moveMany: false
            default: true
            }
        }
        /// Hides a row until the server confirms; such an action never waits for a connection indefinitely.
        var hidesRow: Bool {
            switch self {
            case .archive, .trash, .verifyMove, .moveMany, .verifyMany: true
            default: false
            }
        }
        /// Sent by Cala itself to settle an earlier action: goes ahead of the person's queued actions.
        var isRepair: Bool {
            switch self {
            case .verifyMove, .clearDeleted, .verifyMany, .clearDeletedMany: true
            default: false
            }
        }

        var message: MailMessage? {
            switch self {
            case let .content(message), let .markRead(message), let .markUnread(message), let .archive(message),
                 let .trash(message), let .verifyMove(message, _, _, _), let .clearDeleted(message),
                 let .attachment(message, _, _, _), let .attachmentChunk(message, _, _), let .structure(message): message
            case .markAllRead, .moveMany, .flagMany, .verifyMany, .clearDeletedMany, .loadOlder, .olderFlags: nil
            }
        }

        /// The cancel button of an attachment download.
        var cancelFlag: MailCancelFlag? {
            if case let .attachment(_, _, flag, _) = self { return flag }
            return nil
        }

        /// Background work that waits behind everything the person did (attachment downloads, older-page flag refresh).
        var isBackground: Bool {
            switch self {
            case .attachment, .attachmentChunk, .olderFlags: true
            case let .loadOlder(_, _, above, _): above > 0
            default: false
            }
        }

        /// How many messages a bulk action names (1 otherwise).
        var count: Int {
            switch self {
            case let .moveMany(messages, _), let .flagMany(messages, _), let .verifyMany(messages, _, _, _, _),
                 let .clearDeletedMany(messages): messages.count
            default: 1
            }
        }

        enum Outcome {
            case content(MailContent, [MailAttachment])
            case done
            /// verifyMove: where the lost move left the message.
            case moveState(MailIMAP.MoveCheck)
            /// verifyMany: the same per UID.
            case moveStates([UInt32: MailIMAP.MoveCheck])
            case data(Data)
            case attachments([MailAttachment])
            case flags([UInt32: Set<String>])
            case older([MailMessage], remaining: [UInt32])
        }

        func perform(on connection: MailIMAP) async throws -> Outcome {
            switch self {
            case let .content(message):
                let (content, attachments) = try await connection.contentWithAttachments(of: message)
                return .content(content, attachments)
            case let .markRead(message): try await connection.markRead(message)
            case let .markUnread(message): try await connection.markUnread(message)
            case let .markAllRead(through, validity): try await connection.markAllRead(through: through, validity: validity)
            case let .archive(message): try await connection.archive(message)
            case let .trash(message): try await connection.trash(message)
            case let .verifyMove(message, _, copied, _):
                return .moveState(try await connection.moveState(of: message, withFlags: copied))
            case let .clearDeleted(message): try await connection.clearDeleted(message)
            case let .attachment(message, part, cancel, progress):
                return .data(try await connection.attachmentData(of: message, part: part, shouldCancel: { cancel.isCancelled },
                                                                 progress: progress))
            case let .attachmentChunk(message, part, offset):
                return .data(try await connection.attachmentChunk(of: message, part: part, offset: offset))
            case let .structure(message): return .attachments(try await connection.attachmentList(of: message))
            case let .olderFlags(_, messages): return .flags(try await connection.flags(of: messages))
            case let .moveMany(messages, toTrash):
                if toTrash { try await connection.trash(messages) } else { try await connection.archive(messages) }
            case let .flagMany(messages, seen): try await connection.setSeen(messages, seen: seen)
            case let .verifyMany(messages, _, _, _, _): return .moveStates(try await connection.moveStates(of: messages))
            case let .clearDeletedMany(messages): try await connection.clearDeleted(messages)
            case let .loadOlder(account, below, above, candidates):
                let page = try await connection.olderMessages(accountID: account, below: below, above: above, candidates: candidates)
                return .older(page.messages, remaining: page.remaining)
            }
            return .done
        }

        private var toTrash: Bool {
            switch self {
            case .trash: true
            case let .verifyMove(_, toTrash, _, _): toTrash
            case let .moveMany(_, toTrash), let .verifyMany(_, toTrash, _, _, _): toTrash
            default: false
            }
        }

        private var many: Bool { count > 1 }

        /// What the person reads when the server refused it (the row is already back).
        func refusal(_ error: MailFailure) -> String {
            let what: String
            switch self {
            case .content, .loadOlder, .structure, .olderFlags: return error.localizedDescription
            case .attachment, .attachmentChunk:
                what = tx("Couldn’t download the attachment.", "No se pudo descargar el adjunto.")
            case .trash:
                what = tx("Couldn’t move the message to the trash, so it’s back in the list.",
                          "No se pudo mover el mensaje a la papelera, así que volvió a la lista.")
            case .archive:
                what = tx("Couldn’t archive the message, so it’s back in the list.",
                          "No se pudo archivar el mensaje, así que volvió a la lista.")
            case let .moveMany(messages, toTrash):
                what = toTrash
                    ? tx("Couldn’t move the \(messages.count) messages to the trash, so they’re back in the list.",
                         "No se pudieron mover los \(messages.count) mensajes a la papelera, así que volvieron a la lista.")
                    : tx("Couldn’t archive the \(messages.count) messages, so they’re back in the list.",
                         "No se pudieron archivar los \(messages.count) mensajes, así que volvieron a la lista.")
            case let .flagMany(messages, seen):
                what = seen
                    ? tx("Couldn’t mark the \(messages.count) messages as read.", "No se pudieron marcar los \(messages.count) mensajes como leídos.")
                    : tx("Couldn’t mark the \(messages.count) messages as unread.", "No se pudieron marcar los \(messages.count) mensajes como no leídos.")
            case .markRead: what = tx("Couldn’t mark the message as read.", "No se pudo marcar el mensaje como leído.")
            case .markUnread: what = tx("Couldn’t mark the message as unread.", "No se pudo marcar el mensaje como no leído.")
            case .markAllRead:
                what = tx("Couldn’t mark all messages as read.", "No se pudieron marcar todos los mensajes como leídos.")
            case .verifyMove, .verifyMany: return unconfirmed
            case .clearDeleted, .clearDeletedMany:
                what = many ? tx("Couldn’t restore the messages in Inbox.", "No se pudieron restaurar los mensajes en Recibidos.")
                    : tx("Couldn’t restore the message in Inbox.", "No se pudo restaurar el mensaje en Recibidos.")
            }
            return what + " " + error.localizedDescription
        }

        /// The connection dropped after a move was sent and Cala could not find out whether it happened.
        var unconfirmed: String {
            if many {
                return toTrash
                    ? tx("The connection dropped before the server confirmed deleting \(count) messages. Check the inbox before trying again.",
                         "Se cortó la conexión antes de que el servidor confirmara la eliminación de \(count) mensajes. Revisa Recibidos antes de volver a intentarlo.")
                    : tx("The connection dropped before the server confirmed archiving \(count) messages. Check the inbox before trying again.",
                         "Se cortó la conexión antes de que el servidor confirmara el archivado de \(count) mensajes. Revisa Recibidos antes de volver a intentarlo.")
            }
            if toTrash {
                return tx("The connection dropped before the server confirmed the delete. Check the inbox before trying again.",
                          "Se cortó la conexión antes de que el servidor confirmara la eliminación. Revisa Recibidos antes de volver a intentarlo.")
            }
            return tx("The connection dropped before the server confirmed the archive. Check the inbox before trying again.",
                      "Se cortó la conexión antes de que el servidor confirmara el archivado. Revisa Recibidos antes de volver a intentarlo.")
        }

        /// After reconnecting, the message was still in the inbox: the lost move did not happen.
        var notDone: String { notDone(count: 1) }

        func notDone(count: Int) -> String {
            if count > 1 {
                return toTrash
                    ? tx("The connection dropped and \(count) messages weren’t moved to the trash. They’re still in Inbox.",
                         "Se cortó la conexión y \(count) mensajes no se movieron a la papelera. Siguen en Recibidos.")
                    : tx("The connection dropped and \(count) messages weren’t archived. They’re still in Inbox.",
                         "Se cortó la conexión y \(count) mensajes no se archivaron. Siguen en Recibidos.")
            }
            if toTrash {
                return tx("The connection dropped and the message wasn’t moved to the trash. It’s still in Inbox.",
                          "Se cortó la conexión y el mensaje no se movió a la papelera. Sigue en Recibidos.")
            }
            return tx("The connection dropped and the message wasn’t archived. It’s still in Inbox.",
                      "Se cortó la conexión y el mensaje no se archivó. Sigue en Recibidos.")
        }

        /// No connection for a while: the action was dropped rather than run later behind the person's back.
        var offline: String {
            if many {
                return toTrash
                    ? tx("No connection: the \(count) messages weren’t moved to the trash. They’re still in Inbox.",
                         "Sin conexión: los \(count) mensajes no se movieron a la papelera. Siguen en Recibidos.")
                    : tx("No connection: the \(count) messages weren’t archived. They’re still in Inbox.",
                         "Sin conexión: los \(count) mensajes no se archivaron. Siguen en Recibidos.")
            }
            if toTrash {
                return tx("No connection: the message wasn’t moved to the trash. It’s still in Inbox.",
                          "Sin conexión: el mensaje no se movió a la papelera. Sigue en Recibidos.")
            }
            return tx("No connection: the message wasn’t archived. It’s still in Inbox.",
                      "Sin conexión: el mensaje no se archivó. Sigue en Recibidos.")
        }

        /// A UIDPLUS move got as far as copying: the copy exists, the original stays in the inbox.
        var halfMoved: String { halfMoved(count: count) }

        func halfMoved(count: Int) -> String {
            if count > 1 {
                return toTrash
                    ? tx("Copies of \(count) messages went to the trash, but the originals couldn’t be removed from Inbox.",
                         "Se copiaron \(count) mensajes a la papelera, pero los originales no se pudieron quitar de Recibidos.")
                    : tx("Copies of \(count) messages were archived, but the originals couldn’t be removed from Inbox.",
                         "Se archivaron copias de \(count) mensajes, pero los originales no se pudieron quitar de Recibidos.")
            }
            if toTrash {
                return tx("A copy went to the trash, but the original couldn’t be removed from Inbox.",
                          "Se copió a la papelera, pero el original no se pudo quitar de Recibidos.")
            }
            return tx("A copy was archived, but the original couldn’t be removed from Inbox.",
                      "Se archivó una copia, pero el original no se pudo quitar de Recibidos.")
        }
    }

    /// Actions dropped because the account stopped syncing (signed out, turned off, Mail stopped).
    private static let stoppedNotice = tx("Mail stopped before your last changes reached the server, so they weren’t made. The inbox is unchanged.",
                                          "El correo se detuvo antes de que tus últimos cambios llegaran al servidor, así que no se hicieron. Recibidos no cambió.")

    private struct PendingOperation {
        let id: UUID
        let operation: Operation
        /// The caller waiting for the answer (opens, attachment downloads); nil for actions.
        let contentResult: CheckedContinuation<Operation.Outcome, Error>?
        var timing: MailTiming.Op
        /// The overlay entry that shows this action in the list before the server answers.
        var effect: Int?
        var attempts = 0
    }

    private final class AccountRun {
        var worker: Task<Void, Never>?
        var retryDelay: Task<Void, Never>?
        var connection: MailIMAP?
        /// Content first, then Cala's own repairs, then the person's actions in the order they were made.
        var pending: [PendingOperation] = [] {
            didSet {
                let content = pending.filter(\.operation.isContent).count
                signal.update(content: content, actions: pending.count - content)
            }
        }
        let signal = MailQueueSignal()
        var inFlight: UUID?
        var delayedMoveChecks: [Int: Operation] = [:]
        /// What interrupted the connection's wait since it last looked (see wake): "operation", "refresh".
        var wakeCauses: Set<String> = []
        /// Signed in and synced: actions sent now reach the server promptly.
        var live = false
    }

    private struct DeferredRead {
        let message: MailMessage
        let effect: Int
    }

    private(set) var accountsLoadFailed = false
    private var running = false
    private var runs: [String: AccountRun] = [:]
    private var accountSessions: [String: UUID] = [:]
    private var snapshots: [String: MailInboxSnapshot] = [:] { didSet { loadedCache.removeAll() } }
    private var unreadByAccount: [String: Int] = [:]
    /// Pending actions drawn over each account's snapshot (see MailOverlay).
    private var overlays: [String: MailOverlay] = [:]
    /// Number of the latest sync started per account (MailOverlay's reconciliation clock).
    private var syncStarted: [String: Int] = [:]
    /// Rows read before, per account, so syncs only download what is new.
    private var known: [String: MailKnownMessages] = [:]
    /// Opened unread messages whose STORE \Seen waits for the body (see open).
    private var deferredReads: [String: DeferredRead] = [:]
    private var nextEffect = 0
    private var nextNotice = 0
    private let bodyCache: MailBodyCache?
    /// Disk writes and purges of the body cache, in order, off the main thread.
    private let cacheQueue = DispatchQueue(label: "Cala.MailBodyCache", qos: .utility)
    /// Messages prefetch looked at and left out (too big, unknown structure, failed): not tried again in this process.
    private var prefetchSkipped: Set<String> = []
    /// Older pages loaded while scrolling, per account, for this session (newest first). Kept outside the snapshot.
    private var older: [String: [MailMessage]] = [:] { didSet { loadedCache.removeAll() } }
    /// loadedRows per account and their ids, rebuilt only after snapshots or older pages change.
    private var loadedCache: [String: (rows: [MailMessage], ids: Set<String>)] = [:]
    /// Older rows kept per account at most (the oldest go first; paging starts over below the kept ones).
    static var olderLimit = 500
    /// Accounts filling the gap between the window and the older pages right now.
    private var olderFilling: Set<String> = []
    private var inboxGeneration: [String: Int] = [:]
    /// The last gap range searched successfully per account (newest older UID, lowest window UID).
    private var gapSearched: [String: (above: UInt32, below: UInt32)] = [:]
    /// Overlay entries pruned recently, re-applied to older rows that arrive afterwards (a page fetched while the
    /// server was confirming).
    private var prunedLog: [String: [(number: Int, effect: MailOverlay.Effect)]] = [:]
    private var lastPruned = 0
    /// Older UIDs found by the first UID SEARCH and not loaded yet, per account.
    private var olderCandidates: [String: [UInt32]] = [:]
    /// Attachment bytes downloaded this session (memory only), newest last, by attachmentKey.
    private var attachmentBytes: [String: Data] = [:]
    private var attachmentOrder: [String] = []
    /// Running downloads; a chunk's answer counts only while its download is still the current one for that key.
    private final class Download {
        let message: MailMessage
        let part: MailAttachment
        let cancel = MailCancelFlag()
        /// Encoded bytes so far (chunked downloads only).
        var encoded = Data()
        init(message: MailMessage, part: MailAttachment) { self.message = message; self.part = part }
    }
    private var downloads: [String: Download] = [:]
    static let attachmentMemoryLimit = 150 * 1024 * 1024
    /// Reconnects as soon as the network comes back instead of waiting out the retry delay.
    private var pathMonitor: NWPathMonitor?
    private var pathSatisfied = true
    /// Mail stopped while Cala keeps running: the cached bodies are deleted shortly after (cancelled by start()). At quit
    /// the process ends before it runs, so the cache survives a relaunch.
    private var pendingPurge: DispatchWorkItem?
    /// An action that hides a row is dropped (row back, notice) when it could not be sent for this long for lack of a
    /// connection.
    static var offlineGrace: Duration = .seconds(30)
    private var pendingSignIns: [String: MailIMAP] = [:]
    /// The first change owns the account until both the credential and the list have settled.
    private var credentialChanges: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var onCredentialsSettled: (() -> Void)?
    private var wakeObserver: NSObjectProtocol?
    private var observesWake = false
    private var runID: UUID?
    /// Only the shared service tracks the build (the checks inject their own credential closures and must not touch
    /// the user's defaults).
    private var keychainGate: MailKeychainGate?
    private var keychainPresenter: ((_ prompts: Int, _ proceed: @escaping @MainActor () -> Void) -> Void)?
    private var keychainDismiss: (() -> Void)?
    /// Accounts whose first credential read shows the explanation only if it is still waiting after a second.
    private var keychainWatch: Set<String> = []
    private var watchedReads: Set<String> = []
    private var watchNoticeShown = false
    private var accountsAwaitingNotice: Set<String> = []

    private let accountsURL: URL?
    private let makeConnection: (MailProvider) -> MailIMAP
    private let readCredential: @Sendable (String) throws -> String?
    private let writeCredential: @Sendable (String?, String) throws -> Void
    /// What Settings reads before changing a password, to roll back if saving the account list fails.
    private let readCurrentCredential: @Sendable (String) throws -> String?

    private convenience init() {
        let store = MailCredentialStore.live()
        self.init(accountsURL: AppPaths.supportDirectory.appendingPathComponent("mail-accounts.json"),
                  makeConnection: { MailIMAP(provider: $0) }, readCredential: { try store.read($0) },
                  writeCredential: { try store.write($0, $1) }, readCurrentCredential: { try store.readOwn($0) },
                  keychainGate: store.gate, bodyCache: MailBodyCache(directory: MailBodyCache.defaultDirectory()))
        observesWake = true
    }

    static func snapshot() -> MailService {
        MailService(snapshotAccount: MailAccount(id: "demo@example.com", label: tx("Example account", "Cuenta de ejemplo"),
                                                 colorIndex: 0, enabled: true))
    }

    private init(snapshotAccount: MailAccount) {
        accountsURL = nil
        makeConnection = { _ in preconditionFailure("Mail snapshots do not connect to servers") }
        readCredential = { _ in nil }
        writeCredential = { _, _ in throw MailFailure.accountsFile }
        readCurrentCredential = { _ in nil }
        bodyCache = nil
        accounts = [snapshotAccount]
        status = [snapshotAccount.id: .paused]
    }

    init(accountsURL: URL, makeConnection: @escaping (MailProvider) -> MailIMAP,
         readCredential: @escaping @Sendable (String) throws -> String?,
         writeCredential: @escaping @Sendable (String?, String) throws -> Void,
         readCurrentCredential: (@Sendable (String) throws -> String?)? = nil, keychainGate: MailKeychainGate? = nil,
         bodyCache: MailBodyCache? = nil) {
        self.keychainGate = keychainGate
        self.bodyCache = bodyCache
        self.accountsURL = accountsURL
        self.makeConnection = makeConnection
        self.readCredential = readCredential
        self.writeCredential = writeCredential
        self.readCurrentCredential = readCurrentCredential ?? readCredential
        var decoded: [MailAccount] = []
        do {
            decoded = try JSONDecoder().decode([MailAccount].self, from: Data(contentsOf: accountsURL))
        } catch CocoaError.fileReadNoSuchFile {
            // First launch.
        } catch {
            accountsLoadFailed = true
        }
        var seen: Set<String> = []
        let loaded = decoded.compactMap { account -> MailAccount? in
            let id = Self.normalize(account.id)
            if MailCredentialStore.isReserved(id) {
                log("mail: ignored a saved account whose id starts with \"\(MailCredentialStore.reservedPrefix)\" (reserved)")
                return nil
            }
            guard MailCredentialCheck.isEmail(id), seen.insert(id).inserted else { return nil }
            return MailAccount(id: id, label: account.label, colorIndex: Self.clampedColor(account.colorIndex),
                               enabled: account.enabled, provider: account.provider)
        }
        accounts = loaded
        status = Dictionary(uniqueKeysWithValues: loaded.map { ($0.id, .paused) })
    }

    func unread(for accountID: String) -> Int { unreadByAccount[Self.normalize(accountID)] ?? 0 }

    func start() {
        guard !running else { return }
        running = true
        let run = UUID()
        runID = run
        cancelPendingPurge()
        if let bodyCache {
            let keep = accounts.filter(\.enabled).map(\.id)
            cacheQueue.async { bodyCache.cleanUp(keeping: keep) }
        }
        if observesWake {
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in
                let satisfied = path.status == .satisfied
                Task { @MainActor in
                    guard let self, self.runID == run else { return }
                    self.networkChanged(satisfied: satisfied)
                }
            }
            monitor.start(queue: DispatchQueue(label: "Cala.MailPath", qos: .utility))
            pathMonitor = monitor
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.runID == run else { return }
                    self.refresh()
                }
            }
        }
        for account in accounts where account.enabled { launch(account.id) }
    }

    /// Starts syncing, but while any enabled account's password is not yet in the helper's own Keychain item first
    /// lets `present` explain the macOS windows that may appear (it receives how many, up to two per such account, and a
    /// closure to call once the person has read it). Nothing is read from the Keychain until then; when every enabled
    /// account was moved already, it starts at once. A copy that failed leaves the account unmoved, so the explanation
    /// comes back on the next launch.
    func start(explainingKeychain present: @escaping (_ prompts: Int, _ proceed: @escaping @MainActor () -> Void) -> Void,
               dismissing dismiss: (() -> Void)? = nil) {
        keychainPresenter = present
        keychainDismiss = dismiss
        guard !running, let keychainGate else { start(); return }
        let plan = keychainGate.plan(for: accounts.filter(\.enabled).map(\.id))
        keychainWatch = Set(plan.watch)
        guard plan.windows > 0 else { start(); return }
        awaitingKeychainNotice = true
        present(plan.windows) { [weak self] in self?.continueAfterKeychainNotice() }
    }

    /// A watched read began: if it has not finished a second later, macOS is most likely showing its window, so the
    /// explanation appears next to it (not blocking anything) and goes away when the read ends.
    private func beginCredentialRead(_ id: String) {
        guard keychainWatch.remove(id) != nil, keychainPresenter != nil else { return }
        watchedReads.insert(id)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, self.running, self.watchedReads.contains(id), !self.watchNoticeShown, !self.awaitingKeychainNotice,
                  let present = self.keychainPresenter else { return }
            self.watchNoticeShown = true
            log("mail: a Keychain read is waiting; explaining the macOS window")
            present(2 * self.watchedReads.count) {}
        }
    }

    private func endCredentialRead(_ id: String) {
        guard watchedReads.remove(id) != nil, watchedReads.isEmpty, watchNoticeShown else { return }
        watchNoticeShown = false
        keychainDismiss?()
    }

    /// Called when the explanation is dismissed, or from the flyout when the window went unnoticed behind others.
    func continueAfterKeychainNotice() {
        guard awaitingKeychainNotice else { return }
        awaitingKeychainNotice = false
        log("mail: Keychain explanation dismissed, starting sync")
        let waiting = accountsAwaitingNotice
        accountsAwaitingNotice.removeAll()
        keychainWatch.removeAll()
        watchedReads.removeAll()
        if watchNoticeShown { watchNoticeShown = false; keychainDismiss?() }
        guard running else { start(); return }
        for id in waiting where accounts.contains(where: { $0.id == id && $0.enabled }) { launch(id) }
    }

    /// A moved account lost its own Keychain item mid-run: its flag was cleared, so the next read goes to the old item
    /// and macOS will ask. Explain first (as at launch), then read again.
    private func explainKeychainAgain(for id: String) {
        accountsAwaitingNotice.insert(id)
        status[id] = .paused
        guard !awaitingKeychainNotice else { return }
        guard let present = keychainPresenter else {
            Task { @MainActor [weak self] in self?.continueWithoutNotice() }
            return
        }
        awaitingKeychainNotice = true
        present(2 * accountsAwaitingNotice.count) { [weak self] in self?.continueAfterKeychainNotice() }
    }

    private func continueWithoutNotice() {
        awaitingKeychainNotice = true
        continueAfterKeychainNotice()
    }

    /// `purgingCache`: Mail is being turned off while Cala keeps running, so cached bodies are deleted. At quit and for
    /// an update relaunch it is false and the cache survives.
    func stop(purgingCache: Bool = false) {
        runID = nil
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
        awaitingKeychainNotice = false
        accountsAwaitingNotice.removeAll()
        // A read still being watched must not bring the Keychain explanation back after sync stopped.
        keychainWatch.removeAll()
        watchedReads.removeAll()
        if watchNoticeShown { watchNoticeShown = false; keychainDismiss?() }
        pathMonitor?.cancel()
        pathMonitor = nil
        for connection in pendingSignIns.values { connection.close() }
        pendingSignIns.removeAll()
        guard running else { return }
        running = false
        releaseAttachments()
        attachmentLists.removeAll()
        let livePreview = MailAttachmentFiles.livePreviewFolder
        Task.detached(priority: .utility) { MailAttachmentFiles.sweepQuickLook(keeping: livePreview) }
        for id in Array(runs.keys) { endRun(id) }
        accountSessions.removeAll()
        snapshots.removeAll()
        overlays.removeAll()
        deferredReads.removeAll()
        for account in accounts {
            resetOlder(account.id)
            status[account.id] = .paused
        }
        publishInbox()
        if purgingCache { purgeCache() }
    }

    /// Deletes the cached bodies 3 s from now; a start in between cancels it. Turning the tray off calls it even when
    /// sync had already stopped because the Mail item is hidden (hiding it alone keeps the cache).
    /// The tray came back within the grace period: the cached bodies stay.
    func cancelPendingPurge() {
        pendingPurge?.cancel()
        pendingPurge = nil
    }

    func purgeCache() {
        guard let bodyCache else { return }
        pendingPurge?.cancel()
        let purge = DispatchWorkItem { bodyCache.purgeAll() }
        pendingPurge = purge
        cacheQueue.asyncAfter(deadline: .now() + 3, execute: purge)
    }

    /// The network came back: accounts waiting out a retry delay reconnect now.
    /// The network path changed (NWPathMonitor; callable directly for checks). Lost: no account counts as live, and
    /// queued deletes/archives come back at once with the "no connection" notice (later ones too, see enqueue). Back:
    /// accounts waiting out a retry delay reconnect now.
    func networkChanged(satisfied: Bool) {
        let was = pathSatisfied
        pathSatisfied = satisfied
        if !satisfied {
            guard was else { return }
            MailTiming.line("network-lost runs=\(runs.count)")
            for (id, run) in runs {
                run.live = false
                dropRowActions(in: run, id: id, reason: "no-network")
            }
            publishInbox()
            return
        }
        guard !was else { return }
        MailTiming.line("network-back runs=\(runs.count)")
        for run in runs.values where run.connection == nil || !run.live { run.retryDelay?.cancel() }
    }

    func refresh() {
        guard running else { return }
        refreshOlder()
        for account in accounts where account.enabled {
            if let run = runs[account.id] {
                wake(run, cause: "refresh")
            } else {
                launch(account.id)
            }
        }
    }

    func addAccount(email: String, label: String, appPassword: String, provider: MailProvider = .gmail) async throws {
        guard !accountsLoadFailed else { throw MailFailure.accountsFile }
        let id = Self.normalize(email)
        guard MailCredentialCheck.isEmail(id) else { throw MailFailure.invalidEmail }
        guard !MailCredentialStore.isReserved(id) else { throw MailFailure.reservedEmail }
        guard provider.looksLikeAppPassword(appPassword) else { throw MailFailure.invalidAppPassword }
        let password = provider.passwordForLogin(provider.normalizeAppPassword(appPassword))

        let connection = makeConnection(provider)
        pendingSignIns.updateValue(connection, forKey: id)?.close()
        defer {
            if pendingSignIns[id] === connection {
                pendingSignIns[id] = nil
                connection.close()
            }
        }
        do {
            try await withTaskCancellationHandler {
                try await connection.open(email: id, password: password)
            } onCancel: {
                connection.close()
            }
            try Task.checkCancellation()
        } catch {
            guard pendingSignIns[id] === connection else { throw MailFailure.cancelled }
            throw MailFailure.from(error)
        }
        guard pendingSignIns[id] === connection else { throw MailFailure.cancelled }

        pendingSignIns[id] = nil
        connection.close()
        await beginCredentialChange(id)
        defer { finishCredentialChange(id) }
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        var providerChanged = false
        try await changeCredential(for: id, to: password) { updated in
            if let index = updated.firstIndex(where: { $0.id == id }) {
                providerChanged = updated[index].provider != provider
                updated[index].provider = provider
                if !name.isEmpty { updated[index].label = name }
            } else {
                updated.append(MailAccount(id: id, label: name.isEmpty ? id : name,
                                           colorIndex: updated.count % 6, enabled: true, provider: provider))
            }
        }
        endRun(id)
        if providerChanged {
            snapshots[id] = nil
            forgetCachedBodies(of: id)
        }
        status[id] = .paused
        publishInbox()
        if running, accounts.contains(where: { $0.id == id && $0.enabled }) { launch(id) }
    }

    func updateAccount(_ account: MailAccount) {
        let id = Self.normalize(account.id)
        guard let index = accounts.firstIndex(where: { $0.id == id }) else { return }
        let previous = accounts[index]
        var updated = accounts
        updated[index] = MailAccount(id: id, label: account.label, colorIndex: Self.clampedColor(account.colorIndex),
                                     enabled: account.enabled, provider: previous.provider)
        do {
            try save(updated)
        } catch {
            status[id] = MailFailure.from(error).status
            return
        }
        accounts = updated
        if !account.enabled {
            pendingSignIns.removeValue(forKey: id)?.close()
            endRun(id)
            snapshots[id] = nil
            forgetCachedBodies(of: id)
            status[id] = .paused
            publishInbox()
        } else if !previous.enabled && running {
            launch(id)
        }
    }

    func removeAccount(_ id: String) async {
        let id = Self.normalize(id)
        pendingSignIns.removeValue(forKey: id)?.close()
        await beginCredentialChange(id)
        defer { finishCredentialChange(id) }
        guard accounts.contains(where: { $0.id == id }) else { return }
        do {
            try await changeCredential(for: id, to: nil) { $0.removeAll { $0.id == id } }
        } catch {
            status[id] = MailFailure.from(error).status
            return
        }
        endRun(id, removing: true)
        status[id] = nil
        snapshots[id] = nil
        forgetCachedBodies(of: id)
        publishInbox()
    }

    /// Uninstall: stops Mail, so nothing reads or copies a password again, and returns the removal of every account's
    /// password. It tries them all and throws when one may still be saved: a delete failed, the account list could not
    /// be read, or macOS keeps an entry from before the Keychain helper, which Cala cannot delete.
    func credentialRemovalForUninstall() -> @Sendable () throws -> Void {
        stop()
        let ids = accounts.map(\.id)
        let unreadable = accountsLoadFailed
        return { [writeCredential, keychainGate] in
            var failure: Error? = unreadable ? MailFailure.accountsFile : nil
            for id in ids {
                do { try writeCredential(nil, id) } catch { failure = error }
                if keychainGate?.inspect?(id)?.exists == true { failure = failure ?? MailFailure.keychain }
            }
            if let failure { throw failure }
        }
    }

    /// Account removed, disabled or moved to another provider: its cached bodies and known rows go.
    private func forgetCachedBodies(of id: String) {
        known[id] = nil
        accountSessions[id] = nil
        resetOlder(id)
        for key in downloads.keys where key.hasPrefix(id + "#") {
            downloads.removeValue(forKey: key)?.cancel.cancel()
            attachmentStates[key] = nil
        }
        for key in attachmentLists.keys where key.hasPrefix(id + "#") { attachmentLists[key] = nil }
        for key in attachmentBytes.keys where key.hasPrefix(id + "#") {
            attachmentBytes[key] = nil
            attachmentStates[key] = nil
        }
        attachmentOrder.removeAll { $0.hasPrefix(id + "#") }
        guard let bodyCache else { return }
        // From now on nothing of this account is kept or written, even by a write already queued.
        bodyCache.forget(account: id)
        cacheQueue.async { bodyCache.deleteFiles(account: id) }
    }

    func dismissNotice(_ id: Int) {
        notices.removeAll { $0.id == id }
    }

    /// `kind`: for the debug log only (the text never goes there).
    private func notify(_ accountID: String, _ text: String, kind: String = "other") {
        nextNotice += 1
        notices.append(MailNotice(id: nextNotice, accountID: accountID, text: text))
        if notices.count > 3 { notices.removeFirst(notices.count - 3) }
        MailTiming.line("notice kind=\(kind) acct=\(logName(accountID)) shown=\(notices.count)")
    }

    /// The body of a message already in memory, so the reader can show it in the first frame.
    func cachedContent(for message: MailMessage) -> MailContent? {
        guard isCurrent(message), let bodyCache, let key = MailBodyKey(currentValidity(for: message)) else { return nil }
        return bodyCache.memoryContent(for: key)
    }

    func body(of message: MailMessage) async throws -> String {
        try await content(of: message).text
    }

    func content(of message: MailMessage, timingID: Int = MailTiming.nextID(),
                 requestedAt: UInt64 = MailTiming.now()) async throws -> MailContent {
        let id = message.accountID
        guard accounts.contains(where: { $0.id == id && $0.enabled }), running else {
            throw MailFailure.unavailable
        }
        guard isCurrent(message) else { throw MailFailure.staleMessage }
        let generation = inboxGeneration[id]
        let message = currentValidity(for: message)
        let key = bodyCache == nil ? nil : MailBodyKey(message)
        if let bodyCache, let key {
            let lookup = MailTiming.now()
            var hit = bodyCache.memoryContent(for: key).map { (content: $0, source: MailBodyCache.Source.memory) }
            if hit == nil { hit = await Task.detached(priority: .userInitiated) { bodyCache.content(for: key) }.value }
            guard isCurrent(message) else { throw MailFailure.staleMessage }
            if let hit {
                MailTiming.line("cache-hit op=\(timingID) acct=\(logName(id)) source=\(hit.source.rawValue) lookup_ms=\(MailTiming.ms(since: lookup)) since_request_ms=\(MailTiming.ms(since: requestedAt))")
                if running, inboxGeneration[id] == generation, accounts.contains(where: { $0.id == id && $0.enabled }) {
                    if let attachments = bodyCache.memoryAttachments(for: key) {
                        attachmentLists[message.id] = attachments
                    } else {
                        // Cached before attachment lists were kept: unknown, so ask for the structure (no body bytes).
                        loadAttachmentList(message, content: hit.content, key: key)
                    }
                }
                flushDeferredRead(message.id)
                return hit.content
            }
            MailTiming.line("cache-miss op=\(timingID) acct=\(logName(id)) source=network lookup_ms=\(MailTiming.ms(since: lookup))")
        }
        guard accounts.contains(where: { $0.id == id && $0.enabled }), running else { throw MailFailure.unavailable }
        if runs[id] == nil { launch(id) }
        guard let run = runs[id] else { throw MailFailure.unavailable }

        do {
            let outcome = try await request(.content(message), run: run, id: id, timingID: timingID, requestedAt: requestedAt)
            guard case let .content(content, attachments) = outcome else { throw MailFailure.staleMessage }
            guard isCurrent(message) else { throw MailFailure.staleMessage }
            let accountActive = running && runs[id] === run && accounts.contains(where: { $0.id == id && $0.enabled })
            if accountActive, inboxGeneration[id] == generation { attachmentLists[message.id] = attachments }
            // Never a blank body (a later open fetches it again), never for an account that went away meanwhile.
            if let bodyCache, let key, !content.isBlank, accountActive {
                bodyCache.rememberInMemory(content, attachments: attachments, for: key)
                cacheQueue.async { bodyCache.store(content, attachments: attachments, for: key) }
                MailTiming.line("cache-store op=\(timingID) acct=\(logName(id)) bytes=\(MailBodyCache.size(of: content))")
            }
            flushDeferredRead(message.id)
            return content
        } catch {
            if isCurrent(message) { flushDeferredRead(message.id) }
            throw error
        }
    }

    private func loadAttachmentList(_ message: MailMessage, content: MailContent, key: MailBodyKey) {
        let id = message.accountID
        guard let bodyCache, running, accounts.contains(where: { $0.id == id && $0.enabled }) else { return }
        if runs[id] == nil { launch(id) }
        guard let run = runs[id] else { return }
        let generation = inboxGeneration[id]
        Task { @MainActor [weak self] in
            guard let self, self.inboxGeneration[id] == generation,
                  let outcome = try? await self.request(.structure(message), run: run, id: id),
                  case let .attachments(list) = outcome else { return }
            guard self.running, self.runs[id] === run, self.accounts.contains(where: { $0.id == id && $0.enabled }) else { return }
            if self.inboxGeneration[id] == generation { self.attachmentLists[message.id] = list }
            bodyCache.rememberInMemory(content, attachments: list, for: key)
            self.cacheQueue.async { bodyCache.store(content, attachments: list, for: key) }
        }
    }

    /// Queues an interactive read (open, attachment) and waits for its answer; cancelling the caller removes it if it was
    /// not sent yet.
    private func request(_ operation: Operation, run: AccountRun, id: String, timingID: Int = MailTiming.nextID(),
                         requestedAt: UInt64 = MailTiming.now()) async throws -> Operation.Outcome {
        let operationID = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                guard runs[id] === run else { continuation.resume(throwing: CancellationError()); return }
                var timing = MailTiming.Op(id: timingID, kind: operation.kind, tapped: requestedAt)
                timing.enqueued = MailTiming.now()
                MailTiming.line("enqueue op=\(timingID) kind=\(operation.kind) acct=\(logName(id)) since_request_ms=\(MailTiming.ms(from: requestedAt, to: timing.enqueued)) queued=\(run.pending.count) connected=\(run.live)")
                insert(PendingOperation(id: operationID, operation: operation, contentResult: continuation, timing: timing), into: run)
                wake(run, cause: "operation")
            }
        } onCancel: {
            Task { @MainActor in
                guard let index = run.pending.firstIndex(where: { $0.id == operationID }) else { return }
                run.pending.remove(at: index).contentResult?.resume(throwing: CancellationError())
            }
        }
    }

    /// The reader opened `message`: it shows as read at once, and the STORE \Seen is sent after the body arrives (or
    /// after two seconds), so it never sits in front of the body fetch.
    func open(_ message: MailMessage) {
        guard message.unread, !leftInbox(message) else { return }
        let message = currentValidity(for: message)
        let id = message.accountID
        guard running, accounts.contains(where: { $0.id == id && $0.enabled }), deferredReads[message.id] == nil else { return }
        let effect = addEffect(.read(messageID: message.id), for: id, kind: "mark-read-on-open")
        deferredReads[message.id] = DeferredRead(message: message, effect: effect)
        publishInbox()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard self?.deferredReads[message.id]?.effect == effect else { return }
            self?.flushDeferredRead(message.id)
        }
    }

    private func flushDeferredRead(_ messageID: String) {
        guard let read = deferredReads.removeValue(forKey: messageID) else { return }
        enqueue(.markRead(read.message), for: read.message.accountID, effect: .read(messageID: messageID), existing: read.effect)
    }

    /// Drops a not-yet-sent read for a message that is going away or becoming unread.
    private func dropDeferredRead(_ messageID: String) {
        guard let read = deferredReads.removeValue(forKey: messageID) else { return }
        overlays[read.message.accountID]?.remove(read.effect)
    }

    func markRead(_ message: MailMessage) {
        guard !leftInbox(message) else { return }
        let tapped = MailTiming.now()
        if deferredReads[message.id] != nil { flushDeferredRead(message.id); return }
        enqueue(.markRead(currentValidity(for: message)), for: message.accountID, tapped: tapped,
                effect: .read(messageID: message.id))
    }

    func markUnread(_ message: MailMessage) {
        guard !leftInbox(message) else { return }
        let tapped = MailTiming.now()
        dropDeferredRead(message.id)
        enqueue(.markUnread(currentValidity(for: message)), for: message.accountID, tapped: tapped,
                effect: .unread(messageID: message.id))
    }

    func markAllRead(accountID: String?) {
        let tapped = MailTiming.now()
        let id = accountID.map(Self.normalize)
        for account in accounts where account.enabled && (id == nil || account.id == id) {
            // Only what the person could see: mail that arrives after the tap stays unread.
            guard let snapshot = snapshots[account.id], let newest = snapshot.messages.map(\.uid).max() else { continue }
            enqueue(.markAllRead(through: newest, validity: snapshot.validity), for: account.id, tapped: tapped,
                    effect: .readAllThrough(uid: newest))
        }
    }

    private func isCurrent(_ message: MailMessage) -> Bool {
        let id = message.accountID
        return message.accountSession != nil && accountSessions[id] == message.accountSession
            && snapshots[id]?.validity == message.uidValidity
    }

    /// An open message can fall below the synced window while it is still in the inbox.
    func leftInbox(_ message: MailMessage) -> Bool {
        let id = message.accountID
        guard isCurrent(message), let snapshot = snapshots[id] else { return true }
        if !loaded(id).ids.contains(message.id) {
            guard let lowest = snapshot.messages.map(\.uid).min(), message.uid < lowest else { return true }
        }
        return overlays[id]?.entries.contains { entry in
            guard entry.state != .held else { return false }
            switch entry.effect {
            case let .hide(messageID): return messageID == message.id
            case let .hideMany(messageIDs): return messageIDs.contains(message.id)
            default: return false
            }
        } ?? false
    }

    func canArchive(_ message: MailMessage) -> Bool { canArchive(message, fromReader: false) }

    func canArchive(_ message: MailMessage, fromReader: Bool) -> Bool {
        guard let snapshot = snapshots[message.accountID], snapshot.canArchive, !leftInbox(message) else { return false }
        return fromReader || loaded(message.accountID).ids.contains(message.id)
    }

    func archive(_ message: MailMessage, fromReader: Bool = false) {
        let tapped = MailTiming.now()
        guard canArchive(message, fromReader: fromReader) else { return }
        dropDeferredRead(message.id)
        enqueue(.archive(currentValidity(for: message)), for: message.accountID, tapped: tapped,
                effect: .hide(messageID: message.id))
    }

    func trash(_ message: MailMessage) {
        guard !leftInbox(message) else { return }
        let tapped = MailTiming.now()
        dropDeferredRead(message.id)
        enqueue(.trash(currentValidity(for: message)), for: message.accountID, tapped: tapped,
                effect: .hide(messageID: message.id))
    }

    // MARK: Selected rows

    /// Moves the selected rows to the trash: they all leave the list at once; one UID MOVE (or COPY/STORE/UID EXPUNGE)
    /// with a UID set per account. A single row takes the single-message path.
    func trash(_ messages: [MailMessage]) { bulk(messages, kind: .trash) }

    /// Archives the selected rows that can be archived (see canArchive).
    func archive(_ messages: [MailMessage]) { bulk(messages.filter(canArchive), kind: .archive) }

    func markRead(_ messages: [MailMessage]) { bulk(messages.filter(\.unread), kind: .read) }

    func markUnread(_ messages: [MailMessage]) { bulk(messages.filter { !$0.unread }, kind: .unread) }

    private enum BulkKind { case trash, archive, read, unread }

    private func bulk(_ messages: [MailMessage], kind: BulkKind) {
        let tapped = MailTiming.now()
        var seen: Set<String> = []
        let unique = messages.filter { !leftInbox($0) && seen.insert($0.id).inserted }
        for (account, group) in Dictionary(grouping: unique, by: \.accountID) {
            if group.count == 1, let message = group.first {
                switch kind {
                case .trash: trash(message)
                case .archive: archive(message)
                case .read: markRead(message)
                case .unread: markUnread(message)
                }
                continue
            }
            let current = group.map(currentValidity(for:))
            let ids = group.map(\.id)
            for id in ids where kind != .read { dropDeferredRead(id) }
            switch kind {
            case .trash: enqueue(.moveMany(current, toTrash: true), for: account, tapped: tapped, effect: .hideMany(messageIDs: ids))
            case .archive: enqueue(.moveMany(current, toTrash: false), for: account, tapped: tapped, effect: .hideMany(messageIDs: ids))
            case .read:
                for id in ids { dropDeferredRead(id) }
                enqueue(.flagMany(current, seen: true), for: account, tapped: tapped, effect: .readMany(messageIDs: ids))
            case .unread: enqueue(.flagMany(current, seen: false), for: account, tapped: tapped, effect: .unreadMany(messageIDs: ids))
            }
        }
    }

    // MARK: Attachments

    nonisolated static func attachmentKey(_ message: MailMessage, _ attachment: MailAttachment) -> String {
        message.id + "|" + attachment.section
    }

    /// The attachments of a message opened before (nil until its body was read). Memory only: no disk access, so
    /// views may call it while drawing.
    func attachments(for message: MailMessage) -> [MailAttachment]? {
        guard isCurrent(message) else { return nil }
        if let list = attachmentLists[message.id] { return list }
        guard let bodyCache, let key = MailBodyKey(currentValidity(for: message)) else { return nil }
        return bodyCache.memoryAttachments(for: key)
    }

    func attachmentState(_ message: MailMessage, _ attachment: MailAttachment) -> MailAttachmentState {
        guard isCurrent(message) else { return .idle }
        return attachmentStates[Self.attachmentKey(message, attachment)] ?? .idle
    }

    /// The downloaded bytes (memory only, this session; released when the panel closes).
    func attachmentData(_ message: MailMessage, _ attachment: MailAttachment) -> Data? {
        guard isCurrent(message) else { return nil }
        return attachmentBytes[Self.attachmentKey(message, attachment)]
    }

    /// Downloads one attachment on demand (one BODY.PEEK[section]), queued behind everything the person did: opens,
    /// actions and repairs go first. Progress and the result land in attachmentStates.
    func fetchAttachment(_ attachment: MailAttachment, of message: MailMessage) {
        guard isCurrent(message) else { return }
        let key = Self.attachmentKey(message, attachment)
        if attachmentBytes[key] != nil { attachmentStates[key] = .ready; return }
        guard downloads[key] == nil else { return }
        guard !attachment.isTooLarge else {
            attachmentStates[key] = .failed
            notify(message.accountID, tx("This attachment is larger than 50 MB. Open it in your web inbox.",
                                         "Este adjunto pesa más de 50 MB. Ábrelo en tu bandeja web."))
            return
        }
        let id = message.accountID
        guard running, accounts.contains(where: { $0.id == id && $0.enabled }) else { return }
        let download = Download(message: currentValidity(for: message), part: attachment)
        downloads[key] = download
        attachmentStates[key] = .downloading(0)
        Task { @MainActor [weak self] in await self?.runDownload(download, key: key) }
    }

    private func runDownload(_ download: Download, key: String) async {
        guard downloads[key] === download else { return }
        let id = download.message.accountID
        let expected = max(1, download.part.size)
        // Called from the connection's context: hop to the main actor; only this download's state moves.
        let progress: @Sendable (Int) -> Void = { [weak self, weak download] bytes in
            let fraction = Double(min(99, bytes * 100 / expected)) / 100
            Task { @MainActor [weak self, weak download] in
                guard let self, let download, self.downloads[key] === download,
                      case let .downloading(shown) = self.attachmentStates[key] ?? .idle, fraction > shown else { return }
                self.attachmentStates[key] = .downloading(fraction)
            }
        }
        let operation = Operation.attachment(download.message, download.part, download.cancel, progress: progress)
        do {
            let data: Data
            if download.part.size > MailIMAP.attachmentChunk {
                guard let chunked = try await downloadInChunks(download, key: key) else { return }
                data = chunked
            } else {
                if runs[id] == nil { launch(id) }
                guard let run = runs[id] else { throw MailFailure.unavailable }
                let outcome = try await request(operation, run: run, id: id)
                guard downloads[key] === download, case let .data(whole) = outcome else { return }
                data = whole
            }
            guard downloads[key] === download else { return }
            downloads[key] = nil
            keepAttachment(data, for: key)
            attachmentStates[key] = .ready
            MailTiming.line("attachment-done acct=\(logName(id)) bytes=\(data.count)")
        } catch {
            // A cancelled (or replaced) download never touches the state of the one that followed it.
            guard downloads[key] === download else { return }
            downloads[key] = nil
            if error is CancellationError || (error as? MailFailure) == .cancelled || download.cancel.isCancelled {
                attachmentStates[key] = .idle
                return
            }
            attachmentStates[key] = .failed
            MailTiming.line("attachment-failed acct=\(logName(id)) err=\(MailTiming.describe(error))")
            notify(id, operation.refusal(MailFailure.from(error)))
        }
    }

    /// A large part, 1 MB per queued command (each waits behind opens, actions and repairs), decoded off the main
    /// thread at the end. nil when cancelled or replaced meanwhile.
    private func downloadInChunks(_ download: Download, key: String) async throws -> Data? {
        let id = download.message.accountID
        while true {
            guard downloads[key] === download else { return nil }
            if runs[id] == nil { launch(id) }
            guard let run = runs[id] else { throw MailFailure.unavailable }
            let outcome = try await request(.attachmentChunk(download.message, download.part, offset: download.encoded.count),
                                            run: run, id: id)
            guard downloads[key] === download, case let .data(chunk) = outcome else { return nil }
            download.encoded.append(chunk)
            attachmentStates[key] = .downloading(min(0.99, Double(download.encoded.count) / Double(max(1, download.part.size))))
            if chunk.count < MailIMAP.attachmentChunk {
                // The part ended. Fewer bytes than BODYSTRUCTURE declared (1% slack for line-ending differences) means
                // the server cut it short: an error, never a silently truncated file.
                guard download.encoded.count >= download.part.size - download.part.size / 100 else {
                    MailTiming.line("attachment-short acct=\(logName(id)) got=\(download.encoded.count) declared=\(download.part.size)")
                    throw MailFailure.incomplete
                }
                break
            }
            guard download.encoded.count <= MailAttachment.downloadLimit * 3 / 2 else { throw MailFailure.messageTooLarge }
        }
        let encoded = download.encoded
        let encoding = download.part.encoding
        download.encoded = Data()   // one encoded copy at a time
        let decoded = await Task.detached(priority: .userInitiated) { MailAttachment.decode(encoded, encoding: encoding) }.value
        guard let decoded else { throw MailFailure.undecodable }
        guard decoded.count <= MailAttachment.downloadLimit else { throw MailFailure.messageTooLarge }
        return decoded
    }

    /// Stops a download: a queued one is dropped; one on the wire ends within a read slice and its late reply is
    /// skipped (the connection stays).
    func cancelAttachment(_ attachment: MailAttachment, of message: MailMessage) {
        guard isCurrent(message) else { return }
        let key = Self.attachmentKey(message, attachment)
        downloads.removeValue(forKey: key)?.cancel.cancel()
        attachmentStates[key] = .idle
        if let run = runs[message.accountID] {
            run.pending.removeAll { pending in
                guard pending.id != run.inFlight else { return false }
                switch pending.operation {
                case let .attachment(queued, part, _, _), let .attachmentChunk(queued, part, _):
                    guard queued.id == message.id, part.section == attachment.section else { return false }
                default: return false
                }
                pending.contentResult?.resume(throwing: CancellationError())
                return true
            }
        }
        MailTiming.line("attachment-cancelled acct=\(logName(message.accountID))")
    }

    private func keepAttachment(_ data: Data, for key: String) {
        attachmentBytes[key] = data
        attachmentOrder.removeAll { $0 == key }
        attachmentOrder.append(key)
        var total = attachmentBytes.values.reduce(0) { $0 + $1.count }
        while total > Self.attachmentMemoryLimit, attachmentOrder.count > 1 {
            let oldest = attachmentOrder.removeFirst()
            total -= attachmentBytes.removeValue(forKey: oldest)?.count ?? 0
            attachmentStates[oldest] = nil
        }
    }

    /// The panel closed (or Mail stopped): downloaded bytes, running downloads and older pages are let go.
    func panelClosed() {
        releaseAttachments()
        attachmentLists.removeAll()
        for account in accounts { resetOlder(account.id) }
        publishInbox()
    }

    private func resetOlder(_ id: String) {
        invalidateInboxRequests(id)
        older[id] = nil
        olderCandidates[id] = nil
        olderExhausted.remove(id)
        olderCapped.remove(id)
        gapSearched[id] = nil
    }

    private func invalidateInboxRequests(_ id: String) {
        inboxGeneration[id, default: 0] += 1
        olderLoading.remove(id)
        olderFilling.remove(id)
        olderFailed.remove(id)
    }

    private func releaseAttachments() {
        for download in downloads.values { download.cancel.cancel() }
        downloads.removeAll()
        for run in runs.values {
            run.pending.removeAll { pending in
                guard pending.id != run.inFlight else { return false }
                switch pending.operation {
                case .attachment, .attachmentChunk: break
                default: return false
                }
                pending.contentResult?.resume(throwing: CancellationError())
                return true
            }
        }
        attachmentBytes.removeAll()
        attachmentOrder.removeAll()
        attachmentStates.removeAll()
    }

    /// Saves a downloaded attachment to Downloads (unique, sanitized name, quarantined before any byte; never opened).
    /// nil on failure, with a notice. The reader uses saveAttachmentInBackground.
    @discardableResult
    func saveAttachment(_ attachment: MailAttachment, of message: MailMessage,
                        to directory: URL = MailAttachmentFiles.downloads) -> URL? {
        guard let data = attachmentData(message, attachment) else { return nil }
        return finishSave(try? MailAttachmentFiles.save(data, named: attachment.displayName, in: directory), bytes: data.count,
                          account: message.accountID)
    }

    /// The same, with the file written off the main thread.
    func saveAttachmentInBackground(_ attachment: MailAttachment, of message: MailMessage,
                                    to directory: URL = MailAttachmentFiles.downloads) async -> URL? {
        guard let data = attachmentData(message, attachment) else { return nil }
        let name = attachment.displayName
        let url = await Task.detached(priority: .userInitiated) { try? MailAttachmentFiles.save(data, named: name, in: directory) }.value
        return finishSave(url, bytes: data.count, account: message.accountID)
    }

    private func finishSave(_ url: URL?, bytes: Int, account: String) -> URL? {
        if url == nil {
            notify(account, tx("Couldn’t save the attachment to Downloads.", "No se pudo guardar el adjunto en Descargas."))
        } else {
            MailTiming.line("attachment-saved acct=\(logName(account)) bytes=\(bytes)")
        }
        return url
    }

    // MARK: Older messages

    /// Whether scrolling to the end can load more (for these accounts, all enabled ones when nil).
    func canLoadOlder(accountID: String?) -> Bool {
        accounts.contains { account in
            account.enabled && (accountID == nil || account.id == accountID) && snapshots[account.id] != nil
                && !olderExhausted.contains(account.id)
        }
    }

    /// Loads the next 25 older messages of each account (headers and previews only).
    func loadOlder(accountID: String?) {
        for account in accounts where account.enabled && (accountID == nil || account.id == accountID) {
            let id = account.id
            guard let snapshot = snapshots[id], !olderLoading.contains(id), !olderExhausted.contains(id),
                  let lowest = (snapshot.messages + (older[id] ?? [])).map(\.uid).min() else { continue }
            if (older[id]?.count ?? 0) >= Self.olderLimit {
                // Enough rows in memory: no more fetching (and nothing fetched gets thrown away).
                olderExhausted.insert(id)
                olderCapped.insert(id)
                continue
            }
            if runs[id] == nil { launch(id) }
            guard let run = runs[id] else { continue }
            olderLoading.insert(id)
            olderFailed.remove(id)
            MailTiming.line("older-request acct=\(logName(id)) below=\(lowest)")
            let operation = Operation.loadOlder(account: id, below: lowest, above: 0, candidates: olderCandidates[id])
            let generation = inboxGeneration[id]
            let prunedThrough = lastPruned
            Task { @MainActor [weak self] in
                guard let self, self.inboxGeneration[id] == generation else { return }
                defer { if self.inboxGeneration[id] == generation { self.olderLoading.remove(id) } }
                do {
                    let outcome = try await self.request(operation, run: run, id: id)
                    guard self.inboxGeneration[id] == generation, case let .older(page, remaining) = outcome else { return }
                    let capped = self.addOlder(page, for: id, prunedThrough: prunedThrough, paging: true)
                    self.olderCandidates[id] = remaining
                    if remaining.isEmpty || capped { self.olderExhausted.insert(id) }
                    if capped && !remaining.isEmpty { self.olderCapped.insert(id) }
                    self.publishInbox()
                } catch {
                    guard self.inboxGeneration[id] == generation else { return }
                    MailTiming.line("older-failed acct=\(self.logName(id)) err=\(MailTiming.describe(error)) retry=on-reconnect")
                    // The list offers a retry, and the next connection retries by itself.
                    if !(error is CancellationError) { self.olderFailed.insert(id) }
                }
            }
        }
    }

    /// Adds older rows: what the server confirmed meanwhile is applied to them; duplicates and rows now in the window
    /// are left out. `paging`: a page the person scrolled to; it stops at `olderLimit` rows (returns true then). A gap
    /// fill (rows between the window and the older pages) is always added whole, so it never pushes scrolled rows out.
    @discardableResult
    private func addOlder(_ page: [MailMessage], for id: String, prunedThrough: Int, paging: Bool = false) -> Bool {
        var fresh = page
        for entry in prunedLog[id] ?? [] where entry.number > prunedThrough {
            fresh = entry.effect.applied(to: fresh)
        }
        var rows = older[id] ?? []
        let have = Set(rows.map(\.uid))
        let lowest = snapshots[id]?.messages.map(\.uid).min() ?? UInt32.max
        var added = fresh.filter { !have.contains($0.uid) && $0.uid < lowest }.sorted { $0.uid > $1.uid }
        var capped = false
        if paging, rows.count + added.count >= Self.olderLimit {
            added = Array(added.prefix(max(0, Self.olderLimit - rows.count)))
            capped = true
        }
        rows += added
        rows.sort { $0.uid > $1.uid }
        older[id] = rows
        return capped
    }

    /// Rows of an account the list shows: the synced window plus older pages below it (cached until either changes).
    private func loadedRows(_ id: String) -> [MailMessage] { loaded(id).rows }

    private func loaded(_ id: String) -> (rows: [MailMessage], ids: Set<String>) {
        if let cached = loadedCache[id] { return cached }
        guard let snapshot = snapshots[id] else { return ([], []) }
        let lowest = snapshot.messages.map(\.uid).min() ?? UInt32.max
        var rows = snapshot.messages + (older[id] ?? []).filter { $0.uid < lowest }
        let session = accountSessions[id] ?? UUID()
        accountSessions[id] = session
        for index in rows.indices { rows[index].accountSession = session }
        let value = (rows, Set(rows.map(\.id)))
        loadedCache[id] = value
        return value
    }

    /// After each sync: older rows now inside (or above) the window go, confirmed actions are applied for good, and a
    /// gap between the window and the older pages is filled from the server (at most two pages; a wider one resets
    /// the older pages instead of fetching far ahead of the person's actions).
    private func reconcileOlder(_ id: String, run: AccountRun, applied: [MailOverlay.Entry]) {
        if !applied.isEmpty {
            lastPruned += 1
            prunedLog[id, default: []].append(contentsOf: applied.map { (lastPruned, $0.effect) })
            if prunedLog[id]!.count > 100 { prunedLog[id]!.removeFirst(prunedLog[id]!.count - 100) }
        }
        guard var rows = older[id], !rows.isEmpty, let snapshot = snapshots[id] else { return }
        for entry in applied { rows = entry.effect.applied(to: rows) }
        let lowest = snapshot.messages.map(\.uid).min() ?? UInt32.max
        rows.removeAll { $0.uid >= lowest }
        older[id] = rows
        guard let newestOlder = rows.map(\.uid).max(), lowest != UInt32.max, lowest > newestOlder + 1,
              !olderFilling.contains(id) else { return }
        // UIDs are rarely contiguous: a range already searched with success is not searched again.
        if let done = gapSearched[id], done.above == newestOlder, done.below == lowest { return }
        fillOlderGap(id, run: run, above: newestOlder, below: lowest)
    }

    private func fillOlderGap(_ id: String, run: AccountRun, above: UInt32, below: UInt32) {
        MailTiming.line("older-gap acct=\(logName(id)) above=\(above) below=\(below)")
        olderFilling.insert(id)
        let generation = inboxGeneration[id]
        let prunedThrough = lastPruned
        Task { @MainActor [weak self] in
            guard let self, self.inboxGeneration[id] == generation else { return }
            defer { if self.inboxGeneration[id] == generation { self.olderFilling.remove(id) } }
            var candidates: [UInt32]?
            var filled: [MailMessage] = []
            for pageNumber in 0..<2 {
                guard let outcome = try? await self.request(.loadOlder(account: id, below: below, above: above, candidates: candidates),
                                                            run: run, id: id),
                      self.inboxGeneration[id] == generation, case let .older(page, rest) = outcome else {
                    MailTiming.line("older-gap acct=\(self.logName(id)) failed=true retry=next-sync")
                    return
                }
                if pageNumber == 0 && rest.count > MailLink.window {
                    // More than two pages missing: start the older pages over instead.
                    MailTiming.line("older-gap acct=\(self.logName(id)) reset=true missing=\(page.count + rest.count)")
                    self.older[id] = nil
                    self.olderCandidates[id] = nil
                    self.olderExhausted.remove(id)
                    self.olderCapped.remove(id)
                    self.gapSearched[id] = nil
                    self.publishInbox()
                    return
                }
                filled += page
                if rest.isEmpty { break }
                guard pageNumber == 0 else { return }   // cannot happen with ≤ 2 pages; never leave a hole behind
                candidates = rest
            }
            // Only a complete fill is added, so no hole can stay between the window and the older pages.
            self.addOlder(filled, for: id, prunedThrough: prunedThrough)
            self.gapSearched[id] = (above, below)
            self.publishInbox()
        }
    }

    /// When the panel opens: one UID FETCH <older set> (UID FLAGS) so rows deleted elsewhere go and \Seen is current.
    private func refreshOlder(accountID: String? = nil) {
        for (id, rows) in older where !rows.isEmpty && (accountID == nil || accountID == id) {
            guard let run = runs[id] else { continue }
            let generation = inboxGeneration[id]
            Task { @MainActor [weak self] in
                guard let self, self.inboxGeneration[id] == generation,
                      let outcome = try? await self.request(.olderFlags(account: id, rows), run: run, id: id),
                      self.inboxGeneration[id] == generation, case let .flags(flags) = outcome else { return }
                let asked = Set(rows.map(\.uid))
                self.older[id] = (self.older[id] ?? []).compactMap { row in
                    // Rows added while the request waited (a page, a gap fill) were not asked about: they stay.
                    guard asked.contains(row.uid) else { return row }
                    guard let current = flags[row.uid], !current.contains("\\DELETED") else { return nil }
                    var row = row
                    row.unread = !current.contains("\\SEEN")
                    return row
                }
                self.publishInbox()
            }
        }
    }

    func webURL(for message: MailMessage) -> URL {
        let provider = accounts.first { $0.id == message.accountID }?.provider ?? .gmail
        return provider.webInboxURL(accountID: message.accountID, thread: message.gmailThreadID ?? message.gmailMessageID)
    }

    nonisolated static func inboxURL(accountID: String, thread: UInt64? = nil) -> URL {
        MailProvider.gmail.webInboxURL(accountID: accountID, thread: thread)
    }

    nonisolated static func appPasswordsURL(for email: String) -> URL {
        MailProvider.gmail.appPasswordsURL(for: email)
    }

    private func currentValidity(for message: MailMessage) -> MailMessage {
        guard message.uidValidity == nil, let snapshot = snapshots[message.accountID],
              loaded(message.accountID).ids.contains(message.id) else {
            return message
        }
        var message = message
        message.uidValidity = snapshot.validity
        return message
    }

    private func addEffect(_ effect: MailOverlay.Effect, for id: String, kind: String) -> Int {
        nextEffect += 1
        overlays[id, default: MailOverlay()].add(effect, id: nextEffect)
        MailTiming.line("optimistic-apply effect=\(nextEffect) kind=\(kind) acct=\(logName(id))")
        return nextEffect
    }

    /// `effect`: what the list shows right away. `existing`: an overlay entry already showing it (see open).
    private func enqueue(_ operation: Operation, for id: String, tapped: UInt64 = MailTiming.now(),
                         effect: MailOverlay.Effect? = nil, existing: Int? = nil) {
        func discardExisting() {
            if let existing, overlays[id]?.remove(existing) != nil { publishInbox() }
        }
        guard running, accounts.contains(where: { $0.id == id && $0.enabled }) else { discardExisting(); return }
        if runs[id] == nil { launch(id) }
        guard let run = runs[id] else { discardExisting(); return }
        // Only the last queued flag change for this message can cover another mark-read.
        if case let .markRead(message) = operation,
           let last = run.pending.last(where: { pending in
               guard pending.id != run.inFlight else { return false }
               switch pending.operation {
               case let .markRead(queued), let .markUnread(queued): return queued.id == message.id
               case let .flagMany(queued, _): return queued.contains { $0.id == message.id }
               case let .markAllRead(through, validity): return message.uid <= through && message.uidValidity == validity
               default: return false
               }
           }), case .markRead = last.operation {
            discardExisting()
            return
        }
        // A read and an unread of the same message that was not sent yet cancel out: only the newest is sent.
        if let message = operation.message, case .markRead = operation {
            dropQueued(in: run, id: id) { if case let .markUnread(queued) = $0 { return queued.id == message.id }; return false }
        } else if let message = operation.message, case .markUnread = operation {
            dropQueued(in: run, id: id) { if case let .markRead(queued) = $0 { return queued.id == message.id }; return false }
        }
        var timing = MailTiming.Op(id: MailTiming.nextID(), kind: operation.kind, tapped: tapped)
        timing.enqueued = MailTiming.now()
        var pending = PendingOperation(id: UUID(), operation: operation, contentResult: nil, timing: timing)
        if let existing {
            pending.effect = existing
        } else if let effect {
            pending.effect = addEffect(effect, for: id, kind: operation.kind)
        }
        MailTiming.line("enqueue op=\(timing.id) kind=\(timing.kind) acct=\(logName(id)) since_tap_ms=\(MailTiming.ms(from: tapped, to: timing.enqueued)) queued=\(run.pending.count) connected=\(run.live) effect=\(pending.effect.map(String.init) ?? "-")")
        if operation.hidesRow && !pathSatisfied {
            // No network at all: say so now instead of waiting for a sign-in to time out.
            if let effect = pending.effect { overlays[id]?.remove(effect) }
            MailTiming.line("optimistic-revert op=\(timing.id) kind=\(timing.kind) acct=\(logName(id)) reason=no-network")
            notify(id, operation.offline, kind: "offline")
            publishInbox()
            return
        }
        insert(pending, into: run)
        if operation.hidesRow { expireIfOffline(pending.id, id: id, run: run) }
        if pending.effect != nil {
            let publishStart = MailTiming.now()
            publishInbox()
            MailTiming.line("optimistic-shown op=\(timing.id) kind=\(timing.kind) publish_ms=\(MailTiming.ms(since: publishStart)) since_tap_ms=\(MailTiming.ms(since: tapped))")
        }
        wake(run, cause: "operation")
    }

    private func dropQueued(in run: AccountRun, id: String, where matches: (Operation) -> Bool) {
        run.pending.removeAll { pending in
            guard pending.id != run.inFlight, pending.contentResult == nil, matches(pending.operation) else { return false }
            if let effect = pending.effect { overlays[id]?.remove(effect) }
            MailTiming.line("dequeue op=\(pending.timing.id) kind=\(pending.timing.kind) acct=\(logName(id)) reason=superseded")
            return true
        }
    }

    /// Content requests go ahead of everything not already on the wire, then Cala's own repairs (checking a lost move,
    /// undoing a half move); the person's actions keep their order.
    private func insert(_ pending: PendingOperation, into run: AccountRun) {
        func rank(_ operation: Operation) -> Int {
            operation.isContent ? 0 : operation.isRepair ? 1 : operation.isBackground ? 3 : 2
        }
        let mine = rank(pending.operation)
        if mine < 3, let index = run.pending.firstIndex(where: { rank($0.operation) > mine && $0.id != run.inFlight }) {
            run.pending.insert(pending, at: index)
        } else {
            run.pending.append(pending)
        }
    }

    /// Drops every queued (not sent) action that hides a row (only those queued at least `olderThan` ago, if given):
    /// the row comes back with a notice.
    private func dropRowActions(in run: AccountRun, id: String, reason: String, olderThan age: Duration? = nil) {
        let minimumMS = age.map { Int($0.components.seconds) * 1000 + Int($0.components.attoseconds / 1_000_000_000_000_000) }
        var dropped: [Operation] = []
        run.pending.removeAll { pending in
            guard pending.operation.hidesRow, pending.id != run.inFlight else { return false }
            if let minimumMS, MailTiming.ms(since: pending.timing.enqueued) < minimumMS { return false }
            if let effect = pending.effect { overlays[id]?.remove(effect) }
            MailTiming.line("optimistic-revert op=\(pending.timing.id) kind=\(pending.timing.kind) acct=\(logName(id)) reason=\(reason)")
            dropped.append(pending.operation)
            return true
        }
        for operation in dropped {
            switch operation {
            case .verifyMove, .verifyMany: notify(id, operation.unconfirmed, kind: "unconfirmed")
            default: notify(id, operation.offline, kind: "offline")
            }
        }
    }

    /// An action that hides a row and has not reached the server `offlineGrace` after it was queued, because there is no
    /// working connection, is dropped: the row comes back with a notice, and it never runs later behind the person's back.
    private func expireIfOffline(_ operationID: UUID, id: String, run: AccountRun) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.offlineGrace)
            guard let self, self.runs[id] === run, !run.live, run.inFlight != operationID,
                  let index = run.pending.firstIndex(where: { $0.id == operationID }) else { return }
            let pending = run.pending.remove(at: index)
            if let effect = pending.effect { self.overlays[id]?.remove(effect) }
            MailTiming.line("optimistic-revert op=\(pending.timing.id) kind=\(pending.timing.kind) acct=\(self.logName(id)) reason=offline")
            switch pending.operation {
            case .verifyMove, .verifyMany: self.notify(id, pending.operation.unconfirmed, kind: "unconfirmed")
            default: self.notify(id, pending.operation.offline, kind: "offline")
            }
            self.publishInbox()
        }
    }

    private func wake(_ run: AccountRun, cause: String) {
        run.wakeCauses.insert(cause)
        run.connection?.requestRefresh()
        run.retryDelay?.cancel()
    }

    private func launch(_ id: String) {
        guard running, runs[id] == nil, accounts.contains(where: { $0.id == id && $0.enabled }) else { return }
        bodyCache?.allow(account: id)
        let run = AccountRun()
        runs[id] = run
        status[id] = .connecting
        run.worker = Task { [weak self] in
            await self?.monitor(id, run: run)
        }
    }

    /// `removing`: the account is going away, so its notices go too and nothing new is said about it.
    private func endRun(_ id: String, removing: Bool = false) {
        invalidateInboxRequests(id)
        prunedLog[id] = nil
        for (messageID, read) in deferredReads where read.message.accountID == id { deferredReads[messageID] = nil }
        if removing { notices.removeAll { $0.accountID == id } }
        guard let run = runs.removeValue(forKey: id) else { overlays[id] = nil; return }
        run.worker?.cancel()
        run.retryDelay?.cancel()
        run.connection?.close()
        failOperations(in: run, id: id, with: .unavailable, announce: !removing)
        overlays[id] = nil
    }

    private func monitor(_ id: String, run: AccountRun) async {
        var backoff = 2
        var connectAttempt = 0
        /// The first reconnect after a link failure that hit something the person is waiting for happens at once. It is
        /// granted again only after a connection stayed up for a minute (so a flapping link can't loop).
        var quickRetryUsed = false
        defer {
            run.worker = nil
            run.live = false
            if runs[id] === run { runs[id] = nil }
        }
        while runs[id] === run && !Task.isCancelled {
            status[id] = .connecting
            guard let account = accounts.first(where: { $0.id == id }) else { return }
            let connection = makeConnection(account.provider)
            run.connection = connection
            connectAttempt += 1
            if connectAttempt > 1 { MailTiming.line("reconnect acct=\(logName(id)) attempt=\(connectAttempt)") }
            var connectedAt: ContinuousClock.Instant?
            var signedIn = false
            /// The failure came from prefetch (background): it never earns an immediate reconnect.
            var backgroundFailure = false
            do {
                try await withTaskCancellationHandler {
                    defer { connection.close() }
                    try await signIn(id, name: logName(id), on: connection)
                    signedIn = true
                    run.live = true
                    connectedAt = .now
                    var syncReason = "connect"
                    var lastSync: ContinuousClock.Instant?
                    var firstSync = true
                    while runs[id] === run && !Task.isCancelled {
                        let revision = connection.changeRevision
                        let hadOperations = !run.pending.isEmpty
                        let barrier = try await performOperations(for: id, run: run, on: connection)
                        guard runs[id] === run, !Task.isCancelled else { return }
                        if barrier {
                            syncReason = "after-bulk-operation"
                        } else if connection.changeRevision != revision && syncReason.isEmpty {
                            syncReason = "server-change"
                        } else if hadOperations && syncReason.isEmpty {
                            MailTiming.line("sync-skip acct=\(logName(id)) reason=no-server-change-after-operations")
                        }
                        // More actions arrived while these ran: send them before reading the inbox again.
                        if !barrier && !run.pending.isEmpty { continue }
                        if !syncReason.isEmpty {
                            guard let snapshot = try await synchronize(id, run: run, on: connection, reason: syncReason,
                                                                       yieldOnlyToContent: barrier, first: firstSync) else { continue }
                            syncReason = ""
                            lastSync = .now
                            status[id] = .connected
                            if firstSync {
                                firstSync = false
                                if olderFailed.contains(id) {
                                    MailTiming.line("older-retry acct=\(logName(id)) reason=reconnected")
                                    loadOlder(accountID: id)
                                }
                                log("mail: \(logName(id)) synced messages=\(snapshot.messages.count) unread=\(snapshot.unread)")
                            }
                        }
                        guard run.pending.isEmpty else { continue }
                        let beforePrefetch = connection.changeRevision
                        do {
                            try await prefetch(id, run: run, on: connection)
                        } catch {
                            backgroundFailure = true
                            throw error
                        }
                        guard runs[id] === run, !Task.isCancelled else { return }
                        if connection.changeRevision != beforePrefetch { syncReason = "server-change" }
                        guard run.pending.isEmpty, syncReason.isEmpty else { continue }
                        connection.timingContext = "acct=\(logName(id)) idle"
                        try await connection.waitForInboxChange()
                        let outcome = connection.wakeOutcome
                        let causes = run.wakeCauses
                        run.wakeCauses.removeAll()
                        let periodic = lastSync.map { $0.duration(to: .now) >= .seconds(MailLink.periodicSync) } ?? true
                        switch outcome {
                        case "idle-renew":
                            if periodic { syncReason = "periodic" }
                        case "link-check":
                            MailTiming.line("link-check acct=\(logName(id)) alive=true")
                        case "interrupt":
                            // A refresh (panel open, wake from sleep) reads the inbox; an action alone does not.
                            if causes.contains("refresh") { syncReason = "refresh" }
                            else if causes.isEmpty { syncReason = "interrupt" }
                        default:
                            syncReason = outcome.isEmpty ? "wake" : outcome
                        }
                    }
                } onCancel: {
                    connection.close()
                }
                return
            } catch {
                connection.close()
                run.connection = nil
                run.live = false
                guard runs[id] === run, !Task.isCancelled else { return }
                let failure = MailFailure.from(error)
                MailTiming.line("connection-lost acct=\(logName(id)) failure=\(failure.logCode) timed_out=\({ if case MailIMAPError.timedOut = error { return true }; return false }()) background=\(backgroundFailure) context=\(connection.timingContext)")
                if failure == .keychainNeedsNotice {
                    failOperations(in: run, id: id, with: .unavailable, announce: true)
                    publishInbox()
                    explainKeychainAgain(for: id)
                    return
                }
                if failure != .updateRestart {
                    log("mail: \(logName(id)) sync failed \(failure.logCode) retry=\(!failure.requiresUserAction)")
                }
                status[id] = failure.status
                let linkFailure: Bool
                switch error as? MailIMAPError {
                case .linkDead?, .disconnected?, .timedOut?: linkFailure = true
                default: linkFailure = false
                }
                let healthy = connectedAt.map { $0.duration(to: .now) >= .seconds(60) } ?? false
                if healthy {
                    backoff = 2
                    quickRetryUsed = false
                }
                // Immediate only when the person is waiting on this connection (something queued or on the wire).
                let interactive = !backgroundFailure && !run.pending.isEmpty
                let quick = signedIn && linkFailure && interactive && !quickRetryUsed && !failure.requiresUserAction
                failOperations(in: run, id: id, with: failure, afterDisconnect: !failure.requiresUserAction, keepContent: quick,
                               announce: failure.requiresUserAction)
                // Could not even connect: there is no connection to carry a delete or archive, so those come back now
                // rather than running later behind the person's back (reads stay queued: they are harmless to send late).
                if !signedIn && !failure.requiresUserAction { dropRowActions(in: run, id: id, reason: "connect-failed") }
                // Waited past the grace already (its one-shot timer found the link up then): never sent minutes later.
                dropRowActions(in: run, id: id, reason: "offline-too-long", olderThan: Self.offlineGrace)
                publishInbox()
                if failure.requiresUserAction { return }

                if quick {
                    quickRetryUsed = true
                    MailTiming.line("reconnect-immediate acct=\(logName(id)) failure=\(failure.logCode) queued=\(run.pending.count)")
                    continue
                }
                let wait = backoff
                MailTiming.line("retry-wait acct=\(logName(id)) seconds=\(wait)")
                let retry = Task { _ = try? await Task.sleep(for: .seconds(wait)) }
                run.retryDelay = retry
                await retry.value
                run.retryDelay = nil
                backoff = min(300, backoff * 2)
            }
        }
    }

    /// Reads the inbox and applies it. nil: it stepped aside for something the person is waiting for (an open, or any
    /// action unless `yieldOnlyToContent`), having applied nothing; the caller runs that and syncs again.
    private func synchronize(_ id: String, run: AccountRun, on connection: MailIMAP, reason: String,
                             yieldOnlyToContent: Bool, first: Bool) async throws -> MailInboxSnapshot? {
        connection.timingContext = "acct=\(logName(id)) sync=\(MailTiming.nextID())"
        connection.timingReason = reason
        let sequence = (syncStarted[id] ?? 0) + 1
        syncStarted[id] = sequence
        let signal = run.signal
        guard let snapshot = try await connection.synchronize(
            accountID: id, known: known[id],
            shouldYield: { yieldOnlyToContent ? signal.contentWaiting : signal.anyWaiting }
        ) else {
            MailTiming.line("sync-preempted acct=\(logName(id)) sync_seq=\(sequence) reason=\(reason) queued=\(run.pending.count)")
            return nil
        }
        guard runs[id] === run, !Task.isCancelled else { return nil }
        let previous = snapshots[id]
        let changedValidity = previous.map { $0.validity != snapshot.validity } ?? false
        if changedValidity {
            // A new UIDVALIDITY epoch: old UIDs name other messages now. Pending actions on them fail as stale.
            MailTiming.line("validity-change acct=\(logName(id))")
            resetOlder(id)
            prunedLog[id] = nil
            for (messageID, read) in deferredReads where read.message.accountID == id && read.message.uidValidity != snapshot.validity {
                dropDeferredRead(messageID)
            }
        }
        if let bodyCache, first || previous?.validity != snapshot.validity {
            // Bodies cached under another epoch name other messages now (also after one changed while Cala was off).
            let validity = snapshot.validity
            cacheQueue.async { bodyCache.purge(account: id, keepingValidity: validity) }
        }
        // Rows whose preview was cut short are not remembered, so the next sync reads them again.
        let complete = snapshot.messages.filter { !snapshot.incomplete.contains($0.uid) }
        if known[id]?.validity == snapshot.validity {
            known[id]?.merge(complete)
        } else {
            known[id] = MailKnownMessages(validity: snapshot.validity, messages: complete)
        }
        snapshots[id] = snapshot
        let applied = overlays[id]?.prune(appliedSync: sequence) ?? []
        reconcileOlder(id, run: run, applied: changedValidity ? [] : applied)
        if previous?.messages.count != snapshot.messages.count || previous?.unread != snapshot.unread {
            log("mail: \(logName(id)) synced messages=\(snapshot.messages.count) unread=\(snapshot.unread)")
        }
        publishInbox()
        return snapshot
    }

    /// After a sync, with nothing queued: bodies of the top visible rows not cached yet, unread first, within
    /// MailPrefetchPlanner's limits; skipped on constrained or expensive networks, stopped by any queued work.
    /// A refusal is handled here; a message that failed is never tried again in this process. Only a link that sent
    /// nothing for MailIMAP.bodyStallMS reaches the caller (the connection is unusable then).
    private func prefetch(_ id: String, run: AccountRun, on connection: MailIMAP) async throws {
        guard connection.tuning.prefetch, let bodyCache, run.pending.isEmpty else { return }
        if connection.isConstrainedPath {
            MailTiming.line("prefetch-skip acct=\(logName(id)) reason=constrained-network")
            return
        }
        let skipped = prefetchSkipped
        let rows = messages.filter { $0.accountID == id && !skipped.contains($0.id) }
        let candidates = await Task.detached(priority: .utility) {
            MailPrefetchPlanner.candidates(visible: rows, isCached: { MailBodyKey($0).map(bodyCache.contains) ?? true })
        }.value
        guard !candidates.isEmpty, runs[id] === run, run.pending.isEmpty else { return }
        let started = MailTiming.now()
        MailTiming.line("prefetch-start acct=\(logName(id)) candidates=\(candidates.count)")
        connection.timingContext = "acct=\(logName(id)) prefetch"
        let signal = run.signal
        let result: (contents: [(MailMessage, MailContent)], stop: String)
        do {
            result = try await connection.prefetch(candidates, shouldStop: { signal.anyWaiting })
        } catch {
            prefetchSkipped.formUnion(candidates.map(\.id))
            let refused = connection.lastCommandRefused
            MailTiming.line("prefetch-failed acct=\(logName(id)) err=\(MailTiming.describe(error)) refused=\(refused) ms=\(MailTiming.ms(since: started))")
            if error is CancellationError { throw error }
            // NO/BAD, an unreadable reply, or a reply that stalled (abandoned, its late answer is skipped): the
            // connection stays up. A dead link shows up at the next DONE instead.
            if case MailIMAPError.timedOut = error { return }
            if refused || !Self.isLinkFailure(error) { return }
            throw error
        }
        let fetched = Set(result.contents.map(\.0.id))
        if result.stop == "done" || result.stop == "none" {
            prefetchSkipped.formUnion(candidates.map(\.id).filter { !fetched.contains($0) })
        }
        // Account removed or turned off meanwhile: nothing of it is written.
        guard runs[id] === run, running, accounts.contains(where: { $0.id == id && $0.enabled }) else { return }
        var bytes = 0
        for (message, content) in result.contents {
            guard let key = MailBodyKey(message) else { continue }
            bytes += MailBodyCache.size(of: content)
            let attachments = connection.prefetchedAttachments[message.uid]
            bodyCache.rememberInMemory(content, attachments: attachments, for: key)
            cacheQueue.async { bodyCache.store(content, attachments: attachments, for: key) }
        }
        MailTiming.line("prefetch-done acct=\(logName(id)) fetched=\(result.contents.count) of=\(candidates.count) content_bytes=\(bytes) ms=\(MailTiming.ms(since: started)) stop=\(result.stop)")
    }

    private static func isLinkFailure(_ error: Error) -> Bool {
        switch error as? MailIMAPError {
        case .linkDead?, .disconnected?, .timedOut?, .invalidResponse?, .server?: true
        default: false
        }
    }

    /// Account position only: the debug log never names the address.
    private func logName(_ id: String) -> String {
        "account[\(accounts.firstIndex { $0.id == id }.map(String.init) ?? "?")]"
    }

    private nonisolated func signIn(_ id: String, name: String, on connection: MailIMAP) async throws {
        let began = MailTiming.now()
        MailTiming.line("signin-start acct=\(name)")
        connection.timingContext = "acct=\(name) signin"
        var keychainMS = 0
        do {
            try await waitForCredentialChange(id)
            await beginCredentialRead(id)
            let stored = Result { try readCredential(id) }
            await endCredentialRead(id)
            try await waitForCredentialChange(id)
            keychainMS = MailTiming.ms(since: began)
            guard let password = try stored.get() else { throw MailFailure.appPasswordRequired }
            try await connection.open(email: id, password: password)
        } catch {
            MailTiming.line("signin-end acct=\(name) err=\(MailTiming.describe(error)) keychain_ms=\(keychainMS) total_ms=\(MailTiming.ms(since: began))")
            throw error
        }
        MailTiming.line("signin-end acct=\(name) ok keychain_ms=\(keychainMS) imap_ms=\(MailTiming.ms(since: began) - keychainMS) total_ms=\(MailTiming.ms(since: began))")
    }

    /// Sends the queue in order. Returns true after a bulk operation (mark all read) settles so the caller reads the inbox
    /// before sending anything else.
    private func performOperations(for id: String, run: AccountRun, on connection: MailIMAP) async throws -> Bool {
        while runs[id] === run, var pending = run.pending.first {
            pending.attempts += 1
            run.pending[0].attempts = pending.attempts
            run.inFlight = pending.id
            if let effect = pending.effect, let entry = overlays[id]?.entries.first(where: { $0.id == effect }) {
                overlays[id]?.set(.inFlight, for: effect)
                if entry.state == .held { publishInbox() }
            }
            let timing = pending.timing
            let performStart = MailTiming.now()
            MailTiming.line("start op=\(timing.id) kind=\(timing.kind) acct=\(logName(id)) queue_wait_ms=\(MailTiming.ms(from: timing.enqueued, to: performStart)) since_tap_ms=\(MailTiming.ms(from: timing.tapped, to: performStart)) attempt=\(pending.attempts)")
            connection.timingContext = "acct=\(logName(id)) op=\(timing.id)"
            let result: Result<Operation.Outcome, MailFailure>
            do {
                if case .loadOlder = pending.operation, connection.currentValidity != snapshots[id]?.validity {
                    throw MailIMAPError.staleMessage
                }
                result = .success(try await pending.operation.perform(on: connection))
            } catch MailIMAPError.staleMessage {
                result = .failure(.staleMessage)
            } catch MailIMAPError.missingMailbox {
                result = .failure(.missingMailbox)
            } catch MailIMAPError.moveUnsupported {
                result = .failure(.moveUnsupported)
            } catch MailIMAPError.rejected {
                result = .failure(.rejected)
            } catch MailIMAPError.messageTooLarge {
                result = .failure(.messageTooLarge)
            } catch MailIMAPError.undecodable {
                result = .failure(.undecodable)
            } catch MailIMAPError.timedOut where pending.operation.cancelFlag?.isCancelled == true {
                // The person cancelled a download: its late reply is skipped, the connection stays.
                result = .failure(.cancelled)
            } catch MailIMAPError.server(let reason) where connection.lastCommandRefused {
                // A tagged NO/BAD ([UNAVAILABLE], or an auth complaint): the command did not run and the link is fine.
                MailTiming.line("op-refused op=\(timing.id) kind=\(timing.kind) acct=\(logName(id)) reason=\(reason)")
                let mapped = MailFailure.from(MailIMAPError.server(reason))
                result = .failure(mapped == .offline ? .rejected : mapped)
            } catch {
                MailTiming.line("end op=\(timing.id) kind=\(timing.kind) acct=\(logName(id)) err=\(MailTiming.describe(error)) perform_ms=\(MailTiming.ms(since: performStart)) since_tap_ms=\(MailTiming.ms(since: timing.tapped))")
                // The answer is lost with the connection. Settle the list now, before the connection closes.
                if runs[id] === run, !Task.isCancelled {
                    lostAnswer(pending, id: id, run: run, stage: connection.lastMoveStage, error: error)
                }
                throw error
            }
            let performed: String
            if case .success = result { performed = "ok" } else { performed = "failed" }
            MailTiming.line("end op=\(timing.id) kind=\(timing.kind) acct=\(logName(id)) result=\(performed) perform_ms=\(MailTiming.ms(since: performStart)) since_tap_ms=\(MailTiming.ms(since: timing.tapped))")
            guard runs[id] === run, !Task.isCancelled else { return false }
            run.inFlight = nil
            guard let index = run.pending.firstIndex(where: { $0.id == pending.id }) else { continue }

            run.pending.remove(at: index)
            switch result {
            case let .success(.moveState(state)) where state != .gone:
                settleUnmoved(pending, state: state, id: id, run: run)
            case let .success(.moveStates(states)) where states.values.contains(where: { $0 != .gone }):
                settleUnmovedMany(pending, states: states, id: id, run: run)
            case let .success(outcome):
                if case .moveState = outcome { MailTiming.line("move-verified op=\(timing.id) acct=\(logName(id)) moved=true") }
                if let effect = pending.effect {
                    let sequence = syncStarted[id] ?? 0
                    overlays[id]?.confirm(effect, latestStartedSync: sequence)
                    MailTiming.line("optimistic-confirm op=\(timing.id) kind=\(timing.kind) acct=\(logName(id)) effect=\(effect) after_sync=\(sequence)")
                }
                if pending.contentResult != nil {
                    MailTiming.line("content-resume op=\(timing.id) acct=\(logName(id)) since_request_ms=\(MailTiming.ms(since: timing.tapped))")
                }
                pending.contentResult?.resume(returning: outcome)
            case let .failure(error) where Self.mayBePartial(pending.operation, error, stage: connection.lastMoveStage):
                // A NO to UID MOVE of several UIDs may still have moved some (RFC 6851 §3.3): ask which, never resend.
                if case let .moveMany(messages, toTrash) = pending.operation, let effect = pending.effect {
                    overlays[id]?.set(.queued, for: effect)
                    var check = MailTiming.Op(id: MailTiming.nextID(), kind: "verify-move-many", tapped: timing.tapped)
                    check.enqueued = MailTiming.now()
                    insert(PendingOperation(id: UUID(), operation: .verifyMany(messages, toTrash: toTrash, copied: false,
                                                                               recheck: false, refused: true),
                                            contentResult: nil, timing: check, effect: effect), into: run)
                    MailTiming.line("optimistic-verify op=\(timing.id) kind=\(timing.kind) acct=\(logName(id)) n=\(messages.count) reason=refused")
                }
            case let .failure(error):
                if pending.contentResult == nil {
                    if let effect = pending.effect, overlays[id]?.remove(effect) != nil {
                        MailTiming.line("optimistic-revert op=\(timing.id) kind=\(timing.kind) acct=\(logName(id)) reason=\(error.logCode)")
                    }
                    notify(id, refusalText(pending.operation, error, stage: connection.lastMoveStage, run: run, id: id), kind: "refused")
                }
                pending.contentResult?.resume(throwing: error)
            }
            let publishStart = MailTiming.now()
            publishInbox()
            if pending.contentResult == nil {
                // The server's answer for archive / trash / mark read; the list already showed the change at tap time.
                MailTiming.line("row-gone op=\(timing.id) kind=\(timing.kind) acct=\(logName(id)) result=\(performed) publish_ms=\(MailTiming.ms(since: publishStart)) total_tap_ms=\(MailTiming.ms(since: timing.tapped))")
            }
            if pending.operation.isBulk {
                refreshOlder(accountID: id)
                return true
            }
            // A silent STORE outside the loaded rows has no row for the badge overlay to adjust.
            if case .success = result, let message = pending.operation.message,
               !loaded(id).ids.contains(message.id) {
                switch pending.operation {
                case .markRead, .markUnread: return true
                default: break
                }
            }
        }
        return false
    }

    /// A refused bulk UID MOVE (nothing copied by a UIDPLUS fallback) may have moved part of the set.
    private static func mayBePartial(_ operation: Operation, _ error: MailFailure, stage: MailIMAP.MoveStage) -> Bool {
        guard case let .moveMany(messages, _) = operation, messages.count > 1, stage == .none else { return false }
        return error == .rejected || error == .offline
    }

    /// The notice for a refused action. A UIDPLUS move that got past UID COPY says so; if it also flagged the original
    /// \Deleted, the flag is taken off again (the original stays in the inbox).
    private func refusalText(_ operation: Operation, _ error: MailFailure, stage: MailIMAP.MoveStage, run: AccountRun,
                             id: String) -> String {
        switch operation {
        case let .moveMany(messages, _):
            if stage == .flagged {
                MailTiming.line("move-partial acct=\(logName(id)) stage=flagged undo=clear-deleted n=\(messages.count)")
                var timing = MailTiming.Op(id: MailTiming.nextID(), kind: "clear-deleted-many", tapped: MailTiming.now())
                timing.enqueued = timing.tapped
                insert(PendingOperation(id: UUID(), operation: .clearDeletedMany(messages), contentResult: nil, timing: timing), into: run)
                return operation.halfMoved
            }
            if stage == .copied { return operation.halfMoved }
        case let .archive(message), let .trash(message):
            if stage == .flagged {
                MailTiming.line("move-partial acct=\(logName(id)) stage=flagged undo=clear-deleted")
                var timing = MailTiming.Op(id: MailTiming.nextID(), kind: "clear-deleted", tapped: MailTiming.now())
                timing.enqueued = timing.tapped
                insert(PendingOperation(id: UUID(), operation: .clearDeleted(message), contentResult: nil, timing: timing), into: run)
                return operation.halfMoved
            }
            if stage == .copied {
                MailTiming.line("move-partial acct=\(logName(id)) stage=copied")
                return operation.halfMoved
            }
        default:
            break
        }
        return operation.refusal(error)
    }

    /// The connection failed while `pending` was on the wire. A repeatable action stops showing until it is sent again
    /// after reconnecting. A move is never resent (it could copy twice): the row stays hidden while Cala checks, after
    /// reconnecting, whether the message is still in the inbox (see Operation.verifyMove).
    private func lostAnswer(_ pending: PendingOperation, id: String, run: AccountRun, stage: MailIMAP.MoveStage, error: Error) {
        guard pending.contentResult == nil, let effect = pending.effect else { return }
        switch pending.operation {
        case .verifyMove, .verifyMany:
            overlays[id]?.set(.queued, for: effect)   // still checking: the row stays hidden
            return
        default: break
        }
        if pending.operation.isRepeatable {
            overlays[id]?.set(.held, for: effect)
            MailTiming.line("optimistic-hold op=\(pending.timing.id) kind=\(pending.timing.kind) acct=\(logName(id)) reason=connection-lost")
            publishInbox()
            return
        }
        if case let .moveMany(messages, toTrash) = pending.operation {
            if let index = run.pending.firstIndex(where: { $0.id == pending.id }) { run.pending[index].effect = nil }
            overlays[id]?.set(.queued, for: effect)
            var timedOut = false
            if case MailIMAPError.timedOut = error { timedOut = true }
            var timing = MailTiming.Op(id: MailTiming.nextID(), kind: "verify-move-many", tapped: pending.timing.tapped)
            timing.enqueued = MailTiming.now()
            let verify = PendingOperation(id: UUID(), operation: .verifyMany(messages, toTrash: toTrash,
                                                                             copied: stage == .copied || stage == .flagged,
                                                                             recheck: timedOut, refused: false),
                                          contentResult: nil, timing: timing, effect: effect)
            insert(verify, into: run)
            expireIfOffline(verify.id, id: id, run: run)
            MailTiming.line("optimistic-verify op=\(pending.timing.id) kind=\(pending.timing.kind) acct=\(logName(id)) n=\(messages.count) stage=\(stage) timed_out=\(timedOut)")
            return
        }
        guard let message = pending.operation.message else { return }
        var toTrash = false
        if case .trash = pending.operation { toTrash = true }
        // The check takes over the row's overlay entry; the lost move itself is dropped by failOperations.
        if let index = run.pending.firstIndex(where: { $0.id == pending.id }) { run.pending[index].effect = nil }
        overlays[id]?.set(.queued, for: effect)
        var timing = MailTiming.Op(id: MailTiming.nextID(), kind: "verify-move", tapped: pending.timing.tapped)
        timing.enqueued = MailTiming.now()
        // A UIDPLUS move may have copied (and flagged) already; a timed-out command may still be finished by the server.
        let copied = stage == .copied || stage == .flagged
        let timedOut: Bool
        if case MailIMAPError.timedOut = error { timedOut = true } else { timedOut = false }
        let verify = PendingOperation(id: UUID(),
                                      operation: .verifyMove(message, toTrash: toTrash, copied: copied, recheck: timedOut),
                                      contentResult: nil, timing: timing, effect: effect)
        insert(verify, into: run)
        expireIfOffline(verify.id, id: id, run: run)
        MailTiming.line("optimistic-verify op=\(pending.timing.id) kind=\(pending.timing.kind) acct=\(logName(id)) reason=connection-lost stage=\(stage) timed_out=\(timedOut)")
    }

    /// After a lost move answer is checked again later (timeouts only): the server may still have been finishing it.
    static var recheckDelay: Duration = .seconds(15)

    /// The bulk check found some of the messages still in the inbox: only those come back.
    private func settleUnmovedMany(_ pending: PendingOperation, states: [UInt32: MailIMAP.MoveCheck], id: String, run: AccountRun) {
        guard case let .verifyMany(messages, toTrash, copied, recheck, refused) = pending.operation, let effect = pending.effect else { return }
        if recheck {
            MailTiming.line("move-verified op=\(pending.timing.id) acct=\(logName(id)) moved=partial recheck=later")
            run.delayedMoveChecks[effect] = pending.operation
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.recheckDelay)
                guard let self, self.runs[id] === run,
                      run.delayedMoveChecks.removeValue(forKey: effect) != nil,
                      self.overlays[id]?.entries.contains(where: { $0.id == effect }) == true else { return }
                var timing = MailTiming.Op(id: MailTiming.nextID(), kind: "verify-move-many", tapped: pending.timing.tapped)
                timing.enqueued = MailTiming.now()
                let again = PendingOperation(id: UUID(), operation: .verifyMany(messages, toTrash: toTrash, copied: copied, recheck: false,
                                                                                refused: refused),
                                             contentResult: nil, timing: timing, effect: effect)
                self.insert(again, into: run)
                self.expireIfOffline(again.id, id: id, run: run)
                self.wake(run, cause: "operation")
            }
            return
        }
        let stillThere = messages.filter { (states[$0.uid] ?? .gone) != .gone }
        let gone = messages.filter { (states[$0.uid] ?? .gone) == .gone }
        if gone.isEmpty {
            overlays[id]?.remove(effect)
        } else {
            overlays[id]?.update(effect, effect: .hideMany(messageIDs: gone.map(\.id)))
            overlays[id]?.confirm(effect, latestStartedSync: syncStarted[id] ?? 0)
        }
        MailTiming.line("move-verified op=\(pending.timing.id) acct=\(logName(id)) moved=\(gone.count) still=\(stillThere.count)")
        if copied {
            let flagged = stillThere.filter { states[$0.uid] == .flaggedDeleted }
            if !flagged.isEmpty {
                var timing = MailTiming.Op(id: MailTiming.nextID(), kind: "clear-deleted-many", tapped: MailTiming.now())
                timing.enqueued = timing.tapped
                insert(PendingOperation(id: UUID(), operation: .clearDeletedMany(flagged), contentResult: nil, timing: timing), into: run)
            }
            notify(id, pending.operation.halfMoved(count: stillThere.count))
        } else if refused {
            let move = Operation.moveMany(stillThere, toTrash: toTrash)
            notify(id, stillThere.count == 1 ? (toTrash ? Operation.trash(stillThere[0]) : Operation.archive(stillThere[0])).refusal(.rejected)
                                             : move.refusal(.rejected))
        } else {
            notify(id, pending.operation.notDone(count: stillThere.count))
        }
    }

    /// The check found the message still in the inbox.
    private func settleUnmoved(_ pending: PendingOperation, state: MailIMAP.MoveCheck, id: String, run: AccountRun) {
        guard case let .verifyMove(message, toTrash, copied, recheck) = pending.operation else { return }
        if recheck, let effect = pending.effect {
            // Timed out, so the server may still complete the move: keep the row hidden and look once more later.
            MailTiming.line("move-verified op=\(pending.timing.id) acct=\(logName(id)) moved=false recheck=later")
            run.delayedMoveChecks[effect] = pending.operation
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.recheckDelay)
                guard let self, self.runs[id] === run,
                      run.delayedMoveChecks.removeValue(forKey: effect) != nil,
                      self.overlays[id]?.entries.contains(where: { $0.id == effect }) == true else { return }
                var timing = MailTiming.Op(id: MailTiming.nextID(), kind: "verify-move", tapped: pending.timing.tapped)
                timing.enqueued = MailTiming.now()
                let again = PendingOperation(id: UUID(),
                                             operation: .verifyMove(message, toTrash: toTrash, copied: copied, recheck: false),
                                             contentResult: nil, timing: timing, effect: effect)
                self.insert(again, into: run)
                self.expireIfOffline(again.id, id: id, run: run)
                self.wake(run, cause: "operation")
            }
            return
        }
        if let effect = pending.effect { overlays[id]?.remove(effect) }
        MailTiming.line("move-verified op=\(pending.timing.id) acct=\(logName(id)) moved=false copied=\(copied) deleted_flag=\(state == .flaggedDeleted)")
        guard copied else {
            notify(id, pending.operation.notDone)
            return
        }
        // A copy is already in the target mailbox; the original stays. If it was flagged \Deleted, take that off.
        if state == .flaggedDeleted {
            var timing = MailTiming.Op(id: MailTiming.nextID(), kind: "clear-deleted", tapped: MailTiming.now())
            timing.enqueued = timing.tapped
            insert(PendingOperation(id: UUID(), operation: .clearDeleted(message), contentResult: nil, timing: timing), into: run)
        }
        notify(id, pending.operation.halfMoved)
    }

    /// `afterDisconnect`: actions not sent yet, and repeatable ones, survive the reconnect; a move that was on the wire
    /// does not (lostAnswer handed its row to a check). `keepContent`: the reconnect is immediate, so opens wait for it
    /// (each is tried at most twice) instead of failing. `announce`: a notice says that dropped actions weren't made.
    private func failOperations(in run: AccountRun, id: String, with error: MailFailure, afterDisconnect: Bool = false,
                                keepContent: Bool = false, announce: Bool = false) {
        defer { run.inFlight = nil }
        var dropped: [Operation] = []
        /// Moves the server may already have done (on the wire, or being checked): "check the inbox", not "not made".
        var unknown: [Operation] = []
        run.pending.removeAll { pending in
            if afterDisconnect {
                if pending.contentResult == nil {
                    if pending.operation.isRepeatable || run.inFlight != pending.id { return false }
                } else if keepContent && pending.attempts < 2 {
                    return false
                }
            }
            if let effect = pending.effect, overlays[id]?.remove(effect) != nil {
                MailTiming.line("optimistic-revert op=\(pending.timing.id) kind=\(pending.timing.kind) acct=\(logName(id)) reason=\(error.logCode)")
                var mayHaveHappened = pending.id == run.inFlight && !pending.operation.isRepeatable
                switch pending.operation {
                case .verifyMove, .verifyMany: mayHaveHappened = true
                default: break
                }
                if mayHaveHappened {
                    unknown.append(pending.operation)
                } else if pending.attempts == 0 {
                    dropped.append(pending.operation)
                }
            }
            pending.contentResult?.resume(throwing: error)
            return true
        }
        if !afterDisconnect {
            for (effect, operation) in run.delayedMoveChecks.sorted(by: { $0.key < $1.key }) {
                if overlays[id]?.remove(effect) != nil { unknown.append(operation) }
            }
            run.delayedMoveChecks.removeAll()
        }
        guard announce else { return }
        for operation in unknown { notify(id, operation.unconfirmed, kind: "unconfirmed") }
        if !dropped.isEmpty { notify(id, Self.stoppedNotice, kind: "stopped") }
    }

    private func publishInbox() {
        var combined: [MailMessage] = []
        var counts: [String: Int] = [:]
        for account in accounts where account.enabled {
            guard let window = snapshots[account.id] else { continue }
            let snapshot = MailInboxSnapshot(validity: window.validity, messages: loadedRows(account.id),
                                             unread: window.unread, canArchive: window.canArchive)
            let shown = overlays[account.id]?.apply(to: snapshot)
                ?? MailOverlay.Result(messages: snapshot.messages, unread: snapshot.unread)
            combined.append(contentsOf: shown.messages)
            counts[account.id] = shown.unread
        }
        combined.sort {
            if $0.date != $1.date { return $0.date > $1.date }
            if $0.accountID != $1.accountID { return $0.accountID < $1.accountID }
            return $0.uid > $1.uid
        }
        unreadByAccount = counts
        let synced = Set(counts.keys)
        if syncedAccounts != synced { syncedAccounts = synced }
        if messages != combined { messages = combined }
        let total = counts.values.reduce(0, +)
        if unreadCount != total { unreadCount = total }
    }

    /// A reconnect must use the provider and credential from the same account edit.
    private func waitForCredentialChange(_ id: String) async throws {
        if credentialChanges[id] != nil {
            await beginCredentialChange(id)
            finishCredentialChange(id)
        }
        try Task.checkCancellation()
    }

    private func beginCredentialChange(_ id: String) async {
        if credentialChanges[id] == nil {
            credentialChanges[id] = []
        } else {
            await withCheckedContinuation { credentialChanges[id]!.append($0) }
        }
    }

    private func finishCredentialChange(_ id: String) {
        if credentialChanges[id]?.isEmpty == false {
            credentialChanges[id]!.removeFirst().resume()
            return
        }
        credentialChanges[id] = nil
        guard credentialChanges.isEmpty, let done = onCredentialsSettled else { return }
        onCredentialsSettled = nil
        done()
    }

    /// Keep the app alive through a save or rollback, including changes already waiting their turn.
    func deferQuitIfSaving(_ done: @escaping () -> Void) -> Bool {
        guard !credentialChanges.isEmpty else { return false }
        if onCredentialsSettled == nil { onCredentialsSettled = done }
        return true
    }

    private func changeCredential(for id: String, to password: String?, update: (inout [MailAccount]) -> Void) async throws {
        let previous = try await Task.detached { [readCurrentCredential, writeCredential] in
            let previous = try readCurrentCredential(id)
            try writeCredential(password, id)
            return previous
        }.value
        var updated = accounts
        update(&updated)
        do {
            try save(updated)
        } catch {
            try await Task.detached { [writeCredential] in try writeCredential(previous, id) }.value
            throw error
        }
        accounts = updated
    }

    private func save(_ accounts: [MailAccount]) throws {
        guard let accountsURL else { throw MailFailure.accountsFile }
        do {
            try FileManager.default.createDirectory(at: accountsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(accounts).write(to: accountsURL, options: .atomic)
        } catch {
            throw MailFailure.accountsFile
        }
    }

    private nonisolated static func normalize(_ email: String) -> String {
        email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func clampedColor(_ index: Int) -> Int { min(5, max(0, index)) }
}

/// Mail passwords live in the Keychain (service "Cala Mail"), but Cala never touches them itself: every read and write
/// goes through Contents/Helpers/cala-keychain (source in Helpers/cala-keychain). That helper is signed once and shipped
/// unchanged, so the Keychain keeps trusting it across Cala updates, while Cala's own ad-hoc signature changes with
/// every build. The request travels on stdin and the password on stdin/stdout, never in argv or the environment.
enum MailKeychain {
    private enum Exit: Int32 { case ok = 0, notFound = 1, denied = 2, refused = 77, unverified = 78 }

    // UpdateService publishes this flag on main. The helper can finish on a Mail worker.
    private static let updateRestart = OSAllocatedUnfairLock(initialState: false)
    static var isRestartingForUpdate: Bool {
        get { updateRestart.withLock { $0 } }
        set { updateRestart.withLock { $0 = newValue } }
    }

    static var helperURL: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/cala-keychain") }

    /// The helper's cdhash: the Keychain prompts again only when this changes (see MailKeychainGate).
    static var helperIdentity: String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(helperURL as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, [], &info) == errSecSuccess,
              let unique = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data else { return nil }
        return "helper-" + unique.map { String(format: "%02x", $0) }.joined()
    }

    /// `context` prefixes the debug log lines ("mail", "projects"); it never contains the id or a secret.
    static func password(for id: String, context: String = "mail") throws -> String? {
        let (status, output) = try run("get", id, context: context)
        if status == Exit.notFound.rawValue { return nil }
        // Deny / Cancel on the macOS prompt, or no way to show it: retrying would only ask again every few seconds.
        if status == Exit.denied.rawValue { throw MailFailure.keychainDenied }
        try refusal(status)
        guard status == Exit.ok.rawValue, let password = String(data: output, encoding: .utf8) else { throw MailFailure.keychain }
        return password
    }

    static func set(_ password: String?, for id: String, context: String = "mail") throws {
        guard let password else {
            let (status, _) = try run("delete", id, context: context)
            try refusal(status)
            guard status == Exit.ok.rawValue || status == Exit.notFound.rawValue else { throw MailFailure.keychain }
            return
        }
        let (status, _) = try run("set", id, secret: Data(password.utf8), context: context)
        try refusal(status)
        guard status == Exit.ok.rawValue else { throw MailFailure.keychain }
    }

    private static func refusal(_ status: Int32) throws {
        if status == Exit.refused.rawValue {
            throw isRestartingForUpdate ? MailFailure.updateRestart : MailFailure.keychainRestart
        }
        if status == Exit.unverified.rawValue { throw MailFailure.keychainUnverified }
    }

    /// Blocks the calling thread while macOS may show its prompt, as SecItem calls did. It does not spin the run loop
    /// (unlike `waitUntilExit`), so nothing else runs re-entrantly on the main thread meanwhile.
    private static func run(_ command: String, _ id: String, secret: Data? = nil, context: String) throws -> (Int32, Data) {
        guard !id.contains("\n"), !id.contains("\r") else { throw MailFailure.keychain }
        let process = Process(), input = Pipe(), output = Pipe(), errors = Pipe()
        process.executableURL = helperURL
        process.arguments = []
        process.environment = [:]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch {
            log("\(context): Keychain helper did not start: \(error.localizedDescription)")
            throw MailFailure.keychain
        }
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        var request = Data("\(command)\n\(id)\n".utf8)
        if let secret { request.append(secret) }
        // A helper that exits early (it refused the caller) closes the pipe; the exit status says why.
        try? input.fileHandleForWriting.write(contentsOf: request)
        request.resetBytes(in: 0..<request.count)
        try? input.fileHandleForWriting.close()
        let result = output.fileHandleForReading.readDataToEndOfFile()
        let message = errors.fileHandleForReading.readDataToEndOfFile()
        exited.wait()
        try? output.fileHandleForReading.close()
        try? errors.fileHandleForReading.close()
        let status = process.terminationStatus
        let updateRestart = status == Exit.refused.rawValue && isRestartingForUpdate
        if !updateRestart && (status > Exit.denied.rawValue || process.terminationReason != .exit) {
            let text = String(decoding: message.prefix(300), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            log("\(context): Keychain helper \(command) failed (\(status)): \(text)")
        }
        return (process.terminationReason == .exit ? status : -1, result)
    }
}

enum MailFailure: LocalizedError {
    case invalidEmail, invalidAppPassword, authenticationFailed, appPasswordRequired, blocked, offline, timedOut
    /// The Keychain helper refused this process, typically because Cala.app was replaced while this copy kept running.
    case keychainRestart, updateRestart
    /// The Keychain helper could not confirm who called it (an OS check failed; Developer ID builds only).
    case keychainUnverified
    /// The helper's own item vanished for an account already moved: explain the coming macOS windows, then read again.
    case keychainNeedsNotice
    /// An address starting with "v2:", which Cala reserves for its own Keychain entries.
    case reservedEmail
    case accountsFile, keychain, keychainDenied, unavailable, staleMessage, missingMailbox, moveUnsupported, rejected, responseTooLarge, messageTooLarge, cancelled
    /// An attachment's bytes could not be decoded.
    case undecodable
    /// An attachment arrived shorter than the server said it was.
    case incomplete

    static func from(_ error: Error) -> Self {
        if let failure = error as? Self { return failure }
        if error is CancellationError { return .cancelled }
        switch error as? MailIMAPError {
        case .server(.authenticationFailed): return .authenticationFailed
        case .server(.appPasswordRequired): return .appPasswordRequired
        case .server(.blocked): return .blocked
        case .responseTooLarge: return .responseTooLarge
        case .messageTooLarge: return .messageTooLarge
        case .undecodable: return .undecodable
        case .rejected: return .rejected
        case .moveUnsupported: return .moveUnsupported
        case .timedOut: return .timedOut
        case .staleMessage: return .staleMessage
        case .missingMailbox: return .missingMailbox
        default: return .offline
        }
    }

    var requiresUserAction: Bool {
        switch self {
        case .authenticationFailed, .appPasswordRequired, .blocked, .keychainDenied, .keychainRestart, .updateRestart, .keychainUnverified: return true
        default: return false
        }
    }

    var status: MailAccountStatus {
        let message = localizedDescription
        switch self {
        case .authenticationFailed, .appPasswordRequired, .keychainDenied: return .authFailed(message)
        case .blocked, .keychainRestart, .updateRestart, .keychainUnverified: return .blocked(message)
        default: return .offline(message)
        }
    }

    /// Error class for the debug log (no addresses, passwords or server text).
    var logCode: String { String(describing: self) }

    var errorDescription: String? {
        switch self {
        case .invalidEmail:
            return tx("Enter a valid email address.", "Introduce una dirección de correo válida.")
        case .invalidAppPassword:
            return tx("This doesn’t look like an app password. Use the 16-letter code your mail provider generated for Cala.",
                      "Esto no parece una contraseña de aplicación. Usa el código de 16 letras que tu proveedor de correo generó para Cala.")
        case .authenticationFailed, .appPasswordRequired:
            return tx("Cala needs an app password to sign in. Create a new one in your mail account’s security settings and try again.",
                      "Cala necesita una contraseña de aplicación para iniciar sesión. Crea una nueva en la configuración de seguridad de tu cuenta de correo y vuelve a intentarlo.")
        case .blocked:
            return tx("Your mail provider blocked IMAP or app password access. For a work account, ask your administrator to enable access.",
                      "Tu proveedor de correo bloqueó el acceso por IMAP o mediante contraseñas de aplicación. Si es una cuenta de trabajo, pide a tu administrador que habilite el acceso.")
        case .offline:
            return tx("Cala couldn’t connect to the mail server. Try again in a moment.",
                      "Cala no pudo conectarse al servidor de correo. Vuelve a intentarlo en un momento.")
        case .timedOut:
            return tx("The mail server took too long to respond. Try again in a moment.",
                      "El servidor de correo tardó demasiado en responder. Vuelve a intentarlo en un momento.")
        case .accountsFile:
            return tx("Cala couldn’t save the mail accounts.", "Cala no pudo guardar las cuentas de correo.")
        case .keychain:
            return tx("Cala couldn’t access the app password in Keychain.",
                      "Cala no pudo acceder a la contraseña de aplicación en el Llavero.")
        case .keychainDenied:
            return tx("macOS didn’t let Cala read the app password from the Keychain. Press Refresh and choose “Always Allow”.",
                      "macOS no dejó que Cala leyera la contraseña de aplicación del Llavero. Pulsa Actualizar y elige «Permitir siempre».")
        case .updateRestart:
            return tx("Restarting to finish the update", "Reiniciando para terminar la actualización")
        case .keychainRestart:
            return tx("Restart Cala to refresh its Keychain access.", "Reinicia Cala para actualizar el acceso al llavero.")
        case .keychainNeedsNotice:
            return tx("macOS will ask for Keychain access again.", "macOS volverá a pedir acceso al Llavero.")
        case .reservedEmail:
            return tx("Addresses that start with “v2:” can’t be used: Cala reserves that prefix for its Keychain entries.",
                      "No se pueden usar direcciones que empiecen por «v2:»: Cala reserva ese prefijo para sus entradas del Llavero.")
        case .keychainUnverified:
            return tx("macOS couldn’t confirm that the Keychain request came from Cala. Restart your Mac; if it keeps happening, reinstall Cala.",
                      "macOS no pudo confirmar que la petición al Llavero venía de Cala. Reinicia tu Mac; si se repite, reinstala Cala.")
        case .unavailable:
            return tx("This mail account is paused or unavailable.", "Esta cuenta de correo está en pausa o no está disponible.")
        case .staleMessage:
            return tx("This message is no longer available in the inbox.", "Este mensaje ya no está disponible en Recibidos.")
        case .missingMailbox:
            return tx("The mail server didn’t report the mailbox needed to move this message.",
                      "El servidor de correo no indicó el buzón necesario para mover este mensaje.")
        case .messageTooLarge:
            return tx("This message exceeds Cala’s 25 MB limit. Open it in your web inbox.",
                      "Este mensaje supera el límite de 25 MB de Cala. Ábrelo en tu bandeja web.")
        case .responseTooLarge:
            return tx("This response is too large to display in Cala. Open your inbox in the browser.",
                      "Esta respuesta es demasiado grande para mostrarla en Cala. Abre tu bandeja de entrada en el navegador.")
        case .moveUnsupported:
            return tx("The mail server did not offer a way to move just this message.", "El servidor de correo no ofreció una forma de mover solo este mensaje.")
        case .rejected:
            return tx("The mail server declined the operation. Refresh and try again.", "El servidor de correo rechazó la operación. Actualiza y vuelve a intentarlo.")
        case .cancelled:
            return tx("The mail operation was cancelled.", "Se canceló la operación de correo.")
        case .undecodable:
            return tx("Its contents couldn’t be decoded.", "Su contenido no se pudo decodificar.")
        case .incomplete:
            return tx("The server sent only part of it. Try again.", "El servidor envió solo una parte. Vuelve a intentarlo.")
        }
    }
}
