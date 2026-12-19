import AppKit
import Combine

@MainActor
final class StartupItemsStore: ObservableObject {
    static let shared = StartupItemsStore()

    struct PublishedInventory {
        let inventory: StartupInventory
        let appNames: [String: String]
    }

    private final class AppNameLookup {
        var remaining: ArraySlice<String>
        var names: [String: String] = [:]

        init(_ bundleIDs: [String]) { remaining = bundleIDs[...] }
    }

    @Published private(set) var summary: StartupScanSummary?
    @Published private(set) var publishedInventory: PublishedInventory?
    @Published private(set) var scanning = false

    private let summaryQueue = DispatchQueue(label: "local.cala.startup-summary", qos: .utility)
    private var requestedSummary = false
    private var generation = 0

    private init() {}

    #if DEBUG
    init(fixture result: StartupScanResult?, scanning: Bool = false, appNames: [String: String] = [:]) {
        publishedInventory = result.map { PublishedInventory(inventory: StartupInventory($0), appNames: appNames) }
        self.scanning = scanning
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
            let inventory = StartupInventory(scanned)
            DispatchQueue.main.async { [weak self] in
                guard let self, token == self.generation else { return }
                self.summary = summary
                self.summaryQueue.async { Self.summaryFile.save(summary) }
                self.resolveAppNames(inventory, lookup: AppNameLookup(inventory.bundleIDs), token: token)
            }
        }
    }

    private func resolveAppNames(_ inventory: StartupInventory, lookup: AppNameLookup, token: Int) {
        guard token == generation else { return }
        let batch = lookup.remaining.prefix(4)
        for id in batch {
            lookup.names[id] = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)?.lastPathComponent
        }
        lookup.remaining = lookup.remaining.dropFirst(batch.count)
        if lookup.remaining.isEmpty {
            publishedInventory = PublishedInventory(inventory: inventory, appNames: lookup.names)
            scanning = false
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(1)) { [weak self] in
                self?.resolveAppNames(inventory, lookup: lookup, token: token)
            }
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
    func openActivityMonitor() { SystemAdvice.openActivityMonitor() }

    func openConsole() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Console.app", isDirectory: true))
    }
}
