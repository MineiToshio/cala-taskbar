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
    case required = "REVIEW_REQUIRED"
    case draft
}

struct ProjectCheckDetail: Sendable {
    let name: String
    let failed: Bool
    let date: Date?
    let url: URL?
    let runURL: URL?
    let deploymentID: String?
    var successful = false
}

struct ProjectsCheckPage: Hashable, Sendable {
    let id: String
    let head: String
    let state: String
    let cursor: String
    var readID: UUID? = nil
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
    var head: String? = nil
    var branch: String? = nil
    var headRepository: String? = nil
    var mergeable: String? = nil
    var mergeState: String? = nil
    var inMergeQueue = false
    var checkDetails: [ProjectCheckDetail] = []
    var checkPage: ProjectsCheckPage? = nil
    var failedChecks: [ProjectCheckDetail] { checkDetails.filter(\.failed) }

    var id: String { "\(repository.lowercased())#\(number)" }
    var label: String { "\(repository) #\(number)" }
    var ready: Bool {
        head != nil && review != .draft && review != .changesRequested && review != .required && !inMergeQueue
            && mergeable == "MERGEABLE" && mergeState == "CLEAN" && (checks == .success || checks == .none)
    }
}

struct ProjectRepository: Sendable {
    let name: String
    let nameWithOwner: String
    let url: URL
    let pushedAt: Date
    let branch: String?
    let checks: ProjectCheck
    var head: String? = nil
    var checkDetails: [ProjectCheckDetail] = []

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
    var checkDetailsIncomplete = false
}

enum ProjectDeployState: String, Sendable {
    case ready, building, failed, canceled, unknown

    init(vercel: String?) {
        switch vercel {
        case "READY": self = .ready
        case "BUILDING", "QUEUED", "INITIALIZING", "DEPLOYING", "ANALYZING": self = .building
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
    var repository: String?
    let createdAt: Date
    let production: Bool
    let state: ProjectDeployState
    let siteURL: URL?
    let inspectorURL: URL?
    var head: String? = nil
    var target: String? = nil
    var finishedAt: Date? = nil
    var publishedID: String? = nil
    var customEnvironment = false
    var observedAt: Date? = nil

    var finished: Date { finishedAt ?? createdAt }
    var preview: Bool { !production && !customEnvironment && (target == nil || target == "preview") }
}

struct ProjectsSentryOrganization: Decodable, Sendable {
    struct Links: Decodable, Sendable {
        let regionUrl: String?
        let organizationUrl: String?
    }

    let slug: String
    let links: Links?

    static let host = "sentry.io"
    static let path = "/api/0/organizations/"
    var issuesPath: String { Self.path + slug + "/issues/" }

    var regionHost: String {
        guard let url = ProjectsCore.webURL(links?.regionUrl), url.scheme == "https",
              let host = url.host?.lowercased(), host == Self.host || host.hasSuffix("." + Self.host) else {
            return Self.host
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
    var issues: [ProjectsCore.SentryIssue] = []
}

struct TrayProject: Identifiable, Sendable {
    let repository: ProjectRepository
    let deployment: ProjectDeployment?
    var sentry: ProjectSentry?

    var id: String { repository.id }
    let activity: Date
    var pinned = false
    var production: [ProjectDeployment] = []
}

struct ProjectIncident: Identifiable, Sendable {
    enum Kind: Int, Sendable { case deploy, sentry, ci, pullRequest }

    let id: String
    let kind: Kind
    let repository: String?
    let date: Date
    var deploy: ProjectDeployment? = nil
    var retrying = false
    var issue: ProjectsCore.SentryIssue? = nil
    var sentry: ProjectSentry? = nil
    var repo: ProjectRepository? = nil
    var pr: ProjectPullRequest? = nil
    var failedChecks: [ProjectCheckDetail] = []
    var critical: Bool { kind == .deploy || kind == .ci || !failedChecks.isEmpty }
}

struct ProjectFailure: Hashable, Sendable {
    enum Kind: String, Sendable { case pullRequest, ci, deploy }

    let kind: Kind
    let id: String
    let label: String

    var notificationID: String { "projects|\(kind.rawValue)|\(id)|failure" }
}

struct ProjectsSnoozedReview: Identifiable, Sendable {
    let id: String
    let title: String
    let until: Date
}

enum ProjectsSourceState: Equatable { case loading, disconnected, current, stale, partial }
enum ProjectsEmptyState: Equatable { case loading, incomplete, green, quiet }

struct ProjectsSnapshot: Sendable {
    var reviews: [ProjectPullRequest] = []
    var own: [ProjectPullRequest] = []
    var projects: [TrayProject] = []
    var incidents: [ProjectIncident] = []
    var snoozed: [ProjectsSnoozedReview] = []
    var previews: [String: URL] = [:]
    var githubFailures: [ProjectFailure] = []
    var deployFailures: [ProjectFailure] = []
    var readyIDs: Set<String> = []
    var productionBuilding = false
    var uncertainProductionTiming = false
    var nextUpdate: Date?

    enum Group: CaseIterable { case attention, reviews, own }
    enum Tone { case neutral, attention, critical }

    var groups: [Group] {
        Group.allCases.filter {
            switch $0 {
            case .attention: !incidents.isEmpty
            case .reviews: !reviews.isEmpty
            case .own: !own.isEmpty
            }
        }
    }

    var attentionCount: Int { incidents.count + reviews.count + readyIDs.count }

    var tone: Tone {
        if incidents.contains(where: \.critical) { return .critical }
        return incidents.isEmpty ? .neutral : .attention
    }

    func allGreen(sourcesCurrent: Bool) -> Bool {
        sourcesCurrent && groups.isEmpty && snoozed.isEmpty && !projects.isEmpty
            && !productionBuilding && !uncertainProductionTiming
            && projects.allSatisfy {
                $0.repository.checks == .success && $0.repository.checkDetails.contains(where: \.successful)
            }
    }

    func emptyState(sources: [ProjectsSourceState]) -> ProjectsEmptyState {
        if sources.contains(.partial) || sources.contains(.stale) || uncertainProductionTiming { return .incomplete }
        if sources.contains(.loading) { return .loading }
        return allGreen(sourcesCurrent: true) ? .green : .quiet
    }
}

/// The service owns this cache. All views read the published value, and only new inputs or a
/// scheduled expiry can produce another snapshot.
struct ProjectsSnapshotCache: Sendable {
    private(set) var snapshot = ProjectsSnapshot()
    private var publishedRevision: UUID?
    private(set) var revision = UUID()
    var hasPublished: Bool { publishedRevision != nil }

    mutating func invalidate() { revision = UUID() }

    func needsUpdate(at now: Date) -> Bool {
        publishedRevision != revision || snapshot.nextUpdate.map { $0 <= now } == true
    }

    @discardableResult
    mutating func publish(_ snapshot: ProjectsSnapshot, revision: UUID) -> Bool {
        guard revision == self.revision else { return false }
        self.snapshot = snapshot
        publishedRevision = revision
        return true
    }
}

enum ProjectsConnection: Equatable, Sendable {
    case checking, disconnected, connected, partial([ProjectsScope: ProjectsProblem]), failed(ProjectsProblem)

    var clearsData: Bool {
        if case .failed(let problem) = self { return problem.invalidatesScope }
        return self == .disconnected
    }

    /// The person has to act in Settings: the token was rejected, or it must be pasted again.
    var needsTokenAction: Bool { hasTokenRejection || self == .failed(.unreadableToken) }

    var hasTokenRejection: Bool {
        switch self {
        case .failed(let problem): problem.isTokenRejection
        case .partial(let problems): problems.values.contains(where: \.isTokenRejection)
        default: false
        }
    }

    func shouldProbeFromSettings(trayActive: Bool) -> Bool {
        switch self {
        case .checking: !trayActive
        case .failed(.network), .failed(.offline), .failed(.timeout): true
        default: false
        }
    }

    var canDisconnect: Bool {
        switch self {
        case .connected, .partial, .failed: true
        case .checking, .disconnected: false
        }
    }
}

enum ProjectsProblem: Error, Equatable, Sendable {
    enum SentryPermission: String, CaseIterable, Sendable {
        case organization = "org:read"
        case events = "event:read"
    }

    case invalidToken, accessDenied, notFound, keychain, timeout, network, response
    case expiredToken, vercelProjectToken, sentryOrganizationToken, noStoredToken, tokenCheckInProgress
    /// A token saved by Cala 1.5.31 or earlier that macOS would only open after asking for the Mac password.
    case unreadableToken
    /// The Keychain helper refused this Cala (exit 77, typically Cala.app replaced while running) or could not
    /// verify it (78, Developer ID only), as in Mail.
    case keychainRestart, keychainUnverified
    case offline, rateLimited(Date?), server
    case sentryPermission([SentryPermission]), sentryNoOrganizations

    static func httpStatus(_ code: Int) -> Self? {
        switch code {
        case 200..<300: nil
        case 401: .invalidToken
        case 403: .accessDenied
        case 404: .notFound
        default: .response
        }
    }

    func retryDeadline(now: Date) -> Date? {
        guard case let .rateLimited(date) = self else { return nil }
        return date ?? now.addingTimeInterval(120)
    }

    var isTokenRejection: Bool {
        switch self {
        case .invalidToken, .expiredToken, .accessDenied, .vercelProjectToken, .sentryOrganizationToken, .sentryPermission: true
        default: false
        }
    }
    /// What the Settings card treats as "the saved token is no good": a rejection, or a Sentry token without organizations.
    var rejectsSavedToken: Bool { isTokenRejection || self == .sentryNoOrganizations }
    var invalidatesScope: Bool { isTokenRejection || self == .notFound || self == .unreadableToken }

    init(_ error: Error) {
        if let problem = error as? ProjectsProblem { self = problem }
        else if error is DecodingError { self = .response }
        else if let error = error as? URLError, error.code == .timedOut { self = .timeout }
        else if let error = error as? URLError, error.code == .notConnectedToInternet { self = .offline }
        else { self = .network }
    }
}

enum ProjectsTokenIdentity: Equatable, Sendable {
    case vercel(username: String, teams: [String], teamsProblem: ProjectsProblem?)
    case sentry(user: String, organizations: [String], partial: Bool)
}

enum ProjectsGitHubStatus: Equatable, Sendable {
    case checking, missing, signedOut, connected(String), failed(ProjectsProblem)
}

struct ProjectsGitHubRead: Sendable {
    let status: ProjectsGitHubStatus
    var data: ProjectsGitHub? = nil
    var verifiedLogin: String? = nil
    var startedAt: Date? = nil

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

    var outcomes: [ProjectsScope: Outcome]
    var completeProjects: [String: Set<String>] = [:]
    /// Vercel only: each fully listed scope's projects, for the icon store.
    var iconLinks: [String: [ProjectIconCore.Link]] = [:]
    /// Vercel only: every team id of the account, from a teams list read in full.
    var iconTeams: Set<String>?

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
            case .failed(let problem) where !problem.invalidatesScope: merged[scope.id] = previous[scope.id]
            case .failed: break
            }
        }
        return merged
    }
}

/// Confirmed completion dates survive incomplete lists for the same scope and deploy ID.
struct ProjectsDeploymentTimes {
    private var datesByScope: [String: [String: Date]] = [:]

