import Darwin
import Foundation

enum AgentConversationFilter: String, CaseIterable {
    case olderThan30Days, olderThan7Days, archivedOnly, allExceptOpen

    var title: String {
        switch self {
        case .olderThan30Days: return tx("Older than 30 days", "Más de 30 días")
        case .olderThan7Days: return tx("Older than 7 days", "Más de 7 días")
        case .archivedOnly: return tx("Archived only", "Solo archivadas")
        case .allExceptOpen: return tx("All except open conversations", "Todas menos las abiertas")
        }
    }

    fileprivate func includes(_ item: HistoryItem, now: Date) -> Bool {
        switch self {
        case .olderThan30Days: return now.timeIntervalSince(item.activity) > 30 * 86400
        case .olderThan7Days: return now.timeIntervalSince(item.activity) > 7 * 86400
        case .archivedOnly: return item.archived
        case .allExceptOpen: return true
        }
    }
}

extension CleanupRow {
    var conversationTrashBytes: Int64 { conversationFilter == nil ? 0 : selectedTrashBytes }
    var conversationPermanentBytes: Int64 { conversationFilter == nil ? 0 : selectedPermanentBytes }
}

fileprivate struct HistoryItem {
    let row: CleanupRow
    let activity: Date
    let archived: Bool
    var allocated: [String: Int64] = [:]
    // The same pinned offer, projected without decoding compressed message bodies.
    var projected: CleanupRow? = nil
}

struct AgentHistorySource: CleanupSource {
    let id: CleanupSourceID = .agentHistory
    private let codexCLIIsRunning: () -> Bool

    init(codexCLIIsRunning: @escaping () -> Bool = AgentHistorySource.hasCodexProcess) {
        self.codexCLIIsRunning = codexCLIIsRunning
    }

