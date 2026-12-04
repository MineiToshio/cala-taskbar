import SwiftUI
import AppKit
import Combine
import CoreWLAN
import IOKit.ps


final class FlyoutModel: ObservableObject {
    @Published var kind = ""
    @Published var token = 0
    @Published var availableHeight: CGFloat = 700
    @Published var mailReaderSize = CGSize(width: 672, height: 620)
    @Published var mailMessage: MailMessage?
    @Published var dockerConfirmation: DockerConfirmation?
    /// The pane was opened from the "^" overflow panel, so it shows a back button.
    @Published var fromMore = false
    /// Tallest height this pane has had since it was opened. The panel keeps it, so switching to a shorter page does
    /// not pull the panel out from under the pointer (that made the bar auto-hide and the panel vanish).
    @Published var minHeight: CGFloat = 0
    /// The More icon under the pointer. The bar's tick sets it, as it does for the bar's own icons: SwiftUI hover
    /// lags in a panel of an app that is not active.
    @Published var moreHover: String?
    @Published var moreMenuItem: String?
}

struct Row: View {
    @Environment(\.themeAccent) private var accent
    let icon: String?
    let title: String
    var subtitle: String? = nil
    var checked = false
    var image: NSImage? = nil
    var shape: AnyView? = nil
    var level: Double? = nil
    var action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                if let image { Image(nsImage: image).resizable().scaledToFill().frame(width: 28, height: 28).clipShape(Circle()) }
                else if let shape { shape.frame(width: 18, height: 18).flyoutSecondary() }
                else if let level { Image(systemName: "wifi", variableValue: level).frame(width: 18).flyoutSecondary() }
                else if let icon { Image(systemName: icon).frame(width: 18).flyoutSecondary() }
                VStack(alignment: .leading, spacing: 0) {
                    Text(title).font(.system(size: 13, weight: checked ? .semibold : .regular)).lineLimit(1)
                    if let subtitle { Text(subtitle).font(.system(size: 11)).flyoutSecondary() }
                }
                Spacer(minLength: 8)
                if checked { Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(accent) }
            }
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(hover ? 0.09 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plainPointer)
        .onHover { hover = $0 }
    }
}

struct Header: View {
    let title: String
    var isOn: Binding<Bool>? = nil
    var body: some View {
        HStack {
            Text(title).font(.system(size: 14, weight: .semibold))
            Spacer()
            if let isOn { Toggle(title, isOn: isOn).labelsHidden() }
        }
    }
}

struct SliderRow: View {
    let low: String, high: String
    @Binding var value: Double
    var onChange: (Double) -> Void
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: low).frame(width: 18).flyoutSecondary()
            FlyoutSlider(value: $value, onChange: onChange).frame(height: 22)
            Image(systemName: high).frame(width: 20).flyoutSecondary()
        }
    }
}

struct LinkRow: View {
    let title: String, pane: String
    var body: some View {
        Row(icon: "gearshape", title: title) {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:" + pane)!)
        }
    }
}

struct FlyoutView: View {
    @ObservedObject var fm: FlyoutModel
    @ObservedObject var model: TaskbarModel
    let onTrayFrames: ([String: CGRect]) -> Void

    var body: some View {
        let readingMail = fm.kind == trayMail && fm.mailMessage != nil
        VStack(alignment: .leading, spacing: 8) {
            if fm.fromMore && fm.kind != trayMore && !readingMail {
                Button { fm.fromMore = false; fm.kind = trayMore; fm.token += 1 } label: {
                    Label(tx("More", "Más"), systemImage: "chevron.left").font(.system(size: 11.5, weight: .medium))
                }.buttonStyle(.plainPointer).flyoutSecondary()
            }
            Group {
            switch fm.kind {
            case trayWifi: WifiPane(model: model)
            case trayVol: VolumePane(model: model)
            case trayBT: BluetoothPane(model: model)
            case trayBatt: BatteryPane(model: model)
            case trayBright: BrightPane()
            case trayDisk: DiskPane(model: model)
            case trayWeather: WeatherPane()
            case trayDocker:
                DockerPane(availableHeight: fm.availableHeight - (fm.fromMore ? 22 : 0), confirmation: $fm.dockerConfirmation)
            case trayMail:
                MailPane(availableHeight: fm.availableHeight - (fm.fromMore ? 22 : 0),
                         readerHeight: fm.mailReaderSize.height - 36, reading: $fm.mailMessage)
            case trayServers: ServersPane(availableHeight: fm.availableHeight - (fm.fromMore ? 22 : 0))
            case trayProjects: ProjectsPane(availableHeight: fm.availableHeight - (fm.fromMore ? 22 : 0))
            case trayTasks: TasksPane(availableHeight: fm.availableHeight - (fm.fromMore ? 22 : 0))
            case traySystem: SystemPane(maxHeight: Int(min(CGFloat(SystemPanelLayout.maxHeight), fm.availableHeight)))
            case trayMore: MailOverflowPane(fm: fm, model: model)
            case trayDownloads: DownloadsPane()
            case trayTrash: TrashPane()
            case trayUser: UserPane()
            case trayKB: KeyboardPane(model: model)
            case trayClock: CalendarPane(maxAgendaHeight: min(400, max(60, fm.availableHeight - 506)))
            case trayUsage, UsageProvider.claude.trayID, UsageProvider.codex.trayID: UsagePane(model: model, maxHeight: max(300, fm.availableHeight - 40))
            default: EmptyView()
            }
            }
        }
        .id(fm.token)
        // Buttons with no style of their own still show the pointing hand (FlyoutPointer).
        .buttonStyle(.automaticPointer)
        .padding(18)
        .frame(width: readingMail ? fm.mailReaderSize.width : paneWidth)
        .frame(minHeight: fm.kind == trayMail || fm.kind == trayMore ? 0 : fm.minHeight, alignment: .top)
        .flyoutControls()
        .themedPopup()
        .fixedSize()
        .coordinateSpace(name: "flyout")
        .onPreferenceChange(FramesKey.self, perform: onTrayFrames)
        // The panel follows its content's size. Measuring it on every tick instead kept the main thread busy and made
        // hover and drags in the panels stutter.
        .onGeometryChange(for: CGSize.self, of: { $0.size }) { _ in
            NotificationCenter.default.post(name: .flyoutRefit, object: nil)
        }
    }

