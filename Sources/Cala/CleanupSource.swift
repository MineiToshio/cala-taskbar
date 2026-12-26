import Foundation
import Darwin

/// Orders cleanup rows by the level of review they require.
enum CleanupSafety: Int, Comparable {
    case safe, review, showOnly

    /// Compares levels from safe to informational only.
    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// Identifies each cleanup category independently of its displayed title.
enum CleanupSourceID: String, CaseIterable {
    case toolCaches, xcode, docker, xdgCache, aiModels, browsers, projects, bigFolders, agentHistory, appCaches, worktrees
}

/// Distinguishes a disk measurement, an upper bound, and a tool-reported estimate.
enum CleanupEstimateKind: Equatable {
    case exact, upTo, reported
}

/// Carries the estimated reclaimable bytes and how they were obtained.
struct CleanupEstimate: Equatable {
    var bytes: Int64
    var kind: CleanupEstimateKind
}

/// Describes a bounded command whose executable is an absolute path resolved by the locator.
struct ToolCommand: Equatable, Hashable {
    var executable: String
    var arguments: [String]
    var timeout: TimeInterval
    var extraEnvironment: [String: String] = [:]
    var stdoutLimit = 256 * 1024
    /// The Docker image that `arguments` names by its tags. Approving a command approves this image too:
    /// the same tags on another image are a different command.
    var imageID: String? = nil
}

/// Describes the requested action so it can be revalidated before execution.
enum CleanupOperation: Equatable {
    case none
    /// Empties the roots while preserving the directories themselves and the listed entries.
    case emptyContents(roots: [String], keep: [String])
    /// Removes specific entries using file descriptors without following symlinks.
    case removeItems([String])
    /// Runs the tool's official cleanup commands in order.
    case commands([ToolCommand])
    /// Empties verified regenerable directories in the main checkout.
    case projectRegenerable(repoRoot: String, dirs: [WorktreeRegenerableDir])
}

enum CleanupDependencyState: Equatable {
    case regenerable, needsVerification
}

struct CleanupSharedAccess: Equatable {
    var users = Set<uid_t>()
    var recentUsers = Set<uid_t>()
    private(set) var usersByRoot: [String: Set<uid_t>]?

    init(users: Set<uid_t> = [], recentUsers: Set<uid_t> = []) {
        self.users = users
        self.recentUsers = recentUsers
    }

    init(roots: [String], activityRoots: [String] = [], usage: WorktreeProcessUsage, context: CleanupContext) {
        let reachable = Self.reachability(roots, usage: usage, home: context.home)
        usersByRoot = reachable
        users = Set(reachable.values.flatMap { $0 })
        guard !users.isEmpty else { return }
        let oldest = context.now.timeIntervalSince1970 - 86_400
        func inspect(_ path: String, _ info: stat) {
            let owner = context.entryOwner(path, info.st_uid)
            if users.contains(owner), Double(info.st_mtimespec.tv_sec) >= oldest {
                recentUsers.insert(owner)
            }
        }
        for root in Set(roots + activityRoots).sorted().prefix(16) {
            for suffix in ["/.git/index", "/.git/logs/HEAD", "/index", "/logs/HEAD"] {
                var info = stat()
                let path = root + suffix
                if lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG { inspect(path, info) }
            }
            let fd = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else { continue }
            guard let directory = fdopendir(fd) else { close(fd); continue }
            defer { closedir(directory) }
            for _ in 0..<64 {
                guard let entry = readdir(directory) else { break }
                let name = withUnsafeBytes(of: entry.pointee.d_name) {
                    String(validatingUTF8: $0.baseAddress!.assumingMemoryBound(to: CChar.self))
                }
                guard let name, name != ".", name != ".." else { continue }
                var info = stat()
                if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                    inspect(root + "/" + name, info)
                }
            }
        }
    }

