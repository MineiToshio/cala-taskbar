import AppKit
import ApplicationServices
import ScreenCaptureKit

@_silgen_name("CGSMainConnectionID")
private func windowServerConnectionID() -> Int32

@_silgen_name("CGSCopySpacesForWindows")
private func CGSCopySpacesForWindows(_ connection: Int32, _ mask: Int32, _ windows: CFArray) -> CFArray

private enum AXWindowLookup {
    typealias GetWindow = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    static let handle = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY)
    static let getWindow: GetWindow? = {
        guard let handle, let symbol = dlsym(handle, "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(symbol, to: GetWindow.self)
    }()
}

func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError {
    guard let getWindow = AXWindowLookup.getWindow else { return .notImplemented }
    return getWindow(element, id)
}

struct WinRef: Identifiable {
    let id: CGWindowID
    let title: String
    let minimized: Bool
    let ax: AXUIElement?
    let pid: pid_t
}

struct PendingMinimize {
    private var tokens: [CGWindowID: UUID] = [:]

    mutating func begin(_ id: CGWindowID) -> UUID {
        let token = UUID()
        tokens[id] = token
        return token
    }

    mutating func clear(_ id: CGWindowID) { tokens[id] = nil }

    mutating func take(_ token: UUID, for id: CGWindowID) -> Bool {
        guard tokens[id] == token else { return false }
        clear(id)
        return true
    }
}

private let logQueue = DispatchQueue(label: "Cala.log")

func log(_ s: String) {
    let line = "\(Date()) \(s)\n"
    logQueue.async {
        let fm = FileManager.default
        let dir = AppPaths.logDirectory
        let f = dir.appendingPathComponent("debug.log")
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = Data(line.utf8)
            let size = (try? fm.attributesOfItem(atPath: f.path)[.size] as? NSNumber)?.intValue ?? 0
            if size > 1_000_000 {
                let backup = dir.appendingPathComponent("debug.log.1")
                if fm.fileExists(atPath: backup.path) { try fm.removeItem(at: backup) }
                try fm.moveItem(at: f, to: backup)
            }
            if fm.fileExists(atPath: f.path) {
                let h = try FileHandle(forWritingTo: f)
                defer { try? h.close() }
                try h.seekToEnd()
                try h.write(contentsOf: data)
            } else {
                try data.write(to: f, options: .atomic)
            }
        } catch { /* Logging must not interrupt window actions. */ }
    }
}

func bringFront(_ app: NSRunningApplication) {
    let el = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetAttributeValue(el, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    app.activate(options: [.activateAllWindows])
}

func newWindow(pid: pid_t, run: ModuleCancellation) {
    guard !run.isCancelled, let app = NSRunningApplication(processIdentifier: pid) else { return }
    bringFront(app)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
        guard !run.isCancelled, !app.isTerminated else { return }
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: 45, keyDown: down)
            e?.flags = .maskCommand
            e?.postToPid(pid)
        }
    }
}

func axAttr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
    var v: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success else { return nil }
    return v
}

enum WindowService {
    private static let closeQueue = DispatchQueue(label: "local.cala.windows.close", qos: .userInitiated)
    @MainActor private static var pendingMinimize = PendingMinimize()
    fileprivate enum PreviewExclusion: String {
        case transparent = "alpha-zero"
        case degenerate = "degenerate-surface"
        case auxiliary = "auxiliary-subrole"
        case noSpace = "no-space"
        case calaPanel = "cala-panel"
        case layer = "nonzero-layer"
        case small = "below-cg-minimum-size"
        case untitled = "untitled-cg-window"
    }

    /// One flyout opening shares the same diagnostic history across enumerations.
    final class PreviewQuery {
        private let pid: pid_t
        private let bundleID: String
        private var logged: [CGWindowID: Set<PreviewExclusion>] = [:]
        private var orderedWindows: [WinRef] = []
        private(set) var transparentIDs = Set<CGWindowID>()

        init(pid: pid_t) {
            self.pid = pid
            bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "?"
        }

        func windows(run: ModuleCancellation) -> [WinRef] {
            orderedWindows.removeAll()
            transparentIDs.removeAll()
            return WindowService.windows(for: pid, run: run, preview: self)
        }