    /// nil lets the panel fit its content (More is as wide as one row of icons).
    private var paneWidth: CGFloat? {
        if fm.kind == trayMore { return nil }
        if fm.kind == traySystem { return CGFloat(SystemPanelLayout.width) }
        return fm.kind.hasPrefix("__t_usage_") || [trayClock, trayDisk, trayDocker, trayServers, trayProjects, trayMail, trayTasks].contains(fm.kind) ? 380 : 316
    }
}

struct WifiPane: View {
    @ObservedObject var model: TaskbarModel
    @State private var rev = 0
    var body: some View {
        let w = WifiInfo.shared
        let cur = w.current
        let known = w.known
        let _ = rev
        VStack(alignment: .leading, spacing: 4) {
            Header(title: "Wi-Fi", isOn: Binding(get: { model.wifiOn }, set: { v in
                try? CWWiFiClientShim.setPower(v); model.refreshTray()
            }))
            if model.wifiOn {
                Divider().padding(.vertical, 2)
                PermissionHint(kind: .location, text: tx("To show network names, macOS requires Location for Cala.", "Para mostrar los nombres de las redes, macOS exige Ubicación para Cala."))
                if let cur { Row(icon: "wifi", title: cur, subtitle: tx("Connected", "Conectado"), checked: true, level: model.wifiSignal) {} }
                else { Text(model.wifiConnected ? tx("Connected", "Conectado") : tx("Not connected", "Sin conexión")).font(.system(size: 12)).flyoutSecondary() }
                let near = w.nearby.filter { $0.ssid != cur }
                let nearKnown = near.filter { known.contains($0.ssid) }
                let others = near.filter { !known.contains($0.ssid) }.prefix(6)
                if !nearKnown.isEmpty {
                    Text(tx("Known networks", "Redes conocidas")).font(.system(size: 11)).flyoutSecondary().padding(.top, 4)
                    ForEach(nearKnown, id: \.ssid) { n in Row(icon: "wifi", title: n.ssid, level: SystemTray.signal(n.rssi)) { w.connect(n.ssid) } }
                }
                if !others.isEmpty {
                    Text(tx("Other networks", "Otras redes")).font(.system(size: 11)).flyoutSecondary().padding(.top, 4)
                    ForEach(Array(others), id: \.ssid) { n in
                        Row(icon: "wifi", title: n.ssid, subtitle: n.secure ? tx("Password protected", "Con contraseña") : nil, level: SystemTray.signal(n.rssi)) { w.connect(n.ssid) }
                    }
                }
                if near.isEmpty && cur != nil { EmptyView() }
                else if near.isEmpty && PermissionCenter.shared.granted(.location) { Text(tx("Looking for networks…", "Buscando redes…")).font(.system(size: 12)).flyoutSecondary() }
            }
            Divider().padding(.vertical, 2)
            LinkRow(title: tx("Wi-Fi Settings…", "Ajustes de Wi-Fi…"), pane: "com.apple.wifi-settings-extension")
        }
        .onAppear { WifiInfo.shared.scan() }
        .onReceive(Timer.publish(every: 1.5, on: .main, in: .common).autoconnect()) { _ in rev += 1 }
    }
}

struct VolumePane: View {
    @ObservedObject var model: TaskbarModel
    @State private var v: Double = 0.5
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Header(title: tx("Sound", "Sonido"), isOn: Binding(get: { !model.muted }, set: { SystemTray.setMuted(!$0); model.refreshTray() }))
            SliderRow(low: "speaker.fill", high: "speaker.wave.3.fill", value: $v) { SystemTray.setVolume(Float($0)); model.refreshTray() }
            Divider()
            LinkRow(title: tx("Sound Settings…", "Ajustes de sonido…"), pane: "com.apple.Sound-Settings.extension")
        }
        .onAppear { v = Double(SystemTray.volume() ?? 0.5) }
    }
}

