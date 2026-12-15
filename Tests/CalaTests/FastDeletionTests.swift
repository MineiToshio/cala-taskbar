import Darwin
import XCTest
@testable import Cala

final class FastDeletionTests: XCTestCase {
    override func tearDown() {
        WTSandbox.cleanupAll()
        super.tearDown()
    }

    private func child(in path: String) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["60"]
        process.currentDirectoryURL = URL(fileURLWithPath: path)
        try process.run()
        addTeardownBlock {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        return process
    }

    private func scan(_ sb: WTSandbox, usage: WorktreeProcessUsage) throws -> WorktreeRow {
        let f = try CleanupShardFixture()
        defer { try? f.remove() }
        var context = f.context(projects: [.init(repoRoot: sb.repo, origins: [.userFolders])])
        context.scanUsage = CleanupLookup { usage }
        let result = CleanupModel.scanRepos(context, engine: CleanupEngine(sources: [WorktreeMeasurementSource()]),
            logURL: URL(fileURLWithPath: sb.base + "/log"), readOnly: true, liveProcesses: true)
        return try XCTUnwrap(result.rows.first)
    }

    func testConfirmedChildIsNamedAndTerminatedAndSafeCannotKill() throws {
        let sb = try WTSandbox(), wt = sb.base + "/topic"
        try sb.addWorktree(wt, branch: "topic")
        let process = try child(in: wt), pid = process.processIdentifier
        let usage = try XCTUnwrap(WorktreeProcessUsage.capture(pids: [pid]))
        let row = try scan(sb, usage: usage)
        XCTAssertFalse(CleanupItem.worktree(row).visible(in: .safe))
        XCTAssertTrue(CleanupItem.worktree(row).visible(in: .all))
        XCTAssertTrue(row.warning?.contains("sleep (pid \(pid))") == true)
        let model = CleanupModel()
        model.filter = .all
        model.worktrees = [row]
        model.toggleAllSelection()
        let confirmation = try XCTUnwrap(model.requestRemoval())
        let notice = try XCTUnwrap(confirmation.processQuitNotice)
        XCTAssertTrue(notice.hasPrefix(tx("Cala will quit sleep (pid \(pid))", "Cala cerrará sleep (pid \(pid))")))
        XCTAssertTrue(notice.contains(row.displayName))
        let plan = model.worktreePlan, log = URL(fileURLWithPath: sb.base + "/log")
        XCTAssertTrue(WorktreeRemoval.runLive(plan, snapshot: usage, allowTermination: false, recoveryLog: log).removed.isEmpty)
        XCTAssertTrue(process.isRunning)
        var mixed = plan
        mixed.deletions[0].processUsers.insert(.init(pid: 1, name: "launchd"))
        XCTAssertNil(CleanupConfirmation(offers: [], worktrees: mixed.deletions, total: .init(freed: 0)).processQuitNotice)
        XCTAssertTrue(WorktreeRemoval.runLive(mixed, snapshot: usage, allowTermination: true, recoveryLog: log).removed.isEmpty)
        XCTAssertTrue(process.isRunning)
        let result = WorktreeRemoval.runLive(plan, snapshot: WorktreeProcessUsage.capture(pids: [pid]),
                                             allowTermination: true, recoveryLog: log)
        XCTAssertEqual(result.removed, [wt], result.problems.joined())
        XCTAssertFalse(wtExists(wt))
        XCTAssertFalse(process.isRunning)
        if !process.isRunning { XCTAssertEqual(process.terminationStatus, SIGTERM) }
    }

    func testUnreadableExecutableStillInspectsCWDAndDoesNotBlockUnrelatedWorktree() throws {
        let sb = try WTSandbox(), wt = sb.base + "/topic"
        try sb.addWorktree(wt, branch: "topic")
        let process = try child(in: sb.repo)
        let usage = try XCTUnwrap(WorktreeProcessUsage.capture(pids: [process.processIdentifier], executable: { _ in "" }))
        XCTAssertFalse(usage.ownInspectionFailed)
        let owner = try XCTUnwrap(usage.owner(in: sb.repo))
        XCTAssertFalse(owner.canTerminate)
        XCTAssertFalse(WorktreeProcessUsage.terminate([owner]))
        let row = try scan(sb, usage: usage)
        XCTAssertEqual(WorktreeRemoval.approvedUsage(row, snapshot: usage), [])
        XCTAssertTrue(process.isRunning)
    }

