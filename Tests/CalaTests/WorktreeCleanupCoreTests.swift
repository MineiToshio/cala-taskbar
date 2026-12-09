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
        try write(".gitignore", "node_modules/\n.pandacorp/run/\n.env.local\n*.local.*\n")
        try write("README.md", "# Fixture\n")
        try write("Sources/App.swift", "func a() -> Int { 1 }\n")
        try write(".claude/launch.json", "{\n  \"port\": 3000,\n  \"name\": \"web\"\n}\n")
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
        expect(node.verdict.removable && !node.verdict.needsBackupOrConfirm, "cleanMerged is removable without backup")

        guard let behind = find(result, ahead) else { expect(false, "ahead worktree missing"); return }
        expect(!behind.inMain, "ahead has a commit that is not in main")
        expect(behind.verdict == .clean, "clean worktree on a surviving branch should be clean, \(describe(behind))")
        expect(behind.verdict.removable, "clean is removable")

        let message = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmedUnique: false, busyDirs: [])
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
        let a = p + "/.pandacorp/run/build/wt/a"
        let integration = p + "/.pandacorp/run/build/wt/integration"
        let deep = a + "/.pandacorp/run/deep"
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
               "the parent itself is clean (its .pandacorp/run folder only holds the children), \(describe(parent))")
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

        let refused = WorktreeCleanupCore.remove(parent, repoRoot: sb.repo, confirmedUnique: false, busyDirs: [])
        expect(refused != nil, "unique work in the group: remove without confirmation must refuse")
        expect([p, a, integration, deep].allSatisfy(wtExists), "nothing may be deleted when refused")
        expect(wtExists(a + "/Sources/Logic.swift"), "unique file must still be there")

        let removed = WorktreeCleanupCore.remove(parent, repoRoot: sb.repo, confirmedUnique: true, busyDirs: [])
        expect(removed == nil, "confirmed removal should succeed, got \(String(describing: removed))")
        expect([p, a, integration, deep].allSatisfy { !wtExists($0) }, "every worktree of the family is gone")
        let branches = try sb.branches()
        expect(["main", "parent", "child-a", "child-integration", "grandchild"].allSatisfy(branches.contains),
               "branches must survive, got \(branches)")
        let registered = try sb.worktreePaths()
        expect(registered == [sb.repo], "only the main worktree remains registered, got \(registered)")
    }

    // 4. Only disposable changes: lane config, identical to a committed copy, generated. Plus a near-miss that stays unique.
    static func case4Disposable() throws {
        let sb = try WTSandbox()
        let p = sb.base + "/p"
        let c = p + "/.pandacorp/run/build/wt/c"
        let d = p + "/.pandacorp/run/build/wt/d"
        try sb.addWorktree(p, branch: "parent")
        try sb.write("notes/spec.md", "# Spec\nshared notes\n", in: p)
        try sb.commit("parent notes", in: p)
        try sb.addWorktree(c, branch: "lane")
        try sb.addWorktree(d, branch: "lane-d")
        try sb.write(".claude/launch.json", "{\n  \"port\": 3101,\n  \"name\": \"web\"\n}\n", in: c)
        try sb.write("e2e/server-env.json", "{\"PORT\":\"3101\"}\n", in: c)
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
        expect(lane.verdict.removable && !lane.verdict.needsBackupOrConfirm, "disposable is removable")
        expect(!lane.changes.contains { $0.kind == .unique }, "nothing unique expected, \(describe(lane))")
        let launch = change(lane, ".claude/launch.json")
        expect(launch?.kind == .laneConfig, "launch.json is lane config, \(describe(lane))")
        expect(launch?.added == 1 && launch?.removed == 1, "launch.json is a one-line change, got \(String(describing: launch))")
        expect(change(lane, "e2e/server-env.json")?.kind == .laneConfig, "server-env.json is lane config, \(describe(lane))")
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

        let refusedGroup = WorktreeCleanupCore.remove(parent, repoRoot: sb.repo, confirmedUnique: false, busyDirs: [])
        expect(refusedGroup != nil, "the group has unique work: refuse")
        expect([p, c, d].allSatisfy(wtExists), "nothing deleted when refused")

        let removedLane = WorktreeCleanupCore.remove(lane, repoRoot: sb.repo, confirmedUnique: false, busyDirs: [])
        expect(removedLane == nil, "a disposable worktree is removed without confirmation, got \(String(describing: removedLane))")
        expect(!wtExists(c), "c is gone")
        expect(wtExists(p) && wtExists(d), "the parent and the sibling are untouched")
        let laneBranches = try sb.branches()
        expect(laneBranches.contains("lane"), "branch survives")
    }

    // 5. Unique code: refuse without confirmation; backup is recoverable.
    static func case5UniqueAndBackup() throws {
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
        expect(node.verdict.needsBackupOrConfirm && !node.verdict.removable, "unique needs backup or confirmation")
        let app = change(node, "Sources/App.swift")
        expect(app?.kind == .unique && app?.status.contains("M") == true, "modified logic is unique, \(describe(node))")
        expect((app?.added ?? 0) >= 1, "added lines counted, got \(String(describing: app))")
        expect(change(node, "Sources/New.swift")?.kind == .unique, "new source file is unique, \(describe(node))")

        let refused = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmedUnique: false, busyDirs: [])
        expect(refused != nil, "unconfirmed removal of unique work must refuse")
        expect(wtExists(wt + "/Sources/New.swift") && wtExists(wt + "/Sources/App.swift"), "files must remain")

        let backups = URL(fileURLWithPath: sb.base + "/backups")
        let folder = try WorktreeCleanupCore.backup(node, repoRoot: sb.repo, into: backups)
        expect(wtReal(folder.path).hasPrefix(wtReal(backups.path) + "/"), "backup lives under the given directory, got \(folder.path)")
        expect(folder.deletingLastPathComponent().lastPathComponent == "repo", "folder layout is <dir>/<repoName>/..., got \(folder.path)")
        expect(folder.lastPathComponent.range(of: "^[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6}-w5$", options: .regularExpression) != nil,
               "folder name should be <yyyy-MM-dd-HHmmss>-<worktreeName>, got \(folder.lastPathComponent)")
        let produced = files(under: folder.path)
        let diffs = produced.filter { $0.hasSuffix(".diff") }
        let tars = produced.filter { $0.hasSuffix(".untracked.tar") }
        let infos = produced.filter { $0.hasSuffix(".info.txt") }
        expect(diffs.count == 1 && tars.count == 1 && infos.count == 1, "one .diff, one .untracked.tar, one .info.txt expected, got \(produced)")
        guard let diff = diffs.first, let tar = tars.first, let info = infos.first else { return }
        expect(fileSize(folder.path + "/" + diff) > 0, ".diff must not be empty")
        expect(fileSize(folder.path + "/" + tar) > 0, ".untracked.tar must not be empty")
        let infoText = text(folder.path + "/" + info) ?? ""
        expect(infoText.contains("feat") && infoText.contains("Sources/App.swift"), "info should name the branch and the changed files, got \(infoText)")

        // The diff recovers the tracked edit in a fresh clone.
        let clone = sb.base + "/clone"
        try sb.git(["clone", "-q", sb.repo, clone], in: sb.base)
        let applied = wtRun("/usr/bin/git", ["apply", folder.path + "/" + diff], cwd: clone)
        expect(applied.status == 0, "git apply failed: \(applied.out)")
        expect(text(clone + "/Sources/App.swift") == edited, "the diff should recover the edited App.swift")

        // The tar recovers the untracked file and never includes generated folders.
        let listing = wtRun("/usr/bin/tar", ["-tf", folder.path + "/" + tar]).out
        expect(listing.contains("New.swift"), "tar should contain the untracked file, got \(listing)")
        expect(!listing.contains("node_modules"), "generated folders are never backed up, got \(listing)")
        let extract = sb.base + "/extract"
        try FileManager.default.createDirectory(atPath: extract, withIntermediateDirectories: true)
        expect(wtRun("/usr/bin/tar", ["-xf", folder.path + "/" + tar, "-C", extract]).status == 0, "tar extraction failed")
        let recovered = files(under: extract).first { ($0 as NSString).lastPathComponent == "New.swift" }
        expect(recovered.flatMap { text(extract + "/" + $0) } == "struct Fresh { let value = \"new file\" }\n", "untracked file content should round-trip")

        let removed = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmedUnique: true, busyDirs: [])
        expect(removed == nil, "confirmed removal should succeed, got \(String(describing: removed))")
        expect(!wtExists(wt), "worktree gone")
        let featBranches = try sb.branches()
        expect(featBranches.contains("feat"), "branch survives")
    }

    // 6. Locked worktrees are never removed, alone or as part of a family.
    static func case6Locked() throws {
        let sb = try WTSandbox()
        let l = sb.base + "/l"
        let p = sb.base + "/holder"
        let c = p + "/.pandacorp/run/wt/c"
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
        expect(!node.verdict.removable && !node.verdict.needsBackupOrConfirm, "locked is neither removable nor confirmable")
        expect(WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmedUnique: false, busyDirs: []) != nil, "locked: refuse")
        expect(WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmedUnique: true, busyDirs: []) != nil, "locked: refuse even when confirmed")
        expect(wtExists(l), "locked worktree is untouched")

        expect(child.verdict == .locked, "nested locked child, \(describe(child))")
        expect(holder.verdict == .cleanMerged, "the holder itself is clean, \(describe(holder))")
        expect(holder.groupVerdict == .locked, "a locked descendant locks the group, \(describe(holder))")
        expect(WorktreeCleanupCore.remove(holder, repoRoot: sb.repo, confirmedUnique: true, busyDirs: []) != nil, "group with a locked child: refuse")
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