struct BluetoothPane: View {
    @ObservedObject var model: TaskbarModel
    @State private var devices: [(name: String, addr: String, connected: Bool)] = []
    @State private var on = false
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Header(title: "Bluetooth", isOn: Binding(get: { on }, set: { Bluetooth.set($0); on = $0; model.refreshTray() }))
            if on {
                Divider().padding(.vertical, 2)
                PermissionHint(kind: .bluetooth, text: tx("Cala needs Bluetooth permission to list your devices.", "Cala necesita el permiso de Bluetooth para listar tus dispositivos."))
                if devices.isEmpty && PermissionCenter.shared.granted(.bluetooth) { Text(tx("No paired devices", "Sin dispositivos vinculados")).font(.system(size: 12)).flyoutSecondary() }
                ForEach(devices, id: \.addr) { d in
                    Row(icon: nil, title: d.name, subtitle: d.connected ? tx("Connected", "Conectado") : nil, checked: d.connected, shape: AnyView(BluetoothShape().stroke(style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round)).padding(2))) {
                        Bluetooth.toggle(addr: d.addr)
                    }
                }
            }
            Divider().padding(.vertical, 2)
            LinkRow(title: tx("Bluetooth Settings…", "Ajustes de Bluetooth…"), pane: "com.apple.BluetoothSettings")
        }
        .onAppear { devices = Bluetooth.devices(); on = Bluetooth.on }
        .onReceive(Timer.publish(every: 1.5, on: .main, in: .common).autoconnect()) { _ in
            devices = Bluetooth.devices(); on = Bluetooth.on
        }
    }
}

struct BrightPane: View {
    @State private var v: Double = 0.5
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Header(title: tx("Brightness", "Brillo"))
            SliderRow(low: "sun.min", high: "sun.max.fill", value: $v) { Brightness.set(Float($0)) }
            Divider()
            LinkRow(title: tx("Display Settings…", "Ajustes de pantalla…"), pane: "com.apple.Displays-Settings.extension")
        }
        .onAppear { v = Double(Brightness.get() ?? 0.5) }
    }
}

struct UserPane: View {
    @State private var users: [Users.U] = Users.cached ?? []
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Header(title: tx("Profiles", "Perfiles"))
            Divider().padding(.vertical, 2)
            ForEach(users, id: \.name) { u in
                Row(icon: "person.crop.circle", title: u.full, checked: u.name == NSUserName(), image: u.photo) {
                    if u.name != NSUserName() { Users.switchTo(u.name) }
                }
            }
            Divider().padding(.vertical, 2)
            Row(icon: "lock", title: tx("Login Window", "Pantalla de inicio de sesión")) { Users.lockScreen() }
        }
        .onAppear {
            DispatchQueue.global(qos: .utility).async {
                let loaded = Users.list()
                DispatchQueue.main.async {
                    let changed = loaded.map { "\($0.name)|\($0.full)|\($0.photo != nil)" } != users.map { "\($0.name)|\($0.full)|\($0.photo != nil)" }
                    guard !loaded.isEmpty, changed else { return }
                    users = loaded
                    NotificationCenter.default.post(name: .flyoutRefit, object: nil)
                }
            }
        }
    }
}

struct BluetoothShape: Shape {
    func path(in r: CGRect) -> Path {
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: r.minX + r.width * x, y: r.minY + r.height * y) }
        var path = Path()
        path.move(to: p(0.12, 0.30)); path.addLine(to: p(0.82, 0.74)); path.addLine(to: p(0.47, 1.0))
        path.addLine(to: p(0.47, 0.0)); path.addLine(to: p(0.82, 0.26)); path.addLine(to: p(0.12, 0.70))
        return path
    }
}

struct KeyboardPane: View {
    @ObservedObject var model: TaskbarModel
    @State private var sources: [Keyboard.Src] = []
    @State private var cur: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Header(title: tx("Keyboard language", "Idioma del teclado"))
            Divider().padding(.vertical, 2)
            ForEach(sources) { s in
                Row(icon: nil, title: s.name, subtitle: s.code, checked: s.id == cur) {
                    Keyboard.select(s); cur = s.id; model.refreshTray()
                }
            }
            Divider().padding(.vertical, 2)
            LinkRow(title: tx("Keyboard Settings…", "Ajustes de teclado…"), pane: "com.apple.Keyboard-Settings.extension")
        }
        .onAppear { sources = Keyboard.all(); cur = Keyboard.current()?.id }
    }
}

enum CWWiFiClientShim {
    static func setPower(_ on: Bool) throws { try CWWiFiClient.shared().interface()?.setPower(on) }
}

/// Nonactivating panels can accept key focus without activating the app.
final class FlyoutPanel: NSPanel {
    var goBack: (() -> Bool)?
    var dismiss: (() -> Void)?
    var trayContextMenu: ((NSEvent) -> Bool)?
    let widgetMenuAnchors = NSHashTable<WidgetContextMenuView>.weakObjects()

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown || event.type == .rightMouseDown || (event.type == .keyDown && event.keyCode == 53),
           MenuTracking.ownsInput(at: event.timestamp) { return }
        if event.isSecondaryPress {
            if trayContextMenu?(event) == true { return }
            if widgetMenuAnchors.allObjects.contains(where: { $0.showMenu(for: event) }) { return }
        }
        if event.type == .keyDown, event.keyCode == 53 {
            if goBack?() == true { return }
            // Esc closes the panel, unless a text field is being edited (there it only cancels the edit).
            if !(firstResponder is NSText) { dismiss?(); return }
        }
        super.sendEvent(event)
    }
}

