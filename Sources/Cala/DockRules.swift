import Foundation

enum AppSlot {
    static func id(key: String, pid: pid_t, seen: inout Set<String>, reserved: Set<String>) -> String {
        if seen.insert(key).inserted { return key }
        var id = "\(key)#\(pid)"
        while reserved.contains(id) || !seen.insert(id).inserted { id += "#" }
        return id
    }

    static func order(_ keys: [String]) -> [String] {
        var seen = Set<String>()
        return keys.filter { seen.insert($0).inserted }
    }
}

enum AppQuit {
    /// Apps Cala offers to quit, in the bar's menu and with Q in the switcher. macOS does not reopen Finder after a normal quit.
    static func isAllowed(bundleID: String?, isRegular: Bool) -> Bool {
        isRegular && !["com.apple.finder", "com.apple.dock"].contains(bundleID?.lowercased() ?? "")
    }
}

struct WindowReadBudget {
    private var timeouts = 0
    var exhausted: Bool { timeouts >= 2 }

    mutating func record(timedOut: Bool) {
        if timedOut { timeouts += 1 }
    }
}

struct DockBadgeState {
    struct App {
        let id: String
        let pid: pid_t?
        let name: String?
        let path: String?

        static func isEligible(isRegular: Bool, isTerminated: Bool) -> Bool {
            isRegular && !isTerminated
        }
    }

    struct Tile {
        let subrole: String?
        let name: String?
        let path: String?
        let label: String?

        init(subrole: String? = "AXApplicationDockItem", name: String?, path: String?, label: String?) {
            self.subrole = subrole
            self.name = name
            self.path = path
            self.label = label.flatMap { $0.isEmpty ? nil : $0 }
        }
    }

    private struct Badge {
        let label: String
        let pids: Set<pid_t>
    }

    var labels: [String: String] { badges.mapValues(\.label) }
    private var badges: [String: Badge] = [:]
    private var sampledPIDs: [String: Set<pid_t>] = [:]

    func label(for id: String) -> String? { badges[id]?.label }

    mutating func beginPoll(apps: [App]) {
        sampledPIDs = Dictionary(grouping: apps.filter { $0.pid != nil }, by: \.id)
            .mapValues { Set($0.compactMap(\.pid)) }
    }

    mutating func appLaunched(id: String, apps: [App]) {
        reconcileBadge(id: id, livePIDs: Set(apps.filter { $0.id == id }.compactMap(\.pid)))
    }

    mutating func appTerminated(id: String, pid: pid_t, apps: [App]) {
        let remaining = Set(apps.filter { $0.id == id }.compactMap(\.pid)).subtracting([pid])
        reconcileBadge(id: id, livePIDs: remaining)
        sampledPIDs[id]?.remove(pid)
    }

    private mutating func reconcileBadge(id: String, livePIDs: Set<pid_t>) {
        guard let badge = badges[id] else { return }
        badges[id] = badge.pids.isDisjoint(with: livePIDs) ? nil : Badge(label: badge.label, pids: livePIDs)
    }

    mutating func finishPoll(tiles: [Tile], apps: [App]) {
        let appTiles = tiles.filter { $0.subrole == "AXApplicationDockItem" }
        let tilesByName = Dictionary(grouping: appTiles, by: \.name)
        let idsByName = Dictionary(grouping: apps, by: \.name).mapValues { Set($0.map(\.id)) }
        let appsByID = Dictionary(grouping: apps.filter { $0.pid != nil }, by: \.id)
        badges = badges.filter { appsByID[$0.key] != nil }

        for (id, instances) in appsByID {
            let livePIDs = Set(instances.compactMap(\.pid))
            reconcileBadge(id: id, livePIDs: livePIDs)
            // This reading belongs to the instances present when the AX poll started.
            guard let sampled = sampledPIDs[id], !sampled.isDisjoint(with: livePIDs) else { continue }

            let paths = Set(instances.compactMap(\.path))
            let pathMatches = appTiles.filter { $0.path.map(paths.contains) == true }
            let label: String?
            if pathMatches.isEmpty {
                let nameMatches = Set(instances.compactMap(\.name)).compactMap { name -> Tile? in
                    guard idsByName[name]?.count == 1, let matches = tilesByName[name], matches.count == 1,
                          let tile = matches.first, tile.path == nil else { return nil }
                    return tile
                }
                label = nameMatches.count == 1 ? nameMatches.first?.label : nil
            } else {
                label = pathMatches.last(where: { $0.label != nil })?.label
            }
            badges[id] = label.map { Badge(label: $0, pids: livePIDs) }
        }
        sampledPIDs.removeAll()
    }
}

/// Pure decisions for the Dock's `no-bouncing` override (DockControl) and the bar's attention cue (AppAttention).
/// The hidden Dock opens itself, whatever its auto-hide delay, when an app asks for attention. `no-bouncing` stops that.
enum DockNoBouncing {
    /// What Cala remembers of the user's own `no-bouncing`.
    struct Backup: Equatable {
        /// False: nothing recorded (never applied, or a backup from a version that did not write `no-bouncing`).
        var saved = false
        /// The original value; nil means the key was absent.
        var value: Bool?
    }

    enum Write: Equatable { case keep, set(Bool), remove }

    /// Applying the override: record the user's value once (never over an earlier record), then make it true.
    /// `calaHidDockUnrecorded`: the Dock holds Cala's exact hidden values but no backup says so (the config was lost or
    /// failed to load). A `true` found then is Cala's own write, so the original is recorded as absent, never as true.
    static func apply(current: Bool?, backup: Backup, calaHidDockUnrecorded: Bool = false) -> (backup: Backup, write: Write) {
        let original = calaHidDockUnrecorded && current == true ? nil : current
        let recorded = backup.saved ? backup : Backup(saved: true, value: original)
        return (recorded, current == true ? .keep : .set(true))
    }

