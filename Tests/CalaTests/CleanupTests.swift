import XCTest
import SwiftUI
@testable import Cala

final class CleanupTests: XCTestCase {
    func testRescanWorktreesAfter10Min() {
        let now = Date(timeIntervalSince1970: 10_000)
        XCTAssertEqual(CleanupScanScope.onOpen(lastWorktreeScan: nil, now: now, force: false), [.worktrees, .sources, .trash])
        XCTAssertEqual(CleanupScanScope.onOpen(lastWorktreeScan: now - 599, now: now, force: false), [.sources, .trash])
        XCTAssertEqual(CleanupScanScope.onOpen(lastWorktreeScan: now - 600, now: now, force: false), [.worktrees, .sources, .trash])
    }

    func testExplicitRescanRefreshesEveryCategory() {
        let now = Date()
        XCTAssertEqual(CleanupScanScope.onOpen(lastWorktreeScan: now, now: now, force: true), [.worktrees, .sources, .trash])
    }

    func testRemovalOnlyScansAffectedCachesAndTrash() {
        XCTAssertEqual(CleanupScanScope.afterRemoval(sources: true, trash: false), [.sources])
        XCTAssertEqual(CleanupScanScope.afterRemoval(sources: false, trash: true), [.trash])
        XCTAssertEqual(CleanupScanScope.afterRemoval(sources: true, trash: true), [.sources, .trash])
        XCTAssertEqual(CleanupScanScope.afterRemoval(sources: false, trash: false), [])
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
        try sb.write("next.config.js", "module.exports = {}")
        try sb.write(".git/info/exclude", ".next/\n")
        try sb.commit("Next project")
        let parent = sb.base + "/parent", a = parent + "/.work-copies/wt/a", b = parent + "/.work-copies/wt/b"
        let locked = sb.base + "/locked"
        try sb.addWorktree(parent, branch: "feat-parent")
        try sb.addWorktree(a, branch: "feat-a")
        try sb.addWorktree(b, branch: "feat-b")
        try sb.addWorktree(locked, branch: "feat-locked")
        try sb.git(["worktree", "lock", "--reason", "agent running", locked])
        try sb.write(".next/cache/output", "output", in: a)
        try sb.write("Sources/Feature.swift", "func feature() -> Int {\n    42\n}\n", in: b)
        try sb.write("Sources/App.swift", "func a() -> Int { 2 }\n", in: b)
        return (sb, wtReal(parent), wtReal(a), wtReal(b), wtReal(locked))
    }

    private func tempLog(_ sb: WTSandbox) -> URL { URL(fileURLWithPath: sb.base + "/trashed-worktrees.json") }

