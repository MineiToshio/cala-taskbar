import Foundation
import XCTest
@testable import Cala

final class CleanupRulesTests: XCTestCase {
    func testWorktreesStaleAfter10Min() {
        let now = Date(timeIntervalSince1970: 10_000)
        XCTAssertTrue(CleanupRules.worktreesStale(lastScan: nil, now: now, force: false))
        XCTAssertFalse(CleanupRules.worktreesStale(lastScan: now - 540, now: now, force: false))
        XCTAssertTrue(CleanupRules.worktreesStale(lastScan: now - 600, now: now, force: false))
        XCTAssertTrue(CleanupRules.worktreesStale(lastScan: now - 660, now: now, force: false))
        XCTAssertTrue(CleanupRules.worktreesStale(lastScan: now, now: now, force: true))
    }

    func testChoosingTrashCopyUnticksEmptyTrashWithNotice() {
        let selected = CleanupRules.onChooseTrashGoingCopy(emptyTrashSelected: true)
        XCTAssertFalse(selected.emptyTrash)
        XCTAssertEqual(selected.notice, CleanupText.trashConflict)

        let unselected = CleanupRules.onChooseTrashGoingCopy(emptyTrashSelected: false)
        XCTAssertFalse(unselected.emptyTrash)
        XCTAssertNil(unselected.notice)
    }

    func testEmptyTrashDisallowedWithTrashCopies() {
        XCTAssertTrue(CleanupRules.emptyTrashAllowed(copiesGoingToTrash: 0))
        XCTAssertFalse(CleanupRules.emptyTrashAllowed(copiesGoingToTrash: 1))
        XCTAssertFalse(CleanupRules.emptyTrashAllowed(copiesGoingToTrash: 3))
    }

    func testRecommendedExcludesTrashCopiesTrashActiveReviewShowOnlyBlocked() {
        let result = CleanupRules.recommended(
            rows: [
                row("safe"),
                row("review", safety: .review),
                row("show-only", safety: .showOnly),
                row("blocked", blockedReason: "Busy"),
                row("unknown", recognized: false),
                row("manual", autoMarkable: false),
                row("app-cache", source: .appCaches),
                row("trash", operation: .moveToTrash([])),
                row("informational", operation: CleanupOperation.none),
                row("too-small", bytes: CleanupLimits.minimumOffer - 1),
                row("pending", bytes: nil)
            ],
            worktrees: [
                ("deletable", true, true, false, false),
                ("emptiable", false, true, false, false),
                ("active", true, true, true, false),
                ("trash-copy", true, true, false, true),
                ("protected", false, false, false, false)
            ]
        )
        XCTAssertEqual(result.rows, ["safe", "pending"])
        XCTAssertEqual(result.actions, ["deletable": .delete, "emptiable": .empty])
    }

    func testDoneMessageShowsEstimate() {
        let estimate: Int64 = 100_000_000
        XCTAssertEqual(
            CleanupText.doneMessage(freed: estimate, estimated: estimate, trashed: 0, lang: "es"),
            "Listo: liberados \(diskBytes(estimate)) (estimado \(diskBytes(estimate)))."
        )
        let withShortfall = CleanupText.doneMessage(freed: 0, estimated: estimate, trashed: 1, lang: "es")
        XCTAssertTrue(withShortfall.contains(CleanupText.movedCopiesToTrash.text(lang: "es")))
        XCTAssertTrue(withShortfall.contains(CleanupText.localSnapshots.text(lang: "es")))
    }

    func testLowDiskBannerPerLevel() {
        XCTAssertNil(CleanupText.lowDisk(nil, lang: "es"))
        XCTAssertNil(CleanupText.lowDisk(.normal, lang: "es"))
        XCTAssertEqual(CleanupText.lowDisk(.attention, lang: "es"), "Queda poco espacio en disco.")
        XCTAssertEqual(CleanupText.lowDisk(.critical, lang: "es"), "Queda muy poco espacio en disco.")
    }

    func testSpanishTextsAreNeutral() {
        let translations = CleanupText.allCases.map { $0.text(lang: "es") }
            + CleanupSourceID.allCases.map { CleanupText.sectionTitle($0, lang: "es") }
        let dynamicTexts = [
            CleanupText.recommendedSummary("2 GB", lang: "es"),
            CleanupText.appCacheDetail(apps: 2, openApps: 1, lang: "es"),
            CleanupText.closeApp("Safari", lang: "es"),
            CleanupText.toolCacheTitle("npm", lang: "es"),
            CleanupText.doneMessage(freed: 0, estimated: 2_000_000, trashed: 1, lang: "es")
        ]
        for text in translations + dynamicTexts {
            XCTAssertFalse(text.isEmpty)
            XCTAssertNil(text.range(of: #"áis|éis|vosotros|vuestr|\blimpiar\b"#,
                                    options: [.regularExpression, .caseInsensitive]), text)
        }
    }

    private func row(
        _ id: String,
        source: CleanupSourceID = .toolCaches,
        safety: CleanupSafety = .safe,
        recognized: Bool = true,
        autoMarkable: Bool = true,
        blockedReason: String? = nil,
        operation: CleanupOperation = .emptyContents(roots: [], keep: []),
        bytes: Int64? = CleanupLimits.minimumOffer
    ) -> CleanupRow {
        CleanupRow(id: id, source: source, title: id, detail: "", safety: safety,
                   recognized: recognized, autoMarkable: autoMarkable, blockedReason: blockedReason,
                   estimate: bytes.map { CleanupEstimate(bytes: $0, kind: .exact) }, operation: operation)
    }
}
