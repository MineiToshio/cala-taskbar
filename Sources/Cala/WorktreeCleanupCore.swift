import Foundation

// Worktree cleanup core: classifies every change in each linked worktree of a repository, decides whether removing
// it can lose work, finds the dependency and cache folders that can be emptied, and removes worktrees inner-first
// (a worktree with unique work only ever goes to the Trash). Foundation only, so the check script can compile it on
// its own. Rule above all: when in doubt the answer is `unique` or `error`, never removable, and branches are never
// deleted.

// MARK: - Model

enum WorktreeChangeKind: String, Equatable {
    case laneConfig, identicalToCommitted, generated, unique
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

    /// Work that exists only here: the copy can only go to the Trash, never be deleted for good.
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
    var children: [WorktreeNode] = []
    var changes: [WorktreeFileChange] = []
    var orphanCommits: Int = 0
    /// Newest orphan commits (HEAD when detached and orphan, plus commits only this worktree's HEAD reflog holds).
    var orphanTips: [String] = []
    var inMain: Bool = false
    var onRemote: Bool? = nil
    var verdict: WorktreeVerdict = .error("not scanned")
    var groupVerdict: WorktreeVerdict = .error("not scanned")
    /// Dependency and cache folders of this worktree (not of its inner worktrees) that can be emptied.
    var regenerable: [WorktreeRegenerableDir] = []
    /// Newest of the last commit, the worktree's index and its HEAD reflog: when someone last worked here.
    var lastActivity: Date? = nil
    var lastCommit: Date? = nil
    /// The reason given to `git worktree lock`, if any.
    var lockReason: String? = nil

    var name: String { (path as NSString).lastPathComponent }
}

/// A folder inside a worktree that only an install or a build writes and that comes back by running the project
/// again (`node_modules`, `.next`, SwiftPM's `.build`, Cargo's `target`, Python caches).
struct WorktreeRegenerableDir: Equatable {
    /// Absolute path inside the worktree.
    let path: String
    /// What it is, for the detail ("node_modules", ".next", "Swift .build"...).
    let kind: String
    /// The install marker (node_modules) deleted first when the folder cannot be moved aside before deleting it, so a
    /// half-deleted folder is never taken for a complete install.
    var marker: String? = nil
    var identity: WorktreeDirectoryID?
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
    /// Staging folders of an interrupted emptying that could not be deleted (with the reason); retried on every scan.
    var stagingLeft: [String] = []
}

struct WorktreeCleanupError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

// MARK: - Git runner

enum WorktreeGit {
    /// `/usr/bin/git` is a shim that pops up the "install developer tools" dialog when they are missing.
    static let available = runProcess("/usr/bin/xcode-select", ["-p"], cwd: nil, env: nil, timeout: 3).status == 0

    static func run(_ args: [String], cwd: String?, timeout: TimeInterval = 120,
                    input: Data? = nil, extraEnv: [String: String] = [:]) -> (status: Int32, out: String, err: String) {
        let r = runData(args, cwd: cwd, timeout: timeout, input: input, extraEnv: extraEnv)
        return (r.status, String(decoding: r.out, as: UTF8.self), r.err)
    }

