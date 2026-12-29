import Foundation
import Network
import os

enum MailIMAPError: Error {
    case server(MailServerError)
    case disconnected, timedOut, invalidResponse, missingMailbox, staleMessage, moveUnsupported, rejected, responseTooLarge, messageTooLarge
    /// The server did not acknowledge DONE in time (see MailIMAP.doneAckTimeout): the connection is silently dead.
    case linkDead
    /// An attachment's bytes could not be decoded from their transfer encoding.
    case undecodable
}

struct MailInboxSnapshot {
    let validity: UInt32
    var messages: [MailMessage]
    var unread: Int
    var canArchive: Bool
    /// Rows whose preview was not finished (the sync stepped aside): read again by the next sync.
    var incomplete: Set<UInt32> = []
}

protocol MailIMAPTransport {
    func start()
    func close()
    func interrupt()
    func send(_ text: String)
    func receive(until deadline: DispatchTime, interruptible: Bool) async throws -> MailIMAPResponse?
    /// True once (then cleared) after the network path lost viability or a better path appeared: the link should be probed.
    func takeLinkSuspect() -> Bool
    /// The current path is Low Data Mode or expensive (cellular, personal hotspot): skip background downloads.
    var isConstrainedPath: Bool { get }
    /// Bytes read from the network so far: a long reply that keeps arriving is not a stalled one.
    var receivedByteCount: Int { get }
}

extension MailIMAPTransport {
    func takeLinkSuspect() -> Bool { false }
    var isConstrainedPath: Bool { false }
    var receivedByteCount: Int { 0 }
}

/// Which command stream a connection uses. The two differ only in read-only commands; delete, archive and the flag
/// writes are the same commands in both.
struct MailIMAPTuning: Equatable {
    /// One LIST per connection (re-listed once when the cached mailbox is missing or a move is refused).
    var cachesMailboxList: Bool
    /// Syncs fetch UID FLAGS for the newest messages and headers only for UIDs not seen before.
    var incrementalSync: Bool
    /// Opening a message fetches RFC822.SIZE with BODYSTRUCTURE, then only its text and inline-image parts.
    var partialBodies: Bool
    /// Bodies of the top rows may be downloaded ahead of time.
    var prefetch: Bool

    static let fast = MailIMAPTuning(cachesMailboxList: true, incrementalSync: true, partialBodies: true, prefetch: true)
    /// The original stream (a LIST before every move, RFC822.SIZE then BODY.PEEK[], a full FETCH every sync), which the
    /// transcript checks pin. Injected transports use it unless they ask for `.fast`.
    static let conservative = MailIMAPTuning(cachesMailboxList: false, incrementalSync: false, partialBodies: false, prefetch: false)
}

/// The account worker owns the command stream. Only close and requestRefresh can be called concurrently.
final class MailIMAP {
    private static let header = "HEADER.FIELDS (FROM SUBJECT DATE CONTENT-TYPE CONTENT-TRANSFER-ENCODING CONTENT-DISPOSITION)"
    private static let previewSize = 16 * 1024
    private static let extendedPreviewSize = 256 * 1024
    /// BODYSTRUCTURE-guided second look at a preview: one part, from its start.
    private static let partPreviewSize = 32 * 1024
    fileprivate static let messageSizeLimit = 25 * 1024 * 1024
    /// One response may carry a 50 MB attachment, base64-encoded.
    fileprivate static let responseSizeLimit = 72 * 1024 * 1024
    private static let commandTimeout = MailLink.commandTimeout
    private static let seenRetryDelayMS = 150
    /// Body downloads (fast tuning) fail only after this long without a single byte, however long the whole reply takes.
    static let bodyStallMS = 20_000

    /// How far a move got before the server refused a step (UIDPLUS servers move in three commands).
    enum MoveStage: Equatable {
        case none
        /// UID COPY succeeded: a copy is in the target mailbox, the original is untouched.
        case copied
        /// UID STORE \Deleted succeeded too: the original is flagged but still in the inbox.
        case flagged
        case done
    }

    private let socket: MailIMAPTransport
    private let provider: MailProvider
    private let seenRetryPause: () async throws -> Void
    let tuning: MailIMAPTuning

    convenience init(provider: MailProvider = .gmail) {
        self.init(socket: MailIMAPSocket(host: provider.host, port: provider.port), provider: provider, tuning: .fast)
    }

    init(socket: MailIMAPTransport, provider: MailProvider = .gmail, tuning: MailIMAPTuning = .conservative,
         seenRetryPause: @escaping () async throws -> Void = { try await Task.sleep(for: .milliseconds(MailIMAP.seenRetryDelayMS)) }) {
        self.socket = socket
        self.provider = provider
        self.tuning = tuning
        self.seenRetryPause = seenRetryPause
    }
    private var nextTag = 0
    private var capabilities: Set<String> = []
    private var supportsIdle = false
    private var exists = 0
    private var validity: UInt32?
    private var mailboxReadOnly = false
    private var revision = 0
    private var archiveAvailable: Bool?
    private var mailboxCache: [MailIMAPMailbox]?
    /// While our own FETCH runs, its answers are not news about the mailbox. A FETCH counts as an answer when it is for
    /// one of the requested UIDs (or sequence numbers) and, if it carries FLAGS, FLAGS were requested.
    private var solicitedFetch: (uids: Set<UInt32>?, sequences: ClosedRange<Int>?, flags: Bool)?
    /// Smoothed round trip of small commands, in milliseconds (0 until measured).
    private var roundTripMS = 0
    /// The last command failed because the server answered it NO or BAD (the connection is fine).
    var lastCommandRefused: Bool { lastRefusal != nil }
    private var lastRefusal: (status: String, code: String?, readOnly: Bool)?
    private(set) var lastMoveStage = MoveStage.none
    /// Tags of read-only commands given up on after a timeout: their late tagged answers are skipped.
    private var abandonedTags: Set<String> = []
    /// Set while prefetch runs: true when the person is waiting for something, so a slow download is given up.
    private var abandonCheck: (() -> Bool)?
    /// Set while an attachment downloads: told how far the reply got after every wait slice.
    private var progressHook: (() -> Void)?
    /// A background body download never takes longer than this in total, however slowly bytes keep arriving.
    static let prefetchCapSeconds = 60
    // Latency instrumentation (mail-timing log lines only; no behaviour depends on these).
    /// Set by MailService: whose lines these are ("acct=... op=N" / "sync=N" / "signin" / "idle").
    var timingContext = ""
    /// Set by MailService before synchronize: why it runs.
    var timingReason = ""
    /// How the last waitForInboxChange ended: change, poll, interrupt, idle-change, idle-renew, idle-server-end, link-check.
    private(set) var wakeOutcome = ""
    private var bytesReceived = 0
    private var bytesTotal = 0
    private var quietCommands = (count: 0, ms: 0, bytes: 0)

    /// Bumped whenever the server reports a change to the mailbox (EXISTS, EXPUNGE, flag FETCH).
    var changeRevision: Int { revision }
    var isConstrainedPath: Bool { socket.isConstrainedPath }
    var currentValidity: UInt32? { validity }

    /// How long DONE may take: never less than MailLink.doneAckTimeout, four round trips on a slow link.
    var doneAckTimeoutMS: Int { max(MailLink.doneAckTimeout * 1000, 4 * roundTripMS) }

    func close() { socket.close() }
    func requestRefresh() { socket.interrupt() }

    func open(email: String, password: String) async throws {
        try Task.checkCancellation()
        socket.start()
        let deadline = DispatchTime.now() + .seconds(Self.commandTimeout)
        let greeting = try await read(until: deadline)
        guard greeting.line.uppercased().split(separator: " ").starts(with: ["*", "OK"]) else { throw Self.serverError(greeting) }

        let username = provider.username(for: email)
        let secret = try Self.quote(password)
        do {
            _ = try await command("LOGIN \(Self.quote(username)) \(secret)", until: deadline)
        } catch MailIMAPError.server(.authenticationFailed) where username != email {
            _ = try await command("LOGIN \(Self.quote(email)) \(secret)", until: deadline)
        }
        for response in try await command("CAPABILITY") {
            let words = response.line.uppercased().split(separator: " ")
            if words.starts(with: ["*", "CAPABILITY"]) {
                capabilities.formUnion(words.dropFirst(2).map(String.init))
            }
        }
        supportsIdle = capabilities.contains("IDLE")
        _ = try await command("SELECT INBOX")
        guard validity != nil else { throw MailIMAPError.invalidResponse }
    }

    func synchronize(accountID: String) async throws -> MailInboxSnapshot {
        guard let snapshot = try await synchronize(accountID: accountID, known: nil, shouldYield: nil) else {
            throw MailIMAPError.invalidResponse
        }
        return snapshot
    }