    func testNestedGroupRowsChoicesAndTrashForUnsavedWork() throws {
        let f = try nestedFixture()
        var inventory = WorktreeInventory()
        inventory.add(WorktreeCleanupCore.scan(repoRoot: f.sb.repo, busyDirs: []), busyKnown: true)
        XCTAssertTrue(inventory.problems.isEmpty, "\(inventory.problems)")
        XCTAssertEqual(Set(inventory.rows.map(\.id)), [f.parent, f.locked], "only top-level worktrees are rows")
        let parent = try XCTUnwrap(inventory.rows.first { $0.id == f.parent })
        let locked = try XCTUnwrap(inventory.rows.first { $0.id == f.locked })
        let a = try XCTUnwrap(parent.node.children.first { $0.path == f.a })
        let b = try XCTUnwrap(parent.node.children.first { $0.path == f.b })

        // States and texts, in plain Spanish.
        XCTAssertEqual(parent.node.verdict, .cleanMerged)
        XCTAssertEqual(parent.verdict, .unique, "an inner worktree with unique changes makes the group unique")
        XCTAssertEqual(WorktreeText.state(locked.node, mainBranch: "main"), "Protegida · no se toca (agent running)")
        XCTAssertEqual(WorktreeText.state(parent.node, mainBranch: "main"), "Tiene trabajo sin guardar: 2 archivos")
        XCTAssertEqual(WorktreeText.state(parent.node, mainBranch: "main", group: false), "Se puede borrar · su trabajo ya está en main")
        XCTAssertEqual(WorktreeText.state(a, mainBranch: "main"), "Se puede borrar · solo tiene archivos que se regeneran")
        XCTAssertEqual(WorktreeText.reason(parent.node, mainBranch: "main"), "Copia interna b: Tiene trabajo sin guardar: 2 archivos")
        let detailB = WorktreeDetail.make(b, mainBranch: "main")
        XCTAssertEqual(detailB.uniqueTotal?.hasPrefix("Sin guardar: 2 archivos · +"), true, "\(String(describing: detailB.uniqueTotal))")
        XCTAssertEqual(detailB.changes.map(\.label), ["sin guardar", "sin guardar"])
        XCTAssertTrue(detailB.branch.hasPrefix("Rama feat-b · en main · sin remoto"), detailB.branch)
        XCTAssertEqual(WorktreeDetail.make(a, mainBranch: "main").changes.map(\.label), ["se regenera"])

        // Choices: a locked copy offers nothing; unsaved work only goes to the Trash.
        XCTAssertEqual(WorktreeText.options(locked).map(\.action), [.none])
        XCTAssertEqual(WorktreeText.options(parent).map(\.action), [.none, .delete])
        XCTAssertEqual(WorktreeText.options(parent).last?.label, "Mover copia a la Papelera", "nothing to free now: no size")
        let model = CleanupModel()
        model.worktrees = inventory.rows
        model.setAction(locked.id, .delete)
        model.setAction(parent.id, .empty)
        XCTAssertEqual(model.actions, [:], "a locked copy and an action a copy does not allow are ignored")
        model.markDeletable(now: Date().addingTimeInterval(2 * 86400))
        XCTAssertEqual(model.actions, [:], "“mark the ones that can be deleted” never picks unsaved work or blocked copies")
        model.setAction(parent.id, .delete)
        let plan = model.worktreePlan
        XCTAssertEqual(plan.trash.map(\.id), [parent.id])
        XCTAssertTrue(plan.delete.isEmpty && plan.empty.isEmpty)
        XCTAssertEqual(plan.orders, [[f.a, f.b, f.parent]], "inner worktrees go first, the parent last")
        let lines = plan.confirmationLines()
        XCTAssertEqual(lines.first, "Van a la Papelera (puedes recuperarlas desde la Papelera):")
        XCTAssertTrue(lines.contains { $0.hasPrefix("• repo / parent") && $0.hasSuffix("— Tiene trabajo sin guardar: 2 archivos") }, "\(lines)")
        XCTAssertEqual(plan.notes(trashAutoEmpties: { false }), [CleanupText.movedCopiesToTrash.text(),
                                      "Mientras esté en la Papelera, su rama sigue reservada para ella; si la recuperas, vuelve a funcionar."])

        // Run: the unsaved copy goes to the Trash, the others are removed with git, and Cala remembers it.
        let log = tempLog(f.sb)
        let outcome = WorktreeRemoval.run(plan, busyDirs: [], trash: WTCases.trasher(f.sb), trashLog: log)
        XCTAssertEqual(outcome.problems, [])
        XCTAssertEqual(outcome.removed, [parent.id])
        XCTAssertEqual(outcome.trashed, 1, "only the copy with unsaved work goes to the Trash")
        for path in [f.parent, f.a, f.b] { XCTAssertFalse(wtExists(path), "\(path) should have left its place") }
        let inTrash = try XCTUnwrap(WTCases.trashed(f.sb, "b"))
        XCTAssertEqual(WTCases.text(inTrash + "/Sources/Feature.swift"), "func feature() -> Int {\n    42\n}\n")
        XCTAssertNil(WTCases.trashed(f.sb, "a"), "a copy without unsaved work is deleted, not trashed")
        XCTAssertTrue(wtExists(f.locked), "the locked worktree stays")
        let records = WorktreeTrashLog.load(log)
        XCTAssertEqual(records.map(\.path), [f.b])
        XCTAssertEqual(records.first?.trashPath, inTrash)
        let branches = try f.sb.branches()
        for name in ["feat-parent", "feat-a", "feat-b", "feat-locked", "main"] { XCTAssertTrue(branches.contains(name), "branch \(name) must survive") }

        // The entry git keeps for it says “In the Trash” instead of offering to clean it, while it is there.
        var after = WorktreeInventory()
        after.add(WorktreeCleanupCore.scan(repoRoot: f.sb.repo, busyDirs: []), busyKnown: true, trashed: records)
        let entry = try XCTUnwrap(after.orphans.first { $0.entry.path == f.b })
        XCTAssertTrue(entry.inTrash)
        XCTAssertTrue(entry.entry.trashLocked)
        XCTAssertFalse(entry.leftTrash)
        XCTAssertFalse(entry.entry.onUnmountedVolume, "its parent copy is gone, but that is not a disconnected disk")
        XCTAssertEqual(WorktreeInventory.liveTrashRecords(records, scannedRepos: [f.sb.repo], orphans: after.orphans), records)
        XCTAssertEqual(WorktreeInventory.liveTrashRecords(records, scannedRepos: [f.sb.repo], orphans: []), records, "the copy in Trash still has its record even if Git forgets it")
        try FileManager.default.removeItem(atPath: inTrash)   // the user emptied the Trash
        var emptied = WorktreeInventory()
        emptied.add(WorktreeCleanupCore.scan(repoRoot: f.sb.repo, busyDirs: []), busyKnown: true, trashed: records)
        let left = try XCTUnwrap(emptied.orphans.first { $0.entry.path == f.b })
        XCTAssertFalse(left.inTrash, "gone from the Trash: it can be cleaned")
        XCTAssertTrue(left.leftTrash)
        XCTAssertEqual(WorktreeCleanupCore.prune([left.entry], repoRoot: f.sb.repo)[left.entry.path], .some(nil))
        XCTAssertTrue(try f.sb.git(["worktree", "list", "--porcelain"]).contains("feat-b") == false, "the branch is free again")

        // Optional render of the expanded rows (set CALA_RENDER_DIR to keep the PNG).
        if let dir = ProcessInfo.processInfo.environment["CALA_RENDER_DIR"] {
            MainActor.assumeIsolated {
                var shown = parent
                shown.deleteBytes = 1_400_000_000
                let view = Card {
                    WorktreeGroupRow(row: locked, subtitle: "repo · feat-locked", action: .constant(.none), enabled: true, open: .constant(false))
                    RowDivider()
                    WorktreeGroupRow(row: shown, subtitle: "repo · feat-parent · incluye 2 copias internas", action: .constant(.delete),
                                     enabled: true, open: .constant(true), openChildren: true)
                }
                .padding(20).frame(width: 760).background(Color(nsColor: .windowBackgroundColor))
                let renderer = ImageRenderer(content: view)
                renderer.scale = 2
                if let tiff = renderer.nsImage?.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                   let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("worktree-rows.png"))
                }
            }
        }
    }

    /// A copy with unsaved work and an npm install: its dependencies are emptied first, then the rest goes to the Trash.
    func testTrashPreservesDependenciesWithTheWork() throws {
        let sb = try WTSandbox()
        try sb.write("package.json", "{\"name\":\"app\"}\n")
        try sb.write("package-lock.json", "{}\n")
        try sb.commit("node project")
        let wt = sb.base + "/w"
        try sb.addWorktree(wt, branch: "w")
        try WTCases.npmInstall(sb, in: wt)
        try sb.write("Sources/Work.swift", "let unsaved = 1\n", in: wt)
        var inventory = WorktreeInventory()
        inventory.add(WorktreeCleanupCore.scan(repoRoot: sb.repo, busyDirs: []), busyKnown: true)
        var row = try XCTUnwrap(inventory.rows.first)
        XCTAssertEqual(row.verdict, .unique)
        XCTAssertTrue(row.regenerable.isEmpty)
        row.emptyBytes = 60_000_000
        let plan = WorktreePlan.make([row], actions: [row.id: .delete])
        XCTAssertEqual(plan.trash.map(\.id), [row.id])
        XCTAssertTrue(plan.roots.isEmpty)
        XCTAssertFalse(plan.notes().contains(CleanupText.dependenciesReinstall.text()))
        let log = tempLog(sb)
        let outcome = WorktreeRemoval.run(plan, busyDirs: [], trash: { path in
            let intent = try XCTUnwrap(WorktreeTrashLog.load(log).first)
            XCTAssertEqual(intent.path, path)
            XCTAssertEqual(intent.identity, WorktreeDirectoryID.read(path))
            XCTAssertNil(intent.trashPath)
            _ = WorktreeCleanupCore.scan(repoRoot: sb.repo, busyDirs: [])
            XCTAssertTrue(WTCases.listEntry(sb, wt).contains("locked"))
            return try WTCases.trasher(sb)(path)
        }, trashLog: log)
        XCTAssertEqual(outcome.problems, [])
        XCTAssertEqual(outcome.trashed, 1)
        let inTrash = try XCTUnwrap(WTCases.trashed(sb, "w"))
        XCTAssertEqual(WTCases.text(inTrash + "/Sources/Work.swift"), "let unsaved = 1\n", "the work is in the Trash")
        XCTAssertTrue(wtExists(inTrash + "/node_modules/pkg/index.js"))
        XCTAssertTrue(wtExists(inTrash + "/package.json"))
    }

    /// Emptying through the plan keeps the copy, its code and its changes.
    func testEmptyPlanKeepsTheCopy() throws {
        let sb = try WTSandbox()
        try sb.write(".git/info/exclude", ".build/\n")
        try sb.write("Package.swift", "// swift")
        try sb.commit("node project")
        let wt = sb.base + "/w"
        try sb.addWorktree(wt, branch: "w")
        try WTCases.buildCache(sb, in: wt)
        try sb.write("README.md", "# edited\n", in: wt)
        var inventory = WorktreeInventory()
        inventory.add(WorktreeCleanupCore.scan(repoRoot: sb.repo, busyDirs: []), busyKnown: true)
        var row = try XCTUnwrap(inventory.rows.first)
        row.emptyBytes = 120_000_000
        XCTAssertTrue(row.canEmpty)
        let plan = WorktreePlan.make([row], actions: [row.id: .empty])
        XCTAssertEqual(plan.empty.map(\.id), [row.id])
        XCTAssertEqual(plan.confirmationLines().first, "Se vacían dependencias y cachés (el código y los cambios no se tocan):")
        let outcome = WorktreeRemoval.run(plan, busyDirs: [], trashLog: tempLog(sb))
        XCTAssertEqual(outcome.problems, [])
        XCTAssertEqual(outcome.emptied, [row.id])
        XCTAssertFalse(wtExists(wt + "/.build"))
        XCTAssertEqual(WTCases.text(wt + "/README.md"), "# edited\n")
        XCTAssertTrue(try sb.worktreePaths().contains(wtReal(wt)))
    }

    func testUnreadableProcessListMakesEveryWorktreeInUse() throws {
        let f = try nestedFixture()
        var inventory = WorktreeInventory()
        inventory.add(WorktreeCleanupCore.scan(repoRoot: f.sb.repo, busyDirs: nil), busyKnown: false)
        XCTAssertTrue(inventory.rows.allSatisfy { WorktreeText.options($0).map(\.action) == [.none] })
        let parent = try XCTUnwrap(inventory.rows.first { $0.id == f.parent })
        XCTAssertEqual(parent.verdict, .busy)
        XCTAssertEqual(WorktreeText.state(parent.node, mainBranch: "main"), "En uso ahora · no se toca")
        XCTAssertEqual(inventory.rows.first { $0.id == f.locked }?.verdict, .locked, "locked stays locked")
        // The core refuses too: nothing is removed.
        let refused = WorktreeRemoval.run(WorktreePlan(trash: [parent]), busyDirs: nil, trash: WTCases.trasher(f.sb), trashLog: tempLog(f.sb))
        XCTAssertEqual(refused.removed, [])
        XCTAssertTrue(wtExists(f.parent))
    }

    // Fix 5: lsof unreadable at deletion time, even for a row that looked idle: nothing removed, a translated error.
    func testFix5UnknownBusyAtDeletionRemovesNothingAndSaysWhy() throws {
        let f = try nestedFixture()
        var inventory = WorktreeInventory()
        inventory.add(WorktreeCleanupCore.scan(repoRoot: f.sb.repo, busyDirs: []), busyKnown: true)
        let parent = try XCTUnwrap(inventory.rows.first { $0.id == f.parent })
        let outcome = WorktreeRemoval.run(WorktreePlan(trash: [parent]), busyDirs: nil, trash: WTCases.trasher(f.sb), trashLog: tempLog(f.sb))
        XCTAssertEqual(outcome.removed, [])
        XCTAssertEqual(outcome.trashed, 0)
        XCTAssertEqual(outcome.problems, ["Cala no pudo comprobar qué carpetas están en uso, así que no se borró nada. Vuelve a intentarlo."])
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

    func testToolFailuresUseTheAppLanguage() {
        XCTAssertEqual(WorktreeText.core("wt: [git] fatal: 'wt' is a locked working tree, in use"),
                       "wt: Git no pudo completar la operación.")
        XCTAssertEqual(WorktreeText.core("[file] You don’t have permission."),
                       "No se pudo completar la operación con archivos.")
        XCTAssertEqual(WorktreeText.core("could not read a folder (secret)"), "no se pudo leer una carpeta (secret)")
        XCTAssertEqual(WorktreeText.core("wt: another repository inside (/x/locked)"), "wt: otro proyecto dentro (/x/locked)")
        XCTAssertEqual(WorktreeText.core("wt: has unsaved work; it can only go to the Trash"), "wt: tiene trabajo sin guardar; solo puede ir a la Papelera")
        XCTAssertEqual(WorktreeText.prunableReason("gitdir file points to non-existent location"), "Su carpeta ya no existe")
        XCTAssertEqual(WorktreeText.prunableReason("something new"), "Git marcó esta copia para quitarla.")
        appLanguageOverride = "en"
        XCTAssertEqual(WorktreeText.core("wt: [git] No se pudo abrir la carpeta."),
                       "wt: Git could not complete the operation.")
    }

    private func row(_ name: String, verdict: WorktreeVerdict, branch: String = "b", activity: Date? = nil,
                     regenerable: [String] = [], emptyBytes: Int64? = nil) -> WorktreeRow {
        var n = WorktreeNode(path: "/x/" + name, branch: branch, head: "abc", locked: false, detached: false)
        n.verdict = verdict; n.groupVerdict = verdict; n.inMain = true
        n.lastActivity = activity
        n.regenerable = regenerable.map { WorktreeRegenerableDir(path: "/x/" + name + "/" + $0, kind: $0) }
        if verdict == .unique {
            n.changes = [WorktreeFileChange(path: "f.swift", status: "M", kind: .unique, matchedRef: nil, added: 1, removed: 0, bytes: 5)]
        }
        return WorktreeRow(repoRoot: "/x/repo", mainBranch: "main", node: n, deleteBytes: 1024, emptyBytes: emptyBytes)
    }

    // Fix 13: the confirmation never cuts a copy that goes to the Trash, however long the list.
    func testFix13ConfirmationListsEveryTrashedCopy() {
        let safe = (1...20).map { row("safe\($0)", verdict: .cleanMerged) }
        let unique = (1...3).map { row("unique\($0)", verdict: .unique) }
        let actions = Dictionary(uniqueKeysWithValues: (safe + unique).map { ($0.id, WorktreeAction.delete) })
        let plan = WorktreePlan.make(safe + unique, actions: actions)
        XCTAssertEqual(plan.delete.count, 20)
        XCTAssertEqual(plan.trash.count, 3)
        let lines = plan.confirmationLines(others: ["Chrome (1 MB)"], limit: 8)
        XCTAssertEqual(lines.first, "Se borran (su trabajo ya está guardado; las ramas se conservan):")
        XCTAssertTrue(lines.contains("• …y 12 más"), "\(lines)")
        for u in unique {
            XCTAssertTrue(lines.contains { $0.contains("repo / " + u.name) && $0.contains("Tiene trabajo sin guardar: 1 archivo") }, "\(u.name) missing: \(lines)")
        }
        XCTAssertTrue(lines.contains("Van a la Papelera (puedes recuperarlas desde la Papelera):"))
        XCTAssertEqual(lines.suffix(2), ["También se vacía:", "• Chrome (1 MB)"])
    }

    // Fix 13 and 14: no main branch means no "merged" text; a clean branch only kept locally says so.
    func testFix14CleanBranchNotInMainNorRemoteSaysItIsKept() throws {
        let sb = try WTSandbox()
        try sb.git(["branch", "-m", "main", "develop"])
        let wt = sb.base + "/dev"
        try sb.addWorktree(wt, branch: "feature", from: "develop")
        let scan = WorktreeCleanupCore.scan(repoRoot: sb.repo, busyDirs: [])
        let node = try XCTUnwrap(WTCases.find(scan, wt))
        XCTAssertEqual(WorktreeText.state(node, mainBranch: scan.mainBranch), "Se puede borrar · no tiene cambios (la rama se conserva)")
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
        XCTAssertEqual(WorktreeText.core("wt: locked"), "wt: protegida")
        XCTAssertEqual(WorktreeText.core("wt: the worktree changed since it was checked; scan again"),
                       "wt: la copia cambió desde que se revisó; vuelve a analizar")
        XCTAssertEqual(WorktreeText.core("[git] fatal: bad object"), "Git no pudo completar la operación.")
        var broken = WorktreeNode(path: "/x/w", branch: "w", head: "abc", locked: false, detached: false)
        broken.verdict = .error("folder is missing"); broken.groupVerdict = broken.verdict
        XCTAssertEqual(WorktreeText.state(broken, mainBranch: "main"), "No se pudo revisar · no se toca: falta la carpeta")
        var foreign = broken
        foreign.verdict = .foreignNested("/x/w/vendor/lib"); foreign.groupVerdict = foreign.verdict
        XCTAssertEqual(WorktreeText.state(foreign, mainBranch: "main"), "Tiene otro proyecto dentro · no se toca")
        XCTAssertEqual(WorktreeText.sizeNote, "Los tamaños son aproximados (≈). No cuentan las dependencias que se comparten con otros proyectos.")
    }

    // Activity: a copy someone worked in during the last 24 hours says so and the "mark" buttons skip it; it can still
    // be chosen by hand.
    func testRecentActivitySkipsBulkMarking() {
        let now = Date()
        let active = row("active", verdict: .cleanMerged, activity: now.addingTimeInterval(-20 * 60), regenerable: ["node_modules"], emptyBytes: 80_000_000)
        let hours = row("hours", verdict: .clean, activity: now.addingTimeInterval(-3 * 3600))
        let idle = row("idle", verdict: .disposable, activity: now.addingTimeInterval(-3 * 86400))
        let cache = row("cache", verdict: .unique, activity: now.addingTimeInterval(-3 * 86400), regenerable: ["node_modules"], emptyBytes: 80_000_000)
        let small = row("small", verdict: .clean, activity: now.addingTimeInterval(-3 * 86400), regenerable: [".next"], emptyBytes: 49_999_999)
        XCTAssertEqual(WorktreeText.activeTag(active, now: now), "Activa hace 20 min")
        XCTAssertEqual(WorktreeText.activeTag(hours, now: now), "Activa hace 3 h")
        XCTAssertNil(WorktreeText.activeTag(idle, now: now))
        let model = CleanupModel()
        model.worktrees = [active, hours, idle, cache, small]
        model.markDeletable(now: now)
        XCTAssertEqual(model.actions, [idle.id: .delete, small.id: .delete], "active copies and unsaved work are not marked")
        model.markEmptiable(now: now)
        XCTAssertEqual(model.actions, [idle.id: .delete, small.id: .delete, cache.id: .empty],
                       "only copies without a choice, idle, with at least 50 MB to free")
        model.setAction(active.id, .delete)
        model.setAction(hours.id, .delete)
        XCTAssertEqual(model.actions[active.id], .delete, "an active copy can still be chosen by hand")
        XCTAssertFalse(small.canEmpty, "under 50 MB the option is hidden")
        XCTAssertEqual(WorktreeText.options(small).map(\.action), [.none, .delete])
        XCTAssertEqual(WorktreeText.options(cache).map(\.label),
                       ["Nada", "Vaciar dependencias y cachés (≈ \(diskBytes(80_000_000)))", "Mover copia a la Papelera"],
                       "the physical copy remains in Trash")
        XCTAssertEqual(WorktreeText.options(idle).last?.label, "Borrar copia (≈ \(diskBytes(1024)))")
    }

    // Sizes: the selection is measured as one set of folders, never as a sum, and a folder inside another counts once.
    func testSelectionTotalMeasuresTheUnionOnce() {
        let del = row("del", verdict: .cleanMerged, regenerable: ["node_modules"], emptyBytes: 90_000_000)
        let emp = row("emp", verdict: .clean, regenerable: ["node_modules", ".next"], emptyBytes: 90_000_000)
        let tr = row("tr", verdict: .unique, regenerable: ["node_modules"], emptyBytes: 90_000_000)
        let plan = WorktreePlan.make([del, emp, tr], actions: [del.id: .delete, emp.id: .empty, tr.id: .delete])
        XCTAssertEqual(plan.roots, ["/x/del", "/x/emp/.next", "/x/emp/node_modules"])
        var calls: [[String]] = []
        let total = plan.estimatedBytes { roots in calls.append(roots); return 777 }
        XCTAssertEqual(total, 777)
        XCTAssertEqual(calls, [plan.roots], "one measurement of the whole set")
        XCTAssertEqual(WorktreeSizing.union(["/x/a/node_modules", "/x/a", "/x/ab", "/x/a"]), ["/x/a", "/x/ab"])
        XCTAssertEqual(WorktreePlan().estimatedBytes { _ in XCTFail("nothing to measure"); return 1 }, 0)

        let saved = WorktreeSizing.estimate
        defer { WorktreeSizing.estimate = saved }
        WorktreeSizing.estimate = { roots in Int64(roots.count) * 1_000_000 }
        let model = CleanupModel()
        model.worktrees = [del, emp, tr]
        model.actions = [del.id: .delete, emp.id: .empty]
        let deadline = Date().addingTimeInterval(5)
        while model.selectionBytes == nil && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertEqual(model.selectionBytes, 3_000_000, "measured together through the injected estimate")
    }

    func testTrashCheckboxDisabledWithTrashCopies() {
        let copy = row("unique", verdict: .unique)
        let model = CleanupModel()
        model.worktrees = [copy]
        model.trashCount = 2
        model.setSelected(CleanupModel.trashID, true)
        XCTAssertTrue(model.trashSelected)

        model.setAction(copy.id, .delete)

        XCTAssertFalse(model.trashCheckboxEnabled)
        XCTAssertFalse(model.selected.contains(CleanupModel.trashID))
        XCTAssertEqual(model.trashNotice, CleanupText.trashConflict)
        model.setSelected(CleanupModel.trashID, true)
        XCTAssertFalse(model.trashSelected)
        model.setAction(copy.id, .none)
        XCTAssertTrue(model.trashCheckboxEnabled)
        XCTAssertNil(model.trashNotice)
    }

    func testRemoveSelectedNeverEmptiesTrashWithTrashCopies() {
        let copy = row("unique", verdict: .unique)
        let model = CleanupModel()
        model.worktrees = [copy]
        model.trashCount = 2
        model.setAction(copy.id, .delete)
        // Simulate a stale checkbox selection. Even a failed move must prevent emptying the Trash.
        model.selected.insert(CleanupModel.trashID)
        model.emptyTrash = { done in
            XCTFail("An approved move to the Trash must keep the Trash intact")
            done(true)
        }
        let completed = expectation(description: "finished")
        model.removeSelected(confirm: { _, lines, _ in
            XCTAssertTrue(lines.contains { $0.contains(copy.name) })
            XCTAssertFalse(lines.contains { $0.contains("Papelera (2 elementos)") })
            return true
        }, runWorktrees: { plan in
            XCTAssertEqual(plan.trash, [copy])
            return .init(problems: ["Move failed"])
        }, diskInfo: { nil }, finished: { completed.fulfill() })
        wait(for: [completed], timeout: 2)
    }

    func testRemoveSelectedRechecksTrashAfterMovingACopy() {
        let copy = row("clean", verdict: .cleanMerged)
        let model = CleanupModel()
        model.worktrees = [copy]
        model.trashCount = 2
        model.setAction(copy.id, .delete)
        model.setSelected(CleanupModel.trashID, true)
        let deadline = Date().addingTimeInterval(2)
        while model.selectionBytes == nil && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        model.emptyTrash = { done in
            XCTFail("A copy just went to the Trash")
            done(true)
        }
        let completed = expectation(description: "finished")
        model.removeSelected(confirm: { _, lines, _ in
            XCTAssertTrue(lines.contains { $0.contains("Papelera (2 elementos)") })
            return true
        }, runWorktrees: { plan in
            XCTAssertTrue(plan.trash.isEmpty)
            return .init(trashed: 1)
        }, diskInfo: { nil }, finished: { completed.fulfill() })
        wait(for: [completed], timeout: 2)
    }

    func testRowSizesArrivingDoNotRemeasureSelection() {
        let previous = WorktreeSizing.estimate
        defer { WorktreeSizing.estimate = previous }
        let measured = expectation(description: "initial selection")
        let measuredAgain = expectation(description: "measurement after row size updates")
        measuredAgain.isInverted = true
        let lock = NSLock()
        var calls = 0
        WorktreeSizing.estimate = { _ in
            lock.withLock {
                calls += 1
                if calls == 1 { measured.fulfill() } else { measuredAgain.fulfill() }
            }
            return 2_000_000
        }
        let model = CleanupModel()
        model.worktrees = (0..<50).map { row("copy-\($0)", verdict: .cleanMerged) }
        model.setAction(model.worktrees[0].id, .delete)
        wait(for: [measured], timeout: 2)
        let deadline = Date().addingTimeInterval(2)
        while model.selectionBytes == nil && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        for index in model.worktrees.indices {
            model.worktrees[index].deleteBytes = 2_000_000
            model.worktrees[index].emptyBytes = 1_000_000
        }
        XCTAssertEqual(model.selectionBytes, 2_000_000, "displaying row sizes must keep the settled estimate")
        wait(for: [measuredAgain], timeout: 0.4)
    }

    func testTrashConfirmationListsOmittedFilesAndAutomaticDeletion() {
        var copy = row("unique", verdict: .unique)
        copy.node.changes += [
            .init(path: ".env", status: "!!", kind: .unique, matchedRef: nil, added: 0, removed: 0, bytes: 4),
            .init(path: "large.bin", status: "??", kind: .unique, matchedRef: nil, added: 0, removed: 0,
                  bytes: CleanupLimits.snapshotMaxFile + 1),
            .init(path: "new.txt", status: "??", kind: .unique, matchedRef: nil, added: 0, removed: 0, bytes: 4)
        ]
        let plan = WorktreePlan.make([copy], actions: [copy.id: .delete])
        let notes = plan.notes(trashAutoEmpties: { true })
        XCTAssertTrue(notes.contains { $0.hasPrefix("Solo quedan en la Papelera") })
        XCTAssertTrue(notes.contains("• .env"))
        XCTAssertTrue(notes.contains("• large.bin"))
        XCTAssertFalse(notes.contains("• new.txt"))
        XCTAssertTrue(notes.contains(CleanupText.autoEmptyTrash))
    }

    func testConfirmationTitleAndDoneMessage() {
        XCTAssertEqual(CleanupModel.confirmationTitle(copies: true, rows: false, trash: false, total: 1_200_000_000),
                       "¿Liberar ≈ \(diskBytes(1_200_000_000))?")
        XCTAssertEqual(CleanupModel.confirmationTitle(copies: true, rows: false, trash: false, total: nil), "¿Liberar espacio?")
        XCTAssertEqual(CleanupModel.confirmationTitle(copies: false, rows: false, trash: true, total: nil), "¿Vaciar la Papelera?")
        let message = CleanupText.doneMessage(freed: 1_000, estimated: 10_000, trashed: 2)
        XCTAssertTrue(message.hasPrefix("Listo: liberados \(diskBytes(1_000)) (estimado \(diskBytes(10_000)))."))
        XCTAssertTrue(message.contains(CleanupText.movedCopiesToTrash.text()))
        XCTAssertTrue(message.contains(CleanupText.localSnapshots.text()))
    }

    // Busy: every path lsof reports (working folders and open files), once each; sockets and pipes are not paths.
    func testLsofOutputGivesOpenPaths() {
        let out = "p123\nfcwd\nn/Users/me/wt\nf12\nn/Users/me/wt/node_modules/.vite/deps.lock\nf13\nnlocalhost:3000->x\nf14\nn/tmp/x (deleted)\nf15\nn/Users/me/wt\n"
        XCTAssertEqual(Cleanup.busyPaths(from: (0, Data(out.utf8), "")), ["/Users/me/wt", "/Users/me/wt/node_modules/.vite/deps.lock", "/tmp/x"])
    }

    func testLsofRejectsWarningsTruncationFailuresAndTimeouts() {
        let complete = Data("p123\nR1\nfcwd\nn/tmp/fixture\n".utf8)
        XCTAssertEqual(Cleanup.busyPaths(from: (0, complete, "")), ["/tmp/fixture"])
        XCTAssertNil(Cleanup.busyPaths(from: (0, Data(complete.dropLast()), "")))
        XCTAssertNil(Cleanup.busyPaths(from: (0, complete, "Output may be incomplete")))
        XCTAssertNil(Cleanup.busyPaths(from: (0, complete, ""), required: [123], expectedDescriptors: [123: [4]]),
                     "the process cwd is visible but an open file is missing")
        XCTAssertEqual(Cleanup.busyPaths(from: (0, complete, ""), required: [123], scanPIDs: [123]), [])
        XCTAssertNil(Cleanup.busyPaths(from: (1, complete, "")))
        XCTAssertNil(Cleanup.busyPaths(from: (-1, complete, "timed out")))
    }

    func testRunningAppsSnapshotReadsOnMainFromACleanupWorker() {
        let app = RunningAppInfo(bundleID: "example.app", name: "Example", executableName: nil)
        XCTAssertEqual(CleanupModel.runningAppsOnMain {
            XCTAssertTrue(Thread.isMainThread)
            return [app]
        }, [app])
        let completed = expectation(description: "running apps refreshed")
        DispatchQueue.global().async {
            let snapshot = CleanupModel.runningAppsOnMain {
                XCTAssertTrue(Thread.isMainThread)
                return [app]
            }
            XCTAssertEqual(snapshot, [app])
            completed.fulfill()
        }
        wait(for: [completed], timeout: 2)
    }

    // An entry Cala locked for the Trash with no record of where it went counts as in the Trash (never offered).
    func testTrashLockedEntryWithoutRecordIsInTheTrash() {
        var e = WorktreePrunable(path: "/x/w", reason: "in the Trash", adminDir: "/x/repo/.git/worktrees/w", onUnmountedVolume: false)
        e.trashLocked = true
        var inv = WorktreeInventory()
        inv.add(WorktreeRepoScan(repoRoot: "/x/repo", mainBranch: "main", roots: [], prunable: [e]), busyKnown: true)
        XCTAssertEqual(inv.orphans.first?.inTrash, true)
        let model = CleanupModel()
        model.orphans = inv.orphans
        XCTAssertTrue(model.hasTrashedCopies, "a Git lock must also trigger the permanent-deletion warning")
        XCTAssertEqual(WorktreeText.prunableReason("in the Trash"), "Cala la movió a la Papelera")
        let gone = WorktreeTrashRecord(path: "/x/w", repo: "/x/repo", trashPath: "/nonexistent-" + UUID().uuidString, date: Date())
        XCTAssertEqual(WorktreeTrashLog.inTrash("/x/w", records: [gone]), false)
        XCTAssertNil(WorktreeTrashLog.inTrash("/x/other", records: [gone]))
    }

    // HIGH 2: names lsof escapes are decoded (ñ, é, a backslash, a space), and Cala's own processes are left out.
    func testLsofRetainsDescendantPathsAndRequiresEveryLivePID() {
        let out = "p10\nR1\nfcwd\nn/Users/me/Se\\xc3\\xb1al proyecto/Dise\\xc3\\xb1o \\xc3\\xa9 x\\\\y\n"
            + "p20\nR10\nfcwd\nn/Users/me/child\np30\nR20\nf3\nn/Users/me/grandchild\np40\nR1\nf4\nn/Users/me/Señal raw/a.txt\n"
        XCTAssertEqual(Cleanup.busyPaths(from: (0, Data(out.utf8), "")),
                       ["/Users/me/Señal proyecto/Diseño é x\\y", "/Users/me/child", "/Users/me/grandchild", "/Users/me/Señal raw/a.txt"])
        XCTAssertEqual(Cleanup.busyPaths(from: (0, Data(out.utf8), ""), scanPIDs: [10]),
                       ["/Users/me/child", "/Users/me/grandchild", "/Users/me/Señal raw/a.txt"])
        XCTAssertNil(Cleanup.busyPaths(from: (0, Data(out.utf8), ""), required: [10, 20, 30, 40, 50]),
                     "a silent omission of another user's PID blocks cleanup")
    }

    // MEDIUM 7: the list of open files is read again before each copy.
    func testBusyIsCheckedAgainBeforeEachCopy() throws {
        let sb = try WTSandbox()
        try sb.write(".git/info/exclude", ".build/\n")
        try sb.write("Package.swift", "// swift")
        try sb.commit("node project")
        let one = sb.base + "/one", two = sb.base + "/two"
        for (p, b) in [(one, "one"), (two, "two")] { try sb.addWorktree(p, branch: b); try WTCases.buildCache(sb, in: p) }
        var inventory = WorktreeInventory()
        inventory.add(WorktreeCleanupCore.scan(repoRoot: sb.repo, busyDirs: []), busyKnown: true)
        let rows = inventory.rows.sorted { $0.id < $1.id }.map { r -> WorktreeRow in var r = r; r.emptyBytes = 60_000_000; return r }
        XCTAssertEqual(rows.map(\.name), ["one", "two"])
        let plan = WorktreePlan.make(rows, actions: [rows[0].id: .empty, rows[1].id: .empty])
        var calls = 0
        let outcome = WorktreeRemoval.run(plan, busy: {
            calls += 1
            return calls == 1 ? [] : [wtReal(two) + "/.build/debug/app.o"]   // a program opened it meanwhile
        }, trashLog: URL(fileURLWithPath: sb.base + "/log.json"))
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(outcome.emptied, [rows[0].id])
        XCTAssertEqual(outcome.problems.count, 1, "\(outcome.problems)")
        XCTAssertTrue(wtExists(two + "/.build/debug/app.o"), "the copy in use is untouched")
        XCTAssertFalse(wtExists(one + "/.build"))
    }

    // Low: the trashed-copies file is changed by one writer at a time.
    func testTrashLogWritesAreSerialized() {
        let url = URL(fileURLWithPath: NSTemporaryDirectory() + "cala-trash-log-" + UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        DispatchQueue.concurrentPerform(iterations: 40) { i in
            try? WorktreeTrashLog.add(WorktreeTrashRecord(path: "/x/\(i)", repo: "/x", trashPath: nil, date: Date()), to: url)
        }
        XCTAssertEqual(Set(WorktreeTrashLog.load(url).map(\.path)), Set((0..<40).map { "/x/\($0)" }))
    }

    // The "clean this record?" dialog for a copy that left the Trash asks to put it back first if it was taken out.
    func testCleanDialogForACopyThatLeftTheTrash() {
        var e = WorktreePrunable(path: "/x/w", reason: "in the Trash", adminDir: "/x/repo/.git/worktrees/w", onUnmountedVolume: false)
        e.trashLocked = true
        let left = WorktreeOrphanEntry(repoRoot: "/x/repo", entry: e, inTrash: false)
        XCTAssertTrue(left.leftTrash)
        XCTAssertTrue(CleanupModel.pruneLines(left).contains("Si la sacaste de la Papelera, devuélvela primero a su lugar original."))
        let plain = WorktreeOrphanEntry(repoRoot: "/x/repo", entry: WorktreePrunable(path: "/x/v", reason: "prunable", adminDir: "", onUnmountedVolume: false))
        XCTAssertFalse(CleanupModel.pruneLines(plain).contains { $0.hasPrefix("Si la sacaste") })
        XCTAssertEqual(WorktreeText.core("w: node_modules: could not be emptied completely; the copy was not moved to the Trash (Operation not permitted)"),
                       "w: node_modules: no se pudo vaciar del todo; la copia no se movió a la Papelera (Operation not permitted)")
    }
}

extension CleanupTests {
    func testUnreadableTrashJournalStopsMoveAndKeepsExistingRecord() throws {
        let sb = try WTSandbox(), wt = sb.base + "/copy"
        let log = tempLog(sb)
        try Data("broken journal".utf8).write(to: log)
        try sb.addWorktree(wt, branch: "copy")
        try sb.write("draft", "keep", in: wt)
        let row = WorktreeRow(repoRoot: sb.repo, mainBranch: "main", node: try WTCases.node(sb, wt))
        let outcome = WorktreeRemoval.run(.init(trash: [row]), busyDirs: [], trash: { _ in
            XCTFail("move must wait for a durable record"); return nil
        }, trashLog: log)
        XCTAssertEqual(outcome.trashed, 0)
        XCTAssertFalse(outcome.problems.isEmpty)
        XCTAssertEqual(WTCases.text(wt + "/draft"), "keep")
        XCTAssertEqual(try String(contentsOf: log), "broken journal")
        XCTAssertFalse(WTCases.listEntry(sb, wt).contains("locked"))
    }
}
