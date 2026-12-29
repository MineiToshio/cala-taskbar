import XCTest
@testable import Cala

/// The figures, the bar and the advice of the deletion sheet.
final class CleanupTotalsTests: XCTestCase {
    private var base = ""

    override func setUpWithError() throws {
        base = WorktreeCleanupCore.realPath(NSTemporaryDirectory()) + "/totals-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: base)
        super.tearDown()
    }

    /// The number a person reads, with its sign.
    private func read(_ size: String) throws -> Decimal {
        if size.hasPrefix(tx("Under", "Menos de")) { return 0 }
        let parts = size.replacingOccurrences(of: "\u{2212}", with: "").split(whereSeparator: \.isWhitespace)
        let units: [String: Decimal] = ["byte": 1, "bytes": 1, "kb": 1_000, "mb": 1_000_000, "gb": 1_000_000_000, "tb": 1_000_000_000_000]
        let number = try XCTUnwrap(Decimal(string: parts[0].replacingOccurrences(of: ",", with: ".")), size)
        let value = number * (try XCTUnwrap(units[parts[1].lowercased()], size))
        return size.hasPrefix("\u{2212}") ? -value : value
    }

    /// Selected must be exactly the sum of what follows. "Extra space recovered" is not part of the selection.
    private func gap(_ breakdown: CleanupDeletionBreakdown) throws -> Decimal {
        let lines = breakdown.lines
        let rest = try lines.dropFirst().reduce(Decimal(0)) {
            $1.title == tx("Extra space recovered", "Recuperado de más") ? $0 - (try read($1.size)) : $0 + (try read($1.size))
        }
        return try read(lines[0].size) - rest
    }

    func testEveryShownFigureAddsUpExactly() throws {
        func size() -> Int64 { Int64.random(in: 0...(1 << Int64.random(in: 4...41))) }
        var wrong = 0, worst = Decimal(0), example = ""
        for _ in 0..<20_000 {
            var breakdown = CleanupDeletionBreakdown(selected: .init(bytes: 0), deleted: size(), retained: .init(bytes: Bool.random() ? size() : 0),
                                                     pending: .init(bytes: Bool.random() ? size() : 0), later: Bool.random() ? size() : 0)
            let parts = breakdown.deleted + breakdown.retained.bytes + breakdown.pending.bytes + breakdown.later
            breakdown.selected.bytes = max(0, parts + (Bool.random() ? 0 : Bool.random() ? size() : -size()))
            let difference = abs(try gap(breakdown))
            if difference > 0 { wrong += 1 }
            if difference > worst { worst = difference; example = breakdown.lines.map { $0.title + " " + $0.size }.joined(separator: " | ") }
        }
        XCTAssertEqual(wrong, 0, "up to \(worst) bytes: \(example)")
    }

    /// Figures that `diskBytes` can't print exactly in the unit of the largest part: 999 bytes reads "1 kB",
    /// and figures rounded up on one side can add up past the next unit, where fewer digits are printed.
    func testFiguresAtAUnitBoundaryAddUp() throws {
        var breakdowns = [CleanupDeletionBreakdown(selected: .init(bytes: 0), deleted: 289, retained: .init(bytes: 507), later: 203)]
        for bytes: Int64 in [997, 998, 999, 1_000, 1_001, 999_999, 1_000_001, 999_950_000, 999_999_999, 1_000_000_001,
                             999_999_999_999, 1_000_000_000_001] {
            breakdowns.append(.init(selected: .init(bytes: 0), deleted: bytes))
            breakdowns.append(.init(selected: .init(bytes: bytes), deleted: bytes / 2, retained: .init(bytes: bytes - bytes / 2)))
        }
        for (part, total): (Int64, Int64) in [(333_500, 999_999), (333_350_000, 999_999_999), (333_335_000_000, 999_999_999_999)] {
            breakdowns.append(.init(selected: .init(bytes: part), deleted: total, backup: part))
        }
        for breakdown in breakdowns { XCTAssertEqual(try gap(breakdown), 0, "\(breakdown.lines.map(\.size))") }
    }

