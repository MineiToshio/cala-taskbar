import Darwin
import XCTest
@testable import Cala

final class ReviewFReproTests: XCTestCase {
    override func tearDown() {
        WTSandbox.cleanupAll()
        super.tearDown()
    }

    private func scan(_ sb: WTSandbox, live: Bool = false) throws -> WorktreeRow {
        let f = try CleanupShardFixture()
        defer { try? f.remove() }
        var context = f.context(projects: [.init(repoRoot: sb.repo, origins: [.userFolders])])
        if !live { context.scanUsage = CleanupLookup { WTSandbox.idleUsage } }
        let result = CleanupModel.scanRepos(context, engine: CleanupEngine(sources: [WorktreeMeasurementSource()]),
            logURL: URL(fileURLWithPath: sb.base + "/log"), readOnly: true, liveProcesses: true)
        let row = try XCTUnwrap(result.rows.first)
        XCTAssertNotNil(row.node.pinnedInventory)
        return row
    }

    private func remove(_ row: WorktreeRow, in sb: WTSandbox) -> WorktreeRemoval.Outcome {
        WorktreeRemoval.runLive(.init(deletions: [row]), captureUsage: { WTSandbox.idleUsage }, allowTermination: false,
                                recoveryLog: URL(fileURLWithPath: sb.base + "/log"))
    }

    private func assertKept(_ row: WorktreeRow, in sb: WTSandbox) {
        let outcome = remove(row, in: sb)
        XCTAssertTrue(outcome.removed.isEmpty)
        XCTAssertEqual(outcome.deletedBytes[row.id], 0)
        XCTAssertTrue(outcome.problems.joined().contains(tx("The files changed. Scan again.",
                                                           "Los archivos cambiaron. Vuelve a analizar.")), outcome.problems.joined())
        XCTAssertTrue(wtExists(row.id + "/.git"))
    }

    private func append(_ rule: String, to path: String) throws {
        let file = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        defer { file.closeFile() }
        try file.seekToEnd()
        try file.write(contentsOf: Data((rule + "\n").utf8))
    }

    func testExcludeChangedAfterScanDeletesUnbackedUntracked() throws {
        let sb = try WTSandbox(), wt = sb.base + "/topic"
        try sb.addWorktree(wt, branch: "topic")
        try sb.write("notes.txt", "UNIQUE-NOTES-CONTENT-123\n", in: wt)
        let row = try scan(sb)
        XCTAssertTrue(row.node.untrackedPaths.contains(Data("notes.txt".utf8)))
        try append("notes.txt", to: sb.repo + "/.git/info/exclude")
        assertKept(row, in: sb)
        XCTAssertEqual(WTCases.text(wt + "/notes.txt"), "UNIQUE-NOTES-CONTENT-123\n")
    }

    func testInPlaceGitignoreAppendAfterScan() throws {
        let sb = try WTSandbox(), wt = sb.base + "/topic"
        try sb.addWorktree(wt, branch: "topic")
        try sb.write("draft.md", "UNIQUE-DRAFT-456\n", in: wt)
        let row = try scan(sb)
        XCTAssertTrue(row.node.untrackedPaths.contains(Data("draft.md".utf8)))
        try append("draft.md", to: wt + "/.gitignore")
        assertKept(row, in: sb)
        XCTAssertEqual(WTCases.text(wt + "/draft.md"), "UNIQUE-DRAFT-456\n")
    }

    func testNewOversizedFileKeepsWorktree() throws {
        let sb = try WTSandbox(), wt = sb.base + "/topic"
        try sb.addWorktree(wt, branch: "topic")
        try sb.write("draft", "small", in: wt)
        let row = try scan(sb)
        XCTAssertTrue(row.node.omittedFiles.isEmpty)
        XCTAssertEqual(truncate(wt + "/draft", CleanupLimits.snapshotMaxFile + 1), 0)
        assertKept(row, in: sb)
        XCTAssertTrue(wtExists(wt + "/draft"))
    }

    func testReportNamesOnlyFilesStillOmitted() throws {
        let sb = try WTSandbox(), wt = sb.base + "/topic"
        try sb.addWorktree(wt, branch: "topic")
        for path in ["smaller", "large"] {
            try sb.write(path, "draft", in: wt)
            XCTAssertEqual(truncate(wt + "/" + path, CleanupLimits.snapshotMaxFile + 1), 0)
        }
        let row = try scan(sb)
        XCTAssertEqual(row.node.omittedFiles, ["smaller", "large"])
        XCTAssertEqual(truncate(wt + "/smaller", 5), 0)
        let result = remove(row, in: sb)
        XCTAssertEqual(result.removed, [wt], result.problems.joined())
        XCTAssertTrue(result.problems.contains { $0.hasSuffix(": large") })
        XCTAssertFalse(result.problems.joined().contains("smaller"))
        let ref = try XCTUnwrap(WTCases.calaRefs(sb).first)
        XCTAssertEqual(try sb.git(["show", ref + ":smaller"]), "draft")
    }

    func testLiveScanExcludesOwnOpenDescriptor() throws {
        let sb = try WTSandbox(), wt = sb.base + "/topic"
        try sb.addWorktree(wt, branch: "topic")
        let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: wt + "/README.md"))
        defer { file.closeFile() }
        let control = try XCTUnwrap(WorktreeProcessUsage.capture(includeSelf: true, pids: [getpid()]))
        XCTAssertEqual(control.owner(in: wt)?.pid, getpid())
        let row = try scan(sb, live: true)
        XCTAssertFalse(row.processUsers.contains { $0.pid == getpid() })
        XCTAssertNil(row.processOwner)
    }

    func testOpenXcodeKeepsApprovedHelperRunning() throws {
        let f = try CleanupShardFixture()
        defer { try? f.remove() }
        let root = try f.directory("Library/Developer/Xcode/DerivedData/App/Build")
        try Data([1]).write(to: URL(fileURLWithPath: root + "/output"))
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["60"]
        child.currentDirectoryURL = URL(fileURLWithPath: root)
        try child.run()
        defer {
            if child.isRunning { child.terminate() }
            child.waitUntilExit()
        }
        let pid = child.processIdentifier
        let usage = try XCTUnwrap(WorktreeProcessUsage.capture(pids: [pid]))
        let base = f.context()
        let xcode = RunningAppInfo(bundleID: "com.apple.dt.Xcode", name: "Xcode", executableName: nil)
        var context = CleanupContext(home: base.home, environment: base.environment, tools: base.tools, runner: base.runner,
            runningApps: [], ownBundleID: nil, projects: [], now: base.now, isCancelled: { false },
            sameVolumeAsHome: base.sameVolumeAsHome, refreshRunningApps: { [xcode] })
        context.deferChecks = true
        context.scanUsage = CleanupLookup { usage }
        context.liveUsage = { WorktreeProcessUsage.capture(pids: [pid]) }
        context.allowProcessTermination = true
        let engine = CleanupEngine(sources: [XcodeSource()])
        var offers = [CleanupRow]()
        engine.discoverAll(context) { offers = $0 }
        let row = try XCTUnwrap(offers.first)
        XCTAssertEqual(row.activeUser?.pid, pid)
        XCTAssertTrue(row.activeUser?.canTerminate == true)
        let result = try XCTUnwrap(engine.perform([row], context).first)
        XCTAssertFalse(result.done)
        XCTAssertEqual(result.problems, [try XCTUnwrap(row.appBlockReason([xcode]))])
        XCTAssertTrue(child.isRunning)
        XCTAssertTrue(wtExists(root + "/output"))
    }
}
