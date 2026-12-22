import Foundation
import CoreGraphics

extension ZoneActivation {
    /// Unknown config values fall back to `both`, so Shift always works.
    init(config: String) { self = ZoneActivation(rawValue: config) ?? .both }
    var allowsRightClick: Bool { self != .shift }
    var allowsShift: Bool { self != .rightClick }
}

/// The drag-tap state machine. Pure and O(1) per event: the tap callback runs it under a lock.
/// Points are CG global coordinates (top-left origin), exactly as the mouse events carry them.
///
///     idle --leftDown--> pressed(gen)                     [worker: window under the point]
///     pressed --confirmDrag(gen)--> dragging              [worker saw a window move]
///     dragging --rightDown--> SWALLOW, toggle right-click mode (its rightUp is swallowed too)
///     dragging --Shift in the event flags--> Shift mode while held
///     dragging --reject(gen)--> idle                     [worker: the moving window cannot be placed]
///     any --leftUp--> idle (the leftUp always passes; the release of a confirmed drag is reported,
///                           even after a cancel, so a drag-out restore can still finish on mouse-up)
///     any --cancel--> idle
struct ZoneDragMachine {
    enum Phase: Equatable { case idle, pressed, dragging }

    struct Release: Equatable {
        var generation: UInt64
        var point: CGPoint
        var zonesMode: Bool
        var command: Bool
    }

    private(set) var phase: Phase = .idle
    private(set) var generation: UInt64 = 0
    private(set) var rightToggle = false
    private(set) var shift = false
    private(set) var command = false
    private(set) var point: CGPoint = .zero
    /// The right button's down was swallowed, so its up must be swallowed too (no orphan up for the app).
    private(set) var swallowRightUp = false
    /// The current press was confirmed as a window drag (survives cancel, cleared by reject and the next press).
    private(set) var confirmed = false
    /// A window can still snap while this release is current.
    private(set) var snapReleaseGeneration: UInt64?
    var activation: ZoneActivation = .both
    /// True while drags must be ignored (the zones editor is open).
    var ignoring = false {
        didSet { if ignoring { cancel(resetButtons: false) } }
    }

    var zonesMode: Bool {
        phase == .dragging && ((activation.allowsRightClick && rightToggle) || (activation.allowsShift && shift))
    }

    var awaitingRelease: Bool { snapReleaseGeneration == generation }

    init(generation: UInt64 = 0) { self.generation = generation }

    /// Returns the generation the worker must probe, or nil when the press is ignored.
    mutating func leftDown(at p: CGPoint, shift: Bool, command: Bool) -> UInt64? {
        generation &+= 1
        rightToggle = false
        confirmed = false
        snapReleaseGeneration = nil
        self.shift = shift
        self.command = command
        point = p
        guard !ignoring else { phase = .idle; return nil }
        phase = .pressed
        return generation
    }

    /// Returns true when the worker should look for a moving window.
    mutating func leftDragged(to p: CGPoint, shift: Bool, command: Bool) -> Bool {
        point = p
        self.shift = shift
        self.command = command
        return phase == .pressed
    }

    /// The leftUp itself always reaches the system. A confirmed drag reports its release.
    mutating func leftUp(at p: CGPoint, shift: Bool, command: Bool) -> Release? {
        point = p
        self.shift = shift
        self.command = command
        defer { phase = .idle; rightToggle = false; confirmed = false }
        guard confirmed else { return nil }
        let snap = zonesMode
        snapReleaseGeneration = snap ? generation : nil
        return Release(generation: generation, point: p, zonesMode: snap, command: command)
    }

    /// Returns true when the event must be swallowed during a confirmed window drag.
    mutating func rightDown(at point: CGPoint) -> Bool {
        guard phase == .dragging, activation.allowsRightClick else {
            // This down reaches the app, so its up must too. A pending flag here is stale: its up was lost
            // upstream (remappers, a Bluetooth drop, two mice) and would otherwise eat this click's up.
            swallowRightUp = false
            return false
        }
        self.point = point
        rightToggle.toggle()
        swallowRightUp = true
        return true
    }

    mutating func rightUp() -> Bool {
        defer { swallowRightUp = false }
        return swallowRightUp
    }

    /// A worker result for an older press never promotes a newer one.
    mutating func confirmDrag(generation gen: UInt64) -> Bool {
        guard isPending(generation: gen) else { return false }
        phase = .dragging
        confirmed = true
        return true
    }

