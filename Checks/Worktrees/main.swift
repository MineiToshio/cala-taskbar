import Foundation

// Standalone check for the worktree classifier (no XCTest): runs contract cases 1-7 against real
// `git init` repositories in a temporary directory. Compiled with Sources/Cala/WorktreeCleanupCore.swift
// by scripts/check-worktrees.sh. The cases are the same code as Tests/CalaTests/WorktreeCleanupCoreTests.swift.

var wtCurrentCase = "setup"

func expect(_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String, line: Int = #line) {
    guard condition() else {
        FileHandle.standardError.write(Data("FAIL worktrees [\(wtCurrentCase)] (check line \(line)): \(message())\n".utf8))
        WTSandbox.cleanupAll()
        exit(1)
    }
}

// MARK: - Fixture: real `git init` repositories in a unique temporary directory

struct WTSetupError: Error, CustomStringConvertible { let description: String }

func wtReal(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}

func wtExists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

@discardableResult
func wtRun(_ executable: String, _ arguments: [String], cwd: String? = nil) -> (status: Int32, out: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    if let cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }
    var env = ProcessInfo.processInfo.environment
    env["LC_ALL"] = "C"
    env["GIT_AUTHOR_NAME"] = "Cala Test"
    env["GIT_AUTHOR_EMAIL"] = "test@example.com"
    env["GIT_COMMITTER_NAME"] = "Cala Test"
    env["GIT_COMMITTER_EMAIL"] = "test@example.com"
    process.environment = env
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    do { try process.run() } catch { return (127, "\(error)") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
}

final class WTSandbox {
    static var live: [WTSandbox] = []
    static var savedEnv: [(String, String?)] = []
    let base: String
    let repo: String

    init(withRepo: Bool = true) throws {
        // Keep the developer's global git config out of the fixtures (and out of the code under test).
        if WTSandbox.live.isEmpty {
            WTSandbox.savedEnv = ["GIT_CONFIG_GLOBAL", "GIT_CONFIG_NOSYSTEM"].map { key in
                (key, getenv(key).map { String(cString: $0) })
            }
            setenv("GIT_CONFIG_GLOBAL", "/dev/null", 1)
            setenv("GIT_CONFIG_NOSYSTEM", "1", 1)
        }
        base = wtReal(NSTemporaryDirectory()) + "/cala-wt-" + UUID().uuidString
        repo = base + "/repo"
        WTSandbox.live.append(self)
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        guard withRepo else { return }
        try git(["init", "-q", "-b", "main"])
        try git(["config", "user.name", "Cala Test"])
        try git(["config", "user.email", "test@example.com"])
        try git(["config", "commit.gpgsign", "false"])
        try write(".gitignore", "node_modules/\n.work-copies/\n.env.local\n*.local.*\n")
        try write("README.md", "# Fixture\n")
        try write("Sources/App.swift", "func a() -> Int { 1 }\n")
        try write(".claude/launch.json", "{\n  \"port\": 3000,\n  \"name\": \"web\"\n}\n")
        try write("e2e/server-env.json", "{\"PORT\":\"3000\"}\n")
        try write("config/ports.env", "PORT=3000\nDEBUG_PORT=9229\n")
        try commit("base")
    }

    func cleanup() { try? FileManager.default.removeItem(atPath: base) }

    static func cleanupAll() {
        live.forEach { $0.cleanup() }
        let hadSandboxes = !live.isEmpty
        live.removeAll()
        if hadSandboxes {
            for (key, value) in savedEnv {
                if let value { setenv(key, value, 1) } else { unsetenv(key) }
            }
            savedEnv = []
        }
    }

