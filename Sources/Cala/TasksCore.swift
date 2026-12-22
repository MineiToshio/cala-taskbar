import Foundation

// Pure Google Tasks logic (Foundation only, checked by scripts/check-tasks.sh): the API's JSON, due days, ordering,
// the tray count, the OAuth URLs and bodies, the loopback redirect and request building. `TasksService` does the I/O.

// MARK: - API models

struct GTaskList: Codable, Equatable, Identifiable {
    let id: String
    var title: String
    var updated: String?
}

struct GTask: Codable, Equatable, Identifiable {
    let id: String
    var title: String?
    var notes: String?
    /// "needsAction" or "completed".
    var status: String?
    /// RFC 3339; Google keeps only the date (the time is always midnight UTC).
    var due: String?
    var completed: String?
    var parent: String?
    var position: String?
    var updated: String?
    var hidden: Bool?
    var deleted: Bool?
    var webViewLink: String?

    var isCompleted: Bool { status == "completed" }
    var displayTitle: String { (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
    var dueDay: TaskDay? { due.flatMap(TaskDay.init(rfc3339:)) }
    var trimmedNotes: String? {
        let text = (notes ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}

struct GPage<Item: Codable>: Codable {
    var items: [Item]?
    var nextPageToken: String?
}

// MARK: - Due days

/// A calendar day without a time zone, as Google Tasks stores due dates.
struct TaskDay: Hashable, Comparable, Codable {
    let year: Int, month: Int, day: Int

    init(year: Int, month: Int, day: Int) {
        self.year = year; self.month = month; self.day = day
    }

    static func localCalendar(basedOn local: Calendar = .current) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = local.locale
        calendar.timeZone = local.timeZone
        calendar.firstWeekday = local.firstWeekday
        return calendar
    }

    /// The local day of `date`.
    init(date: Date, calendar: Calendar) {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        self.init(year: parts.year ?? 1970, month: parts.month ?? 1, day: parts.day ?? 1)
    }

    /// Reads the date part of "2026-11-28T00:00:00.000Z" (the time is ignored, as Google does).
    init?(rfc3339 text: String) {
        let head = text.prefix(10).split(separator: "-")
        guard head.count == 3, head[0].count == 4, head[1].count == 2, head[2].count == 2,
              let y = Int(head[0]), let m = Int(head[1]), let d = Int(head[2]),
              (1...12).contains(m), (1...31).contains(d) else { return nil }
        self.init(year: y, month: m, day: d)
    }

    /// What the API expects for `due`.
    var rfc3339: String { String(format: "%04d-%02d-%02dT00:00:00.000Z", year, month, day) }

    func date(in calendar: Calendar) -> Date? {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12))
    }

    func adding(days: Int, calendar: Calendar) -> TaskDay? {
        guard let base = date(in: calendar), let next = calendar.date(byAdding: .day, value: days, to: base) else { return nil }
        return TaskDay(date: next, calendar: calendar)
    }

    /// Whole days from `other` to `self` (negative when `self` is earlier).
    func days(from other: TaskDay, calendar: Calendar) -> Int? {
        guard let a = other.date(in: calendar), let b = date(in: calendar) else { return nil }
        return calendar.dateComponents([.day], from: calendar.startOfDay(for: a), to: calendar.startOfDay(for: b)).day
    }

    static func < (a: TaskDay, b: TaskDay) -> Bool { (a.year, a.month, a.day) < (b.year, b.month, b.day) }
}

struct TaskDraftLocation: Hashable {
    let account: String
    let listID: String
    let itemID: String?

    init(account: String, listID: String, itemID: String?) {
        self.account = account.lowercased()
        self.listID = listID
        self.itemID = itemID
    }
}

struct TaskComposerDraft: Equatable {
    var title = ""
    var notes = ""
    var day: TaskDay?
    /// Its add failed. The mark stays while the text is edited and goes with the draft on Esc or a new add.
    var recovered = false

    var isEmpty: Bool { title.isEmpty && notes.isEmpty && day == nil }
    /// Closing the panel discards text that was never submitted.
    var keptOnClose: Bool { recovered && !isEmpty }
}

struct TaskText: Equatable {
    var title: String
    var notes: String

    init(title: String, notes: String) {
        self.title = title
        self.notes = notes
    }

    init(_ task: GTask) {
        self.init(title: task.displayTitle, notes: task.trimmedNotes ?? "")
    }
}

struct TaskEditDraft {
    let base: TaskText
    let text: TaskText