final class FlyoutController {
    let panel: NSPanel
    let fm = FlyoutModel()
    private let model: TaskbarModel
    private var host: NSHostingView<FlyoutView>!
    private var barTop: CGFloat = 0
    private var centerX: CGFloat = 0
    private var screenFrame = NSRect.zero
    private var fittedMailReader = false
    private var trayFrames: [String: CGRect] = [:]
    private var pointerAfterMailReader: NSPoint?
    private var sessionObserver: UUID?
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var mouseTap: SessionEventTap?
    private var shownAt: TimeInterval = 0
    private static var loggedTapDismissal = false
    private var observers: [NSObjectProtocol] = []
    private var kindObserver: AnyCancellable?
    private var isRunning = true
    private var refitQueued = false
    private var refitDeferred = false

    init(model: TaskbarModel, onTrayContextMenu: @escaping (FlyoutController, String, NSEvent) -> Void) {
        self.model = model
        let flyoutPanel = FlyoutPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel = flyoutPanel
        flyoutPanel.goBack = { [weak fm] in
            guard let fm else { return false }
            if fm.kind == trayDocker, fm.dockerConfirmation != nil {
                fm.dockerConfirmation = nil
                return true
            }
            guard fm.kind == trayMail, fm.mailMessage != nil else { return false }
            fm.mailMessage = nil
            return true
        }
        flyoutPanel.dismiss = { [weak self] in self?.hide() }
        flyoutPanel.trayContextMenu = { [weak self] event in
            guard let self, let id = self.trayItem(at: event.locationInWindow) else { return false }
            onTrayContextMenu(self, id, event)
            return true
        }
        panel.level = .statusBar; panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        host = NSHostingView(rootView: FlyoutView(fm: fm, model: model, onTrayFrames: { [weak self] in self?.trayFrames = $0 }))
        panel.installPopupContent(host)
        for name in [Notification.Name.flyoutRefit] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                // Several size changes in one pass measure the panel once.
                guard let self, !self.refitQueued else { return }
                self.refitQueued = true
                DispatchQueue.main.async { self.refitQueued = false; self.refit() }
            })
        }
        observers.append(NotificationCenter.default.addObserver(forName: .flyoutHide, object: nil, queue: .main) { [weak self] _ in self?.hide() })
        kindObserver = fm.$kind.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.fm.minHeight = 0
            DispatchQueue.main.async { if self?.panel.isVisible == true { self?.refit() } }
        }
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        kindObserver?.cancel()
        kindObserver = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        hide()
        panel.close()
        panel.contentView = nil
        host = nil
    }

    // MARK: Click outside

    /// Watch mouse-down only while the panel is open. The session tap also sees presses independently of AppKit delivery.
    private func installMonitors() {
        guard SessionActivity.shared.isOnConsole, globalMonitor == nil, localMonitor == nil, mouseTap == nil else { return }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            // A global event without a window carries screen coordinates in locationInWindow.
            let point = event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
            self?.dismissForOutsidePress(at: point, timestamp: event.timestamp)
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] e in
            guard let self, self.panel.isVisible else { return e }
            let kind = self.press(at: e.screenLocation, in: e.window)
            if PanelPolicy.pressClosesPanel(panelOpen: true, trackingContextMenu: MenuTracking.ownsInput(at: e.timestamp), kind) {
                self.hide()
            }
            return e
        }

        let mask: CGEventMask = (1 << CGEventType.leftMouseDown.rawValue) | (1 << CGEventType.rightMouseDown.rawValue)
        mouseTap = SessionEventTap(name: "Cala.flyout.tap", options: .listenOnly, mask: mask) { [weak self] _, event in
            let point = event.unflippedLocation
            let timestamp = Double(event.timestamp) / 1_000_000_000
            DispatchQueue.main.async { [weak self] in
                guard self?.dismissForOutsidePress(at: point, timestamp: timestamp) == true,
                      !Self.loggedTapDismissal else { return }
                Self.loggedTapDismissal = true
                log("flyout: closed by session mouse tap")
            }
            return false
        }
    }

    private func press(at point: NSPoint, in window: NSWindow?) -> PanelPolicy.Press {
        if window === panel {
            return PopupSurface.contains(point, in: panel.frame) ? .inPanel : .elsewhere
        }
        guard let window else { return .elsewhere }
        // A popover opened from the panel (the task date picker) counts as part of the panel.
        if window.parent === panel || String(describing: type(of: window)).contains("Popover") { return .inPanel }
        // Bars and hover thumbnails handle their own presses, including a second click on the opener.
        if window is NSPanel, window.level == .statusBar { return .onBar }
        if window.level.rawValue >= NSWindow.Level.popUpMenu.rawValue { return .onMenu }
        return .elsewhere
    }

    @discardableResult
    private func dismissForOutsidePress(at point: NSPoint, timestamp: TimeInterval) -> Bool {
        guard isVisible, SessionActivity.shared.isOnConsole, timestamp >= shownAt,
              !MenuTracking.ownsInput(at: timestamp), !PopupSurface.contains(point, in: panel.frame) else { return false }
        // Both global listeners can run without an AppKit target. Resolve our own interactive windows at the press point.
        let number = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)
        let window = NSApp.window(withWindowNumber: number)
        guard PanelPolicy.pressClosesPanel(panelOpen: true, press(at: point, in: window)) else { return false }
        hide()
        return true
    }

    private func removeMonitors() {
        if let m = globalMonitor { NSEvent.removeMonitor(m) }
        if let m = localMonitor { NSEvent.removeMonitor(m) }
        globalMonitor = nil; localMonitor = nil
        mouseTap?.stop()
        mouseTap = nil
    }

    var isVisible: Bool { panel.isVisible }
    var kind: String { fm.kind }
    private var moreItems: [String] { model.availableMoreItems(in: ConfigStore.shared.config) }

    /// Returns true when the menu's placement action emptied More and the bar should close it.
    func finishMoreMenu() -> Bool {
        guard fm.moreMenuItem != nil else { return false }
        fm.moreMenuItem = nil
        guard isVisible, kind == trayMore else { return false }
        switch PanelPolicy.moreMenuResult(items: moreItems, refitDeferred: refitDeferred) {
        case .close: return true
        case .refit: refit()
        case .keep: break
        }
        return false
    }

    private func trayItem(at windowPoint: NSPoint) -> String? {
        guard panel.isVisible, kind == trayMore, let host else { return nil }
        let point = host.convert(windowPoint, from: nil)
        let fromTop = NSPoint(x: point.x - host.bounds.minX,
                              y: host.isFlipped ? point.y - host.bounds.minY : host.bounds.maxY - point.y)
        return trayFrames.first { $0.value.contains(fromTop) }?.key
    }

    func trayHoverFrame(for id: String) -> CGRect? {
        trayFrames[id]?.insetBy(dx: 0, dy: TrayHighlight.verticalInset)
    }

    /// The More icon at a screen point, or nil.
    func moreItem(atScreen p: NSPoint) -> String? {
        guard panel.isVisible, panel.frame.contains(p) else { return nil }
        return trayItem(at: panel.convertPoint(fromScreen: p))
    }

    func contains(_ p: NSPoint) -> Bool {
        guard panel.isVisible else { return false }
        if p == pointerAfterMailReader { return true }
        pointerAfterMailReader = nil
        return panel.frame.insetBy(dx: -4, dy: -4).contains(p)
    }

    func show(kind: String, barTop: CGFloat, centerX: CGFloat, screen: NSScreen) {
        guard isRunning, SessionActivity.shared.isOnConsole else { return }
        self.barTop = barTop; self.centerX = centerX; self.screenFrame = screen.frame
        fm.availableHeight = max(300, screen.visibleFrame.height - 90)
        let roomAboveBar = screen.visibleFrame.maxY - barTop - 14
        fm.mailReaderSize = CGSize(width: min(672, screen.visibleFrame.width - 16),
                                   height: floor(min(screen.visibleFrame.height * 0.8, roomAboveBar)))
        fittedMailReader = false
        pointerAfterMailReader = nil
        fm.mailMessage = nil
        fm.dockerConfirmation = nil
        if kind == trayDisk { DiskService.shared.refresh(extra: ConfigStore.shared.config.diskFolders) }
        fm.fromMore = false
        fm.minHeight = 0
        fm.kind = kind; fm.token += 1
        fm.moreMenuItem = nil
        fit()
        shownAt = ProcessInfo.processInfo.systemUptime
        panel.makeKeyAndOrderFront(nil)
        panel.refreshPopupShadow()
        if sessionObserver == nil {
            sessionObserver = SessionActivity.shared.observe { [weak self] active in
                guard let self else { return }
                if active { self.installMonitors() }
                else if FlyoutPointer.grabbing { self.hide() } // Cancels the grid's SwiftUI drag, including its local state.
                else { self.removeMonitors() }
            }
        }
    }

    func refit() {
        guard isVisible else { return }
        if MenuTracking.isTracking || fm.moreMenuItem != nil {
            refitDeferred = true
            return
        }
        fit()
    }

    func resumeDeferredRefit() {
        if refitDeferred && fm.moreMenuItem == nil { refit() }
    }

    private func fit() {
        guard isRunning, let host else { return }
        refitDeferred = false
        host.layoutSubtreeIfNeeded()
        let s = host.fittingSize
        if fm.kind != trayMail && fm.kind != trayMore && s.height > fm.minHeight { fm.minHeight = s.height }
        var x = centerX - s.width / 2
        x = max(screenFrame.minX + 8, min(x, screenFrame.maxX - s.width - 8))
        let r = NSRect(x: x, y: barTop + 6, width: s.width, height: s.height)
        if r != panel.frame {
            let readingMail = fm.kind == trayMail && fm.mailMessage != nil
            if fittedMailReader && fm.kind == trayMail && !readingMail {
                // Back can leave the pointer beside the narrower inbox. Keep it open until the pointer moves.
                let pointer = NSEvent.mouseLocation
                if panel.frame.contains(pointer) && !r.contains(pointer) { pointerAfterMailReader = pointer }
            }
            fittedMailReader = readingMail
            panel.setFrame(r, display: true)
            if panel.isVisible { panel.refreshPopupShadow() }
        }
    }

    func hide() {
        fittedMailReader = false
        pointerAfterMailReader = nil
        fm.kind = ""
        fm.mailMessage = nil
        fm.dockerConfirmation = nil
        trayFrames = [:]
        fm.moreHover = nil
        fm.moreMenuItem = nil
        refitDeferred = false
        FlyoutPointer.over = nil
        FlyoutPointer.grabbing = false
        SessionActivity.shared.remove(sessionObserver)
        sessionObserver = nil
        removeMonitors()
        panel.orderOut(nil)
    }
}

