import AppKit
import Foundation
import CoreServices
import SwiftUI

if let path = ProcessInfo.processInfo.environment["CALA_FIXTURE_LOCK"] {
    let fm = FileManager.default
    let cwd = fm.currentDirectoryPath
    let probe = open(path, O_RDONLY)
    var info = stat(), inherited = stat(), device = stat()
    guard Array(CommandLine.arguments.dropFirst()) == ["-p", "ok", "--model", "haiku", "--max-turns", "1", "--tools", ""],
          URL(fileURLWithPath: cwd).lastPathComponent.hasPrefix("cala-renew-"),
          try fm.contentsOfDirectory(atPath: cwd).isEmpty,
          stat("/dev/null", &device) == 0,
          (0...2).allSatisfy({ fstat(Int32($0), &info) == 0 && info.st_rdev == device.st_rdev }),
          probe >= 0, fstat(probe, &info) == 0,
          [3, 4].contains(where: { fstat(Int32($0), &inherited) == 0 && inherited.st_ino == info.st_ino }),
          flock(probe, LOCK_EX | LOCK_NB) == -1, errno == EWOULDBLOCK else { exit(2) }
    exit(0)
}

if CommandLine.arguments.dropFirst().first == "app-server",
   let account = ProcessInfo.processInfo.environment["CALA_FIXTURE_CODEX_ACCOUNT"],
   let trace = ProcessInfo.processInfo.environment["CALA_FIXTURE_CODEX_TRACE"] {
    runResetServerDouble(arguments: [account, trace])
    exit(0)
}

// The fixtures exercise usage state without starting the app or its module registry.
func log(_ message: String) {}
final class ModuleCancellation: @unchecked Sendable {
    private let fixture: Bool
    init(fixture: Bool = false) { self.fixture = fixture }
    var isCancelled: Bool {
        guard fixture else { fatalError("Unexpected service startup") }
        return false
    }
    func cancel() { fatalError("Unexpected service startup") }
}

let now = Date(timeIntervalSince1970: 1_750_000_000)
let hour: TimeInterval = 3600
let day = 24 * hour
let week = 7 * day
var passed = 0
var failed = 0

func expect(_ name: String, _ condition: Bool) {
    if condition { passed += 1 } else { failed += 1 }
    print("\(condition ? "PASS" : "FAIL") \(name)")
}

func quota(_ id: String, used: Double, duration: TimeInterval, elapsed: TimeInterval,
           minutes: Double? = nil) -> UsageWindow {
    UsageWindow(id: id, title: id, used: used, resetsAt: now.addingTimeInterval(duration - elapsed), durationMinutes: minutes)
}

func pace(_ window: UsageWindow, _ samples: [(Date, Double)] = []) -> PaceResult? {
    UsagePaceProjection.pace(window, samples: samples, now: now)
}

func near(_ actual: TimeInterval?, _ expected: TimeInterval) -> Bool {
    actual.map { abs($0 - expected) < 0.001 } ?? false
}

let measuring = calendarText("Measuring pace…", "Midiendo el ritmo…")
for used in [1.0, 0.5] {
    let codex = quota("secondary", used: used, duration: week, elapsed: 31 * 60, minutes: 10080)
    let result = pace(codex)
    expect("Codex weekly at 31 min and \(used)% used stays in measuring",
           result?.warn == false && result?.secondsToEmpty == .infinity && result?.text == measuring)
}

for id in ["secondary", "seven_day", "seven_day_opus", "seven_day_sonnet", "weekly_all-1", "weekly_scoped-2"] {
    let result = pace(quota(id, used: 50, duration: week, elapsed: day, minutes: id == "secondary" ? 10080 : nil))
    expect("\(id) at 50% after one day projects exhaustion in one day",
           result?.warn == true && near(result?.secondsToEmpty, day) && result?.secondsToReset == 6 * day)
}

let scopedReset = now.addingTimeInterval(5 * day).timeIntervalSince1970
let opus: [String: Any] = ["kind": "weekly_scoped", "percent": 10, "resets_at": scopedReset,
                           "scope": ["model": ["id": "opus", "display_name": "Opus"]]]
let sonnet: [String: Any] = ["kind": "weekly_scoped", "percent": 20, "resets_at": scopedReset,
                             "scope": ["model": ["id": NSNull(), "display_name": "Sonnet"]]]
let earlier = UsageJSON.claude(["limits": [opus, sonnet]], at: now.addingTimeInterval(-7 * hour))
let reordered = UsageJSON.claude(["limits": [sonnet, opus]], at: now)
var history = UsagePaceHistory()
history.ingest(earlier, for: .claude, now: now)
history.ingest(reordered, for: .claude, now: now)
let reorderedPaces = reordered.windows.compactMap { history.pace(.claude, $0, now: now) }
expect("Reordering Opus and Sonnet keeps both histories flat and does not warn",
       reorderedPaces.count == 2 && reorderedPaces.allSatisfy {
           !$0.warn && $0.text == calendarText("No recent use", "Sin uso reciente")
       })

var renamedOpus = opus
renamedOpus["scope"] = ["model": ["id": "opus", "display_name": "Claude Opus"]]
let renamed = UsageJSON.claude(["limits": [renamedOpus]], at: now)
expect("A model ID keeps the same history key when its display name changes",
       renamed.windows.first.map { UsagePaceHistory.key(.claude, $0) } ==
           earlier.windows.first.map { UsagePaceHistory.key(.claude, $0) })

let positionalKey = "claude|weekly_scoped-0"
var persisted = history.persistedSamples
persisted[positionalKey] = [[earlier.date.timeIntervalSince1970, 10], [now.timeIntervalSince1970, 20]]
var restored = UsagePaceHistory()
restored.restore(persisted, now: now)
let cached = quota("weekly_scoped-0", used: 20, duration: week, elapsed: 2 * day)
restored.ingest(UsageReading(windows: [cached], plan: nil, date: now), for: .claude, now: now)
expect("Positional Claude keys are discarded on restore and ignored in cached readings",
       restored.persistedSamples == history.persistedSamples && restored.pace(.claude, cached, now: now)?.warn == false)

for id in ["primary", "five_hour", "session-0"] {
    let minutes: Double? = id == "primary" ? 300 : nil
    let early = pace(quota(id, used: 50, duration: 5 * hour, elapsed: 1799, minutes: minutes))
    let ready = pace(quota(id, used: 50, duration: 5 * hour, elapsed: 1800, minutes: minutes))
    expect("\(id) waits until 30 minutes of a 5-hour window",
           early?.warn == false && early?.text == measuring && ready?.warn == true && near(ready?.secondsToEmpty, 1800))
}

let unused = pace(quota("five_hour", used: 0, duration: 5 * hour, elapsed: hour))
expect("Zero usage shows the unused status", unused?.warn == false && unused?.secondsToEmpty == .infinity &&
       unused?.text == calendarText("Not used yet", "Sin uso todavía"))

let belowMinimum = pace(quota("five_hour", used: 4.9, duration: 5 * hour, elapsed: hour))
let atMinimum = pace(quota("five_hour", used: 5, duration: 5 * hour, elapsed: hour))
expect("The cumulative usage threshold is inclusive at 5%",
       belowMinimum?.text == measuring && atMinimum?.warn == false && near(atMinimum?.secondsToEmpty, 19 * hour))

let steepSamples = [(now.addingTimeInterval(-900), 0.0), (now, 50.0)]
let unknown = pace(quota("unknown", used: 50, duration: 5 * hour, elapsed: hour), steepSamples)
let beforeStart = pace(quota("primary", used: 50, duration: 5 * hour, elapsed: -1, minutes: 300), steepSamples)
expect("Unknown duration and a not-yet-active window both suppress the recent projection",
       unknown?.warn == false && unknown?.text == measuring && beforeStart?.warn == false && beforeStart?.text == measuring)

let resetBoundary: [(elapsed: TimeInterval, warns: Bool)] = [(8969, true), (8970, false), (9000, false), (9001, false)]
for (elapsed, warns) in resetBoundary {
    let result = pace(quota("session-0", used: 50, duration: 5 * hour, elapsed: elapsed))
    expect("Exhaustion warning respects the reset margin at \(elapsed) elapsed seconds",
           result?.warn == warns && near(result?.secondsToEmpty, elapsed))
}
let fractionalBoundary = pace(quota("five_hour", used: 15, duration: 5 * hour, elapsed: 2691))
expect("At 15% after 2691 seconds, exhaustion exactly 60 seconds before reset does not warn",
       fractionalBoundary?.warn == false && fractionalBoundary?.secondsToReset == 15309 &&
       near(fractionalBoundary?.secondsToEmpty, 15249))

let recentWindow = quota("five_hour", used: 20, duration: 5 * hour, elapsed: 2 * hour)
let recentChanges: [(span: TimeInterval, delta: Double, warns: Bool)] = [(899, 10, false), (900, 4.9, false), (900, 10, true)]
for (span, delta, warns) in recentChanges {
    let result = pace(recentWindow, [(now.addingTimeInterval(-span), 20 - delta), (now, 20), (now.addingTimeInterval(5), 90)])
    expect("A recent rise of \(delta) points over \(span) seconds uses the correct rate and ignores future readings",
           result?.warn == warns && near(result?.secondsToEmpty, warns ? 7200 : 28800))
}

let flat = pace(recentWindow, [(now.addingTimeInterval(-1440), 20), (now, 20)])
expect("Sufficient flat readings show the no-recent-use status",
       flat?.warn == false && flat?.text == calendarText("No recent use", "Sin uso reciente"))

let custom = quota("custom", used: 20, duration: 1800, elapsed: 600, minutes: 30)
let customResult = pace(custom, [(now.addingTimeInterval(-1200), 0), (now, 20)])
expect("A custom window honors its reported duration and ignores samples from before its start",
       customResult?.warn == false && near(customResult?.secondsToEmpty, 2400))

var inactive = quota("five_hour", used: 50, duration: 5 * hour, elapsed: 5 * hour)
expect("A reset at the current time has no pace line", pace(inactive) == nil)
inactive.resetsAt = nil
expect("A missing reset has no pace line", pace(inactive) == nil)

let activeCodex = QuotaAccount(account: "account-a", subject: "subject-a")
let rolloutJSON = """
{"timestamp":1750000000,"type":"event_msg","payload":{"type":"token_count","account_id":"account-b","rate_limits":{
"account_id":null,"primary":{"used_percent":95,"window_minutes":10080,"resets_at":1750100000}}}}
"""
func parseRollout(_ json: String) -> UsageJSON.CodexRollout {
    guard let event = UsageJSON.codexRollout(Data(json.utf8)) else { fatalError("Invalid rollout fixture") }
    return event
}
let foreignRollout = parseRollout(rolloutJSON)
let matchingRollout = parseRollout(rolloutJSON
    .replacingOccurrences(of: "1750000000", with: "1749999990")
    .replacingOccurrences(of: "\"account-b\"", with: "\"account-a\",\"user_id\":\"subject-a\"")
    .replacingOccurrences(of: "\"used_percent\":95", with: "\"used_percent\":20"))
let foreignSpanRollout = parseRollout(rolloutJSON
    .replacingOccurrences(of: "1750000000", with: "1750000001")
    .replacingOccurrences(of: "\"account_id\":\"account-b\",", with: ""))
var rolloutDisplay = UsageState(provider: .codex, signedIn: true)
if let accepted = UsageService.latestCodexRollout([foreignSpanRollout, foreignRollout, matchingRollout],
                                                 activeAccount: activeCodex, since: nil, now: now) {
    rolloutDisplay.acceptReading(accepted.reading, original: nil)
}
expect("Latest unlabeled balance is display-only despite a preceding foreign marker",
       foreignRollout.identity(for: activeCodex) == .foreign
       && rolloutDisplay.remaining(now) == 5
       && rolloutDisplay.orderedWindows.allSatisfy { UsagePace.thresholdAlert(rolloutDisplay, $0, threshold: 20, now: now) == nil })
let outerRollout = parseRollout(rolloutJSON.replacingOccurrences(of: "\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"account_id\":\"account-b\",",
                                                                with: "\"type\":\"event_msg\",\"account_id\":\"account-b\",\"payload\":{\"type\":\"token_count\","))
let nestedRollout = parseRollout(rolloutJSON.replacingOccurrences(of: "\"account_id\":\"account-b\",", with: "\"info\":{\"account_id\":\"account-b\"},"))
let conflictingRollout = parseRollout(rolloutJSON.replacingOccurrences(of: "\"account_id\":null", with: "\"account_id\":\"account-a\",\"user_id\":\"subject-a\""))
expect("Outer, nested and conflicting rollout identities fail closed",
       [outerRollout, nestedRollout, conflictingRollout].allSatisfy {
           UsageService.latestCodexRollout([$0], activeAccount: activeCodex, since: nil, now: now) == nil
       } && matchingRollout.identity(for: activeCodex) == .matching && foreignSpanRollout.identity(for: activeCodex) == .unlabeled)

