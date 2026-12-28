import CryptoKit
import Foundation

enum NeonProblem: Error, Equatable, Sendable {
    case toolMissing, nodeMissing, nodeOutdated, signedOut, offline, timeout, rateLimited, unexpected
}

enum NeonQuota {
    // Free plan quotas per project and cycle. https://neon.com/docs/introduction/plans (2026-12-23)
    static let transferLimit = 5_000_000_000.0
    static let computeLimit = 360_000.0

    enum Metric: String, CaseIterable, Codable, Sendable { case transfer, compute }
    enum Plan: Equatable, Sendable { case free, other, unknown }
    enum Level: Int, Codable, Comparable, Sendable {
        case ok = 0, pace, warning, critical, limit
        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    struct Cycle: Equatable, Sendable { var start: Date?; var end: Date }

    struct Organization: Equatable, Sendable {
        var id: String
        var name: String
        var plan: String?
    }

    struct ListedProject: Equatable, Sendable {
        var id: String
        var name: String
    }

    struct Project: Identifiable, Equatable, Sendable {
        var id: String
        var name: String
        var orgID: String
        var orgName: String
        var plan: Plan
        var transferBytes: Double?
        var computeSeconds: Double?
        var cycle: Cycle?
        /// Time of the displayed quota data, even when a newer attempt fails.
        var readAt: Date?
        var lastReadFailed = false
        var lastAttemptAt: Date? = nil
    }

    struct Snapshot: Equatable, Sendable {
        var projects: [Project]
        var orgCount: Int
        var unreadProjects: Int
        var unreadOrgs: Int
        /// Last successful read. Failed attempts still carry progress for the next read.
        var readAt: Date?
    }

    struct Meter: Equatable, Sendable {
        let metric: Metric
        let used: Double
        let limit: Double?
        let level: Level
        let runOut: Date?
        var fraction: Double? { limit.map { used / $0 } }
        var remaining: Double? { limit.map { max(0, $0 - used) } }
        var leftPercent: Int? {
            guard let limit else { return nil }
            guard used < limit else { return 0 }
            return max(1, Int(floor((limit - used) / limit * 100 + 1e-9)))
        }
    }

    enum Freshness: Equatable { case current, stale, cycleEnded, neverRead }

    struct BarItem: Equatable, Sendable {
        let projectName: String
        let metric: Metric
        let level: Level
        let leftPercent: Int
        let stale: Bool
    }

    struct AlertRecord: Codable, Equatable {
        var cycleEnd: Date
        var level: Level
    }

    struct Alert: Equatable, Sendable {
        let key: String
        let projectName: String
        let metric: Metric
        let level: Level
        let used: Double
        let limit: Double
        let leftPercent: Int
        let cycleEnd: Date
        let runOut: Date?
        var notificationID: String { "neon|\(key)|\(Int(cycleEnd.timeIntervalSince1970))|\(level.rawValue)" }
    }

    static func organizations(_ data: Data) throws -> [Organization] {
        try list(data, key: .organizations) { entry, id in
            Organization(id: id, name: entry.name ?? id, plan: entry.plan)
        }
    }

    static func projectList(_ data: Data) throws -> [ListedProject] {
        try list(data, key: .projects) { entry, id in
            ListedProject(id: id, name: entry.name ?? id)
        }
    }

    static func project(_ data: Data, listed: ListedProject, org: Organization, readAt: Date) throws -> Project {
        let root = try JSONDecoder().decode(Entry.self, from: data)
        let entry = root.containsProject ? root.project : root
        guard let entry, let id = entry.id, validID(id), id == listed.id else { throw NeonProblem.unexpected }
        return Project(id: id, name: entry.name ?? listed.name, orgID: org.id, orgName: org.name,
                       plan: plan(project: entry.subscription, organization: org.plan),
                       transferBytes: entry.transfer, computeSeconds: entry.compute,
                       cycle: entry.cycle, readAt: readAt)
    }

    static func plan(project: String?, organization: String?) -> Plan {
        let values = [project, organization].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty && $0 != "unknown" }
        let free = values.filter { $0.range(of: #"^free(_v[0-9]+)?$"#, options: .regularExpression) != nil }
        if values.isEmpty { return .unknown }
        if free.isEmpty { return .other }
        return free.count == values.count ? .free : .unknown
    }

    static func validID(_ id: String) -> Bool {
        let bytes = id.utf8
        guard (1...128).contains(bytes.count), let first = bytes.first, isAlphanumeric(first) else { return false }
        return bytes.dropFirst().allSatisfy { isAlphanumeric($0) || $0 == 45 || $0 == 95 }
    }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }

    private struct ListEnvelope: Decodable {
        enum Key: String, CodingKey { case organizations, projects, data, items }
        let fields: KeyedDecodingContainer<Key>

        init(from decoder: Decoder) throws { fields = try decoder.container(keyedBy: Key.self) }
    }

