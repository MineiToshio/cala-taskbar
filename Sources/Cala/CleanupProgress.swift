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

    /// Why a promise and its result differ. Only what is proven has a cause: the rest is said to be unknown.
    enum Cause: CaseIterable {
        case backup, docker, shared, unmeasured, unknown
    }

    var selected: Estimate
    /// What Cala's deletions gave back. Never the change of the whole disk, which other apps also move.
    var deleted: Int64
    var retained = Estimate()
    var pending = Estimate()
    /// Deleted inside Docker, whose virtual machine returns the space on its own schedule.
    var later: Int64 = 0
    /// What the scan measured for Docker items that were deleted without Docker saying how much they freed.
    var laterEstimated: Int64 = 0
    /// What this run wrote to be able to recover the work it deleted.
    var backup: Int64 = 0
    /// What kept items take now beyond their part of the selection.
    var grown: Int64 = 0
    var shortfalls: [Cause: Int64] = [:]
    var extras: [Cause: Int64] = [:]

    /// Promised space with no cause yet.
    var unexplained: Int64 { max(0, balanced.shortfalls[.unknown, default: 0] - shortfalls[.unknown, default: 0]) }

    private var isKnown: Bool { !selected.incomplete && !retained.incomplete && !pending.incomplete }

    /// Both sides of the same sum: selected + backup + extras = everything else.
    private var balanced: (shortfalls: [Cause: Int64], extras: [Cause: Int64]) {
        guard isKnown else { return ([:], [:]) }
        let rest = selected.bytes + backup + extras.values.reduce(0, +) - deleted - retained.bytes - pending.bytes
            - later - laterEstimated - shortfalls.values.reduce(0, +)
        var result = (shortfalls: shortfalls, extras: extras)
        if rest > 0 { result.shortfalls[.unknown, default: 0] += rest }
        if rest < 0 { result.extras[.unknown, default: 0] -= rest }
        return result
    }

    /// Promised but neither recovered nor kept. Negative when more came back than promised.
    var difference: Int64 {
        let sides = balanced
        return sides.shortfalls.values.reduce(0, +) - sides.extras.values.reduce(0, +)
    }

    struct Line: Equatable {
        let title: String
        let size: String
        var note: String? = nil
        /// The figure exactly as shown.
        var shown: Int64 = 0
    }

    /// One unit for every figure, no finer than what `diskBytes` prints, so what the sheet shows adds up to the last digit.
    private static func unit(for largest: Int64) -> Int64 {
        switch largest {
        case 1_000_000_000_000...: return 10_000_000_000
        case 1_000_000_000...: return 10_000_000
        case 1_000_000...: return 100_000
        // `diskBytes` prints 999 bytes as "1 kB".
        case 999...: return 1_000
        default: return 1
        }
    }

    /// Shares `total` units among the parts, the largest remainders first. A part too small to reach half a unit
    /// gets one only when no other part can take it, so a few kilobytes never show as a whole unit.
    private static func apportion(_ parts: [Int64], unit: Int64, total: Int64) -> [Int64] {
        var units = parts.map { $0 / unit }
        var missing = total - units.reduce(0, +)
        let present = parts.indices.filter { parts[$0] > 0 }.sorted { parts[$0] % unit > parts[$1] % unit }
        let large = present.filter { parts[$0] >= unit - unit / 2 }
        for index in large.isEmpty ? present : large where missing > 0 { units[index] += 1; missing -= 1 }
        // More units than parts to take them: the largest one notices them least.
        if missing > 0, let index = present.max(by: { parts[$0] < parts[$1] }) {
            units[index] += missing
            missing = 0
        }
        while missing < 0, let index = units.indices.max(by: { units[$0] < units[$1] }), units[index] > 0 {
            units[index] -= 1
            missing += 1
        }
        return units
    }

    var lines: [Line] {
        let sides = balanced
        let short = Cause.allCases.compactMap { cause in sides.shortfalls[cause].flatMap { $0 > 0 ? (cause, $0) : nil } }
        let extra = Cause.allCases.compactMap { cause in sides.extras[cause].flatMap { $0 > 0 ? (cause, $0) : nil } }
        let left = [selected.bytes, backup] + extra.map(\.1)
        let right = [deleted, retained.bytes, pending.bytes, later, laterEstimated] + short.map(\.1)
        func rounded(_ unit: Int64) -> (left: [Int64], right: [Int64]) {
            let leftUnits = left.map { ($0 + unit / 2) / unit }
            return (leftUnits, isKnown ? Self.apportion(right, unit: unit, total: leftUnits.reduce(0, +)) : right.map { ($0 + unit / 2) / unit })
        }
        var unit = Self.unit(for: (left + right).max() ?? 0)
        var (leftUnits, rightUnits) = rounded(unit)
        // Rounding can carry a figure past the next unit, where `diskBytes` prints fewer digits (1,001 kB is "1 MB").
        let top = (leftUnits + rightUnits).max() ?? 0
        let coarser = Self.unit(for: top * unit - unit)
        if coarser > unit {
            unit = coarser
            (leftUnits, rightUnits) = rounded(unit)
        }

        func size(_ bytes: Int64, _ units: Int64) -> String {
            // It is there, but no digit on this scale can show it.
            units == 0 && bytes > 0 ? tx("Under \(diskBytes(unit))", "Menos de \(diskBytes(unit))") : diskBytes(units * unit)
        }
        func estimate(_ value: Estimate, _ units: Int64) -> String { value.incomplete ? value.text : size(value.bytes, units) }

        var lines = [Line(title: tx("Selected", "Seleccionado"), size: estimate(selected, leftUnits[0]), shown: leftUnits[0] * unit),
                     Line(title: tx("Deleted", "Borrado"), size: size(deleted, rightUnits[0]), shown: rightUnits[0] * unit)]
        if leftUnits[1] > 0 {
            lines.append(.init(title: tx("Saved in the backup", "Guardado en la copia"), size: "−" + diskBytes(leftUnits[1] * unit),
                               note: tx("Cala kept your unsaved work so you can recover it.",
                                        "Cala guardó tu trabajo sin guardar para que puedas recuperarlo."), shown: -leftUnits[1] * unit))
        }
        if retained.bytes > 0 || retained.incomplete {
            let more = diskBytes(grown)
            lines.append(.init(title: tx("Not deleted", "Sin borrar"), size: estimate(retained, rightUnits[1]),
                               note: grown >= unit ? tx("It grew \(more) after the scan.", "Creció \(more) después del análisis.") : nil,
                               shown: rightUnits[1] * unit))
        }
        if pending.bytes > 0 || pending.incomplete {
            lines.append(.init(title: tx("Not run", "Sin ejecutar"), size: estimate(pending, rightUnits[2]), shown: rightUnits[2] * unit))
        }
        if later > 0 {
            lines.append(.init(title: tx("Deleted in Docker", "Borrado en Docker"), size: size(later, rightUnits[3]),
                               note: CleanupText.dockerSpaceDelay.text(), shown: rightUnits[3] * unit))
        }
        if laterEstimated > 0 {
            lines.append(.init(title: tx("Deleted in Docker, estimated", "Borrado en Docker, estimado"), size: size(laterEstimated, rightUnits[4]),
                               note: tx("Docker didn’t say how much it freed. This is what the scan measured.",
                                        "Docker no dijo cuánto liberó. Esto es lo que midió el análisis."), shown: rightUnits[4] * unit))
        }
        for (index, (cause, _)) in short.enumerated() where rightUnits[5 + index] > 0 {
            let shown = rightUnits[5 + index] * unit
            lines.append(.init(title: tx("Not recovered", "Sin recuperar"), size: diskBytes(shown), note: Self.missing(cause), shown: shown))
        }
        for (index, (cause, _)) in extra.enumerated() where leftUnits[2 + index] > 0 {
            let shown = leftUnits[2 + index] * unit
            lines.append(.init(title: tx("Extra space recovered", "Recuperado de más"), size: diskBytes(shown),
                               note: cause == .backup
                                   ? tx("The backup took less space than expected.", "La copia ocupó menos de lo previsto.")
                                   : tx("More space came back than the scan measured.", "Se recuperó más espacio del que midió el análisis."), shown: -shown))
        }
        return lines
    }

    static func missing(_ cause: Cause) -> String {
        switch cause {
        case .backup:
            return tx("The backup of your unsaved work took more space than expected.",
                      "La copia de tu trabajo sin guardar ocupó más de lo previsto.")
        case .docker: return tx("Docker freed less than it had measured.", "Docker liberó menos de lo que había medido.")
        case .shared: return tx("Other files that stay still use that space.", "Otros archivos que se quedan siguen usando ese espacio.")
        case .unmeasured:
            return tx("You canceled before Cala could measure where that space went.",
                      "Cancelaste antes de que Cala midiera dónde quedó ese espacio.")
        case .unknown:
            return tx("Cala couldn’t find out why. Scan again to see what is still there.",
                      "Cala no pudo saber por qué. Vuelve a analizar para ver qué queda.")
        }
    }
}

