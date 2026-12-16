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
            let watcher = CleanupFocusReturnWatcher(relaunched: url, calaWasActive: NSApp.isActive)
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            NSWorkspace.shared.openApplication(at: url, configuration: configuration)
            watcher.start()
        }
    }
}

/// Takes the focus back once, if another app pushes Cala's cleanup window behind it. Two uses:
/// - after a browser relaunch: `activates = false` only stops Launch Services from activating the browser, which
///   still activates itself when its session restores, a moment after the result is on screen;
/// - after a deletion finishes (`relaunched` nil): any other app that activates by itself while the owner reads
///   the result, with no click, key or gesture just before.
final class CleanupFocusReturnWatcher {
    private var state: CleanupFocusReturn
    private let path: String?
    private var observer: NSObjectProtocol?

    init(relaunched url: URL?, calaWasActive: Bool) {
        path = url?.resolvingSymlinksInPath().path
        state = CleanupFocusReturn(calaWasActive: calaWasActive, launchedAt: ProcessInfo.processInfo.systemUptime)
    }

    /// Seconds since the owner last clicked, typed, scrolled or used a trackpad gesture.
    static func secondsSinceUserInput() -> TimeInterval {
        let types: [CGEventType] = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .flagsChanged, .scrollWheel,
                                    CGEventType(rawValue: 29) ?? .scrollWheel]   // 29: trackpad gesture
        return types.map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? .infinity
    }

    func start() {
        guard !state.isExpired(now: state.launchedAt) else { return }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
            let candidate = path.map { app.bundleURL?.resolvingSymlinksInPath().path == $0 } ?? true
            let input = path == nil ? Self.secondsSinceUserInput() : .infinity
            if state.shouldRestore(activatedIsRelaunched: candidate, secondsSinceUserInput: input,
                                   now: ProcessInfo.processInfo.systemUptime) {
                CleanupWindowController.shared.bringToFront()
                stop()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + CleanupFocusReturn.window + 1) { [self] in stop() }
    }

    private func stop() {
        if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        observer = nil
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
