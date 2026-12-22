import Foundation

let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let now = UsageJSON.date("2026-11-06T12:00:00Z")!
let profile = QuotaProfileID(rawValue: "fixture")
let utc = "UTC"
let weekly = QuotaMeter(scope: .shared, durationSeconds: 604_800)
let session = QuotaMeter(scope: .shared, durationSeconds: 18_000)
let key = QuotaImportKey(profile: profile, timeZoneID: utc)
let codex = QuotaSeries(provider: .codex, profile: profile, plan: "plus", meter: weekly, timeZoneID: utc)
let t = UsageJSON.date("2026-11-05T09:00:00Z")!
let reset = t.addingTimeInterval(86_400)
var assertions = 0

func check(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
    assertions += 1
    guard condition() else {
        FileHandle.standardError.write(Data("FAIL line \(line): \(message)\n".utf8))
        exit(1)
    }
}

func store(_ name: String, at clock: Date = now, limits: UsageQuotaHistory.Limits = .init()) -> UsageQuotaHistory {
    UsageQuotaHistory(directory: root.appendingPathComponent(name), limits: limits, clock: { clock })
}

func observation(_ time: Date, _ used: Double, _ series: QuotaSeries = codex, reset anchor: Date = reset,
                 source: QuotaSource = .api, attribution: QuotaAttribution = .live,
                 kind: QuotaResetKind = .explicit) -> QuotaObservation {
    QuotaObservation(series: series, date: time, used: used, reset: anchor, source: source,
                     resetKind: kind, attribution: attribution)
}

func date(_ minutes: Double) -> Date { t.addingTimeInterval(minutes * 60) }

func buckets(_ history: UsageQuotaHistory, _ series: QuotaSeries = codex) -> [QuotaBucket] {
    Array(history.snapshot().buckets(for: series, in: now.addingTimeInterval(-120 * 86_400)..<now.addingTimeInterval(86_400)))
}

func gaps(_ history: UsageQuotaHistory, _ series: QuotaSeries = codex) -> [QuotaGap] {
    history.snapshot().gaps(for: series, in: now.addingTimeInterval(-120 * 86_400)..<now.addingTimeInterval(86_400))
}

func parse(_ object: [String: Any], provider: UsageProvider = .codex, timestamp: Date = t,
           source: QuotaSource = .api) -> [QuotaObservation] {
    let reading = provider == .codex ? UsageJSON.codex(object, at: timestamp, format: "local")
        : UsageJSON.claude(object, at: timestamp)
    return UsageQuotaCapture.observations(reading, provider: provider, profile: profile, timeZoneID: utc,
                                          source: source, attribution: .live, now: now, fallbackPlan: "Max")
}

func limit(_ used: Double, duration: Int, at time: Date? = nil, reset anchor: Date = reset) -> [String: Any] {
    var result: [String: Any] = ["used_percent": used, "window_minutes": duration, "resets_at": anchor.timeIntervalSince1970]
    if let time { result["observed_at"] = time.timeIntervalSince1970 }
    return result
}

do {
    let weeklyLimit = limit(17, duration: 10080, at: date(-1))
    let shortLimit = limit(100, duration: 300, at: date(-1), reset: date(120))
    let first = parse(["primary": weeklyLimit, "secondary": shortLimit, "plan_type": " Plus "])
    let swapped = parse(["primary": shortLimit, "secondary": weeklyLimit, "plan_type": "plus"])
    check(Set(first.map(\.series)) == Set(swapped.map(\.series)), "Codex slot moves preserve the meter")
    let week = first.first { $0.series.meter == weekly }!
    check(week.date == date(-1) && week.companion == .present(.active(used: 100, reset: date(120))),
          "per-meter time and simultaneously exhausted companion")
    check(first.first { $0.series.meter == session }?.bindingWeekly == .present(.active(used: 17, reset: reset)),
          "short sample carries weekly state")
    check(week.hardBlockUntil == nil, "100% companion alone implies no hard block")
    let missing = parse(["primary": weeklyLimit, "secondary": NSNull(), "plan_type": "plus"])
    check(missing.count == 1 && missing[0].companion == .unknown, "null slot has unknown applicability")
    check(parse(["primary": weeklyLimit, "secondary": [:], "plan_type": "plus"])[0].companion == .unknown,
          "empty slot has unknown applicability")
    check(parse(["primary": weeklyLimit, "secondary": weeklyLimit, "plan_type": "plus"]).isEmpty,
          "ambiguous duplicate meter dropped")
    check(parse(["primary": limit(102, duration: 10080), "plan_type": "plus"]).isEmpty,
          "display clamping cannot train history")
    check(parse(["primary": weeklyLimit, "five_hour_applicable": false, "hard_blocked": true,
                 "unlock_at": date(25).timeIntervalSince1970, "plan_type": "plus"])[0].hardBlockUntil == date(25),
          "explicit hard block window survives")
    check(parse(["primary": weeklyLimit, "five_hour_applicable": false, "plan_type": "plus"])[0].companion == .absent,
          "explicit absent")
    check(parse(["primary": weeklyLimit, "five_hour_status": "inactive", "plan_type": "plus"])[0].companion == .present(.inactive),
          "explicit inactive")
    check(parse(["primary": weeklyLimit, "secondary": limit(2, duration: 300, at: t, reset: date(120)),
                 "plan_type": "plus"]).first { $0.series.meter == weekly }?.companion == .present(.unknown),
          "stale companion remains unknown")

    func model(_ id: String?, _ name: String?) -> [String: Any] {
        var model: [String: Any] = [:]
        model["id"] = id
        model["display_name"] = name
        return ["kind": "weekly_scoped", "percent": 3, "resets_at": reset.timeIntervalSince1970, "scope": ["model": model]]
    }
    let claudeA = parse(["limits": [model("a", "Old"), model(nil, " SONNET "), model(nil, nil)]], provider: .claude)
    let claudeB = parse(["limits": [model(nil, "sonnet"), model("a", "New")]], provider: .claude)
    check(Set(claudeA.map(\.series)) == Set(claudeB.map(\.series)) && claudeA.count == 2,
          "stable model IDs and normalized names ignore rename/order")
    check(claudeA.contains { $0.series.meter.scope == .modelID("a") }, "Claude model ID is preserved")
    let legacy = parse(["seven_day_sonnet": ["utilization": 3, "resets_at": reset.timeIntervalSince1970]], provider: .claude)
    check(legacy.first?.series.meter.scope == .legacyClaude("seven_day_sonnet"), "legacy scope is separate")
    let cache = try JSONEncoder().encode(UsageJSON.codex(["primary": weeklyLimit], at: t, format: "local"))
    check(try! JSONDecoder().decode(UsageReading.self, from: cache).quota == nil, "display cache cannot replay quota")
}

do {
    let history = store("ordered")
    history.ingest([observation(date(10), 2, source: .statusLine), observation(t, 1),
                    observation(date(20), 3), observation(date(10), 2.5), observation(date(10), 91, source: .rollout),
                    observation(date(20), 3), observation(date(30), -.infinity),
                    observation(date(30), 22, reset: date(29)), observation(now.addingTimeInterval(6), 60, reset: now.addingTimeInterval(600))], now: date(20))
    let rows = buckets(history)
    check(rows.count == 1 && rows[0].deltaHundredths == 200 && rows[0].coveredSeconds == 1200,
          "sort, duplicate filtering, validated readings and per-meter API precedence")
    check(rows[0].latest?.used == 3 && rows[0].latest?.date == date(20), "latest sample keeps actual time")
    check(history.flush(), "write ordered history")
    let reopened = store("ordered")
    check(buckets(reopened) == rows, "manifest endpoints and compact rows restore identically")
    reopened.ingest([observation(date(30), 3.01)], now: date(30))
    check(buckets(reopened)[0].deltaHundredths == 201, "restart resumes the original high water")
}

do {
    let history = store("stored-reset-tolerance")
    let short = QuotaSeries(provider: .codex, profile: profile, plan: "plus", meter: session, timeZoneID: utc)
    let corrupt = QuotaSeries(provider: .codex, profile: profile, plan: "max", meter: weekly, timeZoneID: utc)
    let weeklyReset = t.addingTimeInterval(Double(weekly.durationSeconds + 1))
    let shortReset = t.addingTimeInterval(Double(session.durationSeconds + 2))
    history.ingest([observation(t, 2, reset: weeklyReset, kind: .calculated),
                    observation(date(10), 3, reset: weeklyReset, kind: .calculated),
                    observation(t, 4, short, reset: shortReset, kind: .calculated),
                    observation(date(10), 6, short, reset: shortReset, kind: .calculated),
                    observation(t, 8, corrupt), observation(date(10), 9, corrupt),
                    observation(date(60), 10, corrupt)], now: now)
    check(history.flush(), "write calculated-reset cycles")
    let reopened = store("stored-reset-tolerance")
    check(buckets(reopened).first?.deltaHundredths == 100 && buckets(reopened, short).first?.deltaHundredths == 200,
          "calculated cycle durations +1 s and +2 s survive shard reload")

    let directory = root.appendingPathComponent("stored-reset-tolerance")
    let manifestURL = directory.appendingPathComponent("manifest.json")
    var manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as! [String: Any]
    var files = manifest["files"] as! [String: [String: Any]]
    let week = files.keys.first!
    let shardURL = directory.appendingPathComponent(files[week]!["name"] as! String)
    var shard = try JSONSerialization.jsonObject(with: Data(contentsOf: shardURL)) as! [String: Any]
    var rows = shard["rows"] as! [[Any]]
    let corruptRow = rows.firstIndex { ($0[3] as? Int) == 100 && ($0[9] as? Double) == 9 }!
    rows[corruptRow][4] = 3_601
    rows.append(["malformed row"])
    shard["rows"] = rows
    let data = try JSONSerialization.data(withJSONObject: shard)
    try data.write(to: shardURL)
    files[week]!["bytes"] = data.count
    manifest["files"] = files
    try JSONSerialization.data(withJSONObject: manifest).write(to: manifestURL)
    let recovered = store("stored-reset-tolerance")
    check(buckets(recovered).first?.deltaHundredths == 100 && buckets(recovered, short).first?.deltaHundredths == 200
          && buckets(recovered, corrupt).allSatisfy { $0.deltaHundredths == 0 },
          "invalid or malformed shard rows leave other meters intact")
}