    func isPending(generation gen: UInt64) -> Bool {
        phase == .pressed && generation == gen
    }

    func dragPoint(generation gen: UInt64) -> CGPoint? {
        phase == .dragging && generation == gen ? point : nil
    }

    /// Ends an unfinished probe (including tab adoption or AppKit validation), even if mouse-up was missed.
    mutating func endPending(generation gen: UInt64) -> Bool {
        guard isPending(generation: gen) else { return false }
        phase = .idle
        return true
    }

    mutating func endSnapRelease(generation gen: UInt64) {
        if snapReleaseGeneration == gen { snapReleaseGeneration = nil }
    }

    /// The confirmed window is ineligible: back to idle without a snap. A swallowed
    /// right down keeps its pending up, so the app still never sees an orphan up.
    mutating func reject(generation gen: UInt64) -> Bool {
        guard generation == gen, confirmed else { return false }
        phase = .idle
        rightToggle = false
        confirmed = false
        return true
    }

    /// Back to idle. `resetButtons` also forgets a pending swallowed rightUp (used after the tap was
    /// disabled, when that up may have been missed and would otherwise eat a later one).
    mutating func cancel(resetButtons: Bool) {
        phase = .idle
        rightToggle = false
        snapReleaseGeneration = nil
        if resetButtons { swallowRightUp = false }
    }
}

enum ZoneAXResolution<Window> {
    case missing, ineligible, resolved(Window)
}

enum ZoneAXLookup {
    enum Eligibility: Equatable {
        case missing, ineligible(String?), eligible
    }

    static let maximumTimeout: Float = 0.25

    static func messagingTimeout(until deadline: DispatchTime?, now: DispatchTime = .now()) -> Float? {
        guard let deadline else { return maximumTimeout }
        guard now < deadline else { return nil }
        let remaining = Float(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000_000
        return min(maximumTimeout, remaining)
    }

    static func window<Window>(matching key: ZoneRestore.WindowKey, in windows: [Window],
                               identity: (Window) -> ZoneRestore.WindowKey?) -> Window? {
        windows.first { identity($0) == key }
    }

    static func eligibility(role: String?, roleMayRecover: Bool,
                            subrole: () -> (name: String?, mayRecover: Bool)) -> Eligibility {
        guard role == "AXWindow" else {
            return role == nil && roleMayRecover ? .missing : .ineligible(role)
        }
        let (name, mayRecover) = subrole()
        // Sheets and system dialogs are never moved. App dialogs (AXDialog) are eligible.
        if name == "AXSystemDialog" || name == "AXSheet" || name == "AXUnknown" { return .ineligible(name) }
        return mayRecover ? .missing : .eligible
    }
}

enum ZoneDragTarget<AXDrag, AppKitDrag> {
    case accessibility(AXDrag)
    case appKit(AppKitDrag)
    case awaitingAX(ZoneDragCandidate.Window)

    init?(resolving resolution: ZoneAXResolution<AXDrag>, window: ZoneDragCandidate.Window,
          prepare: (AXDrag) -> AXDrag) {
        switch resolution {
        case .missing: self = .awaitingAX(window)
        case .ineligible: return nil
        case .resolved(let drag): self = .accessibility(prepare(drag))
        }
    }
}

/// Retry AX after a snap release, while the tap still recognizes its generation.
struct ZoneDeferredSnap {
    enum Step<Window> {
        case cancelled, expired, ineligible
        case retry(at: DispatchTime)
        case snap(Window)
    }

    private static let retryIntervalNS: UInt64 = 40_000_000
    static let settleDelay: DispatchTimeInterval = .nanoseconds(Int(retryIntervalNS))
    let generation: UInt64
    let releasedAt: DispatchTime
    let deadline: DispatchTime

    init(generation: UInt64, releasedAt: DispatchTime) {
        self.generation = generation
        self.releasedAt = releasedAt
        deadline = releasedAt + .milliseconds(500)
    }

