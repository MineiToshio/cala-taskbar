import Combine
import Foundation

@MainActor
final class VercelTabStore: ObservableObject {
    struct DetailRead {
        var data: VercelCore.Detail?
        var problem: ProjectsProblem?
        var loading = false
        var attemptedAt = Date.distantPast
    }

    struct BillingRead {
        var summary: VercelBilling.Summary?
        var problem: VercelBilling.Problem?
        var loading = false
        var attemptedAt = Date.distantPast
    }

    @Published private(set) var hasToken = false
    @Published private(set) var tokenRevision = 0
    @Published private(set) var directory: VercelCore.Directory?
    @Published private(set) var directoryProblem: ProjectsProblem?
    @Published private(set) var updatedAt: Date?
    @Published private(set) var refreshing = false
    @Published private(set) var rateLimit: VercelCore.RateLimit?
    @Published private(set) var details: [String: DetailRead] = [:]
    @Published private(set) var billing: [String: BillingRead] = [:]

    private let freshness: TimeInterval = 120
    private var lastAttempt = Date.distantPast
    private var directoryTask: Task<Void, Never>?
    private var detailTasks: [String: Task<Void, Never>] = [:]
    private var billingTasks: [String: Task<Void, Never>] = [:]

    func setTokenPresence(_ stored: Bool) {
        if stored != hasToken { reset(hasToken: stored) }
    }

    func reset(hasToken: Bool) {
        directoryTask?.cancel()
        directoryTask = nil
        for task in detailTasks.values { task.cancel() }
        detailTasks.removeAll()
        details.removeAll()
        retainBilling(for: [])
        directory = nil
        directoryProblem = nil
        rateLimit = nil
        updatedAt = nil
        lastAttempt = .distantPast
        refreshing = false
        self.hasToken = hasToken
        tokenRevision += 1
    }

    private func canRead(at date: Date) -> Bool {
        hasToken && (rateLimit?.retryAt ?? .distantPast) <= date
    }

    func refresh(force: Bool = false, projectID: String? = nil) {
        let now = Date()
        guard canRead(at: now), directoryTask == nil else { return }
        guard force || now.timeIntervalSince(lastAttempt) >= freshness else {
            refreshBilling(force: false)
            return
        }
        lastAttempt = now
        refreshing = true
        rateLimit = nil
        let previous = directory
        directoryTask = Task {
            do {
                let (value, issue) = try await ProjectsFetch.vercelDirectory(previous: previous)
                guard !Task.isCancelled else { return }
                if let previous, previous.account.id != value.account.id {
                    for task in detailTasks.values { task.cancel() }
                    detailTasks.removeAll()
                    details.removeAll()
                    retainBilling(for: [])
                }
                directory = value
                ProjectIconStore.shared.update(links: Self.iconLinks(value), completeTeams: Self.iconTeams(value),
                                               knownTeams: Self.iconKnownTeams(value))
                directoryProblem = issue
                updatedAt = Date()
                let visibleIDs = Set(value.groups.flatMap(\.projects).map(\.id))
                details = details.filter { visibleIDs.contains($0.key) }
                for id in Array(detailTasks.keys) where !visibleIDs.contains(id) {
                    detailTasks.removeValue(forKey: id)?.cancel()
                }
            } catch {
                guard !Task.isCancelled else { return }
                noteTokenProblem(error)
                if let limit = error as? VercelCore.RateLimit {
                    record(limit)
                } else {
                    let problem = ProjectsProblem(error)
                    directoryProblem = problem
                    if problem.isTokenRejection {
                        directory = nil
                        updatedAt = nil
                        for task in detailTasks.values { task.cancel() }
                        detailTasks.removeAll()
                        details.removeAll()
                        retainBilling(for: [])
                    }
                }
            }
            refreshing = false
            directoryTask = nil
            refreshBilling(force: force)
            if let projectID, let group = directory?.groups.first(where: { $0.projects.contains { $0.id == projectID } }),
               let project = group.projects.first(where: { $0.id == projectID }) {
                loadDetail(project, teamID: group.teamID, plan: group.plan, force: true)
            }
        }
    }