    /// One inbox snapshot. `known`: messages read before (incremental tuning only). Returns nil, having changed nothing,
    /// when `shouldYield` asks it to step aside between two commands (the person is waiting for something else).
    func synchronize(accountID: String, known: MailKnownMessages?, shouldYield: (() -> Bool)?) async throws -> MailInboxSnapshot? {
        let syncStart = MailTiming.now()
        bytesTotal = 0
        quietCommands = (0, 0, 0)
        let mode = tuning.incrementalSync ? "incremental" : "full"
        MailTiming.line("sync-start \(timingContext) reason=\(timingReason) mode=\(mode)")
        func yielded(_ step: String) -> Bool {
            guard shouldYield?() == true else { return false }
            MailTiming.line("sync-yield \(timingContext) step=\(step) ms=\(MailTiming.ms(since: syncStart))")
            return true
        }
        if archiveAvailable == nil && supportsMove {
            do {
                let boxes = try await listMailboxes()
                archiveAvailable = MailIMAPMailbox.archive(in: boxes, provider: provider) != nil
            } catch MailIMAPError.rejected {
                archiveAvailable = false
            }
        }
        _ = try await command("NOOP")
        guard let validity else { throw MailIMAPError.invalidResponse }
        if yielded("noop") { return nil }
        let startRevision = revision
        let result: SyncRows?
        if tuning.incrementalSync {
            result = try await incrementalMessages(accountID: accountID, validity: validity, known: known, yielded: yielded)
        } else {
            result = try await fullMessages(accountID: accountID, validity: validity, yielded: yielded)
        }
        guard let result else { return nil }
        // If the mailbox changed mid-snapshot, take another pass before waiting for IDLE.
        if revision != startRevision { requestRefresh() }
        let latest = result.messages.values.sorted { $0.uid > $1.uid }.prefix(MailLink.window)
        if quietCommands.count > 0 {
            MailTiming.line("sync-extended-previews \(timingContext) n=\(quietCommands.count) ms=\(quietCommands.ms) bytes=\(quietCommands.bytes)")
        }
        MailTiming.line("sync-done \(timingContext) reason=\(timingReason) mode=\(mode) total_ms=\(MailTiming.ms(since: syncStart)) bytes=\(bytesTotal) messages=\(latest.count) fetched_headers=\(result.fetched) unread=\(result.unseen.count) incomplete=\(result.incomplete.count) deleted_hidden=\(result.deletedHidden)")
        return MailInboxSnapshot(validity: validity, messages: Array(latest), unread: result.unseen.count,
                                 canArchive: archiveAvailable == true, incomplete: result.incomplete)
    }

    private struct SyncRows {
        var messages: [UInt32: MailMessage]
        var unseen: Set<UInt32>
        var fetched: Int
        var incomplete: Set<UInt32> = []
        var deletedHidden = 0
    }

    /// The original sync: headers and a 16 KB preview of the newest 25, a 256 KB second try per empty preview.
    private func fullMessages(accountID: String, validity: UInt32, yielded: (String) -> Bool) async throws -> SyncRows? {
        var headers: [MailIMAPFetch] = []
        if exists > 0 {
            let first = max(1, exists - 24)
            let fields = "UID INTERNALDATE\(gmailIDs) BODY.PEEK[\(Self.header)] BODY.PEEK[TEXT]<0.\(Self.previewSize)>"
            let responses = try await command("FETCH \(first):* (\(fields))")
            headers = responses.compactMap { response in
                let fetch = response.fetch
                return fetch?.body(Self.header) == nil ? nil : fetch
            }
        }
        if yielded("headers") { return nil }
        let unseen = try await unseenUIDs()
        var messages: [UInt32: MailMessage] = [:]
        for fetch in headers {
            guard let uid = fetch.uid, uid > 0, let header = fetch.body(Self.header) else { continue }
            let fields = MailMIME.headers(header)
            var snippet = ""
            if let preview = fetch.body("TEXT", partial: true) {
                snippet = MailMIME.snippet(preview, headers: fields)
                if snippet.isEmpty && preview.count == Self.previewSize {
                    if yielded("previews") { return nil }
                    let responses = try await command("UID FETCH \(uid) (UID BODY.PEEK[TEXT]<0.\(Self.extendedPreviewSize)>)", quiet: true)
                    if let extended = responses.lazy.compactMap(\.fetch)
                        .first(where: { $0.uid == uid && $0.body("TEXT", partial: true) != nil })?
                        .body("TEXT", partial: true) {
                        snippet = MailMIME.snippet(extended, headers: fields)
                    }
                }
            }
            messages[uid] = Self.message(fetch, uid: uid, fields: fields, snippet: snippet, accountID: accountID,
                                         validity: validity, unread: unseen.contains(uid))
        }
        return SyncRows(messages: messages, unseen: unseen, fetched: headers.count)
    }

    /// UID FLAGS for the newest 25, headers and previews only for UIDs not seen before (same validity), and one
    /// BODYSTRUCTURE-guided look at a single text part for previews whose first 16 KB had nothing readable. Rows flagged
    /// \Deleted (a move that could not finish expunging) are left out.
    private func incrementalMessages(accountID: String, validity: UInt32, known: MailKnownMessages?,
                                     yielded: (String) -> Bool) async throws -> SyncRows? {
        var window: [UInt32] = []
        var deleted: Set<UInt32> = []
        func readFlags(_ sequences: ClosedRange<Int>, _ set: String) async throws {
            let fetches = try await solicited(sequences: sequences, flags: true) {
                try await command("FETCH \(set) (UID FLAGS)")
            }.compactMap(\.fetch)
            for fetch in fetches {
                // Only answers to this command carry FLAGS; a late reply to an abandoned body fetch does not.
                guard let uid = fetch.uid, fetch.hasFlags else { continue }
                if fetch.flags.contains("\\DELETED") { deleted.insert(uid) } else { window.append(uid) }
            }
        }
        if let range = MailSyncPlanner.window(exists: exists) {
            try await readFlags(range.lowerBound...Int.max, "\(range.lowerBound):*")
            // Every one of them flagged \Deleted: look further back for rows to list, up to four windows more.
            var first = range.lowerBound
            for _ in 0..<4 where window.isEmpty && !deleted.isEmpty {
                guard let earlier = MailSyncPlanner.window(exists: first - 1) else { break }
                if yielded("window") { return nil }
                try await readFlags(earlier, "\(earlier.lowerBound):\(earlier.upperBound)")
                first = earlier.lowerBound
            }
        }
        let plan = MailSyncPlanner.plan(window: window, known: known, validity: validity)
        if yielded("window") { return nil }
        var headers: [MailIMAPFetch] = []
        if !plan.missing.isEmpty {
            let fields = "UID INTERNALDATE\(gmailIDs) BODY.PEEK[\(Self.header)] BODY.PEEK[TEXT]<0.\(Self.previewSize)>"
            headers = try await solicited(uids: plan.missing) {
                try await command("UID FETCH \(MailSyncPlanner.uidSet(plan.missing)) (\(fields))")
            }.compactMap { response in
                let fetch = response.fetch
                return fetch?.body(Self.header) == nil ? nil : fetch
            }
            if yielded("headers") { return nil }
        }
        // Rows left out of the list don't count as unread either.
        let unseen = try await unseenUIDs().subtracting(deleted)
        var rows = SyncRows(messages: [:], unseen: unseen, fetched: headers.count, deletedHidden: deleted.count)
        for uid in plan.known {
            guard var message = known?.message(uid) else { continue }
            message.unread = unseen.contains(uid)
            rows.messages[uid] = message
        }
        var emptyPreviews: [UInt32: [String: String]] = [:]
        for fetch in headers {
            guard let uid = fetch.uid, uid > 0, plan.missing.contains(uid), let header = fetch.body(Self.header) else { continue }
            let fields = MailMIME.headers(header)
            var snippet = ""
            if let preview = fetch.body("TEXT", partial: true) {
                snippet = MailMIME.snippet(preview, headers: fields)
                if snippet.isEmpty && preview.count == Self.previewSize { emptyPreviews[uid] = fields }
            }
            rows.messages[uid] = Self.message(fetch, uid: uid, fields: fields, snippet: snippet, accountID: accountID,
                                              validity: validity, unread: unseen.contains(uid))
        }
        if !emptyPreviews.isEmpty {
            if yielded("previews") {
                // Shown without a preview for now; the next sync fetches these rows again.
                rows.incomplete = Set(emptyPreviews.keys)
            } else {
                for (uid, snippet) in try await partPreviews(Array(emptyPreviews.keys)) {
                    guard let message = rows.messages[uid] else { continue }
                    rows.messages[uid] = message.withSnippet(snippet)
                }
            }
        }
        return rows
    }