// MARK: - Extra cases (8 and 9 of the contract, plus verdict properties and busy handling): XCTest only

extension WTCases {
    // 0. Verdict helper properties.
    static func case0VerdictProperties() {
        for verdict in [WorktreeVerdict.cleanMerged, .clean, .disposable] {
            expect(verdict.removable, "\(verdict) is removable")
            expect(!verdict.needsBackupOrConfirm, "\(verdict) needs no backup")
        }
        expect(!WorktreeVerdict.unique.removable, "unique is not removable")
        expect(WorktreeVerdict.unique.needsBackupOrConfirm, "unique needs backup or confirmation")
        for verdict in [WorktreeVerdict.locked, .busy, .foreignNested("/x"), .error("boom")] {
            expect(!verdict.removable, "\(verdict) is not removable")
            expect(!verdict.needsBackupOrConfirm, "\(verdict) cannot be unlocked by confirming")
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

    // 8b. Detached HEAD with a commit no ref reaches: unique, backed up with a cala-backups ref (not a branch).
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
        expect(WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmedUnique: false, busyDirs: []) != nil, "unconfirmed: refuse")
        expect(wtExists(wt), "worktree untouched")

        let folder = try WorktreeCleanupCore.backup(node, repoRoot: sb.repo, into: URL(fileURLWithPath: sb.base + "/backups"))
        let produced = files(under: folder.path)
        expect(produced.contains { $0.hasSuffix(".info.txt") }, "an info file is written, got \(produced)")
        let ref = "refs/cala-backups/orph-" + String(head.prefix(8))
        let target = wtRun("/usr/bin/git", ["rev-parse", "--verify", "-q", ref], cwd: sb.repo)
        expect(target.status == 0 && target.out.trimmingCharacters(in: .whitespacesAndNewlines) == head,
               "\(ref) should point to the orphan HEAD, got \(target.out)")
        let branchesAfterBackup = try sb.branches()
        expect(!branchesAfterBackup.contains { $0.contains("cala-backups") }, "the backup ref is not a branch")

        let removed = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmedUnique: true, busyDirs: [])
        expect(removed == nil, "confirmed removal should succeed, got \(String(describing: removed))")
        expect(!wtExists(wt), "worktree gone")
        expect(wtRun("/usr/bin/git", ["cat-file", "-e", head + "^{commit}"], cwd: sb.repo).status == 0,
               "the orphan commit must survive through the backup ref")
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
        expect(WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmedUnique: true, busyDirs: []) != nil, "foreignNested: refuse even when confirmed")
        expect(wtExists(other + "/lib.txt"), "the foreign repo must be untouched")
    }

    // Busy directories: reported by the caller, matched by path or subpath, never by a shared name prefix.
    static func caseBusy() throws {
        let sb = try WTSandbox()
        let b = sb.base + "/b"
        let p = sb.base + "/bp"
        let c = p + "/.pandacorp/run/wt/c"
        try sb.addWorktree(b, branch: "bb")
        try sb.addWorktree(p, branch: "bp")
        try sb.addWorktree(c, branch: "bc")

        for (label, busy) in [("subpath", [b + "/Sources"]), ("exact path", [b])] as [(String, [String])] {
            guard let node = find(scan(sb, busy: busy), b) else { expect(false, "b missing"); return }
            expect(node.verdict == .busy && node.groupVerdict == .busy, "\(label) inside the worktree is busy, \(describe(node))")
        }
        let notBusy: [(String, [String]?)] = [("nil (lsof unreadable)", nil), ("empty", []),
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
        expect(WorktreeCleanupCore.remove(parent, repoRoot: sb.repo, confirmedUnique: true, busyDirs: []) != nil, "busy group: refuse")
        expect(wtExists(p) && wtExists(c), "nothing deleted")
    }

    // 9. reclaimableBytes: hard links count once; links to files outside the set are skipped; symlinks are not followed.
    static func allocated(_ path: String) -> Int64 {
        var info = stat()
        guard stat(path, &info) == 0 else { return 0 }
        return Int64(info.st_blocks) * 512
    }
    static func randomFile(_ path: String, kib: Int) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        var data = Data(count: kib * 1024)
        data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, kib * 1024) }
        try data.write(to: URL(fileURLWithPath: path))
    }

    static func case9ReclaimableBytes() throws {
        let sb = try WTSandbox(withRepo: false)
        let slack: Int64 = 8192

        // Inside the set: a + its hard link b count once; c counts; the symlink target outside is not followed.
        let d = sb.base + "/d", outside = sb.base + "/outside"
        try randomFile(d + "/a", kib: 256)
        try FileManager.default.linkItem(atPath: d + "/a", toPath: d + "/b")
        try randomFile(d + "/c", kib: 128)
        try randomFile(outside + "/big", kib: 256)
        try FileManager.default.createSymbolicLink(atPath: d + "/lnk", withDestinationPath: outside)
        let a = allocated(d + "/a"), c = allocated(d + "/c")
        expect(a >= 256 * 1024 && c >= 128 * 1024, "fixture: files should be allocated, got \(a) \(c)")
        var seen = Set<FileID>()
        let inside = WorktreeCleanupCore.reclaimableBytes(paths: [d], seen: &seen)
        expect(inside.bytes >= a + c - slack, "a and c should be counted, got \(inside.bytes) < \(a + c)")
        expect(inside.bytes < a + c + a / 2, "the hard link b and the symlinked folder must not be counted, got \(inside.bytes) for a+c=\(a + c)")
        expect(inside.sharedSkipped == 0, "both links are inside the set, nothing skipped, got \(inside.sharedSkipped)")

        // Hard link to a file that lives outside the set: still alive after deletion, so it is skipped.
        let d2 = sb.base + "/d2", e2 = sb.base + "/e2"
        try randomFile(e2 + "/o", kib: 256)
        try FileManager.default.createDirectory(atPath: d2, withIntermediateDirectories: true)
        try FileManager.default.linkItem(atPath: e2 + "/o", toPath: d2 + "/link")
        let o = allocated(e2 + "/o")
        var seen2 = Set<FileID>()
        let shared = WorktreeCleanupCore.reclaimableBytes(paths: [d2], seen: &seen2)
        expect(shared.bytes < o / 2, "a hard link to an outside file frees nothing, got bytes=\(shared.bytes) (file is \(o))")
        expect(shared.sharedSkipped >= o / 2, "the skipped bytes are reported, got sharedSkipped=\(shared.sharedSkipped) (file is \(o))")

        // Same inode reached through two paths of the set: counted once, nothing skipped.
        var seen3 = Set<FileID>()
        let both = WorktreeCleanupCore.reclaimableBytes(paths: [d2, e2], seen: &seen3)
        expect(both.bytes >= o - slack && both.bytes < o + o / 2, "both links inside the set: counted once, got \(both.bytes) (file is \(o))")
        expect(both.sharedSkipped == 0, "nothing skipped when every link is inside the set, got \(both.sharedSkipped)")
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
        let p = sb.base + "/p", child = p + "/.pandacorp/run/wt/a"
        try sb.addWorktree(p, branch: "p")
        try sb.addWorktree(child, branch: "a")
        let other = sb.base + "/other"
        try initForeignRepo(sb, at: other)
        let foreignWT = p + "/.pandacorp/run/foreign"
        try sb.git(["worktree", "add", "-q", "-b", "f", foreignWT], in: other)
        try sb.write("precious.txt", "uncommitted\n", in: foreignWT)

        let j = sb.base + "/j"
        try sb.addWorktree(j, branch: "j")
        try initForeignRepo(sb, at: j + "/build/lib")

        let result = scan(sb)
        guard let parent = find(result, p), let lib = find(result, j) else { expect(false, "p or j missing"); return }
        expect(parent.verdict == .foreignNested(foreignWT), "a foreign worktree in .pandacorp/run blocks, \(describe(parent))")
        expect(lib.verdict == .foreignNested(j + "/build/lib"), "a repository inside build/ blocks, \(describe(lib))")
        expect(WorktreeCleanupCore.remove(parent, repoRoot: sb.repo, confirmedUnique: true, busyDirs: []) != nil, "refuse")
        expect(WorktreeCleanupCore.remove(lib, repoRoot: sb.repo, confirmedUnique: true, busyDirs: []) != nil, "refuse")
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
        let message = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmedUnique: false, busyDirs: [])
        expect(message != nil, "git must refuse a worktree that gained a file")
        expect(text(wt + "/late.txt") == "late work\n", "the late file must survive")
    }

    // 2b. An edit that keeps the size, or a lane config rewritten again, after the user saw the list: refuse.
    static func r2ChangedContentSinceScanRefuses() throws {
        let sb = try WTSandbox()
        let u = sb.base + "/u", l = sb.base + "/l"
        try sb.addWorktree(u, branch: "u")
        try sb.addWorktree(l, branch: "l")
        try sb.write("notes.txt", "abc\n", in: u)
        try sb.write(".claude/launch.json", "{\n  \"port\": 3101,\n  \"name\": \"web\"\n}\n", in: l)
        let first = scan(sb)
        guard let un = find(first, u), let ln = find(first, l) else { expect(false, "missing"); return }
        expect(un.verdict == .unique && ln.verdict == .disposable, "\(describe(un)) \(describe(ln))")
        try sb.write("notes.txt", "xyz\n", in: u)   // same size
        try sb.write(".claude/launch.json", "{\n  \"port\": 3102,\n  \"name\": \"web\"\n}\n", in: l)
        expect(WorktreeCleanupCore.remove(un, repoRoot: sb.repo, confirmedUnique: true, busyDirs: []) != nil, "same-size edit: refuse")
        expect(WorktreeCleanupCore.remove(ln, repoRoot: sb.repo, confirmedUnique: false, busyDirs: []) != nil, "lane config changed: refuse")
        expect(text(u + "/notes.txt") == "xyz\n" && wtExists(l + "/.claude/launch.json"), "nothing deleted")
    }

    // 3. skip-worktree and assume-unchanged hide edits from git status: they are unique and backed up.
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
        let folder = try WorktreeCleanupCore.backup(na, repoRoot: sb.repo, into: URL(fileURLWithPath: sb.base + "/backups"))
        let tar = files(under: folder.path).first { $0.hasSuffix(".untracked.tar") }
        let listing = tar.map { wtRun("/usr/bin/tar", ["-tf", folder.path + "/" + $0]).out } ?? ""
        expect(listing.contains("Sources/App.swift"), "the hidden edit is in the backup, got \(listing)")
        expect(WorktreeCleanupCore.remove(na, repoRoot: sb.repo, confirmedUnique: false, busyDirs: []) != nil, "refuse unconfirmed")
    }

    // 4. Generated by name: ambiguous names only as the ignored entry itself; build-only names anywhere.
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
        expect(change(node, "build/")?.kind == .generated, "the ignored build/ folder itself is generated, \(describe(node))")
        expect(change(node, ".site/index.html")?.kind == .unique, ".site is not generated, \(describe(node))")
        expect(change(node, "app.tsbuildinfo")?.kind == .generated, describe(node))
        expect(change(node, "next-env.d.ts")?.kind == .generated, describe(node))
        expect(node.changes.contains { $0.path.hasPrefix(".wrangler") && $0.kind == .generated }, describe(node))
        expect(node.changes.contains { $0.path.hasPrefix("logs/dist") && $0.kind == .unique }, describe(node))
        expect(node.verdict == .unique, describe(node))

        // .DS_Store is generated ignored or not; next-env.d.ts and *.tsbuildinfo only when ignored.
        expect(WorktreeCleanupCore.isGenerated(".DS_Store", status: "??", isDir: false), "an untracked .DS_Store is generated")
        expect(WorktreeCleanupCore.isGenerated("a/.DS_Store", status: "!!", isDir: false), "an ignored .DS_Store is generated")
        expect(!WorktreeCleanupCore.isGenerated("next-env.d.ts", status: "??", isDir: false), "untracked next-env.d.ts is someone's file")
        expect(!WorktreeCleanupCore.isGenerated("out/", status: "!!", isDir: true, gitEntry: false), "ambiguous name found by Cala")
    }

    // 5. lsof could not be read: nothing is removed.
    static func r5UnknownBusyRemovesNothing() throws {
        let sb = try WTSandbox()
        let wt = sb.base + "/b"
        try sb.addWorktree(wt, branch: "b")
        guard let node = find(scan(sb, busy: []), wt) else { expect(false, "missing"); return }
        let message = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmedUnique: true, busyDirs: nil)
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
        let result = WorktreeCleanupCore.prune([entry], repoRoot: sb.repo)
        expect(result[entry.path] == .some(nil), "pruned, got \(result)")
        let ref = "refs/cala-backups/gone-" + String(head.prefix(8))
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

    // 8. The backup diff applies whatever the user's diff config (colour, no prefixes).
    static func r8BackupDiffIgnoresUserConfig() throws {
        let sb = try WTSandbox()
        try sb.git(["config", "color.ui", "always"])
        try sb.git(["config", "diff.noprefix", "true"])
        let wt = sb.base + "/w8"
        try sb.addWorktree(wt, branch: "w8")
        let edited = "func a() -> Int { 99 }\n"
        try sb.write("Sources/App.swift", edited, in: wt)
        guard let node = find(scan(sb), wt) else { expect(false, "missing"); return }
        let folder = try WorktreeCleanupCore.backup(node, repoRoot: sb.repo, into: URL(fileURLWithPath: sb.base + "/backups"))
        guard let diff = files(under: folder.path).first(where: { $0.hasSuffix(".diff") }) else { expect(false, "no diff"); return }
        let clone = sb.base + "/clone"
        try sb.git(["clone", "-q", sb.repo, clone], in: sb.base)
        let applied = wtRun("/usr/bin/git", ["-c", "color.ui=never", "apply", folder.path + "/" + diff], cwd: clone)
        expect(applied.status == 0, "git apply failed: \(applied.out)")
        expect(text(clone + "/Sources/App.swift") == edited, "the diff recovers the edit")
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
        expect(WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmedUnique: true, busyDirs: []) != nil, "refuse")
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
        _ = try WorktreeCleanupCore.backup(nl, repoRoot: sb.repo, into: URL(fileURLWithPath: sb.base + "/backups"))
        let ref = "refs/cala-backups/lost-reflog-" + String(lost.prefix(8))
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
        let result = WorktreeCleanupCore.prune([entry], repoRoot: sb.repo)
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
        expect(!node.inMain && node.verdict == .clean, "no main branch: clean, never merged, \(describe(node))")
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
        expect(change(node, "coverage/")?.kind == .generated, "the ignored coverage/ folder is generated, \(describe(node))")
        expect(node.verdict == .unique, describe(node))
        let folder = try WorktreeCleanupCore.backup(node, repoRoot: sb.repo, into: URL(fileURLWithPath: sb.base + "/backups"))
        let tar = files(under: folder.path).first { $0.hasSuffix(".untracked.tar") }
        let listing = tar.map { wtRun("/usr/bin/tar", ["-tf", folder.path + "/" + $0]).out } ?? ""
        expect(listing.contains("analysis/out") && listing.contains("target"), "both files are backed up, got \(listing)")
    }

    // R2-2. Checked again right before EACH removal: an ignored .env.local that appears in the parent while its
    // inner worktree is being removed stops the parent (git without --force would drop an ignored file silently).
    static func r2_2EachPathIsCheckedRightBeforeRemoval() throws {
        let sb = try WTSandbox()
        let par = sb.base + "/par", kid = par + "/.pandacorp/run/kid", clean = sb.base + "/clean"
        try sb.addWorktree(par, branch: "par")
        try sb.addWorktree(kid, branch: "kid")
        try sb.addWorktree(clean, branch: "clean")
        try sb.write(".claude/launch.json", "{\n  \"port\": 3105,\n  \"name\": \"web\"\n}\n", in: kid)
        let result = scan(sb)
        guard let parent = find(result, par), let lone = find(result, clean) else { expect(false, "missing"); return }
        expect(parent.groupVerdict == .disposable && lone.verdict == .cleanMerged, "\(describe(parent)) \(describe(lone))")
        WorktreeCleanupCore.beforeRemoveHook = { p in
            if wtReal(p) == wtReal(par) { try? Data("SECRET=1\n".utf8).write(to: URL(fileURLWithPath: par + "/.env.local")) }
            if wtReal(p) == wtReal(clean) { try? Data("SECRET=2\n".utf8).write(to: URL(fileURLWithPath: clean + "/.env.local")) }
        }
        defer { WorktreeCleanupCore.beforeRemoveHook = nil }
        expect(WorktreeCleanupCore.remove(parent, repoRoot: sb.repo, confirmedUnique: false, busyDirs: []) != nil, "parent refused")
        expect(!wtExists(kid), "the inner worktree went first")
        expect(text(par + "/.env.local") == "SECRET=1\n", "the new ignored file in the parent survives")
        expect(WorktreeCleanupCore.remove(lone, repoRoot: sb.repo, confirmedUnique: false, busyDirs: []) != nil, "clean refused")
        expect(text(clean + "/.env.local") == "SECRET=2\n", "the new ignored file in the clean worktree survives")
    }

    // R2-3. Xcode's clean package checkouts under build/SourcePackages are dependencies, not someone else's repository.
    static func r2_3XcodePackageCheckoutsAreNotForeign() throws {
        let sb = try WTSandbox()
        try sb.write(".git/info/exclude", "build/\n")
        let wt = sb.base + "/xc"
        try sb.addWorktree(wt, branch: "xc")
        try initForeignRepo(sb, at: sb.base + "/dep")
        try sb.git(["clone", "-q", sb.base + "/dep", wt + "/build/SourcePackages/checkouts/dep"], in: sb.base)
        guard let node = find(scan(sb), wt) else { expect(false, "missing"); return }
        expect(!isForeign(node.verdict) && node.verdict.removable, "clean package checkouts do not block, \(describe(node))")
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
            let p = sb.base + "/" + x, k = p + "/.pandacorp/run/k", g = k + "/.pandacorp/run/g"
            try sb.addWorktree(p, branch: x)
            try sb.addWorktree(k, branch: x + "-k")
            try sb.addWorktree(g, branch: x + "-g")
            return (p, k, g)
        }
        let cases: [(String, Bool, ((p: String, k: String, g: String)) throws -> Void)] = [
            ("new unique file in a grandchild", true, { f in try sb.write("late.swift", "let work = 1\n", in: f.g) }),
            ("new inner worktree", true, { f in try sb.addWorktree(f.p + "/.pandacorp/run/new", branch: "late-new") }),
            ("new .env.local", true, { f in try sb.write(".env.local", "SECRET=1\n", in: f.k) }),
            ("lock after the scan", true, { f in try sb.git(["worktree", "lock", f.g]) }),
            ("new foreign clone", true, { f in try sb.git(["clone", "-q", other, f.p + "/.pandacorp/run/clone"], in: sb.base) }),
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
            let message = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmedUnique: c.1, busyDirs: [])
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
        expect(nx.verdict == .disposable, "a clean checkout its remote has stays disposable, \(describe(nx))")
        expect(WorktreeCleanupCore.remove(nv, repoRoot: sb.repo, confirmedUnique: true, busyDirs: []) != nil, "refuse")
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
        expect(ng.verdict == .disposable, "build output inside the dependency does not block, \(describe(ng))")
        expect(WorktreeCleanupCore.remove(nv, repoRoot: sb.repo, confirmedUnique: true, busyDirs: []) != nil, "refuse")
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
        expect(no.verdict == .disposable, "a tag on a pushed commit does not block, \(describe(no))")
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
        expect(nd.verdict == .disposable, "a clean nested checkout passes and symlinks are not followed, \(describe(nd))")
        if case .error = ne.verdict {} else { expect(false, "deeper than the limit blocks, \(describe(ne))") }
    }

    // R4-4. Extra per-lane config paths from the settings are added to the fixed ones, normalized (invalid entries
    // are reported with a reason), and kept on the node so removal checks again with the same list.
    static func r4_4ConfiguredLaneConfigPaths() throws {
        let checked = WorktreeCleanupCore.checkLaneConfigPaths([" ./config/lane.yml ", "/abs/x.json", "~/x.json", "../x.json",
                                                                "a/../b.json", "dir/", "", ".claude/launch.json", "config/lane.yml"])
        expect(checked.accepted == ["config/lane.yml"], "normalized, got \(checked.accepted)")
        expect(checked.rejected.map(\.reason) == [.absolute, .home, .invalidComponent, .invalidComponent, .folder, .builtIn, .duplicate],
               "each ignored entry has its reason, got \(checked.rejected)")
        expect(checked.rejected.first?.entry == "/abs/x.json", "the entry is reported as typed, got \(checked.rejected)")

        let sb = try WTSandbox()
        try sb.write("config/lane.yml", "api: http://lane-a.local\n")
        try sb.commit("lane file")
        let w = sb.base + "/lane"
        try sb.addWorktree(w, branch: "lane")
        try sb.write("config/lane.yml", "api: http://lane-b.local\n", in: w)

        guard let plain = find(scan(sb), w) else { expect(false, "missing"); return }
        expect(plain.verdict == .unique, "without the setting the edit is unique, \(describe(plain))")
        let result = WorktreeCleanupCore.scan(repoRoot: sb.repo, busyDirs: [], laneConfigPaths: ["./config/lane.yml"])
        guard let node = find(result, w) else { expect(false, "missing"); return }
        expect(change(node, "config/lane.yml")?.kind == .laneConfig, "configured path is lane config, \(describe(node))")
        expect(node.verdict == .disposable && node.laneConfigPaths == ["config/lane.yml"], "\(describe(node)) lanes=\(node.laneConfigPaths)")
        let message = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmedUnique: false, busyDirs: [])
        expect(message == nil, "removal checks again with the same list, got \(String(describing: message))")
        expect(!wtExists(w), "worktree gone")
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

    // R5-1a. A group backup (outer + inner), the inner removed and the outer refused, then a backup of the outer
    // alone: the first backup is the only copy of the inner worktree's work, so it stays, with its ref.
    static func r5_1aPartialGroupRemovalKeepsTheGroupBackup() throws {
        let sb = try WTSandbox()
        let backups = URL(fileURLWithPath: sb.base + "/backups")
        let o = sb.base + "/outer", i = o + "/.claude/worktrees/inner"
        try sb.addWorktree(o, branch: "outer")
        try sb.addWorktree(i, detach: true)
        try sb.write("inner-work.txt", "hand-written in the inner worktree\n", in: i)
        try sb.write("fix.swift", "committed detached\n", in: i)
        try sb.git(["add", "fix.swift"], in: i)
        try sb.git(["commit", "-q", "-m", "detached fix"], in: i)
        let orphan = try sb.head(in: i)
        try sb.write(".claude/launch.json", "{\n  \"port\": 3111,\n  \"name\": \"web\"\n}\n", in: o)
        let n1 = try node(sb, o)
        let b1 = try WorktreeCleanupCore.backup(n1, repoRoot: sb.repo, into: backups)
        let innerRefs = calaRefs(sb)
        expect(innerRefs.count == 1, "fixture: one ref for the inner orphan, got \(innerRefs)")
        WorktreeCleanupCore.beforeRemoveHook = { p in if p == wtReal(o) { try? sb.write("agent-late.txt", "written during removal\n", in: o) } }
        let refused = WorktreeCleanupCore.remove(n1, repoRoot: sb.repo, confirmedUnique: true, busyDirs: [])
        WorktreeCleanupCore.beforeRemoveHook = nil
        expect(refused != nil && !wtExists(i) && wtExists(o), "fixture: inner removed, outer refused (\(String(describing: refused)))")

        _ = try WorktreeCleanupCore.backup(try node(sb, o), repoRoot: sb.repo, into: backups)
        expect(wtExists(b1.path), "the group backup, only copy of inner-work.txt, stays")
        expect(innerRefs.allSatisfy { refValue(sb, $0) != nil } && reachableFromAnyRef(sb, orphan), "the inner orphan commit stays kept")
    }

    // R5-1b. The same lane folder reused for the same branch: a later backup holding only lane config does not
    // replace the backup of the earlier session's notes.
    static func r5_1bReusedLaneKeepsEarlierSessionBackup() throws {
        let sb = try WTSandbox()
        let backups = URL(fileURLWithPath: sb.base + "/backups")
        let w = sb.base + "/lane-1"
        try sb.addWorktree(w, branch: "lane-1")
        try sb.write("session1-notes.txt", "session 1 work, never committed\n", in: w)
        let n1 = try node(sb, w)
        let b1 = try WorktreeCleanupCore.backup(n1, repoRoot: sb.repo, into: backups)
        expect(WorktreeCleanupCore.remove(n1, repoRoot: sb.repo, confirmedUnique: true, busyDirs: []) == nil, "fixture: removed")
        try sb.git(["worktree", "add", "-q", w, "lane-1"])
        try sb.write(".claude/launch.json", "{\n  \"port\": 3222,\n  \"name\": \"web\"\n}\n", in: w)
        _ = try WorktreeCleanupCore.backup(try node(sb, w), repoRoot: sb.repo, into: backups)
        expect(wtExists(b1.path), "the backup of session 1 stays")
    }

    // R5-1c. Two detached worktrees at one path: the second's backup does not replace the first's (its detached
    // commit is reachable only from the first backup's ref).
    static func r5_1cDetachedReuseKeepsBackupAndRef() throws {
        let sb = try WTSandbox()
        let backups = URL(fileURLWithPath: sb.base + "/backups")
        let w = sb.base + "/review"
        try sb.addWorktree(w, detach: true)
        try sb.write("README.md", "detached work 1\n", in: w)
        try sb.git(["commit", "-q", "-am", "detached 1"], in: w)
        let c1 = try sb.head(in: w)
        let n1 = try node(sb, w)
        let b1 = try WorktreeCleanupCore.backup(n1, repoRoot: sb.repo, into: backups)
        expect(WorktreeCleanupCore.remove(n1, repoRoot: sb.repo, confirmedUnique: true, busyDirs: []) == nil, "fixture: removed")
        try sb.addWorktree(w, detach: true)
        try sb.write("g.txt", "new session\n", in: w)
        _ = try WorktreeCleanupCore.backup(try node(sb, w), repoRoot: sb.repo, into: backups)
        expect(wtExists(b1.path) && reachableFromAnyRef(sb, c1), "the first backup and its detached commit stay")
    }

    // R5-1d. A backup that holds nothing never replaces older ones.
    static func r5_1dEmptyBackupReplacesNothing() throws {
        let sb = try WTSandbox()
        let backups = URL(fileURLWithPath: sb.base + "/backups")
        let w = sb.base + "/wt"
        try sb.addWorktree(w, branch: "wt")
        try sb.write("draft.txt", "draft\n", in: w)
        let n1 = try node(sb, w)
        let b1 = try WorktreeCleanupCore.backup(n1, repoRoot: sb.repo, into: backups)
        try FileManager.default.removeItem(atPath: w + "/draft.txt")
        let b2 = try WorktreeCleanupCore.backup(n1, repoRoot: sb.repo, into: backups)
        expect(wtExists(b1.path), "the older backup (only copy of draft.txt) stays after an empty backup at \(b2.lastPathComponent)")
    }

    // R5-1e. An older backup that the newer one makes redundant (same files with the same content, its commit
    // reachable from the newer ref) is deleted with its ref. Other worktrees' backups, a same-named worktree of
    // another repository, a backup without a current manifest and other folders stay.
    static func r5_1eRedundantOlderBackupIsDeleted() throws {
        let sb = try WTSandbox(), other = try WTSandbox()
        let backups = URL(fileURLWithPath: sb.base + "/backups")
        func ref(_ sha: String) -> String { "refs/cala-backups/keep-" + String(sha.prefix(8)) }
        let w = sb.base + "/keep", w2 = sb.base + "/keep2", ow = other.base + "/keep"
        try sb.addWorktree(w, detach: true)
        try sb.write("a.txt", "first\n", in: w)
        try sb.git(["add", "a.txt"], in: w)
        try sb.git(["commit", "-q", "-m", "first"], in: w)
        let t1 = try sb.head(in: w)
        try sb.write("notes.txt", "draft\n", in: w)
        let first = try WorktreeCleanupCore.backup(try node(sb, w), repoRoot: sb.repo, into: backups)
        expect(refValue(sb, ref(t1)) == t1, "first backup keeps its orphan commit")

        try sb.addWorktree(w2, branch: "k2")
        try sb.write("n2.txt", "other worktree\n", in: w2)
        let second = try WorktreeCleanupCore.backup(try node(sb, w2), repoRoot: sb.repo, into: backups)
        try other.addWorktree(ow, detach: true)
        try other.write("notes.txt", "draft\n", in: ow)
        let third = try WorktreeCleanupCore.backup(try node(other, ow), repoRoot: other.repo, into: backups)
        expect(first.deletingLastPathComponent().path == third.deletingLastPathComponent().path, "fixture: both repos share one folder")
        let notes = backups.path + "/repo/notes"
        try sb.write("readme.txt", "mine\n", in: notes)
        let legacy = backups.path + "/repo/2020-01-01-000000-keep"
        try sb.write("keep.info.txt", "path: \(wtReal(w))\nbranch: (detached)\nHEAD: \(t1)\ndate: 2020\nrepository: \(sb.repo)\n", in: legacy)

        try sb.write("a.txt", "second\n", in: w)
        try sb.git(["commit", "-q", "-am", "second"], in: w)
        let t2 = try sb.head(in: w)
        let fourth = try WorktreeCleanupCore.backup(try node(sb, w), repoRoot: sb.repo, into: backups)

        expect(!wtExists(first.path), "the redundant older backup of the same worktree is deleted")
        expect(refValue(sb, ref(t1)) == nil && refValue(sb, ref(t2)) == t2, "its ref goes, the new one stays")
        expect(reachableFromAnyRef(sb, t1), "its commit is still reachable from the new ref")
        expect([fourth.path, second.path, third.path, notes, legacy].allSatisfy(wtExists),
               "the newest, other worktrees', the other repository's, the legacy backup and other folders stay")
    }

    // R5-1f. When the older folder cannot be deleted, its refs stay.
    static func r5_1fFolderThatCannotBeDeletedKeepsItsRefs() throws {
        let sb = try WTSandbox()
        let backups = URL(fileURLWithPath: sb.base + "/backups")
        let w = sb.base + "/keep"
        try sb.addWorktree(w, detach: true)
        try sb.write("a.txt", "first\n", in: w)
        try sb.git(["add", "a.txt"], in: w)
        try sb.git(["commit", "-q", "-m", "first"], in: w)
        let t1 = try sb.head(in: w)
        try sb.write("notes.txt", "draft\n", in: w)
        let first = try WorktreeCleanupCore.backup(try node(sb, w), repoRoot: sb.repo, into: backups)
        let stuck = first.path + "/stuck"
        try sb.write("x.txt", "cannot be removed\n", in: stuck)
        chmod(stuck, 0o555)
        defer { chmod(stuck, 0o755) }
        try sb.write("a.txt", "second\n", in: w)
        try sb.git(["commit", "-q", "-am", "second"], in: w)
        _ = try WorktreeCleanupCore.backup(try node(sb, w), repoRoot: sb.repo, into: backups)
        expect(wtExists(stuck + "/x.txt"), "fixture: the folder could not be deleted")
        expect(refValue(sb, "refs/cala-backups/keep-" + String(t1.prefix(8))) == t1, "its ref stays")
    }

    // R5-2. A path the user lists counts as lane config only for an unstaged edit of a tracked file (" M"). Staged,
    // staged-and-changed, deleted and untracked versions of listed paths are judged as usual.
    static func r5_2UserLanePathsOnlyForUnstagedEdits() throws {
        let sb = try WTSandbox()
        let lanes = ["Sources/App.swift", "new.json", "README.md"]
        let mm = sb.base + "/mm", st = sb.base + "/st", nw = sb.base + "/nw", dl = sb.base + "/dl", ok = sb.base + "/ok"
        for (p, b) in [(mm, "mm"), (st, "st"), (nw, "nw"), (dl, "dl"), (ok, "ok")] { try sb.addWorktree(p, branch: b) }
        try sb.write("Sources/App.swift", "staged version\n", in: mm)
        try sb.git(["add", "Sources/App.swift"], in: mm)
        try sb.write("Sources/App.swift", "worktree version\n", in: mm)
        try sb.write("Sources/App.swift", "staged only\n", in: st)
        try sb.git(["add", "Sources/App.swift"], in: st)
        try sb.write("new.json", "{\"mine\": true}\n", in: nw)
        try FileManager.default.removeItem(atPath: dl + "/README.md")
        try sb.write("Sources/App.swift", "func a() -> Int { 2 }\n", in: ok)

        let result = WorktreeCleanupCore.scan(repoRoot: sb.repo, busyDirs: [], laneConfigPaths: lanes)
        for (p, what) in [(mm, "staged and changed again"), (st, "staged"), (nw, "untracked"), (dl, "deleted")] {
            guard let n = find(result, p) else { expect(false, "missing \(p)"); continue }
            expect(n.verdict == .unique, "\(what): judged as usual, \(describe(n))")
            expect(WorktreeCleanupCore.remove(n, repoRoot: sb.repo, confirmedUnique: false, busyDirs: []) != nil && wtExists(p),
                   "\(what): not removed without confirmation")
        }
        guard let n = find(result, ok) else { expect(false, "missing"); return }
        expect(change(n, "Sources/App.swift")?.kind == .laneConfig && n.verdict == .disposable, "an unstaged edit counts, \(describe(n))")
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
        expect(nok.verdict == .disposable, "tool metadata does not block, \(describe(nok))")
        expect(nenv.verdict == .foreignNested(envdep), "a hand-made .env still blocks, \(describe(nenv))")
    }

    // R5-4. A file staged and changed again keeps both versions in the backup (the staged one in .staged.diff), and
    // the check recomputes what the backup restores: a patch changed after writing (same size) fails it.
    static func r5_4BackupKeepsStagedVersionAndCheckIsIndependent() throws {
        let sb = try WTSandbox()
        let w = sb.base + "/wt"
        try sb.addWorktree(w, branch: "wt")
        try sb.write("README.md", "STAGED VERSION\n", in: w)
        try sb.git(["add", "README.md"], in: w)
        try sb.write("README.md", "worktree version\n", in: w)
        let n = try node(sb, w)
        let folder = try WorktreeCleanupCore.backup(n, repoRoot: sb.repo, into: URL(fileURLWithPath: sb.base + "/backups"))
        let staged = folder.path + "/wt.staged.diff", plain = folder.path + "/wt.diff"
        expect(wtExists(staged) && (text(staged) ?? "").contains("STAGED VERSION"), "the staged version is kept, got \(files(under: folder.path))")

        // Restore in a fresh clone: the staged patch into the index, the worktree patch into the files.
        let clone = sb.base + "/clone"
        try sb.git(["clone", "-q", "-b", "main", sb.repo, clone], in: sb.base)
        expect(wtRun("/usr/bin/git", ["apply", "--cached", staged], cwd: clone).status == 0, "staged patch applies")
        expect(wtRun("/usr/bin/git", ["apply", plain], cwd: clone).status == 0, "worktree patch applies")
        expect(wtRun("/usr/bin/git", ["show", ":README.md"], cwd: clone).out == "STAGED VERSION\n", "index restored")
        expect(text(clone + "/README.md") == "worktree version\n", "worktree restored")

        let identity = WorktreeCleanupCore.BackupIdentity(repository: sb.repo, worktree: wtReal(w), branch: "wt")
        expect(WorktreeCleanupCore.verifyBackup(folder, repo: sb.repo, identity: identity) == nil, "the backup checks out")
        let original = text(plain) ?? ""
        try Data(original.replacingOccurrences(of: "+worktree version", with: "+worktree VERSION").utf8).write(to: URL(fileURLWithPath: plain))
        expect(fileSize(plain) == original.utf8.count, "fixture: same size")
        expect(WorktreeCleanupCore.verifyBackup(folder, repo: sb.repo, identity: identity) != nil, "a changed patch fails the check")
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
        expect(WorktreeCleanupCore.remove(nur, repoRoot: sb.repo, confirmedUnique: true, busyDirs: []) != nil, "refuse")
        expect(ngh.verdict == .foreignNested(ghdep), "a checkout inside node_modules/.cache is found, \(describe(ngh))")
        if case .error(let m) = ndeep.verdict { expect(m.contains("too deep"), "the message says too deep, got \(m)") }
        else { expect(false, "too deep blocks, \(describe(ndeep))") }
    }

    // R5-6. Saving the lane config while a scan runs queues one rescan for when it ends.
    static func r5_6LaneConfigSaveDuringScanQueuesRescan() {
        var q = PendingRescan()
        expect(q.request(canRun: false) == false && q.pending, "busy: the rescan waits")
        expect(q.becameIdle(canRun: false) == false && q.pending, "still busy: keeps waiting")
        expect(q.becameIdle(canRun: true) == true && !q.pending, "idle: runs once")
        expect(q.becameIdle(canRun: true) == false, "and only once")
        expect(q.request(canRun: true) == true && !q.pending, "idle at once: runs now")
    }
}

