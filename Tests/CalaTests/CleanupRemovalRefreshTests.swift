import XCTest
@testable import Cala

final class CleanupRemovalRefreshTests: XCTestCase {
    func testReviewResultInSafeCannotBeMarkedOrConfirmed() throws {
        var row = offer("review", bytes: 8192)
        row.safety = .review
        let source = Source(id: .xcode, action: { row, _ in
            .init(rowID: row.id, done: false, problems: ["Changed."])
        }, recheck: { $0 })
        let model = CleanupModel(scanContext: context(), cleanupSources: [source])
        model.filter = .all
        model.rows = [row]
        model.setSelected(row.id, true)
        XCTAssertNotNil(model.requestRemoval())
        let refreshed = expectation(description: "review result")
        model.performRemoval(freeBytes: { 500 }, rechecked: { refreshed.fulfill() }, finished: {})
        wait(for: [refreshed], timeout: 5)
        XCTAssertEqual(model.selected, [row.id])
        model.filter = .safe
        XCTAssertEqual(model.visibleSections.flatMap(\.items).map(\.id), [row.id])
        XCTAssertTrue(model.selected.isEmpty)
        XCTAssertFalse(model.canSelect(.offer(row)))
        model.toggleAllSelection()
        model.setSelected([row], true)
        XCTAssertTrue(model.selected.isEmpty)
        model.selected.insert(row.id)
        XCTAssertNil(model.requestRemoval())
        XCTAssertTrue(model.selected.isEmpty)
        model.filter = .all
        model.setSelected(row.id, true)
        XCTAssertNotNil(model.requestRemoval())
    }

    func testRetryKeepsOnlyShrinkingInventoriesMarked() throws {
        let fixture = try CacheSourceFixture()
        let path = try fixture.file("cache/item")
        let identity = try XCTUnwrap(CleanupFS.Identity.read(path))
        let larger = offer("larger", bytes: 8192)
        var smaller = offer("smaller", bytes: 8192)
        smaller.identities[path] = identity
        let source = Source(id: .xcode, action: { row, _ in
            .init(rowID: row.id, done: false, problems: ["Changed."])
        }, recheck: { rows in
            rows.map { old in
                var current = old
                current.identities[path] = old.id == larger.id ? identity : nil
                return current
            }
        })
        let model = CleanupModel(scanContext: context(), cleanupSources: [source])
        model.filter = .all
        model.rows = [larger, smaller]
        model.toggleAllSelection()
        XCTAssertNotNil(model.requestRemoval())
        let refreshed = expectation(description: "updated inventories")
        model.performRemoval(freeBytes: { 500 }, rechecked: { refreshed.fulfill() }, finished: {})
        wait(for: [refreshed], timeout: 5)
        XCTAssertEqual(model.rows.first?.identities[path], identity)
        XCTAssertEqual(model.selected, [smaller.id])
        XCTAssertFalse(model.message.isEmpty)
        model.restoreChoices()
        XCTAssertEqual(model.selected, [smaller.id])
        XCTAssertEqual(model.requestRemoval()?.count, 1)
    }

    func testRetryWithNewIgnoredFileNeedsNewWorktreeMarkInAll() throws {
        defer { WTSandbox.cleanupAll() }
        let sb = try WTSandbox(), path = sb.base + "/copy"
        try sb.addWorktree(path, branch: "copy")
        try sb.write(".env.local", "first", in: path)
        let row = WorktreeRow(repoRoot: sb.repo, mainBranch: "main", node: try WTCases.node(sb, path), deleteBytes: 8192)
        let model = CleanupModel(scanContext: context())
        model.filter = .all
        model.worktrees = [row]
        model.setAction(path, .delete)
        XCTAssertNotNil(model.requestRemoval())
        try sb.write("other.local.txt", "second", in: path)
        let refreshed = expectation(description: "new ignored file")
        model.performRemoval(freeBytes: { 500 }, runWorktrees: { _ in .init(problems: ["Changed."]) },
                             rechecked: { refreshed.fulfill() }, finished: {})
        wait(for: [refreshed], timeout: 20)
        let current = try XCTUnwrap(model.worktrees.first)
        XCTAssertTrue(current.node.ignoredPaths.contains(Data("other.local.txt".utf8)))
        XCTAssertTrue(model.actions.isEmpty)
        XCTAssertNil(model.requestRemoval())
        model.setAction(path, .delete)
        XCTAssertTrue(model.isSelected(.worktree(current)))
        model.filter = .safe
        XCTAssertTrue(model.visibleSections.flatMap(\.items).contains { $0.id == path })
        XCTAssertFalse(model.canSelect(.worktree(current)))
        XCTAssertTrue(model.actions.isEmpty)
        model.toggleAllSelection()
        model.setAction(path, .delete)
        XCTAssertNil(model.requestRemoval())
    }