    func testTheReviewedSplitsAddUp() throws {
        for breakdown in [
            CleanupDeletionBreakdown(selected: .init(bytes: 1_000_000_000), deleted: 995_000_000, retained: .init(bytes: 5_000_000)),
            .init(selected: .init(bytes: 3_208_000_000), deleted: 3_200_000_000, retained: .init(bytes: 8_000_000)),
            .init(selected: .init(bytes: 3_016_000_000), deleted: 2_992_000_000, retained: .init(bytes: 8_000_000),
                  pending: .init(bytes: 8_000_000), later: 8_000_000)
        ] { XCTAssertEqual(try gap(breakdown), 0, "\(breakdown.lines.map(\.size))") }
    }

    /// pnpm links most files from its store: thousands of names go before the first byte comes back.
    func testTheBarNeverGoesBackWhenMostNamesAreLinkedElsewhere() {
        let item = CleanupDeletionRun.Item(id: "w", name: "w", path: nil, estimatedBytes: 1_000_000_000)
        let run = CleanupDeletionRun(items: [item], logger: { _ in })
        XCTAssertTrue(run.begin(item))
        var trail = [0.0]
        let progress = CleanupFS.FileProgress(total: 10_000, bytes: 1_000_000_000, report: {
            run.report($0)
            trail.append(run.snapshot().fraction)
        })
        progress.start()
        for _ in 0..<9_000 { progress.recovered(0); progress.removed() }
        XCTAssertGreaterThan(trail.last ?? 0, 0.5, "It moves while names go")
        for _ in 0..<1_000 { progress.recovered(1_000_000); progress.removed() }
        XCTAssertEqual(zip(trail, trail.dropFirst()).map { $0 - $1 }.max() ?? 1, 0, accuracy: 0.000_001)
        XCTAssertEqual(trail.last ?? 0, 1, accuracy: 0.01)
    }

    func testDockerThatFreedNothingIsNotShownAsFreed() {
        let item = CleanupDeletionRun.Item(id: "docker:images", name: "Docker", path: nil, estimatedBytes: 5_000_000_000, recoversLater: true)
        let run = CleanupDeletionRun(items: [item], logger: { _ in })
        XCTAssertTrue(run.begin(item))
        run.finish(deleted: true, bytes: 0, reason: nil)
        let breakdown = run.snapshot().breakdown
        XCTAssertEqual([breakdown.later, breakdown.difference], [0, 5_000_000_000])
        XCTAssertFalse(breakdown.lines.contains { $0.title.contains("Docker") }, "\(breakdown.lines)")
    }

    func testTheBackupIsSubtractedAndExplained() throws {
        func result(estimate: Int64, backupEstimate: Int64, deleted: Int64, written: Int64, gone: Bool = true) -> CleanupDeletionRun.Snapshot {
            let item = CleanupDeletionRun.Item(id: "w", name: "w", path: nil, estimatedBytes: estimate, backupEstimate: backupEstimate)
            let run = CleanupDeletionRun(items: [item], selection: .init(freed: max(0, estimate - backupEstimate)), logger: { _ in })
            XCTAssertTrue(run.begin(item))
            run.finish(deleted: gone, bytes: deleted, reason: gone ? nil : "Busy.", kept: gone ? nil : true, backup: written)
            return run.snapshot()
        }
        // As expected, less than expected, more than the worktree itself, and written for a worktree that then stayed.
        let exact = result(estimate: 500_000_000, backupEstimate: 80_000_000, deleted: 500_000_000, written: 80_000_000)
        XCTAssertEqual([exact.freed, exact.breakdown.difference], [420_000_000, 0])
        let less = result(estimate: 500_000_000, backupEstimate: 80_000_000, deleted: 500_000_000, written: 30_000_000)
        XCTAssertEqual(less.freed, 470_000_000)
        XCTAssertEqual(less.breakdown.extras, [.backup: 50_000_000])
        let more = result(estimate: 40_000_000, backupEstimate: 80_000_000, deleted: 40_000_000, written: 80_000_000)
        XCTAssertEqual(more.freed, 0)
        XCTAssertEqual(more.breakdown.shortfalls, [.backup: 40_000_000])
        let kept = result(estimate: 500_000_000, backupEstimate: 80_000_000, deleted: 0, written: 80_000_000, gone: false)
        XCTAssertEqual([kept.freed, kept.breakdown.retained.bytes, kept.breakdown.difference], [0, 500_000_000, 0])
        for snapshot in [exact, less, more, kept] {
            XCTAssertEqual(try gap(snapshot.breakdown), 0)
            XCTAssertEqual(snapshot.breakdown.unexplained, 0)
        }
    }

