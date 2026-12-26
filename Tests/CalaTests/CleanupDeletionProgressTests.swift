import XCTest
@testable import Cala

final class CleanupDeletionProgressTests: XCTestCase {
    private let first = CleanupDeletionRun.Item(id: "first", name: "build cache", path: "/Users/test/private repo/cache")
    private let second = CleanupDeletionRun.Item(id: "second", name: "worktree", path: "/Users/test/private repo/worktree")
    private let third = CleanupDeletionRun.Item(id: "third", name: "other cache", path: "/Users/test/other")

    func testCompletionWaitsForHistoryToBeQueued() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        weak var current: CleanupDeletionRun?
        let history = CleanupHistory(directory: directory, clock: {
            XCTAssertNil(current?.snapshot().completion)
            return Date()
        })
        let log = history.beginRun(.init(appVersion: "1", appBuild: "1", account: "test", tab: "safe"))
        let run = CleanupDeletionRun(items: [first], logger: { _ in }, history: log)
        current = run
        run.complete(.init(result: .init(freed: 0, browserIssues: [], skipped: 1),
                           removedWorktrees: [], processedOfferIDs: []))
        XCTAssertNotNil(run.snapshot().completion)
        history.flush()
        let lines = try String(contentsOf: history.url, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(try XCTUnwrap(lines.last).contains("\"end\""))
    }

    func testTracksPhasesCountsAndAllOutcomes() {
        var time: TimeInterval = 100
        let run = CleanupDeletionRun(items: [first, second, third], clock: { time }, logger: { _ in })
        XCTAssertEqual(run.snapshot().state(for: first), .pending)
        XCTAssertTrue(run.begin(first))
        XCTAssertEqual(run.snapshot().state(for: first), .running(.checking, nil))
        run.report(.phase(.backingUp))
        XCTAssertEqual(run.snapshot().state(for: first), .running(.backingUp, nil))
        run.report(.phase(.verifying))
        XCTAssertEqual(run.snapshot().state(for: first), .running(.verifying, nil))
        run.report(.phase(.deleting))
        run.report(.filesDeleted(25, total: 100))
        XCTAssertEqual(run.snapshot().state(for: first), .running(.deleting, .init(deleted: 25, total: 100)))
        run.finish(deleted: true, bytes: 4096, reason: nil)

        XCTAssertTrue(run.begin(second))
        run.finish(deleted: false, bytes: 0, reason: "Files are in use.")
        XCTAssertTrue(run.begin(third))
        run.report(.phase(.deleting))
        run.finish(deleted: false, bytes: 1024, reason: "Could not finish deleting.")
        time = 107

        let snapshot = run.snapshot()
        XCTAssertEqual(snapshot.state(for: first), .deleted(4096))
        XCTAssertEqual(snapshot.state(for: second), .kept("Files are in use."))
        XCTAssertEqual(snapshot.state(for: third), .failed("Could not finish deleting."))
        XCTAssertEqual(snapshot.count, 3)
        XCTAssertEqual(snapshot.pending, 0)
        XCTAssertNil(snapshot.current)
        XCTAssertEqual(snapshot.freed, 5120)
        XCTAssertEqual(snapshot.elapsed, 7)
    }

    func testCancelLetsCurrentEntryFinishAndLeavesRestPending() {
        let run = CleanupDeletionRun(items: [first, second, third], logger: { _ in })
        XCTAssertTrue(run.begin(first))
        run.finish(deleted: true, bytes: 4096, reason: nil)
        XCTAssertTrue(run.begin(second))
        run.requestCancel()
        run.report(.phase(.deleting))
        run.report(.filesDeleted(2, total: 2))
        XCTAssertEqual(run.snapshot().state(for: second), .running(.deleting, .init(deleted: 2, total: 2)))
        run.finish(deleted: true, bytes: 8192, reason: nil)
        XCTAssertFalse(run.begin(third))

        let snapshot = run.snapshot()
        XCTAssertTrue(snapshot.cancellationRequested)
        XCTAssertEqual(snapshot.state(for: first), .deleted(4096))
        XCTAssertEqual(snapshot.state(for: second), .deleted(8192))
        XCTAssertEqual(snapshot.state(for: third), .pending)
        XCTAssertEqual(snapshot.count, 2)
        XCTAssertEqual(snapshot.pending, 1)
    }

