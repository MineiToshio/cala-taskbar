import AppKit
import Combine

@MainActor
final class StartupItemsStore: ObservableObject {
    static let shared = StartupItemsStore()

    struct PublishedInventory {
        let result: StartupScanResult
        let presentation: StartupPresentation
        let appNames: [String: String]
        let icons: [StartupGroupKey: NSImage]
    }

    private final class AppLookup {
        var remaining: ArraySlice<AssociatedApp>
        let mountedVolumes: Set<String>
        var names: [String: String] = [:]
        var keys: [String: String] = [:]
        var icons: [StartupGroupKey: NSImage] = [:]

        init(_ items: [StartupItem], mountedVolumes: Set<String>) {
            self.mountedVolumes = mountedVolumes
            var seen: Set<String> = []
            remaining = items.compactMap { item in
                switch item.associatedApp {
                case .enclosingBundle(let path, _) where item.target == .present:
                    return seen.insert(path).inserted ? item.associatedApp : nil
                case .bundleID(let id):
                    return seen.insert(id).inserted ? item.associatedApp : nil
                default: return nil
                }
            }[...]
        }
    }

    @Published private(set) var summary: StartupScanSummary?
    @Published private(set) var publishedInventory: PublishedInventory?
    @Published private(set) var scanning = false
    @Published private(set) var liveStates: [String: StartupLiveState] = [:]

    private let summaryQueue = DispatchQueue(label: "local.cala.startup-summary", qos: .utility)
    private let liveQueue = DispatchQueue(label: "local.cala.startup-live", qos: .utility)
    private var requestedSummary = false
    private var generation = 0
    private var liveVisible = false
    private var liveCancellation: ModuleCancellation?

    private init() {}

    #if DEBUG
    init(fixture result: StartupScanResult?, scanning: Bool = false, appNames: [String: String] = [:],
         icons: [StartupGroupKey: NSImage] = [:], liveStates: [String: StartupLiveState] = [:]) {
        publishedInventory = result.map {
            PublishedInventory(result: $0, presentation: StartupPresentation($0, appNames: appNames),
                               appNames: appNames, icons: icons)
        }
        self.scanning = scanning
        self.liveStates = liveStates
    }
    #endif

    private nonisolated static var summaryFile: StartupSummaryFile {
        StartupSummaryFile(directory: NSHomeDirectory() + "/Library/Application Support/Cala")
    }

    func loadSummaryIfNeeded() {
        guard !requestedSummary, summary == nil else { return }
        requestedSummary = true
        summaryQueue.async { [weak self] in
            guard let saved = Self.summaryFile.load() else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.summary == nil else { return }
                self.summary = saved
            }
        }
    }

    func scan() {
        guard !scanning else { return }
        generation += 1
        let token = generation
        scanning = true

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let scanner = StartupScanner(folders: StartupRules.standardFolders(home: NSHomeDirectory()),
                                         signature: StartupSigning.status(forExecutableAt:))
            let scanned = scanner.scan()
            let summary = StartupRules.summary(scanned)
            let mounts = StartupScanner.mountedVolumes()
            DispatchQueue.main.async { [weak self] in
                guard let self, token == self.generation else { return }
                self.summary = summary
                self.summaryQueue.async { Self.summaryFile.save(summary) }
                self.resolveAppNames(scanned, lookup: AppLookup(scanned.items, mountedVolumes: mounts), token: token)
            }
        }
    }

    private func resolveAppNames(_ result: StartupScanResult, lookup: AppLookup, token: Int) {
        guard token == generation else { return }
        let batch = lookup.remaining.prefix(4)
        for app in batch {
            let key: String
            let path: String
            switch app {
            case .bundleID(let id):
                guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { continue }
                key = id
                path = url.path
                lookup.names[id] = url.lastPathComponent
            case .enclosingBundle(let bundle, let name):
                key = bundle
                path = bundle
                lookup.names[bundle] = name
            case .none: continue
            }
            guard let safePath = StartupRules.iconBundlePath(path, mountedVolumes: lookup.mountedVolumes,
                                                             fs: DarwinFileProbe(), home: NSHomeDirectory()) else { continue }
            lookup.keys[key] = safePath
            let group = StartupGroupKey.app(safePath)
            if lookup.icons[group] == nil {
                let icon = NSWorkspace.shared.icon(forFile: safePath)
                icon.size = NSSize(width: 64, height: 64)
                lookup.icons[group] = icon
            }
        }
        lookup.remaining = lookup.remaining.dropFirst(batch.count)
        if lookup.remaining.isEmpty {
            let presentation = StartupPresentation(result, appNames: lookup.names, appKeys: lookup.keys)
            publishedInventory = PublishedInventory(result: result, presentation: presentation,
                                                    appNames: lookup.names, icons: lookup.icons)
            scanning = false
            restartLiveSampling()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(1)) { [weak self] in
                self?.resolveAppNames(result, lookup: lookup, token: token)
            }
        }
    }

    func setLiveVisible(_ visible: Bool) {
        guard liveVisible != visible else { return }
        liveVisible = visible
        restartLiveSampling()
    }

    private func restartLiveSampling() {
        liveCancellation?.cancel()
        liveCancellation = nil
        if !liveStates.isEmpty { liveStates = [:] }
        guard liveVisible, let inventory = publishedInventory else { return }
        let matcher = StartupLiveMatcher(inventory.result.items)
        guard !matcher.visible.isEmpty else { return }
        let cancellation = ModuleCancellation()
        liveCancellation = cancellation
        StartupLiveSampler.schedule(on: liveQueue, matcher: matcher, cancel: cancellation) { [weak self] states in
            guard let self, self.liveCancellation === cancellation, self.liveStates != states else { return }
            self.liveStates = states
        }
    }

    func reveal(_ item: StartupItem, unavailable: @escaping @MainActor () -> Void) {
        guard item.canReveal else { unavailable(); return }
        DispatchQueue.global(qos: .userInitiated).async {
            let selection = StartupDisk.finderURL(for: item.plistPath)
            DispatchQueue.main.async {
                guard let selection else { unavailable(); return }
                NSWorkspace.shared.activateFileViewerSelecting([selection])
            }
        }
    }

    func openLoginItemsSettings() { LoginItem.openSystemSettings() }
}