    func testRemovalUpdatesVisibleRowsSelectionAndSummaryWithoutGlobalDiscovery() throws {
        let deleted = offer("deleted", bytes: 8192)
        let kept = offer("kept", bytes: 4096)
        let failed = offer("failed", bytes: 8192)
        let unrelated = offer("unrelated", source: .toolCaches, bytes: 2048)
        var recheckedIDs = Set<String>()
        let source = Source(id: .xcode, action: { row, context in
            switch row.id {
            case deleted.id:
                return .init(rowID: row.id, done: true, freedBytes: 8192)
            case kept.id:
                return .init(rowID: row.id, done: false, problems: ["Still open."])
            default:
                context.deletionProgress?(.phase(.deleting))
                return .init(rowID: row.id, done: false, problems: ["Could not finish."], freedBytes: 2048)
            }
        }, recheck: { rows in
            XCTAssertFalse(Thread.isMainThread)
            recheckedIDs = Set(rows.map(\.id))
            return rows.map { row in
                var current = row
                if row.id == failed.id { current.estimate = .init(bytes: 6144, kind: .reported) }
                return current
            }
        })
        let model = CleanupModel(scanContext: context(), cleanupSources: [source])
        model.rows = [deleted, kept, failed, unrelated]
        model.selected = [deleted.id, kept.id, failed.id]
        _ = try XCTUnwrap(model.requestRemoval())
        let refreshed = expectation(description: "scoped refresh")
        var free: [Int64] = [50_000, 49_000]
        model.performRemoval(freeBytes: { free.removeFirst() }, rechecked: { refreshed.fulfill() }, finished: {})
        wait(for: [refreshed], timeout: 5)

        XCTAssertFalse(model.scanning)
        XCTAssertEqual(recheckedIDs, [kept.id, failed.id])
        XCTAssertEqual(model.rows.map(\.id), [kept.id, failed.id, unrelated.id])
        XCTAssertEqual(model.selected, [kept.id, failed.id])
        let programming = try XCTUnwrap(model.visibleSections.first { $0.id == "programming" })
        let xcode = try XCTUnwrap(programming.children.first { $0.id == "xcode" })
        XCTAssertEqual(xcode.children.map(\.id), [kept.id, failed.id])
        XCTAssertTrue(try XCTUnwrap(xcode.children[0].removalDetail).contains("Still open."))
        XCTAssertTrue(try XCTUnwrap(xcode.children[1].removalDetail).contains("Could not finish."))
        XCTAssertEqual(model.sizeLabel(xcode)?.total, "≈ " + diskBytes(10_240))
        XCTAssertEqual(model.summary.estimatedFreed, 10_240)
        let result = try XCTUnwrap(model.result)
        XCTAssertEqual(result.freed, 10_240)
        XCTAssertEqual(result.breakdown, .init(selected: .init(bytes: 20_480), deleted: 10_240,
                                                retained: .init(bytes: 10_240)))
    }

