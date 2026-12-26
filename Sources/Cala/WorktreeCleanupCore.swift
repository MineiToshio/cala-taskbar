import Foundation

// Worktree cleanup core: classifies every change in each linked worktree of a repository, decides whether removing
// it can lose work, finds the dependency and cache folders that can be emptied, and removes worktrees inner-first
// after saving a Git snapshot. Foundation only, so the check script can compile it on
// its own. Rule above all: when in doubt the answer is `unique` or `error`, never removable, and branches are never
// deleted.

// MARK: - Model

enum WorktreeChangeKind: String, Equatable {
    case identicalToCommitted, generated, unique
}

struct WorktreeFileChange: Equatable {
    /// Relative to the worktree. Folders end in "/".
    let path: String
    /// Porcelain code without padding ("M", "MM", "??", "!!", "D", "R", ...).
    let status: String
    let kind: WorktreeChangeKind
    /// For identicalToCommitted: the ref that holds the same blob ("HEAD", a branch, "origin/main").
    let matchedRef: String?
    /// Lines (0 for binaries or when it does not apply).
    let added: Int
    let removed: Int
    /// Size in the worktree (0 when deleted or a folder).
    let bytes: Int64
    /// Binary, or larger than 8 MB: lines are not counted (0) and `bytes` stands for the change.
    var binary: Bool = false
    /// Type, size, modification time and content hash at scan time. Removal refuses when it no longer matches.
    var fingerprint: String = ""
}

enum WorktreeVerdict: Equatable {
    case locked
    case busy
    case foreignNested(String)
    case cleanMerged
    case clean
    case disposable
    case unique
    case error(String)

    var removable: Bool {
        switch self {
        case .cleanMerged, .clean, .disposable: return true
        default: return false
        }
    }

    /// Work that exists only here: the copy needs explicit review.
    var hasUniqueWork: Bool { self == .unique }

    /// Dependency and cache folders may be emptied: everything but locked, in use, another project inside or an error.
    var allowsEmptying: Bool {
        switch self {
        case .cleanMerged, .clean, .disposable, .unique: return true
        default: return false
        }
    }

    /// locked > error > foreignNested > busy > unique > disposable > clean > cleanMerged
    var severity: Int {
        switch self {
        case .locked: return 7
        case .error: return 6
        case .foreignNested: return 5
        case .busy: return 4
        case .unique: return 3
        case .disposable: return 2
        case .clean: return 1
        case .cleanMerged: return 0
        }
    }

    static func worst(_ a: WorktreeVerdict, _ b: WorktreeVerdict) -> WorktreeVerdict {
        b.severity > a.severity ? b : a
    }
}

struct WorktreeNode: Equatable {
    let path: String
    let branch: String?
    let head: String
    let locked: Bool
    let detached: Bool
    var identity: WorktreeDirectoryID?
    var pinnedInventory: WorktreeCleanupCore.PinnedInventory?
    var adminPath: String?
    var adminInventory: WorktreeCleanupCore.PinnedInventory?
    var childContainers: [String: WorktreeDirectoryID] = [:]
    var children: [WorktreeNode] = []
    var changes: [WorktreeFileChange] = []
    var orphanCommits: Int = 0
    /// Newest orphan commits (HEAD when detached and orphan, plus commits only this worktree's HEAD reflog holds).
    var orphanTips: [String] = []
    var inMain: Bool = false
    var onRemote: Bool? = nil
    /// A lock takes precedence in the verdict, but cannot prove the checkout was verified.
    var verificationProblem: String?
    var verificationIssue: WorktreeVerificationIssue?
    /// Why Cala would refuse to delete this copy whatever its files hold. Found by the scan with removal's own rule.
    var deletionObstacle: WorktreeDeletionObstacle?
    var filterReview: WorktreeFilterReview?
    var otherOwner: String?
    var foreignFilesOwner: uid_t?
    var ownershipVerified = false
    var lockIdentity: CleanupFS.Identity?
    var outsideBase = false
    var verdict: WorktreeVerdict = .error("not scanned")
    var groupVerdict: WorktreeVerdict = .error("not scanned")
    /// Dependency and cache folders of this worktree (not of its inner worktrees) that can be emptied.
    var regenerable: [WorktreeRegenerableDir] = [] {
        didSet {
            if !ignoredPaths.isEmpty { updateIgnoredLossSummary() }
        }
    }
    /// Newest of the last commit, the worktree's index and its HEAD reflog: when someone last worked here.
    var lastActivity: Date? = nil
    var ignoredActivityIncomplete = false
    var lastCommit: Date? = nil
    /// The reason given to `git worktree lock`, if any.
    var lockReason: String? = nil
    /// Window scans classify Git changes separately from the complete physical inventory.
    var cleanupClassification = false

    var omittedFiles = Set<String>()
    var previewMetadataCount: Int?
    // Ephemeral porcelain/index facts, consumed by the background size and loss pass.
    var scanFiles: WorktreeCleanupCore.ScanFiles?
    var untrackedPaths = Set<Data>()
    var ignoredPaths = Set<Data>() {
        didSet { updateIgnoredLossSummary() }
    }
    private(set) var ignoredLossSummary = WorktreeIgnoredLossSummary([])
    private mutating func updateIgnoredLossSummary() {
        let folders = Set(regenerable.filter(\.verifiedLock).compactMap { WorktreeCleanupCore.relative($0.path, to: path) })
        ignoredLossSummary = CleanupTiming.measure("ignored loss summary") {
            WorktreeIgnoredLossSummary(ignoredPaths, regenerableFolders: folders)
        }
    }
    var ignoredFiles: Int { ignoredPaths.count }
    var mayExceedSnapshotLimits: Bool {
        var remaining = CleanupLimits.snapshotMaxBytes
        for change in changes where change.status != "!!" && change.status != "D" {
            // A collapsed directory's own stat does not bound any of its descendants.
            if change.path.hasSuffix("/") { return true }
            let cost = CleanupLimits.snapshotCost(change.bytes)
            if change.bytes > CleanupLimits.snapshotMaxFile || cost > remaining { return true }
            remaining -= cost
        }
        return false
    }

    /// The most that saving the uncommitted files can take: one Git object and one entry in the private bundle each,
    /// as if nothing compressed. The size of a collapsed folder is not known here.
    var backupEstimate: Int64 {
        let saved = changes.filter { !$0.status.contains("D") && $0.status != "!!" && !omittedFiles.contains($0.path) }
        let bytes = saved.reduce(Int64(0)) { $0 + (CleanupLimits.snapshotCost($1.bytes) + 4095) / 4096 * 4096 }
        return 2 * min(bytes, CleanupLimits.snapshotMaxBytes)
    }

    var name: String { (path as NSString).lastPathComponent }
}

/// Display data only. Deletion still checks the complete, byte-exact ignored path set.
struct WorktreeIgnoredLossSummary: Equatable {
    struct Folder: Equatable {
        let path: String
        let count: Int
        let regenerable: Bool
        let regenerableCount: Int
    }

    let folders: [Folder]
    let explicitPaths: [Data]

    let rebuildFolders: [String]

    private static let buildOutputNames = Set([".next", ".nuxt", ".svelte-kit", ".build", ".turbo", ".parcel-cache"].map { Data($0.utf8) })
    private static let directSourceExtensions = Set(["ts", "tsx", "jsx", "swift", "py"].map { Data($0.utf8) })
    private static let patchExtensions = Set(["patch", "diff"].map { Data($0.utf8) })

    init(_ paths: Set<Data>, regenerableFolders: Set<String> = []) {
        let folderNames = Set(regenerableFolders.map { Data($0.utf8) })
        let plain = folderNames.allSatisfy(WorktreeFileNames.isPlain)
        let generated = plain ? folderNames : Set(folderNames.map(WorktreeFileNames.composed))
        var counts: [Data: (total: Int, generated: Int)] = [:]
        var rebuilt = Set<Data>()
        var explicit: [Data] = []
        for path in paths {
            guard let slash = path.firstIndex(of: 47) else { explicit.append(path); continue }
            let top = path.prefix(upTo: slash)
            let leaf = path.suffix(from: path.index(after: path.lastIndex(of: 47) ?? slash))
            // Environment files, patches and loose source drafts may be someone's work.
            // Name them explicitly even when a surrounding ignored folder usually rebuilds.
            let parent = Self.generatedParent(of: path, known: generated, plain: plain)
            let fileExtension = leaf.lastIndex(of: 46).map { leaf.suffix(from: leaf.index(after: $0)) }
            let parentName = parent?.split(separator: 47).last
            let looseSource = parent.map { $0.count + leaf.count + 1 == path.count } == true
                && parentName.map(Self.buildOutputNames.contains) == true
                && fileExtension.map(Self.directSourceExtensions.contains) == true
            let keepExplicit = leaf.starts(with: ".env".utf8) || fileExtension.map(Self.patchExtensions.contains) == true || looseSource
            let directory = keepExplicit ? nil : parent
            counts[top, default: (0, 0)].total += 1
            if let directory {
                rebuilt.insert(directory)
                counts[top, default: (0, 0)].generated += 1
            } else {
                explicit.append(path)
            }
        }
        folders = counts.keys.sorted { $0.lexicographicallyPrecedes($1) }.compactMap { path in
            counts[path].map { .init(path: String(decoding: path, as: UTF8.self),
                                     count: $0.total, regenerable: $0.total == $0.generated, regenerableCount: $0.generated) }
        }
        explicitPaths = explicit.sorted { $0.lexicographicallyPrecedes($1) }
        rebuildFolders = rebuilt.map { String(decoding: $0, as: UTF8.self) }.sorted()
    }
    private static func generatedParent(of path: Data, known: Set<Data>, plain: Bool) -> Data? {
        guard !known.isEmpty else { return nil }
        for separator in path.indices where path[separator] == 47 {
            let prefix = path.prefix(upTo: separator)
            guard known.contains(plain ? prefix : WorktreeFileNames.composed(prefix)) else { continue }
            if prefix.split(separator: 47).last == Data(".turbo".utf8) {
                let child = path.suffix(from: separator + 1)
                guard let relative = String(data: child, encoding: .utf8),
                      WorktreeCleanupCore.isTurboOutput(relative) else { return nil }
            }
            return prefix
        }
        return nil
    }
}

/// Matches the names Git lists with the ones on disk. Finder and most apps store "ñ" as "n" plus a combining tilde. With
/// core.precomposeunicode, Git lists that file with a single "ñ", and macOS opens the same file by either name.
/// An exact match always wins. What is saved, compared and deleted stays bound to the file's identity, not to this.
struct WorktreeFileNames {
    private let exact: Set<Data>
    private let byComposed: [Data: Data]
    /// Two of the names differ only in how their accents are stored.
    let ambiguous: Bool

    init(_ names: Set<Data>) {
        exact = names
        var composed: [Data: Data] = [:], ambiguous = false
        for name in names where !Self.isPlain(name) {
            if composed.updateValue(name, forKey: Self.composed(name)) != nil { ambiguous = true }
        }
        byComposed = composed
        self.ambiguous = ambiguous
    }

    /// The listed name of the same file, or nil.
    func match(_ name: Data) -> Data? {
        if exact.contains(name) { return name }
        return byComposed.isEmpty || Self.isPlain(name) ? nil : byComposed[Self.composed(name)]
    }

    func contains(_ name: Data) -> Bool { match(name) != nil }
    func containsAll(_ names: Set<Data>) -> Bool { names.allSatisfy(contains) }
    /// Names without a match stay as they are, so a later comparison fails on them.
    func matching(_ names: Set<Data>) -> Set<Data> { Set(names.map { match($0) ?? $0 }) }

    static func isPlain(_ name: Data) -> Bool { name.allSatisfy { $0 < 128 } }
    static func composed(_ name: Data) -> Data {
        isPlain(name) ? name : Data(String(decoding: name, as: UTF8.self).precomposedStringWithCanonicalMapping.utf8)
    }
}

/// A folder inside a worktree that only an install or a build writes and that comes back by running the project
/// again (`.next`, SwiftPM's `.build`, Cargo's `target`, Python caches).
struct WorktreeRegenerableDir: Equatable {
    /// Absolute path inside the worktree.
    let path: String
    /// What it is, for the detail ("node_modules", ".next", "Swift .build"...).
    let kind: String
    /// Digest of the relative names and file identities inspected when the directory was offered.
    var inventory: String?
    var verifiedLock = false
    var identity: WorktreeDirectoryID?
    var pinnedInventory: WorktreeCleanupCore.PinnedInventory?
    var projectPermission: [String: CleanupFS.Identity]?
    var previewAllocatedBytes: Int64?
}

/// Include birth time so a stale registration also rejects a recycled inode.
struct WorktreeDirectoryID: Equatable, Codable {
    let device: dev_t
    let inode: ino_t
    let birthSeconds: Int
    let birthNanoseconds: Int

    init?(_ st: stat) {
        guard st.st_mode & S_IFMT == S_IFDIR else { return nil }
        device = st.st_dev
        inode = st.st_ino
        birthSeconds = st.st_birthtimespec.tv_sec
        birthNanoseconds = st.st_birthtimespec.tv_nsec
    }

    static func read(_ path: String) -> Self? {
        var st = stat()
        return lstat(path, &st) == 0 ? Self(st) : nil
    }
}

struct WorktreePrunable: Equatable {
    let path: String
    let reason: String
    let adminDir: String
    let onUnmountedVolume: Bool
    var head: String = ""
    /// Commits only this entry keeps (detached HEAD or its HEAD reflog). Pruning saves them in refs/cala-backups first.
    var orphanCommits: Int = 0
    /// Cala moved its folder to the Trash and locked the entry (`trashLockReason`) so no prune or gc of git can drop
    /// what it references while the copy can still be put back. Cleaning it unlocks it first.
    var trashLocked = false
}

struct WorktreeRepoScan: Equatable {
    let repoRoot: String
    let mainBranch: String
    var roots: [WorktreeNode]
    var prunable: [WorktreePrunable]
    /// Set when the repository itself could not be read (then roots and prunable are empty).
    var error: String? = nil
    /// Registered folders preserved after an interrupted cleanup.
    var stagingLeft: [String] = []
}

struct WorktreeVerificationIssue: Error, Equatable {
    enum Step: Equatable {
        case listing, repository, status, index, attributes, base, commits, activity, processes, inventory, storage

        var label: String {
            switch self {
            case .listing: return tx("Registered worktrees", "Worktrees registrados")
            case .repository: return tx("Git repository", "Repositorio de Git")
            case .status: return tx("Git status", "Estado de Git")
            case .index: return tx("Git index", "Índice de Git")
            case .attributes: return tx("Git attributes", "Atributos de Git")
            case .base: return tx("Base branch", "Rama base")
            case .commits: return tx("Local commits", "Commits locales")
            case .activity: return tx("Last activity", "Última actividad")
            case .processes: return tx("Running processes", "Procesos activos")
            case .inventory: return tx("Files that would be lost", "Archivos que se perderían")
            case .storage: return tx("Worktree folder", "Carpeta del worktree")
            }
        }
    }

    enum Cause: Equatable {
        case timeout, otherUser, git(String), unavailable
    }

    let step: Step
    let cause: Cause

    init(_ step: Step, _ cause: Cause) {
        self.step = step
        self.cause = cause
    }

    init(git step: Step, stderr: String) {
        self.step = step
        if stderr.contains("detected dubious ownership") {
            cause = .otherUser
        } else if stderr == "timed out" {
            cause = .timeout
        } else {
            let line = WorktreeCleanupCore.firstLine(stderr, or: "")
            // Git can quote a path or a configured command. The error category is enough for these.
            let end = line.firstIndex { $0 == "'" || $0 == "\"" || $0 == "/" } ?? line.endIndex
            let detail = String(line[..<end].unicodeScalars.filter {
                !CharacterSet.controlCharacters.contains($0) && !CharacterSet.illegalCharacters.contains($0)
            }.prefix(160)).trimmingCharacters(in: .whitespaces)
            cause = detail.isEmpty ? .unavailable : .git(detail)
        }
    }

    var text: String {
        let reason: String
        switch cause {
        case .timeout: reason = tx("timed out", "se agotó el tiempo de espera")
        case .otherUser: reason = tx("belongs to another user of this Mac", "es de otro usuario de este Mac")
        case .unavailable: reason = tx("could not read it", "no se pudo leer")
        case .git(let detail): reason = detail
        }
        return step.label + " · " + reason
    }
}

/// Something about the repository or the copy that Cala's backup cannot cover, so the copy is never deleted.
enum WorktreeDeletionObstacle: LocalizedError, Equatable {
    case shallow, partialClone, replacedHistory, sharedObjects, storage, layout
    case submodules, conflicts
    /// An unfinished rebase or similar, or a file in Git's folder for this copy that Cala does not know.
    case gitData(String)

    var errorDescription: String? { text }

    var text: String {
        switch self {
        case .shallow:
            return tx("The repository was cloned without its full history, so Cala cannot back up this worktree.",
                      "El repositorio se clonó sin su historial completo y Cala no puede respaldar este worktree.")
        case .partialClone:
            return tx("The repository was cloned without all its files, so Cala cannot back up this worktree.",
                      "El repositorio se clonó sin todos sus archivos y Cala no puede respaldar este worktree.")
        case .replacedHistory:
            return tx("The repository replaces commits with git replace or grafts, so Cala cannot verify a backup.",
                      "El repositorio sustituye commits con git replace o grafts y Cala no puede verificar una copia.")
        case .sharedObjects:
            return tx("The repository takes part of its history from another folder, so Cala cannot verify a backup.",
                      "El repositorio toma parte de su historial de otra carpeta y Cala no puede verificar una copia.")
        case .storage:
            return tx("Cala cannot verify the repository’s Git folder. It is redirected, incomplete or belongs to another user.",
                      "Cala no puede verificar la carpeta de Git del repositorio. Está redirigida o incompleta, o es de otro usuario.")
        case .layout:
            return tx("The main project keeps its Git data outside its own folder. Cala cannot delete its worktrees.",
                      "El proyecto principal guarda sus datos de Git fuera de su carpeta. Cala no puede eliminar sus worktrees.")
        case .submodules:
            return tx("Contains Git submodules, which Cala’s backup does not cover.",
                      "Contiene submódulos de Git, que la copia de Cala no incluye.")
        case .conflicts:
            return tx("Has unresolved merge conflicts. Resolve them or cancel the merge, then scan again.",
                      "Tiene conflictos sin resolver. Resuélvelos o cancela la fusión y vuelve a analizar.")
        case .gitData(let name) where ["rebase-merge", "rebase-apply", "sequencer"].contains(name):
            return tx("A rebase or similar Git operation is unfinished. Finish or cancel it, then scan again.",
                      "Hay un rebase u otra operación de Git sin terminar. Termínala o cancélala y vuelve a analizar.")
        case .gitData(let name):
            return tx("Has Git data that Cala does not recognize (\(name)).",
                      "Tiene datos de Git que Cala no reconoce (\(name)).")
        }
    }
}

struct WorktreeFilterReview: Equatable {
    let driver: String
    let count: Int
    let missingLFS: Bool

    var text: String {
        let files = count == 1
            ? tx("1 file could not be compared", "no se pudo comparar 1 archivo")
            : tx("\(count) files could not be compared", "no se pudo comparar \(count) archivos")
        if missingLFS {
            return tx("Uses Git LFS and git-lfs is not installed", "Usa Git LFS y git-lfs no está instalado") + " · " + files
        }
        return tx("Uses the Git filter \(driver)", "Usa el filtro de Git \(driver)") + " · " + files
    }
}

struct WorktreeCleanupError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

// MARK: - Git runner

enum WorktreeGit {
    /// Resolve Apple's selected Git once. In addition to skipping the shim on each read,
    /// the developer-directory check avoids the installation prompt on machines without Git.
    private static let executable: String? = {
        let result = runProcess("/usr/bin/xcode-select", ["-p"], cwd: nil, env: nil, timeout: 3)
        guard result.status == 0 else { return nil }
        var directory = String(decoding: result.out, as: UTF8.self)
        if directory.hasSuffix("\n") { directory.removeLast() }
        let candidate = directory + "/usr/bin/git"
        if directory.hasPrefix("/"), access(candidate, X_OK) == 0 { return candidate }
        return "/usr/bin/git"
    }()

    static var available: Bool { executable != nil }

    static func run(_ args: [String], cwd: String?, timeout: TimeInterval = 120,
                    input: Data? = nil, extraEnv: [String: String] = [:]) -> (status: Int32, out: String, err: String) {
        let r = runData(args, cwd: cwd, timeout: timeout, input: input, extraEnv: extraEnv)
        return (r.status, String(decoding: r.out, as: UTF8.self), r.err)
    }

    private static let slots = DispatchSemaphore(value: 5)
    private static let cancellationKey = "cala.worktree.git.cancellation"

    static func withCancellation<T>(_ isCancelled: @escaping () -> Bool, _ body: () -> T) -> T {
        let state = Thread.current.threadDictionary
        let previous = state[cancellationKey]
        state[cancellationKey] = isCancelled
        defer { state[cancellationKey] = previous }
        return body()
    }

    private static var cancellation: () -> Bool {
        Thread.current.threadDictionary[cancellationKey] as? () -> Bool ?? { false }
    }

    static func searchPath(_ inherited: String?) -> String {
        ([inherited].compactMap { $0 }.filter { !$0.isEmpty }
            + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]).joined(separator: ":")
    }

    /// Replaced by tests, which cannot create files owned by another account.
    static var ownerReader: (String) -> uid_t? = { path in
        var info = stat()
        return lstat(path, &info) == 0 ? info.st_uid : nil
    }

    static func ownerOtherThanCurrent(_ path: String) -> String? {
        guard let uid = ownerReader(path), uid != geteuid() else { return nil }
        var record = passwd(), result: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: 4096)
        guard getpwuid_r(uid, &record, &buffer, buffer.count, &result) == 0,
              result != nil, let name = record.pw_name else { return String(uid) }
        return String(cString: name)
    }

    /// Reads that never start a configured program: no filter, hook, submodule, external diff or transport.
    /// Anything else needs a `WorktreeConfigView`.
    private static let plainReads: Set<String> = [
        "bundle", "cat-file", "check-attr", "check-ignore", "config", "diff-index", "for-each-ref", "hash-object", "log",
        "ls-files", "ls-tree", "merge-base", "pack-objects", "reflog", "rev-list", "rev-parse", "show", "show-ref", "stripspace",
        "symbolic-ref", "worktree list"]
    /// Writers that fire no hook. Any other one first turns off the hooks named in the configuration.
    private static let hookFree: Set<String> = [
        "bundle", "commit-tree", "for-each-ref", "hash-object", "pack-objects", "rev-parse", "symbolic-ref", "unpack-objects"]

    private static func subcommand(_ args: [String]) -> String {
        var rest = args[...]
        while let first = rest.first, first.hasPrefix("-") { rest = rest.dropFirst(first == "-c" || first == "-C" ? 2 : 1) }
        // `worktree add` checks files out. Only its listing is a plain read.
        return rest.prefix(rest.first == "worktree" ? 2 : 1).joined(separator: " ")
    }

    /// Git 2.54 also runs hooks named in the configuration (`hook.<name>.command`), which `core.hooksPath` does not
    /// cover. nil when they cannot be listed or named exactly.
    private static func configuredHooks(_ cwd: String?) -> [String]? {
        let r = readData(["config", "-z", "--name-only", "--get-regexp", #"^hook\."#], cwd: cwd)
        if r.status == 1, r.out.isEmpty, r.err.isEmpty { return [] }
        guard r.status == 0, let text = String(data: r.out, encoding: .utf8) else { return nil }
        return Set(text.split(separator: "\0").compactMap { key -> String? in
            guard let start = key.firstIndex(of: "."), let end = key.lastIndex(of: "."), start < end else { return nil }
            return String(key[key.index(after: start)..<end])
        }).sorted()
    }

    private static func trustedReadPath(_ cwd: String) -> String? {
        var root = WorktreeCleanupCore.realPath(cwd)
        while root != "/" {
            let dotGit = root + "/.git"
            if WorktreeCleanupCore.pathExists(dotGit) {
                return ownerOtherThanCurrent(root) != nil || ownerOtherThanCurrent(dotGit) != nil ? root : nil
            }
            root = (root as NSString).deletingLastPathComponent
        }
        return nil
    }

    static func readText(_ args: [String], cwd: String?, timeout: TimeInterval = 10,
                     input: Data? = nil, extraEnv: [String: String] = [:], environment: [String: String]? = nil)
        -> (status: Int32, out: String, err: String) {
        let r = readData(args, cwd: cwd, timeout: timeout, input: input, extraEnv: extraEnv, environment: environment)
        return (r.status, String(decoding: r.out, as: UTF8.self), r.err)
    }

    static func readData(_ args: [String], cwd: String?, timeout: TimeInterval = 10,
                         input: Data? = nil, extraEnv: [String: String] = [:], environment: [String: String]? = nil,
                         files: [Int32] = [], cwdFD: Int32? = nil, consume: ((ArraySlice<UInt8>) -> Bool)? = nil) -> (status: Int32, out: Data, err: String) {
        invoke(args, cwd: cwd, timeout: timeout, input: input, extraEnv: extraEnv,
               files: files, environment: environment, readOnly: true, cwdFD: cwdFD, consume: consume)
    }

    /// `extraEnv` is set after the inherited GIT_* variables are cleared (a temporary GIT_INDEX_FILE, say).
    static func runData(_ args: [String], cwd: String?, timeout: TimeInterval = 120,
                        input: Data? = nil, extraEnv: [String: String] = [:], files: [Int32] = [], inputFile: String? = nil, cwdFD: Int32? = nil)
        -> (status: Int32, out: Data, err: String) {
        invoke(args, cwd: cwd, timeout: timeout, input: input, extraEnv: extraEnv, files: files, inputFile: inputFile, cwdFD: cwdFD)
    }

    private static func invoke(_ args: [String], cwd: String?, timeout: TimeInterval, input: Data?,
                               extraEnv: [String: String], files: [Int32], inputFile: String? = nil,
                               environment: [String: String]? = nil, readOnly: Bool = false, cwdFD: Int32? = nil,
                               consume: ((ArraySlice<UInt8>) -> Bool)? = nil)
        -> (status: Int32, out: Data, err: String) {
        guard let executable else { return (-1, Data(), "git not available") }
        let command = subcommand(args)
        // Commands that compare working files start the programs a repository configures. They only run on a private
        // copy of its configuration (`WorktreeConfigView`), so one added later without it fails instead of running them.
        guard !readOnly || plainReads.contains(command) || extraEnv["GIT_COMMON_DIR"] != nil else {
            return (-1, Data(), "configuration not isolated")
        }
        // Before taking a slot: this read needs one too.
        var hooks: [String] = []
        if !readOnly, !hookFree.contains(command) {
            guard let names = configuredHooks(cwd) else { return (-1, Data(), "could not rule out configured hooks") }
            hooks = names
        }
        let cancelled = readOnly ? cancellation : { false }
        let waitUntil = ProcessInfo.processInfo.systemUptime + timeout
        while slots.wait(timeout: .now() + .milliseconds(25)) != .success {
            if cancelled() { return (-1, Data(), "cancelled") }
            if ProcessInfo.processInfo.systemUptime >= waitUntil { return (-1, Data(), "timed out") }
        }
        defer { slots.signal() }
        guard !cancelled() else { return (-1, Data(), "cancelled") }
        var env = environment ?? ProcessInfo.processInfo.environment
        for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY",
                    "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_NAMESPACE", "GIT_PREFIX"] { env[key] = nil }
        for (key, value) in extraEnv { env[key] = value }
        env["GIT_NO_LAZY_FETCH"] = "1"
        env["GIT_NO_REPLACE_OBJECTS"] = "1"
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_OPTIONAL_LOCKS"] = "0"
        // Overrides any protocol.<name>.allow, which would win over protocol.allow=never.
        env["GIT_ALLOW_PROTOCOL"] = ""
        if !hooks.isEmpty {
            // The environment form accepts any name. "-c" splits at the first "=".
            let first = Int(env["GIT_CONFIG_COUNT"] ?? "") ?? 0
            for (i, name) in hooks.enumerated() {
                env["GIT_CONFIG_KEY_\(first + i)"] = "hook." + name + ".enabled"
                env["GIT_CONFIG_VALUE_\(first + i)"] = "false"
            }
            env["GIT_CONFIG_COUNT"] = String(first + hooks.count)
        }
        env["LC_ALL"] = "C"
        env["PATH"] = searchPath(env["PATH"])
        var options = readOnly ? ["-c", "core.untrackedCache=false"] : []
        options += ["-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "-c", "core.alternateRefsCommand=:",
                    "-c", "log.showSignature=false", "-c", "gpg.program=false", "-c", "gpg.ssh.program=false",
                    "-c", "gpg.x509.program=false", "-c", "core.pager=cat", "-c", "diff.external=",
                    "-c", "core.sshCommand=false", "-c", "protocol.allow=never"]
        // Another account's repository. `plainReads` start nothing, whatever its configuration says or changes to.
        if readOnly, plainReads.contains(command), let cwd, let root = trustedReadPath(cwd) {
            options += ["-c", "safe.directory=" + root]
        }
        return CleanupTiming.measure("git " + (command.isEmpty ? "read" : command)) {
            runProcess(executable, options + args, cwd: cwd, env: env, timeout: timeout, input: input,
                       files: files, inputFile: inputFile, cwdFD: cwdFD, consume: consume, isCancelled: cancelled)
        }
    }

    static let snapshotFDBase: Int32 = 3

    static func runProcess(_ exe: String, _ args: [String], cwd: String?, env: [String: String]?,
                           timeout: TimeInterval, input: Data? = nil, files: [Int32] = [], inputFile: String? = nil, cwdFD: Int32? = nil, onSpawn: ((pid_t) -> Void)? = nil,
                           consume: ((ArraySlice<UInt8>) -> Bool)? = nil,
                           isCancelled: () -> Bool = { false }) -> (status: Int32, out: Data, err: String) {
        func failure(_ message: String) -> (Int32, Data, String) { (-1, Data(), message) }
        let arguments = [exe] + args
        let environment = (env ?? ProcessInfo.processInfo.environment).map { "\($0.key)=\($0.value)" }
        guard timeout.isFinite, timeout >= 0, !(arguments + environment + [cwd ?? ""]).contains(where: { $0.utf8.contains(0) })
        else { return failure("invalid process arguments") }
        let output = Pipe(), errors = Pipe()
        let streams = [output, errors]
        let reads = streams.map { $0.fileHandleForReading.fileDescriptor }
        for fd in reads where fcntl(fd, F_SETFL, O_NONBLOCK) == -1 { return failure(String(cString: strerror(errno))) }

        var actions: posix_spawn_file_actions_t?, attr: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return failure("spawn actions failed") }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attr) == 0 else { return failure("spawn attributes failed") }
        defer { posix_spawnattr_destroy(&attr) }
        // An anonymous file cannot block the caller if Git stops consuming stdin.
        let source = input == nil ? nil : tmpfile()
        defer { if let source { fclose(source) } }
        if let input {
            guard let source, input.withUnsafeBytes({ fwrite($0.baseAddress, 1, $0.count, source) }) == input.count,
                  fflush(source) == 0, fseek(source, 0, SEEK_SET) == 0,
                  posix_spawn_file_actions_adddup2(&actions, fileno(source), STDIN_FILENO) == 0 else { return failure("could not prepare stdin") }
        } else if posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, inputFile ?? "/dev/null", O_RDONLY | O_NOFOLLOW, 0) != 0 {
            return failure("could not prepare stdin")
        }
        if let cwdFD {
            let code: Int32
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) { code = posix_spawn_file_actions_addfchdir(&actions, cwdFD) }
            else { code = posix_spawn_file_actions_addfchdir_np(&actions, cwdFD) }
            #else
            code = posix_spawn_file_actions_addfchdir_np(&actions, cwdFD)
            #endif
            guard code == 0 else { return failure(String(cString: strerror(code))) }
        } else if let cwd {
            let code: Int32
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) { code = posix_spawn_file_actions_addchdir(&actions, cwd) }
            else { code = posix_spawn_file_actions_addchdir_np(&actions, cwd) }
            #else
            code = posix_spawn_file_actions_addchdir_np(&actions, cwd)
            #endif
            guard code == 0 else { return failure(String(cString: strerror(code))) }
        }
        guard posix_spawn_file_actions_adddup2(&actions, output.fileHandleForWriting.fileDescriptor, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, errors.fileHandleForWriting.fileDescriptor, STDERR_FILENO) == 0,
              posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
              posix_spawnattr_setpgroup(&attr, 0) == 0 else { return failure("could not configure process group") }
        // Snapshot input files live above the range reserved for the child's /dev/fd arguments.
        // dup2 grants the child access only to the exact open inodes inspected by the caller.
        for (i, fd) in files.enumerated() {
            guard fd >= snapshotFDBase + Int32(files.count),
                  posix_spawn_file_actions_adddup2(&actions, fd, snapshotFDBase + Int32(i)) == 0 else {
                return failure("could not pass snapshot file")
            }
        }
        var argv = arguments.map { strdup($0) } + [nil], envp = environment.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        guard !argv.dropLast().contains(nil), !envp.dropLast().contains(nil) else { return failure("out of memory") }
        let clock = ProcessInfo.processInfo
        let deadline = clock.systemUptime + timeout
        let (pid, code) = WorktreeProcessUsage.spawn(exe) {
            posix_spawn(&$0, exe, &actions, &attr, &argv, &envp)
        }
        guard code == 0 else { return failure(String(cString: strerror(code))) }
        onSpawn?(pid)
        for stream in streams { stream.fileHandleForWriting.closeFile() }
        var fds = reads.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
        var data = [Data(), Data()], buffer = [UInt8](repeating: 0, count: 65536)
        var problem = "timed out"
        while clock.systemUptime < deadline {
            if isCancelled() { problem = "cancelled"; break }
            var failed = false
            for i in fds.indices where fds[i].fd >= 0 {
                // Bound each pass even if one pipe is continuously writable.
                let n = read(fds[i].fd, &buffer, buffer.count)
                if n > 0 {
                    if i == 0, let consume {
                        guard consume(buffer[..<n]) else { failed = true; problem = "invalid Git object"; break }
                        continue
                    }
                    guard data[i].count + n <= 64 * 1024 * 1024 else { failed = true; problem = "excessive Git output"; break }
                    data[i].append(contentsOf: buffer[..<n])
                } else if n == 0 { fds[i].fd = -1 }
                else if errno != EAGAIN && errno != EINTR { failed = true; problem = "failed to read Git output"; break }
            }
            if failed { break }
            if fds.allSatisfy({ $0.fd < 0 }) {
                var status: Int32 = 0
                let child = waitpid(pid, &status, WNOHANG)
                if child == pid {
                    let signal = status & 0x7f
                    return (signal == 0 ? (status >> 8) & 0xff : 128 + signal, data[0], String(decoding: data[1], as: UTF8.self))
                }
                if child < 0 && errno != EINTR { return failure("could not wait for process") }
                usleep(1000)
            } else { _ = poll(&fds, nfds_t(fds.count), 10) }
        }
        // Keep the leader unreaped until the group has been signalled, even if a descendant owns the last pipe.
        kill(-pid, SIGTERM)
        usleep(50_000)
        kill(-pid, SIGKILL)
        let leader = pid
        DispatchQueue.global(qos: .utility).async {
            var status: Int32 = 0
            while waitpid(leader, &status, 0) < 0 && errno == EINTR {}
        }
        return failure(problem)
    }
}

