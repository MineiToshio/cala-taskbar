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
        XCTAssertEqual(notice, tx("Cala will quit: sleep (unsaved work may be lost).", "Cala cerrará: sleep (se puede perder lo no guardado)."))
        let plan = model.worktreePlan, log = URL(fileURLWithPath: sb.base + "/log")
        XCTAssertTrue(WorktreeRemoval.runLive(plan, captureUsage: { usage }, allowTermination: false, recoveryLog: log).removed.isEmpty)
        XCTAssertTrue(process.isRunning)
        var mixed = plan
        mixed.deletions[0].processUsers.insert(.init(pid: 1, name: "launchd"))
        XCTAssertNil(CleanupConfirmation(offers: [], worktrees: mixed.deletions, total: .init(freed: 0)).processQuitNotice)
        XCTAssertTrue(WorktreeRemoval.runLive(mixed, captureUsage: { usage }, allowTermination: true, recoveryLog: log).removed.isEmpty)
        XCTAssertTrue(process.isRunning)
        let result = WorktreeRemoval.runLive(plan, captureUsage: { WorktreeProcessUsage.capture(pids: [pid]) },
                                             allowTermination: true, recoveryLog: log)
        XCTAssertEqual(result.removed, [wt], result.problems.joined())
        XCTAssertFalse(wtExists(wt))
        XCTAssertFalse(process.isRunning)
        if !process.isRunning { XCTAssertEqual(process.terminationStatus, SIGTERM) }
    }

    func testRedirectedWorktreeCannotSignalUnapprovedProcess() throws {
        let sb = try WTSandbox(), path = sb.base + "/topic"
        let other = sb.base + "/unapproved"
        try sb.addWorktree(path, branch: "topic")
        try FileManager.default.createDirectory(atPath: other, withIntermediateDirectories: true)
        let approved = try child(in: path), unapproved = try child(in: other)
        let snapshot = try XCTUnwrap(WorktreeProcessUsage.capture(pids: [approved.processIdentifier, unapproved.processIdentifier]))
        let row = try scan(sb, usage: snapshot)
        XCTAssertEqual(row.processUsers.map(\.pid), [approved.processIdentifier])
        var redirected = false
        let result = WorktreeRemoval.runLive(.init(deletions: [row]), captureUsage: { snapshot }, allowTermination: true,
            recoveryLog: URL(fileURLWithPath: sb.base + "/log"), progress: { update in
                guard case .phase(.checking) = update, !redirected else { return }
                do {
                    try FileManager.default.moveItem(atPath: path, toPath: sb.base + "/original")
                    try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: other)
                    redirected = true
                } catch { XCTFail("Could not redirect fixture: \(error)") }
            })
        XCTAssertTrue(redirected)
        XCTAssertTrue(result.removed.isEmpty)
        XCTAssertTrue(unapproved.isRunning)
        XCTAssertTrue(approved.isRunning)
    }

    func testWorktreeOpenedDuringPreviousBackupIsKept() throws {
        let sb = try WTSandbox()
        let first = sb.base + "/first", second = sb.base + "/second"
        try sb.addWorktree(first, branch: "first")
        try sb.addWorktree(second, branch: "second")
        let rows = try [first, second].map { path in
            WorktreeRow(repoRoot: sb.repo, mainBranch: "main", node: try WTCases.node(sb, path))
        }
        var process: Process?
        let outcome = WorktreeRemoval.runLive(.init(deletions: rows), captureUsage: {
            guard let process else { return WTSandbox.idleUsage }
            return WorktreeProcessUsage.capture(pids: [process.processIdentifier])
        }, allowTermination: true, recoveryLog: URL(fileURLWithPath: sb.base + "/log"), progress: { update in
            if case .phase(.backingUp) = update, process == nil {
                do { process = try self.child(in: second) }
                catch { XCTFail("Could not start fixture process: \(error)") }
            }
        })
        XCTAssertEqual(outcome.removed, [first], outcome.problems.joined())
        XCTAssertTrue(outcome.problems.contains { $0.contains("second") })
        XCTAssertTrue(wtExists(second))
        XCTAssertTrue(try XCTUnwrap(process).isRunning)
    }

    func testWorktreeOpenedDuringItsOwnBackupIsKeptBeforeUnlink() throws {
        let sb = try WTSandbox(), path = sb.base + "/topic"
        try sb.addWorktree(path, branch: "topic")
        let row = WorktreeRow(repoRoot: sb.repo, mainBranch: "main", node: try WTCases.node(sb, path))
        let item = CleanupDeletionRun.Item(id: path, name: row.displayName, path: path)
        let run = CleanupDeletionRun(items: [item], logger: { _ in })
        var process: Process?
        let outcome = WorktreeRemoval.runLive(.init(deletions: [row]), captureUsage: {
            guard let process else { return WTSandbox.idleUsage }
            return WorktreeProcessUsage.capture(pids: [process.processIdentifier])
        }, allowTermination: true, recoveryLog: URL(fileURLWithPath: sb.base + "/log"), shouldStart: { _ in run.begin(item) }, progress: { update in
            run.report(update)
            if case .phase(.backingUp) = update, process == nil {
                do { process = try self.child(in: path) }
                catch { XCTFail("Could not start fixture process: \(error)") }
            }
        }, didFinish: { _, deleted, bytes, reason, keptBeforeUnlink in
            run.finish(deleted: deleted, bytes: bytes, reason: reason, kept: keptBeforeUnlink ? true : nil)
        })
        XCTAssertEqual(run.snapshot().kept, 1)
        XCTAssertEqual(run.snapshot().failed, 0)
        guard case .kept = run.snapshot().state(for: item) else { return XCTFail("The checkout should be shown as kept") }
        XCTAssertTrue(outcome.removed.isEmpty)
        XCTAssertEqual(outcome.deletedBytes[path], 0)
        XCTAssertFalse(outcome.problems.isEmpty)
        XCTAssertTrue(wtExists(path))
        XCTAssertTrue(try XCTUnwrap(process).isRunning)
    }

    func testCacheRootsShareFreshUsageAndCheckEachFolder() throws {
        for count in [1, 25] {
            let fixture = try DeveloperCleanupFixture()
            let roots = try (0..<count).map { try fixture.directory("cache/\($0)").path }
            for root in roots { try Data().write(to: URL(fileURLWithPath: root + "/file")) }
            let last = try XCTUnwrap(roots.last)
            let usage = WTSandbox.usage(at: last)
            var ctx = fixture.context(), captures = 0
            ctx.liveUsage = { captures += 1; return usage }
            let problems = CleanupFS.emptyContents(roots: roots, keep: [], context: ctx)
            XCTAssertEqual(captures, 1)
            XCTAssertEqual(problems.count, 1)
            XCTAssertTrue(wtExists(last + "/file"))
            XCTAssertFalse(roots.dropLast().contains { wtExists($0 + "/file") })
        }
    }

    func testCacheDoesNotReuseAnIncompleteProcessSnapshot() throws {
        let fixture = try DeveloperCleanupFixture()
        let roots = try ["one", "two", "three"].map { try fixture.directory($0).path }
        for root in roots { try Data().write(to: URL(fileURLWithPath: root + "/file")) }
        var ctx = fixture.context(), captures = 0
        ctx.liveUsage = {
            captures += 1
            if captures == 1 { return nil }
            if captures == 2 {
                return .init(owners: [:], watchers: [], inaccessible: 1, loginAccounts: [], ownInspectionFailed: true)
            }
            return WTSandbox.idleUsage
        }
        let problems = CleanupFS.emptyContents(roots: roots, keep: [], context: ctx)
        XCTAssertEqual(captures, 3)
        // The failed reading is repeated once, for the first folder. The third reading is good and shared.
        XCTAssertEqual(problems.count, 1)
        XCTAssertEqual(roots.map { wtExists($0 + "/file") }, [true, false, false])
    }

    func testProcessCaughtStartingIsReadAgain() throws {
        let fixture = try CleanupShardFixture()
        defer { try? fixture.remove() }
        let folder = try fixture.directory("folder")
        let user = try child(in: folder), pid = user.processIdentifier
        var readings = 0
        let settling: (pid_t, inout [proc_fdinfo]) -> Int? = { pid, fds in
            readings += 1
            if readings < 3 { errno = EINVAL; return nil }
            return WorktreeProcessUsage.descriptors(pid, &fds)
        }
        let usage = try XCTUnwrap(WorktreeProcessUsage.capture(pids: [pid], listDescriptors: settling))
        XCTAssertEqual(readings, 3)
        XCTAssertFalse(usage.ownInspectionFailed)
        XCTAssertEqual(usage.inaccessible, 0)
        XCTAssertEqual(usage.users(in: folder).map(\.pid), [pid])
        // One that stays unreadable still makes the capture unverifiable.
        let stuck = try XCTUnwrap(WorktreeProcessUsage.capture(pids: [pid], listDescriptors: { _, _ in errno = EINVAL; return nil }))
        XCTAssertTrue(stuck.ownInspectionFailed)
    }

    func testEngineRechecksUsageBeforeEachOffer() throws {
        let fixture = try CleanupShardFixture()
        defer { try? fixture.remove() }
        let first = try fixture.directory("first"), second = try fixture.directory("second")
        let rows = [first, second].map { path in
            CleanupRow(id: path, source: .xcode, title: path, detail: "", measureRoots: [path],
                       safety: .safe, recognized: true, autoMarkable: true, operation: .emptyContents(roots: [path], keep: []))
        }
        var process: Process?
        var performed: [String] = []
        let engine = CleanupEngine(sources: [UsageTestSource(execute: {
            performed.append($0.id)
            return .init(rowID: $0.id, done: true)
        })])
        var ctx = fixture.context()
        ctx.liveUsage = {
            guard let process else { return WTSandbox.idleUsage }
            return WorktreeProcessUsage.capture(pids: [process.processIdentifier])
        }
        let results = engine.performMeasured(rows, ctx, didFinish: { result in
            if result.result.rowID == first {
                do { process = try self.child(in: second) }
                catch { XCTFail("Could not start fixture process: \(error)") }
            }
        })
        XCTAssertEqual(performed, [first])
        XCTAssertEqual(results.map { $0.result.done }, [true, false])
        XCTAssertFalse(try XCTUnwrap(results.last).result.problems.isEmpty)
        XCTAssertTrue(try XCTUnwrap(process).isRunning)
    }

    private struct UsageTestSource: CleanupSource {
        let id = CleanupSourceID.xcode
        let execute: (CleanupRow) -> CleanupRunResult

        func discover(_ ctx: CleanupContext) -> [CleanupRow] { [] }
        func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? { nil }
        func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult { execute(row) }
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

    func testCacheClosesOnlyConfirmedUsersAndRechecksUse() throws {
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
        XCTAssertEqual(notice, tx("Cala will quit: sleep (2) (unsaved work may be lost).", "Cala cerrará: sleep (2) (se puede perder lo no guardado)."))
        let result = try XCTUnwrap(engine.perform([row], ctx).first)
        XCTAssertTrue(result.done, result.problems.joined())
        XCTAssertGreaterThan(calls, 1)
        XCTAssertFalse(a.isRunning || b.isRunning)
        XCTAssertFalse(wtExists(root + "/output"))
    }

    func testXcodeOpeningDuringCaptureKeepsApprovedHelperAlive() throws {
        let fixture = try CleanupShardFixture()
        defer { try? fixture.remove() }
        let folder = try fixture.directory("Library/Developer/Xcode/DerivedData/App/Build")
        let file = folder + "/output"
        try Data([1]).write(to: URL(fileURLWithPath: file))
        let helper = try child(in: folder)
        let usage = try XCTUnwrap(WorktreeProcessUsage.capture(pids: [helper.processIdentifier]))
        let apps = [RunningAppInfo(bundleID: "com.apple.dt.Xcode", name: "Xcode", executableName: "Xcode")]
        var openedDuringCapture = false
        let base = fixture.context()
        var ctx = CleanupContext(home: base.home, environment: base.environment, tools: base.tools,
            runner: base.runner, runningApps: [], ownBundleID: nil, busyPaths: { [] }, projects: [],
            now: base.now, isCancelled: { false }, sameVolumeAsHome: { _ in true },
            refreshRunningApps: { openedDuringCapture ? apps : [] })
        ctx.deferChecks = true
        ctx.scanUsage = CleanupLookup { usage }
        let engine = CleanupEngine(sources: [XcodeSource()])
        var rows: [CleanupRow] = []
        engine.discoverAll(ctx) { rows = $0 }
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.processUsers.map(\.pid), [helper.processIdentifier])
        ctx.allowProcessTermination = true
        ctx.liveUsage = { openedDuringCapture = true; return usage }
        let result = try XCTUnwrap(engine.perform([row], ctx).first)
        XCTAssertTrue(openedDuringCapture)
        XCTAssertFalse(result.done)
        XCTAssertEqual(result.problems.first, row.appBlockReason(apps))
        XCTAssertTrue(helper.isRunning)
        XCTAssertTrue(wtExists(file))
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
        let outcome = WorktreeRemoval.runLive(.init(deletions: [row]), captureUsage: { snapshot }, allowTermination: false,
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
        let result = try XCTUnwrap(results.first).result
        XCTAssertTrue(result.done, result.problems.joined())
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: cache).isEmpty)
        XCTAssertLessThanOrEqual(duration, baseline * 1.5)
    }

    private func pathless(_ fd: Int32 = 900) -> (pid_t, inout [proc_fdinfo]) -> Int? {
        { _, fds in
            fds[0] = proc_fdinfo(proc_fd: fd, proc_fdtype: UInt32(PROX_FDTYPE_VNODE))
            return 1
        }
    }

    private func describe(device: Int32, inode: UInt64) -> (pid_t, Int32, inout vnode_fdinfowithpath) -> Bool {
        { _, _, vnode in
            vnode = vnode_fdinfowithpath()
            vnode.pvip.vip_vi.vi_stat.vst_dev = UInt32(bitPattern: device)
            vnode.pvip.vip_vi.vi_stat.vst_ino = inode
            return true
        }
    }

    func testPathlessOpenFileNeverLetsAllCloseAnUnrelatedProcess() throws {
        let f = try CleanupShardFixture()
        defer { try? f.remove() }
        let root = try f.directory("Library/Developer/Xcode/DerivedData/App/Build")
        try Data([1]).write(to: URL(fileURLWithPath: root + "/output"))
        // An editor elsewhere on the same volume holds a file libproc reports without a path.
        let elsewhere = try f.directory("elsewhere")
        let editor = try child(in: elsewhere)
        var unrelated = stat()
        XCTAssertEqual(lstat(elsewhere, &unrelated), 0)
        let capture = {
            WorktreeProcessUsage.capture(pids: [editor.processIdentifier], listDescriptors: self.pathless(),
                                         describeDescriptor: self.describe(device: unrelated.st_dev, inode: UInt64(unrelated.st_ino) + 1_000_000))
        }
        let usage = try XCTUnwrap(capture())
        XCTAssertFalse(usage.ownInspectionFailed)
        // Uncertain use keeps the folder but names no process.
        XCTAssertEqual(usage.users(in: root), [WorktreeProcessUsage.Owner.uncertain])
        XCTAssertFalse(WorktreeProcessUsage.terminate(usage.users(in: root)))
        var ctx = f.context()
        ctx.deferChecks = true
        ctx.scanUsage = CleanupLookup { usage }
        ctx.liveUsage = capture
        ctx.allowProcessTermination = true
        let engine = CleanupEngine(sources: [XcodeSource()])
        var found = [CleanupRow]()
        engine.discoverAll(ctx) { found = $0 }
        let row = try XCTUnwrap(found.first)
        XCTAssertNil(CleanupConfirmation(offers: [row], worktrees: [], total: .init(freed: 0)).processQuitNotice)
        let result = try XCTUnwrap(engine.perform([row], ctx).first)
        XCTAssertFalse(result.done)
        XCTAssertTrue(editor.isRunning)
        XCTAssertTrue(wtExists(root + "/output"))
    }

    func testPathlessOpenFileMatchesFolderInventoryByInodeAndNeverAcrossVolumes() throws {
        let f = try CleanupShardFixture()
        defer { try? f.remove() }
        let root = try f.directory("cache")
        let file = root + "/entry"
        try Data([1]).write(to: URL(fileURLWithPath: file))
        var info = stat()
        XCTAssertEqual(lstat(file, &info), 0)
        let id = WorktreeProcessUsage.FileID(device: info.st_dev, inode: UInt64(info.st_ino))
        let pid = getpid()
        let held = try XCTUnwrap(WorktreeProcessUsage.capture(includeSelf: true, pids: [pid], listDescriptors: pathless(),
                                                             describeDescriptor: describe(device: id.device, inode: id.inode)))
        // Proven: the file itself, or the folder through its inode inventory.
        XCTAssertEqual(held.users(in: file).map(\.pid), [pid])
        XCTAssertEqual(held.users(in: root, inventory: [id]).map(\.pid), [pid])
        // Without an inventory the folder is only uncertain; with one, a non-match is not use.
        XCTAssertEqual(held.users(in: root), [WorktreeProcessUsage.Owner.uncertain])
        XCTAssertTrue(held.users(in: root, inventory: [.init(device: id.device, inode: id.inode + 1)]).isEmpty)
        // Another volume never matches.
        let foreign = try XCTUnwrap(WorktreeProcessUsage.capture(includeSelf: true, pids: [pid], listDescriptors: pathless(),
                                                                describeDescriptor: describe(device: id.device &+ 7919, inode: id.inode)))
        XCTAssertTrue(foreign.users(in: root).isEmpty)
        XCTAssertTrue(foreign.users(in: file).isEmpty)
        // A partial identity (device only) is uncertain on that volume, even for a file.
        let partial = try XCTUnwrap(WorktreeProcessUsage.capture(includeSelf: true, pids: [pid], listDescriptors: pathless(),
                                                                describeDescriptor: describe(device: id.device, inode: 0)))
        XCTAssertEqual(partial.users(in: file), [WorktreeProcessUsage.Owner.uncertain])
        XCTAssertEqual(partial.users(in: root, inventory: [id]), [WorktreeProcessUsage.Owner.uncertain])
    }

}
