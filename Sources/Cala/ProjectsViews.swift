import SwiftUI
import AppKit

extension ProjectsProblem {
    static var repasteText: String {
        tx("Paste the token again so Cala can read it without asking for your password.",
           "Vuelve a pegar el token para que Cala pueda leerlo sin pedir tu contraseña.")
    }

    static var tokenRejectionText: String {
        tx("Invalid or expired token, or missing permissions. Review the steps below.",
           "Token inválido, caducado o sin permisos. Revisa los pasos de abajo.")
    }

    var text: String {
        switch self {
        case .invalidToken: tx("invalid or expired token", "token inválido o caducado")
        case .expiredToken: tx("the token has expired", "el token ha caducado")
        case .vercelProjectToken:
            tx("This token is limited to a project. Create a Vercel token with Full Account scope.",
               "Este token está limitado a un proyecto. Crea un token de Vercel con alcance Full Account.")
        case .sentryOrganizationToken:
            tx("Sentry requires a personal token. Organization tokens don’t work in Cala.",
               "Sentry requiere un personal token. Los organization tokens no funcionan en Cala.")
        case .noStoredToken: tx("there’s no saved token", "no hay un token guardado")
        case .tokenCheckInProgress: tx("a connection check is already running", "ya se está probando la conexión")
        case .accessDenied: tx("access denied", "acceso denegado")
        case .notFound: tx("not found", "no se encontró")
        case .keychain: tx("couldn’t access Keychain", "no se pudo acceder al Llavero")
        case .unreadableToken: Self.repasteText
        case .keychainRestart: tx("Restart Cala to refresh its Keychain access.", "Reinicia Cala para actualizar el acceso al llavero.")
        case .keychainUnverified:
            tx("macOS couldn’t confirm that the Keychain request came from Cala. Restart your Mac; if it keeps happening, reinstall Cala.",
               "macOS no pudo confirmar que la petición al Llavero venía de Cala. Reinicia tu Mac; si se repite, reinstala Cala.")
        case .timeout: tx("request timed out", "se agotó el tiempo de espera")
        case .network: tx("couldn’t connect", "no se pudo conectar")
        case .offline: tx("there’s no internet connection", "no hay conexión a internet")
        case .rateLimited(let date):
            if let date {
                tx("Too many requests. Try again after \(date.formatted()).",
                   "Demasiadas solicitudes. Vuelve a intentarlo después de \(date.formatted()).")
            } else {
                tx("Too many requests. Try again in a few minutes.",
                   "Demasiadas solicitudes. Vuelve a intentarlo en unos minutos.")
            }
        case .server: tx("the server returned an error", "el servidor devolvió un error")
        case .response: tx("couldn’t load data", "no se pudieron cargar los datos")
        case .sentryPermission(let permissions):
            tx("Check the Sentry token permissions (\(permissions.map(\.rawValue).joined(separator: ", "))).",
               "Comprueba los permisos del token de Sentry (\(permissions.map(\.rawValue).joined(separator: ", "))).")
        case .sentryNoOrganizations:
            tx("Sentry returned no organizations. Use a token from an account with access to an organization.",
               "Sentry no devolvió ninguna organización. Usa un token de una cuenta con acceso a una organización.")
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

struct ProjectsTrayGlyph: View {
    var slot: CGFloat?
    @ObservedObject private var service = ProjectsService.shared
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let snapshot = service.snapshot
        HStack(spacing: slot == nil ? 10 : 0) {
            VStack(spacing: 3) {
                TrayGlyph(id: trayProjects)
                if snapshot.attentionCount > 0 {
                    Text(snapshot.attentionCount.formatted())
                        .font(.system(size: 9.5, weight: .semibold)).monospacedDigit().fixedSize()
                }
            }
            .foregroundStyle(snapshot.tone.color(dark: scheme == .dark))
            .frame(width: slot)
            if let item = service.neon.bar {
                NeonTrayColumn(item: item).frame(width: slot)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityHidden(true)
    }
}

private extension ProjectsSnapshot.Tone {
    func color(dark: Bool) -> Color {
        switch self {
        case .critical: StatusColor.color(.critical, dark: dark)
        case .attention: dark ? StatusColor.color(.attention, dark: true) : BarTheme.hex(0x945200)
        case .neutral: .primary
        }
    }
}

private struct ProjectBadge {
    let text: String
    var icon: String? = nil
    var tone: StatusTone = .normal

    init(_ text: String, _ icon: String? = nil, _ tone: StatusTone = .normal) {
        self.text = text
        self.icon = icon
        self.tone = tone
    }
}

private extension ProjectCheck {
    var badge: ProjectBadge {
        switch self {
        case .success: ProjectBadge(tx("CI passed", "CI verde"), "checkmark", .ok)
        case .failure: ProjectBadge(tx("CI failed", "CI falló"), "xmark", .critical)
        case .pending: ProjectBadge(tx("CI running", "CI en curso"), "clock", .attention)
        case .none: ProjectBadge(tx("No checks", "Sin checks"))
        }
    }
}

/// A project's tile: its Vercel logo when there is one, else its initials. One border for every tile; a logo that
/// fills the tile fills it, any other sits at about 70 % on a plate.
private struct ProjectMark: View {
    enum Source: Equatable {
        /// A row key: a repo id ("org/repo"), or a project name that only one Vercel project has.
        case key(String)
        /// A Vercel project id.
        case project(String)
        /// Initials only.
        case none
    }

    let source: Source
    let name: String
    let dark: Bool
    let card: Color
    let line: Color
    @ObservedObject private var icons = ProjectIconStore.shared

    init(source: Source, name: String, dark: Bool, card: Color, line: Color) {
        self.source = source
        self.name = name
        self.dark = dark
        self.card = card
        self.line = line
    }

    private var ink: Color { dark ? .white : BarTheme.hex(0x182039) }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 7) }

    var body: some View {
        let icon: ProjectIconStore.Icon? = switch source {
        case .key(let key): icons.mark(forKey: key)
        case .project(let id): icons.mark(projectID: id)
        case .none: nil
        }
        Group {
            if let icon {
                switch ProjectIconCore.plate(for: icon.traits, dark: dark) {
                case .fullBleed:
                    Image(nsImage: icon.image).resizable().interpolation(.high)
                        .frame(width: 23, height: 23)
                        .clipShape(shape)
                case .neutral: glyph(icon, fill: card)
                // A dark one-colour logo in dark mode: a soft light-grey plate, never pure white.
                case .light: glyph(icon, fill: Color(white: 0.85))
                // A near-white logo in light mode would vanish on the card.
                case .dark: glyph(icon, fill: BarTheme.hex(0x182039))
                }
            } else {
                monogram
            }
        }
        .frame(width: 23, height: 23)
        .overlay(shape.strokeBorder(line, lineWidth: 0.5))
        .accessibilityHidden(true)
    }

    private func glyph(_ icon: ProjectIconStore.Icon, fill: Color) -> some View {
        let side = ProjectIconCore.glyphSide(for: icon.traits)
        return Image(nsImage: icon.image).resizable().interpolation(.high)
            .frame(width: side, height: side)
            .frame(width: 23, height: 23)
            .background(fill, in: shape)
    }

    /// The same calm tile for everyone: a muted fill and secondary-colour letters.
    private var monogram: some View {
        let letters = ProjectIconCore.initials(name)
        return Text(letters)
            .font(.system(size: letters.count == 1 ? 12 : 10.5, weight: .semibold, design: .rounded))
            .lineLimit(1).minimumScaleFactor(0.7)
            .foregroundStyle(FlyoutStyle.secondary(dark: dark)).frame(width: 23, height: 23)
            .background { shape.fill(card).overlay(shape.fill(ink.opacity(dark ? 0.08 : 0.05))) }
    }
}

/// A domain's text: the longest form that fits, underlined while the pointer is over it when it is a link.
private struct DomainLinkText: View {
    let forms: [String]
    let color: Color
    let link: Bool
    @State private var hovering = false

    var body: some View {
        ViewThatFits(in: .horizontal) {
            ForEach(Array(forms.enumerated()), id: \.offset) { _, form in
                Text(form).underline(link && hovering).lineLimit(1)
            }
        }
        .font(.system(size: 11)).foregroundStyle(color)
        .onHover { hovering = $0 }
    }
}

struct ProjectsPane: View {
    let availableHeight: CGFloat
    let fitAfterInteraction: () -> Void
    let didMeasure: () -> Void
    /// The Vercel screen, kept by the flyout so Esc can go back. The pane clears it whenever it isn't the visible screen.
    @Binding var vercelRoute: VercelCore.Route?

    private enum Tab: Hashable {
        case activity, repositories, vercel, neon
        var title: String {
            switch self {
            case .activity: tx("Activity", "Actividad")
            case .repositories: tx("Repos", "Repos")
            case .vercel: tx("Vercel", "Vercel")
            case .neon: "Neon"
            }
        }
    }

    @ObservedObject private var service = ProjectsService.shared
    @ObservedObject private var vercel = ProjectsService.shared.vercelTab
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var selectedTab: Tab? = .activity
    @State private var expanded: String?
    @State private var dismissedReviews = false
    @State private var contentHeight: CGFloat?
    @State private var notice: String?
    @State private var undoID: String?
    @State private var localClones: [String: String] = [:]
    @State private var editorErrors: [String: String] = [:]
    @State private var openingEditors: Set<String> = []
    @State private var checkedClones = false
    @State private var pendingScroll: String?
    @State private var openDomains: Set<String> = []

    private struct RouteState: Equatable {
        let tab: Tab?
        let route: VercelCore.Route?
        let active: VercelCore.Route?
    }

    /// The Vercel screen being shown, or nil for the list. A route whose project or team is gone resolves to nil.
    private var activeRoute: VercelCore.Route? { vercelRoute?.resolved(in: vercel.directory) }

    private var dark: Bool { scheme == .dark }
    private var hasVercelToken: Bool { service.hasToken(.vercel) }
    private var visibleTabs: [Tab] {
        var tabs: [Tab] = service.hasActivitySource ? [.activity, .repositories] : []
        if hasVercelToken { tabs.append(.vercel) }
        if service.neon.connected { tabs.append(.neon) }
        return tabs
    }
    private var tab: Tab? {
        if let selectedTab, visibleTabs.contains(selectedTab) { return selectedTab }
        return visibleTabs.first
    }

    private var card: Color { FlyoutStyle.card(dark: dark) }
    private var secondary: Color { FlyoutStyle.secondary(dark: dark) }
    private var muted: Color { FlyoutStyle.tertiary(dark: dark) }
    private var ink: Color { dark ? .white : BarTheme.hex(0x182039) }
    private var line: Color { ink.opacity(contrast == .increased ? 0.25 : 0.10) }
    private var lift: Color { dark ? Color.white.opacity(0.075) : .white }
    private var accent: Color { BarTheme.hex(dark ? 0x79BAFF : 0x005FBD) }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            let now = max(context.date, Date())
            let snapshot = service.snapshot
            ProjectsPaneLayout(maxHeight: availableHeight, contentHeight: contentHeight ?? 50) {
                VStack(alignment: .leading, spacing: 10) {
                    header(now: now)
                    if visibleTabs.count > 1 { selector }
                    if tab == .vercel, activeRoute != nil { vercelBackBar }
                }
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            if !service.hasVisibleTabs {
                                sourceWarning(now: now, settingUp: true)
                                action(tx("Open Integrations", "Abrir Integraciones"), "puzzlepiece.extension", primary: true) {
                                    NotificationCenter.default.post(name: .flyoutHide, object: nil)
                                    SettingsWindowController.shared.show(pane: .integrations)
                                }
                            } else if tab == .vercel {
                                vercelTab(now: now, proxy: proxy)
                            } else if tab == .neon {
                                NeonQuotaTab(store: service.neon, now: now, openSettings: openNeonSettings, open: open)
                                    .id(Tab.neon)
                            } else {
                                if tab == .activity, service.neon.connected,
                                   let snapshot = service.neon.snapshot,
                                   let (project, meter) = NeonQuota.worst(snapshot.projects, now: now) {
                                    NeonSummaryRow(project: project, meter: meter, now: now) { selectTab(.neon) }
                                }
                                sourceWarning(now: now)
                                if tab == .activity { activity(snapshot, now: now) }
                                else { repositories(snapshot, now: now) }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.bottom, 2)
                        .fixedSize(horizontal: false, vertical: true)
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { contentHeight = $0 }
                    }
                    .onChange(of: tab) { _, value in
                        if value == .neon {
                            DispatchQueue.main.async { if tab == .neon { proxy.scrollTo(Tab.neon, anchor: .top) } }
                        }
                    }
                    .onChange(of: vercelRoute) { old, new in
                        if new != nil {
                            DispatchQueue.main.async { proxy.scrollTo("vercel-top", anchor: .top) }
                        } else if let id = old?.projectID {
                            // Back returns to the row that was opened, once the list has laid out again.
                            // The list's own onAppear scrolls once its rows exist; nothing here may use it up first.
                            pendingScroll = "vercel|\(id)"
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 10) {
                    if let notice {
                        HStack(spacing: 6) {
                            Text(notice).font(.system(size: 11)).flyoutSecondary()
                            Spacer(minLength: 0)
                            if let undoID, snapshot.snoozed.contains(where: { $0.id == undoID }) {
                                action(tx("Undo", "Deshacer"), "arrow.uturn.backward", primary: true) {
                                    restoreReview(undoID)
                                }
                            }
                            headerButton("xmark", title: tx("Dismiss", "Cerrar")) {
                                self.notice = nil
                                undoID = nil
                            }
                        }
                        .padding(6)
                        .background(card, in: RoundedRectangle(cornerRadius: 8))
                        .accessibilityElement(children: .contain)
                    }
                    footer(now: now)
                }
            }
        }
        .onAppear {
            normaliseTab()
            service.panelOpened()
            normaliseVercelRoute()
        }
        .onChange(of: visibleTabs) { _, _ in normaliseTab() }
        .onChange(of: RouteState(tab: tab, route: vercelRoute, active: activeRoute)) { _, _ in normaliseVercelRoute() }
        .onChange(of: vercel.tokenRevision) { _, _ in
            vercelRoute = nil
            guard tab == .vercel else { return }
            if hasVercelToken { vercel.refresh() }
            else { normaliseTab() }
        }
        .onChange(of: contentHeight != nil) { _, measured in
            if measured { didMeasure() }
        }
        .task(id: tab) {
            guard tab == .repositories, !checkedClones else { return }
            let clones = await service.localClones()
            if !Task.isCancelled {
                localClones = clones
                checkedClones = true
            }
        }
    }

