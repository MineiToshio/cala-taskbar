import Darwin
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
    private var revision = UUID()
    private let delivery = NSRecursiveLock()

    let selectionEstimator: CleanupSelectionEstimator
    private let additionalEstimators: [CleanupSelectionEstimator]

    init(selectionEstimator: CleanupSelectionEstimator = .init(),
         additionalEstimators: [CleanupSelectionEstimator] = []) {
        self.selectionEstimator = selectionEstimator
        self.additionalEstimators = additionalEstimators
    }

    func value(_ key: String) -> Int64? { estimate(for: key)?.bytes }

    func store(_ key: String, _ v: Int64) {
        store(.init(bytes: v, kind: .exact), for: key)
    }

    func invalidate() { _ = startGeneration(clearMeasurements: true) }

    /// Serialize the receiver's publication with invalidation. Callbacks run outside the
    /// cache lock so reading a measurement or starting another pass remains possible.
    fileprivate func deliver(_ pass: UUID, _ body: () -> Void) {
        delivery.lock()
        defer { delivery.unlock() }
        if isCurrent(pass) { body() }
    }

    fileprivate func startGeneration(clearMeasurements: Bool = false) -> (previous: UUID, current: UUID) {
        delivery.lock()
        defer { delivery.unlock() }
        lock.lock()
        defer { lock.unlock() }
        if clearMeasurements { entries.removeAll() }
        let previous = revision
        revision = UUID()
        selectionEstimator.invalidate(discovery: revision)
        for estimator in additionalEstimators { estimator.invalidate(discovery: revision) }
        return (previous, revision)
    }

    fileprivate func beginPass() -> UUID {
        lock.lock()
        defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        entries = entries.filter { $0.value.expires > now }
        return revision
    }

    fileprivate func isCurrent(_ pass: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return pass == revision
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

    fileprivate func store(_ estimate: CleanupEstimate, for key: String, during pass: UUID? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard pass == nil || pass == revision else { return }
        entries[key] = Entry(estimate: estimate, expires: ProcessInfo.processInfo.systemUptime + CleanupLimits.rescanAfter)
    }
}

final class CleanupLookup<Value>: @unchecked Sendable {
    private let ready = DispatchGroup()
    private var value: Value!

    init(qos: DispatchQoS.QoSClass = .userInitiated, _ discover: @escaping () -> Value) {
        ready.enter()
        DispatchQueue.global(qos: qos).async {
            self.value = discover()
            self.ready.leave()
        }
    }

    func wait() -> Value {
        ready.wait()
        return value
    }
}

struct BrowserCleanupIssue: Hashable {
    enum Reason: Hashable { case timedOut, opened, quitFailed }

    let name: String
    let reason: Reason

    var message: String {
        switch reason {
        case .timedOut:
            return tx("\(name) didn’t quit in time. Its cache wasn’t cleaned.", "\(name) no se cerró a tiempo y su caché no se limpió.")
        case .opened:
            return tx("\(name) opened. Its cache wasn’t cleaned.", "\(name) se abrió y su caché no se limpió.")
        case .quitFailed:
            return tx("\(name) didn’t quit. Its cache wasn’t cleaned.", "\(name) no se cerró y su caché no se limpió.")
        }
    }

    var nextStep: String { CleanupNextStep.quit(name).text }
}

/// Something other than the owner can push Cala's cleanup window behind other apps while the result is
/// being read: a relaunched browser activating itself, another tool starting a window on the same desktop.
/// An accessory app has no Dock icon to come back from, so the window is simply lost. One guard covers a whole
/// deletion, browser relaunches included, and decides when to take the focus back: only if Cala was frontmost
/// when the deletion started, only within `window` seconds of a relaunch or of the result, only for an app that
/// activates with no click, key or gesture just before, and only once. A deliberate switch to another app or a
/// change of Space ends the guard for good, so it never fights the owner.
struct CleanupFocusReturn {
    static let window: TimeInterval = 30
    /// A deliberate switch always follows a click, key or gesture within this many seconds.
    static let userInputGrace: TimeInterval = 2
    enum Decision: Equatable { case restore, ignore, cancel }

    let calaWasActive: Bool
    private(set) var deadline: TimeInterval?
    private(set) var restored = false
    private(set) var cancelled = false
    /// Another app came to the front during the deletion and was left there.
    private(set) var superseded = false
    /// Until the result is shown only a relaunched browser can be taken back from.
    private(set) var acceptsAnyApp = false
    private(set) var relaunched = Set<String>()

    init(calaWasActive: Bool) {
        self.calaWasActive = calaWasActive
    }

    func isExpired(now: TimeInterval) -> Bool {
        !calaWasActive || restored || cancelled || deadline.map { now > $0 } == true
    }

    mutating func expectRelaunch(_ path: String, now: TimeInterval) {
        guard !isExpired(now: now) else { return }
        relaunched.insert(path)
        deadline = max(deadline ?? 0, now + Self.window)
    }

