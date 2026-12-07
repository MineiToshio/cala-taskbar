import AppKit
import SwiftUI

/// What this process already learned about who a saved token belongs to. Memory only: never saved, never logged.
@MainActor
enum ProjectsTokenIdentityMemo {
    static var identities: [ProjectsProvider: ProjectsTokenIdentity] = [:]
    /// Providers whose one automatic identity check already ran (or is running) in this process.
    static var autoTested = Set<ProjectsProvider>()
}

/// The Vercel and Sentry token card of Settings, drawn from plain values. It reaches no service and no
/// Keychain, so it renders the same in the app and in snapshots.
struct ProjectsTokenCard: View {
    enum Activity: Equatable { case idle, testing, saving }

    enum Notice: Equatable {
        case works, savedWorks, busy
        case storage(String)
        /// The new token failed its check; the saved one was not touched.
        case draftFailure(ProjectsProblem)
    }

    let provider: ProjectsProvider
    let panel: ProjectsTokenPanel
    var connection: ProjectsConnection = .disconnected
    let identity: ProjectsTokenIdentity?
    /// Another check (not this card's own Test) is running.
    var checking = false
    let activity: Activity
    let notice: Notice?
    @Binding var draft: String
    @Binding var guideExpanded: Bool
    let test: () -> Void
    let save: () -> Void
    let beginChange: () -> Void
    let cancelChange: () -> Void
    let remove: () -> Void

    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            ForEach(Array(details.enumerated()), id: \.offset) { _, line in
                Text(line)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            switch panel.mode {
            case .summary: summaryActions
            case .entry: entry
            case .change: change
            }
            // In change mode the result sits under the field, inside the block.
            if let notice, panel.mode != .change { noticeView(notice) }
            if panel.mode != .summary { guide }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .onAppear {
            if case .rejected = panel.status { guideExpanded = true }
            focusIfNeeded()
        }
        .onChange(of: panel.mode) { _, _ in focusIfNeeded() }
        .onChange(of: panel.status) { _, status in
            if case .rejected = status { guideExpanded = true }
        }
    }

    // MARK: Header

    private var showsChecking: Bool { checking && panel.mode != .entry }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            icon
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var icon: some View {
        // One fixed width for every icon, so the titles line up from one state to the next.
        Group {
            if showsChecking {
                ProgressView().controlSize(.small).accessibilityLabel(title)
            } else {
                switch panel.status {
                case .connected: glyph("checkmark.circle.fill", .ok)
                case .partial, .unverified, .keychain: glyph("exclamationmark.triangle.fill", .attention)
                case .saved: glyph("key.fill", nil)
                case .checking: ProgressView().controlSize(.small).accessibilityLabel(title)
                case .rejected: glyph("xmark.circle.fill", .critical)
                case .repaste: glyph("key.fill", .attention)
                case .missing: EmptyView()
                }
            }
        }
        .frame(width: Self.iconWidth)
    }

    private static let iconWidth: CGFloat = 16

    private func glyph(_ name: String, _ tone: StatusTone?) -> some View {
        Image(systemName: name)
            .font(.system(size: 13))
            .foregroundStyle(tone.map { StatusColor.color($0) } ?? Color.secondary)
            .accessibilityLabel(title)
    }

    private var title: String {
        if showsChecking { return tx("Checking connection…", "Comprobando la conexión…") }
        switch panel.status {
        case .connected:
            switch identity {
            case .vercel(let username, _, _) where provider == .vercel:
                return tx("Connected as @\(username)", "Conectado como @\(username)")
            case .sentry(let user, _, _) where provider == .sentry:
                return tx("Connected as \(user)", "Conectado como \(user)")
            default:
                return tx("Connected", "Conectado")
            }
        case .partial: return tx("Connected, with partial access", "Conectado, con acceso parcial")
        case .saved: return tx("Token saved", "Token guardado")
        case .checking: return tx("Checking connection…", "Comprobando la conexión…")
        case .unverified: return tx("Token saved, not verified", "Token guardado, sin verificar")
        case .keychain(_, let known):
            return known ? tx("Token saved, Keychain unavailable", "Token guardado, Llavero no disponible")
                         : tx("Keychain unavailable", "Llavero no disponible")
        case .rejected: return tx("The saved token no longer works", "El token guardado ya no funciona")
        case .missing: return tx("Not configured", "Sin configurar")
        case .repaste: return ProjectsProblem.repasteText
        }
    }

