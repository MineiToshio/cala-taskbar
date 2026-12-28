import SwiftUI
import AppKit
import Combine
import CoreWLAN
import IOKit.ps


final class FlyoutModel: ObservableObject {
    @Published var kind = ""
    /// Every new pane instance starts on the Vercel list: the pane's own tab state resets with the token.
    @Published var token = 0 { didSet { vercelRoute = nil } }
    /// The screen open inside the Projects pane's Vercel tab (nil: the list).
    @Published var vercelRoute: VercelCore.Route?
    @Published var availableHeight: CGFloat = 700
    @Published var roomAboveBar: CGFloat = 700
    @Published var mailReaderSize = CGSize(width: 672, height: 620)
    @Published var musicPlayerOpen = false
    @Published var mailMessage: MailMessage?
    @Published var mailSelection: Set<String> = []
    @Published var dockerConfirmation: DockerConfirmation?
    /// The pane was opened from the "^" overflow panel, so it shows a back button.
    @Published var fromMore = false
    var retainsHeight: Bool { kind != trayMail && kind != trayMore }
    /// The More icon under the pointer. The bar's tick sets it, as it does for the bar's own icons: SwiftUI hover
    /// lags in a panel of an app that is not active.
    @Published var moreHover: String?
    @Published var moreMenuItem: String?
    /// Stand-ins for the clock pane's events, calendar and day. Only tests set them.
    var clockAgenda: CalendarService?
    var clockCalendar = Calendar.current
    var clockToday: Date?
}

private struct RowPaddingKey: EnvironmentKey { static let defaultValue: CGFloat = 6 }
extension EnvironmentValues {
    /// Above and below each Row. Only the clock panel tightens it.
    var rowPadding: CGFloat { get { self[RowPaddingKey.self] } set { self[RowPaddingKey.self] = newValue } }
}