// MARK: - Sixth review round (XCTest only)

extension WTCases {
    // R6-1. The file mode is part of what a backup restores: a backup with deploy.sh (and a tracked file) at 755 is
    // not covered by a newer one with the same content at 644. A later backup identical to the first does cover it.
    static func r6_1RetentionComparesFileMode() throws {
        let sb = try WTSandbox()
        let backups = URL(fileURLWithPath: sb.base + "/backups")
        let w = sb.base + "/wt"
        try sb.addWorktree(w, branch: "wt")
        try sb.write("deploy.sh", "#!/bin/sh\necho deploy\n", in: w)
        try sb.write("README.md", "#!/bin/sh\necho readme\n", in: w)
        chmod(w + "/deploy.sh", 0o755); chmod(w + "/README.md", 0o755)
        let first = try WorktreeCleanupCore.backup(try node(sb, w), repoRoot: sb.repo, into: backups)
        chmod(w + "/deploy.sh", 0o644); chmod(w + "/README.md", 0o644)
        let second = try WorktreeCleanupCore.backup(try node(sb, w), repoRoot: sb.repo, into: backups)
        expect(wtExists(first.path), "the 755 backup is not covered by a 644 one")
        chmod(w + "/deploy.sh", 0o755); chmod(w + "/README.md", 0o755)
        _ = try WorktreeCleanupCore.backup(try node(sb, w), repoRoot: sb.repo, into: backups)
        expect(!wtExists(first.path) && wtExists(second.path), "an identical 755 backup covers the first, the 644 one stays")
    }

