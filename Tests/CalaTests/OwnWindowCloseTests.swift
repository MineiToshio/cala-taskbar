import XCTest
@testable import Cala

final class OwnWindowCloseTests: XCTestCase {
    func testOnlyCalasOwnWindowsCloseOnTheMainQueue() {
        XCTAssertTrue(WindowService.closeQueue(for: ProcessInfo.processInfo.processIdentifier) === DispatchQueue.main)
        XCTAssertFalse(WindowService.closeQueue(for: 1) === DispatchQueue.main)
    }
}