    private static func reachability(_ roots: [String], usage: WorktreeProcessUsage, home: String) -> [String: Set<uid_t>] {
        var reachable: [String: Set<uid_t>] = [:]
        for root in Set(roots) {
            let users = usage.sharedUsers(in: root, home: home)
            if !users.isEmpty { reachable[root] = users }
        }
        return reachable
    }

    func matches(_ roots: [String], usage: WorktreeProcessUsage, home: String) -> Bool {
        let reachable = Self.reachability(roots, usage: usage, home: home)
        if let usersByRoot { return reachable == usersByRoot }
        return Set(reachable.values.flatMap { $0 }) == users
    }

    func sameReachability(as other: Self) -> Bool {
        users == other.users && (users.isEmpty || usersByRoot == other.usersByRoot)
    }

    func approvedUsers(for path: String) -> Set<uid_t> {
        if let usersByRoot { return usersByRoot[path] ?? [] }
        return users
    }

    static func accountName(_ uid: uid_t) -> String? {
        var account = passwd(), result: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: 16_384)
        guard getpwuid_r(uid, &account, &buffer, buffer.count, &result) == 0, result != nil else { return nil }
        if let gecos = account.pw_gecos,
           let displayName = String(cString: gecos).split(separator: ",", omittingEmptySubsequences: false).first,
           !displayName.isEmpty {
            return String(displayName)
        }
        return account.pw_name.map { String(cString: $0) }
    }

    static func names(for users: Set<uid_t>, lookup: (uid_t) -> String?) -> String {
        let names = users.sorted().map { lookup($0) ?? tx("another account", "otra cuenta") }
        return Set(names).sorted().joined(separator: ", ")
    }
}

/// Describes one cleanup offer, including its measurement inputs and safeguards.
struct CleanupRow: Identifiable, Equatable {
    /// A stable, language-independent identifier in the form `<source>:<key>`.
    let id: String
    let source: CleanupSourceID
    var title: String
    var detail: String
    var warning: String? = nil
    var paths: [String] = []
    var measureRoots: [String] = []
    var measureExcluding: [String] = []
    var safety: CleanupSafety
    var recognized: Bool
    var autoMarkable: Bool
    var requiresClosedApps: [String] = []
    var cacheOwner: String? = nil
    /// Non-actionable discoveries are excluded from the cleanup window.
    var blockedReason: String? = nil
    var verificationFailed = false
    var sharedAccess = CleanupSharedAccess()
    var sharedUseApproved = false
    var usageInspectionFailed = false
    var processUsers = Set<WorktreeProcessUsage.Owner>()
    var activeUser: WorktreeProcessUsage.Owner? { processUsers.min { $0.pid < $1.pid } }
    var isUnverified: Bool { verificationFailed || usageInspectionFailed }
    static var sharedUseWarning: String {
        tx("May be in use by another user of this Mac.", "Puede estar en uso por otro usuario de este Mac.")
    }

    func users(in usage: WorktreeProcessUsage, roots: [String]) -> Set<WorktreeProcessUsage.Owner> {
        let users = Set(roots.flatMap { usage.users(in: $0) })
        // History scopes reserve whole stores for overlap checks. Only the selected
        // conversations' own files count as use, and conversations never close a process.
        guard !users.isEmpty, conversationItems != nil else { return users }
        return Set(paths.flatMap { usage.users(in: $0) })
    }

    func matchesProcessRoots(_ roots: [String]) -> Bool {
        if let items = conversationItems {
            return !items.isEmpty && items.flatMap(\.paths) == paths && items.allSatisfy { $0.matchesProcessRoots($0.paths) }
        }
        return !roots.isEmpty && roots.allSatisfy { path in
            guard let expected = identities[path] else { return false }
            return CleanupFS.Identity.read(path) == expected
        }
    }

    mutating func reviewActiveUsers(_ users: Set<WorktreeProcessUsage.Owner>) {
        processUsers = users
        guard let user = activeUser else { return }
        autoMarkable = false
        if warning?.contains(user.label) != true {
            warning = [warning, user.label].compactMap { $0 }.joined(separator: " · ")
        }
    }

