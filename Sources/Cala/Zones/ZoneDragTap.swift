import AppKit
import ApplicationServices
import os

/// Active mouse-only event tap for the zones drag gestures, on its own thread and run loop so main-thread
/// stalls can never delay system mouse input.
///
/// Callback rules (an active tap sits in the path of every click on the Mac):
/// - O(1): it runs `ZoneDragMachine` under an unfair lock and hands work off with `async`. No AX, no
///   CGWindowList, no logging, no file I/O.
/// - Only a right click during a confirmed window drag (and its matching up) is swallowed.
///   Every other event is returned unmodified; unknown types pass through.
/// - Disabled by timeout or user input: re-enabled only on console and the gesture is cancelled, so a missed
///   leftMouseUp can never leave zones mode stuck.
final class ZoneDragTap: @unchecked Sendable {
    struct Snapshot {
        var generation: UInt64
        var zonesMode: Bool
        var awaitingRelease: Bool
        var point: CGPoint
        var command: Bool
    }

    struct Display {
        let key: String
        let frame: CGRect
        let zonesOn: Bool
    }

    enum ProbeStatus: String {
        case noCandidate = "no candidate"
        case notMoved = "not moved"
        case sizeOnly = "size-only change"
        case validating = "waiting for AppKit validation"
    }

    struct Activity {
        var leftDowns: UInt64 = 0
        var receivedOtherMouseEvents = false
        var disabledByTimeout: UInt64 = 0
        var disabledByUserInput: UInt64 = 0
    }

    private struct Displays {
        let cgFrames: [CGRect]
        let values: [Display]

        func under(_ point: CGPoint) -> Display? {
            ZoneDisplayPolicy.displayIndex(atCG: point, cgFrames: cgFrames).map { values[$0] }
        }
    }

    private struct State {
        var machine = ZoneDragMachine()
        var displays = Displays(cgFrames: [], values: [])
        var probeStatus = ProbeStatus.noCandidate
        var probeSelection: String?
        var checkPending = false
        var syncPending = false
        var activity = Activity()
        /// The installed port, read by the callback to re-enable itself.
        var port: CFMachPort?
        var firstGeneration: UInt64 = 0
    }

    private final class CallbackContext: @unchecked Sendable {
        unowned let tap: ZoneDragTap
        let installation: UInt64

        init(tap: ZoneDragTap, installation: UInt64) {
            self.tap = tap
            self.installation = installation
        }
    }

    private final class LoopBox: @unchecked Sendable { var loop: CFRunLoop? }

    /// Mouse buttons only: left down/up/dragged, right down/up (0x5E). No keyboard events.
    static let mask: CGEventMask = [CGEventType.leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp]
        .reduce(0) { $0 | (1 << $1.rawValue) }
    private static let pendingLimit: TimeInterval = 3

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    // Set before install, read on the tap thread. Each must only dispatch.
    private let onPress: (UInt64, CGPoint, CGWindowID, CGWindowID) -> Void
    private let onMoveCheck: (UInt64) -> Void
    private let onSync: () -> Void
    private let onRelease: (ZoneDragMachine.Release) -> Void
    private let onPendingEnd: (UInt64) -> Void

    // Only touched on the main thread.
    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    private var runLoop: CFRunLoop?
    private var finished: DispatchSemaphore?

    init(onPress: @escaping (UInt64, CGPoint, CGWindowID, CGWindowID) -> Void, onMoveCheck: @escaping (UInt64) -> Void,
         onSync: @escaping () -> Void, onRelease: @escaping (ZoneDragMachine.Release) -> Void,
         onPendingEnd: @escaping (UInt64) -> Void) {
        self.onPress = onPress
        self.onMoveCheck = onMoveCheck
        self.onSync = onSync
        self.onRelease = onRelease
        self.onPendingEnd = onPendingEnd
    }

    var isInstalled: Bool { port != nil }

