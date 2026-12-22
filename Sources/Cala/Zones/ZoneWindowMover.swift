import AppKit
import ApplicationServices

/// The zones worker: every CGWindowList and AX call of the drag pipeline runs here, on one serial queue,
/// never on the tap thread and never on main. AppKit window operations run on main; drag state lives on `queue`.
/// Frames are AX/CG global coordinates (top-left origin of the primary screen, y down).
final class ZoneWindowMover: @unchecked Sendable {
    private struct Drag {
        var key: ZoneRestore.WindowKey
        var window: AXUIElement
        var app: AXUIElement
        var resizable: Bool
        /// The frame to restore later: the frame at drag start, or the restored size when it was dragged out of a zone.
        var original: CGRect
        var restoredSize: CGSize?
    }

    private struct AppKitDrag {
        var key: ZoneRestore.WindowKey
        var original: CGRect
        var restoredSize: CGSize?
    }

    private typealias Target = ZoneDragTarget<Drag, AppKitDrag>

    /// Apps whose windows are never zones targets (system UI, Stage Manager, security prompts).
    private static let deniedBundles: Set<String> = [
        "com.apple.dock", "com.apple.SystemUIServer", "com.apple.controlcenter", "com.apple.notificationcenterui",
        "com.apple.loginwindow", "com.apple.SecurityAgent", "com.apple.CoreServicesUIAgent", "com.apple.Spotlight",
        "com.apple.WindowManager", "com.apple.screencaptureui",
    ]

    private let queue = DispatchQueue(label: "Cala.zones.worker", qos: .userInteractive)
    private let cancellation = ModuleCancellation()
    private let ownPID = getpid()
    private weak var tap: ZoneDragTap?
    private var candidate: (generation: UInt64, probe: ZoneDragCandidate)?
    private var drags: [UInt64: Target] = [:]
    private var records = ZoneRestore.Records()

    func attach(_ tap: ZoneDragTap) { self.tap = tap }

    /// Stops all queued work; the stored state is dropped on the queue.
    func stop() {
        cancellation.cancel()
        queue.async { [self] in
            candidate = nil
            drags.removeAll()
            records = ZoneRestore.Records()
        }
    }

    // MARK: Requests (any thread)

    private func installationIsActive(_ generation: UInt64) -> Bool {
        !cancellation.isCancelled && SessionActivity.shared.isOnConsole && tap?.isFromCurrentInstallation(generation) == true
    }

    private func gestureIsCurrent(_ generation: UInt64) -> Bool {
        installationIsActive(generation) && tap?.isCurrentGeneration(generation) == true
    }

    private func snapReleaseIsCurrent(_ generation: UInt64) -> Bool {
        installationIsActive(generation) && tap?.isCurrentSnapRelease(generation: generation) == true
    }

    func press(generation: UInt64, at point: CGPoint, receiverID: CGWindowID, pointedID: CGWindowID) {
        queue.async { [self] in
            guard installationIsActive(generation) else { return }
            candidate = nil
            let windows = Self.onScreenWindows()
            let window: ZoneDragCandidate.Window
            let throughOverlay: Bool
            let hit = Self.windowUnder(point, in: windows, receiverID: receiverID, pointedID: pointedID)
            switch hit {
            case .window(let hit, let field, let overlay):
                window = hit
                throughOverlay = overlay != nil
                let source = field.map { "event field \($0)" }
                    ?? "window list (event fields 92=\(receiverID), 91=\(pointedID))"
                let through = overlay.map { "; through overlay \($0.ownerName ?? "unknown owner") layer \($0.layer)" } ?? ""
                tap?.noteProbe(.notMoved, generation: generation,
                               selection: "candidate \(hit.key.windowID) from \(source)\(through)")
            case .blocked(let blocker, let field):
                let owner = blocker.ownerName ?? "unknown owner"
                let layer = blocker.layer.map(String.init) ?? "unknown"
                let source = field.map { "event field \($0)" } ?? "window list"
                tap?.noteProbe(.noCandidate, generation: generation,
                               selection: "blocked by \(owner), layer \(layer), bounds \(blocker.bounds) from \(source)")
                return
            case .empty:
                return
            }
            var initialTabWindowIDs: Set<CGWindowID>?
            if window.key.pid != ownPID,
               ZoneDragCandidate.mayDetachTab(at: point, in: window.frame) {
                initialTabWindowIDs = Set(windows.compactMap { $0.pid == window.key.pid ? $0.id : nil })
            }
            candidate = (generation, ZoneDragCandidate(original: window, point: point,
                                                       throughOverlay: throughOverlay,
                                                       initialTabWindowIDs: initialTabWindowIDs))
        }
    }

