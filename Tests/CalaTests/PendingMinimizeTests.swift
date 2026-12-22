import XCTest
@testable import Cala

final class PendingMinimizeTests: XCTestCase {
    func testLaterRequestsInvalidatePendingMinimize() {
        var pending = PendingMinimize()
        let previous = pending.begin(1)
        pending.clear(1)
        XCTAssertFalse(pending.take(previous, for: 1))
        let current = pending.begin(1)
        XCTAssertFalse(pending.take(previous, for: 1))
        XCTAssertTrue(pending.take(current, for: 1))
        XCTAssertFalse(pending.take(current, for: 1))
    }
}
