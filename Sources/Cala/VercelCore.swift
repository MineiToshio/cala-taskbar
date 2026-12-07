import Foundation

enum VercelCore {
    struct Page<Item: Decodable>: Decodable {
        private enum Key: String, CodingKey, CaseIterable {
            case teams, projects, deployments, domains, pagination
        }

        private struct Pagination: Decodable {
            enum Key: String, CodingKey { case next }
            let next: String?

            init(from decoder: Decoder) throws {
                next = try decoder.container(keyedBy: Key.self).vercelString(.next)
            }
        }

        let items: [Item]
        let next: String?

        init(from decoder: Decoder) throws {
            if let bare = try? decoder.singleValueContainer().decode([Item].self) {
                items = bare
                next = nil
                return
            }
            let fields = try decoder.container(keyedBy: Key.self)
            guard let key = Key.allCases.first(where: { $0 != .pagination && fields.contains($0) }) else {
                throw ProjectsProblem.response
            }
            items = try fields.decode([Item].self, forKey: key)
            next = (try? fields.decode(Pagination.self, forKey: .pagination))?.next
        }
    }

    struct Account: Decodable, Sendable {
        let id: String
        let username: String?
        let defaultTeamId: String?
    }

    struct Team: Decodable, Identifiable, Sendable {
        struct Billing: Decodable, Sendable { let plan: String? }

        let id: String
        let slug: String?
        let name: String?
        let billing: Billing?

        var title: String { name ?? slug ?? id }
    }

    struct Group: Identifiable, Sendable {
        let teamID: String?
        let slug: String?
        let name: String?
        let plan: String?
        var projects: [Project]

        var id: String { teamID ?? "personal" }
        var billingTeamID: String? { plan?.lowercased() == "pro" ? teamID : nil }
        var usageURL: URL {
            guard let slug else {
                return URL(string: "https://vercel.com/d?to=%2F%5Bteam%5D%2F%7E%2Fusage&title=Go+to+Usage")!
            }
            return VercelCore.link(host: "vercel.com", path: [slug, "~", "usage"])
        }

        func projectURL(_ project: Project, username: String?) -> URL? {
            (slug ?? username).map { VercelCore.link(host: "vercel.com", path: [$0, project.name]) }
        }

        func deploymentsURL(_ project: Project, username: String?) -> URL? {
            projectURL(project, username: username)?.appendingPathComponent("deployments")
        }
    }

    struct Directory: Sendable {
        let account: Account
        var groups: [Group]
    }

    struct Detail: Sendable {
        let deployments: [Deployment]
        var domains: [DomainEntry] = []
        var domainError: ProjectsProblem?
    }

    /// A production domain or alias. `redirect` and `verified` are nil when Vercel leaves them out.
    struct DomainEntry: Equatable, Sendable {
        let name: String
        let redirect: String?
        let verified: Bool?

        init(name: String, redirect: String? = nil, verified: Bool? = nil) {
            self.name = name
            self.redirect = redirect
            self.verified = verified
        }
    }

    /// A screen inside the Vercel tab.
    enum Route: Hashable, Sendable {
        case usage(teamID: String)
        case project(id: String)

        var projectID: String? {
            if case .project(let id) = self { return id }
            return nil
        }

        /// nil when there's no directory, the project is gone, or the team doesn't report usage.
        func resolved(in directory: Directory?) -> Route? {
            guard let directory else { return nil }
            switch self {
            case .usage(let teamID):
                return directory.groups.contains { $0.billingTeamID == teamID } ? self : nil
            case .project(let id):
                return directory.groups.contains { $0.projects.contains { $0.id == id } } ? self : nil
            }
        }
    }

    /// What a project row shows: the latest production deploy, else the latest preview, else nothing.
    struct RowStatus: Equatable, Sendable {
        enum Kind: Equatable, Sendable { case production, preview, none }
        let kind: Kind
        let state: State?
        let date: Date?
    }