    // R6-2. A commit a remote-tracking branch reaches is not safe to drop from refs/cala-backups (a fetch can move
    // or delete that branch): the older backup and its ref stay.
    static func r6_2RemoteTrackingRefsDoNotCount() throws {
        let sb = try WTSandbox()
        let backups = URL(fileURLWithPath: sb.base + "/backups")
        let w = sb.base + "/keep"
        try sb.addWorktree(w, detach: true)
        try sb.write("a.txt", "first\n", in: w)
        try sb.git(["add", "a.txt"], in: w)
        try sb.git(["commit", "-q", "-m", "first"], in: w)
        let t1 = try sb.head(in: w)
        try sb.write("notes.txt", "draft\n", in: w)
        let first = try WorktreeCleanupCore.backup(try node(sb, w), repoRoot: sb.repo, into: backups)
        let ref = "refs/cala-backups/keep-" + String(t1.prefix(8))
        try sb.git(["update-ref", "refs/remotes/origin/pushed", t1])
        let n2 = try node(sb, w)
        expect(n2.orphanCommits == 0, "fixture: on a remote, the commit is no orphan any more")
        _ = try WorktreeCleanupCore.backup(n2, repoRoot: sb.repo, into: backups)
        expect(wtExists(first.path) && refValue(sb, ref) == t1, "the older backup and its ref stay")
    }