    func testOnlyInterruptedOpenScanResumesAfterRecheck() throws {
        for (scanning, close) in [(true, false), (true, true), (false, false)] {
            let source = Source(id: .xcode, action: { row, _ in
                .init(rowID: row.id, done: true, freedBytes: 8192)
            }, recheck: { $0 })
            let model = CleanupModel(scanContext: context(), cleanupSources: [source])
            var scans: [CleanupScanReuse.Trigger] = []
            model.scanOverride = { scans.append($0) }
            model.beginWindowSession()
            if scanning { model.scan(.reopen) }
            let ready = offer("ready", bytes: 8192)
            var pending = offer("pending", source: .toolCaches, bytes: 4096)
            pending.isMeasuring = true
            model.rows = [ready, pending]
            model.setSelected(ready.id, true)
            XCTAssertNotNil(model.requestRemoval())
            let refreshed = expectation(description: "rechecked")
            model.performRemoval(freeBytes: { 500 }, rechecked: { refreshed.fulfill() }, finished: {})
            if close { model.closeWindow() }
            wait(for: [refreshed], timeout: 5)
            XCTAssertEqual(scans.filter { $0 == .cleanup }.count, scanning && !close ? 1 : 0)
            XCTAssertEqual(model.scanning, scanning && !close)
            XCTAssertFalse(model.recheckingRemoval)
        }
    }

    func testReopenRefreshesOnlyAnInterruptedRemovalRecheck() throws {
        for interrupt in [true, false] {
            let row = offer("retry", bytes: 8192)
            let source = Source(id: .xcode, action: { row, _ in
                .init(rowID: row.id, done: false, problems: ["Changed."])
            }, recheck: { $0 })
            var recent = CleanupScanReuse()
            recent.finished()
            let model = CleanupModel(scanContext: context(), cleanupSources: [source], scanReuse: recent)
            var scans: [CleanupScanReuse.Trigger] = []
            model.scanOverride = { scans.append($0) }
            model.beginWindowSession()
            model.rows = [row]
            model.setSelected(row.id, true)
            XCTAssertNotNil(model.requestRemoval())
            let closed = expectation(description: "closed")
            model.performRemoval(freeBytes: { 500 }, rechecked: {
                if !interrupt {
                    XCTAssertFalse(model.recheckingRemoval)
                    model.closeWindow()
                    closed.fulfill()
                }
            }, finished: {
                XCTAssertTrue(model.recheckingRemoval)
                if interrupt {
                    model.closeWindow()
                    closed.fulfill()
                }
            })
            wait(for: [closed], timeout: 5)
            model.beginWindowSession()
            model.scan(.reopen)
            XCTAssertEqual(scans, interrupt ? [.reopen] : [])
            model.closeWindow()
        }
    }

    func testCanceledRemovalClearsOnlyDeletedRowsAndReportsThePendingBytes() throws {
        let deleted = offer("deleted", bytes: 4096)
        let pending = offer("pending", bytes: 8192)
        var stop: (() -> Void)?
        let source = Source(id: .xcode, action: { row, context in
            XCTAssertEqual(row.id, deleted.id)
            // Once files are being deleted, canceling lets the item finish.
            context.deletionProgress?(.phase(.deleting))
            stop?()
            XCTAssertFalse(context.isCancelled())
            return .init(rowID: row.id, done: true, freedBytes: 4096)
        }, recheck: { $0 })
        let model = CleanupModel(scanContext: context(), cleanupSources: [source])
        stop = { [weak model] in DispatchQueue.main.sync { model?.cancelRemoval() } }
        model.rows = [deleted, pending]
        model.selected = [deleted.id, pending.id]
        _ = try XCTUnwrap(model.requestRemoval())
        let refreshed = expectation(description: "scoped refresh after canceling")
        model.performRemoval(freeBytes: { 500 }, rechecked: { refreshed.fulfill() }, finished: {})
        wait(for: [refreshed], timeout: 5)

        XCTAssertEqual(model.rows.map(\.id), [pending.id])
        XCTAssertEqual(model.selected, [pending.id])
        let snapshot = try XCTUnwrap(model.deletionProgress.value)
        XCTAssertTrue(snapshot.cancellationRequested)
        XCTAssertEqual(snapshot.states[deleted.id], .deleted(4096))
        XCTAssertEqual(snapshot.state(for: try XCTUnwrap(snapshot.items.last)), .pending)
        XCTAssertEqual(model.result?.breakdown, .init(selected: .init(bytes: 12_288), deleted: 4096,
                                                       pending: .init(bytes: 8192)))
    }

