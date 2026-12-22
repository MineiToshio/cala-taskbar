import AppKit
import SwiftUI
import Combine

extension NSEvent {
    var isSecondaryPress: Bool {
        type == .rightMouseDown || (type == .leftMouseDown && modifierFlags.contains(.control))
    }

    var screenLocation: NSPoint {
        window?.convertPoint(toScreen: locationInWindow) ?? NSEvent.mouseLocation
    }
}

private func enableBackgroundCursor() {
    typealias MainConnection = @convention(c) () -> Int32
    typealias SetProperty = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32
    guard let handle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY) else { return }
    defer { dlclose(handle) }
    guard let mainSymbol = dlsym(handle, "CGSMainConnectionID"),
          let propertySymbol = dlsym(handle, "CGSSetConnectionProperty") else { return }
    let connection = unsafeBitCast(mainSymbol, to: MainConnection.self)()
    let setProperty = unsafeBitCast(propertySymbol, to: SetProperty.self)
    _ = setProperty(connection, connection, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
}

final class BarPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class BarPresentation: ObservableObject {
    @Published private(set) var shown = false
    var joinOccurrenceID: String?

    func update(shown: Bool) {
        if self.shown != shown { self.shown = shown }
    }
}

final class Bar {
    var screen: NSScreen
    let screenKey: String
    let primary: Bool
    let panel: BarPanel
    let presentation = BarPresentation()
    var frames: [String: CGRect] = [:]
    var hidden = false
    /// systemUptime of the last moment the pointer was on (or revealing) this bar.
    var lastInside = ProcessInfo.processInfo.systemUptime
    /// Reveal / quick-hide state for the bottom edge (EdgeIntent).
    var edge = EdgeIntent.State()

    init(screen: NSScreen, screenKey: String, primary: Bool, model: TaskbarModel, store: ConfigStore) {
        self.screen = screen
        self.screenKey = screenKey
        self.primary = primary
        panel = BarPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                         backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.hidesOnDeactivate = false
        panel.contentView = NSHostingView(rootView: BarView(model: model, store: store, presentation: presentation,
                                                            screenKey: screenKey, legacyScreenKey: screen.key,
                                                            onFrames: { [weak self] in self?.frames = $0 }))
    }
}

final class BarModule: CalaModule {
    let id = ModuleID.bar
    var isRunning: Bool { controller != nil }
    private(set) var controller: BarController?
    weak var tray: TrayModule?
    private let store: ConfigStore

    init(store: ConfigStore) { self.store = store }

    func start() {
        guard controller == nil else { return }
        DockControl.applyOnLaunch(store)
        MenuBarControl.applyOnLaunch(store)
        let controller = BarController(store: store, tray: tray)
        self.controller = controller
        controller.start()
    }

    func stop() {
        guard let controller else { return }
        self.controller = nil
        controller.stop()
        if ModuleRegistry.shared.isShuttingDown {
            DockControl.onQuit(store)
            MenuBarControl.onQuit(store)
        } else {
            DockControl.onBarStop(store)
            MenuBarControl.onBarStop(store)
        }
    }
}

/// A new controller owns each run so results from a previous run cannot update restarted bars.
final class BarController {
    let store: ConfigStore
    let model: TaskbarModel
    private(set) var bars: [Bar] = []
    private var hoverBar: Bar?
    var overlayBar: Bar?
    /// While the flyout is open this bar never auto-hides (PanelPolicy).
    var flyoutBar: Bar?
    private let run: ModuleCancellation
    private let preview: PreviewController
    private weak var tray: TrayModule?
    private var configObserver: AnyCancellable?
    private var screenObserver: NSObjectProtocol?
    private var menuObserver: NSObjectProtocol?
    private var sessionObserver: UUID?
    private var monitors: [Any] = []
    /// Mouse-moved monitors feeding EdgeIntent's push detection; only installed while auto-hide is on.
    private var moveMonitors: [Any] = []
    /// NSEvent.timestamp (systemUptime) of the last mouse press anywhere: a click at the edge never reveals.
    private var lastPressAt: TimeInterval?
    private var lastTick = ProcessInfo.processInfo.systemUptime
    static let edgeConfig = EdgeIntent.Config()
    private var timer: Timer?
    private var screenUpdate: DispatchWorkItem?
    private var dragCleanup: DispatchWorkItem?
    private var desktopTask: Task<Void, Never>?
    private(set) var isRunning = false
    private var lastHover = Date.distantPast
    private var hoverID: String?
    private var lastBadge = Date.distantPast
    private var lastReserve = Date.distantPast
    private var windowsInFlight = false
    private var badgesInFlight = false
    private var failedResizeIDs = Set<CGWindowID>()
    private let reserveQueue = DispatchQueue(label: "local.cala.windows.reserve", qos: .utility)
    private var reserveInFlight = false
    /// Attention glow at the bottom edge while the bar is auto-hidden (see AttentionEdgeCue).
    private lazy var attentionEdge = AttentionEdgeCue { [weak self] in self?.attentionEdgeTargets() ?? [] }

