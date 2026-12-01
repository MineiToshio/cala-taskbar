import AppKit
import os

/// Nearest-rank percentiles of latencies in seconds. Bounded memory: past the cap only count and maximum grow.
struct LatencySamples {
    static let cap = 4096
    private var values: [TimeInterval] = []
    private(set) var count = 0
    private(set) var max: TimeInterval = 0

    init() { values.reserveCapacity(Self.cap) }

    mutating func add(_ value: TimeInterval) {
        count += 1
        max = Swift.max(max, value)
        if values.count < Self.cap { values.append(value) }
    }

    /// "p50/p95/max" in whole milliseconds, or "none". Sorted once, after tracking.
    var text: String {
        guard !values.isEmpty else { return "none" }
        let sorted = values.sorted()
        let p50 = sorted[(sorted.count - 1) / 2]
        let p95 = sorted[(95 * sorted.count - 1) / 100]
        return [p50, p95, max].map { String(Int(($0 * 1000).rounded())) }.joined(separator: "/")
    }
}

/// Pointer events the menu loop dequeued and the highlights they produced. Times share NSEvent's uptime clock.
struct MenuMotion {
    /// A highlight later than this is reported with Cala's activation state at that moment.
    static let slowHighlight: TimeInterval = 0.050
    /// Gaps shorter than this count as continuous movement for the rate.
    static let continuousGap: TimeInterval = 0.100
    static let maxSlowNotes = 4

    private(set) var moves = 0
    private(set) var delivery = LatencySamples()
    private(set) var highlight = LatencySamples()
    private(set) var behind = LatencySamples()
    private(set) var highlightsWithoutMove = 0
    private(set) var slowCount = 0
    struct SlowHighlight {
        let lag: TimeInterval
        let active: Bool
        let key: Bool
        var behind: TimeInterval?

        var text: String {
            let lead = behind.map { "\(Int(($0 * 1000).rounded()))ms" } ?? "unknown"
            return "\(Int((lag * 1000).rounded()))ms/behind\(lead):active=\(active),key=\(key)"
        }
    }

    private(set) var slow: [SlowHighlight] = []
    let opened: TimeInterval
    private var lastMove: TimeInterval?
    private var movingTime: TimeInterval = 0
    private var movingGaps = 0

    init(opened: TimeInterval) { self.opened = opened }

    static func isMotion(_ type: NSEvent.EventType) -> Bool {
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: return true
        default: return false
        }
    }

    /// Movement rate while the pointer was moving, so pauses while reading the menu do not dilute it.
    var movingRate: Int? { movingTime > 0 ? Int((Double(movingGaps) / movingTime).rounded()) : nil }

    /// Called right after the loop handled its current event. The same event seen twice counts once.
    mutating func saw(_ type: NSEvent.EventType, at timestamp: TimeInterval, now: TimeInterval) {
        guard Self.isMotion(type), timestamp >= opened, timestamp <= now, lastMove.map({ timestamp > $0 }) ?? true else { return }
        if let last = lastMove, timestamp - last < Self.continuousGap {
            movingTime += timestamp - last
            movingGaps += 1
        }
        lastMove = timestamp
        moves += 1
        delivery.add(now - timestamp)
    }

    /// Read local activation state only for the first few slow highlights. Format the notes at close.
    mutating func highlighted(at timestamp: TimeInterval, now: TimeInterval, state: () -> (active: Bool, key: Bool)) {
        let lag = now - timestamp
        highlight.add(lag)
        guard lag > Self.slowHighlight else { return }
        slowCount += 1
        if slow.count < Self.maxSlowNotes {
            let state = state()
            slow.append(SlowHighlight(lag: lag, active: state.active, key: state.key))
        }
    }

    mutating func otherHighlight() { highlightsWithoutMove += 1 }

    mutating func recordLead(_ lead: TimeInterval, slowIndex: Int?) {
        behind.add(lead)
        if let slowIndex { slow[slowIndex].behind = lead }
    }
}

/// Read Quartz off the tracking thread. Keep at most one request outstanding and sample at most 20 Hz.
/// A movement after the highlight can overwrite the HID timestamp before we read it. Omit ambiguous samples.
final class MenuHIDLead {
    struct Sample {
        let lead: TimeInterval?
        let slowIndex: Int?
    }

    private let result = OSAllocatedUnfairLock<Sample?>(initialState: nil)
    private var pending = false
    private var nextRead: TimeInterval = 0

