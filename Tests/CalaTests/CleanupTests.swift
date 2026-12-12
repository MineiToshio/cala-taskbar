import XCTest
import AppKit
@testable import Cala

final class CleanupTests: XCTestCase {
    func testStaleTrashSelectionCannotConfirmAnEmptying() {
        let model = CleanupModel()
        model.setSelected("__trash", true)
        XCTAssertTrue(model.selected.isEmpty)
        model.selected.insert("__trash")
        model.removeSelected(confirm: { _, _, _ in XCTFail("No executable selection"); return false })
    }

    func testRemoveSelectedNeverEmptiesTrashWithTrashCopies() throws {
        let sb = try WTSandbox(), path = sb.base + "/finished"
        try sb.addWorktree(path, branch: "finished")
        let copy = WorktreeRow(repoRoot: sb.repo, mainBranch: "main", node: try WTCases.node(sb, path), deleteBytes: 1024)
        let model = CleanupModel()
        model.worktrees = [copy]
        model.setAction(copy.id, .delete)
        model.selected.insert("__trash")
        let completed = expectation(description: "finished")
        model.removeSelected(confirm: { title, lines, button in
            XCTAssertEqual(title, "¿Mover a la Papelera?")
            XCTAssertEqual(lines, ["Van a la Papelera: 1 worktree (\(diskBytes(1024)))."])
            XCTAssertEqual(button, "Mover a la Papelera")
            return true
        }, runWorktrees: { plan in
            XCTAssertEqual(plan.trash, [copy])
            XCTAssertTrue(plan.empty.isEmpty)
            return .init(problems: ["Move failed"])
        }, finished: { completed.fulfill() })
        wait(for: [completed], timeout: 2)
        XCTAssertEqual(model.result?.freed, 0)
        XCTAssertEqual(model.result?.trashed, 0)
        XCTAssertEqual(model.result?.skipped, 1)
        XCTAssertTrue(wtExists(path))
    }

    func testButtonEnablesWithMeasuredCheckedRowWhileAnotherRowIsPending() {
        let model = CleanupModel()
        let measured = CleanupRow(id: "xcode:derived-data", source: .xcode, title: "Xcode", detail: "",
                                  safety: .safe, recognized: true, autoMarkable: true,
                                  estimate: .init(bytes: 200_000_000, kind: .exact), operation: .emptyContents(roots: ["/test"], keep: []))
        var pending = CleanupRow(id: "toolCaches:go-build", source: .toolCaches, title: "Go", detail: "",
                                 safety: .safe, recognized: true, autoMarkable: true,
                                 estimate: .init(bytes: 300_000_000, kind: .exact), isMeasuring: true, operation: .commands([]))
        XCTAssertEqual(model.review.cards.map(\.place), CleanupReview.Place.allCases)
        XCTAssertTrue(model.review.cards.allSatisfy(\.updating))
        model.rows = [pending]
        model.restoreChoices()
        XCTAssertFalse(model.canRemove)
        model.rows = [measured, pending]
        model.restoreChoices()
        XCTAssertTrue(model.calculating)
        XCTAssertTrue(model.canRemove)
        XCTAssertEqual(model.selectedRows.map(\.id), [measured.id])
        XCTAssertEqual(model.summary.freed, 200_000_000)
        pending.isMeasuring = false
        model.rows[1] = pending
        model.restoreChoices()
        XCTAssertEqual(model.selectedRows.map(\.id), [measured.id, pending.id])
        XCTAssertEqual(model.summary.freed, 500_000_000)
    }

    func testUncheckedGroupStaysOffAsRowsFinishAndMixedShowsIndividualChoices() {
        for group in CleanupOfferGroup.allCases {
            let id: (Int) -> String
            let source: (Int) -> CleanupSourceID
            switch group {
            case .browsers: id = { "browsers:\($0)" }; source = { _ in .browsers }
            case .builds: id = { $0 == 0 ? "xcode:derived-data" : "toolCaches:go-build" }; source = { $0 == 0 ? .xcode : .toolCaches }
            case .downloads: id = { "toolCaches:download-\($0)" }; source = { _ in .toolCaches }
            case .projects: id = { "projects:\($0)" }; source = { _ in .projects }
            }
            let model = CleanupModel()
            let rows = (0...1).map { index in
                CleanupRow(id: id(index), source: source(index), title: "", detail: "",
                           safety: .safe, recognized: true, autoMarkable: true, projectName: "Project",
                           estimate: .init(bytes: 200_000_000, kind: .exact), isMeasuring: index == 1,
                           operation: group == .projects ? .moveToTrash(["/fixture/\(index)"]) : .commands([]))
            }
            model.rows = rows
            model.restoreChoices()
            model.setGroupSelected(group, true)
            XCTAssertEqual(model.groupSelection(group), .on)
            model.setGroupSelected(group, false)
            model.rows[1].isMeasuring = false
            model.restoreChoices()
            XCTAssertEqual(model.groupSelection(group), .off)
            XCTAssertTrue(model.selectedRows.isEmpty)

            model.setSelected(rows[1].id, true)
            model.restoreChoices()
            XCTAssertEqual(model.groupSelection(group), .mixed)
            XCTAssertEqual(model.selectedRows.map(\.id), [rows[1].id])
            model.setGroupSelected(group, false)
            XCTAssertEqual(model.groupSelection(group), .off)
            XCTAssertTrue(model.selectedRows.isEmpty)
        }
    }

