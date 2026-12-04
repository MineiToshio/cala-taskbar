import Foundation

private struct Cohort: Hashable, Comparable {
    let source: String
    let provider: String
    let duration: Int
    let checkpoint: String

    init(_ source: SourceKind, _ provider: UsageProvider, _ duration: Int, _ checkpoint: String) {
        self.source = source.rawValue
        self.provider = provider.rawValue
        self.duration = duration
        self.checkpoint = checkpoint
    }

    var name: String { "\(source) / \(provider) / \(duration == short ? "5h" : "7d") / \(checkpoint)" }
    static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.source, lhs.provider, lhs.duration, order(lhs.checkpoint)) < (rhs.source, rhs.provider, rhs.duration, order(rhs.checkpoint))
    }
    private static func order(_ checkpoint: String) -> Int { Int(checkpoint.dropLast()) ?? 100 }
}

private func num(_ value: Double?, digits: Int = 2) -> String {
    guard let value else { return "—" }
    return String(format: "%.*f", locale: Locale(identifier: "en_US_POSIX"), digits, value)
}

private func ratio(_ n: Int, _ d: Int) -> String {
    "\(n)/\(d)"
}

private func mean(_ values: [Double]) -> Double? {
    values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
}

private struct Weighted {
    let value: Double?
    let n: Int
    let cycles: Int
    let weeks: Int

    var cell: String { value == nil ? "—" : "\(num(value)) [\(n)/\(cycles)/\(weeks)]" }

    init(_ rows: [ResultRow], value: (ResultRow) -> Double?) {
        let values = rows.compactMap { row in value(row).map { (row, $0) } }
        n = values.count
        let grouped = Dictionary(grouping: values, by: { $0.0.cycleID })
        cycles = grouped.count
        var weekMeans: [Date: [Double]] = [:]
        for cycle in grouped.keys.sorted() {
            let group = grouped[cycle]!
            let row = group[0].0
            let calendar = replayCalendar(row.timeZoneID)
            let week = calendar.dateInterval(of: .weekOfYear, for: row.reset.addingTimeInterval(-1))!.start
            weekMeans[week, default: []].append(mean(group.map(\.1))!)
        }
        weeks = weekMeans.count
        self.value = mean(weekMeans.keys.sorted().compactMap { mean(weekMeans[$0]!) })
    }
}

func distance(_ a: ClosedRange<Date>, _ b: ClosedRange<Date>) -> Double {
    max(0, a.lowerBound.timeIntervalSince(b.upperBound), b.lowerBound.timeIntervalSince(a.upperBound)) / 3_600
}

func target(_ row: ResultRow) -> ClosedRange<Date>? {
    if row.labelKind == .approximateNoHit { return row.reset...row.reset }
    guard let start = row.hitLo, let end = row.hitHi, start <= end else { return nil }
    return start...end
}

private func pointError(_ row: ResultRow, visible: Bool) -> Double? {
    guard !visible || row.result.visibleETA, let eta = row.result.nominalETA, let actual = target(row) else { return nil }
    return distance(eta...eta, actual)
}

private func interval(_ row: ResultRow) -> ClosedRange<Date>? {
    guard let start = row.result.etaRangeStart, let end = row.result.etaRangeEnd, start <= end else { return nil }
    return start...end
}

private func rangeError(_ row: ResultRow, visible: Bool) -> Double? {
    guard !visible || row.result.visibleRange, let predicted = interval(row), let actual = target(row) else { return nil }
    return distance(predicted, actual)
}