    static func rowStatus(_ project: Project) -> RowStatus {
        if let deploy = project.latestProduction {
            return RowStatus(kind: .production, state: deploy.state, date: deploy.createdAt)
        }
        if let deploy = project.latestDeployment {
            return RowStatus(kind: .preview, state: deploy.state, date: deploy.createdAt)
        }
        return RowStatus(kind: .none, state: nil, date: nil)
    }

    static let recentDeploymentLimit = 5

    /// The deployments the project screen lists, in API order (newest first).
    static func recentDeployments(_ items: [Deployment]) -> [Deployment] {
        Array(items.prefix(recentDeploymentLimit))
    }

    /// The domain a project serves from, and the rest worth listing.
    static func domainSummary(_ entries: [DomainEntry], project: String) -> (primary: String?, others: [String]) {
        var seen = Set<String>()
        let all = entries.compactMap { entry -> DomainEntry? in
            let name = entry.name.lowercased()
            guard !name.isEmpty, seen.insert(name).inserted else { return nil }
            return DomainEntry(name: name, redirect: entry.redirect.flatMap { $0.isEmpty ? nil : $0.lowercased() },
                               verified: entry.verified)
        }
        guard !all.isEmpty else { return (nil, []) }
        let serving = all.filter { $0.redirect == nil && $0.verified != false }
        let candidates = serving.isEmpty ? all : serving
        let targets = Set(all.compactMap(\.redirect))
        let preferred = candidates.filter { targets.contains($0.name) }
        let pool = (preferred.isEmpty ? candidates : preferred).map(\.name)
        let custom = pool.filter { !isVercelApp($0) }
        let primary: String
        if !custom.isEmpty {
            primary = custom.enumerated().min { a, b in
                let (la, lb) = (labels(a.element), labels(b.element))
                if la != lb { return la < lb }
                if a.element.count != b.element.count { return a.element.count < b.element.count }
                return a.offset < b.offset
            }!.element
        } else {
            let own = project.lowercased() + ".vercel.app"
            primary = pool.enumerated().min { a, b in
                let rank = { (name: String) in name == own ? 0 : name.contains("-git-") ? 2 : 1 }
                let (ra, rb) = (rank(a.element), rank(b.element))
                if ra != rb { return ra < rb }
                if a.element.count != b.element.count { return a.element.count < b.element.count }
                return a.offset < b.offset
            }!.element
        }
        let rest = all.map(\.name).filter { $0 != primary && !(isVercelApp($0) && $0.contains("-git-")) }
        let others = rest.filter { !isVercelApp($0) } + (isVercelApp(primary) ? rest.filter(isVercelApp) : [])
        return (primary, others)
    }

    private static func isVercelApp(_ name: String) -> Bool { name.hasSuffix(".vercel.app") }
    private static func labels(_ name: String) -> Int { name.split(separator: ".").count }

    /// Shortens a domain without losing what identifies it: the first label and the registrable domain (the last
    /// two labels) always stay. Middle labels are elided first ("cala…example.com"); if that is still too long, the
    /// first label is cut at a hyphen ("portal-de-clientes…example.com"), never in the middle of a word.
    static func compactDomain(_ name: String, maxCharacters: Int) -> String {
        guard name.count > maxCharacters else { return name }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard labels.count > 2, let first = labels.first else { return name }
        // Keep as many trailing labels as fit after the first one, eliding the labels between.
        if labels.count > 3 {
            for dropped in 1...(labels.count - 3) {
                let candidate = first + "…" + labels[(1 + dropped)...].joined(separator: ".")
                if candidate.count <= maxCharacters { return candidate }
            }
        }
        let registrable = labels.suffix(2).joined(separator: ".")
        let room = maxCharacters - registrable.count
        let clipped = clip(first, maxCharacters: room, at: ["-"])
        // clip() returns its text unchanged when there is no hyphen to cut at: keep the whole first label.
        return clipped == first ? first + "…" + registrable : clipped + registrable
    }

