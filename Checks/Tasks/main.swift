import Foundation
import SQLite3

var checks = 0
func expect(_ label: String, _ condition: @autoclosure () throws -> Bool) rethrows {
    guard try condition() else {
        FileHandle.standardError.write(Data("FAIL tasks: \(label)\n".utf8))
        exit(1)
    }
    checks += 1
}

func decode<T: Decodable>(_ type: T.Type, _ json: String) -> T {
    try! JSONDecoder().decode(type, from: Data(json.utf8))
}

func task(_ id: String, _ title: String = "t", status: String = "needsAction", due: String? = nil, parent: String? = nil,
          position: String? = nil, completed: String? = nil, deleted: Bool? = nil) -> GTask {
    GTask(id: id, title: title, status: status, due: due, completed: completed, parent: parent, position: position,
          deleted: deleted)
}

var lima = Calendar(identifier: .gregorian)
lima.timeZone = TimeZone(identifier: "America/Lima")!
var tokyo = Calendar(identifier: .gregorian)
tokyo.timeZone = TimeZone(identifier: "Asia/Tokyo")!
let today = TaskDay(year: 2026, month: 11, day: 28) // a Saturday

// MARK: Due days

expect("reads the date part of a due", TaskDay(rfc3339: "2026-11-28T00:00:00.000Z") == today)
expect("ignores the time, as Google does", TaskDay(rfc3339: "2026-11-28T23:59:00Z") == today)
expect("rejects garbage", TaskDay(rfc3339: "28/11/2026") == nil && TaskDay(rfc3339: "2026-13-01T00:00:00Z") == nil
       && TaskDay(rfc3339: "") == nil)
expect("writes midnight UTC", today.rfc3339 == "2026-11-28T00:00:00.000Z")
expect("UTC midnight stays the same day west of UTC", TaskDay(rfc3339: today.rfc3339)?.date(in: lima)
       .map { TaskDay(date: $0, calendar: lima) } == today)
expect("and east of UTC", TaskDay(rfc3339: today.rfc3339)?.date(in: tokyo).map { TaskDay(date: $0, calendar: tokyo) } == today)
expect("adds days across a month", today.adding(days: 3, calendar: lima) == TaskDay(year: 2026, month: 12, day: 1))
expect("adds days across a year", TaskDay(year: 2026, month: 12, day: 31).adding(days: 1, calendar: lima)
       == TaskDay(year: 2027, month: 1, day: 1))
expect("orders days", TaskDay(year: 2026, month: 1, day: 31) < TaskDay(year: 2026, month: 2, day: 1))

for identifier in [Calendar.Identifier.buddhist, .japanese, .persian] {
    for gregorian in [lima, tokyo] {
        var local = Calendar(identifier: identifier)
        local.timeZone = gregorian.timeZone
        local.firstWeekday = 3
        let calendar = TaskDay.localCalendar(basedOn: local)
        let date = today.date(in: gregorian)!
        expect("local date round trips with \(identifier)", TaskDay(date: date, calendar: calendar) == today
               && today.date(in: calendar) == date && calendar.firstWeekday == local.firstWeekday)
    }
}

expect("overdue", TasksLogic.bucket(TaskDay(year: 2026, month: 11, day: 27), today: today, calendar: lima) == .overdue)
expect("today", TasksLogic.bucket(today, today: today, calendar: lima) == .today)
expect("tomorrow", TasksLogic.bucket(TaskDay(year: 2026, month: 11, day: 29), today: today, calendar: lima) == .tomorrow)
expect("this week", TasksLogic.bucket(TaskDay(year: 2026, month: 12, day: 4), today: today, calendar: lima) == .soon)
expect("later", TasksLogic.bucket(TaskDay(year: 2026, month: 12, day: 5), today: today, calendar: lima) == .later)
expect("no date", TasksLogic.bucket(nil, today: today, calendar: lima) == .none)

expect("label today es", TasksText.dueLabel(today, today: today, calendar: lima, spanish: true) == "Hoy")
expect("label tomorrow en", TasksText.dueLabel(TaskDay(year: 2026, month: 11, day: 29), today: today, calendar: lima,
                                                spanish: false) == "Tomorrow")