/// Works out what a deletion gave back. Deleting a file whose blocks also belong to another one frees nothing,
/// so folders that share space are measured right before and, when something stayed, right after.
struct CleanupRecoveredSpace {
    struct Before {
        let roots: [String]
        let bytes: Int64
        let shared: Bool
        /// Blocks in these folders that something outside also owned right before deleting.
        var elsewhere: Int64 = 0
    }

    /// Folders already measured for the selection.
    var known: [String: CleanupMeasuredFolder] = [:]
    /// These walks can take a while on large folders. Once canceled the deletion's own count stands.
    var isCancelled: () -> Bool = { false }

    /// Nil when there is nothing to measure, so the deletion's own count stands.
    func before(_ roots: [String]) -> Before? {
        guard !roots.isEmpty else { return nil }
        let measured = roots.compactMap { known[$0] }
        if measured.count == roots.count, measured.allSatisfy({ !$0.shared }) {
            return .init(roots: roots, bytes: measured.reduce(0) { $0 + $1.bytes }, shared: false)
        }
        var info = stat()
        guard roots.allSatisfy({ lstat($0, &info) == 0 }), let survey = survey(roots), survey.complete else { return nil }
        return .init(roots: roots, bytes: survey.reclaimable, shared: survey.isShared, elsewhere: survey.allocated - survey.reclaimable)
    }