    // R6-3. Verification runs git without hooks and without split-index files, even when the repository asks for them.
    static func r6_3VerificationRunsNoHooksAndWritesNoSharedIndex() throws {
        let sb = try WTSandbox()
        let w = sb.base + "/wt"
        try sb.addWorktree(w, branch: "wt")
        try sb.write("README.md", "staged\n", in: w)
        try sb.git(["add", "README.md"], in: w)
        try sb.write("README.md", "changed again\n", in: w)
        try sb.git(["config", "core.splitIndex", "true"])
        let marker = sb.base + "/hook-ran"
        try sb.write(".git/hooks/post-index-change", "#!/bin/sh\necho ran >> '\(marker)'\n")
        chmod(sb.repo + "/.git/hooks/post-index-change", 0o755)
        func sharedIndexes() -> [String] {
            (FileManager.default.enumerator(atPath: sb.repo + "/.git")?.allObjects as? [String] ?? [])
                .filter { ($0 as NSString).lastPathComponent.hasPrefix("sharedindex.") }.sorted()
        }
        let before = sharedIndexes()
        let folder = try WorktreeCleanupCore.backup(try node(sb, w), repoRoot: sb.repo, into: URL(fileURLWithPath: sb.base + "/backups"))
        expect(wtExists(folder.path + "/wt.staged.diff"), "fixture: the verification replayed a staged patch")
        expect(!wtExists(marker), "no hook ran: \(text(marker) ?? "")")
        expect(sharedIndexes() == before, "no sharedindex file written, before \(before) after \(sharedIndexes())")
    }
}

