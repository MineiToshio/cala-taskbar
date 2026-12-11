import Foundation

/// Measures reclaimable space for paths used by exact cleanup offers.
enum CleanupMeasure {
    static func exact(_ roots: [String], excluding: [String], isCancelled: () -> Bool) -> Int64 {
        DiskEstimate.reclaimable(roots: roots, excluding: excluding, isCancelled: isCancelled)
    }
}

/// Holds reusable measurements for up to ten minutes.
final class CleanupMeasurementCache {
    private struct Entry {
        let estimate: CleanupEstimate
        let expires: TimeInterval
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var revision = 0

    func value(_ key: String) -> Int64? { estimate(for: key)?.bytes }

    func store(_ key: String, _ v: Int64) {
        store(.init(bytes: v, kind: .exact), for: key)
    }

    func invalidate() {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll()
        revision += 1
    }

    fileprivate func beginPass() -> Int {
        lock.lock()
        defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        entries = entries.filter { $0.value.expires > now }
        return revision
    }

    fileprivate func estimate(for key: String) -> CleanupEstimate? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[key], entry.expires > ProcessInfo.processInfo.systemUptime else {
            entries.removeValue(forKey: key)
            return nil
        }
        return entry.estimate
    }

    fileprivate func store(_ estimate: CleanupEstimate, for key: String, during pass: Int? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard pass == nil || pass == revision else { return }
        entries[key] = Entry(estimate: estimate, expires: ProcessInfo.processInfo.systemUptime + CleanupLimits.rescanAfter)
    }
}

/// Coordinates discovery, measurement, and execution across cleanup sources.
final class CleanupEngine {
    private static let priority = Dictionary(uniqueKeysWithValues: CleanupSourceID.allCases.enumerated().map { ($1, $0) })
    private let sources: [CleanupSource]
    private let cache: CleanupMeasurementCache
    private let measureSlots = DispatchSemaphore(value: CleanupLimits.parallelMeasures)
    private let performLock = NSLock()
    private let claimsLock = NSLock()
    private var lastClaims: (home: String, byRow: [String: [String]])?

    init(sources: [CleanupSource], cache: CleanupMeasurementCache = .init()) {
        self.sources = sources
        self.cache = cache
    }

    /// Emits cumulative rows in discovery order and passes earlier claims to subsequent sources.
    func discoverAll(_ ctx: CleanupContext, onRows: ([CleanupRow]) -> Void) {
        var context = ctx
        var rows: [CleanupRow] = []
        var claimed = Set(ctx.claimed)
        var rowIDs = Set<String>()
        var claimsByRow: [String: [String]] = [:]

        for category in CleanupSourceID.allCases where category != .worktrees {
            guard !context.isCancelled() else { return }
            let matches = sources.filter { $0.id == category }
            // AppCacheSource owns both categories. Take browsers at their earlier place in the
            // order, then discover the aggregate app row with the full set of earlier claims.
            let candidates: [CleanupSource]
            if category == .browsers, matches.isEmpty {
                candidates = sources.filter { $0.id == .appCaches }
            } else {
                candidates = matches
            }
            for source in candidates {
                guard !context.isCancelled() else { return }
                let added = source.discover(context).filter { row in
                    if category == .browsers && source.id == .appCaches && row.source != .browsers { return false }
                    if category == .appCaches && row.source == .browsers { return false }
                    return rowIDs.insert(row.id).inserted
                }
                guard !context.isCancelled() else { return }
                guard !added.isEmpty else { continue }
                for row in added { claimsByRow[row.id] = context.claimed }
                for row in added {
                    for path in row.paths + row.measureRoots where claimed.insert(path).inserted {
                        context.claimed.append(path)
                    }
                }
                rows.append(contentsOf: added)
                onRows(rows)
            }
        }
        claimsLock.lock()
        if !context.isCancelled() { lastClaims = (ctx.home, claimsByRow) }
        claimsLock.unlock()
        if rows.isEmpty, !context.isCancelled() { onRows([]) }
    }

    /// Reports completed estimates through serialized callbacks on the measurement workers.
    func measureAll(_ rows: [CleanupRow], _ ctx: CleanupContext, onRow: (String, CleanupEstimate?) -> Void) {
        guard !rows.isEmpty, !ctx.isCancelled() else { return }
        let pass = cache.beginPass()
        let workers = min(CleanupLimits.parallelMeasures, rows.count)
        let lock = NSLock()
        var next = 0

        func nextRow() -> CleanupRow? {
            lock.lock()
            defer { lock.unlock() }
            guard next < rows.count else { return nil }
            defer { next += 1 }
            return rows[next]
        }

        DispatchQueue.concurrentPerform(iterations: workers) { _ in
            while !ctx.isCancelled(), let row = nextRow() {
                let estimate = measure(row, ctx, during: pass)
                lock.lock()
                if !ctx.isCancelled() { onRow(row.id, estimate) }
                lock.unlock()
            }
        }
    }

