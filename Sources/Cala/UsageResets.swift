import Foundation

struct UsageReset: Identifiable, Equatable {
    enum Kind: Hashable {
        case full, fable, other

        var title: String {
            switch self {
            case .full: return tx("Full reset", "Restablecimiento completo")
            case .fable: return tx("Fable reset", "Restablecimiento de Fable")
            case .other: return tx("Limit reset", "Restablecimiento de límite")
            }
        }

        var detail: String? {
            switch self {
            case .full: return tx("5-hour and weekly limits", "5 h y semanal")
            case .fable: return tx("5-hour and Fable limits", "5 h y cuota de Fable")
            case .other: return nil
            }
        }
    }

    let id: String
    let kind: Kind
    let expiresAt: Date?
    var count: Int = 1

    func available(at now: Date) -> Bool { expiresAt.map { $0 > now } ?? true }

    func urgent(at now: Date) -> Bool {
        guard let seconds = expiresAt?.timeIntervalSince(now) else { return false }
        return seconds > 0 && seconds < 48 * 3600
    }
}

struct UsageResetInventory: Equatable {
    var rows: [UsageReset] = []
    var unlistedCount = 0
    var eligible = true

    func available(at now: Date) -> [UsageReset] { rows.filter { $0.available(at: now) } }

    func count(at now: Date) -> Int {
        available(at: now).reduce(unlistedCount) { UsageResetInventory.add($0, $1.count) }
    }

    // The service may report a count alongside a capped list. Keep only the portion not represented by rows.
    static func codex(_ payload: [String: Any], rpc: Bool, at now: Date) -> Self? {
        let summary = rpc ? payload["rateLimitResetCredits"] as? [String: Any] : payload
        guard let summary, let count = integer(summary[rpc ? "availableCount" : "available_count"]), count >= 0 else { return nil }
        let credits = summary["credits"] as? [Any] ?? []
        var seen = Set<String>()
        let rows: [UsageReset] = credits.compactMap { credit in
            guard let credit = credit as? [String: Any], credit["status"] as? String == "available",
                  UsageJSON.boolean(credit[rpc ? "isSupportedByPlan" : "is_supported_by_plan"]) != false,
                  credit[rpc ? "resetType" : "reset_type"] as? String == (rpc ? "codexRateLimits" : "codex_rate_limits"),
                  let id = credit["id"] as? String, !id.isEmpty,
                  let rawExpiry = credit[rpc ? "expiresAt" : "expires_at"] else { return nil }
            let expiry: Date?
            if rawExpiry is NSNull {
                expiry = nil
            } else {
                let date = rpc ? integer(rawExpiry).flatMap { UsageJSON.date($0) }
                    : (rawExpiry as? String).flatMap(isoExpiry)
                guard let date, date > now else { return nil }
                expiry = date
            }
            guard seen.insert(id).inserted else { return nil }
            return UsageReset(id: id, kind: .full, expiresAt: expiry)
        }
        let accountedFor = credits.filter {
            guard let status = ($0 as? [String: Any])?["status"] as? String else { return true }
            return status == "available"
        }.count
        return Self(rows: rows.sorted(by: earlier), unlistedCount: max(0, count - accountedFor))
    }

    static func claude(_ payload: [String: Any]) -> Self? {
        guard let offer = payload["cedar_ember"] as? [String: Any], let eligible = UsageJSON.boolean(offer["eligible"]) else { return nil }
        guard eligible else { return Self(eligible: false) }

        struct Group: Hashable {
            let kind: UsageReset.Kind
            let expiry: Date
            let clears: Set<String>
            let givesBackWeekly: Bool
            let label: String?
        }
        var groups: [Group: UsageReset] = [:]
        var seen = Set<String>()
        for value in offer["grants"] as? [Any] ?? [] {
            guard let grant = value as? [String: Any], UsageJSON.boolean(grant["paused"]) != true,
                  let count = integer(grant["resets_left"]), count > 0,
                  let text = grant["ends_at"] as? String, let expiry = isoExpiry(text),
                  let id = grant["id"] as? String, !id.isEmpty, seen.insert(id).inserted else { continue }
            let clears = Set(grant["clears"] as? [String] ?? [])
            let givesBackWeekly = UsageJSON.boolean(grant["gives_back_weekly"]) == true
            let kind: UsageReset.Kind
            if clears.isSuperset(of: ["five_hour", "seven_day"]) { kind = .full }
            else if givesBackWeekly, clears.isSuperset(of: ["five_hour", "seven_day_overage_included"]) { kind = .fable }
            else { kind = .other }
            let group = Group(kind: kind, expiry: expiry, clears: clears, givesBackWeekly: givesBackWeekly,
                              label: kind == .other ? grant["label"] as? String : nil)
            if let existing = groups[group] {
                groups[group] = UsageReset(id: min(existing.id, id), kind: kind, expiresAt: expiry, count: add(existing.count, count))
            } else {
                groups[group] = UsageReset(id: id, kind: kind, expiresAt: expiry, count: count)
            }
        }
        return Self(rows: groups.values.sorted(by: earlier))
    }

