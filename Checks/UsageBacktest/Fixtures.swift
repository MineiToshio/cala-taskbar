import Foundation

private func require(_ condition: @autoclosure () -> Bool, _ description: String) throws {
    guard condition() else { throw BacktestError.invalid("Fixture failed: \(description)") }
}

private let fixtureStart = ISO8601DateFormatter().date(from: "2026-11-16T14:00:00Z")!

private func sample(_ hours: Double, used: Double, duration: Int = weekly, delay: Double = 0) -> ReplayObservation {
    let date = fixtureStart.addingTimeInterval(hours * 3_600)
    let series = QuotaSeries(provider: .codex, profile: QuotaProfileID(rawValue: "fixture"), plan: "plus",
                            meter: QuotaMeter(scope: .shared, durationSeconds: duration), timeZoneID: "America/Lima")
    let quota = QuotaObservation(series: series, date: date, used: used, reset: fixtureStart.addingTimeInterval(Double(duration)),
                                 source: .api, companion: .absent, bindingWeekly: .absent)
    return ReplayObservation(quota, availableAt: date.addingTimeInterval(delay))
}

private func runModel(_ model: any ForecastAdapter, rows: [ReplayObservation], at now: Date, current: ReplayObservation) -> Presentation {
    let (snapshot, inventory) = UsageQuotaHistory.backtestSnapshot(rows, cuts: [], now: now)
    let origin = Origin(id: 1, evidenceID: 1, sourceKind: .cala, cycleID: 1, cycleReset: current.reset,
                        checkpoint: "10%", now: now, current: current, label: CycleLabel(kind: .frozen))
    return model.run(snapshot: snapshot, inventory: inventory, current: current.quota, origin: origin)
}

