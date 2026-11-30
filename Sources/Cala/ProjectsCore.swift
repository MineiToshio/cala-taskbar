import Foundation

enum ProjectCheck: String, Sendable {
    case success, failure, pending, none

    init(github: String?) {
        switch github {
        case "SUCCESS": self = .success
        case "FAILURE", "ERROR": self = .failure
        case "PENDING", "EXPECTED": self = .pending
        default: self = .none
        }
    }
}

enum ProjectReview: String, Sendable {
    case approved = "APPROVED"
    case changesRequested = "CHANGES_REQUESTED"
    case draft
}

struct ProjectPullRequest: Identifiable, Sendable {
    let repository: String
    let number: Int
    let title: String
    let author: String?
    let url: URL
    let createdAt: Date
    let updatedAt: Date
    let checks: ProjectCheck
    let review: ProjectReview?

    var id: String { "\(repository.lowercased())#\(number)" }
    var label: String { "\(repository) #\(number)" }
}

struct ProjectRepository: Sendable {
    let name: String
    let nameWithOwner: String
    let url: URL
    let pushedAt: Date
    let branch: String?
    let checks: ProjectCheck

    var id: String { nameWithOwner.lowercased() }
    var owner: String { String(nameWithOwner.prefix(while: { $0 != "/" })) }
    var actionsURL: URL? { branch.map { _ in url.appendingPathComponent("actions") } }
}

struct ProjectsGitHub: Sendable {
    let login: String
    let reviews: [ProjectPullRequest]
    let own: [ProjectPullRequest]
    let repositories: [ProjectRepository]
    var moreReviews = false
    var moreOwn = false
    var repositoryNamesIncomplete = false
    var inactiveRepositoryNames = Set<String>()
}

enum ProjectDeployState: String, Sendable {
    case ready, building, failed, canceled, unknown

    init(vercel: String?) {
        switch vercel {
        case "READY": self = .ready
        case "BUILDING", "QUEUED", "INITIALIZING": self = .building
        case "ERROR": self = .failed
        case "CANCELED": self = .canceled
        default: self = .unknown
        }
    }
}

struct ProjectDeployment: Sendable {
    let deploymentID: String?
    let projectID: String
    let apiProjectID: String?
    let name: String
    let repository: String?
    let createdAt: Date
    let production: Bool
    let state: ProjectDeployState
    let siteURL: URL?
    let inspectorURL: URL?
}

struct ProjectsSentryOrganization: Decodable, Sendable {
    struct Links: Decodable, Sendable {
        let regionUrl: String?
        let organizationUrl: String?
    }

    let slug: String
    let links: Links?

    var regionHost: String {
        guard let url = ProjectsCore.webURL(links?.regionUrl), url.scheme == "https",
              let host = url.host?.lowercased(), host == "sentry.io" || host.hasSuffix(".sentry.io") else {
            return "sentry.io"
        }
        return host
    }

    func issuesURL(projectID: String) -> URL? {
        guard let base = ProjectsCore.webURL(links?.organizationUrl)
            ?? ProjectsCore.webURL("https://\(slug).sentry.io") else { return nil }
        var url = URLComponents(url: base.appendingPathComponent("issues/"), resolvingAgainstBaseURL: false)
        url?.queryItems = [URLQueryItem(name: "project", value: projectID)]
        return url?.url
    }
}

struct ProjectSentry: Sendable {
    let organization: String
    let slug: String
    let newIssues: Int
    let issuesURL: URL?
}

struct TrayProject: Identifiable, Sendable {
    let repository: ProjectRepository
    let deployment: ProjectDeployment?
    let sentry: ProjectSentry?

    var id: String { repository.id }
    let activity: Date
    var productionFailed: Bool { deployment?.production == true && deployment?.state == .failed }
}

struct ProjectFailure: Hashable, Sendable {
    enum Kind: String, Sendable { case pullRequest, ci, deploy }

    let kind: Kind
    let id: String
    let label: String

    var notificationID: String { "projects|\(kind.rawValue)|\(id)|failure" }
}

struct ProjectsSnapshot: Sendable {
    let reviews: [ProjectPullRequest]
    let own: [ProjectPullRequest]
    let projects: [TrayProject]
    var moreReviews = false
    var moreOwn = false