// A row whose sample is the cycle's first reading keeps it through a restart. The sample date is stored as an offset
// from the bucket start, so the round trip can land a fraction of a microsecond below the exact segment start.
do {
    var state: UInt64 = 0x5EED_CA1A
    func random() -> Double {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return Double((z ^ (z >> 31)) >> 11) / Double(1 << 53)
    }
    let short = QuotaSeries(provider: .claude, profile: profile, plan: "max", meter: session, timeZoneID: utc)
    var dropped = 0, below = 0, droppedHits = 0, belowHits = 0
    for trial in 0..<1_000 {
        let first = now.addingTimeInterval(-1_800 - random() * 259_200)
        let anchor = first.addingTimeInterval(3_600 + random() * 10_000)
        let start = QuotaObservation.bucketStart(first, series: short)
        for saturated in [false, true] {
            let name = "first-reading-\(saturated ? "hit" : "row")-\(trial)"
            let history = store(name)
            // The next reading, a bucket later, commits the first row to its shard instead of the live tail.
            history.ingest([observation(first, saturated ? 100 : 40, short, reset: anchor),
                            observation(first.addingTimeInterval(1_800), saturated ? 100 : 41, short, reset: anchor)], now: now)
            guard let row = buckets(history, short).first(where: { $0.start == start }),
                  row.cycle.segmentStart == first, row.latest?.date == first,
                  !saturated || row.firstHit == first, history.flush() else {
                check(false, "first-reading fixture \(trial) records its row")
                continue
            }
            let restored = buckets(store(name), short).filter { $0.start == start }
            if restored.isEmpty {
                if saturated { droppedHits += 1 } else { dropped += 1 }
            } else if let sample = restored[0].latest?.date,
                      sample < restored[0].cycle.segmentStart || (saturated && sample < restored[0].firstHit!) {
                if saturated { belowHits += 1 } else { below += 1 }
            }
            try? FileManager.default.removeItem(at: root.appendingPathComponent(name))
        }
    }
    check(dropped == 0 && below == 0,
          "a cycle's first reading survives restart (dropped \(dropped), below segment start \(below) of 1000)")
    check(droppedHits == 0 && belowHits == 0,
          "a first reading at 100% survives restart (dropped \(droppedHits), below first hit \(belowHits) of 1000)")

    // Shift the stored sample before its cycle start: a sub-millisecond rounding error is clamped, a second is damage.
    func shifted(_ seconds: Double) throws -> [QuotaBucket] {
        let name = "first-reading-shift-\(seconds)"
        let first = date(10).addingTimeInterval(0.123_456)
        let history = store(name)
        history.ingest([observation(first, 40, short, reset: date(200)), observation(date(50), 41, short, reset: date(200))],
                       now: now)
        check(history.flush(), "write the shifted-sample fixture")
        let directory = root.appendingPathComponent(name)
        let manifestURL = directory.appendingPathComponent("manifest.json")
        var manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as! [String: Any]
        var files = manifest["files"] as! [String: [String: Any]]
        let week = files.keys.first!
        let shardURL = directory.appendingPathComponent(files[week]!["name"] as! String)
        var shard = try JSONSerialization.jsonObject(with: Data(contentsOf: shardURL)) as! [String: Any]
        var rows = shard["rows"] as! [[Any]]
        let index = rows.firstIndex { ($0[2] as? Double) == date(0).timeIntervalSince1970 }!
        rows[index][8] = (rows[index][8] as! Double) + seconds
        shard["rows"] = rows
        let data = try JSONSerialization.data(withJSONObject: shard)
        try data.write(to: shardURL)
        files[week]!["bytes"] = data.count
        manifest["files"] = files
        try JSONSerialization.data(withJSONObject: manifest).write(to: manifestURL)
        return buckets(store(name), short).filter { $0.start == date(0) }
    }
    let rounded = try shifted(-0.000_5)
    check(rounded.count == 1 && rounded[0].latest?.date == rounded[0].cycle.segmentStart,
          "a sample half a millisecond before its cycle start is clamped to it")
    let damaged = try shifted(-1)
    check(damaged.isEmpty, "a sample a second before its cycle start is still damaged")
}

do {
    let history = store("alternating-rollout")
    history.ingest([observation(t, 10),
                    observation(date(5), 11, source: .rollout, attribution: .provisional),
                    observation(date(10), 12),
                    observation(date(15), 13, source: .rollout, attribution: .provisional),
                    observation(date(20), 14)], now: date(20))
    let rows = buckets(history)
    check(rows.count == 1 && rows[0].coveredSeconds == 1_200 && rows[0].deltaHundredths == 400,
          "alternating provisional rollout and API preserves 20 minutes of live coverage")
    check(history.flush() && buckets(store("alternating-rollout")) == rows,
          "alternating-rollout live coverage survives restart")
}

do {
    let history = store("first-hit")
    history.ingest([observation(t, 90), observation(date(10), 100), observation(date(50), 100)], now: now)
    let rows = buckets(history)
    check(rows.count == 1 && rows[0].firstHit == date(10) && rows[0].latest?.date == date(50)
          && rows[0].coveredSeconds == 600 && rows[0].deltaHundredths == 1000,
          "flat 100% samples preserve the minute-10 hit and censor through minute 50")
    check(history.flush() && buckets(store("first-hit")) == rows, "first saturation time survives restart")
}

do {
    let history = store("companion-samples")
    let readings = [15.0, 30, 45].map { minute -> QuotaObservation in
        var reading = observation(date(minute), 7)
        reading.companion = .present(.active(used: 80 + minute / 10, reset: date(120)))
        return reading
    }
    history.ingest(readings, now: now)
    let rows = buckets(history)
    check(rows.first?.earlierCompanionSamples.map(\.date) == [date(15), date(30)]
          && rows.first?.latest?.date == date(45), "quarter-hour companion samples share one bucket")
    check(history.flush() && buckets(store("companion-samples")) == rows, "within-bucket companion samples survive restart")
}

do {
    let monday = UsageJSON.date("2026-11-02T00:00:00Z")!
    let week: TimeInterval = 604_800
    let hour: TimeInterval = 3_600
    let origin = monday.addingTimeInterval(18 * hour + 30 * 60 + 30)
    let history = store("companion-crossing", at: origin)
    func companion(_ used: Double, on day: Date) -> QuotaCapState {
        .present(.active(used: used, reset: day.addingTimeInterval(21 * hour)))
    }
    var observations: [QuotaObservation] = []
    for priorWeek in 1...8 {
        let start = monday.addingTimeInterval(-Double(priorWeek) * week)
        let reset = start.addingTimeInterval(week)
        for tick in 0..<672 {
            let date = start.addingTimeInterval(Double(tick) * 900)
            var reading = observation(date, Double(tick) / 10, reset: reset)
            reading.companion = tick == 74 ? companion(79, on: start)
                : .present(.active(used: 85, reset: date.addingTimeInterval(2 * hour)))
            observations.append(reading)
            if tick == 74 {
                for (seconds, used) in [(15.0, 85.0), (20.0, 85.0), (45.0, 87.0), (50.0, 88.0)] {
                    var followup = observation(date.addingTimeInterval(seconds), reading.used, reset: reset)
                    followup.companion = companion(used, on: start.addingTimeInterval(seconds >= 20 ? 7200 : 0))
                    observations.append(followup)
                }
            }
        }
    }
    history.ingest(observations, now: origin)
    let crossed = buckets(history).filter { row in
        row.earlierCompanionSamples.contains { $0.companion == companion(79, on: row.cycle.segmentStart) }
    }
    check(crossed.count == 8 && crossed.allSatisfy { row in
        row.earlierCompanionSamples.contains {
            $0.date == row.start.addingTimeInterval(30 * 60 + 15)
                && $0.companion == companion(85, on: row.cycle.segmentStart)
        }
    }, "79%, 85%, and 87% in the same minute retain the first 80% crossing after the next sample")
    check(history.flush(), "companion crossing history saves")
    let reopened = store("companion-crossing", at: origin)
    var calendar = Calendar(identifier: .iso8601)
    calendar.timeZone = TimeZone(identifier: utc)!
    var current = observation(origin, 7.4, reset: monday.addingTimeInterval(week))
    current.companion = companion(85, on: monday.addingTimeInterval(7200))
    let forecast = UsageForecast().forecast(snapshot: reopened.snapshot(), current: current, calendar: calendar, now: origin)
    check(forecast.readiness == .normal, "eight persisted weeks stay normal at :30:30 after a same-minute 80% crossing")
    current = observation(origin, 99.9, reset: monday.addingTimeInterval(week))
    current.companion = companion(85, on: monday.addingTimeInterval(7200))
    let nearLimit = UsageForecast().forecast(snapshot: reopened.snapshot(), current: current, calendar: calendar, now: origin)
    check(nearLimit.readiness == .likely && nearLimit.exhaustProbability == 1 && nearLimit.eta != nil,
          "eight weeks retain :30:20 short-reset boundary and ETA at :30:30 after :30:45")

}

do {
    let history = store("resets")
    history.ingest([observation(t, 4), observation(date(10), 3.6), observation(date(20), 4),
                    observation(date(30), 4.12, reset: reset.addingTimeInterval(2), kind: .calculated),
                    observation(date(35), 4.50), observation(date(40), 1),
                    observation(date(45), 1.4), observation(date(48), 22, reset: reset.addingTimeInterval(900)),
                    observation(date(50), 22.87, reset: reset.addingTimeInterval(900)),
                    observation(date(54), 100, reset: reset.addingTimeInterval(900)),
                    observation(date(58), 100, reset: reset.addingTimeInterval(900))], now: now)
    let rows = buckets(history)
    check(rows.count == 3 && rows.map(\.deltaHundredths) == [50, 40, 7800], "regression, nearby calculated reset, and manual resets")
    check(rows.map(\.coveredSeconds) == [900, 300, 360], "regressions and capped flats add no coverage")
    check(rows.last?.flags.contains(.censored) == true, "censored sample distinguished from first observed hit")
}

