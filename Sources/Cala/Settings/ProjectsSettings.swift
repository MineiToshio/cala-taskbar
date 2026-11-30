import SwiftUI

struct ProjectsSettingsPane: View {
    @ObservedObject var store: ConfigStore
    @ObservedObject private var service = ProjectsService.shared
    @ObservedObject private var permissions = PermissionCenter.shared
    @Environment(\.settingsSnapshot) private var snapshot
    @State private var recheck = 0

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                SectionTitle(text: tx("GitHub", "GitHub"))
                switch service.githubStatus {
                case .checking:
                    Text(tx("Checking GitHub CLI…", "Comprobando GitHub CLI…")).foregroundStyle(.secondary)
                case .missing:
                    Text(tx("Install GitHub CLI", "Instala GitHub CLI"))
                    command(tx("brew install gh", "brew install gh"))
                    command(tx("gh auth login", "gh auth login"))
                case .signedOut:
                    Text(tx("Run gh auth login", "Ejecuta gh auth login"))
                    command(tx("gh auth login", "gh auth login"))
                case .connected(let login):
                    Label(tx("Connected as \(login)", "Conectado como \(login)"), systemImage: "checkmark.circle")
                case .failed(let problem):
                    Text(tx("GitHub: \(problem.text)", "GitHub: \(problem.text)")).foregroundStyle(.secondary)
                }
                Button(tx("Check connection", "Comprobar conexión")) { recheck += 1 }
                    .disabled(service.refreshing)
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(16)
        }

        ForEach(ProjectsProvider.allCases) { provider in
            ProjectsTokenSettings(provider: provider, service: service)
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
        .task(id: recheck) {
            if snapshot == nil { await service.checkSettings(force: recheck > 0) }
        }
    }

    private func command(_ text: String) -> some View {
        Text(text).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
    }
}

private struct ProjectsTokenSettings: View {
    let provider: ProjectsProvider
    @ObservedObject var service: ProjectsService
    @State private var token = ""
    @State private var saving = false
    @State private var problem: ProjectsProblem?

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                SectionTitle(text: provider.name)
                status
                HStack {
                    SecureField(tx("\(provider.name) token", "Token de \(provider.name)"), text: $token)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { if canSave { update(token) } }
                    Button(tx("Save", "Guardar")) { update(token) }.disabled(!canSave)
                    if service.connection(provider).canDisconnect {
                        Button(tx("Disconnect", "Desconectar")) { update(nil) }.disabled(saving)
                    }
                }
                Link(tx("Create token", "Crear token"), destination: tokenURL)
                if provider == .sentry {
                    Text(tx("Scopes: org:read, project:read, event:read", "Permisos: org:read, project:read, event:read"))
                        .font(.system(size: 11.5)).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if let problem {
                    Text(tx("Couldn’t save the change (\(problem.text)).", "No se pudo guardar el cambio (\(problem.text))."))
                        .font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(16)
        }
    }

    @ViewBuilder private var status: some View {
        switch service.connection(provider) {
        case .checking: Text(tx("Checking…", "Comprobando…")).foregroundStyle(.secondary)
        case .disconnected: Text(tx("Not connected", "Sin conectar")).foregroundStyle(.secondary)
        case .saved: Text(tx("Token saved", "Token guardado")).foregroundStyle(.secondary)
        case .connected: Label(tx("Connected", "Conectado"), systemImage: "checkmark.circle")
        case .partial, .failed:
            if let error = service.connection(provider).errorText(for: provider) {
                Text(error).foregroundStyle(.secondary)
            }
        }
    }

    private var tokenURL: URL {
        if provider == .vercel { return URL(string: "https://vercel.com/account/tokens")! }
        return URL(string: "https://sentry.io/settings/account/api/auth-tokens/")!
    }

    private var canSave: Bool { !saving && !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func update(_ value: String?) {
        saving = true
        problem = nil
        Task {
            defer { saving = false }
            do {
                try await service.save(value, for: provider)
                token = ""
            } catch let error as ProjectsProblem {
                problem = error
            } catch {
                problem = .keychain
            }
        }
    }
}
