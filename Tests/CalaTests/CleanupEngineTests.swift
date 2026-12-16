import Darwin
import XCTest
@testable import Cala

final class CleanupEngineTests: XCTestCase {
    private var base: String!
    private var home: String!

    override func setUpWithError() throws {
        let tmp = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(tmp) }
        base = String(cString: tmp) + "/cala-cleanup-tests-\(UUID())"
        home = base + "/home"
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(atPath: base)
    }

    func testAcceptableRootTable() throws {
        let caches = try directory("Library/Caches")
        let cache = try directory("Library/Caches/Café")
        let support = try directory("Library/Application Support")
        let documents = try directory("Documents")
        let desktop = try directory("Desktop")
        let downloads = try directory("Downloads")
        let file = try write("Library/Caches/sample")
        let table: [(String, Bool)] = [
            (cache, true), (cache + "/", true), (caches, true), (home, false), (home + "/", false),
            (base, false), ("/", false), ("~", false), ("relative", false), (caches + "/../", false),
            (caches + "/missing", false), (file, false), (home + "/Library", false), (support, false),
            (documents, false), (desktop, false), (downloads, false), ("/Applications", false),
            ("/System", false), ("/Library", false), ("/usr", false), ("/bin", false),
            ("/opt/homebrew", false), ("/usr/local", false)
        ]
        for (path, acceptable) in table {
            XCTAssertEqual(CleanupFS.isAcceptableRoot(path, home: home), acceptable, path)
        }
        XCTAssertTrue(CleanupFS.sameVolumeAsHome(cache, home: home))
    }

    func testEmptyContentsNeverFollowsSymlinks() throws {
        let outside = base + "/outside"
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: false)
        let outsideFile = outside + "/keep"
        try Data("important".utf8).write(to: URL(fileURLWithPath: outsideFile))
        let root = try directory("cache")
        _ = try write("cache/nested/remove")
        try FileManager.default.createSymbolicLink(atPath: root + "/link", withDestinationPath: outside)
        try FileManager.default.createSymbolicLink(atPath: root + "/file-link", withDestinationPath: outsideFile)

        XCTAssertEqual(CleanupFS.emptyContents(roots: [root], keep: [], context: context()), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root), [])
        XCTAssertEqual(try String(contentsOfFile: outsideFile, encoding: .utf8), "important")
    }

    func testEmptyContentsKeepsRootKeepListAndBusyChildren() throws {
        let root = try directory("cache")
        let kept = try write("cache/kept/stays")
        let sibling = try write("cache/kept/goes")
        let busy = try write("cache/in-use/open")
        let otherBusyChild = try write("cache/in-use/related")
        let removed = try write("cache/remove")
        let problems = CleanupFS.emptyContents(roots: [root], keep: [kept], context: context(busy: { [busy] }))

        XCTAssertEqual(problems, [])
        for path in [root, kept, busy, otherBusyChild] { XCTAssertTrue(exists(path), path) }
        for path in [sibling, removed] { XCTAssertFalse(exists(path), path) }
    }

    func testRootSymlinkRefused() throws {
        let target = try directory("real")
        let file = try write("real/sub/stays")
        let link = home + "/alias"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
        for path in [link, link + "/", link + "/sub"] {
            XCTAssertFalse(CleanupFS.isAcceptableRoot(path, home: home))
            XCTAssertFalse(CleanupFS.emptyContents(roots: [path], keep: [], context: context()).isEmpty)
            XCTAssertFalse(CleanupFS.removeItems([path], context: context()).isEmpty)
        }
        XCTAssertTrue(exists(file))
    }

    func testUnknownBusyStateRefusesDirectDeletion() throws {
        let file = try write("cache/file")
        let unavailable = context(busy: { nil })
        XCTAssertFalse(CleanupFS.emptyContents(roots: [home + "/cache"], keep: [], context: unavailable).isEmpty)
        XCTAssertFalse(CleanupFS.removeItems([file], context: unavailable).isEmpty)
        XCTAssertTrue(exists(file))
        XCTAssertEqual(CleanupFS.removeItems([file], context: context()), [])
        XCTAssertFalse(exists(file))
    }

    func testMeasuredExecutionIgnoresExternalChangesAndCountsReportedWork() throws {
        for direct in [false, true] {
            let path = try write(direct ? "approved-item" : "approved-command")
            let moved = try directory("other-process") + "/" + URL(fileURLWithPath: path).lastPathComponent
            XCTAssertGreaterThan(CleanupMeasure.exact([path], excluding: [], isCancelled: { false }), 0)
            let source = StubSource(id: .projects, act: { row, _ in
                do { try FileManager.default.moveItem(atPath: path, toPath: moved) }
                catch { XCTFail("Could not simulate the external move: \(error)") }
                return .init(rowID: row.id, done: false, problems: ["changed"])
            })
            var offer = row(.projects, "approved", paths: [path])
            if direct { offer.operation = .removeItems([path]) }
            let outcome = try XCTUnwrap(CleanupEngine(sources: [source]).performMeasured([offer], context()).first)
            XCTAssertFalse(outcome.result.done)
            XCTAssertEqual(outcome.freed, 0)
            XCTAssertTrue(exists(moved))
        }

        let partiallyCompleted = StubSource(id: .projects, act: { row, _ in
            .init(rowID: row.id, done: false, problems: ["one item skipped"], freedBytes: 512)
        })
        let result = try XCTUnwrap(CleanupEngine(sources: [partiallyCompleted])
            .performMeasured([row(.projects, "partial")], context()).first)
        XCTAssertEqual(result.freed, 512)
    }

    func testCancellationBetweenRowsDoesNotInterruptTheActiveSource() {
        let rows = [row(.projects, "first"), row(.projects, "second")]
        let items = rows.map { CleanupDeletionRun.Item(id: $0.id, name: $0.title, path: nil) }
        let run = CleanupDeletionRun(items: items, logger: { _ in })
        let source = StubSource(id: .projects, act: { row, context in
            XCTAssertEqual(row.id, rows[0].id)
            run.requestCancel()
            XCTAssertFalse(context.isCancelled())
            return .init(rowID: row.id, done: true, freedBytes: 42)
        })
        let results = CleanupEngine(sources: [source]).performMeasured(rows, context(),
            shouldStart: { row in run.begin(items.first { $0.id == row.id }!) },
            progress: run.report, didFinish: { run.finish(deleted: $0.result.done, bytes: $0.freed, reason: nil) })
        XCTAssertEqual(results.map(\.result.rowID), [rows[0].id])
        XCTAssertEqual(run.snapshot().state(for: items[0]), .deleted(42))
        XCTAssertEqual(run.snapshot().state(for: items[1]), .pending)
    }

    func testEmptyContentsMeasuresOnlySuccessfulUnlinksAndKeepsExternalHardLinks() throws {
        let root = try directory("cache")
        let removed = try write("cache/removed")
        let kept = try write("cache/kept")
        let other = try write("external-link")
        try FileManager.default.linkItem(atPath: other, toPath: root + "/linked")
        let expected = CleanupMeasure.exact([removed], excluding: [], isCancelled: { false })
        XCTAssertGreaterThan(expected, 0)
        let result = CleanupFS.emptyContentsMeasured(roots: [root], keep: [kept], context: context())
        XCTAssertTrue(result.problems.isEmpty)
        XCTAssertEqual(result.bytes, expected)
        XCTAssertFalse(exists(removed))
        XCTAssertFalse(exists(root + "/linked"))
        XCTAssertTrue(exists(kept))
        XCTAssertTrue(exists(other))
    }

    func testPermanentRemovalPreservesExistingTrash() throws {
        let existing = try write(".Trash/saved")
        let candidate = try write("history/saved")
        try Data("new".utf8).write(to: URL(fileURLWithPath: candidate))
        XCTAssertEqual(CleanupFS.removeItems([candidate], context: context()), [])
        XCTAssertFalse(exists(candidate))
        XCTAssertEqual(try String(contentsOfFile: existing, encoding: .utf8), "sample")
        let names = try FileManager.default.contentsOfDirectory(atPath: home + "/.Trash")
        XCTAssertEqual(names, ["saved"])
    }

    func testConversationGroupPrevalidatesEveryMember() throws {
        let file = try write("history/chat.jsonl")
        let companion = try directory("history/chat")
        XCTAssertFalse(CleanupFS.removeItems([file, companion + "/missing"], context: context()).isEmpty)
        XCTAssertTrue(exists(file))
        var ctx = context()
        ctx.approvedEntries = [file: try XCTUnwrap(CleanupFS.Identity.read(file))]
        XCTAssertFalse(CleanupFS.removeItems([file, companion], context: ctx).isEmpty)
        XCTAssertTrue(exists(file))
        XCTAssertTrue(exists(companion))
        XCTAssertFalse(exists(home + "/.Trash"))
    }

    func testReplacedFileIsNotUnlinkedEvenAfterInventoryPreflight() throws {
        let root = try directory("approved")
        let file = try write("approved/file")
        let identity = try XCTUnwrap(WorktreeDirectoryID.read(root))
        let pins = try XCTUnwrap(WorktreeCleanupCore.pinnedInventory(root))
        let error = WorktreeCleanupCore.deletePinnedTree(root, identity: identity, inventory: pins, beforeEntry: { path in
            guard path == file else { return }
            do { try Data("edited".utf8).write(to: URL(fileURLWithPath: path), options: .atomic) }
            catch { XCTFail(error.localizedDescription) }
        })
        XCTAssertNotNil(error)
        XCTAssertEqual(try String(contentsOfFile: file), "edited")
    }

    func testEveryEntryIsRecheckedAfterPreflightBeforeUnlink() throws {
        let root = try directory("pinned")
        let original = try write("pinned/child/file")
        let outside = try write("external/file")
        let identity = try XCTUnwrap(WorktreeDirectoryID.read(root))
        let pins = try XCTUnwrap(WorktreeCleanupCore.pinnedInventory(root))
        var swapped = false
        let problem = WorktreeCleanupCore.deletePinnedTree(root, identity: identity, inventory: pins, beforeEntry: { path in
            guard path == root + "/child" else { return }
            do {
                try FileManager.default.moveItem(atPath: path, toPath: path + "-original")
                try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: self.home + "/external")
                swapped = true
            } catch { XCTFail(error.localizedDescription) }
        })
        XCTAssertTrue(swapped)
        XCTAssertNotNil(problem)
        XCTAssertTrue(exists(outside))
        XCTAssertTrue(exists(original))
        XCTAssertTrue(exists(root + "/child-original/file"))
    }

    func testMeasurementReceiverFinishesBeforeItsGenerationIsInvalidated() {
        let cache = CleanupMeasurementCache()
        let engine = CleanupEngine(sources: [StubSource(id: .docker)], cache: cache)
        let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        let invalidating = DispatchSemaphore(value: 0), invalidated = DispatchSemaphore(value: 0)
        let ctx = context(), offer = row(.docker, "images")
        DispatchQueue.global().async {
            engine.measureAll([offer], ctx) { _, _ in
                entered.signal()
                _ = resume.wait(timeout: .now() + 3)
            }
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 3), .success)
        DispatchQueue.global().async {
            invalidating.signal()
            cache.invalidate()
            invalidated.signal()
        }
        XCTAssertEqual(invalidating.wait(timeout: .now() + 3), .success)
        XCTAssertEqual(invalidated.wait(timeout: .now() + 0.1), .timedOut)
        resume.signal()
        XCTAssertEqual(invalidated.wait(timeout: .now() + 3), .success)
    }

    func testReopeningKeepsMeasurementsButRejectsOldGeneration() {
        let count = Counter()
        let source = StubSource(id: .docker, find: { _ in [self.row(.docker, "images")] }, size: { _, _ in
            count.start()
            count.end()
            return .init(bytes: 12, kind: .reported)
        })
        let engine = CleanupEngine(sources: [source]), ctx = context()
        var previous: [CleanupRow] = []
        for _ in 0..<2 {
            var current: [CleanupRow] = []
            engine.discoverAll(ctx) { current = $0 }
            engine.measureAll(current, ctx) { _, value in XCTAssertEqual(value?.bytes, 12) }
            engine.measureAll(previous, ctx) { _, _ in XCTFail("A stale result reached the receiver") }
            previous = current
        }
        XCTAssertEqual(count.calls, 1)
    }

    func testSupersededSelectionCancelsActiveWalker() {
        let entered = expectation(description: "first walker entered"), stopped = expectation(description: "first walker stopped")
        let next = expectation(description: "current result")
        let estimator = CleanupSelectionEstimator { roots in
            if roots == ["/first"] {
                entered.fulfill()
                let deadline = Date().addingTimeInterval(2)
                while DiskEstimate.cancellation?() == false && Date() < deadline { Thread.sleep(forTimeInterval: 0.001) }
                XCTAssertEqual(DiskEstimate.cancellation?(), true)
                stopped.fulfill()
            }
            return 12
        }
        estimator.request(exactRoots: ["/first"], additive: 0) { _ in XCTFail("Old selection published") }
        wait(for: [entered], timeout: 3)
        estimator.request(exactRoots: ["/second"], additive: 0) { _ in next.fulfill() }
        wait(for: [stopped, next], timeout: 3)
    }

    func testOnlyBrowsersArePublishedFromCombinedCacheSource() throws {
        let npm = try directory("Library/Caches/npm")
        let browser = try directory("Library/Caches/browser")
        let projectCache = try directory("Library/Caches/project")
        let other = try directory("Library/Caches/other")
        let early = StubSource(id: .toolCaches, find: { _ in [self.row(.toolCaches, "npm", paths: [npm])] })
        let projects = StubSource(id: .projects, find: { ctx in
            XCTAssertTrue(ctx.claimed.contains(browser))
            return [self.row(.projects, "output", paths: [projectCache])]
        })
        let apps = StubSource(id: .appCaches, find: { ctx in
            let remaining = [npm, browser, projectCache, other].filter { !ctx.claimed.contains($0) }
            let browserRows = remaining.contains(browser) ? [self.row(.browsers, "browser", paths: [browser])] : []
            return browserRows + [self.row(.appCaches, "apps", paths: remaining.filter { $0 != browser })]
        })
        let engine = CleanupEngine(sources: [apps, projects, early])
        var rows: [CleanupRow] = []
        engine.discoverAll(context(), onRows: { rows = $0 })
        XCTAssertEqual(rows.map(\.id), ["toolCaches:npm", "browsers:browser", "projects:output"])
        XCTAssertFalse(rows.flatMap(\.paths).contains(other))
    }

    func testAtMostFourConcurrentMeasures() {
        let count = Counter()
        let engine = CleanupEngine(sources: [StubSource(id: .toolCaches, size: { _, _ in
            count.start()
            Thread.sleep(forTimeInterval: 0.035)
            count.end()
            return .init(bytes: 7, kind: .exact)
        })])
        let rows = (0..<16).map { row(.toolCaches, String($0)) }
        var finished = Set<String>()
        engine.measureAll(rows, context()) { id, estimate in
            XCTAssertEqual(estimate?.bytes, 7)
            finished.insert(id)
        }
        XCTAssertEqual(finished, Set(rows.map(\.id)))
        XCTAssertGreaterThan(count.peak, 1)
        XCTAssertLessThanOrEqual(count.peak, 4)
    }

    func testDiscoveryPublishesCanonicalPathsForSelectionWithoutResolvingAgain() throws {
        let original = try directory("original")
        let other = try directory("other")
        let alias = home + "/alias"
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: original)
        let offer = row(.toolCaches, "alias", paths: [alias])
        let source = StubSource(id: .toolCaches, find: { _ in [offer] })
        var found: [CleanupRow] = []
        let engine = CleanupEngine(sources: [source])
        engine.discoverAll(context()) { found = $0 }
        XCTAssertEqual(found.first?.canonicalSelectionRoots, [WorktreeCleanupCore.realPath(original)])

        try FileManager.default.removeItem(atPath: alias)
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: other)
        XCTAssertTrue(CleanupRules.withoutPreparedOverlaps(found, excluding: [WorktreeCleanupCore.realPath(original)]).isEmpty)
        XCTAssertEqual(CleanupRules.withoutPreparedOverlaps(found, excluding: [WorktreeCleanupCore.realPath(other)]).count, 1)
    }

    func testProgressiveScanPublishesRowsBeforeSlowDiscoveryAndMeasurementFinish() {
        let releaseDiscovery = DispatchSemaphore(value: 0), releaseSize = DispatchSemaphore(value: 0)
        let fast = expectation(description: "fast offer measured while later work is blocked")
        let slow = expectation(description: "slow offer measured")
        let fastRow = row(.toolCaches, "fast"), slowRow = row(.toolCaches, "slow")
        let first = StubSource(id: .toolCaches, find: { _ in [fastRow, slowRow] }, size: { row, _ in
            if row.id == slowRow.id { XCTAssertEqual(releaseSize.wait(timeout: .now() + 5), .success) }
            return .init(bytes: 12, kind: .exact)
        })
        let later = StubSource(id: .projects, find: { _ in
            XCTAssertEqual(releaseDiscovery.wait(timeout: .now() + 5), .success)
            return []
        })
        let engine = CleanupEngine(sources: [first, later]), ctx = context()
        let finished = expectation(description: "scan finished")
        DispatchQueue.global().async {
            engine.scanProgressively(ctx, include: { _ in true }, onBatch: { category, rows in
                if category == .toolCaches { XCTAssertTrue(rows.allSatisfy(\.isMeasuring)) }
            }, onRow: { row in
                XCTAssertFalse(row.isMeasuring)
                (row.id == fastRow.id ? fast : slow).fulfill()
            })
            finished.fulfill()
        }
        wait(for: [fast], timeout: 4)
        releaseDiscovery.signal()
        releaseSize.signal()
        wait(for: [slow, finished], timeout: 4)
    }

    func testSectionPreviewPublishesWhileEarlierClaimsArePending() throws {
        _ = try directory("shared/browser")
        let blocked = DispatchSemaphore(value: 0)
        let preview = expectation(description: "browser rows visible while tool discovery is blocked")
        let verified = expectation(description: "final browser rows respect tool claims")
        let finished = expectation(description: "scan finished")
        let tool = row(.toolCaches, "tool", paths: [home + "/shared"])
        let cache = row(.browsers, "browser", paths: [home + "/shared/browser"])
        let toolSource = StubSource(id: .toolCaches, find: { _ in
            XCTAssertEqual(blocked.wait(timeout: .now() + 5), .success)
            return [tool]
        })
        let browserSource = StubSource(id: .browsers, find: { _ in [cache] })
        let engine = CleanupEngine(sources: [toolSource, browserSource])
        var context = context()
        context.deferChecks = true
        let scan = context
        DispatchQueue.global().async {
            engine.scanProgressively(scan, include: { _ in true }, onBatch: { category, rows in
                if category == .browsers {
                    XCTAssertEqual(rows.first?.operation, CleanupOperation.none)
                    XCTAssertEqual(rows.first?.safety, .showOnly)
                    verified.fulfill()
                }
            }, onPreview: { category, rows in
                if category == .browsers {
                    XCTAssertEqual(rows.first?.id, cache.id)
                    XCTAssertEqual(rows.first?.awaitingClaims, true)
                    preview.fulfill()
                }
            }, onRow: { _ in })
            finished.fulfill()
        }
        wait(for: [preview], timeout: 2)
        blocked.signal()
        wait(for: [verified, finished], timeout: 4)
    }

    func testTranscriptIndexInvalidatesChangedSizeAndTimestamp() throws {
        let url = URL(fileURLWithPath: try write("transcript.jsonl"))
        let cache = URL(fileURLWithPath: try directory("metadata"))
        let activity = Date(timeIntervalSince1970: 123456)
        let summary = CleanupTranscriptIndex.Summary(activity: activity, cwd: home, bytes: 4096)
        func version() -> stat {
            var info = stat()
            XCTAssertEqual(lstat(url.path, &info), 0)
            return info
        }
        let first = CleanupTranscriptIndex(directory: cache)
        XCTAssertEqual(first.summary(url.path, info: version(), refresh: true) { summary }, summary)
        first.save()
        let warm = CleanupTranscriptIndex(directory: cache)
        XCTAssertEqual(warm.summary(url.path, info: version(), refresh: false) { XCTFail("Unexpected read"); return nil }, summary)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([10]))
        try handle.close()
        XCTAssertNil(warm.summary(url.path, info: version(), refresh: false) { XCTFail("Unexpected preview read"); return nil })
        XCTAssertEqual(warm.summary(url.path, info: version(), refresh: true) { summary }, summary)
        warm.save()

        let changedDate = Date(timeIntervalSince1970: 123460)
        try FileManager.default.setAttributes([.modificationDate: changedDate], ofItemAtPath: url.path)
        let changed = CleanupTranscriptIndex(directory: cache)
        XCTAssertNil(changed.summary(url.path, info: version(), refresh: false) { XCTFail("Unexpected preview read"); return nil })
        let refreshed = CleanupTranscriptIndex.Summary(activity: changedDate, cwd: home, bytes: 4096)
        XCTAssertEqual(changed.summary(url.path, info: version(), refresh: true) { refreshed }, refreshed)
    }

    func testSyntheticProgressiveScanBudget() throws {
        let cache = CleanupPreviewCache(directory: URL(fileURLWithPath: try directory("metadata")))
        let groups: [CleanupSourceID] = [.browsers, .projects, .toolCaches]
        for source in groups {
            for number in 0..<1_000 { _ = try write(source.rawValue + "/sample-\(number)") }
        }
        let sources = groups.map { source in
            let folder = home + "/" + source.rawValue
            let row = row(source, "sample", paths: [folder])
            return StubSource(id: source, find: { _ in [row] }, size: { _, ctx in
                cache.allocation(folder, isCancelled: ctx.isCancelled).map { .init(bytes: $0, kind: .upTo) }
            })
        }
        var scan = context()
        scan.deferChecks = true
        let engine = CleanupEngine(sources: sources)
        for _ in 0..<2 {
            let started = ProcessInfo.processInfo.systemUptime
            var measured = Set<String>()
            engine.scanProgressively(scan, include: { _ in true }, onBatch: { _, rows in
                XCTAssertFalse(rows.isEmpty)
                XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 2)
            }, onPreview: { _, _ in }, onRow: { row in
                XCTAssertGreaterThan(row.estimate?.bytes ?? 0, 0)
                measured.insert(row.id)
            })
            XCTAssertEqual(measured.count, groups.count)
            XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 4)
        }
    }

    func testProgressiveScanShowsCachedSizeAndRefreshesIt() {
        let count = Counter()
        let offer = row(.toolCaches, "cache")
        let source = StubSource(id: .toolCaches, find: { _ in [offer] }, size: { _, _ in
            count.start()
            count.end()
            return .init(bytes: Int64(count.calls), kind: .exact)
        })
        let engine = CleanupEngine(sources: [source]), ctx = context()
        for pass in 1...2 {
            engine.scanProgressively(ctx, include: { _ in true }, onBatch: { _, previews in
                XCTAssertEqual(previews.first?.isMeasuring, true)
                XCTAssertEqual(previews.first?.estimate?.bytes, pass == 1 ? nil : 1)
            }, onRow: { row in
                XCTAssertEqual(row.estimate?.bytes, Int64(pass))
                XCTAssertFalse(row.isMeasuring)
            })
        }
        XCTAssertEqual(count.calls, 2)
    }

    func testCacheHitAvoidsSecondMeasure() {
        let count = Counter()
        let engine = CleanupEngine(sources: [StubSource(id: .docker, size: { _, _ in
            count.start()
            count.end()
            return .init(bytes: 12, kind: .reported)
        })])
        let rows = [row(.docker, "images")]
        for _ in 0..<2 {
            engine.measureAll(rows, context()) { _, estimate in
                XCTAssertEqual(estimate, .init(bytes: 12, kind: .reported))
            }
        }
        XCTAssertEqual(count.calls, 1)
    }

    func testPerformInvalidatesCache() {
        let count = Counter()
        var performed: [String] = []
        let tools = StubSource(id: .toolCaches, size: { _, _ in
            count.start()
            count.end()
            return .init(bytes: 42, kind: .exact)
        }, act: { row, _ in
            performed.append(row.id)
            return .init(rowID: row.id, done: true)
        })
        let docker = StubSource(id: .docker, act: { row, _ in
            performed.append(row.id)
            return .init(rowID: row.id, done: true)
        })
        let engine = CleanupEngine(sources: [docker, tools])
        let rows = [row(.docker, "images"), row(.toolCaches, "cache")]
        engine.measureAll([rows[1]], context()) { _, _ in }
        XCTAssertEqual(count.calls, 1)
        XCTAssertTrue(engine.perform(rows, context()).allSatisfy(\.done))
        XCTAssertEqual(performed, [rows[1].id, rows[0].id])
        engine.measureAll([rows[1]], context()) { _, _ in }
        XCTAssertEqual(count.calls, 2)
    }

    func testEstimatorDebouncesToOneUnionMeasure() {
        let count = Counter()
        let a = home + "/a", b = home + "/b"
        let estimator = CleanupSelectionEstimator { roots in
            count.start()
            count.end()
            XCTAssertEqual(roots, [a, b])
            return 20
        }
        let first = expectation(description: "current selection")
        estimator.request(exactRoots: [a], additive: 1) { _ in XCTFail("Superseded selection returned") }
        estimator.request(exactRoots: [b], additive: 2) { _ in XCTFail("Superseded selection returned") }
        estimator.request(exactRoots: [b, a, b, a + "/nested/"], additive: 3) { total in
            XCTAssertEqual(total, 23)
            first.fulfill()
        }
        wait(for: [first], timeout: 3)
        let memoized = expectation(description: "memoized union and new additive value")
        estimator.request(exactRoots: [a, b], additive: 5) { total in
            XCTAssertEqual(total, 25)
            memoized.fulfill()
        }
        wait(for: [memoized], timeout: 3)
        XCTAssertEqual(count.calls, 1)
    }

    func testCheckoutMarkersProtectAncestorsDescendantsAndTheirSiblings() throws {
        for marker in ["directory", "gitfile", "dangling"] {
            let cache = try directory(marker)
            let repo = try directory(marker + "/packages/checkout")
            let file = try write(marker + "/packages/checkout/output/work")
            let sibling = try write(marker + "/unrelated")
            let markerPath = repo + "/.git"
            XCTAssertTrue(CleanupFS.isAcceptableRoot(cache, home: home))
            switch marker {
            case "directory": try FileManager.default.createDirectory(atPath: markerPath, withIntermediateDirectories: false)
            case "gitfile": try Data("gitdir: elsewhere".utf8).write(to: URL(fileURLWithPath: markerPath))
            default: try FileManager.default.createSymbolicLink(atPath: markerPath, withDestinationPath: "missing")
            }
            for root in [cache, repo, repo + "/output"] {
                XCTAssertFalse(CleanupFS.isAcceptableRoot(root, home: home), root)
                XCTAssertFalse(CleanupFS.emptyContents(roots: [root], keep: [], context: context()).isEmpty)
                XCTAssertFalse(CleanupFS.removeItems([root], context: context()).isEmpty)
                XCTAssertFalse(CleanupFS.removeItems([root], context: context()).isEmpty)
            }
            XCTAssertFalse(CleanupFS.removeItems([file], context: context()).isEmpty)
            XCTAssertTrue(exists(file))
            XCTAssertTrue(exists(sibling))
        }
        let file = try write("cache/output")
        _ = try write(".git")
        XCTAssertFalse(CleanupFS.isAcceptableRoot(home + "/cache", home: home))
        XCTAssertFalse(CleanupFS.removeItems([file], context: context()).isEmpty)
        XCTAssertTrue(exists(file))
        XCTAssertFalse(CleanupFS.removeItems([home + "/.git"], context: context()).isEmpty)
    }

    func testArchivesProtectsAncestorsAndContentsOnly() throws {
        let xcode = try directory("Library/Developer/Xcode")
        let archives = xcode + "/Archives"
        let work = try write("Library/Developer/Xcode/Archives/build/payload")
        let sibling = try directory("Library/Developer/Xcode/Archives-old")
        for path in [xcode, archives, archives + "/build"] {
            XCTAssertFalse(CleanupFS.isAcceptableRoot(path, home: home))
            XCTAssertFalse(CleanupFS.emptyContents(roots: [path], keep: [], context: context()).isEmpty)
            XCTAssertFalse(CleanupFS.removeItems([path], context: context()).isEmpty)
            XCTAssertFalse(CleanupFS.removeItems([path], context: context()).isEmpty)
        }
        XCTAssertTrue(exists(work))
        XCTAssertTrue(CleanupFS.isAcceptableRoot(sibling, home: home))
    }

    func testRegenerableProjectExceptionStillProtectsArchives() throws {
        let source = StubSource(id: .projects, act: { row, _ in .init(rowID: row.id, done: true) })
        let engine = CleanupEngine(sources: [source])
        for (folder, expected) in [("repo", true), ("Library/Developer/Xcode/Archives/repo", false)] {
            let repo = try directory(folder)
            _ = try write(folder + "/.git")
            let generated = try directory(folder + "/.build")
            var offer = row(.projects, repo, paths: [generated])
            offer.operation = .projectRegenerable(repoRoot: repo, dirs: [.init(path: generated, kind: ".build")])
            XCTAssertEqual(engine.perform([offer], context()).map(\.done), [expected])
        }
    }

    func testNewlyOpenedXcodeKeepsDerivedDataDuringRun() throws {
        let work = try write("Library/Developer/Xcode/DerivedData/Example/Build/object")
        var apps: [RunningAppInfo] = []
        var refreshes = 0
        let ctx = context(refresh: { refreshes += 1; return apps }, volume: { _ in true })
        let first = StubSource(id: .toolCaches, act: { row, ctx in
            XCTAssertTrue(ctx.runningApps.isEmpty)
            apps = [.init(bundleID: "com.apple.dt.Xcode", name: "Xcode", executableName: nil)]
            return .init(rowID: row.id, done: true)
        })
        let xcode = XcodeSource()
        let derived = try XCTUnwrap(xcode.discover(ctx).first { $0.id == "xcode:derived-data" })
        XCTAssertTrue(derived.isSelectable)
        let result = CleanupEngine(sources: [xcode, first]).perform([derived, row(.toolCaches, "first")], ctx)
        XCTAssertEqual(result.map(\.done), [true, false])
        XCTAssertEqual(refreshes, 2)
        XCTAssertTrue(exists(work))
    }

    func testOverlappingDiscoveriesKeepCurrentClaims() throws {
        let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        var first = context(), second = context()
        first.claimed = ["old"]
        second.claimed = ["new"]
        let oldContext = first
        let source = StubSource(id: .toolCaches, find: { ctx in
            if ctx.claimed == ["old"] {
                entered.signal()
                XCTAssertEqual(resume.wait(timeout: .now() + 5), .success)
            }
            return [self.row(.toolCaches, "shared")]
        }, act: { row, ctx in
            XCTAssertEqual(ctx.claimed, ["new"])
            return .init(rowID: row.id, done: true)
        })
        let engine = CleanupEngine(sources: [source])
        let finished = expectation(description: "superseded scan returned")
        DispatchQueue.global().async {
            engine.discoverAll(oldContext) { _ in XCTFail("Stale discovery delivered") }
            finished.fulfill()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        var rows: [CleanupRow] = []
        engine.discoverAll(second) { rows = $0 }
        resume.signal()
        wait(for: [finished], timeout: 5)
        XCTAssertEqual(engine.perform(rows, context()).map(\.done), [true])
    }

    func testMeasurementFromSupersededDiscoveryCannotPublishOrPopulateCache() throws {
        let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        var calls = 0
        let source = StubSource(id: .docker, find: { _ in [self.row(.docker, "images")] }, size: { _, _ in
            calls += 1
            if calls == 1 {
                entered.signal()
                XCTAssertEqual(resume.wait(timeout: .now() + 5), .success)
            }
            return .init(bytes: Int64(calls), kind: .exact)
        })
        let engine = CleanupEngine(sources: [source]), ctx = context()
        var rows: [CleanupRow] = []
        engine.discoverAll(ctx) { rows = $0 }
        let old = rows
        let finished = expectation(description: "old measurement returned")
        DispatchQueue.global().async {
            engine.measureAll(old, ctx) { _, _ in XCTFail("Stale in-flight measurement delivered") }
            finished.fulfill()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        engine.discoverAll(ctx) { rows = $0 }
        resume.signal()
        wait(for: [finished], timeout: 5)
        engine.measureAll(old, ctx) { _, _ in XCTFail("Stale rows started after a rescan") }
        var sizes: [Int64?] = []
        engine.measureAll(rows, ctx) { _, value in sizes.append(value?.bytes) }
        XCTAssertEqual(sizes, [2])
    }

    func testSelectionPreservesPerRowExclusionsAndOverlappingRoots() throws {
        let root = try directory("npx"), kept = try directory("npx/active")
        let a = try write("npx/removable"), b = try write("npx/active/selected"), c = try write("npx/active/busy")
        for path in [a, b, c] {
            try Data(repeating: 42, count: 65536).write(to: URL(fileURLWithPath: path))
        }
        var parent = row(.toolCaches, "npx", paths: [root])
        parent.measureExcluding = [kept]
        let estimator = CleanupSelectionEstimator()
        func check(_ rows: [CleanupRow], _ expected: Int64) {
            let result = expectation(description: "selection with exclusions")
            estimator.request(exactRows: rows, additive: 7) {
                XCTAssertEqual($0, expected + 7)
                result.fulfill()
            }
            wait(for: [result], timeout: 5)
        }
        let onlyParent = DiskEstimate.reclaimable(roots: [root], excluding: [kept], isCancelled: { false })
        let child = row(.projects, "another-selection", paths: [b])
        let childSize = DiskEstimate.reclaimable(roots: [b])
        XCTAssertGreaterThan(childSize, 0)
        check([parent], onlyParent)
        check([parent, child], onlyParent + childSize)
        parent.measureExcluding = []
        check([parent, child], DiskEstimate.reclaimable(roots: [root]))
    }

    func testPerformAndRescanExpireSelectionMemo() {
        var next: Int64 = 1
        let estimator = CleanupSelectionEstimator { _ in next }
        let engine = CleanupEngine(sources: [StubSource(id: .toolCaches)], cache: .init(selectionEstimator: estimator))
        func check(_ expected: Int64) {
            let result = expectation(description: "fresh selection")
            engine.selectionEstimator.request(exactRoots: [home + "/cache"], additive: 0) {
                XCTAssertEqual($0, expected)
                result.fulfill()
            }
            wait(for: [result], timeout: 5)
        }
        check(1)
        next = 2
        engine.discoverAll(context()) { _ in }
        check(2)
        next = 3
        _ = engine.perform([row(.toolCaches, "cache")], context())
        check(3)
    }

    private func context(busy: @escaping () -> [String]? = { [] }, refresh: (() -> [RunningAppInfo])? = nil,
                         volume: ((String) -> Bool)? = nil) -> CleanupContext {
        let environment = LoginEnvironment(path: [], variables: [:])
        let testHome = home!
        return CleanupContext(home: testHome, environment: environment,
                              tools: ToolLocator(environment: environment, home: testHome, developerToolsInstalled: false),
                              runner: UnusedRunner(), runningApps: [], ownBundleID: nil, busyPaths: busy,
                              projects: [], now: Date(), isCancelled: { false },
                              sameVolumeAsHome: volume ?? { CleanupFS.sameVolumeAsHome($0, home: testHome) },
                              refreshRunningApps: refresh)
    }

    private func row(_ source: CleanupSourceID, _ key: String, paths: [String] = []) -> CleanupRow {
        CleanupRow(id: source.rawValue + ":" + key, source: source, title: key, detail: "", paths: paths,
                   measureRoots: paths, safety: .safe, recognized: true, autoMarkable: true,
                   operation: .emptyContents(roots: paths, keep: []))
    }

    private func directory(_ name: String) throws -> String {
        let path = home + "/" + name
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    private func write(_ name: String) throws -> String {
        let path = home + "/" + name
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        try Data("sample".utf8).write(to: URL(fileURLWithPath: path))
        return path
    }

    private func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    private struct StubSource: CleanupSource {
        let id: CleanupSourceID
        var find: (CleanupContext) -> [CleanupRow] = { _ in [] }
        var size: (CleanupRow, CleanupContext) -> CleanupEstimate? = { _, _ in nil }
        var act: (CleanupRow, CleanupContext) -> CleanupRunResult = { row, _ in .init(rowID: row.id, done: false) }
        func discover(_ ctx: CleanupContext) -> [CleanupRow] { find(ctx) }
        func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? { size(row, ctx) }
        func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult { act(row, ctx) }
    }

    private struct UnusedRunner: ToolRunning {
        func run(_ c: ToolCommand, environment: [String: String], cwd: String, isCancelled: () -> Bool) -> ToolOutput {
            XCTFail("Unexpected tool execution")
            return .init(status: -1, stdout: "", stderr: "", timedOut: false, launchFailed: true)
        }
    }

    private final class Counter {
        private let lock = NSLock()
        private var active = 0
        private(set) var peak = 0
        private(set) var calls = 0

        func start() {
            lock.lock()
            defer { lock.unlock() }
            active += 1
            calls += 1
            peak = max(active, peak)
        }

        func end() {
            lock.lock()
            defer { lock.unlock() }
            active -= 1
        }
    }
}