do {
    let short = QuotaSeries(provider: .codex, profile: profile, plan: "plus", meter: session, timeZoneID: utc)
    let end = date(300)
    func reading(_ minutes: Double, _ used: Double) -> QuotaObservation {
        var quota = observation(date(minutes), used, short, reset: end)
        quota.bindingWeekly = .absent
        return quota
    }
    func forecast(_ snapshot: QuotaHistorySnapshot, _ quota: QuotaObservation, at origin: Date) -> ForecastResult {
        UsageForecast().forecast(snapshot: snapshot, current: quota, calendar: Calendar(identifier: .gregorian), now: origin)
    }

    let ramp = (0...12).map { reading(Double($0) * 10, Double($0) * 7) }
    let cases: [(name: String, peak: Double, rounded: Double, drop: Double, bucketCount: Int)] = [
        ("same-bucket", 125, 126, 127, 1),
        ("distinct-buckets", 125, 150, 151, 2),
        ("out-of-order", 126, 128, 127, 1),
        ("out-of-order-confirmed-peak", 125, 128, 127, 1),
    ]
    for scenario in cases {
        let history = store("\(scenario.name)-drop")
        let peak = reading(scenario.peak, 95)
        let rounded = reading(scenario.rounded, 94)
        let drop = reading(scenario.drop, 93)
        let origin = max(rounded.date, drop.date)
        history.ingest(ramp + [peak, rounded], now: rounded.date)
        let before = history.snapshot()
        let rows = before.buckets(for: short, in: peak.date..<rounded.date.addingTimeInterval(1))
        check(rows.count == scenario.bucketCount && rows.last?.latest?.used == 94 && rows.last?.cycle.segmentStart == t,
              "\(scenario.name): the snapshot ends with a rounded 94% in the original segment")
        check(forecast(before, rounded, at: origin).readiness == .quick,
              "\(scenario.name): a one-point drop keeps the existing quick estimate")
        let lastRamp = ramp.last!
        check(forecast(before, lastRamp, at: lastRamp.date).readiness == .quick,
              "\(scenario.name): an as-of forecast ignores the cursor's later peak")
        let pending = forecast(before, drop, at: origin)

        history.ingest([drop], now: origin)
        let after = history.snapshot()
        check(after.buckets(for: short, in: drop.date..<drop.date.addingTimeInterval(1)).contains {
            $0.cycle.segmentStart == drop.date
        },
              "\(scenario.name): the history reducer opens a new segment at 93%")
        let recorded = forecast(after, drop, at: origin)
        check(pending == recorded && pending.display == .insufficient && pending.hold == .warmingUp && pending.timing == nil,
              "\(scenario.name): pending \(pending.display) and recorded \(recorded.display) must both lack a date")
    }
}

do {
    let history = store("split")
    history.ingest([observation(date(54), 10.002), observation(date(59), 10.006),
                    observation(date(61), 10.019), observation(date(68), 10.029)], now: now)
    let rows = buckets(history)
    check(rows.map(\.deltaHundredths) == [1, 2] && rows.map(\.coveredSeconds) == [360, 480],
          "fractional debits aggregate and a split conserves hundredths")
    check(rows.allSatisfy { $0.flags.contains(.split) }, "split is explicit")

    let sleeps = store("sleeps")
    sleeps.ingest([observation(t, 12)], now: now)
    sleeps.breakCoverage(at: date(8), allowsQuiet: true)
    sleeps.ingest([observation(date(60), 12)], now: now)
    sleeps.breakCoverage(at: date(65), allowsQuiet: true)
    sleeps.ingest([observation(date(75), 14.5)], now: now)
    sleeps.breakCoverage(at: date(85), allowsQuiet: true)
    sleeps.ingest([observation(date(135), 16)], now: now)
    sleeps.breakCoverage(at: date(145), allowsQuiet: false)
    sleeps.ingest([observation(date(180), 16)], now: now)
    let sleepRows = buckets(sleeps)
    check(sleepRows.reduce(0) { $0 + $1.quietSeconds } == 3600, "rounded zero bridges sleep and respects permission breaks")
    check(sleepRows.reduce(0) { $0 + $1.deltaHundredths } == 250 && gaps(sleeps).map(\.localized) == [true, false],
          "localized same-hour positive gap and unresolved cross-hour positive gap")
    check(sleepRows[0].flags.contains(.roundedPlateau), "integer plateau is preserved without synthetic debit")

    let short = QuotaSeries(provider: .codex, profile: profile, plan: "plus", meter: session, timeZoneID: utc)
    let event = store("event")
    event.ingest([observation(date(23), 5, short, reset: date(180), source: .statusLine),
                  observation(date(29), 6, short, reset: date(180), source: .statusLine),
                  observation(date(37), 7, short, reset: date(180), source: .statusLine)], now: now)
    check(buckets(event, short).map(\.deltaHundredths) == [100, 0] && gaps(event, short).count == 1,
          "event threshold is six minutes and short buckets are half an hour")
}

do {
    let zone = "America/Los_Angeles"
    let series = QuotaSeries(provider: .codex, profile: profile, plan: "plus", meter: weekly, timeZoneID: zone)
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: zone)!
    let fall = store("fall")
    let before = UsageJSON.date("2026-11-01T08:55:00Z")!
    let after = UsageJSON.date("2026-11-01T09:05:00Z")!
    fall.ingest([observation(before, 4, series, reset: after.addingTimeInterval(3600)),
                 observation(after, 5, series, reset: after.addingTimeInterval(3600))], now: now)
    let repeated = buckets(fall, series)
    check(repeated.count == 2 && repeated.map { cal.component(.hour, from: $0.start) } == [1, 1]
          && repeated.map(\.deltaHundredths) == [50, 50], "both absolute copies of the fall-back hour")

    let springBefore = UsageJSON.date("2026-03-08T09:55:00Z")!
    let springAfter = UsageJSON.date("2026-03-08T10:05:00Z")!
    let spring = store("spring", at: springAfter)
    spring.ingest([observation(springBefore, 0, series, reset: springAfter.addingTimeInterval(3600)),
                   observation(springAfter, 1, series, reset: springAfter.addingTimeInterval(3600))], now: springAfter)
    let skipped = spring.snapshot().buckets(for: series, in: springBefore.addingTimeInterval(-3600)..<springAfter)
    check(skipped.map { cal.component(.hour, from: $0.start) } == [1, 3], "no nonexistent spring-forward slot")
    check(spring.snapshot().buckets(for: codex, in: springBefore..<springAfter).isEmpty, "zones are separate series")

    let halfZone = "Australia/Lord_Howe"
    let halfSeries = QuotaSeries(provider: .codex, profile: profile, plan: "plus", meter: weekly, timeZoneID: halfZone)
    let halfBefore = UsageJSON.date("2026-04-04T14:55:00Z")!
    let halfAfter = UsageJSON.date("2026-04-04T15:05:00Z")!
    let halfHistory = store("half-hour-dst", at: halfAfter.addingTimeInterval(600))
    halfHistory.ingest([observation(halfBefore, 10, halfSeries, reset: halfAfter.addingTimeInterval(3600)),
                        observation(halfAfter, 11, halfSeries, reset: halfAfter.addingTimeInterval(3600))], now: halfAfter)
    let halfRange = halfBefore.addingTimeInterval(-3600)..<halfAfter
    let partial = Array(halfHistory.snapshot().buckets(for: halfSeries, in: halfRange))
    check(partial.count == 2 && partial[0].end == partial[1].start
          && partial[1].end.timeIntervalSince(partial[1].start) == 1800
          && partial.map(\.deltaHundredths) == [50, 50], "half-hour DST transition yields disjoint clipped buckets")
    check(halfHistory.flush() && Array(store("half-hour-dst", at: halfAfter).snapshot()
        .buckets(for: halfSeries, in: halfRange)) == partial, "clipped buckets round-trip")
}

func rollout(_ time: Date, _ used: Double, account: String? = nil, subject: String? = nil,
             limitID: String = "codex", anchor: Date = reset, labeledPlan: Bool = true,
             payloadAccount: String? = nil) throws -> Data {
    var rate: [String: Any] = ["primary": limit(used, duration: 10080, reset: anchor), "secondary": NSNull(), "limit_id": limitID]
    if labeledPlan { rate["plan_type"] = "plus" }
    rate["account_id"] = account
    rate["user_id"] = subject
    if payloadAccount != nil { rate["account_id"] = NSNull() }
    var payload: [String: Any] = ["type": "token_count", "rate_limits": rate]
    payload["account_id"] = payloadAccount
    return try JSONSerialization.data(withJSONObject: ["type": "event_msg", "timestamp": time.timeIntervalSince1970,
                                                       "payload": payload])
}

func appendLine(_ data: Data, to destination: inout Data) { destination.append(data); destination.append(10) }

func scan(_ reader: UsageCodexBackfill) -> UsageCodexBackfill.Pass {
    let group = DispatchGroup()
    group.enter()
    var result: UsageCodexBackfill.Pass?
    reader.scanNextPass { result = $0; group.leave() }
    check(group.wait(timeout: .now() + 8) == .success, "bounded scan completes")
    return result!
}

