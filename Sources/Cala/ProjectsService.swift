import AppKit
import Combine
import Foundation

enum ProjectsConnection: Equatable, Sendable {
    case checking, disconnected, saved, connected, partial([ProjectsScope: ProjectsProblem]), failed(ProjectsProblem)

    var clearsData: Bool { self == .disconnected || self == .failed(.invalidToken) }

    var canDisconnect: Bool {
        switch self {
        case .saved, .connected, .partial, .failed: true
        case .checking, .disconnected: false
        }
    }
}

@MainActor
final class ProjectsService: ObservableObject {
    static let shared = ProjectsService()

    private struct Display {
        var status: ProjectsGitHubStatus = .checking
        var snapshot: ProjectsSnapshot?
        var updatedAt: Date?
    }

    @Published private var display = Display()
    var githubStatus: ProjectsGitHubStatus { display.status }
    var snapshot: ProjectsSnapshot? { display.snapshot }
    var updatedAt: Date? { display.updatedAt }
    @Published private(set) var connections: [ProjectsProvider: ProjectsConnection] = [:]
    @Published private(set) var refreshing = false

    var available: Bool { githubStatus != .missing && githubStatus != .checking }

    private var store: ConfigStore?
    private var runID: UUID?
    private var changingTokens = Set<ProjectsProvider>()
    private var timer: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var lastAttempt = Date.distantPast
    private var gh: String?
    private var github: ProjectsGitHub?
    private var deployments: [String: [ProjectDeployment]] = [:]
    private var sentry: [String: [ProjectSentry]] = [:]
    private var verifiedLogin: String?
    private var githubFailures: [ProjectFailure]?
    private var deployAlerts = ProjectsDeployAlertHistory()

    func start(store: ConfigStore) {
        guard self.store == nil else { return }
        self.store = store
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
        display = Display()
        timer?.cancel()
        timer = nil
        cancelRefresh()
        store = nil
        runID = nil
        github = nil
        verifiedLogin = nil
        deployments.removeAll()
        sentry.removeAll()
        connections.removeAll()
        githubFailures = nil
        deployAlerts = ProjectsDeployAlertHistory()
        lastAttempt = .distantPast
    }

    func panelOpened() {
        if Date().timeIntervalSince(lastAttempt) >= 20 { refresh() }
    }