    func step<Window>(isCurrent: (UInt64) -> Bool, now: () -> DispatchTime = { .now() },
                      resolve: () -> ZoneAXResolution<Window>) -> Step<Window> {
        guard isCurrent(generation) else { return .cancelled }
        let started = now()
        guard started < deadline else { return .expired }
        let result = resolve()
        guard isCurrent(generation) else { return .cancelled }
        guard now() < deadline else { return .expired }
        switch result {
        case .missing:
            // Count from release so AX latency doesn't push the final 480 ms attempt past the deadline.
            let elapsed = started.uptimeNanoseconds - releasedAt.uptimeNanoseconds
            let nextSlot = elapsed / Self.retryIntervalNS + 1
            let next = DispatchTime(uptimeNanoseconds: releasedAt.uptimeNanoseconds + nextSlot * Self.retryIntervalNS)
            return .retry(at: min(deadline, next))
        case .ineligible: return .ineligible
        case .resolved(let window): return .snap(window)
        }
    }
}

/// Window observations used by the worker while the tap is still in the pressed phase.
struct ZoneDragCandidate {
    struct Window {
        let key: ZoneRestore.WindowKey
        let frame: CGRect
    }

    static func windowIDArray(_ id: CGWindowID) -> CFArray {
        // Core Graphics reads the array slots as raw CGWindowIDs, so use no object callbacks.
        var value = UnsafeRawPointer(bitPattern: UInt(id))
        return CFArrayCreate(nil, &value, 1, nil)
    }

    private static let recheckInterval: TimeInterval = 0.04
    private static let cursorSlack: CGFloat = 20
    /// Tall enough for a tab bar under a toolbar (Safari, Finder, Terminal), not only Chromium's top strip.
    private static let tabBandHeight: CGFloat = 100

    let original: Window
    private let pressPoint: CGPoint
    private let throughOverlay: Bool
    private var movementStart: CGRect
    private var movementStartPoint: CGPoint
    private(set) var sawSizeChange = false
    private let initialTabWindowIDs: Set<CGWindowID>?
    private var lastPoint: CGPoint
    private var nextCheck: TimeInterval = 0
    private var previous: [CGWindowID: CGRect] = [:]

    init(original: Window, point: CGPoint, throughOverlay: Bool = false, initialTabWindowIDs: Set<CGWindowID>? = nil) {
        self.original = original
        self.pressPoint = point
        self.throughOverlay = throughOverlay
        self.movementStart = original.frame
        self.movementStartPoint = point
        self.initialTabWindowIDs = initialTabWindowIDs
        self.lastPoint = point
    }

    /// Estimate the tab strip without querying AX during a drag. Any app qualifies (Chrome, Brave, Edge, Arc,
    /// Vivaldi, Opera, Electron apps...): adoption itself only accepts a single new window of the same process
    /// that follows the pointer, so a press here that is not a tab drag just never adopts anything.
    static func mayDetachTab(at point: CGPoint, in frame: CGRect) -> Bool {
        tabBand(of: frame).contains(point)
    }

    /// The Dock's full-display, click-through surface (not the Dock bar itself, which is smaller).
    static func isDockDisplaySurface(owner: pid_t?, dockPID: pid_t?, frame: CGRect, displays: [CGRect]) -> Bool {
        guard let owner, owner == dockPID else { return false }
        return displays.contains { abs($0.minX - frame.minX) < 1 && abs($0.minY - frame.minY) < 1
            && abs($0.width - frame.width) < 1 && abs($0.height - frame.height) < 1 }
    }

    private static func tabBand(of frame: CGRect) -> CGRect {
        CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: min(tabBandHeight, frame.height))
    }

    mutating func originalMoved(to frame: CGRect, at point: CGPoint) -> Bool {
        let moved = ZoneWindowFit.isDragStart(from: movementStart, to: frame, press: pressPoint,
                                              pressFrame: original.frame, cursor: point, pointerStart: movementStartPoint)
        if ZoneWindowFit.sizeChanged(from: movementStart, to: frame) {
            sawSizeChange = true
            // Compare later movement to the latest size, while letting small same-size moves accumulate.
            movementStart = frame
            movementStartPoint = point
            return moved
        }
        return moved && (!throughOverlay || Self.followsPointer(windowX: frame.minX - movementStart.minX,
                                                                windowY: frame.minY - movementStart.minY,
                                                                pointerX: point.x - movementStartPoint.x,
                                                                pointerY: point.y - movementStartPoint.y))
    }

