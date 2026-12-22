import Foundation

func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
    guard condition() else {
        FileHandle.standardError.write(Data("FAIL report redaction at \(line): \(message)\n".utf8))
        exit(1)
    }
}

func excludes(_ text: String, _ values: [String], line: Int = #line) {
    for value in values {
        expect(!text.contains(value), "unexpected automatic value \(value)", line: line)
    }
}

let task = "Q3dlaFhMY19Oc2plM3VDUQ"
let list = "MDk2MzEwMTE0ODc0ODk5Njg6MDow"
let event = "0p4qn9l6l7j98c5hvk9lt7g7p4_20261201T190000Z"
let calendar = "c_2f9c42d001@group.calendar.google.com"
let email = "fixture+work@example.com"
let access = "ya29.a0AfH6SMB3snIMNyvgzjlVwmHuS"
let refresh = "1//plainRefresh"
let escapedRefresh = #"1\/\/escapedRefresh"#
let nestedTitle = "Private nested task title"
let legacyTitle = "Legacy unstructured title"
let auth = "opaque Digest credential"
let allPrivate = [task, list, event, calendar, email, access, refresh, escapedRefresh, "escapedRefresh",
                  nestedTitle, legacyTitle, auth, "UncrashedFrameSymbol", "unexpectedFileName"]