    mutating func reconcile(_ refresh: ProjectsScopes<ProjectDeployment>, now: Date) -> ProjectsScopes<ProjectDeployment> {
        let cutoff = now.addingTimeInterval(-ProjectsCore.deploymentTimingWindow)
        datesByScope = datesByScope.mapValues { $0.filter { $0.value >= cutoff } }.filter { !$0.value.isEmpty }
        var result = refresh
        for (scope, outcome) in refresh.outcomes {
            switch outcome {
            case .loaded(let items):
                result.outcomes[scope] = .loaded(applyingTimes(items, scope: scope.id, cutoff: cutoff))
            case .partial(let items, let failures):
                result.outcomes[scope] = .partial(applyingTimes(items, scope: scope.id, cutoff: cutoff), failures)
            case .failed(let problem) where problem.invalidatesScope:
                datesByScope.removeValue(forKey: scope.id)
            case .failed:
                break
            }
        }
        return result
    }

    private mutating func applyingTimes(_ items: [ProjectDeployment], scope: String, cutoff: Date) -> [ProjectDeployment] {
        var dates = datesByScope[scope, default: [:]]
        for deployment in items {
            if let id = deployment.deploymentID, let finish = deployment.finishedAt, finish >= cutoff, finish >= deployment.createdAt {
                dates[id] = max(dates[id] ?? finish, finish)
            }
        }
        datesByScope[scope] = dates
        return items.map { deployment in
            guard let id = deployment.deploymentID, let finish = dates[id], finish >= deployment.createdAt else { return deployment }
            var confirmed = deployment
            confirmed.finishedAt = finish
            return confirmed
        }
    }
}

struct ProjectsDeployAlertHistory {
    private struct Baseline {
        let failing: Bool
        let attempt: ProjectDeployment?
    }

    private var projects: [String: Baseline] = [:]

    mutating func update(_ refresh: ProjectsScopes<ProjectDeployment>, now: Date) -> [ProjectFailure] {
        var current: [String: ProjectDeployment] = [:]
        var observed = Set<String>()
        for (scope, outcome) in refresh.outcomes {
            let deployments: [ProjectDeployment]
            let problems: [String: ProjectsProblem]
            switch outcome {
            case .failed: continue
            case .loaded(let items): deployments = items; problems = [:]
            case .partial(let items, let failures): deployments = items; problems = failures
            }
            let complete = refresh.completeProjects[scope.id]
                ?? Set(deployments.map(\.projectID)).subtracting(problems.keys)
            observed.formUnion(complete)
            for (id, group) in Dictionary(grouping: deployments, by: \.projectID) {
                guard let attempt = ProjectsCore.productionAttempt(group) else { continue }
                if !complete.contains(id) {
                    // The list can confirm a transition for an already monitored project, but
                    // it cannot initialize a baseline or replace a newer known attempt.
                    guard let previous = projects[id], problems[id]?.invalidatesScope != true,
                          previous.attempt.map({ !ProjectsCore.newestDeployFirst($0, attempt) }) != false else { continue }
                }
                if current[id].map({ ProjectsCore.newestDeployFirst($0, attempt) }) != true {
                    current[id] = attempt
                }
            }
        }
        var alerts: [ProjectFailure] = []
        for id in observed.union(current.keys).sorted() {
            let attempt = current[id]
            let wasFailing = projects[id]?.failing
            projects[id] = Baseline(failing: attempt?.state == .failed, attempt: attempt)
            if wasFailing == false, let attempt, ProjectsCore.currentDeployFailure(attempt, now: now) {
                alerts.append(ProjectsCore.deployFailure(attempt))
            }
        }
        return alerts
    }
}

struct ProjectsVercelScopeRead: Sendable {
    let outcome: ProjectsScopes<ProjectDeployment>.Outcome
    let completeProjects: Set<String>
    /// The scope's projects for the icon store, and whether its project list was read in full.
    var links: [ProjectIconCore.Link] = []
    var complete = false
}

enum ProjectsCore {
    private static let day: TimeInterval = 86_400
    static let reviewWindow = 14 * day
    private static let pullRequestWindow = 30 * day
    private static let repositoryWindow = 30 * day
    private static let failureWindow = 7 * day
    static let deploymentTimingWindow = failureWindow + day
    static let freshnessWindow: TimeInterval = 600

    static func recent(_ date: Date, within window: TimeInterval, now: Date) -> Bool {
        let age = now.timeIntervalSince(date)
        return age >= 0 && age <= window
    }