    /// Project display metadata, or the activity date of a single conversation.
    var projectName: String? = nil
    var lastUsed: Date? = nil
    var recentlyUsed = false
    var dependencyState: CleanupDependencyState? = nil
    /// Identifies one of the alternative conversation offers.
    var conversationFilter: AgentConversationFilter? = nil
    /// Nil while measurement is pending.
    var estimate: CleanupEstimate? = nil
    /// A cached estimate may be displayed until the current scan finishes measuring.
    var isMeasuring = false
    var awaitingClaims = false
    /// Set only on the copies the window shows: an open app that Cala will not close makes deletion refuse the row.
    var openAppReason: String? = nil
    var operation: CleanupOperation
    var revealPath: String? = nil

    /// Immutable inputs from the discovery that produced this offer.
    struct Discovery: Equatable {
        let generation: UUID
        let home: String
        let claimed: [String]
    }
    var discovery: Discovery? = nil
    /// Canonical overlap keys resolved by discovery before publication.
    var canonicalSelectionRoots: [String]? = nil
    var identities: [String: CleanupFS.Identity] = [:]
    /// Names can be reused after a Docker volume is removed.
    var dockerVolumeCreation: [String: String] = [:]
    var dependencyFolders: [WorktreeRegenerableDir] = []
    var needsDependencyInventory = false
    var needsCacheInventory = false
    /// Frozen, individually revalidated actions behind a conversation filter.
    var conversationItems: [CleanupRow]? = nil

    var isSelectable: Bool {
        isEligible && !needsDependencyInventory && !dependencyFolders.contains { $0.pinnedInventory == nil }
    }

    /// Tracks eligibility even while an offer's inventory is being prepared.
    var isEligible: Bool {
        // Grouped offers and conversation filters can contribute any positive size.
        let grouped: Set<CleanupSourceID> = [.browsers, .toolCaches, .xcode, .docker, .projects, .agentHistory]
        let minimum = grouped.contains(source) ? 1 : CleanupLimits.minimumOffer
        return safety != .showOnly && blockedReason == nil && (estimate.map { $0.bytes >= minimum } ?? true)
    }

    /// Includes only selectable, recognized safe rows that opt into automatic selection.
    var isRecommended: Bool { !isUnverified && sharedAccess.users.isEmpty && processUsers.isEmpty && autoMarkable && recognized && safety == .safe && isSelectable }

    func appBlockReason(_ apps: [RunningAppInfo]) -> String? {
        if let owner = cacheOwner, let app = apps.first(where: { $0.ownsCache(named: owner) }) {
            return CleanupText.closeApp(app.name ?? app.executableName ?? owner)
        }
        let ids = requiresClosedApps.map { $0.lowercased() }
        guard let app = apps.first(where: { app in
            guard let id = app.bundleID?.lowercased() else { return false }
            return ids.contains(id) || (ids.contains("org.mozilla.firefox") && id.hasPrefix("org.mozilla.firefox"))
        }) else { return nil }
        let name = app.name ?? title.components(separatedBy: " — ")[0]
        if source == .xcode { return tx("Close Xcode to free up this space.", "Cierra Xcode para liberar este espacio.") }
        return CleanupText.closeApp(name)
    }
}

/// Defines the shared size, age, count, and concurrency limits for cleanup.
enum CleanupLimits {
    static let minimumOffer: Int64 = 1_000_000
    static let rescanAfter: TimeInterval = 600
    static let lateBrowserQuit: TimeInterval = 60
    static let projectQuiet: TimeInterval = 7 * 86_400
    static let oldConversations: TimeInterval = 180 * 86_400
    static let bigFolderCount = 10
    static let bigFolderMinimum: Int64 = 200_000_000
    static let snapshotMaxFile: Int64 = 100_000_000
    static let snapshotMaxBytes: Int64 = 200_000_000
    // Even a tiny loose Git object occupies a filesystem block.
    static func snapshotCost(_ bytes: Int64) -> Int64 { max(4096, bytes) }
    static let parallelMeasures = 4
    static let progressiveWorkers = 8
}

