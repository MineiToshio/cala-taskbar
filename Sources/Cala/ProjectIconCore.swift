import Foundation

/// Pure rules for project icons: the Vercel avatar of a project, or a monogram when there is none.
/// The store (ProjectIconStore) does the I/O; everything here is checked in Checks/Projects.
enum ProjectIconCore {
    /// One Vercel project, as either list read sees it.
    struct Link: Codable, Hashable, Sendable {
        let projectID: String
        /// team_…; nil means no fetch is possible.
        let teamID: String?
        /// The Vercel project name (the id when the read left it out).
        let name: String
        /// "org/repo", lowercased; GitHub links only.
        let repoID: String?
        /// The list's `avatar`, sanitized; nil means no logo.
        let avatar: String?
        /// The read carried `name` / `avatar`. A read that left a field out never erases a stored value.
        var hasName = true
        var hasAvatar = true
        var hasRepository = true

        private enum CodingKeys: String, CodingKey {
            case projectID, teamID, name, repoID, avatar, hasName, hasAvatar
        }

        init(projectID: String, teamID: String?, name: String?, repoID: String?, avatar: String?,
             hasName: Bool = true, hasAvatar: Bool = true, hasRepository: Bool = true) {
            self.projectID = projectID
            self.teamID = teamID
            self.name = name ?? projectID
            self.repoID = repoID?.lowercased()
            self.avatar = avatar
            self.hasName = hasName && name != nil
            self.hasAvatar = hasAvatar
            self.hasRepository = hasRepository
        }

        /// This read's fields over a stored link: fields the read left out keep their stored value.
        func merged(over stored: Link?) -> Link {
            guard let stored else { return self }
            return Link(projectID: projectID, teamID: teamID ?? stored.teamID,
                        name: hasName ? name : (stored.hasName ? stored.name : nil),
                        repoID: hasRepository ? repoID : stored.repoID, avatar: hasAvatar ? avatar : stored.avatar,
                        hasName: hasName || stored.hasName, hasAvatar: hasAvatar || stored.hasAvatar,
                        hasRepository: hasRepository || stored.hasRepository)
        }
    }

    /// The one way both list reads turn a project into a link.
    static func link(projectID: String, teamID: String?, name: String?, repoID: String?,
                     avatar rawAvatar: String?, avatarPresent: Bool, repositoryPresent: Bool = true) -> Link {
        Link(projectID: projectID, teamID: teamID, name: name, repoID: repoID, avatar: avatarKey(rawAvatar),
             hasAvatar: avatarPresent, hasRepository: repositoryPresent)
    }

    // MARK: Avatar value and URL

    private static let avatarCharacters = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
    private static let idCharacters = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")

