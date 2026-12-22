import AppKit
import Combine
import IOKit.ps

struct AppItem: Identifiable, Equatable {
    let id: String
    let name: String
    let icon: NSImage
    let url: URL?
    let pid: pid_t?
    let pinned: Bool

    static func == (a: AppItem, b: AppItem) -> Bool { a.id == b.id && a.pid == b.pid && a.pinned == b.pinned }
}

final class TaskbarModel: ObservableObject {
    @Published var items: [AppItem] = []
    @Published var frontPID: pid_t = 0
    @Published var hovered: AppItem?
    @Published var startHover = false
    @Published var deskHover = false
    @Published var updateHover = false
    private var dockBadges = DockBadgeState()
    @Published var usage: [UsageState] = []
    @Published var trayHover: String?
    @Published private(set) var trayVisible = false
    /// Running apps that currently have no windows (shown with a dot instead of the bar).
    @Published var windowless: Set<pid_t> = []
    /// Icon being dragged, the screen it is on and its ghost's center x (bar coordinates).
    @Published var dragID: String?
    @Published var dragScreen = ""
    @Published var dragX: CGFloat = 0
    @Published var trayDragOrder: [String]?
    /// Items whose app is opening (see LaunchFeedback): their icon pulses until a window appears.
    @Published var launching: Set<String> = []
    @Published var batt: (pct: Int, charging: Bool, isCharging: Bool)?
    @Published var disk: DiskInfo?
    private var diskSequence = 0
    private let diskSubscriber = UUID(), advisorSubscriber = UUID()
    @Published var wifiOn = true
    @Published var wifiConnected = true
    @Published var volume: Float = 0.5
    @Published var muted = false
    @Published var btOn = false
    @Published var wifiSignal: Double = 1
    @Published var userPhoto: NSImage?
    private var photoLoading = false
    private var photoTried = Date.distantPast
    @Published var hasBright = false
    @Published var kbCode = ""
    var frames: [String: CGRect] = [:]
    private var lastOwnCount = 0
    var hoverSince = Date()
    let store: ConfigStore
    private let run: ModuleCancellation
    private var bag = Set<AnyCancellable>()
    private var rebuildDeferred = false
    private var isRunning = true
    private var trayRunID: UUID?
    private var usageObserver: AnyCancellable?
    private var powerSource: CFRunLoopSource?
    /// One per power watch: a callback queued before the watch stopped (Battery hidden) is dropped.
    private var powerRunID: UUID?
    /// Tray items on screen (bar or More), set by `TrayModule`. `refreshTray` reads only what these show.
    var shownTray = Set<String>()

