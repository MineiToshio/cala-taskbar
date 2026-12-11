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

    func testOverlappingOffersCannotBothBeRecommended() {
        var parent = row("parent")
        parent.operation = .emptyContents(roots: ["/cache/store"], keep: [])
        var child = row("child")
        child.operation = .commands([])
        child.measureRoots = ["/cache/store/packages"]
        child.estimate = .init(bytes: 3_000_000, kind: .upTo)
        var sibling = row("sibling")
        sibling.operation = .removeItems(["/cache/store-other"])
        XCTAssertEqual(CleanupRules.recommendedRows([parent, child, sibling]), ["parent", "sibling"])
        XCTAssertEqual(CleanupRules.recommendedRows([parent, child, sibling], excluding: ["/cache/store/packages"]), ["sibling"])
    }

    func testSpanishTextsAreNeutral() throws {
        let translations = try cleanupCopy().flatMap(\.pairs).map(\.spanish)
        for text in translations + renderedCleanupCopy(lang: "es") {
            XCTAssertFalse(text.isEmpty)
            XCTAssertNil(text.range(of: #"\b\w+(áis|éis|ís)\b|\b(vosotros|vosotras|vuestr[oa]s?|limpiar)\b"#,
                                    options: [.regularExpression, .caseInsensitive]), text)
        }
    }

    func testEnglishDoesNotShowKnownSpanishCopy() throws {
        let files = try cleanupCopy()
        let pairs = files.flatMap(\.pairs)
        let spanish = Set(pairs.filter { $0.english != $0.spanish }.map(\.spanish))
        let previous = appLanguageOverride
        defer { appLanguageOverride = previous }
        appLanguageOverride = "en"
        for pair in pairs where pair.english != pair.spanish {
            XCTAssertEqual(tx(pair.english, pair.spanish), pair.english)
            XCTAssertEqual(calendarText(pair.english, pair.spanish), pair.english)
            XCTAssertFalse(spanish.contains(pair.english), pair.english)
        }
        for text in renderedCleanupCopy(lang: "en") {
            XCTAssertFalse(spanish.contains(text), text)
        }
        for file in files {
            let leaks = spanish.intersection(file.unpaired)
            XCTAssertTrue(leaks.isEmpty, "\(file.name): \(leaks.sorted())")
            for text in file.unpaired where text != WorktreeCleanupCore.trashLockReason {
                XCTAssertNil(text.range(of: #"[áéíóúñ¿¡]|^(No se |Se pudo |Se conserv|Cierra |Puedes )"#,
                                        options: [.regularExpression, .caseInsensitive]), "\(file.name): \(text)")
            }
        }
    }

    private func renderedCleanupCopy(lang: String) -> [String] {
        let previous = appLanguageOverride
        defer { appLanguageOverride = previous }
        appLanguageOverride = lang
        return CleanupText.allCases.map { $0.text() }
            + CleanupSourceID.allCases.map { CleanupText.sectionTitle($0) }
            + [
                CleanupText.recommendedSummary("2 GB"),
                CleanupText.appCacheDetail(apps: 2, openApps: 1),
                CleanupText.closeApp("Safari"),
                CleanupText.toolCacheTitle("npm"),
                CleanupText.doneMessage(freed: 0, estimated: 2_000_000, trashed: 1),
                CleanupModel.confirmationTitle(copies: true, rows: true, trash: true, total: 2_000_000),
                CleanupModel.confirmationTitle(copies: false, rows: false, trash: true, total: nil)
            ]
    }

    /// Also audits messages behind error paths that are hard to trigger with fixtures.
    private func cleanupCopy() throws -> [(name: String, pairs: [(english: String, spanish: String)], unpaired: Set<String>)] {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Cala")
        let sources = try fm.contentsOfDirectory(atPath: root.appendingPathComponent("CleanupSources").path)
            .filter { $0.hasSuffix(".swift") }.map { "CleanupSources/" + $0 }
        let files = sources + [
            "Cleanup.swift", "CleanupRules.swift", "CleanupSource.swift", "CleanupFS.swift",
            "CleanupEngine.swift", "CleanupBackups.swift", "WorktreeMainProject.swift", "WorktreeCleanupCore.swift"
        ]
        // Matches a quoted Swift string, including interpolation with nested calls or quoted text.
        let quoted = #""(?:[^"\\\n]|\\\((?:[^()"\n]|\([^()\n]*\)|"(?:[^"\\]|\\.)*")*\)|\\.)*""#
        let literal = try NSRegularExpression(pattern: quoted)
        let call = #"\b(?:tx|calendarText)\("#
        let tuple = #"|^\s*\(|\breturn \("#
        let firstOfThree = "(?:" + quoted + #"|WorktreeCleanupCore\.tag(?:Git|File))\s*,\s*(?="# + quoted + #"\s*,)"#
        let tail = #"\s*(?:"# + firstOfThree + ")?(" + quoted + #")\s*,\s*("# + quoted + ")"
        return try files.map { file in
            let usesTranslationTuples = file == "Cleanup.swift" || file == "CleanupRules.swift"
            let pair = try NSRegularExpression(pattern: "(?m)(?:" + call + (usesTranslationTuples ? tuple : "") + ")" + tail)
            let raw = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            let source = raw.split(separator: "\n", omittingEmptySubsequences: false)
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
            let sourceRange = NSRange(source.startIndex..., in: source)
            func value(_ range: NSRange) -> String {
                let string = (source as NSString).substring(with: range)
                return String(string.dropFirst().dropLast())
            }
            let matches = pair.matches(in: source, range: sourceRange)
            let covered = Set(matches.flatMap { [$0.range(at: 1), $0.range(at: 2)] })
            let unpaired = literal.matches(in: source, range: sourceRange)
                .filter { !covered.contains($0.range) }.map { value($0.range) }
            let translations = matches.map { (english: value($0.range(at: 1)), spanish: value($0.range(at: 2))) }
            XCTAssertFalse(translations.isEmpty, file)
            return (file, translations, Set(unpaired))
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
