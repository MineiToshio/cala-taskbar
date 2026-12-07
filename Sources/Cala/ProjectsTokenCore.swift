import Foundation

/// What Settings and the tray know about a saved Vercel or Sentry token, decided without reading the secret.
enum ProjectsTokenState: Equatable, Sendable {
    /// Nothing saved.
    case missing
    /// Saved where Cala reads it without any macOS window.
    case stored
    /// Saved by an older Cala in an entry that macOS would only open after asking for the Mac password: the person
    /// pastes the token again and Cala stores it through its Keychain helper.
    case needsRepaste
}

/// Keychain facts gathered with Keychain UI turned off (attributes and access lists only, never the secret).
struct ProjectsTokenProbe: Equatable, Sendable {
    /// The token entry written by the Keychain helper (service "Cala Mail", account "projects:<provider>").
    enum Current: Equatable, Sendable {
        case missing
        /// The helper can read it without a window: its access list and partition trust the helper, keychain unlocked.
        case silent
        /// Reading it would make macOS ask (the entry trusts another program).
        case wouldAsk
        /// The keychain is locked: try again later, never ask to unlock it from a background read.
        case locked
        /// The lookup failed.
        case unknown
    }

    /// The entry written by Cala 1.5.31 and earlier (service "Cala Projects"), trusted only by the build that wrote it.
    enum Legacy: Equatable, Sendable { case missing, present, unknown }

    var current: Current
    var legacy: Legacy
    /// The person saved or removed a token since the helper took over, so the old entry no longer counts.
    var legacyRetired: Bool
}

enum ProjectsTokenPlan: Equatable, Sendable {
    /// No token anywhere.
    case none
    /// Ask the helper for its entry.
    case readCurrent
    /// Read the old entry with Keychain UI off; copy it into the helper's entry if that works, otherwise re-paste.
    case tryLegacy
    case needsRepaste
    /// Could not tell right now (locked keychain, lookup error): report a Keychain problem, decide again later.
    case unavailable
}

enum ProjectsTokenCore {
    /// Account prefix of the helper's entries in service "Cala Mail" (Mail uses e-mail addresses, Tasks "google-tasks:").
    static let accountPrefix = "projects:"
    static let legacyService = "Cala Projects"

    static func account(_ provider: String) -> String { accountPrefix + provider }

    static func plan(_ probe: ProjectsTokenProbe) -> ProjectsTokenPlan {
        switch probe.current {
        case .silent: return .readCurrent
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

    /// The partition list (from the entry's access) lets the helper in: its cdhash, or its Team ID for Developer ID
    /// builds. nil (no partition entry) trusts everyone, as temporary keychains do.
    static func partitionTrusts(_ partitions: [String]?, cdhashes: [String], team: String?) -> Bool {
        guard let partitions else { return true }
        let ids = Set(partitions.map { $0.lowercased() })
        if cdhashes.contains(where: { ids.contains("cdhash:" + $0.lowercased()) }) { return true }
        if let team, !team.isEmpty, ids.contains("teamid:" + team.lowercased()) { return true }
        return false
    }

    /// The helper's entry is read only when nothing can bring up a macOS window: access list and partition trust the
    /// helper and the keychain is unlocked. Anything unknown counts as "would ask".
    static func current(exists: Bool, aclTrusts: Bool?, partitionTrusts: Bool?, locked: Bool?) -> ProjectsTokenProbe.Current {
        guard exists else { return .missing }
        guard let locked else { return .unknown }
        if locked { return .locked }
        return aclTrusts == true && partitionTrusts == true ? .silent : .wouldAsk
    }
}

/// The token each provider resolved to in this Cala process: the Keychain is asked at most once per provider, until
/// a save or removal invalidates it. A read that started before a save cannot overwrite what the save stored.
struct ProjectsTokenCache<Key: Hashable> {
    enum Entry: Equatable, CustomStringConvertible {
        case token(String), missing, needsRepaste

        var state: ProjectsTokenState {
            switch self {
            case .token: .stored
            case .missing: .missing
            case .needsRepaste: .needsRepaste
            }
        }

        /// Never prints the token.
        var description: String {
            switch self {
            case .token: "token(redacted)"
            case .missing: "missing"
            case .needsRepaste: "needsRepaste"
            }
        }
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
