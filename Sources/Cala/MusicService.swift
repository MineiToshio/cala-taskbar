import AppKit
import Combine

@MainActor
final class MusicService: ObservableObject {
    static let shared = MusicService()

    struct Snapshot: Equatable {
        var active: MusicPlayer?
        var available: [MusicSource] = []
        var enabled: Set<MusicSource> = []
        var overrideSource: MusicSource?
        var idleSource: MusicSource?
        var canShowEmbedded = true
        var embeddedSession = MusicWebSession.unknown
        var issues: [MusicIssue] = []
    }

    private struct Settings: Equatable {
        let external: Set<MusicSource>
        let embedded: Bool?
        let keepReady: Bool
        let signedIn: Bool
        let preferred: MusicSource?
        let playlist: URL?

        init(_ config: Config) {
            var outside = Set<MusicSource>()
            if config.musicSpotifyEnabled { outside.insert(.spotify) }
            if config.musicYouTubeEnabled { outside.insert(.youtubeMusic) }
            external = outside
            embedded = config.musicEmbeddedEnabled
            keepReady = config.musicEmbeddedKeepReady
            signedIn = config.musicEmbeddedSignedIn
            preferred = MusicSource(rawValue: config.musicPreferredSource)
            playlist = MusicWebPolicy.focusPlaylist(config.musicFocusPlaylist)
        }
    }

    @Published private(set) var snapshot = Snapshot()
    @Published private(set) var acting = false

    private let queue = DispatchQueue(label: "local.cala.music", qos: .utility)
    private let workspace = NSWorkspace.shared
    private let webPlayer = MusicWebPlayer()
    private weak var store: ConfigStore?
    private var settings = Settings(Config())
    private var cancellation: ModuleCancellation?
    private var configObserver: AnyCancellable?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var apps: [MusicApp: pid_t] = [:]
    private var selection = MusicSelection()
    private var externalPlayers: [MusicPlayer] = []
    private var issues: [MusicIssue] = []
    private var actionIssue: MusicIssue?
    private var actionID: UUID?
    private var scanning = false
    private var discovering = false
    private var wasVisible = false
    private var nextPoll: TimeInterval = 0
    private var nextWebPoll: TimeInterval = 0
    private var webRefreshing = false

    func start(store: ConfigStore) {
        guard cancellation == nil else { return }
        self.store = store
        settings = Settings(store.config)
        cancellation = ModuleCancellation()
        webPlayer.onChange = { [weak self] in self?.embeddedChanged() }
        prepareEmbeddedIfReady()
        syncApps()
        configObserver = store.$config.map(Settings.init).removeDuplicates().dropFirst()
            .receive(on: DispatchQueue.main).sink { [weak self] settings in self?.apply(settings) }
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
        store = nil
        workspaceObservers.forEach { workspace.notificationCenter.removeObserver($0) }
        workspaceObservers = []
        webPlayer.onChange = nil
        webPlayer.release()
        apps = [:]
        externalPlayers = []
        issues = []
        actionIssue = nil
        actionID = nil
        acting = false
        wasVisible = false
        discovering = false
        nextPoll = 0
        nextWebPoll = 0
        selection.select(nil)
        publish()
    }

    private func apply(_ settings: Settings) {
        guard let cancellation, self.settings != settings else { return }
        let previous = self.settings
        self.settings = settings
        if previous.external != settings.external || previous.embedded != settings.embedded {
            cancellation.cancel()
            self.cancellation = ModuleCancellation()
            actionID = nil
            acting = false
            actionIssue = nil
        }
        if previous.embedded == true && settings.embedded != true { webPlayer.release() }
        if previous.embedded != settings.embedded || previous.keepReady != settings.keepReady {
            prepareEmbeddedIfReady()
        }
        syncApps()
    }

    private func prepareEmbeddedIfReady() {
        if MusicWebPolicy.prepareAtStartup(enabled: settings.embedded == true, keepReady: settings.keepReady,
                                           signedIn: settings.signedIn) {
            webPlayer.prepare()
        }
    }

