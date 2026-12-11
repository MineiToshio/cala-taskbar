import XCTest
@testable import Cala

final class ProjectSpaceSourceTests: XCTestCase {
    private var fixture: CleanupShardFixture!
    private var root: String!

    override func setUpWithError() throws {
        fixture = try CleanupShardFixture()
        root = try fixture.directory("checkout")
    }

    override func tearDownWithError() throws {
        try fixture.remove()
    }

    func testRecentlyEditedFileInsideOldUntrackedDirectoryKeepsProjectUnrecommended() throws {
        let dependencies = try directory(".build")
        let drafts = try directory("drafts")
        let old = fixture.now.addingTimeInterval(-CleanupLimits.projectQuiet - 10)
        try fixture.write(Data([1]), at: "checkout/drafts/file")
        try fixture.date("checkout/drafts/file", fixture.now)
        try fixture.date("checkout/drafts", old)
        let source = ProjectSpaceSource(scan: scanner(regenerable: [dependencies], untracked: [drafts], lastActivity: old))
        let row = try XCTUnwrap(source.discover(fixture.context(projects: [project()])).first)
        XCTAssertFalse(row.isRecommended)
        XCTAssertEqual(row.lastUsed, fixture.now)
    }

    func testActiveProjectNotRecommended() throws {
        let dependencies = try directory("node_modules")
        let lastActivity = fixture.now.addingTimeInterval(-CleanupLimits.projectQuiet - 1)
        let source = ProjectSpaceSource(scan: scanner(regenerable: [dependencies], lastActivity: lastActivity))
        let active = fixture.context(projects: [project(lastOpened: fixture.now)])
        let activeRow = try XCTUnwrap(source.discover(active).first)
        XCTAssertTrue(activeRow.isSelectable)
        XCTAssertFalse(activeRow.isRecommended)
        XCTAssertEqual(activeRow.lastUsed, fixture.now)
        let quiet = fixture.context(projects: [project()])
        XCTAssertTrue(try XCTUnwrap(source.discover(quiet).first).isRecommended)
        let recentGitActivity = ProjectSpaceSource(scan: scanner(regenerable: [dependencies], lastActivity: fixture.now))
        XCTAssertFalse(try XCTUnwrap(recentGitActivity.discover(quiet).first).isRecommended)
        let unknownGitActivity = ProjectSpaceSource(scan: scanner(regenerable: [dependencies]))
        let oldEditorActivity = fixture.context(projects: [project(lastOpened: lastActivity)])
        XCTAssertFalse(try XCTUnwrap(unknownGitActivity.discover(oldEditorActivity).first).isRecommended)
    }

    func testIncompleteDepthLimitedActivityWalkCannotRecommend() throws {
        let dependencies = try directory(".build")
        let nested = Array(repeating: "d", count: 68).joined(separator: "/")
        _ = try directory(nested)
        let source = ProjectSpaceSource(scan: scanner(regenerable: [dependencies], lastActivity: .distantPast))
        let row = try XCTUnwrap(source.discover(fixture.context(projects: [project()])).first)
        XCTAssertFalse(row.isRecommended)
        XCTAssertNil(row.lastUsed)
    }

    func testBusyDirBlocked() throws {
        let dependencies = try directory("node_modules")
        let source = ProjectSpaceSource(scan: scanner(regenerable: [dependencies], lastActivity: .distantPast))
        for busy: [String]? in [[dependencies + "/open"], nil] {
            let ctx = fixture.context(projects: [project()], busy: { busy })
            let row = try XCTUnwrap(source.discover(ctx).first)
            XCTAssertNotNil(row.blockedReason)
            XCTAssertFalse(row.isSelectable)
            XCTAssertFalse(row.isRecommended)
        }
        let ctx = fixture.context(projects: [project()], busy: { [dependencies + "-other/open"] })
        XCTAssertTrue(try XCTUnwrap(source.discover(ctx).first).isRecommended)
    }

    func testBigFoldersShowOnlyTopNExcludesRegenerable() throws {
        let dependencies = try directory("ignored/node_modules")
        let parent = try directory("ignored")
        let buildStore = try directory("ignored/node_modules/store")
        let small = try directory("small")
        let tooDeep = try directory("a/b/c/d")
        let shallow = try directory("a/b/shallow")
        let claimed = try directory("claimed")
        let others = try (0..<11).map { try directory("large-\($0)") }
        let source = ProjectSpaceSource(
            scan: scanner(regenerable: [dependencies], ignored: [parent, dependencies, buildStore, small, claimed] + others,
                          untracked: [tooDeep, shallow]),
            measure: { roots, excluding, _ in
                let path = roots[0]
                if path == parent {
                    XCTAssertEqual(excluding, [dependencies])
                    return 2_000_000_000
                }
                if path == shallow { return 1_000_000_000 }
                if let index = others.firstIndex(of: path) { return 300_000_000 + Int64(index) }
                XCTAssertEqual(path, small)
                return CleanupLimits.bigFolderMinimum - 1
            }
        )
        let rows = source.discover(fixture.context(projects: [project()], claimed: [claimed]))
        let big = rows.filter { $0.source == .bigFolders }
        XCTAssertEqual(big.map(\.revealPath), [parent, shallow] + others.suffix(8).reversed())
        XCTAssertTrue(big.allSatisfy { $0.safety == .showOnly && $0.operation == .none && !$0.isRecommended })
        XCTAssertEqual(source.measure(big[0], fixture.context())?.bytes, 2_000_000_000)
        XCTAssertEqual(rows.first?.measureRoots, [dependencies])
    }

