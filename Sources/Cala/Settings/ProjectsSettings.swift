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
            case .unreadableToken, .keychainRestart, .keychainUnverified: problem.text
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
    @State private var submitting = false
    @State private var testing = false
    @State private var guideExpanded = false
    @State private var result: Result<ProjectsTokenIdentity, ProjectsProblem>?
    @State private var storageError: String?
    @State private var resultID = UUID()
    @FocusState private var fieldFocused: Bool

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                if needsRepaste {
                    Label(ProjectsProblem.repasteText, systemImage: "key.fill")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(connection.settingsText(for: provider))
                        .font(.system(size: 13, weight: .medium))
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    SecureField(tx("\(provider.name) token", "Token de \(provider.name)"), text: draftBinding)
                        .textFieldStyle(.roundedBorder)
                        .focused($fieldFocused)
                        .disabled(saving)
                        .onSubmit { if canSave { update(token) } }
                    Button(tx("Save and test", "Guardar y probar")) { update(token) }
                        .settingsPointer()
                        .disabled(!canSave)
                }
                HStack {
                    if !draft.isEmpty || hasStoredToken || testing {
                        Button(action: test) {
                            HStack(spacing: 5) {
                                if testing { ProgressView().controlSize(.small) }
                                Text(testing ? tx("Testing…", "Probando…") : tx("Test connection", "Probar conexión"))
                            }
                        }
                        .settingsPointer()
                        .disabled(busy)
                    }
                    if hasStoredToken || needsRepaste {
                        Button(tx("Remove", "Quitar")) { update(nil) }
                            .settingsPointer()
                            .disabled(busy)
                    }
                    if saving { ProgressView().controlSize(.small) }
                }
                if let result { resultLine(result) }
                if let storageError {
                    Label(storageError, systemImage: "exclamationmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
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
                        Link("1. " + tokenLinkText, destination: tokenURL).settingsPointer()
                        if provider == .sentry {
                            Text(tx("Use a personal token. Organization tokens don't work in Cala.",
                                    "Usa un personal token. Los organization tokens no funcionan en Cala."))
                                .foregroundStyle(.secondary)
                        }
                        ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                            Text("\(index + 2). \(step)").fixedSize(horizontal: false, vertical: true)
                        }
                        if provider == .vercel {
                            Text(tx("Vercel access tokens have no read-only option. Cala only reads data and stores the token in Keychain.",
                                    "Vercel no ofrece tokens de solo lectura. Cala solo lee datos y guarda el token en el Llavero."))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .font(.system(size: 12))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
        .task {
            guard snapshot == nil else { return }
            await service.loadStoredTokenPresence(provider)
            guard !Task.isCancelled else { return }
            if needsRepaste { fieldFocused = true }
            service.checkTokenSettings(provider)
        }
        .onChange(of: needsRepaste) { _, repaste in
            if repaste { fieldFocused = true }
        }
        .onDisappear { clearResult() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
            if let window = notification.object as? NSWindow, window === SettingsWindowController.shared.window {
                clearResult()
            }
        }
    }

    private var steps: [String] {
        switch provider {
        case .vercel:
            [
                tx("Name the token Cala.", "Ponle Cala como nombre al token."),
                tx("Under Scope, select Full Account (recommended).",
                   "En Scope, selecciona Full Account (recomendado)."),
                tx("Choose an expiry, then click Create.", "Elige cuándo caduca el token y pulsa Create."),
                tx("Copy the token and paste it here. Vercel shows it only once.",
                   "Copia el token y pégalo aquí. Vercel lo muestra una sola vez.")
            ]
        case .sentry:
            [
                tx("In Name, enter Cala.", "En Name, escribe Cala."),
                tx("In Permissions, set Organization and Issue & Event to Read. Leave everything else at No Access. The preview should show org:read and event:read.",
                   "En Permissions, pon Organization e Issue & Event en Read. Deja el resto en No Access. La vista previa debe mostrar org:read y event:read."),
                tx("Click Create Token, copy the token and paste it here.",
                   "Pulsa Create Token, copia el token y pégalo aquí.")
            ]
        }
    }

    private var tokenLinkText: String {
        switch provider {
        case .vercel: tx("Open the token creation page", "Entra a la página de creación de tokens")
        case .sentry: tx("Open the personal token creation page", "Entra a la página de creación de un personal token")
        }
    }

    private var tokenURL: URL {
        switch provider {
        case .vercel: URL(string: "https://vercel.com/account/settings/tokens")!
        case .sentry: URL(string: "https://sentry.io/settings/account/api/auth-tokens/new-token/")!
        }
    }

    private var connection: ProjectsConnection { service.settingsConnection(provider) }
    private var saving: Bool { submitting || service.changingTokens.contains(provider) }
    private var hasStoredToken: Bool { service.hasToken(provider) }
    private var needsRepaste: Bool { service.tokenStates[provider] == .needsRepaste }
    private var busy: Bool { saving || testing || service.checkingTokens.contains(provider) }
    private var draft: String { token.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSave: Bool { !busy && !draft.isEmpty }

    private var draftBinding: Binding<String> {
        Binding(get: { token }, set: { value in
            guard token != value else { return }
            token = value
            clearResult()
        })
    }

    private func clearResult() {
        result = nil
        storageError = nil
        resultID = UUID()
    }

    private func test() {
        guard !busy, !draft.isEmpty || hasStoredToken else { return }
        let value = draft.isEmpty ? nil : draft
        clearResult()
        let id = resultID
        testing = true
        Task {
            defer { testing = false }
            do {
                let identity = try await service.testToken(value, for: provider)
                if resultID == id, let identity { result = .success(identity) }
            } catch {
                if resultID == id { result = .failure(ProjectsProblem(error)) }
            }
        }
    }

    private func update(_ value: String?) {
        guard !busy else { return }
        submitting = true
        clearResult()
        let id = resultID
        Task {
            defer { submitting = false }
            do {
                let identity = try await service.save(value, for: provider)
                token = ""
                if resultID == id, let identity { result = .success(identity) }
            } catch {
                guard resultID == id else { return }
                let issue = ProjectsProblem(error)
                if issue == .keychain {
                    storageError = storageFailure(removing: value == nil)
                    return
                }
                if issue == .keychainRestart || issue == .keychainUnverified {
                    storageError = issue.text
                    return
                }
                result = .failure(issue)
                if issue.isTokenRejection { guideExpanded = true }
            }
        }
    }

    private func storageFailure(removing: Bool) -> String {
        if removing {
            return tx("Couldn’t remove the token from Keychain. Cala kept your saved token.",
                      "No se pudo quitar el token del Llavero. Cala conserva el token guardado.")
        }
        if hasStoredToken {
            return tx("Couldn’t save the new token in Keychain. Cala kept your previous token.",
                      "No se pudo guardar el token nuevo en el Llavero. Cala conserva el token anterior.")
        }
        return tx("Couldn’t save the token in Keychain.", "No se pudo guardar el token en el Llavero.")
    }

    private func resultLine(_ result: Result<ProjectsTokenIdentity, ProjectsProblem>) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            switch result {
            case .success(let identity):
                Label(tx("Connection works", "Conexión correcta"), systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                switch identity {
                case .vercel(let username, let teams, let teamsProblem):
                    Text(tx("User: \(username)", "Usuario: \(username)"))
                    if !teams.isEmpty {
                        Text(tx("Teams: \(teams.joined(separator: ", "))", "Equipos: \(teams.joined(separator: ", "))"))
                    }
                    if let teamsProblem {
                        Text(tx("Teams unavailable", "Equipos no disponibles") + " · " + teamsProblem.text)
                            .foregroundStyle(.secondary)
                    }
                case .sentry(let user, let organizations, let partial):
                    Text(tx("User: \(user)", "Usuario: \(user)"))
                    Text(tx("Organizations: \(organizations.joined(separator: ", "))",
                            "Organizaciones: \(organizations.joined(separator: ", "))"))
                    if partial {
                        Text(tx("Partial access. Some organizations couldn’t be checked.",
                                "Acceso parcial. No se pudieron comprobar algunas organizaciones."))
                            .foregroundStyle(.secondary)
                    }
                }
            case .failure(let problem):
                Label(tx("Connection failed", "Conexión incorrecta"), systemImage: "exclamationmark.circle.fill")
                    .foregroundStyle(.red)
                if problem == .accessDenied {
                    Text(tx("Vercel denied access. Check the token’s scope and team access.",
                            "Vercel denegó el acceso. Revisa el alcance del token y su acceso al equipo."))
                } else {
                    Text(problem.text)
                }
            }
        }
        .font(.system(size: 12))
        .fixedSize(horizontal: false, vertical: true)
    }
}
