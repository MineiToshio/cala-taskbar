import XCTest
@testable import Cala

final class ProjectSpaceSourceTests: XCTestCase {
    private var fixture: CleanupShardFixture!

    override func setUpWithError() throws {
        fixture = try CleanupShardFixture()
    }

    override func tearDownWithError() throws {
        try fixture.remove()
    }

    func testEveryProjectWithDependenciesGetsAnUncheckedTrashRow() throws {
        let projects = try ["one", "two", "three"].map { name in
            try project(name, lastOpened: fixture.now)
        }
        let source = ProjectSpaceSource()
        let ctx = fixture.context(projects: projects)
        let engine = CleanupEngine(sources: [source])
        var rows: [CleanupRow] = []
        engine.discoverAll(ctx) { rows = $0 }
        XCTAssertEqual(rows.compactMap(\.projectName), ["one", "two", "three"])
        for (row, project) in zip(rows, projects) {
            let dependencies = [project.repoRoot + "/node_modules"]
            XCTAssertEqual(row.source, .projects)
            XCTAssertEqual(row.operation, .moveToTrash(dependencies))
            XCTAssertEqual(row.measureRoots, dependencies)
            XCTAssertEqual(row.lastUsed, fixture.now)
            XCTAssertTrue(row.isSelectable)
            XCTAssertFalse(row.isRecommended)
            let size = try XCTUnwrap(source.measure(row, ctx))
            XCTAssertEqual(size.kind, .exact)
            XCTAssertEqual(size.bytes, DiskEstimate.reclaimable(roots: dependencies))
            XCTAssertLessThan(size.bytes, 200_000_000)
        }
    }

    func testExcludesDirtySymlinkedAndUnignoredDependenciesButCountsSmallProjects() throws {
        let dirty = try project("dirty")
        try fixture.write(Data("{ \"changed\": true }".utf8), at: "dirty/package.json")
        let staged = try project("staged")
        try fixture.write(Data("{ \"staged\": true }".utf8), at: "staged/package.json")
        try git(["add", "package.json"], in: staged.repoRoot)
        try fixture.write(Data("{}".utf8), at: "staged/package.json")
        let linked = try project("linked", folder: false)
        let outside = try fixture.directory("outside")
        try FileManager.default.createSymbolicLink(atPath: linked.repoRoot + "/node_modules", withDestinationPath: outside)
        let unignored = try project("unignored", ignore: false)
        let small = try project("small", folder: false)
        try fixture.write(Data([1]), at: "small/node_modules/tiny")
        let ok = try project("ok")
        let ctx = fixture.context(projects: [dirty, staged, linked, unignored, small, ok])
        let rows = ProjectSpaceSource().discover(ctx)
        XCTAssertEqual(rows.compactMap(\.projectName), ["small", "ok"])
        XCTAssertTrue(rows.allSatisfy(\.isSelectable))
    }

    func testClaimedWorktreePathsAreExcluded() throws {
        let checkout = try project("main")
        let child = checkout.repoRoot + "/copy"
        try git(["worktree", "add", "-b", "copy", child], in: checkout.repoRoot)
        try fixture.write(Data(repeating: 42, count: 1_100_000), at: "main/copy/node_modules/payload")
        let source = ProjectSpaceSource()
        let projects = [checkout, DiscoveredProject(repoRoot: child, origins: [.userFolders])]
        let claims = [child]
        XCTAssertEqual(source.discover(fixture.context(projects: projects, claimed: claims)).map(\.revealPath), [checkout.repoRoot])
        XCTAssertEqual(source.discover(fixture.context(projects: projects, claimed: claims + [checkout.repoRoot + "/node_modules"])), [])
    }

