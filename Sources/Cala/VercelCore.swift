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
    }

    struct Directory: Sendable {
        let account: Account
        var groups: [Group]
    }

    struct Detail: Sendable {
        let deployments: [Deployment]
        var domains: [String] = []
        var domainError: ProjectsProblem?
    }

    struct Project: Decodable, Identifiable, Sendable {
        private enum Key: String, CodingKey {
            case id, name, framework, updatedAt, alias, targets, latestDeployments, link
        }

        private struct Alias: Decodable, Sendable {
            let domain: String?
            let environment: String?
            let target: String?
        }

        private struct Targets: Decodable {
            let production: Deployment?
        }

        let id: String
        let name: String
        let framework: String?
        let updatedAt: Date?
        let domains: [String]
        let latestProduction: Deployment?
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

            let aliases = (try? fields.decode([Alias].self, forKey: .alias)) ?? []
            let productionAliases = VercelCore.domainNames(aliases.filter {
                ($0.environment ?? $0.target)?.lowercased() == "production"
            }.compactMap(\.domain))
            domains = productionAliases.isEmpty ? VercelCore.domainNames(production?.aliases ?? []) : productionAliases
            let link = try? fields.decode(Repository.self, forKey: .link)
            repoURL = link?.url
            productionBranch = link?.productionBranch ?? production?.branch
        }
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
            case uid, id, readyState, state, target, created, createdAt, url, meta, gitSource, alias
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
        }
    }

    struct Domain: Decodable {
        let name: String
        let gitBranch: String?
        let customEnvironmentId: String?

        var productionName: String? {
            gitBranch == nil && customEnvironmentId == nil ? name : nil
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