    func testCancelStopsTheChecksButNeverAnItemThatIsLosingFiles() {
        let run = CleanupDeletionRun(items: [first, second], logger: { _ in })
        XCTAssertTrue(run.begin(first))
        XCTAssertFalse(run.shouldStopPreparing())
        run.report(.phase(.deleting))
        run.requestCancel()
        XCTAssertFalse(run.shouldStopPreparing())
        run.report(.phase(.verifying))
        XCTAssertFalse(run.shouldStopPreparing())
        run.finish(deleted: true, bytes: 1, reason: nil)
        XCTAssertTrue(run.shouldStopPreparing())

        let waiting = CleanupDeletionRun(items: [first], logger: { _ in })
        XCTAssertTrue(waiting.begin(first))
        waiting.reportWaiting("Chrome", 12.7)
        XCTAssertEqual(waiting.snapshot().waiting?.name, "Chrome")
        XCTAssertEqual(waiting.snapshot().waiting?.seconds, 12)
        waiting.requestCancel()
        XCTAssertTrue(waiting.shouldStopPreparing())
        waiting.abandon()
        XCTAssertNil(waiting.snapshot().waiting)
        XCTAssertEqual(waiting.snapshot().state(for: first), .pending)
    }

    func testWhatStoppedByCancelingIsNotRunAndWaitingIsClearedByTheNextUpdate() {
        let item = CleanupDeletionRun.Item(id: "codex", name: "Codex", path: nil, estimatedBytes: 10_000)
        let run = CleanupDeletionRun(items: [item], logger: { _ in })
        XCTAssertTrue(run.begin(item))
        run.report(.waiting("Waiting for Codex."))
        XCTAssertEqual(run.snapshot().waitingMessage, "Waiting for Codex.")
        run.report(.filesDeleted(1, total: 4))
        XCTAssertNil(run.snapshot().waitingMessage)
        run.report(.note("This one is slower."))
        run.report(.filesDeleted(2, total: 4))
        XCTAssertEqual(run.snapshot().note, "This one is slower.", "It stays while the row lasts")
        let partial = CleanupPartialDeletion(deletedFolders: ["A"], keptFolders: ["B"], notRun: "C")
        XCTAssertEqual(partial.detail, tx("A (kept: B) · not run: C", "A (conservado: B) · sin ejecutar: C"))
        XCTAssertEqual(CleanupPartialDeletion(deletedFolders: ["A"], keptFolders: [], notRun: "C").detail,
                       tx("A · not run: C", "A · sin ejecutar: C"))
        run.finish(deleted: false, bytes: 4_000, reason: nil, partial: partial)
        XCTAssertNil(run.snapshot().note)
        let breakdown = run.snapshot().breakdown
        XCTAssertEqual([breakdown.deleted, breakdown.retained.bytes, breakdown.pending.bytes, breakdown.difference], [4_000, 0, 6_000, 0])
    }

    func testDockerSpaceIsShownApartFromWhatTheMacRecovered() {
        var docker = CleanupDeletionRun.Item(id: "docker", name: "Docker", path: nil, estimatedBytes: 5_000)
        docker.recoversLater = true
        let cache = CleanupDeletionRun.Item(id: "cache", name: "cache", path: nil, estimatedBytes: 1_000)
        // Docker measured less than its images claimed, because they share layers.
        // Nothing freed is a result. Only a nil means Docker could not tell, and then the scan's figure is shown as an estimate.
        for (measured, later, estimated, difference) in [(Int64?.some(3_000), Int64(3_000), Int64(0), Int64(2_000)), (0, 0, 0, 5_000), (nil, 0, 5_000, 0)] {
            let run = CleanupDeletionRun(items: [docker, cache], logger: { _ in })
            XCTAssertTrue(run.begin(docker))
            run.finish(deleted: true, bytes: measured, reason: nil)
            XCTAssertTrue(run.begin(cache))
            run.finish(deleted: true, bytes: 1_000, reason: nil)
            let snapshot = run.snapshot()
            XCTAssertEqual(snapshot.freed, 1_000)
            XCTAssertEqual([snapshot.breakdown.deleted, snapshot.breakdown.later, snapshot.breakdown.laterEstimated, snapshot.breakdown.difference],
                           [1_000, later, estimated, difference])
            XCTAssertEqual(snapshot.breakdown.shortfalls, difference > 0 ? [.docker: difference] : [:])
        }
    }

