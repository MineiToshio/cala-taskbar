import Darwin
import XCTest
@testable import Cala

/// What a confirmed cleanup promises, does and reports.
final class CleanupOutcomeTests: XCTestCase {
    private let fm = FileManager.default
    private var base = ""

    override func setUpWithError() throws {
        base = WorktreeCleanupCore.realPath(NSTemporaryDirectory()) + "/outcome-" + UUID().uuidString
        try fm.createDirectory(atPath: base, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? fm.removeItem(atPath: base)
        WTSandbox.cleanupAll()
        super.tearDown()
    }

    // MARK: One failing item

    func testOneChangedWorktreeDoesNotStopTheOthersNorTheCaches() throws {
        let sb = try WTSandbox()
        let rows = try worktrees(sb, ["a", "b", "c", "d"])
        try file("cache/data", 8192)
        let cache = offer("cache", root: base + "/cache")
        let model = CleanupModel(scanContext: context(), cleanupSources: [Source(id: .xcode, action: Self.empty)])
        model.filter = .all
        model.worktrees = rows
        model.rows = [cache]
        model.toggleAllSelection()
        XCTAssertEqual(model.requestRemoval()?.count, 5)
        // Someone works in "b" between the confirmation and its deletion.
        try sb.write("late.txt", "work", in: rows[1].id)
        try sb.commit("late", in: rows[1].id)
        let log = URL(fileURLWithPath: base + "/support/trash.json")
        run(model, worktrees: {
            WorktreeRemoval.runLive($0, captureUsage: { WTSandbox.idleUsage }, allowTermination: false, recoveryLog: log)
        })

        let snapshot = try XCTUnwrap(model.deletionProgress.value)
        XCTAssertEqual([snapshot.deleted, snapshot.kept, snapshot.notExecuted, snapshot.pending], [4, 1, 0, 0])
        XCTAssertEqual(rows.map { wtExists($0.id) }, [false, true, false, false])
        XCTAssertFalse(fm.fileExists(atPath: base + "/cache/data"))
        guard case let .kept(reason)? = snapshot.states[rows[1].id] else { return XCTFail("Expected a kept worktree") }
        XCTAssertFalse(reason.isEmpty)
    }

    func testRemovalRunsAtUserInitiatedPriority() throws {
        let sb = try WTSandbox()
        let rows = try worktrees(sb, ["a"])
        let model = CleanupModel()
        model.filter = .all
        model.worktrees = rows
        model.toggleAllSelection()
        XCTAssertNotNil(model.requestRemoval())
        var qos: qos_class_t?
        run(model, worktrees: { _ in qos = qos_class_self(); return .init() })
        XCTAssertEqual(qos, QOS_CLASS_USER_INITIATED)
    }

    // MARK: Selection

    func testWorktreesDeletionAlwaysRefusesCannotBeSelected() throws {
        let sb = try WTSandbox()
        let good = try XCTUnwrap(worktrees(sb, ["a"]).first)
        var cases: [String: WorktreeRow] = [:]
        cases["use unknown"] = good
        cases["use unknown"]?.usageUnknown = true
        cases["protected process"] = good
        let owner = WorktreeProcessUsage.Owner(pid: 1, name: "launchd")
        cases["protected process"]?.processUsers = [owner]
        cases["protected process"]?.processOwner = owner
        cases["owner unknown"] = good
        cases["owner unknown"]?.node.ownershipVerified = false
        cases["other owner"] = good
        cases["other owner"]?.node.otherOwner = "ana"
        XCTAssertTrue(good.canSelectForCleanup)
        for (name, row) in cases {
            XCTAssertFalse(row.canSelectForCleanup, name)
            let model = CleanupModel()
            model.filter = .all
            model.worktrees = [row]
            let leaf = try XCTUnwrap(model.visibleSections.first?.children.first, name)
            XCTAssertNil(leaf.item, name)
            XCTAssertFalse(try XCTUnwrap(leaf.rowStatus).label.isEmpty, name)
            XCTAssertFalse(try XCTUnwrap(leaf.rowStatus?.detail).isEmpty, name)
            model.toggleAllSelection()
            model.setAction(row.id, .delete)
            XCTAssertEqual(model.summary, .init(freed: 0), name)
            XCTAssertNil(model.requestRemoval(), name)
        }
    }

    func testBlockedCachesAreShownWithTheirReasonAndWithoutACheckbox() throws {
        var pnpm = CleanupRow(id: "toolCaches:pnpm", source: .toolCaches, title: "pnpm", detail: "", paths: ["/fixture/pnpm"],
                              safety: .review, recognized: true, autoMarkable: false, operation: .none)
        pnpm.blockedReason = ToolCacheSource.sharedStore
        let model = CleanupModel()
        model.filter = .all
        model.rows = [pnpm]
        let tools = try XCTUnwrap(model.visibleSections.first { $0.id == "programming" }?.children.first { $0.id == "tools" })
        let leaf = try XCTUnwrap(tools.children.first)
        XCTAssertEqual(leaf.rowStatus?.detail, ToolCacheSource.sharedStore)
        XCTAssertEqual(leaf.inlineDetail, ToolCacheSource.sharedStore)
        XCTAssertNil(leaf.item)
        XCTAssertFalse(model.canToggle(leaf))
        XCTAssertFalse(model.canToggle(tools))
        model.toggleAllSelection()
        XCTAssertNil(model.requestRemoval())
        model.filter = .safe
        XCTAssertTrue(model.visibleSections.isEmpty)
    }

    // MARK: Accounting

    func testFreedIsWhatCalaDeletedNotTheChangeOfTheWholeDisk() throws {
        try file("cache/data", 8192)
        let model = CleanupModel(scanContext: context(), cleanupSources: [Source(id: .xcode, action: Self.empty)])
        model.filter = .all
        model.rows = [offer("cache", root: base + "/cache")]
        model.toggleAllSelection()
        XCTAssertNotNil(model.requestRemoval())
        var disk: [Int64] = [1_000_000, 9_000_000_000]
        run(model, free: { disk.removeFirst() })
        XCTAssertEqual(model.result?.freed, 8192)
        XCTAssertEqual(model.result?.breakdown?.deleted, 8192)
    }

    /// One plain file, one hard link and one clone whose other copies stay outside the selection.
    func testLinksAndClonesThatStayElsewhereAreNeitherPromisedNorCounted() throws {
        try file("cache/plain", 16_384)
        try file("outside/linked", 1 << 20)
        try file("outside/original", 1 << 20)
        XCTAssertEqual(link(base + "/outside/linked", base + "/cache/linked"), 0)
        guard clonefile(base + "/outside/original", base + "/cache/clone", 0) == 0 else { throw XCTSkip("needs APFS") }
        let model = CleanupModel(scanContext: context(), cleanupSources: [Source(id: .xcode, action: Self.empty)])
        model.filter = .all
        // The source measured allocated blocks, as the previews do.
        model.rows = [offer("cache", root: base + "/cache", bytes: 16_384 + 2 << 20, kind: .upTo)]
        model.toggleAllSelection()
        let measured = XCTNSPredicateExpectation(predicate: .init { _, _ in model.summary == .init(freed: 16_384) }, object: nil)
        wait(for: [measured], timeout: 5)
        XCTAssertNotNil(model.requestRemoval())
        run(model)
        XCTAssertEqual(model.result?.breakdown?.selected.bytes, 16_384)
        XCTAssertEqual(model.result?.breakdown?.deleted, 16_384)
        XCTAssertEqual(model.result?.freed, 16_384)
    }

    func testWorktreePromiseMatchesWhatItsDeletionGivesBack() throws {
        let sb = try WTSandbox()
        for i in 0..<300 { try sb.write("src/a-file-with-a-long-name-\(i).txt", "content \(i)") }
        try sb.commit("files")
        let model = CleanupModel(scanContext: context())
        model.filter = .all
        model.worktrees = try worktrees(sb, ["a", "b"])
        model.toggleAllSelection()
        let measured = XCTNSPredicateExpectation(predicate: .init { _, _ in !model.summary.isProvisional }, object: nil)
        wait(for: [measured], timeout: 5)
        let promised = try XCTUnwrap(model.requestRemoval()).total.freed
        let log = URL(fileURLWithPath: base + "/support/trash.json")
        run(model, worktrees: {
            WorktreeRemoval.runLive($0, captureUsage: { WTSandbox.idleUsage }, allowTermination: false, recoveryLog: log)
        })
        let breakdown = try XCTUnwrap(model.result?.breakdown)
        XCTAssertEqual(model.deletionProgress.value?.deleted, 2)
        XCTAssertEqual(breakdown.selected.bytes, promised)
        // The checks before deleting may rewrite a few of Git's own small files.
        XCTAssertLessThanOrEqual(abs(breakdown.difference), 40_960, "\(breakdown)")
    }

    /// Two folders hold clones of the same file. Deleting one frees nothing until the other goes too.
    func testSpaceSharedWithAKeptItemIsReportedAsKept() throws {
        try file("one/data", 1 << 20)
        try file("one/own", 16_384)
        try fm.createDirectory(atPath: base + "/two", withIntermediateDirectories: true)
        guard clonefile(base + "/one/data", base + "/two/data", 0) == 0 else { throw XCTSkip("needs APFS") }
        let source = Source(id: .xcode, action: { row, ctx in
            row.id == "xcode:two" ? .init(rowID: row.id, done: false, problems: ["Busy."], freedBytes: 0) : Self.empty(row, ctx)
        })
        let model = CleanupModel(scanContext: context(), cleanupSources: [source])
        model.filter = .all
        model.rows = [offer("one", root: base + "/one", bytes: 1_064_960), offer("two", root: base + "/two", bytes: 1 << 20)]
        model.toggleAllSelection()
        let expected = Int64(1 << 20) + 16_384
        let measured = XCTNSPredicateExpectation(predicate: .init { _, _ in model.summary == .init(freed: expected) }, object: nil)
        wait(for: [measured], timeout: 5)
        XCTAssertNotNil(model.requestRemoval())
        run(model)
        let breakdown = try XCTUnwrap(model.result?.breakdown)
        XCTAssertEqual([breakdown.selected.bytes, breakdown.deleted, breakdown.retained.bytes, breakdown.difference],
                       [expected, 16_384, 1 << 20, 0])
        let snapshot = try XCTUnwrap(model.deletionProgress.value), kept = try XCTUnwrap(snapshot.items.first { $0.id == "xcode:two" })
        XCTAssertEqual(snapshot.reportOrder.first?.id, kept.id)
        XCTAssertNotNil(snapshot.nextStep(for: kept))
    }

    /// Its folder is measured again after the run because it shares a file with another one.
    func testAKeptItemThatGrewIsNotRecoveredOnTop() throws {
        try file("one/own", 16_384)
        try file("two/own", 16_384)
        try file("outside/linked", 8192)
        XCTAssertEqual(link(base + "/outside/linked", base + "/two/linked"), 0)
        let source = Source(id: .xcode, action: { [self] row, ctx in
            guard row.id == "xcode:two" else { return Self.empty(row, ctx) }
            try? file("two/new", 1 << 20)
            return .init(rowID: row.id, done: false, problems: ["Busy."], freedBytes: 0)
        })
        let model = CleanupModel(scanContext: context(), cleanupSources: [source])
        model.filter = .all
        model.rows = [offer("one", root: base + "/one", bytes: 16_384), offer("two", root: base + "/two", bytes: 16_384)]
        model.toggleAllSelection()
        let measured = XCTNSPredicateExpectation(predicate: .init { _, _ in model.summary == .init(freed: 32_768) }, object: nil)
        wait(for: [measured], timeout: 5)
        XCTAssertNotNil(model.requestRemoval())
        run(model)
        let breakdown = try XCTUnwrap(model.result?.breakdown)
        XCTAssertFalse(breakdown.lines.contains { $0.title == tx("Extra space recovered", "Recuperado de más") }, "\(breakdown.lines)")
        XCTAssertEqual([breakdown.deleted, breakdown.retained.bytes, breakdown.difference], [16_384, 16_384, 0])
    }

    /// The linked file was never promised, so it cannot explain what is missing.
    func testMissingSpaceIsNotExplainedByLinksThatWereNeverPromised() throws {
        try file("cache/plain", 1 << 20)
        try file("outside/linked", 2 << 20)
        XCTAssertEqual(link(base + "/outside/linked", base + "/cache/linked"), 0)
        let source = Source(id: .xcode, action: { [self] row, ctx in
            // Something else takes the promised file away.
            rename(base + "/cache/plain", base + "/outside/plain")
            _ = CleanupFS.emptyContentsMeasured(roots: row.measureRoots, keep: [], context: ctx)
            return .init(rowID: row.id, done: true, freedBytes: 0)
        })
        let model = CleanupModel(scanContext: context(), cleanupSources: [source])
        model.filter = .all
        model.rows = [offer("cache", root: base + "/cache", bytes: 1 << 20)]
        model.toggleAllSelection()
        let measured = XCTNSPredicateExpectation(predicate: .init { _, _ in model.summary == .init(freed: 1 << 20) }, object: nil)
        wait(for: [measured], timeout: 5)
        XCTAssertNotNil(model.requestRemoval())
        run(model)
        XCTAssertFalse(fm.fileExists(atPath: base + "/cache/linked"))
        let line = try XCTUnwrap(model.result?.breakdown?.lines.last)
        XCTAssertEqual(line.title, tx("Not recovered", "Sin recuperar"))
        XCTAssertNotEqual(line.note, tx("Other files that stay still use that space.", "Otros archivos que se quedan siguen usando ese espacio."))
    }

    func testACanceledRowIsNotAFailure() throws {
        try file("cache/data", 8192)
        var stop: () -> Void = {}
        let source = Source(id: .xcode, action: { row, ctx in
            ctx.deletionProgress?(.phase(.deleting))
            stop()
            XCTAssertTrue(ctx.stopRequested())
            return .init(rowID: row.id, done: false, freedBytes: 4096,
                         partialDeletion: .init(deletedFolders: ["1"], keptFolders: [], notRun: "2"))
        })
        let model = CleanupModel(scanContext: context(), cleanupSources: [source])
        model.filter = .all
        model.rows = [offer("cache", root: base + "/cache")]
        model.toggleAllSelection()
        XCTAssertNotNil(model.requestRemoval())
        stop = { DispatchQueue.main.sync { model.cancelRemoval() } }
        run(model)
        XCTAssertEqual(model.result?.skipped, 0)
        XCTAssertEqual(model.result?.notes, [])
        let breakdown = try XCTUnwrap(model.result?.breakdown)
        XCTAssertEqual([breakdown.deleted, breakdown.retained.bytes, breakdown.pending.bytes], [4096, 0, 4096])
    }

    func testSomethingKeptOnPurposeIsNotReportedAsAFailure() throws {
        let source = Source(id: .xcode, action: { row, ctx in
            guard row.id == "xcode:failed" else {
                return .init(rowID: row.id, done: false, problems: ["It changed."], freedBytes: 0, deletionWasBlocked: true)
            }
            ctx.deletionProgress?(.phase(.deleting))
            return .init(rowID: row.id, done: false, problems: ["Move failed."], freedBytes: 0)
        })
        for (ids, failures) in [(["kept"], 0), (["kept", "failed"], 1)] {
            for id in ids { try file(id + "/data", 8192) }
            let model = CleanupModel(scanContext: context(), cleanupSources: [source])
            model.filter = .all
            model.rows = ids.map { offer($0, root: base + "/" + $0) }
            model.toggleAllSelection()
            XCTAssertNotNil(model.requestRemoval())
            run(model)
            let notes = try XCTUnwrap(model.result?.notes), failure = tx("1 item could not be fully deleted.", "No se pudo eliminar 1 elemento por completo.")
            XCTAssertEqual(notes.filter { $0 == failure }.count, failures, "\(notes)")
            XCTAssertTrue(notes.contains("It changed."))
            XCTAssertEqual(model.result?.skipped, ids.count)
        }
    }

    /// The free space of the Mac does not include what is freed inside Docker's own disk.
    func testDockerIsNotPromisedAsFreeSpaceOfTheMac() {
        var docker = offer("images", root: "/x", bytes: 6_300_000_000)
        docker = CleanupRow(id: "docker:images", source: .docker, title: "Images", detail: "", paths: [], measureRoots: [], safety: .review,
                            recognized: true, autoMarkable: false, estimate: docker.estimate, operation: .commands([]))
        let model = CleanupModel()
        model.filter = .all
        model.rows = [docker]
        XCTAssertEqual(model.selectedDockerBytes, 0)
        model.toggleAllSelection()
        XCTAssertEqual(model.summary.freed, 6_300_000_000)
        XCTAssertEqual(model.selectedDockerBytes, 6_300_000_000)
    }

    func testXcodeOpenBlocksItsRowAndSaysSo() throws {
        let apps = [RunningAppInfo(bundleID: "com.apple.dt.Xcode", name: "Xcode", executableName: nil)]
        var row = offer("derived-data", root: "/x", bytes: 9_000_000_000)
        row.requiresClosedApps = ["com.apple.dt.Xcode"]
        var used = row
        used.processUsers = [.init(pid: 99_999, name: "Xcode", identity: .init(uid: getuid(), seconds: 1, microseconds: 1,
                                                                             executable: "/Applications/Xcode.app/Contents/MacOS/Xcode"))]
        for (name, row) in ["open": row, "open and using the folder": used] {
            let model = CleanupModel(runningApps: apps)
            model.filter = .all
            model.rows = [row]
            XCTAssertFalse(model.canSelect(row), name)
            let group = try XCTUnwrap(model.visibleSections.first { $0.id == "programming" }?.children.first { $0.id == "xcode" }, name)
            let leaf = try XCTUnwrap(group.children.first, name)
            XCTAssertNil(leaf.item, name)
            XCTAssertEqual(leaf.rowStatus?.detail, row.appBlockReason(apps), name)
            XCTAssertEqual(leaf.inlineDetail, row.appBlockReason(apps), "The reason is in the row")
            model.toggleAllSelection()
            XCTAssertNil(model.requestRemoval(), name)
        }
        let closed = CleanupModel(runningApps: [])
        closed.filter = .all
        closed.rows = [row]
        XCTAssertTrue(closed.canSelect(row))
    }

    func testDisplayedFiguresUseTheScaleOfTheSelection() {
        let owner = CleanupDeletionBreakdown(selected: .init(bytes: 14_574_600_000), deleted: 7_514_800_000,
                                             retained: .init(bytes: 7_059_800_000))
        XCTAssertEqual(owner.lines.map(\.size), [14_570_000_000, 7_510_000_000, 7_060_000_000].map(diskBytes))
        let gap = CleanupDeletionBreakdown(selected: .init(bytes: 3_000_000_000), deleted: 1_000_000_000, later: 500_000_000)
        XCTAssertEqual(gap.lines.map(\.size), [3_000_000_000, 1_000_000_000, 500_000_000, 1_500_000_000].map(diskBytes))
        XCTAssertNotNil(gap.lines.last?.note)
    }

    func testProgressFollowsBytesAndCountsTheItemBeingChecked() {
        let big = CleanupDeletionRun.Item(id: "big", name: "big", path: nil, estimatedBytes: 9_000)
        let small = CleanupDeletionRun.Item(id: "small", name: "small", path: nil, estimatedBytes: 1_000)
        let run = CleanupDeletionRun(items: [small, big], logger: { _ in })
        XCTAssertTrue(run.begin(small))
        XCTAssertEqual(run.snapshot().fraction, 0)
        XCTAssertTrue(CleanupDeletionPhase.checking.title(item: run.snapshot().count + 1, of: 12).contains("1"))
        run.finish(deleted: true, bytes: 1_000, reason: nil)
        XCTAssertEqual(run.snapshot().fraction, 0.1, accuracy: 0.001)
        XCTAssertTrue(run.begin(big))
        run.report(.phase(.deleting))
        run.report(.bytesDeleted(4_500, total: 0))
        XCTAssertEqual(run.snapshot().fraction, 0.55, accuracy: 0.001)
        run.report(.bytesDeleted(3_000, total: 6_000))
        XCTAssertEqual(run.snapshot().currentBytes, 4_500, "never goes back")
        run.report(.bytesDeleted(7_000, total: 6_000))
        XCTAssertEqual(run.snapshot().currentBytes, 6_000, "never passes the total")
        run.finish(deleted: true, bytes: 9_000, reason: nil)
        XCTAssertEqual(run.snapshot().fraction, 1, accuracy: 0.001)
    }

    // MARK: Browsers

    func testBrowsersRunLastAndASlowQuitIsTriedOnceMore() throws {
        let handler = SlowBrowser()
        var order: [String] = []
        let action: (CleanupRow, CleanupContext) -> CleanupRunResult = { row, _ in
            order.append(row.id)
            return .init(rowID: row.id, done: true, freedBytes: 1)
        }
        let engine = CleanupEngine(sources: [Source(id: .browsers, action: action), Source(id: .xcode, action: action)])
        var browser = offer("chrome", root: "", source: .browsers)
        browser.requiresClosedApps = ["com.google.chrome"]
        var finished: [String] = []
        let results = engine.performMeasured([browser, offer("cache", root: "")], context(), browsers: handler,
                                             didFinish: { finished.append($0.result.rowID) })
        XCTAssertEqual(order, ["xcode:cache", "browsers:chrome"])
        XCTAssertEqual(finished, order)
        XCTAssertTrue(results.allSatisfy(\.result.done))
        XCTAssertEqual(handler.events, ["quit", "prepare", "wait", "prepare", "reopen"])
    }

    private final class SlowBrowser: BrowserCleanupHandling {
        var events: [String] = []
        func beginQuitting(_ rows: [CleanupRow], _ context: CleanupContext) { events.append("quit") }
        func waitForLateQuits(_ rows: [CleanupRow], _ context: CleanupContext, atMost limit: TimeInterval) -> [CleanupRow] {
            events.append("wait")
            return rows
        }
        func prepare(_ row: CleanupRow, _ context: CleanupContext) -> BrowserPreparation {
            defer { events.append("prepare") }
            return events.contains("prepare") ? .closed : .blocked(.timedOut)
        }
        func isRunning(_ row: CleanupRow, _ context: CleanupContext) -> Bool { false }
        func reopen() { events.append("reopen") }
    }

    // MARK: History

    func testEachCopyOfAConversationKeepsItsOwnResult() throws {
        let history = CleanupHistory(directory: URL(fileURLWithPath: base + "/history"))
        let log = history.beginRun(.init(appVersion: "1", appBuild: "1", account: "test", tab: "all"))
        let twice = CleanupHistory.Conversation(id: "same", source: "codex", paths: ["/one"], bytes: 10)
        var other = twice
        other.paths = ["/two"]
        log.beginItem(.init(id: "codex", title: "Codex", conversations: [twice, other, twice, .init(id: "alone", source: "codex")]))
        var note = twice
        note.result = "deleted"
        note.freedBytes = 10
        log.noteConversation(note)
        note = other
        note.result = "kept"
        note.reason = "Open."
        log.noteConversation(note)
        log.noteConversation(.init(id: "alone", source: "codex", freedBytes: 5, result: "deleted"))
        log.finishItem(result: "partial", freedBytes: 15, reason: "Some stayed.", phases: ["deleting": 1.5])
        log.end(measuredFreedBytes: nil, canceled: false)
        history.flush()
        let records = try String(contentsOf: history.url, encoding: .utf8).split(separator: "\n").map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
        let item = try XCTUnwrap(records.first { $0["type"] as? String == "item" })
        let conversations = try XCTUnwrap(item["conversations"] as? [[String: Any]])
        XCTAssertEqual(conversations.map { $0["id"] as? String }, ["same", "same", "alone"])
        XCTAssertEqual(conversations.map { $0["paths"] as? [String] }, [["/one"], ["/two"], []])
        XCTAssertEqual(conversations.map { $0["result"] as? String }, ["deleted", "kept", "deleted"])
        XCTAssertEqual(conversations[1]["reason"] as? String, "Open.")
        XCTAssertEqual(conversations[0]["freedBytes"] as? Int, 10)
        XCTAssertNotNil(item["elapsedSeconds"])
        XCTAssertEqual(item["phaseSeconds"] as? [String: Double], ["deleting": 1.5])
        XCTAssertEqual(records.last?["conversationResults"] as? [String: Int], ["kept": 1, "deleted": 2])
    }

    // MARK: Helpers

    private struct Source: CleanupSource {
        let id: CleanupSourceID
        var action: (CleanupRow, CleanupContext) -> CleanupRunResult
        func discover(_ ctx: CleanupContext) -> [CleanupRow] { [] }
        func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? { row.estimate }
        func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult { action(row, ctx) }
    }

    /// Deletes a flat folder's files, counting blocks as the real sources do: a hard link counts with its last name.
    private static func empty(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult {
        var freed: Int64 = 0
        for root in row.measureRoots {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? [] {
                var info = stat()
                lstat(root + "/" + name, &info)
                if info.st_nlink == 1 { freed += Int64(info.st_blocks) * 512 }
                unlink(root + "/" + name)
            }
        }
        return .init(rowID: row.id, done: true, freedBytes: freed)
    }

    private func file(_ name: String, _ size: Int) throws {
        let url = URL(fileURLWithPath: base + "/" + name)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var bytes = [UInt8](repeating: 0, count: size)
        arc4random_buf(&bytes, size)
        try Data(bytes).write(to: url)
        let fd = open(url.path, O_RDONLY)
        _ = fcntl(fd, F_FULLFSYNC)
        close(fd)
    }

    private func offer(_ name: String, root: String, source: CleanupSourceID = .xcode, bytes: Int64 = 8192,
                       kind: CleanupEstimateKind = .exact) -> CleanupRow {
        let roots = root.isEmpty ? [] : [root]
        return .init(id: source.rawValue + ":" + name, source: source, title: name, detail: "", measureRoots: roots,
                     safety: .safe, recognized: true, autoMarkable: true, estimate: .init(bytes: bytes, kind: kind),
                     operation: .emptyContents(roots: roots, keep: []))
    }

    private func worktrees(_ sb: WTSandbox, _ names: [String]) throws -> [WorktreeRow] {
        try names.map { name in
            let path = sb.repo + "/.claude/worktrees/" + name
            try sb.addWorktree(path, branch: name)
            return WorktreeRow(repoRoot: sb.repo, mainBranch: "main", node: try WTCases.node(sb, path), deleteBytes: 4096)
        }
    }

    private func run(_ model: CleanupModel, free: @escaping () -> Int64? = { 500 },
                     worktrees: ((WorktreePlan) -> WorktreeRemoval.Outcome)? = nil) {
        let finished = expectation(description: "cleanup finished")
        model.performRemoval(freeBytes: free, runWorktrees: worktrees, finished: { finished.fulfill() })
        wait(for: [finished], timeout: 60)
    }

    private func context() -> CleanupContext {
        let environment = LoginEnvironment(path: [], variables: [:])
        var context = CleanupContext(home: base, environment: environment,
                     tools: ToolLocator(environment: environment, home: base, developerToolsInstalled: false),
                     runner: ToolProcess.live, runningApps: [], ownBundleID: nil, busyPaths: { [] },
                     projects: [], now: Date(), isCancelled: { false }, sameVolumeAsHome: { _ in true })
        context.liveUsage = { WTSandbox.idleUsage }
        return context
    }
}
