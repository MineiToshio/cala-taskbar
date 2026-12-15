import Darwin
import XCTest
@testable import Cala

final class WorktreeScanPhaseATests: XCTestCase {
    override func tearDown() {
        WTSandbox.cleanupAll()
        super.tearDown()
    }

    func testGlobalLFSWithoutGitLFSOnlyAffectsPathsUsingTheDriver() throws {
        let sandbox = try WTSandbox()
        let path = sandbox.base + "/work"
        try sandbox.write(".gitattributes", "*.bin filter=lfs\n")
        try sandbox.commit("attributes")
        try sandbox.addWorktree(path, branch: "work")
        let global = sandbox.base + "/gitconfig"
        try "[filter \"lfs\"]\n\tprocess = git-lfs filter-process\n\trequired = true\n".write(
            toFile: global, atomically: true, encoding: .utf8)
        let previousGlobal = ProcessInfo.processInfo.environment["GIT_CONFIG_GLOBAL"]
        setenv("GIT_CONFIG_GLOBAL", global, 1)
        defer {
            if let previousGlobal { setenv("GIT_CONFIG_GLOBAL", previousGlobal, 1) }
            else { unsetenv("GIT_CONFIG_GLOBAL") }
        }

        func classify() throws -> WorktreeRow {
            let scan = WorktreeCleanupCore.scan(repoRoot: sandbox.repo, busyDirs: [], readOnly: true, pinInventory: false)
            let node = try XCTUnwrap(scan.roots.first)
            return WorktreeRow(repoRoot: sandbox.repo, mainBranch: scan.mainBranch, node: node, agentManaged: true)
        }
        let noLFS = try classify()
        XCTAssertEqual(noLFS.verdict, .cleanMerged)
        XCTAssertNil(noLFS.node.filterReview)
        XCTAssertFalse(noLFS.isUnverified)

        try sandbox.write("asset.bin", "local content", in: path)
        let disabled = ["-c", "filter.lfs.process=", "-c", "filter.lfs.required=false"]
        try sandbox.git(disabled + ["add", "asset.bin"], in: path)
        try sandbox.git(disabled + ["commit", "-m", "Add a filtered asset"], in: path)
        let withLFS = try classify()
        XCTAssertFalse(withLFS.isUnverified)
        let filter = try XCTUnwrap(withLFS.node.filterReview)
        XCTAssertEqual(filter.driver, "lfs")
        XCTAssertEqual(filter.count, 1)
        XCTAssertFalse(withLFS.preselectedForCleanup(now: .distantFuture))
        XCTAssertTrue(filter.text.contains("1"))
        let available = WorktreeGit.searchPath(ProcessInfo.processInfo.environment["PATH"]).split(separator: ":").contains {
            access(String($0) + "/git-lfs", X_OK) == 0
        }
        XCTAssertEqual(filter.missingLFS, !available)
        if !available { XCTAssertTrue(filter.text.contains("git-lfs")) }
    }

    func testProcessSnapshotFindsChildCWDAndVnodeAndExcludesCala() throws {
        let sandbox = try WTSandbox()
        let cwd = sandbox.base + "/cwd", openFile = sandbox.base + "/open"
        let empty = sandbox.base + "/empty", own = sandbox.base + "/own"
        try sandbox.addWorktree(cwd, branch: "cwd")
        for path in [openFile, empty, own] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
        }
        try "kept open".write(toFile: openFile + "/data", atomically: true, encoding: .utf8)
        try "own handle".write(toFile: own + "/data", atomically: true, encoding: .utf8)
        let ownFD = open(own + "/data", O_RDONLY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(ownFD, 0)
        defer { if ownFD >= 0 { close(ownFD) } }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["60"]
        child.currentDirectoryURL = URL(fileURLWithPath: cwd)
        let descriptor = try FileHandle(forReadingFrom: URL(fileURLWithPath: openFile + "/data"))
        child.standardInput = descriptor
        try child.run()
        defer {
            child.terminate()
            child.waitUntilExit()
            try? descriptor.close()
        }

        let start = ProcessInfo.processInfo.systemUptime
        let snapshot = try XCTUnwrap(WorktreeProcessUsage.capture(pids: [getpid(), child.processIdentifier]))
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        print(String(format: "worktree process snapshot %.3f s", elapsed))
        // The scan now includes all vnode-backed VM regions, even with closed FDs.
        XCTAssertLessThan(elapsed, 2)
        let owner = try XCTUnwrap(snapshot.owner(in: cwd))
        XCTAssertEqual(owner.pid, child.processIdentifier)
        XCTAssertEqual(owner.name, "sleep")
        XCTAssertEqual(snapshot.owner(in: openFile), owner)
        XCTAssertNil(snapshot.owner(in: own))
        XCTAssertNil(snapshot.owner(in: empty))
    }