    static func tomorrowAtNine(now: Date, calendar: Calendar = .autoupdatingCurrent) -> Date {
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) ?? now
        return calendar.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow) ?? tomorrow
    }

    static func snoozing(_ id: String, in snoozes: [String: Date], now: Date, calendar: Calendar = .autoupdatingCurrent)
        -> [String: Date] {
        var result = snoozes.filter { $0.value > now }
        result[id] = tomorrowAtNine(now: now, calendar: calendar)
        return result
    }

    static func undoSnooze(_ id: String, in snoozes: [String: Date]) -> [String: Date] {
        var result = snoozes
        result.removeValue(forKey: id)
        return result
    }

    static func olderReviewsURL(now: Date) -> URL? { reviewsURL(now: now, older: true) }

    static func reviewsURL(now: Date, older: Bool) -> URL? {
        var url = URLComponents(string: "https://github.com/pulls")
        let cutoff = ISO8601DateFormatter().string(from: now.addingTimeInterval(-reviewWindow))
        url?.queryItems = [URLQueryItem(name: "q", value: "is:open is:pr user-review-requested:@me draft:false archived:false updated:\(older ? "<" : ">=")\(cutoff) sort:updated-desc")]
        return url?.url
    }

    private enum GitHubConnection: String, CaseIterable {
        case reviews, own, repos

        var cursorName: String { rawValue + "After" }
    }

    static let githubQuery = githubQuery(cursors: nil, now: Date())

    private static let checkContexts = """
        pageInfo { hasNextPage endCursor }
        nodes {
          ... on CheckRun { name conclusion completedAt url permalink detailsUrl checkSuite { workflowRun { url } } }
          ... on StatusContext { context state createdAt updatedAt targetUrl }
        }
        """

    private static func githubQuery(cursors: [GitHubConnection: String]?, now: Date) -> String {
        let requested = GitHubConnection.allCases.filter { cursors == nil || cursors?[$0] != nil }
        let variables = cursors == nil ? "" : "(" + requested.map { "$\($0.cursorName): String!" }.joined(separator: ", ") + ")"
        let pageInfo = "pageInfo { hasNextPage endCursor }"
        let checks = """
        fragment ProjectCommit on Commit {
          oid
          statusCheckRollup { id state contexts(first:15) { \(checkContexts) } }
        }
        """
        func after(_ connection: GitHubConnection) -> String {
            cursors?[connection] == nil ? "" : ", after:$\(connection.cursorName)"
        }

        let repos = requested.contains(.repos) ? """
        repositories(first:20\(after(.repos)), orderBy:{field:PUSHED_AT,direction:DESC},
                     ownerAffiliations:[OWNER,ORGANIZATION_MEMBER], isArchived:false) {
          \(pageInfo)
          nodes {
            name nameWithOwner url pushedAt
            defaultBranchRef { name target { ...ProjectCommit } }
          }
        }
        """ : ""
        let searches = requested.filter { $0 != .repos }.map { connection in
            let review = connection == .reviews
            let qualifier = review ? "user-review-requested:@me draft:false" : "author:@me"
            let window = review ? reviewWindow : pullRequestWindow
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withFullDate]
            let cutoff = formatter.string(from: now.addingTimeInterval(-window))
            return """
            \(connection.rawValue): search(query:"is:open is:pr \(qualifier) archived:false updated:>=\(cutoff) sort:updated-desc",
                                         type:ISSUE, first:20\(after(connection))) {
              issueCount
              \(pageInfo)
              nodes { ...ProjectPR }
            }
            """
        }
        let fragment = searches.isEmpty ? "" : """
        fragment ProjectPR on PullRequest {
          number title url createdAt updatedAt isDraft reviewDecision mergeable mergeStateStatus
          headRefName headRefOid headRepository { nameWithOwner }
          mergeQueueEntry { id }
          author { login }
          repository { nameWithOwner }
          commits(last:1) { nodes { commit { ...ProjectCommit } } }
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
        \(checks)
        """
    }

    private static func githubArguments(cursors: [GitHubConnection: String]?, now: Date) -> [String] {
        let query = githubQuery(cursors: cursors, now: now)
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
        let issueCount: Int?

        func nextCursor() throws -> String? {
            guard pageInfo?.hasNextPage == true else { return nil }
            guard let cursor = pageInfo?.endCursor, !cursor.isEmpty else { throw ProjectsProblem.response }
            return cursor
        }
    }
    private struct Rollup: Decodable {
        struct Status: Decodable {
            let id: String?
            let state: String
            let contexts: Nodes<Context>?
            struct Commit: Decodable { let oid: String }
            let commit: Commit?
        }
        struct Context: Decodable {
            struct Suite: Decodable {
                struct Run: Decodable { let url: String }
                let workflowRun: Run?
            }
            let name: String?
            let context: String?
            let conclusion: String?
            let state: String?
            let completedAt: Date?
            let createdAt: Date?
            let updatedAt: Date?
            let url: String?
            let permalink: String?
            let detailsUrl: String?
            let targetUrl: String?
            let checkSuite: Suite?

            var model: ProjectCheckDetail? {
                guard let name = name ?? context else { return nil }
                let failed = ["FAILURE", "ERROR", "TIMED_OUT", "ACTION_REQUIRED", "STARTUP_FAILURE"].contains(conclusion ?? state ?? "")
                let run = publicCheckURL(webURL(checkSuite?.workflowRun?.url))
                let detail = webURL(detailsUrl ?? targetUrl)
                // Canonical Actions job links have no query. Other CI links must already be public URLs.
                let candidates = [webURL(permalink), webURL(url), detail].compactMap { $0 }
                let job = candidates.lazy.compactMap(canonicalJob).first
                let publicDetail = publicCheckURL(detail)
                let successful = (conclusion == "SUCCESS" && completedAt != nil)
                    || (state == "SUCCESS" && createdAt != nil)
                return ProjectCheckDetail(name: name, failed: failed, date: completedAt ?? updatedAt ?? createdAt,
                                          url: job ?? publicDetail ?? run ?? candidates.lazy.compactMap({ publicCheckURL($0) }).first,
                                          runURL: run, deploymentID: vercelDeploymentID(publicDetail), successful: successful)
            }
        }
        let oid: String?
        let statusCheckRollup: Status?
        var checks: ProjectCheck { ProjectCheck(github: statusCheckRollup?.state) }

        func pendingPage(readID: UUID? = nil) throws -> ProjectsCheckPage? {
            guard let rollup = statusCheckRollup, let id = rollup.id, let oid,
                  let cursor = try rollup.contexts?.nextCursor() else { return nil }
            return ProjectsCheckPage(id: id, head: oid, state: rollup.state, cursor: cursor, readID: readID)
        }

        func details(request: (([String]) throws -> Data)? = nil, lookForSuccess: Bool = false) throws -> [ProjectCheckDetail] {
            let first = statusCheckRollup?.contexts?.nodes.compactMap { $0?.model } ?? []
            let needDetails = checks == .failure || (lookForSuccess && checks == .success && !first.contains(where: \.successful))
            guard needDetails, let request, let page = try pendingPage() else { return first }
            return first + (try moreChecks(page, request: request))
        }
    }

    static func moreChecks(_ page: ProjectsCheckPage, request: ([String]) throws -> Data) throws -> [ProjectCheckDetail] {
        var result: [ProjectCheckDetail] = []
        var cursor: String? = page.cursor
        var seen = Set<String>()
        while let next = cursor {
            guard seen.insert(next).inserted else { throw ProjectsProblem.response }
            let query = """
            query($id: ID!, $after: String!) {
              node(id:$id) {
                ... on StatusCheckRollup { id state commit { oid } contexts(first:50, after:$after) { \(checkContexts) } }
              }
            }
            """
            struct Page: Decodable {
                struct Payload: Decodable { let node: Rollup.Status }
                let data: Payload
            }
            let data = try request(["api", "graphql", "--hostname", "github.com", "-f", "query=\(query)",
                                    "-f", "id=\(page.id)", "-f", "after=\(next)"])
            let node = try githubDecoder().decode(Page.self, from: data).data.node
            guard node.id == page.id, node.state == page.state, node.commit?.oid == page.head, let contexts = node.contexts else {
                throw ProjectsProblem.response
            }
            result += contexts.nodes.compactMap { $0?.model }
            cursor = try contexts.nextCursor()
        }
        return result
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
            let headRefName: String?
            let headRefOid: String?
            let headRepository: RepositoryName?
            let mergeable: String?
            let mergeStateStatus: String?
            struct QueueEntry: Decodable { let id: String }
            let mergeQueueEntry: QueueEntry?
            let author: Author?
            let repository: RepositoryName
            let commits: Nodes<Commit>?

            func model(request: (([String]) throws -> Data)? = nil, readID: UUID? = nil) throws -> ProjectPullRequest? {
                guard let link = webURL(url) else { return nil }
                let commit = commits?.nodes.compactMap { $0 }.last?.commit
                let current = headRefOid == nil || commit?.oid == headRefOid ? commit : nil
                let review = isDraft ? .draft : reviewDecision.flatMap(ProjectReview.init(rawValue:))
                return ProjectPullRequest(repository: repository.nameWithOwner, number: number, title: title,
                                          author: author?.login, url: link, createdAt: createdAt, updatedAt: updatedAt,
                                          checks: current?.checks ?? .none, review: review, head: headRefOid,
                                          branch: headRefName, headRepository: headRepository?.nameWithOwner,
                                          mergeable: current == nil ? nil : mergeable, mergeState: mergeStateStatus,
                                          inMergeQueue: mergeQueueEntry != nil,
                                          checkDetails: try current?.details(request: request) ?? [],
                                          checkPage: current?.checks == .failure ? try current?.pendingPage(readID: readID) : nil)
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

            func model(request: (([String]) throws -> Data)? = nil) throws -> ProjectRepository? {
                guard let link = webURL(url) else { return nil }
                let commit = defaultBranchRef?.target
                return ProjectRepository(name: name, nameWithOwner: nameWithOwner, url: link,
                                         pushedAt: pushedAt ?? .distantPast, branch: defaultBranchRef?.name,
                                         checks: commit?.checks ?? .none, head: commit?.oid,
                                         checkDetails: try commit?.details(request: request, lookForSuccess: true) ?? [])
            }
        }

        let data: Payload
    }

    static func github(_ data: Data) throws -> ProjectsGitHub {
        let response = try githubPage(data)
        return try ProjectsGitHub(login: response.viewer.login,
                                  reviews: response.reviews?.nodes.compactMap { try $0?.model() }.sorted { $0.updatedAt > $1.updatedAt } ?? [],
                                  own: response.own?.nodes.compactMap { try $0?.model() }.sorted { $0.updatedAt > $1.updatedAt } ?? [],
                                  repositories: response.viewer.repositories?.nodes.compactMap { try $0?.model() } ?? [])
    }

    private static func githubDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private static func githubPage(_ data: Data) throws -> GitHubResponse.Payload {
        return try githubDecoder().decode(GitHubResponse.self, from: data).data
    }

    private static let viewerArguments = ["api", "graphql", "--hostname", "github.com", "-f", "query={ viewer { login } }"]
    typealias GitHubCommand = ([String], Bool) throws -> (status: Int32, data: Data)

    private static func gitHubViewer(_ command: GitHubCommand) throws -> String {
        let response = try command(viewerArguments, true)
        guard response.status == 0 else {
            throw gitHubAuthFailure(response, message: String(decoding: response.data, as: UTF8.self).lowercased())
        }
        return try githubPage(response.data).viewer.login
    }

    private static func gitHubAuthFailure(_ response: (status: Int32, data: Data), message: String) -> ProjectsProblem {
        if response.status == 4 || message.contains("you are not logged into")
            || message.contains("http 401:") || message.contains("bad credentials")
            || (message.contains("refresh token for ") && message.contains("was rejected")) {
            return .invalidToken
        }
        if message.contains("timeout") || message.contains("timed out") { return .timeout }
        return .network
    }

    private static func checkGitHubAuth(_ command: GitHubCommand) throws -> String? {
        let auth = try command(["auth", "status", "--active", "--hostname", "github.com"], true)
        guard auth.status != 0 else { return nil }
        let message = String(decoding: auth.data, as: UTF8.self).lowercased()
        let problem = gitHubAuthFailure(auth, message: message)
        // Older gh versions can hide the underlying error behind a generic "invalid" message.
        if message.contains("unknown flag: --active")
            || (problem == .network && message.contains("the token in ") && message.contains(" is invalid.")
                && !message.contains("- error:")) {
            return try gitHubViewer(command)
        }
        throw problem
    }

    static func gitHubConnection(_ command: GitHubCommand) -> ProjectsGitHubStatus {
        do { return .connected(try checkGitHubAuth(command) ?? gitHubViewer(command)) }
        catch let problem as ProjectsProblem where problem == .invalidToken { return .signedOut }
        catch { return .failed(ProjectsProblem(error)) }
    }

    static func refreshGitHub(now: Date, command: @escaping GitHubCommand) -> ProjectsGitHubRead {
        do { _ = try checkGitHubAuth(command) }
        catch let problem as ProjectsProblem where problem == .invalidToken {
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
            return ProjectsGitHubRead(status: .connected(data.login), data: data, startedAt: now)
        } catch {
            return ProjectsGitHubRead(status: .failed(ProjectsProblem(error)), verifiedLogin: try? gitHubViewer(command))
        }
    }

    static func paginatedGitHub(now: Date, request: @escaping ([String]) throws -> Data) throws -> ProjectsGitHub {
        let readID = UUID()
        var expected = Set(GitHubConnection.allCases)
        var arguments = githubArguments(cursors: nil, now: now)
        var seen: [GitHubConnection: Set<String>] = [:]
        var login: String?
        var reviews: [String: ProjectPullRequest] = [:]
        var own: [String: ProjectPullRequest] = [:]
        var repos: [String: ProjectRepository] = [:]
        var moreReviews = false
        var moreOwn = false
        var checkDetailsIncomplete = false
        while !expected.isEmpty {
            let page = try githubPage(request(arguments))
            guard login == nil || login == page.viewer.login else { throw ProjectsProblem.response }
            login = page.viewer.login
            var cursors: [GitHubConnection: String] = [:]

            if expected.contains(.reviews) {
                guard let connection = page.reviews else { throw ProjectsProblem.response }
                for pr in try connection.nodes.compactMap({ try $0?.model(readID: readID) }) {
                    reviews[pr.id] = pr
                }
                // GitHub search exposes at most 1,000 results. The UI offers its recent search if capped.
                if reviews.count < 1_000 { cursors[.reviews] = try connection.nextCursor() }
                else {
                    moreReviews = reviews.count > 1_000 || (connection.issueCount ?? 0) > 1_000
                        || connection.pageInfo?.hasNextPage == true
                }
            }
            if expected.contains(.own) {
                guard let connection = page.own else { throw ProjectsProblem.response }
                for node in connection.nodes.compactMap({ $0 }) {
                    let pr: ProjectPullRequest?
                    do { pr = try node.model(request: request) }
                    catch { checkDetailsIncomplete = true; pr = try node.model() }
                    if let pr { own[pr.id] = pr }
                }
                if own.count < 100 { cursors[.own] = try connection.nextCursor() }
                else { moreOwn = own.count > 100 || connection.pageInfo?.hasNextPage == true }
            }
            if expected.contains(.repos) {
                guard let connection = page.viewer.repositories else { throw ProjectsProblem.response }
                for node in connection.nodes.compactMap({ $0 }) {
                    let repo: ProjectRepository?
                    do { repo = try node.model(request: request) }
                    catch { checkDetailsIncomplete = true; repo = try node.model() }
                    if let repo { repos[repo.id] = repo }
                }
                cursors[.repos] = try connection.nextCursor()
            }

            expected = Set(cursors.keys)
            for (connection, cursor) in cursors {
                guard seen[connection, default: []].insert(cursor).inserted else { throw ProjectsProblem.response }
            }
            if !cursors.isEmpty { arguments = githubArguments(cursors: cursors, now: now) }
        }
        guard let login else { throw ProjectsProblem.response }
        return ProjectsGitHub(login: login, reviews: Array(reviews.values.sorted(by: newerPRFirst).prefix(1_000)),
                              own: Array(own.values.sorted { $0.updatedAt > $1.updatedAt }.prefix(100)),
                              repositories: repos.values.sorted { $0.pushedAt > $1.pushedAt },
                              moreReviews: moreReviews, moreOwn: moreOwn, checkDetailsIncomplete: checkDetailsIncomplete)
    }

    static let vercelHost = "api.vercel.com"
    static let vercelTeamsPath = "/v2/teams"

    typealias TokenProbe = (String, String, [URLQueryItem]) async throws -> (Data, HTTPURLResponse)

    static func checkVercelToken(now: () -> Date = Date.init, read: TokenProbe) async throws -> ProjectsTokenIdentity {
        let (user, userResponse) = try await read(vercelHost, "/v2/user", [])
        if let problem = vercelTokenProblem(userResponse, data: user, now: now()) { throw problem }
        let username = try vercelUsername(user)
        do {
            let (data, response) = try await read(vercelHost, vercelTeamsPath, [URLQueryItem(name: "limit", value: "10")])
            if let problem = vercelTokenProblem(response, data: data, now: now()) { throw problem }
            let teams = try vercelTeams(data).teams.compactMap { $0.name ?? $0.slug }
            return .vercel(username: username, teams: teams, teamsProblem: nil)
        } catch {
            try Task.checkCancellation()
            let problem = ProjectsProblem(error)
            switch problem {
            case .rateLimited, .server, .network, .offline, .timeout:
                return .vercel(username: username, teams: [], teamsProblem: problem)
            default:
                throw problem
            }
        }
    }

    struct VercelTeams: Decodable, Sendable {
        struct Team: Decodable, Sendable {
            let id: String
            let slug: String?
            let name: String?
        }
        struct Pagination: Decodable, Sendable { let next: Int64? }
        let teams: [Team]
        let pagination: Pagination?
    }

    static func vercelTeams(_ data: Data) throws -> VercelTeams {
        try JSONDecoder().decode(VercelTeams.self, from: data)
    }

    static func includesPersonalVercelScope(defaultTeamID: String?, teamIDs: Set<String>) -> Bool {
        guard let defaultTeamID else { return true }
        return !teamIDs.contains(defaultTeamID)
    }

    private struct VercelUser: Decodable {
        struct User: Decodable { let username: String }
        let user: User
    }

    private struct VercelTokenError: Decodable {
        struct Detail: Decodable {
            struct Limit: Decodable {
                let reset: Double?
                let resetMs: Double?
            }
            let code: String?
            let message: String?
            let invalidToken: Bool?
            let limit: Limit?
        }
        let error: Detail
    }

    static func vercelUsername(_ data: Data) throws -> String {
        let username = try JSONDecoder().decode(VercelUser.self, from: data).user.username
        guard !username.isEmpty else { throw ProjectsProblem.response }
        return username
    }

    static func vercelTokenProblem(_ response: HTTPURLResponse, data: Data, now: Date) -> ProjectsProblem? {
        let detail = (try? JSONDecoder().decode(VercelTokenError.self, from: data))?.error
        switch response.statusCode {
        case 401, 403:
            let message = detail?.message?.lowercased() ?? ""
            if detail?.code == "project_scoped_token" || message.contains("project-scoped token") {
                return .vercelProjectToken
            }
            if message.contains("expired") { return .expiredToken }
            if detail?.invalidToken == true { return .invalidToken }
            return ProjectsProblem.httpStatus(response.statusCode)
        case 429:
            let reset = detail?.limit?.resetMs.map { $0 / 1000 } ?? detail?.limit?.reset
            return .rateLimited(retryDate(response, resetHeader: "X-RateLimit-Reset", reset: reset, now: now))
        case 500...599: return .server
        default: return ProjectsProblem.httpStatus(response.statusCode)
        }
    }

    private static func retryDate(_ response: HTTPURLResponse, resetHeader: String, reset: Double? = nil, now: Date) -> Date? {
        if let retry = response.value(forHTTPHeaderField: "Retry-After") {
            if let seconds = Double(retry), seconds.isFinite, seconds >= 0 {
                return now.addingTimeInterval(seconds)
            }
            let format = DateFormatter()
            format.locale = Locale(identifier: "en_US_POSIX")
            format.timeZone = TimeZone(secondsFromGMT: 0)
            format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
            if let date = format.date(from: retry), date >= now { return date }
        }
        let reset = response.value(forHTTPHeaderField: resetHeader).flatMap(Double.init) ?? reset
        guard let reset, reset.isFinite, reset >= now.timeIntervalSince1970 else { return nil }
        return Date(timeIntervalSince1970: reset)
    }

    struct VercelProjects: Decodable {
        struct Project: Decodable, Sendable {
            struct Target: Decodable, Sendable { let id: String? }
            struct Link: Decodable, Sendable {
                let type: String?
                let org: String?
                let repo: String?

                var repository: String? {
                    guard type == "github", let org, let repo else { return nil }
                    return "\(org)/\(repo)".lowercased()
                }
            }
            let id: String
            let link: Link?
            let linkPresent: Bool
            let publishedID: String?
            /// Lossy: a missing, null or non-string value is nil and never fails the project.
            let name: String?
            let avatar: String?
            /// The response carried the `avatar` key (null included).
            let avatarPresent: Bool
            let accountId: String?

            private enum CodingKeys: String, CodingKey { case id, link, targets, name, avatar, accountId }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                id = try container.decode(String.self, forKey: .id)
                linkPresent = container.contains(.link)
                link = try container.decodeIfPresent(Link.self, forKey: .link)
                publishedID = (try? container.decode([String: Target?].self, forKey: .targets))?["production"]??.id
                name = try? container.decodeIfPresent(String.self, forKey: .name)
                avatarPresent = container.contains(.avatar)
                avatar = ProjectIconCore.avatarKey(try? container.decodeIfPresent(String.self, forKey: .avatar))
                accountId = try? container.decodeIfPresent(String.self, forKey: .accountId)
            }

            /// This project as the icon store sees it; `team` is the scope's team id, nil for the personal scope.
            /// /v9 is undocumented: a field it leaves out keeps the value the store already has.
            func iconLink(team: String?) -> ProjectIconCore.Link {
                ProjectIconCore.link(projectID: id, teamID: ProjectIconCore.teamID(scope: team, accountID: accountId),
                                     name: name, repoID: link?.repository, avatar: avatar, avatarPresent: avatarPresent,
                                     repositoryPresent: linkPresent)
            }
        }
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
                let githubCommitSha: String?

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
            let ready: Double?
            let softDeletedByRetention: Bool?
            let gitSource: GitSource?
            let customEnvironment: CustomEnvironment?
            let customEnvironmentId: String?
            struct CustomEnvironment: Decodable { let id: String? }

            struct GitSource: Decodable { let sha: String? }

            func model(scope: String) -> ProjectDeployment? {
                guard softDeletedByRetention != true else { return nil }
                return ProjectDeployment(deploymentID: uid ?? id, projectID: projectId ?? "\(scope)/\(name.lowercased())",
                                  apiProjectID: projectId, name: name,
                                  repository: meta?.repository, createdAt: Date(timeIntervalSince1970: created / 1000),
                                  production: target == "production", state: ProjectDeployState(vercel: readyState ?? state),
                                  siteURL: url.flatMap { webURL($0.contains("://") ? $0 : "https://\($0)") },
                                  inspectorURL: webURL(inspectorUrl), head: meta?.githubCommitSha ?? gitSource?.sha, target: target,
                                  finishedAt: ready.flatMap { $0 >= created ? Date(timeIntervalSince1970: $0 / 1000) : nil },
                                  customEnvironment: customEnvironment != nil || customEnvironmentId != nil)
            }
        }

        let deployments: [Deployment]
    }

    static func vercel(_ data: Data, scope: String = "personal") throws -> [ProjectDeployment] {
        try JSONDecoder().decode(VercelResponse.self, from: data).deployments.compactMap { $0.model(scope: scope) }
    }

    struct VercelDeploymentTiming: Decodable {
        struct Duration: Decodable { let endTime: Double? }
        let duration: Duration?

        static func finish(_ data: Data) throws -> Date? {
            try JSONDecoder().decode(Self.self, from: data).duration?.endTime
                .flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0 / 1000) : nil }
        }
    }

    static func latestDeploymentObservations(_ deployments: [ProjectDeployment]) -> [ProjectDeployment] {
        var latest: [ProjectDeployment] = []
        var indices: [String: Int] = [:]
        for deployment in deployments {
            if let id = deployment.deploymentID {
                if let index = indices[id] {
                    let previous = latest[index]
                    let previousIsNewer = previous.observedAt.map { $0 > (deployment.observedAt ?? .distantPast) } == true
                    let earlier = previousIsNewer ? deployment : previous
                    let deployment = previousIsNewer ? previous : deployment
                    latest[index] = ProjectDeployment(
                        deploymentID: id, projectID: deployment.apiProjectID == nil ? earlier.projectID : deployment.projectID,
                        apiProjectID: deployment.apiProjectID ?? earlier.apiProjectID,
                        name: deployment.name, repository: deployment.repository ?? earlier.repository,
                        createdAt: deployment.createdAt, production: deployment.production, state: deployment.state,
                        siteURL: deployment.siteURL ?? earlier.siteURL, inspectorURL: deployment.inspectorURL ?? earlier.inspectorURL,
                        head: deployment.head ?? earlier.head, target: deployment.target ?? earlier.target,
                        finishedAt: deployment.finishedAt ?? earlier.finishedAt, publishedID: deployment.publishedID ?? earlier.publishedID,
                        customEnvironment: deployment.customEnvironment || earlier.customEnvironment,
                        observedAt: deployment.observedAt ?? earlier.observedAt
                    )
                    continue
                }
                indices[id] = latest.count
            }
            latest.append(deployment)
        }
        return latest
    }

    struct VercelSupplement: Sendable {
        var items: [ProjectDeployment] = []
        var problem: ProjectsProblem?
    }

    static func vercelPreviews(_ commits: [String], deadline: ContinuousClock.Instant,
                               requestLimit: Duration = .seconds(5),
                               fetch: @escaping @Sendable (String) async throws -> [ProjectDeployment]) async -> VercelSupplement {
        var result = VercelSupplement()
        var failures = 0
        for sha in commits {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero, !Task.isCancelled else {
                result.problem = result.problem ?? .timeout
                break
            }
            do {
                let limit = min(remaining, requestLimit)
                let items = try await withThrowingTaskGroup(of: [ProjectDeployment].self) { group in
                    group.addTask { try await fetch(sha) }
                    group.addTask {
                        try await Task.sleep(for: limit)
                        throw ProjectsProblem.timeout
                    }
                    defer { group.cancelAll() }
                    guard let value = try await group.next() else { throw ProjectsProblem.response }
                    return value
                }
                result.items += items
            } catch {
                let problem = ProjectsProblem(error)
                if result.problem == nil || problem.isTokenRejection || problem.retryDeadline(now: Date()) != nil {
                    result.problem = problem
                }
                failures += 1
                if problem == .timeout || problem.invalidatesScope || problem.retryDeadline(now: Date()) != nil
                    || failures >= 2 || Task.isCancelled { break }
            }
        }
        return result
    }

    static func vercelProjectDeployments(recent: [ProjectDeployment], directory: Set<String>,
        supplement: @escaping @Sendable (String, [ProjectDeployment]) async -> VercelSupplement = { _, _ in VercelSupplement() },
        fetch: @escaping @Sendable (String, Bool) async throws -> [ProjectDeployment]
    ) async -> ProjectsVercelScopeRead {
        let recentByProject = Dictionary(grouping: recent, by: \.projectID)
        let projects = directory.union(recent.compactMap(\.apiProjectID)).sorted()
        var results: [ProjectDeployment] = []
        var failures: [String: ProjectsProblem] = [:]
        var inaccessible = Set<String>()
        var complete = Set<String>()
        for start in stride(from: 0, to: projects.count, by: 8) {
            let chunk = projects[start..<min(projects.count, start + 8)]
            await withTaskGroup(of: (String, [ProjectDeployment], ProjectsProblem?, Bool).self) { group in
                for project in chunk {
                    group.addTask {
                        do {
                            let production = try await fetch(project, true)
                            var result = await supplement(project, latestDeploymentObservations(recentByProject[project, default: []] + production))
                            if recentByProject[project] == nil, result.problem?.retryDeadline(now: Date()) == nil {
                                do { result.items.insert(contentsOf: try await fetch(project, false), at: 0) }
                                catch {
                                    let problem = ProjectsProblem(error)
                                    if result.problem == nil || problem.isTokenRejection || problem.retryDeadline(now: Date()) != nil {
                                        result.problem = problem
                                    }
                                }
                            }
                            return (project, production + result.items, result.problem, true)
                        } catch {
                            return (project, [], ProjectsProblem(error), false)
                        }
                    }
                }
                for await (project, items, problem, productionRead) in group {
                    results.append(contentsOf: items)
                    failures[project] = problem
                    if productionRead { complete.insert(project) }
                    else if problem?.invalidatesScope == true { inaccessible.insert(project) }
                }
            }
            let now = Date()
            let latest = chunk.compactMap { id in failures[id]?.retryDeadline(now: now) }.max()
            if let latest {
                for project in projects.dropFirst(start + chunk.count) {
                    failures[project] = .rateLimited(latest)
                }
                break
            }
        }
        let all = latestDeploymentObservations(recent.filter { !inaccessible.contains($0.projectID) } + results)
        let outcome: ProjectsScopes<ProjectDeployment>.Outcome = failures.isEmpty ? .loaded(all) : .partial(all, failures)
        return ProjectsVercelScopeRead(outcome: outcome, completeProjects: complete)
    }

    private struct SentryCredentials: Decodable {
        struct Auth: Decodable { let scopes: [String] }
        struct User: Decodable {
            let name: String?
            let username: String?
        }
        let auth: Auth?
        let user: User?
    }

    private struct SentryTokenError: Decodable { let detail: String }

    static func sentryTokenTypeProblem(_ token: String) -> ProjectsProblem? {
        token.hasPrefix("sntrys_") ? .sentryOrganizationToken : nil
    }

    static func sentryTokenProblem(_ response: HTTPURLResponse, data: Data, now: Date,
                                   permissions: [ProjectsProblem.SentryPermission] = ProjectsProblem.SentryPermission.allCases)
        -> ProjectsProblem? {
        switch response.statusCode {
        case 401:
            let detail = (try? JSONDecoder().decode(SentryTokenError.self, from: data))?.detail.lowercased()
            return detail?.contains("expired") == true ? .expiredToken : .invalidToken
        case 403: return .sentryPermission(permissions)
        case 429: return .rateLimited(retryDate(response, resetHeader: "X-Sentry-Rate-Limit-Reset", now: now))
        case 500...599: return .server
        default: return ProjectsProblem.httpStatus(response.statusCode)
        }
    }

    static func sentryUsername(_ data: Data) throws -> String {
        let credentials = try JSONDecoder().decode(SentryCredentials.self, from: data)
        guard let auth = credentials.auth, let user = credentials.user else { throw ProjectsProblem.invalidToken }
        let missing = ProjectsProblem.SentryPermission.allCases.filter { !auth.scopes.contains($0.rawValue) }
        guard missing.isEmpty else { throw ProjectsProblem.sentryPermission(missing) }
        guard let name = [user.name, user.username].compactMap({ $0 }).first(where: { !$0.isEmpty }) else {
            throw ProjectsProblem.response
        }
        return name
    }

    static func checkSentryToken(now: () -> Date = Date.init, read: TokenProbe) async throws -> ProjectsTokenIdentity {
        let host = ProjectsSentryOrganization.host
        let (credentials, credentialsResponse) = try await read(host, "/api/0/", [])
        if let problem = sentryTokenProblem(credentialsResponse, data: credentials, now: now()) { throw problem }
        let username = try sentryUsername(credentials)
        let (orgs, orgsResponse) = try await read(host, ProjectsSentryOrganization.path, [])
        if let problem = sentryTokenProblem(orgsResponse, data: orgs, now: now(), permissions: [.organization]) {
            throw problem
        }
        let organizations = try sentryPage(orgs, as: ProjectsSentryOrganization.self)
        var firstProblem: ProjectsProblem?
        for org in organizations {
            do {
                let (issues, response) = try await read(org.regionHost, org.issuesPath, [URLQueryItem(name: "limit", value: "1")])
                if let problem = sentryTokenProblem(response, data: issues, now: now(), permissions: [.events]) {
                    throw problem
                }
                _ = try sentryPage(issues, as: SentryIssue.self)
                return .sentry(user: username, organizations: organizations.map(\.slug), partial: firstProblem != nil)
            } catch {
                try Task.checkCancellation()
                if firstProblem == nil { firstProblem = ProjectsProblem(error) }
            }
        }
        throw firstProblem ?? .sentryNoOrganizations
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
        let title: String?
        let shortId: String?
        let permalink: String?
        let priority: String?
        let status: String?
        let issueCategory: String?
        let firstSeen: String?
        let lastSeen: String?
        let count: String?
        let userCount: Int?

        func url(in group: ProjectSentry) -> URL? {
            if let link = webURL(permalink) { return link }
            guard let base = group.issuesURL else { return nil }
            var url = URLComponents(url: base.appendingPathComponent(id), resolvingAgainstBaseURL: false)
            url?.query = nil
            return url?.url
        }
    }

    private static func isoDate(_ text: String?) -> Date? {
        guard let text else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }

    static func sentryPage<Item: Decodable>(_ data: Data, as type: Item.Type) throws -> [Item] {
        try JSONDecoder().decode([Item].self, from: data)
    }

    static func sentry(_ issues: [SentryIssue], projects: [SentryProject], org: ProjectsSentryOrganization) -> [ProjectSentry] {
        var bySlug: [String: SentryProject] = [:]
        for project in projects { bySlug[project.slug] = project }
        var grouped: [String: [SentryIssue]] = [:]
        var seen = Set<String>()
        for issue in issues where seen.insert(issue.id).inserted {
            bySlug[issue.project.slug] = issue.project
            grouped[issue.project.slug, default: []].append(issue)
        }
        return bySlug.values.map {
            let issues = grouped[$0.slug, default: []]
            return ProjectSentry(organization: org.slug, slug: $0.slug, newIssues: issues.count,
                                 issuesURL: org.issuesURL(projectID: $0.id), issues: issues)
        }
    }

    static func normalized(_ name: String) -> String {
        String(name.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    private static func vercelDeploymentID(_ url: URL?) -> String? {
        guard let url, url.host?.lowercased() == "vercel.com" else { return nil }
        return url.pathComponents.last { $0.hasPrefix("dpl_") }
    }

    private static func inspectorPath(_ url: URL) -> String? {
        url.host?.lowercased() == "vercel.com" && url.pathComponents.count >= 4 ? url.path : nil
    }

    private static func failedJobPath(_ check: ProjectCheckDetail) -> String? {
        guard let url = check.url, url.host?.lowercased() == "github.com",
              url.path.contains("/actions/runs/"), url.path.contains("/job/") else { return nil }
        return url.path
    }

    static func productionAttempt(_ group: [ProjectDeployment]) -> ProjectDeployment? {
        group.filter { $0.production && ($0.state == .ready || $0.state == .failed) }
            .min(by: newestDeployFirst)
    }

    static func currentDeployFailure(_ deploy: ProjectDeployment, now: Date) -> Bool {
        deploy.state == .failed && recent(deploy.finished, within: failureWindow, now: now)
    }

    static func deployFailure(_ deploy: ProjectDeployment) -> ProjectFailure {
        ProjectFailure(kind: .deploy, id: deploy.projectID, label: deploy.name)
    }

    private static func deploymentIdentity(_ deploy: ProjectDeployment) -> String? {
        deploy.inspectorURL.flatMap(inspectorPath)
    }

    static func merge(github: ProjectsGitHub?, deployments: [ProjectDeployment], sentry: [ProjectSentry],
                      now: Date, pinned: Set<String> = [], snoozes: [String: Date] = [:],
                      githubReadAt: Date? = nil, coverageReads: [Date] = []) -> ProjectsSnapshot {
        var nextUpdate: Date?
        func schedule(_ date: Date) {
            guard date > now else { return }
            nextUpdate = min(nextUpdate ?? date, date)
        }
        func window(_ date: Date, _ duration: TimeInterval) -> Bool {
            if date > now { schedule(date) }
            let end = date.addingTimeInterval(duration)
            // The limits are inclusive. Rebuild just after the last valid instant.
            if end >= now { schedule(end.addingTimeInterval(0.001)) }
            return recent(date, within: duration, now: now)
        }

        for read in coverageReads { _ = window(read, freshnessWindow) }
        let githubCurrent = githubReadAt.map { window($0, freshnessWindow) } == true
        let repos = github?.repositories ?? []
        let reposByID = Dictionary(repos.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let reposByName = Dictionary(grouping: reposByID.values, by: { normalized($0.name) })
        let deployments = latestDeploymentObservations(deployments)
        let deployGroups = Dictionary(grouping: deployments, by: \.projectID)
        var latestProduction: [ProjectDeployment] = []
        var incidents: [ProjectIncident] = []
        var deployFailures: [ProjectFailure] = []
        var deploysByRepo: [String: [ProjectDeployment]] = [:]
        var githubFailures: [ProjectFailure] = []
        var productionBuilding = false
        var uncertainProductionTiming = false

        func currentFailures(_ details: [ProjectCheckDetail]) -> [ProjectCheckDetail] {
            details.filter { detail in detail.failed && detail.date.map { window($0, failureWindow) } == true }
                .sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
        }

        for group in deployGroups.values {
            let linked = Set(group.compactMap(\.repository))
            func repository(_ deploy: ProjectDeployment) -> String? {
                if let exact = deploy.repository { return exact }
                guard github != nil, linked.isEmpty, !(deploy.production && deploy.state == .failed),
                      let matches = reposByName[normalized(deploy.name)], matches.count == 1 else { return nil }
                return matches.first?.id
            }
            for deploy in group {
                if let id = repository(deploy) { deploysByRepo[id, default: []].append(deploy) }
            }
            let production = group.filter(\.production).sorted(by: newestDeployFirst)
            productionBuilding = productionBuilding || production.contains { $0.state == .building }
            if var latest = production.first {
                latest.repository = repository(latest)
                latestProduction.append(latest)
            }
            guard let attempt = productionAttempt(production), attempt.state == .failed else { continue }
            if attempt.finishedAt == nil && window(attempt.createdAt, deploymentTimingWindow) {
                uncertainProductionTiming = true
            }
            guard window(attempt.finished, failureWindow) else { continue }
            let id = "deploy|\(attempt.projectID)"
            incidents.append(ProjectIncident(id: id, kind: .deploy, repository: attempt.repository,
                                             date: attempt.finished, deploy: attempt, retrying: production.first?.state == .building))
            deployFailures.append(deployFailure(attempt))
        }
        let productionByRepo = Dictionary(grouping: latestProduction.compactMap { deploy in
            deploy.repository.map { ($0, deploy) }
        }, by: { $0.0 }).mapValues { $0.map(\.1).sorted(by: newestDeployFirst) }
        let allProjects = reposByID.values.map { repo in
            let deploys = deploysByRepo[repo.id, default: []]
            let production = productionByRepo[repo.id, default: []]
            return TrayProject(repository: repo, deployment: production.first ?? deploys.sorted(by: newestDeployFirst).first,
                               sentry: nil, activity: repo.pushedAt, pinned: pinned.contains(repo.id), production: production)
        }
        let sentryAssignments = assignSentry(sentry, to: allProjects)
        let sentryRepositories = Dictionary(sentryAssignments.map { ("\($0.value.organization)/\($0.value.slug)", $0.key) },
                                            uniquingKeysWith: { first, _ in first })
        for group in sentry {
            for issue in group.issues where issue.priority == "high" && issue.status == "unresolved" && issue.issueCategory == "error" {
                guard let first = isoDate(issue.firstSeen), let last = isoDate(issue.lastSeen), last >= first else { continue }
                let firstCurrent = window(first, day)
                let lastCurrent = window(last, day)
                guard firstCurrent && lastCurrent else { continue }
                let repository = sentryRepositories["\(group.organization)/\(group.slug)"]
                incidents.append(ProjectIncident(id: "sentry|\(group.organization)|\(issue.id)", kind: .sentry,
                                                 repository: repository, date: first, issue: issue, sentry: group))
            }
        }

        // Same SHA alone is insufficient evidence that CI and a deploy are reporting the same failure.
        let deployIndices = incidents.indices.filter { incidents[$0].kind == .deploy }
        let byDeploymentID = Dictionary(grouping: deployIndices, by: { incidents[$0].deploy?.deploymentID })
        let byInspector = Dictionary(grouping: deployIndices, by: { incidents[$0].deploy.flatMap(deploymentIdentity) })
        var seenJobs = Set<String>()
        func unmatched(_ checks: [ProjectCheckDetail]) -> [ProjectCheckDetail] {
            checks.filter { check in
                let idMatches = check.deploymentID.map { byDeploymentID[$0, default: []] } ?? []
                let linkMatches = check.url.flatMap(inspectorPath).map { byInspector[$0, default: []] } ?? []
                let matches = Set(idMatches + linkMatches)
                guard matches.count == 1, let index = matches.first else {
                    return failedJobPath(check).map { seenJobs.insert($0).inserted } ?? true
                }
                if !incidents[index].failedChecks.contains(where: { $0.name == check.name && $0.url == check.url }) {
                    incidents[index].failedChecks.append(check)
                }
                return false
            }
        }

        for repo in reposByID.values.sorted(by: { $0.id < $1.id }) where repo.checks == .failure {
            let checks = currentFailures(repo.checkDetails)
            guard let date = checks.first?.date else { continue }
            githubFailures.append(ProjectFailure(kind: .ci, id: repo.id, label: repo.nameWithOwner))
            let remaining = unmatched(checks)
            if !remaining.isEmpty {
                incidents.append(ProjectIncident(id: "ci|\(repo.id)", kind: .ci, repository: repo.id,
                                                 date: remaining.first?.date ?? date, repo: repo, failedChecks: remaining))
            }
        }

        let ownPRs = uniquePRs(github?.own ?? []).filter { window($0.updatedAt, pullRequestWindow) }
        var blocked = Set<String>()
        var coveredByIncident = Set<String>()
        for pr in ownPRs {
            let checks = pr.checks == .failure ? currentFailures(pr.checkDetails) : []
            if !checks.isEmpty { githubFailures.append(ProjectFailure(kind: .pullRequest, id: pr.id, label: pr.label)) }
            guard pr.review != .draft else { continue }
            let repo = pr.repository.lowercased()
            let remaining = unmatched(checks)
            if !remaining.isEmpty || pr.review == .changesRequested || pr.mergeable == "CONFLICTING" || pr.mergeState == "DIRTY" {
                blocked.insert(pr.id)
                incidents.append(ProjectIncident(id: "pr|\(pr.id)", kind: .pullRequest, repository: repo,
                                                 date: remaining.first?.date ?? pr.updatedAt, pr: pr, failedChecks: remaining))
            } else if !checks.isEmpty {
                coveredByIncident.insert(pr.id)
            }
        }

        let allReviews = uniquePRs(github?.reviews ?? [])
        let eligibleReviews = allReviews.filter {
            $0.review != .draft && !blocked.contains($0.id) && !coveredByIncident.contains($0.id)
                && window($0.updatedAt, reviewWindow)
        }.sorted { lhs, rhs in
            lhs.updatedAt == rhs.updatedAt ? lhs.id < rhs.id : lhs.updatedAt < rhs.updatedAt
        }
        let activeSnoozes = snoozes.filter { $0.value > now }
        let knownReviewTitles = Dictionary(uniqueKeysWithValues: allReviews.map { ($0.id, $0.title) })
        var snoozed: [ProjectsSnoozedReview] = []
        for (id, until) in activeSnoozes {
            schedule(until)
            snoozed.append(ProjectsSnoozedReview(id: id, title: knownReviewTitles[id] ?? id, until: until))
        }
        snoozed.sort { lhs, rhs in
            if lhs.until != rhs.until { return lhs.until < rhs.until }
            return lhs.id < rhs.id
        }
        let reviews = eligibleReviews.filter { activeSnoozes[$0.id] == nil }
        let reviewIDs = Set(eligibleReviews.map(\.id))
        let readyIDs = Set(githubCurrent ? ownPRs.filter(\.ready).map(\.id) : [])
        let own = ownPRs.filter { !blocked.contains($0.id) && !coveredByIncident.contains($0.id) && !reviewIDs.contains($0.id) }
            .sorted {
                func rank(_ pr: ProjectPullRequest) -> Int { readyIDs.contains(pr.id) ? 0 : (pr.review == .draft ? 2 : 1) }
                if rank($0) != rank($1) { return rank($0) < rank($1) }
                return newerPRFirst($0, $1)
            }

        var previews: [String: URL] = [:]
        let readyPreviews = Dictionary(grouping: deployments.filter { deploy in
            githubCurrent && deploy.preview && deploy.state == .ready && deploy.siteURL != nil
                && deploy.observedAt.map { window($0, freshnessWindow) } == true
        }, by: \.repository)
        for pr in reviews + own + incidents.compactMap(\.pr) {
            guard let head = pr.head else { continue }
            let candidates = readyPreviews[pr.repository.lowercased(), default: []]
            previews[pr.id] = candidates.filter { $0.head?.caseInsensitiveCompare(head) == .orderedSame }
                .sorted(by: newestDeployFirst).first?.siteURL
        }

        let uniqueIncidents = Dictionary(incidents.map { ($0.id, $0) }, uniquingKeysWith: {
            $0.date >= $1.date ? $0 : $1
        }).values.sorted {
            if $0.kind != $1.kind { return $0.kind.rawValue < $1.kind.rawValue }
            if $0.critical != $1.critical { return $0.critical }
            if $0.date != $1.date { return $0.date > $1.date }
            return $0.id < $1.id
        }
        let projects = allProjects.filter {
            $0.pinned || window($0.repository.pushedAt, repositoryWindow)
        }.map { project in
            var project = project
            project.sentry = sentryAssignments[project.id]
            return project
        }.sorted {
            if $0.pinned != $1.pinned { return $0.pinned }
            if $0.activity != $1.activity { return $0.activity > $1.activity }
            return $0.id < $1.id
        }

        return ProjectsSnapshot(reviews: reviews, own: own, projects: projects, incidents: uniqueIncidents,
                                snoozed: snoozed, previews: previews,
                                githubFailures: githubFailures.sorted { $0.id < $1.id },
                                deployFailures: deployFailures.sorted { $0.id < $1.id },
                                readyIDs: readyIDs.intersection(own.map(\.id)), productionBuilding: productionBuilding,
                                uncertainProductionTiming: uncertainProductionTiming, nextUpdate: nextUpdate)
    }

    private static func uniquePRs(_ prs: [ProjectPullRequest]) -> [ProjectPullRequest] {
        Dictionary(prs.map { ($0.id, $0) }, uniquingKeysWith: { newerPRFirst($0, $1) ? $0 : $1 }).values.sorted(by: newerPRFirst)
    }

    private static func newerPRFirst(_ lhs: ProjectPullRequest, _ rhs: ProjectPullRequest) -> Bool {
        lhs.updatedAt == rhs.updatedAt ? lhs.id < rhs.id : lhs.updatedAt > rhs.updatedAt
    }

    static func newestDeployFirst(_ lhs: ProjectDeployment, _ rhs: ProjectDeployment) -> Bool {
        if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
        return (lhs.deploymentID ?? lhs.projectID) < (rhs.deploymentID ?? rhs.projectID)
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

    /// An incomplete read keeps only failures GitHub still reports: a recovered one can alert again.
    static func githubFailureBaseline(previous: [ProjectFailure]?, current: [ProjectFailure],
                                      github: ProjectsGitHub?) -> [ProjectFailure] {
        guard let github, github.checkDetailsIncomplete, let previous else { return current }
        let repositories = Set(github.repositories.filter { $0.checks == .failure }.map(\.id))
        let pullRequests = Set(github.own.filter { $0.checks == .failure }.map(\.id))
        var seen = Set(current.map(\.notificationID))
        return current + previous.filter { failure in
            (failure.kind == .ci ? repositories : pullRequests).contains(failure.id)
                && seen.insert(failure.notificationID).inserted
        }
    }

    static func trayTitle(_ count: Int, partial: Bool = false) -> (english: String, spanish: String) {
        let countText = count == 1 ? ("1 pending", "1 pendiente") : ("\(count) pending", "\(count) pendientes")
        let english = "Projects · " + countText.0
        let spanish = "Proyectos · " + countText.1
        return partial ? (english + " · Partial data", spanish + " · Lectura parcial") : (english, spanish)
    }

    static func relativeAge(_ date: Date, now: Date = Date(), language: String) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: language)
        formatter.unitsStyle = .short
        formatter.dateTimeStyle = .named
        return formatter.localizedString(for: min(date, now), relativeTo: now)
    }

    private static func publicCheckURL(_ url: URL?) -> URL? {
        guard let url, let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.percentEncodedQuery == nil, components.percentEncodedFragment == nil else { return nil }
        return url
    }

    private static func canonicalJob(_ url: URL) -> URL? {
        let path = url.pathComponents
        guard url.host?.lowercased() == "github.com", path.count >= 8,
              path[3] == "actions", path[4] == "runs", path[6] == "job",
              githubOrigin("https://github.com/\(path[1])/\(path[2])") != nil,
              path[5].allSatisfy(\.isNumber), path[7].allSatisfy(\.isNumber) else { return nil }
        return URL(string: "https://github.com" + path[1...7].map { "/" + $0 }.joined())
    }

    static func webURL(_ text: String?) -> URL? {
        guard let text, let components = URLComponents(string: text), ["http", "https"].contains(components.scheme?.lowercased()),
              components.host != nil, components.user == nil, components.password == nil else { return nil }
        let credentials = ["token", "secret", "password", "passwd", "authorization", "credential", "signature",
                           "apikey", "accesskey", "clientkey", "vercelprotectionbypass"]
        func sensitive(_ name: String) -> Bool {
            let decoded = name.removingPercentEncoding ?? name
            let key = normalized(decoded)
            return credentials.contains(where: { key.contains($0) })
                || ["auth", "key", "sig", "code", "pwd", "jwt"].contains(key)
                || key.hasPrefix("xamz") || key.hasPrefix("xgoog")
        }
        let queryParts = (components.query ?? "").split { $0 == "&" || $0 == ";" }
        guard !(components.queryItems ?? []).contains(where: { sensitive($0.name) }),
              !queryParts.contains(where: { field in
                  field.split(separator: "=", maxSplits: 1).first.map { sensitive(String($0)) } == true
              }) else { return nil }
        return components.url
    }

    static func githubOrigin(_ remote: String) -> String? {
        let path: String
        if remote.hasPrefix("git@github.com:") {
            path = String(remote.dropFirst("git@github.com:".count))
        } else {
            guard let url = URLComponents(string: remote), url.host?.lowercased() == "github.com",
                  url.port == nil, url.password == nil, url.query == nil, url.fragment == nil,
                  (url.scheme == "https" && url.user == nil) || (url.scheme == "ssh" && url.user == "git") else { return nil }
            path = String(url.path.dropFirst())
        }
        let id = path.hasSuffix(".git") ? String(path.dropLast(4)) : path
        let parts = id.split(separator: "/", omittingEmptySubsequences: false)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.unicodeScalars.allSatisfy(allowed.contains) }) else { return nil }
        return id.lowercased()
    }

    static func configuredCloneCandidates(_ roots: [String]) -> [String] {
        roots.flatMap { configured -> [String] in
            let root = (configured.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath
            guard root.hasPrefix("/") else { return [] }
            let children = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
            return [root] + children.filter { !$0.hasPrefix(".") }.map { root + "/" + $0 }
        }
    }

    struct VerifiedClone {
        let path: String
        let origin: String
    }

    static func verifiedClone(_ path: String, environment: [String: String],
                              run: ([String], [String: String]) -> String?) -> VerifiedClone? {
        guard path.hasPrefix("/") else { return nil }
        let canonical = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().path
        guard FileManager.default.fileExists(atPath: canonical + "/.git") else { return nil }
        // These local-only calls must use the worktree we are about to hand to the editor.
        let isolated = environment.filter { !$0.key.hasPrefix("GIT_") }
        guard let top = run(["-C", canonical, "rev-parse", "--show-toplevel"], isolated) else { return nil }
        let root = String(top.dropLast(top.hasSuffix("\n") ? 1 : 0))
        guard root.hasPrefix("/"), URL(fileURLWithPath: root, isDirectory: true).resolvingSymlinksInPath().path == canonical,
              let config = run(["-C", canonical, "config", "--local", "--null", "--get-all", "remote.origin.url"], isolated)
        else { return nil }
        let values = config.split(separator: "\0", omittingEmptySubsequences: false)
        guard values.count == 2, values.last?.isEmpty == true, let origin = values.first.map(String.init),
              githubOrigin(origin) != nil else { return nil }
        return VerifiedClone(path: canonical, origin: origin)
    }

    static func uniqueClones(_ originsByPath: [String: [String]]) -> [String: String] {
        let matches = originsByPath.compactMap { path, remotes -> (String, String)? in
            guard remotes.count == 1, let remote = remotes.first, let id = githubOrigin(remote) else { return nil }
            return (id, path)
        }
        return Dictionary(grouping: matches, by: { $0.0 }).compactMapValues { $0.count == 1 ? $0.first?.1 : nil }
    }
}