    var attentionCount: Int {
        reviews.count + own.filter { $0.checks == .failure }.count
            + projects.filter { $0.repository.checks == .failure }.count
            + projects.filter(\.productionFailed).count
            + projects.filter { ($0.sentry?.newIssues ?? 0) > 0 }.count
    }

    var hasFailure: Bool {
        attentionCount > reviews.count
    }

    var githubFailures: [ProjectFailure] {
        own.filter { $0.checks == .failure }.map { ProjectFailure(kind: .pullRequest, id: $0.id, label: $0.label) }
            + projects.filter { $0.repository.checks == .failure }.map {
                ProjectFailure(kind: .ci, id: $0.id, label: $0.repository.nameWithOwner)
            }
    }

    var deployFailures: [ProjectFailure] {
        projects.filter(\.productionFailed).map {
            ProjectFailure(kind: .deploy, id: $0.id, label: $0.repository.nameWithOwner)
        }
    }
}

enum ProjectsProblem: Error, Equatable, Sendable {
    case invalidToken, accessDenied, keychain, timeout, network, response

    init(_ error: Error) {
        if let problem = error as? ProjectsProblem { self = problem }
        else if error is DecodingError { self = .response }
        else if let error = error as? URLError, error.code == .timedOut { self = .timeout }
        else { self = .network }
    }
}

enum ProjectsGitHubStatus: Equatable, Sendable {
    case checking, missing, signedOut, connected(String), failed(ProjectsProblem)
}

struct ProjectsGitHubRead: Sendable {
    let status: ProjectsGitHubStatus
    var data: ProjectsGitHub? = nil
    var verifiedLogin: String? = nil

    func retains(previousLogin: String?) -> Bool {
        guard case .failed = status, let previousLogin, let verifiedLogin else { return false }
        return previousLogin.caseInsensitiveCompare(verifiedLogin) == .orderedSame
    }
}

struct ProjectsScope: Hashable, Sendable {
    let id: String
    let label: String?
}

struct ProjectsScopes<Item: Sendable>: Sendable {
    enum Outcome: Sendable {
        case loaded([Item])
        case partial([Item], [String: ProjectsProblem])
        case failed(ProjectsProblem)
    }

    let outcomes: [ProjectsScope: Outcome]

    var failures: [ProjectsScope: ProjectsProblem] {
        var result: [ProjectsScope: ProjectsProblem] = [:]
        for (scope, outcome) in outcomes {
            switch outcome {
            case .loaded: break
            case .failed(let problem): result[scope] = problem
            case .partial(_, let problems):
                for (project, problem) in problems {
                    let label = [scope.label, project].compactMap { $0 }.joined(separator: " / ")
                    result[ProjectsScope(id: "\(scope.id)/\(project)", label: label)] = problem
                }
            }
        }
        return result
    }

    func merging(previous: [String: [Item]]) -> [String: [Item]] {
        var merged: [String: [Item]] = [:]
        for (scope, outcome) in outcomes {
            switch outcome {
            case .loaded(let items), .partial(let items, _): merged[scope.id] = items
            case .failed(.accessDenied), .failed(.invalidToken): break
            case .failed: merged[scope.id] = previous[scope.id]
            }
        }
        return merged
    }
}

struct ProjectsDeployAlertHistory {
    private var failuresByScope: [String: [String: [ProjectFailure]]] = [:]

    mutating func update(_ refresh: ProjectsScopes<ProjectDeployment>, github: ProjectsGitHub, now: Date) -> [ProjectFailure] {
        var seen = Set(failuresByScope.values.flatMap { $0.values.flatMap { $0.map(\.notificationID) } })
        let currentScopes = Set(refresh.outcomes.keys.map(\.id))
        failuresByScope = failuresByScope.filter { currentScopes.contains($0.key) }
        var alerts: [ProjectFailure] = []
        for (scope, outcome) in refresh.outcomes {
            let deployments: [ProjectDeployment]
            let failedProjects: [String: ProjectsProblem]
            switch outcome {
            case .failed: continue
            case .loaded(let items): deployments = items; failedProjects = [:]
            case .partial(let items, let problems): deployments = items; failedProjects = problems
            }

            let previous = failuresByScope[scope.id]
            // An inaccessible project keeps its alert baseline while its rows are hidden.
            var next = previous?.filter { failedProjects[$0.key] != nil } ?? [:]
            let snapshot = ProjectsCore.merge(github: github, deployments: deployments, sentry: [], now: now)
            for project in snapshot.projects where project.productionFailed {
                guard let deployment = project.deployment else { continue }
                let failure = ProjectFailure(kind: .deploy, id: project.id, label: project.repository.nameWithOwner)
                next[deployment.projectID, default: []].append(failure)
                if previous != nil, seen.insert(failure.notificationID).inserted { alerts.append(failure) }
            }
            failuresByScope[scope.id] = next
        }
        return alerts
    }
}