    func testPendingJointTotalIsProvisionalAndUpperBoundsStaySeparate() {
        let model = CleanupModel()
        model.rows = [
            .init(id: "xcode:one", source: .xcode, title: "A", detail: "", measureRoots: ["/fixture/a"],
                  safety: .safe, recognized: true, autoMarkable: true, estimate: .init(bytes: 200_000_000, kind: .exact),
                  operation: .emptyContents(roots: ["/fixture/a"], keep: [])),
            .init(id: "xcode:two", source: .xcode, title: "B", detail: "", measureRoots: ["/fixture/b"],
                  safety: .safe, recognized: true, autoMarkable: true, estimate: .init(bytes: 300_000_000, kind: .exact),
                  operation: .emptyContents(roots: ["/fixture/b"], keep: [])),
            .init(id: "docker:cache", source: .docker, title: "Docker", detail: "",
                  safety: .review, recognized: true, autoMarkable: false, estimate: .init(bytes: 400_000_000, kind: .upTo),
                  operation: .commands([]))
        ]
        model.restoreChoices()
        model.setGroupSelected(.downloads, true)
        XCTAssertTrue(model.summary.isProvisional)
        XCTAssertEqual(model.summary.freed, 300_000_000)
        XCTAssertEqual(model.summary.estimatedFreed, 400_000_000)
        XCTAssertEqual(model.summary.progressTitle, "Puedes liberar al menos \(diskBytes(300_000_000))")
        XCTAssertEqual(model.summary.confirmation, "¿Liberar espacio?")
        let lines = CleanupModel.confirmationLines(model.selectedRows, worktrees: [], total: model.summary)
        XCTAssertTrue(lines.contains { $0.contains("mínimo provisional") })
        XCTAssertTrue(lines.contains { $0.contains(diskBytes(400_000_000)) })
        model.closeWindow()
    }

    func testClosingWindowCancelsJointMeasurementAndPreventsScan() {
        let started = expectation(description: "joint measurement started")
        let cancelled = expectation(description: "joint measurement cancelled")
        let estimator = CleanupSelectionEstimator { _ in
            started.fulfill()
            let deadline = Date().addingTimeInterval(3)
            while DiskEstimate.cancellation?() == false && Date() < deadline { Thread.sleep(forTimeInterval: 0.001) }
            if DiskEstimate.cancellation?() == true { cancelled.fulfill() }
            return 42
        }
        let model = CleanupModel(selectionEstimator: estimator)
        model.beginWindowSession()
        model.rows = ["/fixture/one", "/fixture/two"].map { path in
            .init(id: "xcode:" + path, source: .xcode, title: "", detail: "", measureRoots: [path],
                  safety: .safe, recognized: true, autoMarkable: true, estimate: .init(bytes: 200_000_000, kind: .exact),
                  operation: .emptyContents(roots: [path], keep: []))
        }
        model.restoreChoices()
        wait(for: [started], timeout: 3)
        model.closeWindow()
        model.scan(force: true)
        wait(for: [cancelled], timeout: 3)
        XCTAssertFalse(model.scanning)
        XCTAssertFalse(model.reviewing)
        XCTAssertEqual(model.selectionBytes, 0)
    }