    /// A loss in one item is still shown when another one grew by the same amount.
    func testOneItemNeverHidesWhatAnotherLost() {
        let items = ["a", "b"].map { CleanupDeletionRun.Item(id: $0, name: $0, path: nil, estimatedBytes: 2_000_000_000) }
        let run = CleanupDeletionRun(items: items, logger: { _ in })
        XCTAssertTrue(run.begin(items[0]))
        run.finish(deleted: true, bytes: 1_000_000_000, reason: nil)
        XCTAssertTrue(run.begin(items[1]))
        run.finish(deleted: true, bytes: 3_000_000_000, reason: nil)
        let breakdown = run.snapshot().breakdown
        XCTAssertEqual(breakdown.difference, 0)
        XCTAssertEqual(breakdown.shortfalls, [.unknown: 1_000_000_000])
        XCTAssertEqual(breakdown.extras, [.unknown: 1_000_000_000])
        XCTAssertTrue(run.snapshot().text(for: items[0]).contains(CleanupDeletionBreakdown.missing(.unknown)))
    }

    func testCancelingTheLastMeasurementStopsItAndSaysSo() throws {
        let folder = base + "/folder"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        for i in 0..<50 { try Data([1]).write(to: URL(fileURLWithPath: folder + "/\(i)")) }
        let items = ["a", "b"].map { CleanupDeletionRun.Item(id: $0, name: $0, path: nil, estimatedBytes: 1_000) }
        // 3,000 more come back only if both go.
        let run = CleanupDeletionRun(items: items, selection: .init(freed: 5_000), logger: { _ in })
        XCTAssertTrue(run.begin(items[0]))
        run.finish(deleted: true, bytes: 1_000, reason: nil)
        XCTAssertTrue(run.begin(items[1]))
        run.finish(deleted: false, bytes: 0, reason: "Busy.", kept: true)
        var checks = 0
        let space = CleanupRecoveredSpace(isCancelled: { checks += 1; if checks == 10 { run.requestCancel() }; return run.snapshot().cancellationRequested })
        run.measureRemaining {
            XCTAssertTrue(run.snapshot().isMeasuring)
            return space.remaining([(id: "b", roots: [folder])])
        }
        XCTAssertLessThan(checks, 50)
        let snapshot = run.snapshot()
        XCTAssertFalse(snapshot.isMeasuring)
        XCTAssertEqual([snapshot.breakdown.deleted, snapshot.breakdown.retained.bytes], [1_000, 1_000])
        XCTAssertEqual(snapshot.breakdown.shortfalls, [.unmeasured: 3_000])
    }

    func testDockerThatCouldNotSayHowMuchItFreedIsAnEstimate() throws {
        let item = CleanupDeletionRun.Item(id: "docker:images", name: "Docker", path: nil, estimatedBytes: 5_000_000_000, recoversLater: true)
        let written = try records(item) { $0.finish(deleted: true, bytes: nil, reason: nil) }
        let record = try XCTUnwrap(written.first { $0["type"] as? String == "item" })
        XCTAssertNil(record["dockerFreedBytes"])
        XCTAssertEqual(record["dockerFreedUnknown"] as? Bool, true)
        XCTAssertEqual(written.last?["dockerFreedUnknown"] as? Bool, true)
    }

    private func records(_ item: CleanupDeletionRun.Item, _ finish: (CleanupDeletionRun) -> Void) throws -> [[String: Any]] {
        let history = CleanupHistory(directory: URL(fileURLWithPath: base + "/" + UUID().uuidString))
        let log = history.beginRun(.init(appVersion: "1", appBuild: "1", account: "t", tab: "all"))
        let run = CleanupDeletionRun(items: [item], logger: { _ in }, history: log)
        XCTAssertTrue(run.begin(item))
        finish(run)
        run.complete(.init(result: .init(freed: 0, browserIssues: [], skipped: 0), removedWorktrees: [], processedOfferIDs: []))
        history.flush()
        return try String(contentsOf: history.url, encoding: .utf8).split(separator: "\n").map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
    }

    func testTheHistoryKeepsDockerApartFromWhatTheMacRecovered() throws {
        let docker = CleanupDeletionRun.Item(id: "docker:images", name: "Docker", path: nil, estimatedBytes: 5_000_000_000, recoversLater: true)
        let end = try XCTUnwrap(records(docker) { $0.finish(deleted: true, bytes: 5_000_000_000, reason: nil) }.last)
        XCTAssertEqual(end["freedBytes"] as? Int, 0)
        XCTAssertEqual(end["dockerFreedBytes"] as? Int, 5_000_000_000)
    }