enum ProjectsCore {
    private enum GitHubConnection: String, CaseIterable {
        case reviews, own, repos

        var cursorName: String { rawValue + "After" }
    }

    static let githubQuery = githubQuery(cursors: nil)

    private static func githubQuery(cursors: [GitHubConnection: String]?) -> String {
        let requested = GitHubConnection.allCases.filter { cursors == nil || cursors?[$0] != nil }
        let variables = cursors == nil ? "" : "(" + requested.map { "$\($0.cursorName): String!" }.joined(separator: ", ") + ")"
        let pageInfo = "pageInfo { hasNextPage endCursor }"
        func after(_ connection: GitHubConnection) -> String {
            cursors?[connection] == nil ? "" : ", after:$\(connection.cursorName)"
        }

        let repos = requested.contains(.repos) ? """
        repositories(first:20\(after(.repos)), orderBy:{field:PUSHED_AT,direction:DESC},
                     ownerAffiliations:[OWNER,ORGANIZATION_MEMBER], isArchived:false) {
          \(pageInfo)
          nodes {
            name nameWithOwner url pushedAt isPrivate
            defaultBranchRef { name target { ... on Commit { statusCheckRollup { state } } } }
          }
        }
        """ : ""
        let searches = requested.filter { $0 != .repos }.map { connection in
            let qualifier = connection == .reviews ? "review-requested" : "author"
            return """
            \(connection.rawValue): search(query:"is:open is:pr \(qualifier):@me archived:false",
                                         type:ISSUE, first:20\(after(connection))) {
              \(pageInfo)
              nodes { ...ProjectPR }
            }
            """
        }
        let fragment = searches.isEmpty ? "" : """
        fragment ProjectPR on PullRequest {
          number title url createdAt updatedAt isDraft reviewDecision
          author { login }
          repository { nameWithOwner }
          commits(last:1) { nodes { commit { statusCheckRollup { state } } } }
        }
        """
        return """
        query\(variables) {
          viewer {
            login
            \(repos)
          }
          \(searches.joined(separator: "\n"))
        }
        \(fragment)
        """
    }

    private static func githubArguments(cursors: [GitHubConnection: String]?) -> [String] {
        let query = cursors == nil ? githubQuery : githubQuery(cursors: cursors)
        let variables = GitHubConnection.allCases.flatMap { connection -> [String] in
            guard let cursor = cursors?[connection] else { return [] }
            return ["-f", "\(connection.cursorName)=\(cursor)"]
        }
        return ["api", "graphql", "--hostname", "github.com", "-f", "query=\(query)"] + variables
    }

    private struct Nodes<Item: Decodable>: Decodable {
        struct PageInfo: Decodable {
            let hasNextPage: Bool
            let endCursor: String?
        }

        let nodes: [Item?]
        let pageInfo: PageInfo?

        func nextCursor() throws -> String? {
            guard pageInfo?.hasNextPage == true else { return nil }
            guard let cursor = pageInfo?.endCursor, !cursor.isEmpty else { throw ProjectsProblem.response }
            return cursor
        }
    }
    private struct Rollup: Decodable {
        struct Status: Decodable { let state: String }
        let statusCheckRollup: Status?
        var checks: ProjectCheck { ProjectCheck(github: statusCheckRollup?.state) }
    }

    private struct GitHubResponse: Decodable {
        struct Payload: Decodable {
            struct Viewer: Decodable {
                let login: String
                let repositories: Nodes<Repository>?
            }
            let viewer: Viewer
            let reviews: Nodes<PullRequest>?
            let own: Nodes<PullRequest>?
        }

        struct PullRequest: Decodable {
            struct RepositoryName: Decodable { let nameWithOwner: String }
            struct Author: Decodable { let login: String }
            struct Commit: Decodable { let commit: Rollup }

