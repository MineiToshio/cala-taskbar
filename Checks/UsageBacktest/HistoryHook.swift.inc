
// Compiled only in the backtest's temporary copy. Rebuild as-of evidence using the production reducer.
extension UsageQuotaHistory {
    static func backtestSnapshot(_ observations: [ReplayObservation], cuts: [ContinuityCut], now: Date)
        -> (QuotaHistorySnapshot, Inventory) {
        var cursor = QuotaCursor()
        var rows: [QuotaRowKey: QuotaStoredRow] = [:]
        var gaps: [QuotaGap] = []
        let boundaries = cuts.filter { $0.date <= now }.map { QuotaBoundary(date: $0.date, breaksQuiet: $0.breaksQuiet) }
        let earliest = now.addingTimeInterval(-Self.retention)
        var admitted = 0
        var inferred = 0
        var excluded = 0
        for reading in retained(observations, at: now) {
            guard reading.observedAt >= earliest, let quota = reading.quota.normalized(now: now) else {
                excluded += 1
                continue
            }
            admitted += 1
            if reading.inferredReset { inferred += 1 }
            let change = cursor.ingest(quota, across: boundaries)
            for cell in change.cells {
                let key = cell.key
                rows[key, default: QuotaStoredRow(key, imported: quota.attribution != .live)].apply(cell)
            }
            if let gap = change.gap { gaps.append(gap) }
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