    /// AppKit can track Cala's own window drags in a nested event-tracking run loop.
    static func performOnMainDuringDrag(_ block: @escaping () -> Void) {
        let loop = CFRunLoopGetMain()
        let modes = [RunLoop.Mode.common.rawValue, RunLoop.Mode.eventTracking.rawValue] as CFArray
        CFRunLoopPerformBlock(loop, modes, block)
        CFRunLoopWakeUp(loop)
    }

    // MARK: Main thread

    /// Creates the tap and its thread. Returns false when the system refuses an active tap (no Accessibility).
    func install() -> Bool {
        precondition(Thread.isMainThread)
        guard SessionActivity.shared.isOnConsole else { return false }
        guard port == nil else { return true }
        let machine = state.withLockUnchecked { Self.fresh(from: $0.machine) }
        let context = CallbackContext(tap: self, installation: machine.generation)
        let refcon = Unmanaged.passUnretained(context).toOpaque()
        guard let port = CGEvent.tapCreate(tap: SessionEventTap.location, place: .headInsertEventTap, options: .defaultTap,
                                           eventsOfInterest: Self.mask, callback: Self.zoneTapCallback, userInfo: refcon)
        else { return false }
        guard let source = CFMachPortCreateRunLoopSource(nil, port, 0) else {
            CFMachPortInvalidate(port)
            return false
        }
        state.withLockUnchecked {
            $0 = State(machine: machine, displays: $0.displays, port: port, firstGeneration: machine.generation)
        }
        let ready = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let box = LoopBox()
        // The thread owns the callback context until the run loop exits.
        let thread = Thread { [self] in
            let loop = CFRunLoopGetCurrent()
            box.loop = loop
            CFRunLoopAddSource(loop, source, .commonModes)
            state.withLockUnchecked { state in
                if state.port === port, SessionActivity.shared.isOnConsole {
                    CGEvent.tapEnable(tap: port, enable: true)
                }
            }
            ready.signal()
            // Returns once uninstall() stops it (or the invalidated port leaves it without sources).
            CFRunLoopRun()
            withExtendedLifetime(context) {}
            withExtendedLifetime(self) {}
            finished.signal()
        }
        thread.name = "Cala.zones.tap"
        thread.qualityOfService = .userInteractive
        thread.start()
        guard ready.wait(timeout: .now() + 2) == .success, let loop = box.loop else {
            // The thread never started: tear the port down; its run loop then has no source and returns at once.
            state.withLockUnchecked { $0.port = nil }
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
            return false
        }
        self.port = port
        self.source = source
        self.runLoop = loop
        self.finished = finished
        return true
    }

    /// Disables and invalidates the tap, stops its run loop and waits (briefly) for the thread to exit.
    func uninstall() {
        precondition(Thread.isMainThread)
        guard let port else { return }
        state.withLockUnchecked { $0 = State(machine: Self.fresh(from: $0.machine), port: nil) }
        CGEvent.tapEnable(tap: port, enable: false)
        if let runLoop, let source { CFRunLoopRemoveSource(runLoop, source, .commonModes) }
        CFMachPortInvalidate(port)
        if let runLoop {
            CFRunLoopStop(runLoop)
            CFRunLoopWakeUp(runLoop)
        }
        if finished?.wait(timeout: .now() + 1) == .timedOut { log("zones: tap thread did not stop within 1 s") }
        self.port = nil
        self.source = nil
        self.runLoop = nil
        self.finished = nil
    }

    func takeHealthSample(resetInterval: Bool = true)
        -> (valid: Bool, enabled: Bool, leftDowns: ZoneTapHealth.LeftDownCounts, activity: Activity)
    {
        // Read the system counter first, immediately before the locked callback count. This order
        // favors seeing a racing callback; the policy looks for misses across multiple samples.
        let system = CGEventSource.counterForEventType(.combinedSessionState, eventType: .leftMouseDown)
        let activity = state.withLockUnchecked { state in
            let activity = state.activity
            if resetInterval { state.activity = Activity(leftDowns: activity.leftDowns) }
            return activity
        }
        let valid = port.map(CFMachPortIsValid) ?? false
        let enabled = valid && port.map { CGEvent.tapIsEnabled(tap: $0) } == true
        return (valid, enabled, .init(system: system, seen: activity.leftDowns), activity)
    }

