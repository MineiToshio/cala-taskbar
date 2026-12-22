import Foundation

func expect(_ name: String, _ condition: @autoclosure () -> Bool) {
    guard condition() else {
        FileHandle.standardError.write(Data("FAIL \(name)\n".utf8))
        exit(1)
    }
    print("PASS \(name)")
}

if CommandLine.arguments.dropFirst().first == "--github-query" {
    print(ProjectsCore.githubQuery)
    exit(0)
}

if CommandLine.arguments.dropFirst().first == "--github-stdin" {
    do {
        let github = try ProjectsCore.github(FileHandle.standardInput.readDataToEndOfFile())
        print("Review requests: \(github.reviews.count), own PRs: \(github.own.count), repos: \(github.repositories.count)")
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("FAIL GitHub response could not be decoded\n".utf8))
        exit(1)
    }
}

if CommandLine.arguments.dropFirst().first == "--github-live" {
    do {
        let github = try ProjectsCore.paginatedGitHub(now: Date()) { arguments in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["gh"] + arguments
            process.standardError = FileHandle.nullDevice
            let pipe = Pipe()
            process.standardOutput = pipe
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw ProjectsProblem.network }
            return data
        }
        print("Review requests: \(github.reviews.count), own PRs: \(github.own.count), repos: \(github.repositories.count)")
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("FAIL paginated GitHub query or parser\n".utf8))
        exit(1)
    }
}

expect("Vercel and Sentry HTTP 401 and 403 both trigger token replacement guidance",
       ProjectsProblem.httpStatus(401) == .invalidToken && ProjectsProblem.httpStatus(403) == .accessDenied
       && [401, 403].allSatisfy { ProjectsProblem.httpStatus($0)?.isTokenRejection == true }
       && [404, 429, 500].allSatisfy { ProjectsProblem.httpStatus($0)?.isTokenRejection == false }
       && [200, 204].allSatisfy { ProjectsProblem.httpStatus($0) == nil })

func tokenResponse(_ status: Int, headers: [String: String] = [:]) -> HTTPURLResponse {
    HTTPURLResponse(url: URL(string: "https://example.test")!, statusCode: status,
                    httpVersion: "HTTP/1.1", headerFields: headers)!
}