// MARK: - XCTest

final class WorktreeCleanupCoreTests: XCTestCase {
    override func tearDown() {
        WTSandbox.cleanupAll()
        super.tearDown()
    }

    func testVerdictProperties() { WTCases.case0VerdictProperties() }
    func testCase1CleanAndMergedIsRemovable() throws { try WTCases.case1CleanMerged() }
    func testCase2DetachedOnAncestorOfMainIsCleanMerged() throws { try WTCases.case2DetachedOnAncestor() }
    func testCase3NestedWorktreesGroupVerdictOrderAndRemoval() throws { try WTCases.case3Nested() }
    func testCase4OnlyLaneConfigIdenticalAndGeneratedIsDisposable() throws { try WTCases.case4Disposable() }
    func testCase5UniqueCodeNeedsConfirmationAndBackupRecovers() throws { try WTCases.case5UniqueAndBackup() }
    func testCase6LockedWorktreeIsNeverRemoved() throws { try WTCases.case6Locked() }
    func testCase7PruneOnlyGivenSafeEntriesAndSkipsUnmountedVolumes() throws { try WTCases.case7Prunable() }
    func testCase8IgnoredOutsideGeneratedListAndUntrackedDistAreUnique() throws { try WTCases.case8UniqueIgnoredAndUntracked() }
    func testCase8OrphanCommitIsUniqueAndBackupCreatesRef() throws { try WTCases.case8OrphanCommit() }
    func testCase8ForeignNestedRepoBlocks() throws { try WTCases.case8ForeignNested() }
    func testBusyDirectoriesBlockTheGroup() throws { try WTCases.caseBusy() }
    func testCase9ReclaimableBytesCountsHardLinksOnceAndSkipsOutsideLinks() throws { try WTCases.case9ReclaimableBytes() }

