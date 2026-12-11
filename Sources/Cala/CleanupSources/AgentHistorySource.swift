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

    fileprivate var rowID: String { "agentHistory:" + rawValue }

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
}

struct AgentHistorySource: CleanupSource {
    let id: CleanupSourceID = .agentHistory

    func discover(_ ctx: CleanupContext) -> [CleanupRow] {
        let store = HistoryStore(ctx)
        let items = store.discover()
        guard !ctx.isCancelled() else { return [] }
        return AgentConversationFilter.allCases.map { filter in
            let selected = items.filter { filter.includes($0, now: ctx.now) }.map(\.row)
            let paths = selected.flatMap(\.paths)
            let commands = selected.flatMap { item -> [ToolCommand] in
                if case let .commands(commands) = item.operation { return commands }
                return []
            }
            let bytes = selected.reduce(Int64(0)) { $0 + ($1.estimate?.bytes ?? 0) }
            // Each filter is an alternative view of the same inventory. Supply its exact
            // allocated size directly so the engine does not reserve overlapping measureRoots.
            return CleanupRow(id: filter.rowID, source: id, title: filter.title,
                              detail: tx("Open conversations and agent memory are kept.",
                                         "Las abiertas y la memoria de los agentes no se tocan."),
                              paths: paths, safety: selected.isEmpty ? .showOnly : .review,
                              recognized: true, autoMarkable: false, conversationFilter: filter,
                              estimate: .init(bytes: bytes, kind: .exact),
                              operation: selected.isEmpty ? .none : commands.isEmpty ? .moveToTrash(paths) : .commands(commands),
                              conversationItems: selected)
        }
    }

    func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? {
        ctx.isCancelled() ? nil : row.estimate
    }

    func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult {
        guard let filter = row.conversationFilter, let approved = row.conversationItems,
              !approved.isEmpty else { return .init(rowID: row.id, done: false) }
        let store = HistoryStore(ctx)
        var skipped = 0
        var failed = 0
        var freed: Int64 = 0
        var trashed: Int64 = 0
        var problems = [String]()
        for (index, item) in approved.enumerated() {
            guard !ctx.isCancelled() else {
                failed += approved.count - index
                problems.append(tx("The operation was canceled.", "Se canceló la operación."))
                break
            }
            var actionContext = ctx
            if case .moveToTrash = item.operation {
                guard let checked = store.trashContext(item) else { skipped += 1; continue }
                actionContext = checked
            }
            guard let fresh = store.recheck(item), filter.includes(fresh, now: ctx.now),
                  fresh.row == item else { skipped += 1; continue }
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
                guard let command = commands.first, store.run(command) != nil else {
                    failed += 1
                    problems.append(tx("Codex could not delete the conversation.", "Codex no pudo borrar la conversación."))
                    continue
                }
                if let path = fresh.row.paths.first {
                    var info = stat()
                    if lstat(path, &info) != 0, errno == ENOENT { freed += fresh.row.estimate?.bytes ?? 0 }
                }
            default: skipped += 1
            }
        }
        if skipped > 0 {
            problems.append(tx("Conversations kept because they changed or are in use: ", "Conversaciones conservadas por cambios o uso: ") + String(skipped))
        }
        return .init(rowID: row.id, done: problems.isEmpty, problems: problems, freedBytes: freed, trashedBytes: trashed,
                     skippedItems: skipped + failed)
    }
}

