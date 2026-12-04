import Foundation

private let checkpoints = [10, 25, 50, 75, 90]

func replayCalendar(_ zone: String) -> Calendar {
    var calendar = Calendar(identifier: .iso8601)
    calendar.timeZone = TimeZone(identifier: zone) ?? .gmt
    return calendar
}

func preferred(_ lhs: ReplayObservation, over rhs: ReplayObservation) -> Bool {
    (lhs.source.rawValue, lhs.attribution.rawValue, !lhs.inferredReset ? 1 : 0, -lhs.resetKind.rawValue, lhs.used, lhs.reset)
        > (rhs.source.rawValue, rhs.attribution.rawValue, !rhs.inferredReset ? 1 : 0, -rhs.resetKind.rawValue, rhs.used, rhs.reset)
}

func retained(_ observations: [ReplayObservation], at cutoff: Date) -> [ReplayObservation] {
    // Select precedence only among observations already available at the requested cutoff.
    var byDate: [Date: ReplayObservation] = [:]
    for row in observations where row.availableAt <= cutoff && row.observedAt <= cutoff {
        if let current = byDate[row.observedAt], !preferred(row, over: current) { continue }
        byDate[row.observedAt] = row
    }
    return byDate.values.sorted { $0.observedAt < $1.observedAt }
}

struct CycleEvidence {
    let reset: Date
    var rows: [ReplayObservation]
    var anchorExplicit: Bool

    var start: Date { rows[0].observedAt }
    var duration: Int { rows[0].durationSeconds }
    var scheduledStart: Date { reset.addingTimeInterval(-Double(duration)) }
}

func cycles(_ rows: [ReplayObservation]) -> [CycleEvidence] {
    var groups: [CycleEvidence] = []
    for row in rows {
        let explicit = !row.inferredReset && row.resetKind == .explicit
        let index = groups.lastIndex { cycle in
            if row.reset == cycle.reset { return true }
            let tolerance = (row.resetKind == .calculated && !row.inferredReset) ? 2.0 : QuotaObservation.explicitResetJitter
            return row.observedAt < cycle.reset && abs(row.reset.timeIntervalSince(cycle.reset)) <= tolerance
        }
        if let index {
            groups[index].rows.append(row)
            groups[index].anchorExplicit = groups[index].anchorExplicit || explicit
        } else {
            groups.append(CycleEvidence(reset: row.reset, rows: [row], anchorExplicit: explicit))
        }
    }
    return groups
}

enum LabeledCycle {
    case resolved(CycleLabel)
    case excluded(String)
}

func label(_ cycle: CycleEvidence, next: CycleEvidence?, series: ReplaySeries, asOf: Date) -> LabeledCycle {
    let reset = cycle.reset
    guard reset <= asOf else { return .excluded("open cycle") }
    if let next, next.start < cycle.rows.last!.observedAt { return .excluded("interleaved reset anchors") }
    if let next, next.start < reset { return .excluded("superseded reset") }

    var high = 0.0
    var releasedAt = Date.distantPast
    for row in cycle.rows {
        if row.used < high - 1 { return .excluded("counter discontinuity") }
        if row.availableAt < releasedAt { return .excluded("out-of-order availability") }
        high = max(high, row.used)
        releasedAt = row.availableAt
    }
    let rows = cycle.rows.filter { $0.observedAt >= cycle.scheduledStart && $0.observedAt < reset }
    guard let terminal = rows.last else { return .excluded("no in-cycle reading") }
    if series.cuts.contains(where: { $0.breaksQuiet && cycle.start < $0.date && $0.date <= terminal.observedAt }) {
        return .excluded("explicit discontinuity")
    }
    let gap = reset.timeIntervalSince(terminal.observedAt)
    let retainedHit = rows.first { $0.used == 100 }?.observedAt
    // firstHit is a terminal observation retained independently of the compacted training samples.
    let storedHit = series.hits.lazy.filter {
        QuotaObservation.sameCycle($0.reset, reset) && $0.date >= max(cycle.scheduledStart, $0.segmentStart) && $0.date < reset
    }.map(\.date).min()
    if let hit = [retainedHit, storedHit].compactMap({ $0 }).min() {
        if rows.contains(where: { $0.observedAt > hit && $0.used < 99 }) { return .excluded("counter discontinuity after hit") }
        let lower = rows.last { $0.observedAt < hit && $0.used < 100 }?.observedAt
        return .resolved(CycleLabel(kind: .hit, finalUsed: 100, hitLo: lower, hitHi: hit, tight: gap <= 60))
    }
    guard gap <= freshness(cycle.duration) else { return .excluded("no near-reset reading") }
    let explicit = cycle.anchorExplicit && terminal.resetKind == .explicit && !terminal.inferredReset
    // Cala compacted rows carry real terminal counters but omit the original reset provenance.
    // Require repeated live API evidence at the exact stored anchor before using it as a label.
    let inferred = series.source == .cala && terminal.inferredReset && terminal.source == .api
        && terminal.attribution == .live && terminal.reset == reset && rows.contains {
            $0.observedAt < terminal.observedAt && $0.source == .api && $0.attribution == .live && $0.reset == reset
        }
    guard explicit || inferred else { return .excluded("unconfirmed terminal reset anchor") }
    return .resolved(CycleLabel(kind: .approximateNoHit, finalUsed: terminal.used,
                                tight: gap <= 60, terminalResetInferred: inferred, terminalAt: terminal.observedAt))
}

struct Coverage: Codable {
    let source: SourceKind
    let provider: UsageProvider
    let duration: Int
    let checkpoint: String
    let reason: String
    let fresh: Bool
    let knownOutcome: Bool
}

struct OpenCheckpoint: Codable {
    let name: String
    let phase: String
    let asOf: Date
    let originID: Int?
}