            let number: Int
            let title: String
            let url: String
            let createdAt: Date
            let updatedAt: Date
            let isDraft: Bool
            let reviewDecision: String?
            let author: Author?
            let repository: RepositoryName
            let commits: Nodes<Commit>?

            var model: ProjectPullRequest? {
                guard let link = webURL(url) else { return nil }
                let checks = commits?.nodes.compactMap { $0 }.last?.commit.checks ?? .none
                let review = isDraft ? .draft : reviewDecision.flatMap(ProjectReview.init(rawValue:))
                return ProjectPullRequest(repository: repository.nameWithOwner, number: number, title: title,
                                          author: author?.login, url: link, createdAt: createdAt, updatedAt: updatedAt,
                                          checks: checks, review: review)
            }
        }

        struct Repository: Decodable {
            struct Branch: Decodable {
                let name: String
                let target: Rollup?
            }

            let name: String
            let nameWithOwner: String
            let url: String
            let pushedAt: Date?
            let defaultBranchRef: Branch?

            var model: ProjectRepository? {
                guard let link = webURL(url) else { return nil }
                return ProjectRepository(name: name, nameWithOwner: nameWithOwner, url: link,
                                         pushedAt: pushedAt ?? .distantPast, branch: defaultBranchRef?.name,
                                         checks: defaultBranchRef?.target?.checks ?? .none)
            }
        }

        let data: Payload
    }

    static func github(_ data: Data) throws -> ProjectsGitHub {
        let response = try githubPage(data)
        return ProjectsGitHub(login: response.viewer.login,
                              reviews: response.reviews?.nodes.compactMap { $0?.model }.sorted { $0.updatedAt > $1.updatedAt } ?? [],
                              own: response.own?.nodes.compactMap { $0?.model }.sorted { $0.updatedAt > $1.updatedAt } ?? [],
                              repositories: response.viewer.repositories?.nodes.compactMap { $0?.model } ?? [])
    }

    private static func githubPage(_ data: Data) throws -> GitHubResponse.Payload {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(GitHubResponse.self, from: data).data
    }

    private static let viewerArguments = ["api", "graphql", "--hostname", "github.com", "-f", "query={ viewer { login } }"]
    typealias GitHubCommand = ([String], Bool) throws -> (status: Int32, data: Data)

    static func refreshGitHub(now: Date, command: GitHubCommand) -> ProjectsGitHubRead {
        func viewer() throws -> String {
            let response = try command(viewerArguments, false)
            if response.status == 4 { throw ProjectsProblem.invalidToken }
            guard response.status == 0 else { throw ProjectsProblem.network }
            return try githubPage(response.data).viewer.login
        }

        do {
            let auth = try command(["auth", "status", "--active", "--hostname", "github.com"], true)
            if auth.status != 0 {
                let message = String(decoding: auth.data, as: UTF8.self)
                guard message.contains("unknown flag: --active") else { return ProjectsGitHubRead(status: .signedOut) }
                _ = try viewer()
            }
        } catch let problem as ProjectsProblem where problem == .invalidToken {
            return ProjectsGitHubRead(status: .signedOut)
        } catch {
            return ProjectsGitHubRead(status: .failed(ProjectsProblem(error)))
        }

        do {
            let data = try paginatedGitHub(now: now) { arguments in
                let response = try command(arguments, false)
                guard response.status == 0 else { throw ProjectsProblem.network }
                return response.data
            }
            return ProjectsGitHubRead(status: .connected(data.login), data: data)
        } catch {
            return ProjectsGitHubRead(status: .failed(ProjectsProblem(error)), verifiedLogin: try? viewer())
        }
    }