do {
    let sessions = root.appendingPathComponent("sessions")
    let recent = sessions.appendingPathComponent("2026/11/06")
    let earlier = sessions.appendingPathComponent("2026/11/05")
    try FileManager.default.createDirectory(at: recent, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: earlier, withIntermediateDirectories: true)
    var one = Data(repeating: 120, count: 5_000)
    one.append(10)
    appendLine(try rollout(date(10), 4), to: &one)
    appendLine(Data("{bad".utf8), to: &one)
    appendLine(try rollout(t, 2), to: &one)
    appendLine(try rollout(date(10), 4), to: &one)
    appendLine(try rollout(date(12), 67, limitID: "other"), to: &one)
    appendLine(Data(repeating: 120, count: 2048), to: &one)
    appendLine(try rollout(date(14), 4.5, labeledPlan: false), to: &one)
    one.append(try rollout(date(13), 80))
    try one.write(to: recent.appendingPathComponent("rollout-new.jsonl"))
    var two = Data()
    appendLine(try rollout(date(-1), 1, account: "account", subject: "person"), to: &two)
    try two.write(to: earlier.appendingPathComponent("rollout-old.jsonl"))

    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: utc)!
    let reader = UsageCodexBackfill(sessionsRoot: sessions, now: now, calendar: calendar,
                                    account: .init(account: "account", subject: "person"),
                                    limits: .init(files: 1, maxLineBytes: 1024))
    let first = scan(reader)
    let final = scan(reader)
    check(first.candidates.count == 4 && first.candidates.allSatisfy { $0.provenance == .unlabeledSingleAccount }
          && first.moreFiles && !first.truncated && first.incompleteFiles == 0,
          "first pass reads its whole file (oversized plain lines are skipped, not truncation)")
    check(final.candidates.count == 5 && final.candidates.filter(\.identified).count == 1
          && final.incompleteFiles == 0 && final.files == 2,
          "round robin continues on older day and matches both account and user")
    let anchor = observation(date(17), 5)
    let current = date(17)
    let attributed = UsageCodexBackfill.attributed(final.candidates, key: key, anchors: [anchor], switchedAt: nil, now: current)
    check(attributed.count == 5 && attributed.filter { $0.attribution == .provisional }.count == 4,
          "same-cycle anchor admits provisional data including a missing plan")
    check(UsageCodexBackfill.attributed(final.candidates, key: key, anchors: [anchor],
                                      switchedAt: date(15), now: current).map(\.attribution) == [.verifiedArchive],
          "account switch limits unlabeled provenance")
    check(UsageCodexBackfill.attributed(final.candidates, key: key, anchors: [], switchedAt: nil, now: current)
            .filter { $0.attribution == .provisional }.count == 3,
          "one-account archive keeps earlier cycles without a live anchor (rows without a plan need an anchor)")
    check(UsageCodexBackfill.attributed(final.candidates, key: key, anchors: [observation(date(17), 2)],
                                      switchedAt: nil, now: current).map(\.attribution) == [.verifiedArchive],
          "an unlabeled cycle that the live reading contradicts is dropped")
    check(UsageCodexBackfill.attributed(final.candidates, key: key,
                                      anchors: [observation(date(17), 5, reset: reset.addingTimeInterval(7 * 86_400))],
                                      switchedAt: nil, now: current).filter { $0.attribution == .provisional }.count == 3,
          "a live anchor of another cycle does not gate earlier cycles")
    let imported = store("archive-order")
    imported.replaceImport(attributed.filter { $0.attribution == .provisional }, for: key, complete: true, now: current)
    check(buckets(imported).reduce(0) { $0 + $1.deltaHundredths } == 250, "out-of-order events and duplicate debit")
}

func json(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }

func filler(_ lines: Int, size: Int = 1_000) throws -> Data {
    var result = Data()
    let text = String(repeating: "x", count: size)
    for n in 0..<lines {
        switch n % 4 {
        case 0: appendLine(try json(["timestamp": date(1).timeIntervalSince1970, "type": "response_item", "payload": ["text": text]]), to: &result)
        // The marker alone, or the limits alone, is not a quota event.
        case 1: appendLine(try json(["type": "event_msg", "payload": ["type": "token_count", "info": text]]), to: &result)
        case 2: appendLine(try json(["type": "turn_context", "rate_limits": text]), to: &result)
        default: appendLine(try json(["type": "event_msg", "payload": ["type": "agent_message", "message": "token_count rate_limits"]]), to: &result)
        }
    }
    return result
}

func calendarUTC() -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: utc)!
    return calendar
}

do {
    // A one-account home with a long file: the whole file is read, nothing is truncated, nothing needs a tail.
    let sessions = root.appendingPathComponent("long-sessions")
    let day = sessions.appendingPathComponent("2026/11/06")
    try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
    var long = Data()
    appendLine(try rollout(date(2), 2), to: &long)
    long.append(try filler(6_000))
    appendLine(try rollout(date(8), 3), to: &long)
    long.append(try filler(2_000))
    appendLine(try rollout(date(20), 9), to: &long)
    check(long.count > 4_000_000, "fixture is longer than the former 2 MiB tail")
    try long.write(to: day.appendingPathComponent("rollout-long.jsonl"))
    let pass = scan(UsageCodexBackfill(sessionsRoot: sessions, now: now, calendar: calendarUTC(),
                                       account: .init(account: "account", subject: "person")))
    check(pass.candidates.map(\.reading.date) == [date(2), date(8), date(20)]
          && pass.candidates.allSatisfy { $0.provenance == .unlabeledSingleAccount },
          "the start of a long file is imported")
    check(!pass.truncated && !pass.moreFiles && pass.incompleteFiles == 0 && pass.bytesRead == long.count,
          "a normal long archive is not truncated")
    check(pass.parsedLines == 3, "pre-filter parses only token_count lines that carry rate_limits")
    let attributed = UsageCodexBackfill.attributed(pass.candidates, key: key, anchors: [], switchedAt: nil, now: date(21))
    check(attributed.count == 3 && attributed.allSatisfy { $0.attribution == .provisional },
          "unlabeled one-account history needs no live anchor and never becomes verified")
}

do {
    // One foreign identity anywhere keeps the strict rules.
    let sessions = root.appendingPathComponent("foreign-sessions")
    let early = sessions.appendingPathComponent("2026/11/05")
    let late = sessions.appendingPathComponent("2026/11/06")
    try FileManager.default.createDirectory(at: early, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: late, withIntermediateDirectories: true)
    var a = Data()
    let older = date(-7 * 24 * 60)
    appendLine(try rollout(older, 90, anchor: reset.addingTimeInterval(-7 * 86_400)), to: &a)
    appendLine(try rollout(date(2), 2), to: &a)
    appendLine(try rollout(date(30), 6), to: &a)
    try a.write(to: early.appendingPathComponent("rollout-a.jsonl"))
    var b = Data()
    appendLine(try rollout(date(10), 90, account: "another"), to: &b)
    appendLine(try rollout(date(12), 91, account: "another"), to: &b)
    try b.write(to: late.appendingPathComponent("rollout-b.jsonl"))
    let account = QuotaAccount(account: "account", subject: "person")
    let pass = scan(UsageCodexBackfill(sessionsRoot: sessions, now: now, calendar: calendarUTC(), account: account))
    check(pass.foreignSeen && pass.candidates.allSatisfy { $0.provenance == .unlabeledStrict }
          && pass.candidates.map(\.reading.date).sorted() == [older, date(2), date(30)],
          "with a foreign identity only unlabeled rows outside its span survive a clean scan")
    check(UsageCodexBackfill.attributed(pass.candidates, key: key, anchors: [], switchedAt: nil, now: date(31)).isEmpty,
          "strict unlabeled rows need a fresh same-cycle API sample")
    check(UsageCodexBackfill.attributed(pass.candidates, key: key, anchors: [observation(date(31), 7)],
                                      switchedAt: nil, now: date(31)).count == 2,
          "strict unlabeled rows keep the live match rule")
    // A foreign file that cannot be read completely can hide its span: only labeled rows remain.
    var oversized = try rollout(date(11), 92, account: "another")
    oversized.append(Data(repeating: 120, count: 3_000))
    appendLine(oversized, to: &b)
    try b.write(to: late.appendingPathComponent("rollout-b.jsonl"))
    let hidden = scan(UsageCodexBackfill(sessionsRoot: sessions, now: now, calendar: calendarUTC(), account: account,
                                         limits: .init(maxLineBytes: 1024)))
    check(hidden.foreignSeen && hidden.incompleteFiles == 1 && hidden.candidates.isEmpty,
          "an incomplete file in a multi-account archive withholds unlabeled rows everywhere")
}

do {
    let short = QuotaSeries(provider: .codex, profile: profile, plan: "plus", meter: session, timeZoneID: utc)
    let weeklyRows = Array(repeating: observation(date(1), 20, source: .rollout, attribution: .provisional), count: 100_001)
    let shortRow = observation(date(1), 30, short, reset: date(120), source: .rollout, attribution: .provisional)
    for (index, rows) in [weeklyRows + [shortRow], [shortRow] + weeklyRows].enumerated() {
        let name = "large-import-\(index)"
        let history = store(name)
        history.replaceImport(rows, for: key, complete: true, now: now)
        check(history.flush(), "large import is written")
        let reloaded = store(name)
        check(!buckets(reloaded).isEmpty && !buckets(reloaded, short).isEmpty, "both meters survive a large import")
    }
}