    func refresh() {
        guard store != nil, refreshTask == nil, changingTokens.isEmpty else { return }
        refreshing = true
        lastAttempt = Date()
        let cachedGH = gh
        let (events, continuation) = AsyncStream.makeStream(of: ProjectsFetch.Event.self)
        let worker = Task.detached(priority: .utility) {
            await ProjectsFetch.refresh(cachedGH: cachedGH, publish: { continuation.yield($0) })
            continuation.finish()
        }
        refreshTask = Task {
            await withTaskCancellationHandler {
                var githubFresh = false
                var vercelFresh: ProjectsScopes<ProjectDeployment>?
                for await event in events {
                    guard !Task.isCancelled else { return }
                    MenuTracking.noteSource("projects.result")
                    switch event {
                    case .github(let path, let result):
                        applyGitHub(result, path: path)
                        githubFresh = result.data != nil
                    case .vercel(let result):
                        applyVercel(result)
                        vercelFresh = result.data
                    case .sentry(let result):
                        applySentry(result)
                    }
                    if githubFresh, let refresh = vercelFresh, let github {
                        notify(deployAlerts.update(refresh, github: github, now: Date()))
                        vercelFresh = nil
                    }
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

    /// Settings can check setup even while the tray item is hidden.
    func checkSettings(force: Bool) async {
        if store != nil {
            if force { refresh() } else { panelOpened() }
            return
        }
        let cachedGH = gh
        let worker = Task.detached(priority: .utility) {
            let path = ProjectsFetch.findGH(cached: cachedGH)
            let github = ProjectsFetch.github(path)
            return (path, github.status, ProjectsProvider.allCases.map { ($0, ProjectsFetch.saved($0)) })
        }
        let (path, status, states) = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        guard !Task.isCancelled, store == nil else { return }
        gh = path
        display = Display(status: status)
        for (provider, state) in states where connection(provider) == .checking { connections[provider] = state }
    }

    func save(_ token: String?, for provider: ProjectsProvider) async throws {
        let token = token?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let token, token.isEmpty || token.contains(where: { $0.isWhitespace || $0.isNewline }) {
            throw ProjectsProblem.invalidToken
        }
        guard changingTokens.insert(provider).inserted else { throw ProjectsProblem.keychain }
        cancelRefresh()
        defer {
            changingTokens.remove(provider)
            refresh()
        }
        try await Task.detached(priority: .userInitiated) { try ProjectsKeychain.save(token, for: provider) }.value
        connections[provider] = token == nil ? .disconnected : .saved
        switch provider {
        case .vercel: deployments.removeAll(); deployAlerts = ProjectsDeployAlertHistory()
        case .sentry: sentry.removeAll()
        }
        rebuild()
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
            github = nil
            display = Display(status: result.status)
            if result.status == .signedOut || result.status == .missing {
                verifiedLogin = nil
                githubFailures = nil
                deployAlerts = ProjectsDeployAlertHistory()
            }
            return
        }
        if verifiedLogin != fresh.login {
            verifiedLogin = fresh.login
            githubFailures = nil
            deployAlerts = ProjectsDeployAlertHistory()
        }
        github = fresh
        let snapshot = merged(fresh)
        display = Display(status: result.status, snapshot: snapshot, updatedAt: Date())
        let alerts = ProjectsCore.newlyFailed(previous: githubFailures, current: snapshot.githubFailures)
        githubFailures = snapshot.githubFailures
        notify(alerts)
    }

    private func applyVercel(_ result: ProjectsFetch.Remote<ProjectDeployment>) {
        connections[.vercel] = result.status
        if let data = result.data {
            deployments = data.merging(previous: deployments)
        } else if result.status.clearsData {
            deployments.removeAll()
            deployAlerts = ProjectsDeployAlertHistory()
        }
        rebuild()
    }

    private func applySentry(_ result: ProjectsFetch.Remote<ProjectSentry>) {
        connections[.sentry] = result.status
        if let data = result.data {
            sentry = data.merging(previous: sentry)
        } else if result.status.clearsData {
            sentry.removeAll()
        }
        rebuild()
    }

    private func merged(_ github: ProjectsGitHub) -> ProjectsSnapshot {
        ProjectsCore.merge(github: github, deployments: deployments.values.flatMap { $0 },
                           sentry: sentry.values.flatMap { $0 }, now: Date())
    }

    private func rebuild() {
        guard let github else { return }
        display.snapshot = merged(github)
    }

    private func notify(_ alerts: [ProjectFailure]) {
        guard let runID, !alerts.isEmpty, store?.config.projectsNotify == true else { return }
        CalaNotifications.authorized { [weak self] center in
            guard let self, self.runID == runID, self.store?.config.projectsNotify == true,
                  let snapshot = self.snapshot else { return }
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

private enum ProjectsFetch {
    struct Remote<Value: Sendable>: Sendable {
        let status: ProjectsConnection
        var data: ProjectsScopes<Value>? = nil
    }

    enum Event: Sendable {
        case github(String?, ProjectsGitHubRead)
        case vercel(Remote<ProjectDeployment>)
        case sentry(Remote<ProjectSentry>)
    }

    static func refresh(cachedGH: String?, publish: @Sendable (Event) -> Void) async {
        let path = findGH(cached: cachedGH)
        await withTaskGroup(of: Event.self) { group in
            group.addTask { .github(path, github(path)) }
            group.addTask { .vercel(await remote(.vercel, enabled: path != nil, fetch: vercel)) }
            group.addTask { .sentry(await remote(.sentry, enabled: path != nil, fetch: sentry)) }
            for await event in group where !Task.isCancelled { publish(event) }
        }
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

    static func github(_ path: String?) -> ProjectsGitHubRead {
        guard let path else { return ProjectsGitHubRead(status: .missing) }
        return ProjectsCore.refreshGitHub(now: Date()) { arguments, includeErrors in
            try command(path, arguments, includeErrors: includeErrors)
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

    static func saved(_ provider: ProjectsProvider) -> ProjectsConnection {
        do { return try ProjectsKeychain.hasToken(provider) ? .saved : .disconnected }
        catch { return .failed(.keychain) }
    }

    private static func remote<Value: Sendable>(_ provider: ProjectsProvider, enabled: Bool,
                                                fetch: (String) async throws -> ProjectsScopes<Value>) async -> Remote<Value> {
        guard enabled else { return Remote(status: saved(provider)) }
        do {
            try Task.checkCancellation()
            guard let token = try ProjectsKeychain.token(provider) else { return Remote(status: .disconnected) }
            let value = try await fetch(token)
            let problems = value.failures
            return Remote(status: problems.isEmpty ? .connected : .partial(problems), data: value)
        } catch {
            let problem = ProjectsProblem(error)
            return Remote(status: .failed(problem == .accessDenied ? .invalidToken : problem))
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

    private static func request(host: String, path: String, query: [URLQueryItem], token: String)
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
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ProjectsProblem.response }
        if http.statusCode == 401 { throw ProjectsProblem.invalidToken }
        if http.statusCode == 403 { throw ProjectsProblem.accessDenied }
        guard (200..<300).contains(http.statusCode) else { throw ProjectsProblem.response }
        return (data, http)
    }

    private static let vercelHost = "api.vercel.com"

    private static func vercel(_ token: String) async throws -> ProjectsScopes<ProjectDeployment> {
        let personal = ProjectsScope(id: "personal", label: nil)
        var targets: [ProjectsScope: String] = [personal: personal.id]
        var until: Int64?
        var seen = Set<Int64>()
        repeat {
            var query = [URLQueryItem(name: "limit", value: "100")]
            if let until { query.append(URLQueryItem(name: "until", value: String(until))) }
            let (data, _) = try await request(host: vercelHost, path: "/v2/teams", query: query, token: token)
            let page = try ProjectsCore.vercelTeams(data)
            for team in page.teams {
                targets[ProjectsScope(id: team.id, label: team.slug ?? team.id)] = team.id
            }
            until = page.pagination?.next
        } while until.map({ seen.insert($0).inserted }) == true

        return await fetchScopes(targets) { scopeID in
            try await vercelScope(team: scopeID == personal.id ? nil : scopeID, token: token)
        }
    }

    private static func vercelScope(team: String?, token: String) async throws -> ProjectsScopes<ProjectDeployment>.Outcome {
        let scope = team.map { [URLQueryItem(name: "teamId", value: $0)] } ?? []
        async let recent = vercelDeployments(limit: 100, scope: scope, scopeID: team, token: token)
        async let ids = vercelProjectIDs(scope: scope, token: token)
        let (head, directory) = try await (recent, ids)
        return await ProjectsCore.vercelProjectDeployments(recent: head, directory: directory) { project, production in
            var query = scope + [URLQueryItem(name: "projectId", value: project)]
            if production { query.append(URLQueryItem(name: "target", value: "production")) }
            return try await vercelDeployments(limit: 1, scope: query, scopeID: team, token: token)
        }
    }

    private static func vercelProjectIDs(scope: [URLQueryItem], token: String) async throws -> Set<String> {
        var ids = Set<String>()
        var until: Int64?
        var seen = Set<Int64>()
        repeat {
            var query = scope + [URLQueryItem(name: "limit", value: "100")]
            if let until { query.append(URLQueryItem(name: "until", value: String(until))) }
            let (data, _) = try await request(host: vercelHost, path: "/v9/projects", query: query, token: token)
            let page = try ProjectsCore.vercelProjects(data)
            ids.formUnion(page.projects.map(\.id))
            until = page.pagination?.next
        } while until.map({ seen.insert($0).inserted }) == true
        return ids
    }

    private static func vercelDeployments(limit: Int, scope: [URLQueryItem], scopeID: String?, token: String)
        async throws -> [ProjectDeployment] {
        let (data, _) = try await request(host: vercelHost, path: "/v6/deployments",
                                         query: scope + [URLQueryItem(name: "limit", value: String(limit))], token: token)
        return try ProjectsCore.vercel(data, scope: scopeID ?? "personal")
    }

    private static func sentry(_ token: String) async throws -> ProjectsScopes<ProjectSentry> {
        let orgs: [ProjectsSentryOrganization] = try await sentryPages(
            host: "sentry.io", path: "/api/0/organizations/", token: token)
        var targets: [ProjectsScope: ProjectsSentryOrganization] = [:]
        for org in orgs { targets[ProjectsScope(id: org.slug, label: org.slug)] = org }
        return await fetchScopes(targets) { org in
            let base = "/api/0/organizations/\(org.slug)/"
            async let projects: [ProjectsCore.SentryProject] = sentryPages(
                host: org.regionHost, path: base + "projects/", token: token)
            async let issues: [ProjectsCore.SentryIssue] = sentryPages(
                host: org.regionHost, path: base + "issues/", query: [
                    URLQueryItem(name: "query", value: "is:unresolved firstSeen:-24h"),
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