    private func header(now: Date) -> some View {
        HStack(spacing: 7) {
            Text(tx("Projects", "Proyectos")).font(.system(size: 14, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Spacer()
            if let updatedAt {
                Text(age(updatedAt, now: now)).font(.system(size: 11)).monospacedDigit().foregroundStyle(muted)
                    .help(tab == .neon ? NeonText.lastRead(updatedAt, now: now) : refreshHelp)
            }
            if tab != nil { refreshControl(now: now) }
            if tab == .neon {
                headerButton("gearshape", title: NeonText.openSettings, action: openNeonSettings)
            } else {
                headerButton("gearshape", title: tx("Projects settings", "Configuración de Proyectos"),
                             action: tab == .vercel ? openVercelSettings : openSettings)
            }
        }
        .frame(minHeight: 24)
    }

    @ViewBuilder private func refreshControl(now: Date) -> some View {
        if tab == .neon ? service.neon.refreshing : (tab == .vercel ? vercel.refreshing : service.refreshing) {
            ProgressView().controlSize(.mini).frame(width: 22, height: 22)
                .accessibilityLabel(tx("Refreshing", "Actualizando"))
        } else {
            headerButton("arrow.clockwise", title: tx("Refresh", "Actualizar")) {
                if tab == .vercel {
                    fitAfterInteraction()
                    vercel.refresh(force: true, projectID: activeRoute?.projectID)
                } else if tab == .neon {
                    service.neon.refresh()
                } else {
                    service.refresh()
                }
            }
            .disabled(tab == .vercel && (vercel.rateLimit?.retryAt ?? .distantPast) > now)
        }
    }

    private var updatedAt: Date? {
        switch tab {
        case .activity, .repositories: service.updatedAt
        case .vercel: vercel.updatedAt
        case .neon: service.neon.snapshot?.readAt
        case nil: nil
        }
    }

    private var refreshHelp: String {
        tab == .vercel ? tx("Last project refresh", "Última actualización de proyectos")
            : tx("Oldest successful source refresh", "Lectura correcta más antigua de las fuentes")
    }

    private var selector: some View {
        HStack(spacing: 2) {
            ForEach(visibleTabs, id: \.self) { choice in
                let selected = tab == choice
                let select = { selectTab(choice) }
                Button(action: select) {
                    Text(choice.title)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(selected ? Color.primary : secondary)
                        .frame(maxWidth: .infinity, minHeight: 25)
                        .background(selected ? lift : .clear, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(selected ? line : .clear, lineWidth: 1))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plainPointer)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(ink.opacity(0.06), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(line, lineWidth: 1))
        .accessibilityElement(children: .contain)
    }

    private func normaliseTab() {
        guard selectedTab != tab else { return }
        if let tab {
            selectTab(tab)
        } else {
            selectedTab = nil
            expanded = nil
            vercelRoute = nil
            fitAfterInteraction()
        }
    }

    private func selectTab(_ choice: Tab) {
        fitAfterInteraction()
        selectedTab = choice
        expanded = nil
        vercelRoute = nil
        if choice == .vercel { vercel.refresh() }
    }

    private func headerButton(_ symbol: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .medium))
                .frame(width: 22, height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plainPointer).foregroundStyle(secondary).help(title).accessibilityLabel(title)
    }

    @ViewBuilder private func activity(_ snapshot: ProjectsSnapshot, now: Date) -> some View {
        if snapshot.groups.isEmpty {
            emptyCard(snapshot, state: service.emptyState(now: now))
        }
        ForEach(snapshot.groups, id: \.self) { group in
            switch group {
            case .attention:
                section(tx("Needs attention", "Requiere atención"), rows: snapshot.incidents, showCount: true,
                        icon: "exclamationmark.triangle", tint: snapshot.tone.color(dark: dark)) { item in
                    incidentRow(item, preview: item.pr.flatMap { snapshot.previews[$0.id] }, now: now)
                }
            case .reviews:
                section(tx("To review", "Para revisar"), rows: snapshot.reviews, showCount: true) {
                    prRow($0, review: true, ready: false, preview: snapshot.previews[$0.id], now: now)
                }
            case .own:
                section(tx("Your PRs", "Tus PRs"), rows: snapshot.own, showCount: true) {
                    prRow($0, review: false, ready: snapshot.readyIDs.contains($0.id), preview: snapshot.previews[$0.id], now: now)
                }
            }
        }
    }

    @ViewBuilder private func repositories(_ snapshot: ProjectsSnapshot, now: Date) -> some View {
        let pinned = snapshot.projects.filter(\.pinned)
        let recent = snapshot.projects.filter { !$0.pinned }
        if !pinned.isEmpty {
            section(tx("Pinned", "Fijados"), rows: pinned, icon: "pin", tint: accent) { repoRow($0, now: now) }
        }
        if !recent.isEmpty {
            section(tx("Recent", "Recientes"), rows: recent) { repoRow($0, now: now) }
        }
        if snapshot.projects.isEmpty {
            Text(tx("No pinned or recent repos", "No hay repos fijados ni recientes"))
                .font(.system(size: 12)).flyoutSecondary().padding(8)
        }
        if service.hasMoreReviews, let url = ProjectsCore.reviewsURL(now: now, older: false) {
            textAction(tx("See all recent review requests", "Ver todas las solicitudes recientes"), "arrow.right") { open(url) }
        }
        if let url = ProjectsCore.olderReviewsURL(now: now), case .connected = service.githubStatus {
            textAction(tx("Review requests older than 14 days", "Ver solicitudes de hace más de 14 días"), "arrow.right") { open(url) }
        }
        if !snapshot.snoozed.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                textAction(tx("Snoozed reviews (\(snapshot.snoozed.count))", "Revisiones pospuestas (\(snapshot.snoozed.count))"),
                           dismissedReviews ? "chevron.down" : "chevron.right") { dismissedReviews.toggle() }
                if dismissedReviews {
                    ForEach(snapshot.snoozed) { pr in
                        HStack {
                            Text(pr.title).font(.system(size: 11.5)).lineLimit(1).help(pr.id)
                            Spacer()
                            action(tx("Undo", "Deshacer"), "arrow.uturn.backward") { restoreReview(pr.id) }
                        }
                        .padding(.horizontal, 8)
                    }
                }
            }
        }
    }

    private func section<Item: Identifiable, Content: View>(_ title: String, rows: [Item], showCount: Bool = false,
                                                            icon: String? = nil, tint: Color? = nil,
                                                            @ViewBuilder row: @escaping (Item) -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                if let icon { Image(systemName: icon).foregroundStyle(tint ?? secondary) }
                Text(title).accessibilityAddTraits(.isHeader)
                if showCount {
                    Text(rows.count.formatted()).font(.system(size: 10, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(tint ?? secondary).padding(.horizontal, 5).padding(.vertical, 2)
                        .background((tint ?? ink).opacity(0.10), in: RoundedRectangle(cornerRadius: 5))
                }
            }
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(secondary).padding(.horizontal, 8)
            .padding(.top, tint == nil ? 0 : 8).padding(.bottom, 3)
            ForEach(rows) { item in
                if item.id != rows.first?.id { rule.padding(.horizontal, 3) }
                row(item)
            }
        }
        .padding(tint == nil ? 0 : 2)
        .background {
            if let tint {
                let shape = RoundedRectangle(cornerRadius: 11)
                shape.fill(card)
                    .overlay(shape.fill(LinearGradient(colors: [tint.opacity(0.09), .clear], startPoint: .topLeading, endPoint: .bottomTrailing)))
                    .overlay(shape.strokeBorder(tint.opacity(0.25), lineWidth: 1))
            }
        }
    }

    private var rule: some View {
        Rectangle().fill(line).frame(height: 1)
    }