    /// Take at most one full window-list sample every 40 ms, and only on cursor movement.
    func shouldRecheck(at point: CGPoint, time: TimeInterval) -> Bool {
        initialTabWindowIDs != nil && time >= nextCheck && hypot(point.x - lastPoint.x, point.y - lastPoint.y) >= 3
    }

    /// Adopt only a unique new window whose tab band follows the cursor at a stable size.
    mutating func recheck(windows: [Window], at point: CGPoint, time: TimeInterval) -> Window? {
        guard let initialTabWindowIDs else { return nil }
        let dx = point.x - lastPoint.x
        let dy = point.y - lastPoint.y
        let tolerance = min(Self.cursorSlack, max(4, hypot(dx, dy) / 2))
        lastPoint = point
        nextCheck = time + Self.recheckInterval
        var observed: [CGWindowID: CGRect] = [:]
        var matches: [Window] = []
        for window in windows {
            let id = window.key.windowID
            let frame = window.frame
            guard window.key.pid == original.key.pid, id != original.key.windowID, !initialTabWindowIDs.contains(id),
                  Self.tabBand(of: frame).insetBy(dx: -Self.cursorSlack, dy: -Self.cursorSlack).contains(point)
            else { continue }
            observed[id] = frame
            guard let before = previous[id], ZoneWindowFit.isMove(from: before, to: frame) else { continue }
            let moveX = frame.minX - before.minX
            let moveY = frame.minY - before.minY
            let follows = throughOverlay
                ? Self.followsPointer(windowX: moveX, windowY: moveY, pointerX: dx, pointerY: dy)
                : moveX * dx + moveY * dy > 0 && hypot(moveX - dx, moveY - dy) <= tolerance
            if follows {
                matches.append(window)
            }
        }
        previous = observed
        return matches.count == 1 ? matches.first : nil
    }

    private static func followsPointer(windowX: CGFloat, windowY: CGFloat, pointerX: CGFloat, pointerY: CGFloat) -> Bool {
        let distance = hypot(pointerX, pointerY)
        let dot = windowX * pointerX + windowY * pointerY
        // Bound the angle between the two movements to 45 degrees, even within the 8 pt slack.
        let cross = windowX * pointerY - windowY * pointerX
        return distance >= 3 && dot > 0 && abs(cross) <= dot
            && hypot(windowX - pointerX, windowY - pointerY) <= max(8, 0.25 * distance)
    }
}

/// ⌘ span anchor: the zone chosen when ⌘ went down (or the first chosen afterwards), cleared when ⌘ is
/// released or the pointer moves to another screen.
struct ZoneSpanAnchor {
    private(set) var anchor: UUID?
    private var screen: Int?

    mutating func update(command: Bool, screen: Int?, single: UUID?) -> UUID? {
        if !command || screen != self.screen { anchor = nil }
        self.screen = screen
        if command, anchor == nil { anchor = single }
        return anchor
    }

    mutating func reset() { anchor = nil; screen = nil }
}

enum ZoneWindowFit {
    private static let titleBandHeight: CGFloat = 40
    private static let restoredTitleBandHeight: CGFloat = 60
    private static let resizeEdge: CGFloat = 6

    /// An app may clamp a resize to the source display, so repeat it after moving. Each call may block.
    static func resizeAndPlace(_ target: CGRect, canPlace: () -> Bool, setSize: (CGSize) -> Bool,
                               setPosition: (CGPoint) -> Void) -> Bool? {
        guard canPlace() else { return nil }
        let sized = setSize(target.size)
        guard canPlace() else { return nil }
        setPosition(target.origin)
        guard canPlace() else { return nil }
        _ = setSize(target.size)
        return sized
    }

    /// A drag counts as a window MOVE when the origin moved at least 3 pt and the size did not change
    /// (a size change is a resize, including left/top-edge resizes that also move the origin).
    static func isMove(from start: CGRect, to now: CGRect) -> Bool {
        originMoved(from: start, to: now) && !sizeChanged(from: start, to: now)
    }

    static func sizeChanged(from start: CGRect, to now: CGRect) -> Bool {
        abs(now.width - start.width) >= 1 || abs(now.height - start.height) >= 1
    }