    func testPerformRevalidatesKindBusyStateAndApproval() throws {
        let dependencies = try directory("node_modules")
        let changed = try directory(".build")
        let busyDirectory = try directory("another/node_modules")
        let added = try directory("new/node_modules")
        var current = [dependencies, changed, busyDirectory].map { WorktreeRegenerableDir(path: $0, kind: "test") }
        var busy: [String]? = []
        var emptied: [String] = []
        let source = ProjectSpaceSource(scan: { path in
            .init(repoRoot: path, regenerable: current, otherIgnoredDirs: [], untrackedDirs: [],
                  lastActivity: .distantPast, error: nil)
        }, empty: { path, dirs, busy in
            XCTAssertEqual(path, self.root)
            XCTAssertEqual(busy, [busyDirectory + "/live"])
            emptied = dirs.map(\.path)
            return (emptied, [])
        })
        let ctx = fixture.context(projects: [project()], busy: { busy })
        let row = try XCTUnwrap(source.discover(ctx).first)
        current[1] = .init(path: changed, kind: "different")
        current.append(.init(path: added, kind: "test"))
        busy = [busyDirectory + "/live"]
        let result = source.perform(row, ctx)
        XCTAssertEqual(emptied, [dependencies])
        XCTAssertFalse(result.done)
        XCTAssertEqual(result.problems.count, 2)
    }

    func testOffVolumeIsInformationalAndRefusedAtExecution() throws {
        let dependencies = try directory("node_modules")
        let source = ProjectSpaceSource(scan: scanner(regenerable: [dependencies]), empty: { _, _, _ in
            XCTFail("Do not empty another volume")
            return ([], [])
        })
        let ctx = fixture.context(projects: [project()], sameVolume: { $0 != dependencies })
        let row = try XCTUnwrap(source.discover(ctx).first)
        XCTAssertEqual(row.safety, .showOnly)
        XCTAssertEqual(row.operation, .none)
        let selected = try XCTUnwrap(source.discover(fixture.context(projects: [project()])).first)
        XCTAssertFalse(source.perform(selected, ctx).done)
    }

    func testPerformRefusesDirectoryReplacedAtApprovedPath() throws {
        let path = try directory("node_modules")
        let approvedIdentity = try XCTUnwrap(WorktreeDirectoryID.read(path))
        let source = ProjectSpaceSource(scan: { root in
            .init(repoRoot: root, regenerable: [.init(path: path, kind: "node_modules", identity: WorktreeDirectoryID.read(path))],
                  otherIgnoredDirs: [], untrackedDirs: [], lastActivity: .distantPast, error: nil)
        }, empty: { _, _, _ in
            XCTFail("A replacement directory must never reach the emptying operation")
            return ([], [])
        })
        let ctx = fixture.context(projects: [project()])
        let row = try XCTUnwrap(source.discover(ctx).first)
        XCTAssertTrue(row.isSelectable)

        try FileManager.default.moveItem(atPath: path, toPath: root + "/original")
        try fixture.write(Data([42]), at: "checkout/node_modules/local-work")
        XCTAssertNotEqual(try XCTUnwrap(WorktreeDirectoryID.read(path)), approvedIdentity)
        XCTAssertFalse(source.perform(row, ctx).done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path + "/local-work"))
    }

    private func project(lastOpened: Date? = nil) -> DiscoveredProject {
        .init(repoRoot: root, origins: [.userFolders], lastOpened: lastOpened)
    }

    private func directory(_ path: String) throws -> String {
        try fixture.directory("checkout/" + path)
    }

    private func scanner(regenerable: [String], ignored: [String] = [], untracked: [String] = [],
                         lastActivity: Date? = nil) -> (String) -> MainProjectScan {
        { root in
            .init(repoRoot: root, regenerable: regenerable.map { .init(path: $0, kind: "Dependencias") },
                  otherIgnoredDirs: ignored, untrackedDirs: untracked, lastActivity: lastActivity, error: nil)
        }
    }
}