        func windowsAfterRecovery() -> [WinRef]? {
            guard !transparentIDs.isEmpty else { return nil }
            // Core Graphics reads raw window IDs from the CFArray slots.
            var rawIDs = transparentIDs.map { UnsafeRawPointer(bitPattern: UInt($0)) }
            let ids = rawIDs.withUnsafeMutableBufferPointer { CFArrayCreate(nil, $0.baseAddress, $0.count, nil) }
            guard let entries = CGWindowListCreateDescriptionFromArray(ids) as? [[String: Any]] else { return nil }
            let opaqueIDs = entries.compactMap { info -> CGWindowID? in
                guard (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                      let id = windowID(info), transparentIDs.contains(id),
                      let alpha = info[kCGWindowAlpha as String] as? Double, alpha > 0,
                      emptyPreviewSurfaceReason(info) == nil else { return nil }
                return id
            }
            guard !opaqueIDs.isEmpty else { return nil }
            transparentIDs.subtract(opaqueIDs)
            return orderedWindows.filter { !transparentIDs.contains($0.id) }
        }

        fileprivate func includes(_ window: WinRef, info: [String: Any]?) -> Bool {
            let reason = window.minimized ? nil : info.flatMap(emptyPreviewSurfaceReason)
            if let reason {
                exclude(window.id, reason: reason, info: info, ax: window.ax, minimized: window.minimized)
                guard reason == .transparent else { return false }
                transparentIDs.insert(window.id)
            }
            // Reserve the original enumeration position for a temporarily transparent window.
            orderedWindows.append(window)
            return reason == nil
        }

        fileprivate func exclude(_ id: CGWindowID, reason: PreviewExclusion, info: [String: Any]?,
                                 ax: AXUIElement? = nil, minimized: Bool? = nil) {
            guard logged[id, default: []].insert(reason).inserted else { return }
            let role = ax.flatMap { attr($0, kAXRoleAttribute) as? String } ?? "?"
            let subrole = ax.flatMap { attr($0, kAXSubroleAttribute) as? String } ?? "?"
            let title = ax.flatMap { attr($0, kAXTitleAttribute) as? String } ?? info?[kCGWindowName as String] as? String ?? ""
            let titled = title.isEmpty ? "no" : "yes"
            let bounds = (info?[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }
            let windowFrame = bounds.map { String(describing: $0) } ?? "?"
            let alpha = (info?[kCGWindowAlpha as String] as? NSNumber)?.stringValue ?? "?"
            let layer = (info?[kCGWindowLayer as String] as? NSNumber)?.stringValue ?? "?"
            let windowMinimized = minimized ?? ax.flatMap { attr($0, kAXMinimizedAttribute) as? Bool }
            log("preview excluded bundle=\(bundleID) windowID=\(id) role=\(role.debugDescription) subrole=\(subrole.debugDescription)"
                + " titled=\(titled) frame=\(windowFrame) alpha=\(alpha) minimized=\(windowMinimized.map { String($0) } ?? "?")"
                + " layer=\(layer) reason=\(reason.rawValue)")
        }
    }

    private static func windowServerList(for pid: pid_t) -> [[String: Any]] {
        let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.filter { ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid }
    }

    private static func windowID(_ info: [String: Any]) -> CGWindowID? {
        (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value
    }

    private static func cgWindows(for pid: pid_t, entries: [[String: Any]], preview: PreviewQuery?,
                                  excluding excluded: Set<CGWindowID> = []) -> [WinRef] {
        entries.compactMap { d in
            guard let id = windowID(d), !excluded.contains(id) else { return nil }
            let title = d[kCGWindowName as String] as? String ?? ""
            let onscreen = (d[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false
            let bounds = d[kCGWindowBounds as String] as? [String: CGFloat] ?? [:]
            let reason: PreviewExclusion?
            if (d[kCGWindowLayer as String] as? NSNumber)?.intValue != 0 {
                reason = .layer
            } else if bounds["Width", default: 0] < 100 || bounds["Height", default: 0] < 60 {
                reason = .small
            } else if title.isEmpty {
                reason = .untitled
            } else {
                reason = nil
            }
            if let reason {
                preview?.exclude(id, reason: reason, info: d, minimized: onscreen ? false : nil)
                return nil
            }
            // Without AX, an off-screen entry may be minimized or on another Space.
            let window = WinRef(id: id, title: title, minimized: !onscreen, ax: nil, pid: pid)
            return preview?.includes(window, info: d) == false ? nil : window
        }
    }

    static func focusedWindow(pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        guard let w = attr(app, kAXFocusedWindowAttribute) else { return nil }
        return (w as! AXUIElement)
    }

    static func frame(_ w: AXUIElement) -> CGRect? {
        guard let p = attr(w, kAXPositionAttribute), let s = attr(w, kAXSizeAttribute) else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &pt), AXValueGetValue(s as! AXValue, .cgSize, &sz) else { return nil }
        return CGRect(origin: pt, size: sz)
    }

    static func isFullScreen(_ w: AXUIElement) -> Bool {
        (attr(w, "AXFullScreen") as? Bool) ?? false
    }

    static func setHeight(_ w: AXUIElement, _ h: CGFloat, width: CGFloat) {
        var sz = CGSize(width: width, height: h)
        if let v = AXValueCreate(.cgSize, &sz) { AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, v) }
    }

    static func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        let (value, error) = attribute(el, name)
        return error == .success ? value : nil
    }

    static func attribute(_ element: AXUIElement, _ name: String) -> (value: CFTypeRef?, error: AXError) {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        return (value, error)
    }

    static func windows(for pid: pid_t, run: ModuleCancellation? = nil, preview: PreviewQuery? = nil) -> [WinRef] {
        collectWindows(for: pid, run: run, preview: preview, firstOnly: false)
    }

    static func hasWindow(for pid: pid_t, run: ModuleCancellation) -> Bool {
        !collectWindows(for: pid, run: run, preview: nil, firstOnly: true).isEmpty
    }

    private static func collectWindows(for pid: pid_t, run: ModuleCancellation?, preview: PreviewQuery?, firstOnly: Bool) -> [WinRef] {
        guard run?.isCancelled != true else { return [] }
        let entries = preview.map { _ in windowServerList(for: pid) }
        let app = AXUIElementCreateApplication(pid)
        guard let arr = attr(app, kAXWindowsAttribute) as? [AXUIElement] else {
            return cgWindows(for: pid, entries: entries ?? windowServerList(for: pid), preview: preview)
        }
        var infoByID: [CGWindowID: [String: Any]] = [:]
        for info in entries ?? [] {
            if let id = windowID(info) { infoByID[id] = info }
        }
        let hidden = NSRunningApplication(processIdentifier: pid)?.isHidden == true
        // For Cala itself only its real windows count (not the bar's own panels).
        let own = pid == ProcessInfo.processInfo.processIdentifier ? Set(TaskbarModel.ownWindows().map { CGWindowID($0.windowNumber) }) : nil
        var ax: [WinRef] = []
        var excluded = Set<CGWindowID>()
        var budget = WindowReadBudget()
        func read(_ w: AXUIElement, _ name: String) -> CFTypeRef? {
            guard !budget.exhausted else { return nil }
            let result = attribute(w, name)
            budget.record(timedOut: result.error == .cannotComplete)
            return result.value
        }
        for w in arr {
            guard run?.isCancelled != true else { return [] }
            if budget.exhausted { break }
            var id: CGWindowID = 0
            let result = _AXUIElementGetWindow(w, &id)
            budget.record(timedOut: result == .cannotComplete)
            guard result == .success, id != 0 else { continue }
            if let own, !own.contains(id) {
                preview?.exclude(id, reason: .calaPanel, info: infoByID[id], ax: w)
                continue
            }
            let sub = read(w, kAXSubroleAttribute) as? String
            if sub == "AXUnknown" || sub == "AXSystemDialog" {
                if let preview {
                    excluded.insert(id)
                    preview.exclude(id, reason: .auxiliary, info: infoByID[id], ax: w)
                }
                continue
            }
            let min = read(w, kAXMinimizedAttribute) as? Bool
            if budget.exhausted { break }
            // Mask 7 includes all Spaces, so windows on another Space still count.
            if min == false, !hidden,
               CFArrayGetCount(CGSCopySpacesForWindows(windowServerConnectionID(), 7, [NSNumber(value: id)] as CFArray)) == 0 {
                preview?.exclude(id, reason: .noSpace, info: infoByID[id], ax: w, minimized: min)
                continue
            }
            if firstOnly { return [WinRef(id: id, title: "", minimized: min ?? false, ax: w, pid: pid)] }
            let title = read(w, kAXTitleAttribute) as? String ?? ""
            ax.append(WinRef(id: id, title: title, minimized: min ?? false, ax: w, pid: pid))
        }
        guard !ax.isEmpty else {
            // AX can omit hidden windows or return entries without a WindowServer ID.
            return hidden ? cgWindows(for: pid, entries: entries ?? windowServerList(for: pid),
                                      preview: preview, excluding: excluded) : []
        }
        guard let preview else { return ax }
        // A minimized window may lack a drawable surface. An off-display window can be recovered by raising it.
        return ax.filter { preview.includes($0, info: infoByID[$0.id]) }
    }

    private static func emptyPreviewSurfaceReason(_ info: [String: Any]) -> PreviewExclusion? {
        if (info[kCGWindowAlpha as String] as? Double) == 0 { return .transparent }
        if let bounds = info[kCGWindowBounds as String] as? [String: CGFloat],
           bounds["Width", default: .infinity] <= 2 || bounds["Height", default: .infinity] <= 2 {
            return .degenerate
        }
        return nil
    }

    static func press(_ el: AXUIElement, pid: pid_t, run: ModuleCancellation) {
        guard !run.isCancelled, let app = NSRunningApplication(processIdentifier: pid) else { return }
        bringFront(app)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            guard !run.isCancelled, !app.isTerminated else { return }
            AXUIElementPerformAction(el, kAXPressAction as CFString)
        }
    }