/// `git status` and `git diff` start whatever a repository's configuration names: filters, submodule checks. Here they
/// never read that configuration. Cala lists it once (listing starts nothing), keeps the settings below in a private
/// folder and gives Git that folder instead, with links to the real objects and refs. A setting that changes meanwhile
/// has no effect, and Git needs no exception to read another account's repository.
final class WorktreeConfigView {
    /// A clean or process filter is configured in any scope: Git's comparison without it may not match the raw bytes.
    let hasFilters: Bool
    private let wt: String, directory: String
    private let environment: [String: String]

    /// Settings that change how files are compared or refs are read, and only hold data. Do not add one that names a
    /// program or another configuration file. `extensions.*` is kept whole so that Git refuses one it does not know.
    private static let settings: Set<String> = [
        "core.repositoryformatversion", "core.filemode", "core.symlinks", "core.ignorecase", "core.precomposeunicode",
        "core.protecthfs", "core.protectntfs", "core.trustctime", "core.checkstat", "core.ignorestat", "core.autocrlf",
        "core.eol", "core.safecrlf", "core.checkroundtripencoding", "core.excludesfile", "core.attributesfile",
        "core.sparsecheckout", "core.sparsecheckoutcone", "core.bigfilethreshold", "core.preloadindex", "index.sparse",
        "index.threads", "status.renames", "status.renamelimit", "diff.renames", "diff.renamelimit", "diff.algorithm",
        "diff.indentheuristic"]
    private static let shared = ["objects", "refs", "packed-refs", "reftable", "info", "logs", "shallow", "modules", "worktrees"]

    /// `gitDir` and `commonDir` when the caller already knows them. nil, with Git's message, when anything is unclear.
    static func open(_ wt: String, gitDir: String? = nil, commonDir: String? = nil, error: inout String) -> WorktreeConfigView? {
        var gitDir = gitDir, commonDir = commonDir
        if gitDir == nil || commonDir == nil {
            let r = WorktreeGit.readData(["rev-parse", "--path-format=absolute", "--show-toplevel", "--git-dir", "--git-common-dir"], cwd: wt)
            let lines = String(data: r.out, encoding: .utf8)?.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) ?? []
            guard r.status == 0, lines.count == 4, let id = WorktreeDirectoryID.read(wt), WorktreeDirectoryID.read(lines[0]) == id else {
                error = r.err
                return nil
            }
            (gitDir, commonDir) = (lines[1], lines[2])
        }
        guard let gitDir, let commonDir else { return nil }
        let list = WorktreeGit.readData(["config", "--list", "-z"], cwd: wt)
        guard list.status == 0, list.err.isEmpty else { error = list.err; return nil }
        var hasFilters = false
        var text = Data()
        for record in list.out.split(separator: 0) {
            let end = record.firstIndex(of: 10) ?? record.endIndex
            // Names that are not UTF-8 only occur in subsections: judged as filters here, never copied.
            let key = String(decoding: record[..<end], as: UTF8.self)
            if key.hasPrefix("filter."), key.hasSuffix(".clean") || key.hasSuffix(".process") { hasFilters = true }
            let parts = key.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 2, settings.contains(key) || (parts[0] == "extensions" && parts[1] != "worktreeconfig") else { continue }
            text.append(contentsOf: "[\(parts[0])]\n\t\(parts[1])".utf8)
            if end < record.endIndex {
                text.append(contentsOf: " = \"".utf8)
                for byte in record[(end + 1)...] {
                    switch byte {
                    case 10: text.append(contentsOf: "\\n".utf8)
                    case UInt8(ascii: "\""), UInt8(ascii: "\\"): text.append(contentsOf: [UInt8(ascii: "\\"), byte])
                    default: text.append(byte)
                    }
                }
                text.append(UInt8(ascii: "\""))
            }
            text.append(10)
        }
        var template = (WorktreeCleanupCore.realPath(NSTemporaryDirectory()) + "/cala-config-XXXXXX").utf8CString
        guard let directory = template.withUnsafeMutableBufferPointer({ mkdtemp($0.baseAddress!).map { String(cString: $0) } }) else { return nil }
        let view = WorktreeConfigView(wt: wt, directory: directory, gitDir: gitDir, hasFilters: hasFilters)
        guard FileManager.default.createFile(atPath: directory + "/config", contents: text),
              shared.allSatisfy({ symlink(commonDir + "/" + $0, directory + "/" + $0) == 0 }) else { return nil }
        return view
    }

    private init(wt: String, directory: String, gitDir: String, hasFilters: Bool) {
        self.wt = wt
        self.directory = directory
        self.hasFilters = hasFilters
        environment = ["GIT_DIR": gitDir, "GIT_COMMON_DIR": directory, "GIT_WORK_TREE": wt, "GIT_CONFIG_GLOBAL": "/dev/null",
                       "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_COUNT": "0", "GIT_CONFIG_PARAMETERS": ""]
    }

    deinit {
        for name in Self.shared + ["config"] { unlink(directory + "/" + name) }
        rmdir(directory)
    }

    /// Changes inside a submodule are not looked for: that starts Git there, with the submodule's own configuration.
    /// The caller judges each submodule as the separate repository it is.
    func status(_ options: [String], timeout: TimeInterval = 10) -> (status: Int32, out: String, err: String) {
        read(["status", "--ignore-submodules=dirty", "--porcelain=v1", "-z"] + options, timeout: timeout)
    }

    func lineCounts() -> (status: Int32, out: String, err: String) {
        // `git diff` otherwise rewrites the index on its way out, which would make an idle copy look recently used.
        read(["-c", "diff.autoRefreshIndex=false", "diff", "HEAD", "--ignore-submodules=dirty", "--numstat", "-z", "--no-renames", "--no-ext-diff", "--no-textconv"], timeout: 10)
    }

    private func read(_ args: [String], timeout: TimeInterval) -> (status: Int32, out: String, err: String) {
        withExtendedLifetime(self) { WorktreeGit.readText(args, cwd: wt, timeout: timeout, extraEnv: environment) }
    }
}

// MARK: - Core

enum WorktreeCleanupCore {
    /// Only lift the exact lock used by older releases when restoring a legacy checkout.
    static let trashLockReason = "Cala: en la Papelera"
    private static let moveLock = NSLock()

    /// Ignored folders that only build tools write: generated wherever they appear in the path. `.wrangler` is not
    /// one: it keeps a local database's state.
    /// Every folder "Vaciar dependencias y cachés" empties is generated here too, so both always agree. `.turbo` is
    /// not (its `config.json` links the repository to a remote cache): only its cache, logs and run state are.
    static let generatedComponents: Set<String> = [
        "node_modules", ".next", ".nuxt", ".build", "DerivedData", ".swiftpm", "__pycache__", ".pytest_cache",
        ".mypy_cache", ".ruff_cache", ".tox", ".nox", ".venv", ".gradle", ".parcel-cache", ".wxt", ".output",
        ".svelte-kit", ".angular", "playwright-report", "test-results",
    ]
    /// Names people also give their own folders: generated only when git reports that ignored folder itself. `build`
    /// and `.cache` are not: they hold signed apps, disk images and downloaded files that are not rebuilt.
    static let ambiguousGeneratedComponents: Set<String> = ["out", "dist", "target", "coverage", "venv"]
    /// Two-component generated folders: `.vercel/output` and Turborepo's cache and run state.
    static let generatedPairs: [(String, String)] = [
        (".vercel", "output"),
        (".turbo", "cache"), (".turbo", "cookies"), (".turbo", "daemon"), (".turbo", "runs"),
    ]
    /// Ignored files that are always rebuilt (plus `*.tsbuildinfo`).
    static let generatedFileNames: Set<String> = [".DS_Store", "next-env.d.ts"]
    /// Dependency caches the search for other repositories does not walk: package managers keep git checkouts there.
    /// The checkouts they keep are still inspected (`dependencyCache`).
    static let dependencyCaches: [[String]] = [
        ["node_modules"], [".pnpm-store"], [".build", "checkouts"], [".build", "repositories"],
        ["SourcePackages", "checkouts"], ["SourcePackages", "repositories"],   // Xcode (build/ or DerivedData)
        [".venv", "src"], ["venv", "src"], [".terraform", "modules"],
    ]
    private static func isArchivesDirectory(_ path: String) -> Bool {
        path.range(of: "/Library/Developer/Xcode/Archives", options: [.caseInsensitive, .anchored, .backwards]) != nil
    }