    /// Every project of the directory, as the icon store sees it.
    static func iconLinks(_ directory: VercelCore.Directory) -> [ProjectIconCore.Link] {
        directory.groups.flatMap { group in
            group.projects.map { $0.iconLink(teamID: group.teamID ?? directory.account.defaultTeamId) }
        }
    }

    /// The teams whose project list was read in full ("" stands for a group without a team).
    static func iconTeams(_ directory: VercelCore.Directory) -> Set<String> {
        Set(directory.groups.filter(\.complete).map { $0.teamID ?? directory.account.defaultTeamId ?? "" })
    }

    /// Every team of the account: the directory is only built from a full teams list.
    static func iconKnownTeams(_ directory: VercelCore.Directory) -> Set<String> {
        Set(directory.groups.map { $0.teamID ?? directory.account.defaultTeamId ?? "" })
            .union([directory.account.defaultTeamId ?? ""])
    }

    /// A token that must be pasted again hides the tab right away (after this task has recorded its result).
    private func noteTokenProblem(_ error: Error) {
        guard (error as? ProjectsProblem) == .unreadableToken else { return }
        Task { ProjectsService.shared.tokenNeedsRepaste(.vercel) }
    }

    private func retainBilling(for teamIDs: Set<String>) {
        for id in Array(billingTasks.keys) where !teamIDs.contains(id) {
            billingTasks.removeValue(forKey: id)?.cancel()
        }
        if billing.keys.contains(where: { !teamIDs.contains($0) }) {
            billing = billing.filter { teamIDs.contains($0.key) }
        }
    }

    private func refreshBilling(force: Bool) {
        let teamIDs = Set(directory?.groups.compactMap(\.billingTeamID) ?? [])
        retainBilling(for: teamIDs)
        let now = Date()
        guard canRead(at: now) else { return }
        for id in teamIDs where billingTasks[id] == nil {
            var read = billing[id] ?? BillingRead()
            guard VercelBilling.canRefresh(lastAttempt: read.attemptedAt, retryAt: read.problem?.retryAt,
                                           now: now, force: force) else { continue }
            read.attemptedAt = now
            read.loading = true
            billing[id] = read
            billingTasks[id] = Task {
                do {
                    let summary = try await ProjectsFetch.vercelBilling(teamID: id, now: now)
                    guard !Task.isCancelled else { return }
                    read.summary = summary
                    read.problem = nil
                } catch {
                    guard !Task.isCancelled else { return }
                    noteTokenProblem(error)
                    read.summary = read.summary?.current(at: Date())
                    read.problem = (error as? VercelBilling.Problem) ?? .request(ProjectsProblem(error))
                }
                read.loading = false
                billing[id] = read
                billingTasks.removeValue(forKey: id)
            }
        }
    }

    func loadDetail(_ project: VercelCore.Project, teamID: String?, plan: String?, force: Bool = false) {
        let now = Date()
        var read = details[project.id] ?? DetailRead()
        guard canRead(at: now), detailTasks[project.id] == nil,
              force || now.timeIntervalSince(read.attemptedAt) >= freshness else { return }
        read.attemptedAt = now
        read.loading = true
        details[project.id] = read
        rateLimit = nil
        detailTasks[project.id] = Task {
            do {
                let environments = VercelCore.readsCustomEnvironments(project: project, teamID: teamID, plan: plan)
                let data = try await ProjectsFetch.vercelDetail(project, teamID: teamID, environments: environments)
                guard !Task.isCancelled else { return }
                read.data = data
                read.problem = nil
            } catch {
                guard !Task.isCancelled else { return }
                noteTokenProblem(error)
                if let limit = error as? VercelCore.RateLimit {
                    record(limit)
                } else {
                    read.problem = ProjectsProblem(error)
                }
            }
            read.loading = false
            details[project.id] = read
            detailTasks.removeValue(forKey: project.id)
        }
    }

    private func record(_ limit: VercelCore.RateLimit) {
        if limit.retryAt > (rateLimit?.retryAt ?? .distantPast) { rateLimit = limit }
    }
}

