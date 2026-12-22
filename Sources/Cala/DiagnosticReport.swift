import AppKit
import ApplicationServices
import CoreGraphics
import EventKit
import Foundation

struct DiagnosticReport {
    struct Settings {
        let autoHide: Bool
        let hideNativeDock: Bool
        let hideMenuBar: Bool
        let switcher: Bool
        let usage: Bool
        let calendar: Bool
        let pinnedApps: Int
        let trayBar: Int
        let trayMore: Int
    }

    let contexts: [String: Any]
    let crash: CrashSummary?
    let preview: String

    /// Called on a worker, with the display count captured on the main thread.
    init(settings: Settings, displays: Int, crash: CrashReporter.Crash?, logURL: URL) {
        self.crash = crash?.summary
        var values = Self.context(settings, displays: displays)
        if let crash {
            values["activity_before_crash"] = ["entries": Self.activity(before: crash.summary.capturedAt ?? crash.date, logURL: logURL)]
        } else {
            values["recent_activity"] = ["entries": ReportLog.entries(at: logURL, limit: 150).map(\.fields)]
        }
        if let crash = self.crash { values["crash"] = crash.context }
        contexts = Redactor.fields(values)

        var technical: [String: Any] = ["contexts": contexts]
        if let crash = self.crash {
            technical.merge(Redactor.fields(crash.eventFields)) { value, _ in value }
        }
        let data = try? JSONSerialization.data(withJSONObject: technical, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])
        preview = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    static func context(_ settings: Settings, displays: Int) -> [String: Any] {
        let process = ProcessInfo.processInfo
        let os = process.operatingSystemVersion
        return [
            "app": ["version": Telemetry.appVersion(), "build": Telemetry.appBuild()],
            "os": ["name": "macOS", "version": "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"],
            "device": ["model": sysctl("hw.model"), "arch": sysctl("hw.machine"),
                       "memory_gb": Int(process.physicalMemory / 1_073_741_824)],
            "displays": ["count": displays],
            "permissions": ["accessibility": AXIsProcessTrusted(), "screen_recording": CGPreflightScreenCaptureAccess(), "calendar": calendarStatus],
            "settings": ["autoHide": settings.autoHide, "hideNativeDock": settings.hideNativeDock,
                         "hideMenuBar": settings.hideMenuBar, "switcher": settings.switcher, "usage": settings.usage,
                         "calendar": settings.calendar, "pinnedApps": settings.pinnedApps,
                         "trayBar": settings.trayBar, "trayMore": settings.trayMore] as [String: Any],
        ]
    }

    static func activity(before date: Date, logURL: URL = ReportLog.url) -> [[String: Any]] {
        ReportLog.entries(at: logURL, limit: 12, before: date).map(\.fields)
    }

    private static func sysctl(_ name: String) -> String {
        var size = 0
        sysctlbyname(name, nil, &size, nil, 0)
        guard size > 0 else { return "?" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return "?" }
        return String(cString: buffer)
    }

    private static var calendarStatus: String {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: return "granted"
        case .writeOnly: return "write-only"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .notDetermined: return "not asked"
        @unknown default: return "unknown"
        }
    }
}