    init(store: ConfigStore, run: ModuleCancellation) {
        self.store = store
        self.run = run
        let nc = NSWorkspace.shared.notificationCenter
        nc.publisher(for: NSWorkspace.didActivateApplicationNotification).receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.rebuild()
        }.store(in: &bag)
        nc.publisher(for: NSWorkspace.didLaunchApplicationNotification).receive(on: DispatchQueue.main).sink { [weak self] note in
            guard let self else { return }
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                var badges = self.dockBadges
                badges.appLaunched(id: self.key(app), apps: self.runningBadgeApps())
                self.setDockBadges(badges)
            }
            self.rebuild()
        }.store(in: &bag)
        nc.publisher(for: NSWorkspace.didTerminateApplicationNotification).receive(on: DispatchQueue.main).sink { [weak self] note in
            guard let self else { return }
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                let apps = self.runningBadgeApps()
                var badges = self.dockBadges
                badges.appTerminated(id: self.key(app), pid: app.processIdentifier, apps: apps)
                self.setDockBadges(badges)
            }
            self.rebuild()
        }.store(in: &bag)
        store.$config.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.rebuild() }.store(in: &bag)
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.willCloseNotification, NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification] {
            NotificationCenter.default.publisher(for: name).receive(on: DispatchQueue.main).sink { [weak self] _ in
                // After the close/minimize has actually happened.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self?.rebuild() }
            }.store(in: &bag)
        }
        rebuild()
    }

    func startTray() {
        guard isRunning, trayRunID == nil else { return }
        let run = UUID()
        trayRunID = run
        trayVisible = true
    }

    /// Follows the usage readings while the usage service runs (its tray item is shown).
    func startUsageFeed() {
        guard let run = trayRunID, usageObserver == nil else { return }
        usageObserver = UsageService.shared.$providers.receive(on: DispatchQueue.main).sink { [weak self] providers in
            guard let self, self.trayRunID == run, self.usageObserver != nil else { return }
            self.usage = providers
        }
    }

    func stopUsageFeed() {
        usageObserver?.cancel()
        usageObserver = nil
    }

    func stopTray() {
        trayRunID = nil
        trayVisible = false
        trayHover = nil
        stopUsageFeed()
        stopPowerWatch()
        shownTray = []
        photoLoading = false
        photoTried = .distantPast
    }

    func teardown() {
        isRunning = false
        bag.removeAll()
        stopTray()
    }

    /// Event-driven: macOS calls back the moment the power source (plug / unplug) or charge state changes,
    /// so there is no polling and no CPU cost while nothing happens.
    func startPowerWatch() {
        guard trayRunID != nil, powerSource == nil else { return }
        powerRunID = UUID()
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        guard let src = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            let m = Unmanaged<TaskbarModel>.fromOpaque(ctx).takeUnretainedValue()
            let run = m.powerRunID
            DispatchQueue.main.async { [weak m] in
                guard let m, let run, m.powerRunID == run else { return }
                m.batt = SystemTray.battery()
            }
        }, ctx)?.takeRetainedValue() else { return }
        powerSource = src
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        batt = SystemTray.battery()
    }

    func stopPowerWatch() {
        powerRunID = nil
        if let powerSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), powerSource, .commonModes)
            CFRunLoopSourceInvalidate(powerSource)
        }
        powerSource = nil
    }

    private func key(_ a: NSRunningApplication) -> String {
        a.bundleIdentifier ?? a.bundleURL?.path ?? "pid\(a.processIdentifier)"
    }

    private func runningBarApplications() -> [NSRunningApplication] {
        let me = ProcessInfo.processInfo.processIdentifier
        return NSWorkspace.shared.runningApplications.filter {
            $0.processIdentifier != me &&
                DockBadgeState.App.isEligible(isRegular: $0.activationPolicy == .regular, isTerminated: $0.isTerminated)
        }
    }

    /// Cala's own windows (Settings, Report a problem, Free up space). The bar's panels and flyouts are NSPanels and
    /// are not counted: only real, titled windows.
    static func ownWindows() -> [NSWindow] {
        NSApp.windows.filter { !($0 is NSPanel) && $0.styleMask.contains(.titled) && ($0.isVisible || $0.isMiniaturized) }
    }

    func resumeDeferredRebuild() {
        if rebuildDeferred { rebuild() }
    }

    private func rebuild() {
        guard isRunning else { return }
        if MenuTracking.isTracking {
            MenuTracking.noteSource("bar.rebuildDeferred")
            rebuildDeferred = true
            return
        }
        rebuildDeferred = false
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        if frontPID != pid { frontPID = pid }
        let me = ProcessInfo.processInfo.processIdentifier
        let running = runningBarApplications()
        var byKey: [String: NSRunningApplication] = [:]
        for a in running { byKey[key(a)] = a }

        var out: [AppItem] = []
        var used = Set<String>()
        for bid in store.config.pinned {
            if let r = byKey[bid] {
                out.append(item(r, pinned: true)); used.insert(bid)
            } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) {
                let name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
                out.append(AppItem(id: bid, name: name, icon: NSWorkspace.shared.icon(forFile: url.path),
                                   url: url, pid: nil, pinned: true))
            }
        }
        let rest = running.filter { !used.contains(key($0)) }
            .sorted { ($0.launchDate ?? .distantPast) < ($1.launchDate ?? .distantPast) }
        for a in rest { out.append(item(a, pinned: false)) }
        // While one of Cala's own windows is open, show Cala on the bar so it is never forgotten behind other windows.
        let ownCount = Self.ownWindows().count
        if ownCount != lastOwnCount { lastOwnCount = ownCount; log("bar: Cala windows open = \(ownCount)") }
        if ownCount > 0 {
            out.append(AppItem(id: Bundle.main.bundleIdentifier ?? "local.cala", name: "Cala", icon: NSApp.applicationIconImage,
                               url: Bundle.main.bundleURL, pid: me, pinned: false))
        }
        let order = store.config.order
        if !order.isEmpty {
            let idx = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
            out = out.enumerated().sorted {
                let a = idx[$0.element.id] ?? Int.max, b = idx[$1.element.id] ?? Int.max
                return a != b ? a < b : $0.offset < $1.offset
            }.map(\.element)
        }
        if out != items { items = out }
    }

    private func item(_ a: NSRunningApplication, pinned: Bool) -> AppItem {
        AppItem(id: key(a), name: a.localizedName ?? "App",
                icon: a.icon ?? NSImage(named: NSImage.applicationIconName) ?? NSImage(),
                url: a.bundleURL, pid: a.processIdentifier, pinned: pinned)
    }

    func refreshDisk(onUpdate: ((DiskInfo?) -> Void)? = nil) {
        guard let run = trayRunID else { return }
        let subscriber = onUpdate == nil ? diskSubscriber : advisorSubscriber
        let reading = DiskSpaceCache.shared.currentAsync(subscriber: subscriber) { [weak self] reading in
            guard let self, self.trayRunID == run, TrayServicePlan.readsDiskInfo(self.shownTray) else { return }
            self.publishDisk(reading)
            onUpdate?(self.disk)
        }
        if let reading { publishDisk(reading) }
    }

    private func publishDisk(_ reading: DiskSpaceCache.Reading) {
        guard let info = reading.info, reading.sequence > diskSequence else { return }
        diskSequence = reading.sequence
        if disk != info { disk = info }
    }

    /// Reads the live state of the shown tray items only: a hidden item costs nothing.
    func refreshTray() {
        guard let run = trayRunID else { return }
        let shown = shownTray
        if shown.contains(trayBatt) {
            let battery = SystemTray.battery()
            if batt?.pct != battery?.pct || batt?.charging != battery?.charging || batt?.isCharging != battery?.isCharging { batt = battery }
        }
        if TrayServicePlan.readsDiskInfo(shown) { refreshDisk() }
        if shown.contains(trayWifi) {
            let wifi = SystemTray.wifiOn() ?? true
            if wifiOn != wifi { wifiOn = wifi }
            let connected = SystemTray.wifiConnected()
            if wifiConnected != connected { wifiConnected = connected }
            let signal = SystemTray.signal(SystemTray.rssi())
            if wifiSignal != signal { wifiSignal = signal }
        }
        if shown.contains(trayVol) {
            let vol = SystemTray.volume() ?? volume
            if volume != vol { volume = vol }
            let mute = SystemTray.muted()
            if muted != mute { muted = mute }
        }
        if shown.contains(trayBT) {
            let bluetooth = Bluetooth.on
            if btOn != bluetooth { btOn = bluetooth }
        }
        // Retried every 30 s until it loads; a transient lookup failure no longer leaves the bar without a photo.
        if shown.contains(trayUser), userPhoto == nil, !photoLoading, Date().timeIntervalSince(photoTried) > 30 {
            photoLoading = true; photoTried = Date()
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let i = Users.cachedPhoto(NSUserName())
                _ = Users.list() // Warm the profile list so the panel opens at its final size.
                DispatchQueue.main.async {
                    guard let self, self.trayRunID == run else { return }
                    self.photoLoading = false
                    if let i, self.userPhoto !== i { self.userPhoto = i }
                }
            }
        }
        if shown.contains(trayBright) {
            let bright = Brightness.get() != nil
            if hasBright != bright { hasBright = bright }
        }
        if shown.contains(trayKB) {
            let code = Keyboard.current()?.code ?? ""
            if kbCode != code { kbCode = code }
        }
    }

    private func runningBadgeApps() -> [DockBadgeState.App] {
        var running = runningBarApplications().map {
            DockBadgeState.App(id: key($0), pid: $0.processIdentifier, name: $0.localizedName,
                               path: $0.bundleURL?.standardizedFileURL.path)
        }
        // The bar also shows Cala itself while one of its windows is open.
        let me = ProcessInfo.processInfo.processIdentifier
        if let own = items.first(where: { $0.pid == me }) {
            running.append(.init(id: own.id, pid: me, name: own.name, path: own.url?.standardizedFileURL.path))
        }
        return running
    }

    func beginBadgePoll() {
        dockBadges.beginPoll(apps: runningBadgeApps())
    }

    func updateBadges(_ tiles: [DockBadgeState.Tile]) {
        let pinned = items.filter { $0.pid == nil }.map {
            DockBadgeState.App(id: $0.id, pid: nil, name: $0.name, path: $0.url?.standardizedFileURL.path)
        }
        var badges = dockBadges
        badges.finishPoll(tiles: tiles, apps: runningBadgeApps() + pinned)
        setDockBadges(badges)
    }

    private func setDockBadges(_ badges: DockBadgeState) {
        if dockBadges.labels != badges.labels { objectWillChange.send() }
        dockBadges = badges
    }

    func badge(for item: AppItem) -> String? {
        guard item.pid != nil else { return nil }
        return dockBadges.label(for: item.id)
    }

    /// Returns true when the click opens something (launch or reopen) rather than raising/minimizing a window.
    @discardableResult
    func click(_ item: AppItem) -> Bool {
        guard !run.isCancelled else { return false }
        if let pid = item.pid {
            return WindowService.toggle(pid: pid, run: run)
        } else if let url = item.url {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            return true
        }
        return false
    }

    /// Moves an icon to the position of another one (drag reorder).
    func move(_ id: String, to target: String) {
        var ids = items.map(\.id)
        guard id != target, let from = ids.firstIndex(of: id), let to = ids.firstIndex(of: target) else { return }
        ids.insert(ids.remove(at: from), at: to)
        var c = store.config
        c.order = ids
        store.config = c
    }

    func togglePin(_ item: AppItem) {
        var c = store.config
        if let i = c.pinned.firstIndex(of: item.id) { c.pinned.remove(at: i) } else { c.pinned.append(item.id) }
        store.config = c
    }
}