let input = """
https://tasks.google.com/task/\(task)?show=1
/tasks/v1/users/@me/lists/\(list)
https://calendar.google.com/calendar/u/0/r/eventedit/\(event)
https://www.googleapis.com/calendar/v3/calendars/\(calendar)/events/\(event)
PATCH /tasks/v1/lists/\(list)/tasks/\(task) status=503 date=11/4/2026
{"items":[{"id":"\(task)","kind":"tasks#task"},{"id":"\(list)"}]}
{"refresh_token":"\(escapedRefresh)", "authorization":"Custom secret credential"}
Authorization: Digest \(auth)
aUtHoRiZaTiOn: Basic bare-secret
Authorization: opaque-with-no-scheme
Authorization: Folded case
 continued-secret
status=503 date=11/4/2026 \(email) \(access) \(refresh)
"""
let scrubbed = Redactor.clean(input)
excludes(scrubbed, allPrivate + ["Custom secret credential", "bare-secret", "opaque-with-no-scheme", "continued-secret"])
expect(scrubbed.contains("status=503 date=11/4/2026"), "keep status and dates")
expect(scrubbed.contains(#""id":"<google-id>","kind""#), "keep JSON field layout")
expect(scrubbed.contains("/tasks/v1/lists/<google-id>/tasks/<google-id>"), "keep path shape")
expect(Redactor.clean(scrubbed) == scrubbed, "scrub is stable")

let attack = String(repeating: #" "/tasks/v1/list" "id"      @a.. 11/4/2026 AuthorizationX: x "@a. 1\/\/secret"# + "\n", count: 4096)
let adversarial = String(decoding: attack.utf8.prefix(256 * 1024), as: UTF8.self)
expect(adversarial.utf8.count == 256 * 1024, "benchmark size")
let started = DispatchTime.now().uptimeNanoseconds
let adversarialScrubbed = Redactor.clean(adversarial)
let elapsedMS = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
expect(!adversarialScrubbed.contains("secret"), "benchmark scrubs the escaped refresh token")
expect(elapsedMS < 200, "256 KiB benchmark took \(elapsedMS) ms")
print(String(format: "PASS 256 KiB scrubber benchmark: %.2f ms", elapsedMS))

let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let logURL = directory.appendingPathComponent("report-log.jsonl")
let ipsURL = directory.appendingPathComponent("Cala-fixture.ips")
let date = Date(timeIntervalSince1970: 1_796_150_000)
let settings = DiagnosticReport.Settings(autoHide: true, hideNativeDock: false, hideMenuBar: false, switcher: true,
                                         usage: true, calendar: true, pinnedApps: 3, trayBar: 4, trayMore: 2)
let context = DiagnosticReport.context(settings, displays: 2)
expect((context["displays"] as? [String: Int])?["count"] == 2, "live context")
expect((context["settings"] as? [String: Any])?["calendar"] as? Bool == true, "calendar permission setting")
let source = TasksAPI.move(list: list, task: task, parent: event, previous: calendar)
expect(source.url?.query != nil, "fixture includes a query")
expect(ReportLog.Route(request: source) == .move, "only the fixed path template enters the log")
expect(ReportLog.Route(request: TasksAPI.tasks(list: list, pageToken: access)) == .tasks, "lit paths with queries")
expect(ReportLog.Route(request: TasksAPI.lists()) == .lists, "list collection path")
expect(ReportLog.Route(request: URLRequest(url: URL(string: "https://example.com/tasks/v1/users/@me/lists")!)) == nil,
       "unrecognized request has no template")

let valid = ReportLog.Entry(date: date.addingTimeInterval(-2),
                            event: .tasks(method: .patch, route: .task, status: 503, durationMS: 5, bytes: 450, errorCode: nil))
let future = ReportLog.Entry(date: date.addingTimeInterval(2), event: .launch(accessibility: true, screenRecording: false))
let encoder = JSONEncoder()
let validData = try encoder.encode(valid)
var withUnknown = try JSONSerialization.jsonObject(with: validData) as! [String: Any]
var eventFields = withUnknown["event"] as! [String: [String: Any]]
eventFields["tasks"]?["title"] = nestedTitle
eventFields["tasks"]?["id"] = event
withUnknown["event"] = eventFields
withUnknown["authorization"] = auth
var older = withUnknown
older["version"] = 0
var log = Data("2026-12-01 19:00:00 +0000 tasks: GET /lists/\(list)/tasks/\(task) \(legacyTitle) \(email) \(access)\n".utf8)
for row in [try JSONSerialization.data(withJSONObject: older), try JSONSerialization.data(withJSONObject: withUnknown),
            try encoder.encode(future)] {
    log.append(row)
    log.append(10)
}
log.append(validData) // An interrupted, unterminated write must be ignored.
try log.write(to: logURL)
let activity = DiagnosticReport.activity(before: date, logURL: logURL)
expect(activity.count == 1, "before cutoff, current format only")
expect(activity.first?["status"] as? Int == 503, "activity keeps the status")
expect(activity.first?["route"] as? String == "/tasks/v1/lists/{list}/tasks/{task}", "activity keeps the route")
let activityData = try JSONSerialization.data(withJSONObject: activity)
excludes(String(decoding: activityData, as: UTF8.self), allPrivate)

let jsonSymbolTitle = "Planning session in a symbol"
let parent = "opaque-parent-Fixture"
let previous = "opaque-previous-Fixture"
let imageNameID = "V3A2MktjT3J6RWFhSWFrdQ"
let systemNameID = "M3dFNzJSSzM2V3J4dkFNVQ"
let longSymbolToken = "0123456789abcdef_-AB"
let calaUUID = "04273D07-2238-4651-A94D-FDE2EFD5B1DE"
let otherUUID = "DC08EDF5-7693-4924-A266-67BEEFC09E40"
let systemUUID = "548CBE0B-9306-41D3-824A-3B20B6B4480B"
let frameSecrets = [jsonSymbolTitle, parent, previous, imageNameID, systemNameID, longSymbolToken, "private  spaces"]
let ips = #"""
{"app_version":"1.5.8","build_version":"300","os_version":"macOS 15.6 (24G84)","name":"\#(legacyTitle)","bundleID":"local.cala"}
{"procName":"Cala","procPath":"/Applications/Cala.app/Contents/MacOS/Cala",
 "exception":{"type":"EXC_BREAKPOINT","signal":"SIGTRAP","codes":"0x1, 0x2","nested":{"id":"\#(task)"}},
 "termination":{"namespace":"SIGNAL","code":5,"reasons":[{"summary":"\#(nestedTitle)","id":"\#(event)"}],"indicator":"\#(legacyTitle)"},
 "osVersion":{"train":"macOS 15.6","build":"24G84"},
 "threads":[{"frames":[{"symbol":"UncrashedFrameSymbol"}]},
 {"triggered":true,"queue":"\#(nestedTitle)","frames":[{"imageIndex":0,"symbol":"Cala.onAppear()",
 "imageOffset":42,"extra":{"title":"\#(nestedTitle)","email":"\#(email)"}},
 {"imageIndex":0,"imageOffset":43,"symbol":"Cala.wrap({\"details\":{\"title\":\"\#(jsonSymbolTitle)\"}})"},
 {"imageIndex":0,"imageOffset":44,"symbol":"https://tasks.googleapis.com/tasks/v1/lists/\#(list)/tasks/\#(task)/move?parent=\#(parent)&previous=\#(previous)"},
 {"imageIndex":1,"imageOffset":16,"symbol":"\#(longSymbolToken)"},
 {"imageIndex":2,"imageOffset":17,"symbol":"dispatch call"},
 {"imageIndex":2,"imageOffset":18,"symbol":"private  spaces"},
 {"imageIndex":3,"imageOffset":19,"symbol":"InvalidUUIDFrame"}]}],
 "usedImages":[{"name":"Cala","path":"/Applications/Cala.app/Contents/MacOS/Cala","uuid":"\#(calaUUID)"},
 {"name":"\#(imageNameID)","path":"/tmp/unexpectedFileName","uuid":"\#(otherUUID)"},
 {"name":"\#(systemNameID)","path":"/usr/lib/libSystem.B.dylib","uuid":"\#(systemUUID)"},
 {"path":"/System/Library/invalid","uuid":"bad-uuid"}],
 "asi":{"nested":{"id":"\#(list)","title":"\#(nestedTitle)","credentials":{"token":"\#(escapedRefresh)"}}},
 "vmRegionInfo":"\#(email) \#(access) \#(refresh) \#(calendar)"}
"""#
let delayedURL = directory.appendingPathComponent("Delayed", isDirectory: true)
try FileManager.default.createDirectory(at: delayedURL, withIntermediateDirectories: true)
let writingURL = delayedURL.appendingPathComponent("Cala-writing.ips")
let datedIPS = ips.replacingOccurrences(of: #"{"procName":"Cala","#,
    with: #"{"procName":"Cala","captureTime":"2026-12-01 18:33:20.0000 +0000","#)
try Data(datedIPS.utf8.prefix(datedIPS.utf8.count - 1)).write(to: writingURL)
var scan = CrashReporter.Scan()
let seenBeforeWrite = date.addingTimeInterval(-60)
expect(scan.newest(in: delayedURL, after: seenBeforeWrite, bundleIdentifier: "local.cala") == nil,
       "an unfinished report is ignored for this retry")
try Data(datedIPS.utf8).write(to: writingURL)
let writtenAt = date.addingTimeInterval(8)
try FileManager.default.setAttributes([.modificationDate: writtenAt], ofItemAtPath: writingURL.path)
guard let delayed = scan.newest(in: delayedURL, after: seenBeforeWrite, bundleIdentifier: "local.cala") else {
    fatalError("Expected the report after it finished writing")
}
let delayedReport = DiagnosticReport(settings: settings, displays: 2, crash: delayed, logURL: logURL)
expect(delayed.date == writtenAt && delayed.summary.capturedAt == date
       && (delayedReport.contexts["activity_before_crash"] as? [String: [[String: Any]]])?["entries"]?.count == 1,
       "a delayed report leaves out launches after its captured time")
let calabashURL = directory.appendingPathComponent("Calabash-fixture.ips")
let calabash = ips.replacingOccurrences(of: "local.cala", with: "local.calabash")
    .replacingOccurrences(of: #""procName":"Cala""#, with: #""procName":"Calabash""#)
try Data(calabash.utf8).write(to: calabashURL)
try FileManager.default.setAttributes([.modificationDate: date.addingTimeInterval(60)], ofItemAtPath: calabashURL.path)
let seen = date.addingTimeInterval(-60)
expect(CrashReporter.newest(in: directory, after: seen, bundleIdentifier: "local.cala") == nil, "Calabash .ips is ignored")
try Data(ips.utf8).write(to: ipsURL)
try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: ipsURL.path)
guard let crash = CrashReporter.newest(in: directory, after: seen, bundleIdentifier: "local.cala") else {
    fatalError("Expected a verified Cala crash")
}
expect(crash.date == date && crash.summary.capturedAt == nil, "a newer Calabash .ips does not hide a Cala crash")
let dsn = "https://test-key@127.0.0.1/1"
var transportBytes = Data()
var completed = false
var offered: CrashReporter.Crash?
let typedNote = "  User supplied \(task) and \(email) deliberately.\n"
let typedContact = "typed@example.net"

func send(kind: Telemetry.Kind, crash: CrashReporter.Crash?, note: String = "", contact: String = "") {
    Telemetry.prepare(settings: settings, displays: 2, crash: crash, logURL: logURL) { report in
        expect(Thread.isMainThread, "prepared report delivered to UI on main")
        excludes(report.preview, allPrivate + frameSecrets)
        let preview = Telemetry.preview(kind: kind, message: note, email: contact, report: report)
        expect((note.isEmpty || preview.contains(note)) && (contact.isEmpty || preview.contains(contact)), "preview keeps user input")
        Telemetry.send(kind: kind, message: note, email: contact, report: report, dsn: dsn, transport: { request, respond in
            expect(!Thread.isMainThread, "build and submit off main")
            expect(request.url?.host == "127.0.0.1", "local fake endpoint")
            let bytes = request.httpBody ?? Data()
            DispatchQueue.main.async { transportBytes = bytes }
            respond(.init(ok: true, detail: "fixture"))
        }) { result in
            expect(result.ok, "fake transport completed")
            completed = true
        }
    }
}

func awaitEnvelope() -> [String: Any] {
    let deadline = Date().addingTimeInterval(5)
    while !completed && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    expect(completed && !transportBytes.isEmpty, "received final envelope bytes")
    let lines = transportBytes.split(separator: 10)
    expect(lines.count == 3, "no raw file attachment")
    let header = try! JSONSerialization.jsonObject(with: Data(lines[1])) as! [String: Any]
    expect(header["length"] as? Int == lines[2].count, "envelope byte size")
    return try! JSONSerialization.jsonObject(with: Data(lines[2])) as! [String: Any]
}

for mode in ["never", "ask", "auto"] {
    transportBytes = Data()
    completed = false
    offered = nil
    CrashReporter.handle(crash, mode: mode, ask: { offered = $0 }) { send(kind: .crash, crash: $0) }
    if mode != "auto" {
        RunLoop.current.run(until: Date().addingTimeInterval(0.03))
        expect(transportBytes.isEmpty && !completed, "\(mode) sends zero bytes without consent")
    }
    if mode == "never" { expect(offered == nil, "never makes no offer"); continue }
    if mode == "ask" {
        expect(offered != nil, "ask offers a crash report")
        send(kind: .crash, crash: offered, note: "typed notes", contact: typedContact)
    }
    let payload = awaitEnvelope()
    let final = String(decoding: transportBytes, as: UTF8.self)
    excludes(final, allPrivate + frameSecrets + ["InvalidUUIDFrame", "bad-uuid"])
    expect(final.contains("Cala.onAppear()") && final.contains("EXC_BREAKPOINT (SIGTRAP)") && final.contains("0x2a"),
           "keep exception and faulting frames")
    expect(final.contains("SIGNAL code 5") && final.contains("0x1, 0x2") && final.contains("24G84") && final.contains("1.5.8"),
           "keep termination, codes and crashed version details")
    let exception = payload["exception"] as? [String: [[String: Any]]]
    let stack = exception?["values"]?.first?["stacktrace"] as? [String: [[String: String]]]
    let frames = stack?["frames"] ?? []
    let fingerprint = payload["fingerprint"] as? [String] ?? []
    let byOffset = Dictionary(uniqueKeysWithValues: frames.compactMap { frame in frame["instruction_addr"].map { ($0, frame) } })
    excludes(String(decoding: try JSONSerialization.data(withJSONObject: frames), as: UTF8.self), frameSecrets)
    excludes(fingerprint.joined(separator: "\n"), frameSecrets)
    expect(byOffset["0x2b"]?["function"] == "<redacted>" && byOffset["0x2c"]?["function"] == "<redacted>",
           "redact nested JSON and Google URLs inside symbols")
    expect(byOffset["0x10"]?["module"] == "<other>" && byOffset["0x10"]?["image_uuid"] == otherUUID &&
           byOffset["0x10"]?["function"] == "<redacted>", "keep foreign image UUID and offset only with a redacted symbol")
    expect(byOffset["0x11"]?["module"] == "libSystem.B.dylib" && byOffset["0x11"]?["function"] == "dispatch call" &&
           byOffset["0x11"]?["image_uuid"] == systemUUID && byOffset["0x12"]?["function"] == "<redacted>",
           "use the system path basename and require single spaces in symbols")
    expect(frames.count == 6 && frames.allSatisfy { $0["image_uuid"].flatMap(UUID.init(uuidString:)) != nil },
           "skip invalid UUIDs and include UUIDs and offsets for all exported frames")
    expect(fingerprint.contains("Cala.onAppear()") && fingerprint.contains("\(calaUUID)+43") && fingerprint.contains("\(calaUUID)+44"),
           "fingerprint uses only accepted symbols or UUID and offset")
    let reportContexts = payload["contexts"] as? [String: Any]
    let beforeCrash = reportContexts?["activity_before_crash"] as? [String: [[String: Any]]]
    let entries = beforeCrash?["entries"]
    expect(entries?.count == 1 && entries?.first?["status"] as? Int == 503, "keep activity before the crash")
    if mode == "ask" {
        expect(payload["message"] as? String == "typed notes" && final.contains(typedContact), "ask keeps typed content")
    }
}

transportBytes = Data()
completed = false
send(kind: .problem, crash: nil, note: typedNote, contact: typedContact)
let manual = awaitEnvelope()
let manualContexts = manual["contexts"] as! [String: Any]
let feedback = manualContexts["feedback"] as! [String: String]
expect(feedback["message"] == typedNote && feedback["contact_email"] == typedContact, "manual preserves exact typed content")
let automatic = manualContexts.filter { $0.key != "feedback" }
excludes(String(decoding: try JSONSerialization.data(withJSONObject: automatic), as: UTF8.self), allPrivate)
print("PASS structured diagnostics and final envelopes for manual, never, ask and auto")
print("PASS Calabash rejected and stack/fingerprint leak cases excluded")
