import AppKit
import SwiftUI

@MainActor
struct NeonSettingsCard: View {
    enum Status: Equatable {
        case notConnected, connecting, connected(projects: Int, readAt: Date?), problem(NeonProblem, connected: Bool)

        var isConnected: Bool {
            switch self {
            case .connected, .problem(_, true): true
            default: false
            }
        }

        var issue: NeonProblem? {
            if case .problem(let issue, _) = self { return issue }
            return nil
        }
    }

    let status: Status
    let toolName: String?
    let toolChecked: Bool
    let projectsHidden: Bool
    var trayEnabled = true
    var refreshing = false
    let connect: () -> Void
    let disconnect: () -> Void
    let check: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var copied: String?
    @State private var copyReset: Task<Void, Never>?

    static var notifyTitle: String {
        tx("Notify me when quota runs low", "Avisarme cuando quede poca cuota")
    }

    static var notifyCaption: String {
        tx("At 75%, 90% and 100% used, or when the pace won’t last the cycle.",
           "Al 75%, 90% y 100% de uso, o si el ritmo no alcanza para el ciclo.")
    }

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 13) {
                if status != .connecting { statusLine }
                if let issue = status.issue {
                    Label(NeonText.problem(issue, connected: status.isConnected), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(NeonText.color(.warning, muted: false, dark: scheme == .dark))
                        .fixedSize(horizontal: false, vertical: true)
                }
                if status.isConnected {
                    if let issue = status.issue {
                        if NeonText.installationProblem(issue) { installStep }
                        if issue == .signedOut { signInStep }
                    }
                    connectionActions
                    Text(tx("Disconnecting stops Cala from reading. It doesn’t sign you out of neonctl.",
                            "Al desconectar, Cala deja de leer. No cierra tu sesión de neonctl."))
                        .foregroundStyle(.secondary)
                } else if toolChecked || toolName != nil || status == .connecting {
                    installStep
                    signInStep
                    Text(tx("3. Come back here and connect.", "3. Vuelve aquí y conecta."))
                    if status == .connecting {
                        HStack(spacing: 7) {
                            ProgressView().controlSize(.mini).accessibilityHidden(true)
                            Text(tx("Connecting…", "Conectando…"))
                        }
                        .frame(minHeight: 24)
                    } else {
                        Button(tx("Connect", "Conectar"), action: connect)
                            .buttonStyle(.borderedProminent)
                            .settingsPointer()
                    }
                } else {
                    Text(tx("Looking for Neon CLI…", "Buscando Neon CLI…"))
                        .foregroundStyle(.secondary)
                }
                if projectsHidden {
                    Label(tx("Projects is hidden in the tray, so Cala pauses automatic updates. Connect still reads your usage once.",
                             "Proyectos está oculto en la bandeja y Cala pausa las actualizaciones automáticas. Conectar lee tu consumo una vez."),
                          systemImage: "eye.slash")
                        .foregroundStyle(.secondary)
                }
                Text(tx("Cala only reads your usage. The session belongs to neonctl, which may renew it; Cala never opens or stores it.",
                        "Cala solo lee tu consumo. La sesión pertenece a neonctl, que puede renovarla; Cala no la abre ni la guarda."))
                    .foregroundStyle(.secondary)
            }
            .font(.system(size: 12))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
        .onDisappear {
            copyReset?.cancel()
            copied = nil
        }
    }

    @ViewBuilder private var statusLine: some View {
        switch status {
        case .notConnected:
            Label(tx("Not connected", "Sin conectar"), systemImage: "circle").foregroundStyle(.secondary)
        case .connecting:
            EmptyView()
        case .connected(let count, let readAt):
            Label(connectedText(count: count, readAt: readAt), systemImage: "checkmark.circle.fill")
                .foregroundStyle(StatusColor.color(.ok))
        case .problem:
            Text(tx("Needs attention", "Requiere atención")).fontWeight(.semibold)
        }
    }

    private func connectedText(count: Int, readAt: Date?) -> String {
        guard readAt != nil else { return tx("Connected", "Conectado") }
        return count == 1 ? tx("Connected · 1 project", "Conectado · 1 proyecto")
            : tx("Connected · \(count) projects", "Conectado · \(count) proyectos")
    }

    @ViewBuilder private var installStep: some View {
        if toolName != nil, status.issue != .toolMissing {
            Label(tx("Neon CLI is installed.", "Neon CLI está instalado."), systemImage: "checkmark.circle.fill")
                .foregroundStyle(StatusColor.color(.ok))
        }
        if toolName == nil || status.issue.map(NeonText.installationProblem) == true {
            VStack(alignment: .leading, spacing: 6) {
                if toolName == nil || status.issue == .toolMissing {
                    Text(tx("1. Install Neon CLI.", "1. Instala Neon CLI."))
                    command("brew install neonctl")
                }
                Link(destination: URL(string: "https://neon.com/docs/cli/install")!) {
                    HStack(spacing: 4) {
                        Text(tx("Other ways to install", "Otras formas de instalarlo"))
                        Image(systemName: "arrow.up.right").font(.system(size: 9)).accessibilityHidden(true)
                    }
                }
                .settingsPointer()
            }
        }
    }

    private var signInStep: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(tx("2. Sign in from Terminal. Your browser will open.",
                    "2. Inicia sesión desde Terminal. Se abrirá tu navegador."))
            command("\(toolName ?? "neon") login")
        }
    }

    private var connectionActions: some View {
        HStack(spacing: 8) {
            Button(tx("Check now", "Comprobar ahora"), action: check)
                .buttonStyle(.borderedProminent)
                .settingsPointer()
                .disabled(refreshing || projectsHidden || !trayEnabled)
            if refreshing { ProgressView().controlSize(.mini).accessibilityLabel(NeonText.reading) }
            Button(tx("Disconnect", "Desconectar"), action: disconnect)
                .settingsPointer()
        }
    }

    private func command(_ value: String) -> some View {
        let confirmed = copied == value
        return HStack(spacing: 10) {
            Text(value).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
            Button(confirmed ? tx("Copied", "Copiado") : tx("Copy", "Copiar")) {
                copyReset?.cancel()
                NSPasteboard.general.clearContents()
                guard NSPasteboard.general.setString(value, forType: .string) else {
                    copied = nil
                    return
                }
                copied = value
                copyReset = Task { @MainActor in
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    guard !Task.isCancelled else { return }
                    copied = nil
                }
            }
            .settingsPointer()
            .accessibilityLabel(confirmed ? tx("Copied command: \(value)", "Comando copiado: \(value)")
                                          : tx("Copy command: \(value)", "Copiar comando: \(value)"))
        }
    }
}