    enum EnableResult { case ok, reenabled, broken }

    /// Re-enables a tap the system disabled (cancelling the gesture: the caller must hide the overlay);
    /// `broken` when it is gone for good (invalid port, permission revoked).
    func ensureEnabled() -> EnableResult {
        guard SessionActivity.shared.isOnConsole, let port, CFMachPortIsValid(port) else { return .broken }
        guard !CGEvent.tapIsEnabled(tap: port) else { return .ok }
        state.withLockUnchecked { state in
            state.machine.cancel(resetButtons: true)
            state.checkPending = false
        }
        CGEvent.tapEnable(tap: port, enable: true)
        return CGEvent.tapIsEnabled(tap: port) ? .reenabled : .broken
    }

    // MARK: Any thread

    func setDisplays(_ displays: [Display], primaryHeight: CGFloat) {
        let cgFrames = displays.map { ZoneGeometry.axRect(fromAppKit: $0.frame, primaryHeight: primaryHeight) }
        var snapshot = Displays(cgFrames: cgFrames, values: displays)
        state.withLockUnchecked { swap(&$0.displays, &snapshot) }
        withExtendedLifetime(snapshot) {} // Release the previous snapshot outside the lock.
    }

    func setActivation(_ activation: ZoneActivation) {
        state.withLockUnchecked { $0.machine.activation = activation }
    }

    func setIgnoring(_ ignoring: Bool) {
        state.withLockUnchecked { $0.machine.ignoring = ignoring }
    }

    func cancel(resetButtons: Bool) {
        state.withLockUnchecked { $0.machine.cancel(resetButtons: resetButtons) }
    }

    var activeDrag: ZoneTapHealth.ActiveDrag? {
        state.withLockUnchecked { s in
            s.machine.dragPoint(generation: s.machine.generation).map { .init(generation: s.machine.generation, point: $0) }
        }
    }

    func cancelDrag(generation: UInt64) -> Bool {
        state.withLockUnchecked { s in
            guard s.machine.phase == .dragging, s.machine.generation == generation else { return false }
            s.machine.cancel(resetButtons: false)
            return true
        }
    }

    /// Promotes the press to a window drag if it is still the current one. Called by the worker.
    func confirmDrag(generation: UInt64) -> Bool {
        let result = state.withLockUnchecked { s -> (sync: Bool, selection: String?)? in
            guard s.machine.confirmDrag(generation: generation) else { return nil }
            // Shift may already be held: let main show the overlay without waiting for the next event.
            let sync = !s.syncPending
            s.syncPending = true
            let selection = s.probeSelection
            s.probeSelection = nil
            return (sync, selection)
        }
        guard let result else { return false }
        if result.sync { onSync() }
        if let selection = result.selection { log("zones: drag confirmed (\(selection))") }
        return true
    }

    /// The confirmed window is ineligible: drop the drag and let main hide any overlay.
    func rejectDrag(generation: UInt64) {
        let sync = state.withLockUnchecked { s -> Bool in
            guard s.machine.reject(generation: generation), !s.syncPending else { return false }
            s.syncPending = true
            return true
        }
        if sync { onSync() }
    }

    /// Worker side of the coalesced move check: clears the pending flag and says whether the press is still current.
    func beginMoveCheck(generation: UInt64) -> (current: Bool, point: CGPoint) {
        state.withLockUnchecked { s in
            guard s.machine.isPending(generation: generation) else { return (false, s.machine.point) }
            s.checkPending = false
            return (true, s.machine.point)
        }
    }

