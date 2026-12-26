import CryptoKit
import SwiftUI

/// Count completed sources, then give partial credit for their measured rows.
struct CleanupScanProgress {
    private static let durationKey = "cleanup.lastCompletedScanSeconds"
    private static let sources: [CleanupSourceID] = [.toolCaches, .xcode, .docker, .browsers, .projects, .agentHistory]
    private var fractions: [CleanupSourceID: Double] = [:]
    private var pending: [CleanupSourceID: (remaining: Int, total: Int)] = [:]
    private var reviewed = false
    private let started = ProcessInfo.processInfo.systemUptime
    private let previous = UserDefaults.standard.double(forKey: durationKey)
    var worktrees = (done: 0, total: 0)

    mutating func discovered(_ source: CleanupSourceID, rows: [CleanupRow]) {
        let count = rows.filter(\.isMeasuring).count
        if count == 0 { finish(source) }
        else {
            pending[source] = (count, count)
            fractions[source] = 0.5
        }
    }

    mutating func measured(_ source: CleanupSourceID) {
        guard var batch = pending[source] else { return }
        batch.remaining -= 1
        pending[source] = batch
        if batch.remaining == 0 { finish(source) }
        else { fractions[source] = 1 - 0.5 * Double(batch.remaining) / Double(batch.total) }
    }

    mutating func finish(_ source: CleanupSourceID) {
        fractions[source] = 1
        pending.removeValue(forKey: source)
        recordIfComplete()
    }

    mutating func finishOffers() {
        for source in Self.sources where fractions[source] != 1 { finish(source) }
    }

    mutating func finishReview() {
        reviewed = true
        recordIfComplete()
    }

    private func recordIfComplete() {
        guard reviewed, fractions[.worktrees] == 1, Self.sources.allSatisfy({ fractions[$0] == 1 }) else { return }
        UserDefaults.standard.set(ProcessInfo.processInfo.systemUptime - started, forKey: Self.durationKey)
    }

    func loading(_ section: String) -> Bool {
        switch section {
        case "worktrees": return fractions[.worktrees] != 1
        case "conversations": return fractions[.agentHistory] != 1
        case "temporary": return fractions[.browsers] != 1
        case "programming": return [CleanupSourceID.projects, .toolCaches, .docker, .xcode].contains { fractions[$0] != 1 }
        default: return false
        }
    }

    var fraction: Double {
        let copies = fractions[.worktrees] ?? min(0.95, Double(worktrees.done) / Double(max(1, worktrees.total)))
        return (Self.sources.reduce(0) { $0 + (fractions[$1] ?? 0) } + copies + (reviewed ? 1 : 0))
            / Double(Self.sources.count + 2)
    }

    var phase: String {
        if worktrees.total > 0, worktrees.done < worktrees.total, loading("worktrees") {
            return tx("Analyzing worktrees · \(worktrees.done) of \(worktrees.total)",
                      "Analizando worktrees · \(worktrees.done) de \(worktrees.total)")
        }
        let sizing = Self.sources.filter { pending[$0] != nil }.compactMap { source -> String? in
            switch source {
            case .browsers: return tx("browser caches", "cachés de navegadores")
            case .projects: return tx("project dependencies", "dependencias de proyectos")
            case .toolCaches: return tx("tool caches", "cachés de herramientas")
            case .xcode: return "Xcode"
            case .docker: return "Docker"
            case .agentHistory: return tx("conversations", "conversaciones")
            default: return nil
            }
        } + (worktrees.total > 0 && loading("worktrees") ? ["worktrees"] : [])
        if !sizing.isEmpty {
            let names = sizing.joined(separator: ", ")
            return tx("Measuring " + names, "Midiendo " + names)
        }
        let next = Self.sources.first { fractions[$0] != 1 }
        switch next {
        case .browsers: return tx("Measuring browser caches", "Midiendo cachés de navegadores")
        case .agentHistory: return tx("Looking for old conversations", "Buscando conversaciones antiguas")
        case .projects: return tx("Checking project dependencies", "Revisando dependencias de proyectos")
        case .docker: return tx("Checking Docker", "Revisando Docker")
        case .xcode: return tx("Checking Xcode", "Revisando Xcode")
        case .toolCaches: return tx("Measuring tool caches", "Midiendo cachés de herramientas")
        default: return loading("worktrees") ? tx("Checking worktrees", "Revisando worktrees")
            : tx("Looking for large files", "Buscando archivos grandes")
        }
    }

