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

    private enum Tab: String { case activity = "Actividad", repos = "Repos", vercel = "Vercel" }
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
        appLanguageOverride = "es"
        MenuTracking.install()
        let model = TaskbarModel(store: .shared, run: ModuleCancellation())
        let now = Date()
        let full = fixture(now: now)
        var reduced = full
        reduced.projects = Array(full.projects.prefix(4))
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
        #endif
    }

    #if !PROJECTS_BEFORE
    private static func captureVercel(model: TaskbarModel, now: Date, output: URL) throws {
        let decoder = JSONDecoder()
        let time = Int64(now.addingTimeInterval(-6 * 60).timeIntervalSince1970 * 1_000)
        let projects = try decoder.decode(VercelCore.Page<VercelCore.Project>.self, from: Data("""
        [
          {"id":"prj_cala","name":"cala-web","framework":"nextjs","updatedAt":\(time),
           "alias":[{"domain":"cala.example.com","environment":"production"}],
           "link":{"type":"github","org":"fixture","repo":"cala","productionBranch":"main"},
           "targets":{"production":{"id":"live","readyState":"READY","createdAt":\(time)}}},
          {"id":"prj_docs","name":"documentacion","framework":"astro",
           "latestDeployments":[{"id":"docs","target":"production","readyState":"BUILDING","createdAt":\(time)}]}
        ]
        """.utf8)).items
        let deployments = try decoder.decode(VercelCore.Page<VercelCore.Deployment>.self, from: Data("""
        {"deployments":[
            {"uid":"live","readyState":"READY","target":"production","created":\(time),"url":"cala-live.vercel.app",
             "gitSource":{"ref":"main","sha":"ab123cd45"},"meta":{"githubCommitMessage":"Actualizar el catálogo"}},
            {"uid":"preview","readyState":"QUEUED","created":\(time),"url":"cala-preview.vercel.app",
             "meta":{"githubCommitRef":"mejoras","githubCommitSha":"123456789"}}
        ]}
        """.utf8)).items
        let account = VercelCore.Account(id: "fixture", username: "sergio", defaultTeamId: "team_cala")
        let groups = [
            VercelCore.Group(teamID: "team_cala", slug: "equipo-cala", name: "Equipo Cala", plan: "pro", projects: [projects[0]]),
            VercelCore.Group(teamID: "team_docs", slug: "documentacion", name: "Documentación", plan: "hobby", projects: [projects[1]])
        ]
        let project = projects[0]
        let usage = try vercelBillingFixture(now: now)
        ProjectsService.shared.publishVercelTokenFixture()
        ProjectsService.shared.vercelTab.publishFixture(
            .init(account: account, groups: groups),
            details: [project.id: .init(data: .init(deployments: deployments), attemptedAt: now),
                      projects[1].id: .init(data: .init(deployments: []), attemptedAt: now)],
            billing: ["team_cala": .init(summary: usage, attemptedAt: now)], now: now)
        let flyout = FlyoutController(model: model) { _, _, _ in }
        defer { flyout.stop() }
        open(flyout, barTop: 74, room: 776, budget: 700)
        try waitForLayout("apertura Vercel", flyout, tab: .activity, repos: 11, resize: .opening)
        guard let selectVercel = tabActions[Tab.vercel.rawValue] else { throw SnapshotError("Missing Vercel selector") }
        selectVercel()
        let list = try capture("14-vercel-cuenta-y-uso", flyout, output, tab: .vercel, repos: 11)
        guard let listHeight = appliedLayout?.rows.height else { throw SnapshotError("Missing Vercel list height") }
        guard let expand = rowActions[project.id] else { throw SnapshotError("Missing Vercel row action") }
        expireInteraction()
        expand()
        // The document can grow while the panel stays at its height limit.
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        while (appliedLayout?.rows.height ?? 0) <= listHeight + 1 {
            if ProcessInfo.processInfo.systemUptime >= deadline { throw SnapshotError("Vercel detail did not expand") }
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
        try waitForLayout("detalle Vercel", flyout, tab: .vercel, repos: 11)
        if let scroll = scrollViews(in: flyout.projectsHost).first(where: {
            ($0.documentView?.bounds.height ?? 0) > $0.contentView.bounds.height + 1
        }), let document = scroll.documentView {
            let clip = scroll.contentView
            clip.scroll(to: CGPoint(x: clip.bounds.minX, y: document.bounds.maxY - clip.bounds.height))
            scroll.reflectScrolledClipView(clip)
        }
        let detail = try capture("15-vercel-despliegues", flyout, output, tab: .vercel, repos: 11)
        precondition(detail.frame.origin == list.frame.origin, "Vercel detail must keep the flyout anchored")
    }

    private static func vercelBillingFixture(now: Date) throws -> VercelBilling.Summary {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = VercelBilling.timeZone
        let cycle = calendar.dateInterval(of: .month, for: now)!
        let iso = ISO8601DateFormatter()
        let start = iso.string(from: cycle.start)
        let end = iso.string(from: cycle.end)
        let through = iso.string(from: calendar.startOfDay(for: now))
        let jsonl = """
        {"ServiceName":"Fast Data Transfer","ChargeCategory":"Usage","ConsumedQuantity":465.5,"ConsumedUnit":"GB","EffectiveCost":"11.63","BillingPeriodStart":"\(start)","BillingPeriodEnd":"\(end)","ChargePeriodEnd":"\(through)","BillingCurrency":"USD"}
        {"ServiceName":"Edge Requests","ChargeCategory":"Usage","ConsumedQuantity":"25330000","ConsumedUnit":"requests","EffectiveCost":5.18,"BillingPeriodStart":"\(start)","BillingPeriodEnd":"\(end)","ChargePeriodEnd":"\(through)","BillingCurrency":"USD"}
        {"ServiceName":"Fluid Active CPU","ChargeCategory":"Usage","ConsumedQuantity":37.3,"ConsumedUnit":"hours","EffectiveCost":3.36,"BillingPeriodStart":"\(start)","BillingPeriodEnd":"\(end)","ChargePeriodEnd":"\(through)","BillingCurrency":"USD"}
        {"ServiceName":"Image Optimization","ChargeCategory":"Usage","ConsumedQuantity":12000,"ConsumedUnit":"requests","EffectiveCost":2.34,"BillingPeriodStart":"\(start)","BillingPeriodEnd":"\(end)","ChargePeriodEnd":"\(through)","BillingCurrency":"USD"}
        {"ServiceName":"Function Invocations","ChargeCategory":"Usage","ConsumedQuantity":"180000","ConsumedUnit":"invocations","EffectiveCost":"1.19","BillingPeriodStart":"\(start)","BillingPeriodEnd":"\(end)","ChargePeriodEnd":"\(through)","BillingCurrency":"USD"}
        {"ServiceName":"Usage Credit","ChargeCategory":"Credit","EffectiveCost":"-4.50","BillingPeriodStart":"\(start)","BillingPeriodEnd":"\(end)","ChargePeriodEnd":"\(through)","BillingCurrency":"USD"}
        """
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

    private static func open(_ flyout: FlyoutController, barTop: CGFloat, room: CGFloat, budget: CGFloat) {
        expectNewLayout(in: flyout)
        flyout.openProjectsFixture(barTop: barTop, room: room, budget: budget)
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
            if let rows = measuredRows, rows.tab == tab.rawValue, rows.repos == repos,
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
        throw SnapshotError("\(step): layout did not settle for \(tab.rawValue), \(repos) repos "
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