struct Row: View {
    @Environment(\.themeAccent) private var accent
    @Environment(\.rowPadding) private var verticalPadding
    let icon: String?
    let title: String
    var subtitle: String? = nil
    var checked = false
    var image: NSImage? = nil
    var shape: AnyView? = nil
    var level: Double? = nil
    var status: String? = nil
    /// false: no hover background, for a row that is disabled.
    var highlights = true
    var action: () -> Void
    @State private var hover = false
    var body: some View {
        let row = Button(action: action) {
            HStack(spacing: 10) {
                if let image { Image(nsImage: image).resizable().scaledToFill().frame(width: 28, height: 28).clipShape(Circle()) }
                else if let shape { shape.frame(width: 18, height: 18).flyoutSecondary() }
                else if let level { Image(systemName: "wifi", variableValue: level).frame(width: 18).flyoutSecondary() }
                else if let icon { Image(systemName: icon).frame(width: 18).flyoutSecondary() }
                VStack(alignment: .leading, spacing: 0) {
                    let titleText = Text(title).font(.system(size: 13, weight: checked ? .semibold : .regular)).lineLimit(1)
                    if status != nil {
                        HStack(spacing: 5) {
                            titleText
                            Circle()
                                .fill(Color(nsColor: .systemGreen))
                                .frame(width: 7, height: 7)
                                .accessibilityHidden(true)
                        }
                    } else {
                        titleText
                    }
                    if let subtitle { Text(subtitle).font(.system(size: 11)).flyoutSecondary() }
                }
                Spacer(minLength: 8)
                if checked { Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(accent) }
            }
            .padding(.vertical, verticalPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(hover && highlights ? 0.09 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plainPointer)
        .onHover { hover = $0 }

        if let status {
            row.help(status).accessibilityValue(Text(status))
        } else {
            row
        }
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
    let fitAfterInteraction: () -> Void
    let scrollPaneDidMeasure: (Int) -> Void
    let onTrayFrames: ([String: CGRect]) -> Void
    private let inset: CGFloat = 18

    var body: some View {
        let readingMail = fm.kind == trayMail && fm.mailMessage != nil
        let moreHeight: CGFloat = fm.fromMore ? 22 : 0
        let interiorHeight = max(0, fm.roomAboveBar - 2 * inset - moreHeight)
        let paneBudget = max(0, min(interiorHeight, fm.availableHeight - moreHeight))
        let token = fm.token
        VStack(alignment: .leading, spacing: 8) {
            if fm.fromMore && fm.kind != trayMore && !readingMail {
                Button {
                    fm.musicPlayerOpen = false
                    if fm.kind == trayMail { fm.mailSelection = [] }
                    fm.fromMore = false
                    fm.kind = trayMore
                    fm.token += 1
                } label: {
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
            case trayWeather: WeatherPane(maxHeight: interiorHeight)
            case trayMusic: MusicPane(fullPlayer: $fm.musicPlayerOpen, availableHeight: paneBudget)
            case trayDocker:
                DockerPane(availableHeight: paneBudget, confirmation: $fm.dockerConfirmation)
            case trayMail:
                MailPane(availableHeight: fm.availableHeight - moreHeight,
                         readerHeight: fm.mailReaderSize.height - 36, reading: $fm.mailMessage, selection: $fm.mailSelection)
            case trayServers: ServersPane(availableHeight: paneBudget)
            case trayProjects:
                ProjectsPane(availableHeight: paneBudget, fitAfterInteraction: fitAfterInteraction,
                             didMeasure: { scrollPaneDidMeasure(token) }, vercelRoute: $fm.vercelRoute)
            case trayNeon: NeonPane(availableHeight: paneBudget, didMeasure: { scrollPaneDidMeasure(token) })
            case trayTasks: TasksPane(availableHeight: paneBudget)
            // The System layout already reserves its own outer padding and the More row.
            case traySystem: SystemPane(maxHeight: Int(min(CGFloat(SystemPanelLayout.maxHeight), fm.availableHeight, fm.roomAboveBar)))
            case trayMore: MailOverflowPane(fm: fm, model: model)
            case trayDownloads: DownloadsPane()
            case trayTrash: TrashPane()
            case trayUser: UserPane()
            case trayKB: KeyboardPane(model: model)
            case trayClock: CalendarPane(agenda: fm.clockAgenda ?? .shared, room: interiorHeight,
                                         cal: fm.clockCalendar, today: fm.clockToday)
            case trayUsage, UsageProvider.claude.trayID, UsageProvider.codex.trayID:
                UsagePane(model: model, maxHeight: min(interiorHeight, max(300, fm.availableHeight - 40)))
            default: EmptyView()
            }
            }
        }
        .id(fm.token)
        // Buttons with no style of their own still show the pointing hand (FlyoutPointer).
        .buttonStyle(.automaticPointer)
        .padding(inset)
        .frame(width: readingMail ? fm.mailReaderSize.width : paneWidth)
        .fixedSize()
        // Measure the fixed content before filling the window. Even a change hidden by retained space
        // must report its natural size, and window animation must not trigger more fits.
        .onGeometryChange(for: CGSize.self, of: { $0.size }) { _ in
            NotificationCenter.default.post(name: .flyoutRefit, object: nil)
        }
        .frame(minHeight: fm.retainsHeight ? 0 : nil,
               maxHeight: fm.retainsHeight ? .infinity : nil, alignment: .top)
        .flyoutControls()
        .themedPopup()
        .coordinateSpace(name: "flyout")
        .onPreferenceChange(FramesKey.self, perform: onTrayFrames)
    }

    /// nil lets the panel fit its content (More is as wide as one row of icons).
    private var paneWidth: CGFloat? {
        if fm.kind == trayMore { return nil }
        if fm.kind == trayMusic && fm.musicPlayerOpen { return 392 }
        if fm.kind == traySystem { return CGFloat(SystemPanelLayout.width) }
        return fm.kind.hasPrefix("__t_usage_") || [trayClock, trayDisk, trayDocker, trayServers, trayProjects, trayNeon, trayMail, trayTasks].contains(fm.kind) ? 380 : 316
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
        .onChange(of: model.wifiOn) { _, on in w.powerChanged(on) }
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
    @State private var signedIn: Set<uid_t> = []
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Header(title: tx("Profiles", "Perfiles"))
            Divider().padding(.vertical, 2)
            ForEach(users, id: \.name) { u in
                let isCurrent = u.name == NSUserName()
                let status = !isCurrent && signedIn.contains(u.uid) ? tx("Signed in", "Sesión iniciada") : nil
                Row(icon: "person.crop.circle", title: u.full, checked: isCurrent, image: u.photo, status: status) {
                    if u.name != NSUserName() { Users.switchTo(u.name) }
                }
            }
            Divider().padding(.vertical, 2)
            Row(icon: "lock", title: tx("Login Window", "Pantalla de inicio de sesión")) { Users.lockScreen() }
        }
        .onAppear {
            DispatchQueue.global(qos: .utility).async {
                let ids = LoggedInSessions.userIDs()
                DispatchQueue.main.async { signedIn = ids }
            }
            DispatchQueue.global(qos: .utility).async {
                let loaded = Users.list()
                DispatchQueue.main.async {
                    let changed = loaded.map { "\($0.name)|\($0.uid)|\($0.full)|\($0.photo != nil)" } != users.map { "\($0.name)|\($0.uid)|\($0.full)|\($0.photo != nil)" }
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
    var interacted: (() -> Void)?
    let widgetMenuAnchors = NSHashTable<WidgetContextMenuView>.weakObjects()

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown || event.type == .rightMouseDown || (event.type == .keyDown && event.keyCode == 53),
           MenuTracking.ownsInput(at: event.timestamp) { return }
        if event.type == .leftMouseUp || event.type == .keyDown { interacted?() }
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
    private var retainedHeight: CGFloat = 0
    private var fittedKind: String?
    private var firstFitCompletedFor: Int?
    private var scrollPaneMeasuredFor: Int?
    private var shrinkUntil: TimeInterval = 0
    private var resizeTimer: Timer?
    private var resizeTarget: NSRect?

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
            // The pane clears a route it isn't showing, so a set route is always the visible screen.
            if fm.kind == trayProjects, fm.vercelRoute != nil {
                fm.vercelRoute = nil
                return true
            }
            guard fm.kind == trayMail else { return false }
            if fm.mailMessage != nil {
                fm.mailMessage = nil
                return true
            }
            guard !fm.mailSelection.isEmpty else { return false }
            fm.mailSelection = []
            return true
        }
        flyoutPanel.dismiss = { [weak self] in self?.hide() }
        flyoutPanel.interacted = { [weak self] in self?.fitAfterInteraction() }
        flyoutPanel.trayContextMenu = { [weak self] event in
            guard let self, let id = self.trayItem(at: event.locationInWindow) else { return false }
            onTrayContextMenu(self, id, event)
            return true
        }
        panel.level = .statusBar; panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        host = NSHostingView(rootView: FlyoutView(fm: fm, model: model,
            fitAfterInteraction: { [weak self] in self?.fitAfterInteraction() },
            scrollPaneDidMeasure: { [weak self] token in
                guard let self, token == self.fm.token else { return }
                self.scrollPaneMeasuredFor = token
                self.queueRefit()
            },
            onTrayFrames: { [weak self] in self?.trayFrames = $0 }))
        panel.installPopupContent(host)
        observers.append(NotificationCenter.default.addObserver(forName: .flyoutRefit, object: nil, queue: .main) { [weak self] _ in
            self?.queueRefit()
        })
        observers.append(NotificationCenter.default.addObserver(forName: .flyoutHide, object: nil, queue: .main) { [weak self] _ in self?.hide() })
        observers.append(NotificationCenter.default.addObserver(forName: MenuTracking.didBegin, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.resizeTimer != nil else { return }
            self.cancelHeightAnimation()
            self.refitDeferred = true
        })
        observers.append(NotificationCenter.default.addObserver(forName: MenuTracking.didEnd, object: nil, queue: .main) { [weak self] _ in
            // A native menu can send its action after closing.
            if self?.refitDeferred == true { self?.queueRefit() }
        })
        observers.append(NotificationCenter.default.addObserver(forName: MenuTracking.willRunAction, object: panel, queue: .main) { [weak self] _ in
            self?.fitAfterInteraction()
        })
        kindObserver = fm.$kind.dropFirst().handleEvents(receiveOutput: { [weak self] kind in
            guard let self else { return }
            if kind == trayWifi, self.isVisible, SessionActivity.shared.isOnConsole {
                WifiInfo.shared.openPanel()
            } else if self.fm.kind == trayWifi, kind != trayWifi {
                WifiInfo.shared.closePanel()
            }
        }).receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.queueRefit()
        }
    }

    private func queueRefit() {
        // Several size changes in one pass measure the panel once.
        guard !refitQueued else { return }
        refitQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refitQueued = false
            self.refit()
        }
    }

    private func fitAfterInteraction() {
        guard isVisible, fm.retainsHeight else { return }
        // Some widgets report row or scroll heights on a later SwiftUI layout pass.
        shrinkUntil = ProcessInfo.processInfo.systemUptime + 0.6
        queueRefit()
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        hide()
        kindObserver?.cancel()
        kindObserver = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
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
        // The YouTube Music sign-in panel hangs from this panel: using it keeps the widget open behind it.
        if window is MusicLoginPanel { return .inPanel }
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
        preparePresentation(kind: kind, barTop: barTop, centerX: centerX, screenFrame: screen.frame, visibleFrame: screen.visibleFrame)
        shownAt = ProcessInfo.processInfo.systemUptime
        panel.makeKeyAndOrderFront(nil)
        if kind == trayWifi { WifiInfo.shared.openPanel() }
        panel.refreshPopupShadow()
        if sessionObserver == nil {
            sessionObserver = SessionActivity.shared.observe { [weak self] active in
                guard let self else { return }
                if self.kind == trayWifi {
                    if active, self.isVisible { WifiInfo.shared.openPanel() }
                    else { WifiInfo.shared.closePanel() }
                }
                if active { self.installMonitors() }
                else if FlyoutPointer.grabbing { self.hide() } // Cancels the grid's SwiftUI drag, including its local state.
                else { self.removeMonitors() }
            }
        }
    }

    func preparePresentation(kind: String, barTop: CGFloat, centerX: CGFloat, screenFrame: NSRect, visibleFrame: NSRect) {
        self.barTop = barTop; self.centerX = centerX; self.screenFrame = screenFrame
        fm.availableHeight = max(300, visibleFrame.height - 90)
        let roomAboveBar = visibleFrame.maxY - barTop - 14
        fm.roomAboveBar = max(0, roomAboveBar)
        fm.mailReaderSize = CGSize(width: min(672, visibleFrame.width - 16),
                                   height: floor(min(visibleFrame.height * 0.8, roomAboveBar)))
        fittedMailReader = false
        pointerAfterMailReader = nil
        fm.musicPlayerOpen = false
        fm.mailMessage = nil
        fm.mailSelection = []
        fm.dockerConfirmation = nil
        fm.vercelRoute = nil
        if kind == trayDisk { DiskService.shared.refresh(extra: ConfigStore.shared.config.diskFolders) }
        fm.fromMore = false
        fittedKind = nil
        shrinkUntil = 0
        fm.kind = kind; fm.token += 1
        fm.moreMenuItem = nil
        fit(animated: false)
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

    private func fit(animated: Bool = true) {
        guard isRunning, let host else { return }
        refitDeferred = false
        host.layoutSubtreeIfNeeded()
        let s = host.fittingSize
        let sameKind = fittedKind == fm.kind
        fittedKind = fm.kind
        // These panes first lay out an estimated scroll height, then report their measured rows.
        let opening = firstFitCompletedFor != fm.token
        if isVisible && (![trayProjects, trayNeon].contains(fm.kind) || scrollPaneMeasuredFor == fm.token) {
            firstFitCompletedFor = fm.token
        }
        var height = s.height
        if fm.retainsHeight {
            if sameKind, !opening, ProcessInfo.processInfo.systemUptime >= shrinkUntil {
                height = max(height, retainedHeight)
            }
            height = min(height, fm.roomAboveBar)
            retainedHeight = height
        }
        var x = centerX - s.width / 2
        x = max(screenFrame.minX + 8, min(x, screenFrame.maxX - s.width - 8))
        let r = NSRect(x: x, y: barTop + 6, width: s.width, height: height)
        let canAnimate = animated && sameKind && !opening && fm.retainsHeight && isVisible
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            && r.origin == panel.frame.origin && r.width == panel.frame.width
        if canAnimate {
            if r != resizeTarget { animateHeight(to: r) }
            return
        }
        cancelHeightAnimation()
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

    private func animateHeight(to target: NSRect) {
        cancelHeightAnimation()
        let start = panel.frame
        guard target != start else { return }
        let began = ProcessInfo.processInfo.systemUptime
        resizeTarget = target
        // Drive the frame from its current height so a new fit can interrupt without queuing a window resize.
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            let progress = min(1, (ProcessInfo.processInfo.systemUptime - began) / 0.16)
            let eased = 1 - pow(1 - progress, 3)
            var frame = target
            frame.size.height = start.height + (target.height - start.height) * eased
            self.panel.setFrame(frame, display: true)
            self.panel.invalidateShadow()
            if progress == 1 { self.cancelHeightAnimation() }
        }
        resizeTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func cancelHeightAnimation() {
        resizeTimer?.invalidate()
        resizeTimer = nil
        resizeTarget = nil
    }

    func hide() {
        cancelHeightAnimation()
        fittedKind = nil
        shrinkUntil = 0
        fittedMailReader = false
        pointerAfterMailReader = nil
        fm.kind = ""
        fm.musicPlayerOpen = false
        fm.mailMessage = nil
        fm.mailSelection = []
        fm.dockerConfirmation = nil
        fm.vercelRoute = nil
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
    /// The height the screen leaves the pane. The panel never changes height while the screen stays the same.
    var room: CGFloat = .infinity
    var cal = Calendar.current
    /// nil: the real clock. Tests pin a day to reach months of 4, 5 and 6 weeks.
    var today: Date?
    @Environment(\.themeAccent) private var accent
    @State private var offset = 0
    private var now: Date { today ?? Date() }
    private var month: Date { cal.date(byAdding: .month, value: offset, to: now)! }

    /// The sizes that shrink on a short screen.
    private struct Metrics {
        var spacing: CGFloat, clock: CGFloat, weekday: CGFloat, day: CGFloat, weekSpacing: CGFloat
        var divider: CGFloat, rowPadding: CGFloat, rowSpacing: CGFloat
        /// The events section, its title included: below `least` the next, tighter layout is used.
        var least: CGFloat
        static let regular = Metrics(spacing: 8, clock: 28, weekday: 20, day: 30, weekSpacing: 2,
                                     divider: 2, rowPadding: 6, rowSpacing: 8, least: 174)
        static let compact = Metrics(spacing: 4, clock: 20, weekday: 16, day: 24, weekSpacing: 0,
                                     divider: 0, rowPadding: 3, rowSpacing: 0, least: 120)
    }

    /// The events section takes what the rest leaves, up to a title and 260 points of events; a little more when the
    /// screen has plenty.
    private static func eventsHeight(_ left: CGFloat) -> CGFloat {
        left < 284 ? left : min(364, max(284, left - 40))
    }

    private var days: [Date?] {
        let start = cal.date(from: cal.dateComponents([.year, .month], from: month))!
        let n = cal.range(of: .day, in: .month, for: start)!.count
        let lead = (cal.component(.weekday, from: start) - cal.firstWeekday + 7) % 7
        let cells: [Date?] = Array(repeating: nil, count: lead) + (0..<n).map { cal.date(byAdding: .day, value: $0, to: start) }
        // Always six weeks: a month of four or five would otherwise move the arrows.
        return cells + Array(repeating: nil, count: 42 - cells.count)
    }
    private var weekdays: [String] {
        let s = cal.veryShortStandaloneWeekdaySymbols
        return (0..<7).map { s[(cal.firstWeekday - 1 + $0) % 7].uppercased() }
    }

    var body: some View {
        OfferedHeight(height: room) {
            // The first layout that fits. Its height depends on the room alone, never on the month or the events.
            ViewThatFits(in: .vertical) {
                column(.regular)
                column(.compact)
                scrollingColumn(.compact)
            }
        }
        .onAppear { agenda.open(config: store.config) }
        .onChange(of: store.config.calendarEnabled) { _, _ in agenda.open(config: store.config) }
        .onChange(of: store.config.calendarDays) { _, _ in agenda.open(config: store.config) }
        .onChange(of: store.config.calendarExcludedIDs) { _, _ in agenda.open(config: store.config) }
    }

    private func column(_ m: Metrics) -> some View {
        FillColumn(room: room, spacing: m.spacing, height: { max(m.least, Self.eventsHeight($0)) }) {
            header(m)
            if store.config.calendarEnabled {
                events(scrolls: true).layoutValue(key: FillsColumn.self, value: true)
                Divider().padding(.vertical, m.divider)
            }
            footer(m)
        }
    }

    /// For a screen too short even for the compact column: the month and its arrows stay, the rest scrolls.
    private func scrollingColumn(_ m: Metrics) -> some View {
        FillColumn(room: room, spacing: m.spacing, height: { max(96, $0) }) {
            header(m)
            MoreBelowScrollView {
                VStack(alignment: .leading, spacing: m.spacing) {
                    if store.config.calendarEnabled {
                        events(scrolls: false)
                        Divider().padding(.vertical, m.divider)
                    }
                    footer(m)
                }
            }
            .layoutValue(key: FillsColumn.self, value: true)
        }
    }

    private func events(scrolls: Bool) -> some View {
        UpcomingEventsView(agenda: agenda, days: store.config.calendarDays, scrolls: scrolls) {
            agenda.open(config: store.config)
        }
    }

    private func header(_ m: Metrics) -> some View {
        Group {
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                VStack(alignment: .leading, spacing: 0) {
                    Text(ctx.date, format: .dateTime.hour().minute().second()).font(.system(size: m.clock, weight: .light))
                    Text(ctx.date, format: .dateTime.weekday(.wide).day().month(.wide).year())
                        .font(.system(size: 12)).flyoutSecondary()
                }
            }
            Divider()
            HStack {
                Text(month, format: .dateTime.month(.wide).year()).font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .accessibilityIdentifier("calendar.month")
                Spacer()
                nav("chevron.up") { offset -= 1 }.help(calendarText("Previous month", "Mes anterior"))
                    .accessibilityLabel(calendarText("Previous month", "Mes anterior"))
                    .accessibilityIdentifier("calendar.previous")
                nav("chevron.down") { offset += 1 }.help(calendarText("Next month", "Mes siguiente"))
                    .accessibilityLabel(calendarText("Next month", "Mes siguiente"))
                    .accessibilityIdentifier("calendar.next")
            }
            let cols = Array(repeating: GridItem(.flexible(), spacing: 0), count: 7)
            LazyVGrid(columns: cols, spacing: m.weekSpacing) {
                ForEach(Array(weekdays.enumerated()), id: \.offset) { _, d in
                    Text(d).font(.system(size: 10, weight: .medium)).flyoutSecondary().frame(height: m.weekday)
                }
                ForEach(Array(days.enumerated()), id: \.offset) { _, d in
                    if let d {
                        let today = cal.isDate(d, inSameDayAs: now)
                        Text("\(cal.component(.day, from: d))")
                            .font(.system(size: 12, weight: today ? .bold : .regular))
                            .foregroundStyle(today ? Color.white : Color.primary)
                            .frame(width: m.day, height: m.day)
                            .background(Circle().fill(today ? accent : Color.clear))
                    } else { Color.clear.frame(height: m.day) }
                }
            }
            Divider().padding(.vertical, m.divider)
        }
    }

    private func footer(_ m: Metrics) -> some View {
        VStack(alignment: .leading, spacing: m.rowSpacing) {
            Row(icon: "calendar", title: calendarText("Open Calendar", "Abrir Calendario")) { NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Calendar.app")) }
            Row(icon: "slider.horizontal.3", title: calendarText("Configure Calendar…", "Configurar calendario…")) {
                NotificationCenter.default.post(name: .flyoutHide, object: nil)
                SettingsWindowController.shared.show(detail: .calendar)
            }
            // Dimmed rather than removed on the current month: a row that appears would move the arrows.
            Row(icon: "arrow.uturn.backward", title: calendarText("Back to today", "Volver a hoy"), highlights: offset != 0) { offset = 0 }
                .disabled(offset == 0)
            LinkRow(title: calendarText("Notification settings", "Ajustes de notificaciones"), pane: "com.apple.Notifications-Settings.extension")
        }
        .environment(\.rowPadding, m.rowPadding)
    }

    func nav(_ icon: String, _ a: @escaping () -> Void) -> some View {
        Button(action: a) {
            // Without a content shape a plain button only takes clicks on the drawn chevron, about 10 × 6 points.
            Image(systemName: icon).font(.system(size: 11, weight: .semibold)).frame(width: 26, height: 22)
                .contentShape(Rectangle())
        }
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
                HStack {
                    Text(tx("AI plan usage", "Uso de planes de IA")).font(.system(size: 17, weight: .semibold))
                        .layoutPriority(1)
                    Spacer(minLength: 8)
                    let settingsTitle = tx("Settings", "Configuración")
                    Button {
                        NotificationCenter.default.post(name: .flyoutHide, object: nil)
                        SettingsWindowController.shared.show(detail: .usage)
                    } label: {
                        Image(systemName: "gearshape")
                            .font(.system(size: 13, weight: .medium))
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plainPointer)
                    .help(settingsTitle)
                    .accessibilityLabel(settingsTitle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Picker(tx("AI plan usage", "Uso de planes de IA"), selection: $tab) {
                    Text(tx("Usage", "Uso")).tag(Tab.usage)
                    Text(tx("Resets \(resetCount)", "Restablecimientos \(resetCount)")).monospacedDigit().tag(Tab.resets)
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.small)
                if providers.isEmpty {
                    Text(tx("No usage data available", "No hay datos de uso disponibles"))
                        .font(.system(size: 12)).flyoutSecondary()
                } else if tab == .resets {
                    UsageResetsPane(providers: providers, now: context.date)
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
                        UsageForecastRow(line: forecastLine, secondary: FlyoutStyle.secondary(dark: scheme == .dark),
                                         tertiary: FlyoutStyle.tertiary(dark: scheme == .dark),
                                         iconColor: StatusColor.color(forecastLine.tone == .critical ? .critical : .attention,
                                                                      dark: scheme == .dark))
                            .accessibilityHidden(true)
                            .help(forecastLine.help ?? forecastLine.text)
                    } else if let staleDate, staleDate != state.reading?.date {
                        Text(age(staleDate, now: now)).font(.system(size: 10.5)).flyoutSecondary()
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityValue(
                    tx("\(remaining)% left", "\(remaining)% restante")
                    + (forecastLine.map { ". " + $0.spokenText } ?? "")
                )
                .accessibilityHint(forecastLine?.help ?? "")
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