struct BatteryPane: View {
    @ObservedObject var model: TaskbarModel
    @State private var low = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var pending = false

    var remaining: String? {
        let t = IOPSGetTimeRemainingEstimate()
        guard t > 0 else { return nil }
        let m = Int(t / 60)
        return tx("\(m / 60) h \(m % 60) min remaining", "\(m / 60) h \(m % 60) min restantes")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Header(title: tx("Battery", "Batería"))
            Divider().padding(.vertical, 2)
            let ac = model.batt?.charging ?? true
            Row(icon: ac ? "powerplug.fill" : "battery.100", title: ac ? tx("Power adapter", "Adaptador de corriente") : tx("Battery", "Batería"),
                subtitle: model.batt.map { "\($0.pct)%" + (ac ? "" : (remaining.map { " · " + $0 } ?? "")) }) {}
            HStack {
                Image(systemName: "leaf.fill").frame(width: 18).flyoutSecondary()
                Text(tx("Low Power Mode", "Modo de bajo consumo")).font(.system(size: 13))
                Spacer()
                Toggle("", isOn: Binding(get: { low }, set: { v in
                    low = v
                    let cmd = "do shell script \"pmset -a lowpowermode \(v ? 1 : 0)\" with administrator privileges"
                    DispatchQueue.global().async {
                        let p = Process()
                        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                        p.arguments = ["-e", cmd]
                        p.standardOutput = FileHandle.nullDevice
                        p.standardError = FileHandle.nullDevice
                        do { try p.run(); p.waitUntilExit() }
                        catch { log("low power: osascript failed: \(error)") }
                        DispatchQueue.main.async { low = ProcessInfo.processInfo.isLowPowerModeEnabled }
                    }
                })).labelsHidden().accessibilityLabel(tx("Low Power Mode", "Modo de bajo consumo"))
            }

            Divider().padding(.vertical, 2)
            LinkRow(title: tx("Battery Settings…", "Ajustes de batería…"), pane: "com.apple.Battery-Settings.extension")
        }
        .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in
            low = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
    }
}