    /// One BODYSTRUCTURE fetch for all of `uids`, then one partial fetch per distinct text part.
    private func partPreviews(_ uids: [UInt32]) async throws -> [UInt32: String] {
        let started = MailTiming.now()
        let bytesBefore = bytesTotal
        let structures = try await solicited(uids: uids) {
            try await command("UID FETCH \(MailSyncPlanner.uidSet(uids)) (UID BODYSTRUCTURE)")
        }
        var groups: [String: [(uid: UInt32, part: MailBodyPart)]] = [:]
        for fetch in structures.compactMap(\.fetch) {
            guard let uid = fetch.uid, uids.contains(uid), let structure = fetch.bodyStructure,
                  let part = MailPartPlan.previewPart(structure) else { continue }
            groups[part.section, default: []].append((uid, part))
        }
        var snippets: [UInt32: String] = [:]
        for (section, members) in groups.sorted(by: { $0.key < $1.key }) {
            let set = MailSyncPlanner.uidSet(members.map(\.uid))
            let responses = try await solicited(uids: members.map(\.uid)) {
                try await command("UID FETCH \(set) (UID BODY.PEEK[\(section)]<0.\(Self.partPreviewSize)>)", quiet: true)
            }
            for fetch in responses.compactMap(\.fetch) {
                guard let uid = fetch.uid, let member = members.first(where: { $0.uid == uid }),
                      let bytes = fetch.body(section, partial: true) else { continue }
                let snippet = MailMIME.snippet(bytes, headers: MailPartPlan.headerFields(for: member.part))
                if !snippet.isEmpty { snippets[uid] = snippet }
            }
        }
        MailTiming.line("sync-part-previews \(timingContext) n=\(uids.count) parts=\(groups.count) found=\(snippets.count) ms=\(MailTiming.ms(since: started)) bytes=\(bytesTotal - bytesBefore)")
        return snippets
    }

    private var gmailIDs: String { capabilities.contains("X-GM-EXT-1") ? " X-GM-THRID X-GM-MSGID" : "" }

    private static func message(_ fetch: MailIMAPFetch, uid: UInt32, fields: [String: String], snippet: String,
                                accountID: String, validity: UInt32, unread: Bool) -> MailMessage {
        let sender = MailMIME.from(fields["from"] ?? "")
        return MailMessage(
            id: "\(accountID)#\(validity)#\(uid)", accountID: accountID, uid: uid,
            fromName: sender.name, fromAddress: sender.address,
            subject: MailMIME.decodeHeader(fields["subject"] ?? ""), snippet: snippet,
            date: fetch.internalDate ?? .distantPast, unread: unread,
            gmailThreadID: fetch.threadID, gmailMessageID: fetch.messageID, uidValidity: validity
        )
    }

    func waitForInboxChange() async throws {
        wakeOutcome = ""
        guard supportsIdle else {
            let deadline = DispatchTime.now() + .seconds(MailLink.pollInterval)
            var woke = false
            while let response = try await socket.receive(until: deadline, interruptible: true) {
                try Task.checkCancellation()
                if skipAbandoned(response.line.split(separator: " ", maxSplits: 1).first) { continue }
                if try observe(response) { woke = true; break }
            }
            if woke { wakeOutcome = "change" }
            else if DispatchTime.now() >= deadline { wakeOutcome = "poll" }
            else { wakeOutcome = socket.takeLinkSuspect() ? "link-check" : "interrupt" }
            return
        }

        let tag = send("IDLE")
        let startDeadline = DispatchTime.now() + .seconds(Self.commandTimeout)
        var changed = false
        while true {
            let response = try await read(until: startDeadline)
            let words = response.line.split(separator: " ", maxSplits: 2)
            if words.first == "+" { break }
            if skipAbandoned(words.first) { continue }
            if words.first == Substring(tag) {
                if words.dropFirst().first?.uppercased() == "BAD" {
                    supportsIdle = false
                    wakeOutcome = "idle-unsupported"
                    return
                }
                throw Self.serverError(response)
            }
            guard words.first == "*" else { throw MailIMAPError.invalidResponse }
            if try observe(response) { changed = true }
        }

        let idleStart = MailTiming.now()
        var outcome = "idle-change"
        if !changed {
            // Re-armed well before Gmail's silent drop (~25 min observed) and the 29-minute IDLE limit.
            let deadline = DispatchTime.now() + .seconds(MailLink.idleRearm)
            var woke = false
            while let response = try await socket.receive(until: deadline, interruptible: true) {
                try Task.checkCancellation()
                let words = response.line.split(separator: " ", maxSplits: 2)
                if skipAbandoned(words.first) { continue }
                if words.first == Substring(tag) {
                    guard words.dropFirst().first?.uppercased() == "OK" else { throw Self.serverError(response) }
                    wakeOutcome = "idle-server-end"
                    return
                }
                guard words.first == "*" else { throw MailIMAPError.invalidResponse }
                if try observe(response) { woke = true; break }
            }
            if !woke {
                if DispatchTime.now() >= deadline { outcome = "idle-renew" }
                else { outcome = socket.takeLinkSuspect() ? "link-check" : "interrupt" }
            }
        }
        try Task.checkCancellation()
        let exitStart = MailTiming.now()
        socket.send("DONE\r\n")
        bytesReceived = 0
        let ackTimeout = doneAckTimeoutMS
        let beforeDone = revision
        defer {
            // News that arrived with the DONE answer (EXPUNGE, EXISTS, flags) still asks for a sync.
            if revision != beforeDone && wakeOutcome != "" && wakeOutcome != "idle-change" { wakeOutcome = "idle-change" }
        }
        do {
            // A live server answers DONE in a round trip; silence (no byte at all) means the link died while idle.
            _ = try await completion(tag: tag, until: DispatchTime.now() + .milliseconds(ackTimeout), stallMS: ackTimeout)
        } catch MailIMAPError.timedOut {
            MailTiming.line("link-dead \(timingContext) reason=done-ack-timeout outcome=\(outcome) idle_ms=\(MailTiming.ms(from: idleStart, to: exitStart)) waited_ms=\(MailTiming.ms(since: exitStart)) timeout_ms=\(ackTimeout) rtt_ms=\(roundTripMS)")
            throw MailIMAPError.linkDead
        }
        wakeOutcome = outcome
        MailTiming.line("idle-exit \(timingContext) outcome=\(outcome) idle_ms=\(MailTiming.ms(from: idleStart, to: exitStart)) done_ack_ms=\(MailTiming.ms(since: exitStart)) bytes=\(bytesReceived)")
    }

    func body(of message: MailMessage) async throws -> String {
        try await content(of: message).text
    }

    func content(of message: MailMessage) async throws -> MailContent {
        try await contentWithAttachments(of: message).content
    }

    /// The body and the message's attachment list (from BODYSTRUCTURE, or from the whole message when it was
    /// downloaded whole). No attachment bytes are fetched.
    func contentWithAttachments(of message: MailMessage) async throws -> (content: MailContent, attachments: [MailAttachment]) {
        lastAttachments = []
        let content = try await readContent(of: message)
        return (content, lastAttachments)
    }

    /// Attachment lists of the messages the last prefetch downloaded, by UID.
    private(set) var prefetchedAttachments: [UInt32: [MailAttachment]] = [:]
    private var lastAttachments: [MailAttachment] = []

    private func readContent(of message: MailMessage) async throws -> MailContent {
        let contentStart = MailTiming.now()
        try validate(message)
        guard tuning.partialBodies else { return try await wholeContent(of: message, started: contentStart) }

        // One round trip for the size and the structure, one for just the readable parts.
        let responses = try await solicited(uids: [message.uid]) {
            try await command("UID FETCH \(message.uid) (UID RFC822.SIZE BODYSTRUCTURE)")
        }
        guard let info = responses.lazy.compactMap(\.fetch)
            .first(where: { $0.uid == message.uid && $0.messageSize != nil }), let size = info.messageSize else {
            throw MailIMAPError.staleMessage
        }
        if let structure = info.bodyStructure { lastAttachments = MailAttachmentList.from(structure: structure) }
        if let structure = info.bodyStructure, let plan = MailPartPlan.plan(structure) {
            // A server may refuse the command for the parts: read the whole message then.
            var refused = false
            var partial: MailContent?
            do {
                partial = try await partialContent(uid: message.uid, structure: structure, plan: plan)
            } catch MailIMAPError.rejected {
                refused = true
            }
            if let parsed = partial {
                MailTiming.line("body-plan \(timingContext) mode=partial sections=\(plan.sections.count) part_bytes=\(plan.bytes) full_bytes=\(size)")
                MailTiming.line("content-fetched \(timingContext) imap_and_parse_ms=\(MailTiming.ms(since: contentStart))")
                return parsed
            }
            MailTiming.line("body-plan \(timingContext) mode=full reason=\(refused ? "refused" : "assemble-or-blank") full_bytes=\(size)")
        } else {
            MailTiming.line("body-plan \(timingContext) mode=full reason=\(info.structureTokens == nil ? "no-structure" : "unsure") full_bytes=\(size)")
        }
        guard size <= Self.messageSizeLimit else { throw MailIMAPError.messageTooLarge }
        return try await fullBody(of: message, started: contentStart, stallMS: Self.bodyStallMS)
    }

