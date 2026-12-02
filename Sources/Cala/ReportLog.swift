import Foundation

/// The report log has its own versioned format. The local debug log can contain free text.
enum ReportLog {
    enum Method: String, Codable { case get = "GET", post = "POST", patch = "PATCH", delete = "DELETE" }
    enum Route: String, Codable {
        case lists = "/tasks/v1/users/@me/lists"
        case tasks = "/tasks/v1/lists/{list}/tasks"
        case task = "/tasks/v1/lists/{list}/tasks/{task}"
        case move = "/tasks/v1/lists/{list}/tasks/{task}/move"

        init?(request: URLRequest) {
            guard let url = request.url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  parts.host == "tasks.googleapis.com" else { return nil }
            let segments = parts.percentEncodedPath.split(separator: "/")
            guard segments.prefix(2).elementsEqual(["tasks", "v1"]) else { return nil }
            let path = segments.dropFirst(2)
            if path.elementsEqual(["users", "@me", "lists"]) { self = .lists; return }
            guard path.count >= 3, path[path.startIndex] == "lists", path[path.startIndex + 2] == "tasks" else { return nil }
            switch path.count {
            case 3: self = .tasks
            case 4: self = .task
            case 5 where path.last == "move": self = .move
            default: return nil
            }
        }
    }

    enum Event: Codable {
        case launch(accessibility: Bool, screenRecording: Bool)
        case tasks(method: Method, route: Route, status: Int?, durationMS: Int, bytes: Int?, errorCode: Int?)

        var fields: [String: Any] {
            switch self {
            case let .launch(accessibility, screenRecording):
                return ["event": "launch", "accessibility": accessibility, "screen_recording": screenRecording]
            case let .tasks(method, route, status, durationMS, bytes, errorCode):
                var data: [String: Any] = ["event": "tasks_request", "method": method.rawValue,
                                          "route": route.rawValue, "duration_ms": durationMS]
                if let status { data["status"] = status }
                if let bytes { data["response_bytes"] = bytes }
                if let errorCode { data["error_code"] = errorCode }
                return data
            }
        }
    }

    struct Entry: Codable {
        let version: Int
        let date: Date
        let event: Event

        init(date: Date = Date(), event: Event) {
            version = 1
            self.date = date
            self.event = event
        }

        var fields: [String: Any] {
            event.fields.merging(["timestamp": date.timeIntervalSince1970]) { value, _ in value }
        }
    }

    static var url: URL { AppPaths.supportDirectory.appendingPathComponent("report-log.jsonl") }
    private static let queue = DispatchQueue(label: "Cala.report-log", qos: .utility)

    static func record(_ event: Event) {
        let entry = Entry(event: event)
        queue.async {
            let file = url
            let fm = FileManager.default
            do {
                try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                var data = try JSONEncoder().encode(entry)
                data.append(10)
                let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                if size >= 262_144 || !fm.fileExists(atPath: file.path) {
                    try data.write(to: file, options: .atomic)
                } else {
                    let handle = try FileHandle(forWritingTo: file)
                    defer { try? handle.close() }
                    try handle.seekToEnd()
                    try handle.write(contentsOf: data)
                }
            } catch { /* Diagnostics must not interrupt the app. */ }
        }
    }

    static func entries(at file: URL, limit: Int, before date: Date? = nil) -> [Entry] {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return [] }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return [] }
        let offset = size > 262_144 ? size - 262_144 : 0
        guard (try? handle.seek(toOffset: offset)) != nil,
              let data = try? handle.read(upToCount: 262_144) else { return [] }
        var lines = data.split(separator: 10, omittingEmptySubsequences: false)
        // The first line can be partial after a seek, and only newline-terminated writes are complete.
        if offset != 0, !lines.isEmpty { lines.removeFirst() }
        if !lines.isEmpty { lines.removeLast() }
        let decoder = JSONDecoder()
        return Array(lines.reversed().lazy.compactMap { line -> Entry? in
            guard let entry = try? decoder.decode(Entry.self, from: Data(line)), entry.version == 1,
                  entry.date.timeIntervalSince1970.isFinite, date.map({ entry.date <= $0 }) ?? true else { return nil }
            return entry
        }.prefix(limit).reversed())
    }
}
