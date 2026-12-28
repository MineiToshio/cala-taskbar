import AppKit
import Combine
import Foundation

enum ProjectsSource: String, CaseIterable, Identifiable {
    case github = "GitHub", vercel = "Vercel", sentry = "Sentry"

    var id: Self { self }

    var provider: ProjectsProvider? {
        switch self {
        case .github: nil
        case .vercel: .vercel
        case .sentry: .sentry
        }
    }
}

@MainActor
final class ProjectsService: ObservableObject {
    static let shared = ProjectsService()
    let vercelTab = VercelTabStore()
    let neon = NeonQuotaStore()
    private var neonChanges: AnyCancellable?

    private init() {
        neonChanges = neon.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }

    private struct Display {
        var status: ProjectsGitHubStatus = .checking
        var updatedAt: Date?
    }

    @Published private var display = Display()
    var githubStatus: ProjectsGitHubStatus { display.status }
    @Published private(set) var snapshot = ProjectsSnapshot()
    var updatedAt: Date? {
        ([display.updatedAt].compactMap { $0 } + providerReads.values).min()
    }
    @Published private(set) var connections: [ProjectsProvider: ProjectsConnection] = [:]
    @Published private var settingsChecks: [ProjectsProvider: ProjectsConnection] = [:]
    /// Bumped each time a provider's connection is published, even with the same value, so a Settings test taken
    /// earlier can be told apart from the new state (see ProjectsTokenTestRecord).
    @Published private(set) var connectionRevisions: [ProjectsProvider: Int] = [:]
    /// The last Test connection result per provider, shared by the Settings card and the Integrations list.
    @Published private(set) var tokenTests: [ProjectsProvider: ProjectsTokenTestRecord] = [:]
    @Published private(set) var checkingTokens = Set<ProjectsProvider>()
    @Published private(set) var changingTokens = Set<ProjectsProvider>()
    /// Decided without reading any secret (ProjectsTokenStore.presence) or from this process's one read of the token.
    @Published private(set) var tokenStates: [ProjectsProvider: ProjectsTokenState] = [:]
    func hasToken(_ provider: ProjectsProvider) -> Bool { tokenStates[provider] == .stored }
    @Published private(set) var refreshing = false
    @Published private var providerReads: [ProjectsProvider: Date] = [:]
    private var storedTokenReads: [ProjectsProvider: UUID] = [:]
    private var pinned = Set<String>()
    private var snoozes: [String: Date] = [:]
    private var presentation = ProjectsSnapshotCache()
    private var presentationTask: Task<Void, Never>?
    private var githubAlertPending = false
    private var pendingDeployAlerts: [ProjectFailure] = []

    var available: Bool { navigation.available }
    var hasVisibleTabs: Bool { hasActivitySource || hasToken(.vercel) || neon.connected }

    var hasActivitySource: Bool { navigation.activityTabs }

    private var navigation: (available: Bool, activityTabs: Bool) {
        Self.navigation(github: githubStatus, connections: connections, neonConnected: neon.connected)
    }

    static func navigation(github: ProjectsGitHubStatus, connections: [ProjectsProvider: ProjectsConnection],
                           neonConnected: Bool) -> (available: Bool, activityTabs: Bool) {
        // The legacy pane always offers Activity and Repos, and its tray item remains
        // available during a failed read so cached data and manual refresh stay reachable.
        guard neonConnected else {
            return ((github != .missing && github != .checking) || connections.values.contains(where: \.canDisconnect), true)
        }
        if case .connected = github { return (true, true) }
        let activityTabs = connections.values.contains {
            switch $0 {
            case .connected, .partial: !$0.needsTokenAction
            case .checking, .disconnected, .failed: false
            }
        }
        return (true, activityTabs)
    }

    func sourceState(_ source: ProjectsSource, now: Date) -> ProjectsSourceState {
        func freshness(_ date: Date?) -> ProjectsSourceState {
            guard let date else { return .loading }
            return now.timeIntervalSince(date) <= ProjectsCore.freshnessWindow ? .current : .stale
        }

        guard let provider = source.provider else {
            switch githubStatus {
            case .checking: return .loading
            case .missing, .signedOut, .failed: return .partial
            case .connected:
                if github?.moreOwn == true || github?.moreReviews == true || github?.checkDetailsIncomplete == true { return .partial }
                return freshness(display.updatedAt)
            }
        }
        switch connection(provider) {
        case .checking: return .loading
        case .disconnected: return .disconnected
        case .failed, .partial: return .partial
        case .connected: return freshness(providerReads[provider])
        }
    }

    func hasPartialSources(now: Date) -> Bool {
        snapshot.uncertainProductionTiming || ProjectsSource.allCases.contains { source in
            let state = sourceState(source, now: now)
            return state == .partial || state == .stale
        }
    }

    private var store: ConfigStore?
    private var runID: UUID?
    private var timer: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var lastAttempt = Date.distantPast
    private var gh: String?
    private var github: ProjectsGitHub?
    private var deployments: [String: [ProjectDeployment]] = [:]
    private var sentry: [String: [ProjectSentry]] = [:]
    private var verifiedLogin: String?
    private var vercelRetryAt: Date?
    private var vercelAccount: VercelCore.Account?
    private var githubFailures: [ProjectFailure]?
    private var deployAlerts = ProjectsDeployAlertHistory()
    private var deploymentTimes = ProjectsDeploymentTimes()