    private func row<Content: View>(id: String, repository: String, title: String, meta: [String],
                                    date: Date?, now: Date, badge: ProjectBadge, substate: String? = nil,
                                    subtitle: String? = nil,
                                    important: Bool = false, mark: ProjectMark.Source? = nil, @ViewBuilder detail: () -> Content) -> some View {
        let isOpen = expanded == id
        let toggle = { expanded = isOpen ? nil : id }
        return VStack(alignment: .leading, spacing: 0) {
            Button(action: toggle) {
                HStack(spacing: 8) {
                    ProjectMark(source: mark ?? .key(repository), name: repository, dark: dark, card: card, line: line)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(.system(size: 12.5, weight: .semibold)).lineLimit(important ? 2 : 1)
                        if let subtitle {
                            Text(subtitle).font(.system(size: 10.5)).foregroundStyle(muted)
                                .lineLimit(2).help(subtitle)
                        }
                        HStack(spacing: 4) {
                            if !meta.isEmpty { Text(meta.joined(separator: " · ")).lineLimit(1) }
                            if let date {
                                Text((meta.isEmpty ? "" : "· ") + age(date, now: now)).monospacedDigit().fixedSize()
                            }
                        }
                        .font(.system(size: 10.5)).foregroundStyle(muted)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    VStack(alignment: .trailing, spacing: 2) {
                        badgeView(badge)
                        if let substate { Text(substate).font(.system(size: 10)).foregroundStyle(muted).fixedSize() }
                    }
                    Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8, weight: .semibold)).foregroundStyle(muted).frame(width: 9)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 7).padding(.vertical, 5)
                .frame(minHeight: 44)
                .modifier(ProjectsRowHover(tint: ink))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plainPointer)
            .help(title)
            .accessibilityValue(isOpen ? tx("Expanded", "Desplegado") : tx("Collapsed", "Plegado"))
            if isOpen {
                VStack(alignment: .leading, spacing: 7) { detail() }
                    .font(.system(size: 11)).foregroundStyle(secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 38).padding(.trailing, 8).padding(.bottom, 8)
            }
        }
        .background(isOpen ? ink.opacity(0.065) : .clear, in: RoundedRectangle(cornerRadius: 7))
    }

    private func projectMark(_ project: VercelCore.Project) -> some View {
        ProjectMark(source: .project(project.id), name: project.name, dark: dark, card: card, line: line)
    }

    private func badgeView(_ badge: ProjectBadge) -> some View {
        let tint = badge.tone == .normal ? muted : color(badge.tone)
        return HStack(spacing: 3) {
            if let icon = badge.icon { Image(systemName: icon).font(.system(size: 9, weight: .semibold)) }
            Text(badge.text).font(.system(size: 10, weight: .semibold))
        }
        .foregroundStyle(tint).padding(.horizontal, 6).padding(.vertical, 3)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
        .fixedSize()
    }

    private func color(_ tone: StatusTone) -> Color {
        if tone == .attention { return ProjectsSnapshot.Tone.attention.color(dark: dark) }
        return StatusColor.color(tone, dark: dark)
    }

    private func prRow(_ pr: ProjectPullRequest, review: Bool, ready: Bool, preview: URL?, now: Date) -> some View {
        let badge: ProjectBadge = if ready { ProjectBadge(tx("Ready to merge", "Listo para merge"), "checkmark", .ok) }
        else if pr.review == .draft { ProjectBadge(tx("Draft", "Borrador"), "doc.text") }
        else if pr.inMergeQueue { ProjectBadge(tx("Queued", "En cola"), "clock") }
        else if pr.checks == .none && !review { ProjectBadge(tx("Waiting", "En espera"), "clock") }
        else { pr.checks.badge }
        let meta = [shortName(pr.repository), "#\(pr.number)", review ? pr.author : nil].compactMap { $0 }
        return row(id: "pr|\(pr.id)", repository: pr.repository, title: pr.title, meta: meta,
                   date: pr.updatedAt, now: now, badge: badge) {
            if review {
                ProjectsReviewChecks(pr: pr) { checks in
                    prDetail(pr, review: true, preview: preview, checks: checks)
                }
                .id(pr.checkPage)
            } else {
                prDetail(pr, review: false, preview: preview, ready: ready)
            }
        }
    }

    @ViewBuilder private func prDetail(_ pr: ProjectPullRequest, review: Bool, preview: URL?,
                                       checks: [ProjectCheckDetail] = [], ready: Bool = false) -> some View {
        if ready {
            Text(tx("GitHub confirms this commit meets the merge requirements.",
                    "GitHub confirma que este commit cumple los requisitos de merge."))
        }
        if let branch = pr.branch {
            let source = pr.headRepository.flatMap { $0.caseInsensitiveCompare(pr.repository) == .orderedSame ? nil : $0 }
            Text([source, branch].compactMap { $0 }.joined(separator: " · ")).font(.system(size: 10.5, design: .monospaced))
        }
        checkSummary(checks, head: pr.head)
        ProjectsActionLayout {
            checkActions(checks)
            if review { link(tx("View diff", "Ver diff"), pr.url.appendingPathComponent("files"), primary: true) }
            if let preview { link(tx("Open preview", "Abrir preview"), preview, primary: !review && checks.isEmpty) }
            if !review { link(tx("Open PR", "Abrir PR"), pr.url, primary: preview == nil && checks.isEmpty) }
            if let branch = pr.branch {
                copyAction(tx("Copy branch", "Copiar rama"), value: branch)
            }
            copyAction(tx("Copy link", "Copiar enlace"), value: pr.url.absoluteString)
            if review {
                action(tx("Snooze", "Posponer"), "clock") {
                    service.snoozeReview(pr.id)
                    expanded = nil
                    undoID = pr.id
                    notice = tx("Snoozed until tomorrow at 09:00.", "Pospuesta hasta mañana a las 09:00.")
                }
                .help(tx("Snooze until tomorrow at 09:00", "Posponer hasta mañana a las 09:00"))
            }
        }
    }

    @ViewBuilder private func incidentRow(_ item: ProjectIncident, preview: URL?, now: Date) -> some View {
        switch item.kind {
        case .deploy:
            if let deploy = item.deploy {
                row(id: item.id, repository: item.repository ?? deploy.name,
                    title: tx("Deploy attempt failed", "Falló el intento de deploy"),
                    meta: [item.repository.map(shortName) ?? deploy.name, "Vercel"], date: item.date, now: now,
                    badge: ProjectBadge(tx("Production", "Producción"), "xmark", .critical), important: true,
                    mark: .project(deploy.apiProjectID ?? deploy.projectID)) {
                    Text(deploy.name + " · " + tx("Production", "Producción"))
                    if item.retrying { Text(tx("A newer attempt is building.", "Hay un intento nuevo en curso.")) }
                    if deploy.finishedAt == nil {
                        Text(tx("The failure time is unconfirmed. The row shows when the deploy started.",
                                "La hora del fallo está sin confirmar. La fila muestra cuándo empezó el deploy."))
                    }
                    if let published = deploy.publishedID, published != deploy.deploymentID,
                       service.sourceState(.vercel, now: now) == .current {
                        Text(tx("A previous version is still published.", "Una versión anterior sigue publicada."))
                    }
                    checkSummary(item.failedChecks, head: deploy.head)
                    ProjectsActionLayout {
                        if let url = deploy.inspectorURL {
                            link(tx("View deploy log", "Ver log del deploy"), url, primary: true)
                            copyAction(tx("Copy link", "Copiar enlace"), value: url.absoluteString)
                        }
                        checkActions(item.failedChecks.filter { $0.url != deploy.inspectorURL })
                    }
                }
            }
        case .sentry:
            if let issue = item.issue, let group = item.sentry {
                row(id: item.id, repository: item.repository ?? group.slug, title: issue.title ?? issue.shortId ?? group.slug,
                    meta: [item.repository.map(shortName) ?? group.slug, "Sentry"], date: item.date, now: now,
                    badge: ProjectBadge(tx("New", "Nuevo"), "exclamationmark.triangle", .attention),
                    // A Sentry slug is not a Vercel name: only a linked repo picks a logo.
                    mark: item.repository.map { .key($0) } ?? ProjectMark.Source.none) {
                    let impact = [
                        issue.shortId, tx("Production", "Producción"), tx("High priority", "Prioridad alta"),
                        issue.count.map { tx("Events \($0)", "Eventos \($0)") },
                        issue.userCount.map { tx("Users \($0)", "Usuarios \($0)") }
                    ].compactMap { $0 }
                    Text(impact.joined(separator: " · "))
                    if let url = issue.url(in: group) {
                        ProjectsActionLayout {
                            link(tx("View issue", "Ver issue"), url, primary: true)
                            copyAction(tx("Copy link", "Copiar enlace"), value: url.absoluteString)
                        }
                    }
                }
            }
        case .ci:
            if let repo = item.repo {
                let branch = repo.branch ?? tx("default branch", "rama principal")
                row(id: item.id, repository: repo.id, title: tx("CI failed on \(branch)", "CI falló en \(branch)"),
                    meta: [repo.name, "GitHub"], date: item.date, now: now, badge: ProjectCheck.failure.badge, important: true) {
                    checkSummary(item.failedChecks, head: repo.head)
                    ProjectsActionLayout {
                        checkActions(item.failedChecks)
                        if let url = item.failedChecks.compactMap(\.url).first {
                            copyAction(tx("Copy link", "Copiar enlace"), value: url.absoluteString)
                        }
                    }
                }
            }
        case .pullRequest:
            if let pr = item.pr {
                let conflict = pr.mergeable == "CONFLICTING" || pr.mergeState == "DIRTY"
                let status = if !item.failedChecks.isEmpty { ProjectCheck.failure.badge }
                else if conflict { ProjectBadge(tx("Conflicts", "Conflictos"), "exclamationmark.triangle", .attention) }
                else { ProjectBadge(tx("Changes requested", "Cambios pedidos"), "exclamationmark.triangle", .attention) }
                row(id: item.id, repository: pr.repository, title: pr.title, meta: [shortName(pr.repository), "#\(pr.number)"],
                    date: item.date, now: now, badge: status, important: item.critical) {
                    if conflict { Text(tx("GitHub reports merge conflicts.", "GitHub detecta conflictos de merge.")) }
                    if pr.review == .changesRequested { Text(tx("A reviewer requested changes.", "Una revisión pidió cambios.")) }
                    prDetail(pr, review: false, preview: preview, checks: item.failedChecks)
                }
            }
        }
    }

    private func repoRow(_ project: TrayProject, now: Date) -> some View {
        let repo = project.repository
        let production = project.production
        let status: String? = if production.contains(where: { $0.state == .failed }) { tx("Prod · attempt failed", "Prod · falló intento") }
        else if production.contains(where: { $0.state == .building }) { tx("Prod · building", "Prod · en curso") }
        else if production.contains(where: { $0.publishedID != nil }) { tx("Prod · published", "Prod · publicada") }
        else if production.contains(where: { $0.state == .ready }) { tx("Prod · build ready", "Prod · build listo") }
        else { nil }
        return row(id: "repo|\(repo.id)", repository: repo.id, title: repo.name,
                   meta: [repo.branch ?? tx("No branch", "Sin rama"), "Push"], date: repo.pushedAt, now: now,
                   badge: repo.checks.badge, substate: status) {
            Text(repo.nameWithOwner)
            checkSummary(repo.checkDetails.filter(\.failed), head: repo.head)
            ProjectsActionLayout {
                if let path = localClones[repo.id] {
                    action(tx("Open editor", "Abrir editor"), "arrow.up.right", primary: true) {
                        guard openingEditors.insert(repo.id).inserted else { return }
                        Task {
                            defer { openingEditors.remove(repo.id) }
                            editorErrors.removeValue(forKey: repo.id)
                            do {
                                try await service.openEditor(repository: repo.id, path: path)
                                NotificationCenter.default.post(name: .flyoutHide, object: nil)
                            } catch ProjectsEditor.OpenError.unverifiedClone {
                                localClones.removeValue(forKey: repo.id)
                                editorErrors[repo.id] = tx("The linked folder could not be verified.", "No se pudo verificar la carpeta vinculada.")
                            } catch ProjectsEditor.OpenError.unavailable {
                                editorErrors[repo.id] = tx("The selected editor is unavailable.", "El editor seleccionado no está disponible.")
                            } catch {
                                editorErrors[repo.id] = tx("Could not open the editor. \(error.localizedDescription)",
                                                           "No se pudo abrir el editor. \(error.localizedDescription)")
                            }
                        }
                    }
                    .disabled(openingEditors.contains(repo.id))
                    .help(path)
                }
                if let url = repo.checkDetails.sorted(by: { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }).compactMap(\.runURL).first {
                    link(tx("View CI run", "Ver ejecución de CI"), url, primary: true)
                } else if let url = repo.checkDetails.compactMap(\.url).first {
                    link(tx("View check", "Ver check"), url, primary: true)
                } else if let url = repo.actionsURL, repo.checks != .none {
                    link(tx("View Actions", "Ver Actions"), url, primary: true)
                }
                if let url = project.sentry?.issuesURL { link(tx("Open Sentry", "Abrir Sentry"), url) }
                link(tx("Open GitHub", "Abrir GitHub"), repo.url)
                action(project.pinned ? tx("Unpin", "Desfijar") : tx("Pin", "Fijar"), project.pinned ? "pin.slash" : "pin") {
                    service.togglePin(repo.id)
                }
            }
            if let error = editorErrors[repo.id] {
                Text(error).foregroundStyle(color(.attention))
            }
            ForEach(production.indices, id: \.self) { index in
                let deploy = production[index]
                if let url = deploy.inspectorURL {
                    ProjectsActionLayout {
                        link(deploy.name + " · " + productionLabel(deploy), url)
                    }
                } else {
                    Text(deploy.name + " · " + productionLabel(deploy))
                }
            }
        }
    }

    private func productionLabel(_ deploy: ProjectDeployment) -> String {
        switch deploy.state {
        case .failed: tx("attempt failed", "falló intento")
        case .building: tx("building", "en curso")
        case .ready:
            deploy.publishedID != nil && deploy.publishedID == deploy.deploymentID
                ? tx("published", "publicada") : tx("build ready", "build listo")
        case .canceled: tx("canceled", "cancelado")
        case .unknown: tx("unknown", "desconocido")
        }
    }

    @ViewBuilder private func checkSummary(_ checks: [ProjectCheckDetail], head: String?) -> some View {
        if !checks.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                if let head { Text(tx("Commit", "Commit") + " " + String(head.prefix(7))).foregroundStyle(muted) }
                Text(checks.map(\.name).joined(separator: " · ")).foregroundStyle(.primary)
            }
            .font(.system(size: 10.5, design: .monospaced))
            .frame(maxWidth: .infinity, alignment: .leading).padding(7)
            .background(FlyoutStyle.surface(dark: dark), in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(line, lineWidth: 1))
        }
    }

    @ViewBuilder private func checkActions(_ checks: [ProjectCheckDetail]) -> some View {
        let links = checks.compactMap { check in check.url.map { (check.name, $0) } }
        ForEach(links.indices, id: \.self) { index in
            let (name, url) = links[index]
            let isActions = url.host == "github.com" && url.path.contains("/actions/runs/")
            let title = if links.count > 1 { name }
            else if isActions && url.path.contains("/job/") { tx("View job log", "Ver log del job") }
            else if isActions { tx("View CI run", "Ver ejecución de CI") }
            else { tx("View failed check", "Ver check fallido") }
            link(title, url, primary: index == 0).help(name)
        }
    }

    private func emptyCard(_ snapshot: ProjectsSnapshot, state: ProjectsEmptyState) -> some View {
        let green = state == .green
        let tint = green ? color(.ok) : muted
        let title: String
        let subtitle: String?
        switch state {
        case .green:
            title = tx("All green", "Todo en verde")
            subtitle = tx("CI passed on \(snapshot.projects.count) monitored repos.", "CI verde en \(snapshot.projects.count) repos monitoreados.")
        case .quiet:
            title = tx("Nothing pending", "Sin pendientes")
            subtitle = tx("See the status of each default branch in Repos.", "Consulta el estado de cada rama principal en Repos.")
        case .loading:
            title = tx("Loading projects…", "Cargando proyectos…")
            subtitle = nil
        case .incomplete:
            title = tx("No activity in the available data", "Sin actividad en los datos disponibles")
            subtitle = nil
        }
        let shape = RoundedRectangle(cornerRadius: 11)
        return HStack(alignment: .top, spacing: 9) {
            Image(systemName: green ? "checkmark.circle" : "clock")
                .font(.system(size: 19, weight: .medium)).foregroundStyle(tint)
                .frame(width: 32, height: 32)
                .background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: 9))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 13, weight: .semibold))
                if let subtitle { Text(subtitle).font(.system(size: 11)).foregroundStyle(secondary) }
                textAction(tx("View Repos", "Ver Repos"), "arrow.right") {
                    selectTab(.repositories)
                }
                .padding(.leading, -6)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background {
            shape.fill(card)
                .overlay(shape.fill(LinearGradient(colors: [tint.opacity(0.10), .clear], startPoint: .topLeading, endPoint: .bottomTrailing)))
                .overlay(shape.strokeBorder(tint.opacity(0.26), lineWidth: 1))
        }
    }

    @ViewBuilder private func sourceWarning(now: Date, settingUp: Bool = false) -> some View {
        if service.hasPartialSources(now: now) {
            VStack(alignment: .leading, spacing: 5) {
                Label(settingUp ? tx("Set up Projects", "Configura Proyectos") : tx("Partial data", "Lectura parcial"),
                      systemImage: settingUp ? "gearshape" : "exclamationmark.triangle")
                    .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(color(.attention))
                ForEach(ProjectsSource.allCases) { source in
                    let state = service.sourceState(source, now: now)
                    if state == .stale || state == .partial {
                        Text(sourceMessage(source, state: state)).font(.system(size: 11)).foregroundStyle(secondary)
                        if let provider = source.provider, service.connection(provider).needsTokenAction {
                            action(tx("Open Integrations", "Abrir Integraciones"), "puzzlepiece.extension", primary: true) {
                                NotificationCenter.default.post(name: .flyoutHide, object: nil)
                                SettingsWindowController.shared.show(detail: provider == .vercel ? .vercel : .sentry)
                            }
                        }
                    }
                }
                if service.snapshot.uncertainProductionTiming {
                    Text(tx("Vercel · production failure time unconfirmed", "Vercel · hora del fallo de producción sin confirmar"))
                        .font(.system(size: 11)).foregroundStyle(secondary)
                }
                if service.githubStatus == .missing {
                    Text("brew install gh").font(.system(size: 10.5, design: .monospaced)).textSelection(.enabled)
                }
                if service.githubStatus == .missing || service.githubStatus == .signedOut {
                    action(tx("Set up GitHub", "Configurar GitHub"), "puzzlepiece.extension", primary: true) {
                        NotificationCenter.default.post(name: .flyoutHide, object: nil)
                        SettingsWindowController.shared.show(detail: .github)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(8)
            .background(color(.attention).opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func sourceMessage(_ source: ProjectsSource, state: ProjectsSourceState) -> String {
        if state == .stale { return tx("\(source.rawValue) · stale data", "\(source.rawValue) · datos vencidos") }
        switch source {
        case .github:
            switch service.githubStatus {
            case .missing: return tx("GitHub · install GitHub CLI", "GitHub · instala GitHub CLI")
            case .signedOut: return tx("GitHub · sign in from Terminal", "GitHub · inicia sesión en Terminal")
            case .failed(let problem): return "GitHub · " + problem.text
            default: return tx("GitHub · some results are missing", "GitHub · faltan algunos resultados")
            }
        case .vercel, .sentry:
            guard let provider = source.provider else { return source.rawValue }
            let connection = service.connection(provider)
            if connection.hasTokenRejection {
                if case .failed = connection {
                    return tx("The \(provider.name) token stopped working.", "El token de \(provider.name) dejó de funcionar.")
                }
                return tx("The \(provider.name) token was rejected for some reads.", "El token de \(provider.name) fue rechazado en algunas lecturas.")
            }
            return connection.errorText(for: provider) ?? source.rawValue
        }
    }

    @ViewBuilder private func footer(now: Date) -> some View {
        if tab == .neon {
            VStack(alignment: .leading, spacing: 8) {
                rule
                Text(NeonText.footer).font(.system(size: 10)).foregroundStyle(muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            sourcesFooter(now: now)
        }
    }

    private func sourcesFooter(now: Date) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            rule
            HStack(spacing: 12) {
                ForEach(tab == .vercel ? [.vercel] : ProjectsSource.allCases) { source in
                    let state = tab == .vercel ? vercelSourceState(now: now) : service.sourceState(source, now: now)
                    let tint = state == .current ? color(.ok) : state == .partial || state == .stale ? color(.attention) : muted
                    let label = sourceLabel(state)
                    HStack(spacing: 4) {
                        Circle().fill(tint).frame(width: 5, height: 5)
                        Text(source.rawValue)
                    }
                    .font(.system(size: 10)).foregroundStyle(muted)
                    .help(label).accessibilityElement(children: .ignore).accessibilityLabel(source.rawValue + " · " + label)
                }
            }
        }
    }

    private func sourceLabel(_ state: ProjectsSourceState) -> String {
        switch state {
        case .current: tx("Up to date", "Al día")
        case .partial: tx("Partial data", "Lectura parcial")
        case .stale: tx("Stale data", "Datos vencidos")
        case .loading: tx("Loading", "Cargando")
        case .disconnected: tx("Disconnected", "Sin conectar")
        }
    }

    private func action(_ title: String, _ symbol: String, primary: Bool = false,
                        perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Label(title, systemImage: symbol)
                .font(.system(size: 10.5, weight: .semibold)).lineLimit(1)
                .foregroundStyle(primary ? accent : Color.primary)
                .padding(.horizontal, 7).frame(minHeight: 25)
                .background(primary ? accent.opacity(0.11) : lift, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(line, lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plainPointer).help(title)
    }

    private func textAction(_ title: String, _ symbol: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            HStack(spacing: 5) {
                Text(title)
                Image(systemName: symbol).font(.system(size: 9, weight: .semibold))
            }
            .font(.system(size: 10.5, weight: .semibold)).foregroundStyle(accent)
            .padding(.horizontal, 6).frame(minHeight: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plainPointer)
    }

    private func link(_ title: String, _ url: URL, primary: Bool = false) -> some View {
        action(title, "arrow.up.right", primary: primary) { open(url) }
    }

    private func copyAction(_ title: String, value: String) -> some View {
        action(title, "document.on.document") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value, forType: .string)
            notice = tx("Copied.", "Copiado.")
            undoID = nil
        }
    }

    private func restoreReview(_ id: String) {
        service.restoreReview(id)
        expanded = "pr|\(id)"
        undoID = nil
        notice = tx("Review restored.", "Revisión recuperada.")
    }

    private func shortName(_ repository: String) -> String {
        repository.split(separator: "/").last.map(String.init) ?? repository
    }

    private func age(_ date: Date, now: Date) -> String {
        guard date != .distantPast else { return tx("No push", "Sin push") }
        return ProjectsCore.relativeAge(date, now: now, language: tx("en", "es"))
    }

    private func openSettings() {
        NotificationCenter.default.post(name: .flyoutHide, object: nil)
        SettingsWindowController.shared.show(detail: .projects)
    }

    private func openNeonSettings() {
        NotificationCenter.default.post(name: .flyoutHide, object: nil)
        SettingsWindowController.shared.show(detail: .neon)
    }

    private func open(_ url: URL) {
        NSWorkspace.shared.open(url)
        NotificationCenter.default.post(name: .flyoutHide, object: nil)
    }
}

/// The Vercel tab: the list, the usage screen and the project screen. Every screen keeps the panel width.
private extension ProjectsPane {
    struct VercelStateLook {
        let symbol: String
        let tone: StatusTone
        let word: String
    }

    func vercelState(_ state: VercelCore.State) -> VercelStateLook {
        switch state {
        case .ready: VercelStateLook(symbol: "checkmark.circle.fill", tone: .ok, word: tx("Ready", "Listo"))
        case .building: VercelStateLook(symbol: "clock.arrow.circlepath", tone: .attention, word: tx("Building", "Compilando"))
        case .queued: VercelStateLook(symbol: "clock", tone: .normal, word: tx("Queued", "En cola"))
        case .error: VercelStateLook(symbol: "xmark.circle.fill", tone: .critical, word: tx("Error", "Error"))
        case .canceled: VercelStateLook(symbol: "minus.circle", tone: .normal, word: tx("Canceled", "Cancelado"))
        case .unknown: VercelStateLook(symbol: "questionmark.circle", tone: .normal, word: tx("Unknown", "Desconocido"))
        }
    }

    func vercelTint(_ tone: StatusTone) -> Color { tone == .normal ? muted : color(tone) }

    /// The symbol and, unless `showWord` is false, the word of a deploy state, in its tone.
    func vercelStateLabel(_ state: VercelCore.State, showWord: Bool = true) -> some View {
        let look = vercelState(state)
        return HStack(spacing: 3) {
            Image(systemName: look.symbol).font(.system(size: 10, weight: .semibold))
            if showWord { Text(look.word).font(.system(size: 10.5, weight: .semibold)) }
        }
        .foregroundStyle(vercelTint(look.tone))
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(look.word)
    }

    // MARK: Navigation

    func normaliseVercelRoute() {
        // A route the pane doesn't show must not stay set: Esc would go "back" with nothing visible changing.
        if vercelRoute != nil && (tab != .vercel || activeRoute == nil) { vercelRoute = nil }
    }

    func openVercelRoute(_ route: VercelCore.Route) {
        fitAfterInteraction()
        vercelRoute = route
    }

    func scrollToPendingRow(_ proxy: ScrollViewProxy) {
        guard let id = pendingScroll, activeRoute == nil else { return }
        pendingScroll = nil
        proxy.scrollTo(id, anchor: .center)
    }

    var vercelBackBar: some View {
        HStack {
            Button {
                fitAfterInteraction()
                vercelRoute = nil
            } label: {
                Label(tx("Back", "Volver"), systemImage: "chevron.left").font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(.plainPointer).flyoutSecondary()
            .accessibilityLabel(tx("Back to Vercel projects", "Volver a proyectos de Vercel"))
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder func vercelTab(now: Date, proxy: ScrollViewProxy) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: 0).id("vercel-top")
            if let directory = vercel.directory, let route = activeRoute {
                switch route {
                case .usage(let teamID):
                    if let group = directory.groups.first(where: { $0.billingTeamID == teamID }) {
                        vercelUsageDetail(group, now: now)
                    }
                case .project(let id):
                    if let group = directory.groups.first(where: { $0.projects.contains { $0.id == id } }),
                       let project = group.projects.first(where: { $0.id == id }) {
                        vercelProjectDetail(project, group: group, username: directory.account.username, now: now)
                    }
                }
            } else {
                vercelList(now: now)
                    .onAppear { DispatchQueue.main.async { scrollToPendingRow(proxy) } }
            }
        }
    }

    // MARK: List

    @ViewBuilder func vercelRateLimit(now: Date) -> some View {
        if let limit = vercel.rateLimit {
            if limit.retryAt > now {
                // Minutes are enough; the day appears only when the limit lifts on another day.
                let locale = Locale(identifier: tx("en", "es"))
                let retry = Calendar.current.isDate(limit.retryAt, inSameDayAs: now)
                    ? limit.retryAt.formatted(.dateTime.hour().minute().locale(locale))
                    : limit.retryAt.formatted(.dateTime.month().day().hour().minute().locale(locale))
                vercelWarning(tx("Vercel’s request limit was reached. Try again after \(retry).",
                                 "Se alcanzó el límite de solicitudes de Vercel. Intenta de nuevo a partir de \(retry)."),
                              settings: false)
            } else {
                vercelWarning(tx("Vercel’s request limit was reached. You can refresh now.",
                                 "Se alcanzó el límite de solicitudes de Vercel. Ya puedes actualizar."), settings: false)
            }
        }
    }

    func vercelList(now: Date) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            vercelRateLimit(now: now)
            if let issue = vercel.directoryProblem {
                vercelWarning(vercelProblem(issue))
            }
            if let directory = vercel.directory {
                let single = directory.groups.count == 1
                ForEach(directory.groups) { group in
                    if group.billingTeamID != nil {
                        vercelUsageStrip(group, single: single, now: now)
                    } else {
                        vercelUsageLinkRow(group, single: single)
                    }
                }
                ForEach(directory.groups.filter { !$0.projects.isEmpty }) { group in
                    section(single ? tx("Projects", "Proyectos") : vercelGroupTitle(group), rows: group.projects,
                            showCount: true) { project in
                        vercelProjectRow(project, group: group, now: now)
                    }
                }
                if directory.groups.allSatisfy({ $0.projects.isEmpty }), vercel.directoryProblem == nil {
                    Text(tx("There are no projects in this account", "No hay proyectos en esta cuenta"))
                        .font(.system(size: 12)).flyoutSecondary().padding(8)
                }
            } else if vercel.refreshing {
                Text(tx("Loading Vercel projects…", "Cargando proyectos de Vercel…"))
                    .font(.system(size: 12)).flyoutSecondary().padding(8)
            }
        }
    }

    @ViewBuilder func vercelUsageStrip(_ group: VercelCore.Group, single: Bool, now: Date) -> some View {
        let teamID = group.billingTeamID ?? group.id
        let read = vercel.billing[teamID]
        let title = single ? tx("Usage this cycle", "Uso del ciclo")
            : VercelCore.clip(vercelGroupTitle(group), maxCharacters: 28, at: [" ", "-", "_"])
        if let summary = read?.summary?.current(at: now) {
            let spent = vercelMoney(summary.spent, currency: summary.currency)
            let credit = vercelMoney(VercelBilling.includedCredit, currency: VercelBilling.creditCurrency)
            let meter = summary.meter
            let note = tx("Usage cost before credits, calculated by Cala.", "Coste de uso antes de créditos, calculado por Cala.")
            let help = read?.problem.map { note + " " + vercelBillingProblem($0) } ?? note
            Button { openVercelRoute(.usage(teamID: teamID)) } label: {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(title).font(.system(size: 11.5, weight: .semibold)).lineLimit(1)
                        Spacer(minLength: 6)
                        Text(meter == nil ? tx("\(spent) this cycle", "\(spent) en este ciclo")
                                          : tx("\(spent) of \(credit)", "\(spent) de \(credit)"))
                            .font(.system(size: 11.5, weight: .semibold)).monospacedDigit().fixedSize()
                        Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(muted).frame(width: 9).accessibilityHidden(true)
                    }
                    if let meter {
                        HStack(spacing: 8) {
                            vercelMeterBar(meter, height: 5)
                            vercelMeterCaption(meter, currency: summary.currency, detailed: false)
                                .font(.system(size: 10.5)).monospacedDigit().fixedSize()
                        }
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 8)
                .modifier(ProjectsRowHover(tint: ink))
                .background(card, in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plainPointer)
            .help(help)
            .accessibilityHint(tx("Shows usage details", "Muestra el detalle del uso"))
        } else {
            let forbidden = read?.problem == .forbidden
            let message = if forbidden { tx("Usage not available for your role", "Uso no disponible para tu rol") }
                else if read == nil || read?.loading == true { tx("Loading usage…", "Cargando uso…") }
                else { vercelBillingProblem(read?.problem ?? .noData) }
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(forbidden ? muted : Color.primary).lineLimit(1)
                    Text(message).font(.system(size: 11)).foregroundStyle(forbidden ? muted : secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 6)
                // A role that can't see usage in Vercel gets no link to it.
                if !forbidden {
                    vercelIconLink("arrow.up.right", title: tx("See usage in Vercel", "Ver uso en Vercel"), url: group.usageURL)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(card, in: RoundedRectangle(cornerRadius: 8))
        }
    }

    /// A team without usage data: a static row in the strip stack, with the same card and insets as a strip.
    func vercelUsageLinkRow(_ group: VercelCore.Group, single: Bool) -> some View {
        let title = single ? tx("Usage", "Uso")
            : VercelCore.clip(vercelGroupTitle(group), maxCharacters: 28, at: [" ", "-", "_"])
        return Button { open(group.usageURL) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(title).font(.system(size: 11.5, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 6)
                Text(tx("See usage in Vercel", "Ver uso en Vercel")).font(.system(size: 11.5)).foregroundStyle(secondary)
                Image(systemName: "arrow.up.right").font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(muted).frame(width: 9).accessibilityHidden(true)
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .modifier(ProjectsRowHover(tint: ink))
            .background(card, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plainPointer)
        .accessibilityLabel(tx("\(title): see usage in Vercel", "\(title): ver uso en Vercel"))
    }

    func vercelMeterBar(_ meter: VercelBilling.Meter, height: CGFloat) -> some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(ink.opacity(0.13))
                Capsule().fill(meter.level == .normal ? accent : color(.attention))
                    .frame(width: geometry.size.width * meter.fraction)
                if meter.level == .over {
                    // Where the included credit ended along the bar.
                    Rectangle().fill(Color.white.opacity(0.9)).frame(width: 1.5)
                        .offset(x: max(0, geometry.size.width * meter.creditPosition - 1))
                }
            }
        }
        .frame(height: height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tx("Included credit used", "Crédito incluido utilizado"))
        .accessibilityValue(meter.fraction.formatted(.percent.precision(.fractionLength(0))
            .locale(Locale(identifier: tx("en", "es")))))
    }

    @ViewBuilder func vercelMeterCaption(_ meter: VercelBilling.Meter, currency: String, detailed: Bool) -> some View {
        if meter.level == .over {
            let over = vercelMoney(meter.over, currency: currency)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Image(systemName: "exclamationmark.triangle.fill").accessibilityHidden(true)
                Text(detailed ? tx("\(over) over the included credit, billed on demand",
                                   "\(over) por encima del crédito incluido, se cobra según uso")
                              : tx("\(over) over credit", "\(over) sobre el crédito"))
            }
            .foregroundStyle(color(.attention))
        } else {
            let left = vercelMoney(meter.remaining, currency: currency)
            Text(detailed ? tx("\(left) left of the included credit", "Quedan \(left) del crédito incluido")
                          : tx("\(left) left", "Quedan \(left)"))
                .foregroundStyle(meter.level == .high ? color(.attention) : secondary)
        }
    }

    func vercelProjectRow(_ project: VercelCore.Project, group: VercelCore.Group, now: Date) -> some View {
        // List data first; a detail the project screen already read fills in only when the list has no production
        // domain. The list never starts a read.
        let detail = vercel.details[project.id]?.data
        let primary = (VercelCore.primaryDomain(VercelCore.projectDomainEntries(list: project, detail: nil),
                                                project: project.name, productionBranch: project.productionBranch,
                                                environments: project.customEnvironments)
            ?? (detail?.domainError == nil ? detail.flatMap {
                VercelCore.primaryDomain($0.domains, project: project.name, productionBranch: project.productionBranch,
                                         environments: $0.environments ?? project.customEnvironments)
            } : nil))?.name
        let framework = VercelCore.frameworkName(project.framework)
        let status = VercelCore.rowStatus(project)
        // Very long names are cut at a hyphen or space, so two lines never end mid-word.
        let name = VercelCore.clip(project.name, maxCharacters: 34, at: ["-", "_", " ", "."])
        let summary = [project.name, primary ?? framework, vercelStatusSummary(status, now: now)].compactMap { $0 }
            .joined(separator: ", ")
        return Button { openVercelRoute(.project(id: project.id)) } label: {
            HStack(spacing: 8) {
                projectMark(project)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.system(size: 12.5, weight: .semibold)).lineLimit(2)
                        .help(name == project.name ? "" : project.name)
                    if let primary {
                        // The longest form that fits, shortened by whole labels.
                        ViewThatFits(in: .horizontal) {
                            ForEach([38, 30, 24, 18], id: \.self) { limit in
                                Text(VercelCore.compactDomain(primary, maxCharacters: limit)).lineLimit(1)
                            }
                        }
                        .font(.system(size: 10.5)).foregroundStyle(muted).help(primary)
                    } else if let framework {
                        Text(framework).font(.system(size: 10.5)).foregroundStyle(muted).lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                vercelRowStatus(status, now: now)
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .semibold)).foregroundStyle(muted).frame(width: 9)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 7).padding(.vertical, 5)
            .frame(minHeight: 44)
            .modifier(ProjectsRowHover(tint: ink))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plainPointer)
        .id("vercel|\(project.id)")
        .accessibilityLabel(summary)
        .accessibilityHint(tx("Shows the project", "Muestra el proyecto"))
    }

    func vercelStatusSummary(_ status: VercelCore.RowStatus, now: Date) -> String {
        let age = status.date.map { self.age($0, now: now) }
        switch status.kind {
        case .production:
            return [tx("Production", "Producción"), status.state.map { vercelState($0).word }, age].compactMap { $0 }.joined(separator: ", ")
        case .preview:
            return [tx("Preview", "Vista previa"), status.state.map { vercelState($0).word }, age].compactMap { $0 }.joined(separator: ", ")
        case .none:
            return tx("No deployments", "Sin despliegues")
        }
    }

    @ViewBuilder func vercelRowStatus(_ status: VercelCore.RowStatus, now: Date) -> some View {
        let age = status.date.map { self.age($0, now: now) }
        let help: String? = status.state.map { state in
            let kind = status.kind == .production ? tx("Production", "Producción") : tx("Preview", "Vista previa")
            let date = status.date.map {
                $0.formatted(.dateTime.month().day().hour().minute().locale(Locale(identifier: tx("en", "es"))))
            }
            return [kind, vercelState(state).word, date].compactMap { $0 }.joined(separator: " · ")
        }
        HStack(spacing: 4) {
            switch status.kind {
            case .production:
                // The state word lives in the tooltip and the accessibility label; the name needs the room.
                if let state = status.state { vercelStateLabel(state, showWord: false) }
            case .preview:
                if let state = status.state { vercelStateLabel(state, showWord: false) }
                Text(tx("Preview", "Vista previa")).font(.system(size: 10.5)).foregroundStyle(secondary)
            case .none:
                Image(systemName: "circle.dashed").font(.system(size: 10, weight: .semibold))
                Text(tx("No deployments", "Sin despliegues")).font(.system(size: 10.5))
            }
            if let age { Text(age).font(.system(size: 10.5)).monospacedDigit() }
        }
        .foregroundStyle(muted)
        .fixedSize()
        .help(help ?? "")
    }

    // MARK: Usage screen

    func vercelUsageDetail(_ group: VercelCore.Group, now: Date) -> some View {
        let teamID = group.billingTeamID ?? group.id
        let read = vercel.billing[teamID]
        let summary = read?.summary?.current(at: now)
        let context = [vercelGroupTitle(group), group.plan.map(vercelPlan)].compactMap { $0 }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 12) {
            (Text(tx("Usage", "Uso")).font(.system(size: 13, weight: .semibold))
             + Text(" · " + context).font(.system(size: 11)).foregroundStyle(muted))
                .lineLimit(2)
                .accessibilityAddTraits(.isHeader)
            if let summary {
                vercelUsageCard(summary)
                if !summary.services.isEmpty { vercelServices(summary) }
                let through = VercelBilling.formatDay(summary.lastUsageDay, language: tx("en", "es"))
                Text(tx("Data through \(through)", "Datos hasta \(through)")).font(.system(size: 10.5)).foregroundStyle(muted)
            }
            if summary == nil && (read == nil || read?.loading == true) {
                Text(tx("Loading usage…", "Cargando uso…")).font(.system(size: 11)).foregroundStyle(muted)
            } else if let problem = read?.problem ?? (summary == nil ? .noData : nil) {
                vercelWarning(vercelBillingProblem(problem), settings: problem == .unauthorized)
            }
            ProjectsActionLayout {
                link(tx("See usage in Vercel", "Ver uso en Vercel"), group.usageURL, primary: true)
            }
        }
    }

    func vercelUsageCard(_ summary: VercelBilling.Summary) -> some View {
        let language = tx("en", "es")
        let start = VercelBilling.formatDay(summary.cycleStart, language: language)
        let end = VercelBilling.formatDay(summary.cycleEnd.addingTimeInterval(-1), language: language)
        let credit = vercelMoney(VercelBilling.includedCredit, currency: VercelBilling.creditCurrency)
        let meter = summary.meter
        return VStack(alignment: .leading, spacing: 5) {
            Text(tx("Billing cycle · \(start) – \(end)", "Ciclo de facturación · \(start) – \(end)"))
                .font(.system(size: 11)).foregroundStyle(muted)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(vercelMoney(summary.spent, currency: summary.currency))
                    .font(.system(size: 20, weight: .semibold)).monospacedDigit().fixedSize()
                if meter != nil {
                    Text(tx("of \(credit) included credit", "de \(credit) de crédito incluido"))
                        .font(.system(size: 11)).foregroundStyle(secondary)
                }
            }
            Text(tx("Usage cost before credits, calculated by Cala", "Coste de uso antes de créditos, calculado por Cala"))
                .font(.system(size: 10.5)).foregroundStyle(muted)
            if let meter {
                vercelMeterBar(meter, height: 7).padding(.top, 3)
                vercelMeterCaption(meter, currency: summary.currency, detailed: true)
                    .font(.system(size: 11)).monospacedDigit()
            }
            if let credits = summary.appliedCredits {
                let amount = vercelMoney(credits, currency: summary.currency)
                Text(tx("Credits applied · \(amount)", "Créditos aplicados · \(amount)"))
                    .font(.system(size: 11)).monospacedDigit().foregroundStyle(secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(card, in: RoundedRectangle(cornerRadius: 8))
    }

    func vercelServices(_ summary: VercelBilling.Summary) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(tx("Top services by cost", "Servicios con mayor coste"))
                .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(secondary)
                .accessibilityAddTraits(.isHeader).padding(.bottom, 3)
            ForEach(summary.services) { service in
                if service.id != summary.services.first?.id { rule }
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(service.name).font(.system(size: 11.5)).lineLimit(2)
                        if !service.quantities.isEmpty {
                            Text(service.quantities.map(vercelQuantity).joined(separator: " · "))
                                .font(.system(size: 10.5)).foregroundStyle(muted).lineLimit(2)
                        }
                    }
                    Spacer(minLength: 6)
                    Text(vercelMoney(service.cost, currency: summary.currency))
                        .font(.system(size: 11.5)).monospacedDigit().fixedSize()
                }
                .padding(.vertical, 4)
            }
        }
    }

    // MARK: Project screen

    func vercelProjectDetail(_ project: VercelCore.Project, group: VercelCore.Group, username: String?,
                             now: Date) -> some View {
        let read = vercel.details[project.id]
        let entries = VercelCore.projectDomainEntries(list: project, detail: read?.data)
        let groups = VercelCore.domainGroups(entries, environments: read?.data?.environments ?? project.customEnvironments,
                                             project: project.name, productionBranch: project.productionBranch)
        let production = groups.first { $0.environment == .production }?.primary
        return VStack(alignment: .leading, spacing: 12) {
            vercelRateLimit(now: now)
            HStack(alignment: .top, spacing: 8) {
                projectMark(project)
                VStack(alignment: .leading, spacing: 3) {
                    Text(project.name).font(.system(size: 14, weight: .semibold)).lineLimit(2)
                        .accessibilityAddTraits(.isHeader)
                    if let production = project.latestProduction {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            vercelStateLabel(production.state)
                            if let date = production.createdAt {
                                let age = age(date, now: now)
                                // One pattern for every state: "<state> · Production · <age>".
                                Text("· " + tx("Production · \(age)", "Producción · \(age)"))
                                    .font(.system(size: 11)).foregroundStyle(muted)
                            }
                        }
                    } else {
                        Text(tx("No production deploy yet", "Aún no hay despliegue de producción"))
                            .font(.system(size: 11)).foregroundStyle(muted)
                    }
                }
                Spacer(minLength: 0)
            }
            ProjectsActionLayout {
                if let production, let url = VercelCore.webURL(production.name) {
                    link(tx("Visit", "Visitar"), url, primary: true)
                }
                if let dashboard = group.projectURL(project, username: username) {
                    link(tx("Open in Vercel", "Abrir en Vercel"), dashboard, primary: production == nil)
                }
                if let url = project.repoURL { link(tx("Repository", "Repositorio"), url) }
            }
            vercelDomains(project, groups: groups, domainsURL: group.domainsURL(project, username: username),
                          error: read?.data?.domainError)
            vercelFacts(project, now: now)
            vercelDeployments(project, group: group, username: username, read: read, now: now)
        }
        .task(id: project.id) { vercel.loadDetail(project, teamID: group.teamID, plan: group.plan) }
    }

    @ViewBuilder func vercelFacts(_ project: VercelCore.Project, now: Date) -> some View {
        // The header already says when production changed; repeating the same age adds nothing.
        let updated = project.updatedAt.flatMap { date in
            project.latestProduction?.createdAt.map({ age($0, now: now) }) == age(date, now: now) ? nil : date
        }
        if project.productionBranch != nil || updated != nil {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 4) {
                if let branch = project.productionBranch {
                    GridRow {
                        vercelFactLabel(tx("Production branch", "Rama de producción"))
                        Text(VercelCore.clip(branch, maxCharacters: 32, at: ["/", "-", "_"]))
                            .font(.system(size: 10.5, design: .monospaced)).lineLimit(1).help(branch)
                    }
                }
                if let updated {
                    GridRow {
                        vercelFactLabel(tx("Updated", "Actualizado"))
                        Text(age(updated, now: now)).font(.system(size: 11))
                    }
                }
            }
            .foregroundStyle(secondary)
        }
    }

    func vercelFactLabel(_ text: String) -> some View {
        // A fixed minimum keeps the value column in the same place from one project to the next.
        Text(text).font(.system(size: 11)).foregroundStyle(muted).fixedSize()
            .frame(minWidth: 118, alignment: .leading)
    }

    /// Production first, then each named environment and preview branch, each with its primary domain.
    @ViewBuilder func vercelDomains(_ project: VercelCore.Project, groups: [VercelCore.DomainGroup], domainsURL: URL?,
                                    error: ProjectsProblem?) -> some View {
        let open = openDomains.contains(project.id)
        let shown = VercelCore.domainRows(groups, expanded: open)
        let count = shown.hidden
        let toggleDomains = {
            fitAfterInteraction()
            if open { openDomains.remove(project.id) } else { openDomains.insert(project.id) }
        }
        let labels = Dictionary(zip(groups.map(\.environment), VercelCore.groupLabels(groups, branchPrefix: tx("branch ", "rama "))),
                                uniquingKeysWith: { first, _ in first })
        let names = shown.rows.compactMap { $0.line?.name }
        let widths = [46, 38, 32, 26, 20]
        let compact = Dictionary(uniqueKeysWithValues: widths.map { width in
            (width, Dictionary(zip(names, VercelCore.compactDomains(names, maxCharacters: width)),
                               uniquingKeysWith: { first, _ in first }))
        })
        let firstGroup = shown.rows.first?.group.environment
        VStack(alignment: .leading, spacing: 0) {
            Text(tx("Domains", "Dominios"))
                .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(secondary)
                .accessibilityAddTraits(.isHeader).padding(.bottom, 3)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 0) {
                ForEach(shown.rows, id: \.id) { row in
                    // A little more room between environments than between the domains of one.
                    let gap: CGFloat = row.isPrimary && row.group.environment != firstGroup ? 6 : 0
                    GridRow {
                        Group {
                            if row.isPrimary {
                                vercelEnvironmentLabel(row.group, label: labels[row.group.environment] ?? nil)
                                    .help(vercelEnvironmentHelp(row.group)).accessibilityHidden(true)
                            } else {
                                Color.clear.frame(width: 0, height: 0)
                            }
                        }
                        .padding(.top, gap)
                        Group {
                            if let line = row.line {
                                vercelDomainValue(row, line: line, forms: widths.map { compact[$0]?[line.name] ?? line.name })
                            } else if row.more > 0 {
                                vercelMoreDomains(row.more, url: domainsURL)
                            } else {
                                Text(tx("No domain", "Sin dominio")).font(.system(size: 11)).italic().foregroundStyle(muted)
                                    .frame(minHeight: 22)
                                    .accessibilityLabel(vercelEnvironmentSpoken(row.group, label: labels[row.group.environment] ?? nil)
                                                        + ", " + tx("No domain", "Sin dominio"))
                            }
                        }
                        .padding(.top, gap)
                    }
                }
            }
            if shown.expandable {
                let title = open ? tx("Show less", "Mostrar menos")
                    : count == 1 ? tx("1 more domain", "1 dominio más")
                    : count > 1 ? tx("\(count) more domains", "\(count) dominios más") : tx("Show more", "Mostrar más")
                textAction(title, open ? "chevron.up" : "chevron.down", perform: toggleDomains)
                    .accessibilityValue(open ? tx("Expanded", "Desplegado") : tx("Collapsed", "Plegado"))
                    .padding(.leading, -6).padding(.top, 2)
            }
            if let error {
                Text(tx("Domains · \(error.text)", "Dominios · \(error.text)"))
                    .font(.system(size: 11)).foregroundStyle(muted).padding(.top, 2)
            }
        }
        // 16 pt above the section, as above the deployments.
        .padding(.top, 4)
    }

    /// One style for every environment: the same label as the facts below; the domains carry the emphasis.
    /// Uses the whole label column and wraps to two lines before it truncates; the column stays as wide as the facts'.
    func vercelEnvironmentLabel(_ group: VercelCore.DomainGroup, label: String?) -> some View {
        Text(vercelEnvironmentName(group, label: label)).font(.system(size: 11)).foregroundStyle(muted)
            .lineLimit(2).truncationMode(.tail).fixedSize(horizontal: false, vertical: true)
            .frame(width: 118, alignment: .leading)
            .frame(minHeight: 22, alignment: .leading)
    }

    func vercelEnvironmentName(_ group: VercelCore.DomainGroup, label: String?) -> String {
        switch group.environment {
        case .production: return tx("Production", "Producción")
        case .other: return tx("Other", "Otros")
        case .custom, .branch: return label ?? group.name ?? tx("Other", "Otros")
        }
    }

    func vercelEnvironmentHelp(_ group: VercelCore.DomainGroup) -> String {
        switch group.environment {
        case .production:
            return tx("Production", "Producción")
        case .other:
            return tx("Domains of custom environments Cala could not name",
                      "Dominios de entornos personalizados que Cala no pudo nombrar")
        case .custom:
            var parts = [tx("Custom environment", "Entorno personalizado")]
            if let slug = group.name { parts.append(slug) }
            if let pattern = group.branchPattern { parts.append(tx("branch \(pattern)", "rama \(pattern)")) }
            return parts.joined(separator: " · ")
        case .branch(let branch):
            return tx("Preview · branch \(branch)", "Vista previa · rama \(branch)")
        }
    }

    /// What VoiceOver says for the environment of a row.
    func vercelEnvironmentSpoken(_ group: VercelCore.DomainGroup, label: String?) -> String {
        if case .branch(let branch) = group.environment { return tx("Branch \(branch)", "Rama \(branch)") }
        return vercelEnvironmentName(group, label: nil)
    }

    /// "+N in Vercel": the domains an open group leaves out, on the project's Domains page.
    @ViewBuilder func vercelMoreDomains(_ count: Int, url: URL?) -> some View {
        let title = tx("+\(count) in Vercel", "+\(count) en Vercel")
        if let url {
            Button { open(url) } label: {
                HStack(spacing: 4) {
                    Text(title)
                    Image(systemName: "arrow.up.right").font(.system(size: 8, weight: .semibold)).accessibilityHidden(true)
                }
                .font(.system(size: 10.5)).foregroundStyle(accent)
                .frame(minHeight: 22).contentShape(Rectangle())
            }
            .buttonStyle(.plainPointer)
            .accessibilityAddTraits(.isLink)
            .help(tx("Open the project's domains in Vercel", "Abrir los dominios del proyecto en Vercel"))
        } else {
            Text(title).font(.system(size: 10.5)).foregroundStyle(secondary).frame(minHeight: 22)
        }
    }

    /// The full name, and where its www twin or redirect goes.
    func vercelDomainHelp(_ line: VercelCore.DomainLine) -> String {
        if let twin = line.twin {
            return line.name + " · " + (line.twinRedirect ? tx("Redirects to \(twin)", "Redirige a \(twin)")
                                                         : tx("Also answers at \(twin)", "También responde en \(twin)"))
        }
        if line.redirectsAway, let target = line.redirect {
            return line.name + " · " + tx("Redirects to \(target)", "Redirige a \(target)")
        }
        return line.name
    }

    /// A domain that is itself the link; `forms` are its shortened forms, widest first.
    @ViewBuilder func vercelDomainValue(_ row: VercelCore.DomainRow, line: VercelCore.DomainLine, forms: [String]) -> some View {
        let url = VercelCore.webURL(line.name)
        let unverified = line.verified == false
        let spoken = [vercelEnvironmentSpoken(row.group, label: nil), line.name]
            + (unverified ? [tx("Not verified", "Sin verificar")] : [])
        let copy = {
            guard let url else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.absoluteString, forType: .string)
            notice = tx("Copied.", "Copiado.")
            undoID = nil
        }
        // The longest form that fits, shortened by whole words and labels. Underlined while the pointer is on it.
        let text = DomainLinkText(forms: forms, color: row.isPrimary ? Color.primary : secondary, link: url != nil)
        VStack(alignment: .leading, spacing: -2) {
            HStack(spacing: 0) {
                if let url {
                    Button { open(url) } label: { text.frame(minHeight: 22).contentShape(Rectangle()) }
                        .buttonStyle(.plainPointer)
                        .help(vercelDomainHelp(line))
                        .accessibilityLabel(spoken.joined(separator: ", "))
                        .accessibilityAddTraits(.isLink)
                        .accessibilityHint(tx("Opens in the browser", "Se abre en el navegador"))
                        .accessibilityAction(named: tx("Copy URL", "Copiar URL"), copy)
                } else {
                    text.frame(minHeight: 22)
                        .help(vercelDomainHelp(line))
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(spoken.joined(separator: ", "))
                }
                Spacer(minLength: 0)
            }
            if unverified {
                Label(tx("Not verified", "Sin verificar"), systemImage: "exclamationmark.triangle")
                    .font(.system(size: 10.5)).foregroundStyle(color(.attention))
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
        .contextMenu {
            if let url {
                Button(tx("Visit", "Visitar")) { open(url) }
                Button(tx("Copy URL", "Copiar URL"), action: copy)
            }
        }
    }

    @ViewBuilder func vercelDeployments(_ project: VercelCore.Project, group: VercelCore.Group, username: String?,
                                        read: VercelTabStore.DetailRead?, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(tx("Recent deployments", "Despliegues recientes"))
                .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(secondary)
                .accessibilityAddTraits(.isHeader).padding(.bottom, 3)
            if let problem = read?.problem {
                vercelWarning(vercelProblem(problem), settings: problem.isTokenRejection).padding(.vertical, 4)
            }
            if let detail = read?.data {
                let deployments = VercelCore.recentDeployments(detail.deployments)
                if deployments.isEmpty {
                    Text(tx("No recent deployments", "No hay despliegues recientes"))
                        .font(.system(size: 11)).foregroundStyle(muted).padding(.vertical, 4)
                }
                ForEach(Array(deployments.enumerated()), id: \.offset) { index, deployment in
                    if index > 0 { rule }
                    vercelDeploymentRow(deployment, now: now).padding(.vertical, 5)
                }
            } else if read?.loading == true || (read == nil && vercel.rateLimit == nil) {
                Text(tx("Loading deployments…", "Cargando despliegues…"))
                    .font(.system(size: 11)).foregroundStyle(muted).padding(.vertical, 4)
            }
            if let url = group.deploymentsURL(project, username: username) {
                textAction(tx("All deployments in Vercel", "Todos los despliegues en Vercel"), "arrow.up.right") { open(url) }
                    .padding(.leading, -6).padding(.top, 2)
            }
        }
    }

    func vercelDeploymentRow(_ deployment: VercelCore.Deployment, now: Date) -> some View {
        let message = deployment.message?.split(whereSeparator: \.isNewline).first.map(String.init)
        var parts: [Text] = []
        if let branch = deployment.branch {
            parts.append(Text(VercelCore.clip(branch, maxCharacters: 28, at: ["/", "-", "_"]))
                .font(.system(size: 10.5, design: .monospaced)).foregroundStyle(muted))
        }
        if let sha = deployment.shortSHA {
            parts.append(Text((parts.isEmpty ? "" : " · ") + sha).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(muted))
        }
        if let message {
            // Two lines hold about 110 characters; the monospaced branch and SHA take a wider share.
            let used = (deployment.branch.map { min($0.count, 28) } ?? 0) + (deployment.shortSHA == nil ? 0 : 10)
            let budget = max(40, 100 - used * 6 / 5)
            parts.append(Text((parts.isEmpty ? "" : "  ") + VercelCore.clip(message, maxCharacters: budget, at: [" "]))
                .font(.system(size: 11)).foregroundStyle(Color.primary))
        }
        let line = parts.dropFirst().reduce(parts.first ?? Text("")) { $0 + $1 }
        let openTitle = tx("Open in Vercel", "Abrir en Vercel")
        return VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .center, spacing: 5) {
                vercelStateLabel(deployment.state)
                if deployment.isProduction {
                    Text(tx("Production", "Producción")).font(.system(size: 10.5)).foregroundStyle(secondary)
                }
                Spacer(minLength: 6)
                if let date = deployment.createdAt {
                    Text(age(date, now: now)).font(.system(size: 10.5)).monospacedDigit().foregroundStyle(muted).fixedSize()
                }
                if let url = deployment.openURL {
                    vercelIconLink("arrow.up.right", title: openTitle, url: url, height: 16)
                }
            }
            if !parts.isEmpty {
                line.lineLimit(2).fixedSize(horizontal: false, vertical: true).help(deployment.message ?? "")
            }
        }
        .contentShape(Rectangle())
        .contextMenu {
            if let url = deployment.inspectorURL {
                Button(openTitle) { open(url) }
            }
            if let url = deployment.url {
                Button(tx("Visit deployment", "Visitar despliegue")) { open(url) }
                Button(tx("Copy URL", "Copiar URL")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.absoluteString, forType: .string)
                    notice = tx("Copied.", "Copiado.")
                    undoID = nil
                }
            }
        }
    }

    /// A 22 pt icon button that opens a link and closes the panel.
    func vercelIconLink(_ symbol: String, title label: String, url: URL, height: CGFloat = 22) -> some View {
        Button { open(url) } label: {
            Image(systemName: symbol).font(.system(size: 10, weight: .semibold))
                .frame(width: 22, height: height).contentShape(Rectangle())
        }
        .buttonStyle(.plainPointer).foregroundStyle(secondary)
        .help(label).accessibilityLabel(label)
    }

    // MARK: Shared

    func vercelMoney(_ amount: Decimal, currency: String) -> String {
        amount.formatted(.currency(code: currency).locale(Locale(identifier: tx("en_US", "es_PE"))))
    }

    func vercelQuantity(_ quantity: VercelBilling.Quantity) -> String {
        let unit: String
        switch quantity.unit.lowercased().filter({ $0.isLetter }) {
        case "gb", "gigabyte", "gigabytes": unit = tx("GB", "GB")
        case "gbh", "gigabytehour", "gigabytehours": unit = tx("GB·h", "GB·h")
        case "request", "requests": unit = quantity.amount == 1 ? tx("request", "solicitud") : tx("requests", "solicitudes")
        case "hour", "hours", "hr", "hrs", "h": unit = tx("h", "h")
        case "second", "seconds", "s": unit = tx("s", "s")
        case "minute", "minutes", "min": unit = tx("min", "min")
        case "invocation", "invocations":
            unit = quantity.amount == 1 ? tx("invocation", "invocación") : tx("invocations", "invocaciones")
        default: unit = quantity.unit
        }
        let amount = quantity.amount.formatted(.number.precision(.fractionLength(0...2))
            .locale(Locale(identifier: tx("en", "es"))))
        return "\(amount) \(unit)"
    }

    func vercelBillingProblem(_ problem: VercelBilling.Problem) -> String {
        switch problem {
        case .noData: tx("Vercel returned no usage data for this cycle.", "Vercel no devolvió datos de uso de este ciclo.")
        case .malformed: tx("Cala couldn’t read the usage data.", "Cala no pudo leer los datos de uso.")
        case .mixedCurrencies:
            tx("Vercel returned usage charges in several currencies.", "Vercel devolvió cargos de uso en varias monedas.")
        case .unauthorized: tx("Vercel rejected the token.", "Vercel rechazó el token.")
        case .forbidden: tx("Your Vercel role can’t view this team’s usage.", "Tu rol en Vercel no permite consultar el uso de este equipo.")
        case .notFound: tx("Vercel couldn’t find this team’s usage data.", "Vercel no encontró los datos de uso de este equipo.")
        case .unavailable: tx("Vercel doesn’t have the data yet. Try again later.", "Vercel todavía no tiene los datos, prueba más tarde.")
        case .rateLimited: tx("Vercel limited usage requests. Try again later.", "Vercel limitó las consultas de uso. Intenta más tarde.")
        case .request(let error): tx("Vercel usage · \(error.text)", "Uso de Vercel · \(error.text)")
        }
    }

    func vercelGroupTitle(_ group: VercelCore.Group) -> String {
        group.name ?? group.slug ?? group.teamID ?? tx("Personal", "Personal")
    }

    func vercelPlan(_ plan: String) -> String {
        switch plan.lowercased() {
        case "hobby": tx("Hobby", "Hobby")
        case "pro": tx("Pro", "Pro")
        case "enterprise": tx("Enterprise", "Enterprise")
        default: plan
        }
    }

    func vercelProblem(_ problem: ProjectsProblem) -> String {
        switch problem {
        case .invalidToken: tx("The Vercel token is invalid or expired.", "El token de Vercel es inválido o ha caducado.")
        case .accessDenied: tx("Vercel denied access. Check the token’s permissions.",
                               "Vercel denegó el acceso. Comprueba los permisos del token.")
        default: tx("Vercel · \(problem.text)", "Vercel · \(problem.text)")
        }
    }

    func vercelWarning(_ message: String, settings: Bool = true) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.system(size: 11)).foregroundStyle(color(.attention))
                .fixedSize(horizontal: false, vertical: true)
            if settings {
                action(tx("Open Vercel settings", "Abrir configuración de Vercel"), "gearshape", perform: openVercelSettings)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(color(.attention).opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
    }

    func openVercelSettings() {
        NotificationCenter.default.post(name: .flyoutHide, object: nil)
        SettingsWindowController.shared.show(detail: .vercel)
    }

    func vercelSourceState(now: Date) -> ProjectsSourceState {
        if vercel.directoryProblem != nil || vercel.rateLimit != nil { return .partial }
        guard let updated = vercel.updatedAt else { return hasVercelToken ? .loading : .disconnected }
        return now.timeIntervalSince(updated) <= ProjectsCore.freshnessWindow ? .current : .stale
    }
}

