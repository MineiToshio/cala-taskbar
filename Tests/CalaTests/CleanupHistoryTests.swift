import Darwin
import XCTest
@testable import Cala

final class CleanupHistoryTests: XCTestCase {
    private var directory: URL!
    private var now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cala-history-tests-" + UUID().uuidString, isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func history(maxBytes: Int = CleanupHistory.defaultMaxBytes, directory: URL? = nil) -> CleanupHistory {
        CleanupHistory(directory: directory ?? self.directory, clock: { self.now }, maxBytes: maxBytes)
    }

    private func records(_ url: URL) throws -> [[String: Any]] {
        let text = try String(contentsOf: url, encoding: .utf8)
        return try text.split(separator: "\n").map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
    }

    private func info() -> CleanupHistory.RunInfo {
        .init(appVersion: "1.2.3", appBuild: "45", account: "tester", tab: "safe", conversationFilter: "olderThan30Days",
              rows: [.init(id: "agentHistory:claude:olderThan30Days", title: "Claude Code", source: "agentHistory",
                           filter: "olderThan30Days")],
              worktrees: [.init(id: "/work/tree", title: "feature")], selectedItems: 2, estimatedBytes: 4096)
    }

    private func finishedRun(_ history: CleanupHistory) -> CleanupHistory.Run {
        let run = history.beginRun(info())
        run.beginItem(.init(id: "item", title: "Cache", source: "toolCaches", paths: ["/Users/x/Library/Caches/a"],
                            estimatedBytes: 10))
        run.finishItem(result: "deleted", freedBytes: 10, reason: nil)
        run.end(measuredFreedBytes: 10, canceled: false)
        return run
    }

    func testBoundedFlushTimesOutThenDrainsTheFinalRecord() throws {
        let queue = DispatchQueue(label: "test.cleanup-history")
        let history = CleanupHistory(directory: directory, queue: queue)
        queue.suspend()
        _ = finishedRun(history)
        XCTAssertFalse(history.flush(timeout: .now() + 0.1))
        queue.resume()
        XCTAssertTrue(history.flush(timeout: .now() + 1))
        XCTAssertEqual(try records(history.url).last?["type"] as? String, "end")
    }

    func testRunItemAndEndRecordsHaveTheDocumentedShape() throws {
        let history = history()
        let run = history.beginRun(info())
        run.recordFreeSpace(before: 1000, after: 1500)
        run.beginItem(.init(id: "toolCaches:npm", title: "npm", source: "toolCaches",
                            paths: ["/Users/x/.npm/_cacache"], estimatedBytes: 600))
        run.noteClosedProcess(pid: 99, name: "node")
        run.noteClosedApp("Browser")
        run.finishItem(result: "deleted", freedBytes: 500, reason: nil)
        run.beginItem(.init(id: "toolCaches:pip", title: "pip", source: "toolCaches", paths: ["/Users/x/pip"]))
        run.finishItem(result: "kept", freedBytes: 0, reason: "In use.")
        run.noteReopenedApp("Browser")
        run.end(measuredFreedBytes: 480, canceled: false)
        history.flush()

        let lines = try records(history.url)
        XCTAssertEqual(lines.map { $0["type"] as? String }, ["run", "item", "item", "end"])
        XCTAssertTrue(lines.allSatisfy { $0["run"] as? String == run.id && $0["v"] as? Int == 1 })
        let start = lines[0]
        XCTAssertEqual((start["app"] as? [String: String]) ?? [:], ["version": "1.2.3", "build": "45"])
        XCTAssertEqual(start["account"] as? String, "tester")
        XCTAssertEqual(start["tab"] as? String, "safe")
        XCTAssertEqual(start["conversationFilter"] as? String, "olderThan30Days")
        let rows = try XCTUnwrap(start["rows"] as? [[String: String]])
        XCTAssertEqual(rows.first?["title"], "Claude Code")
        XCTAssertEqual(rows.first?["filter"], "olderThan30Days")
        XCTAssertEqual((start["worktrees"] as? [[String: String]])?.first?["id"], "/work/tree")
        XCTAssertEqual((start["selection"] as? [String: Any])?["items"] as? Int, 2)
        // ISO 8601 with a numeric offset (or Z), fractional seconds, parseable back.
        let stamp = try XCTUnwrap(start["ts"] as? String)
        XCTAssertNotNil(stamp.range(of: #"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}([+-]\d\d:\d\d|Z)$"#, options: .regularExpression))

        let item = lines[1]
        XCTAssertEqual(item["id"] as? String, "toolCaches:npm")
        XCTAssertEqual(item["paths"] as? [String], ["/Users/x/.npm/_cacache"], "real paths, not hashes")
        XCTAssertEqual(item["estimatedBytes"] as? Int, 600)
        XCTAssertEqual(item["freedBytes"] as? Int, 500)
        XCTAssertEqual(item["result"] as? String, "deleted")
        XCTAssertNil(item["reason"])
        XCTAssertEqual((item["closedProcesses"] as? [[String: Any]])?.first?["name"] as? String, "node")
        XCTAssertEqual(item["closedApps"] as? [String], ["Browser"])
        XCTAssertNil(item["conversations"])
        XCTAssertEqual(lines[2]["result"] as? String, "kept")
        XCTAssertEqual(lines[2]["reason"] as? String, "In use.")
        XCTAssertNil(lines[2]["closedProcesses"], "details of one item never leak into the next")

        let end = lines[3]
        XCTAssertEqual(end["items"] as? Int, 2)
        XCTAssertEqual(end["results"] as? [String: Int], ["deleted": 1, "kept": 1])
        XCTAssertEqual(end["freedBytes"] as? Int, 500)
        XCTAssertEqual(end["measuredFreedBytes"] as? Int, 480)
        XCTAssertEqual(end["freeBytesBefore"] as? Int, 1000)
        XCTAssertEqual(end["freeBytesAfter"] as? Int, 1500)
        XCTAssertEqual(end["appsReopened"] as? [String], ["Browser"])
        XCTAssertEqual(end["canceled"] as? Bool, false)
        XCTAssertNotNil(end["elapsedSeconds"] as? Double)
    }

    func testFileIsPrivateAndTheFolderIsCreatedPrivate() throws {
        let history = history()
        _ = finishedRun(history)
        history.flush()
        var st = stat()
        XCTAssertEqual(lstat(history.url.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)
        XCTAssertEqual(lstat(directory.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o700)
        // A file that was left readable by others is tightened on the next write.
        chmod(history.url.path, 0o644)
        _ = finishedRun(history)
        history.flush()
        XCTAssertEqual(lstat(history.url.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)
        XCTAssertEqual(history.failureCount, 0)
    }

    func testEachConversationGetsItsOwnRecordWithRealIdsPathsAndCodexExit() throws {
        let history = history()
        let run = history.beginRun(info())
        let activity = now.addingTimeInterval(-40 * 86_400)
        let claude = CleanupHistory.Conversation(id: "aaaa", source: "claude", paths: ["/h/.claude/projects/p/aaaa.jsonl"],
                                                 lastActivity: activity, bytes: 300)
        let codex = CleanupHistory.Conversation(id: "bbbb", source: "codex", paths: ["/h/.codex/sessions/rollout-bbbb.jsonl"],
                                                lastActivity: activity, bytes: 200)
        let never = CleanupHistory.Conversation(id: "cccc", source: "codex", paths: ["/h/.codex/sessions/rollout-cccc.jsonl"])
        run.beginItem(.init(id: "agentHistory:codex:all", title: "Codex", source: "agentHistory",
                            conversations: [claude, codex, never]))
        run.noteConversation(.init(id: "aaaa", source: "claude", freedBytes: 300, result: "deleted"))
        var deleted = CleanupHistory.Conversation(id: "bbbb", source: "codex", freedBytes: 200, result: "failed",
                                                  reason: "Codex could not delete the conversation.", threadIDs: ["bbbb", "dddd"])
        deleted.codexDeleteID = "bbbb"
        deleted.codexExitCode = 1
        run.noteConversation(deleted)
        run.finishItem(result: "partial", freedBytes: 500, reason: "1 deleted, 2 kept")
        run.end(measuredFreedBytes: nil, canceled: false)
        history.flush()

        let lines = try records(history.url)
        let item = try XCTUnwrap(lines.first { $0["type"] as? String == "item" })
        XCTAssertEqual(item["paths"] as? [String], [], "the conversations carry the paths")
        let list = try XCTUnwrap(item["conversations"] as? [[String: Any]])
        XCTAssertEqual(list.map { $0["id"] as? String }, ["aaaa", "bbbb", "cccc"])
        XCTAssertEqual(list[0]["result"] as? String, "deleted")
        XCTAssertEqual(list[0]["paths"] as? [String], ["/h/.claude/projects/p/aaaa.jsonl"])
        XCTAssertEqual(list[0]["bytes"] as? Int, 300)
        XCTAssertNotNil(list[0]["lastActivity"] as? String)
        XCTAssertEqual(list[0]["source"] as? String, "claude")
        XCTAssertEqual(list[1]["result"] as? String, "failed")
        XCTAssertEqual(list[1]["threadIds"] as? [String], ["bbbb", "dddd"])
        let delete = try XCTUnwrap(list[1]["codexDelete"] as? [String: Any])
        XCTAssertEqual(delete["id"] as? String, "bbbb")
        XCTAssertEqual(delete["exitCode"] as? Int, 1)
        XCTAssertEqual(list[2]["result"] as? String, "unknown", "nobody said what happened to it, so the record does not guess")
        let end = try XCTUnwrap(lines.last)
        XCTAssertEqual(end["conversationResults"] as? [String: Int], ["deleted": 1, "failed": 1, "unknown": 1])
    }

    func testRecordsOlderThan90DaysAreDroppedOncePerRun() throws {
        let old = history()
        now = now.addingTimeInterval(-100 * 86_400)
        let oldRun = finishedRun(old)
        old.flush()
        now = now.addingTimeInterval(50 * 86_400)
        let middle = finishedRun(old)
        old.flush()
        XCTAssertEqual(try records(old.url).count, 6)

        // 100 days after the first run: the first run is past 90 days, the second (50 days ago) is not.
        now = now.addingTimeInterval(50 * 86_400)
        let current = history()
        let latest = current.beginRun(info())
        current.flush()
        let lines = try records(current.url)
        XCTAssertFalse(lines.contains { $0["run"] as? String == oldRun.id })
        XCTAssertEqual(lines.filter { $0["run"] as? String == middle.id }.count, 3)
        XCTAssertEqual(lines.last?["run"] as? String, latest.id)
        var st = stat()
        XCTAssertEqual(lstat(current.url.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)
        // Items written during the run do not prune again: a stale line appended by hand survives until the next run.
        let handle = try FileHandle(forWritingTo: current.url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"ts\":\"2020-01-01T00:00:00.000Z\",\"type\":\"run\",\"run\":\"stale\"}\n".utf8))
        try handle.close()
        latest.beginItem(.init(id: "i", title: "i"))
        latest.finishItem(result: "deleted", freedBytes: 1, reason: nil)
        latest.end(measuredFreedBytes: nil, canceled: false)
        current.flush()
        XCTAssertTrue(try records(current.url).contains { $0["run"] as? String == "stale" })
        _ = current.beginRun(info())
        current.flush()
        XCTAssertFalse(try records(current.url).contains { $0["run"] as? String == "stale" })
    }

    func testFileRotatesAtTheCapAndKeepsOnlyOnePreviousFile() throws {
        let history = history(maxBytes: 4000)
        var total = 0
        for _ in 0..<12 {
            _ = finishedRun(history)
            total += 3
            history.flush()
            let size = (try FileManager.default.attributesOfItem(atPath: history.url.path)[.size] as? NSNumber)?.intValue ?? 0
            XCTAssertLessThanOrEqual(size, 4000)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: history.previousURL.path))
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        XCTAssertEqual(names, [CleanupHistory.previousFileName, CleanupHistory.fileName])
        let kept = try records(history.url).count + records(history.previousURL).count
        XCTAssertLessThan(kept, total, "older generations are discarded")
        XCTAssertGreaterThan(try records(history.previousURL).count, 0)
        var st = stat()
        XCTAssertEqual(lstat(history.previousURL.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)
    }

    func testAnOversizedFileFromAnEarlierVersionRotatesWhenTheRunStarts() throws {
        let small = history(maxBytes: 100_000)
        for _ in 0..<5 { _ = finishedRun(small) }
        small.flush()
        let capped = history(maxBytes: 1000)
        _ = capped.beginRun(info())
        capped.flush()
        XCTAssertTrue(FileManager.default.fileExists(atPath: capped.previousURL.path))
        XCTAssertEqual(try records(capped.url).count, 1)
    }

    func testALoggingFailureNeverThrowsIntoTheDeletion() throws {
        // The "folder" is a regular file, so nothing can be created below it.
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let blocker = directory.appendingPathComponent("blocker")
        FileManager.default.createFile(atPath: blocker.path, contents: Data("x".utf8))
        let history = history(directory: blocker)
        let run = history.beginRun(info())
        run.beginItem(.init(id: "a", title: "a"))
        run.noteConversation(.init(id: "x", source: "claude"))
        run.finishItem(result: "deleted", freedBytes: 5, reason: nil)
        run.end(measuredFreedBytes: nil, canceled: false)
        history.flush()
        XCTAssertGreaterThan(history.failureCount, 0)
        XCTAssertNil(CleanupHistory.activeRun, "a finished run stops collecting details even when logging failed")
    }

    func testItemsThatNeverStartedAreRecordedAsSkippedByTheDeletionRun() throws {
        let history = history()
        let log = history.beginRun(info())
        let items = ["one", "two", "three"].map {
            CleanupDeletionRun.Item(id: $0, name: $0, path: "/p/" + $0, estimatedBytes: 7)
        }
        let run = CleanupDeletionRun(items: items, logger: { _ in }, history: log)
        XCTAssertTrue(run.begin(items[0]))
        run.finish(deleted: true, bytes: 7, reason: nil)
        run.markPendingNotExecuted(reason: "Stopped.")
        let result = CleanupResult(freed: 7, browserIssues: [], skipped: 2)
        run.complete(.init(result: result, removedWorktrees: [], processedOfferIDs: [], diskChange: 7))
        history.flush()

        let lines = try records(history.url)
        XCTAssertEqual(lines.map { $0["type"] as? String }, ["run", "item", "item", "item", "end"])
        let skipped = lines.filter { $0["result"] as? String == "skipped" }
        XCTAssertEqual(Set(skipped.compactMap { $0["id"] as? String }), ["two", "three"])
        XCTAssertEqual(skipped.first?["reason"] as? String, "Stopped.")
        XCTAssertEqual(skipped.first?["paths"] as? [String], ["/p/two"])
        XCTAssertEqual(lines.last?["results"] as? [String: Int], ["deleted": 1, "skipped": 2])
        XCTAssertEqual(lines.last?["measuredFreedBytes"] as? Int, 7)
    }

    func testDeletionRunMapsKeptFailedAndPartialAndLetsHelpersAddDetails() throws {
        let history = history()
        let log = history.beginRun(info())
        let items = ["a", "b", "c"].map { CleanupDeletionRun.Item(id: $0, name: $0, path: nil) }
        let run = CleanupDeletionRun(items: items, logger: { _ in }, history: log)
        XCTAssertTrue(run.begin(items[0]))
        CleanupHistory.activeRun?.noteClosedProcess(pid: 7, name: "tool")
        run.finish(deleted: false, bytes: 0, reason: "Busy.", kept: true)
        XCTAssertTrue(run.begin(items[1]))
        run.finish(deleted: false, bytes: 0, reason: nil, kept: false)
        XCTAssertTrue(run.begin(items[2]))
        run.finish(deleted: false, bytes: 40, reason: nil, partial: .init(deletedFolders: ["x"], keptFolders: ["y"]))
        run.complete(.init(result: CleanupResult(freed: 40, browserIssues: [], skipped: 3, measured: false),
                           removedWorktrees: [], processedOfferIDs: [], discovery: nil))
        history.flush()
        let items2 = try records(history.url).filter { $0["type"] as? String == "item" }
        XCTAssertEqual(items2.map { $0["result"] as? String }, ["kept", "failed", "partial"])
        XCTAssertEqual(items2[0]["reason"] as? String, "Busy.")
        XCTAssertEqual((items2[0]["closedProcesses"] as? [[String: Any]])?.first?["pid"] as? Int, 7)
        XCTAssertNotNil(items2[1]["reason"])
        XCTAssertEqual(items2[2]["freedBytes"] as? Int, 40)
        XCTAssertEqual(try records(history.url).last?["results"] as? [String: Int], ["kept": 1, "failed": 1, "partial": 1])
        XCTAssertNil(try records(history.url).last?["measuredFreedBytes"])
    }

    // MARK: Hostile or damaged locations

    private func makeDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    /// Runs a whole history run on a worker thread and fails the test if it does not finish (FIFO safety).
    private func finishesWithin(_ seconds: TimeInterval, _ work: @escaping () -> Void) -> Bool {
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { work(); done.signal() }
        return done.wait(timeout: .now() + seconds) == .success
    }

    func testASymlinkedFolderWritesNothingOutside() throws {
        let outside = directory.deletingLastPathComponent().appendingPathComponent("outside-" + UUID().uuidString)
        try makeDirectory(outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: outside)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = history()
        _ = finishedRun(history)
        history.flush()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), [])
        XCTAssertGreaterThan(history.failureCount, 0)
    }

    func testASymlinkedFileIsNeverFollowed() throws {
        try makeDirectory(directory)
        let target = directory.deletingLastPathComponent().appendingPathComponent("target-" + UUID().uuidString)
        FileManager.default.createFile(atPath: target.path, contents: Data("keep\n".utf8))
        defer { try? FileManager.default.removeItem(at: target) }
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent(CleanupHistory.fileName),
                                                   withDestinationURL: target)
        let history = history()
        _ = finishedRun(history)
        history.flush()
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "keep\n")
        XCTAssertGreaterThan(history.failureCount, 0)
    }

    func testAFolderOpenToOthersIsClosedToThemBeforeWriting() throws {
        try makeDirectory(directory)
        chmod(directory.path, 0o755)
        let history = history()
        _ = finishedRun(history)
        history.flush()
        var st = stat()
        XCTAssertEqual(lstat(directory.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o700)
        XCTAssertEqual(history.failureCount, 0)
    }

    func testAFifoAtTheHistoryNamesNeverBlocksOrIsWritten() throws {
        try makeDirectory(directory)
        for name in [CleanupHistory.fileName, CleanupHistory.previousFileName] {
            XCTAssertEqual(mkfifo(directory.appendingPathComponent(name).path, 0o600), 0)
        }
        let history = history()
        XCTAssertTrue(finishesWithin(5) {
            _ = self.finishedRun(history)
            history.flush()
        }, "a FIFO must not block the history")
        XCTAssertGreaterThan(history.failureCount, 0)
        var st = stat()
        XCTAssertEqual(lstat(history.url.path, &st), 0)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFIFO)
    }

    func testADirectoryAtThePreviousNameIsNotDeletedAndTheCapHolds() throws {
        try makeDirectory(directory)
        let blocker = directory.appendingPathComponent(CleanupHistory.previousFileName)
        try makeDirectory(blocker)
        FileManager.default.createFile(atPath: blocker.appendingPathComponent("precious").path, contents: Data("x".utf8))
        let history = history(maxBytes: 1200)
        for _ in 0..<8 {
            _ = finishedRun(history)
            history.flush()
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: blocker.appendingPathComponent("precious").path))
        let size = (try FileManager.default.attributesOfItem(atPath: history.url.path)[.size] as? NSNumber)?.intValue ?? 0
        XCTAssertLessThanOrEqual(size, 1200, "when rotation fails nothing more is written")
        XCTAssertGreaterThan(size, 0)
        XCTAssertGreaterThan(history.failureCount, 0)
    }

    func testAHalfWrittenLastLineDoesNotSwallowTheNextRecord() throws {
        try makeDirectory(directory)
        FileManager.default.createFile(atPath: directory.appendingPathComponent(CleanupHistory.fileName).path,
                                       contents: Data("{\"ts\":\"2026".utf8), attributes: [.posixPermissions: 0o600])
        let history = history()
        let run = finishedRun(history)
        history.flush()
        let lines = try String(contentsOf: history.url, encoding: .utf8).split(separator: "\n")
        let parsed = lines.compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        XCTAssertEqual(parsed.filter { $0["run"] as? String == run.id }.count, 3)
    }

    func testReverseConversationUpdatesKeepOrderAndMergeFields() throws {
        let history = history(), count = 2000
        let run = history.beginRun(info())
        let entries = (0..<count).map {
            CleanupHistory.Conversation(id: String($0), source: "claude", paths: ["/p/\($0)"], lastActivity: now, bytes: Int64($0))
        }
        run.beginItem(.init(id: "row", title: "Claude", conversations: entries))
        for i in (0...count).reversed() {
            run.noteConversation(.init(id: String(i), source: "claude", result: "kept"))
        }
        run.noteConversation(.init(id: String(count), source: "claude", result: "deleted"))
        run.finishItem(result: "partial", freedBytes: 0, reason: nil)
        run.end(measuredFreedBytes: nil, canceled: false)
        history.flush()
        let notes = try records(history.url).flatMap { $0["conversations"] as? [[String: Any]] ?? [] }
        XCTAssertEqual(notes.compactMap { $0["id"] as? String }, (0...count).map(String.init))
        XCTAssertEqual(notes.last?["result"] as? String, "deleted")
        for (i, note) in notes.prefix(count).enumerated() {
            XCTAssertEqual(note["paths"] as? [String], ["/p/\(i)"])
            XCTAssertEqual(note["bytes"] as? Int, i)
            XCTAssertNotNil(note["lastActivity"])
            XCTAssertEqual(note["result"] as? String, "kept")
        }
    }

    func testAHugeConversationRowIsSplitIntoBoundedLinesWithoutLosingAny() throws {
        let history = history()
        let run = history.beginRun(info())
        let conversations = (0..<3000).map { index in
            CleanupHistory.Conversation(id: "conversation-\(index)", source: "claude",
                                        paths: (0..<3).map { "/Users/x/.claude/projects/some-project-name/\(index)-\($0)-" + String(repeating: "p", count: 80) },
                                        lastActivity: now, bytes: 10)
        }
        run.beginItem(.init(id: "agentHistory:claude:all", title: "Claude Code", source: "agentHistory", conversations: conversations))
        for conversation in conversations.prefix(2) {
            var done = conversation
            done.result = "deleted"
            run.noteConversation(done)
        }
        // One conversation with an enormous list of files is bounded too.
        var many = CleanupHistory.Conversation(id: "many-files", source: "claude",
                                               paths: (0..<5000).map { "/p/\($0)" })
        many.result = "deleted"
        run.noteConversation(many)
        run.finishItem(result: "partial", freedBytes: 20, reason: "Kept because it changed.")
        run.beginItem(.init(id: "long", title: "long reason"))
        run.finishItem(result: "kept", freedBytes: 0, reason: String(repeating: "r", count: 20_000))
        run.end(measuredFreedBytes: nil, canceled: false)
        history.flush()

        let text = try String(contentsOf: history.url, encoding: .utf8)
        let lines = text.split(separator: "\n")
        XCTAssertTrue(lines.allSatisfy { $0.utf8.count <= CleanupHistory.maxLineBytes })
        let allItems = try lines.map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
            .filter { $0["type"] as? String == "item" }
        let long = try XCTUnwrap(allItems.first { $0["id"] as? String == "long" })
        XCTAssertLessThan((long["reason"] as? String)?.utf8.count ?? 0, 5000)
        let items = allItems.filter { $0["id"] as? String != "long" }
        XCTAssertGreaterThan(items.count, 1)
        let total = items.first?["chunks"] as? Int
        XCTAssertEqual(total, items.count)
        XCTAssertEqual(items.compactMap { $0["chunk"] as? Int }, Array(1...items.count))
        let ids = items.flatMap { ($0["conversations"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String } }
        XCTAssertEqual(ids.count, 3001)
        XCTAssertEqual(Set(ids).count, 3001, "every conversation appears exactly once")
        let big = items.flatMap { $0["conversations"] as? [[String: Any]] ?? [] }.first { $0["id"] as? String == "many-files" }
        XCTAssertEqual((big?["paths"] as? [String])?.count, CleanupHistory.maxListEntries)
        XCTAssertEqual(big?["pathsOmitted"] as? Int, 5000 - CleanupHistory.maxListEntries)
    }

    private func oldRecordLine(_ run: String) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return "{\"ts\":\"" + formatter.string(from: now) + "\",\"type\":\"run\",\"run\":\"" + run + "\"}\n"
    }

    func testAPreviousFileOverTheCapIsRemovedEvenWhenTooBigToPrune() throws {
        for size in [1500, 20_000] {   // over the 1000-byte cap; the second is also past twice the cap
            try? FileManager.default.removeItem(at: directory)
            try makeDirectory(directory)
            let previous = directory.appendingPathComponent(CleanupHistory.previousFileName)
            FileManager.default.createFile(atPath: previous.path, contents: Data(repeating: 0x41, count: size),
                                           attributes: [.posixPermissions: 0o600])
            let history = history(maxBytes: 1000)
            _ = history.beginRun(info())
            history.flush()
            XCTAssertFalse(FileManager.default.fileExists(atPath: previous.path), "size \(size)")
            XCTAssertEqual(try records(history.url).count, 1)
        }
    }

    func testAnActiveFileOverTheCapRotatesBeforeTheFirstAppend() throws {
        try makeDirectory(directory)
        let line = oldRecordLine("old")
        let active = directory.appendingPathComponent(CleanupHistory.fileName)
        FileManager.default.createFile(atPath: active.path, contents: Data(String(repeating: line, count: 30).utf8),
                                       attributes: [.posixPermissions: 0o600])
        let history = history(maxBytes: 1000)
        XCTAssertGreaterThan(try FileManager.default.attributesOfItem(atPath: active.path)[.size] as? Int ?? 0, 1000)
        let run = history.beginRun(info())
        history.flush()
        XCTAssertEqual(try records(history.url).map { $0["run"] as? String }, [run.id])
        XCTAssertEqual(try records(history.previousURL).count, 30)
    }

    func testAConversationTooBigForOneLineKeepsItsIdentityAndOutcome() throws {
        let history = history()
        let run = history.beginRun(info())
        var huge = CleanupHistory.Conversation(id: "huge-one", source: "codex", paths: ["/a", "/b", "/c"],
                                               lastActivity: now, bytes: 77, freedBytes: 11, result: "kept",
                                               reason: "Open elsewhere.")
        huge.threadIDs = (0..<50).map { _ in String(repeating: "t", count: 10_000) }
        let small = CleanupHistory.Conversation(id: "small-one", source: "codex", result: "deleted")
        run.beginItem(.init(id: "row", title: "Codex", conversations: [huge, small]))
        run.noteConversation(huge)
        run.noteConversation(small)
        run.finishItem(result: "partial", freedBytes: 11, reason: nil)
        run.end(measuredFreedBytes: nil, canceled: false)
        history.flush()
        let text = try String(contentsOf: history.url, encoding: .utf8)
        XCTAssertTrue(text.split(separator: "\n").allSatisfy { $0.utf8.count <= CleanupHistory.maxLineBytes })
        let item = try XCTUnwrap(try records(history.url).first { $0["type"] as? String == "item" })
        let list = try XCTUnwrap(item["conversations"] as? [[String: Any]])
        let kept = try XCTUnwrap(list.first { $0["id"] as? String == "huge-one" })
        XCTAssertEqual(kept["result"] as? String, "kept")
        XCTAssertEqual(kept["reason"] as? String, "Open elsewhere.")
        XCTAssertEqual(kept["bytes"] as? Int, 77)
        XCTAssertNotNil(kept["lastActivity"] as? String)
        XCTAssertEqual(kept["pathsOmitted"] as? Int, 3)
        XCTAssertNil(kept["paths"])
        XCTAssertEqual(list.count, 2)
    }

    func testAnOlderFreeSpaceReadingNeverReplacesANewerOneInTheCleanupWindow() {
        let model = CleanupModel()
        let older = DiskSpaceCache.Reading(info: DiskInfo(total: 100, available: 10, purgeable: 0), sequence: 4)
        let newer = DiskSpaceCache.Reading(info: DiskInfo(total: 100, available: 90, purgeable: 0), sequence: 5)
        model.publishDisk(newer)
        model.publishDisk(older)
        XCTAssertEqual(model.disk?.available, 90)
        model.publishDisk(.init(info: DiskInfo(total: 100, available: 95, purgeable: 0), sequence: 6))
        XCTAssertEqual(model.disk?.available, 95)
    }

    func testTestsNeverUseTheRealLogFolder() {
        XCTAssertTrue(AppPaths.isRunningTests)
        XCTAssertEqual(WorktreeRemoval.trashLogURL.deletingLastPathComponent().standardizedFileURL, AppPaths.logDirectory.standardizedFileURL)
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Cala", isDirectory: true)
        XCTAssertNotEqual(AppPaths.logDirectory.standardizedFileURL, support.standardizedFileURL)
        XCTAssertNotEqual(CleanupHistory.shared.directory.standardizedFileURL, support.standardizedFileURL)
        XCTAssertEqual(CleanupHistory.shared.directory.standardizedFileURL, AppPaths.logDirectory.standardizedFileURL)
        XCTAssertTrue(AppPaths.logDirectory.path.hasPrefix(FileManager.default.temporaryDirectory.path))
    }
}

