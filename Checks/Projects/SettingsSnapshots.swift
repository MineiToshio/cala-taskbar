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
        for fixture in fixtures { try capture(fixture, output) }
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