expect("label weekday es is capitalized",
       { let l = TasksText.dueLabel(TaskDay(year: 2026, month: 12, day: 2), today: today, calendar: lima, spanish: true) ?? ""
         return l.hasPrefix("Mié") && l.contains("2") }())
expect("label overdue es names the day",
       TasksText.dueLabel(TaskDay(year: 2026, month: 11, day: 25), today: today, calendar: lima, spanish: true)?
        .hasPrefix("Vencida · 25") == true)
expect("label overdue from last year shows the year",
       TasksText.dueLabel(TaskDay(year: 2025, month: 11, day: 25), today: today, calendar: lima, spanish: false)?
        .contains("2025") == true)
expect("no label without a date", TasksText.dueLabel(nil, today: today, calendar: lima, spanish: true) == nil)

// MARK: Ordering and counts

let mixed = [
    task("b", position: "00000000000000000002"),
    task("a", position: "00000000000000000001"),
    task("a2", parent: "a", position: "00000000000000000002"),
    task("a1", parent: "a", position: "00000000000000000001"),
    task("orphan", parent: "gone", position: "00000000000000000000"),
    task("done", status: "completed", position: "00000000000000000000"),
    task("del", position: "00000000000000000000", deleted: true),
]
let ordered = TasksLogic.ordered(mixed)
expect("pending in position order with subtasks under their parent",
       ordered.map(\.task.id) == ["orphan", "a", "a1", "a2", "b"])
expect("subtasks are indented", ordered.map(\.depth) == [0, 0, 1, 1, 0])
expect("ties keep a stable order", TasksLogic.ordered([task("y"), task("x")]).map(\.task.id) == ["x", "y"])
expect("a subtask whose parent is completed shows at the top level",
       TasksLogic.ordered([task("p", status: "completed"), task("c", parent: "p")]).map(\.depth) == [0])

var revision = TaskListRevision()
let beforeWrite = revision.version
revision.beginWrite()
expect("pending read started before delete or completion cannot apply during the write", !revision.canApply(beforeWrite))
let duringWrite = revision.version
expect("pending read taken during a write cannot apply yet", !revision.canApply(duringWrite))
revision.endWrite()
expect("older read cannot resurrect a deleted or completed task", !revision.canApply(beforeWrite))
expect("reconciliation can publish after the last write", revision.canApply(revision.version))
let created = task("google")
expect("insert acknowledgement coalesces the server row and placeholder",
       TasksLogic.acknowledgeInsert(created, temporaryID: "local-temp", in: [task("local-temp"), task("google"), task("other")])
       == [created, task("other")])
let updated = task("a", "New title")
expect("a partial read updates received rows and keeps the others",
       TasksLogic.mergeRead([updated], with: [task("a"), task("b"), task("local-temp")], complete: false)
       == [task("b"), task("local-temp"), updated])
expect("a complete read keeps only received and temporary rows",
       TasksLogic.mergeRead([updated], with: [task("a"), task("b"), task("local-temp")], complete: true)
       == [task("local-temp"), updated])
let optimistic = [
    task("parent"),
    task("local-a", parent: "parent", position: TasksLogic.temporarySubtaskPosition(10)),
    task("real", parent: "parent", position: "123"),
    task("local-z", parent: "parent", position: TasksLogic.temporarySubtaskPosition(9)),
]
expect("temporary subtasks follow real siblings in submission order",
       TasksLogic.ordered(optimistic).map(\.task.id) == ["parent", "real", "local-z", "local-a"])

let counted = [
    task("1", due: "2026-11-27T00:00:00.000Z"),
    task("2", due: "2026-11-28T00:00:00.000Z"),
    task("3", due: "2026-11-29T00:00:00.000Z"),
    task("4"),
    task("5", status: "completed", due: "2026-11-20T00:00:00.000Z"),
    task("6", due: "2026-11-01T00:00:00.000Z", deleted: true),
]
expect("tray counts overdue and today, pending only", TasksLogic.attentionCount(counted, today: today) == 2)

let done = TasksLogic.recentlyCompleted([
    task("old", status: "completed", completed: "2026-11-20T10:00:00.000Z"),
    task("new", status: "completed", completed: "2026-11-27T10:00:00.000Z"),
    task("open"),
], limit: 5)
expect("completed newest first, pending left out", done.map(\.id) == ["new", "old"])

