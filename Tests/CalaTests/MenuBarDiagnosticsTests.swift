import AppKit
import os
import XCTest
@testable import Cala

final class MenuBarDiagnosticsTests: XCTestCase {
    /// Settings lists the menu bar icons from a background queue, and Cala's own icon is one of them.
    @MainActor func testOwnIconIsReadOnTheMainThread() throws {
        // Accessibility reaches this process only once its application has launched.
        NSApplication.shared.setActivationPolicy(.prohibited)
        NSApp.finishLaunching()
        let method = try XCTUnwrap(class_getInstanceMethod(NSApplication.self, #selector(NSApplication.accessibilityExtrasMenuBar)))
        let threads = OSAllocatedUnfairLock(initialState: [Bool]())
        let block: @convention(block) (AnyObject) -> AnyObject? = { _ in
            threads.withLock { $0.append(Thread.isMainThread) }
            return nil
        }
        let original = method_setImplementation(method, imp_implementationWithBlock(block))
        defer { method_setImplementation(method, original) }
        let finished = expectation(description: "read")
        DispatchQueue.global().async {
            _ = MenuBarDiagnostics.read(AXUIElementCreateApplication(getpid()), "AXExtrasMenuBar")
            finished.fulfill()
        }
        wait(for: [finished], timeout: 5)
        let seen = threads.withLock { $0 }
        try XCTSkipIf(seen.isEmpty, "Accessibility did not ask this process")
        XCTAssertFalse(seen.contains(false))
    }
}
