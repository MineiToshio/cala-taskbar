import AppKit
import os
import XCTest
@testable import Cala

final class MinimizeClickTests: XCTestCase {
    /// A click can land on one of Cala's own windows. Asking Cala about it from the click queue froze the app.
    @MainActor func testOwnWindowIsNeverAskedFromTheClickQueue() throws {
        // Accessibility reaches this process only once its application has launched.
        NSApplication.shared.setActivationPolicy(.prohibited)
        NSApp.finishLaunching()
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 300, height: 200),
                              styleMask: [.titled, .miniaturizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.orderFrontRegardless()
        defer { window.close() }
        let id = CGWindowID(window.windowNumber)
        // The window server lists a new window a moment later.
        let listed = Date(timeIntervalSinceNow: 5)
        while WindowService.ownerBelowMenuBar(of: id) == nil, Date() < listed { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)) }
        XCTAssertEqual(WindowService.ownerBelowMenuBar(of: id), getpid())

        let selector = #selector(NSApplication.accessibilityHitTest(_:))
        let method = try XCTUnwrap(class_getInstanceMethod(NSApplication.self, selector))
        let threads = OSAllocatedUnfairLock(initialState: [Bool]())
        let block: @convention(block) (AnyObject, NSPoint) -> AnyObject? = { _, _ in
            threads.withLock { $0.append(Thread.isMainThread) }
            return nil
        }
        let original = method_setImplementation(method, imp_implementationWithBlock(block))
        defer { method_setImplementation(method, original) }
        func ask(_ body: @escaping @Sendable () -> Void) {
            let finished = expectation(description: "asked")
            DispatchQueue.global().async { body(); finished.fulfill() }
            wait(for: [finished], timeout: 5)
        }
        // The hazard is real: the same question put straight to this process is answered off the main thread.
        ask {
            var element: AXUIElement?
            AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(getpid()), 200, 200, &element)
        }
        try XCTSkipIf(threads.withLock { $0.isEmpty }, "Accessibility did not ask this process")
        XCTAssertEqual(threads.withLock { $0 }, [false])
        threads.withLock { $0.removeAll() }

        ask { XCTAssertNil(MinimizeWatcher.minimizeButtonWindow(at: CGPoint(x: 200, y: 200), in: id)) }
        XCTAssertEqual(threads.withLock { $0 }, [])
    }

    /// The menu bar hosts the icons of other apps, Cala's included, and passes questions about them on to those apps.
    @MainActor func testMenuBarWindowsAreNeverAsked() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 300, height: 200),
                              styleMask: [.titled, .miniaturizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.orderFrontRegardless()
        defer { window.close() }
        let id = CGWindowID(window.windowNumber)
        func owner(at level: NSWindow.Level, expected: pid_t?) -> pid_t? {
            window.level = level
            let applied = Date(timeIntervalSinceNow: 5)
            while WindowService.ownerBelowMenuBar(of: id) != expected, Date() < applied { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)) }
            return WindowService.ownerBelowMenuBar(of: id)
        }
        XCTAssertEqual(owner(at: .floating, expected: getpid()), getpid())
        XCTAssertNil(owner(at: .mainMenu, expected: nil))
        XCTAssertEqual(owner(at: .normal, expected: getpid()), getpid())
        XCTAssertNil(owner(at: .statusBar, expected: nil))
    }
}
