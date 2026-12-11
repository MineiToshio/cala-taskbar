import XCTest
@testable import Cala

final class AgentHistorySourceTests: XCTestCase {
    private var fixture: CleanupShardFixture!

    override func setUpWithError() throws {
        fixture = try CleanupShardFixture()
    }

    override func tearDownWithError() throws {
        try fixture.remove()
    }

    func testEditingNestedCompanionKeepsTheWholeConversationAtExecution() throws {
        let prefix = ".claude/projects/project/session"
        let old = -CleanupLimits.oldConversations - 10
        _ = try transcript(prefix, age: old)
        _ = try transcript(prefix + "/subagents/work", age: old)
        for dir in [prefix + "/subagents", prefix] { try fixture.date(dir, fixture.now.addingTimeInterval(old)) }
        let source = AgentHistorySource(trash: { _, _ in XCTFail("Active group was moved"); return [] })
        let ctx = fixture.context()
        let row = try XCTUnwrap(source.oldConversationsAction(ctx))
        try fixture.date(prefix + "/subagents/work.jsonl", fixture.now)
        XCTAssertNil(source.oldConversationsAction(ctx))
        XCTAssertFalse(source.perform(row, ctx).done)
    }

    func testOldConversationsOnlyOlderThan180dAndNotBusy() throws {
        let cut = -CleanupLimits.oldConversations
        let old = try transcript(".claude/projects/project/old", age: cut - 1)
        let companion = try fixture.directory(".claude/projects/project/old")
        let closed = try transcript(".codex/sessions/2030/02/20/closed", age: cut - 1)
        let archived = try transcript(".codex/archived_sessions/archive", age: cut - 1)
        let busyTranscript = try transcript(".codex/sessions/2030/02/20/open", age: cut - 1)
        _ = try transcript(".claude/projects/project/running", age: cut - 1)
        let busyFolder = try fixture.directory(".claude/projects/project/running")
        _ = try transcript(".claude/projects/project/boundary", age: cut)
        _ = try transcript(".claude/projects/project/recent", age: cut + 1)
        _ = try transcript(".claude/projects/project/old/subagents/nested-agent", age: cut - 1)
        _ = try transcript("Library/Application Support/Independent Editor/User/workspaceStorage/editor", age: cut - 1)
        var moved: [String] = []
        let source = AgentHistorySource(trash: { paths, _ in
            moved += paths
            return []
        })
        let ctx = fixture.context(busy: { [busyFolder + "/open", busyTranscript] })
        let row = try XCTUnwrap(source.oldConversationsAction(ctx))
        guard case let .moveToTrash(paths) = row.operation else { return XCTFail("Expected an explicit Trash action") }
        XCTAssertEqual(Set(paths), [old, companion, closed, archived])
        XCTAssertFalse(row.isRecommended)
        XCTAssertTrue(source.perform(row, ctx).done)
        XCTAssertEqual(Set(moved), Set(paths))
    }

    func testCompanionWithUnverifiableTreeKeepsTranscriptAtOriginalPath() throws {
        let name = ".claude/projects/project/old"
        let age = -CleanupLimits.oldConversations - 10
        let transcript = try transcript(name, age: age)
        let folder = try fixture.directory(name)
        try fixture.date(name, fixture.now.addingTimeInterval(age))
        let source = AgentHistorySource(), ctx = fixture.context()
        let row = try XCTUnwrap(source.oldConversationsAction(ctx))
        try fixture.write(Data("gitdir: elsewhere".utf8), at: name + "/.git")
        try fixture.date(name + "/.git", fixture.now.addingTimeInterval(age))
        try fixture.date(name, fixture.now.addingTimeInterval(age))
        XCTAssertFalse(source.perform(row, ctx).done)
        for path in [transcript, folder] { XCTAssertTrue(FileManager.default.fileExists(atPath: path)) }
    }