private func warningMetrics(_ rows: [ResultRow]) -> String {
    let warnings = rows.filter(\.result.visualWarning)
    let hits = rows.filter { $0.labelKind == .hit }
    let trueWarnings = warnings.filter { $0.labelKind == .hit }.count
    let falseWarnings = warnings.filter { $0.labelKind == .approximateNoHit }
    let noHits = rows.filter { $0.labelKind == .approximateNoHit }
    let falseTight = falseWarnings.filter(\.tightTerminal)
    let ranges = rows.filter(\.result.visibleRange)
    return [
        "\(rows.count)", "\(hits.count)", "\(Set(rows.map(\.cycleID)).count)",
        ratio(trueWarnings, warnings.count), ratio(trueWarnings, hits.count),
        ratio(hits.count - trueWarnings, hits.count),
        ratio(Set(falseWarnings.map(\.cycleID)).count, Set(noHits.map(\.cycleID)).count),
        ratio(Set(falseTight.map(\.cycleID)).count, Set(noHits.filter(\.tightTerminal).map(\.cycleID)).count),
        ratio(noHits.filter { $0.terminalResetInferred == true }.count, noHits.count),
        ratio(rows.count - rows.filter { $0.result.expectedUsed != nil }.count, rows.count),
        ratio(rows.count - rows.filter(\.result.visibleETA).count, rows.count),
        ratio(rows.count - ranges.count, rows.count),
        ratio(rows.filter { $0.result.presentation == "insufficient" }.count, rows.count),
        ratio(rows.filter(\.result.predictiveEligible).count, rows.count)
    ].joined(separator: " | ")
}

private func errorMetrics(_ rows: [ResultRow]) -> String {
    let hits = rows.filter { $0.labelKind == .hit }
    let noHits = rows.filter { $0.labelKind == .approximateNoHit }
    let mae = Weighted(rows) { row in
        guard let value = row.result.expectedUsed, let actual = row.finalUsed else { return nil }
        return abs(value - actual)
    }
    let hitPoint = Weighted(hits) { pointError($0, visible: true) }
    let noHitPoint = Weighted(noHits) { pointError($0, visible: true) }
    let hitRange = Weighted(hits) { rangeError($0, visible: true) }
    let noHitRange = Weighted(noHits) { rangeError($0, visible: true) }
    let rangeCoverage = ratio(hits.filter(\.result.visibleRange).count, hits.count)
    let intersections = ratio(hits.compactMap { rangeError($0, visible: true) }.filter { $0 == 0 }.count, hitRange.n)
    let width = Weighted(rows.filter(\.result.visibleRange)) { interval($0).map { $0.upperBound.timeIntervalSince($0.lowerBound) / 3_600 } }
    let internalPoint = Weighted(rows) { pointError($0, visible: false) }
    let conservative = Weighted(rows) {
        guard let date = $0.result.conservativeETA, let actual = target($0) else { return nil }
        return distance(date...date, actual)
    }
    let internalRange = Weighted(rows) { rangeError($0, visible: false) }
    return [mae.cell, hitPoint.cell, noHitPoint.cell, hitRange.cell, noHitRange.cell, rangeCoverage, intersections, width.cell,
            internalPoint.cell, conservative.cell, internalRange.cell].joined(separator: " | ")
}

private func brierMetrics(_ rows: [ResultRow]) -> String {
    let issued = rows.filter { $0.result.probability != nil }
    let groups = Dictionary(grouping: issued) { $0.result.confidence ?? "v1" }
    return groups.keys.sorted().map { key in
        let selected = groups[key]!
        let score = Weighted(selected) {
            let error = $0.result.probability! - ($0.labelKind == .hit ? 1 : 0)
            return error * error
        }
        return "\(key) \(score.cell) (\(ratio(selected.count, rows.count)))"
    }.joined(separator: ", ").ifEmpty("— (0/\(rows.count))")
}

private extension String {
    func ifEmpty(_ replacement: String) -> String { isEmpty ? replacement : self }
}

private func signalMetrics(_ rows: [ResultRow]) -> String {
    let groups = Dictionary(grouping: rows, by: \.result.presentation)
    return groups.keys.sorted().map { key in
        let group = groups[key]!
        let falseCycles = Set(group.filter { $0.result.visualWarning && $0.labelKind == .approximateNoHit }.map(\.cycleID))
        return "\(key) \(group.count) (\(falseCycles.count) false cycles)"
    }.joined(separator: ", ") + ", quickWarning flag \(rows.filter { $0.result.quickWarning == true }.count)"
}