struct ReplayPlan {
    var coverage: [Coverage] = []
    var inputs: [ReplayInput] = []
    var seriesCount = 0
    var originCount = 0
    var cycleCount = 0
    var open: [OpenCheckpoint] = []
    private var calaEvidence: [QuotaSeries: Evidence] = [:]

    mutating func append(_ series: ReplaySeries, asOf: Date) {
        let unique = retained(series.observations, at: asOf)
        guard let first = unique.first else { return }
        seriesCount += 1
        let evidenceID = seriesCount
        let evidence = Evidence(id: evidenceID, observations: series.observations, cuts: series.cuts)
        inputs.append(.evidence(evidence))
        if series.source == .cala { calaEvidence[first.series] = evidence }
        let cycles = cycles(unique)
        let calendar = replayCalendar(first.timeZoneID)
        for (index, cycle) in cycles.enumerated() {
            cycleCount += 1
            let cycleID = cycleCount
            let next = index + 1 < cycles.count ? cycles[index + 1] : nil
            let outcome = label(cycle, next: next, series: series, asOf: asOf)
            func targets(_ body: (String, Date) -> Void) {
                for percent in checkpoints {
                    body("\(percent)%", cycle.scheduledStart.addingTimeInterval(Double(cycle.duration * percent) / 100))
                }
                var days = Set<Date>()
                for reading in cycle.rows.sorted(by: { $0.availableAt < $1.availableAt }) {
                    let now = reading.availableAt
                    let day = cycle.duration == short ? cycle.reset : calendar.startOfDay(for: now)
                    guard now < cycle.reset, now.timeIntervalSince(reading.observedAt) <= freshness(cycle.duration),
                          days.insert(day).inserted else { continue }
                    body("compat", now)
                }
            }
            let candidates = series.observations.filter {
                QuotaObservation.sameCycle($0.reset, cycle.reset) && $0.observedAt >= cycle.scheduledStart
            }
            let cycleLabel: CycleLabel
            let outcomeReason: String
            switch outcome {
            case .resolved(let label):
                cycleLabel = label
                outcomeReason = "scored"
            case .excluded(let exclusion):
                cycleLabel = CycleLabel(kind: resetKind(at: asOf, reset: cycle.reset))
                outcomeReason = exclusion
            }
            targets { checkpoint, now in
                let current = now <= asOf ? freshReading(candidates, at: now, duration: cycle.duration) : nil
                let reason: String
                if let current, current.used < 100, cycleLabel.hitHi.map({ $0 <= now }) != true {
                    reason = outcomeReason
                    originCount += 1
                    inputs.append(.origin(Origin(id: originCount, evidenceID: evidenceID, sourceKind: series.source,
                                                 cycleID: cycleID, cycleReset: cycle.reset, checkpoint: checkpoint,
                                                 now: now, current: current, label: cycleLabel)))
                } else if current != nil { reason = "already exhausted" }
                else { reason = now > asOf ? "checkpoint after as-of" : "no fresh retained reading" }
                coverage.append(Coverage(source: series.source, provider: first.provider, duration: cycle.duration,
                                         checkpoint: checkpoint, reason: reason, fresh: current != nil,
                                         knownOutcome: cycleLabel.kind.scored))
            }
        }
    }

    mutating func appendFrozen(_ cases: [FrozenCase], asOf: Date) {
        for entry in cases {
            let activeWeekly = entry.current.durationSeconds == weekly && entry.current.scope == .shared
                && !entry.name.hasSuffix("/persistedAPI") && entry.current.reset > asOf
            if activeWeekly { appendOpenHistory(entry, asOf: asOf) }
            originCount += 1
            inputs.append(.origin(Origin(id: originCount, evidenceID: 0, sourceKind: .cala, cycleID: 0,
                                         cycleReset: entry.current.reset, checkpoint: "frozen", now: asOf,
                                         current: entry.current, label: CycleLabel(kind: .frozen),
                                         frozenSeriesID: entry.seriesID, frozenName: entry.name, window: entry.window)))
            if activeWeekly {
                open.append(OpenCheckpoint(name: entry.name, phase: "corte actual", asOf: asOf, originID: originCount))
            }
        }
    }

    private mutating func appendOpenHistory(_ entry: FrozenCase, asOf: Date) {
        let meter = entry.current
        let start = meter.reset.addingTimeInterval(-Double(meter.durationSeconds))
        let elapsed = max(0, asOf.timeIntervalSince(start))
        let evidence = calaEvidence[meter.series]
        let candidates = evidence?.observations.filter {
            $0.observedAt >= start && QuotaObservation.sameCycle($0.reset, meter.reset)
        } ?? []
        for percent in checkpoints {
            let now = start.addingTimeInterval(elapsed * Double(percent) / 100)
            let phase = "\(percent)% transcurrido"
            var id: Int?
            if let evidence, let current = freshReading(candidates, at: now, duration: meter.durationSeconds) {
                originCount += 1
                id = originCount
                inputs.append(.origin(Origin(id: originCount, evidenceID: evidence.id, sourceKind: .cala, cycleID: 0,
                                             cycleReset: meter.reset, checkpoint: phase, now: now,
                                             current: current, label: CycleLabel(kind: .open), frozenName: entry.name)))
            }
            open.append(OpenCheckpoint(name: entry.name, phase: phase, asOf: now, originID: id))
        }
    }
}

private func resetKind(at asOf: Date, reset: Date) -> LabelKind { reset > asOf ? .open : .unresolved }

private func freshReading(_ candidates: [ReplayObservation], at now: Date, duration: Int) -> ReplayObservation? {
    guard let current = retained(candidates, at: now).last, now < current.reset,
          now.timeIntervalSince(current.observedAt) <= freshness(duration) else { return nil }
    return current
}
