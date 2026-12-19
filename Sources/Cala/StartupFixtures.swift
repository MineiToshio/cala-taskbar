#if DEBUG
import AppKit
import SwiftUI

@MainActor
enum StartupFixtures {
    private static let home = "/Users/demo"
    private static let folders = StartupRules.standardFolders(home: home)

    private static func plist(_ label: String, domain: StartupDomain) -> String {
        folders.first { $0.domain == domain }!.path + "/" + label + ".plist"
    }

    private static func job(_ label: String, domain: StartupDomain, program: String, triggers: [LaunchTrigger],
                            developer: String? = nil, bundleID: String? = nil,
                            target: TargetState = .present, script: String? = nil) -> StartupItem {
        let definition = StartupJob(label: label, program: .absolute(program), arguments: script.map { [$0] } ?? [],
                                    triggers: triggers, disabledHint: false, associatedBundleIDs: bundleID.map { [$0] } ?? [])
        let signature = developer.map {
            SignatureStatus.valid(SignerIdentity(kind: .developerID, name: $0, teamID: nil))
        } ?? .notChecked
        return StartupItem(plistPath: plist(label, domain: domain), domain: domain, definition: .job(definition),
                           resolvedProgram: program, target: target,
                           interpreter: script.map { InterpreterUse(name: "bash", path: program, script: $0, inline: false, launcher: nil) },
                           scriptTarget: script.map { _ in .present }, signature: signature,
                           associatedApp: bundleID.map { .bundleID($0) } ?? .none, canReveal: true)
    }

    private static func file(_ label: String, definition: StartupDefinition) -> StartupItem {
        StartupItem(plistPath: plist(label, domain: .userAgents), domain: .userAgents, definition: definition,
                    target: .undetermined, signature: .notChecked, associatedApp: .none, canReveal: true)
    }

    private static let google = job("com.google.GoogleUpdater.wake", domain: .allUsersAgents,
                                    program: "/Library/Google/GoogleUpdater/Current/GoogleUpdater.app/Contents/MacOS/GoogleUpdater",
                                    triggers: [.interval(seconds: 3600)], developer: "Google LLC", bundleID: "com.google.Chrome")

    private static let items: [StartupItem] = [
        google,
        job("com.google.GoogleUpdater.user", domain: .userAgents,
            program: home + "/Library/Google/GoogleUpdater/Current/GoogleUpdater.app/Contents/MacOS/GoogleUpdater",
            triggers: [.interval(seconds: 3600)], developer: "Google LLC", bundleID: "com.google.Chrome"),
        job("com.logi.optionsplus.agent", domain: .allUsersAgents,
            program: "/Library/Application Support/Logitech.localized/LogiOptionsPlus/logioptionsplus_agent",
            triggers: [.atLoad, .keepAlive(.restartOnFailure)], developer: "Logitech Inc.", bundleID: "com.logi.optionsplus"),
        job("com.logi.optionsplus.updater", domain: .daemons,
            program: "/Library/Application Support/Logitech.localized/LogiOptionsPlus/logioptionsplus_updater",
            triggers: [.atLoad, .keepAlive(.restartOnFailure)], developer: "Logitech Inc.", bundleID: "com.logi.optionsplus"),
        job("com.docker.vmnetd", domain: .daemons, program: "/Library/PrivilegedHelperTools/com.docker.vmnetd",
            triggers: [.onDemand], developer: "Docker Inc", bundleID: "com.docker.docker"),
        job("com.microsoft.update.agent", domain: .allUsersAgents,
            program: "/Library/Application Support/Microsoft/MAU2.0/Microsoft AutoUpdate.app/Contents/MacOS/Microsoft AutoUpdate",
            triggers: [.interval(seconds: 7200)], developer: "Microsoft Corporation", bundleID: "com.microsoft.Word"),
        job("local.demo.backup", domain: .daemons, program: "/bin/bash",
            triggers: [.atLoad], script: "/usr/local/bin/backup-notes.sh"),
        job("com.example.sync.agent", domain: .userAgents, program: home + "/Applications/Example Sync.app/Contents/MacOS/Example Sync",
            triggers: [.atLoad], target: .notFound),
        file("local.demo.sync", definition: .unreadable(.noPermission))
    ] + (1...5).map { file("com.example.retired-helper-\($0)", definition: .placeholder) }