enum ProjectsEditor: String, CaseIterable {
    case cursor = "com.todesktop.230313mzl4w4u92"
    case vscode = "com.microsoft.VSCode"
    case zed = "dev.zed.Zed"
    case windsurf = "com.exafunction.windsurf"

    var name: String {
        switch self {
        case .cursor: "Cursor"
        case .vscode: "Visual Studio Code"
        case .zed: "Zed"
        case .windsurf: "Windsurf"
        }
    }

    static func resolve(preference: String, installed: (String) -> URL?) -> (name: String, url: URL)? {
        if let preferred = Self(rawValue: preference) {
            return installed(preferred.rawValue).map { (preferred.name, $0) }
        }
        for editor in allCases {
            if let url = installed(editor.rawValue) { return (editor.name, url) }
        }
        return nil
    }

    enum OpenError: Error { case unavailable, unverifiedClone }

    @MainActor
    static func openFolder(_ folder: URL, editor: URL?, launch: (URL, URL) async throws -> Void) async throws {
        guard let editor else { throw OpenError.unavailable }
        try await launch(folder, editor)
    }
}

// MARK: - Settings token card (WP1)

/// The outcome of a Test connection against the stored token.
enum ProjectsTokenTest: Equatable, Sendable {
    case passed
    case failed(ProjectsProblem)
}