    @discardableResult
    func git(_ args: [String], in cwd: String? = nil) throws -> String {
        let result = wtRun("/usr/bin/git", args, cwd: cwd ?? repo)
        guard result.status == 0 else {
            throw WTSetupError(description: "git \(args.joined(separator: " ")) failed (\(result.status)): \(result.out)")
        }
        return result.out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func write(_ rel: String, _ content: String, in root: String? = nil) throws {
        let path = (root ?? repo) + "/" + rel
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        try Data(content.utf8).write(to: URL(fileURLWithPath: path))
    }

    func commit(_ message: String, in root: String? = nil) throws {
        try git(["add", "-A"], in: root)
        try git(["commit", "-q", "-m", message], in: root)
    }

    func addWorktree(_ path: String, branch: String? = nil, from: String = "main", detach: Bool = false) throws {
        var args = ["worktree", "add", "-q"]
        if detach { args += ["--detach", path, from] }
        else if let branch { args += ["-b", branch, path, from] }
        else { args += [path, from] }
        try git(args)
    }

    func head(in root: String) throws -> String { try git(["rev-parse", "HEAD"], in: root) }

    func branches() throws -> [String] {
        try git(["for-each-ref", "--format=%(refname:short)", "refs/heads"])
            .split(separator: "\n").map(String.init)
    }

    func worktreePaths() throws -> [String] {
        try git(["worktree", "list", "--porcelain"]).split(separator: "\n")
            .filter { $0.hasPrefix("worktree ") }.map { wtReal(String($0.dropFirst("worktree ".count))) }
    }
}

// MARK: - Cases (shared verbatim by the XCTest file and by Checks/Worktrees/main.swift)

enum WTCases {
    // Lookups. `branch` may come back as "feature" or "refs/heads/feature": both are accepted.
    static func branchIs(_ node: WorktreeNode, _ name: String) -> Bool {
        node.branch == name || node.branch == "refs/heads/" + name
    }
    static func flatten(_ nodes: [WorktreeNode]) -> [WorktreeNode] { nodes.flatMap { [$0] + flatten($0.children) } }
    static func find(_ scan: WorktreeRepoScan, _ path: String) -> WorktreeNode? {
        flatten(scan.roots).first { wtReal($0.path) == wtReal(path) }
    }
    static func change(_ node: WorktreeNode, _ path: String) -> WorktreeFileChange? {
        node.changes.first { $0.path == path || $0.path == path + "/" }
    }
    static func isForeign(_ verdict: WorktreeVerdict) -> Bool {
        if case .foreignNested = verdict { return true }
        return false
    }
    static func describe(_ node: WorktreeNode) -> String {
        "verdict=\(node.verdict) group=\(node.groupVerdict) changes=\(node.changes.map { "\($0.path)[\($0.status)]:\($0.kind.rawValue)" })"
    }
    static func scan(_ sb: WTSandbox, busy: [String]? = nil) -> WorktreeRepoScan {
        WorktreeCleanupCore.scan(repoRoot: sb.repo, busyDirs: busy)
    }
    static func files(under dir: String) -> [String] {
        guard let enumerator = FileManager.default.enumerator(atPath: dir) else { return [] }
        var out: [String] = []
        while let relative = enumerator.nextObject() as? String {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: dir + "/" + relative, isDirectory: &isDir), !isDir.boolValue {
                out.append(relative)
            }
        }
        return out
    }
    static func fileSize(_ path: String) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.intValue ?? 0
    }
    static func text(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }
    /// A stand-in for the Trash: moves the folder into `<sandbox>/Trash/` and says where it went.
    static func trasher(_ sb: WTSandbox) -> (String) throws -> String? {
        { path in
            let trash = sb.base + "/Trash"
            try FileManager.default.createDirectory(atPath: trash, withIntermediateDirectories: true)
            let target = trash + "/" + (path as NSString).lastPathComponent + "-" + UUID().uuidString.prefix(8)
            try FileManager.default.moveItem(atPath: path, toPath: target)
            return target
        }
    }
    static func trashed(_ sb: WTSandbox, _ name: String) -> String? {
        ((try? FileManager.default.contentsOfDirectory(atPath: sb.base + "/Trash")) ?? [])
            .first { $0.hasPrefix(name + "-") }.map { sb.base + "/Trash/" + $0 }
    }

    // 1. Clean and merged: removable. Also covers "clean" (ahead of main, branch survives) and roots inside the main worktree.
    static func case1CleanMerged() throws {
        let sb = try WTSandbox()
        let merged = sb.repo + "/.claude/worktrees/wt1"   // inside the main worktree: still a root
        try sb.addWorktree(merged, branch: "feature")
        try sb.write("feature.txt", "feature work\n", in: merged)
        try sb.commit("feature", in: merged)
        try sb.git(["merge", "-q", "--ff-only", "feature"])
        let ahead = sb.base + "/ahead"
        try sb.addWorktree(ahead, branch: "ahead")
        try sb.write("ahead.txt", "not merged yet\n", in: ahead)
        try sb.commit("ahead", in: ahead)

        let result = scan(sb)
        expect(wtReal(result.repoRoot) == sb.repo, "repoRoot should be the main worktree, got \(result.repoRoot)")
        expect(result.mainBranch == "main", "mainBranch should be main, got \(result.mainBranch)")
        expect(result.roots.count == 2, "roots should hold exactly the 2 worktrees (not the main one), got \(result.roots.map(\.path))")
        expect(result.prunable.isEmpty, "nothing is prunable")

        guard let node = find(result, merged) else { expect(false, "merged worktree missing from roots"); return }
        expect(branchIs(node, "feature"), "branch should be feature, got \(String(describing: node.branch))")
        expect(!node.detached && !node.locked, "not detached, not locked")
        let mergedHead = try sb.head(in: merged)
        expect(node.head == mergedHead, "head should be the full HEAD sha")
        expect(node.changes.isEmpty, "no changes expected, got \(describe(node))")
        expect(node.inMain, "feature was fast-forwarded into main")
        expect(node.orphanCommits == 0, "a branch has no orphan commits")
        expect(node.onRemote == nil, "no remote configured: onRemote should be nil")
        expect(node.children.isEmpty, "no children")
        expect(node.verdict == .cleanMerged, "verdict should be cleanMerged, \(describe(node))")
        expect(node.groupVerdict == .cleanMerged, "group verdict should be cleanMerged, \(describe(node))")
        expect(node.verdict.removable && !node.verdict.hasUniqueWork, "cleanMerged is removable, nothing unsaved")

        guard let behind = find(result, ahead) else { expect(false, "ahead worktree missing"); return }
        expect(!behind.inMain, "ahead has a commit that is not in main")
        expect(behind.verdict == .clean, "clean worktree on a surviving branch should be clean, \(describe(behind))")
        expect(behind.verdict.removable, "clean is removable")

        let message = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, busyDirs: [])
        expect(message == nil, "removing a cleanMerged worktree should succeed, got \(String(describing: message))")
        expect(!wtExists(merged), "worktree directory should be gone")
        let survivors = try sb.branches()
        expect(survivors.contains("feature"), "the branch must survive the removal")
        expect(wtExists(ahead), "other worktrees must be untouched")
    }

    // 2. Detached on an ancestor of main: cleanMerged, no orphan commits.
    static func case2DetachedOnAncestor() throws {
        let sb = try WTSandbox()
        try sb.write("second.txt", "second\n")
        try sb.commit("second")
        let wt = sb.base + "/det"
        try sb.addWorktree(wt, from: "HEAD~1", detach: true)

        let result = scan(sb)
        guard let node = find(result, wt) else { expect(false, "detached worktree missing"); return }
        expect(node.detached, "should be detached")
        expect(node.branch == nil, "detached has no branch, got \(String(describing: node.branch))")
        let ancestor = try sb.git(["rev-parse", "HEAD~1"])
        expect(node.head == ancestor, "head should be the ancestor commit")
        expect(node.inMain, "HEAD~1 is an ancestor of main")
        expect(node.orphanCommits == 0, "an ancestor of main has no orphan commits, got \(node.orphanCommits)")
        expect(node.verdict == .cleanMerged, "verdict should be cleanMerged, \(describe(node))")
        expect(node.verdict.removable, "removable")
    }

    // 3. Nested worktrees (same repo) under a clean parent; one grandchild chain with unique work.
    static func case3Nested() throws {
        let sb = try WTSandbox()
        let p = sb.base + "/p"
        let a = p + "/.work-copies/build/wt/a"
        let integration = p + "/.work-copies/build/wt/integration"
        let deep = a + "/.work-copies/deep"
        try sb.addWorktree(p, branch: "parent")
        try sb.addWorktree(a, branch: "child-a")
        try sb.addWorktree(integration, branch: "child-integration")
        try sb.addWorktree(deep, branch: "grandchild")
        try sb.write("Sources/Logic.swift", "func compute() -> Int { 42 }\n", in: a)

        let result = scan(sb)
        expect(result.roots.count == 1, "only the parent is a root; nested worktrees are children, got \(result.roots.map(\.path))")
        guard let parent = find(result, p) else { expect(false, "parent missing"); return }
        expect(parent.children.count == 2, "parent should have 2 direct children, got \(parent.children.map(\.path))")
        guard let childA = parent.children.first(where: { wtReal($0.path) == wtReal(a) }),
              let childIntegration = parent.children.first(where: { wtReal($0.path) == wtReal(integration) }) else {
            expect(false, "children a/integration not found under the parent: \(parent.children.map(\.path))"); return
        }
        expect(childA.children.count == 1 && wtReal(childA.children[0].path) == wtReal(deep),
               "a should own the deep grandchild, got \(childA.children.map(\.path))")
        let grandchild = childA.children[0]

        expect(parent.verdict == .cleanMerged || parent.verdict == .clean,
               "the parent itself is clean (its .work-copies folder only holds the children), \(describe(parent))")
        expect(parent.groupVerdict == .unique, "group verdict is the worst of the family, \(describe(parent))")
        expect(childA.verdict == .unique, "a has unique code, \(describe(childA))")
        expect(childA.groupVerdict == .unique, "a group verdict is unique")
        let logic = change(childA, "Sources/Logic.swift")
        expect(logic?.kind == .unique && logic?.status == "??", "Logic.swift should be a unique untracked file, \(describe(childA))")
        expect(childIntegration.verdict == .cleanMerged, "integration is clean, \(describe(childIntegration))")
        expect(grandchild.verdict == .cleanMerged, "grandchild is clean, \(describe(grandchild))")

        let order = WorktreeCleanupCore.removalOrder(parent).map(wtReal)
        expect(order.count == 4, "four worktrees in the family, got \(order)")
        expect(order.last == wtReal(p), "the parent goes last, got \(order)")
        if let iDeep = order.firstIndex(of: wtReal(deep)), let iA = order.firstIndex(of: wtReal(a)),
           let iIntegration = order.firstIndex(of: wtReal(integration)), let iP = order.firstIndex(of: wtReal(p)) {
            expect(iDeep < iA, "deepest child before its parent, got \(order)")
            expect(iA < iP && iIntegration < iP, "every descendant before the parent, got \(order)")
        } else {
            expect(false, "removalOrder is missing a worktree: \(order)")
        }
        expect(WorktreeCleanupCore.removalOrder(childA).map(wtReal) == [wtReal(deep), wtReal(a)],
               "removalOrder of a subtree is deepest first")

        let refused = WorktreeCleanupCore.remove(parent, repoRoot: sb.repo, busyDirs: [])
        expect(refused != nil, "unique work in the group: remove without confirmation must refuse")
        expect([p, a, integration, deep].allSatisfy(wtExists), "nothing may be deleted when refused")
        expect(wtExists(a + "/Sources/Logic.swift"), "unique file must still be there")

        let removed = WorktreeCleanupCore.remove(parent, repoRoot: sb.repo, trash: trasher(sb), busyDirs: [])
        expect(removed == nil, "removal with the Trash should succeed, got \(String(describing: removed))")
        expect([p, a, integration, deep].allSatisfy { !wtExists($0) }, "every worktree of the family is gone")
        let inTrash = trashed(sb, "a")
        expect(inTrash.map { text($0 + "/Sources/Logic.swift") } == "func compute() -> Int { 42 }\n",
               "the unique work went to the Trash, not away: \(String(describing: inTrash))")
        expect(trashed(sb, "p") == nil && trashed(sb, "deep") == nil, "clean worktrees are removed with git, not trashed")
        let branches = try sb.branches()
        expect(["main", "parent", "child-a", "child-integration", "grandchild"].allSatisfy(branches.contains),
               "branches must survive, got \(branches)")
        let registered = try sb.worktreePaths()
        expect(registered == [sb.repo, wtReal(sb.base) + "/p/.work-copies/build/wt/a"] || registered == [sb.repo, a],
               "the trashed worktree stays registered (its folder is in the Trash), the rest are gone, got \(registered)")
    }

    // 4. Only disposable changes: lane config, identical to a committed copy, generated. Plus a near-miss that stays unique.
    static func case4Disposable() throws {
        let sb = try WTSandbox()
        let p = sb.base + "/p"
        let c = p + "/.work-copies/build/wt/c"
        let d = p + "/.work-copies/build/wt/d"
        try sb.addWorktree(p, branch: "parent")
        try sb.write("notes/spec.md", "# Spec\nshared notes\n", in: p)
        try sb.commit("parent notes", in: p)
        try sb.addWorktree(c, branch: "lane")
        try sb.addWorktree(d, branch: "lane-d")
        try sb.write(".claude/launch.json", "{\n  \"port\": 3101,\n  \"name\": \"web\"\n}\n", in: d)
        try sb.write("e2e/server-env.json", "{\"PORT\":\"3101\"}\n", in: d)
        try sb.write("config/ports.env", "PORT=3101\nDEBUG_PORT=9330\n", in: c)
        try sb.write("notes/spec.md", "# Spec\nshared notes\n", in: c)   // identical to the parent branch's committed copy
        try sb.write("node_modules/pkg/index.js", "module.exports = 1\n", in: c)
        try sb.write(".DS_Store", "x", in: c)
        try sb.write("notes/spec.md", "# Spec\nedited in lane d\n", in: d) // same path, different content

        let result = scan(sb)
        guard let parent = find(result, p), let lane = find(result, c), let laneD = find(result, d) else {
            expect(false, "p, c or d missing from the scan"); return
        }
        expect(lane.verdict == .disposable, "only disposable changes, \(describe(lane))")
        expect(lane.verdict.removable && !lane.verdict.hasUniqueWork, "disposable is removable")
        expect(!lane.changes.contains { $0.kind == .unique }, "nothing unique expected, \(describe(lane))")
        let launch = change(laneD, ".claude/launch.json")
        expect(launch?.kind == .unique, "launch.json edits are work, \(describe(laneD))")
        expect(launch?.added == 1 && launch?.removed == 1, "launch.json is a one-line change, got \(String(describing: launch))")
        expect(change(laneD, "e2e/server-env.json")?.kind == .unique, "server-env.json edits are work, \(describe(laneD))")
        expect(change(lane, "config/ports.env")?.kind == .laneConfig, "a digits-only diff is lane config, \(describe(lane))")
        let spec = change(lane, "notes/spec.md")
        expect(spec?.kind == .identicalToCommitted, "same blob as the parent branch, \(describe(lane))")
        expect(spec?.matchedRef?.contains("parent") == true, "matchedRef should name the parent branch, got \(String(describing: spec?.matchedRef))")
        expect(lane.changes.contains { $0.path.hasPrefix("node_modules") && $0.kind == .generated }, "node_modules is generated, \(describe(lane))")
        expect(change(lane, ".DS_Store")?.kind == .generated, ".DS_Store is generated, \(describe(lane))")

        expect(laneD.verdict == .unique, "same path with different content is unique, \(describe(laneD))")
        expect(change(laneD, "notes/spec.md")?.kind == .unique, "spec.md differs from every ref, \(describe(laneD))")

        expect(parent.verdict == .clean, "parent has an unmerged commit but no changes: clean, \(describe(parent))")
        expect(!parent.inMain, "parent has a commit that is not in main")
        expect(parent.groupVerdict == .unique, "group verdict is unique because of d, \(describe(parent))")

        let refusedGroup = WorktreeCleanupCore.remove(parent, repoRoot: sb.repo, busyDirs: [])
        expect(refusedGroup != nil, "the group has unique work: refuse")
        expect([p, c, d].allSatisfy(wtExists), "nothing deleted when refused")

        let removedLane = WorktreeCleanupCore.remove(lane, repoRoot: sb.repo, busyDirs: [])
        expect(removedLane == nil, "a disposable worktree is removed without confirmation, got \(String(describing: removedLane))")
        expect(!wtExists(c), "c is gone")
        let backup = try sb.git(["for-each-ref", "--format=%(refname)", "refs/cala-backups/work/"])
        expect(!backup.isEmpty, "forced removal must first publish a snapshot")
        let ports = try sb.git(["show", backup + ":config/ports.env"])
        expect(ports.contains("3101"), "the snapshot contains the exact port change")
        expect(wtExists(p) && wtExists(d), "the parent and the sibling are untouched")
        let laneBranches = try sb.branches()
        expect(laneBranches.contains("lane"), "branch survives")
    }

    // 5. Unique code: never deleted. Without the Trash it refuses; with it the folder goes to the Trash whole, and git
    // keeps its registration (the entry shows as prunable) so nothing it references is lost.
    static func case5UniqueAndTrash() throws {
        let sb = try WTSandbox()
        let wt = sb.base + "/w5"
        try sb.addWorktree(wt, branch: "feat")
        let edited = "func a() -> Int { 1 }\nfunc b(_ x: Int) -> Int { x * 2 + a() }\n"
        try sb.write("Sources/App.swift", edited, in: wt)
        try sb.write("Sources/New.swift", "struct Fresh { let value = \"new file\" }\n", in: wt)
        try sb.write("node_modules/x/y.js", "generated\n", in: wt)

        let result = scan(sb)
        guard let node = find(result, wt) else { expect(false, "worktree missing"); return }
        expect(node.verdict == .unique, "\(describe(node))")
        expect(node.verdict.hasUniqueWork && !node.verdict.removable, "unique is never removable")
        let app = change(node, "Sources/App.swift")
        expect(app?.kind == .unique && app?.status.contains("M") == true, "modified logic is unique, \(describe(node))")
        expect((app?.added ?? 0) >= 1, "added lines counted, got \(String(describing: app))")
        expect(change(node, "Sources/New.swift")?.kind == .unique, "new source file is unique, \(describe(node))")

        let refused = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, busyDirs: [])
        expect(refused != nil, "removal without the Trash must refuse")
        expect(wtExists(wt + "/Sources/New.swift") && wtExists(wt + "/Sources/App.swift"), "files must remain")

        let moved = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, trash: trasher(sb), busyDirs: [])
        expect(moved == nil, "moving to the Trash should succeed, got \(String(describing: moved))")
        expect(!wtExists(wt), "the folder left its place")
        guard let inTrash = trashed(sb, "w5") else { expect(false, "the folder is not in the Trash"); return }
        expect(text(inTrash + "/Sources/App.swift") == edited, "the edit is in the Trash")
        expect(text(inTrash + "/Sources/New.swift") == "struct Fresh { let value = \"new file\" }\n", "the new file is in the Trash")
        let after = scan(sb)
        expect(after.prunable.contains { wtReal($0.path) == wtReal(wt) || $0.path.hasSuffix("/w5") },
               "git keeps the registration, now an entry whose folder is gone, got \(after.prunable.map(\.path))")
        let featBranches = try sb.branches()
        expect(featBranches.contains("feat"), "branch survives")
    }

    // 6. Locked worktrees are never removed, alone or as part of a family.
    static func case6Locked() throws {
        let sb = try WTSandbox()
        let l = sb.base + "/l"
        let p = sb.base + "/holder"
        let c = p + "/.work-copies/wt/c"
        try sb.addWorktree(l, branch: "locked-one")
        try sb.addWorktree(p, branch: "holder")
        try sb.addWorktree(c, branch: "locked-child")
        try sb.git(["worktree", "lock", "--reason", "test", l])
        try sb.git(["worktree", "lock", "--reason", "test", c])

        let result = scan(sb)
        guard let node = find(result, l), let holder = find(result, p), let child = find(result, c) else {
            expect(false, "worktrees missing from the scan"); return
        }
        expect(node.locked, "locked flag")
        expect(node.verdict == .locked && node.groupVerdict == .locked, "locked verdict, \(describe(node))")
        expect(!node.verdict.removable && !node.verdict.hasUniqueWork && !node.verdict.allowsEmptying, "locked is never touched")
        expect(WorktreeCleanupCore.remove(node, repoRoot: sb.repo, busyDirs: []) != nil, "locked: refuse")
        expect(WorktreeCleanupCore.remove(node, repoRoot: sb.repo, trash: trasher(sb), busyDirs: []) != nil, "locked: refuse even to the Trash")
        expect(wtExists(l), "locked worktree is untouched")

        expect(child.verdict == .locked, "nested locked child, \(describe(child))")
        expect(holder.verdict == .cleanMerged, "the holder itself is clean, \(describe(holder))")
        expect(holder.groupVerdict == .locked, "a locked descendant locks the group, \(describe(holder))")
        expect(WorktreeCleanupCore.remove(holder, repoRoot: sb.repo, trash: trasher(sb), busyDirs: []) != nil, "group with a locked child: refuse")
        expect(wtExists(p) && wtExists(c), "neither the holder nor its locked child may be deleted")
    }

    // 7. Prunable entries: only the ones given, only when safe; never an unmounted volume.
    static func outcome(_ result: [String: String?], _ entry: WorktreePrunable) -> String?? {
        if let value = result[entry.path] { return value }
        if let value = result[entry.adminDir] { return value }
        return nil
    }

    static func case7Prunable() throws {
        let sb = try WTSandbox()
        let x = sb.base + "/x", y = sb.base + "/y", z = sb.base + "/z", live = sb.base + "/live", lk = sb.base + "/lk"
        try sb.addWorktree(x, branch: "bx")
        try sb.addWorktree(y, branch: "by")
        try sb.addWorktree(z, branch: "bz")
        try sb.addWorktree(live, branch: "blive")
        try sb.addWorktree(lk, branch: "blk")
        try FileManager.default.removeItem(atPath: x)
        try FileManager.default.removeItem(atPath: z)
        let gitdirFile = sb.repo + "/.git/worktrees/y/gitdir"
        expect(wtExists(gitdirFile), "fixture: admin gitdir file of y should exist")
        expect(!wtExists("/Volumes/NoExiste-xyz"), "fixture: the fake volume must not exist")
        try Data("/Volumes/NoExiste-xyz/y/.git\n".utf8).write(to: URL(fileURLWithPath: gitdirFile))
        try sb.git(["worktree", "lock", "--reason", "keep", lk])
        try FileManager.default.removeItem(atPath: lk)

        let result = scan(sb)
        guard let px = result.prunable.first(where: { wtReal($0.path) == x }),
              let py = result.prunable.first(where: { $0.path.hasPrefix("/Volumes/NoExiste-xyz") }),
              let pz = result.prunable.first(where: { wtReal($0.path) == z }) else {
            expect(false, "x, y (unmounted volume) and z should all be listed as prunable, got \(result.prunable.map(\.path))"); return
        }
        expect(!result.prunable.contains { wtReal($0.path) == live }, "a live worktree is not prunable")
        expect(!px.reason.isEmpty, "the reason should be filled in")
        expect(px.adminDir.hasPrefix(sb.repo + "/.git/worktrees/") && wtExists(px.adminDir), "adminDir is <common-dir>/worktrees/<id>, got \(px.adminDir)")
        expect(!px.onUnmountedVolume && !pz.onUnmountedVolume, "ordinary missing directories are not an unmounted volume")
        expect(py.onUnmountedVolume, "/Volumes/<missing> counts as an unmounted volume")

        // Entries fabricated for things that must never be pruned.
        let fakeLive = WorktreePrunable(path: live, reason: "fake", adminDir: sb.repo + "/.git/worktrees/live", onUnmountedVolume: false)
        let fakeLocked = WorktreePrunable(path: lk, reason: "fake", adminDir: sb.repo + "/.git/worktrees/lk", onUnmountedVolume: false)
        expect(wtExists(fakeLive.adminDir) && wtExists(fakeLocked.adminDir), "fixture: admin dirs exist")

        let outcomes = WorktreeCleanupCore.prune([px, py, fakeLive, fakeLocked], repoRoot: sb.repo)
        let ox = outcome(outcomes, px)
        expect(ox != nil, "x should have an outcome, got \(outcomes)")
        if let inner = ox { expect(inner == nil, "x should be pruned cleanly, got \(String(describing: inner))") }
        expect(!wtExists(px.adminDir), "x admin dir should be removed")
        expect(wtExists(py.adminDir), "the unmounted-volume entry must be left alone")
        if let oy = outcome(outcomes, py) { expect(oy != nil, "y is not pruned, so its outcome cannot be a success") }
        expect(wtExists(pz.adminDir), "z was not in the given entries: never a global prune")
        expect(wtExists(fakeLive.adminDir), "an entry whose directory still exists must not be pruned")
        expect(wtExists(live), "a live worktree is untouched")
        expect(wtExists(fakeLocked.adminDir), "a locked entry must not be pruned")
        if let ol = outcome(outcomes, fakeLive) { expect(ol != nil, "live entry is refused") }
        let remaining = try sb.git(["worktree", "list", "--porcelain"])
        expect(!remaining.contains("/x\n"), "x should no longer be registered")
        expect(remaining.contains("/Volumes/NoExiste-xyz/y"), "y should still be registered")
    }
}

