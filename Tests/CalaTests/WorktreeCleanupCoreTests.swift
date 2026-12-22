import XCTest
import Foundation
@testable import Cala

// Contract tests for the worktree classifier in Sources/Cala/WorktreeCleanupCore.swift.
// Every case runs against real `git init` repositories in a unique temporary directory
// that is deleted in tearDown. Nothing here touches real worktrees or launches Cala.
// The cases 1-7 live in `WTCases` verbatim in Checks/Worktrees/main.swift as well.

fileprivate func expect(_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String,
                        file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertTrue(condition(), message(), file: file, line: line)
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
    var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
    env["GIT_CONFIG_GLOBAL"] = "/dev/null"
    env["GIT_CONFIG_NOSYSTEM"] = "1"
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
    static var idleUsage: WorktreeProcessUsage {
        .init(owners: [:], watchers: [], inaccessible: 0, loginAccounts: [], ownInspectionFailed: false)
    }

    static func usage(at path: String) -> WorktreeProcessUsage {
        .init(owners: [WorktreeCleanupCore.realPath(path): [.init(pid: 42, name: "Test editor")]],
              watchers: [], inaccessible: 0, loginAccounts: [], ownInspectionFailed: false)
    }

    static var live: [WTSandbox] = []
    static var savedEnv: [(String, String?)] = []
    let base: String
    let repo: String

    init(withRepo: Bool = true) throws {
        CleanupBundle.applicationSupport = { URL(fileURLWithPath: $0).deletingLastPathComponent() }
        // Give the code under test the same clean Git environment as fixture setup.
        if WTSandbox.live.isEmpty {
            let inherited = ProcessInfo.processInfo.environment
            let keys = Set(inherited.keys.filter { $0.hasPrefix("GIT_") }).union(["GIT_CONFIG_GLOBAL", "GIT_CONFIG_NOSYSTEM"])
            WTSandbox.savedEnv = keys.map { ($0, inherited[$0]) }
            for key in keys { unsetenv(key) }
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
        try write("config/service.json", "{\n  \"port\": 3000,\n  \"name\": \"web\"\n}\n")
        try write("tests/settings.json", "{\"PORT\":\"3000\"}\n")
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

        expect(WorktreeCleanupCore.remove(node, repoRoot: sb.repo, busyDirs: []) != nil, "unconfirmed removal refused")
        let message = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true)
        expect(!scan(sb).prunable.contains { $0.path == node.path }, "only this registration was pruned")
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

        let removed = WorktreeCleanupCore.remove(parent, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true)
        expect(removed != nil, "groups are informational")
        expect([p, a, integration, deep].allSatisfy(wtExists), "every nested copy stays in place")
    }

    // 4. Config edits and unverified files require review, including when a parent branch holds the same blob.
    static func case4ConfigRequiresReview() throws {
        let sb = try WTSandbox()
        let p = sb.base + "/p"
        let c = p + "/.work-copies/build/wt/c"
        let d = p + "/.work-copies/build/wt/d"
        try sb.addWorktree(p, branch: "parent")
        try sb.write("notes/spec.md", "# Spec\nshared notes\n", in: p)
        try sb.commit("parent notes", in: p)
        try sb.addWorktree(c, branch: "lane")
        try sb.addWorktree(d, branch: "lane-d")
        try sb.write("config/service.json", "{\n  \"port\": 3101,\n  \"name\": \"web\"\n}\n", in: d)
        try sb.write("tests/settings.json", "{\"PORT\":\"3101\"}\n", in: d)
        try sb.write("config/ports.env", "PORT=3101\nDEBUG_PORT=9330\n", in: c)
        try sb.write("notes/spec.md", "# Spec\nshared notes\n", in: c)   // identical to the parent branch's committed copy
        try sb.write("node_modules/pkg/index.js", "module.exports = 1\n", in: c)
        try sb.write(".DS_Store", "x", in: c)
        try sb.write("notes/spec.md", "# Spec\nedited in lane d\n", in: d) // same path, different content

        let result = scan(sb)
        guard let parent = find(result, p), let lane = find(result, c), let laneD = find(result, d) else {
            expect(false, "p, c or d missing from the scan"); return
        }
        expect(lane.verdict == .unique && !lane.verdict.removable, "modified settings requires review")
        let launch = change(laneD, "config/service.json")
        expect(launch?.kind == .unique, "launch.json edits are work, \(describe(laneD))")
        expect(launch?.added == 1 && launch?.removed == 1, "launch.json is a one-line change, got \(String(describing: launch))")
        expect(change(laneD, "tests/settings.json")?.kind == .unique, "server-env.json edits are work, \(describe(laneD))")
        expect(change(lane, "config/ports.env")?.kind == .unique, "a port change is work, \(describe(lane))")
        let spec = change(lane, "notes/spec.md")
        expect(spec?.kind == .identicalToCommitted, "same blob as the parent branch, \(describe(lane))")
        expect(spec?.matchedRef?.contains("parent") == true, "matchedRef should name the parent branch, got \(String(describing: spec?.matchedRef))")
        expect(lane.changes.contains { $0.path.hasPrefix("node_modules") && $0.kind == .unique }, "package contents are not verified, \(describe(lane))")
        expect(change(lane, ".DS_Store")?.kind == .unique, "untracked files stay with the copy, \(describe(lane))")

        expect(laneD.verdict == .unique, "same path with different content is unique, \(describe(laneD))")
        expect(change(laneD, "notes/spec.md")?.kind == .unique, "spec.md differs from every ref, \(describe(laneD))")

        expect(parent.verdict == .clean, "parent has an unmerged commit but no changes: clean, \(describe(parent))")
        expect(!parent.inMain, "parent has a commit that is not in main")
        expect(parent.groupVerdict == .unique, "group verdict is unique because of d, \(describe(parent))")

        let refusedGroup = WorktreeCleanupCore.remove(parent, repoRoot: sb.repo, busyDirs: [])
        expect(refusedGroup != nil, "the group has unique work: refuse")
        expect([p, c, d].allSatisfy(wtExists), "nothing deleted when refused")

        expect(WorktreeCleanupCore.remove(lane, repoRoot: sb.repo, busyDirs: []) != nil, "no unconfirmed deletion")
        let removedLane = WorktreeCleanupCore.remove(lane, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true)
        expect(removedLane == nil, "the confirmed copy is deleted, got \(String(describing: removedLane))")
        expect(!wtExists(c), "c is gone")
        let backup = try sb.git(["for-each-ref", "--format=%(refname)", "refs/cala-backups/work/"])
        expect(!backup.isEmpty, "deletion publishes a snapshot")
        let ports = try sb.git(["show", backup + ":config/ports.env"])
        expect(ports.contains("3101"), "the snapshot contains the exact port change")
        expect(wtExists(p) && wtExists(d), "the parent and the sibling are untouched")
        let laneBranches = try sb.branches()
        expect(laneBranches.contains("lane"), "branch survives")
    }

    // 5. A confirmed deletion saves tracked and untracked work.
    static func case5UniqueAndSnapshot() throws {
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
        expect(refused != nil, "removal without confirmation must refuse")
        expect(wtExists(wt + "/Sources/New.swift") && wtExists(wt + "/Sources/App.swift"), "files must remain")

        let moved = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true)
        expect(moved == nil, "confirmed removal should succeed, got \(String(describing: moved))")
        expect(!wtExists(wt), "the folder left its place")
        let ref = try sb.git(["for-each-ref", "--format=%(refname)", "refs/cala-backups/work/"])
        let recovered = try sb.git(["show", ref + ":Sources/App.swift"])
        let newFile = try sb.git(["show", ref + ":Sources/New.swift"])
        expect(recovered == edited.trimmingCharacters(in: .newlines), "the edit is recoverable")
        expect(newFile.contains("new file"), "the new file is recoverable")
        expect(!scan(sb).prunable.contains { $0.path.hasSuffix("/w5") }, "registration removed")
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
        expect(WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true) != nil, "locked: refuse even to the Trash")
        expect(wtExists(l), "locked worktree is untouched")

        expect(child.verdict == .locked, "nested locked child, \(describe(child))")
        expect(holder.verdict == .cleanMerged, "the holder itself is clean, \(describe(holder))")
        expect(holder.groupVerdict == .locked, "a locked descendant locks the group, \(describe(holder))")
        expect(WorktreeCleanupCore.remove(holder, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true) != nil, "group with a locked child: refuse")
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

        let outcomes = WorktreeCleanupCore.prune([px, py, fakeLive, fakeLocked], repoRoot: sb.repo, processUsage: { WTSandbox.idleUsage })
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

// MARK: - Extra cases (8 and 9 of the contract, plus verdict properties and busy handling): XCTest only

extension WTCases {
    // 0. Verdict helper properties.
    static func case0VerdictProperties() {
        for verdict in [WorktreeVerdict.cleanMerged, .clean, .disposable] {
            expect(verdict.removable, "\(verdict) is removable")
            expect(!verdict.hasUniqueWork, "\(verdict) has nothing unsaved")
            expect(verdict.allowsEmptying, "\(verdict) may be emptied")
        }
        expect(!WorktreeVerdict.unique.removable, "unique is not removable")
        expect(WorktreeVerdict.unique.hasUniqueWork, "unique only goes to the Trash")
        expect(WorktreeVerdict.unique.allowsEmptying, "unique may still have its dependencies emptied")
        for verdict in [WorktreeVerdict.locked, .busy, .foreignNested("/x"), .error("boom")] {
            expect(!verdict.removable, "\(verdict) is not removable")
            expect(!verdict.hasUniqueWork, "\(verdict) cannot go to the Trash")
            expect(!verdict.allowsEmptying, "\(verdict) is never emptied")
        }
    }

    // 8a. Ignored files outside the generated list, and untracked build-looking folders that are not ignored, stay unique.
    static func case8UniqueIgnoredAndUntracked() throws {
        let sb = try WTSandbox()
        let e1 = sb.base + "/e1", e2 = sb.base + "/e2"
        try sb.addWorktree(e1, branch: "env-one")
        try sb.addWorktree(e2, branch: "env-two")
        try sb.write(".env.local", "SECRET=1\n", in: e1)
        try sb.write("settings.local.json", "{\"token\": \"x\"}\n", in: e1)
        try sb.write("dist/bundle.js", "console.log(1)\n", in: e2)   // not ignored: an untracked file, not generated

        let result = scan(sb)
        guard let env = find(result, e1), let dist = find(result, e2) else { expect(false, "worktrees missing"); return }
        expect(env.verdict == .unique, "\(describe(env))")
        let secret = change(env, ".env.local")
        expect(secret?.kind == .unique && secret?.status == "!!", ".env.local is ignored but unique, \(describe(env))")
        expect(change(env, "settings.local.json")?.kind == .unique, "*.local.* is unique, \(describe(env))")
        expect(dist.verdict == .unique, "untracked dist/ that is not ignored is unique, \(describe(dist))")
        expect(change(dist, "dist/bundle.js")?.kind == .unique, "\(describe(dist))")
    }

    // 8b. Detached HEAD with a commit no ref reaches: unique. Moved to the Trash, git keeps its registration, so the
    // commit survives; cleaning that entry later saves it in a cala-backups ref (not a branch) first.
    static func case8OrphanCommit() throws {
        let sb = try WTSandbox()
        let wt = sb.base + "/orph"
        try sb.addWorktree(wt, detach: true)
        try sb.write("lost.txt", "only here\n", in: wt)
        try sb.commit("orphan work", in: wt)
        let head = try sb.head(in: wt)

        let result = scan(sb)
        guard let node = find(result, wt) else { expect(false, "worktree missing"); return }
        expect(node.detached && node.branch == nil, "detached")
        expect(node.changes.isEmpty, "the tree itself is clean, \(describe(node))")
        expect(node.orphanCommits == 1, "one commit is not reachable from any branch, remote or tag, got \(node.orphanCommits)")
        expect(!node.inMain, "orphan commit is not in main")
        expect(node.verdict == .unique, "\(describe(node))")
        expect(WorktreeCleanupCore.remove(node, repoRoot: sb.repo, busyDirs: []) != nil, "without confirmation: refuse")
        expect(wtExists(wt), "worktree untouched")

        let moved = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true)
        expect(moved == nil, "confirmed removal should succeed, got \(String(describing: moved))")
        expect(!wtExists(wt), "folder moved")
        expect(wtRun("/usr/bin/git", ["cat-file", "-e", head + "^{commit}"], cwd: sb.repo).status == 0, "the orphan commit is still there")
        expect(!scan(sb).prunable.contains { $0.path.hasSuffix("/orph") }, "registration pruned")
        let ref = "refs/cala-backups/orphan/orph-" + String(head.prefix(8))
        let target = wtRun("/usr/bin/git", ["rev-parse", "--verify", "-q", ref], cwd: sb.repo)
        expect(target.status == 0 && target.out.trimmingCharacters(in: .whitespacesAndNewlines) == head,
               "\(ref) should point to the orphan HEAD, got \(target.out)")
        let branches = try sb.branches()
        expect(!branches.contains { $0.contains("cala-backups") }, "the backup ref is not a branch")
    }

    // 8c. A repository of another project inside the worktree blocks everything.
    static func case8ForeignNested() throws {
        let sb = try WTSandbox()
        let wt = sb.base + "/f"
        try sb.addWorktree(wt, branch: "foreign")
        let other = wt + "/vendor/other"
        try FileManager.default.createDirectory(atPath: other, withIntermediateDirectories: true)
        try sb.git(["init", "-q", "-b", "main"], in: other)
        try sb.git(["config", "user.name", "Cala Test"], in: other)
        try sb.git(["config", "user.email", "test@example.com"], in: other)
        try sb.git(["config", "commit.gpgsign", "false"], in: other)
        try sb.write("lib.txt", "someone else's work\n", in: other)
        try sb.commit("other", in: other)

        let result = scan(sb)
        guard let node = find(result, wt) else { expect(false, "worktree missing"); return }
        expect(isForeign(node.verdict), "another repo inside: foreignNested, \(describe(node))")
        expect(isForeign(node.groupVerdict), "group verdict follows, \(describe(node))")
        expect(!node.verdict.removable, "not removable")
        expect(WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true) != nil, "foreignNested: refuse even when confirmed")
        expect(wtExists(other + "/lib.txt"), "the foreign repo must be untouched")
    }

    // Busy directories: reported by the caller, matched by path or subpath, never by a shared name prefix.
    static func caseBusy() throws {
        let sb = try WTSandbox()
        let b = sb.base + "/b"
        let p = sb.base + "/bp"
        let c = p + "/.work-copies/wt/c"
        try sb.addWorktree(b, branch: "bb")
        try sb.addWorktree(p, branch: "bp")
        try sb.addWorktree(c, branch: "bc")

        for (label, busy) in [("subpath", [b + "/Sources"]), ("exact path", [b])] as [(String, [String])] {
            guard let node = find(scan(sb, busy: busy), b) else { expect(false, "b missing"); return }
            expect(node.verdict == .busy && node.groupVerdict == .busy, "\(label) inside the worktree is busy, \(describe(node))")
        }
        let notBusy: [(String, [String]?)] = [("nil (inspection unavailable)", nil), ("empty", []),
                                              ("sibling sharing a name prefix", [b + "-other/Sources"]),
                                              ("parent folder", [sb.base]), ("elsewhere", ["/tmp"])]
        for (label, busy) in notBusy {
            guard let node = find(scan(sb, busy: busy), b) else { expect(false, "b missing"); return }
            expect(node.verdict == .cleanMerged, "\(label) must not mark the worktree busy, \(describe(node))")
        }

        let result = scan(sb, busy: [c + "/Sources"])
        guard let parent = find(result, p), let child = find(result, c) else { expect(false, "bp/c missing"); return }
        expect(child.verdict == .busy, "\(describe(child))")
        expect(parent.verdict == .cleanMerged, "the parent itself is idle, \(describe(parent))")
        expect(parent.groupVerdict == .busy, "a busy descendant makes the group busy, \(describe(parent))")
        expect(WorktreeCleanupCore.remove(parent, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true) != nil, "busy group: refuse")
        expect(wtExists(p) && wtExists(c), "nothing deleted")
    }
}

// MARK: - Regression cases from the review (XCTest only): each one fails without its fix