final class DiskSpaceCacheTests: XCTestCase {
    private var now = Date(timeIntervalSince1970: 1_000)
    private var calls = 0
    private var value: DiskInfo? = DiskInfo(total: 100, available: 50, purgeable: 0)

    private func cache() -> DiskSpaceCache {
        DiskSpaceCache(clock: { self.now }, reader: {
            self.calls += 1
            return self.value
        })
    }

    func testAsyncReadingReturnsImmediatelyAndSharesInFlightMeasurement() {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let cache = DiskSpaceCache(reader: {
            started.signal()
            _ = release.wait(timeout: .now() + 4)
            return DiskInfo(total: 100, available: 50, purgeable: 0)
        })
        let delivered = expectation(description: "both callers receive the same reading")
        delivered.expectedFulfillmentCount = 2
        var sequences: [Int] = []
        let update: (DiskSpaceCache.Reading) -> Void = { reading in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertEqual(reading.info?.available, 50)
            sequences.append(reading.sequence)
            delivered.fulfill()
        }
        XCTAssertNil(cache.currentAsync(update))
        XCTAssertEqual(started.wait(timeout: .now() + 4), .success)
        XCTAssertNil(cache.currentAsync(update))
        release.signal()
        wait(for: [delivered], timeout: 4)
        XCTAssertEqual(cache.reads, 1)
        XCTAssertEqual(sequences, [1, 1])
    }