    /// A restored value other than true means bouncing should come back, which the Dock only does after a restart.
    static func needsRestart(_ w: Write) -> Bool { w == .remove || w == .set(false) }

    /// Giving it back: only while Cala's value is still there. A value the user changed since is theirs to keep.
    static func restore(current: Bool?, backup: Backup) -> (backup: Backup, write: Write) {
        guard backup.saved, current == true else { return (Backup(), .keep) }
        switch backup.value {
        case nil: return (Backup(), .remove)
        case true?: return (Backup(), .keep)
        case false?: return (Backup(), .set(false))
        }
    }
}

struct DockVisibility: Equatable {
    var autohide: Bool?
    var delay: Double?

    static let hidden = DockVisibility(autohide: true, delay: 1000)

    var isHidden: Bool { autohide == true && (delay ?? 0) >= 100 }

    /// A relaunch can find Cala's delay missing. Keep the original settings in that case.
    func backupForHide(saved: DockVisibility?, overridePending: Bool?) -> DockVisibility {
        if overridePending != false, autohide == true, delay == nil, let saved { return saved }
        if autohide != true, delay == Self.hidden.delay {
            return DockVisibility(autohide: autohide, delay: overridePending == false ? nil : saved?.delay)
        }
        return self
    }
}

/// A quit that is really a relaunch (installer, update, "Reopen Cala") keeps the Dock hidden: the next copy hides it again
/// at once, and giving it back in between restarts the Dock twice, which shows it for a moment each time.
enum DockRelaunch {
    /// File the installer writes just before it quits Cala (install.sh).
    static let markerName = "relaunch-pending"
    /// A marker older than this was left by an install that did not quit Cala; a later quit gives the Dock back.
    static let markerMaxAge: Double = 30

    /// `markerAge`: seconds since the installer wrote its marker, nil when there is none.
    static func keepsHidden(relaunching: Bool, markerAge: Double?) -> Bool {
        if relaunching { return true }
        guard let markerAge else { return false }
        return markerAge >= -5 && markerAge <= markerMaxAge
    }
}

/// Giving the Dock back: what to write, and what to keep when the write cannot be saved.
enum DockRestore {
    struct Input {
        var current: DockVisibility
        var backup: DockVisibility?
        /// Whether Cala wrote the hidden values (nil: legacy backup from before ownership was recorded).
        var overridePending: Bool?
        var includeAdopted: Bool
        var noBouncing: Bool?
        var noBouncingRecord: DockNoBouncing.Backup
    }

    struct Plan: Equatable {
        /// The backed-up preferences, if Cala still owns the override and a value differs.
        var visibility: DockVisibility?
        var noBouncing: DockNoBouncing.Write
        /// The `no-bouncing` record once the restore is saved.
        var noBouncingRecord: DockNoBouncing.Backup
        /// Something was written: synchronize before forgetting any backup.
        var needsSync: Bool
        var restartDock: Bool
    }

    /// nil: nothing recorded, nothing to do.
    static func plan(_ i: Input) -> Plan? {
        guard i.backup != nil || i.noBouncingRecord.saved else { return nil }
        var target: DockVisibility?
        if i.overridePending == false {
            if i.includeAdopted && i.current.isHidden { target = i.backup }
        } else if i.current.delay == DockVisibility.hidden.delay, let backup = i.backup {
            target = DockVisibility(autohide: i.current.autohide == true ? backup.autohide : i.current.autohide,
                                    delay: backup.delay)
        }
        let visibility = target != i.current ? target : nil
        // `no-bouncing` goes back whenever Cala's value is still there, even if the Dock stays hidden by the user:
        // with the bar gone, nothing else would show attention requests.
        let bounce = DockNoBouncing.restore(current: i.noBouncing, backup: i.noBouncingRecord)
        let wrote = visibility != nil || bounce.write != .keep
        return Plan(visibility: visibility, noBouncing: bounce.write, noBouncingRecord: bounce.backup,
                    needsSync: wrote, restartDock: visibility != nil || DockNoBouncing.needsRestart(bounce.write))
    }

    /// Forget the backups only once the restore is on disk; a failed synchronize keeps them for the next try.
    static func clearsRecords(_ p: Plan, synced: Bool) -> Bool { !p.needsSync || synced }
}

/// Which bar icons show the attention cue. A request shows while the app wants attention and at least `minimum`
/// seconds, so a short (informational, ~1 s) request is still noticed; activating the app ends it at once.
enum AttentionCue {
    struct State: Equatable {
        /// Process id -> when its cue started.
        var since: [Int32: Double] = [:]
    }

    static func update(_ state: inout State, wanting: Set<Int32>, frontmost: Int32?, now: Double, minimum: Double = 1.6) -> Set<Int32> {
        var next: [Int32: Double] = [:]
        for pid in wanting where pid != frontmost { next[pid] = state.since[pid] ?? now }
        for (pid, start) in state.since where next[pid] == nil && pid != frontmost && now - start < minimum { next[pid] = start }
        state.since = next
        return Set(next.keys)
    }

    /// Cues that started and stopped between two published sets.
    static func changes(from old: Set<Int32>, to new: Set<Int32>) -> (started: Set<Int32>, stopped: Set<Int32>) {
        (new.subtracting(old), old.subtracting(new))
    }
}