extension WTCases {
    static func initForeignRepo(_ sb: WTSandbox, at path: String) throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        try sb.git(["init", "-q", "-b", "main"], in: path)
        try sb.git(["config", "commit.gpgsign", "false"], in: path)
        try sb.write("w.txt", "someone else's work\n", in: path)
        try sb.commit("other", in: path)
    }

    // 1. Another repository or worktree inside a generated folder, even one that holds known inner worktrees.
    static func r1ForeignInsideGenerated() throws {
        let sb = try WTSandbox()
        try sb.write(".git/info/exclude", "build/\n")
        let p = sb.base + "/p", child = p + "/.work-copies/wt/a"
        try sb.addWorktree(p, branch: "p")
        try sb.addWorktree(child, branch: "a")
        let other = sb.base + "/other"
        try initForeignRepo(sb, at: other)
        let foreignWT = p + "/.work-copies/foreign"
        try sb.git(["worktree", "add", "-q", "-b", "f", foreignWT], in: other)
        try sb.write("precious.txt", "uncommitted\n", in: foreignWT)

        let j = sb.base + "/j"
        try sb.addWorktree(j, branch: "j")
        try initForeignRepo(sb, at: j + "/build/lib")

        let result = scan(sb)
        guard let parent = find(result, p), let lib = find(result, j) else { expect(false, "p or j missing"); return }
        expect(parent.verdict == .foreignNested(foreignWT), "a foreign worktree in .work-copies blocks, \(describe(parent))")
        expect(lib.verdict == .foreignNested(j + "/build/lib"), "a repository inside build/ blocks, \(describe(lib))")
        expect(WorktreeCleanupCore.remove(parent, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true) != nil, "refuse")
        expect(WorktreeCleanupCore.remove(lib, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true) != nil, "refuse")
        expect(wtExists(foreignWT + "/precious.txt") && wtExists(j + "/build/lib/w.txt"), "foreign work untouched")
    }

    // 2a. A clean worktree is removed without --force: a file that appears after the last check stops git.
    static func r2CleanRemovedWithoutForce() throws {
        let sb = try WTSandbox()
        let wt = sb.base + "/c"
        try sb.addWorktree(wt, branch: "c")
        guard let node = find(scan(sb), wt) else { expect(false, "missing"); return }
        expect(node.verdict == .cleanMerged, describe(node))
        WorktreeCleanupCore.beforeRemoveHook = { p in
            if wtReal(p) == wtReal(wt) { try? Data("late work\n".utf8).write(to: URL(fileURLWithPath: wt + "/late.txt")) }
        }
        defer { WorktreeCleanupCore.beforeRemoveHook = nil }
        let message = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true)
        expect(message != nil, "git must refuse a worktree that gained a file")
        expect(text(wt + "/late.txt") == "late work\n", "the late file must survive")
    }

    // 2b. In-place edits are included in the snapshot taken at deletion.
    static func r2ChangedContentSinceScanSaved() throws {
        let sb = try WTSandbox()
        let u = sb.base + "/u", l = sb.base + "/l"
        try sb.addWorktree(u, branch: "u")
        try sb.addWorktree(l, branch: "l")
        try sb.write("notes.txt", "abc\n", in: u)
        try sb.write("config/service.json", "{\n  \"port\": 3101,\n  \"name\": \"web\"\n}\n", in: l)
        let first = scan(sb)
        guard let un = find(first, u), let ln = find(first, l) else { expect(false, "missing"); return }
        expect(un.verdict == .unique && ln.verdict == .unique, "\(describe(un)) \(describe(ln))")
        try sb.write("notes.txt", "xyz\n", in: u)   // same size
        try sb.write("config/service.json", "{\n  \"port\": 3102,\n  \"name\": \"web\"\n}\n", in: l)
        expect(WorktreeCleanupCore.remove(un, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true) == nil, "same-size edit")
        let ref = try XCTUnwrap(calaRefs(sb).first)
        XCTAssertEqual(try sb.git(["show", ref + ":notes.txt"]), "xyz")
        expect(WorktreeCleanupCore.remove(ln, repoRoot: sb.repo, busyDirs: []) != nil, "missing confirmation")
        expect(wtExists(l + "/config/service.json"), "unconfirmed work remains")
    }

    // 3. skip-worktree and assume-unchanged hide edits from git status: they are unique.
    static func r3HiddenTrackedEditsAreUnique() throws {
        let sb = try WTSandbox()
        let a = sb.base + "/a", d = sb.base + "/d", same = sb.base + "/same"
        try sb.addWorktree(a, branch: "a")
        try sb.addWorktree(d, branch: "d")
        try sb.addWorktree(same, branch: "same")
        try sb.write("Sources/App.swift", "func a() -> Int { 42 } // work\n", in: a)
        try sb.git(["update-index", "--skip-worktree", "Sources/App.swift"], in: a)
        try sb.write("Sources/App.swift", "func a() -> Int { 7 }\n", in: d)
        try sb.git(["update-index", "--assume-unchanged", "Sources/App.swift"], in: d)
        try sb.git(["update-index", "--skip-worktree", "README.md"], in: same)   // flagged but unchanged

        let result = scan(sb)
        guard let na = find(result, a), let nd = find(result, d), let ns = find(result, same) else { expect(false, "missing"); return }
        expect(change(na, "Sources/App.swift")?.kind == .unique && na.verdict == .unique, "skip-worktree edit, \(describe(na))")
        expect(change(nd, "Sources/App.swift")?.kind == .unique && nd.verdict == .unique, "assume-unchanged edit, \(describe(nd))")
        expect(ns.verdict == .cleanMerged, "a flagged file equal to HEAD is no change, \(describe(ns))")
        expect(WorktreeCleanupCore.remove(na, repoRoot: sb.repo, busyDirs: []) != nil, "refuse unconfirmed")
    }

    // 4. Generated by name: ambiguous names only as the ignored entry itself; build-only names anywhere. build/,
    // .cache/ and .wrangler/ are never generated.
    static func r4GeneratedByName() throws {
        let sb = try WTSandbox()
        try sb.write(".git/info/exclude", "*.local.json\n/build/\n.site/\n*.tsbuildinfo\nnext-env.d.ts\n.wrangler/\nlogs/\n")
        let wt = sb.base + "/g"
        try sb.addWorktree(wt, branch: "g")
        try sb.write("tools/build/prod.local.json", "{\"token\": \"work\"}\n", in: wt)
        try sb.write("build/out.o", "obj\n", in: wt)
        try sb.write(".site/index.html", "<p>mine</p>\n", in: wt)
        try sb.write("app.tsbuildinfo", "{}\n", in: wt)
        try sb.write("next-env.d.ts", "/// ref\n", in: wt)
        try sb.write(".wrangler/state/v3/x", "cache\n", in: wt)
        try sb.write("logs/dist/report.txt", "mine\n", in: wt)   // ambiguous name below an ignored folder

        guard let node = find(scan(sb), wt) else { expect(false, "missing"); return }
        expect(change(node, "tools/build/prod.local.json")?.kind == .unique, "a file below a folder named build is not generated, \(describe(node))")
        expect(change(node, "build/out.o")?.kind == .unique, "build/ holds signed apps and disk images: never generated, \(describe(node))")
        expect(change(node, ".site/index.html")?.kind == .unique, ".site is not generated, \(describe(node))")
        expect(change(node, "app.tsbuildinfo")?.kind == .unique, describe(node))
        expect(change(node, "next-env.d.ts")?.kind == .unique, describe(node))
        expect(change(node, ".wrangler/state/v3/x")?.kind == .unique, ".wrangler keeps a local database: never generated, \(describe(node))")
        expect(node.changes.contains { $0.path.hasPrefix("logs/dist") && $0.kind == .unique }, describe(node))
        expect(node.verdict == .unique, describe(node))

        // .DS_Store is generated ignored or not; next-env.d.ts and *.tsbuildinfo only when ignored.
        expect(WorktreeCleanupCore.isGenerated(".DS_Store", status: "??", isDir: false), "an untracked .DS_Store is generated")
        expect(WorktreeCleanupCore.isGenerated("a/.DS_Store", status: "!!", isDir: false), "an ignored .DS_Store is generated")
        expect(!WorktreeCleanupCore.isGenerated("next-env.d.ts", status: "??", isDir: false), "untracked next-env.d.ts is someone's file")
        expect(!WorktreeCleanupCore.isGenerated("out/", status: "!!", isDir: true, gitEntry: false), "ambiguous name found by Cala")
    }

    // 5. process inspection failed: nothing is removed.
    static func r5UnknownBusyRemovesNothing() throws {
        let sb = try WTSandbox()
        let wt = sb.base + "/b"
        try sb.addWorktree(wt, branch: "b")
        guard let node = find(scan(sb, busy: []), wt) else { expect(false, "missing"); return }
        let message = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: nil)
        expect(message?.hasSuffix("could not check which folders are in use") == true, "\(String(describing: message))")
        expect(wtExists(wt), "nothing removed")
    }

    // 6. A prunable detached entry with a commit on no branch: pruning keeps it in refs/cala-backups first.
    static func r6PruneKeepsOrphanCommits() throws {
        let sb = try WTSandbox()
        let wt = sb.base + "/gone"
        try sb.addWorktree(wt, detach: true)
        try sb.write("o.txt", "orphan\n", in: wt)
        try sb.commit("orphan work", in: wt)
        let head = try sb.head(in: wt)
        try FileManager.default.removeItem(atPath: wt)

        guard let entry = scan(sb).prunable.first(where: { wtReal($0.path) == wtReal(wt) || $0.path.hasSuffix("/gone") }) else {
            expect(false, "prunable entry missing"); return
        }
        expect(entry.orphanCommits == 1, "one commit on no branch, got \(entry.orphanCommits)")
        let busy = WorktreeProcessUsage(owners: [entry.adminDir: [.init(pid: 42, name: "Git")]], watchers: [],
                                        inaccessible: 0, loginAccounts: [], ownInspectionFailed: false)
        let unknown = WorktreeProcessUsage(owners: [:], watchers: [], inaccessible: 1,
                                           loginAccounts: [], ownInspectionFailed: true)
        for usage in [busy, unknown, nil] as [WorktreeProcessUsage?] {
            let refused = WorktreeCleanupCore.prune([entry], repoRoot: sb.repo, processUsage: { usage })
            expect(refused[entry.path] != .some(nil), "Pruning must stop when the Git record is in use or use is unknown.")
            expect(wtExists(entry.adminDir), "The Git record must still exist.")
        }
        let result = WorktreeCleanupCore.prune([entry], repoRoot: sb.repo, processUsage: { WTSandbox.idleUsage })
        expect(result[entry.path] == .some(nil), "pruned, got \(result)")
        let ref = "refs/cala-backups/orphan/gone-" + String(head.prefix(8))
        let target = wtRun("/usr/bin/git", ["rev-parse", "--verify", "-q", ref], cwd: sb.repo)
        expect(target.out.trimmingCharacters(in: .whitespacesAndNewlines) == head, "\(ref) keeps the orphan, got \(target.out)")
        expect(!wtExists(entry.adminDir), "admin folder removed")
    }

    // 7. Line counts never follow symlinks and never read files over 8 MB.
    static func r7LineCountsSafe() throws {
        let sb = try WTSandbox()
        let wt = sb.base + "/lc"
        try sb.addWorktree(wt, branch: "lc")
        try sb.write("outside.txt", "1\n2\n3\n", in: sb.base)
        try FileManager.default.createSymbolicLink(atPath: wt + "/link.txt", withDestinationPath: sb.base + "/outside.txt")
        let big = String(repeating: "line\n", count: 1_800_000)   // 9 MB
        try sb.write("big.txt", big, in: wt)
        guard let node = find(scan(sb), wt) else { expect(false, "missing"); return }
        let link = change(node, "link.txt"), large = change(node, "big.txt")
        expect(link?.added == 0, "a symlink's target is not read, got \(String(describing: link))")
        expect(large?.added == 0 && large?.binary == true && large?.bytes == Int64(big.utf8.count),
               "a file over 8 MB counts by size, got \(String(describing: large))")
    }

    // 9. git status could not read a folder (exit 0 with a warning): error, never removable.
    static func r9UnreadableFolderIsError() throws {
        let sb = try WTSandbox()
        let wt = sb.base + "/k"
        try sb.addWorktree(wt, branch: "k")
        try sb.write("secret/x.txt", "hidden work\n", in: wt)
        chmod(wt + "/secret", 0)
        defer { chmod(wt + "/secret", 0o755) }
        guard let node = find(scan(sb), wt) else { expect(false, "missing"); return }
        if case .error = node.verdict {} else { expect(false, "unreadable folder must be an error, \(describe(node))") }
        expect(WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true) != nil, "refuse")
        chmod(wt + "/secret", 0o755)
        expect(text(wt + "/secret/x.txt") == "hidden work\n", "nothing deleted")
    }

    // 10. Commits only the worktree's HEAD reflog remembers are orphans; a detached HEAD on main and amended
    // branch commits (kept by the branch reflog) are not.
    static func r10ReflogOrphans() throws {
        let sb = try WTSandbox()
        let l = sb.base + "/lost", m = sb.base + "/onmain", b = sb.base + "/amended"
        try sb.addWorktree(l, detach: true)
        try sb.write("lost.txt", "x\n", in: l)
        try sb.commit("reflog only", in: l)
        let lost = try sb.head(in: l)
        try sb.git(["checkout", "-q", "--detach", "main"], in: l)
        try sb.addWorktree(m, detach: true)
        try sb.addWorktree(b, branch: "amended")
        try sb.write("b.txt", "1\n", in: b)
        try sb.commit("first", in: b)
        try sb.write("b.txt", "2\n", in: b)
        try sb.git(["add", "-A"], in: b)
        try sb.git(["commit", "-q", "--amend", "-m", "first again"], in: b)

        let result = scan(sb)
        guard let nl = find(result, l), let nm = find(result, m), let nb = find(result, b) else { expect(false, "missing"); return }
        expect(nl.orphanCommits == 1 && nl.verdict == .unique, "reflog-only commit, \(describe(nl)) orphans=\(nl.orphanCommits)")
        expect(nm.orphanCommits == 0 && nm.verdict == .cleanMerged, "detached on main, \(describe(nm))")
        expect(nb.orphanCommits == 0, "amended commits stay in the branch reflog, got \(nb.orphanCommits)")
        // Once its folder is gone, cleaning the entry keeps the reflog-only commit in a cala-backups ref first.
        try FileManager.default.removeItem(atPath: l)
        guard let entry = scan(sb).prunable.first(where: { $0.path.hasSuffix("/lost") }) else { expect(false, "entry missing"); return }
        expect(WorktreeCleanupCore.prune([entry], repoRoot: sb.repo, processUsage: { WTSandbox.idleUsage })[entry.path] == .some(nil), "pruned")
        let ref = "refs/cala-backups/reflog/lost-" + String(lost.prefix(8))
        let target = wtRun("/usr/bin/git", ["rev-parse", "--verify", "-q", ref], cwd: sb.repo)
        expect(target.out.trimmingCharacters(in: .whitespacesAndNewlines) == lost, "\(ref) keeps the reflog commit, got \(target.out)")
    }

    // 11. A prunable entry whose parent folder is gone counts as an unmounted volume and is not touched.
    static func r11MissingParentIsUnmounted() throws {
        let sb = try WTSandbox()
        let holder = sb.base + "/disk", wt = holder + "/w"
        try sb.addWorktree(wt, branch: "w")
        try FileManager.default.removeItem(atPath: holder)
        guard let entry = scan(sb).prunable.first(where: { $0.path.hasSuffix("/disk/w") }) else { expect(false, "missing"); return }
        expect(entry.onUnmountedVolume, "parent folder missing: treated as unmounted")
        let result = WorktreeCleanupCore.prune([entry], repoRoot: sb.repo, processUsage: { WTSandbox.idleUsage })
        expect(result[entry.path] != .some(nil), "not pruned, got \(result)")
        expect(wtExists(entry.adminDir), "admin folder kept")
    }

    // 13. Without origin/HEAD, main or master nothing counts as merged (the current branch is not "main").
    static func r13NoMainBranchMeansNotMerged() throws {
        let sb = try WTSandbox()
        try sb.git(["branch", "-m", "main", "develop"])
        let wt = sb.base + "/dev"
        try sb.addWorktree(wt, branch: "feature", from: "develop")
        let result = scan(sb)
        guard let node = find(result, wt) else { expect(false, "missing"); return }
        expect(!node.inMain && node.changes.isEmpty, "no main branch: clean files, never merged, \(describe(node))")
        expect(node.verificationIssue?.step == .base, "the missing base requires review, \(describe(node))")
        expect(result.mainBranch != "develop", "the current branch is not taken for main, got \(result.mainBranch)")
    }
}

// MARK: - Second review round (XCTest only)

extension WTCases {
    // R2-1. An ignored FILE named like an ambiguous folder (analysis/out, target) is someone's work.
    static func r2_1IgnoredFileNamedLikeBuildFolderIsUnique() throws {
        let sb = try WTSandbox()
        try sb.write(".git/info/exclude", "out\ntarget\ncoverage\n")
        let wt = sb.base + "/f"
        try sb.addWorktree(wt, branch: "f")
        try sb.write("analysis/out", "hours of results\n", in: wt)
        try sb.write("target", "deploy target notes\n", in: wt)
        try sb.write("coverage/lcov.info", "generated\n", in: wt)
        guard let node = find(scan(sb), wt) else { expect(false, "missing"); return }
        expect(change(node, "analysis/out")?.kind == .unique, "an ignored file named out is unique, \(describe(node))")
        expect(change(node, "target")?.kind == .unique, "an ignored file named target is unique, \(describe(node))")
        expect(change(node, "coverage/")?.kind == .unique, "the ignored coverage/ folder is generated, \(describe(node))")
        expect(node.verdict == .unique, describe(node))
    }

    // R2-2. Checked again right before EACH removal: an ignored .env.local that appears in the parent while its
    // inner worktree is being removed stops the parent (git without --force would drop an ignored file silently).
    static func r2_2EachPathIsCheckedRightBeforeRemoval() throws {
        let sb = try WTSandbox()
        let par = sb.base + "/par", kid = par + "/.work-copies/kid", clean = sb.base + "/clean"
        try sb.addWorktree(par, branch: "par")
        try sb.addWorktree(kid, branch: "kid")
        try sb.addWorktree(clean, branch: "clean")
        let result = scan(sb)
        guard let parent = find(result, par), let lone = find(result, clean) else { expect(false, "missing"); return }
        expect(parent.groupVerdict == .cleanMerged && lone.verdict == .cleanMerged, "\(describe(parent)) \(describe(lone))")
        WorktreeCleanupCore.beforeRemoveHook = { p in
            if wtReal(p) == wtReal(par) { try? Data("SECRET=1\n".utf8).write(to: URL(fileURLWithPath: par + "/.env.local")) }
            if wtReal(p) == wtReal(clean) { try? Data("SECRET=2\n".utf8).write(to: URL(fileURLWithPath: clean + "/.env.local")) }
        }
        defer { WorktreeCleanupCore.beforeRemoveHook = nil }
        expect(WorktreeCleanupCore.remove(parent, repoRoot: sb.repo, busyDirs: []) != nil, "parent refused")
        expect(wtExists(kid), "groups stay together")
        expect(!wtExists(par + "/.env.local"), "group move hook was never called")
        expect(WorktreeCleanupCore.remove(lone, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true) != nil, "clean refused")
        expect(text(clean + "/.env.local") == "SECRET=2\n", "the new ignored file in the clean worktree survives")
    }

    // R2-3. Xcode's clean package checkouts under build/SourcePackages are dependencies, not someone else's repository.
    // (build/ itself is the user's: it is unique, never generated.)
    static func r2_3XcodePackageCheckoutsAreNotForeign() throws {
        let sb = try WTSandbox()
        try sb.write(".git/info/exclude", "build/\n")
        let wt = sb.base + "/xc"
        try sb.addWorktree(wt, branch: "xc")
        try initForeignRepo(sb, at: sb.base + "/dep")
        try sb.git(["clone", "-q", sb.base + "/dep", wt + "/build/SourcePackages/checkouts/dep"], in: sb.base)
        guard let node = find(scan(sb), wt) else { expect(false, "missing"); return }
        expect(!isForeign(node.verdict) && node.verdict == .unique, "clean package checkouts are not another project, \(describe(node))")
    }

    // R2-5. Rebase -i with fixup on a branch leaves intermediates only in the HEAD reflog: not orphans.
    static func r2_5RebaseIntermediatesAreNotOrphans() throws {
        let sb = try WTSandbox()
        let wt = sb.base + "/sq"
        try sb.addWorktree(wt, branch: "sq")
        for n in ["one", "two", "three"] {
            try sb.write(n + ".txt", n + "\n", in: wt)
            try sb.commit(n, in: wt)
        }
        try sb.write("m.txt", "m\n")
        try sb.commit("main moves")
        let editor = "sed -i '' '3s/^pick/fixup/'"
        let r = wtRun("/usr/bin/env", ["GIT_SEQUENCE_EDITOR=" + editor, "/usr/bin/git", "-c", "commit.gpgsign=false", "rebase", "-q", "-i", "main"], cwd: wt)
        expect(r.status == 0, "fixture: rebase failed \(r.out)")
        guard let node = find(scan(sb), wt) else { expect(false, "missing"); return }
        expect(node.orphanCommits == 0 && node.verdict == .clean, "rebase leftovers are not work, \(describe(node)) orphans=\(node.orphanCommits)")
    }

    // R2-7. The re-scan of the group before removal catches what changed after the list was shown.
    static func r2_7SubtreeRescanCatchesLateChanges() throws {
        let sb = try WTSandbox()
        let other = sb.base + "/other"
        try initForeignRepo(sb, at: other)
        func family(_ x: String) throws -> (p: String, k: String, g: String) {
            let p = sb.base + "/" + x, k = p + "/.work-copies/k", g = k + "/.work-copies/g"
            try sb.addWorktree(p, branch: x)
            try sb.addWorktree(k, branch: x + "-k")
            try sb.addWorktree(g, branch: x + "-g")
            return (p, k, g)
        }
        let cases: [(String, Bool, ((p: String, k: String, g: String)) throws -> Void)] = [
            ("new unique file in a grandchild", true, { f in try sb.write("late.swift", "let work = 1\n", in: f.g) }),
            ("new inner worktree", true, { f in try sb.addWorktree(f.p + "/.work-copies/new", branch: "late-new") }),
            ("new .env.local", true, { f in try sb.write(".env.local", "SECRET=1\n", in: f.k) }),
            ("lock after the scan", true, { f in try sb.git(["worktree", "lock", f.g]) }),
            ("new foreign clone", true, { f in try sb.git(["clone", "-q", other, f.p + "/.work-copies/clone"], in: sb.base) }),
            ("same-size edit", true, { f in try sb.write("notes.txt", "xyz\n", in: f.g) }),
        ]
        var families: [(String, (p: String, k: String, g: String))] = []
        for (i, c) in cases.enumerated() { families.append((c.0, try family("f\(i)"))) }
        try sb.write("notes.txt", "abc\n", in: families[5].1.g)   // unique at scan time, edited later
        let result = scan(sb)
        for (i, c) in cases.enumerated() {
            let f = families[i].1
            guard let node = find(result, f.p) else { expect(false, "\(c.0): family missing"); continue }
            try c.2(f)
            let message = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: c.1, busyDirs: [])
            expect(message != nil, "\(c.0): removal must refuse")
            expect([f.p, f.k, f.g].allSatisfy(wtExists), "\(c.0): nothing of the family may be removed")
        }
    }
}

