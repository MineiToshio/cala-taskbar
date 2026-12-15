import Darwin
import XCTest
@testable import Cala

final class WorktreeScanPhaseCTests: XCTestCase {
    override func tearDown() {
        WTSandbox.cleanupAll()
        super.tearDown()
    }

    private func scan(_ sandbox: WTSandbox) throws -> [WorktreeRow] {
        let fixture = try CleanupShardFixture()
        defer { try? fixture.remove() }
        let projects = [DiscoveredProject(repoRoot: sandbox.repo, origins: [.userFolders])]
        var context = fixture.context(projects: projects)
        context.loadConfiguredProjects = { projects }
        return CleanupModel.scanRepos(context, engine: CleanupEngine(sources: [WorktreeMeasurementSource()]),
            logURL: URL(fileURLWithPath: sandbox.base + "/log"), readOnly: true).rows
    }

    func testOneStatusPerCopyAcrossConfiguredAndHistoryAndSize() throws {
        let sandbox = try WTSandbox()
        for name in ["one", "two", "three"] {
            let path = sandbox.base + "/" + name
            try sandbox.addWorktree(path, branch: name)
            try sandbox.write("node_modules/package/file", "ignored", in: path)
        }
        // Count actual Git invocations, including any started by enrichment workers.
        let trace = sandbox.base + "/trace"
        let previous = getenv("GIT_TRACE2_EVENT").map { String(cString: $0) }
        setenv("GIT_TRACE2_EVENT", trace, 1)
        defer {
            if let previous { setenv("GIT_TRACE2_EVENT", previous, 1) }
            else { unsetenv("GIT_TRACE2_EVENT") }
        }
        let rows = try scan(sandbox)
        XCTAssertEqual(rows.count, 3)
        XCTAssertTrue(rows.allSatisfy { $0.node.ignoredFiles == 1 && $0.deleteBytes != nil })
        let events = try Data(contentsOf: URL(fileURLWithPath: trace)).split(separator: 10).compactMap {
            try JSONSerialization.jsonObject(with: $0) as? [String: Any]
        }
        let commands = events.filter { $0["event"] as? String == "cmd_name" }.compactMap { $0["name"] as? String }
        XCTAssertEqual(commands.filter { $0 == "status" }.count, rows.count)
        XCTAssertFalse(commands.contains("hash-object"))
    }

    func testIgnoredContentsHashedAtConfirmationAndSameSizeEditRefused() throws {
        let sandbox = try WTSandbox(), path = sandbox.repo + "/.claude/worktrees/task"
        try sandbox.addWorktree(path, branch: "task")
        let file = "node_modules/package/patch"
        try sandbox.write(file, "draft", in: path)
        let row = try XCTUnwrap(scan(sandbox).first)
        XCTAssertNil(row.ignoredDigests)
        XCTAssertEqual(row.node.pinnedInventory?.aggregateCount, 1)
        XCTAssertNotNil(row.snapshotWarning)
        XCTAssertFalse(row.preselectedForCleanup(now: .distantFuture))
        let approved = try XCTUnwrap(row.confirmedInventory(isCancelled: { false }))
        XCTAssertEqual(approved.ignoredDigests?[Data(file.utf8)]?.count, 32)
        let date = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: path + "/" + file)[.modificationDate] as? Date)
        try sandbox.write(file, "saved", in: path)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path + "/" + file)
        XCTAssertNil(row.confirmedInventory(isCancelled: { false }))
        for candidate in [row, approved] {
            let outcome = WorktreeRemoval.run(.init(deletions: [candidate]), busy: { [] }, finishedOnly: true)
            XCTAssertTrue(outcome.removed.isEmpty)
            XCTAssertFalse(outcome.problems.isEmpty)
            XCTAssertEqual(WTCases.text(path + "/" + file), "saved")
            XCTAssertTrue(WTCases.calaRefs(sandbox).isEmpty)
        }
    }

    func testIgnoredTreeChecksNestedGitAndDoesNotFollowLinks() throws {
        let sandbox = try WTSandbox(), path = sandbox.base + "/task"
        try sandbox.addWorktree(path, branch: "task")
        try sandbox.write("node_modules/package/file", "local", in: path)
        try FileManager.default.createSymbolicLink(atPath: path + "/node_modules/alias", withDestinationPath: sandbox.repo)
        let row = try XCTUnwrap(scan(sandbox).first)
        XCTAssertEqual(row.node.ignoredFiles, 2)
        XCTAssertEqual(row.confirmedInventory(isCancelled: { false })?.ignoredDigests?.count, 1)
        try sandbox.write("node_modules/package/.git", "foreign", in: path)
        let failed = try XCTUnwrap(scan(sandbox).first)
        XCTAssertTrue(failed.canSelectForCleanup)
        XCTAssertNil(failed.confirmedInventory(isCancelled: { false }))
        try FileManager.default.removeItem(atPath: path + "/node_modules/package/.git")
        XCTAssertNil(failed.confirmedInventory(isCancelled: { false }))
        XCTAssertNotNil(failed.retryInventory(isCancelled: { false }))
    }

    func testFullScanBudgetWithLargeIgnoredTrees() throws {
        let sandbox = try WTSandbox()
        for name in ["one", "two"] {
            let path = sandbox.base + "/" + name
            try sandbox.addWorktree(path, branch: name)
            for package in 0..<100 {
                let dir = path + "/node_modules/p-\(package)"
                try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                for index in 0..<200 {
                    try Data([42]).write(to: URL(fileURLWithPath: dir + "/file-\(index)"))
                }
            }
        }
        let start = ProcessInfo.processInfo.systemUptime
        let rows = try scan(sandbox)
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        print(String(format: "Full worktree scan, 40000 ignored files: %.3f s", elapsed))
        XCTAssertLessThan(elapsed, 15)
        XCTAssertEqual(rows.count, 2)
        for row in rows {
            XCTAssertEqual(row.node.pinnedInventory?.aggregateCount, 1)
            XCTAssertEqual(row.node.ignoredFiles, 20_000)
            XCTAssertNotNil(row.snapshotWarning)
            XCTAssertGreaterThan(try XCTUnwrap(row.deleteBytes), 0)
            XCTAssertFalse(row.checkingState || row.measuringSize)
        }
    }
}
