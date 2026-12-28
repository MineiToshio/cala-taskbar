import AppKit
import SwiftUI

/// Captures of the Vercel and Sentry token card of Settings, drawn from fixture values only: the card has no service
/// and no Keychain access.
@MainActor
enum ProjectsSettingsSnapshots {
    private struct Fixture {
        let name: String
        let provider: ProjectsProvider
        let panel: ProjectsTokenPanel
        var connection: ProjectsConnection = .disconnected
        var identity: ProjectsTokenIdentity?
        var notice: ProjectsTokenCard.Notice?
        var guide = false
    }

    private struct Harness: View {
        let fixture: Fixture
        @State private var draft = ""
        @State private var guide: Bool

        init(_ fixture: Fixture) {
            self.fixture = fixture
            _guide = State(initialValue: fixture.guide)
        }

        var body: some View {
            Card {
                ProjectsTokenCard(provider: fixture.provider, panel: fixture.panel, connection: fixture.connection,
                                  identity: fixture.identity, activity: .idle, notice: fixture.notice,
                                  draft: $draft, guideExpanded: $guide,
                                  test: {}, save: {}, beginChange: {}, cancelChange: {}, remove: {})
            }
            .padding(34)
            .frame(width: 640)
            .background(Color(nsColor: .windowBackgroundColor))
        }
    }

    private struct SnapshotError: Error, CustomStringConvertible {
        let description: String
    }

    private static func panel(_ token: ProjectsTokenState?, _ connection: ProjectsConnection,
                              editing: Bool = false) -> ProjectsTokenPanel {
        .resolve(token: token, connection: connection, lastTest: nil, editing: editing)
    }

    private static var fixtures: [Fixture] {
        let teams = ["Equipo Cala", "Laboratorio", "Documentación", "Personal"]
        return [
            Fixture(name: "19-ajustes-vercel-conectado", provider: .vercel, panel: panel(.stored, .connected),
                    connection: .connected, identity: .vercel(username: "sergio", teams: teams, teamsProblem: nil)),
            Fixture(name: "20-ajustes-vercel-cambiar-token", provider: .vercel,
                    panel: panel(.stored, .connected, editing: true), connection: .connected,
                    identity: .vercel(username: "sergio", teams: teams, teamsProblem: nil),
                    notice: .draftFailure(.invalidToken)),
            Fixture(name: "21-ajustes-sentry-conectado", provider: .sentry, panel: panel(.stored, .connected),
                    connection: .connected,
                    identity: .sentry(user: "sergio@example.com", organizations: ["cala-labs", "acme", "studio"], partial: false)),
            Fixture(name: "22-ajustes-vercel-sin-token", provider: .vercel, panel: panel(.missing, .disconnected)),
            Fixture(name: "23-ajustes-vercel-rechazado", provider: .vercel,
                    panel: panel(.stored, .failed(.invalidToken)), connection: .failed(.invalidToken), guide: true),
            Fixture(name: "24-ajustes-vercel-sin-verificar", provider: .vercel,
                    panel: panel(.stored, .failed(.offline)), connection: .failed(.offline)),
            Fixture(name: "25-ajustes-vercel-llavero", provider: .vercel,
                    panel: panel(.stored, .failed(.keychain)), connection: .failed(.keychain))
        ]
    }

    static func run(output: URL) throws {
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        appLanguageOverride = "es"
        try captureNeonTray(output.appendingPathComponent("neon/tray"))
        for fixture in fixtures { try capture(fixture, output) }
        try captureNeon(output)
    }

