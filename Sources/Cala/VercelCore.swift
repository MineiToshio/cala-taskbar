import Foundation

enum VercelCore {
    struct Page<Item: Decodable>: Decodable {
        private enum Key: String, CodingKey, CaseIterable {
            case teams, projects, deployments, domains, environments, pagination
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

    static func account(_ data: Data) throws -> Account {
        struct Response: Decodable { let user: Account }
        let decoder = JSONDecoder()
        if let wrapped = try? decoder.decode(Response.self, from: data) { return wrapped.user }
        return try decoder.decode(Account.self, from: data)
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
        /// The project list was read in full (not kept from an earlier read after a failure).
        var complete = true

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

        /// The project's Domains settings page.
        func domainsURL(_ project: Project, username: String?) -> URL? {
            projectURL(project, username: username)?.appendingPathComponent("settings").appendingPathComponent("domains")
        }
    }

    struct Directory: Sendable {
        let account: Account
        var groups: [Group]
    }

    struct Detail: Sendable {
        let deployments: [Deployment]
        /// Every project domain, of every environment, with its raw fields. The view classifies them.
        var domains: [DomainEntry] = []
        var domainError: ProjectsProblem?
        /// The project's custom environments, when they were read. nil keeps the list's, else "Environment".
        var environments: [CustomEnvironment]? = nil
    }

    /// A project domain or alias. `redirect` and `verified` are nil when Vercel leaves them out. `gitBranch` and
    /// `customEnvironmentId` are the raw fields that tell its environment (see `domainEnvironment`).
    struct DomainEntry: Equatable, Sendable {
        let name: String
        let redirect: String?
        let verified: Bool?
        var gitBranch: String?
        var customEnvironmentId: String?

        init(name: String, redirect: String? = nil, verified: Bool? = nil, gitBranch: String? = nil,
             customEnvironmentId: String? = nil) {
            self.name = name
            self.redirect = redirect
            self.verified = verified
            self.gitBranch = gitBranch
            self.customEnvironmentId = customEnvironmentId
        }
    }

    /// A Vercel custom environment (Pro and Enterprise), from `/v9/projects/{id}/custom-environments` or the
    /// optional `customEnvironments` of `/v10/projects`. Only `id` and `slug` are required.
    struct CustomEnvironment: Decodable, Equatable, Sendable {
        private enum Key: String, CodingKey { case id, slug, type, branchMatcher, domains, currentDeploymentAliases }
        private struct Matcher: Decodable { let type: String?; let pattern: String? }

        let id: String
        let slug: String
        let type: String?
        /// The branch it tracks, when the matcher is an exact branch name.
        let branchPattern: String?
        let domains: [DomainEntry]
        let aliases: [String]

        /// Only preview-typed (or untyped) environments lend their domains or aliases to a group of their own.
        var isPreview: Bool { type == nil || type?.lowercased() == "preview" }

        init(id: String, slug: String, type: String? = nil, branchPattern: String? = nil,
             domains: [DomainEntry] = [], aliases: [String] = []) {
            self.id = id
            self.slug = slug
            self.type = type
            self.branchPattern = branchPattern
            self.domains = domains.map {
                DomainEntry(name: $0.name, redirect: $0.redirect, verified: $0.verified, gitBranch: $0.gitBranch,
                            customEnvironmentId: id)
            }
            self.aliases = aliases
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Key.self)
            guard let id = fields.vercelString(.id), let slug = fields.vercelString(.slug) else {
                throw ProjectsProblem.response
            }
            let matcher = try? fields.decode(Matcher.self, forKey: .branchMatcher)
            let pattern = matcher?.type?.lowercased() == "equals" ? matcher?.pattern.flatMap { $0.isEmpty ? nil : $0 } : nil
            let domains = ((try? fields.decode([Lossy<Domain>].self, forKey: .domains)) ?? []).compactMap(\.value)
            self.init(id: id, slug: slug, type: fields.vercelString(.type), branchPattern: pattern,
                      domains: domains.map(\.entry),
                      aliases: (try? fields.decode([String].self, forKey: .currentDeploymentAliases)) ?? [])
        }
    }

    /// Decodes an item of a list, or nothing, so one odd item never drops the whole list.
    struct Lossy<Value: Decodable>: Decodable {
        let value: Value?
        init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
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

