import Foundation

/// What Settings and the tray know about a saved Vercel or Sentry token, decided without reading the secret.
enum ProjectsTokenState: Equatable, Sendable {
    /// Nothing saved.
    case missing
    /// Saved where Cala reads it without any macOS window.
    case stored
    /// Saved in an entry that macOS would only open after asking for the Mac password (written by Cala 1.5.31 or
    /// earlier, or one the current helper is not trusted by): the person pastes the token again and Cala stores it in
    /// an entry the helper can read.
    case needsRepaste
}

/// One of the Keychain helper's entries for a provider (service "Cala Mail", account "projects:<provider>" or
/// "projects:<provider>:<suffix>"), judged from its attributes and access list only.
struct ProjectsTokenEntry: Equatable, Sendable {
    enum Access: Equatable, Sendable {
        /// The helper reads it without a window: access list and partition trust it, no password prompt set.
        case silent
        /// Reading it would make macOS ask.
        case wouldAsk
        /// The access list could not be inspected.
        case unknown
    }

    var account: String
    var modified: Date?
    var access: Access
}

/// Keychain facts gathered with Keychain UI turned off (attributes and access lists only, never the secret).
struct ProjectsTokenProbe: Equatable, Sendable {
    /// What a read of the helper's entries would do.
    enum Current: Equatable, Sendable {
        case missing
        /// Read this account through the helper.
        case silent(String)
        /// Every remaining entry would make macOS ask.
        case wouldAsk
        /// The keychain is locked: try again later, never ask to unlock it from a read.
        case locked
        /// Lookup or inspection failed: try again later.
        case unknown
    }

    /// The entry written by Cala 1.5.31 and earlier (service "Cala Projects"), trusted only by the build that wrote it.
    enum Legacy: Equatable, Sendable { case missing, present, unknown }

    /// The provider's helper entries; nil when the lookup failed.
    var entries: [ProjectsTokenEntry]?
    /// Lock state of the keychain holding them; nil when unknown or there are none.
    var locked: Bool?
    var legacy: Legacy
    /// The person saved or removed a token since the helper took over, so the old entry no longer counts.
    var legacyRetired: Bool
    /// Entries that would ask and were set aside by a later save or removal: never read, written or counted again.
    var ignored: Set<String> = []

    var current: Current {
        guard let entries else { return .unknown }
        return ProjectsTokenCore.current(entries, ignored: ignored, locked: locked)
    }
}

enum ProjectsTokenPlan: Equatable, Sendable {
    /// No token anywhere.
    case none
    /// Ask the helper for this entry.
    case readCurrent(String)
    /// Read the old entry with Keychain UI off; copy it into the helper's entry if that works, otherwise re-paste.
    case tryLegacy
    case needsRepaste
    /// Could not tell right now (locked keychain, lookup or inspection error): a Keychain problem, decided again later.
    case unavailable
}

/// Where a save or removal goes. Entries that would ask are never written: a save into one would update it in place
/// and either fail or make macOS ask, so the token goes to a fresh account and those entries are set aside.
struct ProjectsTokenWrite: Equatable, Sendable {
    /// The account that receives the token; nil when removing.
    var account: String?
    /// Other entries the helper can delete without a window.
    var delete: [String]
    /// Entries to set aside for good (the helper cannot touch them without a window).
    var ignore: [String]
}

enum ProjectsTokenCore {
    /// Account prefix of the helper's entries in service "Cala Mail" (Mail uses e-mail addresses, Tasks "google-tasks:").
    static let accountPrefix = "projects:"
    static let legacyService = "Cala Projects"

    static func account(_ provider: String) -> String { accountPrefix + provider }

    /// "projects:vercel" and "projects:vercel:<suffix>", never "projects:vercelx".
    static func belongs(_ account: String, to provider: String) -> Bool {
        let base = self.account(provider)
        return account == base || account.hasPrefix(base + ":")
    }

    static func entryAccess(aclTrusts: Bool?, partitionTrusts: Bool?, asksForPassword: Bool?) -> ProjectsTokenEntry.Access {
        guard let aclTrusts, let partitionTrusts, let asksForPassword else { return .unknown }
        return aclTrusts && partitionTrusts && !asksForPassword ? .silent : .wouldAsk
    }

    /// The partition list (from the entry's access) lets the helper in: its cdhash, or its Team ID for Developer ID
    /// builds. nil (no partition entry) trusts everyone, as temporary keychains do.
    static func partitionTrusts(_ partitions: [String]?, cdhashes: [String], team: String?) -> Bool {
        guard let partitions else { return true }
        let ids = Set(partitions.map { $0.lowercased() })
        if cdhashes.contains(where: { ids.contains("cdhash:" + $0.lowercased()) }) { return true }
        if let team, !team.isEmpty, ids.contains("teamid:" + team.lowercased()) { return true }
        return false
    }