    /// Window rect in AppKit (bottom-left origin) screen coordinates.
    static func appKitFrame(_ ax: AXUIElement) -> NSRect? {
        var pos = CGPoint.zero, size = CGSize.zero
        guard let pv = attr(ax, kAXPositionAttribute), let sv = attr(ax, kAXSizeAttribute),
              AXValueGetValue(pv as! AXValue, .cgPoint, &pos), AXValueGetValue(sv as! AXValue, .cgSize, &size),
              size.width > 0, let h = NSScreen.screens.first?.frame.height else { return nil }
        return NSRect(x: pos.x, y: h - pos.y - size.height, width: size.width, height: size.height)
    }

    static func raise(_ w: WinRef) {
        clearPendingMinimize(w.id)
        guard let ax = w.ax else {
            if let app = NSRunningApplication(processIdentifier: w.pid) {
                bringFront(app)
                if let url = app.bundleURL { NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) }
            }
            return
        }
        AXUIElementSetAttributeValue(ax, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        if let app = NSRunningApplication(processIdentifier: w.pid) { bringFront(app) }
        AXUIElementPerformAction(ax, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(ax, kAXMainAttribute as CFString, kCFBooleanTrue)
        // After the restore animation, make sure the window really landed on a connected screen.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { ensureOnScreen(ax, id: w.id) }
    }

    /// Screen rects in CG (top-left origin) global coordinates: (frame, visibleFrame).
    static func cgScreens() -> [(frame: CGRect, visible: CGRect)] {
        guard let h = NSScreen.screens.first?.frame.height else { return [] }
        func flip(_ r: NSRect) -> CGRect { CGRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height) }
        return NSScreen.screens.map { (flip($0.frame), flip($0.visibleFrame)) }
    }

