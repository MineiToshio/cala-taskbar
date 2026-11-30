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

let githubJSON = """
{
  "data": {
    "viewer": {"login":"sam","repositories":{"nodes":[
      {"name":"Cala","nameWithOwner":"sam/Cala","url":"https://github.com/sam/Cala","isPrivate":true,"pushedAt":"2026-11-29T09:00:00Z",
        "defaultBranchRef":{"name":"main","target":{"statusCheckRollup":{"state":"FAILURE"}}}},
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
        "repository":{"nameWithOwner":"sam/Cala"},"commits":{"nodes":[{"commit":{"statusCheckRollup":{"state":"ERROR"}}}]}},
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
[{"id":"101","shortId":"CALA-1","project":{"id":"1","slug":"cala-landing"}},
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
       merged.projects.map(\.id) == ["acme/shop_web", "sam/cala"]
       && merged.projects.map { $0.deployment?.name } == ["shop-web", "Cala Landing"]
       && merged.projects.map { $0.sentry?.slug } == ["shop-web", "cala-landing"]
       && merged.projects[0].repository.actionsURL?.path == "/Acme/Shop_Web/actions")

let previews = ProjectsCore.merge(github: github, deployments: deployments.filter { !$0.production }, sentry: [], now: now)
expect("Production takes precedence, with preview fallback and no preview alerts",
       merged.projects.map { $0.deployment?.state } == [.ready, .failed]
       && previews.projects.allSatisfy { $0.deployment?.production == false }
       && previews.deployFailures.isEmpty
       && merged.deployFailures.map(\.id) == ["sam/cala"])

expect("Attention counts each category once per item and localizes the tray title",
       merged.attentionCount == 6 && merged.hasFailure
       && ProjectsCore.trayTitle(6).english == "Projects · 6 need attention"
       && ProjectsCore.trayTitle(6).spanish == "Proyectos · 6 pendientes"
       && ProjectsCore.trayTitle(0).english == "Projects" && ProjectsCore.trayTitle(0).spanish == "Proyectos")

let green = try ProjectsCore.github(Data(githubJSON.replacingOccurrences(of: "\"ERROR\"", with: "\"SUCCESS\"")
    .replacingOccurrences(of: "\"FAILURE\"", with: "\"SUCCESS\"").utf8))
let healthy = ProjectsCore.merge(github: green, deployments: deployments.filter { $0.state != .failed }, sentry: [], now: now)
let before = healthy.githubFailures + healthy.deployFailures
let after = merged.githubFailures + merged.deployFailures
expect("New failures alert once per PR, branch and production deploy after the first refresh",
       !healthy.hasFailure && healthy.attentionCount == 1 && before.isEmpty
       && ProjectsCore.newlyFailed(previous: nil, current: after).isEmpty
       && ProjectsCore.newlyFailed(previous: before, current: after + after).map(\.kind) == [.pullRequest, .ci, .deploy]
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
       && relinkedSnapshot.deployFailures.map(\.id) == ["sam/cala"])

let secondCala = ProjectRepository(name: "cala", nameWithOwner: "other/cala", url: URL(string: "https://github.com/other/cala")!,
                                   pushedAt: github.repositories[0].pushedAt, branch: "main", checks: .none)
let sameNameRepos = ProjectsGitHub(login: github.login, reviews: [], own: [], repositories: [github.repositories[0], secondCala])
let ownerMatch = ProjectSentry(organization: "sam", slug: "cala", newIssues: 2, issuesURL: orgs[0].issuesURL(projectID: "1"))
let ambiguousMatch = ProjectSentry(organization: "unrelated", slug: "cala", newIssues: 1, issuesURL: nil)
let uniquelyAssigned = ProjectsCore.merge(github: sameNameRepos, deployments: [], sentry: [ownerMatch], now: now)
let ambiguous = ProjectsCore.merge(github: sameNameRepos, deployments: [], sentry: [ambiguousMatch], now: now)
expect("Sentry issues attach to the matching owner once and ambiguous slugs are omitted",
       uniquelyAssigned.projects.filter { $0.sentry != nil }.map(\.id) == ["sam/cala"]
       && uniquelyAssigned.attentionCount == 2 && ambiguous.projects.allSatisfy { $0.sentry == nil })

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
       && projectsAfterScopeFailure.deployFailures.map(\.id) == ["sam/cala"])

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
        viewer["repositories"] = ["nodes": repos, "pageInfo": ["hasNextPage": true, "endCursor": "repos-\(number)"]]
    }
    var reviews: [JSON] = []
    var own: [JSON] = []
    for index in 1...20 {
        var review = sampleReview
        review["number"] = (number - 1) * 20 + index
        reviews.append(review)
        own.append(review)
    }
    let payload: JSON = [
        "viewer": viewer,
        "reviews": ["nodes": reviews, "pageInfo": ["hasNextPage": true, "endCursor": "reviews-\(number)"]],
        "own": ["nodes": own, "pageInfo": ["hasNextPage": true, "endCursor": "own-\(number)"]]
    ]
    return try JSONSerialization.data(withJSONObject: ["data": payload])
}

var requests = [[String]]()
let paginated = try ProjectsCore.paginatedGitHub(now: now) { arguments in
    requests.append(arguments)
    guard requests.count <= 5 else { throw ProjectsProblem.response }
    return try page(requests.count)
}
expect("GitHub paginates both PR lists to 100 and stops repos at the 30-day cutoff",
       paginated.reviews.count == 100 && paginated.own.count == 100 && requests.count == 5
       && paginated.moreReviews && paginated.moreOwn
       && requests[1].contains("reposAfter=repos-1") && requests[1].contains("reviewsAfter=reviews-1")
       && requests[1].contains("ownAfter=own-1") && requests[2].contains { $0.hasPrefix("query=") && !$0.contains("repositories(first:") }
       && Set(paginated.repositories.map(\.id)) == ["sam/cala", "acme/shop_web"])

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
expect("A failed production deployment needs its own repository evidence after a relink",
       afterRelink.deployFailures.isEmpty && shopAfterRelink?.deployment?.deploymentID == "dpl_new"
       && unlinkedOnly.deployFailures.isEmpty && unlinkedOnly.projects.allSatisfy { $0.deployment == nil })

func reposWithNamesake(more: Bool) throws -> ProjectsGitHub {
    var inactive = fixtureRepos[2]
    inactive["name"] = "shop-web"
    inactive["nameWithOwner"] = "other/shop-web"
    var repos = [fixtureRepos[1]]
    if !more { repos.append(inactive) }
    let payload: JSON = [
        "viewer": ["login": "sam", "repositories": ["nodes": repos + (more ? [fixtureRepos[2]] : []),
                                                     "pageInfo": ["hasNextPage": more, "endCursor": "next"]]],
        "reviews": ["nodes": []],
        "own": ["nodes": []]
    ]
    let data = try JSONSerialization.data(withJSONObject: ["data": payload])
    var calls = 0
    return try ProjectsCore.paginatedGitHub(now: now) { _ in
        calls += 1
        guard calls == 1 else { throw ProjectsProblem.response }
        return data
    }
}
let knownNamesake = try reposWithNamesake(more: false)
let possibleNamesake = try reposWithNamesake(more: true)
let shopByName = [deployments[2]]
let hiddenByNamesake = ProjectsCore.merge(github: knownNamesake, deployments: shopByName, sentry: [], now: now)
let hiddenByCutoff = ProjectsCore.merge(github: possibleNamesake, deployments: shopByName, sentry: [], now: now)
expect("Name matching respects inactive namesakes and unexamined repositories past the cutoff",
       knownNamesake.repositories.map(\.id) == ["acme/shop_web"]
       && knownNamesake.inactiveRepositoryNames.contains("shopweb")
       && possibleNamesake.repositoryNamesIncomplete
       && hiddenByNamesake.projects.allSatisfy { $0.deployment == nil }
       && hiddenByCutoff.projects.allSatisfy { $0.deployment == nil })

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
       && updatedDeploymentSnapshot.deployFailures.map(\.id) == ["sam/cala"])

let team = ProjectsScope(id: "team_fixture", label: "fixture")
let teamDeployments = await ProjectsCore.vercelProjectDeployments(recent: recentDeployments, directory: []) { project, _ in
    switch project {
    case "prj_forbidden": throw ProjectsProblem.accessDenied
    case "prj_deleted": throw ProjectsProblem.response
    default: return laterDeployments
    }
}
let partiallyLoaded = ProjectsScopes(outcomes: [team: teamDeployments])
let authorizedDeployments = partiallyLoaded.merging(previous: [:])[team.id]
expect("A deleted or forbidden Vercel project leaves authorized project results in its team",
       partiallyLoaded.failures[ProjectsScope(id: "team_fixture/prj_forbidden", label: "fixture / prj_forbidden")] == .accessDenied
       && partiallyLoaded.failures[ProjectsScope(id: "team_fixture/prj_deleted", label: "fixture / prj_deleted")] == .response
       && authorizedDeployments?.compactMap(\.deploymentID) == ["dpl_refresh"]
       && authorizedDeployments?.first?.state == .failed)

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
let launchAlerts = alertHistory.update(deployRefresh(.loaded([workingCala]), shopByName), github: github, now: now)
let firstFailure = alertHistory.update(deployRefresh(.loaded([failedCala]), shopByName), github: github, now: now)
let deniedAlerts = alertHistory.update(deployRefresh(.failed(.accessDenied), [shopFailure]), github: github, now: now)
let restoredAlerts = alertHistory.update(deployRefresh(.loaded([failedCala]), [shopFailure]), github: github, now: now)
let missingProjectAlerts = alertHistory.update(deployRefresh(.partial([], ["prj_refresh": .accessDenied]), [shopFailure]),
                                              github: github, now: now)
let restoredProjectAlerts = alertHistory.update(deployRefresh(.loaded([failedCala]), [shopFailure]), github: github, now: now)
let clearedAlerts = alertHistory.update(deployRefresh(.loaded([workingCala]), [shopFailure]), github: github, now: now)
let newFailure = alertHistory.update(deployRefresh(.loaded([failedCala]), [shopFailure]), github: github, now: now)
expect("Vercel access recovery keeps scope alert history while observed recovery permits a new alert",
       launchAlerts.isEmpty && firstFailure.map(\.id) == ["sam/cala"] && deniedAlerts.map(\.id) == ["acme/shop_web"]
       && restoredAlerts.isEmpty && missingProjectAlerts.isEmpty && restoredProjectAlerts.isEmpty
       && clearedAlerts.isEmpty && newFailure.map(\.id) == ["sam/cala"])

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
