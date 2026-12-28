import AppKit
import SwiftUI

struct ProjectsSettingsPane: View {
    @ObservedObject var store: ConfigStore
    @ObservedObject private var permissions = PermissionCenter.shared
    let openIntegrations: () -> Void

    var body: some View {
        Card {
            SettingRow(title: tx("Connections", "Conexiones"),
                       caption: tx("GitHub, Vercel, Neon and Sentry", "GitHub, Vercel, Neon y Sentry")) {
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
    @State private var draft = ""
    @State private var editing = false
    @State private var activity = ProjectsTokenCard.Activity.idle
    @State private var guideExpanded = false
    @State private var identity: ProjectsTokenIdentity?
    @State private var notice: ProjectsTokenCard.Notice?
    @State private var confirmRemove = false
    @State private var resultID = UUID()

    init(provider: ProjectsProvider) {
        self.provider = provider
        _identity = State(initialValue: MainActor.assumeIsolated { ProjectsTokenIdentityMemo.identities[provider] })
    }

    /// What can change the answer to "should the identity be looked up now".
    private struct AutoKey: Equatable {
        let token: ProjectsTokenState?
        let connection: ProjectsConnection
        let checking: Bool
    }

    var body: some View {
        Card {
            ProjectsTokenCard(provider: provider, panel: panel, connection: connection, identity: identity,
                              checking: service.checkingTokens.contains(provider) && activity != .testing,
                              activity: activity, notice: notice, draft: $draft, guideExpanded: $guideExpanded,
                              test: test, save: save,
                              beginChange: beginChange, cancelChange: cancelChange,
                              remove: { confirmRemove = true })
        }
        .confirmationDialog(tx("Remove the \(provider.name) token?", "¿Quitar el token de \(provider.name)?"),
                            isPresented: $confirmRemove, titleVisibility: .visible) {
            Button(tx("Remove token", "Quitar token"), role: .destructive, action: remove)
            Button(tx("Cancel", "Cancelar"), role: .cancel) {}
        } message: {
            Text(tx("Cala will stop reading \(provider.name) until you add a token again.",
                    "Cala dejará de leer \(provider.name) hasta que vuelvas a añadir un token."))
        }
        .task {
            guard snapshot == nil else { return }
            await service.loadStoredTokenPresence(provider)
            guard !Task.isCancelled else { return }
            service.checkTokenSettings(provider)
        }
        .task(id: AutoKey(token: service.tokenStates[provider], connection: connection,
                          checking: service.checkingTokens.contains(provider))) {
            autoIdentity()
        }
        .onChange(of: service.tokenStates[provider]) { _, state in
            if state == .missing || state == .needsRepaste {
                editing = false
                identity = nil
                service.clearTokenTest(provider)
            }
        }
        .onChange(of: panel.mode) { _, mode in
            if mode == .entry { editing = false }
        }
        .onChange(of: panel.status) { _, _ in
            // A success notice must not outlive a state that says the token fails.
            if panel.contradictsSuccess, notice == .works || notice == .savedWorks { notice = nil }
        }
        .onChange(of: draft) { _, value in
            // A new token being typed makes the last result about another token.
            if !value.isEmpty { clearResult() }
        }
        .onDisappear { clearResult() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
            if let window = notification.object as? NSWindow, window === SettingsWindowController.shared.window {
                clearResult()
                editing = false
                draft = ""
            }
        }
    }

    private var connection: ProjectsConnection { service.settingsConnection(provider) }

    private var panel: ProjectsTokenPanel {
        .resolve(token: service.tokenStates[provider], connection: connection, lastTest: service.tokenTests[provider],
                 revision: service.connectionRevision(provider), editing: editing)
    }

    private var draftValue: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var serviceBusy: Bool { service.checkingTokens.contains(provider) || service.changingTokens.contains(provider) }

    private func clearResult() {
        notice = nil
        resultID = UUID()
    }

    private func remember(_ value: ProjectsTokenIdentity) {
        ProjectsTokenIdentityMemo.identities[provider] = value
        identity = value
    }

    private func forgetIdentity() {
        ProjectsTokenIdentityMemo.identities.removeValue(forKey: provider)
        identity = nil
    }

    private func beginChange() {
        guard activity == .idle else { return }
        clearResult()
        draft = ""
        editing = true
    }

    private func cancelChange() {
        guard activity != .saving else { return }
        clearResult()
        draft = ""
        editing = false
    }

    /// Tests the saved token. A rejection sends the card back to the field.
    private func test() {
        guard activity == .idle else { return }
        guard !serviceBusy else {
            notice = .busy
            return
        }
        clearResult()
        let id = resultID
        activity = .testing
        Task {
            defer { activity = .idle }
            do {
                guard let found = try await service.testToken(nil, for: provider) else {
                    if resultID == id { notice = .busy }
                    return
                }
                remember(found)
                service.recordTokenTest(.passed, for: provider)
                if resultID == id { notice = .works }
            } catch {
                let problem = ProjectsProblem(error)
                service.recordTokenTest(.failed(problem), for: provider)
                if problem.rejectsSavedToken {
                    forgetIdentity()
                    guideExpanded = true
                }
            }
        }
    }

    /// Checks the new token first and saves it only if it passes; a failure leaves the saved token alone.
    private func save() {
        let value = draftValue
        guard activity == .idle, !serviceBusy, !value.isEmpty else { return }
        clearResult()
        let id = resultID
        activity = .saving
        Task {
            defer { activity = .idle }
            do {
                let found = try await service.save(value, for: provider)
                draft = ""
                editing = false
                if let found { remember(found) }
                service.recordTokenTest(.passed, for: provider)
                if resultID == id { notice = .savedWorks }
            } catch {
                guard resultID == id else { return }
                let issue = ProjectsProblem(error)
                switch issue {
                case .keychain: notice = .storage(storageFailure(removing: false))
                case .keychainRestart, .keychainUnverified: notice = .storage(issue.text)
                case .tokenCheckInProgress: notice = .busy
                default:
                    notice = .draftFailure(issue)
                    if issue.rejectsSavedToken { guideExpanded = true }
                }
            }
        }
    }

    private func remove() {
        guard activity == .idle else { return }
        guard !serviceBusy else {
            notice = .busy
            return
        }
        clearResult()
        let id = resultID
        activity = .saving
        Task {
            defer { activity = .idle }
            do {
                _ = try await service.save(nil, for: provider)
                forgetIdentity()
                service.clearTokenTest(provider)
                draft = ""
                editing = false
            } catch {
                guard resultID == id else { return }
                let issue = ProjectsProblem(error)
                switch issue {
                case .keychain: notice = .storage(storageFailure(removing: true))
                case .tokenCheckInProgress: notice = .busy
                default: notice = .storage(issue.text)
                }
            }
        }
    }

    /// Looks up who the saved token belongs to, once per provider and process, only when the token is already in
    /// memory (no Keychain read) and the tray or Settings is not checking it.
    private func autoIdentity() {
        guard snapshot == nil, activity == .idle, identity == nil,
              !ProjectsTokenIdentityMemo.autoTested.contains(provider),
              ProjectsTokenIdentityMemo.identities[provider] == nil,
              panel.status == .connected || panel.status == .partial,
              ProjectsTokenStore.shared.cachedState(provider) == .stored,
              !serviceBusy else { return }
        ProjectsTokenIdentityMemo.autoTested.insert(provider)
        let provider = provider
        // Not a child of the .task: its key changes as soon as the check starts, which would cancel it.
        Task { @MainActor in
            do {
                guard let found = try await service.testToken(nil, for: provider) else {
                    ProjectsTokenIdentityMemo.autoTested.remove(provider)
                    return
                }
                remember(found)
            } catch {
                let problem = ProjectsProblem(error)
                if problem.rejectsSavedToken {
                    service.recordTokenTest(.failed(problem), for: provider)
                    forgetIdentity()
                }
            }
        }
    }

    private func storageFailure(removing: Bool) -> String {
        if removing {
            return tx("Couldn’t remove the token from Keychain. Cala kept your saved token.",
                      "No se pudo quitar el token del Llavero. Cala conserva el token guardado.")
        }
        if service.hasToken(provider) {
            return tx("Couldn’t save the new token in Keychain. Cala kept your previous token.",
                      "No se pudo guardar el token nuevo en el Llavero. Cala conserva el token anterior.")
        }
        return tx("Couldn’t save the token in Keychain.", "No se pudo guardar el token en el Llavero.")
    }
}