    static func windowServerBounds(_ id: CGWindowID) -> CGRect? {
        guard let d = (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?.first,
              let b = d[kCGWindowBounds as String] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: b)
    }

    /// The app a window belongs to, or nil for the menu bar and every window at its level or above.
    static func ownerBelowMenuBar(of id: CGWindowID) -> pid_t? {
        guard let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?.first,
              let layer = info[kCGWindowLayer as String] as? Int, layer < Int(CGWindowLevelForKey(.mainMenuWindow)) else { return nil }
        return (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
    }

    /// True when at least a third of the window (and its title bar strip) sits on some screen.
    static func isVisible(_ r: CGRect, on screens: [(frame: CGRect, visible: CGRect)]) -> Bool {
        let area = r.width * r.height
        guard area > 0 else { return false }
        let covered = screens.reduce(CGFloat(0)) { acc, s in
            let i = s.frame.intersection(r)
            return acc + (i.isNull ? 0 : i.width * i.height)
        }
        let bar = CGRect(x: r.minX, y: r.minY, width: r.width, height: min(30, r.height))
        let barOn = screens.contains { !$0.frame.intersection(bar).isNull && $0.frame.intersection(bar).width >= min(100, r.width) }
        return covered >= area / 3 && barOn
    }

    /// Fixes windows restored off-screen: either outside every connected display (a display was unplugged)
    /// or out of sync between the app and the WindowServer (the app's AX frame differs from where the
    /// WindowServer keeps it, which happens after displays are rearranged and leaves the window invisible).
    @discardableResult
    static func ensureOnScreen(_ ax: AXUIElement, id: CGWindowID) -> Bool {
        guard (attr(ax, kAXMinimizedAttribute) as? Bool) != true, !isFullScreen(ax),
              let axFrame = frame(ax), axFrame.width > 0 else { return false }
        let screens = cgScreens()
        guard !screens.isEmpty else { return false }
        let server = windowServerBounds(id)
        let desynced = server.map { abs($0.minX - axFrame.minX) > 2 || abs($0.minY - axFrame.minY) > 2 } ?? false
        let offscreen = !isVisible(axFrame, on: screens) || (server.map { !isVisible($0, on: screens) } ?? false)
        guard desynced || offscreen else { return false }

        // Target: the screen the app believes it is on, if valid; otherwise the screen under the mouse.
        let mouse = NSEvent.mouseLocation
        let mainH = NSScreen.screens.first?.frame.height ?? 0
        let mouseCG = CGPoint(x: mouse.x, y: mainH - mouse.y)
        let target = (isVisible(axFrame, on: screens) ? screens.first { $0.frame.contains(CGPoint(x: axFrame.midX, y: axFrame.midY)) } : nil)
            ?? screens.first { $0.frame.contains(mouseCG) } ?? screens[0]
        let vis = target.visible
        var size = CGSize(width: min(axFrame.width, vis.width), height: min(axFrame.height, vis.height))
        var origin = axFrame.origin
        if !vis.contains(CGRect(origin: origin, size: size)) {
            origin = CGPoint(x: vis.midX - size.width / 2, y: vis.midY - size.height / 2)
        }
        origin.x = max(vis.minX, min(origin.x, vis.maxX - size.width))
        origin.y = max(vis.minY, min(origin.y, vis.maxY - size.height))
        log("ensureOnScreen id=\(id) ax=\(axFrame) server=\(server.map { "\($0)" } ?? "nil") desynced=\(desynced) offscreen=\(offscreen) -> \(origin) \(size)")

        func setPos(_ p: CGPoint) {
            var p = p
            if let v = AXValueCreate(.cgPoint, &p) { AXUIElementSetAttributeValue(ax, kAXPositionAttribute as CFString, v) }
        }
        if size != axFrame.size, let v = AXValueCreate(.cgSize, &size) {
            AXUIElementSetAttributeValue(ax, kAXSizeAttribute as CFString, v)
        }
        // Setting the same position the app already holds is a no-op; nudge first to force a real move.
        if origin == axFrame.origin { setPos(CGPoint(x: origin.x + 1, y: origin.y + 1)) }
        setPos(origin)
        return true
    }

    private static func closeTarget(_ w: WinRef, run: ModuleCancellation) -> WinRef? {
        guard let current = windows(for: w.pid, run: run).first(where: { $0.id == w.id }),
              let ax = current.ax, !current.minimized,
              (attr(ax, kAXMinimizedAttribute) as? Bool) == false,
              let children = attr(ax, kAXChildrenAttribute) as? [AXUIElement],
              !children.contains(where: { (attr($0, kAXRoleAttribute) as? String) == kAXSheetRole }),
              (attr(ax, "AXSheets") as? [AXUIElement] ?? []).isEmpty else { return nil }
        return current
    }

    /// macOS serves Accessibility calls to Cala's own windows on the calling thread, and AppKit needs the main one.
    static func closeQueue(for pid: pid_t) -> DispatchQueue {
        pid == ProcessInfo.processInfo.processIdentifier ? .main : closeQueue
    }

    static func close(_ w: WinRef, run: ModuleCancellation) {
        closeQueue(for: w.pid).async { closeOnQueue(w, run: run) }
    }

    static func closeAll(pid: pid_t, run: ModuleCancellation) {
        closeQueue(for: pid).async {
            windows(for: pid, run: run).forEach { closeOnQueue($0, run: run) }
        }
    }

    private static func closeOnQueue(_ w: WinRef, run: ModuleCancellation) {
        guard !run.isCancelled else { return }
        let queue = closeQueue(for: w.pid)
        var err: AXError = .cannotComplete
        if let ax = w.ax, let btn = attr(ax, kAXCloseButtonAttribute), !run.isCancelled {
            err = AXUIElementPerformAction(btn as! AXUIElement, kAXPressAction as CFString)
        }
        log("close id=\(w.id) pid=\(w.pid) ax=\(w.ax != nil) press=\(err.rawValue)")
        // Some apps ignore the close button press: only send Cmd+W to the same, focused window.
        queue.asyncAfter(deadline: .now() + 0.5) {
            guard !run.isCancelled, let target = closeTarget(w, run: run) else { return }
            DispatchQueue.main.async {
                guard !run.isCancelled else { return }
                raise(target)
                queue.asyncAfter(deadline: .now() + 0.15) {
                    guard !run.isCancelled, closeTarget(w, run: run) != nil,
                          let focused = focusedWindow(pid: w.pid) else { return }
                    var id: CGWindowID = 0
                    guard _AXUIElementGetWindow(focused, &id) == .success, id == w.id else { return }
                    DispatchQueue.main.async {
                        guard !run.isCancelled, NSWorkspace.shared.frontmostApplication?.processIdentifier == w.pid else { return }
                        log("close fallback Cmd+W id=\(w.id)")
                        let src = CGEventSource(stateID: .hidSystemState)
                        for down in [true, false] {
                            let e = CGEvent(keyboardEventSource: src, virtualKey: 13, keyDown: down)
                            e?.flags = .maskCommand
                            e?.postToPid(w.pid)
                        }
                    }
                }
            }
        }
    }

    private static func clearPendingMinimize(_ id: CGWindowID) {
        if Thread.isMainThread { MainActor.assumeIsolated { pendingMinimize.clear(id) } }
        else { DispatchQueue.main.sync { pendingMinimize.clear(id) } }
    }

    static func restoreMinimized(_ w: WinRef) {
        clearPendingMinimize(w.id)
        if let ax = w.ax { AXUIElementSetAttributeValue(ax, kAXMinimizedAttribute as CFString, kCFBooleanFalse) }
    }

    /// Takes a thumbnail first (macOS stops drawing video layers once minimizing starts), then minimizes.
    static func minimize(_ w: WinRef, run: ModuleCancellation) {
        guard !run.isCancelled, let ax = w.ax else { return }
        let request: @MainActor () -> Void = {
            guard !run.isCancelled else { return }
            let token = pendingMinimize.begin(w.id)
            Task { @MainActor in
                let windows = await ThumbCache.shared.scWindows(ids: [w.id])
                await ThumbCache.shared.capture(windows, shouldCapture: { _ in run.isCancelled ? .skip : .capture })
                guard pendingMinimize.take(token, for: w.id), !run.isCancelled else { return }
                AXUIElementSetAttributeValue(ax, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
            }
        }
        if Thread.isMainThread { MainActor.assumeIsolated { request() } }
        else { DispatchQueue.main.async { request() } }
    }

    static func snapshot(_ ids: [CGWindowID]) async {
        let ws = await ThumbCache.shared.scWindows(ids: ids)
        await ThumbCache.shared.capture(ws)
    }

    /// Click on a running app's icon: toggle like the Windows taskbar.
    @discardableResult
    static func toggle(pid: pid_t, run: ModuleCancellation) -> Bool {
        guard !run.isCancelled, let app = NSRunningApplication(processIdentifier: pid) else { return false }
        let wins = windows(for: pid, run: run)
        log("click \(app.localizedName ?? "?") windows=\(wins.count) trusted=\(AXIsProcessTrusted())")
        if wins.isEmpty || wins.allSatisfy({ $0.ax == nil }) {
            bringFront(app)
            if let url = app.bundleURL {
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            }
            return true
        }
        // A window that counts as open but is lost (off every screen, or out of sync with the WindowServer after
        // displays changed) would otherwise be minimized or left alone by this click: bring it back and show it.
        if let lost = wins.first(where: { w in !w.minimized && w.ax.map { ensureOnScreen($0, id: w.id) } == true }) {
            raise(lost)
            return false
        }
        if app.isActive, let visible = wins.first(where: { !$0.minimized }) {
            if wins.filter({ !$0.minimized }).count == 1 { minimize(visible, run: run) } else { bringFront(app) }
        } else if let first = wins.first(where: { !$0.minimized }) ?? wins.first {
            raise(first)
        }
        return false
    }
}

final class ThumbCache {
    static let shared = ThumbCache()

    @MainActor private final class State {
        var images: [CGWindowID: NSImage] = [:]
        var stamps: [CGWindowID: Date] = [:]
        var access: [CGWindowID: UInt64] = [:]
        var clock: UInt64 = 0
        var lastScan = -Double.infinity
        var scanning = false

        func touch(_ id: CGWindowID) {
            clock &+= 1
            access[id] = clock
        }

        func enforceCapacity() {
            while images.count > 100, let oldest = access.min(by: { $0.value < $1.value })?.key { remove(oldest) }
        }

        func remove(_ id: CGWindowID) {
            images[id] = nil; stamps[id] = nil; access[id] = nil
        }
    }

    @MainActor private lazy var state = State()
    private let liveIDs: () -> Set<CGWindowID>?

    init(liveIDs: @escaping () -> Set<CGWindowID>? = {
        let list = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]]
        return list.map { Set($0.compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value }) }
    }) {
        self.liveIDs = liveIDs
    }

