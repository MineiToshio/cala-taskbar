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

    // Fix 5: lsof unreadable at deletion time, even for a row that looked idle: nothing removed, a translated error.
    func testFix5UnknownBusyAtDeletionRemovesNothingAndSaysWhy() throws {
        let f = try nestedFixture()
        var inventory = WorktreeInventory()
        inventory.add(WorktreeCleanupCore.scan(repoRoot: f.sb.repo, busyDirs: []), busyKnown: true)
        let parent = try XCTUnwrap(inventory.rows.first { $0.id == f.parent })
        let outcome = WorktreeRemoval.run(WorktreeRemovalPlan(rows: [parent]), decision: .backupAndRemove, backupEnabled: true,
                                          backupRoot: URL(fileURLWithPath: f.sb.base + "/backups"), busyDirs: nil)
        XCTAssertEqual(outcome.removed, [])
        XCTAssertEqual(outcome.backups, [])
        XCTAssertEqual(outcome.problems, ["Cala no pudo comprobar qué carpetas están en uso, así que no se quitó ningún worktree. Vuelve a intentarlo."])
        XCTAssertEqual(WorktreeText.core("b: could not check which folders are in use"),
                       "b: no se pudo comprobar qué carpetas están en uso; no se borró nada")
        XCTAssertTrue([f.parent, f.a, f.b].allSatisfy(wtExists))
    }

    // Fix 6: the orphan entry row says how many commits it keeps and where.
    func testFix6OrphanEntryTexts() {
        XCTAssertEqual(WorktreeText.orphanNote(2), "2 commits sin rama; se guardarán en refs/cala-backups")
        XCTAssertEqual(WorktreeText.orphanNote(1), "1 commit sin rama; se guardarán en refs/cala-backups")
    }

    // Fix 7: binaries and files over 8 MB show their size, not lines.
    func testFix7BinaryChangeShowsSize() {
        var big = WorktreeFileChange(path: "big.bin", status: "??", kind: .unique, matchedRef: nil, added: 0, removed: 0, bytes: 9_000_000)
        big.binary = true
        XCTAssertEqual(WorktreeText.lines(big), diskBytes(9_000_000))
        let text = WorktreeFileChange(path: "a.swift", status: "M", kind: .unique, matchedRef: nil, added: 3, removed: 1, bytes: 10)
        XCTAssertEqual(WorktreeText.lines(text), "+3 −1")
    }

    // Fix 12: git, tar and file system messages keep their words; only a translated label goes in front.
    func testFix12ToolMessagesAreLabelledNotReworded() {
        XCTAssertEqual(WorktreeText.core("wt: [git] fatal: 'wt' is a locked working tree, in use"),
                       "wt: Error de git: fatal: 'wt' is a locked working tree, in use")
        XCTAssertEqual(WorktreeText.core("wt: [tar] Cannot open: Permission denied"), "wt: Error de tar: Cannot open: Permission denied")
        XCTAssertEqual(WorktreeText.core("[file] You don’t have permission."), "Error de archivo: You don’t have permission.")
        XCTAssertEqual(WorktreeText.core("could not read a folder (secret)"), "no se pudo leer una carpeta (secret)")
        XCTAssertEqual(WorktreeText.core("wt: another repository inside (/x/locked)"), "wt: otro repositorio dentro (/x/locked)")
        XCTAssertEqual(WorktreeText.prunableReason("gitdir file points to non-existent location"), "Su carpeta ya no existe")
        XCTAssertEqual(WorktreeText.prunableReason("something new"), "something new")
    }

    private func row(_ name: String, verdict: WorktreeVerdict, branch: String = "b") -> WorktreeRow {
        var n = WorktreeNode(path: "/x/" + name, branch: branch, head: "abc", locked: false, detached: false)
        n.verdict = verdict; n.groupVerdict = verdict; n.inMain = true
        if verdict == .unique {
            n.changes = [WorktreeFileChange(path: "f.swift", status: "M", kind: .unique, matchedRef: nil, added: 1, removed: 0, bytes: 5)]
        }
        return WorktreeRow(repoRoot: "/x/repo", mainBranch: "main", node: n, bytes: 1024)
    }

    // Fix 13: the confirmation never cuts a worktree with unique changes, however long the list.
    func testFix13ConfirmationListsEveryUniqueWorktree() {
        let safe = (1...20).map { row("safe\($0)", verdict: .cleanMerged) }
        let unique = (1...3).map { row("unique\($0)", verdict: .unique) }
        let lines = WorktreeRemovalPlan(rows: safe + unique).confirmationLines(others: ["Chrome (1 MB)"], limit: 16)
        for u in unique {
            XCTAssertTrue(lines.contains { $0.contains("repo / " + u.name) }, "\(u.name) missing: \(lines)")
            XCTAssertTrue(lines.contains { $0.contains(u.name + ": se perdería sin respaldo") }, "\(u.name) loss missing: \(lines)")
        }
        XCTAssertEqual(lines.last, "• …y 11 líneas más", "\(lines)")
        XCTAssertEqual(lines.count, 17)
    }

    // Fix 13 and 14: no main branch means no "merged" text; a clean branch only kept locally says so.
    func testFix14CleanBranchNotInMainNorRemoteSaysItIsKept() throws {
        let sb = try WTSandbox()
        try sb.git(["branch", "-m", "main", "develop"])
        let wt = sb.base + "/dev"
        try sb.addWorktree(wt, branch: "feature", from: "develop")
        let scan = WorktreeCleanupCore.scan(repoRoot: sb.repo, busyDirs: [])
        let node = try XCTUnwrap(WTCases.find(scan, wt))
        XCTAssertEqual(WorktreeText.status(node.verdict, mainBranch: scan.mainBranch), "Sin cambios · la rama se conserva")
        XCTAssertTrue(WorktreeText.reason(node, mainBranch: scan.mainBranch)
            .hasSuffix("Su rama no está en \(scan.mainBranch) ni en el remoto (se conserva)"), WorktreeText.reason(node, mainBranch: scan.mainBranch))
        var merged = node
        merged.inMain = true
        merged.verdict = .cleanMerged
        XCTAssertFalse(WorktreeText.reason(merged, mainBranch: "main").contains("Su rama no está"))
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
        XCTAssertEqual(WorktreeText.core("[git] fatal: bad object"), "Error de git: fatal: bad object")
        XCTAssertEqual(WorktreeText.status(.error("folder is missing"), mainBranch: "main"), "falta la carpeta")
        XCTAssertEqual(WorktreeText.reclaimable(0).hasSuffix("liberables (estimado: los clones APFS pueden liberar menos)"), true)
    }
}