    static func lead(age: TimeInterval, start: TimeInterval, end: TimeInterval,
                     event: TimeInterval, highlight: TimeInterval) -> TimeInterval? {
        guard age.isFinite, age >= 0, end - start <= 0.001,
              end - age >= event, end - age <= highlight else { return nil }
        return max(0, start - age - event)
    }

    func collect(into motion: inout MenuMotion) {
        guard pending, let sample = result.withLock({ $0 }) else { return }
        pending = false
        if let lead = sample.lead { motion.recordLead(lead, slowIndex: sample.slowIndex) }
    }

    func request(_ type: CGEventType, event: TimeInterval, highlight: TimeInterval, slowIndex: Int?) {
        guard !pending, highlight >= nextRead else { return }
        pending = true
        nextRead = highlight + 0.050
        result.withLock { $0 = nil }
        DispatchQueue.global(qos: .utility).async { [result] in
            let start = ProcessInfo.processInfo.systemUptime
            let age = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: type)
            let end = ProcessInfo.processInfo.systemUptime
            let lead = Self.lead(age: age, start: start, end: end, event: event, highlight: highlight)
            result.withLock { $0 = Sample(lead: lead, slowIndex: slowIndex) }
        }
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

/// The kernel's view of Cala while a menu tracks: its scheduling role and whether App Nap suppresses it.
enum ProcessState {
    static var role: String {
        var policy = task_category_policy_data_t(role: TASK_UNSPECIFIED)
        var count = mach_msg_type_number_t(MemoryLayout<task_category_policy_data_t>.size / MemoryLayout<integer_t>.size)
        var isDefault: boolean_t = 0
        let result = withUnsafeMutablePointer(to: &policy) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_policy_get(mach_task_self_, task_policy_flavor_t(TASK_CATEGORY_POLICY), $0, &count, &isDefault)
            }
        }
        guard result == KERN_SUCCESS else { return "unknown" }
        switch policy.role {
        case TASK_FOREGROUND_APPLICATION: return "foreground"
        case TASK_BACKGROUND_APPLICATION: return "background"
        case TASK_DEFAULT_APPLICATION: return "default"
        case TASK_UNSPECIFIED: return "unspecified"
        default: return "\(policy.role.rawValue)"
        }
    }

    /// PROC_FLAG_SUPPRESSED in proc_bsdinfo.pbi_flags (XNU sys/proc_info_private.h).
    static var napped: Bool? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(getpid(), PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info.pbi_flags & 0x800000 != 0
    }

    /// Pointer movements the HID system has seen this session, including drags with a button held.
    static var hidMoves: UInt32 {
        [CGEventType.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged].reduce(0) {
            $0 &+ CGEventSource.counterForEventType(.hidSystemState, eventType: $1)
        }
    }
}

final class MenuProbe: NSObject, NSMenuDelegate {
    var loop = MenuLoopStats()
    private(set) var motion: MenuMotion
    private let hidLead = MenuHIDLead()

    private(set) var highlights = 0
    private var observedTurns = 0
    private var movesAtHighlight = 0
    private var lastMoveTime: TimeInterval?
    private(set) var activeAtOpen: Bool?
    private(set) var activeAtClose: Bool?
    private var roleAtOpen = "unknown"
    private var nappedAtOpen: Bool?
    private var hidMovesAtOpen: UInt32?
    private var hidMovesAtClose: UInt32?

    var sourceKeyAtReturn: Bool?

    init(eventTime: TimeInterval) {
        self.motion = MenuMotion(opened: eventTime)
    }

    func menuWillOpen(_ menu: NSMenu) {
        activeAtOpen = NSApp.isActive
        roleAtOpen = ProcessState.role
        nappedAtOpen = ProcessState.napped
        hidMovesAtOpen = ProcessState.hidMoves
    }

    func menuDidClose(_ menu: NSMenu) {
        activeAtClose = NSApp.isActive
        hidMovesAtClose = ProcessState.hidMoves
    }

    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        highlights += 1
        let event = NSApp.currentEvent
        if let event, event.type == .mouseMoved, event.timestamp != lastMoveTime {
            movesAtHighlight += 1
            lastMoveTime = event.timestamp
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard item != nil, let event, MenuMotion.isMotion(event.type),
              event.timestamp >= motion.opened, event.timestamp <= now,
              let type = CGEventType(rawValue: UInt32(event.type.rawValue)) else {
            motion.otherHighlight()
            return
        }
        hidLead.collect(into: &motion)
        let index = motion.slow.count
        motion.highlighted(at: event.timestamp, now: now) { (NSApp.isActive, NSApp.keyWindow != nil) }
        hidLead.request(type, event: event.timestamp, highlight: now, slowIndex: motion.slow.count > index ? index : nil)
    }

