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
        default: return [CleanupSourceID.projects, .toolCaches, .docker, .xcode].contains { fractions[$0] != 1 }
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
        let next = Self.sources.first { fractions[$0] == nil } ?? Self.sources.first { fractions[$0] != 1 }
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