do {
    // Truncation is tracked per file: one incomplete file cannot poison the others.
    let sessions = root.appendingPathComponent("per-file-sessions")
    let first = sessions.appendingPathComponent("2026/11/05")
    let second = sessions.appendingPathComponent("2026/11/06")
    try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
    var damaged = Data()
    appendLine(try rollout(date(2), 2), to: &damaged)
    var event = try rollout(date(3), 3)
    event.append(Data(repeating: 120, count: 4_000))   // an event-shaped line above the line cap could hide a reading
    appendLine(event, to: &damaged)
    appendLine(try rollout(date(4), 4), to: &damaged)
    try damaged.write(to: first.appendingPathComponent("rollout-damaged.jsonl"))
    var healthy = Data()
    appendLine(try rollout(date(10), 5), to: &healthy)
    appendLine(try rollout(date(11), 6), to: &healthy)
    try healthy.write(to: second.appendingPathComponent("rollout-healthy.jsonl"))
    let pass = scan(UsageCodexBackfill(sessionsRoot: sessions, now: now, calendar: calendarUTC(), account: nil,
                                       limits: .init(maxLineBytes: 1024)))
    check(pass.truncated && pass.incompleteFiles == 1 && pass.incompleteDays == 1 && !pass.foreignSeen,
          "per-file and per-day incompleteness is reported")
    check(pass.candidates.map(\.reading.date) == [date(10), date(11)]
          && pass.replayCandidates.count == 4,
          "the healthy day is imported; the incomplete file withholds its own unlabeled rows only")

    // Budget cuts resume across passes and finish the file instead of poisoning it.
    let resume = root.appendingPathComponent("resume-sessions")
    let resumeDay = resume.appendingPathComponent("2026/11/06")
    try FileManager.default.createDirectory(at: resumeDay, withIntermediateDirectories: true)
    var pair = Data()
    appendLine(try rollout(date(10), 5), to: &pair)
    appendLine(try rollout(date(11), 6), to: &pair)
    try pair.write(to: resumeDay.appendingPathComponent("rollout-pair.jsonl"))
    let resumable = UsageCodexBackfill(sessionsRoot: resume, now: now, calendar: calendarUTC(), account: nil,
                                       limits: .init(bytes: pair.count / 2 + 20, chunkBytes: 100))
    let firstCut = scan(resumable)
    let finished = scan(resumable)
    check(firstCut.candidates.isEmpty && firstCut.moreFiles && firstCut.truncated && firstCut.incompleteFiles == 1,
          "a byte budget leaves the file in progress and withholds its rows")
    check(finished.candidates.count == 2 && finished.incompleteFiles == 0 && finished.bytesRead == pair.count,
          "the second pass resumes where the first stopped")
}

do {
    let sessions = root.appendingPathComponent("shared-sessions")
    let day = sessions.appendingPathComponent("2026/11/06")
    try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
    var lines = Data()
    appendLine(try rollout(date(10), 4), to: &lines)
    appendLine(try rollout(date(2), 2, account: "account", subject: "person"), to: &lines)
    appendLine(try rollout(date(12), 5, account: "account", subject: "person"), to: &lines)
    appendLine(try rollout(date(5), 80, account: "another"), to: &lines)
    appendLine(try rollout(date(14), 6), to: &lines)
    appendLine(try rollout(date(11), 81, account: "account", subject: "other"), to: &lines)
    appendLine(try rollout(date(11.5), 4.5), to: &lines)
    appendLine(try rollout(date(4), 3), to: &lines)
    try lines.write(to: day.appendingPathComponent("rollout-shared.jsonl"))
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: utc)!
    let reader = UsageCodexBackfill(sessionsRoot: sessions, now: now, calendar: calendar,
                                    account: .init(account: "account", subject: "person"))
    let attributed = UsageCodexBackfill.attributed(scan(reader).candidates, key: key, anchors: [observation(date(17), 7)],
                                                   switchedAt: nil, now: date(17))
    check(attributed.map(\.date).sorted() == [date(2), date(12)]
          && attributed.allSatisfy { $0.attribution == .verifiedArchive },
          "shared rollout home rejects unlabeled rows across explicit other-account or user evidence")
}

do {
    let sessions = root.appendingPathComponent("null-identity-sessions")
    let day = sessions.appendingPathComponent("2026/11/06")
    try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
    var lines = Data()
    appendLine(try rollout(date(2), 2, account: "account-a"), to: &lines)
    appendLine(try rollout(date(5), 95, payloadAccount: "account-b"), to: &lines)
    appendLine(try rollout(date(10), 4), to: &lines)
    appendLine(try rollout(date(12), 5, account: "account-a"), to: &lines)
    appendLine(try rollout(date(14), 6), to: &lines)
    try lines.write(to: day.appendingPathComponent("rollout-null-identity.jsonl"))
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: utc)!
    var concurrent = Data()
    appendLine(try rollout(date(8), 6, account: "account-a"), to: &concurrent)
    appendLine(try rollout(date(10), 94), to: &concurrent)
    appendLine(try rollout(date(15), 7), to: &concurrent)
    try concurrent.write(to: day.appendingPathComponent("rollout-concurrent.jsonl"))
    let reader = UsageCodexBackfill(sessionsRoot: sessions, now: now, calendar: calendar,
                                    account: .init(account: "account-a", subject: "person"))
    let attributed = UsageCodexBackfill.attributed(scan(reader).candidates, key: key, anchors: [observation(date(17), 7)],
                                                   switchedAt: nil, now: date(17))
    check(attributed.map(\.date).sorted() == [date(2), date(8), date(12), date(15)]
          && attributed.filter { $0.attribution == .provisional }.map(\.date) == [date(15)],
          "concurrent A at minute 8 cannot authorize either unlabeled row at minute 10; clean minute 15 survives")
}

do {
    let partial = store("partial-conflict")
    partial.replaceImport([observation(t, 10, source: .rollout, attribution: .verifiedArchive),
                           observation(date(20), 15, source: .rollout, attribution: .verifiedArchive)],
                          for: key, complete: false, now: now)
    check(partial.flush() && gaps(partial).count == 1, "first-pass history is available")
    partial.replaceImport([], for: key, complete: true, now: now)
    check(partial.flush() && buckets(partial).isEmpty && gaps(partial).isEmpty,
          "the final scan can withdraw all tentative readings from a conflicting file")
}

do {
    let name = "revision-three"
    let history = store(name)
    let verified = [observation(t, 10, source: .rollout, attribution: .verifiedArchive),
                    observation(date(20), 15, source: .rollout, attribution: .verifiedArchive)]
    let provisional = observation(date(-90), 3, source: .rollout, attribution: .provisional)
    history.replaceImport(verified + [provisional], for: key, complete: true, now: now)
    history.ingest([observation(date(65), 20), observation(date(75), 22)], now: now)
    check(history.flush() && history.importComplete(key), "seed the previous import")
    let manifest = root.appendingPathComponent(name + "/manifest.json")
    var header = try JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as! [String: Any]
    header["importRevision"] = 3
    try JSONSerialization.data(withJSONObject: header).write(to: manifest)
    let upgrading = store(name)
    check(!upgrading.importComplete(key) && buckets(upgrading).map(\.start) == [t, date(60)],
          "the new import rechecks provisional rows and keeps verified and live history")
    upgrading.replaceImport([], for: key, complete: false, now: now)
    check(upgrading.flush(), "persist an interrupted rescan")
    let resumed = store(name)
    check(!resumed.importComplete(key) && buckets(resumed).map(\.deltaHundredths) == [500, 200]
          && gaps(resumed).count == 1, "an incomplete archive cannot erase the verified prefix")
    resumed.replaceImport(verified, for: key, complete: true, now: now)
    check(resumed.flush(), "rebuild the previous import")
    let migrated = store(name)
    check(migrated.importComplete(key) && buckets(migrated).map(\.deltaHundredths) == [500, 200]
          && gaps(migrated).count == 1, "replaying the archive duplicates neither debits nor gaps")
}

do {
    let history = store("seam")
    let live = [observation(date(65), 20), observation(date(75), 22)]
    let archive = [observation(t, 10, source: .rollout, attribution: .verifiedArchive),
                   observation(date(54), 12, source: .rollout, attribution: .verifiedArchive),
                   observation(date(59), 13, source: .rollout, attribution: .verifiedArchive),
                   observation(date(64), 18, source: .rollout, attribution: .verifiedArchive),
                   observation(date(75), 28, source: .rollout, attribution: .verifiedArchive)]
    history.replaceImport(archive, for: key, complete: false, now: now)
    check(history.flush() && !history.importComplete(key), "first-pass shards are durable without a marker")
    let restarted = store("seam")
    check(buckets(restarted).allSatisfy { $0.flags.contains(.provisional) }, "interrupted imports reload as provisional")
    restarted.ingest(live, now: now)
    restarted.replaceImport(archive, for: key, complete: true, now: now)
    check(!restarted.importComplete(key), "completion waits for durable replacement")
    check(restarted.flush() && restarted.importComplete(key), "marker written with shards")
    let baseline = buckets(restarted)
    check(baseline.map(\.start) == [t, date(60)] && baseline.last?.deltaHundredths == 200
          && baseline.last?.latest?.source == .api, "first live bucket owns the seam")
    check(baseline.first?.flags.contains(.provisional) == false, "completed identified history can be promoted")
    let repeated = store("seam")
    repeated.ingest(live, now: now)
    repeated.replaceImport(archive.reversed(), for: key, complete: true, now: now)
    check(repeated.flush() && buckets(repeated) == baseline, "restart and import replacement are idempotent")
    let dir = root.appendingPathComponent("seam")
    let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
    let shard = files.first { $0.lastPathComponent.hasPrefix("week-") }!
    try Data("{truncated".utf8).write(to: shard)
    let damaged = store("seam")
    check(buckets(damaged).allSatisfy { $0.deltaHundredths == 0 } && !damaged.importComplete(key),
          "corrupt shard yields missing history and invalidates the marker")
}

do {
    let one = store("account")
    let account = QuotaAccount(account: "private-account", subject: "private-person")
    let login = one.login(provider: .codex, directory: "/private/home/one", account: account, signedIn: true, now: t)!
    check(one.login(provider: .codex, directory: "/private/home/one", account: nil, signedIn: true, now: date(2))?.profile == login.profile,
          "temporary identity metadata unavailability does not rotate a known login")
    check(one.flush(), "flush login metadata")
    let persisted = try String(contentsOf: root.appendingPathComponent("account/manifest.json"), encoding: .utf8)
    check(!persisted.contains("private-account") && !persisted.contains("private-person") && !persisted.contains("/private/home"),
          "opaque IDs only on disk")
    let two = store("account")
    check(two.login(provider: .codex, directory: "/private/home/one", account: account, signedIn: true, now: date(2))?.profile == login.profile,
          "same salt and profile across restart")
    _ = two.login(provider: .codex, directory: "/private/home/one", account: nil, signedIn: false, now: date(3))
    check(two.flush(), "persist the suspended login")
    let suspended = store("account")
    check(suspended.login(provider: .codex, directory: "/private/home/one", account: nil, signedIn: true, now: date(4))?.profile == login.profile,
          "successful usage resumes the known profile even without metadata")
    let partial = QuotaAccount(account: account.account, subject: nil)
    let partialLogin = suspended.login(provider: .codex, directory: "/private/home/one", account: partial, signedIn: true, now: date(4))
    check(partialLogin?.profile == login.profile && partialLogin?.switchedAt == nil,
          "the same Codex account without a subject does not rotate")
    let relogin = suspended.login(provider: .codex, directory: "/private/home/one", account: account, signedIn: true, now: date(5))
    check(relogin?.profile == login.profile && relogin?.switchedAt == nil, "resuming Codex preserves its profile")
}