    private static func earlier(_ lhs: UsageReset, _ rhs: UsageReset) -> Bool {
        guard let left = lhs.expiresAt else { return rhs.expiresAt == nil && lhs.id < rhs.id }
        guard let right = rhs.expiresAt else { return true }
        return left == right ? lhs.id < rhs.id : left < right
    }

    private static func integer(_ value: Any?) -> Int? { UsageJSON.number(value).flatMap(Int.init(exactly:)) }

    private static func isoExpiry(_ text: String) -> Date? {
        // Foundation's ISO parser can normalize invalid dates and accept a valid prefix with trailing junk.
        let pattern = #"\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?(?:Z|[+-](?:[01][0-9]|2[0-3]):?[0-5][0-9])\z"#
        guard text.range(of: pattern, options: .regularExpression) != nil else { return nil }
        let parts = text.prefix(19).split { "-T:".contains($0) }.compactMap { Int($0) }
        guard parts.count == 6 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let date = DateComponents(year: parts[0], month: parts[1], day: parts[2],
                                  hour: parts[3], minute: parts[4], second: parts[5])
        return date.isValidDate(in: calendar) ? UsageJSON.date(text) : nil
    }

    private static func add(_ lhs: Int, _ rhs: Int) -> Int {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? Int.max : sum
    }
}

enum UsageResetRefresh {
    case cycle, opened, retry, afterUse

    func isDue(at now: Date, lastAttempt: Date?) -> Bool {
        guard let lastAttempt else { return true }
        let elapsed = now.timeIntervalSince(lastAttempt)
        switch self {
        case .cycle, .retry: return elapsed >= 300
        case .opened: return elapsed > 60
        case .afterUse: return true
        }
    }
}

struct CodexResetAccount: Equatable {
    let id: String
    let subject: String?
    let user: String?

    init(_ account: QuotaAccount) {
        id = account.account
        subject = account.subject
        user = account.creatorUser
    }
}

struct CodexResetRead {
    var inventory: UsageResetInventory?
    // Only an account confirmed by the app-server authorizes that server's consume RPC.
    var rpcAccountID: String?
    var httpAccountID: String?

    static func rpc(_ payload: [String: Any], includeCredits: Bool, at now: Date) -> Self {
        Self(inventory: includeCredits ? UsageResetInventory.codex(payload, rpc: true, at: now) : nil,
             rpcAccountID: payload["accountId"] as? String)
    }

    func conflicts(with account: CodexResetAccount?) -> Bool {
        [rpcAccountID, httpAccountID].compactMap { $0 }.contains { $0 != account?.id }
    }
}

struct UsageResetState {
    var scope = UUID()
    var inventory: UsageResetInventory?
    var lastAttempt: Date?
    var loading = false
    var failed = false
    var couldNotLoad: Bool { !loading && (failed || (inventory == nil && lastAttempt != nil)) }
    var codexConsumeAccount: CodexResetAccount?
    var canConsume: Bool { codexConsumeAccount != nil }
    var consume: UsageResetOutcome?

    mutating func acceptCodex(_ read: CodexResetRead, requestedFor: CodexResetAccount?, activeAccount: CodexResetAccount?,
                              supportsConsume: Bool) {
        codexConsumeAccount = nil
        guard requestedFor == activeAccount, !read.conflicts(with: activeAccount) else {
            inventory = nil
            failed = true
            return
        }
        failed = read.inventory == nil
        guard let newInventory = read.inventory else { return }
        inventory = newInventory
        if supportsConsume, !newInventory.rows.isEmpty, let activeAccount, read.rpcAccountID == activeAccount.id {
            codexConsumeAccount = activeAccount
        }
    }
}

/// Service-queue access. Recording the key before sending makes a lost response safe to retry after restart.
final class CodexResetAttempts {
    let file: URL
    private var confirmedThisRun = Set<String>()

