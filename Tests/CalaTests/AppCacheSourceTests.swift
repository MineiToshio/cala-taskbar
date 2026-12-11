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
        for path in [token, stored, conversation, offline, alternate, rootFile, cache, ordinary] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: path), path)
        }
        for path in [ordinaryPage] { XCTAssertFalse(FileManager.default.fileExists(atPath: path)) }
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

    func testAppleAndOwnCachesAreSkippedAndRunningAppsAreBlocked() throws {
        let fixture = try CacheSourceFixture()
        for name in ["COM.APPLE.Test", "org.example.Cala", "ORG.EXAMPLE.CALA.mail", "org.example.Open", "org.example.OPEN.helper"] {
            _ = try fixture.directory("Library/Caches/" + name)
        }
        let closed = try fixture.directory("Library/Caches/org.example.Closed")
        let ctx = fixture.context(runningApps: [.init(bundleID: "org.example.open", name: nil, executableName: nil)],
                                  ownBundleID: "org.example.cala")
        let rows = AppCacheSource().discover(ctx)
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows.filter { $0.appBlockReason(ctx.runningApps) != nil }.count, 2)
        let row = try XCTUnwrap(rows.first { $0.paths == [closed] })

        XCTAssertEqual(row.paths, [closed])
        XCTAssertEqual(row.measureRoots, [closed])
        XCTAssertEqual(row.safety, .showOnly)
        XCTAssertFalse(row.recognized)
        XCTAssertFalse(row.isRecommended)
        XCTAssertEqual(row.operation, .none)
    }

    func testRunningMatchByNameCaseInsensitive() throws {
        let fixture = try CacheSourceFixture()
        _ = try fixture.directory("Library/Caches/OPEN EDITOR")
        _ = try fixture.directory("Library/Caches/EditorHelper")
        let closed = try fixture.directory("Library/Caches/Closed Editor")
        let ctx = fixture.context(runningApps: [.init(bundleID: nil, name: "Open Editor", executableName: "editorhelper")])

        let rows = AppCacheSource().discover(ctx)
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows.filter { $0.appBlockReason(ctx.runningApps) == nil }.map(\.paths), [[closed]])
    }

    func testClaimedExcluded() throws {
        let fixture = try CacheSourceFixture()
        let tool = try fixture.directory("Library/Caches/Tool")
        let toolData = try fixture.directory("Library/Caches/ToolData")
        let chrome = try fixture.directory("Library/Caches/Google/Chrome")
        let ctx = fixture.context(claimed: [tool + "/claimed", chrome])

        XCTAssertEqual(AppCacheSource().discover(ctx).map(\.paths), [[toolData]])
    }

    func testUnknownAppsAreSeparateAndPreserveHistoryAndEnvironments() throws {
        let f = try CacheSourceFixture()
        let names = ["JetBrains/IDE/LocalHistory/changes", "pypoetry/virtualenvs/project/bin/python",
                     "CloudKit/records", "renamed-models/token", "ordinary/data"]
        for name in names { try f.file("Library/Caches/" + name) }
        let ctx = f.context(), source = AppCacheSource()
        let rows = source.discover(ctx)
        XCTAssertEqual(rows.count, names.count)
        for row in rows {
            XCTAssertFalse(row.recognized)
            XCTAssertFalse(row.isSelectable)
            XCTAssertEqual(row.paths.count, 1)
            XCTAssertFalse(source.perform(row, ctx).done)
        }
        for name in names { XCTAssertTrue(FileManager.default.fileExists(atPath: f.home + "/Library/Caches/" + name)) }
    }

    func testFirefoxWithUnknownUsageIsNotSelectable() throws {
        let fixture = try CacheSourceFixture()
        _ = try fixture.directory("Library/Caches/Firefox/Profiles/sample/cache2")
        let ctx = fixture.context(busyPaths: { nil })
        let row = try XCTUnwrap(AppCacheSource().discover(ctx).first)
        XCTAssertFalse(row.isRecommended)
        XCTAssertFalse(row.isSelectable)
    }

    func testFirefoxVariantsBlockSharedProfile() throws {
        let f = try CacheSourceFixture()
        try f.file("Library/Caches/Firefox/Profiles/shared/cache2/entry")
        let source = AppCacheSource(), approved = try XCTUnwrap(source.discover(f.context()).first)
        for id in ["org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly", "org.mozilla.firefox.Custom"] {
            let ctx = f.context(runningApps: [.init(bundleID: id, name: nil, executableName: nil)])
            XCTAssertNotNil(approved.appBlockReason(ctx.runningApps), id)
            XCTAssertFalse(source.perform(approved, ctx).done)
        }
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
        XCTAssertNil(running.blockedReason)
        XCTAssertNotNil(running.appBlockReason(ctx.runningApps))
        XCTAssertNil(running.appBlockReason([]))
        XCTAssertTrue(running.isSelectable)
        XCTAssertFalse(source.perform(closed, ctx).done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: content))
    }

    func testRecognizedAppCacheUsesLiveOwnerStateAndChecksBusyPathsBeforeDeleting() throws {
        let fixture = try CacheSourceFixture()
        let hash = String(repeating: "a", count: 64)
        let content = try fixture.file("Library/Caches/pip/http-v2/" + hash)
        let app = RunningAppInfo(bundleID: nil, name: "Pip", executableName: nil)
        let opened = fixture.context(runningApps: [app], busyPaths: { [content] })
        let source = AppCacheSource(emptyContents: fixture.emptyContents)
        let row = try XCTUnwrap(source.discover(opened).first)
        XCTAssertFalse(row.isSelectable)
        XCTAssertNotNil(row.blockedReason)
        XCTAssertNotNil(row.appBlockReason([app]))
        XCTAssertNil(row.appBlockReason([]))
        XCTAssertFalse(source.perform(row, opened).done)
        XCTAssertFalse(source.perform(row, fixture.context(busyPaths: { [content] })).done)
        let closed = try XCTUnwrap(source.discover(fixture.context()).first)
        XCTAssertTrue(source.perform(closed, fixture.context()).done)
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
            expected["browsers:" + browser.id] = [paths[0]]
            if paths.count > 1 { expected["browsers:support:" + browser.id] = Array(paths.dropFirst()) }
        }
        let rows = AppCacheSource().discover(fixture.context())

        XCTAssertEqual(rows.count, expected.count)
        for row in rows {
            XCTAssertEqual(row.source, .browsers)
            XCTAssertEqual(row.paths, expected[row.id])
            XCTAssertEqual(row.measureRoots, row.paths)
            XCTAssertEqual(row.operation, row.id.hasPrefix("browsers:support:") ? .none : .emptyContents(roots: row.paths, keep: []))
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
