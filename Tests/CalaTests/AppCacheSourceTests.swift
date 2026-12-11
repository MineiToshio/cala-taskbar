import XCTest
@testable import Cala

final class AppCacheSourceTests: XCTestCase {
    func testAppAndBrowserCleanupPreserveReservedDataEvenWithoutModels() throws {
        let fixture = try CacheSourceFixture()
        let token = try fixture.file("Library/Caches/HuggingFace/token")
        let stored = try fixture.file("Library/Caches/HuggingFace/stored_tokens")
        let conversation = try fixture.file("Library/Caches/lm-studio/conversations/chat")
        let profile = "Library/Application Support/Google/Chrome/Default"
        try fixture.file(profile + "/Preferences")
        let offline = try fixture.file(profile + "/Service Worker/CacheStorage/document")
        let cache = try fixture.file(profile + "/Cache/image")
        let alternate = try fixture.file("Library/Caches/Google/Chrome/Default/Service Worker/CacheStorage/document")
        let ordinaryPage = try fixture.file("Library/Caches/Google/Chrome/Default/Cache/image")
        let ordinary = try fixture.file("Library/Caches/ordinary/data")
        let rootFile = try fixture.file("Library/Caches/keep-at-root")
        let ctx = fixture.context(variables: ["XDG_CACHE_HOME": fixture.home + "/Library/Caches"])
        let source = AppCacheSource(emptyContents: fixture.emptyContents)
        for row in source.discover(ctx) where row.isSelectable {
            XCTAssertTrue(source.perform(row, ctx).done)
        }
        for path in [token, stored, conversation, offline, alternate, rootFile] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: path), path)
        }
        for path in [cache, ordinary, ordinaryPage] { XCTAssertFalse(FileManager.default.fileExists(atPath: path)) }
    }

    func testConfiguredCredentialHomeThroughAliasBlocksBrowserAndGenericAncestors() throws {
        let fixture = try CacheSourceFixture()
        let alias = fixture.home + "/credentials"
        let store = try fixture.directory("Library/Caches/ordinary/nested")
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: store)
        let profile = "Library/Application Support/Google/Chrome/Default"
        try fixture.file(profile + "/Preferences")
        let apiToken = try fixture.file(profile + "/Cache/secret")
        let ctx = fixture.context(variables: ["HF_HOME": alias, "HF_TOKEN_PATH": apiToken])
        // The token under HF_HOME may be created between discovery and execution.
        XCTAssertTrue(AppCacheSource().discover(ctx).isEmpty)
    }

    func testAppleOwnAndRunningSkipped() throws {
        let fixture = try CacheSourceFixture()
        for name in ["COM.APPLE.Test", "org.example.Cala", "ORG.EXAMPLE.CALA.mail", "org.example.Open", "org.example.OPEN.helper"] {
            _ = try fixture.directory("Library/Caches/" + name)
        }
        let closed = try fixture.directory("Library/Caches/org.example.Closed")
        let ctx = fixture.context(runningApps: [.init(bundleID: "org.example.open", name: nil, executableName: nil)],
                                  ownBundleID: "org.example.cala")
        let row = try XCTUnwrap(AppCacheSource().discover(ctx).first)

        XCTAssertEqual(row.paths, [closed])
        XCTAssertEqual(row.measureRoots, [closed])
        XCTAssertEqual(row.safety, .safe)
        XCTAssertTrue(row.recognized)
        XCTAssertFalse(row.isRecommended)
        XCTAssertEqual(row.detail, calendarText("1 apps · 2 skipped because they are open.",
                                                "1 apps · 2 omitidas porque están abiertas"))
    }

    func testRunningMatchByNameCaseInsensitive() throws {
        let fixture = try CacheSourceFixture()
        _ = try fixture.directory("Library/Caches/OPEN EDITOR")
        _ = try fixture.directory("Library/Caches/EditorHelper")
        let closed = try fixture.directory("Library/Caches/Closed Editor")
        let ctx = fixture.context(runningApps: [.init(bundleID: nil, name: "Open Editor", executableName: "editorhelper")])

        XCTAssertEqual(AppCacheSource().discover(ctx).map(\.paths), [[closed]])
    }

    func testClaimedExcluded() throws {
        let fixture = try CacheSourceFixture()
        let tool = try fixture.directory("Library/Caches/Tool")
        let toolData = try fixture.directory("Library/Caches/ToolData")
        let chrome = try fixture.directory("Library/Caches/Google/Chrome")
        let ctx = fixture.context(claimed: [tool + "/claimed", chrome])

        XCTAssertEqual(AppCacheSource().discover(ctx).map(\.paths), [[toolData]])
    }

    func testPerformRereadsRunningApps() throws {
        let fixture = try CacheSourceFixture()
        let opened = try fixture.file("Library/Caches/org.example.Opened/content")
        let closed = try fixture.file("Library/Caches/org.example.Closed/content")
        let source = AppCacheSource(emptyContents: fixture.emptyContents)
        let row = try XCTUnwrap(source.discover(fixture.context()).first)
        let newCache = try fixture.file("Library/Caches/org.example.New/content")
        let fresh = fixture.context(runningApps: [.init(bundleID: "org.example.Opened", name: nil, executableName: nil)])

        XCTAssertTrue(source.perform(row, fresh).done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: opened))
        XCTAssertTrue(FileManager.default.fileExists(atPath: newCache))
        XCTAssertFalse(FileManager.default.fileExists(atPath: closed))
    }

    func testEmptiesContentsKeepsFolder() throws {
        let fixture = try CacheSourceFixture()
        let cache = try fixture.directory("Library/Caches/org.example.Closed")
        let contents = try fixture.file("Library/Caches/org.example.Closed/child/content")
        let source = AppCacheSource(emptyContents: fixture.emptyContents)
        let ctx = fixture.context()
        let row = try XCTUnwrap(source.discover(ctx).first)

        XCTAssertEqual(row.operation, .emptyContents(roots: [cache], keep: []))
        XCTAssertTrue(source.perform(row, ctx).done)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cache), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: contents))
    }

    func testBrowserBlockedWhileRunning() throws {
        let fixture = try CacheSourceFixture()
        let content = try fixture.file("Library/Caches/Google/Chrome/Default/Cache/content")
        let source = AppCacheSource(emptyContents: fixture.emptyContents)
        let closed = try XCTUnwrap(source.discover(fixture.context()).first)
        XCTAssertTrue(closed.isRecommended)
        let ctx = fixture.context(runningApps: [.init(bundleID: "COM.GOOGLE.CHROME", name: nil, executableName: nil)])
        let rows = source.discover(ctx)

        XCTAssertEqual(rows.count, 1)
        let running = try XCTUnwrap(rows.first)
        XCTAssertEqual(running.source, .browsers)
        XCTAssertEqual(running.requiresClosedApps, ["com.google.Chrome"])
        XCTAssertFalse(running.isSelectable)
        XCTAssertFalse(running.isRecommended)
        XCTAssertNotNil(running.blockedReason)
        XCTAssertFalse(source.perform(closed, ctx).done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: content))
    }

    func testBrowserCatalogIncludesOnlyCacheLeaves() throws {
        let fixture = try CacheSourceFixture()
        let catalog: [(id: String, caches: String, support: String?)] = [
            ("com.google.Chrome", "Google/Chrome", "Google/Chrome"),
            ("com.brave.Browser", "BraveSoftware/Brave-Browser", "BraveSoftware/Brave-Browser"),
            ("com.microsoft.edgemac", "Microsoft Edge", "Microsoft Edge"),
            ("company.thebrowser.Browser", "Arc", "Arc/User Data"),
            ("com.vivaldi.Vivaldi", "Vivaldi", "Vivaldi"),
            ("com.operasoftware.Opera", "com.operasoftware.Opera", "com.operasoftware.Opera"),
            ("org.chromium.Chromium", "Chromium", "Chromium"),
            ("org.mozilla.firefox", "Firefox", nil),
            ("com.apple.Safari", "com.apple.Safari", nil),
        ]
        let topCaches = ["GrShaderCache", "ShaderCache", "GraphiteDawnCache", "component_crx_cache"]
        let profileCaches = ["Cache", "Code Cache", "GPUCache", "DawnGraphiteCache", "DawnWebGPUCache",
                             "Service Worker/ScriptCache"]
        var expected: [String: [String]] = [:]
        for browser in catalog {
            let leaf = browser.support != nil ? "Default/Cache" : (browser.caches == "Firefox" ? "Profiles/profile/cache2" : "WebKitCache")
            var paths = [try fixture.directory("Library/Caches/" + browser.caches + "/" + leaf)]
            if let support = browser.support {
                let root = "Library/Application Support/" + support
                for cache in topCaches { paths.append(try fixture.directory(root + "/" + cache)) }
                for profile in ["Default", "Perfil café"] {
                    let dir = root + "/" + profile
                    try fixture.file(dir + "/Preferences")
                    try fixture.file(dir + "/Cookies")
                    try fixture.directory(dir + "/IndexedDB")
                    try fixture.directory(dir + "/Local Storage")
                    for cache in profileCaches { paths.append(try fixture.directory(dir + "/" + cache)) }
                }
                try fixture.directory(root + "/Without Preferences/Cache")
            }
            expected["browsers:" + browser.id] = paths
        }
        let rows = AppCacheSource().discover(fixture.context())

        XCTAssertEqual(rows.count, catalog.count)
        for row in rows {
            XCTAssertEqual(row.source, .browsers)
            XCTAssertEqual(row.paths, expected[row.id])
            XCTAssertEqual(row.measureRoots, row.paths)
            XCTAssertEqual(row.operation, .emptyContents(roots: row.paths, keep: []))
        }
    }

    func testBrowserDoesNotFollowSymlinkedServiceWorkerDirectory() throws {
        let fixture = try CacheSourceFixture()
        let dir = "Library/Application Support/Google/Chrome/Default"
        let expected = try fixture.directory(dir + "/Cache")
        try fixture.file(dir + "/Preferences")
        let target = try fixture.directory("outside cache/CacheStorage")
        try FileManager.default.createSymbolicLink(atPath: fixture.home + "/" + dir + "/Service Worker",
                                                   withDestinationPath: (target as NSString).deletingLastPathComponent)

        XCTAssertEqual(AppCacheSource().discover(fixture.context()).map(\.paths), [[expected]])
    }

    func testUnknownBusyPathsBlocksRemoval() throws {
        let fixture = try CacheSourceFixture()
        let content = try fixture.file("Library/Caches/org.example.Cache/content")
        let source = AppCacheSource(emptyContents: fixture.emptyContents)
        let row = try XCTUnwrap(source.discover(fixture.context()).first)

        XCTAssertFalse(source.perform(row, fixture.context(busyPaths: { nil })).done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: content))
    }
}
