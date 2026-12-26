import Darwin
import Foundation

enum AgentConversationFilter: String, CaseIterable {
    case olderThan30Days, olderThan7Days, archivedOnly, allExceptOpen

    var isSafe: Bool { self == .olderThan30Days || self == .olderThan7Days }

    var title: String {
        switch self {
        case .olderThan30Days: return tx("Older than 30 days", "Más de 30 días")
        case .olderThan7Days: return tx("Older than 7 days", "Más de 7 días")
        case .archivedOnly: return tx("Archived only", "Solo archivadas")
        case .allExceptOpen: return tx("All except open conversations", "Todas menos las abiertas")
        }
    }

    fileprivate func includes(_ item: HistoryItem, now: Date) -> Bool {
        includes(activity: item.activity, archived: item.archived, now: now)
    }

    fileprivate func includes(activity: Date, archived: Bool, now: Date) -> Bool {
        let age = now.timeIntervalSince(activity)
        guard age >= 86_400 else { return false }
        switch self {
        case .olderThan30Days: return age > 30 * 86_400
        case .olderThan7Days: return age > 7 * 86_400
        case .archivedOnly: return archived
        case .allExceptOpen: return true
        }
    }
}

extension CleanupRow {
    var conversationPermanentBytes: Int64 { conversationFilter == nil ? 0 : estimate?.bytes ?? 0 }
}

fileprivate struct HistoryItem {
    let row: CleanupRow
    let activity: Date
    let archived: Bool
    var allocated: [String: Int64] = [:]
    var threadIDs: [String] = []
    /// The transcript of each thread of the family, root first.
    var members: [(id: String, path: String)] = []
    /// The index and the folders agree on which of its threads are archived.
    var archiveAgrees = false
    /// Its threads as Codex's index had them.
    var indexed: [CodexCleanupThread] = []
}

struct CodexCleanupThread: Decodable, Equatable {
    let root_id: String
    let id: String
    let updated_at: Double
    let archived: Int
    let rollout_path: String
    let path_count: Int
    let cwd: String?
    /// Parents a subagent names, only when none of them is in the index.
    var missing_parents: String? = nil
}

struct AgentHistorySource: CleanupSource {
    let id: CleanupSourceID = .agentHistory
    typealias OpenCodexServer = (_ executable: String, _ environment: [String: String], _ codexHome: String,
                                 _ isCancelled: () -> Bool) -> CodexThreadDeleting?
    private let codexCLIIsRunning: () -> Bool
    private let openCodexServer: OpenCodexServer?
    private let openReducedServer: OpenCodexServer?
    /// Waits between readings of an index that fails: another Codex process may be opening or closing it.
    private let retryDelays: [TimeInterval]

    /// Without `openCodexServer`, real tools use Codex's app server and injected runners use `codex delete`.
    /// `openReducedServer` starts the same Codex for a `CodexReducedHome`.
    init(codexCLIIsRunning: @escaping () -> Bool = AgentHistorySource.hasCodexProcess,
         openCodexServer: OpenCodexServer? = nil, openReducedServer: OpenCodexServer? = nil,
         retryDelays: [TimeInterval] = [0.2, 0.5, 1, 2]) {
        self.codexCLIIsRunning = codexCLIIsRunning
        self.openCodexServer = openCodexServer
        self.openReducedServer = openReducedServer
        self.retryDelays = retryDelays
    }

