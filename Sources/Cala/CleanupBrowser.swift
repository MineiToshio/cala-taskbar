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
        let watcher = CleanupFocusReturnWatcher(calaWasActive: NSApp?.isActive ?? false)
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
///
/// A browser with a lot open can need more than half a minute to quit, and one that asks about unsaved work waits
/// for the owner. It is never forced: a browser that has not finished is kept, and can be tried again.
/// 1. `beginQuitting` before the first row, so browsers close while other rows are deleted.
/// 2. `prepare` for each browser row, best after the others. It waits for the rest of the time limit.
/// 3. `waitForLateQuits` after the last row. The rows it names answered `.timedOut` and can be prepared again.
/// 4. `reopen` at the very end.
final class CleanupBrowserSession: BrowserCleanupHandling {
    private enum State {
        /// The request was accepted. The browser may still be running.
        case quitting([URL], deadline: TimeInterval)
        case closed([URL])
        /// Final for this run: it was not approved, it refused to quit, or somebody opened it again.
        case blocked(BrowserCleanupIssue.Reason, [URL])

        var urls: [URL] {
            switch self {
            case .quitting(let urls, _), .closed(let urls), .blocked(_, let urls): return urls
            }
        }
    }

    private let controller: BrowserAppController
    private let approved: Set<String>
    private let timeout: TimeInterval
    private let clock: () -> TimeInterval
    private let sleep: (TimeInterval) -> Void
    private var states: [String: State] = [:]
    /// Called about once per second on the cleanup worker, with the browser that is still closing.
    var onWaiting: ((_ name: String, _ elapsed: TimeInterval) -> Void)?
    /// Ends the wait early, for example when the owner cancels. The browser row is then kept as `.timedOut`.
    var stopWaiting: () -> Bool = { false }

    init(approved: Set<String>, controller: BrowserAppController, timeout: TimeInterval = 120,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         sleep: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) {
        self.approved = approved
        self.controller = controller
        self.timeout = timeout
        self.clock = clock
        self.sleep = sleep
    }

    /// Asks every approved browser in `rows` that is open to quit, and returns without waiting.
    func beginQuitting(_ rows: [CleanupRow], _ ctx: CleanupContext) {
        for row in rows where row.source == .browsers { _ = start(row, ctx) }
    }

    func prepare(_ row: CleanupRow, _ ctx: CleanupContext) -> BrowserPreparation {
        guard let key = row.requiresClosedApps.first else { return .alreadyIdle }
        switch start(row, ctx) {
        case nil: return .alreadyIdle
        case .blocked(let reason, _): return .blocked(reason)
        case .closed(let urls):
            if isRunning(row, ctx) { return .blocked(.opened) }
            noteClosed(urls)
            return .closed
        case .quitting(let urls, let deadline):
            guard wait(for: row, key, urls, until: deadline, ctx) else { return .blocked(.timedOut) }
            noteClosed(urls)
            return .closed
        }
    }

    /// Gives the browsers of `rows` that did not quit in time one more bounded wait, all of them together.
    /// Returns the rows whose browser has now quit: prepare and perform those again. The rest stay `.timedOut`.
    func waitForLateQuits(_ rows: [CleanupRow], _ ctx: CleanupContext, atMost limit: TimeInterval = 60) -> [CleanupRow] {
        let deadline = clock() + limit
        return rows.filter { row in
            guard let key = row.requiresClosedApps.first, let state = states[key] else { return false }
            switch state {
            case .closed: return true
            case .blocked: return false
            case .quitting(let urls, _): return wait(for: row, key, urls, until: deadline, ctx)
            }
        }
    }

    /// Nil when the browser is not open and was not closed by Cala.
    private func start(_ row: CleanupRow, _ ctx: CleanupContext) -> State? {
        guard let key = row.requiresClosedApps.first else { return nil }
        if let state = states[key] { return state }
        let apps = ctx.refreshRunningApps()
        guard row.appBlockReason(apps) != nil else { return nil }
        let ids = row.openBrowserIDs(apps)
        let state: State
        if ids.isEmpty || !ids.isSubset(of: approved) {
            state = .blocked(.opened, [])
        } else {
            let deadline = clock() + timeout
            let urls = controller.requestQuit(bundleIDs: ids)
            state = urls.isEmpty ? .blocked(.quitFailed, []) : .quitting(urls, deadline: deadline)
        }
        states[key] = state
        return state
    }

    /// Helpers can outlive the application, so its processes must be gone too. Always looks at least once.
    private func wait(for row: CleanupRow, _ key: String, _ urls: [URL], until deadline: TimeInterval, _ ctx: CleanupContext) -> Bool {
        let began = clock()
        var told = -TimeInterval.infinity
        while true {
            if row.appBlockReason(ctx.refreshRunningApps()) == nil, !controller.hasProcesses(in: urls) {
                states[key] = .closed(urls)   // Only now is the exit confirmed; before this it was just a quit request.
                return true
            }
            let now = clock()
            if now >= deadline || stopWaiting() || ctx.isCancelled() { return false }
            if now - told >= 1 {
                told = now
                onWaiting?(row.title, now - began)
                ctx.deletionProgress?(.phase(.checking))
            }
            sleep(0.1)
        }
    }

    private func noteClosed(_ urls: [URL]) {
        for url in urls { CleanupHistory.activeRun?.noteClosedApp(url.deletingPathExtension().lastPathComponent) }
    }

    func isRunning(_ row: CleanupRow, _ ctx: CleanupContext) -> Bool {
        guard let key = row.requiresClosedApps.first else { return row.appBlockReason(ctx.refreshRunningApps()) != nil }
        let state = states[key]
        switch state {
        case .blocked, .quitting: return true
        case .closed, nil: break
        }
        let urls = state?.urls ?? []
        let running = row.appBlockReason(ctx.refreshRunningApps()) != nil || (!urls.isEmpty && controller.hasProcesses(in: urls))
        if running { states[key] = .blocked(.opened, urls) }
        return running
    }

    func reopen() {
        for url in Set(states.values.flatMap(\.urls)) where !controller.hasProcesses(in: [url]) {
            controller.reopen(url)
            CleanupHistory.activeRun?.noteReopenedApp(url.deletingPathExtension().lastPathComponent)
        }
        states.removeAll()
    }
}
