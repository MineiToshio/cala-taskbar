import Foundation

enum CrashReporter {
    struct Crash {
        let date: Date
        let summary: CrashSummary
    }

    private static let seenKey = "crashLastSeen"
    private static let directory = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/DiagnosticReports")

    /// The first run records the current time so pre-existing reports are never offered.
    static func pending() -> Crash? {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: seenKey) != nil else { defaults.set(Date().timeIntervalSince1970, forKey: seenKey); return nil }
        let seen = Date(timeIntervalSince1970: defaults.double(forKey: seenKey))
        guard let bundleIdentifier = Bundle.main.bundleIdentifier else { return nil }
        return newest(in: directory, after: seen, bundleIdentifier: bundleIdentifier)
    }

    static func newest(in directory: URL, after seen: Date, bundleIdentifier: String) -> Crash? {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let candidates = files.compactMap { file -> (URL, Date)? in
            guard file.pathExtension == "ips" else { return nil }
            guard let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                  date.timeIntervalSince(seen) > 0.5 else { return nil }
            return (file, date)
        }.sorted { $0.1 > $1.1 }
        for (file, date) in candidates {
            if let summary = CrashSummary.read(file, bundleIdentifier: bundleIdentifier) {
                return Crash(date: date, summary: summary)
            }
        }
        return nil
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