    var remaining: String? {
        guard previous > 0, previous < Double(Int.max) else { return nil }
        let seconds = Int(ceil(previous - (ProcessInfo.processInfo.systemUptime - started)))
        guard seconds > 0 else { return nil }
        return tx("About \(seconds) s left", "Quedan unos \(seconds) s")
    }
}

final class CleanupProgressObservation: ObservableObject {
    @Published var value = CleanupScanProgress()
}

struct CleanupProgressView: View {
    @ObservedObject var observation: CleanupProgressObservation
    private var progress: CleanupScanProgress { observation.value }
    var body: some View {
        ProgressView(value: progress.fraction) {
            HStack {
                Text(progress.phase)
                Spacer()
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    if let remaining = progress.remaining { Text(remaining) }
                }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .progressViewStyle(.linear)
    }
}

struct CleanupSkeleton: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        VStack(spacing: 12) {
            ForEach([CGFloat(155), 215], id: \.self) { width in
                HStack(spacing: 12) {
                    CleanupGroupCheckbox(title: CleanupWindowText.calculating, selection: .off, enabled: false) {}
                    HStack {
                        Capsule().frame(width: width, height: 9)
                        Spacer()
                        Capsule().frame(width: 60, height: 9)
                    }
                    .foregroundStyle(.secondary)
                    .opacity(pulse ? 0.32 : 0.15)
                }
            }
        }
        .padding(.leading, 30).padding(.trailing, 16).padding(.vertical, 12)
        .accessibilityHidden(true)
        .onAppear {
            if !reduceMotion {
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { pulse = true }
            }
        }
    }
}

struct CleanupDeletionBreakdown: Equatable {
    struct Estimate: Equatable {
        var bytes: Int64 = 0
        var incomplete = false

        var text: String {
            let size = diskBytes(bytes)
            if !incomplete { return size }
            if bytes > 0 { return tx("At least \(size)", "Al menos \(size)") }
            return tx("Size unavailable", "Tamaño no disponible")
        }

        mutating func add(_ estimated: Int64?) {
            incomplete = incomplete || estimated == nil
            bytes = Self.sum(bytes, estimated ?? 0)
        }

        static func sum(_ a: Int64, _ b: Int64) -> Int64 {
            let (value, overflow) = a.addingReportingOverflow(b)
            return overflow ? Int64.max : value
        }
    }

    var selected: Estimate
    /// What Cala's deletions gave back. Never the change of the whole disk, which other apps also move.
    var deleted: Int64
    var retained = Estimate()
    var pending = Estimate()
    /// Deleted inside Docker, whose virtual machine returns the space on its own schedule.
    var later: Int64 = 0

    /// Deleted names whose files are still on disk under another name.
    var sharedElsewhere: Int64 = 0

    /// Promised but neither recovered nor kept. Negative when more came back than promised.
    var difference: Int64 {
        guard !selected.incomplete, !retained.incomplete, !pending.incomplete else { return 0 }
        return selected.bytes - deleted - retained.bytes - pending.bytes - later
    }

    /// The same figures rounded together, so what the sheet shows adds up to the last digit.
    var rounded: Self {
        guard !selected.incomplete, !retained.incomplete, !pending.incomplete else { return self }
        let unit: Int64 = selected.bytes >= 1_000_000_000 ? 10_000_000 : selected.bytes >= 1_000_000 ? 100_000 : 1_000
        let gap = abs(difference) < unit ? 0 : difference
        let left = (selected.bytes + unit / 2) / unit + (max(0, -gap) + unit / 2) / unit
        let parts = [deleted, retained.bytes, pending.bytes, later, max(0, gap)]
        // A part too small for the unit keeps its own figure instead of showing as nothing.
        var units = parts.map { $0 < unit ? 0 : $0 / unit }
        let order = parts.indices.filter { parts[$0] >= unit }.sorted { parts[$0] % unit > parts[$1] % unit }
        let small = parts.reduce(0) { $0 + ($1 < unit ? $1 : 0) }
        var missing = left - (small + unit / 2) / unit - units.reduce(0, +)
        while missing > 0, !order.isEmpty {
            for index in order where missing > 0 { units[index] += 1; missing -= 1 }
        }
        while missing < 0, let index = units.indices.max(by: { units[$0] < units[$1] }), units[index] > 0 {
            units[index] -= 1
            missing += 1
        }
        func shown(_ index: Int) -> Int64 { parts[index] < unit ? parts[index] : units[index] * unit }
        var result = self
        result.selected.bytes = selected.bytes < unit ? selected.bytes : (selected.bytes + unit / 2) / unit * unit
        result.deleted = shown(0)
        result.retained.bytes = shown(1)
        result.pending.bytes = shown(2)
        result.later = shown(3)
        result.shownDifference = gap > 0 ? units[4] * unit : -((max(0, -gap) + unit / 2) / unit * unit)
        return result
    }