    static func paginatedGitHub(now: Date, request: ([String]) throws -> Data) throws -> ProjectsGitHub {
        let cutoff = now.addingTimeInterval(-30 * 86_400)
        var expected = Set(GitHubConnection.allCases)
        var arguments = githubArguments(cursors: nil)
        var seen: [GitHubConnection: Set<String>] = [:]
        var login: String?
        var reviews: [String: ProjectPullRequest] = [:]
        var own: [String: ProjectPullRequest] = [:]
        var repos: [String: ProjectRepository] = [:]
        var moreReviews = false
        var moreOwn = false
        var repositoryNamesIncomplete = false
        var inactiveRepositoryNames = Set<String>()
        while !expected.isEmpty {
            let page = try githubPage(request(arguments))
            guard login == nil || login == page.viewer.login else { throw ProjectsProblem.response }
            login = page.viewer.login
            var cursors: [GitHubConnection: String] = [:]

            if expected.contains(.reviews) {
                guard let connection = page.reviews else { throw ProjectsProblem.response }
                for pr in connection.nodes.compactMap({ $0?.model }) { reviews[pr.id] = pr }
                if reviews.count < 100 { cursors[.reviews] = try connection.nextCursor() }
                else { moreReviews = reviews.count > 100 || connection.pageInfo?.hasNextPage == true }
            }
            if expected.contains(.own) {
                guard let connection = page.own else { throw ProjectsProblem.response }
                for pr in connection.nodes.compactMap({ $0?.model }) { own[pr.id] = pr }
                if own.count < 100 { cursors[.own] = try connection.nextCursor() }
                else { moreOwn = own.count > 100 || connection.pageInfo?.hasNextPage == true }
            }
            if expected.contains(.repos) {
                guard let connection = page.viewer.repositories else { throw ProjectsProblem.response }
                for node in connection.nodes.compactMap({ $0 }) {
                    if (node.pushedAt ?? .distantPast) >= cutoff, let repo = node.model { repos[repo.id] = repo }
                    else { inactiveRepositoryNames.insert(normalized(node.name)) }
                }
                if connection.nodes.contains(where: { ($0?.pushedAt).map { $0 < cutoff } == true }) {
                    // The rest of the connection can contain namesakes that are outside the activity window.
                    repositoryNamesIncomplete = connection.pageInfo?.hasNextPage == true
                } else {
                    cursors[.repos] = try connection.nextCursor()
                }
            }

            expected = Set(cursors.keys)
            for (connection, cursor) in cursors {
                guard seen[connection, default: []].insert(cursor).inserted else { throw ProjectsProblem.response }
            }
            if !cursors.isEmpty { arguments = githubArguments(cursors: cursors) }
        }
        guard let login else { throw ProjectsProblem.response }
        return ProjectsGitHub(login: login, reviews: Array(reviews.values.sorted { $0.updatedAt > $1.updatedAt }.prefix(100)),
                              own: Array(own.values.sorted { $0.updatedAt > $1.updatedAt }.prefix(100)),
                              repositories: repos.values.sorted { $0.pushedAt > $1.pushedAt },
                              moreReviews: moreReviews, moreOwn: moreOwn, repositoryNamesIncomplete: repositoryNamesIncomplete,
                              inactiveRepositoryNames: inactiveRepositoryNames)
    }

    struct VercelTeams: Decodable, Sendable {
        struct Team: Decodable, Sendable {
            let id: String
            let slug: String?
        }
        struct Pagination: Decodable, Sendable { let next: Int64? }
        let teams: [Team]
        let pagination: Pagination?
    }

    static func vercelTeams(_ data: Data) throws -> VercelTeams {
        try JSONDecoder().decode(VercelTeams.self, from: data)
    }

    struct VercelProjects: Decodable {
        struct Project: Decodable { let id: String }
        let projects: [Project]
        let pagination: VercelTeams.Pagination?
    }

    static func vercelProjects(_ data: Data) throws -> VercelProjects {
        try JSONDecoder().decode(VercelProjects.self, from: data)
    }

    private struct VercelResponse: Decodable {
        struct Deployment: Decodable {
            struct Meta: Decodable {
                let githubCommitOrg: String?
                let githubCommitRepo: String?

                var repository: String? {
                    guard let githubCommitOrg, let githubCommitRepo,
                          !githubCommitOrg.isEmpty, !githubCommitRepo.isEmpty else { return nil }
                    return "\(githubCommitOrg)/\(githubCommitRepo)".lowercased()
                }
            }

            let uid: String?
            let id: String?
            let projectId: String?
            let name: String
            let url: String?
            let created: Double
            let state: String?
            let readyState: String?
            let target: String?
            let inspectorUrl: String?
            let meta: Meta?

            func model(scope: String) -> ProjectDeployment {
                ProjectDeployment(deploymentID: uid ?? id, projectID: projectId ?? "\(scope)/\(name.lowercased())",
                                  apiProjectID: projectId, name: name,
                                  repository: meta?.repository, createdAt: Date(timeIntervalSince1970: created / 1000),
                                  production: target == "production", state: ProjectDeployState(vercel: readyState ?? state),
                                  siteURL: url.flatMap { webURL($0.contains("://") ? $0 : "https://\($0)") },
                                  inspectorURL: webURL(inspectorUrl))
            }
        }

