import AppKit
import SwiftUI

private struct ProjectsFixtureSourceKey: EnvironmentKey {
    static let defaultValue: ProjectsSnapshots.Source? = nil
}

extension EnvironmentValues {
    var projectsFixtureSource: ProjectsSnapshots.Source? {
        get { self[ProjectsFixtureSourceKey.self] }
        set { self[ProjectsFixtureSourceKey.self] = newValue }
    }
}

@MainActor
enum ProjectsSnapshots {
    // Only used by main's baseline view, which includes the retained height in fittingSize.
    static var naturalHeight: CGFloat = 0
    static var tabActions: [String: () -> Void] = [:]
    static var rowActions: [String: () -> Void] = [:]

    struct Source: Equatable {
        let model: ObjectIdentifier
        let token: Int
    }

    static var activeSource: Source?

    struct Rows: Equatable {
        let tab: String
        let repos: Int
        let height: CGFloat?
    }

    struct Layout: Equatable {
        let rows: Rows
        let footer: CGRect
    }

    static var measuredRows: Rows?
    static var appliedLayout: Layout?

    private enum Tab: String {
        case activity = "Actividad", repos = "Repos", vercel = "Vercel"
        var title: String { self == .activity ? tx("Activity", "Actividad") : rawValue }
    }
    private enum Resize { case opening, settle, hold }

    private struct Sample {
        let frame: NSRect
        let contentHeight: CGFloat
    }

    private struct SnapshotError: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    static func run(output: URL) throws {
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        #if !PROJECTS_BEFORE
        // Before anything can touch the icon store: it must never see the real Caches folder.
        guard let support = ProcessInfo.processInfo.environment["CALA_PROJECTS_CHECK_SUPPORT"] else {
            throw SnapshotError("Missing CALA_PROJECTS_CHECK_SUPPORT")
        }
        ProjectIconStore.directoryOverride = URL(fileURLWithPath: support, isDirectory: true).appendingPathComponent("ProjectIcons")
        #endif
        appLanguageOverride = "es"
        MenuTracking.install()
        let model = TaskbarModel(store: .shared, run: ModuleCancellation())
        let now = Date()
        let full = fixture(now: now)
        var reduced = full
        reduced.projects = Array(full.projects.prefix(4))
        #if !PROJECTS_BEFORE
        try publishIconFixture(now: now)
        #endif
        ProjectsService.shared.publishFixture(full, now: now)
        let flyout = FlyoutController(model: model) { _, _, _ in }
        defer { flyout.stop() }
        open(flyout, barTop: 74, room: 776, budget: 700)

        let initial = try capture("01-actividad-inicial", flyout, output, tab: .activity, repos: 11, resize: .opening)
        clickTab(.repos, in: flyout)
        let repos = try capture("02-repos-11", flyout, output, tab: .repos, repos: 11)
        precondition(repos.contentHeight > initial.contentHeight + 1, "Repos must be taller than Activity")
        #if PROJECTS_BEFORE
        let legacyHeight: CGFloat? = repos.frame.height
        #else
        let legacyHeight: CGFloat? = nil
        #endif
        clickTab(.activity, in: flyout)
        let activity = try capture("03-actividad-final", flyout, output, tab: .activity, repos: 11, retained: legacyHeight)
        precondition(close(activity.contentHeight, initial.contentHeight), "The final tab must be Activity again")
        #if PROJECTS_BEFORE
        precondition(activity.frame.height > initial.frame.height + 1, "Main must reproduce the retained-height bug")
        #endif

        clickTab(.repos, in: flyout)
        try waitForLayout("repos antes del refresco", flyout, tab: .repos, repos: 11)
        expireInteraction()
        ProjectsService.shared.publishFixture(reduced, now: now)
        let passive = try capture("04-refresco-pasivo-4", flyout, output, tab: .repos, repos: 4, retained: repos.frame.height)
        precondition(passive.contentHeight < repos.contentHeight - 1, "The refresh must remove seven rows")

        sendKey(in: flyout)
        let action = try capture("05-accion-usuario", flyout, output, tab: .repos, repos: 4, retained: legacyHeight)
        #if !PROJECTS_BEFORE
        precondition(action.frame.height < passive.frame.height - 1, "An event sent to the panel must recover the unused height")
        #endif
        for step in [repos, activity, passive, action] {
            precondition(step.frame.origin == initial.frame.origin, "The bottom edge must stay anchored vertically and horizontally")
        }

        flyout.hide()
        ProjectsService.shared.publishFixture(full, now: now)
        let low = FlyoutController(model: model) { _, _, _ in }
        defer { low.stop() }
        let room: CGFloat = 350
        open(low, barTop: 74, room: room, budget: 300)
        try waitForLayout("apertura baja", low, tab: .activity, repos: 11, resize: .opening)
        clickTab(.repos, in: low)
        let compact = try capture("06-repos-pantalla-baja", low, output, tab: .repos, repos: 11)
        precondition(compact.frame.height <= room && compact.frame.height < repos.frame.height - 1,
                     "The short display must constrain the window")
        precondition(compact.frame.origin == initial.frame.origin, "The short display must use the same bottom anchor")
        guard let scroll = scrollViews(in: low.projectsHost).first(where: {
            ($0.documentView?.bounds.height ?? 0) - $0.contentView.bounds.height > 1
        }), let document = scroll.documentView else { preconditionFailure("Repos must scroll on a short display") }
        let clip = scroll.contentView
        let start = clip.bounds.origin
        clip.scroll(to: CGPoint(x: start.x, y: start.y + document.bounds.height - clip.bounds.height))
        scroll.reflectScrolledClipView(clip)
        precondition(clip.bounds.origin != start, "Scrolling must reach the hidden rows")
        _ = try capture("07-repos-pantalla-baja-scroll", low, output, tab: .repos, repos: 11)
        print("PASS scrollTravel=\(Int(abs(clip.bounds.origin.y - start.y)))")
        low.hide()

        #if !PROJECTS_BEFORE
        open(flyout, barTop: 74, room: 776, budget: 700)
        try waitForLayout("reapertura", flyout, tab: .activity, repos: 11, resize: .opening)
        clickTab(.repos, in: flyout)
        try waitForLayout("repos antes del selector directo", flyout, tab: .repos, repos: 11)
        expireInteraction()
        guard let selectActivity = tabActions[Tab.activity.rawValue] else { preconditionFailure("Missing Activity selector action") }
        selectActivity()
        let explicit = try capture("08-actividad-selector", flyout, output, tab: .activity, repos: 11)
        precondition(close(explicit.frame.height, initial.frame.height), "The selector action alone must allow a shrink")
        precondition(explicit.frame.origin == initial.frame.origin, "The selector must preserve the origin")
        try checkMenus(flyout, initial: initial, repos: repos, reduced: reduced, now: now, output: output)
        flyout.hide()
        #endif