    /// macOS can restore a tiled window to its former size as its title bar moves with the pointer.
    static func isDragStart(from start: CGRect, to now: CGRect, press: CGPoint, pressFrame: CGRect,
                            cursor: CGPoint, pointerStart: CGPoint? = nil) -> Bool {
        guard sizeChanged(from: start, to: now) else { return originMoved(from: start, to: now) }
        let fromLeft = press.x - pressFrame.minX
        let fromRight = pressFrame.maxX - press.x
        let fromTop = press.y - pressFrame.minY
        let fromBottom = pressFrame.maxY - press.y
        guard pressFrame.contains(press), fromTop >= resizeEdge, fromTop < titleBandHeight,
              fromLeft >= resizeEdge, fromRight >= resizeEdge, fromBottom >= resizeEdge,
              now.contains(cursor), cursor.y - now.minY < restoredTitleBandHeight else { return false }

        let pointerStart = pointerStart ?? press
        guard hypot(cursor.x - pointerStart.x, cursor.y - pointerStart.y) >= 3 else { return false }

        // A fixed edge only indicates a resize when the press was near the opposite, moving edge.
        func grabbedHandle(from old: (min: CGFloat, max: CGFloat), to new: (min: CGFloat, max: CGFloat),
                           pressFromMin: CGFloat, pressFromMax: CGFloat) -> Bool? {
            guard abs((new.max - new.min) - (old.max - old.min)) >= 1 else { return nil }
            let fixedMin = abs(old.min - new.min) <= 1
            let fixedMax = abs(old.max - new.max) <= 1
            guard fixedMin || fixedMax else { return nil }
            return (fixedMin && pressFromMax <= 10) || (fixedMax && pressFromMin <= 10)
        }
        let horizontal = grabbedHandle(from: (start.minX, start.maxX), to: (now.minX, now.maxX),
                                       pressFromMin: fromLeft, pressFromMax: fromRight)
        let vertical = grabbedHandle(from: (start.minY, start.maxY), to: (now.minY, now.maxY),
                                     pressFromMin: fromTop, pressFromMax: fromBottom)
        // When both axes have a fixed edge, the handle is the corner at their moving edges.
        let grabbedResizeHandle = (horizontal != nil || vertical != nil) && (horizontal ?? true) && (vertical ?? true)
        return !grabbedResizeHandle
    }

    private static func originMoved(from start: CGRect, to now: CGRect) -> Bool {
        hypot(now.minX - start.minX, now.minY - start.minY) >= 3
    }

    /// Where a window of `size` goes when it cannot take the zone's size exactly: at the zone's minimum
    /// corner (top-left in AX space) when it is bigger than the zone (app minimum size), centred in the
    /// zone when `centered` and it fits (not resizable), then kept inside `usable` as far as it fits.
    static func place(size: CGSize, in target: CGRect, usable: CGRect, centered: Bool) -> CGRect {
        func axis(_ length: CGFloat, _ zoneMin: CGFloat, _ zoneLength: CGFloat, _ lo: CGFloat, _ hi: CGFloat) -> CGFloat {
            let start = centered && length <= zoneLength ? zoneMin + (zoneLength - length) / 2 : zoneMin
            // Too big for the usable area: keep its leading edge visible.
            return length >= hi - lo ? lo : min(max(start, lo), hi - length)
        }
        return CGRect(x: axis(size.width, target.minX, target.width, usable.minX, usable.maxX),
                      y: axis(size.height, target.minY, target.height, usable.minY, usable.maxY),
                      width: size.width, height: size.height)
    }

    /// True when the app took the requested frame, allowing its own rounding (terminal cells and the like).
    static func matches(_ actual: CGRect, _ wanted: CGRect, tolerance: CGFloat = 2) -> Bool {
        abs(actual.minX - wanted.minX) <= tolerance && abs(actual.minY - wanted.minY) <= tolerance
            && abs(actual.width - wanted.width) <= tolerance && abs(actual.height - wanted.height) <= tolerance
    }
}

extension ZoneWindowFit {
    /// Drops in the menu bar, Cala's bar strip or the Dock land on the nearest zone: the picking point is clamped
    /// into the usable area (half-open on the far edges, like zone hit-testing).
    static func clampPoint(_ p: CGPoint, into usable: CGRect) -> CGPoint {
        guard usable.width > 0, usable.height > 0 else { return p }
        return CGPoint(x: min(max(p.x, usable.minX), usable.maxX - 0.5),
                       y: min(max(p.y, usable.minY), usable.maxY - 0.5))
    }
}
