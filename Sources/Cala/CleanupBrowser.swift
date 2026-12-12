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
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            NSWorkspace.shared.openApplication(at: url, configuration: configuration)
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
    private var requested: [String: [URL]] = [:]
    private var blocked: [String: BrowserCleanupIssue.Reason] = [:]

    init(approved: Set<String>, controller: BrowserAppController, timeout: TimeInterval = 10) {
        self.approved = approved
        self.controller = controller
        self.timeout = timeout
    }

    func prepare(_ row: CleanupRow, _ ctx: CleanupContext) -> BrowserPreparation {
        guard let key = row.requiresClosedApps.first else { return .alreadyIdle }
        if let reason = blocked[key] { return .blocked(reason) }
        if requested[key] != nil {
            return isRunning(row, ctx) ? .blocked(.opened) : .closed
        }
        let apps = ctx.refreshRunningApps()
        guard row.appBlockReason(apps) != nil else { return .alreadyIdle }
        let ids = row.openBrowserIDs(apps)
        guard !ids.isEmpty, ids.isSubset(of: approved) else {
            blocked[key] = .opened
            return .blocked(.opened)
        }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let urls = controller.requestQuit(bundleIDs: ids)
        guard !urls.isEmpty else {
            blocked[key] = .quitFailed
            return .blocked(.quitFailed)
        }
        requested[key] = urls
        repeat {
            if row.appBlockReason(ctx.refreshRunningApps()) == nil && !controller.hasProcesses(in: urls) {
                return .closed
            }
            if ProcessInfo.processInfo.systemUptime >= deadline {
                blocked[key] = .timedOut
                return .blocked(.timedOut)
            }
            Thread.sleep(forTimeInterval: 0.1)
        } while true
    }

    func isRunning(_ row: CleanupRow, _ ctx: CleanupContext) -> Bool {
        guard let key = row.requiresClosedApps.first else { return row.appBlockReason(ctx.refreshRunningApps()) != nil }
        if blocked[key] != nil { return true }
        let running = row.appBlockReason(ctx.refreshRunningApps()) != nil
            || (requested[key].map { controller.hasProcesses(in: $0) } ?? false)
        if running { blocked[key] = .opened }
        return running
    }

    func reopen() {
        for url in Set(requested.values.flatMap({ $0 })) where !controller.hasProcesses(in: [url]) {
            controller.reopen(url)
        }
        requested.removeAll()
        blocked.removeAll()
    }
}