// 1.5.57 stored only the combined account/subject digest. A partial login cannot contradict it.
do {
    let name = "codex-legacy-account"
    let directory = "/fixture/codex-legacy"
    let full = QuotaAccount(account: "workspace", subject: "person")
    let partial = UsageJSON.codexAccount(["tokens": ["account_id": full.account]])!
    let history = store(name)
    let first = history.login(provider: .codex, directory: directory, account: full, signedIn: true, now: t)!
    check(history.flush(), "persist a Codex profile before simulating upgrade")
    let file = root.appendingPathComponent(name + "/manifest.json")
    var header = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
    var logins = header["logins"] as! [String: [String: Any]]
    logins[first.directory]?["accountKey"] = nil
    logins[first.directory]?["subjectKnown"] = nil
    header["logins"] = logins
    header["profileOwners"] = nil
    try JSONSerialization.data(withJSONObject: header).write(to: file)
    let meter = QuotaSeries(provider: .codex, profile: first.profile, plan: "plus", meter: weekly, timeZoneID: utc)
    for i in 1...3 {
        let upgraded = store(name)
        let time = date(Double(i) * 60)
        let active = upgraded.login(provider: .codex, directory: directory, account: partial, signedIn: true, now: time)
        check(active?.profile == first.profile && active?.switchedAt == nil, "1.5.57 Codex profile accepts a missing subject after restart")
        if active != nil { upgraded.ingest([observation(time, Double(i), meter)], now: now) }
        check(upgraded.flush() && buckets(upgraded, meter).count == i, "partial Codex metadata still captures usage")
    }
    let secondWorkspace = store(name)
    let changed = secondWorkspace.login(provider: .codex, directory: directory,
                                        account: QuotaAccount(account: "other-workspace", subject: nil),
                                        signedIn: true, now: date(185))
    check(changed != nil && changed?.profile != first.profile,
          "after upgrade a different known account isolates even if both subjects are missing")
    secondWorkspace.cancelScheduledFlush()
    let reopened = store(name)
    check(reopened.login(provider: .codex, directory: directory, account: full, signedIn: true, now: date(190))?.profile == first.profile,
          "restoring the subject retains the original combined identity")
    let other = QuotaAccount(account: full.account, subject: "other-person")
    let switched = reopened.login(provider: .codex, directory: directory, account: other, signedIn: true, now: date(200))
    check(switched != nil && switched?.profile != first.profile, "a different known Codex subject isolates the profile")
}

do {
    let limits = UsageQuotaHistory.Limits(series: 3, rows: 18, bytes: 5500)
    let cap = store("budget", limits: limits)
    for n in 0..<6 {
        let series = QuotaSeries(provider: .codex, profile: QuotaProfileID(rawValue: "p\(n)"), plan: "plus", meter: weekly, timeZoneID: utc)
        let begin = t.addingTimeInterval(Double(n * 60))
        let samples = (0..<16).map { observation(begin.addingTimeInterval(Double($0 * 3600)), Double($0), series, reset: reset) }
        cap.ingest(samples, now: now)
    }
    check(cap.flush(), "byte budget trims the store")
    let snapshot = cap.snapshot()
    let range = now.addingTimeInterval(-UsageQuotaHistory.retention)..<now
    let cells = snapshot.series.reduce(0) { $0 + snapshot.buckets(for: $1, in: range).count + snapshot.gaps(for: $1, in: range).count }
    let sizes = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("budget"), includingPropertiesForKeys: [.fileSizeKey])
        .reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    check(snapshot.series.count <= 3 && cells <= 18 && sizes <= 5500 && cells > 0, "series, combined row/gap, and byte cap")
    check(!store("budget", limits: limits).snapshot().series.isEmpty, "bounded store remains readable")
    let archive = (0...115).flatMap { day -> [QuotaObservation] in
        let time = now.addingTimeInterval(Double(-day * 86_400 - 60))
        return [observation(time, 10, reset: time.addingTimeInterval(3600), source: .rollout, attribution: .verifiedArchive),
                observation(time.addingTimeInterval(30), 11, reset: time.addingTimeInterval(3600), source: .rollout, attribution: .verifiedArchive)]
    }
    let retained = store("weeks-archive")
    retained.replaceImport(archive, for: key, complete: true, now: now)
    check(retained.flush(), "persist rolling history")
    let files = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("weeks-archive"), includingPropertiesForKeys: nil)
    check(files.filter { $0.lastPathComponent.hasPrefix("week-") }.count <= 17 && buckets(retained).count == 112,
          "rolling 112 days and at most 17 UTC shards")
}

do {
    let blocked = root.appendingPathComponent("retry")
    try Data("temporarily a file".utf8).write(to: blocked)
    let history = store("retry")
    let archive = [observation(t, 9, source: .rollout, attribution: .verifiedArchive),
                   observation(date(5), 11, source: .rollout, attribution: .verifiedArchive)]
    history.replaceImport(archive, for: key, complete: true, now: now)
    check(!history.flush() && !history.importComplete(key), "write failure cannot advance the import marker")
    try FileManager.default.removeItem(at: blocked)
    check(history.flush() && history.importComplete(key) && buckets(store("retry")).first?.deltaHundredths == 200,
          "failed shard writes remain available for retry")
    let cancelled = store("cancelled")
    cancelled.replaceImport(archive, for: key, complete: true, now: now, cancelled: { true })
    check(cancelled.flush() && cancelled.snapshot().series.isEmpty && !cancelled.importComplete(key),
          "cancelled generation leaves no import data")
}

// An unidentified login (no account metadata) keeps one profile while API resets wobble by a second.
do {
    let history = store("wobble-login")
    let directory = "/private/home/claude"
    guard let first = history.login(provider: .claude, directory: directory, account: nil, signedIn: true, now: t) else {
        fatalError("Missing login")
    }
    let series = QuotaSeries(provider: .claude, profile: first.profile, plan: "max", meter: weekly, timeZoneID: utc)
    let key = QuotaImportKey(profile: first.profile, timeZoneID: utc)
    var profiles: Set<QuotaProfileID> = [first.profile]
    var rotations = 0
    for step in 0..<12 {
        guard let login = history.login(provider: .claude, directory: directory, account: nil, signedIn: true,
                                        now: date(Double(step) * 15)) else { fatalError("Missing login") }
        // Fractional resets on both sides of the second, then whole seconds 03:00:00 and 02:59:59.
        let wobble = [0.2, -0.819, 0, -1][step % 4]
        let reading = observation(date(Double(step) * 15), 10 + Double(step) / 4,
                                  QuotaSeries(provider: .claude, profile: login.profile, plan: "max", meter: weekly, timeZoneID: utc),
                                  reset: reset.addingTimeInterval(wobble)).normalized(now: now)
        guard let reading else { fatalError("Missing reading") }
        let rotate = UsageQuotaCapture.contradicts(previous: history.liveAnchors(for: key), with: [reading])
        if rotate { rotations += 1 }
        profiles.insert(login.profile)
        history.ingest([reading], now: now)
        _ = history.liveAnchors(for: key)  // waits for the ingest
    }
    check(rotations == 0 && profiles == [first.profile], "±1 s resets keep an unidentified login on one profile")
    let rows = buckets(history, series)
    check(Set(rows.map(\.cycle)).count == 1 && rows.reduce(0) { $0 + $1.deltaHundredths } == 275,
          "the wobbling readings stay one cycle and keep their debit")
    let earlier = observation(date(200), 12, series, reset: reset.addingTimeInterval(-12 * 3_600))
    check(UsageQuotaCapture.contradicts(previous: history.liveAnchors(for: key), with: [earlier]),
          "a reset hours earlier is a discontinuity for an unidentified login")
}

// A login stored without its account (stale metadata) keeps its profile and history when the account becomes known.
do {
    let history = store("adopt-login")
    let directory = "/private/home/adopt"
    let account = QuotaAccount(account: "adopted-account", subject: nil)
    guard let unidentified = history.login(provider: .claude, directory: directory, account: nil, signedIn: true, now: t) else {
        fatalError("Missing login")
    }
    let series = QuotaSeries(provider: .claude, profile: unidentified.profile, plan: "max", meter: weekly, timeZoneID: utc)
    history.ingest([observation(t, 10, series), observation(date(15), 12, series)], now: now)
    guard let identified = history.login(provider: .claude, directory: directory, account: account, signedIn: true, now: date(20)) else {
        fatalError("Missing login")
    }
    check(identified.profile == unidentified.profile && identified.identified && identified.adopted
          && identified.switchedAt == unidentified.switchedAt,
          "an account read for the first time keeps the unidentified profile")
    check(buckets(history, series).reduce(0) { $0 + $1.deltaHundredths } == 200, "the adopted login keeps its history")
    check(history.flush(), "flush the adopted login")
    let reopened = store("adopt-login")
    check(reopened.login(provider: .claude, directory: directory, account: account, signedIn: true, now: date(30))?.profile
          == unidentified.profile, "the adopted profile survives a restart")
    let other = reopened.login(provider: .claude, directory: directory, account: QuotaAccount(account: "other-account", subject: nil),
                               signedIn: true, now: date(40))
    check(other?.profile != unidentified.profile && other?.adopted == false && other?.switchedAt == date(40),
          "another account after adoption is a new login")
    let signedOut = store("adopt-signout")
    let before = signedOut.login(provider: .claude, directory: directory, account: nil, signedIn: true, now: t)!
    _ = signedOut.login(provider: .claude, directory: directory, account: nil, signedIn: false, now: date(1))
    let after = signedOut.login(provider: .claude, directory: directory, account: account, signedIn: true, now: date(2))!
    check(after.profile == before.profile && after.adopted, "first identification preserves the profile after a suspension")
}

