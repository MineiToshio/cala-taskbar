import XCTest
import AppKit
@testable import Cala

final class CleanupTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        // Finishing a cleanup asks AppKit which app is in front.
        _ = NSApplication.shared
    }

    func testStaleTrashSelectionCannotConfirmAnEmptying() {
        let model = CleanupModel()
        model.setSelected("__trash", true)
        XCTAssertTrue(model.selected.isEmpty)
        model.selected.insert("__trash")
        XCTAssertNil(model.requestRemoval())
    }

    func testRemoveSelectedNeverEmptiesTrashWithTrashCopies() throws {
        let sb = try WTSandbox(), path = sb.base + "/finished"
        try sb.addWorktree(path, branch: "finished")
        var node = try WTCases.node(sb, path)
        node.lastActivity = Date(timeIntervalSinceNow: -172_800)
        let copy = WorktreeRow(repoRoot: sb.repo, mainBranch: "main", node: node, deleteBytes: 1024)
        let model = CleanupModel()
        model.filter = .all
        model.worktrees = [copy]
        model.setAction(copy.id, .delete)
        model.selected.insert("__trash")
        let completed = expectation(description: "finished")
        let confirmation = try XCTUnwrap(model.requestRemoval())
        XCTAssertEqual(confirmation.total.freed, 1024)
        XCTAssertEqual(confirmation.count, 1)
        // Progressive updates can change the live selection with the sheet open.
        model.actions.removeAll()
        XCTAssertEqual(model.confirmation?.total, confirmation.total)
        model.performRemoval(freeBytes: { 500 }, runWorktrees: { plan in
            XCTAssertEqual(plan.deletions, [copy])
            XCTAssertTrue(plan.empty.isEmpty)
            return .init(problems: ["Move failed"], deletedBytes: [path: 512])
        }, finished: { completed.fulfill() })
        wait(for: [completed], timeout: 2)
        XCTAssertEqual(model.result?.freed, 512)
        XCTAssertEqual(model.result?.skipped, 1)
        XCTAssertTrue(try XCTUnwrap(model.result).notes.contains("Move failed"))
        XCTAssertEqual(model.deletionProgress.value?.states[path],
                       .partial(.init(deletedFolders: [diskBytes(512)], keptFolders: ["Move failed"])))
        XCTAssertTrue(wtExists(path))
    }

    func testResultReportsWhatWasDeletedNotTheDiskChangeOrTheApprovedSize() throws {
        let sb = try WTSandbox(), path = sb.base + "/done"
        try sb.addWorktree(path, branch: "done")
        let model = CleanupModel()
        model.filter = .all
        let row = WorktreeRow(repoRoot: sb.repo, mainBranch: "main", node: try WTCases.node(sb, path), deleteBytes: 4096)
        model.worktrees = [row]
        model.setAction(row.id, .delete)
        XCTAssertNotNil(model.requestRemoval())
        let completed = expectation(description: "measured result")
        var readings: [Int64] = [10_000, 12_000]
        model.performRemoval(freeBytes: {
            XCTAssertFalse(Thread.isMainThread)
            return readings.removeFirst()
        }, runWorktrees: { _ in .init(removed: [row.id], deletedBytes: [row.id: 1024]) }, finished: { completed.fulfill() })
        wait(for: [completed], timeout: 3)
        XCTAssertEqual(model.result?.freed, 1024)
        XCTAssertEqual(model.deletionProgress.value?.completion?.diskChange, 2000)
        XCTAssertTrue(readings.isEmpty)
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

    func testUncheckedGroupStaysOffAsRowsFinishAndMixedShowsIndividualChoices() throws {
        let model = CleanupModel()
        let measured = offer("browsers:first", source: .browsers)
        var pending = offer("browsers:second", source: .browsers)
        pending.isMeasuring = true
        model.rows = [measured, pending]
        model.restoreChoices()
        let group = try XCTUnwrap(model.visibleSections.first)
        XCTAssertEqual(model.groupSelection(group), .mixed)
        model.toggleSelection(group)
        XCTAssertEqual(model.groupSelection(group), .on)
        XCTAssertFalse(model.canRemove)
        model.toggleSelection(group)
        model.rows[1].isMeasuring = false
        model.restoreChoices()

        let finished = try XCTUnwrap(model.visibleSections.first)
        XCTAssertEqual(model.groupSelection(finished), .off)
        model.setSelected(pending.id, true)
        model.restoreChoices()
        XCTAssertEqual(model.groupSelection(finished), .mixed)
        model.toggleSelection(finished)
        XCTAssertEqual(model.groupSelection(finished), .on)
        model.toggleSelection(finished)
        XCTAssertEqual(model.groupSelection(finished), .off)
    }

    private func offer(_ id: String, source: CleanupSourceID, warning: String? = nil,
                       filter: AgentConversationFilter? = nil, direct: Bool = false) -> CleanupRow {
        CleanupRow(id: id, source: source, title: id, detail: "", warning: warning,
                   safety: (filter?.isSafe ?? (warning == nil)) ? .safe : .review,
                   recognized: true, autoMarkable: filter == nil && warning == nil,
                   conversationFilter: filter, estimate: .init(bytes: 200_000_000, kind: .exact),
                   operation: direct ? .removeItems(["/fixture/" + id]) : .commands([]))
    }

    func testPendingJointTotalIsProvisionalAndUpperBoundsStaySeparate() {
        let model = CleanupModel()
        model.filter = .all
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
        model.setSelected("docker:cache", true)
        XCTAssertTrue(model.summary.isProvisional)
        XCTAssertEqual(model.summary.freed, 300_000_000)
        XCTAssertEqual(model.summary.estimatedFreed, 400_000_000)
        XCTAssertEqual(model.summary.title, "Liberas ≈ \(diskBytes(700_000_000))")
        XCTAssertNotNil(model.summary.provisionalLine)
        model.closeWindow()
    }

    func testSectionAndCheckAllSelectOpenBrowsersInBothFilters() throws {
        let apps = [RunningAppInfo(bundleID: "com.google.Chrome", name: "Chrome", executableName: nil)]
        let model = CleanupModel(runningApps: apps)
        var chrome = offer("browsers:chrome", source: .browsers)
        chrome.title = "Chrome"
        chrome.requiresClosedApps = ["com.google.chrome"]
        var secondChrome = offer("browsers:chrome:code:second", source: .browsers)
        secondChrome.title = chrome.title
        secondChrome.requiresClosedApps = chrome.requiresClosedApps
        var brave = offer("browsers:brave", source: .browsers)
        brave.title = "Brave"
        brave.requiresClosedApps = ["com.brave.Browser"]
        model.rows = [chrome, secondChrome, brave]
        model.restoreChoices()
        XCTAssertEqual(model.selected, [chrome.id, secondChrome.id, brave.id])
        for filter in CleanupFilter.allCases {
            model.filter = filter
            let section = try XCTUnwrap(model.visibleSections.first)
            XCTAssertEqual(section.id, "temporary")
            XCTAssertTrue(section.items.allSatisfy(model.canSelect))
            XCTAssertEqual(Set(section.children.map(\.title)), ["Chrome", "Brave"])
            let chromeGroup = try XCTUnwrap(section.children.first { $0.items.count == 2 })
            XCTAssertEqual(chromeGroup.detail, "Cala cerrará Chrome y lo volverá a abrir.")
            let pageCategory = try XCTUnwrap(chromeGroup.children.first)
            XCTAssertTrue(model.canToggle(chromeGroup))
            XCTAssertEqual(model.groupSelection(section), .on)
            model.toggleSelection(section)
            XCTAssertTrue(model.selected.isEmpty)
            model.toggleSelection(section)
            XCTAssertEqual(model.selected, [chrome.id, secondChrome.id, brave.id])
            XCTAssertEqual(model.groupSelection(section), .on)
            model.toggleSelection(section)
            XCTAssertTrue(model.selected.isEmpty)
            model.toggleSelection(pageCategory)
            XCTAssertEqual(model.selected, [chrome.id])
            XCTAssertEqual(model.groupSelection(chromeGroup), .mixed)
            model.toggleAllSelection()
            XCTAssertEqual(model.selected, [chrome.id, secondChrome.id, brave.id])
            XCTAssertEqual(model.filter, filter)
            model.toggleSelection(chromeGroup)
            XCTAssertEqual(model.selected, [brave.id])
            model.toggleSelection(chromeGroup)
        }
    }

    func testSafeOpenBrowsersArePreselectedAndListedInConfirmation() throws {
        let fixture = try CleanupShardFixture()
        defer { try? fixture.remove() }
        let browsers = [("Chrome", "com.google.chrome"), ("Brave", "com.brave.browser")]
        let apps = browsers.map { RunningAppInfo(bundleID: $0.1, name: $0.0, executableName: nil) }
        let model = CleanupModel(runningApps: apps, scanContext: fixture.context())
        model.rows = browsers.map { name, bundleID in
            var row = offer("browsers:" + name, source: .browsers, direct: true)
            row.title = name
            row.requiresClosedApps = [bundleID]
            return row
        }
        model.restoreChoices()
        XCTAssertEqual(model.selected, Set(model.rows.map(\.id)))
        let confirmation = try XCTUnwrap(model.requestRemoval())
        XCTAssertEqual(confirmation.count, model.selectionCount)
        XCTAssertTrue(confirmation.processQuitNotice?.contains("Brave, Chrome") == true)
    }

    func testPendingBrowserMarksStillRequireCancelAsDefaultWhenBrowserIsOpen() throws {
        let apps = [RunningAppInfo(bundleID: "com.google.Chrome", name: "Chrome", executableName: nil)]
        let fixture = try CleanupShardFixture()
        defer { try? fixture.remove() }
        for method in ["all", "group", "individual"] {
            let model = CleanupModel(runningApps: apps, scanContext: fixture.context())
            model.filter = .all
            var browser = offer("browsers:chrome", source: .browsers, direct: true)
            browser.isMeasuring = true
            model.rows = [browser]
            switch method {
            case "all": model.toggleAllSelection()
            case "group": model.toggleSelection(try XCTUnwrap(model.visibleSections.first))
            default: model.setSelected(browser.id, true)
            }
            XCTAssertEqual(model.selectionCount, 1)
            browser.isMeasuring = false
            browser.requiresClosedApps = ["com.google.chrome"]
            model.rows = [browser]
            model.restoreChoices()
            XCTAssertEqual(model.selectionCount, 1, method)
            let confirmation = try XCTUnwrap(model.requestRemoval())
            XCTAssertGreaterThan(confirmation.total.freed, 0)
            XCTAssertNil(confirmation.lossNotice)
            XCTAssertTrue(confirmation.processQuitNotice?.contains(browser.title) == true)
        }
    }

    func testScanReuseOnReopenAndAfterInterruptedScan() {
        let now = Date(timeIntervalSince1970: 100_000)
        var reuse = CleanupScanReuse()
        XCTAssertTrue(reuse.shouldStart(.reopen, windowOpen: true, busy: false, scanning: false, now: now))
        XCTAssertFalse(reuse.shouldStart(.reopen, windowOpen: true, busy: false, scanning: true, now: now))
        // A closed window cancelled the unfinished scan, so reopening can restart it.
        XCTAssertTrue(reuse.shouldStart(.reopen, windowOpen: true, busy: false, scanning: false, now: now))
        reuse.finished(at: now)
        XCTAssertFalse(reuse.shouldStart(.reopen, windowOpen: true, busy: false, scanning: false,
                                         now: now.addingTimeInterval(30 * 60)))
        XCTAssertTrue(reuse.shouldStart(.reopen, windowOpen: true, busy: false, scanning: false,
                                        now: now.addingTimeInterval(30 * 60 + 1)))
    }

    func testManualAndPostCleanupScansBypassFreshness() {
        let now = Date(timeIntervalSince1970: 100_000)
        var reuse = CleanupScanReuse()
        reuse.finished(at: now)
        XCTAssertFalse(reuse.shouldStart(.manual, windowOpen: true, busy: true, scanning: false, now: now))
        XCTAssertTrue(reuse.shouldStart(.manual, windowOpen: true, busy: false, scanning: false, now: now))
        XCTAssertFalse(reuse.shouldStart(.manual, windowOpen: true, busy: false, scanning: true, now: now))
        reuse.finished(at: now)
        XCTAssertTrue(reuse.shouldStart(.cleanup, windowOpen: true, busy: false, scanning: false, now: now))
        reuse.finished(at: now)
        XCTAssertFalse(reuse.shouldStart(.cleanup, windowOpen: false, busy: false, scanning: false, now: now))
        XCTAssertTrue(reuse.shouldStart(.reopen, windowOpen: true, busy: false, scanning: false, now: now))
    }

    func testRefreshKeepsSurvivingRowOrderAndUsesNewValues() {
        let previous = [(id: "a", bytes: 10), (id: "b", bytes: 20), (id: "c", bytes: 30)]
        let fresh = [(id: "d", bytes: 44), (id: "c", bytes: 33), (id: "a", bytes: 11)]
        let refreshed = CleanupModel.retainingOrder(previous, replacingWith: fresh, id: \.id)
        XCTAssertEqual(refreshed.map(\.id), ["a", "c", "d"])
        XCTAssertEqual(refreshed.map(\.bytes), [11, 33, 44])
    }

    func testClosingWindowCancelsJointMeasurementAndKeepsSelection() {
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
        var reads = 0
        model.readRunningApps = { reads += 1; return [] }
        model.beginWindowSession()
        XCTAssertEqual(reads, 1)
        model.rows = ["/fixture/one", "/fixture/two"].map { path in
            .init(id: "xcode:" + path, source: .xcode, title: "", detail: "", measureRoots: [path],
                  safety: .safe, recognized: true, autoMarkable: true, estimate: .init(bytes: 200_000_000, kind: .exact),
                  operation: .emptyContents(roots: [path], keep: []))
        }
        model.restoreChoices()
        wait(for: [started], timeout: 3)
        model.closeWindow()
        model.scan(.manual)
        wait(for: [cancelled], timeout: 3)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        XCTAssertEqual(reads, 1)
        XCTAssertFalse(model.scanning)
        XCTAssertFalse(model.reviewing)
        XCTAssertEqual(model.selectionBytes, 0)
        XCTAssertEqual(model.rows.count, 2)
        XCTAssertEqual(model.selected, Set(model.rows.map(\.id)))
    }

    func testCleanupCompletionDoesNotRescanAClosedWindow() throws {
        let sb = try WTSandbox(), path = sb.base + "/finished"
        try sb.addWorktree(path, branch: "finished")
        let copy = WorktreeRow(repoRoot: sb.repo, mainBranch: "main", node: try WTCases.node(sb, path), deleteBytes: 1024)
        let model = CleanupModel()
        model.filter = .all
        model.beginWindowSession()
        model.worktrees = [copy]
        model.setAction(copy.id, .delete)

        let release = DispatchSemaphore(value: 0)
        let completed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in model.result != nil }, object: nil)
        XCTAssertNotNil(model.requestRemoval())
        model.performRemoval(runWorktrees: { plan in
            XCTAssertEqual(plan.deletions.map(\.id), [path])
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

    func testNestedGroupRowsChoicesAndDeletionForUnsavedWork() throws {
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
        XCTAssertEqual(locked.cleanupState, "Bloqueado: agent running")
        XCTAssertFalse(parent.canSelectForCleanup)
        let model = CleanupModel()
        model.worktrees = inventory.rows
        model.setAction(parent.id, .delete)
        XCTAssertTrue(model.worktreePlan.isEmpty)
        XCTAssertTrue([f.a, f.b, f.parent].allSatisfy(wtExists))


    }

    func testDeletionPreservesWorkAndWarnsAboutIgnoredDependencies() throws {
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
        XCTAssertEqual(plan.deletions.map(\.id), [row.id])
        XCTAssertEqual(plan.roots, [row.id])
        XCTAssertNotNil(row.snapshotWarning)
        XCTAssertFalse(row.preselectedForCleanup(now: .distantFuture))
        let outcome = WorktreeRemoval.run(plan, busyDirs: [])
        XCTAssertEqual(outcome.problems, [])
        XCTAssertEqual(outcome.removed, [wt])
        XCTAssertFalse(wtExists(wt))
        let ref = try XCTUnwrap(WTCases.calaRefs(sb).first)
        XCTAssertEqual(try sb.git(["show", ref + ":Sources/Work.swift"]), "let unsaved = 1")
        XCTAssertFalse(wtExists(tempLog(sb).path))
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
        let outcome = WorktreeRemoval.run(plan, busyDirs: [])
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
        let refused = WorktreeRemoval.run(WorktreePlan(deletions: [parent]), busyDirs: nil)
        XCTAssertEqual(refused.removed, [])
        XCTAssertTrue(wtExists(f.parent))
    }

    // Fix 5: process inspection failed at deletion time, even for a row that looked idle: nothing removed, a translated error.
    func testFix5UnknownBusyAtDeletionRemovesNothingAndSaysWhy() throws {
        let f = try nestedFixture()
        var inventory = WorktreeInventory()
        inventory.add(WorktreeCleanupCore.scan(repoRoot: f.sb.repo, busyDirs: []), busyKnown: true)
        let parent = try XCTUnwrap(inventory.rows.first { $0.id == f.parent })
        let outcome = WorktreeRemoval.run(WorktreePlan(deletions: [parent]), busyDirs: nil)
        XCTAssertEqual(outcome.removed, [])
        XCTAssertTrue(outcome.removed.isEmpty)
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
        XCTAssertTrue(copy.canSelectForCleanup)
        XCTAssertFalse(copy.preselectedForCleanup(now: .distantFuture))
        XCTAssertEqual(copy.node.verificationIssue?.step, .base)
        XCTAssertTrue(try XCTUnwrap(copy.verificationReason).contains("no se encontró la rama principal"))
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

    // Busy: every reported path (working folders and open files), once each; sockets and pipes are not paths.
    func testCleanupTotalsSeparateExactAndReportedEstimates() {
        let model = CleanupModel()
        model.filter = .all
        let permanent = CleanupRow(id: "docker:cache", source: .docker, title: "Docker", detail: "",
            safety: .review, recognized: true, autoMarkable: false,
            estimate: .init(bytes: 500_000_000, kind: .reported), operation: .commands([]))
        let project = CleanupRow(id: "projects:one", source: .projects, title: "One", detail: "",
            safety: .review, recognized: true, autoMarkable: false, projectName: "One",
            estimate: .init(bytes: 300_000_000, kind: .exact), operation: .removeItems(["/one/node_modules"]))
        model.rows = [permanent, project]
        model.setSelected([permanent, project], true)
        XCTAssertEqual(model.summary, .init(freed: 300_000_000, estimatedFreed: 500_000_000))
        let confirmation = CleanupConfirmation(offers: model.selectedRows, worktrees: [], total: model.summary)
        XCTAssertEqual(confirmation.count, 2)
        XCTAssertEqual(confirmation.title, "¿Liberar ≈ \(diskBytes(800_000_000))?")
        model.rows[1].estimate?.kind = .reported
        XCTAssertEqual(model.summary.estimatedFreed, 800_000_000)
        model.setSelected([permanent], false)
        XCTAssertEqual(model.summary.freed, 0)
    }

    func testConfirmationTitleAndDoneMessage() {
        let summary = CleanupSummary(freed: 1_200_000_000)
        let result = CleanupResult(freed: summary.freed,
                                   browserIssues: [.init(name: "Chrome", reason: .timedOut),
                                                   .init(name: "Firefox", reason: .opened)], skipped: 1)
        XCTAssertEqual(summary.title, "Liberas \(diskBytes(summary.freed))")
        XCTAssertEqual(result.freedText, "Liberaste \(diskBytes(summary.freed))")
        XCTAssertEqual(result.title, "Listo")
        XCTAssertEqual(result.notes.count, 3)
        XCTAssertTrue(result.notes.contains("Chrome no se cerró a tiempo y su caché no se limpió."))
        XCTAssertTrue(result.notes.contains("Firefox se abrió y su caché no se limpió."))
        appLanguageOverride = "en"
        XCTAssertEqual(result.title, "Done")
        XCTAssertEqual(summary.title, "Free up \(diskBytes(summary.freed))")
    }

    func testCleanupSizeLabelShowsTotalForNoneAndAllAndLocalizesPartialSelection() throws {
        var first = offer("browsers:first", source: .browsers)
        first.estimate = .init(bytes: 1_200_000_000, kind: .exact)
        var second = offer("browsers:second", source: .browsers)
        second.estimate = .init(bytes: 2_900_000_000, kind: .upTo)
        let items = [first, second].map(CleanupItem.offer)
        let total = "≈ " + diskBytes(4_100_000_000)
        let none = try XCTUnwrap(CleanupSizeLabel(items: items) { _ in false })
        XCTAssertEqual(none.total, total)
        XCTAssertTrue(none.total.contains("4,1 GB"))
        XCTAssertNil(none.selected)
        XCTAssertFalse(none.isFullySelected)

        let partial = try XCTUnwrap(CleanupSizeLabel(items: items) { $0.id == first.id })
        XCTAssertEqual(partial.selected, diskBytes(1_200_000_000))
        XCTAssertEqual(partial.totalRemainder, "de " + total)
        XCTAssertEqual(partial.compactTotalRemainder, "/" + total)
        XCTAssertFalse(partial.isFullySelected)
        appLanguageOverride = "en"
        XCTAssertEqual(partial.totalRemainder, "of " + total)

        let all = try XCTUnwrap(CleanupSizeLabel(items: items) { _ in true })
        XCTAssertEqual(all.total, "≈ " + diskBytes(4_100_000_000))
        XCTAssertTrue(all.total.contains("4.1 GB"))
        XCTAssertNil(all.selected)
        XCTAssertTrue(all.isFullySelected)
    }

    func testCleanupSizeLabelShowsEstimatesAndWaitsForMeasurements() throws {
        var pending = offer("projects:pending", source: .projects)
        pending.estimate = nil
        pending.isMeasuring = true
        var estimated = offer("projects:estimated", source: .projects)
        estimated.estimate = .init(bytes: 200_000_000, kind: .reported)
        XCTAssertNil(CleanupSizeLabel(items: [.offer(pending)]) { _ in true })

        let items = [pending, estimated].map(CleanupItem.offer)
        let estimate = "≈ " + diskBytes(200_000_000)
        let knownSelection = try XCTUnwrap(CleanupSizeLabel(items: items) { $0.id == estimated.id })
        XCTAssertEqual(knownSelection.total, estimate)
        XCTAssertEqual(knownSelection.selected, estimate)
        XCTAssertFalse(knownSelection.isFullySelected)

        let pendingSelection = try XCTUnwrap(CleanupSizeLabel(items: items) { $0.id == pending.id })
        XCTAssertEqual(pendingSelection.total, estimate)
        XCTAssertNil(pendingSelection.selected)
        XCTAssertFalse(pendingSelection.isFullySelected)
    }

    func testProjectDisclosureListsSmallAndRecentOffers() throws {
        let model = CleanupModel()
        let projects = [99_000_000, 1_000_000, 4096].enumerated().map { index, bytes in
            CleanupRow(id: "projects:\(index)", source: .projects, title: "Project \(index)", detail: "",
                safety: .safe, recognized: true, autoMarkable: false, projectName: "Project \(index)", lastUsed: Date(),
                estimate: .init(bytes: Int64(bytes), kind: .exact), operation: .removeItems(["/fixture/\(index)"]))
        }
        model.rows = projects
        let programming = try XCTUnwrap(model.visibleSections.first)
        XCTAssertEqual(programming.children.first?.children.count, 3)
        XCTAssertTrue(model.selectedRows.isEmpty)
        model.setSelected(projects[2].id, true)
        XCTAssertEqual(model.summary.freed, 4096)
    }

    func testConversationFilterOnlySelectsItsMatchingOffer() {
        let model = CleanupModel()
        model.filter = .all
        model.rows = [AgentConversationFilter.olderThan30Days, .olderThan7Days].enumerated().map { index, option in
            .init(id: "agentHistory:\(index)", source: .agentHistory, title: "Conversations", detail: "",
                  safety: .review, recognized: true, autoMarkable: false, conversationFilter: option,
                  estimate: .init(bytes: Int64(index + 1) * 1_000_000, kind: .exact),
                  operation: .removeItems(["/some/session"]))
        }
        XCTAssertEqual(model.conversationFilter, .olderThan30Days)
        XCTAssertTrue(model.selectedRows.isEmpty)
        model.checkConversation(true)
        XCTAssertEqual(model.selectedRows.map(\.id), ["agentHistory:0"])
        model.chooseConversation(.olderThan7Days)
        XCTAssertEqual(model.selectedRows.map(\.id), ["agentHistory:1"])
        XCTAssertEqual(model.summary.freed, 2_000_000)
    }

    func testSectionExpansionPersistsAsContentArrivesAndWindowReopens() throws {
        let model = CleanupModel()
        XCTAssertTrue(model.beginWindowSession())
        var programming = CleanupNode(id: "programming", title: "Programming", kind: .section)
        XCTAssertTrue(model.expansion.isExpanded(programming))
        model.rows = [offer("xcode:build", source: .xcode)]
        programming = try XCTUnwrap(model.visibleSections.first)
        let xcode = try XCTUnwrap(programming.children.first)
        XCTAssertTrue(model.expansion.isExpanded(programming))
        XCTAssertTrue(model.expansion.isExpanded(xcode))
        model.expansion.toggle(programming)
        model.expansion.toggle(xcode)

        model.closeWindow()
        XCTAssertTrue(model.beginWindowSession())
        model.rows.append(offer("browsers:chrome", source: .browsers))
        let temporary = try XCTUnwrap(model.visibleSections.first)
        XCTAssertEqual(temporary.id, "temporary")
        XCTAssertTrue(model.expansion.isExpanded(temporary))
        XCTAssertFalse(model.expansion.isExpanded(programming))
        XCTAssertFalse(model.expansion.isExpanded(xcode))

        let groups = model.visibleSections.flatMap(\.expandableNodes)
        XCTAssertFalse(model.expansion.allExpanded(groups))
        model.expansion.toggleAll(groups)
        XCTAssertTrue(model.expansion.allExpanded(groups))
        model.expansion.toggleAll(groups)
        XCTAssertTrue(groups.allSatisfy { !model.expansion.isExpanded($0) })
    }

    func testBulkActionsIncludeAllVisibleCodexAndDockerButDefaultsExcludeThem() throws {
        let model = CleanupModel()
        let safe = offer("xcode:build", source: .xcode)
        let go = offer("toolCaches:go-build", source: .toolCaches)
        let images = offer("docker:images", source: .docker, warning: "Permanent")
        let buildCache = offer("docker:buildCache", source: .docker)
        let review = offer("projects:review", source: .projects, warning: "Review the folder", direct: true)
        let codex = offer("agentHistory:codex:archivedOnly", source: .agentHistory, warning: "Permanent",
                          filter: .archivedOnly)
        let containers = offer("docker:containers", source: .docker, warning: "May hold data")
        let volumes = offer("docker:volumes", source: .docker, warning: "May hold data")
        model.rows = [safe, go, buildCache, images, containers, volumes, codex, review]
        model.restoreChoices()
        XCTAssertEqual(model.filter, .safe)
        XCTAssertEqual(model.visibleSections.map(\.id), ["programming"])
        let programming = try XCTUnwrap(model.visibleSections.last)
        XCTAssertEqual(programming.children.map(\.id), ["xcode", go.id, "docker"])
        XCTAssertEqual(Set(programming.items.map(\.id)), [safe.id, go.id, buildCache.id])
        XCTAssertTrue(model.visibleSections.flatMap(\.items).allSatisfy(model.canSelect))
        XCTAssertTrue(model.expansion.isExpanded(programming))

        model.filter = .all
        model.chooseConversation(.archivedOnly)
        XCTAssertEqual(model.visibleSections.map(\.id), ["conversations", "programming"])
        let conversations = try XCTUnwrap(model.visibleSections.first)
        XCTAssertTrue(model.canToggle(conversations))
        XCTAssertEqual(model.groupSelection(conversations), .off)
        XCTAssertTrue(try model.canToggle(XCTUnwrap(conversations.children.first)))
        model.toggleSelection(conversations)
        XCTAssertTrue(model.selected.contains(codex.id))
        model.filter = .safe
        XCTAssertEqual(model.selected, [safe.id, go.id])
        model.filter = .all
        model.chooseConversation(.archivedOnly)
        model.toggleAllSelection()
        XCTAssertEqual(model.selected, Set(model.rows.map(\.id)))
        let docker = try XCTUnwrap(model.visibleSections.last?.children.last)
        XCTAssertEqual(model.groupSelection(docker), .on)
        model.toggleSelection(docker)
        XCTAssertEqual(model.selected, [safe.id, go.id, codex.id, review.id])
        model.toggleSelection(docker)
        XCTAssertEqual(model.selected, Set(model.rows.map(\.id)))
        let confirmation = CleanupConfirmation(offers: model.selectedRows, worktrees: [], total: model.summary)
        XCTAssertEqual(confirmation.count, 8)
        XCTAssertTrue(confirmation.title.hasPrefix("¿Liberar"))
        model.toggleAllSelection()
        XCTAssertTrue(model.selected.isEmpty)
    }

    func testToolWarningsAllowSectionSelectionAndUnavailableRowsShowTheirReason() throws {
        let model = CleanupModel()
        var npm = offer("toolCaches:npm", source: .toolCaches)
        npm.blockedReason = "Files belong to another user"
        npm.estimate = nil
        npm.operation = .none
        npm.safety = .showOnly
        let pnpm = offer("toolCaches:pnpm", source: .toolCaches, warning: "Projects use this store")
        model.rows = [npm, pnpm]
        model.restoreChoices()

        XCTAssertTrue(model.visibleSections.isEmpty)
        XCTAssertFalse(model.canSelect(npm))

        model.filter = .all
        let allTools = try XCTUnwrap(model.visibleSections.first?.children.first)
        XCTAssertEqual(allTools.items.map(\.id), [pnpm.id])
        let children = Dictionary(uniqueKeysWithValues: allTools.children.map { ($0.id, $0) })
        XCTAssertNil(children[pnpm.id]?.inlineDetail)
        XCTAssertEqual(children[pnpm.id]?.status?.detail, pnpm.warning)
        XCTAssertNil(children[npm.id]?.item)
        XCTAssertEqual(children[npm.id]?.status?.detail, npm.blockedReason)
        XCTAssertTrue(model.canToggleAll)
        model.toggleSelection(allTools)
        XCTAssertEqual(model.selectedRows.map(\.id), [pnpm.id])
    }

    func testEveryVisibleWorktreeIsSelectableAndOnlySafeCopiesArePrechecked() throws {
        let sb = try WTSandbox()
        let model = CleanupModel()
        let names = ["finished", "dirty", "busy-first", "busy-second", "unknown"]
        model.worktrees = try names.enumerated().map { index, name in
            let path = sb.base + "/" + name
            try sb.addWorktree(path, branch: name)
            if index == 1 { try sb.write("draft", "keep", in: path) }
            var node = try WTCases.node(sb, path)
            node.lastActivity = Date(timeIntervalSinceNow: -172_800)
            if index == 2 || index == 3 { node = WorktreeInventory.assumeBusy(node) }
            if index == 4 { node.verdict = .error("status"); node.groupVerdict = node.verdict }
            return WorktreeRow(repoRoot: sb.repo, mainBranch: "main", node: node, agentManaged: true,
                               deleteBytes: 1024)
        }
        model.restoreChoices()
        let safeProject = try XCTUnwrap(model.visibleSections.first?.children.first)
        XCTAssertEqual(safeProject.children.map(\.title), ["finished"])
        XCTAssertNil(safeProject.status)
        XCTAssertTrue(safeProject.items.allSatisfy(model.canSelect))
        XCTAssertEqual(model.worktreePlan.deletions.map(\.displayName), ["finished"])
        XCTAssertEqual(model.groupSelection(safeProject), .on)
        model.toggleSelection(safeProject)
        XCTAssertTrue(model.actions.isEmpty)
        XCTAssertEqual(model.filter, .safe)
        model.filter = .all
        XCTAssertTrue(model.actions.isEmpty)
        let allProject = try XCTUnwrap(model.visibleSections.first?.children.first)
        XCTAssertTrue(allProject.items.allSatisfy(model.canSelect))
        XCTAssertEqual(Set(allProject.children.map(\.title)), Set(names))
        for child in allProject.children {
            let item = try XCTUnwrap(child.item)
            model.toggleSelection(child)
            XCTAssertTrue(model.isSelected(item))
            model.toggleSelection(child)
            XCTAssertFalse(model.isSelected(item))
        }
        model.toggleAllSelection()
        XCTAssertEqual(Set(model.worktreePlan.deletions.map(\.displayName)), Set(names))
        XCTAssertEqual(model.groupSelection(allProject), .on)
        let confirmation = try XCTUnwrap(model.requestRemoval())
        XCTAssertEqual(confirmation.count, names.count)
        model.discardConfirmation()
        let section = try XCTUnwrap(model.visibleSections.first)
        model.toggleSelection(section)
        XCTAssertTrue(model.actions.isEmpty)
        model.toggleSelection(section)
        XCTAssertEqual(Set(model.worktreePlan.deletions.map(\.displayName)), Set(names))
        model.filter = .safe
        XCTAssertEqual(model.worktreePlan.deletions.map(\.displayName), ["finished"])
        model.filter = .all
        model.restoreChoices()
        XCTAssertEqual(model.worktreePlan.deletions.map(\.displayName), ["finished"])
    }

    func testLockedWorktreeRequiresIndividualSelection() throws {
        let sb = try WTSandbox()
        let locked = sb.base + "/locked", clean = sb.base + "/clean"
        try sb.addWorktree(locked, branch: "locked")
        try sb.addWorktree(clean, branch: "clean")
        try sb.git(["worktree", "lock", "--reason", "offline disk", locked])
        let model = CleanupModel()
        model.worktrees = try [clean, locked].map {
            WorktreeRow(repoRoot: sb.repo, mainBranch: "main", node: try WTCases.node(sb, $0), deleteBytes: 100)
        }
        model.filter = .all
        let section = try XCTUnwrap(model.visibleSections.first)
        let project = try XCTUnwrap(section.children.first)
        let leaf = try XCTUnwrap(project.children.first { $0.id == locked })
        XCTAssertEqual(leaf.status?.label, "Bloqueado")
        for group in [section, project] {
            model.toggleSelection(group)
            XCTAssertEqual(Set(model.actions.keys), [clean])
            XCTAssertEqual(model.groupSelection(group), .on)
            model.toggleSelection(group)
        }
        model.toggleAllSelection()
        XCTAssertEqual(Set(model.actions.keys), [clean])
        model.toggleSelection(leaf)
        model.toggleAllSelection()
        XCTAssertEqual(Set(model.actions.keys), [locked])
        let confirmation = try XCTUnwrap(model.requestRemoval())
        XCTAssertEqual(confirmation.count, 1)
        XCTAssertNil(confirmation.processQuitNotice)
    }

    /// The lock alone would leave it selectable, so it is not what the row has to explain. The section counts it too.
    func testALockedWorktreeThatCannotBeDeletedShowsTheRealReason() throws {
        let sb = try WTSandbox()
        for name in ["one", "two"] { try sb.addWorktree(sb.base + "/" + name, branch: name) }
        try sb.git(["worktree", "lock", "--reason", "manual", sb.base + "/one"])
        var rows = try ["one", "two"].map {
            WorktreeRow(repoRoot: sb.repo, mainBranch: "main", node: try WTCases.node(sb, sb.base + "/" + $0), deleteBytes: 100)
        }
        rows[0].node.deletionObstacle = .submodules
        let model = CleanupModel()
        model.filter = .all
        model.worktrees = rows
        let section = try XCTUnwrap(model.visibleSections.first)
        XCTAssertEqual(section.childCount, "2")
        let leaves = try XCTUnwrap(section.children.first).children
        XCTAssertEqual(leaves.map(\.inlineDetail), [WorktreeDeletionObstacle.submodules.text, nil])
    }

    func testLockedWorktreeInUseShowsBothWarnings() throws {
        let sb = try WTSandbox(), wt = sb.base + "/active"
        try sb.addWorktree(wt, branch: "active")
        try sb.git(["worktree", "lock", "--reason", "manual", wt])
        let model = CleanupModel()
        model.filter = .all
        model.worktrees = [WorktreeRow(repoRoot: sb.repo, mainBranch: "main", node: try WTCases.node(sb, wt),
                                       deleteBytes: 100, observedInUse: true)]
        let leaf = try XCTUnwrap(model.visibleSections.first?.children.first)
        XCTAssertEqual(leaf.status?.label, "Bloqueado")
        XCTAssertEqual(leaf.facts.first { $0.kind == .process }?.label, "En uso")
        XCTAssertNil(leaf.inlineDetail)
        model.toggleAllSelection()
        XCTAssertTrue(model.actions.isEmpty)
        model.toggleSelection(leaf)
        let confirmation = try XCTUnwrap(model.requestRemoval())
        XCTAssertEqual(confirmation.count, 1)
        XCTAssertNil(confirmation.processQuitNotice)
    }

    func testUnverifiedLFSWorktreesWarnAndReportLostFilesEvenWhenLocked() throws {
        for locked in [false, true] {
            let sb = try WTSandbox(), path = sb.base + "/filtered"
            try sb.write(".gitattributes", "*.bin filter=lfs\n")
            try sb.write("asset.bin", "pointer")
            try sb.commit("pointer")
            try sb.addWorktree(path, branch: "filtered")
            if locked { try sb.git(["worktree", "lock", "--reason", "manual", path]) }
            try sb.git(["config", "filter.lfs.process", "touch filter-ran"])
            try sb.write("draft", "keep me", in: path)
            try sb.write("new.raw", "", in: path)
            for file in ["new.raw", "asset.bin"] {
                XCTAssertEqual(truncate(path + "/" + file, CleanupLimits.snapshotMaxFile + 1), 0)
            }
            let node = try WTCases.node(sb, path)
            XCTAssertTrue(node.changes.isEmpty)
            XCTAssertNotNil(node.verificationProblem)
            XCTAssertNotNil(node.lastActivity)
            if locked { XCTAssertEqual(node.verdict, .locked) }
            let row = WorktreeRow(repoRoot: sb.repo, mainBranch: "main", node: node, deleteBytes: 1024)
            XCTAssertTrue(row.isUnverified)
            let model = CleanupModel()
            model.filter = .all
            model.worktrees = [row]
            let leaf = try XCTUnwrap(model.visibleSections.first?.children.first)
            XCTAssertNil(leaf.inlineDetail)
            let warning = try XCTUnwrap(leaf.facts.compactMap(\.detail).first { $0.contains("2 archivos superan el límite de la copia") })
            model.toggleSelection(leaf)
            let confirmation = try XCTUnwrap(model.requestRemoval())
            XCTAssertFalse(warning.isEmpty)
            XCTAssertEqual(confirmation.itemsWithLosses, 1)
            XCTAssertNil(confirmation.processQuitNotice)
            let fixture = try CleanupShardFixture()
            defer { try? fixture.remove() }
            let completed = expectation(description: "deleted after snapshot")
            model.performRemoval(runWorktrees: { plan in
                WorktreeRemoval.run(plan, usage: { _ in [] }, finishedOnly: true, home: fixture.home)
            }, finished: { completed.fulfill() })
            // Two 100 MB files now require an isolated byte check as well as Git verification.
            wait(for: [completed], timeout: 30)
            let result = try XCTUnwrap(model.result)
            XCTAssertEqual(result.skipped, 0, result.notes.joined())
            XCTAssertFalse(wtExists(path))
            XCTAssertFalse(wtExists(fixture.home + "/.Trash"))
            for file in ["new.raw", "asset.bin"] {
                XCTAssertTrue(result.notes.contains { $0.contains(file) && $0.contains("Archivos grandes eliminados") })
            }
            let ref = try XCTUnwrap(WTCases.calaRefs(sb).first)
            XCTAssertEqual(try sb.git(["show", ref + ":draft"]), "keep me")
            let sizes = try sb.git(["cat-file", "--batch-all-objects", "--batch-check=%(objectsize)"])
            XCTAssertFalse(sizes.split(separator: "\n").contains { Int64($0) == CleanupLimits.snapshotMaxFile + 1 })
        }
    }

    func testConfirmedBusyAndUnverifiedCopiesKeepSnapshotFolderAndExternalLinkTarget() throws {
        for kind in ["busy", "locked", "unknown", "status"] {
            let sb = try WTSandbox(), path = sb.base + "/" + kind
            try sb.addWorktree(path, branch: kind)
            try sb.write("draft", "local work", in: path)
            try sb.write("outside", "unchanged", in: sb.repo)
            try FileManager.default.createSymbolicLink(atPath: path + "/link", withDestinationPath: sb.repo + "/outside")
            if kind == "locked" { try sb.git(["worktree", "lock", "--reason", "manual", path]) }
            if kind == "status" { try sb.git(["config", "filter.test.clean", "false"]) }
            let fixture = try CleanupShardFixture()
            defer { try? fixture.remove() }
            let usage: () -> [String]? = { kind == "unknown" ? nil : kind == "busy" ? [path] : [] }
            let context = fixture.context(projects: [.init(repoRoot: sb.repo, origins: [.userFolders])], busy: usage)
            let scan = CleanupModel.scanRepos(context, engine: CleanupEngine(sources: [WorktreeMeasurementSource()]),
                                               logURL: tempLog(sb), readOnly: true)
            let row = try XCTUnwrap(scan.rows.first)
            XCTAssertEqual(row.warning, kind == "locked" ? "Bloqueado: manual" : kind == "busy" ? "En uso ahora" : "Cambios sin guardar")
            let model = CleanupModel()
            model.worktrees = [row]
            model.restoreChoices()
            XCTAssertTrue(model.visibleSections.flatMap(\.items).isEmpty)
            model.filter = .all
            let leaf = try XCTUnwrap(model.visibleSections.first?.children.first)
            model.toggleSelection(leaf)
            if kind == "unknown" {
                // Deletion would refuse it, so it is not offered. The executor still refuses it on its own below.
                XCTAssertNil(leaf.item)
                XCTAssertEqual(leaf.rowStatus, WorktreeObstacle.useUnknown.status)
                XCTAssertNil(model.requestRemoval())
            } else {
                XCTAssertEqual(try XCTUnwrap(model.requestRemoval()).count, 1)
            }
            let outcome = WorktreeRemoval.run(kind == "unknown" ? .init(deletions: [row]) : model.worktreePlan, busy: usage, finishedOnly: true)
            if kind == "unknown" {
                XCTAssertTrue(outcome.removed.isEmpty)
                XCTAssertFalse(outcome.problems.isEmpty)
                XCTAssertTrue(wtExists(path + "/draft"))
                continue
            }
            XCTAssertEqual(outcome.removed, [path], outcome.problems.joined())
            XCTAssertFalse(wtExists(path))
            XCTAssertEqual(WTCases.text(sb.repo + "/outside"), "unchanged")
            let ref = try XCTUnwrap(WTCases.calaRefs(sb).first)
            XCTAssertEqual(try sb.git(["show", ref + ":draft"]), "local work")
            XCTAssertEqual(try sb.git(["show", ref + ":link"]), sb.repo + "/outside")
            XCTAssertFalse(try sb.worktreePaths().contains(path))
        }
    }

    func testUnverifiedCopyCannotBeMovedThroughRedirectedParent() throws {
        let fixture = try CleanupShardFixture()
        defer { try? fixture.remove() }
        let actual = try fixture.directory("outside/copy")
        let identity = try XCTUnwrap(WorktreeDirectoryID.read(actual))
        let link = fixture.home + "/redirect"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: fixture.home + "/outside")
        let pin = try XCTUnwrap(WorktreeCleanupCore.pinnedInventory(actual))
        XCTAssertNotNil(WorktreeCleanupCore.deletePinnedTree(link + "/copy", identity: identity, inventory: pin))
        XCTAssertEqual(WorktreeDirectoryID.read(actual), identity)
    }

    func testIdleApprovalDoesNotAuthorizeAnInUseWorktree() throws {
        let sb = try WTSandbox(), path = sb.base + "/started"
        try sb.addWorktree(path, branch: "started")
        let row = WorktreeRow(repoRoot: sb.repo, mainBranch: "main", node: try WTCases.node(sb, path), deleteBytes: 1024)
        let result = WorktreeRemoval.run(.init(deletions: [row]), busy: { [path] }, finishedOnly: true)
        XCTAssertTrue(result.removed.isEmpty)
        XCTAssertTrue(wtExists(path))
    }

    func testWideningConversationAgeRequiresClickOnNewSharedScope() throws {
        let f = try CleanupShardFixture()
        defer { try? f.remove() }
        let model = CleanupModel(scanContext: f.context())
        let older = offer("agentHistory:claude:olderThan30Days", source: .agentHistory,
                          filter: .olderThan30Days, direct: true)
        var wider = offer("agentHistory:claude:olderThan7Days", source: .agentHistory,
                          filter: .olderThan7Days, direct: true)
        wider.sharedAccess.users = [getuid() + 100]
        model.filter = .all
        model.rows = [older, wider]
        model.checkConversation(true)
        XCTAssertEqual(model.selected, [older.id])
        model.chooseConversation(.olderThan7Days)
        XCTAssertTrue(model.selected.isEmpty)
        XCTAssertNil(model.requestRemoval())
        model.checkConversation(true)
        XCTAssertEqual(model.selected, [wider.id])
        XCTAssertNotNil(model.requestRemoval()?.sharedNotice)
        model.discardConfirmation()
        model.chooseConversation(.olderThan30Days)
        model.chooseConversation(.olderThan7Days)
        XCTAssertFalse(model.selected.contains(wider.id))
    }

    func testSharedConversationPickerClearsPermanentApprovalAndHidesEmptySections() throws {
        let model = CleanupModel()
        XCTAssertTrue(model.visibleSections.isEmpty)
        let claude = offer("agentHistory:claude:olderThan30Days", source: .agentHistory, filter: .olderThan30Days, direct: true)
        let codex = offer("agentHistory:codex:olderThan30Days", source: .agentHistory, warning: "Permanent", filter: .olderThan30Days)
        let recent = offer("agentHistory:codex:olderThan7Days", source: .agentHistory, warning: "Permanent", filter: .olderThan7Days)
        let archived = offer("agentHistory:claude:archivedOnly", source: .agentHistory, warning: "Review", filter: .archivedOnly, direct: true)
        model.rows = [claude, codex, recent, archived]
        model.restoreChoices()
        XCTAssertEqual(model.filter, .safe)
        XCTAssertEqual(model.conversationFilter, .olderThan30Days)
        XCTAssertEqual(model.availableConversationFilters, [.olderThan30Days, .olderThan7Days])
        model.chooseConversation(.archivedOnly)
        model.chooseConversation(.allExceptOpen)
        XCTAssertEqual(model.conversationFilter, .olderThan30Days)
        let conversations = try XCTUnwrap(model.visibleSections.first)
        XCTAssertTrue(conversations.showsAgePicker)
        XCTAssertEqual(conversations.children.map(\.title), ["Claude Code", "Codex"])
        XCTAssertTrue(model.selected.isEmpty)
        model.toggleSelection(conversations)
        XCTAssertEqual(model.selected, [claude.id, codex.id])
        model.toggleSelection(conversations)
        model.toggleAllSelection()
        XCTAssertEqual(model.selected, [claude.id, codex.id])
        model.toggleAllSelection()
        model.setSelected(codex.id, true)
        let confirmation = CleanupConfirmation(offers: model.selectedRows, worktrees: [], total: model.summary)
        XCTAssertEqual(confirmation.count, 1)
        XCTAssertTrue(model.selectedRows.allSatisfy(\.needsExtraReview))
        model.chooseConversation(.olderThan7Days)
        XCTAssertEqual(model.conversationOffers.map(\.id), [recent.id])
        XCTAssertTrue(model.selectedRows.isEmpty)
        model.filter = .all
        XCTAssertEqual(model.availableConversationFilters, AgentConversationFilter.allCases)
        model.chooseConversation(.archivedOnly)
        XCTAssertEqual(model.conversationOffers.map(\.id), [archived.id])
        model.setSelected(archived.id, true)
        XCTAssertEqual(model.selected, [archived.id])
        model.filter = .safe
        model.restoreChoices()
        XCTAssertEqual(model.conversationFilter, .olderThan30Days)
        XCTAssertEqual(model.conversationOffers.map(\.id), [claude.id, codex.id])
        XCTAssertTrue(model.selected.isEmpty)
        model.filter = .all
        model.chooseConversation(.archivedOnly)
        XCTAssertTrue(model.selected.isEmpty)
        model.chooseConversation(.allExceptOpen)
        let emptyAge = try XCTUnwrap(model.visibleSections.first)
        XCTAssertTrue(emptyAge.showsAgePicker, "An empty age can still switch to another one")
        XCTAssertFalse(model.canToggle(emptyAge), "The empty age has a disabled checkbox")
        model.rows = []
        model.restoreChoices()
        XCTAssertTrue(model.visibleSections.isEmpty)
    }

    func testMixedConversationOffersCountAllExactBytes() {
        var claude = CleanupRow(id: "claude", source: .agentHistory, title: "Claude", detail: "",
            safety: .review, recognized: true, autoMarkable: false,
            estimate: .init(bytes: 6_000_000, kind: .exact), operation: .removeItems(["/test/claude"]))
        var codex = claude
        codex.paths = ["/test/codex"]
        codex.operation = .commands([])
        codex.estimate?.bytes = 4_000_000
        claude.paths = ["/test/claude"]
        let model = CleanupModel()
        model.filter = .all
        model.rows = [.init(id: "agentHistory:olderThan30Days", source: .agentHistory, title: "Conversations", detail: "",
            paths: claude.paths + codex.paths, safety: .review, recognized: true, autoMarkable: false,
            conversationFilter: .olderThan30Days, estimate: .init(bytes: 10_000_000, kind: .exact),
            operation: .commands([]), conversationItems: [claude, codex])]
        model.checkConversation(true)
        XCTAssertEqual(model.summary, .init(freed: 10_000_000))
        let confirmation = CleanupConfirmation(offers: model.selectedRows, worktrees: [], total: model.summary)
        XCTAssertEqual(confirmation.count, 1)
        XCTAssertTrue(model.selectedRows.allSatisfy(\.needsExtraReview))
    }

    func testPrecheckRequiresRegisteredAgentWorktreeMergedInLocalMain() throws {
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
        var manualRow = try XCTUnwrap(rows.first { $0.id == manual })
        manualRow.deleteBytes = 1024
        XCTAssertTrue(manualRow.canSelectForCleanup)
        XCTAssertFalse(manualRow.agentManaged)
        XCTAssertFalse(manualRow.preselectedForCleanup(now: .distantFuture))
    }

    func testProgressiveScanNeverPrechecksDefaultBranchEvenInAgentDirectory() throws {
        let sb = try WTSandbox()
        let codex = sb.base + "/tools/worktrees/abc/repo"
        let primary = sb.repo + "/.claude/worktrees/default"
        try sb.git(["branch", "-m", "main", "trunk"])
        try sb.git(["update-ref", "refs/remotes/origin/trunk", "HEAD"])
        try sb.git(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/trunk"])
        try sb.git(["checkout", "-qb", "other"])
        try sb.addWorktree(primary, from: "trunk")
        try sb.addWorktree(codex, branch: "task", from: "trunk")
        let fixture = try CleanupShardFixture()
        defer { try? fixture.remove() }
        let ctx = fixture.context(projects: [.init(repoRoot: sb.repo, origins: [.userFolders])],
                                  environment: ["CODEX_HOME": sb.base + "/tools"])
        let scan = CleanupModel.scanRepos(ctx, engine: CleanupEngine(sources: [WorktreeMeasurementSource()]),
                                          logURL: tempLog(sb), readOnly: true)
        let branch = try XCTUnwrap(scan.rows.first { $0.id == primary })
        XCTAssertEqual(branch.mainBranch, "trunk")
        XCTAssertTrue(branch.agentManaged && branch.canSelectForCleanup && branch.node.inMain)
        XCTAssertFalse(branch.preselectedForCleanup(now: .distantFuture))
        XCTAssertTrue(try XCTUnwrap(scan.rows.first { $0.id == codex }).preselectedForCleanup(now: .distantFuture))
    }

    func testRemoteDefaultWithoutLocalBranchKeepsConventionalBranchesUnchecked() throws {
        let sb = try WTSandbox()
        try sb.git(["update-ref", "refs/remotes/origin/trunk", "HEAD"])
        try sb.git(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/trunk"])
        try sb.write("local", "change")
        try sb.commit("Local change")
        try sb.git(["checkout", "-qb", "other"])
        let base = sb.repo + "/.claude/worktrees/"
        try sb.addWorktree(base + "local", from: "main")
        try sb.addWorktree(base + "legacy", branch: "master")
        try sb.addWorktree(base + "task", detach: true)
        let fixture = try CleanupShardFixture()
        defer { try? fixture.remove() }
        let ctx = fixture.context(projects: [.init(repoRoot: sb.repo, origins: [.userFolders])])
        func scan() -> [WorktreeRow] {
            CleanupModel.scanRepos(ctx, engine: CleanupEngine(sources: [WorktreeMeasurementSource()]),
                                   logURL: tempLog(sb), readOnly: true).rows
        }
        let first = scan()
        let task = try XCTUnwrap(first.first { $0.id == base + "task" })
        XCTAssertEqual(task.mainBranch, "trunk")
        XCTAssertFalse(task.node.inMain)
        XCTAssertFalse(task.preselectedForCleanup(now: .distantFuture))
        try sb.git(["update-ref", "refs/remotes/origin/trunk", "main"])
        let merged = scan()
        XCTAssertEqual(merged.count, 3)
        for row in merged {
            XCTAssertTrue(row.node.inMain)
            XCTAssertEqual(row.preselectedForCleanup(now: .distantFuture), row.id == base + "task")
        }
    }

    func testIgnoredEditsKeepMergedAgentCopyActiveWithoutDirtyingIt() throws {
        let sb = try WTSandbox()
        try sb.write(".git/info/exclude", "notes/\n")
        let path = sb.repo + "/.claude/worktrees/active"
        try sb.addWorktree(path, branch: "active")
        let fixture = try CleanupShardFixture()
        defer { try? fixture.remove() }
        let ctx = fixture.context(projects: [.init(repoRoot: sb.repo, origins: [.userFolders])])
        let engine = CleanupEngine(sources: [WorktreeMeasurementSource()])
        let edit = Date().addingTimeInterval(2 * 86400)
        for file in [".env.local", "notes/draft"] {
            try sb.write(file, "edit", in: path)
            try FileManager.default.setAttributes([.modificationDate: edit], ofItemAtPath: path + "/" + file)
            let scan = CleanupModel.scanRepos(ctx, engine: engine, logURL: tempLog(sb), readOnly: true)
            let copy = try XCTUnwrap(scan.rows.first)
            XCTAssertEqual(copy.verdict, .cleanMerged)
            XCTAssertTrue(copy.node.changes.isEmpty)
            XCTAssertFalse(copy.preselectedForCleanup(now: edit.addingTimeInterval(86_399)))
            XCTAssertFalse(copy.preselectedForCleanup(now: edit.addingTimeInterval(86_401)))
            XCTAssertNotNil(copy.snapshotWarning)
            try WTCases.setModified(path + "/" + file, secondsAgo: 86400)
        }
    }

    func testIgnoredBuildAppIsWarnedAndNeverPreselected() throws {
        let sb = try WTSandbox(), wt = sb.repo + "/.claude/worktrees/release"
        try sb.write(".git/info/exclude", "build/\n")
        try sb.addWorktree(wt, branch: "release")
        try sb.write("build/Cala.app/Contents/MacOS/Cala", "signed artifact", in: wt)
        let fixture = try CleanupShardFixture()
        defer { try? fixture.remove() }
        let ctx = fixture.context(projects: [.init(repoRoot: sb.repo, origins: [.userFolders])])
        let scan = CleanupModel.scanRepos(ctx, engine: CleanupEngine(sources: [WorktreeMeasurementSource()]),
                                          logURL: tempLog(sb), readOnly: true)
        let row = try XCTUnwrap(scan.rows.first)
        XCTAssertEqual(row.verdict, .cleanMerged)
        XCTAssertTrue(row.agentManaged)
        XCTAssertEqual(row.node.ignoredFiles, 1)
        XCTAssertFalse(row.preselectedForCleanup(now: .distantFuture))
        XCTAssertEqual(row.warning, "Se perderán los archivos ignorados (1).")
        XCTAssertNotNil(WorktreeCleanupCore.remove(row.node, repoRoot: sb.repo, confirmed: true, busyDirs: []))
        XCTAssertTrue(wtExists(wt + "/build/Cala.app/Contents/MacOS/Cala"))
        XCTAssertTrue(WTCases.calaRefs(sb).isEmpty)
    }

    func testRegenerableIgnoredFoldersDoNotCountAsWorktreeActivity() throws {
        let sb = try WTSandbox()
        try sb.write(".git/info/exclude", "notes/\n.next/\nDerivedData/\n.gradle/\ntarget/\ndist/\n")
        let path = sb.repo + "/.claude/worktrees/finished"
        try sb.addWorktree(path, branch: "finished")
        let edit = Date().addingTimeInterval(2 * 86400)
        for file in ["node_modules/pkg/ignored", ".next/cache/out", "DerivedData/result", ".gradle/cache",
                     "target/output", "dist/bundle", "notes/.venv/bin/tool"] {
            try sb.write(file, "generated", in: path)
            try FileManager.default.setAttributes([.modificationDate: edit], ofItemAtPath: path + "/" + file)
        }
        let fixture = try CleanupShardFixture()
        defer { try? fixture.remove() }
        let ctx = fixture.context(projects: [.init(repoRoot: sb.repo, origins: [.userFolders])])
        let scan = CleanupModel.scanRepos(ctx, engine: CleanupEngine(sources: [WorktreeMeasurementSource()]),
                                         logURL: tempLog(sb), readOnly: true)
        let row = try XCTUnwrap(scan.rows.first)
        XCTAssertFalse(row.preselectedForCleanup(now: edit))
        XCTAssertEqual(row.node.ignoredFiles, 7)
        XCTAssertNotNil(row.snapshotWarning)
        try sb.write(".env.local", "secret", in: path)
        let changed = try WTCases.node(sb, path)
        XCTAssertEqual(changed.ignoredFiles, 8)
    }

    func testWorktreeWithIncompleteActivityCheckRequiresManualSelection() throws {
        let sb = try WTSandbox()
        try sb.write(".git/info/exclude", "notes/\n")
        let path = sb.repo + "/.claude/worktrees/finished"
        try sb.addWorktree(path, branch: "finished")
        let notes = URL(fileURLWithPath: path + "/notes")
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: false)
        for i in 0..<4096 {
            try Data().write(to: notes.appendingPathComponent("note-\(i)"))
        }
        let fixture = try CleanupShardFixture()
        defer { try? fixture.remove() }
        let ctx = fixture.context(projects: [.init(repoRoot: sb.repo, origins: [.userFolders])])
        let engine = CleanupEngine(sources: [WorktreeMeasurementSource()])
        let log = tempLog(sb)
        let scan = CleanupModel.scanRepos(ctx, engine: engine, logURL: log, readOnly: true)
        let copy = try XCTUnwrap(scan.rows.first)
        XCTAssertTrue(copy.node.ignoredActivityIncomplete)
        XCTAssertTrue(copy.canSelectForCleanup)
        XCTAssertFalse(copy.preselectedForCleanup(now: .distantFuture))
        let refreshed = CleanupModel.scanRepos(ctx, engine: engine, logURL: log, readOnly: true)
        XCTAssertEqual(try XCTUnwrap(refreshed.rows.first).lastActivity, copy.lastActivity)
    }

    func testProgressiveClassificationNeverWithdrawsPublishedWorktrees() throws {
        let sb = try WTSandbox()
        let paths = ["idle", "busy", "review"].map { sb.repo + "/.claude/worktrees/" + $0 }
        for path in paths { try sb.addWorktree(path, branch: (path as NSString).lastPathComponent) }
        try sb.write("draft", "unfinished", in: paths[2])
        let fixture = try CleanupShardFixture()
        defer { try? fixture.remove() }
        let ctx = fixture.context(projects: [.init(repoRoot: sb.repo, origins: [.userFolders])], busy: { [paths[1]] })
        var published = Set<String>()
        var batches = 0
        let scan = CleanupModel.scanRepos(ctx, engine: CleanupEngine(sources: [WorktreeMeasurementSource()]),
                                          logURL: tempLog(sb), readOnly: true, onRow: { row in
            if published.insert(row.id).inserted {
                XCTAssertTrue(row.checkingState && row.measuringSize)
                XCTAssertNil(row.node.pinnedInventory)
            }
            XCTAssertTrue(row.canSelectForCleanup)
            if row.id == paths[1] { XCTAssertTrue(row.isInUse) }
            if row.id == paths[2] { XCTAssertNotNil(row.warning) }
            batches += 1
        })
        XCTAssertEqual(batches, paths.count * 3)
        XCTAssertEqual(published, Set(paths))
        XCTAssertEqual(published, Set(scan.rows.map(\.id)))
        let model = CleanupModel()
        model.worktrees = scan.rows
        for filter in [CleanupFilter.safe, .all] {
            model.filter = filter
            let items = model.visibleSections.flatMap(\.items)
            XCTAssertTrue(items.allSatisfy(model.canSelect))
            XCTAssertEqual(items.contains { $0.id == paths[1] }, filter == .all)
        }
    }

    func testSafeVisibleRowsNeverDisappearDuringProgressiveClassification() throws {
        let sb = try WTSandbox()
        let model = CleanupModel()
        var copies = try ["finished", "dirty", "busy"].map { name -> WorktreeRow in
            let path = sb.repo + "/.claude/worktrees/" + name
            try sb.addWorktree(path, branch: name)
            if name == "dirty" { try sb.write("draft", "keep", in: path) }
            var node = try WTCases.node(sb, path)
            node.lastActivity = Date(timeIntervalSinceNow: -172_800)
            return WorktreeRow(repoRoot: sb.repo, mainBranch: "main", node: node,
                               agentManaged: true, deleteBytes: 1024, checkingState: true)
        }
        var tool = offer("toolCaches:pnpm", source: .toolCaches)
        tool.isMeasuring = true
        tool.discovery = .init(generation: UUID(), home: sb.base, claimed: [])
        let browser = offer("browsers:default", source: .browsers)
        var seen = Set<String>()
        func publish(_ expected: Set<String>, line: UInt = #line) {
            model.worktrees = copies
            model.rows = [browser, tool]
            model.restoreChoices()
            let ids = Set(model.visibleSections.flatMap(\.items).map(\.id))
            XCTAssertEqual(model.filter, .safe, line: line)
            XCTAssertTrue(seen.isSubset(of: ids), line: line)
            XCTAssertEqual(ids, expected, line: line)
            seen = ids
        }
        publish([browser.id])
        copies[0].checkingState = false
        copies[0].measuringSize = true
        let expected: Set<String> = [browser.id, copies[0].id]
        publish(expected)
        copies[0].measuringSize = false
        publish(expected)
        copies[1].checkingState = false
        publish(expected)
        copies[2].node = WorktreeInventory.assumeBusy(copies[2].node)
        copies[2].checkingState = false
        publish(expected)
        tool.safety = .review
        tool.warning = "Review the store"
        tool.isMeasuring = false
        publish(expected)
        let section = try XCTUnwrap(model.visibleSections.first { $0.id == "worktrees" })
        let project = try XCTUnwrap(section.children.first)
        XCTAssertEqual(project.children.count, 1)
        model.expansion.toggle(project)
        XCTAssertEqual(model.filter, .safe)
        model.filter = .all
        XCTAssertEqual(Set(model.visibleSections.flatMap(\.items).map(\.id)),
                       expected.union([copies[1].id, copies[2].id, tool.id]))
    }

    func testProgressWaitsForEachSectionAndIncludesWorktreeCounts() {
        var progress = CleanupScanProgress()
        XCTAssertEqual(progress.fraction, 0)
        progress.worktrees = (4, 12)
        XCTAssertTrue(progress.phase.contains("4") && progress.phase.contains("12"))
        let partial = progress.fraction
        var preview = offer("pending", source: .browsers)
        preview.isMeasuring = true
        progress.discovered(.browsers, rows: [preview])
        XCTAssertTrue(progress.loading("temporary"))
        progress.measured(.browsers)
        XCTAssertFalse(progress.loading("temporary"))
        XCTAssertTrue(progress.loading("conversations"))
        progress.discovered(.agentHistory, rows: [])
        XCTAssertFalse(progress.loading("conversations"))
        XCTAssertGreaterThan(progress.fraction, partial)
        XCTAssertLessThan(progress.fraction, 1)
    }

    func testMissingPendingMarkDoesNotBlockMeasuredSelection() throws {
        for result: Int64? in [nil, 0] {
            let model = CleanupModel()
            let ready = offer("ready", source: .browsers)
            var pending = offer("pending", source: .browsers)
            pending.isMeasuring = true
            model.rows = [ready, pending]
            model.toggleAllSelection()
            XCTAssertFalse(model.canRemove)
            pending.isMeasuring = false
            pending.estimate = result.map { .init(bytes: $0, kind: .exact) }
            model.rows = [ready, pending]
            model.restoreChoices()
            XCTAssertTrue(model.canRemove)
            XCTAssertEqual(model.selectionCount, 1)
            XCTAssertFalse(model.message.isEmpty)
        }
        let fixture = try CleanupShardFixture()
        defer { try? fixture.remove() }
        var missing = offer("missing", source: .worktrees)
        missing.measureRoots = [fixture.home + "/missing"]
        XCTAssertNil(WorktreeMeasurementSource().measure(missing, fixture.context()))
    }

    func testMeasuringOffersCanBeCheckedWhileUnavailableAndEmptyOffersStayHidden() throws {
        let model = CleanupModel()
        var pending = offer("pending", source: .browsers)
        pending.isMeasuring = true
        var zero = offer("empty", source: .browsers)
        zero.estimate?.bytes = 0
        var unavailable = offer("unavailable", source: .browsers)
        unavailable.safety = .showOnly
        model.rows = [zero, pending, unavailable]
        for filter in CleanupFilter.allCases {
            model.filter = filter
            let items = model.visibleSections.flatMap(\.items)
            XCTAssertEqual(items.map(\.id), [pending.id])
            XCTAssertTrue(items.allSatisfy(model.canSelect))
        }
        let child = try XCTUnwrap(model.visibleSections.first?.children.first)
        model.toggleSelection(child)
        XCTAssertEqual(model.groupSelection(child), .on)
        XCTAssertFalse(model.canRemove)
        model.rows[1].isMeasuring = false
        model.restoreChoices()
        XCTAssertTrue(model.canRemove)
        XCTAssertEqual(model.selected, [pending.id])
        XCTAssertEqual(model.visibleSections.flatMap(\.items).map(\.id), [pending.id])
    }

    func testProgressiveWorktreeRowsUseCanonicalRepositoryThroughSymlink() throws {
        let sb = try WTSandbox()
        let path = sb.repo + "/.claude/worktrees/finished"
        try sb.addWorktree(path, branch: "finished")
        let fixture = try CleanupShardFixture()
        defer { try? fixture.remove() }
        let alias = fixture.home + "/alias"
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: sb.base)
        let aliasedRepo = alias + "/repo"
        XCTAssertEqual(CleanupDiscoveryPaths(home: alias).directory(aliasedRepo)?.path, sb.repo)

        let base = fixture.context()
        let ctx = CleanupContext(home: alias, environment: base.environment, tools: base.tools, runner: base.runner,
                                 runningApps: [], ownBundleID: nil, busyPaths: { [] },
                                 projects: [aliasedRepo, sb.repo].map { .init(repoRoot: $0, origins: [.userFolders]) },
                                 now: base.now, isCancelled: { false }, sameVolumeAsHome: { _ in true })
        var sawFinal = false
        let result = CleanupModel.scanRepos(ctx, engine: CleanupEngine(sources: [WorktreeMeasurementSource()]),
                                           logURL: tempLog(sb), readOnly: true, onRow: { row in
            XCTAssertEqual(row.repoRoot, sb.repo)
            sawFinal = sawFinal || (!row.checkingState && row.finishedForCleanup)
        })
        XCTAssertTrue(sawFinal)
        XCTAssertEqual(result.rows.map(\.id), [path])
        var copy = try XCTUnwrap(result.rows.first)
        copy.node.lastActivity = .distantPast
        let model = CleanupModel()
        model.worktrees = [copy, copy]
        model.restoreChoices()
        XCTAssertEqual(model.actions, [path: .delete])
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
        XCTAssertTrue(scan.rows.allSatisfy { $0.finishedForCleanup && $0.node.pinnedInventory != nil })
        let safe = try XCTUnwrap(scan.rows.first { $0.id == clean })
        XCTAssertEqual(safe.verdict, .cleanMerged)
        XCTAssertFalse(safe.preselectedForCleanup(now: .distantFuture))
        XCTAssertTrue(safe.canSelectForCleanup)
        let review = try XCTUnwrap(scan.rows.first { $0.id == pending })
        XCTAssertEqual(review.warning, "Sin integrar en main")
        XCTAssertFalse(review.preselectedForCleanup(now: .distantFuture))
        let copy = try XCTUnwrap(scan.rows.first { $0.id == dirty })
        XCTAssertNotNil(copy.snapshotWarning)
        let result = WorktreeRemoval.run(.init(deletions: [copy]), usage: { _ in [] }, finishedOnly: true)
        XCTAssertTrue(result.problems.isEmpty, result.problems.joined())
        XCTAssertFalse(wtExists(dirty))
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

    func testChoicesFollowIdentityAndPersistOnReopen() throws {
        let sb = try WTSandbox()
        let path = sb.base + "/copy"
        try sb.addWorktree(path, branch: "first")
        let model = CleanupModel()
        model.filter = .all
        let first = WorktreeRow(repoRoot: sb.repo, mainBranch: "main", node: try WTCases.node(sb, path), agentManaged: true, deleteBytes: 1024)
        model.worktrees = [first]
        model.setAction(path, .delete)
        model.restoreChoices()
        XCTAssertEqual(model.actions[path], .delete)
        try sb.git(["worktree", "remove", path])
        try sb.addWorktree(path, branch: "second")
        let second = WorktreeRow(repoRoot: sb.repo, mainBranch: "main", node: try WTCases.node(sb, path), agentManaged: true, deleteBytes: 1024)
        XCTAssertNotEqual(first.node.identity, second.node.identity)
        model.worktrees = [second]
        model.restoreChoices()
        XCTAssertNil(model.actions[path])
        model.setAction(path, .delete)
        model.filter = .all
        model.chooseConversation(.allExceptOpen)
        XCTAssertTrue(model.beginWindowSession())
        XCTAssertFalse(model.beginWindowSession())
        model.closeWindow()
        XCTAssertTrue(model.beginWindowSession())
        model.worktrees = [second]
        model.restoreChoices()
        XCTAssertEqual(model.actions[path], .delete)
        XCTAssertEqual(model.conversationFilter, .allExceptOpen)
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
        var measuring: WorktreeRow?
        let result = CleanupModel.scanRepos(ctx, engine: engine, logURL: log, readOnly: true, onRow: { row in
            if row.measuringSize && !row.checkingState { measuring = row }
        })
        let model = CleanupModel()
        model.filter = .all
        model.worktrees = [try XCTUnwrap(measuring)]
        let item = try XCTUnwrap(model.visibleSections.first?.children.first)
        XCTAssertTrue(model.canSelect(try XCTUnwrap(item.item)))
        model.toggleSelection(item)
        XCTAssertEqual(model.groupSelection(item), .on)
        XCTAssertNil(model.requestRemoval())
        model.worktrees = result.rows
        model.restoreChoices()
        XCTAssertEqual(model.actions[path], .delete)
        XCTAssertTrue(model.canRemove)
        let row = try XCTUnwrap(result.rows.first)
        XCTAssertTrue(row.finishedForCleanup)
        XCTAssertEqual(row.id, path)
        let late = path + "/Sources/late-empty-directory"
        try FileManager.default.createDirectory(atPath: late, withIntermediateDirectories: false)
        XCTAssertEqual(try sb.git(["status", "--porcelain"], in: path), "")
        let outcome = WorktreeRemoval.run(.init(deletions: [row]), usage: { _ in [] }, finishedOnly: true)
        XCTAssertTrue(outcome.removed.isEmpty)
        XCTAssertFalse(outcome.problems.isEmpty)
        XCTAssertTrue(wtExists(late))
    }

    func testUnrelatedMainBranchChangeDoesNotInvalidateCheckout() throws {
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
        let problem = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], finishedOnly: true)
        XCTAssertNil(problem)
        XCTAssertFalse(wtExists(path))
        let ref = try XCTUnwrap(WTCases.calaRefs(sb).first)
        XCTAssertEqual(try sb.git(["show", ref + ":project.txt"]), "new work")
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

    func testReviewFoldersStayInMockupOrderRegardlessOfSize() {
        let cards: [CleanupReview.Card] = [
            .init(place: .downloads, bytes: 2), .init(place: .desktop, denied: true),
            .init(place: .trash, bytes: 3), .init(place: .documents, bytes: 5), .init(place: .largeFiles)
        ]
        XCTAssertEqual(CleanupReview(cards: cards).manualCards.map(\.place), [.downloads, .documents, .desktop, .trash])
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
        XCTAssertFalse(WorktreeRow.isAgentCopy("/project/worktrees/task", repo: "/project", codexHome: "/codex"))
        XCTAssertFalse(WorktreeRow.isAgentCopy("/project", repo: "/project", codexHome: "/codex"))
    }

    func testBusyCheckIsScopedToEachResource() throws {
        let fixture = try CacheSourceFixture()
        let idle = try fixture.directory("idle")
        let busy = try fixture.directory("in use")
        let file = try fixture.file("in use/á")
        let usage = WTSandbox.usage(at: file)
        func paths(_ path: String) -> [String]? {
            Cleanup.busyPaths(for: path, includeSelf: true, processUsage: { _ in usage })
        }
        XCTAssertEqual(paths(busy), [busy])
        XCTAssertEqual(paths(file), [file])
        XCTAssertNil(paths(fixture.home + "/missing"))
        XCTAssertEqual(paths(idle), [])
    }

    func testCancelledCloneTaskSkipsProjectPaths() async throws {
        let fixture = try CacheSourceFixture()
        try fixture.directory("repo/.git")
        let candidates = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return Cleanup.projectPaths(extra: [fixture.home], home: fixture.home)
        }.value
        XCTAssertTrue(candidates.isEmpty)
    }

    func testCloneCandidatesUseCodexTablePaths() throws {
        let fixture = try CacheSourceFixture()
        for name in ["single", "double", "a\"b", "comment"] { try fixture.directory(name + "/.git") }
        let config = """
        [projects.'\(fixture.home)/single'] # one
        [projects."\(fixture.home)/double"]
        [projects."\(fixture.home)/a\\\"b"]
        # [projects."\(fixture.home)/comment"]
        [projects.'\(fixture.home)/missing']
        """
        try fixture.file(".codex/config.toml", data: Data(config.utf8))
        XCTAssertEqual(Cleanup.projectPaths(extra: [], home: fixture.home),
                       ["single", "double", "a\"b"].map { fixture.home + "/" + $0 })
    }

    func testCloneCandidatesStopAtCancellation() throws {
        let fixture = try CacheSourceFixture()
        let root = try fixture.directory("projects")
        for i in 0..<12 { try fixture.directory("projects/\(i)/.git") }
        XCTAssertEqual(Cleanup.projectPaths(extra: [root], home: fixture.home).count, 12)
        for limit in [1, 8] {
            var checks = 0
            XCTAssertTrue(Cleanup.projectPaths(extra: [root], home: fixture.home) {
                checks += 1
                return checks >= limit
            }.isEmpty)
            XCTAssertEqual(checks, limit)
        }
    }

    func testConfigurationPointsToProjectSearchInCleanupHeader() throws {
        appLanguageOverride = "en"
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let guide = try String(contentsOf: repo.appendingPathComponent("docs/configuration.md"))
        XCTAssertTrue(guide.contains("in the " + CleanupText.title.text() + " window."))
        XCTAssertTrue(guide.contains("**" + CleanupWindowText.searchProjects + "** in that window's header"))
        XCTAssertTrue(guide.contains("the Disk tray panel opens it with **" + CleanupText.reviewAndFreeSpace.text() + "**"))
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
        })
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

    }
}