struct CalendarPane: View {
    @ObservedObject var store = ConfigStore.shared
    @ObservedObject var agenda = CalendarService.shared
    var maxAgendaHeight: CGFloat = 240
    @Environment(\.themeAccent) private var accent
    @State private var offset = 0
    private let cal = Calendar.current
    private var month: Date { cal.date(byAdding: .month, value: offset, to: Date())! }

    private var days: [Date?] {
        let start = cal.date(from: cal.dateComponents([.year, .month], from: month))!
        let n = cal.range(of: .day, in: .month, for: start)!.count
        let lead = (cal.component(.weekday, from: start) - cal.firstWeekday + 7) % 7
        return Array(repeating: nil, count: lead) + (0..<n).map { cal.date(byAdding: .day, value: $0, to: start) }
    }
    private var weekdays: [String] {
        let s = cal.veryShortStandaloneWeekdaySymbols
        return (0..<7).map { s[(cal.firstWeekday - 1 + $0) % 7].uppercased() }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                VStack(alignment: .leading, spacing: 0) {
                    Text(ctx.date, format: .dateTime.hour().minute().second()).font(.system(size: 28, weight: .light))
                    Text(ctx.date, format: .dateTime.weekday(.wide).day().month(.wide).year())
                        .font(.system(size: 12)).flyoutSecondary()
                }
            }
            Divider()
            HStack {
                Text(month, format: .dateTime.month(.wide).year()).font(.system(size: 13, weight: .semibold))
                Spacer()
                nav("chevron.up") { offset -= 1 }.help(calendarText("Previous month", "Mes anterior"))
                nav("chevron.down") { offset += 1 }.help(calendarText("Next month", "Mes siguiente"))
            }
            let cols = Array(repeating: GridItem(.flexible(), spacing: 0), count: 7)
            LazyVGrid(columns: cols, spacing: 2) {
                ForEach(Array(weekdays.enumerated()), id: \.offset) { _, d in
                    Text(d).font(.system(size: 10, weight: .medium)).flyoutSecondary().frame(height: 20)
                }
                ForEach(Array(days.enumerated()), id: \.offset) { _, d in
                    if let d {
                        let today = cal.isDateInToday(d)
                        Text("\(cal.component(.day, from: d))")
                            .font(.system(size: 12, weight: today ? .bold : .regular))
                            .foregroundStyle(today ? Color.white : Color.primary)
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(today ? accent : Color.clear))
                    } else { Color.clear.frame(height: 30) }
                }
            }
            Divider().padding(.vertical, 2)
            if store.config.calendarEnabled {
                UpcomingEventsView(agenda: agenda, days: store.config.calendarDays, maxHeight: maxAgendaHeight) {
                    agenda.open(config: store.config)
                }
                Divider().padding(.vertical, 2)
            }
            Row(icon: "calendar", title: calendarText("Open Calendar", "Abrir Calendario")) { NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Calendar.app")) }
            Row(icon: "slider.horizontal.3", title: calendarText("Configure Calendar…", "Configurar calendario…")) {
                NotificationCenter.default.post(name: .flyoutHide, object: nil)
                SettingsWindowController.shared.show(detail: .calendar)
            }
            if offset != 0 { Row(icon: "arrow.uturn.backward", title: calendarText("Back to today", "Volver a hoy")) { offset = 0 } }
            LinkRow(title: calendarText("Notification settings", "Ajustes de notificaciones"), pane: "com.apple.Notifications-Settings.extension")
        }
        .onAppear { agenda.open(config: store.config) }
        .onChange(of: store.config.calendarEnabled) { _, _ in agenda.open(config: store.config) }
        .onChange(of: store.config.calendarDays) { _, _ in agenda.open(config: store.config) }
        .onChange(of: store.config.calendarExcludedIDs) { _, _ in agenda.open(config: store.config) }
    }

    func nav(_ icon: String, _ a: @escaping () -> Void) -> some View {
        Button(action: a) { Image(systemName: icon).font(.system(size: 11, weight: .semibold)).frame(width: 26, height: 22) }
            .buttonStyle(.plainPointer)
    }
}