    func start(store: ConfigStore) {
        guard self.store == nil else { return }
        self.store = store
        neon.start()
        ProjectIconStore.shared.start()
        runID = UUID()
        display = Display()
        refresh()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(120)) } catch { return }
                self?.refresh()
            }
        }
    }

    func stop() {
        neon.stop()
        ProjectIconStore.shared.stop()
        vercelTab.reset(hasToken: false)
        display = Display()
        timer?.cancel()
        timer = nil
        cancelRefresh()
        presentationTask?.cancel()
        presentationTask = nil
        presentation = ProjectsSnapshotCache()
        snapshot = ProjectsSnapshot()
        pendingDeployAlerts.removeAll()
        githubAlertPending = false
        store = nil
        runID = nil
        github = nil
        verifiedLogin = nil
        deployments.removeAll()
        sentry.removeAll()
        connections.removeAll()
        settingsChecks.removeAll()
        tokenTests.removeAll()
        for provider in ProjectsProvider.allCases { bumpConnectionRevision(provider) }
        providerReads.removeAll()
        pinned = []
        snoozes = [:]
        githubFailures = nil
        vercelAccount = nil
        vercelRetryAt = nil
        deployAlerts = ProjectsDeployAlertHistory()
        deploymentTimes = ProjectsDeploymentTimes()
        lastAttempt = .distantPast
    }

    func panelOpened() {
        neon.panelOpened()
        if Date().timeIntervalSince(lastAttempt) >= 20 { refresh() }
    }

    func refresh() {
        guard store != nil, refreshTask == nil, changingTokens.isEmpty else { return }
        refreshing = true
        lastAttempt = Date()
        let cachedGH = gh
        let cachedVercelAccount = vercelAccount
        let readsVercel = (vercelRetryAt ?? .distantPast) <= lastAttempt
        let (events, continuation) = AsyncStream.makeStream(of: ProjectsFetch.Event.self)
        let worker = Task.detached(priority: .utility) {
            await ProjectsFetch.refresh(cachedGH: cachedGH, readsVercel: readsVercel, vercelAccount: cachedVercelAccount,
                                        publish: { continuation.yield($0) })
            continuation.finish()
        }
        refreshTask = Task {
            await withTaskCancellationHandler {
                for await event in events {
                    guard !Task.isCancelled else { return }
                    MenuTracking.noteSource("projects.result")
                    switch event {
                    case .github(let path, let result):
                        applyGitHub(result, path: path)
                    case .tokenState(let provider, let state):
                        publishTokenState(state, for: provider)
                        continue
                    case .vercelAccount(let account):
                        vercelAccount = account
                        continue
                    case .vercel(let result):
                        applyVercel(result)
                    case .sentry(let result):
                        applySentry(result)
                    }
                    invalidateSnapshot()
                }
            } onCancel: { worker.cancel() }
            guard !Task.isCancelled else { return }
            refreshTask = nil
            refreshing = false
        }
    }

    func connection(_ provider: ProjectsProvider) -> ProjectsConnection {
        connections[provider] ?? .checking
    }

    func togglePin(_ id: String) {
        guard let store, let login = github?.login.lowercased() else { return }
        var next = pinned
        if !next.insert(id).inserted { next.remove(id) }
        store.config.projectsPinned[login] = next.sorted()
        pinned = next
        invalidateSnapshot()
    }

    func snoozeReview(_ id: String, now: Date = Date()) {
        guard let store, let login = github?.login.lowercased() else { return }
        let next = ProjectsCore.snoozing(id, in: snoozes, now: now)
        store.config.projectsSnoozed[login] = next
        snoozes = next
        invalidateSnapshot()
    }

    func restoreReview(_ id: String) {
        guard let store, let login = github?.login.lowercased() else { return }
        let next = ProjectsCore.undoSnooze(id, in: snoozes)
        store.config.projectsSnoozed[login] = next
        snoozes = next
        invalidateSnapshot()
    }

    var hasMoreReviews: Bool { github?.moreReviews == true }

    func emptyState(now: Date) -> ProjectsEmptyState {
        var sources = ProjectsSource.allCases.map { sourceState($0, now: now) }
        if !presentation.hasPublished { sources.append(.loading) }
        return snapshot.emptyState(sources: sources)
    }

    func moreReviewChecks(_ pr: ProjectPullRequest) async throws -> [ProjectCheckDetail] {
        guard let page = pr.checkPage, let gh else { return [] }
        let login = github?.login
        let worker = Task.detached(priority: .utility) { try ProjectsFetch.reviewChecks(page, gh: gh) }
        let checks = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        try Task.checkCancellation()
        guard login != nil, github?.login == login, github?.reviews.contains(where: { $0.id == pr.id && $0.checkPage == page }) == true
        else { throw ProjectsProblem.response }
        return checks.filter(\.failed)
    }

    func localClones() async -> [String: String] {
        let serverPaths = ServersService.shared.servers?.compactMap(\.projectPath) ?? []
        let diskFolders = store?.config.diskFolders ?? []
        let worker = Task.detached(priority: .utility) {
            let known = serverPaths + Cleanup.projectPaths(extra: diskFolders)
            var paths = Set<String>()
            for path in known {
                guard !Task.isCancelled else { return [String: String]() }
                paths.insert(URL(fileURLWithPath: path).resolvingSymlinksInPath().path)
            }
            guard !Task.isCancelled else { return [String: String]() }
            var origins: [String: [String]] = [:]
            for path in paths.sorted() {
                guard !Task.isCancelled else { return [String: String]() }
                if let clone = ProjectsFetch.localClone(path) { origins[clone.path] = [clone.origin] }
            }
            return ProjectsCore.uniqueClones(origins)
        }
        return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }

    func openEditor(repository: String, path: String) async throws {
        let clone = await Task.detached(priority: .userInitiated) { ProjectsFetch.localClone(path) }.value
        try Task.checkCancellation()
        guard let clone, ProjectsCore.githubOrigin(clone.origin) == repository else {
            throw ProjectsEditor.OpenError.unverifiedClone
        }
        try await ServersService.shared.openFolderInEditor(clone.path)
    }

    /// Settings can check setup even while the tray item is hidden.
    func checkGitHubSettings(force: Bool = false) async {
        if store != nil {
            if force || githubStatus == .failed(.network) || githubStatus == .failed(.timeout) { refresh() }
            return
        }
        let cachedGH = gh
        let worker = Task.detached(priority: .utility) {
            let path = ProjectsFetch.findGH(cached: cachedGH)
            return (path, ProjectsFetch.githubConnection(path))
        }
        let (path, status) = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        guard !Task.isCancelled, store == nil else { return }
        gh = path
        display = Display(status: status)
    }

    func settingsConnection(_ provider: ProjectsProvider) -> ProjectsConnection {
        connections[provider] ?? settingsChecks[provider] ?? .checking
    }

    func connectionRevision(_ provider: ProjectsProvider) -> Int { connectionRevisions[provider, default: 0] }

    /// The connection Settings shows: a current Test connection result wins over the tray's value.
    func settingsDisplayConnection(_ provider: ProjectsProvider) -> ProjectsConnection {
        let connection = settingsConnection(provider)
        return tokenTests[provider]?.connection(over: connection, revision: connectionRevision(provider)) ?? connection
    }

    func recordTokenTest(_ result: ProjectsTokenTest, for provider: ProjectsProvider) {
        tokenTests[provider] = ProjectsTokenTestRecord(result: result, against: settingsConnection(provider),
                                                       revision: connectionRevision(provider))
    }

    func clearTokenTest(_ provider: ProjectsProvider) {
        tokenTests.removeValue(forKey: provider)
    }

    private func bumpConnectionRevision(_ provider: ProjectsProvider) {
        connectionRevisions[provider, default: 0] += 1
    }

    func checkTokenSettings(_ provider: ProjectsProvider) {
        guard settingsConnection(provider).shouldProbeFromSettings(trayActive: store != nil) else { return }
        guard !changingTokens.contains(provider), checkingTokens.insert(provider).inserted else { return }
        Task {
            let status = await ProjectsFetch.storedConnection(provider)
            settingsChecks[provider] = status
            bumpConnectionRevision(provider)
            if let state = ProjectsTokenStore.shared.cachedState(provider) { publishTokenState(state, for: provider) }
            checkingTokens.remove(provider)
            if status == .connected, connections[provider]?.shouldProbeFromSettings(trayActive: true) == true {
                refresh()
            }
        }
    }

    func loadStoredTokenPresence(_ provider: ProjectsProvider) async {
        let readID = UUID()
        storedTokenReads[provider] = readID
        let state = await Task.detached { ProjectsTokenStore.shared.presence(provider) }.value
        guard !Task.isCancelled, storedTokenReads[provider] == readID, let state else { return }
        publishTokenState(state, for: provider)
    }

    /// A read elsewhere (the Vercel tab) found the token must be pasted again.
    func tokenNeedsRepaste(_ provider: ProjectsProvider) {
        storedTokenReads.removeValue(forKey: provider)
        publishTokenState(.needsRepaste, for: provider)
    }

    private func publishTokenState(_ state: ProjectsTokenState, for provider: ProjectsProvider, tokenChanged: Bool = false) {
        if tokenStates[provider] != state { tokenStates[provider] = state }
        if provider == .vercel {
            if tokenChanged || state == .missing { ProjectIconStore.shared.clearLinks() }
            if tokenChanged { vercelTab.reset(hasToken: state == .stored) }
            else { vercelTab.setTokenPresence(state == .stored) }
        }
    }

    func testToken(_ draft: String?, for provider: ProjectsProvider) async throws -> ProjectsTokenIdentity? {
        guard !changingTokens.contains(provider), checkingTokens.insert(provider).inserted else { return nil }
        defer { checkingTokens.remove(provider) }
        if let draft { return try await ProjectsFetch.validate(draft, for: provider) }
        let read = await Task.detached { Result { try ProjectsTokenStore.shared.token(provider) } }.value
        if let state = ProjectsTokenStore.shared.cachedState(provider) {
            storedTokenReads.removeValue(forKey: provider)
            publishTokenState(state, for: provider)
        }
        guard let stored = try read.get() else { throw ProjectsProblem.noStoredToken }
        return try await ProjectsFetch.validate(stored, for: provider)
    }

    func save(_ token: String?, for provider: ProjectsProvider) async throws -> ProjectsTokenIdentity? {
        let token = token?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !checkingTokens.contains(provider), changingTokens.insert(provider).inserted else {
            throw ProjectsProblem.tokenCheckInProgress
        }
        defer {
            changingTokens.remove(provider)
            refresh()
        }
        let identity: ProjectsTokenIdentity? = if let token {
            try await ProjectsFetch.validate(token, for: provider)
        } else {
            nil
        }
        cancelRefresh()
        try await Task.detached(priority: .userInitiated) { try ProjectsTokenStore.shared.save(token, for: provider) }.value
        storedTokenReads.removeValue(forKey: provider)
        publishTokenState(token != nil ? .stored : .missing, for: provider, tokenChanged: true)
        switch provider {
        case .vercel:
            vercelAccount = nil
            vercelRetryAt = nil
            deployments.removeAll()
            pendingDeployAlerts.removeAll()
            deployAlerts = ProjectsDeployAlertHistory()
            deploymentTimes = ProjectsDeploymentTimes()
        case .sentry: sentry.removeAll()
        }
        providerReads.removeValue(forKey: provider)
        settingsChecks.removeValue(forKey: provider)
        tokenTests.removeValue(forKey: provider)
        connections[provider] = token == nil ? .disconnected : .connected
        bumpConnectionRevision(provider)
        invalidateSnapshot()
        return identity
    }

    private func cancelRefresh() {
        refreshTask?.cancel()
        refreshTask = nil
        refreshing = false
    }

    private func applyGitHub(_ result: ProjectsGitHubRead, path: String?) {
        gh = path
        guard let fresh = result.data else {
            if result.retains(previousLogin: github?.login) {
                display.status = result.status
                return
            }
            if github != nil { snapshot = ProjectsSnapshot() }
            github = nil
            snoozes = [:]
            pinned = []
            githubAlertPending = false
            display = Display(status: result.status)
            if result.status == .signedOut || result.status == .missing {
                verifiedLogin = nil
                githubFailures = nil
            }
            return
        }
        if verifiedLogin != fresh.login {
            if github != nil { snapshot = ProjectsSnapshot() }
            verifiedLogin = fresh.login
            githubFailures = nil
        }
        github = fresh
        let login = fresh.login.lowercased()
        pinned = Set(store?.config.projectsPinned[login] ?? [])
        snoozes = store?.config.projectsSnoozed[login] ?? [:]
        display = Display(status: result.status, updatedAt: result.startedAt)
        githubAlertPending = true
    }

    private func applyVercel(_ result: ProjectsFetch.Remote<ProjectDeployment>) {
        let problems: [ProjectsProblem]
        switch result.status {
        case .failed(let problem): problems = [problem]
        case .partial(let failures): problems = Array(failures.values)
        default: problems = []
        }
        let now = Date()
        if let deadline = problems.compactMap({ $0.retryDeadline(now: now) }).max() {
            vercelRetryAt = max(vercelRetryAt ?? deadline, deadline)
        }
        if let data = result.data {
            ProjectIconStore.shared.update(links: data.iconLinks.values.flatMap { $0 },
                                           completeTeams: Self.iconTeams(data), knownTeams: Self.iconKnownTeams(data))
            let now = Date()
            let reconciled = deploymentTimes.reconcile(data, now: now)
            deployments = reconciled.merging(previous: deployments)
            pendingDeployAlerts += deployAlerts.update(reconciled, now: now)
        } else if result.status.clearsData {
            ProjectIconStore.shared.clearLinks()
            deployments.removeAll()
            pendingDeployAlerts.removeAll()
            deployAlerts = ProjectsDeployAlertHistory()
            deploymentTimes = ProjectsDeploymentTimes()
        }
        record(result.status, for: .vercel)
    }

    /// The teams a Vercel read listed in full. The personal scope stands for "" and for its links' own teams.
    private static func iconTeams(_ data: ProjectsScopes<ProjectDeployment>) -> Set<String> {
        var teams = Set<String>()
        for (scope, links) in data.iconLinks {
            if scope == "personal" {
                teams.insert("")
                teams.formUnion(links.compactMap(\.teamID))
            } else {
                teams.insert(scope)
            }
        }
        return teams
    }

    /// Every team of the account, plus "" and the personal scope's own teams; nil without a full teams list.
    private static func iconKnownTeams(_ data: ProjectsScopes<ProjectDeployment>) -> Set<String>? {
        guard let teams = data.iconTeams else { return nil }
        return teams.union([""]).union((data.iconLinks["personal"] ?? []).compactMap(\.teamID))
    }

    private func applySentry(_ result: ProjectsFetch.Remote<ProjectSentry>) {
        if let data = result.data {
            sentry = data.merging(previous: sentry)
        } else if result.status.clearsData {
            sentry.removeAll()
        }
        record(result.status, for: .sentry)
    }

    private func record(_ status: ProjectsConnection, for provider: ProjectsProvider) {
        if status == .connected { providerReads[provider] = Date() }
        else if status.clearsData { providerReads.removeValue(forKey: provider) }
        // The panel refresh covers every configured scope. Settings also offers a smaller probe.
        settingsChecks.removeValue(forKey: provider)
        connections[provider] = status
        bumpConnectionRevision(provider)
    }

    private func invalidateSnapshot() {
        presentation.invalidate()
        rebuildSnapshot()
    }

    private func rebuildSnapshot() {
        let now = Date()
        guard presentation.needsUpdate(at: now) else { return }
        presentationTask?.cancel()
        let revision = presentation.revision
        let github = github, deployments = deployments, sentry = sentry, pinned = pinned, snoozes = snoozes
        let githubReadAt = display.updatedAt
        let reads = Array(providerReads.values)
        let worker = Task.detached(priority: .utility) {
            ProjectsCore.merge(github: github, deployments: deployments.values.flatMap { $0 },
                               sentry: sentry.values.flatMap { $0 }, now: now, pinned: pinned, snoozes: snoozes,
                               githubReadAt: githubReadAt, coverageReads: reads)
        }
        presentationTask = Task { [weak self] in
            let built = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard let self, !Task.isCancelled, presentation.publish(built, revision: revision) else { return }
            snapshot = built
            var alerts = pendingDeployAlerts
            pendingDeployAlerts.removeAll()
            if githubAlertPending {
                githubAlertPending = false
                alerts += ProjectsCore.newlyFailed(previous: githubFailures, current: built.githubFailures)
                githubFailures = ProjectsCore.githubFailureBaseline(previous: githubFailures, current: built.githubFailures,
                                                                    github: github)
            }
            notify(alerts)
            if let next = built.nextUpdate {
                // Re-evaluate after wake or a wall clock adjustment without rebuilding on UI reads.
                while next > Date() {
                    do { try await Task.sleep(for: .seconds(min(next.timeIntervalSinceNow, 120))) }
                    catch { return }
                }
                guard !Task.isCancelled else { return }
                rebuildSnapshot()
            }
        }
    }

    private func notify(_ alerts: [ProjectFailure]) {
        guard let runID, !alerts.isEmpty, store?.config.projectsNotify == true else { return }
        CalaNotifications.authorized { [weak self] center in
            guard let self, self.runID == runID, self.store?.config.projectsNotify == true else { return }
            let snapshot = self.snapshot
            let current = Set((snapshot.githubFailures + snapshot.deployFailures).map(\.notificationID))
            for alert in alerts where current.contains(alert.notificationID) {
                let title: String
                switch alert.kind {
                case .pullRequest: title = tx("Pull request checks failed", "Fallaron las comprobaciones del PR")
                case .ci: title = tx("Default branch checks failed", "Fallaron las comprobaciones de la rama principal")
                case .deploy: title = tx("Production deploy failed", "Falló el despliegue de producción")
                }
                CalaNotifications.deliver(center, id: alert.notificationID, title: title, body: alert.label)
            }
        }
    }
}