    // MARK: Domains per environment

    /// Where a domain serves: production, a custom environment (by id), or a preview branch. `other` groups the
    /// domains of custom environments whose name is unknown.
    enum DomainEnvironment: Hashable, Sendable {
        case production
        case custom(id: String)
        case branch(String)
        case other

        var key: String {
            switch self {
            case .production: return "production"
            case .custom(let id): return "custom|" + id
            case .branch(let name): return "branch|" + name
            case .other: return "other"
            }
        }
    }

    /// One domain as shown: an apex folds its `www.` twin into one line.
    struct DomainLine: Equatable, Sendable {
        let name: String
        let redirect: String?
        let verified: Bool?
        let twin: String?
        /// The apex redirects to its `www.` twin.
        let twinRedirect: Bool

        /// The line's redirect leaves its own name and twin.
        var redirectsAway: Bool { redirect != nil && redirect != name && redirect != twin }
    }

    struct DomainGroup: Equatable, Sendable {
        let environment: DomainEnvironment
        /// The custom environment's slug or the branch; nil for production and other.
        let name: String?
        let branchPattern: String?
        /// nil for an environment with no domain (production, or a named preview environment).
        let primary: DomainLine?
        let extras: [DomainLine]
    }

    /// A line of the Domains section: a domain, "No domain" (`line == nil`, `more == 0`), or "+N in Vercel" (`more > 0`).
    struct DomainRow: Equatable, Sendable {
        let group: DomainGroup
        let line: DomainLine?
        let isPrimary: Bool
        var more = 0

        var id: String { group.environment.key + "|" + (line?.name ?? (more > 0 ? "+more" : "none")) }
    }

    static let domainGroupLimit = 4
    /// The most domains an open group lists; the rest are a link to the project's Domains page.
    static let domainsPerGroupLimit = 3
    /// Branch names that usually mean a pre-production site; they sort first among branches, in this order.
    static let stagingBranchNames = ["staging", "stage", "stg", "preprod", "pre-prod", "uat", "qa", "test", "testing",
                                     "develop", "development", "dev"]

    static func normalizedDomain(_ name: String) -> String {
        var value = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while value.hasSuffix(".") { value.removeLast() }
        return value
    }

    private static func isGeneratedAlias(_ name: String) -> Bool {
        let name = normalizedDomain(name)
        return isVercelApp(name) && name.contains("-git-")
    }

    /// "www.x.com" → "x.com" and "x.com" → "www.x.com". nil when there is no such twin.
    static func wwwTwin(of name: String) -> String? {
        if name.hasPrefix("www.") {
            let apex = String(name.dropFirst(4))
            return apex.contains(".") ? apex : nil
        }
        return name.contains(".") ? "www." + name : nil
    }

    /// Tests in order: a custom environment id, then a branch (the production branch counts as production),
    /// else production.
    static func domainEnvironment(_ entry: DomainEntry, productionBranch: String?) -> DomainEnvironment {
        if let id = entry.customEnvironmentId, !id.isEmpty { return .custom(id: id) }
        if let branch = entry.gitBranch, !branch.isEmpty {
            return branch == productionBranch ? .production : .branch(branch)
        }
        return .production
    }

    /// The primary line of a group and its extras, worth listing. The result never depends on input order.
    static func domainLines(_ entries: [DomainEntry], project: String) -> (primary: DomainLine, extras: [DomainLine])? {
        // 1. Normalize and deduplicate (first occurrence wins).
        var seen = Set<String>()
        let all = entries.compactMap { entry -> DomainEntry? in
            let name = normalizedDomain(entry.name)
            guard !name.isEmpty, seen.insert(name).inserted else { return nil }
            let redirect = entry.redirect.map(normalizedDomain).flatMap { $0.isEmpty ? nil : $0 }
            return DomainEntry(name: name, redirect: redirect, verified: entry.verified)
        }
        guard !all.isEmpty else { return nil }
        let byName = Dictionary(all.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })

        // 2. Fold each apex and its www twin into one line shown as the apex.
        var folded = Set<String>()
        var lines: [DomainLine] = []
        for entry in all where !folded.contains(entry.name) {
            if !entry.name.hasPrefix("www."), let www = wwwTwin(of: entry.name), let twin = byName[www],
               entry.verified != false, entry.redirect == nil || entry.redirect == www,
               twin.redirect == nil || twin.redirect == entry.name {
                folded.insert(www)
                lines.append(DomainLine(name: entry.name, redirect: entry.redirect, verified: entry.verified, twin: www,
                                        twinRedirect: entry.redirect == www))
            } else {
                lines.append(DomainLine(name: entry.name, redirect: entry.redirect, verified: entry.verified, twin: nil,
                                        twinRedirect: false))
            }
        }
        lines.removeAll { folded.contains($0.name) && $0.twin == nil }

        // 3. Rank. A custom domain beats *.vercel.app even while it is unverified.
        let own = project.lowercased() + ".vercel.app"
        var redirectSources: [String: Set<String>] = [:]
        for line in lines {
            if let redirect = line.redirect { redirectSources[redirect, default: []].insert(line.name) }
        }
        func hasRedirect(to target: String, fromOtherThan name: String) -> Bool {
            guard let sources = redirectSources[target] else { return false }
            return sources.count > 1 || !sources.contains(name)
        }
        func key(_ line: DomainLine) -> [Int] {
            let vercel = isVercelApp(line.name)
            let bare = line.name.hasPrefix("www.") ? String(line.name.dropFirst(4)) : line.name
            let target = hasRedirect(to: line.name, fromOtherThan: line.name)
                || line.twin.map { hasRedirect(to: $0, fromOtherThan: line.name) } == true
            return [vercel ? 1 : 0,
                    line.verified == false ? 1 : 0,
                    line.redirectsAway ? 1 : 0,
                    vercel ? (line.name == own ? 0 : line.name.contains("-git-") ? 2 : 1) : 0,
                    labels(bare),
                    target ? 0 : 1,
                    line.name.hasPrefix("www.") ? 1 : 0,
                    line.name.count]
        }
        let ranked = lines.map { ($0, key($0)) }.sorted { a, b in
            a.1 != b.1 ? a.1.lexicographicallyPrecedes(b.1) : a.0.name < b.0.name
        }.map(\.0)

        // 4. The primary, then the rest minus -git- aliases, and minus vercel.app under a custom primary.
        let primary = ranked[0]
        let extras = ranked.dropFirst().filter { line in
            guard isVercelApp(line.name) else { return true }
            return !line.name.contains("-git-") && isVercelApp(primary.name)
        }
        return (primary, Array(extras))
    }

    /// The production primary: what the list row and "Visit" open.
    static func primaryDomain(_ entries: [DomainEntry], project: String, productionBranch: String?,
                              environments: [CustomEnvironment]? = nil) -> DomainLine? {
        var seen = Set<String>()
        let productionIDs = Set((environments ?? []).filter {
            seen.insert($0.id).inserted && $0.type?.lowercased() == "production"
        }.map(\.id))
        return domainLines(entries.filter {
            switch domainEnvironment($0, productionBranch: productionBranch) {
            case .production: return true
            case .custom(let id): return productionIDs.contains(id)
            default: return false
            }
        }, project: project)?.primary
    }