let grouped = TasksLogic.completedRows([
    task("c1", "child", status: "completed", parent: "P"),
    task("P", "parent", status: "completed"),
    task("c2", "orphan", status: "completed", parent: "open"),
    task("solo", status: "completed"),
], pending: [task("open", "Open parent")])
expect("completed subtasks sit under their completed parent",
       grouped.map { "\($0.task.id):\($0.depth)" } == ["P:0", "c1:1", "c2:0", "solo:0"])
expect("a completed subtask of a pending task names its parent",
       grouped.first { $0.task.id == "c2" }?.parentTitle == "Open parent" && grouped[0].parentTitle == nil)

let down = TasksLogic.moved(["a", "b", "c", "d"], "a", onto: "c")
expect("dragging down lands after the target", down?.order == ["b", "c", "a", "d"] && down?.previous == "c")
let up = TasksLogic.moved(["a", "b", "c", "d"], "d", onto: "b")
expect("dragging up lands before the target", up?.order == ["a", "d", "b", "c"] && up?.previous == "a")
let first = TasksLogic.moved(["a", "b", "c"], "c", onto: "a")
expect("dragging to the top has no previous", first?.order == ["c", "a", "b"] && first?.previous == nil)
expect("dropping on itself does nothing", TasksLogic.moved(["a", "b"], "a", onto: "a") == nil)
let moveReq = TasksAPI.move(list: "L", task: "T", parent: "P", previous: "S")
expect("move request", moveReq.httpMethod == "POST"
       && moveReq.url?.absoluteString == TasksAPI.base + "/lists/L/tasks/T/move?parent=P&previous=S")
expect("move to the top level and first has no query", TasksAPI.move(list: "L", task: "T", parent: nil, previous: nil).url?.query == nil)
expect("subtask insert at the end names the previous sibling",
       TasksAPI.insert(list: "L", title: "x", due: nil, parent: "P", previous: "S").url?.query == "parent=P&previous=S")

let lists = [GTaskList(id: "L1", title: "Personal"), GTaskList(id: "L2", title: "Trabajo")]
expect("shown lists keep the chosen order and drop missing ids",
       TasksLogic.shownLists(lists, shownIDs: ["L2", "gone", "L1"]).map(\.id) == ["L2", "L1"])

let now = ISO8601DateFormatter().date(from: "2026-11-28T15:00:00Z")!
let toggledDone = TasksLogic.toggled(task("x"), now: now)
expect("toggle marks done with a completion time", toggledDone.isCompleted && toggledDone.completed?.hasPrefix("2026-11-28T15:00:00") == true)
let toggledBack = TasksLogic.toggled(toggledDone, now: now)
expect("toggle back clears completion", !toggledBack.isCompleted && toggledBack.completed == nil)
expect("titles are trimmed and single-line", TasksLogic.cleanTitle("  Buy\nmilk ") == "Buy milk")
expect("blank titles are refused", TasksLogic.cleanTitle(" \n ") == nil)

// MARK: JSON

let page = decode(GPage<GTask>.self, """
{"kind":"tasks#tasks","etag":"x","nextPageToken":"NEXT","items":[
 {"kind":"tasks#task","id":"T1","title":"Pagar luz","updated":"2026-11-27T10:00:00.000Z","selfLink":"s",
  "position":"00000000000000000000","notes":"  recibo  ","status":"needsAction","due":"2026-11-28T00:00:00.000Z",
  "links":[],"webViewLink":"https://tasks.google.com/task/T1"},
 {"id":"T2","status":"completed","completed":"2026-11-27T11:00:00.000Z","hidden":true,"parent":"T1"}]}
""")
expect("decodes a page", page.nextPageToken == "NEXT" && page.items?.count == 2)
expect("decodes fields", page.items?[0].displayTitle == "Pagar luz" && page.items?[0].trimmedNotes == "recibo"
       && page.items?[0].dueDay == today && page.items?[1].isCompleted == true && page.items?[1].parent == "T1")