struct NeonSettings: View {
    @ObservedObject var store: ConfigStore
    @ObservedObject private var neon = ProjectsService.shared.neon
    @ObservedObject private var permissions = PermissionCenter.shared
    @Environment(\.settingsSnapshot) private var snapshot

    var body: some View {
        let modules = snapshot?.modules ?? store.config.modules
        let connected = store.config.neonConnected
        NeonSettingsCard(status: status(connected: connected), toolName: neon.toolName, toolChecked: neon.toolChecked,
                         projectsHidden: store.config.place(trayProjects) == .hidden,
                         trayEnabled: ModulePlan.effective(modules).tray, refreshing: neon.refreshing,
                         connect: neon.connect, disconnect: neon.disconnect, check: neon.refresh)
        .task { if snapshot == nil { neon.checkTool() } }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            guard snapshot == nil, notification.object as? NSWindow === SettingsWindowController.shared.window else { return }
            neon.checkTool()
        }

        if connected {
            Card {
                SettingRow(title: NeonSettingsCard.notifyTitle, caption: NeonSettingsCard.notifyCaption) {
                    Toggle(NeonSettingsCard.notifyTitle, isOn: $store.config.neonNotify).toggleStyle(.switch).labelsHidden()
                }
                if store.config.neonNotify && !permissions.granted(.notifications) {
                    RowDivider()
                    PermissionCard(kind: .notifications,
                                   why: tx("Cala can alert you when Neon quota runs low.",
                                           "Cala puede avisarte cuando quede poca cuota de Neon."))
                }
            }
        }
    }

    private func status(connected: Bool) -> NeonSettingsCard.Status {
        if neon.connecting { return .connecting }
        if let problem = neon.problem { return .problem(problem, connected: connected) }
        if connected { return .connected(projects: neon.snapshot?.projects.count ?? 0, readAt: neon.snapshot?.readAt) }
        return .notConnected
    }
}
