import AppKit
import SwiftUI

enum SettingsDetail: String, Identifiable {
    case cpuMemory, disk, weather, music, projects, mail, tasks, calendar, usage, user, github, vercel, neon, sentry

    static let integrations: [Self] = [.mail, .tasks, .calendar, .usage, .github, .vercel, .neon, .sentry]
    var id: String { rawValue }

    var home: SettingsPane {
        switch self {
        case .cpuMemory, .disk, .weather, .music, .projects, .user: .tray
        case .mail, .tasks, .calendar, .usage, .github, .vercel, .neon, .sentry: .integrations
        }
    }

    var title: String {
        switch self {
        case .cpuMemory: tx("CPU and memory", "CPU y memoria")
        case .disk: tx("Disk", "Disco")
        case .weather: TrayItems.weather.title
        case .music: TrayItems.music.title
        case .projects: tx("Projects", "Proyectos")
        case .mail: tx("Mail", "Correo")
        case .tasks: tx("Tasks", "Tareas")
        case .calendar: tx("Calendar", "Calendario")
        case .usage: TrayItems.usage.title
        case .user: TrayItems.user.title
        case .github: ProjectsSource.github.rawValue
        case .neon: TrayItems.neon.title
        case .vercel: ProjectsProvider.vercel.name
        case .sentry: ProjectsProvider.sentry.name
        }
    }

    @ViewBuilder var icon: some View {
        switch self {
        case .cpuMemory: Image(systemName: "cpu")
        case .disk: Image(systemName: "internaldrive")
        case .weather: Image(systemName: TrayItems.weather.symbol)
        case .music: Image(systemName: TrayItems.music.symbol)
        case .projects: Image(systemName: "chevron.left.forwardslash.chevron.right")
        case .mail: Image(systemName: "envelope.fill")
        case .tasks: Image(systemName: "checklist")
        case .calendar: Image(systemName: "calendar")
        case .usage: Image(systemName: TrayItems.usage.symbol)
        case .user: Image(systemName: TrayItems.user.symbol)
        case .github: Image(systemName: "chevron.left.forwardslash.chevron.right")
        case .neon: NeonMark(size: 13)
        case .vercel: Image(systemName: "triangle.fill")
        case .sentry: Image(systemName: "exclamationmark.triangle")
        }
    }

    var projectsProvider: ProjectsProvider? {
        switch self {
        case .vercel: .vercel
        case .sentry: .sentry
        default: nil
        }
    }

    var integrationDescription: String {
        switch self {
        case .mail: tx("Mail accounts and sync", "Cuentas de correo y sincronización")
        case .tasks: tx("Google Tasks lists in the tray", "Listas de Google Tasks en la bandeja")
        case .calendar: tx("Upcoming events in the taskbar clock", "Próximos eventos en el reloj de la barra")
        case .usage: tx("Local sessions and quota alerts", "Sesiones locales y alertas de cuota")
        case .github: tx("GitHub CLI session", "Sesión de GitHub CLI")
        case .vercel: tx("Deployments", "Despliegues")
        case .neon: tx("Free plan quota left", "Cuota gratuita que queda")
        case .sentry: tx("Production issues", "Incidencias de producción")
        case .cpuMemory, .disk, .weather, .music, .projects, .user: ""
        }
    }

    var subtitle: String? {
        switch self {
        case .mail:
            tx("Connect Gmail, iCloud Mail, or Yahoo Mail with an app password stored in the Keychain. Google Workspace works if your administrator allows IMAP and app passwords. Cala doesn’t support Outlook or Hotmail.",
               "Conecta Gmail, Mail de iCloud o Yahoo Mail con una contraseña de aplicación guardada en el Llavero. Google Workspace funciona si tu administrador permite IMAP y las contraseñas de aplicación. Cala no admite Outlook ni Hotmail.")
        case .tasks:
            tx("Add, complete and plan your Google Tasks from the tray. They sync with Google Tasks on your phone, Gmail and Google Calendar.",
               "Añade, completa y planifica tus Google Tasks desde la bandeja. Se sincronizan con Google Tasks en tu celular, Gmail y Google Calendar.")
        case .calendar:
            tx("Upcoming events from the calendars in the taskbar clock.", "Próximos eventos de los calendarios del reloj de la barra de tareas.")
        case .usage:
            tx("Claude and Codex plan usage in one tray control.", "El uso de tus planes de Claude y Codex en un solo control de la bandeja.")
        case .neon:
            tx("See how much Free plan transfer and compute each project has left.",
               "Mira cuánta transferencia y cómputo gratuitos le quedan a cada proyecto.")
        case .cpuMemory, .disk, .weather, .music, .projects, .user, .github, .vercel, .sentry: nil
        }
    }
}

