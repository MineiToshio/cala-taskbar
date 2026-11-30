import SwiftUI
import AppKit

struct ProjectsTrayGlyph: View {
    @ObservedObject private var service = ProjectsService.shared
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 3) {
            TrayGlyph(id: trayProjects)
            Text((service.snapshot?.attentionCount ?? 0).formatted())
                .font(.system(size: 9.5, weight: .medium)).monospacedDigit().lineLimit(1).fixedSize()
        }
        .foregroundStyle(service.snapshot?.hasFailure == true
                         ? StatusColor.color(.critical, dark: scheme == .dark) : .primary)
        .accessibilityHidden(true)
    }
}

extension ProjectsProblem {
    var text: String {
        switch self {
        case .invalidToken: tx("invalid token", "token inválido")
        case .accessDenied: tx("access denied", "acceso denegado")
        case .keychain: tx("couldn’t access Keychain", "no se pudo acceder al Llavero")
        case .timeout: tx("request timed out", "se agotó el tiempo de espera")
        case .network: tx("couldn’t connect", "no se pudo conectar")
        case .response: tx("couldn’t load data", "no se pudieron cargar los datos")
        }
    }
}

extension ProjectsConnection {
    func errorText(for provider: ProjectsProvider) -> String? {
        switch self {
        case .failed(let problem):
            return tx("\(provider.name): \(problem.text)", "\(provider.name): \(problem.text)")
        case .partial(let problems):
            let details = problems.sorted { $0.key.id < $1.key.id }.map { scope, problem in
                let name = scope.label ?? tx("Personal", "Personal")
                return tx("\(name): \(problem.text)", "\(name): \(problem.text)")
            }.joined(separator: " · ")
            return tx("\(provider.name): \(details)", "\(provider.name): \(details)")
        default: return nil
        }
    }
}

private extension ProjectCheck {
    var appearance: (symbol: String, tone: StatusTone, label: String)? {
        switch self {
        case .success: ("checkmark", .ok, tx("Checks passed", "Comprobaciones correctas"))
        case .failure: ("xmark", .critical, tx("Checks failed", "Fallaron las comprobaciones"))
        case .pending: ("circle.fill", .attention, tx("Checks pending", "Comprobaciones pendientes"))
        case .none: nil
        }
    }
}

private extension ProjectReview {
    var text: String {
        switch self {
        case .draft: tx("Draft", "Borrador")
        case .approved: tx("Approved", "Aprobado")
        case .changesRequested: tx("Changes requested", "Cambios solicitados")
        }
    }
}

private extension ProjectDeployState {
    var appearance: (text: String, tone: StatusTone) {
        switch self {
        case .ready: (tx("Ready", "Listo"), .ok)
        case .building: (tx("Building", "Construyendo"), .attention)
        case .failed: (tx("Failed", "Falló"), .critical)
        case .canceled: (tx("Canceled", "Cancelado"), .normal)
        case .unknown: (tx("Unknown", "Desconocido"), .normal)
        }
    }
}