private struct UsageHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

struct UsagePane: View {
    private enum Tab { case usage, resets }
    @Environment(\.colorScheme) private var scheme
    @ObservedObject var model: TaskbarModel
    @State private var contentHeight: CGFloat = 0
    @State private var tab = Tab.usage
    /// Room the screen allows for the pane (the flyout adds its own padding).
    let maxHeight: CGFloat
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let providers = model.usage.filter(\.available)
            let resetCount = providers.map { $0.resets.inventory?.count(at: context.date) ?? 0 }
                .reduce(0) { total, count in
                    let (sum, overflow) = total.addingReportingOverflow(count)
                    return overflow ? Int.max : sum
                }
            let content = VStack(alignment: .leading, spacing: 12) {
                Text(tx("AI plan usage", "Uso de planes de IA")).font(.system(size: 17, weight: .semibold))
                Picker(tx("AI plan usage", "Uso de planes de IA"), selection: $tab) {
                    Text(tx("Usage", "Uso")).tag(Tab.usage)
                    Text(tx("Resets \(resetCount)", "Restablecimientos \(resetCount)")).monospacedDigit().tag(Tab.resets)
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.small)
                if tab == .resets {
                    UsageResetsPane(providers: model.usage, now: context.date)
                } else {
                    Text(tx("Remaining allowance", "Cupo restante")).font(.system(size: 12)).flyoutSecondary()
                    ForEach(providers) { state in provider(state, now: context.date) }
                }
            }
            .background(GeometryReader { g in Color.clear.preference(key: UsageHeightKey.self, value: g.size.height) })
            // No ScrollView at all unless the content really exceeds the limit.
            if contentHeight > maxHeight {
                ScrollView { content }.frame(height: maxHeight)
            } else {
                content
            }
        }
        .onPreferenceChange(UsageHeightKey.self) { contentHeight = $0 }
        .onAppear { UsageService.shared.refresh() }
        .onChange(of: tab) { _, tab in
            if tab == .resets { UsageService.shared.refreshResets() }
        }
    }
    private func age(_ date: Date?, now: Date) -> String {
        guard let date = UsageJSON.observationDate(date, now: now),
              let seconds = UsagePaceProjection.wholeSeconds(now.timeIntervalSince(date)) else {
            return tx("Not updated yet", "Aún sin actualizar")
        }
        if seconds < 5 { return tx("Updated just now", "Actualizado ahora mismo") }
        if seconds < 60 { return tx("Updated \(seconds) s ago", "Actualizado hace \(seconds) s") }
        if seconds < 3600 { return tx("Updated \(seconds / 60) min ago", "Actualizado hace \(seconds / 60) min") }
        if seconds < 86400 { return tx("Updated \(seconds / 3600) h ago", "Actualizado hace \(seconds / 3600) h") }
        return tx("Updated \(seconds / 86400) d ago", "Actualizado hace \(seconds / 86400) d")
    }
    private func resetLabel(_ window: UsageWindow, now: Date) -> String {
        guard let reset = window.resetsAt else { return tx("Reset time unavailable", "Hora de reinicio no disponible") }
        if window.isResetting(now) { return tx("Resetting…", "Reiniciándose…") }
        let formatter = DateFormatter(); formatter.locale = Locale.current; formatter.timeZone = .current
        // The template follows the locale and the user's 12/24-hour setting.
        formatter.dateFormat = DateFormatter.dateFormat(fromTemplate: "EEEdjmm", options: 0, locale: formatter.locale)
        let relative = UsagePaceProjection.formatted(reset.timeIntervalSince(now))
        return tx("Resets ", "Se reinicia ") + formatter.string(from: reset) + tx(" · in ", " · en ") + relative
    }
    private func provider(_ state: UsageState, now: Date) -> some View {
        let retry = UsagePaceProjection.wholeSeconds(ceil(state.cooldownUntil?.timeIntervalSince(now) ?? 0)) ?? 0
        let brand = Color.primary
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                ProviderMark(provider: state.provider, colored: false).frame(width: 20, height: 20)
                Text(state.provider.title).font(.system(size: 15, weight: .semibold)).foregroundStyle(brand)
                Spacer()
                if let plan = state.reading?.plan ?? state.plan {
                    Text(usagePlanTitle(plan)).font(.system(size: 10, weight: .semibold)).foregroundStyle(brand).lineLimit(1).help(plan)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Capsule().fill(Color.primary.opacity(0.08)))
                }
            }
            ForEach(state.orderedWindows) { window in
                let used = window.effectiveUsed(now)
                let remaining = Int((100 - used).rounded())
                let color = FlyoutStyle.quota(remaining, dark: scheme == .dark)
                let forecastLine = UsagePace.shared.line(state, window, now: now)
                let staleDate = UsagePace.shared.staleReadingDate(state, window, now: now)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(window.localizedTitle).font(.system(size: 12, weight: .medium)).lineLimit(1)
                        Spacer(minLength: 4)
                        HStack(alignment: .firstTextBaseline, spacing: 3) {
                            Text("\(remaining)%").font(.system(size: 23, weight: .semibold))
                            Text(tx("left", "restante")).font(.system(size: 11))
                        }.monospacedDigit().foregroundStyle(FlyoutStyle.quotaText(remaining, dark: scheme == .dark)).fixedSize()
                    }
                    GeometryReader { g in
                        Capsule().fill(Color.primary.opacity(0.09))
                            .overlay(alignment: .leading) {
                                Capsule().fill(color).frame(width: g.size.width * max(0, min(1, Double(remaining) / 100)))
                            }
                    }.frame(height: 6)
                    Text(resetLabel(window, now: now)).font(.system(size: 10.5)).monospacedDigit().flyoutSecondary()
                        .fixedSize(horizontal: false, vertical: true)
                    if let forecastLine {
                        VStack(alignment: .leading, spacing: 2) {
                            UsageForecastLine(line: forecastLine)
                            if let detail = forecastLine.detail {
                                Text(detail).font(.system(size: 9.5)).flyoutTertiary()
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .accessibilityHidden(true)
                    } else if let staleDate, staleDate != state.reading?.date {
                        Text(age(staleDate, now: now)).font(.system(size: 10.5)).flyoutSecondary()
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityValue(
                    tx("\(remaining)% left", "\(remaining)% restante")
                    + (forecastLine.map { ". " + $0.text + ($0.detail.map { ". " + $0 } ?? "") } ?? "")
                )
            }
            if let error = state.error {
                Label(error, systemImage: "exclamationmark.circle").font(.system(size: 11)).flyoutSecondary()
                    .fixedSize(horizontal: false, vertical: true)
            } else if state.reading?.windows.isEmpty ?? true {
                Text(tx("Usage unavailable", "Uso no disponible")).font(.system(size: 12)).flyoutSecondary()
            }
            Divider()
            HStack(spacing: 6) {
                Text(age(state.reading?.date, now: now)).font(.system(size: 10.5)).flyoutSecondary()
                Spacer(minLength: 0)
                Button {
                    UsageService.shared.refresh(state.provider, force: true)
                } label: {
                    Label(retry > 0 ? tx("Retry in \(retry)s", "Reintentar en \(retry) s") : (state.fetching ? tx("Refreshing…", "Actualizando…") : tx("Refresh", "Actualizar")), systemImage: "arrow.clockwise")
                        .font(.system(size: 10.5, weight: .medium))
                }
                .buttonStyle(.plainPointer).foregroundStyle(brand)
                .padding(.horizontal, 8).padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.08)))
                .disabled(retry > 0 || state.fetching)
                .help(retry > 0 ? tx("Rate-limited; wait for the cooldown", "Límite de uso alcanzado; espera a que termine la pausa") : tx("Refresh ", "Actualizar ") + state.provider.title)
            }
        }
        .padding(12)
        .flyoutSection()
    }
}