    /// Cuts text at its last separator that fits, and adds "…". Text with no separator to cut at stays whole.
    static func clip(_ text: String, maxCharacters: Int, at separators: Set<Character>) -> String {
        guard text.count > maxCharacters, maxCharacters > 1 else { return text }
        let head = text.prefix(maxCharacters - 1)
        guard let cut = head.lastIndex(where: { separators.contains($0) }), cut > head.startIndex else { return text }
        let kept = text[..<cut].trimmingCharacters(in: .whitespaces)
        return kept.isEmpty ? text : kept + "…"
    }

    static func frameworkName(_ slug: String?) -> String? {
        guard let slug, !slug.isEmpty else { return nil }
        switch slug.lowercased() {
        case "nextjs": return "Next.js"
        case "vite": return "Vite"
        case "astro": return "Astro"
        case "remix": return "Remix"
        case "nuxtjs": return "Nuxt"
        case "sveltekit", "sveltekit-1": return "SvelteKit"
        case "gatsby": return "Gatsby"
        case "create-react-app": return "Create React App"
        case "angular": return "Angular"
        case "vue": return "Vue.js"
        case "hugo": return "Hugo"
        case "eleventy": return "Eleventy"
        case "docusaurus-2": return "Docusaurus"
        case "nestjs": return "NestJS"
        case "hono": return "Hono"
        case "express": return "Express"
        default: return slug
        }
    }

    struct Project: Decodable, Identifiable, Sendable {
        private enum Key: String, CodingKey {
            case id, name, framework, updatedAt, alias, targets, latestDeployments, link
        }

        private struct Alias: Decodable, Sendable {
            let domain: String?
            let environment: String?
            let target: String?
            let redirect: String?
        }

        private struct Targets: Decodable {
            let production: Deployment?
        }

        let id: String
        let name: String
        let framework: String?
        let updatedAt: Date?
        let domainEntries: [DomainEntry]
        let latestProduction: Deployment?
        /// The newest deploy of any target.
        let latestDeployment: Deployment?
        let repoURL: URL?
        let productionBranch: String?

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Key.self)
            guard let id = fields.vercelString(.id) else { throw ProjectsProblem.response }
            self.id = id
            name = fields.vercelString(.name) ?? id
            framework = fields.vercelString(.framework)
            updatedAt = fields.vercelDate(.updatedAt)

            let production = (try? fields.decode(Targets.self, forKey: .targets))?.production
            let deploys = (try? fields.decode([Deployment].self, forKey: .latestDeployments)) ?? []
            let attempts = deploys.filter { $0.isProduction || ($0.id != nil && $0.id == production?.id) }
            let newest = attempts.max {
                ($0.createdAt ?? .distantPast) < ($1.createdAt ?? .distantPast)
            }
            if let production, let newest,
               let publishedAt = production.createdAt, let attemptAt = newest.createdAt, publishedAt > attemptAt {
                latestProduction = production
            } else {
                latestProduction = newest ?? production
            }
            latestDeployment = (deploys + [production].compactMap { $0 }).max {
                ($0.createdAt ?? .distantPast) < ($1.createdAt ?? .distantPast)
            }