extension CleanupTests {
    func testDeletionLeavesLegacyJournalUntouched() throws {
        let sb = try WTSandbox(), wt = sb.base + "/copy"
        let log = tempLog(sb)
        try Data("broken journal".utf8).write(to: log)
        try sb.addWorktree(wt, branch: "copy")
        try sb.write("draft", "keep", in: wt)
        let row = WorktreeRow(repoRoot: sb.repo, mainBranch: "main", node: try WTCases.node(sb, wt))
        let outcome = WorktreeRemoval.run(.init(deletions: [row]), busyDirs: [])
        XCTAssertEqual(outcome.removed, [wt])
        XCTAssertTrue(outcome.problems.isEmpty)
        XCTAssertFalse(wtExists(wt))
        XCTAssertEqual(try String(contentsOf: log), "broken journal")
        XCTAssertFalse(WTCases.listEntry(sb, wt).contains("locked"))
    }
}

final class CleanupFocusReturnTests: XCTestCase {
    private let browser = "/Applications/Browser.app"

    func testOneGuardCoversRelaunchAndResultAndRestoresOnlyOnce() {
        var focus = CleanupFocusReturn(calaWasActive: true)
        focus.expectRelaunch(browser, now: 100)
        focus.resultShown(calaIsActive: true, now: 102)
        XCTAssertEqual(focus.activation(of: browser, secondsSinceUserInput: 10, now: 103), .restore)
        // The browser relaunch and the result share it: a second activation is never fought.
        XCTAssertEqual(focus.activation(of: "/Applications/Other.app", secondsSinceUserInput: 10, now: 104), .ignore)
        XCTAssertTrue(focus.isExpired(now: 104))
    }