    /// Arms the guard for the result only if Cala is still frontmost now and no other app took over during
    /// the deletion; otherwise the guard ends without ever acting.
    mutating func resultShown(calaIsActive: Bool, now: TimeInterval) {
        guard !isExpired(now: now) else { return }
        guard calaIsActive, !superseded else { return cancel() }
        acceptsAnyApp = true
        deadline = max(deadline ?? 0, now + Self.window)
    }

    /// The owner changed Space or the window is not on the visible one.
    mutating func cancel() { cancelled = true }

    /// `path` is the activated app's bundle path; `secondsSinceUserInput` is the time since the owner's last input.
    mutating func activation(of path: String?, secondsSinceUserInput: TimeInterval, now: TimeInterval) -> Decision {
        guard !isExpired(now: now) else { return .ignore }
        if secondsSinceUserInput < Self.userInputGrace {
            cancelled = true
            return .cancel
        }
        guard acceptsAnyApp || path.map(relaunched.contains) == true else {
            // Another app took over during the deletion: no later restore, not even for a relaunched browser.
            superseded = true
            cancelled = true
            return .ignore
        }
        restored = true
        return .restore
    }
}

enum BrowserPreparation {
    case alreadyIdle, closed, blocked(BrowserCleanupIssue.Reason)
}

protocol BrowserCleanupHandling {
    func prepare(_ row: CleanupRow, _ context: CleanupContext) -> BrowserPreparation
    /// Asks the approved browsers to quit and returns at once, so they close while other rows are deleted.
    func beginQuitting(_ rows: [CleanupRow], _ context: CleanupContext)
    /// One more bounded wait, after everything else, for browsers that were still quitting when `prepare` gave up.
    /// It never asks them to quit again. Returns the rows whose browser is now closed.
    func waitForLateQuits(_ rows: [CleanupRow], _ context: CleanupContext, atMost limit: TimeInterval) -> [CleanupRow]
    func isRunning(_ row: CleanupRow, _ context: CleanupContext) -> Bool
    func reopen()
}

extension BrowserCleanupHandling {
    func beginQuitting(_ rows: [CleanupRow], _ context: CleanupContext) {}
    func waitForLateQuits(_ rows: [CleanupRow], _ context: CleanupContext, atMost limit: TimeInterval) -> [CleanupRow] { rows }
}