/// A per-pass reader. Only successful desktop metadata decodes are reused, and only
/// while the file identity is unchanged. Live PIDs and directory contents are refreshed.
private final class HistoryStore {
    let ctx: CleanupContext
    let home: String
    let claude: String?
    let codex: String?
    private var desktopCache = [String: (CleanupFS.Identity, String?, Bool)]()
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
    }

    private struct ThreadState: Decodable {
        let id: String
        let updated_at: Double
        let archived: Int
        let rollout_path: String?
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
        guard let codex else { return result }
        var files = [String: [String]]()
        for directory in ["sessions", "archived_sessions"] {
            let complete = walk(codex + "/" + directory, skipLinks: true) { path in
                if let id = self.rolloutID(path) { files[id, default: []].append(path) }
                return true
            }
            if !complete { return result }
        }
        guard !files.isEmpty, let tool = verifiedCodex(), !ctx.isCancelled() else { return result }
        let ids = files.keys.sorted()
        let running = codexRunning()
        for start in stride(from: 0, to: ids.count, by: 128) {
            guard !ctx.isCancelled() else { return [] }
            let batch = Array(ids[start..<min(start + 128, ids.count)])
            guard let threads = threadStates(batch) else { continue }
            for id in batch {
                guard let matches = files[id], matches.count == 1,
                      let item = codexItem(matches[0], id: id, thread: threads[id], tool: tool, running: running) else { continue }
                result.append(item)
            }
        }
        return result
    }

    /// The system-wide busy check can be slow. Finish it before taking the final
    /// session/metadata snapshot, then pass exactly those paths into the Trash primitive.
    func trashContext(_ item: CleanupRow) -> CleanupContext? {
        guard let busy = ctx.busyPaths() else { return nil }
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
              let threads = threadStates([id]) else { return nil }
        return codexItem(path, id: id, thread: threads[id], tool: tool, running: codexRunning())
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
                if !skipLinks { return false }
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
                desktopCache[path] = (identity, id, record["isArchived"] as? Bool == true)
            }
            if let (_, sessionID, archived) = desktopCache[path], let id = sessionID {
                if archived { state.archived.insert(id) } else { state.open.insert(id) }
            }
            return true
        }
        return complete ? state : nil
    }

    private func claudeItem(_ path: String, state currentState: @autoclosure () -> ClaudeState?) -> HistoryItem? {
        guard let claude else { return nil }
        let parts = path.dropFirst((claude + "/projects/").count).split(separator: "/")
        guard parts.count == 2, allowedName(String(parts[0])), path.hasSuffix(".jsonl") else { return nil }
        let id = String(parts[1].dropLast(6)).lowercased()
        guard UUID(uuidString: id) != nil, let info = eligibleFile(path),
              let age = lastTimestamp(path, messagesOnly: true), ctx.now.timeIntervalSince(age) >= 900 else { return nil }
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
            }
            roots.append(sibling)
            identities.merge(entries) { old, _ in old }
        } else if errno != ENOENT { return nil }
        guard !roots.contains(where: { CacheSourceSupport.overlaps($0, any: ctx.claimed) }),
              let state = currentState(), !state.open.contains(id) else { return nil }
        return item(id, roots: roots, activity: age, archived: state.archived.contains(id),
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

    /// Read a tail window, growing it only for a large last record or trailing bookkeeping.
    private func lastTimestamp(_ path: String, messagesOnly: Bool = false) -> Date? {
        guard let handle = readHandle(path) else { return nil }
        do {
            if path.hasSuffix(".zst") {
                #if SWIFT_PACKAGE
                let reader = ZstdReader(handle: handle)
                var partial = Data(), lastLine = Data()
                while !reader.finished {
                    guard !ctx.isCancelled() else { return nil }
                    let chunk = try reader.read(upTo: 128 * 1024)
                    var start = chunk.startIndex
                    while let end = chunk[start...].firstIndex(of: 10) {
                        partial.append(chunk[start..<end])
                        if !partial.isEmpty { lastLine = partial }
                        partial = Data()
                        start = chunk.index(after: end)
                    }
                    partial.append(chunk[start...])
                }
                return try timestamp(in: partial.isEmpty ? lastLine : partial, startIsBoundary: true)
                #else
                // The standalone cleanup smoke check does not link Cala's Zstd reader.
                return nil
                #endif
            }
            let end = try handle.seekToEnd()
            var length = min(end, 16 * 1024)
            while length > 0 && !ctx.isCancelled() {
                try handle.seek(toOffset: end - length)
                guard let data = try handle.read(upToCount: Int(length)), data.count == length else { return nil }
                if let date = try timestamp(in: data, startIsBoundary: length == end, messagesOnly: messagesOnly) { return date }
                if length == end { break }
                length = min(end, length * 2)
            }
        } catch { return nil }
        return nil
    }

    private func timestamp(in data: Data, startIsBoundary: Bool, messagesOnly: Bool = false) throws -> Date? {
        var lines = data.split(separator: 10, omittingEmptySubsequences: false)[...]
        if !startIsBoundary { lines = lines.dropFirst() }
        for line in lines.reversed() where !line.isEmpty {
            guard let record = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            if messagesOnly, let type = record["type"] as? String,
               !["user", "assistant", "system"].contains(type), record["message"] == nil { continue }
            if let stamp = record["timestamp"] {
                guard let value = stamp as? String, let date = fractional.date(from: value) ?? iso.date(from: value) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                return date
            }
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

    /// The CLI captures bounded output. Query small batches by validated UUID, with the
    /// live WAL visible. No migration, checkpoint or write SQL is issued by Cala.
    private func threadStates(_ ids: [String]) -> [String: ThreadState]? {
        guard let codex, let files = names(codex) else { return nil }
        let stores = files.filter { $0.range(of: #"^state_[0-9]+\.sqlite$"#, options: .regularExpression) != nil }
        guard let latest = stores.max(by: { $0.compare($1, options: .numeric) == .orderedAscending }) else { return [:] }
        let db = codex + "/" + latest
        for path in [db, db + "-wal", db + "-shm", db + "-journal"] {
            var info = stat()
            if lstat(path, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else { return nil }
            } else if errno != ENOENT { return nil }
        }
        // An immutable connection to a checkpointed store cannot create WAL sidecars.
        // When a WAL exists, use its live snapshot only with the existing shared-memory file.
        let wal = files.contains(latest + "-wal")
        guard !wal || files.contains(latest + "-shm") else { return [:] }
        let database = wal ? db : URL(fileURLWithPath: db).absoluteString + "?immutable=1"
        func query(_ sql: String, json: Bool = false) -> String? {
            let options = ["-init", "/dev/null", "-readonly"] + (json ? ["-json"] : [])
            return run(.init(executable: "/usr/bin/sqlite3", arguments: options + [database, sql], timeout: 5))
        }
        if indexColumns[db] == nil {
            guard let columns = query("SELECT name FROM pragma_table_info('threads')") else { return [:] }
            indexColumns[db] = Set(columns.split(separator: "\n").map(String.init))
        }
        guard let columns = indexColumns[db], columns.isSuperset(of: ["id", "updated_at"]) else { return [:] }
        let archive = columns.contains("archived") ? "archived" : "0 AS archived"
        let path = columns.contains("rollout_path") ? "rollout_path" : "NULL AS rollout_path"
        let list = ids.map { "'" + $0 + "'" }.joined(separator: ",")
        let sql = "SELECT id,updated_at," + archive + "," + path + " FROM threads WHERE id IN (" + list + ")"
        guard let output = query(sql, json: true), !output.isEmpty,
              let records = try? JSONDecoder().decode([ThreadState].self, from: Data(output.utf8)) else { return [:] }
        var threads = [String: ThreadState]()
        for record in records { threads[record.id.lowercased()] = record }
        return threads
    }

    private func codexItem(_ path: String, id: String, thread: ThreadState?, tool: String, running: Bool) -> HistoryItem? {
        guard let codex, ctx.environment.variables["CODEX_THREAD_ID"]?.lowercased() != id,
              ProcessInfo.processInfo.environment["CODEX_THREAD_ID"]?.lowercased() != id,
              let info = eligibleFile(path) else { return nil }
        if let indexed = thread?.rollout_path, indexed != path { return nil }
        let activity = thread.flatMap { $0.updated_at > 0 ? Date(timeIntervalSince1970: $0.updated_at) : nil } ?? lastTimestamp(path)
        guard let activity, ctx.now.timeIntervalSince(activity) >= 900,
              !running || ctx.now.timeIntervalSince(activity) > 86400,
              let locks = names(codex + "/thread-writer-locks"), !locks.contains(id + ".lock"),
              CleanupFS.Identity.read(path) == CleanupFS.Identity(info) else { return nil }
        let command = ToolCommand(executable: tool, arguments: ["delete", "--force", id], timeout: 30)
        return item(id, roots: [path], activity: activity,
                    archived: path.hasPrefix(codex + "/archived_sessions/") || thread?.archived == 1,
                    bytes: Int64(info.st_blocks) * 512, identities: [path: .init(info)], operation: .commands([command]))
    }

    private func codexRunning() -> Bool {
        if ctx.refreshRunningApps().contains(where: { $0.ownsCache(named: "Codex") || $0.ownsCache(named: "com.openai.codex") }) { return true }
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { return true }
        var pids = [pid_t](repeating: 0, count: Int(estimate) + 64)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard count > 0, count < pids.count else { return true }
        var buffer = [CChar](repeating: 0, count: 256)
        return pids.prefix(Int(count)).contains { pid in
            proc_name(pid, &buffer, UInt32(buffer.count)) > 0 && String(cString: buffer).lowercased() == "codex"
        }
    }
}
