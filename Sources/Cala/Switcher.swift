import SwiftUI
import AppKit
import Combine
import os

// MARK: - UI

final class SwitcherModel: ObservableObject {
    /// Everything collected; `windows` is what the current search shows.
    @Published var all: [WinRef] = []
    @Published var windows: [WinRef] = []
    @Published var query = ""
    /// Once true, letters (including W/Q/M) go to the search instead of acting on the selection.
    @Published var searching = false
    @Published var images: [CGWindowID: NSImage] = [:]
    @Published var selected = 0
    var icons: [pid_t: NSImage] = [:]
    var onPick: ((Int) -> Void)?

    func deliver(_ list: [WinRef], backwards: Bool) {
        all = list
        if query.isEmpty {
            windows = list
            selected = list.count > 1 ? (backwards ? list.count - 1 : 1) : 0
        } else {
            refilter()
        }
    }

    func refilter(keeping id: CGWindowID? = nil) {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        windows = q.isEmpty ? all : all.filter {
            $0.title.lowercased().contains(q) || (appNames[$0.pid]?.lowercased().contains(q) ?? false)
        }
        if let id, let i = windows.firstIndex(where: { $0.id == id }) { selected = i }
        else { selected = 0 }
    }
    var appNames: [pid_t: String] = [:]
}

struct SwitcherCard: View {
    @Environment(\.themeAccent) private var accent
    let w: WinRef
    let image: NSImage?
    let icon: NSImage?
    let selected: Bool
    var width: CGFloat = SwitcherLayout.maxCardWidth

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if let icon { Image(nsImage: icon).resizable().frame(width: 18, height: 18) }
                Text(w.title.isEmpty ? tx("Untitled", "Sin título") : w.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                Spacer(minLength: 0)
            }
            .frame(width: width)
            ZStack {
                if let image { Image(nsImage: image).resizable().scaledToFit().opacity(w.minimized ? 0.55 : 1) }
                else if let icon { Image(nsImage: icon).resizable().frame(width: 36, height: 36).opacity(0.45) }
            }
            .frame(width: width, height: width * SwitcherLayout.aspect)
            .background(Color.black.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 7))
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 11).fill(selected ? accent.opacity(0.25) : Color.clear))
        .overlay(RoundedRectangle(cornerRadius: 11).stroke(accent, lineWidth: selected ? 2.5 : 0))
        .contentShape(Rectangle())
    }
}

/// Card sizing: big previews, shrunk only as far as needed to keep the grid inside the screen.
enum SwitcherLayout {
    static let maxCardWidth: CGFloat = 360
    static let aspect: CGFloat = 0.625
    static let chrome: CGFloat = 16 + 6 + 18   // card padding + header spacing + header height
    static let footer: CGFloat = 34
    static let gap: CGFloat = 8

    static func layout(count n: Int, screen: CGSize) -> (cols: Int, width: CGFloat) {
        let count = max(n, 1)
        let availW = screen.width * 0.92 - 28, availH = screen.height * 0.85 - 28 - footer
        var best: (cols: Int, width: CGFloat) = (1, 0)
        for cols in 1...min(count, 6) {
            let rows = (count + cols - 1) / cols
            let byW = (availW - CGFloat(cols - 1) * gap) / CGFloat(cols) - 16
            let byH = (availH - CGFloat(rows - 1) * gap) / CGFloat(rows) - chrome - 16 + 16
            let w = min(maxCardWidth, byW, byH / aspect)
            if w > best.width || (w == best.width && cols > best.cols) { best = (cols, w) }
        }
        return best.width > 0 ? best : (1, 120)
    }
}

struct SwitcherView: View {
    @ObservedObject var sm: SwitcherModel
    var body: some View {
        let size = (NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main)?.frame.size ?? CGSize(width: 1440, height: 900)
        let lay = SwitcherLayout.layout(count: sm.windows.count, screen: size)
        let cols = Array(repeating: GridItem(.fixed(lay.width + 16), spacing: SwitcherLayout.gap), count: lay.cols)
        LazyVGrid(columns: cols, spacing: SwitcherLayout.gap) {
            ForEach(Array(sm.windows.enumerated()), id: \.offset) { i, w in
                SwitcherCard(w: w, image: sm.images[w.id], icon: sm.icons[w.pid], selected: i == sm.selected, width: lay.width)
                    .onTapGesture { sm.onPick?(i) }
            }
        }
        .padding(14)
        .padding(.bottom, SwitcherLayout.footer)
        .overlay(alignment: .bottom) { SwitcherFooter(sm: sm).padding(.bottom, 10).padding(.horizontal, 14) }
        .themedPopup()
        .fixedSize()
    }
}