/// Reserve the header and footer (including any notice) before proposing a height to the scroll view.
private struct ProjectsPaneLayout: Layout {
    let maxHeight: CGFloat
    let contentHeight: CGFloat
    private let spacing: CGFloat = 10

    private func sizes(width: CGFloat?, subviews: Subviews) -> [CGSize] {
        let proposal = ProposedViewSize(width: width, height: nil)
        let header = subviews[0].sizeThatFits(proposal)
        let footer = subviews[2].sizeThatFits(proposal)
        let room = max(0, maxHeight - header.height - footer.height - 2 * spacing)
        let scrollHeight = min(max(1, contentHeight), room)
        return [header, subviews[1].sizeThatFits(ProposedViewSize(width: width, height: scrollHeight)), footer]
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = sizes(width: proposal.width, subviews: subviews)
        return CGSize(width: sizes.map(\.width).max() ?? 0, height: sizes.reduce(2 * spacing) { $0 + $1.height })
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for (subview, size) in zip(subviews, sizes(width: bounds.width, subviews: subviews)) {
            subview.place(at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading, proposal: ProposedViewSize(size))
            y += size.height + spacing
        }
    }
}

private struct ProjectsReviewChecks<Content: View>: View {
    let pr: ProjectPullRequest
    @ViewBuilder let content: ([ProjectCheckDetail]) -> Content
    @State private var extra: [ProjectCheckDetail] = []
    @State private var unavailable = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            content(pr.failedChecks + extra)
            if unavailable {
                Text(tx("Some checks could not be loaded.", "No se pudieron cargar todos los checks."))
                    .font(.system(size: 11)).flyoutSecondary()
            }
        }
        .task(id: pr.checkPage) {
            guard pr.checkPage != nil else { return }
            do { extra = try await ProjectsService.shared.moreReviewChecks(pr) }
            catch { if !Task.isCancelled { unavailable = true } }
        }
    }
}