/// Coordinates discovery, measurement, and execution across cleanup sources.
final class CleanupEngine {
    private static let priority = Dictionary(uniqueKeysWithValues: CleanupSourceID.allCases.enumerated().map { ($1, $0) })
    private let sources: [CleanupSource]
    private let cache: CleanupMeasurementCache
    private let measureSlots = DispatchSemaphore(value: CleanupLimits.progressiveWorkers)
    private let measurementQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = CleanupLimits.progressiveWorkers
        queue.qualityOfService = .userInitiated
        return queue
    }()
    private let performLock = NSLock()
    var selectionEstimator: CleanupSelectionEstimator { cache.selectionEstimator }

    init(sources: [CleanupSource], cache: CleanupMeasurementCache = .init()) {
        self.sources = sources
        self.cache = cache
    }

    func invalidateMeasurements() { cache.invalidate() }

    private func ownedRoots(_ row: CleanupRow, _ context: CleanupContext) -> Bool {
        let roots = CleanupRules.operationRoots(row)
        if row.source == .projects, let repo = row.revealPath, !context.ownsRoot(repo) { return false }
        return roots.allSatisfy(context.ownsRoot)
    }

    private func sharedAccess(_ row: CleanupRow, _ usage: WorktreeProcessUsage, _ context: CleanupContext) -> CleanupSharedAccess {
        let activity = row.source == .projects ? [row.revealPath].compactMap { $0 } : []
        return CleanupSharedAccess(roots: CleanupRules.operationRoots(row), activityRoots: activity, usage: usage, context: context)
    }

    /// Emits cumulative rows in discovery order and passes earlier claims to subsequent sources.
    func discoverAll(_ ctx: CleanupContext, onBatch: ((CleanupSourceID, [CleanupRow]) -> Void)? = nil,
                     onPreview: ((CleanupSourceID, [CleanupRow]) -> Void)? = nil,
                     onClassified: (() -> Void)? = nil,
                     onRows: ([CleanupRow]) -> Void) {
        let pass = cache.startGeneration().current
        var context = ctx
        context.isCancelled = { ctx.isCancelled() || !self.cache.isCurrent(pass) }
        var rows: [CleanupRow] = []
        var claimed = Set(ctx.claimed)
        var rowIDs = Set<String>()
        var actionableRoots = ctx.claimed
        var canonicalPaths: [String: String] = [:]
        // These sources read private, bounded trees. Overlap their I/O with tool
        // queries, but preserve claim order and rediscover if a prior claim intersects.
        let initial = context
        var prefetched: [CleanupSourceID: (roots: [String], lookup: CleanupLookup<[CleanupRow]>)] = [:]
        if ctx.deferChecks {
            for source in sources where sources.filter({ $0.id == source.id }).count == 1 {
                let roots = source.discoveryRoots(initial)
                guard roots != nil || onPreview != nil, source.id != .worktrees, source.id != .appCaches else { continue }
                prefetched[source.id] = (roots ?? [], CleanupLookup {
                    func publish(_ rows: [CleanupRow]) {
                        self.cache.deliver(pass) {
                            if !initial.isCancelled() { onPreview?(source.id, rows) }
                        }
                    }
                    let discovered = CleanupTiming.measure(source.id.rawValue + " discovery") {
                        onPreview == nil ? source.discover(initial) : source.discoverPreview(initial, publish: publish)
                    }
                    publish(discovered)
                    return discovered
                })
            }
        }

        for category in CleanupSourceID.allCases where category != .worktrees && category != .appCaches {
            guard !context.isCancelled(), cache.isCurrent(pass) else { return }
            if category == .agentHistory { onClassified?() }
            let matches = sources.filter { $0.id == category }
            // A legacy combined source may still supply browsers. Never publish generic app caches.
            let candidates: [CleanupSource]
            if category == .browsers, matches.isEmpty {
                candidates = sources.filter { $0.id == .appCaches }
            } else {
                candidates = matches
            }
            var batch: [CleanupRow] = []
            for source in candidates {
                guard !context.isCancelled(), cache.isCurrent(pass) else { return }
                let discovered: [CleanupRow]
                if let early = prefetched[source.id] {
                    let candidates = early.lookup.wait()
                    let occupied = Array(context.claimed.dropFirst(initial.claimed.count))
                    let roots = early.roots.isEmpty ? candidates.flatMap { $0.paths + $0.measureRoots } : early.roots
                    if !roots.contains(where: { CacheSourceSupport.overlaps($0, any: occupied) }) {
                        discovered = candidates
                    } else {
                        discovered = CleanupTiming.measure(source.id.rawValue + " discovery with claims") { source.discover(context) }
                    }
                } else {
                    discovered = CleanupTiming.measure(source.id.rawValue + " discovery") { source.discover(context) }
                }
                var added = discovered.filter { row in
                    if category == .browsers && source.id == .appCaches && row.source != .browsers { return false }
                    if row.source == .appCaches { return false }
                    return ownedRoots(row, context) && rowIDs.insert(row.id).inserted
                }
                guard !context.isCancelled(), cache.isCurrent(pass) else { return }
                guard !added.isEmpty else { continue }
                let discovery = CleanupRow.Discovery(generation: pass, home: ctx.home, claimed: context.claimed)
                let previousRoots = actionableRoots
                for index in added.indices {
                    added[index].discovery = discovery
                    guard added[index].isEligible else { continue }
                    let roots = added[index].measureRoots
                    // The picker offers alternative views of the same conversations.
                    // Only other sources may block an alternative's paths.
                    let occupied = added[index].conversationFilter == nil ? actionableRoots : previousRoots
                    if roots.contains(where: { CacheSourceSupport.overlaps($0, any: occupied) }) {
                        added[index].safety = .showOnly
                        added[index].autoMarkable = false
                        added[index].operation = .none
                    } else {
                        actionableRoots += roots
                    }
                }
                for index in added.indices {
                    var roots: [String] = []
                    var seen = Set<String>()
                    let row = added[index]
                    let scopes = row.source == .agentHistory ? row.canonicalSelectionRoots : nil
                    for path in scopes ?? CleanupRules.operationRoots(row) {
                        guard !context.isCancelled() else { return }
                        let canonical = canonicalPaths[path] ?? WorktreeCleanupCore.realPath(path)
                        canonicalPaths[path] = canonical
                        if seen.insert(canonical).inserted { roots.append(canonical) }
                    }
                    added[index].canonicalSelectionRoots = roots
                    if !roots.isEmpty, let scan = ctx.scanUsage {
                        if let usage = scan.wait(), !usage.ownInspectionFailed {
                            added[index].reviewActiveUsers(row.users(in: usage, roots: roots))
                            added[index].sharedAccess = sharedAccess(row, usage, context)
                        } else {
                            added[index].usageInspectionFailed = true
                            added[index].autoMarkable = false
                            added[index].warning = tx("File use could not be checked.", "No se pudo comprobar el uso de los archivos.")
                        }
                    }
                }
                for row in added {
                    for path in row.paths + row.measureRoots where claimed.insert(path).inserted {
                        context.claimed.append(path)
                    }
                }
                rows.append(contentsOf: added)
                batch.append(contentsOf: added)
                guard cache.isCurrent(pass) else { return }
                cache.deliver(pass) { onRows(rows) }
            }
            if !candidates.isEmpty { cache.deliver(pass) { onBatch?(category, batch) } }
        }
        if !context.isCancelled(), rows.isEmpty { cache.deliver(pass) { onRows([]) } }
    }

    /// Queues each discovery batch immediately. Cached sizes are visible while fresh work is queued.
    func scanProgressively(_ ctx: CleanupContext, include: @escaping (CleanupRow) -> Bool,
                           onBatch: @escaping (CleanupSourceID, [CleanupRow]) -> Void,
                           onPreview: ((CleanupSourceID, [CleanupRow]) -> Void)? = nil,
                           onRow: @escaping (CleanupRow) -> Void) {
        let pending = DispatchGroup()
        // Reserve tool roots in priority order, but let browsers and other sources
        // proceed while individual tool inventories are verified on workers.
        var progressive = ctx
        progressive.deferToolValidation = ctx.deferChecks
        let publish: ((CleanupSourceID, [CleanupRow]) -> Void)? = onPreview.map { publish in
            { category, rows in
                let usage = ctx.scanUsage?.wait()
                publish(category, rows.filter { include($0) && self.ownedRoots($0, ctx) }.map {
                    var row = self.preview($0, ctx)
                    if let usage { row.sharedAccess = self.sharedAccess(row, usage, ctx) }
                    row.awaitingClaims = true
                    row.isMeasuring = true
                    return row
                })
            }
        }
        // Give interactive classification the first use of disk workers.
        // History continues independently once the other sections have been classified.
        var waitForClassification = ctx.deferProjectInventory && ctx.previewCache != nil
        var deferred: [CleanupRow] = []
        func measure(_ row: CleanupRow) {
            pending.enter()
            enqueueMeasurement(row, progressive) { measured in
                if let measured { onRow(measured) }
                pending.leave()
            }
        }
        discoverAll(progressive, onBatch: { category, rows in
            let offers = rows.filter(include)
            onBatch(category, offers.map { self.preview($0, ctx) })
            for row in offers where row.estimate == nil {
                if waitForClassification { deferred.append(row) }
                else { measure(row) }
            }
        }, onPreview: publish, onClassified: {
            waitForClassification = false
            deferred.forEach(measure)
            deferred.removeAll()
        }) { _ in }
        pending.wait()
    }

    func preview(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRow {
        guard row.estimate == nil else { return row }
        var preview = row
        preview.estimate = cache.estimate(for: measurementKey(row, ctx))
        preview.isMeasuring = true
        return preview
    }

    func enqueueMeasurement(_ row: CleanupRow, _ ctx: CleanupContext, onDone: @escaping (CleanupRow?) -> Void) {
        let pass = row.discovery?.generation ?? cache.beginPass()
        measurementQueue.addOperation {
            var context = self.context(for: row, in: ctx)
            context.isCancelled = { ctx.isCancelled() || !self.cache.isCurrent(pass) }
            let source = self.source(for: row.source)
            var measured = source?.prepareForMeasurement(row, context) ?? row
            if measured.operation != .none || row.operation == .none {
                measured.estimate = self.measure(measured, ctx, during: pass, refresh: true)
                if measured.estimate != nil, let source { measured = source.prepareMeasured(measured, context) }
            }
            measured.reviewActiveUsers(row.processUsers)
            measured.sharedAccess = context.scanUsage?.wait().map { self.sharedAccess(measured, $0, context) } ?? row.sharedAccess
            if row.usageInspectionFailed {
                measured.usageInspectionFailed = true
                measured.autoMarkable = false
                measured.warning = row.warning ?? measured.warning
            }
            measured.isMeasuring = false
            var delivered = false
            self.cache.deliver(pass) {
                guard !ctx.isCancelled() else { return }
                delivered = true
                onDone(measured)
            }
            if !delivered { onDone(nil) }
        }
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
            while !ctx.isCancelled(), cache.isCurrent(pass), let row = nextRow() {
                if let discovery = row.discovery, discovery.generation != pass || discovery.home != ctx.home { continue }
                let estimate = measure(row, ctx, during: pass)
                cache.deliver(pass) { if !ctx.isCancelled() { onRow(row.id, estimate) } }
            }
        }
    }

    private func measurementKey(_ row: CleanupRow, _ ctx: CleanupContext) -> String {
        String(reflecting: [[ctx.home, row.id], row.paths.sorted(), row.measureRoots.sorted(),
                            row.measureExcluding.sorted()])
    }

    private func measure(_ row: CleanupRow, _ ctx: CleanupContext, during pass: UUID,
                         refresh: Bool = false) -> CleanupEstimate? {
        if let estimate = row.estimate, !row.isMeasuring { return estimate }
        let key = measurementKey(row, ctx)
        if !refresh, let estimate = cache.estimate(for: key) { return estimate }
        guard let source = source(for: row.source) else { return nil }

        measureSlots.wait()
        defer { measureSlots.signal() }
        guard !ctx.isCancelled(), cache.isCurrent(pass) else { return nil }
        if !refresh, let estimate = cache.estimate(for: key) { return estimate }
        var context = self.context(for: row, in: ctx)
        context.isCancelled = { ctx.isCancelled() || !self.cache.isCurrent(pass) }
        guard let estimate = CleanupTiming.measure("folder size", { source.measure(row, context) }),
              !context.isCancelled() else { return nil }
        cache.store(estimate, for: key, during: pass)
        return estimate
    }

    struct Execution {
        var result: CleanupRunResult
        var freed: Int64 = 0
        var browserIssue: BrowserCleanupIssue? = nil
    }

    func perform(_ rows: [CleanupRow], _ ctx: CleanupContext) -> [CleanupRunResult] {
        execute(rows, ctx, measureOutcome: false).map(\.result)
    }

    func performMeasured(_ rows: [CleanupRow], _ ctx: CleanupContext,
                         browsers: BrowserCleanupHandling? = nil,
                         shouldStart: ((CleanupRow) -> Bool)? = nil,
                         progress: ((CleanupDeletionUpdate) -> Void)? = nil,
                         didPostpone: ((CleanupRow) -> Void)? = nil,
                         didFinish: ((Execution) -> Void)? = nil,
                         didChangeDiscovery: ((UUID, UUID) -> Void)? = nil) -> [Execution] {
        execute(rows, ctx, measureOutcome: true, browsers: browsers, shouldStart: shouldStart,
                progress: progress, didPostpone: didPostpone, didFinish: didFinish, didChangeDiscovery: didChangeDiscovery)
    }

    private func execute(_ rows: [CleanupRow], _ ctx: CleanupContext, measureOutcome: Bool,
                         browsers: BrowserCleanupHandling? = nil,
                         shouldStart: ((CleanupRow) -> Bool)? = nil,
                         progress: ((CleanupDeletionUpdate) -> Void)? = nil,
                         didPostpone: ((CleanupRow) -> Void)? = nil,
                         didFinish: ((Execution) -> Void)? = nil,
                         didChangeDiscovery: ((UUID, UUID) -> Void)? = nil) -> [Execution] {
        performLock.lock()
        let pass = cache.startGeneration(clearMeasurements: true)
        let approvedPass = pass.previous
        defer {
            browsers?.reopen()
            let finished = cache.startGeneration(clearMeasurements: true)
            if finished.previous == pass.current { didChangeDiscovery?(approvedPass, finished.current) }
            performLock.unlock()
        }
        var refreshedProjects: [DiscoveredProject]?
        func performRow(_ row: CleanupRow, refreshedProjects: inout [DiscoveredProject]?) -> Execution {
            func skipped(_ problem: String, _ next: CleanupNextStep = .scanAgain) -> Execution {
                .init(result: .init(rowID: row.id, done: false, problems: [problem], nextStep: next.text))
            }
            func browserSkipped(_ reason: BrowserCleanupIssue.Reason) -> Execution {
                let issue = BrowserCleanupIssue(name: row.title, reason: reason)
                var execution = skipped(issue.message, .quit(row.title))
                execution.browserIssue = issue
                return execution
            }
            if ctx.isCancelled() {
                return skipped(tx("The operation was canceled.", "Se canceló la operación."))
            }
            guard !row.isMeasuring, row.isSelectable, row.operation != .none, let source = source(for: row.source) else {
                return skipped(row.blockedReason ?? tx("The action is unavailable.", "La acción no está disponible."))
            }
            if let discovery = row.discovery, discovery.home != ctx.home || discovery.generation != approvedPass {
                return skipped(tx("The selection changed. Scan again.", "La selección cambió. Vuelve a buscarla."))
            }
            if case let .projectRegenerable(_, dirs) = row.operation,
               dirs.contains(where: { CleanupFS.overlapsArchives($0.path, home: ctx.home) }) {
                return skipped(tx("The Xcode archives were kept.", "Se conservaron los archivos de Xcode."))
            }
            var context = self.context(for: row, in: ctx)
            context.deletionProgress = progress
            if row.source == .projects {
                if refreshedProjects == nil { refreshedProjects = ctx.refreshProjects() }
                let projects = refreshedProjects ?? []
                context.refreshProjects = { projects }
            }
            let operationRoots = CleanupRules.operationRoots(row)
            let foreignRoot = row.source == .projects && row.revealPath.flatMap {
                CleanupFS.owner(of: $0, lookup: ctx.entryOwner)
            }.map { $0 != getuid() } == true
            func kept(_ message: String) -> Execution {
                .init(result: .init(rowID: row.id, done: false, problems: [message],
                                    nextStep: CleanupNextStep.after(message).text, deletionWasBlocked: true))
            }
            if foreignRoot { return kept(CleanupFS.foreignFilesMessage) }
            for path in operationRoots {
                let ownership = CleanupFS.checkOwnership(in: path, lookup: ctx.entryOwner, isCancelled: ctx.isCancelled)
                if let reason = ownership.problem { return kept(reason) }
            }
            if !row.sharedAccess.users.isEmpty {
                guard row.sharedUseApproved,
                      row.matchesProcessRoots(operationRoots) else { return kept(CleanupRow.sharedUseWarning) }
            }
            context.approvedSharedAccess = row.sharedUseApproved ? row.sharedAccess : .init()
            context.deferChecks = false
            var browserOpened = false
            if row.source == .browsers, let browsers {
                switch browsers.prepare(row, context) {
                case .alreadyIdle: break
                case .closed: context.browserClosedByCala = true
                case .blocked(let reason): return browserSkipped(reason)
                }
                let browserContext = context
                context.browserIsRunning = {
                    browserOpened = browsers.isRunning(row, browserContext)
                    return browserOpened
                }
            }
            if context.browserIsRunning == nil {
                context.runningApps = ctx.refreshRunningApps()
                if let reason = row.appBlockReason(context.runningApps) {
                    return row.source == .browsers ? browserSkipped(.opened) : skipped(reason, .closeApps)
                }
            }
            let roots = CleanupRules.preparedSelectionRoots(row)
            // Direct history removal authorizes processes per conversation, after preflight.
            let checksUsePerConversation: Bool
            if case .removeItems = row.operation, row.conversationItems != nil {
                checksUsePerConversation = true
            } else {
                checksUsePerConversation = false
            }
            if !checksUsePerConversation, let capture = context.liveUsage, !roots.isEmpty {
                guard let snapshot = CleanupFS.UsageRetry()({ capture().flatMap { $0.ownInspectionFailed ? nil : $0 } }) else {
                    return skipped(row.title + ": " + CleanupUse.notChecked)
                }
                guard context.approvedSharedAccess.matches(operationRoots, usage: snapshot, home: context.home) else {
                    return skipped(row.title + ": " + CleanupRow.sharedUseWarning)
                }
                let current = row.users(in: snapshot, roots: roots)
                // Conversations never close Codex, Claude Code or any other process: open ones are kept.
                let canClose = row.conversationItems == nil
                    && current.isSubset(of: row.processUsers) && context.allowProcessTermination
                    && row.processUsers.allSatisfy(\.canTerminate) && row.matchesProcessRoots(roots)
                // Codex conversations are checked again one by one right before each delete:
                // an open conversation is kept there, and the others are still deleted.
                if !current.isEmpty, !canClose, row.conversationItems == nil {
                    return skipped(row.title + ": " + CleanupUse.inUse(by: current), .free(current))
                }
                if !current.isEmpty, canClose {
                    if context.browserIsRunning?() == true { return browserSkipped(.opened) }
                    if context.browserIsRunning == nil, let reason = row.appBlockReason(ctx.refreshRunningApps()) {
                        return row.source == .browsers ? browserSkipped(.opened) : skipped(reason, .closeApps)
                    }
                    progress?(.phase(.closing))
                    guard WorktreeProcessUsage.terminate(current) else {
                        return skipped(row.title + ": " + CleanupUse.notClosed(current), .closeApps)
                    }
                    progress?(.phase(.checking))
                }
            }
            guard measureOutcome else { return .init(result: source.perform(row, context)) }
            let result = source.perform(row, context)
            // The source reports only the bytes from operations it actually completed.
            var execution = Execution(result: result, freed: result.freedBytes ?? 0)
            if !result.done, row.source == .browsers, browserOpened {
                execution.browserIssue = .init(name: row.title, reason: .opened)
            }
            return execution
        }

        let ordered = rows.enumerated().sorted {
            let left = Self.executionOrder($0.element)
            let right = Self.executionOrder($1.element)
            return left == right ? $0.offset < $1.offset : left < right
        }
        var results: [Execution] = []
        func run(_ rows: [CleanupRow], prepare: ((CleanupRow) -> Void)? = nil, postpone: ((CleanupRow) -> Void)? = nil) -> Bool {
            for row in rows {
                guard shouldStart?(row) != false else { return false }
                prepare?(row)
                let execution = performRow(row, refreshedProjects: &refreshedProjects)
                if let postpone, execution.browserIssue?.reason == .timedOut {
                    postpone(row)
                    didPostpone?(row)
                    continue
                }
                results.append(execution)
                didFinish?(execution)
            }
            return true
        }
        let queue = ordered.map(\.element)
        // Only for rows this run can still delete: a stale selection must not close anything.
        let closing = queue.filter { row in
            row.source == .browsers && row.isSelectable && row.operation != .none
                && (row.discovery.map { $0.home == ctx.home && $0.generation == approvedPass } ?? true)
        }
        if !closing.isEmpty, !ctx.isCancelled() { browsers?.beginQuitting(closing, ctx) }
        var late: [CleanupRow] = []
        guard run(queue, postpone: { late.append($0) }), !late.isEmpty else { return results }
        // Still quitting after its turn. Everything else is done, so give the browsers one last shared wait.
        let deadline = ProcessInfo.processInfo.systemUptime + CleanupLimits.lateBrowserQuit
        _ = run(late, prepare: { row in
            _ = browsers?.waitForLateQuits([row], ctx, atMost: max(0, deadline - ProcessInfo.processInfo.systemUptime))
        })
        return results
    }

    private func context(for row: CleanupRow, in ctx: CleanupContext) -> CleanupContext {
        var context = ctx
        var seen = Set(ctx.claimed)
        for path in row.discovery?.claimed ?? [] where seen.insert(path).inserted { context.claimed.append(path) }
        return context
    }

    static func refreshGroup(for row: CleanupRow) -> String {
        let group: String
        switch row.source {
        case .projects: group = row.revealPath ?? row.id
        case .browsers: group = row.requiresClosedApps.first ?? row.id
        case .docker, .agentHistory, .xcode: group = ""
        default: group = row.id
        }
        return row.source.rawValue + ":" + group
    }

    /// Recheck existing candidates in the affected groups. The caller merges them by ID.
    func recheckAfterRemoval(_ rows: [CleanupRow], _ ctx: CleanupContext) -> [CleanupRow] {
        guard !rows.isEmpty, !ctx.isCancelled() else { return [] }
        let pass = cache.beginPass()
        let usage = ctx.liveUsage?()
        let groups = Dictionary(grouping: rows, by: Self.refreshGroup)
        var refreshed: [CleanupRow] = []
        for group in groups.values {
            guard let first = group.first, let source = source(for: first.source),
                  !ctx.isCancelled(), cache.isCurrent(pass) else { continue }
            var context = self.context(for: first, in: ctx)
            context.now = Date()
            context.deferChecks = true
            context.isCancelled = { ctx.isCancelled() || !self.cache.isCurrent(pass) }
            let candidates = source.rediscover(group, context)
            let indexed = Dictionary(candidates.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for old in group {
                guard !context.isCancelled(), let candidate = indexed[old.id],
                      ownedRoots(candidate, context),
                      old.discovery.map({ $0.generation == pass && $0.home == context.home }) ?? true else { continue }
                var row = source.prepareForMeasurement(candidate, context)
                row.discovery = old.discovery
                if row.estimate == nil {
                    row.estimate = self.measure(row, context, during: pass, refresh: true)
                }
                if row.estimate != nil { row = source.prepareMeasured(row, context) }
                row.isMeasuring = false
                row.canonicalSelectionRoots = row.source == .agentHistory
                    ? (row.canonicalSelectionRoots ?? old.canonicalSelectionRoots)
                    : CleanupRules.operationRoots(row).map(WorktreeCleanupCore.realPath)
                if let usage, !usage.ownInspectionFailed {
                    let roots = row.canonicalSelectionRoots ?? []
                    row.reviewActiveUsers(row.users(in: usage, roots: roots))
                    row.sharedAccess = sharedAccess(row, usage, context)
                } else if ctx.liveUsage != nil {
                    row.sharedAccess = old.sharedAccess
                    row.usageInspectionFailed = true
                    row.autoMarkable = false
                    row.warning = row.warning ?? tx("File use could not be checked.", "No se pudo comprobar el uso de los archivos.")
                }
                refreshed.append(row)
            }
        }
        return !ctx.isCancelled() && cache.isCurrent(pass) ? refreshed : []
    }

    private static func executionOrder(_ row: CleanupRow) -> (Int, Int) {
        let rank = priority[row.source]!
        if row.source == .xcode { return (4, rank) }
        // Last, so a browser stays closed for as short a time as possible.
        if row.source == .browsers { return (6, rank) }
        // Removing a stopped container can make additional volumes and images unused.
        // Keep them outside the current prune by handling containers last.
        if row.source == .docker { return (3, row.id == "docker:containers" ? 1 : 0) }
        switch row.operation {
        case .projectRegenerable: return (0, rank)
        case .emptyContents, .removeItems: return (1, rank)
        case .commands: return (2, rank)
        case .none: return (5, rank)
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

/// What the scan learned about one folder.
struct CleanupMeasuredFolder {
    /// What deleting it alone gives back.
    var bytes: Int64
    /// Some of its blocks also belong to files outside, and take `elsewhere`.
    var shared: Bool
    var elsewhere: Int64 = 0
}

/// Space that the backup of a selected worktree can take, never more than the worktree gives back.
struct CleanupBackupCost {
    let roots: [String]
    let bytes: Int64
    /// The size of the worktree when it has not been measured here.
    let size: Int64?
}

/// Debounces changes and measures selected paths together, preserving each offer's exclusions.
final class CleanupSelectionEstimator {
    private typealias Root = DiskEstimate.Root
    /// Replaces the measurement in tests.
    private let measure: (([Root]) -> Int64)?
    private let queue = DispatchQueue(label: "cala.cleanup.selection", qos: .userInitiated)
    private let lock = NSLock()
    private var pending: DispatchWorkItem?
    private var generation = 0
    private var memo: [[Root]: Int64] = [:]
    /// Every folder is walked once per scan. A change of selection only adds what is already known.
    private var surveys: [Root: DiskEstimate.Survey] = [:]
    private var discovery: UUID?

    init(measure: (([String]) -> Int64)? = nil) {
        self.measure = measure.map { measure in
            { roots in
                if roots.allSatisfy({ $0.excluding.isEmpty }) { return measure(roots.map(\.path)) }
                return DiskEstimate.reclaimable(selection: roots, isCancelled: { DiskEstimate.cancellation?() ?? false })
            }
        }
    }

    var measuredFolders: [String: CleanupMeasuredFolder] {
        let known = lock.withLock { surveys }
        var result: [String: CleanupMeasuredFolder] = [:]
        for (root, survey) in known where root.excluding.isEmpty && survey.complete {
            let bytes = survey.reclaimable
            result[root.path] = .init(bytes: bytes, shared: bytes != survey.allocated, elsewhere: survey.allocated - bytes)
            // Foundation drops "/private" from these, and the rows keep the real path.
            if ["/var/", "/tmp/", "/etc/"].contains(where: root.path.hasPrefix) { result["/private" + root.path] = result[root.path] }
        }
        return result
    }

    private func cost(of backup: CleanupBackupCost) -> Int64 {
        let roots = backup.roots.flatMap { Self.canonical([Root(path: $0, excluding: [])]) }
        let known = lock.withLock { roots.compactMap { surveys[$0] } }
        let size = known.isEmpty || known.count < roots.count ? backup.size : known.reduce(0) { $0 + $1.reclaimable }
        return min(backup.bytes, size ?? backup.bytes)
    }

    private func survey(_ roots: [Root], request: Int) -> Int64 {
        let isCancelled = { !self.isCurrent(request) }
        let paths = roots.map(\.path)
        let nested = roots.contains { root in
            paths.contains { $0 != root.path && root.path.hasPrefix($0 == "/" ? "/" : $0 + "/") }
        } || Set(paths).count < paths.count
        // Folders inside each other must be walked together to count their files once.
        if nested { return DiskEstimate.reclaimable(selection: roots, isCancelled: isCancelled) }
        let missing = lock.withLock { roots.filter { surveys[$0] == nil } }
        var next = 0
        let turn = NSLock()
        DispatchQueue.concurrentPerform(iterations: min(CleanupLimits.parallelMeasures, missing.count)) { _ in
            while !isCancelled(), let root = turn.withLock({ () -> Root? in
                guard next < missing.count else { return nil }
                defer { next += 1 }
                return missing[next]
            }), let found = DiskEstimate.survey([root], isCancelled: isCancelled) {
                lock.withLock { if generation == request { surveys[root] = found } }
            }
        }
        guard !isCancelled() else { return 0 }
        var total = DiskEstimate.Survey()
        for survey in lock.withLock({ roots.compactMap { surveys[$0] } }) { total.add(survey) }
        return total.reclaimable
    }

    fileprivate func invalidate(discovery: UUID) {
        lock.lock()
        defer { lock.unlock() }
        generation += 1
        pending?.cancel()
        memo.removeAll()
        surveys.removeAll()
        self.discovery = discovery
    }

    func cancel() {
        lock.withLock {
            generation += 1
            pending?.cancel()
            pending = nil
        }
    }

    func request(exactRoots: [String], additive: Int64, done: @escaping (Int64) -> Void) {
        request(exactRows: [], additionalRoots: exactRoots, additive: additive, done: done)
    }

    /// Additional roots (for example worktrees) are fully selected.
    func request(exactRows: [CleanupRow], additionalRoots: [String] = [], additive: Int64, backups: [CleanupBackupCost] = [],
                 done: @escaping (Int64) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        if let discovery, exactRows.contains(where: { row in
            row.discovery.map { $0.generation != discovery } ?? false
        }) { return }
        generation += 1
        let request = generation
        pending?.cancel()
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.isCurrent(request) else { return }
            var selection = additionalRoots.map { Root(path: $0, excluding: []) }
            for row in exactRows {
                selection += row.measureRoots.map { Root(path: $0, excluding: row.measureExcluding) }
            }
            let roots = Self.canonical(selection)
            guard self.isCurrent(request) else { return }
            let isCancelled = { !self.isCurrent(request) }
            let exact = DiskEstimate.cancellationState.withValue(isCancelled) {
                self.cached(roots) ?? (roots.isEmpty ? 0 : self.measure?(roots) ?? self.survey(roots, request: request))
            }
            self.lock.lock()
            if self.generation == request { self.memo[roots] = exact }
            self.lock.unlock()

            let backup = backups.reduce(Int64(0)) { $0 + self.cost(of: $1) }
            let (total, overflow) = max(0, exact - backup).addingReportingOverflow(max(0, additive))
            DispatchQueue.main.async { [weak self] in
                guard self?.isCurrent(request) == true else { return }
                done(overflow ? Int64.max : total)
            }
        }
        pending = task
        queue.asyncAfter(deadline: .now() + .milliseconds(200), execute: task)
    }

    private static func canonical(_ roots: [Root]) -> [Root] {
        func key(_ path: String) -> String { URL(fileURLWithPath: path).standardizedFileURL.path }
        func contains(_ parent: String, _ path: String) -> Bool {
            parent == path || path.hasPrefix(parent == "/" ? "/" : parent + "/")
        }
        let unique = Set(roots.compactMap { root -> Root? in
            let path = key(root.path)
            let exclusions = Set(root.excluding.map(key))
            guard !exclusions.contains(where: { contains($0, path) }) else { return nil }
            return Root(path: path, excluding: exclusions.filter { contains(path, $0) }.sorted())
        })
        // Only unrestricted ancestors subsume a nested selection. A second offer may deliberately
        // include a subtree that the first offer keeps. The disk walker deduplicates shared inodes.
        let unrestricted = unique.filter { $0.excluding.isEmpty }
        return unique.filter { root in
            !unrestricted.contains { $0 != root && contains($0.path, root.path) }
        }.sorted { a, b in
            a.path == b.path ? a.excluding.lexicographicallyPrecedes(b.excluding) : a.path < b.path
        }
    }

    private func cached(_ roots: [Root]) -> Int64? {
        lock.lock()
        defer { lock.unlock() }
        return memo[roots]
    }

    private func isCurrent(_ request: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation == request
    }
}