    func testAPartlyDeletedItemSaysWhyAndNeverSendsTheOwnerToTheFinder() throws {
        let rows = [("agentHistory:codex:all", "agentHistory"), ("agentHistory:claude:all", "agentHistory"), ("docker:images", "docker"),
                    ("xcode:derived-data", "xcode"), ("toolCaches:npm", "toolCaches"), ("project:/p", "projects"),
                    ("browsers:chrome", "browsers"), ("/copies/a", "worktrees")]
        var steps = Set<String>()
        for (id, source) in rows {
            let item = CleanupDeletionRun.Item(id: id, name: id, path: nil, estimatedBytes: 10_000, history: .init(
                id: id, title: "Name", source: source, kind: source == "worktrees" ? "worktree" : "offer", estimatedBytes: 10_000))
            var shown: String?
            let written = try records(item) { run in
                run.finish(deleted: false, bytes: 4_000, reason: "The index is busy.", partial: .init(deletedFolders: ["3"], keptFolders: ["2"]))
                shown = run.snapshot().nextStep(for: item)
            }
            let step = try XCTUnwrap(shown, id)
            XCTAssertFalse(step.contains("Finder"), "\(id): \(step)")
            steps.insert(step)
            let record = try XCTUnwrap(written.first { $0["type"] as? String == "item" })
            XCTAssertTrue((record["reason"] as? String)?.contains("The index is busy.") == true, "\(id): \(record["reason"] ?? "-")")
            XCTAssertEqual(record["nextStep"] as? String, step, id)
        }
        XCTAssertGreaterThanOrEqual(steps.count, 7, "Each source has its own advice")
    }

    // MARK: What the window says

    func testTheResultCountsEachOutcomeOnceAndCallsWhatWasNotRunTheSameEverywhere() {
        let items = ["a", "b", "c", "d"].map { CleanupDeletionRun.Item(id: $0, name: $0, path: nil, estimatedBytes: 1_000) }
        let run = CleanupDeletionRun(items: items, logger: { _ in })
        XCTAssertTrue(run.begin(items[0]))
        run.finish(deleted: true, bytes: 1_000, reason: nil)
        XCTAssertTrue(run.begin(items[1]))
        run.finish(deleted: false, bytes: 0, reason: "Busy.", kept: false)
        run.requestCancel()
        run.complete(.init(result: .init(freed: 1_000, browserIssues: [], skipped: 1), removedWorktrees: [], processedOfferIDs: []))
        let snapshot = run.snapshot(), notRun = tx("Not run", "Sin ejecutar")
        XCTAssertEqual(snapshot.counts, tx("Deleted: 1 · Failed: 1 · Not run: 2", "Borrados: 1 · Fallidos: 1 · Sin ejecutar: 2"))
        XCTAssertEqual(snapshot.text(for: items[3]), notRun)
        XCTAssertTrue(snapshot.breakdown.lines.contains { $0.title == notRun })
        XCTAssertFalse(snapshot.breakdown.lines.contains { $0.title == tx("Kept", "Conservado") }, "Nothing was kept: one failed")
    }

    func testProgressShowsGroupedFilesWithTheirBytes() {
        let previous = appLanguageOverride
        defer { appLanguageOverride = previous }
        let item = CleanupDeletionRun.Item(id: "a", name: "a", path: nil, estimatedBytes: 646_700_000)
        let run = CleanupDeletionRun(items: [item], logger: { _ in })
        XCTAssertTrue(run.begin(item))
        appLanguageOverride = "en"
        XCTAssertEqual(run.snapshot().deletionText(.init(deleted: 0, total: 18_002)), "0 of 18,002 files deleted")
        run.report(.bytesDeleted(281_000_000, total: 646_700_000))
        XCTAssertEqual(run.snapshot().deletionText(.init(deleted: 17_421, total: 18_002)), "17,421 of 18,002 files deleted · 281 MB of 646.7 MB")
        appLanguageOverride = "es"
        XCTAssertEqual(run.snapshot().deletionText(.init(deleted: 17_421, total: 18_002)), "17.421 de 18.002 archivos borrados · 281 MB de 646,7 MB")
    }

