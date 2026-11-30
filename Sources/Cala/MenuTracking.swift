import AppKit
import os

/// The previous application can disappear or the user can switch apps during native tracking.
struct MenuFocus {
    let activate: () -> Void
    let calaIsFrontmost: () -> Bool
    let restore: () -> Void
    /// Activation is asynchronous: a request still pending when the menu closes is checked once more shortly after.
    var later: (@escaping () -> Void) -> Void = { work in DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work) }

    func track(wasActive: Bool, keepFocus: () -> Bool, popup: () -> Void) {
        guard !wasActive else { popup(); return }
        activate()
        popup()
        guard !keepFocus() else { return }
        if calaIsFrontmost() { restore(); return }
        // Restores only if the activation landed after the menu closed. A declined request or a switch to another app
        // leaves Cala in the background, so there is nothing to give back.
        let calaIsFrontmost = calaIsFrontmost, restore = restore
        later { if calaIsFrontmost() { restore() } }
    }
}

/// Counts awake portions of main-loop iterations. Sleeping in AppKit waiting for the next event is normal.
struct MenuLoopStats {
    private var awakeSince: TimeInterval?
    private var awakeTime: TimeInterval = 0
    private var sources: [String: Int] = [:]
    private(set) var longest: TimeInterval = 0
    private(set) var longestSources: [String: Int] = [:]
    private(set) var slowSources: [String: Int] = [:]
    private(set) var over16 = 0
    private(set) var over50 = 0

    mutating func wake(at now: TimeInterval) {
        if awakeSince == nil { awakeSince = now }
    }

    mutating func sleep(at now: TimeInterval) {
        if let start = awakeSince { awakeTime += now - start }
        awakeSince = nil
    }

    mutating func ran(_ name: String) { sources[name, default: 0] += 1 }

    mutating func finish(at now: TimeInterval) {
        sleep(at: now)
        let elapsed = awakeTime
        if elapsed > longest {
            longest = elapsed
            longestSources = sources
        }
        if elapsed > 0.016 {
            over16 += 1
            if elapsed > 0.050 { over50 += 1 }
            for (name, count) in sources { slowSources[name, default: 0] += count }
        }
        sources.removeAll(keepingCapacity: true)
        awakeTime = 0
    }
}

final class MenuProbe: NSObject, NSMenuDelegate {
    var loop = MenuLoopStats()
    private(set) var highlights = 0
    private var observedTurns = 0
    private var movesAtHighlight = 0
    private var lastMoveTime: TimeInterval?
    private(set) var activeAtOpen: Bool?
    private(set) var activeAtClose: Bool?

    func menuWillOpen(_ menu: NSMenu) { activeAtOpen = NSApp.isActive }
    func menuDidClose(_ menu: NSMenu) { activeAtClose = NSApp.isActive }
    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        highlights += 1
        if let event = NSApp.currentEvent, event.type == .mouseMoved, event.timestamp != lastMoveTime {
            movesAtHighlight += 1
            lastMoveTime = event.timestamp
        }
    }

    func observe() -> [CFRunLoopObserver] {
        // Split iterations even when there was already another event queued and CF never slept.
        let wake = CFRunLoopObserverCreateWithHandler(nil,
            CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeTimers.rawValue, true, CFIndex.min) { _, activity in
            let now = ProcessInfo.processInfo.systemUptime
            if activity == .beforeTimers {
                self.loop.finish(at: now)
                self.observedTurns += 1
            }
            self.loop.wake(at: now)
        }!
        let sleep = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max) { _, _ in
            self.loop.sleep(at: ProcessInfo.processInfo.systemUptime)
        }!
        for observer in [wake, sleep] {
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, CFRunLoopMode(RunLoop.Mode.eventTracking.rawValue as CFString))
        }
        return [wake, sleep]
    }

    func summary(at end: TimeInterval) -> String {
        loop.finish(at: end)
        func counts(_ sources: [String: Int]) -> String {
            sources.isEmpty ? "none" : sources.keys.sorted().map { "\($0):\(sources[$0]!)" }.joined(separator: ",")
        }
        return "activeAtOpen=\(activeAtOpen.map(String.init) ?? "unknown") activeAtClose=\(activeAtClose.map(String.init) ?? "unknown") highlights=\(highlights) movesAtHighlight=\(movesAtHighlight) "
            + "turns=\(observedTurns) longestMs=\(Int(loop.longest * 1000)) over16=\(loop.over16) over50=\(loop.over50) "
            + "longestSources=\(counts(loop.longestSources)) slowSources=\(counts(loop.slowSources))"
    }
}

/// Only Cala's bar and More context menus pause bar work. An ordinary AppKit drag uses the same run-loop mode.
enum MenuTracking {
    private static let logger = Logger(subsystem: "local.cala", category: "MenuTracking")
    // The attention poll also reads this flag on its utility queue. All probe access is on the main thread.
    private static let depth = OSAllocatedUnfairLock(initialState: 0)
    private static var probe: MenuProbe?
    static var isTracking: Bool { depth.withLock { $0 > 0 } }

    static func noteSource(_ name: String) { probe?.loop.ran(name) }

    // Event monitors run on the main thread. A dismissal click can arrive after AppKit returns from tracking.
    private static var lastInterval: ClosedRange<TimeInterval>?
    static func ownsInput(at timestamp: TimeInterval) -> Bool {
        isTracking || lastInterval?.contains(timestamp) == true
    }

    static func withMenu(origin: String, eventTime: TimeInterval, wasActive: Bool, sourceWasKey: Bool,
                         _ popup: (MenuProbe) -> Void) {
        let parent = probe
        let session = MenuProbe()
        probe = session
        depth.withLock { $0 += 1 }
        let start = ProcessInfo.processInfo.systemUptime
        let observers = session.observe()
        defer {
            let end = ProcessInfo.processInfo.systemUptime
            observers.forEach(CFRunLoopObserverInvalidate)
            probe = parent
            if depth.withLock({ $0 -= 1; return $0 == 0 }) { lastInterval = eventTime...max(eventTime, end) }
            let summary = session.summary(at: end)
            let ms = Int((end - start) * 1000)
            logger.notice("origin=\(origin, privacy: .public) wasActive=\(wasActive, privacy: .public) sourceWasKey=\(sourceWasKey, privacy: .public) durationMs=\(ms, privacy: .public) \(summary, privacy: .public)")
        }
        popup(session)
    }
}