/// A test result together with the connection it was taken against. Any later publish of the connection (even
/// with the same value) bumps `revision` and makes the record stale.
struct ProjectsTokenTestRecord: Equatable, Sendable {
    let result: ProjectsTokenTest
    let against: ProjectsConnection
    let revision: Int

    init(result: ProjectsTokenTest, against: ProjectsConnection, revision: Int = 0) {
        self.result = result
        self.against = against
        self.revision = revision
    }

    func isCurrent(for connection: ProjectsConnection, revision current: Int) -> Bool {
        against == connection && revision == current
    }

    /// The connection a still-current record stands for; any other connection is returned unchanged.
    func connection(over connection: ProjectsConnection, revision current: Int) -> ProjectsConnection {
        guard isCurrent(for: connection, revision: current) else { return connection }
        switch result {
        case .passed: return .connected
        case .failed(let problem): return .failed(problem)
        }
    }
}

/// What the Settings token card shows for one provider, decided from what Cala knows without reading the secret.
struct ProjectsTokenPanel: Equatable, Sendable {
    enum Mode: Equatable, Sendable {
        /// The field is shown: nothing is saved, it must be pasted again, or the saved token was rejected.
        case entry
        /// A token is saved: status and actions, no field.
        case summary
        /// Replacing a saved token: current status and the field.
        case change
    }