    // MARK: Detail lines

    private var details: [String] {
        if showsChecking { return [] }
        switch panel.status {
        case .connected: return identityLines
        case .partial:
            var lines = identityLines
            if let text = connection.errorText(for: provider) { lines.append(text) }
            if connection.hasTokenRejection {
                lines.append(tx("The token was rejected for some teams or organizations. Use Change token to replace it.",
                                "El token fue rechazado en algunos equipos u organizaciones. Usa Cambiar token para reemplazarlo."))
            }
            return lines
        case .saved: return [tx("Not checked yet. Use Test connection.", "Aún sin comprobar. Usa Probar conexión.")]
        case .unverified(let problem):
            let kept = tx("Your token is still saved.", "Tu token sigue guardado.")
            if case .rateLimited = problem { return [problem.text + " " + kept] }
            return [tx("Couldn’t check the connection (\(problem.text)). Your token is still saved.",
                       "No se pudo comprobar la conexión (\(problem.text)). Tu token sigue guardado.")]
        case .keychain(let problem, _):
            if problem == .keychain {
                return [tx("Cala couldn’t read the token from Keychain right now. Try again later.",
                           "Cala no pudo leer el token del Llavero ahora. Vuelve a intentarlo más tarde.")]
            }
            return [problem.text]
        case .rejected(let problem):
            switch problem {
            case .accessDenied where provider == .vercel:
                return [tx("Vercel denied access. Check the token’s scope and team access.",
                           "Vercel denegó el acceso. Revisa el alcance del token y su acceso al equipo.")]
            case .invalidToken, .expiredToken, .accessDenied: return [ProjectsProblem.tokenRejectionText]
            default: return [problem.text]
            }
        case .checking, .missing, .repaste: return []
        }
    }

    private var identityLines: [String] {
        switch identity {
        case .vercel(_, let teams, let teamsProblem) where provider == .vercel:
            var lines = [String]()
            if !teams.isEmpty {
                lines.append(tx("Teams: \(Self.list(teams))", "Equipos: \(Self.list(teams))"))
            }
            if let teamsProblem {
                lines.append(tx("Teams unavailable", "Equipos no disponibles") + " · " + teamsProblem.text)
            }
            return lines
        case .sentry(_, let organizations, let partial) where provider == .sentry:
            var lines = [String]()
            if !organizations.isEmpty {
                lines.append(tx("Organizations: \(Self.list(organizations))", "Organizaciones: \(Self.list(organizations))"))
            }
            if partial {
                lines.append(tx("Partial access. Some organizations couldn’t be checked.",
                                "Acceso parcial. No se pudieron comprobar algunas organizaciones."))
            }
            return lines
        default:
            return []
        }
    }

    /// Up to three names, then "+N" for the rest.
    static func list(_ names: [String]) -> String {
        let scopes = ProjectsTokenPanel.scopes(names)
        let shown = scopes.shown.joined(separator: ", ")
        return scopes.hidden > 0 ? shown + " +\(scopes.hidden)" : shown
    }

    // MARK: Modes

    private var busy: Bool { activity != .idle || checking || panel.status == .checking }
    private var trimmedDraft: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSave: Bool { activity == .idle && !checking && !trimmedDraft.isEmpty }

    private var summaryActions: some View {
        HStack(spacing: 8) {
            Button(action: test) {
                HStack(spacing: 5) {
                    if activity == .testing { ProgressView().controlSize(.small) }
                    Text(activity == .testing ? tx("Testing…", "Probando…") : tx("Test connection", "Probar conexión"))
                }
            }
            .settingsPointer()
            .disabled(busy)
            Button(tx("Change token", "Cambiar token"), action: beginChange)
                .settingsPointer()
                .disabled(busy)
            Spacer(minLength: 12)
            removeButton
        }
    }

