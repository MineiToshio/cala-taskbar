import XCTest
@testable import Cala

final class DownloadsErrorTests: XCTestCase {
    func testOnlyPermissionErrorsShowThePermissionMessage() {
        XCTAssertFalse(DownloadsModel.isPermissionError(CocoaError(.fileReadNoSuchFile)))
        XCTAssertFalse(DownloadsModel.isPermissionError(POSIXError(.EIO)))
        XCTAssertTrue(DownloadsModel.isPermissionError(CocoaError(.fileReadNoPermission)))
        XCTAssertTrue(DownloadsModel.isPermissionError(POSIXError(.EPERM)))
        XCTAssertTrue(DownloadsModel.isPermissionError(POSIXError(.EACCES)))
    }
}