// MARK: - Third review round (XCTest only)

extension WTCases {
    // R3-1. A dependency checkout with a local, unpushed commit (pip install -e git+…) blocks; a clean one that its
    // remote has (an Xcode package checkout) does not.
    static func r3_1DependencyCheckoutsAreInspected() throws {
        let sb = try WTSandbox()
        try sb.write(".git/info/exclude", ".venv/\nbuild/\nnode_modules/\n")
        let dep = sb.base + "/dep"
        try initForeignRepo(sb, at: dep)
        let v = sb.base + "/v", xc = sb.base + "/xc", nm = sb.base + "/nm"
        try sb.addWorktree(v, branch: "v")
        try sb.addWorktree(xc, branch: "xc")
        try sb.addWorktree(nm, branch: "nm")
        try sb.git(["clone", "-q", dep, v + "/.venv/src/dep"], in: sb.base)
        try sb.write("lib.py", "def f(): return 42  # my fix\n", in: v + "/.venv/src/dep")
        try sb.commit("local fix, not pushed", in: v + "/.venv/src/dep")
        try sb.git(["clone", "-q", dep, xc + "/build/SourcePackages/checkouts/dep"], in: sb.base)
        try sb.git(["clone", "-q", dep, nm + "/node_modules/@scope/pkg"], in: sb.base)
        try sb.write("w.txt", "edited, not committed\n", in: nm + "/node_modules/@scope/pkg")

        let result = scan(sb)
        guard let nv = find(result, v), let nx = find(result, xc), let nn = find(result, nm) else { expect(false, "missing"); return }
        expect(nv.verdict == .foreignNested(v + "/.venv/src/dep"), "an unpushed commit in .venv/src blocks, \(describe(nv))")
        expect(nn.verdict == .foreignNested(nm + "/node_modules/@scope/pkg"), "an uncommitted edit in a scoped package blocks, \(describe(nn))")
        expect(!isForeign(nx.verdict) && nx.verdict == .unique, "a clean checkout its remote has is not another project (build/ is unique), \(describe(nx))")
        expect(WorktreeCleanupCore.remove(nv, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true) != nil, "refuse")
        expect(wtExists(v + "/.venv/src/dep/lib.py"), "the local fix survives")
    }

    // R3-2. A rebase run with HEAD detached keeps its new commits only in the HEAD reflog: they count. A rebase -i on
    // a branch (it returns to refs/heads/…) still does not.
    static func r3_2DetachedRebaseCommitsAreOrphans() throws {
        let sb = try WTSandbox()
        let d = sb.base + "/drb", b = sb.base + "/brb"
        try sb.addWorktree(d, detach: true)
        try sb.write("d.txt", "detached work\n", in: d)
        try sb.commit("detached work", in: d)
        try sb.addWorktree(b, branch: "brb")
        for n in ["one", "two"] { try sb.write(n + ".txt", n + "\n", in: b); try sb.commit(n, in: b) }
        try sb.write("m.txt", "m\n")
        try sb.commit("main moves")
        expect(wtRun("/usr/bin/git", ["-c", "commit.gpgsign=false", "rebase", "-q", "main"], cwd: d).status == 0, "fixture: detached rebase")
        let rebased = try sb.head(in: d)
        try sb.git(["checkout", "-q", "--detach", "main"], in: d)
        let editor = "sed -i '' '2s/^pick/fixup/'"
        let r = wtRun("/usr/bin/env", ["GIT_SEQUENCE_EDITOR=" + editor, "/usr/bin/git", "-c", "commit.gpgsign=false", "rebase", "-q", "-i", "main"], cwd: b)
        expect(r.status == 0, "fixture: rebase -i failed \(r.out)")

        let result = scan(sb)
        guard let nd = find(result, d), let nb = find(result, b) else { expect(false, "missing"); return }
        expect(nd.verdict == .unique && nd.orphanTips.contains(rebased), "the detached rebase result is kept, \(describe(nd)) tips=\(nd.orphanTips)")
        expect(nb.orphanCommits == 0 && nb.verdict == .clean, "rebase -i on a branch is not orphan work, \(describe(nb)) orphans=\(nb.orphanCommits)")
    }
}

// MARK: - Fourth review round (XCTest only)

extension WTCases {
    static func clone(_ sb: WTSandbox, _ from: String, to path: String) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try sb.git(["clone", "-q", from, path], in: sb.base)
        try sb.git(["config", "commit.gpgsign", "false"], in: path)
    }

    // R4-1. A hand-made ignored file (.env, a file in an ignored notes/ folder) inside a clean, pushed dependency
    // checkout is lost with the worktree: it blocks. Build output the dependency ignores (dist/, its own
    // node_modules) still does not.
    static func r4_1IgnoredHandMadeFileInDependencyCheckoutBlocks() throws {
        let sb = try WTSandbox()
        try sb.write(".git/info/exclude", ".venv/\nnode_modules/\n")
        let dep = sb.base + "/dep"
        try initForeignRepo(sb, at: dep)
        let v = sb.base + "/v", n = sb.base + "/n", g = sb.base + "/g"
        for (path, branch) in [(v, "v"), (n, "n"), (g, "g")] { try sb.addWorktree(path, branch: branch) }
        let vdep = v + "/.venv/src/dep", ndep = n + "/node_modules/pkg", gdep = g + "/node_modules/pkg"
        for d in [vdep, ndep, gdep] { try clone(sb, dep, to: d) }
        try sb.write(".git/info/exclude", ".env\ndist/\nnode_modules/\n", in: vdep)
        try sb.write(".env", "TOKEN=typed by hand\n", in: vdep)
        try sb.write(".git/info/exclude", "notes/\n", in: ndep)
        try sb.write("notes/todo.txt", "my notes\n", in: ndep)
        try sb.write(".git/info/exclude", "dist/\nnode_modules/\n", in: gdep)
        try sb.write("dist/bundle.js", "built\n", in: gdep)
        try sb.write("node_modules/x/index.js", "installed\n", in: gdep)

        let result = scan(sb)
        guard let nv = find(result, v), let nn = find(result, n), let ng = find(result, g) else { expect(false, "missing"); return }
        expect(nv.verdict == .foreignNested(vdep), "an ignored .env in .venv/src blocks, \(describe(nv))")
        expect(nn.verdict == .foreignNested(ndep), "an ignored hand-made file in node_modules/<pkg> blocks, \(describe(nn))")
        expect(ng.verdict == .unique, "build output inside the dependency does not block, \(describe(ng))")
        expect(WorktreeCleanupCore.remove(nv, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true) != nil, "refuse")
        expect(wtExists(vdep + "/.env"), "the .env survives")
    }

    // R4-2. A commit only a local tag reaches is lost with the checkout: it blocks. A tag on a pushed commit does not.
    static func r4_2TagOnlyCommitInDependencyCheckoutBlocks() throws {
        let sb = try WTSandbox()
        try sb.write(".git/info/exclude", "node_modules/\n")
        let dep = sb.base + "/dep"
        try initForeignRepo(sb, at: dep)
        let t = sb.base + "/t", ok = sb.base + "/ok"
        try sb.addWorktree(t, branch: "t")
        try sb.addWorktree(ok, branch: "ok")
        let tdep = t + "/node_modules/pkg", okdep = ok + "/node_modules/pkg"
        try clone(sb, dep, to: tdep)
        try clone(sb, dep, to: okdep)
        try sb.write("fix.js", "patched\n", in: tdep)
        try sb.commit("only on a tag", in: tdep)
        try sb.git(["tag", "my-fix"], in: tdep)
        try sb.git(["reset", "-q", "--hard", "HEAD~1"], in: tdep)
        try sb.git(["tag", "pushed"], in: okdep)

        let result = scan(sb)
        guard let nt = find(result, t), let no = find(result, ok) else { expect(false, "missing"); return }
        expect(nt.verdict == .foreignNested(tdep), "a commit only a local tag keeps blocks, \(describe(nt))")
        expect(no.verdict == .unique, "a tag on a pushed commit does not block, \(describe(no))")
    }

    // R4-3. Checkouts nested in node_modules (node_modules/a/node_modules/b, scoped @x/y at any depth, pnpm's
    // .pnpm/<pkg@v>/node_modules/<pkg>) are inspected. Symlinks are not followed. Deeper than the limit blocks.
    static func r4_3NestedDependencyCheckoutsAreInspected() throws {
        let sb = try WTSandbox()
        try sb.write(".git/info/exclude", "node_modules/\n")
        let dep = sb.base + "/dep"
        try initForeignRepo(sb, at: dep)
        let a = sb.base + "/a", b = sb.base + "/b", c = sb.base + "/c", d = sb.base + "/d", e = sb.base + "/e"
        for (path, branch) in [(a, "a"), (b, "b"), (c, "c"), (d, "d"), (e, "e")] { try sb.addWorktree(path, branch: branch) }

        try sb.write("node_modules/lib/package.json", "{}\n", in: a)
        let adep = a + "/node_modules/lib/node_modules/inner"
        try clone(sb, dep, to: adep)
        try sb.write("w.txt", "edited, not committed\n", in: adep)

        try sb.write("node_modules/lib/package.json", "{}\n", in: b)
        let bdep = b + "/node_modules/lib/node_modules/@x/y"
        try clone(sb, dep, to: bdep)
        try sb.write("y.js", "local fix\n", in: bdep)
        try sb.commit("not pushed", in: bdep)

        let cdep = c + "/node_modules/.pnpm/y@1.0.0/node_modules/y"
        try clone(sb, dep, to: cdep)
        try sb.write("w.txt", "edited in the pnpm store\n", in: cdep)

        // d: a nested checkout that is clean, plus a symlinked node_modules pointing at a dirty checkout outside.
        let outside = sb.base + "/outside/node_modules/z"
        try clone(sb, dep, to: outside)
        try sb.write("w.txt", "dirty, but outside the worktree\n", in: outside)
        try clone(sb, dep, to: d + "/node_modules/lib/node_modules/clean")
        try sb.write("node_modules/other/package.json", "{}\n", in: d)
        try FileManager.default.createSymbolicLink(atPath: d + "/node_modules/other/node_modules",
                                                   withDestinationPath: sb.base + "/outside/node_modules")
        try FileManager.default.createSymbolicLink(atPath: d + "/node_modules/linked", withDestinationPath: outside)

        // e: nested deeper than the limit.
        var deep = e + "/node_modules"
        for _ in 0...WorktreeCleanupCore.dependencyDepthLimit { deep += "/p/node_modules" }
        try sb.write("q/package.json", "{}\n", in: deep)

        let result = scan(sb)
        guard let na = find(result, a), let nb = find(result, b), let nc = find(result, c),
              let nd = find(result, d), let ne = find(result, e) else { expect(false, "missing"); return }
        expect(na.verdict == .foreignNested(adep), "node_modules/a/node_modules/b with an edit blocks, \(describe(na))")
        expect(nb.verdict == .foreignNested(bdep), "a nested scoped package with an unpushed commit blocks, \(describe(nb))")
        expect(nc.verdict == .foreignNested(cdep), "a pnpm store checkout with an edit blocks, \(describe(nc))")
        expect(nd.verdict == .unique, "a clean nested checkout passes and symlinks are not followed, \(describe(nd))")
        if case .error = ne.verdict {} else { expect(false, "deeper than the limit blocks, \(describe(ne))") }
    }
}

// MARK: - Fifth review round (XCTest only)