/// Identifies a running app without depending on the app framework.
struct RunningAppInfo: Hashable {
    let bundleID: String?
    let name: String?
    let executableName: String?

    func ownsCache(named folder: String) -> Bool {
        let key = folder.lowercased()
        if key == name?.lowercased() || key == executableName?.lowercased() { return true }
        guard let id = bundleID?.lowercased(), !id.isEmpty else { return false }
        return key == id || key.hasPrefix(id + ".")
    }
}

/// Supplies the home, tools, and state used to discover, measure, and revalidate offers.
enum CleanupDeletionPhase: String {
    case checking, closing, backingUp, verifying, deleting

    var title: String {
        switch self {
        case .checking: return tx("Checking", "Revisando")
        case .closing: return tx("Closing processes", "Cerrando procesos")
        case .backingUp: return tx("Saving a backup", "Guardando copia")
        case .verifying: return tx("Checking the backup", "Comprobando la copia")
        case .deleting: return tx("Deleting files", "Borrando archivos")
        }
    }

    /// Nothing has been deleted in these phases.
    var isPreparation: Bool { self == .checking || self == .closing }

    func title(item: Int, of total: Int) -> String {
        self == .checking ? tx("Checking \(item) of \(total)…", "Revisando \(item) de \(total)…")
            : tx("\(title) · \(item) of \(total)", "\(title) · \(item) de \(total)")
    }
}

enum CleanupDeletionUpdate {
    case phase(CleanupDeletionPhase)
    case filesDeleted(Int, total: Int)
    /// Bytes deleted so far in the current item. A total of 0 means unknown: the item's estimate is used.
    case bytesDeleted(Int64, total: Int64)
    /// A complete sentence about what the row is waiting for. The next update clears it.
    case waiting(String)
    /// A complete sentence about how the row is being deleted. It stays until the row ends.
    case note(String)
}

struct CleanupContext {
    let home: String
    let environment: LoginEnvironment
    let tools: ToolLocating
    let runner: ToolRunning
    /// Captured on the main thread and refreshed before execution.
    var runningApps: [RunningAppInfo]
    let ownBundleID: String?
    /// Nil means the busy paths could not be determined and direct deletion is disallowed.
    private let resourceUsage: (String) -> [String]?
    var scanUsage: CleanupLookup<WorktreeProcessUsage?>?
    var liveUsage: (() -> WorktreeProcessUsage?)?
    var approvedSharedAccess = CleanupSharedAccess()
    /// Allows tests to simulate ownership without changing the real filesystem UID.
    var entryOwner: (String, uid_t) -> uid_t = { _, uid in uid }

    func ownsRoot(_ path: String) -> Bool {
        CleanupFS.owner(of: path, lookup: entryOwner) == getuid()
    }
    var allowProcessTermination = false

    func busyPaths(for resource: String) -> [String]? {
        guard let liveUsage else { return resourceUsage(resource) }
        guard let users = processUsers(for: [resource], capture: liveUsage) else { return nil }
        return users.isEmpty ? [] : [resource]
    }