struct ProjectsPane: View {
    let availableHeight: CGFloat
    @ObservedObject private var service = ProjectsService.shared
    @Environment(\.colorScheme) private var scheme
    @State private var contentHeight: CGFloat = 64

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            VStack(alignment: .leading, spacing: 10) {
                header(now: context.date)
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        content(now: context.date)
                        connectionFooter
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { contentHeight = $0 }
                }
                .frame(height: min(max(1, contentHeight), max(50, availableHeight - 72)))
            }
        }
        .onAppear { service.panelOpened() }
    }

    private func header(now: Date) -> some View {
        HStack(spacing: 8) {
            Text(tx("Projects", "Proyectos")).font(.system(size: 14, weight: .semibold))
            Spacer()
            if let updatedAt = service.updatedAt {
                let text = age(updatedAt, now: now)
                Text(text).font(.system(size: 11.5)).flyoutSecondary()
                    .help(tx("Updated \(text)", "Actualizado \(text)"))
            }
            if service.refreshing { ProgressView().controlSize(.small) }
            headerButton("arrow.clockwise", title: tx("Refresh", "Actualizar"), action: service.refresh)
                .disabled(service.refreshing)
            headerButton("gearshape", title: tx("Projects settings", "Configuración de Proyectos"), action: openSettings)
        }
        .frame(minHeight: 22)
    }

    private func headerButton(_ symbol: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11, weight: .medium))
                .frame(width: 22, height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plainPointer).flyoutSecondary().help(title).accessibilityLabel(title)
    }

    @ViewBuilder private func content(now: Date) -> some View {
        switch service.githubStatus {
        case .missing, .signedOut:
            card(tx("GitHub", "GitHub")) {
                if service.githubStatus == .missing {
                    note(tx("Install GitHub CLI", "Instala GitHub CLI"))
                    command(tx("brew install gh", "brew install gh"))
                }
                note(tx("Sign in to GitHub from Terminal", "Inicia sesión en GitHub desde Terminal"))
                command(tx("gh auth login", "gh auth login"))
            }
        case .checking, .connected, .failed:
            if let snapshot = service.snapshot {
                card(tx("To review", "Para revisar")) {
                    if snapshot.reviews.isEmpty { note(tx("No PRs waiting for review", "No hay PRs por revisar")) }
                    if snapshot.moreReviews {
                        note(tx("Showing the first 100 review requests", "Se muestran las primeras 100 solicitudes de revisión"))
                    }
                    ForEach(snapshot.reviews) { pullRequest($0, forReview: true, now: now) }
                }
                card(tx("Your PRs", "Tus PRs")) {
                    if snapshot.own.isEmpty { note(tx("No open PRs", "No tienes PRs abiertos")) }
                    if snapshot.moreOwn { note(tx("Showing the first 100 open PRs", "Se muestran los primeros 100 PRs abiertos")) }
                    ForEach(snapshot.own) { pullRequest($0, forReview: false, now: now) }
                }
                card(tx("Projects", "Proyectos")) {
                    if snapshot.projects.isEmpty {
                        note(tx("No repositories pushed in the last 30 days", "No hay repositorios con actividad en los últimos 30 días"))
                    }
                    ForEach(snapshot.projects.prefix(8)) { project($0, now: now) }
                }
            } else if case .failed = service.githubStatus {
                EmptyView()
            } else {
                note(tx("Loading GitHub projects…", "Cargando proyectos de GitHub…"))
            }
        }
    }

    @ViewBuilder private var connectionFooter: some View {
        if case .failed(let problem) = service.githubStatus {
            note(tx("GitHub: \(problem.text)", "GitHub: \(problem.text)"))
        }
        ForEach(ProjectsProvider.allCases) { provider in
            if let error = service.connection(provider).errorText(for: provider) { note(error) }
        }
        let missing = ProjectsProvider.allCases.filter { service.connection($0) == .disconnected }.map(\.name)
        if !missing.isEmpty {
            let names = missing.joined(separator: " / ")
            let text = tx("Connect \(names) in Settings", "Conecta \(names) en Configuración")
            Button(text, action: openSettings)
                .buttonStyle(.plainPointer).font(.system(size: 11)).flyoutSecondary().help(text)
                .padding(.horizontal, 5)
        }
    }

    private func card<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 5).padding(.top, 3).accessibilityAddTraits(.isHeader)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(5).flyoutSection()
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 11)).flyoutSecondary()
            .padding(.horizontal, 5).padding(.vertical, 3)
    }

    private func command(_ text: String) -> some View {
        Text(text).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
            .padding(.horizontal, 5).padding(.vertical, 3)
    }

    private func pullRequest(_ pr: ProjectPullRequest, forReview: Bool, now: Date) -> some View {
        let time = age(pr.createdAt, now: now)
        return ProjectsHoverRow { _ in
            Button { open(pr.url) } label: {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        if !forReview { check(pr.checks) }
                        Text(pr.label).fontWeight(.medium).lineLimit(1).truncationMode(.middle).layoutPriority(1)
                        if forReview {
                            Text(pr.author ?? tx("Unknown author", "Autor desconocido")).lineLimit(1).flyoutSecondary()
                        }
                        if !forReview, let review = pr.review {
                            Text(review.text).font(.system(size: 9, weight: .medium)).lineLimit(1)
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .background(.primary.opacity(0.08), in: Capsule())
                        }
                        Spacer(minLength: 0)
                        Text(time).lineLimit(1).fixedSize().flyoutSecondary()
                    }
                    .font(.system(size: 11))
                    Text(pr.title).font(.system(size: 12)).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plainPointer)
            .help("\(pr.label) · \(pr.title)")
        }
    }

    private func project(_ project: TrayProject, now: Date) -> some View {
        ProjectsHoverRow { hovered in
            HStack(spacing: 4) {
                Button { open(project.repository.url) } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(project.repository.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                        HStack(spacing: 7) {
                            if project.repository.checks != .none {
                                HStack(spacing: 3) {
                                    Text(tx("CI", "CI")).flyoutSecondary()
                                    check(project.repository.checks)
                                }
                            }
                            if let deploy = project.deployment {
                                let style = deploy.state.appearance
                                let time = age(deploy.createdAt, now: now)
                                let text = deploy.production ? style.text : tx("\(style.text) (preview)", "\(style.text) (vista previa)")
                                Text(tx("\(text) · \(time)", "\(text) · \(time)"))
                                    .foregroundStyle(StatusColor.color(style.tone, dark: scheme == .dark))
                            }
                            if let sentry = project.sentry {
                                let text = sentry.newIssues == 1 ? tx("1 new issue", "1 error nuevo")
                                    : tx("\(sentry.newIssues) new issues", "\(sentry.newIssues) errores nuevos")
                                Text(text).foregroundStyle(sentry.newIssues > 0
                                    ? StatusColor.color(.critical, dark: scheme == .dark) : FlyoutStyle.secondary(dark: scheme == .dark))
                            }
                        }
                        .font(.system(size: 10.5)).lineLimit(1).minimumScaleFactor(0.8)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plainPointer)
                .help(project.repository.nameWithOwner)
                Menu { links(project) } label: {
                    Image(systemName: "ellipsis").font(.system(size: 12, weight: .semibold))
                        .frame(width: 20, height: 22)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().frame(width: 20, height: 22)
                .tint(FlyoutStyle.secondary(dark: scheme == .dark))
                .opacity(hovered ? 1 : 0).allowsHitTesting(hovered).pointerOnHover()
                .help(tx("More actions", "Más acciones")).accessibilityLabel(tx("More actions", "Más acciones"))
            }
            .contextMenu { links(project) }
        }
    }

    @ViewBuilder private func check(_ state: ProjectCheck) -> some View {
        if let appearance = state.appearance {
            Image(systemName: appearance.symbol)
                .font(.system(size: state == .pending ? 6 : 9, weight: .semibold))
                .foregroundStyle(StatusColor.color(appearance.tone, dark: scheme == .dark))
                .help(appearance.label).accessibilityLabel(appearance.label)
        }
    }

    @ViewBuilder private func links(_ project: TrayProject) -> some View {
        Button(tx("Open on GitHub", "Abrir en GitHub")) { open(project.repository.url) }
        if let url = project.repository.actionsURL {
            Button(tx("Open Actions", "Abrir Actions")) { open(url) }
        }
        if let url = project.deployment?.siteURL {
            Button(tx("Open site", "Abrir sitio")) { open(url) }
        }
        if let url = project.deployment?.inspectorURL {
            Button(tx("Open in Vercel", "Abrir en Vercel")) { open(url) }
        }
        if let url = project.sentry?.issuesURL {
            Button(tx("Open in Sentry", "Abrir en Sentry")) { open(url) }
        }
    }

    private func age(_ date: Date, now: Date) -> String {
        ProjectsCore.relativeAge(date, now: now, language: tx("en", "es"))
    }

    private func openSettings() {
        NotificationCenter.default.post(name: .flyoutHide, object: nil)
        SettingsWindowController.shared.show(detail: .projects)
    }

    private func open(_ url: URL) {
        NSWorkspace.shared.open(url)
        NotificationCenter.default.post(name: .flyoutHide, object: nil)
    }
}

private struct ProjectsHoverRow<Content: View>: View {
    @State private var hovered = false
    @ViewBuilder var content: (Bool) -> Content

    var body: some View {
        content(hovered)
            .padding(5)
            .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 7).fill(.primary.opacity(hovered ? 0.09 : 0)))
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
    }
}
