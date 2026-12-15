import XCTest
@testable import Cala

final class CleanupRemovalRefreshTests: XCTestCase {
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
        model.performRemoval(freeBytes: { free.removeFirst() }, rechecked: { refreshed.fulfill() })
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
        XCTAssertEqual(result.freed, -1000)
        XCTAssertEqual(result.breakdown, .init(selected: .init(bytes: 20_480), deleted: 10_240,
                                                retained: .init(bytes: 10_240)))
    }

    func testCanceledRemovalClearsOnlyDeletedRowsAndReportsThePendingBytes() throws {
        let deleted = offer("deleted", bytes: 4096)
        let pending = offer("pending", bytes: 8192)
        var stop: (() -> Void)?
        let source = Source(id: .xcode, action: { row, context in
            XCTAssertEqual(row.id, deleted.id)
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
        model.performRemoval(freeBytes: { 500 }, rechecked: { refreshed.fulfill() })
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
