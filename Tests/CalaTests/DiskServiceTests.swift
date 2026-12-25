import XCTest
@testable import Cala

final class DiskServiceTests: XCTestCase {
    func testEachFolderExcludesItsListedDescendantsInEitherOrder() {
        let paths = ["/a/b", "/a", "/a/b/c", "/a/bc", "/"]
        for order in [paths, Array(paths.reversed())] {
            XCTAssertEqual(Set(DiskService.exclusions(for: "/a/b", among: order)), ["/a/b/c"])
            XCTAssertEqual(Set(DiskService.exclusions(for: "/a", among: order)), ["/a/b", "/a/b/c", "/a/bc"])
            XCTAssertEqual(Set(DiskService.exclusions(for: "/", among: order)), Set(paths.dropLast()))
        }
    }

    func testExtraPathsLeaveHomeForItsOwnRow() {
        let home = "/Users/test"
        for path in ["~", "~/", home, home + "/"] {
            XCTAssertNil(DiskService.extraPath(path, home: home))
        }
        XCTAssertEqual(DiskService.extraPath("~/Projects/", home: home), home + "/Projects")
        XCTAssertEqual(DiskService.extraPath("/", home: home), "/")
    }

    func testNetworkPathUsesTheMostSpecificMount() {
        let mounts = [(path: "/", local: true), (path: "/Volumes/Work", local: false),
                      (path: "/Volumes/Work/Local", local: true)]
        XCTAssertTrue(DiskService.isNetworkPath("/Volumes/Work", mounts: mounts))
        XCTAssertTrue(DiskService.isNetworkPath("/Volumes/Work/Project", mounts: mounts))
        XCTAssertFalse(DiskService.isNetworkPath("/Volumes/Work2", mounts: mounts))
        XCTAssertFalse(DiskService.isNetworkPath("/Volumes/Work/Local/Project", mounts: mounts))
    }

    func testNetworkFoldersDoNotChangeTheLocalRemainder() {
        let local = DiskFolder(path: "/local", name: "", symbol: "", bytes: 30)
        var remote = DiskFolder(path: "/remote", name: "", symbol: "", bytes: nil, network: true)
        XCTAssertEqual(DiskService.remainder(used: 100, folders: [remote, local]), 70)
        remote.bytes = 200
        XCTAssertEqual(DiskService.remainder(used: 100, folders: [remote, local]), 70)
    }

    func testNestedFoldersAndHardLinksCountOneAllocationInEitherScanOrder() throws {
        let fm = FileManager.default
        let fixture = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let root = fixture.appendingPathComponent("real/root", isDirectory: true)
        let child = root.appendingPathComponent("child", isDirectory: true)
        try fm.createDirectory(at: child, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: fixture) }
        let file = child.appendingPathComponent("file")
        try Data(repeating: 42, count: 65536).write(to: file)
        let one = DiskService.size(of: child.path).bytes
        XCTAssertGreaterThan(one, 0)
        XCTAssertEqual(DiskService.size(of: root.path, excluding: [child.path]).bytes, 0)
        let alias = fixture.appendingPathComponent("alias", isDirectory: true)
        try fm.createSymbolicLink(atPath: alias.path, withDestinationPath: "real")
        let linkedRoot = alias.appendingPathComponent("root", isDirectory: true)
        let linkedChild = linkedRoot.appendingPathComponent("child", isDirectory: true)
        XCTAssertEqual(DiskService.size(of: alias.path).bytes, 0)
        XCTAssertEqual(DiskService.size(of: linkedRoot.path).bytes, one)
        XCTAssertEqual(DiskService.size(of: linkedRoot.path, excluding: [linkedChild.path]).bytes, 0)
        XCTAssertEqual(DiskService.size(of: fixture.path, excluding: [alias.path]).bytes, one)
        XCTAssertEqual(DiskService.size(of: fixture.path, excluding: [alias.path, linkedChild.path]).bytes, 0)
        try fm.linkItem(at: file, to: child.appendingPathComponent("second"))
        try fm.linkItem(at: file, to: root.appendingPathComponent("third"))
        let paths = [child.path, root.path]
        for order in [[0, 1], [1, 0]] {
            let links = DiskService.HardLinks()
            var sizes = [Int64](repeating: 0, count: 2)
            for row in order {
                let path = paths[row]
                let skips = DiskService.exclusions(for: path, among: paths)
                sizes[row] = DiskService.size(of: path, excluding: skips, links: links, row: row).bytes
            }
            for (index, deduction) in links.adjustments() { sizes[index] -= deduction }
            XCTAssertEqual(sizes, [one, 0])
        }
    }
}

final class DiskInfoTests: XCTestCase {
    func testPurgeableSpaceIsNotCountedAsFree() {
        let disk = DiskInfo(total: 494_330_000_000, available: 90_540_000_000, purgeable: 24_910_000_000)
        XCTAssertEqual(disk.freeBytes, 65_630_000_000)
        XCTAssertEqual(disk.freePercent, 13)
        XCTAssertEqual(disk.level, .attention)
        XCTAssertEqual(disk.usedBytes + disk.purgeable + disk.freeBytes, disk.total)
    }

    func testPurgeableSpaceDoesNotHideACriticalLevel() {
        let disk = DiskInfo(total: 100, available: 25, purgeable: 16)
        XCTAssertEqual(disk.freePercent, 9)
        XCTAssertEqual(disk.level, .critical)
    }
}