    private static func captureNeonTray(_ output: URL) throws {
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let store = ConfigStore.shared
        let model = TaskbarModel(store: store, run: ModuleCancellation())
        model.batt = (75, false, false)
        model.btOn = true
        let tray = TrayView(model: model)
        let ids = [trayProjects, trayDocker, trayNeon, trayBT, trayBatt]
        let now = Date()
        ProjectsService.shared.publishFixture(ProjectsSnapshot(), now: now)

        for (used, expectedPercent) in [(0.0, nil), (0.8, 20), (0.95, 5)] as [(Double, Int?)] {
            let project = NeonQuota.Project(id: "fixture", name: "Fixture", orgID: "fixture", orgName: "Fixture",
                                            plan: .free, transferBytes: NeonQuota.transferLimit * used,
                                            computeSeconds: nil, readAt: now)
            NeonQuotaStore.shared.publishFixture(
                .init(projects: [project], orgCount: 1, unreadProjects: 0, unreadOrgs: 0, readAt: now), now: now)
            precondition(NeonQuotaStore.shared.bar?.leftPercent == expectedPercent)
            let state = expectedPercent.map { "\($0)-percent" } ?? "no-percent"

            for dark in [false, true] {
                let theme = BarTheme.named(dark ? "graphite" : "snow")
                let strip = HStack(spacing: 0) {
                    ForEach(ids, id: \.self) { id in
                        if id == trayDocker {
                            tray.cell(nil, id: id, text: nil, custom: AnyView(DockerTrayMark(state: .running(2), showCount: true)))
                        } else {
                            tray.cell(nil, id: id, text: nil, custom: AnyView(TrayItemFace(id: id, model: model)))
                        }
                    }
                }
                .frame(height: store.barHeight)
                .background(theme.background)
                .overlay(alignment: .top) { Rectangle().fill(Color.primary.opacity(0.12)).frame(height: 0.5) }
                .environment(\.colorScheme, dark ? .dark : .light)
                for scale in [1, 2] {
                    let name = "tray-\(dark ? "dark" : "light")-\(state)@\(scale)x"
                    let renderer = ImageRenderer(content: strip)
                    renderer.scale = CGFloat(scale)
                    guard let image = renderer.cgImage,
                          let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                        throw SnapshotError(description: "\(name): no PNG representation")
                    }
                    try data.write(to: output.appendingPathComponent(name + ".png"))
                    print("fixture=\(name) size=\(image.width)x\(image.height)")
                }
            }
        }
    }

    struct NeonVariant {
        let language: String
        let dark: Bool

        static let all = ["en", "es"].flatMap { language in
            [false, true].map { NeonVariant(language: language, dark: $0) }
        }

        var appearance: NSAppearance.Name { dark ? .darkAqua : .aqua }

        func directory(in output: URL) throws -> URL {
            let name = language + (dark ? "-dark" : "-light")
            let directory = output.appendingPathComponent("neon").appendingPathComponent(name)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory
        }
    }

    private static func captureNeon(_ output: URL) throws {
        let now = Date()
        let store = ConfigStore.shared
        let neon = NeonQuotaStore.shared
        let pageFixture = SettingsSnapshot(modules: .init(bar: true, switcher: true, tray: true, zones: true),
                                           layouts: .init(layouts: []), mail: MailService.snapshot())
        let projects = (1...5).map {
            NeonQuota.Project(id: "fixture-\($0)", name: "fake-project-\($0)", orgID: "org-fixture", orgName: "Fake Studio",
                              plan: .free, transferBytes: 0, computeSeconds: 0, readAt: now)
        }
        let snapshot = NeonQuota.Snapshot(projects: projects, orgCount: 1, unreadProjects: 0, unreadOrgs: 0, readAt: now)
        let states: [(name: String, connected: Bool, tool: String?, problem: NeonProblem?)] = [
            ("no-cli", false, nil, nil), ("cli-installed", false, "neon", nil), ("connecting", false, "neonctl", nil),
            ("connected", true, "neonctl", nil), ("session-expired", true, "neonctl", .signedOut),
            ("no-node", true, "neonctl", .nodeMissing), ("neon-hidden", true, "neonctl", nil),
            ("cli-removed", true, nil, .toolMissing), ("outdated-node", true, "neon", .nodeOutdated),
            ("checking-cli", false, nil, nil), ("disconnected", false, "neonctl", nil),
            ("connect-rate-limited", false, "neon", .rateLimited)
        ]
        for variant in NeonVariant.all {
            let directory = try variant.directory(in: output)
            appLanguageOverride = variant.language
            store.config.theme = variant.dark ? "system" : "snow"
            let integrations = IntegrationsPane(open: { _ in })
                .environment(\.settingsSnapshot, pageFixture)
                .padding(34)
                .frame(width: 640)
                .background(Color(nsColor: .windowBackgroundColor))
            _ = try captureView(integrations, name: "settings-integrations", output: directory, appearance: variant.appearance)
            for state in states {
                store.config.trayLayout[trayNeon] = (state.name == "neon-hidden" ? TrayPlace.hidden : .bar).rawValue
                neon.publishFixture(state.connected ? snapshot : nil, now: now, connected: state.connected,
                                    problem: state.problem, toolName: state.tool, connecting: state.name == "connecting",
                                    checked: state.name != "checking-cli")
                let page = SettingsDetailPage(detail: .neon, origin: .integrations, store: store, back: {}, open: { _ in })
                    .environment(\.settingsSnapshot, pageFixture)
                    .padding(34)
                    .frame(width: 640)
                    .background(Color(nsColor: .windowBackgroundColor))
                _ = try captureView(page, name: "settings-" + state.name, output: directory, appearance: variant.appearance)
                if state.name == "neon-hidden" {
                    let tray = TrayPane(store: store, mail: pageFixture.mail, open: { _ in })
                        .environment(\.settingsSnapshot, pageFixture)
                        .padding(34)
                        .frame(width: 640)
                        .background(Color(nsColor: .windowBackgroundColor))
                    _ = try captureView(tray, name: "settings-tray-neon-hidden", output: directory, appearance: variant.appearance)
                }
            }
        }
    }

    static func captureView(_ view: some View, name: String, output: URL, appearance: NSAppearance.Name) throws -> CGSize {
        let host = NSHostingView(rootView: view.fixedSize()
            .environment(\.colorScheme, appearance == .darkAqua ? .dark : .light))
        let look = NSAppearance(named: appearance)
        host.appearance = look
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 640, height: 480),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = look
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        for _ in 0..<3 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.06))
            host.layoutSubtreeIfNeeded()
            let size = host.fittingSize
            window.setContentSize(NSSize(width: ceil(size.width), height: ceil(size.height)))
        }
        host.layoutSubtreeIfNeeded()
        let bounds = host.bounds
        guard bounds.width > 0, bounds.height > 0,
              let bitmap = host.bitmapImageRepForCachingDisplay(in: bounds) else {
            throw SnapshotError(description: "\(name): no bitmap for \(bounds)")
        }
        host.cacheDisplay(in: bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            throw SnapshotError(description: "\(name): no PNG representation")
        }
        try data.write(to: output.appendingPathComponent(name + ".png"))
        print("fixture=\(name) size=\(Int(bounds.width))x\(Int(bounds.height))")
        return bounds.size
    }

    private static func capture(_ fixture: Fixture, _ output: URL) throws {
        let host = NSHostingView(rootView: Harness(fixture).environment(\.colorScheme, .light))
        host.appearance = NSAppearance(named: .aqua)
        host.setFrameSize(NSSize(width: 640 + 68, height: 600))
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 708, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        window.orderFrontRegardless()
        for _ in 0..<3 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            host.layoutSubtreeIfNeeded()
        }
        let height = ceil(host.fittingSize.height)
        window.setContentSize(NSSize(width: host.fittingSize.width, height: height))
        for _ in 0..<2 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            host.layoutSubtreeIfNeeded()
        }
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw CocoaError(.fileWriteUnknown) }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        try data.write(to: output.appendingPathComponent(fixture.name + ".png"))
        print("settings step=\(fixture.name) size=\(Int(host.bounds.width))x\(Int(host.bounds.height))")
        window.orderOut(nil)
    }
}