extension ProjectsFetch {
    private struct VercelUserResponse: Decodable { let user: VercelCore.Account }

    static func vercelBilling(teamID: String, now: Date) async throws -> VercelBilling.Summary {
        let (data, _) = try await request(host: "api.vercel.com", path: "/v1/billing/charges",
                                          query: VercelBilling.query(teamID: teamID, now: now),
                                          token: vercelTabToken(), accept: "application/jsonl, application/json;q=0.9, */*;q=0.8") { body, http in
            if http.statusCode == 403,
               VercelCore.requestProblem(status: http.statusCode, retryAfter: nil, reset: nil, body: body)
                as? ProjectsProblem == .invalidToken {
                return VercelBilling.Problem.unauthorized
            }
            return VercelBilling.responseProblem(status: http.statusCode,
                                                 retryAfter: http.value(forHTTPHeaderField: "Retry-After"),
                                                 reset: http.value(forHTTPHeaderField: "X-RateLimit-Reset"))
        }
        try Task.checkCancellation()
        return try VercelBilling.summarize(data, now: now)
    }

    static func vercelDirectory(previous: VercelCore.Directory?) async throws
        -> (VercelCore.Directory, ProjectsProblem?) {
        let token = try vercelTabToken()
        let decoder = JSONDecoder()
        let accountData = try await vercelTabRequest("/v2/user", token: token)
        let account: VercelCore.Account
        if let wrapped = try? decoder.decode(VercelUserResponse.self, from: accountData) {
            account = wrapped.user
        } else {
            account = try decoder.decode(VercelCore.Account.self, from: accountData)
        }
        let teams: [VercelCore.Team] = try await vercelPages("/v2/teams", cursorKey: "until", token: token)
        var teamIDs = Set<String>()
        var scopes: [VercelCore.Team] = teams.filter { teamIDs.insert($0.id).inserted }
        if let id = account.defaultTeamId, teamIDs.insert(id).inserted {
            scopes.append(.init(id: id, slug: nil, name: nil, billing: nil))
        }
        scopes.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        // An unscoped request resolves to defaultTeamId when Vercel returns one.
        let targets: [VercelCore.Team?] = scopes.map(Optional.some) + (account.defaultTeamId == nil ? [nil] : [])
        var groups: [VercelCore.Group] = []
        var projectIDs = Set<String>()
        var issue: ProjectsProblem?
        for team in targets {
            try Task.checkCancellation()
            let old = previous?.account.id == account.id ? previous?.groups.first { $0.teamID == team?.id } : nil
            var info = team
            if let team {
                do {
                    let data = try await vercelTabRequest("/v2/teams/\(team.id)", token: token)
                    info = try decoder.decode(VercelCore.Team.self, from: data)
                } catch {
                    issue = try vercelScopeProblem(error)
                }
            }

            let items: [VercelCore.Project]
            var complete = true
            do {
                items = try await vercelPages("/v10/projects", cursorKey: "from", teamID: team?.id, token: token,
                                              allowNoDefault: team == nil)
            } catch {
                let problem = try vercelScopeProblem(error)
                issue = problem
                complete = false
                items = problem.invalidatesScope ? [] : old?.projects ?? []
            }
            let unique = items.filter { projectIDs.insert($0.id).inserted }
            if team != nil || !unique.isEmpty || scopes.isEmpty {
                groups.append(.init(teamID: team?.id, slug: info?.slug ?? team?.slug ?? old?.slug,
                                    name: info?.name ?? team?.name ?? old?.name,
                                    plan: info?.billing?.plan ?? team?.billing?.plan ?? old?.plan, projects: unique,
                                    complete: complete))
            }
        }
        return (VercelCore.Directory(account: account, groups: groups), issue)
    }

