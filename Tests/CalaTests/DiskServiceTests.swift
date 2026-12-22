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
}
