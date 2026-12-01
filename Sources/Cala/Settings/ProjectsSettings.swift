import AppKit
import SwiftUI

struct ProjectsSettingsPane: View {
    @ObservedObject var store: ConfigStore
    @ObservedObject private var permissions = PermissionCenter.shared
    let openIntegrations: () -> Void

    var body: some View {
        Card {
            SettingRow(title: tx("Connections", "Conexiones"),
                       caption: tx("GitHub, Vercel and Sentry", "GitHub, Vercel y Sentry")) {
                Button(action: openIntegrations) {
                    HStack(spacing: 4) {
                        Text(SettingsPane.integrations.title)
                        SettingsDetailChevron()
                    }
                }
                .buttonStyle(.plain)
                .settingsPointer()
            }
        }

        Card {
            SettingRow(title: tx("Code editor", "Editor de código"),
                       caption: tx("Used to open local clones and server folders.", "Se usa para abrir clones locales y carpetas de servidores.")) {
                Picker(tx("Code editor", "Editor de código"), selection: $store.config.preferredCodeEditor) {
                    Text(tx("Automatic", "Automático")).tag("")
                    ForEach(ProjectsEditor.allCases, id: \.rawValue) { editor in
                        Text(editor.name).tag(editor.rawValue)
                    }
                }
                .labelsHidden()
                .frame(width: 170)
            }
        }

        Card {
            SettingRow(title: tx("Notify me when something fails", "Avisarme cuando algo falle"),
                       caption: tx("Pull request checks, default branch checks and production deploys.",
                                   "Comprobaciones de PRs y de la rama principal, y despliegues de producción.")) {
                Toggle(tx("Notify me when something fails", "Avisarme cuando algo falle"), isOn: $store.config.projectsNotify)
                    .toggleStyle(.switch).labelsHidden()
            }
            if store.config.projectsNotify && !permissions.granted(.notifications) {
                RowDivider()
                PermissionCard(kind: .notifications)
            }
        }
    }
}

extension ProjectsGitHubStatus {
    var settingsText: String {
        switch self {
        case .checking: tx("Checking…", "Comprobando…")
        case .missing: tx("Not connected · GitHub CLI is missing", "Sin conectar · falta GitHub CLI")
        case .signedOut: tx("Not connected", "Sin conectar")
        case .connected(let login): tx("Connected as \(login)", "Conectado como \(login)")
        case .failed(let problem):
            tx("Couldn’t check the connection (\(problem.text)).", "No se pudo comprobar la conexión (\(problem.text)).")
        }
    }
}

extension ProjectsConnection {
    func settingsText(for provider: ProjectsProvider) -> String {
        switch self {
        case .checking: tx("Checking…", "Comprobando…")
        case .disconnected: tx("Not configured", "Sin configurar")
        case .connected: tx("Connected", "Conectado")
        case .failed(let problem):
            switch problem {
            case .sentryPermission, .sentryNoOrganizations: problem.text
            case .invalidToken, .accessDenied: ProjectsProblem.tokenRejectionText
            default: tx("Couldn’t check the connection (\(problem.text)).", "No se pudo comprobar la conexión (\(problem.text)).")
            }
        case .partial:
            if hasTokenRejection {
                tx("Token rejected for some reads. Review the steps below.",
                   "Token rechazado en algunas lecturas. Revisa los pasos de abajo.")
            } else {
                errorText(for: provider) ?? tx("Partial connection", "Conexión parcial")
            }
        }
    }
}

struct ProjectsGitHubSettings: View {
    @ObservedObject private var service = ProjectsService.shared
    @Environment(\.settingsSnapshot) private var snapshot
    @State private var recheck = 0
    @State private var copied = false

    private let loginCommand = "gh auth login --hostname github.com --web --skip-ssh-key"
    private let statusCommand = "gh auth status --hostname github.com"

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(service.githubStatus.settingsText).font(.system(size: 13, weight: .medium))
                    Spacer()
                    Button(tx("Check connection", "Probar conexión")) { recheck += 1 }
                        .settingsPointer()
                        .disabled(service.refreshing)
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text(tx("1. If you need it, install GitHub CLI.", "1. Si te hace falta, instala GitHub CLI."))
                    Link(tx("Open GitHub CLI website", "Abrir sitio de GitHub CLI"), destination: URL(string: "https://cli.github.com/")!)
                        .settingsPointer()
                    Text(tx("2. Run this command in Terminal and authorize GitHub CLI in your browser.",
                            "2. Ejecuta este comando en Terminal y autoriza GitHub CLI en el navegador."))
                    HStack {
                        command(loginCommand)
                        Button(copied ? tx("Copied", "Copiado") : tx("Copy command", "Copiar comando")) {
                            NSPasteboard.general.clearContents()
                            copied = NSPasteboard.general.setString(loginCommand, forType: .string)
                        }
                        .settingsPointer()
                    }
                    Text(tx("3. Check your sign-in in Terminal, then return to Cala and check the connection.",
                            "3. Comprueba tu sesión en Terminal. Luego vuelve a Cala y prueba la conexión."))
                    command(statusCommand)
                }
                .font(.system(size: 12))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
        .task(id: recheck) {
            if snapshot == nil { await service.checkGitHubSettings(force: recheck > 0) }
        }
    }

    private func command(_ text: String) -> some View {
        Text(text).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
    }
}