    private var removeButton: some View {
        Button(tx("Remove token", "Quitar token"), role: .destructive, action: remove)
            .settingsPointer()
            .disabled(busy)
    }

    private func field(_ placeholder: String) -> some View {
        HStack(spacing: 8) {
            SecureField(placeholder, text: $draft)
                .textFieldStyle(.roundedBorder)
                .focused($fieldFocused)
                .disabled(activity != .idle)
                .onSubmit { if canSave { save() } }
                .onExitCommand { if panel.mode == .change { cancelChange() } }
            if panel.mode == .change {
                // Cancel sits left of the default button, as on macOS.
                Button(tx("Cancel", "Cancelar"), action: cancelChange)
                    .keyboardShortcut(.cancelAction)
                    .settingsPointer()
                    .disabled(activity == .saving)
            }
            Button(tx("Save and test", "Guardar y probar"), action: save)
                .settingsPointer()
                .disabled(!canSave)
            if activity == .saving { ProgressView().controlSize(.small) }
        }
    }

    private var entry: some View {
        VStack(alignment: .leading, spacing: 12) {
            field(tx("\(provider.name) token", "Token de \(provider.name)"))
            if checking {
                // Save waits for the running check; say so instead of leaving the button grey.
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(tx("Checking connection…", "Comprobando la conexión…"))
                        .font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
            }
            switch panel.status {
            case .repaste, .rejected: removeButton
            default: EmptyView()
            }
        }
    }

    private var change: some View {
        VStack(alignment: .leading, spacing: 12) {
            field(tx("New \(provider.name) token", "Nuevo token de \(provider.name)"))
            if let notice { noticeView(notice) }
            Text(tx("Your current token stays saved until the new one passes the test.",
                    "Tu token actual sigue guardado hasta que el nuevo pase la prueba."))
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func focusIfNeeded() {
        let wanted: Bool
        switch panel.status {
        case .repaste, .rejected: wanted = true
        default: wanted = panel.mode == .change
        }
        guard wanted else { return }
        Task { @MainActor in fieldFocused = true }
    }

    // MARK: Notice

    @ViewBuilder private func noticeView(_ notice: Notice) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            switch notice {
            case .works:
                Label(tx("Connection works", "Conexión correcta"), systemImage: "checkmark.circle.fill")
                    .foregroundStyle(StatusColor.color(.ok))
            case .savedWorks:
                Label(tx("Token saved. Connection works.", "Token guardado. Conexión correcta."),
                      systemImage: "checkmark.circle.fill")
                    .foregroundStyle(StatusColor.color(.ok))
            case .busy:
                Text(tx("A connection check is already running. Try again in a moment.",
                        "Ya se está probando la conexión. Vuelve a intentarlo en un momento."))
                    .foregroundStyle(.secondary)
            case .storage(let text):
                Label(text, systemImage: "exclamationmark.circle.fill")
                    .foregroundStyle(StatusColor.color(.critical))
            case .draftFailure(let problem):
                Label(tx("Connection failed", "Conexión incorrecta"), systemImage: "exclamationmark.circle.fill")
                    .foregroundStyle(StatusColor.color(.critical))
                // One grey line with the reason; the caption under the field says the saved token is untouched.
                let reason = problem == .accessDenied
                    ? tx("Vercel denied access. Check the token’s scope and team access.",
                         "Vercel denegó el acceso. Revisa el alcance del token y su acceso al equipo.")
                    : problem.text.prefix(1).uppercased() + problem.text.dropFirst()
                Text(reason.hasSuffix(".") ? reason : reason + ".").foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 12))
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Guide

    private var guide: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                guideExpanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: guideExpanded ? "chevron.down" : "chevron.right").frame(width: 12)
                    Text(tx("How to create a token", "Cómo crear el token"))
                }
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
}