    // Review regressions.
    func testFix1ForeignRepoInsideGeneratedFolderBlocks() throws { try WTCases.r1ForeignInsideGenerated() }
    func testFix2CleanWorktreeIsRemovedWithoutForce() throws { try WTCases.r2CleanRemovedWithoutForce() }
    func testFix2ContentChangedSinceScanRefuses() throws { try WTCases.r2ChangedContentSinceScanRefuses() }
    func testFix3SkipWorktreeAndAssumeUnchangedEditsAreUnique() throws { try WTCases.r3HiddenTrackedEditsAreUnique() }
    func testFix4GeneratedOnlyByUnambiguousNameOrIgnoredEntryItself() throws { try WTCases.r4GeneratedByName() }
    func testFix5UnknownBusyDirectoriesRemoveNothing() throws { try WTCases.r5UnknownBusyRemovesNothing() }
    func testFix6PruneKeepsOrphanCommitsInBackupRef() throws { try WTCases.r6PruneKeepsOrphanCommits() }
    func testFix7LineCountsDoNotFollowSymlinksOrReadLargeFiles() throws { try WTCases.r7LineCountsSafe() }
    func testFix8BackupDiffAppliesWhateverTheDiffConfig() throws { try WTCases.r8BackupDiffIgnoresUserConfig() }
    func testFix9StatusReadWarningIsAnError() throws { try WTCases.r9UnreadableFolderIsError() }
    func testFix10ReflogOnlyCommitsAreOrphans() throws { try WTCases.r10ReflogOrphans() }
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
    func testRound4Fix4ConfiguredLaneConfigPaths() throws { try WTCases.r4_4ConfiguredLaneConfigPaths() }
    func testRound4Fix5RedundantOlderBackupIsDeleted() throws { try WTCases.r5_1eRedundantOlderBackupIsDeleted() }