struct ProjectsTokenSettings: View {
    let provider: ProjectsProvider
    @ObservedObject private var service = ProjectsService.shared
    @Environment(\.settingsSnapshot) private var snapshot
    @State private var token = ""
    @State private var saving = false
    @State private var guideExpanded = false
    @State private var problem: String?

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                Text(connection.settingsText(for: provider))
                    .font(.system(size: 13, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    SecureField(tx("\(provider.name) token", "Token de \(provider.name)"), text: $token)
                        .textFieldStyle(.roundedBorder)
                        .disabled(saving)
                        .onSubmit { if canSave { update(token) } }
                    Button(tx("Save and test", "Guardar y probar")) { update(token) }
                        .settingsPointer()
                        .disabled(!canSave)
                }
                HStack {
                    if connection.canDisconnect {
                        Button(tx("Check connection", "Probar conexión")) {
                            problem = nil
                            service.checkTokenSettings(provider, force: true)
                        }
                        .settingsPointer()
                        .disabled(busy)
                        Button(tx("Remove", "Quitar")) { update(nil) }
                            .settingsPointer()
                            .disabled(busy)
                    }
                    if busy { ProgressView().controlSize(.small) }
                }
                if let problem {
                    Text(problem).font(.system(size: 12)).foregroundStyle(.secondary)
                }
                Button {
                    guideExpanded.toggle()
                } label: {
                    Label(tx("How to create a token", "Cómo crear el token"),
                          systemImage: guideExpanded ? "chevron.down" : "chevron.right")
                }
                .buttonStyle(.plain)
                .settingsPointer()
                .accessibilityValue(guideExpanded ? tx("Expanded", "Expandido") : tx("Collapsed", "Contraído"))

                if guideExpanded {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                            Text("\(index + 1). \(step)").fixedSize(horizontal: false, vertical: true)
                        }
                        if provider == .vercel {
                            Text(tx("Vercel access tokens have no read-only option. Cala only reads data and stores the token in Keychain.",
                                    "Vercel no ofrece tokens de solo lectura. Cala solo lee datos y guarda el token en el Llavero."))
                                .foregroundStyle(.secondary)
                        }
                        Link(tx("Open token creation page", "Abrir página de creación"), destination: tokenURL)
                            .settingsPointer()
                    }
                    .font(.system(size: 12))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
        .task {
            if snapshot == nil { service.checkTokenSettings(provider) }
        }
    }

    private var steps: [String] {
        switch provider {
        case .vercel:
            [
                tx("In your Vercel account, go to Settings → Tokens.", "En tu cuenta de Vercel, entra en Settings → Tokens."),
                tx("Name the token Cala.", "Ponle Cala como nombre al token."),
                tx("Under Scope, pick your team and select All Projects if shown. Pick Full Account if you use multiple teams or personal projects.",
                   "En Scope, elige tu equipo y selecciona All Projects si aparece. Elige Full Account si usas varios equipos o proyectos personales."),
                tx("Choose 90 days if available, then click Create. Cala will tell you when the token stops working.",
                   "Elige 90 días si aparece esa opción y pulsa Create. Cala te avisará cuando el token deje de funcionar."),
                tx("Copy the token and paste it here. Vercel shows it only once.",
                   "Copia el token y pégalo aquí. Vercel lo muestra una sola vez.")
            ]
        case .sentry:
            [
                tx("Go to Personal Tokens and click Create New Token. Choose a Personal Token. Organization Tokens won’t work in Cala.",
                   "Entra en Personal Tokens y pulsa Create New Token. Usa un Personal Token. Los Organization Tokens no funcionan en Cala."),
                tx("In Name, enter Cala.", "En Name, escribe Cala."),
                tx("In Permissions, set Organization and Issue & Event to Read. Leave everything else at No Access. The preview should show org:read and event:read.",
                   "En Permissions, pon Organization e Issue & Event en Read. Deja el resto en No Access. La vista previa debe mostrar org:read y event:read."),
                tx("Click Create Token, copy the token and paste it here.",
                   "Pulsa Create Token, copia el token y pégalo aquí.")
            ]
        }
    }

    private var tokenURL: URL {
        switch provider {
        case .vercel: URL(string: "https://vercel.com/account/settings/tokens")!
        case .sentry: URL(string: "https://sentry.io/settings/account/api/auth-tokens/new-token/")!
        }
    }

    private var connection: ProjectsConnection { service.settingsConnection(provider) }
    private var busy: Bool { saving || service.checkingTokens.contains(provider) }
    private var canSave: Bool { !busy && !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func update(_ value: String?) {
        saving = true
        problem = nil
        Task {
            defer { saving = false }
            do {
                try await service.save(value, for: provider)
                token = ""
            } catch {
                let issue = ProjectsProblem(error)
                if case .sentryPermission = issue {
                    problem = tx("The new token wasn’t saved. \(issue.text)", "No se guardó el token nuevo. \(issue.text)")
                    guideExpanded = true
                } else if issue == .sentryNoOrganizations {
                    problem = tx("The new token wasn’t saved. \(issue.text)", "No se guardó el token nuevo. \(issue.text)")
                } else if issue.isTokenRejection {
                    problem = ProjectsProblem.tokenRejectionText
                    guideExpanded = true
                } else if value == nil || issue == .keychain {
                    problem = tx("Couldn’t save the change (\(issue.text)).", "No se pudo guardar el cambio (\(issue.text)).")
                } else {
                    problem = tx("Couldn’t test the connection (\(issue.text)).", "No se pudo probar la conexión (\(issue.text)).")
                }
            }
        }
    }
}