        let deployments: [Deployment]
    }

    static func vercel(_ data: Data, scope: String = "personal") throws -> [ProjectDeployment] {
        try JSONDecoder().decode(VercelResponse.self, from: data).deployments.map { $0.model(scope: scope) }
    }

    static func latestDeploymentObservations(_ deployments: [ProjectDeployment]) -> [ProjectDeployment] {
        var latest: [ProjectDeployment] = []
        var indices: [String: Int] = [:]
        for deployment in deployments {
            if let id = deployment.deploymentID {
                if let index = indices[id] {
                    let earlier = latest[index]
                    latest[index] = ProjectDeployment(
                        deploymentID: id, projectID: deployment.apiProjectID == nil ? earlier.projectID : deployment.projectID,
                        apiProjectID: deployment.apiProjectID ?? earlier.apiProjectID,
                        name: deployment.name, repository: deployment.repository ?? earlier.repository,
                        createdAt: deployment.createdAt, production: deployment.production, state: deployment.state,
                        siteURL: deployment.siteURL ?? earlier.siteURL, inspectorURL: deployment.inspectorURL ?? earlier.inspectorURL
                    )
                    continue
                }
                indices[id] = latest.count
            }
            latest.append(deployment)
        }
        return latest
    }

    static func vercelProjectDeployments(recent: [ProjectDeployment], directory: Set<String>,
        fetch: @escaping @Sendable (String, Bool) async throws -> [ProjectDeployment]
    ) async -> ProjectsScopes<ProjectDeployment>.Outcome {
        let seen = Set(recent.compactMap(\.apiProjectID))
        let projects = directory.union(seen).sorted()
        var results: [ProjectDeployment] = []
        var failures: [String: ProjectsProblem] = [:]
        // Bound concurrent requests and isolate access or deletion errors to the affected project.
        for start in stride(from: 0, to: projects.count, by: 8) {
            let chunk = projects[start..<min(projects.count, start + 8)]
            await withTaskGroup(of: (String, Result<[ProjectDeployment], ProjectsProblem>).self) { group in
                for project in chunk {
                    group.addTask {
                        do {
                            let latest = seen.contains(project) ? [] : try await fetch(project, false)
                            let production = try await fetch(project, true)
                            return (project, .success(latest + production))
                        } catch {
                            return (project, .failure(ProjectsProblem(error)))
                        }
                    }
                }
                for await (project, result) in group {
                    switch result {
                    case .success(let items): results.append(contentsOf: items)
                    case .failure(let problem): failures[project] = problem
                    }
                }
            }
        }
        let authorizedHead = recent.filter { failures[$0.projectID] == nil }
        let all = latestDeploymentObservations(authorizedHead + results)
        return failures.isEmpty ? .loaded(all) : .partial(all, failures)
    }

    struct SentryProject: Decodable, Sendable {
        let id: String
        let slug: String

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            if let id = try? container.decode(String.self, forKey: .id) { self.id = id }
            else { id = try String(container.decode(Int64.self, forKey: .id)) }
            slug = try container.decode(String.self, forKey: .slug)
        }