    /// Only set by `rounded`.
    private(set) var shownDifference: Int64 = 0

    struct Line: Equatable {
        let title: String
        let size: String
        var note: String? = nil
    }

    var lines: [Line] {
        let shown = rounded
        var lines = [Line(title: tx("Selected", "Seleccionado"), size: shown.selected.text),
                     Line(title: tx("Deleted", "Borrado"), size: diskBytes(shown.deleted))]
        if retained.bytes > 0 || retained.incomplete { lines.append(.init(title: tx("Kept", "Conservado"), size: shown.retained.text)) }
        if pending.bytes > 0 || pending.incomplete { lines.append(.init(title: tx("Not run", "Sin ejecutar"), size: shown.pending.text)) }
        if later > 0 {
            lines.append(.init(title: tx("Deleted in Docker", "Borrado en Docker"), size: diskBytes(shown.later),
                               note: CleanupText.dockerSpaceDelay.text()))
        }
        if shown.shownDifference > 0 {
            lines.append(.init(title: tx("Not recovered", "Sin recuperar"), size: diskBytes(shown.shownDifference),
                               note: sharedElsewhere >= difference
                                   ? tx("Other files that stay still use that space.", "Otros archivos que se quedan siguen usando ese espacio.")
                                   : tx("Those files changed after the scan, or share their space with files that stay.",
                                        "Esos archivos cambiaron después del análisis o comparten su espacio con otros que se quedan.")))
        } else if shown.shownDifference < 0 {
            lines.append(.init(title: tx("Recovered on top", "Recuperado de más"), size: diskBytes(-shown.shownDifference),
                               note: tx("There was more than the scan measured.", "Había más de lo que midió el análisis.")))
        }
        return lines
    }
}

/// Works out what a deletion gave back. Deleting a file whose blocks also belong to another one frees nothing,
/// so folders that share space are measured right before and, when something stayed, right after.
struct CleanupRecoveredSpace {
    struct Before {
        let roots: [String]
        let bytes: Int64
        let shared: Bool
    }

    /// Folders already measured for the selection.
    var known: [String: (bytes: Int64, shared: Bool)] = [:]

    /// Nil when there is nothing to measure, so the deletion's own count stands.
    func before(_ roots: [String]) -> Before? {
        guard !roots.isEmpty else { return nil }
        let measured = roots.compactMap { known[$0] }
        if measured.count == roots.count, measured.allSatisfy({ !$0.shared }) {
            return .init(roots: roots, bytes: measured.reduce(0) { $0 + $1.bytes }, shared: false)
        }
        var info = stat()
        guard roots.allSatisfy({ lstat($0, &info) == 0 }), let survey = Self.survey(roots), survey.complete else { return nil }
        return .init(roots: roots, bytes: survey.reclaimable, shared: survey.isShared)
    }

    func recovered(recorded: Int64?, done: Bool, before: Before?) -> Int64 {
        guard let before, before.shared || (done && recorded == nil) else { return max(0, recorded ?? 0) }
        if done, let recorded { return min(max(0, recorded), before.bytes) }
        if recorded == 0 || (!done && recorded == nil) { return 0 }
        let freed = max(0, before.bytes - (Self.survey(before.roots)?.reclaimable ?? before.bytes))
        return min(recorded ?? freed, freed)
    }

    static func survey(_ roots: [String]) -> DiskEstimate.Survey? {
        DiskEstimate.survey(roots.map { .init(path: $0, excluding: []) }, isCancelled: { false })
    }

    /// What each folder that stayed still takes, counting space they share only once.
    static func remaining(_ items: [(id: String, roots: [String])]) -> [String: Int64] {
        var total = DiskEstimate.Survey(), previous: Int64 = 0, result: [String: Int64] = [:]
        for item in items {
            guard let survey = survey(item.roots) else { continue }
            total.add(survey)
            result[item.id] = total.reclaimable - previous
            previous = total.reclaimable
        }
        return result
    }
}