enum ProjectsFetch {
    struct Remote<Value: Sendable>: Sendable {
        let status: ProjectsConnection
        var data: ProjectsScopes<Value>? = nil
    }

    enum Event: Sendable {
        case github(String?, ProjectsGitHubRead)
        case tokenState(ProjectsProvider, ProjectsTokenState)
        case vercelAccount(VercelCore.Account)
        case vercel(Remote<ProjectDeployment>)
        case sentry(Remote<ProjectSentry>)
    }

    static func refresh(cachedGH: String?, readsVercel: Bool, vercelAccount: VercelCore.Account?,
                        publish: @escaping @Sendable (Event) -> Void) async {
        let path = findGH(cached: cachedGH)
        let read = Task { github(path) }
        await withTaskCancellationHandler {
            await withTaskGroup(of: Event.self) { group in
                group.addTask { .github(path, await read.value) }
                if readsVercel {
                    group.addTask {
                        .vercel(await remote(.vercel, tokenRead: { publish(.tokenState(.vercel, $0)) }) {
                            try await vercel($0, github: read, account: vercelAccount) { publish(.vercelAccount($0)) }
                        })
                    }
                }
                group.addTask { .sentry(await remote(.sentry, tokenRead: { publish(.tokenState(.sentry, $0)) }, fetch: sentry)) }
                for await event in group where !Task.isCancelled { publish(event) }
            }
        } onCancel: { read.cancel() }
    }