        private enum CodingKeys: CodingKey { case id, slug }
    }

    struct SentryIssue: Decodable, Sendable {
        let id: String
        let project: SentryProject
    }

    static func sentryPage<Item: Decodable>(_ data: Data, as type: Item.Type) throws -> [Item] {
        try JSONDecoder().decode([Item].self, from: data)
    }

    static func sentry(_ issues: [SentryIssue], projects: [SentryProject], org: ProjectsSentryOrganization) -> [ProjectSentry] {
        var bySlug: [String: SentryProject] = [:]
        for project in projects { bySlug[project.slug] = project }
        var counts: [String: Int] = [:]
        var seen = Set<String>()
        for issue in issues where seen.insert(issue.id).inserted {
            bySlug[issue.project.slug] = issue.project
            counts[issue.project.slug, default: 0] += 1
        }
        return bySlug.values.map {
            ProjectSentry(organization: org.slug, slug: $0.slug, newIssues: counts[$0.slug, default: 0],
                          issuesURL: org.issuesURL(projectID: $0.id))
        }
    }

    static func normalized(_ name: String) -> String {
        String(name.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    static func merge(github: ProjectsGitHub, deployments: [ProjectDeployment], sentry: [ProjectSentry],
                      now: Date) -> ProjectsSnapshot {
        let active = github.repositories.filter { now.timeIntervalSince($0.pushedAt) <= 30 * 86_400 }
        let reposByName = Dictionary(grouping: github.repositories, by: { normalized($0.name) })
        var deploymentsByRepo: [String: [ProjectDeployment]] = [:]
        for group in Dictionary(grouping: latestDeploymentObservations(deployments), by: \.projectID).values {
            let linked = Set(group.compactMap(\.repository))
            for deployment in group {
                if let id = deployment.repository {
                    deploymentsByRepo[id, default: []].append(deployment)
                } else if linked.isEmpty, !github.repositoryNamesIncomplete,
                          !(deployment.production && deployment.state == .failed),
                          !github.inactiveRepositoryNames.contains(normalized(deployment.name)),
                          let matchingNames = reposByName[normalized(deployment.name)], matchingNames.count == 1,
                          let repo = matchingNames.first {
                    deploymentsByRepo[repo.id, default: []].append(deployment)
                }
            }
        }

        let projects = active.map { repo in
            let deploys = deploymentsByRepo[repo.id, default: []]
            let deployment = deploys.max { lhs, rhs in
                if lhs.production != rhs.production { return rhs.production }
                if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
                return lhs.projectID < rhs.projectID
            }
            let activity = max(repo.pushedAt, deploys.map(\.createdAt).max() ?? .distantPast)
            return TrayProject(repository: repo, deployment: deployment, sentry: nil, activity: activity)
        }
        let sentryAssignments = assignSentry(sentry, to: projects)
        let ordered = projects.map {
            TrayProject(repository: $0.repository, deployment: $0.deployment, sentry: sentryAssignments[$0.id], activity: $0.activity)
        }.sorted {
            if $0.activity != $1.activity { return $0.activity > $1.activity }
            return $0.id < $1.id
        }
        return ProjectsSnapshot(reviews: github.reviews, own: github.own, projects: ordered,
                                moreReviews: github.moreReviews, moreOwn: github.moreOwn)
    }

    private static func assignSentry(_ sentry: [ProjectSentry], to projects: [TrayProject]) -> [String: ProjectSentry] {
        func rank(_ match: ProjectSentry, _ project: TrayProject) -> Int {
            let sameOwner = match.organization.lowercased() == project.repository.owner.lowercased()
            let sameRepo = normalized(match.slug) == normalized(project.repository.name)
            return (sameOwner ? 2 : 0) + (sameRepo ? 1 : 0)
        }

        var candidates: [String: [(match: ProjectSentry, rank: Int)]] = [:]
        for match in sentry {
            let slug = normalized(match.slug)
            let matches = projects.filter { project in
                normalized(project.repository.name) == slug || project.deployment.map { normalized($0.name) == slug } == true
            }
            guard let bestRank = matches.map({ rank(match, $0) }).max() else { continue }
            let best = matches.filter { rank(match, $0) == bestRank }
            if best.count == 1, let project = best.first {
                candidates[project.id, default: []].append((match, bestRank))
            }
        }

        return candidates.compactMapValues { matches in
            guard let bestRank = matches.map(\.rank).max() else { return nil }
            let best = matches.filter { $0.rank == bestRank }
            return best.count == 1 ? best.first?.match : nil
        }
    }

    static func newlyFailed(previous: [ProjectFailure]?, current: [ProjectFailure]) -> [ProjectFailure] {
        guard let previous else { return [] }
        var seen = Set(previous.map(\.notificationID))
        return current.filter { seen.insert($0.notificationID).inserted }
    }

    static func trayTitle(_ count: Int) -> (english: String, spanish: String) {
        count == 0 ? ("Projects", "Proyectos") : ("Projects · \(count) need attention", "Proyectos · \(count) pendientes")
    }

    static func relativeAge(_ date: Date, now: Date = Date(), language: String) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: language)
        formatter.unitsStyle = .short
        formatter.dateTimeStyle = .named
        return formatter.localizedString(for: min(date, now), relativeTo: now)
    }

    static func webURL(_ text: String?) -> URL? {
        guard let text, let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased()),
              url.host != nil, url.user == nil, url.password == nil else { return nil }
        return url
    }
}