/// The deletion worker records every transition. The sheet samples the latest state.
final class CleanupDeletionRun: @unchecked Sendable {
    struct Item: Identifiable {
        let id: String
        let name: String
        let path: String?
        var estimatedBytes: Int64? = nil
        /// Docker returns the space later, from inside its virtual machine.
        var recoversLater = false
        /// What the cleanup history records for this item. Without it the history uses the fields above.
        var history: CleanupHistory.ItemInfo? = nil

        var historyInfo: CleanupHistory.ItemInfo {
            history ?? .init(id: id, title: name, paths: path.map { [$0] } ?? [], estimatedBytes: estimatedBytes)
        }
    }

    struct Files: Equatable {
        let deleted: Int
        let total: Int
    }

    enum State: Equatable {
        case pending
        case running(CleanupDeletionPhase, Files?)
        case deleted(Int64)
        case partial(CleanupPartialDeletion)
        case notExecuted(String)
        case kept(String)
        case failed(String)
    }

    struct Completion {
        let result: CleanupResult
        let removedWorktrees: Set<String>
        let processedOfferIDs: [String]
        /// How the free space of the whole disk moved meanwhile. Only for the history: other apps write too.
        var diskChange: Int64? = nil
        var discovery: (previous: UUID, current: UUID)? = nil
    }

    struct Snapshot {
        let items: [Item]
        let selectedEstimate: CleanupDeletionBreakdown.Estimate
        var states: [String: State] = [:]
        var deletedBytes: [String: Int64] = [:]
        var nextSteps: [String: String] = [:]
        /// Measured after the cleanup for what stayed and shares its space.
        var remainingBytes: [String: Int64] = [:]
        var current: Item?
        var currentBytes: Int64 = 0
        var currentTotal: Int64 = 0
        /// An app that is still quitting, and for how many seconds Cala has waited.
        var waiting: (name: String, seconds: Int)?
        /// What the current item is waiting for, in the source's own words.
        var waitingMessage: String?
        var deleted = 0
        var partial = 0
        var notExecuted = 0
        var kept = 0
        var failed = 0
        var freed: Int64 = 0
        var elapsed = 0
        var cancellationRequested = false
        var completion: Completion?
        var count: Int { deleted + partial + notExecuted + kept + failed }
        var pending: Int { items.count - count - (current == nil ? 0 : 1) }

        func state(for item: Item) -> State { states[item.id] ?? .pending }

        func remainingEstimate(for item: Item) -> Int64? {
            remainingBytes[item.id] ?? item.estimatedBytes.map { max(0, $0 - (deletedBytes[item.id] ?? 0)) }
        }

        /// What the owner can do about an item that is still there.
        func nextStep(for item: Item) -> String? {
            switch state(for: item) {
            case .kept: return nextSteps[item.id] ?? CleanupNextStep.scanAgain.text
            case .failed, .partial: return nextSteps[item.id] ?? CleanupNextStep.tryAgain.text
            default: return nil
            }
        }

        /// Items that need the owner's attention come first.
        var reportOrder: [Item] {
            func rank(_ item: Item) -> Int {
                switch state(for: item) {
                case .failed: return 0
                case .partial: return 1
                case .kept: return 2
                case .notExecuted: return 3
                case .deleted: return 5
                default: return 4
                }
            }
            return items.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
        }

        /// Progress by size, so one large folder does not look stuck and many small ones do not look finished.
        var fraction: Double {
            let known = items.compactMap(\.estimatedBytes)
            let usual = Double(max(1, known.isEmpty ? 1 : known.reduce(0, { CleanupDeletionBreakdown.Estimate.sum($0, $1) }) / Int64(known.count)))
            var total = 0.0, done = 0.0
            for item in items {
                // Even an empty item takes a check, so it moves the bar a little.
                let weight = max(item.estimatedBytes.map(Double.init) ?? usual, usual / 50)
                total += weight
                switch state(for: item) {
                case .pending: break
                case let .running(_, files):
                    let size = currentTotal > 0 ? currentTotal : item.estimatedBytes ?? 0
                    let byBytes = size > 0 ? Double(currentBytes) / Double(size) : 0
                    let byFiles = files.map { $0.total > 0 ? Double($0.deleted) / Double($0.total) : 0 } ?? 0
                    done += weight * min(1, currentBytes > 0 ? byBytes : byFiles)
                default: done += weight
                }
            }
            return total > 0 ? min(1, done / total) : 0
        }