struct SwitcherFooter: View {
    @ObservedObject var sm: SwitcherModel
    var body: some View {
        HStack(spacing: 8) {
            if sm.searching || !sm.query.isEmpty {
                Image(systemName: "magnifyingglass").font(.system(size: 11))
                Text(sm.query.isEmpty ? tx("Type to search…", "Escribe para buscar…") : sm.query).font(.system(size: 12, weight: .medium))
                if sm.windows.isEmpty { Text(tx("No matches", "Sin resultados")).font(.system(size: 11)).opacity(0.6) }
            } else {
                Text(tx("W close · Q quit app · M minimize/restore · type to search", "W cerrar · Q salir de la app · M minimizar/restaurar · escribe para buscar"))
                    .font(.system(size: 11)).opacity(0.6)
            }
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .center)
    }
}

// MARK: - Controller + key interception

/// Window switcher (Option+Tab, optionally Cmd+Tab): one card per WINDOW, not per app.
final class WindowSwitcher: CalaModule, ObservableObject {
    static let shared = WindowSwitcher()
    let sm = SwitcherModel()
    let id = ModuleID.switcher
    private(set) var isRunning = false
    private var retryTimer: Timer?
    private var sessionObserver: UUID?
    private var frontObserver: NSObjectProtocol?
    private var layoutObserver: NSObjectProtocol?
    private var configObserver: AnyCancellable?
    private var run: ModuleCancellation?
    private var panel: NSPanel?
    private var captureTask: Task<Void, Never>?
    @Published private(set) var keyTapReady = false
    private var tapRun: ModuleCancellation?
    private var tap: SessionEventTap?
    private var keys: OSAllocatedUnfairLock<SwitcherKeys>?
    private var generation = UUID()
    private var collecting = false
    private var pendingMove = 0
    private var pendingCommit = false
    private var collectionInFlight = false
    private var queuedBegin: Bool?
    private(set) var active = false

    private init() {
        sm.onPick = { [weak self] i in self?.sm.selected = i; self?.commit() }
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        sessionObserver = SessionActivity.shared.observe { [weak self] active in
            if active { self?.resumeInput() } else { self?.suspendInput() }
        }
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        SessionActivity.shared.remove(sessionObserver)
        sessionObserver = nil
        suspendInput()
        panel?.close()
        panel?.contentView = nil
        panel = nil
        sm.all = []; sm.windows = []; sm.images = [:]; sm.appNames = [:]; sm.icons = [:]
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.installPopupContent(NSHostingView(rootView: SwitcherView(sm: sm)))
        return panel
    }