        // visibleHeight = (barTop + room + 14) = 744, with visibleFrame.minY = 0.
        ProjectsService.shared.publishFixture(full, now: now)
        let standard = FlyoutController(model: model) { _, _, _ in }
        defer { standard.stop() }
        open(standard, barTop: 64, room: 666, budget: 654)
        try waitForLayout("apertura 744", standard, tab: .activity, repos: 11, resize: .opening)
        clickTab(.repos, in: standard)
        let standardRepos = try capture("12-repos-pantalla-744", standard, output, tab: .repos, repos: 11)
        guard let footer = appliedLayout?.footer, !footer.isNull else { preconditionFailure("Missing Projects footer") }
        #if PROJECTS_BEFORE
        precondition(standardRepos.frame.height > 666 && footer.maxY > 666,
                     "Main must reproduce overflow past the available height")
        #else
        precondition(standardRepos.frame.height <= 666 && footer.minY > 0 && footer.maxY <= standardRepos.frame.height - 17,
                     "The full footer must fit inside the capped panel, with its bottom inset")
        #endif
        print("footerMaxY=\(footer.maxY) availableHeight=666")

        #if !PROJECTS_BEFORE
        expectNewLayout(in: standard)
        standard.fm.fromMore = true
        standard.fm.token += 1
        try waitForLayout("apertura desde Más", standard, tab: .activity, repos: 11, resize: .opening)
        clickTab(.repos, in: standard)
        let more = try capture("13-repos-desde-mas-744", standard, output, tab: .repos, repos: 11)
        guard let moreFooter = appliedLayout?.footer else { preconditionFailure("Missing Projects footer from More") }
        precondition(more.frame.height <= 666 && moreFooter.maxY <= more.frame.height - 17,
                     "The footer must fit when the More row is visible")
        print("footerMaxYFromMore=\(moreFooter.maxY) availableHeight=666")
        standard.hide()
        try captureVercel(model: model, now: now, output: output)
        try captureNeon(model: model, now: now, output: output)
        #endif
    }

