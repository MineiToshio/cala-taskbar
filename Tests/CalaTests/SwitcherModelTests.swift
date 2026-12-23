import XCTest
@testable import Cala

final class SwitcherModelTests: XCTestCase {
    func testCardsFitSmallDisplays() {
        for size in [CGSize(width: 800, height: 600), CGSize(width: 1024, height: 640)] {
            for count in 1...20 {
                let layout = SwitcherLayout.layout(count: count, screen: size)
                let rows = (count + layout.cols - 1) / layout.cols
                let height = CGFloat(rows) * (layout.width * SwitcherLayout.aspect + SwitcherLayout.chrome)
                    + CGFloat(rows - 1) * SwitcherLayout.gap + SwitcherLayout.footer + 28
                XCTAssertLessThanOrEqual(height, size.height * 0.85 + 0.001)
            }
        }
        let standard = SwitcherLayout.layout(count: 20, screen: CGSize(width: 1440, height: 900))
        XCTAssertEqual(standard.cols, 5)
        XCTAssertEqual(standard.width, 207.6, accuracy: 0.001)
        let large = SwitcherLayout.layout(count: 20, screen: CGSize(width: 1920, height: 1080))
        XCTAssertEqual(large.cols, 5)
        XCTAssertEqual(large.width, 268.8, accuracy: 0.001)
    }

    func testDeliveryKeepsPendingSearch() {
        let model = SwitcherModel()
        let list = [WinRef(id: 1, title: "Inbox", minimized: false, ax: nil, pid: 10),
                    WinRef(id: 2, title: "Reading", minimized: false, ax: nil, pid: 20)]
        model.appNames = [20: "News"]
        model.searching = true
        model.deliver(list, backwards: false)
        XCTAssertTrue(model.searching)
        XCTAssertEqual(model.selected, 1)

        model.query = "ne"
        model.deliver(list, backwards: false)
        XCTAssertEqual(model.query, "ne")
        XCTAssertEqual(model.windows.map(\.id), [2])
        XCTAssertEqual(model.selected, 0)
    }

    func testKeyMapInUseTypesTheSpaceBar() throws {
        let map = SwitcherKeyMap(try XCTUnwrap(Keyboard.keyMap()))
        let space = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: true))
        space.flags = .maskAlternate
        XCTAssertEqual(map.characters(for: space), " ")
    }
}