struct IntegrationsPane: View {
    let open: (SettingsDetail) -> Void
    @ObservedObject private var projects = ProjectsService.shared
    @ObservedObject private var neon = NeonQuotaStore.shared
    @Environment(\.settingsSnapshot) private var snapshot

    var body: some View {
        Card {
            ForEach(SettingsDetail.integrations) { detail in
                SettingsDetailLink(detail: detail, open: open) {
                    HStack(spacing: 12) {
                        detail.icon.frame(width: 22).foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(detail.title).font(.system(size: 13, weight: .medium))
                            Text(caption(for: detail)).font(.system(size: 11.5)).foregroundStyle(.secondary)
                                .lineLimit(detail == .neon ? nil : 1)
                        }
                        Spacer(minLength: 8)
                        SettingsDetailChevron()
                    }
                    .padding(.leading, 16)
                    .padding(.trailing, SettingsDetailRowLayout.trailingInset)
                    .frame(minHeight: SettingsDetailRowLayout.height)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .settingsPointer()
                .accessibilityValue(caption(for: detail))
                .overlay(alignment: .top) {
                    if detail != .mail { RowDivider().allowsHitTesting(false) }
                }
            }
        }
        .task {
            guard snapshot == nil else { return }
            checkTokens()
            await projects.checkGitHubSettings()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            guard snapshot == nil, notification.object as? NSWindow === SettingsWindowController.shared.window else { return }
            checkTokens()
        }
    }

    private func checkTokens() {
        for provider in ProjectsProvider.allCases { projects.checkTokenSettings(provider) }
    }

    private func caption(for detail: SettingsDetail) -> String {
        if snapshot == nil {
            if detail == .github { return projects.githubStatus.settingsText }
            if detail == .neon {
                let status = neon.problem != nil ? tx("Needs attention", "Requiere atención")
                    : neon.connected ? tx("Connected", "Conectado") : tx("Not connected", "Sin conectar")
                return detail.integrationDescription + " · " + status
            }
            if let provider = detail.projectsProvider {
                return projects.settingsDisplayConnection(provider).settingsText(for: provider)
            }
        }
        return detail.integrationDescription
    }
}

struct SettingsDetailPage: View {
    let detail: SettingsDetail
    let origin: SettingsPane
    @ObservedObject var store: ConfigStore
    let back: () -> Void
    let open: (SettingsPane) -> Void
    @Environment(\.settingsSnapshot) private var snapshot

    var body: some View {
        let modules = snapshot?.modules ?? store.config.modules
        VStack(alignment: .leading, spacing: 22) {
            Button(action: back) { Label(origin.title, systemImage: "chevron.left") }
                .buttonStyle(.link)
                .settingsPointer()
                .accessibilityLabel(tx("Back to \(origin.title)", "Volver a \(origin.title)"))
            VStack(alignment: .leading, spacing: 4) {
                Text(detail.title).font(.system(size: 28, weight: .bold)).accessibilityAddTraits(.isHeader)
                if let subtitle = detail.subtitle {
                    Text(subtitle).font(.system(size: 13)).foregroundStyle(.secondary)
                }
            }
            if detail != .user && !ModulePlan.effective(modules).tray {
                TrayDependencyCard(store: store)
                InactiveSettingsNote()
            }
            contents
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { if snapshot == nil { PermissionCenter.shared.beginWatching() } }
        .onDisappear { if snapshot == nil { PermissionCenter.shared.endWatching() } }
    }

    @ViewBuilder private var contents: some View {
        switch detail {
        case .cpuMemory: CPUSettingsPane(store: store)
        case .disk: Card { DiskFolderSettings(store: store).padding(16) }
        case .weather: WeatherSettingsPane(store: store)
        case .music: MusicSettingsPane(store: store)
        case .projects: ProjectsSettingsPane(store: store, openIntegrations: { open(.integrations) })
        case .mail: MailSettingsPane(service: snapshot?.mail ?? MailService.shared)
        case .tasks: TasksSettingsPane(service: TasksService.shared)
        case .calendar: CalendarSettingsPane(store: store)
        case .usage: UsageSettingsPane(store: store)
        case .user: LoginFocusSetting()
        case .github: ProjectsGitHubSettings()
        case .vercel: ProjectsTokenSettings(provider: .vercel)
        case .neon: NeonSettings(store: store)
        case .sentry: ProjectsTokenSettings(provider: .sentry)
        }
    }
}

private struct LoginFocusSetting: View {
    @AppStorage(LoginFocusHelper.directSwitchFailedKey) private var sawDirectSwitchFailure = false
    @State private var status: LoginFocusHelper.Status?
    @State private var busy = false
    @State private var actionFailed = false

