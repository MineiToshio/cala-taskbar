import AppKit
import Darwin

protocol BrowserAppController {
    /// Only include application URLs for which the quit request was accepted.
    func requestQuit(bundleIDs: Set<String>) -> [URL]
    func hasProcesses(in bundles: [URL]) -> Bool
    func reopen(_ url: URL)
}

struct WorkspaceBrowserController: BrowserAppController {
    func requestQuit(bundleIDs: Set<String>) -> [URL] {
        DispatchQueue.main.sync {
            NSWorkspace.shared.runningApplications.compactMap { app in
                guard let id = app.bundleIdentifier?.lowercased(), bundleIDs.contains(id),
                      let url = app.bundleURL, !app.isTerminated, app.terminate() else { return nil }
                return url
            }
        }
    }

    // Browser helpers may outlive the application registered with Launch Services.
    func hasProcesses(in bundles: [URL]) -> Bool {
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { return true }
        var pids = [pid_t](repeating: 0, count: Int(estimate) + 128)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard count > 0, count < pids.count else { return true }
        let prefixes = bundles.map { $0.resolvingSymlinksInPath().path + "/" }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        for pid in pids.prefix(Int(count)) where pid > 0 {
            guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { continue }
            let path = String(cString: buffer)
            if prefixes.contains(where: path.hasPrefix) { return true }
        }
        return false
    }

    func reopen(_ url: URL) {
        DispatchQueue.main.async {
            NSWorkspace.shared.openApplication(at: url, configuration: .init())
        }
    }
}

extension CleanupRow {
    func openBrowserIDs(_ apps: [RunningAppInfo]) -> Set<String> {
        guard source == .browsers else { return [] }
        let allowed = Set(requiresClosedApps.map { $0.lowercased() })
        return Set(apps.compactMap { $0.bundleID?.lowercased() }).intersection(allowed)
    }
}

/// One consent snapshot and at most one quit/reopen cycle per browser across profiles.
/// Used on the cleanup worker, after the engine validates the discovery generation.
final class CleanupBrowserSession: BrowserCleanupHandling {
    private let controller: BrowserAppController
    private let approved: Set<String>
    private let timeout: TimeInterval
    private var attempted = Set<String>()
    private var closed: [String: [URL]] = [:]

    init(approved: Set<String>, controller: BrowserAppController, timeout: TimeInterval = 10) {
        self.approved = approved
        self.controller = controller
        self.timeout = timeout
    }

    func prepare(_ row: CleanupRow, _ ctx: CleanupContext) -> BrowserPreparation {
        guard let key = row.requiresClosedApps.first else { return .skip }
        if !attempted.insert(key).inserted {
            return closed[key] == nil ? .skip : .closed
        }
        let apps = ctx.refreshRunningApps()
        if row.appBlockReason(apps) == nil {
            attempted.remove(key)
            return .alreadyIdle
        }
        let ids = row.openBrowserIDs(apps)
        guard !ids.isEmpty, ids.isSubset(of: approved) else { return .skip }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let urls = controller.requestQuit(bundleIDs: ids)
        guard !urls.isEmpty else { return .skip }
        repeat {
            if row.appBlockReason(ctx.refreshRunningApps()) == nil && !controller.hasProcesses(in: urls) {
                closed[key] = urls
                return .closed
            }
            if ProcessInfo.processInfo.systemUptime >= deadline { return .skip }
            Thread.sleep(forTimeInterval: 0.1)
        } while true
    }

    func reopen() {
        for url in Set(closed.values.flatMap({ $0 })) { controller.reopen(url) }
        closed.removeAll()
    }
}