// MARK: - Runner

let wtCases: [(String, () throws -> Void)] = [
    ("1 clean and merged", WTCases.case1CleanMerged),
    ("2 detached on ancestor", WTCases.case2DetachedOnAncestor),
    ("3 nested worktrees", WTCases.case3Nested),
    ("4 disposable config", WTCases.case4Disposable),
    ("5 unique work goes to the Trash", WTCases.case5UniqueAndTrash),
    ("snapshot keeps new work and leaves ignored work in the copy", {
        let sb = try WTSandbox()
        let wt = sb.base + "/local"
        try sb.addWorktree(wt, branch: "local")
        try sb.write("new file.txt", "draft", in: wt)
        try sb.write(".work-copies/notes", "personal", in: wt)
        guard let node = WTCases.find(WTCases.scan(sb), wt) else { expect(false, "missing worktree"); return }
        expect(node.changes.contains { $0.path == ".work-copies/notes" && $0.kind == .unique }, "unknown ignored work is unique")
        let result = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, trash: WTCases.trasher(sb), busyDirs: [])
        expect(result == nil, "snapshot failed: \(String(describing: result))")
        let ref = try sb.git(["for-each-ref", "--format=%(refname)", "refs/cala-backups/"])
        let draft = try sb.git(["show", ref + ":new file.txt"])
        expect(draft == "draft", "untracked content is recoverable")
        expect(wtRun("/usr/bin/git", ["cat-file", "-e", ref + ":.work-copies/notes"], cwd: sb.repo).status != 0, "ignored data stays private")
    }),
    ("6 locked", WTCases.case6Locked),
    ("7 prunable", WTCases.case7Prunable),
]

for (name, run) in wtCases {
    wtCurrentCase = name
    do {
        try run()
    } catch {
        FileHandle.standardError.write(Data("FAIL worktrees [\(name)]: \(error)\n".utf8))
        WTSandbox.cleanupAll()
        exit(1)
    }
    WTSandbox.cleanupAll()
    print("PASS \(name)")
}
print("OK worktrees")
