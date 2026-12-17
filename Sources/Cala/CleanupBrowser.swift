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
            CleanupFocusReturnWatcher.expectRelaunch(url)
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        }
    }
}

/// The one focus guard of the current deletion (see `CleanupFocusReturn`). Main thread only.
/// `activates = false` only stops Launch Services from activating a relaunched browser, which still activates
/// itself when its session restores, a moment after the result is on screen.
final class CleanupFocusReturnWatcher {
    private static var current: CleanupFocusReturnWatcher?
    private var state: CleanupFocusReturn
    private var observers: [NSObjectProtocol] = []

    private init(calaWasActive: Bool) {
        state = CleanupFocusReturn(calaWasActive: calaWasActive)
    }

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// Call when a deletion starts. Replaces any guard left from an earlier deletion.
    static func beginOperation() {
        current?.stop()
        let watcher = CleanupFocusReturnWatcher(calaWasActive: NSApp.isActive)
        current = watcher
        watcher.start()
    }

    static func expectRelaunch(_ url: URL) {
        guard let watcher = current else { return }
        watcher.state.expectRelaunch(url.resolvingSymlinksInPath().path, now: now)
        watcher.scheduleExpiry()
    }

    /// The owner is reading the result: another app that grabs the focus on its own is taken back from once.
    static func resultShown() {
        guard let watcher = current else { return }
        watcher.state.resultShown(calaIsActive: NSApp.isActive, now: now)
        if watcher.state.isExpired(now: now) { return watcher.stop() }
        watcher.scheduleExpiry()
    }

    /// Seconds since the owner last clicked, typed, scrolled or used a trackpad gesture.
    static func secondsSinceUserInput() -> TimeInterval {
        let types: [CGEventType] = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .flagsChanged, .scrollWheel,
                                    CGEventType(rawValue: 29) ?? .scrollWheel]   // 29: trackpad gesture
        return types.map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? .infinity
    }

    private func start() {
        guard !state.isExpired(now: Self.now) else { return stop() }
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil,
                                            queue: .main) { [weak self] note in
            guard let self, let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
            switch self.state.activation(of: app.bundleURL?.resolvingSymlinksInPath().path,
                                         secondsSinceUserInput: Self.secondsSinceUserInput(), now: Self.now) {
            case .ignore: return
            case .cancel: self.stop()
            case .restore:
                if !CleanupWindowController.shared.bringToFront() { self.state.cancel() }
                self.stop()
            }
        })
        observers.append(center.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil,
                                            queue: .main) { [weak self] _ in
            self?.state.cancel()
            self?.stop()
        })
    }

    private func scheduleExpiry() {
        DispatchQueue.main.asyncAfter(deadline: .now() + CleanupFocusReturn.window + 1) { [weak self] in
            guard let self, self.state.isExpired(now: Self.now) else { return }
            self.stop()
        }
    }

    private func stop() {
        observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        observers = []
        if Self.current === self { Self.current = nil }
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
        if let urls = requested[key] {
            if isRunning(row, ctx) { return .blocked(.opened) }
            noteClosed(urls)
            return .closed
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
                noteClosed(urls)   // Only now is the exit confirmed; before this it was just a quit request.
                return .closed
            }
            if ProcessInfo.processInfo.systemUptime >= deadline {
                blocked[key] = .timedOut
                return .blocked(.timedOut)
            }
            Thread.sleep(forTimeInterval: 0.1)
        } while true
    }

    private func noteClosed(_ urls: [URL]) {
        for url in urls { CleanupHistory.activeRun?.noteClosedApp(url.deletingPathExtension().lastPathComponent) }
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
            CleanupHistory.activeRun?.noteReopenedApp(url.deletingPathExtension().lastPathComponent)
        }
        requested.removeAll()
        blocked.removeAll()
    }
}