    private static func hasCodexProcess() -> Bool {
        // The system snapshot supplies process names without opening other users' processes.
        var query: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        let length = UInt32(query.count)
        var bytes = 0
        let stride = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&query, length, nil, &bytes, nil, 0) == 0, bytes >= stride else { return true }
        var processes = [kinfo_proc](repeating: kinfo_proc(), count: bytes / stride + 64)
        let result = processes.withUnsafeMutableBytes { buffer in
            bytes = buffer.count
            return sysctl(&query, length, buffer.baseAddress, &bytes, nil, 0)
        }
        guard result == 0, bytes.isMultiple(of: stride), bytes >= stride, bytes / stride < processes.count else { return true }
        return processes.prefix(bytes / stride).contains { process in
            guard process.kp_proc.p_pid > 0 else { return false }
            let name = withUnsafeBytes(of: process.kp_proc.p_comm) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self).lowercased()
            }
            return name.isEmpty || name == "codex" || name.hasPrefix("codex ") || name.hasPrefix("codex-")
        }
    }

    private func codexIsRunning(_ ctx: CleanupContext) -> Bool {
        ctx.refreshRunningApps().contains {
            $0.ownsCache(named: "Codex") || $0.ownsCache(named: "com.openai.codex")
        } || codexCLIIsRunning()
    }

    static func readCodexIndex(_ ctx: CleanupContext) -> [String: [CodexCleanupThread]]? {
        HistoryStore(ctx).readThreadStates()
    }

    static func projectDirectories(_ threads: [String: [CodexCleanupThread]]) -> [String: String] {
        var directories: [String: String] = [:]
        for thread in threads.values.joined() where thread.path_count == 1 {
            guard let cwd = thread.cwd, cwd.hasPrefix("/") else { continue }
            directories[thread.rollout_path] = cwd
            if thread.rollout_path.hasSuffix(".jsonl") { directories[thread.rollout_path + ".zst"] = cwd }
        }
        return directories
    }

    func discoveryRoots(_ ctx: CleanupContext) -> [String]? {
        let store = HistoryStore(ctx, useIndex: false)
        return [store.claude, store.codex].compactMap { $0 }
    }

    static func prepareIndex(_ ctx: CleanupContext) {
        CleanupTiming.measure("background conversation index") {
            HistoryStore(ctx).warmTranscriptIndex()
        }
    }

    func rediscover(_ rows: [CleanupRow], _ ctx: CleanupContext) -> [CleanupRow] { discover(ctx) }

    func discover(_ ctx: CleanupContext) -> [CleanupRow] {
        discoverPreview(ctx) { _ in }
    }

    func discoverPreview(_ ctx: CleanupContext, publish: ([CleanupRow]) -> Void) -> [CleanupRow] {
        let store = HistoryStore(ctx)
        let items = store.discover { items in publish(rows(items, store, pending: true)) }
        return rows(items, store, pending: false)
    }

    private func rows(_ items: [HistoryItem], _ store: HistoryStore, pending: Bool) -> [CleanupRow] {
        let ctx = store.ctx
        guard !ctx.isCancelled() else { return [] }
        return AgentConversationFilter.allCases.flatMap { filter in
            [false, true].map { codex -> CleanupRow in
                let selected = items.filter { item in
                    guard filter.includes(item, now: ctx.now) else { return false }
                    if case .commands = item.row.operation { return codex }
                    return !codex
                }.map(\.row)
                let paths = selected.flatMap(\.paths)
                let commands = selected.flatMap { item -> [ToolCommand] in
                    if case let .commands(commands) = item.operation { return commands }
                    return []
                }
                // All members have already passed store, path and transcript validation.
                // Reserve their enclosing session directories for UI overlap checks,
                // keeping the exact member paths and pins for execution.
                let scopes = codex ? store.codex.map { [$0 + "/sessions", $0 + "/archived_sessions"] }
                                   : store.claude.map { [$0 + "/projects"] }
                let bytes = selected.reduce(Int64(0)) { $0 + ($1.estimate?.bytes ?? 0) }
                let permanent = tx("Deleted permanently", "Se borran para siempre")
                let warning = tx("Review these conversations before deleting them.",
                                 "Revisa estas conversaciones antes de eliminarlas.")
                return CleanupRow(id: "agentHistory:" + (codex ? "codex:" : "claude:") + filter.rawValue,
                                  source: id, title: codex ? "Codex" : "Claude Code",
                                  detail: permanent,
                                  warning: codex ? permanent : filter.isSafe ? nil : warning,
                                  paths: paths,
                                  safety: selected.isEmpty ? .showOnly : filter.isSafe ? .safe : .review,
                                  recognized: true, autoMarkable: false, conversationFilter: filter,
                                  estimate: .init(bytes: bytes, kind: ctx.previewCache == nil ? .exact : .upTo),
                                  isMeasuring: pending,
                                  operation: selected.isEmpty ? .none : codex ? .commands(commands) : .removeItems(paths),
                                  canonicalSelectionRoots: scopes, conversationItems: selected)
            }
        }
    }

    func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? {
        ctx.isCancelled() ? nil : row.estimate
    }

    func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult {
        guard let filter = row.conversationFilter, let selected = row.conversationItems,
              !selected.isEmpty, selected.allSatisfy({ item in
                  switch item.operation {
                  case .commands: return row.id == "agentHistory:codex:" + filter.rawValue
                  case .removeItems: return row.id == "agentHistory:claude:" + filter.rawValue
                  default: return false
                  }
              }) else { return .init(rowID: row.id, done: false) }
        // Canceling stops the checks and the waits, and no other conversation is started. The one that is already
        // being deleted is finished with its whole family, so none is left halfway.
        let request = ctx
        var finishing = false
        var ctx = ctx
        ctx.isCancelled = { !finishing && (request.isCancelled() || request.stopRequested()) }
        let store = HistoryStore(ctx)
        store.keepsReadTranscripts = true
        let scope = selected.flatMap(\.paths)
        // The largest first, so that most of the space is back early.
        let approved = selected.enumerated().sorted {
            let (a, b) = ($0.element.estimate?.bytes ?? 0, $1.element.estimate?.bytes ?? 0)
            return a == b ? $0.offset < $1.offset : a > b
        }.map(\.element)
        var checkedSharedScope = false
        var sharedScopeMatches = true
        var skipped = 0
        var inUse = 0
        var unverified = 0
        var unread = 0
        var partly = 0
        var partlyOpen = 0
        var cliErrors = 0
        var failed = 0
        var notRun = 0
        // Why the conversations stayed, and what to do about it.
        var indexUnreadable = false
        var unreadMessage = ""
        var lastFailure: String?
        var codexStopped = false
        var deleted = 0
        var freed: Int64 = 0
        var problems = [String]()
        // One entry per conversation in the cleanup history (real ids and paths; nothing here is hashed).
        func note(_ item: CleanupRow, _ result: String, freed: Int64 = 0, reason: String? = nil,
                  threads: [String]? = nil, codexID: String? = nil, output: ToolOutput? = nil) {
            var conversation = CleanupHistory.Conversation(id: item.id, source: isCodexItem(item) ? "codex" : "claude",
                                                           paths: item.paths, lastActivity: item.lastUsed,
                                                           bytes: item.estimate?.bytes, freedBytes: freed, result: result,
                                                           reason: reason, threadIDs: threads)
            if let codexID {
                conversation.codexDeleteID = codexID
                conversation.codexExitCode = output?.status
                // No output means the operation was canceled before Codex started.
                conversation.codexNote = output.map { $0.timedOut ? "timed out" : $0.launchFailed ? "could not start" : nil } ?? "canceled"
            }
            CleanupHistory.activeRun?.noteConversation(conversation)
        }
        // Files really gone, out of all the approved ones. Conversations that are kept never count.
        let totalFiles = approved.reduce(0) { $0 + Self.fileCount($1) }
        let totalBytes = approved.reduce(Int64(0)) { $0 + ($1.estimate?.bytes ?? 0) }
        var filesGone = 0
        func advance(files: Int) {
            guard files > 0 else { return }
            filesGone += files
            ctx.deletionProgress?(.filesDeleted(min(filesGone, totalFiles), total: totalFiles))
            ctx.deletionProgress?(.bytesDeleted(freed, total: totalBytes))
        }
        ctx.deletionProgress?(.filesDeleted(0, total: totalFiles))

        let changedOrInUse = tx("It changed or is in use.", "Cambió o está en uso.")
        let canceled = tx("The operation was canceled.", "Se canceló la operación.")
        let isOpen = tx("It is open: a process is using its files.", "Está abierta: un proceso usa sus archivos.")
        let usageUnknown = tx("Its use could not be checked.", "No se pudo comprobar su uso.")
        let codexLeftFiles = tx("Codex left some conversation files in place.", "Codex conservó algunos archivos de conversación.")
        let codexFailed = tx("Codex could not delete the conversation.", "Codex no pudo borrar la conversación.")
        let processes = ProcessLook(ctx)

        // Codex: one server for the whole selection when it offers one. It starts before any check, so that
        // nothing waits between a check and its deletion.
        let usesCodex = approved.contains(where: isCodexItem)
        var server = usesCodex && !ctx.isCancelled() ? CleanupTiming.measure("Codex server start") { serverOpener(ctx).flatMap(store.codexServer) } : nil
        defer { server?.close() }
        // Codex reads the start of every transcript twice for each deletion. Where that work can be proven
        // unnecessary, the same Codex deletes the conversation seeing only its folder.
        var reduced = server.flatMap { store.reducedCodex($0, reducedOpener(ctx)) }
        defer { reduced?.close() }
        var restarts = 0
        // The index that the open servers use.
        var openIndex: String?
        /// Replaces the servers. Whatever comes next is checked after this, because starting one takes time.
        func reopenServer() {
            server?.close()
            server = serverOpener(ctx).flatMap(store.codexServer)
            // Codex may have been updated meanwhile.
            if server?.version != reduced?.version {
                reduced?.close()
                reduced = nil
            }
            openIndex = nil
            explainSpeed()
        }
        func explainSpeed() {
            guard let server, !CodexReducedHome.knows(server) else { return }
            ctx.deletionProgress?(.note(tx("This version of Codex deletes conversations more slowly.",
                                           "Esta versión de Codex borra las conversaciones más despacio.")))
        }
        explainSpeed()
        var group: (range: Range<Int>, items: [String: HistoryItem])?
        // Bounds how long a run can wait for an index that keeps failing.
        var patience: TimeInterval = 30
        // Consecutive conversations stopped by something that is not about them.
        var stalled = 0
        var retried = Set<Int>()
        // The conversation that needs a complete reading of its own.
        var alone: Int?

        /// Repeats a read of Codex's index that failed: Codex can have it busy for a moment.
        func patiently<T>(_ read: () -> Result<T, HistoryStore.CodexUnreadable>) -> Result<T, HistoryStore.CodexUnreadable> {
            var delays = retryDelays[...]
            while true {
                let result = read()
                guard case .failure(.index) = result, !ctx.isCancelled(), patience > 0, let delay = delays.popFirst() else { return result }
                patience -= delay
                ctx.deletionProgress?(.waiting(tx("Codex's list of conversations is busy. Trying again…",
                                                  "La lista de conversaciones de Codex está ocupada. Reintentando…")))
                ctx.pause(delay)
            }
        }
        /// Reads the next conversations again. Several go together only to read their transcripts at the same time:
        /// what can change meanwhile is checked for each one right before its deletion.
        func readGroup(from index: Int) -> HistoryStore.CodexUnreadable? {
            // Large conversations take long to read again, so fewer of them go together.
            var end = index + 1
            var bytes = approved[index].estimate?.bytes ?? 0
            while reduced != nil, alone != index, end < approved.count, end - index < 64 {
                bytes += approved[end].estimate?.bytes ?? 0
                if bytes > 256 << 20 { break }
                end += 1
            }
            switch patiently({ CleanupTiming.measure("Codex recheck") { store.recheckCodex(approved[index..<end]) } }) {
            case let .success(items):
                group = (index..<end, items)
                reduced?.readAgain()
                return nil
            case let .failure(why): return why
            }
        }
        /// Looks again, right before deleting, at which threads Codex would delete with this one. A subagent it started
        /// after the approval, or any activity in the index, is a change.
        func familyIsUnchanged(_ id: String, _ item: HistoryItem) -> Result<Set<String>?, HistoryStore.CodexUnreadable> {
            patiently { CleanupTiming.measure("Codex family") { store.codexFamily(id, of: item) } }
        }
        /// A new look at every process, for the files about to be deleted.
        func use(_ paths: [String]) -> Use {
            guard ctx.liveUsage != nil || codexIsRunning(ctx) else { return .closed }
            processes.look()
            return Self.use(paths, ctx, processes)
        }
        /// The checks made right before a deletion, again, for what is left of it: Codex can wait half a minute for a
        /// lock before it refuses. Nil when nothing changed.
        func changeSinceChecked(_ id: String, _ item: HistoryItem, _ paths: [String]) -> CodexDeletion? {
            let rest = item.members.filter { paths.contains($0.path) && !HistoryStore.isGone($0.path) }
            switch patiently({ store.codexFamily(id, of: item, partlyDeleted: rest.count < paths.count) }) {
            case .failure: return .lost
            case .success(nil): return .changed
            case .success: break
            }
            // Only its records are left.
            guard !rest.isEmpty else { return nil }
            switch use(rest.map(\.path)) {
            case .open: return .inUse
            case .unknown: return .unverified
            case .closed: return store.codexStillIdle(item, only: rest) ? nil : .changed
            }
        }
        /// Codex's own deletion of one thread and the descendants it knows about. `folder` is set when Codex
        /// needs to see nothing else.
        func removeThread(_ id: String, of item: HistoryItem, _ command: ToolCommand, _ folder: String?, _ paths: [String]) -> CodexDeletion {
            if let folder, let small = reduced {
                let result = CleanupTiming.measure("Codex reduced deletion") { small.delete(id, in: folder, isCancelled: ctx.isCancelled) }
                if result == .deleted || result == .inUse { return result }
                if small.isLost {
                    small.close()
                    reduced = nil
                    // Files still there: check the conversation again first. Files gone: let Codex finish its records.
                    if paths.contains(where: { !HistoryStore.isGone($0) }) { return .lost }
                }
                // Whatever it could not do is for Codex with everything in sight to decide, if nothing changed meanwhile.
                if let change = changeSinceChecked(id, item, paths) { return change }
            }
            if let running = server {
                let result = CleanupTiming.measure("Codex server deletion") { running.delete(id, isCancelled: ctx.isCancelled) }
                switch result {
                case .unsupported, .lost:
                    running.close()
                    server = nil
                    // It can only have failed for a reason of its own. Try once more, then use the command.
                    restarts += 1
                    if result == .lost, restarts < 2, !request.isCancelled(), !request.stopRequested() { reopenServer() }
                    return result
                default: return result
                }
            }
            var command = command
            command.arguments = ["delete", "--force", id]
            return .init(store.runDetailed(command))
        }

        var index = 0
        while index < approved.count {
            let item = approved[index]
            guard !ctx.isCancelled() else {
                notRun = approved.count - index
                for rest in approved[index...] { note(rest, "skipped", reason: canceled) }
                break
            }
            /// The same cause holds for all the conversations that are left: say it once and stop.
            func keepRest(_ reason: String) {
                for rest in approved[index...] { note(rest, "kept", reason: reason) }
                index = approved.count
            }
            switch item.operation {
            case let .removeItems(paths):
                let checked = store.recheckClaudeFiles(item)
                // A canceled check is incomplete, which is not a change.
                guard !ctx.isCancelled() else { continue }
                finishing = true
                defer { finishing = false; index += 1 }
                guard checked != nil else {
                    skipped += 1
                    note(item, "kept", reason: changedOrInUse)
                    continue
                }
                var actionContext = ctx
                actionContext.approvedEntries = item.identities
                // Conversations never close Claude Code or any other process: an open one is kept.
                actionContext.allowProcessTermination = false
                if ctx.liveUsage != nil {
                    actionContext.liveUsage = {
                        guard sharedScopeMatches, let current = processes.look() else { return nil }
                        // Check the aggregate approval using the first conversation's own capture.
                        if !checkedSharedScope {
                            checkedSharedScope = true
                            sharedScopeMatches = ctx.approvedSharedAccess.matches(scope, usage: current, home: ctx.home)
                        }
                        return sharedScopeMatches ? current : nil
                    }
                }
                var removed: Int64 = 0
                let issues = CleanupFS.removeItems(paths, context: actionContext, approvedProcesses: [],
                    verifySession: { _ in
                        // The look at the processes takes time, and an agent can write or start meanwhile.
                        guard let current = store.recheckClaudeFiles(item) else { return false }
                        return store.claudeSessionStillMatches(current, approved: item, filter: filter)
                    },
                    recordDeletedBytes: { removed += $0 })
                freed += removed
                if issues.isEmpty {
                    deleted += 1
                    note(item, "deleted", freed: removed)
                    advance(files: Self.fileCount(item))
                } else {
                    failed += 1
                    problems += issues
                    lastFailure = issues.first
                    note(item, removed > 0 ? "partial" : "failed", freed: removed, reason: issues.joined(separator: "; "))
                }
            case let .commands(approvedCommands):
                guard let command = approvedCommands.first, let id = store.codexID(item) else {
                    skipped += 1
                    note(item, "kept", reason: changedOrInUse)
                    index += 1
                    continue
                }
                // Codex recomputes the thread's descendants from its state database and deletes the whole
                // subtree. Re-read that same family first: it must be exactly the approved one (one transcript
                // per thread, so the same paths mean the same threads), and every member must still pass the
                // activity, writer-lock, identity and transcript checks. Otherwise the whole family is kept.
                func stopReading(_ why: HistoryStore.CodexUnreadable) {
                    // Nothing was learned about any conversation, so none of them "changed".
                    indexUnreadable = why == .index
                    let message = why == .tool
                        ? tx("Codex's command could not be started.", "No se pudo iniciar el comando de Codex.")
                        : tx("Codex's list of conversations could not be read.", "No se pudo leer la lista de conversaciones de Codex.")
                    unread = approved.count - index
                    unreadMessage = message
                    problems.append(message + " " + tx("Conversations kept: ", "Conversaciones conservadas: ") + String(unread))
                    keepRest(message)
                }
                if group?.range.contains(index) != true || retried.contains(index) {
                    let why = readGroup(from: index)
                    // A canceled read is incomplete, which is not a change.
                    guard !ctx.isCancelled() else { continue }
                    if let why { stopReading(why); continue }
                }
                guard let fresh = group?.items[id], filter.includes(fresh, now: ctx.now),
                      fresh.row.paths == item.paths, fresh.threadIDs.count == item.paths.count,
                      fresh.row.identities == item.identities,
                      fresh.row.operation == item.operation, fresh.row.lastUsed == item.lastUsed,
                      fresh.row.detail == item.detail, case let .commands(commands) = fresh.row.operation,
                      commands.first == command else {
                    skipped += 1
                    note(item, "kept", reason: changedOrInUse)
                    index += 1
                    continue
                }
                switch familyIsUnchanged(id, fresh) {
                case let .failure(why):
                    if !ctx.isCancelled() { stopReading(why) }
                    continue
                case .success(nil):
                    guard !ctx.isCancelled() else { continue }
                    skipped += 1
                    note(item, "kept", reason: changedOrInUse, threads: fresh.threadIDs)
                    index += 1
                    continue
                case .success: break
                }
                // An updated Codex started a new index. The open servers would delete only from the old one.
                if let known = openIndex, known != store.indexPath, server != nil || reduced != nil {
                    reduced?.close()
                    reduced = nil
                    if server != nil { reopenServer() }
                    openIndex = nil
                    group = nil
                    continue
                }
                openIndex = store.indexPath
                // Codex (the app, its app-server or CLI workers) may stay open. A transcript of the family that any
                // process holds open, or whose use cannot be checked, keeps the family.
                let state = use(fresh.row.paths)
                guard !ctx.isCancelled() else { continue }
                switch state {
                case .closed: break
                case .open:
                    inUse += 1
                    note(item, "kept", reason: isOpen, threads: fresh.threadIDs)
                    index += 1
                    continue
                case .unknown:
                    // Each one already had its repeated inspection. Three in a row are not about the conversations.
                    stalled = ctx.liveUsage != nil && processes.last == nil ? stalled + 1 : 0
                    if stalled >= 3 {
                        unverified += approved.count - index
                        keepRest(usageUnknown)
                    } else {
                        unverified += 1
                        note(item, "kept", reason: usageUnknown, threads: fresh.threadIDs)
                        index += 1
                    }
                    continue
                }
                let folder = reduced?.folder(for: fresh)
                if folder == nil, let range = group?.range, range.count > 1 {
                    // The complete Codex takes seconds and other files matter to it: read this one again by itself.
                    alone = index
                    group = nil
                    continue
                }
                // Last look at writer locks and file identities, right before Codex unlinks the files.
                // Accepted residual: a transcript opened only for reading in the milliseconds since the look at the
                // processes. A thread that is written to, or that starts a subagent, has its writer lock.
                let idle = store.codexStillIdle(fresh)
                guard !ctx.isCancelled() else { continue }
                guard idle else {
                    skipped += 1
                    note(item, "kept", reason: changedOrInUse, threads: fresh.threadIDs)
                    index += 1
                    continue
                }
                finishing = true
                defer { finishing = false }
                ctx.deletionProgress?(.phase(.deleting))
                let paths = fresh.members.map(\.path)
                var outcome = removeThread(id, of: fresh, command, folder, paths)
                func remaining() -> [(id: String, path: String)] { fresh.members.filter { !HistoryStore.isGone($0.path) } }
                var left = remaining()
                // The server stopped, or cannot do this, and nothing was deleted: check again and use what is left.
                if outcome == .unsupported || outcome == .lost, left.count == fresh.members.count, retried.insert(index).inserted {
                    continue
                }
                // Codex follows only the links in its own table. Older subagents name their parent just in their own
                // record, so they outlive it. They are part of the approved family: delete each one the same way,
                // after the same checks, because deleting the previous one can take seconds.
                var openMembers = false
                if !left.contains(where: { $0.id == id }) {
                    for member in left where !HistoryStore.isGone(member.path) {
                        guard case let .success(.some(threads)) = familyIsUnchanged(member.id, fresh) else { continue }
                        let own = fresh.members.filter { threads.contains($0.id) }
                        let state = use(own.map(\.path))
                        openMembers = openMembers || state == .open
                        guard state == .closed else { continue }
                        let folder = reduced?.folder(for: fresh)
                        guard store.codexStillIdle(fresh, only: own) else { continue }
                        let next = removeThread(member.id, of: fresh, command, folder, own.map(\.path))
                        openMembers = openMembers || next == .inUse
                        if outcome.succeeded { outcome = next }
                    }
                    left = remaining()
                }
                // Whatever Codex reports, count only what is really gone from disk.
                let leftPaths = Set(left.map(\.path))
                let removed = fresh.allocated.reduce(Int64(0)) { $0 + (leftPaths.contains($1.key) ? 0 : $1.value) }
                freed += removed
                advance(files: fresh.members.count - left.count)
                let stuck = outcome.output.map { $0.timedOut || $0.launchFailed } == true && left.count == fresh.members.count
                stalled = stuck ? stalled + 1 : 0
                if left.isEmpty {
                    deleted += 1
                    if !outcome.succeeded { cliErrors += 1 }
                    note(item, "deleted", freed: removed,
                         reason: outcome.succeeded ? nil : tx("The files are gone, but Codex reported an error.", "Los archivos ya no están, pero Codex devolvió un error."),
                         threads: fresh.threadIDs, codexID: id, output: outcome.output)
                } else if left.count < fresh.members.count {
                    partly += 1
                    // Codex did its part: Cala did not ask it for a subagent that is open.
                    let reason = openMembers ? isOpen : codexLeftFiles
                    if openMembers { partlyOpen += 1 }
                    problems.append(openMembers ? tx("An agent of a deleted conversation is open and was kept.",
                                                     "Se conservó un agente abierto de una conversación borrada.") : codexLeftFiles)
                    note(item, "partial", freed: removed, reason: reason, threads: fresh.threadIDs, codexID: id, output: outcome.output)
                } else if outcome == .inUse {
                    inUse += 1
                    note(item, "kept", reason: isOpen, threads: fresh.threadIDs)
                } else if outcome == .changed {
                    skipped += 1
                    note(item, "kept", reason: changedOrInUse, threads: fresh.threadIDs)
                } else if outcome == .unverified {
                    unverified += 1
                    note(item, "kept", reason: usageUnknown, threads: fresh.threadIDs)
                } else {
                    failed += 1
                    let problem = outcome.succeeded ? codexLeftFiles : codexFailed
                    problems.append(problem)
                    lastFailure = problem
                    note(item, "failed", freed: removed, reason: problem, threads: fresh.threadIDs, codexID: id, output: outcome.output)
                    if stalled >= 3 {
                        // Codex itself is not answering. Waiting out its time limit for each one helps nobody.
                        index += 1
                        codexStopped = true
                        failed += approved.count - index
                        keepRest(tx("Codex stopped answering.", "Codex dejó de responder."))
                        continue
                    }
                }
                index += 1
            default:
                skipped += 1
                note(item, "kept", reason: changedOrInUse)
                index += 1
            }
        }
        let inUseProblem = tx("Conversations kept because they are open: ", "Conversaciones conservadas por estar abiertas: ") + String(inUse)
        if inUse > 0 { problems.append(inUseProblem) }
        let unverifiedProblem = tx("Conversations kept because their use could not be checked: ",
                               "Conversaciones conservadas porque no se pudo comprobar su uso: ") + String(unverified)
        if unverified > 0 { problems.append(unverifiedProblem) }
        let skippedProblem = tx("Conversations kept because they changed or are in use: ", "Conversaciones conservadas por cambios o uso: ") + String(skipped)
        if skipped > 0 { problems.append(skippedProblem) }
        var warnings: [String] = []
        if cliErrors > 0 {
            // The files are gone, but Codex reported an error: its own index may still list the conversation.
            warnings.append(tx("Codex returned an error; the conversation may still appear in its index: ",
                               "Codex devolvió un error; puede quedar en su índice: ") + String(cliErrors))
        }
        let keptUntouched = skipped + inUse + unverified + unread
        let keptWhole = keptUntouched + failed
        let closeOpen = tx("Close the conversations that are open and scan again.",
                           "Cierra las conversaciones que estén abiertas y vuelve a analizar.")
        let quitCodex = tx("Quit Codex and scan again.", "Cierra Codex y vuelve a analizar.")
        // Each cause with its reason and what to do about it. The step shown is that of the most conversations.
        let causes: [(count: Int, problem: String?, label: String, step: String)] = [
            (unread, problems.first { $0.hasPrefix(unreadMessage) }, Self.conversations(unread) + (indexUnreadable
                ? tx(": Codex's list could not be read", ": no se pudo leer la lista de Codex")
                : tx(": Codex could not be started", ": no se pudo iniciar Codex")),
             indexUnreadable ? quitCodex : tx("Check that Codex is installed and scan again.",
                                              "Comprueba que Codex esté instalado y vuelve a analizar.")),
            (failed, lastFailure, Self.conversations(failed) + (codexStopped ? tx(": Codex stopped answering", ": Codex dejó de responder")
                                                                : tx(": not deleted", ": sin borrar")),
             usesCodex ? quitCodex : problems.contains { $0.contains(CleanupFS.foreignFilesMessage) }
                ? CleanupNextStep.otherAccount.text : CleanupNextStep.scanAgain.text),
            (partly - partlyOpen, codexLeftFiles, Self.files(partly - partlyOpen) + tx(": Codex left them in place", ": Codex los conservó"), quitCodex),
            (partlyOpen, nil, Self.files(partlyOpen) + tx(": still open", ": siguen abiertos"), closeOpen),
            (inUse, inUseProblem, Self.conversations(inUse) + tx(": with open files", ": con archivos abiertos"),
             closeOpen),
            (unverified, unverifiedProblem, Self.conversations(unverified) + tx(": use could not be checked", ": no se pudo comprobar el uso"),
             tx("Scan again in a moment.", "Vuelve a analizar en un momento.")),
            (skipped, skippedProblem, Self.conversations(skipped) + tx(": changed or in use", ": con cambios o en uso"), CleanupNextStep.scanAgain.text),
        ].filter { $0.count > 0 }
        let most = causes.map(\.count).max() ?? 0
        let main = causes.first { $0.count == most }
        // The first problem is the one shown with the row.
        if let problem = main?.problem, let index = problems.firstIndex(of: problem) { problems.insert(problems.remove(at: index), at: 0) }
        let nextStep = notRun > most ? tx("Scan again to delete the rest.", "Vuelve a analizar para borrar el resto.") : main?.step
        let anyDeleted = deleted + partly > 0 || freed > 0
        var partial: CleanupPartialDeletion?
        if notRun > 0 || (anyDeleted && !causes.isEmpty) {
            partial = CleanupPartialDeletion(
                deletedFolders: anyDeleted ? [Self.conversations(deleted + partly) + " (" + diskBytes(freed) + ")"] : [],
                keptFolders: causes.map(\.label), notRun: notRun > 0 ? Self.conversations(notRun) : nil)
        }
        return .init(rowID: row.id, done: problems.isEmpty && notRun == 0, problems: problems, freedBytes: freed,
                     skippedItems: keptWhole + partly, nextStep: nextStep,
                     deletionWasBlocked: failed == 0 && partly == 0 && keptUntouched > 0,
                     partialDeletion: partial, warnings: warnings)
    }

    /// Transcripts of a Codex family; a Claude transcript and the files of its companion folder.
    private static func fileCount(_ item: CleanupRow) -> Int {
        max(1, item.identities.values.filter { $0.type == S_IFREG }.count)
    }

    private func serverOpener(_ ctx: CleanupContext) -> OpenCodexServer? {
        // An injected runner stands for Codex itself. Never start the real one behind it.
        openCodexServer ?? (ctx.runner is ToolProcess ? CodexAppServer.open : nil)
    }

    private func reducedOpener(_ ctx: CleanupContext) -> OpenCodexServer? {
        openReducedServer ?? (openCodexServer == nil && ctx.runner is ToolProcess ? CodexAppServer.openReduced : nil)
    }

    private func isCodexItem(_ item: CleanupRow) -> Bool {
        if case .commands = item.operation { return true }
        return false
    }

    private static func conversations(_ count: Int) -> String {
        count == 1 ? tx("1 conversation", "1 conversación")
                   : tx("\(count) conversations", "\(count) conversaciones")
    }

    private static func files(_ conversations: Int) -> String {
        conversations == 1 ? tx("files of 1 conversation", "archivos de 1 conversación")
                           : tx("files of \(conversations) conversations", "archivos de \(conversations) conversaciones")
    }

    private enum Use { case closed, open, unknown }

    /// Whether any process has a file of one conversation open.
    private static func use(_ paths: [String], _ ctx: CleanupContext, _ processes: ProcessLook) -> Use {
        guard !paths.isEmpty else { return .unknown }
        if ctx.liveUsage != nil {
            guard let users = ctx.processUsers(for: paths, capture: { processes.last }) else { return .unknown }
            if users.contains(where: { !$0.isUncertain }) { return .open }
            return users.isEmpty ? .closed : .unknown
        }
        var open = false
        for path in paths {
            guard let busy = ctx.busyPaths(for: path) else { return .unknown }
            open = open || !busy.isEmpty
        }
        return open ? .open : .closed
    }

    /// Looks at every process. Each deletion has its own look, never one taken for another.
    private final class ProcessLook {
        private let capture: () -> WorktreeProcessUsage?
        private let pause: (TimeInterval) -> Void
        /// The latest look. Nil when it failed.
        private(set) var last: WorktreeProcessUsage?

        init(_ ctx: CleanupContext) {
            capture = ctx.liveUsage ?? { nil }
            pause = ctx.pause
        }

        @discardableResult func look() -> WorktreeProcessUsage? {
            last = nil
            // A process that is starting or exiting can make one inspection fail. Repeat it once; a second
            // failure keeps the conversation.
            for attempt in 0..<2 where last == nil {
                if attempt > 0 { pause(0.25) }
                if let usage = capture(), !usage.ownInspectionFailed { last = usage }
            }
            return last
        }
    }
}

