import XCTest
@testable import Cala

final class AppCacheSourceTests: XCTestCase {
    private let chromeProfile = "Google/Chrome/Default"
    private let firefoxProfile = "Firefox/Profiles/fixture.default"
    private let chromeEntry = "0123456789abcdef_0"
    private let firefoxEntry = "0123456789ABCDEF0123456789ABCDEF01234567"

    func testOnlyVerifiedPageCacheLeavesAreOffered() throws {
        let fixture = try CacheSourceFixture()
        let base = "Library/Caches/" + chromeProfile
        let marker = try markChromeProfile(fixture)
        let page = try fixture.file(base + "/Cache/Cache_Data/" + chromeEntry, data: chromiumPage())
        let index = try fixture.file(base + "/Cache/Cache_Data/index", data: chromiumIndex())
        let realIndex = try fixture.file(base + "/Cache/Cache_Data/index-dir/the-real-index", data: chromiumPickledIndex())
        let reserved = [
            marker,
            try fixture.file(base + "/Cache/records.txt"),
            try fixture.file(base + "/Service Worker/CacheStorage/" + chromeEntry, data: chromiumPage()),
            try fixture.file(base + "/Code Cache/" + chromeEntry, data: chromiumPage()),
            try fixture.file(base + "/GPUCache/" + chromeEntry, data: chromiumPage()),
            try fixture.file("Library/Caches/Google/Chrome/GrShaderCache/" + chromeEntry, data: chromiumPage()),
            try fixture.file("Library/Application Support/" + chromeProfile + "/Cookies"),
            try fixture.file("Library/Caches/com.example.App/data"),
            try fixture.file("Library/Caches/com.apple.Safari/WebKitCache/" + chromeEntry, data: chromiumPage())
        ]
        let source = AppCacheSource()
        let rows = source.discover(fixture.context())
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(row.title, "Chrome")
        XCTAssertEqual(row.paths, [fixture.home + "/" + base + "/Cache/Cache_Data"])
        XCTAssertTrue(row.isRecommended)

        let result = source.perform(row, fixture.context())
        XCTAssertTrue(result.done)
        XCTAssertGreaterThan(result.freedBytes ?? 0, 0)
        for path in [page, index, realIndex] { XCTAssertFalse(FileManager.default.fileExists(atPath: path)) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: row.paths[0]))
        for path in reserved { XCTAssertTrue(FileManager.default.fileExists(atPath: path)) }
    }

    func testUnverifiedProfilesAndDisguisedDocumentsAreExcluded() throws {
        let fixture = try CacheSourceFixture()
        let backup = "Library/Caches/Google/Chrome/Backup/Cache/"
        let misplaced = try fixture.file(backup + chromeEntry, data: chromiumPage())
        let invoice = try fixture.file(backup + "invoice.pdf", data: Data("%PDF-1.7".utf8))
        let source = AppCacheSource()
        XCTAssertTrue(source.discover(fixture.context()).isEmpty)

        let root = "Library/Caches/" + chromeProfile + "/Cache/Cache_Data/"
        _ = try markChromeProfile(fixture)
        let fake = try fixture.file(root + chromeEntry, data: Data("%PDF-1.7".utf8))
        XCTAssertTrue(source.discover(fixture.context()).isEmpty)
        try FileManager.default.removeItem(atPath: fake)
        let genuine = try fixture.file(root + chromeEntry, data: chromiumPage())
        let extra = try fixture.file(root + "invoice.pdf", data: chromiumPage())
        // Even a file with cache bytes must have a known cache filename.
        let offer = try XCTUnwrap(source.discover(fixture.context()).first)
        XCTAssertEqual(offer.measureExcluding, [extra])
        XCTAssertEqual(source.measure(offer, fixture.context())?.bytes, DiskEstimate.reclaimable(roots: [genuine]))
        XCTAssertTrue(source.perform(offer, fixture.context()).done)
        XCTAssertFalse(FileManager.default.fileExists(atPath: genuine))
        for path in [misplaced, invoice, extra] { XCTAssertTrue(FileManager.default.fileExists(atPath: path)) }
    }

    func testBrowserVariantsAndNewlyOpenedBrowserBlockRemoval() throws {
        let fixture = try CacheSourceFixture()
        try fixture.file("Library/Application Support/" + firefoxProfile + "/prefs.js")
        let firefox = try fixture.file("Library/Caches/" + firefoxProfile + "/cache2/entries/" + firefoxEntry, data: firefoxPage())
        try fixture.file("Library/Caches/" + firefoxProfile + "/cache2/index")
        _ = try markChromeProfile(fixture)
        let chrome = try fixture.file("Library/Caches/" + chromeProfile + "/Cache/" + chromeEntry, data: chromiumPage())
        let source = AppCacheSource()
        let rows = source.discover(fixture.context())
        let opened = try XCTUnwrap(rows.first { $0.title == "Firefox" })
        let closed = try XCTUnwrap(rows.first { $0.title == "Chrome" })
        for id in ["org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly", "org.mozilla.firefox.Custom"] {
            let context = fixture.context(runningApps: [.init(bundleID: id, name: nil, executableName: nil)])
            XCTAssertNotNil(opened.appBlockReason(context.runningApps), id)
            XCTAssertFalse(source.perform(opened, context).done)
        }
        let context = fixture.context(runningApps: [.init(bundleID: "COM.GOOGLE.CHROME", name: nil, executableName: nil)])
        XCTAssertNotNil(closed.appBlockReason(context.runningApps))
        XCTAssertFalse(source.perform(closed, context).done)
        XCTAssertTrue(source.perform(closed, fixture.context()).done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: firefox))
        XCTAssertFalse(FileManager.default.fileExists(atPath: chrome))
        XCTAssertTrue(source.perform(opened, fixture.context()).done)
        XCTAssertFalse(FileManager.default.fileExists(atPath: firefox))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.home + "/Library/Caches/" + firefoxProfile + "/cache2/index"))
    }

    func testFirefoxRejectsDocumentsWithCacheEntryNames() throws {
        let fixture = try CacheSourceFixture()
        try fixture.file("Library/Application Support/" + firefoxProfile + "/prefs.js")
        let path = try fixture.file("Library/Caches/" + firefoxProfile + "/cache2/entries/" + firefoxEntry,
                                    data: Data("%PDF-1.7".utf8))
        XCTAssertTrue(AppCacheSource().discover(fixture.context()).isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
    }

    func testConfiguredCredentialHomeThroughAliasBlocksBrowserCache() throws {
        let fixture = try CacheSourceFixture()
        let cache = try fixture.directory("Library/Caches/" + chromeProfile + "/Cache")
        _ = try markChromeProfile(fixture)
        let page = try fixture.file("Library/Caches/" + chromeProfile + "/Cache/" + chromeEntry, data: chromiumPage())
        let alias = fixture.home + "/credentials"
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: cache)
        let source = AppCacheSource()
        let row = try XCTUnwrap(source.discover(fixture.context()).first)
        let protected = fixture.context(variables: ["HF_HOME": alias])
        XCTAssertTrue(source.discover(protected).isEmpty)
        XCTAssertFalse(source.perform(row, protected).done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: page))
    }

    func testBrowserCatalogIncludesOnlyCacheLeaves() throws {
        let fixture = try CacheSourceFixture()
        let chromium = ["Google/Chrome", "BraveSoftware/Brave-Browser", "Microsoft Edge", "Arc",
                        "Vivaldi", "com.operasoftware.Opera", "Chromium"]
        var roots: [String] = []
        for browser in chromium {
            let profile = browser + "/Default"
            try fixture.file("Library/Application Support/" + profile + "/Preferences")
            let root = "Library/Caches/" + profile + "/Cache"
            try fixture.file(root + "/" + chromeEntry, data: chromiumPage())
            roots.append(fixture.home + "/" + root)
        }
        try fixture.file("Library/Application Support/" + firefoxProfile + "/prefs.js")
        let firefox = "Library/Caches/" + firefoxProfile + "/cache2/entries"
        try fixture.file(firefox + "/" + firefoxEntry, data: firefoxPage())
        roots.append(fixture.home + "/" + firefox)
        let rows = AppCacheSource().discover(fixture.context())
        XCTAssertEqual(rows.count, 8)
        XCTAssertEqual(Set(rows.flatMap(\.paths)), Set(roots))
        XCTAssertTrue(rows.allSatisfy { $0.operation == .emptyContents(roots: $0.paths, keep: []) })
    }

    func testClaimedRootsProtectedDataAndSymlinkedProfilesAreExcluded() throws {
        let fixture = try CacheSourceFixture()
        let parent = "Library/Caches/Google/Chrome/"
        let base = try fixture.directory(parent)
        let cache = try fixture.directory(parent + "Default/Cache")
        _ = try markChromeProfile(fixture)
        try fixture.file(parent + "Default/Cache/" + chromeEntry, data: chromiumPage())
        let target = try fixture.directory("outside")
        try fixture.file("outside/Cache/" + chromeEntry, data: chromiumPage())
        try fixture.file("Library/Application Support/Google/Chrome/Profile 1/Preferences")
        try FileManager.default.createSymbolicLink(atPath: base + "/Profile 1", withDestinationPath: target)
        try fixture.file(parent + "Profile 2/Cache/" + chromeEntry, data: chromiumPage())
        let unverified = try fixture.directory("Library/Application Support/Google/Chrome/Profile 2")
        try FileManager.default.createSymbolicLink(atPath: unverified + "/Preferences",
                                                  withDestinationPath: fixture.home + "/Library/Application Support/" + chromeProfile + "/Preferences")
        let source = AppCacheSource()
        XCTAssertEqual(source.discover(fixture.context()).flatMap(\.paths), [cache])
        XCTAssertTrue(source.discover(fixture.context(claimed: [cache])).isEmpty)
        XCTAssertTrue(source.discover(fixture.context(variables: ["HF_HOME": cache])).isEmpty)
        XCTAssertTrue(source.discover(fixture.context(sameVolumeAsHome: { _ in false })).isEmpty)
    }

    func testUnknownUsageAndChangedEntriesBlockRemoval() throws {
        let fixture = try CacheSourceFixture()
        let base = "Library/Caches/" + chromeProfile + "/Cache"
        let marker = try markChromeProfile(fixture)
        let file = try fixture.file(base + "/" + chromeEntry, data: chromiumPage())
        let source = AppCacheSource()
        let row = try XCTUnwrap(source.discover(fixture.context()).first)
        XCTAssertFalse(source.perform(row, fixture.context(busyPaths: { nil })).done)
        try FileManager.default.removeItem(atPath: marker)
        XCTAssertFalse(source.perform(row, fixture.context()).done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file))
    }

    func testProgressiveBrowserKeepsNewVerifiedCacheFiles() throws {
        let fixture = try CacheSourceFixture()
        let base = "Library/Caches/" + chromeProfile + "/Cache"
        _ = try markChromeProfile(fixture)
        let existing = try fixture.file(base + "/" + chromeEntry, data: chromiumPage())
        var ctx = fixture.context()
        ctx.deferChecks = true
        ctx.previewCache = CleanupPreviewCache(directory: URL(fileURLWithPath: fixture.home + "/previews"))
        let engine = CleanupEngine(sources: [AppCacheSource()])
        var measured: CleanupRow?
        engine.scanProgressively(ctx, include: { _ in true }, onBatch: { _, _ in }, onRow: { measured = $0 })
        let row = try XCTUnwrap(measured)
        XCTAssertNotNil(row.identities[existing])

        let added = try fixture.file(base + "/0123456789abcdef_1", data: chromiumPage())
        let result = try XCTUnwrap(engine.perform([row], ctx).first)
        XCTAssertTrue(result.done, result.problems.joined())
        XCTAssertEqual(result.warnings.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: existing))
        XCTAssertTrue(FileManager.default.fileExists(atPath: added))
    }

    func testUncertainUsageSkipsOnlyAffectedBrowserProfile() throws {
        let fixture = try CacheSourceFixture()
        let profile2 = "Google/Chrome/Profile 2"
        let profile3 = "Google/Chrome/Profile 3"
        let profiles = [chromeProfile, profile2, profile3]
        let pages = try profiles.map { profile in
            try fixture.file("Library/Application Support/" + profile + "/Preferences")
            return try fixture.file("Library/Caches/" + profile + "/Cache/" + chromeEntry, data: chromiumPage())
        }
        let source = AppCacheSource()
        let row = try XCTUnwrap(source.discover(fixture.context()).first)
        let scoped = fixture.context(resourceUsage: { path in
            if path.contains("Profile 2") { return nil }
            if path.contains("Profile 3") { return [pages[2]] }
            return []
        })
        let offers = source.discover(scoped)
        XCTAssertEqual(offers.count, 3)
        XCTAssertEqual(offers.filter(\.isSelectable).map(\.paths), [row.paths])
        let result = source.perform(row, scoped)
        XCTAssertTrue(result.done)
        XCTAssertGreaterThan(result.freedBytes ?? 0, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pages[0]))
        for page in pages.dropFirst() { XCTAssertTrue(FileManager.default.fileExists(atPath: page)) }
    }

    func testCodeCacheNeedsCodeKeyAndSupportsAlternateProfileMarkers() throws {
        let fixture = try CacheSourceFixture()
        let base = "Library/Caches/" + chromeProfile + "/Code Cache/js/"
        let marker = "Library/Application Support/" + chromeProfile + "/"
        try fixture.file(marker + "Secure Preferences")
        let code = try fixture.file(base + chromeEntry, data: chromiumPage(key: "_keyhttps://example.test/"))
        let other = try fixture.file(base + "0123456789abcdef_1", data: chromiumPage())
        let source = AppCacheSource()
        XCTAssertTrue(source.discover(fixture.context()).isEmpty)
        try fixture.file(marker + "Web Data")
        let row = try XCTUnwrap(source.discover(fixture.context()).first)
        XCTAssertEqual(row.measureExcluding, [other])
        XCTAssertTrue(source.perform(row, fixture.context()).done)
        XCTAssertFalse(FileManager.default.fileExists(atPath: code))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other))
    }

    func testBrowserCategoriesCombineProfilesAndOnlyRemoveChosenCategory() throws {
        let fixture = try CacheSourceFixture()
        let profiles = [chromeProfile, "Google/Chrome/Profile 3", "Google/Chrome/Profile 6"]
        var pages: [String] = [], code: [String] = []
        for (index, profile) in profiles.enumerated() {
            pages.append(try cachePage(fixture, profile: profile))
            let kind = index == 0 ? "js" : "wasm"
            code.append(try fixture.file("Library/Caches/" + profile + "/Code Cache/" + kind + "/" + chromeEntry,
                                         data: chromiumPage(key: "_keyhttps://example.test/")))
        }
        let ctx = fixture.context()
        let source = AppCacheSource()
        let model = CleanupModel()
        model.rows = source.discover(ctx).map { offer in
            var row = offer
            row.estimate = source.measure(offer, ctx)
            return row
        }
        model.restoreChoices()

        let chrome = try XCTUnwrap(model.visibleSections.first?.children.first)
        XCTAssertEqual(chrome.title, "Chrome")
        XCTAssertEqual(chrome.children.map(\.title), [tx("Saved web pages", "Páginas web guardadas"), tx("Website code", "Código de sitios web")])
        XCTAssertTrue(chrome.children.allSatisfy { $0.children.isEmpty && $0.items.count == profiles.count })
        let pageCategory = chrome.children[0], codeCategory = chrome.children[1]
        let codeBytes = try code.reduce(Int64(0)) { total, path in
            total + (try XCTUnwrap(CleanupFS.Identity.read(path))).allocatedBytes
        }
        XCTAssertEqual(codeCategory.items.compactMap(\.bytes).reduce(0, +), codeBytes)
        XCTAssertEqual(model.groupSelection(chrome), .on)
        XCTAssertEqual(model.selectionCount, 2)
        model.toggleSelection(pageCategory)
        XCTAssertEqual(model.groupSelection(chrome), .mixed)
        XCTAssertEqual(model.groupSelection(codeCategory), .on)
        XCTAssertEqual(model.selectionCount, 1)
        XCTAssertEqual(model.selectedRows.count, profiles.count)
        let confirmation = CleanupConfirmation(offers: model.selectedRows, worktrees: [], total: model.summary)
        XCTAssertEqual(confirmation.count, 1)
        for row in model.selectedRows { XCTAssertTrue(source.perform(row, ctx).done) }
        XCTAssertTrue(pages.allSatisfy(FileManager.default.fileExists(atPath:)))
        XCTAssertFalse(code.contains(where: FileManager.default.fileExists(atPath:)))
    }

    private final class BrowserStub: BrowserAppController {
        let url = URL(fileURLWithPath: "/fixture/Browser.app")
        var apps: [RunningAppInfo] = [.init(bundleID: "com.google.Chrome", name: "Chrome", executableName: nil)]
        var requests = 0
        var helpersRunning = false
        var reopened: [URL] = []
        var onQuit: () -> Void = {}
        var additionalProcesses: () -> Bool = { false }

        func requestQuit(bundleIDs: Set<String>) -> [URL] {
            XCTAssertEqual(bundleIDs, ["com.google.chrome"])
            requests += 1
            apps = []
            onQuit()
            return [url]
        }
        func hasProcesses(in bundles: [URL]) -> Bool {
            XCTAssertEqual(bundles, [url])
            return !apps.isEmpty || helpersRunning || additionalProcesses()
        }
        func reopen(_ url: URL) { reopened.append(url) }
    }

    func testBrowserQuitCleansOnlyVerifiedFilesAndReopensOnceForMultipleProfiles() throws {
        try exerciseBrowser(open: true)
    }

    func testBrowserTimeoutSkipsAllProfilesWithoutRelaunch() throws {
        try exerciseBrowser(open: true, timeout: true)
    }

    func testAlreadyClosedBrowserIsRecommendedAndNeverRelaunched() throws {
        try exerciseBrowser(open: false)
    }

    func testBrowserOpenedAfterConfirmationIsNeverQuit() throws {
        try exerciseBrowser(open: false, openedLater: true)
    }

    func testBrowserStillQuittingWaitsForTheOtherItemsAndIsThenCleaned() throws {
        let fixture = try CacheSourceFixture()
        let browser = BrowserStub()
        let running = browser.apps
        browser.onQuit = { [unowned browser] in browser.apps = running }
        let page = try cachePage(fixture, profile: chromeProfile)
        let tail = CleanupTail {
            XCTAssertTrue(browser.reopened.isEmpty)
            browser.apps = []
        }
        let ctx = browserContext(fixture, browser)
        let engine = CleanupEngine(sources: [AppCacheSource(), tail])
        var offers: [CleanupRow] = []
        engine.discoverAll(ctx) { offers = $0 }
        XCTAssertEqual(Set(offers.map(\.source)), [.browsers, .xcode])
        let session = CleanupBrowserSession(approved: ["com.google.chrome"], controller: browser, timeout: 0)
        let results = engine.performMeasured(offers, ctx, browsers: session)

        XCTAssertEqual(results.map { $0.result.rowID.hasPrefix("browsers:") }, [false, true])
        XCTAssertEqual(results.compactMap(\.browserIssue), [])
        XCTAssertTrue(results.allSatisfy(\.result.done))
        // Cala reopens the browser only if Cala asked it to quit.
        XCTAssertEqual(browser.reopened, browser.requests == 0 ? [] : [browser.url])
        XCTAssertFalse(FileManager.default.fileExists(atPath: page))
    }

    func testHelperProcessReappearingBeforeNextProfileStopsCleanup() throws {
        let fixture = try CacheSourceFixture()
        let browser = BrowserStub()
        let first = try cachePage(fixture, profile: chromeProfile)
        let second = try cachePage(fixture, profile: "Google/Chrome/Profile 2")
        browser.additionalProcesses = { !FileManager.default.fileExists(atPath: first) }
        var checkedFolders: [String] = []
        let ctx = browserContext(fixture, browser) { checkedFolders.append($0); return [] }
        let engine = CleanupEngine(sources: [AppCacheSource()])
        var offers: [CleanupRow] = []
        engine.discoverAll(ctx) { offers = $0 }
        let session = CleanupBrowserSession(approved: ["com.google.chrome"], controller: browser, timeout: 0)
        let results = engine.performMeasured(offers, ctx, browsers: session)

        XCTAssertEqual(results.map { $0.result.done }, [true, false])
        XCTAssertEqual(results.last?.browserIssue, .init(name: "Chrome", reason: .opened))
        XCTAssertFalse(checkedFolders.contains { $0.contains("Profile 2") })
        XCTAssertTrue(FileManager.default.fileExists(atPath: second))
        XCTAssertEqual(browser.requests, 1)
        XCTAssertTrue(browser.reopened.isEmpty)
    }

    func testBrowserReappearingBetweenFoldersPreservesRemainingCache() throws {
        let fixture = try CacheSourceFixture()
        let browser = BrowserStub()
        let running = browser.apps
        let page = try cachePage(fixture, profile: chromeProfile)
        let js = try fixture.file("Library/Caches/" + chromeProfile + "/Code Cache/js/" + chromeEntry,
                                  data: chromiumPage(key: "_keyhttps://example.test/"))
        let wasm = try fixture.file("Library/Caches/" + chromeProfile + "/Code Cache/wasm/" + chromeEntry,
                                    data: chromiumPage(key: "_keyhttps://example.test/"))
        let nextProfile = try cachePage(fixture, profile: "Google/Chrome/Profile 2")
        let ctx = browserContext(fixture, browser) { path in
            if path.hasSuffix("/wasm"), !FileManager.default.fileExists(atPath: js) { browser.apps = running }
            return []
        }
        let engine = CleanupEngine(sources: [AppCacheSource()])
        var offers: [CleanupRow] = []
        engine.discoverAll(ctx) { offers = $0 }
        XCTAssertEqual(offers.map { $0.paths.count }, [1, 2, 1])
        let session = CleanupBrowserSession(approved: ["com.google.chrome"], controller: browser, timeout: 0)
        let results = engine.performMeasured(offers, ctx, browsers: session)

        XCTAssertEqual(results.map(\.browserIssue), [nil, .init(name: "Chrome", reason: .opened), .init(name: "Chrome", reason: .opened)])
        XCTAssertGreaterThan(results[1].freed, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: page))
        XCTAssertFalse(FileManager.default.fileExists(atPath: js))
        for path in [wasm, nextProfile] { XCTAssertTrue(FileManager.default.fileExists(atPath: path)) }
        XCTAssertEqual(browser.requests, 1)
        XCTAssertTrue(browser.reopened.isEmpty)
    }

    func testQuitThatRewritesTheIndexStillEmptiesTheCache() throws {
        let fixture = try CacheSourceFixture()
        let browser = BrowserStub()
        let root = "Library/Caches/" + chromeProfile + "/Cache/Cache_Data/"
        _ = try markChromeProfile(fixture)
        for i in 0..<300 {
            try fixture.file(root + String(format: "%016x_0", i), data: chromiumPage())
        }
        try fixture.file(root + "index", data: chromiumIndex())
        browser.onQuit = {
            _ = try? fixture.file(root + "index", data: self.chromiumIndex())
            _ = try? fixture.file(root + "ffffffffffffffff_0", data: self.chromiumPage())
        }
        let ctx = browserContext(fixture, browser)
        let engine = CleanupEngine(sources: [AppCacheSource()])
        var offers: [CleanupRow] = []
        engine.discoverAll(ctx) { offers = $0 }
        let session = CleanupBrowserSession(approved: ["com.google.chrome"], controller: browser, timeout: 0)
        let result = try XCTUnwrap(engine.performMeasured(offers, ctx, browsers: session).first?.result)
        XCTAssertTrue(result.done, result.problems.joined())
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.home + "/" + root), [])
        XCTAssertGreaterThanOrEqual(result.freedBytes ?? 0, 300 * 8192)
    }

    func testBrowserQuitByTheOwnerAfterTheScanLosesOnlyUnchangedEntries() throws {
        let fixture = try CacheSourceFixture()
        let root = "Library/Caches/" + chromeProfile + "/Cache/"
        _ = try markChromeProfile(fixture)
        let page = try fixture.file(root + chromeEntry, data: chromiumPage())
        let touched = try fixture.file(root + "0123456789abcdee_0", data: chromiumPage())
        let source = AppCacheSource()
        let row = try XCTUnwrap(source.discover(fixture.context()).first)
        try fixture.file(root + "0123456789abcdee_0", data: chromiumPage(key: "https://changed.test/"))
        _ = try markChromeProfile(fixture)
        let result = source.perform(row, fixture.context())
        XCTAssertFalse(result.done)
        XCTAssertFalse(result.problems.isEmpty)
        XCTAssertNotNil(result.partialDeletion)
        XCTAssertFalse(wtExists(page))
        XCTAssertTrue(wtExists(touched))
    }

    func testBrowserThatQuitsLateIsCleanedOnTheNextTry() throws {
        let fixture = try CacheSourceFixture()
        let browser = BrowserStub()
        browser.helpersRunning = true
        _ = try cachePage(fixture, profile: chromeProfile)
        let ctx = browserContext(fixture, browser)
        let row = try XCTUnwrap(AppCacheSource().discover(ctx).first)
        let session = CleanupBrowserSession(approved: ["com.google.chrome"], controller: browser, timeout: 0)
        guard case .blocked(.timedOut) = session.prepare(row, ctx) else { return XCTFail("It is still closing") }
        browser.helpersRunning = false
        guard case .closed = session.prepare(row, ctx) else { return XCTFail("It closed after all") }
        XCTAssertFalse(session.isRunning(row, ctx))
        XCTAssertEqual(browser.requests, 1)
    }

    func testBrowserClosesWhileOtherRowsRunAndLateOnesCanBeRetried() throws {
        let fixture = try CacheSourceFixture()
        let browser = BrowserStub()
        browser.helpersRunning = true
        let page = try cachePage(fixture, profile: chromeProfile)
        let ctx = browserContext(fixture, browser)
        let engine = CleanupEngine(sources: [AppCacheSource()])
        var offers: [CleanupRow] = []
        engine.discoverAll(ctx) { offers = $0 }
        let session = CleanupBrowserSession(approved: ["com.google.chrome"], controller: browser, timeout: 0.3)
        var waits: [String] = []
        session.onWaiting = { name, _ in waits.append(name) }
        session.beginQuitting(offers, ctx)
        XCTAssertEqual(browser.requests, 1)
        XCTAssertEqual(waits, [], "Asking must not wait")
        guard case .blocked(.timedOut) = session.prepare(offers[0], ctx) else { return XCTFail("It is still closing") }
        XCTAssertEqual(waits, ["Chrome"])
        XCTAssertEqual(session.waitForLateQuits(offers, ctx, atMost: 0), [])
        XCTAssertTrue(wtExists(page))
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { browser.helpersRunning = false }
        XCTAssertEqual(session.waitForLateQuits(offers, ctx, atMost: 10).map(\.id), offers.map(\.id))
        XCTAssertTrue(engine.performMeasured(offers, ctx, browsers: session).allSatisfy { $0.result.done })
        XCTAssertFalse(wtExists(page))
        XCTAssertEqual(browser.requests, 1)
        XCTAssertEqual(browser.reopened, [browser.url])
    }

    func testCancelingEndsTheWaitWithoutForcingTheBrowser() throws {
        let fixture = try CacheSourceFixture()
        let browser = BrowserStub()
        browser.helpersRunning = true
        _ = try cachePage(fixture, profile: chromeProfile)
        let ctx = browserContext(fixture, browser)
        let row = try XCTUnwrap(AppCacheSource().discover(ctx).first)
        let session = CleanupBrowserSession(approved: ["com.google.chrome"], controller: browser)
        session.stopWaiting = { true }
        guard case .blocked(.timedOut) = session.prepare(row, ctx) else { return XCTFail("It is still closing") }
        session.reopen()
        XCTAssertEqual(browser.reopened, [])
    }

    func testOneFailedUsageInspectionIsRetriedOnce() throws {
        for failures in [1, 100] {
            let fixture = try CacheSourceFixture()
            let browser = BrowserStub()
            browser.apps = []
            let page = try cachePage(fixture, profile: chromeProfile)
            let row = try XCTUnwrap(AppCacheSource().discover(browserContext(fixture, browser)).first)
            var checks = 0
            let ctx = browserContext(fixture, browser) { _ in
                checks += 1
                return checks <= failures ? nil : []
            }
            XCTAssertEqual(AppCacheSource().perform(row, ctx).done, failures == 1)
            XCTAssertEqual(wtExists(page), failures != 1)
            if failures != 1 { XCTAssertEqual(checks, 2) }
        }
    }

    private struct CleanupTail: CleanupSource {
        let id: CleanupSourceID = .xcode
        let onPerform: () -> Void

        func discover(_ ctx: CleanupContext) -> [CleanupRow] {
            [.init(id: "xcode:test", source: id, title: "Xcode", detail: "", safety: .safe,
                   recognized: true, autoMarkable: true, operation: .commands([]))]
        }

        func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? { nil }

        func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult {
            onPerform()
            return .init(rowID: row.id, done: true)
        }
    }

    private func cachePage(_ fixture: CacheSourceFixture, profile: String) throws -> String {
        try fixture.file("Library/Application Support/" + profile + "/Preferences")
        return try fixture.file("Library/Caches/" + profile + "/Cache/" + chromeEntry, data: chromiumPage())
    }

    private func browserContext(_ fixture: CacheSourceFixture, _ browser: BrowserStub,
                                usage: @escaping (String) -> [String]? = { _ in [] }) -> CleanupContext {
        let base = fixture.context()
        var ctx = CleanupContext(home: base.home, environment: base.environment, tools: base.tools,
            runner: base.runner, runningApps: browser.apps, ownBundleID: nil, projects: [], now: Date(),
            isCancelled: { false }, sameVolumeAsHome: { _ in true },
            refreshRunningApps: { browser.apps }, resourceUsage: usage)
        ctx.deferChecks = true
        return ctx
    }

    private func exerciseBrowser(open: Bool, timeout: Bool = false, openedLater: Bool = false) throws {
        let fixture = try CacheSourceFixture()
        let browser = BrowserStub()
        browser.helpersRunning = timeout
        let running = browser.apps
        if !open { browser.apps = [] }
        var valid: [String] = [], invalid: [String] = []
        for profile in [chromeProfile, "Google/Chrome/Profile 2"] {
            try fixture.file("Library/Application Support/" + profile + "/Preferences")
            let cache = "Library/Caches/" + profile + "/Cache/"
            valid.append(try fixture.file(cache + chromeEntry, data: chromiumPage()))
            invalid.append(try fixture.file(cache + "abcdef0123456789_0", data: Data("personal".utf8)))
        }
        var usageChecks = 0
        let ctx = browserContext(fixture, browser) { _ in
            XCTAssertTrue(browser.apps.isEmpty)
            usageChecks += 1
            return []
        }
        let engine = CleanupEngine(sources: [AppCacheSource()])
        var offers: [CleanupRow] = []
        engine.discoverAll(ctx) { offers = $0 }
        XCTAssertEqual(offers.count, 2)
        XCTAssertTrue(offers.allSatisfy { $0.isSelectable && $0.isRecommended })
        let model = CleanupModel(runningApps: browser.apps)
        model.rows = offers
        model.restoreChoices()
        XCTAssertEqual(model.selectedRows.count, 2)
        XCTAssertTrue(offers.allSatisfy(model.canSelect))
        if open {
            let chrome = try XCTUnwrap(model.visibleSections.first?.children.first)
            XCTAssertEqual(chrome.title, "Chrome")
            XCTAssertEqual(chrome.children.count, 1)
            XCTAssertEqual(chrome.children.first?.items.count, 2)
            XCTAssertTrue(chrome.detail?.contains("Chrome") == true)
        }
        let confirmation = CleanupConfirmation(offers: model.selectedRows, worktrees: [], total: model.summary, apps: browser.apps)
        XCTAssertEqual(confirmation.processQuitNotice, open ? tx("Cala will quit: Chrome (unsaved work may be lost).", "Cala cerrará: Chrome (se puede perder lo no guardado).") : nil)
        if openedLater { browser.apps = running }
        browser.onQuit = {
            _ = try? fixture.file("Library/Application Support/" + self.chromeProfile + "/Preferences", data: Data("updated".utf8))
        }
        let session = CleanupBrowserSession(approved: confirmation.approvedBrowserIDs, controller: browser, timeout: 0)
        let results = engine.performMeasured(offers, ctx, browsers: session)
        let skipped = timeout || openedLater
        XCTAssertEqual(browser.requests, open ? 1 : 0)
        XCTAssertEqual(browser.reopened, open && !timeout ? [browser.url] : [])
        XCTAssertEqual(usageChecks > 0, !skipped)
        XCTAssertTrue(results.allSatisfy { $0.result.done == !skipped })
        let issue: BrowserCleanupIssue? = skipped ? .init(name: "Chrome", reason: timeout ? .timedOut : .opened) : nil
        XCTAssertEqual(results.map(\.browserIssue), [issue, issue])
        for path in valid { XCTAssertEqual(FileManager.default.fileExists(atPath: path), skipped) }
        for path in invalid { XCTAssertTrue(FileManager.default.fileExists(atPath: path)) }
    }

    private func markChromeProfile(_ fixture: CacheSourceFixture) throws -> String {
        try fixture.file("Library/Application Support/" + chromeProfile + "/Preferences", data: Data("{}".utf8))
    }

    private func chromiumPage(key value: String = "https://example.test/") -> Data {
        let key = Data(value.utf8)
        var result = Data([0x30, 0x5c, 0x72, 0xa7, 0x1b, 0x6d, 0xfb, 0xfc, 5, 0, 0, 0, UInt8(key.count)])
        result.append(Data(count: 11))
        result.append(key)
        result.append(Data(repeating: 1, count: 8192))
        result.append(contentsOf: [0xd8, 0x41, 0x0d, 0x97, 0x45, 0x6f, 0xfa, 0xf4])
        result.append(Data(count: 16))
        return result
    }

    private func chromiumIndex() -> Data {
        Data([0x30, 0x5c, 0x72, 0xa7, 0x1b, 0x6d, 0xfb, 0xfc, 9]) + Data(count: 15)
    }

    private func chromiumPickledIndex() -> Data {
        Data(count: 8) + Data([0x6f, 0x79, 0x20, 0x72, 0x65, 0x74, 0x6e, 0x65, 9]) + Data(count: 27)
    }

    private func firefoxPage() -> Data {
        let key = Data(":https://example.test/".utf8)
        var result = Data(count: 4) // Metadata hash for a zero-length body.
        result.append(contentsOf: [0, 0, 0, 3])
        result.append(Data(count: 20))
        result.append(contentsOf: [0, 0, 0, UInt8(key.count), 0, 0, 0, 0])
        result.append(key)
        result.append(Data(count: 5)) // Key terminator and metadata offset.
        return result
    }
}
