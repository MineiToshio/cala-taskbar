import Foundation

/// A durable, human-readable record of what "Free up space" deleted, kept and why.
///
/// One JSON object per line (JSON Lines, UTF-8, append-only) in `cleanup-history.jsonl`, readable only by the
/// owner (mode 0600). Unlike the debug log it holds real paths and conversation ids. Three record types, all with
/// `v` (schema version), `ts` (ISO 8601 with time zone) and `run` (the run's UUID):
///
/// - `run`: written when a cleanup starts. `app {version, build}`, `account`, `tab`, `conversationFilter`,
///   `rows [{id, title, source, filter}]`, `worktrees [{id, title}]`, `selection {items, estimatedBytes, incomplete}`.
/// - `item`: one per item processed. `id`, `title`, `source`, `kind`, `paths`, `estimatedBytes`, `freedBytes`,
///   `result` (deleted | partial | kept | failed | skipped), `reason`, `elapsedSeconds`, `phaseSeconds`, `closedProcesses`,
///   `closedApps` and, for conversation rows, `conversations [{id, source, paths, lastActivity, bytes, freedBytes,
///   result, reason, threadIds, codexDelete {id, exitCode}}]` (one entry per copy of a conversation, which its id and first path identify; `result` is `unknown` when
///   the source never said what happened to it).
/// - `end`: totals, elapsed time, free space before and after, and the apps Cala reopened.
///
/// Writing happens on a private serial queue and never throws into the deletion: if the file cannot be written the
/// failure is only counted. Records older than 90 days are dropped, and the file rotates to
/// `cleanup-history.1.jsonl` at 5 MB (one previous file is kept). Pruning runs once per cleanup run.
final class CleanupHistory: @unchecked Sendable {
    static let fileName = "cleanup-history.jsonl"
    static let previousFileName = "cleanup-history.1.jsonl"
    static let schemaVersion = 1
    static let defaultRetention: TimeInterval = 90 * 86_400
    static let defaultMaxBytes = 5 * 1024 * 1024

    let directory: URL
    var url: URL { directory.appendingPathComponent(Self.fileName) }
    var previousURL: URL { directory.appendingPathComponent(Self.previousFileName) }