    func testLateSharedRefreshInvalidatesBulkSelectionAndRequiresNewIndividualClick() throws {
        let (model, id) = try refreshWithNewSharedAccess()
        XCTAssertFalse(model.selected.contains(id))
        XCTAssertNil(model.requestRemoval())
        model.toggleAllSelection()
        XCTAssertFalse(model.selected.contains(id))
        model.setSelected(id, true)
        XCTAssertNotNil(model.requestRemoval()?.sharedNotice)
        model.discardConfirmation()

        let original = try XCTUnwrap(model.rows.first)
        for change: (inout CleanupRow) -> Void in [
            { $0.sharedAccess.users.insert(60_002) },
            { $0.identities["/fixture"] = CleanupFS.Identity.read(NSTemporaryDirectory()) },
            { $0.operation = .emptyContents(roots: ["/fixture"], keep: []) }
        ] {
            var changed = original
            change(&changed)
            model.rows = [changed]
            XCTAssertTrue(model.selected.isEmpty)
            XCTAssertNil(model.requestRemoval())
            model.rows = [original]
            model.restoreChoices()
            XCTAssertTrue(model.selected.isEmpty)
            model.setSelected(id, true)
        }
    }

    func testSharedRemovalResultNeverAppearsInSafe() throws {
        let (model, id) = try refreshWithNewSharedAccess()
        let section = try XCTUnwrap(model.visibleSections.first)
        let row = try XCTUnwrap(section.children.first?.children.first)
        XCTAssertNotNil(row.removalDetail)
        model.toggleSelection(row)
        XCTAssertTrue(model.selected.contains(id))
        model.filter = .safe
        XCTAssertFalse(model.visibleSections.flatMap(\.items).contains { $0.id == id })
        XCTAssertFalse(model.selected.contains(id))
        model.setSelected(id, true)
        XCTAssertFalse(model.selected.contains(id))
        XCTAssertNil(model.requestRemoval())
    }

    private func refreshWithNewSharedAccess() throws -> (CleanupModel, String) {
        let row = offer("late-shared", bytes: 8192)
        let source = Source(id: .xcode, action: { _, _ in
            .init(rowID: row.id, done: false, problems: ["Became shared."], deletionWasBlocked: true)
        }, recheck: { rows in
            rows.map {
                var current = $0
                current.sharedAccess.users = [60_001]
                return current
            }
        })
        let model = CleanupModel(scanContext: context(), cleanupSources: [source])
        model.filter = .all
        model.rows = [row]
        model.toggleAllSelection()
        XCTAssertTrue(model.selected.contains(row.id))
        XCTAssertNil(try XCTUnwrap(model.requestRemoval()).sharedNotice)
        let refreshed = expectation(description: "refresh applies shared reachability")
        model.performRemoval(freeBytes: { 500 }, rechecked: { refreshed.fulfill() }, finished: {})
        wait(for: [refreshed], timeout: 5)
        XCTAssertEqual(model.rows.first?.sharedAccess.users, [60_001])
        return (model, row.id)
    }

    private func offer(_ name: String, source: CleanupSourceID = .xcode, bytes: Int64) -> CleanupRow {
        .init(id: source.rawValue + ":" + name, source: source, title: name, detail: "",
              safety: .safe, recognized: true, autoMarkable: true, estimate: .init(bytes: bytes, kind: .reported),
              operation: .emptyContents(roots: [], keep: []))
    }

    private func context() -> CleanupContext {
        let home = NSTemporaryDirectory()
        let environment = LoginEnvironment(path: [], variables: [:])
        return .init(home: home, environment: environment,
                     tools: ToolLocator(environment: environment, home: home, developerToolsInstalled: false),
                     runner: ToolProcess.live, runningApps: [], ownBundleID: nil, busyPaths: { [] },
                     projects: [], now: Date(), isCancelled: { false }, sameVolumeAsHome: { _ in true })
    }

    private struct Source: CleanupSource {
        let id: CleanupSourceID
        let action: (CleanupRow, CleanupContext) -> CleanupRunResult
        let recheck: ([CleanupRow]) -> [CleanupRow]

        func discover(_ ctx: CleanupContext) -> [CleanupRow] {
            XCTFail("Removal should not start a global scan.")
            return []
        }
        func rediscover(_ rows: [CleanupRow], _ ctx: CleanupContext) -> [CleanupRow] { recheck(rows) }
        func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? { row.estimate }
        func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult { action(row, ctx) }
    }
}
