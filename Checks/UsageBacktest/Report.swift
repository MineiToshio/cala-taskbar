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
        (lhs.source, lhs.provider, lhs.duration, order(lhs.checkpoint), lhs.checkpoint)
            < (rhs.source, rhs.provider, rhs.duration, order(rhs.checkpoint), rhs.checkpoint)
    }
    private static func order(_ checkpoint: String) -> Int { Int(checkpoint.dropLast()) ?? 100 }
}

func checkSummaryCohortOrder() throws {
    let compat = Cohort(.cala, .codex, short, "compat")
    let phases = Cohort(.cala, .codex, short, "fases")
    guard compat < phases, !(phases < compat) else {
        throw BacktestError.invalid("Fixture failed: compat must sort before fases in the summary")
    }
}

private func num(_ value: Double?, digits: Int = 2) -> String {
    guard let value else { return "sin muestra" }
    return String(format: "%.*f", locale: Locale(identifier: "en_US_POSIX"), digits, value)
}

private func ratio(_ n: Int, _ d: Int) -> String {
    d == 0 ? "sin muestra" : "\(n)/\(d)"
}

private func mean(_ values: [Double]) -> Double? {
    values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
}

private struct Weighted {
    let value: Double?
    let n: Int
    let cycles: Int
    let weeks: Int

    var cell: String { value == nil ? "sin muestra" : "\(num(value)) [\(n)/\(cycles)/\(weeks)]" }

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
    guard row.labelKind == .hit, let start = row.hitLo, let end = row.hitHi, start <= end else { return nil }
    return start...end
}

private func visiblePoint(_ row: ResultRow) -> Date? {
    guard row.result.visibleETA else { return nil }
    return row.result.nominalETA ?? (row.result.nominalHitsAtReset == true ? row.result.forecastReset : nil)
}