    func testRepeatedTicksShareOneCallbackAndInvalidationDropsTheOldReading() {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        var calls = 0
        let cache = DiskSpaceCache(reader: {
            calls += 1
            if calls == 1 {
                started.signal()
                _ = release.wait(timeout: .now() + 5)
            }
            return DiskInfo(total: 100, available: Int64(calls), purgeable: 0)
        })
        let subscriber = UUID()
        let delivered = expectation(description: "only the latest tick receives the new reading")
        XCTAssertNil(cache.currentAsync(subscriber: subscriber) { _ in XCTFail("superseded callback") })
        XCTAssertEqual(started.wait(timeout: .now() + 5), .success)
        cache.invalidate()
        XCTAssertNil(cache.currentAsync(subscriber: subscriber) { reading in
            XCTAssertEqual(reading.info?.available, 2)
            delivered.fulfill()
        })
        release.signal()
        wait(for: [delivered], timeout: 5)
        XCTAssertEqual(cache.reads, 2)
    }

    func testAReadingIsReusedForThirtySecondsThenRefreshed() {
        let cache = cache()
        XCTAssertEqual(cache.current()?.available, 50)
        value = DiskInfo(total: 100, available: 40, purgeable: 0)
        now = now.addingTimeInterval(29.9)
        XCTAssertEqual(cache.current()?.available, 50)
        XCTAssertEqual(calls, 1)
        now = now.addingTimeInterval(0.2)
        XCTAssertEqual(cache.current()?.available, 40)
        XCTAssertEqual(calls, 2)
    }