    func noteProbe(_ status: ProbeStatus, generation: UInt64, selection: String? = nil) {
        state.withLockUnchecked { s in
            guard s.machine.isPending(generation: generation) else { return }
            s.probeStatus = status
            if let selection { s.probeSelection = selection }
        }
    }

    func endPending(generation: UInt64, timedOut: Bool = false) {
        let probe = state.withLockUnchecked { s -> (status: ProbeStatus, selection: String?)? in
            guard s.machine.endPending(generation: generation) else { return nil }
            s.checkPending = false
            let selection = s.probeSelection
            s.probeSelection = nil
            return (s.probeStatus, selection)
        }
        guard let probe else { return }
        if timedOut {
            let selection = probe.selection.map { "; \($0)" } ?? ""
            log("zones: window probe timed out before drag confirmation (\(probe.status.rawValue)\(selection))")
        }
        onPendingEnd(generation)
    }

    func isDragging(generation: UInt64) -> Bool {
        dragPoint(generation: generation) != nil
    }

    func dragPoint(generation: UInt64) -> CGPoint? {
        state.withLockUnchecked { $0.machine.dragPoint(generation: generation) }
    }

    func isCurrentGeneration(_ generation: UInt64) -> Bool {
        state.withLockUnchecked { $0.port != nil && $0.machine.generation == generation }
    }

    func isInZonesMode(generation: UInt64) -> Bool {
        state.withLockUnchecked { $0.machine.generation == generation && $0.machine.zonesMode }
    }

    func isCurrentSnapRelease(generation: UInt64) -> Bool {
        state.withLockUnchecked { $0.machine.snapReleaseGeneration == generation }
    }

    func endSnapRelease(generation: UInt64) {
        state.withLockUnchecked { $0.machine.endSnapRelease(generation: generation) }
    }

    func isFromCurrentInstallation(_ generation: UInt64) -> Bool {
        state.withLockUnchecked { $0.port != nil && generation > $0.firstGeneration }
    }

    /// Main side of the coalesced overlay update.
    func takeSnapshot() -> Snapshot {
        state.withLockUnchecked { s in
            s.syncPending = false
            return Snapshot(generation: s.machine.generation, zonesMode: s.machine.zonesMode,
                            awaitingRelease: s.machine.awaitingRelease,
                            point: s.machine.point, command: s.machine.command)
        }
    }

    // MARK: Tap thread

    private static let zoneTapCallback: CGEventTapCallBack = { _, type, event, refcon in
        guard let refcon else { return Unmanaged.passUnretained(event) }
        let context = Unmanaged<CallbackContext>.fromOpaque(refcon).takeUnretainedValue()
        return context.tap.handle(type, event, installation: context.installation)
    }