    func testCleanupCompletionDoesNotRescanAClosedWindow() throws {
        let sb = try WTSandbox(), path = sb.base + "/finished"
        try sb.addWorktree(path, branch: "finished")
        let copy = WorktreeRow(repoRoot: sb.repo, mainBranch: "main", node: try WTCases.node(sb, path), deleteBytes: 1024)
        let model = CleanupModel()
        model.beginWindowSession()
        model.worktrees = [copy]
        model.setAction(copy.id, .delete)

        let release = DispatchSemaphore(value: 0)
        let completed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in model.result != nil }, object: nil)
        model.removeSelected(confirm: { _, _, _ in true }, runWorktrees: { plan in
            XCTAssertEqual(plan.trash.map(\.id), [path])
            XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
            return .init()
        })
        XCTAssertTrue(model.working)
        model.closeWindow()
        release.signal()
        wait(for: [completed], timeout: 5)
        XCTAssertFalse(model.working)
        XCTAssertFalse(model.scanning)
        XCTAssertTrue(wtExists(path))
    }

    func testSpotlightCardDistinguishesFailureFromAnEmptySearch() {
        XCTAssertNil(CleanupReview.largeFileCard(.failed).sizeText)
        XCTAssertEqual(CleanupReview.largeFileCard(.failed).largeFileSearch, .failed)
        XCTAssertEqual(CleanupReview.largeFileCard(.empty).bytes, 0)
        XCTAssertEqual(CleanupReview.largeFileCard(.matches).largeFileSearch, .matches)
        XCTAssertNil(CleanupReview.largeFileCard(.matches).bytes)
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

        // States and texts, in plain Spanish.
        XCTAssertEqual(parent.node.verdict, .cleanMerged)
        XCTAssertEqual(parent.verdict, .unique, "an inner worktree with unique changes makes the group unique")
        XCTAssertEqual(locked.cleanupState, "En uso ahora")
        XCTAssertNotNil(parent.blockedReason)
        let model = CleanupModel()
        model.worktrees = inventory.rows
        model.setAction(parent.id, .delete)
        XCTAssertTrue(model.worktreePlan.isEmpty)
        XCTAssertTrue([f.a, f.b, f.parent].allSatisfy(wtExists))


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
        let log = tempLog(sb)
        let expectedBytes = DiskEstimate.reclaimable(roots: [wt])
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
        XCTAssertEqual(outcome.trashedBytes, expectedBytes)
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
        XCTAssertFalse(row.canEmpty)
        let plan = WorktreePlan.make([row], actions: [row.id: .empty])
        XCTAssertTrue(plan.isEmpty)
        let outcome = WorktreeRemoval.run(plan, busyDirs: [], trashLog: tempLog(sb))
        XCTAssertEqual(outcome.problems, [])
        XCTAssertTrue(outcome.emptied.isEmpty)
        XCTAssertTrue(wtExists(wt + "/.build"))
        XCTAssertEqual(WTCases.text(wt + "/README.md"), "# edited\n")
        XCTAssertTrue(try sb.worktreePaths().contains(wtReal(wt)))
    }

    func testUnreadableProcessListMakesEveryWorktreeInUse() throws {
        let f = try nestedFixture()
        var inventory = WorktreeInventory()
        inventory.add(WorktreeCleanupCore.scan(repoRoot: f.sb.repo, busyDirs: nil), busyKnown: false)
        XCTAssertTrue(inventory.rows.allSatisfy { !$0.finishedForCleanup })
        let parent = try XCTUnwrap(inventory.rows.first { $0.id == f.parent })
        XCTAssertEqual(parent.verdict, .busy)
        XCTAssertEqual(parent.cleanupState, "En uso ahora")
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
        XCTAssertEqual(outcome.problems, ["El worktree está en uso o no está disponible."])
        XCTAssertEqual(CleanupText.worktreeProblem("b: could not check which folders are in use"),
                       "b: no se pudo comprobar qué carpetas están en uso; no se borró nada")
        XCTAssertTrue([f.parent, f.a, f.b].allSatisfy(wtExists))
    }

    func testToolFailuresUseTheAppLanguage() {
        XCTAssertEqual(CleanupText.worktreeProblem("wt: [git] fatal: 'wt' is a locked working tree, in use"),
                       "wt: Git no pudo completar la operación.")
        XCTAssertEqual(CleanupText.worktreeProblem("[file] You don’t have permission."),
                       "No se pudo completar la operación con archivos.")
        XCTAssertEqual(CleanupText.worktreeProblem("could not read a folder (secret)"), "no se pudo leer una carpeta (secret)")
        XCTAssertEqual(CleanupText.worktreeProblem("wt: another repository inside (/x/locked)"), "wt: otro proyecto dentro (/x/locked)")
        XCTAssertEqual(CleanupText.worktreeProblem("wt: has unsaved work; it can only go to the Trash"), "wt: tiene trabajo sin guardar; solo puede ir a la Papelera")
        appLanguageOverride = "en"
        XCTAssertEqual(CleanupText.worktreeProblem("wt: [git] No se pudo abrir la carpeta."),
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

    func testCleanBranchWithoutLocalDefaultRequiresReview() throws {
        let sb = try WTSandbox()
        try sb.git(["branch", "-m", "main", "develop"])
        let wt = sb.base + "/dev"
        try sb.addWorktree(wt, branch: "feature", from: "develop")
        let scan = WorktreeCleanupCore.scan(repoRoot: sb.repo, busyDirs: [])
        let node = try XCTUnwrap(WTCases.find(scan, wt))
        let copy = WorktreeRow(repoRoot: sb.repo, mainBranch: scan.mainBranch, node: node)
        XCTAssertTrue(copy.finishedForCleanup)
        XCTAssertFalse(copy.preselectedForCleanup(now: .distantFuture))
        XCTAssertEqual(copy.cleanupState, "Sin integrar en main")
    }

    func testRepoErrorBecomesItsOwnRowAndCoreMessagesAreTranslated() {
        var inventory = WorktreeInventory()
        let missing = NSTemporaryDirectory() + "cala-missing-" + UUID().uuidString
        inventory.add(WorktreeCleanupCore.scan(repoRoot: missing, busyDirs: []), busyKnown: true)
        XCTAssertEqual(inventory.rows, [])
        XCTAssertEqual(inventory.problems.count, 1)
        XCTAssertEqual(CleanupText.worktreeProblem("wt: locked"), "wt: protegida")
        XCTAssertEqual(CleanupText.worktreeProblem("wt: the worktree changed since it was checked; scan again"),
                       "wt: la copia cambió desde que se revisó; vuelve a analizar")
        XCTAssertEqual(CleanupText.worktreeProblem("[git] fatal: bad object"), "Git no pudo completar la operación.")

    }

    // Sizes: the selection is measured as one set of folders, never as a sum, and a folder inside another counts once.
    func testSelectionTotalMeasuresTheUnionOnce() {
        let del = row("del", verdict: .cleanMerged, regenerable: ["node_modules"], emptyBytes: 90_000_000)
        let emp = row("emp", verdict: .clean, regenerable: ["node_modules", ".next"], emptyBytes: 90_000_000)
        let tr = row("tr", verdict: .unique, regenerable: ["node_modules"], emptyBytes: 90_000_000)
        let plan = WorktreePlan.make([del, emp, tr], actions: [del.id: .delete, emp.id: .empty, tr.id: .delete])
        XCTAssertEqual(plan.roots, ["/x/emp/.next", "/x/emp/node_modules"])
        var calls: [[String]] = []
        let total = plan.estimatedBytes { roots in calls.append(roots); return 777 }
        XCTAssertEqual(total, 777)
        XCTAssertEqual(calls, [plan.roots], "one measurement of the whole set")
        XCTAssertEqual(WorktreeSizing.union(["/x/a/node_modules", "/x/a", "/x/ab", "/x/a"]), ["/x/a", "/x/ab"])
        XCTAssertEqual(WorktreePlan().estimatedBytes { _ in XCTFail("nothing to measure"); return 1 }, 0)


    }

    // Busy: every path lsof reports (working folders and open files), once each; sockets and pipes are not paths.
    func testCleanupTotalsSeparatePermanentDeletionAndTrash() {
        let model = CleanupModel()
        let permanent = CleanupRow(id: "docker:cache", source: .docker, title: "Docker", detail: "",
            safety: .review, recognized: true, autoMarkable: false,
            estimate: .init(bytes: 500_000_000, kind: .reported), operation: .commands([]))
        let project = CleanupRow(id: "projects:one", source: .projects, title: "One", detail: "",
            safety: .review, recognized: true, autoMarkable: false, projectName: "One",
            estimate: .init(bytes: 300_000_000, kind: .reported), operation: .moveToTrash(["/one/node_modules"]))
        model.rows = [permanent, project]
        model.setSelected([permanent, project], true)
        XCTAssertEqual(model.summary, .init(freed: 0, trashed: 300_000_000, hasPermanent: true, hasTrash: true,
                                           estimatedFreed: 500_000_000))
        let lines = CleanupModel.confirmationLines(model.selectedRows, worktrees: [], total: model.summary)
        XCTAssertEqual(lines, [
            "Espacio adicional estimado de \(diskBytes(500_000_000))",
            "Se borrarán descargas guardadas por tus herramientas. Esos archivos se volverán a crear cuando hagan falta.",
            "Van a la Papelera: Descargas de tus proyectos (\(diskBytes(300_000_000)))."
        ])
        XCTAssertEqual(model.summary.trashLine, "· y \(diskBytes(300_000_000)) más irán a la Papelera")
        model.setSelected([permanent], false)
        XCTAssertEqual(model.summary.button, CleanupWindowText.move)
        XCTAssertEqual(model.summary.freed, 0)
    }

    func testConfirmationTitleAndDoneMessage() {
        let summary = CleanupSummary(freed: 1_200_000_000, trashed: 2_000_000_000, hasPermanent: true, hasTrash: true)
        let planned = diskBytes(summary.freed)
        let result = CleanupResult(freed: 1_000_000_000, trashed: summary.trashed, openBrowsers: ["Chrome"], skipped: 1)
        XCTAssertEqual(summary.title, "Puedes liberar \(planned)")
        XCTAssertEqual(summary.button, "Liberar \(planned)")
        XCTAssertEqual(summary.confirmation, "¿Liberar \(planned)?")
        XCTAssertEqual(result.title, "Listo. Liberaste \(diskBytes(result.freed)).")
        XCTAssertEqual(result.notes.count, 3)
        appLanguageOverride = "en"
        XCTAssertEqual(summary.button, "Free up \(diskBytes(summary.freed))")
        XCTAssertEqual(result.title, "Done. You freed up \(diskBytes(result.freed)).")
    }

    func testProjectDisclosureUsesOnlyAnAggregateThreshold() {
        let model = CleanupModel()
        let projects = [99_000_000, 1_000_000, 4096].enumerated().map { index, bytes in
            CleanupRow(id: "projects:\(index)", source: .projects, title: "Project \(index)", detail: "",
                safety: .safe, recognized: true, autoMarkable: false, projectName: "Project \(index)",
                estimate: .init(bytes: Int64(bytes), kind: .exact), operation: .moveToTrash(["/fixture/\(index)"]))
        }
        model.rows = [projects[0], projects[2]]
        XCTAssertTrue(model.offers(.projects).isEmpty)
        model.rows = projects
        XCTAssertEqual(model.offers(.projects), projects)
        XCTAssertTrue(model.selectedRows.isEmpty)
        model.setSelected(projects[2].id, true)
        XCTAssertEqual(model.summary.trashed, 4096)
        XCTAssertEqual(model.summary.freed, 0)
    }

    func testConversationFilterOnlySelectsItsMatchingOffer() {
        let model = CleanupModel()
        model.rows = [AgentConversationFilter.olderThan30Days, .olderThan7Days].enumerated().map { index, option in
            .init(id: "agentHistory:\(index)", source: .agentHistory, title: "Conversations", detail: "",
                  safety: .review, recognized: true, autoMarkable: false, conversationFilter: option,
                  estimate: .init(bytes: Int64(index + 1) * 1_000_000, kind: .reported),
                  operation: .moveToTrash(["/some/session"]))
        }
        XCTAssertEqual(model.conversationFilter, .olderThan30Days)
        XCTAssertTrue(model.selectedRows.isEmpty)
        model.checkConversation(true)
        XCTAssertEqual(model.selectedRows.map(\.id), ["agentHistory:0"])
        model.chooseConversation(.olderThan7Days)
        XCTAssertEqual(model.selectedRows.map(\.id), ["agentHistory:1"])
        XCTAssertEqual(model.summary.trashed, 2_000_000)
    }

    func testMixedConversationOffersReportTrashAndPermanentSizesSeparately() {
        var claude = CleanupRow(id: "claude", source: .agentHistory, title: "Claude", detail: "",
            safety: .review, recognized: true, autoMarkable: false,
            estimate: .init(bytes: 6_000_000, kind: .exact), operation: .moveToTrash(["/test/claude"]))
        var codex = claude
        codex.paths = ["/test/codex"]
        codex.operation = .commands([])
        codex.estimate?.bytes = 4_000_000
        claude.paths = ["/test/claude"]
        let model = CleanupModel()
        model.rows = [.init(id: "agentHistory:olderThan30Days", source: .agentHistory, title: "Conversations", detail: "",
            paths: claude.paths + codex.paths, safety: .review, recognized: true, autoMarkable: false,
            conversationFilter: .olderThan30Days, estimate: .init(bytes: 10_000_000, kind: .exact),
            operation: .commands([]), conversationItems: [claude, codex])]
        model.checkConversation(true)
        XCTAssertEqual(model.summary, .init(freed: 4_000_000, trashed: 6_000_000, hasPermanent: true, hasTrash: true))
        let lines = CleanupModel.confirmationLines(model.selectedRows, worktrees: [], total: model.summary)
        XCTAssertEqual(lines.count, 2)
    }

    func testPrecheckIncludesRegisteredSiblingWorktreeMergedInLocalMain() throws {
        let sb = try WTSandbox()
        let managed = sb.repo + "/.claude/worktrees"
        let agent = managed + "/finished"
        let manual = sb.base + "/manual"
        try sb.addWorktree(agent, branch: "agent")
        try sb.addWorktree(manual, branch: "manual")
        try FileManager.default.createDirectory(atPath: managed + "/unregistered", withIntermediateDirectories: true)
        var inventory = WorktreeInventory()
        inventory.add(WorktreeCleanupCore.scan(repoRoot: sb.repo, busyDirs: []), busyKnown: true)
        let fixture = try CacheSourceFixture()
        let rows = inventory.agentCopies(codexHome: fixture.home, context: fixture.context())
        XCTAssertEqual(Set(rows.map(\.id)), [agent, manual])
        XCTAssertFalse(rows.contains { $0.id == sb.repo })
        let row = try XCTUnwrap(rows.first { $0.id == agent })
        let date = try XCTUnwrap(row.lastActivity)
        XCTAssertTrue(row.node.inMain)
        XCTAssertNotEqual(row.node.onRemote, true)
        XCTAssertEqual(row.cleanupState, "Usado hace poco")
        XCTAssertFalse(row.preselectedForCleanup(now: date + 86_399))
        XCTAssertFalse(row.preselectedForCleanup(now: date + 86_400))
        XCTAssertTrue(row.preselectedForCleanup(now: date + 86_401))
        let manualRow = try XCTUnwrap(inventory.rows.first { $0.id == manual })
        XCTAssertFalse(manualRow.preselectedForCleanup(now: .distantFuture))
    }

    func testWindowPinsIgnoredOnlyUnmergedAndDirtySiblingCopies() throws {
        let sb = try WTSandbox()
        let clean = sb.base + "/clean", pending = sb.base + "/pending", dirty = sb.base + "/dirty"
        for path in [clean, pending, dirty] { try sb.addWorktree(path, branch: (path as NSString).lastPathComponent) }
        try sb.write(".env.local", "private", in: clean)
        try sb.write("draft", "pending", in: pending)
        try sb.commit("unmerged", in: pending)
        try sb.git(["update-ref", "refs/remotes/origin/main", "pending"])
        try sb.write("draft", "new", in: dirty)
        try sb.write(".env.local", "ignored", in: dirty)
        let fixture = try CleanupShardFixture()
        defer { try? fixture.remove() }
        let ctx = fixture.context(projects: [.init(repoRoot: sb.repo, origins: [.userFolders])])
        let log = URL(fileURLWithPath: sb.base + "/trash.json")
        let scan = CleanupModel.scanRepos(ctx, engine: CleanupEngine(sources: [WorktreeMeasurementSource()]),
                                         logURL: log, readOnly: true)
        XCTAssertEqual(Set(scan.rows.map(\.id)), [clean, pending, dirty])
        XCTAssertTrue(scan.rows.allSatisfy { $0.finishedForCleanup && $0.node.trashInventory != nil })
        let safe = try XCTUnwrap(scan.rows.first { $0.id == clean })
        XCTAssertEqual(safe.verdict, .cleanMerged)
        XCTAssertTrue(safe.preselectedForCleanup(now: .distantFuture))
        let review = try XCTUnwrap(scan.rows.first { $0.id == pending })
        XCTAssertEqual(review.warning, "Sin integrar en main")
        XCTAssertFalse(review.preselectedForCleanup(now: .distantFuture))
        let copy = try XCTUnwrap(scan.rows.first { $0.id == dirty })
        XCTAssertEqual(copy.warning, "Cambios sin guardar")
        let moved = sb.base + "/trash-copy"
        let result = WorktreeRemoval.run(.init(trash: [copy]), usage: { _ in [] }, trash: {
            try FileManager.default.moveItem(atPath: $0, toPath: moved)
            return moved
        }, trashLog: log, finishedOnly: true)
        XCTAssertTrue(result.problems.isEmpty, result.problems.joined())
        XCTAssertEqual(try String(contentsOfFile: moved + "/.env.local"), "ignored")
        let ref = try XCTUnwrap(WTCases.calaRefs(sb).first)
        XCTAssertEqual(try sb.git(["show", ref + ":draft"]), "new")
    }

    func testLargeFileFallbackFindsAllVisibleFilesAtDecimalThreshold() throws {
        let fixture = try CleanupShardFixture()
        defer { try? fixture.remove() }
        let home = URL(fileURLWithPath: fixture.home)
        for name in ["one", "Downloads/two", "small", "Library/secret", ".hidden/large", "Example.app/large", "cloud.icloud"] {
            try fixture.write(Data(), at: name)
            let size: Int64 = name == "small" ? 999_999_999 : 1_000_000_000
            XCTAssertEqual(truncate(fixture.home + "/" + name, size), 0)
        }
        try FileManager.default.createSymbolicLink(atPath: fixture.home + "/alias", withDestinationPath: fixture.home + "/one")
        let results = CleanupLargeFiles.fallback(home: home, isCancelled: { false })
        XCTAssertEqual(Set(results.map { $0.url.lastPathComponent }), ["one", "two"])
        XCTAssertTrue(results.allSatisfy { $0.bytes == 1_000_000_000 })
        XCTAssertTrue(CleanupLargeFiles.fallback(home: home, entryLimit: 0, isCancelled: { false }).isEmpty)
        XCTAssertTrue(CleanupLargeFiles.fallback(home: home, seconds: 0, isCancelled: { false }).isEmpty)
        XCTAssertTrue(CleanupLargeFiles.fallback(home: home, isCancelled: { true }).isEmpty)
    }

    func testChoicesFollowIdentityAndResetOnNewWindow() throws {
        let sb = try WTSandbox()
        let path = sb.base + "/copy"
        try sb.addWorktree(path, branch: "first")
        let model = CleanupModel()
        let first = WorktreeRow(repoRoot: sb.repo, mainBranch: "main", node: try WTCases.node(sb, path), agentManaged: true)
        model.worktrees = [first]
        model.setAction(path, .delete)
        model.restoreChoices()
        XCTAssertEqual(model.actions[path], .delete)
        try sb.git(["worktree", "remove", path])
        try sb.addWorktree(path, branch: "second")
        let second = WorktreeRow(repoRoot: sb.repo, mainBranch: "main", node: try WTCases.node(sb, path), agentManaged: true)
        XCTAssertNotEqual(first.node.identity, second.node.identity)
        model.worktrees = [second]
        model.restoreChoices()
        XCTAssertNil(model.actions[path])
        model.setAction(path, .delete)
        model.chooseConversation(.allExceptOpen)
        model.beginWindowSession()
        model.worktrees = [second]
        model.restoreChoices()
        XCTAssertNil(model.actions[path])
        XCTAssertEqual(model.conversationFilter, .olderThan30Days)
        XCTAssertTrue(model.selected.isEmpty)
    }

    func testProgressiveWorktreePinsBeforeSelectionAndKeepsLateEmptyDirectory() throws {
        let sb = try WTSandbox()
        let path = sb.repo + "/.claude/worktrees/finished"
        try sb.addWorktree(path, branch: "finished")
        let fixture = try CleanupShardFixture()
        defer { try? fixture.remove() }
        let ctx = fixture.context(projects: [.init(repoRoot: sb.repo, origins: [.userFolders])])
        let engine = CleanupEngine(sources: [WorktreeMeasurementSource()])
        let log = URL(fileURLWithPath: sb.base + "/progressive-trash.json")
        var sawPreview = false
        let result = CleanupModel.scanRepos(ctx, engine: engine, logURL: log, readOnly: true) { _, rows in
            for row in rows {
                if row.checkingState { sawPreview = true }
                if row.finishedForCleanup {
                    XCTAssertNotNil(row.node.trashInventory)
                    XCTAssertFalse(row.measuringSize)
                    XCTAssertFalse(row.checkingState)
                }
            }
        }
        XCTAssertTrue(sawPreview)
        let row = try XCTUnwrap(result.rows.first)
        XCTAssertTrue(row.finishedForCleanup)
        XCTAssertEqual(row.id, path)
        let late = path + "/Sources/late-empty-directory"
        try FileManager.default.createDirectory(atPath: late, withIntermediateDirectories: false)
        XCTAssertEqual(try sb.git(["status", "--porcelain"], in: path), "")
        let outcome = WorktreeRemoval.run(.init(trash: [row]), usage: { _ in [] }, trash: { _ in
            XCTFail("A worktree whose inventory changed must stay in place")
            return nil
        }, trashLog: log, finishedOnly: true)
        XCTAssertTrue(outcome.removed.isEmpty)
        XCTAssertFalse(outcome.problems.isEmpty)
        XCTAssertTrue(wtExists(late))
    }

    func testWorktreeThatStopsBeingFinishedIsKept() throws {
        let sb = try WTSandbox(), path = sb.base + "/finished"
        try sb.write("project.txt", "new work")
        try sb.commit("Integrated work")
        try sb.addWorktree(path, branch: "finished")
        let node = try WTCases.node(sb, path)
        XCTAssertEqual(node.verdict, .cleanMerged)
        WorktreeCleanupCore.beforeRemoveHook = { _ in
            do { try sb.git(["update-ref", "refs/heads/main", "HEAD^"]) }
            catch { XCTFail("Could not update fixture branch: \(error)") }
        }
        defer { WorktreeCleanupCore.beforeRemoveHook = nil }
        let problem = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, trash: { _ in
            XCTFail("The worktree is no longer finished")
            return nil
        }, busyDirs: [], finishedOnly: true)
        XCTAssertNotNil(problem)
        XCTAssertTrue(wtExists(path))
    }

    func testReviewUsesAllocatedSizeAndIgnoresSymlinksAndPlaceholders() throws {
        let fixture = try CacheSourceFixture()
        let empty = try fixture.directory("folder")
        let file = try fixture.file("folder/file")
        try fixture.file("outside/file")
        try fixture.file("folder/.placeholder.icloud")
        try FileManager.default.createSymbolicLink(atPath: empty + "/link", withDestinationPath: fixture.home + "/outside")
        var info = stat()
        XCTAssertEqual(lstat(file, &info), 0)
        let measured = try XCTUnwrap(CleanupReview.allocatedSize(empty, token: .init()))
        XCTAssertEqual(measured.bytes, Int64(info.st_blocks) * 512)
        XCTAssertTrue(measured.hasEntries)
        XCTAssertFalse(measured.partial)
    }

    func testReviewCardsAreCappedWithSpotlightLast() {
        let cards: [CleanupReview.Card] = [
            .init(place: .downloads, bytes: 2), .init(place: .desktop, denied: true),
            .init(place: .trash, bytes: 3), .init(place: .movies, bytes: 5), .init(place: .largeFiles)
        ]
        XCTAssertEqual(CleanupReview.ordered(cards).map(\.place), [.movies, .trash, .downloads, .largeFiles])
        let home = URL(fileURLWithPath: "/home/test")
        let search = CleanupReview.searchPropertyList(query: CleanupReview.largeFilesQuery, scope: home)
        XCTAssertTrue(PropertyListSerialization.propertyList(search, isValidFor: .xml))
        XCTAssertEqual((search["RawQueryDict"] as? [String: Any])?["SearchScopes"] as? [String], [home.path])
    }

    func testWorktreeCheckboxRequiresFinishedAndKnownActivity() {
        let model = CleanupModel()
        let busy = row("busy", verdict: .busy, activity: Date())
        let unique = row("unique", verdict: .unique, activity: Date())
        let finished = row("finished", verdict: .cleanMerged, activity: Date())
        model.worktrees = [busy, unique, finished]
        for copy in model.worktrees { model.setAction(copy.id, .delete) }
        XCTAssertTrue(model.worktreePlan.isEmpty, "a name and verdict do not replace verified filesystem identity")
        XCTAssertTrue(WorktreeRow.isAgentCopy("/project/.claude/worktrees/task", repo: "/project", codexHome: "/codex"))
        XCTAssertTrue(WorktreeRow.isAgentCopy("/codex/worktrees/123/project", repo: "/project", codexHome: "/codex"))
        XCTAssertTrue(WorktreeRow.isAgentCopy("/project/worktrees/task", repo: "/project", codexHome: "/codex"))
        XCTAssertFalse(WorktreeRow.isAgentCopy("/project", repo: "/project", codexHome: "/codex"))
    }

    func testBusyCheckIsScopedToEachResource() throws {
        let fixture = try CacheSourceFixture()
        let idle = try fixture.directory("idle")
        let busy = try fixture.directory("in use")
        let file = try fixture.file("in use/á")
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: file))
        defer { try? handle.close() }
        XCTAssertEqual(Cleanup.busyPaths(for: busy), [busy])
        XCTAssertEqual(Cleanup.busyPaths(for: file), [file])
        XCTAssertNil(Cleanup.busyPaths(for: fixture.home + "/missing"))
        XCTAssertEqual(Cleanup.busyPaths(for: idle), [])
    }

    func testConfigurationPointsToProjectSearchInCalaMenu() throws {
        appLanguageOverride = "en"
        let menu = NSMenu()
        CleanupWindowController.shared.addMenuItems(to: menu)
        let title = CleanupWindowText.searchProjects
        XCTAssertNotNil(menu.item(withTitle: title))
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let guide = try String(contentsOf: repo.appendingPathComponent("docs/configuration.md"))
        XCTAssertTrue(guide.contains("**" + title + "** in the Cala menu"))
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
        let gone = WorktreeTrashRecord(path: "/x/w", repo: "/x/repo", trashPath: "/nonexistent-" + UUID().uuidString, date: Date())
        XCTAssertEqual(WorktreeTrashLog.inTrash("/x/w", records: [gone]), false)
        XCTAssertNil(WorktreeTrashLog.inTrash("/x/other", records: [gone]))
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
        let plan = WorktreePlan.make(rows, actions: [rows[0].id: .delete, rows[1].id: .delete])
        var calls = 0
        let outcome = WorktreeRemoval.run(plan, busy: {
            calls += 1
            return calls == 1 ? [] : [wtReal(two) + "/.build/debug/app.o"]   // a program opened it meanwhile
        }, trash: WTCases.trasher(sb), trashLog: URL(fileURLWithPath: sb.base + "/log.json"))
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(outcome.removed, [rows[0].id])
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

    func testMissingCopyOnlyListsItsRegistrationAndKeepsStagedData() throws {
        let sb = try WTSandbox(), wt = sb.base + "/leaf"
        try sb.addWorktree(wt, branch: "leaf")
        try sb.write("draft", "staged", in: wt)
        try sb.git(["add", "draft"], in: wt)
        let index = try WTCases.adminDir(sb, wt) + "/index"
        let before = try Data(contentsOf: URL(fileURLWithPath: index))
        try FileManager.default.moveItem(atPath: wt, toPath: wt + "-moved")
        let scan = WorktreeCleanupCore.scan(repoRoot: sb.repo, busyDirs: [])
        XCTAssertEqual(scan.prunable.map(\.path), [wt])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: index)), before)
        XCTAssertEqual(CleanupText.worktreeProblem("w: node_modules: could not be emptied completely; the copy was not moved to the Trash (Operation not permitted)"),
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