extension WTCases {
    static func refValue(_ sb: WTSandbox, _ ref: String) -> String? {
        let out = wtRun("/usr/bin/git", ["rev-parse", "--verify", "-q", ref], cwd: sb.repo)
        return out.status == 0 ? out.out.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }
    static func calaRefs(_ sb: WTSandbox) -> [String] {
        wtRun("/usr/bin/git", ["for-each-ref", "--format=%(refname)", "refs/cala-backups/"], cwd: sb.repo).out
            .split(separator: "\n").map(String.init)
    }
    static func reachableFromAnyRef(_ sb: WTSandbox, _ sha: String) -> Bool {
        !wtRun("/usr/bin/git", ["for-each-ref", "--contains", sha, "--format=%(refname)"], cwd: sb.repo).out
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    static func node(_ sb: WTSandbox, _ path: String) throws -> WorktreeNode {
        guard let n = find(scan(sb), path) else { throw WTSetupError(description: "\(path) not scanned") }
        return n
    }

    // R5-3. Metadata tools write inside a pushed dependency checkout (egg-info, __pycache__, *.pyc, .eslintcache,
    // *.log, build/) does not block; a hand-made .env still does.
    static func r5_3DependencyMetadataDoesNotBlock() throws {
        let sb = try WTSandbox()
        try sb.write(".git/info/exclude", ".venv/\n")
        let up = sb.base + "/up"
        try FileManager.default.createDirectory(atPath: up, withIntermediateDirectories: true)
        try sb.git(["init", "-q", "-b", "main"], in: up)
        try sb.git(["config", "commit.gpgsign", "false"], in: up)
        try sb.write(".gitignore", "*.egg-info/\n.eggs/\n.tox/\n__pycache__/\n*.pyc\n.eslintcache\n*.log\nbuild/\n.env\n", in: up)
        try sb.write("setup.py", "from setuptools import setup\nsetup(name='dep')\n", in: up)
        try sb.commit("dep", in: up)
        let ok = sb.base + "/ok", env = sb.base + "/env"
        try sb.addWorktree(ok, branch: "ok")
        try sb.addWorktree(env, branch: "env")
        let okdep = ok + "/.venv/src/dep", envdep = env + "/.venv/src/dep"
        try clone(sb, up, to: okdep)
        try clone(sb, up, to: envdep)
        for d in [okdep, envdep] {
            try sb.write("dep.egg-info/PKG-INFO", "Metadata-Version: 2.1\nName: dep\n", in: d)
            try sb.write(".eggs/x/README", "x\n", in: d)
            try sb.write(".tox/py/log.txt", "x\n", in: d)
            try sb.write("pkg/__pycache__/m.cpython-312.pyc", "x", in: d)
            try sb.write("pkg/m.pyc", "x", in: d)
            try sb.write(".eslintcache", "{}", in: d)
            try sb.write("npm-debug.log", "x\n", in: d)
            try sb.write("build/lib/m.py", "x\n", in: d)
        }
        try sb.write(".env", "TOKEN=typed by hand\n", in: envdep)

        let result = scan(sb)
        guard let nok = find(result, ok), let nenv = find(result, env) else { expect(false, "missing"); return }
        expect(nok.verdict == .unique, "tool metadata does not block, \(describe(nok))")
        expect(nenv.verdict == .foreignNested(envdep), "a hand-made .env still blocks, \(describe(nenv))")
    }

    // R5-5. Dependency checkouts: a commit only a reflog keeps blocks; a package folder that cannot be read blocks;
    // a checkout anywhere inside (node_modules/.cache/gh-pages/<repo>) is found; too deep says so.
    static func r5_5DependencyCheckoutLowFindings() throws {
        let sb = try WTSandbox()
        try sb.write(".git/info/exclude", "node_modules/\n")
        let dep = sb.base + "/dep"
        try initForeignRepo(sb, at: dep)
        let rl = sb.base + "/rl", ur = sb.base + "/ur", gh = sb.base + "/gh", deep = sb.base + "/deep"
        for (p, b) in [(rl, "rl"), (ur, "ur"), (gh, "gh"), (deep, "deep")] { try sb.addWorktree(p, branch: b) }

        let rldep = rl + "/node_modules/pkg"
        try clone(sb, dep, to: rldep)
        try sb.write("w.txt", "local fix\n", in: rldep)
        try sb.git(["commit", "-q", "-am", "local fix"], in: rldep)
        try sb.git(["reset", "-q", "--hard", "HEAD~1"], in: rldep)

        try sb.write("node_modules/locked/node_modules/x/keep.txt", "inside\n", in: ur)
        chmod(ur + "/node_modules/locked", 0)
        defer { chmod(ur + "/node_modules/locked", 0o755) }

        let ghdep = gh + "/node_modules/.cache/gh-pages/site"
        try clone(sb, dep, to: ghdep)
        try sb.write("w.txt", "published locally\n", in: ghdep)
        try sb.git(["commit", "-q", "-am", "unpushed"], in: ghdep)

        var d = deep + "/node_modules"
        for _ in 0...WorktreeCleanupCore.dependencyDepthLimit { d += "/p/node_modules" }
        try sb.write("q/package.json", "{}\n", in: d)

        let result = scan(sb)
        guard let nrl = find(result, rl), let nur = find(result, ur), let ngh = find(result, gh), let ndeep = find(result, deep)
        else { expect(false, "missing"); return }
        expect(nrl.verdict == .foreignNested(rldep), "a reflog-only commit blocks, \(describe(nrl))")
        if case .error(let m) = nur.verdict { expect(m.contains("could not read"), "unreadable package: \(m)") }
        else { expect(false, "a package folder that cannot be read blocks, \(describe(nur))") }
        expect(WorktreeCleanupCore.remove(nur, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true) != nil, "refuse")
        expect(ngh.verdict == .foreignNested(ghdep), "a checkout inside node_modules/.cache is found, \(describe(ngh))")
        if case .error(let m) = ndeep.verdict { expect(m.contains("too deep"), "the message says too deep, got \(m)") }
        else { expect(false, "too deep blocks, \(describe(ndeep))") }
    }
}

// MARK: - Dependencies, caches, the Trash and activity (XCTest only)

extension WTCases {
    static func setModified(_ path: String, secondsAgo: TimeInterval) throws {
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-secondsAgo)], ofItemAtPath: path)
    }
    /// An npm install in `wt` (a package, an inner package, the install marker), every file older than the marker.
    static func npmInstall(_ sb: WTSandbox, in wt: String, marker: Bool = true) throws {
        let nm = wt + "/node_modules"
        try sb.write("node_modules/pkg/index.js", "module.exports = 1\n", in: wt)
        try sb.write("node_modules/pkg/package.json", "{\"name\":\"pkg\"}\n", in: wt)
        try sb.write("node_modules/.cache/tool/state.json", "{}\n", in: wt)
        for f in ["pkg/index.js", "pkg/package.json", ".cache/tool/state.json"] { try setModified(nm + "/" + f, secondsAgo: 7200) }
        if marker {
            try sb.write("node_modules/.package-lock.json", "{\"lockfileVersion\":3,\"packages\":{\"node_modules/pkg\":{},\"node_modules/linked\":{\"link\":true}}}\n", in: wt)
            try setModified(nm + "/.package-lock.json", secondsAgo: 3600)
        }
    }
    static func buildCache(_ sb: WTSandbox, in wt: String) throws {
        try sb.write(".build/CACHEDIR.TAG", "Signature: 8a477f597d28d172789f06886806bc55", in: wt)
        try sb.write(".build/debug/app.o", "output", in: wt)
    }

    static func regenerableKinds(_ node: WorktreeNode) -> [String] { node.regenerable.map(\.kind).sorted() }
    static func adminDir(_ sb: WTSandbox, _ wt: String) throws -> String {
        wtReal(try sb.git(["rev-parse", "--path-format=absolute", "--git-dir"], in: wt))
    }

    // C1. build/, .cache/ and .wrangler/ hold work (signed disk images, downloaded files, a local database): unique.
    static func cc1BuildCacheWranglerAreWork() throws {
        let sb = try WTSandbox()
        try sb.write(".git/info/exclude", "build/\n.cache/\n.wrangler/\n")
        let wt = sb.base + "/w"
        try sb.addWorktree(wt, branch: "w")
        try sb.write("build/Cala-1.0.dmg", "signed image\n", in: wt)
        try sb.write(".cache/images/photo.png", "downloaded\n", in: wt)
        try sb.write(".wrangler/state/v3/d1/db.sqlite", "local data\n", in: wt)
        guard let node = find(scan(sb), wt) else { expect(false, "missing"); return }
        for path in ["build/Cala-1.0.dmg", ".cache/images/photo.png", ".wrangler/state/v3/d1/db.sqlite"] {
            expect(change(node, path)?.kind == .unique, "\(path) is work, \(describe(node))")
        }
        expect(node.verdict == .unique && !node.verdict.removable, "the copy has unsaved work, \(describe(node))")
        expect(node.regenerable.isEmpty, "none of them is ever emptied, got \(node.regenerable)")
        for name in ["build/", ".cache/", ".wrangler/"] {
            expect(!WorktreeCleanupCore.isGenerated(name, status: "!!", isDir: true), "\(name) is not generated")
        }
    }

    // C2. A file in a package folder of node_modules newer than the install marker is a hand edit: unique, and the
    // folder is not emptied. Files written after the install in dot folders (.cache) are tool output.
    static func cc2NodeModulesHandEditIsWork() throws {
        let sb = try WTSandbox()
        try sb.write("package.json", "{\"name\":\"app\"}\n")
        try sb.write("package-lock.json", "{}\n")
        try sb.commit("node project")
        let clean = sb.base + "/clean", edited = sb.base + "/edited", cache = sb.base + "/cache", nomark = sb.base + "/nomark"
        for (p, b) in [(clean, "clean"), (edited, "edited"), (cache, "cache"), (nomark, "nomark")] {
            try sb.addWorktree(p, branch: b)
            try npmInstall(sb, in: p, marker: p != nomark)
        }
        try sb.write("node_modules/pkg/index.js", "module.exports = 2 // patched by hand\n", in: edited)
        try sb.write("node_modules/.cache/tool/state.json", "{\"new\":1}\n", in: cache)

        let result = scan(sb)
        guard let nc = find(result, clean), let ne = find(result, edited), let nk = find(result, cache), let nn = find(result, nomark)
        else { expect(false, "missing"); return }
        for node in [nc, ne, nk, nn] {
            expect(node.verdict == .unique && node.regenerable.isEmpty, "npm package bytes are unverified")
        }
        expect(WorktreeCleanupCore.remove(ne, repoRoot: sb.repo, busyDirs: []) != nil && wtExists(edited + "/node_modules/pkg/index.js"),
               "the hand edit is never deleted")
    }

    /// A project with every ecosystem emptying knows, committed on main.
    static func everyEcosystem(_ sb: WTSandbox) throws {
        try sb.write(".gitignore", """
            node_modules/
            .next/
            .nuxt/
            .output/
            .svelte-kit/
            .angular/
            .turbo/
            .parcel-cache/
            .vercel
            .build/
            target/
            __pycache__/
            .pytest_cache/
            .mypy_cache/
            .ruff_cache/
            .tox/
            .nox/
            .env.local

            """)
        try sb.write("package.json", "{\"name\":\"app\",\"dependencies\":{\"nuxt\":\"3\",\"@sveltejs/kit\":\"2\",\"@angular/core\":\"17\"},\"devDependencies\":{\"turbo\":\"1\",\"parcel\":\"2\"}}\n")
        try sb.write("package-lock.json", "{}\n")
        try sb.write("next.config.js", "module.exports = {}\n")
        try sb.write("vercel.json", "{}\n")
        try sb.write("Package.swift", "// swift-tools-version:5.9\n")
        try sb.write("Cargo.toml", "[package]\nname = \"app\"\n")
        try sb.write("pyproject.toml", "[project]\nname = \"app\"\n")
        try sb.write("tox.ini", "[tox]\n")
        try sb.write("noxfile.py", "import nox\n")
        try sb.write("app/main.py", "print(1)\n")
        try sb.commit("every ecosystem")
    }

    static func fillEveryEcosystem(_ sb: WTSandbox, in wt: String) throws {
        try npmInstall(sb, in: wt)
        for dir in [".next", ".nuxt", ".output", ".svelte-kit", ".angular", ".turbo", ".parcel-cache"] {
            try sb.write(dir + "/cache/blob.bin", "built\n", in: wt)
        }
        try sb.write(".vercel/project.json", "{\"projectId\":\"p\"}\n", in: wt)
        try sb.write(".vercel/output/static/index.html", "<p>built</p>\n", in: wt)
        for dir in [".build", "target", ".pytest_cache", ".mypy_cache", ".ruff_cache"] {
            try sb.write(dir + "/CACHEDIR.TAG", "Signature: 8a477f597d28d172789f06886806bc55\n", in: wt)
            try sb.write(dir + "/debug/out.o", "object\n", in: wt)
        }
        try sb.write("app/__pycache__/main.cpython-312.pyc", "pyc", in: wt)
        try sb.write(".tox/py312/lib/x.py", "x\n", in: wt)
        try sb.write(".nox/tests/lib/x.py", "x\n", in: wt)
    }

    // Known project layouts still need evidence that their files can be regenerated.
    static func cc3EmptiesEveryEcosystem() throws {
        let sb = try WTSandbox()
        try everyEcosystem(sb)
        let wt = sb.base + "/eco"
        try sb.addWorktree(wt, branch: "eco")
        try fillEveryEcosystem(sb, in: wt)
        try sb.write("Sources/Work.swift", "let unsaved = 1\n", in: wt)
        try sb.write("README.md", "# Edited\n", in: wt)
        try sb.write(".env.local", "SECRET=1\n", in: wt)
        try sb.write("outside/keep.txt", "outside the copy\n", in: sb.base)
        try FileManager.default.createSymbolicLink(atPath: wt + "/node_modules/linked", withDestinationPath: sb.base + "/outside")

        guard let node = find(scan(sb), wt) else { expect(false, "missing"); return }
        expect(node.verdict == .unique, "the copy has unsaved work, \(describe(node))")
        expect(regenerableKinds(node).isEmpty, "no verified directories expected, got \(regenerableKinds(node))")
        expect(wtExists(wt + "/node_modules/pkg/index.js"), "unverified dependency remains")
        let result = WorktreeCleanupCore.emptyRegenerable(node, repoRoot: sb.repo, busyDirs: [])
        expect(result.emptied.isEmpty, "no folders emptied, got \(result.problems)")
        expect(result.emptied.isEmpty, "unverified folders retained, got \(result.emptied)")
        expect(wtExists(wt + "/.next/cache/blob.bin"), "ignored files stay intact")
        expect(text(wt + "/Sources/Work.swift") == "let unsaved = 1\n", "unsaved code stays")
        expect(text(wt + "/README.md") == "# Edited\n", "uncommitted edits stay")
        expect(text(wt + "/.env.local") == "SECRET=1\n", "ignored work stays")
        expect(text(wt + "/package.json") != nil && text(wt + "/Package.swift") != nil, "tracked files stay")
        expect(wtExists(wt + "/.vercel/project.json"), "the Vercel project link stays")
        expect(text(sb.base + "/outside/keep.txt") == "outside the copy\n", "a symlink's target is never followed")
        let registered = try sb.worktreePaths()
        expect(registered.contains(wtReal(wt)), "the copy is still a worktree")
        let admin = try adminDir(sb, wt)
        let left = (try? FileManager.default.contentsOfDirectory(atPath: admin + "/" + WorktreeCleanupCore.stagingName)) ?? []
        expect(left.isEmpty, "nothing is left in the staging folder, got \(left)")
        guard let after = find(scan(sb), wt) else { expect(false, "missing after"); return }
        expect(after.regenerable.isEmpty && after.verdict == .unique, "nothing left to empty and the work is still there, \(describe(after))")
    }

    // D2. Not emptied: no install marker, no lockfile, a symlink instead of the folder, a tracked file inside, a git
    // checkout inside, a cache without its CACHEDIR.TAG, a tool folder without its tool, and never .venv, build,
    // dist, .cache, vendor or Pods.
    static func cc4SkipsWhatIsNotSafe() throws {
        let sb = try WTSandbox()
        try sb.write(".gitignore", "node_modules/\n.next/\n.nuxt/\n.build/\ntarget/\n.venv/\nbuild/\ndist/\n.cache/\nvendor/\nPods/\n")
        try sb.write("package.json", "{\"name\":\"app\"}\n")
        try sb.write("next.config.js", "module.exports = {}\n")
        try sb.write("Package.swift", "// swift\n")
        try sb.write("Cargo.toml", "[package]\n")
        try sb.write("tracked-next/next.config.js", "module.exports = {}\n")
        try sb.write("tracked-next/.next/keep.txt", "tracked\n")
        try sb.git(["add", "-f", "tracked-next/.next/keep.txt"])
        try sb.commit("project without lockfile")
        let dep = sb.base + "/dep"
        try initForeignRepo(sb, at: dep)

        let nolock = sb.base + "/nolock", sym = sb.base + "/sym", git = sb.base + "/git", other = sb.base + "/other"
        for (p, b) in [(nolock, "nolock"), (sym, "sym"), (git, "git"), (other, "other")] { try sb.addWorktree(p, branch: b) }
        try npmInstall(sb, in: nolock)                                      // no lockfile tracked
        try sb.write("real-next/cache/x", "x\n", in: sb.base)
        try FileManager.default.createSymbolicLink(atPath: sym + "/.next", withDestinationPath: sb.base + "/real-next")
        try sb.write("tracked-next/.next/cache/x", "x\n", in: sym)          // a tracked file inside
        try sb.write(".next/cache/x", "x\n", in: git)
        try clone(sb, dep, to: git + "/.next/standalone/dep")               // a git checkout inside
        try sb.write(".build/debug/out.o", "o\n", in: other)                // no CACHEDIR.TAG
        try sb.write("target/debug/out.o", "o\n", in: other)
        try sb.write(".nuxt/x", "x\n", in: other)                            // no nuxt config or dependency
        for d in [".venv/bin", "build", "dist", ".cache", "vendor", "Pods"] { try sb.write(d + "/x", "x\n", in: other) }

        let result = scan(sb)
        for wt in [nolock, sym, git, other] {
            guard let n = find(result, wt) else { expect(false, "missing \(wt)"); continue }
            expect(n.regenerable.isEmpty, "\((wt as NSString).lastPathComponent): nothing to empty, got \(n.regenerable)")
        }
        expect(text(sb.base + "/real-next/cache/x") == "x\n", "the symlink's target is untouched")
    }

    // D3. Emptying checks again right before acting: locked, in use (an open file), a marker gone or a folder
    // swapped for a symlink since the scan: nothing is deleted.
    static func cc5EmptyingChecksAgain() throws {
        let sb = try WTSandbox()
        try sb.write(".git/info/exclude", ".build/\n")
        try sb.write("Package.swift", "// swift")
        try sb.commit("node project")
        let locked = sb.base + "/locked", busy = sb.base + "/busy", gone = sb.base + "/gone", swap = sb.base + "/swap"
        for (p, b) in [(locked, "locked"), (busy, "busy"), (gone, "gone"), (swap, "swap")] {
            try sb.addWorktree(p, branch: b)
            try buildCache(sb, in: p)
        }
        try sb.write("elsewhere/keep.txt", "keep\n", in: sb.base)
        let result = scan(sb)
        guard let nl = find(result, locked), let nb = find(result, busy), let ng = find(result, gone), let ns = find(result, swap)
        else { expect(false, "missing"); return }
        for n in [nl, nb, ng, ns] { expect(regenerableKinds(n).isEmpty, "fixture: \(n.name) can be emptied") }

        try sb.git(["worktree", "lock", "--reason", "agent running", locked])
        let rl = WorktreeCleanupCore.emptyRegenerable(nl, repoRoot: sb.repo, busyDirs: [])
        expect(rl.emptied.isEmpty && !rl.problems.isEmpty && wtExists(locked + "/.build/debug/app.o"), "locked: untouched, got \(rl)")
        let lockedNode = find(scan(sb), locked)
        expect(lockedNode?.lockReason == "agent running", "the lock reason is read, got \(String(describing: lockedNode?.lockReason))")

        let rb = WorktreeCleanupCore.emptyRegenerable(nb, repoRoot: sb.repo, busyDirs: [busy + "/.build/debug/app.o"])
        expect(rb.emptied.isEmpty && wtExists(busy + "/.build/debug/app.o"), "a file open inside: untouched, got \(rb)")
        let rn = WorktreeCleanupCore.emptyRegenerable(nb, repoRoot: sb.repo, busyDirs: nil)
        expect(rn.emptied.isEmpty && wtExists(busy + "/.build"), "open files unknown: untouched, got \(rn)")

        try FileManager.default.removeItem(atPath: gone + "/.build/CACHEDIR.TAG")
        let rg = WorktreeCleanupCore.emptyRegenerable(ng, repoRoot: sb.repo, busyDirs: [])
        expect(rg.emptied.isEmpty && wtExists(gone + "/.build/debug/app.o"), "marker gone: untouched, got \(rg)")

        WorktreeCleanupCore.beforeEmptyHook = { path in
            guard path.hasPrefix(wtReal(swap)) else { return }
            try? FileManager.default.moveItem(atPath: path, toPath: sb.base + "/moved-nm")
            try? FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: sb.base + "/elsewhere")
        }
        defer { WorktreeCleanupCore.beforeEmptyHook = nil }
        let rs = WorktreeCleanupCore.emptyRegenerable(ns, repoRoot: sb.repo, busyDirs: [])
        expect(rs.emptied.isEmpty, "a symlink swapped in at the last moment is refused, got \(rs)")
        expect(text(sb.base + "/elsewhere/keep.txt") == "keep\n", "its target is untouched")
    }

    // An unregistered staging entry and a folder that cannot be staged both stay intact.
    static func cc6StagingLeftoversAndFallback() throws {
        let sb = try WTSandbox()
        try sb.write(".git/info/exclude", ".build/\n")
        try sb.write("Package.swift", "// swift")
        try sb.commit("node project")
        let wt = sb.base + "/w"
        try sb.addWorktree(wt, branch: "w")
        try buildCache(sb, in: wt)
        let staging = try adminDir(sb, wt) + "/" + WorktreeCleanupCore.stagingName
        try sb.write("left/.build/debug/app.o", "half deleted\n", in: staging)
        guard let node = find(scan(sb), wt) else { expect(false, "missing"); return }
        expect(wtExists(staging + "/left/.build/debug/app.o"), "the scan preserves unregistered contents")

        expect(node.regenerable.isEmpty, "the folder is view only")
        let path = wt + "/.build"
        let dir = WorktreeRegenerableDir(path: path, kind: "legacy", inventory: WorktreeCleanupCore.treeInventory(path), identity: WorktreeDirectoryID.read(path))
        expect(WorktreeCleanupCore.discard(dir, worktree: node.path, stagingRoot: nil) != nil, "refused without private staging")
        expect(wtExists(wt + "/.build"), "the unstaged folder stays")
        expect(text(wt + "/Package.swift") != nil, "the project stays")
    }

    // F1. Busy also means a file open inside (not only a working folder); activity is the newest of the last commit,
    // the index and the HEAD reflog.
    static func cc7OpenFilesAndActivity() throws {
        let sb = try WTSandbox()
        let wt = sb.base + "/w"
        try sb.addWorktree(wt, branch: "w")
        guard let busy = find(scan(sb, busy: [wt + "/Sources/App.swift"]), wt) else { expect(false, "missing"); return }
        expect(busy.verdict == .busy, "an open file inside makes it busy, \(describe(busy))")
        guard let other = find(scan(sb, busy: [wt + "-x/Sources/App.swift"]), wt) else { expect(false, "missing"); return }
        expect(other.verdict == .cleanMerged, "a file in a sibling folder does not, \(describe(other))")

        let admin = try adminDir(sb, wt)
        try setModified(admin + "/index", secondsAgo: 5 * 86400)
        try setModified(admin + "/logs/HEAD", secondsAgo: 5 * 86400)
        guard let n = find(scan(sb), wt), let activity = n.lastActivity, let commit = n.lastCommit else { expect(false, "no activity"); return }
        expect(activity == commit, "the commit is the newest here, got \(activity) vs \(commit)")
        expect(Date().timeIntervalSince(activity) < 600, "the base commit was just made, got \(activity)")
        try setModified(admin + "/index", secondsAgo: 0)
        guard let touched = find(scan(sb), wt)?.lastActivity else { expect(false, "no activity"); return }
        expect(touched >= activity, "a staged change (index) counts, got \(touched)")
    }
}

// MARK: - Second review: the Trash keeps git's state, hand edits by ctime, .turbo, both-phase emptying

extension WTCases {
    /// git's output, or "<git failed>" (for checks inside `expect`).
    static func gitOut(_ sb: WTSandbox, _ args: [String], in cwd: String? = nil) -> String {
        (try? sb.git(args, in: cwd)) ?? "<git failed>"
    }

    static func listEntry(_ sb: WTSandbox, _ path: String) -> String {
        let blocks = gitOut(sb, ["worktree", "list", "--porcelain"]).components(separatedBy: "\n\n")
        return blocks.first { $0.contains("worktree " + path) || $0.contains("worktree " + wtReal(path)) } ?? ""
    }

    // The snapshot keeps the working tree, index, and orphan commits after deletion and Git GC.
    static func cc8SnapshotKeepsGitState() throws {
        let sb = try WTSandbox()
        let wt = sb.base + "/keep"
        try sb.addWorktree(wt, detach: true)
        try sb.write("lost.txt", "only here\n", in: wt)
        try sb.commit("orphan work", in: wt)
        let head = try sb.head(in: wt)
        try sb.write("Sources/App.swift", "func a() -> Int { 2 } // staged\n", in: wt)
        try sb.git(["add", "Sources/App.swift"], in: wt)
        try sb.write("Sources/App.swift", "func a() -> Int { 3 } // working\n", in: wt)
        try sb.write("notes.txt", "untracked\n", in: wt)
        guard let node = find(scan(sb), wt) else { expect(false, "missing"); return }
        expect(node.verdict == .unique, describe(node))

        expect(WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true) == nil, "deleted")
        expect(!wtExists(wt), "checkout deleted")
        let refs = try sb.git(["for-each-ref", "--format=%(refname)", "refs/cala-backups"]).split(separator: "\n").map(String.init)
        expect(refs.contains("refs/cala-backups/orphan/keep-" + String(head.prefix(8))), "the orphan commit is kept, got \(refs)")
        guard let changes = refs.first(where: { $0.hasPrefix("refs/cala-backups/work/keep-") }) else {
            expect(false, "the changes are kept in a ref, got \(refs)"); return
        }
        expect(gitOut(sb, ["show", changes + "^2:Sources/App.swift"]) == "func a() -> Int { 2 } // staged", "the staged version is kept")
        expect(gitOut(sb, ["show", changes + ":Sources/App.swift"]) == "func a() -> Int { 3 } // working", "the working version is kept")