    private func embeddedChanged() {
        if let session = webPlayer.state?.session, session != .unknown,
           let store, store.config.musicEmbeddedSignedIn != (session == .signedIn) {
            store.config.musicEmbeddedSignedIn = session == .signedIn
        }
        publish()
    }

    private func syncApps() {
        guard cancellation != nil else { return }
        let previous = apps
        apps = [:]
        for app in workspace.runningApplications where !app.isTerminated {
            guard let identifier = app.bundleIdentifier, let kind = MusicApp(rawValue: identifier),
                  settings.external.contains(kind.source), apps[kind] == nil else { continue }
            apps[kind] = app.processIdentifier
        }
        if apps != previous {
            discovering = apps.contains { $0.key != .spotify && previous[$0.key] != $0.value }
            nextPoll = 0
            externalPlayers.removeAll { !isRunning($0.endpoint) }
            issues.removeAll { issue in
                guard let app = issue.app else { return false }
                return apps[app] != previous[app]
            }
        }
        publish()
    }

    private func isRunning(_ endpoint: MusicEndpoint) -> Bool {
        guard let target = endpoint.application else { return webPlayer.isPrepared }
        return apps[target.app] == target.pid
    }

    func tick(visible: Bool) {
        if visible && !wasVisible { nextPoll = 0 }
        wasVisible = visible
        let now = ProcessInfo.processInfo.systemUptime
        if webPlayer.isPrepared && !webRefreshing && now >= nextWebPoll {
            nextWebPoll = now + MusicPolling.interval
            webRefreshing = true
            Task { [weak self] in
                guard let self else { return }
                await self.webPlayer.refresh()
                self.webRefreshing = false
            }
        }
        guard let cancellation, !scanning, !acting, now >= nextPoll,
              MusicPolling.shouldPoll(apps: Set(apps.keys), visible: visible,
                                     hasBrowserTab: externalPlayers.contains { $0.source == .youtubeMusic },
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
                self.externalPlayers = result.players.filter { self.isRunning($0.endpoint) }
                self.issues = result.issues.filter { issue in
                    guard let app = issue.app else { return false }
                    return self.apps[app] == targets[app]
                }
                self.publish()
            }
        }
    }

    func select(_ source: MusicSource?) {
        guard source.map(snapshot.available.contains) ?? true else { return }
        selection.select(source)
        publish()
    }

    func showEmbedded() {
        guard let store, store.config.musicEmbeddedEnabled != false else { return }
        if store.config.musicEmbeddedEnabled == nil {
            store.config.musicEmbeddedEnabled = true
            apply(Settings(store.config))
        }
        actionIssue = nil
        webPlayer.show()
        publish()
    }

    func playEmbedded() {
        guard settings.embedded == true else { return }
        if snapshot.embeddedSession == .signedIn {
            perform(.play, on: .embedded)
        } else {
            showEmbedded()
        }
    }

    func playSpotify() {
        guard let cancellation else { return }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: MusicApp.spotify.rawValue)
            .first { !$0.isTerminated }
        let policy = MusicSpotifyStartup.decide(playRequested: true, enabled: settings.external.contains(.spotify),
                                               running: running != nil)
        guard policy != .ignore, let id = beginAction() else { return }
        if let running, policy == .useRunningApp {
            sendSpotifyPlay(running.processIdentifier, id: id, cancel: cancellation)
            return
        }
        guard let url = workspace.urlForApplication(withBundleIdentifier: MusicApp.spotify.rawValue) else {
            finish(id, app: .spotify, failure: .spotifyMissing)
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.hides = true
        configuration.addsToRecentItems = false
        Task { [weak self] in
            guard let self, self.actionID == id, !cancellation.isCancelled else { return }
            do {
                let app = try await self.workspace.openApplication(at: url, configuration: configuration)
                guard self.actionID == id, !cancellation.isCancelled else { return }
                self.syncApps()
                self.sendSpotifyPlay(app.processIdentifier, id: id, cancel: cancellation)
            } catch {
                self.finish(id, app: .spotify, failure: .unavailable)
            }
        }
    }

    private func sendSpotifyPlay(_ pid: pid_t, id: UUID, cancel: ModuleCancellation) {
        queue.async { [weak self] in
            let result = Result { try MusicAutomation.startSpotify(pid: pid, cancel: cancel) }
            DispatchQueue.main.async { [weak self] in
                self?.finish(id, app: .spotify, failure: Self.failure(of: result))
            }
        }
    }

    func perform(_ action: MusicAction, on endpoint: MusicEndpoint) {
        guard let cancellation else { return }
        if endpoint == .embedded {
            guard settings.embedded == true else { return }
            if action == .reveal { showEmbedded(); return }
            guard let id = beginAction() else { return }
            let playlist = settings.playlist
            Task { [weak self] in
                guard let self, self.actionID == id else { return }
                do {
                    try await self.webPlayer.control(action, playlist: playlist)
                    self.finish(id, app: nil, failure: nil)
                } catch {
                    self.finish(id, app: nil, failure: error as? MusicFailure ?? .readFailed)
                }
            }
            return
        }
        guard let target = endpoint.application, isRunning(endpoint), let id = beginAction() else { return }
        queue.async { [weak self] in
            let result = Result { try MusicAutomation.perform(action, on: endpoint, cancel: cancellation) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.actionID == id else { return }
                if action == .reveal, case .success = result {
                    MusicAutomation.running(target.app, pid: target.pid)?.activate()
                }
                self.finish(id, app: target.app, failure: Self.failure(of: result))
            }
        }
    }

    private func beginAction() -> UUID? {
        guard actionID == nil else { return nil }
        let id = UUID()
        actionID = id
        acting = true
        actionIssue = nil
        publish()
        return id
    }

    private static func failure(of result: Result<Void, any Error>) -> MusicFailure? {
        if case let .failure(error) = result { return error as? MusicFailure ?? .readFailed }
        return nil
    }

    private func finish(_ id: UUID, app: MusicApp?, failure: MusicFailure?) {
        guard actionID == id else { return }
        actionID = nil
        acting = false
        actionIssue = failure.map { MusicIssue(app: app, failure: $0) }
        nextPoll = 0
        nextWebPoll = 0
        publish()
    }

    private func publish() {
        var players = externalPlayers
        var enabled = settings.external
        var available = Set(players.map(\.source))
        if enabled.contains(.spotify) { available.insert(.spotify) }
        let embeddedState = webPlayer.state
        let observedSession = embeddedState?.session ?? .unknown
        let session = observedSession == .unknown && settings.signedIn ? .signedIn : observedSession
        if settings.embedded == true {
            enabled.insert(.youtubeMusicCala)
            if session == .signedIn { available.insert(.youtubeMusicCala) }
            if let embeddedState, session == .signedIn || embeddedState.reading.playback == .playing {
                players.append(MusicPlayer(endpoint: .embedded, reading: embeddedState.reading))
                available.insert(.youtubeMusicCala)
            }
        }

        selection.update(players, available: available)
        let idle = MusicSelection.idleSource(available: available, preferred: settings.preferred,
                                             embeddedEnabled: settings.embedded == true)
        let active = selection.active(in: players, idle: idle, preferred: settings.preferred)
        var currentIssues = issues
        if let failure = webPlayer.failure { currentIssues.append(MusicIssue(app: nil, failure: failure)) }
        if let actionIssue {
            currentIssues.removeAll { $0.id == actionIssue.id }
            currentIssues.append(actionIssue)
        }
        let value = Snapshot(active: active, available: MusicSource.allCases.filter(available.contains), enabled: enabled,
                             overrideSource: selection.overrideSource, idleSource: idle,
                             canShowEmbedded: settings.embedded != false, embeddedSession: session, issues: currentIssues)
        if value != snapshot { snapshot = value }
    }
}