    static func vercelDetail(_ project: VercelCore.Project, teamID: String?,
                             environments: Bool) async throws -> VercelCore.Detail {
        let token = try vercelTabToken()
        let scope = vercelTeamQuery(teamID)
        async let deploymentData = vercelTabRequest("/v7/deployments", query: scope + [
            URLQueryItem(name: "projectId", value: project.id),
            URLQueryItem(name: "limit", value: "\(VercelCore.recentDeploymentLimit)")
        ], token: token)
        // Every domain of every environment; the view classifies them from their raw fields.
        async let domainItems: [VercelCore.Domain] = vercelPages("/v9/projects/\(project.id)/domains",
                                                                 cursorKey: "until", teamID: teamID, token: token)
        // Not paginated, so not through vercelPages (which would add limit=100).
        async let environmentData: Data? = environments
            ? vercelTabRequest("/v9/projects/\(project.id)/custom-environments", query: scope, token: token) : nil

        let page = try JSONDecoder().decode(VercelCore.Page<VercelCore.Deployment>.self, from: await deploymentData)
        var detail = VercelCore.Detail(deployments: VercelCore.recentDeployments(page.items))
        // A failed side read, a rate limit included, falls back to list data and keeps the deployments.
        do {
            detail.domains = VercelCore.domainEntries(try await domainItems.map(\.entry))
        } catch {
            detail.domainError = try vercelSideProblem(error)
        }
        do {
            if let data = try await environmentData {
                detail.environments = try JSONDecoder().decode(VercelCore.Page<VercelCore.Lossy<VercelCore.CustomEnvironment>>.self,
                                                               from: data).items.compactMap(\.value)
            }
        } catch {
            // Without names, those domains group under "Other".
            _ = try vercelSideProblem(error)
        }
        return detail
    }

    private static func vercelSideProblem(_ error: Error) throws -> ProjectsProblem {
        try Task.checkCancellation()
        guard let problem = VercelCore.sideReadProblem(error) else { throw error }
        return problem
    }

    private static func vercelScopeProblem(_ error: Error) throws -> ProjectsProblem {
        try Task.checkCancellation()
        if error is VercelCore.RateLimit { throw error }
        let problem = ProjectsProblem(error)
        if problem == .invalidToken { throw problem }
        return problem
    }

    private static func vercelTabToken() throws -> String {
        guard let token = try ProjectsTokenStore.shared.token(.vercel) else { throw ProjectsProblem.keychain }
        return token
    }

    private static func vercelTeamQuery(_ teamID: String?) -> [URLQueryItem] {
        teamID.map { [URLQueryItem(name: "teamId", value: $0)] } ?? []
    }

    private static func vercelPages<Item: Decodable>(_ path: String, cursorKey: String, teamID: String? = nil,
                                                      query: [URLQueryItem] = [], token: String,
                                                      allowNoDefault: Bool = false) async throws -> [Item] {
        let base = query + vercelTeamQuery(teamID) + [URLQueryItem(name: "limit", value: "100")]
        var items: [Item] = []
        var cursor: String?
        var seen = Set<String>()
        repeat {
            let parameters = base + (cursor.map { [URLQueryItem(name: cursorKey, value: $0)] } ?? [])
            let data = try await vercelTabRequest(path, query: parameters, token: token, allowNoDefault: allowNoDefault)
            let page = try JSONDecoder().decode(VercelCore.Page<Item>.self, from: data)
            items.append(contentsOf: page.items)
            cursor = page.next
            if let cursor, !seen.insert(cursor).inserted { throw ProjectsProblem.response }
        } while cursor != nil
        return items
    }

    private static func vercelTabRequest(_ path: String, query: [URLQueryItem] = [], token: String,
                                         allowNoDefault: Bool = false) async throws -> Data {
        let (data, response) = try await request(host: "api.vercel.com", path: path, query: query, token: token) { body, http in
            if allowNoDefault && http.statusCode == 401 { return nil }
            return VercelCore.requestProblem(status: http.statusCode,
                                            retryAfter: http.value(forHTTPHeaderField: "Retry-After"),
                                            reset: http.value(forHTTPHeaderField: "X-RateLimit-Reset"), body: body)
        }
        return allowNoDefault && response.statusCode == 401 ? Data("[]".utf8) : data
    }
}