    /// `extraEnv` is set after the inherited GIT_* variables are cleared (a temporary GIT_INDEX_FILE, say).
    static func runData(_ args: [String], cwd: String?, timeout: TimeInterval = 120,
                        input: Data? = nil, extraEnv: [String: String] = [:], files: [Int32] = []) -> (status: Int32, out: Data, err: String) {
        guard available else { return (-1, Data(), "git not available") }
        var env = ProcessInfo.processInfo.environment
        for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY",
                    "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_NAMESPACE", "GIT_PREFIX"] { env[key] = nil }
        env["GIT_TERMINAL_PROMPT"] = "0"; env["GIT_OPTIONAL_LOCKS"] = "0"; env["LC_ALL"] = "C"
        for (k, v) in extraEnv { env[k] = v }
        return runProcess("/usr/bin/git", args, cwd: cwd, env: env, timeout: timeout, input: input, files: files)
    }

    static let snapshotFDBase: Int32 = 3

    static func runProcess(_ exe: String, _ args: [String], cwd: String?, env: [String: String]?,
                           timeout: TimeInterval, input: Data? = nil, files: [Int32] = []) -> (status: Int32, out: Data, err: String) {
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
        } else if posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) != 0 {
            return failure("could not prepare stdin")
        }
        if let cwd {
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
        var pid: pid_t = 0
        let clock = ProcessInfo.processInfo
        let deadline = clock.systemUptime + timeout
        let code = posix_spawn(&pid, exe, &actions, &attr, &argv, &envp)
        guard code == 0 else { return failure(String(cString: strerror(code))) }
        for stream in streams { stream.fileHandleForWriting.closeFile() }
        var fds = reads.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
        var data = [Data(), Data()], buffer = [UInt8](repeating: 0, count: 65536)
        var problem = "timed out"
        while clock.systemUptime < deadline {
            var failed = false
            for i in fds.indices where fds[i].fd >= 0 {
                // Bound each pass even if one pipe is continuously writable.
                let n = read(fds[i].fd, &buffer, buffer.count)
                if n > 0 {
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

// MARK: - Core

enum WorktreeCleanupCore {
    /// Reason of the lock Cala puts on a copy it moves to the Trash. Only a lock with exactly this reason is ever
    /// lifted by Cala: when the folder is back in its place, or when the user cleans the entry after emptying the Trash.
    static let trashLockReason = "Cala: en la Papelera"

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
    /// Tracked files whose digit-only (port) changes count as lane config. Code files never do: a changed constant
    /// in a source file is real work.
    static let laneConfigExtensions: Set<String> = [
        "json", "jsonc", "json5", "yaml", "yml", "toml", "ini", "conf", "cfg", "env", "properties", "xcconfig", "plist",
    ]

    // MARK: Scan

    /// `busyDirs`: folders and files in use (working folders and open files of running processes); nil when they
    /// could not be listed. Recovery of registered staging entries requires a known usage list.
    static func scan(repoRoot: String, busyDirs: [String]?) -> WorktreeRepoScan {
        scan(repoRoot: repoRoot, busyDirs: busyDirs, only: nil)
    }

    /// `only`: scan just that worktree and its inner worktrees (removal and emptying check the current state of the
    /// group they touch, not the whole repository). Prunable entries are only listed by a full scan.
    private static func scan(repoRoot: String, busyDirs: [String]?, only: String?) -> WorktreeRepoScan {
        var ctx: RepoContext
        switch RepoContext.load(repoRoot) {
        case .failure(let e): return WorktreeRepoScan(repoRoot: realPath(repoRoot), mainBranch: "main", roots: [], prunable: [], error: e.message)
        case .success(let c): ctx = c
        }
        var stagingLeft: [String] = []
        if only == nil {
            stagingLeft = clearStaging(commonDir: ctx.commonDir, busyDirs: busyDirs)
            // A copy put back from the Trash is in its place again: Cala's lock has done its job. Only that copy: a
            // folder or a symlink someone put at the same path does not count.
            let restored = ctx.entries.dropFirst().filter { $0.locked && $0.lockReason == trashLockReason && isRestoredCopy($0, ctx: ctx) }
            if !restored.isEmpty {
                for e in restored { _ = WorktreeGit.run(["worktree", "unlock", e.path], cwd: ctx.mainPath, timeout: 30) }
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
        let paths = live.map(\.path)
        func parent(of p: String) -> String? {
            paths.filter { $0 != p && p.hasPrefix($0 + "/") }.max { $0.count < $1.count }
        }
        var parents: [String: String] = [:]
        for p in paths { if let q = parent(of: p) { parents[p] = q } }
        func build(_ e: WorktreeListEntry, parentBranch: String?) -> WorktreeNode {
            let kids = live.filter { parents[$0.path] == e.path }.sorted { $0.path < $1.path }
                .map { build($0, parentBranch: e.branch) }
            return evaluate(e, children: kids, parentBranch: parentBranch, ctx: ctx, busyDirs: busy)
        }
        let tops: [WorktreeListEntry]
        if let only {
            let target = realPath(only)
            tops = live.filter { $0.path == target }
        } else {
            tops = live.filter { parents[$0.path] == nil }
        }
        let roots = tops.sorted { $0.path < $1.path }.map { e in
            build(e, parentBranch: parents[e.path].flatMap { q in live.first { $0.path == q }?.branch })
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
              let text = try? String(contentsOfFile: path + "/.git", encoding: .utf8) else { return false }
        let line = text.split(separator: "\n").first.map(String.init) ?? ""
        guard line.hasPrefix("gitdir:") else { return false }
        var dir = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        if !dir.hasPrefix("/") { dir = path + "/" + dir }
        return realPath(dir) == realPath(admin)
    }

    private static func evaluate(_ e: WorktreeListEntry, children: [WorktreeNode], parentBranch: String?,
                                 ctx: RepoContext, busyDirs: [String]?) -> WorktreeNode {
        var node = WorktreeNode(path: e.path, branch: e.branch, head: e.head, locked: e.locked, detached: e.detached,
                                children: children)
        node.lockReason = e.lockReason
        var problem: String?
        var foreign: String?
        let present = isDirectory(e.path)
        if !present {
            problem = "folder is missing"
        } else {
            switch changes(in: e.path, head: e.head, childPaths: children.map(\.path), parentBranch: parentBranch, ctx: ctx) {
            case .success(let c): node.changes = c.changes; node.regenerable = c.regenerable
            case .failure(let err): problem = err.message
            }
            let activity = recentActivity(wt: e.path, admin: ctx.adminDir(for: e.path))
            node.lastCommit = activity.commit
            // Editing a file moves none of git's files: the newest changed or new file counts too.
            let edited = node.changes.filter { $0.kind != .generated && !$0.path.hasSuffix("/") && $0.status != "D" }
                .compactMap { modificationTime(e.path + "/" + $0.path) }.max().map { Date(timeIntervalSince1970: $0) }
            node.lastActivity = [activity.newest, edited].compactMap { $0 }.max()
            switch foreignNested(in: e.path, childPaths: children.map(\.path)) {
            case .none: break
            case .foreign(let p): foreign = p
            case .unreadable(let p):
                if problem == nil { problem = "could not read a folder (\(relative(p, to: e.path) ?? p))" }
            case .tooDeep(let p):
                if problem == nil { problem = "folder tree too deep to check (\(relative(p, to: e.path) ?? p))" }
            }
        }
        if !isUnborn(e.head) {
            node.inMain = ctx.isInMain(e.head)
            node.onRemote = ctx.onRemote(e.head)
            // Commits only this worktree keeps: its detached HEAD and what only its HEAD reflog remembers.
            if present, let log = ctx.reflog(worktree: e.path),
               let o = ctx.orphans(head: e.head, detached: e.branch == nil, reflog: log) {
                node.orphanCommits = o.count
                node.orphanTips = o.tips
            } else if present, problem == nil {
                problem = "could not check commits"
            }
        } else if e.branch == nil, problem == nil {
            problem = "no HEAD"
        }
        // A process inside an inner worktree makes that child busy (and so the group), not this node itself.
        let kidPaths = children.map(\.path)
        let busy = busyDirs.map { dirs in dirs.contains { d in
            (d == e.path || d.hasPrefix(e.path + "/")) && !kidPaths.contains { d == $0 || d.hasPrefix($0 + "/") }
        } } ?? false
        if e.locked { node.verdict = .locked }
        else if let problem { node.verdict = .error(problem) }
        else if let foreign { node.verdict = .foreignNested(foreign) }
        else if busy { node.verdict = .busy }
        else if isUnborn(e.head) || node.orphanCommits > 0 || node.changes.contains(where: { $0.kind == .unique }) { node.verdict = .unique }
        else if !node.changes.isEmpty { node.verdict = .disposable }
        else { node.verdict = node.inMain ? .cleanMerged : .clean }
        node.groupVerdict = children.reduce(node.verdict) { WorktreeVerdict.worst($0, $1.groupVerdict) }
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

    static func changes(in wt: String, head: String, childPaths: [String], parentBranch: String?,
                                ctx: RepoContext) -> Result<(changes: [WorktreeFileChange], regenerable: [WorktreeRegenerableDir]), WorktreeCleanupError> {
        let st = WorktreeGit.run(["status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignored=matching"], cwd: wt)
        guard st.status == 0 else { return .failure(WorktreeCleanupError(message: gitMessage(st.err, or: "git status failed"))) }
        // git status exits 0 even when it could not read a folder: what it did not see cannot be judged.
        if let warning = readWarning(st.err) { return .failure(WorktreeCleanupError(message: tagGit + warning)) }
        let childRels = childPaths.compactMap { relative($0, to: wt) }
        func insideChild(_ rel: String) -> Bool {
            let r = rel.hasSuffix("/") ? String(rel.dropLast()) : rel
            return childRels.contains { r == $0 || r.hasPrefix($0 + "/") }
        }
        var raw: [RawEntry] = []
        /// Folders git reports as ignored themselves ("!! dir/"), without the trailing "/": where emptying may look.
        var ignoredDirs: [String] = []
        func holdsChild(_ dir: String) -> Bool {
            let d = dir.hasSuffix("/") ? dir : dir + "/"
            return childRels.contains { $0.hasPrefix(d) }
        }
        for (xy, path) in parseStatusXY(st.out) {
            let status = xy.trimmingCharacters(in: .whitespaces)
            if insideChild(path) { continue }
            let isDir = path.hasSuffix("/")
            if status == "!!" && isDir && !holdsChild(path) { ignoredDirs.append(String(path.dropLast())) }
            // A generated folder that holds inner worktrees is their home, not a change of
            // this worktree: the inner worktrees are judged on their own (and any other repository in it by
            // `foreignNested`).
            if isDir && holdsChild(path) && isGenerated(path, status: status, isDir: true) { continue }
            if status == "!!" && isDir && !isGenerated(path, status: status, isDir: true) {
                raw += expandIgnoredDir(wt: wt, rel: String(path.dropLast()), childRels: childRels)
            } else {
                raw.append(RawEntry(path: path, status: status, isDir: isDir, xy: xy))
            }
        }

        // Every tracked path (for the markers emptying needs), and the tracked files hidden from git status by
        // skip-worktree or assume-unchanged: unique when they differ from HEAD.
        let ls = WorktreeGit.run(["ls-files", "-v", "-z"], cwd: wt, timeout: 300)
        guard ls.status == 0 else { return .failure(WorktreeCleanupError(message: gitMessage(ls.err, or: "git ls-files failed"))) }
        var tracked = Set<String>(), hiddenCandidates: [String] = []
        let known = Set(raw.map(\.path))
        for rec in ls.out.split(separator: "\0") {
            guard rec.count > 2, let tag = rec.first else { continue }
            let path = String(rec.dropFirst(2))
            tracked.insert(path)
            guard tag == "S" || tag.isLowercase else { continue }
            guard !known.contains(path), !insideChild(path), pathExists(wt + "/" + path) else { continue }
            hiddenCandidates.append(path)
        }
        // A clean filter can hide local edits entirely from status (for example notebook outputs).
        if !tracked.isEmpty {
            let attrs = WorktreeGit.run(["check-attr", "-z", "--stdin", "filter"], cwd: wt,
                                        input: Data(tracked.map { $0 + "\0" }.joined().utf8))
            let fields = attrs.out.split(separator: "\0", omittingEmptySubsequences: false)
            guard attrs.status == 0, fields.count == tracked.count * 3 + 1 else {
                return .failure(.init(message: "No se pudieron revisar los filtros de Git."))
            }
            for i in stride(from: 0, to: fields.count - 1, by: 3) where fields[i + 2] != "unspecified" && fields[i + 2] != "unset" {
                let path = String(fields[i])
                if !known.contains(path) && !insideChild(path) && pathExists(wt + "/" + path) { hiddenCandidates.append(path) }
            }
        }
        hiddenCandidates = Array(Set(hiddenCandidates))
        raw += hiddenChanges(wt: wt, head: head, candidates: hiddenCandidates).map { RawEntry(path: $0, status: hiddenStatus, isDir: false) }

        // node_modules folders, inspected once each: an edit by hand after the install is work, not output.
        var nodeModules: [String: TreeInfo] = [:]
        func nodeModulesInfo(_ rel: String) -> TreeInfo {
            if let known = nodeModules[rel] { return known }
            let info = inspectTree(wt + "/" + rel, nodeModules: true)
            nodeModules[rel] = info
            return info
        }
        let regenerable = regenerableDirs(wt: wt, ignored: ignoredDirs, tracked: tracked, childRels: childRels, nodeModules: nodeModulesInfo)
        if raw.isEmpty { return .success(([], regenerable)) }

        // Line counts of tracked changes ("-" for binaries).
        var numstat: [String: (Int, Int, Bool)] = [:]
        if raw.contains(where: { isTrackedStatus($0.status) && $0.status != hiddenStatus }) {
            let ns = WorktreeGit.run(["diff", "HEAD", "--numstat", "-z", "--no-renames", "--no-ext-diff", "--no-textconv"], cwd: wt)
            if ns.status == 0 {
                for rec in ns.out.split(separator: "\0") {
                    let parts = rec.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
                    guard parts.count == 3 else { continue }
                    numstat[String(parts[2])] = (Int(parts[0]) ?? 0, Int(parts[1]) ?? 0, parts[0] == "-")
                }
            }
        }

        var kinds: [Int: (WorktreeChangeKind, String?)] = [:]
        // 1. generated (unless it sits in a node_modules edited by hand), 2. laneConfig.
        for (i, r) in raw.enumerated() {
            if isGenerated(r.path, status: r.status, isDir: r.isDir, gitEntry: r.fromGit) {
                if let nm = nodeModulesRoot(r.path), nodeModulesInfo(nm).handEdited { kinds[i] = (.unique, nil); continue }
                kinds[i] = (.generated, nil); continue
            }
            if r.path == ".claude/launch.json" || r.path == "e2e/server-env.json" { kinds[i] = (.unique, nil); continue }
            if r.status == hiddenStatus || r.status.contains("U") { kinds[i] = (.unique, nil); continue }
            if r.isDir { kinds[i] = (.unique, nil); continue }
            if isLaneCandidate(r), isDigitOnlyDiff(wt: wt, path: r.path) { kinds[i] = (.laneConfig, nil) }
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
        // Every file that is not generated is hashed: the hash is part of its fingerprint.
        let hashed = raw.indices.filter { i in
            kinds[i]?.0 != .generated && !raw[i].isDir && !raw[i].path.contains("\n") && raw[i].status != "D"
        }
        let hashes = worktreeHashes(wt: wt, paths: hashed.map { raw[$0].path })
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
        }, regenerable))
    }

    /// Of the paths git hides from `git status` (skip-worktree "S"/"s", assume-unchanged lowercase) that are on disk,
    /// those whose file differs from HEAD. A hidden file that is not on disk (sparse checkout) loses nothing.
    private static func hiddenChanges(wt: String, head: String, candidates: [String]) -> [String] {
        guard !candidates.isEmpty else { return [] }
        let plain = candidates.filter { !$0.contains("\n") }
        let hashes = worktreeHashes(wt: wt, paths: plain)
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

    /// File type, size, modification time and content hash. Removal compares it with the state the user saw.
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
            guard t.count >= 4 else { continue }
            let xy = String(t.prefix(2))
            let path = String(t.dropFirst(3))
            if xy.first == "R" || xy.first == "C" || xy.last == "R" || xy.last == "C" { i += 1 }
            result.append((xy, path))
        }
        return result
    }

    private static func isTrackedStatus(_ s: String) -> Bool { s != "??" && s != "!!" }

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
                    if holds && generated { return false }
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
        if out.isEmpty && !isDirectory(root) { out.append(RawEntry(path: rel + "/", status: "!!", isDir: true, fromGit: false)) }
        return out
    }

    private static func isLaneCandidate(_ r: RawEntry) -> Bool {
        // Only "M": index or worktree changed, not both (a staged version in between would be lost).
        guard r.status == "M" else { return false }
        let name = (r.path as NSString).lastPathComponent.lowercased()
        return name.hasPrefix(".env") || laneConfigExtensions.contains((name as NSString).pathExtension)
    }

    private static func isDigitOnlyDiff(wt: String, path: String) -> Bool {
        let d = WorktreeGit.run(["diff", "HEAD", "--unified=0", "--no-color", "--no-ext-diff", "--no-textconv", "--", path], cwd: wt)
        return d.status == 0 && digitOnlyDiff(d.out)
    }

    /// True when every removed line pairs with an added line that differs only in port-like numbers.
    static func digitOnlyDiff(_ diff: String) -> Bool {
        var removed: [Substring] = [], added: [Substring] = [], pairs = 0, inHunk = false
        func flush() -> Bool {
            guard removed.count == added.count else { return false }
            for (a, b) in zip(removed, added) { guard portOnlyChange(a, b) else { return false }; pairs += 1 }
            removed = []; added = []
            return true
        }
        for line in diff.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("@@") { guard flush() else { return false }; inHunk = true; continue }
            if !inHunk {
                if line.hasPrefix("Binary files") || line.hasPrefix("GIT binary patch") { return false }
                continue
            }
            if line.hasPrefix("-") { removed.append(line.dropFirst()) }
            else if line.hasPrefix("+") { added.append(line.dropFirst()) }
            else if line.hasPrefix("\\") || line.isEmpty { continue }
            else { return false }
        }
        return flush() && pairs > 0
    }

    private static func portOnlyChange(_ a: Substring, _ b: Substring) -> Bool {
        func runs(_ s: Substring) -> [(digits: Bool, text: Substring)] {
            var out: [(Bool, Substring)] = []
            var start = s.startIndex
            while start < s.endIndex {
                let d = s[start].isASCII && s[start].isNumber
                var end = start
                while end < s.endIndex, (s[end].isASCII && s[end].isNumber) == d { end = s.index(after: end) }
                out.append((d, s[start..<end])); start = end
            }
            return out
        }
        let ra = runs(a), rb = runs(b)
        guard ra.count == rb.count else { return false }
        for (x, y) in zip(ra, rb) {
            guard x.digits == y.digits else { return false }
            if x.text == y.text { continue }
            guard x.digits, let i = Int(x.text), let j = Int(y.text), (1024...65535).contains(i), (1024...65535).contains(j) else { return false }
        }
        return true
    }

    /// Blob ids of worktree files as git would store them (filters applied by path). Missing entries = unknown.
    private static func worktreeHashes(wt: String, paths: [String]) -> [String: String] {
        var result: [String: String] = [:]
        var regular: [String] = []
        for p in paths {
            var st = stat()
            guard lstat(wt + "/" + p, &st) == 0 else { continue }
            switch st.st_mode & S_IFMT {
            case S_IFREG: regular.append(p)
            case S_IFLNK:
                if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: wt + "/" + p) {
                    let r = WorktreeGit.run(["hash-object", "--stdin"], cwd: wt, input: Data(target.utf8))
                    let h = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
                    if r.status == 0, !h.isEmpty { result[p] = h }
                }
            default: continue
            }
        }
        guard !regular.isEmpty else { return result }
        let r = WorktreeGit.run(["hash-object", "--no-filters", "--stdin-paths"], cwd: wt, timeout: 600,
                                input: Data((regular.joined(separator: "\n") + "\n").utf8))
        guard r.status == 0 else { return result }
        let lines = r.out.split(separator: "\n").map(String.init)
        guard lines.count == regular.count else { return result }
        for (p, h) in zip(regular, lines) { result[p] = h }
        return result
    }

    private enum BlobAnswer: Equatable { case blob(String), missing, other }

    /// `git cat-file --batch-check` for "ref:path" queries.
    private static func blobLookup(wt: String, queries: [String]) -> [String: BlobAnswer] {
        guard !queries.isEmpty else { return [:] }
        let r = WorktreeGit.run(["cat-file", "--batch-check=%(objectname) %(objecttype)"], cwd: wt, timeout: 600,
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
    enum NestedSearch: Equatable { case none, foreign(String), unreadable(String), tooDeep(String) }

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
        let st = WorktreeGit.run(["status", "--porcelain=v1", "-z", "--untracked-files=normal", "--ignored=matching"],
                                 cwd: dir, timeout: 120)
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
        let remotes = WorktreeGit.run(["for-each-ref", "--count=1", "--format=%(refname)", "refs/remotes"], cwd: dir, timeout: 60)
        guard remotes.status == 0 else { return .unreadable(dir) }
        if remotes.out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .foreign(dir) }
        let local = WorktreeGit.run(["rev-list", "--count", "HEAD", "--branches", "--tags", "--glob=refs/stash", "--reflog", "--not", "--remotes"],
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

    /// Hook for tests: runs right before each `git worktree remove` or move to the Trash, after the last check.
    static var beforeRemoveHook: ((String) -> Void)?

    /// Why a verdict stops removal, or nil. Unique work only passes when it goes to the Trash.
    private static func removalBlocker(_ v: WorktreeVerdict, trashing: Bool) -> String? {
        switch v {
        case .locked: return "locked"
        case .busy: return "in use"
        case .error(let m): return m
        case .foreignNested(let p): return "another repository inside (\(p))"
        case .unique where !trashing: return "has unsaved work; it can only go to the Trash"
        default: return nil
        }
    }

    /// Removes the node and its inner worktrees (deepest first) after checking the current state of that group again.
    /// nil = done. `busyDirs` nil (processes could not be listed) removes nothing. Clean worktrees, and ones with only
    /// ignored generated files, are removed without `--force`, so git itself refuses if a file appeared meanwhile;
    /// `--force` is only for lane config and identical copies. A worktree with unique work is never removed: with
    /// `trash` given (it moves a folder to the Trash and returns where it went) its dependency and cache folders are
    /// emptied and the folder goes to the Trash, keeping git's registration (its commits stay reachable); without it,
    /// it refuses.
    /// `warnings` gets what went wrong without stopping the removal (a dependency folder that stayed in the copy and
    /// goes to the Trash with it, or one left in the staging folder for the next scan).
    static func remove(_ node: WorktreeNode, repoRoot: String, trash: ((String) throws -> String?)? = nil,
                       busyDirs: [String]?, warnings: ((String) -> Void)? = nil) -> String? {
        guard let busyDirs else { return node.name + ": " + "could not check which folders are in use" }
        let fresh = scan(repoRoot: repoRoot, busyDirs: busyDirs, only: node.path)
        if let e = fresh.error { return node.name + ": " + e }
        let path = realPath(node.path)
        guard let current = find(path, in: fresh.roots) else {
            return pathExists(node.path) ? node.name + ": not in the worktree list anymore; scan again" : nil
        }
        let changed = node.name + ": the worktree changed since it was checked; scan again"
        guard current.head == node.head, current.branch == node.branch,
              ([current] + descendants(current)).flatMap(\.regenerable).allSatisfy(([node] + descendants(node)).flatMap(\.regenerable).contains),
              Set(descendants(current).map(\.path)) == Set(descendants(node).map { realPath($0.path) }) else { return changed }
        // The stricter of the verdict the caller saw and the re-scan decides.
        for v in [node.groupVerdict, current.groupVerdict] {
            if let why = removalBlocker(v, trashing: trash != nil) { return node.name + ": " + why }
        }
        // Nothing that is not generated may have appeared or changed (content, size or time) since the user saw it.
        guard lossSignature(current).isSubset(of: lossSignature(node)) else { return changed }
        let nodes = Dictionary(([current] + descendants(current)).map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        for p in removalOrder(current) {
            let name = (p as NSString).lastPathComponent
            guard p != fresh.repoRoot else { return node.name + ": refusing to remove the main worktree" }
            beforeRemoveHook?(p)
            // Checked again right before this one goes (its inner worktrees are already gone): anything that is not
            // generated and appeared or changed meanwhile (a new .env.local, a lock, a repository...) stops here.
            let again = scan(repoRoot: repoRoot, busyDirs: busyDirs, only: p)
            if let e = again.error { return name + ": " + e }
            guard let was = nodes[p], let now = find(p, in: again.roots) else { return name + ": not in the worktree list anymore; scan again" }
            let changedHere = name + ": the worktree changed since it was checked; scan again"
            guard now.head == was.head, now.branch == was.branch, now.children.isEmpty,
                  now.regenerable.allSatisfy(was.regenerable.contains) else { return changedHere }
            if let why = removalBlocker(now.verdict, trashing: trash != nil) { return name + ": " + why }
            guard lossSignature(now, withDescendants: false).isSubset(of: lossSignature(was, withDescendants: false)) else { return changedHere }
            if now.verdict.hasUniqueWork, let trash {
                // What git alone keeps is saved in refs first, then the entry is locked so no prune or gc drops its
                // admin folder (index, HEAD, reflog) while the copy is in the Trash.
                if now.orphanCommits > 0, case .failure(let error) = keepOrphans(name: name, head: now.head, tips: now.orphanTips, repo: fresh.repoRoot) {
                    return name + ": " + error.message
                }
                let saved: SavedWork
                do { saved = try saveWork(now) } catch { return name + ": " + error.localizedDescription }
                for path in saved.raw.omitted { warnings?(name + ": Archivo de más de 100 MB omitido de la instantánea: " + path) }
                let lock = WorktreeGit.run(["worktree", "lock", "--reason", trashLockReason, p], cwd: fresh.repoRoot)
                guard lock.status == 0 else { return name + ": " + gitMessage(lock.err, or: "could not lock the worktree") }
                // Only what regenerates is deleted; the rest of the folder, work included, goes to the Trash. A folder
                // left half deleted inside the copy stops it (the copy stays, unlocked, with the reason); anything
                // else that went wrong is reported and the copy still goes.
                let problems = discardAll(now.regenerable, worktree: p, stagingRoot: stagingRoot(worktree: p))
                if let (dir, problem) = problems.filter({ $0.value.halfDeleted }).min(by: { $0.key < $1.key }) {
                    _ = WorktreeGit.run(["worktree", "unlock", p], cwd: fresh.repoRoot, timeout: 30)
                    return name + ": " + (dir as NSString).lastPathComponent + ": " + "could not be emptied completely; the copy was not moved to the Trash"
                        + " (" + problem.message.replacingOccurrences(of: tagFile, with: "") + ")"
                }
                for (dir, problem) in problems.sorted(by: { $0.key < $1.key }) {
                    warnings?(name + ": " + (dir as NSString).lastPathComponent + ": " + problem.message)
                }
                do {
                    beforeSnapshotVerification?(p)
                    try validate(saved, node: now)
                    _ = try trash(p)
                } catch {
                    _ = WorktreeGit.run(["worktree", "unlock", p], cwd: fresh.repoRoot, timeout: 30)
                    return name + ": " + tagFile + error.localizedDescription
                }
                continue
            }
            let force = needsForce(now)
            if force {
                do {
                    let saved = try saveWork(now)
                    guard saved.raw.omitted.isEmpty else { return changedHere }
                    beforeSnapshotVerification?(p)
                    let checked = scan(repoRoot: repoRoot, busyDirs: busyDirs, only: p)
                    guard let last = find(p, in: checked.roots), last.verdict.removable, last.children.isEmpty,
                          last.branch == now.branch, last.regenerable.allSatisfy(now.regenerable.contains), lossSignature(last) == lossSignature(now) else { return changedHere }
                    try validate(saved, node: now)
                } catch { return name + ": " + error.localizedDescription }
            }
            let r = WorktreeGit.run(["-c", "core.hooksPath=/dev/null", "worktree", "remove"] + (force ? ["--force"] : []) + [p], cwd: fresh.repoRoot, timeout: 600)
            if r.status != 0 {
                return (p as NSString).lastPathComponent + ": " + gitMessage(r.err, or: "git worktree remove failed")
            }
        }
        return nil
    }

    static let backupIdentity = ["GIT_AUTHOR_NAME": "Cala", "GIT_AUTHOR_EMAIL": "cala@localhost",
                                 "GIT_COMMITTER_NAME": "Cala", "GIT_COMMITTER_EMAIL": "cala@localhost"]

    private static func isUnborn(_ head: String) -> Bool {
        head.isEmpty || ((head.count == 40 || head.count == 64) && head.allSatisfy { $0 == "0" })
    }

    /// Create-only CAS, also allowing a retry of the exact same backup after a Trash failure.
    private static func keepOrphanRef(_ ref: String, commit: String, repo: String) -> (status: Int32, out: String, err: String) {
        let created = WorktreeGit.run(["update-ref", "--no-deref", ref, commit, ""], cwd: repo)
        if created.status != 0 {
            let existing = WorktreeGit.run(["show-ref", "--verify", "--hash", ref], cwd: repo)
            if existing.status == 0, existing.out == commit + "\n",
               WorktreeGit.run(["symbolic-ref", "--quiet", ref], cwd: repo).status == 1 { return existing }
        }
        return created
    }

    /// The raw index records are compared again at the last possible point before moving or deleting a copy.
    private struct RawTree: Equatable {
        var records = Data()
        var omitted: [String] = []
    }
    private struct SavedWork {
        let raw: RawTree
        let index: String
        let indexState: String
        let ref: String
        let commit: String
    }

    private static let snapshotChanged = WorktreeCleanupError(message: "Los archivos cambiaron durante la instantánea. Vuelve a analizar.")
    static var beforeSnapshotVerification: ((String) -> Void)?

    /// Hash the original regular-file bytes and symlink payloads. No clean filter, line-ending conversion,
    /// textconv or working-tree encoding is applied. Never feed paths through a line-oriented protocol.
    private static func rawTree(_ node: WorktreeNode, store: Bool) throws -> RawTree {
        func readGit(_ args: [String], input: Data? = nil, files: [Int32] = []) throws -> String {
            let r = WorktreeGit.runData(args, cwd: node.path, input: input, files: files)
            guard r.status == 0, readWarning(r.err) == nil, let text = String(data: r.out, encoding: .utf8)
            else { throw WorktreeCleanupError(message: gitMessage(r.err, or: snapshotChanged.message)) }
            return text
        }
        var raw = RawTree()
        let batchLimit = 32
        var regular: [(path: String, mode: String, fd: Int32)] = []
        defer { regular.forEach { close($0.fd) } }
        var records: [(String, String, String)] = []
        let hash = ["hash-object", "--no-filters"] + (store ? ["-w"] : [])
        func flush() throws {
            guard !regular.isEmpty else { return }
            let files = regular.indices.map { "/dev/fd/" + String(WorktreeGit.snapshotFDBase + Int32($0)) }
            let ids = try readGit(hash + ["--"] + files, files: regular.map(\.fd)).split(separator: "\n")
            guard ids.count == regular.count else { throw snapshotChanged }
            for (file, id) in zip(regular, ids) { records.append((file.path, file.mode, String(id))) }
            regular.forEach { close($0.fd) }
            regular.removeAll(keepingCapacity: true)
        }
        func visit(_ path: String, tracked: Bool, sparseEntry: (String, String)? = nil) throws {
            let components = path.split(separator: "/").map(String.init)
            guard let name = components.last, !components.contains("..") else { throw snapshotChanged }
            let parent = openNoFollow(node.path, components.dropLast())
            defer { if parent >= 0 { close(parent) } }
            var st = stat()
            guard parent >= 0, fstatat(parent, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
                guard tracked, errno == ENOENT else { throw snapshotChanged }
                if let (mode, oid) = sparseEntry { records.append((path, mode, oid)) }
                return
            }
            switch st.st_mode & S_IFMT {
            case S_IFREG:
                if !tracked && st.st_size > 100_000_000 { raw.omitted.append(path); return }
                let fd = openat(parent, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
                guard fd >= 0 else { throw snapshotChanged }
                defer { close(fd) }
                var opened = stat()
                guard fstat(fd, &opened) == 0, opened.st_mode == st.st_mode, opened.st_dev == st.st_dev,
                      opened.st_ino == st.st_ino else { throw snapshotChanged }
                let stable = fcntl(fd, F_DUPFD_CLOEXEC, WorktreeGit.snapshotFDBase + Int32(batchLimit))
                guard stable >= 0 else { throw snapshotChanged }
                regular.append((path, st.st_mode & 0o100 == 0 ? "100644" : "100755", stable))
                if regular.count == batchLimit { try flush() }
            case S_IFLNK:
                var bytes = [UInt8](repeating: 0, count: Int(PATH_MAX))
                let n = readlinkat(parent, name, &bytes, bytes.count)
                guard n > 0, n < bytes.count else { throw snapshotChanged }
                let id = try readGit(hash + ["--stdin"], input: Data(bytes[..<n])).trimmingCharacters(in: .newlines)
                records.append((path, "120000", id))
            default:
                throw WorktreeCleanupError(message: "No se pudo guardar el archivo: " + path)
            }
        }
        for line in try readGit(["ls-files", "-v", "--stage", "-z"]).split(separator: "\0") {
            guard let tab = line.firstIndex(of: "\t") else { throw snapshotChanged }
            let fields = line[..<tab].split(separator: " ")
            guard fields.count == 4, fields[3] == "0" else { throw snapshotChanged }
            try visit(String(line[line.index(after: tab)...]), tracked: true,
                      sparseEntry: fields[0].uppercased() == "S" ? (String(fields[1]), String(fields[2])) : nil)
        }
        for path in try readGit(["ls-files", "--others", "--exclude-standard", "-z"]).split(separator: "\0") {
            try visit(String(path), tracked: false)
        }
        try flush()
        for (path, mode, id) in records.sorted(by: { $0.0.utf8.lexicographicallyPrecedes($1.0.utf8) }) {
            raw.records.append(contentsOf: "\(mode) \(id)\t\(path)\0".utf8)
        }
        return raw
    }

    private static func validate(_ saved: SavedWork, node: WorktreeNode) throws {
        let head = WorktreeGit.run(["rev-parse", "--verify", "HEAD"], cwd: node.path)
        let ref = WorktreeGit.run(["show-ref", "--verify", "--hash", saved.ref], cwd: node.path)
        guard (isUnborn(node.head) ? head.status != 0 : head.out == node.head + "\n"),
              ref.status == 0, ref.out == saved.commit + "\n",
              try rawTree(node, store: false) == saved.raw,
              fingerprint(saved.index, hash: nil) == saved.indexState else { throw snapshotChanged }
    }

    static func snapshot(_ node: WorktreeNode, temporaryDirectory: URL = FileManager.default.temporaryDirectory) throws -> [String] {
        let saved = try saveWork(node, temporaryDirectory: temporaryDirectory)
        try validate(saved, node: node)
        return saved.raw.omitted
    }

    private static func saveWork(_ node: WorktreeNode, temporaryDirectory: URL = FileManager.default.temporaryDirectory) throws -> SavedWork {
        let fm = FileManager.default
        let tmp = temporaryDirectory.appendingPathComponent("cala-index-" + UUID().uuidString)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: tmp) }
        let index = tmp.appendingPathComponent("index")
        var env = backupIdentity
        env["GIT_INDEX_FILE"] = index.path
        let options = ["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-c", "core.untrackedCache=false",
                       "-c", "core.splitIndex=false", "-c", "add.ignoreErrors=false"]
        func git(_ args: [String], input: Data? = nil) throws -> String {
            let r = WorktreeGit.runData(options + args, cwd: node.path, timeout: 300, input: input, extraEnv: env)
            guard r.status == 0, readWarning(r.err) == nil, let value = String(data: r.out, encoding: .utf8) else {
                throw WorktreeCleanupError(message: gitMessage(r.err, or: "No se pudo guardar la instantánea."))
            }
            return value.hasSuffix("\n") ? String(value.dropLast()) : value
        }

        // Resolve the real index before setting GIT_INDEX_FILE, including for linked worktrees.
        let location = WorktreeGit.run(["rev-parse", "--path-format=absolute", "--git-path", "index"], cwd: node.path)
        guard location.status == 0, location.out.hasPrefix("/"), location.out.hasSuffix("\n") else {
            throw WorktreeCleanupError(message: gitMessage(location.err, or: "No se pudo localizar el índice de Git."))
        }
        let original = String(location.out.dropLast())
        let unborn = isUnborn(node.head)
        var parents: [String] = []
        if unborn {
            let branch = try git(["symbolic-ref", "HEAD"])
            let missing = WorktreeGit.run(["show-ref", "--exists", branch], cwd: node.path)
            guard missing.status == 2 else { throw WorktreeCleanupError(message: "No se pudo confirmar que la rama esté vacía.") }
        } else {
            guard try git(["rev-parse", "--verify", "HEAD^{commit}"]) == node.head else {
                throw WorktreeCleanupError(message: "La copia cambió desde que se revisó.")
            }
            parents = ["-p", node.head]
        }
        let indexBefore = fingerprint(original, hash: nil)
        if isRegularFile(original) {
            try fm.copyItem(atPath: original, toPath: index.path)
        } else if !unborn || pathExists(original) || errno != ENOENT {
            throw WorktreeCleanupError(message: "No se pudo leer el índice de Git.")
        }

        let staged = try git(["write-tree"])
        let raw = try rawTree(node, store: true)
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
                let savedIndex = try git(["commit-tree", staged] + parents + ["-m", "Cala: índice de " + node.name])
                parents += ["-p", savedIndex]
            }
        }
        let sha = try git(["commit-tree", tree] + parents + ["-m", "Cala: trabajo de " + node.name + " antes de la Papelera"])
        guard fingerprint(original, hash: nil) == indexBefore else {
            throw WorktreeCleanupError(message: "El índice de Git cambió durante la instantánea.")
        }
        let ref = "refs/cala-backups/work/" + refSafe(node.name) + "-" + sha.prefix(8)
        let r = WorktreeGit.run(["update-ref", "--no-deref", ref, sha, ""], cwd: node.path)
        guard r.status == 0 else { throw WorktreeCleanupError(message: gitMessage(r.err, or: "No se pudo guardar la instantánea.")) }
        return SavedWork(raw: raw, index: original, indexState: indexBefore, ref: ref, commit: sha)
    }

    /// `--force` only when the worktree has changes git would refuse to drop: anything but ignored ("!!") generated
    /// files. An untracked generated file (.DS_Store) needs it too; the check just before removal saw no other.
    static func needsForce(_ node: WorktreeNode) -> Bool {
        node.changes.contains { $0.kind != .generated || $0.status != "!!" }
    }

    /// Everything that is not generated, with its fingerprint, and the orphan commits, of the node and every descendant.
    private static func lossSignature(_ node: WorktreeNode, withDescendants: Bool = true) -> Set<String> {
        var s = Set<String>()
        for n in [node] + (withDescendants ? descendants(node) : []) {
            let p = realPath(n.path)
            if n.orphanCommits > 0 {
                s.insert(p + "\0orphans\0" + n.head + "\0\(n.orphanCommits)\0" + n.orphanTips.sorted().joined(separator: ","))
            }
            for c in n.changes where c.kind != .generated {
                s.insert(p + "\0" + c.path + "\0" + c.status + "\0" + c.kind.rawValue + "\0" + c.fingerprint)
            }
        }
        return s
    }

    // MARK: Dependencies and caches

    /// Install markers a package manager writes inside `node_modules` when an install finishes (pnpm, npm, Yarn
    /// Berry, Yarn classic).
    static let nodeModulesMarkers = [".modules.yaml", ".package-lock.json", ".yarn-state.yml", ".yarn-integrity"]
    static let nodeLockfiles = ["package-lock.json", "npm-shrinkwrap.json", "pnpm-lock.yaml", "yarn.lock", "bun.lockb", "bun.lock"]
    /// Files next to a Python cache that say the folder is a Python project.
    static let pythonProjectFiles = ["pyproject.toml", "setup.py", "setup.cfg", "pytest.ini", "tox.ini", "mypy.ini",
                                     "ruff.toml", ".ruff.toml", "requirements.txt"]
    /// Seconds a file in `node_modules` may be newer than the install marker and still count as part of the install.
    /// A variable only so tests can check edits made right after an install without waiting.
    static var installSlack: TimeInterval = 2

    /// What a walk of a folder found: a git checkout inside, a folder it could not read and, for `node_modules`, its
    /// install marker and whether a package file was changed after the install.
    struct TreeInfo: Equatable {
        var identity: WorktreeDirectoryID?
        var hasGit = false
        var unreadable = false
        var marker: String? = nil
        var handEdited = false
    }

    /// Walks `dir` without following symlinks. For `node_modules`: a file in a package folder changed after the install
    /// marker was written means someone edited the install by hand. Package folders are the ones not starting with a
    /// dot, plus pnpm's `.pnpm/<package>/…` (where pnpm keeps the real files) and `.pnpm_patches`; other dot folders
    /// (`.cache`, `.bin`, `.vite`) are tool output. "Changed" is the modification time or the status change time
    /// (`ctime`, which `cp -p`, `touch -t` or an unpacked archive cannot set back); a status change alone is ignored on
    /// a file with other hard links, because pnpm and Yarn link the same file into other projects. An edit made before
    /// a later reinstall cannot be told from the install. Without a marker nothing can be compared, so nothing counts
    /// as edited (and the folder is not emptied).
    static func inspectTree(_ dir: String, nodeModules: Bool) -> TreeInfo {
        var info = TreeInfo(identity: WorktreeDirectoryID.read(dir))
        var markerTime: TimeInterval?
        if nodeModules, let m = nodeModulesMarkers.map({ dir + "/" + $0 }).first(where: isRegularFile) {
            info.marker = m
            var st = stat()
            if lstat(m, &st) == 0 { markerTime = max(seconds(st.st_mtimespec), seconds(st.st_ctimespec)) }
        }
        // npm records the installed package roots (including scoped packages and workspace links).
        var npmPackages = Set<String>()
        if let marker = info.marker, marker.hasSuffix("/.package-lock.json"), fileSize(marker) <= 32_000_000,
           let data = FileManager.default.contents(atPath: marker),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let packages = json["packages"] as? [String: Any] {
            npmPackages = Set(packages.keys)
        }
        walk(dir, noStat: markerTime == nil) { path, ftsInfo, st in
            if info.hasGit && (markerTime == nil || info.handEdited) { return false }
            if ftsInfo == FTS_DNR || ftsInfo == FTS_ERR || ftsInfo == FTS_NS { info.unreadable = true; return false }
            guard path != dir, let rel = relative(path, to: dir) else { return true }
            let comps = rel.split(separator: "/")
            if comps.last == ".git" { info.hasGit = true; return false }
            if nodeModules, let top = comps.first {
                let scoped = top.hasPrefix("@")
                let isPackageRoot = comps.count == (scoped ? 2 : 1)
                if comps.count == 1 && nodeModulesMarkers.contains(rel) {
                    if !isRegularFile(path) { info.handEdited = true }
                } else if comps.count == 1 && top.hasPrefix(".") {
                    let cacheDirs = [".bin", ".cache", ".vite", ".pnpm", ".pnpm_patches"]
                    if ftsInfo != FTS_D || !cacheDirs.contains(rel) || rel == ".pnpm_patches" { info.handEdited = true }
                } else if isPackageRoot && !top.hasPrefix(".") {
                    if ftsInfo != FTS_D && ftsInfo != FTS_SL { info.handEdited = true }
                    if let marker = info.marker {
                        let pnpmLink = marker.hasSuffix("/.modules.yaml") && ftsInfo == FTS_SL &&
                            realPath(path).hasPrefix(dir + "/.pnpm/")
                        if !npmPackages.contains("node_modules/" + rel) && !pnpmLink { info.handEdited = true }
                    }
                } else if scoped && comps.count == 1 && ftsInfo != FTS_D {
                    info.handEdited = true
                }
            }
            if ftsInfo == FTS_D { return true }
            if let markerTime, !info.handEdited, ftsInfo == FTS_F, let st, path != info.marker, isPackageFile(comps) {
                let limit = markerTime + installSlack
                if seconds(st.st_mtimespec) > limit || (seconds(st.st_ctimespec) > limit && st.st_nlink <= 1) {
                    info.handEdited = true
                }
            }
            return false
        }
        if info.identity != WorktreeDirectoryID.read(dir) { info.unreadable = true }
        return info
    }

    /// A file of an installed package inside node_modules (relative path components), not tool output.
    private static func isPackageFile(_ comps: [Substring]) -> Bool {
        guard let top = comps.first else { return false }
        if top == ".pnpm" { return comps.count >= 3 }
        if top == ".pnpm_patches" { return comps.count >= 2 }
        return !top.hasPrefix(".") && comps.count >= 2
    }

    private static func seconds(_ t: timespec) -> TimeInterval { TimeInterval(t.tv_sec) + TimeInterval(t.tv_nsec) / 1e9 }

    /// "a/node_modules" for "a/node_modules/" or "a/node_modules/x/y.js": the outermost node_modules of a path.
    static func nodeModulesRoot(_ path: String) -> String? {
        let comps = (path.hasSuffix("/") ? String(path.dropLast()) : path).split(separator: "/")
        guard let i = comps.firstIndex(of: "node_modules") else { return nil }
        return comps[...i].joined(separator: "/")
    }

    /// Ignored folders git reports itself (`!! dir/`) that an install or a build recreates, each next to the tracked
    /// file that recreates it: `node_modules` (package.json, a lockfile here or above, the install marker, not edited
    /// by hand), `.next`, `.nuxt`, `.output`, `.svelte-kit`, `.angular`, `.turbo/cache`, `.parcel-cache`, `.vercel/output`
    /// (their tool's config or dependency), SwiftPM's `.build` (Package.swift, CACHEDIR.TAG), Cargo's `target`
    /// (Cargo.toml, CACHEDIR.TAG) and Python caches. Each must be a real folder (no symlink on the way), hold no inner
    /// worktree and no git checkout, and be fully readable. Never `.venv`, `build`, `dist`, `out`, `.cache`, `.wrangler`,
    /// `vendor`, `Pods` or Gradle and Maven output.
    static func regenerableDirs(wt: String, ignored: [String], tracked: Set<String>, childRels: [String],
                                        nodeModules: (String) -> TreeInfo) -> [WorktreeRegenerableDir] {
        var out: [WorktreeRegenerableDir] = []
        var pyDirsCache: Set<String>?
        func pyDirs() -> Set<String> {
            if let pyDirsCache { return pyDirsCache }
            let dirs = Set(tracked.filter { $0.hasSuffix(".py") }.map { ($0 as NSString).deletingLastPathComponent })
            pyDirsCache = dirs
            return dirs
        }
        for rel in ignored.sorted() {
            let parent = (rel as NSString).deletingLastPathComponent
            let name = (rel as NSString).lastPathComponent
            func at(_ file: String) -> String { parent.isEmpty ? file : parent + "/" + file }
            func trackedHere(_ files: [String]) -> Bool { files.contains { tracked.contains(at($0)) } }
            func configs(_ base: String, _ exts: [String]) -> [String] { exts.map { base + "." + $0 } }
            let js = ["js", "mjs", "cjs", "ts", "mts"]
            func tool(_ files: [String], deps: [String]) -> Bool {
                trackedHere(files) || dependsOn(wt: wt, packageJSON: at("package.json"), tracked: tracked, any: deps)
            }
            var target = rel, kind = name, marker: String?
            let ok: Bool
            switch name {
            case "node_modules":
                let info = nodeModules(rel)
                ok = trackedHere(["package.json"]) && lockfileTracked(from: parent, tracked: tracked)
                    && info.marker != nil && !info.handEdited && !info.hasGit && !info.unreadable
                marker = info.marker
            case ".next": ok = tool(configs("next.config", js), deps: ["next"])
            case ".nuxt": ok = tool(configs("nuxt.config", js), deps: ["nuxt"])
            case ".output": ok = tool(configs("nuxt.config", js) + configs("nitro.config", js), deps: ["nuxt", "nitropack", "nitro"])
            case ".svelte-kit": ok = tool(configs("svelte.config", js), deps: ["@sveltejs/kit"])
            case ".angular": ok = tool(["angular.json"], deps: ["@angular/cli", "@angular/core"])
            case ".turbo", "cache":
                // Only Turborepo's cache: `.turbo/config.json` links the repository to a remote cache and stays.
                let turbo = name == ".turbo" ? rel : parent
                guard (turbo as NSString).lastPathComponent == ".turbo" else { continue }
                target = turbo + "/cache"; kind = ".turbo/cache"
                let root = (turbo as NSString).deletingLastPathComponent
                let json = root.isEmpty ? "turbo.json" : root + "/turbo.json"
                ok = tracked.contains(json) || dependsOn(wt: wt, packageJSON: root.isEmpty ? "package.json" : root + "/package.json",
                                                        tracked: tracked, any: ["turbo"])
            case ".parcel-cache": ok = tool([".parcelrc"], deps: ["parcel"])
            case ".vercel", "output":
                // `.vercel/` ignored whole (it also holds the project link, which stays) or `.vercel/output/` itself.
                let vercel = name == ".vercel" ? rel : parent
                guard (vercel as NSString).lastPathComponent == ".vercel" else { continue }
                target = vercel + "/output"; kind = ".vercel/output"
                let root = (vercel as NSString).deletingLastPathComponent
                ok = tracked.contains(root.isEmpty ? "vercel.json" : root + "/vercel.json") || isRegularFile(wt + "/" + vercel + "/project.json")
            case ".build":
                kind = "Swift .build"
                ok = trackedHere(["Package.swift"]) && isRegularFile(wt + "/" + rel + "/CACHEDIR.TAG")
            case "target":
                kind = "Rust target"
                ok = trackedHere(["Cargo.toml"]) && isRegularFile(wt + "/" + rel + "/CACHEDIR.TAG")
            case "__pycache__": ok = pyDirs().contains(parent)
            case ".pytest_cache", ".mypy_cache", ".ruff_cache":
                ok = isRegularFile(wt + "/" + rel + "/CACHEDIR.TAG") && (trackedHere(pythonProjectFiles) || pyDirs().contains(parent))
            case ".tox": ok = trackedHere(["tox.ini", "pyproject.toml", "setup.cfg"])
            case ".nox": ok = trackedHere(["noxfile.py"])
            default: continue
            }
            guard ok, realDirectoryChain(wt: wt, rel: target) else { continue }
            guard !tracked.contains(where: { $0 == target || $0.hasPrefix(target + "/") }),
                  !childRels.contains(where: { $0 == target || $0.hasPrefix(target + "/") || target.hasPrefix($0 + "/") })
            else { continue }
            let info = name == "node_modules" ? nodeModules(rel) : inspectTree(wt + "/" + target, nodeModules: false)
            guard let identity = info.identity, identity == WorktreeDirectoryID.read(wt + "/" + target),
                  !info.hasGit, !info.unreadable else { continue }
            guard !out.contains(where: { $0.path == wt + "/" + target }) else { continue }
            out.append(WorktreeRegenerableDir(path: wt + "/" + target, kind: kind, marker: marker, identity: identity))
        }
        return out
    }

    /// A lockfile tracked in `dir` or a folder above it (a workspace's lockfile sits at its root).
    private static func lockfileTracked(from dir: String, tracked: Set<String>) -> Bool {
        var d = dir
        while true {
            if nodeLockfiles.contains(where: { tracked.contains(d.isEmpty ? $0 : d + "/" + $0) }) { return true }
            if d.isEmpty { return false }
            d = (d as NSString).deletingLastPathComponent
        }
    }

    /// The tracked package.json lists one of `any` in its dependencies or devDependencies.
    private static func dependsOn(wt: String, packageJSON: String, tracked: Set<String>, any names: [String]) -> Bool {
        guard tracked.contains(packageJSON), fileSize(wt + "/" + packageJSON) < 4_000_000,
              let data = FileManager.default.contents(atPath: wt + "/" + packageJSON),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        for key in ["dependencies", "devDependencies"] {
            if let deps = obj[key] as? [String: Any], names.contains(where: { deps[$0] != nil }) { return true }
        }
        return false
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
    /// disk as the main repository, outside every worktree, and cleaned before each scan. nil when it cannot be found.
    static let stagingName = "cala-emptying"
    static func stagingRoot(worktree: String) -> String? {
        let r = WorktreeGit.run(["rev-parse", "--path-format=absolute", "--git-dir"], cwd: worktree, timeout: 30)
        guard r.status == 0, r.out.hasPrefix("/"), r.out.hasSuffix("\n") else { return nil }
        let dir = String(r.out.dropLast())
        guard isRealDirectory(dir) else { return nil }
        return dir + "/" + stagingName
    }

    private struct StagingRecord: Codable {
        let identity: WorktreeDirectoryID
        let original: String
    }

    private static func registration(_ name: String) -> String { "com.cala.emptying." + name }

    /// The private staging directory may predate Cala. Only UUID entries registered on this particular
    /// directory, with the inspected identity and no open path, are eligible for crash recovery.
    static func clearStaging(commonDir: String, busyDirs: [String]?) -> [String] {
        guard let busyDirs else { return [] }
        let busy = busyDirs.map(realPath)
        let base = commonDir + "/worktrees"
        let linked = isRealDirectory(base) ? (try? FileManager.default.contentsOfDirectory(atPath: base)) ?? [] : []
        var left: [String] = []
        for components in [[]] + linked.map({ ["worktrees", $0] }) {
            let parts = components + [stagingName]
            let root = ([commonDir] + parts).joined(separator: "/")
            let fd = openNoFollow(commonDir, parts[...])
            guard fd >= 0 else { continue }
            defer { close(fd) }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { continue }
            for name in (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? [] where UUID(uuidString: name) != nil {
                let key = registration(name)
                var bytes = [UInt8](repeating: 0, count: 8192)
                let length = fgetxattr(fd, key, &bytes, bytes.count, 0, 0)
                guard length > 0, let record = try? JSONDecoder().decode(StagingRecord.self, from: Data(bytes[..<length])) else { continue }
                let path = root + "/" + name
                if busy.contains(where: { $0 == path || $0.hasPrefix(path + "/") || $0 == record.original || $0.hasPrefix(record.original + "/") }) {
                    left.append(path + ": in use")
                    continue
                }
                if let problem = removeTree(at: fd, name, expected: record.identity) {
                    left.append(path + ": " + problem)
                } else { _ = fremovexattr(fd, key, 0) }
            }
        }
        return left
    }

    /// Hook for tests: runs right before each folder is emptied, after the last check.
    static var beforeEmptyHook: ((String) -> Void)?

    /// A folder taken out of the worktree, or one that has to be deleted where it is.
    enum Staged {
        /// Renamed into the staging folder under this name.
        case moved(stagingRoot: String, name: String, identity: WorktreeDirectoryID)
        /// Could not be moved (another disk): its install marker is already gone, the folder is deleted in place.
        case inPlace(WorktreeRegenerableDir, worktree: String)
    }

    /// Step one of emptying a folder: opens every folder on the way without following symlinks (so a folder swapped
    /// for a symlink after the check is refused, or only the symlink itself is moved), then renames it in one step into
    /// the staging folder. If that is not possible, its install marker is deleted, so a half-deleted folder is never
    /// taken for a complete install.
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
        func stillDisposable(at path: String) -> Bool {
            guard dir.kind == "node_modules" else { return true }
            let info = inspectTree(path, nodeModules: true)
            return info.identity == expected && info.marker != nil && !info.hasGit && !info.handEdited && !info.unreadable
        }
        if let stagingRoot {
            _ = mkdir(stagingRoot, 0o700)
            let target = open(stagingRoot, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if target >= 0 {
                defer { close(target) }
                guard flock(target, LOCK_EX | LOCK_NB) == 0 else { return .failure(changed) }
                let staged = UUID().uuidString
                let key = registration(staged)
                guard let record = try? JSONEncoder().encode(StagingRecord(identity: expected, original: dir.path))
                else { return .failure(.init(message: "No se pudo registrar la carpeta para el vaciado.")) }
                if renameatx_np(parent, name, target, staged, UInt32(RENAME_EXCL)) == 0 {
                    guard fstatat(target, staged, &st, AT_SYMLINK_NOFOLLOW) == 0, WorktreeDirectoryID(st) == expected,
                          stillDisposable(at: stagingRoot + "/" + staged),
                          record.withUnsafeBytes({ fsetxattr(target, key, $0.baseAddress, $0.count, 0, XATTR_CREATE) }) == 0 else {
                        if renameatx_np(target, staged, parent, name, UInt32(RENAME_EXCL)) != 0 {
                            return .failure(.init(message: "La carpeta cambió. Se conservó en " + stagingRoot + "/" + staged))
                        }
                        return .failure(changed)
                    }
                    return .success(.moved(stagingRoot: stagingRoot, name: staged, identity: expected))
                }
            }
        }
        guard stillDisposable(at: dir.path) else { return .failure(changed) }
        if let marker = dir.marker, (marker as NSString).deletingLastPathComponent == dir.path {
            let inside = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard inside >= 0 else { return .failure(changed) }
            defer { close(inside) }
            guard fstat(inside, &st) == 0, WorktreeDirectoryID(st) == expected else { return .failure(changed) }
            if unlinkat(inside, (marker as NSString).lastPathComponent, 0) != 0 && errno != ENOENT {
                return .failure(WorktreeCleanupError(message: tagFile + errnoText()))
            }
        }
        return .success(.inPlace(dir, worktree: worktree))
    }

    /// Step two: deletes a staged folder, never following a symlink. A folder already out of the worktree that cannot
    /// be fully deleted is reported; the next scan tries again.
    static func finish(_ staged: Staged) -> String? {
        let leftover = "moved out of the copy but could not be deleted; Cala tries again on the next scan"
        switch staged {
        case .moved(let root, let name, let expected):
            let fd = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return leftover + " (" + errnoText() + ")" }
            defer { close(fd) }
            if let error = removeTree(at: fd, name, expected: expected) { return leftover + " (" + error + ")" }
            _ = fremovexattr(fd, registration(name), 0)
            return nil
        case .inPlace(let dir, let worktree):
            let changed = "the folder changed since it was checked"
            guard let rel = relative(dir.path, to: worktree) else { return changed }
            let comps = rel.split(separator: "/").map(String.init)
            guard let name = comps.last else { return changed }
            let parent = openNoFollow(worktree, comps.dropLast())
            guard parent >= 0 else { return changed }
            defer { close(parent) }
            return removeTree(at: parent, name, expected: dir.identity).map { tagFile + $0 }
        }
    }

    /// Deletes one regenerable folder now (both steps). Never runs an install.
    static func discard(_ dir: WorktreeRegenerableDir, worktree: String, stagingRoot: String?) -> String? {
        switch stage(dir, worktree: worktree, stagingRoot: stagingRoot) {
        case .failure(let e): return e.message
        case .success(let staged): return finish(staged)
        }
    }

    /// Takes every folder out first, then deletes them: a copy is never left with some folders emptied and others
    /// still being deleted. Returns the problems by folder path; `halfDeleted`: the folder was being deleted in place
    /// and part of it is still inside the copy.
    @discardableResult
    static func discardAll(_ dirs: [WorktreeRegenerableDir], worktree: String,
                           stagingRoot: String?) -> [String: (message: String, halfDeleted: Bool)] {
        var staged: [(String, Staged)] = [], problems: [String: (message: String, halfDeleted: Bool)] = [:]
        for dir in dirs {
            beforeEmptyHook?(dir.path)
            switch stage(dir, worktree: worktree, stagingRoot: stagingRoot) {
            case .failure(let e): problems[dir.path] = (e.message, false)
            case .success(let s): staged.append((dir.path, s))
            }
        }
        for (path, s) in staged {
            if let e = finish(s) {
                if case .inPlace = s { problems[path] = (e, true) } else { problems[path] = (e, false) }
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
        guard current.head == node.head, current.branch == node.branch,
              Set(descendants(current).map(\.path)) == Set(descendants(node).map { realPath($0.path) }) else { return ([], [changed]) }
        for v in [node.groupVerdict, current.groupVerdict] where !v.allowsEmptying {
            return ([], [node.name + ": " + (removalBlocker(v, trashing: true) ?? "cannot be emptied")])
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
        var fd = open(base, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        for c in components where fd >= 0 {
            let next = openat(fd, c, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            close(fd)
            fd = next
        }
        return fd
    }

    /// Deletes `name` inside the folder `parent` and everything below it through file descriptors: a symlink is
    /// removed, never followed, and a folder swapped for a symlink midway cannot be opened. nil = gone.
    static func removeTree(at parent: Int32, _ name: String, expected: WorktreeDirectoryID? = nil) -> String? {
        name.withCString { removeTree(at: parent, cName: $0, expected: expected) }
    }

    private static func removeTree(at parent: Int32, cName: UnsafePointer<CChar>, expected: WorktreeDirectoryID? = nil) -> String? {
        var st = stat()
        guard fstatat(parent, cName, &st, AT_SYMLINK_NOFOLLOW) == 0 else { return errno == ENOENT ? nil : errnoText() }
        if let expected, WorktreeDirectoryID(st) != expected { return "the folder changed since it was checked" }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            return unlinkat(parent, cName, 0) == 0 || errno == ENOENT ? nil : errnoText()
        }
        let fd = openat(parent, cName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return errnoText() }
        var parentInfo = stat(), childInfo = stat()
        guard fstat(parent, &parentInfo) == 0, fstat(fd, &childInfo) == 0, parentInfo.st_dev == childInfo.st_dev,
              WorktreeDirectoryID(st) == WorktreeDirectoryID(childInfo) else {
            close(fd)
            return "No se pudo comprobar que la carpeta esté en el mismo volumen."
        }
        guard let dir = fdopendir(fd) else { let e = errnoText(); close(fd); return e }
        var names: [[CChar]] = []
        while let ent = readdir(dir) {
            let len = Int(ent.pointee.d_namlen)
            let name = withUnsafeBytes(of: ent.pointee.d_name) { raw in Array(raw.bindMemory(to: CChar.self).prefix(len)) + [0] }
            if name == [46, 0] || name == [46, 46, 0] { continue }
            names.append(name)
        }
        var first: String?
        for n in names {
            let e = n.withUnsafeBufferPointer { removeTree(at: fd, cName: $0.baseAddress!) }
            if first == nil { first = e }
        }
        defer { closedir(dir) }
        guard fstatat(parent, cName, &st, AT_SYMLINK_NOFOLLOW) == 0, WorktreeDirectoryID(st) == WorktreeDirectoryID(childInfo) else { return "the folder changed since it was checked" }
        if unlinkat(parent, cName, AT_REMOVEDIR) != 0 && errno != ENOENT { return first ?? errnoText() }
        return first
    }

    private static func errnoText() -> String { String(cString: strerror(errno)) }

    // MARK: Activity

    /// The last commit's time, and the newest of it, the worktree's index and its HEAD reflog (a checkout, a commit,
    /// a staged file all move one of them).
    static func recentActivity(wt: String, admin: String?) -> (commit: Date?, newest: Date?) {
        let r = WorktreeGit.run(["log", "-1", "--format=%ct"], cwd: wt, timeout: 30)
        let commit = r.status == 0 ? TimeInterval(r.out.trimmingCharacters(in: .whitespacesAndNewlines)).map { Date(timeIntervalSince1970: $0) } : nil
        var dates = [commit]
        if let admin { for f in ["index", "logs/HEAD"] { dates.append(modificationTime(admin + "/" + f).map { Date(timeIntervalSince1970: $0) }) } }
        return (commit, dates.compactMap { $0 }.max())
    }

    // MARK: Prune

    /// Removes only the admin folders of the given prunable entries, after checking each one again. Never a global
    /// prune. Commits only the entry keeps (detached HEAD, its HEAD reflog) are saved in refs/cala-backups first.
    static func prune(_ entries: [WorktreePrunable], repoRoot: String) -> [String: String?] {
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
            guard let e = ctx.entries.dropFirst().first(where: { $0.path == x.path }) else { fail("not in the worktree list anymore"); continue }
            // Cala's own Trash lock is the only lock lifted here, and only when the entry was listed as such.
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
            guard let log = ctx.reflog(gitDir: admin),
                  let orphans = ctx.orphans(head: e.head, detached: e.branch == nil, reflog: log) else { fail("could not check commits"); continue }
            if orphans.count > 0 {
                if case .failure(let err) = keepOrphans(name: (x.path as NSString).lastPathComponent, head: e.head,
                                                         tips: orphans.tips, repo: ctx.mainPath) {
                    fail(err.message); continue
                }
            }
            if trashLocked {
                let r = WorktreeGit.run(["worktree", "unlock", x.path], cwd: ctx.mainPath, timeout: 30)
                guard r.status == 0 else { fail(gitMessage(r.err, or: "could not unlock the worktree")); continue }
            }
            do {
                try FileManager.default.removeItem(atPath: admin)
                result.updateValue(nil, forKey: x.path)
            } catch {
                fail(tagFile + error.localizedDescription)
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

    static func relative(_ path: String, to base: String) -> String? {
        let b = base.hasSuffix("/") ? base : base + "/"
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
        let fd = open(p, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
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
        var out = String(s.unicodeScalars.map { bad.contains($0) ? "-" : Character($0) })
        while out.hasPrefix(".") { out.removeFirst() }
        while out.contains("..") { out = out.replacingOccurrences(of: "..", with: ".") }
        if out.hasSuffix(".lock") { out += "-" }
        return out.isEmpty ? "worktree" : out
    }

    /// Physical walk (never follows symlinks, stays on one device). `visit` returns whether to enter a folder.
    /// `noStat`: folders only matter (files come as FTS_NSOK without a stat), much faster on big trees.
    static func walk(_ root: String, noStat: Bool = false, _ visit: (_ path: String, _ info: Int32, _ st: stat?) -> Bool) {
        guard let c = strdup(root) else { _ = visit(root, FTS_ERR, nil); return }
        defer { free(c) }
        var argv: [UnsafeMutablePointer<CChar>?] = [c, nil]
        guard let fts = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV | (noStat ? FTS_NOSTAT : 0), nil) else {
            _ = visit(root, FTS_ERR, nil)
            return
        }
        defer { fts_close(fts) }
        while true {
            errno = 0
            guard let ent = fts_read(fts) else {
                if errno != 0 { _ = visit(root, FTS_ERR, nil) }
                return
            }
            let info = Int32(ent.pointee.fts_info)
            if info == FTS_DP { continue }
            let path = String(cString: ent.pointee.fts_path)
            let st: stat? = (info == FTS_NS || info == FTS_NSOK) ? nil : ent.pointee.fts_statp?.pointee
            let enter = visit(path, info, st)
            if info == FTS_D && !enter { fts_set(fts, ent, FTS_SKIP) }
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

    static func load(_ repoRoot: String) -> Result<RepoContext, WorktreeCleanupError> {
        let root = WorktreeCleanupCore.realPath(repoRoot)
        var list = WorktreeGit.run(["worktree", "list", "--porcelain", "-z"], cwd: root)
        var z = true
        if list.status != 0 { list = WorktreeGit.run(["worktree", "list", "--porcelain"], cwd: root); z = false }
        guard list.status == 0 else { return .failure(WorktreeCleanupError(message: firstErr(list.err, "git worktree list failed"))) }
        let entries = parseList(list.out, nulSeparated: z)
        guard let main = entries.first else { return .failure(WorktreeCleanupError(message: "no worktrees listed")) }
        let cd = WorktreeGit.run(["rev-parse", "--path-format=absolute", "--git-common-dir"], cwd: root)
        guard cd.status == 0, cd.out.hasPrefix("/"), cd.out.hasSuffix("\n") else {
            return .failure(WorktreeCleanupError(message: firstErr(cd.err, "git rev-parse failed")))
        }
        let commonDir = WorktreeCleanupCore.realPath(String(cd.out.dropLast()))
        func refExists(_ ref: String) -> Bool {
            WorktreeGit.run(["rev-parse", "--verify", "--quiet", ref + "^{commit}"], cwd: root, timeout: 30).status == 0
        }
        var mainBranch: String?
        let oh = WorktreeGit.run(["symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"], cwd: root, timeout: 30)
        let ohRef = oh.out.trimmingCharacters(in: .whitespacesAndNewlines)
        if oh.status == 0, ohRef.hasPrefix("refs/remotes/origin/") { mainBranch = String(ohRef.dropFirst("refs/remotes/origin/".count)) }
        if mainBranch == nil { mainBranch = ["main", "master"].first { refExists("refs/heads/" + $0) } }
        // Not found: nothing counts as merged ("main" is only a label; the current branch is never taken for it).
        let mb = mainBranch ?? "main"
        let remotes = WorktreeGit.run(["for-each-ref", "--count=1", "--format=%(refname)", "refs/remotes"], cwd: root, timeout: 30)
        return .success(RepoContext(
            mainPath: main.path, commonDir: commonDir, mainBranch: mb, entries: entries,
            hasLocalMain: refExists("refs/heads/" + mb), hasOriginMain: refExists("refs/remotes/origin/" + mb),
            hasRemotes: remotes.status == 0 && !remotes.out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            branchReflogCommits: readBranchReflogs(commonDir)))
    }

    private static func readBranchReflogs(_ commonDir: String) -> Set<String> {
        var out = Set<String>()
        let root = commonDir + "/logs/refs/heads"
        guard let e = FileManager.default.enumerator(atPath: root) else { return out }
        while let rel = e.nextObject() as? String {
            guard let text = try? String(contentsOfFile: root + "/" + rel, encoding: .utf8) else { continue }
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
        let base = commonDir + "/worktrees"
        let fm = FileManager.default
        let target = (path as NSString).standardizingPath
        let real = WorktreeCleanupCore.realPath(path)
        for id in ((try? fm.contentsOfDirectory(atPath: base)) ?? []).sorted() {
            let admin = base + "/" + id
            guard let raw = try? String(contentsOfFile: admin + "/gitdir", encoding: .utf8) else { continue }
            var g = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !g.hasPrefix("/") { g = admin + "/" + g }
            g = (g as NSString).standardizingPath
            guard g.hasSuffix("/.git") else { continue }
            let wt = String(g.dropLast(5))
            if wt == target || wt == real || WorktreeCleanupCore.realPath(wt) == real { return admin }
        }
        return nil
    }

    func isInMain(_ head: String) -> Bool {
        for ref in [hasLocalMain ? "refs/heads/" + mainBranch : nil, hasOriginMain ? "refs/remotes/origin/" + mainBranch : nil].compactMap({ $0 }) {
            if WorktreeGit.run(["merge-base", "--is-ancestor", head, ref], cwd: mainPath, timeout: 60).status == 0 { return true }
        }
        return false
    }

    func onRemote(_ head: String) -> Bool? {
        guard hasRemotes else { return nil }
        let r = WorktreeGit.run(["for-each-ref", "--count=1", "--contains", head, "--format=%(refname)", "refs/remotes"], cwd: mainPath, timeout: 60)
        guard r.status == 0 else { return nil }
        return !r.out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Commits this worktree's HEAD reflog says were made here (commit, amend, merge, cherry-pick, revert), newest
    /// first, plus the steps of a rebase that ended with HEAD detached. Checkouts, resets and the steps of a rebase
    /// that returned to a branch are not work of their own. Commits made on a branch are dropped later through the
    /// branch reflogs, so what stays is what was committed while detached. nil when git could not read it.
    func reflog(worktree: String) -> [String]? {
        parseReflog(WorktreeGit.run(["reflog", "show", "--format=%H%x09%gs", "HEAD"], cwd: worktree, timeout: 60))
    }

    /// The same for an entry whose folder is gone, read through its admin folder.
    func reflog(gitDir: String) -> [String]? {
        parseReflog(WorktreeGit.run(["--git-dir=" + gitDir, "reflog", "show", "--format=%H%x09%gs", "HEAD"], cwd: mainPath, timeout: 60))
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
    func orphans(head: String, detached: Bool, reflog: [String]) -> (count: Int, tips: [String])? {
        var candidates: [String] = [], seen = Set<String>()
        if detached, !head.isEmpty, seen.insert(head).inserted { candidates.append(head) }
        for c in reflog where !branchReflogCommits.contains(c) && seen.insert(c).inserted { candidates.append(c) }
        guard !candidates.isEmpty else { return (0, []) }
        let r = WorktreeGit.run(["rev-list", "--ignore-missing"] + candidates + ["--not", "--branches", "--remotes", "--tags"],
                                cwd: mainPath, timeout: 120)
        guard r.status == 0 else { return nil }
        let lost = Set(r.out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
        guard !lost.isEmpty else { return (0, []) }
        var tips = candidates.filter(lost.contains)
        if tips.count > 1 {
            let mb = WorktreeGit.run(["merge-base", "--independent"] + tips, cwd: mainPath, timeout: 120)
            let independent = Set(mb.out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) })
            if mb.status == 0, !independent.isEmpty { tips = tips.filter(independent.contains) }
        }
        return (lost.count, tips)
    }

    private static func firstErr(_ s: String, _ fallback: String) -> String {
        WorktreeCleanupCore.gitMessage(s, or: fallback)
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
        return read(url)
    }

    private static func read(_ url: URL) -> [WorktreeTrashRecord] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([WorktreeTrashRecord].self, from: data)) ?? []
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
        let before = read(url)
        var records = before
        change(&records)
        if records != before { try write(records, to: url) }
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
        guard let place = r.trashPath else { return true }
        var st = stat()
        return lstat(place, &st) == 0 || errno != ENOENT
    }
}