let accountOnly = parseRollout(rolloutJSON.replacingOccurrences(of: "account-b", with: "account-a"))
for (event, account, canAlert) in [(accountOnly, activeCodex, true), (foreignSpanRollout, activeCodex, false),
                                    (foreignRollout, nil, false)] {
    let selected = UsageService.latestCodexRollout([event], activeAccount: account, since: nil, now: now)!
    rolloutDisplay.acceptReading(selected.reading, original: nil)
    expect("A tail scan uses only the row identity (\(event.identity(for: activeCodex)))",
           rolloutDisplay.remaining(now) == 5 && (UsagePace.thresholdAlert(rolloutDisplay, selected.reading.windows[0],
                                                                           threshold: 20, now: now) != nil) == canAlert)
}

// A rollout's session_meta names its creator: the ChatGPT user id, not the token subject, is compared.
let creatorCodex = QuotaAccount(account: "account-a", subject: "subject-a", creatorUser: "user-a")
let creator = UsageJSON.CodexRollout.creatorIdentity
expect("A session_meta creator naming the active account and user is trusted",
       creator("account-a", "user-a", creatorCodex) == .matching && creator("account-a", nil, creatorCodex) == .matching
       && creator("account-a", nil, activeCodex) == .matching)
expect("A session_meta creator naming another account or user is foreign; none is unlabeled",
       creator("account-b", "user-a", creatorCodex) == .foreign && creator("account-a", "user-b", creatorCodex) == .foreign
       && creator(nil, nil, creatorCodex) == .unlabeled)
expect("Without a readable active login a creator is never foreign",
       creator("account-a", "user-a", nil) == .unlabeled && creator("account-b", nil, nil) == .unlabeled)
expect("A creator user the active login cannot confirm stays unlabeled",
       creator("account-a", "user-a", activeCodex) == .unlabeled && creator(nil, "user-a", creatorCodex) == .unlabeled)
expect("A row and its file combine fail-closed",
       UsageJSON.CodexRollout.combined(.unlabeled, .matching) == .matching
       && UsageJSON.CodexRollout.combined(.matching, .foreign) == .foreign
       && UsageJSON.CodexRollout.combined(.foreign, .matching) == .foreign
       && UsageJSON.CodexRollout.combined(.unlabeled, .unlabeled) == .unlabeled)
