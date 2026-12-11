import Darwin
import XCTest
@testable import Cala

final class CleanupEngineTests: XCTestCase {
    private var base: String!
    private var home: String!

    override func setUpWithError() throws {
        let tmp = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(tmp) }
        base = String(cString: tmp) + "/cala-cleanup-tests-\(UUID())"
        home = base + "/home"
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(atPath: base)
    }

    func testAcceptableRootTable() throws {
        let caches = try directory("Library/Caches")
        let cache = try directory("Library/Caches/Café")
        let support = try directory("Library/Application Support")
        let documents = try directory("Documents")
        let desktop = try directory("Desktop")
        let downloads = try directory("Downloads")
        let file = try write("Library/Caches/sample")
        let table: [(String, Bool)] = [
            (cache, true), (cache + "/", true), (caches, true), (home, false), (home + "/", false),
            (base, false), ("/", false), ("~", false), ("relative", false), (caches + "/../", false),
            (caches + "/missing", false), (file, false), (home + "/Library", false), (support, false),
            (documents, false), (desktop, false), (downloads, false), ("/Applications", false),
            ("/System", false), ("/Library", false), ("/usr", false), ("/bin", false),
            ("/opt/homebrew", false), ("/usr/local", false)
        ]
        for (path, acceptable) in table {
            XCTAssertEqual(CleanupFS.isAcceptableRoot(path, home: home), acceptable, path)
        }
        XCTAssertTrue(CleanupFS.sameVolumeAsHome(cache, home: home))
    }

    func testEmptyContentsNeverFollowsSymlinks() throws {
        let outside = base + "/outside"
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: false)
        let outsideFile = outside + "/keep"
        try Data("important".utf8).write(to: URL(fileURLWithPath: outsideFile))
        let root = try directory("cache")
        _ = try write("cache/nested/remove")
        try FileManager.default.createSymbolicLink(atPath: root + "/link", withDestinationPath: outside)
        try FileManager.default.createSymbolicLink(atPath: root + "/file-link", withDestinationPath: outsideFile)

        XCTAssertEqual(CleanupFS.emptyContents(roots: [root], keep: [], context: context()), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root), [])
        XCTAssertEqual(try String(contentsOfFile: outsideFile, encoding: .utf8), "important")
    }

    func testEmptyContentsKeepsRootKeepListAndBusyChildren() throws {
        let root = try directory("cache")
        let kept = try write("cache/kept/stays")
        let sibling = try write("cache/kept/goes")
        let busy = try write("cache/in-use/open")
        let otherBusyChild = try write("cache/in-use/related")
        let removed = try write("cache/remove")
        let problems = CleanupFS.emptyContents(roots: [root], keep: [kept], context: context(busy: { [busy] }))

        XCTAssertEqual(problems, [])
        for path in [root, kept, busy, otherBusyChild] { XCTAssertTrue(exists(path), path) }
        for path in [sibling, removed] { XCTAssertFalse(exists(path), path) }
    }

    func testRootSymlinkRefused() throws {
        let target = try directory("real")
        let file = try write("real/sub/stays")
        let link = home + "/alias"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
        for path in [link, link + "/", link + "/sub"] {
            XCTAssertFalse(CleanupFS.isAcceptableRoot(path, home: home))
            XCTAssertFalse(CleanupFS.emptyContents(roots: [path], keep: [], context: context()).isEmpty)
            XCTAssertFalse(CleanupFS.removeItems([path], context: context()).isEmpty)
        }
        XCTAssertTrue(exists(file))
    }

    func testUnknownBusyStateRefusesDirectDeletion() throws {
        let file = try write("cache/file")
        let unavailable = context(busy: { nil })
        XCTAssertFalse(CleanupFS.emptyContents(roots: [home + "/cache"], keep: [], context: unavailable).isEmpty)
        XCTAssertFalse(CleanupFS.removeItems([file], context: unavailable).isEmpty)
        XCTAssertTrue(exists(file))
        XCTAssertEqual(CleanupFS.removeItems([file], context: context()), [])
        XCTAssertFalse(exists(file))
    }

    func testMoveToTrashPreservesExistingNames() throws {
        let existing = try write(".Trash/saved")
        let candidate = try write("history/saved")
        try Data("new".utf8).write(to: URL(fileURLWithPath: candidate))
        XCTAssertEqual(CleanupFS.moveToTrash([candidate], context: context()), [])
        XCTAssertFalse(exists(candidate))
        XCTAssertEqual(try String(contentsOfFile: existing, encoding: .utf8), "sample")
        let names = try FileManager.default.contentsOfDirectory(atPath: home + "/.Trash")
        let added = try XCTUnwrap(names.first { $0 != "saved" })
        XCTAssertEqual(try String(contentsOfFile: home + "/.Trash/" + added, encoding: .utf8), "new")
    }

    func testClaimedPathsDedupeAppCaches() throws {
        let npm = try directory("Library/Caches/npm")
        let browser = try directory("Library/Caches/browser")
        let projectCache = try directory("Library/Caches/project")
        let other = try directory("Library/Caches/other")
        let early = StubSource(id: .toolCaches, find: { _ in [self.row(.toolCaches, "npm", paths: [npm])] })
        let projects = StubSource(id: .projects, find: { ctx in
            XCTAssertTrue(ctx.claimed.contains(browser))
            return [self.row(.projects, "output", paths: [projectCache])]
        })
        let apps = StubSource(id: .appCaches, find: { ctx in
            let remaining = [npm, browser, projectCache, other].filter { !ctx.claimed.contains($0) }
            let browserRows = remaining.contains(browser) ? [self.row(.browsers, "browser", paths: [browser])] : []
            return browserRows + [self.row(.appCaches, "apps", paths: remaining.filter { $0 != browser })]
        }, act: { row, ctx in
            XCTAssertTrue(ctx.claimed.contains(npm))
            XCTAssertTrue(ctx.claimed.contains(browser))
            XCTAssertTrue(ctx.claimed.contains(projectCache))
            XCTAssertFalse(ctx.claimed.contains(other))
            return .init(rowID: row.id, done: true)
        })
        let engine = CleanupEngine(sources: [apps, projects, early])
        var rows: [CleanupRow] = []
        engine.discoverAll(context(), onRows: { rows = $0 })
        XCTAssertEqual(rows.map(\.id), ["toolCaches:npm", "browsers:browser", "projects:output", "appCaches:apps"])
        XCTAssertEqual(rows.last?.paths, [other])
        XCTAssertTrue(engine.perform([try XCTUnwrap(rows.last)], context()).first?.done == true)
    }

    func testAtMostFourConcurrentMeasures() {
        let count = Counter()
        let engine = CleanupEngine(sources: [StubSource(id: .toolCaches, size: { _, _ in
            count.start()
            Thread.sleep(forTimeInterval: 0.035)
            count.end()
            return .init(bytes: 7, kind: .exact)
        })])
        let rows = (0..<16).map { row(.toolCaches, String($0)) }
        var finished = Set<String>()
        engine.measureAll(rows, context()) { id, estimate in
            XCTAssertEqual(estimate?.bytes, 7)
            finished.insert(id)
        }
        XCTAssertEqual(finished, Set(rows.map(\.id)))
        XCTAssertGreaterThan(count.peak, 1)
        XCTAssertLessThanOrEqual(count.peak, 4)
    }

    func testCacheHitAvoidsSecondMeasure() {
        let count = Counter()
        let engine = CleanupEngine(sources: [StubSource(id: .docker, size: { _, _ in
            count.start()
            count.end()
            return .init(bytes: 12, kind: .reported)
        })])
        let rows = [row(.docker, "images")]
        for _ in 0..<2 {
            engine.measureAll(rows, context()) { _, estimate in
                XCTAssertEqual(estimate, .init(bytes: 12, kind: .reported))
            }
        }
        XCTAssertEqual(count.calls, 1)
    }

    func testPerformInvalidatesCache() {
        let count = Counter()
        var performed: [String] = []
        let tools = StubSource(id: .toolCaches, size: { _, _ in
            count.start()
            count.end()
            return .init(bytes: 42, kind: .exact)
        }, act: { row, _ in
            performed.append(row.id)
            return .init(rowID: row.id, done: true)
        })
        let docker = StubSource(id: .docker, act: { row, _ in
            performed.append(row.id)
            return .init(rowID: row.id, done: true)
        })
        let engine = CleanupEngine(sources: [docker, tools])
        let rows = [row(.docker, "images"), row(.toolCaches, "cache")]
        engine.measureAll([rows[1]], context()) { _, _ in }
        XCTAssertEqual(count.calls, 1)
        XCTAssertTrue(engine.perform(rows, context()).allSatisfy(\.done))
        XCTAssertEqual(performed, [rows[1].id, rows[0].id])
        engine.measureAll([rows[1]], context()) { _, _ in }
        XCTAssertEqual(count.calls, 2)
    }

    func testEstimatorDebouncesToOneUnionMeasure() {
        let count = Counter()
        let a = home + "/a", b = home + "/b"
        let estimator = CleanupSelectionEstimator { roots in
            count.start()
            count.end()
            XCTAssertEqual(roots, [a, b])
            return 20
        }
        let first = expectation(description: "current selection")
        estimator.request(exactRoots: [a], additive: 1) { _ in XCTFail("Superseded selection returned") }
        estimator.request(exactRoots: [b], additive: 2) { _ in XCTFail("Superseded selection returned") }
        estimator.request(exactRoots: [b, a, b, a + "/nested/"], additive: 3) { total in
            XCTAssertEqual(total, 23)
            first.fulfill()
        }
        wait(for: [first], timeout: 3)
        let memoized = expectation(description: "memoized union and new additive value")
        estimator.request(exactRoots: [a, b], additive: 5) { total in
            XCTAssertEqual(total, 25)
            memoized.fulfill()
        }
        wait(for: [memoized], timeout: 3)
        XCTAssertEqual(count.calls, 1)
    }

    private func context(busy: @escaping () -> [String]? = { [] }) -> CleanupContext {
        let environment = LoginEnvironment(path: [], variables: [:])
        let testHome = home!
        return CleanupContext(home: testHome, environment: environment,
                              tools: ToolLocator(environment: environment, home: testHome, developerToolsInstalled: false),
                              runner: UnusedRunner(), runningApps: [], ownBundleID: nil, busyPaths: busy,
                              projects: [], now: Date(), isCancelled: { false },
                              sameVolumeAsHome: { CleanupFS.sameVolumeAsHome($0, home: testHome) })
    }

    private func row(_ source: CleanupSourceID, _ key: String, paths: [String] = []) -> CleanupRow {
        CleanupRow(id: source.rawValue + ":" + key, source: source, title: key, detail: "", paths: paths,
                   measureRoots: paths, safety: .safe, recognized: true, autoMarkable: true,
                   operation: .emptyContents(roots: paths, keep: []))
    }

    private func directory(_ name: String) throws -> String {
        let path = home + "/" + name
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    private func write(_ name: String) throws -> String {
        let path = home + "/" + name
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        try Data("sample".utf8).write(to: URL(fileURLWithPath: path))
        return path
    }

    private func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    private struct StubSource: CleanupSource {
        let id: CleanupSourceID
        var find: (CleanupContext) -> [CleanupRow] = { _ in [] }
        var size: (CleanupRow, CleanupContext) -> CleanupEstimate? = { _, _ in nil }
        var act: (CleanupRow, CleanupContext) -> CleanupRunResult = { row, _ in .init(rowID: row.id, done: false) }
        func discover(_ ctx: CleanupContext) -> [CleanupRow] { find(ctx) }
        func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? { size(row, ctx) }
        func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult { act(row, ctx) }
    }

    private struct UnusedRunner: ToolRunning {
        func run(_ c: ToolCommand, environment: [String: String], cwd: String, isCancelled: () -> Bool) -> ToolOutput {
            XCTFail("Unexpected tool execution")
            return .init(status: -1, stdout: "", stderr: "", timedOut: false, launchFailed: true)
        }
    }

    private final class Counter {
        private let lock = NSLock()
        private var active = 0
        private(set) var peak = 0
        private(set) var calls = 0

        func start() {
            lock.lock()
            defer { lock.unlock() }
            active += 1
            calls += 1
            peak = max(active, peak)
        }

        func end() {
            lock.lock()
            defer { lock.unlock() }
            active -= 1
        }
    }
}
