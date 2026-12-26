import Darwin
import SQLite3
import XCTest
@testable import Cala

final class AgentHistorySourceTests: XCTestCase {
    private var fixture: CleanupShardFixture!
    private var source: AgentHistorySource { AgentHistorySource(codexCLIIsRunning: { self.tools.cliIsRunning() }) }
    private var tools: Tools!
    private let day: Double = 86400

    override func setUpWithError() throws {
        fixture = try CleanupShardFixture()
        tools = Tools()
    }

    override func tearDownWithError() throws { try fixture.remove() }

    private final class Tools: ToolRunning, ToolLocating {
        let developerToolsInstalled = false
        var available = true
        var supportsDelete = true
        var failIndexQuery = false
        /// Fails this many index queries, then lets the rest through.
        var failNextIndexQueries = 0
        var cliIsRunning: () -> Bool = { false }
        var deletePaths: [String: String] = [:]
        var failDeleteIDs = Set<String>()
        var onIndexQuery: () -> Void = {}
        var calls = [ToolCommand]()
        var homes = [String?]()

        func executable(_ name: String) -> String? { available && name == "codex" ? "/fake/codex" : nil }

        func run(_ command: ToolCommand, environment: [String: String], cwd: String, isCancelled: () -> Bool) -> ToolOutput {
            calls.append(command)
            if command.executable == "/usr/bin/sqlite3" {
                guard command.arguments.contains("-readonly") else {
                    XCTFail("All index reads must be read-only")
                    return .init(status: 1, stdout: "", stderr: "", timedOut: false, launchFailed: false)
                }
                if command.arguments.contains("-json") { onIndexQuery() }
                let failNext = command.arguments.contains("-json") && failNextIndexQueries > 0
                if failNext { failNextIndexQueries -= 1 }
                if failNext || failIndexQuery && command.arguments.contains("-json") {
                    return .init(status: 1, stdout: "", stderr: "failed query", timedOut: false, launchFailed: false)
                }
                return ToolProcess.live.run(command, environment: environment, cwd: cwd, isCancelled: isCancelled)
            }
            XCTAssertEqual(command.executable, "/fake/codex")
            homes.append(environment["CODEX_HOME"])
            let help = command.arguments == ["delete", "--help"]
            if !help {
                XCTAssertEqual(Array(command.arguments.prefix(2)), ["delete", "--force"])
                XCTAssertNotNil(UUID(uuidString: command.arguments.last ?? ""))
                if let id = command.arguments.last, let path = deletePaths[id] {
                    do { try FileManager.default.removeItem(atPath: path) }
                    catch { XCTFail("Could not remove test fixture: \(error)") }
                }
            }
            if let id = command.arguments.last, !help, failDeleteIDs.contains(id) {
                return .init(status: 1, stdout: "", stderr: "failed", timedOut: false, launchFailed: false)
            }
            return .init(status: 0, stdout: help && supportsDelete ? "Usage: codex delete [OPTIONS] <SESSION>\n --force" : "",
                         stderr: "", timedOut: false, launchFailed: false)
        }

        var indexQueries: Int { calls.filter { $0.executable == "/usr/bin/sqlite3" && $0.arguments.contains("-json") }.count }
        var deletes: [ToolCommand] { calls.filter { $0.arguments.starts(with: ["delete", "--force"]) } }
    }

    private func context(runningApps: [RunningAppInfo] = [], busy: @escaping () -> [String]? = { [] },
                         variables: [String: String] = [:],
                         refreshApps: (() -> [RunningAppInfo])? = nil,
                         resourceUsage: ((String) -> [String]?)? = nil) -> CleanupContext {
        .init(home: fixture.home, environment: .init(path: [], variables: variables), tools: tools, runner: tools,
              runningApps: runningApps, ownBundleID: nil, busyPaths: busy, projects: [], now: fixture.now,
              isCancelled: { false }, sameVolumeAsHome: { CleanupFS.sameVolumeAsHome($0, home: self.fixture.home) },
              refreshRunningApps: refreshApps, resourceUsage: resourceUsage)
    }

    private func row(_ filter: AgentConversationFilter, _ rows: [CleanupRow]) throws -> CleanupRow {
        try XCTUnwrap(rows.first { $0.id == "agentHistory:claude:" + filter.rawValue })
    }

    private func codexRow(_ filter: AgentConversationFilter, _ rows: [CleanupRow]) throws -> CleanupRow {
        try XCTUnwrap(rows.first { $0.id == "agentHistory:codex:" + filter.rawValue })
    }

    private func stamp(_ days: Double) -> String {
        ISO8601DateFormatter().string(from: fixture.now.addingTimeInterval(-days * day))
    }

    private func message(_ days: Double, extra: String = "") -> String {
        "{\"type\":\"user\",\"timestamp\":\"\(stamp(days))\",\"content\":\"\(extra)\"}\n"
    }

    private func uuid() -> String { UUID().uuidString.lowercased() }
    private func transcript(_ id: String) -> String { ".claude/projects/project/" + id + ".jsonl" }
    private func archived(_ id: String, value: Bool, activityDays: Double = 50) throws {
        let activity = fixture.now.addingTimeInterval(-activityDays * day).timeIntervalSince1970 * 1000
        try fixture.json(["cliSessionId": id, "isArchived": value, "lastActivityAt": activity],
                         at: "Library/Application Support/Claude/claude-code-sessions/account/org/local_" + id + ".json")
    }

    @discardableResult private func write(_ relative: String, _ text: String, mtimeDays: Double = 2) throws -> String {
        try fixture.write(Data(text.utf8), at: relative)
        try fixture.date(relative, fixture.now.addingTimeInterval(-mtimeDays * day))
        return fixture.home + "/" + relative
    }

    private func allocated(_ path: String) throws -> Int64 {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
        return Int64(info.st_blocks) * 512
    }

    func testTranscriptCheckpointsSurviveAnInterruptedAppend() throws {
        let fixture = try CleanupShardFixture()
        defer { try? fixture.remove() }
        let directory = URL(fileURLWithPath: try fixture.directory("index"))
        try fixture.write(Data("one".utf8), at: "first.jsonl")
        try fixture.write(Data("two".utf8), at: "second.jsonl")
        let first = fixture.home + "/first.jsonl"
        let second = fixture.home + "/second.jsonl"
        let expected = CleanupTranscriptIndex.Summary(activity: fixture.now, cwd: nil, bytes: 4096)
        func info(_ path: String) throws -> stat {
            var result = stat()
            guard lstat(path, &result) == 0 else { throw CocoaError(.fileNoSuchFile) }
            return result
        }

        let index = CleanupTranscriptIndex(directory: directory)
        XCTAssertEqual(index.summary(first, info: try info(first), refresh: true) { expected }, expected)
        index.save()
        let journal = directory.appendingPathComponent("cleanup-transcripts-checkpoints.jsonl")
        let handle = try FileHandle(forWritingTo: journal)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{partial".utf8))
        try handle.close()
        XCTAssertEqual(index.summary(second, info: try info(second), refresh: true) { expected }, expected)
        index.save()

        let restored = CleanupTranscriptIndex(directory: directory)
        for path in [first, second] {
            XCTAssertEqual(restored.summary(path, info: try info(path), refresh: false) {
                XCTFail("Expected a persisted summary")
                return nil
            }, expected)
        }
    }

    func testRecentClaudeMessageBeforeOlderRecordsKeepsConversation() throws {
        let old = try write(transcript(uuid()), message(45), mtimeDays: 0.05)
        for size in [0, 650_000] {
            try write(transcript(uuid()), message(0.1) + message(45, extra: String(repeating: "x", count: size)), mtimeDays: 0.05)
        }
        let rows = source.discover(context())
        XCTAssertEqual(try row(.olderThan30Days, rows).paths, [old])
        XCTAssertEqual(try row(.allExceptOpen, rows).paths, [old])
    }

    func testFourFiltersUseLastMessageAndAllocatedBytesIncludingCompanion() throws {
        let old = uuid(), week = uuid(), recent = uuid()
        let bookkeeping = "{\"type\":\"file-history-snapshot\",\"timestamp\":\"\(stamp(1))\"}\n"
        let oldPath = try write(transcript(old), message(100) + message(40, extra: String(repeating: "x", count: 20_000)) + bookkeeping)
        let weekPath = try write(transcript(week), message(90) + message(8), mtimeDays: 80)
        let recentPath = try write(transcript(recent), message(90) + message(3), mtimeDays: 80)
        let sibling = ".claude/projects/project/" + old
        let companion = try write(sibling + "/subagents/agent-1.jsonl", message(99))
        let folder = fixture.home + "/" + sibling
        try archived(old, value: true)
        let rows = source.discover(context())
        XCTAssertEqual(rows.map(\.id), AgentConversationFilter.allCases.flatMap {
            ["agentHistory:claude:" + $0.rawValue, "agentHistory:codex:" + $0.rawValue]
        })
        XCTAssertFalse(rows.contains(where: \.isRecommended))
        let oldRow = try row(.olderThan30Days, rows)
        XCTAssertEqual(Set(oldRow.paths), [oldPath, folder])
        XCTAssertEqual(Set(try row(.olderThan7Days, rows).paths), [oldPath, folder, weekPath])
        XCTAssertEqual(Set(try row(.archivedOnly, rows).paths), [oldPath, folder])
        XCTAssertEqual(Set(try row(.allExceptOpen, rows).paths), [oldPath, folder, weekPath, recentPath])
        let expected = try [oldPath, folder, folder + "/subagents", companion].map(allocated).reduce(0, +)
        XCTAssertEqual(source.measure(oldRow, context())?.bytes, expected)
        XCTAssertEqual(oldRow.conversationPermanentBytes, expected)
        let model = CleanupModel()
        model.rows = rows
        model.restoreChoices()
        XCTAssertEqual(oldRow.safety, .safe)
        XCTAssertNil(oldRow.warning)
        for filter in [AgentConversationFilter.archivedOnly, .allExceptOpen] {
            XCTAssertEqual(try row(filter, rows).safety, .review)
            XCTAssertNotNil(try row(filter, rows).warning)
        }
        XCTAssertTrue(model.selectedRows.isEmpty)
        XCTAssertTrue(model.visibleSections.contains { $0.id == "conversations" })
        model.toggleAllSelection()
        XCTAssertEqual(model.selectedRows, [oldRow])
        model.toggleAllSelection()
        model.filter = .all
        XCTAssertTrue(model.canSelect(oldRow))
        model.checkConversation(true)
        XCTAssertEqual(model.selectedRows, [oldRow])
        model.chooseConversation(.olderThan7Days)
        XCTAssertEqual(model.selectedRows, [try row(.olderThan7Days, rows)])
        XCTAssertEqual(model.summary.freed, expected + (try allocated(weekPath)))
        model.chooseConversation(.archivedOnly)
        XCTAssertEqual(model.summary.freed, expected)
        model.chooseConversation(.allExceptOpen)
        XCTAssertEqual(model.summary.freed, expected + (try allocated(weekPath)) + (try allocated(recentPath)))
        let result = source.perform(oldRow, context())
        XCTAssertTrue(result.done)
        XCTAssertEqual(result.freedBytes, expected)
        for path in [folder, oldPath, companion, fixture.home + "/.Trash"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: weekPath))
    }

    func testLivePidDesktopAndRecentWritesAreExcludedEvenWhenArchivedOrOld() throws {
        let live = uuid(), desktop = uuid(), writing = uuid(), helper = uuid(), closed = uuid()
        for id in [live, desktop, helper, closed] { try write(transcript(id), message(45)) }
        try write(transcript(writing), message(100), mtimeDays: 10 / 1440)
        try write(".claude/projects/project/" + helper + "/tool-results/result.txt", "active", mtimeDays: 0)
        try fixture.json(["pid": getpid(), "sessionId": live], at: ".claude/sessions/\(getpid()).json")
        try archived(live, value: true)
        try archived(desktop, value: false)
        let rows = source.discover(context())
        XCTAssertEqual(try row(.allExceptOpen, rows).paths, [fixture.home + "/" + transcript(closed)])
        XCTAssertTrue(try row(.archivedOnly, rows).paths.isEmpty)
    }

    func testActivityWithin24HoursIsExcludedFromEveryFilter() throws {
        let claudeMessage = uuid(), claudeDesktop = uuid(), claudeOlder = uuid()
        try write(transcript(claudeMessage), message(0.9))
        try archived(claudeMessage, value: true)
        try write(transcript(claudeDesktop), message(45))
        try archived(claudeDesktop, value: true, activityDays: 0.9)
        let claudePath = try write(transcript(claudeOlder), message(1))
        try archived(claudeOlder, value: true)

        let codexMessage = uuid(), codexIndex = uuid(), codexOlder = uuid()
        let recentMessage = try write(".codex/sessions/rollout-" + codexMessage + ".jsonl", rollout(codexMessage, days: 0.9), mtimeDays: 0.9)
        let recentIndex = try write(".codex/sessions/rollout-" + codexIndex + ".jsonl", rollout(codexIndex, days: 45), mtimeDays: 45)
        let codexPath = try write(".codex/sessions/rollout-" + codexOlder + ".jsonl", rollout(codexOlder, days: 1), mtimeDays: 1)
        try index([(codexMessage, recentMessage, 45, true), (codexIndex, recentIndex, 0.9, true),
                   (codexOlder, codexPath, 45, true)])

        let rows = source.discover(context())
        for filter in AgentConversationFilter.allCases {
            XCTAssertEqual(try row(filter, rows).paths, filter.isSafe ? [] : [claudePath])
            XCTAssertEqual(try codexRow(filter, rows).paths, filter.isSafe ? [] : [codexPath])
        }
    }

    func testMemorySettingsSymlinksAndForeignStoresStayOutsideSelections() throws {
        let valid = uuid(), badSibling = uuid(), linked = uuid()
        let kept = try write(transcript(valid), message(60))
        for path in [".claude/projects/project/memory/" + uuid() + ".jsonl", ".claude/projects/project/CLAUDE.md",
                     ".claude/settings.json", ".claude/projects/project/auth.json", ".codex/auth.json",
                     ".codex/memory/rollout-" + uuid() + ".jsonl", "Documents/" + uuid() + ".jsonl"] {
            try write(path, message(80))
        }
        try FileManager.default.createSymbolicLink(atPath: fixture.home + "/" + transcript(linked), withDestinationPath: kept)
        try write(transcript(badSibling), message(60))
        let dir = try fixture.directory(".claude/projects/project/" + badSibling)
        try FileManager.default.createSymbolicLink(atPath: dir + "/result", withDestinationPath: kept)
        let protected = uuid()
        try write(transcript(protected), message(60))
        try write(".claude/projects/project/" + protected + "/memory/notes.md", "keep")
        XCTAssertEqual(try row(.allExceptOpen, source.discover(context())).paths, [kept])
    }