    /// Bind one fresh process snapshot to all roots of the same deletion.
    func processUsers(for roots: [String], capture: () -> WorktreeProcessUsage?) -> Set<WorktreeProcessUsage.Owner>? {
        let identities = roots.compactMap(CleanupFS.Identity.read)
        guard identities.count == roots.count, let usage = capture(), !usage.ownInspectionFailed else { return nil }
        var users = Set<WorktreeProcessUsage.Owner>()
        for (root, identity) in zip(roots, identities) {
            guard usage.sharedUsers(in: root, home: home) == approvedSharedAccess.approvedUsers(for: root),
                  CleanupFS.Identity.read(root) == identity else { return nil }
            users.formUnion(usage.users(in: root))
        }
        return users
    }
    var refreshProjects: () -> [DiscoveredProject]
    private let loadProjects: () -> [DiscoveredProject]
    var scopedProjects: [DiscoveredProject]?
    var projects: [DiscoveredProject] { scopedProjects ?? loadProjects() }
    var previewCache: CleanupPreviewCache?
    var codexThreadIndex: CleanupLookup<[String: [CodexCleanupThread]]?>?
    var historyIndexOnly = false
    var deferChecks = false
    var deferToolValidation = false
    var loadConfiguredProjects: () -> [DiscoveredProject] = { [] }
    var browserClosedByCala = false
    var browserIsRunning: (() -> Bool)?
    var deferProjectInventory = false
    var now: Date
    var isCancelled: () -> Bool
    /// True from the moment the owner cancels, also while a row is losing files, when `isCancelled` stays false.
    /// A source that deletes several units checks it between them, and always finishes the one in progress.
    var stopRequested: () -> Bool = { false }
    var approvedEntries: [String: CleanupFS.Identity]?
    var deletionProgress: ((CleanupDeletionUpdate) -> Void)?
    let sameVolumeAsHome: (String) -> Bool
    /// Paths already offered by earlier sources in the discovery order.
    var claimed: [String] = []

    let refreshRunningApps: () -> [RunningAppInfo]

    init(home: String, environment: LoginEnvironment, tools: ToolLocating, runner: ToolRunning,
         runningApps: [RunningAppInfo], ownBundleID: String?, busyPaths: @escaping () -> [String]? = { nil },
         projects: [DiscoveredProject], now: Date, isCancelled: @escaping () -> Bool,
         sameVolumeAsHome: @escaping (String) -> Bool, claimed: [String] = [],
         refreshRunningApps: (() -> [RunningAppInfo])? = nil,
         resourceUsage: ((String) -> [String]?)? = nil,
         refreshProjects: (() -> [DiscoveredProject])? = nil,
         loadProjects: (() -> [DiscoveredProject])? = nil) {
        self.home = home
        self.environment = environment
        self.tools = tools
        self.runner = runner
        self.runningApps = runningApps
        self.ownBundleID = ownBundleID
        self.resourceUsage = resourceUsage ?? { _ in busyPaths() }
        self.refreshProjects = refreshProjects ?? { projects }
        self.loadProjects = loadProjects ?? { projects }
        self.now = now
        self.isCancelled = isCancelled
        self.sameVolumeAsHome = sameVolumeAsHome
        self.claimed = claimed
        self.refreshRunningApps = refreshRunningApps ?? { runningApps }
    }
}

struct CleanupPartialDeletion: Equatable {
    let deletedFolders: [String]
    let keptFolders: [String]
    /// What was left because the owner canceled. It counts as not run, never as kept.
    var notRun: String? = nil

    var detail: String {
        var text = deletedFolders.joined(separator: ", ")
        if !keptFolders.isEmpty || notRun == nil {
            let kept = keptFolders.joined(separator: ", ")
            text += tx(" (kept: \(kept))", " (conservado: \(kept))")
        }
        if let notRun { text += tx(" · not run: \(notRun)", " · sin ejecutar: \(notRun)") }
        return text
    }
}

/// Reports completion and any problems for a single row.
struct CleanupRunResult: Equatable {
    var rowID: String
    var done: Bool
    var problems: [String] = []
    var freedBytes: Int64? = nil
    var skippedItems: Int? = nil
    /// What the owner can do about whatever was kept. Without it the result suggests a new scan.
    var nextStep: String? = nil
    /// A fresh safety check kept some targets, even if others in the row were deleted.
    var deletionWasBlocked = false
    var partialDeletion: CleanupPartialDeletion? = nil
    /// Completed work that still deserves a note in the result (shown even when `done`).
    var warnings: [String] = []
}

/// Discovers, measures, and executes cleanup offers for one source.
protocol CleanupSource {
    /// Primary identifier for the source, which may emit rows in related categories.
    var id: CleanupSourceID { get }

    /// If present, all paths that can be offered lie beneath these canonical roots.
    func discoveryRoots(_ ctx: CleanupContext) -> [String]?