    func testFileSyncIsNeverSomethingToClose() {
        func owner(_ name: String) -> WorktreeProcessUsage.Owner { .init(pid: 900, name: name, identity: nil) }
        let sync = owner("fileproviderd"), node = owner("node")
        XCTAssertEqual(CleanupNextStep.free([sync]), .waitForSync)
        XCTAssertEqual(CleanupNextStep.free([sync, node]), .closeApps)
        XCTAssertEqual(CleanupNextStep.free([node]), .closeApps)
        for text in [CleanupUse.inUse(by: [sync]), CleanupStatus.observedUse(sync, protected: true).label,
                     CleanupStatus.observedUse(sync, protected: true).detail ?? "", CleanupUse.inUse(by: [sync, node])] {
            XCTAssertFalse(text.contains("fileproviderd"), text)
        }
        XCTAssertTrue(CleanupUse.inUse(by: [sync]).contains("iCloud"))
    }

    // MARK: Worktrees count what they give back, not what they take

    private func unsavedWorktree(size: Int64, unsaved: Int64) -> WorktreeRow {
        var node = WorktreeNode(path: base + "/repo/.claude/worktrees/w", branch: "w", head: "27b521c", locked: false,
                                detached: false, identity: WorktreeDirectoryID.read(base))
        node.ownershipVerified = true
        node.changes = [WorktreeFileChange(path: "draft.bin", status: "??", kind: .unique, matchedRef: nil, added: 0,
                                           removed: 0, bytes: unsaved, fingerprint: "")]
        return WorktreeRow(repoRoot: base + "/repo", mainBranch: "main", node: node, agentManaged: true, deleteBytes: size)
    }

    func testTitleSectionRowAndConfirmationLeaveOutWhatTheBackupKeeps() throws {
        for (size, unsaved) in [(Int64(40_000_000), Int64(20_971_520)), (100_000_000, 20_971_520), (100_000_000, 64)] {
            let row = unsavedWorktree(size: size, unsaved: unsaved)
            let net = size - min(size, row.node.backupEstimate), held = size - net
            let item = CleanupItem.worktree(row)
            let leaf = CleanupNode(id: row.id, title: "w", item: item)
            let section = CleanupNode(id: "worktrees", title: "Worktrees", kind: .section, children: [leaf]).cachingAggregates()
            let model = CleanupModel()
            XCTAssertEqual(model.inventoryBytes([section]), net, "title")
            XCTAssertEqual(CleanupSizeLabel(items: section.items) { _ in true }?.total, diskBytes(net), "section")
            XCTAssertEqual(CleanupSizeLabel(items: leaf.items) { _ in false }?.total, diskBytes(net), "row")
            let confirmation = CleanupConfirmation(offers: [], worktrees: [row], total: .init(freed: net))
            XCTAssertEqual(confirmation.title, tx("Free up \(diskBytes(net))?", "¿Liberar \(diskBytes(net))?"))
            let note = WorktreeRow.backupNote(held < 1_000_000 ? 0 : held)
            XCTAssertEqual(model.backupNote(leaf), note)
            XCTAssertEqual(confirmation.backupNotice, note)
            XCTAssertEqual(note?.contains(diskBytes(held)), held < 1_000_000 ? nil : true)
        }
    }

    func testADeletedWorktreeDoesNotCallTheBackupFreeSpace() {
        let item = CleanupDeletionRun.Item(id: "w", name: "w", path: nil, estimatedBytes: 40_000_000, backupEstimate: 40_000_000)
        let run = CleanupDeletionRun(items: [item], selection: .init(freed: 0), logger: { _ in })
        XCTAssertTrue(run.begin(item))
        run.finish(deleted: true, bytes: 40_000_000, reason: nil, backup: 40_000_000)
        let snapshot = run.snapshot(), none = diskBytes(0), backup = diskBytes(40_000_000)
        XCTAssertEqual(snapshot.freed, 0)
        XCTAssertEqual(snapshot.text(for: item),
                       tx("Deleted · \(none) freed · \(backup) saved in the backup", "Borrado · \(none) liberados · \(backup) guardados en la copia"))
    }

    // MARK: Shares of the rounding