do {
    let history = store("claude-outage")
    let directory = "/fixture/claude-outage"
    let account = QuotaAccount(account: "fixture-account", subject: "fixture-org")
    let login = history.login(provider: .claude, directory: directory, account: account, signedIn: true, now: t)!
    let series = QuotaSeries(provider: .claude, profile: login.profile, plan: "max", meter: weekly, timeZoneID: utc)
    let first = (-11...0).map { offset in
        let day = now.addingTimeInterval(Double(offset) * 86_400)
        return observation(day.addingTimeInterval(-7200), 10, series, reset: day.addingTimeInterval(3600))
    }
    let anchor = now.addingTimeInterval(3600)
    let start = first.last!.date
    let before = (1...5).map {
        observation(start.addingTimeInterval(Double($0) * 600), Double(10 + $0), series, reset: anchor)
    }
    let current = observation(now.addingTimeInterval(-1), 22, series, reset: anchor)
    let after = (0...5).map {
        observation(now.addingTimeInterval(Double($0) * 600 - 3600), Double(16 + $0), series, reset: anchor)
    } + [current]
    let forecast = UsageForecast()
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: utc)!
    history.ingest(first + before, now: now)
    let preOutage = forecast.forecast(snapshot: history.snapshot(), current: before.last!, calendar: calendar,
                                       now: before.last!.date.addingTimeInterval(1))
    let outage = now.addingTimeInterval(-3900)
    for attempt in 0..<3 {
        check(history.login(provider: .claude, directory: directory, account: nil, signedIn: false,
                            now: outage.addingTimeInterval(Double(attempt))) == nil, "outage suspends capture")
    }
    let partial = QuotaAccount(account: account.account, subject: nil)
    check(history.login(provider: .claude, directory: directory, account: partial, signedIn: true, now: outage) == login,
          "missing organization metadata preserves a known profile")
    _ = history.login(provider: .claude, directory: directory, account: nil, signedIn: false, now: outage)
    let returned = history.login(provider: .claude, directory: directory, account: nil, signedIn: true, now: after[0].date)
    history.ingest(after, now: now)
    let postOutage = forecast.forecast(snapshot: history.snapshot(), current: current, calendar: calendar, now: now)
    check(returned == login && preOutage.learningDays == 12 && postOutage.learningDays == 12,
          "renewal preserves the profile and twelve learning days")
    let rows = buckets(history, series)
    check(rows.first(where: { $0.latest?.date == current.date })?.cycle.segmentStart == after[0].date,
          "first renewed sample opens a new segment even inside the same quota reset")
    check(history.snapshot().series == [series], "repeated outages consume no series")
    _ = history.login(provider: .claude, directory: directory, account: nil, signedIn: false, now: now)
    let other = history.login(provider: .claude, directory: directory,
                              account: QuotaAccount(account: account.account, subject: "different-org"),
                              signedIn: true, now: now.addingTimeInterval(1))!
    check(other.profile != returned?.profile && other.switchedAt == now.addingTimeInterval(1),
          "a verified organization change after an outage gets an isolated profile")
}