            let aliases = (try? fields.decode([Alias].self, forKey: .alias)) ?? []
            let productionAliases = VercelCore.domainEntries(aliases.filter {
                ($0.environment ?? $0.target)?.lowercased() == "production"
            }.compactMap { alias in alias.domain.map { DomainEntry(name: $0, redirect: alias.redirect) } })
            domainEntries = productionAliases.isEmpty
                ? VercelCore.domainEntries((production?.aliases ?? []).map { DomainEntry(name: $0) }) : productionAliases
            let link = try? fields.decode(Repository.self, forKey: .link)
            repoURL = link?.url
            productionBranch = link?.productionBranch ?? production?.branch
        }

        var domains: [String] { domainEntries.map(\.name) }
    }

    private struct Repository: Decodable {
        let url: URL?
        let productionBranch: String?

        enum Key: String, CodingKey {
            case type, org, repo, repoOwner, projectName, projectNamespace, slug, repoUrl, url, productionBranch
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Key.self)
            let org = fields.vercelString(.org)
            let repo = fields.vercelString(.repo)
            let repoOwner = fields.vercelString(.repoOwner)
            productionBranch = fields.vercelString(.productionBranch)

            if let explicit = VercelCore.webURL(fields.vercelString(.repoUrl) ?? fields.vercelString(.url)) {
                url = explicit
                return
            }
            let host: String
            let owner: String?
            let name: String?
            switch fields.vercelString(.type)?.lowercased() {
            case "github": (host, owner, name) = ("github.com", org ?? repoOwner, repo)
            case "gitlab": (host, owner, name) = ("gitlab.com", fields.vercelString(.projectNamespace) ?? org,
                                                 fields.vercelString(.projectName) ?? repo)
            case "bitbucket": (host, owner, name) = ("bitbucket.org", repoOwner ?? org, fields.vercelString(.slug) ?? repo)
            default:
                url = nil
                return
            }
            if let owner, let name {
                url = VercelCore.link(host: host, path: owner.split(separator: "/").map(String.init) + [name])
            } else {
                url = nil
            }
        }
    }

    enum State: Equatable, Sendable {
        case ready, building, error, canceled, queued, unknown

        init(_ value: String?) {
            switch value?.uppercased() {
            case "READY": self = .ready
            case "BUILDING", "INITIALIZING": self = .building
            case "ERROR", "FAILED": self = .error
            case "CANCELED", "CANCELLED", "DELETED": self = .canceled
            case "QUEUED", "BLOCKED": self = .queued
            default: self = .unknown
            }
        }
    }

    struct Deployment: Decodable, Sendable {
        private enum Key: String, CodingKey {
            case uid, id, readyState, state, target, created, createdAt, url, meta, gitSource, alias, inspectorUrl
        }

        private struct GitSource: Decodable {
            enum Key: String, CodingKey { case ref, sha }

            let branch: String?
            let sha: String?

            init(from decoder: Decoder) throws {
                let fields = try decoder.container(keyedBy: Key.self)
                branch = fields.vercelString(.ref)
                sha = fields.vercelString(.sha)
            }
        }

        private struct Meta: Decodable {
            enum Key: String, CodingKey {
                case githubCommitRef, gitlabCommitRef, bitbucketCommitRef
                case githubCommitSha, gitlabCommitSha, bitbucketCommitSha
                case githubCommitMessage, gitlabCommitMessage, bitbucketCommitMessage
            }

            let branch: String?
            let sha: String?
            let message: String?

            init(from decoder: Decoder) throws {
                let fields = try decoder.container(keyedBy: Key.self)
                branch = fields.vercelString(.githubCommitRef) ?? fields.vercelString(.gitlabCommitRef)
                    ?? fields.vercelString(.bitbucketCommitRef)
                sha = fields.vercelString(.githubCommitSha) ?? fields.vercelString(.gitlabCommitSha)
                    ?? fields.vercelString(.bitbucketCommitSha)
                message = fields.vercelString(.githubCommitMessage) ?? fields.vercelString(.gitlabCommitMessage)
                    ?? fields.vercelString(.bitbucketCommitMessage)
            }
        }

        let id: String?
        let state: State
        let isProduction: Bool
        let createdAt: Date?
        let url: URL?
        let branch: String?
        let sha: String?
        let message: String?
        let aliases: [String]
        let inspectorURL: URL?

        /// The inspector shows the build log, which also explains an errored deploy whose URL is a 404.
        var openURL: URL? { inspectorURL ?? url }

        var shortSHA: String? { sha.map { String($0.prefix(7)) } }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Key.self)
            url = VercelCore.webURL(fields.vercelString(.url))
            id = fields.vercelString(.uid) ?? fields.vercelString(.id)
            state = State(fields.vercelString(.readyState) ?? fields.vercelString(.state))
            isProduction = fields.vercelString(.target)?.lowercased() == "production"
            createdAt = fields.vercelDate(.created) ?? fields.vercelDate(.createdAt)
            let meta = try? fields.decode(Meta.self, forKey: .meta)
            let source = try? fields.decode(GitSource.self, forKey: .gitSource)
            branch = meta?.branch ?? source?.branch
            sha = meta?.sha ?? source?.sha
            message = meta?.message
            aliases = (try? fields.decode([String].self, forKey: .alias)) ?? []
            inspectorURL = VercelCore.webURL(fields.vercelString(.inspectorUrl))
        }
    }

    struct Domain: Decodable {
        let name: String
        let gitBranch: String?
        let customEnvironmentId: String?
        let redirect: String?
        let verified: Bool?

        var productionName: String? {
            gitBranch == nil && customEnvironmentId == nil ? name : nil
        }

        var productionEntry: DomainEntry? {
            productionName.map { DomainEntry(name: $0, redirect: redirect, verified: verified) }
        }
    }

    private struct APIError: Decodable {
        struct Payload: Decodable {
            struct Limit: Decodable {
                enum Key: String, CodingKey { case reset, resetMs }
                let retryAt: Date?

                init(from decoder: Decoder) throws {
                    let fields = try decoder.container(keyedBy: Key.self)
                    retryAt = fields.vercelDate(.resetMs) ?? fields.vercelDate(.reset)
                }
            }

            let invalidToken: Bool?
            let missingToken: Bool?
            let limit: Limit?
        }

        let error: Payload
    }

    struct RateLimit: Error, Equatable, Sendable {
        let retryAt: Date
    }

    static func requestProblem(status: Int, retryAfter: String?, reset: String?, body: Data,
                               now: Date = Date()) -> (any Error)? {
        if status == 429 {
            return rateLimit(retryAfter: retryAfter, reset: reset, body: body, now: now)
        }
        if status == 403, let payload = (try? JSONDecoder().decode(APIError.self, from: body))?.error,
           payload.invalidToken == true || payload.missingToken == true {
            return ProjectsProblem.invalidToken
        }
        return ProjectsProblem.httpStatus(status)
    }

    static func rateLimit(retryAfter: String?, reset: String?, body: Data = Data(), now: Date) -> RateLimit {
        let headerReset = reset.flatMap(Double.init).flatMap(timestamp)
        let bodyReset = (try? JSONDecoder().decode(APIError.self, from: body))?.error.limit?.retryAt
        let candidates = [retryAfterDate(retryAfter, now: now), headerReset, bodyReset].compactMap { $0 }.filter { $0 > now }
        return RateLimit(retryAt: candidates.max() ?? now.addingTimeInterval(120))
    }

    static func retryAfterDate(_ value: String?, now: Date) -> Date? {
        guard let value else { return nil }
        let field = value.trimmingCharacters(in: .whitespaces)
        if let seconds = Double(field) {
            return seconds.isFinite && seconds >= 0 ? now.addingTimeInterval(seconds) : nil
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: field)
    }

    static func domainNames(_ names: [String]) -> [String] {
        var seen = Set<String>()
        return names.filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    static func domainEntries(_ entries: [DomainEntry]) -> [DomainEntry] {
        var seen = Set<String>()
        return entries.filter { !$0.name.isEmpty && seen.insert($0.name.lowercased()).inserted }
    }

    static func timestamp(_ value: Double) -> Date? {
        guard value.isFinite, value > 0 else { return nil }
        return Date(timeIntervalSince1970: value >= 100_000_000_000 ? value / 1_000 : value)
    }

    static func webURL(_ value: String?) -> URL? {
        guard let value, !value.isEmpty else { return nil }
        let candidate = value.contains("://") ? value : "https://" + value
        guard let parts = URLComponents(string: candidate), parts.scheme == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil else { return nil }
        return parts.url
    }

    private static func link(host: String, path: [String]) -> URL {
        path.reduce(URL(string: "https://\(host)")!) { $0.appendingPathComponent($1) }
    }
}

private extension KeyedDecodingContainer {
    func vercelString(_ key: Key) -> String? {
        if let value = try? decode(String.self, forKey: key), !value.isEmpty { return value }
        return (try? decode(Int64.self, forKey: key)).map(String.init)
    }

    func vercelDate(_ key: Key) -> Date? {
        let number = (try? decode(Double.self, forKey: key)) ?? vercelString(key).flatMap(Double.init)
        return number.flatMap(VercelCore.timestamp)
    }
}