expect("an empty list has no items key", decode(GPage<GTask>.self, #"{"kind":"tasks#tasks"}"#).items == nil)
expect("decodes lists", decode(GPage<GTaskList>.self, #"{"items":[{"id":"L","title":"Mis tareas","updated":"x"}]}"#)
       .items?.first?.title == "Mis tareas")

// MARK: OAuth

let client = GoogleClient(id: "123-abc.apps.googleusercontent.com", secret: "fake-client-secret")
let auth = GoogleOAuth.authURL(client: client, redirect: "http://127.0.0.1:5000", challenge: "CHAL", state: "ST",
                               loginHint: "a+b@gmail.com")
let query = Dictionary(uniqueKeysWithValues: (URLComponents(url: auth, resolvingAgainstBaseURL: false)?.queryItems ?? [])
    .map { ($0.name, $0.value ?? "") })
expect("auth URL host", auth.host == "accounts.google.com" && auth.path == "/o/oauth2/v2/auth")
expect("auth URL asks for tasks, email and offline access",
       query["scope"] == "openid email https://www.googleapis.com/auth/tasks" && query["access_type"] == "offline"
       && query["prompt"] == "consent" && query["response_type"] == "code")
expect("auth URL uses PKCE S256", query["code_challenge"] == "CHAL" && query["code_challenge_method"] == "S256")
expect("auth URL carries the loopback redirect and state", query["redirect_uri"] == "http://127.0.0.1:5000" && query["state"] == "ST")
expect("a plus in the login hint survives", auth.absoluteString.contains("a%2Bb%40gmail.com") || auth.absoluteString.contains("a%2Bb@gmail.com"))
expect("the secret never goes in the browser URL", !auth.absoluteString.contains("fake-client-secret"))

let body = String(decoding: GoogleOAuth.codeExchangeBody(client: client, code: "4/0A b&c", verifier: "V", redirect: "http://127.0.0.1:5000"), as: UTF8.self)
expect("code exchange body is form-encoded", body.contains("code=4%2F0A%20b%26c") && body.contains("grant_type=authorization_code")
       && body.contains("code_verifier=V") && body.contains("redirect_uri=http%3A%2F%2F127.0.0.1%3A5000")
       && body.contains("client_secret=fake-client-secret"))
let refresh = String(decoding: GoogleOAuth.refreshBody(client: client, refreshToken: "1//r+t"), as: UTF8.self)
expect("refresh body", refresh.contains("grant_type=refresh_token") && refresh.contains("refresh_token=1%2F%2Fr%2Bt"))

func jwt(_ payload: String) -> String {
    "eyJhbGciOiJSUzI1NiJ9." + GoogleOAuth.base64URL(Data(payload.utf8)) + ".sig"
}
expect("reads the email from the ID token", GoogleOAuth.email(fromIDToken: jwt(#"{"email":"ana@gmail.com","sub":"1"}"#)) == "ana@gmail.com")
expect("needs a payload with an email", GoogleOAuth.email(fromIDToken: jwt(#"{"sub":"1"}"#)) == nil
       && GoogleOAuth.email(fromIDToken: "nonsense") == nil)
expect("base64url has no padding or +/", GoogleOAuth.base64URL(Data([0xfb, 0xff, 0xfe])) == "-__-")
expect("verifier rules", GoogleOAuth.isValidVerifier(String(repeating: "a", count: 43))
       && !GoogleOAuth.isValidVerifier(String(repeating: "a", count: 42))
       && !GoogleOAuth.isValidVerifier(String(repeating: "a", count: 42) + "+"))

expect("redirect with the code", OAuthRedirect.parse(requestHead: "GET /?state=ST&code=4/0Ab&scope=x HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
                                                     expectedState: "ST") == .code("4/0Ab"))
expect("redirect denied", OAuthRedirect.parse(requestHead: "GET /?error=access_denied&state=ST HTTP/1.1\r\n", expectedState: "ST")
       == .denied("access_denied"))
expect("wrong state is ignored", OAuthRedirect.parse(requestHead: "GET /?state=EVIL&code=x HTTP/1.1\r\n", expectedState: "ST") == .ignore)
expect("favicon is ignored", OAuthRedirect.parse(requestHead: "GET /favicon.ico HTTP/1.1\r\n", expectedState: "ST") == .ignore)
expect("POST is ignored", OAuthRedirect.parse(requestHead: "POST /?state=ST&code=x HTTP/1.1\r\n", expectedState: "ST") == .ignore)
expect("garbage is ignored", OAuthRedirect.parse(requestHead: "", expectedState: "ST") == .ignore)

expect("invalid_grant means sign in again", GoogleTokenFailure.needsSignIn(status: 400, error: "invalid_grant"))
expect("a 500 is passing", !GoogleTokenFailure.needsSignIn(status: 500, error: nil))

// MARK: Requests

let listReq = TasksAPI.tasks(list: "MDE/abc", completedSince: nil)
expect("pending query", listReq.url?.absoluteString
       == "https://tasks.googleapis.com/tasks/v1/lists/MDE%2Fabc/tasks?maxResults=100&showCompleted=false")
let doneReq = TasksAPI.tasks(list: "L", completedSince: now, pageToken: "P+1")
let doneQuery = Dictionary(uniqueKeysWithValues: (URLComponents(url: doneReq.url!, resolvingAgainstBaseURL: false)?.queryItems ?? [])
    .map { ($0.name, $0.value ?? "") })
expect("completed query asks for hidden ones too", doneQuery["showCompleted"] == "true" && doneQuery["showHidden"] == "true"
       && doneQuery["completedMin"]?.hasPrefix("2026-11-28T15:00:00") == true && doneQuery["pageToken"] == "P+1")
expect("a plus in a page token is escaped", doneReq.url!.absoluteString.contains("pageToken=P%2B1"))

func json(_ r: URLRequest) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: r.httpBody ?? Data())) as? [String: Any] ?? [:]
}
let originalText = TaskText(title: "Old", notes: "")
let titleEdit = TasksLogic.changedFields(base: originalText, draft: TaskText(title: "New", notes: ""))
let titlePatch = TasksAPI.editText(list: "L", task: "T", changes: titleEdit)
expect("a title edit leaves remotely changed notes alone", titlePatch.httpMethod == "PATCH"
       && json(titlePatch)["title"] as? String == "New" && json(titlePatch)["notes"] == nil)
let notesEdit = TasksLogic.changedFields(base: originalText, draft: TaskText(title: "Old", notes: "Details"))
expect("a notes edit leaves the title alone", notesEdit == TaskTextChanges(title: nil, notes: "Details"))
let both = TasksLogic.changedFields(base: TaskText(title: "Old", notes: "Details"), draft: TaskText(title: "New", notes: " "))
let combined = json(TasksAPI.editText(list: "L", task: "T", changes: both))
expect("a combined edit sends both fields in one patch", combined["title"] as? String == "New" && combined["notes"] is NSNull)
expect("unchanged edit sends neither field", TasksLogic.changedFields(base: originalText, draft: originalText).isEmpty)
let multiline = TaskText(title: "A\nB", notes: "")
expect("notes edit leaves an unchanged multiline title alone",
       TasksLogic.changedFields(base: multiline, draft: TaskText(title: multiline.title, notes: "New notes")).title == nil)

let failedEdit = TaskEditDraft(base: originalText, text: TaskText(title: " New ", notes: ""))
expect("recovering a failed edit keeps the typed text and current untouched fields",
       failedEdit.restored(over: TaskText(title: "Remote title", notes: "Remote details"))
       == TaskText(title: " New ", notes: "Remote details"))
let olderEdit = TaskEditDraft(base: TaskText(title: "A", notes: "x"), text: TaskText(title: "B", notes: "y"))
expect("a newer title replaces the title of an older failed edit, not its details",
       olderEdit.dropping(title: true, notes: false).restored(over: TaskText(title: "C", notes: "x")) == TaskText(title: "C", notes: "y"))
expect("an older failed edit replaced in both fields leaves nothing to recover",
       TasksLogic.changedFields(base: olderEdit.base, draft: olderEdit.dropping(title: true, notes: true).text).isEmpty)
expect("closing the panel discards a new task that was never submitted",
       !TaskComposerDraft(title: "New", notes: "notes", day: today).keptOnClose)
var failedAdd = TaskComposerDraft(title: "New", recovered: true)
failedAdd.title = "New, edited"
expect("closing the panel keeps the text of a failed add, also once edited", failedAdd.keptOnClose)
expect("a cleared composer is an ordinary one", !TaskComposerDraft().recovered && !TaskComposerDraft(recovered: true).keptOnClose)
expect("details and day alone count as an active composer draft",
       !TaskComposerDraft(notes: "notes").isEmpty && !TaskComposerDraft(day: today).isEmpty)

let insert = TasksAPI.insert(list: "L", title: "Llamar", due: today)
expect("insert", insert.httpMethod == "POST" && insert.url?.path == "/tasks/v1/lists/L/tasks"
       && json(insert)["title"] as? String == "Llamar" && json(insert)["due"] as? String == "2026-11-28T00:00:00.000Z"
       && insert.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("application/json") == true)
expect("insert without a date sends no due", json(TasksAPI.insert(list: "L", title: "x", due: nil))["due"] == nil)
let sub = TasksAPI.insert(list: "L", title: "x", due: nil, notes: "n", parent: "P1")
expect("subtask insert passes the parent in the query", sub.url?.absoluteString == TasksAPI.base + "/lists/L/tasks?parent=P1")
expect("insert sends notes", json(sub)["notes"] as? String == "n")
expect("insert without parent has no query", TasksAPI.insert(list: "L", title: "x", due: nil).url?.query == nil)
let complete = TasksAPI.setCompleted(list: "L", task: "T", true)
expect("complete is a PATCH of status", complete.httpMethod == "PATCH" && complete.url?.path == "/tasks/v1/lists/L/tasks/T"
       && json(complete)["status"] as? String == "completed")
let reopen = TasksAPI.setCompleted(list: "L", task: "T", false)
expect("reopen clears completed", json(reopen)["status"] as? String == "needsAction" && json(reopen)["completed"] is NSNull)
expect("clearing a due sends null", json(TasksAPI.setDue(list: "L", task: "T", nil))["due"] is NSNull)
expect("delete", TasksAPI.delete(list: "L", task: "T").httpMethod == "DELETE" && TasksAPI.delete(list: "L", task: "T").httpBody == nil)
expect("create list", json(TasksAPI.createList(title: "Trabajo"))["title"] as? String == "Trabajo")

expect("2xx ok", TasksHTTPOutcome.of(status: 204, body: Data()) == .ok)
expect("401 refreshes", TasksHTTPOutcome.of(status: 401, body: Data()) == .unauthorized)
expect("403 rate limit", TasksHTTPOutcome.of(status: 403, body: Data(#"{"error":{"errors":[{"reason":"userRateLimitExceeded"}]}}"#.utf8)) == .rateLimited)
expect("403 other", TasksHTTPOutcome.of(status: 403, body: Data("{}".utf8)) == .failed(403))
expect("429", TasksHTTPOutcome.of(status: 429, body: Data()) == .rateLimited)
expect("404", TasksHTTPOutcome.of(status: 404, body: Data()) == .notFound)
expect("403 without the Tasks permission", TasksHTTPOutcome.of(status: 403, body: Data(#"{"error":{"status":"PERMISSION_DENIED","details":[{"reason":"ACCESS_TOKEN_SCOPE_INSUFFICIENT"}]}}"#.utf8)) == .missingScope)
expect("token grants tasks", GoogleTokenResponse(scope: "openid https://www.googleapis.com/auth/tasks email").grantsTasks)
expect("token without tasks", !GoogleTokenResponse(scope: "openid email").grantsTasks && !GoogleTokenResponse().grantsTasks)

let transport = TasksTransport.configuration()
expect("Tasks uses neither a URL cache nor cookie storage",
       transport.urlCache == nil && transport.httpCookieStorage == nil
       && transport.requestCachePolicy == .reloadIgnoringLocalCacheData)

final class RecordingTasksCache: URLCache, @unchecked Sendable {
    var removed: [URL] = []

    override func removeCachedResponse(for request: URLRequest) {
        if let url = request.url { removed.append(url) }
    }
}

func checkLegacyCache() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("Cache.db")
    // Its own folder: a URLCache opens the Cache.db it finds.
    let cache = RecordingTasksCache(memoryCapacity: 0, diskCapacity: 0, directory: directory.appendingPathComponent("cache"))
    expect("an absent legacy cache needs no migration", TasksTransport.removeLegacyResponses(database: path, cache: cache))
    var db: OpaquePointer?
    expect("open fixture database", sqlite3_open(path.path, &db) == SQLITE_OK)
    let sql = """
        CREATE TABLE cfurl_cache_response(request_key TEXT);
        INSERT INTO cfurl_cache_response VALUES
          ('https://tasks.googleapis.com/tasks/v1/lists/L/tasks?pageToken=P'),
          ('https://oauth2.googleapis.com/token'),
          ('https://tasks.googleapis.com.example.org/other'),
          ('https://www.googleapis.com/other'),
          ('https://example.org/?next=https://tasks.googleapis.com/tasks');
        """
    defer { sqlite3_close(db) }
    expect("write fixture requests", sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
    expect("remove only cached requests to Tasks hosts", !TasksTransport.removeLegacyResponses(database: path, cache: cache)
           && cache.removed.map(\.absoluteString) == ["https://tasks.googleapis.com/tasks/v1/lists/L/tasks?pageToken=P",
                                                       "https://oauth2.googleapis.com/token"])
    let gone = "DELETE FROM cfurl_cache_response WHERE request_key LIKE 'https://tasks.googleapis.com/%' OR request_key LIKE '%/token'"
    expect("remove fixture requests", sqlite3_exec(db, gone, nil, nil, nil) == SQLITE_OK)
    expect("the migration ends when no Tasks request is left", TasksTransport.removeLegacyResponses(database: path, cache: cache))
}

try checkLegacyCache()

expect("revocation accepts success or an already invalid token",
       TasksTransport.revocationSucceeded(status: 200, body: Data())
       && TasksTransport.revocationSucceeded(status: 400, body: Data(#"{"error":"invalid_token"}"#.utf8)))
expect("revocation rejects other failures",
       !TasksTransport.revocationSucceeded(status: 503, body: Data())
       && !TasksTransport.revocationSucceeded(status: 400, body: Data(#"{"error":"invalid_request"}"#.utf8)))

enum CredentialFixtureError: Error { case refused }
func disconnectCalls(token: String?, unreadable: Bool = false, undeletable: Bool = false)
    async -> (calls: [String], toRevoke: String?, removed: Bool) {
    var calls: [String] = []
    do {
        let toRevoke = try await TasksTransport.removeCredentials(token: token, read: {
            calls.append("read")
            if unreadable { throw CredentialFixtureError.refused }
            return "saved"
        }, delete: {
            calls.append("delete")
            if undeletable { throw CredentialFixtureError.refused }
        })
        return (calls, toRevoke, true)
    } catch { return (calls, nil, false) }
}

let warmDisconnect = await disconnectCalls(token: "loaded")
expect("warm disconnect deletes, then revokes the loaded token",
       warmDisconnect.removed && warmDisconnect.calls == ["delete"] && warmDisconnect.toRevoke == "loaded")
let coldDisconnect = await disconnectCalls(token: nil)
expect("cold disconnect reads the saved token before deleting it",
       coldDisconnect.removed && coldDisconnect.calls == ["read", "delete"] && coldDisconnect.toRevoke == "saved")
let failedRead = await disconnectCalls(token: nil, unreadable: true)
expect("a token that can't be read is still removed", failedRead.removed && failedRead.calls == ["read", "delete"]
       && failedRead.toRevoke == nil)
for token in [nil, "loaded"] {
    let refused = await disconnectCalls(token: token, undeletable: true)
    expect("a refused removal keeps the account", !refused.removed)
}

let ended = await TasksTransport.endAccess(token: "saved") { _ in }
expect("a revoked access needs no notice", ended)
let offline = await TasksTransport.endAccess(token: "saved") { _ in throw CredentialFixtureError.refused }
expect("a failed revocation leaves the access to remove at Google", !offline)
let unreadable = await TasksTransport.endAccess(token: nil) { _ in }
expect("an unreadable token leaves the access to remove at Google", !unreadable)

print("PASS tasks: \(checks) checks")