    enum Status: Equatable, Sendable {
        case missing, repaste, checking, saved, connected, partial
        case rejected(ProjectsProblem)
        case unverified(ProjectsProblem)
        case keychain(ProjectsProblem, tokenKnown: Bool)
    }

    let mode: Mode
    let status: Status

    private init(status: Status, editing: Bool) {
        self.status = status
        switch status {
        case .missing, .repaste, .rejected: mode = .entry
        default: mode = editing ? .change : .summary
        }
    }

    /// A success notice must not stay next to a state that says the token fails.
    var contradictsSuccess: Bool {
        switch status {
        case .rejected, .unverified, .keychain, .missing, .repaste: true
        case .checking, .saved, .connected, .partial: false
        }
    }

    static func resolve(token: ProjectsTokenState?, connection: ProjectsConnection,
                        lastTest: ProjectsTokenTestRecord?, revision: Int = 0, editing: Bool) -> Self {
        Self(status: status(token: token, connection: connection, lastTest: lastTest, revision: revision),
             editing: editing)
    }

    /// The status for a failed check, before any editing.
    static func classify(_ problem: ProjectsProblem, token: ProjectsTokenState?) -> Self {
        Self(status: failureStatus(problem, token: token), editing: false)
    }

    /// The first `limit` names and how many are left out.
    static func scopes(_ names: [String], limit: Int = 3) -> (shown: [String], hidden: Int) {
        let shown = Array(names.prefix(max(0, limit)))
        return (shown, names.count - shown.count)
    }

    private static func status(token: ProjectsTokenState?, connection: ProjectsConnection,
                               lastTest: ProjectsTokenTestRecord?, revision: Int) -> Status {
        switch token {
        case .needsRepaste: return .repaste
        case .missing: return .missing
        case .stored, nil: break
        }
        if let lastTest, lastTest.isCurrent(for: connection, revision: revision) {
            switch lastTest.result {
            case .passed: return .connected
            case .failed(let problem): return failureStatus(problem, token: token)
            }
        }
        switch connection {
        case .connected: return .connected
        case .partial: return .partial
        case .failed(let problem): return failureStatus(problem, token: token)
        case .checking: return .checking
        case .disconnected: return token == .stored ? .saved : .missing
        }
    }

    private static func failureStatus(_ problem: ProjectsProblem, token: ProjectsTokenState?) -> Status {
        switch problem {
        case .unreadableToken: .repaste
        case .noStoredToken: .missing
        case .sentryNoOrganizations: .rejected(problem)
        case .keychain, .keychainRestart, .keychainUnverified: .keychain(problem, tokenKnown: token == .stored)
        case .tokenCheckInProgress: .checking
        default: problem.isTokenRejection ? .rejected(problem) : .unverified(problem)
        }
    }
}