    /// The `avatar` value, trimmed: 1...128 characters of [A-Za-z0-9._-], else nil.
    static func avatarKey(_ raw: String?) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), (1...128).contains(value.count),
              value.allSatisfy({ avatarCharacters.contains($0) }) else { return nil }
        return value
    }

    private static func validID(_ value: String?, prefix: String) -> Bool {
        guard let value, value.hasPrefix(prefix) else { return false }
        let rest = value.dropFirst(prefix.count)
        return (1...64).contains(rest.count) && rest.allSatisfy { idCharacters.contains($0) }
    }

    static func validProjectID(_ value: String) -> Bool { validID(value, prefix: "prj_") }
    static func validTeamID(_ value: String?) -> Bool { validID(value, prefix: "team_") }

    /// Vercel's project avatar route. It needs no auth; nil when any part is invalid or the project has no avatar.
    static func avatarURL(_ link: Link) -> URL? {
        guard link.avatar.flatMap(avatarKey) != nil, validProjectID(link.projectID), validTeamID(link.teamID),
              let team = link.teamID else { return nil }
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = "vercel.com"
        parts.path = "/api/www/avatar"
        parts.queryItems = [URLQueryItem(name: "projectId", value: link.projectID),
                            URLQueryItem(name: "teamId", value: team), URLQueryItem(name: "s", value: "64")]
        return parts.url
    }

    /// The scope's team when it is one, else the project's own team account, else nil.
    static func teamID(scope: String?, accountID: String?) -> String? {
        if validTeamID(scope) { return scope }
        if validTeamID(accountID) { return accountID }
        return nil
    }

    /// Vercel's "no avatar" dashed triangle, or the pattern it generates for unknown hashes.
    static func isVercelPlaceholder(_ bytes: Data) -> Bool {
        let head = String(decoding: bytes.prefix(1024), as: UTF8.self)
        return (head.contains(#"viewBox="0 0 20 20""#) && head.contains(#"stroke-dasharray="2 2""#))
            || (head.contains(#"shape-rendering="crispEdges""#) && head.contains(#"<rect width="64" height="64""#))
    }

    static func hasBoundedSVGExpansion(_ data: Data) -> Bool {
        let delegate = SVGExpansion()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        return parser.parse() && delegate.isBounded()
    }

    private final class SVGExpansion: NSObject, XMLParserDelegate {
        private var children: [[Int]] = []
        private var references: [Int: [String]] = [:]
        private var ids: [String: Int] = [:]
        private var parents: [Int] = []
        private var valid = true

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String]) {
            guard (children.isEmpty ? name == "svg" : !parents.isEmpty),
                  children.count < 4096, parents.count < 128 else {
                valid = false
                parser.abortParsing()
                return
            }
            let index = children.count
            children.append([])
            if let parent = parents.last { children[parent].append(index) }
            parents.append(index)
            if let id = attributes["id"], ids.updateValue(index, forKey: id) != nil {
                valid = false
                parser.abortParsing()
                return
            }
            if name == "use" {
                references[index] = attributes.compactMap { key, value in
                    guard key == "href" || key.hasSuffix(":href") else { return nil }
                    let href = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard href.hasPrefix("#") else { return nil }
                    return String(href.dropFirst()).removingPercentEncoding
                }
            }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            _ = parents.popLast()
        }

        func isBounded() -> Bool {
            guard valid, !children.isEmpty else { return false }
            var costs: [Int: Int] = [:]
            var visiting: Set<Int> = []
            func cost(_ index: Int, depth: Int) -> Int? {
                guard depth < 128 else { return nil }
                if let known = costs[index] { return known }
                guard visiting.insert(index).inserted else { return nil }
                defer { visiting.remove(index) }
                let targets = (references[index] ?? []).compactMap { ids[$0] }
                var total = 1
                for child in children[index] + targets {
                    guard let amount = cost(child, depth: depth + 1) else { return nil }
                    total += amount
                    guard total <= 8192 else { return nil }
                }
                costs[index] = total
                return total
            }
            return cost(0, depth: 0) != nil
        }
    }

    // MARK: Link map

    /// Upserts by projectID (fields a read left out keep their stored value). For each team in `completeTeams` (a
    /// nil team counts as ""), drops that team's links missing from the update. When `knownTeams` is the full team
    /// list, links of any other team go too. A partial or failed read removes nothing.
    static func merge(_ current: [String: Link], update: [Link], completeTeams: Set<String>,
                      knownTeams: Set<String>? = nil) -> [String: Link] {
        let updated = Set(update.map(\.projectID))
        var result = current.filter { id, link in
            let team = link.teamID ?? ""
            if let knownTeams, !knownTeams.contains(team), !updated.contains(id) { return false }
            return updated.contains(id) || !completeTeams.contains(team)
        }
        for link in update { result[link.projectID] = link.merged(over: result[link.projectID]) }
        return result
    }

    /// Links by repo and by name, built once whenever the links change.
    struct LinkIndex: Sendable {
        private var byRepo: [String: [Link]] = [:]
        private var byName: [String: [Link]] = [:]

        init(_ links: [String: Link] = [:]) {
            for link in links.values.sorted(by: { $0.projectID < $1.projectID }) {
                if let repo = link.repoID { byRepo[repo, default: []].append(link) }
                byName[link.name.lowercased(), default: []].append(link)
            }
        }

        /// The Vercel project behind a repo id ("org/repo"), stable across deploys: the same-name project, else the
        /// smallest id with an avatar, else the smallest id.
        func project(forRepo repo: String) -> Link? {
            let key = repo.lowercased()
            let matches = byRepo[key] ?? []
            let short = key.split(separator: "/").last.map(String.init) ?? key
            return matches.first { $0.name.lowercased() == short }
                ?? matches.first { $0.avatar != nil }
                ?? matches.first
        }

        /// A project by name, only when exactly one project has it.
        func project(named name: String) -> Link? {
            guard let matches = byName[name.lowercased()], matches.count == 1 else { return nil }
            return matches[0]
        }

        /// A repo id goes by repo; a plain key by unique name.
        func project(forKey key: String) -> Link? {
            key.contains("/") ? project(forRepo: key) : project(named: key)
        }
    }

    static func linkedProject(forKey key: String, links: [String: Link]) -> Link? {
        LinkIndex(links).project(forKey: key)
    }

    /// A fetched image applies only to the same project, the same avatar and the same link generation.
    static func shouldApply(fetched: (projectID: String, avatar: String, generation: Int),
                            current: [String: Link], generation: Int) -> Bool {
        fetched.generation == generation && current[fetched.projectID]?.avatar == fetched.avatar
    }

    // MARK: Display decisions from pixels

    struct Traits: Codable, Hashable, Sendable {
        /// The source's width in pixels (64 for vector images).
        let sourcePixels: Int
        /// Share of pixels with alpha above 0.1.
        let coverage: Double
        /// The four points 12 % in from each corner are opaque: the image fills the tile.
        let filledCorners: Bool
        /// Mean relative luminance of the opaque pixels.
        let luminance: Double
    }

    /// Reads a side×side RGBA buffer (premultiplied or straight alpha), drawn aspect-fit on a transparent background.
    static func traits(rgba: [UInt8], side: Int, sourcePixels: Int) -> Traits {
        guard side > 0, rgba.count >= side * side * 4 else {
            return Traits(sourcePixels: sourcePixels, coverage: 0, filledCorners: false, luminance: 0)
        }
        func alpha(_ x: Int, _ y: Int) -> Double { Double(rgba[(y * side + x) * 4 + 3]) / 255 }
        func linear(_ channel: Double) -> Double {
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        var covered = 0
        var opaque = 0
        var luminance = 0.0
        var weighted = 0.0
        var weight = 0.0
        for index in 0..<(side * side) {
            let a = Double(rgba[index * 4 + 3]) / 255
            guard a > 0.1 else { continue }
            covered += 1
            // Undo premultiplication; straight-alpha buffers stay within 0...1 after the clamp.
            let channels = (0..<3).map { min(1, Double(rgba[index * 4 + $0]) / 255 / a) }
            let value = 0.2126 * linear(channels[0]) + 0.7152 * linear(channels[1]) + 0.0722 * linear(channels[2])
            weighted += value * a
            weight += a
            if a > 0.9 {
                opaque += 1
                luminance += value
            }
        }
        let inset = Int((Double(side - 1) * 0.12).rounded())
        let far = side - 1 - inset
        let corners = [(inset, inset), (far, inset), (inset, far), (far, far)].allSatisfy { alpha($0.0, $0.1) > 0.9 }
        let mean = opaque > 0 ? luminance / Double(opaque) : (weight > 0 ? weighted / weight : 0)
        return Traits(sourcePixels: sourcePixels, coverage: Double(covered) / Double(side * side),
                      filledCorners: corners, luminance: mean)
    }

    /// An image that draws (almost) nothing is no logo.
    static func isUsable(_ traits: Traits) -> Bool { traits.coverage >= 0.02 }

    enum Plate: Equatable, Sendable { case fullBleed, neutral, light, dark }

    static func plate(for traits: Traits, dark: Bool) -> Plate {
        if traits.filledCorners && traits.sourcePixels >= 32 { return .fullBleed }
        if dark && traits.luminance < 0.25 { return .light }
        if !dark && traits.luminance > 0.85 { return .dark }
        return .neutral
    }

    /// Points for a logo on a plate: about 70 % of the 23 pt tile.
    static func glyphSide(for traits: Traits) -> Double { 16 }

    // MARK: Monogram

    private static let separators = Set<Character>(["-", "_", ".", " "])

    /// Two letters for a name; the owner of "org/repo" is dropped. Words split on - _ . space and camel case.
    /// Two or more words: their first letters ("cala-web" → "CW"). One word: its first two letters ("cala" → "Ca").
    static func initials(_ name: String) -> String {
        let base = name.split(separator: "/").last.map(String.init) ?? ""
        var words: [String] = []
        var current = ""
        var previous: Character?
        for character in base {
            if separators.contains(character) {
                if !current.isEmpty { words.append(current) }
                current = ""
            } else {
                if let previous, previous.isLowercase, character.isUppercase, !current.isEmpty {
                    words.append(current)
                    current = ""
                }
                current.append(character)
            }
            previous = character
        }
        if !current.isEmpty { words.append(current) }
        let posix = Locale(identifier: "en_US_POSIX")
        let kept = words.filter { $0.first.map { $0.isLetter || $0.isNumber } == true }
        if kept.count >= 2 { return kept.prefix(2).map { String($0.first!) }.joined().uppercased(with: posix) }
        if let word = kept.first {
            let first = String(word.first!).uppercased(with: posix)
            let second = word.dropFirst().first.flatMap { $0.isLetter || $0.isNumber ? $0 : nil }
            return first + (second.map { String($0).lowercased(with: posix) } ?? "")
        }
        guard let first = base.first(where: { !separators.contains($0) }) else { return "#" }
        return String(first).uppercased(with: posix)
    }

    // MARK: Retry

    enum Outcome: Equatable, Sendable { case ok, rejected, failed, transient }

    /// After a failed fetch: one hour, then a day. A rejected avatar waits for a new avatar value instead.
    static func retryDelay(failures: Int) -> TimeInterval { failures <= 1 ? 3_600 : 86_400 }
}