    private var caption: String {
        switch status {
        case .current:
            return tx("When macOS shows the login screen, the account you chose is ready for its password.",
                      "Cuando macOS muestra la pantalla de inicio de sesión, la cuenta que elegiste queda lista para ingresar su contraseña.")
        case .outdated:
            return tx("An update is available. Enter an administrator password to install it.",
                      "Hay una actualización disponible. Introduce una contraseña de administrador para instalarla.")
        case .unreachable:
            return tx("The helper isn't responding. Reinstall it or remove it.",
                      "El ayudante no responde. Vuelve a instalarlo o quítalo.")
        case .absent:
            return tx("Select the account you chose on the login screen. Enable the helper once with an administrator password.",
                      "Marca en la pantalla de inicio de sesión la cuenta que elegiste. Activa el ayudante una vez con una contraseña de administrador.")
        case nil:
            return tx("Checking the helper…", "Comprobando el ayudante…")
        }
    }

    private var showsHelperControls: Bool {
        let macOS27 = OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)
        return ProcessInfo.processInfo.isOperatingSystemAtLeast(macOS27) || sawDirectSwitchFailure ||
            (status.map { $0 != .absent } ?? LoginFocusHelper.hasInstalledFiles)
    }

    var body: some View {
        Card {
            if showsHelperControls {
                row
                Text(tx("On macOS 27, enable this so the login window selects the account you chose.",
                        "En macOS 27, actívalo para que la ventana de inicio de sesión marque la cuenta que elegiste."))
                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                Text(tx("Once per Mac, for every account.", "Una vez por Mac, para todas las cuentas."))
                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
            } else {
                Text(tx("On this version of macOS, Cala can switch directly to the account you choose without a helper.",
                        "En esta versión de macOS, Cala puede cambiar directamente a la cuenta que elijas sin ayudante."))
                    .font(.system(size: 13)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
        }
        .onAppear { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
        .alert(tx("Cala couldn't change the helper", "Cala no pudo cambiar el ayudante"), isPresented: $actionFailed) {
            Button(tx("OK", "Aceptar"), role: .cancel) {}
        }
    }

    private var row: some View {
        SettingRow(title: tx("Select account at login", "Marcar cuenta al iniciar sesión"), caption: caption) {
            HStack(spacing: 8) {
                switch status {
                case .absent:
                    Button(tx("Enable helper…", "Activar ayudante…")) { manage(.install) }
                case .outdated:
                    Button(tx("Update helper…", "Actualizar ayudante…")) { manage(.install) }
                case .unreachable:
                    Button(tx("Reinstall helper…", "Reinstalar ayudante…")) { manage(.install) }
                case .current, nil:
                    EmptyView()
                }
                if let status, status != .absent {
                    Button(tx("Remove helper…", "Quitar ayudante…")) { manage(.remove) }
                }
            }
            .controlSize(.small)
            .disabled(busy)
        }
    }

    private func refresh() {
        guard !busy else { return }
        busy = true
        DispatchQueue.global(qos: .utility).async {
            let latest = LoginFocusHelper.status()
            DispatchQueue.main.async {
                status = latest
                busy = false
            }
        }
    }

    private func manage(_ action: LoginFocusHelper.Action) {
        guard !busy else { return }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            let success = LoginFocusHelper.manage(action)
            let latest = LoginFocusHelper.status()
            DispatchQueue.main.async {
                status = latest
                actionFailed = !success
                busy = false
            }
        }
    }
}

struct InactiveSettingsNote: View {
    var body: some View {
        Text(tx("You can change these settings now. They’ll take effect when you enable the module.",
                "Puedes cambiar estos ajustes ahora. Se aplicarán al activar el módulo."))
            .font(.system(size: 12)).foregroundStyle(.secondary)
    }
}

enum SettingsDetailRowLayout {
    static let height: CGFloat = 44
    static let trailingInset: CGFloat = 25
    // A plain macOS List adds padding outside its explicit row insets.
    static let listTrailingInset = trailingInset - 9
}

struct SettingsDetailChevron: View {
    var body: some View {
        Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Color.secondary).frame(width: 28, height: 28)
            .contentShape(Rectangle())
    }
}

struct SettingsDetailLink<LinkLabel: View>: View {
    let detail: SettingsDetail
    let open: (SettingsDetail) -> Void
    @ViewBuilder var label: LinkLabel
    @Environment(\.settingsDetailFocus) private var focus

    var body: some View {
        if let focus { button.focused(focus, equals: detail) }
        else { button }
    }

    private var button: some View {
        let title = tx("Configure \(detail.title)", "Configurar \(detail.title)")
        return Button { open(detail) } label: { label }
            .help(title)
            .accessibilityLabel(title)
    }
}

private struct SettingsDetailFocusKey: EnvironmentKey {
    static let defaultValue: FocusState<SettingsDetail?>.Binding? = nil
}

extension EnvironmentValues {
    var settingsDetailFocus: FocusState<SettingsDetail?>.Binding? {
        get { self[SettingsDetailFocusKey.self] }
        set { self[SettingsDetailFocusKey.self] = newValue }
    }
}
