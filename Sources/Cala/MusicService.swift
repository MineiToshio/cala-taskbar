import AppKit
import Combine

@MainActor
final class MusicService: ObservableObject {
    static let shared = MusicService()

    struct Snapshot: Equatable {
        var active: MusicPlayer?
        var available: [MusicSource] = []
        var enabled = Set(MusicSource.allCases)
        var overrideSource: MusicSource?
        var issues: [MusicIssue] = []
    }

    @Published private(set) var snapshot = Snapshot()
    @Published private(set) var acting = false

    private let queue = DispatchQueue(label: "local.cala.music", qos: .utility)
    private let workspace = NSWorkspace.shared
    private var cancellation: ModuleCancellation?
    private var configObserver: AnyCancellable?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var enabled = Set(MusicSource.allCases)
    private var apps: [MusicApp: pid_t] = [:]
    private var selection = MusicSelection()
    private var players: [MusicPlayer] = []
    private var issues: [MusicIssue] = []
    private var actionIssue: (endpoint: MusicEndpoint, issue: MusicIssue)?
    private var scanning = false
    private var discovering = false
    private var wasVisible = false
    private var nextPoll: TimeInterval = 0

    func start(store: ConfigStore) {
        guard cancellation == nil else { return }
        cancellation = ModuleCancellation()
        enabled = Self.sources(in: store.config)
        syncApps()
        configObserver = store.$config.map(Self.sources).removeDuplicates().dropFirst()
            .receive(on: DispatchQueue.main).sink { [weak self] sources in
                self?.setEnabled(sources)
            }
        workspaceObservers = [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification]
            .map { name in
                workspace.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                    guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                          let identifier = app.bundleIdentifier, MusicApp(rawValue: identifier) != nil else { return }
                    MainActor.assumeIsolated { self?.syncApps() }
                }
            }
    }

    func stop() {
        cancellation?.cancel()
        cancellation = nil
        configObserver?.cancel()
        configObserver = nil
        workspaceObservers.forEach { workspace.notificationCenter.removeObserver($0) }
        workspaceObservers = []
        apps = [:]
        players = []
        issues = []
        actionIssue = nil
        wasVisible = false
        discovering = false
        nextPoll = 0
        // Keep playback history if the user shows the widget again this session.
        selection.select(nil)
        selection.update([])
        publish()
    }

    private static func sources(in config: Config) -> Set<MusicSource> {
        var sources = Set<MusicSource>()
        if config.musicSpotifyEnabled { sources.insert(.spotify) }
        if config.musicYouTubeEnabled { sources.insert(.youtubeMusic) }
        return sources
    }

    private func setEnabled(_ sources: Set<MusicSource>) {
        guard cancellation != nil, enabled != sources else { return }
        cancellation?.cancel()
        cancellation = ModuleCancellation()
        enabled = sources
        syncApps()
    }

    private func syncApps() {
        guard cancellation != nil else { return }
        let previous = apps
        apps = [:]
        for app in workspace.runningApplications where !app.isTerminated {
            guard let identifier = app.bundleIdentifier, let kind = MusicApp(rawValue: identifier),
                  enabled.contains(kind.source), apps[kind] == nil else { continue }
            apps[kind] = app.processIdentifier
        }
        if apps != previous {
            discovering = apps.contains { $0.key != .spotify && previous[$0.key] != $0.value }
            nextPoll = 0
            players.removeAll { apps[$0.endpoint.app] != $0.endpoint.pid }
            issues.removeAll { apps[$0.app] != previous[$0.app] }
            selection.update(players)
        }
        publish()
    }

    func tick(visible: Bool) {
        if visible && !wasVisible { nextPoll = 0 }
        wasVisible = visible
        let now = ProcessInfo.processInfo.systemUptime
        guard let cancellation, !scanning, !acting, now >= nextPoll,
              MusicPolling.shouldPoll(apps: Set(apps.keys), visible: visible,
                                     hasBrowserTab: players.contains { $0.source == .youtubeMusic },
                                     discovering: discovering) else { return }
        discovering = false
        nextPoll = now + MusicPolling.interval
        scanning = true
        let targets = apps
        queue.async { [weak self] in
            let result = MusicAutomation.scan(targets, cancel: cancellation)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.scanning = false
                guard self.cancellation === cancellation else { return }
                self.players = result.players.filter { self.apps[$0.endpoint.app] == $0.endpoint.pid }
                self.issues = result.issues.filter { self.apps[$0.app] == targets[$0.app] }
                self.selection.update(self.players)
                self.publish()
            }
        }
    }

    func select(_ source: MusicSource?) {
        guard source.map(snapshot.available.contains) ?? true else { return }
        selection.select(source)
        publish()
    }

    func perform(_ action: MusicAction, on endpoint: MusicEndpoint) {
        guard let cancellation, !acting, apps[endpoint.app] == endpoint.pid else { return }
        acting = true
        actionIssue = nil
        publish()
        queue.async { [weak self] in
            let result = Result { try MusicAutomation.perform(action, on: endpoint, cancel: cancellation) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.acting = false
                guard self.cancellation === cancellation, self.apps[endpoint.app] == endpoint.pid else { return }
                switch result {
                case .success:
                    if action == .reveal {
                        MusicAutomation.running(endpoint.app, pid: endpoint.pid)?.activate()
                    }
                case .failure(let error):
                    self.actionIssue = (endpoint, MusicIssue(app: endpoint.app, failure: error as? MusicFailure ?? .readFailed))
                }
                self.publish()
                self.nextPoll = 0
            }
        }
    }

    private func publish() {
        let active = selection.active(in: players)
        var currentIssues = issues
        if let actionIssue, actionIssue.endpoint == active?.endpoint {
            currentIssues.removeAll { $0.app == actionIssue.issue.app }
            currentIssues.append(actionIssue.issue)
        } else {
            actionIssue = nil
        }
        let value = Snapshot(active: active,
                             available: MusicSource.allCases.filter { source in players.contains { $0.source == source } },
                             enabled: enabled, overrideSource: selection.overrideSource, issues: currentIssues)
        if value != snapshot { snapshot = value }
    }

    func open(_ source: MusicSource) {
        switch source {
        case .spotify:
            if let url = workspace.urlForApplication(withBundleIdentifier: MusicApp.spotify.rawValue) {
                workspace.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
            } else if let url = URL(string: "https://www.spotify.com/download/mac/") {
                workspace.open(url)
            }
        case .youtubeMusic:
            guard let url = URL(string: "https://music.youtube.com") else { return }
            let browsers: [MusicApp] = [.chrome, .brave]
            let candidates = browsers.filter { apps[$0] != nil } + browsers
            if let browser = candidates.lazy.compactMap({ self.workspace.urlForApplication(withBundleIdentifier: $0.rawValue) }).first {
                workspace.open([url], withApplicationAt: browser, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
            } else {
                workspace.open(url)
            }
        }
    }
}