let meta = UsageJSON.object(Data(#"{"timestamp":"2026-11-05T09:00:00Z","type":"session_meta","payload":{"id":"s","creator_account_id":"account-a","creator_user_id":"user-a"}}"#.utf8))!
expect("session_meta exposes its creator ids", UsageJSON.codexSessionCreator(meta).map { $0.account == "account-a" && $0.user == "user-a" } == true
       && UsageJSON.codexSessionCreator(UsageJSON.object(Data(rolloutJSON.utf8))!) == nil)
do {
    let url = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("rollout-creator.jsonl")
    let foreignMeta = #"{"type":"session_meta","payload":{"creator_account_id":"account-b"}}"#
    let matchingMeta = foreignMeta.replacingOccurrences(of: "account-b", with: "account-a")
    let unlabeled = rolloutJSON.replacingOccurrences(of: "\"account_id\":\"account-b\",", with: "")
        .replacingOccurrences(of: "\n", with: "")
    let filler = String(repeating: " ", count: 262_144)
    var cached: UsageService.CodexCreator?
    func read(_ meta: String) throws -> [UsageJSON.CodexRollout] {
        try Data((meta + "\n" + filler + "\n" + unlabeled + "\n").utf8).write(to: url, options: .atomic)
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        return UsageService.readCodexRollouts(file, creator: &cached)
    }
    let foreign = try read(foreignMeta)
    let events = foreign + [matchingRollout]
    expect("A foreign creator outside the tail cannot replace the active account's balance",
           foreign.count == 1
           && UsageService.latestCodexRollout(events, activeAccount: creatorCodex, since: nil, now: now)?.reading.date
           == matchingRollout.reading.date)
    let anonymous = UsageService.latestCodexRollout(events, activeAccount: nil, since: nil, now: now)
    expect("A missing active account still allows the latest rollout as display-only",
           anonymous?.identified == false && anonymous?.reading.date == foreign.first?.reading.date)
    let replacement = try read(matchingMeta)
    expect("A replacement rollout is attributed to its own creator",
           UsageService.latestCodexRollout(replacement, activeAccount: creatorCodex, since: nil, now: now)?.identified == true)
}

func jwtPart(_ object: [String: Any]) -> String {
    try! JSONSerialization.data(withJSONObject: object).base64EncodedString()
        .replacingOccurrences(of: "=", with: "").replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
}
let idToken = ["e30", jwtPart(["sub": "subject-a", "https://api.openai.com/auth": ["chatgpt_user_id": "user-a"]]), "sig"].joined(separator: ".")
let login = UsageJSON.codexAccount(["tokens": ["account_id": "account-a", "id_token": idToken]])
expect("auth.json yields the account, the token subject and the ChatGPT user id",
       login?.account == "account-a" && login?.subject == "subject-a" && login?.creatorUser == "user-a")
for format in ["http", "rpc"] {
    let data = format == "rpc"
        ? ["primary": ["usedPercent": 20, "windowDurationMins": 10080]]
        : ["primary_window": ["used_percent": 20, "limit_window_seconds": 604800]]
    let api = UsageJSON.codex(data, at: now, format: format)
    rolloutDisplay.acceptReading(api, original: nil)
    func fallback(_ seconds: Double) -> UsageReading? {
        UsageService.latestCodexRollout([foreignSpanRollout], activeAccount: activeCodex, since: nil,
                                       now: now.addingTimeInterval(seconds), current: rolloutDisplay.reading)?.reading
    }
    expect("A \(format) balance takes priority through 15 minutes inclusive",
           fallback(900) == nil && rolloutDisplay.remaining(now) == 80 && fallback(901)?.codexRolloutIdentified == false)
}

let eventPaths = ["/sessions/old/rollout-resumed.jsonl", "/sessions/other.txt"]
let fileFlags = eventPaths.map { _ in FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile) }
let scheduleRolloutScan = UsageService.changedCodexRollouts
let currentCodexAPI = rolloutDisplay.reading
expect("Fresh API results and disabled Codex suppress session scans",
       scheduleRolloutScan(eventPaths, fileFlags, true, currentCodexAPI, now.addingTimeInterval(900), nil) == []
       && scheduleRolloutScan(eventPaths, fileFlags, false, nil, now, nil) == [])
expect("Expired API results rescan only changed rollouts, including resumed sessions",
       scheduleRolloutScan(eventPaths, fileFlags, true, currentCodexAPI, now.addingTimeInterval(901), [])?.map(\.path)
       == [eventPaths[0]])
expect("The first event after skipped API-window changes rebuilds the shortlist",
       scheduleRolloutScan(eventPaths, fileFlags, true, currentCodexAPI, now.addingTimeInterval(901), nil) == nil)
expect("Removing a shortlisted rollout brings the next file back into consideration",
       scheduleRolloutScan([eventPaths[0]], [FSEventStreamEventFlags(kFSEventStreamEventFlagItemRemoved)],
                           true, nil, now, [URL(fileURLWithPath: eventPaths[0])]) == nil)
expect("Directory changes and missed events request a full walk",
       [kFSEventStreamEventFlagItemIsDir, kFSEventStreamEventFlagMustScanSubDirs,
        kFSEventStreamEventFlagUserDropped, kFSEventStreamEventFlagKernelDropped].allSatisfy {
           scheduleRolloutScan(["/sessions/old"], [FSEventStreamEventFlags($0)], true, nil, now, []) == nil
       })

func codexReading(_ slot: String, used: Double = 20, reset: Date, at date: Date = now, model: String? = nil,
                  minutes: Int = 10080) -> UsageReading {
    var window: [String: Any] = ["used_percent": used, "window_minutes": minutes, "resets_at": reset.timeIntervalSince1970]
    if let model { window["model_id"] = model }
    return UsageJSON.codex([slot: window, "plan_type": "pro"], at: date, format: "local")
}

let weeklyReset = now.addingTimeInterval(day)
func alertBase(_ reading: UsageReading) -> String? {
    guard let window = reading.windows.first else { return nil }
    return UsageWindowObservation.capture(reading, provider: .codex)[window.id]?.alertCycle(provider: .codex, window: window)?.base
}
let primary = codexReading("primary", reset: weeklyReset)
let secondary = codexReading("secondary", used: 70, reset: weeklyReset)
let sharedWeekly = alertBase(primary)
expect("A Codex weekly meter keeps its alert identity after moving from primary to secondary",
       sharedWeekly != nil && sharedWeekly == alertBase(secondary))
expect("Alert storage distinguishes meter scope and duration across cycles",
       sharedWeekly != alertBase(codexReading("primary", reset: weeklyReset, model: "o3"))
       && sharedWeekly != alertBase(codexReading("primary", reset: weeklyReset, minutes: 300))
       && sharedWeekly == alertBase(codexReading("primary", reset: weeklyReset.addingTimeInterval(60))))
let countdown = UsageJSON.codex(["secondary_window": ["used_percent": 70, "limit_window_seconds": week,
                                                       "reset_after_seconds": day + 1]], at: now, format: "http")
expect("Countdown jitter within the same reset minute preserves the alert identity", sharedWeekly == alertBase(countdown))

func thresholdAlerts(_ reading: UsageReading) -> [UsagePace.AlertContext] {
    var state = UsageState(provider: .codex, signedIn: true)
    state.acceptReading(reading, original: nil)
    return state.orderedWindows.compactMap { UsagePace.thresholdAlert(state, $0, threshold: 20, now: now) }
}

expect("A fresh exhausted window triggers the threshold alert",
       thresholdAlerts(codexReading("primary", used: 100, reset: weeklyReset)).count == 1)
expect("A stale or reset exhausted window does not trigger the threshold alert",
       thresholdAlerts(codexReading("primary", used: 100, reset: weeklyReset, at: now.addingTimeInterval(-day))).isEmpty
       && thresholdAlerts(codexReading("primary", used: 100, reset: now)).isEmpty)

let minute = Int(weeklyReset.timeIntervalSince1970 / 60)
let minuteReset = Date(timeIntervalSince1970: Double(minute) * 60)
func estimatedAlert(_ offset: TimeInterval) -> UsagePace.AlertContext? {
    let reading = UsageJSON.codex(["primary_window": ["used_percent": 95, "limit_window_seconds": week,
                                                        "reset_after_seconds": minuteReset.timeIntervalSince(now) + offset]],
                                  at: now, format: "http")
    return thresholdAlerts(reading).first
}
guard let beforeMinute = estimatedAlert(-1), let afterMinute = estimatedAlert(1) else { fatalError("Missing threshold candidates") }
let firedAt = now.timeIntervalSince1970
let migrated = UsagePace.migratedAlerts(["codex|primary|\(minute - 1)|thr": firedAt,
                                       "codex|604800|\(minute)|shared|proj": firedAt])
let movedAlert = thresholdAlerts(codexReading("secondary", used: 95, reset: minuteReset)).first!
expect("Migrated primary follows weekly to secondary, including old canonical and v2 keys",
       movedAlert.wasFired("thr", recorded: migrated) && beforeMinute.wasFired("proj", recorded: migrated)
       && !afterMinute.wasFired("proj", recorded: UsagePace.migratedAlerts(["codex|primary|\(minute)|thr": firedAt]))
       && movedAlert.wasFired("thr", recorded: UsagePace.migratedAlerts(["v2|codex|604800|\(minute)|shared|thr": firedAt])))
let recorded = [beforeMinute.id("thr"): beforeMinute.cycle.reset.timeIntervalSince1970]
expect("Reset dates deduplicate :57/:59 and both inclusive ten-minute boundaries",
       estimatedAlert(-3)!.wasFired("thr", recorded: recorded) && afterMinute.wasFired("thr", recorded: recorded)
       && [-601.0, 599].allSatisfy { estimatedAlert($0)!.wasFired("thr", recorded: recorded) }
       && [-602.0, 600].allSatisfy { !estimatedAlert($0)!.wasFired("thr", recorded: recorded) })

let models = UsageJSON.codex([
    "primary": ["used_percent": 95, "window_minutes": 10080, "resets_at": scopedReset, "model_id": "o3"],
    "secondary": ["used_percent": 95, "window_minutes": 10080, "resets_at": scopedReset, "model_id": "gpt-5"]
], at: now, format: "local")
let modelAlerts = thresholdAlerts(models)
let modelObservations = UsageWindowObservation.capture(models, provider: .codex)
expect("Equal-duration Codex models with identical 5% balances and resets both qualify for distinct alerts",
       modelObservations["primary"]?.meter?.scope == .modelID("o3")
       && modelObservations["secondary"]?.meter?.scope == .modelID("gpt-5")
       && modelAlerts.count == 2 && !modelAlerts[1].wasFired("thr", recorded: [modelAlerts[0].id("thr"): modelAlerts[0].cycle.reset.timeIntervalSince1970]))

let series = QuotaSeries(provider: .codex, profile: QuotaProfileID(rawValue: "test"), plan: "pro",
                         meter: QuotaMeter(scope: .shared, durationSeconds: Int(week)), timeZoneID: "UTC")
let cycle = QuotaCycle(reset: weeklyReset, segmentStart: now)
let reading20 = QuotaObservation(series: series, date: now, used: 20, reset: weeklyReset, source: .api)
let reading70 = QuotaObservation(series: series, date: now, used: 70, reset: weeklyReset, source: .api)
let oldForecast = UsagePace.CachedForecast(
    result: ForecastResult(expectedUsed: 100, exhaustProbability: 1, eta: now.addingTimeInterval(900),
                           readiness: .likely, hitWeeks: 4, effectiveWeeks: 4), calculatedAt: now
)
var entry = UsagePace.Entry(key: UsagePace.ForecastKey(observation: reading20, cycle: cycle))
let inFlight = entry.key
entry.cache(oldForecast, for: inFlight)
entry.update(reading20)
expect("Replaying the same observation retains its forecast", entry.cached != nil)
entry.update(reading70)
expect("A 20% to 70% reading invalidates the cached forecast immediately", entry.cached == nil && entry.key != inFlight)
entry.cache(oldForecast, for: inFlight)
expect("An in-flight ETA for the 20% reading cannot publish against the 70% reading", entry.cached == nil)
let refreshed70 = QuotaObservation(series: series, date: now.addingTimeInterval(60), used: 70, reset: weeklyReset, source: .api)
let previousKey = entry.key
entry.update(refreshed70)
expect("New observation time invalidates even an unchanged counter", entry.key != previousKey)
let newReset = weeklyReset.addingTimeInterval(60)
let resetReading = QuotaObservation(series: series, date: refreshed70.date, used: 70, reset: newReset, source: .api)
let resetCycle = QuotaCycle(reset: newReset, segmentStart: resetReading.date)
var resetEntry = UsagePace.Entry(key: UsagePace.ForecastKey(observation: resetReading, cycle: resetCycle))
resetEntry.cache(oldForecast, for: entry.key)
expect("A reset change rejects a result from the previous cycle", resetEntry.cached == nil)

// The card keeps the previous result between readings; alerts only ever see the current reading's result.
do {
    let quickResult = ForecastResult(expectedUsed: 25, exhaustProbability: nil, eta: nil, etaRange: nil, readiness: .quick,
                                     hitWeeks: 0, effectiveWeeks: 0, learningDays: 1, confidence: .initial, display: .remaining)
    let first = QuotaObservation(series: series, date: now, used: 20, reset: weeklyReset, source: .api)
    let second = QuotaObservation(series: series, date: now.addingTimeInterval(300), used: 21, reset: weeklyReset, source: .api)
    var carry = UsagePace.Entry.advanced(nil, with: first)
    expect("First launch has nothing to show until a result exists", carry.displayed(at: now) == nil)
    carry.cache(.init(result: quickResult, calculatedAt: now), for: carry.key)
    carry = UsagePace.Entry.advanced(carry, with: second)
    expect("A new reading keeps showing the previous result instead of blanking",
           carry.displayed(at: now)?.result == quickResult && carry.cached == nil)
    expect("Alerts are not driven by the carried-over result", carry.cached == nil)
    let fresh = ForecastResult(expectedUsed: 30, exhaustProbability: nil, eta: nil, etaRange: nil, readiness: .quick,
                               hitWeeks: 0, effectiveWeeks: 0, learningDays: 1, quickWarning: true)
    carry.cache(.init(result: fresh, calculatedAt: now.addingTimeInterval(301)), for: carry.key)
    expect("The recompute for the new reading replaces the carried result",
           carry.displayed(at: now)?.result == fresh && carry.cached?.result == fresh && carry.carried == nil)

    let third = QuotaObservation(series: series, date: now.addingTimeInterval(600), used: 22, reset: weeklyReset, source: .api)
    let stale = UsagePace.Entry.advanced(carry, with: third)
    let late = QuotaObservation(series: series, date: now.addingTimeInterval(900), used: 23, reset: weeklyReset, source: .api)
    var inFlightCarry = UsagePace.Entry.advanced(stale, with: late)
    inFlightCarry.cache(.init(result: quickResult, calculatedAt: now.addingTimeInterval(901)), for: stale.key)
    expect("A result finishing after a newer reading is carried for display, never cached for alerts",
           inFlightCarry.displayed(at: now)?.result == quickResult && inFlightCarry.cached == nil)

    let otherPlan = QuotaSeries(provider: .codex, profile: QuotaProfileID(rawValue: "test"), plan: "plus",
                                meter: series.meter, timeZoneID: "UTC")
    let otherAccount = QuotaSeries(provider: .codex, profile: QuotaProfileID(rawValue: "other"), plan: "pro",
                                   meter: series.meter, timeZoneID: "UTC")
    for changed in [otherPlan, otherAccount] {
        let moved = QuotaObservation(series: changed, date: now.addingTimeInterval(600), used: 21, reset: weeklyReset, source: .api)
        expect("A series change clears the carried result", UsagePace.Entry.advanced(carry, with: moved).displayed(at: now) == nil)
    }
    let nextReset = QuotaObservation(series: series, date: now.addingTimeInterval(600), used: 0,
                                     reset: weeklyReset.addingTimeInterval(week), source: .api)
    expect("A new resets_at clears the pre-reset result", UsagePace.Entry.advanced(carry, with: nextReset).displayed(at: now) == nil)
    let dropped = QuotaObservation(series: series, date: now.addingTimeInterval(600), used: 2, reset: weeklyReset, source: .api)
    expect("A counter that drops at a reset clears the pre-reset result", UsagePace.Entry.advanced(carry, with: dropped).displayed(at: now) == nil)
}

var exhaustedOpus = opus
let opusObservedAt = now.addingTimeInterval(-4 * hour)
exhaustedOpus["percent"] = 100
exhaustedOpus["observed_at"] = opusObservedAt.timeIntervalSince1970
let api = UsageJSON.claude(["limits": [exhaustedOpus]], at: now.addingTimeInterval(-60))
let local = UsageJSON.claude(["five_hour": ["used_percentage": 10, "resets_at": now.addingTimeInterval(hour).timeIntervalSince1970]],
                            at: now, local: true)
var claude = UsageState(provider: .claude)
var disconnectedClaude = UsageState(provider: .claude, signedIn: true, didDetectSession: true)
disconnectedClaude.acceptReading(api, original: nil)
disconnectedClaude.error = "Previous error"
disconnectedClaude.setClaudeSession(signedIn: false, plan: nil, detection: "Sign in again")
expect("Claude disappears and clears cached quota when its credential disappears",
       !disconnectedClaude.available && disconnectedClaude.error == nil
       && disconnectedClaude.reading == nil && disconnectedClaude.windowObservations.isEmpty
       && disconnectedClaude.remaining(now) == nil && !disconnectedClaude.allowsProviderRequests(at: now))
disconnectedClaude.setClaudeSession(signedIn: true, plan: nil, detection: "Signed in")
expect("Claude returns and can request fresh quota after login",
       disconnectedClaude.available && disconnectedClaude.error == nil
       && disconnectedClaude.remaining(now) == nil && disconnectedClaude.allowsProviderRequests(at: now))

let claudeFixture = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("claude-credentials-fixture")
try FileManager.default.createDirectory(at: claudeFixture, withIntermediateDirectories: true)
let claudeCredentialFile = claudeFixture.appendingPathComponent(".credentials.json")
let claudeFixtureRun = ModuleCancellation(fixture: true)
func fakeClaudeResponse(_ url: String, status: Int) -> HTTPURLResponse? {
    HTTPURLResponse(url: URL(string: url)!, statusCode: status, httpVersion: nil, headerFields: nil)
}
var contactedClaudeUsage = false
let missingClaudeCredential = UsageService.fetchClaude(
    directory: claudeFixture.path, services: [], cancel: claudeFixtureRun, transport: { _, _ in
        contactedClaudeUsage = true
        return (Data(), nil)
    })
expect("Claude usage reports a missing credential without making a request",
       missingClaudeCredential.status == 401 && missingClaudeCredential.missingClaudeCredential
       && !missingClaudeCredential.skipped && !contactedClaudeUsage)
try Data(#"{"claudeAiOauth":{"accessToken":"","refreshToken":""}}"#.utf8).write(to: claudeCredentialFile)
for (language, claudeMessage, codexMessage, connected) in [
    ("en", "Not detected. Open Claude Code and run /login.", "Not detected. Run codex login and sign in with ChatGPT.", "Connected"),
    ("es", "No detectado. Abre Claude Code y ejecuta /login.", "No detectado. Ejecuta codex login e inicia sesión con ChatGPT.", "Conectado")
] {
    let previousLanguage = appLanguageOverride
    appLanguageOverride = language
    let result = UsageService.fetchClaude(directory: claudeFixture.path, services: [], cancel: claudeFixtureRun,
                                          transport: { _, _ in contactedClaudeUsage = true; return (Data(), nil) })
    expect("Settings shows each provider's localized connection status and setup instructions (\(language))",
           UsageService.connectionMessage(for: .claude, connected: false) == claudeMessage
           && UsageService.connectionMessage(for: .codex, connected: false) == codexMessage
           && UsageProvider.allCases.allSatisfy { UsageService.connectionMessage(for: $0, connected: true) == connected })
    appLanguageOverride = previousLanguage
    expect("Empty Claude tokens never put login instructions in usage results (\(language))",
           result.missingClaudeCredential && result.error == nil && !contactedClaudeUsage)
}
let fakeClaudeCredential = UsageService.Credential(token: "fixture-access-token", plan: nil, expiresAt: nil)
try Data(#"{"claudeAiOauth":{"accessToken":"expired-fixture-token","expiresAt":1}}"#.utf8).write(to: claudeCredentialFile)
var probedClaudeCLI = false
let expiredClaude = UsageService.fetchClaude(directory: claudeFixture.path, services: [], cancel: claudeFixtureRun,
    transport: { _, _ in contactedClaudeUsage = true; return (Data(), nil) },
    resolveResetVersion: { probedClaudeCLI = true; return "2.1.286" })
expect("Expired Claude credentials are rejected locally without probing the CLI or sending a request",
       expiredClaude.status == 401 && expiredClaude.expired && expiredClaude.credentialStamp?.expired == true
       && expiredClaude.error == nil && !probedClaudeCLI && !contactedClaudeUsage)
var claudeProbeClock = Date()
let claudeProbeExpiry = claudeProbeClock.addingTimeInterval(60)
let expiringClaudeCredential = UsageService.Credential(
    token: "expiring-fixture-token", plan: nil, expiresAt: claudeProbeExpiry.timeIntervalSince1970 * 1_000)
let expiredDuringProbe = UsageService.fetchClaude(directory: claudeFixture.path, services: [], cancel: claudeFixtureRun,
    credentialReader: { expiringClaudeCredential },
    transport: { _, _ in contactedClaudeUsage = true; return (Data(), nil) },
    resolveResetVersion: {
        claudeProbeClock = claudeProbeExpiry.addingTimeInterval(1)
        return "2.1.286"
    }, now: { claudeProbeClock })
expect("If the Claude credential expires during the CLI version probe, the usage request is not sent",
       expiredDuringProbe.status == 401 && expiredDuringProbe.expired
       && expiredDuringProbe.credentialStamp == expiringClaudeCredential.stamp
       && claudeProbeClock > claudeProbeExpiry && !contactedClaudeUsage)
let rejectedClaude = UsageService.fetchClaude(directory: claudeFixture.path, services: [], cancel: claudeFixtureRun,
    credentialReader: { fakeClaudeCredential }, transport: { url, _ in (Data(fakeClaudeCredential.token.utf8), fakeClaudeResponse(url, status: 401)) })
expect("A server-rejected Claude token returns only its fingerprint and no error text",
       rejectedClaude.expired && rejectedClaude.credentialStamp == fakeClaudeCredential.stamp
       && rejectedClaude.credentialStamp?.fingerprint != fakeClaudeCredential.token && rejectedClaude.error == nil)
var claudeReads = 0
let vanishedDuringRequest = UsageService.fetchClaude(
    directory: claudeFixture.path, services: [], cancel: claudeFixtureRun, credentialReader: {
        claudeReads += 1
        return claudeReads == 1 ? fakeClaudeCredential : nil
    }, transport: { url, _ in (Data(), fakeClaudeResponse(url, status: 401)) })
expect("An API 401 followed by a missing Claude credential reports a sign-out",
       vanishedDuringRequest.missingClaudeCredential && !vanishedDuringRequest.expired && claudeReads == 2
       && vanishedDuringRequest.claudeAccessLostAt != nil)
do {
    let clock = Date()
    let payload = try JSONSerialization.data(withJSONObject: [
        "five_hour": ["utilization": 25, "resets_at": clock.addingTimeInterval(3600).timeIntervalSince1970]])
    for scenario in ["anonymous", "same", "missing", "other-account", "other-org", "expired"] {
        let home = claudeFixture.appendingPathComponent(scenario)
        let folder = home.appendingPathComponent(".claude")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let directory = UsageWatcher.resolvedPath(folder.path)
        let file = home.appendingPathComponent(".claude.json")
        let user = UUID(), org = UUID()
        func writeAccount(_ account: UUID, _ organization: UUID) throws {
            try JSONSerialization.data(withJSONObject: ["oauthAccount": [
                "accountUuid": account.uuidString, "organizationUuid": organization.uuidString]]
            ).write(to: file)
            // Same size and timestamp, so a cached read would miss the switch.
            try FileManager.default.setAttributes([.modificationDate: clock], ofItemAtPath: file.path)
        }
        let anonymous = scenario == "anonymous", expired = scenario == "expired"
        if !anonymous { try writeAccount(user, org) }
        let path = home.appendingPathComponent("history")
        let history = UsageQuotaHistory(directory: path)
        let initial = UsageService.claudeAccount(directory: directory, home: home)
        let original = history.login(provider: .claude, directory: directory, account: initial, signedIn: true, now: clock)!
        var replacement = UsageService.Credential(token: UUID().uuidString, plan: "max", expiresAt: expired ? 1 : nil)
        var requests = [String](), reads = 0
        let fetch = UsageService.fetchClaude(directory: directory, services: [], cancel: claudeFixtureRun,
            credentialReader: {
                reads += 1
                if !anonymous && reads == 1 { return fakeClaudeCredential }
                if scenario == "missing" { try FileManager.default.removeItem(at: file) }
                if scenario == "other-account" { try writeAccount(UUID(), org) }
                if scenario == "other-org" { try writeAccount(user, UUID()) }
                return replacement
            }, transport: { url, _ in
                requests.append(URL(string: url)!.path)
                let reject = !anonymous && requests.count == 1
                return (payload, fakeClaudeResponse(url, status: reject ? 401 : 200))
            }, now: { clock })
        expect("Claude only requests usage (\(scenario))",
               requests == Array(repeating: "/api/oauth/usage", count: anonymous || expired ? 1 : 2))
        if !anonymous {
            expect("Claude retains the 401 boundary through retry or skip (\(scenario))",
                   fetch.claudeAccessLostAt == clock && fetch.claudeCredentialReplacedAfter401)
            _ = history.login(provider: .claude, directory: directory, account: nil, signedIn: false, now: clock)
        }
        var result = fetch
        if expired {
            expect("An expired replacement pauses capture until usage succeeds", fetch.expired && fetch.reading == nil
                   && history.login(provider: .claude, directory: directory, account: initial, signedIn: true,
                                    now: clock, allowResume: false) == nil)
            replacement.expiresAt = nil
            result = UsageService.fetchClaude(directory: directory, services: [], cancel: claudeFixtureRun,
                credentialReader: { replacement }, transport: { url, _ in (payload, fakeClaudeResponse(url, status: 200)) })
        }
        let current = UsageService.claudeAccount(directory: directory, home: home, forceRead: true)
        let login = history.login(provider: .claude, directory: directory, account: current, signedIn: true,
                                  now: Date(), allowResume: result.reading != nil)
        let different = scenario == "other-account" || scenario == "other-org"
        expect("Only a known different identity changes the Claude profile (\(scenario))",
               login != nil && (login?.profile != original.profile) == different
               && (current == nil) == (anonymous || scenario == "missing"))
        if let login, let reading = result.reading {
            let observations = UsageQuotaCapture.observations(reading, provider: .claude, profile: login.profile,
                timeZoneID: "UTC", source: .api, attribution: .live, now: Date())
            history.ingest(observations, now: Date())
        }
        let captured = history.snapshot().series
        expect("Successful Claude usage is captured immediately (\(scenario))",
               result.status == 200 && captured.count == 1 && captured.first?.profile == login?.profile)
    }
}
do {
    let full = CodexResetAccount(QuotaAccount(account: "workspace", subject: "person"))
    let partial = CodexResetAccount(QuotaAccount(account: "workspace", subject: nil))
    var response = UsageService.FetchResult(reading: api, status: 200, codexUsageAccountID: full.id)
    response.discardForeignCodexUsage(requestedFor: full, activeAccount: partial)
    response.discardForeignCodexUsage(requestedFor: partial, activeAccount: nil)
    expect("Incomplete local Codex metadata does not contradict a successful RPC", response.reading != nil)
    response.discardForeignCodexUsage(requestedFor: full, activeAccount: CodexResetAccount(
        QuotaAccount(account: "workspace", subject: "other")))
    expect("Positive evidence of a different Codex subject still rejects stale usage", response.reading == nil)
}
// A local rollout after a 401 must wait for usable usage belonging to the active profile.
do {
    let clock = Date()
    let account = QuotaAccount(account: "workspace", subject: "person")
    let limits = ["primary": ["usedPercent": 25, "windowDurationMins": 300]]
    func rpc(_ reply: [String: Any]) throws -> UsageService.FetchResult {
        let data = try JSONSerialization.data(withJSONObject: reply)
        return UsageService.fetchCodexRPC(readsResets: true, clock: { clock }) { _ in
            UsageProcess.Result(data: data, status: 0, timedOut: false)
        }
    }
    let rejected = try rpc(["error": ["message": "401 Unauthorized"]])
    let cases: [(String, [String: Any], String?, Bool)] = [
        ("empty", [:], account.account, false),
        ("unrecognized", ["primary": ["usedPercent": 25]], account.account, false),
        ("foreign", limits, "other-workspace", false),
        ("foreign-no-local-metadata", limits, "other-workspace", false),
        ("foreign-during-rewrite", limits, "other-workspace", false),
        ("same", limits, account.account, true),
        ("empty-id", limits, "", true),
        ("unknown", limits, nil, true)
    ]
    for (name, windows, id, shouldResume) in cases {
        let path = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("codex-401-" + name)
        let history = UsageQuotaHistory(directory: path)
        let first = history.login(provider: .codex, directory: path.path, account: account, signedIn: true, now: clock)!
        _ = history.login(provider: .codex, directory: path.path, account: nil, signedIn: !rejected.expired, now: clock)
        var payload: [String: Any] = ["rateLimits": windows]
        payload["accountId"] = id
        var response = try rpc(["result": payload])
        if name == "empty" || name == "unrecognized" {
            expect("Codex creates no reading for \(name) data", response.reading == nil && response.error != nil)
        }
        let local = name == "foreign-no-local-metadata" || name == "foreign-during-rewrite" ? nil : account
        let requested = name == "foreign-during-rewrite" ? CodexResetAccount(QuotaAccount(account: "other-workspace", subject: nil)) : nil
        let success = response.validateCodexUsage(requestedFor: requested, activeAccount: local.map(CodexResetAccount.init),
                                                 history: history, directory: path.path)
        let resumed = history.login(provider: .codex, directory: path.path, account: local, signedIn: true,
                                    now: clock, allowResume: success)
        expect("Only compatible Codex usage resumes the rejected profile (\(name))",
               rejected.expired && success == shouldResume && (response.reading != nil) == shouldResume
               && resumed?.profile == (shouldResume ? first.profile : nil))
        if let login = history.login(provider: .codex, directory: path.path, account: account,
                                     signedIn: true, now: clock, allowResume: false) {
            let series = QuotaSeries(provider: .codex, profile: login.profile, plan: "plus",
                meter: QuotaMeter(scope: .shared, durationSeconds: 18_000), timeZoneID: "UTC")
            history.ingest([QuotaObservation(series: series, date: clock, used: 25,
                reset: clock.addingTimeInterval(3600), source: .rollout)], now: clock)
        }
        expect("Codex persists local series only after valid recovery (\(name))",
               history.flush() && UsageQuotaHistory(directory: path).snapshot().series.count == (shouldResume ? 1 : 0))
    }
}
let failedClaudeAPI = UsageService.fetchClaude(
    directory: claudeFixture.path, services: [], cancel: claudeFixtureRun, credentialReader: { fakeClaudeCredential },
    transport: { url, _ in (Data(fakeClaudeCredential.token.utf8), fakeClaudeResponse(url, status: 503)) })
disconnectedClaude.error = failedClaudeAPI.error
expect("Claude stays visible after login when the API fails and displays a safe error",
       disconnectedClaude.available && disconnectedClaude.remaining(now) == nil && !failedClaudeAPI.missingClaudeCredential
       && disconnectedClaude.error?.contains(fakeClaudeCredential.token) == false)
try Data(#"{"claudeAiOauth":{"accessToken":"fixture-access-token"}}"#.utf8).write(to: claudeCredentialFile)
let recoveredClaudeAPI = UsageService.fetchClaude(
    directory: claudeFixture.path, services: [], cancel: claudeFixtureRun,
    transport: { url, _ in (Data(#"{"five_hour":{"utilization":25}}"#.utf8), fakeClaudeResponse(url, status: 200)) })
if let reading = recoveredClaudeAPI.reading {
    disconnectedClaude.acceptReading(reading, original: nil)
    disconnectedClaude.error = recoveredClaudeAPI.error
}
expect("A fresh reading restores the Claude quota after login", disconnectedClaude.available && disconnectedClaude.remaining(Date()) == 75
       && disconnectedClaude.error == nil)
disconnectedClaude.enabled = false
expect("Disabled or still undetected Claude and signed-out Codex stay hidden",
       !disconnectedClaude.available && !claude.available
       && !UsageState(provider: .codex, didDetectSession: true).available)
let codexAuthFixture = claudeFixture.appendingPathComponent("auth.json")
try Data(#"{"OPENAI_API_KEY":null,"tokens":{"access_token":" "}}"#.utf8).write(to: codexAuthFixture)
expect("Empty Codex credentials do not enable the provider", UsageService.codexCredentialFingerprint(home: claudeFixture.path) == nil)
for auth in [#"{"tokens":{"access_token":"fixture-codex-token"}}"#, #"{"OPENAI_API_KEY":"fixture-codex-token"}"#] {
    try Data(auth.utf8).write(to: codexAuthFixture)
    var codexOnly = UsageState(provider: .codex)
    let fingerprint = UsageService.codexCredentialFingerprint(home: claudeFixture.path)
    codexOnly.signedIn = fingerprint != nil
    expect("Codex alone remains available with a detected credential, stored in memory only as a fingerprint",
           [claude, codexOnly].filter(\.available).map(\.provider) == [.codex]
           && fingerprint == UsageCredentials.fingerprint("fixture-codex-token"))
}
claude.acceptReading(api, original: nil)
let merged = UsageService.mergingClaudeLocal(local, previous: api)
claude.acceptReading(merged, original: local)
let cache = UsageService.Cache(directories: [:], readings: ["claude": merged], cooldowns: [:], failures: [:],
                               observations: ["claude": claude.windowObservations])
let cacheURL = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("usage-cache.json")
func reopenClaudeCache(_ data: Data) throws -> UsageState {
    try data.write(to: cacheURL)
    let reopened = try JSONDecoder().decode(UsageService.Cache.self, from: Data(contentsOf: cacheURL))
    var state = UsageState(provider: .claude, signedIn: true)
    reopened.restoreReading(into: &state, now: now)
    return state
}
let cacheData = try JSONEncoder().encode(cache)
let relaunched = try reopenClaudeCache(cacheData)
guard let retainedOpus = relaunched.orderedWindows.last else { fatalError("Missing retained quota") }
expect("Relaunch preserves the retained quota's observation and suppresses the stale exhausted line",
       retainedOpus.used == 100 && UsagePace.shared.staleReadingDate(relaunched, retainedOpus, now: now) == opusObservedAt
       && UsagePace.shared.line(relaunched, retainedOpus, now: now) == nil)
expect("The shared status-line meter stays fresh alongside the retained quota",
       relaunched.orderedWindows.first.map { UsagePace.shared.staleReadingDate(relaunched, $0, now: now) == nil } == true)
var oldCache = cache
oldCache.observations = nil
let oldState = try reopenClaudeCache(JSONEncoder().encode(oldCache))
expect("Old cache with a one-minute-old API date keeps the four-hour-old 100% Opus quota stale",
       oldState.reading?.apiDate == now.addingTimeInterval(-60)
       && UsagePace.shared.staleReadingDate(oldState, retainedOpus, now: now) == .distantPast
       && UsagePace.shared.line(oldState, retainedOpus, now: now) == nil)

func corruptOpusDate(_ value: Any) throws -> Data {
    var json = UsageJSON.object(cacheData)!
    var observations = json["observations"] as! [String: [String: [String: Any]]]
    observations["claude"]?[retainedOpus.id]?["observedAt"] = value
    json["observations"] = observations
    return try JSONSerialization.data(withJSONObject: json)
}
let oldOpus = try reopenClaudeCache(corruptOpusDate(-1e30))
let futureOpus = try reopenClaudeCache(corruptOpusDate(now.addingTimeInterval(4 * hour).timeIntervalSinceReferenceDate))
let absurdFutureOpus = try reopenClaudeCache(corruptOpusDate(1e30))
let nanOpus = try? reopenClaudeCache(corruptOpusDate("NaN"))
expect("Absurd observedAt values are rejected or treated as unknown after reopening the cache",
       nanOpus == nil && [oldOpus, futureOpus, absurdFutureOpus].allSatisfy {
           UsagePace.shared.staleReadingDate($0, retainedOpus, now: now) == .distantPast
           && UsagePace.shared.line($0, retainedOpus, now: now) == nil
       })
expect("Age and countdown conversions reject NaN and overflowing seconds without trapping",
       [Double.nan, 1e30, -1e30, Double(Int.max), .infinity].allSatisfy {
           UsagePaceProjection.wholeSeconds($0) == nil && UsagePaceProjection.formatted($0) == "—"
       } && UsagePaceProjection.wholeSeconds(59.9) == 59)

appLanguageOverride = "es"
let importedInSpanish = codexReading("primary", reset: weeklyReset)
appLanguageOverride = "en"
guard let fallbackWindow = importedInSpanish.windows.first else { fatalError("Missing imported quota") }
expect("Quota parsing stores the same title key in both languages",
       fallbackWindow.title == primary.windows.first?.title && fallbackWindow.localizedTitle == "Weekly")
appLanguageOverride = "es"
expect("Quota presentation applies the current language to an existing reading",
       fallbackWindow.localizedTitle == "Semanal" && retainedOpus.localizedTitle == "Semanal · Opus")
appLanguageOverride = nil

let legacyURL = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("usage-history.json")
let recentDate = now.addingTimeInterval(-hour).timeIntervalSince1970
let oldDate = now.addingTimeInterval(-13 * hour).timeIntervalSince1970
let legacyRows = ["codex|primary": [[oldDate, 5], [recentDate, 10]], "codex|secondary": [[oldDate, 1]]]
try JSONEncoder().encode(legacyRows).write(to: legacyURL)
var legacy = UsageLegacyHistory(url: legacyURL, now: now)
var codex = UsageState(provider: .codex)
codex.acceptReading(primary, original: nil)
legacy.ingest(codex, now: now)
legacy.ingest(codex, now: now)
legacy.save(now: now, force: true)
let rollbackRows = try JSONDecoder().decode([String: [[Double]]].self, from: Data(contentsOf: legacyURL))
expect("Rollback history keeps recent rows and new readings in the original format, with a 12-hour expiry",
       rollbackRows == ["codex|primary": [[recentDate, 10], [now.timeIntervalSince1970, 20]]])

// Forecast copy is checked with a fixed calendar, an explicit language and the actual panel fonts.
do {
    let iso = ISO8601DateFormatter()
    func date(_ value: String) -> Date { iso.date(from: value)! }

    var lima = Calendar(identifier: .gregorian)
    lima.timeZone = TimeZone(identifier: "America/Lima")!
    let cut = date("2026-12-04T02:19:21Z")
    let weekly = QuotaMeter(scope: .shared, durationSeconds: Int(week))
    let short = QuotaMeter(scope: .shared, durationSeconds: 18_000)
    let claudeReset = date("2026-12-08T08:00:00Z")
    let codexReset = date("2026-12-10T14:34:18Z")
    let claude = UsageWindow(id: "weekly_all", title: "Weekly", used: 61, resetsAt: claudeReset, durationMinutes: 10_080)
    let codex = UsageWindow(id: "primary", title: "Weekly", used: 5, resetsAt: codexReset, durationMinutes: 10_080)

    func forecast(_ display: ForecastDisplay, readiness: ForecastReadiness = .provisional,
                  confidence: ForecastConfidence = .initial, expected: Double? = 100, days: Int = 0,
                  reset: Date = .distantFuture, nominal: Date? = nil, range: ClosedRange<Date>? = nil,
                  hitsAtReset: Bool = false) -> ForecastResult {
        let crossing = nominal.map { ForecastCrossing(date: $0, secondsBeforeReset: reset.timeIntervalSince($0)) }
        let timing = ForecastTiming(reset: reset, nominal: crossing,
                                    conservative: range.map { .init(date: $0.upperBound, secondsBeforeReset: reset.timeIntervalSince($0.upperBound)) },
                                    range: range, rangeSource: range.map { _ in confidence == .learned ? .historicalPaths : .scenarios },
                                    nominalHitsAtReset: hitsAtReset)
        return .init(expectedUsed: expected, readiness: readiness, hitWeeks: 0, effectiveWeeks: 0,
                     learningDays: days, confidence: confidence, display: display, timing: timing)
    }

    var widthFailures: [String] = []
    func line(_ result: ForecastResult?, _ window: UsageWindow, language: String, at now: Date = cut,
              meter: QuotaMeter? = nil, calendar: Calendar? = nil, clock24: Bool = true,
              pending: Bool = false) -> UsagePace.Line {
        let row = UsagePace.forecastLine(result, window: window, meter: meter ?? weekly, now: now,
                                         calendar: calendar ?? lima,
                                         locale: Locale(identifier: language == "es" ? "en_US" : "es_PE"),
                                         language: language, uses24HourClock: clock24, pending: pending)
        let detailWidth = (row.detail as NSString?)?.size(withAttributes: [.font: NSFont.systemFont(ofSize: 9.5)]).width ?? 0
        if row.measuredWidth > row.tone.textBudget || detailWidth > 316 { widthFailures.append(row.text) }
        return row
    }

    let claudeDates = date("2026-12-07T14:00:46Z")...date("2026-12-07T23:07:45Z")
    let claudeResult = forecast(.range, readiness: .quick, days: 7, reset: claudeReset,
                                nominal: claudeDates.lowerBound, range: claudeDates)
    let codexDate = date("2026-12-10T14:29:22Z")
    let codexResult = forecast(.nearReset, reset: codexReset, nominal: codexDate)
    var riskOnly = forecast(.riskWithoutTime, reset: claudeReset, nominal: claudeDates.lowerBound, range: claudeDates)
    riskOnly.timeHold = .scenarioAgreement
    var uncertain = riskOnly
    uncertain.display = .insufficient
    uncertain.timeHold = .unresolvedRisk
    let nearTexts = [
        ("es", true, "Podría agotarse jue 09:29 · ~5 min antes", "~1 h antes"),
        ("en", false, "May run out Thu 9:29 AM · ~5 min before reset", "~1 h before reset")
    ]
    for (language, clock24, five, one) in nearTexts {
        let codexRow = line(codexResult, codex, language: language, clock24: clock24)
        let oneHour = forecast(.nearReset, reset: codexReset, nominal: codexReset.addingTimeInterval(-hour))
        let hourRow = line(oneHour, codex, language: language, clock24: clock24)
        expect("Codex 95% left and a quiet five-minute crossing (\(language)): \(codexRow.text)",
               100 - codex.used == 95 && codexRow.tone == .quiet && codexRow.text.hasPrefix(five)
               && UsagePace.predictiveCrossing(codexResult, meter: weekly, reset: codexReset, now: cut) == nil)
        expect("Quiet one-hour crossing (\(language)): \(hourRow.text)", hourRow.tone == .quiet && hourRow.text.contains(one))
        expect("Near-reset elapsed crossing drops its time (\(language))",
               line(codexResult, codex, language: language, at: codexDate).tone == .quiet
               && line(codexResult, codex, language: language, at: codexDate, pending: true).text
                  == calendarText("Calculating…", "Calculando…", preferredLanguage: language))
        let atReset = forecast(.nearReset, reset: codexReset, hitsAtReset: true)
        let exact = calendarText("You'd hit the limit at reset", "Llegarías al límite al reiniciar", preferredLanguage: language)
        let belowOne = calendarText("You'd reach reset with <1% left", "Llegarías al reinicio con <1 %", preferredLanguage: language)
        expect("Only the exact-hit flag shows an arrival at reset (\(language))",
               line(atReset, codex, language: language).text.hasPrefix(exact)
               && !line(forecast(.nearReset, reset: codexReset), codex, language: language).text.hasPrefix(exact))
        for used in [99.5, 99.99] {
            let noHit = forecast(.remaining, expected: used, reset: codexReset)
            expect("A projected positive sub-percent balance retains its own copy at \(used)% (\(language))",
                   line(noHit, codex, language: language).text.hasPrefix(belowOne))
        }
    }

    for language in ["es", "en"] {
        let spanish = language == "es"
        let row = line(claudeResult, claude, language: language)
        expect("Claude 61% used with the Monday range (\(language)): \(row.text)",
               row.tone == .normal && claude.used == 61 && row.text.contains(spanish ? "lun 7 dic" : "Mon Dec 7")
               && row.text.contains("09:00") && row.text.contains("18:15") && row.text.contains("~9–18 h")
               && row.detail == (spanish ? "Aún aprendiendo · 7 de 14 días con datos" : "Still learning · 7 of 14 days with data")
               && row.spokenText.contains(spanish ? "Podrías agotar la cuota antes del reinicio" : "You may hit the limit before reset")
               && row.spokenText.contains(row.detail ?? "")
               && row.help?.contains(spanish ? "dos escenarios" : "two usage scenarios") == true
               && row.help?.contains("09:00") == true && row.help?.contains("18:07") == true
               && UsagePace.predictiveCrossing(claudeResult, meter: weekly, reset: claudeReset, now: cut) == nil)
        let twelve = line(claudeResult, claude, language: language, clock24: false)
        expect("12-hour clock and UI-language meridiem (\(language)): \(twelve.text)",
               twelve.text.contains("9:00") && twelve.text.contains("6:15")
               && twelve.accessibilityText?.filter { !$0.isWhitespace }.contains(spanish ? "p.m." : "PM") == true)
        let inside = line(claudeResult, claude, language: language, at: claudeDates.lowerBound.addingTimeInterval(60))
        expect("An open range keeps its future end in the row and spoken value (\(language)): \(inside.text)",
               inside.text.contains("18:15") && !inside.text.contains("09:00")
               && inside.spokenText.contains(spanish ? "de aquí a" : "run out by")
               && !inside.spokenText.contains("09:00") && inside.help?.contains("09:00") == true)
        let risk = line(riskOnly, claude, language: language)
        let noRisk = line(uncertain, claude, language: language)
        expect("Engine risk without a date stays distinct from insufficient evidence (\(language)): \(risk.text)",
               risk.tone == .normal && risk.text.contains(spanish ? "sin fecha" : "no date yet")
               && !risk.text.contains("09:00") && !risk.spokenText.contains("09:00")
               && risk.help?.contains(spanish ? "difieren" : "differ") == true
               && noRisk.tone == .quiet && noRisk.text == (spanish ? "Aún no hay datos suficientes" : "Not enough data yet")
               && UsagePace.predictiveCrossing(riskOnly, meter: weekly, reset: claudeReset, now: cut) == nil)
        expect("An expired range shows insufficient data (\(language))",
               line(claudeResult, claude, language: language, at: claudeDates.upperBound).text
               == (spanish ? "Aún no hay datos suficientes" : "Not enough data yet"))
        let days = claudeReset.addingTimeInterval(-72 * hour)...claudeReset.addingTimeInterval(-48 * hour)
        let long = forecast(.range, reset: claudeReset, nominal: days.lowerBound, range: days)
        let dayRow = line(long, claude, language: language, clock24: false)
        expect("Long range uses days, including a two-date width fallback (\(language)): \(dayRow.text)",
               dayRow.text.contains("2–3") && (dayRow.text.contains(spanish ? "días" : "days") || dayRow.text.contains("2–3d")))
        let belowHour = codexReset.addingTimeInterval(-3 * hour)...codexReset.addingTimeInterval(-59 * 60)
        let mixed = forecast(.range, reset: codexReset, nominal: belowHour.lowerBound, range: belowHour)
        expect("Mixed and equal margins remain legible (\(language))",
               line(mixed, codex, language: language).text.contains("59 min–3 h")
               && line(oneHourRange(), codex, language: language).text.contains("~1 h"))

        let midnight = date("2026-12-05T04:00:00Z")
        let shortReset = midnight.addingTimeInterval(4 * hour)
        let shortWindow = UsageWindow(id: "session", title: "Session", used: 60, resetsAt: shortReset, durationMinutes: 300)
        let crossings = midnight.addingTimeInterval(30 * 60)...midnight.addingTimeInterval(100 * 60)
        let session = forecast(.range, readiness: .quick, days: 2, reset: shortReset, nominal: crossings.lowerBound, range: crossings)
        let night = line(session, shortWindow, language: language, at: midnight, meter: short, clock24: false)
        expect("5-hour risk can cross midnight with both local dates (\(language)): \(night.text)",
               night.text.contains(spanish ? "vie" : "Fri") && night.text.contains(spanish ? "sáb" : "Sat")
               && night.text.contains("11:30") && night.text.contains("12:40"))

        let subMinute = codexReset.addingTimeInterval(23)
        let subNow = subMinute.addingTimeInterval(-31)
        let subDate = subMinute.addingTimeInterval(-18)
        var subWindow = codex
        subWindow.resetsAt = subMinute
        let close = forecast(.nearReset, reset: subMinute, nominal: subDate)
        let subRow = line(close, subWindow, language: language, at: subNow)
        let relative = spanish ? "en menos de 1 min" : "in less than 1 min"
        expect("No valid clock minute uses the same relative expression in the row, VoiceOver, and help (\(language))",
               subRow.text.contains(relative) && subRow.spokenText.contains(relative) && subRow.help?.contains(relative) == true)

        let beforeMinute = date("2026-12-04T02:19:15Z")
        let crossing = date("2026-12-04T02:19:25Z")
        for reset in [date("2026-12-04T02:20:00Z"), date("2026-12-04T02:20:01Z")] {
            subWindow.resetsAt = reset
            let result = forecast(.nearReset, reset: reset, nominal: crossing)
            let row = line(result, subWindow, language: language, at: beforeMinute)
            expect("A ten-second crossing uses relative copy even when the next minute can be printed (\(language), \(reset))",
                   row.text.contains(relative) && row.spokenText.contains(relative) && row.help?.hasPrefix(row.spokenText) == true)
        }

        var lowRisk = forecast(.remaining, expected: 80, reset: claudeReset, nominal: claudeDates.lowerBound)
        lowRisk.exhaustProbability = 0.01
        expect("A nominal crossing from a rare replay keeps the engine's projected balance (\(language))",
               line(lowRisk, claude, language: language).figure == "~20%")
        var blocked = forecast(.remaining, expected: shortWindow.used, reset: shortReset)
        blocked.capEvidence = .blocked
        let noDebit = line(blocked, shortWindow, language: language, at: midnight, meter: short)
        expect("A hard block through reset preserves the balance and explains the block (\(language))",
               noDebit.figure == "~40%" && noDebit.help == (spanish ? "Esta cuota está bloqueada hasta el reinicio"
                                                                     : "This quota is blocked until reset"))
        let waiting = line(UsageForecast.capLimited(.missing), shortWindow, language: language, meter: short)
        let closeCap = line(UsageForecast.capLimited(.nearLimit), shortWindow, language: language, meter: short)
        let limited = line(UsageForecast.capLimited(.blocked), shortWindow, language: language, meter: short)
        expect("Missing, near and blocked companion evidence have distinct copy (\(language))",
               waiting.text == (spanish ? "Faltan datos de la cuota semanal" : "Waiting for weekly quota data")
               && closeCap.text == (spanish ? "La cuota semanal está cerca del límite" : "Weekly quota is near its limit")
               && limited.text == (spanish ? "Limitado por la cuota semanal" : "Limited by the weekly quota"))
    }

    func oneHourRange() -> ForecastResult {
        let close = codexReset.addingTimeInterval(-61 * 60)...codexReset.addingTimeInterval(-60 * 60)
        return forecast(.range, reset: codexReset, nominal: close.lowerBound, range: close)
    }

    func coldStart(hours: Double, spike: Bool = false, high: Bool = false) -> (ForecastResult, UsageWindow, Date) {
        let begin = date("2026-11-23T14:00:00Z")
        let reset = begin.addingTimeInterval(week)
        let at = begin.addingTimeInterval(hours * hour)
        let series = QuotaSeries(provider: .codex, profile: .init(rawValue: "fixture"), plan: "pro",
                                 meter: weekly, timeZoneID: lima.timeZone.identifier)
        let cycle = QuotaCycle(reset: reset, segmentStart: begin)
        var rows: [QuotaBucket] = []
        var used = high ? 85.0 : 0
        for index in 0..<Int(hours.rounded(.up)) {
            let start = begin.addingTimeInterval(Double(index) * hour)
            let end = min(start.addingTimeInterval(hour), at)
            let seconds = end.timeIntervalSince(start)
            let debit = (high ? 5 : spike ? (index >= 9 ? 2.5 : 0) : 1) * seconds / hour
            used += debit
            let reading = QuotaObservation(series: series, date: end, used: used, reset: reset, source: .api,
                                           companion: spike || high ? .unknown : .absent)
            rows.append(.init(series: series, cycle: cycle, start: start, deltaHundredths: Int((debit * 100).rounded()),
                              coveredSeconds: seconds, quietSeconds: 0, flags: [], latest: .init(reading)))
        }
        let current = QuotaObservation(series: series, date: at, used: used, reset: reset, source: .api,
                                       companion: spike || high ? .unknown : .absent)
        let result = UsageForecast().forecast(snapshot: .init(buckets: rows), current: current, calendar: lima, now: at)
        return (result, UsageWindow(id: "primary", title: "Weekly", used: used, resetsAt: reset, durationMinutes: 10_080), at)
    }
    for (hours, spike, high) in [(1.0, false, false), (1.0 / 3, false, false), (11.0, true, false), (35.0 / 60, false, true)] {
        let (result, window, at) = coldStart(hours: hours, spike: spike, high: high)
        for language in ["es", "en"] {
            let row = line(result, window, language: language, at: at)
            let hasBalance = hours == 1 || spike
            let text = hasBalance
                ? calendarText("quick estimate", "estimación rápida", preferredLanguage: language)
                : calendarText("Not enough data yet", "Aún no hay datos suficientes", preferredLanguage: language)
            expect("Opening usage, isolated burst or warm-up at \(hours) h (\(language)): \(row.text)",
                   row.text.hasSuffix(text) && !row.warn && (row.figure != nil) == hasBalance
                   && UsagePace.predictiveCrossing(result, meter: weekly, reset: window.resetsAt!, now: at) == nil)
        }
    }

    // Same rapid 5-hour evidence, with and without crossing midnight in the current cycle.
    for start in [date("2026-11-23T14:00:00Z"), date("2026-11-24T04:00:00Z")] {
        let series = QuotaSeries(provider: .claude, profile: .init(rawValue: "short-fixture"), plan: "max",
                                 meter: short, timeZoneID: lima.timeZone.identifier)
        let reset = start.addingTimeInterval(5 * hour)
        let at = start.addingTimeInterval(2 * hour)
        let cycle = QuotaCycle(reset: reset, segmentStart: start)
        var rows: [QuotaBucket] = []
        for index in 0..<4 {
            let bucketStart = start.addingTimeInterval(Double(index) * 1800)
            let observation = QuotaObservation(series: series, date: bucketStart.addingTimeInterval(1799),
                                               used: 27.5 + 17.5 * Double(index), reset: reset, source: .api,
                                               companion: .absent, bindingWeekly: .absent)
            rows.append(.init(series: series, cycle: cycle, start: bucketStart, deltaHundredths: 1750,
                              coveredSeconds: 1800, quietSeconds: 0, flags: [], latest: .init(observation)))
        }
        let current = QuotaObservation(series: series, date: at, used: 80, reset: reset, source: .api,
                                       companion: .absent, bindingWeekly: .absent)
        let window = UsageWindow(id: "session", title: "Session", used: 80, resetsAt: reset, durationMinutes: 300)
        let result = UsageForecast().forecast(snapshot: .init(buckets: rows), current: current, calendar: lima, now: at)
        for language in ["es", "en"] {
            let row = line(result, window, language: language, at: at, meter: short)
            expect("Five-hour engine risk reaches the card with a time and margin (\(language)): \(row.text)",
                   result.display == .range && row.tone == .normal && row.text.contains("~") && row.text.contains(":"))
        }
    }

    var dst = lima
    dst.timeZone = TimeZone(identifier: "America/New_York")!
    let fallback = date("2026-11-01T05:50:00Z")...date("2026-11-01T06:10:00Z")
    let dstReset = date("2026-11-01T08:00:00Z")
    let dstWindow = UsageWindow(id: "session", title: "Session", used: 65, resetsAt: dstReset, durationMinutes: 300)
    let dstResult = forecast(.range, reset: dstReset, nominal: fallback.lowerBound, range: fallback)
    for language in ["es", "en"] {
        let dstRow = line(dstResult, dstWindow, language: language, at: date("2026-11-01T04:20:00Z"),
                          meter: short, calendar: dst)
        expect("Repeated wall time keeps offsets and uses absolute margins (\(language)): \(dstRow.text)",
               dstRow.text.contains("-04:00") && dstRow.text.contains("-05:00") && dstRow.text.contains("~2 h")
               && dstRow.accessibilityText?.contains("-05:00") == true)
        let inside = line(dstResult, dstWindow, language: language, at: date("2026-11-01T05:55:00Z"),
                          meter: short, calendar: dst)
        let relative = language == "es" ? "en los próximos 15 min" : "in the next 15 min"
        expect("An active range across the repeated hour uses the absolute time left (\(language)): \(inside.text)",
               inside.text.contains(relative) && inside.spokenText.contains(relative)
               && inside.help?.contains(relative) == true && inside.help?.contains("-05:00") == true)
    }

    let soonReset = cut.addingTimeInterval(115 * 60)
    let soonETA = cut.addingTimeInterval(50 * 60)
    let soonRange = cut.addingTimeInterval(40 * 60)...cut.addingTimeInterval(60 * 60)
    var learnedRange = forecast(.range, readiness: .likely, confidence: .learned, reset: soonReset,
                                nominal: soonETA, range: soonRange)
    learnedRange.eta = soonETA
    learnedRange.etaRange = soonRange
    let legacyEligible = learnedRange.readiness == .likely && cut < soonETA && soonETA < soonReset
        && soonETA.timeIntervalSince(cut) <= hour
    expect("The learned weekly range with 55 minutes after its late end stays eligible in v1 and v2",
           legacyEligible && UsagePace.predictiveCrossing(learnedRange, meter: weekly, reset: soonReset, now: cut) == soonETA)
    learnedRange.confidence = .initial
    expect("The same range with initial confidence cannot send a predictive alert",
           UsagePace.predictiveCrossing(learnedRange, meter: weekly, reset: soonReset, now: cut) == nil)

    let lower = cut.addingTimeInterval(3599)
    let alertRange = lower...lower.addingTimeInterval(5 * hour)
    for display in [ForecastDisplay.range, .point, .nearReset, .riskWithoutTime] {
        var alert = forecast(display, readiness: .likely, confidence: .learned, reset: claudeReset,
                             nominal: cut.addingTimeInterval(5 * hour), range: alertRange)
        alert.eta = lower
        alert.etaRange = alertRange
        expect("The independent learned ETA drives alerts (\(display))",
               (UsagePace.predictiveCrossing(alert, meter: weekly, reset: claudeReset, now: cut) == lower) == (display != .nearReset))
        alert.eta = cut.addingTimeInterval(3601)
        expect("No predicted alert over one hour away (\(display))",
               UsagePace.predictiveCrossing(alert, meter: weekly, reset: claudeReset, now: cut) == nil)
        alert.eta = lower
        alert.etaRange = nil
        expect("A visual forecast alone supplies no alert evidence (\(display))",
               UsagePace.predictiveCrossing(alert, meter: weekly, reset: claudeReset, now: cut) == nil)
    }

    let before = UsagePace.CachedForecast(result: claudeResult, calculatedAt: cut)
    let inside = UsagePace.CachedForecast(result: claudeResult, calculatedAt: claudeDates.lowerBound)
    let after = UsagePace.CachedForecast(result: claudeResult, calculatedAt: claudeDates.upperBound)
    expect("The refresh scheduler revisits both range boundaries once",
           before.nextPresentationChange == claudeDates.lowerBound && inside.nextPresentationChange == claudeDates.upperBound
           && after.nextPresentationChange == nil)
    let nearBoundary = UsagePace.CachedForecast(result: codexResult, calculatedAt: cut)
    expect("The refresh scheduler revisits the near-reset crossing", nearBoundary.nextPresentationChange == codexDate)

    func render(_ line: UsagePace.Line, to output: URL? = nil) throws -> CGFloat {
        try MainActor.assumeIsolated {
            let content = UsageForecastRow(line: line, secondary: Color(red: 0.38, green: 0.40, blue: 0.44),
                                           tertiary: Color(red: 0.42, green: 0.44, blue: 0.48), iconColor: .orange)
                .frame(width: 320, alignment: .leading)
                .padding(.horizontal, 30)
                .padding(.vertical, 8)
                .background(Color.white)
                .environment(\.colorScheme, .light)
            let renderer = ImageRenderer(content: content)
            renderer.scale = 2
            guard let image = renderer.cgImage else { throw CocoaError(.fileWriteUnknown) }
            if let output {
                guard let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                try data.write(to: output)
            }
            return CGFloat(image.height) / renderer.scale
        }
    }
    let plain = UsagePace.Line(text: "One line")
    let twoDates = date("2026-12-05T16:45:00Z")...date("2026-12-07T00:30:00Z")
    let long = forecast(.range, reset: claudeReset, nominal: twoDates.lowerBound, range: twoDates)
    let singleRowHeight = try render(plain)
    for language in ["es", "en"] {
        let offscreen = line(long, claude, language: language, clock24: false)
        let offscreenHeight = try render(offscreen)
        let conditional = offscreen.text.hasPrefix("≈") || offscreen.text.hasPrefix(language == "es" ? "Podría" : "May")
        expect("The two-date initial 12-hour estimate fits one SwiftUI row and stays conditional (\(language)): \(offscreen.text)",
               offscreenHeight == singleRowHeight && offscreen.measuredWidth <= offscreen.tone.textBudget && conditional
               && offscreen.text.contains("11:45") && offscreen.text.contains("7:30")
               && offscreen.spokenText.contains(language == "es" ? "estimación inicial" : "early estimate"))
    }

    if let output = ProcessInfo.processInfo.environment["CALA_FORECAST_SHOTS"] {
        for (name, result) in [("riskwithouttime", riskOnly), ("insufficient", uncertain)] {
            let row = line(result, claude, language: "es")
            let destination = URL(fileURLWithPath: output).appendingPathComponent("shot-\(name).png")
            let height = try render(row, to: destination)
            let baseline = try render(.init(text: "Una línea", tone: row.tone))
            expect("SwiftUI \(name) fits one forecast row", height == baseline && row.measuredWidth <= row.tone.textBudget)
        }
    }

    // Optional local replay. The ordinary check uses the result fixtures above. The replay reads
    // the frozen diagnostic cache and opens a temporary copy of its maintenance-capable history.
    if let path = ProcessInfo.processInfo.environment["CALA_FORECAST_DIAGNOSTICS"] {
        struct Cache: Decodable { let readings: [String: UsageReading] }
        struct Manifest: Decodable {
            struct Track: Decodable {
                struct Cursor: Decodable { let previous: QuotaObservation? }
                let tail: [QuotaObservation]
                let cursor: Cursor
                let apiAnchor: QuotaObservation?
                var readings: [QuotaObservation] { tail + [cursor.previous, apiAnchor].compactMap { $0 } }
            }
            let tracks: [Track]
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        let history = directory.appendingPathComponent("usage-forecast-v1")
        let copy = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("forecast-replay")
        try FileManager.default.copyItem(at: history, to: copy)
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: copy.appendingPathComponent("manifest.json")))
        let cache = try JSONDecoder().decode(Cache.self, from: Data(contentsOf: directory.appendingPathComponent("usage-cache.json")))
        let store = UsageQuotaHistory(directory: copy, clock: { cut }, report: { _ in })
        let snapshot = store.snapshot()
        for (provider, id, expected) in [(UsageProvider.claude, claude.id, claudeResult), (.codex, codex.id, codexResult)] {
            guard let reading = cache.readings[provider.rawValue],
                  let window = reading.windows.first(where: { $0.id == id }),
                  let current = manifest.tracks.flatMap(\.readings).filter({
                      $0.series.provider == provider && $0.series.meter == weekly && $0.series.plan == reading.plan
                          && $0.source == .api && $0.attribution == .live && $0.used == window.used
                          && $0.reset == UsageWindowObservation.cycleReset(window.resetsAt) && $0.date <= cut
                  }).max(by: { $0.date < $1.date }) else { fatalError("Missing weekly recorded API reading for \(provider)") }
            let actual = UsageForecast().forecast(snapshot: snapshot, current: current, calendar: lima, now: cut)
            let expectedMargin = expected.timing!.nominal!.secondsBeforeReset
            let actualMargin = actual.timing?.nominal?.secondsBeforeReset ?? .infinity
            let expectedLate = expected.timing?.range?.upperBound
            let actualLate = actual.timing?.range?.upperBound
            let matchesEnd = expectedLate.map { end in actualLate.map { abs($0.timeIntervalSince(end)) < 2 } ?? false } ?? (actualLate == nil)
            let es = line(actual, window, language: "es")
            let en = line(actual, window, language: "en", clock24: false)
            expect("Frozen \(provider) replay matches both margins and the Spanish/English copy: \(es.text) | \(en.text)",
                   actual.confidence == .initial && actual.display == expected.display && actual.pathCount == 0
                   && abs(expectedMargin - actualMargin) < 2 && matchesEnd
                   && es.text == line(expected, window, language: "es").text
                   && en.text == line(expected, window, language: "en", clock24: false).text
                   && UsagePace.predictiveCrossing(actual, meter: weekly, reset: current.reset, now: cut) == nil)
            if let output = ProcessInfo.processInfo.environment["CALA_FORECAST_SHOTS"] {
                let png = URL(fileURLWithPath: output).appendingPathComponent("shot-\(provider.rawValue).png")
                let height = try render(es, to: png)
                let singleHeight = try render(.init(text: "Una línea", tone: es.tone))
                expect("SwiftUI \(provider) PNG contains the existing number of forecast rows and fits the card",
                       es.measuredWidth <= es.tone.textBudget && (es.detail == nil ? height == singleHeight : height < 2 * singleHeight))
            }
        }
    }
    expect("AppKit forecast and detail widths fit the existing budgets: \(widthFailures)", widthFailures.isEmpty)
}

// Claude's login identity: a stale nested .claude.json without oauthAccount must not hide ~/.claude.json.
do {
    let fm = FileManager.default
    let home = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("claude-home")
    let nested = home.appendingPathComponent(".claude")
    try fm.createDirectory(at: nested, withIntermediateDirectories: true)
    let user = UUID(), org = UUID(), other = UUID()
    try Data(#"{"numStartups":3}"#.utf8).write(to: nested.appendingPathComponent(".claude.json"))
    // The real file keeps every project's history and grows past the old 1 MiB cap.
    let padding = String(repeating: "x", count: 2 * 1_048_576)
    let top = ["oauthAccount": ["accountUuid": user.uuidString, "organizationUuid": org.uuidString], "projects": ["p": padding]] as [String: Any]
    try JSONSerialization.data(withJSONObject: top).write(to: home.appendingPathComponent(".claude.json"))
    let standard = UsageWatcher.resolvedPath(nested.path)
    let account = UsageService.claudeAccount(directory: standard, home: home)
    expect("A nested .claude.json without oauthAccount takes the identity from a large ~/.claude.json",
           account?.account == user.uuidString && account?.subject == org.uuidString)
    let nestedFile = nested.appendingPathComponent(".claude.json"), topFile = home.appendingPathComponent(".claude.json")
    func touch(_ file: URL, _ offset: TimeInterval) throws {
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_800_000_000 + offset)], ofItemAtPath: file.path)
    }
    try Data(#"{"oauthAccount":{"accountUuid":"\#(other.uuidString)"}}"#.utf8).write(to: nestedFile)
    try touch(nestedFile, 60)
    try touch(topFile, 0)
    expect("Of two files naming an account, the more recently modified wins",
           UsageService.claudeAccount(directory: standard, home: home)?.account == other.uuidString)
    try touch(topFile, 120)
    expect("A newer ~/.claude.json wins over an older nested account",
           UsageService.claudeAccount(directory: standard, home: home)?.account == user.uuidString)
    // Same size and modification date: the cached account is reused without parsing the file again.
    let size = (try fm.attributesOfItem(atPath: nestedFile.path)[.size] as? Int) ?? 0
    try Data(#"{"oauthAccount":{"accountUuid":"\#(user.uuidString)"}}"#.utf8).write(to: nestedFile)
    try touch(nestedFile, 600)
    try touch(topFile, 0)
    let resized = (try fm.attributesOfItem(atPath: nestedFile.path)[.size] as? Int) ?? 0
    expect("A changed file is read again", size == resized
           && UsageService.claudeAccount(directory: standard, home: home)?.account == user.uuidString)
    let cachedHandle = try FileHandle(forWritingTo: nestedFile)
    try cachedHandle.write(contentsOf: Data(#"{"oauthAccount":{"accountUuid":"\#(other.uuidString)"}}"#.utf8))
    try cachedHandle.close()
    try touch(nestedFile, 600)
    expect("An unchanged size and date reuse the cached account",
           UsageService.claudeAccount(directory: standard, home: home)?.account == user.uuidString)
    let custom = home.appendingPathComponent("custom")
    try fm.createDirectory(at: custom, withIntermediateDirectories: true)
    expect("A custom configuration directory never borrows ~/.claude.json",
           UsageService.claudeAccount(directory: UsageWatcher.resolvedPath(custom.path), home: home) == nil)
}

// Fractional resets wobble across a second between API readings; that is the same window and the same login.
do {
    let base = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 / 3600).rounded(.down) * 3600 + 3 * day)
    let wobbleSeries = QuotaSeries(provider: .claude, profile: QuotaProfileID(rawValue: "wobble"), plan: "max",
                                   meter: QuotaMeter(scope: .shared, durationSeconds: Int(week)), timeZoneID: "UTC")
    func api(_ minutes: Double, _ used: Double, reset: Date) -> QuotaObservation {
        QuotaObservation(series: wobbleSeries, date: base.addingTimeInterval(-2 * day + minutes * 60), used: used, reset: reset, source: .api)
    }
    let late = base.addingTimeInterval(0.2), early = base.addingTimeInterval(-0.181)
    let anchors = [late, early].compactMap { api(0, 5, reset: $0).normalized(now: base)?.reset }
    expect("Fractional resets on either side of a second share one anchor", anchors == [base, base])
    expect("A reset 1 s earlier at the same use does not rotate an unidentified login",
           !UsageQuotaCapture.contradicts(previous: [api(0, 5, reset: base)], with: [api(15, 5, reset: base.addingTimeInterval(-1))])
           && !UsageQuotaCapture.contradicts(previous: [api(15, 5, reset: base.addingTimeInterval(-1))], with: [api(30, 6, reset: base)]))
    expect("An earlier cycle or a lower counter still means another account",
           UsageQuotaCapture.contradicts(previous: [api(0, 5, reset: base)], with: [api(15, 5, reset: base.addingTimeInterval(-day))])
           && UsageQuotaCapture.contradicts(previous: [api(0, 20, reset: base)], with: [api(15, 5, reset: base.addingTimeInterval(-1))]))

    let shown = ForecastResult(expectedUsed: 30, exhaustProbability: nil, eta: nil, etaRange: nil, readiness: .quick,
                               hitWeeks: 0, effectiveWeeks: 0, learningDays: 1, confidence: .initial, display: .remaining)
    var wobble = UsagePace.Entry.advanced(nil, with: api(0, 5, reset: base))
    wobble.cache(.init(result: shown, calculatedAt: base), for: wobble.key)
    var kept = true
    for step in 1...8 {
        wobble = UsagePace.Entry.advanced(wobble, with: api(Double(step) * 15, 5 + Double(step) / 4,
                                                            reset: base.addingTimeInterval(step % 2 == 0 ? 0 : -1)))
        kept = kept && wobble.displayed(at: now)?.result == shown && wobble.key.cycle.reset == base
    }
    expect("Readings alternating 03:00:00 and 02:59:59 keep the previous result on the card", kept)
}

// The coordinator: per-provider discontinuities, an immediate first computation and the pending line.
do {
    let saved = appLanguageOverride
    appLanguageOverride = "en"
    defer { appLanguageOverride = saved }
    let pace = UsagePace.shared
    let clock = Date()
    let zone = TimeZone.current.identifier
    let resetAt = Date(timeIntervalSince1970: (clock.timeIntervalSince1970 + 3 * day).rounded(.down) + 0.819)
    func reading(_ used: Double, reset: Date, at date: Date) -> UsageReading {
        UsageJSON.codex(["primary": ["used_percent": used, "window_minutes": 10080, "resets_at": reset.timeIntervalSince1970],
                         "plan_type": "pro"], at: date, format: "local")
    }
    func observations(_ value: UsageReading, provider: UsageProvider = .codex) -> [QuotaObservation] {
        UsageQuotaCapture.observations(value, provider: provider, profile: QuotaProfileID(rawValue: "coordinator"),
                                       timeZoneID: zone, source: .api, attribution: .live, now: clock)
    }
    var state = UsageState(provider: .codex, signedIn: true)
    let first = reading(10, reset: resetAt, at: clock.addingTimeInterval(-360))
    state.acceptReading(first, original: nil)
    let firstObservations = observations(first)
    pace.apply(.observations(firstObservations))
    let meter = QuotaMeter(scope: .shared, durationSeconds: Int(week))
    guard let window = state.orderedWindows.first, let firstEntry = pace.entry(.codex, meter) else { fatalError("Missing Codex entry") }
    expect("An entry without scheduled work does not say calculating",
           pace.line(state, window, now: clock)?.text == "Not enough data yet" && !pace.throttled(.codex, meter))
    let shown = ForecastResult(expectedUsed: 30, exhaustProbability: nil, eta: nil, etaRange: nil, readiness: .quick,
                               hitWeeks: 0, effectiveWeeks: 0, learningDays: 1, confidence: .initial, display: .remaining)
    pace.record(.init(result: shown, calculatedAt: clock), for: firstEntry.key, started: ProcessInfo.processInfo.systemUptime)
    expect("The computed result is shown", pace.line(state, window, now: clock)?.text == "~70% left at reset · quick estimate")
    let nearlyFull = ForecastResult(expectedUsed: 99, exhaustProbability: nil, eta: nil, etaRange: nil, readiness: .normal,
                                    hitWeeks: 0, effectiveWeeks: 0, learningDays: 14, confidence: .learned, display: .remaining)
    pace.record(.init(result: nearlyFull, calculatedAt: clock), for: firstEntry.key, started: ProcessInfo.processInfo.systemUptime)
    expect("A learned forecast with 1% left shows the small balance",
           pace.line(state, window, now: clock)?.text == "~1% left at reset · based on your usual use")
    for (expected, text) in [(90.0, "~10% left at reset · based on your usual use"), (85.0, "~15% left at reset · based on your usual use")] {
        let boundary = ForecastResult(expectedUsed: expected, exhaustProbability: nil, eta: nil, etaRange: nil, readiness: .normal,
                                      hitWeeks: 0, effectiveWeeks: 0, learningDays: 14, confidence: .learned, display: .remaining)
        pace.record(.init(result: boundary, calculatedAt: clock), for: firstEntry.key, started: ProcessInfo.processInfo.systemUptime)
        expect("A learned forecast retains the balance (expected \(Int(expected))% used)",
               pace.line(state, window, now: clock)?.text == text)
    }
    pace.record(.init(result: shown, calculatedAt: clock), for: firstEntry.key, started: ProcessInfo.processInfo.systemUptime)

    let wobbledReset = resetAt.addingTimeInterval(-0.638)
    let wobbled = reading(11, reset: wobbledReset, at: clock.addingTimeInterval(-270))
    state.acceptReading(wobbled, original: nil)
    pace.apply(.observations(observations(wobbled)))
    expect("A reading whose reset wobbles by a second keeps the result visible while it recomputes",
           state.orderedWindows.first.flatMap { pace.line(state, $0, now: clock)?.text } == "~70% left at reset · quick estimate"
           && !pace.throttled(.codex, meter))

    if let currentKey = pace.entry(.codex, meter)?.key {
        let starts = clock.addingTimeInterval(60)
        let ends = clock.addingTimeInterval(120)
        let temporal = ForecastResult(expectedUsed: 100, readiness: .quick, hitWeeks: 0, effectiveWeeks: 0,
                                      confidence: .initial, display: .range,
                                      timing: .init(reset: currentKey.observation.reset, nominal: nil, conservative: nil,
                                                    range: starts...ends, rangeSource: .scenarios))
        let currentWindow = state.orderedWindows[0]
        pace.record(.init(result: temporal, calculatedAt: clock), for: currentKey, started: ProcessInfo.processInfo.systemUptime)
        expect("A fresh unchanged reading keeps the end after a range starts",
               pace.line(state, currentWindow, now: starts)?.spokenText.contains("May run out by") == true)
        expect("An expired range without work drops its time, and a stale reading uses age",
               pace.line(state, currentWindow, now: ends)?.text == "Not enough data yet"
               && pace.line(state, currentWindow, now: clock.addingTimeInterval(1800)) == nil)
        var minuteReadings = state
        let expected = pace.line(state, currentWindow, now: clock)?.text
        for offset in [-210.0, -150, -90, -30] {
            let sample = reading(11, reset: wobbledReset, at: clock.addingTimeInterval(offset))
            minuteReadings.acceptReading(sample, original: nil)
            pace.apply(.observations(observations(sample)))
            expect("Weekly minute reading at \(offset) s keeps a future range and bypasses the five-minute throttle",
                   expected != nil && pace.line(minuteReadings, minuteReadings.orderedWindows[0], now: clock)?.text == expected
                   && pace.entry(.codex, meter)?.current.date == sample.date
                   && !pace.throttled(.codex, meter) && pace.entry(.codex, meter)?.cached == nil)
        }
        // Another reading arrives while a refresh for the previous one is in flight.
        guard let running = pace.entry(.codex, meter) else { fatalError("Missing weekly refresh") }
        let newest = reading(11, reset: wobbledReset, at: clock.addingTimeInterval(-25))
        minuteReadings.acceptReading(newest, original: nil)
        pace.apply(.observations(observations(newest)))
        pace.record(.init(result: temporal, calculatedAt: clock), for: running.key, started: ProcessInfo.processInfo.systemUptime)
        let newestWindow = minuteReadings.orderedWindows[0]
        expect("Completing superseded work queues the latest reading immediately and retains the valid range for display only",
               pace.entry(.codex, meter)?.current.date == newest.date && pace.entry(.codex, meter)?.cached == nil
               && !pace.throttled(.codex, meter) && pace.line(minuteReadings, newestWindow, now: clock)?.text == expected)
        expect("The carried range disappears at its start even when its end is still ahead",
               pace.line(minuteReadings, newestWindow, now: starts)?.text == "Not enough data yet")
        var updated = state
        let newer = reading(12, reset: wobbledReset, at: clock.addingTimeInterval(-20))
        updated.acceptReading(newer, original: nil)
        pace.apply(.observations(observations(newer)))
        expect("A changed balance invalidates the previous reading's time",
               pace.line(updated, updated.orderedWindows[0], now: clock)?.text == "Not enough data yet")
        if let updatedKey = pace.entry(.codex, meter)?.key {
            pace.record(.init(result: shown, calculatedAt: clock), for: updatedKey, started: ProcessInfo.processInfo.systemUptime)
        }
    }

    let claudeSeries = QuotaSeries(provider: .claude, profile: QuotaProfileID(rawValue: "coordinator"), plan: "max",
                                   meter: meter, timeZoneID: zone)
    pace.apply(.observations([QuotaObservation(series: claudeSeries, date: clock.addingTimeInterval(-30), used: 40,
                                               reset: QuotaObservation.resetAnchor(resetAt), source: .api)]))
    pace.apply(.discontinuity(.claude))
    expect("A Claude discontinuity clears only Claude's entry",
           pace.entry(.claude, meter) == nil && pace.entry(.codex, meter)?.displayed(at: clock)?.result == shown)

    let nextReset = clock.addingTimeInterval(week - hour)
    let fresh = reading(0, reset: nextReset, at: clock.addingTimeInterval(-10))
    pace.apply(.observations(observations(fresh)))
    expect("A new cycle computes at once instead of waiting for the throttle",
           !pace.throttled(.codex, meter) && pace.entry(.codex, meter)?.displayed(at: clock) == nil)
    // A computation that started before a discontinuity and finished after it must not throttle the new login.
    guard let stale = pace.entry(.codex, meter) else { fatalError("Missing Codex entry") }
    pace.apply(.discontinuity(.codex))
    let relogin = reading(1, reset: nextReset.addingTimeInterval(-2 * hour), at: clock.addingTimeInterval(-5))
    pace.apply(.observations(UsageQuotaCapture.observations(relogin, provider: .codex, profile: QuotaProfileID(rawValue: "relogin"),
                                                            timeZoneID: zone, source: .api, attribution: .live, now: clock)))
    pace.record(.init(result: shown, calculatedAt: clock), for: stale.key, started: ProcessInfo.processInfo.systemUptime)
    expect("A late result for a replaced entry neither throttles nor shows on the new one",
           !pace.throttled(.codex, meter) && pace.entry(.codex, meter)?.displayed(at: clock) == nil)

    pace.apply(.discontinuity(nil))
    expect("A global discontinuity clears every provider", pace.entry(.codex, meter) == nil)

    let previousZone = zone == "UTC" ? "America/Lima" : "UTC"
    var traveling = UsageState(provider: .codex, signedIn: true)
    traveling.acceptReading(first, original: nil)
    let oldZone = UsageQuotaCapture.observations(first, provider: .codex, profile: .init(rawValue: "coordinator"),
                                                 timeZoneID: previousZone, source: .api, attribution: .live, now: clock)
    pace.apply(.observations(oldZone))
    if let key = pace.entry(.codex, meter)?.key {
        pace.record(.init(result: shown, calculatedAt: clock), for: key, started: ProcessInfo.processInfo.systemUptime)
    }
    expect("A zone change invalidates the prior forecast before a new reading",
           pace.line(traveling, window, now: clock)?.text == "Waiting for data in the new time zone")
    traveling.acceptReading(wobbled, original: nil)
    pace.apply(.observations(observations(wobbled)))
    expect("A compatible new-zone reading cannot carry over the old-zone result",
           pace.entry(.codex, meter)?.displayed(at: clock) == nil)
    pace.apply(.discontinuity(nil))

    // A meter the forecast never plans (here a 24-hour window) has no pending computation to announce.
    let daily = UsageJSON.codex(["primary": ["used_percent": 10, "window_minutes": 1440,
                                             "resets_at": clock.addingTimeInterval(day / 2).timeIntervalSince1970],
                                 "plan_type": "pro"], at: clock.addingTimeInterval(-60), format: "local")
    var dailyState = UsageState(provider: .codex, signedIn: true)
    dailyState.acceptReading(daily, original: nil)
    pace.apply(.observations(observations(daily)))
    let dailyMeter = QuotaMeter(scope: .shared, durationSeconds: 86_400)
    expect("A 24-hour meter says no estimate instead of calculating forever",
           pace.entry(.codex, dailyMeter) != nil && !UsagePace.plans(dailyMeter)
           && dailyState.orderedWindows.first.flatMap { pace.line(dailyState, $0, now: clock)?.text } == "Not enough data yet")
    pace.apply(.discontinuity(nil))

    let originalReset = QuotaObservation.resetAnchor(clock.addingTimeInterval(30 * 60))
    let movedReset = originalReset.addingTimeInterval(9 * 60)
    let crossing = originalReset.addingTimeInterval(-5 * 60)
    let original = reading(5, reset: originalReset, at: clock.addingTimeInterval(-120))
    var nearResetState = UsageState(provider: .codex, signedIn: true)
    nearResetState.acceptReading(original, original: nil)
    pace.apply(.observations(observations(original)))
    guard let originalEntry = pace.entry(.codex, meter) else { fatalError("Missing near-reset entry") }
    let nearReset = ForecastResult(expectedUsed: 100, readiness: .provisional, hitWeeks: 0, effectiveWeeks: 0,
                                   confidence: .initial, display: .nearReset,
                                   timing: .init(reset: originalReset, nominal: .init(date: crossing, secondsBeforeReset: 5 * 60),
                                                 conservative: nil, range: nil, rangeSource: nil))
    pace.record(.init(result: nearReset, calculatedAt: clock), for: originalEntry.key, started: ProcessInfo.processInfo.systemUptime)
    let originalLine = pace.line(nearResetState, nearResetState.orderedWindows[0], now: clock)
    let moved = reading(5, reset: movedReset, at: clock.addingTimeInterval(-60))
    nearResetState.acceptReading(moved, original: nil)
    pace.apply(.observations(observations(moved)))
    guard let movedEntry = pace.entry(.codex, meter) else { fatalError("Missing entry after the reset moved") }
    expect("A nine-minute reset shift within the same cycle withdraws the previous five-minute margin",
           originalLine?.text.contains("~5 min before reset") == true && movedEntry.key.cycle == originalEntry.key.cycle
           && pace.line(nearResetState, nearResetState.orderedWindows[0], now: clock)?.text == "Not enough data yet"
           && !pace.throttled(.codex, meter))

    let exactReset = ForecastResult(expectedUsed: 100, readiness: .provisional, hitWeeks: 0, effectiveWeeks: 0,
                                    confidence: .initial, display: .nearReset,
                                    timing: .init(reset: movedReset, nominal: nil, conservative: nil,
                                                  range: nil, rangeSource: nil, nominalHitsAtReset: true))
    pace.record(.init(result: exactReset, calculatedAt: clock), for: movedEntry.key, started: ProcessInfo.processInfo.systemUptime)
    let exactLine = pace.line(nearResetState, nearResetState.orderedWindows[0], now: clock)
    let repeated = reading(5, reset: movedReset, at: clock.addingTimeInterval(-1))
    nearResetState.acceptReading(repeated, original: nil)
    pace.apply(.observations(observations(repeated)))
    let repeatedWindow = nearResetState.orderedWindows[0]
    expect("An exact arrival at reset survives an identical balance and anchor until the reset",
           exactLine?.text.hasPrefix("You'd hit the limit at reset") == true
           && pace.line(nearResetState, repeatedWindow, now: clock)?.text == exactLine?.text
           && pace.entry(.codex, meter)?.cached == nil
           && pace.line(nearResetState, repeatedWindow, now: movedReset) == nil)
    guard let repeatedEntry = pace.entry(.codex, meter) else { fatalError("Missing repeated near-reset entry") }
    var changedCompanion = repeatedEntry.current
    changedCompanion.companion = .present(.active(used: 90, reset: movedReset))
    let changedDuration = UsageJSON.codex(["primary": ["used_percent": 5, "window_minutes": 300,
                                                       "resets_at": movedReset.timeIntervalSince1970],
                                           "plan_type": "pro"], at: repeated.date, format: "local")
    guard let shortObservation = observations(changedDuration).first else { fatalError("Missing changed duration") }
    expect("Changing the companion or meter duration withdraws a carried arrival at reset",
           UsagePace.Entry.advanced(repeatedEntry, with: changedCompanion).displayed(at: clock) == nil
           && shortObservation.series.meter != meter
           && UsagePace.Entry.advanced(repeatedEntry, with: shortObservation).displayed(at: clock) == nil)
    pace.apply(.discontinuity(nil))
}

checkUsageResets()
try checkClaudeVersion(in: URL(fileURLWithPath: CommandLine.arguments[1]))
try checkClaudeRenewal(in: URL(fileURLWithPath: CommandLine.arguments[1]))
checkResetRequests(in: URL(fileURLWithPath: CommandLine.arguments[1]))
print("\(passed) PASS, \(failed) FAIL")
exit(failed == 0 ? 0 : 1)