    /// Production (always, with or without a domain), then staging-like environments and branches, then the other named
    /// custom environments by slug, the other branches by name, and the domains of unknown custom environments as "other".
    static func domainGroups(_ entries: [DomainEntry], environments: [CustomEnvironment]?,
                             project: String, productionBranch: String?) -> [DomainGroup] {
        var production: [DomainEntry] = []
        var custom: [String: [DomainEntry]] = [:]
        var branches: [String: [DomainEntry]] = [:]
        var branchOrder: [String] = []
        for entry in entries {
            switch domainEnvironment(entry, productionBranch: productionBranch) {
            case .production, .other: production.append(entry)
            case .custom(let id): custom[id, default: []].append(entry)
            case .branch(let branch):
                if branches[branch] == nil { branchOrder.append(branch) }
                branches[branch, default: []].append(entry)
            }
        }

        var groups: [DomainGroup] = []
        func add(_ environment: DomainEnvironment, name: String?, pattern: String?, _ items: [DomainEntry],
                 keepEmpty: Bool = false) {
            if let lines = domainLines(items, project: project) {
                groups.append(DomainGroup(environment: environment, name: name, branchPattern: pattern,
                                          primary: lines.primary, extras: lines.extras))
            } else if keepEmpty {
                groups.append(DomainGroup(environment: environment, name: name, branchPattern: pattern,
                                          primary: nil, extras: []))
            }
        }
        var named: [DomainGroup] = []
        var known = Set<String>()
        let listed = (environments ?? []).filter { known.insert($0.id).inserted }
        for environment in listed.sorted(by: { $0.slug.localizedStandardCompare($1.slug) == .orderedAscending }) {
            var items = custom[environment.id] ?? []
            // A production-typed environment serves production: its domains join the Production row, as in the list.
            if environment.type?.lowercased() == "production" {
                production.append(contentsOf: items)
                continue
            }
            if environment.isPreview {
                items = domainEntries(items + environment.domains)
                if items.isEmpty {
                    items = environment.aliases.map(normalizedDomain).filter { !$0.isEmpty && !isGeneratedAlias($0) }
                        .map { DomainEntry(name: $0, customEnvironmentId: environment.id) }
                }
            }
            add(.custom(id: environment.id), name: environment.slug, pattern: environment.branchPattern, items,
                keepEmpty: environment.isPreview)
        }
        named = groups
        groups = []
        add(.production, name: nil, pattern: nil, production, keepEmpty: true)
        groups += named

        let staging = stagingBranchNames
        let sortedBranches = branchOrder.sorted { a, b in
            let (ia, ib) = (staging.firstIndex(of: a.lowercased()), staging.firstIndex(of: b.lowercased()))
            switch (ia, ib) {
            case let (x?, y?): return x != y ? x < y : a < b
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil):
                let order = a.localizedStandardCompare(b)
                return order == .orderedSame ? a < b : order == .orderedAscending
            }
        }
        // Vercel's automatic -git- URLs are deployment aliases, not a branch's own domain.
        for branch in sortedBranches {
            add(.branch(branch), name: branch, pattern: nil, (branches[branch] ?? []).filter {
                let name = normalizedDomain($0.name)
                return !(isVercelApp(name) && name.contains("-git-"))
            })
        }

        let unknown = custom.keys.filter { !known.contains($0) }.sorted().flatMap { custom[$0] ?? [] }
        add(.other, name: nil, pattern: nil, unknown)
        return stagingFirst(groups)
    }

    /// Production first, then every environment or branch with a staging-like name (in `stagingBranchNames` order,
    /// a custom environment before a branch of the same name), then the rest in the order they came.
    static func stagingFirst(_ groups: [DomainGroup]) -> [DomainGroup] {
        func rank(_ group: DomainGroup) -> Int? {
            switch group.environment {
            case .production, .other: return nil
            case .custom, .branch:
                guard let index = group.name.flatMap({ stagingBranchNames.firstIndex(of: $0.lowercased()) }) else { return nil }
                if case .branch = group.environment { return index * 2 + 1 }
                return index * 2
            }
        }
        let ranked = groups.enumerated().compactMap { offset, group in rank(group).map { (rank: $0, offset: offset, group: group) } }
            .sorted { ($0.rank, $0.offset) < ($1.rank, $1.offset) }
        let production = groups.filter { $0.environment == .production }
        let rest = groups.filter { $0.environment != .production && rank($0) == nil }
        return production + ranked.map(\.group) + rest
    }

    /// The lines to show. Collapsed: the first line of the first `groupLimit` groups. Expanded: every group, at most
    /// `perGroupLimit` domains each, then one "+N" line for the rest. `hidden` counts every domain the closed state hides;
    /// `expandable` says whether opening adds anything at all.
    static func domainRows(_ groups: [DomainGroup], expanded: Bool, groupLimit: Int = domainGroupLimit,
                           perGroupLimit: Int = domainsPerGroupLimit)
        -> (rows: [DomainRow], hidden: Int, expandable: Bool) {
        func head(_ group: DomainGroup) -> DomainRow { DomainRow(group: group, line: group.primary, isPrimary: true) }
        let keep = max(0, perGroupLimit - 1)
        let open = groups.flatMap { group -> [DomainRow] in
            guard group.primary != nil else { return [head(group)] }
            let extras = group.extras.prefix(keep).map { DomainRow(group: group, line: $0, isPrimary: false) }
            let rest = group.extras.count - extras.count
            return [head(group)] + extras
                + (rest > 0 ? [DomainRow(group: group, line: nil, isPrimary: false, more: rest)] : [])
        }
        let closed = groups.prefix(max(0, groupLimit)).map(head)
        // Every domain the closed state hides, those an open group leaves to "+N in Vercel" included.
        let total = groups.reduce(0) { $0 + ($1.primary == nil ? 0 : 1 + $1.extras.count) }
        let hidden = total - closed.filter { $0.line != nil }.count
        return (expanded ? open : closed, hidden, open.count > closed.count)
    }