do {
    let directory = "/fixture/legacy-claude"
    let account = QuotaAccount(account: "fixture-account", subject: "fixture-org")
    let sharedWeek = weekly
    let scopedWeek = QuotaMeter(scope: .modelName("fable"), durationSeconds: 604_800)
    let first = UsageJSON.date("2026-12-16T08:00:00Z")!
    let fixedRun = first.addingTimeInterval(5 * 86_400)
    let anchor = first.addingTimeInterval(6 * 86_400)
    let fm = FileManager.default
    let markerName = "first-run-1.5.58.json"
    let backupName = "backup-pre-1.5.58"
    let fixture = root.appendingPathComponent("legacy-claude-split")
    let file = fixture.appendingPathComponent("manifest.json")
    let marker = fixture.appendingPathComponent(markerName)
    func open(_ path: URL, at time: Date = fixedRun, report: @escaping (String) -> Void = { _ in }) -> UsageQuotaHistory {
        UsageQuotaHistory(directory: path, clock: { time }, report: report)
    }
    func readHeader(_ path: URL) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as! [String: Any]
    }
    func writeHeader(_ header: [String: Any], _ path: URL) throws {
        try JSONSerialization.data(withJSONObject: header).write(to: path, options: .atomic)
    }
    try fm.createDirectory(at: fixture, withIntermediateDirectories: true)
    try JSONEncoder().encode(t).write(to: marker)
    var oldSeries: [QuotaSeries] = []
    var login: QuotaLogin?
    for index in 0..<5 {
        let history = open(fixture)
        let start = first.addingTimeInterval(Double(index) * 86_400)
        let activeLogin = history.login(provider: .claude, directory: directory, account: account, signedIn: true, now: start)!
        login = activeLogin
        let meters = index == 0 ? [session] : [session, sharedWeek, scopedWeek]
        for meter in meters {
            let series = QuotaSeries(provider: .claude, profile: activeLogin.profile, plan: "max", meter: meter, timeZoneID: utc)
            oldSeries.append(series)
            let reset = meter == session ? start.addingTimeInterval(10_800) : anchor
            history.ingest([observation(start, Double(index * 10), series, reset: reset),
                            observation(start.addingTimeInterval(900), Double(index * 10 + 3), series, reset: reset)],
                           now: fixedRun)
        }
        if index == 0 {
            for plan in ["lite", "plus", "pro"] {
                let series = QuotaSeries(provider: .codex, profile: profile, plan: plan, meter: weekly, timeZoneID: utc)
                history.ingest([observation(start, 12, series, reset: anchor)], now: fixedRun)
            }
        }
        if index < 4 {
            let cut = start.addingTimeInterval(960)
            _ = history.login(provider: .claude, directory: directory, account: nil, signedIn: false, now: cut)
            check(history.flush(), "persist the retired legacy samples")
            var header = try readHeader(file)
            var logins = header["logins"] as! [String: [String: Any]]
            logins[activeLogin.directory]?["generation"] = UUID().uuidString
            logins[activeLogin.directory]?["switchedAt"] = cut.timeIntervalSinceReferenceDate
            header["logins"] = logins
            try writeHeader(header, file)
        } else {
            check(history.flush(), "persist the five-profile V1 fixture at capacity")
        }
        history.cancelScheduledFlush()
    }
    var header = try readHeader(file)
    header["profileOwners"] = nil
    try writeHeader(header, file)
    try fm.removeItem(at: marker)
    let originalBytes = try Data(contentsOf: file)
    let original = open(fixture)
    let baseline = original.snapshot()
    check(baseline.series.count == 16, "legacy fixture starts at capacity without injecting an identifier")
    check(original.login(provider: .claude, directory: directory, account: nil, signedIn: true, now: fixedRun) != nil
          && original.snapshot().series == baseline.series, "legacy chains wait for current verified metadata")
    original.cancelScheduledFlush()
    func duplicate(_ name: String) throws -> URL {
        let path = root.appendingPathComponent(name)
        try fm.copyItem(at: fixture, to: path)
        return path
    }
    func verifyWithoutMerging(_ path: URL, at time: Date = fixedRun) {
        let history = open(path, at: time)
        _ = history.login(provider: .claude, directory: directory, account: account, signedIn: true, now: time)
        check(history.snapshot().series == baseline.series
              && !fm.fileExists(atPath: path.appendingPathComponent(backupName).path), "ineligible chains remain isolated")
    }
    let different = try duplicate("legacy-claude-different-identity")
    var conflict = header
    let profiles = oldSeries.reduce(into: [QuotaProfileID]()) { profiles, series in
        if profiles.last != series.profile { profiles.append(series.profile) }
    }
    let activeRecord = (header["logins"] as! [String: [String: Any]])[login!.directory]!
    let activeIdentity = activeRecord["identity"] as! String
    conflict["profileOwners"] = Dictionary(uniqueKeysWithValues: profiles.enumerated().map { index, profile in
        let identity = index.isMultiple(of: 2) ? activeIdentity : "fixture-different-identity"
        return (profile.rawValue, ["provider": "claude", "directory": login!.directory, "identity": identity])
    })
    try writeHeader(conflict, different.appendingPathComponent("manifest.json"))
    verifyWithoutMerging(different)

    let sticky = try duplicate("legacy-claude-current-conflict")
    let stickyFile = sticky.appendingPathComponent("manifest.json")
    var contradictory = header
    contradictory["profileOwners"] = [login!.profile.rawValue: [
        "provider": "claude", "directory": login!.directory, "identity": "conflicting-owner"]]
    try writeHeader(contradictory, stickyFile)
    for _ in 0..<2 {
        let history = open(sticky)
        _ = history.login(provider: .claude, directory: directory, account: account, signedIn: true, now: fixedRun)
        check(history.flush() && history.snapshot().series == baseline.series, "owner conflict survives save and restart")
        let persisted = try readHeader(stickyFile)["profileOwners"] as? [String: [String: Any]]
        check(persisted?[login!.profile.rawValue]?["identity"] as? String == "conflicting-owner",
              "a login never overwrites contradictory owner evidence")
    }

    // A valid weekly interval from the second profile reaches into the third, without another sample.
    for gap in [true, false] {
        let path = try duplicate(gap ? "legacy-gap-overlap" : "legacy-coverage-overlap")
        let weekSeries = oldSeries.first { $0.profile == profiles[1] && $0.meter == weekly }!
        let seriesID = try JSONDecoder().decode([Int: QuotaSeries].self, from:
            JSONSerialization.data(withJSONObject: header["series"]!)).first { $0.value == weekSeries }!.key
        var files = header["files"] as! [String: [String: Any]]
        let start = first.addingTimeInterval(86_400)
        let next = start.addingTimeInterval(86_400)
        let week = String(Int((start.timeIntervalSince1970 + 3 * 86_400) / 604_800))
        let shardURL = path.appendingPathComponent(files[week]!["name"] as! String)
        var disk = try readHeader(shardURL)
        var rows = disk["rows"] as! [[Any]]
        let cycle = rows.first { $0[0] as? Int == seriesID }![1] as! Int
        if gap {
            var gaps = disk["gaps"] as! [[String: Any]]
            gaps.append(["series": seriesID, "cycle": cycle, "start": start.timeIntervalSinceReferenceDate,
                         "end": next.timeIntervalSinceReferenceDate + 30, "debit": 1, "source": QuotaSource.api.rawValue,
                         "attribution": QuotaAttribution.live.rawValue, "localized": false,
                         "canLocalizeToHour": false, "imported": false])
            disk["gaps"] = gaps
        } else {
            rows.append([seriesID, cycle, next.timeIntervalSince1970, 0, 0, 60, 0, false])
            disk["rows"] = rows
        }
        try writeHeader(disk, shardURL)
        files[week]?["bytes"] = try Data(contentsOf: shardURL).count
        var modified = header
        modified["files"] = files
        try writeHeader(modified, path.appendingPathComponent("manifest.json"))
        var messages: [String] = []
        let history = open(path, report: { messages.append($0) })
        _ = history.login(provider: .claude, directory: directory, account: account, signedIn: true, now: fixedRun)
        check(messages.isEmpty && history.snapshot().series == baseline.series,
              gap ? "a gap crossing the cut blocks recovery" : "coverage without a sample crossing the cut blocks recovery")
    }

    let overlap = try duplicate("legacy-claude-overlap")
    let overlapping = open(overlap)
    let earlySession = oldSeries[0]
    let lateSample = first.addingTimeInterval(86_400 + 60)
    overlapping.ingest([observation(lateSample, 10, earlySession, reset: lateSample.addingTimeInterval(3600))], now: fixedRun)
    check(overlapping.flush(), "persist an overlapping profile")
    verifyWithoutMerging(overlap)

    let later = try duplicate("legacy-claude-after-first-fixed-run")
    let earlierFirstRun = first.addingTimeInterval(3600)
    try JSONEncoder().encode(earlierFirstRun).write(to: later.appendingPathComponent(markerName))
    verifyWithoutMerging(later, at: fixedRun.addingTimeInterval(3600))
    let persistedFirstRun = try JSONDecoder().decode(Date.self, from: Data(contentsOf: later.appendingPathComponent(markerName)))
    check(persistedFirstRun == earlierFirstRun, "restarts do not extend the bug window")

    let corrupted = try duplicate("legacy-claude-unreadable-manifest")
    let shardName = (header["files"] as! [String: [String: Any]]).values.first!["name"] as! String
    let shard = corrupted.appendingPathComponent(shardName)
    let originalShard = try Data(contentsOf: shard)
    let corruptHeader = corrupted.appendingPathComponent("manifest.json")
    let truncated = Data("{truncated".utf8)
    try truncated.write(to: corruptHeader)
    var reports: [String] = []
    let unreadable = open(corrupted, report: { reports.append($0) })
    check(unreadable.snapshot().series.isEmpty, "a truncated manifest loads no history")
    unreadable.ingest([observation(first, 12, codex, reset: anchor)], now: fixedRun)
    check(unreadable.snapshot().series.isEmpty && !unreadable.flush() && !unreadable.flush() && reports.count == 1,
          "blocked storage logs once, stays empty and refuses every save")
    let keptHeader = try Data(contentsOf: corruptHeader)
    let keptShard = try Data(contentsOf: shard)
    check(keptHeader == truncated && keptShard == originalShard, "unreadable manifest and referenced shard are preserved")

    let repaired = try duplicate("legacy-claude-repaired")
    let repairedFile = repaired.appendingPathComponent("manifest.json")
    let repairedMarker = repaired.appendingPathComponent(markerName)
    try fm.removeItem(at: repairedMarker)
    try truncated.write(to: repairedFile)
    _ = open(repaired, at: earlierFirstRun).snapshot()
    let recorded = try? JSONDecoder().decode(Date.self, from: Data(contentsOf: repairedMarker))
    try originalBytes.write(to: repairedFile)
    let restored = open(repaired)
    _ = restored.login(provider: .claude, directory: directory, account: account, signedIn: true, now: fixedRun)
    check(recorded == earlierFirstRun && restored.snapshot().series == baseline.series,
          "an unreadable first launch closes the migration window even after repair")

    let invalid = try duplicate("legacy-invalid-backup")
    let invalidBackup = invalid.appendingPathComponent(backupName)
    try fm.copyItem(at: fixture, to: invalidBackup)
    let damagedFile = invalidBackup.appendingPathComponent(shardName)
    let damaged = Data(repeating: 0x21, count: originalShard.count)
    try damaged.write(to: damagedFile)
    var warnings: [String] = []
    let blocked = open(invalid, report: { warnings.append($0) })
    for _ in 0..<2 {
        _ = blocked.login(provider: .claude, directory: directory, account: account, signedIn: true, now: fixedRun)
    }
    let preserved = try Data(contentsOf: damagedFile)
    check(blocked.snapshot().series == baseline.series && warnings.count == 1 && preserved == damaged,
          "a same-size corrupt backup shard blocks migration and logs only once")

    let incomplete = try duplicate("legacy-empty-backup-index")
    let folder = incomplete.appendingPathComponent(backupName)
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    let incompleteFile = folder.appendingPathComponent("manifest.json")
    var missingShards = header
    missingShards["files"] = [String: Any]()
    try writeHeader(missingShards, incompleteFile)
    let incompleteBytes = try Data(contentsOf: incompleteFile)
    var notices: [String] = []
    let unsafe = open(incomplete, report: { notices.append($0) })
    for _ in 0..<2 {
        _ = unsafe.login(provider: .claude, directory: directory, account: account, signedIn: true, now: fixedRun)
    }
    let untouched = try Data(contentsOf: incompleteFile)
    check(unsafe.snapshot().series == baseline.series && notices.count == 1 && incompleteBytes == untouched
          && !fm.fileExists(atPath: folder.appendingPathComponent(shardName).path),
          "a valid same-salt backup manifest omitting current shards blocks migration without replacement")

    let complete = try duplicate("legacy-complete-backup")
    try fm.copyItem(at: fixture, to: complete.appendingPathComponent(backupName))
    let reusable = open(complete)
    _ = reusable.login(provider: .claude, directory: directory, account: account, signedIn: true, now: fixedRun)
    check(reusable.snapshot().series.count == 6, "a complete pre-existing backup permits recovery")

    let collision = try duplicate("legacy-claude-occupied-backup")
    let occupied = collision.appendingPathComponent(backupName)
    try fm.createDirectory(at: occupied, withIntermediateDirectories: false)
    try Data("keep".utf8).write(to: occupied.appendingPathComponent("sentinel"))
    let occupiedStore = open(collision)
    _ = occupiedStore.login(provider: .claude, directory: directory, account: account, signedIn: true, now: fixedRun)
    check(occupiedStore.snapshot().series == baseline.series && fm.fileExists(atPath: occupied.appendingPathComponent("sentinel").path),
          "an existing incomplete backup is neither overwritten nor used")

    let recovered = open(fixture)
    check(recovered.login(provider: .claude, directory: directory, account: account, signedIn: true, now: fixedRun) == login,
          "the verified current profile remains active")
    let snapshot = recovered.snapshot()
    let range = first..<fixedRun.addingTimeInterval(1)
    let activeSession = oldSeries.first { $0.profile == login!.profile && $0.meter == session }!
    let rows = snapshot.buckets(for: activeSession, in: range)
    check(snapshot.series.count == 6 && snapshot.series.filter { $0.provider == .codex } == baseline.series.filter { $0.provider == .codex },
          "migration frees ten series and preserves the Codex meters")
    check(Set(rows.map(\.cycle)).count == 5 && rows.reduce(0) { $0 + $1.deltaHundredths } == 1500
          && rows.reduce(0) { $0 + $1.quietSeconds } == 0, "migration preserves the old tails and every coverage cut")
    let backup = fixture.appendingPathComponent(backupName)
    let backedUpHeader = try Data(contentsOf: backup.appendingPathComponent("manifest.json"))
    check(backedUpHeader == originalBytes, "back up the original manifest before migration")
    for entry in (header["files"] as! [String: [String: Any]]).values {
        let name = entry["name"] as! String
        let original = try Data(contentsOf: fixture.appendingPathComponent(name))
        let saved = try Data(contentsOf: backup.appendingPathComponent(name))
        check(saved == original, "copy every referenced shard before transforming it")
    }
    check(recovered.flush(), "persist the migration")
    let reloaded = open(fixture)
    _ = reloaded.login(provider: .claude, directory: directory, account: account, signedIn: true, now: fixedRun)
    let replay = reloaded.snapshot()
    let untouchedBackup = try Data(contentsOf: backup.appendingPathComponent("manifest.json"))
    check(replay.series == snapshot.series && replay.buckets(for: activeSession, in: range) == rows
          && !reloaded.hasScheduledFlush && untouchedBackup == originalBytes, "repeat login and load are idempotent")
}

do {
    let history = store("stop-cancels-flush")
    history.ingest([observation(t, 1), observation(date(10), 2)], now: date(10))
    _ = buckets(history)  // waits for the ingest
    check(history.hasScheduledFlush, "an ingest schedules a delayed flush")
    history.cancelScheduledFlush()
    check(!history.hasScheduledFlush, "stopping usage cancels the delayed flush and its retries")
    check(history.flush() && buckets(store("stop-cancels-flush")).first?.deltaHundredths == 100,
          "rows kept in memory are still written by the next flush")
}

try checkArchiveAccounts()
print("Usage history checks passed (\(assertions) assertions).")