    // Keep synchronous snapshot reads source-compatible for AppKit callers, including AX callbacks.
    private func onMain<T>(_ body: @MainActor (State) -> T) -> T {
        if Thread.isMainThread { return MainActor.assumeIsolated { body(state) } }
        return DispatchQueue.main.sync { MainActor.assumeIsolated { body(state) } }
    }

    var stamps: [CGWindowID: Date] { onMain { $0.stamps } }

    func store(_ image: NSImage, id: CGWindowID) {
        onMain { state in
            state.images[id] = image
            state.stamps[id] = Date()
            state.touch(id)
            state.enforceCapacity()
        }
    }

    @MainActor func prune(now: TimeInterval = ProcessInfo.processInfo.systemUptime) async {
        guard !state.scanning, !state.images.isEmpty, now - state.lastScan >= 3 else { return }
        state.lastScan = now
        state.scanning = true
        let snapshot = state.access
        let live = await Task.detached(priority: .utility) { [liveIDs] in liveIDs() }.value
        state.scanning = false
        if let live {
            for (id, access) in snapshot where !live.contains(id) && state.access[id] == access {
                state.remove(id)
            }
        }
    }

    func capture(ids: [CGWindowID]) async -> [CGWindowID: NSImage] {
        let windows = await scWindows(ids: ids)
        await capture(windows)
        return cached(ids: ids)
    }

