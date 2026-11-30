import Foundation
import os

/// Only Cala's bar and More context menus pause bar work. An ordinary AppKit drag uses the same run-loop mode.
enum MenuTracking {
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "local.cala", category: "MenuTracking")
    private static let signposter = OSSignposter(logger: logger)
    // The attention poll also reads this flag on its utility queue.
    private static let depth = OSAllocatedUnfairLock(initialState: 0)
    static var isTracking: Bool { depth.withLock { $0 > 0 } }

    // Event monitors run on the main thread. A dismissal click can arrive after AppKit returns from tracking.
    private static var lastInterval: ClosedRange<TimeInterval>?
    static func ownsInput(at timestamp: TimeInterval) -> Bool {
        isTracking || lastInterval?.contains(timestamp) == true
    }

    /// The native popup tracks synchronously. Submenus, cancellation and focus changes share the same exit path.
    static func withMenu(origin: String, eventTime: TimeInterval, _ popup: () -> Void) {
        depth.withLock { $0 += 1 }
        let interval = signposter.beginInterval("ContextMenu", id: signposter.makeSignpostID(), "\(origin, privacy: .public)")
        defer {
            if depth.withLock({ $0 -= 1; return $0 == 0 }) {
                lastInterval = eventTime...max(eventTime, ProcessInfo.processInfo.systemUptime)
            }
            signposter.endInterval("ContextMenu", interval)
        }
        popup()
    }
}