    func recovered(recorded: Int64?, done: Bool, before: Before?) -> Int64 {
        guard let before, before.shared || (done && recorded == nil) else { return max(0, recorded ?? 0) }
        if done, let recorded { return min(max(0, recorded), before.bytes) }
        if recorded == 0 || (!done && recorded == nil) { return 0 }
        guard let after = survey(before.roots) else { return min(max(0, recorded ?? 0), before.bytes) }
        let freed = max(0, before.bytes - after.reclaimable)
        return min(recorded ?? freed, freed)
    }

    /// How much of what these folders promised turned out to belong to files that stay. Links and clones the scan
    /// had already left out of the promise do not count. `linked`: names deleted in this item whose file lives on.
    func sharedAfterAll(_ roots: [String], before: Before?, linked: Int64) -> Int64 {
        let measured = roots.compactMap { known[$0] }
        guard !roots.isEmpty, measured.count == roots.count else { return 0 }
        return max(0, max(before?.elsewhere ?? 0, linked) - measured.reduce(0) { $0 + $1.elsewhere })
    }

    private func survey(_ roots: [String]) -> DiskEstimate.Survey? {
        DiskEstimate.survey(roots.map { .init(path: $0, excluding: []) }, isCancelled: isCancelled)
    }

    /// What each folder that stayed still takes, counting space they share only once. Nil when canceled.
    func remaining(_ items: [(id: String, roots: [String])]) -> [String: Int64]? {
        var total = DiskEstimate.Survey(), previous: Int64 = 0, result: [String: Int64] = [:]
        for item in items {
            guard let survey = survey(item.roots) else { return nil }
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
        /// How much of that the backup of its unsaved work can take. The promise leaves it out.
        var backupEstimate: Int64 = 0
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
        /// Docker items deleted without Docker saying how much they freed.
        var unknownBytes = Set<String>()
        var backupBytes: [String: Int64] = [:]
        /// Promised space that turned out to belong to files that stay.
        var sharedBytes: [String: Int64] = [:]
        /// Why something of a partly deleted item is still there.
        var reasons: [String: String] = [:]
        var nextSteps: [String: String] = [:]
        /// Measured after the cleanup for what stayed and shares its space.
        var remainingBytes: [String: Int64] = [:]
        /// Everything is deleted or kept, and Cala is measuring what stayed.
        var isMeasuring = false
        /// Canceled before that measurement ended.
        var measuringCanceled = false
        var current: Item?
        var currentBytes: Int64 = 0
        var currentTotal: Int64 = 0
        /// How far the current item is, from 0 to 1. It never goes back.
        var currentFraction = 0.0
        /// An app that is still quitting, and for how many seconds Cala has waited.
        var waiting: (name: String, seconds: Int)?
        /// What the current item is waiting for, in the source's own words.
        var waitingMessage: String?
        /// What the owner should know about the current item while it lasts, also in the source's words.
        var note: String?
        var deleted = 0
        var partial = 0
        var notExecuted = 0
        var kept = 0
        var failed = 0
        /// What the deletions gave back, without what the backups took.
        var freed: Int64 { max(0, recovered - backupBytes.values.reduce(0, +)) }
        var recovered: Int64 = 0
        var elapsed = 0
        var cancellationRequested = false
        var completion: Completion?
        var count: Int { deleted + partial + notExecuted + kept + failed }
        /// Items that Cala tried to delete and could not finish. Those it kept on purpose or did not run are not failures.
        var unfinished: Int {
            failed + states.values.filter { if case let .partial(partial) = $0 { return !partial.keptFolders.isEmpty } else { return false } }.count
        }

        /// How many items ended in each way, leaving out the ways nothing ended in.
        var counts: String {
            [(deleted, tx("Deleted", "Borrados")), (partial, tx("Partly deleted", "Borrados en parte")), (kept, tx("Kept", "Conservados")),
             (failed, tx("Failed", "Fallidos")), (pending + notExecuted, tx("Not run", "Sin ejecutar"))]
                .filter { $0.0 > 0 }.map { "\($0.1): \($0.0)" }.joined(separator: " · ")
        }

        /// What the current item has lost so far.
        func deletionText(_ files: Files) -> String {
            let locale = appLanguage.map { Locale(identifier: $0) } ?? .current
            let gone = files.deleted.formatted(.number.locale(locale)), total = files.total.formatted(.number.locale(locale))
            let text = tx("\(gone) of \(total) files deleted", "\(gone) de \(total) archivos borrados")
            guard currentBytes > 0 else { return text }
            let bytes = diskBytes(currentBytes)
            return text + " · " + (currentTotal > 0 ? tx("\(bytes) of \(diskBytes(currentTotal))", "\(bytes) de \(diskBytes(currentTotal))") : bytes)
        }

        var pending: Int { items.count - count - (current == nil ? 0 : 1) }

        /// The owner canceled and something was left without running, also inside one item.
        var canceledEarly: Bool {
            cancellationRequested && (pending + notExecuted > 0 || states.values.contains {
                if case let .partial(partial) = $0 { return partial.notRun != nil }
                return false
            })
        }

        var resultTitle: String {
            canceledEarly ? tx("Cleanup canceled", "Limpieza cancelada") : completion?.result.title ?? CleanupWindowText.done
        }

        func state(for item: Item) -> State { states[item.id] ?? .pending }

        /// What deleting the rest of an item would give back.
        func remainingEstimate(for item: Item) -> Int64? {
            remainingSize(of: item).map { max(0, $0 - pendingBackup(of: item)) }
        }

        private func remainingSize(of item: Item) -> Int64? {
            remainingBytes[item.id] ?? item.estimatedBytes.map { max(0, $0 - (deletedBytes[item.id] ?? 0)) }
        }

        /// A backup that is already written does not take its space twice.
        private func pendingBackup(of item: Item) -> Int64 {
            backupBytes[item.id, default: 0] > 0 ? 0 : min(item.backupEstimate, item.estimatedBytes ?? 0)
        }

        /// What the owner can do about an item that is still there.
        func nextStep(for item: Item) -> String? {
            switch state(for: item) {
            case .kept, .failed, .partial: return nextSteps[item.id]
            default: return nil
            }
        }

        /// The outcome of an item in one sentence, with the reason for whatever is still there.
        func text(for item: Item) -> String {
            let state = state(for: item), rest = remainingEstimate(for: item)
            let size = CleanupDeletionBreakdown.Estimate(bytes: rest ?? 0, incomplete: rest == nil).text
            switch state {
            case .pending: return completion == nil ? tx("Pending", "Pendiente") : tx("Not run", "Sin ejecutar")
            case .running: return tx("In progress", "En curso")
            case let .deleted(bytes):
                if unknownBytes.contains(item.id) {
                    return tx("Deleted · Docker didn’t say how much it freed", "Borrado · Docker no dijo cuánto liberó")
                }
                // What the backup wrote is not free space.
                let freed = diskBytes(max(0, bytes - (backupBytes[item.id] ?? 0)))
                if item.recoversLater { return tx("Deleted · \(freed) freed inside Docker", "Borrado · \(freed) liberados dentro de Docker") }
                var text = tx("Deleted · \(freed) freed", "Borrado · \(freed) liberados")
                if let backup = backupBytes[item.id], backup > 0 {
                    text += tx(" · \(diskBytes(backup)) saved in the backup", " · \(diskBytes(backup)) guardados en la copia")
                }
                let missing = shortfall(of: item)
                if missing.bytes >= 1_000_000 {
                    let less = diskBytes(missing.bytes)
                    text += tx(" · \(less) less than expected. ", " · \(less) menos de lo previsto. ") + CleanupDeletionBreakdown.missing(missing.cause)
                }
                return text
            case let .partial(partial):
                let detail = tx("Partly deleted: \(partial.detail)", "Borrado en parte: \(partial.detail)")
                return reasons[item.id].map { detail + ". " + $0 } ?? detail
            case let .notExecuted(reason): return tx("Not run: \(reason)", "Sin ejecutar: \(reason)")
            case let .kept(reason): return tx("Kept · \(size) (estimated) · \(reason)", "Conservado · \(size) (estimado) · \(reason)")
            case let .failed(reason): return tx("Failed · \(size) kept (estimated) · \(reason)", "Falló · \(size) conservados (estimado) · \(reason)")
            }
        }

        /// Promised by a deleted item and not given back, with its main cause.
        private func shortfall(of item: Item) -> (bytes: Int64, cause: CleanupDeletionBreakdown.Cause) {
            let bytes = max(0, (item.estimatedBytes ?? 0) - (deletedBytes[item.id] ?? 0))
            return (bytes, bytes - min(bytes, sharedBytes[item.id] ?? 0) == 0 ? .shared : .unknown)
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
                case .running: done += weight * currentFraction
                default: done += weight
                }
            }
            return total > 0 ? min(1, done / total) : 0
        }

