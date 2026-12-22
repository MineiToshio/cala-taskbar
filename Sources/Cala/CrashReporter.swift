import Foundation

enum CrashReporter {
    struct Crash {
        let date: Date
        let summary: CrashSummary
    }

    struct Scan {
        private struct FileVersion: Equatable {
            let date: Date
            let size: Int
        }

        private var otherReports: [URL: FileVersion] = [:]

        mutating func newest(in directory: URL, after seen: Date, bundleIdentifier: String) -> Crash? {
            let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
            let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))) ?? []
            let candidates = files.compactMap { file -> (URL, Date, FileVersion?)? in
                guard file.pathExtension == "ips", let values = try? file.resourceValues(forKeys: keys),
                      let date = values.contentModificationDate, date.timeIntervalSince(seen) > 0.5 else { return nil }
                return (file, date, values.fileSize.map { FileVersion(date: date, size: $0) })
            }.sorted { $0.1 > $1.1 }
            for (file, date, version) in candidates {
                if let version, otherReports[file] == version { continue }
                switch CrashSummary.read(file, bundleIdentifier: bundleIdentifier) {
                case .report(let summary): return Crash(date: date, summary: summary)
                case .otherApp: otherReports[file] = version
                case .unreadable: otherReports[file] = nil
                }
            }
            return nil
        }
    }

    private static let seenKey = "crashLastSeen"
    private static let directory = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/DiagnosticReports")

    /// The first run records the current time so pre-existing reports are never offered.
    static func pending(scan: inout Scan) -> Crash? {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: seenKey) != nil else { defaults.set(Date().timeIntervalSince1970, forKey: seenKey); return nil }
        let seen = Date(timeIntervalSince1970: defaults.double(forKey: seenKey))
        guard let bundleIdentifier = Bundle.main.bundleIdentifier else { return nil }
        return scan.newest(in: directory, after: seen, bundleIdentifier: bundleIdentifier)
    }

    static func newest(in directory: URL, after seen: Date, bundleIdentifier: String) -> Crash? {
        var scan = Scan()
        return scan.newest(in: directory, after: seen, bundleIdentifier: bundleIdentifier)
    }

    static func markSeen(_ crash: Crash) {
        UserDefaults.standard.set(crash.date.timeIntervalSince1970, forKey: seenKey)
    }

    static func handle(_ crash: Crash, mode: String, ask: (Crash) -> Void, send: (Crash) -> Void) {
        switch mode {
        case "never": return
        case "auto": send(crash)
        default: ask(crash)
        }
    }
}