    /// Protect Archives through linked copies too, including an enclosing directory and symlink aliases.
    static func overlapsArchives(_ path: String, home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> Bool {
        let archives = realPath(home + "/Library/Developer/Xcode/Archives").lowercased()
        let candidate = realPath(path).lowercased()
        return candidate == archives || candidate.hasPrefix(archives + "/") || archives.hasPrefix(candidate + "/")
            || (candidate + "/").contains("/library/developer/xcode/archives/")
    }

    // MARK: Scan

    /// `busyDirs`: folders and files in use (working folders and open files of running processes); nil when they
    /// could not be listed. Registered staging entries are reported for inspection.
    static func scan(repoRoot: String, busyDirs: [String]?, readOnly: Bool = false,
                     pinInventory: Bool = true, listing: [WorktreeListEntry]? = nil,
                     isCancelled: @escaping () -> Bool = { false },
                     onRoot: (String, String, WorktreeNode) -> Void = { _, _, _ in }) -> WorktreeRepoScan {
        WorktreeGit.withCancellation(isCancelled) {
            scan(repoRoot: repoRoot, busyDirs: busyDirs, only: nil, readOnly: readOnly, pinInventory: pinInventory,
                 listing: listing, isCancelled: isCancelled, onRoot: onRoot)
        }
    }

    /// `only`: scan just that worktree and its inner worktrees (removal and emptying check the current state of the
    /// group they touch, not the whole repository). Prunable entries are only listed by a full scan.
    private static func scan(repoRoot: String, busyDirs: [String]?, only: String?, retiredContainers: [String: WorktreeDirectoryID] = [:], readOnly: Bool = false,
                             pinInventory: Bool = true, listing: [WorktreeListEntry]? = nil,
                             isCancelled: @escaping () -> Bool = { false },
                             onRoot: (String, String, WorktreeNode) -> Void = { _, _, _ in }) -> WorktreeRepoScan {
        var ctx: RepoContext
        switch RepoContext.load(repoRoot, listing: listing, indexAdmins: !pinInventory && only == nil) {
        case .failure(let e): return WorktreeRepoScan(repoRoot: realPath(repoRoot), mainBranch: "main", roots: [], prunable: [], error: e.message)
        case .success(let c): ctx = c
        }
        guard !overlapsArchives(ctx.mainPath), !overlapsArchives(ctx.commonDir) else {
            return WorktreeRepoScan(repoRoot: ctx.mainPath, mainBranch: ctx.mainBranch, roots: [], prunable: [], error: "Xcode Archives")
        }
        var stagingLeft: [String] = []
        if only == nil {
            stagingLeft = pendingStaging(commonDir: ctx.commonDir)
            // A copy put back from the Trash is in its place again: Cala's lock has done its job. Only that copy: a
            // folder or a symlink someone put at the same path does not count.
            let restored = ctx.entries.dropFirst().filter { $0.locked && $0.lockReason == trashLockReason && !overlapsArchives($0.path) && isRestoredCopy($0, ctx: ctx) }
            if !readOnly && !restored.isEmpty {
                for e in restored {
                    moveLock.withLock {
                        if isRestoredCopy(e, ctx: ctx) {
                            _ = WorktreeGit.run(["worktree", "unlock", e.path], cwd: ctx.mainPath, timeout: 30)
                        }
                    }
                }
                if case .success(let again) = RepoContext.load(repoRoot) { ctx = again }
            }
        }
        let busy = busyDirs.map { $0.map { realPath($0) } }
        let linked = ctx.entries.dropFirst().filter { !$0.bare }
        let live = linked.filter { $0.prunable == nil && !isTrashLocked($0, ctx: ctx) }
        let prunable: [WorktreePrunable] = only != nil ? [] : linked.compactMap { e in
            let trashLocked = isTrashLocked(e, ctx: ctx)
            guard let reason = trashLocked ? "in the Trash" : e.prunable else { return nil }
            let admin = ctx.adminDir(for: e.path) ?? ""
            var p = WorktreePrunable(path: e.path, reason: reason, adminDir: admin,
                                     onUnmountedVolume: trashLocked ? volumeMissing(e.path) : onUnmountedVolume(e.path))
            p.trashLocked = trashLocked
            p.head = e.head
            if !admin.isEmpty, let log = ctx.reflog(gitDir: admin),
               let o = ctx.orphans(head: e.head, detached: e.branch == nil, reflog: log) { p.orphanCommits = o.count }
            return p
        }
        let entriesByPath = Dictionary(live.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        var parents: [String: String] = [:], childrenByPath: [String: [WorktreeListEntry]] = [:]
        for entry in live {
            var ancestor = (entry.path as NSString).deletingLastPathComponent
            while !ancestor.isEmpty, ancestor != "/" {
                if entriesByPath[ancestor] != nil {
                    parents[entry.path] = ancestor
                    childrenByPath[ancestor, default: []].append(entry)
                    break
                }
                ancestor = (ancestor as NSString).deletingLastPathComponent
            }
        }
        // One answer for the whole repository. Every copy shares its storage.
        let storage = live.isEmpty ? nil : storageObstacle(ctx)
        func build(_ e: WorktreeListEntry, parentBranch: String?) -> WorktreeNode {
            let kids = (childrenByPath[e.path] ?? []).sorted { $0.path < $1.path }
                .map { build($0, parentBranch: e.branch) }
            return evaluate(e, children: kids, parentBranch: parentBranch, ctx: ctx, storage: storage, busyDirs: busy,
                            retiredContainers: retiredContainers, pinInventory: pinInventory)
        }
        let tops: [WorktreeListEntry]
        if let only {
            let target = realPath(only)
            tops = live.filter { $0.path == target }
        } else {
            tops = live.filter { parents[$0.path] == nil }
        }
        let ordered = tops.sorted { $0.path < $1.path }
        func evaluateRoot(_ entry: WorktreeListEntry) -> WorktreeNode {
            let node = WorktreeGit.withCancellation(isCancelled) {
                CleanupTiming.measure("worktree classification") {
                    build(entry, parentBranch: parents[entry.path].flatMap { entriesByPath[$0]?.branch })
                }
            }
            if !isCancelled() { onRoot(ctx.mainPath, ctx.mainBranch, node) }
            return node
        }
        let roots: [WorktreeNode]
        if !pinInventory, only == nil, ordered.count > 1 {
            // Each independent top-level checkout has its own Git index. Keep nested
            // copies together, and keep all action-time scans synchronous.
            let lock = NSLock()
            var results = [Int: WorktreeNode]()
            let workers = min(4, ordered.count)
            DispatchQueue.concurrentPerform(iterations: workers) { worker in
                for index in stride(from: worker, to: ordered.count, by: workers) {
                    guard !isCancelled() else { return }
                    let node = evaluateRoot(ordered[index])
                    lock.withLock { results[index] = node }
                }
            }
            roots = ordered.indices.compactMap { results[$0] }
        } else {
            roots = ordered.map(evaluateRoot)
        }
        var result = WorktreeRepoScan(repoRoot: ctx.mainPath, mainBranch: ctx.mainBranch, roots: roots, prunable: prunable)
        result.stagingLeft = stagingLeft
        return result
    }

    /// An entry Cala locked when it moved the folder to the Trash, and whose copy is still not back in its place.
    private static func isTrashLocked(_ e: WorktreeListEntry, ctx: RepoContext) -> Bool {
        e.locked && e.lockReason == trashLockReason && !isRestoredCopy(e, ctx: ctx)
    }

    /// The entry's own copy is at its path: a real folder (not a symlink) whose `.git` is a regular file pointing at
    /// this entry's admin folder in the repository. Checked at the path git lists, before any symlink is followed.
    private static func isRestoredCopy(_ e: WorktreeListEntry, ctx: RepoContext) -> Bool {
        let path = e.gitPath.isEmpty ? e.path : e.gitPath
        guard isRealDirectory(path), isRegularFile(path + "/.git"), fileSize(path + "/.git") < 65_536,
              let admin = ctx.adminDir(for: path),
              let text = regularText(path + "/.git", limit: 65_536) else { return false }
        let line = text.split(separator: "\n").first.map(String.init) ?? ""
        guard line.hasPrefix("gitdir:") else { return false }
        var dir = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        if !dir.hasPrefix("/") { dir = path + "/" + dir }
        return realPath(dir) == realPath(admin)
    }

    static func permittedCopy(_ path: String, home: String) -> Bool {
        guard let resolved = CleanupDiscoveryPaths(home: home).permittedPath(path) else { return false }
        return CleanupFS.sameVolumeAsHome(resolved, home: home)
    }

    private static func evaluate(_ e: WorktreeListEntry, children: [WorktreeNode], parentBranch: String?,
                                 ctx: RepoContext, storage: WorktreeDeletionObstacle?, busyDirs: [String]?, retiredContainers: [String: WorktreeDirectoryID],
                                 pinInventory: Bool) -> WorktreeNode {
        var node = WorktreeNode(path: e.path, branch: e.branch, head: e.head, locked: e.locked, detached: e.detached,
                                children: children)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        node.cleanupClassification = !pinInventory
        node.lockReason = e.lockReason
        node.otherOwner = WorktreeGit.ownerOtherThanCurrent(e.path) ?? WorktreeGit.ownerOtherThanCurrent(e.path + "/.git")
            ?? WorktreeGit.ownerOtherThanCurrent(ctx.commonDir)
        guard e.path != ctx.mainPath, permittedCopy(e.gitPath.isEmpty ? e.path : e.gitPath, home: home),
              isRestoredCopy(e, ctx: ctx) else {
            node.verificationIssue = .init(.storage, .unavailable)
            node.verdict = .error(tx("Copy outside permitted local storage.", "Copia fuera del almacenamiento local permitido."))
            node.groupVerdict = node.verdict
            return node
        }
        if overlapsArchives(e.path) {
            node.verificationIssue = .init(.storage, .unavailable)
            node.verdict = .error("Xcode Archives")
            node.groupVerdict = node.verdict
            return node
        }
        node.identity = WorktreeDirectoryID.read(e.path)
        for child in children {
            var parent = (child.path as NSString).deletingLastPathComponent
            while parent.hasPrefix(e.path + "/") {
                node.childContainers[parent] = WorktreeDirectoryID.read(parent)
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
        var problem: String?
        var foreign: String?
        let present = isDirectory(e.path)
        if !present {
            node.verificationIssue = .init(.storage, .unavailable)
            problem = node.verificationIssue?.text
        } else {
            var ignoredActivity: Date?
            var status = ClassificationStatus()
            switch changes(in: e.path, head: e.head, childPaths: children.map(\.path), parentBranch: parentBranch,
                           ctx: ctx, retiredContainers: retiredContainers, classificationOnly: !pinInventory, status: &status) {
            case .success(let c):
                node.changes = c.changes
                node.regenerable = c.regenerable
                ignoredActivity = c.ignoredActivity
                node.ignoredActivityIncomplete = c.ignoredActivityIncomplete
            case .failure(let err): problem = err.message
            }
            node.verificationIssue = status.issue
            problem = problem ?? status.issue?.text
            node.filterReview = status.filterReview
            node.scanFiles = status.files
            let admin = ctx.adminDir(for: e.path)
            node.deletionObstacle = deletionObstacle(path: e.path, admin: admin, index: status.index, ctx: ctx, storage: storage)
            node.adminPath = admin
            let roots = [ctx.mainPath, ctx.mainPath + "/.git", ctx.commonDir, ctx.commonDir + "/objects", e.path] + [admin].compactMap { $0 }
            node.otherOwner = node.otherOwner ?? roots.lazy.compactMap(WorktreeGit.ownerOtherThanCurrent).first
            node.ownershipVerified = admin != nil && roots.allSatisfy { owned($0) } && owned(e.path + "/.git", directory: false)
            if let admin, e.locked { node.lockIdentity = CleanupFS.Identity.read(admin + "/locked") }
            let activity = ctx.indexedAdmins == nil
                ? recentActivity(wt: e.path, admin: admin)
                : activityTimes(admin: admin, commit: ctx.commitTime(e.head))
            node.lastCommit = activity.commit
            // Editing a file moves none of git's files: the newest changed or new file counts too.
            let edited = node.changes.filter { $0.status != "!!" && $0.kind != .generated && !$0.path.hasSuffix("/") && $0.status != "D" }
                .compactMap { modificationTime(e.path + "/" + $0.path) }.max().map { Date(timeIntervalSince1970: $0) }
            node.lastActivity = [activity.newest, edited, ignoredActivity].compactMap { $0 }.max()
            if pinInventory { switch foreignNested(in: e.path, childPaths: children.map(\.path)) {
            case .none: break
            case .archives: problem = "Xcode Archives"
            case .foreign(let p): foreign = p
            case .unreadable(let p):
                if problem == nil { problem = "could not read a folder (\(relative(p, to: e.path) ?? p))" }
            case .tooDeep(let p):
                if problem == nil { problem = "folder tree too deep to check (\(relative(p, to: e.path) ?? p))" }
            } }
        }
        if !isUnborn(e.head) {
            switch ctx.integration(e.head) {
            case .success(let merged):
                node.inMain = merged
                node.outsideBase = !merged
            case .failure(let issue):
                if problem == nil {
                    node.verificationIssue = issue
                    problem = issue.text
                }
            }
            if pinInventory { node.onRemote = ctx.onRemote(e.head) }
            // Commits only this worktree keeps: its detached HEAD and what only its HEAD reflog remembers.
            if present, let log = ctx.reflog(worktree: e.path, readRegistration: true),
               let o = ctx.orphans(head: e.head, detached: e.branch == nil,
                                   reflog: log, reduceTips: pinInventory) {
                node.orphanCommits = o.count
                node.orphanTips = o.tips
            } else if present, problem == nil {
                node.verificationIssue = .init(.commits, .unavailable)
                problem = node.verificationIssue?.text
            }
        } else if e.branch == nil, problem == nil {
            node.verificationIssue = .init(.commits, .unavailable)
            problem = node.verificationIssue?.text
        }
        // A process inside an inner worktree makes that child busy (and so the group), not this node itself.
        let kidPaths = children.map(\.path)
        let busy = busyDirs.map { dirs in dirs.contains { d in
            (d == e.path || d.hasPrefix(e.path + "/")) && !kidPaths.contains { d == $0 || d.hasPrefix($0 + "/") }
        } } ?? false
        node.verificationProblem = problem
        if e.locked { node.verdict = .locked }
        else if let foreign { node.verdict = .foreignNested(foreign) }
        else if !pinInventory, busy { node.verdict = .busy }
        else if pinInventory, let problem { node.verdict = .error(problem) }
        else if busy { node.verdict = .busy }
        else if isUnborn(e.head) || node.orphanCommits > 0 || node.changes.contains(where: { $0.kind != .generated || $0.status != "!!" }) { node.verdict = .unique }
        else if !pinInventory, node.outsideBase { node.verdict = .clean }
        else if let problem { node.verdict = .error(problem) }
        else if !node.changes.isEmpty { node.verdict = .disposable }
        else { node.verdict = node.inMain ? .cleanMerged : .clean }
        node.groupVerdict = children.reduce(node.verdict) { WorktreeVerdict.worst($0, $1.groupVerdict) }
        if pinInventory, children.isEmpty {
            pinForDeletion(&node)
        }
        return node
    }

    // MARK: Changes

    private struct RawEntry {
        var path: String
        var status: String
        var isDir: Bool
        /// Reported by git itself. Entries Cala found inside an ignored folder are not: for them an ambiguous name
        /// ("build", "out"...) never makes them generated.
        var fromGit = true
        /// git's two status columns as reported (" M": changed in the worktree only). Empty when Cala found it.
        var xy = ""
    }

    /// Status code of tracked files git hides with skip-worktree or assume-unchanged.
    static let hiddenStatus = "S"

    struct ScanFiles: Equatable {
        var listed = Set<Data>()
        var untracked = Set<Data>()
        var ignored = Set<Data>()
        var directories = Set<Data>()
    }

    private struct ClassificationStatus {
        var files: ScanFiles?
        /// `ls-files -v --stage -z`, nil when Git could not read it.
        var index: String?
        var issue: WorktreeVerificationIssue?
        var filterReview: WorktreeFilterReview?
    }

    /// The files whose attributes name a filter. Status runs without filters (`WorktreeConfigView`), so it cannot
    /// compare these.
    private static func filteredPaths(wt: String, paths: [String], status: inout ClassificationStatus) -> Set<String> {
        guard !paths.isEmpty else { return [] }
        let attrs = WorktreeGit.readText(["check-attr", "-z", "--stdin", "filter"], cwd: wt,
                                     input: Data(paths.map { $0 + "\0" }.joined().utf8))
        let fields = attrs.out.split(separator: "\0", omittingEmptySubsequences: false)
        guard attrs.status == 0, fields.count == paths.count * 3 + 1, readWarning(attrs.err) == nil else {
            status.issue = .init(git: .attributes, stderr: attrs.err)
            return Set(paths)
        }
        var filtered = Set<String>(), used: [String: Int] = [:]
        for i in stride(from: 0, to: fields.count - 1, by: 3) {
            let driver = String(fields[i + 2])
            guard !["unspecified", "unset"].contains(driver) else { continue }
            if filtered.insert(String(fields[i])).inserted { used[driver, default: 0] += 1 }
        }
        if !used.isEmpty {
            let lfs = used["lfs"] != nil
            let path = WorktreeGit.searchPath(ProcessInfo.processInfo.environment["PATH"])
            let missingLFS = lfs && !path.split(separator: ":").contains {
                access(String($0) + "/git-lfs", X_OK) == 0
            }
            status.filterReview = .init(driver: used.keys.sorted().joined(separator: ", "),
                                        count: filtered.count, missingLFS: missingLFS)
        }
        return filtered
    }

    private static func changes(in wt: String, head: String, childPaths: [String], parentBranch: String?,
                                ctx: RepoContext, retiredContainers: [String: WorktreeDirectoryID],
                                classificationOnly: Bool, status: inout ClassificationStatus)
        -> Result<(changes: [WorktreeFileChange], regenerable: [WorktreeRegenerableDir],
                   ignoredActivity: Date?, ignoredActivityIncomplete: Bool), WorktreeCleanupError> {
        var filtered = Set<String>(), configError = ""
        let ls: (status: Int32, out: String, err: String)
        guard let view = WorktreeConfigView.open(wt, gitDir: ctx.adminDir(for: wt), commonDir: ctx.commonDir, error: &configError) else {
            status.issue = .init(git: .attributes, stderr: configError)
            return .failure(.init(message: status.issue?.text ?? "git config failed"))
        }
        if classificationOnly {
            ls = WorktreeGit.readText(indexListing, cwd: wt)
            if ls.status != 0 { status.issue = .init(git: .index, stderr: ls.err) }
        } else {
            guard !view.hasFilters else {
                return .failure(.init(message: tx("Could not rule out external Git filters.", "No se pudieron descartar filtros externos de Git.")))
            }
            ls = WorktreeGit.readText(indexListing, cwd: wt, timeout: 300)
        }
        if ls.status == 0 { status.index = ls.out }
        /// The tag and path of "H 100644 <id> 0\tpath". A path may hold a tab itself.
        let indexed = ls.status != 0 ? [] : ls.out.split(separator: "\0").compactMap { record in
            record.firstIndex(of: "\t").map { (tag: record[record.startIndex], path: String(record[record.index(after: $0)...])) }
        }
        if classificationOnly { filtered = filteredPaths(wt: wt, paths: Array(Set(indexed.map(\.path))), status: &status) }
        // A submodule's own changes are not listed. A copy holding one is refused whole by `foreignNested`.
        let st = view.status(["--untracked-files=all", "--ignored=matching"])
        if st.status != 0 || readWarning(st.err) != nil {
            status.issue = .init(git: .status, stderr: st.err)
            if st.status != 0 || !classificationOnly {
                return .failure(.init(message: status.issue?.text ?? "git status failed"))
            }
        }
        let childRels = childPaths.compactMap { relative($0, to: wt) }
        func insideChild(_ rel: String) -> Bool {
            let r = rel.hasSuffix("/") ? String(rel.dropLast()) : rel
            return childRels.contains { r == $0 || r.hasPrefix($0 + "/") }
        }
        var raw: [RawEntry] = []
        /// Folders git reports as ignored themselves ("!! dir/"), without the trailing "/": where emptying may look.
        var ignoredDirs: [String] = []
        var ignoredActivity: Date?
        var activityEntriesLeft = 4096
        var activityDeadline: TimeInterval?
        var activityBudgetExhausted = false
        func withinActivityBudget() -> Bool {
            guard !activityBudgetExhausted else { return false }
            let now = ProcessInfo.processInfo.systemUptime
            let deadline = activityDeadline ?? now + 0.05
            activityDeadline = deadline
            activityBudgetExhausted = activityEntriesLeft == 0 || now >= deadline
            return !activityBudgetExhausted
        }
        func recordActivity(_ st: stat) {
            let m = st.st_mtimespec
            let date = Date(timeIntervalSince1970: Double(m.tv_sec) + Double(m.tv_nsec) / 1e9)
            if date > (ignoredActivity ?? .distantPast) { ignoredActivity = date }
        }
        func holdsChild(_ dir: String) -> Bool {
            let d = dir.hasSuffix("/") ? dir : dir + "/"
            return childRels.contains { $0.hasPrefix(d) }
        }
        func sampleIgnoredActivity(_ path: String, isDir: Bool) {
            guard !activityBudgetExhausted else { return }
            let rel = isDir ? String(path.dropLast()) : path
            // An ignored build/ is skipped for activity only. Its contents still receive the usual removal checks.
            guard !isGenerated(path, status: "!!", isDir: isDir),
                  !(isDir && (rel as NSString).lastPathComponent == "build"),
                  withinActivityBudget() else { return }
            let full = wt + "/" + rel
            if isDir {
                // Git collapses ignored directories, whose mtimes don't change when an existing file is edited.
                walk(full, shouldContinue: withinActivityBudget) { entry, info, st in
                    activityEntriesLeft -= 1
                    guard let relativePath = relative(entry, to: wt),
                          !isGenerated(relativePath, status: "!!", isDir: info == FTS_D, gitEntry: false) else { return false }
                    if info == FTS_D { return !childPaths.contains(entry) }
                    if let st, info == FTS_F || info == FTS_SL || info == FTS_SLNONE { recordActivity(st) }
                    return false
                }
            } else {
                activityEntriesLeft -= 1
                var st = stat()
                if lstat(full, &st) == 0 { recordActivity(st) }
            }
        }
        if classificationOnly && ls.status == 0 && st.status == 0 && readWarning(st.err) == nil {
            status.files = ScanFiles(listed: Set(indexed.map { Data($0.path.utf8) }))
        }
        for (code, path) in parseStatusXY(st.out) {
            if code == "!!" {
                if path.hasSuffix("/") { status.files?.directories.insert(Data(path.dropLast().utf8)) }
                else { status.files?.ignored.insert(Data(path.utf8)) }
            } else if code == "??" {
                status.files?.listed.insert(Data(path.utf8))
                status.files?.untracked.insert(Data(path.utf8))
            }
            let xy = code
            let status = xy.trimmingCharacters(in: .whitespaces)
            if status.isEmpty { continue }
            if insideChild(path) || isEmptyContainer(path, status: status, root: wt, approved: retiredContainers) { continue }
            let isDir = path.hasSuffix("/")
            if status == "!!" {
                sampleIgnoredActivity(path, isDir: isDir)
                if classificationOnly { continue }
            }
            if status == "!!" && isDir && !holdsChild(path) { ignoredDirs.append(String(path.dropLast())) }
            if status == "!!" && isDir && (holdsChild(path) || !isGenerated(path, status: status, isDir: true)) {
                raw += expandIgnoredDir(wt: wt, rel: String(path.dropLast()), childRels: childRels)
            } else {
                raw.append(RawEntry(path: path, status: status, isDir: isDir, xy: xy))
            }
        }

        // A partial sample's latest timestamp may vary between scans of the same checkout.
        let sampledActivity = activityBudgetExhausted ? nil : ignoredActivity

        // Every tracked path (for the markers emptying needs), and the tracked files hidden from git status by
        // skip-worktree or assume-unchanged: unique when they differ from HEAD.
        if ls.status != 0, !classificationOnly {
            return .failure(.init(message: gitMessage(ls.err, or: "git ls-files failed")))
        }
        var tracked = Set<String>(), hiddenCandidates: [String] = []
        let known = Set(raw.map(\.path))
        for (tag, path) in indexed {
            tracked.insert(path)
            guard tag == "S" || tag.isLowercase else { continue }
            guard !known.contains(path), !insideChild(path), pathExists(wt + "/" + path) else { continue }
            hiddenCandidates.append(path)
        }
        // A clean filter can hide local edits entirely from status (for example notebook outputs).
        if !classificationOnly, !tracked.isEmpty {
            let attrs = WorktreeGit.readText(["check-attr", "-z", "--stdin", "filter"], cwd: wt,
                                        input: Data(tracked.map { $0 + "\0" }.joined().utf8))
            let fields = attrs.out.split(separator: "\0", omittingEmptySubsequences: false)
            guard attrs.status == 0, fields.count == tracked.count * 3 + 1 else {
                return .failure(.init(message: tx("Could not check Git filters.", "No se pudieron revisar los filtros de Git.")))
            }
            for i in stride(from: 0, to: fields.count - 1, by: 3) where fields[i + 2] != "unspecified" && fields[i + 2] != "unset" {
                let path = String(fields[i])
                if !known.contains(path) && !insideChild(path) && pathExists(wt + "/" + path) { hiddenCandidates.append(path) }
            }
        }
        // Status can also report a stat-clean filtered file. Compare the raw
        // bytes of such candidates without loading the configured driver.
        hiddenCandidates += filtered.filter { !known.contains($0) && !insideChild($0) && pathExists(wt + "/" + $0) }
        hiddenCandidates = Array(Set(hiddenCandidates))
        raw += hiddenChanges(wt: wt, head: head, candidates: hiddenCandidates).map { RawEntry(path: $0, status: hiddenStatus, isDir: false) }

        if classificationOnly {
            let rows = raw.map { entry in
                let path = wt + "/" + entry.path
                return WorktreeFileChange(path: entry.path, status: entry.status, kind: .unique, matchedRef: nil,
                                          added: 0, removed: 0, bytes: entry.isDir ? 0 : fileSize(path),
                                          fingerprint: fingerprint(path, hash: nil))
            }
            return .success((rows, [], sampledActivity, activityBudgetExhausted))
        }
        let regenerable = regenerableDirs(wt: wt, ignored: ignoredDirs, tracked: tracked, childRels: childRels)
        if raw.isEmpty { return .success(([], regenerable, sampledActivity, activityBudgetExhausted)) }

        // Line counts of tracked changes ("-" for binaries).
        var numstat: [String: (Int, Int, Bool)] = [:]
        if raw.contains(where: { isTrackedStatus($0.status) && $0.status != hiddenStatus }) {
            let ns = view.lineCounts()
            if ns.status == 0 {
                for rec in ns.out.split(separator: "\0") {
                    let parts = rec.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
                    guard parts.count == 3 else { continue }
                    numstat[String(parts[2])] = (Int(parts[0]) ?? 0, Int(parts[1]) ?? 0, parts[0] == "-")
                }
            }
        }

        var kinds: [Int: (WorktreeChangeKind, String?)] = [:]
        for (i, r) in raw.enumerated() {
            if r.status == "!!" {
                let path = wt + "/" + (r.isDir ? String(r.path.dropLast()) : r.path)
                kinds[i] = (regenerable.contains { path == $0.path || path.hasPrefix($0.path + "/") } ? .generated : .unique, nil)
            } else if r.status == hiddenStatus || r.status.contains("U") || r.isDir {
                kinds[i] = (.unique, nil)
            }
        }
        // 3. identicalToCommitted.
        var refs: [(label: String, ref: String)] = []
        if !head.isEmpty { refs.append(("HEAD", head)) }
        if let parentBranch { refs.append((parentBranch, "refs/heads/" + parentBranch)) }
        if ctx.hasLocalMain { refs.append((ctx.mainBranch, "refs/heads/" + ctx.mainBranch)) }
        if ctx.hasOriginMain { refs.append(("origin/" + ctx.mainBranch, "refs/remotes/origin/" + ctx.mainBranch)) }

        var hashTargets: [Int] = [], deleted: [Int] = []
        for (i, r) in raw.enumerated() where kinds[i] == nil {
            guard !r.path.contains("\n") else { kinds[i] = (.unique, nil); continue }
            if r.status == "D" { deleted.append(i); continue }
            // Staged and changed again: the staged version lives only in the index and would be lost.
            if isTrackedStatus(r.status), r.status.count == 2 { kinds[i] = (.unique, nil); continue }
            hashTargets.append(i)
        }
        // Oversized changes stay in the pinned physical inventory only.
        let hashed = raw.indices.filter { i in
            fileSize(wt + "/" + raw[i].path) <= CleanupLimits.snapshotMaxFile
                && kinds[i]?.0 != .generated && !raw[i].isDir && !raw[i].path.contains("\n") && raw[i].status != "D"
        }
        let hashes = worktreeHashes(wt: wt, head: head, paths: hashed.map { raw[$0].path })
        var queries: [String] = []
        for i in hashTargets where hashes[raw[i].path] != nil { for r in refs { queries.append(r.ref + ":" + raw[i].path) } }
        let mainRef: (label: String, ref: String)? = ctx.hasLocalMain ? (ctx.mainBranch, "refs/heads/" + ctx.mainBranch)
            : ctx.hasOriginMain ? ("origin/" + ctx.mainBranch, "refs/remotes/origin/" + ctx.mainBranch) : nil
        if let mainRef { for i in deleted { queries.append(mainRef.ref + ":" + raw[i].path) } }
        let blobs = blobLookup(wt: wt, queries: queries)
        for i in hashTargets {
            guard let h = hashes[raw[i].path] else { kinds[i] = (.unique, nil); continue }
            if let match = refs.first(where: { r in blobs[r.ref + ":" + raw[i].path].map { $0 == .blob(h) } ?? false }) {
                kinds[i] = (.identicalToCommitted, match.label)
            } else {
                kinds[i] = (.unique, nil)
            }
        }
        for i in deleted {
            if let mainRef, blobs[mainRef.ref + ":" + raw[i].path] == .missing, !pathExists(wt + "/" + raw[i].path) {
                kinds[i] = (.identicalToCommitted, mainRef.label)
            } else {
                kinds[i] = (.unique, nil)
            }
        }

        return .success((raw.enumerated().map { i, r in
            let (kind, ref) = kinds[i] ?? (.unique, nil)
            let full = wt + "/" + r.path
            var added = 0, removed = 0, binary = false
            if let n = numstat[r.path] { (added, removed, binary) = n }
            else if (r.status == "??" || r.status == "!!" || r.status == hiddenStatus), !r.isDir, kind != .generated {
                (added, binary) = lineCount(full)
            }
            var change = WorktreeFileChange(path: r.path, status: r.status, kind: kind, matchedRef: ref,
                                            added: added, removed: removed, bytes: r.isDir ? 0 : fileSize(full))
            change.binary = binary
            if kind != .generated { change.fingerprint = fingerprint(full, hash: hashes[r.path]) }
            return change
        }, regenerable, sampledActivity, activityBudgetExhausted))
    }

    /// Of the paths git hides from `git status` (skip-worktree "S"/"s", assume-unchanged lowercase) that are on disk,
    /// those whose file differs from HEAD. A hidden file that is not on disk (sparse checkout) loses nothing.
    private static func hiddenChanges(wt: String, head: String, candidates: [String]) -> [String] {
        guard !candidates.isEmpty else { return [] }
        let plain = candidates.filter { !$0.contains("\n") }
        let hashes = worktreeHashes(wt: wt, head: head, paths: plain)
        let base = head.isEmpty ? "HEAD" : head
        let blobs = blobLookup(wt: wt, queries: plain.map { base + ":" + $0 })
        return candidates.filter { p in
            guard let h = hashes[p], let b = blobs[base + ":" + p] else { return true }
            return b != .blob(h)
        }
    }

    /// The first line of git's stderr that says it could not read something.
    static func readWarning(_ err: String) -> String? {
        let markers = ["could not open", "could not read", "could not stat", "unable to read", "unable to access",
                       "unable to stat", "unable to open", "permission denied", "operation not permitted", "error:", "fatal:"]
        for line in err.split(separator: "\n") {
            let l = line.lowercased()
            if markers.contains(where: { l.contains($0) }) { return line.trimmingCharacters(in: .whitespaces) }
        }
        return nil
    }

    /// Metadata for Git index, project markers and scan diagnostics.
    private static func fingerprint(_ path: String, hash: String?) -> String {
        var st = stat()
        guard lstat(path, &st) == 0 else { return "absent" }
        let t = st.st_mtimespec
        return "\(st.st_dev):\(st.st_ino):\(st.st_ctimespec.tv_sec).\(st.st_ctimespec.tv_nsec):\(st.st_mode):\(st.st_size):\(t.tv_sec).\(t.tv_nsec):\(hash ?? "-")"
    }

    /// Parses `git status --porcelain=v1 -z`: "XY path\0" and, for renames and copies, "XY new\0old\0".
    static func parseStatus(_ out: String) -> [(status: String, path: String)] {
        parseStatusXY(out).map { ($0.xy.trimmingCharacters(in: .whitespaces), $0.path) }
    }

    /// The same with both status columns kept as git wrote them (" M", "M ", "MM", "??"...).
    static func parseStatusXY(_ out: String) -> [(xy: String, path: String)] {
        var result: [(String, String)] = []
        let tokens = out.split(separator: "\0", omittingEmptySubsequences: false)
        var i = 0
        while i < tokens.count {
            let t = tokens[i]; i += 1
            guard t.utf8.count >= 4 else { continue }
            // By bytes: a name can start with a combining accent, which Swift joins to the space before it.
            let xy = String(decoding: t.utf8.prefix(2), as: UTF8.self)
            let path = String(decoding: t.utf8.dropFirst(3), as: UTF8.self)
            if xy.first == "R" || xy.first == "C" || xy.last == "R" || xy.last == "C" { i += 1 }
            result.append((xy, path))
        }
        return result
    }

    private static func isTrackedStatus(_ s: String) -> Bool { s != "??" && s != "!!" }

    /// The only ignored leftovers of nested removals that may leave with their parent
    /// are the exact empty container directories present around the children at confirmation.
    private static func isEmptyContainer(_ path: String, status: String, root: String, approved: [String: WorktreeDirectoryID]) -> Bool {
        guard status == "!!", path.hasSuffix("/") else { return false }
        let dir = root + "/" + path.dropLast()
        guard approved[dir] != nil else { return false }
        var empty = true
        walk(dir) { p, info, st in
            guard empty, info == FTS_D, let st, let expected = approved[p], WorktreeDirectoryID(st) == expected else {
                empty = false
                return false
            }
            return true
        }
        return empty
    }

    /// Entries that are always rebuilt. Folder names only build output uses count anywhere among the folders of the
    /// path; an ambiguous folder name ("build", "out", "dist"...) only when git reported that ignored folder itself,
    /// never as the folder above an ignored file (`tools/build/prod.local.json` is someone's file). A file is never
    /// generated because of its own name matching a folder name (`analysis/out`, `target` are someone's files).
    /// `.DS_Store` is generated whether ignored or untracked.
    static func isGenerated(_ path: String, status: String, isDir: Bool, gitEntry: Bool = true) -> Bool {
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        let comps = trimmed.split(separator: "/").map(String.init)
        guard let last = comps.last else { return false }
        if !isDir && last == ".DS_Store" && (status == "!!" || status == "??") { return true }
        guard status == "!!" else { return false }
        let folders = isDir ? comps : Array(comps.dropLast())
        for (i, c) in folders.enumerated() {
            if generatedComponents.contains(c) { return true }
            if i + 1 < folders.count, generatedPairs.contains(where: { $0.0 == c && $0.1 == folders[i + 1] }) { return true }
        }
        if isDir && gitEntry && ambiguousGeneratedComponents.contains(last) { return true }
        if !isDir && (generatedFileNames.contains(last) || last.hasSuffix(".tsbuildinfo")) { return true }
        // Turborepo's task logs (`.turbo/turbo-build.log`).
        if !isDir && folders.last == ".turbo" && last.hasSuffix(".log") { return true }
        return false
    }

    /// An ignored folder that is not generated: list its contents so each file is judged on its own. Generated
    /// subfolders stay one entry, inner worktrees are skipped, other repositories inside stay one (unique) entry.
    private static func expandIgnoredDir(wt: String, rel: String, childRels: [String]) -> [RawEntry] {
        var out: [RawEntry] = []
        let root = wt + "/" + rel
        walk(root) { path, info, _ in
            guard let r = relative(path, to: wt) else { return path == root }
            if info == FTS_D {
                if childRels.contains(r) { return false }
                if path != root {
                    let holds = childRels.contains { $0.hasPrefix(r + "/") }
                    let generated = isGenerated(r + "/", status: "!!", isDir: true, gitEntry: false)
                    if holds { return true }
                    if generated || pathExists(path + "/.git") {
                        out.append(RawEntry(path: r + "/", status: "!!", isDir: true, fromGit: false)); return false
                    }
                }
                return true
            }
            if info == FTS_F || info == FTS_SL || info == FTS_SLNONE || info == FTS_DEFAULT {
                out.append(RawEntry(path: r, status: "!!", isDir: false, fromGit: false))
            } else if info == FTS_DNR || info == FTS_ERR || info == FTS_NS {
                out.append(RawEntry(path: r + (info == FTS_DNR ? "/" : ""), status: "!!", isDir: info == FTS_DNR, fromGit: false))
            }
            return false
        }
        if out.isEmpty && !childRels.contains(where: { $0.hasPrefix(rel + "/") }) {
            out.append(RawEntry(path: rel + "/", status: "!!", isDir: true, fromGit: false))
        }
        return out
    }

    fileprivate static func regularText(_ path: String, limit: Int) -> String? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size <= limit else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try? handle.read(upToCount: Int(st.st_size) + 1), data.count == st.st_size else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func verifiedRoot(_ path: String, identity: WorktreeDirectoryID?) -> Int32 {
        let root = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard root >= 0 else { return -1 }
        var st = stat()
        guard let identity, fstat(root, &st) == 0, WorktreeDirectoryID(st) == identity else {
            close(root)
            return -1
        }
        return root
    }

    private static func regularDescriptor(_ parent: Int32, _ name: String, matching st: stat) -> Int32 {
        let fd = openat(parent, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return -1 }
        defer { close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0, opened.st_mode & S_IFMT == S_IFREG,
              sameMovedEntry(st, opened), fileVersion(st) == fileVersion(opened) else { return -1 }
        return fcntl(fd, F_DUPFD_CLOEXEC, 0)
    }

    /// Whether this repository names objects with SHA-256. Any full id tells, and Git lists even an unborn head in full.
    private static func usesSHA256(head: String, cwd: String) -> Bool? {
        if head.count == 40 || head.count == 64 { return head.count == 64 }
        let format = WorktreeGit.readText(["rev-parse", "--show-object-format"], cwd: cwd)
        guard format.status == 0, ["sha1\n", "sha256\n"].contains(format.out) else { return nil }
        return format.out == "sha256\n"
    }

    /// Reads the verified inodes, never a second lookup by pathname.
    private static func worktreeHashes(wt: String, head: String, paths: [String]) -> [String: String] {
        guard !paths.isEmpty, let sha256 = usesSHA256(head: head, cwd: wt) else { return [:] }
        let root = verifiedRoot(wt, identity: WorktreeDirectoryID.read(wt))
        guard root >= 0 else { return [:] }
        defer { close(root) }
        var result: [String: String] = [:]
        for path in paths {
            let parts = pathComponents(path)
            guard let name = parts.last else { continue }
            let parent = descend(dup(root), parts.dropLast())
            guard parent >= 0 else { continue }
            defer { close(parent) }
            var st = stat()
            guard fstatat(parent, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            if st.st_mode & S_IFMT == S_IFREG {
                let fd = regularDescriptor(parent, name, matching: st)
                guard fd >= 0 else { continue }
                defer { close(fd) }
                var current = stat()
                guard let id = GitFormat.blobID(of: fd, size: st.st_size, sha256: sha256),
                      fstat(fd, &current) == 0, entryVersion(current) == entryVersion(st) else { continue }
                result[path] = id
            } else if st.st_mode & S_IFMT == S_IFLNK, let target = readLink(at: parent, name: name) {
                result[path] = GitFormat.blobID(target, sha256: sha256)
            }
        }
        return result
    }

    private enum BlobAnswer: Equatable { case blob(String), missing, other }

    /// `git cat-file --batch-check` for "ref:path" queries.
    private static func blobLookup(wt: String, queries: [String]) -> [String: BlobAnswer] {
        guard !queries.isEmpty else { return [:] }
        let r = WorktreeGit.readText(["cat-file", "--batch-check=%(objectname) %(objecttype)"], cwd: wt, timeout: 600,
                                input: Data((queries.joined(separator: "\n") + "\n").utf8))
        guard r.status == 0 else { return [:] }
        let lines = r.out.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var result: [String: BlobAnswer] = [:]
        for (q, line) in zip(queries, lines) {
            if line == q + " missing" { result[q] = .missing; continue }
            let parts = line.split(separator: " ")
            if parts.count == 2, parts[1] == "blob", parts[0].allSatisfy(\.isHexDigit) { result[q] = .blob(String(parts[0])) }
            else { result[q] = .other }
        }
        return result
    }

    /// `tooDeep`: a dependency folder nests deeper than Cala searches, so what is below was not seen.
    enum NestedSearch: Equatable { case none, archives, foreign(String), unreadable(String), tooDeep(String) }

    /// A git repository or worktree inside `wt` that is not one of its known inner worktrees. Generated folders
    /// are searched too (a build folder can hold someone else's repository). Any unknown nested
    /// `.git` blocks, whichever repository it belongs to, and a folder that cannot be read blocks as well: what was
    /// not seen cannot be judged. Dependency caches are not walked, but the checkouts they keep (nested `node_modules`
    /// included) are inspected: only a clean one that its remote already has is allowed (see `dependencyCheckout`).
    static func foreignNested(in wt: String, childPaths: [String]) -> NestedSearch {
        var found = NestedSearch.none
        walk(wt, noStat: true) { path, info, _ in
            if found != .none { return false }
            if info == FTS_DNR || info == FTS_ERR || info == FTS_NS { found = .unreadable(path); return false }
            guard info == FTS_D else { return false }
            if isArchivesDirectory(path) { found = .archives; return false }
            if path == wt { return true }
            if childPaths.contains(path) { return false }
            let name = (path as NSString).lastPathComponent
            if name == ".git" { return false }
            if let r = relative(path, to: wt) {
                let comps = r.split(separator: "/").map(String.init)
                if dependencyCaches.contains(where: { comps.count >= $0.count && Array(comps.suffix($0.count)) == $0 }) {
                    found = dependencyCache(path)
                    return false
                }
            }
            if pathExists(path + "/.git") { found = .foreign(path); return false }
            return true
        }
        return found
    }

    /// Nested `node_modules` levels searched below a dependency cache, and folder levels in all. Deeper than this is
    /// not seen, so it blocks (`tooDeep`).
    static let dependencyDepthLimit = 12
    static let dependencyFolderDepthLimit = 64

    /// The git checkouts a dependency cache keeps, wherever they sit inside it (`node_modules/<pkg>`, `@scope/<pkg>`,
    /// nested `node_modules`, pnpm's `.pnpm` store, `node_modules/.cache/gh-pages/<repo>`, `checkouts/<x>`,
    /// `src/<x>`...): the first one that would lose work, or `.none`. The whole cache is walked without following
    /// symlinks; a folder that cannot be read blocks, and so does a tree deeper than the limits.
    static func dependencyCache(_ dir: String) -> NestedSearch {
        var checkouts: [String] = []
        var problem: NestedSearch?
        walk(dir, noStat: true) { path, info, _ in
            if problem != nil { return false }
            if info == FTS_DNR || info == FTS_ERR || info == FTS_NS { problem = .unreadable(path); return false }
            if path != dir && (path as NSString).lastPathComponent == ".git" {
                checkouts.append((path as NSString).deletingLastPathComponent)
                return false
            }
            guard info == FTS_D else { return false }
            if isArchivesDirectory(path) { problem = .archives; return false }
            let comps = (relative(path, to: dir) ?? "").split(separator: "/")
            if comps.count > dependencyFolderDepthLimit || comps.filter({ $0 == "node_modules" }).count > dependencyDepthLimit {
                problem = .tooDeep(path); return false
            }
            return true
        }
        if let problem { return problem }
        for c in Array(Set(checkouts)).sorted() {
            let state = dependencyCheckout(c)
            if state != .none { return state }
        }
        return .none
    }

    static func isRealDirectory(_ p: String) -> Bool {
        var st = stat()
        return lstat(p, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }

    /// Ignored metadata that tools write inside a dependency checkout: `*.egg-info/`, `.eggs/`, `.tox/`,
    /// `__pycache__/`, `*.pyc`, `.eslintcache`, `*.log` and build output folders (`build`, `dist`, `out`, `.cache`...).
    /// A package's own checkout is not the user's project: its build output stays tool output there.
    static let dependencyMetadataFolders: Set<String> = [".eggs", ".tox", ".nox", "__pycache__", ".mypy_cache", ".ruff_cache",
                                                         ".pytest_cache", ".hypothesis", "build", ".cache"]
    static func isDependencyGenerated(_ path: String, status: String, isDir: Bool, gitEntry: Bool = true) -> Bool {
        if isGenerated(path, status: status, isDir: isDir, gitEntry: gitEntry) { return true }
        guard status == "!!" else { return false }
        let comps = (path.hasSuffix("/") ? String(path.dropLast()) : path).split(separator: "/").map(String.init)
        guard let last = comps.last else { return false }
        let folders = isDir ? comps : Array(comps.dropLast())
        if folders.contains(where: { dependencyMetadataFolders.contains($0) || $0.hasSuffix(".egg-info")
                                     || ambiguousGeneratedComponents.contains($0) }) { return true }
        return !isDir && (last == ".eslintcache" || last.hasSuffix(".pyc") || last.hasSuffix(".pyo") || last.hasSuffix(".log"))
    }

    /// A dependency checkout loses nothing when git can read it, it has no uncommitted changes and no ignored file
    /// that is not generated (a hand-made `.env`; build output such as `dist/` or its own `node_modules` is fine,
    /// judged like a worktree's ignored files plus the metadata in `isDependencyGenerated`), it has a remote, and
    /// every commit of its HEAD, branches, tags, stash and reflogs is on a remote-tracking branch. Otherwise it blocks like any other repository inside (an editable
    /// `pip install -e git+…` with a local fix, say).
    static func dependencyCheckout(_ dir: String) -> NestedSearch {
        var configError = ""
        guard let view = WorktreeConfigView.open(dir, error: &configError), !view.hasFilters else { return .unreadable(dir) }
        // `dependencyCache` finds each populated submodule by its own `.git` and judges it here in turn.
        let st = view.status(["--untracked-files=normal", "--ignored=matching"], timeout: 120)
        guard st.status == 0, readWarning(st.err) == nil else { return .unreadable(dir) }
        for (status, path) in parseStatus(st.out) {
            let isDir = path.hasSuffix("/")
            if isDependencyGenerated(path, status: status, isDir: isDir) { continue }
            if status == "!!" && isDir {
                let inside = expandIgnoredDir(wt: dir, rel: String(path.dropLast()), childRels: [])
                if inside.allSatisfy({ isDependencyGenerated($0.path, status: $0.status, isDir: $0.isDir, gitEntry: $0.fromGit) }) { continue }
            }
            return .foreign(dir)
        }
        let remotes = WorktreeGit.readText(["for-each-ref", "--count=1", "--format=%(refname)", "refs/remotes"], cwd: dir, timeout: 60)
        guard remotes.status == 0 else { return .unreadable(dir) }
        if remotes.out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .foreign(dir) }
        let local = WorktreeGit.readText(["rev-list", "--count", "HEAD", "--branches", "--tags", "--glob=refs/stash", "--reflog", "--not", "--remotes"],
                                    cwd: dir, timeout: 120)
        guard local.status == 0, let n = Int(local.out.trimmingCharacters(in: .whitespacesAndNewlines)) else { return .unreadable(dir) }
        return n == 0 ? .none : .foreign(dir)
    }

    // MARK: Order and removal

    /// Every descendant from the deepest to the shallowest, then the node itself.
    static func removalOrder(_ node: WorktreeNode) -> [String] {
        let desc = descendants(node).map(\.path)
        let depth = { (p: String) in p.split(separator: "/").count }
        let sorted = desc.enumerated().sorted { a, b in
            depth(a.element) != depth(b.element) ? depth(a.element) > depth(b.element) : a.offset < b.offset
        }.map(\.element)
        return sorted + [node.path]
    }

    static func descendants(_ node: WorktreeNode) -> [WorktreeNode] {
        node.children.flatMap { [$0] + descendants($0) }
    }

    static func find(_ path: String, in roots: [WorktreeNode]) -> WorktreeNode? {
        for r in roots {
            if r.path == path { return r }
            if let n = find(path, in: r.children) { return n }
        }
        return nil
    }

    /// Keep the detached HEAD and reflog-only tips under separate, create-only backup namespaces.
    static func keepOrphans(name: String, head: String, tips: [String], repo: String) -> Result<[String], WorktreeCleanupError> {
        var refs: [String] = []
        for tip in tips where !tip.isEmpty {
            let ref = "refs/cala-backups/" + (tip == head ? "orphan/" : "reflog/") + refSafe(name) + "-" + String(tip.prefix(8))
            let r = keepOrphanRef(ref, commit: tip, repo: repo)
            guard r.status == 0 else { return .failure(WorktreeCleanupError(message: gitMessage(r.err, or: "git update-ref failed"))) }
            refs.append(ref)
        }
        guard !refs.isEmpty else { return .failure(WorktreeCleanupError(message: "could not keep the orphan commits")) }
        return .success(refs)
    }

    /// Test hook before rechecking the selected leaf copy.
    static var beforeRemoveHook: ((String) -> Void)?

    /// Why a verdict blocks an action on a checkout.
    private static func removalBlocker(_ v: WorktreeVerdict) -> String? {
        switch v {
        case .locked: return "locked"
        case .busy: return "in use"
        case .error(let m): return m
        case .foreignNested(let p): return "another repository inside (\(p))"
        default: return nil
        }
    }

    /// Reconcile the status listing with a physical, metadata-only walk.
    /// Registration pins are small and bind the preview to the same Git index at confirmation.
    static func previewWorktree(_ node: inout WorktreeNode, isCancelled: () -> Bool,
                                entryOwner: (String, uid_t) -> uid_t = { _, uid in uid }) -> Int64? {
        if node.verificationIssue?.step == .status {
            inspectOwnershipWithoutStatus(&node, isCancelled: isCancelled, entryOwner: entryOwner)
            return nil
        }
        var foreignOwner: uid_t?
        defer { node.foreignFilesOwner = foreignOwner }
        guard let files = node.scanFiles, let id = node.identity, WorktreeDirectoryID.read(node.path) == id,
              let admin = node.adminPath, let metadata = registrationInventory(admin, head: node.head, isCancelled: isCancelled, entryOwner: entryOwner, onForeignOwner: { foreignOwner = $0 }) else { return nil }
        let path = node.path
        var bytes: Int64 = 0
        var links = Set<ino_t>()
        var ignored = Set<Data>()
        var ignoredPrefix: String?
        var composed = Set<Data>()
        let listed = WorktreeFileNames(files.listed), ignoredNames = WorktreeFileNames(files.ignored)
        let ignoredFolders = WorktreeFileNames(files.directories)
        var complete = true
        var metadataCount = 0
        let pathLength = path.utf8.count
        let provenance = Array("com.apple.provenance".utf8CString)
        func inspect(_ absolute: String, _ kind: Int32, _ info: stat?) -> Bool {
            guard let info, info.st_dev == id.device else { complete = false; return false }
            let owner = entryOwner(absolute, info.st_uid)
            guard info.st_uid == geteuid(), owner == geteuid() else {
                foreignOwner = info.st_uid == geteuid() ? owner : info.st_uid
                complete = false
                return false
            }
            if absolute == path { return kind == FTS_D }
            let name = String(decoding: absolute.utf8.dropFirst(pathLength + 1), as: UTF8.self)
            let leaf = String(decoding: name.utf8.split(separator: 47).last ?? "".utf8[...], as: UTF8.self)
            guard !CleanupFS.isRecoveryName(leaf),
                  leaf.lowercased() != ".git" || (name == ".git" && kind == FTS_F) else {
                complete = false
                return false
            }
            if ignoredPrefix.map({ !name.utf8.starts(with: $0.utf8) }) == true { ignoredPrefix = nil }
            let key = Data(name.utf8)
            if kind == FTS_D {
                if ignoredPrefix == nil && ignoredFolders.contains(key) { ignoredPrefix = name + "/" }
                return true
            }
            guard kind == FTS_F || kind == FTS_SL || kind == FTS_SLNONE else {
                complete = false
                return false
            }
            if !WorktreeFileNames.isPlain(key), !composed.insert(WorktreeFileNames.composed(key)).inserted {
                complete = false
                return false
            }
            if ignoredPrefix != nil || ignoredNames.contains(key) { ignored.insert(key) }
            else if name != ".git", !listed.contains(key) {
                complete = false
                return false
            }
            if kind == FTS_F {
                if info.st_nlink == 1 || links.insert(info.st_ino).inserted { bytes += Int64(info.st_blocks) * 512 }
                if name != ".git", ignoredPrefix == nil || info.st_nlink > 1 {
                    let count = listxattr(absolute, nil, 0, XATTR_NOFOLLOW)
                    if count < 0 { complete = false; return false }
                    if count == 0 {
                        if info.st_nlink > 1 { metadataCount += 1 }
                    } else {
                        var names = [CChar](repeating: 0, count: count)
                        guard listxattr(absolute, &names, count, XATTR_NOFOLLOW) == count else {
                            complete = false
                            return false
                        }
                        if info.st_nlink > 1 || names != provenance { metadataCount += 1 }
                    }
                }
            }
            return false
        }
        let bulkComplete = walkMetadata(path, isCancelled: { !complete || isCancelled() }, inspect)
        if !bulkComplete, complete, !isCancelled() {
            bytes = 0
            links.removeAll()
            ignored.removeAll()
            composed.removeAll()
            ignoredPrefix = nil
            metadataCount = 0
            walk(path, shouldContinue: { complete && !isCancelled() }, inspect)
        }
        guard complete, !isCancelled(), WorktreeFileNames(ignored).containsAll(files.ignored),
              !holdsBareRepository(ignored), WorktreeDirectoryID.read(path) == id else { return nil }
        var remaining = CleanupLimits.snapshotMaxBytes
        var omitted = Set<String>()
        for change in node.changes where !change.status.contains("D") && change.status != "!!" {
            let cost = CleanupLimits.snapshotCost(change.bytes)
            if change.bytes > CleanupLimits.snapshotMaxFile || cost > remaining { omitted.insert(change.path) }
            else { remaining -= cost }
        }
        node.omittedFiles = omitted
        node.untrackedPaths = files.untracked
        verifyRebuildFolders(&node, ignored: ignored, isCancelled: isCancelled)
        node.ignoredPaths = ignored
        node.adminInventory = metadata
        node.previewMetadataCount = metadataCount
        return matchesScan(node) ? bytes : nil
    }

    /// Capture loss names and entry identities once, on the scan workers.
    static func previewDeletion(_ node: inout WorktreeNode, isCancelled: () -> Bool,
                                entryOwner: (String, uid_t) -> uid_t = { _, uid in uid }) {
        if node.verificationIssue?.step == .status {
            inspectOwnershipWithoutStatus(&node, isCancelled: isCancelled, entryOwner: entryOwner)
            return
        }
        var foreignOwner: uid_t?
        defer { if let foreignOwner { node.foreignFilesOwner = foreignOwner } }
        guard let files = node.scanFiles else {
            // Status failed or issued a warning. Preserve the previous manual review path.
            pinForDeletion(&node, isCancelled: isCancelled, entryOwner: entryOwner)
            return
        }
        node.scanFiles = nil
        guard let id = node.identity, WorktreeDirectoryID.read(node.path) == id,
              let admin = node.adminPath, let metadata = registrationInventory(admin, head: node.head, isCancelled: isCancelled, entryOwner: entryOwner, onForeignOwner: { foreignOwner = $0 }) else { return }
        let inventory = CleanupTiming.measure("worktree inventory and size") {
            readPinnedInventory(node.path, linkedWorktree: true, isCancelled: isCancelled, preview: files,
                                entryOwner: entryOwner, onForeignOwner: { foreignOwner = $0 })
        }
        guard let inventory, inventory.identity == id, !holdsBareRepository(inventory.previewLosses) else { return }
        if node.mayExceedSnapshotLimits || node.verificationProblem != nil || node.filterReview != nil {
            guard let raw = try? rawTree(node) else { return }
            node.omittedFiles = Set(raw.omitted.keys)
        }
        guard !isCancelled(), WorktreeDirectoryID.read(node.path) == id else { return }
        node.untrackedPaths = files.untracked
        verifyRebuildFolders(&node, ignored: inventory.previewLosses, isCancelled: isCancelled)
        node.ignoredPaths = inventory.previewLosses
        node.adminInventory = metadata
        node.pinnedInventory = inventory
    }

    private static func inspectOwnershipWithoutStatus(_ node: inout WorktreeNode, isCancelled: () -> Bool,
                                                      entryOwner: (String, uid_t) -> uid_t) {
        for path in [node.path] + [node.adminPath].compactMap({ $0 }) {
            if case .foreign(let uid) = CleanupFS.checkOwnership(in: path, lookup: entryOwner, isCancelled: isCancelled) {
                node.foreignFilesOwner = uid
                return
            }
        }
    }

    /// Called on scan workers only. Use the same raw-blob accounting as the snapshot
    /// for potentially oversized or unverified checkouts, including hidden edits.
    static func pinForDeletion(_ node: inout WorktreeNode, isCancelled: () -> Bool = { false },
                               entryOwner: (String, uid_t) -> uid_t = { _, uid in uid }) {
        var foreignOwner: uid_t?
        defer { node.foreignFilesOwner = foreignOwner }
        node.pinnedInventory = nil
        node.adminInventory = nil
        guard let identity = node.identity, WorktreeDirectoryID.read(node.path) == identity,
              let admin = node.adminPath, let metadata = registrationInventory(admin, head: node.head, isCancelled: isCancelled, entryOwner: entryOwner, onForeignOwner: { foreignOwner = $0 }),
              let inventory = pinnedInventory(node.path, linkedWorktree: true, isCancelled: isCancelled,
                                              entryOwner: entryOwner, onForeignOwner: { foreignOwner = $0 }),
              let ignoredNames = ignoredLosses(node.path), !holdsBareRepository(ignoredNames) else { return }
        // An ignore rule proves exclusion from Git, never that the contents can be recreated.
        // Reconcile file by file so that a collapsed Git entry cannot hide one. Only the way accents are stored may differ.
        let ignored = WorktreeFileNames(inventory.files).matching(ignoredNames)
        let listed = WorktreeGit.readData(["ls-files", "--cached", "--others", "--exclude-standard", "-z"], cwd: node.path)
        guard listed.status == 0, readWarning(listed.err) == nil,
              WorktreeFileNames(Set(listed.out.split(separator: 0).map { Data($0) }))
                .containsAll(inventory.files.subtracting(ignored).subtracting([Data(".git".utf8)])) else { return }
        node.omittedFiles = []
        if node.mayExceedSnapshotLimits || node.verificationProblem != nil || node.filterReview != nil {
            guard let raw = try? rawTree(node) else { return }
            node.omittedFiles = Set(raw.omitted.keys)
        }
        guard !isCancelled(), WorktreeDirectoryID.read(node.path) == identity else { return }
        let others = WorktreeGit.readData(["ls-files", "--others", "--exclude-standard", "-z"], cwd: node.path)
        guard others.status == 0, readWarning(others.err) == nil else { return }
        node.untrackedPaths = Set(others.out.split(separator: 0).map { Data($0) })
        verifyRebuildFolders(&node, ignored: ignored, isCancelled: isCancelled)
        node.ignoredPaths = ignored
        node.adminInventory = metadata
        node.pinnedInventory = inventory
    }

    /// Bare repositories keep HEAD, objects and refs directly in the repository folder.
    private static func holdsBareRepository(_ paths: Set<Data>) -> Bool {
        let head = Data("HEAD".utf8), suffix = Data("/HEAD".utf8)
        let roots = Set(paths.compactMap { path -> Data? in
            guard path == head || path.suffix(suffix.count) == suffix else { return nil }
            return path.dropLast(head.count)
        })
        guard !roots.isEmpty else { return false }
        let objects = Data("objects".utf8), refs = Data("refs".utf8), packed = Data("packed-refs".utf8)
        var stores = Set<Data>(), references = Set<Data>()
        for path in paths {
            for part in path.split(separator: 47).dropLast() where part == objects || part == refs {
                let root = path.prefix(upTo: part.startIndex)
                guard roots.contains(root) else { continue }
                if part == objects { stores.insert(root) } else { references.insert(root) }
            }
        }
        return stores.contains { references.contains($0) || paths.contains($0 + packed) }
    }

    private static func ignoredLosses(_ path: String) -> Set<Data>? {
        let list = WorktreeGit.readData(["ls-files", "--others", "--ignored", "--exclude-standard", "-z"], cwd: path)
        guard list.status == 0, readWarning(list.err) == nil else { return nil }
        return Set(list.out.split(separator: 0).map { Data($0) })
    }

    /// The only non-file exception is the verified Git registration pointer.
    private static func covered(_ inventory: PinnedInventory, by raw: RawTree, ignored: Set<Data>) -> Bool {
        let physical = inventory.files.subtracting([Data(".git".utf8)])
        let names = WorktreeFileNames(physical)
        let omitted = names.matching(Set(raw.omitted.keys.map { Data($0.utf8) }))
        var stored = Set<Data>()
        for record in raw.records.split(separator: 0) {
            guard let tab = record.firstIndex(of: 9),
                  stored.insert(Data(record[record.index(after: tab)...])).inserted else { return false }
        }
        stored = names.matching(stored)
        let losses = ignored.union(omitted)
        return losses.isSubset(of: physical) && stored.isDisjoint(with: losses)
            && physical.subtracting(losses).isSubset(of: stored)
    }

    static func owned(_ path: String, directory: Bool = true) -> Bool {
        let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var st = stat()
        return fstat(fd, &st) == 0 && st.st_uid == geteuid() && st.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG)
    }

    static let indexListing = ["ls-files", "-v", "--stage", "-z"]

    /// The rule for a copy that Cala never deletes. The scan and `remove` both ask here, so a copy the scan offers is
    /// not refused later for a reason that was already there. `storage` is `storageObstacle`, read once per repository.
    /// `index` is `indexListing`, nil when Git could not read it: that has its own message.
    static func deletionObstacle(path: String, admin: String?, index: String?, ctx: RepoContext,
                                 storage: WorktreeDeletionObstacle?, deletionRoots: [String] = []) -> WorktreeDeletionObstacle? {
        if let storage { return storage }
        let objects = ctx.commonDir + "/objects"
        guard let admin, owned(path), owned(path + "/.git", directory: false), owned(admin),
              !(deletionRoots + [path, admin]).contains(where: { ctx.commonDir == $0 || ctx.commonDir.hasPrefix($0 + "/")
                  || objects.hasPrefix($0 + "/") || $0 == objects || $0.hasPrefix(objects + "/") }) else { return .storage }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: admin) else { return .storage }
        // A lock file means that Git is working right now. Removal checks for it, the scan does not keep it as a reason.
        if let name = names.sorted().first(where: { !recognizedGitData($0) && !$0.hasSuffix(".lock") }) {
            return name == "modules" ? .submodules : .gitData(name)
        }
        for record in (index ?? "").split(separator: "\0") {
            guard let tab = record.firstIndex(of: "\t") else { return .storage }
            let fields = record[..<tab].split(separator: " ")
            guard fields.count == 4 else { return .storage }
            if fields[3] != "0" { return .conflicts }
            if fields[1] == "160000", pathExists(path + "/" + record[record.index(after: tab)...]) { return .submodules }
        }
        return nil
    }

    private static let operationHeads: Set<String> = ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "ORIG_HEAD",
                                                      "REBASE_HEAD", "BISECT_HEAD", "FETCH_HEAD"]
    private static let registrationFiles: Set<String> = ["HEAD", "gitdir", "commondir", "index", "locked"]
    private static let registrationDrafts: Set<String> = ["MERGE_MSG", "MERGE_MODE", "SQUASH_MSG", "BISECT_LOG", "BISECT_NAMES",
                                                          "BISECT_START", "BISECT_TERMS", "BISECT_EXPECTED_REV", "MERGE_RR"]

    /// The data of a linked copy that `registrationBackup` knows how to save, by its path in the copy's Git folder.
    private static func recognizedGitData(_ path: String) -> Bool {
        registrationFiles.contains(path) || registrationDrafts.contains(path) || operationHeads.contains(path)
            || ["refs", "logs", "AUTO_MERGE", "COMMIT_EDITMSG", "config.worktree"].contains(path)
            || path.hasPrefix("refs/") || path.hasPrefix("logs/")
    }

    static func verifyStorage(_ ctx: RepoContext, excluding roots: [String]) throws {
        let common = ctx.commonDir, objects = common + "/objects"
        guard !roots.contains(where: { common == $0 || common.hasPrefix($0 + "/") || objects == $0
            || objects.hasPrefix($0 + "/") || $0.hasPrefix(objects + "/") }) else {
            throw WorktreeDeletionObstacle.storage
        }
        if let obstacle = storageObstacle(ctx, linkedCopies: false) { throw obstacle }
    }

    /// Check the physical database, including pack indexes and loose-object fanout.
    /// Never follow a redirect, even if Git could successfully read through it today.
    /// `linkedCopies`: also require the main project's own `.git` folder, as deleting one of its copies does.
    static func storageObstacle(_ ctx: RepoContext, linkedCopies: Bool = true) -> WorktreeDeletionObstacle? {
        let common = ctx.commonDir, repo = ctx.mainPath
        let objects = common + "/objects"
        guard owned(repo), owned(common), owned(objects) else { return .storage }
        guard !linkedCopies || owned(repo + "/.git") else { return .layout }
        if pathExists(common + "/shallow") { return .shallow }
        if pathExists(common + "/info/grafts") { return .replacedHistory }
        let replacements = WorktreeGit.readText(["for-each-ref", "--format=%(refname)", "refs/replace"], cwd: repo)
        guard replacements.status == 0, replacements.err.isEmpty else { return .storage }
        guard replacements.out.isEmpty else { return .replacedHistory }
        let partial = WorktreeGit.readText(["config", "--get-regexp", #"^(extensions\.partialclone|remote\..*\.(promisor|partialclonefilter))$"#], cwd: repo)
        if partial.status == 0 { return .partialClone }
        guard partial.status == 1, partial.err.isEmpty, partial.out.isEmpty else { return .storage }
        func inspect(_ fd: Int32, _ prefix: String) -> WorktreeDeletionObstacle? {
            guard fd >= 0 else { return .storage }
            guard let dir = fdopendir(fd) else { close(fd); return .storage }
            defer { closedir(dir) }
            while true {
                errno = 0
                guard let item = readdir(dir) else { return errno == 0 ? nil : .storage }
                guard let name = withUnsafeBytes(of: item.pointee.d_name, {
                    String(validatingUTF8: $0.baseAddress!.assumingMemoryBound(to: CChar.self))
                }) else { return .storage }
                if name == "." || name == ".." { continue }
                let path = prefix + name.lowercased()
                if path == "info/alternates" || path == "info/http-alternates" { return .sharedObjects }
                if path.hasSuffix(".promisor") { return .partialClone }
                var st = stat()
                guard fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0, st.st_uid == geteuid() else { return .storage }
                if st.st_mode & S_IFMT == S_IFDIR {
                    let child = openat(fd, name, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                    if let found = inspect(child, path + "/") { return found }
                } else if st.st_mode & S_IFMT != S_IFREG { return .storage }
            }
        }
        if let found = inspect(open(objects, O_DIRECTORY | O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC), "") { return found }
        return (try? verifyRefStorage(common)) == nil ? .storage : nil
    }

    /// --no-deref protects the ref itself, not its containing directories.
    private static func verifyRefStorage(_ common: String) throws {
        let root = open(common, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard root >= 0 else { throw WorktreeDeletionObstacle.storage }
        defer { close(root) }
        func inspect(_ parent: Int32, _ name: String, remaining: ArraySlice<String>) throws {
            var st = stat()
            guard fstatat(parent, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { return }
                throw WorktreeDeletionObstacle.storage
            }
            guard st.st_uid == geteuid() else { throw WorktreeDeletionObstacle.storage }
            if st.st_mode & S_IFMT == S_IFREG && remaining.isEmpty { return }
            guard st.st_mode & S_IFMT == S_IFDIR else { throw WorktreeDeletionObstacle.storage }
            let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            guard fd >= 0 else { throw WorktreeDeletionObstacle.storage }
            if let next = remaining.first {
                defer { close(fd) }
                try inspect(fd, next, remaining: remaining.dropFirst())
                return
            }
            guard let dir = fdopendir(fd) else { close(fd); throw WorktreeDeletionObstacle.storage }
            defer { closedir(dir) }
            while true {
                errno = 0
                guard let item = readdir(dir) else {
                    guard errno == 0 else { throw WorktreeDeletionObstacle.storage }
                    return
                }
                guard let child = withUnsafeBytes(of: item.pointee.d_name, {
                    String(validatingUTF8: $0.baseAddress!.assumingMemoryBound(to: CChar.self))
                }) else { throw WorktreeDeletionObstacle.storage }
                if child != "." && child != ".." { try inspect(fd, child, remaining: []) }
            }
        }
        try inspect(root, "refs", remaining: ["cala-backups"])
        try inspect(root, "logs", remaining: ["refs", "cala-backups"])
        try inspect(root, "packed-refs", remaining: [])
    }

    /// The copy's Git folder, with what its index says bound to the exact file that was pinned.
    private static func registrationInventory(_ admin: String, head: String, isCancelled: () -> Bool = { false },
                                              entryOwner: (String, uid_t) -> uid_t = { _, uid in uid },
                                              onForeignOwner: ((uid_t) -> Void)? = nil) -> PinnedInventory? {
        guard var pin = pinnedInventory(admin, isCancelled: isCancelled, entryOwner: entryOwner, onForeignOwner: onForeignOwner)
        else { return nil }
        guard let version = pin.entries[Data("index".utf8)]?.version else { return pin }
        let root = verifiedRoot(admin, identity: pin.identity)
        guard root >= 0 else { return nil }
        defer { close(root) }
        let fd = openat(root, "index", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, entryVersion(st) == version else { return nil }
        // Without a meaning, any rewrite of the index counts as a change.
        guard st.st_size <= 256 * 1024 * 1024,
              let data = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: Int(st.st_size) + 1),
              data.count == st.st_size, fstat(fd, &st) == 0, entryVersion(st) == version else { return pin }
        pin.indexMeaning = GitFormat.indexMeaning(data, sha256: head.count == 64)
        return pin
    }

    /// Whether two pins of a copy's Git folder describe the same registration. `git status` rewrites `index` to store
    /// new file times, so an index that says the same is the same one. Every other file must be untouched.
    static func sameRegistration(_ a: PinnedInventory?, _ b: PinnedInventory?) -> Bool {
        guard let a, let b, a.identity == b.identity, a.entries.count == b.entries.count else { return false }
        let index = Data("index".utf8)
        return a.entries.allSatisfy { key, entry in
            guard let other = b.entries[key] else { return false }
            return other == entry || (key == index && other.type == entry.type && other.hardLinked == entry.hardLinked
                && a.indexMeaning != nil && a.indexMeaning == b.indexMeaning)
        }
    }

    /// The copy as it was scanned. When only its index was rewritten and says the same, the result carries the new
    /// file's pin, which later steps need. nil when anything else in its registration changed.
    static func acceptingIndexRefresh(_ node: WorktreeNode) -> WorktreeNode? {
        if matchesExactly(node) { return node }
        guard let id = node.identity, WorktreeDirectoryID.read(node.path) == id, let admin = node.adminPath,
              node.adminInventory?.indexMeaning != nil, let current = registrationInventory(admin, head: node.head),
              sameRegistration(current, node.adminInventory) else { return nil }
        var refreshed = node
        refreshed.adminInventory = current
        return matchesExactly(refreshed) ? refreshed : nil
    }

    static func matchesScan(_ node: WorktreeNode) -> Bool { acceptingIndexRefresh(node) != nil }

    private static func matchesExactly(_ node: WorktreeNode) -> Bool {
        guard let id = node.identity, WorktreeDirectoryID.read(node.path) == id,
              let admin = node.adminPath, let metadata = node.adminInventory else { return false }
        let fd = verifiedRoot(admin, identity: metadata.identity)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        for name in ["HEAD", "index", "locked", "index.lock", "HEAD.lock", "commondir", "gitdir"] {
            var info = stat()
            let expected = metadata.entries[Data(name.utf8)]
            if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                guard info.st_mode & S_IFMT == S_IFREG, expected?.version == entryVersion(info) else { return false }
            } else if errno != ENOENT || expected != nil { return false }
        }
        return true
    }

    static func remove(_ scanned: WorktreeNode, repoRoot: String, confirmed: Bool = false,
                       busyDirs: [String]?, finishedOnly: Bool = false, approvedBusy: Bool = false,
                       approvedLocked: Bool = false, approvedUnverified: Bool = false, approvedLoss: Bool = false,
                       checkAvailability: (() throws -> Void)? = nil, beforeFirstUnlink: (() throws -> Void)? = nil,
                       keptBeforeUnlink: (() -> Void)? = nil, beforeDelete: (() throws -> Void)? = nil,
                       afterPublish: ((String) throws -> Void)? = nil, afterUnlink: ((String) -> Void)? = nil,
                       deletionRoots: [String] = [], bundleSupport: URL? = nil, temporaryDirectory: URL = FileManager.default.temporaryDirectory,
                       warnings: ((String) -> Void)? = nil, integrityFailure: ((String) -> Void)? = nil,
                       progress: ((CleanupDeletionUpdate) -> Void)? = nil,
                       recordDeletedBytes: ((Int64) -> Void)? = nil, recordBackupBytes: ((Int64) -> Void)? = nil,
                       entryOwner: @escaping (String, uid_t) -> uid_t = { _, uid in uid }) -> String? {
        var node = scanned
        let name = node.name, p = node.path
        guard confirmed, node.children.isEmpty else { return name + ": " + tx("View only", "Solo mostrar") }
        guard let busyDirs else { return name + ": could not check which folders are in use" }
        func blocker(_ verdict: WorktreeVerdict) -> String? {
            switch verdict {
            case .busy: if approvedBusy { return nil }
            case .locked: if approvedLocked { return nil }
            case .error: if approvedUnverified { return nil }
            default: break
            }
            return removalBlocker(verdict)
        }
        if let why = blocker(node.verdict) { return name + ": " + why }
        if let problem = node.verificationProblem, !approvedUnverified { return name + ": " + problem }
        guard let approved = node.pinnedInventory else { return name + ": " + snapshotChanged.message }
        beforeRemoveHook?(p)
        // The Git folder is small. The copy itself is walked once, right before the first unlink.
        func registrationOwnerProblem() -> String? {
            guard let admin = node.adminPath else { return nil }
            let check = CleanupFS.checkOwnership(in: admin, lookup: entryOwner, isCancelled: { false })
            return check == .complete ? nil : check.problem ?? CleanupFS.incompleteInventoryMessage
        }
        func stillMatches() -> Bool {
            guard let current = acceptingIndexRefresh(node) else { return false }
            node = current
            return true
        }
        if let reason = registrationOwnerProblem() { return name + ": " + reason }
        guard approvedBusy || !busyDirs.contains(where: { CacheSourceSupport.contains($0, in: p) }) else {
            return name + ": " + tx("In use", "En uso")
        }
        guard stillMatches() else { return name + ": " + snapshotChanged.message }
        guard approvedLoss || (node.omittedFiles.isEmpty && node.ignoredFiles == 0 && approved.metadataCount == 0) else {
            let omitted = node.omittedFiles.sorted().joined(separator: ", ")
            return name + ": " + tx("Kept because some files would be lost", "Se conservó porque se perderían archivos")
                + (omitted.isEmpty ? "." : ": " + omitted)
        }
        // Pin only this registration. A global prune can discard unrelated offline checkouts.
        progress?(.phase(.backingUp))
        guard case let .success(ctx) = RepoContext.load(repoRoot), ctx.mainPath == repoRoot,
              !ctx.entries.contains(where: { $0.path.hasPrefix(p + "/") }),
              let admin = ctx.adminDir(for: p), let adminID = WorktreeDirectoryID.read(admin),
              admin == node.adminPath, let metadata = node.adminInventory, metadata.identity == adminID,
              let entry = ctx.entries.dropFirst().first(where: { $0.path == p }),
              entry.head == node.head, entry.branch == node.branch, entry.detached == node.detached,
              entry.locked == node.locked, entry.lockReason == node.lockReason, entry.prunable == nil,
              let expected = node.identity else {
            return name + ": " + registrationFailure.message
        }
        do {
            let listing = WorktreeGit.readText(indexListing, cwd: p, timeout: 120)
            guard listing.status == 0 else { throw WorktreeCleanupError(message: gitMessage(listing.err, or: snapshotChanged.message)) }
            if let obstacle = deletionObstacle(path: p, admin: admin, index: listing.out, ctx: ctx,
                                               storage: storageObstacle(ctx), deletionRoots: deletionRoots) { throw obstacle }
            guard isRestoredCopy(entry, ctx: ctx) else { throw WorktreeDeletionObstacle.storage }
            let registration = try registrationBackup(admin: admin, inventory: metadata, repo: repoRoot,
                                                      head: node.head, name: name)
            try beforeDelete?()
            guard stillMatches() else { throw snapshotChanged }
            let staging = try SnapshotStaging(commonDir: ctx.commonDir, parent: temporaryDirectory)
            var temporary: PinnedInventory?
            defer {
                if !staging.cleanup(temporary) {
                    warnings?(tx("Check the temporary folder kept at ", "Revisa la carpeta temporal conservada en ") + staging.directory.path)
                }
            }
            var saved = try saveWork(node, objectEnv: staging.environment, temporaryDirectory: temporaryDirectory)
            try saved.raw.useNames(WorktreeFileNames(approved.files))
            // Ignore rules and the snapshot budget may have changed since the
            // confirmation. Compare the paths already in memory before publishing.
            guard admin == (saved.index as NSString).deletingLastPathComponent,
                  Set(saved.raw.omitted.keys).isSubset(of: node.omittedFiles),
                  covered(approved, by: saved.raw, ignored: node.ignoredPaths) else { throw snapshotChanged }
            beforeSnapshotVerification?(p)
            try validate(saved, node: node)
            guard WorktreeDirectoryID.read(staging.directory.path) == staging.identity else { throw snapshotChanged }
            let refs = try publish(saved, registration: registration, repo: repoRoot, staging: staging, installed: recordBackupBytes)
            temporary = staging.inventory()
            guard let temporary else { throw registrationFailure }
            try afterPublish?(saved.ref)
            try checkAvailability?()
            guard pinnedInventory(staging.directory.path) == temporary, stillMatches(),
                  case let .success(latest) = RepoContext.list(repoRoot),
                  latest.first?.path == repoRoot, latest.dropFirst().filter({ $0.path == p }) == [entry],
                  !latest.contains(where: { $0.path.hasPrefix(p + "/") }),
                  ctx.adminDir(for: p) == admin, isRestoredCopy(entry, ctx: ctx) else { throw snapshotChanged }
            try verifyPublished(refs, config: registration.config, repo: repoRoot)
            let bundle: CleanupBundle
            do {
                let verification = try SnapshotStaging(commonDir: ctx.commonDir, parent: temporaryDirectory)
                defer {
                    if !verification.cleanup(nil) {
                        warnings?(tx("Check the temporary folder kept at ", "Revisa la carpeta temporal conservada en ") + verification.directory.path)
                    }
                }
                bundle = try CleanupBundle.save(repo: repoRoot, refs: refs,
                    support: bundleSupport ?? CleanupBundle.applicationSupport(repoRoot),
                    excluding: deletionRoots + [p, admin, ctx.commonDir], verificationEnvironment: verification.environment)
                recordBackupBytes?(bundle.allocatedBytes)
            }
            guard stillMatches() else { throw snapshotChanged }
            var removed = 0, lost = 0, deletedFiles = 0
            var deletedWithoutBackup = [String]()
            let totalFiles = progress.map { _ in approved.fileCount }
            let error = deletePinnedTree(p, identity: expected, inventory: approved, linkedWorktree: true,
                beforeFirstUnlink: {
                    do {
                        if let reason = registrationOwnerProblem()
                            ?? finalProblem(at: p, versions: saved.raw.versions, entryOwner: entryOwner) {
                            throw WorktreeCleanupError(message: reason)
                        }
                        try beforeFirstUnlink?()
                    } catch {
                        keptBeforeUnlink?()
                        throw error
                    }
                }, validateEntry: { relative, info in
                    let key = Data(relative.utf8)
                    if let version = saved.raw.hardLinkVersions[key] {
                        return snapshotVersion(info, ignoringChangeTime: true) == version
                    }
                    return saved.raw.versions[key].map { snapshotVersion(info) == $0 } ?? true
                }, didUnlink: { relative, directory in
                    removed += 1
                    if !directory {
                        if saved.raw.omitted[relative] != nil {
                            deletedWithoutBackup.append(relative)
                            lost += 1
                        } else if node.ignoredPaths.contains(Data(relative.utf8)) {
                            lost += 1
                        }
                    }
                    afterUnlink?(relative.isEmpty ? p : p + "/" + relative)
                    if let totalFiles, !directory {
                        deletedFiles += 1
                        if totalFiles < 256 || deletedFiles.isMultiple(of: 128) || deletedFiles == totalFiles {
                            progress?(.filesDeleted(deletedFiles, total: totalFiles))
                        }
                    }
                }, willDelete: progress.map { report in
                    {
                        report(.phase(.deleting))
                        if let totalFiles { report(.filesDeleted(0, total: totalFiles)) }
                    }
                }, recordDeletedBytes: recordDeletedBytes)
            if error == nil {
                let gone = !pathExists(p) && errno == ENOENT
                let current = registrationInventory(admin, head: node.head)
                if !gone || !sameRegistration(current, node.adminInventory) || current.map({
                    deletePinnedTree(admin, identity: adminID, inventory: $0, recordDeletedBytes: recordDeletedBytes) == nil
                }) != true {
                    warnings?(name + ": " + tx("Could not remove the Git registration.", "No se pudo quitar el registro de Git."))
                }
            }
            if removed > 0 {
                progress?(.phase(.verifying))
                // Resolve the actual published ref. A missing ref or reachable object
                // must be visible even when deletion itself finished successfully.
                let check = WorktreeGit.readData(["rev-list", "--objects", "--no-object-names", "--missing=error", saved.ref],
                                                  cwd: repoRoot, timeout: 300)
                if check.status != 0 || !check.err.isEmpty || !check.out.starts(with: (saved.commit + "\n").utf8) {
                    let kept = bundle.preventExpiry()
                    (integrityFailure ?? warnings)?(name + ": " + tx("Git backup verification failed after deletion. ",
                                                "Falló la comprobación de la copia de Git después del borrado. ")
                        + (kept ? tx("The private backup will not expire.", "La copia privada no caducará.")
                                : tx("Could not prevent expiry. Recover the private backup now.", "No se pudo evitar la caducidad. Recupera la copia privada ahora.")))
                }
            }
            if !deletedWithoutBackup.isEmpty {
                warnings?(name + ": " + tx("Large files deleted without a backup: ",
                                           "Archivos grandes eliminados sin copia: ") + deletedWithoutBackup.sorted().joined(separator: ", "))
            }
            if let error {
                guard removed > 0 else { return name + ": " + error }
                return name + ": " + tx("Partial deletion. Removed \(removed) entries, including \(lost) ignored or oversized files. The private backup is available in Recover a worktree… ",
                                        "Eliminación parcial. Se quitaron \(removed) entradas, incluidos \(lost) archivos ignorados o demasiado grandes. La copia privada está en Recuperar un worktree… ")
                    + saved.ref + ". " + error
            }
        } catch { return name + ": " + error.localizedDescription }
        return nil
    }

    static func allocatedBlocks(_ path: String) -> Int64 {
        var info = stat()
        return lstat(path, &info) == 0 ? Int64(info.st_blocks) * 512 : 0
    }

    static func sameMovedEntry(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_mode & S_IFMT == b.st_mode & S_IFMT
            && a.st_birthtimespec.tv_sec == b.st_birthtimespec.tv_sec
            && a.st_birthtimespec.tv_nsec == b.st_birthtimespec.tv_nsec
    }

    // Apply to every object writer and the final atomic ref transaction, even if
    // the repository normally selects writeout-only or disables fsync.
    private static let durableGit = ["-c", "core.fsync=objects,reference", "-c", "core.fsyncMethod=fsync",
                                     "-c", "core.hooksPath=/dev/null", "--no-replace-objects"]

    static let backupIdentity = ["GIT_AUTHOR_NAME": "Cala", "GIT_AUTHOR_EMAIL": "cala@localhost",
                                 "GIT_COMMITTER_NAME": "Cala", "GIT_COMMITTER_EMAIL": "cala@localhost"]

    private static func isUnborn(_ head: String) -> Bool {
        head.isEmpty || ((head.count == 40 || head.count == 64) && head.allSatisfy { $0 == "0" })
    }

    /// Create-only CAS, also allowing a retry of the exact same backup after a failed deletion.
    private static func keepOrphanRef(_ ref: String, commit: String, repo: String) -> (status: Int32, out: String, err: String) {
        let created = WorktreeGit.run(durableGit + ["update-ref", "--no-deref", ref, commit, ""], cwd: repo)
        if created.status != 0 {
            let existing = WorktreeGit.readText(["show-ref", "--verify", "--hash", ref], cwd: repo)
            if existing.status == 0, existing.out == commit + "\n",
               WorktreeGit.readText(["symbolic-ref", "--quiet", ref], cwd: repo).status == 1 { return existing }
        }
        return created
    }

    private static var registrationFailure: WorktreeCleanupError {
        .init(message: tx("Kept this worktree because Git could not verify or save its registration.",
                          "Se conservó el worktree porque Git no pudo verificar o guardar su registro."))
    }

    private struct RegistrationBackup {
        var refs: [String: String] = [:]
        var config: Data?
        var transient: [String: Data] = [:]
    }

    /// Git's reflog pretty printer can silently skip broken lines, old IDs and reset entries.
    /// Read physical files through pinned parents. Refuse unknown storage instead of pruning it.
    private static func registrationBackup(admin: String, inventory: PinnedInventory, repo: String,
                                           head: String, name: String) throws -> RegistrationBackup {
        var result = RegistrationBackup(), candidates = Set<String>()
        if !isUnborn(head) { candidates.insert(head) }
        func collect(_ value: Data.SubSequence, allowZero: Bool = false) throws {
            guard [40, 64].contains(value.count), let oid = String(data: value, encoding: .ascii),
                  oid.allSatisfy(\.isHexDigit) else { throw registrationFailure }
            guard allowZero || !isUnborn(oid) else { throw registrationFailure }
            if !isUnborn(oid) { candidates.insert(oid) }
        }
        let root = verifiedRoot(admin, identity: inventory.identity)
        guard root >= 0 else { throw registrationFailure }
        defer { close(root) }
        func readFile(_ path: String) throws -> Data? {
            let parts = path.split(separator: "/").map(String.init)
            guard let leaf = parts.last else { throw registrationFailure }
            var parent = dup(root)
            defer { if parent >= 0 { close(parent) } }
            for component in parts.dropLast() {
                let next = openat(parent, component, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                close(parent)
                parent = next
                guard parent >= 0 else { throw registrationFailure }
            }
            let fd = openat(parent, leaf, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw registrationFailure }
            defer { close(fd) }
            var st = stat()
            guard fstat(fd, &st) == 0 else { throw registrationFailure }
            let birth = st.st_birthtimespec
            guard inventory.entries[Data(path.utf8)]?.version == fileVersion(st) + ":\(birth.tv_sec).\(birth.tv_nsec)" else {
                throw registrationFailure
            }
            if st.st_mode & S_IFMT == S_IFDIR { return nil }
            guard st.st_mode & S_IFMT == S_IFREG, st.st_size <= 64 * 1024 * 1024 else { throw registrationFailure }
            let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: Int(st.st_size) + 1) ?? Data()
            guard data.count == st.st_size else { throw registrationFailure }
            return data
        }
        var sawHeadLog = false
        var draft: Data?, originalDraft: Data?
        for key in inventory.entries.keys {
            guard let path = String(data: key, encoding: .utf8),
                  !path.hasSuffix(".lock") else { throw registrationFailure }
            let operationHead = operationHeads.contains(path)
            guard recognizedGitData(path) else {
                throw WorktreeDeletionObstacle.gitData(path.split(separator: "/").first.map(String.init) ?? path)
            }
            guard inventory.entries[key]?.linkTarget == nil else { throw registrationFailure }
            if registrationFiles.contains(path) {
                guard inventory.entries[key]?.isDirectory == false else { throw registrationFailure }
                continue
            }
            if path == "refs" || path == "logs" {
                guard inventory.entries[key]?.isDirectory == true else { throw registrationFailure }
                continue
            }
            // These files may contain a draft or a bisect log. Keep their bytes
            // even though Git does not need them to restore the worktree.
            if registrationDrafts.contains(path) {
                guard let bytes = try readFile(path) else { throw registrationFailure }
                result.transient[path] = bytes
                if path.hasPrefix("BISECT_") {
                    for word in bytes.split(whereSeparator: { !($0 >= 48 && $0 <= 57 || $0 >= 97 && $0 <= 102) })
                        where [40, 64].contains(word.count) { try collect(word, allowZero: true) }
                }
                continue
            }
            if path == "AUTO_MERGE" {
                guard let data = try readFile(path), let tree = String(data: data, encoding: .ascii)?.trimmingCharacters(in: .newlines),
                      [40, 64].contains(tree.count), tree.allSatisfy(\.isHexDigit),
                      WorktreeGit.readText(["cat-file", "-t", tree], cwd: repo).out == "tree\n" else { throw registrationFailure }
                result.refs["refs/cala-backups/trees/" + tree] = tree
                continue
            }
            if path == "COMMIT_EDITMSG" {
                // An interrupted commit may have left an unpublished draft here.
                guard let data = try readFile(path) else { throw registrationFailure }
                originalDraft = data
                let comment = WorktreeGit.readText(["config", "--get", "core.commentChar"], cwd: repo)
                guard comment.status == 0 || comment.status == 1 else { throw registrationFailure }
                let marker = comment.status == 0 ? comment.out.trimmingCharacters(in: .newlines) : "#"
                let scissors = Data((marker + " ------------------------ >8 ------------------------").utf8)
                let text = data.split(separator: 10, omittingEmptySubsequences: false).prefix { $0 != scissors }
                let message = Data(text.joined(separator: [10]))
                let stripped = WorktreeGit.readData(["stripspace", "--strip-comments"], cwd: repo, input: message)
                guard stripped.status == 0, stripped.err.isEmpty else { throw registrationFailure }
                draft = stripped.out.isEmpty ? nil : stripped.out
                // Git leaves a blank line above its instructions. A subject like "#123 Fix" starts on the first line.
                if draft == nil, text.first?.contains(where: { ![9, 13, 32].contains($0) }) == true {
                    let whole = WorktreeGit.readData(["stripspace"], cwd: repo, input: message)
                    guard whole.status == 0, whole.err.isEmpty, !whole.out.isEmpty else { throw registrationFailure }
                    draft = whole.out
                }
                continue
            }
            let contents: Data?
            do { contents = try readFile(path) } catch { throw registrationFailure }
            guard let data = contents else {
                if operationHead || path == "config.worktree" || path == "logs/HEAD" { throw registrationFailure }
                continue
            }
            if path == "config.worktree" { result.config = data }
            else if operationHead {
                // A multi-parent merge records one commit per line, sometimes with no trailing LF.
                let ids = data.dropLast(data.last == 10 ? 1 : 0).split(separator: 10, omittingEmptySubsequences: false)
                if path == "FETCH_HEAD" {
                    for line in data.split(separator: 10) {
                        do {
                            guard let tab = line.firstIndex(of: 9) else { throw registrationFailure }
                            try collect(line[..<tab])
                        } catch {
                            throw WorktreeCleanupError(message: tx("Kept the worktree because Git’s FETCH_HEAD is unreadable.",
                                                                   "Se conservó el worktree porque no se pudo leer FETCH_HEAD de Git."))
                        }
                    }
                    continue
                }
                guard path == "MERGE_HEAD" || ids.count == 1 else { throw registrationFailure }
                for id in ids { try collect(id) }
            } else if path.hasPrefix("refs/") {
                try collect(data.dropLast(data.last == 10 ? 1 : 0))
            } else {
                if path == "logs/HEAD" { sawHeadLog = true }
                do {
                    guard data.isEmpty || data.last == 10 else { throw registrationFailure }
                    for line in data.split(separator: 10) {
                        let fields = line.split(separator: 32, maxSplits: 2)
                        guard fields.count == 3 else { throw registrationFailure }
                        try collect(fields[0], allowZero: true)
                        try collect(fields[1], allowZero: true)
                    }
                } catch {
                    throw WorktreeCleanupError(message: tx("Kept the worktree because the Git reflog is unreadable.",
                                                           "Se conservó el worktree porque no se pudo leer el reflog de Git."))
                }
            }
        }
        guard sawHeadLog || isUnborn(head), sameRegistration(pinnedInventory(admin), inventory) else { throw registrationFailure }
        // Do not infer reachability from reflog subjects. Keep both sides of resets
        // and every local ref target that shared branches, remotes and tags do not reach.
        var ids = candidates.sorted()
        if !ids.isEmpty {
            let types = WorktreeGit.readText(["--no-replace-objects", "cat-file", "--batch-check=%(objecttype)"],
                                             cwd: repo, input: Data((ids.joined(separator: "\n") + "\n").utf8))
            let kinds = types.out.dropLast().split(separator: "\n", omittingEmptySubsequences: false)
            let unreadable = WorktreeCleanupError(message: tx("Kept the worktree. A commit in the Git records or FETCH_HEAD is missing or unreadable.",
                "Se conservó el worktree. Falta un commit del registro de Git o de FETCH_HEAD, o no se pudo leer."))
            guard types.status == 0, types.err.isEmpty, types.out.last == "\n", kinds.count == ids.count,
                  kinds.allSatisfy({ $0 == "commit" || $0 == "tag" }) else { throw unreadable }
            if kinds.contains("tag") {
                // FETCH_HEAD and MERGE_HEAD can name an annotated tag already kept by a shared tag ref.
                let tags = WorktreeGit.readText(["for-each-ref", "--format=%(objectname)", "refs/tags"], cwd: repo)
                guard tags.status == 0, tags.err.isEmpty else { throw unreadable }
                let named = Set(tags.out.split(separator: "\n").map(String.init))
                ids = try zip(ids, kinds).compactMap { id, kind in
                    if kind == "commit" { return id }
                    guard named.contains(id) else { throw unreadable }
                    return nil
                }
            }
        }
        for i in stride(from: 0, to: ids.count, by: 256) {
            let batch = Array(ids[i..<min(i + 256, ids.count)])
            if let pending = draft {
                // After a reset, the matching message may belong to a reflog-only commit.
                let messages = WorktreeGit.readData(["--no-replace-objects", "log", "--no-show-signature", "--no-ext-diff", "--no-textconv", "--no-walk", "-z", "--format=%B"] + batch, cwd: repo)
                guard messages.status == 0, messages.err.isEmpty else { throw registrationFailure }
                if messages.out.split(separator: 0).contains(where: { $0 == pending || $0 == originalDraft }) { draft = nil }
            }
            let revs = WorktreeGit.readText(["--no-replace-objects", "rev-list"] + batch + ["--not", "--branches", "--remotes", "--tags"], cwd: repo)
            guard revs.status == 0, revs.err.isEmpty else { throw registrationFailure }
            let unique = Set(revs.out.split(separator: "\n").map(String.init))
            for oid in batch where unique.contains(oid) {
                let kind = oid == head ? "orphan/" : "reflog/"
                let ref = "refs/cala-backups/" + kind + refSafe(name) + "-" + oid.prefix(8)
                guard result.refs.updateValue(oid, forKey: ref) == nil else { throw registrationFailure }
            }
        }
        if draft != nil, let originalDraft { result.transient["COMMIT_EDITMSG"] = originalDraft }
        return result
    }

    /// Keep new objects private until every refusal check has passed. Git writes
    /// loose objects here and can still read the existing index blobs and parents.
    private struct SnapshotStaging {
        let directory: URL
        let identity: WorktreeDirectoryID
        let environment: [String: String]

        init(commonDir: String, parent: URL) throws {
            let objects = commonDir + "/objects"
            guard !objects.contains(":"), isRealDirectory(objects) else { throw registrationFailure }
            directory = URL(fileURLWithPath: realPath(parent.path)).appendingPathComponent("cala-objects-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            guard let created = WorktreeDirectoryID.read(directory.path) else { throw registrationFailure }
            identity = created
            environment = ["GIT_OBJECT_DIRECTORY": directory.path, "GIT_ALTERNATE_OBJECT_DIRECTORIES": objects]
        }

        func inventory() -> PinnedInventory? {
            guard WorktreeDirectoryID.read(directory.path) == identity, let pin = pinnedInventory(directory.path),
                  pin.identity == identity else { return nil }
            for (key, entry) in pin.entries {
                let path = String(decoding: key, as: UTF8.self)
                guard entry.linkTarget == nil, !entry.hardLinked else { return nil }
                if entry.isDirectory {
                    guard path == "pack" || (path.count == 2 && path.allSatisfy(\.isHexDigit)) else { return nil }
                } else if path.range(of: #"^(?:[a-f0-9]{2}/[a-f0-9]{38}(?:[a-f0-9]{24})?|pack/pack-[a-f0-9]{40}(?:[a-f0-9]{24})?\.(?:idx|pack|rev)|transfer-[a-f0-9]{40}(?:[a-f0-9]{24})?\.(?:idx|pack|rev))$"#,
                                     options: .regularExpression) == nil { return nil }
            }
            return pin
        }

        func cleanup(_ approved: PinnedInventory?) -> Bool {
            guard let pin = approved ?? inventory() else { return false }
            return deletePinnedTree(directory.path, identity: identity, inventory: pin) == nil
        }

        /// Only Git installs objects in the real database. Stream the pack from disk
        /// so an incompressible 200 MB snapshot never has to fit in the process pipes.
        /// `installed` receives the blocks that the new objects take in the repository.
        func install(repo: String, installed: ((Int64) -> Void)? = nil) throws {
            let fm = FileManager.default
            let objects = environment["GIT_ALTERNATE_OBJECT_DIRECTORIES"] ?? ""
            var ids = Data(), new: [String] = []
            for prefix in try fm.contentsOfDirectory(atPath: directory.path) {
                guard prefix.count == 2, prefix.allSatisfy(\.isHexDigit) else { throw registrationFailure }
                for file in try fm.contentsOfDirectory(atPath: directory.appendingPathComponent(prefix).path) {
                    let id = prefix + file
                    guard [40, 64].contains(id.count), id.allSatisfy(\.isHexDigit) else { throw registrationFailure }
                    ids.append(contentsOf: (id + "\n").utf8)
                    let path = objects + "/" + prefix + "/" + file
                    if installed != nil, !pathExists(path) { new.append(path) }
                }
            }
            guard !ids.isEmpty else { return }
            let base = directory.appendingPathComponent("transfer").path
            let pack = WorktreeGit.run(durableGit + ["pack-objects", "--window=0", "--compression=1", base],
                                       cwd: repo, timeout: 300, input: ids, extraEnv: environment)
            let hash = pack.out.trimmingCharacters(in: .newlines)
            guard pack.status == 0, [40, 64].contains(hash.count), hash.allSatisfy(\.isHexDigit) else { throw registrationFailure }
            defer { if let installed { installed(new.reduce(0) { $0 + allocatedBlocks($1) }) } }
            let imported = WorktreeGit.runData(durableGit + ["unpack-objects", "-q"], cwd: repo, timeout: 300,
                                                inputFile: base + "-" + hash + ".pack")
            guard imported.status == 0, imported.err.isEmpty else { throw registrationFailure }
        }
    }

    /// Publish the work, its configuration blob and all local history together.
    /// Existing refs may be reused only if their targets match exactly.
    @discardableResult
    private static func publish(_ saved: SavedWork?, registration: RegistrationBackup, repo: String,
                                staging: SnapshotStaging? = nil, installed: ((Int64) -> Void)? = nil,
                                verifying: (() -> Void)? = nil) throws -> [String: String] {
        var refs = registration.refs
        if let saved { refs[saved.ref] = saved.commit }
        for (name, bytes) in registration.transient {
            let blob = WorktreeGit.run(durableGit + ["hash-object", "--no-filters", "-w", "--stdin"], cwd: repo,
                                       input: bytes, extraEnv: staging?.environment ?? [:])
            let oid = blob.out.trimmingCharacters(in: .newlines)
            guard blob.status == 0, blob.err.isEmpty, [40, 64].contains(oid.count), oid.allSatisfy(\.isHexDigit) else { throw registrationFailure }
            refs["refs/cala-backups/admin/" + name + "/" + oid] = oid
        }
        if let config = registration.config {
            let blob = WorktreeGit.run(durableGit + ["hash-object", "--no-filters", "-w", "--stdin"], cwd: repo, input: config, extraEnv: staging?.environment ?? [:])
            guard blob.status == 0, blob.err.isEmpty else { throw registrationFailure }
            let id = blob.out.trimmingCharacters(in: .newlines)
            let suffix = saved.map { String($0.ref.dropFirst("refs/cala-backups/work/".count)) } ?? id
            refs["refs/cala-backups/config/" + suffix] = id
        }
        guard !refs.isEmpty else { return [:] }
        let listing = WorktreeGit.readText(["for-each-ref", "--format=%(refname)%09%(objectname)%09%(symref)", "refs/cala-backups"], cwd: repo)
        guard listing.status == 0, listing.err.isEmpty else { throw registrationFailure }
        var existing = Set<String>()
        for line in listing.out.split(separator: "\n") {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard parts.count == 3 else { throw registrationFailure }
            let ref = String(parts[0])
            guard ref != "refs/cala-backups", !["work", "config", "orphan", "reflog"].contains(where: { ref == "refs/cala-backups/" + $0 }) else {
                throw registrationFailure
            }
            if let expected = refs[ref] {
                guard parts[1] == expected, parts[2].isEmpty else { throw registrationFailure }
                existing.insert(ref)
            }
        }
        var commands = "", withdraw = ""
        for (ref, oid) in refs {
            commands += (existing.contains(ref) ? "verify " : "create ") + ref + "\0" + oid + "\0"
            if !existing.contains(ref) { withdraw += "delete " + ref + "\0" + oid + "\0" }
        }
        let common = WorktreeGit.readText(["rev-parse", "--path-format=absolute", "--git-common-dir"], cwd: repo)
        guard common.status == 0, common.out.hasPrefix("/"), common.out.hasSuffix("\n") else { throw WorktreeDeletionObstacle.storage }
        try verifyRefStorage(String(common.out.dropLast()))
        try staging?.install(repo: repo, installed: installed)
        let write = WorktreeGit.run(durableGit + ["update-ref", "--no-deref", "--stdin", "-z"], cwd: repo, input: Data(commands.utf8))
        guard write.status == 0, write.err.isEmpty else { throw registrationFailure }
        verifying?()
        do {
            try verifyPublished(refs, config: registration.config, repo: repo)
        } catch {
            if !withdraw.isEmpty {
                let rollback = WorktreeGit.run(durableGit + ["update-ref", "--no-deref", "--stdin", "-z"],
                                               cwd: repo, input: Data(withdraw.utf8))
                guard rollback.status == 0 else {
                    throw WorktreeCleanupError(message: tx("Kept the worktree. Git could not verify or withdraw the new backup.",
                                                            "Se conservó el worktree. Git no pudo verificar ni retirar la copia nueva."))
                }
            }
            throw WorktreeCleanupError(message: tx("Kept the worktree because Git could not verify all backup objects.",
                                                    "Se conservó el worktree porque Git no pudo verificar todos los objetos de la copia."))
        }
        return refs
    }

    private static var backupUnavailable: WorktreeCleanupError {
        WorktreeCleanupError(message: tx("The Git backup changed or is unavailable. Deletion stopped.",
                                         "La copia de Git cambió o no está disponible. Se detuvo la eliminación."))
    }

    static func verifyObjects(_ refs: [String: String], repo: String, environment env: [String: String] = [:]) throws {
        let failure = backupUnavailable
        // Follow only the recovery refs. Read and re-hash each reachable object,
        // including packed objects, historical blobs and the staged index parent.
        let tips = Data((Set(refs.values).joined(separator: "\n") + "\n").utf8)
        let walk = WorktreeGit.readData(["rev-list", "--objects", "--no-object-names", "--missing=error", "--stdin"],
                                        cwd: repo, timeout: 300, input: tips, extraEnv: env)
        guard walk.status == 0, walk.err.isEmpty, !walk.out.isEmpty else { throw failure }
        let verifier = CleanupFS.GitObjects(walk.out)
        let objects = WorktreeGit.readData(["cat-file", "--batch", "--buffer"], cwd: repo, timeout: 600,
                                           input: walk.out, extraEnv: env, consume: verifier.consume)
        guard objects.status == 0, objects.err.isEmpty, verifier.complete else { throw failure }
    }

    static func verifyPublished(_ refs: [String: String], config: Data?, repo: String) throws {
        guard !refs.isEmpty else { return }
        let failure = backupUnavailable
        let env = ["GIT_NO_LAZY_FETCH": "1"]
        try verifyObjects(refs, repo: repo, environment: env)
        if let config {
            guard let blob = refs.first(where: { $0.key.hasPrefix("refs/cala-backups/config/") }) else { throw failure }
            let data = WorktreeGit.readData(["--no-replace-objects", "cat-file", "blob", blob.value], cwd: repo, extraEnv: env)
            guard data.status == 0, data.err.isEmpty, data.out == config else { throw failure }
        }
        let listing = WorktreeGit.readData(["--no-replace-objects", "for-each-ref",
            "--format=%(refname)%09%(objecttype)%09%(objectname)%09%(symref)", "refs/cala-backups"], cwd: repo, extraEnv: env)
        guard listing.status == 0, listing.err.isEmpty else { throw failure }
        let lines = Set(listing.out.split(separator: 10).map { Data($0) })
        for (ref, oid) in refs {
            let blob = ref.hasPrefix("refs/cala-backups/config/") || ref.hasPrefix("refs/cala-backups/admin/")
            let type = blob ? "blob" : ref.hasPrefix("refs/cala-backups/trees/") ? "tree" : "commit"
            guard lines.contains(Data("\(ref)\t\(type)\t\(oid)\t".utf8)) else { throw failure }
        }
    }

    /// Git records and omissions used to build the working-copy snapshot.
    private struct RawTree: Equatable {
        var records = Data()
        var versions: [Data: String] = [:]
        // Unlinking another name of an inode legitimately changes its ctime.
        var hardLinkVersions: [Data: String] = [:]
        var omitted: [String: String] = [:]
        var budgetUsed: Int64 = 0

        /// Keys the versions by the names on disk. The records keep the names Git uses.
        mutating func useNames(_ names: WorktreeFileNames) throws {
            func renamed(_ values: [Data: String]) throws -> [Data: String] {
                try Dictionary(values.map { (names.match($0.key) ?? $0.key, $0.value) }) { a, b in
                    // Two names in Git, one file on this disk.
                    guard a == b else { throw snapshotChanged }
                    return a
                }
            }
            versions = try renamed(versions)
            hardLinkVersions = try renamed(hardLinkVersions)
        }

        mutating func reserve(_ path: String, _ st: stat, size: Int64) -> Bool {
            let cost = CleanupLimits.snapshotCost(size)
            guard size <= CleanupLimits.snapshotMaxFile, cost <= CleanupLimits.snapshotMaxBytes - budgetUsed else {
                omitted[path] = fileVersion(st)
                return false
            }
            budgetUsed += cost
            return true
        }
    }
    private struct SavedWork {
        var raw: RawTree
        let index: String
        let indexState: String
        let ref: String
        let commit: String
    }

    private static var snapshotChanged: WorktreeCleanupError { WorktreeCleanupError(message: tx("The files changed. Scan again.", "Los archivos cambiaron. Vuelve a analizar.")) }
    static var beforeSnapshotVerification: ((String) -> Void)?

    /// Hash the original regular-file bytes and symlink payloads. No clean filter, line-ending conversion,
    /// textconv or working-tree encoding is applied. Never feed paths through a line-oriented protocol.
    /// `copies`: an empty private folder. With it, contents Git does not have yet are also written to its database.
    private static func rawTree(_ node: WorktreeNode, copies: URL? = nil, objectEnv: [String: String] = [:]) throws -> RawTree {
        let root = verifiedRoot(node.path, identity: node.identity)
        guard root >= 0, let sha256 = usesSHA256(head: node.head, cwd: node.path) else {
            if root >= 0 { close(root) }
            throw snapshotChanged
        }
        defer { close(root) }
        func checked(_ r: (status: Int32, out: Data, err: String)) throws -> String {
            guard r.status == 0, readWarning(r.err) == nil, let text = String(data: r.out, encoding: .utf8)
            else { throw WorktreeCleanupError(message: gitMessage(r.err, or: snapshotChanged.message)) }
            return text
        }
        func readGit(_ args: [String]) throws -> String {
            try checked(WorktreeGit.readData(args, cwd: node.path, timeout: 120, extraEnv: objectEnv, cwdFD: root))
        }
        var raw = RawTree()
        var records: [(String, String, String)] = []
        // One Git process stores many files. It reads Cala's own bounded copies, whose names Cala chose: a live file
        // can grow after fstat, and its name may hold a line break.
        var pending: [(copy: String, id: String)] = [], pendingBytes: Int64 = 0
        func store(_ id: String, size: Int64, _ write: (Int32) throws -> Void) throws {
            guard let copies else { return }
            let copy = copies.appendingPathComponent(String(pending.count)).path
            let fd = open(copy, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw snapshotChanged }
            defer { close(fd) }
            pending.append((copy, id))
            pendingBytes += size
            try write(fd)
        }
        func flush() throws {
            guard !pending.isEmpty else { return }
            let paths = Data(pending.map { $0.copy + "\n" }.joined().utf8)
            let ids = try checked(WorktreeGit.runData(durableGit + ["hash-object", "--no-filters", "-w", "--stdin-paths"],
                                                      cwd: node.path, timeout: 600, input: paths, extraEnv: objectEnv, cwdFD: root))
            // Git's own id for what it stored has to be the one computed from the original file.
            guard ids == pending.map({ $0.id + "\n" }).joined() else { throw snapshotChanged }
            for file in pending where unlink(file.copy) != 0 { throw snapshotChanged }
            pending.removeAll(keepingCapacity: true)
            pendingBytes = 0
        }
        func write(_ bytes: UnsafeRawBufferPointer, to fd: Int32) throws {
            var done = 0
            while done < bytes.count {
                let n = Darwin.write(fd, bytes.baseAddress! + done, bytes.count - done)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw snapshotChanged }
                done += n
            }
        }
        func copy(_ source: Int32, size: Int64, to fd: Int32) throws {
            var buffer = [UInt8](repeating: 0, count: Int(max(1, min(size, 256 * 1024))))
            var offset: Int64 = 0
            while offset < size {
                let n = pread(source, &buffer, min(buffer.count, Int(size - offset)), offset)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw snapshotChanged }
                try buffer.withUnsafeBytes { try write(UnsafeRawBufferPointer(rebasing: $0[..<n]), to: fd) }
                offset += Int64(n)
            }
        }
        func visit(_ path: String, indexID: String? = nil, sparseMode: String? = nil) throws {
            let components = pathComponents(path)
            guard let name = components.last, !components.contains("..") else { throw snapshotChanged }
            let parent = descend(dup(root), components.dropLast())
            defer { if parent >= 0 { close(parent) } }
            var st = stat()
            guard parent >= 0, fstatat(parent, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
                guard let indexID, errno == ENOENT else { throw snapshotChanged }
                if let sparseMode { records.append((path, sparseMode, indexID)) }
                return
            }
            switch st.st_mode & S_IFMT {
            case S_IFREG:
                let fd = regularDescriptor(parent, name, matching: st)
                guard fd >= 0 else { throw snapshotChanged }
                defer { close(fd) }
                let size = st.st_size
                if size > CleanupLimits.snapshotMaxFile {
                    // Reuse an existing large tracked blob only when the original bytes match.
                    guard let indexID, try readGit(["cat-file", "-s", indexID]) == "\(size)\n" else {
                        raw.omitted[path] = fileVersion(st)
                        return
                    }
                }
                guard let id = GitFormat.blobID(of: fd, size: size, sha256: sha256) else { throw snapshotChanged }
                // A clean index may describe a tiny LFS pointer instead of the bytes on disk.
                if id != indexID {
                    guard raw.reserve(path, st, size: size) else { return }
                    try store(id, size: size) { try copy(fd, size: size, to: $0) }
                }
                var current = stat()
                guard fstat(fd, &current) == 0, entryVersion(current) == entryVersion(st) else { throw snapshotChanged }
                let key = Data(path.utf8)
                raw.versions[key] = entryVersion(current)
                if current.st_nlink > 1 { raw.hardLinkVersions[key] = snapshotVersion(current, ignoringChangeTime: true) }
                records.append((path, st.st_mode & 0o100 == 0 ? "100644" : "100755", id))
                if pending.count >= 2048 || pendingBytes >= 64 * 1024 * 1024 { try flush() }
            case S_IFLNK:
                guard let target = readLink(at: parent, name: name) else { throw snapshotChanged }
                let id = GitFormat.blobID(target, sha256: sha256)
                if id != indexID {
                    guard raw.reserve(path, st, size: Int64(target.count)) else { return }
                    try store(id, size: Int64(target.count)) { fd in try target.withUnsafeBytes { try write($0, to: fd) } }
                }
                var current = stat()
                guard fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                      entryVersion(current) == entryVersion(st) else { throw snapshotChanged }
                raw.versions[Data(path.utf8)] = snapshotVersion(current)
                records.append((path, "120000", id))
            default:
                throw WorktreeCleanupError(message: tx("Could not save the file: ", "No se pudo guardar el archivo: ") + path)
            }
        }
        for line in try readGit(indexListing).split(separator: "\0") {
            guard let tab = line.firstIndex(of: "\t") else { throw snapshotChanged }
            let fields = line[..<tab].split(separator: " ")
            guard fields.count == 4 else { throw snapshotChanged }
            guard fields[3] == "0" else { throw WorktreeDeletionObstacle.conflicts }
            try visit(String(line[line.index(after: tab)...]), indexID: String(fields[2]),
                      sparseMode: fields[0].uppercased() == "S" ? String(fields[1]) : nil)
        }
        for path in try readGit(["ls-files", "--others", "--exclude-standard", "-z"]).split(separator: "\0") {
            try visit(String(path))
        }
        try flush()
        for (path, mode, id) in records.sorted(by: { $0.0.utf8.lexicographicallyPrecedes($1.0.utf8) }) {
            raw.records.append(contentsOf: "\(mode) \(id)\t\(path)\0".utf8)
        }
        return raw
    }

    private static func snapshotVersion(_ info: stat, ignoringChangeTime: Bool = false) -> String {
        // The bulk metadata walk reports sizes only for regular files.
        var info = info
        if info.st_mode & S_IFMT == S_IFLNK { info.st_size = 0 }
        if ignoringChangeTime { info.st_ctimespec = timespec() }
        return entryVersion(info)
    }

    /// The last look at the whole copy before its first unlink: every entry is this account's and on the same disk,
    /// and every file in the backup is still the version that was saved. One walk answers both.
    private static func finalProblem(at root: String, versions: [Data: String], entryOwner: (String, uid_t) -> uid_t) -> String? {
        let changed = tx("The worktree changed during backup and was kept.",
                         "El worktree cambió durante el respaldo y se conservó.")
        var before = stat(), after = stat()
        guard lstat(root, &before) == 0 else { return CleanupFS.incompleteInventoryMessage }
        let prefixLength = root.utf8.count + 1
        var remaining = versions.count
        var problem: String?
        let complete = walkMetadata(root, isCancelled: { problem != nil }) { path, _, info in
            guard let info, info.st_dev == before.st_dev else {
                problem = CleanupFS.incompleteInventoryMessage
                return false
            }
            guard info.st_uid == geteuid(), entryOwner(path, info.st_uid) == geteuid() else {
                problem = CleanupFS.foreignFilesMessage
                return false
            }
            guard path != root, let version = versions[Data(path.utf8.dropFirst(prefixLength))] else { return true }
            guard snapshotVersion(info) == version else { problem = changed; return false }
            remaining -= 1
            return true
        }
        if let problem { return problem }
        guard complete, remaining == 0, lstat(root, &after) == 0, entryVersion(before) == entryVersion(after) else { return changed }
        return nil
    }

    private static func validate(_ saved: SavedWork, node: WorktreeNode) throws {
        let head = WorktreeGit.readText(["rev-parse", "--verify", "HEAD"], cwd: node.path)
        guard (isUnborn(node.head) ? head.status != 0 : head.out == node.head + "\n"),
              fingerprint(saved.index, hash: nil) == saved.indexState else { throw snapshotChanged }
    }

    static func snapshot(_ node: WorktreeNode, temporaryDirectory: URL = FileManager.default.temporaryDirectory) throws -> [String] {
        let saved = try saveWork(node, temporaryDirectory: temporaryDirectory)
        try validate(saved, node: node)
        let refs = try publish(saved, registration: RegistrationBackup(), repo: node.path)
        try verifyPublished(refs, config: nil, repo: node.path)
        return saved.raw.omitted.keys.sorted()
    }

    private static func saveWork(_ node: WorktreeNode, objectEnv: [String: String] = [:], temporaryDirectory: URL = FileManager.default.temporaryDirectory) throws -> SavedWork {
        let fm = FileManager.default
        let tmp = URL(fileURLWithPath: realPath(temporaryDirectory.path)).appendingPathComponent("cala-index-" + UUID().uuidString)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        guard let tempID = WorktreeDirectoryID.read(tmp.path) else { throw snapshotChanged }
        defer {
            if WorktreeDirectoryID.read(tmp.path) == tempID, let pin = pinnedInventory(tmp.path),
               pin.entries.allSatisfy({ key, entry in
                   entry.linkTarget == nil && (entry.isDirectory ? key == Data("blobs".utf8)
                       : key == Data("index".utf8) || key.starts(with: "blobs/".utf8))
               }) {
                _ = deletePinnedTree(tmp.path, identity: tempID, inventory: pin)
            }
        }
        let index = tmp.appendingPathComponent("index")
        var env = backupIdentity.merging(objectEnv) { _, new in new }
        env["GIT_INDEX_FILE"] = index.path
        let options = durableGit + ["-c", "core.fsmonitor=false", "-c", "core.untrackedCache=false",
                       "-c", "core.splitIndex=false", "-c", "add.ignoreErrors=false"]
        func git(_ args: [String], input: Data? = nil) throws -> String {
            let r = WorktreeGit.runData(options + args, cwd: node.path, timeout: 300, input: input, extraEnv: env)
            guard r.status == 0, readWarning(r.err) == nil, let value = String(data: r.out, encoding: .utf8) else {
                throw WorktreeCleanupError(message: gitMessage(r.err, or: tx("Could not save the snapshot.", "No se pudo guardar la instantánea.")))
            }
            return value.hasSuffix("\n") ? String(value.dropLast()) : value
        }

        // Resolve the real index before setting GIT_INDEX_FILE, including for linked worktrees.
        let location = WorktreeGit.readText(["rev-parse", "--path-format=absolute", "--git-path", "index"], cwd: node.path)
        guard location.status == 0, location.out.hasPrefix("/"), location.out.hasSuffix("\n") else {
            throw WorktreeCleanupError(message: gitMessage(location.err, or: tx("Could not locate the Git index.", "No se pudo localizar el índice de Git.")))
        }
        let original = String(location.out.dropLast())
        let unborn = isUnborn(node.head)
        var parents: [String] = []
        if unborn {
            let branch = try git(["symbolic-ref", "HEAD"])
            let missing = WorktreeGit.readText(["show-ref", "--exists", branch], cwd: node.path)
            guard missing.status == 2 else { throw WorktreeCleanupError(message: tx("Could not confirm that the branch is empty.", "No se pudo confirmar que la rama esté vacía.")) }
        } else {
            guard try git(["rev-parse", "--verify", "HEAD^{commit}"]) == node.head else {
                throw WorktreeCleanupError(message: tx("The copy changed since it was checked.", "La copia cambió desde que se revisó."))
            }
            parents = ["-p", node.head]
        }
        let indexBefore = fingerprint(original, hash: nil)
        let parent = (original as NSString).deletingLastPathComponent
        guard node.adminPath == nil || parent == node.adminPath else { throw snapshotChanged }
        let admin = verifiedRoot(parent, identity: node.adminInventory?.identity ?? WorktreeDirectoryID.read(parent))
        guard admin >= 0 else { throw snapshotChanged }
        defer { close(admin) }
        let source = openat(admin, "index", O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if source >= 0 {
            defer { close(source) }
            var st = stat()
            guard fstat(source, &st) == 0, st.st_mode & S_IFMT == S_IFREG,
                  fm.createFile(atPath: index.path, contents: nil) else { throw snapshotChanged }
            if let inventory = node.adminInventory {
                let birth = st.st_birthtimespec
                guard inventory.entries[Data("index".utf8)]?.version == fileVersion(st) + ":\(birth.tv_sec).\(birth.tv_nsec)" else {
                    throw snapshotChanged
                }
            }
            let input = FileHandle(fileDescriptor: source, closeOnDealloc: false)
            let output = try FileHandle(forWritingTo: index)
            var remaining = st.st_size
            while remaining > 0 {
                guard let data = try input.read(upToCount: min(65536, Int(remaining))), !data.isEmpty else { throw snapshotChanged }
                try output.write(contentsOf: data)
                remaining -= Int64(data.count)
            }
            try output.close()
        } else if !unborn || errno != ENOENT {
            throw WorktreeCleanupError(message: tx("Could not read the Git index.", "No se pudo leer el índice de Git."))
        }

        let staged = try git(["write-tree"])
        let copies = tmp.appendingPathComponent("blobs")
        try fm.createDirectory(at: copies, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let raw = try rawTree(node, copies: copies, objectEnv: objectEnv)
        _ = try git(["read-tree", "--empty"])
        _ = try git(["update-index", "-z", "--index-info"], input: raw.records)
        let tree = try git(["write-tree"])
        var stored = Data()
        for record in try git(["ls-tree", "-rz", tree]).split(separator: "\0") {
            guard let tab = record.firstIndex(of: "\t") else { throw snapshotChanged }
            let fields = record[..<tab].split(separator: " ")
            guard fields.count == 3 else { throw snapshotChanged }
            stored.append(contentsOf: (fields[0] + " " + fields[2] + record[tab...] + "\0").utf8)
        }
        guard stored == raw.records else { throw snapshotChanged }
        if staged != tree {
            let base = unborn ? try git(["mktree"], input: Data()) : try git(["rev-parse", node.head + "^{tree}"])
            if staged != base {
                let savedIndex = try git(["commit-tree", staged] + parents + ["-m", tx("Cala: index for ", "Cala: índice de ") + node.name])
                parents += ["-p", savedIndex]
            }
        }
        let sha = try git(["commit-tree", tree] + parents + ["-m", tx("Cala: work from \(node.name) before deletion", "Cala: trabajo de \(node.name) antes de eliminarlo")])
        guard fingerprint(original, hash: nil) == indexBefore else {
            throw WorktreeCleanupError(message: tx("The Git index changed while taking the snapshot.", "El índice de Git cambió durante la instantánea."))
        }
        let ref = "refs/cala-backups/work/" + refSafe(node.name) + "-" + sha.prefix(8)
        return SavedWork(raw: raw, index: original, indexState: indexBefore, ref: ref, commit: sha)
    }

    /// Everything that is not generated, with its fingerprint, and the orphan commits, of the node and every descendant.
    // MARK: Dependencies and caches

    private static func fileVersion(_ st: stat) -> String {
        let m = st.st_mtimespec, c = st.st_ctimespec
        return "\(st.st_dev):\(st.st_ino):\(st.st_mode):\(st.st_size):\(m.tv_sec).\(m.tv_nsec):\(c.tv_sec).\(c.tv_nsec)"
    }

    struct PinnedInventory: Equatable {
        fileprivate struct Entry: Equatable {
            let version: String
            let inode: ino_t
            let type: mode_t
            var linkTarget: Data? = nil
            var directoryID: WorktreeDirectoryID? = nil
            var isDirectory: Bool { directoryID != nil }
            var hardLinked = false
            var hasMetadata = false

            /// The same file after another of its names was removed: only its change time and link count moved.
            func isSameFile(as other: Self) -> Bool {
                func stable(_ version: String) -> [Substring] {
                    var fields = version.split(separator: ":", omittingEmptySubsequences: false)
                    if fields.count == 7 { fields.remove(at: 5) }   // See `fileVersion`: the change time.
                    return fields
                }
                return type == S_IFREG && other.type == type && inode == other.inode
                    && hasMetadata == other.hasMetadata && stable(version) == stable(other.version)
            }
        }

        fileprivate let root: String
        fileprivate let identity: WorktreeDirectoryID
        fileprivate let entries: [Data: Entry]
        let allocatedBytes: Int64
        fileprivate var previewLosses = Set<Data>()
        /// `GitFormat.indexMeaning` of the `index` in `entries`. Only for a copy's Git folder.
        fileprivate var indexMeaning: Data?
        var aggregateCount = 0

        func covers(_ current: Self) -> Bool {
            let ledger = CleanupFS.ledger.get()
            return identity == current.identity && current.entries.allSatisfy { path, entry in
                guard let approved = entries[path] else { return false }
                if let directory = entry.directoryID { return approved.directoryID == directory }
                return approved == entry || (approved.hardLinked && approved.isSameFile(as: entry)
                    && ledger?.removedName(device: identity.device, inode: entry.inode) == true)
            }
        }

        var fileCount: Int { entries.values.lazy.filter { !$0.isDirectory }.count }
        var metadataCount: Int { entries.values.lazy.filter { $0.hasMetadata || $0.hardLinked }.count }
        var holdsBareRepository: Bool { WorktreeCleanupCore.holdsBareRepository(files) }
        fileprivate var files: Set<Data> { Set(entries.compactMap { $0.value.isDirectory ? nil : $0.key }) }
    }

    static func pinnedInventory(_ dir: String, linkedWorktree: Bool = false,
                                isCancelled: () -> Bool = { false },
                                entryOwner: (String, uid_t) -> uid_t = { _, uid in uid },
                                onForeignOwner: ((uid_t) -> Void)? = nil) -> PinnedInventory? {
        CleanupTiming.measure("inventory pinning") {
            readPinnedInventory(dir, linkedWorktree: linkedWorktree, isCancelled: isCancelled,
                                entryOwner: entryOwner, onForeignOwner: onForeignOwner)
        }
    }

    private static func readPinnedInventory(_ dir: String, linkedWorktree: Bool,
                                           isCancelled: () -> Bool, preview: ScanFiles? = nil,
                                           entryOwner: (String, uid_t) -> uid_t = { _, uid in uid },
                                           onForeignOwner: ((uid_t) -> Void)? = nil) -> PinnedInventory? {
        guard !dir.split(separator: "/").contains(where: { CleanupFS.isRecoveryName(String($0)) }),
              let id = WorktreeDirectoryID.read(dir) else { return nil }
        let fd = verifiedRoot(dir, identity: id)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var root = stat()
        func owned(_ path: String, _ uid: uid_t) -> Bool {
            let owner = uid == geteuid() ? entryOwner(path, uid) : uid
            guard owner != geteuid() else { return true }
            onForeignOwner?(owner)
            return false
        }
        guard fstat(fd, &root) == 0, owned(dir, root.st_uid), CleanupFS.stillAtPath(fd, dir) else { return nil }
        var entries: [Data: PinnedInventory.Entry] = [:]
        var allocated: Int64 = 0
        var losses = Set<Data>(), aggregateCount = 0
        let listed = WorktreeFileNames(preview?.listed ?? []), ignoredNames = WorktreeFileNames(preview?.ignored ?? [])
        let ignoredFolders = WorktreeFileNames(preview?.directories ?? [])
        var countedHardLinks = Set<ino_t>()
        func visit(_ parent: Int32, _ prefix: String, _ expected: stat, aggregate: Data? = nil) -> Bool {
            if let aggregate {
                return bulkIgnored(parent, expected: expected, isCancelled: isCancelled) { name, st in
                    let rel = prefix + name
                    guard st.st_dev == id.device, owned(dir + "/" + rel, st.st_uid),
                          name.lowercased() != ".git", !CleanupFS.isRecoveryName(name) else { return false }
                    if st.st_mode & S_IFMT == S_IFREG && st.st_nlink == 1 {
                        let key = Data(rel.utf8)
                        guard losses.insert(key).inserted else { return false }
                        allocated += Int64(st.st_blocks) * 512
                        entries[key] = .init(version: "", inode: st.st_ino, type: S_IFREG)
                        return true
                    }
                    return inspect(parent, name, rel, aggregate)
                }
            }
            let listing = dup(parent)
            guard listing >= 0 else { return false }
            guard let directory = fdopendir(listing) else { close(listing); return false }
            defer { closedir(directory) }
            while !isCancelled() {
                errno = 0
                guard let item = readdir(directory) else {
                    var current = stat()
                    return errno == 0 && fstat(parent, &current) == 0 && fileVersion(current) == fileVersion(expected)
                }
                guard let name = withUnsafeBytes(of: item.pointee.d_name, {
                    String(validatingUTF8: $0.baseAddress!.assumingMemoryBound(to: CChar.self))
                }) else { return false }
                if name == "." || name == ".." { continue }
                guard inspect(parent, name, prefix + name, nil) else { return false }
            }
            return false
        }
        func inspect(_ parent: Int32, _ name: String, _ rel: String, _ aggregate: Data?) -> Bool {
            var st = stat()
            guard !CleanupFS.isRecoveryName(name),
                  fstatat(parent, name, &st, AT_SYMLINK_NOFOLLOW) == 0, st.st_dev == id.device, owned(dir + "/" + rel, st.st_uid),
                  (st.st_mode & S_IFMT != S_IFDIR || !isArchivesDirectory(dir + "/" + rel)),
                  name.lowercased() != ".git" || (linkedWorktree && rel == ".git" && st.st_mode & S_IFMT == S_IFREG)
            else { return false }
            let key = Data(rel.utf8)
            var entry = PinnedInventory.Entry(version: entryVersion(st), inode: st.st_ino, type: st.st_mode & S_IFMT)
            var group = aggregate
            if preview != nil {
                if st.st_mode & S_IFMT == S_IFDIR {
                    if ignoredFolders.contains(key) { group = key; aggregateCount += 1 }
                } else if group != nil || ignoredNames.contains(key) {
                    guard losses.insert(key).inserted else { return false }
                } else if rel != ".git" && !listed.contains(key) {
                    return false
                }
            }
            switch st.st_mode & S_IFMT {
            case S_IFDIR:
                let child = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
                guard child >= 0 else { return false }
                defer { close(child) }
                var opened = stat()
                guard fstat(child, &opened) == 0, sameMovedEntry(st, opened),
                      visit(child, rel + "/", st, aggregate: group) else { return false }
                entry.directoryID = WorktreeDirectoryID(st)
            case S_IFLNK:
                guard let target = readLink(at: parent, name: name) else { return false }
                entry.linkTarget = target
            case S_IFREG:
                if st.st_nlink == 1 || countedHardLinks.insert(st.st_ino).inserted {
                    allocated += Int64(st.st_blocks) * 512
                }
                entry.hardLinked = st.st_nlink > 1
                if linkedWorktree && rel != ".git" {
                    let file = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                    guard file >= 0 else { return false }
                    defer { close(file) }
                    var opened = stat()
                    guard fstat(file, &opened) == 0, CleanupFS.Identity(opened) == CleanupFS.Identity(st) else { return false }
                    let count = flistxattr(file, nil, 0, 0)
                    guard count >= 0 else { return false }
                    if count > 0 {
                        // macOS stamps even brand-new files with its own provenance flag.
                        var names = [CChar](repeating: 0, count: count)
                        guard flistxattr(file, &names, count, 0) == count else { return false }
                        entry.hasMetadata = names != Array("com.apple.provenance".utf8CString)
                    }
                }
            default: return false
            }
            var current = stat()
            guard fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  sameMovedEntry(current, st), fileVersion(current) == fileVersion(st),
                  entries.updateValue(entry, forKey: key) == nil else { return false }
            return true
        }
        guard visit(fd, "", root), !isCancelled(), CleanupFS.stillAtPath(fd, dir),
              WorktreeDirectoryID.read(dir) == id else { return nil }
        let m = root.st_mtimespec
        let version = "\(id.device):\(id.inode):\(id.birthSeconds):\(id.birthNanoseconds):\(root.st_mode):\(root.st_size):\(m.tv_sec).\(m.tv_nsec)"
        guard preview.map({ WorktreeFileNames(losses).containsAll($0.ignored) }) != false else { return nil }
        let inventory = PinnedInventory(root: version, identity: id, entries: entries, allocatedBytes: allocated,
                                        previewLosses: losses, aggregateCount: aggregateCount)
        // Git's list could not tell such files apart.
        guard !linkedWorktree || !WorktreeFileNames(inventory.files).ambiguous else { return nil }
        return inventory
    }

    private static func entryVersion(_ st: stat) -> String {
        let birth = st.st_birthtimespec
        return fileVersion(st) + ":\(birth.tv_sec).\(birth.tv_nsec)"
    }

    // Read metadata in directory batches. Only directories, links and exceptional
    // entries require individual descriptor checks. Never open a regular file here.
    /// Bulk metadata traversal, using one no-follow descriptor per directory.
    static func walkMetadata(_ root: String, isCancelled: () -> Bool,
                             _ visit: (String, Int32, stat?) -> Bool) -> Bool {
        let fd = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var rootInfo = stat()
        guard fstat(fd, &rootInfo) == 0, visit(root, FTS_D, rootInfo) else { return false }

        func scan(_ fd: Int32, _ path: String, _ info: stat) -> Bool {
            bulkIgnored(fd, expected: info, isCancelled: isCancelled) { name, entry in
                let childPath = path + "/" + name
                switch entry.st_mode & S_IFMT {
                case S_IFDIR:
                    guard visit(childPath, FTS_D, entry), entry.st_dev == rootInfo.st_dev else { return true }
                    let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard child >= 0 else { return false }
                    defer { close(child) }
                    var opened = stat()
                    return fstat(child, &opened) == 0 && opened.st_ino == entry.st_ino
                        && opened.st_dev == entry.st_dev && scan(child, childPath, opened)
                case S_IFREG: _ = visit(childPath, FTS_F, entry)
                case S_IFLNK: _ = visit(childPath, FTS_SL, entry)
                default: _ = visit(childPath, FTS_NS, nil)
                }
                return !isCancelled()
            }
        }
        return scan(fd, root, rootInfo)
    }

    private static func bulkIgnored(_ fd: Int32, expected: stat, isCancelled: () -> Bool,
                                    accept: (String, stat) -> Bool) -> Bool {
        var attrs = attrlist()
        attrs.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrs.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_NAME | ATTR_CMN_DEVID | ATTR_CMN_OBJTYPE)
        attrs.commonattr |= attrgroup_t(ATTR_CMN_CRTIME | ATTR_CMN_MODTIME | ATTR_CMN_CHGTIME)
        attrs.commonattr |= attrgroup_t(ATTR_CMN_OWNERID | ATTR_CMN_ACCESSMASK | ATTR_CMN_FILEID)
        attrs.fileattr = attrgroup_t(ATTR_FILE_LINKCOUNT | ATTR_FILE_ALLOCSIZE | ATTR_FILE_DATALENGTH)
        let capacity = 32 * 1024
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: capacity, alignment: 8)
        defer { buffer.deallocate() }
        while !isCancelled() {
            let count = getattrlistbulk(fd, &attrs, buffer.baseAddress, capacity, 0)
            if count == 0 {
                var current = stat()
                return fstat(fd, &current) == 0 && fileVersion(current) == fileVersion(expected)
            }
            guard count > 0 else { return false }
            var start = 0
            for _ in 0..<count {
                guard start <= capacity - 4 else { return false }
                let length = Int(buffer.loadUnaligned(fromByteOffset: start, as: UInt32.self))
                guard length >= 104, length <= capacity - start else { return false }
                // Darwin packs requested fields in attribute bit order, aligned to four bytes.
                let result = buffer.loadUnaligned(fromByteOffset: start + 4, as: attribute_set_t.self)
                guard result.commonattr == attrs.commonattr else { return false }
                let ref = buffer.loadUnaligned(fromByteOffset: start + 24, as: attrreference_t.self)
                let first = 24 + Int(ref.attr_dataoffset), last = first + Int(ref.attr_length) - 1
                guard first >= 104, last > first, last < length, buffer[start + last] == 0,
                      let name = String(bytes: buffer[(start + first)..<(start + last)], encoding: .utf8),
                      name != ".", name != "..", !name.utf8.contains(0), !name.contains("/") else { return false }
                var st = stat()
                st.st_dev = buffer.loadUnaligned(fromByteOffset: start + 32, as: dev_t.self)
                st.st_birthtimespec = buffer.loadUnaligned(fromByteOffset: start + 40, as: timespec.self)
                st.st_mtimespec = buffer.loadUnaligned(fromByteOffset: start + 56, as: timespec.self)
                st.st_ctimespec = buffer.loadUnaligned(fromByteOffset: start + 72, as: timespec.self)
                st.st_uid = buffer.loadUnaligned(fromByteOffset: start + 88, as: uid_t.self)
                st.st_mode = buffer.loadUnaligned(fromByteOffset: start + 92, as: mode_t.self)
                st.st_ino = buffer.loadUnaligned(fromByteOffset: start + 96, as: ino_t.self)
                if st.st_mode & S_IFMT == S_IFREG {
                    guard result.fileattr == attrs.fileattr, first >= 124 else { return false }
                    st.st_nlink = nlink_t(clamping: buffer.loadUnaligned(fromByteOffset: start + 104, as: UInt32.self))
                    st.st_blocks = buffer.loadUnaligned(fromByteOffset: start + 108, as: Int64.self) / 512
                    st.st_size = buffer.loadUnaligned(fromByteOffset: start + 116, as: off_t.self)
                }
                guard accept(name, st) else { return false }
                start += length
            }
        }
        return false
    }

    /// Git hashes the sorted names and versions as raw bytes.
    static func treeInventory(_ dir: String) -> String? { inspectInventory(dir)?.digest }

    private static func inspectInventory(_ dir: String, isCancelled: () -> Bool = { false }) -> (digest: String, inventory: PinnedInventory)? {
        guard let inventory = pinnedInventory(dir, isCancelled: isCancelled) else { return nil }
        var bytes = Data()
        for (path, entry) in inventory.entries.sorted(by: { $0.key.lexicographicallyPrecedes($1.key) }) {
            guard entry.linkTarget == nil else { return nil }
            bytes.append(path)
            bytes.append(0)
            bytes.append(contentsOf: entry.version.utf8)
            bytes.append(0)
        }
        let r = WorktreeGit.readText(["hash-object", "--no-filters", "--stdin"], cwd: "/", input: bytes)
        guard r.status == 0, !r.out.isEmpty else { return nil }
        return (r.out.trimmingCharacters(in: .newlines), inventory)
    }

    /// Permanent emptying requires proof of the contents, which a tracked manifest cannot provide.
    static func regenerableDirs(wt: String, ignored: [String], tracked: Set<String>, childRels: [String]) -> [WorktreeRegenerableDir] {
        []
    }

    private struct ProjectDependencyLayout {
        let directories: [String]
        let manifests: [String]
        var locks: [String] = []
    }

    private static let projectDependencyLayouts: [ProjectDependencyLayout] = [
        .init(directories: ["node_modules", ".next", ".nuxt", ".svelte-kit", ".turbo", ".turbo/cache", ".parcel-cache"],
              manifests: ["package.json"], locks: ["package-lock.json", "npm-shrinkwrap.json", "pnpm-lock.yaml", "yarn.lock", "bun.lock", "bun.lockb"]),
        .init(directories: ["Pods"], manifests: ["Podfile"], locks: ["Podfile.lock"]),
        .init(directories: [".venv", "venv"], manifests: ["pyproject.toml", "requirements.txt", "Pipfile"],
              locks: ["uv.lock", "poetry.lock", "Pipfile.lock", "requirements.txt"]),
        .init(directories: ["target"], manifests: ["Cargo.toml"], locks: ["Cargo.lock"]),
        .init(directories: ["build", ".dart_tool"], manifests: ["pubspec.yaml"], locks: ["pubspec.lock"]),
        .init(directories: [".build"], manifests: ["Package.swift"], locks: ["Package.resolved"]),
        .init(directories: ["build"], manifests: ["Package.swift"]),
        .init(directories: [".gradle", "build"], manifests: ["build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts"],
              locks: ["gradle.lockfile"]),
        .init(directories: ["vendor/bundle"], manifests: ["Gemfile"], locks: ["Gemfile.lock"]),
    ]

    static func isTurboOutput(_ relative: String) -> Bool {
        guard let slash = relative.firstIndex(of: "/") else { return relative.hasPrefix("turbo-") && relative.hasSuffix(".log") }
        return generatedPairs.contains { $0.0 == ".turbo" && $0.1 == relative[..<slash] }
    }

    private static func holdsOnlyTurboOutput(_ path: String) -> Bool {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return false }
        return names.allSatisfy { name in
            let child = path + "/" + name
            if isRealDirectory(child) { return isTurboOutput(name + "/") }
            return isRegularFile(child) && isTurboOutput(name)
        }
    }

    private static func requirementsArePinned(_ text: String) -> Bool {
        let exact = #"^[A-Za-z0-9][A-Za-z0-9._-]*(?:\[[A-Za-z0-9._, -]+\])?\s*==\s*v?[0-9][A-Za-z0-9._+!-]*(?:\s*;[^#]+)?$"#
        let lines = text.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let requirement = line.prefix { $0 != "#" }.trimmingCharacters(in: .whitespaces)
            return requirement.isEmpty ? nil : requirement
        }
        return !lines.isEmpty && lines.allSatisfy { $0.range(of: exact, options: .regularExpression) != nil }
    }

    private static let nodeLocks = projectDependencyLayouts[0].locks
    private static let workspaceMarkers = ["package.json", "pnpm-workspace.yaml"] + nodeLocks

    private static func workspacePatterns(_ manifest: [String: Any]) -> [String] {
        (manifest["workspaces"] as? [String])
            ?? (manifest["workspaces"] as? [String: Any])?["packages"] as? [String] ?? []
    }

    private static func jsonObject(_ text: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
    }

    // pnpm writes a top-level packages sequence and a two-space-indented importers map.
    private static func yamlBlock(_ key: String, in text: String) -> [Substring] {
        guard let start = text.split(whereSeparator: \.isNewline).firstIndex(where: {
            $0.trimmingCharacters(in: .whitespaces) == key + ":" && $0.first != " "
        }) else { return [] }
        let lines = text.split(whereSeparator: \.isNewline)
        return Array(lines.dropFirst(start + 1).prefix { $0.first == " " || $0.first == "#" })
    }

    private static func yamlValue(_ raw: String) -> String {
        let value = raw.trimmingCharacters(in: .whitespaces)
        if value.hasPrefix("'"), value.hasSuffix("'") { return String(value.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'") }
        if value.hasPrefix("\""), value.hasSuffix("\"") { return String(value.dropFirst().dropLast()) }
        return value
    }

    private static func workspaceMatches(_ relative: String, patterns: [String]) -> Bool {
        var included = false
        for raw in patterns {
            let exclude = raw.hasPrefix("!")
            var pattern = exclude ? String(raw.dropFirst()) : raw
            if pattern.hasPrefix("./") { pattern.removeFirst(2) }
            while pattern.last == "/" { pattern.removeLast() }
            guard !pattern.isEmpty else { continue }
            let parts = pattern.split(separator: "/")
            let path = relative.split(separator: "/")
            func matches(_ p: Int, _ i: Int) -> Bool {
                guard p < parts.count else { return i == path.count }
                if parts[p] == "**" { return (i...path.count).contains { matches(p + 1, $0) } }
                if i == path.count { return false }
                let component = String(parts[p])
                if let open = component.firstIndex(of: "{"), let close = component[open...].firstIndex(of: "}") {
                    return component[component.index(after: open)..<close].split(separator: ",").contains {
                        let alternative = String(component[..<open]) + $0 + component[component.index(after: close)...]
                        return fnmatch(alternative, String(path[i]), FNM_PERIOD) == 0 && matches(p + 1, i + 1)
                    }
                }
                return fnmatch(component, String(path[i]), FNM_PERIOD) == 0 && matches(p + 1, i + 1)
            }
            if matches(0, 0) { included = !exclude }
        }
        return included
    }

    private static func workspaceCovers(_ member: String, manifest: [String: Any], pnpm: String?,
                                        lockName: String, lock: String) -> Bool {
        switch lockName {
        case "pnpm-lock.yaml":
            guard let pnpm else { return false }
            let patterns = yamlBlock("packages", in: pnpm).compactMap { line -> String? in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard trimmed.hasPrefix("- ") else { return nil }
                return yamlValue(String(trimmed.dropFirst(2)))
            }
            return workspaceMatches(member, patterns: patterns) && yamlBlock("importers", in: lock).contains {
                guard $0.prefix(while: { $0 == " " }).count == 2,
                      let entry = $0.firstIndex(of: ":") else { return false }
                return yamlValue(String($0[..<entry])) == member
            }
        case "package-lock.json", "npm-shrinkwrap.json":
            guard workspaceMatches(member, patterns: workspacePatterns(manifest)),
                  let packages = jsonObject(lock)?["packages"] as? [String: Any] else { return false }
            return packages[member] is [String: Any]
        case "yarn.lock":
            guard workspaceMatches(member, patterns: workspacePatterns(manifest)) else { return false }
            // Yarn Classic does not record local workspaces in the lock. Berry does.
            if lock.split(whereSeparator: \.isNewline).prefix(4).contains("# yarn lockfile v1") { return true }
            return lock.split(whereSeparator: \.isNewline).contains {
                !$0.hasPrefix(" ") && ($0.hasSuffix("@workspace:" + member + "\":") || $0.hasSuffix("@workspace:" + member + ":"))
            }
        case "bun.lock":
            guard workspaceMatches(member, patterns: workspacePatterns(manifest)) else { return false }
            // Bun's text lock is JSON with comments and trailing commas. Preserve quoted strings.
            let tokens = #/"(?:[^"\\]|\\.)*"|//[^\r\n]*|/\*[\s\S]*?\*/|,(?=\s*[}\]])/#
            let json = lock.replacing(tokens) { match in match.output.hasPrefix("\"") ? String(match.output) : "" }
            return (jsonObject(json)?["workspaces"] as? [String: Any])?[member] is [String: Any]
        case "bun.lockb":
            // The legacy binary lock uses the root manifest for workspace membership.
            return lock.hasPrefix("#!/usr/bin/env bun\nbun-lockfile-format-v0\n")
                && workspaceMatches(member, patterns: workspacePatterns(manifest))
        default:
            return false
        }
    }

    // Recheck the inputs to the project decision without running Git once for
    // each generated file. pyvenv.cfg is part of the sealed inventory itself.
    static func projectPermission(wt: String, path: String) -> [String: CleanupFS.Identity]? {
        let git = wt + "/.git"
        guard owned(wt), owned(git), let rel = relative(path, to: wt), realDirectoryChain(wt: wt, rel: rel),
              !pathExists(git + "/index.lock"), errno == ENOENT else { return nil }
        if path.hasSuffix("/.turbo"), !holdsOnlyTurboOutput(path) { return nil }
        let parent = (path as NSString).deletingLastPathComponent
        var inputs = Set<String>()
        var checksWorkspace = false
        for layout in projectDependencyLayouts {
            for directory in layout.directories where rel == directory || rel.hasSuffix("/" + directory) {
                // Multi-component layouts such as vendor/bundle are described
                // by markers beside vendor, not inside it.
                let base = String(path.dropLast(directory.count))
                inputs.formUnion((layout.manifests + layout.locks).map { base + $0 })
                if layout.manifests == ["package.json"] { checksWorkspace = true }
            }
        }
        inputs.formUnion([git + "/index", git + "/HEAD", git + "/config", git + "/info/exclude", git + "/packed-refs"])
        if let head = regularText(git + "/HEAD", limit: 65536), head.hasPrefix("ref: refs/heads/") {
            let branch = String(head.dropFirst(5)).trimmingCharacters(in: .newlines)
            guard !branch.split(separator: "/").contains("..") else { return nil }
            inputs.insert(git + "/" + branch)
        }
        var current = parent
        while true {
            inputs.insert(current + "/.gitignore")
            if checksWorkspace { inputs.formUnion(workspaceMarkers.map { current + "/" + $0 }) }
            if current == wt { break }
            guard current.hasPrefix(wt + "/") else { return nil }
            current = (current as NSString).deletingLastPathComponent
        }
        var result = [String: CleanupFS.Identity]()
        for file in inputs {
            guard let id = CleanupFS.Identity.read(file) else {
                if errno == ENOENT { continue }
                return nil
            }
            guard id.type == S_IFREG else { return nil }
            result[file] = id
        }
        guard result[git + "/index"] != nil, result[git + "/HEAD"] != nil else { return nil }
        return result
    }

    /// External ignore rules can change without changing any project file.
    static func isIgnored(wt: String, path: String) -> Bool {
        guard let rel = relative(path, to: wt) else { return false }
        let input = Data((rel + "/\0").utf8)
        let result = WorktreeGit.readData(["check-ignore", "-z", "--stdin"], cwd: wt, input: input)
        return result.status == 0 && result.err.isEmpty && result.out == input
    }

    /// Classifies folders for verified deletion, only in the main checkout.
    static func regenerableDirs(wt: String, only target: String? = nil, pinInventory: Bool = true, isCancelled: () -> Bool,
                                entryOwner: (String, uid_t) -> uid_t = { _, uid in uid }) -> [WorktreeRegenerableDir] {
        dependencyFolders(wt: wt, only: target, pinInventory: pinInventory, previewingLinkedCopy: false,
                          isCancelled: isCancelled, entryOwner: entryOwner)
    }

    /// A linked copy can describe what rebuilds without offering those folders for emptying.
    private static func verifyRebuildFolders(_ node: inout WorktreeNode, ignored: Set<Data>, isCancelled: () -> Bool) {
        guard !ignored.isEmpty, node.cleanupClassification, node.ownershipVerified, node.children.isEmpty else { return }
        let verified = dependencyFolders(wt: node.path, only: nil, pinInventory: false, previewingLinkedCopy: true,
                                         isCancelled: isCancelled).filter(\.verifiedLock).map { folder in
            var folder = folder
            folder.previewAllocatedBytes = rebuildFolderSize(folder, isCancelled: isCancelled)
            return folder
        }
        if node.regenerable != verified { node.regenerable = verified }
    }

    private static func rebuildFolderSize(_ folder: WorktreeRegenerableDir, isCancelled: () -> Bool) -> Int64? {
        guard let identity = folder.identity, WorktreeDirectoryID.read(folder.path) == identity else { return nil }
        var bytes: Int64 = 0
        var links = Set<ino_t>()
        var complete = true
        let walked = walkMetadata(folder.path, isCancelled: { !complete || isCancelled() }) { _, kind, info in
            guard let info, info.st_dev == identity.device else {
                complete = false
                return false
            }
            if kind == FTS_F, info.st_nlink == 1 || links.insert(info.st_ino).inserted {
                bytes += Int64(info.st_blocks) * 512
            }
            return kind == FTS_D
        }
        guard walked, complete, !isCancelled(), WorktreeDirectoryID.read(folder.path) == identity else { return nil }
        return bytes
    }

    private static func dependencyFolders(wt: String, only target: String?, pinInventory: Bool,
                                          previewingLinkedCopy: Bool, isCancelled: () -> Bool,
                                          entryOwner: (String, uid_t) -> uid_t = { _, uid in uid }) -> [WorktreeRegenerableDir] {
        guard !isCancelled(), !overlapsArchives(wt), owned(wt),
              owned(wt + "/.git", directory: !previewingLinkedCopy), realPath(wt) == wt else { return [] }
        let top = WorktreeGit.readText(["rev-parse", "--show-toplevel"], cwd: wt)
        guard top.status == 0, top.out == wt + "\n", !isCancelled() else { return [] }
        let list = WorktreeGit.readText(["worktree", "list", "--porcelain", "-z"], cwd: wt)
        let worktrees = RepoContext.parseList(list.out, nulSeparated: true)
        guard list.status == 0, let main = worktrees.first, !main.bare, !isCancelled() else { return [] }
        if previewingLinkedCopy {
            guard worktrees.dropFirst().contains(where: { $0.path == wt && !$0.bare && $0.prunable == nil }) else { return [] }
        } else {
            guard main.path == wt else { return [] }
        }
        let otherCopies = worktrees.dropFirst().filter { $0.path != wt }

        let index = WorktreeGit.readData(["ls-files", "--stage", "-z"], cwd: wt)
        guard index.status == 0, let records = String(data: index.out, encoding: .utf8), !isCancelled() else { return [] }
        let manifestNames = Set(projectDependencyLayouts.flatMap { $0.manifests + $0.locks } + workspaceMarkers)
        var tracked = Set<String>(), trackedParents = Set<String>()
        var blobs: [String: (hash: String, executable: Bool)] = [:]
        for record in records.split(separator: "\0") {
            guard !isCancelled(), let tab = record.firstIndex(of: "\t") else { return [] }
            let path = String(record[record.index(after: tab)...])
            tracked.insert(path)
            for separator in path.indices where path[separator] == "/" {
                trackedParents.insert(String(path[..<separator]).lowercased())
            }
            guard manifestNames.contains((path as NSString).lastPathComponent) else { continue }
            let fields = record[..<tab].split(separator: " ")
            if fields.count == 3, fields[2] == "0", fields[0] == "100644" || fields[0] == "100755" {
                blobs[path] = (String(fields[1]), fields[0] == "100755")
            }
        }

        let committed = WorktreeGit.readData(["ls-tree", "-r", "-z", "--full-tree", "HEAD"], cwd: wt)
        guard committed.status == 0, let committedRecords = String(data: committed.out, encoding: .utf8), !isCancelled() else { return [] }
        var headBlobs: [String: (hash: String, executable: Bool)] = [:]
        for record in committedRecords.split(separator: "\0") {
            guard !isCancelled(), let tab = record.firstIndex(of: "\t") else { return [] }
            let path = String(record[record.index(after: tab)...])
            guard manifestNames.contains((path as NSString).lastPathComponent) else { continue }
            let fields = record[..<tab].split(separator: " ")
            if fields.count == 3, fields[1] == "blob", fields[0] == "100644" || fields[0] == "100755" {
                headBlobs[path] = (String(fields[2]), fields[0] == "100755")
            }
        }

        var markerText: [String: String] = [:]
        var attemptedMarkers = Set<String>()
        func readMarker(_ marker: String) -> String? {
            if attemptedMarkers.insert(marker).inserted {
                if marker.hasSuffix("/bun.lockb") || marker == "bun.lockb" {
                    let fd = open(wt + "/" + marker, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
                    if fd >= 0 {
                        defer { close(fd) }
                        var st = stat()
                        if fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG {
                            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
                            if let header = try? handle.read(upToCount: 48) { markerText[marker] = String(decoding: header, as: UTF8.self) }
                        }
                    }
                } else {
                    markerText[marker] = regularText(wt + "/" + marker, limit: 32 * 1024 * 1024)
                }
            }
            return markerText[marker]
        }
        func workspaceInputs(for member: String) -> [String]? {
            var root = (member as NSString).deletingLastPathComponent
            while !member.isEmpty {
                let prefix = root.isEmpty ? "" : root + "/"
                let manifestPath = prefix + "package.json"
                let pnpmPath = prefix + "pnpm-workspace.yaml"
                let relevant = nodeLocks.filter { blobs[prefix + $0] != nil && headBlobs[prefix + $0] != nil }
                if !relevant.isEmpty, let text = readMarker(manifestPath), let manifest = jsonObject(text) {
                    let path = String(member.dropFirst(prefix.count))
                    let manager = (manifest["packageManager"] as? String)?.components(separatedBy: "@").first
                    for name in relevant {
                        let kind = name.hasPrefix("pnpm") ? "pnpm" : name.hasPrefix("yarn") ? "yarn" : name.hasPrefix("bun") ? "bun" : "npm"
                        guard manager == nil || manager == kind, let lock = readMarker(prefix + name),
                              workspaceCovers(path, manifest: manifest, pnpm: kind == "pnpm" ? readMarker(pnpmPath) : nil,
                                              lockName: name, lock: lock) else { continue }
                        return [manifestPath, prefix + name] + (kind == "pnpm" ? [pnpmPath] : [])
                    }
                    // A declared nested workspace owns its members and cannot borrow an outer lock.
                    if pathExists(wt + "/" + pnpmPath) || !workspacePatterns(manifest).isEmpty { return nil }
                }
                if root.isEmpty { break }
                root = (root as NSString).deletingLastPathComponent
            }
            return nil
        }

        // A shared directory (e.g. build/) is recommended only if each applicable
        // layout has its own clean, committed lock. Keep each lock with its markers.
        struct Candidate {
            let markers: Set<String>
            let locked: Bool
        }
        var candidates: [String: [Candidate]] = [:]
        for layout in projectDependencyLayouts {
            for manifest in blobs.keys where layout.manifests.contains((manifest as NSString).lastPathComponent) {
                guard !isCancelled() else { return [] }
                let parent = (manifest as NSString).deletingLastPathComponent
                let prefix = parent.isEmpty ? "" : parent + "/"
                guard projectDependencyParent(parent, in: wt) else { continue }
                let locks = layout.locks.map { prefix + $0 }
                let expected = layout.manifests.map { prefix + $0 } + locks
                var markers = expected.filter { pathExists(wt + "/" + $0) }
                guard markers.contains(manifest) else { continue }
                let missing = expected.contains { (headBlobs[$0] != nil || tracked.contains($0)) && !markers.contains($0) }
                var hasLock = !missing && locks.contains { lock in
                    guard headBlobs[lock] != nil, blobs[lock] != nil else { return false }
                    return (lock as NSString).lastPathComponent != "requirements.txt"
                        || readMarker(lock).map(requirementsArePinned) == true
                }
                if !missing && !hasLock && layout.manifests == ["package.json"], let inherited = workspaceInputs(for: parent) {
                    markers += inherited
                    hasLock = true
                }
                guard markers.allSatisfy({ marker in
                    var info = stat()
                    return !marker.contains("\n") && lstat(wt + "/" + marker, &info) == 0
                        && (info.st_mode & S_IFMT) == S_IFREG
                }) else { continue }
                for directory in layout.directories {
                    let rel = prefix + directory
                    let path = wt + "/" + rel
                    guard target == nil || target == path,
                          !trackedParents.contains(rel.lowercased()), !tracked.contains(rel),
                          !otherCopies.contains(where: { $0.path == path || relative(path, to: $0.path) != nil || relative($0.path, to: path) != nil }),
                          realDirectoryChain(wt: wt, rel: rel), !overlapsArchives(path) else { continue }
                    if directory == ".venv" || directory == "venv", !isRegularFile(path + "/pyvenv.cfg") { continue }
                    candidates[rel, default: []].append(Candidate(markers: Set(markers), locked: hasLock))
                }
            }
        }
        // A Python environment identifies itself even in a project with no Python manifest.
        // It remains review-only and goes through the same Git, symlink and inventory checks.
        for rel in [".venv", "venv"] where candidates[rel] == nil {
            let path = wt + "/" + rel
            guard target == nil || target == path, !trackedParents.contains(rel), !tracked.contains(rel),
                  realDirectoryChain(wt: wt, rel: rel), isRegularFile(path + "/pyvenv.cfg"),
                  !otherCopies.contains(where: { $0.path == path || relative($0.path, to: path) != nil }) else { continue }
            candidates[rel] = [Candidate(markers: [], locked: false)]
        }
        guard !candidates.isEmpty, !isCancelled() else { return [] }
        let ignored = WorktreeGit.readText(["check-ignore", "-z", "--stdin"], cwd: wt,
                                      input: Data(candidates.keys.flatMap { ($0 + "/\0").utf8 }))
        guard ignored.status == 0, ignored.err.isEmpty, !isCancelled() else { return [] }
        let ignoredPaths = ignored.out.split(separator: "\0").map { String($0.dropLast()) }.sorted()
        let markers = Set(ignoredPaths.flatMap { candidates[$0] ?? [] }.flatMap(\.markers))
        let hashes = worktreeHashes(wt: wt, head: blobs.values.first?.hash ?? "", paths: markers.sorted())
        let clean = markers.filter { marker in
            var info = stat()
            guard let head = headBlobs[marker], let index = blobs[marker], head == index,
                  lstat(wt + "/" + marker, &info) == 0 else { return false }
            return hashes[marker] == index.hash && index.executable == ((info.st_mode & S_IXUSR) != 0)
        }

        var result: [WorktreeRegenerableDir] = []
        for rel in ignoredPaths {
            guard !isCancelled() else { return [] }
            let path = wt + "/" + rel
            guard let layouts = candidates[rel] else { continue }
            let markers = Set(layouts.flatMap(\.markers))
            guard markers.allSatisfy({ hashes[$0] != nil }),
                  !result.contains(where: { relative(path, to: $0.path) != nil }),
                  let identity = WorktreeDirectoryID.read(path) else { continue }
            let inventory = pinInventory ? pinnedInventory(path, isCancelled: isCancelled, entryOwner: entryOwner) : nil
            guard !pinInventory || inventory?.holdsBareRepository == false,
                  realDirectoryChain(wt: wt, rel: rel), WorktreeDirectoryID.read(path) == identity else { continue }
            let state = markers.sorted().map { marker in
                marker + "\0" + fingerprint(wt + "/" + marker, hash: hashes[marker])
            }.joined(separator: "\0")
            let verified = layouts.allSatisfy { $0.locked && $0.markers.isSubset(of: clean) }
            let permission = previewingLinkedCopy ? nil : projectPermission(wt: wt, path: path)
            guard previewingLinkedCopy ? verified : permission != nil else { continue }
            result.append(.init(path: path, kind: (rel as NSString).lastPathComponent, inventory: state,
                                verifiedLock: verified, identity: identity, pinnedInventory: inventory, projectPermission: permission))
        }
        return isCancelled() ? [] : result
    }

    private static func projectDependencyParent(_ relative: String, in root: String) -> Bool {
        var path = root
        for component in relative.split(separator: "/") {
            path += "/" + component
            guard isRealDirectory(path), !pathExists(path + "/.git") else { return false }
        }
        return true
    }

    /// Every folder from the worktree down to `rel` is a real folder, not a symlink.
    static func realDirectoryChain(wt: String, rel: String) -> Bool {
        var p = wt
        for c in rel.split(separator: "/") {
            guard c != "..", c != "." else { return false }
            p += "/" + c
            guard isRealDirectory(p) else { return false }
        }
        return !rel.isEmpty
    }

    /// Folder for emptying inside a worktree's own git folder (`<common>/worktrees/<id>/cala-emptying`): on the same
    /// disk as the main repository, outside every worktree. nil when it cannot be found.
    static let stagingName = "cala-emptying"
    static func stagingRoot(worktree: String) -> String? {
        let r = WorktreeGit.readText(["rev-parse", "--path-format=absolute", "--git-dir"], cwd: worktree, timeout: 30)
        guard r.status == 0, r.out.hasPrefix("/"), r.out.hasSuffix("\n") else { return nil }
        let dir = String(r.out.dropLast())
        guard isRealDirectory(dir) else { return nil }
        return dir + "/" + stagingName
    }

    private struct StagingRecord: Codable {
        let identity: WorktreeDirectoryID
        let original: String
        let inventory: String?
    }

    private static func registration(_ name: String) -> String { "com.cala.emptying." + name }

    /// The private staging directory may predate Cala. Only UUID entries registered on this particular
    /// directory are reported for manual inspection. Scanning never finishes an interrupted cleanup.
    private static func pendingStaging(commonDir: String) -> [String] {
        let base = commonDir + "/worktrees"
        let linked = isRealDirectory(base) ? (try? FileManager.default.contentsOfDirectory(atPath: base)) ?? [] : []
        var left: [String] = []
        for components in [[]] + linked.map({ ["worktrees", $0] }) {
            let parts = components + [stagingName]
            let root = ([commonDir] + parts).joined(separator: "/")
            let fd = openNoFollow(commonDir, parts[...])
            guard fd >= 0 else { continue }
            defer { close(fd) }
            for name in (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? [] where UUID(uuidString: name) != nil {
                let key = registration(name)
                var bytes = [UInt8](repeating: 0, count: 8192)
                let length = fgetxattr(fd, key, &bytes, bytes.count, 0, 0)
                guard length > 0, (try? JSONDecoder().decode(StagingRecord.self, from: Data(bytes[..<length]))) != nil else { continue }
                left.append(root + "/" + name)
            }
        }
        return left
    }

    /// Hook for tests: runs right before each folder is emptied, after the last check.
    static var beforeEmptyHook: ((String) -> Void)?

    /// A registered folder awaiting its final inventory check.
    enum Staged {
        /// Renamed into the staging folder under this name.
        case moved(stagingRoot: String, name: String, identity: WorktreeDirectoryID)
    }

    /// Move aside before inspecting the contents again. If staging is unavailable, leave the directory intact.
    static func stage(_ dir: WorktreeRegenerableDir, worktree: String, stagingRoot: String?) -> Result<Staged, WorktreeCleanupError> {
        let changed = WorktreeCleanupError(message: "the folder changed since it was checked")
        guard let rel = relative(dir.path, to: worktree), realDirectoryChain(wt: worktree, rel: rel) else { return .failure(changed) }
        let comps = rel.split(separator: "/").map(String.init)
        guard let name = comps.last else { return .failure(changed) }
        let parent = openNoFollow(worktree, comps.dropLast())
        guard parent >= 0 else { return .failure(changed) }
        defer { close(parent) }
        var st = stat(), parentInfo = stat()
        guard let expected = dir.identity, fstatat(parent, name, &st, AT_SYMLINK_NOFOLLOW) == 0, WorktreeDirectoryID(st) == expected,
              fstat(parent, &parentInfo) == 0, st.st_dev == parentInfo.st_dev else { return .failure(changed) }
        guard !overlapsArchives(dir.path), let inventory = dir.inventory else { return .failure(changed) }
        if let stagingRoot {
            _ = mkdir(stagingRoot, 0o700)
            let target = open(stagingRoot, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            if target >= 0 {
                defer { close(target) }
                guard flock(target, LOCK_EX | LOCK_NB) == 0 else { return .failure(changed) }
                let staged = UUID().uuidString
                let key = registration(staged)
                guard let record = try? JSONEncoder().encode(StagingRecord(identity: expected, original: dir.path, inventory: inventory)),
                      record.withUnsafeBytes({ fsetxattr(target, key, $0.baseAddress, $0.count, 0, XATTR_CREATE) }) == 0
                else { return .failure(.init(message: tx("Could not register the folder for cleanup.", "No se pudo registrar la carpeta para el vaciado."))) }
                if renameatx_np(parent, name, target, staged, UInt32(RENAME_EXCL)) == 0 {
                    guard fstatat(target, staged, &st, AT_SYMLINK_NOFOLLOW) == 0, WorktreeDirectoryID(st) == expected,
                          treeInventory(stagingRoot + "/" + staged) == inventory else {
                        if renameatx_np(target, staged, parent, name, UInt32(RENAME_EXCL)) != 0 {
                            return .failure(.init(message: tx("The folder changed. It was kept at ", "La carpeta cambió. Se conservó en ") + stagingRoot + "/" + staged))
                        }
                        _ = fremovexattr(target, key, 0)
                        return .failure(changed)
                    }
                    return .success(.moved(stagingRoot: stagingRoot, name: staged, identity: expected))
                }
                _ = fremovexattr(target, key, 0)
            }
        }
        return .failure(.init(message: tx("Could not set aside the folder to check its contents.", "No se pudo apartar la carpeta para comprobar su contenido.")))
    }

    private static func finishRegistered(root: String, fd: Int32, name: String, record: StagingRecord) -> String? {
        let path = root + "/" + name
        guard !overlapsArchives(record.original), WorktreeDirectoryID.read(path) == record.identity else {
            return "the folder changed since it was checked"
        }
        guard let inventory = record.inventory, let checked = inspectInventory(path), checked.digest == inventory else {
            let original = URL(fileURLWithPath: record.original)
            let parts = original.deletingLastPathComponent().path.split(separator: "/").map(String.init)
            let parent = openNoFollow("/", parts[...])
            defer { if parent >= 0 { close(parent) } }
            if parent >= 0, renameatx_np(fd, name, parent, original.lastPathComponent, UInt32(RENAME_EXCL)) == 0 {
                _ = fremovexattr(fd, registration(name), 0)
                return "the folder changed since it was checked"
            }
            return tx("The folder changed. It was kept at ", "La carpeta cambió. Se conservó en ") + path
        }
        if let error = removeTree(at: fd, name, expected: record.identity, pinned: checked.inventory, path: path) { return error }
        _ = fremovexattr(fd, registration(name), 0)
        return nil
    }

    static func finish(_ staged: Staged) -> String? {
        switch staged {
        case .moved(let root, let name, let expected):
            let fd = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else { return errnoText() }
            defer { close(fd) }
            var bytes = [UInt8](repeating: 0, count: 8192)
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return errnoText() }
            let length = fgetxattr(fd, registration(name), &bytes, bytes.count, 0, 0)
            guard length > 0, let record = try? JSONDecoder().decode(StagingRecord.self, from: Data(bytes[..<length])),
                  record.identity == expected else { return "the folder changed since it was checked" }
            return finishRegistered(root: root, fd: fd, name: name, record: record)
        }
    }

    /// Deletes one regenerable folder now (both steps). Never runs an install.
    static func discard(_ dir: WorktreeRegenerableDir, worktree: String, stagingRoot: String?) -> String? {
        switch stage(dir, worktree: worktree, stagingRoot: stagingRoot) {
        case .failure(let e): return e.message
        case .success(let staged): return finish(staged)
        }
    }

    /// Stage the approved folders before deleting any of them. Report failures by original path.
    @discardableResult
    static func discardAll(_ dirs: [WorktreeRegenerableDir], worktree: String,
                           stagingRoot: String?) -> [String: String] {
        var staged: [(String, Staged)] = [], problems: [String: String] = [:]
        for dir in dirs {
            beforeEmptyHook?(dir.path)
            switch stage(dir, worktree: worktree, stagingRoot: stagingRoot) {
            case .failure(let e): problems[dir.path] = e.message
            case .success(let s): staged.append((dir.path, s))
            }
        }
        for (path, s) in staged {
            if let e = finish(s) {
                problems[path] = e
            }
        }
        return problems
    }

    /// Empties the dependency and cache folders of the node and its inner worktrees, after checking that group again:
    /// same HEAD, branch and inner worktrees, nothing locked, in use, with another project inside or unreadable, and
    /// each folder still found by the same rules. Every folder is taken out of the copy before any is deleted. The
    /// worktrees, their code and their changes stay. Returns the folders emptied and what stopped the rest.
    static func emptyRegenerable(_ node: WorktreeNode, repoRoot: String, busyDirs: [String]?) -> (emptied: [String], problems: [String]) {
        guard let busyDirs else { return ([], [node.name + ": could not check which folders are in use"]) }
        let fresh = scan(repoRoot: repoRoot, busyDirs: busyDirs, only: node.path)
        if let e = fresh.error { return ([], [node.name + ": " + e]) }
        guard let current = find(realPath(node.path), in: fresh.roots) else {
            return ([], [node.name + ": not in the worktree list anymore; scan again"])
        }
        let changed = node.name + ": the worktree changed since it was checked; scan again"
        guard current.identity != nil, current.identity == node.identity, current.head == node.head, current.branch == node.branch,
              Set(descendants(current).map(\.path)) == Set(descendants(node).map { realPath($0.path) }) else { return ([], [changed]) }
        for v in [node.groupVerdict, current.groupVerdict] where !v.allowsEmptying {
            return ([], [node.name + ": " + (removalBlocker(v) ?? "cannot be emptied")])
        }
        let group = [current] + descendants(current)
        let now = Dictionary(group.flatMap(\.regenerable).map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        var problems: [String] = []
        // Every planned folder is checked against the fresh scan before anything moves.
        var byOwner: [String: [WorktreeRegenerableDir]] = [:]
        for planned in ([node] + descendants(node)).flatMap(\.regenerable) {
            let rel = (planned.path as NSString).lastPathComponent
            guard let dir = now[realPath(planned.path)] ?? now[planned.path], dir == planned,
                  let owner = group.filter({ dir.path.hasPrefix($0.path + "/") }).max(by: { $0.path.count < $1.path.count }) else {
                problems.append(node.name + ": " + rel + ": the folder changed since it was checked"); continue
            }
            byOwner[owner.path, default: []].append(dir)
        }
        var staged: [(String, Staged)] = []
        for (owner, dirs) in byOwner.sorted(by: { $0.key < $1.key }) {
            let root = stagingRoot(worktree: owner)
            for dir in dirs {
                beforeEmptyHook?(dir.path)
                switch stage(dir, worktree: owner, stagingRoot: root) {
                case .failure(let e): problems.append(node.name + ": " + (dir.path as NSString).lastPathComponent + ": " + e.message)
                case .success(let s): staged.append((dir.path, s))
                }
            }
        }
        var emptied: [String] = []
        for (path, s) in staged {
            if let e = finish(s) { problems.append(node.name + ": " + (path as NSString).lastPathComponent + ": " + e) }
            else { emptied.append(path) }
        }
        return (emptied, problems)
    }

    /// Opens `base` and then each of `components`, never following a symlink. -1 when one is missing or a symlink.
    static func openNoFollow(_ base: String, _ components: ArraySlice<String>) -> Int32 {
        let baseFD = open(base, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard baseFD >= 0 else { return -1 }
        return descend(baseFD, components)
    }

    /// Consumes the supplied descriptor, including on failure.
    private static func descend(_ start: Int32, _ components: ArraySlice<String>) -> Int32 {
        var fd = start
        for c in components where fd >= 0 {
            guard c != ".", c != "..", !c.contains("/") else { close(fd); errno = EINVAL; return -1 }
            let next = openat(fd, c, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            close(fd)
            fd = next
        }
        return fd
    }

    /// Read the link's raw payload, including dangling or non-UTF-8 targets.
    private static func readLink(at parent: Int32, name: String) -> Data? {
        var bytes = [UInt8](repeating: 0, count: Int(PATH_MAX))
        let count = readlinkat(parent, name, &bytes, bytes.count)
        guard count > 0, count < bytes.count else { return nil }
        return Data(bytes[..<count])
    }

    /// Verify the complete offer first, then check each name again through its open parent.
    /// Leave the Git marker until last so a failed pass can still be inspected as a checkout.
    static func deletePinnedTree(_ path: String, identity: WorktreeDirectoryID, inventory: PinnedInventory,
                                 linkedWorktree: Bool = false, isCancelled: () -> Bool = { false },
                                 authorize: (() -> Bool)? = nil, beforeEntry: ((String) -> Void)? = nil,
                                 beforeFirstUnlink: (() throws -> Void)? = nil,
                                 validateEntry: (String, stat) -> Bool = { _, _ in true },
                                 didUnlink: ((String, Bool) -> Void)? = nil, willDelete: (() -> Void)? = nil,
                                 recordDeletedBytes: ((Int64) -> Void)? = nil) -> String? {
        let changed = tx("The folder changed. Scan again.", "La carpeta cambió. Vuelve a analizar.")
        guard CacheSourceSupport.absolutePath(path) == path, inventory.identity == identity,
              WorktreeDirectoryID.read(path) == identity else { return changed }
        let parts = path.split(separator: "/").map(String.init)
        guard let name = parts.last else { return changed }
        let parent = openNoFollow("/", parts.dropLast())
        guard parent >= 0 else { return changed }
        defer { close(parent) }
        return removeTree(at: parent, name, expected: identity, pinned: inventory, path: path,
                          isCancelled: isCancelled, authorize: authorize, beforeEntry: beforeEntry,
                          beforeFirstUnlink: beforeFirstUnlink, validateEntry: validateEntry,
                          didUnlink: didUnlink, willDelete: willDelete,
                          recordDeletedBytes: recordDeletedBytes)
    }

    private static func removeTree(at parent: Int32, _ name: String, expected: WorktreeDirectoryID,
                           pinned: PinnedInventory, path: String, isCancelled: () -> Bool = { false },
                           authorize: (() -> Bool)? = nil, beforeEntry: ((String) -> Void)? = nil,
                           beforeFirstUnlink: (() throws -> Void)? = nil,
                           validateEntry: (String, stat) -> Bool = { _, _ in true },
                           didUnlink: ((String, Bool) -> Void)? = nil, willDelete: (() -> Void)? = nil,
                           recordDeletedBytes: ((Int64) -> Void)? = nil) -> String? {
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return errnoText() }
        defer { close(fd) }
        var info = stat()
        let changed = tx("The folder changed. Remaining files were kept.", "La carpeta cambió. Se conservaron los archivos restantes.")
        guard fstat(fd, &info) == 0, WorktreeDirectoryID(info) == expected else { return changed }
        beforeEntry?(path)
        do { try beforeFirstUnlink?() } catch { return error.localizedDescription }
        guard authorize?() != false, !isCancelled(), CleanupFS.stillAtPath(fd, path) else { return changed }
        willDelete?()
        if let issue = CleanupFS.unlinkContents(fd, device: expected.device, isCancelled: isCancelled,
            lookup: { relative in
                let key = Data(relative.utf8)
                guard let pin = pinned.entries[key] else { return nil }
                beforeEntry?(path + "/" + relative)
                return (pin.inode, pin.type)
            }, validate: validateEntry, removed: { relative, st in
                let bytes = CleanupFS.recovered(st)
                if bytes > 0 { recordDeletedBytes?(bytes) }
                didUnlink?(relative, st.st_mode & S_IFMT == S_IFDIR)
            }) { return issue }
        guard !isCancelled(), fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              WorktreeDirectoryID(info) == expected, info.st_uid == geteuid() else { return changed }
        guard unlinkat(parent, name, AT_REMOVEDIR) == 0 else { return errnoText() }
        CleanupFS.ledger.get()?.note(info)
        recordDeletedBytes?(CleanupFS.recovered(info))
        didUnlink?("", true)
        return nil
    }

    private static func errnoText() -> String { tagFile + String(cString: strerror(errno)) }

    // MARK: Activity

    /// The last commit's time, and the newest of it, the worktree's index and its HEAD reflog (a checkout, a commit,
    /// a staged file all move one of them).
    static func recentActivity(wt: String, admin: String?) -> (commit: Date?, newest: Date?) {
        activityTimes(admin: admin, commit: commitTime("HEAD", in: wt))
    }

    fileprivate static func commitTime(_ head: String, in wt: String) -> Date? {
        guard !isUnborn(head) else { return nil }
        let result = WorktreeGit.readText(["log", "--no-show-signature", "--no-ext-diff", "--no-textconv", "-1", "--format=%ct", head, "--"], cwd: wt)
        guard result.status == 0, let time = TimeInterval(result.out.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        return Date(timeIntervalSince1970: time)
    }

    private static func activityTimes(admin: String?, commit: Date?) -> (commit: Date?, newest: Date?) {
        var dates = [commit]
        if let admin {
            for file in ["index", "logs/HEAD"] {
                dates.append(modificationTime(admin + "/" + file).map { Date(timeIntervalSince1970: $0) })
            }
        }
        return (commit, dates.compactMap { $0 }.max())
    }

    // MARK: Prune

    /// Removes only the admin folders of the given prunable entries, after checking each one again. Never a global
    /// prune. Commits only the entry keeps (detached HEAD, its HEAD reflog) are saved in refs/cala-backups first.
    static func prune(_ entries: [WorktreePrunable], repoRoot: String,
                      processUsage: @escaping () -> WorktreeProcessUsage? = { WorktreeProcessUsage.capture() }) -> [String: String?] {
        var result: [String: String?] = [:]
        let ctx: RepoContext
        switch RepoContext.load(repoRoot) {
        case .failure(let e):
            for x in entries { result.updateValue(e.message, forKey: x.path) }
            return result
        case .success(let c): ctx = c
        }
        for x in entries {
            func fail(_ m: String) { result.updateValue(m, forKey: x.path) }
            guard !overlapsArchives(x.path), !overlapsArchives(ctx.commonDir) else { fail("Xcode Archives"); continue }
            guard let e = ctx.entries.dropFirst().first(where: { $0.path == x.path }) else { fail("not in the worktree list anymore"); continue }
            // Only a legacy lock that Cala itself created can be pruned.
            let trashLocked = x.trashLocked && isTrashLocked(e, ctx: ctx)
            guard e.prunable != nil || trashLocked else { fail("not prunable anymore"); continue }
            guard !e.locked || trashLocked else { fail("locked"); continue }
            guard !pathExists(x.path) else { fail("folder exists"); continue }
            guard !x.onUnmountedVolume, trashLocked ? !volumeMissing(x.path) : !onUnmountedVolume(x.path) else {
                fail("on a disk that is not connected"); continue
            }
            guard let admin = ctx.adminDir(for: x.path), admin == x.adminDir,
                  admin.hasPrefix(ctx.commonDir + "/worktrees/"), !(admin as NSString).lastPathComponent.isEmpty,
                  trashLocked || !pathExists(admin + "/locked") else { fail("admin folder does not match"); continue }
            do {
                try verifyStorage(ctx, excluding: [admin])
                guard e.head == x.head, !isUnborn(e.head), owned(admin),
                      let identity = WorktreeDirectoryID.read(admin), let inventory = pinnedInventory(admin) else {
                    throw registrationFailure
                }
                func verifyPrune() throws {
                    guard let users = processUsage(), users.owner(in: admin) == nil,
                          !users.ownInspectionFailed, !users.registrationMayBeInUse(admin) else {
                        throw WorktreeCleanupError(message: tx("Kept the Git record because it may be in use.",
                                                                "Se conservó el registro de Git porque puede estar en uso."))
                    }
                    guard !pathExists(x.path), errno == ENOENT,
                          case let .success(list) = RepoContext.list(ctx.mainPath), list.contains(e),
                          pinnedInventory(admin) == inventory else { throw registrationFailure }
                    if inventory.entries[Data("index".utf8)] != nil {
                        let diff = WorktreeGit.readText(["diff-index", "--cached", "--quiet", "--no-ext-diff", "--no-textconv", e.head, "--"],
                            cwd: ctx.mainPath, extraEnv: ["GIT_INDEX_FILE": admin + "/index"])
                        guard diff.status == 0, diff.err.isEmpty else {
                            throw WorktreeCleanupError(message: tx("Kept the Git record. Its staging area may contain unsaved work.",
                                                                    "Se conservó el registro de Git. El índice puede contener cambios sin guardar."))
                        }
                    }
                }
                try verifyPrune()
                let backup = try registrationBackup(admin: admin, inventory: inventory, repo: ctx.mainPath,
                                                    head: e.head, name: (x.path as NSString).lastPathComponent)
                let refs = try publish(nil, registration: backup, repo: ctx.mainPath)
                try verifyPublished(refs, config: backup.config, repo: ctx.mainPath)
                // A legacy Cala lock is part of the pinned registration. Do not unlock
                // it separately, which would let a concurrent Git prune win this race.
                guard !pathExists(x.path), errno == ENOENT else { throw snapshotChanged }
                if let error = deletePinnedTree(admin, identity: identity, inventory: inventory, authorize: {
                    guard !pathExists(x.path), errno == ENOENT else { return false }
                    return trashLocked || (!pathExists(admin + "/locked") && errno == ENOENT)
                }, beforeFirstUnlink: {
                    try verifyPrune()
                    try verifyStorage(ctx, excluding: [admin])
                    try verifyPublished(refs, config: backup.config, repo: ctx.mainPath)
                }) { throw WorktreeCleanupError(message: error) }
                result.updateValue(nil, forKey: x.path)
            } catch {
                fail(error.localizedDescription)
            }
        }
        return result
    }

    /// A path on a disk that is not connected: under /Volumes/<X> with X missing, or whose parent folder is gone
    /// (the whole place it lived in is unreachable). Such entries are never touched.
    static func onUnmountedVolume(_ path: String) -> Bool {
        let parent = (path as NSString).deletingLastPathComponent
        if !parent.isEmpty, parent != path, !isDirectory(parent) { return true }
        return volumeMissing(path)
    }

    /// Under /Volumes/<X> with X not mounted. (A copy Cala moved to the Trash may have lost its parent folder too,
    /// when that was a copy deleted afterwards: only the volume says whether it is reachable.)
    static func volumeMissing(_ path: String) -> Bool {
        let comps = (path as NSString).pathComponents
        guard comps.count >= 3, comps[0] == "/", comps[1] == "Volumes" else { return false }
        return !pathExists("/Volumes/" + comps[2])
    }

    // MARK: Helpers

    static func realPath(_ p: String) -> String {
        guard let r = realpath(p, nil) else { return (p as NSString).standardizingPath }
        defer { free(r) }
        return String(cString: r)
    }

    /// Splits by bytes. A name that starts with a combining accent would hide the "/" before it from `split`.
    private static func pathComponents(_ path: String) -> [String] {
        path.utf8.split(separator: UInt8(ascii: "/")).map { String(decoding: $0, as: UTF8.self) }
    }

    static func relative(_ path: String, to base: String) -> String? {
        let b = base.hasSuffix("/") ? base : base + "/"
        if path.utf8.starts(with: b.utf8) { return String(decoding: path.utf8.dropFirst(b.utf8.count), as: UTF8.self) }
        return path.hasPrefix(b) ? String(path.dropFirst(b.count)) : nil
    }

    static func pathExists(_ p: String) -> Bool {
        var st = stat()
        return lstat(p, &st) == 0
    }

    static func isDirectory(_ p: String) -> Bool {
        var st = stat()
        return stat(p, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }

    static func isRegularFile(_ p: String) -> Bool {
        var st = stat()
        return lstat(p, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }

    static func modificationTime(_ p: String) -> TimeInterval? {
        var st = stat()
        guard lstat(p, &st) == 0 else { return nil }
        return TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1e9
    }

    static func fileSize(_ p: String) -> Int64 {
        var st = stat()
        guard lstat(p, &st) == 0, (st.st_mode & S_IFMT) != S_IFDIR else { return 0 }
        return Int64(st.st_size)
    }

    static let lineCountLimit = 8 * 1024 * 1024

    /// Lines of a regular file, never through a symlink and never of a file over 8 MB. binary: NUL bytes or too
    /// large to read (then the lines are 0 and the size stands for the change).
    static func lineCount(_ p: String) -> (lines: Int, binary: Bool) {
        let fd = open(p, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return (0, false) }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return (0, false) }
        if st.st_size > lineCountLimit { return (0, true) }
        guard st.st_size > 0 else { return (0, false) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let d = try? handle.read(upToCount: lineCountLimit + 1), !d.isEmpty else { return (0, false) }
        if d.count > lineCountLimit || d.prefix(8000).contains(0) { return (0, true) }
        let n = d.reduce(0) { $1 == 0x0A ? $0 + 1 : $0 }
        return (d.last == 0x0A ? n : n + 1, false)
    }

    /// Raw messages of other tools are tagged so the window can say where they come from without rewording them.
    static let tagGit = "[git] ", tagFile = "[file] "

    /// git's first stderr line, tagged; our own fallback phrase when git said nothing.
    static func gitMessage(_ err: String, or fallback: String) -> String {
        let line = firstLine(err, or: "")
        return line.isEmpty ? fallback : tagGit + line
    }

    static func firstLine(_ s: String, or fallback: String) -> String {
        s.split(separator: "\n").first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? fallback
    }

    private static func refSafe(_ s: String) -> String {
        let bad = CharacterSet(charactersIn: " ~^:?*[\\@{}").union(.controlCharacters)
        // Git lists its references with composed accents, and the published ones are compared by bytes.
        var out = String(s.precomposedStringWithCanonicalMapping.unicodeScalars.map { bad.contains($0) ? "-" : Character($0) })
        while out.hasPrefix(".") { out.removeFirst() }
        while out.contains("..") { out = out.replacingOccurrences(of: "..", with: ".") }
        if out.hasSuffix(".lock") { out += "-" }
        while out.utf8.count > 200 { out.removeLast() }
        return out.isEmpty ? "worktree" : out
    }

    /// Physical walk (never follows symlinks, stays on one device). `visit` returns whether to enter a folder.
    /// `noStat`: folders only matter (files come as FTS_NSOK without a stat), much faster on big trees.
    static func walk(_ root: String, noStat: Bool = false, postorder: Bool = false,
                     shouldContinue: () -> Bool = { true },
                     _ visit: (_ path: String, _ info: Int32, _ st: stat?) -> Bool) {
        guard let c = strdup(root) else { _ = visit(root, FTS_ERR, nil); return }
        defer { free(c) }
        var argv: [UnsafeMutablePointer<CChar>?] = [c, nil]
        guard let fts = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV | (noStat ? FTS_NOSTAT : 0), nil) else {
            _ = visit(root, FTS_ERR, nil)
            return
        }
        defer { fts_close(fts) }
        while shouldContinue() {
            errno = 0
            guard let ent = fts_read(fts) else {
                if errno != 0 { _ = visit(root, FTS_ERR, nil) }
                return
            }
            let info = Int32(ent.pointee.fts_info)
            if info == FTS_DP && !postorder { continue }
            guard let path = String(validatingUTF8: ent.pointee.fts_path) else {
                _ = visit(root, FTS_ERR, nil)
                return
            }
            let st: stat? = (info == FTS_NS || info == FTS_NSOK) ? nil : ent.pointee.fts_statp?.pointee
            let enter = visit(path, info, st)
            if info == FTS_D && !enter, fts_set(fts, ent, FTS_SKIP) != 0 {
                _ = visit(path, FTS_ERR, nil)
                return
            }
        }
    }
}

// MARK: - Repository context

struct WorktreeListEntry: Equatable {
    var path: String
    /// The path exactly as git lists it (`path` has symlinks resolved).
    var gitPath = ""
    var head = ""
    var branch: String?
    var detached = false
    var locked = false
    var lockReason: String?
    var bare = false
    var prunable: String?
}

/// Share a read of the same commit across workers without serializing different commits.
private final class WorktreeCommitCache<Value> {
    private let ready = NSCondition()
    private var loading = Set<String>()
    private var values: [String: Value] = [:]

    func value(for head: String, read: () -> Value) -> Value {
        ready.lock()
        while loading.contains(head) { ready.wait() }
        if let value = values[head] {
            ready.unlock()
            return value
        }
        loading.insert(head)
        ready.unlock()

        let value = read()
        ready.lock()
        values.updateValue(value, forKey: head)
        loading.remove(head)
        ready.broadcast()
        ready.unlock()
        return value
    }
}

struct RepoContext {
    let mainPath: String
    let commonDir: String
    let mainBranch: String
    let entries: [WorktreeListEntry]
    let hasLocalMain: Bool
    let hasOriginMain: Bool
    let hasRemotes: Bool
    /// Commits recorded in branch reflogs: they outlive any worktree, so they are not lost with one.
    let branchReflogCommits: Set<String>
    var indexedAdmins: [String: String]? = nil
    private var integrationCache: WorktreeCommitCache<Result<Bool, WorktreeVerificationIssue>>?
    private var commitTimeCache: WorktreeCommitCache<Date?>?

    static func list(_ root: String) -> Result<[WorktreeListEntry], WorktreeCleanupError> {
        var list = WorktreeGit.readText(["worktree", "list", "--porcelain", "-z"], cwd: root)
        var z = true
        if list.status != 0 { list = WorktreeGit.readText(["worktree", "list", "--porcelain"], cwd: root); z = false }
        guard list.status == 0 else { return .failure(.init(message: WorktreeVerificationIssue(git: .listing, stderr: list.err).text)) }
        return .success(parseList(list.out, nulSeparated: z))
    }

    static func load(_ repoRoot: String, listing: [WorktreeListEntry]? = nil, indexAdmins: Bool = false) -> Result<RepoContext, WorktreeCleanupError> {
        let root = WorktreeCleanupCore.realPath(repoRoot)
        let entries: [WorktreeListEntry]
        switch listing.map({ Result.success($0) }) ?? list(root) {
        case .success(let listed): entries = listed
        case .failure(let error): return .failure(error)
        }
        guard let main = entries.first else { return .failure(WorktreeCleanupError(message: "no worktrees listed")) }
        let cd = WorktreeGit.readText(["rev-parse", "--path-format=absolute", "--git-common-dir"], cwd: root)
        guard cd.status == 0, cd.out.hasPrefix("/"), cd.out.hasSuffix("\n") else {
            return .failure(.init(message: WorktreeVerificationIssue(git: .repository, stderr: cd.err).text))
        }
        let commonDir = WorktreeCleanupCore.realPath(String(cd.out.dropLast()))
        func refExists(_ ref: String) -> Bool {
            WorktreeGit.readText(["rev-parse", "--verify", "--quiet", ref + "^{commit}"], cwd: root, timeout: 30).status == 0
        }
        var mainBranch: String?
        let oh = WorktreeGit.readText(["symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"], cwd: root, timeout: 30)
        let ohRef = oh.out.trimmingCharacters(in: .whitespacesAndNewlines)
        if oh.status == 0, ohRef.hasPrefix("refs/remotes/origin/") { mainBranch = String(ohRef.dropFirst("refs/remotes/origin/".count)) }
        if mainBranch.map({ !refExists("refs/heads/" + $0) && !refExists("refs/remotes/origin/" + $0) }) ?? true {
            mainBranch = ["main", "master"].first { refExists("refs/heads/" + $0) }
        }
        // Not found: nothing counts as merged ("main" is only a label; the current branch is never taken for it).
        let mb = mainBranch ?? "main"
        let remotes = WorktreeGit.readText(["for-each-ref", "--count=1", "--format=%(refname)", "refs/remotes"], cwd: root, timeout: 30)
        var context = RepoContext(
            mainPath: main.path, commonDir: commonDir, mainBranch: mb, entries: entries,
            hasLocalMain: refExists("refs/heads/" + mb), hasOriginMain: refExists("refs/remotes/origin/" + mb),
            hasRemotes: remotes.status == 0 && !remotes.out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            branchReflogCommits: readBranchReflogs(commonDir))
        if indexAdmins {
            context.indexedAdmins = adminPaths(commonDir)
            context.integrationCache = WorktreeCommitCache()
            context.commitTimeCache = WorktreeCommitCache()
        }
        return .success(context)
    }

    private static func readBranchReflogs(_ commonDir: String) -> Set<String> {
        var out = Set<String>()
        let root = commonDir + "/logs/refs/heads"
        guard let e = FileManager.default.enumerator(atPath: root) else { return out }
        while let rel = e.nextObject() as? String {
            guard let text = WorktreeCleanupCore.regularText(root + "/" + rel, limit: 64 * 1024 * 1024) else { continue }
            for line in text.split(separator: "\n") {
                let parts = line.split(separator: " ", maxSplits: 2)
                if parts.count >= 2, parts[1].count >= 40, parts[1].allSatisfy(\.isHexDigit) { out.insert(String(parts[1])) }
            }
        }
        return out
    }

    static func parseList(_ out: String, nulSeparated: Bool) -> [WorktreeListEntry] {
        let lines = out.split(separator: nulSeparated ? "\0" : "\n", omittingEmptySubsequences: false)
        var entries: [WorktreeListEntry] = []
        var cur: WorktreeListEntry?
        func flush() { if let c = cur { entries.append(c) }; cur = nil }
        for l in lines {
            let line = String(l)
            if line.isEmpty { flush(); continue }
            if line.hasPrefix("worktree ") {
                flush()
                let raw = String(line.dropFirst(9))
                cur = WorktreeListEntry(path: WorktreeCleanupCore.pathExists(raw) ? WorktreeCleanupCore.realPath(raw) : (raw as NSString).standardizingPath,
                                        gitPath: raw)
            } else if line.hasPrefix("HEAD ") { cur?.head = String(line.dropFirst(5)) }
            else if line.hasPrefix("branch ") {
                let b = String(line.dropFirst(7))
                cur?.branch = b.hasPrefix("refs/heads/") ? String(b.dropFirst(11)) : b
            }
            else if line == "detached" { cur?.detached = true }
            else if line == "bare" { cur?.bare = true }
            else if line == "locked" || line.hasPrefix("locked ") {
                cur?.locked = true
                let reason = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                if !reason.isEmpty { cur?.lockReason = reason }
            }
            else if line == "prunable" || line.hasPrefix("prunable ") {
                cur?.prunable = line.count > 9 ? String(line.dropFirst(9)) : "prunable"
            }
        }
        flush()
        return entries
    }

    /// `<common-dir>/worktrees/<id>` whose gitdir file points at `<path>/.git`.
    func adminDir(for path: String) -> String? {
        let target = (path as NSString).standardizingPath
        let index = indexedAdmins ?? Self.adminPaths(commonDir)
        return index[target] ?? index[WorktreeCleanupCore.realPath(path)]
    }

    private static func adminPaths(_ commonDir: String) -> [String: String] {
        let base = commonDir + "/worktrees"
        var index: [String: String] = [:]
        for id in ((try? FileManager.default.contentsOfDirectory(atPath: base)) ?? []).sorted() {
            let admin = base + "/" + id
            guard let raw = WorktreeCleanupCore.regularText(admin + "/gitdir", limit: 65_536) else { continue }
            var gitdir = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !gitdir.hasPrefix("/") { gitdir = admin + "/" + gitdir }
            gitdir = (gitdir as NSString).standardizingPath
            guard gitdir.hasSuffix("/.git") else { continue }
            let wt = String(gitdir.dropLast(5))
            let canonical = WorktreeCleanupCore.realPath(wt)
            if index[wt] == nil { index[wt] = admin }
            if index[canonical] == nil { index[canonical] = admin }
        }
        return index
    }

    func integration(_ head: String) -> Result<Bool, WorktreeVerificationIssue> {
        if let integrationCache { return integrationCache.value(for: head) { checkIntegration(head) } }
        return checkIntegration(head)
    }

    func commitTime(_ head: String) -> Date? {
        if let commitTimeCache {
            return commitTimeCache.value(for: head) { WorktreeCleanupCore.commitTime(head, in: mainPath) }
        }
        return WorktreeCleanupCore.commitTime(head, in: mainPath)
    }

    private func checkIntegration(_ head: String) -> Result<Bool, WorktreeVerificationIssue> {
        guard hasLocalMain || hasOriginMain else { return .failure(.init(.base, .git(
            tx("could not find the default branch", "no se encontró la rama principal")))) }
        let ref = (hasLocalMain ? "refs/heads/" : "refs/remotes/origin/") + mainBranch
        let result = WorktreeGit.readText(["merge-base", "--is-ancestor", head, ref], cwd: mainPath)
        if result.status == 0 { return .success(true) }
        if result.status == 1, result.err.isEmpty { return .success(false) }
        return .failure(.init(git: .base, stderr: result.err))
    }

    func onRemote(_ head: String) -> Bool? {
        guard hasRemotes else { return nil }
        let r = WorktreeGit.readText(["for-each-ref", "--count=1", "--contains", head, "--format=%(refname)", "refs/remotes"], cwd: mainPath, timeout: 60)
        guard r.status == 0 else { return nil }
        return !r.out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Commits this worktree's HEAD reflog says were made here (commit, amend, merge, cherry-pick, revert), newest
    /// first, plus the steps of a rebase that ended with HEAD detached. Checkouts, resets and the steps of a rebase
    /// that returned to a branch are not work of their own. Commits made on a branch are dropped later through the
    /// branch reflogs, so what stays is what was committed while detached. nil when git could not read it.
    func reflog(worktree: String, readRegistration: Bool = false) -> [String]? {
        if readRegistration, let admin = adminDir(for: worktree), let log = readHeadLog(admin + "/logs/HEAD") { return log }
        return parseReflog(WorktreeGit.readText(["reflog", "show", "--no-show-signature", "--no-ext-diff", "--no-textconv", "--format=%H%x09%gs", "HEAD"], cwd: worktree, timeout: 60))
    }

    /// The registration already identifies this checkout. Read its bounded log directly
    /// during classification, falling back to Git for unusual or incomplete records.
    private func readHeadLog(_ path: String) -> [String]? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var metadata = stat()
        let limit = 1_048_576
        guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG, metadata.st_size <= limit else { return nil }
        if metadata.st_size == 0 { return [] }
        guard let data = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: limit + 1),
              data.count == metadata.st_size, data.last == 10, let log = String(data: data, encoding: .utf8) else { return nil }
        var entries: [(sha: String, subject: Substring)] = []
        for line in log.split(separator: "\n").reversed() {
            let fields = line.split(separator: " ", maxSplits: 2)
            guard fields.count == 3, fields[1].count >= 40, fields[1].allSatisfy(\.isHexDigit) else { return nil }
            let message = line.firstIndex(of: "\t").map { line[line.index(after: $0)...] } ?? ""
            entries.append((String(fields[1]), message))
        }
        return reflogCommits(entries)
    }

    /// The same for an entry whose folder is gone, read through its admin folder.
    func reflog(gitDir: String) -> [String]? {
        parseReflog(WorktreeGit.readText(["--git-dir=" + gitDir, "reflog", "show", "--no-show-signature", "--no-ext-diff", "--no-textconv", "--format=%H%x09%gs", "HEAD"], cwd: mainPath, timeout: 60))
    }

    static let reflogWorkActions = ["commit", "cherry-pick", "revert", "merge"]

    /// Oldest first, a rebase's steps (pick, continue, squash...) are rewrites of work a branch keeps when the rebase
    /// finishes "returning to refs/heads/…". A rebase that ended with HEAD detached (no such finish: git writes none
    /// for a detached rebase, or it was aborted or is still running) keeps its steps only in this reflog: they count.
    private func parseReflog(_ r: (status: Int32, out: String, err: String)) -> [String]? {
        guard r.status == 0 else { return nil }
        var entries: [(sha: String, subject: Substring)] = []
        for line in r.out.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            let sha = parts[0].trimmingCharacters(in: .whitespaces)
            guard sha.count >= 40, sha.allSatisfy(\.isHexDigit), parts.count == 2 else { continue }
            entries.append((sha, parts[1]))
        }
        return reflogCommits(entries)
    }

    private func reflogCommits(_ entries: [(sha: String, subject: Substring)]) -> [String] {
        var out: [String] = [], steps: [String] = []
        for e in entries.reversed() {
            let action = e.subject.prefix { $0 != ":" }   // "commit (amend)", "rebase -i (fixup)", "checkout"...
            if action.hasPrefix("rebase") || action.contains("--rebase") {
                if action.hasSuffix("(start)") { out += steps; steps = [] }
                else if action.hasSuffix("(finish)") {
                    if !e.subject.contains("returning to refs/heads/") { out += steps }
                    steps = []
                } else if action.hasSuffix("(abort)") { out += steps; steps = [] }
                else { steps.append(e.sha) }
                continue
            }
            if Self.reflogWorkActions.contains(where: { action == $0 || action.hasPrefix($0 + " ") }) { out.append(e.sha) }
        }
        out += steps
        return out.reversed()
    }

    /// Commits only this worktree keeps: its HEAD when detached, and what its HEAD reflog remembers, minus what any
    /// branch, remote-tracking branch, tag or branch reflog reaches. `tips` are the newest of them, to keep with refs.
    /// nil when git could not tell.
    func orphans(head: String, detached: Bool, reflog: [String], reduceTips: Bool = true) -> (count: Int, tips: [String])? {
        var candidates: [String] = [], seen = Set<String>()
        if detached, !head.isEmpty, seen.insert(head).inserted { candidates.append(head) }
        for c in reflog where !branchReflogCommits.contains(c) && seen.insert(c).inserted { candidates.append(c) }
        guard !candidates.isEmpty else { return (0, []) }
        let r = WorktreeGit.readText(["rev-list", "--ignore-missing"] + candidates + ["--not", "--branches", "--remotes", "--tags"],
                                cwd: mainPath, timeout: 120)
        guard r.status == 0 else { return nil }
        let lost = Set(r.out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
        guard !lost.isEmpty else { return (0, []) }
        var tips = candidates.filter(lost.contains)
        if reduceTips, tips.count > 1 {
            let mb = WorktreeGit.readText(["merge-base", "--independent"] + tips, cwd: mainPath, timeout: 120)
            let independent = Set(mb.out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) })
            if mb.status == 0, !independent.isEmpty { tips = tips.filter(independent.contains) }
        }
        return (lost.count, tips)
    }

}

// MARK: - Copies moved to the Trash

/// A worktree folder Cala moved to the Trash. Its git registration stays (as an entry whose folder is gone), so the
/// window can say it is in the Trash instead of offering to clean it.
struct WorktreeTrashRecord: Codable, Equatable {
    var path: String
    var repo: String
    /// Where the folder went inside the Trash; nil when macOS did not say.
    var trashPath: String?
    var date: Date
    /// Captured at the original path so a move can be reconciled after interruption.
    var bookmark: Data?
    var existingLock: String?
    var identity: WorktreeDirectoryID?

    init(path: String, repo: String, trashPath: String? = nil, date: Date) {
        self.path = path
        self.repo = repo
        self.trashPath = trashPath
        self.date = date
        self.identity = trashPath.flatMap(WorktreeDirectoryID.read)
    }
}

enum WorktreeTrashLog {
    /// Every read-modify-write of the file goes through this lock (scans and removals run on other threads).
    private static let lock = NSLock()

    static func load(_ url: URL) -> [WorktreeTrashRecord] {
        lock.lock(); defer { lock.unlock() }
        return ((try? read(url)) ?? []).map(reconciled)
    }

    private static func read(_ url: URL) throws -> [WorktreeTrashRecord] {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([WorktreeTrashRecord].self, from: data)
    }

    private static func write(_ records: [WorktreeTrashRecord], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(records).write(to: url, options: .atomic)
    }

    static func save(_ records: [WorktreeTrashRecord], to url: URL) throws {
        lock.lock(); defer { lock.unlock() }
        try write(records, to: url)
    }

    /// Reads, changes and writes the file as one step. Nothing is written when the change leaves it as it was.
    static func update(_ url: URL, _ change: (inout [WorktreeTrashRecord]) -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        let before = try read(url)
        var records = before
        change(&records)
        if records != before { try write(records, to: url) }
    }

    static func begin(path: String, repo: String, log: URL, existingLock: String? = nil) throws -> WorktreeTrashRecord {
        let source = URL(fileURLWithPath: path)
        var intent = WorktreeTrashRecord(path: path, repo: repo, date: Date())
        guard let id = WorktreeDirectoryID.read(path) else { throw WorktreeCleanupError(message: tx("The copy changed.", "La copia cambió.")) }
        intent.identity = id
        intent.existingLock = existingLock
        intent.bookmark = try source.bookmarkData(options: [.minimalBookmark], includingResourceValuesForKeys: nil, relativeTo: nil)
        try update(log) { records in
            records.removeAll { $0.path == path && $0.identity == id }
            records.append(intent)
        }
        return intent
    }

    static func reconciled(_ record: WorktreeTrashRecord) -> WorktreeTrashRecord {
        guard record.trashPath == nil, let id = record.identity, let bookmark = record.bookmark,
              WorktreeDirectoryID.read(record.path) != id else { return record }
        var resolved = record, stale = false
        if let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                              relativeTo: nil, bookmarkDataIsStale: &stale), WorktreeDirectoryID.read(url.path) == id {
            resolved.trashPath = url.path
        } else {
            let source = URL(fileURLWithPath: record.path).deletingLastPathComponent()
            if let trash = try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: source, create: false),
               let items = try? FileManager.default.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil) {
                resolved.trashPath = items.first { WorktreeDirectoryID.read($0.path) == id }?.path
            }
        }
        return resolved
    }

    /// Adds a record (replacing an older one for the same folder).
    static func add(_ record: WorktreeTrashRecord, to url: URL) throws {
        try update(url) { $0 = $0.filter { $0.path != record.path } + [record] }
    }

    /// Whether the folder Cala moved to the Trash from `path` is still there: nil when Cala has no record of it,
    /// false only when its place in the Trash is certainly gone (the Trash was emptied or it was put back elsewhere).
    /// A place that cannot be checked (no permission) counts as still in the Trash.
    static func inTrash(_ path: String, records: [WorktreeTrashRecord]) -> Bool? {
        guard let r = records.last(where: { $0.path == path }) else { return nil }
        return inTrash(r)
    }

    static func inTrash(_ r: WorktreeTrashRecord) -> Bool {
        if let id = r.identity, WorktreeDirectoryID.read(r.path) == id {
            return false
        }
        guard let place = r.trashPath else { return true }
        var st = stat()
        return lstat(place, &st) == 0 || errno != ENOENT
    }
}