    func testThrottleDeliversLatestStateAndFinalUpdate() {
        let run = CleanupDeletionRun(items: [first], logger: { _ in })
        XCTAssertTrue(run.begin(first))
        let finished = expectation(description: "final snapshot")
        var deliveries: [TimeInterval] = []
        run.observe { snapshot in
            XCTAssertTrue(Thread.isMainThread)
            deliveries.append(ProcessInfo.processInfo.systemUptime)
            switch deliveries.count {
            case 1:
                for count in 0...500 {
                    run.report(.filesDeleted(count, total: 500))
                }
            case 2:
                XCTAssertEqual(snapshot.state(for: self.first), .running(.checking, .init(deleted: 500, total: 500)))
                run.finish(deleted: true, bytes: 4096, reason: nil)
                run.complete(.init(result: .init(freed: 4096, browserIssues: [], skipped: 0),
                                   removedWorktrees: [], processedOfferIDs: [self.first.id]))
            default:
                XCTAssertNotNil(snapshot.completion)
                XCTAssertEqual(snapshot.state(for: self.first), .deleted(4096))
                finished.fulfill()
            }
        }
        wait(for: [finished], timeout: 5)
        XCTAssertEqual(deliveries.count, 3)
        for (earlier, later) in zip(deliveries, deliveries.dropFirst()) {
            XCTAssertGreaterThanOrEqual(later - earlier, 0.1)
        }
    }

    func testLogRecordsOneLinePerProcessedItemWithoutPersonalPaths() {
        let path = "/Users/test/private repo/cache"
        let pathInTitle = CleanupDeletionRun.Item(id: "unsafe", name: path + "\nforged line", path: path)
        var lines: [String] = []
        let run = CleanupDeletionRun(items: [first, second, third, pathInTitle], logger: { lines.append($0) })
        for item in [first, second, pathInTitle] {
            XCTAssertTrue(run.begin(item))
            if item.id != second.id {
                run.report(.phase(.backingUp))
                run.report(.phase(.verifying))
                run.report(.phase(.deleting))
                run.report(.phase(.deleting))
            }
            run.finish(deleted: item.id == first.id, bytes: item.id == first.id ? 4096 : 0,
                       reason: "Could not remove " + path + "\nprivate tool output")
        }
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines[0].contains("build cache"))
        XCTAssertTrue(lines[0].contains("start_uptime="))
        XCTAssertTrue(lines[0].contains("result=deleted bytes=4096"))
        XCTAssertTrue(lines[1].contains("result=kept reason="))
        XCTAssertTrue(lines[2].contains("result=failed reason="))
        XCTAssertTrue(lines[0].contains("backingUp@"))
        XCTAssertTrue(lines[0].contains("verifying@"))
        XCTAssertEqual(lines[0].components(separatedBy: "deleting@").count, 2)
        let hash = try? XCTUnwrap(lines[0].split(separator: " ").first { $0.hasPrefix("path=") })
        XCTAssertEqual(hash?.dropFirst(5).count, 12)
        if let hash { XCTAssertTrue(lines[2].contains(hash)) }
        for line in lines {
            XCTAssertTrue(line.contains("elapsed="))
            XCTAssertFalse(line.contains("/Users/"))
            XCTAssertFalse(line.contains("private repo"))
            XCTAssertFalse(line.contains("private tool output"))
            XCTAssertFalse(line.contains("forged line"))
            XCTAssertFalse(line.contains("\n"))
        }
    }
}