    /// The original reader fetch: RFC822.SIZE, then the whole message.
    private func wholeContent(of message: MailMessage, started contentStart: UInt64) async throws -> MailContent {
        let sizes = try await command("UID FETCH \(message.uid) (UID RFC822.SIZE)")
        guard let size = sizes.lazy.compactMap(\.fetch)
            .first(where: { $0.uid == message.uid && $0.messageSize != nil })?.messageSize else {
            throw MailIMAPError.staleMessage
        }
        guard size <= Self.messageSizeLimit else { throw MailIMAPError.messageTooLarge }
        return try await fullBody(of: message, started: contentStart, stallMS: nil)
    }

    private func fullBody(of message: MailMessage, started contentStart: UInt64, stallMS: Int?) async throws -> MailContent {
        let responses = try await command("UID FETCH \(message.uid) (UID BODY.PEEK[])", timeout: 60, stallMS: stallMS)
        for response in responses {
            guard let fetch = response.fetch, fetch.uid == message.uid, let bytes = fetch.body("") else { continue }
            guard bytes.count <= Self.messageSizeLimit else { throw MailIMAPError.messageTooLarge }
            let parseStart = MailTiming.now()
            let parsed = MailMIME.content(bytes)
            if lastAttachments.isEmpty { lastAttachments = MailAttachmentList.from(message: bytes) }
            MailTiming.line("mime-parse \(timingContext) ms=\(MailTiming.ms(since: parseStart)) raw_bytes=\(bytes.count)")
            MailTiming.line("content-fetched \(timingContext) imap_and_parse_ms=\(MailTiming.ms(since: contentStart))")
            return parsed
        }
        throw MailIMAPError.staleMessage
    }

    /// Fetches the planned parts with their MIME headers and reads them as MailMIME reads the whole message.
    /// nil: a part was missing, the rebuild was unsafe, or it read as blank, so the caller fetches the whole message.
    private func partialContent(uid: UInt32, structure: MailBodyPart, plan: MailPartPlan,
                                timeout: Int = 300) async throws -> MailContent? {
        // A multipart's section asks only for its MIME header (its Content-ID); leaves come with their bodies.
        let headerOnly = Set(structure.multiparts.map(\.section)).intersection(plan.sections)
        func items(_ section: String) -> String {
            headerOnly.contains(section) ? "BODY.PEEK[\(section).MIME]" : "BODY.PEEK[\(section).MIME] BODY.PEEK[\(section)]"
        }
        // Several commands when one would be longer than the 8,000 bytes every server accepts (RFC 2683 3.2.1.5).
        var groups: [[String]] = []
        var room = 0
        for section in plan.sections {
            let length = items(section).utf8.count + 1
            if length > room {
                groups.append([])
                room = 7_900
            }
            groups[groups.count - 1].append(section)
            room -= length
        }
        let deadline = DispatchTime.now() + .seconds(timeout)
        var parts: [String: MailPartAssembler.Part] = [:]
        for sections in groups {
            // Between commands too, a background download gives way to what the person is waiting for.
            if !parts.isEmpty, abandonCheck?() == true { throw MailIMAPError.timedOut }
            let responses = try await solicited(uids: [uid]) {
                try await command("UID FETCH \(uid) (UID \(sections.map(items).joined(separator: " ")))", until: deadline,
                                  stallMS: Self.bodyStallMS, abandonOnTimeout: true)
            }
            for fetch in responses.compactMap(\.fetch) where fetch.uid == uid {
                for section in sections where parts[section] == nil {
                    guard let header = fetch.body(section + ".MIME") else { continue }
                    if headerOnly.contains(section) {
                        parts[section] = MailPartAssembler.Part(header: header, body: Data())
                    } else if let body = fetch.body(section) {
                        parts[section] = MailPartAssembler.Part(header: header, body: body)
                    }
                }
            }
        }
        guard parts.count == plan.sections.count else { return nil }
        let seed = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        guard let message = MailPartAssembler.assemble(structure, parts: parts, boundary: seed) else { return nil }
        let parseStart = MailTiming.now()
        let parsed = MailMIME.content(message)
        MailTiming.line("mime-parse \(timingContext) ms=\(MailTiming.ms(since: parseStart)) raw_bytes=\(message.count) partial=true blank=\(parsed.isBlank)")
        // A text part was planned, so a blank result means the rebuild missed something: never show (or cache) that.
        return parsed.isBlank ? nil : parsed
    }

    /// Background download of `messages`' readable parts, stopping between messages when `shouldStop` says so or the
    /// mailbox changes. Messages over `maxPart` per part, unknown structures and anything past `budget` are skipped.
    func prefetch(_ messages: [MailMessage], maxPart: Int = MailPrefetchPlanner.maxPart, budget: Int = MailPrefetchPlanner.budget,
                  shouldStop: @escaping () -> Bool) async throws -> (contents: [(MailMessage, MailContent)], stop: String) {
        let valid = messages.filter { (try? validate($0)) != nil }
        guard tuning.partialBodies, !valid.isEmpty else { return ([], "none") }
        abandonCheck = shouldStop
        defer { abandonCheck = nil }
        let startRevision = revision
        let responses = try await solicited(uids: valid.map(\.uid)) {
            try await command("UID FETCH \(MailSyncPlanner.uidSet(valid.map(\.uid))) (UID RFC822.SIZE BODYSTRUCTURE)",
                              timeout: Self.prefetchCapSeconds, stallMS: Self.bodyStallMS, abandonOnTimeout: true)
        }
        var plans: [UInt32: (structure: MailBodyPart, plan: MailPartPlan)] = [:]
        var sizes: [UInt32: (bytes: Int, largest: Int)] = [:]
        prefetchedAttachments = [:]
        for fetch in responses.compactMap(\.fetch) {
            guard let uid = fetch.uid, let structure = fetch.bodyStructure else { continue }
            prefetchedAttachments[uid] = MailAttachmentList.from(structure: structure)
            guard let plan = MailPartPlan.plan(structure) else { continue }
            let planned = Set(plan.sections)
            let largest = structure.leaves.filter { planned.contains($0.section) }.map(\.size).max() ?? 0
            plans[uid] = (structure, plan)
            sizes[uid] = (plan.bytes, largest)
        }
        var contents: [(MailMessage, MailContent)] = []
        for message in MailPrefetchPlanner.select(valid, sizes: sizes, maxPart: maxPart, budget: budget) {
            if shouldStop() { return (contents, "interactive") }
            if revision != startRevision { return (contents, "change") }
            guard let planned = plans[message.uid] else { continue }
            if let content = try await partialContent(uid: message.uid, structure: planned.structure, plan: planned.plan,
                                                      timeout: Self.prefetchCapSeconds) {
                contents.append((message, content))
            }
        }
        return (contents, revision != startRevision ? "change" : "done")
    }

    /// Where a move whose answer was lost left the message.
    enum MoveCheck: Equatable {
        /// Not in the inbox any more: the move happened.
        case gone
        /// Still in the inbox.
        case present
        /// Still in the inbox but flagged \Deleted (a UIDPLUS move stopped before its UID EXPUNGE).
        case flaggedDeleted
    }

    /// Whether `message` is still in the selected mailbox (read-only; used after a move's answer was lost).
    func isInInbox(_ message: MailMessage) async throws -> Bool {
        try await moveState(of: message, withFlags: false) != .gone
    }

    /// `withFlags`: also ask for FLAGS, to tell a half-done UIDPLUS move (\Deleted) from an untouched message.
    func moveState(of message: MailMessage, withFlags: Bool) async throws -> MoveCheck {
        try validate(message)
        let items = withFlags ? "UID FLAGS" : "UID"
        let responses = try await solicited(uids: [message.uid], flags: withFlags) {
            try await command("UID FETCH \(message.uid) (\(items))")
        }
        // Any answer for that UID without body data, size or structure (a late reply to an abandoned body fetch has
        // those) means it is still there; FLAGS merged in by the server count too.
        let answers = responses.compactMap(\.fetch).filter {
            $0.uid == message.uid && $0.messageSize == nil && $0.structureTokens == nil && !$0.hasBodyData
        }
        guard !answers.isEmpty else { return .gone }
        return answers.contains { $0.flags.contains("\\DELETED") } ? .flaggedDeleted : .present
    }

    func markRead(_ message: MailMessage) async throws {
        try await setSeen([message], seen: true)
    }

    func markUnread(_ message: MailMessage) async throws {
        try await setSeen([message], seen: false)
    }