    init(file: URL) { self.file = file }

    struct Attempt {
        fileprivate let reference: String
        let account: CodexResetAccount
        let creditID: String
        let key: UUID

        func consume(isCurrentAccount: @escaping () -> Bool, clock: @escaping () -> Date = Date.init,
                     transport: (UsageProcess.RPC) -> UsageProcess.Result) -> UsageResetOutcome {
            var rejection: UsageResetOutcome?
            let request = UsageProcess.RPC(method: "account/rateLimits/read", params: ["excludeResetCreditDetails": false]) { reply in
                guard let payload = reply["result"] as? [String: Any] else {
                    rejection = .failed
                    return nil
                }
                let read = CodexResetRead.rpc(payload, includeCredits: true, at: clock())
                guard read.rpcAccountID == account.id, isCurrentAccount() else {
                    rejection = .accountChanged
                    return nil
                }
                guard read.inventory?.rows.contains(where: { $0.id == creditID }) == true else {
                    rejection = .creditUnavailable
                    return nil
                }
                return UsageProcess.RPC(method: "account/rateLimitResetCredit/consume",
                                        params: ["creditId": creditID, "idempotencyKey": key.uuidString])
            }
            let result = transport(request)
            if let rejection { return rejection }
            if result.timedOut { return .uncertain }
            return UsageResetOutcome(reply: UsageJSON.object(result.data))
        }
    }

    private struct Entry: Codable {
        let key: UUID
        var confirmed = false
    }

    private func reference(account: CodexResetAccount, creditID: String) throws -> String {
        let scope = try JSONEncoder().encode([account.id, creditID])
        return UsageCredentials.fingerprint(String(decoding: scope, as: UTF8.self))
    }

    func begin(account: CodexResetAccount, creditID: String) throws -> Attempt? {
        let reference = try reference(account: account, creditID: creditID)
        guard !confirmedThisRun.contains(reference) else { return nil }
        var saved = try read()
        let entry: Entry
        if let existing = saved[reference] {
            guard !existing.confirmed else { return nil }
            entry = existing
        } else {
            entry = Entry(key: UUID())
            saved[reference] = entry
            try write(saved)
        }
        return Attempt(reference: reference, account: account, creditID: creditID, key: entry.key)
    }

    func unspent(_ inventory: UsageResetInventory, account: CodexResetAccount) throws -> UsageResetInventory {
        let saved = try read()
        var inventory = inventory
        inventory.rows = try inventory.rows.filter {
            let reference = try reference(account: account, creditID: $0.id)
            return !confirmedThisRun.contains(reference) && saved[reference]?.confirmed != true
        }
        return inventory
    }

    func finish(_ attempt: Attempt, outcome: UsageResetOutcome) throws {
        guard outcome == .reset || outcome == .nothingToReset || outcome == .noCredit else { return }
        if outcome == .reset { confirmedThisRun.insert(attempt.reference) }
        var saved = try read()
        guard let entry = saved[attempt.reference], entry.key == attempt.key, !entry.confirmed else { return }
        saved[attempt.reference] = outcome == .reset ? Entry(key: attempt.key, confirmed: true) : nil
        try write(saved)
    }

    private func read() throws -> [String: Entry] {
        let data: Data
        do { data = try Data(contentsOf: file) }
        catch CocoaError.fileReadNoSuchFile { return [:] }
        let decoder = JSONDecoder()
        if let entries = try? decoder.decode([String: Entry].self, from: data) { return entries }
        return try decoder.decode([String: UUID].self, from: data).mapValues { Entry(key: $0) }
    }

    private func write(_ saved: [String: Entry]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(saved).write(to: file, options: .atomic)
    }
}

enum UsageResetOutcome: Equatable {
    case pending, reset, nothingToReset, noCredit, creditUnavailable, unsupported, accountChanged, uncertain, failed

    init(reply: [String: Any]?) {
        if let error = reply?["error"] as? [String: Any] {
            let message = (error["message"] as? String ?? "").lowercased()
            let unsupported = UsageJSON.number(error["code"]) == -32601
                || message.contains("unknown method") || message.contains("method not found")
            self = unsupported ? .unsupported : .failed
            return
        }
        switch (reply?["result"] as? [String: Any])?["outcome"] as? String {
        case "reset", "alreadyRedeemed": self = .reset
        case "nothingToReset": self = .nothingToReset
        case "noCredit": self = .noCredit
        default: self = .uncertain
        }
    }
}