    func testWatcherNamesAreExcluded() {
        for name in ["mds", "mds_stores", "mdworker_shared", "fseventsd"] {
            XCTAssertTrue(WorktreeProcessUsage.isWatcher(name, arguments: []))
        }
        XCTAssertTrue(WorktreeProcessUsage.isWatcher("git", arguments: ["git", "fsmonitor--daemon", "run"]))
        XCTAssertTrue(WorktreeProcessUsage.isWatcher("git", arguments: ["git", "-C", "/fixture", "fsmonitor--daemon", "run"]))
        XCTAssertFalse(WorktreeProcessUsage.isWatcher("git", arguments: ["git", "status", "fsmonitor--daemon"]))
        XCTAssertFalse(WorktreeProcessUsage.isWatcher("node", arguments: ["node", "fsmonitor--daemon"]))
    }

    func testDirtyVerdictWinsOverUnknownProcessUsage() throws {
        let sandbox = try WTSandbox()
        let path = sandbox.base + "/dirty"
        try sandbox.addWorktree(path, branch: "dirty")
        try sandbox.write("draft.txt", "draft", in: path)
        let scan = WorktreeCleanupCore.scan(repoRoot: sandbox.repo, busyDirs: nil, readOnly: true, pinInventory: false)
        let row = WorktreeRow(repoRoot: sandbox.repo, mainBranch: scan.mainBranch, node: try XCTUnwrap(scan.roots.first),
                             usageUnknown: true)
        XCTAssertEqual(row.verdict, .unique)
        XCTAssertTrue(row.isUnverified)
        XCTAssertEqual(row.warning, tx("Unsaved changes", "Cambios sin guardar"))
        XCTAssertEqual(row.verificationReason, WorktreeVerificationIssue(.processes, .unavailable).text)
    }

    func testDubiousOwnershipIsAUserFacingReason() {
        let reason = WorktreeVerificationIssue(git: .status, stderr: "fatal: detected dubious ownership in repository at '/fixture/private'\n")
        XCTAssertEqual(reason.cause, .otherUser)
        XCTAssertTrue(reason.text.contains(tx("another user", "otro usuario")))
        XCTAssertFalse(reason.text.contains("/fixture/private"))
    }

    func testThirtyWorktreesClassifyWithinBudgetWithoutInventories() throws {
        let sandbox = try WTSandbox()
        for index in 0..<30 {
            try sandbox.addWorktree(sandbox.base + "/work-\(index)", branch: "task-\(index)")
        }
        let start = ProcessInfo.processInfo.systemUptime
        let scan = WorktreeCleanupCore.scan(repoRoot: sandbox.repo, busyDirs: [], readOnly: true, pinInventory: false)
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        print(String(format: "worktree classification 30 rows %.3f s", elapsed))
        XCTAssertEqual(scan.roots.count, 30)
        XCTAssertTrue(scan.roots.allSatisfy { $0.verdict == .cleanMerged && $0.pinnedInventory == nil })
        XCTAssertLessThan(elapsed, 10)
    }
}