    private static func list<T>(_ data: Data, key: ListEnvelope.Key, map: (Entry, String) -> T) throws -> [T] {
        let decoder = JSONDecoder()
        let entries: [Entry]
        if let direct = try? decoder.decode([Entry].self, from: data) {
            entries = direct
        } else {
            let envelope = try decoder.decode(ListEnvelope.self, from: data)
            guard let wrapped = [key, .data, .items].lazy.compactMap({
                try? envelope.fields.decode([Entry].self, forKey: $0)
            }).first else { throw NeonProblem.unexpected }
            entries = wrapped
        }
        var seen = Set<String>()
        let valid = entries.compactMap { entry -> T? in
            guard let id = entry.id, validID(id), seen.insert(id).inserted else { return nil }
            return map(entry, id)
        }
        if !entries.isEmpty && valid.isEmpty { throw NeonProblem.unexpected }
        return valid
    }

    private struct Entry: Decodable {
        enum Key: String, CodingKey {
            case id, name, plan, project, owner
            case subscription = "subscription_type"
            case transfer = "data_transfer_bytes"
            case compute = "compute_time_seconds"
            case start = "consumption_period_start"
            case end = "consumption_period_end"
        }

        private let fields: KeyedDecodingContainer<Key>?
        init(from decoder: Decoder) throws { fields = try? decoder.container(keyedBy: Key.self) }

        var id: String? { text(.id) }
        var name: String? { text(.name) }
        var plan: String? { text(.plan) }
        var containsProject: Bool { fields?.contains(.project) == true }
        var project: Entry? { try? fields?.decode(Entry.self, forKey: .project) }
        var subscription: String? {
            guard let owner = try? fields?.nestedContainer(keyedBy: Key.self, forKey: .owner) else { return nil }
            return try? owner.decode(String.self, forKey: .subscription)
        }
        var transfer: Double? { number(.transfer) }
        var compute: Double? { number(.compute) }
        var cycle: Cycle? {
            guard let end = date(.end) else { return nil }
            let start = date(.start).flatMap { $0 < end ? $0 : nil }
            return Cycle(start: start, end: end)
        }

        private func text(_ key: Key) -> String? {
            guard let text = try? fields?.decode(String.self, forKey: key), !text.isEmpty else { return nil }
            return text
        }

        private func number(_ key: Key) -> Double? {
            let parsed = (try? fields?.decode(Double.self, forKey: key)) ?? text(key).flatMap { Double($0) }
            guard let parsed, parsed.isFinite, parsed >= 0 else { return nil }
            return parsed
        }

        private func date(_ key: Key) -> Date? {
            guard let text = text(key) else { return nil }
            let format = ISO8601DateFormatter()
            format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = format.date(from: text) { return date }
            format.formatOptions = [.withInternetDateTime]
            return format.date(from: text)
        }
    }

    static func meter(_ metric: Metric, of project: Project, now: Date) -> Meter? {
        let value = metric == .transfer ? project.transferBytes : project.computeSeconds
        guard let used = value, used.isFinite, used >= 0 else { return nil }
        guard project.plan == .free else { return Meter(metric: metric, used: used, limit: nil, level: .ok, runOut: nil) }

        let limit = metric == .transfer ? transferLimit : computeLimit
        let runOut = projectedRunOut(project, used: used, limit: limit, now: now)
        let level: Level
        switch used / limit {
        case 1...: level = .limit
        case 0.9...: level = .critical
        case 0.75...: level = .warning
        default: level = runOut == nil ? .ok : .pace
        }
        return Meter(metric: metric, used: used, limit: limit, level: level, runOut: runOut)
    }

    private static func projectedRunOut(_ project: Project, used: Double, limit: Double, now: Date) -> Date? {
        guard used > 0, used < limit, freshness(project, now: now) == .current,
              let cycle = project.cycle, let start = cycle.start, let readAt = project.readAt else { return nil }
        let elapsed = readAt.timeIntervalSince(start)
        guard elapsed > 0, elapsed >= 3 * 86_400 || used >= limit * 0.1 else { return nil }
        let projection = readAt.addingTimeInterval((limit - used) / (used / elapsed))
        return projection < cycle.end ? projection : nil
    }

    static func freshness(_ project: Project, now: Date) -> Freshness {
        if let cycle = project.cycle, cycle.end <= now { return .cycleEnded }
        guard let readAt = project.readAt else { return .neverRead }
        let age = now.timeIntervalSince(readAt)
        return age < -5 || age > 3 * 3_600 ? .stale : .current
    }

    static func sorted(_ projects: [Project], now: Date) -> [Project] {
        projects.map { project in (project, highestMeter(of: project, now: now)) }
            .sorted(by: ranksBefore)
            .map { $0.0 }
    }

    /// The project with the least quota left in an unexpired cycle.
    static func worst(_ projects: [Project], now: Date) -> (Project, Meter)? {
        var worst: (Project, Meter)?
        for project in projects where freshness(project, now: now) != .cycleEnded {
            for metric in Metric.allCases {
                guard let candidate = meter(metric, of: project, now: now), let fraction = candidate.fraction else { continue }
                if let (currentProject, currentMeter) = worst, let currentFraction = currentMeter.fraction {
                    if fraction < currentFraction { continue }
                    if fraction == currentFraction && !nameRanksBefore(project, currentProject) { continue }
                }
                worst = (project, candidate)
            }
        }
        return worst
    }