    func cached(_ id: CGWindowID) -> NSImage? {
        onMain { state in
            guard let image = state.images[id] else { return nil }
            state.touch(id)
            return image
        }
    }

    /// The caller already resolved these window IDs. Read and touch them without another WindowServer scan.
    func cached(ids: [CGWindowID]) -> [CGWindowID: NSImage] {
        onMain { state in
            ids.reduce(into: [:]) { images, id in
                guard let image = state.images[id] else { return }
                state.touch(id)
                images[id] = image
            }
        }
    }

    /// SCWindow handles for the given ids (enumerating them is the expensive part, so callers reuse them).
    func scWindows(ids: [CGWindowID]) async -> [SCWindow] {
        guard !Task.isCancelled, CGPreflightScreenCaptureAccess(), !ids.isEmpty,
              let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
              !Task.isCancelled else { return [] }
        return content.windows.filter { ids.contains($0.windowID) && $0.frame.width > 1 }
    }

    enum CaptureDecision { case capture, skip, retryLater }

    /// A timeout ends the batch so the caller can wait before trying again.
    @discardableResult
    func capture(_ windows: [SCWindow], width: CGFloat = 720,
                 shouldCapture: @escaping @MainActor (CGWindowID) async -> CaptureDecision = { _ in .capture }) async -> Bool {
        let byID = Dictionary(windows.filter { $0.frame.width > 1 }.map { ($0.windowID, $0) },
                              uniquingKeysWith: { first, _ in first })
        return await capture(ids: windows.map(\.windowID), shouldCapture: shouldCapture) { id in
            guard let window = byID[id] else { return nil }
            let cfg = SCStreamConfiguration()
            let scale = width / window.frame.width
            cfg.width = max(1, Int(width))
            cfg.height = max(1, Int(window.frame.height * scale))
            cfg.showsCursor = false
            let filter = SCContentFilter(desktopIndependentWindow: window)
            guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) else { return nil }
            return NSImage(cgImage: image, size: .zero)
        }
    }

    @MainActor func capture(ids: [CGWindowID],
                            shouldCapture: @MainActor (CGWindowID) async -> CaptureDecision,
                            image: (CGWindowID) async -> NSImage?) async -> Bool {
        for id in ids {
            guard !Task.isCancelled else { return false }
            let before = await shouldCapture(id)
            if before == .retryLater { return true }
            guard before == .capture, !Task.isCancelled, let thumbnail = await image(id), !Task.isCancelled else { continue }
            let after = await shouldCapture(id)
            if after == .retryLater { return true }
            if after == .capture, !Task.isCancelled { store(thumbnail, id: id) }
        }
        if !Task.isCancelled { await prune() }
        return false
    }

}