    static func findGH(cached: String?) -> String? {
        let files = FileManager.default
        if let cached, files.isExecutableFile(atPath: cached) { return cached }
        let home = files.homeDirectoryForCurrentUser
        let paths = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh",
                     home.appendingPathComponent(".local/bin/gh").path, home.appendingPathComponent("bin/gh").path]
        if let path = paths.first(where: files.isExecutableFile(atPath:)) { return path }
        guard let result = try? command("/bin/zsh", ["-lc", "command -v gh"]), result.status == 0 else { return nil }
        return String(decoding: result.data, as: UTF8.self).split(whereSeparator: \.isNewline).reversed()
            .map(String.init).first { $0.hasPrefix("/") && files.isExecutableFile(atPath: $0) }
    }

    static func githubConnection(_ path: String?) -> ProjectsGitHubStatus {
        guard let path else { return .missing }
        return ProjectsCore.gitHubConnection { arguments, includeErrors in
            try command(path, arguments, includeErrors: includeErrors)
        }
    }

    static func github(_ path: String?) -> ProjectsGitHubRead {
        guard let path else { return ProjectsGitHubRead(status: .missing) }
        return ProjectsCore.refreshGitHub(now: Date()) { arguments, includeErrors in
            try command(path, arguments, includeErrors: includeErrors)
        }
    }

    static func reviewChecks(_ page: ProjectsCheckPage, gh: String) throws -> [ProjectCheckDetail] {
        try ProjectsCore.moreChecks(page) { arguments in
            let result = try command(gh, arguments)
            guard result.status == 0 else { throw ProjectsProblem.network }
            return result.data
        }
    }

    static func localClone(_ path: String) -> ProjectsCore.VerifiedClone? {
        ProjectsCore.verifiedClone(path, environment: ProcessInfo.processInfo.environment) { arguments, environment in
            let result = Git.run(arguments, timeout: 1, environment: environment)
            return result.status == 0 ? result.out : nil
        }
    }

    private static func command(_ executable: String, _ arguments: [String], includeErrors: Bool = false)
        throws -> (status: Int32, data: Data) {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["GH_PROMPT_DISABLED"] = "1"
        environment.removeValue(forKey: "GH_DEBUG")
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = includeErrors ? output : FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        let fd = output.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { throw ProjectsProblem.response }
        try process.run()
        defer {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
        }
        let started = ContinuousClock.now
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now - started < .seconds(15) else { throw ProjectsProblem.timeout }
            let bytes = read(fd, &buffer, buffer.count)
            if bytes > 0 {
                data.append(contentsOf: buffer.prefix(bytes))
                guard data.count <= 4_000_000 else { throw ProjectsProblem.response }
            } else if bytes == 0 && !process.isRunning {
                return (process.terminationStatus, data)
            } else {
                if bytes < 0 && errno != EAGAIN && errno != EINTR { throw ProjectsProblem.response }
                usleep(20_000)
            }
        }
    }

    static func storedConnection(_ provider: ProjectsProvider) async -> ProjectsConnection {
        do {
            try Task.checkCancellation()
            guard let token = try ProjectsTokenStore.shared.token(provider) else { return .disconnected }
            _ = try await validate(token, for: provider)
            return .connected
        } catch {
            return .failed(ProjectsProblem(error))
        }
    }

    static func validate(_ token: String, for provider: ProjectsProvider) async throws -> ProjectsTokenIdentity {
        guard !token.isEmpty, !token.contains(where: \.isWhitespace) else { throw ProjectsProblem.invalidToken }
        let read: ProjectsCore.TokenProbe = { host, path, query in
            try await rawRequest(host: host, path: path, query: query, token: token)
        }
        do {
            switch provider {
            case .vercel:
                return try await ProjectsCore.checkVercelToken(read: read)
            case .sentry:
                if let problem = ProjectsCore.sentryTokenTypeProblem(token) { throw problem }
                return try await ProjectsCore.checkSentryToken(read: read)
            }
        } catch {
            throw ProjectsProblem(error)
        }
    }

    private static func remote<Value: Sendable>(_ provider: ProjectsProvider,
                                                tokenRead: (ProjectsTokenState) -> Void = { _ in },
                                                fetch: (String) async throws -> ProjectsScopes<Value>) async -> Remote<Value> {
        do {
            try Task.checkCancellation()
            let token: String?
            do { token = try ProjectsTokenStore.shared.token(provider) } catch {
                if let state = ProjectsTokenStore.shared.cachedState(provider) { tokenRead(state) }
                throw error
            }
            tokenRead(token != nil ? .stored : .missing)
            guard let token else { return Remote(status: .disconnected) }
            let value = try await fetch(token)
            let problems = value.failures
            return Remote(status: problems.isEmpty ? .connected : .partial(problems), data: value)
        } catch {
            let problem = ProjectsProblem(error)
            return Remote(status: .failed(problem))
        }
    }

    private static func fetchScopes<Target: Sendable, Item: Sendable>(_ targets: [ProjectsScope: Target],
        fetch: @escaping @Sendable (Target) async throws -> ProjectsScopes<Item>.Outcome) async -> ProjectsScopes<Item> {
        await withTaskGroup(of: (ProjectsScope, ProjectsScopes<Item>.Outcome).self) { group in
            for (scope, target) in targets {
                group.addTask {
                    do { return (scope, try await fetch(target)) }
                    catch { return (scope, .failed(ProjectsProblem(error))) }
                }
            }
            var outcomes: [ProjectsScope: ProjectsScopes<Item>.Outcome] = [:]
            for await (scope, outcome) in group { outcomes[scope] = outcome }
            return ProjectsScopes(outcomes: outcomes)
        }
    }

    private final class Redirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            // Bearer tokens stay on the API origin that received them.
            let original = task.originalRequest?.url
            let target = request.url
            completionHandler(target?.scheme == "https" && target?.host == original?.host
                              && target?.port == original?.port ? request : nil)
        }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config, delegate: Redirects(), delegateQueue: nil)
    }()

    static func request(host: String, path: String, query: [URLQueryItem], token: String,
                        accept: String = "application/json",
                        statusProblem: (Data, HTTPURLResponse) -> (any Error)? = { _, response in
                            ProjectsProblem.httpStatus(response.statusCode)
                        })
        async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await rawRequest(host: host, path: path, query: query, token: token, accept: accept)
        if let problem = statusProblem(data, response) { throw problem }
        return (data, response)
    }

    private static func rawRequest(host: String, path: String, query: [URLQueryItem], token: String,
                                   accept: String = "application/json")
        async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = path
        components.queryItems = query.isEmpty ? nil : query
        guard let url = components.url else { throw ProjectsProblem.response }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(accept, forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ProjectsProblem.response }
        return (data, http)
    }

    private static let vercelHost = ProjectsCore.vercelHost
    private static let vercelTeamsPath = ProjectsCore.vercelTeamsPath

    private static func vercelRequest(_ path: String, query: [URLQueryItem], token: String) async throws -> Data {
        try await request(host: vercelHost, path: path, query: query, token: token) { data, response in
            if response.statusCode == 429 { return ProjectsCore.vercelTokenProblem(response, data: data, now: Date()) }
            return ProjectsProblem.httpStatus(response.statusCode)
        }.0
    }

    private static func vercel(_ token: String, github: Task<ProjectsGitHubRead, Never>, account: VercelCore.Account?,
                               accountRead: (VercelCore.Account) -> Void) async throws -> ProjectsScopes<ProjectDeployment> {
        var account = account
        if account == nil {
            do {
                let data = try await vercelRequest("/v2/user", query: [], token: token)
                account = try VercelCore.account(data)
                if let account { accountRead(account) }
            } catch let problem as ProjectsProblem where problem.retryDeadline(now: Date()) != nil {
                throw problem
            } catch {
                try Task.checkCancellation()
            }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        let personal = ProjectsScope(id: "personal", label: nil)
        var targets: [ProjectsScope: String] = [:]
        var until: Int64?
        var seen = Set<Int64>()
        repeat {
            var query = [URLQueryItem(name: "limit", value: "100")]
            if let until { query.append(URLQueryItem(name: "until", value: String(until))) }
            let data = try await vercelRequest(vercelTeamsPath, query: query, token: token)
            let page = try ProjectsCore.vercelTeams(data)
            for team in page.teams {
                targets[ProjectsScope(id: team.id, label: team.slug ?? team.id)] = team.id
            }
            until = page.pagination?.next
        } while until.map({ seen.insert($0).inserted }) == true

        let teamIDs = Set(targets.values)
        if ProjectsCore.includesPersonalVercelScope(defaultTeamID: account?.defaultTeamId, teamIDs: teamIDs) {
            targets[personal] = personal.id
        }
        return await withTaskGroup(of: (ProjectsScope, ProjectsVercelScopeRead).self) { group in
            for (scope, id) in targets {
                group.addTask {
                    do { return (scope, try await vercelScope(team: id == personal.id ? nil : id, token: token, github: github,
                                                               previewDeadline: deadline)) }
                    catch { return (scope, ProjectsVercelScopeRead(outcome: .failed(ProjectsProblem(error)), completeProjects: [])) }
                }
            }
            var result = ProjectsScopes<ProjectDeployment>(outcomes: [:])
            result.iconTeams = teamIDs
            for await (scope, read) in group {
                result.outcomes[scope] = read.outcome
                result.completeProjects[scope.id] = read.completeProjects
                if read.complete { result.iconLinks[scope.id] = read.links }
            }
            return result
        }
    }

    private static func vercelScope(team: String?, token: String, github: Task<ProjectsGitHubRead, Never>,
                                    previewDeadline: ContinuousClock.Instant) async throws -> ProjectsVercelScopeRead {
        let scope = team.map { [URLQueryItem(name: "teamId", value: $0)] } ?? []
        async let recent = vercelDeployments(limit: 100, scope: scope, scopeID: team, token: token)
        async let projects = vercelProjects(scope: scope, token: token)
        let (observations, directory) = try await (recent, projects)
        let head = observations.map { deployment in
            var deployment = deployment
            deployment.publishedID = directory[deployment.projectID]?.publishedID
            return deployment
        }
        let github = await github.value.data
        let prs = (github?.own ?? []) + (github?.reviews ?? [])
        let heads = Dictionary(grouping: prs, by: { $0.repository.lowercased() }).mapValues { Set($0.compactMap(\.head)) }
        let observedLinks = Dictionary(grouping: head, by: \.projectID).mapValues { Set($0.compactMap(\.repository)) }
        let ready = Dictionary(grouping: head.filter { $0.preview && $0.state == .ready && $0.siteURL != nil }, by: \.projectID)
        let now = Date()
        var read = await ProjectsCore.vercelProjectDeployments(recent: head, directory: Set(directory.keys), supplement: { project, items in
            var result = ProjectsCore.VercelSupplement()
            if let attempt = ProjectsCore.productionAttempt(items), attempt.state == .failed, attempt.finishedAt == nil,
               attempt.createdAt >= now.addingTimeInterval(-ProjectsCore.deploymentTimingWindow), let id = attempt.deploymentID {
                do {
                    let data = try await vercelRequest("/v13/deployments/\(id)", query: scope, token: token)
                    if let finished = try ProjectsCore.VercelDeploymentTiming.finish(data), finished >= attempt.createdAt {
                        var timed = attempt
                        timed.finishedAt = finished
                        result.items.append(timed)
                    }
                } catch {
                    let problem = ProjectsProblem(error)
                    if problem.isTokenRejection { result.problem = problem }
                    if problem.retryDeadline(now: now) != nil {
                        result.problem = problem
                        return result
                    }
                    // The list already confirms the failure. Core marks uncertain timing if no cached completion exists.
                }
            }
            let observed = observedLinks[project, default: []]
            guard let repository = directory[project]?.link?.repository ?? (observed.count == 1 ? observed.first : nil),
                  let commits = heads[repository] else { return result }
            let found = Set(ready[project, default: []].filter { $0.repository == repository }.compactMap(\.head))
            let previews = await ProjectsCore.vercelPreviews(commits.subtracting(found).sorted(), deadline: previewDeadline) { sha in
                let query = scope + [URLQueryItem(name: "projectId", value: project),
                                     URLQueryItem(name: "target", value: "preview"),
                                     URLQueryItem(name: "sha", value: sha),
                                     URLQueryItem(name: "state", value: "READY")]
                return try await vercelDeployments(limit: 10, scope: query, scopeID: team, token: token).filter {
                    $0.repository == repository && $0.head == sha && $0.preview && $0.state == .ready
                }
            }
            result.items += previews.items
            if result.problem == nil || previews.problem?.retryDeadline(now: now) != nil {
                result.problem = previews.problem
            }
            return result
        }) { project, production in
            let query = scope + [URLQueryItem(name: "projectId", value: project)]
            guard production else { return try await vercelDeployments(limit: 1, scope: query, scopeID: team, token: token) }
            let productionQuery = query + [URLQueryItem(name: "target", value: "production")]
            var attempts = try await vercelDeployments(limit: 3, scope: productionQuery, scopeID: team, token: token)
            if !attempts.isEmpty, !attempts.contains(where: { $0.state == .ready || $0.state == .failed }) {
                attempts += try await vercelDeployments(limit: 1, scope: productionQuery + [
                    URLQueryItem(name: "state", value: "READY,ERROR")
                ], scopeID: team, token: token)
            }
            for index in attempts.indices { attempts[index].publishedID = directory[project]?.publishedID }
            return attempts
        }
        // The project list was read in full (it throws otherwise), so its links are complete.
        read.links = directory.values.map { $0.iconLink(team: team) }
        read.complete = true
        return read
    }

    private static func vercelProjects(scope: [URLQueryItem], token: String) async throws -> [String: ProjectsCore.VercelProjects.Project] {
        var projects: [String: ProjectsCore.VercelProjects.Project] = [:]
        var until: Int64?
        var seen = Set<Int64>()
        repeat {
            var query = scope + [URLQueryItem(name: "limit", value: "100")]
            if let until { query.append(URLQueryItem(name: "until", value: String(until))) }
            let data = try await vercelRequest("/v9/projects", query: query, token: token)
            let page = try ProjectsCore.vercelProjects(data)
            for project in page.projects { projects[project.id] = project }
            until = page.pagination?.next
        } while until.map({ seen.insert($0).inserted }) == true
        return projects
    }

    private static func vercelDeployments(limit: Int, scope: [URLQueryItem], scopeID: String?, token: String)
        async throws -> [ProjectDeployment] {
        let data = try await vercelRequest("/v7/deployments",
                                         query: scope + [URLQueryItem(name: "limit", value: String(limit))], token: token)
        let now = Date()
        return try ProjectsCore.vercel(data, scope: scopeID ?? "personal").map { observation in
            var observation = observation
            observation.observedAt = now
            return observation
        }
    }

    private static func sentry(_ token: String) async throws -> ProjectsScopes<ProjectSentry> {
        let orgs: [ProjectsSentryOrganization] = try await sentryPages(
            host: ProjectsSentryOrganization.host, path: ProjectsSentryOrganization.path, token: token)
        var targets: [ProjectsScope: ProjectsSentryOrganization] = [:]
        for org in orgs { targets[ProjectsScope(id: org.slug, label: org.slug)] = org }
        return await fetchScopes(targets) { org in
            let base = ProjectsSentryOrganization.path + org.slug + "/"
            async let projects: [ProjectsCore.SentryProject] = sentryPages(
                host: org.regionHost, path: base + "projects/", token: token)
            async let issues: [ProjectsCore.SentryIssue] = sentryPages(
                host: org.regionHost, path: org.issuesPath, query: [
                    URLQueryItem(name: "query", value: "is:unresolved firstSeen:-24h"),
                    URLQueryItem(name: "environment", value: "production"),
                    URLQueryItem(name: "statsPeriod", value: "24h"),
                    URLQueryItem(name: "limit", value: "100")
                ], token: token)
            return try await .loaded(ProjectsCore.sentry(issues, projects: projects, org: org))
        }
    }

    private static func sentryPages<Item: Decodable>(host: String, path: String, query: [URLQueryItem] = [],
                                                      token: String) async throws -> [Item] {
        var all: [Item] = []
        var cursor: String?
        var seen = Set<String>()
        repeat {
            let parameters = query + (cursor.map { [URLQueryItem(name: "cursor", value: $0)] } ?? [])
            let (data, response) = try await request(host: host, path: path, query: parameters, token: token)
            all += try ProjectsCore.sentryPage(data, as: Item.self)
            let links = response.value(forHTTPHeaderField: "Link") ?? ""
            let next = links.split(separator: ",").first { $0.contains("rel=\"next\"") && $0.contains("results=\"true\"") }
            cursor = next?.components(separatedBy: "cursor=\"").dropFirst().first?.split(separator: "\"").first.map(String.init)
        } while cursor.map({ seen.insert($0).inserted }) == true
        return all
    }
}
