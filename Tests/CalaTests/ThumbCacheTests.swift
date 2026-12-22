import AppKit
import os
import XCTest
@testable import Cala

final class ThumbCacheTests: XCTestCase {
    @MainActor func testHiddenPreviewReleasesAnEvictedImage() {
        let preview = PreviewController(run: ModuleCancellation())
        let cache = ThumbCache { nil }
        weak var retained: NSImage?
        autoreleasepool {
            let image = NSImage(size: NSSize(width: 1, height: 1))
            retained = image
            cache.store(image, id: 1)
            preview.pm.images = cache.cached(ids: [1])
        }

        for id in 2...102 { cache.store(NSImage(size: NSSize(width: 1, height: 1)), id: CGWindowID(id)) }
        XCTAssertNotNil(retained)
        preview.hide()
        XCTAssertNil(retained)
    }

    @MainActor func testPruningIsThrottledAndProtectsConcurrentInsertions() async {
        let calls = OSAllocatedUnfairLock(initialState: 0)
        var cache: ThumbCache!
        cache = ThumbCache {
            let call = calls.withLock { $0 += 1; return $0 }
            if call == 1 { cache.store(NSImage(size: NSSize(width: 1, height: 1)), id: 999) }
            return Set(1...60)
        }
        cache.store(NSImage(size: NSSize(width: 1, height: 1)), id: 998)
        for batch in 0..<10 {
            for id in (batch * 6 + 1)...(batch * 6 + 6) {
                cache.store(NSImage(size: NSSize(width: 1, height: 1)), id: CGWindowID(id))
            }
            await cache.prune(now: Double(batch) / 10)
        }
        XCTAssertEqual(calls.withLock { $0 }, 1)
        XCTAssertNil(cache.cached(998))
        XCTAssertNotNil(cache.cached(999))
        await cache.prune(now: 3)
        XCTAssertNil(cache.cached(999))
    }

    @MainActor func testCapacityAndSubset() {
        let cache = ThumbCache { nil }
        for id in 1...101 { cache.store(NSImage(size: NSSize(width: 1, height: 1)), id: CGWindowID(id)) }
        XCTAssertEqual(cache.stamps.count, 100)
        XCTAssertNil(cache.cached(1))
        XCTAssertEqual(Set(cache.cached(ids: [2, 101, 999]).keys), [2, 101])
    }
}
