import Darwin
import SQLite3
import XCTest
@testable import Cala

final class AgentHistorySourceTests: XCTestCase {
    private var fixture: CleanupShardFixture!
    private let source = AgentHistorySource()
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
                return ToolProcess.live.run(command, environment: environment, cwd: cwd, isCancelled: isCancelled)
            }
            XCTAssertEqual(command.executable, "/fake/codex")
            homes.append(environment["CODEX_HOME"])
            let help = command.arguments == ["delete", "--help"]
            if !help {
                XCTAssertEqual(Array(command.arguments.prefix(2)), ["delete", "--force"])
                XCTAssertNotNil(UUID(uuidString: command.arguments.last ?? ""))
            }
            return .init(status: 0, stdout: help && supportsDelete ? "Usage: codex delete [OPTIONS] <SESSION>\n --force" : "",
                         stderr: "", timedOut: false, launchFailed: false)
        }

        var deletes: [ToolCommand] { calls.filter { $0.arguments.starts(with: ["delete", "--force"]) } }
    }

    private func context(runningApps: [RunningAppInfo] = [], busy: @escaping () -> [String]? = { [] },
                         variables: [String: String] = [:]) -> CleanupContext {
        .init(home: fixture.home, environment: .init(path: [], variables: variables), tools: tools, runner: tools,
              runningApps: runningApps, ownBundleID: nil, busyPaths: busy, projects: [], now: fixture.now,
              isCancelled: { false }, sameVolumeAsHome: { CleanupFS.sameVolumeAsHome($0, home: self.fixture.home) })
    }

    private func row(_ filter: AgentConversationFilter, _ rows: [CleanupRow]) throws -> CleanupRow {
        try XCTUnwrap(rows.first { $0.conversationFilter == filter })
    }

    private func stamp(_ days: Double) -> String {
        ISO8601DateFormatter().string(from: fixture.now.addingTimeInterval(-days * day))
    }

    private func message(_ days: Double, extra: String = "") -> String {
        "{\"type\":\"user\",\"timestamp\":\"\(stamp(days))\",\"content\":\"\(extra)\"}\n"
    }

    private func uuid() -> String { UUID().uuidString.lowercased() }
    private func transcript(_ id: String) -> String { ".claude/projects/project/" + id + ".jsonl" }
    private func archived(_ id: String, value: Bool) throws {
        try fixture.json(["cliSessionId": id, "isArchived": value, "lastActivityAt": fixture.now.timeIntervalSince1970 * 1000],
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
        XCTAssertEqual(rows.compactMap(\.conversationFilter), AgentConversationFilter.allCases)
        XCTAssertFalse(rows.contains(where: \.isRecommended))
        let oldRow = try row(.olderThan30Days, rows)
        XCTAssertEqual(Set(oldRow.paths), [oldPath, folder])
        XCTAssertEqual(Set(try row(.olderThan7Days, rows).paths), [oldPath, folder, weekPath])
        XCTAssertEqual(Set(try row(.archivedOnly, rows).paths), [oldPath, folder])
        XCTAssertEqual(Set(try row(.allExceptOpen, rows).paths), [oldPath, folder, weekPath, recentPath])
        let expected = try [oldPath, folder, folder + "/subagents", companion].map(allocated).reduce(0, +)
        XCTAssertEqual(source.measure(oldRow, context())?.bytes, expected)
        XCTAssertEqual(oldRow.conversationTrashBytes, expected)
        XCTAssertEqual(oldRow.conversationPermanentBytes, 0)
        let model = CleanupModel()
        model.rows = rows
        XCTAssertTrue(model.selectedRows.isEmpty)
        model.checkConversation(true)
        XCTAssertEqual(model.selectedRows, [oldRow])
        model.chooseConversation(.olderThan7Days)
        XCTAssertEqual(model.selectedRows, [try row(.olderThan7Days, rows)])
        XCTAssertEqual(model.summary.trashed, expected + (try allocated(weekPath)))
        model.chooseConversation(.archivedOnly)
        XCTAssertEqual(model.summary.trashed, expected)
        model.chooseConversation(.allExceptOpen)
        XCTAssertEqual(model.summary.trashed, expected + (try allocated(weekPath)) + (try allocated(recentPath)))
        let result = source.perform(oldRow, context())
        XCTAssertTrue(result.done)
        XCTAssertEqual(result.trashedBytes, expected)
        XCTAssertEqual(result.freedBytes, 0)
        for name in [old, old + ".jsonl", old + "/subagents/agent-1.jsonl"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.home + "/.Trash/" + name))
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

    func testCodexReadsStateReadOnlyAndOnlyRunsVerifiedDeleteForTheApprovedUUID() throws {
        let indexed = uuid(), ordinary = uuid(), claude = uuid(), open = uuid()
        let indexPath = try write(".codex/sessions/2029/01/01/rollout-" + indexed + ".jsonl", message(2))
        let oldPath = try write(".codex/sessions/2029/01/01/rollout-" + ordinary + ".jsonl", message(12))
        try write(".codex/sessions/rollout-" + open + ".jsonl", message(80))
        try write(".codex/thread-writer-locks/" + open + ".lock", "")
        let claudePath = try write(transcript(claude), message(40))
        let dbPath = fixture.home + "/.codex/state_5.sqlite"
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbPath, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let epoch = Int(fixture.now.addingTimeInterval(-45 * day).timeIntervalSince1970)
        let sql = """
        CREATE TABLE threads(id TEXT PRIMARY KEY, updated_at INTEGER, archived INTEGER, rollout_path TEXT);
        INSERT INTO threads VALUES ('\(indexed)', \(epoch), 1, '\(indexPath)');
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        let original = try Data(contentsOf: URL(fileURLWithPath: dbPath))
        let rows = source.discover(context())
        let mixed = try row(.olderThan30Days, rows)
        XCTAssertEqual(Set(mixed.paths), [indexPath, claudePath])
        XCTAssertEqual(mixed.conversationPermanentBytes, try allocated(indexPath))
        XCTAssertEqual(mixed.conversationTrashBytes, try allocated(claudePath))
        XCTAssertEqual(Set(try row(.olderThan7Days, rows).paths), [indexPath, oldPath, claudePath])
        let selection = try row(.archivedOnly, rows)
        XCTAssertEqual(selection.paths, [indexPath])
        XCTAssertTrue(tools.deletes.isEmpty)
        XCTAssertTrue(source.perform(selection, context()).done)
        XCTAssertEqual(tools.deletes.map(\.arguments), [["delete", "--force", indexed]])
        XCTAssertTrue(tools.homes.allSatisfy { $0 == fixture.home + "/.codex" })
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dbPath)), original)
        XCTAssertTrue(FileManager.default.fileExists(atPath: indexPath))
        XCTAssertEqual(sqlite3_exec(db, "UPDATE threads SET updated_at=updated_at+60", nil, nil, nil), SQLITE_OK)
        XCTAssertFalse(source.perform(selection, context()).done)
        XCTAssertEqual(tools.deletes.count, 1)
    }

    func testCompressedRolloutUsesLastDecodedTimestampAndCompressedAllocatedSize() throws {
        let id = uuid()
        let file = ".codex/archived_sessions/rollout-" + id + ".jsonl.zst"
        let body = Data((message(85) + message(10)).utf8)
        let header = body.count << 3 | 1
        var frame = Data([0x28, 0xb5, 0x2f, 0xfd, 0, 0x38, UInt8(truncatingIfNeeded: header), UInt8(header >> 8), 0])
        frame.append(body)
        try fixture.write(frame, at: file)
        try fixture.date(file, fixture.now.addingTimeInterval(-50 * day))
        let rows = source.discover(context())
        let path = fixture.home + "/" + file
        XCTAssertTrue(try row(.olderThan30Days, rows).paths.isEmpty)
        XCTAssertEqual(try row(.olderThan7Days, rows).paths, [path])
        XCTAssertEqual(try row(.archivedOnly, rows).conversationPermanentBytes, try allocated(path))
        let selection = try row(.allExceptOpen, rows)
        try write(".codex/thread-writer-locks/" + id + ".lock", "")
        XCTAssertFalse(source.perform(selection, context()).done)
        XCTAssertTrue(tools.deletes.isEmpty)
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

    func testRecentCodexThreadInRunningAppAndDuplicateUUIDAreExcluded() throws {
        let recent = uuid(), duplicated = uuid(), unique = uuid()
        try write(".codex/sessions/rollout-" + recent + ".jsonl", message(0.5))
        try write(".codex/sessions/rollout-" + duplicated + ".jsonl", message(60))
        try write(".codex/archived_sessions/rollout-" + duplicated + ".jsonl", message(60))
        let kept = try write(".codex/sessions/rollout-" + unique + ".jsonl", message(60))
        let app = RunningAppInfo(bundleID: "com.openai.codex", name: "Codex", executableName: "Codex")
        XCTAssertEqual(try row(.allExceptOpen, source.discover(context(runningApps: [app]))).paths, [kept])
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
        XCTAssertEqual(rows.compactMap(\.conversationFilter), AgentConversationFilter.allCases)
        XCTAssertTrue(rows.allSatisfy { $0.isSelectable && $0.operation != .none })
    }

    func testMissingOrUnsupportedCodexIsNeverOffered() throws {
        let path = try write(".codex/sessions/rollout-" + uuid() + ".jsonl", message(60))
        tools.available = false
        XCTAssertTrue(source.discover(context()).allSatisfy { $0.paths.isEmpty && !$0.isSelectable })
        XCTAssertTrue(tools.calls.isEmpty)
        tools.available = true
        tools.supportsDelete = false
        XCTAssertTrue(source.discover(context()).allSatisfy { $0.paths.isEmpty })
        tools.supportsDelete = true
        let approved = try row(.olderThan30Days, source.discover(context()))
        XCTAssertEqual(approved.paths, [path])
        tools.available = false
        XCTAssertFalse(source.perform(approved, context()).done)
        XCTAssertTrue(tools.deletes.isEmpty)
    }

    func testConfiguredStoresReplaceDefaultsAndAreNeverPreselected() throws {
        let claude = try write("custom-claude/projects/repo/" + uuid() + ".jsonl", message(60))
        let codex = try write("custom-codex/sessions/rollout-" + uuid() + ".jsonl", message(60))
        try write(transcript(uuid()), message(60))
        try write(".codex/sessions/rollout-" + uuid() + ".jsonl", message(60))
        let ctx = context(variables: ["CLAUDE_CONFIG_DIR": "~/custom-claude", "CODEX_HOME": "~/custom-codex"])
        let rows = source.discover(ctx)
        let offer = try row(.olderThan30Days, rows)
        XCTAssertEqual(Set(offer.paths), [claude, codex])
        XCTAssertFalse(rows.contains(where: \.isRecommended))
        XCTAssertTrue(tools.homes.allSatisfy { $0 == fixture.home + "/custom-codex" })
        XCTAssertTrue(tools.deletes.isEmpty)
    }
}