    private func measure(_ row: CleanupRow, _ ctx: CleanupContext, during pass: Int) -> CleanupEstimate? {
        if let estimate = row.estimate { return estimate }
        let key = String(reflecting: [[ctx.home, row.id], row.paths.sorted(), row.measureRoots.sorted(),
                                     row.measureExcluding.sorted()])
        if let estimate = cache.estimate(for: key) { return estimate }
        guard let source = source(for: row.source) else { return nil }

        measureSlots.wait()
        defer { measureSlots.signal() }
        guard !ctx.isCancelled() else { return nil }
        if let estimate = cache.estimate(for: key) { return estimate }
        guard let estimate = source.measure(row, ctx), !ctx.isCancelled() else { return nil }
        cache.store(estimate, for: key, during: pass)
        return estimate
    }

    func perform(_ rows: [CleanupRow], _ ctx: CleanupContext) -> [CleanupRunResult] {
        perform(rows, ctx, refreshing: { $0 })
    }

    func perform(_ rows: [CleanupRow], _ ctx: CleanupContext,
                 refreshing: (CleanupContext) -> CleanupContext) -> [CleanupRunResult] {
        guard !rows.isEmpty else { return [] }
        performLock.lock()
        defer {
            cache.invalidate()
            performLock.unlock()
        }
        claimsLock.lock()
        let claims = lastClaims?.home == ctx.home ? lastClaims?.byRow : nil
        claimsLock.unlock()
        return rows.enumerated().sorted {
            let left = Self.executionOrder($0.element)
            let right = Self.executionOrder($1.element)
            return left == right ? $0.offset < $1.offset : left < right
        }.map { _, row in
            if ctx.isCancelled() {
                return .init(rowID: row.id, done: false, problems: ["Se canceló la operación."])
            }
            guard row.isSelectable, row.operation != .none, let source = source(for: row.source) else {
                return .init(rowID: row.id, done: false, problems: [row.blockedReason ?? "La acción no está disponible."])
            }
            var context = refreshing(ctx)
            var seen = Set(ctx.claimed)
            for path in claims?[row.id] ?? [] where seen.insert(path).inserted { context.claimed.append(path) }
            return source.perform(row, context)
        }
    }

    private static func executionOrder(_ row: CleanupRow) -> (Int, Int) {
        let rank = priority[row.source]!
        if case .moveToTrash = row.operation { return (5, rank) }
        if row.source == .xcode { return (4, rank) }
        if row.source == .docker { return (3, rank) }
        switch row.operation {
        case .projectRegenerable: return (0, rank)
        case .emptyContents, .removeItems: return (1, rank)
        case .commands: return (2, rank)
        case .none, .moveToTrash: return (5, rank)
        }
    }

    private func source(for category: CleanupSourceID) -> CleanupSource? {
        if let exact = sources.first(where: { $0.id == category }) { return exact }
        let primary: CleanupSourceID
        switch category {
        case .aiModels: primary = .xdgCache
        case .browsers: primary = .appCaches
        case .bigFolders: primary = .projects
        default: return nil
        }
        return sources.first { $0.id == primary }
    }
}

/// Debounces selection changes by 200 ms and memoizes measurements by sorted root key.
final class CleanupSelectionEstimator {
    private let measure: ([String], [String]) -> Int64
    private let queue = DispatchQueue(label: "cala.cleanup.selection", qos: .userInitiated)
    private let lock = NSLock()
    private var pending: DispatchWorkItem?
    private var generation = 0
    private var memo: [[[String]]: Int64] = [:] // Accessed only on queue.

    init(measure: @escaping ([String]) -> Int64) {
        self.measure = { roots, _ in measure(roots) }
    }

    init(measureWithExclusions measure: @escaping ([String], [String]) -> Int64) {
        self.measure = measure
    }

    /// Measures the union of exact roots and delivers the current total on the main queue.
    func request(exactRoots: [String], additive: Int64, done: @escaping (Int64) -> Void) {
        request(exactRoots: exactRoots, excluding: [], additive: additive, done: done)
    }

    func request(exactRoots: [String], excluding: [String], additive: Int64, done: @escaping (Int64) -> Void) {
        let unique = Set(exactRoots.map { path -> String in
            var root = path
            while root.count > 1, root.hasSuffix("/") { root.removeLast() }
            return root
        })
        let roots = unique.filter { root in
            !unique.contains { other in
                other != root && root.hasPrefix(other == "/" ? "/" : other + "/")
            }
        }.sorted()
        let excluded = Set(excluding).sorted()
        let key = [roots, excluded]
        lock.lock()
        defer { lock.unlock() }
        generation += 1
        let request = generation
        pending?.cancel()
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.isCurrent(request) else { return }
            let exact: Int64
            if roots.isEmpty {
                exact = 0
            } else if let saved = self.memo[key] {
                exact = saved
            } else {
                exact = self.measure(roots, excluded)
                self.memo[key] = exact
            }
            let (total, overflow) = max(0, exact).addingReportingOverflow(max(0, additive))
            DispatchQueue.main.async { [weak self] in
                guard self?.isCurrent(request) == true else { return }
                done(overflow ? Int64.max : total)
            }
        }
        pending = task
        queue.asyncAfter(deadline: .now() + .milliseconds(200), execute: task)
    }

    private func isCurrent(_ request: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation == request
    }
}