    func testAFewKilobytesNeverShowAsAWholeUnit() throws {
        let breakdown = CleanupDeletionBreakdown(selected: .init(bytes: 1_005_000_000), deleted: 1_009_980_000, backup: 5_000_000)
        XCTAssertEqual(breakdown.difference, 20_000)
        XCTAssertFalse(breakdown.lines.contains { $0.title == tx("Not recovered", "Sin recuperar") }, "\(breakdown.lines.map(\.size))")
        let lines = breakdown.lines
        XCTAssertEqual(try read(lines[0].size), try read(lines[1].size) + read(lines[2].size))
    }

    // MARK: Canceling inside one row

    func testCancelingInsideTheOnlyRowSaysCanceled() {
        for notRun in ["2", nil] {
            let item = CleanupDeletionRun.Item(id: "a", name: "a", path: nil, estimatedBytes: 1_000)
            let run = CleanupDeletionRun(items: [item], logger: { _ in })
            XCTAssertTrue(run.begin(item))
            run.requestCancel()
            run.finish(deleted: notRun == nil, bytes: 500, reason: nil,
                       partial: notRun.map { .init(deletedFolders: ["1"], keptFolders: [], notRun: $0) })
            run.complete(.init(result: .init(freed: 500, browserIssues: [], skipped: 0), removedWorktrees: [], processedOfferIDs: []))
            XCTAssertEqual(run.snapshot().resultTitle,
                           notRun == nil ? CleanupWindowText.done : tx("Cleanup canceled", "Limpieza cancelada"))
        }
    }

    func testAPartlyDeletedConversationRowSaysItsReasonOnce() {
        func text(_ id: String, kept: String, reason: String) -> String {
            let item = CleanupDeletionRun.Item(id: id, name: id, path: nil, estimatedBytes: 10_000, history: .init(
                id: id, title: "Name", source: "agentHistory", estimatedBytes: 10_000))
            let run = CleanupDeletionRun(items: [item], logger: { _ in })
            XCTAssertTrue(run.begin(item))
            run.finish(deleted: false, bytes: 4_000, reason: reason, partial: .init(deletedFolders: ["3"], keptFolders: [kept]))
            return run.snapshot().text(for: item)
        }
        let open = "2 conversations: with open files", count = "Conversations kept because they are open: 2"
        for id in ["agentHistory:codex:all", "agentHistory:claude:all"] {
            XCTAssertFalse(text(id, kept: open, reason: count).contains(count), id)
        }
        let left = "Codex left some conversation files in place."
        XCTAssertFalse(text("agentHistory:codex:all", kept: "1 file: Codex left them in place", reason: left).contains(left))
        let system = "Permission denied."
        XCTAssertTrue(text("agentHistory:claude:all", kept: "1 conversation: not deleted", reason: system).contains(system))
    }

    func testOneUnsavedFileAndOneCommitAreSingular() {
        var row = unsavedWorktree(size: 1_000, unsaved: 1)
        row.node.orphanCommits = 1
        let details = row.cleanupFacts().compactMap(\.detail).joined(separator: " ")
        XCTAssertTrue(details.contains(tx("Git saves 1 unsaved file.", "Git guarda 1 archivo sin guardar.")), details)
        XCTAssertTrue(details.contains(tx("Git saves 1 commit ", "Git guarda 1 commit ")), details)
    }

    // MARK: Canceling between the parts of one row

    func testCancelingBetweenFoldersOfACacheLeavesTheRestNotRun() throws {
        let fixture = try CacheSourceFixture()
        let roots = try ["Build", "Index", "Logs"].map(fixture.directory)
        let files = try ["Build/a", "Index/b", "Logs/c"].map { try fixture.file($0, data: Data(repeating: 1, count: 8192)) }
        var row = CleanupRow(id: "xcode:test", source: .xcode, title: "Xcode", detail: "", safety: .review, recognized: true,
                             autoMarkable: false, operation: .emptyContents(roots: roots, keep: []))
        for path in roots + files { row.identities[path] = try XCTUnwrap(CleanupFS.Identity.read(path)) }
        var context = fixture.context()
        // The owner cancels while the first folder is being emptied. That one is finished.
        context.stopRequested = { !wtExists(files[0]) }
        let result = CacheSourceSupport.perform(row, fresh: [row], ctx: context)
        XCTAssertEqual(files.map(wtExists), [false, true, true])
        XCTAssertFalse(result.done)
        XCTAssertEqual(result.problems, [])
        XCTAssertEqual(result.partialDeletion, .init(deletedFolders: ["Build"], keptFolders: [], notRun: "Index, Logs"))
    }
}