    init(store: ConfigStore, tray: TrayModule?) {
        self.store = store
        self.tray = tray
        let run = ModuleCancellation()
        self.run = run
        model = TaskbarModel(store: store, run: run)
        preview = PreviewController(run: run)
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        rebuildBars()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, self.isRunning else { return }
            self.screenUpdate?.cancel()
            let update = DispatchWorkItem { [weak self] in self?.rebuildBars() }
            self.screenUpdate = update
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: update)
        }
        configObserver = store.$config.receive(on: DispatchQueue.main).sink { [weak self] _ in
            guard let self, self.isRunning else { return }
            self.layoutAll(animated: false)
            self.syncMoveMonitors()
            self.syncAttentionEdge()
        }
        menuObserver = NotificationCenter.default.addObserver(forName: MenuTracking.didEnd, object: nil, queue: .main) { [weak self] _ in
            // Native menus can deliver their action just after closing.
            DispatchQueue.main.async { [weak self] in self?.resumeAfterMenu() }
        }
        sessionObserver = SessionActivity.shared.observe { [weak self] active in
            if active { self?.resumeInput() } else { self?.suspendInput() }
        }
    }

    private func resumeInput() {
        guard isRunning, timer == nil else { return }
        LaunchFeedback.shared.model = model
        model.onConsole = true
        lastBadge = .distantPast
        for bar in bars { bar.presentation.update(shown: !bar.hidden) }
        enableBackgroundCursor()
        lastTick = ProcessInfo.processInfo.systemUptime
        installMonitors()
        syncMoveMonitors()
        AppAttention.shared.start()
        AppMenus.shared.start { [weak self] in self?.model.items.map(\.key) ?? [] }
        syncAttentionEdge()
        timer = Timer.scheduledTimer(withTimeInterval: 0.03, repeats: true) { [weak self] _ in self?.tick() }
    }

    private func syncAttentionEdge() {
        if SessionActivity.shared.isOnConsole && store.config.autoHide && store.config.attentionEdgeCue {
            attentionEdge.start()
        } else {
            attentionEdge.stop()
        }
    }

    private func suspendInput() {
        timer?.invalidate()
        timer = nil
        if model.onConsole { model.onConsole = false }
        model.visibleTrayControls = []
        AppAttention.shared.stop()
        AppMenus.shared.stop()
        attentionEdge.stop()
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        moveMonitors.forEach(NSEvent.removeMonitor)
        moveMonitors.removeAll()
        lastPressAt = nil
        for bar in bars {
            bar.presentation.update(shown: false)
            bar.edge = EdgeIntent.State()
        }
        hoverBar = nil
        hoverID = nil
        model.hovered = nil
        model.trayHover = nil
        model.startHover = false
        model.deskHover = false
        model.updateHover = false
        dragCleanup?.cancel()
        dragCleanup = nil
        pressed = nil; dragging = false
        model.dragID = nil
        trayDrag = nil
        model.trayDragOrder = nil
        preview.hide()
        LaunchFeedback.shared.stopAll()
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        run.cancel()
        SessionActivity.shared.remove(sessionObserver)
        sessionObserver = nil
        suspendInput()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        if let menuObserver { NotificationCenter.default.removeObserver(menuObserver) }
        screenObserver = nil
        menuObserver = nil
        configObserver?.cancel()
        configObserver = nil
        screenUpdate?.cancel()
        screenUpdate = nil
        desktopTask?.cancel()
        desktopTask = nil
        model.teardown()
        preview.stop()
        closeFlyout()
        closeBars()
        hoverBar = nil; overlayBar = nil; pressed = nil; dragging = false
        desktopMinimized.removeAll()
        failedResizeIDs.removeAll()
    }

    private func closeBars() {
        for bar in bars {
            bar.panel.close()
            bar.panel.contentView = nil
        }
        bars.removeAll()
    }

    private func addMonitor(_ mask: NSEvent.EventTypeMask, handler: @escaping (NSEvent) -> NSEvent?) {
        if let token = NSEvent.addLocalMonitorForEvents(matching: mask, handler: handler) { monitors.append(token) }
    }

    /// Global monitors see events sent to other apps; their tokens live in `monitors` with the local ones.
    private func addGlobalMonitor(_ mask: NSEvent.EventTypeMask, handler: @escaping (NSEvent) -> Void) {
        if let token = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: handler) { monitors.append(token) }
    }

    /// Stamped on arrival with systemUptime, the clock EdgeIntent's anchors use, rather than trusting e.timestamp.
    private func notePress(_ e: NSEvent) { lastPressAt = ProcessInfo.processInfo.systemUptime }

    /// Push detection needs every mouse move, not just the 30 ms polls; only while auto-hide is on.
    private func syncMoveMonitors() {
        let want = isRunning && SessionActivity.shared.isOnConsole && store.config.autoHide
        if want == !moveMonitors.isEmpty { return }
        if !want {
            moveMonitors.forEach(NSEvent.removeMonitor)
            moveMonitors.removeAll()
            return
        }
        // Auto-hide just turned on (or the bar started): every bar gets the full delay from now, not an instant hide.
        let now = ProcessInfo.processInfo.systemUptime
        for b in bars { b.lastInside = now }
        if let token = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved, handler: { [weak self] e in self?.noteMove(e) }) {
            moveMonitors.append(token)
        }
        if let token = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved, handler: { [weak self] e in self?.noteMove(e); return e }) {
            moveMonitors.append(token)
        }
    }

    /// O(bars). NSEvent.deltaY for mouse moves is the raw CGEvent kCGMouseEventDeltaY, passed through unflipped
    /// (checked: a CGEvent with kCGMouseEventDeltaY = 5 gives NSEvent.deltaY == 5 while its location is flipped).
    /// CG uses global display coordinates with the origin at the top-left and y growing downward, so a positive
    /// deltaY is a move DOWN. It is the device delta, so it keeps reporting while the cursor is clamped at the edge.
    private func noteMove(_ e: NSEvent) {
        guard isRunning, SessionActivity.shared.isOnConsole, store.config.autoHide, !MenuTracking.isTracking else { return }
        let m = NSEvent.mouseLocation
        let buttons = NSEvent.pressedMouseButtons
        let now = ProcessInfo.processInfo.systemUptime // one clock with the polls (see notePress)
        for (i, b) in bars.enumerated() where b.hidden {
            let f = b.screen.frame
            guard m.x >= f.minX, m.x < f.maxX else { continue }
            let screen = EdgeIntent.Rect(f)
            let others = bars.enumerated().filter { $0.offset != i }.map { EdgeIntent.Rect($0.element.screen.frame) }
            EdgeIntent.noteMove(&b.edge, .init(t: now, x: Double(m.x), y: Double(m.y), dx: Double(e.deltaX), dyDown: Double(e.deltaY)),
                                screen: screen, hardEdge: EdgeIntent.isHardBottom(screen: screen, others: others, x: Double(m.x)),
                                buttons: buttons, Self.edgeConfig)
        }
    }

    private func installMonitors() {
        addGlobalMonitor([.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] e in self?.notePress(e) }
        addMonitor([.leftMouseDown, .rightMouseDown]) { [weak self] e in
            self?.notePress(e)
            guard let self, let bar = self.bars.first(where: { $0.panel === e.window }) else { return e }
            guard !MenuTracking.ownsInput(at: e.timestamp) else { return e }
            // Pressing the bar means it is in use: it gets the normal hide delay, not the quick one.
            bar.edge.engaged = true
            if e.type == .leftMouseDown, !e.isSecondaryPress, self.beginIconPress(e) { return nil }
            self.handleClick(e, at: e.screenLocation)
            return nil
        }
        addMonitor(.otherMouseDown) { [weak self] e in
            self?.notePress(e)
            guard let self, e.buttonNumber == 2 else { return e }
            let m = NSEvent.mouseLocation
            if let panel = self.preview.panel, e.window === panel { self.preview.middleClick(m); return nil }
            guard self.bars.contains(where: { $0.panel === e.window }),
                  let id = self.hitInfo(m)?.id, let item = self.model.items.first(where: { $0.id == id }) else { return e }
            self.preview.commitPeek()
            self.preview.hide()
            if let pid = item.pid { newWindow(pid: pid, run: self.run); self.launchFeedback(item) } else if self.model.click(item) { self.launchFeedback(item) }
            return nil
        }
        addMonitor(.leftMouseDragged) { [weak self] e in
            guard let self, let p = self.pressed else { return e }
            let m = e.screenLocation
            if p.isBeyondClickThreshold(at: m) { self.pressed?.exceededClickThreshold = true }
            if !self.dragging && abs(m.x - p.start.x) > IconPress.threshold {
                self.dragging = true
                self.preview.hide()
                if p.isTray {
                    self.closeFlyout()
                    let order = self.store.config.barTrayIDs.filter(self.trayItemAvailable)
                    self.trayDrag = TrayBarDrag(id: p.id, order: order, frames: p.bar.frames)
                }
                self.model.dragScreen = p.bar.screenKey; self.model.dragID = p.id
            }
            guard self.dragging else { return nil }
            let x = m.x - self.grab - p.bar.panel.frame.minX
            self.model.dragX = min(max(x, 20), p.bar.panel.frame.width - 20)
            if p.isTray {
                if let order = self.trayDrag?.order(at: x), order != self.model.trayDragOrder {
                    self.model.trayDragOrder = order
                }
            } else if let hi = self.hitInfo(m), hi.bar === p.bar, let t = hi.id, t != p.id,
                      self.model.items.contains(where: { $0.id == t }) {
                self.model.move(p.id, to: t)
            }
            return nil
        }
        addMonitor(.leftMouseUp) { [weak self] e in
            guard let self, let p = self.pressed else { return e }
            self.pressed = nil
            if self.dragging {
                self.dragging = false
                let center = p.isTray ? self.finishTrayDrag(bar: p.bar) : nil
                if let x = center ?? p.bar.frames[p.id]?.midX {
                    withAnimation(.easeOut(duration: 0.15)) { self.model.dragX = x }
                }
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.isRunning else { return }
                    self.model.dragID = nil
                }
                self.dragCleanup = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.17, execute: work)
            } else {
                let m = e.screenLocation
                if !p.exceededClickThreshold, !p.isBeyondClickThreshold(at: m),
                   let hit = self.hitInfo(m), hit.bar === p.bar, hit.id == p.id,
                   !p.isTray || (self.store.config.place(p.id) == .bar && self.trayItemAvailable(p.id)) {
                    self.handleClick(p.event, at: m)
                }
            }
            return nil
        }

        addMonitor(.scrollWheel) { [weak self] e in
            guard let self, self.tray?.isRunning == true, self.bars.contains(where: { $0.panel === e.window }),
                  self.hitInfo(NSEvent.mouseLocation)?.id == trayVol else { return e }
            SystemTray.setVolume(self.model.volume + Float(e.scrollingDeltaY) * (e.hasPreciseScrollingDeltas ? 0.004 : 0.03))
            self.model.refreshTray(polling: true)
            return nil
        }
    }

    func rebuildBars() {
        guard isRunning else { return }
        dragCleanup?.cancel()
        pressed = nil; dragging = false
        model.dragID = nil
        trayDrag = nil
        model.trayDragOrder = nil
        hoverBar = nil; overlayBar = nil
        closeBars()
        preview.hide(); closeFlyout()
        let screens = NSScreen.screens
        let keys = ZoneDisplays.keys(for: screens, suffixFirstDuplicate: true)
        bars = screens.enumerated().map { i, sc in
            let key = ZoneDisplays.id(for: sc).flatMap { keys[$0] } ?? sc.key
            return Bar(screen: sc, screenKey: key, primary: i == 0, model: model, store: store)
        }
        layoutAll(animated: false)
        bars.forEach { $0.panel.orderFrontRegardless() }
    }

    func layoutAll(animated: Bool) { bars.forEach { layoutBar($0, animated: animated) } }

    func barFrame(_ b: Bar, hidden: Bool) -> NSRect {
        let f = b.screen.frame
        let h = store.barHeight
        return NSRect(x: f.minX, y: hidden ? f.minY - h : f.minY, width: f.width, height: h)
    }

    private func updatePanelVisibility(_ b: Bar, frame: NSRect, hidden: Bool) {
        let covered = hidden && EdgeIntent.overlapsScreen(EdgeIntent.Rect(frame),
            others: NSScreen.screens.filter { $0.key != b.screen.key }.map { EdgeIntent.Rect($0.frame) })
        b.panel.alphaValue = covered ? 0 : 1
        // Assigning it, even false, makes AppKit stop passing clicks through clear pixels: leave the default alone.
        if b.panel.ignoresMouseEvents != covered { b.panel.ignoresMouseEvents = covered }
    }

    func layoutBar(_ b: Bar, animated: Bool) {
        if b.hidden, !store.config.autoHide {
            b.hidden = false
            lastBadge = .distantPast
        }
        let target = barFrame(b, hidden: b.hidden)
        let hidden = b.hidden
        if !hidden {
            updatePanelVisibility(b, frame: target, hidden: false)
            b.presentation.update(shown: SessionActivity.shared.isOnConsole)
        }
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                b.panel.animator().setFrame(target, display: true)
            } completionHandler: { [weak b] in
                guard hidden, let b, b.hidden, b.panel.frame == target else { return }
                b.presentation.update(shown: false)
            }
            // macOS can stop running window frame animations for a whole login session: the frame never moves
            // and the completion never fires. The bar would then look shown while Cala treats it as hidden
            // and ignores its clicks. Land on the target once the animation should have ended.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self, weak b] in
                guard let self, let b, self.isRunning, self.bars.contains(where: { $0 === b }), b.hidden == hidden else { return }
                let target = self.barFrame(b, hidden: hidden)
                if b.panel.frame != target { b.panel.setFrame(target, display: true) }
                if hidden {
                    self.updatePanelVisibility(b, frame: target, hidden: true)
                    b.presentation.update(shown: false)
                }
            }
        } else {
            b.panel.setFrame(target, display: true)
            if hidden {
                updatePanelVisibility(b, frame: target, hidden: true)
                b.presentation.update(shown: false)
            }
        }
    }

    /// The bar under the mouse and the icon id (nil if over empty bar space).
    func hitInfo(_ m: NSPoint) -> (bar: Bar, id: String?)? {
        for b in bars where !b.hidden && barFrame(b, hidden: false).contains(m) {
            let lx = m.x - b.panel.frame.minX
            let hit = b.frames.first { id, frame in
                (model.trayVisible || !id.hasPrefix("__t_")) && !frame.isEmpty && frame.minX <= lx && lx <= frame.maxX
            }
            return (b, hit?.key)
        }
        return nil
    }

    func iconCenterX(_ b: Bar, _ id: String, fallback: CGFloat) -> CGFloat {
        guard let r = b.frames[id] else { return fallback }
        return b.panel.frame.minX + r.midX
    }

    /// Ghost zoom + pulse on the item's icon (on `bar`, or the bar under the mouse / the first one showing it).
    func launchFeedback(_ item: AppItem, bar: Bar? = nil) {
        let m = NSEvent.mouseLocation
        let shown = bars.filter { !$0.hidden && $0.frames[item.id] != nil }
        guard let b = bar ?? shown.first(where: { $0.screen.frame.contains(m) }) ?? shown.first,
              let r = b.frames[item.id] else { return }
        let f = b.panel.frame
        let center = NSPoint(x: f.minX + r.midX, y: f.maxY - r.midY)
        LaunchFeedback.shared.play(item, center: center, size: CGFloat(store.config.iconSize))
    }

    private struct IconPress {
        static let threshold: CGFloat = 5
        let id: String
        let bar: Bar
        let start: NSPoint
        let event: NSEvent
        let isTray: Bool
        var exceededClickThreshold = false

        func isBeyondClickThreshold(at point: NSPoint) -> Bool {
            hypot(point.x - start.x, point.y - start.y) > Self.threshold
        }
    }

    private var pressed: IconPress?
    private var dragging = false
    private var grab: CGFloat = 0
    private var trayDrag: TrayBarDrag?

    // Wait for mouse-up on draggable icons so an ordinary press still clicks.
    private func beginIconPress(_ event: NSEvent) -> Bool {
        let mouse = event.screenLocation
        guard let hit = hitInfo(mouse), let id = hit.id else { return false }
        let isTray = store.config.barTrayIDs.contains(id)
        guard isTray || model.items.contains(where: { $0.id == id }) else { return false }
        dragCleanup?.cancel()
        model.dragID = nil
        pressed = IconPress(id: id, bar: hit.bar, start: mouse, event: event, isTray: isTray)
        grab = mouse.x - iconCenterX(hit.bar, id, fallback: mouse.x)
        dragging = false
        return true
    }

    private func trayItemAvailable(_ id: String) -> Bool {
        if id == trayMail { return MainActor.assumeIsolated { !MailService.shared.accounts.isEmpty } }
        if id == trayDocker { return MainActor.assumeIsolated { DockerService.shared.available } }
        return model.trayAvailable(id)
    }

    private func finishTrayDrag(bar: Bar) -> CGFloat? {
        defer {
            trayDrag = nil
            model.trayDragOrder = nil
        }
        guard model.trayVisible, let drag = trayDrag, let order = model.trayDragOrder else { return nil }
        var config = store.config
        let currentOrder = config.barTrayIDs.filter { bar.frames[$0]?.isEmpty == false && trayItemAvailable($0) }
        guard currentOrder.contains(drag.id) else { return nil }
        let savedOrder = savingTrayBarOrder(config.trayOrder, configuredOrder: config.orderedTrayIDs,
                                           currentBarOrder: currentOrder, dragOrder: order)
        if savedOrder != config.trayOrder {
            config.trayOrder = savedOrder
            store.config = config
        }
        return Set(currentOrder) == Set(order) ? drag.restingCenter(in: order) : nil
    }

    private func tick() {
        guard isRunning, SessionActivity.shared.isOnConsole, !MenuTracking.isTracking else { return }
        let m = NSEvent.mouseLocation
        let flyout = tray?.flyout
        let overFlyout = flyout?.contains(m) == true
        let overPreview = preview.contains(m) || overFlyout
        if store.config.autoHide {
            let now = ProcessInfo.processInfo.systemUptime
            let dt = min(max(now - lastTick, 0), 0.1)
            let cfg = Self.edgeConfig
            let buttons = NSEvent.pressedMouseButtons
            let rects = bars.map { EdgeIntent.Rect($0.screen.frame) }
            for (i, b) in bars.enumerated() {
                let f = rects[i]
                let overBar = !b.hidden && barFrame(b, hidden: false).contains(m)
                // One rule for every tray panel: while one is open on this bar the bar stays, wherever the pointer is.
                // Refreshing lastInside also gives the usual 0.5 s delay from the moment the panel closes.
                // Reordering an icon on this bar also keeps it out, so it cannot slide away mid-drag.
                let pinned = PanelPolicy.keepsBarVisible(panelOpen: flyout?.isVisible == true, panelBarIsThisBar: flyoutBar === b)
                    || (dragging && pressed?.bar === b)
                if overBar { EdgeIntent.noteInside(&b.edge, dt: dt, cfg) }
                if pinned { b.edge.engaged = true }
                // Touching the edge alone no longer reveals: the pointer has to rest there or push down (EdgeIntent).
                // Drags never reveal: the bar has no drop target.
                var others = rects
                others.remove(at: i)
                let wants = b.hidden && EdgeIntent.reveal(&b.edge, .init(
                    now: now, x: Double(m.x), y: Double(m.y), screen: f,
                    hardEdge: EdgeIntent.isHardBottom(screen: f, others: others, x: Double(m.x)),
                    buttons: buttons, dragSession: false, dropTargets: false, lastPressAt: lastPressAt), cfg)
                let near = overBar || (overPreview && overlayBar === b)
                if near || pinned || wants {
                    b.lastInside = now
                    if b.hidden {
                        b.hidden = false
                        lastBadge = .distantPast
                        EdgeIntent.didShow(&b.edge, now: now)
                        layoutBar(b, animated: true)
                    }
                } else if PanelPolicy.barShouldHide(autoHide: true, barHidden: b.hidden, pointerNearBar: near, panelPinsBar: pinned,
                                                    secondsSinceInside: now - b.lastInside, delay: EdgeIntent.hideDelay(b.edge, cfg)) {
                    b.hidden = true
                    EdgeIntent.didHide(&b.edge)
                    if overlayBar === b { preview.hide() }
                    layoutBar(b, animated: true)
                }
            }
            lastTick = now
        }

        // Hover in More comes from here, like the bar's icons, so it follows the pointer without lag.
        let moreHover = overFlyout && flyout?.kind == trayMore && !FlyoutPointer.grabbing ? flyout?.moreItem(atScreen: m) : nil
        if let flyout, flyout.fm.moreHover != moreHover { flyout.fm.moreHover = moreHover }

        let hi = hitInfo(m)
        // Our panels never become key, so the cursor has to be set by hand.
        if dragging {
            NSCursor.closedHand.set()
        } else if overFlyout {
            // Mail keeps its own cursor. Elsewhere the hand shows only over what you can click.
            if flyout?.kind != trayMail {
                (FlyoutPointer.grabbing ? NSCursor.closedHand
                    : FlyoutPointer.over != nil || moreHover != nil ? NSCursor.pointingHand : NSCursor.arrow).set()
            }
        } else if overPreview {
            NSCursor.pointingHand.set()
        } else if let hi {
            (hi.id != nil ? NSCursor.pointingHand : NSCursor.arrow).set()
        }

        let id = hi?.id
        if id != hoverID || hi?.bar !== hoverBar {
            hoverID = id
            hoverBar = hi?.bar
            model.hoverSince = Date()
            model.startHover = (id == startID)
            model.deskHover = (id == deskID)
            model.updateHover = (id == updateID)
            model.trayHover = (id?.hasPrefix("__t_") == true) ? id : nil
            model.hovered = model.items.first { $0.id == id }
        }
        if dragging || model.dragID != nil { model.hovered = nil }
        if PanelPolicy.keepsPreviewVisible(overAppIcon: model.hovered != nil, overPreview: overPreview) { lastHover = Date() }

        if let h = model.hovered, let b = hoverBar {
            if preview.shownID != h.id || overlayBar !== b,
               Date().timeIntervalSince(model.hoverSince) >= store.config.previewDelay {
                overlayBar = b
                preview.show(item: h, barTop: barFrame(b, hidden: false).maxY, mouseX: iconCenterX(b, h.id, fallback: m.x), screen: b.screen)
            }
        } else if preview.isVisible, !overPreview, Date().timeIntervalSince(lastHover) > 0.3 {
            preview.hide()
        }

        tray?.tick()
        // Also while the pointer is near a hidden bar's edge, so the bar slides in with current badges and indicators.
        let barNeeded = bars.contains {
            let f = $0.screen.frame
            return !$0.hidden || (m.x >= f.minX && m.x < f.maxX && m.y >= f.minY && m.y < f.minY + 200)
        }
        if barNeeded, Date().timeIntervalSince(lastBadge) > 2,
           !windowsInFlight || !badgesInFlight {
            lastBadge = Date()
            if !windowsInFlight {
                windowsInFlight = true
                let pids = Set(model.items.compactMap(\.pid))
                let ownPID = ProcessInfo.processInfo.processIdentifier
                let ownWindowless = pids.contains(ownPID) && TaskbarModel.ownWindows().isEmpty
                DispatchQueue.global(qos: .utility).async { [weak self, run] in
                    var none = Set<pid_t>()
                    if !run.isCancelled, AXIsProcessTrusted() {
                        if ownWindowless { none.insert(ownPID) }
                        for pid in pids where pid != ownPID {
                            guard !run.isCancelled else { return }
                            if !WindowService.hasWindow(for: pid, run: run) { none.insert(pid) }
                        }
                    }
                    let windowless = none
                    DispatchQueue.main.async {
                        guard let self, self.isRunning else { return }
                        self.windowsInFlight = false
                        guard !MenuTracking.isTracking else { return }
                        if self.model.windowless != windowless { self.model.windowless = windowless }
                    }
                }
            }
            if !badgesInFlight {
                badgesInFlight = true
                model.beginBadgePoll()
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    let b = DockBadges.read()
                    DispatchQueue.main.async {
                        guard let self, self.isRunning else { return }
                        self.badgesInFlight = false
                        guard !MenuTracking.isTracking else { return }
                        self.model.updateBadges(b)
                    }
                }
            }
        }
        if Date().timeIntervalSince(lastReserve) > 0.6 { lastReserve = Date(); reserveSpace() }
    }

    private func handleClick(_ e: NSEvent, at point: NSPoint) {
        guard let hi = hitInfo(point) else { return }
        let id = hi.id, bar = hi.bar
        if !e.isSecondaryPress, id == startID || id == deskID || model.items.contains(where: { $0.id == id }) {
            preview.commitPeek()
        }
        preview.hide()
        if let id, id.hasPrefix("__t_") {
            if e.isSecondaryPress { showTrayMenu(id, bar: bar, event: e) }
            else { trayClick(id, bar: bar) }
            return
        }
        closeFlyout()
        let item = model.items.first { $0.id == id }
        if e.isSecondaryPress {
            let menu = item.map(itemMenu) ?? settingsMenu()
            popUpContextMenu(menu, event: e, view: bar.panel.contentView, frame: id.flatMap { bar.frames[$0] },
                             origin: item == nil ? .barSettings : .barApp)
            bar.lastInside = ProcessInfo.processInfo.systemUptime
        } else if id == updateID {
            UpdateWindowController.shared.show()
        } else if id == deskID {
            toggleDesktop()
        } else if id == startID {
            openAppLauncher()
        } else if let item {
            if e.modifierFlags.contains(.shift), let pid = item.pid { newWindow(pid: pid, run: run); launchFeedback(item, bar: bar) }
            else if model.click(item) { launchFeedback(item, bar: bar) }
        }
    }

    func trayClick(_ id: String, bar: Bar) {
        guard isRunning, bars.contains(where: { $0 === bar }) else { return }
        tray?.click(id, bar: bar, controller: self)
    }

    func closeFlyout() {
        tray?.flyout?.hide()
        flyoutBar = nil
    }

    /// Windows minimized by "show desktop", and the app that was in front, so a second click restores them.
    var desktopMinimized: [WinRef] = []
    var desktopFront: pid_t?
    var desktopInProgress = false

    func toggleDesktop() {
        guard isRunning, !desktopInProgress else { return }
        desktopInProgress = true
        // Default action: minimize every visible window of every regular app (thumbnails first).
        let me = ProcessInfo.processInfo.processIdentifier
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let pids = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.processIdentifier != me && !$0.isHidden
        }.map(\.processIdentifier)
        desktopTask = Task { @MainActor [weak self, run] in
            let candidates = await Task.detached(priority: .userInitiated) {
                pids.flatMap { WindowService.windows(for: $0, run: run) }.filter { !$0.minimized && $0.ax != nil }
            }.value
            guard !Task.isCancelled, let self, self.isRunning else { return }
            defer { self.desktopInProgress = false; self.desktopTask = nil }
            await WindowService.snapshot(candidates.map(\.id))
            guard !Task.isCancelled else { return }
            let done = await Task.detached(priority: .userInitiated) {
                candidates.filter { w in
                    guard !run.isCancelled, let ax = w.ax else { return false }
                    return AXUIElementSetAttributeValue(ax, kAXMinimizedAttribute as CFString, kCFBooleanTrue) == .success
                }
            }.value
            guard !Task.isCancelled else { return }
            if !done.isEmpty {
                if self.desktopMinimized.isEmpty { self.desktopFront = front }
                let recorded = Set(self.desktopMinimized.map(\.id))
                self.desktopMinimized += done.filter { !recorded.contains($0.id) }
                log("desktop: minimized \(done.count) windows")
                return
            }
            // Nothing left to minimize: the desktop is already clear, so bring back what the last click minimized.
            let wins = self.desktopMinimized
            let remaining = await Task.detached(priority: .userInitiated) {
                wins.filter { w in
                    guard !run.isCancelled, let ax = w.ax else { return false }
                    let result = AXUIElementSetAttributeValue(ax, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                    return result != .success && result != .invalidUIElement
                }
            }.value
            guard !Task.isCancelled else { return }
            self.desktopMinimized = remaining
            if let pid = self.desktopFront, let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated {
                bringFront(app)
            }
            if self.desktopMinimized.isEmpty { self.desktopFront = nil }
            log("desktop: restored \(wins.count - self.desktopMinimized.count) windows")
        }
    }

    /// With the bar always visible, keep the front window from sliding under it (main screen only).
    func reserveSpace() {
        guard !reserveInFlight, !store.config.autoHide, let pb = bars.first(where: { $0.primary }), !pb.hidden,
              NSEvent.pressedMouseButtons == 0,
              let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let first = NSScreen.screens.first else { return }
        let pid = app.processIdentifier
        let primary = first.frame
        let barTop = primary.height - store.barHeight
        reserveInFlight = true
        let queue = reserveQueue
        queue.async { [weak self, run] in
            let proposal: (AXUIElement, CGWindowID, CGRect)? = {
                guard !run.isCancelled, let w = WindowService.focusedWindow(pid: pid), !WindowService.isFullScreen(w),
                      let f = WindowService.frame(w), f.minX >= primary.minX - 5, f.minX < primary.maxX,
                      f.maxY > barTop + 1, f.minY < barTop - 120 else { return nil }
                var id: CGWindowID = 0
                guard _AXUIElementGetWindow(w, &id) == .success, id != 0 else { return nil }
                return (w, id, f)
            }()
            DispatchQueue.main.async {
                guard let self else { return }
                self.reserveInFlight = false
                guard let (w, id, f) = proposal, self.isRunning, self.model.onConsole,
                      !self.store.config.autoHide, NSEvent.pressedMouseButtons == 0,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                      NSScreen.screens.first?.frame == primary, primary.height - self.store.barHeight == barTop,
                      self.failedResizeIDs.insert(id).inserted else { return }
                let height = barTop - f.minY
                queue.async {
                    guard !run.isCancelled else { return }
                    WindowService.setHeight(w, height, width: f.width)
                    queue.asyncAfter(deadline: .now() + 0.15) {
                        guard !run.isCancelled, let resized = WindowService.frame(w),
                              abs(resized.height - height) <= 1 else { return }
                        DispatchQueue.main.async { _ = self.failedResizeIDs.remove(id) }
                    }
                }
            }
        }
    }

    /// The menu tracks with Cala inactive when another app is in front. Cala does not request activation for it:
    /// an agent app with nonactivating panels is not granted cooperative activation, and a request granted late
    /// lands while the menu tracks or after it closed.
    private func popUpContextMenu(_ menu: NSMenu, event: NSEvent, view: NSView?, frame: CGRect?, origin: MenuOrigin) {
        guard let view, let sourceWindow = view.window, sourceWindow === event.window else { return }
        preview.finishPeekBeforeMenu()
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        menu.popUpAbove(frame.map(view.rectFromTop) ?? view.bounds, in: view, event: event, origin: origin)
        resumeAfterMenu()
    }

    private func resumeAfterMenu() {
        guard isRunning, !MenuTracking.isTracking else { return }
        model.resumeDeferredRebuild()
        tray?.flyout?.resumeDeferredRefit()
    }

    func showTrayMenu(_ id: String, bar: Bar, event: NSEvent, from flyout: FlyoutController? = nil) {
        guard isRunning, !MenuTracking.isTracking, bars.contains(where: { $0 === bar }) else { return }
        // Native tracking can consume the button-up that finishes the grid's drag gesture.
        if flyout != nil && FlyoutPointer.grabbing { return }
        let previousHover = model.trayHover
        if let flyout {
            flyout.fm.moreMenuItem = id
        } else {
            closeFlyout()
            model.trayHover = id
        }

        // Apply placement only once AppKit has finished tracking, so the source grid stays put throughout.
        var destination: TrayPlace?
        var settings: SettingsPane?
        let menu: NSMenu
        if id == trayJoin {
            menu = joinMenu(bar: bar) { settings = .calendar }
        } else if TrayItems.info(id) != nil {
            menu = trayMenu(id, settings: { settings = .tray }, move: { destination = $0 })
        } else {
            menu = settingsMenu()
        }
        let view = flyout == nil ? bar.panel.contentView : flyout?.panel.contentView
        let frame = flyout == nil ? bar.frames[id] : flyout?.trayHoverFrame(for: id)
        popUpContextMenu(menu, event: event, view: view, frame: frame, origin: flyout == nil ? .barTray : .more)
        if let settings {
            if settings == .tray { closeFlyout() }
            SettingsWindowController.shared.show(pane: settings)
        }
        bar.lastInside = ProcessInfo.processInfo.systemUptime
        if let destination { moveTrayItem(id, to: destination) }
        if let flyout {
            if flyout.finishMoreMenu() { closeFlyout() }
        } else if isRunning {
            model.trayHover = previousHover
        }
    }

    private func joinMenu(bar: Bar, settings: @escaping () -> Void) -> NSMenu {
        let menu = NSMenu()
        if let e = CalendarLogic.joinCandidate(CalendarService.shared.events, now: Date(), preferredID: bar.presentation.joinOccurrenceID) {
            menu.addItem(BlockItem(calendarText("Hide for this meeting", "Ocultar en esta reunión")) {
                JoinDismissals.shared.dismiss(e.id)
            })
            menu.addItem(.separator())
        }
        menu.addItem(BlockItem(tx("Calendar settings…", "Configurar calendario…"), settings))
        return menu
    }

    private func trayMenu(_ id: String, settings: @escaping () -> Void, move: @escaping (TrayPlace) -> Void) -> NSMenu {
        let menu = NSMenu()
        for place in store.config.place(id).menuDestinations {
            let title: String
            switch place {
            case .bar: title = tx("Move to bar", "Mover a la barra")
            case .more: title = tx("Move to More", "Mover a Más")
            case .hidden: title = tx("Hide", "Ocultar")
            }
            menu.addItem(BlockItem(title) { move(place) })
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        menu.addItem(BlockItem(tx("Tray settings…", "Configurar bandeja…"), settings))
        return menu
    }

    private func moveTrayItem(_ id: String, to place: TrayPlace) {
        var config = store.config
        guard isRunning, config.place(id).menuDestinations.contains(place) else { return }
        let ids = config.orderedTrayIDs
        let groups = TrayPlace.allCases.map { group in
            TrayItemGroup(place: group, items: ids.filter { config.place($0) == group })
        }
        guard let destination = groups.first(where: { $0.place == place }),
              let updated = movingTrayItem(id, to: place, at: destination.items.count, in: groups,
                                           savedLayout: config.trayLayout, savedOrder: config.trayOrder) else { return }
        config.trayLayout = updated.layout
        config.trayOrder = updated.order
        store.config = config
    }

    func itemMenu(_ item: AppItem) -> NSMenu {
        let menu = NSMenu()
        if let update = UpdateWindowController.menuItem() { menu.addItem(update) }
        if item.pid != ProcessInfo.processInfo.processIdentifier {
            AppMenus.shared.populate(menu, item: item, run: run) { [weak self] in self?.launchFeedback(item) }
        }
        if item.pid == nil, let url = item.url {
            menu.addItem(BlockItem(tx("Open", "Abrir")) { [weak self] in
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
                self?.launchFeedback(item)
            })
        }
        if item.pid != ProcessInfo.processInfo.processIdentifier {
            menu.addItem(BlockItem(item.pinned ? tx("Unpin from bar", "Desanclar de la barra") : tx("Pin to bar", "Anclar a la barra")) { [weak self] in
                guard let self, self.isRunning else { return }
                self.model.togglePin(item)
            })
        }
        if let url = item.url {
            menu.addItem(BlockItem(tx("Show in Finder", "Mostrar en Finder")) { NSWorkspace.shared.activateFileViewerSelecting([url]) })
        }
        if let pid = item.pid, pid == ProcessInfo.processInfo.processIdentifier {
            if !TaskbarModel.ownWindows().isEmpty {
                menu.addItem(.separator())
                menu.addItem(BlockItem(calendarText("Close windows", "Cerrar ventanas")) {
                    for window in TaskbarModel.ownWindows() {
                        if window.isMiniaturized { window.close() }
                        else { window.performClose(nil) }
                    }
                })
            }
        } else if let pid = item.pid {
            menu.addItem(.separator())
            menu.addItem(BlockItem(calendarText("Close all windows", "Cerrar todas las ventanas")) { [run] in
                WindowService.closeAll(pid: pid, run: run)
            })
            if let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular,
               !["com.apple.finder", "com.apple.dock"].contains(app.bundleIdentifier?.lowercased() ?? "") {
                menu.addItem(BlockItem(calendarText("Quit \(item.name)", "Salir de \(item.name)")) {
                    app.terminate()
                })
            }
        }
        return menu
    }

    func settingsMenu() -> NSMenu {
        let menu = NSMenu()
        if let update = UpdateWindowController.menuItem() { menu.addItem(update) }
        menu.addItem(BlockItem(tx("Hide bar automatically", "Ocultar barra automáticamente"), checked: store.config.autoHide) { [store] in
            store.config.autoHide.toggle()
        })
        let themes = NSMenu()
        for t in BarTheme.all {
            themes.addItem(BlockItem(t.name, checked: store.config.theme == t.id) { [store] in store.config.theme = t.id })
        }
        let themeItem = NSMenuItem(title: tx("Theme", "Tema"), action: nil, keyEquivalent: "")
        themeItem.submenu = themes
        menu.addItem(themeItem)
        let trans = NSMenu()
        for (label, v) in [(tx("None", "Ninguna"), 1.0), (tx("Light", "Ligera"), 0.82), (tx("Medium", "Media"), 0.62), (tx("High", "Alta"), 0.42), (tx("Very high", "Muy alta"), 0.22)] {
            trans.addItem(BlockItem(label, checked: abs(store.config.barOpacity - v) < 0.01) { [store] in store.config.barOpacity = v })
        }
        let transItem = NSMenuItem(title: tx("Transparency", "Transparencia"), action: nil, keyEquivalent: "")
        transItem.submenu = trans
        menu.addItem(transItem)
        menu.addItem(.separator())
        menu.addItem(BlockItem(tx("Settings…", "Configuración…")) { SettingsWindowController.shared.show() })
        menu.addItem(BlockItem(tx("Report a Problem…", "Reportar un problema…")) { FeedbackWindowController.shared.show() })
        return menu
    }

}

extension EdgeIntent.Rect {
    init(_ r: CGRect) { self.init(minX: Double(r.minX), minY: Double(r.minY), maxX: Double(r.maxX), maxY: Double(r.maxY)) }
}

extension BarController {
    /// One glow per hidden bar and app wanting attention, under where its icon sits. Nothing while the bar shows:
    /// the icon itself carries the cue then.
    func attentionEdgeTargets() -> [AttentionEdgeCue.Target] {
        guard isRunning, store.config.autoHide, store.config.attentionEdgeCue else { return [] }
        let pids = AppAttention.shared.pids
        let items = model.items.filter { $0.pid.map(pids.contains) ?? false }
        return bars.filter(\.hidden).flatMap { b in
            items.compactMap { item in
                guard let frame = b.frames[item.id], !frame.isEmpty else { return nil }
                return AttentionEdgeCue.Target(screen: b.screen.frame, x: b.panel.frame.minX + frame.midX)
            }
        }
    }
}
