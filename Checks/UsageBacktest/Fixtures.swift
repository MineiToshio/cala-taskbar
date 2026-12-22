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
    try checkSummaryCohortOrder()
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

    func provisional(_ minutes: Double, used: Double) -> ReplayObservation {
        let reading = sample(minutes / 60, used: used, duration: short).quota
        return ReplayObservation(QuotaObservation(series: reading.series, date: reading.date, used: used,
                                                   reset: reading.reset, source: .rollout, attribution: .provisional))
    }
    let firstAPI = sample(40.0 / 60, used: 10, duration: short)
    let lastAPI = sample(50.0 / 60, used: 14, duration: short)
    let mixedReadings = [provisional(25, used: 1), provisional(29, used: 2), provisional(34, used: 7),
                         firstAPI, provisional(45, used: 95), provisional(50, used: 96), lastAPI]
    let (mixed, _) = UsageQuotaHistory.backtestSnapshot(mixedReadings, cuts: [], now: lastAPI.observedAt)
    let (liveOnly, _) = UsageQuotaHistory.backtestSnapshot([firstAPI, lastAPI], cuts: [], now: lastAPI.observedAt)
    let mixedRows = mixed.buckets(for: firstAPI.series, in: fullRange)
    let apiRows = mixedRows.filter { !$0.flags.contains(.provisional) }
    try require(apiRows == Array(liveOnly.buckets(for: firstAPI.series, in: fullRange))
                && apiRows.count == 1 && apiRows.first?.coveredSeconds == 600 && apiRows.first?.deltaHundredths == 400,
                "API–provisional–API retains the complete direct API pair")
    let importRows = mixedRows.filter { $0.flags.contains(.provisional) }
    try require(importRows.count == 1 && importRows.first?.start == fixtureStart
                && importRows.first?.coveredSeconds == 300 && importRows.first?.deltaHundredths == 200
                && importRows.first?.latest?.date == fixtureStart.addingTimeInterval(29 * 60),
                "the imported endpoint bounds earlier exposure, and the first live bucket takes precedence")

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
                && fixture.labelKind == .approximateNoHit && target(fixture) == nil,
                "NDJSON v1 approximate no-hit does not supply an observed exhaustion time")
    let origin = Origin(id: 1, evidenceID: 1, sourceKind: .cala, cycleID: 1, cycleReset: reset,
                        checkpoint: "25%", now: cut, current: small.last!,
                        label: CycleLabel(kind: .approximateNoHit, finalUsed: 97, terminalAt: reset.addingTimeInterval(-1_200)))
    let row = ResultRow(origin, fixture.result)
    let projection = reset.addingTimeInterval(-300)
    let earlier = reset.addingTimeInterval(-1_800)
    try require(nearOutcome(row) == .terminal && target(row) == nil
                && terminalRelation(row, predicted: projection...projection) == "indeterminado tras terminal"
                && terminalRelation(row, predicted: earlier...earlier) == "descartado por terminal",
                "I10 terminal at −20 min cannot disprove a forecast at −5 min")
    let bandCases: [(Double, Double, NearOutcome)] = [(3_590, 300, .within), (4_000, 300, .straddles), (8_000, 4_000, .outside)]
    for (lowMargin, highMargin, expected) in bandCases {
        let hit = Origin(id: origin.id, evidenceID: origin.evidenceID, sourceKind: origin.sourceKind, cycleID: origin.cycleID,
                         cycleReset: reset, checkpoint: origin.checkpoint, now: origin.now, current: origin.current,
                     label: CycleLabel(kind: .hit, finalUsed: 100, hitLo: reset.addingTimeInterval(-lowMargin),
                                       hitHi: reset.addingTimeInterval(-highMargin)))
        try require(nearOutcome(ResultRow(hit, fixture.result)) == expected, "I10 near-reset bracket class")
    }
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
        let legacyMargins: [Double] = [900, 48 * 3_600]
        for margin in legacyMargins {
            let date = reset.addingTimeInterval(-margin)
            let learned = ForecastResult(expectedUsed: 100, exhaustProbability: 0.9, eta: date, etaRange: date...date,
                                         readiness: .likely, hitWeeks: 4, effectiveWeeks: 4)
            let visible = model.present(learned, inventory: inventory, current: current.quota, origin: origin, window: window)
            try require(visible.presentation == "legacyETA" && visible.text?.hasPrefix("Probablemente se agote ") == true
                        && visible.visualWarning && visible.nominalETA == date, "old learned card on either side of the near-reset band")
        }
    }
    if let model = availableAdapter("new", baselineHash: version) {
        let littleUse = runModel(model, rows: small, at: cut, current: small.last!)
        try require(littleUse.presentation == "remaining" && littleUse.confidence == "initial"
                    && littleUse.text?.contains("restante al reinicio · estimación rápida") == true
                    && !littleUse.predictiveEligible, "new quick balance and text")
        let peak = runModel(model, rows: intense, at: intense.last!.observedAt, current: intense.last!)
        try require(peak.presentation == "insufficient" && peak.text == "Aún no hay datos suficientes"
                    && !peak.visualWarning && !peak.predictiveEligible && !peak.visibleETA, "brief peak cannot publish a date")
        #if BACKTEST_NEW
        let window = UsageWindow(id: "meter", title: "", used: origin.current.used, resetsAt: reset, durationMinutes: 10_080)
        let datedCases: [(Double, Double, ForecastDisplay)] = [(900, 0.25, .nearReset), (48 * 3_600, 5, .range), (48 * 3_600, 2, .point)]
        for (margin, width, expected) in datedCases {
            let date = reset.addingTimeInterval(-margin)
            let end = date.addingTimeInterval(width * 1_800)
            let start = date.addingTimeInterval(-width * 1_800)
            let timing = ForecastTiming(reset: reset, nominal: .init(date: date, secondsBeforeReset: margin),
                                        conservative: nil, range: start...end, rangeSource: .historicalPaths,
                                        earliestScenarioCrossing: start)
            let decision = UsageForecast.presentation(timing: timing, short: false, risk: .material,
                                                      rangeEligible: true, pointEligible: true)
            let result = ForecastResult(expectedUsed: 100, exhaustProbability: 0.9, eta: date, etaRange: start...end,
                                        readiness: .likely, hitWeeks: 4, effectiveWeeks: 4,
                                        confidence: .learned, display: decision.display, timing: timing, usedPathCount: 24)
            let card = model.present(result, inventory: inventory, current: origin.current.quota, origin: origin, window: window)
            let text = card.text ?? ""
            try require(decision.display == expected && card.presentation == String(describing: expected) && text.contains("antes"),
                        "new dated text for near-reset vs days-early exhaustion")
            try require(card.visibleRange == (expected == .range) && card.visibleETA == (expected != .range)
                        && card.visualWarning == (expected != .nearReset), "new dated coverage and risk")
            var undated = result
            undated.display = .riskWithoutTime
            undated.timeHold = .wideRange
            let warning = model.present(undated, inventory: inventory, current: origin.current.quota, origin: origin, window: window)
            try require(warning.presentation == "riskWithoutTime" && warning.text?.contains("agot") == true
                        && !warning.visibleETA && warning.visualWarning && warning.timeHold == "wideRange",
                        "B3 undated risk retains the warning and discloses the guard")
        }
        #endif
    }
    print("PASS as-of exposure, checkpoints, approximate labels, early/late hits, brackets, UI and the v1 NDJSON contract")
}