/// The forecast under a quota bar: the figure carries the weight, the qualifier steps back,
/// and a warning gets one tinted symbol while its words stay in primary text.
private struct UsageForecastLine: View {
    @Environment(\.colorScheme) private var scheme
    let line: UsagePace.Line
    var body: some View {
        let dark = scheme == .dark
        switch line.tone {
        case .quiet:
            Text(line.text).font(.system(size: 10.5)).flyoutSecondary()
                .fixedSize(horizontal: false, vertical: true)
        case .normal:
            Text(styled(dark: dark)).font(.system(size: 11.5)).foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        case .attention, .critical:
            let critical = line.tone == .critical
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Image(systemName: critical ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(StatusColor.color(critical ? .critical : .attention, dark: dark))
                Text(line.text).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
    private func styled(dark: Bool) -> AttributedString {
        var s = AttributedString(line.text)
        if let figure = line.figure, let r = s.range(of: figure) {
            s[r].font = Font.system(size: 11.5, weight: .semibold).monospacedDigit()
        }
        if let qualifier = line.qualifier, let r = s.range(of: qualifier, options: .backwards) {
            s[r].foregroundColor = FlyoutStyle.secondary(dark: dark)
        }
        return s
    }
}

// Presentation only: cache values, refresh policy and provider detection stay in Usage.swift.
func usagePlanTitle(_ raw: String) -> String {
    switch raw.lowercased() {
    case "prolite": return "Pro Lite"
    case "plus": return "Plus"
    case "pro", "default_claude_pro": return "Pro"
    case "default_claude_max_5x": return "Max 5x"
    case "default_claude_max_20x": return "Max 20x"
    case "ultra": return "Ultra"
    default: return raw.replacingOccurrences(of: "_", with: " ").capitalized
    }
}