        var breakdown: CleanupDeletionBreakdown {
            var totals = CleanupDeletionBreakdown(selected: selectedEstimate, deleted: freed)
            for item in items {
                switch state(for: item) {
                case let .partial(partial) where partial.notRun != nil:
                    totals.pending.add(remainingEstimate(for: item))
                    if item.recoversLater { totals.later = CleanupDeletionBreakdown.Estimate.sum(totals.later, deletedBytes[item.id] ?? 0) }
                case .kept, .failed, .partial, .notExecuted:
                    totals.retained.add(remainingEstimate(for: item))
                    if item.recoversLater { totals.later = CleanupDeletionBreakdown.Estimate.sum(totals.later, deletedBytes[item.id] ?? 0) }
                case .pending, .running: totals.pending.add(remainingEstimate(for: item))
                case .deleted:
                    guard item.recoversLater else { break }
                    // What Docker says it freed or, when it could not say, what the scan measured.
                    let bytes = deletedBytes[item.id] ?? 0
                    totals.later = CleanupDeletionBreakdown.Estimate.sum(totals.later, bytes > 0 ? bytes : item.estimatedBytes ?? 0)
                }
            }
            return totals
        }
    }

    private struct Active {
        let item: Item
        let started: TimeInterval
        var phases: [(CleanupDeletionPhase, TimeInterval)] = [(.checking, 0)]
        var files: Files?
        var phase: CleanupDeletionPhase { phases.last?.0 ?? .checking }
    }

    private let lock = NSLock()
    private let clock: () -> TimeInterval
    private let logger: (String) -> Void
    private let history: CleanupHistory.Run?
    private let started: TimeInterval
    private var latest: Snapshot
    private var active: Active?
    private var revision = 0

    init(items: [Item], selection: CleanupSummary? = nil, clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         logger: @escaping (String) -> Void = log, history: CleanupHistory.Run? = nil) {
        self.clock = clock
        self.logger = logger
        self.history = history
        started = clock()
        var estimate = CleanupDeletionBreakdown.Estimate()
        if let selection {
            estimate.bytes = CleanupDeletionBreakdown.Estimate.sum(selection.freed, selection.estimatedFreed)
            estimate.incomplete = selection.incomplete || selection.isProvisional
        } else {
            for item in items { estimate.add(item.estimatedBytes) }
        }
        latest = Snapshot(items: items, selectedEstimate: estimate)
    }

    func requestCancel() {
        lock.withLock {
            guard !latest.cancellationRequested, latest.completion == nil else { return }
            latest.cancellationRequested = true
            revision += 1
        }
    }

    /// True once the owner cancels, until the current item starts losing files. From then on it is finished, so
    /// canceling never leaves an item half deleted.
    func shouldStopPreparing() -> Bool {
        lock.withLock { latest.cancellationRequested && active?.phases.contains { $0.0 == .deleting } != true }
    }

    func reportWaiting(_ name: String, _ elapsed: TimeInterval) {
        lock.withLock {
            guard active != nil, latest.completion == nil else { return }
            latest.waiting = (name, Int(elapsed))
            revision += 1
        }
    }

    /// Only call between items.
    func begin(_ item: Item) -> Bool {
        lock.withLock {
            guard !latest.cancellationRequested, latest.completion == nil, active == nil,
                  latest.state(for: item) == .pending else { return false }
            active = Active(item: item, started: clock())
            latest.current = item
            latest.currentBytes = 0
            latest.currentTotal = 0
            latest.states[item.id] = .running(.checking, nil)
            revision += 1
            history?.beginItem(item.historyInfo)
            return true
        }
    }

    /// Puts the current item back in the queue. Only valid while nothing of it has been deleted.
    func abandon() {
        lock.withLock {
            guard let item = active?.item else { return }
            active = nil
            latest.states[item.id] = nil
            latest.current = nil
            latest.waiting = nil
            latest.waitingMessage = nil
            latest.currentBytes = 0
            latest.currentTotal = 0
            revision += 1
            history?.abandonItem()
        }
    }

    func setRemaining(_ bytes: [String: Int64]) {
        lock.withLock {
            latest.remainingBytes.merge(bytes) { $1 }
            revision += 1
        }
    }

    func report(_ update: CleanupDeletionUpdate) {
        lock.withLock {
            guard let item = active?.item else { return }
            latest.waitingMessage = nil
            switch update {
            case let .waiting(message): latest.waitingMessage = message
            case let .phase(phase):
                guard let current = active, current.phase != phase else { return }
                active?.phases.append((phase, clock() - current.started))
                latest.waiting = nil
            case let .filesDeleted(deleted, total):
                active?.files = Files(deleted: deleted, total: total)
            case let .bytesDeleted(bytes, total):
                latest.currentTotal = max(latest.currentTotal, total)
                let limit = latest.currentTotal > 0 ? latest.currentTotal : Int64.max
                latest.currentBytes = max(latest.currentBytes, min(max(0, bytes), limit))
            }
            if let active { latest.states[item.id] = .running(active.phase, active.files) }
            revision += 1
        }
    }