    /// Discovers offers off the main thread without deleting or downloading anything.
    func discover(_ ctx: CleanupContext) -> [CleanupRow]

    /// Can publish a partial list while the complete list is still being discovered.
    func discoverPreview(_ ctx: CleanupContext, publish: ([CleanupRow]) -> Void) -> [CleanupRow]

    /// Recheck the given rows in a single affected group after deletion.
    func rediscover(_ rows: [CleanupRow], _ ctx: CleanupContext) -> [CleanupRow]

    /// Finish classification on the measurement queue before exposing a candidate.
    func prepareForMeasurement(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRow

    /// Estimates reclaimable space for the row, or returns nil if unavailable.
    func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate?

    /// Completes any offer-specific checks after size measurement on a worker.
    func prepareMeasured(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRow

    /// Rediscovers the offer and checks current safeguards before acting.
    func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult
}

extension CleanupSource {
    func discoverPreview(_ ctx: CleanupContext, publish: ([CleanupRow]) -> Void) -> [CleanupRow] { discover(ctx) }

    func rediscover(_ rows: [CleanupRow], _ ctx: CleanupContext) -> [CleanupRow] {
        rows.map { old in
            var row = old
            row.estimate = nil
            return row
        }
    }
    func discoveryRoots(_ ctx: CleanupContext) -> [String]? { nil }
    func prepareForMeasurement(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRow { row }
    func prepareMeasured(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRow { row }
}

/// Opt-in phase accounting for the read-only cleanup benchmark.
enum CleanupTiming {
    private static let enabled = ProcessInfo.processInfo.environment["CALA_CLEANUP_TIMING"] == "1"
    private static let lock = NSLock()
    private static var phases: [String: (count: Int, seconds: TimeInterval)] = [:]

    static func measure<T>(_ phase: String, _ body: () -> T) -> T {
        guard enabled else { return body() }
        let start = ProcessInfo.processInfo.systemUptime
        defer {
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            lock.withLock {
                let previous = phases[phase, default: (0, 0)]
                phases[phase] = (previous.count + 1, previous.seconds + elapsed)
            }
        }
        return body()
    }

    static func event(_ phase: String, since start: Date, count: Int) {
        guard enabled else { return }
        NSLog("Cala cleanup %@ %.3fs (%d)", phase, Date().timeIntervalSince(start), count)
    }

    static func processes(watchers: [String], inaccessible: Int) {
        guard enabled else { return }
        NSLog("Cala cleanup process scan skipped %d inaccessible processes and watchers %@", inaccessible,
              watchers.joined(separator: ", "))
    }

    static func log() {
        guard enabled else { return }
        for phase in drain() { NSLog("Cala cleanup %@", phase) }
    }

    static func drain() -> [String] {
        lock.withLock {
            defer { phases.removeAll() }
            return phases.keys.sorted().compactMap { key in
                phases[key].map { String(format: "%@ %.3fs (%d calls)", key, $0.seconds, $0.count) }
            }
        }
    }
}

/// What the owner can do about something that was kept.
enum CleanupNextStep: Equatable {
    case scanAgain, tryAgain, closeApps, waitForSync, quit(String), otherAccount
    case codex, claude, docker, xcode, cache, project, worktree

    var text: String {
        switch self {
        case .scanAgain:
            return tx("Scan again and select it if you still want to delete it.", "Vuelve a analizar y márcalo si aún quieres borrarlo.")
        case .tryAgain:
            return tx("Scan again and retry.", "Vuelve a analizar e inténtalo otra vez.")
        case .closeApps:
            return tx("Close what is using it and scan again.", "Cierra lo que lo está usando y vuelve a analizar.")
        case .waitForSync:
            return tx("Wait for the sync to finish and scan again.", "Espera a que termine la sincronización y vuelve a analizar.")
        case .quit(let name):
            return tx("Quit \(name) yourself and scan again.", "Cierra \(name) y vuelve a analizar.")
        case .otherAccount:
            return tx("Delete it from the account that owns those files.", "Bórralo desde la cuenta dueña de esos archivos.")
        case .codex:
            return tx("Quit Codex, scan again and retry. Don’t delete its files by hand: Codex keeps an index of them.",
                      "Cierra Codex, vuelve a analizar e inténtalo otra vez. No borres sus archivos a mano: Codex lleva un índice de ellos.")
        case .claude:
            return tx("Close Claude Code, scan again and retry.", "Cierra Claude Code, vuelve a analizar e inténtalo otra vez.")
        case .docker:
            return tx("Check in Docker what still uses the rest, then scan again. Don’t delete Docker’s files by hand.",
                      "Mira en Docker qué sigue usando el resto y vuelve a analizar. No borres los archivos de Docker a mano.")
        case .xcode:
            return tx("Quit Xcode, scan again and retry.", "Cierra Xcode, vuelve a analizar e inténtalo otra vez.")
        case .cache:
            return tx("Stop any install or build in progress, scan again and retry.",
                      "Detén las instalaciones o compilaciones en curso, vuelve a analizar e inténtalo otra vez.")
        case .project:
            return tx("Close the editors and servers that use the project, scan again and retry.",
                      "Cierra los editores y servidores que usen el proyecto, vuelve a analizar e inténtalo otra vez.")
        case .worktree:
            return tx("Scan again and retry. Don’t delete the folder by hand: Git would keep a broken record of it. Any work Cala saved is in “Recover a worktree…”.",
                      "Vuelve a analizar e inténtalo otra vez. No borres la carpeta a mano: Git guardaría un registro roto. Lo que Cala haya guardado está en «Recuperar un worktree…».")
        }
    }

    /// Nobody can close the service that syncs iCloud Drive and similar folders. It lets go when it finishes.
    static func free(_ users: Set<WorktreeProcessUsage.Owner>) -> Self {
        users.contains { !$0.isFileSync } ? .closeApps : .waitForSync
    }

    static func after(_ reason: String) -> Self {
        reason.contains(CleanupFS.foreignFilesMessage) ? .otherAccount : .scanAgain
    }

    /// For something that began to be deleted and could not be finished.
    static func after(_ reason: String?, failedIn item: CleanupHistory.ItemInfo) -> Self {
        if let reason, reason.contains(CleanupFS.foreignFilesMessage) { return .otherAccount }
        if item.kind == "worktree" { return .worktree }
        switch item.source.flatMap(CleanupSourceID.init(rawValue:)) {
        case .agentHistory: return item.id.hasPrefix("agentHistory:codex:") ? .codex : .claude
        case .docker: return .docker
        case .xcode: return .xcode
        case .toolCaches: return .cache
        case .projects: return .project
        case .browsers: return .quit(item.title)
        default: return .tryAgain
        }
    }
}

/// Why something that apps are using is kept.
enum CleanupUse {
    static var notChecked: String { tx("Cala couldn’t check which apps are using it.", "Cala no pudo comprobar qué apps lo están usando.") }

    private static func names(_ users: Set<WorktreeProcessUsage.Owner>) -> String {
        Set(users.map(\.cleanupName)).sorted().joined(separator: ", ")
    }

    static func inUse(by users: Set<WorktreeProcessUsage.Owner>) -> String {
        guard users.isEmpty || users.contains(where: { !$0.isFileSync }) else {
            return tx("iCloud or another file sync is using it.", "iCloud u otra sincronización de archivos lo está usando.")
        }
        return tx("In use by \(names(users)).", "En uso por \(names(users)).")
    }

    static func notClosed(_ users: Set<WorktreeProcessUsage.Owner>) -> String {
        tx("Cala couldn’t close \(names(users)).", "Cala no pudo cerrar \(names(users)).")
    }
}

extension WorktreeProcessUsage.Owner {
    var isFileSync: Bool { ["fileproviderd", "bird"].contains(name) }
    var cleanupName: String {
        isGitFSMonitor ? "Git fsmonitor" : isFileSync ? tx("file sync", "sincronización de archivos") : name
    }
}