    /// Undoes the \Deleted flag a move left behind when its UID EXPUNGE was refused.
    func clearDeleted(_ message: MailMessage) async throws {
        try validate(message)
        _ = try await command("UID STORE \(message.uid) -FLAGS.SILENT (\\Deleted)")
    }

    func markAllRead() async throws {
        try await markAllRead(through: nil, validity: nil)
    }

    /// `through`: the newest UID the person saw when they asked; mail that arrived later stays unread. `validity`: the
    /// epoch those UIDs belong to; another epoch means they name other messages, so nothing is sent.
    func markAllRead(through maxUID: UInt32?, validity expected: UInt32?) async throws {
        if let expected, validity != expected { throw MailIMAPError.staleMessage }
        let uids = try await unseenUIDs().filter { uid in maxUID.map { uid <= $0 } ?? true }.sorted()
        try await storeSeen(uids, seen: true, allowMissing: true)
    }

    func archive(_ message: MailMessage) async throws {
        try await archive([message])
    }

    func trash(_ message: MailMessage) async throws {
        try await trash([message])
    }

    /// Archives `messages` with one command per step for the whole UID set (UID MOVE, or UID COPY + UID STORE
    /// \Deleted + UID EXPUNGE of that set; never a plain EXPUNGE). Every message must belong to the current epoch.
    func archive(_ messages: [MailMessage]) async throws {
        lastMoveStage = .none
        try validate(messages)
        try await move(messages.map(\.uid), toTrash: false)
    }

    func trash(_ messages: [MailMessage]) async throws {
        lastMoveStage = .none
        try validate(messages)
        try await move(messages.map(\.uid), toTrash: true)
    }

    /// Adds or removes \Seen on every message, 300 UIDs per command.
    func setSeen(_ messages: [MailMessage], seen: Bool) async throws {
        for message in messages { try validate(message) }
        try await storeSeen(Array(Set(messages.map(\.uid))).sorted(), seen: seen)
    }

    /// A server can apply a silent STORE and still answer NO. Verify before retrying this idempotent flag change.
    private func storeSeen(_ uids: [UInt32], seen: Bool, allowMissing: Bool = false) async throws {
        guard !uids.isEmpty else { return }
        let action = seen ? "+" : "-"
        var found = false
        var sawRefusal = false
        for first in stride(from: 0, to: uids.count, by: 300) {
            let batch = Array(uids[first..<min(first + 300, uids.count)])
            var pending = batch
            var retries = 0
            var retryUntil: DispatchTime?
            while true {
                do {
                    let set = MailSyncPlanner.uidSet(pending)
                    _ = try await command("UID STORE \(set) \(action)FLAGS.SILENT (\\Seen)")
                    if retries > 0 { MailTiming.line("seen-recovered \(timingContext) via=store retries=\(retries)") }
                    found = true
                    break
                } catch {
                    guard let refusal = lastRefusal, refusal.status == "NO" else { throw error }
                    // A tagged NO can carry UNAVAILABLE itself or follow an untagged UNAVAILABLE.
                    switch error {
                    case MailIMAPError.rejected, MailIMAPError.server(.offline): break
                    default: throw error
                    }
                    // Reconcile once after the operation, even if verification or a later batch fails.
                    if !sawRefusal {
                        revision += 1
                        sawRefusal = true
                    }
                    let deadline = retryUntil ?? DispatchTime.now() + .seconds(2)
                    retryUntil = deadline
                    lastRefusal = nil
                    let current: [UInt32: Set<String>]
                    do {
                        current = try await flags(of: batch)
                    } catch where lastCommandRefused {
                        lastRefusal = refusal
                        throw MailIMAPError.rejected
                    }
                    pending = batch.filter { uid in current[uid].map { $0.contains("\\SEEN") != seen } ?? false }
                    guard !current.isEmpty else { break }
                    if pending.isEmpty {
                        MailTiming.line("seen-recovered \(timingContext) via=flags retries=\(retries)")
                        found = true
                        break
                    }
                    if !refusal.readOnly, !mailboxReadOnly, retries < 2,
                       DispatchTime.now() + .milliseconds(Self.seenRetryDelayMS) < deadline {
                        try await seenRetryPause()
                        if DispatchTime.now() < deadline {
                            retries += 1
                            continue
                        }
                    }
                    lastRefusal = refusal
                    throw MailIMAPError.rejected
                }
            }
        }
        if !allowMissing && !found { throw MailIMAPError.staleMessage }
    }

    /// Undoes the \Deleted flag a refused UID EXPUNGE left on these messages.
    func clearDeleted(_ messages: [MailMessage]) async throws {
        try validate(messages)
        _ = try await command("UID STORE \(MailSyncPlanner.uidSet(messages.map(\.uid))) -FLAGS.SILENT (\\Deleted)")
    }

    /// Where a lost bulk move left each message (one UID FETCH set (UID FLAGS)).
    func moveStates(of messages: [MailMessage]) async throws -> [UInt32: MoveCheck] {
        try validate(messages)
        let uids = messages.map(\.uid)
        let responses = try await solicited(uids: uids, flags: true) {
            try await command("UID FETCH \(MailSyncPlanner.uidSet(uids)) (UID FLAGS)")
        }
        var result = Dictionary(uniqueKeysWithValues: uids.map { ($0, MoveCheck.gone) })
        for fetch in responses.compactMap(\.fetch) {
            guard let uid = fetch.uid, result[uid] != nil, fetch.messageSize == nil, fetch.structureTokens == nil,
                  !fetch.hasBodyData else { continue }
            if fetch.flags.contains("\\DELETED") { result[uid] = .flaggedDeleted }
            else if result[uid] != .flaggedDeleted { result[uid] = .present }
        }
        return result
    }

    private func validate(_ messages: [MailMessage]) throws {
        guard !messages.isEmpty else { throw MailIMAPError.staleMessage }
        for message in messages { try validate(message) }
    }

    private func move(_ uids: [UInt32], toTrash: Bool) async throws {
        lastMoveStage = .none
        let set = MailSyncPlanner.uidSet(uids)
        // LIST supplies the wire name (including modified UTF-7). Only quote it for the command.
        var cached = tuning.cachesMailboxList && mailboxCache != nil
        var boxes = try await listMailboxes(reuse: true)
        func target(_ boxes: [MailIMAPMailbox]) -> MailIMAPMailbox? {
            let archive = MailIMAPMailbox.archive(in: boxes, provider: provider)
            archiveAvailable = supportsMove && archive != nil
            return toTrash ? MailIMAPMailbox.trash(in: boxes) : archive
        }
        var mailbox = target(boxes)
        if mailbox == nil && cached {
            // The cached listing may be out of date: list once more before giving up.
            boxes = try await listMailboxes(reuse: false)
            cached = false
            mailbox = target(boxes)
        }
        guard var mailbox else { throw MailIMAPError.missingMailbox }
        /// After a refusal with a cached listing: the mailbox's current name, only if it changed (else the refusal stands).
        func renamed() async throws -> MailIMAPMailbox {
            guard let fresh = target(try await listMailboxes(reuse: false)) else { throw MailIMAPError.missingMailbox }
            guard fresh.name != mailbox.name else { throw MailIMAPError.rejected }
            return fresh
        }
        if capabilities.contains("MOVE") {
            do {
                _ = try await command("UID MOVE \(set) \(Self.quote(mailbox.name))")
            } catch MailIMAPError.rejected where cached {
                // NO/BAD means nothing moved; a renamed mailbox is the likely cause. One retry with the new name.
                mailbox = try await renamed()
                _ = try await command("UID MOVE \(set) \(Self.quote(mailbox.name))")
            }
        } else {
            // Ordinary EXPUNGE could permanently remove other clients' pending deletions.
            guard capabilities.contains("UIDPLUS") else { throw MailIMAPError.moveUnsupported }
            do {
                _ = try await command("UID COPY \(set) \(Self.quote(mailbox.name))")
            } catch MailIMAPError.rejected where cached {
                mailbox = try await renamed()
                _ = try await command("UID COPY \(set) \(Self.quote(mailbox.name))")
            }
            lastMoveStage = .copied
            _ = try await command("UID STORE \(set) +FLAGS.SILENT (\\Deleted)")
            lastMoveStage = .flagged
            _ = try await command("UID EXPUNGE \(set)")
        }
        lastMoveStage = .done
    }

    /// The attachment list from BODYSTRUCTURE alone (for a body cached before lists were kept).
    func attachmentList(of message: MailMessage) async throws -> [MailAttachment] {
        try validate(message)
        let responses = try await solicited(uids: [message.uid]) {
            try await command("UID FETCH \(message.uid) (UID BODYSTRUCTURE)")
        }
        guard let structure = responses.lazy.compactMap(\.fetch).first(where: { $0.uid == message.uid && $0.structureTokens != nil })?
            .bodyStructure else { throw MailIMAPError.staleMessage }
        return MailAttachmentList.from(structure: structure)
    }