let checkedAt = Date(timeIntervalSince1970: 1_800_000_000)
let vercelInvalid = Data(#"{"error":{"code":"forbidden","message":"Not authorized","invalidToken":true}}"#.utf8)
let vercelProject = Data(#"{"error":{"code":"forbidden","message":"This endpoint does not accept a project-scoped token"}}"#.utf8)
let vercelUser = Data(#"{"user":{"id":"example","username":"sam"}}"#.utf8)
let vercelUsername = try ProjectsCore.vercelUsername(vercelUser)
expect("Vercel token check distinguishes 403 invalidToken, project-scoped tokens and successful user responses",
       ProjectsCore.vercelTokenProblem(tokenResponse(403), data: vercelInvalid, now: checkedAt) == .invalidToken
       && ProjectsCore.vercelTokenProblem(tokenResponse(403), data: vercelProject, now: checkedAt) == .vercelProjectToken
       && ProjectsCore.vercelTokenProblem(tokenResponse(403), data: Data(), now: checkedAt) == .accessDenied
       && ProjectsCore.vercelTokenProblem(tokenResponse(200), data: vercelUser, now: checkedAt) == nil
       && vercelUsername == "sam")
expect("Vercel 429 honors Retry-After or reset time, and 5xx identifies a server error",
       ProjectsCore.vercelTokenProblem(tokenResponse(429, headers: ["Retry-After": "60"]),
                                       data: Data(), now: checkedAt) == .rateLimited(checkedAt.addingTimeInterval(60))
       && ProjectsCore.vercelTokenProblem(tokenResponse(429, headers: ["X-RateLimit-Reset": "1800000120"]),
                                          data: Data(), now: checkedAt) == .rateLimited(checkedAt.addingTimeInterval(120))
       && ProjectsCore.vercelTokenProblem(tokenResponse(500), data: Data(), now: checkedAt) == .server)

var vercelTokenRequests: [String] = []
let rateLimitedTeams = try await ProjectsCore.checkVercelToken(now: { checkedAt }) { host, path, query in
    vercelTokenRequests.append(host + path)
    switch path {
    case "/v2/user":
        expect("Vercel checks identity without a team filter", query.isEmpty)
        return (vercelUser, tokenResponse(200))
    case "/v2/teams":
        return (Data(), tokenResponse(429, headers: ["Retry-After": "60"]))
    default: throw ProjectsProblem.response
    }
}
expect("Vercel confirms the user and reports a retry time when only the teams endpoint returns 429",
       rateLimitedTeams == .vercel(username: "sam", teams: [], teamsProblem: .rateLimited(checkedAt.addingTimeInterval(60)))
       && vercelTokenRequests == ["api.vercel.com/v2/user", "api.vercel.com/v2/teams"])

let rejectedTeams: [(Int, Data, ProjectsProblem)] = [
    (401, Data(), .invalidToken),
    (403, vercelInvalid, .invalidToken),
    (403, Data(), .accessDenied)
]
for (status, body, expected) in rejectedTeams {
    var failure: ProjectsProblem?
    do {
        _ = try await ProjectsCore.checkVercelToken { _, path, _ in
            switch path {
            case "/v2/user": return (vercelUser, tokenResponse(200))
            case "/v2/teams": return (body, tokenResponse(status))
            default: throw ProjectsProblem.response
            }
        }
    } catch {
        failure = ProjectsProblem(error)
    }
    expect("Vercel fails the token check when the teams endpoint rejects access with \(status) (\(expected))",
           failure == expected)
}

let sentryInvalid = Data(#"{"detail":"Invalid token"}"#.utf8)
let sentryExpired = Data(#"{"detail":"Token expired"}"#.utf8)
expect("Sentry token check distinguishes 401 invalid, 401 expired, 403 and organization tokens",
       ProjectsCore.sentryTokenProblem(tokenResponse(401), data: sentryInvalid, now: checkedAt) == .invalidToken
       && ProjectsCore.sentryTokenProblem(tokenResponse(401), data: sentryExpired, now: checkedAt) == .expiredToken
       && ProjectsCore.sentryTokenProblem(tokenResponse(403), data: Data(), now: checkedAt) == .sentryPermission([.organization, .events])
       && ProjectsCore.sentryTokenProblem(tokenResponse(403), data: Data(), now: checkedAt, permissions: [.organization])
            == .sentryPermission([.organization])
       && ProjectsCore.sentryTokenTypeProblem("sntrys_fixture") == .sentryOrganizationToken
       && ProjectsCore.sentryTokenTypeProblem("sntryu_fixture") == nil)
expect("Sentry 429 gives the reset time when present and retry guidance without it",
       ProjectsCore.sentryTokenProblem(tokenResponse(429, headers: ["X-Sentry-Rate-Limit-Reset": "1800000120"]),
                                       data: Data(), now: checkedAt) == .rateLimited(checkedAt.addingTimeInterval(120))
       && ProjectsCore.sentryTokenProblem(tokenResponse(429), data: Data(), now: checkedAt) == .rateLimited(nil))

func sentryCredentialsProblem(_ json: String) -> ProjectsProblem? {
    do {
        _ = try ProjectsCore.sentryUsername(Data(json.utf8))
        return nil
    } catch {
        return ProjectsProblem(error)
    }
}

expect("Sentry rejects 200 responses with null auth or user, and reports each missing scope",
       sentryCredentialsProblem(#"{"auth":null,"user":null}"#) == .invalidToken
       && sentryCredentialsProblem(#"{"auth":{"scopes":["org:read","event:read"]},"user":null}"#) == .invalidToken
       && sentryCredentialsProblem(#"{"auth":{"scopes":["org:read"]},"user":{"name":"Sam"}}"#) == .sentryPermission([.events])
       && sentryCredentialsProblem(#"{"auth":{"scopes":["event:read"]},"user":{"name":"Sam"}}"#) == .sentryPermission([.organization])
       && sentryCredentialsProblem(#"{"auth":{"scopes":[]},"user":{"name":"Sam"}}"#) == .sentryPermission([.organization, .events]))

let sentryCredentials = Data(#"{"auth":{"scopes":["org:read","event:read"]},"user":{"name":"Sam","username":"sam"}}"#.utf8)
let sentryOrgs = Data(#"[{"slug":"first","links":{"regionUrl":"https://de.sentry.io"}},{"slug":"second","links":{"regionUrl":"https://us.sentry.io"}}]"#.utf8)
func sentryTokenProbe(issuesStatus: Int, secondIssuesStatus: Int = 403) async throws -> ProjectsTokenIdentity {
    try await ProjectsCore.checkSentryToken(now: { checkedAt }) { host, path, query in
        switch host + path {
        case "sentry.io/api/0/": return (sentryCredentials, tokenResponse(200))
        case "sentry.io/api/0/organizations/": return (sentryOrgs, tokenResponse(200))
        case "de.sentry.io/api/0/organizations/first/issues/":
            expect("Sentry probes one issue on the organization’s regional host",
                   query == [URLQueryItem(name: "limit", value: "1")])
            return (Data("[]".utf8), tokenResponse(issuesStatus))
        case "us.sentry.io/api/0/organizations/second/issues/":
            expect("Sentry tries the second region only after the first fails",
                   issuesStatus != 200 && query == [URLQueryItem(name: "limit", value: "1")])
            return (Data("[]".utf8), tokenResponse(secondIssuesStatus))
        default: throw ProjectsProblem.response
        }
    }
}

let sentryIdentity = try await sentryTokenProbe(issuesStatus: 200)
expect("Successful Sentry responses identify the authenticated user and organization slugs",
       sentryIdentity == .sentry(user: "Sam", organizations: ["first", "second"], partial: false))
let sentryPartial = try await sentryTokenProbe(issuesStatus: 503, secondIssuesStatus: 200)
expect("Sentry reports partial access when a later organization is readable",
       sentryPartial == .sentry(user: "Sam", organizations: ["first", "second"], partial: true))
var sentryRegionalProblem: ProjectsProblem?
do {
    _ = try await sentryTokenProbe(issuesStatus: 503)
} catch {
    sentryRegionalProblem = ProjectsProblem(error)
}
expect("Sentry preserves the first region's failure when every issue read fails",
       sentryRegionalProblem == .server)
expect("Token checks distinguish no internet from a request timeout",
       ProjectsProblem(URLError(.notConnectedToInternet)) == .offline && ProjectsProblem(URLError(.timedOut)) == .timeout)

expect("Reopening Integrations retries transient token failures with or without the tray",
       [false, true].allSatisfy { trayActive in
           ProjectsConnection.failed(.timeout).shouldProbeFromSettings(trayActive: trayActive)
           && ProjectsConnection.failed(.network).shouldProbeFromSettings(trayActive: trayActive)
           && !ProjectsConnection.failed(.invalidToken).shouldProbeFromSettings(trayActive: trayActive)
           && !ProjectsConnection.connected.shouldProbeFromSettings(trayActive: trayActive)
       } && ProjectsConnection.checking.shouldProbeFromSettings(trayActive: false)
       && !ProjectsConnection.checking.shouldProbeFromSettings(trayActive: true))

let githubJSON = """
{
  "data": {
    "viewer": {"login":"sam","repositories":{"nodes":[
      {"name":"Cala","nameWithOwner":"sam/Cala","url":"https://github.com/sam/Cala","isPrivate":true,"pushedAt":"2026-11-29T09:00:00Z",
        "defaultBranchRef":{"name":"main","target":{"oid":"head-main","statusCheckRollup":{"state":"FAILURE","contexts":{"nodes":[
          {"name":"test / Node 22","conclusion":"FAILURE","completedAt":"2026-11-29T09:30:00Z",
           "detailsUrl":"https://github.com/sam/Cala/actions/runs/123/job/456",
           "checkSuite":{"workflowRun":{"url":"https://github.com/sam/Cala/actions/runs/123"}}}
        ]}}}}},
      {"name":"Shop_Web","nameWithOwner":"Acme/Shop_Web","url":"https://github.com/Acme/Shop_Web","isPrivate":false,"pushedAt":"2026-11-28T09:00:00Z",
        "defaultBranchRef":{"name":"main","target":{"statusCheckRollup":{"state":"PENDING"}}}},
      {"name":"Old","nameWithOwner":"sam/Old","url":"https://github.com/sam/Old","isPrivate":false,"pushedAt":"2026-10-01T09:00:00Z",
        "defaultBranchRef":{"name":"main","target":{"statusCheckRollup":{"state":"FAILURE"}}}},
      {"name":"Empty","nameWithOwner":"sam/Empty","url":"https://github.com/sam/Empty","isPrivate":false,"pushedAt":null,
        "defaultBranchRef":null}
    ]}},
    "reviews": {"nodes":[
      {"number":9,"title":"Update settings","url":"https://github.com/Acme/Shop_Web/pull/9","isDraft":false,"reviewDecision":"REVIEW_REQUIRED",
        "createdAt":"2026-11-29T10:00:00Z","updatedAt":"2026-11-29T11:00:00Z",
        "author":{"login":"alex"},"repository":{"nameWithOwner":"Acme/Shop_Web"},"commits":{"nodes":[]}}
    ]},
    "own": {"nodes":[
      {"number":1,"title":"Add badges","url":"https://github.com/sam/Cala/pull/1","isDraft":false,"reviewDecision":"CHANGES_REQUESTED",
        "createdAt":"2026-11-29T10:00:00Z","updatedAt":"2026-11-29T10:00:00Z","author":{"login":"sam"},
        "repository":{"nameWithOwner":"sam/Cala"},"commits":{"nodes":[{"commit":{"statusCheckRollup":{"state":"ERROR","contexts":{"nodes":[
          {"context":"build","state":"ERROR","createdAt":"2026-11-29T10:20:00Z","targetUrl":"https://example.com/build/1"}
        ]}}}}]}},
      {"number":2,"title":"Tweak the tray","url":"https://github.com/sam/Cala/pull/2","isDraft":true,"reviewDecision":"APPROVED",
        "createdAt":"2026-11-29T09:00:00Z","updatedAt":"2026-11-29T09:00:00Z","author":{"login":"sam"},
        "repository":{"nameWithOwner":"sam/Cala"},"commits":{"nodes":[{"commit":{"statusCheckRollup":{"state":"EXPECTED"}}}]}},
      {"number":3,"title":"Add a shortcut","url":"https://github.com/sam/Cala/pull/3","isDraft":false,"reviewDecision":"APPROVED",
        "createdAt":"2026-11-29T08:00:00Z","updatedAt":"2026-11-29T08:00:00Z","author":{"login":"sam"},
        "repository":{"nameWithOwner":"sam/Cala"},"commits":{"nodes":[{"commit":{"statusCheckRollup":{"state":"SUCCESS"}}}]}},
      {"number":4,"title":"Update docs","url":"https://github.com/sam/Cala/pull/4","isDraft":false,"reviewDecision":null,
        "createdAt":"2026-11-29T07:00:00Z","updatedAt":"2026-11-29T07:00:00Z","author":{"login":"sam"},
        "repository":{"nameWithOwner":"sam/Cala"},"commits":{"nodes":[{"commit":{"statusCheckRollup":null}}]}}
    ]}
  }
}
"""
let vercelJSON = """
{
  "deployments": [
    {"projectId":"prj_cala","name":"Cala Landing","url":"cala-pr-42.vercel.app","created":1796054400000,"state":"READY","target":null,
      "meta":{"githubCommitOrg":"Sam","githubCommitRepo":"CALA"}},
    {"projectId":"prj_cala","name":"Cala Landing","url":"cala-prod.vercel.app","created":1795968000000,"readyState":"ERROR","target":"production",
      "inspectorUrl":"https://vercel.com/sam/cala/cala-prod","meta":{"githubCommitOrg":"sam","githubCommitRepo":"Cala"}},
    {"projectId":"prj_shop","name":"shop-web","url":"shop-prod.vercel.app","created":1796140800000,"state":"READY","target":"production"},
    {"projectId":"prj_shop","name":"shop-web","url":"shop-preview.vercel.app","created":1796227200000,"state":"ERROR","target":"preview"}
  ]
}
"""
let orgJSON = """
[{"slug":"sam","links":{"regionUrl":"https://de.sentry.io/","organizationUrl":"https://sam.sentry.io"}},
 {"slug":"acme","links":{}}]
"""
let projectsJSON = """
[{"id":"1","slug":"cala-landing","name":"Cala landing"},{"id":"2","slug":"shop-web"},{"id":"3","slug":"without-issues"}]
"""
let issueJSON = """
[{"id":"101","shortId":"CALA-1","title":"Session error","status":"unresolved","priority":"high","issueCategory":"error",
  "firstSeen":"2026-12-03T00:00:00.000Z","lastSeen":"2026-12-03T16:00:00Z","count":"8","userCount":3,
  "permalink":"https://sam.sentry.io/issues/101/","project":{"id":"1","slug":"cala-landing"}},
 {"id":"102","shortId":"CALA-2","project":{"id":"1","slug":"cala-landing"}},
 {"id":"102","shortId":"CALA-2","project":{"id":"1","slug":"cala-landing"}},
 {"id":"103","shortId":"SHOP-1","project":{"id":2,"slug":"shop-web"}}]
"""
let now = ISO8601DateFormatter().date(from: "2026-12-04T00:00:00Z")!
let github = try ProjectsCore.github(Data(githubJSON.utf8))
let deployments = try ProjectsCore.vercel(Data(vercelJSON.utf8))
let orgs = try ProjectsCore.sentryPage(Data(orgJSON.utf8), as: ProjectsSentryOrganization.self)
let directory = try ProjectsCore.sentryPage(Data(projectsJSON.utf8), as: ProjectsCore.SentryProject.self)
let issues = try ProjectsCore.sentryPage(Data(issueJSON.utf8), as: ProjectsCore.SentryIssue.self)
let sentry = ProjectsCore.sentry(issues, projects: directory, org: orgs[0])

expect("GitHub reviews, PR checks, review chips and repositories",
       github.login == "sam" && github.reviews.map(\.author) == ["alex"] && github.reviews.map(\.number) == [9]
       && github.own.map(\.checks) == [.failure, .pending, .success, .none]
       && github.own.map(\.review) == [.changesRequested, .draft, .approved, nil]
       && github.repositories.map(\.checks) == [.failure, .pending, .failure, .none])

expect("Vercel state mapping and deployment links",
       deployments.map(\.state) == [.ready, .failed, .ready, .failed]
       && ["BUILDING", "QUEUED", "INITIALIZING", "CANCELED"].map(ProjectDeployState.init(vercel:))
          == [.building, .building, .building, .canceled]
       && deployments[1].siteURL?.absoluteString == "https://cala-prod.vercel.app"
       && deployments[1].inspectorURL?.host == "vercel.com")

let issueCounts = Dictionary(uniqueKeysWithValues: sentry.map { ($0.slug, $0.newIssues) })
expect("Sentry regions, distinct issue counts, zeroes and project URLs",
       orgs.map(\.regionHost) == ["de.sentry.io", "sentry.io"]
       && issueCounts == ["cala-landing": 2, "shop-web": 1, "without-issues": 0]
       && sentry.first { $0.slug == "cala-landing" }?.issuesURL?.absoluteString == "https://sam.sentry.io/issues/?project=1"
       && orgs[1].issuesURL(projectID: "2")?.host == "acme.sentry.io")

let merged = ProjectsCore.merge(github: github, deployments: deployments, sentry: sentry, now: now)
expect("Recent repos match Vercel by meta and normalized name, then match Sentry",
       merged.projects.map(\.id) == ["sam/cala", "acme/shop_web"]
       && merged.projects.map { $0.deployment?.name } == ["Cala Landing", "shop-web"]
       && merged.projects.map { $0.sentry?.slug } == ["cala-landing", "shop-web"]
       && merged.projects[1].repository.actionsURL?.path == "/Acme/Shop_Web/actions")

let previews = ProjectsCore.merge(github: github, deployments: deployments.filter { !$0.production }, sentry: [], now: now)
expect("Production takes precedence, with preview fallback and no preview alerts",
       merged.projects.map { $0.deployment?.state } == [.failed, .ready]
       && previews.projects.allSatisfy { $0.deployment?.production == false }
       && previews.deployFailures.isEmpty
       && merged.deployFailures.map(\.id) == ["prj_cala"])

expect("Attention counts each category once per item and localizes the tray title",
       merged.attentionCount == 5 && merged.tone == .critical
       && ProjectsCore.trayTitle(5).english == "Projects · 5 pending"
       && ProjectsCore.trayTitle(5).spanish == "Proyectos · 5 pendientes"
       && ProjectsCore.trayTitle(0, partial: true).spanish == "Proyectos · 0 pendientes · Lectura parcial")

let green = try ProjectsCore.github(Data(githubJSON.replacingOccurrences(of: "\"ERROR\"", with: "\"SUCCESS\"")
    .replacingOccurrences(of: "\"FAILURE\"", with: "\"SUCCESS\"").utf8))
let healthy = ProjectsCore.merge(github: green, deployments: deployments.filter { $0.state != .failed }, sentry: [], now: now)
let before = healthy.githubFailures + healthy.deployFailures
let after = merged.githubFailures + merged.deployFailures
expect("New failures alert once per PR, branch and production deploy after the first refresh",
       healthy.tone == .attention && healthy.attentionCount == 2 && before.isEmpty
       && ProjectsCore.newlyFailed(previous: nil, current: after).isEmpty
       && ProjectsCore.newlyFailed(previous: before, current: after + after).map(\.kind) == [.ci, .pullRequest, .deploy]
       && ProjectsCore.newlyFailed(previous: after, current: after).isEmpty
       && ProjectsCore.newlyFailed(previous: after, current: before).isEmpty
       && ProjectsCore.newlyFailed(previous: before, current: after).count == 3)

let relinkJSON = """
{"deployments":[
  {"projectId":"prj_relinked","name":"Cala","url":"old-production.vercel.app","created":1795968000000,
   "target":"production","state":"ERROR","meta":{"githubCommitOrg":"sam","githubCommitRepo":"Cala"}},
  {"projectId":"prj_relinked","name":"Cala","url":"new-preview.vercel.app","created":1796054400000,
   "target":"preview","state":"READY","meta":{"githubCommitOrg":"Acme","githubCommitRepo":"Shop_Web"}},
  {"projectId":"prj_relinked","name":"Cala","url":"unlinked.vercel.app","created":1796140800000,
   "target":"production","state":"ERROR"}
]}
"""
let relinked = try ProjectsCore.vercel(Data(relinkJSON.utf8))
let relinkedSnapshot = ProjectsCore.merge(github: github, deployments: relinked, sentry: [], now: now)
let relinkedByRepo = Dictionary(uniqueKeysWithValues: relinkedSnapshot.projects.map { ($0.id, $0) })
expect("Vercel relinks preserve explicit repo metadata and omit ambiguous deployments",
       relinkedByRepo["sam/cala"]?.deployment?.siteURL?.host == "old-production.vercel.app"
       && relinkedByRepo["acme/shop_web"]?.deployment?.siteURL?.host == "new-preview.vercel.app"
       && relinkedSnapshot.deployFailures.map(\.id) == ["prj_relinked"]
       && relinkedSnapshot.incidents.contains { $0.deploy?.siteURL?.host == "unlinked.vercel.app" && $0.repository == nil })

let secondCala = ProjectRepository(name: "cala", nameWithOwner: "other/cala", url: URL(string: "https://github.com/other/cala")!,
                                   pushedAt: github.repositories[0].pushedAt, branch: "main", checks: .none)
let sameNameRepos = ProjectsGitHub(login: github.login, reviews: [], own: [], repositories: [github.repositories[0], secondCala])
let ownerMatch = ProjectSentry(organization: "sam", slug: "cala", newIssues: 2, issuesURL: orgs[0].issuesURL(projectID: "1"))
let ambiguousMatch = ProjectSentry(organization: "unrelated", slug: "cala", newIssues: 1, issuesURL: nil)
let uniquelyAssigned = ProjectsCore.merge(github: sameNameRepos, deployments: [], sentry: [ownerMatch], now: now)
let ambiguous = ProjectsCore.merge(github: sameNameRepos, deployments: [], sentry: [ambiguousMatch], now: now)
expect("Sentry issues attach to the matching owner once and ambiguous slugs are omitted",
       uniquelyAssigned.projects.filter { $0.sentry != nil }.map(\.id) == ["sam/cala"]
       && ambiguous.projects.allSatisfy { $0.sentry == nil })

let personal = ProjectsScope(id: "personal", label: nil)
let denied = ProjectsScope(id: "team_denied", label: "denied-team")
let slow = ProjectsScope(id: "team_slow", label: "slow-team")
let recovered = ProjectsScopes<ProjectDeployment>(outcomes: [
    personal: .loaded([relinked[0]]), denied: .failed(.accessDenied), slow: .failed(.timeout)
])
let cached = [personal.id: [deployments[0]], denied.id: [deployments[2]],
              slow.id: [deployments[2]], "team_removed": [deployments[3]]]
let mergedScopes = recovered.merging(previous: cached)
let projectsAfterScopeFailure = ProjectsCore.merge(github: github, deployments: mergedScopes.values.flatMap { $0 },
                                                   sentry: [], now: now)
expect("A denied scope preserves fresh results and transient cache from other scopes",
       recovered.failures == [denied: .accessDenied, slow: .timeout]
       && Set(mergedScopes.keys) == [personal.id, slow.id]
       && mergedScopes[personal.id]?.map(\.state) == [.failed]
       && mergedScopes[slow.id]?.map(\.state) == [.ready]
       && projectsAfterScopeFailure.deployFailures.map(\.id) == ["prj_relinked"])

let orgAllowed = ProjectsScope(id: "sam", label: "sam")
let orgDenied = ProjectsScope(id: "acme", label: "acme")
let sentryScopes = ProjectsScopes<ProjectSentry>(outcomes: [orgAllowed: .loaded([ownerMatch]), orgDenied: .failed(.accessDenied)])
expect("Sentry keeps the authorized organization when another returns 403",
       sentryScopes.failures == [orgDenied: .accessDenied]
       && sentryScopes.merging(previous: [orgDenied.id: [ambiguousMatch]]).values.flatMap { $0 }.map(\.organization) == ["sam"])

typealias JSON = [String: Any]
let fixture = try JSONSerialization.jsonObject(with: Data(githubJSON.utf8)) as! JSON
let fixtureData = fixture["data"] as! JSON
let fixtureViewer = fixtureData["viewer"] as! JSON
let fixtureRepos = (fixtureViewer["repositories"] as! JSON)["nodes"] as! [JSON]
let sampleReview = ((fixtureData["reviews"] as! JSON)["nodes"] as! [JSON])[0]

func page(_ number: Int, login: String = "sam") throws -> Data {
    var viewer: JSON = ["login": login]
    if number <= 2 {
        let repos = number == 1 ? [fixtureRepos[0]] : [fixtureRepos[1], fixtureRepos[2]]
        viewer["repositories"] = ["nodes": repos, "pageInfo": ["hasNextPage": number == 1, "endCursor": "repos-\(number)"]]
    }
    var reviews: [JSON] = []
    var own: [JSON] = []
    for index in 1...(number == 6 ? 1 : 20) {
        var review = sampleReview
        review["number"] = (number - 1) * 20 + index
        if number == 6 { review["updatedAt"] = "2026-11-20T00:00:00Z" }
        reviews.append(review)
        own.append(review)
    }
    let payload: JSON = [
        "viewer": viewer,
        "reviews": ["nodes": reviews, "pageInfo": ["hasNextPage": number < 6, "endCursor": "reviews-\(number)"]],
        "own": ["nodes": own, "pageInfo": ["hasNextPage": true, "endCursor": "own-\(number)"]]
    ]
    return try JSONSerialization.data(withJSONObject: ["data": payload])
}

var requests = [[String]]()
let paginated = try ProjectsCore.paginatedGitHub(now: now) { arguments in
    requests.append(arguments)
    guard requests.count <= 6 else { throw ProjectsProblem.response }
    return try page(requests.count)
}
expect("GitHub paginates PR lists and retains inactive repositories",
       paginated.own.count == 100 && requests.count == 6
       && !paginated.moreReviews && paginated.moreOwn
       && requests[1].contains("reposAfter=repos-1") && requests[1].contains("reviewsAfter=reviews-1")
       && requests[1].contains("ownAfter=own-1") && requests[2].contains { $0.hasPrefix("query=") && !$0.contains("repositories(first:") }
       && Set(paginated.repositories.map(\.id)) == ["sam/cala", "acme/shop_web", "sam/old"])

var identityPages = 0
do {
    _ = try ProjectsCore.paginatedGitHub(now: now) { _ in
        identityPages += 1
        return try page(identityPages, login: identityPages == 1 ? "sam" : "other")
    }
    expect("GitHub rejects a change of identity mid-pagination", false)
} catch ProjectsProblem.response {
    expect("GitHub rejects a change of identity mid-pagination", identityPages == 2)
}

let unverifiedProductionJSON = """
{"deployments":[
  {"uid":"dpl_old","projectId":"prj_relinked","name":"Shop_Web","created":1795968000000,"target":"production","state":"ERROR"},
  {"uid":"dpl_new","projectId":"prj_relinked","name":"Shop_Web","created":1796054400000,"target":"preview","state":"READY",
   "meta":{"githubCommitOrg":"Acme","githubCommitRepo":"Shop_Web"}}
]}
"""
let unverifiedProduction = try ProjectsCore.vercel(Data(unverifiedProductionJSON.utf8))
let afterRelink = ProjectsCore.merge(github: github, deployments: unverifiedProduction, sentry: [], now: now)
let shopAfterRelink = afterRelink.projects.first { $0.id == "acme/shop_web" }
let unlinkedOnly = ProjectsCore.merge(github: github, deployments: [unverifiedProduction[0]], sentry: [], now: now)
expect("An unlinked production failure remains independent of the repo after a relink",
       afterRelink.incidents.first?.repository == nil && shopAfterRelink?.deployment?.deploymentID == "dpl_new"
       && unlinkedOnly.deployFailures.map(\.id) == ["prj_relinked"] && unlinkedOnly.projects.allSatisfy { $0.deployment == nil })

var inactiveNamesake = fixtureRepos[2]
inactiveNamesake["name"] = "shop-web"
inactiveNamesake["nameWithOwner"] = "other/shop-web"
let namesakePage: JSON = ["data": [
    "viewer": ["login": "sam", "repositories": ["nodes": [fixtureRepos[1], inactiveNamesake]]],
    "reviews": ["nodes": []], "own": ["nodes": []]
]]
let knownNamesake = try ProjectsCore.github(JSONSerialization.data(withJSONObject: namesakePage))
let shopByName = [deployments[2]]
let hiddenByNamesake = ProjectsCore.merge(github: knownNamesake, deployments: shopByName, sentry: [], now: now)
expect("Name matching respects inactive namesakes without showing them in recent repos",
       Set(knownNamesake.repositories.map(\.id)) == ["acme/shop_web", "other/shop-web"]
       && hiddenByNamesake.projects.map(\.id) == ["acme/shop_web"]
       && hiddenByNamesake.projects.allSatisfy { $0.deployment == nil })

let buildingJSON = """
{"deployments":[
  {"uid":"dpl_refresh","projectId":"prj_refresh","name":"Cala","created":1795968000000,"target":"production","state":"BUILDING",
   "meta":{"githubCommitOrg":"sam","githubCommitRepo":"Cala"}},
  {"uid":"dpl_forbidden","projectId":"prj_forbidden","name":"Private","created":1795968000001,"target":"production","state":"READY"},
  {"uid":"dpl_deleted","projectId":"prj_deleted","name":"Deleted","created":1795968000002,"target":"production","state":"READY"}
]}
"""
let laterJSON = """
{"deployments":[
  {"uid":"dpl_refresh","projectId":"prj_refresh","name":"Cala","created":1795968000000,"target":"production","state":"ERROR"}
]}
"""
let recentDeployments = try ProjectsCore.vercel(Data(buildingJSON.utf8))
let laterDeployments = try ProjectsCore.vercel(Data(laterJSON.utf8))
let observations = ProjectsCore.latestDeploymentObservations([recentDeployments[0]] + laterDeployments)
let updatedDeploymentSnapshot = ProjectsCore.merge(github: github, deployments: [recentDeployments[0]] + laterDeployments,
                                                  sentry: [], now: now)
expect("The later record for a deployment ID supplies the state and keeps that deployment's repo evidence",
       observations.count == 1 && observations.first?.state == .failed && observations.first?.repository == "sam/cala"
       && updatedDeploymentSnapshot.deployFailures.map(\.id) == ["prj_refresh"])

let team = ProjectsScope(id: "team_fixture", label: "fixture")
let teamDeployments = await ProjectsCore.vercelProjectDeployments(recent: recentDeployments, directory: []) { project, _ in
    switch project {
    case "prj_forbidden": throw ProjectsProblem.accessDenied
    case "prj_deleted": throw ProjectsProblem.notFound
    default: return laterDeployments
    }
}
let partiallyLoaded = ProjectsScopes(outcomes: [team: teamDeployments.outcome])
let authorizedDeployments = partiallyLoaded.merging(previous: [:])[team.id]
expect("A deleted or forbidden Vercel project leaves authorized project results in its team",
       partiallyLoaded.failures[ProjectsScope(id: "team_fixture/prj_forbidden", label: "fixture / prj_forbidden")] == .accessDenied
       && partiallyLoaded.failures[ProjectsScope(id: "team_fixture/prj_deleted", label: "fixture / prj_deleted")] == .notFound
       && authorizedDeployments?.compactMap(\.deploymentID) == ["dpl_refresh"]
       && authorizedDeployments?.first?.state == .failed)

let checkFailure = ProjectFailure(kind: .ci, id: "fixture/cala", label: "fixture")
func checkRead(_ checks: ProjectCheck, incomplete: Bool) -> ProjectsGitHub {
    ProjectsGitHub(login: "fixture", reviews: [], own: [],
                   repositories: [ProjectRepository(name: "cala", nameWithOwner: "fixture/cala",
                                                    url: URL(string: "https://github.com/fixture/cala")!,
                                                    pushedAt: Date(), branch: "main", checks: checks)],
                   checkDetailsIncomplete: incomplete)
}
func alertCounts(_ reads: [([ProjectFailure], ProjectsGitHub)]) -> [Int] {
    var baseline: [ProjectFailure]?
    return reads.map { current, github in
        defer { baseline = ProjectsCore.githubFailureBaseline(previous: baseline, current: current, github: github) }
        return ProjectsCore.newlyFailed(previous: baseline, current: current).count
    }
}
let checkAlerts = alertCounts([([checkFailure], checkRead(.failure, incomplete: false)), ([], checkRead(.failure, incomplete: true)),
                               ([checkFailure], checkRead(.failure, incomplete: false)), ([], checkRead(.success, incomplete: false)),
                               ([checkFailure], checkRead(.failure, incomplete: false))])
expect("GitHub: a repository that recovers during an incomplete read can alert again",
       alertCounts([([checkFailure], checkRead(.failure, incomplete: false)), ([], checkRead(.success, incomplete: true)),
                    ([checkFailure], checkRead(.failure, incomplete: true))]) == [0, 0, 1])
expect("GitHub: an incomplete read preserves the failure alert baseline", checkAlerts == [0, 0, 0, 0, 1])

let throttledProjects = Set((0..<10).map { String(format: "prj_%02d", $0) })
let retryAt = Date().addingTimeInterval(600)
let throttled = await ProjectsCore.vercelProjectDeployments(recent: [], directory: throttledProjects) { id, _ in
    if id >= "prj_08" { return [] }
    throw ProjectsProblem.rateLimited(retryAt)
}
if case .partial(_, let failures) = throttled.outcome {
    expect("Vercel: a throttled batch leaves later projects incomplete",
           throttled.completeProjects.isEmpty && Set(failures.keys) == throttledProjects
           && failures.values.allSatisfy { $0 == .rateLimited(retryAt) })
} else {
    expect("Vercel: a throttled scope reports partial data", false)
}
let defaultTeam = try VercelCore.account(Data(#"{"user":{"id":"fixture","defaultTeamId":"team_a"}}"#.utf8)).defaultTeamId
expect("Vercel: only a listed default team replaces the unscoped read",
       !ProjectsCore.includesPersonalVercelScope(defaultTeamID: defaultTeam, teamIDs: ["team_a"])
       && ProjectsCore.includesPersonalVercelScope(defaultTeamID: defaultTeam, teamIDs: ["team_b"])
       && ProjectsCore.includesPersonalVercelScope(defaultTeamID: nil, teamIDs: ["team_a"]))

let allowed = ProjectsScope(id: "team_other", label: "other")
let workingCala = recentDeployments[0]
let failedCala = observations[0]
let shopFailure = try ProjectsCore.vercel(Data("""
{"deployments":[{"uid":"dpl_failed_shop","projectId":"prj_shop","name":"shop-web","created":1796140800000,
  "target":"production","state":"ERROR","meta":{"githubCommitOrg":"Acme","githubCommitRepo":"Shop_Web"}}]}
""".utf8))[0]
func deployRefresh(_ first: ProjectsScopes<ProjectDeployment>.Outcome, _ second: [ProjectDeployment])
    -> ProjectsScopes<ProjectDeployment> {
    ProjectsScopes(outcomes: [team: first, allowed: .loaded(second)])
}
var alertHistory = ProjectsDeployAlertHistory()
let launchAlerts = alertHistory.update(deployRefresh(.loaded([workingCala]), shopByName), now: now)
let firstFailure = alertHistory.update(deployRefresh(.loaded([failedCala]), shopByName), now: now)
let deniedAlerts = alertHistory.update(deployRefresh(.failed(.accessDenied), [shopFailure]), now: now)
let restoredAlerts = alertHistory.update(deployRefresh(.loaded([failedCala]), [shopFailure]), now: now)
let missingProjectAlerts = alertHistory.update(deployRefresh(.partial([], ["prj_refresh": .accessDenied]), [shopFailure]),
                                              now: now)
let restoredProjectAlerts = alertHistory.update(deployRefresh(.loaded([failedCala]), [shopFailure]), now: now)
let clearedAlerts = alertHistory.update(deployRefresh(.loaded([workingCala]), [shopFailure]), now: now)
let newFailure = alertHistory.update(deployRefresh(.loaded([failedCala]), [shopFailure]), now: now)
expect("Vercel access recovery keeps scope alert history while observed recovery permits a new alert",
       launchAlerts.isEmpty && firstFailure.map(\.id) == ["prj_refresh"] && deniedAlerts.map(\.id) == ["prj_shop"]
       && restoredAlerts.isEmpty && missingProjectAlerts.isEmpty && restoredProjectAlerts.isEmpty
       && clearedAlerts.isEmpty && newFailure.map(\.id) == ["prj_refresh"])

func transientGitHub(verifiedLogin: String?) -> ProjectsGitHubRead {
    ProjectsCore.refreshGitHub(now: now) { arguments, _ in
        if arguments.first == "auth" { return (0, Data()) }
        if arguments.contains("query={ viewer { login } }"), let verifiedLogin {
            return (0, Data("""
            {"data":{"viewer":{"login":"\(verifiedLogin)"}}}
            """.utf8))
        }
        return (1, Data())
    }
}
let sameViewer = transientGitHub(verifiedLogin: "sam")
let changedViewer = transientGitHub(verifiedLogin: "other")
let unknownViewer = transientGitHub(verifiedLogin: nil)
expect("A transient GraphQL failure retains the prior view only for the independently verified viewer",
       sameViewer.status == .failed(.network) && sameViewer.retains(previousLogin: github.login)
       && !changedViewer.retains(previousLogin: github.login) && !unknownViewer.retains(previousLogin: github.login))

var legacyCommands: [[String]] = []
let legacyUser = ProjectsCore.refreshGitHub(now: now) { arguments, includeErrors in
    legacyCommands.append(arguments)
    if arguments.first == "auth", includeErrors, arguments.contains("--active") {
        return (1, Data("unknown flag: --active\n".utf8))
    }
    if arguments.contains("query={ viewer { login } }") {
        return (0, Data(#"{"data":{"viewer":{"login":"sam"}}}"#.utf8))
    }
    return (0, Data(githubJSON.utf8))
}
let legacySignedOut = ProjectsCore.refreshGitHub(now: now) { arguments, _ in
    arguments.first == "auth" ? (1, Data("unknown flag: --active".utf8)) : (4, Data())
}
expect("Older GitHub CLI versions verify viewer and still load the repositories",
       legacyCommands.count == 3 && legacyCommands[1].contains("query={ viewer { login } }")
       && legacyUser.status == .connected("sam") && legacyUser.data?.own.count == 4 && legacySignedOut.status == .signedOut)

var settingsCommands: [[String]] = []
let settingsGitHub = ProjectsCore.gitHubConnection { arguments, _ in
    settingsCommands.append(arguments)
    return arguments.first == "auth" ? (0, Data()) : (0, Data(#"{"data":{"viewer":{"login":"sam"}}}"#.utf8))
}
func gitHubStatusError(_ message: String) -> ProjectsGitHubStatus {
    ProjectsCore.gitHubConnection { _, _ in (1, Data(message.utf8)) }
}
let settingsSignedOut = gitHubStatusError("You are not logged into any accounts on github.com")
expect("GitHub integration checks sign-in and viewer without loading projects",
       settingsGitHub == .connected("sam") && settingsSignedOut == .signedOut
       && settingsCommands.count == 2 && settingsCommands[1].contains("query={ viewer { login } }"))

let genericAuthError = "The token in keyring is invalid."
expect("GitHub connection distinguishes rejected credentials, network errors and timeouts",
       gitHubStatusError(genericAuthError + "\n- Error: HTTP 401: Bad credentials") == .signedOut
       && gitHubStatusError(genericAuthError + "\n- Error: dial tcp: lookup api.github.com: no such host") == .failed(.network)
       && gitHubStatusError(genericAuthError + "\n- Error: HTTP 503: Service Unavailable") == .failed(.network)
       && gitHubStatusError("Timeout trying to log in to github.com") == .failed(.timeout)
       && gitHubStatusError("") == .failed(.network))
let legacyRejected = ProjectsCore.gitHubConnection { arguments, _ in
    (1, Data((arguments.first == "auth" ? genericAuthError : "gh: Bad credentials (HTTP 401)").utf8))
}
let legacyOffline = ProjectsCore.gitHubConnection { arguments, _ in
    (1, Data((arguments.first == "auth" ? genericAuthError : "dial tcp: connection refused").utf8))
}
expect("GitHub CLI legacy generic failures verify the credential before marking it rejected",
       legacyRejected == .signedOut && legacyOffline == .failed(.network))

let day: TimeInterval = 86_400

func pr(_ number: Int, days: Double, checks: ProjectCheck = .none, review: ProjectReview? = nil,
        mergeable: String? = nil, state: String? = nil, queued: Bool = false,
        details: [ProjectCheckDetail] = []) -> ProjectPullRequest {
    ProjectPullRequest(repository: "sam/Cala", number: number, title: "PR \(number)", author: "alex",
                       url: URL(string: "https://github.com/sam/Cala/pull/\(number)")!,
                       createdAt: now.addingTimeInterval(-6 * 365 * day), updatedAt: now.addingTimeInterval(-days * day),
                       checks: checks, review: review, head: "current", branch: "feature",
                       mergeable: mergeable, mergeState: state, inMergeQueue: queued, checkDetails: details)
}

func activity(reviews: [ProjectPullRequest] = [], own: [ProjectPullRequest] = [],
              repos: [ProjectRepository] = [], deploys: [ProjectDeployment] = [], sentry: [ProjectSentry] = [],
              snoozes: [String: Date] = [:], pinned: Set<String> = [], at date: Date = now,
              githubReadAt: Date = now) -> ProjectsSnapshot {
    ProjectsCore.merge(github: ProjectsGitHub(login: "sam", reviews: reviews, own: own, repositories: repos),
                       deployments: deploys, sentry: sentry, now: date, pinned: pinned, snoozes: snoozes, githubReadAt: githubReadAt)
}

let oldest = pr(501, days: 14)
let newest = pr(502, days: 0)
let outOfWindow = pr(503, days: 14 + 1 / day)
let ancient = pr(504, days: 6 * 365)
let draftReview = pr(505, days: 2, review: .draft)
let reviewFeed = activity(reviews: [newest, oldest, draftReview, ancient, outOfWindow, oldest])
expect("Only recent direct non-draft reviews appear, inclusive at 14 days and oldest first",
       reviewFeed.reviews.map(\.number) == [501, 502] && reviewFeed.attentionCount == 2
       && reviewFeed.groups == [.reviews] && reviewFeed.tone == .neutral)
expect("The GitHub review query is direct, recent and ordered, and old reviews have a separate search",
       ProjectsCore.githubQuery.contains("user-review-requested:@me draft:false")
       && ProjectsCore.githubQuery.contains("sort:updated-desc")
       && ProjectsCore.olderReviewsURL(now: now)?.query?.contains("updated:%3C") == true)

let confirmed = pr(510, days: 30, checks: .success, review: .approved, mergeable: "MERGEABLE", state: "CLEAN")
let confirmedNoChecks = pr(511, days: 1, mergeable: "MERGEABLE", state: "CLEAN")
let unknown = pr(512, days: 0, checks: .success, review: .approved, mergeable: "UNKNOWN", state: "UNKNOWN")
let pending = pr(513, days: 1, checks: .pending, review: .approved, mergeable: "MERGEABLE", state: "CLEAN")
let queued = pr(514, days: 2, mergeable: "MERGEABLE", state: "CLEAN", queued: true)
let draft = pr(515, days: 0, checks: .success, review: .draft, mergeable: "MERGEABLE", state: "CLEAN")
let requested = pr(516, days: 30, checks: .success, review: .changesRequested, mergeable: "MERGEABLE", state: "CLEAN")
let conflict = pr(517, days: 1, mergeable: "CONFLICTING", state: "DIRTY")
let oldConflict = pr(518, days: 30 + 1 / day, mergeable: "CONFLICTING", state: "DIRTY")
let requiresReview = pr(519, days: 3, checks: .success, review: .required, mergeable: "MERGEABLE", state: "CLEAN")
let ownFeed = activity(own: [requested, confirmed, unknown, pending, queued, confirmedNoChecks, draft, conflict, oldConflict, requiresReview])
expect("Ready requires a clean mergeable current head, with no pending checks, review, draft or queue",
       confirmed.ready && confirmedNoChecks.ready && !unknown.ready && !pending.ready && !queued.ready
       && !draft.ready && !requested.ready && !conflict.ready && !requiresReview.ready
       && ownFeed.attentionCount == 4 && ownFeed.tone == .attention)
expect("Activity orders groups, blocked PRs, ready PRs, waiting PRs and drafts",
       ownFeed.groups == [.attention, .own]
       && ownFeed.incidents.compactMap { $0.pr?.number } == [517, 516]
       && ownFeed.own.map(\.number) == [511, 510, 512, 513, 514, 519, 515]
       && merged.incidents.map(\.kind) == [.deploy, .sentry, .ci, .pullRequest]
       && merged.groups == [.attention, .reviews, .own])
expect("Empty groups stay hidden, and green requires fresh sources and verified successful checks",
       activity().groups.isEmpty && !activity().allGreen(sourcesCurrent: true)
       && activity(repos: [green.repositories[0]]).allGreen(sourcesCurrent: true)
       && !activity(repos: [green.repositories[0]]).allGreen(sourcesCurrent: false)
       && !activity(repos: [green.repositories[0], github.repositories[1]]).allGreen(sourcesCurrent: true))

let dedupPRs = activity(reviews: [confirmedNoChecks, confirmedNoChecks, conflict], own: [confirmedNoChecks, conflict, conflict])
expect("PR identity counts once across groups and repeated source records",
       dedupPRs.attentionCount == 2 && dedupPRs.groups == [.attention, .reviews]
       && dedupPRs.reviews.map(\.number) == [511] && dedupPRs.incidents.compactMap { $0.pr?.number } == [517])

var calendar = Calendar(identifier: .gregorian)
calendar.timeZone = TimeZone(identifier: "America/New_York")!
let beforeDST = ISO8601DateFormatter().date(from: "2026-03-07T18:00:00Z")!
let localDeadline = ISO8601DateFormatter().date(from: "2026-03-08T13:00:00Z")!
let snoozes = ProjectsCore.snoozing(oldest.id, in: ["expired": beforeDST], now: beforeDST, calendar: calendar)
let persistedSnoozes = try JSONDecoder().decode([String: Date].self, from: JSONEncoder().encode(snoozes))
let recentlyUpdated = pr(501, days: 1)
let normalSnoozes = ProjectsCore.snoozing(recentlyUpdated.id, in: [:], now: now, calendar: calendar)
let snoozed = activity(reviews: [recentlyUpdated], snoozes: normalSnoozes)
let undone = activity(reviews: [recentlyUpdated], snoozes: ProjectsCore.undoSnooze(recentlyUpdated.id, in: normalSnoozes))
let elapsed = activity(reviews: [recentlyUpdated], snoozes: normalSnoozes, at: normalSnoozes[recentlyUpdated.id]!)
expect("Snoozing persists to tomorrow at 09:00 local time across DST and expires or can be undone",
       persistedSnoozes == [oldest.id: localDeadline] && snoozed.groups.isEmpty && snoozed.attentionCount == 0
       && snoozed.snoozed.map(\.id) == [recentlyUpdated.id] && !snoozed.allGreen(sourcesCurrent: true)
       && undone.reviews.map(\.id) == [recentlyUpdated.id] && elapsed.reviews.map(\.id) == [recentlyUpdated.id])

func deploy(_ id: String, project: String = "prj_fixture", days: Double, state: ProjectDeployState,
            production: Bool = true, head: String = "current", finish: Date? = nil) -> ProjectDeployment {
    ProjectDeployment(deploymentID: id, projectID: project, apiProjectID: project, name: "Cala",
                      repository: "sam/cala", createdAt: now.addingTimeInterval(-days * day),
                      production: production, state: state, siteURL: URL(string: "https://\(id).vercel.app"),
                      inspectorURL: URL(string: "https://vercel.com/sam/cala/\(id)"),
                      head: head, finishedAt: finish, observedAt: now)
}

let failed = deploy("dpl_failed", days: 8, state: .failed, finish: now.addingTimeInterval(-7 * day))
let retry = deploy("dpl_retry", days: 1, state: .building)
let deployed = deploy("dpl_recovered", days: 1, state: .ready)
let vercelCheck = ProjectCheckDetail(name: "Vercel", failed: true, date: now.addingTimeInterval(-7 * day),
                                     url: failed.inspectorURL, runURL: nil, deploymentID: failed.deploymentID)
let independent = ProjectCheckDetail(name: "Unit tests", failed: true, date: now.addingTimeInterval(-7 * day),
                                     url: URL(string: "https://github.com/sam/Cala/actions/runs/123/job/456"),
                                     runURL: URL(string: "https://github.com/sam/Cala/actions/runs/123"), deploymentID: nil)
var idleRepo = github.repositories[2]
idleRepo = ProjectRepository(name: "Cala", nameWithOwner: "sam/Cala", url: github.repositories[0].url,
                             pushedAt: idleRepo.pushedAt, branch: "main", checks: .failure, head: "current",
                             checkDetails: [vercelCheck, independent])
let checkPR = pr(520, days: 1, checks: .failure, details: [vercelCheck, independent])
let operational = activity(own: [checkPR], repos: [idleRepo], deploys: [failed, retry])
expect("Exact jobs and deploys coalesce across sources, while unrelated failures stay visible even on idle repos",
       operational.attentionCount == 2 && operational.incidents.map(\.kind) == [.deploy, .ci]
       && operational.incidents[0].retrying && operational.incidents[0].failedChecks.map(\.name) == ["Vercel"]
       && operational.incidents[1].failedChecks.first?.url?.path.hasSuffix("/job/456") == true
       && operational.projects.isEmpty && operational.own.isEmpty
       && operational.githubFailures.count == 2 && operational.deployFailures.count == 1)
expect("The 7-day failure cutoff is inclusive, uses completion, and a successful production attempt clears the older failure",
       activity(repos: [idleRepo], deploys: [failed], at: now.addingTimeInterval(1)).incidents.isEmpty
       && activity(deploys: [failed, deployed]).incidents.isEmpty
       && activity(deploys: [failed]).incidents.map(\.date) == [now.addingTimeInterval(-7 * day)])
expect("Repos respect the inclusive push cutoff and keep inactive pins",
       activity(repos: [ProjectRepository(name: "Cala", nameWithOwner: "sam/Cala", url: idleRepo.url,
                                          pushedAt: now.addingTimeInterval(-30 * day), branch: "main", checks: .none)]).projects.count == 1
       && activity(repos: [github.repositories[2]]).projects.isEmpty
       && activity(repos: [github.repositories[2], github.repositories[1]], pinned: ["sam/old"]).projects.map(\.id) == ["sam/old", "acme/shop_web"])
expect("Sentry surfaces the exact high-priority unresolved production issue and expires it at 24 hours",
       activity(sentry: sentry).incidents.map(\.kind) == [.sentry]
       && sentry.first { $0.slug == "cala-landing" }.flatMap { group in group.issues.first { $0.id == "101" }?.url(in: group) }?.path == "/issues/101"
       && activity(sentry: sentry, at: now.addingTimeInterval(1)).incidents.isEmpty)
expect("Preview requires READY on the current commit and repo, independent of production attempts",
       activity(own: [confirmedNoChecks], deploys: [
        deploy("wrong-sha", days: 0, state: .ready, production: false, head: "old"),
        deploy("building", days: 0, state: .building, production: false),
        deploy("preview", days: 2, state: .ready, production: false), failed, deployed
       ]).previews[confirmedNoChecks.id]?.host == "preview.vercel.app")
expect("Freshness lasts exactly ten minutes",
       ProjectsCore.recent(now.addingTimeInterval(-600), within: ProjectsCore.freshnessWindow, now: now)
       && !ProjectsCore.recent(now.addingTimeInterval(-601), within: ProjectsCore.freshnessWindow, now: now))

var cache = ProjectsSnapshotCache()
let unpublished = cache.revision
cache.invalidate()
let currentRevision = cache.revision
let cacheFeed = activity(own: [confirmedNoChecks])
let publishedCache = cache.publish(cacheFeed, revision: currentRevision)
let rejectedOldCache = !cache.publish(ProjectsSnapshot(), revision: unpublished)
let staleBoundary = now.addingTimeInterval(600)
expect("#1 One published snapshot serves repeated reads until an expiry or a new input revision",
       publishedCache && rejectedOldCache && (0..<400).allSatisfy { _ in
           !cache.needsUpdate(at: staleBoundary) && cache.snapshot.attentionCount == 1
       } && cache.needsUpdate(at: staleBoundary.addingTimeInterval(1)))
cache.invalidate()
expect("#1 New reads invalidate the shared snapshot without replacing it before publication",
       cache.needsUpdate(at: now) && cache.snapshot.attentionCount == 1)

let lastReady = activity(own: [confirmedNoChecks], at: staleBoundary)
let staleReady = activity(own: [confirmedNoChecks], at: staleBoundary.addingTimeInterval(1))
expect("#2 Badge and count share the same ready IDs and expire together at ten minutes",
       lastReady.readyIDs == [confirmedNoChecks.id] && lastReady.attentionCount == 1
       && staleReady.readyIDs.isEmpty && staleReady.attentionCount == 0 && staleReady.own.map(\.id) == [confirmedNoChecks.id])

var unlinked = failed
unlinked.repository = nil
let inspectorOnly = ProjectCheckDetail(name: "Vercel", failed: true, date: vercelCheck.date, url: failed.inspectorURL,
                                       runURL: nil, deploymentID: nil)
let idOnly = ProjectCheckDetail(name: "Vercel", failed: true, date: vercelCheck.date, url: nil,
                                runURL: nil, deploymentID: failed.deploymentID)
expect("#3 A unique inspector or deployment ID coalesces CI with a deploy even without repository metadata",
       [inspectorOnly, idOnly].allSatisfy { check in
           let feed = activity(own: [pr(521, days: 1, checks: .failure, details: [check])], deploys: [unlinked])
           return feed.attentionCount == 1 && feed.incidents.first?.kind == .deploy && feed.incidents.first?.failedChecks.count == 1
       })

let timedOutProject = await ProjectsCore.vercelProjectDeployments(recent: [failed], directory: [failed.projectID]) { _, _ in
    throw ProjectsProblem.timeout
}
let timedOutDeploys = ProjectsScopes(outcomes: [team: timedOutProject.outcome])
expect("#4 The general list survives a project timeout and the project stays marked partial",
       timedOutDeploys.failures.values.first == .timeout
       && activity(deploys: timedOutDeploys.merging(previous: [:])[team.id] ?? []).attentionCount == 1
       && timedOutProject.completeProjects.isEmpty)

var unsafeCheckRepo = fixtureRepos[0]
unsafeCheckRepo["defaultBranchRef"] = ["name": "main", "target": [
    "oid": "head-main", "statusCheckRollup": ["state": "FAILURE", "contexts": ["nodes": [
        ["context": "external", "state": "ERROR", "targetUrl": "https://ci.example/job?%74oken=fixture"],
        ["name": "Actions", "conclusion": "FAILURE",
         "detailsUrl": "https://github.com/sam/Cala/actions/runs/123/job/456?token=fixture",
         "permalink": "https://github.com/sam/Cala/actions/runs/123/job/456?check_suite_focus=true"]
    ]]]
]]
let unsafePayload: JSON = ["data": ["viewer": ["login": "sam", "repositories": ["nodes": [unsafeCheckRepo]]]]]
let safeChecks = try ProjectsCore.github(JSONSerialization.data(withJSONObject: unsafePayload)).repositories[0].checkDetails
expect("#5 Reject credential-bearing query strings and favor a canonical Actions job permalink",
       safeChecks[0].url == nil && safeChecks[1].url?.absoluteString == "https://github.com/sam/Cala/actions/runs/123/job/456"
       && ProjectsCore.webURL("https://ci.example/job?X-Amz-Signature=fixture") == nil
       && ProjectsCore.webURL("https://ci.example/job?page=2") != nil)

var skippedRepo = fixtureRepos[0]
skippedRepo["defaultBranchRef"] = ["name": "main", "target": [
    "oid": "head-main", "statusCheckRollup": ["state": "SUCCESS", "contexts": ["nodes": [
        ["name": "skipped", "conclusion": "SKIPPED", "completedAt": "2026-11-29T09:30:00Z"]
    ]]]
]]
let skippedPayload: JSON = ["data": ["viewer": ["login": "sam", "repositories": ["nodes": [skippedRepo]]]]]
let skipped = try ProjectsCore.github(JSONSerialization.data(withJSONObject: skippedPayload)).repositories[0]
expect("#6 Green requires a genuinely successful check and no production build in progress",
       skipped.checks == .success && !activity(repos: [skipped]).allGreen(sourcesCurrent: true)
       && !activity(repos: [green.repositories[0]], deploys: [retry]).allGreen(sourcesCurrent: true)
       && activity(repos: [green.repositories[0]]).allGreen(sourcesCurrent: true))

expect("#7 A first read in progress and a failed or stale read use distinct empty states",
       activity().emptyState(sources: [.current, .disconnected, .loading]) == .loading
       && activity().emptyState(sources: [.partial, .disconnected, .loading]) == .incomplete
       && activity().emptyState(sources: [.stale, .current, .disconnected]) == .incomplete
       && activity().emptyState(sources: [.current, .disconnected]) == .quiet)

let fiveMinutes: TimeInterval = 300
let boundaryDeploy = deploy("dpl_near_boundary", days: 7 + fiveMinutes / day, state: .failed,
                            finish: now.addingTimeInterval(-7 * day + fiveMinutes))
var noFinish = boundaryDeploy
noFinish.finishedAt = nil
var knownDeploymentTimes = ProjectsDeploymentTimes()
_ = knownDeploymentTimes.reconcile(ProjectsScopes(outcomes: [team: .loaded([boundaryDeploy])]), now: now)
let preservedFinish = knownDeploymentTimes.reconcile(ProjectsScopes(outcomes: [team: .loaded([noFinish])]), now: now)
    .merging(previous: [:])[team.id] ?? []
expect("#8 A failed detail read keeps the same deployment's known completion or flags uncertainty",
       activity(deploys: preservedFinish).incidents.first?.date == boundaryDeploy.finishedAt
       && !activity(deploys: preservedFinish).uncertainProductionTiming
       && activity(deploys: [noFinish]).uncertainProductionTiming
       && activity(deploys: [noFinish]).emptyState(sources: [.current]) == .incomplete)

let qaJSON = """
{"deployments":[{"uid":"dpl_qa","projectId":"prj_fixture","name":"Cala","url":"qa.vercel.app",
"created":\(now.timeIntervalSince1970 * 1000),"target":null,"state":"READY","customEnvironment":{"slug":"qa","id":"env_qa"},
"meta":{"githubCommitOrg":"sam","githubCommitRepo":"Cala","githubCommitSha":"current"}}]}
"""
var qa = try ProjectsCore.vercel(Data(qaJSON.utf8))[0]
qa.observedAt = now
expect("#9 A custom Vercel environment cannot become a preview even with matching SHA and null target",
       !qa.preview && activity(own: [confirmedNoChecks], deploys: [qa]).previews.isEmpty)

let readyPreview = deploy("dpl_preview", days: 1, state: .ready, production: false)
let mixedPreviewRead = ProjectsScopes(outcomes: [team: .partial([readyPreview], ["different-project": .accessDenied])])
let mixedPreviewDeploys = mixedPreviewRead.merging(previous: [:])[team.id] ?? []
let stalePreview = activity(own: [confirmedNoChecks], deploys: mixedPreviewDeploys, at: now.addingTimeInterval(601),
                            githubReadAt: now.addingTimeInterval(600))
expect("#10 An unrelated denial cannot hide a fresh matching preview, and a stale observation cannot authorize it",
       activity(own: [confirmedNoChecks], deploys: mixedPreviewDeploys).previews[confirmedNoChecks.id] == readyPreview.siteURL
       && stalePreview.previews.isEmpty)

var redReview = sampleReview
redReview["headRefOid"] = "head-review"
redReview["commits"] = ["nodes": [["commit": ["oid": "head-review", "statusCheckRollup": [
    "id": "review-rollup", "state": "FAILURE", "contexts": [
        "pageInfo": ["hasNextPage": true, "endCursor": "next-check"],
        "nodes": [["name": "First failure", "conclusion": "FAILURE", "url": "https://github.com/sam/Cala/actions/runs/123/job/456"]]
    ]
]]]]]
let redReviewPayload: JSON = ["data": ["viewer": ["login": "sam"], "reviews": ["nodes": [redReview]]]]
let redPR = try ProjectsCore.github(JSONSerialization.data(withJSONObject: redReviewPayload)).reviews[0]
let checkPageJSON = """
{"data":{"node":{"id":"review-rollup","state":"FAILURE","commit":{"oid":"head-review"},
"contexts":{"nodes":[{"name":"Another failure","conclusion":"FAILURE","permalink":"https://github.com/sam/Cala/actions/runs/123/job/789"}]}}}}
"""
var checkCalls = 0
let reviewDetails = try ProjectsCore.moreChecks(redPR.checkPage!) { arguments in
    checkCalls += 1
    expect("#11 Review expansion requests the missing contexts for its current rollup",
           arguments.contains("id=review-rollup") && arguments.contains("after=next-check"))
    return Data(checkPageJSON.utf8)
}
expect("#11 Review details include the visible and lazily loaded failed jobs, and reject a changed commit",
       checkCalls == 1 && (redPR.failedChecks + reviewDetails).map { $0.url?.lastPathComponent } == ["456", "789"]
       && (try? ProjectsCore.moreChecks(redPR.checkPage!) { _ in
           Data(checkPageJSON.replacingOccurrences(of: "head-review", with: "other-head").utf8)
       }) == nil)

var independentHistory = ProjectsDeployAlertHistory()
let observedHealthy = ProjectsScopes(outcomes: [team: ProjectsScopes<ProjectDeployment>.Outcome.loaded([])],
                                    completeProjects: [team.id: [failed.projectID]])
let firstVercelRead = independentHistory.update(observedHealthy, now: now)
let failingVercelRead = independentHistory.update(ProjectsScopes(outcomes: [team: .loaded([unlinked])]), now: now)
expect("#12 A Vercel project with no GitHub connection can alert after its own successful baseline",
       firstVercelRead.isEmpty && failingVercelRead.map(\.id) == [failed.projectID]
       && ProjectsCore.merge(github: nil, deployments: [unlinked], sentry: [], now: now).deployFailures == failingVercelRead)

var partialHistory = ProjectsDeployAlertHistory()
let firstPartial = partialHistory.update(ProjectsScopes(outcomes: [team: .partial([unlinked], [failed.projectID: .timeout])]), now: now)
let firstSuccessful = partialHistory.update(ProjectsScopes(outcomes: [team: .loaded([unlinked])]), now: now)
let recoveredHealthy = partialHistory.update(observedHealthy, now: now)
let observedTransition = partialHistory.update(ProjectsScopes(outcomes: [team: .loaded([unlinked])]), now: now)
expect("#13 A partial first read cannot fabricate a transition when the project first becomes readable",
       firstPartial.isEmpty && firstSuccessful.isEmpty && recoveredHealthy.isEmpty
       && observedTransition.map(\.id) == [failed.projectID])

let nearReviewCutoff = pr(525, days: 14 - 1 / day)
let activeDeferral = ProjectsCore.snoozing(nearReviewCutoff.id, in: [:], now: now, calendar: calendar)
let afterReviewCutoff = now.addingTimeInterval(2)
let pastCutoff = activity(snoozes: activeDeferral, at: afterReviewCutoff)
expect("#14 An active deferral stays undoable after a review ages out and drops off the fetch",
       pastCutoff.reviews.isEmpty && pastCutoff.snoozed.map(\.id) == [nearReviewCutoff.id]
       && activity(snoozes: ProjectsCore.undoSnooze(nearReviewCutoff.id, in: activeDeferral), at: afterReviewCutoff).snoozed.isEmpty)

expect("#15 Clone paths match unique GitHub origins by owner and repo, and reject ambiguous remotes",
       ProjectsCore.uniqueClones([
        "/Projects/different-name": ["git@github.com:Sam/Cala.git"],
        "/Projects/duplicate-a": ["https://github.com/other/Cala.git"],
        "/Projects/duplicate-b": ["ssh://git@github.com/other/cala.git"],
        "/Projects/elsewhere": ["https://example.com/sam/cala.git"],
        "/Projects/ambiguous": ["https://github.com/sam/other.git", "https://github.com/sam/cala.git"]
       ]) == ["sam/cala": "/Projects/different-name"]
       && ProjectsCore.githubOrigin("https://fixture@github.com/sam/cala.git") == nil)

expect("#16 101 recent reviews include the oldest one in Activity and expose the recent search if capped",
       paginated.reviews.count == 101 && activity(reviews: paginated.reviews).reviews.first?.number == 101
       && requests[5].contains("reviewsAfter=reviews-5")
       && ProjectsCore.reviewsURL(now: now, older: false)?.query?.contains("updated:%3E%3D") == true)

let performanceJSON = issueJSON.replacingOccurrences(of: "\"issueCategory\":\"error\"", with: "\"issueCategory\":\"performance\"")
let performanceIssues = try ProjectsCore.sentryPage(Data(performanceJSON.utf8), as: ProjectsCore.SentryIssue.self)
expect("#17 Sentry counts high-priority production errors and excludes performance issues",
       activity(sentry: sentry).attentionCount == 1
       && activity(sentry: ProjectsCore.sentry(performanceIssues, projects: directory, org: orgs[0])).attentionCount == 0)

let readyFixtureOwn = ((fixtureData["own"] as! JSON)["nodes"] as! [JSON])[2]
var firstPageReady = readyFixtureOwn
firstPageReady["headRefOid"] = "head"
firstPageReady["mergeable"] = "MERGEABLE"
firstPageReady["mergeStateStatus"] = "CLEAN"
firstPageReady["commits"] = ["nodes": [["commit": ["oid": "head", "statusCheckRollup": ["state": "SUCCESS"]]]]]
let firstPageReadyJSON: JSON = ["data": [
    "viewer": ["login": "sam", "repositories": ["nodes": []]],
    "reviews": ["nodes": [], "pageInfo": ["hasNextPage": true, "endCursor": "later"]],
    "own": ["nodes": [firstPageReady]]
]]
let firstPageReadyData = try JSONSerialization.data(withJSONObject: firstPageReadyJSON)
let laterPageReadyData = Data(#"{"data":{"viewer":{"login":"sam"},"reviews":{"nodes":[]}}}"#.utf8)
let startOfRead = now
let endOfRead = now.addingTimeInterval(120)
let delayedGitHub = ProjectsCore.refreshGitHub(now: startOfRead) { arguments, _ in
    if arguments.first == "auth" { return (0, Data()) }
    return (0, arguments.contains("reviewsAfter=later") ? laterPageReadyData : firstPageReadyData)
}
let elevenMinutes = now.addingTimeInterval(660)
let delayedFeed = ProjectsCore.merge(github: delayedGitHub.data, deployments: [], sentry: [],
                                     now: elevenMinutes, githubReadAt: delayedGitHub.startedAt)
expect("R2 #2 Even a multi-page GitHub read expires from its start, including the first page's ready count and badge",
       delayedGitHub.startedAt == startOfRead && delayedGitHub.data?.own.first?.ready == true
       && ProjectsCore.recent(endOfRead, within: 600, now: elevenMinutes)
       && delayedFeed.readyIDs.isEmpty && delayedFeed.attentionCount == 0)

let privateLinksJSON = String(decoding: try JSONSerialization.data(withJSONObject: unsafePayload), as: UTF8.self)
    .replacingOccurrences(of: "%74oken=fixture", with: "session_id=fixture")
    .replacingOccurrences(of: "check_suite_focus=true", with: "session_id=fixture")
let privateLinks = try ProjectsCore.github(Data(privateLinksJSON.utf8))
expect("R2 #5 CI rejects unknown query strings and strips a query from a canonical Actions job",
       privateLinks.repositories[0].checkDetails[0].url == nil
       && privateLinks.repositories[0].checkDetails[1].url?.absoluteString == "https://github.com/sam/Cala/actions/runs/123/job/456")

let skippedSecondRepo = ProjectRepository(name: "Other", nameWithOwner: "sam/Other", url: skipped.url,
                                          pushedAt: now, branch: "main", checks: skipped.checks, checkDetails: skipped.checkDetails)
let newerCanceled = deploy("dpl_new_cancel", days: 0, state: .canceled)
let productionCanceledEarlier = activity(repos: [green.repositories[0]], deploys: [retry, newerCanceled])
expect("R2 #6 Every monitored repo needs a success and a canceled attempt cannot hide an ongoing production build",
       !activity(repos: [green.repositories[0], skippedSecondRepo]).allGreen(sourcesCurrent: true)
       && productionCanceledEarlier.productionBuilding && !productionCanceledEarlier.allGreen(sourcesCurrent: true))

let briefGap = now.addingTimeInterval(30)
let reappearedAt = now.addingTimeInterval(60)
_ = knownDeploymentTimes.reconcile(ProjectsScopes(outcomes: [team: .partial([], [boundaryDeploy.projectID: .timeout])]), now: briefGap)
_ = knownDeploymentTimes.reconcile(ProjectsScopes(outcomes: [:]), now: briefGap)
let reappeared = knownDeploymentTimes.reconcile(ProjectsScopes(outcomes: [team: .partial([noFinish], [boundaryDeploy.projectID: .timeout])]),
                                                now: reappearedAt).merging(previous: [:])[team.id] ?? []
let cachedDatesFeed = activity(deploys: reappeared, at: reappearedAt)
let outsideRetention = now.addingTimeInterval(2 * day)
let expiredTiming = knownDeploymentTimes.reconcile(ProjectsScopes(outcomes: [team: .loaded([noFinish])]), now: outsideRetention)
    .merging(previous: [:])[team.id] ?? []
expect("R2 #8 Confirmed completion survives a missing partial row and expires with the timing window",
       cachedDatesFeed.incidents.count == 1 && cachedDatesFeed.incidents.first?.date == boundaryDeploy.finishedAt
       && expiredTiming.first?.finishedAt == nil)

var recentListHistory = ProjectsDeployAlertHistory()
let beforeListFailure = deploy("dpl_list_ready", days: 3, state: .ready)
let listFailure = deploy("dpl_list_failure", days: 2, state: .failed)
let recoveredList = deploy("dpl_list_recovered", days: 1, state: .ready)
let baselineFromScopedRead = recentListHistory.update(ProjectsScopes(outcomes: [team: .loaded([beforeListFailure])]), now: now)
let listTimeout = ProjectsScopes(outcomes: [team: .partial([listFailure], [listFailure.projectID: .timeout])])
let alertFromList = recentListHistory.update(listTimeout, now: now)
let alertFromDuplicate = recentListHistory.update(listTimeout, now: now)
let recoveredWithList = recentListHistory.update(ProjectsScopes(outcomes: [team: .loaded([recoveredList])]), now: now)
let alertFromOlderList = recentListHistory.update(listTimeout, now: now)
expect("R2 #12 Vercel-only list failure after a known healthy read alerts once despite a project timeout",
       baselineFromScopedRead.isEmpty && alertFromList.map(\.id) == [listFailure.projectID]
       && alertFromDuplicate.isEmpty && recoveredWithList.isEmpty && alertFromOlderList.isEmpty)

let fixtureDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("cala-projects-r2-\(UUID())", isDirectory: true)
try FileManager.default.createDirectory(at: fixtureDirectory, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: fixtureDirectory) }
let cloneA = fixtureDirectory.appendingPathComponent("ConfiguredClone", isDirectory: true)
let cloneB = fixtureDirectory.appendingPathComponent("SecondClone", isDirectory: true)
let vscode = URL(fileURLWithPath: "/Applications/Visual Studio Code.app")
let cursor = URL(fileURLWithPath: "/Applications/Cursor.app")
let availableEditors = [ProjectsEditor.cursor.rawValue: cursor, ProjectsEditor.vscode.rawValue: vscode]
func gitFixture(_ arguments: [String], _ environment: [String: String]) -> String? {
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = arguments
    process.environment = environment
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return nil }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return process.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
}
let fixtureEnvironment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
for (clone, origin) in [(cloneA, "https://github.com/sam/Cala.git"), (cloneB, "https://github.com/other/Cala.git")] {
    expect("R2 disposable Git fixture initializes",
           gitFixture(["init", "-q", clone.path], fixtureEnvironment) != nil
           && gitFixture(["-C", clone.path, "config", "--local", "remote.origin.url", origin], fixtureEnvironment) != nil)
}
let discoveredClone = ProjectsCore.configuredCloneCandidates([fixtureDirectory.path])
    .compactMap { ProjectsCore.verifiedClone($0, environment: fixtureEnvironment, run: gitFixture) }
    .first { ProjectsCore.githubOrigin($0.origin) == "sam/cala" }
expect("R2 #15 A Disk root reveals its verified clone and a preferred VS Code outranks installed Cursor",
       discoveredClone?.path == cloneA.resolvingSymlinksInPath().path
       && ProjectsEditor.resolve(preference: ProjectsEditor.vscode.rawValue, installed: { availableEditors[$0] })?.url == vscode
       && ProjectsEditor.resolve(preference: "", installed: { availableEditors[$0] })?.url == cursor
       && ProjectsEditor.resolve(preference: ProjectsEditor.zed.rawValue, installed: { availableEditors[$0] }) == nil)

let conflictingGit = fixtureEnvironment.merging([
    "GIT_DIR": cloneB.appendingPathComponent(".git").path,
    "GIT_WORK_TREE": cloneB.path,
    "GIT_INDEX_FILE": cloneB.appendingPathComponent(".git/index").path
]) { _, conflict in conflict }
let isolatedClone = ProjectsCore.verifiedClone(cloneA.path, environment: conflictingGit, run: gitFixture)
var askedForWrongRemote = false
let inconsistentRoot = ProjectsCore.verifiedClone(cloneA.path, environment: fixtureEnvironment) { arguments, _ in
    if arguments.contains("--show-toplevel") { return cloneB.path + "\n" }
    askedForWrongRemote = true
    return "https://github.com/sam/Cala.git\0"
}
expect("R2 folder isolation ignores GIT_DIR and refuses a canonical worktree mismatch before reading its remote",
       ProjectsCore.githubOrigin(isolatedClone?.origin ?? "") == "sam/cala"
       && isolatedClone?.path == cloneA.resolvingSymlinksInPath().path
       && inconsistentRoot == nil && !askedForWrongRemote)

actor PreviewCalls {
    var ids: [String] = []
    func record(_ id: String) { ids.append(id) }
}
let previewCalls = PreviewCalls()
let boundedPreview = await ProjectsCore.vercelPreviews(["slow", "skipped"], deadline: .now.advanced(by: .milliseconds(50)),
                                                       requestLimit: .seconds(2)) { sha in
    await previewCalls.record(sha)
    try await Task.sleep(for: .seconds(2))
    return []
}
let timedPreviewCalls = await previewCalls.ids
let repeatedCalls = PreviewCalls()
let failuresPreview = await ProjectsCore.vercelPreviews(["valid", "fault1", "fault2", "skipped"], deadline: .now.advanced(by: .seconds(10))) { sha in
    await repeatedCalls.record(sha)
    if sha == "valid" { return [readyPreview] }
    throw ProjectsProblem.network
}
let repeatedPreviewCalls = await repeatedCalls.ids
expect("R2 preview budget cancels an in-flight request and repeated errors stop the project while keeping valid previews",
       boundedPreview.problem == .timeout && timedPreviewCalls == ["slow"]
       && failuresPreview.problem == .network && repeatedPreviewCalls == ["valid", "fault1", "fault2"]
       && failuresPreview.items.first?.siteURL == readyPreview.siteURL)

let scope404 = ProjectsScopes(outcomes: [team: ProjectsScopes<ProjectDeployment>.Outcome.failed(.notFound)])
let deniedPreview = scope404.merging(previous: [team.id: [readyPreview]])
expect("R2 preview scope 404 removes the team's previously cached ready deployment",
       deniedPreview.isEmpty && activity(own: [confirmedNoChecks], deploys: deniedPreview.values.flatMap { $0 }).previews.isEmpty)

var launchCompleted = false
var launchErrorPropagated = false
do {
    try await ProjectsEditor.openFolder(cloneA, editor: vscode) { _, _ in
        await Task.yield()
        launchCompleted = true
        throw CocoaError(.fileNoSuchFile)
    }
} catch {
    launchErrorPropagated = (error as? CocoaError)?.code == .fileNoSuchFile
}
expect("R2 editor opening waits for and propagates the launch error",
       launchCompleted && launchErrorPropagated)

let pagedReviewPayload: JSON = ["data": ["viewer": ["login": "sam", "repositories": ["nodes": []]],
                                           "reviews": ["nodes": [redReview]], "own": ["nodes": []]]]
let pagedReviewData = try JSONSerialization.data(withJSONObject: pagedReviewPayload)
let beforeJobRefresh = try ProjectsCore.paginatedGitHub(now: now) { _ in pagedReviewData }.reviews[0].checkPage!
let afterJobRefresh = try ProjectsCore.paginatedGitHub(now: now) { _ in pagedReviewData }.reviews[0].checkPage!
let changedJobs = try ProjectsCore.moreChecks(afterJobRefresh) { _ in
    Data(checkPageJSON.replacingOccurrences(of: "/job/789", with: "/job/999").utf8)
}
expect("R2 an open review reloads job details on a new GitHub read even when the SHA, cursor and rollup match",
       beforeJobRefresh.id == afterJobRefresh.id && beforeJobRefresh.head == afterJobRefresh.head
       && beforeJobRefresh.state == afterJobRefresh.state && beforeJobRefresh.cursor == afterJobRefresh.cursor
       && beforeJobRefresh != afterJobRefresh && changedJobs.first?.url?.lastPathComponent == "999")

let vercelProjectList = """
[
  {"id":"prj_one","name":"cala","updatedAt":"1794917700000","framework":"nextjs",
   "alias":[{"domain":"preview.example.com","environment":"preview"},
            {"domain":"cala.example.com","environment":"production"},
            {"domain":"www.cala.example.com","environment":"production"},
            {"domain":"CALA.example.com","environment":"production"}],
   "link":{"type":"github","org":"sam","repo":"cala","repoId":42,"productionBranch":"main"},
   "targets":{"production":{"id":"dpl_live","readyState":"READY","createdAt":1794917600000,"alias":["old.example.com"]}},
   "latestDeployments":[
      {"id":"dpl_preview","target":null,"state":"READY","created":1794917900000},
      {"id":"dpl_failed","target":"production","readyState":"ERROR","created":1794917700000}
   ]},
  {"id":2,"name":"docs","framework":null,"alias":[{"domain":"preview.example.com","environment":"preview"}],
   "targets":{"production":{"state":"READY","alias":["docs.example.com"]}}},
  {"id":"prj_empty","updatedAt":null,"latestDeployments":null,"link":null}
]
"""
let vercelDecoder = JSONDecoder()
let wrappedProjects = try vercelDecoder.decode(VercelCore.Page<VercelCore.Project>.self,
    from: Data("{\"projects\":\(vercelProjectList),\"pagination\":{\"next\":42}}".utf8))
let bareProjects = try vercelDecoder.decode(VercelCore.Page<VercelCore.Project>.self, from: Data(vercelProjectList.utf8))
expect("Vercel tab reads both project shapes and normalizes numeric cursors, IDs and timestamps",
       wrappedProjects.items.map(\.id) == ["prj_one", "2", "prj_empty"]
       && wrappedProjects.items.map(\.name) == bareProjects.items.map(\.name)
       && wrappedProjects.next == "42" && bareProjects.next == nil
       && wrappedProjects.items[0].updatedAt == Date(timeIntervalSince1970: 1_794_917_700)
       && wrappedProjects.items[2].updatedAt == nil)
let firstVercelProject = wrappedProjects.items[0]
expect("Vercel tab maps the latest production attempt, independently of preview and live domains",
       firstVercelProject.latestProduction?.id == "dpl_failed"
       && firstVercelProject.latestProduction?.state == .error
       && firstVercelProject.framework == "nextjs" && firstVercelProject.productionBranch == "main"
       && firstVercelProject.repoURL?.absoluteString == "https://github.com/sam/cala")
let detailDomains = try vercelDecoder.decode(VercelCore.Page<VercelCore.Domain>.self, from: Data("""
{"domains":[{"name":"live.example.com","gitBranch":null},{"name":"debug.example.com","gitBranch":"debug"},
            {"name":"staging.example.com","customEnvironmentId":"env_staging"},{"name":"second.example.com"}]}
""".utf8))
expect("Vercel tab prefers production aliases, then target aliases, then production-only detail domains",
       firstVercelProject.domains == ["cala.example.com", "www.cala.example.com"]
       && wrappedProjects.items[1].domains == ["docs.example.com"] && wrappedProjects.items[2].domains.isEmpty
       && detailDomains.items.compactMap(\.productionName) == ["live.example.com", "second.example.com"])

let recentVercelDeployments = try vercelDecoder.decode(VercelCore.Page<VercelCore.Deployment>.self, from: Data("""
{"deployments":[
  {"uid":"production","readyState":"READY","state":"BUILDING","target":"production","created":"1794917700000",
   "url":"cala-abc.vercel.app","meta":{"githubCommitRef":"main","githubCommitSha":"1234567890",
       "githubCommitMessage":"Publish Cala","unrelatedCount":15},"gitSource":{"ref":"other","sha":"bad"}},
  {"uid":50,"state":"INITIALIZING","target":null,"url":null,"createdAt":1794917710000,
   "meta":{"githubCommitRef":null},"gitSource":{"ref":"feature/panel","sha":"0987654321"}},
  {"state":"QUEUED","target":"staging","meta":null}
]}
""".utf8)).items
expect("Vercel deployment metadata prefers GitHub fields and falls back to gitSource",
       recentVercelDeployments[0].isProduction && recentVercelDeployments[0].branch == "main"
       && recentVercelDeployments[0].shortSHA == "1234567" && recentVercelDeployments[0].message == "Publish Cala"
       && recentVercelDeployments[0].url?.absoluteString == "https://cala-abc.vercel.app"
       && recentVercelDeployments[0].state == .ready
       && recentVercelDeployments[1].id == "50" && !recentVercelDeployments[1].isProduction
       && recentVercelDeployments[1].state == .building && recentVercelDeployments[1].url == nil
       && recentVercelDeployments[1].branch == "feature/panel" && recentVercelDeployments[1].shortSHA == "0987654"
       && recentVercelDeployments[2].state == .queued && !recentVercelDeployments[2].isProduction)
expect("Vercel production badges cover ready, building, error, canceled, queued and unknown states",
       ["READY", "BUILDING", "ERROR", "CANCELED", "QUEUED", "BLOCKED", "INITIALIZING", "new"].map(VercelCore.State.init)
       == [.ready, .building, .error, .canceled, .queued, .queued, .building, .unknown])

let vercelRequestTime = Date(timeIntervalSince1970: 1_794_917_700)
func vercelRetry(after: String? = nil, reset: String? = nil, body: String = "") -> Date? {
    (VercelCore.requestProblem(status: 429, retryAfter: after, reset: reset, body: Data(body.utf8),
                               now: vercelRequestTime) as? VercelCore.RateLimit)?.retryAt
}
expect("Vercel 429 honors Retry-After seconds and dates, reset headers and response limits",
       vercelRetry(after: "45") == vercelRequestTime.addingTimeInterval(45)
       && vercelRetry(after: "Tue, 17 Nov 2026 12:16:00 GMT") == Date(timeIntervalSince1970: 1_794_917_760)
       && vercelRetry(after: "10", reset: "1794917730") == vercelRequestTime.addingTimeInterval(30)
       && vercelRetry(body: #"{"error":{"limit":{"resetMs":1794917750000}}}"#) == vercelRequestTime.addingTimeInterval(50)
       && vercelRetry(after: "NaN", reset: "0") == vercelRequestTime.addingTimeInterval(120))
expect("Vercel 403 distinguishes an invalid token from denied access",
       VercelCore.requestProblem(status: 403, retryAfter: nil, reset: nil,
          body: Data(#"{"error":{"invalidToken":true}}"#.utf8)) as? ProjectsProblem == .invalidToken
       && VercelCore.requestProblem(status: 403, retryAfter: nil, reset: nil, body: Data()) as? ProjectsProblem == .accessDenied)

let billingISO = ISO8601DateFormatter()
let billingNow = billingISO.date(from: "2026-12-06T20:00:00Z")!
let billingQuery = Dictionary(uniqueKeysWithValues: VercelBilling.query(teamID: "team_pro", now: billingNow).map { ($0.name, $0.value) })
let summerBillingQuery = VercelBilling.query(teamID: "team_pro", now: billingISO.date(from: "2026-07-05T19:00:00Z")!)
expect("Vercel Billing fetches 35 Pacific calendar days through now in UTC, across daylight-saving changes",
       billingQuery["teamId"] == "team_pro" && billingQuery["from"] == "2026-11-01T07:00:00Z"
       && billingQuery["to"] == "2026-12-06T20:00:00Z"
       && summerBillingQuery.first(where: { $0.name == "from" })?.value == "2026-05-31T07:00:00Z")
let proBillingGroup = VercelCore.Group(teamID: "team_pro", slug: "pro", name: nil, plan: "pro", projects: [])
let hobbyBillingGroup = VercelCore.Group(teamID: "team_hobby", slug: "hobby", name: nil, plan: "hobby", projects: [])
let enterpriseBillingGroup = VercelCore.Group(teamID: "team_ent", slug: nil, name: nil, plan: "enterprise", projects: [])
let personalBillingGroup = VercelCore.Group(teamID: nil, slug: nil, name: nil, plan: "pro", projects: [])
expect("Vercel Billing only reads identified Pro teams",
       proBillingGroup.billingTeamID == "team_pro" && hobbyBillingGroup.billingTeamID == nil
       && enterpriseBillingGroup.billingTeamID == nil && personalBillingGroup.billingTeamID == nil)

func focusCharge(_ service: String, _ cost: Any, category: String = "Usage", quantity: Any? = nil,
                 unit: String? = nil, start: String = "2026-11-20T08:00:00Z", end: String = "2026-12-20T08:00:00Z",
                 through: String = "2026-12-04T08:00:00Z", currency: String? = "USD") throws -> Data {
    var row: [String: Any] = [
        "ServiceName": service, "ChargeCategory": category, "EffectiveCost": cost,
        "BillingPeriodStart": start, "BillingPeriodEnd": end, "ChargePeriodEnd": through,
        "BilledCost": 0, "ListCost": 123, "Tags": ["ProjectId": "fixture", "ProjectName": "Cala"]
    ]
    row["ConsumedQuantity"] = quantity
    row["ConsumedUnit"] = unit
    row["BillingCurrency"] = currency
    return try JSONSerialization.data(withJSONObject: row)
}

let historicalFocusCharge = try focusCharge("Transfer", 998, start: "2026-10-20T07:00:00Z",
                                             end: "2026-11-20T08:00:00Z", through: "2026-11-12T08:00:00Z")
let currentFocusCharges = try [
    focusCharge("Transfer", "17.25", quantity: 10, unit: "GB"),
    historicalFocusCharge,
    focusCharge("Transfer", 7.75, quantity: "20.5", unit: "GB"),
    focusCharge("Functions", "2.50", quantity: "4.5", unit: "hours"),
    focusCharge("Functions", 1, quantity: 850, unit: "requests"),
    focusCharge("Edge", NSDecimalNumber(string: "0.9"), quantity: 1500, unit: "requests"),
    focusCharge("Images", 0.5), focusCharge("Logs", 0.25), focusCharge("Cache", "0.1"),
    focusCharge("Seats", 20, category: "Purchase"),
    focusCharge("Tax", "5.00", category: "Tax", through: "2026-12-05T08:00:00.000Z"),
    focusCharge("Correction", 3, category: "Adjustment"),
    focusCharge("Credit", "-3.25", category: "Credit"),
    focusCharge("Credit", -2, category: "Credit")
]
let focusJSONL = Data(currentFocusCharges.flatMap { $0 + Data("\r\n".utf8) } + Data("  \r\n".utf8))
let focusSummary = try VercelBilling.summarize(focusJSONL, now: billingNow)
expect("Vercel Billing identifies the newest shifted cycle and uses the latest charge period end",
       focusSummary.cycleStart == billingISO.date(from: "2026-11-20T08:00:00Z")
       && focusSummary.cycleEnd == billingISO.date(from: "2026-12-20T08:00:00Z")
       && focusSummary.dataThrough == billingISO.date(from: "2026-12-05T08:00:00Z"))
expect("Vercel Billing displays December 4 for a charge ending at Pacific midnight on December 5",
       VercelBilling.formatDay(focusSummary.lastUsageDay, language: "es")
       == VercelBilling.formatDay(billingISO.date(from: "2026-12-04T20:00:00Z")!, language: "es"))
expect("Vercel Billing can retain a cached summary through a failed read only within its cycle",
       focusSummary.current(at: focusSummary.cycleEnd.addingTimeInterval(-1))?.spent == focusSummary.spent
       && focusSummary.current(at: focusSummary.cycleEnd) == nil)
expect("Vercel Billing sums only effective usage cost and displays signed credits separately",
       focusSummary.spent == Decimal(string: "30.25") && focusSummary.currency == "USD"
       && focusSummary.appliedCredits == Decimal(string: "-5.25")
       && focusSummary.remaining == 0 && focusSummary.overage == Decimal(string: "10.25")
       && focusSummary.creditProgress == 1)
expect("Vercel Billing ranks the top five services and combines quantities only with matching units",
       focusSummary.services.map(\.name) == ["Transfer", "Functions", "Edge", "Images", "Logs"]
       && focusSummary.services[0].cost == 25 && focusSummary.services[0].quantities.first?.amount == Decimal(string: "30.5")
       && focusSummary.services[1].cost == Decimal(string: "3.5")
       && focusSummary.services[1].quantities.map(\.unit) == ["hours", "requests"]
       && focusSummary.services[1].quantities.map(\.amount) == [Decimal(string: "4.5")!, 850])

let underCredit = try VercelBilling.summarize(focusCharge("Transfer", "2.5", currency: nil), now: billingNow)
let foreignCurrency = try VercelBilling.summarize(focusCharge("Transfer", 2.5, currency: "EUR"), now: billingNow)
expect("Vercel Billing defaults to USD and compares only matching currencies with the included credit",
       underCredit.currency == "USD" && underCredit.appliedCredits == nil && underCredit.spent == Decimal(string: "2.5")
       && underCredit.remaining == Decimal(string: "17.5") && underCredit.overage == 0 && underCredit.creditProgress == 0.125
       && foreignCurrency.currency == "EUR" && foreignCurrency.spent == Decimal(string: "2.5")
       && foreignCurrency.remaining == nil && foreignCurrency.overage == nil && foreignCurrency.creditProgress == nil)

func focusProblem(_ body: Data) -> VercelBilling.Problem? {
    do { _ = try VercelBilling.summarize(body, now: billingNow); return nil }
    catch { return error as? VercelBilling.Problem }
}
let malformedFocusCharge = try focusCharge("Transfer", "5.5 invalid")
let mixedFocusCharges = try focusCharge("Transfer", 3, currency: "EUR") + Data("\n".utf8) + focusCharge("Edge", 2)
expect("Vercel Billing reports empty, stale, malformed and mixed-currency data without estimating amounts",
       focusProblem(Data(" \r\n".utf8)) == .noData && focusProblem(historicalFocusCharge) == .noData
       && focusProblem(malformedFocusCharge) == .malformed && focusProblem(mixedFocusCharges) == .mixedCurrencies)

let focusRetry = billingNow.addingTimeInterval(45)
expect("Vercel Billing maps permission and lookup errors and honors both forms of Retry-After on 503",
       VercelBilling.responseProblem(status: 401, retryAfter: nil) == .unauthorized
       && VercelBilling.responseProblem(status: 403, retryAfter: nil) == .forbidden
       && VercelBilling.responseProblem(status: 404, retryAfter: nil) == .notFound
       && VercelBilling.responseProblem(status: 503, retryAfter: nil) == .unavailable(retryAt: nil)
       && VercelBilling.responseProblem(status: 503, retryAfter: "45", now: billingNow) == .unavailable(retryAt: focusRetry)
       && VercelBilling.responseProblem(status: 503, retryAfter: "Sun, 06 Dec 2026 20:00:45 GMT",
                                        now: billingNow) == .unavailable(retryAt: focusRetry))
let focusReset = billingNow.addingTimeInterval(60)
let focusResetHeader = String(Int64(focusReset.timeIntervalSince1970))
let focusLimit = VercelBilling.responseProblem(status: 429, retryAfter: "45", reset: focusResetHeader, now: billingNow)
expect("Vercel Billing distinguishes 429 and waits for the latest valid rate-limit header",
       focusLimit == .rateLimited(retryAt: focusReset) && focusLimit?.retryAt == focusReset
       && VercelBilling.responseProblem(status: 429, retryAfter: nil, reset: focusResetHeader,
                                        now: billingNow) == .rateLimited(retryAt: focusReset)
       && VercelBilling.responseProblem(status: 429, retryAfter: "45", now: billingNow) == .rateLimited(retryAt: focusRetry)
       && VercelBilling.responseProblem(status: 429, retryAfter: nil, now: billingNow)
           == .rateLimited(retryAt: billingNow.addingTimeInterval(120)))
expect("Vercel Billing caches reads for 15 minutes and manual refresh honors server backoff",
       !VercelBilling.canRefresh(lastAttempt: billingNow, retryAt: nil, now: billingNow.addingTimeInterval(899), force: false)
       && VercelBilling.canRefresh(lastAttempt: billingNow, retryAt: nil, now: billingNow.addingTimeInterval(900), force: false)
       && VercelBilling.canRefresh(lastAttempt: billingNow, retryAt: nil, now: billingNow, force: true)
       && !VercelBilling.canRefresh(lastAttempt: billingNow, retryAt: focusRetry, now: billingNow, force: true)
       && !VercelBilling.canRefresh(lastAttempt: billingNow, retryAt: focusLimit?.retryAt, now: focusRetry, force: true)
       && VercelBilling.canRefresh(lastAttempt: billingNow, retryAt: focusLimit?.retryAt, now: focusReset, force: true))

// Keychain token presence, cache and re-paste state (ProjectsTokenCore). No Keychain is touched here.
let tokenDay = Date(timeIntervalSince1970: 1_800_000_000)
func tokenEntry(_ account: String, _ access: ProjectsTokenEntry.Access, _ minutes: Double = 0) -> ProjectsTokenEntry {
    ProjectsTokenEntry(account: account, modified: tokenDay.addingTimeInterval(minutes * 60), access: access)
}
func tokenProbe(_ entries: [ProjectsTokenEntry]?, locked: Bool? = false, legacy: ProjectsTokenProbe.Legacy = .missing,
                retired: Bool = false, ignored: Set<String> = []) -> ProjectsTokenProbe {
    ProjectsTokenProbe(entries: entries, locked: locked, legacy: legacy, legacyRetired: retired, ignored: ignored)
}
expect("Projects tokens: the helper's entry is read only when it opens silently, otherwise re-paste or wait",
       ProjectsTokenCore.plan(tokenProbe([tokenEntry("projects:vercel", .silent)], legacy: .present))
           == .readCurrent("projects:vercel")
       && ProjectsTokenCore.plan(tokenProbe([tokenEntry("projects:vercel", .wouldAsk)])) == .needsRepaste
       && ProjectsTokenCore.plan(tokenProbe([tokenEntry("projects:vercel", .silent)], locked: true)) == .unavailable
       && ProjectsTokenCore.plan(tokenProbe([tokenEntry("projects:vercel", .silent)], locked: nil)) == .unavailable
       && ProjectsTokenCore.plan(tokenProbe(nil)) == .unavailable)
expect("Projects tokens: an entry that cannot be inspected means try later, never a cached re-paste",
       ProjectsTokenCore.plan(tokenProbe([tokenEntry("projects:vercel", .unknown)])) == .unavailable
       && ProjectsTokenCore.plan(tokenProbe([tokenEntry("projects:vercel", .unknown),
                                             tokenEntry("projects:vercel:a", .wouldAsk)])) == .unavailable
       && ProjectsTokenCore.state(.unavailable) == nil
       && ProjectsTokenCore.entryAccess(aclTrusts: nil, partitionTrusts: true, asksForPassword: false) == .unknown
       && ProjectsTokenCore.entryAccess(aclTrusts: true, partitionTrusts: nil, asksForPassword: false) == .unknown
       && ProjectsTokenCore.entryAccess(aclTrusts: true, partitionTrusts: true, asksForPassword: nil) == .unknown)
expect("Projects tokens: an entry is silent only with ACL and partition trusting the helper and no password prompt",
       ProjectsTokenCore.entryAccess(aclTrusts: true, partitionTrusts: true, asksForPassword: false) == .silent
       && ProjectsTokenCore.entryAccess(aclTrusts: false, partitionTrusts: true, asksForPassword: false) == .wouldAsk
       && ProjectsTokenCore.entryAccess(aclTrusts: true, partitionTrusts: false, asksForPassword: false) == .wouldAsk
       && ProjectsTokenCore.entryAccess(aclTrusts: true, partitionTrusts: true, asksForPassword: true) == .wouldAsk)
expect("Projects tokens: the newest silent entry wins and set-aside entries no longer count",
       ProjectsTokenCore.plan(tokenProbe([tokenEntry("projects:vercel", .wouldAsk, 5),
                                          tokenEntry("projects:vercel:k1", .silent, 1),
                                          tokenEntry("projects:vercel:k2", .silent, 3)])) == .readCurrent("projects:vercel:k2")
       && ProjectsTokenCore.plan(tokenProbe([tokenEntry("projects:vercel", .wouldAsk)], ignored: ["projects:vercel"])) == .none
       && ProjectsTokenCore.plan(tokenProbe([tokenEntry("projects:vercel", .wouldAsk),
                                             tokenEntry("projects:vercel:k1", .silent)], ignored: ["projects:vercel"]))
           == .readCurrent("projects:vercel:k1"))
expect("Projects tokens: an entry from Cala 1.5.31 is tried silently once, and ignored once a token was saved or removed",
       ProjectsTokenCore.plan(tokenProbe([], legacy: .present)) == .tryLegacy
       && ProjectsTokenCore.plan(tokenProbe([], legacy: .present, retired: true)) == .none
       && ProjectsTokenCore.plan(tokenProbe([], legacy: .missing)) == .none
       && ProjectsTokenCore.plan(tokenProbe([], legacy: .unknown)) == .unavailable)
expect("Projects tokens: presence comes from attributes alone except for the old entry's silent copy",
       ProjectsTokenCore.state(.none) == .missing && ProjectsTokenCore.state(.readCurrent("projects:vercel")) == .stored
       && ProjectsTokenCore.state(.needsRepaste) == .needsRepaste
       && ProjectsTokenCore.state(.tryLegacy) == nil && ProjectsTokenCore.state(.unavailable) == nil)
let firstSave = ProjectsTokenCore.write(provider: "vercel", entries: [], ignored: [], removing: false, suffix: "s1")
let resave = ProjectsTokenCore.write(provider: "vercel", entries: [tokenEntry("projects:vercel", .silent, 1),
                                                                   tokenEntry("projects:vercel:old", .silent, 0)],
                                     ignored: [], removing: false, suffix: "s1")
let repaste = ProjectsTokenCore.write(provider: "vercel", entries: [tokenEntry("projects:vercel", .wouldAsk),
                                                                    tokenEntry("projects:vercel:s1", .wouldAsk)],
                                      ignored: [], removing: false, suffix: "s1")
let secondRepaste = ProjectsTokenCore.write(provider: "vercel", entries: [tokenEntry("projects:vercel", .wouldAsk),
                                                                          tokenEntry("projects:vercel:s1", .silent)],
                                            ignored: ["projects:vercel"], removing: false, suffix: "s2")
expect("Projects tokens: a save updates the newest trusted entry in place and deletes older trusted ones",
       firstSave == ProjectsTokenWrite(account: "projects:vercel", delete: [], ignore: [])
       && resave == ProjectsTokenWrite(account: "projects:vercel", delete: ["projects:vercel:old"], ignore: []))
expect("Projects tokens: re-pasting never writes into an entry that would ask: fresh account, the old one set aside",
       repaste == ProjectsTokenWrite(account: "projects:vercel:s1-1", delete: [], ignore: ["projects:vercel", "projects:vercel:s1"])
       && secondRepaste == ProjectsTokenWrite(account: "projects:vercel:s1", delete: [], ignore: []))
let removal = ProjectsTokenCore.write(provider: "sentry", entries: [tokenEntry("projects:sentry", .silent),
                                                                    tokenEntry("projects:sentry:x", .wouldAsk),
                                                                    tokenEntry("projects:sentry:y", .unknown)],
                                      ignored: [], removing: true, suffix: "s1")
expect("Projects tokens: removing deletes trusted entries and sets aside the ones the helper cannot touch silently",
       removal == ProjectsTokenWrite(account: nil, delete: ["projects:sentry"], ignore: ["projects:sentry:x", "projects:sentry:y"])
       && ProjectsTokenCore.plan(tokenProbe([tokenEntry("projects:sentry:x", .wouldAsk), tokenEntry("projects:sentry:y", .unknown)],
                                            retired: true, ignored: Set(removal.ignore))) == .none)
expect("Projects tokens: partitions trust the helper by cdhash or Team ID, and no partition entry trusts everyone",
       ProjectsTokenCore.partitionTrusts(["apple-tool:", "cdhash:ABC123"], cdhashes: ["abc123"], team: nil)
       && ProjectsTokenCore.partitionTrusts(["teamid:ABCDE12345"], cdhashes: ["abc123"], team: "ABCDE12345")
       && !ProjectsTokenCore.partitionTrusts(["cdhash:fff"], cdhashes: ["abc123"], team: nil)
       && !ProjectsTokenCore.partitionTrusts(["teamid:OTHER"], cdhashes: [], team: "ABCDE12345")
       && !ProjectsTokenCore.partitionTrusts(["teamid:"], cdhashes: [], team: "")
       && ProjectsTokenCore.partitionTrusts(nil, cdhashes: [], team: nil))
expect("Projects tokens: helper accounts never collide with Mail (e-mail) or Tasks accounts, nor across providers",
       ProjectsTokenCore.account("vercel") == "projects:vercel" && ProjectsTokenCore.account("sentry") == "projects:sentry"
       && ProjectsTokenCore.belongs("projects:vercel", to: "vercel") && ProjectsTokenCore.belongs("projects:vercel:k1", to: "vercel")
       && !ProjectsTokenCore.belongs("projects:vercelx", to: "vercel") && !ProjectsTokenCore.belongs("projects:sentry", to: "vercel")
       && !ProjectsTokenCore.belongs("v2:me@example.com", to: "vercel")
       && !ProjectsTokenCore.account("vercel").contains("@") && !ProjectsTokenCore.account("vercel").hasPrefix("v2:")
       && !ProjectsTokenCore.account("vercel").hasPrefix("google-tasks:"))

var tokenCache = ProjectsTokenCache<String>()
let firstRead = tokenCache.generation("vercel")
let storedFirst = tokenCache.store(.token("t1"), for: "vercel", generation: firstRead)
expect("Projects tokens: one read per provider is kept in memory",
       storedFirst && tokenCache.entry("vercel") == .token("t1") && tokenCache.entry("sentry") == nil
       && tokenCache.entry("vercel")?.state == .stored)
let staleRead = tokenCache.generation("vercel")
let saved = tokenCache.invalidate("vercel")
tokenCache.store(.token("t2"), for: "vercel", generation: saved)
expect("Projects tokens: a save replaces the cached token and a read that started before it cannot overwrite it",
       !tokenCache.store(.token("t1"), for: "vercel", generation: staleRead) && tokenCache.entry("vercel") == .token("t2"))
tokenCache.store(.needsRepaste, for: "sentry", generation: tokenCache.generation("sentry"))
let removed = tokenCache.invalidate("sentry")
expect("Projects tokens: invalidation is per provider and a removal forgets the re-paste state",
       tokenCache.entry("sentry") == nil && tokenCache.entry("vercel") == .token("t2")
       && tokenCache.store(.missing, for: "sentry", generation: removed) && tokenCache.entry("sentry")?.state == .missing)
expect("Projects tokens: re-paste maps to its own state and problem, which clears data and asks for action",
       ProjectsTokenCache<String>.Entry.needsRepaste.state == .needsRepaste
       && ProjectsConnection.failed(.unreadableToken).needsTokenAction
       && !ProjectsConnection.failed(.unreadableToken).hasTokenRejection
       && ProjectsConnection.failed(.unreadableToken).clearsData
       && ProjectsConnection.failed(.invalidToken).needsTokenAction
       && !ProjectsConnection.failed(.keychain).needsTokenAction)
var dumped = ""
dump(ProjectsTokenCache<String>.Entry.token("secret-value"), to: &dumped)
expect("Projects tokens: a cached token is never printed, debug-printed, dumped or mirrored",
       "\(ProjectsTokenCache<String>.Entry.token("secret-value"))" == "token(redacted)"
       && !String(describing: ProjectsTokenCache<String>.Entry.token("secret-value")).contains("secret")
       && !String(reflecting: ProjectsTokenCache<String>.Entry.token("secret-value")).contains("secret")
       && !dumped.contains("secret")
       && Mirror(reflecting: ProjectsTokenCache<String>.Entry.token("secret-value")).children.isEmpty)
expect("Projects tokens: helper refusals are their own problems, not a generic Keychain failure or a re-paste",
       ProjectsProblem.keychainRestart != .keychain && !ProjectsConnection.failed(.keychainRestart).needsTokenAction
       && !ProjectsConnection.failed(.keychainUnverified).clearsData)
expect("Projects tokens: only a failed code requirement means another program; other errors mean try later",
       ProjectsTokenCore.requirementTrusts(0) == true && ProjectsTokenCore.requirementTrusts(-67050) == false
       && ProjectsTokenCore.requirementTrusts(-67061) == nil && ProjectsTokenCore.requirementTrusts(-67062) == nil)

// An ignored entry deleted by hand: remove, re-add, restart. The new token must not land in an ignored name.
var handIgnored: Set<String> = ["projects:vercel"]          // set aside by an earlier re-paste
var handKeychain: [ProjectsTokenEntry] = [tokenEntry("projects:vercel:s1", .silent)] // "projects:vercel" deleted by hand
let handRemove = ProjectsTokenCore.write(provider: "vercel", entries: handKeychain, ignored: handIgnored, removing: true, suffix: "r1")
handKeychain.removeAll { handRemove.delete.contains($0.account) }
handIgnored.formUnion(handRemove.ignore)
let handAdd = ProjectsTokenCore.write(provider: "vercel", entries: handKeychain, ignored: handIgnored, removing: false, suffix: "a1")
if let account = handAdd.account { handKeychain.append(tokenEntry(account, .silent, 10)) }
handIgnored.formUnion(handAdd.ignore)
expect("Projects tokens: a set-aside name deleted by hand is never reused, so the token is found after a restart",
       handKeychain.isEmpty == false && handAdd.account == "projects:vercel:a1"
       && ProjectsTokenCore.plan(tokenProbe(handKeychain, retired: true, ignored: handIgnored)) == .readCurrent("projects:vercel:a1"))

// MARK: - Vercel redesign (WP2)

func wp2Entry(_ name: String, _ redirect: String? = nil, verified: Bool? = nil) -> VercelCore.DomainEntry {
    VercelCore.DomainEntry(name: name, redirect: redirect, verified: verified)
}
func wp2Line(_ entries: [VercelCore.DomainEntry], project: String = "cala") -> VercelCore.DomainLine? {
    VercelCore.primaryDomain(entries, project: project, productionBranch: nil)
}
func wp2Primary(_ entries: [VercelCore.DomainEntry], project: String = "cala") -> String? {
    wp2Line(entries, project: project)?.name
}
func wp2Extras(_ entries: [VercelCore.DomainEntry], project: String = "cala") -> [String]? {
    VercelCore.domainLines(entries, project: project)?.extras.map(\.name)
}
let wp2ApexToWWW = wp2Line([wp2Entry("x.com", "www.x.com"), wp2Entry("www.x.com")])
expect("Vercel domain: the apex wins over www even when the apex redirects to www",
       wp2ApexToWWW?.name == "x.com" && wp2ApexToWWW?.twin == "www.x.com" && wp2ApexToWWW?.twinRedirect == true
       && wp2Extras([wp2Entry("x.com", "www.x.com"), wp2Entry("www.x.com")]) == []
       && wp2Primary([wp2Entry("x.com"), wp2Entry("www.x.com", "x.com")]) == "x.com")
expect("Vercel domain: an old brand redirecting to a new one shows the new one",
       wp2Primary([wp2Entry("old.com", "new.com"), wp2Entry("new.com")]) == "new.com"
       && wp2Extras([wp2Entry("old.com", "new.com"), wp2Entry("new.com")]) == ["old.com"])
let wp2Custom = VercelCore.domainLines([wp2Entry("cala.example.com"), wp2Entry("www.cala.example.com"),
                                        wp2Entry("cala.vercel.app")], project: "cala")
expect("Vercel domain: a custom domain beats vercel.app, www folds into the apex, and extras drop vercel.app",
       wp2Custom?.primary.name == "cala.example.com" && wp2Custom?.primary.twin == "www.cala.example.com"
       && wp2Custom?.extras == [])
let wp2Aliases = VercelCore.domainLines([wp2Entry("cala-web-team.vercel.app"), wp2Entry("cala-web.vercel.app"),
                                         wp2Entry("cala-web-git-main-team.vercel.app")], project: "cala-web")
expect("Vercel domain: <project>.vercel.app wins among vercel.app aliases, and git aliases are dropped",
       wp2Aliases?.primary.name == "cala-web.vercel.app" && wp2Aliases?.extras.map(\.name) == ["cala-web-team.vercel.app"])
let wp2GitCustom = VercelCore.domainLines([wp2Entry("cala.example.com"), wp2Entry("www.my-git-tools.example.com"),
                                           wp2Entry("cala-git-main-team.vercel.app")], project: "cala")
expect("Vercel domain: only -git- aliases on vercel.app are dropped, a custom domain named -git- stays",
       wp2GitCustom?.primary.name == "cala.example.com" && wp2GitCustom?.extras.map(\.name) == ["www.my-git-tools.example.com"])
let wp2Cased = wp2Line([wp2Entry("WWW.x.com"), wp2Entry("www.x.com"), wp2Entry("x.com")], project: "x")
expect("Vercel domain: names are compared case-insensitively",
       wp2Cased?.name == "x.com" && wp2Cased?.twin == "www.x.com"
       && wp2Extras([wp2Entry("WWW.x.com"), wp2Entry("www.x.com"), wp2Entry("x.com")], project: "x") == [])
expect("Vercel domain: an unverified domain is not the primary",
       wp2Primary([wp2Entry("a.com", verified: false), wp2Entry("longer.example.com", verified: true)]) == "longer.example.com"
       && wp2Primary([wp2Entry("a.com", verified: false)]) == "a.com")
expect("Vercel domain: no entries gives no lines", VercelCore.domainLines([], project: "cala") == nil
       && wp2Primary([]) == nil && VercelCore.domainLines([wp2Entry(" ")], project: "cala") == nil)
expect("Vercel domain: only www exists → www is primary",
       wp2Line([wp2Entry("www.x.com")])?.name == "www.x.com" && wp2Line([wp2Entry("www.x.com")])?.twin == nil)
let wp2UnverifiedApex = VercelCore.domainLines([wp2Entry("x.com", "www.x.com", verified: false), wp2Entry("www.x.com")],
                                               project: "x")
expect("Vercel domain: an unverified apex does not fold its www twin, and www leads",
       wp2UnverifiedApex?.primary.name == "www.x.com" && wp2UnverifiedApex?.primary.twin == nil
       && wp2UnverifiedApex?.extras.map(\.name) == ["x.com"])
let wp2Away = VercelCore.domainLines([wp2Entry("x.com", "y.com"), wp2Entry("www.x.com"), wp2Entry("y.com")], project: "x")
expect("Vercel domain: a redirect away from the pair is never primary (x→y, www.x, y → y)",
       wp2Away?.primary.name == "y.com" && wp2Away?.extras.map(\.name) == ["www.x.com", "x.com"]
       && wp2Away?.extras.last?.redirectsAway == true)
expect("Vercel domain: www-stripped label count beats raw labels (www.cala.pe vs app.foo.cala.pe)",
       wp2Primary([wp2Entry("app.foo.cala.pe"), wp2Entry("www.cala.pe")]) == "www.cala.pe"
       && wp2Primary([wp2Entry("app.cala.pe"), wp2Entry("cala.pe")]) == "cala.pe")
let wp2Inbound = VercelCore.domainLines([wp2Entry("x.com"), wp2Entry("docs.x.com"), wp2Entry("old-docs.x.com", "docs.x.com")],
                                        project: "x")
expect("Vercel domain: an inbound redirect does not lift a subdomain over the apex (x, docs.x, old-docs.x→docs.x → x)",
       wp2Inbound?.primary.name == "x.com" && wp2Inbound?.extras.map(\.name) == ["docs.x.com", "old-docs.x.com"]
       && wp2Primary([wp2Entry("a.com"), wp2Entry("b.com"), wp2Entry("c.com", "b.com")]) == "b.com")
expect("Vercel domain: the result does not depend on input order (brand-b, brand-a → brand-a, either order)",
       wp2Primary([wp2Entry("brand-b.com"), wp2Entry("brand-a.com")]) == "brand-a.com"
       && wp2Primary([wp2Entry("brand-a.com"), wp2Entry("brand-b.com")]) == "brand-a.com"
       && VercelCore.domainGroups([wp2Entry("old.com", "new.com"), wp2Entry("new.com"), wp2Entry("www.new.com")],
                                  environments: nil, project: "c", productionBranch: nil)
          == VercelCore.domainGroups([wp2Entry("www.new.com"), wp2Entry("new.com"), wp2Entry("old.com", "new.com")],
                                     environments: nil, project: "c", productionBranch: nil))
let wp2Normalized = wp2Line([wp2Entry(" X.COM. ", "WWW.X.com."), wp2Entry("www.x.com")])
expect("Vercel domain: names normalize case and trailing dot before folding",
       wp2Normalized?.name == "x.com" && wp2Normalized?.twin == "www.x.com" && wp2Normalized?.twinRedirect == true
       && VercelCore.normalizedDomain("Cala.Example.COM.") == "cala.example.com"
       && VercelCore.wwwTwin(of: "www.x.com") == "x.com" && VercelCore.wwwTwin(of: "x.com") == "www.x.com"
       && VercelCore.wwwTwin(of: "www.com") == nil)
let wp2Loop = VercelCore.domainLines([wp2Entry("b.com", "a.com"), wp2Entry("a.com", "b.com")], project: "x")
expect("Vercel domain: a redirect loop ranks without following chains",
       wp2Loop?.primary.name == "a.com" && wp2Loop?.extras.map(\.name) == ["b.com"])
let wp2Domains = try vercelDecoder.decode(VercelCore.Page<VercelCore.Domain>.self, from: Data("""
{"domains":[{"name":"x.com","redirect":"www.x.com","verified":true},{"name":"www.x.com","redirect":null},
            {"name":"pending.example.com","verified":false}]}
""".utf8)).items
let wp2AliasProject = try vercelDecoder.decode(VercelCore.Project.self, from: Data("""
{"id":"prj_redirect","name":"cala","alias":[{"domain":"x.com","environment":"production","redirect":"www.x.com"},
                                             {"domain":"www.x.com","environment":"production"}]}
""".utf8))
expect("Vercel domain: redirect and verified decode on domains and aliases; missing keys are nil",
       wp2Domains.compactMap(\.productionEntry) == [wp2Entry("x.com", "www.x.com", verified: true), wp2Entry("www.x.com"),
                                                    wp2Entry("pending.example.com", verified: false)]
       && wp2AliasProject.domainEntries == [wp2Entry("x.com", "www.x.com"), wp2Entry("www.x.com")]
       && wp2AliasProject.domains == ["x.com", "www.x.com"]
       && wp2Primary(wp2AliasProject.domainEntries) == "x.com"
       && firstVercelProject.domainEntries.allSatisfy { $0.redirect == nil && $0.verified == nil })

typealias WP3Entry = VercelCore.DomainEntry
func wp3(_ name: String, branch: String? = nil, env: String? = nil, verified: Bool? = nil) -> WP3Entry {
    WP3Entry(name: name, verified: verified, gitBranch: branch, customEnvironmentId: env)
}
expect("Vercel environment: customEnvironmentId beats gitBranch; gitBranch == production branch is production; neither is production",
       VercelCore.domainEnvironment(wp3("a.com", branch: "dev", env: "env_1"), productionBranch: "main") == .custom(id: "env_1")
       && VercelCore.domainEnvironment(wp3("a.com", branch: "main"), productionBranch: "main") == .production
       && VercelCore.domainEnvironment(wp3("a.com", branch: "Main"), productionBranch: "main") == .branch("Main")
       && VercelCore.domainEnvironment(wp3("a.com", branch: "dev"), productionBranch: nil) == .branch("dev")
       && VercelCore.domainEnvironment(wp3("a.com"), productionBranch: "main") == .production)

let wp3Envs = [
    VercelCore.CustomEnvironment(id: "env_merge", slug: "staging", type: "preview",
                                 domains: [wp3("staging-own.example.com"), wp3("staging.example.com")],
                                 aliases: ["never-used.vercel.app"]),
    VercelCore.CustomEnvironment(id: "env_alias", slug: "qa", type: "preview",
                                 aliases: ["app-git-qa-team.vercel.app", "app-env-qa-team.vercel.app"]),
    VercelCore.CustomEnvironment(id: "env_untyped", slug: "uat", aliases: ["app-env-uat-team.vercel.app"]),
    VercelCore.CustomEnvironment(id: "env_prod", slug: "prod-copy", type: "production", aliases: ["app-env-prod.vercel.app"]),
    VercelCore.CustomEnvironment(id: "env_devel", slug: "local", type: "development", aliases: ["app-env-local.vercel.app"]),
    VercelCore.CustomEnvironment(id: "env_empty", slug: "empty", type: "preview")
]
let wp3Merged = VercelCore.domainGroups([wp3("app.example.com"), wp3("staging.example.com", env: "env_merge"),
                                         wp3("api-staging.example.com", env: "env_merge")],
                                        environments: wp3Envs, project: "app", productionBranch: "main")
expect("Vercel environment: custom env domains merge /domains and env.domains; currentDeploymentAliases without -git- only when both are empty and type is preview or missing; production/development envs with no domains make no group",
       wp3Merged.map(\.environment) == [.production, .custom(id: "env_merge"), .custom(id: "env_untyped"), .custom(id: "env_alias"),
                                        .custom(id: "env_empty")]
       && wp3Merged.map(\.name) == [nil, "staging", "uat", "qa", "empty"]
       && wp3Merged[4].primary == nil && wp3Merged[4].extras.isEmpty
       && wp3Merged[1].primary?.name == "staging.example.com"
       && wp3Merged[1].extras.map(\.name) == ["api-staging.example.com", "staging-own.example.com"]
       && wp3Merged[3].primary?.name == "app-env-qa-team.vercel.app" && wp3Merged[3].extras.isEmpty
       && wp3Merged[2].primary?.name == "app-env-uat-team.vercel.app")
let wp3ProdEnv = VercelCore.CustomEnvironment(id: "env_p", slug: "mirror", type: "production",
                                              domains: [wp3("mirror.example.com")], aliases: ["app-env-mirror.vercel.app"])
let wp3ProdEnvGroups = VercelCore.domainGroups([wp3("app.example.com"), wp3("live.example.com", env: "env_p")],
                                               environments: [wp3ProdEnv], project: "app", productionBranch: "main")
let wp3ProdEnvList = try vercelDecoder.decode(VercelCore.Project.self, from: Data("""
{"id":"prj_p","name":"app","alias":[{"domain":"app.example.com","environment":"production"},
                                    {"domain":"mirror.example.com","environment":"production"}],
 "customEnvironments":[{"id":"env_p","slug":"mirror","type":"production","domains":[{"name":"mirror.example.com"}]}]}
""".utf8))
expect("Vercel environment: a production-typed environment's domains join Production; it never lends its own domains or aliases (no merge, no exclusion)",
       wp3ProdEnvGroups.map(\.environment) == [.production]
       && wp3ProdEnvGroups[0].primary?.name == "app.example.com"
       && wp3ProdEnvGroups[0].extras.map(\.name) == ["live.example.com"]
       && VercelCore.domainGroups([wp3("app.example.com")], environments: [wp3ProdEnv], project: "app",
                                  productionBranch: nil).count == 1
       && wp3ProdEnvList.domains == ["app.example.com", "mirror.example.com"]
       && VercelCore.projectDomainEntries(list: wp3ProdEnvList, detail: nil).map(\.name) == ["app.example.com", "mirror.example.com"])
let wp3Unknown = VercelCore.domainGroups([wp3("app.example.com"), wp3("z.example.com", env: "env_z"),
                                          wp3("a.example.com", env: "env_a"), wp3("s.example.com", env: "env_merge"),
                                          wp3("dev.example.com", branch: "dev")],
                                         environments: [wp3Envs[0]], project: "app", productionBranch: "main")
expect("Vercel environment: domains of unknown custom ids group once as Other, after the branches",
       wp3Unknown.map(\.environment) == [.production, .custom(id: "env_merge"), .branch("dev"), .other]
       && wp3Unknown.map(\.name) == [nil, "staging", "dev", nil]
       && wp3Unknown[3].primary?.name == "a.example.com" && wp3Unknown[3].extras.map(\.name) == ["z.example.com"]
       && VercelCore.domainGroups([wp3("a.example.com", env: "env_a")], environments: nil, project: "app",
                                  productionBranch: nil).map(\.environment) == [.production, .other])
let wp3Ordered = VercelCore.domainGroups([wp3("beta.example.com", branch: "beta"), wp3("dev.example.com", branch: "dev"),
                                          wp3("pagos.example.com", branch: "feature-pagos"),
                                          wp3("staging.example.com", branch: "staging"),
                                          wp3("u.example.com", env: "env_u"), wp3("app.example.com"),
                                          wp3("q.example.com", env: "env_alias"), wp3("m.example.com", env: "env_merge")],
                                         environments: Array(wp3Envs.dropLast()), project: "app", productionBranch: "main")
expect("Vercel groups: order is production, then every staging-like environment or branch (in the staging-names order, an environment before a branch of the same name), then the other branches by name, then other",
       wp3Ordered.map(\.environment) == [.production, .custom(id: "env_merge"), .branch("staging"),
                                         .custom(id: "env_untyped"), .custom(id: "env_alias"),
                                         .branch("dev"), .branch("beta"), .branch("feature-pagos"), .other])
let wp3Late = VercelCore.domainGroups([wp3("app.example.com"), wp3("a.example.com", env: "env_alpha"),
                                       wp3("z.example.com", env: "env_zed"), wp3("s.example.com", branch: "Staging"),
                                       wp3("b.example.com", branch: "beta"), wp3("t.example.com", env: "env_test")],
                                      environments: [VercelCore.CustomEnvironment(id: "env_alpha", slug: "alpha", type: "preview"),
                                                     VercelCore.CustomEnvironment(id: "env_zed", slug: "zed", type: "preview"),
                                                     VercelCore.CustomEnvironment(id: "env_test", slug: "TEST", type: "preview")],
                                      project: "app", productionBranch: "main")
expect("Vercel groups: a branch called staging comes right after production, ahead of any other custom environment; names match case-insensitively",
       wp3Late.map(\.environment) == [.production, .branch("Staging"), .custom(id: "env_test"), .custom(id: "env_alpha"),
                                      .custom(id: "env_zed"), .branch("beta")])
expect("Vercel groups: a branch whose only domain is a -git- alias has no group; production shows even with no domain",
       VercelCore.domainGroups([wp3("app-git-dev-team.vercel.app", branch: "dev")], environments: [], project: "app",
                               productionBranch: "main").map(\.environment) == [.production]
       && VercelCore.domainGroups([], environments: nil, project: "app", productionBranch: nil).first?.primary == nil
       && VercelCore.domainGroups([wp3("dev.example.com", branch: "dev"), wp3("app-git-dev-team.vercel.app", branch: "dev")],
                                  environments: [], project: "app", productionBranch: "main")[1].extras.isEmpty)

let wp3Many = VercelCore.domainGroups([wp3("app.com"), wp3("docs.app.com"), wp3("status.app.com"), wp3("api.app.com"),
                                       wp3("s.app.com", env: "env_merge"), wp3("s2.app.com", env: "env_merge"),
                                       wp3("dev.app.com", branch: "dev"), wp3("staging.app.com", branch: "staging"),
                                       wp3("beta.app.com", branch: "beta"), wp3("beta2.app.com", branch: "beta"),
                                       wp3("pagos.app.com", branch: "feature-pagos")],
                                      environments: [VercelCore.CustomEnvironment(id: "env_merge", slug: "staging")],
                                      project: "app", productionBranch: "main")
let wp3Collapsed = VercelCore.domainRows(wp3Many, expanded: false)
let wp3Expanded = VercelCore.domainRows(wp3Many, expanded: true)
expect("Vercel rows: collapsed shows up to 4 group primaries; open shows at most 3 domains per group and one +N line; hidden counts every domain the closed state hides, +N ones included",
       wp3Many.count == 6 && VercelCore.domainGroupLimit == 4 && VercelCore.domainsPerGroupLimit == 3
       && wp3Collapsed.rows.count == 4 && wp3Collapsed.rows.allSatisfy(\.isPrimary)
       && wp3Collapsed.rows.map { $0.line?.name } == ["app.com", "s.app.com", "staging.app.com", "dev.app.com"]
       && wp3Expanded.rows.map { $0.line?.name ?? "+\($0.more)" }
          == ["app.com", "api.app.com", "docs.app.com", "+1", "s.app.com", "s2.app.com", "staging.app.com", "dev.app.com",
              "beta.app.com", "beta2.app.com", "pagos.app.com"]
       && wp3Collapsed.hidden == 7 && wp3Expanded.hidden == 7 && wp3Collapsed.expandable
       && Set(wp3Expanded.rows.map(\.id)).count == wp3Expanded.rows.count
       && VercelCore.domainRows([], expanded: true).hidden == 0 && !VercelCore.domainRows([], expanded: false).expandable)
let wp3ProductionOnly = VercelCore.domainGroups([wp3("cala.example.com"), wp3("www.cala.example.com"),
                                                 wp3("cala.vercel.app"), wp3("cala-team.vercel.app")],
                                                environments: [], project: "cala", productionBranch: "main")
let wp3NoDomainEnv = VercelCore.domainGroups([wp3("cala.example.com")],
                                             environments: [VercelCore.CustomEnvironment(id: "env_d", slug: "demo")],
                                             project: "cala", productionBranch: "main")
expect("Vercel rows: a production-only project is one Production row with nothing to open; a named environment with no domain is a row of its own",
       wp3ProductionOnly.count == 1 && wp3ProductionOnly[0].extras.isEmpty
       && VercelCore.domainRows(wp3ProductionOnly, expanded: false).rows.count == 1
       && !VercelCore.domainRows(wp3ProductionOnly, expanded: false).expandable
       && VercelCore.domainRows(wp3NoDomainEnv, expanded: false).rows.map { $0.line?.name } == ["cala.example.com", nil]
       && VercelCore.domainRows(wp3NoDomainEnv, expanded: false).rows[1].more == 0)

let wp3ListProject = try vercelDecoder.decode(VercelCore.Project.self, from: Data("""
{"id":"prj_env","name":"app","link":{"type":"github","org":"o","repo":"app","productionBranch":"main"},
 "alias":[{"domain":"app.example.com","environment":"production"},
          {"domain":"dev.example.com","environment":"production","gitBranch":"dev"},
          {"domain":"main.example.com","environment":"preview","gitBranch":"main"},
          {"domain":"app-git-dev-team.vercel.app","environment":"preview","gitBranch":"dev"},
          {"domain":"Staging.example.com.","environment":"production"}],
 "customEnvironments":[{"id":"env_s","slug":"staging","type":"preview","createdAt":1,"updatedAt":2,
                        "domains":[{"name":"staging.example.com","apexName":"example.com","projectId":"prj_env","verified":true}]},
                       {"slug":"no-id"}]}
""".utf8))
let wp3Loaded = VercelCore.Detail(deployments: [], domains: [wp3("loaded.example.com")])
var wp3Failed = VercelCore.Detail(deployments: [], domains: [wp3("loaded.example.com")])
wp3Failed.domainError = .network
expect("Vercel domains source: detail domains win only when the detail loaded them without error and non-empty; otherwise list production, branch aliases and env domains",
       VercelCore.projectDomainEntries(list: wp3ListProject, detail: wp3Loaded).map(\.name) == ["loaded.example.com"]
       && VercelCore.projectDomainEntries(list: wp3ListProject, detail: wp3Failed).map(\.name)
          == ["app.example.com", "main.example.com", "dev.example.com", "staging.example.com"]
       && VercelCore.projectDomainEntries(list: wp3ListProject, detail: .init(deployments: [])).map(\.name)
          == ["app.example.com", "main.example.com", "dev.example.com", "staging.example.com"]
       && VercelCore.projectDomainEntries(list: wp3ListProject, detail: nil).last?.customEnvironmentId == "env_s")
let wp3Hobby2 = try vercelDecoder.decode(VercelCore.Project.self, from: Data("""
{"id":"prj_h","name":"site","alias":[{"domain":"site.com","environment":"production"},
  {"domain":"staging.site.com","environment":"preview","gitBranch":"staging"},
  {"domain":"site-git-staging-me.vercel.app","environment":"preview","gitBranch":"staging"},
  {"domain":"preview-only.site.com","environment":"preview"}]}
""".utf8))
let wp3HobbyGroups = VercelCore.domainGroups(VercelCore.projectDomainEntries(list: wp3Hobby2, detail: nil),
                                             environments: wp3Hobby2.customEnvironments, project: "site",
                                             productionBranch: wp3Hobby2.productionBranch)
expect("Vercel list fallback: a Hobby staging branch alias shows before the detail loads; -git- and branchless preview aliases do not",
       wp3Hobby2.domains == ["site.com"] && wp3Hobby2.branchEntries.map(\.name) == ["staging.site.com"]
       && wp3HobbyGroups.map(\.environment) == [.production, .branch("staging")]
       && wp3HobbyGroups[1].primary?.name == "staging.site.com")
let customGitBranch = try vercelDecoder.decode(VercelCore.Project.self, from: Data("""
{"id":"prj_custom","name":"site","alias":[
  {"domain":"my-git-tools.example.com","gitBranch":"staging"},
  {"domain":"site-git-staging-me.vercel.app","gitBranch":"staging"}]}
""".utf8))
expect("Vercel list fallback: -git- in a custom branch name is kept",
       customGitBranch.branchEntries.map(\.name) == ["my-git-tools.example.com"])
expect("Vercel list fallback: a production environment's domain is eligible as primary",
       VercelCore.primaryDomain([wp3("live.example.com", env: "env_p"), wp3("a.example.com", env: "env_empty")],
                                project: "site", productionBranch: nil, environments: [wp3ProdEnv, wp3Envs[5]])?.name
       == "live.example.com")
let wp3Bare = try vercelDecoder.decode(VercelCore.Project.self, from: Data("""
{"id":"prj_bare","name":"bare","alias":[{"domain":"bare.example.com","environment":"production"}]}
""".utf8))
let wp3EmptyEnvs = try vercelDecoder.decode(VercelCore.Project.self, from: Data("""
{"id":"prj_none","name":"none","customEnvironments":[]}
""".utf8))
expect("Vercel decode: /v10 project reads customEnvironments (nil when absent, [] when empty), alias gitBranch; branch aliases and custom-env domain names are not production domainEntries",
       wp3Bare.customEnvironments == nil && wp3EmptyEnvs.customEnvironments == []
       && wp3ListProject.customEnvironments?.map(\.slug) == ["staging"]
       && wp3ListProject.customEnvironments?.first?.domains.first?.customEnvironmentId == "env_s"
       && wp3ListProject.domains == ["app.example.com", "main.example.com"]
       && wp3ListProject.branchEntries.map(\.name) == ["dev.example.com"])
let wp3EnvPage = try vercelDecoder.decode(VercelCore.Page<VercelCore.CustomEnvironment>.self, from: Data("""
{"accountLimit":{"total":1},"environments":[
  {"id":"env_1","slug":"staging","type":"preview","createdAt":1,"updatedAt":2,
   "branchMatcher":{"type":"equals","pattern":"staging"},"currentDeploymentAliases":["app-env-staging.vercel.app"],
   "domains":[{"name":"staging.example.com","verified":false},{"verified":true}]},
  {"id":"env_2","slug":"feature","type":"preview","createdAt":1,"updatedAt":2,"branchMatcher":{"type":"startsWith","pattern":"feat/"}},
  {"id":"env_3","slug":"odd","branchMatcher":"weird","currentDeploymentAliases":42}
]}
""".utf8))
expect("Vercel decode: custom-environments response decodes through Page<CustomEnvironment> (environments key, accountLimit ignored, branchMatcher equals → pattern, an item with an odd branchMatcher still decodes)",
       wp3EnvPage.items.map(\.id) == ["env_1", "env_2", "env_3"]
       && wp3EnvPage.items.map(\.branchPattern) == ["staging", nil, nil]
       && wp3EnvPage.items[2].aliases.isEmpty && wp3EnvPage.items[2].type == nil
       && wp3EnvPage.items.first?.branchPattern == "staging"
       && wp3EnvPage.items.first?.domains == [WP3Entry(name: "staging.example.com", verified: false, customEnvironmentId: "env_1")]
       && wp3EnvPage.items.first?.aliases == ["app-env-staging.vercel.app"]
       && (try? vercelDecoder.decode(VercelCore.CustomEnvironment.self, from: Data(#"{"slug":"no-id"}"#.utf8))) == nil)
let wp3Hobby = VercelCore.Group(teamID: "team_h", slug: "h", name: "H", plan: "hobby", projects: [])
expect("Vercel reads custom environments only for team projects off Hobby whose list lacked them",
       VercelCore.readsCustomEnvironments(project: wp3Bare, teamID: "team_1", plan: "pro")
       && VercelCore.readsCustomEnvironments(project: wp3Bare, teamID: "team_1", plan: nil)
       && !VercelCore.readsCustomEnvironments(project: wp3Bare, teamID: wp3Hobby.teamID, plan: wp3Hobby.plan)
       && !VercelCore.readsCustomEnvironments(project: wp3Bare, teamID: "team_1", plan: "Hobby")
       && !VercelCore.readsCustomEnvironments(project: wp3Bare, teamID: nil, plan: "pro")
       && !VercelCore.readsCustomEnvironments(project: wp3EmptyEnvs, teamID: "team_1", plan: "pro")
       && !VercelCore.readsCustomEnvironments(project: wp3ListProject, teamID: "team_1", plan: "enterprise"))
expect("Vercel compactDomain keeps the first label and the registrable domain, eliding the middle labels",
       VercelCore.compactDomain("preview.docs.example.com", maxCharacters: 16) == "preview…example.com"
       && VercelCore.compactDomain("cala.example.com", maxCharacters: 28) == "cala.example.com"
       && VercelCore.compactDomain("a-very-long-name-for-a-domain.com", maxCharacters: 10) == "a-very-long-name-for-a-domain.com"
       && VercelCore.compactDomain("cala.docs.example.com", maxCharacters: 18) == "cala…example.com"
       && VercelCore.compactDomain("a.b.c.example.com", maxCharacters: 16) == "a…c.example.com"
       && VercelCore.compactDomain("a.b.c.example.com", maxCharacters: 30) == "a.b.c.example.com")
expect("Vercel compactDomain shortens a long first label at a hyphen and never cuts mid-word",
       VercelCore.compactDomain("portal-de-clientes-y-proveedores.example.com", maxCharacters: 31) == "portal…proveedores.example.com"
       && VercelCore.compactDomain("portal-de-clientes-y-proveedores.example.com", maxCharacters: 30) == "portal…proveedores.example.com"
       && VercelCore.compactDomain("portal-de-clientes-y-proveedores.example.com", maxCharacters: 22) == "portal…proveedores.example.com"
       && VercelCore.compactDomain("internacionalizacion.example.com", maxCharacters: 20) == "internacionalizacion…example.com"
       && !VercelCore.compactDomain("portal-de-clientes-y-proveedores.example.com", maxCharacters: 12).hasPrefix("…")
       && VercelCore.compactDomain("portal-de-clientes-y-proveedores.example.com", maxCharacters: 12).hasPrefix("portal"))
let wp3Portal = "portal-de-clientes-y-proveedores.example.com"
let wp3PortalStaging = "portal-de-clientes-y-proveedores-staging.example.com"
expect("Vercel compactDomain keeps the leading words and the last word of a long first label",
       VercelCore.compactDomain(wp3Portal, maxCharacters: 32) == "portal…proveedores.example.com"
       && VercelCore.compactDomain(wp3PortalStaging, maxCharacters: 32) == "portal-de…staging.example.com"
       && VercelCore.compactDomain(wp3Portal, maxCharacters: 38) == "portal-de…proveedores.example.com"
       && VercelCore.compactDomain(wp3Portal, maxCharacters: 26) == "portal…proveedores.example.com"
       && (10...60).allSatisfy { VercelCore.compactDomain(wp3Portal, maxCharacters: $0).contains("proveedores") })
expect("Vercel compactDomains: sibling domains stay distinct at every limit (the 16d pair)",
       (8...60).allSatisfy { width in
           let forms = VercelCore.compactDomains([wp3Portal, wp3PortalStaging], maxCharacters: width)
           return forms[0] != forms[1]
               && forms.allSatisfy { !$0.hasPrefix("…") && !$0.contains("…-") && !$0.contains("-…") }
       }
       && VercelCore.compactDomains(["a.example.com", "b.example.com"], maxCharacters: 40) == ["a.example.com", "b.example.com"]
       && VercelCore.compactDomains([wp3Portal, wp3Portal], maxCharacters: 32) == ["portal…proveedores.example.com",
                                                                                   "portal…proveedores.example.com"])
let wp3BranchLabels = VercelCore.groupLabels(VercelCore.domainGroups(
    [wp3("a.example.com", branch: "release/preparacion-trimestral"), wp3("b.example.com", branch: "release/preparacion-anual"),
     wp3("c.example.com", branch: "feature/nuevo-panel-de-facturacion"), wp3("x.example.com")],
    environments: [], project: "x", productionBranch: "main"))
expect("Vercel groupLabels: each group shows its own full branch name",
       wp3BranchLabels == [nil, "feature/nuevo-panel-de-facturacion", "release/preparacion-anual", "release/preparacion-trimestral"]
       && VercelCore.groupLabels(VercelCore.domainGroups([wp3("a.example.com", branch: "release/uno")], environments: [],
                                                         project: "x", productionBranch: nil)) == [nil, "release/uno"])
let wp3SameName = VercelCore.domainGroups(
    [wp3("staging.example.com", env: "env_s"), wp3("preprod.example.com", branch: "staging"), wp3("x.example.com")],
    environments: [.init(id: "env_s", slug: "staging", type: "preview", branchPattern: "staging")],
    project: "x", productionBranch: "main")
let wp3SameLabels = VercelCore.groupLabels(wp3SameName, branchPrefix: "rama ")
expect("Vercel groupLabels: a branch named like a custom environment never shares its label",
       wp3SameLabels == [nil, "staging", "rama staging"] && Set(wp3SameLabels.compactMap { $0 }).count == 2)
func wp3Permutations<T>(_ items: [T]) -> [[T]] {
    guard items.count > 1 else { return [items] }
    return items.indices.flatMap { index -> [[T]] in
        var rest = items
        let item = rest.remove(at: index)
        return wp3Permutations(rest).map { [item] + $0 }
    }
}
let wp3Set = [wp2Entry("x.com", "www.x.com"), wp2Entry("www.x.com"), wp2Entry("old.com", "x.com"),
              wp2Entry("x.vercel.app"), wp2Entry("docs.x.com")]
let wp3Results = wp3Permutations(wp3Set).map { entries -> [String] in
    let lines = VercelCore.domainLines(entries, project: "x")
    return [lines?.primary.name ?? "", lines?.primary.twin ?? ""] + (lines?.extras.map(\.name) ?? [])
}
expect("Vercel domain: every permutation of a www twin, a redirect, vercel.app and a custom set gives the same lines",
       wp3Results.count == 120 && Set(wp3Results.map { $0.joined(separator: ",") }).count == 1
       && wp3Results[0] == ["x.com", "www.x.com", "docs.x.com", "old.com"])
let wp3UnverifiedCustom = [wp2Entry("cala.example.com", verified: false), wp2Entry("cala.vercel.app", verified: true)]
expect("Vercel domain: a custom domain beats vercel.app even while unverified, and the list row and Visit agree",
       wp2Primary(wp3UnverifiedCustom) == "cala.example.com"
       && wp2Line(wp3UnverifiedCustom)?.verified == false
       && VercelCore.domainGroups(wp3UnverifiedCustom, environments: nil, project: "cala", productionBranch: nil)
          .first?.primary?.name == wp2Primary(wp3UnverifiedCustom))
let wp3ListOnly = try vercelDecoder.decode(VercelCore.Project.self, from: Data("""
{"id":"prj_l","name":"cala","alias":[{"domain":"cala.example.com","environment":"production"}]}
""".utf8))
expect("Vercel list row: list domains decide; a loaded detail never changes the row when the list has a production domain",
       VercelCore.primaryDomain(VercelCore.projectDomainEntries(list: wp3ListOnly, detail: nil), project: "cala",
                                productionBranch: nil)?.name == "cala.example.com"
       && VercelCore.projectDomainEntries(list: wp3ListOnly, detail: nil).map(\.name) == ["cala.example.com"])
expect("Vercel side reads: a rate limit or another failure is recorded for the domains and environments; a rejected token still fails",
       VercelCore.sideReadProblem(VercelCore.RateLimit(retryAt: Date(timeIntervalSince1970: 5)))
          == .rateLimited(Date(timeIntervalSince1970: 5))
       && VercelCore.sideReadProblem(ProjectsProblem.network) == .network
       && VercelCore.sideReadProblem(ProjectsProblem.invalidToken) == nil)
let wp3LossyEnvs = try vercelDecoder.decode(VercelCore.Page<VercelCore.Lossy<VercelCore.CustomEnvironment>>.self, from: Data("""
{"environments":[{"id":"env_1","slug":"staging"},{"slug":"broken"},{"id":"env_2","slug":"qa","type":7}]}
""".utf8)).items.compactMap(\.value)
expect("Vercel decode: one bad custom environment does not blank the others",
       wp3LossyEnvs.map(\.slug) == ["staging", "qa"] && wp3LossyEnvs[1].type == "7"
       && wp3ListProject.customEnvironments?.map(\.slug) == ["staging"])
expect("Vercel clip cuts at a separator with an ellipsis, never mid-word",
       VercelCore.clip("Update the onboarding copy for teams", maxCharacters: 20, at: [" "]) == "Update the…"
       && VercelCore.clip("feature/very-long-branch-name", maxCharacters: 16, at: ["/", "-", "_"]) == "feature/very…"
       && VercelCore.clip("short", maxCharacters: 20, at: [" "]) == "short"
       && VercelCore.clip("unbreakablewordthatislong", maxCharacters: 10, at: [" "]) == "unbreakablewordthatislong")

let wp2Projects = try vercelDecoder.decode([VercelCore.Project].self, from: Data("""
[{"id":"prj_mixed","name":"mixed",
  "latestDeployments":[{"id":"new_preview","target":null,"readyState":"ERROR","createdAt":1794917900000},
                       {"id":"old_prod","target":"production","readyState":"READY","createdAt":1794917700000}]},
 {"id":"prj_preview","name":"preview-only",
  "latestDeployments":[{"id":"only_preview","target":"preview","readyState":"READY","createdAt":1794917800000}]},
 {"id":"prj_none","name":"none"}]
""".utf8))
let wp2Statuses = wp2Projects.map(VercelCore.rowStatus)
expect("Vercel rowStatus: production beats a newer preview; preview-only shows the preview; none shows none",
       wp2Statuses[0] == .init(kind: .production, state: .ready, date: Date(timeIntervalSince1970: 1_794_917_700))
       && wp2Statuses[1] == .init(kind: .preview, state: .ready, date: Date(timeIntervalSince1970: 1_794_917_800))
       && wp2Statuses[2] == .init(kind: .none, state: nil, date: nil)
       && wp2Projects[0].latestDeployment?.id == "new_preview")

let wp2Deployments = try vercelDecoder.decode([VercelCore.Deployment].self, from: Data("""
[\((0..<10).map { "{\"uid\":\"d\($0)\",\"readyState\":\"READY\"}" }.joined(separator: ","))]
""".utf8))
expect("Vercel recentDeployments keeps the first five in API order",
       VercelCore.recentDeploymentLimit == 5
       && VercelCore.recentDeployments(wp2Deployments).map(\.id) == ["d0", "d1", "d2", "d3", "d4"]
       && VercelCore.recentDeployments(Array(wp2Deployments.prefix(3))).map(\.id) == ["d0", "d1", "d2"])
let wp2Inspected = try vercelDecoder.decode([VercelCore.Deployment].self, from: Data("""
[{"uid":"a","url":"cala-a.vercel.app","inspectorUrl":"https://vercel.com/team/cala/a"},
 {"uid":"b","url":"cala-b.vercel.app"}, {"uid":"c"}]
""".utf8))
expect("Vercel deployments open the inspector, else the deployment URL",
       wp2Inspected[0].inspectorURL?.absoluteString == "https://vercel.com/team/cala/a"
       && wp2Inspected[0].openURL == wp2Inspected[0].inspectorURL
       && wp2Inspected[1].inspectorURL == nil && wp2Inspected[1].openURL?.absoluteString == "https://cala-b.vercel.app"
       && wp2Inspected[2].openURL == nil)
let wp2Group = VercelCore.Group(teamID: "team_1", slug: "team", name: "Team", plan: "pro", projects: [wp2Projects[0]])
let wp2CalaProject = try vercelDecoder.decode(VercelCore.Project.self, from: Data("{\"id\":\"prj_cala\",\"name\":\"cala\"}".utf8))
expect("Vercel deploymentsURL points at the project's deployments page",
       wp2Group.deploymentsURL(wp2CalaProject, username: nil)?.absoluteString == "https://vercel.com/team/cala/deployments")
expect("Vercel domainsURL points at the project's Domains settings",
       wp2Group.domainsURL(wp2CalaProject, username: nil)?.absoluteString == "https://vercel.com/team/cala/settings/domains"
       && VercelCore.Group(teamID: nil, slug: nil, name: nil, plan: nil, projects: [])
          .domainsURL(wp2CalaProject, username: "sam")?.absoluteString == "https://vercel.com/sam/cala/settings/domains")
expect("Vercel frameworkName maps known slugs and passes others through",
       VercelCore.frameworkName("nextjs") == "Next.js" && VercelCore.frameworkName("sveltekit-1") == "SvelteKit"
       && VercelCore.frameworkName("docusaurus-2") == "Docusaurus" && VercelCore.frameworkName("create-react-app") == "Create React App"
       && VercelCore.frameworkName("vue") == "Vue.js" && VercelCore.frameworkName("nuxtjs") == "Nuxt"
       && VercelCore.frameworkName("brandnew") == "brandnew" && VercelCore.frameworkName(nil) == nil
       && VercelCore.frameworkName("") == nil)

func wp2Meter(_ spent: String, currency: String = "USD") -> VercelBilling.Meter? {
    VercelBilling.meter(spent: Decimal(string: spent)!, currency: currency)
}
func wp2Close(_ a: Double?, _ b: Double) -> Bool { a.map { abs($0 - b) < 1e-9 } ?? false }
expect("Vercel meter: zero spend is normal with the whole credit left",
       wp2Close(wp2Meter("0")?.fraction, 0) && wp2Meter("0")?.level == .normal
       && wp2Meter("0")?.remaining == 20 && wp2Meter("0")?.over == 0)
expect("Vercel meter: $3.56 is 17.8% and normal",
       wp2Close(wp2Meter("3.56")?.fraction, 0.178) && wp2Meter("3.56")?.level == .normal
       && wp2Meter("3.56")?.remaining == Decimal(string: "16.44"))
expect("Vercel meter: the credit position is 1 until the spend goes over, then credit / spend",
       wp2Close(wp2Meter("3.56")?.creditPosition, 1) && wp2Close(wp2Meter("20")?.creditPosition, 1)
       && wp2Close(wp2Meter("30.25")?.creditPosition, 20 / 30.25) && wp2Close(wp2Meter("40")?.creditPosition, 0.5))
expect("Vercel meter: 75% is high", wp2Close(wp2Meter("15")?.fraction, 0.75) && wp2Meter("15")?.level == .high)
expect("Vercel meter: the whole credit is high, not over",
       wp2Close(wp2Meter("20")?.fraction, 1) && wp2Meter("20")?.level == .high
       && wp2Meter("20")?.remaining == 0 && wp2Meter("20")?.over == 0)
expect("Vercel meter: past the credit is over, with a full bar",
       wp2Close(wp2Meter("30.25")?.fraction, 1) && wp2Meter("30.25")?.level == .over
       && wp2Meter("30.25")?.remaining == 0 && wp2Meter("30.25")?.over == Decimal(string: "10.25"))
expect("Vercel meter: a negative spend counts as zero",
       wp2Close(wp2Meter("-2")?.fraction, 0) && wp2Meter("-2")?.level == .normal && wp2Meter("-2")?.remaining == 20)
expect("Vercel meter: another currency or no credit gives no meter",
       wp2Meter("5", currency: "EUR") == nil && VercelBilling.meter(spent: 5, currency: "USD", credit: 0) == nil)
let wp2Summary = VercelBilling.Summary(cycleStart: .distantPast, cycleEnd: .distantFuture, dataThrough: Date(),
                                       currency: "USD", spent: Decimal(string: "3.56")!, appliedCredits: nil, services: [])
expect("Vercel meter: Summary.meter equals the function", wp2Summary.meter == wp2Meter("3.56"))

let wp2Hobby = VercelCore.Group(teamID: "team_hobby", slug: "hobby", name: "Hobby", plan: "hobby", projects: [wp2Projects[1]])
let wp2Directory = VercelCore.Directory(account: .init(id: "u", username: "sam", defaultTeamId: nil), groups: [wp2Group, wp2Hobby])
expect("Vercel route: a present project and a Pro team resolve",
       VercelCore.Route.project(id: "prj_mixed").resolved(in: wp2Directory) == .project(id: "prj_mixed")
       && VercelCore.Route.project(id: "prj_preview").resolved(in: wp2Directory) == .project(id: "prj_preview")
       && VercelCore.Route.usage(teamID: "team_1").resolved(in: wp2Directory) == .usage(teamID: "team_1"))
expect("Vercel route: a gone project, a Hobby team or no directory resolve to nil",
       VercelCore.Route.project(id: "prj_gone").resolved(in: wp2Directory) == nil
       && VercelCore.Route.usage(teamID: "team_hobby").resolved(in: wp2Directory) == nil
       && VercelCore.Route.project(id: "prj_mixed").resolved(in: nil) == nil)
expect("Vercel route: projectID only for a project",
       VercelCore.Route.project(id: "p").projectID == "p" && VercelCore.Route.usage(teamID: "t").projectID == nil)

// MARK: Project icons

let initialCases: [(String, String)] = [
    ("cala-web", "CW"), ("PandaTrack", "PT"), ("OP-Character-Dex", "OC"), ("cala", "Ca"), ("fixture/cala", "Ca"),
    ("inventario", "In"), ("über-app", "ÜA"), ("__", "#"), ("🚀", "🚀"), ("tienda_api", "TA"), ("v2-site", "VS"), ("x", "X")
]
expect("Icons: initials take two words' first letters, or a single word's first two letters",
       initialCases.allSatisfy { ProjectIconCore.initials($0.0) == $0.1 })
let hexAvatar = "0123456789abcdef0123456789abcdef01234567"
expect("Icons: avatarKey takes a hash and rejects empty, path-like or long values",
       ProjectIconCore.avatarKey(hexAvatar) == hexAvatar && ProjectIconCore.avatarKey(hexAvatar.uppercased()) != nil
       && ProjectIconCore.avatarKey(" \(hexAvatar) ") == hexAvatar
       && [nil, "", "  ", "../x", "a?b", "a/b", String(repeating: "a", count: 129)].allSatisfy { ProjectIconCore.avatarKey($0) == nil })
func iconLink(_ id: String, team: String? = "team_xyz", name: String = "p", repo: String? = nil,
              avatar: String? = "abc", hasAvatar: Bool = true) -> ProjectIconCore.Link {
    ProjectIconCore.Link(projectID: id, teamID: team, name: name, repoID: repo, avatar: avatar, hasAvatar: hasAvatar)
}
expect("Icons: avatarURL uses the projectId and teamId route",
       ProjectIconCore.avatarURL(iconLink("prj_abc"))?.absoluteString
       == "https://vercel.com/api/www/avatar?projectId=prj_abc&teamId=team_xyz&s=64")
expect("Icons: avatarURL is nil without a valid team, project or avatar",
       ProjectIconCore.avatarURL(iconLink("prj_abc", team: nil)) == nil
       && ProjectIconCore.avatarURL(iconLink("prj_abc", team: "usr_1")) == nil
       && ProjectIconCore.avatarURL(iconLink("prj_abc", team: "team_&s=1")) == nil
       && ProjectIconCore.avatarURL(iconLink("prj_a/b")) == nil
       && ProjectIconCore.avatarURL(iconLink("prj_abc", avatar: nil)) == nil)
expect("Icons: teamID prefers the team scope, then a team account",
       ProjectIconCore.teamID(scope: "team_a", accountID: "x") == "team_a"
       && ProjectIconCore.teamID(scope: nil, accountID: "team_b") == "team_b"
       && ProjectIconCore.teamID(scope: nil, accountID: "usr_1") == nil)
let dashedTriangle = """
<svg width="20" height="20" viewBox="0 0 20 20" fill="none" xmlns="http://www.w3.org/2000/svg">
<path fill-rule="evenodd" clip-rule="evenodd" d="M10 4L16 15H4L10 4Z" stroke="#666666" stroke-dasharray="2 2"/>
</svg>
"""
let generatedPattern = """
<svg width="64" height="64" xmlns="http://www.w3.org/2000/svg" shape-rendering="crispEdges">
<rect width="64" height="64" fill="#00714f"/>
<path fill="none" stroke="#00e2b7" transform="translate(0,1)scale(2)" d="M0 0h1m1 0h1"/>
"""
expect("Icons: Vercel's placeholders are detected, real logos are not",
       ProjectIconCore.isVercelPlaceholder(Data(dashedTriangle.utf8))
       && ProjectIconCore.isVercelPlaceholder(Data(generatedPattern.utf8))
       && !ProjectIconCore.isVercelPlaceholder(Data(#"<svg viewBox="0 0 32 32"><circle r="9" cx="16" cy="16"/></svg>"#.utf8))
       && !ProjectIconCore.isVercelPlaceholder(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])))

let iconProjects = try JSONDecoder().decode(VercelCore.Page<VercelCore.Project>.self, from: Data("""
[{"id":"prj_gh","name":"cala","avatar":"\(hexAvatar)","link":{"type":"github","org":"Fixture","repo":"Cala"}},
 {"id":"prj_gl","name":"lab","avatar":null,"link":{"type":"gitlab","projectNamespace":"fixture","projectName":"cala"}},
 {"id":"prj_num","name":"num","avatar":42},
 {"id":"prj_none","name":"none"}]
""".utf8)).items
expect("Icons: VercelCore.Project reads avatar and a GitHub repoID",
       iconProjects.count == 4 && iconProjects[0].avatar == hexAvatar && iconProjects[0].repoID == "fixture/cala"
       && iconProjects[1].repoID == nil && iconProjects[1].avatar == nil
       && iconProjects[2].avatar == nil && iconProjects[3].avatar == nil && iconProjects[3].repoID == nil)
let iconList = try ProjectsCore.vercelProjects(Data("""
{"projects":[{"id":"prj_a","name":"cala","avatar":"\(hexAvatar)","accountId":"team_a"},
             {"id":"prj_b","name":null,"avatar":null},
             {"id":"prj_c","name":7,"avatar":8,"accountId":9}],"pagination":null}
""".utf8))
expect("Icons: VercelProjects.Project reads name, avatar and accountId without failing on bad values",
       iconList.projects.count == 3 && iconList.projects[0].name == "cala" && iconList.projects[0].avatar == hexAvatar
       && iconList.projects[0].accountId == "team_a"
       && iconList.projects[1].name == nil && iconList.projects[1].avatar == nil && iconList.projects[1].accountId == nil
       && iconList.projects[2].name == nil && iconList.projects[2].avatar == nil && iconList.projects[2].accountId == nil)

let linkSet: [ProjectIconCore.Link] = [
    iconLink("prj_b", name: "other", repo: "fixture/cala", avatar: "newer"),
    iconLink("prj_z", name: "cala", repo: "fixture/cala", avatar: nil),
    iconLink("prj_web", name: "cala-web", avatar: "w")
]
let linkMap = Dictionary(uniqueKeysWithValues: linkSet.map { ($0.projectID, $0) })
expect("Icons: a repo key matches its link regardless of case, and the same-name project wins",
       ProjectIconCore.linkedProject(forKey: "Fixture/Cala", links: linkMap)?.projectID == "prj_z")
let noSameName = [
    iconLink("prj_d", name: "x", repo: "fixture/app", avatar: nil),
    iconLink("prj_c", name: "y", repo: "fixture/app", avatar: "1"),
    iconLink("prj_e", name: "z", repo: "fixture/app", avatar: "2")
]
let forward = Dictionary(uniqueKeysWithValues: noSameName.map { ($0.projectID, $0) })
let backward = Dictionary(uniqueKeysWithValues: noSameName.reversed().map { ($0.projectID, $0) })
expect("Icons: without a same-name project the smallest id with an avatar wins, in any order",
       ProjectIconCore.linkedProject(forKey: "fixture/app", links: forward)?.projectID == "prj_c"
       && ProjectIconCore.linkedProject(forKey: "fixture/app", links: backward)?.projectID == "prj_c")
let sharedName = Dictionary(uniqueKeysWithValues: [iconLink("prj_x1", name: "web"), iconLink("prj_x2", name: "web")]
    .map { ($0.projectID, $0) })
expect("Icons: a name two projects share matches neither",
       ProjectIconCore.linkedProject(forKey: "web", links: sharedName) == nil)
expect("Icons: a plain key matches by project name; an unknown key matches nothing",
       ProjectIconCore.linkedProject(forKey: "cala-web", links: linkMap)?.projectID == "prj_web"
       && ProjectIconCore.linkedProject(forKey: "fixture/unknown", links: linkMap) == nil
       && ProjectIconCore.linkedProject(forKey: "unknown", links: linkMap) == nil)

let mergeBase: [String: ProjectIconCore.Link] = [
    "prj_1": iconLink("prj_1", team: "team_a", avatar: "old"),
    "prj_2": iconLink("prj_2", team: "team_a"),
    "prj_3": iconLink("prj_3", team: "team_b"),
    "prj_4": iconLink("prj_4", team: "team_c")
]
let mergedComplete = ProjectIconCore.merge(mergeBase, update: [iconLink("prj_1", team: "team_a", avatar: "new"),
                                                               iconLink("prj_3", team: "team_b")],
                                           completeTeams: ["team_a"])
expect("Icons: merge upserts, drops what a complete team no longer lists, keeps the rest",
       mergedComplete["prj_1"]?.avatar == "new" && mergedComplete["prj_2"] == nil
       && mergedComplete["prj_3"] != nil && mergedComplete["prj_4"] != nil)
let mergedPartial = ProjectIconCore.merge(mergeBase, update: [iconLink("prj_1", team: "team_a", avatar: "new")], completeTeams: [])
expect("Icons: an incomplete read removes nothing", mergedPartial.count == 4 && mergedPartial["prj_1"]?.avatar == "new")

let storedWithAvatar = ["prj_1": iconLink("prj_1", team: "team_a", name: "cala", avatar: "keep")]
let v9Partial = try ProjectsCore.vercelProjects(Data(#"{"projects":[{"id":"prj_1"}],"pagination":null}"#.utf8))
    .projects[0].iconLink(team: "team_a")
let mergedPartialFields = ProjectIconCore.merge(storedWithAvatar, update: [v9Partial], completeTeams: ["team_a"])
expect("Icons: a /v9 read without avatar or name keeps the stored ones",
       !v9Partial.hasAvatar && !v9Partial.hasName && mergedPartialFields["prj_1"]?.avatar == "keep"
       && mergedPartialFields["prj_1"]?.name == "cala")
let v9Null = try ProjectsCore.vercelProjects(Data(#"{"projects":[{"id":"prj_1","name":"cala","avatar":null}],"pagination":null}"#.utf8))
    .projects[0].iconLink(team: "team_a")
expect("Icons: a /v9 read with avatar null does clear it",
       ProjectIconCore.merge(storedWithAvatar, update: [v9Null], completeTeams: [])["prj_1"]?.avatar == nil)
let oldRepo = ["prj_1": iconLink("prj_1", team: "team_a", repo: "fixture/old", avatar: "keep")]
let repoValues = ["", #","link":null"#, #","link":{"type":"gitlab"}"#,
                  #","link":{"type":"github","org":"fixture","repo":"new"}"#]
for (index, field) in repoValues.enumerated() {
    let project = #"{"id":"prj_1"\#(field)}"#
    let v9 = try ProjectsCore.vercelProjects(Data(#"{"projects":[\#(project)]}"#.utf8))
        .projects[0].iconLink(team: "team_a")
    let v10 = try JSONDecoder().decode(VercelCore.Project.self, from: Data(project.utf8)).iconLink(teamID: "team_a")
    let expected: String? = index == 3 ? "fixture/new" : nil
    expect("Icons: repository updates honour field presence in both lists (case \(index))",
           v9.merged(over: oldRepo["prj_1"]).repoID == (index == 0 ? "fixture/old" : expected)
           && v10.merged(over: oldRepo["prj_1"]).repoID == expected)
}
let storedLinkJSON = #"{"projectID":"prj_1","teamID":"team_a","name":"cala","repoID":"fixture/old","avatar":"keep","hasName":true,"hasAvatar":true}"#
let legacyLink = try JSONDecoder().decode(ProjectIconCore.Link.self, from: Data(storedLinkJSON.utf8))
let encodedLink = try JSONSerialization.jsonObject(with: JSONEncoder().encode(legacyLink)) as? [String: Any]
expect("Icons: existing saved links decode and keep the same fields",
       legacyLink.repoID == "fixture/old" && encodedLink?["hasRepository"] == nil)

let feederJSON = #"{"id":"prj_same","name":"cala","avatar":"\#(hexAvatar)","link":{"type":"github","org":"Fixture","repo":"Cala"}}"#
let fromV10 = try JSONDecoder().decode(VercelCore.Page<VercelCore.Project>.self, from: Data("[\(feederJSON)]".utf8))
    .items[0].iconLink(teamID: "team_a")
let fromV9 = try ProjectsCore.vercelProjects(Data(#"{"projects":[\#(feederJSON)],"pagination":null}"#.utf8))
    .projects[0].iconLink(team: "team_a")
expect("Icons: both feeders give the same link for the same project", fromV10 == fromV9 && fromV10.repoID == "fixture/cala")
let mergedKnown = ProjectIconCore.merge(mergeBase, update: [iconLink("prj_1", team: "team_a")], completeTeams: [],
                                        knownTeams: ["team_a", "team_b", ""])
expect("Icons: with the full teams list, links of a team that is gone are dropped",
       mergedKnown["prj_4"] == nil && mergedKnown["prj_3"] != nil && mergedKnown["prj_2"] != nil)

let applyLinks = ["prj_1": iconLink("prj_1", avatar: "a1")]
expect("Icons: a fetch applies only to the same avatar, generation and project",
       ProjectIconCore.shouldApply(fetched: ("prj_1", "a1", 3), current: applyLinks, generation: 3)
       && !ProjectIconCore.shouldApply(fetched: ("prj_1", "a0", 3), current: applyLinks, generation: 3)
       && !ProjectIconCore.shouldApply(fetched: ("prj_1", "a1", 2), current: applyLinks, generation: 3)
       && !ProjectIconCore.shouldApply(fetched: ("prj_1", "a1", 3), current: [:], generation: 3))

func iconBuffer(_ pixel: (Int, Int) -> (UInt8, UInt8, UInt8, UInt8)) -> [UInt8] {
    var buffer = [UInt8](repeating: 0, count: 64 * 64 * 4)
    for y in 0..<64 {
        for x in 0..<64 {
            let (r, g, b, a) = pixel(x, y)
            buffer[(y * 64 + x) * 4 ..< (y * 64 + x) * 4 + 4] = [r, g, b, a][...]
        }
    }
    return buffer
}
let blankTraits = ProjectIconCore.traits(rgba: iconBuffer { _, _ in (0, 0, 0, 0) }, side: 64, sourcePixels: 64)
expect("Icons: a blank image is not usable", !ProjectIconCore.isUsable(blankTraits))
let squareBuffer = iconBuffer { _, _ in (11, 122, 85, 255) }
let square32 = ProjectIconCore.traits(rgba: squareBuffer, side: 64, sourcePixels: 32)
let square16 = ProjectIconCore.traits(rgba: squareBuffer, side: 64, sourcePixels: 16)
expect("Icons: an opaque square fills the tile from 32 px, but a 16 px one sits on a plate at 16 pt (about 70 %)",
       ProjectIconCore.plate(for: square32, dark: false) == .fullBleed
       && ProjectIconCore.plate(for: square16, dark: false) == .neutral && ProjectIconCore.glyphSide(for: square16) == 16
       && ProjectIconCore.glyphSide(for: square32) == 16)
let rounded = ProjectIconCore.traits(rgba: iconBuffer { x, y in
    let dx = Double(max(0, max(14 - x, x - 49)))
    let dy = Double(max(0, max(14 - y, y - 49)))
    return dx * dx + dy * dy <= 14 * 14 ? (200, 40, 40, 255) : (0, 0, 0, 0)
}, side: 64, sourcePixels: 64)
expect("Icons: a rounded square with transparent extreme corners still fills the tile",
       rounded.filledCorners && ProjectIconCore.plate(for: rounded, dark: true) == .fullBleed)
func triangle(_ value: UInt8) -> [UInt8] {
    iconBuffer { x, y in (y >= 12 && y <= 52 && abs(x - 32) <= (y - 12) / 2) ? (value, value, value, 255) : (0, 0, 0, 0) }
}
let blackGlyph = ProjectIconCore.traits(rgba: triangle(0), side: 64, sourcePixels: 64)
let whiteGlyph = ProjectIconCore.traits(rgba: triangle(255), side: 64, sourcePixels: 64)
expect("Icons: a dark glyph sits on the card in light mode and on a light plate in dark mode",
       ProjectIconCore.isUsable(blackGlyph) && !blackGlyph.filledCorners
       && ProjectIconCore.plate(for: blackGlyph, dark: false) == .neutral
       && ProjectIconCore.plate(for: blackGlyph, dark: true) == .light)
expect("Icons: a white glyph sits on a dark plate in light mode",
       ProjectIconCore.plate(for: whiteGlyph, dark: false) == .dark && ProjectIconCore.plate(for: whiteGlyph, dark: true) == .neutral)
expect("Icons: retries wait an hour, then a day",
       ProjectIconCore.retryDelay(failures: 1) == 3_600 && ProjectIconCore.retryDelay(failures: 2) == 86_400
       && ProjectIconCore.retryDelay(failures: 5) == 86_400)