    func discardProbe(generation: UInt64) {
        queue.async { [self] in
            if candidate?.generation == generation { candidate = nil }
        }
    }

    func checkMove(generation: UInt64) {
        queue.async { [self] in
            guard installationIsActive(generation), let tap else { return }
            let (current, point) = tap.beginMoveCheck(generation: generation)
            guard current, var c = candidate, c.generation == generation else { return }
            let window = c.probe.original
            let now = Self.bounds(of: window.key.windowID)
            let detached: ZoneDragCandidate.Window?
            let hadSizeChange = c.probe.sawSizeChange
            if let now, c.probe.originalMoved(to: now, at: point) {
                if window.key.pid == ownPID {
                    tap.noteProbe(.validating, generation: generation)
                    candidate = nil
                    confirmAppKitDrag(window, generation: generation, current: now, cursorX: point.x, tap: tap)
                    return
                }
                detached = nil
            } else {
                if c.probe.sawSizeChange, !hadSizeChange { tap.noteProbe(.sizeOnly, generation: generation) }
                candidate = c
                let time = ProcessInfo.processInfo.systemUptime
                guard c.probe.shouldRecheck(at: point, time: time) else { return }
                let windows = Self.onScreenWindows().compactMap { info -> ZoneDragCandidate.Window? in
                    info.pid == window.key.pid && info.alpha != 0 ? info.normalWindow : nil
                }
                detached = c.probe.recheck(windows: windows, at: point, time: time)
                candidate = c
                guard detached != nil else { return }
            }
            // Confirm external drags on the CG move, before any AX call: until the tap knows about the drag, a
            // right-click would reach the app (a context menu mid-drag).
            candidate = nil
            guard tap.confirmDrag(generation: generation) else { return }
            drags = drags.filter { $0.key + 8 > generation }
            if let detached {
                // Chromium can publish the AX window only after the tab has finished detaching.
                drags[generation] = .awaitingAX(detached)
                return
            }
            let resolution = resolve(window, reportMissing: true) { gestureIsCurrent(generation) }
            guard gestureIsCurrent(generation) else { return }
            guard let target = Target(resolving: resolution, window: window, prepare: { drag in
                restoreIfSnapped(drag, start: window.frame, generation: generation, tap: tap)
            }) else {
                tap.rejectDrag(generation: generation)
                return
            }
            drags[generation] = target
        }
    }

    /// After the mouse-up of a confirmed drag: snap into `target` (zones mode) or finish a restore.
    func finish(generation: UInt64, releasedAt: DispatchTime, cursorX: CGFloat, target: CGRect?, usable: CGRect?) {
        queue.async { [self] in
            guard installationIsActive(generation) else { return }
            guard let moving = drags.removeValue(forKey: generation) else {
                tap?.endSnapRelease(generation: generation)
                return
            }
            if let target, let usable {
                let firstWork: DispatchTime
                if case .awaitingAX = moving {
                    firstWork = releasedAt
                } else {
                    // Let the app and the window server finish their own drag before placing the window.
                    firstWork = releasedAt + ZoneDeferredSnap.settleDelay
                }
                queue.asyncAfter(deadline: firstWork) { [self] in
                    guard installationIsActive(generation) else { return }
                    switch moving {
                    case .accessibility(let drag):
                        defer { tap?.endSnapRelease(generation: generation) }
                        snap(drag, into: target, usable: usable) { snapReleaseIsCurrent(generation) }
                    case .appKit(let drag):
                        DispatchQueue.main.async { [self] in
                            defer { tap?.endSnapRelease(generation: generation) }
                            guard snapReleaseIsCurrent(generation) else { return }
                            snapAppKit(drag, into: target, usable: usable)
                        }
                    case .awaitingAX(let window):
                        let lookup = ZoneDeferredSnap(generation: generation, releasedAt: releasedAt)
                        snapWhenAXAvailable(window, lookup: lookup, into: target, usable: usable)
                    }
                }
            } else {
                tap?.endSnapRelease(generation: generation)
                switch moving {
                case .accessibility(let drag):
                    if let size = drag.restoredSize {
                        finishRestore(drag, size: size, cursorX: cursorX) { gestureIsCurrent(generation) }
                    }
                case .appKit(let drag):
                    if let size = drag.restoredSize {
                        DispatchQueue.main.async { [self] in
                            guard gestureIsCurrent(generation) else { return }
                            finishAppKitRestore(drag, size: size, cursorX: cursorX)
                        }
                    }
                case .awaitingAX:
                    break
                }
            }
        }
    }