    func testPerformSkipsChangedAndNewlyOpenItemsAndNeverAddsANewSession() throws {
        let good = uuid(), changed = uuid(), live = uuid(), nested = uuid(), added = uuid()
        for id in [good, changed, live, nested] { try write(transcript(id), message(60)) }
        let child = ".claude/projects/project/" + nested + "/tool-results/a"
        try write(child, "first")
        let selection = try row(.olderThan30Days, source.discover(context()))
        try write(transcript(changed), message(3), mtimeDays: 50)
        try archived(live, value: false)
        try write(child, "replaced data", mtimeDays: 50)
        try write(transcript(added), message(80))
        let result = source.perform(selection, context())
        XCTAssertFalse(result.done)
        XCTAssertFalse(result.problems.isEmpty)
        XCTAssertEqual(result.skippedItems, 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.home + "/" + transcript(good)))
        for id in [changed, live, nested, added] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.home + "/" + transcript(id)))
        }
    }

    /// Runs one conversation row inside a cleanup-history run and returns the `item` record written for it.
    private func historyItem(_ selection: CleanupRow, ctx: CleanupContext, source: AgentHistorySource? = nil) throws -> (result: CleanupRunResult, item: [String: Any]) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cala-history-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = CleanupHistory(directory: directory)
        let run = history.beginRun(.init(appVersion: "t", appBuild: "1", account: "tester", tab: "all"))
        run.beginItem(selection.historyInfo)
        let result = (source ?? self.source).perform(selection, ctx)
        run.finishItem(result: result.done ? "deleted" : "partial", freedBytes: result.freedBytes ?? 0, reason: result.problems.first)
        run.end(measuredFreedBytes: nil, canceled: false)
        history.flush()
        let text = try String(contentsOf: history.url, encoding: .utf8)
        let item = try text.split(separator: "\n").compactMap {
            try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }.first { $0["type"] as? String == "item" }
        return (result, try XCTUnwrap(item))
    }

    func testHistoryListsEachClaudeConversationWithItsOwnResult() throws {
        let good = uuid(), changed = uuid()
        let goodPath = try write(transcript(good), message(60))
        let changedPath = try write(transcript(changed), message(60))
        let selection = try row(.olderThan30Days, source.discover(context()))
        try write(transcript(changed), message(3), mtimeDays: 50)
        let (_, item) = try historyItem(selection, ctx: context())
        let list = try XCTUnwrap(item["conversations"] as? [[String: Any]])
        XCTAssertEqual(Set(list.compactMap { $0["id"] as? String }), [good, changed])
        let byID = Dictionary(uniqueKeysWithValues: list.map { ($0["id"] as! String, $0) })
        XCTAssertEqual(byID[good]?["result"] as? String, "deleted")
        XCTAssertEqual(byID[good]?["paths"] as? [String], [goodPath])
        XCTAssertEqual(byID[good]?["source"] as? String, "claude")
        XCTAssertNotNil(byID[good]?["lastActivity"] as? String)
        XCTAssertGreaterThan(byID[good]?["freedBytes"] as? Int ?? 0, 0)
        XCTAssertEqual(byID[changed]?["result"] as? String, "kept")
        XCTAssertEqual(byID[changed]?["paths"] as? [String], [changedPath])
        XCTAssertNotNil(byID[changed]?["reason"] as? String)
    }

    func testHistoryRecordsTheCodexDeleteIdAndExitCodePerConversation() throws {
        let ok = uuid(), failing = uuid()
        let okPath = try write(".codex/sessions/rollout-" + ok + ".jsonl", rollout(ok, days: 60), mtimeDays: 60)
        let failingPath = try write(".codex/sessions/rollout-" + failing + ".jsonl", rollout(failing, days: 60), mtimeDays: 60)
        try index([(ok, okPath, 45, false), (failing, failingPath, 45, false)])
        let selection = try codexRow(.olderThan30Days, source.discover(context()))
        tools.deletePaths = [ok: okPath]
        tools.failDeleteIDs = [failing]
        let (_, item) = try historyItem(selection, ctx: context())
        let list = try XCTUnwrap(item["conversations"] as? [[String: Any]])
        let byID = Dictionary(uniqueKeysWithValues: list.map { ($0["id"] as! String, $0) })
        XCTAssertEqual(byID[ok]?["result"] as? String, "deleted")
        XCTAssertEqual((byID[ok]?["codexDelete"] as? [String: Any])?["id"] as? String, ok)
        XCTAssertEqual((byID[ok]?["codexDelete"] as? [String: Any])?["exitCode"] as? Int, 0)
        XCTAssertEqual(byID[failing]?["result"] as? String, "failed")
        XCTAssertEqual((byID[failing]?["codexDelete"] as? [String: Any])?["exitCode"] as? Int, 1)
        XCTAssertEqual(byID[failing]?["source"] as? String, "codex")
        XCTAssertEqual(byID[failing]?["threadIds"] as? [String], [failing])
    }

    private func rollout(_ id: String, days: Double, internalID: String? = nil) -> String {
        """
        {"type":"session_meta","payload":{"id":"\(internalID ?? id)"}}
        {"type":"response_item","payload":{"type":"message","role":"user"},"timestamp":"\(stamp(days))"}
        """ + "\n"
    }

    func testIndexWarmupReadsTranscriptsWithoutRunningCodex() throws {
        let id = uuid()
        let recordedPath = try write(".codex/sessions/rollout-test-\(id).jsonl", rollout(id, days: 40), mtimeDays: 40)
        let claudePath = try write(transcript(uuid()), message(40))
        let directory = URL(fileURLWithPath: fixture.home + "/warmup-index")
        var ctx = context()
        ctx.historyIndexOnly = true
        ctx.deferChecks = true
        ctx.previewCache = CleanupPreviewCache(directory: directory)
        AgentHistorySource.prepareIndex(ctx)
        XCTAssertTrue(tools.calls.isEmpty)
        let stored = CleanupTranscriptIndex(directory: directory)
        for path in [recordedPath, claudePath] {
            var info = stat()
            XCTAssertEqual(lstat(path, &info), 0)
            let summary = stored.summary(path, info: info, refresh: false) { nil }
            XCTAssertNotNil(summary?.activity, path)
        }
    }

    @discardableResult private func index(_ entries: [(String, String, Double, Bool)], folder: String = ".codex",
                       children: [(String, String)] = []) throws -> String {
        let dbPath = fixture.home + "/" + folder + "/state_5.sqlite"
        let rows = entries.map { id, path, days, archived in
            let epoch = Int(fixture.now.addingTimeInterval(-days * day).timeIntervalSince1970)
            return "INSERT INTO threads VALUES ('\(id)', \(epoch), \(archived ? 1 : 0), '\(path)');"
        }
        let edges = children.map { parent, child in
            "INSERT INTO thread_spawn_edges VALUES ('\(parent)', '\(child)');"
        }
        try sql("""
            CREATE TABLE threads(id TEXT PRIMARY KEY, updated_at INTEGER, archived INTEGER, rollout_path TEXT);
            CREATE TABLE thread_spawn_edges(parent_thread_id TEXT, child_thread_id TEXT PRIMARY KEY);
            CREATE TABLE backfill_state(id INTEGER PRIMARY KEY, status TEXT); INSERT INTO backfill_state VALUES (1, 'complete');
            """ + (rows + edges).joined(separator: "\n"), dbPath)
        return dbPath
    }

    private func sql(_ query: String, _ path: String) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open(path, &db) == SQLITE_OK, sqlite3_exec(db, query, nil, nil, nil) == SQLITE_OK else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    func testTogglingCodexUsesCachedScanWithoutQueriesOrMeasurement() throws {
        let id = uuid()
        let path = try write(".codex/sessions/rollout-" + id + ".jsonl", rollout(id, days: 50), mtimeDays: 50)
        _ = try index([(id, path, 50, false)])
        let ctx = context(busy: { XCTFail("Unexpected busy check"); return nil })
        let model = CleanupModel(selectionEstimator: .init { _ in XCTFail("Unexpected disk measurement"); return 0 },
                                 scanContext: ctx)
        model.rows = source.discover(context())
        let leaf = try XCTUnwrap(model.visibleSections.first { $0.id == "conversations" }?.children.first)
        let calls = tools.calls
        tools.cliIsRunning = { XCTFail("Unexpected process check"); return true }
        try FileManager.default.removeItem(atPath: path)
        model.toggleSelection(leaf)
        XCTAssertTrue(model.selected.contains(leaf.id))
        XCTAssertGreaterThan(model.summary.freed, 0)
        model.toggleSelection(leaf)
        XCTAssertTrue(model.selected.isEmpty)
        XCTAssertEqual(tools.calls, calls)
    }

    func testCodexVerifiesIndexReadOnlyAndUsesNewestMessageOrIndexUpdate() throws {
        let recentMessage = uuid(), recentIndex = uuid(), old = uuid(), claude = uuid()
        let recentPath = try write(".codex/sessions/rollout-" + recentMessage + ".jsonl", rollout(recentMessage, days: 2), mtimeDays: 2)
        let recentlyIndexedPath = try write(".codex/sessions/rollout-" + recentIndex + ".jsonl", rollout(recentIndex, days: 55), mtimeDays: 55)
        let oldPath = try write(".codex/sessions/rollout-" + old + ".jsonl", rollout(old, days: 50), mtimeDays: 50)
        let claudePath = try write(transcript(claude), message(40))
        let dbPath = try index([(recentMessage, recentPath, 45, false), (recentIndex, recentlyIndexedPath, 12, false),
                                (old, oldPath, 45, true)])
        let original = try Data(contentsOf: URL(fileURLWithPath: dbPath))
        let rows = source.discover(context())
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dbPath)), original)
        let mixed = try codexRow(.olderThan30Days, rows)
        XCTAssertEqual(mixed.paths, [oldPath])
        XCTAssertEqual(mixed.safety, .safe)
        XCTAssertFalse(mixed.isRecommended)
        XCTAssertNotNil(mixed.warning)
        XCTAssertEqual(try row(.olderThan30Days, rows).paths, [claudePath])
        XCTAssertEqual(mixed.conversationPermanentBytes, try allocated(oldPath))
        XCTAssertEqual(try row(.olderThan30Days, rows).conversationPermanentBytes, try allocated(claudePath))
        XCTAssertEqual(Set(try codexRow(.olderThan7Days, rows).paths), [oldPath, recentlyIndexedPath])
        XCTAssertEqual(Set(try codexRow(.allExceptOpen, rows).paths), [recentPath, recentlyIndexedPath, oldPath])
        let selection = try codexRow(.archivedOnly, rows)
        XCTAssertEqual(selection.paths, [oldPath])
        XCTAssertTrue(tools.deletes.isEmpty)
        try sql("UPDATE threads SET updated_at=updated_at+60", dbPath)
        XCTAssertFalse(source.perform(selection, context()).done)
        XCTAssertTrue(tools.deletes.isEmpty)
        try sql("UPDATE threads SET updated_at=updated_at-60", dbPath)
        let beforeDelete = try Data(contentsOf: URL(fileURLWithPath: dbPath))
        tools.deletePaths[old] = oldPath
        let expected = try allocated(oldPath)
        let result = source.perform(selection, context())
        XCTAssertTrue(result.done)
        XCTAssertEqual(result.freedBytes, expected)
        XCTAssertEqual(tools.deletes.map(\.arguments), [["delete", "--force", old]])
        XCTAssertTrue(tools.homes.allSatisfy { $0 == fixture.home + "/.codex" })
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dbPath)), beforeDelete)
    }

    func testMissingFailedOrMismatchedIndexAndRenamedRolloutsAreExcluded() throws {
        let valid = uuid(), unindexed = uuid(), renamed = uuid(), mismatch = uuid(), shared = uuid(), alias = uuid()
        let validPath = try write(".codex/sessions/rollout-" + valid + ".jsonl", rollout(valid, days: 80), mtimeDays: 80)
        try write(".codex/sessions/rollout-" + unindexed + ".jsonl", rollout(unindexed, days: 80), mtimeDays: 80)
        let renamedPath = try write(".codex/sessions/rollout-" + renamed + ".jsonl", rollout(unindexed, days: 80), mtimeDays: 80)
        let mismatchPath = try write(".codex/sessions/rollout-" + mismatch + ".jsonl", rollout(mismatch, days: 80), mtimeDays: 80)
        let sharedPath = try write(".codex/sessions/rollout-" + shared + ".jsonl", rollout(shared, days: 80), mtimeDays: 80)
        XCTAssertTrue(try codexRow(.allExceptOpen, source.discover(context())).paths.isEmpty)
        let rows = try index([(valid, validPath, 45, false), (renamed, renamedPath, 45, false),
                              (mismatch, mismatchPath + ".wrong", 45, false),
                              (shared, sharedPath, 45, false), (alias, sharedPath, 45, false)])
        let selection = try codexRow(.olderThan30Days, source.discover(context()))
        XCTAssertEqual(selection.paths, [validPath])
        tools.failIndexQuery = true
        XCTAssertTrue(try codexRow(.allExceptOpen, source.discover(context())).paths.isEmpty)
        XCTAssertFalse(source.perform(selection, context()).done)
        tools.failIndexQuery = false
        let duplicatePath = try write(".codex/archived_sessions/rollout-" + valid + ".jsonl", rollout(valid, days: 80), mtimeDays: 80)
        XCTAssertFalse(source.perform(selection, context()).done)
        try FileManager.default.removeItem(atPath: duplicatePath)
        try sql("UPDATE threads SET rollout_path='\(duplicatePath)' WHERE id='\(valid)'", rows)
        XCTAssertFalse(source.perform(selection, context()).done)
        XCTAssertTrue(tools.deletes.isEmpty)
    }

    func testHardLinkedRolloutsAreExcludedAndNoOpCodexReportsZero() throws {
        let id = uuid(), linked = uuid()
        let path = try write(".codex/sessions/rollout-" + id + ".jsonl", rollout(id, days: 60), mtimeDays: 60)
        let linkedPath = try write(".codex/sessions/rollout-" + linked + ".jsonl", rollout(linked, days: 60), mtimeDays: 60)
        try FileManager.default.linkItem(atPath: linkedPath, toPath: fixture.home + "/outside-rollout.jsonl")
        try index([(id, path, 45, false), (linked, linkedPath, 45, false)])
        let selection = try codexRow(.olderThan30Days, source.discover(context()))
        XCTAssertEqual(selection.paths, [path])
        let result = source.perform(selection, context())
        XCTAssertFalse(result.done)
        XCTAssertEqual(result.freedBytes, 0)
        XCTAssertEqual(result.skippedItems, 1)
        XCTAssertEqual(tools.deletes.map(\.arguments), [["delete", "--force", id]])
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: linkedPath))
    }

    func testCompressedRolloutUsesLastMessageEvenWhenIndexIsOlder() throws {
        let id = uuid()
        let file = ".codex/archived_sessions/rollout-" + id + ".jsonl.zst"
        func writeCompressedRollout(days: Double) throws {
            let body = Data((rollout(id, days: days) + "{\"type\":\"event_msg\",\"timestamp\":\"\(stamp(1))\",\"payload\":{\"type\":\"token_count\"}}\n").utf8)
            let header = body.count << 3 | 1
            var frame = Data([0x28, 0xb5, 0x2f, 0xfd, 0, 0x38, UInt8(truncatingIfNeeded: header), UInt8(header >> 8), 0])
            frame.append(body)
            try fixture.write(frame, at: file)
            try fixture.date(file, fixture.now.addingTimeInterval(-50 * day))
        }
        try writeCompressedRollout(days: 10)
        let path = fixture.home + "/" + file
        try index([(id, String(path.dropLast(4)), 85, true)])
        let rows = source.discover(context())
        XCTAssertTrue(try codexRow(.olderThan30Days, rows).paths.isEmpty)
        XCTAssertEqual(try codexRow(.olderThan7Days, rows).paths, [path])
        XCTAssertEqual(try codexRow(.archivedOnly, rows).conversationPermanentBytes, try allocated(path))
        var progressive = context()
        progressive.deferChecks = true
        let progressiveRows = source.discover(progressive)
        XCTAssertEqual(progressiveRows, rows)
        let selection = try codexRow(.allExceptOpen, rows)
        let lock = try write(".codex/thread-writer-locks/" + id + ".lock", "")
        XCTAssertFalse(source.perform(selection, context()).done)
        XCTAssertTrue(tools.deletes.isEmpty)
        try FileManager.default.removeItem(atPath: lock)
        tools.deletePaths[id] = path
        XCTAssertTrue(source.perform(try codexRow(.olderThan7Days, progressiveRows), progressive).done)
        XCTAssertEqual(tools.deletes.map(\.arguments), [["delete", "--force", id]])
        try writeCompressedRollout(days: 0.9)
        XCTAssertTrue(source.discover(progressive).allSatisfy { $0.paths.isEmpty })
        XCTAssertFalse(source.perform(selection, context()).done)
        XCTAssertEqual(tools.deletes.count, 1)
    }

    func testClaudeUsesMostRecentSubagentAndDesktopActivityAndRechecksAtExecution() throws {
        let youngChild = uuid(), desktop = uuid(), changed = uuid()
        let youngPath = try write(transcript(youngChild), message(70))
        let desktopPath = try write(transcript(desktop), message(70))
        let changedPath = try write(transcript(changed), message(70))
        let youngFolder = ".claude/projects/project/" + youngChild
        let changedFolder = ".claude/projects/project/" + changed
        try write(youngFolder + "/subagents/agent-1.jsonl", message(2), mtimeDays: 50)
        try write(changedFolder + "/subagents/agent-1.jsonl", message(60), mtimeDays: 50)
        try archived(desktop, value: true, activityDays: 3)
        let rows = source.discover(context())
        let old = try row(.olderThan30Days, rows)
        XCTAssertEqual(Set(old.paths), [changedPath, fixture.home + "/" + changedFolder])
        XCTAssertEqual(try row(.archivedOnly, rows).paths, [desktopPath])
        XCTAssertTrue(try row(.allExceptOpen, rows).paths.contains(youngPath))
        try archived(changed, value: true, activityDays: 2)
        XCTAssertFalse(source.perform(old, context()).done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: changedPath))
    }

    func testCodexUsesSubagentTranscriptWhenSelectingParent() throws {
        let parent = uuid(), child = uuid(), unrelated = uuid()
        let parentPath = try write(".codex/sessions/rollout-" + parent + ".jsonl", rollout(parent, days: 80), mtimeDays: 80)
        let childPath = try write(".codex/sessions/rollout-" + child + ".jsonl", rollout(child, days: 2), mtimeDays: 2)
        let unrelatedPath = try write(".codex/sessions/rollout-" + unrelated + ".jsonl", rollout(unrelated, days: 80), mtimeDays: 80)
        try index([(parent, parentPath, 55, false), (child, childPath, 60, false), (unrelated, unrelatedPath, 50, false)],
                  children: [(parent, child)])
        let rows = source.discover(context())
        XCTAssertEqual(try codexRow(.olderThan30Days, rows).paths, [unrelatedPath])
        let all = try codexRow(.allExceptOpen, rows)
        XCTAssertEqual(Set(all.paths), [parentPath, childPath, unrelatedPath])
        XCTAssertEqual(all.conversationItems?.count, 2)
        try write(".codex/thread-writer-locks/" + child + ".lock", "")
        XCTAssertEqual(try codexRow(.allExceptOpen, source.discover(context())).paths, [unrelatedPath])
    }

    func testPrivateConversationDeletionCapturesOncePerItem() throws {
        let single = try write(transcript(uuid()), message(50))
        let withCompanion = uuid()
        let transcriptWithCompanion = try write(transcript(withCompanion), message(50))
        let child = try write(".claude/projects/project/" + withCompanion + "/subagents/agent.jsonl", message(50))
        let engine = CleanupEngine(sources: [source])
        var ctx = context()
        var rows: [CleanupRow] = []
        engine.discoverAll(ctx) { rows = $0 }
        let selection = try row(.olderThan30Days, rows)
        let items = try XCTUnwrap(selection.conversationItems)
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(Set(selection.paths), [single, transcriptWithCompanion, ((child as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent])
        var presentAtCapture: [Set<String>] = []
        ctx.liveUsage = {
            presentAtCapture.append(Set(selection.paths.filter { FileManager.default.fileExists(atPath: $0) }))
            return WorktreeProcessUsage(owners: [:], watchers: [], inaccessible: 0, loginAccounts: [], ownInspectionFailed: false)
        }
        let result = try XCTUnwrap(engine.perform([selection], ctx).first)
        XCTAssertTrue(result.done, result.problems.joined(separator: "\n"))
        XCTAssertEqual(presentAtCapture, [Set(selection.paths), [single]], "The largest goes first")
        XCTAssertTrue(selection.paths.allSatisfy { !FileManager.default.fileExists(atPath: $0) })
    }

    func testApprovedCloseNeverTerminatesTheProcessHoldingAClaudeConversation() throws {
        let id = uuid()
        let path = try write(transcript(id), message(50))
        let companion = ".claude/projects/project/" + id
        let child = try write(companion + "/subagents/agent.jsonl", message(50))
        let directory = URL(fileURLWithPath: fixture.home + "/" + companion)
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/bin/sleep")
        holder.arguments = ["60"]
        holder.currentDirectoryURL = directory
        try holder.run()
        defer {
            if holder.isRunning { holder.terminate() }
            holder.waitUntilExit()
        }
        let holderPID = holder.processIdentifier
        let initial = try XCTUnwrap(WorktreeProcessUsage.capture(pids: [holderPID]))
        XCTAssertEqual(initial.users(in: directory.path).map(\.pid), [holderPID])

        let engine = CleanupEngine(sources: [source])
        var ctx = context()
        ctx.scanUsage = CleanupLookup { initial }
        // «Todos» approved closing processes, but conversations never close one.
        ctx.allowProcessTermination = true
        var rows: [CleanupRow] = []
        engine.discoverAll(ctx) { rows = $0 }
        let selection = try row(.olderThan30Days, rows)
        XCTAssertEqual(selection.processUsers.map(\.pid), [holderPID])
        ctx.liveUsage = { WorktreeProcessUsage.capture(pids: [holderPID]) }

        var beganDeleting = false
        let execution = try XCTUnwrap(engine.performMeasured([selection], ctx, progress: { update in
            if case .phase(.deleting) = update { beganDeleting = true }
        }).first)
        XCTAssertTrue(holder.isRunning)
        XCTAssertFalse(beganDeleting)
        XCTAssertFalse(execution.result.done)
        XCTAssertEqual(execution.result.skippedItems, 1)
        XCTAssertEqual(execution.freed, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: child))
    }

    func testFinalCaptureChecksCompanionBeforeUnlinkingTranscript() throws {
        let id = uuid()
        let path = try write(transcript(id), message(50))
        let child = try write(".claude/projects/project/" + id + "/subagents/agent.jsonl", message(50))
        var ctx = context()
        let selection = try row(.olderThan30Days, source.discover(ctx))
        let owner = WorktreeProcessUsage.Owner(pid: getpid(), name: "Fixture")
        var captures = 0
        ctx.liveUsage = {
            captures += 1
            XCTAssertTrue(FileManager.default.fileExists(atPath: path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: child))
            return WorktreeProcessUsage(owners: [child: [owner]], watchers: [], inaccessible: 0,
                                        loginAccounts: [], ownInspectionFailed: false)
        }
        let result = source.perform(selection, ctx)
        XCTAssertFalse(result.done)
        XCTAssertEqual(captures, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: child))
    }

    func testFirstCaptureRejectsAChangeToTheSharedScopeBeforeUnlink() throws {
        let store = "/private/tmp/" + uuid()
        defer { try? FileManager.default.removeItem(atPath: store) }
        let oldPaths = try ["a-private", "b-reachable"].map { project in
            let directory = store + "/projects/" + project
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            let path = directory + "/" + uuid() + ".jsonl"
            try Data(message(50).utf8).write(to: URL(fileURLWithPath: path))
            return path
        }
        for directory in [store, store + "/projects", store + "/projects/b-reachable"] {
            XCTAssertEqual(chmod(directory, 0o755), 0)
        }
        XCTAssertEqual(chmod(store + "/projects/a-private", 0o700), 0)
        let login = WorktreeProcessUsage.Login(uid: geteuid() + 100, groups: [getegid()])
        XCTAssertFalse(WorktreeProcessUsage.sharedLocation(oldPaths[0], login: login))
        XCTAssertTrue(WorktreeProcessUsage.sharedLocation(oldPaths[1], login: login))
        let engine = CleanupEngine(sources: [source])
        var ctx = context(variables: ["CLAUDE_CONFIG_DIR": store])
        var rows: [CleanupRow] = []
        engine.discoverAll(ctx) { rows = $0 }
        let selection = try row(.olderThan30Days, rows)
        XCTAssertEqual(selection.paths, oldPaths)
        XCTAssertTrue(selection.sharedAccess.users.isEmpty)
        var captures = 0
        ctx.liveUsage = {
            captures += 1
            return WorktreeProcessUsage(owners: [:], watchers: [], inaccessible: 0,
                                        loginAccounts: [login], ownInspectionFailed: false)
        }
        let result = try XCTUnwrap(engine.perform([selection], ctx).first)
        XCTAssertFalse(result.done)
        XCTAssertEqual(captures, 1)
        XCTAssertTrue(oldPaths.allSatisfy { FileManager.default.fileExists(atPath: $0) })
    }

    func testSessionOpenedDuringBusyCheckStaysOutOfTrash() throws {
        let id = uuid()
        let path = try write(transcript(id), message(50))
        let selected = try row(.olderThan30Days, source.discover(context()))
        let ctx = context(busy: {
            do { try self.fixture.json(["pid": getpid(), "sessionId": id], at: ".claude/sessions/\(getpid()).json") }
            catch { XCTFail("Could not open test session") }
            return []
        })
        XCTAssertFalse(source.perform(selected, ctx).done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
    }

    func testBusyOrUnverifiableCompanionKeepsEntireConversation() throws {
        let id = uuid()
        let transcript = try write(transcript(id), message(50))
        let companion = ".claude/projects/project/" + id
        let child = try write(companion + "/subagents/agent.jsonl", message(50))
        let selected = try row(.olderThan30Days, source.discover(context()))
        for busy: [String]? in [nil, [child]] {
            XCTAssertFalse(source.perform(selected, context(busy: { busy })).done)
        }
        try write(companion + "/.git", "gitdir: elsewhere")
        XCTAssertFalse(source.perform(selected, context()).done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: transcript))
        XCTAssertTrue(FileManager.default.fileExists(atPath: child))
    }

    func testUnverifiableConversationUsageOnlyKeepsThatConversation() throws {
        let unavailable = try write(transcript(uuid()), message(50))
        let movable = try write(transcript(uuid()), message(50, extra: String(repeating: "a", count: 32_768)))
        let expectedBytes = try allocated(movable)
        XCTAssertNotEqual(expectedBytes, try allocated(unavailable))
        let selected = try row(.olderThan30Days, source.discover(context()))
        let result = source.perform(selected, context(resourceUsage: { $0 == unavailable ? nil : [] }))
        XCTAssertEqual(result.skippedItems, 1)
        XCTAssertEqual(result.freedBytes, expectedBytes)
        XCTAssertEqual(result.partialDeletion?.keptFolders, [tx("1 conversation: not deleted", "1 conversación: sin borrar")])
        XCTAssertTrue(FileManager.default.fileExists(atPath: unavailable))
        XCTAssertFalse(FileManager.default.fileExists(atPath: movable))
    }

    private func codexUsage(open paths: [String], failed: Bool = false) -> () -> WorktreeProcessUsage? {
        let owner = WorktreeProcessUsage.Owner(pid: getpid(), name: "codex")
        let owners = Dictionary(uniqueKeysWithValues: paths.map { (WorktreeCleanupCore.realPath($0), Set([owner])) })
        return { WorktreeProcessUsage(owners: owners, watchers: [], inaccessible: 0,
                                      loginAccounts: [], ownInspectionFailed: failed) }
    }

    func testRunningCodexDeletesClosedOldConversationsAndKeepsOpenRecentAndAgentFiles() throws {
        let closed = uuid(), open = uuid(), recent = uuid()
        let closedPath = try write(".codex/sessions/rollout-" + closed + ".jsonl", rollout(closed, days: 60), mtimeDays: 60)
        let openPath = try write(".codex/sessions/rollout-" + open + ".jsonl", rollout(open, days: 60), mtimeDays: 60)
        let recentPath = try write(".codex/sessions/rollout-" + recent + ".jsonl", rollout(recent, days: 0.5), mtimeDays: 0.5)
        let dbPath = try index([(closed, closedPath, 45, false), (open, openPath, 45, false), (recent, recentPath, 0.5, false)])
        var kept = try [".codex/memories/notes.md", ".codex/config.toml", ".codex/auth.json",
                        ".codex/AGENTS.md"].map { try write($0, "keep " + $0) }
        kept.append(try write(".codex/session_index.jsonl", "{\"id\":\"\(closed)\",\"thread_name\":\"a\",\"updated_at\":\"\(stamp(60))\"}\n"))
        let before = try kept.map { try Data(contentsOf: URL(fileURLWithPath: $0)) }
        let selection = try codexRow(.allExceptOpen, source.discover(context()))
        XCTAssertEqual(Set(selection.paths), [closedPath, openPath])
        // Codex app and CLI workers stay open for the whole run.
        tools.cliIsRunning = { true }
        let app = RunningAppInfo(bundleID: "com.openai.codex", name: "Codex", executableName: "Codex")
        tools.deletePaths = [closed: closedPath, open: openPath]
        let expected = try allocated(closedPath)
        var ctx = context(refreshApps: { [app] })
        ctx.liveUsage = codexUsage(open: [openPath])
        let result = source.perform(selection, ctx)
        XCTAssertEqual(tools.deletes.map(\.arguments), [["delete", "--force", closed]])
        XCTAssertFalse(FileManager.default.fileExists(atPath: closedPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: openPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recentPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dbPath))
        XCTAssertEqual(try kept.map { try Data(contentsOf: URL(fileURLWithPath: $0)) }, before)
        XCTAssertFalse(result.done)
        XCTAssertEqual(result.freedBytes, expected)
        XCTAssertEqual(result.skippedItems, 1)
        XCTAssertTrue(result.deletionWasBlocked)
        XCTAssertEqual(result.problems, [tx("Conversations kept because they are open: ", "Conversaciones conservadas por estar abiertas: ") + "1"])
        let partial = try XCTUnwrap(result.partialDeletion)
        XCTAssertEqual(partial.deletedFolders.count, 1)
        XCTAssertTrue(partial.deletedFolders[0].hasPrefix(tx("1 conversation", "1 conversación")))
        XCTAssertEqual(partial.keptFolders, [tx("1 conversation: with open files", "1 conversación: con archivos abiertos")])
        XCTAssertEqual(result.nextStep, tx("Close the conversations that are open and scan again.",
                                           "Cierra las conversaciones que estén abiertas y vuelve a analizar."))
    }

    func testRunningCodexDeletesEveryClosedConversation() throws {
        let first = uuid(), second = uuid()
        let firstPath = try write(".codex/sessions/rollout-" + first + ".jsonl", rollout(first, days: 60), mtimeDays: 60)
        let secondPath = try write(".codex/archived_sessions/rollout-" + second + ".jsonl", rollout(second, days: 90), mtimeDays: 90)
        try index([(first, firstPath, 45, false), (second, secondPath, 80, true)])
        let selection = try codexRow(.olderThan30Days, source.discover(context()))
        XCTAssertEqual(Set(selection.paths), [firstPath, secondPath])
        tools.cliIsRunning = { true }
        tools.deletePaths = [first: firstPath, second: secondPath]
        let expected = try allocated(firstPath) + allocated(secondPath)
        var ctx = context()
        ctx.liveUsage = codexUsage(open: [])
        let result = source.perform(selection, ctx)
        XCTAssertTrue(result.done)
        XCTAssertEqual(result.freedBytes, expected)
        XCTAssertEqual(result.skippedItems, 0)
        XCTAssertNil(result.partialDeletion)
        XCTAssertTrue(result.problems.isEmpty)
        XCTAssertEqual(tools.deletes.count, 2)
    }

    func testRunningCodexKeepsConversationsWhoseUseCannotBeChecked() throws {
        let id = uuid()
        let path = try write(".codex/sessions/rollout-" + id + ".jsonl", rollout(id, days: 60), mtimeDays: 60)
        try index([(id, path, 45, false)])
        let selection = try codexRow(.allExceptOpen, source.discover(context()))
        tools.cliIsRunning = { true }
        tools.deletePaths[id] = path
        var ctx = context()
        ctx.liveUsage = codexUsage(open: [], failed: true)
        var result = source.perform(selection, ctx)
        XCTAssertEqual(result.problems, [tx("Conversations kept because their use could not be checked: ",
                                            "Conversaciones conservadas porque no se pudo comprobar su uso: ") + "1"])
        XCTAssertTrue(tools.deletes.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        XCTAssertEqual(result.skippedItems, 1)
        XCTAssertEqual(result.freedBytes, 0)
        XCTAssertNil(result.partialDeletion)
        XCTAssertTrue(result.deletionWasBlocked)
        // Without a live snapshot, the per-file check is still required while Codex runs.
        result = source.perform(selection, context(busy: { nil }))
        XCTAssertTrue(tools.deletes.isEmpty)
        XCTAssertEqual(result.skippedItems, 1)
        result = source.perform(selection, context(busy: { [path] }))
        XCTAssertTrue(tools.deletes.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
    }

    func testEngineKeepsOnlyTheOpenCodexConversationInsteadOfTheWholeItem() throws {
        let closed = uuid(), open = uuid()
        let closedPath = try write(".codex/sessions/rollout-" + closed + ".jsonl", rollout(closed, days: 60), mtimeDays: 60)
        let openPath = try write(".codex/sessions/rollout-" + open + ".jsonl", rollout(open, days: 60), mtimeDays: 60)
        try index([(closed, closedPath, 45, false), (open, openPath, 45, false)])
        let engine = CleanupEngine(sources: [source])
        var ctx = context()
        var rows: [CleanupRow] = []
        engine.discoverAll(ctx) { rows = $0 }
        let selection = try codexRow(.olderThan30Days, rows)
        XCTAssertEqual(Set(selection.paths), [closedPath, openPath])
        tools.cliIsRunning = { true }
        tools.deletePaths = [closed: closedPath, open: openPath]
        ctx.liveUsage = codexUsage(open: [openPath])
        let result = try XCTUnwrap(engine.perform([selection], ctx).first)
        XCTAssertEqual(tools.deletes.map(\.arguments), [["delete", "--force", closed]])
        XCTAssertFalse(FileManager.default.fileExists(atPath: closedPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: openPath))
        XCTAssertEqual(result.freedBytes, try XCTUnwrap(selection.conversationItems?.first { $0.paths == [closedPath] }?.estimate?.bytes))
        XCTAssertNotNil(result.partialDeletion)
    }

    func testCodexActivityIsTheLatestOfMessageTranscriptWriteAndBothIndexes() throws {
        let byWrite = uuid(), bySessionIndex = uuid(), byRecency = uuid(), old = uuid()
        // Every message is 60 days old; something else about each thread is recent.
        let writePath = try write(".codex/sessions/rollout-" + byWrite + ".jsonl", rollout(byWrite, days: 60), mtimeDays: 3)
        let indexPath = try write(".codex/sessions/rollout-" + bySessionIndex + ".jsonl", rollout(bySessionIndex, days: 60), mtimeDays: 60)
        let recencyPath = try write(".codex/sessions/rollout-" + byRecency + ".jsonl", rollout(byRecency, days: 60), mtimeDays: 60)
        let oldPath = try write(".codex/sessions/rollout-" + old + ".jsonl", rollout(old, days: 60), mtimeDays: 60)
        let db = try index([(byWrite, writePath, 60, false), (bySessionIndex, indexPath, 60, false),
                            (byRecency, recencyPath, 60, false), (old, oldPath, 60, false)])
        try sql("ALTER TABLE threads ADD COLUMN recency_at_ms INTEGER;"
                + "UPDATE threads SET recency_at_ms=\(Int64(fixture.now.addingTimeInterval(-3 * day).timeIntervalSince1970 * 1000)) WHERE id='\(byRecency)'", db)
        try write(".codex/session_index.jsonl",
                  "{\"id\":\"\(bySessionIndex)\",\"thread_name\":\"x\",\"updated_at\":\"\(stamp(3))\"}\n"
                + "{\"id\":\"\(old)\",\"thread_name\":\"y\",\"updated_at\":\"\(stamp(60))\"}\n")
        let rows = source.discover(context())
        XCTAssertEqual(try codexRow(.olderThan30Days, rows).paths, [oldPath])
        XCTAssertEqual(Set(try codexRow(.allExceptOpen, rows).paths), [writePath, indexPath, recencyPath, oldPath])
        // An unreadable session index offers no Codex conversation at all.
        try write(".codex/session_index.jsonl", "{not json\n")
        XCTAssertTrue(try codexRow(.allExceptOpen, source.discover(context())).paths.isEmpty)
    }

    func testSessionIndexUpdatedAfterApprovalKeepsTheConversation() throws {
        let id = uuid()
        let path = try write(".codex/sessions/rollout-" + id + ".jsonl", rollout(id, days: 60), mtimeDays: 60)
        try index([(id, path, 60, false)])
        let selection = try codexRow(.olderThan30Days, source.discover(context()))
        XCTAssertEqual(selection.paths, [path])
        try write(".codex/session_index.jsonl", "{\"id\":\"\(id)\",\"thread_name\":\"x\",\"updated_at\":\"\(stamp(0.5))\"}\n")
        tools.deletePaths[id] = path
        let result = source.perform(selection, context())
        XCTAssertTrue(tools.deletes.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        XCTAssertEqual(result.skippedItems, 1)
    }

    func testLibprocDescriptorFailureMakesTheCaptureUnverifiableAndKeepsTheConversation() throws {
        // Real libproc walk of this test process, with only the descriptor listing failing (EPERM).
        let failing: (pid_t, inout [proc_fdinfo]) -> Int? = { _, _ in errno = EPERM; return nil }
        let failed = try XCTUnwrap(WorktreeProcessUsage.capture(includeSelf: true, pids: [getpid()], listDescriptors: failing))
        XCTAssertTrue(failed.ownInspectionFailed)
        XCTAssertEqual(WorktreeProcessUsage.capture(includeSelf: true, pids: [getpid()])?.ownInspectionFailed, false)
        // A process that exited before the walk holds no files and does not make the capture unverifiable.
        let exited = Process()
        exited.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try exited.run()
        exited.waitUntilExit()
        XCTAssertEqual(WorktreeProcessUsage.capture(includeSelf: true, pids: [exited.processIdentifier],
                                                    listDescriptors: failing)?.ownInspectionFailed, false)

        let id = uuid()
        let path = try write(".codex/sessions/rollout-" + id + ".jsonl", rollout(id, days: 60), mtimeDays: 60)
        try index([(id, path, 45, false)])
        let selection = try codexRow(.olderThan30Days, source.discover(context()))
        tools.cliIsRunning = { true }
        tools.deletePaths[id] = path
        var ctx = context()
        ctx.liveUsage = { WorktreeProcessUsage.capture(includeSelf: true, pids: [getpid()], listDescriptors: failing) }
        let result = source.perform(selection, ctx)
        XCTAssertTrue(tools.deletes.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        XCTAssertEqual(result.problems, [tx("Conversations kept because their use could not be checked: ",
                                            "Conversaciones conservadas porque no se pudo comprobar su uso: ") + "1"])
    }

    func testApprovedCloseInAllNeverTerminatesTheProcessHoldingAConversation() throws {
        let closed = uuid(), open = uuid()
        let closedPath = try write(".codex/sessions/rollout-" + closed + ".jsonl", rollout(closed, days: 60), mtimeDays: 60)
        let openPath = try write(".codex/sessions/rollout-" + open + ".jsonl", rollout(open, days: 60), mtimeDays: 60)
        try index([(closed, closedPath, 45, false), (open, openPath, 45, false)])
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/bin/sleep")
        holder.arguments = ["60"]
        try holder.run()
        defer { if holder.isRunning { holder.terminate() }; holder.waitUntilExit() }
        var identity: WorktreeProcessUsage.Identity?
        for _ in 0..<200 {
            identity = WorktreeProcessUsage.Identity.read(holder.processIdentifier)
            if identity?.executable == "/bin/sleep" { break }
            usleep(10_000)
        }
        let owner = WorktreeProcessUsage.Owner(pid: holder.processIdentifier, name: "codex", identity: try XCTUnwrap(identity))
        XCTAssertTrue(owner.canTerminate)
        let engine = CleanupEngine(sources: [source])
        var ctx = context()
        var rows: [CleanupRow] = []
        engine.discoverAll(ctx) { rows = $0 }
        var selection = try codexRow(.olderThan30Days, rows)
        // «Todos» approved closing the process that holds one conversation.
        selection.processUsers = [owner]
        ctx.allowProcessTermination = true
        ctx.liveUsage = {
            WorktreeProcessUsage(owners: [WorktreeCleanupCore.realPath(openPath): [owner]], watchers: [], inaccessible: 0,
                                 loginAccounts: [], ownInspectionFailed: false)
        }
        tools.cliIsRunning = { true }
        tools.deletePaths = [closed: closedPath, open: openPath]
        let result = try XCTUnwrap(engine.perform([selection], ctx).first)
        XCTAssertTrue(holder.isRunning)
        XCTAssertEqual(tools.deletes.map(\.arguments), [["delete", "--force", closed]])
        XCTAssertTrue(FileManager.default.fileExists(atPath: openPath))
        XCTAssertNotNil(result.partialDeletion)
        XCTAssertEqual(result.problems, [tx("Conversations kept because they are open: ", "Conversaciones conservadas por estar abiertas: ") + "1"])
    }

    func testWriterLockTakenRightBeforeDeleteKeepsTheConversation() throws {
        let id = uuid()
        let path = try write(".codex/sessions/rollout-" + id + ".jsonl", rollout(id, days: 60), mtimeDays: 60)
        try index([(id, path, 45, false)])
        let selection = try codexRow(.olderThan30Days, source.discover(context()))
        tools.cliIsRunning = { true }
        tools.deletePaths[id] = path
        var ctx = context()
        // The lock appears after the recheck, during the open-file check.
        ctx.liveUsage = {
            try? self.write(".codex/thread-writer-locks/" + id + ".lock", "")
            return WorktreeProcessUsage(owners: [:], watchers: [], inaccessible: 0, loginAccounts: [], ownInspectionFailed: false)
        }
        let result = source.perform(selection, ctx)
        XCTAssertTrue(tools.deletes.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        XCTAssertEqual(result.skippedItems, 1)
    }

    func testFilesCountedFromDiskAfterCodexReturnsEvenOnError() throws {
        let parent = uuid(), child = uuid(), failing = uuid()
        let parentPath = try write(".codex/sessions/rollout-" + parent + ".jsonl", rollout(parent, days: 60), mtimeDays: 60)
        let childPath = try write(".codex/sessions/rollout-" + child + ".jsonl", rollout(child, days: 60), mtimeDays: 60)
        let failingPath = try write(".codex/sessions/rollout-" + failing + ".jsonl", rollout(failing, days: 60), mtimeDays: 60)
        try index([(parent, parentPath, 45, false), (child, childPath, 45, false), (failing, failingPath, 45, false)],
                  children: [(parent, child)])
        let selection = try codexRow(.olderThan30Days, source.discover(context()))
        XCTAssertEqual(Set(selection.paths), [parentPath, childPath, failingPath])
        // Codex removes only the parent transcript of the family, and reports an error for the other one
        // after removing its file anyway.
        tools.deletePaths = [parent: parentPath, failing: failingPath]
        tools.failDeleteIDs = [failing]
        let expected = try allocated(parentPath) + allocated(failingPath)
        let result = source.perform(selection, context())
        XCTAssertEqual(result.freedBytes, expected)
        XCTAssertTrue(FileManager.default.fileExists(atPath: childPath))
        XCTAssertFalse(result.done)
        let partial = try XCTUnwrap(result.partialDeletion)
        XCTAssertEqual(partial.keptFolders, [tx("files of 1 conversation: Codex left them in place", "archivos de 1 conversación: Codex los conservó")])
        XCTAssertTrue(partial.deletedFolders[0].hasPrefix(tx("2 conversations", "2 conversaciones")))
    }

    func testDescendantAppearingAfterApprovalKeepsTheWholeFamily() throws {
        let parent = uuid(), child = uuid(), late = uuid()
        let parentPath = try write(".codex/sessions/rollout-" + parent + ".jsonl", rollout(parent, days: 60), mtimeDays: 60)
        let childPath = try write(".codex/sessions/rollout-" + child + ".jsonl", rollout(child, days: 60), mtimeDays: 60)
        let db = try index([(parent, parentPath, 45, false), (child, childPath, 45, false)], children: [(parent, child)])
        let selection = try codexRow(.olderThan30Days, source.discover(context()))
        XCTAssertEqual(Set(selection.paths), [parentPath, childPath])
        tools.cliIsRunning = { true }
        tools.deletePaths = [parent: parentPath]
        var ctx = context()
        // An old-looking subagent joins the family after approval.
        let latePath = try write(".codex/sessions/rollout-" + late + ".jsonl", rollout(late, days: 60), mtimeDays: 60)
        let epoch = Int(fixture.now.addingTimeInterval(-45 * day).timeIntervalSince1970)
        try sql("INSERT INTO threads VALUES ('\(late)', \(epoch), 0, '\(latePath)');"
                + "INSERT INTO thread_spawn_edges VALUES ('\(child)', '\(late)');", db)
        ctx.liveUsage = { WorktreeProcessUsage(owners: [:], watchers: [], inaccessible: 0, loginAccounts: [], ownInspectionFailed: false) }
        let result = source.perform(selection, ctx)
        XCTAssertTrue(tools.deletes.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: parentPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: childPath))
        XCTAssertEqual(result.skippedItems, 1)
        XCTAssertEqual(result.freedBytes, 0)
    }

    func testTranscriptOpenedDuringTheFamilyRereadKeepsTheFamily() throws {
        let parent = uuid(), child = uuid()
        let parentPath = try write(".codex/sessions/rollout-" + parent + ".jsonl", rollout(parent, days: 60), mtimeDays: 60)
        let childPath = try write(".codex/sessions/rollout-" + child + ".jsonl", rollout(child, days: 60), mtimeDays: 60)
        try index([(parent, parentPath, 45, false), (child, childPath, 45, false)], children: [(parent, child)])
        let selection = try codexRow(.olderThan30Days, source.discover(context()))
        XCTAssertEqual(Set(selection.paths), [parentPath, childPath])
        tools.cliIsRunning = { true }
        tools.deletePaths = [parent: parentPath, child: childPath]
        var opened = false
        // A Codex worker opens the subagent transcript while Cala re-reads the family from the index.
        tools.onIndexQuery = { opened = true }
        let owner = WorktreeProcessUsage.Owner(pid: getpid(), name: "codex")
        var ctx = context()
        ctx.liveUsage = {
            WorktreeProcessUsage(owners: opened ? [WorktreeCleanupCore.realPath(childPath): [owner]] : [:], watchers: [],
                                 inaccessible: 0, loginAccounts: [], ownInspectionFailed: false)
        }
        let result = source.perform(selection, ctx)
        XCTAssertTrue(opened)
        XCTAssertTrue(tools.deletes.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: parentPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: childPath))
        XCTAssertEqual(result.problems, [tx("Conversations kept because they are open: ", "Conversaciones conservadas por estar abiertas: ") + "1"])
    }

    func testCodexErrorAfterRemovingEveryFileIsDeletedWithAWarning() throws {
        let id = uuid()
        let path = try write(".codex/sessions/rollout-" + id + ".jsonl", rollout(id, days: 60), mtimeDays: 60)
        try index([(id, path, 45, false)])
        let selection = try codexRow(.olderThan30Days, source.discover(context()))
        tools.deletePaths[id] = path
        tools.failDeleteIDs = [id]
        let expected = try allocated(path)
        let result = source.perform(selection, context())
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        XCTAssertTrue(result.done)
        XCTAssertEqual(result.freedBytes, expected)
        XCTAssertNil(result.partialDeletion)
        XCTAssertEqual(result.warnings, [tx("Codex returned an error; the conversation may still appear in its index: ",
                                            "Codex devolvió un error; puede quedar en su índice: ") + "1"])
    }

    func testOpenFileWithoutPathMatchesByInodeOrMakesTheCaptureUnverifiable() throws {
        let id = uuid()
        let path = try write(".codex/sessions/rollout-" + id + ".jsonl", rollout(id, days: 60), mtimeDays: 60)
        let other = try write("other.txt", "x")
        var info = stat()
        XCTAssertEqual(lstat(path, &info), 0)
        let oneFile: (pid_t, inout [proc_fdinfo]) -> Int? = { _, fds in
            fds[0] = proc_fdinfo(proc_fd: 3, proc_fdtype: UInt32(PROX_FDTYPE_VNODE))
            return 1
        }
        func unnamed(device: UInt32, inode: UInt64) -> (pid_t, Int32, inout vnode_fdinfowithpath) -> Bool {
            { _, _, vnode in
                vnode = vnode_fdinfowithpath()
                vnode.pvip.vip_vi.vi_stat.vst_dev = device
                vnode.pvip.vip_vi.vi_stat.vst_ino = inode
                return true
            }
        }
        let identified = try XCTUnwrap(WorktreeProcessUsage.capture(includeSelf: true, pids: [getpid()], listDescriptors: oneFile,
            describeDescriptor: unnamed(device: UInt32(bitPattern: info.st_dev), inode: UInt64(info.st_ino))))
        XCTAssertFalse(identified.ownInspectionFailed)
        XCTAssertEqual(identified.users(in: path).map(\.pid), [getpid()])
        XCTAssertTrue(identified.users(in: other).isEmpty)
        // No path and no device or inode: nothing proves the file is not one of ours.
        let anonymous = try XCTUnwrap(WorktreeProcessUsage.capture(includeSelf: true, pids: [getpid()], listDescriptors: oneFile,
            describeDescriptor: unnamed(device: 0, inode: 0)))
        XCTAssertTrue(anonymous.ownInspectionFailed)

        try index([(id, path, 45, false)])
        let selection = try codexRow(.olderThan30Days, source.discover(context()))
        tools.cliIsRunning = { true }
        tools.deletePaths[id] = path
        var ctx = context()
        ctx.liveUsage = { identified }
        let result = source.perform(selection, ctx)
        XCTAssertTrue(tools.deletes.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        XCTAssertEqual(result.problems, [tx("Conversations kept because they are open: ", "Conversaciones conservadas por estar abiertas: ") + "1"])

        ctx.liveUsage = {
            WorktreeProcessUsage(owners: [WorktreeCleanupCore.realPath(path): [.uncertain]], watchers: [],
                                 inaccessible: 0, loginAccounts: [], ownInspectionFailed: false)
        }
        let uncertain = source.perform(selection, ctx)
        XCTAssertTrue(tools.deletes.isEmpty)
        XCTAssertTrue(uncertain.deletionWasBlocked)
        XCTAssertEqual(uncertain.problems, [tx("Conversations kept because their use could not be checked: ",
                                               "Conversaciones conservadas porque no se pudo comprobar su uso: ") + "1"])

        var row = selection
        row.processUsers = [.uncertain]
        XCTAssertEqual(row.cleanupFacts.first?.label, tx("May be in use", "Puede estar en uso"))
    }

    func testEngineKeepsEveryOverlappingFilterSelectable() throws {
        let id = uuid()
        // Random printable data also occupies the minimum offer size on compressed volumes.
        let content = (0..<37000).map { _ in UUID().uuidString }.joined()
        try write(transcript(id), message(60, extra: content))
        try archived(id, value: true)
        let engine = CleanupEngine(sources: [source])
        var rows = [CleanupRow]()
        engine.discoverAll(context()) { rows = $0 }
        XCTAssertEqual(rows.map(\.id), AgentConversationFilter.allCases.flatMap {
            ["agentHistory:claude:" + $0.rawValue, "agentHistory:codex:" + $0.rawValue]
        })
        XCTAssertTrue(rows.filter { $0.id.hasPrefix("agentHistory:claude:") }.allSatisfy { $0.isSelectable && $0.operation != .none })
        XCTAssertTrue(rows.filter { $0.id.hasPrefix("agentHistory:codex:") }.allSatisfy { !$0.isSelectable })
    }

    func testMissingOrUnsupportedCodexIsNeverOffered() throws {
        let id = uuid()
        let path = try write(".codex/sessions/rollout-" + id + ".jsonl", rollout(id, days: 60), mtimeDays: 60)
        try index([(id, path, 45, false)])
        tools.available = false
        XCTAssertTrue(source.discover(context()).allSatisfy { $0.paths.isEmpty && !$0.isSelectable })
        XCTAssertTrue(tools.calls.isEmpty)
        tools.available = true
        tools.supportsDelete = false
        XCTAssertTrue(source.discover(context()).allSatisfy { $0.paths.isEmpty })
        tools.supportsDelete = true
        let approved = try codexRow(.olderThan30Days, source.discover(context()))
        XCTAssertEqual(approved.paths, [path])
        tools.available = false
        XCTAssertFalse(source.perform(approved, context()).done)
        XCTAssertTrue(tools.deletes.isEmpty)
    }

    func testConfiguredStoresReplaceDefaultsAndAreNeverPreselected() throws {
        let claude = try write("custom-claude/projects/repo/" + uuid() + ".jsonl", message(60))
        let id = uuid()
        let codex = try write("custom-codex/sessions/rollout-" + id + ".jsonl", rollout(id, days: 60), mtimeDays: 60)
        try index([(id, codex, 45, false)], folder: "custom-codex")
        try write(transcript(uuid()), message(60))
        try write(".codex/sessions/rollout-" + uuid() + ".jsonl", message(60))
        let ctx = context(variables: ["CLAUDE_CONFIG_DIR": "~/custom-claude", "CODEX_HOME": "~/custom-codex"])
        let rows = source.discover(ctx)
        let offer = try row(.olderThan30Days, rows)
        XCTAssertEqual(offer.paths, [claude])
        XCTAssertEqual(try codexRow(.olderThan30Days, rows).paths, [codex])
        XCTAssertFalse(rows.contains(where: \.isRecommended))
        XCTAssertTrue(tools.homes.allSatisfy { $0 == fixture.home + "/custom-codex" })
        XCTAssertTrue(tools.deletes.isEmpty)
    }

    // MARK: Reading Codex's index

    private func oldConversations(_ count: Int) throws -> [(id: String, path: String)] {
        let all = try (0..<count).map { _ -> (id: String, path: String) in
            let id = uuid()
            return (id, try write(".codex/sessions/rollout-" + id + ".jsonl", rollout(id, days: 60), mtimeDays: 60))
        }
        try index(all.map { ($0.id, $0.path, 45, false) })
        for item in all { tools.deletePaths[item.id] = item.path }
        return all
    }

    private let changed = tx("Conversations kept because they changed or are in use: ", "Conversaciones conservadas por cambios o uso: ")

    func testUnreadableIndexStopsOnceAndIsNotCalledAChange() throws {
        let all = try oldConversations(12)
        let selection = try codexRow(.olderThan30Days, source.discover(context()))
        XCTAssertEqual(selection.conversationItems?.count, 12)
        tools.failIndexQuery = true
        let before = tools.indexQueries
        var ctx = context(), waits = 0
        ctx.deletionProgress = { if case .waiting = $0 { waits += 1 } }
        let result = source.perform(selection, ctx)
        XCTAssertTrue(tools.deletes.isEmpty)
        XCTAssertTrue(all.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertEqual(result.skippedItems, 12)
        XCTAssertFalse(result.problems.contains { $0.hasPrefix(changed) }, "\(result.problems)")
        XCTAssertEqual(result.problems.count, 1)
        XCTAssertTrue(result.problems[0].contains(tx("could not be read", "No se pudo leer")), "\(result.problems)")
        XCTAssertEqual(result.nextStep, tx("Quit Codex and scan again.", "Cierra Codex y vuelve a analizar."))
        XCTAssertGreaterThan(waits, 0, "The wait is explained while it lasts")
        XCTAssertLessThanOrEqual(tools.indexQueries - before, 6, "A failure of the whole index must not be retried per conversation")
    }

    func testIndexThatFailsHalfwaySaysWhyAndWhatToDo() throws {
        let all = try oldConversations(3)
        // Without a server each conversation reads the index again: the second read finds it broken.
        let selection = try codexRow(.olderThan30Days, source.discover(context()))
        var ctx = context()
        ctx.deletionProgress = { if case .phase(.deleting) = $0 { self.tools.failIndexQuery = true } }
        let result = source.perform(selection, ctx)
        XCTAssertEqual(tools.deletes.count, 1)
        XCTAssertEqual(all.filter { FileManager.default.fileExists(atPath: $0.path) }.count, 2)
        XCTAssertEqual(result.skippedItems, 2)
        XCTAssertEqual(result.partialDeletion?.keptFolders, [tx("2 conversations: Codex's list could not be read",
                                                                "2 conversaciones: no se pudo leer la lista de Codex")])
        XCTAssertEqual(result.nextStep, tx("Quit Codex and scan again.", "Cierra Codex y vuelve a analizar."))
    }

    /// Canceled while the third of 40 is being deleted: that one is finished and the other 37 never start.
    private func assertCanceledAfterThree(_ result: CleanupRunResult, _ item: [String: Any], left: Int, line: UInt = #line) throws {
        XCTAssertEqual(left, 37, line: line)
        XCTAssertFalse(result.done, line: line)
        XCTAssertEqual(result.problems, [], "Canceling is not a problem of any conversation", line: line)
        XCTAssertEqual(result.skippedItems, 0, "Not run is neither kept nor failed", line: line)
        XCTAssertFalse(result.deletionWasBlocked, line: line)
        XCTAssertEqual(result.partialDeletion?.notRun, tx("37 conversations", "37 conversaciones"), line: line)
        XCTAssertEqual(result.partialDeletion?.keptFolders, [], line: line)
        XCTAssertEqual(result.nextStep, tx("Scan again to delete the rest.", "Vuelve a analizar para borrar el resto."), line: line)
        let conversations = try XCTUnwrap(item["conversations"] as? [[String: Any]], line: line)
        XCTAssertEqual(Dictionary(grouping: conversations) { $0["result"] as? String ?? "" }.mapValues(\.count),
                       ["deleted": 3, "skipped": 37], line: line)
    }

    private func left(_ paths: [String]) -> Int { paths.filter { FileManager.default.fileExists(atPath: $0) }.count }

    func testCancelingStopsBeforeTheNextCodexConversation() throws {
        let all = try oldConversations(40)
        let server = Server()
        server.paths = tools.deletePaths
        let codex = source([server])
        let selection = try codexRow(.olderThan30Days, codex.discover(context()))
        // With the window's own run: once a row starts deleting, `isCancelled` no longer sees the cancellation.
        let window = CleanupDeletionRun(items: [.init(id: selection.id, name: "Codex", path: nil)], logger: { _ in })
        XCTAssertTrue(window.begin(window.snapshot().items[0]))
        server.onDelete = { _ in if server.requests.count == 3 { window.requestCancel() } }
        var ctx = context()
        ctx.deletionProgress = window.report
        ctx.isCancelled = window.shouldStopPreparing
        ctx.stopRequested = { window.snapshot().cancellationRequested }
        let run = try historyItem(selection, ctx: ctx, source: codex)
        XCTAssertFalse(window.shouldStopPreparing())
        XCTAssertEqual(server.requests.count, 3)
        XCTAssertTrue(tools.deletes.isEmpty)
        try assertCanceledAfterThree(run.result, run.item, left: left(all.map(\.path)))
    }

    func testCancelingStopsBeforeTheNextConversationOfTheReducedCodex() throws {
        let ids = (0..<40).map { _ in uuid() }
        var paths = [String: String]()
        for (offset, id) in ids.enumerated() { paths[id] = try dated(id, day: offset % 9 + 1) }
        try index(ids.map { ($0, paths[$0]!, 45, false) })
        let codex = try reduced(paths)
        let selection = try codexRow(.olderThan30Days, codex.source.discover(context()))
        var ctx = context()
        ctx.stopRequested = { codex.small.requests.count >= 3 }
        let run = try historyItem(selection, ctx: ctx, source: codex.source)
        XCTAssertEqual([codex.small.requests.count, codex.full.requests.count], [3, 0])
        try assertCanceledAfterThree(run.result, run.item, left: left(Array(paths.values)))
    }

    func testCancelingStopsBeforeTheNextClaudeConversation() throws {
        let claude = try (0..<40).map { _ in try write(transcript(uuid()), message(60)) }
        let selection = try row(.olderThan30Days, source.discover(context()))
        var ctx = context()
        ctx.stopRequested = { self.left(claude) <= 37 }
        let run = try historyItem(selection, ctx: ctx)
        try assertCanceledAfterThree(run.result, run.item, left: left(claude))
    }

    func testCancelingFinishesTheFamilyInProgress() throws {
        let parent = uuid(), child = uuid(), other = uuid()
        let parentPath = try dated(parent, day: 1, padding: 2000)
        // An older agent, which only its own record links: Codex leaves it and Cala asks for it next.
        let childPath = try dated(child, day: 1)
        let otherPath = try dated(other, day: 2)
        let db = try index([(parent, parentPath, 45, false), (child, childPath, 45, false), (other, otherPath, 45, false)])
        try sql("ALTER TABLE threads ADD COLUMN source TEXT; UPDATE threads SET source="
                + "'{\"subagent\":{\"thread_spawn\":{\"parent_thread_id\":\"\(parent)\"}}}' WHERE id='\(child)'", db)
        let server = Server()
        server.paths = [parent: parentPath, child: childPath, other: otherPath]
        let source = source([server])
        let selection = try codexRow(.olderThan30Days, source.discover(context()))
        XCTAssertEqual(selection.conversationItems?.count, 2)
        var canceled = false
        server.onDelete = { _ in canceled = true }
        var ctx = context()
        ctx.stopRequested = { canceled }
        let result = source.perform(selection, ctx)
        XCTAssertEqual(server.requests, [parent, child])
        XCTAssertTrue(FileManager.default.fileExists(atPath: otherPath))
        XCTAssertEqual(result.skippedItems, 0)
        XCTAssertEqual(result.problems, [])
        XCTAssertEqual(result.partialDeletion?.notRun, tx("1 conversation", "1 conversación"))

        // Canceled before anything started.
        let none = self.source([Server()]).perform(try codexRow(.olderThan30Days, source.discover(context())), ctx)
        XCTAssertFalse(none.done)
        XCTAssertEqual([none.freedBytes, Int64(none.skippedItems ?? -1)], [0, 0])
        XCTAssertEqual(none.partialDeletion, .init(deletedFolders: [], keptFolders: [], notRun: tx("1 conversation", "1 conversación")))
    }

    func testIndexThatRecoversLetsEveryConversationProceed() throws {
        let all = try oldConversations(3)
        let selection = try codexRow(.olderThan30Days, source.discover(context()))
        tools.failNextIndexQueries = 2
        let result = source.perform(selection, context())
        XCTAssertTrue(result.done, "\(result.problems)")
        XCTAssertEqual(Set(tools.deletes.compactMap(\.arguments.last)), Set(all.map(\.id)))
    }

    /// The state left by a Codex process that exits after removing its shared memory file and before its WAL.
    func testIndexWithAWalAndNoSharedMemoryIsReadWithoutTouchingIt() throws {
        let all = try oldConversations(2)
        let folder = fixture.home + "/.codex", db = folder + "/state_5.sqlite"
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(db, &connection), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(connection, """
            PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;
            UPDATE threads SET updated_at=updated_at+60;
            """, nil, nil, nil), SQLITE_OK)
        let wal = try Data(contentsOf: URL(fileURLWithPath: db + "-wal")), main = try Data(contentsOf: URL(fileURLWithPath: db))
        XCTAssertFalse(wal.isEmpty)
        sqlite3_close(connection)
        try? FileManager.default.removeItem(atPath: db + "-shm")
        try main.write(to: URL(fileURLWithPath: db))
        try wal.write(to: URL(fileURLWithPath: db + "-wal"))

        let selection = try codexRow(.olderThan30Days, source.discover(context()))
        XCTAssertEqual(Set(selection.paths), Set(all.map(\.path)))
        let result = source.perform(selection, context())
        XCTAssertTrue(result.done, "\(result.problems)")
        XCTAssertEqual(tools.deletes.count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: db + "-shm"))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: db)), main)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: db + "-wal")), wal)
    }

    // MARK: Subagents Codex does not link

    func testSubagentKnownOnlyByItsSourceIsDeletedWithItsParent() throws {
        let parent = uuid(), child = uuid()
        let parentPath = try write(".codex/sessions/rollout-" + parent + ".jsonl", rollout(parent, days: 60), mtimeDays: 60)
        let childPath = try write(".codex/sessions/rollout-" + child + ".jsonl", rollout(child, days: 60), mtimeDays: 60)
        let db = try index([(parent, parentPath, 45, false), (child, childPath, 45, false)])
        try sql("ALTER TABLE threads ADD COLUMN source TEXT; UPDATE threads SET source="
                + "'{\"subagent\":{\"thread_spawn\":{\"parent_thread_id\":\"\(parent)\"}}}' WHERE id='\(child)'", db)
        let selection = try codexRow(.olderThan30Days, source.discover(context()))
        XCTAssertEqual(selection.paths, [parentPath, childPath])
        let expected = try allocated(parentPath) + allocated(childPath)
        // Codex deletes only the parent: it has no spawn edge to the subagent.
        tools.deletePaths = [parent: parentPath, child: childPath]
        let result = source.perform(selection, context())
        XCTAssertTrue(result.done, "\(result.problems)")
        XCTAssertEqual(result.freedBytes, expected)
        XCTAssertEqual(tools.deletes.compactMap(\.arguments.last), [parent, child])
        XCTAssertFalse(FileManager.default.fileExists(atPath: childPath))
    }

    func testSubagentWhoseParentIsGoneIsOfferedOnItsOwn() throws {
        let orphan = uuid(), parent = uuid()
        let path = try write(".codex/sessions/rollout-" + orphan + ".jsonl", rollout(orphan, days: 60), mtimeDays: 60)
        let db = try index([(orphan, path, 45, false)])
        try sql("ALTER TABLE threads ADD COLUMN source TEXT; UPDATE threads SET source="
                + "'{\"subagent\":{\"thread_spawn\":{\"parent_thread_id\":\"\(parent)\"}}}'", db)
        XCTAssertEqual(try codexRow(.olderThan30Days, source.discover(context())).paths, [path])
        // A parent that Codex has not indexed yet still exists: its subagent is not an orphan.
        try write(".codex/sessions/rollout-" + parent + ".jsonl", rollout(parent, days: 1), mtimeDays: 1)
        XCTAssertTrue(try codexRow(.olderThan30Days, source.discover(context())).paths.isEmpty)
    }

    // MARK: Claude records without a time

    func testClaudeRequestBlobsUseTheFileDateInScanAndDeletion() throws {
        let blob = "{\"type\":\"api-request-blob\",\"message\":{\"role\":\"user\"}}\n"
        let old = try write(transcript(uuid()), message(90) + blob, mtimeDays: 40)
        let touched = try write(transcript(uuid()), blob + message(90), mtimeDays: 3)
        // An index entry stored by the older rule must not decide either.
        let directory = URL(fileURLWithPath: fixture.home + "/scan-index")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var info = stat()
        XCTAssertEqual(lstat(touched, &info), 0)
        let stale: [String: Any] = [touched: ["version": try JSONSerialization.jsonObject(with: JSONEncoder().encode(CleanupPreviewCache.Version(info))),
                                              "summary": ["activity": fixture.now.addingTimeInterval(-90 * day).timeIntervalSinceReferenceDate, "bytes": 4096]]]
        try JSONSerialization.data(withJSONObject: stale).write(to: directory.appendingPathComponent("cleanup-transcripts-v1.json"))
        var scan = context()
        scan.deferChecks = true
        scan.previewCache = CleanupPreviewCache(directory: directory)
        let rows = source.discover(scan)
        let selection = try row(.olderThan30Days, rows)
        XCTAssertEqual(selection.paths, [old], "The file date is the earliest the last activity can be")
        XCTAssertEqual(Set(try row(.allExceptOpen, rows).paths), [old, touched])
        let result = source.perform(selection, context())
        XCTAssertTrue(result.done, "\(result.problems)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: old))
        // A message that should have a time and does not is still unreadable.
        try FileManager.default.removeItem(atPath: touched)
        try write(transcript(uuid()), "{\"type\":\"user\",\"message\":{}}\n", mtimeDays: 60)
        XCTAssertTrue(try row(.allExceptOpen, source.discover(context())).paths.isEmpty)
    }

    // MARK: Process inspection

    func testFailedProcessInspectionIsRepeatedOnceBeforeKeeping() throws {
        let claude = try write(transcript(uuid()), message(50))
        let codex = try oldConversations(1)[0]
        let rows = source.discover(context())
        for (selection, path) in [(try row(.olderThan30Days, rows), claude), (try codexRow(.olderThan30Days, rows), codex.path)] {
            var captures = 0
            var ctx = context()
            ctx.liveUsage = {
                captures += 1
                return self.codexUsage(open: [], failed: true)()
            }
            XCTAssertFalse(source.perform(selection, ctx).done)
            XCTAssertEqual(captures, 2)
            XCTAssertTrue(FileManager.default.fileExists(atPath: path))
            captures = 0
            ctx.liveUsage = {
                captures += 1
                return self.codexUsage(open: [], failed: captures == 1)()
            }
            let result = source.perform(selection, ctx)
            XCTAssertTrue(result.done, "\(result.problems)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        }
    }

    // MARK: Progress

    func testEveryConversationAdvancesTheProgress() throws {
        for _ in 0..<4 { try write(transcript(uuid()), message(50)) }
        _ = try oldConversations(4)
        let rows = source.discover(context())
        for selection in [try row(.olderThan30Days, rows), try codexRow(.olderThan30Days, rows)] {
            var steps = [Int](), totals = Set<Int>()
            var ctx = context()
            ctx.deletionProgress = { update in
                if case let .filesDeleted(done, total) = update { steps.append(done); totals.insert(total) }
            }
            XCTAssertTrue(source.perform(selection, ctx).done)
            XCTAssertEqual(steps, [0, 1, 2, 3, 4])
            XCTAssertEqual(totals, [4])
        }
    }

    // MARK: Real Codex, on fabricated data

    /// Opt-in: CALA_CODEX_BENCH is a disposable home with a copy of `.codex`, and CALA_CODEX_BENCH_TOOL the `codex`
    /// to run (isolate it there). Deletes the conversations older than 30 days and prints the time.
    /// _IDS: a file with the only ones to delete. _LIMIT: that many, evenly spread by size. _FULL: without `CodexReducedHome`.
    func testBenchmarkDeletingWithTheRealCodex() throws {
        let variables = ProcessInfo.processInfo.environment
        guard let home = variables["CALA_CODEX_BENCH"], let tool = variables["CALA_CODEX_BENCH_TOOL"] else {
            throw XCTSkip("Set CALA_CODEX_BENCH and CALA_CODEX_BENCH_TOOL")
        }
        let real = WorktreeCleanupCore.realPath(home)
        let owner = String(cString: getpwuid(getuid()).pointee.pw_dir)
        try XCTSkipIf(real == "/" || owner.hasPrefix(real) || real.hasPrefix(owner), "Only a disposable home can be used")
        struct Locator: ToolLocating {
            let tool: String
            let developerToolsInstalled = true
            func executable(_ name: String) -> String? { name == "codex" ? tool : nil }
        }
        var ctx = CleanupContext(home: real, environment: .init(path: ["/usr/bin", "/bin"], variables: [:]), tools: Locator(tool: tool),
                                 runner: ToolProcess.live, runningApps: [], ownBundleID: nil, projects: [], now: Date(),
                                 isCancelled: { false }, sameVolumeAsHome: { _ in true })
        let full = variables["CALA_CODEX_BENCH_FULL"] != nil
        let source = full ? AgentHistorySource(openCodexServer: CodexAppServer.open) : AgentHistorySource()
        // As the window does: with its index, in parallel. The deletion reads everything again.
        var preview = ctx
        preview.deferChecks = true
        preview.previewCache = CleanupPreviewCache(directory: URL(fileURLWithPath: real + "/index"))
        var selection = try codexRow(variables["CALA_CODEX_BENCH_IDS"] == nil ? .olderThan30Days : .allExceptOpen, source.discover(preview))
        var items = try XCTUnwrap(selection.conversationItems)
        let offered = items.count
        if let file = variables["CALA_CODEX_BENCH_IDS"] {
            let ids = Set(try String(contentsOfFile: file, encoding: .utf8).split(separator: "\n").map(String.init))
            items = items.filter { ids.contains($0.id) }
        }
        if let limit = variables["CALA_CODEX_BENCH_LIMIT"].flatMap(Int.init), limit < items.count {
            items.sort { ($0.estimate?.bytes ?? 0, $0.id) < ($1.estimate?.bytes ?? 0, $1.id) }
            items = (0..<limit).map { items[(2 * $0 + 1) * items.count / (2 * limit)] }
        }
        selection.conversationItems = items
        selection.paths = items.flatMap(\.paths)
        let bytes = items.reduce(Int64(0)) { $0 + ($1.estimate?.bytes ?? 0) }
        var captures = 0
        ctx.liveUsage = { captures += 1; return WorktreeProcessUsage.capture() }
        _ = CleanupTiming.drain()
        let start = Date()
        var milestones = [String]()
        var next = 10
        let files = selection.paths.count
        ctx.deletionProgress = { update in
            guard case let .filesDeleted(done, _) = update, done * 100 >= next * files, next <= 100 else { return }
            let left = items.reduce(Int64(0)) { $0 + (FileManager.default.fileExists(atPath: $1.paths[0]) ? $1.estimate?.bytes ?? 0 : 0) }
            milestones.append(String(format: "%d%% of files %.0f s, %.0f%% of bytes", next, Date().timeIntervalSince(start), 100 - 100 * Double(left) / Double(max(1, bytes))))
            while done * 100 >= next * files { next += 10 }
        }
        let result = source.perform(selection, ctx)
        let seconds = Date().timeIntervalSince(start)
        print("BENCH phases", CleanupTiming.drain())
        print("BENCH progress", milestones.joined(separator: " | "))
        print(String(format: "BENCH %@: %d of %d offered conversations, %d files, %.1f s, %.3f s each, %d process inspections, left on disk %d, freed %lld of %lld, problems %@",
                     full ? "complete" : "reduced", items.count, offered, files, seconds, seconds / Double(max(1, items.count)), captures,
                     selection.paths.filter { FileManager.default.fileExists(atPath: $0) }.count, result.freedBytes ?? -1, bytes,
                     String(describing: Dictionary(grouping: result.problems) { $0 }.mapValues(\.count))))
    }

    // MARK: Codex's app server

    private final class Server: CodexThreadDeleting {
        var answers: [String: CodexDeletion] = [:]
        var fallback: CodexDeletion = .deleted
        var paths: [String: String] = [:]
        var requests = [String]()
        var closed = 0
        var version: String?
        var onDelete: (String) -> Void = { _ in }
        var afterDelete: (String) -> Void = { _ in }
        func delete(_ id: String, isCancelled: () -> Bool) -> CodexDeletion {
            requests.append(id)
            onDelete(id)
            let answer = answers[id] ?? fallback
            if answer == .deleted, let path = paths[id] { try? FileManager.default.removeItem(atPath: path) }
            afterDelete(id)
            return answer
        }
        func close() { closed += 1 }
    }

    private func source(_ servers: [Server], started: @escaping () -> Void = {}) -> AgentHistorySource {
        var next = servers[...]
        return AgentHistorySource(codexCLIIsRunning: { false }, openCodexServer: { _, _, _, _ in started(); return next.popFirst() })
    }

    func testOneServerDeletesEveryConversationCheckingEachOneAgain() throws {
        let all = try oldConversations(10)
        let server = Server()
        server.paths = tools.deletePaths
        var starts = 0, captures = 0
        let source = source([server]) { starts += 1 }
        let selection = try codexRow(.olderThan30Days, source.discover(context()))
        let before = tools.indexQueries
        var ctx = context()
        ctx.liveUsage = { captures += 1; return self.codexUsage(open: [all[3].path])() }
        let result = source.perform(selection, ctx)
        XCTAssertEqual(Set(server.requests), Set(all.map(\.id)).subtracting([all[3].id]))
        // Starting Codex and reading transcripts is shared. What protects each conversation is looked at for each one.
        XCTAssertEqual([starts, server.closed], [1, 1])
        XCTAssertEqual(captures, 10)
        XCTAssertGreaterThanOrEqual(tools.indexQueries - before, 10)
        XCTAssertTrue(tools.deletes.isEmpty)
        XCTAssertEqual(result.problems, [tx("Conversations kept because they are open: ", "Conversaciones conservadas por estar abiertas: ") + "1"])
    }

    func testAConversationChangedInsideASharedReadIsKept() throws {
        let all = try oldConversations(3)
        let server = Server()
        server.paths = tools.deletePaths
        let source = source([server])
        let selection = try codexRow(.olderThan30Days, source.discover(context()))
        let order = try XCTUnwrap(selection.conversationItems).compactMap(\.paths.first)
        var ctx = context()
        ctx.liveUsage = codexUsage(open: [])
        // After the shared read, the second one is written and the third gets a writer.
        ctx.deletionProgress = { update in
            guard case .phase = update, server.requests.isEmpty else { return }
            let handle = FileHandle(forWritingAtPath: order[1])
            handle?.seekToEndOfFile()
            handle?.write(Data("{}\n".utf8))
            try? handle?.close()
            let last = all.first { $0.path == order[2] }!.id
            _ = try? self.write(".codex/thread-writer-locks/" + last + ".lock", "")
        }
        let result = source.perform(selection, ctx)
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertEqual(result.skippedItems, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: order[1]) && FileManager.default.fileExists(atPath: order[2]))
    }

    func testServerWithoutTheRequestFallsBackToTheCommand() throws {
        let all = try oldConversations(3)
        let server = Server()
        server.fallback = .unsupported
        let source = source([server])
        let result = source.perform(try codexRow(.olderThan30Days, source.discover(context())), context())
        XCTAssertTrue(result.done, "\(result.problems)")
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertEqual(Set(tools.deletes.compactMap(\.arguments.last)), Set(all.map(\.id)))
    }

    func testLostServerIsReplacedAndItsConversationCheckedAgain() throws {
        let all = try oldConversations(3)
        let first = Server(), second = Server()
        first.fallback = .lost
        second.paths = tools.deletePaths
        let source = source([first, second])
        let result = source.perform(try codexRow(.olderThan30Days, source.discover(context())), context())
        XCTAssertTrue(result.done, "\(result.problems)")
        XCTAssertEqual([first.requests.count, first.closed, second.requests.count, second.closed], [1, 1, 3, 1])
        XCTAssertTrue(all.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertTrue(tools.deletes.isEmpty)
    }

    /// Runs `after` when Codex has finished with each conversation.
    private func hooked(_ after: @escaping (String) -> Void) -> Server {
        let server = Server()
        server.afterDelete = after
        return server
    }

    func testACodexConversationOpenedWhileAnotherIsDeletedIsKept() throws {
        _ = try oldConversations(2)
        var opened = false, order: [String] = []
        let server = hooked { _ in opened = true }
        server.paths = tools.deletePaths
        let source = source([server])
        let selection = try codexRow(.olderThan30Days, source.discover(context()))
        order = try XCTUnwrap(selection.conversationItems).compactMap(\.paths.first)
        var ctx = context()
        ctx.liveUsage = { self.codexUsage(open: opened ? [order[1]] : [])() }
        _ = source.perform(selection, ctx)
        XCTAssertTrue(FileManager.default.fileExists(atPath: order[1]))
    }

    func testAClaudeConversationOpenedWhileAnotherIsDeletedIsKept() throws {
        for _ in 0..<2 { try write(transcript(uuid()), message(50)) }
        let selection = try row(.olderThan30Days, source.discover(context()))
        let order = try XCTUnwrap(selection.conversationItems).compactMap(\.paths.first)
        var ctx = context()
        ctx.liveUsage = { self.codexUsage(open: FileManager.default.fileExists(atPath: order[0]) ? [] : [order[1]])() }
        _ = source.perform(selection, ctx)
        XCTAssertTrue(FileManager.default.fileExists(atPath: order[1]))
    }

    func testASubagentCreatedWhileAnotherConversationIsDeletedKeepsItsFamily() throws {
        let all = try oldConversations(2), late = uuid()
        let db = fixture.home + "/.codex/state_5.sqlite"
        var order: [String] = [], latePath = "", second = ""
        var server: Server!
        server = hooked { id in
            if server.requests.count == 1 {
                latePath = try! self.write(".codex/sessions/rollout-" + late + ".jsonl", self.rollout(late, days: 0), mtimeDays: 0)
                try! self.sql("INSERT INTO threads VALUES ('\(late)', \(Int(self.fixture.now.timeIntervalSince1970)), 0, '\(latePath)');"
                    + "INSERT INTO thread_spawn_edges VALUES ('\(second)', '\(late)');", db)
            } else if id == second { try? FileManager.default.removeItem(atPath: latePath) } // Codex deletes descendants.
        }
        server.paths = tools.deletePaths
        let source = source([server])
        let selection = try codexRow(.olderThan30Days, source.discover(context()))
        order = try XCTUnwrap(selection.conversationItems).compactMap(\.paths.first)
        second = all.first { $0.path == order[1] }!.id
        var ctx = context()
        ctx.liveUsage = codexUsage(open: [])
        let result = source.perform(selection, ctx)
        XCTAssertTrue(FileManager.default.fileExists(atPath: latePath))
    }

    func testAnUnlinkedSubagentOpenedWhileItsParentIsDeletedIsKept() throws {
        let parent = uuid(), child = uuid()
        let parentPath = try write(".codex/sessions/rollout-" + parent + ".jsonl", rollout(parent, days: 60), mtimeDays: 60)
        let childPath = try write(".codex/sessions/rollout-" + child + ".jsonl", rollout(child, days: 60), mtimeDays: 60)
        let db = try index([(parent, parentPath, 45, false), (child, childPath, 45, false)])
        try sql("ALTER TABLE threads ADD COLUMN source TEXT; UPDATE threads SET source="
                + "'{\"subagent\":{\"thread_spawn\":{\"parent_thread_id\":\"\(parent)\"}}}' WHERE id='\(child)'", db)
        var opened = false
        let server = hooked { id in if id == parent { Thread.sleep(forTimeInterval: 2.5); opened = true } }
        server.paths = [parent: parentPath, child: childPath]
        let source = source([server])
        let selection = try codexRow(.olderThan30Days, source.discover(context()))
        XCTAssertEqual(selection.paths, [parentPath, childPath])
        var ctx = context()
        ctx.liveUsage = { self.codexUsage(open: opened ? [childPath] : [])() }
        _ = source.perform(selection, ctx)
        XCTAssertTrue(FileManager.default.fileExists(atPath: childPath))
    }

    func testACopyWithoutDateDoesNotHideARecentMessage() throws {
        let blob = "{\"type\":\"api-request-blob\",\"message\":{\"role\":\"user\"}}\n"
        let path = try write(transcript(uuid()), message(2) + blob, mtimeDays: 60)
        let selection = try row(.olderThan30Days, source.discover(context()))
        XCTAssertEqual(selection.paths, [])
    }

    func testASubagentOnlyInAnAbandonedWALKeepsItsFamily() throws {
        let all = try oldConversations(1), child = uuid()
        let childPath = try write(".codex/sessions/rollout-" + child + ".jsonl", rollout(child, days: 1), mtimeDays: 1)
        let approved = try codexRow(.olderThan30Days, source.discover(context()))
        XCTAssertEqual(approved.paths, [all[0].path])
        let db = fixture.home + "/.codex/state_5.sqlite"
        var c: OpaquePointer?
        XCTAssertEqual(sqlite3_open(db, &c), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(c, """
            PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;
            INSERT INTO threads VALUES ('\(child)', \(Int(fixture.now.timeIntervalSince1970)), 0, '\(childPath)');
            INSERT INTO thread_spawn_edges VALUES ('\(all[0].id)', '\(child)');
            """, nil, nil, nil), SQLITE_OK)
        let wal = try Data(contentsOf: URL(fileURLWithPath: db + "-wal")), main = try Data(contentsOf: URL(fileURLWithPath: db))
        sqlite3_close(c)
        try? FileManager.default.removeItem(atPath: db + "-shm")
        try main.write(to: URL(fileURLWithPath: db)); try wal.write(to: URL(fileURLWithPath: db + "-wal"))
        let result = source.perform(approved, context())
        XCTAssertTrue(tools.deletes.isEmpty, "\(result)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: all[0].path))
        XCTAssertEqual(try codexRow(.olderThan30Days, source.discover(context())).paths, [])
    }

    func testAClaudeSessionResumedWhileAnotherIsDeletedIsKept() throws {
        for _ in 0..<2 { try write(transcript(uuid()), message(50)) }
        let selection = try row(.olderThan30Days, source.discover(context()))
        let order = try XCTUnwrap(selection.conversationItems).compactMap(\.paths.first)
        var ctx = context()
        ctx.liveUsage = codexUsage(open: [])
        var once = false
        ctx.deletionProgress = { update in
            guard case .phase = update, !once else { return }
            once = true
            let id = ((order[1] as NSString).lastPathComponent as NSString).deletingPathExtension
            try! self.fixture.json(["pid": getpid(), "sessionId": id], at: ".claude/sessions/\(getpid()).json")
        }
        _ = source.perform(selection, ctx)
        XCTAssertTrue(once)
        XCTAssertFalse(FileManager.default.fileExists(atPath: order[0]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: order[1]))
    }

    func testConversationCodexIsWritingIsReportedAsOpen() throws {
        let all = try oldConversations(2)
        let server = Server()
        server.paths = tools.deletePaths
        server.answers[all[0].id] = .inUse
        let source = source([server])
        let result = source.perform(try codexRow(.olderThan30Days, source.discover(context())), context())
        XCTAssertEqual(result.problems, [tx("Conversations kept because they are open: ", "Conversaciones conservadas por estar abiertas: ") + "1"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: all[0].path))
    }

    func testCompressedCopyLeftBehindIsNotCountedAsDeleted() throws {
        let item = try oldConversations(1)[0]
        let server = Server()
        let source = source([server])
        let selection = try codexRow(.olderThan30Days, source.discover(context()))
        var ctx = context()
        ctx.deletionProgress = { update in
            if case .phase = update { try? FileManager.default.moveItem(atPath: item.path, toPath: item.path + ".zst") }
        }
        let result = source.perform(selection, ctx)
        XCTAssertFalse(result.done)
        XCTAssertEqual(result.freedBytes, 0)
    }

    func testPersistentlyFailedInspectionStopsAfterThreeConversations() throws {
        _ = try oldConversations(8)
        let selection = try codexRow(.olderThan30Days, source.discover(context()))
        var captures = 0
        var ctx = context()
        ctx.liveUsage = { captures += 1; return nil }
        let result = source.perform(selection, ctx)
        XCTAssertEqual(captures, 6)
        XCTAssertTrue(tools.deletes.isEmpty)
        XCTAssertEqual(result.problems, [tx("Conversations kept because their use could not be checked: ",
                                            "Conversaciones conservadas porque no se pudo comprobar su uso: ") + "8"])
    }

    // MARK: Codex looking at one folder

    /// A conversation as Codex 0.180.0 writes it, in the folder of its day.
    private func dated(_ id: String, day: Int, folder: String? = nil, named: String? = nil, fields: String = "", padding: Int = 0) throws -> String {
        let text = """
            {"timestamp":"\(stamp(60))","type":"session_meta","payload":{"id":"\(id)","session_id":"\(id)","timestamp":"\(stamp(60))","cwd":"/tmp","originator":"codex","cli_version":"0.180.0"\(fields)}}
            {"type":"response_item","payload":{"type":"message","role":"user"},"timestamp":"\(stamp(60))"}
            """ + "\n" + String(repeating: "{\"timestamp\":\"\(stamp(60))\",\"type\":\"event_msg\",\"payload\":{\"type\":\"agent_message\"}}\n", count: padding)
        let folder = folder ?? String(format: "sessions/2026/10/%02d", day)
        return try write(".codex/\(folder)/rollout-2026-10-\(String(format: "%02d", day))T10-00-00-\(named ?? id).jsonl", text, mtimeDays: 60)
    }

    private struct Reduced { let source: AgentHistorySource; let full: Server; let small: Server; let homes: () -> [String] }

    private func reduced(_ paths: [String: String], version: String? = "0.180.0") throws -> Reduced {
        try FileManager.default.createDirectory(atPath: fixture.home + "/.codex/thread-writer-locks", withIntermediateDirectories: true)
        let full = Server(), small = Server()
        for server in [full, small] { server.version = version; server.paths = paths }
        var homes = [String]()
        let codex = fixture.home + "/.codex"
        let source = AgentHistorySource(codexCLIIsRunning: { false }, openCodexServer: { _, _, _, _ in full }, openReducedServer: { _, variables, home, _ in
            homes.append(home)
            XCTAssertEqual(variables["CODEX_HOME"], home)
            XCTAssertEqual(variables["CODEX_SQLITE_HOME"], codex, "The databases are always the real ones")
            XCTAssertEqual(WorktreeCleanupCore.realPath(home + "/thread-writer-locks"), codex + "/thread-writer-locks", "And the writer locks")
            return small
        })
        return .init(source: source, full: full, small: small, homes: { homes })
    }

    func testKnownCodexDeletesLargestFirstSeeingOnlyTheFolderOfEachConversation() throws {
        let ids = (0..<4).map { _ in uuid() }
        var paths = [String: String]()
        for (offset, id) in ids.enumerated() { paths[id] = try dated(id, day: offset + 1, padding: offset == 2 ? 2000 : 0) }
        // An archived one, and an agent from the next day with its parent.
        let old = uuid(), child = uuid()
        paths[old] = try dated(old, day: 9, folder: "archived_sessions")
        let childPath = try dated(child, day: 2)
        try index((ids + [child]).map { ($0, paths[$0] ?? childPath, 45, false) } + [(old, paths[old]!, 45, true)], children: [(ids[0], child)])
        let codex = try reduced(paths)
        var seen = [String: [String]]()
        codex.small.onDelete = { id in
            let home = codex.homes()[0]
            seen[id] = ["sessions", "archived_sessions"].filter { FileManager.default.fileExists(atPath: home + "/" + $0) }
                .map { $0 + ">" + WorktreeCleanupCore.realPath(home + "/" + $0).replacingOccurrences(of: self.fixture.home + "/.codex/", with: "") }
            if id == ids[0] { try? FileManager.default.removeItem(atPath: childPath) }
        }
        let selections = try [AgentConversationFilter.olderThan30Days, .archivedOnly].map { try codexRow($0, codex.source.discover(context())) }
        var ctx = context()
        ctx.deletionProgress = { if case .note = $0 { XCTFail("A known version is not slow") } }
        let result = codex.source.perform(selections[0], ctx)
        XCTAssertTrue(result.done, "\(result.problems)")
        XCTAssertEqual(codex.full.requests, [])
        XCTAssertEqual(codex.small.requests.first, ids[2], "The largest first")
        if seen[old] == nil { XCTAssertTrue(codex.source.perform(selections[1], context()).done) }
        XCTAssertEqual(seen, [ids[0]: ["sessions>sessions/2026/10"], ids[1]: ["sessions>sessions/2026/10/02"], ids[2]: ["sessions>sessions/2026/10/03"],
                              ids[3]: ["sessions>sessions/2026/10/04"], old: ["archived_sessions>archived_sessions"]])
        XCTAssertTrue(paths.values.allSatisfy { !FileManager.default.fileExists(atPath: $0) })
        XCTAssertTrue(codex.homes().allSatisfy { !FileManager.default.fileExists(atPath: $0) }, "The temporary home is removed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.home + "/.codex/thread-writer-locks"), "And nothing it links to")
    }

    func testAnyOtherCodexVersionReadsEverythingItself() throws {
        for version in ["0.180.1", "0.181.0-alpha.1", nil] {
            let id = uuid(), path = try dated(id, day: 1)
            try? FileManager.default.removeItem(atPath: fixture.home + "/.codex/state_5.sqlite")
            try index([(id, path, 45, false)])
            let codex = try reduced([id: path], version: version)
            var ctx = context(), notes = [String]()
            ctx.deletionProgress = { if case let .note(text) = $0 { notes.append(text) } }
            XCTAssertTrue(codex.source.perform(try codexRow(.olderThan30Days, codex.source.discover(context())), ctx).done)
            XCTAssertEqual(notes, [tx("This version of Codex deletes conversations more slowly.",
                                      "Esta versión de Codex borra las conversaciones más despacio.")])
            XCTAssertEqual(codex.homes(), [], version ?? "no version")
            XCTAssertEqual(codex.full.requests, [id])
        }
    }

    /// What Codex looks for in every transcript. Each case must reach the Codex that sees them all.
    func testConversationsThatOthersNeedAreLeftToTheCompleteCodex() throws {
        let other = uuid()
        let cases: [(String, (String) throws -> Void)] = [
            ("a fork continues from its history", { _ = try self.dated(other, day: 7, fields: ",\"history_base\":{\"thread_id\":\"\($0)\",\"end_ordinal_exclusive\":1,\"end_byte_offset\":1}") }),
            ("an archived fork", { _ = try self.dated(other, day: 7, folder: "archived_sessions", fields: ",\"history_base\":{\"thread_id\":\"\($0)\",\"end_ordinal_exclusive\":1,\"end_byte_offset\":1}") }),
            ("a side chat attached to it", { _ = try self.dated(other, day: 7, fields: ",\"attached_thread\":true,\"forked_from_id\":\"\($0)\"") }),
            ("another transcript of the thread, after a revert", { _ = try self.dated($0, day: 7, named: $0 + "_" + other) }),
            ("a transcript that cannot be read", { _ in _ = try self.write(".codex/sessions/2026/10/07/rollout-2026-10-07T10-00-00-\(other).jsonl.zst", "not zstd") }),
            ("a transcript being created", { _ in
                let path = try self.write(".codex/sessions/2026/10/07/rollout-2026-10-07T10-00-00-\(other).jsonl", "{\"timest")
                try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: path) }),
            ("a name in the session index", { try self.fixture.write(Data("{\"id\":\"\($0)\",\"thread_name\":\"x\"}\n".utf8), at: ".codex/session_index.jsonl") }),
            ("a store of images", { _ in try self.fixture.write(Data(), at: ".codex/rollout-images/images_1.sqlite") }),
            ("managed settings", { _ in try self.fixture.write(Data(), at: ".codex/managed_config.toml") }),
        ]
        for (name, prepare) in cases {
            for late in [false, true] {
                try? FileManager.default.removeItem(atPath: fixture.home + "/.codex")
                let id = uuid(), free = uuid()
                let paths = [id: try dated(id, day: 1), free: try dated(free, day: 1, padding: 500)]
                try index(paths.map { ($0.key, $0.value, 45, false) })
                let codex = try reduced(paths)
                if !late { try prepare(id) }
                let selection = try codexRow(.olderThan30Days, codex.source.discover(context()))
                XCTAssertEqual(selection.conversationItems?.count, 2, name)
                // Late: it appears after the group was read, while Codex deletes the first one.
                if late {
                    codex.small.onDelete = { deleted in
                        guard deleted == free else { return }
                        do { try prepare(id) } catch { XCTFail("\(name): \(error)") }
                    }
                }
                _ = codex.source.perform(selection, context())
                XCTAssertFalse(codex.small.requests.contains(id), "\(name), late: \(late)")
                XCTAssertTrue(codex.full.requests.contains(id), "\(name), late: \(late)")
            }
        }
    }

    func testForksDeletedTogetherWithTheirOriginNeedNothingElse() throws {
        // A subagent whose history continues from its parent's is inside the same family.
        let id = uuid(), child = uuid()
        let paths = [id: try dated(id, day: 1), child: try dated(child, day: 1, fields: ",\"history_base\":{\"thread_id\":\"\(id)\",\"end_ordinal_exclusive\":1,\"end_byte_offset\":1}")]
        try index(paths.map { ($0.key, $0.value, 45, false) }, children: [(id, child)])
        let codex = try reduced(paths)
        XCTAssertTrue(codex.source.perform(try codexRow(.olderThan30Days, codex.source.discover(context())), context()).done)
        XCTAssertEqual([codex.small.requests, codex.full.requests], [[id, child], []])
    }

    func testCompleteCodexDecidesWhatTheReducedOneRefusesOrLeavesHalfway() throws {
        for (answer, removes) in [(CodexDeletion.refused(nil), false), (.unsupported, false), (.lost, false), (.lost, true)] {
            try? FileManager.default.removeItem(atPath: fixture.home + "/.codex")
            let all = (0..<3).map { _ in uuid() }
            var paths = [String: String]()
            for id in all { paths[id] = try dated(id, day: 1) }
            try index(paths.map { ($0.key, $0.value, 45, false) })
            let codex = try reduced(paths)
            codex.small.fallback = answer
            if removes { codex.small.onDelete = { try? FileManager.default.removeItem(atPath: paths[$0]!) } }
            let result = codex.source.perform(try codexRow(.olderThan30Days, codex.source.discover(context())), context())
            XCTAssertTrue(result.done, "\(answer) \(result.problems)")
            XCTAssertEqual(Set(codex.full.requests), Set(all), "Also when only its records are left")
            XCTAssertEqual(codex.small.requests.count, answer == .refused(nil) ? 3 : 1, "\(answer)")
        }
        // A writer is not something the complete one would see differently.
        let id = uuid(), path = try dated(id, day: 2)
        try? FileManager.default.removeItem(atPath: fixture.home + "/.codex/state_5.sqlite")
        try index([(id, path, 45, false)])
        let codex = try reduced([id: path])
        codex.small.fallback = .inUse
        XCTAssertFalse(codex.source.perform(try codexRow(.olderThan30Days, codex.source.discover(context())), context()).done)
        XCTAssertEqual(codex.full.requests, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
    }

    /// The conversations of a group are read together, and each one is looked at again before its own deletion.
    func testChangesWhileTheFirstOfAGroupIsDeletedKeepTheOthers() throws {
        let first = uuid(), spawns = uuid(), older = uuid(), opened = uuid(), indexed = uuid(), last = uuid(), late = uuid(), hidden = uuid()
        var paths = [String: String]()
        for id in [first, spawns, older, opened, indexed, last] { paths[id] = try dated(id, day: 1, padding: id == first ? 2000 : 0) }
        let db = try index(paths.map { ($0.key, $0.value, 45, false) })
        try sql("ALTER TABLE threads ADD COLUMN source TEXT", db)
        let codex = try reduced(paths)
        let selection = try codexRow(.olderThan30Days, codex.source.discover(context()))
        var agents = [String: String]()
        codex.small.onDelete = { id in
            guard id == first else { return }
            do {
                // One agent in Codex's table, and one that only its own record links.
                for id in [late, hidden] { agents[id] = try self.dated(id, day: 2) }
                try self.sql("""
                    INSERT INTO threads SELECT '\(late)', updated_at, 0, '\(agents[late]!)', NULL FROM threads WHERE id='\(first)';
                    INSERT INTO thread_spawn_edges VALUES ('\(spawns)', '\(late)');
                    INSERT INTO threads SELECT '\(hidden)', updated_at, 0, '\(agents[hidden]!)',
                        '{"subagent":{"thread_spawn":{"parent_thread_id":"\(older)"}}}' FROM threads WHERE id='\(first)';
                    UPDATE threads SET updated_at=updated_at+1 WHERE id='\(indexed)';
                    """, db)
            } catch { XCTFail("\(error)") }
        }
        var ctx = context()
        ctx.liveUsage = { self.codexUsage(open: codex.small.requests.isEmpty ? [] : [paths[opened]!])() }
        let result = codex.source.perform(selection, ctx)
        XCTAssertEqual(codex.small.requests, [first, last])
        XCTAssertEqual(codex.full.requests, [])
        XCTAssertEqual(left(Array(paths.values)), 4)
        XCTAssertEqual(left(Array(agents.values)), 2)
        XCTAssertEqual(result.skippedItems, 4)
    }

    func testReducedCodexIsNotUsedForAConversationThatChangedOrIsBeingWritten() throws {
        let ids = (0..<3).map { _ in uuid() }
        var paths = [String: String]()
        for (offset, id) in ids.enumerated() { paths[id] = try dated(id, day: 1, padding: 1000 - offset * 400) }
        try index(paths.map { ($0.key, $0.value, 45, false) })
        let codex = try reduced(paths)
        codex.small.onDelete = { _ in
            _ = try? self.write(".codex/thread-writer-locks/\(ids[1]).lock", "")
            let handle = FileHandle(forWritingAtPath: paths[ids[2]]!)
            handle?.seekToEndOfFile(); handle?.write(Data("{}\n".utf8)); try? handle?.close()
        }
        let result = codex.source.perform(try codexRow(.olderThan30Days, codex.source.discover(context())), context())
        XCTAssertEqual([codex.small.requests, codex.full.requests], [[ids[0]], []])
        XCTAssertEqual(result.skippedItems, 2)
    }

    /// While another process holds Codex's coordination lock, the reduced Codex would wait for it without seeing a fork
    /// made meanwhile. The complete one looks for forks after it has the lock.
    func testCompleteCodexIsUsedWhileItsCoordinationLockIsBusyOrCannotBeChecked() throws {
        // From the start, or taken once the first conversation of the group is being deleted, or after the checks.
        for (state, usesReduced) in [("missing", true), ("free", true), ("held", false), ("taken", false), ("late", false), ("link", false), ("folder", false), ("unreadable", false)] {
            try? FileManager.default.removeItem(atPath: fixture.home + "/.codex")
            let ids = [uuid(), uuid()]
            var paths = [String: String]()
            for (offset, id) in ids.enumerated() { paths[id] = try dated(id, day: 1, padding: offset == 0 ? 2000 : 0) }
            try index(paths.map { ($0.key, $0.value, 45, false) })
            let codex = try reduced(paths)
            let lock = fixture.home + "/.codex/thread-writer-locks/.coordination.lock", target = fixture.home + "/lock-target"
            var held: Int32 = -1
            defer { if held >= 0 { close(held) } }
            func hold() {
                held = open(lock, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
                XCTAssertEqual(flock(held, LOCK_EX | LOCK_NB), 0)
            }
            switch state {
            case "free": try write(".codex/thread-writer-locks/.coordination.lock", "")
            case "held": hold()
            case "taken": codex.small.onDelete = { if $0 == ids[0] { hold() } }
            case "link":
                try write("lock-target", "")
                XCTAssertEqual(symlink(target, lock), 0)
            case "folder": try FileManager.default.createDirectory(atPath: lock, withIntermediateDirectories: false)
            case "unreadable":
                try write(".codex/thread-writer-locks/.coordination.lock", "")
                XCTAssertEqual(chmod(lock, 0), 0)
            default: break
            }
            var ctx = context()
            ctx.deletionProgress = { if case .phase = $0, state == "late", held < 0 { hold() } }
            let result = codex.source.perform(try codexRow(.olderThan30Days, codex.source.discover(context())), ctx)
            XCTAssertTrue(result.done, "\(state) \(result.problems)")
            XCTAssertEqual(codex.small.requests, usesReduced ? ids : state == "taken" ? [ids[0]] : [], state)
            XCTAssertEqual(codex.full.requests, usesReduced ? [] : state == "taken" ? [ids[1]] : ids, state)
            if state == "missing" { XCTAssertFalse(FileManager.default.fileExists(atPath: lock), "Only Codex creates it") }
        }
    }

    /// Cala only looks at the lock: Codex needs it for the deletion.
    func testTheCoordinationLockIsFreeWhenTheReducedCodexIsAsked() throws {
        let id = uuid(), path = try dated(id, day: 1)
        try index([(id, path, 45, false)])
        let codex = try reduced([id: path])
        let lock = try write(".codex/thread-writer-locks/.coordination.lock", "")
        var free = false
        codex.small.onDelete = { _ in
            let fd = open(lock, O_RDONLY | O_CLOEXEC)
            free = flock(fd, LOCK_EX | LOCK_NB) == 0
            close(fd)
        }
        XCTAssertTrue(codex.source.perform(try codexRow(.olderThan30Days, codex.source.discover(context())), context()).done)
        XCTAssertEqual(codex.small.requests, [id])
        XCTAssertTrue(free)
    }

    // MARK: Changes while Codex or the process capture takes its time

    private func append(_ path: String) {
        let handle = FileHandle(forWritingAtPath: path)
        handle?.seekToEndOfFile(); handle?.write(Data("{}\n".utf8)); try? handle?.close()
    }

    /// A lock of Codex can make the reduced one wait 30 s before it refuses. The complete one must not delete what
    /// changed meanwhile.
    func testWhatChangesWhileTheReducedCodexRefusesIsNotDeletedByTheCompleteOne() throws {
        let isOpen = tx("Conversations kept because they are open: ", "Conversaciones conservadas por estar abiertas: ") + "1"
        let unknown = tx("Conversations kept because their use could not be checked: ",
                         "Conversaciones conservadas porque no se pudo comprobar su uso: ") + "1"
        for (name, problem) in [("written", changed + "1"), ("writer", changed + "1"), ("indexed", changed + "1"), ("agent", changed + "1"),
                                ("opened", isOpen), ("unknown use", unknown), ("nothing", nil)] {
            for answer in [CodexDeletion.refused(nil), .unsupported, .lost] {
                try? FileManager.default.removeItem(atPath: fixture.home + "/.codex")
                let id = uuid(), late = uuid(), path = try dated(id, day: 1)
                let db = try index([(id, path, 45, false)])
                let codex = try reduced([id: path])
                codex.small.fallback = answer
                var refused = false
                codex.small.onDelete = { _ in
                    refused = true
                    do {
                        switch name {
                        case "written": self.append(path)
                        case "writer": try self.write(".codex/thread-writer-locks/\(id).lock", "")
                        case "indexed": try self.sql("UPDATE threads SET updated_at=updated_at+1", db)
                        case "agent": try self.sql("INSERT INTO threads VALUES ('\(late)', 1, 0, '\(try self.dated(late, day: 2))'); "
                            + "INSERT INTO thread_spawn_edges VALUES ('\(id)', '\(late)')", db)
                        default: break
                        }
                    } catch { XCTFail("\(error)") }
                }
                var ctx = context()
                ctx.liveUsage = {
                    guard refused else { return self.codexUsage(open: [])() }
                    return self.codexUsage(open: name == "opened" ? [path] : [], failed: name == "unknown use")()
                }
                let result = codex.source.perform(try codexRow(.olderThan30Days, codex.source.discover(context())), ctx)
                XCTAssertEqual(codex.small.requests, [id])
                XCTAssertEqual(codex.full.requests, problem == nil ? [id] : [], "\(name), \(answer)")
                XCTAssertEqual(FileManager.default.fileExists(atPath: path), problem != nil, "\(name), \(answer)")
                XCTAssertEqual(result.problems, problem.map { [$0] } ?? [], "\(name), \(answer)")
                XCTAssertTrue(tools.deletes.isEmpty)
            }
        }
    }

    /// The same without a server: `codex delete` is the one that would delete it.
    func testWhatChangesWhileAServerFailsIsNotDeletedByTheCommand() throws {
        for answer in [CodexDeletion.unsupported, .lost] {
            try? FileManager.default.removeItem(atPath: fixture.home + "/.codex")
            let item = try oldConversations(1)[0]
            let server = hooked { _ in self.append(item.path) }
            server.fallback = answer
            let source = source([server])
            let result = source.perform(try codexRow(.olderThan30Days, source.discover(context())), context())
            XCTAssertTrue(tools.deletes.isEmpty)
            XCTAssertEqual(result.problems, [changed + "1"])
        }
    }

    /// Once the reduced Codex deleted the files, the complete one only finishes the records. It would also delete an
    /// agent that Cala has never seen.
    func testAnAgentCreatedWhileTheReducedCodexIsLostIsNotDeletedWithTheRecords() throws {
        let id = uuid(), late = uuid(), path = try dated(id, day: 1)
        let db = try index([(id, path, 45, false)])
        let codex = try reduced([id: path])
        codex.small.fallback = .lost
        codex.small.onDelete = { _ in
            try? FileManager.default.removeItem(atPath: path)
            do {
                try self.sql("INSERT INTO threads VALUES ('\(late)', 1, 0, '\(try self.dated(late, day: 2))'); "
                    + "INSERT INTO thread_spawn_edges VALUES ('\(id)', '\(late)')", db)
            } catch { XCTFail("\(error)") }
        }
        _ = codex.source.perform(try codexRow(.olderThan30Days, codex.source.discover(context())), context())
        XCTAssertEqual([codex.small.requests, codex.full.requests], [[id], []])
    }

    /// A Codex updated during the run can start a new index. The servers already open still use the previous one.
    func testACodexUpdatedDuringTheRunIsOpenedAgain() throws {
        let ids = [uuid(), uuid()]
        var paths = [String: String]()
        for (offset, id) in ids.enumerated() { paths[id] = try dated(id, day: 1, padding: offset == 0 ? 2000 : 0) }
        let db = try index(paths.map { ($0.key, $0.value, 45, false) })
        let codex = try reduced(paths)
        codex.small.onDelete = { _ in
            do { try FileManager.default.copyItem(atPath: db, toPath: self.fixture.home + "/.codex/state_6.sqlite") } catch { XCTFail("\(error)") }
        }
        let result = codex.source.perform(try codexRow(.olderThan30Days, codex.source.discover(context())), context())
        XCTAssertTrue(result.done, "\(result.problems)")
        XCTAssertEqual([codex.small.requests, codex.full.requests], [[ids[0]], [ids[1]]])
        XCTAssertEqual([codex.small.closed, codex.full.closed], [1, 2])
    }

    func testAServerReplacedByAnotherVersionStopsTheReducedOne() throws {
        let ids = (0..<3).map { _ in uuid() }
        var paths = [String: String]()
        for (offset, id) in ids.enumerated() { paths[id] = try dated(id, day: 1, padding: 2000 - offset * 900) }
        try index(paths.map { ($0.key, $0.value, 45, false) })
        let codex = try reduced(paths)
        codex.small.answers[ids[0]] = .refused(nil)
        codex.full.answers[ids[0]] = .lost
        codex.full.afterDelete = { _ in
            codex.full.version = "0.181.0"
            codex.full.answers = [:]
        }
        _ = codex.source.perform(try codexRow(.olderThan30Days, codex.source.discover(context())), context())
        XCTAssertEqual(codex.small.requests, [ids[0]])
        XCTAssertTrue(paths.filter { $0.key != ids[0] }.values.allSatisfy { !FileManager.default.fileExists(atPath: $0) })
    }

    func testAClaudeAgentThatChangesOrAppearsDuringTheCaptureKeepsTheConversation() throws {
        for appears in [false, true] {
            let id = uuid(), folder = ".claude/projects/project/" + id + "/subagents/"
            let path = try write(transcript(id), message(50))
            let agent = try write(folder + "agent-1.jsonl", message(50))
            for relative in [folder, String(folder.dropLast("subagents/".count))] {
                try fixture.date(relative, fixture.now.addingTimeInterval(-50 * day))
            }
            let selection = try row(.olderThan30Days, source.discover(context()))
            XCTAssertEqual(selection.paths.first, path)
            var ctx = context(), captures = 0
            ctx.liveUsage = {
                captures += 1
                if appears { _ = try? self.write(folder + "agent-2.jsonl", self.message(0), mtimeDays: 0) } else { self.append(agent) }
                return self.codexUsage(open: [])()
            }
            let result = source.perform(selection, ctx)
            XCTAssertEqual(captures, 1)
            XCTAssertFalse(result.done)
            XCTAssertTrue(FileManager.default.fileExists(atPath: path), "appears: \(appears)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: agent))
            try FileManager.default.removeItem(atPath: fixture.home + "/.claude/projects")
        }
    }

    // MARK: One protection each

    /// A subagent that Codex leaves behind when its parent goes, and what happens to it meanwhile.
    private func leftBehind(_ meanwhile: @escaping (_ child: String, _ path: String, _ db: String) throws -> Void) throws -> (requests: [String], kept: Bool, child: String) {
        try? FileManager.default.removeItem(atPath: fixture.home + "/.codex")
        let parent = uuid(), child = uuid()
        let paths = [parent: try dated(parent, day: 1), child: try dated(child, day: 1)]
        let db = try index(paths.map { ($0.key, $0.value, 45, false) })
        try sql("ALTER TABLE threads ADD COLUMN source TEXT; UPDATE threads SET source="
                + "'{\"subagent\":{\"thread_spawn\":{\"parent_thread_id\":\"\(parent)\"}}}' WHERE id='\(child)'", db)
        let server = hooked { id in
            guard id == parent else { return }
            do { try meanwhile(child, paths[child]!, db) } catch { XCTFail("\(error)") }
        }
        server.paths = paths
        let source = source([server])
        let selection = try codexRow(.olderThan30Days, source.discover(context()))
        XCTAssertEqual(selection.conversationItems?.count, 1)
        var ctx = context()
        ctx.liveUsage = codexUsage(open: [])
        _ = source.perform(selection, ctx)
        XCTAssertEqual(server.requests.first, parent)
        return (Array(server.requests.dropFirst()), FileManager.default.fileExists(atPath: paths[child]!), child)
    }

    func testASubagentLeftBehindIsDeletedNext() throws {
        let result = try leftBehind { _, _, _ in }
        XCTAssertEqual(result.requests, [result.child])
        XCTAssertFalse(result.kept)
    }

    /// Only the index knows about these changes.
    func testASubagentLeftBehindWithNewActivityOrAgentsInTheIndexIsKept() throws {
        let active = try leftBehind { child, _, db in try self.sql("UPDATE threads SET updated_at=updated_at+1 WHERE id='\(child)'", db) }
        XCTAssertEqual(active.requests, [])
        XCTAssertTrue(active.kept)
        let late = uuid()
        let parent = try leftBehind { child, _, db in
            try self.sql("INSERT INTO threads VALUES ('\(late)', 1, 0, '\(try self.dated(late, day: 2))', NULL); "
                + "INSERT INTO thread_spawn_edges VALUES ('\(child)', '\(late)')", db)
        }
        XCTAssertEqual(parent.requests, [])
        XCTAssertTrue(parent.kept)
    }

    /// Only its writer lock or its file tells about these.
    func testASubagentLeftBehindWithAWriterOrNewTextIsKept() throws {
        let locked = try leftBehind { child, _, _ in _ = try self.write(".codex/thread-writer-locks/\(child).lock", "") }
        XCTAssertEqual(locked.requests, [])
        XCTAssertTrue(locked.kept)
        let written = try leftBehind { _, path, _ in self.append(path) }
        XCTAssertEqual(written.requests, [])
        XCTAssertTrue(written.kept)
    }

    /// The copy is the last thing in the file, so its date is the file's, even when the message before it is hours older.
    func testACopyWithoutDateAtTheEndHasTheDateOfTheFile() throws {
        let blob = "{\"type\":\"api-request-blob\",\"message\":{\"role\":\"user\"}}\n"
        try write(transcript(uuid()), message(30.4) + blob, mtimeDays: 29.6)
        XCTAssertEqual(try row(.olderThan30Days, source.discover(context())).paths, [])
    }

    // MARK: The temporary home

    func testAnIndexThatCodexHasNotFinishedIsLeftToTheCompleteCodex() throws {
        for change in ["UPDATE backfill_state SET status='pending'", "UPDATE backfill_state SET status='running'", "DELETE FROM backfill_state", "DROP TABLE backfill_state"] {
            try? FileManager.default.removeItem(atPath: fixture.home + "/.codex")
            let id = uuid(), path = try dated(id, day: 1)
            try sql(change, try index([(id, path, 45, false)]))
            let codex = try reduced([id: path])
            XCTAssertTrue(codex.source.perform(try codexRow(.olderThan30Days, codex.source.discover(context())), context()).done)
            XCTAssertEqual(codex.homes(), [], change)
            XCTAssertEqual(codex.full.requests, [id])
        }
    }

    func testOnlyHomesLeftByACalaThatEndedAreRemoved() throws {
        let files = FileManager.default
        let kept = try write("target/sessions/rollout.jsonl", "keep"), target = fixture.home + "/target"
        var made = [String]()
        defer { for path in made { unlink(path); try? files.removeItem(atPath: path) } }
        func folder(home: Bool = true) throws -> String {
            let path = try XCTUnwrap(ToolProcess.makeWorkingDirectory())
            made.append(path)
            if home {
                for (name, to) in [("thread-writer-locks", target), ("sessions", target + "/sessions"), ("config.toml", kept)] {
                    XCTAssertEqual(symlink(to, path + "/" + name), 0)
                }
                try files.createDirectory(atPath: path + "/.tmp/deep", withIntermediateDirectories: true)
                XCTAssertEqual(symlink(target, path + "/.tmp/deep/link"), 0)
            }
            return path
        }
        let stale = try folder(), inUse = try folder(), other = try folder(home: false)
        let renamed = (stale as NSString).deletingLastPathComponent + "/other-" + uuid()
        made.append(renamed)
        try files.moveItem(atPath: try folder(), toPath: renamed)
        // A link with one of our names, to a folder that looks like one of our homes.
        let real = fixture.home + "/real", link = try folder(home: false)
        try files.createDirectory(atPath: real, withIntermediateDirectories: true)
        XCTAssertEqual(symlink(target, real + "/thread-writer-locks"), 0)
        XCTAssertEqual(rmdir(link), 0)
        XCTAssertEqual(symlink(real, link), 0)
        let live = open(inUse, O_RDONLY | O_DIRECTORY)
        defer { close(live) }
        XCTAssertEqual(flock(live, LOCK_EX | LOCK_NB), 0)

        let id = uuid(), path = try dated(id, day: 1)
        try index([(id, path, 45, false)])
        let codex = try reduced([id: path])
        var own: Int32 = 0
        codex.small.onDelete = { _ in
            let fd = open(codex.homes()[0], O_RDONLY | O_DIRECTORY)
            own = flock(fd, LOCK_EX | LOCK_NB) == 0 ? 0 : errno
            close(fd)
        }
        XCTAssertTrue(codex.source.perform(try codexRow(.olderThan30Days, codex.source.discover(context())), context()).done)
        XCTAssertEqual(own, EWOULDBLOCK, "Its own home says that it is in use")
        XCTAssertFalse(files.fileExists(atPath: stale))
        for path in [inUse, other, renamed, link, real] { XCTAssertTrue(files.fileExists(atPath: path), path) }
        XCTAssertEqual(try String(contentsOfFile: kept, encoding: .utf8), "keep")
    }

    func testReducedServerStartsWithoutBackgroundWork() throws {
        let home = fixture.home
        try write("codex", "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$CODEX_HOME/arguments\"\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home + "/codex")
        XCTAssertNil(CodexAppServer.openReduced(home + "/codex", ["CODEX_HOME": home], home) { false })
        let options = try String(contentsOfFile: home + "/arguments", encoding: .utf8).split(separator: "\n").filter { $0.hasPrefix("features.") }
        XCTAssertEqual(options, ["features.local_thread_store_compression=false", "features.background_paginated_rollout_migration=false",
                                 "features.plugins=false"])
    }

    /// The JSON-lines client against a small real process.
    func testAppServerClient() throws {
        let home = fixture.home, script = home + "/codex"
        try write("codex", #"""
            #!/bin/sh
            while read -r line; do
              id=$(printf '%s' "$line" | /usr/bin/sed -n 's/.*"id":\([0-9]*\).*/\1/p')
              case "$line" in
                *'"initialize"'*) echo '{"method":"note","params":{}}'; echo "{\"id\":$id,\"result\":{\"codexHome\":\"$CODEX_HOME\",\"userAgent\":\"cala/0.180.0 (Mac OS 27.2.0; arm64)\"}}";;
                *gone*) echo "{\"id\":$id,\"result\":{}}";;
                *busy*) echo "{\"id\":$id,\"error\":{\"code\":-32600,\"message\":\"thread already has an active writer\"}}";;
                *old*) echo "{\"id\":$id,\"error\":{\"code\":-32600,\"message\":\"Invalid request: unknown variant `thread/delete`\"}}";;
                *crash*) exit 3;;
              esac
            done
            """#.replacingOccurrences(of: "`", with: "'"))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script)
        let environment = ["CODEX_HOME": home]
        XCTAssertNil(CodexAppServer(script, environment, codexHome: "/usr", isCancelled: { false }), "Another Codex folder")
        XCTAssertNil(CodexAppServer("/usr/bin/true", environment, codexHome: home, isCancelled: { false }))
        XCTAssertNil(CodexAppServer(home + "/missing", environment, codexHome: home, isCancelled: { false }))
        let server = try XCTUnwrap(CodexAppServer(script, environment, codexHome: home, timeout: 5, isCancelled: { false }))
        XCTAssertEqual(server.version, "0.180.0")
        XCTAssertEqual(server.delete("gone", isCancelled: { false }), .deleted)
        XCTAssertEqual(server.delete("busy", isCancelled: { false }), .inUse)
        XCTAssertEqual(server.delete("old", isCancelled: { false }), .unsupported)
        XCTAssertEqual(server.delete("gone", isCancelled: { false }), .deleted)
        XCTAssertEqual(server.delete("crash", isCancelled: { false }), .lost)
        server.close()
        XCTAssertEqual(server.delete("gone", isCancelled: { false }), .lost)
    }
}
