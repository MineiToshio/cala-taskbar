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
}

struct CodexCleanupThread: Decodable {
    let root_id: String
    let id: String
    let updated_at: Double
    let archived: Int
    let rollout_path: String
    let path_count: Int
    let cwd: String?
}

struct AgentHistorySource: CleanupSource {
    let id: CleanupSourceID = .agentHistory
    private let codexCLIIsRunning: () -> Bool

    init(codexCLIIsRunning: @escaping () -> Bool = AgentHistorySource.hasCodexProcess) {
        self.codexCLIIsRunning = codexCLIIsRunning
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
        HistoryStore(ctx).threadStates()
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
        guard let filter = row.conversationFilter, let approved = row.conversationItems,
              !approved.isEmpty, approved.allSatisfy({ item in
                  switch item.operation {
                  case .commands: return row.id == "agentHistory:codex:" + filter.rawValue
                  case .removeItems: return row.id == "agentHistory:claude:" + filter.rawValue
                  default: return false
                  }
              }) else { return .init(rowID: row.id, done: false) }
        let store = HistoryStore(ctx)
        let scope = approved.flatMap(\.paths)
        var checkedSharedScope = false
        var sharedScopeMatches = true
        var skipped = 0
        var inUse = 0
        var unverified = 0
        var partly = 0
        var cliErrors = 0
        var failed = 0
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
        let changedOrInUse = tx("It changed or is in use.", "Cambió o está en uso.")
        for (index, item) in approved.enumerated() {
            guard !ctx.isCancelled() else {
                failed += approved.count - index
                problems.append(tx("The operation was canceled.", "Se canceló la operación."))
                for rest in approved[index...] {
                    note(rest, "skipped", reason: tx("The operation was canceled.", "Se canceló la operación."))
                }
                break
            }
            switch item.operation {
            case let .removeItems(paths):
                guard let fresh = store.recheckClaudeFiles(item) else {
                    skipped += 1
                    note(item, "kept", reason: changedOrInUse)
                    continue
                }
                var actionContext = ctx
                actionContext.approvedEntries = item.identities
                // Conversations never close Claude Code or any other process: an open one is kept.
                actionContext.allowProcessTermination = false
                if let capture = ctx.liveUsage {
                    actionContext.liveUsage = {
                        guard sharedScopeMatches, let usage = capture(), !usage.ownInspectionFailed else { return nil }
                        // Check the aggregate approval using the first conversation's own capture.
                        if !checkedSharedScope {
                            checkedSharedScope = true
                            sharedScopeMatches = ctx.approvedSharedAccess.matches(scope, usage: usage, home: ctx.home)
                        }
                        return sharedScopeMatches ? usage : nil
                    }
                }
                var removed: Int64 = 0
                let issues = CleanupFS.removeItems(paths, context: actionContext, approvedProcesses: [],
                    verifySession: { closedProcesses in
                        // Closing an approved process can flush data. Recheck the complete conversation in that case.
                        guard let current = closedProcesses ? store.recheckClaudeFiles(item) : fresh else { return false }
                        return store.claudeSessionStillMatches(current, approved: item, filter: filter)
                    },
                    recordDeletedBytes: { removed += $0 })
                freed += removed
                if issues.isEmpty {
                    deleted += 1
                    note(item, "deleted", freed: removed)
                } else {
                    failed += 1
                    problems += issues
                    note(item, removed > 0 ? "partial" : "failed", freed: removed, reason: issues.joined(separator: "; "))
                }
            case let .commands(approvedCommands):
                guard let command = approvedCommands.first else {
                    skipped += 1
                    note(item, "kept", reason: changedOrInUse)
                    continue
                }
                // `codex delete` recomputes the thread's descendants from its state database and deletes the
                // whole subtree. Re-read that same family first: it must be exactly the approved one (one
                // transcript per thread, so the same paths mean the same threads), and every member must still
                // pass the activity, writer-lock, identity and transcript checks. Otherwise the whole family is kept.
                guard let fresh = store.recheckCodex(item), filter.includes(fresh, now: ctx.now),
                      fresh.row.paths == item.paths, fresh.threadIDs.count == item.paths.count,
                      fresh.row.identities == item.identities,
                      fresh.row.operation == item.operation, fresh.row.lastUsed == item.lastUsed,
                      fresh.row.detail == item.detail, case let .commands(commands) = fresh.row.operation,
                      commands.first == command else {
                    skipped += 1
                    note(item, "kept", reason: changedOrInUse)
                    continue
                }
                // Codex (the app, its app-server or CLI workers) may stay open. After the slow family read, and
                // immediately before the last lock/identity look and the CLI call, one fresh process snapshot
                // covers every file of the family: a transcript that any process holds open, or whose use
                // cannot be checked, keeps the family.
                if ctx.liveUsage != nil || codexIsRunning(ctx) {
                    switch Self.use(fresh.row.paths, ctx) {
                    case .closed: break
                    case .open:
                        inUse += 1
                        note(item, "kept", reason: tx("It is open: a process is using its files.", "Está abierta: un proceso usa sus archivos."),
                             threads: fresh.threadIDs)
                        continue
                    case .unknown:
                        unverified += 1
                        note(item, "kept", reason: tx("Its use could not be checked.", "No se pudo comprobar su uso."),
                             threads: fresh.threadIDs)
                        continue
                    }
                }
                // Last look at writer locks and file identities, right before Codex unlinks the files.
                // Accepted residual: a descendant spawned, or a transcript opened, in the milliseconds between
                // these checks and Codex's own read is deleted with its family.
                guard store.codexStillIdle(fresh) else {
                    skipped += 1
                    note(item, "kept", reason: changedOrInUse, threads: fresh.threadIDs)
                    continue
                }
                ctx.deletionProgress?(.phase(.deleting))
                let output = store.runDetailed(command)
                let ran = output.map { $0.status == 0 && !$0.launchFailed && !$0.timedOut } ?? false
                // Whatever Codex reports, count only what is really gone from disk.
                var removed: Int64 = 0
                var remaining = 0
                for (path, bytes) in fresh.allocated {
                    var info = stat()
                    if lstat(path, &info) != 0, errno == ENOENT { removed += bytes }
                    else { remaining += 1 }
                }
                freed += removed
                let codexID = command.arguments.last ?? item.id
                if remaining == 0 {
                    deleted += 1
                    if !ran { cliErrors += 1 }
                    note(item, "deleted", freed: removed,
                         reason: ran ? nil : tx("The files are gone, but Codex reported an error.", "Los archivos ya no están, pero Codex devolvió un error."),
                         threads: fresh.threadIDs, codexID: codexID, output: output)
                } else if remaining < fresh.allocated.count {
                    partly += 1
                    problems.append(tx("Codex left some conversation files in place.", "Codex conservó algunos archivos de conversación."))
                    note(item, "partial", freed: removed, reason: tx("Codex left some conversation files in place.", "Codex conservó algunos archivos de conversación."),
                         threads: fresh.threadIDs, codexID: codexID, output: output)
                } else {
                    failed += 1
                    let problem = ran ? tx("Codex left some conversation files in place.", "Codex conservó algunos archivos de conversación.")
                                      : tx("Codex could not delete the conversation.", "Codex no pudo borrar la conversación.")
                    problems.append(problem)
                    note(item, "failed", freed: removed, reason: problem, threads: fresh.threadIDs, codexID: codexID, output: output)
                }
            default:
                skipped += 1
                note(item, "kept", reason: changedOrInUse)
            }
        }
        if inUse > 0 {
            problems.append(tx("Conversations kept because they are open: ", "Conversaciones conservadas por estar abiertas: ") + String(inUse))
        }
        if unverified > 0 {
            problems.append(tx("Conversations kept because their use could not be checked: ",
                               "Conversaciones conservadas porque no se pudo comprobar su uso: ") + String(unverified))
        }
        if skipped > 0 {
            problems.append(tx("Conversations kept because they changed or are in use: ", "Conversaciones conservadas por cambios o uso: ") + String(skipped))
        }
        var warnings: [String] = []
        if cliErrors > 0 {
            // The files are gone, but Codex reported an error: its own index may still list the conversation.
            warnings.append(tx("Codex returned an error; the conversation may still appear in its index: ",
                               "Codex devolvió un error; puede quedar en su índice: ") + String(cliErrors))
        }
        let keptWhole = skipped + inUse + unverified + failed
        var keptLabels = keptWhole > 0 ? [Self.conversations(keptWhole)] : []
        if partly > 0 {
            keptLabels.append(partly == 1 ? tx("files of 1 conversation", "archivos de 1 conversación")
                                          : tx("files of \(partly) conversations", "archivos de \(partly) conversaciones"))
        }
        let partial = (deleted + partly > 0 || freed > 0) && !keptLabels.isEmpty ? CleanupPartialDeletion(
            deletedFolders: [Self.conversations(deleted + partly) + " (" + diskBytes(freed) + ")"],
            keptFolders: keptLabels) : nil
        return .init(rowID: row.id, done: problems.isEmpty, problems: problems, freedBytes: freed,
                     skippedItems: keptWhole + partly,
                     deletionWasBlocked: failed == 0 && partly == 0 && skipped + inUse + unverified > 0,
                     partialDeletion: partial, warnings: warnings)
    }