private struct ProjectsRowHover: ViewModifier {
    let tint: Color
    @State private var hovered = false

    func body(content: Content) -> some View {
        content.background(tint.opacity(hovered ? 0.065 : 0), in: RoundedRectangle(cornerRadius: 7))
            .onHover { hovered = $0 }
    }
}

private struct ProjectsActionLayout: Layout {
    private let spacing: CGFloat = 5

    private func layout(_ subviews: Subviews, width: CGFloat) -> (height: CGFloat, items: [(CGPoint, CGSize)]) {
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var items: [(CGPoint, CGSize)] = []
        for view in subviews {
            let ideal = view.sizeThatFits(.unspecified)
            let size = CGSize(width: min(width, ideal.width), height: ideal.height)
            if x > 0 && x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            items.append((CGPoint(x: x, y: y), size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return (y + rowHeight, items)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? subviews.reduce(CGFloat.zero) { $0 + $1.sizeThatFits(.unspecified).width + spacing }
        return CGSize(width: width, height: layout(subviews, width: width).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, item) in zip(subviews, layout(subviews, width: bounds.width).items) {
            view.place(at: CGPoint(x: bounds.minX + item.0.x, y: bounds.minY + item.0.y),
                       anchor: .topLeading, proposal: ProposedViewSize(item.1))
        }
    }
}