        var breakdown: CleanupDeletionBreakdown {
            var totals = CleanupDeletionBreakdown(selected: selectedEstimate, deleted: 0)
            // Space that comes back only if several selected items go. None of them promises it alone.
            let promised = items.reduce(Int64(0)) { $0 + max(0, ($1.estimatedBytes ?? 0) - min($1.backupEstimate, $1.estimatedBytes ?? 0)) }
            var joint = max(0, selectedEstimate.bytes - promised)
            func beyondJoint(_ bytes: Int64) -> Int64 {
                let part = min(joint, max(0, bytes))
                joint -= part
                return max(0, bytes) - part
            }
            func add(_ bytes: Int64, to causes: inout [CleanupDeletionBreakdown.Cause: Int64], _ cause: CleanupDeletionBreakdown.Cause) {
                if bytes > 0 { causes[cause, default: 0] += bytes }
            }
            for item in items {
                let got = deletedBytes[item.id] ?? 0, written = backupBytes[item.id] ?? 0
                let expected = min(item.backupEstimate, item.estimatedBytes ?? 0)
                totals.backup += written
                if written > expected { add(written - expected, to: &totals.shortfalls, .backup) }
                guard case .deleted = state(for: item) else {
                    if written > 0 { add(expected - written, to: &totals.extras, .backup) }
                    continue
                }
                add(expected - written, to: &totals.extras, .backup)
                guard let estimate = item.estimatedBytes else {
                    if item.recoversLater { totals.later += got } else { totals.deleted += got }
                    continue
                }
                if unknownBytes.contains(item.id) { totals.laterEstimated += estimate; continue }
                let missing = estimate - got
                if item.recoversLater {
                    totals.later += got
                    add(missing, to: &totals.shortfalls, .docker)
                    add(-missing, to: &totals.extras, .unknown)
                } else {
                    totals.deleted += got
                    let shared = min(max(0, missing), sharedBytes[item.id] ?? 0)
                    add(shared, to: &totals.shortfalls, .shared)
                    add(missing - shared, to: &totals.shortfalls, .unknown)
                    add(beyondJoint(-missing), to: &totals.extras, .unknown)
                }
            }
            for item in items {
                let state = state(for: item)
                if case .deleted = state { continue }
                let got = deletedBytes[item.id] ?? 0
                if item.recoversLater { totals.later += got } else { totals.deleted += got }
                var part = remainingSize(of: item)
                if let rest = part, let estimate = item.estimatedBytes {
                    // What stays can take more than it promised: it owns the space it shared, or it has grown.
                    let grown = beyondJoint(rest - max(0, estimate - got))
                    totals.grown += grown
                    add(beyondJoint(got - estimate), to: &totals.extras, .unknown)
                    part = max(0, rest - grown - pendingBackup(of: item))
                }
                switch state {
                case .pending, .running: totals.pending.add(part)
                case let .partial(partial) where partial.notRun != nil: totals.pending.add(part)
                default: totals.retained.add(part)
                }
            }
            if measuringCanceled { add(min(joint, totals.unexplained), to: &totals.shortfalls, .unmeasured) }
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
            latest.currentFraction = 0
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
            latest.note = nil
            latest.currentFraction = 0
            latest.currentBytes = 0
            latest.currentTotal = 0
            revision += 1
            history?.abandonItem()
        }
    }

    /// Measures what stayed. Nil means it was canceled, so the estimates stand.
    func measureRemaining(_ measure: () -> [String: Int64]?) {
        lock.withLock {
            latest.isMeasuring = true
            revision += 1
        }
        let bytes = measure()
        lock.withLock {
            latest.isMeasuring = false
            latest.measuringCanceled = bytes == nil
            latest.remainingBytes.merge(bytes ?? [:]) { $1 }
            revision += 1
        }
    }

    func report(_ update: CleanupDeletionUpdate) {
        lock.withLock {
            guard let item = active?.item else { return }
            latest.waitingMessage = nil
            switch update {
            case let .waiting(message): latest.waitingMessage = message
            case let .note(message): latest.note = message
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
            // Many names can go before the first byte comes back, or the other way round. Whichever is ahead moves the bar.
            let size = latest.currentTotal > 0 ? latest.currentTotal : item.estimatedBytes ?? 0
            let byBytes = size > 0 ? Double(latest.currentBytes) / Double(size) : 0
            let byFiles = active?.files.map { $0.total > 0 ? Double($0.deleted) / Double($0.total) : 0 } ?? 0
            latest.currentFraction = min(1, max(latest.currentFraction, byBytes, byFiles))
            revision += 1
        }
    }

    /// `bytes` is nil when whoever deleted it could not say how much was freed. `backup` is what was written to
    /// recover the item, and `shared` what it promised but files that stay still use.
    func finish(deleted: Bool, bytes measured: Int64?, reason: String?, kept: Bool? = nil,
                partial: CleanupPartialDeletion? = nil, nextStep: String? = nil, backup: Int64 = 0, shared: Int64 = 0) {
        let line: String? = lock.withLock {
            guard let active else { return nil }
            let state: State
            let logResult: String
            var historyResult = "failed"
            var historyReason = reason
            let bytes = max(0, measured ?? 0)
            var step: String?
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
                let detail = partial.detail
                let missing = reason.flatMap {
                    detail.contains($0) || Self.alreadySaid($0, by: partial, item: active.item) ? nil : $0
                }
                latest.reasons[active.item.id] = missing
                historyReason = missing.map { detail + ". " + $0 } ?? detail
                step = partial.notRun != nil && partial.keptFolders.isEmpty ? CleanupNextStep.scanAgain.text
                    : CleanupNextStep.after(reason, failedIn: active.item.historyInfo).text
            } else if kept ?? active.phase.isPreparation {
                state = .kept(reason ?? tx("The item changed or could not be checked.", "El elemento cambió o no se pudo comprobar."))
                latest.kept += 1
                logResult = "kept reason=safety check"
                historyResult = "kept"
                step = CleanupNextStep.after(reason ?? "").text
                historyReason = reason ?? tx("The item changed or could not be checked.", "El elemento cambió o no se pudo comprobar.")
            } else {
                state = .failed(reason ?? tx("Cala could not complete the operation.", "Cala no pudo completar la operación."))
                latest.failed += 1
                step = CleanupNextStep.after(reason, failedIn: active.item.historyInfo).text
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
            if active.item.recoversLater, deleted, measured == nil { latest.unknownBytes.insert(active.item.id) }
            if backup > 0 { latest.backupBytes[active.item.id] = backup }
            if shared > 0 { latest.sharedBytes[active.item.id] = shared }
            // Docker's space stays inside its virtual disk for now.
            if !active.item.recoversLater { latest.recovered = CleanupDeletionBreakdown.Estimate.sum(latest.recovered, bytes) }
            step = deleted ? nil : nextStep ?? step
            latest.nextSteps[active.item.id] = step
            latest.current = nil
            latest.waiting = nil
            latest.waitingMessage = nil
            latest.note = nil
            latest.currentFraction = 0
            latest.currentBytes = 0
            latest.currentTotal = 0
            self.active = nil
            revision += 1
            var phases: [String: TimeInterval] = [:]
            for (index, phase) in active.phases.enumerated() {
                let end = index + 1 < active.phases.count ? active.phases[index + 1].1 : clock() - active.started
                phases[phase.0.rawValue, default: 0] += max(0, end - phase.1)
            }
            history?.finishItem(result: historyResult, freedBytes: bytes, reason: historyReason, phases: phases, backupBytes: backup,
                                space: active.item.recoversLater ? (measured == nil ? .dockerUnknown : .docker) : .disk, nextStep: step)
            return Self.logLine(item: active.item, start: active.started,
                                phases: active.phases, result: logResult, elapsed: clock() - active.started)
        }
        if let line { logger(line) }
    }

    /// Each group of kept conversations already carries its reason ("2 conversations: with open files"). Codex has
    /// nothing to add to that, and a reason that ends in a count is the same one in other words.
    private static func alreadySaid(_ reason: String, by partial: CleanupPartialDeletion, item: Item) -> Bool {
        let history = item.historyInfo
        guard history.source == "agentHistory", !partial.keptFolders.isEmpty,
              partial.keptFolders.allSatisfy({ $0.contains(": ") }) else { return false }
        return history.id.hasPrefix("agentHistory:codex:") || reason.range(of: #": \d+$"#, options: .regularExpression) != nil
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
            let fallback = tx("Not run.", "Sin ejecutar.")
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
            if progress.completion != nil {
                Text(progress.resultTitle)
                    .font(.title2.weight(.semibold))
                Text(progress.counts)
                    .font(.callout.monospacedDigit())
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(progress.isMeasuring ? tx("Working out the result…", "Calculando el resultado…")
                     : tx("Freeing up space…", "Liberando espacio…")).font(.headline)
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
                        Text(progress.deletionText(files))
                            .font(.caption.monospacedDigit())
                    }
                    if let note = progress.note {
                        Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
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
                    ForEach(Array(breakdown.lines.enumerated()), id: \.offset) { _, line in
                        GridRow {
                            Text(line.title)
                            Text(line.size).gridColumnAlignment(.trailing)
                            Text(line.note ?? "").font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .font(.callout.monospacedDigit())
            } else {
                metrics(progress)
            }
            ScrollViewReader { list in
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
                                Text(progress.text(for: item))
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
                .onAppear { follow(progress, in: list) }
                // The item being deleted stays in view. The result starts at its first line.
                .onChange(of: progress.current?.id) { follow(progress, in: list) }
                .onChange(of: progress.completion == nil) { follow(progress, in: list) }
            }
            HStack {
                if progress.completion == nil, progress.cancellationRequested, !progress.isMeasuring {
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

    private func follow(_ progress: CleanupDeletionRun.Snapshot, in list: ScrollViewProxy) {
        if progress.completion != nil {
            if let first = progress.reportOrder.first { list.scrollTo(first.id, anchor: .top) }
        } else if let current = progress.current {
            list.scrollTo(current.id, anchor: .center)
        }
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
}