func runFixtures(baselineFixture: String, version: String) throws {
    let small = [sample(0, used: 0), sample(1.0/3, used: 0.2), sample(2.0/3, used: 0.6), sample(1, used: 1)]
    let intense = [sample(0, used: 0), sample(0.25, used: 37), sample(0.5, used: 74), sample(35.0/60, used: 86)]
    let cut = small.last!.observedAt
    let future = sample(1.1, used: 60)
    let delayed = sample(0.9, used: 25, delay: 3_600)
    let (known, inventory) = UsageQuotaHistory.backtestSnapshot(small + [future, delayed], cuts: [], now: cut)
    let (expected, _) = UsageQuotaHistory.backtestSnapshot(small, cuts: [], now: cut)
    let series = small[0].series
    try require(inventory.admitted == 4, "availability is enforced for future timestamps and delayed observations")
    try require(known.buckets(for: series, in: fullRange) == expected.buckets(for: series, in: fullRange),
                "future endpoints contribute no bucket debit or exposure")

    let checkpointRows = [sample(16.8, used: 8), sample(42, used: 10, delay: 60), sample(41.7, used: 9),
                          sample(83.4, used: 15), sample(126, used: 20), sample(151.2, used: 30)]
    let terminal = sample(168 - 1.0/60, used: 34)
    let reset = terminal.reset
    let complete = reset.addingTimeInterval(3_600)
    let noHit = ReplaySeries(source: .cala, observations: checkpointRows + [terminal])
    var plan = ReplayPlan()
    plan.append(noHit, asOf: complete)
    let origins = plan.inputs.compactMap { if case .origin(let origin) = $0 { return origin }; return nil }
    let checkpoints = origins.filter { $0.checkpoint != "compat" }
    try require(checkpoints.map(\.checkpoint) == ["10%", "25%", "75%", "90%"], "geminate fixed checkpoints and stale exclusion")
    try require(checkpoints[1].current.used == 9, "a reading delivered after the checkpoint cannot replace the last available one")
    try require(checkpoints.allSatisfy { $0.label.kind == .approximateNoHit && $0.label.tight }, "one-minute terminal sensitivity")
    try require(plan.coverage.contains { $0.checkpoint == "50%" && $0.reason == "no fresh retained reading" },
                "missing checkpoint coverage")

    let inferredRows = [checkpointRows[0], terminal].map { ReplayObservation($0.quota, inferredReset: true) }
    let inferredSeries = ReplaySeries(source: .cala, observations: inferredRows)
    if case .resolved(let outcome) = label(cycles(inferredRows)[0], next: nil, series: inferredSeries, asOf: complete) {
        try require(outcome.terminalResetInferred == true && outcome.tight, "observed API terminal with a repeated inferred anchor")
    } else { throw BacktestError.invalid("Fixture failed: corroborated Cala terminal") }
    let lone = Array(inferredRows.suffix(1))
    if case .resolved = label(cycles(lone)[0], next: nil, series: inferredSeries, asOf: complete) {
        throw BacktestError.invalid("Fixture failed: uncorroborated Cala terminal")
    }

    let early = [sample(110, used: 94), sample(120, used: 100)]
    let late = [sample(167.9, used: 94), sample(167.99, used: 100)]
    for (rows, distanceToReset) in [(early, 48.0), (late, 0.01)] {
        let series = ReplaySeries(source: .cala, observations: rows)
        let cycle = cycles(rows)[0]
        guard case .resolved(let outcome) = label(cycle, next: nil, series: series, asOf: complete) else {
            throw BacktestError.invalid("Fixture failed: hit label")
        }
        let hit = outcome.hitLo!...outcome.hitHi!
        try require(abs(reset.timeIntervalSince(hit.upperBound) / 3_600 - distanceToReset) < 0.000_001, "early vs near-reset hit")
        try require(distance(hit, hit) == 0 && abs(distance(reset...reset, hit) - distanceToReset) < 0.000_001,
                    "bracket intersection and error in hours")
        if case .resolved = label(cycle, next: nil, series: series, asOf: reset.addingTimeInterval(-1)) {
            throw BacktestError.invalid("Fixture failed: still-open cycle entered scoring")
        }
    }
    let compacted = ReplaySeries(source: .cala, observations: [early[0], sample(122, used: 100)],
                                 hits: [ObservedHit(date: early[1].observedAt, reset: reset, segmentStart: early[0].observedAt)])
    if case .resolved(let outcome) = label(cycles(compacted.observations)[0], next: nil, series: compacted, asOf: complete) {
        try require(outcome.hitHi == early[1].observedAt, "firstHit tightens the label after compaction")
    } else { throw BacktestError.invalid("Fixture failed: compacted hit label") }

    // Frozen ABI row exercises the reporting path even after the old UI leaves the checkout.
    let fixture = try ResultRow.decode(Data(contentsOf: URL(fileURLWithPath: baselineFixture)))
    try require(fixture.schemaVersion == 1 && fixture.result.visualWarning && fixture.result.legacyHighUse == true
                && fixture.labelKind == .approximateNoHit && target(fixture) == fixture.reset...fixture.reset,
                "NDJSON v1 false warning and reset reference")
    let roundTrip = try ResultRow.decode(fixture.encoded())
    try require(roundTrip.result.text == "Uso alto · podría agotarse antes del reinicio" && !roundTrip.result.visibleETA,
                "NDJSON v1 retains production text and ETA abstention")
    if let model = availableAdapter("baseline", baselineHash: version) {
        let littleUse = runModel(model, rows: small, at: cut, current: small.last!)
        try require(littleUse.presentation == "remaining" && littleUse.text?.contains("estimación rápida") == true,
                    "little use renders the old quick balance")
        let tooEarly = runModel(model, rows: small, at: small[1].observedAt, current: small[1])
        try require(tooEarly.presentation == "insufficient" && !tooEarly.visualWarning, "warm-up abstention")
        let current = small.last!
        let origin = Origin(id: 1, evidenceID: 1, sourceKind: .cala, cycleID: 1, cycleReset: current.reset,
                            checkpoint: "10%", now: cut, current: current, label: CycleLabel(kind: .frozen))
        let window = UsageWindow(id: "meter", title: "", used: current.used, resetsAt: current.reset, durationMinutes: 10_080)
        let provisional = ForecastResult(expectedUsed: 91, exhaustProbability: nil, eta: nil, etaRange: nil,
                                         readiness: .provisional, hitWeeks: 0, effectiveWeeks: 0)
        let highUse = model.present(provisional, inventory: inventory, current: current.quota, origin: origin, window: window)
        try require(highUse.text == fixture.result.text && highUse.legacyHighUse == true && highUse.visualWarning
                    && !highUse.predictiveEligible, "v1 frozen text matches the production provisional warning")
        let peak = runModel(model, rows: intense, at: intense.last!.observedAt, current: intense.last!)
        try require(peak.quickWarning == true && peak.text == "Podrías agotar la cuota antes del reinicio"
                    && peak.visualWarning && !peak.predictiveEligible && !peak.visibleETA, "quick warning vs threshold")
    }
    if let model = availableAdapter("new", baselineHash: version) {
        let littleUse = runModel(model, rows: small, at: cut, current: small.last!)
        try require(littleUse.presentation == "remaining" && littleUse.confidence == "initial", "new quick balance")
        let peak = runModel(model, rows: intense, at: intense.last!.observedAt, current: intense.last!)
        try require(!peak.visualWarning && !peak.predictiveEligible && !peak.visibleETA, "brief peak cannot publish a date")
    }
    print("PASS as-of exposure, checkpoints, approximate labels, early/late hits, brackets and the v1 NDJSON contract")
}