    /// Current flags by UID (UID FETCH set (UID FLAGS)); UIDs missing from the answer are gone from the mailbox.
    func flags(of messages: [MailMessage]) async throws -> [UInt32: Set<String>] {
        try validate(messages)
        return try await flags(of: messages.map(\.uid))
    }

    private func flags(of uids: [UInt32]) async throws -> [UInt32: Set<String>] {
        let responses = try await solicited(uids: uids, flags: true) {
            try await command("UID FETCH \(MailSyncPlanner.uidSet(uids)) (UID FLAGS)")
        }
        var result: [UInt32: Set<String>] = [:]
        for fetch in responses.compactMap(\.fetch) where fetch.hasFlags && !fetch.hasBodyData {
            if let uid = fetch.uid, uids.contains(uid) { result[uid] = fetch.flags }
        }
        return result
    }

    /// Parts larger than this are downloaded in chunks of this size, each its own command, so other commands run in
    /// between and a cancel stops after the current chunk.
    static let attachmentChunk = 1024 * 1024

    /// One chunk of an attachment part as the server stores it (still transfer-encoded):
    /// UID FETCH uid (UID BODY.PEEK[section]<offset.length>). Fewer than `length` bytes means the part ended.
    func attachmentChunk(of message: MailMessage, part: MailAttachment, offset: Int,
                         length: Int = attachmentChunk) async throws -> Data {
        try validate(message)
        guard !part.isTooLarge else { throw MailIMAPError.messageTooLarge }
        let responses = try await solicited(uids: [message.uid]) {
            try await command("UID FETCH \(message.uid) (UID BODY.PEEK[\(part.section)]<\(offset).\(length)>)", timeout: 120,
                              stallMS: Self.bodyStallMS)
        }
        guard let chunk = responses.lazy.compactMap(\.fetch).compactMap({ $0.uid == message.uid ? $0.body(part.section, origin: offset) : nil })
            .first else {
            if offset > 0 { return Data() }   // past the end: an empty (or no) section
            throw MailIMAPError.staleMessage
        }
        return chunk
    }

    /// Downloads one attachment part (UID FETCH uid (UID BODY.PEEK[section])) and undoes its transfer encoding. Waits
    /// as long as bytes keep arriving; `shouldCancel` ends the wait within a read slice (the late reply is skipped and
    /// its data is not kept, the connection stays); `progress` hears the bytes received.
    func attachmentData(of message: MailMessage, part: MailAttachment, shouldCancel: @escaping () -> Bool = { false },
                        progress: @escaping (Int) -> Void = { _ in }) async throws -> Data {
        try validate(message)
        guard !part.isTooLarge else { throw MailIMAPError.messageTooLarge }
        abandonCheck = shouldCancel
        let start = socket.receivedByteCount
        progressHook = { [socket] in progress(socket.receivedByteCount - start) }
        defer { abandonCheck = nil; progressHook = nil }
        let responses = try await solicited(uids: [message.uid]) {
            try await command("UID FETCH \(message.uid) (UID BODY.PEEK[\(part.section)])", timeout: 600,
                              stallMS: Self.bodyStallMS, abandonOnTimeout: true)
        }
        // The answer that carries the section, not merely the first FETCH for that UID (a flag update, say).
        guard let raw = responses.lazy.compactMap(\.fetch).compactMap({ $0.uid == message.uid ? $0.body(part.section) : nil }).first else {
            throw MailIMAPError.staleMessage
        }
        guard raw.count <= MailAttachment.downloadLimit * 3 / 2 else { throw MailIMAPError.messageTooLarge }
        guard let decoded = MailAttachment.decode(raw, encoding: part.encoding) else { throw MailIMAPError.undecodable }
        guard decoded.count <= MailAttachment.downloadLimit else { throw MailIMAPError.messageTooLarge }
        return decoded
    }

    /// The next page of older messages: `count` UIDs just below `below`, newest first, with headers and a preview
    /// (and their own \Seen state). `candidates`: older UIDs already known from an earlier page (UID SEARCH runs once
    /// per epoch otherwise). Returns the page and the UIDs still older than it.
    func olderMessages(accountID: String, below: UInt32, above: UInt32 = 0, count: Int = MailLink.window,
                       candidates: [UInt32]?) async throws -> (messages: [MailMessage], remaining: [UInt32]) {
        guard let validity else { throw MailIMAPError.invalidResponse }
        var older = candidates ?? []
        if candidates == nil, below > above + 1 {
            var found: [UInt32] = []
            for response in try await command("UID SEARCH UID \(above + 1):\(below - 1)") {
                let words = response.line.split(separator: " ")
                guard words.first == "*", words.dropFirst().first?.uppercased() == "SEARCH" else { continue }
                found += words.dropFirst(2).compactMap { UInt32($0) }.filter { $0 > above && $0 < below }
            }
            older = found
        }
        let page = MailOlderPager.page(candidates: older, below: below, above: above, size: count)
        guard !page.page.isEmpty else { return ([], []) }
        let fields = "UID FLAGS INTERNALDATE\(gmailIDs) BODY.PEEK[\(Self.header)] BODY.PEEK[TEXT]<0.\(Self.previewSize)>"
        let responses = try await solicited(uids: page.page, flags: true) {
            try await command("UID FETCH \(MailSyncPlanner.uidSet(page.page)) (\(fields))")
        }
        var messages: [MailMessage] = []
        var emptyPreviews: [UInt32] = []
        for fetch in responses.compactMap(\.fetch) {
            guard let uid = fetch.uid, page.page.contains(uid), let header = fetch.body(Self.header),
                  !fetch.flags.contains("\\DELETED") else { continue }
            let fields = MailMIME.headers(header)
            var snippet = ""
            if let preview = fetch.body("TEXT", partial: true) {
                snippet = MailMIME.snippet(preview, headers: fields)
                if snippet.isEmpty && preview.count == Self.previewSize { emptyPreviews.append(uid) }
            }
            messages.append(Self.message(fetch, uid: uid, fields: fields, snippet: snippet, accountID: accountID,
                                         validity: validity, unread: !fetch.flags.contains("\\SEEN")))
        }
        if !emptyPreviews.isEmpty {
            let found = try await partPreviews(emptyPreviews)
            messages = messages.map { found[$0.uid].map($0.withSnippet) ?? $0 }
        }
        MailTiming.line("older-page \(timingContext) asked=\(page.page.count) got=\(messages.count) remaining=\(page.rest.count)")
        return (messages.sorted { $0.uid > $1.uid }, page.rest)
    }

    private var supportsMove: Bool { capabilities.contains("MOVE") || capabilities.contains("UIDPLUS") }

    /// `reuse`: with the caching tuning, answer from this connection's earlier listing when there is one.
    private func listMailboxes(reuse: Bool = true) async throws -> [MailIMAPMailbox] {
        if reuse, tuning.cachesMailboxList, let mailboxCache { return mailboxCache }
        let boxes = try await freshMailboxes()
        if tuning.cachesMailboxList { mailboxCache = boxes }
        return boxes
    }

    private func freshMailboxes() async throws -> [MailIMAPMailbox] {
        if provider != .gmail && capabilities.contains("SPECIAL-USE") {
            do {
                return try await command("LIST \"\" \"*\" RETURN (SPECIAL-USE)").compactMap(\.mailbox)
            } catch MailIMAPError.rejected {
                // A plain listing can still provide the named fallback mailboxes.
            }
        }
        return try await command("LIST \"\" \"*\"").compactMap(\.mailbox)
    }

    private func validate(_ message: MailMessage) throws {
        guard message.uid > 0, let validity, message.uidValidity == validity else {
            throw MailIMAPError.staleMessage
        }
    }

    private func unseenUIDs() async throws -> Set<UInt32> {
        var result: Set<UInt32> = []
        var foundSearch = false
        for response in try await command("UID SEARCH UNSEEN") {
            let words = response.line.split(separator: " ")
            guard words.first == "*", words.dropFirst().first?.uppercased() == "SEARCH" else { continue }
            foundSearch = true
            for word in words.dropFirst(2) {
                guard let uid = UInt32(word), uid > 0 else { throw MailIMAPError.invalidResponse }
                result.insert(uid)
            }
        }
        guard foundSearch else { throw MailIMAPError.invalidResponse }
        return result
    }

    /// Runs one of our own FETCH commands for `uids` (or the sequence numbers in `sequences`). Their FETCH answers are
    /// not mailbox news; a FETCH for any other message, or one carrying FLAGS we did not ask for, still is.
    private func solicited(uids: [UInt32]? = nil, sequences: ClosedRange<Int>? = nil, flags: Bool = false,
                           _ body: () async throws -> [MailIMAPResponse]) async throws -> [MailIMAPResponse] {
        solicitedFetch = (uids.map(Set.init), sequences, flags)
        defer { solicitedFetch = nil }
        return try await body()
    }