    func finish(deleted: Bool, bytes: Int64, reason: String?, kept: Bool? = nil,
                partial: CleanupPartialDeletion? = nil, nextStep: String? = nil) {
        let line: String? = lock.withLock {
            guard let active else { return nil }
            let state: State
            let logResult: String
            var historyResult = "failed"
            var historyReason = reason
            let bytes = max(0, bytes)
            if deleted {
                state = .deleted(bytes)
                latest.deleted += 1
                logResult = "deleted bytes=\(bytes)"
                historyResult = "deleted"
                historyReason = nil
            } else if let partial {
                state = .partial(partial)
                latest.partial += 1
                logResult = "partial bytes=\(bytes)"
                historyResult = "partial"
                historyReason = partial.detail
            } else if kept ?? active.phase.isPreparation {
                state = .kept(reason ?? tx("The item changed or could not be checked.", "El elemento cambió o no se pudo comprobar."))
                latest.kept += 1
                logResult = "kept reason=safety check"
                historyResult = "kept"
                historyReason = reason ?? tx("The item changed or could not be checked.", "El elemento cambió o no se pudo comprobar.")
            } else {
                state = .failed(reason ?? tx("Cala could not complete the operation.", "Cala no pudo completar la operación."))
                latest.failed += 1
                historyReason = reason ?? tx("Cala could not complete the operation.", "Cala no pudo completar la operación.")
                switch active.phase {
                case .checking: logResult = "failed reason=preparation"
                case .closing: logResult = "failed reason=closing processes"
                case .backingUp: logResult = "failed reason=backup creation"
                case .verifying: logResult = "failed reason=backup verification"
                case .deleting: logResult = "failed reason=file or tool operation"
                }
            }
            latest.states[active.item.id] = state
            latest.deletedBytes[active.item.id] = bytes
            // Docker's space stays inside its virtual disk for now.
            if !active.item.recoversLater { latest.freed = CleanupDeletionBreakdown.Estimate.sum(latest.freed, bytes) }
            if !deleted { latest.nextSteps[active.item.id] = nextStep }
            latest.current = nil
            latest.waiting = nil
            latest.waitingMessage = nil
            latest.currentBytes = 0
            latest.currentTotal = 0
            self.active = nil
            revision += 1
            var phases: [String: TimeInterval] = [:]
            for (index, phase) in active.phases.enumerated() {
                let end = index + 1 < active.phases.count ? active.phases[index + 1].1 : clock() - active.started
                phases[phase.0.rawValue, default: 0] += max(0, end - phase.1)
            }
            history?.finishItem(result: historyResult, freedBytes: bytes, reason: historyReason, phases: phases)
            return Self.logLine(item: active.item, start: active.started,
                                phases: active.phases, result: logResult, elapsed: clock() - active.started)
        }
        if let line { logger(line) }
    }

    func markPendingNotExecuted(reason: String) {
        lock.withLock {
            for item in latest.items where latest.state(for: item) == .pending {
                latest.states[item.id] = .notExecuted(reason)
                latest.notExecuted += 1
            }
            revision += 1
        }
    }

    func complete(_ completion: Completion) {
        if let history {
            // Queue the entire selection before the result becomes visible.
            let unrun = lock.withLock {
                latest.items.compactMap { item -> (Item, String?)? in
                    switch latest.state(for: item) {
                    case .pending: return (item, nil)
                    case let .notExecuted(reason): return (item, reason)
                    default: return nil
                    }
                }
            }
            let fallback = tx("Not run.", "No se ejecutó.")
            for (item, reason) in unrun { history.skipItem(item.historyInfo, reason: reason ?? fallback) }
            history.end(measuredFreedBytes: completion.diskChange,
                        canceled: snapshot().cancellationRequested)
        }
        lock.withLock {
            latest.elapsed = Int(max(0, clock() - started))
            latest.completion = completion
            revision += 1
        }
    }

    func snapshot() -> Snapshot {
        lock.withLock { snapshotLocked() }
    }