    /// The loop's current event right after it was handled. Two events handled in one turn count as one.
    private func sampleEvent(at now: TimeInterval) {
        guard let event = NSApp?.currentEvent else { return }
        motion.saw(event.type, at: event.timestamp, now: now)
    }

    func observe() -> [CFRunLoopObserver] {
        // Split iterations even when there was already another event queued and CF never slept.
        let wake = CFRunLoopObserverCreateWithHandler(nil,
            CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeTimers.rawValue, true, CFIndex.min) { _, activity in
            let now = ProcessInfo.processInfo.systemUptime
            if activity == .beforeTimers {
                self.sampleEvent(at: now)
                self.loop.finish(at: now)
                self.observedTurns += 1
            }
            self.loop.wake(at: now)
        }!
        let sleep = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max) { _, _ in
            let now = ProcessInfo.processInfo.systemUptime
            self.sampleEvent(at: now)
            self.loop.sleep(at: now)
        }!
        for observer in [wake, sleep] {
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, CFRunLoopMode(RunLoop.Mode.eventTracking.rawValue as CFString))
        }
        return [wake, sleep]
    }

    func summary(at end: TimeInterval) -> String {
        loop.finish(at: end)
        hidLead.collect(into: &motion)
        func counts(_ sources: [String: Int]) -> String {
            sources.isEmpty ? "none" : sources.keys.sorted().map { "\($0):\(sources[$0]!)" }.joined(separator: ",")
        }
        let hid = hidMovesAtOpen.flatMap { open in hidMovesAtClose.map { String($0 &- open) } } ?? "unknown"
        return "activeAtOpen=\(activeAtOpen.map(String.init) ?? "unknown") activeAtClose=\(activeAtClose.map(String.init) ?? "unknown") "
            + "sourceKeyAtReturn=\(sourceKeyAtReturn.map(String.init) ?? "unknown") roleAtOpen=\(roleAtOpen) nappedAtOpen=\(nappedAtOpen.map(String.init) ?? "unknown") "
            + "highlights=\(highlights) movesAtHighlight=\(movesAtHighlight) otherHighlights=\(motion.highlightsWithoutMove) "
            + "highlightMs=\(motion.highlight.text) behindMs=\(motion.behind.text) behindSamples=\(motion.behind.count) "
            + "slowHighlights=\(motion.slowCount) slow=[\(motion.slow.map(\.text).joined(separator: " "))] "
            + "moves=\(motion.moves) hidMoves=\(hid) moveHz=\(motion.movingRate.map(String.init) ?? "none") deliveryMs=\(motion.delivery.text) "
            + "turns=\(observedTurns) longestMs=\(Int(loop.longest * 1000)) over16=\(loop.over16) over50=\(loop.over50) "
            + "longestSources=\(counts(loop.longestSources)) slowSources=\(counts(loop.slowSources))"
    }
}

/// Only Cala's bar and More context menus pause bar work. An ordinary AppKit drag uses the same run-loop mode.
enum MenuTracking {
    static let didEnd = Notification.Name("local.cala.menuTrackingDidEnd")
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
        let session = MenuProbe(eventTime: eventTime)
        probe = session
        depth.withLock { $0 += 1 }
        let start = ProcessInfo.processInfo.systemUptime
        let observers = session.observe()
        defer {
            let end = ProcessInfo.processInfo.systemUptime
            observers.forEach(CFRunLoopObserverInvalidate)
            probe = parent
            let outermost = depth.withLock { $0 -= 1; return $0 == 0 }
            if outermost { lastInterval = eventTime...max(eventTime, end) }
            let summary = session.summary(at: end)
            let ms = Int((end - start) * 1000)
            logger.notice("origin=\(origin, privacy: .public) wasActive=\(wasActive, privacy: .public) sourceWasKey=\(sourceWasKey, privacy: .public) durationMs=\(ms, privacy: .public) \(summary, privacy: .public)")
            if outermost { NotificationCenter.default.post(name: didEnd, object: nil) }
        }
        popup(session)
    }
}