    static var codexOpenNote: String {
        tx("Codex was open: its conversations were left for next time",
           "Codex estaba abierto: sus conversaciones se dejaron para la próxima vez")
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

    func discoveryRoots(_ ctx: CleanupContext) -> [String]? {
        let store = HistoryStore(ctx)
        return [store.claude, store.codex].compactMap { $0 }
    }

    func discover(_ ctx: CleanupContext) -> [CleanupRow] {
        let store = HistoryStore(ctx)
        let items = store.discover()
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
                let bytes = selected.reduce(Int64(0)) { $0 + ($1.estimate?.bytes ?? 0) }
                let provisional = selected.contains { $0.estimate?.kind == .upTo }
                let permanent = provisional
                    ? tx("Deleted permanently. Cala will verify compressed conversations and skip any that don’t match the age you chose.",
                         "Se borran para siempre. Cala verificará las conversaciones comprimidas y omitirá las que no cumplan la antigüedad elegida.")
                    : tx("Deleted permanently", "Se borran para siempre")
                return CleanupRow(id: "agentHistory:" + (codex ? "codex:" : "claude:") + filter.rawValue,
                                  source: id, title: codex ? "Codex" : "Claude Code",
                                  detail: codex ? permanent : tx("Moved to Trash", "Van a la Papelera"),
                                  warning: codex ? permanent : tx("Review these conversations before moving them to the Trash.",
                                                                  "Revisa estas conversaciones antes de enviarlas a la Papelera."),
                                  paths: paths,
                                  safety: selected.isEmpty ? .showOnly : .review,
                                  recognized: true, autoMarkable: false, conversationFilter: filter,
                                  estimate: .init(bytes: bytes, kind: provisional ? .upTo : .exact),
                                  operation: selected.isEmpty ? .none : codex ? .commands(commands) : .moveToTrash(paths),
                                  conversationItems: selected)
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
                  case .moveToTrash: return row.id == "agentHistory:claude:" + filter.rawValue
                  default: return false
                  }
              }) else { return .init(rowID: row.id, done: false) }
        let store = HistoryStore(ctx)
        var skipped = 0
        var failed = 0
        var codexSkipped = 0
        var freed: Int64 = 0
        var trashed: Int64 = 0
        var problems = [String]()
        for (index, item) in approved.enumerated() {
            guard !ctx.isCancelled() else {
                failed += approved.count - index
                problems.append(tx("The operation was canceled.", "Se canceló la operación."))
                break
            }
            if case .commands = item.operation, codexIsRunning(ctx) {
                codexSkipped += 1
                continue
            }
            var actionContext = ctx
            if case .moveToTrash = item.operation {
                guard let checked = store.trashContext(item) else { skipped += 1; continue }
                actionContext = checked
            }
            guard let fresh = store.recheck(item), filter.includes(fresh, now: ctx.now),
                  fresh.row == item || fresh.projected == item else { skipped += 1; continue }
            switch fresh.row.operation {
            case let .moveToTrash(paths):
                let issues = CleanupFS.moveToTrash(paths, context: actionContext)
                if issues.isEmpty {
                    trashed += fresh.row.estimate?.bytes ?? 0
                } else {
                    failed += 1
                    problems += issues
                }
            case let .commands(commands):
                // Repeat after the database and transcript checks, immediately before launching the CLI.
                guard !codexIsRunning(ctx) else { codexSkipped += 1; continue }
                guard let command = commands.first, store.run(command) != nil else {
                    failed += 1
                    problems.append(tx("Codex could not delete the conversation.", "Codex no pudo borrar la conversación."))
                    continue
                }
                var complete = true
                for (path, bytes) in fresh.allocated {
                    var info = stat()
                    if lstat(path, &info) != 0, errno == ENOENT { freed += bytes }
                    else { complete = false }
                }
                if !complete {
                    failed += 1
                    problems.append(tx("Codex left some conversation files in place.", "Codex conservó algunos archivos de conversación."))
                }
            default: skipped += 1
            }
        }
        if codexSkipped > 0 { problems.append(Self.codexOpenNote) }
        if skipped > 0 {
            problems.append(tx("Conversations kept because they changed or are in use: ", "Conversaciones conservadas por cambios o uso: ") + String(skipped))
        }
        return .init(rowID: row.id, done: problems.isEmpty, problems: problems, freedBytes: freed, trashedBytes: trashed,
                     skippedItems: skipped + failed + codexSkipped, codexSkippedItems: codexSkipped)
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
    private let iso = ISO8601DateFormatter()
    private let fractional = ISO8601DateFormatter()
    private var codexTool: String?
    private var indexColumns = [String: Set<String>]()

    init(_ ctx: CleanupContext) {
        self.ctx = ctx
        home = WorktreeCleanupCore.realPath(ctx.home)
        let paths = CleanupDiscoveryPaths(home: ctx.home)
        func store(_ key: String, defaultFolder: String) -> String? {
            let raw = ctx.environment.variables[key] ?? ctx.home + "/" + defaultFolder
            guard let path = paths.expandingHome(raw), let root = paths.directory(path)?.path,
                  root != "/", root != WorktreeCleanupCore.realPath(ctx.home), ctx.sameVolumeAsHome(root) else { return nil }
            return root
        }
        claude = store("CLAUDE_CONFIG_DIR", defaultFolder: ".claude")
        codex = store("CODEX_HOME", defaultFolder: ".codex")
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    }

    private struct ClaudeState {
        var archived = Set<String>()
        var open = Set<String>()
        var activity: [String: Date] = [:]
        var unknownActivity = Set<String>()
    }

    private struct ThreadState: Decodable {
        let root_id: String
        let id: String
        let updated_at: Double
        let archived: Int
        let rollout_path: String
        let path_count: Int
    }

    private func quiet(_ info: stat) -> Bool {
        let modified = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
        return ctx.now.timeIntervalSince1970 - modified >= 900
    }

    func discover() -> [HistoryItem] {
        var result = [HistoryItem]()
        if let claude, let projects = names(claude + "/projects"), let state = claudeState() {
            for slug in projects where allowedName(slug) {
                if ctx.isCancelled() { return [] }
                let root = claude + "/projects/" + slug
                for name in names(root) ?? [] where name.hasSuffix(".jsonl") {
                    if ctx.isCancelled() { return [] }
                    if let item = claudeItem(root + "/" + name, state: state) { result.append(item) }
                }
            }
        }
        guard let files = rolloutFiles(), !files.isEmpty, let tool = verifiedCodex(), !ctx.isCancelled() else { return result }
        guard let codex, let lockNames = names(codex + "/thread-writer-locks") else { return result }
        let locks = Set(lockNames)
        let ids = files.keys.sorted()
        func add(_ ids: ArraySlice<String>, using threads: [String: [ThreadState]]) {
            for id in ids {
                guard !ctx.isCancelled() else { return }
                if let item = codexItem(id, threads: threads[id], files: files, tool: tool, locks: locks, deferCompressed: ctx.deferChecks) {
                    result.append(item)
                }
            }
        }
        if let threads = threadStates() {
            add(ids[...], using: threads)
        } else {
            // Very large databases can exceed the subprocess output bound. Keep
            // individual groups eligible by falling back to bounded root batches.
            for start in stride(from: 0, to: ids.count, by: 128) {
                guard !ctx.isCancelled() else { return [] }
                let batch = ids[start..<min(start + 128, ids.count)]
                if let threads = threadStates(Array(batch)) { add(batch, using: threads) }
            }
        }
        return result
    }

    /// Finish checking use before taking the final session and metadata snapshot.
    func trashContext(_ item: CleanupRow) -> CleanupContext? {
        var busy: [String] = []
        for path in item.paths {
            guard let paths = ctx.busyPaths(for: path) else { return nil }
            busy += paths
        }
        var checked = CleanupContext(home: ctx.home, environment: ctx.environment, tools: ctx.tools, runner: ctx.runner,
                                     runningApps: ctx.runningApps, ownBundleID: ctx.ownBundleID, busyPaths: { busy },
                                     projects: ctx.projects, now: ctx.now, isCancelled: ctx.isCancelled,
                                     sameVolumeAsHome: ctx.sameVolumeAsHome, claimed: ctx.claimed)
        checked.approvedEntries = item.identities
        return checked
    }

    func recheck(_ row: CleanupRow) -> HistoryItem? {
        guard let path = row.paths.first else { return nil }
        if let claude, path.hasPrefix(claude + "/projects/") {
            return claudeItem(path, state: claudeState())
        }
        guard let id = rolloutID(path), let tool = verifiedCodex(),
              let files = rolloutFiles(), let threads = threadStates([id]) else { return nil }
        return codexItem(id, threads: threads[id], files: files, tool: tool)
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
        if let text = value as? String { return fractional.date(from: text) ?? iso.date(from: text) }
        return nil
    }

    private func claudeItem(_ path: String, state currentState: @autoclosure () -> ClaudeState?) -> HistoryItem? {
        guard let claude else { return nil }
        let parts = path.dropFirst((claude + "/projects/").count).split(separator: "/")
        guard parts.count == 2, allowedName(String(parts[0])), path.hasSuffix(".jsonl") else { return nil }
        let id = String(parts[1].dropLast(6)).lowercased()
        guard UUID(uuidString: id) != nil, let info = eligibleFile(path),
              var activity = transcriptActivity(path), let state = currentState(), !state.open.contains(id),
              !state.unknownActivity.contains(id) else { return nil }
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
                guard lstat(name, &entry) == 0, CleanupFS.Identity(entry) == expected,
                      quiet(entry) else { return nil }
                bytes += Int64(entry.st_blocks) * 512
                if name.hasPrefix(sibling + "/subagents/"), entry.st_mode & S_IFMT == S_IFREG,
                   name.hasSuffix(".jsonl") || name.hasSuffix(".jsonl.zst") {
                    guard let latest = transcriptActivity(name), CleanupFS.Identity.read(name) == expected else { return nil }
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
                    bytes: bytes, identities: identities, operation: .moveToTrash(roots))
    }

    private func eligibleFile(_ path: String) -> stat? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              quiet(info), ctx.sameVolumeAsHome(path),
              !CacheSourceSupport.overlaps(path, any: ctx.claimed),
              let handle = readHandle(path) else { return nil }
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

    /// Verify the opening Codex session record and read the last message, skipping trailing bookkeeping.
    private func transcriptActivity(_ path: String, codexID: String? = nil) -> Date? {
        CleanupTiming.measure("conversation parsing") { readTranscriptActivity(path, codexID: codexID) }
    }

    private static let transcriptTailLimit = 8 * 1024 * 1024

    private func readTranscriptActivity(_ path: String, codexID: String?) -> Date? {
        guard let handle = readHandle(path) else { return nil }
        do {
            if path.hasSuffix(".zst") {
                #if SWIFT_PACKAGE
                let reader = ZstdReader(handle: handle)
                // Ordinary zstd streams must be decoded from the beginning. Keep only the
                // header and a bounded tail, and parse the final records once.
                var blocks: [Data] = []
                var retained = 0
                var clipped = false
                var needsHeader = codexID != nil
                while !reader.finished {
                    guard !ctx.isCancelled() else { return nil }
                    var tail = try reader.read(upTo: 128 * 1024)
                    if needsHeader {
                        guard let headerEnd = tail.firstIndex(of: 10), let codexID,
                              validCodexHeader(tail[..<headerEnd], id: codexID) else { return nil }
                        tail = Data(tail[tail.index(after: headerEnd)...])
                        needsHeader = false
                    }
                    if !tail.isEmpty { blocks.append(tail); retained += tail.count }
                    while let first = blocks.first, retained - first.count >= Self.transcriptTailLimit {
                        retained -= blocks.removeFirst().count
                        clipped = true
                    }
                }
                guard !needsHeader else { return nil }
                let tail = blocks.reduce(into: Data()) { $0.append($1) }
                return try timestamp(in: tail.suffix(Self.transcriptTailLimit),
                                     startIsBoundary: !clipped && retained <= Self.transcriptTailLimit, codex: codexID != nil)
                #else
                // The standalone cleanup smoke check does not link Cala's Zstd reader.
                return nil
                #endif
            }
            if let codexID {
                guard let prefix = try handle.read(upToCount: 128 * 1024), let headerEnd = prefix.firstIndex(of: 10),
                      validCodexHeader(prefix[..<headerEnd], id: codexID) else { return nil }
            }
            let end = try handle.seekToEnd()
            let limit = min(end, UInt64(Self.transcriptTailLimit))
            var length = min(limit, 16 * 1024)
            while length > 0 && !ctx.isCancelled() {
                try handle.seek(toOffset: end - length)
                guard let data = try handle.read(upToCount: Int(length)), data.count == length else { return nil }
                if let date = try timestamp(in: data, startIsBoundary: length == end, codex: codexID != nil) { return date }
                if length == limit { break }
                length = min(limit, length * 2)
            }
        } catch { return nil }
        return nil
    }

    private func validCodexHeader(_ data: Data, id: String) -> Bool {
        guard let record = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              record["type"] as? String == "session_meta",
              let payload = record["payload"] as? [String: Any],
              let internalID = (payload["id"] as? String)?.lowercased() else { return false }
        return internalID == id
    }

    private func timestamp(in data: Data, startIsBoundary: Bool, codex: Bool) throws -> Date? {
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
            guard let value = record["timestamp"] as? String, let date = fractional.date(from: value) ?? iso.date(from: value) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return date
        }
        return nil
    }

    func run(_ command: ToolCommand) -> String? {
        guard !ctx.isCancelled() else { return nil }
        var env = ctx.environment.processEnvironment(base: [:])
        env["HOME"] = home
        env["CODEX_HOME"] = codex
        let output = ctx.runner.run(command, environment: env, cwd: "/", isCancelled: ctx.isCancelled)
        return output.status == 0 && !output.launchFailed && !output.timedOut ? output.stdout : nil
    }

    private func verifiedCodex() -> String? {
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
    private func threadStates(_ ids: [String]? = nil) -> [String: [ThreadState]]? {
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
        let activity = columns.contains("updated_at_ms")
            ? "max(t.updated_at, coalesce(t.updated_at_ms / 1000.0, 0))"
            : "t.updated_at"
        let limit = ids.map { "AND id IN (" + $0.map { "'" + $0 + "'" }.joined(separator: ",") + ")" } ?? ""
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
                \(archive) AS archived, t.rollout_path,
                coalesce(paths.copies, 0) AS path_count
            FROM family LEFT JOIN threads t ON t.id=family.member LEFT JOIN normalized n ON n.id=t.id LEFT JOIN paths ON paths.path=n.path
            """
        guard let output = query(sql, json: true) else { return nil }
        if output.isEmpty { return [:] }
        let decoder = JSONDecoder()
        // A missing child/index field excludes its family, not unrelated results from this batch.
        guard let rows = (try? JSONSerialization.jsonObject(with: Data(output.utf8))) as? [[String: Any]] else { return nil }
        var threads: [String: [ThreadState]] = [:]
        var invalid = Set<String>()
        for row in rows {
            guard let root = row["root_id"] as? String else { return nil }
            guard let data = try? JSONSerialization.data(withJSONObject: row),
                  let entry = try? decoder.decode(ThreadState.self, from: data) else {
                invalid.insert(root)
                continue
            }
            threads[root, default: []].append(entry)
        }
        return threads.filter { !invalid.contains($0.key) }
    }

    private func codexItem(_ id: String, threads: [ThreadState]?, files: [String: [String]], tool: String,
                           locks cachedLocks: Set<String>? = nil, deferCompressed: Bool = false) -> HistoryItem? {
        guard let codex, let threads, let root = threads.first(where: { $0.id == id }) else { return nil }
        let activeIDs = [ctx.environment.variables["CODEX_THREAD_ID"], ProcessInfo.processInfo.environment["CODEX_THREAD_ID"]]
            .compactMap { $0?.lowercased() }
        var activity = Date.distantPast
        var lowerBound = Date.distantPast
        var compressed = false
        var identities: [String: CleanupFS.Identity] = [:]
        var allocated: [String: Int64] = [:]
        for thread in threads {
            let indexed = thread.rollout_path
            guard thread.root_id == id, thread.path_count == 1,
                  let matches = files[thread.id], matches.count == 1, let path = matches.first,
                  path == indexed || (indexed.hasSuffix(".jsonl") && path == indexed + ".zst"),
                  identities[path] == nil, !activeIDs.contains(thread.id),
                  thread.updated_at.isFinite, thread.updated_at > 0, let info = eligibleFile(path), info.st_nlink == 1 else { return nil }
            lowerBound = max(lowerBound, Date(timeIntervalSince1970: thread.updated_at))
            let zipped = path.hasSuffix(".zst")
            compressed = compressed || zipped
            // A zstd stream has no seekable tail. Discovery can bound the offer by the
            // index, never authorize deletion. recheck always reads every family member.
            if !zipped || !deferCompressed {
                guard let transcript = transcriptActivity(path, codexID: thread.id) else { return nil }
                activity = max(activity, transcript)
                if !zipped { lowerBound = max(lowerBound, transcript) }
            }
            activity = max(activity, lowerBound)
            guard CleanupFS.Identity.read(path) == CleanupFS.Identity(info) else { return nil }
            identities[path] = CleanupFS.Identity(info)
            allocated[path] = CleanupMeasure.exact([path], excluding: [], isCancelled: ctx.isCancelled)
        }
        guard ctx.now.timeIntervalSince(activity) >= 900,
              let locks = cachedLocks ?? names(codex + "/thread-writer-locks").map(Set.init),
              !threads.contains(where: { locks.contains($0.id + ".lock") }),
              !ctx.isCancelled(), identities.allSatisfy({ path, identity in
                  var info = stat()
                  return lstat(path, &info) == 0 && info.st_nlink == 1 && CleanupFS.Identity(info) == identity
              }) else { return nil }
        guard let path = files[id]?.first else { return nil }
        let roots = [path] + allocated.keys.filter { $0 != path }.sorted()
        let command = ToolCommand(executable: tool, arguments: ["delete", "--force", id], timeout: 30)
        var history = item(id, roots: roots, activity: activity,
                           archived: path.hasPrefix(codex + "/archived_sessions/") || root.archived == 1,
                           bytes: allocated.values.reduce(0, +), identities: identities, operation: .commands([command]))
        if compressed {
            var projected = history.row
            projected.lastUsed = lowerBound
            projected.estimate?.kind = .upTo
            if deferCompressed { history = HistoryItem(row: projected, activity: lowerBound, archived: history.archived) }
            else { history.projected = projected }
        }
        history.allocated = allocated
        return history
    }
}