    private func resumeInput() {
        guard run == nil else { return }
        run = ModuleCancellation()
        let keys = OSAllocatedUnfairLock(initialState: SwitcherKeys())
        self.keys = keys
        configObserver = ConfigStore.shared.$config.map(\.switcherReplaceCmdTab).removeDuplicates()
            .sink { replace in keys.withLock { $0.replaceCmdTab = replace } }
        let center = NSWorkspace.shared.notificationCenter
        frontObserver = center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { _ in
            Self.updateFrontPID(keys)
        }
        Self.updateFrontPID(keys)
        layoutObserver = DistributedNotificationCenter.default().addObserver(forName: Keyboard.changed, object: nil, queue: .main) { _ in
            Self.updateKeyMap(keys)
        }
        Self.updateKeyMap(keys)
        ensureTap()
        retryTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.ensureTap() }
    }

    private static func updateFrontPID(_ keys: OSAllocatedUnfairLock<SwitcherKeys>) {
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let externalPID = pid == getpid() ? nil : pid
        keys.withLock { $0.frontPID = externalPID }
    }

    /// The tap thread translates typed keys with this copy. Without a new key map, the last one stays.
    private static func updateKeyMap(_ keys: OSAllocatedUnfairLock<SwitcherKeys>) {
        guard let keyMap = Keyboard.keyMap().map(SwitcherKeyMap.init) else { return }
        keys.withLock { $0.keyMap = keyMap }
    }

    private func suspendInput() {
        run?.cancel()
        run = nil
        retryTimer?.invalidate()
        retryTimer = nil
        configObserver = nil
        if let frontObserver { NSWorkspace.shared.notificationCenter.removeObserver(frontObserver) }
        frontObserver = nil
        if let layoutObserver { DistributedNotificationCenter.default().removeObserver(layoutObserver) }
        layoutObserver = nil
        removeTap()
        keys = nil
    }

    private func removeTap() {
        tapRun?.cancel()
        tapRun = nil
        tap?.stop()
        tap = nil
        keys?.withLock { $0.reset() }
        cancelPresentation()
        if keyTapReady { keyTapReady = false }
    }

    /// Retries when Accessibility is granted or the tap is invalidated.
    private func ensureTap() {
        guard run != nil, let keys, SessionActivity.shared.isOnConsole else { return }
        guard AXIsProcessTrusted() else {
            if tap != nil { removeTap() }
            return
        }
        if let tap, !tap.setupFinished || tap.isEnabled { return }
        if tap != nil { removeTap() }
        let installation = ModuleCancellation()
        tapRun = installation
        let mask: CGEventMask = [CGEventType.keyDown, .keyUp, .flagsChanged].reduce(0) { $0 | (1 << $1.rawValue) }
        // Cmd+Tab is a WindowServer symbolic hotkey owned by the Dock. Until 1.5.4 this tap sat at the HID placement, ahead
        // of hotkey matching; keep it there so Cmd+Tab never reaches the Dock. SessionActivity removes it off console.
        tap = SessionEventTap(name: "Cala.switcher.tap", location: .cghidEventTap, options: .defaultTap, mask: mask, handle: { [weak self] type, event in
            guard event.getIntegerValueField(.eventSourceUserData) != Self.repostMarker else { return false }
            let (swallow, command): (Bool, SwitcherKeys.Command?) = keys.withLock { keys in
                installation.isCancelled ? (false, nil) : keys.handle(type, event)
            }
            if case .minimize(let pid) = command {
                DispatchQueue.global(qos: .userInitiated).async { Self.minimizeFocusedWindow(pid: pid, cancel: installation) }
            } else if let command {
                DispatchQueue.main.async {
                    guard let self, self.tapRun === installation, SessionActivity.shared.isOnConsole else { return }
                    self.perform(command)
                }
            }
            return swallow
        }, onDisabled: { [weak self] in
            keys.withLock { if !installation.isCancelled { $0.reset() } }
            DispatchQueue.main.async {
                guard let self, self.tapRun === installation else { return }
                self.cancelPresentation()
                self.refreshTapReadiness()
            }
        }, onReady: { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.tapRun === installation else { return }
                self.refreshTapReadiness()
            }
        })
    }

    private func refreshTapReadiness() {
        let ready = tap?.isEnabled ?? false
        if ready != keyTapReady {
            keyTapReady = ready
            if ready { log("switcher: event tap active") }
        }
    }

    /// Marks the existing Cmd+M fallback so it bypasses the tap.
    private static let repostMarker: Int64 = 0x4D54_434D

    private func perform(_ command: SwitcherKeys.Command) {
        switch command {
        case .open(let token, let backwards):
            guard let keys, keys.withLock({ $0.selection }) == token else { return }
            Self.updateKeyMap(keys) // Before the first typed key, in case the change was not announced.
            generation = token
            active = true
            collecting = true
            sm.query = ""; sm.searching = false
            pendingMove = 0
            pendingCommit = false
            if collectionInFlight { queuedBegin = backwards }
            else { begin(backwards: backwards) }
        case .navigate(let token, let key, let backwards, let typed):
            guard active, generation == token else { return }
            switch key {
            case 48: move(backwards ? -1 : 1)
            case 53: if sm.query.isEmpty && !sm.searching { cancel() } else { clearSearch() }
            case 36: commit()
            case 123, 126: move(-1)
            case 124, 125: move(1)
            case 51: backspace()
            default: if let typed { type(typed) }
            }
        case .commit(let token):
            if generation == token { commit() }
        case .minimize:
            break // Handled on the AX worker queue.
        }
    }

    /// Runs on a background queue. Until the minimize is issued, a failed or timed-out check hands the key back to
    /// the app (re-posted Cmd+M, the native behavior). Once issued, nothing is re-posted, whatever the result
    /// (a timeout is unknown, not failed), so one Cmd+M never acts twice.
    private static func minimizeFocusedWindow(pid: pid_t, cancel: ModuleCancellation) {
        guard !cancel.isCancelled else { return }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        guard let value = WindowService.attr(app, kAXFocusedWindowAttribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return repostCmdM(pid, run: cancel) }
        let window = value as! AXUIElement
        AXUIElementSetMessagingTimeout(window, 0.25)
        guard (WindowService.attr(window, "AXFullScreen") as? Bool) == false,
              let value = WindowService.attr(window, kAXMinimizeButtonAttribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return repostCmdM(pid, run: cancel) }
        let button = value as! AXUIElement
        AXUIElementSetMessagingTimeout(button, 0.25)
        guard (WindowService.attr(button, kAXEnabledAttribute) as? Bool) == true else { return repostCmdM(pid, run: cancel) }
        var id: CGWindowID = 0
        let found = _AXUIElementGetWindow(window, &id) == .success && id != 0
        guard !cancel.isCancelled else { return }
        if found {
            WindowService.minimize(WinRef(id: id, title: "", minimized: false, ax: window, pid: pid), run: cancel)
        } else {
            _ = AXUIElementPerformAction(button, kAXPressAction as CFString)
        }
    }

    private static func repostCmdM(_ pid: pid_t, run: ModuleCancellation) {
        DispatchQueue.main.async {
            guard !run.isCancelled else { return }
            let src = CGEventSource(stateID: .hidSystemState)
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: src, virtualKey: 46, keyDown: down)
                e?.flags = .maskCommand
                e?.setIntegerValueField(.eventSourceUserData, value: repostMarker)
                e?.postToPid(pid)
            }
        }
    }

    private func begin(backwards: Bool) {
        guard let run else { return }
        let token = generation
        let pids = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.map(\.processIdentifier)
        collectionInFlight = true
        DispatchQueue.global(qos: .userInitiated).async {
            let list = Self.collect(pids: pids, cancel: run)
            DispatchQueue.main.async {
                self.collectionInFlight = false
                if let back = self.queuedBegin {
                    self.queuedBegin = nil
                    if self.active, self.collecting { self.begin(backwards: back) }
                    return
                }
                guard self.active, self.generation == token else { return }
                self.collecting = false
                guard !list.isEmpty else { self.cancel(); return }
                log("switcher: open with \(list.count) windows")
                self.sm.appNames = Dictionary(list.map { $0.pid }.reduce(into: Set<pid_t>()) { $0.insert($1) }.compactMap { pid in
                    NSRunningApplication(processIdentifier: pid)?.localizedName.map { (pid, $0) } }, uniquingKeysWith: { a, _ in a })
                self.sm.deliver(list, backwards: backwards)
                self.move(self.pendingMove)
                self.sm.images = ThumbCache.shared.cached(ids: list.map(\.id))
                self.sm.icons = Dictionary(list.map { $0.pid }.reduce(into: Set<pid_t>()) { $0.insert($1) }.compactMap { pid in
                    NSRunningApplication(processIdentifier: pid)?.icon.map { (pid, $0) } }, uniquingKeysWith: { a, _ in a })
                if self.pendingCommit { self.commit(); return }
                self.show()
                self.captureTask?.cancel()
                let ids = list.filter { !$0.minimized }.map(\.id)
                self.captureTask = Task { @MainActor [weak self] in
                    let all = await ThumbCache.shared.capture(ids: ids)
                    guard !Task.isCancelled, let self, self.active, self.generation == token else { return }
                    self.sm.images.merge(all) { $1 }
                }
            }
        }
    }

    private func move(_ d: Int) {
        if collecting { pendingMove += d; return }
        let n = sm.windows.count
        guard n > 0 else { return }
        sm.selected = (sm.selected + d % n + n) % n
    }

    private func commit() {
        guard active else { return }
        if collecting { pendingCommit = true; return }
        finishSelection()
        active = false
        panel?.orderOut(nil)
        sm.images = [:]
        log("switcher: pick #\(sm.selected)")
        if sm.windows.indices.contains(sm.selected) { WindowService.raise(sm.windows[sm.selected]) }
    }

    // MARK: search and window actions

    private func type(_ ch: String) {
        if ch == "/" { if sm.query.isEmpty { sm.searching = true; resizeSoon() }; return }
        if !sm.searching && sm.query.isEmpty, let cmd = ["w": Action.close, "q": .quit, "m": .minimize][ch] {
            perform(cmd); return
        }
        sm.searching = true
        sm.query += ch
        sm.refilter()
        resizeSoon()
    }

    private func backspace() {
        guard !sm.query.isEmpty else { return }
        sm.query.removeLast()
        if sm.query.isEmpty { sm.searching = false }
        sm.refilter()
        resizeSoon()
    }

    private func clearSearch() {
        sm.query = ""; sm.searching = false
        sm.refilter()
        resizeSoon()
    }

    private enum Action { case close, quit, minimize }

    private func perform(_ a: Action) {
        guard !collecting, let run, !run.isCancelled, sm.windows.indices.contains(sm.selected) else { return }
        let w = sm.windows[sm.selected]
        switch a {
        case .close:
            WindowService.close(w, run: run)
            remove { $0.id == w.id }
        case .quit:
            if let app = NSRunningApplication(processIdentifier: w.pid) {
                guard AppQuit.isAllowed(bundleID: app.bundleIdentifier) else { return }
                app.terminate()
            }
            remove { $0.pid == w.pid }
        case .minimize:
            guard let ax = w.ax else { return }
            let flipped = WinRef(id: w.id, title: w.title, minimized: !w.minimized, ax: ax, pid: w.pid)
            if w.minimized {
                WindowService.restoreMinimized(w)
            } else {
                WindowService.minimize(w, run: run)
            }
            if let i = sm.all.firstIndex(where: { $0.id == w.id }) { sm.all[i] = flipped }
            if let i = sm.windows.firstIndex(where: { $0.id == w.id }) { sm.windows[i] = flipped }
        }
    }

    /// Drops windows from the list right away; the selection stays on the next card.
    private func remove(_ gone: (WinRef) -> Bool) {
        let at = sm.selected
        sm.all.removeAll(where: gone)
        sm.windows.removeAll(where: gone)
        if sm.windows.isEmpty && sm.query.isEmpty { cancel(); return }
        sm.selected = min(at, max(sm.windows.count - 1, 0))
        resizeSoon()
    }

    private func resizeSoon() {
        let token = generation
        DispatchQueue.main.async { [weak self] in
            guard let self, self.active, !self.collecting, self.generation == token else { return }
            self.show()
        }
    }

    private func finishSelection() {
        keys?.withLock {
            if $0.selection == generation { $0.selection = nil }
        }
    }

    private func cancel() {
        finishSelection()
        cancelPresentation()
    }

    private func cancelPresentation() {
        generation = UUID()
        collecting = false
        queuedBegin = nil
        active = false
        captureTask?.cancel()
        captureTask = nil
        panel?.orderOut(nil)
        sm.images = [:]
    }

    private func show() {
        guard isRunning, active else { return }
        let m = NSEvent.mouseLocation
        guard let sc = NSScreen.screens.first(where: { $0.frame.contains(m) }) ?? NSScreen.main ?? NSScreen.screens.first else { cancel(); return }
        let panel = self.panel ?? makePanel()
        self.panel = panel
        guard let host = panel.contentView else { return }
        host.layoutSubtreeIfNeeded()
        let s = host.fittingSize
        let f = sc.frame
        panel.setFrame(NSRect(x: f.midX - s.width / 2, y: f.midY - s.height / 2, width: s.width, height: s.height), display: true)
        panel.orderFrontRegardless()
        panel.refreshPopupShadow()
    }

    /// Windows in most-recently-used order (on-screen z-order), then minimized / other ones.
    private static func collect(pids: [pid_t], cancel: ModuleCancellation) -> [WinRef] {
        guard !cancel.isCancelled else { return [] }
        let me = ProcessInfo.processInfo.processIdentifier
        var cache: [pid_t: [WinRef]] = [:]
        func wins(_ pid: pid_t) -> [WinRef] {
            if let c = cache[pid] { return c }
            let w = WindowService.windows(for: pid, run: cancel); cache[pid] = w; return w
        }
        var out: [WinRef] = []
        var seen = Set<CGWindowID>()
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for d in info {
            guard !cancel.isCancelled else { return [] }
            guard (d[kCGWindowLayer as String] as? Int) == 0,
                  let pid = d[kCGWindowOwnerPID as String] as? pid_t, pid != me,
                  let num = d[kCGWindowNumber as String] as? CGWindowID,
                  !seen.contains(num), let w = wins(pid).first(where: { $0.id == num }) else { continue }
            out.append(w); seen.insert(num)
        }
        for pid in pids where pid != me {
            guard !cancel.isCancelled else { return [] }
            for w in wins(pid) where !seen.contains(w.id) { out.append(w); seen.insert(w.id) }
        }
        return Array(out.prefix(20))
    }
}