    func testPollingEveryThreeSecondsReadsTheSystemOncePerHalfMinute() {
        let cache = cache()
        for _ in 0..<200 { // 10 minutes of the tray tick (3 s) plus the 2 s system panel timer
            _ = cache.current()
            now = now.addingTimeInterval(2)
            _ = cache.current()
            now = now.addingTimeInterval(1)
        }
        XCTAssertEqual(calls, 20, "10 minutes: one reading every 30 s instead of one per call")
    }

    func testWhileDeletingTheReadingIsAtMostFiveSecondsOld() {
        let cache = cache()
        _ = cache.current()
        cache.deletionInProgress = true
        now = now.addingTimeInterval(4.9)
        _ = cache.current()
        XCTAssertEqual(calls, 1)
        now = now.addingTimeInterval(0.2)
        _ = cache.current()
        XCTAssertEqual(calls, 2)
        cache.deletionInProgress = false
        now = now.addingTimeInterval(6)
        _ = cache.current()
        XCTAssertEqual(calls, 2, "back to the 30 s window")
    }

    func testFreshAndInvalidateReadAgainAndSimultaneousCallsShareOneReading() {
        let cache = cache()
        _ = cache.current()
        now = now.addingTimeInterval(1)
        value = DiskInfo(total: 100, available: 10, purgeable: 0)
        XCTAssertEqual(cache.fresh()?.available, 10)
        XCTAssertEqual(calls, 2)
        value = DiskInfo(total: 100, available: 5, purgeable: 0)
        cache.invalidate()
        XCTAssertEqual(cache.current()?.available, 5)
        XCTAssertEqual(calls, 3)

        // Many threads asking at once while the clock is frozen read the system once.
        let group = DispatchGroup()
        now = now.addingTimeInterval(60)
        for _ in 0..<20 {
            DispatchQueue.global().async(group: group) { _ = cache.current() }
        }
        group.wait()
        XCTAssertEqual(calls, 4)
        // A forced reading asked for at the same instant is satisfied by the reading just taken...
        XCTAssertEqual(cache.fresh()?.available, 5)
        XCTAssertEqual(calls, 4)
        // ...but one asked for later is not.
        now = now.addingTimeInterval(0.5)
        XCTAssertEqual(cache.fresh()?.available, 5)
        XCTAssertEqual(calls, 5)
    }