        try sb.git(["-c", "gc.worktreePruneExpire=now", "gc", "-q", "--prune=now"])
        expect(gitOut(sb, ["show", changes + ":notes.txt"]) == "untracked", "draft survives gc")
        expect(listEntry(sb, wt).isEmpty, "registration removed")
    }

    // H1b. Once the Trash is emptied the entry can be cleaned: Cala lifts only its own lock and removes git's note,
    // which frees the branch. A lock with another reason is never lifted.
    static func cc9CleanAfterTheTrashIsEmptied() throws {
        let sb = try WTSandbox()
        let wt = sb.base + "/gone", other = sb.base + "/mine"
        try sb.addWorktree(wt, branch: "gone-branch")
        try sb.addWorktree(other, branch: "mine-branch")
        try sb.write("Sources/New.swift", "let x = 1\n", in: wt)
        guard let node = find(scan(sb), wt) else { expect(false, "missing"); return }
        // Simulate an old Cala registration to exercise legacy recovery.
        _ = try WorktreeCleanupCore.snapshot(node)
        try sb.git(["worktree", "lock", "--reason", WorktreeCleanupCore.trashLockReason, wt])
        _ = try trasher(sb)(wt)
        guard let inTrash = trashed(sb, "gone") else { expect(false, "not in the Trash"); return }
        try FileManager.default.removeItem(atPath: inTrash)   // the user empties the Trash
        try sb.git(["worktree", "lock", "--reason", "my disk", other])
        try FileManager.default.removeItem(atPath: other)

        let result = scan(sb)
        guard let entry = result.prunable.first(where: { $0.path.hasSuffix("/gone") }) else { expect(false, "entry missing"); return }
        expect(entry.trashLocked, "the entry is Cala's")
        expect(!result.prunable.contains { $0.path.hasSuffix("/mine") }, "another lock is not offered for cleaning")
        expect(wtRun("/usr/bin/git", ["worktree", "add", "-q", sb.base + "/again", "gone-branch"], cwd: sb.repo).status != 0,
               "the branch is reserved while the entry exists")
        let pruned = WorktreeCleanupCore.prune([entry], repoRoot: sb.repo, processUsage: { WTSandbox.idleUsage })
        expect(pruned[entry.path] == .some(nil), "cleaned, got \(pruned)")
        expect(listEntry(sb, wt).isEmpty, "git forgot the entry")
        try sb.git(["worktree", "add", "-q", sb.base + "/again", "gone-branch"])
        var fake = WorktreePrunable(path: wtReal(sb.base) + "/mine", reason: "in the Trash", adminDir: "", onUnmountedVolume: false)
        fake.trashLocked = true
        let refused = WorktreeCleanupCore.prune([fake], repoRoot: sb.repo, processUsage: { WTSandbox.idleUsage })
        expect(refused[fake.path] != .some(nil), "a lock with another reason is never lifted, got \(refused)")
        expect(listEntry(sb, other).contains("locked my disk"), "that lock stays")
    }

    // M3. node_modules hand edits are seen by the status change time too (cp -p, touch -t), inside pnpm's .pnpm store
    // and in .pnpm_patches; a status change from a hard link another project made is not an edit.
    static func cc10NodeModulesCtimeAndPnpm() throws {
        let sb = try WTSandbox()
        try sb.write("package.json", "{}")
        try sb.write("pnpm-lock.yaml", "lockfileVersion: 9\n")
        try sb.commit("pnpm project")
        func pnpmInstall(_ wt: String) throws {
            try sb.write("node_modules/.pnpm/pkg@1.0.0/node_modules/pkg/index.js", "module.exports = 1\n", in: wt)
            try sb.write("node_modules/.pnpm/lock.yaml", "x\n", in: wt)
            try FileManager.default.createSymbolicLink(atPath: wt + "/node_modules/pkg", withDestinationPath: ".pnpm/pkg@1.0.0/node_modules/pkg")
            try sb.write("node_modules/.modules.yaml", "layoutVersion: 5\n", in: wt)
        }
        let names = ["clean", "backdated", "store", "patches", "linked"]
        for n in names { try sb.addWorktree(sb.base + "/" + n, branch: n); try pnpmInstall(sb.base + "/" + n) }
        // Copied back with its old date: only the status change time tells.
        try sb.write("node_modules/.pnpm/pkg@1.0.0/node_modules/pkg/index.js", "module.exports = 2\n", in: sb.base + "/backdated")
        try setModified(sb.base + "/backdated/node_modules/.pnpm/pkg@1.0.0/node_modules/pkg/index.js", secondsAgo: 30 * 86400)
        try sb.write("node_modules/pkg/index.js", "module.exports = 3 // through the symlink, into the store\n", in: sb.base + "/store")
        try sb.write("node_modules/.pnpm_patches/pkg@1.0.0.patch", "--- a\n+++ b\n", in: sb.base + "/patches")
        // Another project's install links the same file: its status changes, its content does not.
        try FileManager.default.linkItem(atPath: sb.base + "/linked/node_modules/.pnpm/pkg@1.0.0/node_modules/pkg/index.js",
                                         toPath: sb.base + "/other-project-index.js")
        let result = scan(sb)
        for n in names {
            guard let node = find(result, sb.base + "/" + n) else { expect(false, "missing \(n)"); continue }
            expect(change(node, "node_modules/")?.kind == .unique && node.regenerable.isEmpty, "unverified install: " + n)
        }
    }

    // M4. Turborepo: only `.turbo/cache` is emptied; `.turbo/config.json` (the remote cache link) is work and stays,
    // logs and run state regenerate.
    static func cc11TurboKeepsItsConfig() throws {
        let sb = try WTSandbox()
        try sb.write(".gitignore", ".turbo/\n")
        try sb.write("turbo.json", "{}\n")
        try sb.commit("turbo")
        let wt = sb.base + "/t"
        try sb.addWorktree(wt, branch: "t")
        try sb.write(".turbo/cache/abc.tar.zst", "cached\n", in: wt)
        try sb.write(".turbo/runs/run.json", "{}\n", in: wt)
        try sb.write(".turbo/turbo-build.log", "built\n", in: wt)
        try sb.write(".turbo/config.json", "{\"teamId\":\"team_x\"}\n", in: wt)
        guard let node = find(scan(sb), wt) else { expect(false, "missing"); return }
        expect(regenerableKinds(node).isEmpty, "no files may be emptied, got \(node.regenerable)")
        expect(change(node, ".turbo/config.json")?.kind == .unique, "the config is work, \(describe(node))")
        expect(change(node, ".turbo/turbo-build.log")?.kind == .unique, "unverified logs stay, \(describe(node))")
        expect(change(node, ".turbo/cache/")?.kind == .unique && change(node, ".turbo/runs/")?.kind == .unique, describe(node))
        let r = WorktreeCleanupCore.emptyRegenerable(node, repoRoot: sb.repo, busyDirs: [])
        expect(r.emptied.isEmpty && wtExists(wt + "/.turbo/cache"), "the cache stays, got \(r)")
        expect(text(wt + "/.turbo/config.json") == "{\"teamId\":\"team_x\"}\n", "the config stays")
    }

    // M5. Every folder emptying finds is also generated for the classification: both always agree.
    static func cc12EveryEmptiedKindIsGenerated() throws {
        let sb = try WTSandbox()
        try everyEcosystem(sb)
        let wt = sb.base + "/eco"
        try sb.addWorktree(wt, branch: "eco")
        try fillEveryEcosystem(sb, in: wt)
        guard let node = find(scan(sb), wt) else { expect(false, "missing"); return }
        expect(regenerableKinds(node).isEmpty, "no verified kinds expected, got \(regenerableKinds(node))")
        expect(node.changes.filter { $0.status == "!!" }.allSatisfy { $0.kind == .unique },
               "unverified ignored files are classified as work")
    }

    // M7. Every folder of the copy leaves it before any is deleted.
    static func cc13AllFoldersLeaveBeforeDeleting() throws {
        let sb = try WTSandbox()
        try everyEcosystem(sb)
        let wt = sb.base + "/two"
        try sb.addWorktree(wt, branch: "two")
        try fillEveryEcosystem(sb, in: wt)
        guard let node = find(scan(sb), wt), let staging = WorktreeCleanupCore.stagingRoot(worktree: wtReal(wt)) else {
            expect(false, "missing"); return
        }
        var seen: [Int] = []
        WorktreeCleanupCore.beforeEmptyHook = { _ in
            seen.append(((try? FileManager.default.contentsOfDirectory(atPath: staging)) ?? []).count)
        }
        defer { WorktreeCleanupCore.beforeEmptyHook = nil }
        let r = WorktreeCleanupCore.emptyRegenerable(node, repoRoot: sb.repo, busyDirs: [])
        expect(r.emptied.isEmpty, "no folders should be emptied, got \(r)")
        expect(seen.isEmpty, "no folders should enter staging, got \(seen)")
    }

    // M8. Editing a file moves none of git's files: the newest changed file counts as activity.
    static func cc14EditedFileIsActivity() throws {
        let sb = try WTSandbox()
        let wt = sb.base + "/w"
        try sb.addWorktree(wt, branch: "w")
        try sb.write("Sources/Draft.swift", "let draft = 1\n", in: wt)
        let future = Date().addingTimeInterval(3600)
        try FileManager.default.setAttributes([.modificationDate: future], ofItemAtPath: wt + "/Sources/Draft.swift")
        guard let node = find(scan(sb), wt), let activity = node.lastActivity else { expect(false, "no activity"); return }
        expect(activity.timeIntervalSince(future) > -1, "the edited file is the newest activity, got \(activity)")
    }

    // Low: what an emptying left and could not delete is reported, not dropped silently.
    static func cc15StagingLeftoversAreReported() throws {
        let sb = try WTSandbox()
        let wt = sb.base + "/w"
        try sb.addWorktree(wt, branch: "w")
        let staging = try adminDir(sb, wt) + "/" + WorktreeCleanupCore.stagingName
        try sb.write("output/locked.bin", "cannot go\n", in: wt)
        let path = wt + "/output"
        let item = WorktreeRegenerableDir(path: path, kind: "test", inventory: WorktreeCleanupCore.treeInventory(path), identity: WorktreeDirectoryID.read(path))
        let staged = try WorktreeCleanupCore.stage(item, worktree: wt, stagingRoot: staging).get()
        guard case .moved(_, let name, _) = staged else { expect(false, "expected a registered move"); return }
        let locked = staging + "/" + name + "/locked.bin"
        expect(chflags(locked, UInt32(UF_IMMUTABLE)) == 0, "fixture: immutable file")
        defer { _ = chflags(locked, 0); _ = chflags(path + "/locked.bin", 0) }
        let result = scan(sb, busy: [])
        expect(result.stagingLeft.count == 1, "reported, got \(result.stagingLeft)")
        _ = chflags(locked, 0)
        expect(scan(sb, busy: []).stagingLeft == [staging + "/" + name] && wtExists(locked), "pending staged directory stays intact")
    }
}

// MARK: - Third review

extension WTCases {
    // A folder or a symlink at the path of a copy in the Trash is not the copy: Cala's lock stays. The copy itself,
    // put back, is recognised by its .git file pointing at this entry's admin folder.
    static func cc16OnlyTheCopyItselfLiftsTheLock() throws {
        let sb = try WTSandbox()
        let wt = sb.base + "/back"
        try sb.addWorktree(wt, branch: "back")
        try sb.write("Sources/New.swift", "let x = 1\n", in: wt)
        guard let node = find(scan(sb), wt) else { expect(false, "missing"); return }
        // Simulate an old Cala registration to exercise legacy recovery.
        _ = try WorktreeCleanupCore.snapshot(node)
        try sb.git(["worktree", "lock", "--reason", WorktreeCleanupCore.trashLockReason, wt])
        _ = try trasher(sb)(wt)
        guard let inTrash = trashed(sb, "back") else { expect(false, "not in the Trash"); return }

        try FileManager.default.createDirectory(atPath: wt, withIntermediateDirectories: false)
        var result = scan(sb)
        expect(listEntry(sb, wt).contains("locked"), "a plain folder at the path keeps the lock")
        expect(result.prunable.contains { $0.path.hasSuffix("/back") && $0.trashLocked }, "still listed as in the Trash")
        expect(!result.roots.contains { $0.path.hasSuffix("/back") }, "and not as a copy")
        let refused = WorktreeCleanupCore.prune(result.prunable.filter { $0.path.hasSuffix("/back") }, repoRoot: sb.repo, processUsage: { WTSandbox.idleUsage })
        expect(refused.values.allSatisfy { $0 != nil }, "nor cleaned while something is at its path, got \(refused)")

        try FileManager.default.removeItem(atPath: wt)
        try FileManager.default.createSymbolicLink(atPath: wt, withDestinationPath: inTrash)
        result = scan(sb)
        expect(listEntry(sb, wt).contains("locked"), "a symlink to the copy in the Trash keeps the lock")
        expect(!result.roots.contains { $0.path.hasSuffix("/back") || $0.path == wtReal(inTrash) }, "and is not a copy either")

        try FileManager.default.removeItem(atPath: wt)
        try FileManager.default.moveItem(atPath: inTrash, toPath: wt)
        result = scan(sb)
        expect(!listEntry(sb, wt).contains("locked"), "the copy itself, put back, lifts the lock")
        expect(find(result, wt)?.verdict == .unique, "and is a copy again")
    }

    static func npmProject(_ sb: WTSandbox, _ name: String) throws -> String {
        try sb.write("package.json", "{}")
        try sb.write("package-lock.json", "{}")
        try sb.commit("node project")
        let wt = sb.base + "/" + name
        try sb.addWorktree(wt, branch: name)
        try npmInstall(sb, in: wt)
        try sb.write("Sources/Work.swift", "let unsaved = 1\n", in: wt)
        return wt
    }

    // An immutable file prevents a successful deletion.
    static func cc17ImmutableFileBlocksDeletion() throws {
        let sb = try WTSandbox()
        let wt = try npmProject(sb, "half")
        let stuck = wt + "/node_modules/pkg/index.js"
        try sb.write(WorktreeCleanupCore.stagingName, "not a folder\n", in: try adminDir(sb, wt))   // no staging: in place
        expect(chflags(stuck, UInt32(UF_IMMUTABLE)) == 0, "fixture: immutable file")
        defer { _ = chflags(stuck, 0) }
        guard let node = find(scan(sb), wt) else { expect(false, "missing"); return }
        expect(node.regenerable.isEmpty, "packages have no content proof")
        expect(WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true) != nil, "immutable file blocks removal")
        expect(text(stuck) != nil, "immutable package preserved")
    }

    // If an immutable dependency blocks removal, leave the Git marker in place.
    static func cc18PartialDeletionIsReported() throws {
        let sb = try WTSandbox()
        let wt = try npmProject(sb, "left")
        let staging = try adminDir(sb, wt) + "/" + WorktreeCleanupCore.stagingName
        expect(chflags(wt + "/node_modules/pkg/index.js", UInt32(UF_IMMUTABLE)) == 0, "fixture: immutable file")
        defer { wtRun("/usr/bin/chflags", ["-R", "nouchg", staging]) }
        guard let node = find(scan(sb), wt) else { expect(false, "missing"); return }
        var warnings: [String] = []
        let message = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true, warnings: { warnings.append($0) })
        expect(message != nil, "partial deletion is reported")
        expect(wtExists(wt + "/.git"), "registration is left intact")
        _ = chflags(wt + "/node_modules/pkg/index.js", 0)
    }
}

// MARK: - XCTest

final class WorktreeCleanupCoreTests: XCTestCase {
    override func tearDown() {
        WorktreeCleanupCore.beforeEmptyHook = nil
        WorktreeCleanupCore.beforeRemoveHook = nil
        WorktreeCleanupCore.beforeSnapshotVerification = nil
        WTSandbox.cleanupAll()
        super.tearDown()
    }

