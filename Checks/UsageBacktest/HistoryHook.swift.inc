
// Compiled only in the backtest's temporary copy. Rebuild as-of evidence using the production reducer.
extension UsageQuotaHistory {
    static func backtestSnapshot(_ observations: [ReplayObservation], cuts: [ContinuityCut], now: Date)
        -> (QuotaHistorySnapshot, Inventory) {
        var rows: [QuotaRowKey: QuotaStoredRow] = [:]
        var gaps: [QuotaGap] = []
        let boundaries = cuts.filter { $0.date <= now }.map { QuotaBoundary(date: $0.date, breaksQuiet: $0.breaksQuiet) }
        let earliest = now.addingTimeInterval(-Self.retention)
        var admitted = 0
        var inferred = 0
        var excluded = 0
        let available = observations.filter { $0.availableAt <= now && $0.observedAt <= now }
        for readings in Dictionary(grouping: available, by: \.series).values {
            let live = retained(readings.filter { $0.attribution == .live }, at: now)
            let archive = readings.filter { $0.attribution != .live }.sorted {
                ($0.observedAt, -$0.attribution.rawValue, $0.reset, $0.used)
                    < ($1.observedAt, -$1.attribution.rawValue, $1.reset, $1.used)
            }
            var liveCutoff = Date.distantFuture
            for (imported, partition) in [(false, live), (true, archive)] {
                var cursor = QuotaCursor()
                var previousDate: Date?
                for reading in partition {
                    guard reading.observedAt >= earliest, let quota = reading.quota.normalized(now: now) else {
                        excluded += 1
                        continue
                    }
                    guard quota.date != previousDate else { continue }
                    previousDate = quota.date
                    admitted += 1
                    if reading.inferredReset { inferred += 1 }
                    if !imported && liveCutoff == .distantFuture {
                        liveCutoff = QuotaObservation.bucketStart(quota.date, series: quota.series)
                    }
                    let cutoff = imported ? liveCutoff : .distantFuture
                    let change = cursor.ingest(quota, across: imported ? [] : boundaries)
                    for cell in change.cells where cell.key.start >= earliest && cell.key.start < cutoff {
                        let key = cell.key
                        rows[key, default: QuotaStoredRow(key, imported: imported)].apply(cell)
                    }
                    if let gap = change.gap, gap.start >= earliest, gap.end < cutoff { gaps.append(gap) }
                    // As in production, the first imported endpoint past the seam may bound earlier cells.
                    if quota.date >= cutoff { break }
                }
            }
        }
        let buckets = rows.values.map(\.bucket)
        let inventory = backtestInventory(buckets, gaps: gaps, admitted: admitted, excluded: excluded, inferred: inferred)
        return (QuotaHistorySnapshot(buckets: buckets, gaps: gaps), inventory)
    }

    static func backtestInventory(_ rows: [QuotaBucket], gaps: [QuotaGap], admitted: Int, excluded: Int, inferred: Int) -> Inventory {
        let ordered = rows.sorted { ($0.start, $0.cycle.segmentStart, $0.cycle.reset) < ($1.start, $1.cycle.segmentStart, $1.cycle.reset) }
        return Inventory(admitted: admitted, excluded: excluded, buckets: rows.count, gaps: gaps.count,
                         directSeconds: ordered.reduce(0) { $0 + $1.coveredSeconds },
                         quietSeconds: ordered.reduce(0) { $0 + $1.quietSeconds }, inferredResets: inferred)
    }
}