    /// Shortens every name to `maxCharacters`, but two different names never end up looking the same: when they
    /// would, both keep their full name.
    static func compactDomains(_ names: [String], maxCharacters: Int) -> [String] {
        distinct(names) { compactDomain($0, maxCharacters: maxCharacters) }
    }

    /// Applies `shorten` to each name; names whose short forms collide with another name's keep their full form.
    static func distinct(_ names: [String], _ shorten: (String) -> String) -> [String] {
        let short = names.map(shorten)
        var owners: [String: Set<String>] = [:]
        for (name, value) in zip(names, short) { owners[value, default: []].insert(name) }
        return zip(names, short).map { name, value in (owners[value]?.count ?? 0) > 1 ? name : value }
    }

    /// The label of each group: its own custom environment slug or branch name, whole (the view wraps and truncates
    /// it); nil for production and other. A branch named like a custom environment reads "<branchPrefix><name>",
    /// so two groups never share a label.
    static func groupLabels(_ groups: [DomainGroup], branchPrefix: String = "branch ") -> [String?] {
        let slugs = Set(groups.compactMap { group -> String? in
            if case .custom = group.environment { return group.name?.lowercased() }
            return nil
        })
        return groups.map { group in
            switch group.environment {
            case .custom: return group.name
            case .branch(let name): return slugs.contains(name.lowercased()) ? branchPrefix + name : name
            case .production, .other: return nil
            }
        }
    }

    /// The detail's domains once they loaded without error; until then (or after a failure) the list's: production
    /// aliases, branch aliases and the domains of preview custom environments.
    static func projectDomainEntries(list: Project, detail: Detail?) -> [DomainEntry] {
        if let detail, detail.domainError == nil, !detail.domains.isEmpty { return detail.domains }
        return list.domainEntries + list.branchEntries
            + (list.customEnvironments ?? []).filter(\.isPreview).flatMap(\.domains)
    }

    /// Custom environments exist on team plans above Hobby. The list may already carry them.
    static func readsCustomEnvironments(project: Project, teamID: String?, plan: String?) -> Bool {
        project.customEnvironments == nil && teamID != nil && plan?.lowercased() != "hobby"
    }

    /// What a secondary read of the project screen (domains, custom environments) records instead of failing the
    /// whole screen. A rate limit is recorded too, so it never blocks other reads; nil means rethrow (a rejected token).
    static func sideReadProblem(_ error: Error) -> ProjectsProblem? {
        if let limit = error as? RateLimit { return .rateLimited(limit.retryAt) }
        let problem = ProjectsProblem(error)
        return problem == .invalidToken ? nil : problem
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
        // A long first label keeps its leading words and its last word, which often tells siblings apart
        // ("portal…proveedores.example.com", "portal-de…staging.example.com").
        let words = first.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        if words.count > 2, let last = words.last, !last.isEmpty {
            let room = maxCharacters - registrable.count - last.count - 2
            var lead = ""
            for word in words.dropLast().dropLast() {
                let candidate = lead.isEmpty ? word : lead + "-" + word
                guard candidate.count <= room, !word.isEmpty else { break }
                lead = candidate
            }
            // Even when no lead fits, the first and last words stay: the last word is what identifies the name.
            return (lead.isEmpty ? words[0] : lead) + "…" + last + "." + registrable
        }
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
            case id, name, framework, updatedAt, alias, targets, latestDeployments, link, customEnvironments, avatar
        }

        private struct Alias: Decodable, Sendable {
            let domain: String?
            let environment: String?
            let target: String?
            let redirect: String?
            let gitBranch: String?
        }

        private struct Targets: Decodable {
            let production: Deployment?
        }

