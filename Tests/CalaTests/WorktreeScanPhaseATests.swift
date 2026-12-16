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

    func testManagedGitIsSkippedOnlyByDisplayCapture() throws {
        let sandbox = try WTSandbox()
        let pipe = Pipe()
        var actions: posix_spawn_file_actions_t?
        XCTAssertEqual(posix_spawn_file_actions_init(&actions), 0)
        defer { posix_spawn_file_actions_destroy(&actions) }
        XCTAssertEqual(posix_spawn_file_actions_adddup2(&actions, pipe.fileHandleForReading.fileDescriptor, STDIN_FILENO), 0)
        XCTAssertEqual(posix_spawn_file_actions_addclose(&actions, pipe.fileHandleForWriting.fileDescriptor), 0)
        var argv = ["/usr/bin/git", "-C", sandbox.repo, "hash-object", "--stdin"].map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        XCTAssertEqual(posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0), 0)
        var envp: [UnsafeMutablePointer<CChar>?] = [nil]
        let (pid, status) = WorktreeProcessUsage.spawn("/usr/bin/git") {
            posix_spawn(&$0, "/usr/bin/git", &actions, nil, &argv, &envp)
        }
        XCTAssertEqual(status, 0)
        guard status == 0 else { return }
        defer {
            pipe.fileHandleForWriting.closeFile()
            kill(pid, SIGTERM)
            var status: Int32 = 0
            while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
        }
        let identity = try XCTUnwrap(WorktreeProcessUsage.Identity.read(pid))
        XCTAssertEqual(identity.parentPID, getpid())
        XCTAssertTrue(WorktreeProcessUsage.isManagedGit(pid, identity: identity))
        var reused = identity
        reused.parentPID = 1
        XCTAssertFalse(WorktreeProcessUsage.isManagedGit(pid, identity: reused))
        let wrongStart = WorktreeProcessUsage.Identity(uid: identity.uid, seconds: identity.seconds + 1,
            microseconds: identity.microseconds, executable: identity.executable, parentPID: getpid())
        XCTAssertFalse(WorktreeProcessUsage.isManagedGit(pid, identity: wrongStart))

        let deadline = ProcessInfo.processInfo.systemUptime + 2
        var liveOwner: WorktreeProcessUsage.Owner?
        repeat {
            liveOwner = WorktreeProcessUsage.capture(pids: [pid])?.owner(in: sandbox.repo)
            if liveOwner == nil { usleep(10_000) }
        } while liveOwner == nil && ProcessInfo.processInfo.systemUptime < deadline
        XCTAssertEqual(liveOwner?.pid, pid)
        XCTAssertEqual(liveOwner?.parentPID, getpid())
        XCTAssertNil(WorktreeProcessUsage.capture(ignoreManagedGit: true, pids: [pid])?.owner(in: sandbox.repo))

        let daemon = WorktreeProcessUsage.Owner(pid: pid, name: "git", identity: identity, isGitFSMonitor: true)
        XCTAssertTrue(daemon.label.contains("fsmonitor"))
        XCTAssertNotEqual(daemon.label, liveOwner?.label)
    }

    func testGitIdentityMismatchKeepsLiveOwnerWithoutSignallingIdentity() throws {
        let sandbox = try WTSandbox()
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["60"]
        child.currentDirectoryURL = URL(fileURLWithPath: sandbox.repo)
        try child.run()
        defer { child.terminate(); child.waitUntilExit() }
        let snapshot = try XCTUnwrap(WorktreeProcessUsage.capture(ignoreManagedGit: true, pids: [child.processIdentifier],
                                                                 executable: { _ in "/fixture/git" }))
        let owner = try XCTUnwrap(snapshot.owner(in: sandbox.repo))
        XCTAssertEqual(owner.pid, child.processIdentifier)
        XCTAssertNil(owner.identity)
        XCTAssertFalse(owner.canTerminate)
    }

    func testIgnoredLossSummaryKeepsExactConfirmationPaths() throws {
        let sandbox = try WTSandbox()
        let path = sandbox.base + "/copy"
        try sandbox.write(".gitignore", "node_modules/\n.next/\npackages/app/local.txt\n.env\n")
        for parent in ["", "packages/app/"] {
            try sandbox.write(parent + "package.json", #"{"name":"fixture","dependencies":{}}"#)
            try sandbox.write(parent + "package-lock.json", #"{"name":"fixture","lockfileVersion":3,"packages":{}}"#)
        }
        try sandbox.commit("ignore and lock dependencies")
        try sandbox.addWorktree(path, branch: "copy")
        let names = ["node_modules/one.js", "node_modules/two.js", "packages/app/.next/out", "packages/app/local.txt", ".env"]
        for name in names { try sandbox.write(name, "data", in: path) }
        let scan = WorktreeCleanupCore.scan(repoRoot: sandbox.repo, busyDirs: [], readOnly: true, pinInventory: false)
        var node = try XCTUnwrap(scan.roots.first)
        WorktreeCleanupCore.previewDeletion(&node, isCancelled: { false })
        let row = WorktreeRow(repoRoot: sandbox.repo, mainBranch: scan.mainBranch, node: node)
        XCTAssertEqual(row.ignoredLossSummary.folders, [
            .init(path: "node_modules", count: 2, regenerable: true, regenerableCount: 2),
            .init(path: "packages", count: 2, regenerable: false, regenerableCount: 1),
        ])
        XCTAssertEqual(row.ignoredLossSummary.explicitPaths, [Data(".env".utf8), Data("packages/app/local.txt".utf8)])
        XCTAssertEqual(Set(node.regenerable.map(\.path)), Set([path + "/node_modules", path + "/packages/app/.next"]))
        XCTAssertTrue(node.regenerable.allSatisfy { $0.verifiedLock && $0.pinnedInventory == nil && $0.projectPermission == nil })
        XCTAssertTrue(node.regenerable.allSatisfy { ($0.previewAllocatedBytes ?? 0) > 0 })
        try sandbox.write("package-lock.json", #"{"name":"changed"}"#, in: path)
        let scanWithDirtyLock = WorktreeCleanupCore.scan(repoRoot: sandbox.repo, busyDirs: [], readOnly: true, pinInventory: false)
        var dirty = try XCTUnwrap(scanWithDirtyLock.roots.first)
        WorktreeCleanupCore.previewDeletion(&dirty, isCancelled: { false })
        XCTAssertEqual(dirty.ignoredLossSummary.rebuildFolders, ["packages/app/.next"])
        XCTAssertTrue(dirty.ignoredLossSummary.explicitPaths.contains(Data("node_modules/one.js".utf8)))
        let confirmation = CleanupConfirmation(offers: [], worktrees: [row], total: .init(freed: 0))
        for name in names {
            XCTAssertTrue(confirmation.items.first?.details.joined(separator: "\n").contains(name) == true)
        }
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
