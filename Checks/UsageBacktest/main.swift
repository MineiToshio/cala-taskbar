import Foundation

func warn(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

enum BacktestError: LocalizedError {
    case invalid(String)
    var errorDescription: String? {
        switch self { case .invalid(let message): message }
    }
}

func parseDate(_ value: String) throws -> Date {
    if value.isEmpty { return Date() }
    let iso = ISO8601DateFormatter()
    if let date = iso.date(from: value) { return date }
    iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = iso.date(from: value) { return date }
    throw BacktestError.invalid("Expected an ISO 8601 as-of timestamp with a timezone.")
}

private func prepare(work: String, historyPath: String, cachePath: String, sessionsPath: String, cutoff: String) throws {
    let asOf = try parseDate(cutoff)
    let history = try historyPath.isEmpty ? nil : CalaHistory(directory: URL(fileURLWithPath: historyPath), asOf: asOf)
    var plan = ReplayPlan()
    var notes = ["As-of \(stamp(asOf)) · text es, 24h · predictive eligibility uses 20% remaining, independent of OS permissions and prior delivery."]
    if let history {
        let series = history.retrospective(asOf: asOf)
        let rows = series.flatMap(\.observations).filter { $0.availableAt <= asOf }
        notes.append("Cala retained samples: \(rows.count) (\(rows.filter(\.inferredReset).count) inferred reset anchors) before deduplication, \(series.count) series. Availability approximated by observation time.")
        for partition in series { plan.append(partition, asOf: asOf) }
    }
    if !sessionsPath.isEmpty {
        let root = URL(fileURLWithPath: sessionsPath, isDirectory: true)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue,
              FileManager.default.isReadableFile(atPath: root.path) else {
            throw BacktestError.invalid("Sessions root must be a readable directory.")
        }
        let calendar = replayCalendar(ProcessInfo.processInfo.environment["CALA_BACKTEST_ZONE"] ?? TimeZone.current.identifier)
        let key = QuotaImportKey(profile: QuotaProfileID(rawValue: "rollout-1"), timeZoneID: calendar.timeZone.identifier)
        let authURL = root.deletingLastPathComponent().appendingPathComponent("auth.json")
        let login = (try? Data(contentsOf: authURL)).flatMap(UsageJSON.object).flatMap(UsageJSON.codexAccount)
        let archive = scan(root: root, asOf: asOf, calendar: calendar, key: key, account: login)
        notes.append("Codex rollouts: \(archive.candidates) candidate events, \(archive.rows.count) quota rows before deduplication, \(archive.unsupported) unsupported durations. Zone \(calendar.timeZone.identifier).")
        notes.append("Scan: \(archive.files) files (\(archive.compressedFiles) compressed, \(archive.incompleteFiles) incomplete in \(archive.incompleteDays) days), truncated=\(archive.truncated), identified=\(archive.identified), foreign identity seen=\(archive.foreignSeen), mixed unlabeled timeline=\(archive.timeline.mixed).")
        notes.append("Rollouts use provisional historical attribution and a simulated live current reading. Unidentified rollouts are ineligible for predictive notifications.")
        let bySeries = Dictionary(grouping: archive.rows, by: \.series)
        let ordered = bySeries.keys.sorted {
            ($0.plan, $0.meter.durationSeconds, scopeName($0.meter.scope)) < ($1.plan, $1.meter.durationSeconds, scopeName($1.meter.scope))
        }
        for series in ordered {
            plan.append(ReplaySeries(source: .rollouts, observations: bySeries[series]!), asOf: asOf)
        }
    }
    if let history, !cachePath.isEmpty {
        let cases = try history.frozen(cacheURL: URL(fileURLWithPath: cachePath), asOf: asOf)
        plan.appendFrozen(cases, asOf: asOf)
        notes.append("Frozen Cala cache: \(cases.count) readings including persisted API variants.")
    }
    let directory = URL(fileURLWithPath: work, isDirectory: true)
    let encoder = wireEncoder()
    let planFile = directory.appendingPathComponent("plan.ndjson")
    _ = FileManager.default.createFile(atPath: planFile.path, contents: nil)
    let output = try FileHandle(forWritingTo: planFile)
    defer { try? output.close() }
    for input in plan.inputs {
        try output.write(contentsOf: encoder.encode(input) + Data([10]))
    }
    try encoder.encode(plan.open).write(to: directory.appendingPathComponent("open.json"))
    try encoder.encode(plan.coverage).write(to: directory.appendingPathComponent("coverage.json"))
    try notes.joined(separator: "\n").write(to: directory.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
}

private func evaluate(role: String, hash: String, plan: String, historyPath: String) throws {
    guard let adapter = availableAdapter(role, baselineHash: hash) else { return }
    let lines = try readLines(plan)
    let decoder = wireDecoder()
    var evidence: [Int: Evidence] = [:]
    var frozenHistory: CalaHistory?
    for line in lines {
        switch try decoder.decode(ReplayInput.self, from: line) {
        case .evidence(let partition):
            evidence[partition.id] = partition
        case .origin(let origin):
            let snapshot: QuotaHistorySnapshot
            let inventory: Inventory
            var current = origin.current.quota
            if let id = origin.frozenSeriesID {
                if frozenHistory == nil {
                    frozenHistory = try CalaHistory(directory: URL(fileURLWithPath: historyPath), asOf: origin.now)
                }
                guard let history = frozenHistory, let series = history.series(id: id) else {
                    throw BacktestError.invalid("Frozen series \(id) is missing from the copied history.")
                }
                snapshot = history.snapshot
                let buckets = Array(snapshot.buckets(for: series, in: fullRange))
                let gaps = snapshot.gaps(for: series, in: fullRange)
                let count = buckets.reduce(0) { $0 + $1.earlierCompanionSamples.count + ($1.latest == nil ? 0 : 1) }
                inventory = UsageQuotaHistory.backtestInventory(buckets, gaps: gaps, admitted: count, excluded: 0, inferred: 0)
                current = QuotaObservation(series: series, date: current.date, used: current.used, reset: current.reset,
                                           source: current.source, resetKind: current.resetKind, attribution: current.attribution,
                                           companion: current.companion, bindingWeekly: current.bindingWeekly,
                                           hardBlockUntil: current.hardBlockUntil)
            } else if let partition = evidence[origin.evidenceID] {
                (snapshot, inventory) = UsageQuotaHistory.backtestSnapshot(partition.observations, cuts: partition.cuts, now: origin.now)
                if origin.sourceKind == .rollouts { current.attribution = .live }
            } else {
                throw BacktestError.invalid("Missing evidence partition for origin \(origin.id).")
            }
            let presentation = adapter.run(snapshot: snapshot, inventory: inventory, current: current, origin: origin)
            try FileHandle.standardOutput.write(contentsOf: ResultRow(origin, presentation).encoded() + Data([10]))
        }
    }
}

do {
    let args = Array(CommandLine.arguments.dropFirst())
    switch args.first {
    case "prepare": try prepare(work: args[1], historyPath: args[2], cachePath: args[3], sessionsPath: args[4], cutoff: args[5])
    case "evaluate": try evaluate(role: args[1], hash: args[2], plan: args[3], historyPath: args[4])
    case "report": try report(work: args[1], baselineHash: args[2], newStatus: args[3], format: args[4], summaryPath: args[5])
    case "check": try runFixtures(baselineFixture: args[1], version: args[2])
    default: throw BacktestError.invalid("Unknown backtest command.")
    }
} catch {
    warn(error.localizedDescription)
    exit(2)
}
