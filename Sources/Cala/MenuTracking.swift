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

    var p95: TimeInterval? { percentile95(of: values.sorted()) }

    private func percentile95(of sorted: [TimeInterval]) -> TimeInterval? {
        sorted.isEmpty ? nil : sorted[(95 * sorted.count - 1) / 100]
    }

    static func ms(_ seconds: TimeInterval?) -> String {
        seconds.map { String(Int(($0 * 1000).rounded())) } ?? "none"
    }

    /// "p50/p95/max" in whole milliseconds, or "none". Sorted once, after tracking.
    var text: String {
        guard !values.isEmpty else { return "none" }
        let sorted = values.sorted()
        let p50 = sorted[(sorted.count - 1) / 2]
        return [p50, percentile95(of: sorted), max].map(Self.ms).joined(separator: "/")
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
    @discardableResult
    mutating func saw(_ type: NSEvent.EventType, at timestamp: TimeInterval, now: TimeInterval) -> Bool {
        guard Self.isMotion(type), timestamp >= opened, timestamp <= now, lastMove.map({ timestamp > $0 }) ?? true else { return false }
        if let last = lastMove, timestamp - last < Self.continuousGap {
            movingTime += timestamp - last
            movingGaps += 1
        }
        lastMove = timestamp
        moves += 1
        delivery.add(now - timestamp)
        return true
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

    private static let busy = OSAllocatedUnfairLock(initialState: false)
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
        nextRead = highlight + 0.050
        // A stalled WindowServer read must not accumulate one blocked worker per new menu.
        guard Self.busy.withLock({ busy in
            guard !busy else { return false }
            busy = true
            return true
        }) else { return }
        pending = true
        result.withLock { $0 = nil }
        DispatchQueue.global(qos: .utility).async { [result] in
            defer { Self.busy.withLock { $0 = false } }
            guard SessionActivity.shared.isOnConsole else {
                result.withLock { $0 = Sample(lead: nil, slowIndex: slowIndex) }
                return
            }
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


}

/// Match each upstream move to the next time the menu loop observed a move.
struct MenuMoveGap {
    struct HardwareMove {
        let time: TimeInterval
        let point: CGPoint
        var segment = 0
    }

    struct Receipt {
        let eventTime: TimeInterval
        let observed: TimeInterval
        var segment = 0
    }

    var inside = 0
    var outside = 0
    var unmatched = 0
    var gap = LatencySamples()

    init(frame: CGRect, hardware: [HardwareMove], receipts: [MenuMoveGap.Receipt]) {
        var next = receipts.startIndex
        for move in hardware {
            guard frame.contains(move.point) else { outside += 1; continue }
            inside += 1
            while next < receipts.endIndex {
                let receipt = receipts[next]
                // The same boot timestamp arrives as integer nanoseconds in Quartz and seconds in AppKit.
                if receipt.segment > move.segment ||
                    (receipt.segment == move.segment && receipt.eventTime + 1e-9 >= move.time) { break }
                next += 1
            }
            if next < receipts.endIndex, receipts[next].segment == move.segment {
                gap.add(max(0, receipts[next].observed - move.time))
            } else {
                unmatched += 1
            }
        }
    }
}

/// A listener scoped to one visible menu. Only append timestamps and positions on the tap thread.
final class MenuDelivery {
    private struct Recording {
        var recording = true
        var total = 0
        var moves: [MenuMoveGap.HardwareMove] = []
        var dropped = 0
        var segment = 0
        var segmentStart: TimeInterval = 0
    }

    static let motionMask: CGEventMask = [CGEventType.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        .reduce(0) { $0 | (1 << $1.rawValue) }
    private static let cap = 8192
    private let data = OSAllocatedUnfairLock(uncheckedState: Recording())
    private var tap: SessionEventTap?
    private var sessionObserver: UUID?
    var frame: CGRect?

    init() {
        data.withLockUnchecked { $0.moves.reserveCapacity(Self.cap) }
        guard SessionActivity.shared.isOnConsole else { return }
        // This passive mouse-only mask works without a keyboard Input Monitoring grant.
        // See the independent mouse/keyboard probes in scripts/prototypes/drag-tap.
        tap = SessionEventTap(name: "Cala.menu.tap", options: .listenOnly, mask: Self.motionMask, handle: { [data] _, event in
            var move = MenuMoveGap.HardwareMove(time: Double(event.timestamp) / 1_000_000_000, point: event.location)
            data.withLockUnchecked { state in
                guard state.recording else { return }
                state.total += 1
                guard move.time >= state.segmentStart else { return }
                if state.moves.count < Self.cap {
                    move.segment = state.segment
                    state.moves.append(move)
                } else { state.dropped += 1 }
            }
            return false
        })
        sessionObserver = SessionActivity.shared.observe { [weak self] active in
            if !active { self?.stop() }
        }
    }

    /// Only the innermost tracking loop can observe receipts. A late event from a closed
    /// submenu must not be paired with the parent's next receipt.
    func setSegment(_ segment: Int, startingAt start: TimeInterval) {
        data.withLockUnchecked {
            $0.segment = segment
            $0.segmentStart = start
        }
    }

    func stop() {
        data.withLockUnchecked { $0.recording = false }
        tap?.stop()
        SessionActivity.shared.remove(sessionObserver)
        sessionObserver = nil
    }

    func summary(opened: TimeInterval, closed: TimeInterval, received: Int, receipts: [MenuMoveGap.Receipt]) -> String {
        stop()
        let (moves, dropped, total) = data.withLockUnchecked { ($0.moves, $0.dropped, $0.total) }
        let installed = tap?.didInstall == true
        let status = installed ? "ok" : "unavailable"
        let gap = (installed ? frame : nil).map { frame in
            MenuMoveGap(frame: frame, hardware: moves.filter { $0.time >= opened && $0.time <= closed }, receipts: receipts)
        }
        func count(_ n: Int?) -> String { n.map(String.init) ?? "unknown" }
        let bounds = frame.map { "\(Int($0.minX)),\(Int($0.minY)),\(Int($0.width)),\(Int($0.height))" } ?? "unknown"
        let unmatched = (received == receipts.count && dropped == 0) ? gap?.unmatched : nil
        let maximum = gap.flatMap { $0.gap.count > 0 ? $0.gap.max : nil }
        return "hwTap=\(status) hidMoves=\(count(installed ? total : nil)) menuFrame=\(bounds) hwMovesInside=\(count(gap?.inside)) hwMovesOutside=\(count(gap?.outside)) "
            + "received=\(received) gapMaxMs=\(LatencySamples.ms(maximum)) gapP95Ms=\(LatencySamples.ms(gap?.gap.p95)) "
            + "hwUnmatched=\(count(unmatched)) hwDropped=\(dropped) receiptDropped=\(received - receipts.count)"
    }
}

final class MenuProbe: NSObject, NSMenuDelegate {
    var loop = MenuLoopStats()
    private(set) var motion: MenuMotion
    private let hidLead = MenuHIDLead()
    private let openingPress: TimeInterval?
    private(set) var trackingBeganAt: TimeInterval?
    private var trackingEndedAt: TimeInterval?
    private var delivery: MenuDelivery?
    private var receipts: [MenuMoveGap.Receipt] = []
    private var received = 0
    private static let receiptCap = 8192
    let menu: NSMenu?
    private var segment = 0
    private var segmentStart: TimeInterval = 0
    private var nextFrameRead: TimeInterval = 0
    let onConsole: Bool
    private let primaryHeight: CGFloat?

    private(set) var highlights = 0
    private var observedTurns = 0
    private var movesAtHighlight = 0
    private var lastMoveTime: TimeInterval?
    private(set) var activeAtOpen: Bool?
    private(set) var activeAtClose: Bool?
    private var roleAtOpen = "unknown"
    private var nappedAtOpen: Bool?

    var sourceKeyAtReturn: Bool?

    init(eventTime: TimeInterval, event: NSEvent?, menu: NSMenu?) {
        self.motion = MenuMotion(opened: eventTime)
        self.openingPress = event.flatMap { [.leftMouseDown, .rightMouseDown, .keyDown].contains($0.type) ? $0.timestamp : nil }
        self.menu = menu
        onConsole = menu != nil && SessionActivity.shared.isOnConsole
        primaryHeight = menu == nil ? nil : NSScreen.screens.first?.frame.height
        if menu != nil { receipts.reserveCapacity(Self.receiptCap) }
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard trackingBeganAt == nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        trackingBeganAt = now
        delivery = MenuDelivery()
        activeAtOpen = NSApp?.isActive
        roleAtOpen = ProcessState.role
        nappedAtOpen = ProcessState.napped
    }

    func menuDidClose(_ menu: NSMenu) {
        guard trackingEndedAt == nil else { return }
        trackingEndedAt = ProcessInfo.processInfo.systemUptime
        delivery?.stop()
        activeAtClose = NSApp?.isActive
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

    func setCurrent(_ current: Bool) {
        segment += 1
        segmentStart = current ? ProcessInfo.processInfo.systemUptime : .infinity
        delivery?.setSegment(segment, startingAt: segmentStart)
    }

    private func sampleFrame(at now: TimeInterval) {
        guard let delivery, delivery.frame == nil, now >= nextFrameRead,
              let menu, let primaryHeight else { return }
        nextFrameRead = now + 0.05
        // AppKit exposes the bounds of this specific menu in screen coordinates, including for submenus.
        let frame = menu.accessibilityFrame()
        guard !frame.isEmpty, !frame.isInfinite, frame.minX.isFinite, frame.maxY.isFinite else { return }
        delivery.frame = CGRect(x: frame.minX, y: primaryHeight - frame.maxY, width: frame.width, height: frame.height)
    }

    /// The loop's current event right after it was handled. Two events handled in one turn count as one.
    private func sampleEvent(at now: TimeInterval) {
        guard MenuTracking.currentProbe === self, trackingEndedAt == nil else { return }
        sampleFrame(at: now)
        guard let event = NSApp?.currentEvent else { return }
        guard motion.saw(event.type, at: event.timestamp, now: now), let opened = trackingBeganAt,
              event.timestamp >= max(opened, segmentStart) else { return }
        received += 1
        if receipts.count < Self.receiptCap {
            receipts.append(.init(eventTime: event.timestamp, observed: now, segment: segment))
        }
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
        let openLag = trackingBeganAt.flatMap { began in openingPress.flatMap { began >= $0 ? began - $0 : nil } }
        let deliverySummary = trackingBeganAt.flatMap {
            delivery?.summary(opened: $0, closed: trackingEndedAt ?? end, received: received, receipts: receipts)
        } ?? "hwTap=unavailable hidMoves=unknown menuFrame=unknown hwMovesInside=unknown hwMovesOutside=unknown received=0 gapMaxMs=none gapP95Ms=none"
        return "openLagMs=\(LatencySamples.ms(openLag)) onConsole=\(onConsole) \(deliverySummary) "
            + "activeAtOpen=\(activeAtOpen.map(String.init) ?? "unknown") activeAtClose=\(activeAtClose.map(String.init) ?? "unknown") "
            + "sourceKeyAtReturn=\(sourceKeyAtReturn.map(String.init) ?? "unknown") roleAtOpen=\(roleAtOpen) nappedAtOpen=\(nappedAtOpen.map(String.init) ?? "unknown") "
            + "highlights=\(highlights) movesAtHighlight=\(movesAtHighlight) otherHighlights=\(motion.highlightsWithoutMove) "
            + "highlightMs=\(motion.highlight.text) behindMs=\(motion.behind.text) behindSamples=\(motion.behind.count) "
            + "slowHighlights=\(motion.slowCount) slow=[\(motion.slow.map(\.text).joined(separator: " "))] "
            + "moves=\(motion.moves) moveHz=\(motion.movingRate.map(String.init) ?? "none") deliveryMs=\(motion.delivery.text) "
            + "turns=\(observedTurns) longestMs=\(Int(loop.longest * 1000)) over16=\(loop.over16) over50=\(loop.over50) "
            + "longestSources=\(counts(loop.longestSources)) slowSources=\(counts(loop.slowSources))"
    }
}

enum MenuOrigin: String, CaseIterable {
    case barApp = "bar.app"
    case barTray = "bar.tray"
    case barSettings = "bar.settings"
    case more, status, zones, swiftui
}

enum MenuTracking {
    static let didBegin = Notification.Name("local.cala.menuTrackingDidBegin")
    static let didEnd = Notification.Name("local.cala.menuTrackingDidEnd")
    static let willRunAction = Notification.Name("local.cala.menuTrackingWillRunAction")
    private static let logger = Logger(subsystem: "local.cala", category: "MenuTracking")
    // The attention poll reads depth off-main. Sessions and native menu notifications are main-thread only.
    private static let depth = OSAllocatedUnfairLock(initialState: 0)

    private struct Tracking {
        let probe: MenuProbe
        let origin: String
        let start: TimeInterval
        let wasActive: Bool
        let sourceWasKey: Bool
        let observers: [CFRunLoopObserver]
        let native: Bool
    }

    private final class Registration: NSObject, NSMenuDelegate {
        let origin: MenuOrigin
        let event: NSEvent?

        init(origin: MenuOrigin, event: NSEvent?) {
            self.origin = origin
            self.event = event
        }

        func menuWillOpen(_ menu: NSMenu) {
            MenuTracking.beginNative(menu)
        }

        func menuDidClose(_ menu: NSMenu) {
            MenuTracking.endNative(menu)
        }

        func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
            MenuTracking.highlightNative(menu, item: item)
        }
    }

    private static let registered = NSMapTable<NSMenu, Registration>.weakToStrongObjects()
    private static let sourceWindows = NSMapTable<NSMenu, NSWindow>.weakToWeakObjects()
    private static var sessionObserver: UUID?
    private static var notificationObservers: [NSObjectProtocol] = []
    private static var stack: [Tracking] = []
    static var currentProbe: MenuProbe? { stack.last?.probe }
    static var isTracking: Bool { depth.withLock { $0 > 0 } }

    static func install() {
        guard notificationObservers.isEmpty else { return }
        let center = NotificationCenter.default
        notificationObservers = [
            center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
                guard let menu = note.object as? NSMenu, menu !== NSApp?.mainMenu else { return }
                beginNative(menu)
            },
            center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: nil) { note in
                if let menu = note.object as? NSMenu { endNative(menu) }
            },
            center.addObserver(forName: NSMenu.willSendActionNotification, object: nil, queue: nil) { note in
                guard let menu = note.object as? NSMenu else { return }
                // A submenu belongs to its root. AppKit can send the action after tracking ends.
                var root = menu
                while let parent = root.supermenu { root = parent }
                guard let window = sourceWindows.object(forKey: root) else { return }
                center.post(name: willRunAction, object: window)
            }
        ]
        sessionObserver = SessionActivity.shared.observe { active in
            guard !active else { return }
            // Dismiss an interrupted loop, including a SwiftUI popup with no delegate of ours.
            for tracking in stack.reversed() {
                guard let menu = tracking.probe.menu else { continue }
                menu.cancelTrackingWithoutAnimation()
                tracking.probe.menuDidClose(menu)
                end(tracking.probe)
            }
        }
    }

    /// For menus AppKit opens and closes itself, use a weak registration and its native tracking lifetime.
    @discardableResult
    static func withMenu(_ menu: NSMenu, origin: MenuOrigin, event: NSEvent? = nil) -> NSMenu {
        let registration = Registration(origin: origin, event: event)
        registered.setObject(registration, forKey: menu)
        if menu.delegate == nil { menu.delegate = registration }
        return menu
    }

    static func beginNative(_ menu: NSMenu) {
        guard SessionActivity.shared.isOnConsole, !stack.contains(where: { $0.probe.menu === menu }) else { return }
        let registration = registered.object(forKey: menu)
        // A registered Zones submenu gets its own probe. Other submenus belong to their root's loop.
        guard registration != nil || menu.supermenu == nil else { return }
        let event = registration?.event ?? NSApp?.currentEvent
        let sourceWindow = event?.window ?? (registration == nil ? NSApp?.keyWindow : nil)
        let probe = begin(origin: (registration?.origin ?? .swiftui).rawValue, menu: menu, event: event,
                          eventTime: event?.timestamp ?? ProcessInfo.processInfo.systemUptime,
                          wasActive: NSApp?.isActive ?? false, sourceWasKey: sourceWindow?.isKeyWindow ?? false,
                          sourceWindow: sourceWindow, native: true)
        probe.menuWillOpen(menu)
    }

    static func highlightNative(_ menu: NSMenu, item: NSMenuItem?) {
        guard let probe = currentProbe, probe.menu === menu else { return }
        probe.menu(menu, willHighlight: item)
    }

    static func endNative(_ menu: NSMenu) {
        guard let tracking = stack.last(where: { $0.native && $0.probe.menu === menu }) else { return }
        tracking.probe.menuDidClose(menu)
        end(tracking.probe)
    }

    static func noteSource(_ name: String) { currentProbe?.loop.ran(name) }

    // A dismissal click can arrive after AppKit returns from tracking.
    private static var lastInterval: ClosedRange<TimeInterval>?
    static func ownsInput(at timestamp: TimeInterval) -> Bool {
        isTracking || lastInterval?.contains(timestamp) == true
    }

    static func withMenu(_ menu: NSMenu, origin: MenuOrigin, event: NSEvent?, sourceWindow: NSWindow,
                         _ popup: (MenuProbe) -> Void) {
        let session = begin(origin: origin.rawValue, menu: menu, event: event,
                            eventTime: event?.timestamp ?? ProcessInfo.processInfo.systemUptime,
                            wasActive: NSApp.isActive, sourceWasKey: sourceWindow.isKeyWindow,
                            sourceWindow: sourceWindow, native: false)
        defer { end(session) }
        popup(session)
    }

    static func withMenu(origin: String, eventTime: TimeInterval, wasActive: Bool, sourceWasKey: Bool,
                         _ popup: (MenuProbe) -> Void) {
        let session = begin(origin: origin, menu: nil, event: nil, eventTime: eventTime,
                            wasActive: wasActive, sourceWasKey: sourceWasKey, native: false)
        defer { end(session) }
        popup(session)
    }

    private static func begin(origin: String, menu: NSMenu?, event: NSEvent?, eventTime: TimeInterval,
                              wasActive: Bool, sourceWasKey: Bool, sourceWindow: NSWindow? = nil,
                              native: Bool) -> MenuProbe {
        let session = MenuProbe(eventTime: eventTime, event: event, menu: menu)
        if let menu {
            if let sourceWindow { sourceWindows.setObject(sourceWindow, forKey: menu) }
            else { sourceWindows.removeObject(forKey: menu) }
        }
        let tracking = Tracking(probe: session, origin: origin,
                                start: ProcessInfo.processInfo.systemUptime, wasActive: wasActive,
                                sourceWasKey: sourceWasKey, observers: session.observe(), native: native)
        currentProbe?.setCurrent(false)
        stack.append(tracking)
        let outermost = depth.withLock { $0 += 1; return $0 == 1 }
        if outermost { NotificationCenter.default.post(name: didBegin, object: nil) }
        return session
    }

    private static func end(_ session: MenuProbe) {
        guard let index = stack.firstIndex(where: { $0.probe === session }) else { return }
        // AppKit may finish the root before delivering a submenu delegate's close.
        while let child = stack.last, stack.count > index + 1 {
            if let menu = child.probe.menu { child.probe.menuDidClose(menu) }
            end(child.probe)
        }
        let tracking = stack.remove(at: index)
        currentProbe?.setCurrent(true)
        let end = ProcessInfo.processInfo.systemUptime
        tracking.observers.forEach(CFRunLoopObserverInvalidate)
        let outermost = depth.withLock { $0 -= 1; return $0 == 0 }
        if outermost { lastInterval = tracking.start...max(tracking.start, end) }
        let summary = session.summary(at: end)
        let ms = Int((end - tracking.start) * 1000)
        logger.notice("origin=\(tracking.origin, privacy: .public) wasActive=\(tracking.wasActive, privacy: .public) sourceWasKey=\(tracking.sourceWasKey, privacy: .public) durationMs=\(ms, privacy: .public) \(summary, privacy: .public)")
        if outermost { NotificationCenter.default.post(name: didEnd, object: nil) }
    }
}