    func testFixtureIgnoresAmbientGitRepository() throws {
        let caller = try WTSandbox()
        try caller.write("staged.txt", "caller's work")
        try caller.git(["add", "staged.txt"])
        let gitDir = caller.repo + "/.git"
        let metadata = ["config", "index"].map { URL(fileURLWithPath: gitDir + "/" + $0) }
        let expected = try metadata.map { try Data(contentsOf: $0) }
        let head = try caller.head(in: caller.repo)
        let overrides = ["GIT_DIR": gitDir, "GIT_WORK_TREE": caller.repo, "GIT_INDEX_FILE": gitDir + "/index"]
        let saved = overrides.keys.map { ($0, getenv($0).map { String(cString: $0) }) }
        defer {
            for (key, value) in saved {
                if let value { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }
        for (key, value) in overrides { setenv(key, value, 1) }

        let fixture = try WTSandbox()
        XCTAssertTrue(wtExists(fixture.repo + "/.git"))
        XCTAssertEqual(try fixture.git(["log", "-1", "--format=%s"]), "base")
        XCTAssertEqual(try caller.head(in: caller.repo), head)
        XCTAssertEqual(try metadata.map { try Data(contentsOf: $0) }, expected)
    }

    func testVerdictProperties() { WTCases.case0VerdictProperties() }
    func testCase1CleanAndMergedIsRemovable() throws { try WTCases.case1CleanMerged() }
    func testCase2DetachedOnAncestorOfMainIsCleanMerged() throws { try WTCases.case2DetachedOnAncestor() }
    func testCase3NestedWorktreesGroupVerdictOrderAndRemoval() throws { try WTCases.case3Nested() }
    func testModifiedConfigAndUnverifiedFilesRequireReview() throws { try WTCases.case4ConfigRequiresReview() }
    func testCase5UniqueWorkSurvivesInSnapshot() throws { try WTCases.case5UniqueAndSnapshot() }
    func testCase6LockedWorktreeIsNeverRemoved() throws { try WTCases.case6Locked() }
    func testCase7PruneOnlyGivenSafeEntriesAndSkipsUnmountedVolumes() throws { try WTCases.case7Prunable() }
    func testCase8IgnoredOutsideGeneratedListAndUntrackedDistAreUnique() throws { try WTCases.case8UniqueIgnoredAndUntracked() }
    func testCase8OrphanCommitSurvivesDeletionAndPruning() throws { try WTCases.case8OrphanCommit() }
    func testCase8ForeignNestedRepoBlocks() throws { try WTCases.case8ForeignNested() }
    func testBusyDirectoriesBlockTheGroup() throws { try WTCases.caseBusy() }

    // Review regressions.
    func testFix1ForeignRepoInsideGeneratedFolderBlocks() throws { try WTCases.r1ForeignInsideGenerated() }
    func testFix2CleanWorktreeIsRemovedWithoutForce() throws { try WTCases.r2CleanRemovedWithoutForce() }
    func testFix2ContentChangedSinceScanIsSaved() throws { try WTCases.r2ChangedContentSinceScanSaved() }
    func testFix3SkipWorktreeAndAssumeUnchangedEditsAreUnique() throws { try WTCases.r3HiddenTrackedEditsAreUnique() }
    func testFix4GeneratedOnlyByUnambiguousNameOrIgnoredEntryItself() throws { try WTCases.r4GeneratedByName() }
    func testFix5UnknownBusyDirectoriesRemoveNothing() throws { try WTCases.r5UnknownBusyRemovesNothing() }
    func testFix6PruneKeepsOrphanCommitsInBackupRef() throws { try WTCases.r6PruneKeepsOrphanCommits() }
    func testFix7LineCountsDoNotFollowSymlinksOrReadLargeFiles() throws { try WTCases.r7LineCountsSafe() }
    func testFix9StatusReadWarningIsAnError() throws { try WTCases.r9UnreadableFolderIsError() }
    func testFix10ReflogOnlyCommitsAreOrphansAndPruneKeepsThem() throws { try WTCases.r10ReflogOrphans() }
    func testFix11PrunableWithMissingParentIsNotTouched() throws { try WTCases.r11MissingParentIsUnmounted() }
    func testFix13NoMainBranchMeansNothingIsMerged() throws { try WTCases.r13NoMainBranchMeansNotMerged() }

    // Second review round.
    func testRound2Fix1IgnoredFileNamedLikeBuildFolderIsUnique() throws { try WTCases.r2_1IgnoredFileNamedLikeBuildFolderIsUnique() }
    func testRound2Fix2EachPathIsCheckedRightBeforeRemoval() throws { try WTCases.r2_2EachPathIsCheckedRightBeforeRemoval() }
    func testRound2Fix3XcodePackageCheckoutsAreNotForeign() throws { try WTCases.r2_3XcodePackageCheckoutsAreNotForeign() }
    func testRound2Fix5RebaseIntermediatesAreNotOrphans() throws { try WTCases.r2_5RebaseIntermediatesAreNotOrphans() }
    func testRound2Fix7SubtreeRescanCatchesLateChanges() throws { try WTCases.r2_7SubtreeRescanCatchesLateChanges() }

    // Third review round.
    func testRound3Fix1DependencyCheckoutsWithLocalWorkBlock() throws { try WTCases.r3_1DependencyCheckoutsAreInspected() }
    func testRound3Fix2DetachedRebaseCommitsAreOrphans() throws { try WTCases.r3_2DetachedRebaseCommitsAreOrphans() }

    // Fourth review round.
    func testRound4Fix1IgnoredHandMadeFileInDependencyCheckoutBlocks() throws { try WTCases.r4_1IgnoredHandMadeFileInDependencyCheckoutBlocks() }
    func testRound4Fix2TagOnlyCommitInDependencyCheckoutBlocks() throws { try WTCases.r4_2TagOnlyCommitInDependencyCheckoutBlocks() }
    func testRound4Fix3NestedDependencyCheckoutsAreInspected() throws { try WTCases.r4_3NestedDependencyCheckoutsAreInspected() }

    // Fifth review round.
    func testRound5Fix3DependencyMetadataDoesNotBlock() throws { try WTCases.r5_3DependencyMetadataDoesNotBlock() }
    func testRound5Fix5DependencyCheckoutLowFindings() throws { try WTCases.r5_5DependencyCheckoutLowFindings() }

    // Dependencies, caches, the Trash and activity.
    func testBuildCacheAndWranglerAreWork() throws { try WTCases.cc1BuildCacheWranglerAreWork() }
    func testNodeModulesHandEditIsWork() throws { try WTCases.cc2NodeModulesHandEditIsWork() }
    func testKnownEcosystemFoldersStayWithTheWork() throws { try WTCases.cc3EmptiesEveryEcosystem() }
    func testSkipsWhatIsNotSafeToEmpty() throws { try WTCases.cc4SkipsWhatIsNotSafe() }
    func testEmptyingChecksAgainRightBeforeActing() throws { try WTCases.cc5EmptyingChecksAgain() }
    func testUnregisteredStagingAndUnstagedFoldersAreKept() throws { try WTCases.cc6StagingLeftoversAndFallback() }
    func testOpenFilesMakeItBusyAndActivityIsRead() throws { try WTCases.cc7OpenFilesAndActivity() }

    // Second review.
    func testSnapshotKeepsGitStateAfterDeletionAndGC() throws { try WTCases.cc8SnapshotKeepsGitState() }
    func testCleanAfterTheTrashIsEmptiedLiftsOnlyCalasLock() throws { try WTCases.cc9CleanAfterTheTrashIsEmptied() }
    func testNodeModulesEditsByCtimeInPnpmStoreAndPatches() throws { try WTCases.cc10NodeModulesCtimeAndPnpm() }
    func testTurboCacheAndConfigStay() throws { try WTCases.cc11TurboKeepsItsConfig() }
    func testNoCurrentIgnoredKindProvesRegeneration() throws { try WTCases.cc12EveryEmptiedKindIsGenerated() }
    func testUnverifiedFoldersNeverReachStaging() throws { try WTCases.cc13AllFoldersLeaveBeforeDeleting() }
    func testEditedFileCountsAsActivity() throws { try WTCases.cc14EditedFileIsActivity() }
    func testStagingLeftoversAreReported() throws { try WTCases.cc15StagingLeftoversAreReported() }

    // Third review.
    func testOnlyTheCopyItselfLiftsCalasTrashLock() throws { try WTCases.cc16OnlyTheCopyItselfLiftsTheLock() }
    func testImmutableFilesBlockDeletionEvenWithUnavailableStaging() throws { try WTCases.cc17ImmutableFileBlocksDeletion() }
    func testFailedDeletionPreservesGitMarker() throws { try WTCases.cc18PartialDeletionIsReported() }
}

extension WorktreeCleanupCoreTests {
    func testSnapshotKeepsUntrackedFilesAfterDeletion() throws {
        let sb = try WTSandbox()
        let wt = sb.base + "/draft"
        try sb.addWorktree(wt, branch: "draft")
        try sb.write("nuevo", "sin confirmar", in: wt)
        try sb.write(".env.local", "private", in: wt)
        try sb.git(["update-index", "--assume-unchanged", "README.md"], in: wt)
        try sb.write("README.md", "hidden edit", in: wt)
        try sb.git(["update-index", "--skip-worktree", "config/ports.env"], in: wt)
        try sb.write("config/ports.env", "also hidden", in: wt)
        let index = URL(fileURLWithPath: try WTCases.adminDir(sb, wt) + "/index")
        let before = try Data(contentsOf: index)
        let node = try WTCases.node(sb, wt)
        XCTAssertNil(WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true))
        let ref = try XCTUnwrap(WTCases.calaRefs(sb).first)
        XCTAssertEqual(try sb.git(["show", ref + ":nuevo"]), "sin confirmar")
        XCTAssertEqual(try sb.git(["show", ref + ":README.md"]), "hidden edit")
        XCTAssertEqual(try sb.git(["show", ref + ":config/ports.env"]), "also hidden")
        XCTAssertNotEqual(wtRun("/usr/bin/git", ["cat-file", "-e", ref + ":.env.local"], cwd: sb.repo).status, 0)
        XCTAssertFalse(before.isEmpty)
        XCTAssertFalse(wtExists(index.path))
        XCTAssertEqual(try sb.git(["stash", "list"]), "")
    }

    func testSnapshotOmitsHugeUntrackedFileAndWarnsBeforeDeletion() throws {
        let sb = try WTSandbox()
        let wt = sb.base + "/large"
        try sb.addWorktree(wt, branch: "large")
        let huge = "new[1]*.data"
        try sb.write(huge, "", in: wt)
        XCTAssertEqual(truncate(wt + "/" + huge, CleanupLimits.snapshotMaxFile + 1), 0)
        try sb.write("new1-small.data", "keep", in: wt)
        let node = try WTCases.node(sb, wt)
        let row = WorktreeRow(repoRoot: sb.repo, mainBranch: "main", node: node, agentManaged: true, deleteBytes: 1024)
        XCTAssertTrue(row.canSelectForCleanup)
        XCTAssertFalse(row.preselectedForCleanup(now: .distantFuture))
        XCTAssertTrue(try XCTUnwrap(row.warning).contains("100 MB"))
        let model = CleanupModel()
        model.worktrees = [row]
        model.filter = .all
        model.restoreChoices()
        XCTAssertTrue(model.actions.isEmpty)
        let leaf = try XCTUnwrap(model.visibleSections.first?.children.first)
        XCTAssertTrue(leaf.facts.contains { $0.kind == .loss && $0.detail?.contains(huge) == true })
        XCTAssertNil(leaf.inlineDetail)
        XCTAssertTrue(try XCTUnwrap(node.changes.first { $0.path == huge }).fingerprint.hasSuffix(":-"))
        XCTAssertEqual(try WorktreeCleanupCore.snapshot(node), [huge])
        let ref = try XCTUnwrap(WTCases.calaRefs(sb).first)
        XCTAssertEqual(try sb.git(["show", ref + ":new1-small.data"]), "keep")
        XCTAssertNotEqual(wtRun("/usr/bin/git", ["cat-file", "-e", ref + ":" + huge], cwd: sb.repo).status, 0)
        // remove creates another snapshot. Identical trees committed within a
        // single second get the same Git ID, and backup refs are create-only.
        try sb.write("new1-small.data", "second version", in: wt)
        let refreshed = try WTCases.node(sb, wt)
        var warnings: [String] = []
        XCTAssertNil(WorktreeCleanupCore.remove(refreshed, repoRoot: sb.repo, confirmed: true,
                                                busyDirs: [], approvedLoss: true, warnings: { warnings.append($0) }))
        XCTAssertFalse(wtExists(wt))
        XCTAssertTrue(warnings.contains { $0.contains(huge) })
        XCTAssertFalse(try sb.worktreePaths().contains(wt))
        let second = try XCTUnwrap(WTCases.calaRefs(sb).first { $0 != ref && $0.hasPrefix("refs/cala-backups/work/") })
        XCTAssertEqual(try sb.git(["show", ref + ":new1-small.data"]), "keep")
        XCTAssertEqual(try sb.git(["show", second + ":new1-small.data"]), "second version")
        let sizes = try sb.git(["cat-file", "--batch-all-objects", "--batch-check=%(objectsize)"])
        XCTAssertFalse(sizes.split(separator: "\n").contains { Int64($0) == CleanupLimits.snapshotMaxFile + 1 })
    }

    func testUnapprovedLossKeepsWorktreeAndReportsWhy() throws {
        let sb = try WTSandbox(), wt = sb.base + "/unexpected"
        try sb.addWorktree(wt, branch: "unexpected")
        try sb.write("large", "", in: wt)
        XCTAssertEqual(truncate(wt + "/large", CleanupLimits.snapshotMaxFile + 1), 0)
        try sb.git(["config", "filter.lfs.process", "false"])
        let node = try WTCases.node(sb, wt)
        XCTAssertTrue(node.changes.isEmpty)
        let objects = try sb.git(["cat-file", "--batch-all-objects", "--batch-check=%(objectname)"])
        let problem = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedUnverified: true, beforeDelete: { XCTFail("No deletion") })
        XCTAssertTrue(try XCTUnwrap(problem).contains("large"))
        XCTAssertTrue(try XCTUnwrap(problem).contains(tx("lost", "perderían")))
        XCTAssertTrue(wtExists(wt + "/large"))
        XCTAssertTrue(WTCases.calaRefs(sb).isEmpty)
        XCTAssertEqual(try sb.git(["cat-file", "--batch-all-objects", "--batch-check=%(objectname)"]), objects)
        XCTAssertFalse(WTCases.listEntry(sb, wt).contains("locked"))
    }

    func testSnapshotBudgetCombinesTrackedAndUntrackedChangesWithoutChargingUnchangedBlobs() throws {
        let sb = try WTSandbox(), wt = sb.base + "/budget"
        try sb.addWorktree(wt, branch: "budget")
        for (path, size) in [("README.md", 100_000_000), ("a-new", 100_000_000), ("b-extra", 8192)] {
            try sb.write(path, path, in: wt)
            XCTAssertEqual(truncate(wt + "/" + path, off_t(size)), 0)
        }
        let node = try WTCases.node(sb, wt)
        let row = WorktreeRow(repoRoot: sb.repo, mainBranch: "main", node: node)
        XCTAssertTrue(try XCTUnwrap(row.snapshotWarning).contains("200 MB"))
        XCTAssertEqual(try WorktreeCleanupCore.snapshot(node), ["b-extra"])
        let ref = try XCTUnwrap(WTCases.calaRefs(sb).first)
        for name in ["README.md", "a-new"] {
            XCTAssertEqual(try sb.git(["cat-file", "-s", ref + ":" + name]), "100000000")
        }
        XCTAssertEqual(try sb.git(["show", ref + ":Sources/App.swift"]), "func a() -> Int { 1 }")
        let sizes = try sb.git(["cat-file", "--batch-all-objects", "--batch-check=%(objectsize)"])
        XCTAssertFalse(sizes.split(separator: "\n").contains("8192"))
        XCTAssertTrue(wtExists(wt + "/b-extra"))
    }

    func testExistingBackupRefIsNeverOverwritten() throws {
        let sb = try WTSandbox()
        let first = try sb.head(in: sb.repo)
        try sb.write("new", "another commit")
        try sb.commit("new")
        let second = try sb.head(in: sb.repo)
        let ref = "refs/cala-backups/orphan/copy-" + first.prefix(8)
        try sb.git(["update-ref", ref, second])
        XCTAssertThrowsError(try WorktreeCleanupCore.keepOrphans(name: "copy", head: first, tips: [first], repo: sb.repo).get())
        XCTAssertEqual(try sb.git(["rev-parse", ref]), second)
    }

    func testSnapshotUnbornHead() throws {
        let sb = try WTSandbox()
        let wt = sb.base + "/first"
        try sb.addWorktree(wt, branch: "other")
        try sb.git(["switch", "--orphan", "unborn"], in: wt)
        try sb.write("first.txt", "first", in: wt)
        let node = try WTCases.node(sb, wt)
        XCTAssertEqual(node.verdict, .unique)
        XCTAssertNil(WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true))
        let ref = try XCTUnwrap(WTCases.calaRefs(sb).first)
        XCTAssertEqual(try sb.git(["show", ref + ":first.txt"]), "first")
        XCTAssertEqual(try sb.git(["rev-list", "--count", ref]), "1")
    }

    func testSnapshotNamesWithSpacesNFDNFCWithoutGitIdentity() throws {
        let sb = try WTSandbox()
        let wt = sb.base + "/una señal"
        try sb.addWorktree(wt, branch: "accents")
        try sb.git(["config", "--unset", "user.name"])
        try sb.git(["config", "--unset", "user.email"])
        try sb.git(["config", "user.useConfigOnly", "true"])
        let paths = ["draft café.txt", "otra sen\u{0303}al\n[1]"]
        for path in paths { try sb.write(path, "work", in: wt) }
        let node = try WTCases.node(sb, wt)
        _ = try WorktreeCleanupCore.snapshot(node)
        let ref = try XCTUnwrap(WTCases.calaRefs(sb).first)
        let names = try sb.git(["ls-tree", "-r", "-z", "--name-only", ref]).split(separator: "\0").map(String.init)
        XCTAssertTrue(paths.allSatisfy(names.contains))
        XCTAssertEqual(try sb.git(["log", "-1", "--format=%an <%ae>", ref]), "Cala <cala@localhost>")
    }

    func testSnapshotFailureKeepsCopyUnlockedAndRemovesTempIndex() throws {
        let sb = try WTSandbox()
        let wt = sb.base + "/fail"
        try sb.addWorktree(wt, branch: "fail")
        try sb.write("only.txt", "must survive", in: wt)
        try sb.git(["update-ref", "refs/cala-backups", "HEAD"]) // refuses every nested backup ref
        let node = try WTCases.node(sb, wt)
        let temp = URL(fileURLWithPath: sb.base + "/tmp")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
        XCTAssertThrowsError(try WorktreeCleanupCore.snapshot(node, temporaryDirectory: temp))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: temp.path), [])
        let problem = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [])
        XCTAssertNotNil(problem)
        XCTAssertFalse(WTCases.listEntry(sb, wt).contains("locked"))
        XCTAssertEqual(try String(contentsOfFile: wt + "/only.txt"), "must survive")
        try sb.git(["update-ref", "-d", "refs/cala-backups"])
        _ = try WorktreeCleanupCore.snapshot(node, temporaryDirectory: temp)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: temp.path), [])
    }

    func testMainProjectFindsRegenerableNotWorktreeHolders() throws {
        let sb = try WTSandbox()
        try sb.write(".gitignore", ".build/\n.work-copies/\nignored/\n")
        try sb.write(".git/info/exclude", ".build/\n")
        try sb.write("Package.swift", "// swift")
        try sb.commit("install")
        try sb.addWorktree(sb.repo + "/.work-copies/child", branch: "child")
        try WTCases.buildCache(sb, in: sb.repo)
        try sb.write("ignored/notes", "keep")
        try sb.write("draft/notes", "keep")
        let scan = WorktreeCleanupCore.scanMainProject(repoRoot: sb.repo)
        XCTAssertNil(scan.error)
        XCTAssertTrue(scan.regenerable.isEmpty)
        XCTAssertEqual(scan.otherIgnoredDirs, [sb.repo + "/.build", sb.repo + "/ignored"])
        XCTAssertEqual(scan.untrackedDirs, [sb.repo + "/draft"])
        XCTAssertNotNil(scan.lastActivity)
        XCTAssertNotNil(WorktreeCleanupCore.scanMainProject(repoRoot: sb.repo + "/.work-copies/child").error)
    }

    func testDependencyClassifierChecksCleanMarkersAndRejectsNestedGit() throws {
        let sb = try WTSandbox()
        try sb.write(".gitignore", "node_modules/\napps/*/.next/\n/target/\n/.venv/\n/build/\n/vendor/bundle/\n")
        try sb.write("package.json", "{}\n")
        try sb.write("package-lock.json", "{}\n")
        try sb.write("apps/client/package.json", "{}\n")
        try sb.write("apps/client/package-lock.json", "{}\n")
        try sb.write("Cargo.toml", "[package]\n")
        try sb.write("Cargo.lock", "# lock\n")
        try sb.write("pyproject.toml", "[project]\n")
        try sb.write("uv.lock", "# lock\n")
        try sb.write("Gemfile", "source 'https://example.invalid'\n")
        try sb.write("Gemfile.lock", "# lock\n")
        try sb.commit("manifests")
        for directory in ["node_modules", "apps/client/.next", "target", ".venv", "build", "vendor/bundle"] {
            try sb.write(directory + "/data", "download\n")
        }
        try sb.write("node_modules/package/.git", "gitdir: somewhere\n")
        func folders() -> [String] {
            WorktreeCleanupCore.regenerableDirs(wt: sb.repo, isCancelled: { false })
                .compactMap { WorktreeCleanupCore.relative($0.path, to: sb.repo) }
        }
        XCTAssertEqual(folders(), ["apps/client/.next", "target", "vendor/bundle"])
        try FileManager.default.removeItem(atPath: sb.repo + "/node_modules/package/.git")
        try sb.write("node_modules/package/.git/HEAD", "ref: refs/heads/main\n")
        XCTAssertEqual(folders(), ["apps/client/.next", "target", "vendor/bundle"])
        try FileManager.default.removeItem(atPath: sb.repo + "/node_modules/package/.git")
        try sb.write(".venv/pyvenv.cfg", "home = /example\n")
        XCTAssertEqual(folders(), [".venv", "apps/client/.next", "node_modules", "target", "vendor/bundle"])
        try sb.git(["update-index", "--assume-unchanged", "package-lock.json"])
        try sb.write("package-lock.json", "{\"local\":true}\n")
        XCTAssertEqual(folders(), [".venv", "apps/client/.next", "node_modules", "target", "vendor/bundle"])
        XCTAssertFalse(try XCTUnwrap(WorktreeCleanupCore.regenerableDirs(wt: sb.repo, isCancelled: { false })
            .first { $0.kind == "node_modules" }).verifiedLock)
        XCTAssertTrue(WorktreeCleanupCore.scanMainProject(repoRoot: sb.repo).regenerable.isEmpty)
    }

    func testDependencyClassifierPreservesForcedTrackedFilesUnderIgnoredFolder() throws {
        let sb = try WTSandbox()
        try sb.write("package.json", "{}\n")
        try sb.write("package-lock.json", "{}\n")
        try sb.write("node_modules/local", "tracked\n")
        try sb.git(["add", "-f", "node_modules/local"])
        try sb.commit("track a file under the ignore rule")
        XCTAssertTrue(WorktreeCleanupCore.regenerableDirs(wt: sb.repo, isCancelled: { false }).isEmpty)
    }

    func testSharedBuildFolderCannotBorrowAnotherLayoutsLock() throws {
        let sb = try WTSandbox()
        try sb.write(".gitignore", "build/\n.dart_tool/\n.gradle/\n")
        for file in ["pubspec.yaml", "pubspec.lock", "build.gradle"] { try sb.write(file, "tracked") }
        try sb.commit("Dart lock only")
        for dir in ["build", ".dart_tool", ".gradle"] { try sb.write(dir + "/file", "output") }
        func locked() -> Set<String> {
            Set(WorktreeCleanupCore.regenerableDirs(wt: sb.repo, isCancelled: { false }).filter(\.verifiedLock).map(\.kind))
        }
        XCTAssertEqual(locked(), [".dart_tool"])
        try sb.write("gradle.lockfile", "tracked")
        try sb.commit("both locks")
        XCTAssertEqual(locked(), [".dart_tool", ".gradle", "build"])
        try sb.write("pubspec.lock", "modified")
        XCTAssertEqual(locked(), [".gradle"])
    }

    func testRecommendationRequiresLockInHeadIndexAndDisk() throws {
        let sb = try WTSandbox()
        try sb.write("package.json", "{}\n")
        try sb.commit("unlocked manifest")
        try sb.write("node_modules/pkg/index.js", "package\n")
        func folders() -> [WorktreeRegenerableDir] {
            WorktreeCleanupCore.regenerableDirs(wt: sb.repo, isCancelled: { false })
        }
        XCTAssertFalse(try XCTUnwrap(folders().first).verifiedLock)
        try sb.write("package-lock.json", "{}\n")
        try sb.git(["add", "package-lock.json"])
        XCTAssertFalse(try XCTUnwrap(folders().first).verifiedLock)
        try sb.commit("save lock")
        XCTAssertTrue(try XCTUnwrap(folders().first).verifiedLock)
        try sb.git(["rm", "package-lock.json"])
        XCTAssertFalse(try XCTUnwrap(folders().first).verifiedLock)
        try sb.git(["restore", "--source=HEAD", "--staged", "--worktree", "package-lock.json"])
        XCTAssertTrue(try XCTUnwrap(folders().first).verifiedLock)
    }

    func testMainEmptyRefusesChangedAndBusyAndPreservesCode() throws {
        let sb = try WTSandbox()
        try sb.write(".git/info/exclude", ".build/\n")
        try sb.write("Package.swift", "// swift")
        try sb.commit("install")
        try WTCases.buildCache(sb, in: sb.repo)
        let path = sb.repo + "/.build"
        let dir = WorktreeRegenerableDir(path: path, kind: "legacy", inventory: WorktreeCleanupCore.treeInventory(path), identity: WorktreeDirectoryID.read(path))
        let planned = [dir]
        for paths: [String]? in [nil, [dir.path + "/debug/app.o"]] {
            let result = WorktreeCleanupCore.emptyMainProject(repoRoot: sb.repo, planned: planned, busyDirs: paths)
            XCTAssertEqual(result.emptied, [])
            XCTAssertFalse(result.problems.isEmpty)
        }
        try sb.write("Sources/App.swift", "unsaved edit")
        try sb.write("draft", "untracked")
        try sb.write(".env.local", "ignored secret")
        try FileManager.default.removeItem(atPath: dir.path + "/CACHEDIR.TAG")
        XCTAssertEqual(WorktreeCleanupCore.emptyMainProject(repoRoot: sb.repo, planned: planned, busyDirs: []).emptied, [])
        XCTAssertTrue(wtExists(dir.path + "/debug/app.o"))
        try WTCases.buildCache(sb, in: sb.repo)
        let renewed = WorktreeCleanupCore.scanMainProject(repoRoot: sb.repo).regenerable
        let result = WorktreeCleanupCore.emptyMainProject(repoRoot: sb.repo, planned: renewed, busyDirs: [sb.repo + "/Sources/App.swift"])
        XCTAssertTrue(result.emptied.isEmpty)
        XCTAssertTrue(wtExists(dir.path))
        for (path, value) in [("Sources/App.swift", "unsaved edit"), ("draft", "untracked"), (".env.local", "ignored secret")] {
            XCTAssertEqual(try String(contentsOfFile: sb.repo + "/" + path), value)
        }
    }

    func testMainScanPreservesUnregisteredStaging() throws {
        let sb = try WTSandbox()
        let staging = try XCTUnwrap(WorktreeCleanupCore.stagingRoot(worktree: sb.repo))
        XCTAssertEqual(staging, sb.repo + "/.git/cala-emptying")
        try sb.write("interrupted/file", "cache", in: staging)
        XCTAssertEqual(WorktreeCleanupCore.scan(repoRoot: sb.repo, busyDirs: []).stagingLeft, [])
        XCTAssertEqual(try String(contentsOfFile: staging + "/interrupted/file"), "cache")
    }
}

