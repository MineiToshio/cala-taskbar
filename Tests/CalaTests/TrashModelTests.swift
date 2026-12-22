import XCTest
@testable import Cala

final class TrashModelTests: XCTestCase {
    func testFreshCountAndGrowthAreConfirmedBeforeEmptying() {
        var readings = [2, 3, 3, 0]
        var prompts: [Int?] = []
        var empties = 0
        let model = TrashModel(readCount: { done in done(readings.removeFirst(), false) },
                               confirm: { prompts.append($0); return true },
                               empty: { done in empties += 1; done(true, 0) })
        model.count = 1
        model.confirmAndEmpty()
        XCTAssertEqual(prompts, [2, 3])
        XCTAssertEqual(empties, 1)
        XCTAssertFalse(model.working)
    }

    func testCancelAfterGrowthDoesNotEmpty() {
        var readings = [2, 3]
        var prompts: [Int?] = []
        let model = TrashModel(readCount: { done in done(readings.removeFirst(), false) },
                               confirm: { prompts.append($0); return prompts.count == 1 },
                               empty: { _ in XCTFail("Cancelled confirmation emptied Trash") })
        model.confirmAndEmpty()
        XCTAssertEqual(prompts, [2, 3])
        XCTAssertFalse(model.working)
    }

    func testDeniedRecheckClearsWorking() {
        var readings = [(2 as Int?, false), (nil, true)]
        let model = TrashModel(readCount: { done in
            let (count, denied) = readings.removeFirst()
            done(count, denied)
        }, confirm: { _ in true }, empty: { _ in XCTFail("Denied count still emptied Trash") })
        model.confirmAndEmpty()
        XCTAssertTrue(model.denied)
        XCTAssertFalse(model.working)
    }
}
