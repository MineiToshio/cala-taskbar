import WebKit
import XCTest
@testable import Cala

@MainActor
final class MusicSignOutTests: XCTestCase {
    private func store(with name: String) async throws -> WKWebsiteDataStore {
        let store = WKWebsiteDataStore.nonPersistent()
        let cookie = try XCTUnwrap(HTTPCookie(properties: [.name: name, .value: "fixture", .domain: ".example.test", .path: "/"]))
        await store.httpCookieStore.setCookie(cookie)
        return store
    }

    func testSignOutClearsOnlyCalasWebDataAndLeavesThePlayerClean() async throws {
        let own = try await store(with: "own"), other = try await store(with: "other")
        let player = MusicWebPlayer(dataStore: own)
        let signOut = try XCTUnwrap(player.signOut())
        XCTAssertNil(player.signOut(), "A second click waits for the first")
        // Asked for while the session is being deleted, then turned off: the page must not load.
        player.prepare()
        XCTAssertFalse(player.isPrepared)
        player.release()
        await signOut.value

        let left = await own.httpCookieStore.allCookies(), untouched = await other.httpCookieStore.allCookies()
        XCTAssertTrue(left.isEmpty)
        XCTAssertEqual(untouched.map(\.name), ["other"])
        XCTAssertFalse(player.isPrepared)
        XCTAssertNil(player.state)
        XCTAssertNil(player.failure)
    }
}