        let id: String
        let name: String
        let framework: String?
        let updatedAt: Date?
        /// Production domains: production aliases (a production-branch alias included), else the production target's.
        let domainEntries: [DomainEntry]
        /// Aliases of other branches, without Vercel's automatic -git- ones; they show until the detail loads.
        let branchEntries: [DomainEntry]
        let latestProduction: Deployment?
        /// The newest deploy of any target.
        let latestDeployment: Deployment?
        let repoURL: URL?
        let productionBranch: String?
        /// nil when the list leaves the key out; [] when the project has none.
        let customEnvironments: [CustomEnvironment]?
        /// The project's logo in Vercel, sanitized; nil when it has none.
        let avatar: String?
        /// "org/repo", lowercased, for a GitHub link; nil otherwise.
        let repoID: String?

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Key.self)
            guard let id = fields.vercelString(.id) else { throw ProjectsProblem.response }
            self.id = id
            name = fields.vercelString(.name) ?? id
            framework = fields.vercelString(.framework)
            updatedAt = fields.vercelDate(.updatedAt)
            avatar = ProjectIconCore.avatarKey(try? fields.decodeIfPresent(String.self, forKey: .avatar))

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

            customEnvironments = fields.contains(.customEnvironments)
                ? (try? fields.decode([Lossy<CustomEnvironment>].self, forKey: .customEnvironments))?.compactMap(\.value)
                : nil
            let link = try? fields.decode(Repository.self, forKey: .link)
            repoURL = link?.url
            repoID = link?.repoID
            let productionBranch = link?.productionBranch ?? production?.branch
            self.productionBranch = productionBranch
            // A preview custom environment's domain is never a production domain, whatever its alias claims.
            let environmentNames = Set((customEnvironments ?? []).filter(\.isPreview).flatMap(\.domains)
                .map { VercelCore.normalizedDomain($0.name) })
            let aliases = (try? fields.decode([Alias].self, forKey: .alias)) ?? []
            let entries = VercelCore.domainEntries(aliases.compactMap { alias -> DomainEntry? in
                guard let domain = alias.domain, !environmentNames.contains(VercelCore.normalizedDomain(domain)) else {
                    return nil
                }
                let branch = alias.gitBranch.flatMap { $0.isEmpty ? nil : $0 }
                if branch == nil {
                    guard (alias.environment ?? alias.target)?.lowercased() == "production" else { return nil }
                } else if branch != productionBranch && VercelCore.isGeneratedAlias(domain) {
                    return nil
                }
                return DomainEntry(name: domain, redirect: alias.redirect, gitBranch: branch)
            })
            let productionAliases = entries.filter {
                VercelCore.domainEnvironment($0, productionBranch: productionBranch) == .production
            }
            branchEntries = entries.filter {
                VercelCore.domainEnvironment($0, productionBranch: productionBranch) != .production
            }
            domainEntries = productionAliases.isEmpty
                ? VercelCore.domainEntries((production?.aliases ?? []).map { DomainEntry(name: $0) }) : productionAliases
        }

        var domains: [String] { domainEntries.map(\.name) }

        /// This project for the icon store. /v10 documents `avatar`, so a missing one means "no logo".
        func iconLink(teamID: String?) -> ProjectIconCore.Link {
            ProjectIconCore.link(projectID: id, teamID: teamID, name: name, repoID: repoID, avatar: avatar,
                                 avatarPresent: true)
        }
    }

    private struct Repository: Decodable {
        let url: URL?
        let productionBranch: String?
        /// "owner/name", lowercased, for a GitHub link only.
        let repoID: String?

        enum Key: String, CodingKey {
            case type, org, repo, repoOwner, projectName, projectNamespace, slug, repoUrl, url, productionBranch
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Key.self)
            let org = fields.vercelString(.org)
            let repo = fields.vercelString(.repo)
            let repoOwner = fields.vercelString(.repoOwner)
            productionBranch = fields.vercelString(.productionBranch)
            if fields.vercelString(.type)?.lowercased() == "github", let owner = org ?? repoOwner, let repo {
                repoID = "\(owner)/\(repo)".lowercased()
            } else {
                repoID = nil
            }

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

        /// Every field the project screen needs, of any environment.
        var entry: DomainEntry {
            DomainEntry(name: name, redirect: redirect, verified: verified, gitBranch: gitBranch,
                        customEnvironmentId: customEnvironmentId)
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