    #if !PROJECTS_BEFORE
    private static func captureNeon(model: TaskbarModel, now: Date, output: URL) throws {
        let neon = NeonQuotaStore.shared
        let config = ConfigStore.shared
        let readAt = now.addingTimeInterval(-12 * 60)
        let end = now.addingTimeInterval(20 * 86_400)
        func project(_ name: String, transfer: Double?, compute: Double? = 149_400, plan: NeonQuota.Plan = .free,
                     cycleStart: Date? = nil, cycleEnd: Date? = nil, lastRead: Date? = nil,
                     organization: String = "Fake Studio") -> NeonQuota.Project {
            .init(id: "fixture-" + name, name: name, orgID: organization == "Fake Studio" ? "studio" : "labs",
                  orgName: organization, plan: plan, transferBytes: transfer, computeSeconds: compute,
                  cycle: .init(start: cycleStart, end: cycleEnd ?? end), readAt: lastRead ?? readAt)
        }
        func snapshot(_ projects: [NeonQuota.Project], unreadProjects: Int = 0,
                      unreadOrgs: Int = 0) -> NeonQuota.Snapshot {
            .init(projects: projects, orgCount: Set(projects.map(\.orgID)).count, unreadProjects: unreadProjects,
                  unreadOrgs: unreadOrgs, readAt: projects.compactMap(\.readAt).max() ?? readAt)
        }
        let healthy = project("fake-blog", transfer: 120_000_000, organization: "Fake Labs")
        let warning = project("fake-shop", transfer: 3_900_000_000)
        let critical = project("fake-api", transfer: 4_600_000_000)
        let limit = project("fake-warehouse", transfer: 4_100_000_000, compute: 360_000)
        let mixed = snapshot([healthy, warning, limit])
        let stale = project("fake-shop", transfer: 3_900_000_000, lastRead: now.addingTimeInterval(-4 * 3_600))
        var failed = project("fake-shop", transfer: 3_900_000_000, lastRead: now.addingTimeInterval(-60 * 60))
        failed.lastReadFailed = true
        var unread = project("fake-importer", transfer: nil, compute: nil)
        unread.readAt = nil
        unread.cycle = nil
        var long = warning
        long.name = "fake-project-for-an-extraordinarily-long-import-and-reconciliation-pipeline-"
            + "with-one-unbrokensegmentthatdoesnotfitinthewidthoftheneonwindowevenwithoutspaces"
        var unknown = project("fake-analytics", transfer: 1_500_000_000, compute: nil, plan: .unknown)
        unknown.cycle = nil
        let fixtures: [(String, NeonQuota.Snapshot?, NeonProblem?)] = [
            ("mixed", mixed, nil),
            ("healthy", snapshot([healthy]), nil),
            ("warning", snapshot([warning]), nil),
            ("critical", snapshot([critical]), nil),
            ("limit", snapshot([limit]), nil),
            ("pace", snapshot([project("fake-queue", transfer: 1_500_000_000, compute: 50_000,
                                       cycleStart: readAt.addingTimeInterval(-3 * 86_400))]), nil),
            ("stale-error", snapshot([stale]), .offline),
            ("cycle-ended", snapshot([project("fake-archive", transfer: 4_800_000_000, cycleEnd: now)]), nil),
            ("paid", snapshot([project("fake-index", transfer: 12_400_000_000, plan: .other)]), nil),
            ("unknown-plan", snapshot([unknown]), nil),
            ("partial", snapshot([healthy, unread], unreadProjects: 1, unreadOrgs: 1), nil),
            ("last-read-failed", snapshot([healthy, failed], unreadProjects: 1), nil),
            ("session-expired", snapshot([warning]), .signedOut),
            ("error", nil, .signedOut),
            ("empty", snapshot([]), nil),
            ("loading", nil, nil),
            ("long-name", snapshot([long]), nil)
        ]
        let flyout = FlyoutController(model: model) { _, _, _ in }
        defer { flyout.stop() }
        for variant in ProjectsSettingsSnapshots.NeonVariant.all {
            let directory = try variant.directory(in: output)
            appLanguageOverride = variant.language
            config.config.theme = variant.dark ? "system" : "snow"
            for (name, value, problem) in fixtures {
                neon.publishFixture(value, now: now, problem: problem, refreshing: name == "loading")
                flyout.openProjectsFixture(barTop: 74, room: 1_012, budget: 912, appearance: variant.appearance, kind: trayNeon)
                try captureNeonPanel("panel-" + name, flyout, output: directory, room: 1_012, scrollable: false)
                flyout.hide()
            }
            neon.publishFixture(mixed, now: now)
            flyout.openProjectsFixture(barTop: 74, room: 300, budget: 300, appearance: variant.appearance, kind: trayNeon)
            try captureNeonPanel("panel-scroll", flyout, output: directory, room: 300, scrollable: true)
            flyout.hide()

            ProjectsService.shared.publishFixture(fixture(now: now), now: now)
            neon.publishFixture(nil, now: now, connected: false)
            precondition(!model.trayAvailable(trayNeon), "Disconnected Neon must be absent from the bar")
            config.config.trayLayout[trayNeon] = TrayPlace.more.rawValue
            precondition(!model.availableMoreItems(in: config.config).contains(trayNeon), "Disconnected Neon must be absent from More")
            neon.publishFixture(snapshot([warning]), now: now)
            precondition(model.availableMoreItems(in: config.config).contains(trayNeon), "Connected Neon must appear in More")
            let layout = config.config.trayLayout
            let moreIDs = [trayBT, trayProjects, trayNeon, trayDownloads]
            config.config.trayLayout = Dictionary(uniqueKeysWithValues: TrayItems.all.map {
                ($0.id, moreIDs.contains($0.id) ? TrayPlace.more.rawValue : TrayPlace.hidden.rawValue)
            })
            precondition(Set(model.availableMoreItems(in: config.config)) == Set(moreIDs))
            let more = MailOverflowPane(fm: FlyoutModel(), model: model)
                .padding(18).fixedSize(horizontal: true, vertical: false).themedPanel()
            _ = try ProjectsSettingsSnapshots.captureView(more, name: "more", output: directory, appearance: variant.appearance)
            config.config.trayLayout = layout
            config.config.trayLayout[trayNeon] = TrayPlace.hidden.rawValue
            precondition(!model.availableMoreItems(in: config.config).contains(trayNeon), "Hidden Neon must leave More")
            config.config.trayLayout[trayNeon] = TrayPlace.bar.rawValue
            precondition(model.trayAvailable(trayNeon) && config.config.barTrayIDs.contains(trayNeon))

            let columns: [(String, NeonQuota.Project, Int?)] = [
                ("normal", healthy, nil), ("75", warning, 22), ("90", critical, 8),
                ("limit", limit, 0), ("stale", stale, 22)
            ]
            var normalWidth: CGFloat?
            for (name, project, percent) in columns {
                neon.publishFixture(snapshot([project]), now: now)
                precondition(neon.bar?.leftPercent == percent, "Unexpected tray percentage for \(name)")
                if name == "stale" { precondition(neon.bar?.stale == true) }
                let title = trayItemTitle(trayNeon, currentWeather: nil, weatherUnit: .celsius)
                if name == "normal" { precondition(title == "Neon") }
                if name == "75" {
                    precondition(title == tx("Neon: fake-shop, 22% of transfer left",
                                             "Neon: fake-shop, queda 22% de transferencia"))
                }
                let bar = HStack(spacing: 0) {
                    TrayView(model: model).item(trayProjects)
                    TrayView(model: model).item(trayNeon)
                }
                .frame(height: config.barHeight)
                .background(FlyoutStyle.surface(dark: variant.dark))
                let size = try ProjectsSettingsSnapshots.captureView(bar, name: "bar-" + name, output: directory,
                                                                    appearance: variant.appearance)
                if let normalWidth { precondition(close(size.width, normalWidth), "Neon's bar width must stay stable") }
                if name == "normal" { normalWidth = size.width }
                if name == "75" {
                    let renderer = ImageRenderer(content: bar.fixedSize()
                        .frame(width: size.width, height: size.height)
                        .environment(\.colorScheme, variant.dark ? .dark : .light))
                    renderer.scale = 2
                    guard let image = renderer.cgImage,
                          let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                        throw SnapshotError("Could not render the Neon bar at 2×")
                    }
                    guard image.width == Int(size.width * 2), image.height == Int(size.height * 2) else {
                        throw SnapshotError("2× bar size \(image.width)×\(image.height) does not match 1× bar size \(size)")
                    }
                    try data.write(to: directory.appendingPathComponent("bar-75-2x.png"))
                }
                if name == "stale" {
                    precondition(title == tx("Neon: fake-shop, 22% of transfer left · Stale data",
                                             "Neon: fake-shop, queda 22% de transferencia · Datos vencidos"))
                }
            }
        }
    }

    private static func captureNeonPanel(_ name: String, _ flyout: FlyoutController, output: URL, room: CGFloat,
                                         scrollable: Bool) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        repeat {
            flyout.projectsHost.layoutSubtreeIfNeeded()
            if flyout.projectsIsAnimating { flyout.advanceFixtureAnimation(by: 1) }
            let frame = flyout.panel.frame
            if flyout.projectsOpeningFinished && !flyout.projectsRefitQueued && !flyout.projectsIsAnimating,
               close(frame.height, flyout.projectsNaturalHeight),
               let scroll = scrollViews(in: flyout.projectsHost).first, let document = scroll.documentView {
                precondition(close(frame.width, 380) && frame.height <= room, "\(name): panel must fit")
                let hasOverflow = document.bounds.height > scroll.contentView.bounds.height + 1
                precondition(hasOverflow == scrollable, "\(name): unexpected scroll height")
                try write(name, flyout: flyout, output: output)
                printSample(name, Sample(frame: frame, contentHeight: flyout.projectsNaturalHeight))
                return
            }
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw SnapshotError("\(name): Neon panel did not finish measuring")
    }

    private static func captureVercel(model: TaskbarModel, now: Date, output: URL) throws {
        let decoder = JSONDecoder()
        func ms(_ minutes: Double) -> Int64 { Int64(now.addingTimeInterval(-minutes * 60).timeIntervalSince1970 * 1_000) }
        let (projects, directory) = try vercelDirectoryFixture(now: now)
        let account = directory.account
        let groups = directory.groups
        let deployments = try decoder.decode(VercelCore.Page<VercelCore.Deployment>.self, from: Data("""
        {"deployments":[
            {"uid":"pre","readyState":"ERROR","created":\(ms(2)),"url":"cala-web-k2j3.vercel.app",
             "inspectorUrl":"https://vercel.com/equipo-cala/cala-web/k2j3",
             "meta":{"githubCommitRef":"feature/nuevo-panel-de-facturacion-con-graficos-mensuales","githubCommitSha":"9f8e7d6c5b",
                     "githubCommitMessage":"Rediseñar el panel de facturación con gráficos mensuales, filtros por proyecto y exportación a CSV para el equipo de finanzas\\n\\nDetalles"}},
            {"uid":"live","readyState":"READY","target":"production","created":\(ms(6)),"url":"cala-web-a1b2.vercel.app",
             "inspectorUrl":"https://vercel.com/equipo-cala/cala-web/a1b2",
             "gitSource":{"ref":"main","sha":"ab123cd45"},"meta":{"githubCommitMessage":"Actualizar el catálogo de precios"}},
            {"uid":"fix","readyState":"READY","created":\(ms(130)),"url":"cala-web-c3d4.vercel.app",
             "meta":{"githubCommitRef":"fix/login","githubCommitSha":"123456789","githubCommitMessage":"Corregir el inicio de sesión"}},
            {"uid":"old","readyState":"CANCELED","created":\(ms(300)),"url":"cala-web-e5f6.vercel.app",
             "meta":{"githubCommitRef":"mejoras","githubCommitSha":"5566778899"}},
            {"uid":"prev","readyState":"READY","target":"production","created":\(ms(26 * 60)),"url":"cala-web-g7h8.vercel.app",
             "meta":{"githubCommitRef":"main","githubCommitSha":"aa11bb22cc","githubCommitMessage":"Publicar la versión 2.4"}},
            {"uid":"sixth","readyState":"QUEUED","created":\(ms(27 * 60)),"url":"cala-web-i9j0.vercel.app"}
        ]}
        """.utf8)).items
        precondition(deployments.count == 6, "The cala-web fixture has six deployments")
        let calaUsage = try vercelBillingFixture(now: now, charges: [
            ("Fast Data Transfer", "11.63", "465.5", "GB"), ("Edge Requests", "5.18", "25330000", "requests"),
            ("Fluid Active CPU", "3.36", "37.3", "hours"), ("Image Optimization", "2.34", "12000", "requests"),
            ("Function Invocations", "1.19", "180000", "invocations")
        ])
        let labUsage = try vercelBillingFixture(now: now, charges: [
            ("Fast Data Transfer", "2.10", "84", "GB"), ("Edge Requests", "1.46", "7140000", "requests")
        ])
        precondition(calaUsage.spent == Decimal(string: "23.70") && labUsage.spent == Decimal(string: "3.56"),
                     "The usage fixtures must spend $23.70 and $3.56")
        var details: [String: VercelTabStore.DetailRead] = [:]
        for project in projects { details[project.id] = .init(data: .init(deployments: []), attemptedAt: now) }
        let calaDomains = try decoder.decode(VercelCore.Page<VercelCore.Domain>.self, from: Data("""
        {"domains":[
            {"name":"cala.example.com","redirect":"www.cala.example.com","verified":true},
            {"name":"www.cala.example.com","verified":true},
            {"name":"estado.cala.example.com","verified":true},
            {"name":"cala-web.vercel.app","verified":true},
            {"name":"staging.cala.example.com","customEnvironmentId":"env_staging","verified":true},
            {"name":"dev.cala.example.com","gitBranch":"dev","verified":true}
        ]}
        """.utf8)).items.map(\.entry)
        details["prj_cala"] = .init(data: .init(deployments: deployments, domains: calaDomains), attemptedAt: now)
        details["prj_api"] = .init(data: nil, loading: true, attemptedAt: now)
        let billing: [String: VercelTabStore.BillingRead] = [
            "team_cala": .init(summary: calaUsage, attemptedAt: now),
            "team_lab": .init(summary: labUsage, attemptedAt: now)
        ]
        precondition(Set(groups.compactMap(\.billingTeamID)) == Set(billing.keys), "Every Pro team needs a billing read")
        let store = ProjectsService.shared.vercelTab
        ProjectsService.shared.publishVercelTokenFixture()
        store.publishFixture(directory, details: details, billing: billing, now: now)

        let flyout = FlyoutController(model: model) { _, _, _ in }
        defer { flyout.stop() }
        open(flyout, barTop: 74, room: 776, budget: 700)
        try waitForLayout("apertura Vercel", flyout, tab: .activity, repos: 11, resize: .opening)
        guard let selectVercel = tabActions[Tab.vercel.rawValue] else { throw SnapshotError("Missing Vercel selector") }
        selectVercel()
        var frames: [NSRect] = []
        func vercelCapture(_ step: String) throws {
            let sample = try capture(step, flyout, output, tab: .vercel, repos: 11)
            precondition(store.fixtureIdle, "\(step): the Vercel tab started a read")
            frames.append(sample.frame)
        }
        func navigate(_ route: VercelCore.Route?, _ step: String) throws {
            let before = appliedLayout?.rows.height
            flyout.fm.vercelRoute = route
            sendKey(in: flyout)
            try waitForChange(step, from: before)
            precondition(flyout.fm.vercelRoute == route, "\(step): the pane must keep a visible route")
            try vercelCapture(step)
        }
        try vercelCapture("14-vercel-lista")
        // The fixture's "snow" theme is always light; the System theme follows the panel's appearance.
        func appearance(_ name: NSAppearance.Name) {
            ConfigStore.shared.config.theme = name == .darkAqua ? "system" : "snow"
            flyout.panel.appearance = NSAppearance(named: name)
            let settle = ProcessInfo.processInfo.systemUptime + 0.3
            while ProcessInfo.processInfo.systemUptime < settle { RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01)) }
        }
        appearance(.darkAqua)
        try vercelCapture("14b-vercel-lista-oscuro")
        appearance(.aqua)
        try navigate(.usage(teamID: "team_cala"), "15-vercel-uso")
        try navigate(.project(id: "prj_cala"), "16-vercel-proyecto")
        guard let toggleDomains = rowActions["domains|prj_cala"] else { throw SnapshotError("Missing Vercel domains action") }
        let collapsed = appliedLayout?.rows.height
        toggleDomains()
        try waitForChange("16b-vercel-proyecto-dominios", from: collapsed)
        try vercelCapture("16b-vercel-proyecto-dominios")
        // The deployments section on its own: a project whose deployment list came back empty.
        try navigate(.project(id: "prj_lab"), "16c-vercel-proyecto-despliegues")
        try navigate(.project(id: "prj_api"), "17-vercel-proyecto-cargando")
        try navigate(.project(id: "prj_cala"), "17b-vercel-proyecto-otra-vez")

        // Esc goes back first, and only the second Esc closes the panel.
        let before = appliedLayout?.rows.height
        sendEscape(in: flyout)
        precondition(flyout.fm.vercelRoute == nil && flyout.panel.isVisible, "The first Esc must go back to the list")
        try waitForChange("18-vercel-volver", from: before)
        try vercelCapture("18-vercel-volver")
        for frame in frames {
            precondition(frame.width == frames[0].width && frame.origin == frames[0].origin,
                         "Every Vercel screen must keep the panel width and position (\(frame) vs \(frames[0]))")
        }
        precondition(frames[0].width == 380,
                     "The Vercel panel must stay 380 pt wide (\(frames[0].width))")
        sendEscape(in: flyout)
        precondition(!flyout.panel.isVisible, "The second Esc must close the panel")
        print("PASS vercelWidth=\(frames[0].width) vercelOrigin=\(frames[0].origin)")

        // More → Projects → Vercel → detail → More → Projects: the token bump clears the route, so Esc closes.
        open(flyout, barTop: 74, room: 776, budget: 700)
        try waitForLayout("reapertura Vercel", flyout, tab: .activity, repos: 11, resize: .opening)
        guard let selectAgain = tabActions[Tab.vercel.rawValue] else { throw SnapshotError("Missing Vercel selector") }
        selectAgain()
        try waitForLayout("lista antes de Más", flyout, tab: .vercel, repos: 11)
        try navigate(.project(id: "prj_cala"), "18b-vercel-antes-de-mas")
        expectNewLayout(in: flyout)
        flyout.fm.fromMore = true
        flyout.fm.token += 1
        precondition(flyout.fm.vercelRoute == nil, "A token bump must clear the Vercel route")
        // The old pane may still report its own last layout while it goes away. A fresh measurement settles it.
        let settle = ProcessInfo.processInfo.systemUptime + 0.3
        while ProcessInfo.processInfo.systemUptime < settle { RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01)) }
        guard let selectRepos = tabActions[Tab.repos.rawValue] else { throw SnapshotError("Missing Repos selector after More") }
        selectRepos()
        try waitForLayout("18b-vercel-vuelta-de-mas", flyout, tab: .repos, repos: 11)
        precondition(flyout.fm.vercelRoute == nil && flyout.panel.isVisible, "The More round-trip must leave no Vercel route")
        try write("18b-vercel-vuelta-de-mas", flyout: flyout, output: output)
        sendEscape(in: flyout)
        precondition(!flyout.panel.isVisible, "After a More round-trip Esc must close the panel")
        print("PASS vercelMoreRoundTrip")

        // Other states: a rate limit, Pro teams without usage, and an account with no projects.
        flyout.fm.fromMore = false
        open(flyout, barTop: 74, room: 776, budget: 700)
        try waitForLayout("apertura estados", flyout, tab: .activity, repos: 11, resize: .opening)
        guard let selectStates = tabActions[Tab.vercel.rawValue] else { throw SnapshotError("Missing Vercel selector") }
        selectStates()
        try waitForLayout("lista estados", flyout, tab: .vercel, repos: 11)
        func republish(_ step: String, _ apply: () -> Void) throws {
            let before = appliedLayout?.rows.height
            apply()
            sendKey(in: flyout)
            try waitForChange(step, from: before)
            try vercelCapture(step)
        }
        try republish("14b-vercel-limite") {
            store.publishFixture(directory, details: details, billing: billing, now: now)
            store.publishFixtureRateLimit(retryAt: now.addingTimeInterval(20 * 60))
        }
        try republish("14c-vercel-uso-no-disponible") {
            store.publishFixture(directory, details: details, billing: [
                "team_cala": .init(problem: .unavailable(retryAt: nil), attemptedAt: now),
                "team_lab": .init(problem: .forbidden, attemptedAt: now)
            ], now: now)
        }
        try navigate(.usage(teamID: "team_cala"), "15b-vercel-uso-error")
        // The usage strip's route resolves only for a team that reports usage.
        try navigate(nil, "15c-vercel-uso-error-volver")

        // Domains per environment: long names, an environment with no domain of its own, and many domains.
        store.publishFixtureDetail("prj_portal", .init(data: .init(deployments: [], domains: [
            .init(name: "portal-de-clientes-y-proveedores.example.com", redirect: nil, verified: true),
            .init(name: "portal-de-clientes-y-proveedores-staging.example.com", redirect: nil, verified: false,
                  gitBranch: "release/preparacion-trimestral")])))
        try navigate(.project(id: "prj_portal"), "16d-vercel-proyecto-nombres-largos")
        store.publishFixtureDetail("prj_lab", .init(data: .init(deployments: [], domains: [
            .init(name: "experimentos.vercel.app", redirect: nil, verified: true),
            .init(name: "pruebas.example.com", redirect: nil, verified: true, customEnvironmentId: "env_unknown")],
            environments: [
                .init(id: "env_qa", slug: "qa", type: "preview",
                      aliases: ["experimentos-env-qa-laboratorio.vercel.app", "experimentos-git-qa-laboratorio.vercel.app"]),
                .init(id: "env_demo", slug: "demo", type: "preview"),
                .init(id: "env_prod", slug: "produccion-espejo", type: "production",
                      aliases: ["experimentos-env-produccion-espejo.vercel.app"])
            ])))
        try navigate(.project(id: "prj_lab"), "16e-vercel-proyecto-entorno-sin-dominio")
        func apiDomain(_ name: String, branch: String? = nil, env: String? = nil, redirect: String? = nil) -> VercelCore.DomainEntry {
            .init(name: name, redirect: redirect, verified: true, gitBranch: branch, customEnvironmentId: env)
        }
        let apiDomains = [
            apiDomain("cala-api.com"), apiDomain("www.cala-api.com", redirect: "cala-api.com"), apiDomain("docs.cala-api.com"),
            apiDomain("status.cala-api.com"), apiDomain("sandbox.cala-api.com"), apiDomain("panel.cala-api.com"),
            apiDomain("pagos.cala-api.com"), apiDomain("webhooks.cala-api.com"), apiDomain("eventos.cala-api.com"),
            apiDomain("cala-api.vercel.app"),
            apiDomain("staging.cala-api.com", env: "env_api_staging"), apiDomain("admin-staging.cala-api.com", env: "env_api_staging"),
            apiDomain("docs-staging.cala-api.com", env: "env_api_staging"),
            apiDomain("preprod.cala-api.com", branch: "staging"), apiDomain("preprod-docs.cala-api.com", branch: "staging"),
            apiDomain("preprod-admin.cala-api.com", branch: "staging"),
            apiDomain("dev.cala-api.com", branch: "dev"), apiDomain("dev-docs.cala-api.com", branch: "dev"),
            apiDomain("beta.cala-api.com", branch: "beta"),
            apiDomain("nuevos-pagos.cala-api.com", branch: "feature-pagos")
        ]
        precondition(apiDomains.count == 20, "The cala-api fixture has twenty domains")
        let apiDeployments = try decoder.decode(VercelCore.Page<VercelCore.Deployment>.self, from: Data("""
        {"deployments":[
            {"uid":"api1","readyState":"ERROR","target":"production","created":\(ms(25)),"url":"cala-api-q1w2.vercel.app",
             "meta":{"githubCommitRef":"main","githubCommitSha":"77aa88bb99","githubCommitMessage":"Limitar las solicitudes por cliente"}},
            {"uid":"api2","readyState":"READY","created":\(ms(90)),"url":"cala-api-e3r4.vercel.app",
             "meta":{"githubCommitRef":"staging","githubCommitSha":"11cc22dd33","githubCommitMessage":"Probar los webhooks de pagos"}},
            {"uid":"api3","readyState":"READY","target":"production","created":\(ms(8 * 60)),"url":"cala-api-t5y6.vercel.app",
             "meta":{"githubCommitRef":"main","githubCommitSha":"44ee55ff66","githubCommitMessage":"Publicar la API 3.1"}}
        ]}
        """.utf8)).items
        store.publishFixtureDetail("prj_api", .init(data: .init(deployments: apiDeployments, domains: apiDomains, environments: [
            .init(id: "env_api_staging", slug: "staging", type: "preview", branchPattern: "staging")
        ])))
        try navigate(.project(id: "prj_api"), "16f-vercel-proyecto-muchos-dominios")
        guard let toggleMany = rowActions["domains|prj_api"] else { throw SnapshotError("Missing domains action for prj_api") }
        let collapsedMany = appliedLayout?.rows.height
        toggleMany()
        try waitForChange("16g-vercel-proyecto-muchos-dominios-abierto", from: collapsedMany)
        try vercelCapture("16g-vercel-proyecto-muchos-dominios-abierto")
        try navigate(nil, "16h-vercel-volver-de-dominios")
        try republish("14d-vercel-sin-proyectos") {
            let empty = VercelCore.Directory(account: account, groups: [
                VercelCore.Group(teamID: "team_docs", slug: "documentacion", name: "Documentación", plan: "hobby", projects: [])
            ])
            store.publishFixture(empty, details: [:], billing: [:], now: now)
        }
        precondition(frames.allSatisfy { $0.width == 380 }, "Every later Vercel screen must stay 380 pt wide")
        flyout.hide()
    }

    /// The Vercel fixture's projects in their teams. Every project but `prj_portal` has a logo in Vercel.
    private static func vercelDirectoryFixture(now: Date) throws -> ([VercelCore.Project], VercelCore.Directory) {
        func ms(_ minutes: Double) -> Int64 { Int64(now.addingTimeInterval(-minutes * 60).timeIntervalSince1970 * 1_000) }
        let projects = try JSONDecoder().decode(VercelCore.Page<VercelCore.Project>.self, from: Data("""
        [
          {"id":"prj_cala","name":"cala-web","framework":"nextjs","avatar":"9f2c4e1a7b3d5f60812a4c6e8b0d2f4a6c8e0b1d","updatedAt":\(ms(6)),
           "alias":[{"domain":"cala.example.com","environment":"production","redirect":"www.cala.example.com"},
                    {"domain":"www.cala.example.com","environment":"production"},
                    {"domain":"estado.cala.example.com","environment":"production"},
                    {"domain":"cala-web.vercel.app","environment":"production"},
                    {"domain":"cala-web-equipo-cala.vercel.app","environment":"production"},
                    {"domain":"cala-web-git-main-equipo-cala.vercel.app","environment":"production"}],
           "link":{"type":"github","org":"fixture","repo":"cala","productionBranch":"main"},
           "customEnvironments":[{"id":"env_staging","slug":"staging","type":"preview","createdAt":\(ms(900)),"updatedAt":\(ms(60))}],
           "targets":{"production":{"id":"live","target":"production","readyState":"READY","createdAt":\(ms(6))}},
           "latestDeployments":[{"id":"pre","readyState":"ERROR","createdAt":\(ms(2))}]},
          {"id":"prj_api","name":"cala-api","framework":"hono","avatar":"1b3d5f7092a4c6e8f0b2d4f6a8c0e2b4d6f8a0c2","updatedAt":\(ms(25)),
           "alias":[{"domain":"api.cala.example.com","environment":"production"}],
           "latestDeployments":[{"id":"api","target":"production","readyState":"ERROR","createdAt":\(ms(25))}]},
          {"id":"prj_portal","name":"portal-de-clientes-y-proveedores-internacionales","framework":"remix",
           "alias":[{"domain":"portal-de-clientes-y-proveedores.example.com","environment":"production"}],
           "latestDeployments":[{"id":"portal","target":"production","readyState":"BUILDING","createdAt":\(ms(2))}]},
          {"id":"prj_lab","name":"experimentos","framework":"vite","avatar":"2c4e6a8b0d1f3a5c7e9b1d3f5a7c9e1b3d5f7a9c",
           "alias":[{"domain":"experimentos-laboratorio.vercel.app","environment":"production"},
                    {"domain":"experimentos.vercel.app","environment":"production"}],
           "latestDeployments":[{"id":"lab","target":"production","readyState":"READY","createdAt":\(ms(3 * 24 * 60))}]},
          {"id":"prj_docs","name":"documentacion","framework":"astro","avatar":"3d5f7a9c1e3b5d7f9a1c3e5b7d9f1a3c5e7b9d1f",
           "latestDeployments":[{"id":"docs","target":null,"readyState":"READY","createdAt":\(ms(60))}]}
        ]
        """.utf8)).items
        let account = VercelCore.Account(id: "fixture", username: "sergio", defaultTeamId: "team_cala")
        let groups = [
            VercelCore.Group(teamID: "team_cala", slug: "equipo-cala", name: "Equipo Cala", plan: "pro",
                             projects: Array(projects[0...2])),
            VercelCore.Group(teamID: "team_lab", slug: "laboratorio", name: "Laboratorio", plan: "pro", projects: [projects[3]]),
            VercelCore.Group(teamID: "team_docs", slug: "documentacion", name: "Documentación", plan: "hobby", projects: [projects[4]])
        ]
        let directory = VercelCore.Directory(account: account, groups: groups)
        return (projects, directory)
    }

    /// Logos drawn in code (no files, no network), seeded through the store's real normalization.
    private static func publishIconFixture(now: Date) throws {
        let (_, directory) = try vercelDirectoryFixture(now: now)
        func bitmap(_ side: Int, _ draw: (NSRect) -> Void) -> NSImage {
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                                       samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                       bytesPerRow: side * 4, bitsPerPixel: 32)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            NSGraphicsContext.current?.cgContext.clear(CGRect(x: 0, y: 0, width: side, height: side))
            draw(NSRect(x: 0, y: 0, width: side, height: side))
            NSGraphicsContext.restoreGraphicsState()
            let image = NSImage(size: NSSize(width: side, height: side))
            image.addRepresentation(rep)
            return image
        }
        // An app icon: an opaque green rounded square with a white "C".
        let full = bitmap(64) { rect in
            NSColor(red: 0x0B / 255.0, green: 0x7A / 255.0, blue: 0x55 / 255.0, alpha: 1).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 14, yRadius: 14).fill()
            let ring = NSBezierPath()
            ring.appendArc(withCenter: NSPoint(x: 32, y: 32), radius: 15, startAngle: 40, endAngle: 320)
            ring.lineWidth = 8
            ring.lineCapStyle = .round
            NSColor.white.setStroke()
            ring.stroke()
        }
        // A black triangle on a transparent background.
        let glyph = bitmap(64) { _ in
            let path = NSBezierPath()
            path.move(to: NSPoint(x: 32, y: 54))
            path.line(to: NSPoint(x: 56, y: 12))
            path.line(to: NSPoint(x: 8, y: 12))
            path.close()
            NSColor.black.setFill()
            path.fill()
        }
        // A 16 px favicon: a two-colour checker.
        let tiny = bitmap(16) { _ in
            for y in 0..<4 {
                for x in 0..<4 {
                    ((x + y).isMultiple(of: 2) ? NSColor(red: 0.44, green: 0.22, blue: 0.65, alpha: 1)
                                               : NSColor(red: 0.98, green: 0.62, blue: 0.2, alpha: 1)).setFill()
                    NSRect(x: x * 4, y: y * 4, width: 4, height: 4).fill()
                }
            }
        }
        let blank = bitmap(64) { _ in }
        let images = ["prj_cala": full, "prj_api": glyph, "prj_lab": tiny, "prj_docs": blank]
        let links = VercelTabStore.iconLinks(directory)
        precondition(links.first { $0.projectID == "prj_portal" }?.avatar == nil
                     && links.filter { $0.avatar != nil }.count == 4, "Four fixture projects have a Vercel logo")
        guard let support = ProcessInfo.processInfo.environment["CALA_PROJECTS_CHECK_SUPPORT"] else {
            throw SnapshotError("Missing CALA_PROJECTS_CHECK_SUPPORT")
        }
        let store = ProjectIconStore.shared
        store.publishFixture(links: links, images: images,
                             directory: URL(fileURLWithPath: support, isDirectory: true).appendingPathComponent("ProjectIcons"))
        guard let fullIcon = store.mark(projectID: "prj_cala"), let glyphIcon = store.mark(projectID: "prj_api"),
              let tinyIcon = store.mark(projectID: "prj_lab") else { throw SnapshotError("A fixture logo was rejected") }
        precondition(ProjectIconCore.plate(for: fullIcon.traits, dark: false) == .fullBleed, "full fills the tile")
        precondition(ProjectIconCore.plate(for: glyphIcon.traits, dark: false) == .neutral
                     && ProjectIconCore.plate(for: glyphIcon.traits, dark: true) == .light, "glyph sits on a plate")
        precondition(ProjectIconCore.plate(for: tinyIcon.traits, dark: false) == .neutral
                     && ProjectIconCore.glyphSide(for: tinyIcon.traits) == 16, "tiny is drawn at 16 pt")
        precondition(store.mark(projectID: "prj_docs") == nil && store.mark(projectID: "prj_portal") == nil,
                     "A blank logo and a project without one show initials")
        precondition(store.mark(forKey: "fixture/cala")?.traits == fullIcon.traits && store.mark(forKey: "fixture/ventas") == nil,
                     "fixture/cala resolves through prj_cala; other repos show initials")
        precondition(store.fixtureIdle, "The icon store must stay idle in the fixture")
    }

    private static func waitForChange(_ step: String, from height: CGFloat?) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        while appliedLayout?.rows.height == height {
            if ProcessInfo.processInfo.systemUptime >= deadline { throw SnapshotError("\(step): the view did not change") }
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
    }

    private static func sendEscape(in flyout: FlyoutController) {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                     timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: flyout.panel.windowNumber,
                                     context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false,
                                     keyCode: 53)!
        flyout.panel.sendEvent(event)
    }

    private static func vercelBillingFixture(now: Date, charges: [(String, String, String, String)]) throws -> VercelBilling.Summary {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = VercelBilling.timeZone
        let cycle = calendar.dateInterval(of: .month, for: now)!
        let iso = ISO8601DateFormatter()
        let start = iso.string(from: cycle.start)
        let end = iso.string(from: cycle.end)
        let through = iso.string(from: calendar.startOfDay(for: now))
        let period = "\"BillingPeriodStart\":\"\(start)\",\"BillingPeriodEnd\":\"\(end)\",\"ChargePeriodEnd\":\"\(through)\",\"BillingCurrency\":\"USD\""
        let jsonl = (charges.map { name, cost, quantity, unit in
            "{\"ServiceName\":\"\(name)\",\"ChargeCategory\":\"Usage\",\"ConsumedQuantity\":\(quantity),\"ConsumedUnit\":\"\(unit)\",\"EffectiveCost\":\"\(cost)\",\(period)}"
        } + ["{\"ServiceName\":\"Usage Credit\",\"ChargeCategory\":\"Credit\",\"EffectiveCost\":\"-4.50\",\(period)}"])
            .joined(separator: "\n")
        let usage = try VercelBilling.summarize(Data(jsonl.utf8), now: now)
        let lastCompletedDay = calendar.date(byAdding: .day, value: -1, to: now)!
        let displayedDate = VercelBilling.formatDay(usage.lastUsageDay, language: "es")
        precondition(displayedDate == VercelBilling.formatDay(lastCompletedDay, language: "es"),
                     "The usage cutoff must show the last completed Pacific calendar day")
        print("Vercel usage cutoff: \(displayedDate)")
        return usage
    }

    private static func checkMenus(_ flyout: FlyoutController, initial: Sample, repos: Sample,
                                   reduced: ProjectsSnapshot, now: Date, output: URL) throws {
        clickTab(.repos, in: flyout)
        try waitForLayout("repos antes del menú", flyout, tab: .repos, repos: 11)
        clickTab(.activity, in: flyout)
        try waitForLayout("actividad durante el encogimiento", flyout, tab: .activity, repos: 11, resize: .hold)
        flyout.advanceFixtureAnimation(by: 0.04)
        let frame = flyout.panel.frame
        precondition(frame.height > initial.frame.height && frame.height < repos.frame.height,
                     "The menu fixture must start during the resize")
        let trackingMenu = NSMenu()
        MenuTracking.withMenu(trackingMenu, origin: .swiftui, event: nil, sourceWindow: flyout.panel) { _ in
            flyout.advanceFixtureAnimation(by: 1)
            precondition(!flyout.projectsIsAnimating && flyout.panel.frame == frame, "Tracking must hold the menu anchor")
        }
        try write("09-menu-marco-pausado", flyout: flyout, output: output)
        printSample("09-menu-marco-pausado", Sample(frame: frame, contentHeight: flyout.projectsNaturalHeight))
        let resumed = try capture("10-menu-cerrado", flyout, output, tab: .activity, repos: 11)
        precondition(close(resumed.frame.height, initial.frame.height), "Closing the menu must resume the interrupted fit")
        clickTab(.repos, in: flyout)
        try waitForLayout("repos antes de elegir lista", flyout, tab: .repos, repos: 11)
        let menu = NSMenu()
        let submenu = NSMenu()
        let item = NSMenuItem(title: "Listas", action: nil, keyEquivalent: "")
        menu.addItem(item)
        item.submenu = submenu
        submenu.addItem(BlockItem("Lista corta") { ProjectsService.shared.publishFixture(reduced, now: now) })
        MenuTracking.withMenu(menu, origin: .swiftui, event: nil, sourceWindow: flyout.panel) { _ in expireInteraction() }
        // AppKit may send the selection to the submenu after the root finishes tracking.
        submenu.performActionForItem(at: 0)
        let selection = try capture("11-menu-lista-corta", flyout, output, tab: .repos, repos: 4)
        precondition(selection.frame.height < repos.frame.height - 1, "A menu action after tracking must grant a new shrink window")
    }
    #endif

    private static func expectNewLayout(in flyout: FlyoutController) {
        // A hidden hosting view may still report a queued layout after another panel opens.
        activeSource = Source(model: ObjectIdentifier(flyout.fm), token: flyout.fm.token + 1)
        measuredRows = nil
        appliedLayout = nil
        naturalHeight = 0
        tabActions.removeAll()
        rowActions.removeAll()
    }

    private static func open(_ flyout: FlyoutController, barTop: CGFloat, room: CGFloat, budget: CGFloat,
                             appearance: NSAppearance.Name = .aqua) {
        expectNewLayout(in: flyout)
        flyout.openProjectsFixture(barTop: barTop, room: room, budget: budget, appearance: appearance)
    }

    private static func expireInteraction() {
        #if !PROJECTS_BEFORE
        FlyoutController.expireFixtureInteraction()
        #endif
    }

    private static func waitForLayout(_ step: String, _ flyout: FlyoutController, tab: Tab, repos: Int,
                                      resize: Resize = .settle) throws {
        // The deadline only reports a stuck layout. Success depends on the
        // document measurement, its application and the controller's queued fit.
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        repeat {
            flyout.projectsHost.layoutSubtreeIfNeeded()
            #if !PROJECTS_BEFORE
            if resize == .opening && flyout.projectsIsAnimating {
                throw SnapshotError("\(step): opening started an animation")
            }
            #endif
            if let rows = measuredRows, rows.tab == tab.title, rows.repos == repos,
               rows == appliedLayout?.rows, !flyout.projectsRefitQueued {
                #if PROJECTS_BEFORE
                if flyout.projectsNaturalHeight > 0 { return }
                #else
                if resize == .settle && flyout.projectsIsAnimating {
                    flyout.advanceFixtureAnimation(by: 1)
                } else if resize != .opening || flyout.projectsOpeningFinished {
                    return
                }
                #endif
            }
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw SnapshotError("\(step): layout did not settle for \(tab.title), \(repos) repos "
                            + "(measured: \(String(describing: measuredRows)), applied: \(String(describing: appliedLayout?.rows)))")
    }

    private static func fixture(now: Date) -> ProjectsSnapshot {
        let names = ["cala", "mission-control", "tienda-api", "catalogo", "ventas", "pagos",
                     "inventario", "entregas", "cuentas", "soporte", "documentacion"]
        let projects = names.enumerated().map { index, name in
            let slug = "fixture/\(name)"
            let time = now.addingTimeInterval(-Double(index + 1) * 60)
            let repository = ProjectRepository(name: name, nameWithOwner: slug, url: URL(string: "https://github.com/\(slug)")!,
                                               pushedAt: time, branch: "main", checks: index == 0 ? .failure : .success)
            return TrayProject(repository: repository, deployment: nil, activity: time, pinned: index == 0)
        }
        let repo = projects[0].repository
        return ProjectsSnapshot(projects: projects, incidents: [
            ProjectIncident(id: "ci", kind: .ci, repository: repo.id, date: now, repo: repo)
        ])
    }

    private static func capture(_ step: String, _ flyout: FlyoutController, _ output: URL, tab: Tab, repos: Int,
                                retained: CGFloat? = nil, resize: Resize = .settle) throws -> Sample {
        try waitForLayout(step, flyout, tab: tab, repos: repos, resize: resize)
        let sample = Sample(frame: flyout.panel.frame, contentHeight: flyout.projectsNaturalHeight)
        let expected = retained ?? sample.contentHeight
        guard close(sample.frame.height, expected) else {
            throw SnapshotError("\(step): panelHeight=\(sample.frame.height) expected=\(expected) contentHeight=\(sample.contentHeight)")
        }
        try write(step, flyout: flyout, output: output)
        printSample(step, sample)
        return sample
    }

    private static func printSample(_ step: String, _ sample: Sample) {
        print("step=\(step) panelHeight=\(sample.frame.height) contentHeight=\(sample.contentHeight) bottomY=\(sample.frame.minY)")
    }

    private static func write(_ name: String, flyout: FlyoutController, output: URL) throws {
        #if !PROJECTS_BEFORE
        precondition(ProjectIconStore.shared.fixtureIdle, "\(name): the icon store started")
        #endif
        let host = flyout.projectsHost
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw CocoaError(.fileWriteUnknown) }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        try data.write(to: output.appendingPathComponent(name + ".png"))
    }

    private static func clickTab(_ tab: Tab, in flyout: FlyoutController) {
        let panel = flyout.panel
        // The selector sits just below the fixed title row. Click its left or right half on the offscreen panel.
        let moreHeight: CGFloat = flyout.fm.fromMore ? 22 : 0
        let point = NSPoint(x: panel.frame.width * (tab == .activity ? 0.25 : 0.75), y: panel.frame.height - 67 - moreHeight)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                                          context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!
            panel.sendEvent(event)
        }
    }

    private static func sendKey(in flyout: FlyoutController) {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                     timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: flyout.panel.windowNumber,
                                     context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 63)!
        flyout.panel.sendEvent(event)
    }

    private static func scrollViews(in view: NSView) -> [NSScrollView] {
        (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap { scrollViews(in: $0) }
    }

    private static func close(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) <= 0.5 }
}