private func nearReset(_ rows: [ResultRow]) -> String {
    var inside = 0
    var outside = 0
    var unclear = 0
    for row in rows where row.result.presentation == "nearReset" {
        let start = row.reset.addingTimeInterval(row.durationSeconds == short ? -900 : -3_600)
        if row.labelKind == .approximateNoHit { outside += 1 }
        else if let low = row.hitLo, low >= start { inside += 1 }
        else if let high = row.hitHi, high < start { outside += 1 }
        else { unclear += 1 }
    }
    return "\(inside)/\(outside)/\(unclear)"
}

func report(work: String, baselineHash: String, newStatus: String) throws {
    let dir = URL(fileURLWithPath: work, isDirectory: true)
    let old = try readLines(dir.appendingPathComponent("old.ndjson").path).map(ResultRow.decode)
    let new = try readLines(dir.appendingPathComponent("new.ndjson").path).map(ResultRow.decode)
    if !old.isEmpty && !new.isEmpty {
        guard old.count == new.count, zip(old, new).allSatisfy({ $0.originID == $1.originID && $0.result.inventory == $1.result.inventory }) else {
            throw BacktestError.invalid("Old and new adapters did not reproduce the same origin/evidence inventory.")
        }
    }
    let coverage = try wireDecoder().decode([Coverage].self, from: Data(contentsOf: dir.appendingPathComponent("coverage.json")))
    print("Cala · comparación as-of · anterior \(baselineHash)")
    print("Nuevo: \(newStatus)")
    print(try String(contentsOf: dir.appendingPathComponent("notes.txt"), encoding: .utf8))
    print("Cohorts are source-specific. Matching Codex cycles can appear once per source. No cross-source total is calculated.")
    print("Checkpoint coverage · compat = first fresh local-day reading for weekly or first reading per short cycle")
    print("Source / provider / window / checkpoint | Scored / candidates | Exclusions")
    let cohorts = Dictionary(grouping: coverage) { Cohort($0.source, $0.provider, $0.duration, $0.checkpoint) }
    for cohort in cohorts.keys.sorted() {
        let group = cohorts[cohort]!
        let counts = Dictionary(grouping: group, by: \.reason).mapValues(\.count)
        let excluded = counts.keys.filter { $0 != "scored" }.sorted().map { "\($0) \(counts[$0]!)" }
        print("\(cohort.name) | \(ratio(counts["scored", default: 0], group.count)) | \(excluded.joined(separator: ", ").ifEmpty("—"))")
    }

    func rowsByCohort(_ rows: [ResultRow]) -> [Cohort: [ResultRow]] {
        Dictionary(grouping: rows.filter { $0.labelKind != .frozen }) { Cohort($0.sourceKind, $0.provider, $0.durationSeconds, $0.checkpoint) }
    }
    let before = rowsByCohort(old)
    let after = rowsByCohort(new)
    let all = [("anterior", before), ("nuevo", after)]
    let scoredCohorts = Set(before.keys).union(after.keys).sorted()

    print("\nAvisos y cobertura · abstención de aviso = línea insuficiente · cuota agotada al origen se excluye")
    print("Cohorte | Modelo | N | Hits | Ciclos | Precisión | Recall | Avisos perdidos/hits | Ciclos falsos/no-hit | Ciclos falsos/no-hit ≤1m | Terminal inferido/no-hit | Abst. uso | Abst. ETA | Abst. rango | Abst. aviso | Predictiva/N")
    for cohort in scoredCohorts {
        for (model, group) in all {
            guard let rows = group[cohort] else { continue }
            print("\(cohort.name) | \(model) | \(warningMetrics(rows))")
        }
    }
    print("\nErrores en h excepto MAE en pp · [orígenes/ciclos/semanas] · media por ciclo y luego por semana")
    print("Cohorte | Modelo | MAE | ETA vs hit | ETA vs reset | Rango vs hit | Rango vs reset | Rango/hits | Intersecciones/rangos puntuables | Ancho | ETA interna | Conservadora interna | Rango interno")
    for cohort in scoredCohorts {
        for (model, group) in all {
            guard let rows = group[cohort] else { continue }
            print("\(cohort.name) | \(model) | \(errorMetrics(rows))")
        }
    }

    print("\nSeñales · Brier por confianza y cobertura · cerca del reset con bracket dentro/fuera/indeterminado")
    print("Cohorte | Modelo | Presentación (N) y falsos por clase | Brier | Cerca del reset")
    for cohort in scoredCohorts {
        for (model, group) in all {
            guard let rows = group[cohort] else { continue }
            print("\(cohort.name) | \(model) | \(signalMetrics(rows)) | \(brierMetrics(rows)) | \(nearReset(rows))")
        }
    }
    if !old.isEmpty && !new.isEmpty {
        print("\nETA visible pareada en h · ambas versiones publican fecha · [orígenes/ciclos/semanas]")
        print("Cohorte | Anterior vs hit | Nuevo vs hit | Anterior vs reset | Nuevo vs reset")
        for cohort in before.keys.sorted() {
            let pairs = zip(before[cohort]!, after[cohort] ?? []).filter { $0.result.visibleETA && $1.result.visibleETA }
            let cells = [pairs.map(\.0), pairs.map(\.1)]
            let hits = cells.map { Weighted($0.filter { $0.labelKind == .hit }) { pointError($0, visible: true) }.cell }
            let resets = cells.map { Weighted($0.filter { $0.labelKind == .approximateNoHit }) { pointError($0, visible: true) }.cell }
            print(([cohort.name] + hits + resets).joined(separator: " | "))
        }
    }
    print("\nCasos congelados · fuera del scoring · margen nominal en h")
    print("Medidor | Modelo | Saldo actual | Pronóstico usado | Presentación | Línea | Detalle | Tono | ETA nominal | Rango | Margen | Aviso visual | Predictiva")
    let frozen = (old + new).filter { $0.labelKind == .frozen }.sorted {
        ($0.originID, $0.result.modelVersion) < ($1.originID, $1.result.modelVersion)
    }
    for row in frozen {
        let result = row.result
        let range = interval(row).map { "\(stamp($0.lowerBound))…\(stamp($0.upperBound))" } ?? "—"
        print([row.frozenName ?? "—", result.modelVersion == baselineHash ? "anterior" : result.modelVersion,
               "\(num(100 - row.currentUsed, digits: 0))%", num(result.expectedUsed), result.presentation,
               result.text ?? "—", result.detail ?? "—", result.tone ?? "—", result.nominalETA.map(stamp) ?? "—", range,
               num(result.nominalMarginSeconds.map { $0 / 3_600 }), String(result.visualWarning),
               String(result.predictiveEligible)].joined(separator: " | "))
    }
    print("\nSeries puntuadas · origen / plan / perfil / scope / ventana / zona")
    print("Serie | Modelo | Checkpoints | Compat.")
    for (model, rows) in [("anterior", old), ("nuevo", new)] where !rows.isEmpty {
        let scored = rows.filter { $0.labelKind != .frozen }
        let series = Dictionary(grouping: scored) { row in
            [row.sourceKind.rawValue, row.provider.rawValue, row.plan, row.profileAlias, row.scope,
             row.durationSeconds == short ? "5h" : "7d", row.timeZoneID].joined(separator: " / ")
        }
        for name in series.keys.sorted() {
            let group = series[name]!
            let compat = group.filter { $0.checkpoint == "compat" }.count
            print("\(name) | \(model) | \(group.count - compat) | \(compat)")
        }
        for source in [SourceKind.cala, .rollouts] {
            let group = scored.filter { $0.sourceKind == source }
            guard !group.isEmpty else { continue }
            let compat = group.filter { $0.checkpoint == "compat" }.count
            print("Scored origins: \(group.count - compat) checkpoints, \(compat) compat · \(model) / \(source.rawValue)")
        }
    }
}