    func testASlowMeasurementNeverHoldsUpMarkingOrInvalidating() {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let cache = DiskSpaceCache(clock: { self.now }, reader: {
            started.signal()
            _ = release.wait(timeout: .now() + 10)
            return DiskInfo(total: 100, available: 50, purgeable: 0)
        })
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { _ = cache.fresh(); finished.signal() }
        XCTAssertEqual(started.wait(timeout: .now() + 5), .success)

        // The measurement is in flight right now: none of these may wait for it.
        let begin = Date()
        cache.deletionInProgress = true
        cache.invalidate()
        let stale = cache.current()
        cache.deletionInProgress = false
        XCTAssertLessThan(Date().timeIntervalSince(begin), 0.5)
        XCTAssertNil(stale, "a second caller gets the previous value (none yet) instead of querying again")
        release.signal()
        XCTAssertEqual(finished.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(cache.reads, 1)
    }

    func testEachMeasurementGetsAHigherSequenceAndASharedReadingKeepsItsOwn() {
        let cache = cache()
        let first = cache.freshReading()
        XCTAssertEqual(cache.freshReading().sequence, first.sequence, "same instant: the same reading is shared")
        now = now.addingTimeInterval(1)
        let second = cache.freshReading()
        XCTAssertGreaterThan(second.sequence, first.sequence)
        now = now.addingTimeInterval(60)
        _ = cache.current()
        now = now.addingTimeInterval(1)
        XCTAssertGreaterThan(cache.freshReading().sequence, second.sequence + 1)
    }

    func testAFailedReadingIsRetriedSoonerThanAGoodOne() {
        value = nil
        let cache = cache()
        XCTAssertNil(cache.current())
        now = now.addingTimeInterval(3)
        XCTAssertNil(cache.current())
        XCTAssertEqual(calls, 1, "not retried in a tight loop")
        now = now.addingTimeInterval(3)
        value = DiskInfo(total: 100, available: 20, purgeable: 0)
        XCTAssertEqual(cache.current()?.available, 20)
        XCTAssertEqual(calls, 2)
    }

    func testAnExplicitMaxAgeOverridesTheDefault() {
        let cache = cache()
        _ = cache.current()
        now = now.addingTimeInterval(10)
        _ = cache.current(maxAge: 60)
        XCTAssertEqual(calls, 1)
        _ = cache.current(maxAge: 5)
        XCTAssertEqual(calls, 2)
    }
}