    static func run(dir: String, language: String) -> Never {
        _ = NSApplication.shared
        appLanguageOverride = language
        let directory = URL(fileURLWithPath: dir, isDirectory: true)
        let date = Date()
        let result = StartupScanResult(date: date, items: items, unavailableFolders: [])
        let names = ["com.google.Chrome": "Google Chrome.app", "com.logi.optionsplus": "Logi Options+.app",
                     "com.docker.docker": "Docker.app", "com.microsoft.Word": "Microsoft Word.app"]
        let full = StartupItemsStore(fixture: result, appNames: names)
        let scanning = StartupItemsStore(fixture: nil, scanning: true)
        let empty = StartupItemsStore(fixture: StartupScanResult(date: date, items: [], unavailableFolders: []))
        let issue = StartupFolderIssue(folder: folders[2], errno: EACCES)
        let incomplete = StartupItemsStore(fixture: StartupScanResult(date: date, items: [], unavailableFolders: [issue]))
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try windowPNG(StartupWindowView(store: scanning), name: "startup-scanning", in: directory)
            try windowPNG(StartupWindowView(store: full), name: "startup-list", in: directory)
            try windowPNG(StartupWindowView(store: full, scrollAnchor: .bottom), name: "startup-list-scrolled", in: directory)
            let details = StartupWindowView(store: full).overlay {
                StartupWhatIsSheet(item: google, store: full, appNames: names)
                    .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
                    .shadow(radius: 18)
            }
            try windowPNG(details, name: "startup-whatis", in: directory)
            try windowPNG(StartupWindowView(store: full, tab: .guide), name: "startup-guide", in: directory)
            try windowPNG(StartupWindowView(store: empty), name: "startup-empty", in: directory)
            try windowPNG(StartupWindowView(store: incomplete), name: "startup-incomplete", in: directory)
            try png(SystemFixtures.startupPanel(summary: StartupRules.summary(result)).fixedSize(),
                    size: nil, name: "system-row", in: directory)
            exit(0)
        } catch {
            fputs("Startup render failed: \(error)\n", stderr)
            exit(1)
        }
    }

    private static func windowPNG<V: View>(_ view: V, name: String, in directory: URL) throws {
        let size = CGSize(width: 760, height: 640)
        let content = view.frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor))
        try png(content, size: size, name: name, in: directory)
    }

    private final class SnapshotWindow: NSWindow {
        override var backingScaleFactor: CGFloat { 2 }
    }

    private enum RenderError: Error { case bitmapUnavailable(String) }

    private static func png<V: View>(_ view: V, size: CGSize?, name: String, in directory: URL) throws {
        let filename = "\(name).png"
        let host = NSHostingView(rootView: view.environment(\.colorScheme, .light).environment(\.displayScale, 2))
        if size != nil { host.sizingOptions = [] }
        let window = SnapshotWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 760, height: 640),
                                    styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        defer { window.close() }

        window.orderFrontRegardless()
        for _ in 0..<2 {
            let contentSize = size ?? host.fittingSize
            window.setContentSize(contentSize)
            host.frame = CGRect(origin: .zero, size: contentSize)
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        host.displayIfNeeded()
        let bounds = host.bounds
        let pixelsWide = Int((bounds.width * 2).rounded(.up))
        let pixelsHigh = Int((bounds.height * 2).rounded(.up))
        guard pixelsWide > 0, pixelsHigh > 0,
              let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixelsWide, pixelsHigh: pixelsHigh,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else {
            throw RenderError.bitmapUnavailable(filename)
        }
        bitmap.size = bounds.size
        host.cacheDisplay(in: bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            throw RenderError.bitmapUnavailable(filename)
        }
        try data.write(to: directory.appendingPathComponent(filename), options: .atomic)
        print("\(filename) → \(pixelsWide)×\(pixelsHigh) px")
    }
}
#endif
