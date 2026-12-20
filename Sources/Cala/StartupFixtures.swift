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

    private static func job(_ label: String, domain: StartupDomain, program: String = "/usr/bin/true", triggers: [LaunchTrigger],
                            developer: String? = nil, bundleID: String? = nil,
                            target: TargetState = .present, script: String? = nil, disabled: Bool = false,
                            signer: SignatureStatus = .notChecked) -> StartupItem {
        let definition = StartupJob(label: label, program: .absolute(program), arguments: script.map { [$0] } ?? [],
                                    triggers: triggers, disabledHint: disabled, associatedBundleIDs: bundleID.map { [$0] } ?? [])
        let signature = developer.map {
            SignatureStatus.valid(SignerIdentity(kind: .developerID, name: $0, teamID: "DEMO123456"))
        } ?? signer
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

    private static let leftover = job("com.example.OldSync.helper", domain: .userAgents,
                                      program: home + "/Applications/Old Sync.app/Contents/MacOS/Old Sync",
                                      triggers: [.atLoad], target: .notFound)

    private static let items: [StartupItem] = [
        google,
        job("com.google.GoogleUpdater.user", domain: .userAgents,
            program: home + "/Library/Google/GoogleUpdater/Current/GoogleUpdater.app/Contents/MacOS/GoogleUpdater",
            triggers: [.interval(seconds: 3600)], developer: "Google LLC", bundleID: "com.google.Chrome"),
        job("com.logi.optionsplus.helper", domain: .daemons,
            triggers: [.atLoad, .keepAlive(.always)], developer: "Logitech Inc."),
        job("com.logi.optionsplus.updater", domain: .allUsersAgents,
            program: "/Library/Application Support/Logitech.localized/LogiOptionsPlus/logioptionsplus_updater",
            triggers: [.atLoad, .keepAlive(.restartOnFailure)], developer: "Logitech Inc.", disabled: true),
        job("com.docker.vmnetd", domain: .daemons, program: "/Library/PrivilegedHelperTools/com.docker.vmnetd",
            triggers: [.onDemand], developer: "Docker Inc", bundleID: "com.docker.docker"),
        job("com.microsoft.update.check", domain: .allUsersAgents,
            program: "/Library/Application Support/Microsoft/MAU2.0/Microsoft AutoUpdate.app/Contents/MacOS/Microsoft AutoUpdate",
            triggers: [.interval(seconds: 7200)], developer: "Microsoft Corporation", bundleID: "com.microsoft.Word"),
        job("com.microsoft.update.helper", domain: .daemons, triggers: [.onDemand],
            developer: "Microsoft Corporation", bundleID: "com.microsoft.Word"),
        job("com.apple.SoftwareUpdate.check", domain: .daemons, triggers: [.launchEvents],
            signer: .valid(SignerIdentity(kind: .apple, name: "Apple", teamID: nil))),
        job("com.apple.FileProvider.sync", domain: .userAgents, triggers: [.queueDirectories(count: 1)],
            signer: .valid(SignerIdentity(kind: .apple, name: "Apple", teamID: nil))),
        job("com.example.LongRunningPhotoLibrarySynchronization.backup", domain: .userAgents,
            program: "/Volumes/Archive/Photo Sync.app/Contents/MacOS/Photo Sync",
            triggers: [.startOnMount, .watchPaths(count: 1)],
            target: .volumeUnavailable, disabled: true),
        job("local.external-index", domain: .daemons, triggers: [.watchPaths(count: 1)], target: .noAccess),
        job("local.backup-photos", domain: .userAgents, program: "/bin/bash",
            triggers: [.calendar([CalendarEntry(minute: 0, hour: 3)])], script: "/usr/local/bin/backup-photos.sh"),
        job("local.sync-notes", domain: .userAgents, triggers: [.interval(seconds: 600)], signer: .unsigned),
        job("local.refresh-catalog", domain: .daemons, triggers: [.atLoad], signer: .adHoc),
        job("local.report-health", domain: .daemons, triggers: [.interval(seconds: 86400)], signer: .unsigned),
        job("com.example.LegacyUpdater.helper", domain: .daemons, triggers: [.onDemand], signer: .invalid(-1)),
        leftover,
        job("com.example.RetiredPrinter.helper", domain: .allUsersAgents, triggers: [.atLoad], target: .notFound),
        file("local.demo.sync", definition: .unreadable(.noPermission)),
        file("com.example.retired-helper-5", definition: .incomplete(.missingProgram))
    ] + (1...4).map { file("com.example.retired-helper-\($0)", definition: .placeholder) }

    static func run(dir: String, language: String) -> Never {
        _ = NSApplication.shared
        appLanguageOverride = language
        let directory = URL(fileURLWithPath: dir, isDirectory: true)
        let date = Date()
        let result = StartupScanResult(date: date, items: items, unavailableFolders: [])
        let names = ["com.google.Chrome": "Google Chrome.app",
                     "com.docker.docker": "Docker.app", "com.microsoft.Word": "Microsoft Word.app"]
        let icons: [StartupGroupKey: NSImage] = [
            .app("com.docker.docker"): appIcon(symbol: "shippingbox.fill", tint: .systemBlue),
            .app("com.google.Chrome"): appIcon(symbol: "globe", tint: .systemIndigo),
            .app("com.microsoft.Word"): appIcon(symbol: "doc.text.fill", tint: .systemTeal)
        ]
        let measured: [String: StartupLiveState] = [
            "com.google.GoogleUpdater.wake": .running(memoryBytes: 180 * 1024 * 1024, cpuPercent: 2, processCount: 2),
            "com.docker.vmnetd": .running(memoryBytes: nil, cpuPercent: nil, processCount: 1),
            "com.microsoft.update.check": .running(memoryBytes: 84 * 1024 * 1024, cpuPercent: 0.4, processCount: 1),
            "com.logi.optionsplus.helper": .running(memoryBytes: 1088 * 1024 * 1024, cpuPercent: 1.2, processCount: 1)
        ]
        let liveStates = Dictionary(uniqueKeysWithValues: items.map { item -> (String, StartupLiveState) in
            guard case .job(let job) = item.definition, item.target == .present, item.interpreter == nil else {
                return (item.id, .unknown)
            }
            return (item.id, measured[job.label, default: .notRunning])
        })
        let full = StartupItemsStore(fixture: result, appNames: names, icons: icons, liveStates: liveStates)
        let scanning = StartupItemsStore(fixture: nil, scanning: true)
        let empty = StartupItemsStore(fixture: StartupScanResult(date: date, items: [], unavailableFolders: []))
        let issues = folders.map { StartupFolderIssue(folder: $0, errno: EACCES) }
        let incomplete = StartupItemsStore(fixture: StartupScanResult(date: date, items: [google], unavailableFolders: [issues[2]]),
                                           appNames: names, icons: icons)
        let incompleteEmpty = StartupItemsStore(fixture: StartupScanResult(date: date, items: [], unavailableFolders: [issues[2]]))
        let failed = StartupItemsStore(fixture: StartupScanResult(date: date, items: [], unavailableFolders: issues))
        let diskItems = items.filter { $0.target == .volumeUnavailable }
        let diskOnly = StartupItemsStore(fixture: StartupScanResult(date: date, items: diskItems, unavailableFolders: []))
        let scriptItems = items.filter { $0.interpreter != nil }
        let scriptOnly = StartupItemsStore(fixture: StartupScanResult(date: date, items: scriptItems, unavailableFolders: []))
        let minimum = StartupWindowController.minimumContentSize
        let narrow = CGSize(width: 720, height: 660)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let states = [("list", full), ("scanning", scanning), ("empty", empty), ("incomplete", incomplete),
                          ("incomplete-empty", incompleteEmpty), ("allfailed", failed)]
            for (name, store) in states {
                try windowPNG(StartupWindowView(store: store, focusList: false), name: "startup-" + name, in: directory)
            }
            try windowPNG(StartupWindowView(store: full, scrollAnchor: .bottom, focusList: false),
                          name: "startup-list-bottom", in: directory)
            try windowPNG(StartupWindowView(store: full, scrollAnchor: .bottom, focusList: false),
                          name: "startup-list-bottom-dark", in: directory, scheme: .dark)
            try windowPNG(StartupWindowView(store: full, selected: google.id, focusList: false),
                          name: "startup-inspector", in: directory)
            try windowPNG(StartupWindowView(store: full,
                                            selected: plist("com.docker.vmnetd", domain: .daemons), focusList: false),
                          size: narrow, name: "startup-inspector-unmeasured", in: directory)
            try windowPNG(StartupWindowView(store: full, selected: leftover.id, scrollAnchor: .bottom, focusList: false),
                          name: "startup-inspector-leftover", in: directory)
            try windowPNG(StartupWindowView(store: scriptOnly, selected: scriptItems.first?.id, focusList: false),
                          name: "startup-inspector-script", in: directory)
            try windowPNG(StartupWindowView(store: full, selected: google.id, technicalExpanded: true, focusList: false),
                          name: "startup-inspector-tech", in: directory)
            try windowPNG(StartupWindowView(store: full, otherExpanded: true, scrollAnchor: .bottom, focusList: false),
                          name: "startup-other-files", in: directory)
            try windowPNG(StartupWindowView(store: full, selected: google.id, focusList: false),
                          size: minimum, name: "startup-narrow", in: directory)
            try windowPNG(StartupWindowView(store: diskOnly, selected: diskItems.first?.id, focusList: false),
                          size: minimum, name: "startup-narrow-rows", in: directory)
            try windowPNG(StartupWindowView(store: diskOnly, selected: diskItems.first?.id, focusList: false),
                          size: narrow, name: "startup-720-rows", in: directory)
            try windowPNG(StartupWindowView(store: full, selected: google.id, focusList: false),
                          name: "startup-inspector-dark", in: directory, scheme: .dark)
            try windowPNG(StartupWindowView(store: full, focusList: false),
                          name: "startup-list-dark", in: directory, scheme: .dark)
            let stale = Calendar.current.date(from: DateComponents(year: 2026, month: 9, day: 19))!
            let later = Calendar.current.date(byAdding: .day, value: 8, to: stale)!
            let rows: [(String, StartupScanSummary?, Date)] = [
                ("never", nil, date),
                ("count", StartupRules.summary(result), date),
                ("none", .init(date: date, configurations: 0, placeholders: 0, unreadable: 0, complete: true), date),
                ("atleast", .init(date: date, configurations: 16, placeholders: 0, unreadable: 0, complete: false), date),
                ("stale", .init(date: stale, configurations: 128, placeholders: 0, unreadable: 0, complete: false), later)
            ]
            for (name, summary, now) in rows {
                try png(SystemFixtures.startupPanel(summary: summary, now: now).fixedSize(),
                        size: nil, name: "system-row-" + name, in: directory)
            }
            exit(0)
        } catch {
            fputs("Startup render failed: \(error)\n", stderr)
            exit(1)
        }
    }

    private static func appIcon(symbol: String, tint: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 64, height: 64), flipped: false) { bounds in
            let tile = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 14, yRadius: 14)
            let highlight = tint.blended(withFraction: 0.28, of: .white) ?? tint
            if let gradient = NSGradient(starting: tint, ending: highlight) {
                gradient.draw(in: tile, angle: 90)
            } else {
                tint.setFill()
                tile.fill()
            }
            let configuration = NSImage.SymbolConfiguration(paletteColors: [.white])
            NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(configuration)?
                .draw(in: bounds.insetBy(dx: 15, dy: 15))
            return true
        }
    }

    private static func windowPNG<V: View>(_ view: V, size: CGSize = CGSize(width: 900, height: 660),
                                           name: String, in directory: URL, scheme: ColorScheme = .light) throws {
        try png(view.frame(width: size.width, height: size.height), size: size, name: name, in: directory, scheme: scheme)
    }

    private final class SnapshotWindow: NSWindow {
        override var backingScaleFactor: CGFloat { 2 }
    }

    private enum RenderError: Error { case bitmapUnavailable(String) }

    private static func png<V: View>(_ view: V, size: CGSize?, name: String, in directory: URL, scheme: ColorScheme = .light) throws {
        let filename = "\(name).png"
        let host = NSHostingView(rootView: view.environment(\.colorScheme, scheme).environment(\.displayScale, 2))
        if size != nil { host.sizingOptions = [] }
        let window = SnapshotWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 760, height: 640),
                                    styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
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