extension WorktreeCleanupCoreTests {
    func testSubstantiveLaneConfigurationsAreWork() throws {
        let sb = try WTSandbox()
        for (i, file) in ["config/service.json", "tests/settings.json"].enumerated() {
            let wt = sb.base + "/config-\(i)"
            try sb.addWorktree(wt, branch: "config-\(i)")
            try sb.write(file, #"{"command":"run my new server"}"#, in: wt)
            let node = try WTCases.node(sb, wt)
            XCTAssertEqual(node.verdict, .unique, file)
            XCTAssertNotNil(WorktreeCleanupCore.remove(node, repoRoot: sb.repo, busyDirs: []))
            XCTAssertTrue(wtExists(wt + "/" + file))
        }
    }

    func testForcedRemovalWithUnavailableBackupKeepsCopy() throws {
        let sb = try WTSandbox()
        let wt = sb.base + "/ports"
        try sb.addWorktree(wt, branch: "ports")
        try sb.write("config/ports.env", "PORT=3101\nDEBUG_PORT=9330\n", in: wt)
        let node = try WTCases.node(sb, wt)
        XCTAssertEqual(node.verdict, .unique)
        try sb.git(["update-ref", "refs/cala-backups", "HEAD"])
        XCTAssertNotNil(WorktreeCleanupCore.remove(node, repoRoot: sb.repo, busyDirs: []))
        XCTAssertTrue(wtExists(wt + "/config/ports.env"))
    }

    func testRegisteredStagingRequiresKnownUsageAndOriginalInode() throws {
        let sb = try WTSandbox()
        let root = try XCTUnwrap(WorktreeCleanupCore.stagingRoot(worktree: sb.repo))
        let cache = sb.repo + "/output"
        try sb.write("output/file", "cache")
        let item = WorktreeRegenerableDir(path: cache, kind: "test", inventory: WorktreeCleanupCore.treeInventory(cache), identity: WorktreeDirectoryID.read(cache))
        let staged = try WorktreeCleanupCore.stage(item, worktree: sb.repo, stagingRoot: root).get()
        guard case .moved(_, let name, _) = staged else { return XCTFail("expected staged folder") }
        let moved = root + "/" + name
        for busy: [String]? in [nil, [moved + "/file"], [cache + "/file"]] {
            _ = WorktreeCleanupCore.scan(repoRoot: sb.repo, busyDirs: busy)
            XCTAssertTrue(wtExists(moved + "/file"))
        }
        try FileManager.default.moveItem(atPath: moved, toPath: cache)
        try sb.write(name + "/file", "different inode", in: root)
        _ = WorktreeCleanupCore.scan(repoRoot: sb.repo, busyDirs: [])
        XCTAssertEqual(try String(contentsOfFile: moved + "/file"), "different inode")
        XCTAssertNotNil(WorktreeCleanupCore.finish(staged))
    }

    func testNextDraftPreservedInMainAndLinkedCheckout() throws {
        let sb = try WTSandbox()
        try sb.write(".gitignore", ".next/\n")
        try sb.write("next.config.js", "module.exports = {}")
        try sb.commit("next project")
        let wt = sb.base + "/linked"
        try sb.addWorktree(wt, branch: "linked")
        for checkout in [sb.repo, wt] {
            try sb.write(".next/output", "generated", in: checkout)
            try sb.write(".next/borrador.tsx", "only copy", in: checkout)
            let result: (emptied: [String], problems: [String])
            if checkout == sb.repo {
                let planned = WorktreeCleanupCore.scanMainProject(repoRoot: checkout).regenerable
                result = WorktreeCleanupCore.emptyMainProject(repoRoot: checkout, planned: planned, busyDirs: [])
            } else {
                result = WorktreeCleanupCore.emptyRegenerable(try WTCases.node(sb, wt), repoRoot: sb.repo, busyDirs: [])
            }
            XCTAssertTrue(result.emptied.isEmpty)
            XCTAssertEqual(try String(contentsOfFile: checkout + "/.next/borrador.tsx"), "only copy")
        }
    }

    func testForeignNodeModulesEntriesBlockEmptyingRegardlessOfAge() throws {
        let sb = try WTSandbox()
        try sb.write("package.json", "{}")
        try sb.write("package-lock.json", "{}")
        try sb.commit("npm")
        try WTCases.npmInstall(sb, in: sb.repo)
        let planned = WorktreeCleanupCore.scanMainProject(repoRoot: sb.repo).regenerable
        XCTAssertTrue(planned.isEmpty)
        for name in ["hotfix.patch", ".my-patch", "unlisted/code", "@scope/unlisted/code"] {
            let path = "node_modules/" + name
            try sb.write(path, "only copy")
            try WTCases.setModified(sb.repo + "/" + path, secondsAgo: 7 * 86400)
            let result = WorktreeCleanupCore.emptyMainProject(repoRoot: sb.repo, planned: planned, busyDirs: [])
            XCTAssertTrue(result.emptied.isEmpty, name)
            XCTAssertEqual(try String(contentsOfFile: sb.repo + "/" + path), "only copy")
            try FileManager.default.removeItem(atPath: sb.repo + "/node_modules/" + String(name.split(separator: "/")[0]))
        }
    }

    func testExternalCleanOrProcessFilterBlocksStatusInBothCheckouts() throws {
        let sb = try WTSandbox()
        try sb.git(["config", "filter.results.clean", "sed '/^output:/d'"])
        try sb.write(".gitattributes", "*.book filter=results\n")
        try sb.write("analysis.book", "model\n")
        try sb.commit("notebook")
        let wt = sb.base + "/analysis"
        try sb.addWorktree(wt, branch: "analysis")
        let notebook = "model\noutput: local result"
        try sb.write("analysis.book", notebook + "\n", in: wt)
        try sb.git(["add", "--", "analysis.book"], in: wt)
        XCTAssertEqual(try sb.git(["status", "--porcelain"], in: wt), "")
        for filter in ["clean", "process"] {
            try sb.git(["config", "--unset-all", "filter.results.clean"])
            try sb.git(["config", "filter.results." + filter, "touch filter-ran"])
            try sb.write("analysis.book", "changed again", in: wt)
            try sb.write("analysis.book", "changed again")
            let node = try WTCases.node(sb, wt)
            guard case .error = node.verdict else { return XCTFail("external filter must block scanning") }
            XCTAssertNotNil(WorktreeCleanupCore.scanMainProject(repoRoot: sb.repo).error)
            XCTAssertFalse(wtExists(wt + "/filter-ran"))
            XCTAssertFalse(wtExists(sb.repo + "/filter-ran"))
        }
    }

    func testEditDuringSnapshotVerificationKeepsWorktreeAndOriginalBackup() throws {
        let sb = try WTSandbox()
        let wt = sb.base + "/working"
        try sb.addWorktree(wt, branch: "working")
        try sb.write("draft", "first", in: wt)
        let node = try WTCases.node(sb, wt)
        WorktreeCleanupCore.beforeSnapshotVerification = { _ in
            do { try sb.write("draft", "later", in: wt) } catch { XCTFail(error.localizedDescription) }
        }
        let problem = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [])
        XCTAssertTrue(try XCTUnwrap(problem).contains(tx("changed during backup", "cambió durante el respaldo")))
        XCTAssertEqual(WTCases.text(wt + "/draft"), "later")
        XCTAssertTrue(wtExists(wt + "/.git"))
        let ref = try XCTUnwrap(WTCases.calaRefs(sb).first)
        XCTAssertEqual(try sb.git(["show", ref + ":draft"]), "first")
    }

    func testGitDeadlineKillsDescendantHoldingStderrAfterParentExit() throws {
        let sb = try WTSandbox(withRepo: false)
        let pidfile = sb.base + "/pid"
        let start = ProcessInfo.processInfo.systemUptime
        let r = WorktreeGit.runProcess("/bin/sh", ["-c", "(trap '' TERM; exec /bin/sleep 12) >&2 & echo $! > \"$1\"", "test", pidfile],
                                       cwd: sb.base, env: nil, timeout: 0.25)
        XCTAssertNotEqual(r.status, 0)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 3)
        let pid = try XCTUnwrap(Int32(String(contentsOfFile: pidfile).trimmingCharacters(in: .newlines)))
        for _ in 0..<100 where kill(pid, 0) == 0 { usleep(10_000) }
        XCTAssertEqual(kill(pid, 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }
}

extension WorktreeCleanupCoreTests {
    func testIgnoredSwiftPMSchemeRequiresLossApproval() throws {
        let sb = try WTSandbox(), wt = sb.base + "/scheme"
        try sb.write(".git/info/exclude", ".swiftpm/\n")
        try sb.addWorktree(wt, branch: "scheme")
        let file = ".swiftpm/xcode/xcshareddata/xcschemes/Custom.xcscheme"
        try sb.write(file, "<Scheme/>", in: wt)
        let node = try WTCases.node(sb, wt)
        XCTAssertTrue(node.regenerable.isEmpty)
        XCTAssertEqual(node.verdict, .unique)
        XCTAssertNotNil(WorktreeCleanupCore.remove(node, repoRoot: sb.repo, busyDirs: []))
        XCTAssertNil(WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true))
        XCTAssertFalse(wtExists(wt))
        XCTAssertGreaterThan(node.ignoredFiles, 0)
        XCTAssertFalse(WTCases.calaRefs(sb).isEmpty)
    }