    func testSurvivorReceivesKillAfterGracePeriod() throws {
        let sb = try WTSandbox()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "trap '' TERM && exec /bin/sleep 60"]
        process.currentDirectoryURL = URL(fileURLWithPath: sb.repo)
        try process.run()
        let pid = process.processIdentifier
        defer {
            if process.isRunning { _ = kill(pid, SIGKILL) }
            process.waitUntilExit()
        }
        for _ in 0..<200 {
            if WorktreeProcessUsage.Identity.read(pid)?.executable == "/bin/sleep" { break }
            usleep(10_000)
        }
        let owner = try XCTUnwrap(WorktreeProcessUsage.capture(pids: [pid])?.owner(in: sb.repo))
        XCTAssertEqual(owner.identity?.executable, "/bin/sleep")
        let start = ProcessInfo.processInfo.systemUptime
        XCTAssertTrue(WorktreeProcessUsage.terminate([owner]))
        XCTAssertGreaterThanOrEqual(ProcessInfo.processInfo.systemUptime - start, 2)
        if !process.isRunning { XCTAssertEqual(process.terminationStatus, SIGKILL) }
    }

    func testReusedPIDAndProtectedIdentitiesAreNeverSignalled() throws {
        let sb = try WTSandbox()
        let process = try child(in: sb.repo)
        let pid = process.processIdentifier
        let id = try XCTUnwrap(WorktreeProcessUsage.Identity.read(pid))
        for (uid, seconds, path) in [(id.uid, id.seconds + 1, id.executable), (id.uid, id.seconds, "/bin/zsh"),
                                     (0, id.seconds, id.executable), (id.uid + 1, id.seconds, id.executable),
                                     (id.uid, id.seconds, "/System/Library/daemon")] {
            let fake = WorktreeProcessUsage.Identity(uid: uid, seconds: seconds, microseconds: id.microseconds, executable: path)
            XCTAssertFalse(WorktreeProcessUsage.terminate([.init(pid: pid, name: "sleep", identity: fake)]))
        }
        for protected in [getpid(), 1, 0] {
            XCTAssertFalse(WorktreeProcessUsage.Owner(pid: protected, name: "sleep", identity: id).canTerminate)
        }
        XCTAssertTrue(process.isRunning)
    }

    func testCacheClosesOnlyConfirmedUsersAndCapturesOnce() throws {
        let f = try CleanupShardFixture()
        defer { try? f.remove() }
        let root = try f.directory("Library/Developer/Xcode/DerivedData/App/Build")
        try Data([1]).write(to: URL(fileURLWithPath: root + "/output"))
        let a = try child(in: root), b = try child(in: root)
        let ids = [a.processIdentifier, b.processIdentifier]
        let usage = try XCTUnwrap(WorktreeProcessUsage.capture(pids: ids))
        var ctx = f.context()
        ctx.deferChecks = true
        ctx.scanUsage = CleanupLookup { usage }
        var calls = 0
        ctx.liveUsage = { calls += 1; return WorktreeProcessUsage.capture(pids: ids) }
        ctx.allowProcessTermination = true
        let engine = CleanupEngine(sources: [XcodeSource()])
        var found = [CleanupRow]()
        engine.discoverAll(ctx) { found = $0 }
        let row = try XCTUnwrap(found.first)
        XCTAssertFalse(CleanupItem.offer(row).visible(in: .safe))
        let notice = try XCTUnwrap(CleanupConfirmation(offers: [row], worktrees: [], total: .init(freed: 0)).processQuitNotice)
        for pid in ids { XCTAssertTrue(notice.contains("sleep (pid \(pid))")) }
        let result = try XCTUnwrap(engine.perform([row], ctx).first)
        XCTAssertTrue(result.done, result.problems.joined())
        XCTAssertEqual(calls, 1)
        XCTAssertFalse(a.isRunning || b.isRunning)
        XCTAssertFalse(wtExists(root + "/output"))
    }

    func testGitOnlyRestoreRejectsMissingBlob() throws {
        let sb = try WTSandbox(), wt = sb.base + "/topic"
        try sb.addWorktree(wt, branch: "topic")
        try sb.write("note", "unique", in: wt)
        _ = try WorktreeCleanupCore.snapshot(WTCases.node(sb, wt))
        let backup = try XCTUnwrap(CleanupBackups.list(repos: [sb.repo], trashLog: URL(fileURLWithPath: sb.base + "/log")).first)
        XCTAssertNil(backup.bundle)
        let id = try sb.git(["rev-parse", backup.ref + ":note"])
        try FileManager.default.removeItem(atPath: sb.repo + "/.git/objects/" + id.prefix(2) + "/" + id.dropFirst(2))
        XCTAssertThrowsError(try CleanupBackups.restoreAsBranch(backup).get())
    }

    func testTenThousandFilesComparedWithRM() throws {
        let sb = try WTSandbox(), wt = sb.base + "/topic", twin = sb.base + "/control"
        try sb.addWorktree(wt, branch: "topic")
        let f = try CleanupShardFixture()
        defer { try? f.remove() }
        let cache = try f.directory("Library/Developer/Xcode/DerivedData/App/Build")
        func populate(_ path: String) throws {
            for package in 0..<100 {
                let dir = path + "/node_modules/pkg-\(package)/lib"
                try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                for file in 0..<100 {
                    try Data("export default 1".utf8).write(to: URL(fileURLWithPath: dir + "/file-\(file).js"))
                }
            }
        }
        func now() -> Double { ProcessInfo.processInfo.systemUptime }
        func rm(_ path: String) throws -> Double {
            let start = now()
            let result = wtRun("/bin/rm", ["-rf", path])
            let seconds = now() - start
            XCTAssertEqual(result.status, 0, result.out)
            XCTAssertFalse(wtExists(path))
            return seconds
        }
        try populate(wt)
        try FileManager.default.copyItem(atPath: wt, toPath: twin)
        let row = try scan(sb, usage: WTSandbox.idleUsage)
        XCTAssertEqual(row.node.ignoredFiles, 10_000)
        let reference = try rm(twin)
        var startBackup = 0.0, endBackup = 0.0
        let start = now()
        let snapshot = WorktreeProcessUsage.capture(includeSelf: true)
        let capture = now() - start
        let outcome = WorktreeRemoval.runLive(.init(deletions: [row]), snapshot: snapshot, allowTermination: false,
            recoveryLog: URL(fileURLWithPath: sb.base + "/log"), progress: { update in
                if case let .phase(phase) = update {
                    if phase == .backingUp { startBackup = now() }
                    if phase == .deleting { endBackup = now() }
                }
            })
        let backup = endBackup - startBackup, deletion = now() - start - backup
        print(String(format: "10k worktree %.3fs (capture %.3fs), rm %.3fs, %.2fx, snapshot+bundle %.3fs",
                     deletion, capture, reference, deletion / reference, backup))
        XCTAssertEqual(outcome.removed, [wt], outcome.problems.joined())
        XCTAssertTrue(backup > 0 && backup < 1.5)
        XCTAssertLessThanOrEqual(deletion, reference * 1.5)

        try populate(cache)
        try FileManager.default.copyItem(atPath: cache, toPath: twin)
        let engine = CleanupEngine(sources: [XcodeSource()])
        var context = f.context()
        context.deferChecks = true
        var rows = [CleanupRow]()
        engine.discoverAll(context) { rows = $0 }
        XCTAssertEqual(rows.count, 1)
        let baseline = try rm(twin)
        context.liveUsage = { WorktreeProcessUsage.capture(includeSelf: true) }
        let cacheStart = now()
        let results = engine.performMeasured(rows, context)
        let duration = now() - cacheStart
        print(String(format: "10k cache %.3fs, rm %.3fs, %.2fx", duration, baseline, duration / baseline))
        XCTAssertTrue(try XCTUnwrap(results.first).result.done)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: cache).isEmpty)
        XCTAssertLessThanOrEqual(duration, baseline * 1.5)
    }
}