    func restored(over current: TaskText) -> TaskText {
        let changes = TasksLogic.changedFields(base: base, draft: text)
        return TaskText(title: changes.title == nil ? current.title : text.title,
                        notes: changes.notes == nil ? current.notes : text.notes)
    }

    /// Without the fields a newer edit of the same task replaced.
    func dropping(title: Bool, notes: Bool) -> TaskEditDraft {
        TaskEditDraft(base: base, text: TaskText(title: title ? base.title : text.title, notes: notes ? base.notes : text.notes))
    }
}

struct TaskTextChanges: Equatable {
    var title: String?
    var notes: String?

    var isEmpty: Bool { title == nil && notes == nil }
}

enum TaskDueBucket: Equatable {
    case overdue, today, tomorrow, soon, later, none
}

struct TaskListRevision {
    private(set) var version = 0
    private(set) var writes = 0
    var reloadNeeded = false

    mutating func beginWrite() {
        version += 1
        writes += 1
    }

    mutating func endWrite() { writes -= 1 }

    func canApply(_ snapshot: Int) -> Bool { snapshot == version && writes == 0 }
}

// MARK: - Logic

enum TasksLogic {
    static func changedFields(base: TaskText, draft: TaskText) -> TaskTextChanges {
        let title = draft.title == base.title ? nil : cleanTitle(draft.title)
        let notes = draft.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        return TaskTextChanges(title: title == base.title ? nil : title, notes: notes == base.notes ? nil : notes)
    }

    static func bucket(_ due: TaskDay?, today: TaskDay, calendar: Calendar) -> TaskDueBucket {
        guard let due, let delta = due.days(from: today, calendar: calendar) else { return .none }
        switch delta {
        case ..<0: return .overdue
        case 0: return .today
        case 1: return .tomorrow
        case 2...6: return .soon
        default: return .later
        }
    }

    /// Pending tasks due today or earlier: the number on the tray icon.
    static func attentionCount(_ tasks: [GTask], today: TaskDay) -> Int {
        tasks.reduce(into: 0) { count, task in
            if !task.isCompleted, task.deleted != true, let due = task.dueDay, due <= today { count += 1 }
        }
    }

    static func mergeRead(_ read: [GTask], with previous: [GTask], complete: Bool) -> [GTask] {
        var received: Set<String> = []
        let rows = read.filter { received.insert($0.id).inserted }
        return previous.filter { !received.contains($0.id) && (!complete || $0.id.hasPrefix("local-")) } + rows
    }

    static func acknowledgeInsert(_ created: GTask, temporaryID: String, in tasks: [GTask]) -> [GTask] {
        [created] + tasks.filter { $0.id != temporaryID && $0.id != created.id }
    }

    static func temporarySubtaskPosition(_ submission: UInt64) -> String {
        String(format: "~%020llu", submission)
    }

    /// Pending tasks in Google's order, each subtask right under its parent. A subtask whose parent is not in the
    /// list (completed or deleted elsewhere) is shown at the top level instead of disappearing.
    static func ordered(_ tasks: [GTask]) -> [(task: GTask, depth: Int)] {
        let pending = tasks.filter { !$0.isCompleted && $0.deleted != true }
        let ids = Set(pending.map(\.id))
        func byPosition(_ a: GTask, _ b: GTask) -> Bool {
            let pa = a.position ?? "", pb = b.position ?? ""
            return pa == pb ? a.id < b.id : pa < pb
        }
        let roots = pending.filter { $0.parent == nil || !ids.contains($0.parent!) }.sorted(by: byPosition)
        var children: [String: [GTask]] = [:]
        for task in pending where task.parent != nil && ids.contains(task.parent!) {
            children[task.parent!, default: []].append(task)
        }
        var out: [(GTask, Int)] = []
        for root in roots {
            out.append((root, 0))
            for child in (children[root.id] ?? []).sorted(by: byPosition) { out.append((child, 1)) }
        }
        return out
    }

    /// Completed tasks, most recent first.
    static func recentlyCompleted(_ tasks: [GTask], limit: Int = 30) -> [GTask] {
        Array(tasks.filter { $0.isCompleted && $0.deleted != true }
            .sorted { ($0.completed ?? "") > ($1.completed ?? "") }
            .prefix(limit))
    }

