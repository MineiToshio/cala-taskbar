import Foundation

// Worktree cleanup core: classifies every change in each linked worktree of a repository, decides whether removing
// it can lose work, backs up what is unique and removes worktrees inner-first. Foundation only, so the check script
// can compile it on its own. Rule above all: when in doubt the answer is `unique` or `error`, never removable, and
// branches are never deleted.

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

    var needsBackupOrConfirm: Bool { self == .unique }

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
    /// Extra lane config paths (the user's setting, normalized) this node was classified with. Backup and removal
    /// scan again with the same list, so a setting changed meanwhile cannot change what the user confirmed.
    var laneConfigPaths: [String] = []

    var name: String { (path as NSString).lastPathComponent }
}

struct WorktreePrunable: Equatable {
    let path: String
    let reason: String
    let adminDir: String
    let onUnmountedVolume: Bool
    var head: String = ""
    /// Commits only this entry keeps (detached HEAD or its HEAD reflog). Pruning saves them in refs/cala-backups first.
    var orphanCommits: Int = 0
}

struct WorktreeRepoScan: Equatable {
    let repoRoot: String
    let mainBranch: String
    var roots: [WorktreeNode]
    var prunable: [WorktreePrunable]
    /// Set when the repository itself could not be read (then roots and prunable are empty).
    var error: String? = nil
}

struct FileID: Hashable {
    let device: UInt64
    let inode: UInt64
}

struct WorktreeCleanupError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

// MARK: - Git runner

enum WorktreeGit {
    /// `/usr/bin/git` is a shim that pops up the "install developer tools" dialog when they are missing.
    static let available: Bool = {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select"); p.arguments = ["-p"]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }()

    static func run(_ args: [String], cwd: String?, timeout: TimeInterval = 120,
                    input: Data? = nil, extraEnv: [String: String] = [:]) -> (status: Int32, out: String, err: String) {
        let r = runData(args, cwd: cwd, timeout: timeout, input: input, extraEnv: extraEnv)
        return (r.status, String(decoding: r.out, as: UTF8.self), r.err)
    }

    /// `extraEnv` is set after the inherited GIT_* variables are cleared (a temporary GIT_INDEX_FILE, say).
    static func runData(_ args: [String], cwd: String?, timeout: TimeInterval = 120,
                        input: Data? = nil, extraEnv: [String: String] = [:]) -> (status: Int32, out: Data, err: String) {
        guard available else { return (-1, Data(), "git not available") }
        var env = ProcessInfo.processInfo.environment
        for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY",
                    "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_NAMESPACE", "GIT_PREFIX"] { env[key] = nil }
        env["GIT_TERMINAL_PROMPT"] = "0"; env["GIT_OPTIONAL_LOCKS"] = "0"; env["LC_ALL"] = "C"
        for (k, v) in extraEnv { env[k] = v }
        return runProcess("/usr/bin/git", args, cwd: cwd, env: env, timeout: timeout, input: input)
    }