    private func snapshotLocked() -> Snapshot {
        var snapshot = latest
        if snapshot.completion == nil { snapshot.elapsed = Int(max(0, clock() - started)) }
        return snapshot
    }

    func observe(_ receive: @escaping (Snapshot) -> Void) {
        sample(after: .now(), previous: nil, receive)
    }

    private func sample(after deadline: DispatchTime, previous: (revision: Int, elapsed: Int)?,
                        _ receive: @escaping (Snapshot) -> Void) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: deadline) {
            let (snapshot, revision) = self.lock.withLock { (self.snapshotLocked(), self.revision) }
            let current = (revision, snapshot.elapsed)
            guard previous?.revision != revision || previous?.elapsed != snapshot.elapsed else {
                self.sample(after: .now() + .milliseconds(100), previous: current, receive)
                return
            }
            DispatchQueue.main.async {
                receive(snapshot)
                // Schedule from delivery so a busy main queue cannot accumulate a burst of updates.
                if snapshot.completion == nil {
                    self.sample(after: .now() + .milliseconds(100), previous: current, receive)
                }
            }
        }
    }

    private static func logLine(item: Item, start: TimeInterval, phases: [(CleanupDeletionPhase, TimeInterval)],
                                result: String, elapsed: TimeInterval) -> String {
        // Filesystem and tool errors can include arbitrary paths. Log the operation that stopped instead.
        let rawName = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let pathLike = rawName.hasPrefix("/") || rawName.hasPrefix("~/") || rawName.contains("file://")
            || rawName.contains(" /") || rawName.contains(" ~/") || rawName.contains("\\")
        let name = pathLike ? "<path>" : Redactor.clean(rawName).components(separatedBy: .controlCharacters).joined(separator: " ")
        let hash = item.path.map {
            SHA256.hash(data: Data($0.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        } ?? "-"
        let timeline = phases.map { phase, offset in "\(phase.rawValue)@\(String(format: "%.3f", offset))s" }
        return "cleanup item=\(String(name.prefix(160)).debugDescription) path=\(hash) start_uptime=\(String(format: "%.3f", start))"
            + " phases=\(timeline.joined(separator: ",")) result=\(result) elapsed=\(String(format: "%.3f", elapsed))s"
    }
}

final class CleanupDeletionObservation: ObservableObject {
    @Published var value: CleanupDeletionRun.Snapshot?
}

struct CleanupDeletionView: View {
    @ObservedObject var observation: CleanupDeletionObservation
    let cancel: () -> Void
    let dismiss: () -> Void

    var body: some View {
        if let progress = observation.value {
            content(progress)
        } else {
            ProgressView(tx("Freeing up space…", "Liberando espacio…"))
                .padding(22)
                .frame(width: 560)
                .interactiveDismissDisabled()
        }
    }

    private func content(_ progress: CleanupDeletionRun.Snapshot) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let completion = progress.completion {
                Text(progress.cancellationRequested && progress.pending > 0
                     ? tx("Cleanup canceled", "Limpieza cancelada") : completion.result.title)
                    .font(.title2.weight(.semibold))
                Text(tx("Deleted: \(progress.deleted) · Kept: \(progress.kept) · Failed: \(progress.failed) · Pending: \(progress.pending)",
                        "Borrados: \(progress.deleted) · Conservados: \(progress.kept) · Fallidos: \(progress.failed) · Pendientes: \(progress.pending)"))
                    .font(.callout.monospacedDigit())
                if progress.partial > 0 {
                    Text(tx("Partly deleted: \(progress.partial)", "Borrados en parte: \(progress.partial)")).font(.caption)
                }
                if progress.notExecuted > 0 {
                    Text(tx("Not run: \(progress.notExecuted)", "No se ejecutaron: \(progress.notExecuted)")).font(.caption)
                }
            } else {
                Text(tx("Freeing up space…", "Liberando espacio…")).font(.headline)
                if let current = progress.current, case let .running(phase, files) = progress.state(for: current) {
                    Text(current.name).font(.subheadline.weight(.semibold)).lineLimit(2)
                    Text(phase.title(item: min(progress.count + 1, progress.items.count), of: progress.items.count))
                        .font(.callout.monospacedDigit())
                    if let waiting = progress.waiting {
                        Text(tx("Waiting for \(waiting.name) to quit · \(waiting.seconds) s",
                                "Esperando a que se cierre \(waiting.name) · \(waiting.seconds) s"))
                            .font(.caption.monospacedDigit())
                    } else if let message = progress.waitingMessage {
                        Text(message).font(.caption)
                    } else if let files, files.total > 0 {
                        Text(tx("\(files.deleted) of \(files.total) files deleted",
                                "\(files.deleted) de \(files.total) archivos borrados"))
                            .font(.caption.monospacedDigit())
                    }
                }
                ProgressView(value: progress.fraction) {
                    Text(tx("\(progress.count) of \(progress.items.count) done",
                            "\(progress.count) de \(progress.items.count) listos"))
                        .font(.caption.monospacedDigit())
                }
            }
            if let breakdown = progress.completion?.result.breakdown {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 4) {
                    ForEach(breakdown.lines, id: \.title) { line in
                        GridRow {
                            Text(line.title)
                            Text(line.size).gridColumnAlignment(.trailing)
                            Text(line.note ?? "").font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .font(.callout.monospacedDigit())
            } else {
                metrics(progress)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if let warnings = progress.completion?.result.integrityWarnings {
                        ForEach(warnings.indices, id: \.self) { index in
                            Label(warnings[index], systemImage: "exclamationmark.triangle.fill")
                                .font(.callout.weight(.medium)).foregroundStyle(.orange)
                        }
                    }
                    ForEach(progress.completion == nil ? progress.items : progress.reportOrder) { item in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.name).font(.callout.weight(.medium))
                            Text(stateText(progress.state(for: item), of: item, remaining: progress.remainingEstimate(for: item)))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            if let next = progress.nextStep(for: item) { Text(next).font(.caption) }
                        }
                        .accessibilityElement(children: .combine)
                    }
                    if let notes = progress.completion?.result.notes, !notes.isEmpty {
                        DisclosureGroup(tx("Cleanup details", "Detalles de la limpieza")) {
                            VStack(alignment: .leading, spacing: 5) {
                                ForEach(notes.indices, id: \.self) { index in
                                    Text(notes[index]).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }.font(.callout)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 220)
            HStack {
                if progress.completion == nil, progress.cancellationRequested {
                    Text(tx("Stopping after the current item finishes…", "Se detendrá cuando termine el elemento actual…"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if progress.completion != nil {
                    Button(CleanupWindowText.done, action: dismiss).keyboardShortcut(.defaultAction)
                } else {
                    Button(CleanupWindowText.cancel, action: cancel)
                        .keyboardShortcut(.cancelAction)
                        .disabled(progress.cancellationRequested)
                }
            }
        }
        .progressViewStyle(.linear)
        .padding(22)
        .frame(width: 560)
        .interactiveDismissDisabled(progress.completion == nil)
    }

    private func metrics(_ progress: CleanupDeletionRun.Snapshot) -> some View {
        let size = diskBytes(progress.freed)
        let duration = Duration.seconds(progress.elapsed).formatted(.time(pattern: .hourMinuteSecond))
        return HStack {
            Text(progress.completion?.result.freedText ?? tx("Freed so far: \(size)", "Liberado hasta ahora: \(size)"))
            Spacer()
            Text(tx("Elapsed: \(duration)", "Tiempo transcurrido: \(duration)"))
        }
        .font(.callout.monospacedDigit())
    }

    private func stateText(_ state: CleanupDeletionRun.State, of item: CleanupDeletionRun.Item, remaining: Int64?) -> String {
        switch state {
        case .pending: return tx("Pending", "Pendiente")
        case .running: return tx("In progress", "En curso")
        case let .deleted(bytes):
            let size = diskBytes(bytes)
            if item.recoversLater { return tx("Deleted · \(size) freed inside Docker", "Borrado · \(size) liberados dentro de Docker") }
            return tx("Deleted · \(size) freed", "Borrado · \(size) liberados")
        case let .partial(partial):
            return tx("Partly deleted: \(partial.detail)", "Borrado en parte: \(partial.detail)")
        case let .notExecuted(reason):
            return tx("Not run: \(reason)", "No se ejecutó: \(reason)")
        case let .kept(reason):
            let size = CleanupDeletionBreakdown.Estimate(bytes: remaining ?? 0, incomplete: remaining == nil).text
            return tx("Kept · \(size) (estimated) · \(reason)", "Conservado · \(size) (estimado) · \(reason)")
        case let .failed(reason):
            let size = CleanupDeletionBreakdown.Estimate(bytes: remaining ?? 0, incomplete: remaining == nil).text
            return tx("Failed · \(size) kept (estimated) · \(reason)", "Falló · \(size) conservados (estimado) · \(reason)")
        }
    }
}