private extension CleanupContext {
    /// Waits in short steps so that canceling is noticed.
    func pause(_ seconds: TimeInterval) {
        let end = ProcessInfo.processInfo.systemUptime + seconds
        while !isCancelled(), ProcessInfo.processInfo.systemUptime < end {
            Thread.sleep(forTimeInterval: min(0.05, seconds))
        }
    }
}

/// Transcript summaries are hints for the window. Deletion reads the sources again.
final class CleanupTranscriptIndex: @unchecked Sendable {
    struct Summary: Codable, Equatable {
        let activity: Date?
        let cwd: String?
        let bytes: Int64
    }

    private struct Entry: Codable {
        let version: CleanupPreviewCache.Version
        let summary: Summary
        /// The reader that produced the summary. Deletion reads again with the current one, so an entry
        /// from an older reader could offer a conversation that deletion then refuses.
        var reader: Int? = nil

        /// The change of reader only affects Claude transcripts.
        func isCurrent(_ path: String) -> Bool {
            reader == CleanupTranscriptIndex.reader || (path as NSString).lastPathComponent.hasPrefix("rollout-")
        }
    }

    /// 3: Claude records with a message and no time count as written when the file was or when the message before
    /// them was, whichever is later.
    private static let reader = 3

    private final class Reference {
        weak var index: CleanupTranscriptIndex?
        init(_ index: CleanupTranscriptIndex) { self.index = index }
    }

    private static let registryLock = NSLock()
    private static var registry: [URL: Reference] = [:]

    static func shared(in directory: URL) -> CleanupTranscriptIndex {
        registryLock.withLock {
            if let index = registry[directory]?.index { return index }
            registry = registry.filter { $0.value.index != nil }
            let index = CleanupTranscriptIndex(directory: directory)
            registry[directory] = Reference(index)
            return index
        }
    }

    private let url: URL
    private let journal: URL
    private let lock = NSLock()
    private let writer = DispatchQueue(label: "cala.cleanup.transcript-index", qos: .utility)
    private var entries: [String: Entry]
    private var pending: [String: Entry] = [:]
    private var nextCheckpoint = ProcessInfo.processInfo.systemUptime + 1
    private var journalBytes: Int

    init(directory: URL) {
        url = directory.appendingPathComponent("cleanup-transcripts-v1.json")
        journal = directory.appendingPathComponent("cleanup-transcripts-checkpoints.jsonl")
        let decoder = JSONDecoder()
        entries = (try? Data(contentsOf: url)).flatMap { try? decoder.decode([String: Entry].self, from: $0) } ?? [:]
        let log = (try? Data(contentsOf: journal)) ?? Data()
        journalBytes = log.count
        for line in log.split(separator: 10) {
            if let batch = try? decoder.decode([String: Entry].self, from: line) {
                entries.merge(batch) { _, newer in newer }
            }
        }
        entries = entries.filter { $0.value.isCurrent($0.key) }
    }

    var isEmpty: Bool { lock.withLock { entries.isEmpty } }

    func summary(_ path: String, info: stat, refresh: Bool, read: () -> Summary?) -> Summary? {
        let version = CleanupPreviewCache.Version(info)
        if let hit = lock.withLock({ entries[path] }), hit.version == version { return hit.summary }
        guard refresh, let summary = read(), CleanupPreviewCache.Version.read(path) == version else { return nil }
        lock.withLock {
            let entry = Entry(version: version, summary: summary, reader: Self.reader)
            entries[path] = entry
            pending[path] = entry
            let now = ProcessInfo.processInfo.systemUptime
            if pending.count >= 128, now >= nextCheckpoint {
                nextCheckpoint = now + 2
                writer.async { self.checkpoint() }
            }
        }
        return summary
    }

    func save() {
        writer.sync { checkpoint() }
    }

    private func checkpoint() {
        let batch = lock.withLock {
            let batch = pending
            pending = [:]
            return batch
        }
        guard !batch.isEmpty else { return }
        CleanupTiming.measure("save conversation index checkpoint") {
            do {
                let directory = journal.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                       attributes: [.posixPermissions: 0o700])
                let fd = open(journal.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK, 0o600)
                guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
                let handle = FileHandle(fileDescriptor: fd)
                defer { try? handle.close() }
                var info = stat()
                guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                      info.st_uid == geteuid(), info.st_nlink == 1 else { throw CocoaError(.fileWriteUnknown) }
                // A leading newline also separates the next batch from an interrupted write.
                var record = Data([10])
                record.append(try JSONEncoder().encode(batch))
                record.append(10)
                try handle.write(contentsOf: record)
                journalBytes += record.count

                if journalBytes >= 12 * 1024 * 1024,
                   let snapshot = lock.withLock({ pending.isEmpty ? entries : nil }) {
                    // A crash before truncating just leaves batches already included in the snapshot.
                    try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
                    try handle.truncate(atOffset: 0)
                    journalBytes = 0
                }
            } catch {
                lock.withLock { pending.merge(batch) { newer, _ in newer } }
            }
        }
    }
}