    private func handle(_ type: CGEventType, _ event: CGEvent, installation: UInt64) -> Unmanaged<CGEvent>? {
        guard SessionActivity.shared.isOnConsole else { return Unmanaged.passUnretained(event) }
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            guard ZoneTapHealth.action(for: type) == .reEnable else { return Unmanaged.passUnretained(event) }
            let sync = state.withLockUnchecked { s in
                guard s.firstGeneration == installation, let port = s.port,
                      SessionActivity.shared.isOnConsole else { return false }
                if type == .tapDisabledByTimeout { s.activity.disabledByTimeout &+= 1 }
                else { s.activity.disabledByUserInput &+= 1 }
                s.machine.cancel(resetButtons: true)
                s.checkPending = false
                CGEvent.tapEnable(tap: port, enable: true)
                let sync = !s.syncPending
                s.syncPending = true
                return sync
            }
            if sync { onSync() }
        case .leftMouseDown:
            let flags = event.flags, p = event.location
            let (gen, sync) = state.withLockUnchecked { s -> (UInt64?, Bool) in
                guard s.firstGeneration == installation, s.port != nil else { return (nil, false) }
                s.activity.leftDowns &+= 1
                s.checkPending = false
                s.probeStatus = .noCandidate
                s.probeSelection = nil
                let sync = s.machine.zonesMode && !s.syncPending
                if sync { s.syncPending = true }
                let gen = s.machine.leftDown(at: p, shift: flags.contains(.maskShift), command: flags.contains(.maskCommand))
                return (gen, sync)
            }
            if sync { onSync() }
            if let gen {
                let receiver = event.getIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent)
                let pointed = event.getIntegerValueField(.mouseEventWindowUnderMousePointer)
                onPress(gen, p, CGWindowID(exactly: receiver) ?? 0, CGWindowID(exactly: pointed) ?? 0)
                // Expire an unfinished probe even when the worker or AppKit is still busy or mouse-up is lost.
                DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + Self.pendingLimit) { [weak self] in
                    self?.endPending(generation: gen, timedOut: true)
                }
            }
        case .leftMouseDragged:
            let flags = event.flags, p = event.location
            let (check, sync, gen) = state.withLockUnchecked { s -> (Bool, Bool, UInt64) in
                guard s.firstGeneration == installation, s.port != nil else { return (false, false, s.machine.generation) }
                s.activity.receivedOtherMouseEvents = true
                let wasMode = s.machine.zonesMode
                var check = s.machine.leftDragged(to: p, shift: flags.contains(.maskShift),
                                                  command: flags.contains(.maskCommand))
                if check { check = !s.checkPending; s.checkPending = true }
                let sync = (s.machine.zonesMode || wasMode) && !s.syncPending
                if sync { s.syncPending = true }
                return (check, sync, s.machine.generation)
            }
            if check { onMoveCheck(gen) }
            if sync { onSync() }
        case .leftMouseUp:
            let flags = event.flags, p = event.location
            let result = state.withLockUnchecked { s -> (UInt64, ZoneDragMachine.Release?)? in
                guard s.firstGeneration == installation, s.port != nil else { return nil }
                s.activity.receivedOtherMouseEvents = true
                s.checkPending = false
                s.probeSelection = nil
                let release = s.machine.leftUp(at: p, shift: flags.contains(.maskShift), command: flags.contains(.maskCommand))
                return (s.machine.generation, release)
            }
            guard let (generation, release) = result else { break }
            if let release { onRelease(release) }
            else { onPendingEnd(generation) }
        case .rightMouseDown:
            let point = event.location
            let click = state.withLockUnchecked { s -> (display: Display?, rightToggle: Bool, zonesMode: Bool, sync: Bool)? in
                guard s.firstGeneration == installation, s.port != nil else { return nil }
                s.activity.receivedOtherMouseEvents = true
                guard s.machine.rightDown(at: point) else { return nil }
                let display = s.displays.under(point)
                let sync = !s.syncPending
                s.syncPending = true
                return (display, s.machine.rightToggle, s.machine.zonesMode, sync)
            }
            if let click {
                if click.sync { onSync() }
                DispatchQueue.global(qos: .utility).async {
                    let key = click.display?.key ?? "none"
                    let displayState = click.display?.zonesOn == true ? "on" : "off"
                    let toggleState = click.rightToggle ? "on" : "off"
                    let modeState = click.zonesMode ? "on" : "off"
                    log("zones: right-click display \(key) (zones \(displayState)), toggle \(toggleState), mode \(modeState)")
                }
                return nil
            }
        case .rightMouseUp:
            if state.withLockUnchecked({ s in
                guard s.firstGeneration == installation, s.port != nil else { return false }
                s.activity.receivedOtherMouseEvents = true
                return s.machine.rightUp()
            }) { return nil }
        default:
            break
        }
        return Unmanaged.passUnretained(event)
    }

    /// A fresh state that keeps the configuration (activation, editor gate).
    private static func fresh(from old: ZoneDragMachine) -> ZoneDragMachine {
        var machine = ZoneDragMachine(generation: old.generation &+ 1)
        machine.activation = old.activation
        machine.ignoring = old.ignoring
        return machine
    }
}