    private func isSolicited(_ response: MailIMAPResponse, sequence: Int) -> Bool {
        guard let solicitedFetch, let fetch = response.fetch else { return false }
        if !solicitedFetch.flags && fetch.hasFlags { return false }
        if let uids = solicitedFetch.uids, let uid = fetch.uid, uids.contains(uid) { return true }
        if let sequences = solicitedFetch.sequences, sequences.contains(sequence) { return true }
        return false
    }

    private func send(_ command: String) -> String {
        nextTag += 1
        let tag = "C\(nextTag)"
        socket.send("\(tag) \(command)\r\n")
        return tag
    }

    /// `stallMS`: instead of a fixed deadline, fail only after this long without any byte arriving.
    /// `abandonOnTimeout`: a read-only FETCH whose reply is late does not end the connection; its tagged answer, if it
    /// ever comes, is skipped (see abandonedTags).
    private func command(_ command: String, timeout: Int = commandTimeout,
                         until deadline: DispatchTime? = nil, quiet: Bool = false, stallMS: Int? = nil,
                         abandonOnTimeout: Bool = false) async throws -> [MailIMAPResponse] {
        try Task.checkCancellation()
        let started = MailTiming.now()
        bytesReceived = 0
        lastRefusal = nil
        let tag = send(command)
        do {
            let end = deadline ?? DispatchTime.now() + .seconds(timeout)
            let responses = try await completion(tag: tag, until: end, stallMS: stallMS, overall: abandonOnTimeout ? end : nil)
            record(command, started: started, outcome: "ok", quiet: quiet)
            return responses
        } catch MailIMAPError.timedOut where abandonOnTimeout {
            abandonedTags.insert(tag)
            record(command, started: started, outcome: "err=timedOut abandoned", quiet: false)
            throw MailIMAPError.timedOut
        } catch {
            var outcome = "err=\(MailTiming.describe(error))"
            if let refusal = lastRefusal {
                outcome += " status=\(refusal.status)"
                if let code = refusal.code { outcome += " code=\(code)" }
            }
            record(command, started: started, outcome: outcome, quiet: false)
            throw error
        }
    }

    private func record(_ command: String, started: UInt64, outcome: String, quiet: Bool) {
        let ms = MailTiming.ms(since: started)
        bytesTotal += bytesReceived
        if outcome == "ok" && bytesReceived < 4096 {
            roundTripMS = roundTripMS == 0 ? ms : (roundTripMS * 3 + ms) / 4
        }
        if quiet {
            quietCommands.count += 1
            quietCommands.ms += ms
            quietCommands.bytes += bytesReceived
        } else {
            MailTiming.line("cmd \(timingContext) cmd=\"\(MailTiming.verb(command))\" ms=\(ms) bytes=\(bytesReceived) \(outcome)")
        }
    }

    private func completion(tag: String, until deadline: DispatchTime, stallMS: Int? = nil,
                            overall: DispatchTime? = nil) async throws -> [MailIMAPResponse] {
        var responses: [MailIMAPResponse] = []
        var reported: MailServerError = .offline
        var temporaryFailure = false
        var retainedBytes = 0
        while true {
            let response = try await read(until: deadline, stallMS: stallMS, overall: overall)
            bytesReceived += response.byteCount
            let words = response.line.split(separator: " ", maxSplits: 2)
            let status = words.dropFirst().first?.uppercased()
            if skipAbandoned(words.first) { continue }
            if words.first == Substring(tag) {
                if status != "OK" {
                    guard let status, status == "NO" || status == "BAD" else { throw MailIMAPError.invalidResponse }
                    let text = words.count == 3 ? words[2] : ""
                    let code = Self.responseCode(in: text)
                    let lower = text.lowercased()
                    lastRefusal = (status, code, code == "READ-ONLY" || lower.contains("read-only") || lower.contains("read only"))
                    let reason = Self.preferredError(reported, .classify(response.line))
                    if reason == .offline && !temporaryFailure && !response.line.uppercased().contains("[UNAVAILABLE]") {
                        throw MailIMAPError.rejected
                    }
                    throw MailIMAPError.server(reason)
                }
                if words.count == 3, words[2].uppercased().hasPrefix("[READ-ONLY]") {
                    throw MailIMAPError.server(.blocked)
                }
                return responses
            }
            guard words.first == "*" else { throw MailIMAPError.invalidResponse }
            // While an abandoned command's answer may still arrive, its body data is dropped, not retained.
            if !abandonedTags.isEmpty, words.count == 3, words[2].prefix(6).uppercased() == "FETCH ",
               let late = response.fetch, late.hasBodyData || late.structureTokens != nil, !isSolicited(response, sequence: -1) {
                continue
            }
            if status == "OK" || status == "NO" || status == "BAD" || status == "BYE" {
                temporaryFailure = temporaryFailure || response.line.uppercased().contains("[UNAVAILABLE]")
                reported = Self.preferredError(reported, .classify(response.line))
            }
            if status == "BYE" { throw MailIMAPError.server(reported) }
            _ = try observe(response)
            // Only these data responses are consumed by callers. Keep unsolicited chatter out of memory.
            if status == "LIST" || status == "SEARCH" || status == "CAPABILITY"
                || (words.count == 3 && UInt32(words[1]) != nil && words[2].prefix(6).uppercased() == "FETCH ") {
                retainedBytes += response.byteCount
                guard retainedBytes <= 80 * 1024 * 1024, responses.count < 100_000 else {
                    throw MailIMAPError.responseTooLarge
                }
                responses.append(response)
            }
        }
    }

    /// The late tagged answer of an abandoned command: consumed once, otherwise ignored.
    private func skipAbandoned(_ first: Substring?) -> Bool {
        guard let first, !abandonedTags.isEmpty, abandonedTags.contains(String(first)) else { return false }
        abandonedTags.remove(String(first))
        MailTiming.line("late-answer \(timingContext) skipped=true")
        return true
    }

    /// `stallMS`: progress-based instead of a fixed deadline; a reply that keeps arriving is waited for, one with no
    /// byte for `stallMS` times out. `overall`: a cap even while bytes trickle in. While `abandonCheck` is set (background
    /// downloads), the wait also ends as soon as it says the person is waiting for something else.
    private func read(until deadline: DispatchTime, stallMS: Int? = nil, overall: DispatchTime? = nil) async throws -> MailIMAPResponse {
        try Task.checkCancellation()
        guard let stallMS else {
            guard let response = try await socket.receive(until: deadline, interruptible: false) else { throw MailIMAPError.timedOut }
            try Task.checkCancellation()
            return response
        }
        var seen = socket.receivedByteCount
        var lastProgress = DispatchTime.now()
        let slice = min(stallMS, 500)
        while true {
            let sliceEnd = DispatchTime.now() + .milliseconds(slice)
            if let response = try await socket.receive(until: sliceEnd, interruptible: false) {
                try Task.checkCancellation()
                return response
            }
            try Task.checkCancellation()
            // A transport that ends the wait before the slice is over is saying the deadline passed.
            if DispatchTime.now() < sliceEnd { throw MailIMAPError.timedOut }
            let now = socket.receivedByteCount
            if now > seen {
                seen = now
                lastProgress = DispatchTime.now()
                progressHook?()
            }
            if DispatchTime.now() >= lastProgress + .milliseconds(stallMS) { throw MailIMAPError.timedOut }
            if let overall, DispatchTime.now() >= overall {
                MailTiming.line("read-cap \(timingContext) reason=overall")
                throw MailIMAPError.timedOut
            }
            if abandonCheck?() == true {
                MailTiming.line("read-cap \(timingContext) reason=interactive-waiting")
                throw MailIMAPError.timedOut
            }
        }
    }

    /// Returns whether the response warrants a new inbox snapshot.
    private func observe(_ response: MailIMAPResponse) throws -> Bool {
        let words = response.line.split(separator: " ", maxSplits: 3)
        guard words.first == "*", words.count >= 2 else { throw MailIMAPError.invalidResponse }
        let kind = words[1].uppercased()
        if kind == "BYE" { throw Self.serverError(response) }
        if kind == "OK", words.count >= 4, words[2].uppercased() == "[UIDVALIDITY",
           let end = words[3].firstIndex(of: "]"), let updated = UInt32(words[3][..<end]), updated > 0 {
            if let validity, updated != validity { throw MailIMAPError.invalidResponse }
            validity = updated
        }
        if words.count >= 3 {
            switch words[2].uppercased() {
            case "[READ-ONLY]" where kind == "OK" || kind == "NO": mailboxReadOnly = true
            case "[READ-WRITE]" where kind == "OK": mailboxReadOnly = false
            default: break
            }
        }
        guard words.count >= 3, let number = Int(words[1]), number >= 0 else { return false }
        switch words[2].uppercased() {
        case "EXISTS":
            guard number != exists else { return false }
            exists = number
        case "EXPUNGE":
            exists = max(0, exists - 1)
        case "FETCH":
            if isSolicited(response, sequence: number) { return false }
            if let fetch = response.fetch, fetch.body(Self.header) != nil
                || fetch.body("TEXT", partial: true) != nil || fetch.body("") != nil || fetch.messageSize != nil {
                return false
            }
        default:
            return false
        }
        revision += 1
        return true
    }