    private func isCodexItem(_ item: CleanupRow) -> Bool {
        if case .commands = item.operation { return true }
        return false
    }

    private static func conversations(_ count: Int) -> String {
        count == 1 ? tx("1 conversation", "1 conversación")
                   : tx("\(count) conversations", "\(count) conversaciones")
    }

    private enum Use { case closed, open, unknown }

    /// One fresh process snapshot for all files of one conversation.
    private static func use(_ paths: [String], _ ctx: CleanupContext) -> Use {
        guard !paths.isEmpty else { return .unknown }
        if let capture = ctx.liveUsage {
            guard let users = ctx.processUsers(for: paths, capture: capture) else { return .unknown }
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
    }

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
    }

    var isEmpty: Bool { lock.withLock { entries.isEmpty } }

    func summary(_ path: String, info: stat, refresh: Bool, read: () -> Summary?) -> Summary? {
        let version = CleanupPreviewCache.Version(info)
        if let hit = lock.withLock({ entries[path] }), hit.version == version { return hit.summary }
        guard refresh, let summary = read(), CleanupPreviewCache.Version.read(path) == version else { return nil }
        lock.withLock {
            let entry = Entry(version: version, summary: summary)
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
    private let transcripts: CleanupTranscriptIndex?
    private let previewDevice: dev_t?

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
        else if let indexed = threadStates() { threads = indexed }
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
        guard let state = claudeState(), !state.open.contains(id), !state.unknownActivity.contains(id) else { return false }
        let archived = state.archived.contains(id)
        let activity = max(item.activity, state.activity[id] ?? .distantPast)
        return archived == (approved.detail == "archived") && activity == approved.lastUsed
            && filter.includes(activity: activity, archived: archived, now: ctx.now)
    }

    func recheckCodex(_ row: CleanupRow) -> HistoryItem? {
        guard let path = row.paths.first else { return nil }
        guard let id = rolloutID(path), let tool = verifiedCodex(),
              let files = rolloutFiles(), let threads = threadStates([id]),
              let sessionIndex = codexSessionIndex() else { return nil }
        return codexItem(id, threads: threads[id], files: files, tool: tool, sessionIndex: sessionIndex)
    }

    /// Writer locks and file identities, read again immediately before Codex deletes a conversation.
    func codexStillIdle(_ item: HistoryItem) -> Bool {
        guard let codex, let locks = names(codex + "/thread-writer-locks").map(Set.init) else { return false }
        return !item.threadIDs.contains { locks.contains($0 + ".lock") }
            && item.row.identities.allSatisfy { path, identity in
                var info = stat()
                return lstat(path, &info) == 0 && info.st_nlink == 1 && identity.matches(info)
            }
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

    private func walk(_ root: String, skipLinks: Bool = false, visit: (String) -> Bool) -> Bool {
        guard let entries = names(root) else { return false }
        for name in entries where allowedName(name) {
            if ctx.isCancelled() { return false }
            let path = root + "/" + name
            guard let stat = CleanupFS.Identity.read(path) else { return false }
            switch stat.type {
            case S_IFDIR:
                guard ctx.sameVolumeAsHome(path), walk(path, skipLinks: skipLinks, visit: visit) else { return false }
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
        return read()
    }

    private static let transcriptTailLimit = 8 * 1024 * 1024

    private func readTranscriptActivity(_ path: String, version: CleanupPreviewCache.Version,
                                        codexID: String?, cwd: inout String?) -> Date? {
        guard let handle = readHandle(path) else { return nil }
        var opened = stat()
        guard fstat(handle.fileDescriptor, &opened) == 0, CleanupPreviewCache.Version(opened) == version,
              opened.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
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
                                                    startIsBoundary: boundary, codex: codexID != nil) { return activity }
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
                if let date = try timestamp(in: data, startIsBoundary: length == end, codex: codexID != nil, newest: newest) {
                    // A later Claude write can be bookkeeping or a message recorded out of order.
                    let modified = Double(opened.st_mtimespec.tv_sec) + Double(opened.st_mtimespec.tv_nsec) / 1e9
                    guard !newest, codexID == nil, modified - date.timeIntervalSince1970 > 86_400 else { return date }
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

    private func timestamp(in data: Data, startIsBoundary: Bool, codex: Bool, newest: Bool = false) throws -> Date? {
        var latest: Date?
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
            guard let value = record["timestamp"] as? String, let date = TranscriptDates.parse(value) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            if !newest { return date }
            latest = max(latest ?? date, date)
        }
        return latest
    }

    func run(_ command: ToolCommand) -> String? {
        guard let output = runDetailed(command) else { return nil }
        return output.status == 0 && !output.launchFailed && !output.timedOut ? output.stdout : nil
    }

    /// Like `run`, but keeps the exit status. Nil only when the operation was canceled before the tool started.
    func runDetailed(_ command: ToolCommand) -> ToolOutput? {
        guard !ctx.isCancelled() else { return nil }
        var env = ctx.environment.processEnvironment(base: [:])
        env["HOME"] = home
        env["CODEX_HOME"] = codex
        return ctx.runner.run(command, environment: env, cwd: "/", isCancelled: ctx.isCancelled)
    }

    private func verifiedCodex() -> String? {
        guard !ctx.historyIndexOnly else { return nil }
        if let codexTool { return codexTool }
        guard let tool = ctx.tools.executable("codex"),
              let help = run(.init(executable: tool, arguments: ["delete", "--help"], timeout: 5)),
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
            let complete = walk(codex + "/" + directory, skipLinks: true) { path in
                if let id = self.rolloutID(path) { files[id, default: []].append(path) }
                return true
            }
            if !complete { return nil }
        }
        return files
    }

    /// Read the index once per discovery, with the live WAL visible. Execution
    /// restricts the same query to the approved root and its descendants.
    func threadStates(_ ids: [String]? = nil) -> [String: [CodexCleanupThread]]? {
        guard let codex, let files = names(codex) else { return nil }
        let stores = files.filter { $0.range(of: #"^state_[0-9]+\.sqlite$"#, options: .regularExpression) != nil }
        guard let latest = stores.max(by: { $0.compare($1, options: .numeric) == .orderedAscending }) else { return nil }
        let db = codex + "/" + latest
        for path in [db, db + "-wal", db + "-shm", db + "-journal"] {
            var info = stat()
            if lstat(path, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
                      let handle = readHandle(path) else { return nil }
                try? handle.close()
            } else if errno != ENOENT { return nil }
        }
        // An immutable connection to a checkpointed store cannot create WAL sidecars.
        // When a WAL exists, use its live snapshot only with the existing shared-memory file.
        let wal = files.contains(latest + "-wal")
        guard !wal || files.contains(latest + "-shm") else { return nil }
        let database = wal ? db : URL(fileURLWithPath: db).absoluteString + "?immutable=1"
        func query(_ sql: String, json: Bool = false) -> String? {
            let options = ["-init", "/dev/null", "-readonly"] + (json ? ["-json"] : [])
            let limit = json && ids == nil ? 16 * 1024 * 1024 : 256 * 1024
            return CleanupTiming.measure("conversation index") {
                run(.init(executable: "/usr/bin/sqlite3", arguments: options + [database, sql],
                          timeout: 10, stdoutLimit: limit))
            }
        }
        if indexColumns[db] == nil {
            guard let columns = query("SELECT name FROM pragma_table_info('threads')") else { return nil }
            indexColumns[db] = Set(columns.split(separator: "\n").map(String.init))
        }
        guard let columns = indexColumns[db], columns.isSuperset(of: ["id", "updated_at", "rollout_path"]),
              let tables = query("SELECT name FROM sqlite_master WHERE name='thread_spawn_edges'") else { return nil }
        var edges: [String] = []
        if !tables.isEmpty {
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
            family(root, member) AS (
                SELECT id, id FROM threads WHERE id NOT IN (SELECT child FROM edges WHERE parent IS NOT NULL)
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
                coalesce(paths.copies, 0) AS path_count
            FROM family LEFT JOIN threads t ON t.id=family.member LEFT JOIN normalized n ON n.id=t.id LEFT JOIN paths ON paths.path=n.path
            """
        guard let output = query(sql, json: true) else { return nil }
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

    private func codexItem(_ id: String, threads: [CodexCleanupThread]?, files: [String: [String]], tool: String,
                           sessionIndex: [String: Date], locks cachedLocks: Set<String>? = nil,
                           refresh: Bool = true) -> HistoryItem? {
        guard let codex, let threads, let root = threads.first(where: { $0.id == id }) else { return nil }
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
        return history
    }
}
