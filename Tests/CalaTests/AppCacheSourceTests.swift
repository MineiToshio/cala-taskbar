import XCTest
@testable import Cala

final class AppCacheSourceTests: XCTestCase {
    func testOnlyVerifiedPageCacheLeavesAreOffered() throws {
        let fixture = try CacheSourceFixture()
        let base = "Library/Caches/Google/Chrome/Default"
        let page = try fixture.file(base + "/Cache/Cache_Data/example")
        let reserved = [
            try fixture.file(base + "/Service Worker/CacheStorage/site"),
            try fixture.file(base + "/Code Cache/script"),
            try fixture.file("Library/Application Support/Google/Chrome/Default/Cookies"),
            try fixture.file("Library/Caches/com.example.App/data")
        ]
        let source = AppCacheSource()
        let row = try XCTUnwrap(source.discover(fixture.context()).first)
        XCTAssertEqual(source.discover(fixture.context()).count, 1)
        XCTAssertEqual(row.title, "Chrome")
        XCTAssertTrue(row.isRecommended)
        XCTAssertTrue(source.perform(row, fixture.context()).done)
        XCTAssertFalse(FileManager.default.fileExists(atPath: page))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.home + "/" + base + "/Cache"))
        for path in reserved { XCTAssertTrue(FileManager.default.fileExists(atPath: path)) }
    }

    func testBrowserVariantsAndNewlyOpenedBrowserBlockRemoval() throws {
        let fixture = try CacheSourceFixture()
        let firefox = try fixture.file("Library/Caches/Firefox/Profiles/default/cache2/entries/page")
        let chrome = try fixture.file("Library/Caches/Google/Chrome/Default/Cache/page")
        let source = AppCacheSource()
        let rows = source.discover(fixture.context())
        let app = RunningAppInfo(bundleID: "org.mozilla.firefoxdeveloperedition", name: "Firefox", executableName: nil)
        let context = fixture.context(runningApps: [app])
        let opened = try XCTUnwrap(rows.first { $0.title == "Firefox" })
        let closed = try XCTUnwrap(rows.first { $0.title == "Chrome" })
        XCTAssertNotNil(opened.appBlockReason(context.runningApps))
        XCTAssertNil(closed.appBlockReason(context.runningApps))
        XCTAssertFalse(source.perform(opened, context).done)
        XCTAssertTrue(source.perform(closed, context).done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: firefox))
        XCTAssertFalse(FileManager.default.fileExists(atPath: chrome))
    }

    func testClaimedRootsProtectedDataAndSymlinkedProfilesAreExcluded() throws {
        let fixture = try CacheSourceFixture()
        let base = try fixture.directory("Library/Caches/Google/Chrome")
        let cache = try fixture.directory("Library/Caches/Google/Chrome/Default/Cache")
        let target = try fixture.directory("outside")
        try fixture.directory("outside/Cache")
        try FileManager.default.createSymbolicLink(atPath: base + "/Profile 1", withDestinationPath: target)
        let source = AppCacheSource()
        XCTAssertEqual(source.discover(fixture.context()).flatMap(\.paths), [cache])
        XCTAssertTrue(source.discover(fixture.context(claimed: [cache])).isEmpty)
        XCTAssertTrue(source.discover(fixture.context(variables: ["HF_HOME": cache])).isEmpty)
        XCTAssertTrue(source.discover(fixture.context(sameVolumeAsHome: { _ in false })).isEmpty)
    }

    func testUnknownUsageAndChangedEntriesBlockRemoval() throws {
        let fixture = try CacheSourceFixture()
        let base = "Library/Caches/com.apple.Safari/WebKitCache"
        let file = try fixture.file(base + "/page")
        let source = AppCacheSource()
        let row = try XCTUnwrap(source.discover(fixture.context()).first)
        XCTAssertFalse(source.perform(row, fixture.context(busyPaths: { nil })).done)
        let added = try fixture.file(base + "/new")
        XCTAssertFalse(source.perform(row, fixture.context()).done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file))
        XCTAssertTrue(FileManager.default.fileExists(atPath: added))
    }
}
