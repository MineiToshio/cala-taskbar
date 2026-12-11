import Darwin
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

    private struct Conversation: Equatable {
        let transcript: String
        let companion: String?
        var files: [String] { [transcript] + [companion].compactMap { $0 } }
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
        return .init(id: id, source: .agentHistory, title: title, detail: tx("History and local data.", "Historial y datos locales."),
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
        var files: [String] = []
        visitOldConversations(ctx) { files += $0.files }
        files.sort()
        guard !files.isEmpty, !ctx.isCancelled() else { return nil }
        var identities: [String: CleanupFS.Identity] = [:]
        for path in files {
            guard let identity = CleanupFS.Identity.read(path) else { return nil }
            identities[path] = identity
        }
        return .init(id: Self.trashActionID, source: .agentHistory,
                     title: tx("Move conversations older than six months to the Trash…", "Mover a la Papelera las conversaciones de hace más de 6 meses…"),
                     detail: tx("Includes conversation files and their associated folders.", "Incluye los archivos de las conversaciones y sus carpetas asociadas."),
                     paths: files, measureRoots: files, safety: .review, recognized: true,
                     autoMarkable: false, operation: .moveToTrash(files), identities: identities)
    }

    func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult {
        guard row.source == id, row.id == Self.trashActionID, row.safety == .review,
              row.blockedReason == nil, case let .moveToTrash(planned) = row.operation,
              !planned.isEmpty, !ctx.isCancelled() else { return .init(rowID: row.id, done: false) }
        let approved = Set(planned)
        let paths = CleanupDiscoveryPaths(home: ctx.home)
        var attempted = Set<String>()
        var problems: [String] = []
        visitOldConversations(ctx) { conversation in
            let companion = (conversation.transcript as NSString).deletingPathExtension
            guard approved.contains(conversation.transcript),
                  approved.contains(companion) == (conversation.companion != nil) else { return }
            guard conversation.files.allSatisfy({ row.identities[$0] != nil && row.identities[$0] == CleanupFS.Identity.read($0) }),
                  let busy = ctx.busyPaths(), !Self.inUse(conversation.files, busy: busy),
                  oldGroup(at: conversation.transcript, paths: paths, ctx: ctx) == conversation, !ctx.isCancelled() else { return }
            attempted.formUnion(conversation.files)
            // Move each conversation as one group against its verified usage snapshot.
            var moveContext = CleanupContext(
                home: ctx.home, environment: ctx.environment, tools: ctx.tools, runner: ctx.runner,
                runningApps: ctx.runningApps, ownBundleID: ctx.ownBundleID, busyPaths: { busy },
                projects: ctx.projects, now: ctx.now, isCancelled: ctx.isCancelled,
                sameVolumeAsHome: ctx.sameVolumeAsHome, claimed: ctx.claimed
            )
            moveContext.approvedEntries = row.identities
            problems += trash(conversation.files, moveContext)
        }
        if attempted != approved || ctx.isCancelled() {
            problems.append(tx("Selected conversations that changed or are in use were kept.", "Se conservaron las conversaciones seleccionadas que cambiaron o están en uso."))
        }
        return .init(rowID: row.id, done: problems.isEmpty, problems: problems)
    }

    private static func inUse(_ group: [String], busy: [String]) -> Bool {
        busy.contains { path in
            let physical = WorktreeCleanupCore.realPath(path)
            return group.contains { CacheSourceSupport.contains(physical, in: $0) }
        }
    }

    private func oldGroup(at transcript: String, paths: CleanupDiscoveryPaths, ctx: CleanupContext) -> Conversation? {
        let cutoff = ctx.now.addingTimeInterval(-CleanupLimits.oldConversations)
        guard let file = paths.datedFile(transcript), file.date < cutoff else { return nil }
        let companion = file.url.deletingPathExtension().path
        var info = stat()
        if lstat(companion, &info) != 0 {
            return errno == ENOENT ? Conversation(transcript: file.url.path, companion: nil) : nil
        }
        guard let folder = paths.directory(companion), ctx.sameVolumeAsHome(folder.path),
              let newest = CleanupDiscoveryPaths.newestModification(
                in: folder.path, cutoff: cutoff, history: true, isCancelled: ctx.isCancelled
              ), newest < cutoff else { return nil }
        return Conversation(transcript: file.url.path, companion: folder.path)
    }

    private func visitOldConversations(_ ctx: CleanupContext, visit: (Conversation) -> Void) {
        guard !ctx.isCancelled(), let busy = ctx.busyPaths()?.map(WorktreeCleanupCore.realPath) else { return }
        let paths = CleanupDiscoveryPaths(home: ctx.home)
        let roots = historyRoots(ctx, paths: paths)
        let claudeProjects = roots.claude.map { paths.children($0.path) } ?? []
        let claimed = (ctx.claimed + CacheSourceSupport.protectedDataPaths(ctx)).map(WorktreeCleanupCore.realPath)
        var pending = (claudeProjects.map { ($0, false) } + roots.codex.map { ($0, true) })
        var visited = Set<String>()
        while let (candidate, recursive) = pending.popLast() {
            guard !ctx.isCancelled() else { return }
            guard let directory = paths.directory(candidate.path), ctx.sameVolumeAsHome(directory.path),
                  visited.insert(directory.path).inserted else { continue }
            let entries = paths.children(directory.path)
            let transcripts = entries.filter { $0.pathExtension == "jsonl" }
            let companions = Set(transcripts.map { $0.deletingPathExtension().path })
            if recursive {
                pending += entries.filter { !companions.contains($0.path) && $0.hasDirectoryPath }.map { ($0, true) }
            }

            for transcript in transcripts {
                guard !ctx.isCancelled() else { return }
                guard let group = oldGroup(at: transcript.path, paths: paths, ctx: ctx) else { continue }
                guard group.files.allSatisfy({ path in
                    ctx.sameVolumeAsHome(path)
                        && !busy.contains(where: { CacheSourceSupport.contains($0, in: path) })
                        && !CacheSourceSupport.overlaps(path, any: claimed)
                }) else { continue }
                visit(group)
            }
        }
    }
}