    /// Result of checking the bundled helper against an access-list application's code requirement: only a failed
    /// requirement (errSecCSReqFailed) means another program; any other error leaves it unknown ("try later").
    static func requirementTrusts(_ status: OSStatus) -> Bool? {
        switch status {
        case 0: true
        case -67050: false // errSecCSReqFailed
        default: nil
        }
    }

    /// The newest entry the helper reads silently wins; anything unknown means "try later", never "re-paste".
    static func current(_ entries: [ProjectsTokenEntry], ignored: Set<String>, locked: Bool?) -> ProjectsTokenProbe.Current {
        let live = entries.filter { !ignored.contains($0.account) }
        guard !live.isEmpty else { return .missing }
        if let best = newest(live.filter { $0.access == .silent }) {
            guard let locked else { return .unknown }
            return locked ? .locked : .silent(best.account)
        }
        return live.contains { $0.access == .unknown } ? .unknown : .wouldAsk
    }

    static func plan(_ probe: ProjectsTokenProbe) -> ProjectsTokenPlan {
        switch probe.current {
        case .silent(let account): return .readCurrent(account)
        case .wouldAsk: return .needsRepaste
        case .locked, .unknown: return .unavailable
        case .missing:
            if probe.legacyRetired { return .none }
            switch probe.legacy {
            case .missing: return .none
            case .present: return .tryLegacy
            case .unknown: return .unavailable
            }
        }
    }

    /// Presence from a plan alone. nil: it takes a silent read of the old entry (tryLegacy) or cannot be told now.
    static func state(_ plan: ProjectsTokenPlan) -> ProjectsTokenState? {
        switch plan {
        case .none: .missing
        case .readCurrent: .stored
        case .needsRepaste: .needsRepaste
        case .tryLegacy, .unavailable: nil
        }
    }

    /// `entries`: every helper entry of the provider, set aside or not. `suffix`: something unique for a fresh account.
    static func write(provider: String, entries: [ProjectsTokenEntry], ignored: Set<String>, removing: Bool,
                      suffix: String) -> ProjectsTokenWrite {
        let live = entries.filter { !ignored.contains($0.account) }
        var silent = live.filter { $0.access == .silent }
        let ignore = live.filter { $0.access != .silent }.map(\.account).sorted()
        if removing { return ProjectsTokenWrite(account: nil, delete: silent.map(\.account).sorted(), ignore: ignore) }
        if let target = newest(silent) {
            silent.removeAll { $0.account == target.account }
            return ProjectsTokenWrite(account: target.account, delete: silent.map(\.account).sorted(), ignore: ignore)
        }
        // No entry the helper may update: a name no entry uses yet, so the helper adds instead of updating.
        // Set-aside names are skipped too: one deleted by hand would otherwise be reused and stay ignored.
        let taken = Set(entries.map(\.account)).union(ignored)
        var account = self.account(provider)
        var extra = 0
        while taken.contains(account) {
            account = self.account(provider) + ":" + suffix + (extra == 0 ? "" : "-\(extra)")
            extra += 1
        }
        return ProjectsTokenWrite(account: account, delete: [], ignore: ignore)
    }

    private static func newest(_ entries: [ProjectsTokenEntry]) -> ProjectsTokenEntry? {
        entries.max { ($0.modified ?? .distantPast, $0.account) < ($1.modified ?? .distantPast, $1.account) }
    }
}

/// The token each provider resolved to in this Cala process: the Keychain is asked at most once per provider, until
/// a save or removal invalidates it. A read that started before a save cannot overwrite what the save stored.
struct ProjectsTokenCache<Key: Hashable> {
    enum Entry: Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        case token(String), missing, needsRepaste

        var state: ProjectsTokenState {
            switch self {
            case .token: .stored
            case .missing: .missing
            case .needsRepaste: .needsRepaste
            }
        }

        /// Never prints the token, also not through debugPrint, dump or a mirror.
        var description: String {
            switch self {
            case .token: "token(redacted)"
            case .missing: "missing"
            case .needsRepaste: "needsRepaste"
            }
        }
        var debugDescription: String { description }
        var customMirror: Mirror { Mirror(self, children: [], displayStyle: .enum) }
    }

    private var entries: [Key: Entry] = [:]
    private var generations: [Key: UInt64] = [:]

    func entry(_ key: Key) -> Entry? { entries[key] }
    func generation(_ key: Key) -> UInt64 { generations[key, default: 0] }

    /// Stores a resolved read. false (nothing stored) when a save or removal happened since `generation` was taken.
    @discardableResult
    mutating func store(_ entry: Entry, for key: Key, generation: UInt64) -> Bool {
        guard generation == self.generation(key) else { return false }
        entries[key] = entry
        return true
    }

    /// Forgets the key and makes every read in flight stale. Returns the new generation.
    @discardableResult
    mutating func invalidate(_ key: Key) -> UInt64 {
        entries.removeValue(forKey: key)
        generations[key, default: 0] &+= 1
        return generations[key, default: 0]
    }
}
