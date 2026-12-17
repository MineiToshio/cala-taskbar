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
///   `result` (deleted | partial | kept | failed | skipped), `reason`, `elapsedSeconds`, `closedProcesses`,
///   `closedApps` and, for conversation rows, `conversations [{id, source, paths, lastActivity, bytes, freedBytes,
///   result, reason, threadIds, codexDelete {id, exitCode}}]` (one entry per conversation).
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
    private let queue = DispatchQueue(label: "Cala.cleanup-history", qos: .utility)
    private let stateLock = NSLock()
    private var failures = 0
    // Only touched on `queue`.
    private let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds, .withColonSeparatorInTimeZone]
        formatter.timeZone = .current
        return formatter
    }()

    init(directory: URL, clock: @escaping () -> Date = Date.init,
         retention: TimeInterval = CleanupHistory.defaultRetention, maxBytes: Int = CleanupHistory.defaultMaxBytes) {
        self.directory = directory
        self.clock = clock
        self.retention = retention
        self.maxBytes = maxBytes
    }

    /// How many records could not be written. Logging failures are counted, never thrown.
    var failureCount: Int { stateLock.withLock { failures } }

    /// Waits for everything queued so far (tests, and nothing else).
    func flush() { queue.sync {} }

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
            var processes: [Int32: String] = [:]
            var apps: [String] = []
        }
        private var pending: Pending?
        private var logged = Set<String>()
        private var counts: [String: Int] = [:]
        private var conversationCounts: [String: Int] = [:]
        private var freed: Int64 = 0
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
                pending = Pending(info: info, started: history.clock(), conversations: info.conversations)
            }
        }

        /// The outcome of one conversation of the item in progress.
        func noteConversation(_ conversation: Conversation) {
            lock.withLock {
                guard var current = pending else { return }
                if let index = current.conversations.firstIndex(where: { $0.id == conversation.id }) {
                    var merged = conversation
                    if merged.paths.isEmpty { merged.paths = current.conversations[index].paths }
                    if merged.lastActivity == nil { merged.lastActivity = current.conversations[index].lastActivity }
                    if merged.bytes == nil { merged.bytes = current.conversations[index].bytes }
                    current.conversations[index] = merged
                } else {
                    current.conversations.append(conversation)
                }
                pending = current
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

        /// Writes the `item` record for the item in progress. `result`: deleted, partial, kept or failed.
        func finishItem(result: String, freedBytes: Int64, reason: String?) {
            let resolved: Pending? = lock.withLock {
                guard let current = pending else { return nil }
                pending = nil
                logged.insert(current.info.id)
                counts[result, default: 0] += 1
                freed = CleanupHistory.add(freed, max(0, freedBytes))
                var resolved = current
                resolved.conversations = current.conversations.map { conversation in
                    var conversation = conversation
                    if conversation.result == nil {
                        conversation.result = result == "deleted" ? "deleted" : result == "partial" ? "kept" : result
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
                history.write(record: [
                    "type": "item", "run": self.id, "ts": now,
                    "id": current.info.id, "title": current.info.title, "source": current.info.source,
                    "kind": current.info.kind, "paths": current.info.paths,
                    "estimatedBytes": current.info.estimatedBytes, "freedBytes": max(0, freedBytes),
                    "result": result, "reason": reason,
                    "elapsedSeconds": max(0, now.timeIntervalSince(current.started)),
                    "closedProcesses": current.processes.isEmpty ? nil
                        : current.processes.sorted { $0.key < $1.key }.map { ["pid": Int($0.key), "name": $0.value] as [String: Any] },
                    "closedApps": current.apps.isEmpty ? nil : current.apps,
                    "conversations": current.conversations.isEmpty ? nil
                        : current.conversations.map { history.conversationRecord($0) },
                ])
            }
        }

        /// An item that never started (canceled, or an earlier item stopped the run).
        func skipItem(_ info: ItemInfo, reason: String?) {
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
                history.write(record: [
                    "type": "item", "run": self.id, "ts": now,
                    "id": info.id, "title": info.title, "source": info.source, "kind": info.kind,
                    "paths": info.paths, "estimatedBytes": info.estimatedBytes, "freedBytes": 0,
                    "result": "skipped", "reason": reason,
                    "conversations": info.conversations.isEmpty ? nil : info.conversations.map {
                        var conversation = $0
                        conversation.result = "skipped"
                        conversation.reason = reason
                        return history.conversationRecord(conversation)
                    },
                ])
            }
        }

        /// Writes the `end` record once and stops collecting details.
        func end(measuredFreedBytes: Int64?, canceled: Bool) {
            let summary: (counts: [String: Int], conversations: [String: Int], freed: Int64, reopened: [String],
                          before: Int64?, after: Int64?)? = lock.withLock {
                guard !ended else { return nil }
                ended = true
                return (counts, conversationCounts, freed, reopened, freeBefore, freeAfter)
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
                    "freedBytes": summary.freed, "measuredFreedBytes": measuredFreedBytes,
                    "freeBytesBefore": summary.before, "freeBytesAfter": summary.after,
                    "appsReopened": summary.reopened.isEmpty ? nil : summary.reopened,
                    "canceled": canceled,
                ], sync: true)
            }
        }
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
        return ["id": conversation.id, "source": conversation.source, "paths": conversation.paths,
                "lastActivity": conversation.lastActivity, "bytes": conversation.bytes,
                "freedBytes": conversation.freedBytes, "result": conversation.result, "reason": conversation.reason,
                "threadIds": conversation.threadIDs, "codexDelete": codex]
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

    private func write(record: [String: Any?], sync: Bool = false) {
        guard let data = line(record) else { return noteFailure() }
        do {
            try append(data, sync: sync)
        } catch {
            noteFailure()
        }
    }

    private func noteFailure() { stateLock.withLock { failures += 1 } }

    private func append(_ data: Data, sync: Bool) throws {
        let manager = FileManager.default
        if !manager.fileExists(atPath: directory.path) {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        }
        let size = (try? manager.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
        if size > 0, size + data.count > maxBytes { rotate() }
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        var info = stat()
        if fstat(descriptor, &info) == 0, info.st_mode & 0o077 != 0 { fchmod(descriptor, 0o600) }
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(descriptor, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                offset += written
            }
        }
        if sync { fsync(descriptor) }
    }

    /// The previous file is replaced: at most one earlier generation is kept.
    private func rotate() {
        let manager = FileManager.default
        try? manager.removeItem(at: previousURL)
        do { try manager.moveItem(at: url, to: previousURL) } catch { noteFailure() }
    }

    /// Drops records older than the retention window and rotates an oversized file. Once per run.
    private func prune(now: Date) {
        let cutoff = now.addingTimeInterval(-retention)
        for file in [previousURL, url] { dropOldRecords(in: file, before: cutoff) }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
        if size > maxBytes { rotate() }
    }

    private func dropOldRecords(in file: URL, before cutoff: Date) {
        let manager = FileManager.default
        guard manager.fileExists(atPath: file.path) else { return }
        guard let data = try? Data(contentsOf: file) else { return noteFailure() }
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
            try? manager.removeItem(at: file)
            return
        }
        let temporary = file.deletingLastPathComponent().appendingPathComponent(".\(file.lastPathComponent).tmp")
        do {
            try? manager.removeItem(at: temporary)
            guard manager.createFile(atPath: temporary.path, contents: kept, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            _ = try manager.replaceItemAt(file, withItemAt: temporary)
        } catch {
            try? manager.removeItem(at: temporary)
            noteFailure()
        }
    }
}