    /// Drag and drop among siblings: `id` lands on `target`'s place. Dragged down it goes after the target,
    /// dragged up before it. Returns the new order and the sibling it now follows (nil when first).
    static func moved(_ ids: [String], _ id: String, onto target: String) -> (order: [String], previous: String?)? {
        guard id != target, let from = ids.firstIndex(of: id), let to = ids.firstIndex(of: target) else { return nil }
        var order = ids
        order.remove(at: from)
        let at = order.firstIndex(of: target)! + (from < to ? 1 : 0)
        order.insert(id, at: at)
        return (order, at == 0 ? nil : order[at - 1])
    }

    /// Completed tasks grouped like the pending ones: each completed task, then its completed subtasks
    /// indented under it. A completed subtask whose parent is still pending stands alone and carries the
    /// parent's title, so it never looks like a task of its own.
    static func completedRows(_ done: [GTask], pending: [GTask]) -> [(task: GTask, depth: Int, parentTitle: String?)] {
        let ids = Set(done.map(\.id))
        var children: [String: [GTask]] = [:]
        for task in done where task.parent != nil && ids.contains(task.parent!) {
            children[task.parent!, default: []].append(task)
        }
        var out: [(GTask, Int, String?)] = []
        for root in done where root.parent == nil || !ids.contains(root.parent!) {
            let parentTitle = root.parent.flatMap { id in pending.first { $0.id == id }?.displayTitle }
            out.append((root, 0, parentTitle))
            for child in children[root.id] ?? [] { out.append((child, 1, nil)) }
        }
        return out
    }

    /// Shown lists in the user's order, dropping ids Google no longer has.
    static func shownLists(_ lists: [GTaskList], shownIDs: [String]) -> [GTaskList] {
        shownIDs.compactMap { id in lists.first { $0.id == id } }
    }

    /// A task as it looks after being marked done or not done (the optimistic state).
    static func toggled(_ task: GTask, now: Date) -> GTask {
        var next = task
        if task.isCompleted {
            next.status = "needsAction"; next.completed = nil; next.hidden = nil
        } else {
            next.status = "completed"; next.completed = rfc3339(now)
        }
        return next
    }

    static func rfc3339(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }

    static func cleanTitle(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
        return t.isEmpty ? nil : String(t.prefix(1024))
    }
}

enum TasksText {
    /// "Overdue · 25 nov", "Today", "Tomorrow", "Friday", "3 dic". nil without a due day.
    static func dueLabel(_ due: TaskDay?, today: TaskDay, calendar: Calendar, spanish: Bool) -> String? {
        guard let due else { return nil }
        let locale = Locale(identifier: spanish ? "es" : "en")
        func formatted(_ template: String) -> String {
            guard let date = due.date(in: calendar) else { return "" }
            let f = DateFormatter()
            f.locale = locale
            f.calendar = calendar
            f.timeZone = calendar.timeZone
            f.setLocalizedDateFormatFromTemplate(template)
            return f.string(from: date)
        }
        let sameYear = due.year == today.year
        switch TasksLogic.bucket(due, today: today, calendar: calendar) {
        case .overdue:
            let day = formatted(sameYear ? "dMMM" : "dMMMy")
            return spanish ? "Vencida · \(day)" : "Overdue · \(day)"
        case .today: return spanish ? "Hoy" : "Today"
        case .tomorrow: return spanish ? "Mañana" : "Tomorrow"
        case .soon:
            // The weekday with its day number ("Wed 2"), so it is never ambiguous.
            let name = formatted("EEEd")
            return spanish ? name.prefix(1).uppercased() + name.dropFirst() : name
        case .later, .none:
            return formatted(sameYear ? "EEEdMMM" : "dMMMy")
        }
    }
}

// MARK: - OAuth (installed app, loopback redirect, PKCE)

struct GoogleClient: Equatable {
    let id: String
    let secret: String
}

struct GoogleTokenResponse: Decodable {
    var access_token: String?
    var expires_in: Double?
    var refresh_token: String?
    var id_token: String?
    var scope: String?
    var error: String?
    var error_description: String?
}

enum GoogleOAuth {
    static let tasksScope = "https://www.googleapis.com/auth/tasks"
    static let scopes = ["openid", "email", tasksScope]
    static let authEndpoint = URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!
    static let tokenEndpoint = URL(string: "https://oauth2.googleapis.com/token")!
    static let revokeEndpoint = URL(string: "https://oauth2.googleapis.com/revoke")!

