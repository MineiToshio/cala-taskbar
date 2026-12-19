import AppKit
import Combine

@MainActor
final class StartupItemsStore: ObservableObject {
    static let shared = StartupItemsStore()

    @Published private(set) var summary: StartupScanSummary?
    @Published private(set) var result: StartupScanResult?
    @Published private(set) var scanning = false

    private let summaryQueue = DispatchQueue(label: "local.cala.startup-summary", qos: .utility)
    private var requestedSummary = false
    private var generation = 0

    private init() {}

    private nonisolated static var summaryURL: URL {
        AppPaths.supportDirectory.appendingPathComponent("startup-last-scan.json")
    }

    func loadSummaryIfNeeded() {
        guard !requestedSummary, summary == nil else { return }
        requestedSummary = true
        summaryQueue.async { [weak self] in
            guard let data = try? Data(contentsOf: Self.summaryURL),
                  let saved = StartupRules.decodeSummary(data) else { return }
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
            DispatchQueue.main.async { [weak self] in
                self?.publish(scanned, summary: summary, token: token)
            }
        }
    }

    private func publish(_ scanned: StartupScanResult, summary: StartupScanSummary, token: Int) {
        guard token == generation else { return }
        var appNames: [String: String] = [:]
        var missingAppIDs: Set<String> = []
        let items = scanned.items.map { scannedItem in
            var item = scannedItem
            if case .bundleID(let id) = item.associatedApp, !missingAppIDs.contains(id) {
                if let name = appNames[id] {
                    item.associatedAppName = name
                } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                    let name = url.lastPathComponent
                    appNames[id] = name
                    item.associatedAppName = name
                } else {
                    missingAppIDs.insert(id)
                }
            }
            return item
        }

        // Serialize writes so that an older summary cannot overwrite a newer one.
        summaryQueue.async {
            try? StartupRules.encodeSummary(summary).write(to: Self.summaryURL, options: .atomic)
        }
        self.summary = summary
        result = StartupScanResult(date: scanned.date, items: items, unavailableFolders: scanned.unavailableFolders)
        scanning = false
    }

    func reveal(_ item: StartupItem) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.plistPath)])
    }

    func openLoginItemsSettings() { LoginItem.openSystemSettings() }
    func openActivityMonitor() { SystemAdvice.openActivityMonitor() }

    func openConsole() {
        let consoleApp = URL(fileURLWithPath: "/System/Applications/Utilities/Console.app")
        NSWorkspace.shared.open(consoleApp)
    }
}
