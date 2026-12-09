import XCTest
import SwiftUI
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

    // MARK: Worktree rows on the new classifier (real `git init` repositories in a temporary folder)

    override func tearDown() {
        WTSandbox.cleanupAll()
        appLanguageOverride = savedLanguage
        super.tearDown()
    }

    private var savedLanguage: String?
    override func setUp() {
        super.setUp()
        savedLanguage = appLanguageOverride
        appLanguageOverride = "es"
    }

    /// Parent clean (merged) with a disposable and a unique inner worktree, plus a locked one.
    private func nestedFixture() throws -> (sb: WTSandbox, parent: String, a: String, b: String, locked: String) {
        let sb = try WTSandbox()
        let parent = sb.base + "/parent", a = parent + "/.pandacorp/run/wt/a", b = parent + "/.pandacorp/run/wt/b"
        let locked = sb.base + "/locked"
        try sb.addWorktree(parent, branch: "feat-parent")
        try sb.addWorktree(a, branch: "feat-a")
        try sb.addWorktree(b, branch: "feat-b")
        try sb.addWorktree(locked, branch: "feat-locked")
        try sb.git(["worktree", "lock", locked])
        try sb.write("node_modules/pkg/index.js", "module.exports = 1\n", in: a)
        try sb.write("Sources/Feature.swift", "func feature() -> Int {\n    42\n}\n", in: b)
        try sb.write("Sources/App.swift", "func a() -> Int { 2 }\n", in: b)
        return (sb, wtReal(parent), wtReal(a), wtReal(b), wtReal(locked))
    }

    func testNestedGroupRowsSelectionOrderAndBackedUpRemoval() throws {
        let f = try nestedFixture()
        var inventory = WorktreeInventory()
        inventory.add(WorktreeCleanupCore.scan(repoRoot: f.sb.repo, busyDirs: []), busyKnown: true)
        XCTAssertTrue(inventory.problems.isEmpty, "\(inventory.problems)")
        XCTAssertEqual(Set(inventory.rows.map(\.id)), [f.parent, f.locked], "only top-level worktrees are rows")
        let parent = try XCTUnwrap(inventory.rows.first { $0.id == f.parent })
        let locked = try XCTUnwrap(inventory.rows.first { $0.id == f.locked })
        let a = try XCTUnwrap(parent.node.children.first { $0.path == f.a })
        let b = try XCTUnwrap(parent.node.children.first { $0.path == f.b })

        // States and texts.
        XCTAssertEqual(parent.node.verdict, .cleanMerged)
        XCTAssertEqual(parent.verdict, .unique, "an inner worktree with unique changes makes the group unique")
        XCTAssertEqual(a.verdict, .disposable)
        XCTAssertEqual(b.verdict, .unique)
        XCTAssertEqual(locked.verdict, .locked)
        XCTAssertEqual(WorktreeText.status(locked.verdict, mainBranch: "main"), "Bloqueado · no se borra")
        XCTAssertEqual(WorktreeText.status(parent.verdict, mainBranch: "main"), "Cambios únicos")
        XCTAssertEqual(WorktreeText.status(parent.node.verdict, mainBranch: parent.mainBranch), "Fusionado en main · seguro")
        XCTAssertEqual(WorktreeText.status(a.verdict, mainBranch: "main"), "Solo config/generados · seguro")
        XCTAssertTrue(WorktreeText.reason(parent.node, mainBranch: "main").hasPrefix("Worktree interno b: 2 archivos y +"),
                      WorktreeText.reason(parent.node, mainBranch: "main"))
        let detailB = WorktreeDetail.make(b, mainBranch: "main")
        XCTAssertEqual(detailB.uniqueTotal?.hasPrefix("Únicos: 2 archivos · +"), true, "\(String(describing: detailB.uniqueTotal))")
        XCTAssertEqual(detailB.changes.map(\.label), ["único", "único"])
        XCTAssertTrue(detailB.branch.hasPrefix("Rama feat-b · en main · sin remoto"), detailB.branch)
        XCTAssertEqual(WorktreeDetail.make(a, mainBranch: "main").changes.map(\.label), ["generado"])

        // Selection: the locked group can never be ticked, the unique group can (and asks on deletion).
        XCTAssertEqual(WorktreeText.selectability(locked.verdict), .blocked)
        XCTAssertEqual(WorktreeText.selectability(parent.verdict), .confirm)
        let model = CleanupModel()
        model.worktrees = inventory.rows
        model.setWorktree(locked.id, selected: true)
        model.setWorktree(parent.id, selected: true)
        XCTAssertEqual(model.selected, [parent.id])
        model.selectSafe()
        XCTAssertEqual(model.selected, [parent.id], "“select safe ones” never picks unique or blocked groups")
        let plan = model.worktreePlan
        XCTAssertEqual(plan.rows.map(\.id), [parent.id])
        XCTAssertEqual(plan.unique.map(\.id), [parent.id])
        XCTAssertEqual(plan.orders, [[f.a, f.b, f.parent]], "inner worktrees go first, the parent last")
        XCTAssertTrue(plan.itemLines().contains { $0.contains("b: se perdería sin respaldo: 2 archivos") && $0.contains("rama feat-b en main, sin remoto") },
                      "\(plan.itemLines())")
        let backupRoot = URL(fileURLWithPath: f.sb.base + "/backups")
        XCTAssertTrue(plan.notes(backupEnabled: true, backupRoot: backupRoot).contains { $0.contains("Las ramas se conservan") })
        XCTAssertFalse(WorktreeRemoval.needsBackup(parent, decision: .removeWithoutBackup, backupEnabled: true))
        XCTAssertTrue(WorktreeRemoval.needsBackup(parent, decision: .backupAndRemove, backupEnabled: false))

        // Back up and delete.
        let outcome = WorktreeRemoval.run(plan, decision: .backupAndRemove, backupEnabled: true, backupRoot: backupRoot, busyDirs: [])
        XCTAssertEqual(outcome.problems, [])
        XCTAssertEqual(outcome.removed, [parent.id])
        XCTAssertEqual(outcome.backups.count, 1)
        for path in [f.parent, f.a, f.b] { XCTAssertFalse(wtExists(path), "\(path) should be removed") }
        XCTAssertTrue(wtExists(f.locked), "the locked worktree stays")
        let backup = try XCTUnwrap(outcome.backups.first)
        XCTAssertTrue(backup.path.hasPrefix(backupRoot.path))
        let files = WTCases.files(under: backup.path)
        XCTAssertTrue(files.contains { $0.hasSuffix(".untracked.tar") && WTCases.fileSize(backup.path + "/" + $0) > 0 }, "\(files)")
        XCTAssertTrue(files.contains { $0.hasSuffix(".diff") && WTCases.fileSize(backup.path + "/" + $0) > 0 }, "\(files)")
        XCTAssertTrue(files.contains { $0.hasSuffix(".info.txt") }, "\(files)")
        let branches = try f.sb.branches()
        for name in ["feat-parent", "feat-a", "feat-b", "feat-locked", "main"] { XCTAssertTrue(branches.contains(name), "branch \(name) must survive") }

        // Optional render of the expanded rows (set CALA_RENDER_DIR to keep the PNG).
        if let dir = ProcessInfo.processInfo.environment["CALA_RENDER_DIR"] {
            MainActor.assumeIsolated {
                let view = Card {
                    WorktreeGroupRow(row: locked, subtitle: "repo · feat-locked", isOn: .constant(false), enabled: false, open: .constant(false))
                    RowDivider()
                    WorktreeGroupRow(row: parent, subtitle: "repo · feat-parent · incluye 2 worktrees internos", isOn: .constant(true),
                                     enabled: true, open: .constant(true), openChildren: true)
                }
                .padding(20).frame(width: 720).background(Color(nsColor: .windowBackgroundColor))
                let renderer = ImageRenderer(content: view)
                renderer.scale = 2
                if let tiff = renderer.nsImage?.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                   let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("worktree-rows.png"))
                }
            }
        }
    }

    func testUnreadableProcessListMakesEveryWorktreeInUse() throws {
        let f = try nestedFixture()
        var inventory = WorktreeInventory()
        inventory.add(WorktreeCleanupCore.scan(repoRoot: f.sb.repo, busyDirs: nil), busyKnown: false)
        XCTAssertTrue(inventory.rows.allSatisfy { !WorktreeRemovalPlan.canSelect($0) })
        let parent = try XCTUnwrap(inventory.rows.first { $0.id == f.parent })
        XCTAssertEqual(parent.verdict, .busy)
        XCTAssertEqual(inventory.rows.first { $0.id == f.locked }?.verdict, .locked, "locked stays locked")
        // The core refuses too: nothing is removed.
        let refused = WorktreeRemoval.run(WorktreeRemovalPlan(rows: [parent]), decision: .backupAndRemove, backupEnabled: false,
                                          backupRoot: URL(fileURLWithPath: f.sb.base + "/backups"), busyDirs: nil)
        XCTAssertEqual(refused.removed, [])
        XCTAssertTrue(wtExists(f.parent))
    }

    func testRepoErrorBecomesItsOwnRowAndCoreMessagesAreTranslated() {
        var inventory = WorktreeInventory()
        let missing = NSTemporaryDirectory() + "cala-missing-" + UUID().uuidString
        inventory.add(WorktreeCleanupCore.scan(repoRoot: missing, busyDirs: []), busyKnown: true)
        XCTAssertEqual(inventory.rows, [])
        XCTAssertEqual(inventory.problems.count, 1)
        XCTAssertEqual(WorktreeText.core("wt: locked"), "wt: bloqueado")
        XCTAssertEqual(WorktreeText.core("wt: the worktree changed since it was checked; scan again"),
                       "wt: el worktree cambió desde que se comprobó; vuelve a analizar")
        XCTAssertEqual(WorktreeText.core("fatal: bad object"), "Error de git: fatal: bad object")
        XCTAssertEqual(WorktreeText.status(.error("folder is missing"), mainBranch: "main"), "falta la carpeta")
        XCTAssertEqual(WorktreeText.reclaimable(0).hasSuffix("liberables (estimado: los clones APFS pueden liberar menos)"), true)
    }
}
