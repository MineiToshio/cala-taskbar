import Foundation
import CoreFoundation

enum UsageJSON {
    static func object(_ data: Data) -> [String: Any]? { (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] }
    static func number(_ value: Any?) -> Double? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { return nil }
        return n.doubleValue
    }
    static func boundedDate(_ value: Date?) -> Date? {
        guard let value, value.timeIntervalSince1970.isFinite, value.timeIntervalSince1970 >= 0, value.timeIntervalSince1970 < 253_402_300_800 else { return nil }
        return value
    }
    static func observationDate(_ value: Date?, now: Date) -> Date? {
        guard let value = boundedDate(value), value <= now.addingTimeInterval(5) else { return nil }
        return value
    }
    private static let fractionalDates: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let wholeDates = ISO8601DateFormatter()
    static func date(_ value: Any?) -> Date? {
        if let n = number(value), n > 0 { return boundedDate(Date(timeIntervalSince1970: n)) }
        guard let s = value as? String else { return nil }
        return boundedDate(fractionalDates.date(from: s) ?? wholeDates.date(from: s))
    }
    static func window(_ id: String, _ title: String, _ used: Any?, _ reset: Any?, durationMinutes: Double? = nil) -> UsageWindow? {
        guard let n = number(used) else { return nil }
        return UsageWindow(id: id, title: title, used: max(0, min(100, n)), resetsAt: date(reset), durationMinutes: durationMinutes)
    }
    private static func scopeValue(_ value: Any?) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    static func boolean(_ value: Any?) -> Bool? {
        guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }

    private static func applicability(_ object: [String: Any], meter: String) -> UsageReading.Applicability {
        if boolean(object[meter + "_applicable"]) == false { return .absent }
        if object[meter + "_status"] as? String == "inactive" { return .inactive }
        return boolean(object[meter + "_applicable"]) == true ? .present : .unknown
    }

    private static func capture(_ object: [String: Any], id: String, duration: Double?, used: Any?, reset: Any?,
                                received: Date, calculated: Bool = false, displayID: String? = nil) -> UsageReading.Meter {
        let timestamp = object["timestamp"] ?? object["observed_at"] ?? object["observedAt"]
        return UsageReading.Meter(id: id, durationMinutes: duration, used: number(used), reset: date(reset),
                                  date: timestamp == nil ? received : (date(timestamp) ?? .distantPast),
                                  calculated: calculated, inactive: object["status"] as? String == "inactive", displayID: displayID)
    }

    static func claude(_ obj: [String: Any], at date: Date, local: Bool = false) -> UsageReading {
        var windows: [UsageWindow] = []
        var quota = UsageReading.Payload(plan: obj["plan_type"] as? String,
                                         short: applicability(obj, meter: "five_hour"),
                                         weekly: applicability(obj, meter: "seven_day"),
                                         hardBlockUntil: boolean(obj["hard_blocked"]) == true ? Self.date(obj["unlock_at"]) : nil)
        if let limits = obj["limits"] as? [[String: Any]], !limits.isEmpty {
            var seen = Set<String>()
            for limit in limits {
                let kind = limit["kind"] as? String ?? ""
                let id: String
                let title: String
                switch kind {
                case "session":
                    id = kind
                    title = "5-hour session"
                case "weekly_all":
                    id = kind
                    title = "Weekly · all models"
                case "weekly_scoped":
                    let model = (limit["scope"] as? [String: Any])?["model"] as? [String: Any]
                    let name = scopeValue(model?["display_name"])
                    if let modelID = scopeValue(model?["id"]) {
                        id = "\(kind):id:\(modelID)"
                    } else if let name {
                        id = "\(kind):name:\(name.lowercased())"
                    } else {
                        id = UsageWindow.unidentifiedClaudeScope
                    }
                    title = "Weekly · " + (name ?? "model")
                default: continue
                }
                quota.windows.append(capture(limit, id: id, duration: kind == "session" ? 300 : 10080,
                                             used: limit["percent"], reset: limit["resets_at"], received: date))
                if let w = window(id, title, limit["percent"], limit["resets_at"]), seen.insert(id).inserted { windows.append(w) }
            }
        } else {
            for (key, title) in [("five_hour", "5-hour session"), ("seven_day", "Weekly · all models"),
                                 ("seven_day_opus", "Weekly · Opus"), ("seven_day_sonnet", "Weekly · Sonnet")] {
                guard let d = obj[key] as? [String: Any] else { continue }
                let used = d[local ? "used_percentage" : "utilization"]
                if !d.isEmpty {
                    quota.windows.append(capture(d, id: key, duration: key == "five_hour" ? 300 : 10080,
                                                 used: used, reset: d["resets_at"], received: date))
                }
                if let w = window(key, title, used, d["resets_at"]) { windows.append(w) }
            }
        }
        return UsageReading(windows: windows, plan: nil, date: date,
                            apiDate: local ? nil : date, quota: quota)
    }
    static func codex(_ obj: [String: Any], at date: Date, format: String) -> UsageReading {
        var windows: [UsageWindow] = []
        var quota = UsageReading.Payload(short: applicability(obj, meter: "five_hour"),
                                         weekly: applicability(obj, meter: "seven_day"),
                                         hardBlockUntil: boolean(obj["hard_blocked"]) == true ? Self.date(obj["unlock_at"]) : nil)
        for key in ["primary", "secondary"] {
            guard let d = obj[key + (format == "http" ? "_window" : "")] as? [String: Any], !d.isEmpty else { continue }
            let duration = number(d[format == "rpc" ? "windowDurationMins" : (format == "http" ? "limit_window_seconds" : "window_minutes")])
            let used = d[format == "rpc" ? "usedPercent" : "used_percent"]
            var reset = d[format == "rpc" ? "resetsAt" : (format == "http" ? "reset_at" : "resets_at")]
            let calculated = reset == nil && number(d["reset_after_seconds"]) != nil
            var capturedReset = reset
            if calculated, let after = number(d["reset_after_seconds"]) {
                reset = date.timeIntervalSince1970 + after
                let meterDate = Self.date(d["timestamp"] ?? d["observed_at"] ?? d["observedAt"]) ?? date
                capturedReset = meterDate.timeIntervalSince1970 + after
            }
            let scope = (d["scope"] is NSNull ? nil : d["scope"]) ?? obj["scope"]
            let scoped = scope as? [String: Any]
            let model = scoped?["model"] as? [String: Any]
            let modelID = [d["model_id"], d["modelId"], model?["id"], obj["model_id"], obj["modelId"]]
                .lazy.compactMap(scopeValue).first
            let id: String
            if let modelID { id = "model:" + modelID }
            else if scope == nil || scope is NSNull || scope as? String == "all" || scope as? String == "shared" { id = "shared" }
            else { id = "unidentified" }
            quota.windows.append(capture(d, id: id, duration: duration.map { format == "http" ? $0 / 60 : $0 },
                                         used: used, reset: capturedReset, received: date, calculated: calculated, displayID: key))
            guard let duration, duration > 0 else { continue }
            let minutes = format == "http" ? duration / 60 : duration
            let title = minutes == 300 ? "5-hour session" : (minutes == 10080 ? "Weekly" : String(format: "%g h", minutes / 60))
            if let w = window(key, title, used, reset, durationMinutes: minutes) { windows.append(w) }
        }
        return UsageReading(windows: windows, plan: obj[format == "rpc" ? "planType" : "plan_type"] as? String,
                            date: date, apiDate: format == "local" ? nil : date, quota: quota)
    }

    struct CodexRollout {
        enum Identity: Int { case foreign, matching, unlabeled }

        let reading: UsageReading
        let accounts: Set<String>
        let subjects: Set<String>
        var creator: (account: String?, user: String?)?

        func identity(for active: QuotaAccount?) -> Identity {
            let row = Self.identity(accounts: accounts, subjects: subjects, active: active)
            let file = Self.creatorIdentity(account: creator?.account, user: creator?.user, active: active)
            return Self.combined(row, file)
        }

        static func identity(accounts: Set<String>, subjects: Set<String>, active: QuotaAccount?) -> Identity {
            if accounts.isEmpty && subjects.isEmpty { return .unlabeled }
            guard let active, accounts == [active.account], subjects.isEmpty || subjects == Set([active.subject].compactMap { $0 }) else {
                return .foreign
            }
            return .matching
        }

        /// The identity a rollout's opening `session_meta` record names for the whole file.
        ///
        /// Codex writes the creating account and ChatGPT user there; its `token_count` events carry no identity. The
        /// user is compared with the active login's ChatGPT user id (not the token subject, a different namespace), so
        /// a workspace account shared by several users is trusted only for the same user. A user the active login
        /// cannot confirm leaves the file unlabeled, never trusted. With no readable active login (an `auth.json`
        /// being rewritten on token refresh) nothing can be compared, so nothing is foreign either: the importer does
        /// not scan without a login, and offline replay keeps such files unlabeled.
        static func creatorIdentity(account: String?, user: String?, active: QuotaAccount?) -> Identity {
            if account == nil && user == nil { return .unlabeled }
            guard let active else { return .unlabeled }
            if let account, account != active.account { return .foreign }
            if let user, let known = active.creatorUser, user != known { return .foreign }
            guard account != nil, user == nil || active.creatorUser != nil else { return .unlabeled }
            return .matching
        }

        /// A row's identity from its own ids and its file's: either side foreign is foreign, otherwise a match wins.
        static func combined(_ row: Identity, _ file: Identity) -> Identity {
            if row == .foreign || file == .foreign { return .foreign }
            return row == .matching || file == .matching ? .matching : .unlabeled
        }
    }

    /// The creator ids of a rollout's opening `session_meta` record, or nil when the line is not one.
    static func codexSessionCreator(_ object: [String: Any]) -> (account: String?, user: String?)? {
        guard object["type"] as? String == "session_meta", let payload = object["payload"] as? [String: Any] else { return nil }
        return (identifier(payload["creator_account_id"]), identifier(payload["creator_user_id"]))
    }

    private static func identifier(_ value: Any?) -> String? {
        guard let text = value as? String, !text.isEmpty, text.utf8.count <= 256 else { return nil }
        return text
    }

    /// The active Codex login from `auth.json`. Claims are used only as a local partition hint, never as authentication.
    static func codexAccount(_ auth: [String: Any]?) -> QuotaAccount? {
        guard let tokens = auth?["tokens"] as? [String: Any],
              let account = identifier(tokens["account_id"]) else { return nil }
        var claims: [String: Any]?
        if let token = tokens["id_token"] as? String, token.utf8.count <= 32_768,
           let payload = token.split(separator: ".").dropFirst().first {
            var base64 = payload.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
            claims = Data(base64Encoded: base64).flatMap { object($0) }
        }
        let subject = identifier(tokens["user_id"]) ?? identifier(claims?["sub"])
        let openAI = claims?["https://api.openai.com/auth"] as? [String: Any]
        let creatorUser = identifier(openAI?["chatgpt_user_id"]) ?? identifier(openAI?["user_id"])
        return QuotaAccount(account: account, subject: subject, creatorUser: creatorUser)
    }

    /// Shared filter for realtime rollout reads and bounded history import.
    static func codexRollout(_ line: Data) -> CodexRollout? {
        guard line.range(of: Data("token_count".utf8)) != nil,
              let object = object(line) else { return nil }
        return codexRollout(object)
    }

    static func codexRollout(_ object: [String: Any], ids: (accounts: Set<String>, subjects: Set<String>)? = nil) -> CodexRollout? {
        guard object["type"] as? String == "event_msg",
              let payload = object["payload"] as? [String: Any], payload["type"] as? String == "token_count",
              let limits = payload["rate_limits"] as? [String: Any],
              limits["limit_id"] == nil || limits["limit_id"] is NSNull || limits["limit_id"] as? String == "codex",
              let time = date(object["timestamp"]) else { return nil }
        let ids = ids ?? rolloutIDs(object)
        return CodexRollout(reading: codex(limits, at: time, format: "local"), accounts: ids.accounts, subjects: ids.subjects)
    }

    static func rolloutIDs(_ object: [String: Any]) -> (accounts: Set<String>, subjects: Set<String>) {
        var accounts = Set<String>()
        var subjects = Set<String>()
        var nested: [Any] = [object]
        while let value = nested.popLast() {
            if let fields = value as? [String: Any] {
                for key in ["account_id", "accountId"] {
                    if let id = scopeValue(fields[key]) { accounts.insert(id) }
                }
                for key in ["user_id", "userId", "subject"] {
                    if let id = scopeValue(fields[key]) { subjects.insert(id) }
                }
                nested.append(contentsOf: fields.values)
            } else if let values = value as? [Any] {
                nested.append(contentsOf: values)
            }
        }
        return (accounts, subjects)
    }
}

extension UsageWindow {
    // Older display caches contain titles in the language active when they were written.
    var titleKey: String {
        switch title {
        case "Sesión de 5 horas": return "5-hour session"
        case "Semanal": return "Weekly"
        case "Semanal · todos los modelos": return "Weekly · all models"
        case "Semanal · modelo": return "Weekly · model"
        default:
            let prefix = "Semanal · "
            if title.hasPrefix(prefix) { return "Weekly · " + title.dropFirst(prefix.count) }
            return title
        }
    }

    var localizedTitle: String {
        let key = titleKey
        switch key {
        case "5-hour session": return tx(key, "Sesión de 5 horas")
        case "Weekly": return tx(key, "Semanal")
        case "Weekly · all models": return tx(key, "Semanal · todos los modelos")
        case "Weekly · model": return tx(key, "Semanal · modelo")
        default:
            let prefix = "Weekly · "
            return key.hasPrefix(prefix) ? tx(prefix, "Semanal · ") + key.dropFirst(prefix.count) : key
        }
    }
}