/// A per-pass reader. Only successful desktop metadata decodes are reused, and only
/// while the file identity is unchanged. Live PIDs and directory contents are refreshed.
private final class HistoryStore {
    let ctx: CleanupContext
    let home: String
    let claude: String?
    let codex: String?
    private var desktopCache = [String: (CleanupFS.Identity, String?, Bool, Date?)]()
    private final class TranscriptDates {
        private static let key = "cala.cleanup.transcript-dates"
        private let iso = ISO8601DateFormatter()
        private let fractional = ISO8601DateFormatter()

        init() { fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds] }

        static func parse(_ value: String) -> Date? {
            let dictionary = Thread.current.threadDictionary
            let formatter: TranscriptDates
            if let current = dictionary[key] as? TranscriptDates { formatter = current }
            else {
                formatter = TranscriptDates()
                dictionary[key] = formatter
            }
            return formatter.fractional.date(from: value) ?? formatter.iso.date(from: value)
        }
    }
    private var codexTool: String?
    private var indexColumns = [String: Set<String>]()
    private var storesWithEdges = Set<String>()
    private let transcripts: CleanupTranscriptIndex?
    private let previewDevice: dev_t?
    /// Whether a transcript read once is not read again while its file is the same, down to its change time.
    var keepsReadTranscripts = false
    private var readTranscripts = [String: (version: CleanupPreviewCache.Version, summary: CleanupTranscriptIndex.Summary)]()
    private let readLock = NSLock()

    init(_ ctx: CleanupContext, useIndex: Bool = true) {
        self.ctx = ctx
        transcripts = useIndex && ctx.deferChecks ? ctx.previewCache.map { CleanupTranscriptIndex.shared(in: $0.directory) } : nil
        home = WorktreeCleanupCore.realPath(ctx.home)
        var homeInfo = stat()
        previewDevice = transcripts != nil && stat(home, &homeInfo) == 0 ? homeInfo.st_dev : nil
        let paths = CleanupDiscoveryPaths(home: ctx.home)
        func store(_ key: String, defaultFolder: String) -> String? {
            let raw = ctx.environment.variables[key] ?? ctx.home + "/" + defaultFolder
            guard let path = paths.expandingHome(raw), let root = paths.directory(path)?.path,
                  root != "/", root != WorktreeCleanupCore.realPath(ctx.home), ctx.sameVolumeAsHome(root) else { return nil }
            return root
        }
        claude = store("CLAUDE_CONFIG_DIR", defaultFolder: ".claude")
        codex = store("CODEX_HOME", defaultFolder: ".codex")
    }

    private struct ClaudeState {
        var archived = Set<String>()
        var open = Set<String>()
        var activity: [String: Date] = [:]
        var unknownActivity = Set<String>()
    }


    private func quiet(_ info: stat) -> Bool {
        let modified = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
        return ctx.now.timeIntervalSince1970 - modified >= 900
    }

    func warmTranscriptIndex() {
        guard transcripts != nil, !ctx.isCancelled() else { return }
        let (paths, state) = claudeSessions()
        _ = collect(paths, workers: 2) { claudeItem($0, state: state, refresh: true) }
        if let files = rolloutFiles() {
            _ = collect(files.keys.sorted(), workers: 2) { id -> CleanupTranscriptIndex.Summary? in
                guard let paths = files[id], paths.count == 1, let path = paths.first,
                      let info = eligibleFile(path) else { return nil }
                return transcriptSummary(path, info, codexID: id, refresh: true)
            }
        }
        transcripts?.save()
    }

    func discover(publish: ([HistoryItem]) -> Void) -> [HistoryItem] {
        let live = CleanupLookup(qos: ctx.historyIndexOnly ? .background : .userInitiated) { self.claudeSessions() }
        let files = CleanupTiming.measure("Codex rollout paths") { rolloutFiles() ?? [:] }
        let tool = files.isEmpty ? nil : verifiedCodex()
        let locks = codex.flatMap { names($0 + "/thread-writer-locks") }.map(Set.init)
        let sessionIndex = files.isEmpty ? nil : codexSessionIndex()
        let threads: [String: [CodexCleanupThread]]
        if tool == nil || locks == nil { threads = [:] }
        else if let index = ctx.codexThreadIndex { threads = index.wait() ?? [:] }
        else if let indexed = readThreadStates() { threads = indexed }
        else if transcripts == nil {
            // Standalone discovery can still read a store larger than the bulk output limit.
            var groups: [String: [CodexCleanupThread]] = [:]
            let ids = files.keys.sorted()
            for start in stride(from: 0, to: ids.count, by: 128) {
                if ctx.isCancelled() { return [] }
                let batch = Array(ids[start..<min(start + 128, ids.count)])
                if let read = threadStates(batch) { groups.merge(read) { first, _ in first } }
            }
            threads = groups
        } else { threads = [:] }

        func codexHistory(_ id: String, refresh: Bool) -> HistoryItem? {
            guard let tool, let locks, let sessionIndex else { return nil }
            return codexItem(id, threads: threads[id], files: files, tool: tool, sessionIndex: sessionIndex,
                             locks: locks, refresh: refresh)
        }
        let ids = threads.keys.sorted()
        if transcripts == nil {
            let (paths, state) = live.wait()
            let claude = paths.compactMap { ctx.isCancelled() ? nil : claudeItem($0, state: state) }
            return claude + ids.compactMap { ctx.isCancelled() ? nil : codexHistory($0, refresh: true) }
        }

        let cacheWasEmpty = transcripts?.isEmpty == true
        let codexIndexed = CleanupTiming.measure("indexed Codex offers") {
            cacheWasEmpty ? [:] : collect(ids, workers: 5) { codexHistory($0, refresh: false) }
        }
        if !codexIndexed.isEmpty { publish(ids.compactMap { codexIndexed[$0] }) }
        let refreshed = CleanupLookup(qos: ctx.historyIndexOnly ? .background : .userInitiated) {
            self.collect(ids.filter { codexIndexed[$0] == nil }, workers: self.ctx.historyIndexOnly ? 2 : CleanupLimits.progressiveWorkers) { codexHistory($0, refresh: true) }
        }
        let (paths, state) = live.wait()
        let claudeIndexed = CleanupTiming.measure("indexed Claude offers") {
            cacheWasEmpty ? [:] : collect(paths, workers: 3) { claudeItem($0, state: state, refresh: false) }
        }
        publish(paths.compactMap { claudeIndexed[$0] } + ids.compactMap { codexIndexed[$0] })
        let claudeRefreshed = collect(paths.filter { claudeIndexed[$0] == nil }, workers: 3) {
            claudeItem($0, state: state, refresh: true)
        }
        let codexRefreshed = refreshed.wait()
        transcripts?.save()
        return paths.compactMap { claudeIndexed[$0] ?? claudeRefreshed[$0] }
            + ids.compactMap { codexIndexed[$0] ?? codexRefreshed[$0] }
    }

    private func collect<Value>(_ keys: [String], workers limit: Int,
                                read: (String) -> Value?) -> [String: Value] {
        let lock = NSLock()
        var results = [String: Value]()
        let workers = min(limit, keys.count)
        if workers == 0 { return results }
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            var local = [String: Value]()
            for offset in stride(from: worker, to: keys.count, by: workers) {
                if ctx.isCancelled() { break }
                let key = keys[offset]
                local[key] = read(key)
            }
            lock.withLock { results.merge(local) { first, _ in first } }
        }
        return results
    }

    private func claudeSessions() -> ([String], ClaudeState?) {
        var claudePaths: [String] = []
        let state = CleanupTiming.measure("Claude session state") { claudeState() }
        if let claude, let projects = names(claude + "/projects"), state != nil {
            for slug in projects where allowedName(slug) {
                if ctx.isCancelled() { return ([], nil) }
                let root = claude + "/projects/" + slug
                claudePaths += (names(root) ?? []).filter { $0.hasSuffix(".jsonl") }.map { root + "/" + $0 }
            }
        }

        return (claudePaths, state)
    }

    func recheckClaudeFiles(_ row: CleanupRow) -> HistoryItem? {
        guard let claude, let path = row.paths.first, path.hasPrefix(claude + "/projects/"),
              let checked = claudeItem(path, state: ClaudeState()), checked.row.paths == row.paths,
              checked.row.identities == row.identities, checked.row.operation == row.operation else { return nil }
        // Session metadata is read once, after checking use and before the first unlink.
        return checked
    }

    func claudeSessionStillMatches(_ item: HistoryItem, approved: CleanupRow, filter: AgentConversationFilter) -> Bool {
        let id = item.row.id
        // Claude Code can be rewriting one of these small files. Unreadable twice still keeps the conversation.
        guard let state = claudeState() ?? { ctx.pause(0.1); return claudeState() }(), !state.open.contains(id), !state.unknownActivity.contains(id) else { return false }
        let archived = state.archived.contains(id)
        let activity = max(item.activity, state.activity[id] ?? .distantPast)
        return archived == (approved.detail == "archived") && activity == approved.lastUsed
            && filter.includes(activity: activity, archived: archived, now: ctx.now)
    }

    /// Why nothing at all can be said about Codex's conversations. Different from one that changed.
    enum CodexUnreadable: Error { case tool, index }

    /// Reads the approved conversations again, all with one look at the index and the folders.
    /// A conversation missing from the result changed; a failure says nothing about any of them.
    func recheckCodex(_ rows: ArraySlice<CleanupRow>) -> Result<[String: HistoryItem], CodexUnreadable> {
        guard let codex, let tool = verifiedCodex() else { return .failure(.tool) }
        let ids = rows.compactMap { $0.paths.first.flatMap(rolloutID) }
        guard !ids.isEmpty else { return .success([:]) }
        guard let files = rolloutFiles(), let threads = threadStates(ids), let sessionIndex = codexSessionIndex(),
              let locks = names(codex + "/thread-writer-locks").map(Set.init) else { return .failure(.index) }
        return .success(collect(ids, workers: CleanupLimits.progressiveWorkers) {
            codexItem($0, threads: threads[$0], files: files, tool: tool, sessionIndex: sessionIndex, locks: locks)
        })
    }

    /// The threads that Codex's index has now under `root`, when they are the approved ones and nothing about them
    /// changed. The root of the item needs all of them; a subagent that outlived it, some. With `partlyDeleted`,
    /// Codex already deleted others, or all.
    func codexFamily(_ root: String, of item: HistoryItem, partlyDeleted: Bool = false) -> Result<Set<String>?, CodexUnreadable> {
        guard let threads = threadStates([root], onlyRoots: root == item.members.first?.id)?[root, default: []] else { return .failure(.index) }
        let approved = Dictionary(item.indexed.map { ($0.id, $0) }) { first, _ in first }
        guard partlyDeleted || (!threads.isEmpty && (root != item.members.first?.id || threads.count == approved.count)),
              threads.allSatisfy({ thread in
                  approved[thread.id].map {
                      $0.updated_at == thread.updated_at && $0.archived == thread.archived && $0.rollout_path == thread.rollout_path
                          && $0.path_count == thread.path_count && $0.cwd == thread.cwd
                  } == true
              }) else { return .success(nil) }
        return .success(Set(threads.map(\.id)))
    }

    func codexID(_ row: CleanupRow) -> String? { row.paths.first.flatMap(rolloutID) }

    /// Writer locks and file identities, read again immediately before Codex deletes a conversation.
    /// `only` limits the check to what Codex left of a family after deleting its root.
    func codexStillIdle(_ item: HistoryItem, only members: [(id: String, path: String)]? = nil) -> Bool {
        guard let codex, let locks = names(codex + "/thread-writer-locks").map(Set.init) else { return false }
        return !(members?.map(\.id) ?? item.threadIDs).contains { locks.contains($0 + ".lock") }
            && (members?.map(\.path) ?? Array(item.row.identities.keys)).allSatisfy { path in
                var info = stat()
                return lstat(path, &info) == 0 && info.st_nlink == 1 && item.row.identities[path]?.matches(info) == true
            }
    }

    /// Codex can compress a transcript at any time. It is gone only when neither form is there.
    static func isGone(_ path: String) -> Bool {
        let other = path.hasSuffix(".zst") ? String(path.dropLast(4)) : path + ".zst"
        return [path, other].allSatisfy {
            var info = stat()
            return lstat($0, &info) != 0 && errno == ENOENT
        }
    }

    func codexServer(_ open: AgentHistorySource.OpenCodexServer) -> CodexThreadDeleting? {
        guard let codex, let tool = verifiedCodex() else { return nil }
        return open(tool, toolEnvironment, codex, ctx.isCancelled)
    }

    /// Nil unless `server` is a Codex whose deletion is known in detail. Any other one does all the work itself.
    func reducedCodex(_ server: CodexThreadDeleting, _ open: AgentHistorySource.OpenCodexServer?) -> CodexReducedHome? {
        guard let codex, let open, let tool = verifiedCodex(), let version = server.version,
              CodexReducedHome.knows(server) else { return nil }
        CodexReducedHome.removeStale()
        // Until Codex has read every transcript into its index, only the complete one may open it.
        guard indexIsComplete() else { return nil }
        return CodexReducedHome(codex: codex, version: version, tool: tool, environment: toolEnvironment, open: open, ctx: ctx)
    }

    /// Last update per thread in Codex's own session index. Absent file: empty. Unreadable or malformed: nil.
    private func codexSessionIndex() -> [String: Date]? {
        guard let codex else { return nil }
        let path = codex + "/session_index.jsonl"
        var info = stat()
        guard lstat(path, &info) == 0 else { return errno == ENOENT ? [:] : nil }
        guard info.st_mode & S_IFMT == S_IFREG, let handle = readHandle(path),
              let data = try? handle.readToEnd() else { return nil }
        var updated: [String: Date] = [:]
        for line in data.split(separator: 10) where !line.isEmpty {
            guard let record = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  let id = (record["id"] as? String)?.lowercased() else { return nil }
            guard let value = record["updated_at"] else { continue }
            let date: Date?
            if let text = value as? String { date = TranscriptDates.parse(text) }
            else if let number = value as? Double, number.isFinite, number > 0 {
                date = Date(timeIntervalSince1970: number > 1e11 ? number / 1000 : number)
            } else { date = nil }
            guard let date else { return nil }
            updated[id] = max(updated[id] ?? .distantPast, date)
        }
        return updated
    }

    // An absent optional store is empty. Unreadable metadata cannot prove a session is closed.
    private func names(_ path: String) -> [String]? {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return errno == ENOENT ? [] : nil }
        guard let stream = fdopendir(fd) else { close(fd); return nil }
        defer { closedir(stream) }
        var result = [String]()
        while !ctx.isCancelled() {
            errno = 0
            guard let entry = readdir(stream) else { return errno == 0 ? result.sorted() : nil }
            guard let name = withUnsafeBytes(of: entry.pointee.d_name, {
                String(validatingUTF8: $0.baseAddress!.assumingMemoryBound(to: CChar.self))
            }) else { return nil }
            if name != "." && name != ".." { result.append(name) }
        }
        return nil
    }

    private func walk(_ root: String, skipLinks: Bool = false, skipVanished: Bool = false, visit: (String) -> Bool) -> Bool {
        guard let entries = names(root) else { return false }
        for name in entries where allowedName(name) {
            if ctx.isCancelled() { return false }
            let path = root + "/" + name
            guard let stat = CleanupFS.Identity.read(path) else {
                // Codex deletes and compresses transcripts while this runs. A vanished one is not unreadable.
                if skipVanished, errno == ENOENT { continue }
                return false
            }
            switch stat.type {
            case S_IFDIR:
                guard ctx.sameVolumeAsHome(path), walk(path, skipLinks: skipLinks, skipVanished: skipVanished, visit: visit) else { return false }
            case S_IFREG:
                if !visit(path) { return false }
            case S_IFLNK:
                if !skipLinks || !visit(path) { return false }
            default: continue
            }
        }
        return true
    }

    private func allowedName(_ name: String) -> Bool {
        let key = name.lowercased()
        return !key.hasPrefix(".") && !["memory", "memory.md", "memories", "agent-memory", "claude.md", "auth"].contains(key)
            && !key.hasPrefix("auth.") && !key.hasPrefix("auth-") && !key.hasPrefix("settings") && !key.contains("credentials") && !key.contains(".sqlite")
    }

    private func readHandle(_ path: String) -> FileHandle? {
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { close(fd); return nil }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private func json(_ path: String) -> [String: Any]? {
        guard let handle = readHandle(path), let data = try? handle.readToEnd() else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private func claudeState() -> ClaudeState? {
        guard let claude else { return nil }
        var state = ClaudeState()
        let sessions = claude + "/sessions"
        guard let entries = names(sessions) else { return nil }
        for name in entries where name.hasSuffix(".json") {
            guard let pid = Int32(name.dropLast(5)), pid > 0,
                  kill(pid, 0) == 0 || errno != ESRCH else { continue }
            guard let record = json(sessions + "/" + name), record["pid"] as? Int32 == pid,
                  let id = record["sessionId"] as? String else { return nil }
            state.open.insert(id.lowercased())
        }
        let desktop = home + "/Library/Application Support/Claude/claude-code-sessions"
        let complete = walk(desktop) { path in
            let name = (path as NSString).lastPathComponent
            guard name.hasPrefix("local_"), name.hasSuffix(".json") else { return true }
            guard let identity = CleanupFS.Identity.read(path) else { return false }
            if desktopCache[path]?.0 != identity {
                guard let record = json(path) else { return false }
                let id = (record["cliSessionId"] as? String)?.lowercased()
                desktopCache[path] = (identity, id, record["isArchived"] as? Bool == true,
                                      desktopActivity(record["lastActivityAt"]))
            }
            if let (_, sessionID, archived, activity) = desktopCache[path], let id = sessionID {
                if archived { state.archived.insert(id) } else { state.open.insert(id) }
                if let activity {
                    state.activity[id] = max(state.activity[id] ?? .distantPast, activity)
                } else {
                    state.unknownActivity.insert(id)
                }
            }
            return true
        }
        return complete ? state : nil
    }

    private func desktopActivity(_ value: Any?) -> Date? {
        if let ms = value as? Double, ms.isFinite, ms > 0 {
            return Date(timeIntervalSince1970: ms / 1000)
        }
        if let text = value as? String { return TranscriptDates.parse(text) }
        return nil
    }

    private func claudeItem(_ path: String, state currentState: @autoclosure () -> ClaudeState?,
                            refresh: Bool = true) -> HistoryItem? {
        guard let claude else { return nil }
        let parts = path.dropFirst((claude + "/projects/").count).split(separator: "/")
        guard parts.count == 2, allowedName(String(parts[0])), path.hasSuffix(".jsonl") else { return nil }
        let id = String(parts[1].dropLast(6)).lowercased()
        guard UUID(uuidString: id) != nil, let info = eligibleFile(path),
              let state = currentState(), !state.open.contains(id), !state.unknownActivity.contains(id),
              var activity = transcriptSummary(path, info, refresh: refresh)?.activity else { return nil }
        activity = max(activity, state.activity[id] ?? .distantPast)
        let sibling = String(path.dropLast(6))
        var roots = [path]
        var identities = [path: CleanupFS.Identity(info)]
        var bytes = Int64(info.st_blocks) * 512
        var dir = stat()
        if lstat(sibling, &dir) == 0 {
            guard dir.st_mode & S_IFMT == S_IFDIR, quiet(dir),
                  let entries = CleanupFS.cacheInventory(sibling, ctx, accepts: { relative, item in
                      let name = (relative as NSString).lastPathComponent
                      return self.allowedName(name) && (item.type == S_IFDIR || item.type == S_IFREG)
                  }) else { return nil }
            for (name, expected) in entries {
                var entry = stat()
                guard lstat(name, &entry) == 0, expected.matches(entry),
                      quiet(entry) else { return nil }
                bytes += Int64(entry.st_blocks) * 512
                if name.hasPrefix(sibling + "/subagents/"), entry.st_mode & S_IFMT == S_IFREG,
                   name.hasSuffix(".jsonl") || name.hasSuffix(".jsonl.zst") {
                    guard let latest = transcriptSummary(name, entry, refresh: refresh)?.activity, lstat(name, &entry) == 0, expected.matches(entry) else { return nil }
                    activity = max(activity, latest)
                }
            }
            roots.append(sibling)
            identities.merge(entries) { old, _ in old }
        } else if errno != ENOENT { return nil }
        guard ctx.now.timeIntervalSince(activity) >= 900,
              !roots.contains(where: { CacheSourceSupport.overlaps($0, any: ctx.claimed) }),
              CleanupFS.Identity.read(path) == CleanupFS.Identity(info) else { return nil }
        return item(id, roots: roots, activity: activity, archived: state.archived.contains(id),
                    bytes: bytes, identities: identities, operation: .removeItems(roots))
    }

    private func eligibleFile(_ path: String) -> stat? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), ctx.entryOwner(path, info.st_uid) == getuid(),
              quiet(info), info.st_flags & UInt32(SF_DATALESS) == 0,
              !CacheSourceSupport.overlaps(path, any: ctx.claimed) else { return nil }
        if let previewDevice { return info.st_dev == previewDevice ? info : nil }
        guard ctx.sameVolumeAsHome(path), let handle = readHandle(path) else { return nil }
        var opened = stat()
        guard fstat(handle.fileDescriptor, &opened) == 0, CleanupFS.Identity(opened) == CleanupFS.Identity(info) else { return nil }
        return info
    }

    private func item(_ id: String, roots: [String], activity: Date, archived: Bool, bytes: Int64,
                      identities: [String: CleanupFS.Identity], operation: CleanupOperation) -> HistoryItem {
        let row = CleanupRow(id: id, source: .agentHistory, title: id, detail: archived ? "archived" : "",
                             paths: roots, safety: .review, recognized: true, autoMarkable: false, lastUsed: activity,
                             estimate: .init(bytes: bytes, kind: .exact), operation: operation, identities: identities)
        return HistoryItem(row: row, activity: activity, archived: archived)
    }

    private func transcriptSummary(_ path: String, _ info: stat, codexID: String? = nil,
                                   cwd: String? = nil, refresh: Bool) -> CleanupTranscriptIndex.Summary? {
        func read() -> CleanupTranscriptIndex.Summary {
            var project = cwd
            let activity = CleanupTiming.measure(path.hasSuffix(".zst") ? "decode zstd transcript" : "read transcript tail") {
                readTranscriptActivity(path, version: .init(info), codexID: codexID, cwd: &project)
            }
            return .init(activity: activity, cwd: project, bytes: Int64(info.st_blocks) * 512)
        }
        if let transcripts {
            return transcripts.summary(path, info: info, refresh: refresh) {
                let summary = read()
                return ctx.isCancelled() ? nil : summary
            }
        }
        guard keepsReadTranscripts else { return read() }
        let version = CleanupPreviewCache.Version(info)
        if let known = readLock.withLock({ readTranscripts[path] }), known.version == version { return known.summary }
        let summary = read()
        if summary.activity != nil { readLock.withLock { readTranscripts[path] = (version, summary) } }
        return summary
    }

    private static let transcriptTailLimit = 8 * 1024 * 1024

    private func readTranscriptActivity(_ path: String, version: CleanupPreviewCache.Version,
                                        codexID: String?, cwd: inout String?) -> Date? {
        guard let handle = readHandle(path) else { return nil }
        var opened = stat()
        guard fstat(handle.fileDescriptor, &opened) == 0, CleanupPreviewCache.Version(opened) == version,
              opened.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
        let written = Date(timeIntervalSince1970: Double(opened.st_mtimespec.tv_sec) + Double(opened.st_mtimespec.tv_nsec) / 1e9)
        do {
            if path.hasSuffix(".zst") {
                #if SWIFT_PACKAGE
                let reader = ZstdReader(handle: handle)
                // Ordinary zstd streams must be decoded from the beginning. Keep only the
                // header and a bounded tail, and parse the final records once.
                var blocks: [Data] = []
                var retained = 0
                var clipped = false
                var first = 0
                var needsHeader = true
                while !reader.finished {
                    guard !ctx.isCancelled() else { return nil }
                    let tail = try reader.read(upTo: 128 * 1024)
                    if needsHeader {
                        guard let headerEnd = tail.firstIndex(of: 10),
                              transcriptHeader(tail[..<headerEnd], codexID: codexID, cwd: &cwd) else { return nil }
                        needsHeader = false
                    }
                    if !tail.isEmpty { blocks.append(tail); retained += tail.count }
                    while first < blocks.count, retained - blocks[first].count >= Self.transcriptTailLimit {
                        retained -= blocks[first].count
                        blocks[first] = Data()
                        first += 1
                        clipped = true
                    }
                    if first >= 64 {
                        blocks.removeFirst(first)
                        first = 0
                    }
                }
                guard !needsHeader else { return nil }
                // Most transcripts have their last message in the final block.
                var tail = Data()
                for index in blocks.indices.dropFirst(first).reversed() {
                    tail = blocks[index] + tail
                    let boundary = !clipped && index == first && tail.count <= Self.transcriptTailLimit
                    if let activity = try timestamp(in: tail.suffix(Self.transcriptTailLimit),
                                                    startIsBoundary: boundary, codex: codexID != nil, written: written) { return activity }
                    if tail.count >= Self.transcriptTailLimit { break }
                }
                return nil
                #else
                // The standalone cleanup smoke check does not link Cala's Zstd reader.
                return nil
                #endif
            }
            if let prefix = try handle.read(upToCount: codexID == nil ? 16 * 1024 : 128 * 1024),
               let headerEnd = prefix.firstIndex(of: 10) {
                guard transcriptHeader(prefix[..<headerEnd], codexID: codexID, cwd: &cwd) else { return nil }
                if codexID == nil, cwd == nil {
                    for line in prefix.suffix(from: headerEnd + 1).split(separator: 10, maxSplits: 8) {
                        _ = transcriptHeader(line, codexID: nil, cwd: &cwd)
                        if cwd != nil { break }
                    }
                }
            } else if codexID != nil { return nil }
            let end = try handle.seekToEnd()
            let limit = min(end, UInt64(Self.transcriptTailLimit))
            var length = min(limit, 16 * 1024)
            var newest = false
            while length > 0 && !ctx.isCancelled() {
                try handle.seek(toOffset: end - length)
                guard let data = try handle.read(upToCount: Int(length)), data.count == length else { return nil }
                if let date = try timestamp(in: data, startIsBoundary: length == end, codex: codexID != nil, written: written, newest: newest) {
                    // A later Claude write can be bookkeeping or a message recorded out of order.
                    guard !newest, codexID == nil, written.timeIntervalSince(date) > 86_400 else { return date }
                    newest = true
                    length = limit
                    continue
                }
                if length == limit { break }
                length = min(limit, length * 2)
            }
        } catch { return nil }
        return nil
    }

    private func transcriptHeader(_ data: Data, codexID: String?, cwd: inout String?) -> Bool {
        let record = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if let codexID {
            guard record?["type"] as? String == "session_meta",
                  let payload = record?["payload"] as? [String: Any],
                  (payload["id"] as? String)?.lowercased() == codexID else { return false }
            cwd = (payload["cwd"] as? String) ?? cwd
        } else {
            cwd = (record?["cwd"] as? String) ?? cwd
        }
        return true
    }

    private func timestamp(in data: Data, startIsBoundary: Bool, codex: Bool, written: Date, newest: Bool = false) throws -> Date? {
        var latest: Date?
        var undated = false
        var end = data.endIndex
        while end > data.startIndex {
            let newline = data[..<end].lastIndex(of: 10)
            guard newline != nil || startIsBoundary else { break }
            let start = newline.map { data.index(after: $0) } ?? data.startIndex
            let line = data[start..<end]
            end = newline ?? data.startIndex
            if line.isEmpty { continue }
            guard let record = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let type = record["type"] as? String
            let payload = record["payload"] as? [String: Any]
            let payloadType = payload?["type"] as? String
            let codexMessage = (type == "response_item" && payloadType == "message") ||
                (type == "event_msg" && ["user_message", "agent_message"].contains(payloadType ?? ""))
            guard codex ? codexMessage : (["user", "assistant", "system"].contains(type ?? "") || record["message"] != nil) else {
                continue
            }
            var date: Date
            if let value = record["timestamp"] as? String, let parsed = TranscriptDates.parse(value) { date = parsed }
            else if !codex, record["timestamp"] == nil, !["user", "assistant", "system"].contains(type ?? "") {
                // Claude Code also stores copies of messages without a time ("api-request-blob"). The file's date can
                // be older than the messages before the copy, so go on to the first one with its own date.
                undated = true
                continue
            } else { throw CocoaError(.fileReadCorruptFile) }
            if undated { date = max(date, written) }
            if !newest { return date }
            latest = max(latest ?? date, date)
        }
        // A copy after or between the messages, or a transcript with nothing else.
        if undated, newest || startIsBoundary { return max(latest ?? written, written) }
        return latest
    }

    func run(_ command: ToolCommand) -> String? {
        guard let output = runDetailed(command) else { return nil }
        return output.status == 0 && !output.launchFailed && !output.timedOut ? output.stdout : nil
    }

    /// Like `run`, but keeps the exit status. Nil only when the operation was canceled before the tool started.
    func runDetailed(_ command: ToolCommand) -> ToolOutput? {
        guard !ctx.isCancelled() else { return nil }
        return ctx.runner.run(command, environment: toolEnvironment, cwd: "/", isCancelled: ctx.isCancelled)
    }

    private var toolEnvironment: [String: String] {
        var env = ctx.environment.processEnvironment(base: [:])
        env["HOME"] = home
        env["CODEX_HOME"] = codex
        return env
    }

    private func verifiedCodex() -> String? {
        guard !ctx.historyIndexOnly else { return nil }
        if let codexTool { return codexTool }
        guard let tool = ctx.tools.executable("codex"),
              let help = run(.init(executable: tool, arguments: ["delete", "--help"], timeout: 15)),
              help.contains("codex delete"), help.contains("--force") else { return nil }
        codexTool = tool
        return tool
    }

    private func rolloutID(_ path: String) -> String? {
        guard let codex else { return nil }
        guard path.hasPrefix(codex + "/sessions/") || path.hasPrefix(codex + "/archived_sessions/") else { return nil }
        guard path.dropFirst(codex.count + 1).split(separator: "/").allSatisfy({ allowedName(String($0)) }) else { return nil }
        let name = (path as NSString).lastPathComponent
        let suffix = name.hasSuffix(".jsonl.zst") ? ".jsonl.zst" : ".jsonl"
        guard name.hasPrefix("rollout-"), name.hasSuffix(suffix) else { return nil }
        let stem = name.dropLast(suffix.count)
        let uuid = String(stem.suffix(36)).lowercased()
        guard UUID(uuidString: uuid) != nil, stem.dropLast(36).last == "-" else { return nil }
        return uuid
    }

    private func rolloutFiles() -> [String: [String]]? {
        guard let codex else { return nil }
        var files: [String: [String]] = [:]
        for directory in ["sessions", "archived_sessions"] {
            let complete = walk(codex + "/" + directory, skipLinks: true, skipVanished: true) { path in
                if let id = self.rolloutID(path) { files[id, default: []].append(path) }
                return true
            }
            if !complete { return nil }
        }
        return files
    }

    /// For discovery, which has no other chance to read the index.
    func readThreadStates() -> [String: [CodexCleanupThread]]? {
        for attempt in 0..<3 {
            if attempt > 0 { ctx.pause(0.15) }
            if let states = threadStates() { return states }
            if ctx.isCancelled() { break }
        }
        return nil
    }

    private func indexIsComplete() -> Bool {
        withIndex { _, query, _ in query("SELECT status FROM backfill_state", false) } == "complete\n"
    }

    /// The index read last. A later version of Codex can start another one.
    private(set) var indexPath: String?

    /// Opens Codex's index with the live WAL visible. Never writes to Codex's files.
    /// `current` tells, after the queries, whether they all read the same index.
    private func withIndex<T>(_ read: (_ db: String, _ query: (_ sql: String, _ json: Bool) -> String?, _ current: () -> Bool) -> T?) -> T? {
        guard let codex, let files = names(codex) else { return nil }
        let stores = files.filter { $0.range(of: #"^state_[0-9]+\.sqlite$"#, options: .regularExpression) != nil }
        guard let latest = stores.max(by: { $0.compare($1, options: .numeric) == .orderedAscending }) else { return nil }
        let db = codex + "/" + latest
        indexPath = db
        for path in [db, db + "-wal", db + "-shm", db + "-journal"] {
            var info = stat()
            if lstat(path, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
                      let handle = readHandle(path) else { return nil }
                try? handle.close()
            } else if errno != ENOENT { return nil }
        }
        func version(_ suffix: String) -> CleanupPreviewCache.Version? { .read(db + suffix) }
        let main = version(""), wal = version("-wal")
        var copy: String?
        defer { if let copy { try? FileManager.default.removeItem(atPath: copy) } }
        let database: String, isLive: Bool
        if version("-shm") != nil, wal != nil {
            // Codex shares its live snapshot through these files.
            (database, isLive) = (db, true)
        } else if let wal, wal.size > 0 {
            // A Codex process that ended abruptly can leave its last changes in a WAL without shared memory, and
            // they stay there until Codex opens the store again. SQLite would have to create that file in Codex's
            // folder, so read a private copy (a clone, on APFS) of both files instead.
            guard let folder = ToolProcess.makeWorkingDirectory() else { return nil }
            copy = folder
            for suffix in ["", "-wal"] {
                guard copyfile(db + suffix, folder + "/" + latest + suffix, nil, copyfile_flags_t(COPYFILE_CLONE)) == 0 else { return nil }
            }
            (database, isLive) = (folder + "/" + latest, false)
        } else {
            // An immutable connection to a checkpointed store cannot create WAL sidecars.
            (database, isLive) = (URL(fileURLWithPath: db).absoluteString + "?immutable=1", false)
        }
        /// Without SQLite's own locks, the files must be the same before and after reading.
        func stillCurrent() -> Bool {
            isLive || version("") == main && version("-wal") == wal && version("-shm") == nil
        }
        guard stillCurrent() else { return nil }
        func query(_ sql: String, _ json: Bool) -> String? {
            let options = ["-init", "/dev/null", "-readonly", "-cmd", ".timeout 2000"] + (json ? ["-json"] : [])
            let limit = json ? 16 * 1024 * 1024 : 256 * 1024
            return CleanupTiming.measure("conversation index") {
                guard let output = runDetailed(.init(executable: "/usr/bin/sqlite3", arguments: options + [database, sql],
                                                     timeout: 10, stdoutLimit: limit)) else { return nil }
                guard output.status == 0, !output.launchFailed, !output.timedOut, output.stdoutComplete else {
                    NSLog("Cala could not read %@ (wal %d, live %d): status %d %@", latest, wal == nil ? 0 : 1, isLive ? 1 : 0,
                          output.status, String(output.stderr.prefix(200)))
                    return nil
                }
                return output.stdout
            }
        }
        return read(db, query, stillCurrent)
    }

    /// Read the index once per discovery. Execution restricts the same query to the approved roots and their
    /// descendants. Nil means the index could not be read, not that it is empty.
    func threadStates(_ ids: [String]? = nil, onlyRoots: Bool = true) -> [String: [CodexCleanupThread]]? {
        withIndex { db, query, isCurrent in
            if indexColumns[db] == nil {
                guard let columns = query("SELECT name FROM pragma_table_info('threads')", false) else { return nil }
                indexColumns[db] = Set(columns.split(separator: "\n").map(String.init))
            }
            if !storesWithEdges.contains(db) {
                guard let tables = query("SELECT name FROM sqlite_master WHERE name='thread_spawn_edges'", false) else { return nil }
                if !tables.isEmpty { storesWithEdges.insert(db) }
            }
            guard let columns = indexColumns[db], columns.isSuperset(of: ["id", "updated_at", "rollout_path"]) else { return nil }
            var edges: [String] = []
            if storesWithEdges.contains(db) {
                edges.append("SELECT parent_thread_id, child_thread_id FROM thread_spawn_edges")
            }
            if columns.contains("source") {
                // Older stores record the parent in the subagent's source metadata.
                edges.append("""
                    SELECT json_extract(source, '$.subagent.thread_spawn.parent_thread_id'), id
                    FROM threads WHERE CASE WHEN json_valid(source)
                        THEN json_type(source, '$.subagent.thread_spawn.parent_thread_id')='text' ELSE 0 END
                    """)
            }
            if columns.contains("attached_thread_parent_id") {
                edges.append("SELECT attached_thread_parent_id, id FROM threads WHERE attached_thread_parent_id IS NOT NULL")
            }
            if edges.isEmpty { edges = ["SELECT NULL, NULL WHERE 0"] }
            let archive = columns.contains("archived") ? "t.archived" : "0"
            // The latest of every activity time the index records for the thread.
            let activity = "max(" + (["t.updated_at"]
                + (columns.contains("updated_at_ms") ? ["coalesce(t.updated_at_ms / 1000.0, 0)"] : [])
                + (columns.contains("recency_at") ? ["coalesce(t.recency_at, 0)"] : [])
                + (columns.contains("recency_at_ms") ? ["coalesce(t.recency_at_ms / 1000.0, 0)"] : [])
                + ["0"]).joined(separator: ", ") + ")"
            let limit = ids.map { "AND id IN (" + $0.map { "'" + $0 + "'" }.joined(separator: ",") + ")" } ?? ""
            let cwd = columns.contains("cwd") ? "t.cwd" : "NULL"
            let sql = """
                WITH RECURSIVE edges(parent, child) AS (\(edges.joined(separator: " UNION "))),
                parents(child, ids, known) AS (
                    SELECT child, group_concat(parent), max(parent IN (SELECT id FROM threads)) FROM edges
                        WHERE parent IS NOT NULL GROUP BY child
                ),
                family(root, member) AS (
                    -- A subagent whose parent is gone is a conversation of its own. Nothing else would ever delete it.
                    SELECT id, id FROM threads WHERE \(onlyRoots ? "id NOT IN (SELECT child FROM parents WHERE known)" : "1")
                        \(limit)
                    UNION
                    SELECT family.root, edges.child FROM family JOIN edges ON edges.parent=family.member
                ),
                normalized(id, path) AS (
                    SELECT id, CASE WHEN substr(rollout_path, -10) = '.jsonl.zst'
                        THEN substr(rollout_path, 1, length(rollout_path)-4) ELSE rollout_path END FROM threads
                ),
                paths(path, copies) AS (SELECT path, count(*) FROM normalized GROUP BY path)
                SELECT family.root AS root_id, family.member AS id, \(activity) AS updated_at,
                    \(archive) AS archived, t.rollout_path, \(cwd) AS cwd,
                    coalesce(paths.copies, 0) AS path_count,
                    CASE WHEN family.member=family.root THEN parents.ids END AS missing_parents
                FROM family LEFT JOIN threads t ON t.id=family.member LEFT JOIN normalized n ON n.id=t.id LEFT JOIN paths ON paths.path=n.path
                    LEFT JOIN parents ON parents.child=family.member
                """
            guard let output = query(sql, true), isCurrent() else { return nil }
            if output.isEmpty { return [:] }
            let decoder = JSONDecoder()
            // A missing child/index field excludes its family, not unrelated results from this batch.
            guard let rows = (try? JSONSerialization.jsonObject(with: Data(output.utf8))) as? [[String: Any]] else { return nil }
            var threads: [String: [CodexCleanupThread]] = [:]
            var invalid = Set<String>()
            for row in rows {
                guard let root = row["root_id"] as? String else { return nil }
                guard let data = try? JSONSerialization.data(withJSONObject: row),
                      let entry = try? decoder.decode(CodexCleanupThread.self, from: data) else {
                    invalid.insert(root)
                    continue
                }
                threads[root, default: []].append(entry)
            }
            return threads.filter { !invalid.contains($0.key) }
        }
    }

    private func codexItem(_ id: String, threads: [CodexCleanupThread]?, files: [String: [String]], tool: String,
                           sessionIndex: [String: Date], locks cachedLocks: Set<String>? = nil,
                           refresh: Bool = true) -> HistoryItem? {
        guard let codex, let threads, let root = threads.first(where: { $0.id == id }) else { return nil }
        // The index lost the parent, but its transcript exists: the subagent still belongs to it.
        if let parents = root.missing_parents, parents.split(separator: ",").contains(where: { files[String($0)] != nil }) { return nil }
        let activeIDs = [ctx.environment.variables["CODEX_THREAD_ID"], ProcessInfo.processInfo.environment["CODEX_THREAD_ID"]]
            .compactMap { $0?.lowercased() }
        var activity = Date.distantPast
        var identities: [String: CleanupFS.Identity] = [:]
        var allocated: [String: Int64] = [:]
        for thread in threads {
            let indexed = thread.rollout_path
            guard thread.root_id == id, thread.path_count == 1,
                  let matches = files[thread.id], matches.count == 1, let path = matches.first,
                  path == indexed || (indexed.hasSuffix(".jsonl") && path == indexed + ".zst"),
                  identities[path] == nil, !activeIDs.contains(thread.id),
                  thread.updated_at.isFinite, thread.updated_at > 0, let info = eligibleFile(path), info.st_nlink == 1 else { return nil }
            // The index can lag behind the transcript, including for compressed rollouts.
            guard let summary = transcriptSummary(path, info, codexID: thread.id, cwd: thread.cwd, refresh: refresh),
                  let transcript = summary.activity else { return nil }
            // Last activity, never creation: newest message, last write to the transcript and both indexes.
            let modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
            activity = max(activity, transcript, modified, Date(timeIntervalSince1970: thread.updated_at),
                           sessionIndex[thread.id.lowercased()] ?? .distantPast)
            guard CleanupFS.Identity.read(path) == CleanupFS.Identity(info) else { return nil }
            identities[path] = CleanupFS.Identity(info)
            allocated[path] = transcripts == nil
                ? CleanupMeasure.exact([path], excluding: [], isCancelled: ctx.isCancelled) : summary.bytes
        }
        guard ctx.now.timeIntervalSince(activity) >= 900,
              let locks = cachedLocks ?? names(codex + "/thread-writer-locks").map(Set.init),
              !threads.contains(where: { locks.contains($0.id + ".lock") }),
              !ctx.isCancelled(), identities.allSatisfy({ path, identity in
                  var info = stat()
                  return lstat(path, &info) == 0 && info.st_nlink == 1 && identity.matches(info)
              }) else { return nil }
        guard let path = files[id]?.first else { return nil }
        let roots = [path] + allocated.keys.filter { $0 != path }.sorted()
        let command = ToolCommand(executable: tool, arguments: ["delete", "--force", id], timeout: 30)
        var history = item(id, roots: roots, activity: activity,
                           archived: path.hasPrefix(codex + "/archived_sessions/") || root.archived == 1,
                           bytes: allocated.values.reduce(0, +), identities: identities, operation: .commands([command]))
        history.allocated = allocated
        history.threadIDs = threads.map(\.id)
        history.members = threads.compactMap { thread in files[thread.id]?.first.map { (thread.id, $0) } }
        history.indexed = threads
        history.archiveAgrees = history.members.count == threads.count && zip(threads, history.members).allSatisfy {
            ($0.archived == 1) == $1.path.hasPrefix(codex + "/archived_sessions/")
        }
        return history
    }
}

/// What Codex answered when asked to delete one thread. The files on disk have the last word.
enum CodexDeletion: Equatable {
    case deleted
    /// Another process is writing the conversation, and Codex refused to delete it.
    case inUse
    case refused(ToolOutput?)
    /// This Codex has no such request. Nothing was deleted.
    case unsupported
    /// The server ended or stopped answering, so the outcome is unknown.
    case lost
    /// Cala did not ask: it changed, or its use could not be checked, after another Codex could not delete it.
    case changed, unverified

    /// From the exit of `codex delete`. Nil output means it was canceled before starting.
    init(_ output: ToolOutput?) {
        if let output, output.status == 0, !output.launchFailed, !output.timedOut { self = .deleted }
        else if output?.stderr.contains(Self.activeWriter) == true { self = .inUse }
        else { self = .refused(output) }
    }

    static let activeWriter = "active writer"
    var succeeded: Bool { self == .deleted }

    /// For the cleanup history, which records an exit status per conversation.
    var output: ToolOutput? {
        switch self {
        case .deleted: return .init(status: 0, stdout: "", stderr: "", timedOut: false, launchFailed: false)
        case let .refused(output): return output
        case .inUse, .unsupported, .changed, .unverified: return .init(status: 1, stdout: "", stderr: "", timedOut: false, launchFailed: false)
        case .lost: return .init(status: -1, stdout: "", stderr: "", timedOut: true, launchFailed: false)
        }
    }
}

protocol CodexThreadDeleting: AnyObject {
    /// Codex's own version. Nil when it did not say.
    var version: String? { get }
    func delete(_ id: String, isCancelled: () -> Bool) -> CodexDeletion
    func close()
}

extension CodexThreadDeleting {
    var version: String? { nil }
}

/// The same Codex, looking at one folder of transcripts instead of all of them.
///
/// Before deleting, Codex reads the start of every transcript, twice, for three things: every file of the thread,
/// forks whose history continues from it, and threads attached to it. With thousands of transcripts that takes
/// seconds per deletion. Cala reads the same once, keeps it up to date, and for a family with none of those outside
/// its own files asks Codex to delete it from a temporary home where `sessions` is a link to its folder. The databases,
/// writer locks and settings are the real ones, so Codex does all the deleting, in its own order, with its own checks.
/// Anything else, and any version of Codex not read and tested in detail, goes through the complete home.
fileprivate final class CodexReducedHome {
    /// Add a version only after comparing its deletion code and its results on a copy (docs/cleanup-deletion-review.md).
    static let knownVersions: Set<String> = ["0.180.0"]
    static func knows(_ server: CodexThreadDeleting) -> Bool { server.version.map(knownVersions.contains) == true }

    let version: String?
    private let codex: String
    private let home: String
    /// Held while the home is in use. macOS frees it if Cala ends in any way.
    private let lock: Int32
    private let server: CodexThreadDeleting
    private let references: CodexReferences
    private var referencesAreComplete = false
    private var namedThreads: (version: CleanupPreviewCache.Version?, text: String)?
    private(set) var isLost = false
    private var isClosed = false

    init?(codex: String, version: String, tool: String, environment: [String: String],
          open: AgentHistorySource.OpenCodexServer, ctx: CleanupContext) {
        guard Self.supports(codex), let folder = ToolProcess.makeWorkingDirectory() else { return nil }
        let home = WorktreeCleanupCore.realPath(folder)
        // Before the first link, which is what identifies a home that can be removed.
        guard let lock = Self.lock(home) else { rmdir(home); return nil }
        var links = [(codex + "/thread-writer-locks", home + "/thread-writer-locks")]
        var info = stat()
        if lstat(codex + "/config.toml", &info) == 0 { links.append((codex + "/config.toml", home + "/config.toml")) }
        var environment = environment
        environment["CODEX_HOME"] = home
        environment["CODEX_SQLITE_HOME"] = environment["CODEX_SQLITE_HOME"] ?? codex
        guard links.allSatisfy({ symlink($0.0, $0.1) == 0 }), let server = open(tool, environment, home, ctx.isCancelled) else {
            try? FileManager.default.removeItem(atPath: home)
            Darwin.close(lock)
            return nil
        }
        self.version = version
        self.codex = codex
        self.home = home
        self.lock = lock
        self.server = server
        references = CodexReferences(codex)
        if server.version != version { close(); return nil }
    }

    /// Nil when it is not a folder of ours, or another Cala is using it. The folder itself is opened, never a link.
    private static func lock(_ home: String) -> Int32? {
        let fd = open(home, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var opened = stat(), named = stat()
        guard fstat(fd, &opened) == 0, opened.st_uid == getuid(), flock(fd, LOCK_EX | LOCK_NB) == 0,
              // Another Cala may have removed it between both.
              lstat(home, &named) == 0, named.st_ino == opened.st_ino, named.st_dev == opened.st_dev else {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    /// Homes of a Cala that ended without removing its own. Other commands use the same place, so a home is known by
    /// its link to the writer locks, and one in use by its lock.
    static func removeStale() {
        let parent = WorktreeCleanupCore.realPath(ToolProcess.workingDirectories)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: parent)) ?? [] where name.hasPrefix("run-") {
            let home = parent + "/" + name
            var info = stat()
            guard lstat(home + "/thread-writer-locks", &info) == 0, info.st_mode & S_IFMT == S_IFLNK, let lock = lock(home) else { continue }
            defer { Darwin.close(lock) }
            // Removing a link never touches what it points to.
            try? FileManager.default.removeItem(atPath: home)
        }
    }

    /// Settings and data that Codex looks for next to `sessions`, and that this home does not have.
    private static func supports(_ codex: String) -> Bool {
        var info = stat()
        return lstat(codex + "/thread-writer-locks", &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
            && ["rollout-images", "managed_config.toml"].allSatisfy { lstat(codex + "/" + $0, &info) != 0 && errno == ENOENT }
    }

    /// With each group of conversations: every transcript that is new or changed.
    func readAgain() {
        referencesAreComplete = CleanupTiming.measure("Codex references") { references.update() }
        namedThreads = nil
    }

    /// The folder that has everything Codex needs to see to delete this family. Nil when that is not certain.
    func folder(for item: HistoryItem) -> String? {
        guard referencesAreComplete, item.archiveAgrees, Self.supports(codex), hasNoName(item.members.map(\.id)),
              coordinationLockIsFree() else { return nil }
        // Transcripts created since the group was read. `delete` looks at the lock again after this, so what is left
        // unseen is a fork made in the milliseconds until Codex has the lock, or one that takes the lock in the last of them.
        referencesAreComplete = CleanupTiming.measure("Codex new references") { references.addNew() }
        guard referencesAreComplete, references.areInside(item.members) else { return nil }
        let folders = Set(item.members.map { ($0.path as NSString).deletingLastPathComponent })
        guard var common = folders.first else { return nil }
        while !folders.allSatisfy({ $0 == common || $0.hasPrefix(common + "/") }) { common = (common as NSString).deletingLastPathComponent }
        let root = common.dropFirst(codex.count + 1).split(separator: "/").first
        return common.hasPrefix(codex + "/") && (root == "sessions" || root == "archived_sessions") ? common : nil
    }

    /// Codex also removes a thread's name from its session index, which is replaced rather than edited.
    private func hasNoName(_ ids: [String]) -> Bool {
        let path = codex + "/session_index.jsonl"
        let version = CleanupPreviewCache.Version.read(path)
        if version == nil, errno != ENOENT { return false }
        if namedThreads == nil || namedThreads?.version != version {
            guard let text = version == nil ? "" : try? String(contentsOfFile: path, encoding: .utf8) else { return false }
            namedThreads = (version, text.lowercased())
        }
        return !ids.contains { namedThreads?.text.contains($0.lowercased()) != false }
    }

    /// Codex takes this lock before it looks for forks and attached threads. If it had to wait for it, the reduced one
    /// would not see those created meanwhile, but the complete one would. Only a look: Codex needs the lock itself.
    /// False when it cannot be known. The file is never created, and no link is followed.
    private func coordinationLockIsFree() -> Bool {
        let fd = open(codex + "/thread-writer-locks/.coordination.lock", O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
        // Without the file, nobody has the lock.
        guard fd >= 0 else { return errno == ENOENT }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, flock(fd, LOCK_EX | LOCK_NB) == 0 else { return false }
        // Closing is not enough if a process being started has a copy of the descriptor.
        return flock(fd, LOCK_UN) == 0
    }

    func delete(_ id: String, in folder: String, isCancelled: () -> Bool) -> CodexDeletion {
        // Archived threads are in their own folder, and Codex tells them apart by it.
        let archived = folder == codex + "/archived_sessions" || folder.hasPrefix(codex + "/archived_sessions/")
        let link = home + (archived ? "/archived_sessions" : "/sessions")
        let other = home + (archived ? "/sessions" : "/archived_sessions")
        let next = home + "/next"
        unlink(next)
        guard unlink(other) == 0 || errno == ENOENT, symlink(folder, next) == 0, rename(next, link) == 0,
              WorktreeCleanupCore.realPath(link) == folder,
              // The last thing before asking.
              coordinationLockIsFree() else { return .refused(nil) }
        let result = server.delete(id, isCancelled: isCancelled)
        if result == .lost || result == .unsupported { isLost = true }
        return result
    }

    func close() {
        server.close()
        guard !isClosed else { return }
        isClosed = true
        // Only links and the files Codex creates in any new home. Removing a link never touches what it points to.
        try? FileManager.default.removeItem(atPath: home)
        Darwin.close(lock)
    }
}

/// What the first record of every transcript says about other threads, as Codex's own scan reads it
/// (`RolloutReferenceIndex`). Where the two could differ, this one sees more.
fileprivate final class CodexReferences {
    private struct Header {
        var thread: String?
        var historyBase: String?
        var attachedTo: String?
        /// Has every field without which Codex would not recognize the record.
        var isComplete = false
    }
    private struct Entry {
        let version: CleanupPreviewCache.Version
        /// Thread and transcript named by the file. A reverted thread has more than one transcript.
        let named: (thread: String, rollout: String)?
        let header: Header
    }

    private let codex: String
    private var entries = [String: Entry]()

    init(_ codex: String) { self.codex = codex }

    /// Reads what is new or changed. False if anything could not be read: then nothing can be ruled out.
    func update() -> Bool {
        guard let paths = list() else { return false }
        entries = entries.filter { paths.contains($0.key) }
        var pending = [String]()
        for path in paths {
            let version = CleanupPreviewCache.Version.read(path)
            // Deleted or compressed meanwhile. Its other form is new, and is seen before the next deletion.
            if version == nil, errno == ENOENT { entries[path] = nil } else if version == nil || entries[path]?.version != version { pending.append(path) }
        }
        return read(pending)
    }

    /// Only names, which takes milliseconds: a new fork is a new file.
    func addNew() -> Bool {
        guard let paths = list() else { return false }
        return read(paths.filter { entries[$0] == nil })
    }

    /// Whether these are all the transcripts of their threads, and nothing outside them needs any.
    func areInside(_ members: [(id: String, path: String)]) -> Bool {
        let ids = Set(members.map(\.id)), paths = Dictionary(members.map { ($0.path, $0.id) }) { first, _ in first }
        guard members.count == paths.count, ids.count == paths.count else { return false }
        var found = 0
        for (path, entry) in entries {
            if let id = paths[path] {
                guard entry.header.isComplete, entry.header.thread == id, entry.named?.thread == id, entry.named?.rollout == id else { return false }
                found += 1
            } else if [entry.header.thread, entry.header.historyBase, entry.header.attachedTo, entry.named?.thread, entry.named?.rollout]
                .contains(where: { $0.map(ids.contains) == true }) { return false }
        }
        return found == paths.count
    }

    /// Every transcript, in the folders Codex goes through and without following links, as it does.
    private func list() -> Set<String>? {
        var result = Set<String>()
        var folders = [codex + "/sessions", codex + "/archived_sessions"]
        while let folder = folders.popLast() {
            let fd = open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else {
                if errno == ENOENT { continue }
                return nil
            }
            guard let stream = fdopendir(fd) else { Darwin.close(fd); return nil }
            defer { closedir(stream) }
            while true {
                errno = 0
                guard let entry = readdir(stream) else {
                    if errno != 0 { return nil }
                    break
                }
                guard let name = withUnsafeBytes(of: entry.pointee.d_name, {
                    String(validatingUTF8: $0.baseAddress!.assumingMemoryBound(to: CChar.self))
                }) else { return nil }
                switch Int32(entry.pointee.d_type) {
                case DT_DIR where name != "." && name != "..": folders.append(folder + "/" + name)
                case DT_REG where name.hasPrefix("rollout-") && (name.hasSuffix(".jsonl") || name.hasSuffix(".jsonl.zst")):
                    result.insert(folder + "/" + name)
                case DT_UNKNOWN: return nil
                default: continue
                }
            }
        }
        return result
    }

    private func read(_ paths: [String]) -> Bool {
        guard !paths.isEmpty else { return true }
        let lock = NSLock()
        var complete = true
        let workers = min(CleanupLimits.progressiveWorkers, paths.count)
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            for offset in stride(from: worker, to: paths.count, by: workers) {
                let path = paths[offset]
                guard let version = CleanupPreviewCache.Version.read(path) else {
                    if errno != ENOENT { lock.withLock { complete = false } }
                    continue
                }
                if let header = Self.header(path, version) {
                    let entry = Entry(version: version, named: Self.ids(path), header: header)
                    lock.withLock { entries[path] = entry }
                } else {
                    var info = stat()
                    // Codex deletes and compresses transcripts at any time.
                    let gone = lstat(path, &info) != 0 && errno == ENOENT
                    lock.withLock {
                        entries[path] = nil
                        if !gone { complete = false }
                    }
                }
            }
        }
        return complete
    }

    /// `rollout-2026-12-25T10-20-30-<thread>[_<transcript>].jsonl[.zst]`
    private static func ids(_ path: String) -> (thread: String, rollout: String)? {
        var name = Substring((path as NSString).lastPathComponent)
        if name.hasSuffix(".zst") { name = name.dropLast(4) }
        guard name.hasPrefix("rollout-"), name.hasSuffix(".jsonl") else { return nil }
        name = name.dropFirst(8).dropLast(6)
        guard name.count > 20, name.dropFirst(19).first == "-" else { return nil }
        let ids = name.dropFirst(20).split(separator: "_", maxSplits: 1, omittingEmptySubsequences: false).map { $0.lowercased() }
        guard let thread = ids.first, let rollout = ids.last, ids.allSatisfy({ $0.count == 36 && UUID(uuidString: $0) != nil }) else { return nil }
        return (thread, rollout)
    }

    /// The first `session_meta` record. Nil when it cannot be known.
    private static func header(_ path: String, _ version: CleanupPreviewCache.Version) -> Header? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let next: () throws -> Data?
        if path.hasSuffix(".zst") {
            #if SWIFT_PACKAGE
            let reader = ZstdReader(handle: handle, limits: .init(inputChunk: 32 * 1024))
            next = { reader.finished ? nil : try reader.read(upTo: 64 * 1024) }
            #else
            // The standalone cleanup smoke check does not link Cala's Zstd reader.
            return nil
            #endif
        } else {
            next = { try handle.read(upToCount: 64 * 1024).flatMap { $0.isEmpty ? nil : $0 } }
        }
        var pending = Data(), seen = 0
        do {
            while let chunk = try next() {
                pending.append(chunk)
                seen += chunk.count
                while let end = pending.firstIndex(of: 10) {
                    let record = (try? JSONSerialization.jsonObject(with: pending[..<end])) as? [String: Any]
                    if let record, record["type"] as? String == "session_meta" { return parse(record) }
                    pending = Data(pending[(end + 1)...])
                }
                if seen > 32 << 20 { return nil }
            }
        } catch { return nil }
        // Codex ignores a transcript without that record. One being created may not have it yet.
        return Date().timeIntervalSince1970 - Double(version.modifiedSeconds) > 3600 ? Header() : nil
    }

    private static func parse(_ record: [String: Any]) -> Header? {
        guard let fields = record["payload"] as? [String: Any], let thread = fields["id"] as? String else { return nil }
        var header = Header(thread: thread.lowercased())
        if let base = fields["history_base"], !(base is NSNull) {
            guard let id = (base as? [String: Any])?["thread_id"] as? String else { return nil }
            header.historyBase = id.lowercased()
        }
        if let attached = fields["attached_thread"], !(attached is NSNull) {
            guard let attached = attached as? Bool else { return nil }
            if attached {
                guard let parent = fields["forked_from_id"] as? String else { return nil }
                header.attachedTo = parent.lowercased()
            }
        }
        header.isComplete = record["timestamp"] is String
            && ["session_id", "timestamp", "cwd", "originator", "cli_version"].allSatisfy { fields[$0] is String }
        return header
    }
}

/// Codex's app server (`codex app-server`, JSON lines over its standard input and output) and its `thread/delete`
/// request. `codex delete` starts this same server for each conversation. Starting takes about 0.1 s: nearly all the
/// time of a deletion is Codex reading the start of every transcript twice (see `CodexReducedHome`).
final class CodexAppServer: CodexThreadDeleting {
    private enum Reply {
        case result([String: Any])
        case error(String, code: Int)
        case none
    }

    private let process = Process()
    private let input: Int32
    private let output: Int32
    private let pipes: [Pipe]
    private let timeout: TimeInterval
    private var buffer = Data()
    private var lastID = 0
    private var closed = false
    private(set) var version: String?

    /// Nil when this Codex has no app server, or it did not start for the expected folder.
    static func open(_ executable: String, _ environment: [String: String], _ codexHome: String,
                     _ isCancelled: () -> Bool) -> CodexThreadDeleting? {
        CodexAppServer(executable, environment, codexHome: codexHome, isCancelled: isCancelled)
    }

    /// Without Codex's background jobs over the transcripts, which are for the complete folder, nor its catalog of
    /// plugins, which every new home would download again.
    static func openReduced(_ executable: String, _ environment: [String: String], _ codexHome: String,
                            _ isCancelled: () -> Bool) -> CodexThreadDeleting? {
        CodexAppServer(executable, environment, codexHome: codexHome,
                       options: ["-c", "features.local_thread_store_compression=false",
                                 "-c", "features.background_paginated_rollout_migration=false",
                                 "-c", "features.plugins=false"], isCancelled: isCancelled)
    }

    init?(_ executable: String, _ environment: [String: String], codexHome: String, options: [String] = [],
          timeout: TimeInterval = 60, isCancelled: () -> Bool) {
        let stdin = Pipe(), stdout = Pipe()
        pipes = [stdin, stdout]
        input = stdin.fileHandleForWriting.fileDescriptor
        output = stdout.fileHandleForReading.fileDescriptor
        self.timeout = timeout
        // A server that ended must fail the write, not end Cala.
        guard fcntl(input, F_SETNOSIGPIPE, 1) == 0, fcntl(input, F_SETFL, O_NONBLOCK) == 0,
              fcntl(output, F_SETFL, O_NONBLOCK) == 0 else { return nil }
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["app-server"] + options
        process.environment = environment
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        try? stdin.fileHandleForReading.close()
        try? stdout.fileHandleForWriting.close()
        let client = ["name": "cala", "title": "Cala", "version": "1"]
        guard case let .result(server) = request("initialize", ["clientInfo": client], isCancelled: isCancelled),
              // Never delete in a different Codex folder from the one that was checked.
              (server["codexHome"] as? String).map({ WorktreeCleanupCore.realPath($0) == WorktreeCleanupCore.realPath(codexHome) }) ?? true,
              send(["method": "initialized"]) else {
            close()
            return nil
        }
        // "cala/0.180.0 (Mac OS ...": the name given above, then Codex's version.
        if let agent = server["userAgent"] as? String, agent.hasPrefix("cala/") {
            version = agent.dropFirst(5).split(separator: " ").first.map(String.init)
        }
    }

    deinit { close() }

    func delete(_ id: String, isCancelled: () -> Bool) -> CodexDeletion {
        guard !closed else { return .lost }
        switch request("thread/delete", ["threadId": id], isCancelled: isCancelled) {
        case .result: return .deleted
        case .none: return .lost
        case let .error(message, code):
            if message.contains(CodexDeletion.activeWriter) { return .inUse }
            if code == -32601 || message.contains("unknown variant") || message.contains("experimentalApi") { return .unsupported }
            NSLog("Cala: Codex refused to delete a conversation: %@", String(message.prefix(300)))
            return .refused(.init(status: 1, stdout: "", stderr: message, timedOut: false, launchFailed: false))
        }
    }

    /// Closing its input ends the server normally. Only this process is ever signalled.
    func close() {
        guard !closed else { return }
        closed = true
        try? pipes[0].fileHandleForWriting.close()
        defer { try? pipes[1].fileHandleForReading.close() }
        func ended(within seconds: TimeInterval) -> Bool {
            let limit = ProcessInfo.processInfo.systemUptime + seconds
            while process.isRunning {
                guard ProcessInfo.processInfo.systemUptime < limit else { return false }
                // Keep its output moving: a full pipe would stop it from ending.
                _ = receive(waiting: 20)
                buffer.removeAll()
            }
            return true
        }
        if ended(within: 3) { return }
        process.terminate()
        if !ended(within: 2) { kill(process.processIdentifier, SIGKILL) }
    }

    private func send(_ message: [String: Any]) -> Bool {
        guard var data = try? JSONSerialization.data(withJSONObject: message, options: .withoutEscapingSlashes) else { return false }
        data.append(10)
        let limit = ProcessInfo.processInfo.systemUptime + 10
        while !data.isEmpty {
            let count = data.withUnsafeBytes { Darwin.write(input, $0.baseAddress, $0.count) }
            if count > 0 { data = Data(data.dropFirst(count)) }
            else if errno == EAGAIN {
                guard ProcessInfo.processInfo.systemUptime < limit else { return false }
                usleep(5_000)
            } else if errno != EINTR { return false }
        }
        return true
    }

    private func request(_ method: String, _ params: [String: Any], isCancelled: () -> Bool) -> Reply {
        lastID += 1
        guard !isCancelled(), send(["id": lastID, "method": method, "params": params]) else { return .none }
        var limit = ProcessInfo.processInfo.systemUptime + timeout
        var stopping = false
        while true {
            while let end = buffer.firstIndex(of: 10) {
                let line = Data(buffer[buffer.startIndex..<end])
                buffer = Data(buffer[(end + 1)...])
                // Everything else is a notification for an interface, or a late answer to an older request.
                guard let message = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                      message["method"] == nil, message["id"] as? Int == lastID else { continue }
                if let error = message["error"] as? [String: Any] {
                    return .error(error["message"] as? String ?? "", code: error["code"] as? Int ?? 0)
                }
                return .result(message["result"] as? [String: Any] ?? [:])
            }
            // A deletion in progress is allowed to finish: its files would otherwise be in an unknown state.
            if !stopping, isCancelled() {
                stopping = true
                limit = min(limit, ProcessInfo.processInfo.systemUptime + 5)
            }
            guard ProcessInfo.processInfo.systemUptime < limit, buffer.count < 16 * 1024 * 1024,
                  receive(waiting: 100) else { return .none }
        }
    }

    /// False when the server closed its output.
    private func receive(waiting milliseconds: Int32) -> Bool {
        var poller = pollfd(fd: output, events: Int16(POLLIN), revents: 0)
        guard poll(&poller, 1, milliseconds) > 0 else { return true }
        var bytes = [UInt8](repeating: 0, count: 64 * 1024)
        let count = read(output, &bytes, bytes.count)
        if count > 0 { buffer.append(contentsOf: bytes[..<count]) }
        return count > 0 || (count < 0 && (errno == EAGAIN || errno == EINTR))
    }
}