    private static func quote(_ text: String) throws -> String {
        guard !text.utf8.contains(where: { $0 == 0 || $0 == 10 || $0 == 13 }) else {
            throw MailIMAPError.invalidResponse
        }
        return "\"" + text.replacingOccurrences(of: "\\", with: "\\\\", options: .literal)
            .replacingOccurrences(of: "\"", with: "\\\"", options: .literal) + "\""
    }

    private static func serverError(_ response: MailIMAPResponse) -> MailIMAPError {
        .server(.classify(response.line))
    }

    private static let knownResponseCodes: Set<String> = [
        "ALERT", "ALREADYEXISTS", "AUTHENTICATIONFAILED", "AUTHORIZATIONFAILED", "BADCHARSET", "CANNOT", "CAPABILITY",
        "CLIENTBUG", "CLOSED", "CONTACTADMIN", "CORRUPTION", "EXPIRED", "EXPUNGEISSUED", "HASCHILDREN", "INUSE", "LIMIT",
        "NONEXISTENT", "NOPERM", "OVERQUOTA", "PARSE", "PRIVACYREQUIRED", "READ-ONLY", "READ-WRITE", "SERVERBUG",
        "TRYCREATE", "UIDNOTSTICKY", "UNAVAILABLE", "UNKNOWN-CTE"
    ]

    /// A server-defined atom can contain an identifier. Only log recognized codes.
    private static func responseCode(in text: Substring) -> String? {
        guard text.first == "[" else { return nil }
        guard let end = text.firstIndex(of: "]"),
              let atom = text[text.index(after: text.startIndex)..<end].split(separator: " ").first else { return "OTHER" }
        let code = atom.uppercased()
        return knownResponseCodes.contains(code) ? code : "OTHER"
    }

    private static func preferredError(_ first: MailServerError, _ second: MailServerError) -> MailServerError {
        let priority: [MailServerError] = [.blocked, .appPasswordRequired, .authenticationFailed]
        return priority.first { $0 == first || $0 == second } ?? .offline
    }
}

private extension MailMessage {
    func withSnippet(_ snippet: String) -> MailMessage {
        MailMessage(id: id, accountID: accountID, uid: uid, fromName: fromName, fromAddress: fromAddress, subject: subject,
                    snippet: snippet, date: date, unread: unread, gmailThreadID: gmailThreadID,
                    gmailMessageID: gmailMessageID, uidValidity: uidValidity)
    }
}

extension MailIMAPFetch {
    var bodyStructure: MailBodyPart? { structureTokens.flatMap(MailBodyStructure.parse) }
}

extension MailContent {
    /// Nothing to show: no HTML and no text.
    var isBlank: Bool { html == nil && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

/// One pending read, a persistent framer, and ordered writes on the connection's serial queue.
private final class MailIMAPSocket: MailIMAPTransport, @unchecked Sendable {
    private let queue = DispatchQueue(label: "Cala.MailIMAP")
    private let connection: NWConnection
    private var framer = MailIMAPFramer(maxResponseSize: MailIMAP.responseSizeLimit)
    private var waiter: CheckedContinuation<MailIMAPResponse?, Error>?
    private var timer: DispatchWorkItem?
    private var readInProgress = false
    private var interruptible = false
    private var interrupted = false
    private var failure: MailIMAPError?
    private var ready = false
    /// Read from the worker's context; written on `queue`.
    private let pathState = OSAllocatedUnfairLock(initialState: (suspect: false, constrained: false))
    private let received = OSAllocatedUnfairLock(initialState: 0)

    init(host: String, port: UInt16) {
        // Keepalive probes keep NAT mappings open and turn a silently dead link into a failed connection in about
        // idle + interval × count seconds, instead of finding out on the next command.
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = MailLink.keepaliveIdle
        tcp.keepaliveInterval = MailLink.keepaliveInterval
        tcp.keepaliveCount = MailLink.keepaliveCount
        tcp.connectionTimeout = MailLink.commandTimeout
        let parameters = NWParameters(tls: NWProtocolTLS.Options(), tcp: tcp)
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: parameters)
    }

    func start() {
        queue.async { [self] in
            guard failure == nil else { return }
            connection.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    ready = true
                case .waiting where ready, .failed, .cancelled:
                    if ready { MailTiming.line("link-state state=\(Self.describe(state))") }
                    fail(.disconnected)
                default:
                    break
                }
            }
            connection.viabilityUpdateHandler = { [weak self] viable in
                guard let self, ready, !viable else { return }
                MailTiming.line("link-viability viable=false")
                suspect()
            }
            connection.betterPathUpdateHandler = { [weak self] better in
                guard let self, ready, better else { return }
                MailTiming.line("link-better-path")
                suspect()
            }
            connection.pathUpdateHandler = { [weak self] path in
                let constrained = path.isConstrained || path.isExpensive
                self?.pathState.withLock { $0.constrained = constrained }
            }
            connection.start(queue: queue)
        }
    }

    /// Wakes the worker out of IDLE so it ends IDLE and finds out within MailLink.doneAckTimeout whether the link lives.
    private func suspect() {
        pathState.withLock { $0.suspect = true }
        if interruptible && waiter != nil {
            finish(.success(nil))
        } else {
            interrupted = true
        }
    }

    private static func describe(_ state: NWConnection.State) -> String {
        switch state {
        case .waiting: "waiting"
        case .failed: "failed"
        case .cancelled: "cancelled"
        default: "other"
        }
    }

    func takeLinkSuspect() -> Bool {
        pathState.withLock { state in
            defer { state.suspect = false }
            return state.suspect
        }
    }

    var isConstrainedPath: Bool { pathState.withLock { $0.constrained } }
    var receivedByteCount: Int { received.withLock { $0 } }

    func close() {
        queue.async { [self] in fail(.disconnected) }
    }

    func interrupt() {
        queue.async { [self] in
            if interruptible && waiter != nil {
                finish(.success(nil))
            } else {
                interrupted = true
            }
        }
    }

    func send(_ text: String) {
        queue.async { [self] in
            guard failure == nil else { return }
            connection.send(content: Data(text.utf8), completion: .contentProcessed { [weak self] error in
                if error != nil { self?.fail(.disconnected) }
            })
        }
    }

    func receive(until deadline: DispatchTime, interruptible: Bool = false) async throws -> MailIMAPResponse? {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard waiter == nil else {
                    continuation.resume(throwing: MailIMAPError.invalidResponse)
                    return
                }
                if interruptible && interrupted {
                    interrupted = false
                    continuation.resume(returning: nil)
                    return
                }
                // A busy stream of untagged responses still has to honor the command deadline.
                guard DispatchTime.now() < deadline else {
                    continuation.resume(returning: nil)
                    return
                }
                waiter = continuation
                self.interruptible = interruptible
                let timeout = DispatchWorkItem { [weak self] in self?.finish(.success(nil)) }
                timer = timeout
                queue.asyncAfter(deadline: deadline, execute: timeout)
                deliver()
            }
        }
    }

    private func deliver() {
        guard waiter != nil else { return }
        do {
            if let response = try framer.next() {
                finish(.success(response))
                return
            }
        } catch MailIMAPFramer.Failure.responseTooLarge {
            fail(.responseTooLarge)
            return
        } catch {
            fail(.invalidResponse)
            return
        }
        if let failure {
            finish(.failure(failure))
            return
        }
        guard !readInProgress else { return }
        readInProgress = true
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, complete, error in
            guard let self else { return }
            readInProgress = false
            if let data {
                framer.append(data)
                received.withLock { $0 += data.count }
            }
            if complete || error != nil { failure = .disconnected }
            deliver()
        }
    }

    private func finish(_ result: Result<MailIMAPResponse?, Error>) {
        timer?.cancel()
        timer = nil
        let current = waiter
        waiter = nil
        interruptible = false
        current?.resume(with: result)
    }

    private func fail(_ error: MailIMAPError) {
        if failure == nil { failure = error }
        finish(.failure(error))
        connection.stateUpdateHandler = nil
        connection.viabilityUpdateHandler = nil
        connection.betterPathUpdateHandler = nil
        connection.pathUpdateHandler = nil
        connection.cancel()
    }
}