/// Takes a thumbnail the moment a window is minimized (by any means: yellow button, Cmd+M, the bar, show desktop),
/// so minimized windows keep a recent preview. Nothing runs periodically: it is purely event-driven.
final class MinimizeWatcher {
    static let shared = MinimizeWatcher()
    private let registrationQueue = DispatchQueue(label: "local.cala.thumbnails.ax", qos: .utility)
    private let clickQueue = DispatchQueue(label: "local.cala.thumbnails.click", qos: .userInitiated)
    private var observers: [pid_t: AXObserver] = [:]
    private var registering: [pid_t: UUID] = [:]
    private var unsupported = Set<pid_t>()
    private var workspaceObservers: [NSObjectProtocol] = []
    private var mouseMonitor: Any?
    private var run: ModuleCancellation?
    private var captures: [CGWindowID: Task<Void, Never>] = [:]

    func start() {
        guard run == nil else { return }
        let run = ModuleCancellation()
        self.run = run
        let nc = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let self, self.run === run,
                  let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self.watch(app)
        })
        workspaceObservers.append(nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let self, self.run === run,
                  let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self.unwatch(app.processIdentifier)
        })
        // Pressing the yellow button: capture right then, before the click completes and minimizing starts.
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
            guard let self, self.run === run, AXIsProcessTrusted() else { return }
            let p = NSEvent.mouseLocation
            guard let h = NSScreen.screens.first?.frame.height else { return }
            let number = NSWindow.windowNumber(at: p, belowWindowWithWindowNumber: 0)
            guard let clicked = CGWindowID(exactly: number), clicked != 0 else { return }
            self.clickQueue.async { [weak self] in
                guard !run.isCancelled,
                      let windowID = Self.minimizeButtonWindow(at: CGPoint(x: p.x, y: h - p.y), in: clicked) else { return }
                DispatchQueue.main.async {
                    guard let self, self.run === run else { return }
                    self.capture(windowID)
                }
            }
        }
        sync()
    }

    /// The window whose minimize button is at `point` (top-left origin) inside the window `clicked`. Runs off the main
    /// thread, so it asks the owner app and never Cala: macOS serves Accessibility calls to Cala's own windows on the
    /// calling thread, and SwiftUI updating there can keep its lock and freeze the main thread for good. The menu bar is
    /// left out too: macOS sends a question about an icon it hosts there on to the icon's app, which can be Cala.
    static func minimizeButtonWindow(at point: CGPoint, in clicked: CGWindowID) -> CGWindowID? {
        guard let pid = WindowService.ownerBelowMenuBar(of: clicked), pid != getpid() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var el: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &el) == .success, let el else { return nil }
        AXUIElementSetMessagingTimeout(el, 0.25)
        guard (WindowService.attr(el, kAXSubroleAttribute) as? String) == "AXMinimizeButton",
              let win = WindowService.attr(el, kAXWindowAttribute) else { return nil }
        let window = win as! AXUIElement
        AXUIElementSetMessagingTimeout(window, 0.25)
        var id: CGWindowID = 0
        guard _AXUIElementGetWindow(window, &id) == .success, id != 0 else { return nil }
        return id
    }

    func stop() {
        run?.cancel()
        run = nil
        registering.removeAll()
        unsupported.removeAll()
        workspaceObservers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        workspaceObservers.removeAll()
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil
        for pid in Array(observers.keys) { unwatch(pid) }
        captures.values.forEach { $0.cancel() }
        captures.removeAll()
    }

    private func unwatch(_ pid: pid_t) {
        registering[pid] = nil
        unsupported.remove(pid)
        guard let observer = observers.removeValue(forKey: pid) else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }

    private func capture(_ id: CGWindowID, onMinimize: Bool = false) {
        guard let run, captures[id] == nil else { return }
        captures[id] = Task { @MainActor [weak self] in
            let windows = await ThumbCache.shared.scWindows(ids: [id])
            guard !Task.isCancelled else { return }
            await ThumbCache.shared.capture(windows)
            guard let self, self.run === run else { return }
            self.captures[id] = nil
            if onMinimize {
                log("minimized window \(id): thumbnail \(ThumbCache.shared.cached(id) != nil ? "saved" : "NOT captured")")
            }
        }
    }

    /// Watches every regular app (also retried later, in case Accessibility was granted after launch).
    func sync() {
        guard run != nil, AXIsProcessTrusted() else { return }
        for a in NSWorkspace.shared.runningApplications where a.activationPolicy == .regular { watch(a) }
    }

    private func watch(_ app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard let run, observers[pid] == nil, registering[pid] == nil, !unsupported.contains(pid),
              pid != ProcessInfo.processInfo.processIdentifier, AXIsProcessTrusted() else { return }
        let request = UUID()
        registering[pid] = request
        registrationQueue.async { [weak self] in
            guard let self, !run.isCancelled else { return }
            let started = DispatchTime.now()
            let (observer, result) = self.registerObserver(pid: pid)
            #if DEBUG
            let milliseconds = (DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000
            if result == .notificationUnsupported || result == .notImplemented || milliseconds >= 50 {
                log("thumbnails: AX registration pid=\(pid) result=\(result.rawValue) duration=\(milliseconds)ms")
            }
            #endif
            DispatchQueue.main.async {
                guard self.run === run, self.registering[pid] == request else { return }
                self.registering[pid] = nil
                guard !app.isTerminated else { return }
                if let observer {
                    CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
                    self.observers[pid] = observer
                } else if result == .notificationUnsupported || result == .notImplemented {
                    self.unsupported.insert(pid)
                }
            }
        }
    }

    private func registerObserver(pid: pid_t) -> (AXObserver?, AXError) {
        var observer: AXObserver?
        let callback: AXObserverCallback = { _, element, _, context in
            guard let context else { return }
            let watcher = Unmanaged<MinimizeWatcher>.fromOpaque(context).takeUnretainedValue()
            var id: CGWindowID = 0
            guard _AXUIElementGetWindow(element, &id) == .success, id != 0 else { return }
            // Already captured just before minimizing (mouse-down, Cmd+M, the bar)? Keep that one: it is better.
            if let t = ThumbCache.shared.stamps[id], Date().timeIntervalSince(t) < 5 { return }
            watcher.capture(id, onMinimize: true)
        }
        let created = AXObserverCreate(pid, callback, &observer)
        guard created == .success, let observer else { return (nil, created) }
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 0.25)
        let result = AXObserverAddNotification(observer, element, kAXWindowMiniaturizedNotification as CFString,
                                               Unmanaged.passUnretained(self).toOpaque())
        return (result == .success ? observer : nil, result)
    }
}
