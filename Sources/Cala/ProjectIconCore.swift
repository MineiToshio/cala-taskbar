import Foundation

/// Pure rules for project icons: the Vercel avatar of a project, or a monogram when there is none.
/// The store (ProjectIconStore) does the I/O; everything here is checked in Checks/Projects.
enum ProjectIconCore {
    /// One Vercel project, as either list read sees it.
    struct Link: Codable, Hashable, Sendable {
        let projectID: String
        /// team_…; nil means no fetch is possible.
        let teamID: String?
        /// The Vercel project name.
        let name: String
        /// "org/repo", lowercased; GitHub links only.
        let repoID: String?
        /// The list's `avatar`, sanitized; nil means no logo.
        let avatar: String?

        init(projectID: String, teamID: String?, name: String, repoID: String?, avatar: String?) {
            self.projectID = projectID
            self.teamID = teamID
            self.name = name
            self.repoID = repoID?.lowercased()
            self.avatar = avatar
        }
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

    // MARK: Link map

    /// Upserts by projectID. For each team in `completeTeams` (a nil team counts as ""), drops that team's links
    /// missing from the update. A partial or failed read removes nothing.
    static func merge(_ current: [String: Link], update: [Link], completeTeams: Set<String>) -> [String: Link] {
        let updated = Set(update.map(\.projectID))
        var result = current.filter { id, link in
            updated.contains(id) || !completeTeams.contains(link.teamID ?? "")
        }
        for link in update { result[link.projectID] = link }
        return result
    }

    /// The Vercel project behind a row key: a repo id ("org/repo") or a project name. Stable across deploys.
    static func linkedProject(forKey key: String, links: [String: Link]) -> Link? {
        let key = key.lowercased()
        let byID = { (a: Link, b: Link) in a.projectID < b.projectID }
        if key.contains("/") {
            let matches = links.values.filter { $0.repoID == key }.sorted(by: byID)
            let short = key.split(separator: "/").last.map(String.init) ?? key
            return matches.first { $0.name.lowercased() == short }
                ?? matches.first { $0.avatar != nil }
                ?? matches.first
        }
        return links.values.filter { $0.name.lowercased() == key }.sorted(by: byID).first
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

    /// Points for a glyph on a plate: small sources are not blown up as far.
    static func glyphSide(for traits: Traits) -> Double { traits.sourcePixels >= 32 ? 17 : 16 }

    // MARK: Monogram

    private static let separators = Set<Character>(["-", "_", ".", " "])

    /// One or two letters for a name: the owner of "org/repo" is dropped; words split on - _ . space and camel case.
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
        if let word = kept.first { return String(word.first!).uppercased(with: posix) }
        guard let first = base.first(where: { !separators.contains($0) }) else { return "#" }
        return String(first).uppercased(with: posix)
    }

    /// FNV-1a 64 over the lowercased UTF-8 key.
    static func colorIndex(_ key: String, count: Int = 8) -> Int {
        guard count > 0 else { return 0 }
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in key.lowercased().utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return Int(hash % UInt64(count))
    }

    /// Letter colours; the tile is the same colour at 0.20 → 0.08 over the card.
    static let monogramPalette: [(light: UInt32, dark: UInt32)] = [
        (0x4448A6, 0xB8BDFF), (0x005E7A, 0x79D6F2), (0x456329, 0xB5D88E), (0x8A3F14, 0xFFC281),
        (0x9C2F4B, 0xFFA8BD), (0x7139A6, 0xDAB4FF), (0x006158, 0x6FE0CF), (0x4A5568, 0xC3CCDA)
    ]

    static func relativeLuminance(_ rgb: UInt32) -> Double {
        func linear(_ shift: UInt32) -> Double {
            let channel = Double((rgb >> shift) & 255) / 255
            return channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(16) + 0.7152 * linear(8) + 0.0722 * linear(0)
    }

    static func contrastRatio(_ a: UInt32, _ b: UInt32) -> Double {
        let (x, y) = (relativeLuminance(a), relativeLuminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    /// `base` moved `amount` of the way toward `tint`, per channel (sRGB).
    static func blend(_ base: UInt32, toward tint: UInt32, amount: Double) -> UInt32 {
        var result: UInt32 = 0
        for shift: UInt32 in [16, 8, 0] {
            let from = Double((base >> shift) & 255)
            let to = Double((tint >> shift) & 255)
            result |= UInt32((from + (to - from) * amount).rounded()) << shift
        }
        return result
    }

    // MARK: Retry

    enum Outcome: Equatable, Sendable { case ok, rejected, failed, transient }

    /// After a rejected or failed fetch: one hour, then a day.
    static func retryDelay(failures: Int) -> TimeInterval { failures <= 1 ? 3_600 : 86_400 }
}