    private let clock: () -> Date
    private let retention: TimeInterval
    private let maxBytes: Int
    private let queue: DispatchQueue
    private let stateLock = NSLock()
    private var failures = 0
    private var lastPruned: Date?
    // Only touched on `queue`.
    private let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds, .withColonSeparatorInTimeZone]
        formatter.timeZone = .current
        return formatter
    }()

    init(directory: URL, clock: @escaping () -> Date = Date.init,
         retention: TimeInterval = CleanupHistory.defaultRetention, maxBytes: Int = CleanupHistory.defaultMaxBytes,
         queue: DispatchQueue = DispatchQueue(label: "Cala.cleanup-history", qos: .utility)) {
        self.queue = queue
        self.directory = directory
        self.clock = clock
        self.retention = retention
        self.maxBytes = maxBytes
    }

    /// How many records could not be written. Logging failures are counted, never thrown.
    var failureCount: Int { stateLock.withLock { failures } }

    /// Waits for everything queued so far (tests, and nothing else).
    func flush() { queue.sync {} }

    @discardableResult
    func flush(timeout: DispatchTime) -> Bool {
        let drained = DispatchSemaphore(value: 0)
        queue.async { drained.signal() }
        return drained.wait(timeout: timeout) == .success
    }

    // MARK: Run lifecycle

    struct RowInfo {
        var id: String
        var title: String
        var source: String? = nil
        var filter: String? = nil
    }

    struct RunInfo {
        var appVersion: String
        var appBuild: String
        var account: String
        var tab: String
        var conversationFilter: String? = nil
        var rows: [RowInfo] = []
        var worktrees: [RowInfo] = []
        var selectedItems: Int = 0
        var estimatedBytes: Int64? = nil
        var estimateIncomplete = false
    }

    struct Conversation {
        var id: String
        /// "claude" or "codex".
        var source: String
        var paths: [String] = []
        var lastActivity: Date? = nil
        var bytes: Int64? = nil
        var freedBytes: Int64 = 0
        var result: String? = nil
        var reason: String? = nil
        var threadIDs: [String]? = nil
        var codexDeleteID: String? = nil
        /// Nil when Codex was not run or did not report one (timeout, launch failure).
        var codexExitCode: Int32? = nil
        var codexNote: String? = nil
    }

    struct ItemInfo {
        var id: String
        var title: String
        var source: String? = nil
        /// "worktree" or "offer".
        var kind = "offer"
        var paths: [String] = []
        var estimatedBytes: Int64? = nil
        /// The conversations of a conversation row, listed up front so each one ends with its own result.
        var conversations: [Conversation] = []
    }

    /// The deletion in progress, if any. Sources and helpers report details (closed processes, per-conversation
    /// results) here without needing the history passed down to them. Nil outside a cleanup run.
    private static let activeLock = NSLock()
    private static var activeStorage: Run?
    static var activeRun: Run? { activeLock.withLock { activeStorage } }

    /// Writes the `run` record and returns the handle that records items and the end.
    func beginRun(_ info: RunInfo) -> Run {
        let run = Run(history: self, start: clock())
        Self.activeLock.withLock { Self.activeStorage = run }
        enqueue { [self] in
            prune(now: run.start)
            write(record: [
                "type": "run", "run": run.id, "ts": run.start,
                "app": ["version": info.appVersion, "build": info.appBuild],
                "account": info.account, "tab": info.tab, "conversationFilter": info.conversationFilter,
                "rows": info.rows.map(Self.row), "worktrees": info.worktrees.map(Self.row),
                "selection": ["items": info.selectedItems, "estimatedBytes": info.estimatedBytes,
                              "incomplete": info.estimateIncomplete] as [String: Any?],
            ])
        }
        return run
    }

    private static func row(_ row: RowInfo) -> [String: Any?] {
        ["id": row.id, "title": row.title, "source": row.source, "filter": row.filter]
    }

    final class Run: @unchecked Sendable {
        let id = UUID().uuidString
        let start: Date
        private let history: CleanupHistory
        private let lock = NSLock()
        private struct Pending {
            var info: ItemInfo
            var started: Date
            var conversations: [Conversation]
            /// The same conversation can sit in two project folders, so one id can have several entries.
            var conversationIndices: [String: [Int]]
            var reported = Set<Int>()
            var processes: [Int32: String] = [:]
            var apps: [String] = []

            func index(of conversation: Conversation) -> Int? {
                guard let entries = conversationIndices[conversation.id] else { return nil }
                guard let path = conversation.paths.first else { return entries.first }
                if let exact = entries.first(where: { conversations[$0].paths.first == path }) { return exact }
                if let shared = entries.first(where: { !Set(conversations[$0].paths).isDisjoint(with: conversation.paths) }) { return shared }
                return entries.count == 1 && !reported.contains(entries[0]) ? entries[0] : nil
            }
        }
        private var pending: Pending?
        private var logged = Set<String>()
        private var counts: [String: Int] = [:]
        private var conversationCounts: [String: Int] = [:]
        private var freed: Int64 = 0
        private var backup: Int64 = 0
        /// Set once Docker deleted something. Its space stays inside its virtual disk, so it is never part of `freed`.
        private var dockerFreed: Int64?
        private var dockerUnknown = false
        private var reopened: [String] = []
        private var ended = false
        private var freeBefore: Int64?
        private var freeAfter: Int64?

        fileprivate init(history: CleanupHistory, start: Date) {
            self.history = history
            self.start = start
        }

        /// Free space on the data volume measured around the deletion, for the `end` record.
        func recordFreeSpace(before: Int64?, after: Int64?) {
            lock.withLock {
                if let before { freeBefore = before }
                if let after { freeAfter = after }
            }
        }

        func beginItem(_ info: ItemInfo) {
            lock.withLock {
                let conversations = CleanupHistory.unique(info.conversations)
                let indices = Dictionary(grouping: conversations.indices, by: { conversations[$0].id })
                pending = Pending(info: info, started: history.clock(), conversations: conversations, conversationIndices: indices)
            }
        }

        /// The item in progress will run later, or never started for real: write nothing about it now.
        func abandonItem() { lock.withLock { pending = nil } }

        /// The outcome of one conversation of the item in progress.
        func noteConversation(_ conversation: Conversation) {
            lock.withLock {
                guard pending != nil else { return }
                if let index = pending!.index(of: conversation) {
                    let previous = pending!.conversations[index]
                    var merged = conversation
                    if merged.paths.isEmpty { merged.paths = previous.paths }
                    if merged.lastActivity == nil { merged.lastActivity = previous.lastActivity }
                    if merged.bytes == nil { merged.bytes = previous.bytes }
                    pending!.conversations[index] = merged
                    pending!.reported.insert(index)
                } else {
                    let index = pending!.conversations.count
                    pending!.conversationIndices[conversation.id, default: []].append(index)
                    pending!.reported.insert(index)
                    pending!.conversations.append(conversation)
                }
            }
        }

        func noteClosedProcess(pid: Int32, name: String) {
            lock.withLock { pending?.processes[pid] = name }
        }

        func noteClosedApp(_ name: String) {
            lock.withLock {
                guard var current = pending, !current.apps.contains(name) else { return }
                current.apps.append(name)
                pending = current
            }
        }

        func noteReopenedApp(_ name: String) {
            lock.withLock { if !reopened.contains(name) { reopened.append(name) } }
        }

        /// Where the space an item gave back is.
        enum Space { case disk, docker, dockerUnknown }

        /// Writes the `item` record for the item in progress. `result`: deleted, partial, kept or failed.
        /// `freedBytes` in the record is net of `backupBytes`, so it is negative when the backup took more.
        func finishItem(result: String, freedBytes measured: Int64, reason: String?, phases: [String: TimeInterval]? = nil,
                        backupBytes: Int64 = 0, space: Space = .disk, nextStep: String? = nil) {
            let freedBytes = space == .disk ? max(0, measured) - backupBytes : 0
            let resolved: Pending? = lock.withLock {
                guard let current = pending else { return nil }
                pending = nil
                logged.insert(current.info.id)
                counts[result, default: 0] += 1
                freed = CleanupHistory.add(freed, freedBytes)
                backup = CleanupHistory.add(backup, backupBytes)
                if space != .disk { dockerFreed = CleanupHistory.add(dockerFreed ?? 0, max(0, measured)) }
                if space == .dockerUnknown { dockerUnknown = true }
                var resolved = current
                resolved.conversations = current.conversations.map { conversation in
                    var conversation = conversation
                    if conversation.result == nil {
                        conversation.result = result == "partial" ? "unknown" : result
                        conversation.reason = conversation.reason ?? reason
                    }
                    conversationCounts[conversation.result ?? result, default: 0] += 1
                    return conversation
                }
                return resolved
            }
            guard let current = resolved else { return }
            let now = history.clock()
            history.enqueue { [history] in
                history.writeItem([
                    "type": "item", "run": self.id, "ts": now,
                    "id": current.info.id, "title": current.info.title, "source": current.info.source,
                    "kind": current.info.kind, "paths": current.info.paths,
                    "estimatedBytes": current.info.estimatedBytes, "freedBytes": freedBytes,
                    "backupBytes": backupBytes > 0 ? backupBytes : nil,
                    "dockerFreedBytes": space == .docker ? max(0, measured) : nil,
                    "dockerFreedUnknown": space == .dockerUnknown ? true : nil,
                    "result": result, "reason": reason, "nextStep": nextStep,
                    "elapsedSeconds": max(0, now.timeIntervalSince(current.started)), "phaseSeconds": phases,
                    "closedProcesses": current.processes.isEmpty ? nil
                        : current.processes.sorted { $0.key < $1.key }.prefix(100).map { ["pid": Int($0.key), "name": $0.value] as [String: Any] },
                    "closedApps": current.apps.isEmpty ? nil : current.apps,
                ], conversations: current.conversations)
            }
        }

        /// An item that never started (canceled, or an earlier item stopped the run).
        func skipItem(_ info: ItemInfo, reason: String?) {
            var info = info
            info.conversations = CleanupHistory.unique(info.conversations)
            let shouldWrite: Bool = lock.withLock {
                guard !logged.contains(info.id), pending?.info.id != info.id else { return false }
                logged.insert(info.id)
                counts["skipped", default: 0] += 1
                conversationCounts["skipped", default: 0] += info.conversations.count
                return true
            }
            guard shouldWrite else { return }
            let now = history.clock()
            history.enqueue { [history] in
                history.writeItem([
                    "type": "item", "run": self.id, "ts": now,
                    "id": info.id, "title": info.title, "source": info.source, "kind": info.kind,
                    "paths": info.paths, "estimatedBytes": info.estimatedBytes, "freedBytes": 0,
                    "result": "skipped", "reason": reason,
                ], conversations: info.conversations.map {
                    var conversation = $0
                    conversation.result = "skipped"
                    conversation.reason = reason
                    return conversation
                })
            }
        }

        /// Writes the `end` record once and stops collecting details.
        func end(measuredFreedBytes: Int64?, canceled: Bool) {
            let summary: (counts: [String: Int], conversations: [String: Int], freed: Int64, backup: Int64,
                          docker: Int64?, dockerUnknown: Bool, reopened: [String], before: Int64?, after: Int64?)? = lock.withLock {
                guard !ended else { return nil }
                ended = true
                return (counts, conversationCounts, freed, backup, dockerFreed, dockerUnknown, reopened, freeBefore, freeAfter)
            }
            CleanupHistory.activeLock.withLock { if CleanupHistory.activeStorage === self { CleanupHistory.activeStorage = nil } }
            guard let summary else { return }
            let now = history.clock()
            history.enqueue { [history] in
                let total = summary.counts.values.reduce(0, +)
                history.write(record: [
                    "type": "end", "run": self.id, "ts": now,
                    "elapsedSeconds": max(0, now.timeIntervalSince(self.start)),
                    "items": total, "results": summary.counts,
                    "conversationResults": summary.conversations.isEmpty ? nil : summary.conversations,
                    "freedBytes": summary.freed, "backupBytes": summary.backup > 0 ? summary.backup : nil,
                    "dockerFreedBytes": summary.docker, "dockerFreedUnknown": summary.dockerUnknown ? true : nil,
                    "measuredFreedBytes": measuredFreedBytes,
                    "freeBytesBefore": summary.before, "freeBytesAfter": summary.after,
                    "appsReopened": summary.reopened.isEmpty ? nil : summary.reopened,
                    "canceled": canceled,
                ], sync: true)
            }
        }
    }

    /// One entry per copy: the same id under the same path is listed once.
    fileprivate static func unique(_ conversations: [Conversation]) -> [Conversation] {
        var seen = Set<String>()
        return conversations.filter { seen.insert($0.id + "\n" + ($0.paths.first ?? "")).inserted }
    }

    fileprivate static func add(_ a: Int64, _ b: Int64) -> Int64 {
        let (value, overflow) = a.addingReportingOverflow(b)
        return overflow ? Int64.max : value
    }

    // MARK: Writing (private queue)

    private func enqueue(_ work: @escaping () -> Void) { queue.async(execute: work) }

    private func conversationRecord(_ conversation: Conversation) -> [String: Any?] {
        var codex: [String: Any?]?
        if let id = conversation.codexDeleteID {
            codex = ["id": id, "exitCode": conversation.codexExitCode.map { Int($0) }, "note": conversation.codexNote]
        }
        let limited = Self.bounded(conversation.paths, entries: Self.maxListEntries, bytes: 32 * 1024)
        let paths = limited.kept
        let threads = conversation.threadIDs.map { Array($0.prefix(Self.maxListEntries)) }
        return ["id": conversation.id, "source": conversation.source, "paths": paths,
                "pathsOmitted": limited.omitted > 0 ? limited.omitted : nil,
                "lastActivity": conversation.lastActivity, "bytes": conversation.bytes,
                "freedBytes": conversation.freedBytes, "result": conversation.result,
                "reason": conversation.reason.map(Self.bounded),
                "threadIds": threads, "codexDelete": codex]
    }

    /// The part of a conversation record that survives when the whole record is too big for one line.
    private func minimalConversationRecord(_ conversation: Conversation) -> [String: Any?] {
        ["id": String(conversation.id.prefix(256)), "source": conversation.source,
         "lastActivity": conversation.lastActivity, "bytes": conversation.bytes, "freedBytes": conversation.freedBytes,
         "result": conversation.result, "reason": conversation.reason.map(Self.bounded),
         "pathsOmitted": conversation.paths.isEmpty ? nil : conversation.paths.count, "truncated": true]
    }

    /// Turns a record into one JSON line. Dates become ISO 8601 text, nils are dropped.
    private func line(_ record: [String: Any?]) -> Data? {
        func clean(_ value: Any?) -> Any? {
            guard let value else { return nil }
            // `Int64?` stored in an `Any?` is a non-nil box around nil: look inside.
            let mirror = Mirror(reflecting: value)
            if mirror.displayStyle == .optional {
                guard let child = mirror.children.first else { return nil }
                return clean(child.value)
            }
            switch value {
            case let date as Date: return formatter.string(from: date)
            case let dictionary as [String: Any?]: return dictionary.compactMapValues(clean)
            case let array as [Any]: return array.compactMap(clean)
            default: return value
            }
        }
        var object = [String: Any]()
        for (key, value) in record { if let cleaned = clean(value) { object[key] = cleaned } }
        object["v"] = Self.schemaVersion
        guard JSONSerialization.isValidJSONObject(object),
              var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return nil }
        data.append(0x0A)
        return data
    }

    static let maxLineBytes = 256 * 1024
    static let maxListEntries = 50
    private static let maxTextBytes = 4096

    /// Keeps entries while the list stays within `entries` items and `bytes` of text; the rest is only counted.
    private static func bounded(_ paths: [String], entries: Int, bytes: Int) -> (kept: [String], omitted: Int) {
        var kept: [String] = []
        var size = 0
        for path in paths {
            size += path.utf8.count + 3
            if kept.count >= entries || size > bytes { break }
            kept.append(path)
        }
        return (kept, paths.count - kept.count)
    }

    private static func bounded(_ text: String) -> String {
        text.utf8.count <= maxTextBytes ? text : String(text.prefix(maxTextBytes)) + "…"
    }

    /// Writes an item record. A conversation row with many conversations is split into several lines (`chunk`
    /// of `chunks`, each repeating the item fields) so that no line passes `maxLineBytes` and nothing is dropped.
    private func writeItem(_ base: [String: Any?], conversations: [Conversation]) {
        var base = base
        if let paths = base["paths"] as? [String] {
            let limited = Self.bounded(paths, entries: Self.maxListEntries * 10, bytes: 64 * 1024)
            if limited.omitted > 0 {
                base["paths"] = limited.kept
                base["pathsOmitted"] = limited.omitted
            }
        }
        base["reason"] = (base["reason"] as? String).map(Self.bounded)
        guard !conversations.isEmpty else { return write(record: base) }
        let overhead = (line(base)?.count ?? 1024) + 64
        var chunks: [[[String: Any?]]] = [[]]
        var size = overhead
        for conversation in conversations {
            var record = conversationRecord(conversation)
            var cost = (line(["c": record])?.count ?? Self.maxLineBytes) + 1
            if overhead + cost > Self.maxLineBytes {
                // Oversized even on its own: keep what identifies the conversation and what happened to it.
                record = minimalConversationRecord(conversation)
                cost = (line(["c": record])?.count ?? 2048) + 1
            }
            if size + cost > Self.maxLineBytes, !chunks[chunks.count - 1].isEmpty {
                chunks.append([])
                size = overhead
            }
            chunks[chunks.count - 1].append(record)
            size += cost
        }
        for (index, chunk) in chunks.enumerated() {
            var record = base
            record["conversations"] = chunk
            if chunks.count > 1 { record["chunk"] = index + 1; record["chunks"] = chunks.count }
            write(record: record)
        }
    }

    private func write(record: [String: Any?], sync: Bool = false) {
        guard var data = line(record) else { return noteFailure() }
        if data.count > Self.maxLineBytes {
            // Nothing legitimate gets here; keep the line small rather than refuse to log the outcome.
            let minimal: [String: Any?] = ["type": record["type"] ?? nil, "run": record["run"] ?? nil, "ts": record["ts"] ?? nil,
                                           "id": record["id"] ?? nil, "result": record["result"] ?? nil, "truncated": true]
            guard let small = line(minimal) else { return noteFailure() }
            data = small
        }
        if !append(data, sync: sync) { noteFailure() }
    }

    private func noteFailure() { stateLock.withLock { failures += 1 } }

    // MARK: Safe file access
    // The history lives where the owner (and nobody else) can write, so every step refuses to follow links,
    // to touch anything that is not a regular file of this user, and never blocks on a FIFO.

    private func isOwnedRegular(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_uid == getuid()
    }

    /// The folder must be a real directory of this user closed to everyone else (it is created that way).
    private func prepareDirectory() -> Bool {
        var info = stat()
        if lstat(directory.path, &info) != 0 {
            guard errno == ENOENT else { return false }
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            } catch { return false }
            guard lstat(directory.path, &info) == 0 else { return false }
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { return false }
        if info.st_mode & 0o077 != 0, chmod(directory.path, 0o700) != 0 { return false }
        return true
    }

    private struct Opened {
        let descriptor: Int32
        let size: Int
    }

    /// Opens the history file for appending. Nil when it is a link, a FIFO, someone else's, or unwritable.
    private func openActive() -> Opened? {
        let descriptor = open(url.path, O_RDWR | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return nil }
        var info = stat()
        guard fstat(descriptor, &info) == 0, isOwnedRegular(info),
              info.st_mode & 0o777 == 0o600 || fchmod(descriptor, 0o600) == 0 else {
            close(descriptor)
            return nil
        }
        return Opened(descriptor: descriptor, size: Int(info.st_size))
    }

    /// False when the record could not be written (including "rotation was needed but failed").
    private func append(_ record: Data, sync: Bool) -> Bool {
        guard prepareDirectory(), var file = openActive() else { return false }
        defer { close(file.descriptor) }
        var data = record
        if file.size > 0 {
            if file.size + data.count > maxBytes {
                close(file.descriptor)
                guard rotate(), let reopened = openActive() else {
                    // Reopen failed: keep `defer` from closing a stale descriptor.
                    file = Opened(descriptor: -1, size: 0)
                    return false
                }
                file = reopened
            } else {
                // A crash can leave a half line: start a fresh one so the next record stays parseable.
                var last: UInt8 = 0x0A
                if pread(file.descriptor, &last, 1, off_t(file.size - 1)) == 1, last != 0x0A { data.insert(0x0A, at: 0) }
            }
        }
        guard writeAll(file.descriptor, data) else { return false }
        if sync { fsync(file.descriptor) }
        return true
    }

    private func writeAll(_ descriptor: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(descriptor, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += written
            }
            return true
        }
    }

    /// Moves the active file over the previous one. Only a regular file (or nothing) may be at the previous name;
    /// a directory or link there stops the rotation, and the caller then does not write.
    private func rotate() -> Bool {
        var info = stat()
        if lstat(previousURL.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFREG else { return false }
        } else if errno != ENOENT { return false }
        guard lstat(url.path, &info) == 0, isOwnedRegular(info) else { return false }
        return rename(url.path, previousURL.path) == 0
    }

    private enum Contents { case absent, unsafe, tooLarge, data(Data) }

    private func readRegular(_ file: URL) -> Contents {
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if descriptor < 0 { return errno == ENOENT ? .absent : .unsafe }
        defer { close(descriptor) }
        var info = stat()
        // A file far past the cap is not ours to parse: leave it to the rotation.
        guard fstat(descriptor, &info) == 0, isOwnedRegular(info) else { return .unsafe }
        guard info.st_size <= off_t(maxBytes * 2) else { return .tooLarge }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = read(descriptor, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                return .unsafe
            }
            if count == 0 { break }
            data.append(buffer, count: count)
        }
        return .data(data)
    }

    /// Prunes when the cleanup window opens, at most once a day (a run always prunes at its start).
    func pruneIfDue() {
        let now = clock()
        let due = stateLock.withLock { () -> Bool in
            guard lastPruned.map({ now.timeIntervalSince($0) >= 86_400 || now < $0 }) ?? true else { return false }
            lastPruned = now
            return true
        }
        if due { enqueue { [self] in prune(now: now) } }
    }

    /// Drops records older than the retention window and rotates an oversized file.
    private func prune(now: Date) {
        stateLock.withLock { lastPruned = now }
        guard prepareDirectory() else { return noteFailure() }
        let cutoff = now.addingTimeInterval(-retention)
        // The previous generation is never larger than the cap; one that is (or is too big to read) is ours and goes.
        var info = stat()
        if lstat(previousURL.path, &info) == 0, isOwnedRegular(info), info.st_size > off_t(maxBytes),
           unlink(previousURL.path) != 0 { noteFailure() }
        for file in [previousURL, url] { dropOldRecords(in: file, before: cutoff) }
        if lstat(url.path, &info) == 0, isOwnedRegular(info), info.st_size > off_t(maxBytes), !rotate() { noteFailure() }
    }

    private func dropOldRecords(in file: URL, before cutoff: Date) {
        let data: Data
        switch readRegular(file) {
        case .absent: return
        case .unsafe: return noteFailure()
        case .tooLarge:
            // Not parsed. The active file is rotated by the caller; a previous one this big is removed (a regular
            // file of ours, confirmed through the descriptor; `unlink` never touches a directory's contents).
            if file == previousURL, unlink(file.path) != 0, errno != ENOENT { noteFailure() }
            return
        case let .data(contents): data = contents
        }
        var kept = Data()
        var dropped = false
        for line in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
            guard let object = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  let text = object["ts"] as? String, let date = formatter.date(from: text), date >= cutoff else {
                dropped = true
                continue
            }
            kept.append(contentsOf: line)
            kept.append(0x0A)
        }
        guard dropped else { return }
        if kept.isEmpty {
            if unlink(file.path) != 0, errno != ENOENT { noteFailure() }
            return
        }
        // Exclusive, private temporary file in the same folder, then an atomic rename over the original.
        let temporary = directory.appendingPathComponent(".\(file.lastPathComponent).\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return noteFailure() }
        let written = writeAll(descriptor, kept)
        if written { fsync(descriptor) }
        close(descriptor)
        guard written, rename(temporary.path, file.path) == 0 else {
            unlink(temporary.path)
            return noteFailure()
        }
    }
}