    func testLeavesFocusAloneWhenCalaWasNotInFront() {
        var focus = CleanupFocusReturn(calaWasActive: false)
        focus.resultShown(calaIsActive: true, now: 100)
        XCTAssertTrue(focus.isExpired(now: 100))
        XCTAssertEqual(focus.activation(of: browser, secondsSinceUserInput: 10, now: 101), .ignore)
    }

    func testIgnoresActivationLongAfterTheTrigger() {
        var focus = CleanupFocusReturn(calaWasActive: true)
        focus.resultShown(calaIsActive: true, now: 100)
        XCTAssertEqual(focus.activation(of: browser, secondsSinceUserInput: 10, now: 100 + CleanupFocusReturn.window + 1), .ignore)
        XCTAssertTrue(focus.isExpired(now: 100 + CleanupFocusReturn.window + 1))
    }

    func testOwnerSwitchCancelsTheGuardForGoodOnTheBrowserPathToo() {
        var focus = CleanupFocusReturn(calaWasActive: true)
        focus.expectRelaunch(browser, now: 100)
        // Cmd-Tab, a Dock click or a click on another window just happened, even to the relaunched browser.
        XCTAssertEqual(focus.activation(of: browser, secondsSinceUserInput: 0.2, now: 101), .cancel)
        focus.resultShown(calaIsActive: true, now: 102)
        XCTAssertEqual(focus.activation(of: browser, secondsSinceUserInput: 30, now: 103), .ignore)
        XCTAssertTrue(focus.isExpired(now: 103))
    }

