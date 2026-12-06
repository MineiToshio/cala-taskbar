import XCTest
@testable import Cala

final class CleanupTests: XCTestCase {
    func testOpeningReusesWorktreesAfterFirstScanEvenIfItFoundNothing() {
        XCTAssertEqual(CleanupScanScope.onOpen(hasScannedWorktrees: false, force: false), [.worktrees, .caches, .trash])
        XCTAssertEqual(CleanupScanScope.onOpen(hasScannedWorktrees: true, force: false), [.caches, .trash])
    }

    func testExplicitRescanRefreshesEveryCategory() {
        XCTAssertEqual(CleanupScanScope.onOpen(hasScannedWorktrees: true, force: true), [.worktrees, .caches, .trash])
    }

    func testRemovalOnlyScansAffectedCachesAndTrash() {
        XCTAssertEqual(CleanupScanScope.afterRemoval(caches: true, trash: false), [.caches])
        XCTAssertEqual(CleanupScanScope.afterRemoval(caches: false, trash: true), [.trash])
        XCTAssertEqual(CleanupScanScope.afterRemoval(caches: true, trash: true), [.caches, .trash])
        XCTAssertEqual(CleanupScanScope.afterRemoval(caches: false, trash: false), [])
    }

    func testAlreadyMissingWorktreeDropsItsCachedRow() {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        let cached = WorktreeGroup(path: path, repoRoot: path, repoName: "project", head: "old", mainHead: "old",
                                   bytes: 42, dirty: false)

        let result = Cleanup.remove(cached, busyDirs: nil)

        XCTAssertNil(result.remaining)
        XCTAssertNil(result.problem)
    }

    func testTrashCheckBlocksRescanAndStaleTrashSelection() {
        let model = CleanupModel()
        model.trashCount = 1
        model.selected = [CleanupModel.trashID]
        XCTAssertTrue(model.trashSelected)
        model.trashChecking = true

        model.scan(force: true)

        XCTAssertFalse(model.canRescan)
        XCTAssertFalse(model.trashSelected)
        XCTAssertEqual(model.selected, [CleanupModel.trashID])
    }
}