    func testHistoryNeverRecommended() throws {
        let claude = try fixture.directory("custom-claude/projects")
        let codex = try fixture.directory("custom-codex/sessions")
        let archive = try fixture.directory("custom-codex/archived_sessions")
        let workspaces = try fixture.directory("Library/Application Support/Independent Editor/User/workspaceStorage")
        let global = try fixture.directory("Library/Application Support/Independent Editor/User/globalStorage")
        _ = try transcript("custom-claude/projects/project/old", age: -CleanupLimits.oldConversations - 1)
        let source = AgentHistorySource(trash: { _, _ in
            XCTFail("Informational rows must not move anything")
            return []
        })
        let ctx = fixture.context(environment: ["CLAUDE_CONFIG_DIR": "~/custom-claude", "CODEX_HOME": "~/custom-codex"])
        let rows = source.discover(ctx)
        XCTAssertEqual(rows.map(\.measureRoots), [[claude], [codex, archive], [workspaces, global]])
        for row in rows {
            XCTAssertEqual(row.safety, .showOnly)
            XCTAssertEqual(row.operation, .none)
            XCTAssertFalse(row.isRecommended)
            XCTAssertFalse(row.isSelectable)
            XCTAssertFalse(source.perform(row, ctx).done)
        }
        XCTAssertNotNil(source.oldConversationsAction(ctx))
    }

    func testPerformRechecksConversationsAndIgnoresNewlyEligiblePaths() throws {
        let cut = -CleanupLimits.oldConversations
        let selected = try transcript(".claude/projects/project/selected", age: cut - 1)
        let stays = try transcript(".claude/projects/project/stays", age: cut - 1)
        let newlyOld = try transcript(".claude/projects/project/newly-old", age: cut + 1)
        var moved: [String] = []
        let source = AgentHistorySource(trash: { paths, _ in
            moved += paths
            return []
        })
        let row = try XCTUnwrap(source.oldConversationsAction(fixture.context()))
        try fixture.date(".claude/projects/project/newly-old.jsonl", fixture.now.addingTimeInterval(cut - 1))
        let ctx = fixture.context(busy: { [selected] })
        let result = source.perform(row, ctx)
        XCTAssertFalse(result.done)
        XCTAssertEqual(moved, [stays])
        XCTAssertFalse(moved.contains(newlyOld))
    }

    func testUnknownBusyStatusOrCompanionChangesRefuseAction() throws {
        let transcript = try transcript(".claude/projects/project/old", age: -CleanupLimits.oldConversations - 1)
        let source = AgentHistorySource(trash: { _, _ in
            XCTFail("No complete conversation was approved")
            return []
        })
        let row = try XCTUnwrap(source.oldConversationsAction(fixture.context()))
        XCTAssertEqual(row.paths, [transcript])
        let unknown = fixture.context(busy: { nil })
        XCTAssertNil(source.oldConversationsAction(unknown))
        XCTAssertFalse(source.perform(row, unknown).done)
        _ = try fixture.directory(".claude/projects/project/old")
        XCTAssertFalse(source.perform(row, fixture.context()).done)
    }

    func testNewlyBusyCompanionAbortsEntireTrashOperation() throws {
        let name = ".claude/projects/project/old"
        let old = -CleanupLimits.oldConversations - 1
        let transcript = try transcript(name, age: old)
        let nested = try self.transcript(name + "/subagents/session", age: old)
        for dir in [name, name + "/subagents"] { try fixture.date(dir, fixture.now.addingTimeInterval(old)) }
        let source = AgentHistorySource()
        let row = try XCTUnwrap(source.oldConversationsAction(fixture.context()))
        var reads = 0
        let ctx = fixture.context(busy: {
            reads += 1
            return reads == 1 ? [] : [nested]
        })
        XCTAssertFalse(source.perform(row, ctx).done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: transcript))
        XCTAssertTrue(FileManager.default.fileExists(atPath: nested))
    }

    private func transcript(_ relative: String, age: TimeInterval) throws -> String {
        let file = relative + ".jsonl"
        try fixture.write(Data("{}\n".utf8), at: file)
        try fixture.date(file, fixture.now.addingTimeInterval(age))
        return fixture.home + "/" + file
    }
}
