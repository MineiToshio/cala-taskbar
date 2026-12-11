import Foundation

/// Reports local history sizes and supports a separate, explicit Trash action for old conversations.
struct AgentHistorySource: CleanupSource {
    let id: CleanupSourceID = .agentHistory

    private static let trashActionID = "agentHistory:oldConversations"
    private let claudeDirectory: String?
    private let codexDirectory: String?
    private let trash: ([String], CleanupContext) -> [String]

    init(claudeDirectory: String? = nil, codexDirectory: String? = nil,
         trash: @escaping ([String], CleanupContext) -> [String] = CleanupFS.moveToTrash) {
        self.claudeDirectory = claudeDirectory
        self.codexDirectory = codexDirectory
        self.trash = trash
    }

    private struct HistoryRoots {
        let claude: URL?
        let codex: [URL]
    }

    private struct Conversation {
        let files: [String]
    }

    func discover(_ ctx: CleanupContext) -> [CleanupRow] {
        guard !ctx.isCancelled() else { return [] }
        let paths = CleanupDiscoveryPaths(home: ctx.home)
        let roots = historyRoots(ctx, paths: paths)
        var rows: [CleanupRow] = []
        if let claude = roots.claude {
            rows.append(historyRow("agentHistory:claude", title: "Claude Code", roots: [claude]))
        }
        if !roots.codex.isEmpty {
            rows.append(historyRow("agentHistory:codex", title: "Codex", roots: roots.codex))
        }
        for editor in paths.editors() {
            guard !ctx.isCancelled() else { return [] }
            let folders = [editor.workspaces, editor.globalStorage].compactMap { $0 }
            rows.append(historyRow("agentHistory:editor:" + editor.name, title: editor.name, roots: folders))
        }
        return rows
    }

    private func historyRow(_ id: String, title: String, roots: [URL]) -> CleanupRow {
        let folders = roots.map(\.path)
        return .init(id: id, source: .agentHistory, title: title, detail: "Historial y datos locales.",
                     paths: folders, measureRoots: folders, safety: .showOnly, recognized: true,
                     autoMarkable: false, operation: .none, revealPath: folders.first)
    }

    private func historyRoots(_ ctx: CleanupContext, paths: CleanupDiscoveryPaths) -> HistoryRoots {
        let env = ctx.environment.variables
        let claude = paths.expandingHome(claudeDirectory ?? env["CLAUDE_CONFIG_DIR"] ?? "") ?? ctx.home + "/.claude"
        let codex = paths.expandingHome(codexDirectory ?? env["CODEX_HOME"] ?? "") ?? ctx.home + "/.codex"
        return .init(claude: paths.directory(claude + "/projects"),
                     codex: ["sessions", "archived_sessions"].compactMap { paths.directory(codex + "/" + $0) })
    }

    func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? {
        guard !ctx.isCancelled(), !row.measureRoots.isEmpty else { return nil }
        let measured = CleanupMeasure.exact(row.measureRoots, excluding: row.measureExcluding, isCancelled: ctx.isCancelled)
        return ctx.isCancelled() ? nil : .init(bytes: measured, kind: .exact)
    }

    /// Called by a dedicated history action. The rows for the general cleanup plan are informational.
    func oldConversationsAction(_ ctx: CleanupContext) -> CleanupRow? {
        let files = oldConversations(ctx).flatMap(\.files)
        guard !files.isEmpty, !ctx.isCancelled() else { return nil }
        return .init(id: Self.trashActionID, source: .agentHistory,
                     title: "Mover a la Papelera las conversaciones de hace más de 6 meses…",
                     detail: "Incluye los archivos de las conversaciones y sus carpetas asociadas.",
                     paths: files, measureRoots: files, safety: .review, recognized: true,
                     autoMarkable: false, operation: .moveToTrash(files))
    }

    func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult {
        guard row.source == id, row.id == Self.trashActionID, row.safety == .review,
              row.blockedReason == nil, case let .moveToTrash(planned) = row.operation,
              !planned.isEmpty, !ctx.isCancelled() else { return .init(rowID: row.id, done: false) }
        let approved = Set(planned)
        // Recheck complete groups. A companion that appeared after confirmation needs a new offer.
        let files = oldConversations(ctx).filter { approved.isSuperset(of: $0.files) }.flatMap(\.files)
        guard !files.isEmpty, !ctx.isCancelled() else {
            return .init(rowID: row.id, done: false, problems: ["Ya no hay conversaciones seleccionadas disponibles para mover."])
        }
        var problems = trash(files, ctx)
        if Set(files) != approved {
            problems.append("Se conservaron las conversaciones seleccionadas que cambiaron o están en uso.")
        }
        return .init(rowID: row.id, done: problems.isEmpty, problems: problems)
    }

    private func oldConversations(_ ctx: CleanupContext) -> [Conversation] {
        guard !ctx.isCancelled(), let busy = ctx.busyPaths()?.map(WorktreeCleanupCore.realPath) else { return [] }
        let paths = CleanupDiscoveryPaths(home: ctx.home)
        let roots = historyRoots(ctx, paths: paths)
        let claudeProjects = roots.claude.map { paths.children($0.path) } ?? []
        let cutoff = ctx.now.addingTimeInterval(-CleanupLimits.oldConversations)
        let claimed = ctx.claimed.map(WorktreeCleanupCore.realPath)
        var pending = (claudeProjects.map { ($0, false) } + roots.codex.map { ($0, true) })
        var visited = Set<String>()
        var conversations: [Conversation] = []
        while let (candidate, recursive) = pending.popLast() {
            guard !ctx.isCancelled() else { return [] }
            guard let directory = paths.directory(candidate.path), ctx.sameVolumeAsHome(directory.path),
                  visited.insert(directory.path).inserted else { continue }
            let entries = paths.children(directory.path)
            let transcripts = entries.filter { $0.pathExtension == "jsonl" }
            let companions = Set(transcripts.map { $0.deletingPathExtension().path })
            if recursive {
                pending += entries.filter { !companions.contains($0.path) && $0.hasDirectoryPath }.map { ($0, true) }
            }

            for transcript in transcripts {
                guard !ctx.isCancelled() else { return [] }
                guard let file = paths.datedFile(transcript.path), file.date < cutoff else { continue }
                let companion = file.url.deletingPathExtension().path
                var group = [file.url.path]
                if entries.contains(where: { $0.path == companion }) {
                    guard let folder = paths.directory(companion) else { continue }
                    group.append(folder.path)
                }
                guard group.allSatisfy({ path in
                    ctx.sameVolumeAsHome(path)
                        && !busy.contains(where: { CleanupDiscoveryPaths.contains($0, in: path) })
                        && !claimed.contains(where: {
                            CleanupDiscoveryPaths.contains($0, in: path) || CleanupDiscoveryPaths.contains(path, in: $0)
                        })
                }) else { continue }
                conversations.append(.init(files: group))
            }
        }
        return conversations.sorted { $0.files[0] < $1.files[0] }
    }
}