    // MARK: Window lookup (worker)

    private static func onScreenWindows() -> [ZoneWindowSelection.Window] {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        return windows.compactMap { info in
            guard let dictionary = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dictionary) else { return nil }
            return ZoneWindowSelection.Window(id: info[kCGWindowNumber as String] as? CGWindowID,
                                              pid: info[kCGWindowOwnerPID as String] as? pid_t,
                                              ownerName: info[kCGWindowOwnerName as String] as? String,
                                              layer: info[kCGWindowLayer as String] as? Int,
                                              alpha: info[kCGWindowAlpha as String] as? Double ?? 1, bounds: bounds)
        }
    }

    private static func windowUnder(_ point: CGPoint, in windows: [ZoneWindowSelection.Window],
                                    receiverID: CGWindowID, pointedID: CGWindowID) -> ZoneWindowSelection.Hit {
        let dockPID = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier
        // CoreGraphics display bounds: already top-left based and safe off the main thread (NSScreen is not).
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), count: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &count)
        let displays = ids.prefix(Int(count)).map(CGDisplayBounds)
        return ZoneWindowSelection.windowUnder(point, in: windows, receiverID: receiverID, pointedID: pointedID,
                                               dockPID: dockPID, displays: displays)
    }

    private static func bounds(of id: CGWindowID) -> CGRect? {
        guard let list = CGWindowListCreateDescriptionFromArray(ZoneDragCandidate.windowIDArray(id)) as? [[String: Any]],
              let info = list.first, (info[kCGWindowNumber as String] as? CGWindowID) == id,
              let bounds = info[kCGWindowBounds as String] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: bounds)
    }

    /// The AX window behind a moving CG window, if zones may place it.
    private func resolve(_ candidate: ZoneDragCandidate.Window, deadline: DispatchTime? = nil,
                         reportMissing: Bool = false, isCurrent: () -> Bool) -> ZoneAXResolution<Drag> {
        func prepareQuery(_ element: AXUIElement) -> Bool {
            guard isCurrent(), let timeout = ZoneAXLookup.messagingTimeout(until: deadline) else { return false }
            return AXUIElementSetMessagingTimeout(element, timeout) == .success
        }

        let key = candidate.key
        let bundle = Self.bundleID(for: key.pid)
        if Self.deniedBundles.contains(bundle) {
            log("zones: ignoring drag of \(bundle), system UI window")
            return .ineligible
        }
        let app = AXUIElementCreateApplication(key.pid)
        guard prepareQuery(app) else { return .missing }
        let started = DispatchTime.now()
        let (value, error) = WindowService.attribute(app, kAXWindowsAttribute)
        guard error == .success, let windows = value as? [AXUIElement] else {
            let elapsedMS = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000
            let duration = String(format: "%.1f", elapsedMS)
            let owner = bundle.isEmpty ? "pid \(key.pid)" : bundle
            log("zones: AXWindows unavailable for \(owner), window \(key.windowID), AXError=\(error.rawValue), duration=\(duration)ms")
            return .missing
        }
        let match = ZoneAXLookup.window(matching: key, in: windows) { element in
            var pid: pid_t = 0
            var id: CGWindowID = 0
            guard AXUIElementGetPid(element, &pid) == .success, pid == key.pid, prepareQuery(element),
                  _AXUIElementGetWindow(element, &id) == .success else { return nil }
            return ZoneRestore.WindowKey(pid: pid, windowID: id)
        }
        guard let window = match else {
            if reportMissing { log("zones: window \(key.windowID) of \(bundle) not yet available via AX") }
            return .missing
        }
        guard prepareQuery(window) else { return .missing }
        let (roleValue, roleError) = WindowService.attribute(window, kAXRoleAttribute)
        let eligibility = ZoneAXLookup.eligibility(role: roleValue as? String, roleMayRecover: Self.isTransient(roleError)) {
            guard prepareQuery(window) else { return (nil, true) }
            let (subroleValue, subroleError) = WindowService.attribute(window, kAXSubroleAttribute)
            return (subroleValue as? String, Self.isTransient(subroleError))
        }
        switch eligibility {
        case .missing:
            return .missing
        case .ineligible(let role):
            log("zones: ignoring drag of \(bundle) (ineligible AX role or subrole: \(role ?? "-"))")
            return .ineligible
        case .eligible:
            break
        }
        guard prepareQuery(window) else { return .missing }
        let (fullScreen, fullScreenError) = WindowService.attribute(window, "AXFullScreen")
        if fullScreen as? Bool == true {
            log("zones: ignoring drag of \(bundle), full-screen window")
            return .ineligible
        }
        if Self.isTransient(fullScreenError) { return .missing }
        guard prepareQuery(window) else { return .missing }
        var movable = DarwinBoolean(false)
        let positionError = AXUIElementIsAttributeSettable(window, kAXPositionAttribute as CFString, &movable)
        if Self.isTransient(positionError) { return .missing }
        guard positionError == .success, movable.boolValue else {
            log("zones: ignoring drag of \(bundle), position not settable")
            return .ineligible
        }
        guard prepareQuery(window) else { return .missing }
        var resizable = DarwinBoolean(false)
        let sizeError = AXUIElementIsAttributeSettable(window, kAXSizeAttribute as CFString, &resizable)
        if Self.isTransient(sizeError) { return .missing }
        return .resolved(Drag(key: key, window: window, app: app, resizable: sizeError == .success && resizable.boolValue,
                              original: candidate.frame, restoredSize: nil))
    }

    private static func bundleID(for pid: pid_t) -> String {
        NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
    }

    // MARK: Cala windows

    private func confirmAppKitDrag(_ window: ZoneDragCandidate.Window, generation: UInt64, current: CGRect,
                                   cursorX: CGFloat, tap: ZoneDragTap) {
        ZoneDragTap.performOnMainDuringDrag { [self] in
            guard !cancellation.isCancelled else { return }
            guard appKitWindow(window.key.windowID) != nil else {
                tap.endPending(generation: generation)
                log("zones: drag detected, zones not shown (Cala window \(window.key.windowID) is ineligible in AppKit)")
                return
            }
            queue.async { [self] in
                guard !cancellation.isCancelled else { return }
                guard tap.confirmDrag(generation: generation) else { return }
                drags = drags.filter { $0.key + 8 > generation }
                let restored = records.restoreOnDrag(window.key, current: current, cursorX: cursorX,
                                                     initialFrameAX: window.frame)
                drags[generation] = .appKit(AppKitDrag(key: window.key, original: restored ?? window.frame,
                                                      restoredSize: restored?.size))
                if let restored {
                    ZoneDragTap.performOnMainDuringDrag { [self] in
                        guard tap.isDragging(generation: generation),
                              let (local, height) = appKitWindow(window.key.windowID) else { return }
                        local.setFrame(ZoneGeometry.appKitRect(fromAX: restored, primaryHeight: height), display: true)
                    }
                }
            }
        }
    }

    /// Eligibility and frame changes must run on main.
    private func appKitWindow(_ id: CGWindowID) -> (NSWindow, CGFloat)? {
        guard !cancellation.isCancelled, !ZonesModule.editorOpen, let height = NSScreen.screens.first?.frame.height,
              let window = NSApp.window(withWindowNumber: Int(id)), window.isVisible, window.level == .normal,
              window.styleMask.contains(.titled), !window.styleMask.contains(.fullScreen), !(window is NSPanel),
              window.isMovable, !window.ignoresMouseEvents, !window.isSheet, window.attachedSheet == nil else { return nil }
        return (window, height)
    }

    private func snapAppKit(_ drag: AppKitDrag, into target: CGRect, usable: CGRect) {
        guard let (window, height) = appKitWindow(drag.key.windowID) else { return }
        let resizable = window.styleMask.contains(.resizable)
        var size = window.frame.size
        if resizable {
            // setFrame can bypass the size limits normally enforced during a user resize.
            let contentMin = window.frameRect(forContentRect: CGRect(origin: .zero, size: window.contentMinSize)).size
            let contentMax = window.frameRect(forContentRect: CGRect(origin: .zero, size: window.contentMaxSize)).size
            size = CGSize(width: max(window.minSize.width, contentMin.width,
                                     min(target.width, window.maxSize.width, contentMax.width)),
                          height: max(window.minSize.height, contentMin.height,
                                      min(target.height, window.maxSize.height, contentMax.height)))
        }
        let placed = ZoneWindowFit.place(size: size, in: target, usable: usable, centered: !resizable)
        window.setFrame(ZoneGeometry.appKitRect(fromAX: placed, primaryHeight: height), display: true)
        let after = ZoneGeometry.axRect(fromAppKit: window.frame, primaryHeight: height)
        queue.async { [self] in
            guard !cancellation.isCancelled else { return }
            records.recordSnap(drag.key, originalFrameAX: drag.original, snappedFrameAX: after)
            log("zones: snapped pid=\(drag.key.pid) frame=\(Self.describe(after)) target=\(Self.describe(target)) via AppKit")
        }
    }

    private func finishAppKitRestore(_ drag: AppKitDrag, size: CGSize, cursorX: CGFloat) {
        guard let (window, height) = appKitWindow(drag.key.windowID),
              abs(window.frame.width - size.width) > 2 || abs(window.frame.height - size.height) > 2 else { return }
        let frame = ZoneGeometry.axRect(fromAppKit: window.frame, primaryHeight: height)
        let restored = ZoneRestore.restoredFrame(current: frame, originalSize: size, cursorX: cursorX)
        window.setFrame(ZoneGeometry.appKitRect(fromAX: restored, primaryHeight: height), display: true)
    }

    // MARK: Restore on drag out (worker)

    /// A window still in the zone it was snapped to gets its original size back as soon as it is dragged,
    /// keeping the grab point under the cursor. If the app refuses mid-drag, `finishRestore` retries on mouse-up.
    private func restoreIfSnapped(_ drag: Drag, start: CGRect, generation: UInt64, tap: ZoneDragTap) -> Drag {
        func canPlace() -> Bool {
            installationIsActive(generation) && tap.isDragging(generation: generation)
        }
        let frame = Self.bounds(of: drag.key.windowID)
        let point = tap.dragPoint(generation: generation)
        guard gestureIsCurrent(generation),
              let restored = records.restoreOnDrag(drag.key, current: frame ?? start,
                                                   cursorX: point?.x ?? start.minX, initialFrameAX: start)
        else { return drag }
        var drag = drag
        drag.original = restored
        guard drag.resizable else { return drag }
        drag.restoredSize = restored.size
        guard frame != nil, point != nil, canPlace() else { return drag }
        Self.setSize(drag.window, restored.size)
        guard canPlace() else { return drag }
        Self.setPosition(drag.window, restored.origin)
        log("zones: restored size \(Int(restored.width))×\(Int(restored.height)) on drag out")
        return drag
    }

    private func finishRestore(_ drag: Drag, size: CGSize, cursorX: CGFloat, canPlace: () -> Bool) {
        guard canPlace(), let frame = WindowService.frame(drag.window),
              abs(frame.width - size.width) > 2 || abs(frame.height - size.height) > 2 else { return }
        let restored = ZoneRestore.restoredFrame(current: frame, originalSize: size, cursorX: cursorX)
        guard canPlace() else { return }
        Self.setSize(drag.window, restored.size)
        guard canPlace() else { return }
        Self.setPosition(drag.window, restored.origin)
        log("zones: restored size on mouse-up (the app refused it during the drag)")
    }

    // MARK: Snapping (worker)

    private func snapWhenAXAvailable(_ window: ZoneDragCandidate.Window, lookup: ZoneDeferredSnap,
                                     into target: CGRect, usable: CGRect) {
        guard let tap else { return }
        switch lookup.step(isCurrent: snapReleaseIsCurrent, resolve: {
            resolve(window, deadline: lookup.deadline) { snapReleaseIsCurrent(lookup.generation) }
        }) {
        case .snap(let drag):
            queue.asyncAfter(deadline: lookup.releasedAt + ZoneDeferredSnap.settleDelay) { [self] in
                defer { tap.endSnapRelease(generation: lookup.generation) }
                snap(drag, into: target, usable: usable) {
                    snapReleaseIsCurrent(lookup.generation)
                }
            }
        case .retry(let next):
            queue.asyncAfter(deadline: next) { [self] in
                snapWhenAXAvailable(window, lookup: lookup, into: target, usable: usable)
            }
        case .ineligible:
            tap.endSnapRelease(generation: lookup.generation)
        case .expired:
            tap.endSnapRelease(generation: lookup.generation)
            log("zones: AX lookup expired for pid \(window.key.pid), window \(window.key.windowID), drag \(lookup.generation)")
        case .cancelled:
            break
        }
    }

    private func snap(_ drag: Drag, into target: CGRect, usable: CGRect, canPlace: () -> Bool) {
        guard canPlace() else { return }
        let window = drag.window
        // A deferred lookup may have shortened these timeouts to fit its remaining budget.
        AXUIElementSetMessagingTimeout(drag.app, ZoneAXLookup.maximumTimeout)
        AXUIElementSetMessagingTimeout(window, ZoneAXLookup.maximumTimeout)
        // Chromium/Electron animate and fight AX frame changes while enhanced UI is on; switch it off around the move.
        let enhanced = WindowService.attr(drag.app, "AXEnhancedUserInterface") as? Bool == true
        guard canPlace() else { return }
        if enhanced { AXUIElementSetAttributeValue(drag.app, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse) }
        defer {
            if enhanced { AXUIElementSetAttributeValue(drag.app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) }
        }
        guard let before = WindowService.frame(window) else {
            log("zones: snap skipped, the window is gone")
            return
        }
        if drag.resizable {
            guard let sized = ZoneWindowFit.resizeAndPlace(target, canPlace: canPlace, setSize: {
                Self.setSize(window, $0)
            }, setPosition: {
                Self.setPosition(window, $0)
            }) else { return }
            if !sized { log("zones: app refused size (pid \(drag.key.pid))") }
            if let got = WindowService.frame(window), !ZoneWindowFit.matches(got, target) {
                // Bigger than the zone (minimum size): start at the zone's corner, inside the screen. Smaller or
                // rounded (terminal cells): accept the size and keep the zone's corner.
                let placed = ZoneWindowFit.place(size: got.size, in: target, usable: usable, centered: false)
                if (abs(placed.minX - got.minX) > 1 || abs(placed.minY - got.minY) > 1), canPlace() {
                    Self.setPosition(window, placed.origin)
                }
            }
        } else {
            let placed = ZoneWindowFit.place(size: before.size, in: target, usable: usable, centered: true)
            guard canPlace() else { return }
            Self.setPosition(window, placed.origin)
        }
        guard let after = records.recordSnap(drag.key, originalFrameAX: drag.original,
                                             readFrame: { WindowService.frame(window) }) else { return }
        log("zones: snapped pid=\(drag.key.pid) frame=\(Self.describe(after)) target=\(Self.describe(target))"
            + (drag.resizable ? "" : " (not resizable, centred)"))
    }

    // MARK: AX helpers

    private static func isTransient(_ error: AXError) -> Bool {
        error == .cannotComplete || error == .invalidUIElement || error == .failure
    }

    @discardableResult
    private static func setSize(_ element: AXUIElement, _ size: CGSize) -> Bool {
        var size = size
        guard let value = AXValueCreate(.cgSize, &size) else { return false }
        return AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value) == .success
    }

    @discardableResult
    private static func setPosition(_ element: AXUIElement, _ point: CGPoint) -> Bool {
        var point = point
        guard let value = AXValueCreate(.cgPoint, &point) else { return false }
        return AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value) == .success
    }

    private static func describe(_ r: CGRect) -> String {
        "(\(Int(r.minX.rounded())),\(Int(r.minY.rounded())) \(Int(r.width.rounded()))×\(Int(r.height.rounded())))"
    }
}