    static func runProcess(_ exe: String, _ args: [String], cwd: String?, env: [String: String]?,
                           timeout: TimeInterval, input: Data? = nil) -> (status: Int32, out: Data, err: String) {
        let p = Process(), o = Pipe(), e = Pipe()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        if let env { p.environment = env }
        if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        p.standardOutput = o; p.standardError = e
        let inPipe = input.map { _ in Pipe() }
        p.standardInput = inPipe ?? FileHandle.nullDevice
        do { try p.run() } catch { return (-1, Data(), "could not run \(exe): \(error.localizedDescription)") }
        var outData = Data(), errData = Data()
        let group = DispatchGroup()
        group.enter(); DispatchQueue.global().async { outData = o.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        group.enter(); DispatchQueue.global().async { errData = e.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        if let input, let inPipe {
            DispatchQueue.global().async {
                try? inPipe.fileHandleForWriting.write(contentsOf: input)
                try? inPipe.fileHandleForWriting.close()
            }
        }
        var timedOut = false
        let killer = DispatchWorkItem { if p.isRunning { timedOut = true; p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        p.waitUntilExit(); group.wait(); killer.cancel()
        var err = String(decoding: errData, as: UTF8.self)
        if timedOut { err = "timed out. " + err }
        let status = p.terminationReason == .exit ? p.terminationStatus : max(1, p.terminationStatus)
        return (status, outData, err)
    }
}

// MARK: - Core

enum WorktreeCleanupCore {
    /// Lane configuration: files each parallel lane rewrites (ports, server env). Losing them loses nothing. The
    /// user can add more (`worktreeLaneConfigPaths`); they are added to these, never replace them.
    static let laneConfigPaths: [String] = [".claude/launch.json", "e2e/server-env.json"]

    /// Why an entry of the user's lane config list is not used.
    enum LaneConfigRejection: Equatable { case absolute, home, folder, invalidComponent, builtIn, duplicate }

    /// The user's extra lane config paths (one setting for every repository) as exact paths relative to the
    /// worktree: trimmed, without a leading "./". Absolute paths, "~", folders ("…/"), ".", ".." or empty components,
    /// the built-in ones and repeats are left out, each with its reason. Blank entries are dropped silently.
    static func checkLaneConfigPaths(_ extra: [String]) -> (accepted: [String], rejected: [(entry: String, reason: LaneConfigRejection)]) {
        var out: [String] = [], rejected: [(String, LaneConfigRejection)] = []
        for raw in extra {
            var p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !p.isEmpty else { continue }
            while p.hasPrefix("./") { p.removeFirst(2) }
            let reason: LaneConfigRejection?
            if p.hasPrefix("/") { reason = .absolute }
            else if p.hasPrefix("~") { reason = .home }
            else if p.isEmpty || p.hasSuffix("/") { reason = .folder }
            else if p.contains("\n") || p.split(separator: "/", omittingEmptySubsequences: false)
                        .contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) { reason = .invalidComponent }
            else if laneConfigPaths.contains(p) { reason = .builtIn }
            else if out.contains(p) { reason = .duplicate }
            else { reason = nil }
            if let reason { rejected.append((raw.trimmingCharacters(in: .whitespacesAndNewlines), reason)) } else { out.append(p) }
        }
        return (out, rejected)
    }

    static func normalizedLaneConfigPaths(_ extra: [String]) -> [String] { checkLaneConfigPaths(extra).accepted }

    /// Ignored folders that only build tools write: generated wherever they appear in the path.
    static let generatedComponents: Set<String> = [
        "node_modules", ".next", ".nuxt", ".turbo", ".build", "DerivedData", ".swiftpm", "__pycache__", ".pytest_cache",
        ".venv", ".gradle", ".parcel-cache", ".wrangler", ".wxt", ".output", ".svelte-kit", ".angular",
        "playwright-report", "test-results",
    ]
    /// Names people also give their own folders: generated only when git reports that ignored folder itself.
    static let ambiguousGeneratedComponents: Set<String> = ["build", "out", "dist", "target", "coverage", ".cache", "venv"]
    /// Two-component generated folders: `.vercel/output`, `.pandacorp/run`.
    static let generatedPairs: [(String, String)] = [(".vercel", "output"), (".pandacorp", "run")]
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

    /// `laneConfigPaths`: extra per-lane config files (relative to each worktree), added to the fixed ones.
    static func scan(repoRoot: String, busyDirs: [String]?, laneConfigPaths extra: [String] = []) -> WorktreeRepoScan {
        scan(repoRoot: repoRoot, busyDirs: busyDirs, only: nil, lanes: normalizedLaneConfigPaths(extra))
    }

    /// `only`: scan just that worktree and its inner worktrees (removal and backup check the current state of the
    /// group they touch, not the whole repository). Prunable entries are only listed by a full scan.
    private static func scan(repoRoot: String, busyDirs: [String]?, only: String?, lanes: [String]) -> WorktreeRepoScan {
        let ctx: RepoContext
        switch RepoContext.load(repoRoot) {
        case .failure(let e): return WorktreeRepoScan(repoRoot: realPath(repoRoot), mainBranch: "main", roots: [], prunable: [], error: e.message)
        case .success(let c): ctx = c
        }
        let busy = busyDirs.map { $0.map { realPath($0) } }
        let linked = ctx.entries.dropFirst().filter { !$0.bare }
        let live = linked.filter { $0.prunable == nil }
        let prunable: [WorktreePrunable] = only != nil ? [] : linked.compactMap { e in
            guard let reason = e.prunable else { return nil }
            let admin = ctx.adminDir(for: e.path) ?? ""
            var p = WorktreePrunable(path: e.path, reason: reason, adminDir: admin, onUnmountedVolume: onUnmountedVolume(e.path))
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
            return evaluate(e, children: kids, parentBranch: parentBranch, ctx: ctx, busyDirs: busy, lanes: lanes)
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
        return WorktreeRepoScan(repoRoot: ctx.mainPath, mainBranch: ctx.mainBranch, roots: roots, prunable: prunable)
    }

    private static func evaluate(_ e: WorktreeListEntry, children: [WorktreeNode], parentBranch: String?,
                                 ctx: RepoContext, busyDirs: [String]?, lanes: [String]) -> WorktreeNode {
        var node = WorktreeNode(path: e.path, branch: e.branch, head: e.head, locked: e.locked, detached: e.detached,
                                children: children)
        node.laneConfigPaths = lanes
        var problem: String?
        var foreign: String?
        let present = isDirectory(e.path)
        if !present {
            problem = "folder is missing"
        } else {
            switch changes(in: e.path, head: e.head, childPaths: children.map(\.path), parentBranch: parentBranch, ctx: ctx,
                           lanes: lanes) {
            case .success(let c): node.changes = c
            case .failure(let err): problem = err.message
            }
            switch foreignNested(in: e.path, childPaths: children.map(\.path)) {
            case .none: break
            case .foreign(let p): foreign = p
            case .unreadable(let p):
                if problem == nil { problem = "could not read a folder (\(relative(p, to: e.path) ?? p))" }
            case .tooDeep(let p):
                if problem == nil { problem = "folder tree too deep to check (\(relative(p, to: e.path) ?? p))" }
            }
        }
        if !e.head.isEmpty {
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
        } else if problem == nil {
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
        else if node.orphanCommits > 0 || node.changes.contains(where: { $0.kind == .unique }) { node.verdict = .unique }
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

    private static func changes(in wt: String, head: String, childPaths: [String], parentBranch: String?,
                                ctx: RepoContext, lanes: [String]) -> Result<[WorktreeFileChange], WorktreeCleanupError> {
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
        func holdsChild(_ dir: String) -> Bool {
            let d = dir.hasSuffix("/") ? dir : dir + "/"
            return childRels.contains { $0.hasPrefix(d) }
        }
        for (xy, path) in parseStatusXY(st.out) {
            let status = xy.trimmingCharacters(in: .whitespaces)
            if insideChild(path) { continue }
            let isDir = path.hasSuffix("/")
            // A generated folder that holds inner worktrees (".pandacorp/run/") is their home, not a change of
            // this worktree: the inner worktrees are judged on their own (and any other repository in it by
            // `foreignNested`).
            if isDir && holdsChild(path) && isGenerated(path, status: status, isDir: true) { continue }
            if status == "!!" && isDir && !isGenerated(path, status: status, isDir: true) {
                raw += expandIgnoredDir(wt: wt, rel: String(path.dropLast()), childRels: childRels)
            } else {
                raw.append(RawEntry(path: path, status: status, isDir: isDir, xy: xy))
            }
        }

        // Tracked files hidden from git status by skip-worktree or assume-unchanged: unique when they differ from HEAD.
        let known = Set(raw.map(\.path))
        switch hiddenChanges(wt: wt, head: head, skip: { known.contains($0) || insideChild($0) }) {
        case .failure(let e): return .failure(e)
        case .success(let hidden): raw += hidden.map { RawEntry(path: $0, status: hiddenStatus, isDir: false) }
        }
        if raw.isEmpty { return .success([]) }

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
        // 1. generated, 2. laneConfig.
        for (i, r) in raw.enumerated() {
            if isGenerated(r.path, status: r.status, isDir: r.isDir, gitEntry: r.fromGit) { kinds[i] = (.generated, nil); continue }
            if r.status == hiddenStatus || r.status.contains("U") { kinds[i] = (.unique, nil); continue }
            if laneConfigPaths.contains(r.path) { kinds[i] = (.laneConfig, nil); continue }
            // A path the user listed only counts when it is a tracked file changed in the worktree alone (" M"):
            // nothing staged, not added, deleted, untracked or ignored. Anything else is judged like any file.
            if lanes.contains(r.path), r.xy == " M" { kinds[i] = (.laneConfig, nil); continue }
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

        return .success(raw.enumerated().map { i, r in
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
        })
    }

    /// Paths git hides from `git status` (skip-worktree "S"/"s", assume-unchanged lowercase) whose file on disk
    /// differs from HEAD. A hidden file that is not on disk (sparse checkout) loses nothing.
    private static func hiddenChanges(wt: String, head: String, skip: (String) -> Bool) -> Result<[String], WorktreeCleanupError> {
        let ls = WorktreeGit.run(["ls-files", "-v", "-z"], cwd: wt, timeout: 300)
        guard ls.status == 0 else { return .failure(WorktreeCleanupError(message: gitMessage(ls.err, or: "git ls-files failed"))) }
        var candidates: [String] = []
        for rec in ls.out.split(separator: "\0") {
            guard rec.count > 2, let tag = rec.first else { continue }
            guard tag == "S" || tag.isLowercase else { continue }
            let path = String(rec.dropFirst(2))
            guard !skip(path), pathExists(wt + "/" + path) else { continue }
            candidates.append(path)
        }
        guard !candidates.isEmpty else { return .success([]) }
        let plain = candidates.filter { !$0.contains("\n") }
        let hashes = worktreeHashes(wt: wt, paths: plain)
        let base = head.isEmpty ? "HEAD" : head
        let blobs = blobLookup(wt: wt, queries: plain.map { base + ":" + $0 })
        return .success(candidates.filter { p in
            guard let h = hashes[p], let b = blobs[base + ":" + p] else { return true }
            return b != .blob(h)
        })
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
        return "\(st.st_mode & S_IFMT):\(st.st_size):\(t.tv_sec).\(t.tv_nsec):\(hash ?? "-")"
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
        let r = WorktreeGit.run(["hash-object", "--stdin-paths"], cwd: wt, timeout: 600,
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
    /// are searched too (a `.pandacorp/run` or `build` folder can hold someone else's repository). Any unknown nested
    /// `.git` blocks, whichever repository it belongs to, and a folder that cannot be read blocks as well: what was
    /// not seen cannot be judged. Dependency caches are not walked, but the checkouts they keep (nested `node_modules`
    /// included) are inspected: only a clean one that its remote already has is allowed (see `dependencyCheckout`).
    static func foreignNested(in wt: String, childPaths: [String]) -> NestedSearch {
        var found = NestedSearch.none
        walk(wt, noStat: true) { path, info, _ in
            if found != .none { return false }
            if info == FTS_DNR || info == FTS_ERR { found = .unreadable(path); return false }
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

    private static func isRealDirectory(_ p: String) -> Bool {
        var st = stat()
        return lstat(p, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }

    /// Ignored metadata that tools write inside a dependency checkout: `*.egg-info/`, `.eggs/`, `.tox/`,
    /// `__pycache__/`, `*.pyc`, `.eslintcache`, `*.log` and build output folders (`build`, `dist`, `out`...).
    static let dependencyMetadataFolders: Set<String> = [".eggs", ".tox", ".nox", "__pycache__", ".mypy_cache", ".ruff_cache",
                                                         ".pytest_cache", ".hypothesis"]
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

    // MARK: Order, backup, removal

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

    static func backup(_ node: WorktreeNode, repoRoot: String, into dir: URL) throws -> URL {
        let fresh = scan(repoRoot: repoRoot, busyDirs: nil, only: node.path, lanes: node.laneConfigPaths)
        if let e = fresh.error { throw WorktreeCleanupError(message: e) }
        guard let current = find(realPath(node.path), in: fresh.roots) else {
            throw WorktreeCleanupError(message: node.name + ": not in the worktree list anymore")
        }
        let fm = FileManager.default
        func fileStep<T>(_ body: () throws -> T) throws -> T {
            do { return try body() } catch let e as WorktreeCleanupError { throw e } catch {
                throw WorktreeCleanupError(message: tagFile + error.localizedDescription)
            }
        }
        let repoName = (fresh.repoRoot as NSString).lastPathComponent
        let stamp: String = {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd-HHmmss"
            return f.string(from: Date())
        }()
        let base = dir.appendingPathComponent(repoName, isDirectory: true)
        var folder = base.appendingPathComponent(stamp + "-" + current.name, isDirectory: true)
        var n = 2
        while fm.fileExists(atPath: folder.path) {
            folder = base.appendingPathComponent(stamp + "-" + current.name + "-\(n)", isDirectory: true); n += 1
        }
        try fileStep { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }

        let identity = BackupIdentity(repository: fresh.repoRoot, worktree: current.path, branch: current.branch ?? detachedLabel)
        var manifest = BackupManifest(identity: identity)
        for wt in [current] + descendants(current) {
            let rel = wt.path == current.path ? current.name
                : current.name + "__" + (relative(wt.path, to: current.path) ?? wt.name).replacingOccurrences(of: "/", with: "__")
            let wi = manifest.worktrees.count
            manifest.worktrees.append(.init(path: wt.path, head: wt.head, rel: rel))
            let kept = wt.changes.filter { $0.kind != .generated }
            guard !kept.isEmpty || wt.orphanCommits > 0 else { continue }
            if kept.contains(where: { isTrackedStatus($0.status) && $0.status != hiddenStatus }) {
                // The worktree against HEAD, and what is staged against HEAD (a file staged and changed again has a
                // staged version of its own). Plain patches whatever the user's config says.
                for staged in [false, true] {
                    let out = folder.appendingPathComponent(rel + (staged ? ".staged.diff" : ".diff"))
                    let cached = staged ? ["--cached"] : []
                    let r = WorktreeGit.run(["-c", "core.quotepath=off", "diff"] + cached + ["HEAD", "--binary", "--no-color", "--no-ext-diff",
                                             "--no-textconv", "--no-relative", "--no-renames", "--src-prefix=a/", "--dst-prefix=b/",
                                             "--output=" + out.path], cwd: wt.path, timeout: 600)
                    guard r.status == 0 else { throw WorktreeCleanupError(message: wt.name + ": " + gitMessage(r.err, or: "git diff failed")) }
                    // What the patch restores, read from the worktree (or the index) itself, for the check below.
                    let ns = WorktreeGit.run(["diff"] + cached + ["HEAD", "--raw", "-z", "--no-renames", "--no-ext-diff", "--abbrev=40"],
                                             cwd: wt.path, timeout: 600)
                    guard ns.status == 0 else { throw WorktreeCleanupError(message: wt.name + ": " + gitMessage(ns.err, or: "git diff failed")) }
                    let listed = parseRawDiff(ns.out)
                    if fileSize(out.path) == 0 || listed.allSatisfy({ $0.status == "U" }) { try? fm.removeItem(at: out) }
                    let present = listed.filter { $0.status != "D" && $0.status != "U" }.map(\.path)
                    let hashes = staged ? indexBlobs(wt: wt.path) : worktreeHashes(wt: wt.path, paths: present)
                    for c in listed {
                        // Unmerged entries are not in a patch: such a backup is never taken as holding them. The staged
                        // side is "<mode>:<blob>" already; the worktree side takes the mode git sees (core.fileMode).
                        let state = c.status == "D" ? BackupManifest.deleted
                            : c.status == "U" ? BackupManifest.unverifiable
                            : staged ? (hashes[c.path] ?? BackupManifest.unverifiable)
                            : (hashes[c.path].map { c.mode + ":" + $0 } ?? BackupManifest.unverifiable)
                        manifest.entries.append(.init(worktree: wi, kind: staged ? .staged : .tracked, state: state, path: c.path))
                    }
                }
            }
            // Untracked and ignored files that are not generated, and files git hides with skip-worktree.
            let untracked = wt.changes.filter { ($0.status == "??" || $0.status == "!!" || $0.status == hiddenStatus) && $0.kind != .generated }
            if !untracked.isEmpty {
                let list = folder.appendingPathComponent(".\(rel).list")
                let tar = folder.appendingPathComponent(rel + ".untracked.tar")
                let names = untracked.map { $0.path.hasSuffix("/") ? String($0.path.dropLast()) : $0.path }
                try fileStep { try Data((names.joined(separator: "\0") + "\0").utf8).write(to: list) }
                let r = WorktreeGit.runProcess("/usr/bin/tar", ["--null", "-cf", tar.path, "-C", wt.path, "-T", list.path],
                                               cwd: nil, env: nil, timeout: 1800)
                try? fm.removeItem(at: list)
                guard r.status == 0 else {
                    let line = firstLine(r.err, or: "failed")
                    throw WorktreeCleanupError(message: wt.name + ": " + tagTar + (line.hasPrefix("tar: ") ? String(line.dropFirst(5)) : line))
                }
                let hashes = rawHashes(root: wt.path, paths: names)
                for name in names {
                    // A folder (another repository, one that could not be read) is kept whole but not compared.
                    if isRealDirectory(wt.path + "/" + name) {
                        manifest.entries.append(.init(worktree: wi, kind: .folder, state: BackupManifest.unverifiable, path: name))
                    } else {
                        manifest.entries.append(.init(worktree: wi, kind: .file, state: hashes[name] ?? BackupManifest.unverifiable, path: name))
                    }
                }
            }
            var keptRefs: [String] = []
            if wt.orphanCommits > 0 {
                switch keepOrphans(name: wt.name, head: wt.head, tips: wt.orphanTips, repo: fresh.repoRoot) {
                case .success(let refs): keptRefs = refs
                case .failure(let e): throw WorktreeCleanupError(message: wt.name + ": " + e.message)
                }
            }
            for ref in keptRefs {
                let r = WorktreeGit.run(["rev-parse", "--verify", "--quiet", ref + "^{commit}"], cwd: fresh.repoRoot, timeout: 30)
                let sha = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
                guard r.status == 0, !sha.isEmpty else { throw WorktreeCleanupError(message: wt.name + ": could not read " + ref) }
                manifest.refs.append(.init(worktree: wi, ref: ref, sha: sha))
            }
            var info = "path: \(wt.path)\nbranch: \(wt.branch ?? detachedLabel)\nHEAD: \(wt.head)\n"
            info += "date: \(ISO8601DateFormatter().string(from: Date()))\nrepository: \(fresh.repoRoot)\n"
            info += "orphan commits: \(wt.orphanCommits)\n"
            for ref in keptRefs { info += "kept at: \(ref)\n" }
            info += "\nchanges (kind\tstatus\tpath\tmatched ref):\n"
            for c in wt.changes { info += "\(c.kind.rawValue)\t\(c.status)\t\(c.path)\t\(c.matchedRef ?? "")\n" }
            try fileStep { try Data(info.utf8).write(to: folder.appendingPathComponent(rel + ".info.txt")) }
        }

        // The manifest goes last. The check rebuilds what the patches and the tar restore from those files alone
        // and compares it with what was read from the worktree; only a backup that passes may replace older ones.
        manifest.files = try fileStep { try fm.contentsOfDirectory(atPath: folder.path) }.filter { $0 != backupManifestName }.sorted()
        try fileStep { try Data(manifest.text.utf8).write(to: folder.appendingPathComponent(backupManifestName)) }
        if let problem = verifyBackup(folder, repo: fresh.repoRoot, identity: identity) {
            throw WorktreeCleanupError(message: current.name + ": the backup did not check out (\(problem))")
        }
        removeOlderBackups(of: identity, keeping: folder, in: base, repo: fresh.repoRoot)
        return folder
    }

    /// ":<old mode> <new mode> <old sha> <new sha> <status>\0<path>\0" records of `git diff --raw -z --no-renames`.
    private static func parseRawDiff(_ out: String) -> [(status: String, mode: String, path: String)] {
        let t = out.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        var result: [(String, String, String)] = []
        var i = 0
        while i + 1 < t.count {
            let f = t[i].split(separator: " ")
            if t[i].hasPrefix(":"), f.count == 5 { result.append((String(f[4].prefix(1)), String(f[1]), t[i + 1])) }
            i += 2
        }
        return result
    }

    /// "<mode>:<blob>" of every stage-0 index entry (gitlinks give their commit), from `git ls-files -s -z` of the
    /// current index, or of `indexFile` when given.
    private static func indexBlobs(wt: String, indexFile: String? = nil) -> [String: String] {
        let r = WorktreeGit.run(quietGit + ["ls-files", "-s", "-z"], cwd: wt, timeout: 300,
                                extraEnv: indexFile.map { ["GIT_INDEX_FILE": $0] } ?? [:])
        guard r.status == 0 else { return [:] }
        var out: [String: String] = [:]
        for rec in r.out.split(separator: "\0") {
            guard let tab = rec.firstIndex(of: "\t") else { continue }
            let meta = rec[..<tab].split(separator: " ")
            guard meta.count == 3, meta[2] == "0" else { continue }
            out[String(rec[rec.index(after: tab)...])] = String(meta[0]) + ":" + String(meta[1])
        }
        return out
    }

    /// "<mode>:<blob>" of files exactly as they are on disk (no filters), with git's modes: 100755 when the owner may
    /// run it, 100644 otherwise, 120000 for a symlink (hashed by its target).
    private static func rawHashes(root: String, paths: [String]) -> [String: String] {
        var result: [String: String] = [:], regular: [String] = [], modes: [String: String] = [:]
        for p in paths where !p.contains("\n") {
            var st = stat()
            guard lstat(root + "/" + p, &st) == 0 else { continue }
            switch st.st_mode & S_IFMT {
            case S_IFREG:
                regular.append(p)
                modes[p] = (st.st_mode & S_IXUSR) != 0 ? "100755" : "100644"
            case S_IFLNK:
                if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: root + "/" + p) {
                    let r = WorktreeGit.run(quietGit + ["hash-object", "--no-filters", "--stdin"], cwd: root, input: Data(target.utf8))
                    let h = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
                    if r.status == 0, !h.isEmpty { result[p] = "120000:" + h }
                }
            default: continue
            }
        }
        guard !regular.isEmpty else { return result }
        let r = WorktreeGit.run(quietGit + ["hash-object", "--no-filters", "--stdin-paths"], cwd: root, timeout: 600,
                                input: Data((regular.joined(separator: "\n") + "\n").utf8))
        let lines = r.out.split(separator: "\n").map(String.init)
        guard r.status == 0, lines.count == regular.count else { return result }
        for (p, h) in zip(regular, lines) { result[p] = (modes[p] ?? "100644") + ":" + h }
        return result
    }

    // MARK: Backup manifest and retention

    /// Written last in every backup folder: whose backup it is, which worktrees it covers, what each patch and tar
    /// restores (path, git file mode and content hash), the refs it keeps and every file it holds.
    /// Verification runs git without hooks and without split-index files: it must not run the user's code or leave
    /// files in the repository's git folder.
    static let quietGit = ["-c", "core.hooksPath=/dev/null", "-c", "core.splitIndex=false"]
    static let backupManifestName = ".cala-backup"
    static let detachedLabel = "(detached)"

    /// Which worktree a backup belongs to. Only backups with the same repository, worktree path and branch are ever
    /// compared, and even then one is deleted only when the newer one provably holds everything it held.
    struct BackupIdentity: Equatable {
        let repository: String
        let worktree: String
        let branch: String
    }

    struct BackupManifest {
        static let version = "3"
        static let deleted = "deleted", unverifiable = "unverifiable"
        enum Kind: String { case tracked, staged, file, folder }
        struct Worktree: Equatable { var path: String; var head: String; var rel: String }
        struct Entry: Hashable { var worktree: Int; var kind: Kind; var state: String; var path: String }
        struct Ref: Equatable { var worktree: Int; var ref: String; var sha: String }

        var identity: BackupIdentity
        var worktrees: [Worktree] = []
        var entries: [Entry] = []
        var refs: [Ref] = []
        var files: [String] = []

        var isEmpty: Bool { entries.isEmpty && refs.isEmpty }

        /// Entries as (worktree path, kind, state, path), comparable between backups.
        var contents: Set<String> {
            Set(entries.map { e in [worktrees[e.worktree].path, e.kind.rawValue, e.state, e.path].joined(separator: "\0") })
        }

        static func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "%", with: "%25").replacingOccurrences(of: "\t", with: "%09").replacingOccurrences(of: "\n", with: "%0A")
        }
        static func unesc(_ s: Substring) -> String {
            s.replacingOccurrences(of: "%0A", with: "\n").replacingOccurrences(of: "%09", with: "\t").replacingOccurrences(of: "%25", with: "%")
        }

        var text: String {
            var t = "cala-backup: \(Self.version)\n"
            t += "repository: \(Self.esc(identity.repository))\nworktree: \(Self.esc(identity.worktree))\nbranch: \(Self.esc(identity.branch))\n"
            for w in worktrees { t += "covers: \(w.head)\t\(Self.esc(w.rel))\t\(Self.esc(w.path))\n" }
            for e in entries { t += "entry: \(e.worktree)\t\(e.kind.rawValue)\t\(e.state)\t\(Self.esc(e.path))\n" }
            for r in refs { t += "ref: \(r.worktree)\t\(r.ref)\t\(r.sha)\n" }
            for f in files { t += "file: \(Self.esc(f))\n" }
            return t
        }

        /// nil unless it is a complete current-version manifest.
        static func parse(_ text: String) -> BackupManifest? {
            var version: String?, repo: String?, wt: String?, branch: String?
            var worktrees: [Worktree] = [], entries: [Entry] = [], refs: [Ref] = [], files: [String] = []
            for line in text.split(separator: "\n") {
                guard let r = line.range(of: ": ") else { return nil }
                let key = line[..<r.lowerBound], value = line[r.upperBound...]
                let f = value.split(separator: "\t", omittingEmptySubsequences: false)
                switch key {
                case "cala-backup": version = String(value)
                case "repository": repo = unesc(value)
                case "worktree": wt = unesc(value)
                case "branch": branch = unesc(value)
                case "covers":
                    guard f.count == 3 else { return nil }
                    worktrees.append(Worktree(path: unesc(f[2]), head: String(f[0]), rel: unesc(f[1])))
                case "entry":
                    guard f.count == 4, let i = Int(f[0]), let kind = Kind(rawValue: String(f[1])) else { return nil }
                    entries.append(Entry(worktree: i, kind: kind, state: String(f[2]), path: unesc(f[3])))
                case "ref":
                    guard f.count == 3, let i = Int(f[0]) else { return nil }
                    refs.append(Ref(worktree: i, ref: String(f[1]), sha: String(f[2])))
                case "file": files.append(unesc(value))
                default: return nil
                }
            }
            guard version == Self.version, let repo, let wt, let branch else { return nil }
            guard entries.allSatisfy({ $0.worktree >= 0 && $0.worktree < worktrees.count }),
                  refs.allSatisfy({ $0.worktree >= 0 && $0.worktree < worktrees.count }) else { return nil }
            var m = BackupManifest(identity: BackupIdentity(repository: repo, worktree: wt, branch: branch))
            m.worktrees = worktrees; m.entries = entries; m.refs = refs; m.files = files
            return m
        }
    }

    /// Refs a backup folder names: from a current-version manifest, or from older backups (an earlier manifest format or
    /// only `.info.txt` files) by their "kept at:" lines and "ref:" lines.
    private static func refsNamed(in folder: String) -> [String] {
        if let m = readManifest(folder) { return m.refs.map(\.ref) }
        var out: [String] = []
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        for name in names where name.hasSuffix(".info.txt") || name == backupManifestName {
            guard let text = try? String(contentsOfFile: folder + "/" + name, encoding: .utf8) else { continue }
            for line in text.split(separator: "\n") {
                for prefix in ["kept at: ", "ref: "] where line.hasPrefix(prefix) {
                    if let ref = line.dropFirst(prefix.count).split(whereSeparator: { $0 == " " || $0 == "\t" })
                        .first(where: { $0.hasPrefix("refs/") }) { out.append(String(ref)) }
                }
            }
        }
        return out
    }

    private static func readManifest(_ folder: String) -> BackupManifest? {
        guard let text = try? String(contentsOfFile: folder + "/" + backupManifestName, encoding: .utf8) else { return nil }
        return BackupManifest.parse(text)
    }

    /// nil when the folder holds exactly the files its manifest lists, and what its patches and tars restore,
    /// rebuilt from those files alone (patches applied to HEAD in a temporary index, tars unpacked in a temporary
    /// folder and hashed), matches what was read from the worktree; and every ref points at its commit.
    static func verifyBackup(_ folder: URL, repo: String, identity: BackupIdentity) -> String? {
        let fm = FileManager.default
        guard let m = readManifest(folder.path) else { return "no manifest" }
        guard m.identity == identity else { return "manifest does not match" }
        guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return "folder unreadable" }
        guard Set(names.filter { $0 != backupManifestName }) == Set(m.files) else { return "files differ from the manifest" }
        let scratch = NSTemporaryDirectory() + "cala-verify-" + UUID().uuidString
        defer { try? fm.removeItem(atPath: scratch) }
        guard (try? fm.createDirectory(atPath: scratch, withIntermediateDirectories: true)) != nil else { return "no temporary folder" }
        for (wi, w) in m.worktrees.enumerated() {
            let mine = m.entries.filter { $0.worktree == wi }
            for (kind, suffix) in [(BackupManifest.Kind.tracked, ".diff"), (.staged, ".staged.diff")] {
                let expected = mine.filter { $0.kind == kind }
                let patch = folder.path + "/" + w.rel + suffix
                let hasPatch = m.files.contains(w.rel + suffix)
                if expected.contains(where: { $0.state != BackupManifest.unverifiable }) && !hasPatch { return w.rel + suffix + " is missing" }
                guard hasPatch else { continue }
                let index = scratch + "/index-\(wi)-\(kind.rawValue)"
                let env = ["GIT_INDEX_FILE": index]
                guard WorktreeGit.run(quietGit + ["read-tree", w.head], cwd: w.path, timeout: 300, extraEnv: env).status == 0,
                      WorktreeGit.run(quietGit + ["apply", "--cached", "--whitespace=nowarn", patch], cwd: w.path, timeout: 600, extraEnv: env).status == 0
                else { return w.rel + suffix + " does not apply" }
                let rebuilt = indexBlobs(wt: w.path, indexFile: index)
                for e in expected where e.state != BackupManifest.unverifiable {
                    let got = rebuilt[e.path] ?? BackupManifest.deleted
                    if got != e.state { return w.rel + suffix + " does not restore " + e.path }
                }
            }
            let inTar = mine.filter { $0.kind == .file || $0.kind == .folder }
            guard !inTar.isEmpty else { continue }
            let tar = w.rel + ".untracked.tar"
            guard m.files.contains(tar) else { return tar + " is missing" }
            let out = scratch + "/tar-\(wi)"
            guard (try? fm.createDirectory(atPath: out, withIntermediateDirectories: true)) != nil,
                  WorktreeGit.runProcess("/usr/bin/tar", ["-xf", folder.path + "/" + tar, "-C", out], cwd: nil, env: nil, timeout: 1800).status == 0
            else { return tar + " cannot be read" }
            let hashes = rawHashes(root: out, paths: inTar.filter { $0.kind == .file }.map(\.path))
            for e in inTar {
                if e.kind == .folder {
                    if !isRealDirectory(out + "/" + e.path) { return tar + " does not hold " + e.path }
                } else if e.state != BackupManifest.unverifiable, hashes[e.path] != e.state {
                    return tar + " does not restore " + e.path
                }
            }
        }
        for r in m.refs {
            let out = WorktreeGit.run(quietGit + ["rev-parse", "--verify", "--quiet", r.ref + "^{commit}"], cwd: repo, timeout: 30)
            guard out.status == 0, out.out.trimmingCharacters(in: .whitespacesAndNewlines) == r.sha else { return r.ref + " is missing" }
        }
        return nil
    }

    /// Why an older backup is kept (nil: the newer one holds everything it held, so it may go).
    static func retentionBlocker(old: BackupManifest, new: BackupManifest) -> String? {
        if new.isEmpty { return "the new backup is empty" }
        if old.entries.contains(where: { $0.state == BackupManifest.unverifiable }) { return "it holds something that cannot be compared" }
        let newPaths = Set(new.worktrees.map(\.path))
        if let w = old.worktrees.first(where: { !newPaths.contains($0.path) }) { return "it covers \(w.path), the new one does not" }
        if !old.contents.isSubset(of: new.contents) { return "it holds files or versions the new one does not" }
        return nil
    }

    /// Deletes the older backups of the same worktree (same repository, worktree path and branch) in `base` that
    /// the newest one makes redundant: every worktree they cover is covered again, every file and version they
    /// restore (same path, mode and content hash) is in the newest one, and every commit their refs keep is reachable
    /// from a branch, a tag or a `refs/cala-backups/` ref that stays. Anything else is
    /// kept, and so are backups without a current-version manifest, every backup when the newest one is empty, and other
    /// worktrees' backups. The folder goes first; its refs only once it is gone, and only those no remaining backup
    /// names and that still point where they did. Returns the folders deleted.
    @discardableResult
    static func removeOlderBackups(of identity: BackupIdentity, keeping newest: URL, in base: URL, repo: String) -> [URL] {
        let fm = FileManager.default
        guard let new = readManifest(newest.path), new.identity == identity, !new.isEmpty,
              let names = try? fm.contentsOfDirectory(atPath: base.path) else { return [] }
        let keep = realPath(newest.path)
        var folders: [(path: String, manifest: BackupManifest?)] = []
        for name in names.sorted() {
            let folder = base.path + "/" + name
            guard isRealDirectory(folder), realPath(folder) != keep else { continue }
            folders.append((folder, readManifest(folder)))
        }
        var removed: [URL] = []
        var gone = Set<String>()
        for (folder, manifest) in folders {
            guard let old = manifest, old.identity == identity, retentionBlocker(old: old, new: new) == nil else { continue }
            // Refs that another backup still names stay; the rest go with this folder.
            var named = Set(new.refs.map(\.ref))
            for (other, _) in folders where other != folder && !gone.contains(other) { named.formUnion(refsNamed(in: other)) }
            let leaving = old.refs.filter { !named.contains($0.ref) }
            if !old.refs.isEmpty {
                let all = WorktreeGit.run(["for-each-ref", "--format=%(refname)", "refs/cala-backups/"], cwd: repo, timeout: 60)
                guard all.status == 0 else { continue }
                let leavingNames = Set(leaving.map(\.ref))
                let staying = all.out.split(separator: "\n").map(String.init).filter { !leavingNames.contains($0) }
                let r = WorktreeGit.run(["rev-list", "--count"] + Array(Set(old.refs.map(\.sha))).sorted()
                                        + ["--not", "--branches", "--tags"] + staying, cwd: repo, timeout: 120)
                guard r.status == 0, r.out.trimmingCharacters(in: .whitespacesAndNewlines) == "0" else { continue }
            }
            guard (try? fm.removeItem(atPath: folder)) != nil, !pathExists(folder) else { continue }
            gone.insert(folder)
            removed.append(URL(fileURLWithPath: folder, isDirectory: true))
            for r in leaving {
                let now = WorktreeGit.run(["rev-parse", "--verify", "--quiet", r.ref], cwd: repo, timeout: 30)
                guard now.status == 0, now.out.trimmingCharacters(in: .whitespacesAndNewlines) == r.sha else { continue }
                _ = WorktreeGit.run(["update-ref", "-d", r.ref, r.sha], cwd: repo, timeout: 30)
            }
        }
        return removed
    }

    /// Keeps orphan commits alive under `refs/cala-backups/` (not branches): `<name>-<head8>` for the HEAD and
    /// `<name>-reflog-<sha8>` for commits only the HEAD reflog remembered.
    static func keepOrphans(name: String, head: String, tips: [String], repo: String) -> Result<[String], WorktreeCleanupError> {
        var refs: [String] = []
        for tip in tips where !tip.isEmpty {
            let ref = "refs/cala-backups/" + refSafe(name) + (tip == head ? "-" : "-reflog-") + String(tip.prefix(8))
            let r = WorktreeGit.run(["update-ref", ref, tip], cwd: repo)
            guard r.status == 0 else { return .failure(WorktreeCleanupError(message: gitMessage(r.err, or: "git update-ref failed"))) }
            refs.append(ref)
        }
        guard !refs.isEmpty else { return .failure(WorktreeCleanupError(message: "could not keep the orphan commits")) }
        return .success(refs)
    }

    /// Hook for tests: runs right before each `git worktree remove`, after the last check.
    static var beforeRemoveHook: ((String) -> Void)?

    /// Removes the node and its inner worktrees (deepest first) after checking the current state of that group again.
    /// nil = done. `busyDirs` nil (processes could not be listed) removes nothing. Clean worktrees, and ones with only
    /// ignored generated files, are removed without `--force`, so git itself refuses if a file appeared meanwhile;
    /// `--force` is only for lane config, identical copies and unique changes the user confirmed or backed up.
    static func remove(_ node: WorktreeNode, repoRoot: String, confirmedUnique: Bool, busyDirs: [String]?) -> String? {
        guard let busyDirs else { return node.name + ": " + "could not check which folders are in use" }
        let fresh = scan(repoRoot: repoRoot, busyDirs: busyDirs, only: node.path, lanes: node.laneConfigPaths)
        if let e = fresh.error { return node.name + ": " + e }
        let path = realPath(node.path)
        guard let current = find(path, in: fresh.roots) else {
            return pathExists(node.path) ? node.name + ": not in the worktree list anymore; scan again" : nil
        }
        let changed = node.name + ": the worktree changed since it was checked; scan again"
        guard current.head == node.head, current.branch == node.branch,
              Set(descendants(current).map(\.path)) == Set(descendants(node).map { realPath($0.path) }) else { return changed }
        // The stricter of the verdict the caller saw and the re-scan decides.
        switch node.groupVerdict {
        case .locked: return node.name + ": locked"
        case .busy: return node.name + ": in use"
        case .error(let m): return node.name + ": " + m
        case .foreignNested(let p): return node.name + ": another repository inside (\(p))"
        case .unique where !confirmedUnique: return node.name + ": has unique changes; back them up or confirm"
        default: break
        }
        switch current.groupVerdict {
        case .locked: return node.name + ": locked"
        case .busy: return node.name + ": in use"
        case .error(let m): return node.name + ": " + m
        case .foreignNested(let p): return node.name + ": another repository inside (\(p))"
        case .unique where !confirmedUnique: return node.name + ": has unique changes; back them up or confirm"
        default: break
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
            let again = scan(repoRoot: repoRoot, busyDirs: busyDirs, only: p, lanes: node.laneConfigPaths)
            if let e = again.error { return name + ": " + e }
            guard let was = nodes[p], let now = find(p, in: again.roots) else { return name + ": not in the worktree list anymore; scan again" }
            let changedHere = name + ": the worktree changed since it was checked; scan again"
            guard now.head == was.head, now.branch == was.branch, now.children.isEmpty else { return changedHere }
            switch now.verdict {
            case .locked: return name + ": locked"
            case .busy: return name + ": in use"
            case .error(let m): return name + ": " + m
            case .foreignNested(let f): return name + ": another repository inside (\(f))"
            case .unique where !confirmedUnique: return name + ": has unique changes; back them up or confirm"
            default: break
            }
            guard lossSignature(now, withDescendants: false).isSubset(of: lossSignature(was, withDescendants: false)) else { return changedHere }
            let force = needsForce(now)
            let r = WorktreeGit.run(["worktree", "remove"] + (force ? ["--force"] : []) + [p], cwd: fresh.repoRoot, timeout: 600)
            if r.status != 0 {
                return (p as NSString).lastPathComponent + ": " + gitMessage(r.err, or: "git worktree remove failed")
            }
        }
        return nil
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
            guard e.prunable != nil else { fail("not prunable anymore"); continue }
            guard !e.locked else { fail("locked"); continue }
            guard !pathExists(x.path) else { fail("folder exists"); continue }
            guard !x.onUnmountedVolume, !onUnmountedVolume(x.path) else { fail("on a disk that is not connected"); continue }
            guard let admin = ctx.adminDir(for: x.path), admin == x.adminDir,
                  admin.hasPrefix(ctx.commonDir + "/worktrees/"), !(admin as NSString).lastPathComponent.isEmpty,
                  !pathExists(admin + "/locked") else { fail("admin folder does not match"); continue }
            guard let log = ctx.reflog(gitDir: admin),
                  let orphans = ctx.orphans(head: e.head, detached: e.branch == nil, reflog: log) else { fail("could not check commits"); continue }
            if orphans.count > 0 {
                if case .failure(let err) = keepOrphans(name: (x.path as NSString).lastPathComponent, head: e.head,
                                                         tips: orphans.tips, repo: ctx.mainPath) {
                    fail(err.message); continue
                }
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
        let comps = (path as NSString).pathComponents
        guard comps.count >= 3, comps[0] == "/", comps[1] == "Volumes" else { return false }
        return !pathExists("/Volumes/" + comps[2])
    }

    // MARK: Size

    /// Estimated bytes freed by deleting `paths`. Each inode counts once (also across calls through `seen`); a file
    /// with more hard links than were found inside `paths` stays alive elsewhere and goes to `sharedSkipped`.
    static func reclaimableBytes(paths: [String], seen: inout Set<FileID>) -> (bytes: Int64, sharedSkipped: Int64) {
        let before = seen
        var local = Set<FileID>()
        var multi: [FileID: (nlink: Int, found: Int, size: Int64)] = [:]
        var bytes: Int64 = 0, shared: Int64 = 0
        let roots = paths.map { realPath($0) }
        let unique = roots.filter { p in !roots.contains { $0 != p && p.hasPrefix($0 + "/") } }
        for root in Array(Set(unique)).sorted() {
            walk(root) { _, info, st in
                guard let st, info != FTS_DP, info != FTS_NS else { return true }
                let id = FileID(device: UInt64(bitPattern: Int64(st.st_dev)), inode: UInt64(st.st_ino))
                let size = Int64(st.st_blocks) * 512
                if before.contains(id) { return false }   // already counted by an earlier call, contents included
                if (st.st_mode & S_IFMT) == S_IFREG && st.st_nlink > 1 {
                    var m = multi[id] ?? (Int(st.st_nlink), 0, size)
                    m.found += 1; multi[id] = m
                    return false
                }
                if local.insert(id).inserted { bytes += size }
                return true
            }
        }
        for (_, m) in multi {
            if m.found >= m.nlink { bytes += m.size } else { shared += m.size }
        }
        seen.formUnion(local)
        seen.formUnion(multi.keys)
        return (bytes, shared)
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
    static let tagGit = "[git] ", tagTar = "[tar] ", tagFile = "[file] "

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
        guard let c = strdup(root) else { return }
        defer { free(c) }
        var argv: [UnsafeMutablePointer<CChar>?] = [c, nil]
        guard let fts = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV | (noStat ? FTS_NOSTAT : 0), nil) else { return }
        defer { fts_close(fts) }
        while let ent = fts_read(fts) {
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
    var head = ""
    var branch: String?
    var detached = false
    var locked = false
    var bare = false
    var prunable: String?
}

private struct RepoContext {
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
        guard cd.status == 0 else { return .failure(WorktreeCleanupError(message: firstErr(cd.err, "git rev-parse failed"))) }
        let commonDir = WorktreeCleanupCore.realPath(cd.out.trimmingCharacters(in: .whitespacesAndNewlines))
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
                cur = WorktreeListEntry(path: WorktreeCleanupCore.pathExists(raw) ? WorktreeCleanupCore.realPath(raw) : (raw as NSString).standardizingPath)
            } else if line.hasPrefix("HEAD ") { cur?.head = String(line.dropFirst(5)) }
            else if line.hasPrefix("branch ") {
                let b = String(line.dropFirst(7))
                cur?.branch = b.hasPrefix("refs/heads/") ? String(b.dropFirst(11)) : b
            }
            else if line == "detached" { cur?.detached = true }
            else if line == "bare" { cur?.bare = true }
            else if line == "locked" || line.hasPrefix("locked ") { cur?.locked = true }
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