    // Fifth review round.
    func testRound5Fix1aPartialGroupRemovalKeepsTheGroupBackup() throws { try WTCases.r5_1aPartialGroupRemovalKeepsTheGroupBackup() }
    func testRound5Fix1bReusedLaneKeepsEarlierSessionBackup() throws { try WTCases.r5_1bReusedLaneKeepsEarlierSessionBackup() }
    func testRound5Fix1cDetachedReuseKeepsBackupAndRef() throws { try WTCases.r5_1cDetachedReuseKeepsBackupAndRef() }
    func testRound5Fix1dEmptyBackupReplacesNothing() throws { try WTCases.r5_1dEmptyBackupReplacesNothing() }
    func testRound5Fix1fFolderThatCannotBeDeletedKeepsItsRefs() throws { try WTCases.r5_1fFolderThatCannotBeDeletedKeepsItsRefs() }
    func testRound5Fix2UserLanePathsOnlyForUnstagedEdits() throws { try WTCases.r5_2UserLanePathsOnlyForUnstagedEdits() }
    func testRound5Fix3DependencyMetadataDoesNotBlock() throws { try WTCases.r5_3DependencyMetadataDoesNotBlock() }
    func testRound5Fix4BackupKeepsStagedVersionAndCheckIsIndependent() throws { try WTCases.r5_4BackupKeepsStagedVersionAndCheckIsIndependent() }
    func testRound5Fix5DependencyCheckoutLowFindings() throws { try WTCases.r5_5DependencyCheckoutLowFindings() }
    func testRound5Fix6LaneConfigSaveDuringScanQueuesRescan() { WTCases.r5_6LaneConfigSaveDuringScanQueuesRescan() }

    // Sixth review round.
    func testRound6Fix1RetentionComparesFileMode() throws { try WTCases.r6_1RetentionComparesFileMode() }
    func testRound6Fix2RemoteTrackingRefsDoNotCount() throws { try WTCases.r6_2RemoteTrackingRefsDoNotCount() }
    func testRound6Fix3VerificationRunsNoHooksAndWritesNoSharedIndex() throws { try WTCases.r6_3VerificationRunsNoHooksAndWritesNoSharedIndex() }
}