    func testBusyAndOffVolumeDependenciesAreUnavailable() throws {
        let checkout = try project("checkout")
        let path = checkout.repoRoot + "/node_modules"
        let source = ProjectSpaceSource()
        for busy: [String]? in [[path + "/payload"], nil] {
            let ctx = fixture.context(projects: [checkout], busy: { busy })
            let row = try XCTUnwrap(source.discover(ctx).first)
            XCTAssertNotNil(row.blockedReason)
            XCTAssertFalse(row.isSelectable)
        }
        let ctx = fixture.context(projects: [checkout], sameVolume: { $0 != path })
        XCTAssertTrue(source.discover(ctx).isEmpty)
        let approved = try XCTUnwrap(source.discover(fixture.context(projects: [checkout])).first)
        XCTAssertFalse(source.perform(approved, ctx).done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
    }

    func testPerformMovesWholeDirectoryToFixtureTrash() throws {
        let checkout = try project("checkout")
        let path = checkout.repoRoot + "/node_modules"
        try fixture.write(Data([19]), at: ".Trash/node_modules/previous")
        let ctx = fixture.context(projects: [checkout])
        let source = ProjectSpaceSource()
        let row = try XCTUnwrap(source.discover(ctx).first)
        let result = source.perform(row, ctx)
        XCTAssertTrue(result.done, result.problems.joined(separator: "\n"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkout.repoRoot + "/package.json"))
        let trashed = try FileManager.default.contentsOfDirectory(atPath: fixture.home + "/.Trash")
        let moved = try XCTUnwrap(trashed.first(where: { $0.hasPrefix("node_modules-") }))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.home + "/.Trash/" + moved + "/payload"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.home + "/.Trash/node_modules/previous"))
    }

    func testPerformRefusesChangedManifestBusyAndReplacedFolders() throws {
        let checkout = try project("checkout")
        let path = checkout.repoRoot + "/node_modules"
        var busy: [String]? = []
        let source = ProjectSpaceSource()
        let ctx = fixture.context(projects: [checkout], busy: { busy })
        let row = try XCTUnwrap(source.discover(ctx).first)

        busy = [path + "/payload"]
        XCTAssertFalse(source.perform(row, ctx).done)
        busy = []
        try fixture.write(Data("[]".utf8), at: "checkout/package.json")
        XCTAssertFalse(source.perform(row, ctx).done)
        try fixture.write(Data("{}".utf8), at: "checkout/package.json")

        try FileManager.default.moveItem(atPath: path, toPath: checkout.repoRoot + "/original")
        try fixture.write(Data([42]), at: "checkout/node_modules/local-work")
        XCTAssertFalse(source.perform(row, ctx).done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path + "/local-work"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.home + "/.Trash"))
    }

    func testLastUsedIncludesGitCommitAndFolderModification() throws {
        let checkout = try project("checkout")
        let old = Date(timeIntervalSince1970: 1_000_000_000)
        try fixture.date("checkout", old)
        try fixture.date("checkout/node_modules", old)
        let source = ProjectSpaceSource()
        let ctx = fixture.context(projects: [checkout])
        let first = try XCTUnwrap(source.discover(ctx).first?.lastUsed)
        XCTAssertGreaterThan(first, old)
        try fixture.date("checkout/node_modules", fixture.now)
        XCTAssertEqual(source.discover(ctx).first?.lastUsed, fixture.now)
    }

    private func project(_ name: String, ignore: Bool = true, folder: Bool = true, lastOpened: Date? = nil) throws -> DiscoveredProject {
        let root = try fixture.directory(name)
        try git(["init", "-q", "--template="], in: root)
        try git(["config", "core.excludesFile", "/dev/null"], in: root)
        try git(["config", "core.hooksPath", "/dev/null"], in: root)
        try fixture.write(Data("{}".utf8), at: name + "/package.json")
        try fixture.write(Data((ignore ? "node_modules/\n" : "").utf8), at: name + "/.gitignore")
        try git(["add", "."], in: root)
        try git(["-c", "user.name=Cala Tests", "-c", "user.email=tests@example.invalid", "-c", "commit.gpgsign=false",
                 "commit", "-qm", "initial"], in: root)
        if folder { try fixture.write(Data(repeating: 42, count: 1_100_000), at: name + "/node_modules/payload") }
        return .init(repoRoot: root, origins: [.userFolders], lastOpened: lastOpened)
    }

    private func git(_ arguments: [String], in path: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let result = WorktreeGit.run(arguments, cwd: path)
        XCTAssertEqual(result.status, 0, result.err, file: file, line: line)
        if result.status != 0 { throw NSError(domain: "Test Git", code: Int(result.status)) }
    }
}