    private static func highestMeter(of project: Project, now: Date) -> Meter? {
        Metric.allCases.compactMap { meter($0, of: project, now: now) }
            .filter { $0.fraction != nil }
            .min {
                if $0.level != $1.level { return $0.level > $1.level }
                return ($0.fraction ?? 0) > ($1.fraction ?? 0)
            }
    }

    private static func ranksBefore(_ lhs: (Project, Meter?), _ rhs: (Project, Meter?)) -> Bool {
        if lhs.1?.level != rhs.1?.level {
            return (lhs.1?.level.rawValue ?? -1) > (rhs.1?.level.rawValue ?? -1)
        }
        if lhs.1?.fraction != rhs.1?.fraction { return (lhs.1?.fraction ?? -1) > (rhs.1?.fraction ?? -1) }
        return nameRanksBefore(lhs.0, rhs.0)
    }

    private static func nameRanksBefore(_ lhs: Project, _ rhs: Project) -> Bool {
        let name = lhs.name.localizedStandardCompare(rhs.name)
        if name != .orderedSame { return name == .orderedAscending }
        return lhs.id < rhs.id
    }

    static func barItem(_ snapshot: Snapshot?, now: Date) -> BarItem? {
        guard let snapshot else { return nil }
        let inCycle = snapshot.projects.filter {
            let state = freshness($0, now: now)
            return state == .current || state == .stale
        }
        guard let (project, meter) = worst(inCycle, now: now), meter.level >= .warning,
              let percent = meter.leftPercent else { return nil }
        return BarItem(projectName: project.name, metric: meter.metric, level: meter.level,
                       leftPercent: percent, stale: freshness(project, now: now) == .stale)
    }

    static func sameCycle(_ lhs: Date, _ rhs: Date) -> Bool { abs(lhs.timeIntervalSince(rhs)) < 86_400 }

    static func alertKey(projectID: String, metric: Metric) -> String {
        let input = Data("\(projectID)|\(metric.rawValue)".utf8)
        return SHA256.hash(data: input).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    static func planAlerts(_ snapshot: Snapshot, records: [String: AlertRecord], now: Date)
        -> (alerts: [Alert], records: [String: AlertRecord]) {
        // Free cycles are monthly. Allow two months of clock drift before treating a date as invalid.
        let latestCycleEnd = now.addingTimeInterval(62 * 86_400)
        var next = records.filter {
            $0.value.cycleEnd <= latestCycleEnd && now.timeIntervalSince($0.value.cycleEnd) <= 40 * 86_400
        }
        var alerts: [Alert] = []
        for project in snapshot.projects where freshness(project, now: now) == .current {
            guard project.plan == .free, let cycle = project.cycle, cycle.end <= latestCycleEnd else { continue }
            for metric in Metric.allCases {
                guard let meter = meter(metric, of: project, now: now),
                      let limit = meter.limit, let leftPercent = meter.leftPercent else { continue }
                let key = alertKey(projectID: project.id, metric: metric)
                let record = AlertRecord(cycleEnd: cycle.end, level: meter.level)
                guard let previous = next[key] else {
                    next[key] = record
                    continue
                }
                let same = sameCycle(previous.cycleEnd, cycle.end)
                guard meter.level > (same ? previous.level : .ok) else {
                    if !same { next[key] = record }
                    continue
                }
                alerts.append(Alert(key: key, projectName: project.name, metric: metric, level: meter.level,
                                    used: meter.used, limit: limit, leftPercent: leftPercent,
                                    cycleEnd: cycle.end, runOut: meter.runOut))
            }
        }
        return (alerts, next)
    }

    static func nextAutomaticRead(lastAttempt: Date, failures: Int) -> Date {
        let minutes: Int
        switch failures {
        case ...0: minutes = 60
        case 1...7: minutes = 5 << (failures - 1)
        default: minutes = 360
        }
        return lastAttempt.addingTimeInterval(Double(minutes * 60))
    }

    static func problem(status: Int32, stderr: String, timedOut: Bool, launchFailed: Bool) -> NeonProblem? {
        if launchFailed { return .toolMissing }
        if timedOut { return .timeout }
        if status == 126 || status == 127 { return .nodeMissing }
        guard status != 0 else { return nil }
        let error = stderr.lowercased()
        if error.contains("requires node.js") { return .nodeOutdated }
        if ["could not reach the neon", "fetch failed", "enotfound"].contains(where: error.contains) { return .offline }
        if error.contains("request timed out") { return .timeout }
        if ["http 429", "too many requests", "rate limit"].contains(where: error.contains) { return .rateLimited }
        if ["interactive auth in ci", "authentication failed", "rejected the stored session",
            "not signed in", "no refresh token", "http 401"].contains(where: error.contains) { return .signedOut }
        return .unexpected
    }
}
