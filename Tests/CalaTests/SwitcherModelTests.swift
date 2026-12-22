import XCTest
@testable import Cala

final class SwitcherModelTests: XCTestCase {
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
}