    static func authURL(client: GoogleClient, redirect: String, challenge: String, state: String,
                        loginHint: String? = nil) -> URL {
        var parts = URLComponents(url: authEndpoint, resolvingAgainstBaseURL: false)!
        var items = [
            URLQueryItem(name: "client_id", value: client.id),
            URLQueryItem(name: "redirect_uri", value: redirect),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: scopes.joined(separator: " ")),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "access_type", value: "offline"),
            // Always ask: without consent Google may not hand out a new refresh token on a reconnect.
            URLQueryItem(name: "prompt", value: "consent"),
        ]
        if let loginHint, !loginHint.isEmpty { items.append(URLQueryItem(name: "login_hint", value: loginHint)) }
        parts.queryItems = items
        // URLComponents leaves "+" alone in queries; Google would read it as a space.
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return parts.url!
    }

    static func codeExchangeBody(client: GoogleClient, code: String, verifier: String, redirect: String) -> Data {
        form([("code", code), ("client_id", client.id), ("client_secret", client.secret),
              ("redirect_uri", redirect), ("grant_type", "authorization_code"), ("code_verifier", verifier)])
    }

    static func refreshBody(client: GoogleClient, refreshToken: String) -> Data {
        form([("client_id", client.id), ("client_secret", client.secret),
              ("refresh_token", refreshToken), ("grant_type", "refresh_token")])
    }

    static func revokeBody(token: String) -> Data { form([("token", token)]) }

    static func form(_ pairs: [(String, String)]) -> Data {
        Data(pairs.map { "\(formEscape($0.0))=\(formEscape($0.1))" }.joined(separator: "&").utf8)
    }

    static func formEscape(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    /// The account's address from the ID token returned by the token endpoint over TLS (no signature check needed:
    /// the token came straight from Google, OpenID Connect Core 3.1.3.7).
    static func email(fromIDToken token: String) -> String? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let email = json["email"] as? String, !email.isEmpty else { return nil }
        return email
    }

    /// 43–128 characters from the unreserved set (RFC 7636 §4.1).
    static func isValidVerifier(_ verifier: String) -> Bool {
        (43...128).contains(verifier.count)
            && verifier.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~").contains($0) }
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// What the browser sent to the loopback redirect.
enum OAuthRedirect: Equatable {
    case code(String)
    case denied(String)
    /// Wrong state, wrong path or a malformed request: answer and keep waiting.
    case ignore

    static func parse(requestHead: String, expectedState: String) -> OAuthRedirect {
        guard let line = requestHead.split(separator: "\r\n", omittingEmptySubsequences: false).first
                ?? requestHead.split(separator: "\n").first else { return .ignore }
        let words = line.split(separator: " ")
        guard words.count >= 2, words[0] == "GET", let parts = URLComponents(string: String(words[1])),
              parts.path == "/" || parts.path.isEmpty else { return .ignore }
        var query: [String: String] = [:]
        for item in parts.queryItems ?? [] { query[item.name] = item.value ?? "" }
        guard query["state"] == expectedState else { return .ignore }
        if let error = query["error"] { return .denied(error) }
        if let code = query["code"], !code.isEmpty { return .code(code) }
        return .ignore
    }
}

// MARK: - Requests

enum TasksAPI {
    static let base = "https://tasks.googleapis.com/tasks/v1"

    static func lists(pageToken: String? = nil) -> URLRequest {
        get("/users/@me/lists", ["maxResults": "100", "pageToken": pageToken])
    }

    static func createList(title: String) -> URLRequest {
        send("POST", "/users/@me/lists", json: ["title": title])
    }

    /// Pending tasks only (the background refresh), or recently completed ones (opened on demand). Completed tasks
    /// done in Google's own apps are "hidden", so the completed query asks for hidden ones too.
    static func tasks(list: String, completedSince: Date? = nil, pageToken: String? = nil) -> URLRequest {
        var query: [String: String?] = ["maxResults": "100", "pageToken": pageToken]
        if let completedSince {
            query["showCompleted"] = "true"; query["showHidden"] = "true"
            query["completedMin"] = TasksLogic.rfc3339(completedSince)
        } else {
            query["showCompleted"] = "false"
        }
        return get("/lists/\(escape(list))/tasks", query)
    }

    /// `parent` makes it a subtask (Google allows one level). `previous` places it right after that sibling;
    /// without it Google puts the task first.
    static func insert(list: String, title: String, due: TaskDay?, notes: String? = nil, parent: String? = nil,
                       previous: String? = nil) -> URLRequest {
        var body: [String: Any] = ["title": title]
        if let due { body["due"] = due.rfc3339 }
        if let notes, !notes.isEmpty { body["notes"] = notes }
        return send("POST", "/lists/\(escape(list))/tasks" + placement(parent: parent, previous: previous), json: body)
    }

    /// Moves a task among its siblings: after `previous`, or first when it is nil.
    static func move(list: String, task: String, parent: String?, previous: String?) -> URLRequest {
        send("POST", "/lists/\(escape(list))/tasks/\(escape(task))/move" + placement(parent: parent, previous: previous), json: nil)
    }

    private static func placement(parent: String?, previous: String?) -> String {
        let items = [parent.map { "parent=\(escape($0))" }, previous.map { "previous=\(escape($0))" }].compactMap { $0 }
        return items.isEmpty ? "" : "?" + items.joined(separator: "&")
    }

    static func setCompleted(list: String, task: String, _ done: Bool) -> URLRequest {
        patch(list: list, task: task, done ? ["status": "completed"] : ["status": "needsAction", "completed": NSNull()])
    }

    static func setDue(list: String, task: String, _ due: TaskDay?) -> URLRequest {
        patch(list: list, task: task, ["due": due.map { $0.rfc3339 as Any } ?? NSNull()])
    }

    static func editText(list: String, task: String, changes: TaskTextChanges) -> URLRequest {
        var fields: [String: Any] = [:]
        if let title = changes.title { fields["title"] = title }
        if let notes = changes.notes { fields["notes"] = notes.isEmpty ? NSNull() : notes }
        return patch(list: list, task: task, fields)
    }

    static func delete(list: String, task: String) -> URLRequest {
        send("DELETE", "/lists/\(escape(list))/tasks/\(escape(task))", json: nil)
    }

    static func patch(list: String, task: String, _ fields: [String: Any]) -> URLRequest {
        send("PATCH", "/lists/\(escape(list))/tasks/\(escape(task))", json: fields)
    }

    static func escape(_ id: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return id.addingPercentEncoding(withAllowedCharacters: allowed) ?? id
    }

    private static func get(_ path: String, _ query: [String: String?]) -> URLRequest {
        var parts = URLComponents(string: base + path)!
        let items = query.compactMap { key, value in value.map { URLQueryItem(name: key, value: $0) } }
            .sorted { $0.name < $1.name }
        parts.queryItems = items.isEmpty ? nil : items
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        var request = URLRequest(url: parts.url!)
        request.httpMethod = "GET"
        return request
    }

    private static func send(_ method: String, _ path: String, json: [String: Any]?) -> URLRequest {
        var request = URLRequest(url: URL(string: base + path)!)
        request.httpMethod = method
        if let json {
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
        }
        return request
    }
}

/// How an HTTP answer from the Tasks API should be handled.
enum TasksHTTPOutcome: Equatable {
    case ok
    /// The access token expired or was revoked: refresh once and retry.
    case unauthorized
    case notFound
    case rateLimited
    /// The sign-in lacks the Tasks permission (its checkbox was left off on Google's consent screen).
    case missingScope
    case failed(Int)

    static func of(status: Int, body: Data) -> TasksHTTPOutcome {
        switch status {
        case 200..<300: return .ok
        case 401: return .unauthorized
        case 404, 410: return .notFound
        case 429: return .rateLimited
        case 403:
            let text = String(decoding: body.prefix(4096), as: UTF8.self)
            if text.contains("ateLimitExceeded") || text.contains("quotaExceeded") { return .rateLimited }
            if text.contains("SCOPE_INSUFFICIENT") || text.contains("insufficientPermissions") { return .missingScope }
            return .failed(403)
        default: return .failed(status)
        }
    }
}

/// Whether a refresh-token answer means the person has to sign in again (revoked, expired after 7 days in Google's
/// testing mode, password changed) rather than a passing failure.
extension GoogleTokenResponse {
    /// Google's consent screen lets people untick a permission; without Tasks there is nothing to show.
    var grantsTasks: Bool { (scope ?? "").split(separator: " ").contains { $0 == GoogleOAuth.tasksScope } }
}

enum GoogleTokenFailure {
    static func needsSignIn(status: Int, error: String?) -> Bool {
        error == "invalid_grant" || error == "unauthorized_client" || (status == 401 && error == "invalid_client")
    }
}