private func pointError(_ row: ResultRow, visible: Bool) -> Double? {
    guard let eta = visible ? visiblePoint(row) : row.result.nominalETA, let actual = target(row) else { return nil }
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
    let mae = Weighted(rows, value: balanceError)
    let hitPoint = Weighted(hits) { pointError($0, visible: true) }
    let hitRange = Weighted(hits) { rangeError($0, visible: true) }
    let rangeCoverage = ratio(hits.filter(\.result.visibleRange).count, hits.count)
    let intersections = ratio(hits.compactMap { rangeError($0, visible: true) }.filter { $0 == 0 }.count, hitRange.n)
    let width = Weighted(rows.filter(\.result.visibleRange)) { interval($0).map { $0.upperBound.timeIntervalSince($0.lowerBound) / 3_600 } }
    let internalPoint = Weighted(rows) { pointError($0, visible: false) }
    let conservative = Weighted(rows) {
        guard let date = $0.result.conservativeETA, let actual = target($0) else { return nil }
        return distance(date...date, actual)
    }
    let internalRange = Weighted(rows) { rangeError($0, visible: false) }
    return [mae.cell, hitPoint.cell, hitRange.cell, rangeCoverage, intersections, width.cell,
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
    }.joined(separator: ", ").ifEmpty("sin muestra (probabilidad \(ratio(0, rows.count)))")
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

enum NearOutcome: String {
    case within = "dentro"
    case outside = "fuera"
    case straddles = "atraviesa"
    case terminal = "terminal incompleto"
    case unresolved = "sin resolver"
}

func nearOutcome(_ row: ResultRow) -> NearOutcome {
    let start = row.reset.addingTimeInterval(row.durationSeconds == short ? -900 : -3_600)
    if row.labelKind == .approximateNoHit { return .terminal }
    guard row.labelKind == .hit, let high = row.hitHi else { return .unresolved }
    if high < start { return .outside }
    guard let low = row.hitLo else { return .unresolved }
    return low >= start ? .within : .straddles
}

func terminalRelation(_ row: ResultRow, predicted: ClosedRange<Date>) -> String? {
    guard row.labelKind == .approximateNoHit, let terminal = row.terminalAt else { return nil }
    return predicted.upperBound <= terminal ? "descartado por terminal" : "indeterminado tras terminal"
}

private func nearResetMetrics(_ rows: [ResultRow]) -> String {
    var labels: [NearOutcome: Int] = [:]
    var flags: [NearOutcome: Int] = [:]
    var terminalChecks: [String: Int] = [:]
    for row in rows {
        let outcome = nearOutcome(row)
        labels[outcome, default: 0] += 1
        if row.result.presentation == "nearReset" { flags[outcome, default: 0] += 1 }
        let prediction = row.result.visibleRange ? interval(row) : visiblePoint(row).map { $0...$0 }
        if let prediction, let relation = terminalRelation(row, predicted: prediction) {
            terminalChecks[relation, default: 0] += 1
        }
    }
    let order: [NearOutcome] = [.within, .outside, .straddles, .terminal, .unresolved]
    let notified = flags.values.reduce(0, +)
    let truePositive = flags[.within, default: 0]
    let known = labels[.within, default: 0]
    let ambiguous = [.straddles, .terminal, .unresolved].reduce(0) { $0 + labels[$1, default: 0] }
    let ambiguousFlags = notified - truePositive - flags[.outside, default: 0]
    let precision = bounds(truePositive, notified, truePositive + ambiguousFlags, notified)
    let recall = bounds(truePositive, known + ambiguous - ambiguousFlags, truePositive + ambiguousFlags, known + ambiguousFlags)
    let counts = order.map { ratio(flags[$0, default: 0], labels[$0, default: 0]) }.joined(separator: " · ")
    let terminal = terminalChecks.keys.sorted().map { "\($0) \(terminalChecks[$0]!)" }.joined(separator: ", ")
    return "\(counts) | \(precision) | \(recall) | \(terminal.ifEmpty("sin muestra"))"
}

private func bounds(_ lo: Int, _ loTotal: Int, _ hi: Int, _ hiTotal: Int) -> String {
    func value(_ n: Int, _ total: Int) -> String {
        total == 0 ? "sin muestra" : "\(num(100 * Double(n) / Double(total), digits: 1))% (\(ratio(n, total)))"
    }
    return "\(value(lo, loTotal)) … \(value(hi, hiTotal))"
}

private func balanceError(_ row: ResultRow) -> Double? {
    guard let expected = row.result.expectedUsed, let actual = row.finalUsed else { return nil }
    return abs(expected - actual)
}

private func guards(_ rows: [ResultRow]) -> String {
    let blocked = rows.compactMap { row -> String? in
        if let timeHold = row.result.timeHold { return timeHold }
        guard row.result.presentation == "insufficient" else { return nil }
        return row.result.capEvidence ?? row.result.hold ?? "historial/lectura"
    }
    return Dictionary(grouping: blocked, by: { $0 }).map { "\($0.key) \($0.value.count)" }.sorted()
        .joined(separator: ", ").ifEmpty("—")
}

private func phaseMetrics(_ rows: [ResultRow], opportunities: [Coverage]) -> String {
    let fresh = opportunities.filter(\.fresh).count
    let known = opportunities.filter(\.knownOutcome).count
    let candidates = rows.filter { $0.result.riskCandidate == true }
    let visible = candidates.filter { $0.result.visibleETA || $0.result.visibleRange }
    let noTime = rows.filter { $0.result.visualWarning && !$0.result.visibleETA && !$0.result.visibleRange }
    let remaining = rows.filter { $0.result.presentation == "remaining" }
    let scored = rows.filter { $0.labelKind.scored }
    let materialUnscheduled = !candidates.isEmpty && visible.isEmpty ? " · revisar: 0 tiempos" : ""
    return [ratio(fresh, opportunities.count), ratio(candidates.count, rows.count), ratio(visible.count, candidates.count),
            ratio(visible.count, opportunities.count), ratio(noTime.count, rows.count), ratio(remaining.count, rows.count),
            ratio(scored.count, known), ratio(Set(scored.map(\.cycleID)).count, Set(rows.map(\.cycleID)).count),
            guards(rows) + materialUnscheduled].joined(separator: " | ")
}

private func openTiming(_ row: ResultRow) -> String {
    if row.result.visibleRange, let range = interval(row) { return "\(stamp(range.lowerBound)) a \(stamp(range.upperBound))" }
    if let point = visiblePoint(row) { return stamp(point) }
    return "—"
}

private func summaryTable(old: [ResultRow], new: [ResultRow], hash: String) -> String {
    func grouped(_ rows: [ResultRow]) -> [Cohort: [ResultRow]] {
        Dictionary(grouping: rows.filter { $0.labelKind.scored }) {
            Cohort($0.sourceKind, $0.provider, $0.durationSeconds, $0.checkpoint == "compat" ? "compat" : "fases")
        }
    }
    let before = grouped(old)
    let after = grouped(new)
    var lines = ["Cala · anterior \(hash.prefix(7)) / nuevo v2 · sólo cohortes con desenlace utilizable",
                 "Cada celda muestra anterior → nuevo. ETA y rango se puntúan contra el intervalo de agotamiento observado.",
                 "Falsos por ciclo con terminal aproximado. Avisos perdidos y abstenciones por origen.",
                 "Cohorte | N orígenes | MAE saldo (pp) | ETA (h) | Rango (h) | Falsos/ciclos no-hit | Perdidos/hits | Abstenciones/N"]
    func stats(_ rows: [ResultRow]) -> [String] {
        let noHits = rows.filter { $0.labelKind == .approximateNoHit }
        let hits = rows.filter { $0.labelKind == .hit }
        let falseCycles = Set(noHits.filter(\.result.visualWarning).map(\.cycleID)).count
        return [num(Weighted(rows, value: balanceError).value),
                num(Weighted(hits) { pointError($0, visible: true) }.value),
                num(Weighted(hits) { rangeError($0, visible: true) }.value),
                ratio(falseCycles, Set(noHits.map(\.cycleID)).count),
                ratio(hits.filter { !$0.result.visualWarning }.count, hits.count),
                ratio(rows.filter { $0.result.presentation == "insufficient" }.count, rows.count)]
    }
    for cohort in Set(before.keys).union(after.keys).sorted() {
        let old = before[cohort] ?? []
        let new = after[cohort] ?? []
        let pairs = zip(stats(old), stats(new)).map { "\($0) → \($1)" }
        lines.append(([cohort.name, "\(old.count)"] + pairs).joined(separator: " | "))
    }
    return lines.joined(separator: "\n") + "\n"
}

func report(work: String, baselineHash: String, newStatus: String, format: String, summaryPath: String) throws {
    let dir = URL(fileURLWithPath: work, isDirectory: true)
    let old = try readLines(dir.appendingPathComponent("old.ndjson").path).map(ResultRow.decode)
    let new = try readLines(dir.appendingPathComponent("new.ndjson").path).map(ResultRow.decode)
    guard old.count == new.count,
          zip(old, new).allSatisfy({ $0.originID == $1.originID && $0.result.inventory == $1.result.inventory }) else {
        throw BacktestError.invalid("Old and new adapters did not reproduce the same origin/evidence inventory.")
    }
    let summary = summaryTable(old: old, new: new, hash: baselineHash)
    if !summaryPath.isEmpty { try summary.write(to: URL(fileURLWithPath: summaryPath), atomically: true, encoding: .utf8) }
    if format == "summary" { print(summary, terminator: ""); return }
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
        Dictionary(grouping: rows.filter { $0.labelKind.scored }) { Cohort($0.sourceKind, $0.provider, $0.durationSeconds, $0.checkpoint) }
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
    print("Cohorte | Modelo | MAE | ETA vs hit | Rango vs hit | Rango/hits | Intersecciones/rangos puntuables | Ancho | ETA interna | Conservadora interna | Rango interno")
    for cohort in scoredCohorts {
        for (model, group) in all {
            guard let rows = group[cohort] else { continue }
            print("\(cohort.name) | \(model) | \(errorMetrics(rows))")
        }
    }

    print("\nSeñales · Brier por confianza y cobertura")
    print("Cohorte | Modelo | Presentación (N) y falsos por clase | Brier")
    for cohort in scoredCohorts {
        for (model, group) in all {
            guard let rows = group[cohort] else { continue }
            print("\(cohort.name) | \(model) | \(signalMetrics(rows)) | \(brierMetrics(rows))")
        }
    }
    if !old.isEmpty && !new.isEmpty {
        print("\nETA visible pareada en h · ambas versiones publican fecha · [orígenes/ciclos/semanas]")
        print("Cohorte | Anterior vs hit | Nuevo vs hit")
        for cohort in before.keys.sorted() {
            let pairs = zip(before[cohort]!, after[cohort] ?? []).filter { $0.result.visibleETA && $1.result.visibleETA }
            let cells = [pairs.map(\.0), pairs.map(\.1)]
            let hits = cells.map { Weighted($0.filter { $0.labelKind == .hit }) { pointError($0, visible: true) }.cell }
            print(([cohort.name] + hits).joined(separator: " | "))
        }
    }
    func phaseRows(_ rows: [ResultRow]) -> [Cohort: [ResultRow]] {
        Dictionary(grouping: rows.filter { $0.frozenName == nil }) {
            Cohort($0.sourceKind, $0.provider, $0.durationSeconds, $0.checkpoint)
        }
    }
    let phases = [("anterior", phaseRows(old)), ("nuevo", phaseRows(new))]
    print("\nCobertura por fase · lecturas frescas (incluye agotadas), candidatos y guardas por versión")
    print("Cohorte | Modelo | Frescas/objetivos | Riesgo candidato/evaluados | Tiempo/candidatos | Tiempo/objetivos | Riesgo sin hora/evaluados | Saldo sin riesgo/evaluados | Puntuados/objetivos con desenlace | Ciclos puntuados/evaluados | Guardas")
    for cohort in cohorts.keys.sorted() {
        for (model, groups) in phases {
            print("\(cohort.name) | \(model) | \(phaseMetrics(groups[cohort] ?? [], opportunities: cohorts[cohort]!))")
        }
    }
    print("\nI10 · avisos nearReset / etiquetas por banda, y límites por desenlaces indeterminados")
    print("Cohorte | Modelo | Dentro · Fuera · Atraviesa · Terminal incompleto · Sin resolver | Precisión mín…máx | Recall mín…máx | ETA/rango vs terminal")
    for cohort in cohorts.keys.sorted() {
        for (model, groups) in phases {
            print("\(cohort.name) | \(model) | \(nearResetMetrics(groups[cohort] ?? []))")
        }
    }

    let open = try wireDecoder().decode([OpenCheckpoint].self, from: Data(contentsOf: dir.appendingPathComponent("open.json")))
    if !open.isEmpty {
        print("\nCiclos abiertos · fracciones desde el inicio programado hasta el as-of · desenlace desconocido, sin error")
        print("Medidor | Fase | As-of UTC | Anterior · texto | Anterior · ETA/rango UTC | Nuevo · texto | Nuevo · ETA/rango UTC")
        let oldAt = Dictionary(uniqueKeysWithValues: old.map { ($0.originID, $0) })
        let newAt = Dictionary(uniqueKeysWithValues: new.map { ($0.originID, $0) })
        for row in open {
            let cells = [oldAt, newAt].flatMap { model -> [String] in
                guard let id = row.originID, let sample = model[id] else { return ["Sin lectura fresca", "sin muestra"] }
                return [sample.result.text ?? "Sin línea visible", openTiming(sample)]
            }
            print(([row.name, row.phase, stamp(row.asOf)] + cells).joined(separator: " | "))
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
        let scored = rows.filter { $0.labelKind.scored }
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
    print("\n" + summary, terminator: "")
}
