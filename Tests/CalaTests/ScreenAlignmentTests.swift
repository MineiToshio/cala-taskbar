import XCTest
@testable import Cala

final class ScreenAlignmentTests: XCTestCase {
    private let screens: [ZoneDisplayKeys.Display] = [
        .init(id: 1, frame: CGRect(x: 0, y: 0, width: 1920, height: 1080), key: "display"),
        .init(id: 2, frame: CGRect(x: 1920, y: 0, width: 1920, height: 1080), key: "display"),
        .init(id: 3, frame: CGRect(x: -1920, y: 0, width: 1920, height: 1080), key: "other")
    ]

    func testLegacyAlignmentSurvivesChangesInConnectedDisplays() throws {
        for saved in [[:], ["display": "center"], ["display": "center", "other": "left"]] {
            var config = Config()
            config.alignments = saved
            for connected in [screens, [screens[1]], [screens[1], screens[2]], Array(screens.reversed())] {
                let keys = ZoneDisplayKeys.keys(for: connected, suffixFirstDuplicate: true)
                for screen in connected {
                    XCTAssertEqual(config.alignment(for: try XCTUnwrap(keys[screen.id]), legacyKey: screen.key),
                                   saved[screen.key] ?? "left")
                }
                XCTAssertEqual(config.alignments, saved)
            }
        }
    }

    func testDuplicateOverridesPreserveTheSharedLegacyAlignmentAfterEditingAndReloading() throws {
        let keys = ZoneDisplayKeys.keys(for: screens, suffixFirstDuplicate: true)
        let first = try XCTUnwrap(keys[1])
        let second = try XCTUnwrap(keys[2])
        var config = try JSONDecoder().decode(Config.self, from: Data(#"{"alignments":{"display":"center"}}"#.utf8))
        XCTAssertEqual(first, "display#1")
        XCTAssertEqual(second, "display#2")
        XCTAssertEqual(keys[3], "other")
        XCTAssertEqual(config.alignment(for: first, legacyKey: "display"), "center")
        XCTAssertEqual(config.alignment(for: second, legacyKey: "display"), "center")

        config.alignments[first] = "left"
        let restored = try JSONDecoder().decode(Config.self, from: JSONEncoder().encode(config))
        let reversed = ZoneDisplayKeys.keys(for: Array(screens.reversed()), suffixFirstDuplicate: true)
        XCTAssertEqual(restored.alignment(for: try XCTUnwrap(reversed[1]), legacyKey: "display"), "left")
        XCTAssertEqual(restored.alignment(for: try XCTUnwrap(reversed[2]), legacyKey: "display"), "center")
        XCTAssertEqual(restored.alignments, ["display": "center", "display#1": "left"])
        for screen in screens.prefix(2) {
            let alone = try XCTUnwrap(ZoneDisplayKeys.keys(for: [screen], suffixFirstDuplicate: true)[screen.id])
            XCTAssertEqual(restored.alignment(for: alone, legacyKey: screen.key), "center")
        }
    }
}