    func testSpaceChangeCancelsTheGuard() {
        var focus = CleanupFocusReturn(calaWasActive: true)
        focus.resultShown(calaIsActive: true, now: 100)
        focus.cancel()
        XCTAssertEqual(focus.activation(of: browser, secondsSinceUserInput: 30, now: 101), .ignore)
        XCTAssertTrue(focus.isExpired(now: 101))
    }

    func testResultDoesNotArmWhenCalaIsNotFrontOrAnotherAppTookOverDuringTheRun() {
        var behind = CleanupFocusReturn(calaWasActive: true)
        behind.resultShown(calaIsActive: false, now: 100)
        XCTAssertTrue(behind.isExpired(now: 100))
        XCTAssertEqual(behind.activation(of: browser, secondsSinceUserInput: 30, now: 101), .ignore)
        var superseded = CleanupFocusReturn(calaWasActive: true)
        superseded.expectRelaunch(browser, now: 40)
        // Another app came to the front by itself during the deletion and was left there.
        XCTAssertEqual(superseded.activation(of: "/Applications/Other.app", secondsSinceUserInput: 30, now: 50), .ignore)
        // Not even the relaunched browser is taken back from after that.
        XCTAssertEqual(superseded.activation(of: browser, secondsSinceUserInput: 30, now: 51), .ignore)
        superseded.resultShown(calaIsActive: true, now: 100)
        XCTAssertTrue(superseded.isExpired(now: 100))
        XCTAssertEqual(superseded.activation(of: "/Applications/Other.app", secondsSinceUserInput: 30, now: 101), .ignore)
    }

    func testSelfActivationWhileReadingIsTakenBack() {
        var reading = CleanupFocusReturn(calaWasActive: true)
        reading.resultShown(calaIsActive: true, now: 100)
        XCTAssertEqual(reading.activation(of: "/Applications/Other.app", secondsSinceUserInput: 12, now: 105), .restore)
    }
}
