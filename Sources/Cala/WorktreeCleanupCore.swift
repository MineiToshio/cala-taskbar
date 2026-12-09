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
    var inMain: Bool = false
    var onRemote: Bool? = nil
    var verdict: WorktreeVerdict = .error("not scanned")
    var groupVerdict: WorktreeVerdict = .error("not scanned")

    var name: String { (path as NSString).lastPathComponent }
}

struct WorktreePrunable: Equatable {
    let path: String
    let reason: String
    let adminDir: String
    let onUnmountedVolume: Bool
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
                    input: Data? = nil) -> (status: Int32, out: String, err: String) {
        let r = runData(args, cwd: cwd, timeout: timeout, input: input)
        return (r.status, String(decoding: r.out, as: UTF8.self), r.err)
    }

    static func runData(_ args: [String], cwd: String?, timeout: TimeInterval = 120,
                        input: Data? = nil) -> (status: Int32, out: Data, err: String) {
        guard available else { return (-1, Data(), "git not available") }
        var env = ProcessInfo.processInfo.environment
        for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY",
                    "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_NAMESPACE", "GIT_PREFIX"] { env[key] = nil }
        env["GIT_TERMINAL_PROMPT"] = "0"; env["GIT_OPTIONAL_LOCKS"] = "0"; env["LC_ALL"] = "C"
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
    /// Lane configuration: files each parallel lane rewrites (ports, server env). Losing them loses nothing.
    static let laneConfigPaths: [String] = [".claude/launch.json", "e2e/server-env.json"]
    /// Ignored folders that are always rebuilt.
    static let generatedComponents: Set<String> = [
        "node_modules", ".next", ".nuxt", ".turbo", ".cache", ".build", "build", "dist", "out", "coverage",
        "DerivedData", ".swiftpm", "__pycache__", ".pytest_cache", ".venv", "venv", "target", ".gradle", ".parcel-cache",
    ]
    /// Two-component generated folders: `.vercel/output`, `.pandacorp/run`.
    static let generatedPairs: [(String, String)] = [(".vercel", "output"), (".pandacorp", "run")]
    /// Tracked files whose digit-only (port) changes count as lane config. Code files never do: a changed constant
    /// in a source file is real work.
    static let laneConfigExtensions: Set<String> = [
        "json", "jsonc", "json5", "yaml", "yml", "toml", "ini", "conf", "cfg", "env", "properties", "xcconfig", "plist",
    ]

    // MARK: Scan

    static func scan(repoRoot: String, busyDirs: [String]?) -> WorktreeRepoScan {
        let ctx: RepoContext
        switch RepoContext.load(repoRoot) {
        case .failure(let e): return WorktreeRepoScan(repoRoot: realPath(repoRoot), mainBranch: "main", roots: [], prunable: [], error: e.message)
        case .success(let c): ctx = c
        }
        let busy = busyDirs.map { $0.map { realPath($0) } }
        let linked = ctx.entries.dropFirst().filter { !$0.bare }
        let live = linked.filter { $0.prunable == nil }
        let prunable = linked.compactMap { e -> WorktreePrunable? in
            guard let reason = e.prunable else { return nil }
            return WorktreePrunable(path: e.path, reason: reason, adminDir: ctx.adminDir(for: e.path) ?? "",
                                    onUnmountedVolume: onUnmountedVolume(e.path))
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
        let roots = live.filter { parents[$0.path] == nil }.sorted { $0.path < $1.path }.map { build($0, parentBranch: nil) }
        return WorktreeRepoScan(repoRoot: ctx.mainPath, mainBranch: ctx.mainBranch, roots: roots, prunable: prunable)
    }

    private static func evaluate(_ e: WorktreeListEntry, children: [WorktreeNode], parentBranch: String?,
                                 ctx: RepoContext, busyDirs: [String]?) -> WorktreeNode {
        var node = WorktreeNode(path: e.path, branch: e.branch, head: e.head, locked: e.locked, detached: e.detached,
                                children: children)
        var problem: String?
        var foreign: String?
        if !isDirectory(e.path) {
            problem = "folder is missing"
        } else {
            switch changes(in: e.path, head: e.head, childPaths: children.map(\.path), parentBranch: parentBranch, ctx: ctx) {
            case .success(let c): node.changes = c
            case .failure(let err): problem = err.message
            }
            foreign = foreignNested(in: e.path, childPaths: children.map(\.path))
        }
        if !e.head.isEmpty {
            node.inMain = ctx.isInMain(e.head)
            node.onRemote = ctx.onRemote(e.head)
            if e.branch == nil {
                if let n = ctx.orphanCount(e.head) { node.orphanCommits = n } else if problem == nil { problem = "could not check commits" }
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

    private struct RawEntry { var path: String; var status: String; var isDir: Bool }

    private static func changes(in wt: String, head: String, childPaths: [String], parentBranch: String?,
                                ctx: RepoContext) -> Result<[WorktreeFileChange], WorktreeCleanupError> {
        let st = WorktreeGit.run(["status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignored=matching"], cwd: wt)
        guard st.status == 0 else { return .failure(WorktreeCleanupError(message: firstLine(st.err, or: "git status failed"))) }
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
        for (status, path) in parseStatus(st.out) {
            if insideChild(path) { continue }
            let isDir = path.hasSuffix("/")
            // A generated folder that holds inner worktrees (".pandacorp/run/") is their home, not a change of
            // this worktree: the inner worktrees are judged on their own.
            if isDir && holdsChild(path) && isGenerated(path, status: status, isDir: true) { continue }
            if status == "!!" && isDir && !isGenerated(path, status: status, isDir: true) {
                raw += expandIgnoredDir(wt: wt, rel: String(path.dropLast()), childRels: childRels)
            } else {
                raw.append(RawEntry(path: path, status: status, isDir: isDir))
            }
        }
        if raw.isEmpty { return .success([]) }

        // Line counts of tracked changes.
        var numstat: [String: (Int, Int)] = [:]
        if raw.contains(where: { isTrackedStatus($0.status) }) {
            let ns = WorktreeGit.run(["diff", "HEAD", "--numstat", "-z", "--no-renames", "--no-ext-diff", "--no-textconv"], cwd: wt)
            if ns.status == 0 {
                for rec in ns.out.split(separator: "\0") {
                    let parts = rec.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
                    guard parts.count == 3 else { continue }
                    numstat[String(parts[2])] = (Int(parts[0]) ?? 0, Int(parts[1]) ?? 0)
                }
            }
        }

        var kinds: [Int: (WorktreeChangeKind, String?)] = [:]
        // 1. generated, 2. laneConfig.
        for (i, r) in raw.enumerated() {
            if isGenerated(r.path, status: r.status, isDir: r.isDir) { kinds[i] = (.generated, nil); continue }
            if r.status.contains("U") { kinds[i] = (.unique, nil); continue }
            if laneConfigPaths.contains(r.path) { kinds[i] = (.laneConfig, nil); continue }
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
        let hashes = worktreeHashes(wt: wt, paths: hashTargets.map { raw[$0].path })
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
            var added = 0, removed = 0
            if let n = numstat[r.path] { (added, removed) = n }
            else if (r.status == "??" || r.status == "!!"), !r.isDir, kind != .generated { added = lineCount(wt + "/" + r.path) }
            return WorktreeFileChange(path: r.path, status: r.status, kind: kind, matchedRef: ref,
                                      added: added, removed: removed, bytes: r.isDir ? 0 : fileSize(wt + "/" + r.path))
        })
    }

    /// Parses `git status --porcelain=v1 -z`: "XY path\0" and, for renames and copies, "XY new\0old\0".
    static func parseStatus(_ out: String) -> [(status: String, path: String)] {
        var result: [(String, String)] = []
        let tokens = out.split(separator: "\0", omittingEmptySubsequences: false)
        var i = 0
        while i < tokens.count {
            let t = tokens[i]; i += 1
            guard t.count >= 4 else { continue }
            let xy = String(t.prefix(2))
            let path = String(t.dropFirst(3))
            if xy.first == "R" || xy.first == "C" || xy.last == "R" || xy.last == "C" { i += 1 }
            result.append((xy.trimmingCharacters(in: .whitespaces), path))
        }
        return result
    }

    private static func isTrackedStatus(_ s: String) -> Bool { s != "??" && s != "!!" }

    static func isGenerated(_ path: String, status: String, isDir: Bool) -> Bool {
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        let comps = trimmed.split(separator: "/").map(String.init)
        guard let last = comps.last else { return false }
        if last == ".DS_Store" && !isDir && (status == "??" || status == "!!") { return true }
        guard status == "!!" else { return false }
        // The last component only counts when it is the folder itself, not a file that happens to be named "out".
        let folders = isDir ? comps : Array(comps.dropLast())
        for (i, c) in folders.enumerated() {
            if generatedComponents.contains(c) { return true }
            if i + 1 < folders.count, generatedPairs.contains(where: { $0.0 == c && $0.1 == folders[i + 1] }) { return true }
        }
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
                    if holds && isGenerated(r + "/", status: "!!", isDir: true) { return false }
                    if holds { return true }
                    if isGenerated(r + "/", status: "!!", isDir: true) || pathExists(path + "/.git") {
                        out.append(RawEntry(path: r + "/", status: "!!", isDir: true)); return false
                    }
                }
                return true
            }
            if info == FTS_F || info == FTS_SL || info == FTS_SLNONE || info == FTS_DEFAULT {
                out.append(RawEntry(path: r, status: "!!", isDir: false))
            } else if info == FTS_DNR || info == FTS_ERR || info == FTS_NS {
                out.append(RawEntry(path: r + (info == FTS_DNR ? "/" : ""), status: "!!", isDir: info == FTS_DNR))
            }
            return false
        }
        if out.isEmpty && !isDirectory(root) { out.append(RawEntry(path: rel + "/", status: "!!", isDir: true)) }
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

    /// A git repository or worktree inside `wt` that is not one of its known inner worktrees. Generated folders are
    /// not searched. Any unknown nested `.git` blocks, whichever repository it belongs to.
    private static func foreignNested(in wt: String, childPaths: [String]) -> String? {
        var found: String?
        walk(wt) { path, info, _ in
            if found != nil { return false }
            guard info == FTS_D else { return false }
            if path == wt { return true }
            if childPaths.contains(path) { return false }
            let name = (path as NSString).lastPathComponent
            if name == ".git" { return false }
            if let r = relative(path, to: wt), isGenerated(r + "/", status: "!!", isDir: true) { return false }
            if pathExists(path + "/.git") { found = path; return false }
            return true
        }
        return found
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
        let fresh = scan(repoRoot: repoRoot, busyDirs: nil)
        if let e = fresh.error { throw WorktreeCleanupError(message: e) }
        guard let current = find(realPath(node.path), in: fresh.roots) else {
            throw WorktreeCleanupError(message: node.name + ": not in the worktree list anymore")
        }
        let fm = FileManager.default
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
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)

        for wt in [current] + descendants(current) {
            let kept = wt.changes.filter { $0.kind != .generated }
            guard !kept.isEmpty || wt.orphanCommits > 0 else { continue }
            let rel = wt.path == current.path ? current.name
                : current.name + "__" + (relative(wt.path, to: current.path) ?? wt.name).replacingOccurrences(of: "/", with: "__")
            if kept.contains(where: { isTrackedStatus($0.status) }) {
                let diff = folder.appendingPathComponent(rel + ".diff")
                let r = WorktreeGit.run(["diff", "HEAD", "--binary", "--no-ext-diff", "--no-textconv", "--output=" + diff.path], cwd: wt.path, timeout: 600)
                guard r.status == 0 else { throw WorktreeCleanupError(message: wt.name + ": " + firstLine(r.err, or: "git diff failed")) }
                if fileSize(diff.path) == 0 { try? fm.removeItem(at: diff) }
            }
            let untracked = wt.changes.filter { ($0.status == "??" || $0.status == "!!") && $0.kind != .generated }
            if !untracked.isEmpty {
                let list = folder.appendingPathComponent(".\(rel).list")
                let tar = folder.appendingPathComponent(rel + ".untracked.tar")
                let names = untracked.map { $0.path.hasSuffix("/") ? String($0.path.dropLast()) : $0.path }
                try Data((names.joined(separator: "\0") + "\0").utf8).write(to: list)
                let r = WorktreeGit.runProcess("/usr/bin/tar", ["--null", "-cf", tar.path, "-C", wt.path, "-T", list.path],
                                               cwd: nil, env: nil, timeout: 1800)
                try? fm.removeItem(at: list)
                guard r.status == 0 else { throw WorktreeCleanupError(message: wt.name + ": " + firstLine(r.err, or: "tar failed")) }
            }
            if wt.orphanCommits > 0, !wt.head.isEmpty {
                let ref = "refs/cala-backups/" + refSafe(wt.name) + "-" + String(wt.head.prefix(8))
                let r = WorktreeGit.run(["update-ref", ref, wt.head], cwd: fresh.repoRoot)
                guard r.status == 0 else { throw WorktreeCleanupError(message: wt.name + ": " + firstLine(r.err, or: "git update-ref failed")) }
            }
            var info = "path: \(wt.path)\nbranch: \(wt.branch ?? "(detached)")\nHEAD: \(wt.head)\n"
            info += "date: \(ISO8601DateFormatter().string(from: Date()))\nrepository: \(fresh.repoRoot)\n"
            info += "orphan commits: \(wt.orphanCommits)\n"
            if wt.orphanCommits > 0 { info += "kept at: refs/cala-backups/\(refSafe(wt.name))-\(wt.head.prefix(8))\n" }
            info += "\nchanges (kind\tstatus\tpath\tmatched ref):\n"
            for c in wt.changes { info += "\(c.kind.rawValue)\t\(c.status)\t\(c.path)\t\(c.matchedRef ?? "")\n" }
            try Data(info.utf8).write(to: folder.appendingPathComponent(rel + ".info.txt"))
        }
        return folder
    }

    /// Removes the node and its inner worktrees (deepest first) after checking the current state again. nil = done.
    /// The stricter of the passed node's verdict and a fresh re-scan decides. `busyDirs` is an optional addition to
    /// the contract so the re-scan can also see processes working inside.
    static func remove(_ node: WorktreeNode, repoRoot: String, confirmedUnique: Bool, busyDirs: [String]? = nil) -> String? {
        let fresh = scan(repoRoot: repoRoot, busyDirs: busyDirs)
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
        if busyDirs == nil, ([node] + descendants(node)).contains(where: { $0.verdict == .busy }) {
            return node.name + ": in use"
        }
        switch current.groupVerdict {
        case .locked: return node.name + ": locked"
        case .busy: return node.name + ": in use"
        case .error(let m): return node.name + ": " + m
        case .foreignNested(let p): return node.name + ": another repository inside (\(p))"
        case .unique:
            guard confirmedUnique else { return node.name + ": has unique changes; back them up or confirm" }
            guard uniqueSignature(current).isSubset(of: uniqueSignature(node)) else { return changed }
        case .cleanMerged, .clean, .disposable: break
        }
        for p in removalOrder(current) {
            guard p != fresh.repoRoot else { return node.name + ": refusing to remove the main worktree" }
            let r = WorktreeGit.run(["worktree", "remove", "--force", p], cwd: fresh.repoRoot, timeout: 600)
            if r.status != 0 {
                return (p as NSString).lastPathComponent + ": " + firstLine(r.err, or: "git worktree remove failed")
            }
        }
        return nil
    }

    /// What would be lost: unique changes and orphan commits of the node and every descendant.
    private static func uniqueSignature(_ node: WorktreeNode) -> Set<String> {
        var s = Set<String>()
        for n in [node] + descendants(node) {
            let p = realPath(n.path)
            if n.orphanCommits > 0 { s.insert(p + "\0orphans\0" + n.head + "\0\(n.orphanCommits)") }
            for c in n.changes where c.kind == .unique { s.insert(p + "\0" + c.path + "\0" + c.status + "\0\(c.bytes)") }
        }
        return s
    }

    // MARK: Prune

    /// Removes only the admin folders of the given prunable entries, after checking each one again. Never a global prune.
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
            do {
                try FileManager.default.removeItem(atPath: admin)
                result.updateValue(nil, forKey: x.path)
            } catch {
                fail(error.localizedDescription)
            }
        }
        return result
    }

    static func onUnmountedVolume(_ path: String) -> Bool {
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

    private static func lineCount(_ p: String) -> Int {
        guard fileSize(p) <= 2_000_000, let d = FileManager.default.contents(atPath: p), !d.isEmpty else { return 0 }
        if d.prefix(8000).contains(0) { return 0 }
        let n = d.reduce(0) { $1 == 0x0A ? $0 + 1 : $0 }
        return d.last == 0x0A ? n : n + 1
    }

    private static func firstLine(_ s: String, or fallback: String) -> String {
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
    static func walk(_ root: String, _ visit: (_ path: String, _ info: Int32, _ st: stat?) -> Bool) {
        guard let c = strdup(root) else { return }
        defer { free(c) }
        var argv: [UnsafeMutablePointer<CChar>?] = [c, nil]
        guard let fts = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { return }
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
        if mainBranch == nil, !main.bare { mainBranch = main.branch }
        let mb = mainBranch ?? "main"
        let remotes = WorktreeGit.run(["for-each-ref", "--count=1", "--format=%(refname)", "refs/remotes"], cwd: root, timeout: 30)
        return .success(RepoContext(
            mainPath: main.path, commonDir: commonDir, mainBranch: mb, entries: entries,
            hasLocalMain: refExists("refs/heads/" + mb), hasOriginMain: refExists("refs/remotes/origin/" + mb),
            hasRemotes: remotes.status == 0 && !remotes.out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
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

    /// Commits of `head` reachable from no branch, remote-tracking branch or tag. nil when git could not tell.
    func orphanCount(_ head: String) -> Int? {
        let r = WorktreeGit.run(["rev-list", "--count", head, "--not", "--branches", "--remotes", "--tags"], cwd: mainPath, timeout: 120)
        guard r.status == 0 else { return nil }
        return Int(r.out.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func firstErr(_ s: String, _ fallback: String) -> String {
        s.split(separator: "\n").first.map(String.init) ?? fallback
    }
}
