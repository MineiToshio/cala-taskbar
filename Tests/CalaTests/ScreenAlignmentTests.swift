import XCTest
@testable import Cala

final class ScreenAlignmentTests: XCTestCase {
    func testDuplicateDisplaysKeepTheirAlignmentAfterEditingAndReloading() throws {
        let screens: [ZoneDisplayKeys.Display] = [
            .init(id: 1, frame: CGRect(x: 0, y: 0, width: 1920, height: 1080), key: "display"),
            .init(id: 2, frame: CGRect(x: 1920, y: 0, width: 1920, height: 1080), key: "display")
        ]
        let keys = ZoneDisplayKeys.keys(for: screens)
        let first = try XCTUnwrap(keys[1])
        let second = try XCTUnwrap(keys[2])
        var config = try JSONDecoder().decode(Config.self, from: Data(#"{"alignments":{"display":"center"}}"#.utf8))
        XCTAssertEqual(config.alignment(for: second, legacyKey: "display"), "center")

        config.alignments = config.alignments(setting: "left", for: first, siblingKeys: [first, second])
        let restored = try JSONDecoder().decode(Config.self, from: JSONEncoder().encode(config))
        let reversed = ZoneDisplayKeys.keys(for: Array(screens.reversed()))
        XCTAssertEqual(restored.alignment(for: try XCTUnwrap(reversed[1]), legacyKey: "display"), "left")
        XCTAssertEqual(restored.alignment(for: try XCTUnwrap(reversed[2]), legacyKey: "display"), "center")
        XCTAssertEqual(restored.alignments, ["display": "left", "display#2": "center"])
    }
}