    func testEditBeforeSnapshotIsSaved() throws {
        let sb = try WTSandbox(), wt = sb.base + "/config"
        try sb.write(".git/info/exclude", ".build/\n")
        try sb.write("Package.swift", "// package")
        try sb.commit("package")
        try sb.addWorktree(wt, branch: "config")
        try WTCases.buildCache(sb, in: wt)
        try sb.write("config/ports.env", "PORT=3400\nDEBUG_PORT=9229\n", in: wt)
        let node = try WTCases.node(sb, wt)
        XCTAssertEqual(node.verdict, .unique)
        XCTAssertTrue(node.regenerable.isEmpty)
        XCTAssertNil(WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true, beforeDelete: {
            try sb.write("config/ports.env", "PORT=3500\n", in: wt)
        }))
        XCTAssertFalse(wtExists(wt))
        let ref = try XCTUnwrap(WTCases.calaRefs(sb).first)
        XCTAssertEqual(try sb.git(["show", ref + ":config/ports.env"]), "PORT=3500")
    }

    func testPackagePatchPredatingInstallMarkerCannotBeEmptied() throws {
        let sb = try WTSandbox()
        let wt = try WTCases.npmProject(sb, "patch")
        try sb.write("node_modules/pkg/index.js", "local patch", in: wt)
        try sb.write("node_modules/.package-lock.json", #"{"packages":{"node_modules/pkg":{}}}"#, in: wt)
        let node = try WTCases.node(sb, wt)
        XCTAssertTrue(node.regenerable.isEmpty)
        XCTAssertEqual(WTCases.change(node, "node_modules/")?.kind, .unique)
        XCTAssertNil(WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true))
        XCTAssertFalse(wtExists(wt))
        XCTAssertEqual(node.ignoredFiles, 4)
        XCTAssertTrue(node.ignoredPaths.contains(Data("node_modules/pkg/index.js".utf8)))
        XCTAssertFalse(WTCases.calaRefs(sb).isEmpty)
    }

    func testLinkedArchivesBlockDiscoveryEmptyingAndRemovalOfEnclosingGroup() throws {
        let sb = try WTSandbox(), parent = sb.base + "/outer"
        try sb.write("next.config.js", "module.exports = {}")
        try sb.write(".git/info/exclude", ".next/\nLibrary/\n")
        try sb.commit("next")
        try sb.addWorktree(parent, branch: "outer")
        let child = parent + "/Library/Developer/Xcode/Archives/nested"
        try sb.addWorktree(child, branch: "archive")
        try sb.write(".next/app", "archive data", in: child)
        let group = try WTCases.node(sb, parent)
        let copy = try XCTUnwrap(group.children.first)
        for node in [group, copy] {
            XCTAssertFalse(node.groupVerdict.allowsEmptying)
            XCTAssertFalse(node.groupVerdict.removable)
            XCTAssertFalse(WorktreeCleanupCore.emptyRegenerable(node, repoRoot: sb.repo, busyDirs: []).problems.isEmpty)
            XCTAssertNotNil(WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true))
        }
        XCTAssertEqual(WTCases.text(child + "/.next/app"), "archive data")

        let enclosing = sb.base + "/enclosing"
        try sb.addWorktree(enclosing, branch: "enclosing")
        try sb.write("Library/Developer/Xcode/Archives/build.xcarchive/Info.plist", "signed archive", in: enclosing)
        let enclosingNode = try WTCases.node(sb, enclosing)
        XCTAssertFalse(enclosingNode.verdict.allowsEmptying)
        XCTAssertFalse(enclosingNode.verdict.hasUniqueWork, "the entire enclosing folder must also be blocked from Trash")
        XCTAssertNotNil(WorktreeCleanupCore.remove(enclosingNode, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true))
    }

    func testStagedFolderRestoredIfNewWorkAppearsInSameInode() throws {
        let sb = try WTSandbox()
        try sb.write("next.config.js", "module.exports = {}")
        try sb.write(".git/info/exclude", ".next/\n")
        try sb.commit("next")
        for file in ["checkout/.git", "notes"] {
            try sb.write(".next/cache/output", "built")
            let path = sb.repo + "/.next"
            let item = WorktreeRegenerableDir(path: path, kind: "legacy", inventory: WorktreeCleanupCore.treeInventory(path), identity: WorktreeDirectoryID.read(path))
            let root = try XCTUnwrap(WorktreeCleanupCore.stagingRoot(worktree: sb.repo))
            let stage = try WorktreeCleanupCore.stage(item, worktree: sb.repo, stagingRoot: root).get()
            guard case .moved(_, let name, _) = stage else { return XCTFail("expected staged folder") }
            try sb.write(file, "new work", in: root + "/" + name)
            XCTAssertNotNil(WorktreeCleanupCore.finish(stage))
            XCTAssertEqual(WorktreeDirectoryID.read(item.path), item.identity)
            XCTAssertEqual(WTCases.text(item.path + "/" + file), "new work")
            try FileManager.default.removeItem(atPath: item.path)
        }
    }

    func testMatchingCommittedConfigUsesTheSameClassificationAtEveryPath() throws {
        let sb = try WTSandbox(), parent = sb.base + "/parent"
        let configs = [".claude/launch.json", "e2e/server-env.json", "settings/alternate.json"]
        try sb.addWorktree(parent, branch: "parent")
        for path in configs { try sb.write(path, #"{"port":3101}"#, in: parent) }
        try sb.commit("configuration on parent branch", in: parent)
        let child = parent + "/.work-copies/child"
        try sb.addWorktree(child, branch: "child")
        for path in configs { try sb.write(path, #"{"port":3101}"#, in: child) }
        let node = try WTCases.node(sb, child)
        for path in configs { XCTAssertEqual(WTCases.change(node, path)?.kind, .identicalToCommitted, path) }
        XCTAssertEqual(node.verdict, .unique)
    }

    func testRecreatedCleanCheckoutAtApprovedPathIsRetained() throws {
        let sb = try WTSandbox(), wt = sb.base + "/copy"
        try sb.addWorktree(wt, branch: "copy")
        let old = try WTCases.node(sb, wt)
        try FileManager.default.moveItem(atPath: wt, toPath: wt + "-original")
        try FileManager.default.copyItem(atPath: wt + "-original", toPath: wt)
        XCTAssertNotNil(WorktreeCleanupCore.remove(old, repoRoot: sb.repo, busyDirs: []))
        XCTAssertTrue(wtExists(wt + "/.git"))
    }
}

extension WorktreeCleanupCoreTests {
    func testLateIgnoredFileBlocksPreviouslyCleanLeafBeforeDeletion() throws {
        let sb = try WTSandbox(), wt = sb.base + "/clean"
        try sb.write(".git/info/exclude", ".env\n")
        try sb.addWorktree(wt, branch: "clean")
        let node = try WTCases.node(sb, wt)
        let result = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], beforeDelete: {
            try sb.write(".env", "saved at the last moment", in: wt)
        })
        XCTAssertNotNil(result)
        XCTAssertEqual(WTCases.text(wt + "/.env"), "saved at the last moment")
        XCTAssertFalse(WTCases.listEntry(sb, wt).contains("locked"))
    }

    func testLateIgnoredFileDuringSnapshotVerificationBlocksDeletion() throws {
        let sb = try WTSandbox(), wt = sb.base + "/clean"
        try sb.write(".git/info/exclude", ".env\n")
        try sb.addWorktree(wt, branch: "clean")
        let node = try WTCases.node(sb, wt)
        XCTAssertTrue(node.verdict.removable)
        WorktreeCleanupCore.beforeSnapshotVerification = { _ in try? sb.write(".env", "saved at the last moment", in: wt) }
        defer { WorktreeCleanupCore.beforeSnapshotVerification = nil }
        XCTAssertNotNil(WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: []))
        XCTAssertNil(WTCases.trashed(sb, "clean"))
        XCTAssertEqual(WTCases.text(wt + "/.env"), "saved at the last moment")
        XCTAssertFalse(WTCases.listEntry(sb, wt).contains("locked"))
        XCTAssertFalse(WTCases.calaRefs(sb).isEmpty)
    }

    func testFinishedWorktreeWithNodeModulesBinSymlinkIsRecoverable() throws {
        let sb = try WTSandbox(), wt = sb.repo + "/.claude/worktrees/finished"
        let link = "/node_modules/.bin/tool"
        let target = "../pkg/tool.js"
        try sb.write("node_modules/pkg/tool.js", "package tool\n")
        try FileManager.default.createDirectory(atPath: sb.repo + "/node_modules/.bin", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: sb.repo + link, withDestinationPath: target)
        try sb.git(["add", "-f", "node_modules"])
        try sb.commit("save node_modules fixture")
        try sb.addWorktree(wt, branch: "finished")

        var inventory = WorktreeInventory()
        inventory.add(WorktreeCleanupCore.scan(repoRoot: sb.repo, busyDirs: []), busyKnown: true)
        let fixture = try CleanupShardFixture()
        defer { try? fixture.remove() }
        let row = try XCTUnwrap(inventory.agentCopies(codexHome: fixture.home, context: fixture.context()).first)
        XCTAssertEqual(row.id, wt)
        XCTAssertTrue(row.finishedForCleanup)
        let plan = WorktreePlan.make([row], actions: [wt: .delete])
        let result = WorktreeRemoval.run(plan, usage: { _ in [] }, finishedOnly: true)
        XCTAssertEqual(result.removed, [wt], result.problems.joined())
        XCTAssertFalse(wtExists(wt))
        let ref = try XCTUnwrap(WTCases.calaRefs(sb).first)
        XCTAssertEqual(try sb.git(["show", ref + ":" + String(link.dropFirst())]), target)
    }

    func testWorktreeRejectsSymlinkChangedAfterOfferOrDuringSnapshot() throws {
        for duringSnapshot in [false, true] {
            let sb = try WTSandbox(), wt = sb.base + "/copy"
            let link = "/node_modules/.bin/tool"
            try sb.addWorktree(wt, branch: "copy")
            try FileManager.default.createDirectory(atPath: wt + "/node_modules/.bin", withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: wt + link, withDestinationPath: "../first")
            let node = try WTCases.node(sb, wt)
            XCTAssertNotNil(node.pinnedInventory)

            func changeLink(in directory: String) throws {
                try FileManager.default.removeItem(atPath: directory + link)
                try FileManager.default.createSymbolicLink(atPath: directory + link, withDestinationPath: "../other")
            }
            if !duringSnapshot { try changeLink(in: wt) }
            let result = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true, beforeDelete: {
                if duringSnapshot { try changeLink(in: wt) }
            })
            XCTAssertNotNil(result)
            XCTAssertNil(WTCases.trashed(sb, "copy"))
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: wt + link), "../other")
            XCTAssertFalse(WTCases.listEntry(sb, wt).contains("locked"))
        }
    }

    func testWorktreeRejectsReplacementDirectoryBeforeDeletion() throws {
        let sb = try WTSandbox(), wt = sb.base + "/clean"
        try sb.addWorktree(wt, branch: "clean")
        let node = try WTCases.node(sb, wt)
        let moved = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], beforeDelete: {
            try FileManager.default.moveItem(atPath: wt, toPath: wt + "-original")
            try sb.write("replacement", "keep", in: wt)
        })
        XCTAssertNotNil(moved)
        XCTAssertNil(WTCases.trashed(sb, "clean"))
        XCTAssertEqual(WTCases.text(wt + "/replacement"), "keep")
        XCTAssertEqual(WorktreeDirectoryID.read(wt + "-original"), node.identity)
    }

    func testWorktreePreservesConcurrentOccupantOfOriginalPath() throws {
        let sb = try WTSandbox(), wt = sb.base + "/clean"
        try sb.addWorktree(wt, branch: "clean")
        let node = try WTCases.node(sb, wt)
        let place = wt + "-original"
        let moved = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], beforeDelete: {
            try FileManager.default.moveItem(atPath: wt, toPath: place)
            try sb.write("changed", "keep in trash", in: place)
            try sb.write("occupant", "keep at source", in: wt)
        })
        XCTAssertNotNil(moved)
        XCTAssertEqual(WTCases.text(wt + "/occupant"), "keep at source")
        XCTAssertEqual(WTCases.text(place + "/changed"), "keep in trash")
        XCTAssertEqual(WorktreeDirectoryID.read(place), node.identity)
    }

    func testFinishRefusesBusyStagingLock() throws {
        let sb = try WTSandbox()
        let root = try XCTUnwrap(WorktreeCleanupCore.stagingRoot(worktree: sb.repo))
        try sb.write("output/file", "keep")
        let path = sb.repo + "/output"
        let item = WorktreeRegenerableDir(path: path, kind: "legacy", inventory: WorktreeCleanupCore.treeInventory(path), identity: WorktreeDirectoryID.read(path))
        let staged = try WorktreeCleanupCore.stage(item, worktree: sb.repo, stagingRoot: root).get()
        guard case let .moved(_, name, _) = staged else { return XCTFail("expected staged entry") }
        let fd = open(root, O_DIRECTORY | O_RDONLY)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        let finished = expectation(description: "nonblocking lock")
        DispatchQueue.global().async {
            XCTAssertNotNil(WorktreeCleanupCore.finish(staged))
            finished.fulfill()
        }
        wait(for: [finished], timeout: 1)
        XCTAssertEqual(WTCases.text(root + "/" + name + "/file"), "keep")
    }

    func testCopyRequiresPermittedPathAndHomeVolume() throws {
        let sb = try WTSandbox()
        XCTAssertTrue(WorktreeCleanupCore.permittedCopy(sb.repo, home: sb.base))
        XCTAssertFalse(WorktreeCleanupCore.permittedCopy(sb.repo, home: "/dev"))
        let path = sb.base + "/Library/Containers/app/copy"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        XCTAssertFalse(WorktreeCleanupCore.permittedCopy(path, home: sb.base))
    }
}

extension WorktreeCleanupCoreTests {
    func testSnapshotForcesGitToSyncObjectsAndReferences() throws {
        let sb = try WTSandbox(), wt = sb.base + "/sync"
        try sb.addWorktree(wt, branch: "sync")
        try sb.git(["config", "core.fsync", "-all"])
        try sb.git(["config", "core.fsyncMethod", "writeout-only"])
        try sb.write("draft", "must survive", in: wt)
        let node = try WTCases.node(sb, wt)
        let key = "GIT_TRACE2_EVENT", trace = sb.base + "/trace"
        let prior = getenv(key).map { String(cString: $0) }
        setenv(key, trace, 1)
        defer { if let prior { setenv(key, prior, 1) } else { unsetenv(key) } }
        XCTAssertNil(WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: []))
        let events = try String(contentsOfFile: trace).split(separator: "\n").compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
        var synced = Set<String>()
        for event in events where event["category"] as? String == "fsync" && event["name"] as? String == "hardware-flush" {
            if let sid = event["sid"] as? String, (event["count"] as? Int ?? 0) > 0 { synced.insert(sid) }
        }
        for command in ["hash-object", "commit-tree", "update-ref"] {
            XCTAssertTrue(events.contains {
                guard let argv = $0["argv"] as? [String], argv.contains(command),
                      let sid = $0["sid"] as? String else { return false }
                return argv.contains("core.fsync=objects,reference") && argv.contains("core.fsyncMethod=fsync") && synced.contains(sid)
            }, command)
        }
    }

    func testHardLinksWithinPinnedTreeAreRemovedTogether() throws {
        let sb = try WTSandbox(), folder = sb.base + "/node_modules"
        try sb.write("a", "shared", in: folder)
        try FileManager.default.linkItem(atPath: folder + "/a", toPath: folder + "/b")
        let id = try XCTUnwrap(WorktreeDirectoryID.read(folder))
        let inventory = try XCTUnwrap(WorktreeCleanupCore.pinnedInventory(folder))
        let one = try XCTUnwrap(CleanupFS.Identity.read(folder + "/a"))
        XCTAssertEqual(inventory.allocatedBytes, one.allocatedBytes)
        XCTAssertNil(WorktreeCleanupCore.deletePinnedTree(folder, identity: id, inventory: inventory))
        XCTAssertFalse(wtExists(folder))
    }

    func testHardLinkCountChangeDoesNotChangeIdentity() throws {
        let sb = try WTSandbox(), folder = sb.base + "/node_modules"
        try sb.write("a", "shared", in: folder)
        let outside = sb.base + "/outside"
        try FileManager.default.linkItem(atPath: folder + "/a", toPath: outside)
        let id = try XCTUnwrap(WorktreeDirectoryID.read(folder))
        let inventory = try XCTUnwrap(WorktreeCleanupCore.pinnedInventory(folder))
        XCTAssertNil(WorktreeCleanupCore.deletePinnedTree(folder, identity: id, inventory: inventory, beforeEntry: {
            if $0 == folder + "/a" { XCTAssertEqual(unlink(outside), 0) }
        }))
        XCTAssertFalse(wtExists(folder))
    }

    func testCollapsedUntrackedDirectoryWarnsAboutLargeDescendants() throws {
        let sb = try WTSandbox(), wt = sb.base + "/folded"
        try sb.addWorktree(wt, branch: "folded")
        try sb.write("new/sub/huge", "", in: wt)
        XCTAssertEqual(truncate(wt + "/new/sub/huge", CleanupLimits.snapshotMaxFile + 1), 0)
        var node = try WTCases.node(sb, wt)
        node.changes = [.init(path: "new/", status: "??", kind: .unique, matchedRef: nil, added: 0, removed: 0, bytes: 0)]
        node.omittedFiles = []
        WorktreeCleanupCore.pinForDeletion(&node)
        XCTAssertEqual(node.omittedFiles, ["new/sub/huge"])
        XCTAssertNotNil(WorktreeRow(repoRoot: sb.repo, mainBranch: "main", node: node).snapshotWarning)
    }

    func testPublishedSnapshotWithMissingHistoricalBlobKeepsCheckoutAndRegistration() throws {
        let sb = try WTSandbox(), wt = sb.base + "/missing-blob"
        try sb.write("history", "historical contents")
        try sb.commit("historical")
        let blob = try sb.git(["rev-parse", "HEAD:history"])
        try sb.write("history", "current contents")
        try sb.commit("current")
        try sb.addWorktree(wt, branch: "missing-blob")
        try sb.write("draft", "keep my changes", in: wt)
        let admin = try sb.git(["rev-parse", "--absolute-git-dir"], in: wt)
        // Reuse an existing backup in the publication transaction. A failed
        // verification may withdraw only the refs created by this attempt.
        let pending = try sb.git(["commit-tree", "HEAD^{tree}", "-m", "already saved"])
        let prior = "refs/cala-backups/reflog/missing-blob-" + pending.prefix(8)
        try sb.git(["update-ref", prior, pending])
        try sb.write("CHERRY_PICK_HEAD", pending + "\n", in: admin)
        let node = try WTCases.node(sb, wt)
        // The checkout and index are intact. Only a full history walk sees this loss.
        let loose = sb.repo + "/.git/objects/" + blob.prefix(2) + "/" + blob.dropFirst(2)
        try FileManager.default.removeItem(atPath: String(loose))
        let issue = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [])
        XCTAssertTrue(try XCTUnwrap(issue).contains("objetos de la copia"))
        XCTAssertEqual(WTCases.calaRefs(sb), [prior])
        XCTAssertEqual(WTCases.refValue(sb, prior), pending)
        XCTAssertEqual(WTCases.text(wt + "/draft"), "keep my changes")
        XCTAssertTrue(wtExists(admin + "/HEAD"))
        XCTAssertTrue(try sb.worktreePaths().contains(wt))
    }

    func testPendingOperationHeadsSurviveWorktreeDeletionAndGC() throws {
        let sb = try WTSandbox(), wt = sb.base + "/operations"
        try sb.addWorktree(wt, branch: "operations")
        let admin = try sb.git(["rev-parse", "--absolute-git-dir"], in: wt)
        let shared = try sb.head(in: wt)
        var unique = Set<String>()
        for operation in ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD"] {
            let ids = try (0..<(operation == "MERGE_HEAD" ? 2 : 1)).map { i in
                try sb.git(["commit-tree", "HEAD^{tree}", "-m", "\(operation)-\(i)"], in: wt)
            }
            unique.formUnion(ids)
            let heads = operation == "MERGE_HEAD" ? ids + [shared] : ids
            try sb.write(operation, heads.joined(separator: "\n") + "\n", in: admin)
        }
        let node = try WTCases.node(sb, wt)
        XCTAssertNil(WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: []))
        XCTAssertFalse(wtExists(admin))
        try sb.git(["gc", "--prune=now", "-q"])
        let refs = try sb.git(["for-each-ref", "--format=%(objectname)", "refs/cala-backups/"])
        let preserved = Set(refs.split(separator: "\n").map(String.init))
        XCTAssertTrue(unique.isSubset(of: preserved))
        XCTAssertFalse(preserved.contains(shared))
        for commit in unique { XCTAssertEqual(try sb.git(["cat-file", "-t", commit]), "commit") }
    }

    func testPrivateRefsResetReflogAndConfigSurviveUnverifiedDeletionAndGC() throws {
        let sb = try WTSandbox(), wt = sb.base + "/private"
        try sb.addWorktree(wt, branch: "private")
        let admin = try sb.git(["rev-parse", "--absolute-git-dir"], in: wt)
        let config = "[custom]\n\tvalue = local only\n"
        try sb.write("config.worktree", config, in: admin)
        var ids = [String]()
        for ref in ["refs/worktree/topic", "refs/bisect/good-test", "HEAD"] {
            let sha = try sb.git(["commit-tree", "HEAD^{tree}", "-m", ref], in: wt)
            ids.append(sha)
            if ref == "HEAD" {
                try sb.git(["checkout", "--detach", sha], in: wt)
                try sb.git(["reset", "--hard", "main"], in: wt)
            } else { try sb.git(["update-ref", ref, sha], in: wt) }
        }
        try sb.git(["config", "filter.test.clean", "false"])
        let node = try WTCases.node(sb, wt)
        XCTAssertNotNil(node.verificationProblem)
        XCTAssertNil(WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedUnverified: true))
        XCTAssertFalse(wtExists(admin))
        try sb.git(["reflog", "expire", "--expire=now", "--all"])
        try sb.git(["gc", "--prune=now", "-q"])
        let refs = try sb.git(["for-each-ref", "--format=%(objectname)", "refs/cala-backups/"])
        for id in ids { XCTAssertTrue(refs.contains(id), id) }
        let records = CleanupBackups.list(repos: [sb.repo], trashLog: URL(fileURLWithPath: sb.base + "/unused"))
        let blob = try XCTUnwrap(records.first { $0.kind == .work }?.worktreeConfigRef)
        XCTAssertEqual(WorktreeGit.runData(["cat-file", "blob", blob], cwd: sb.repo).out, Data(config.utf8))
    }

    func testBrokenReflogBlocksDeletionAndPruningWithoutCreatingBackup() throws {
        let sb = try WTSandbox(), wt = sb.base + "/broken"
        try sb.addWorktree(wt, branch: "broken")
        let admin = try sb.git(["rev-parse", "--absolute-git-dir"], in: wt)
        try sb.write("logs/HEAD", "not a reflog\n", in: admin)
        let node = try WTCases.node(sb, wt)
        let issue = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedUnverified: true)
        XCTAssertTrue(try XCTUnwrap(issue).contains("reflog"))
        XCTAssertTrue(wtExists(wt))
        XCTAssertTrue(wtExists(admin))
        XCTAssertTrue(WTCases.calaRefs(sb).isEmpty)
        try FileManager.default.removeItem(atPath: wt)
        let prunable = try XCTUnwrap(WorktreeCleanupCore.scan(repoRoot: sb.repo, busyDirs: []).prunable.first)
        _ = WorktreeCleanupCore.prune([prunable], repoRoot: sb.repo, processUsage: { WTSandbox.idleUsage })
        XCTAssertTrue(wtExists(admin))
    }
}
