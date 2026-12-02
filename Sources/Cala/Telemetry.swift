import Foundation

/// Sends reports to a Sentry project over its public HTTP envelope API, with no SDK and no background activity:
/// nothing is sent unless the user presses Send (or chose "send crash reports automatically").
/// The DSN is not stored in the repository: `build.sh` writes it into the app's Info.plist from `CALA_SENTRY_DSN`.
enum Telemetry {
    enum Kind: String { case problem, suggestion, other, crash }
    struct Outcome {
        let ok: Bool
        let detail: String
    }
    typealias Transport = (URLRequest, @escaping (Outcome) -> Void) -> Void

    static var dsn: String? {
        let value = Bundle.main.object(forInfoDictionaryKey: "CalaSentryDSN") as? String
        return value?.isEmpty == false ? value : nil
    }
    static var isConfigured: Bool { dsn.flatMap(endpoint) != nil }
    private static let worker = DispatchQueue(label: "Cala.telemetry", qos: .utility)

    /// `https://<key>@<host>/<project>` -> `https://<host>/api/<project>/envelope/`
    static func endpoint(for dsn: String) -> URL? {
        guard let u = URL(string: dsn), let host = u.host, let key = u.user, !key.isEmpty, !u.lastPathComponent.isEmpty, u.lastPathComponent != "/" else { return nil }
        var c = URLComponents()
        c.scheme = u.scheme; c.host = host; c.port = u.port
        c.path = "/api/\(u.lastPathComponent)/envelope/"
        return c.url
    }
    private static func key(of dsn: String) -> String { URL(string: dsn)?.user ?? "" }

    static func appVersion() -> String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }
    static func appBuild() -> String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
    }

    private static func json(_ object: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
    }

    /// Only DiagnosticReport can supply automatic data. User-provided text is kept verbatim.
    static func envelope(dsn: String, kind: Kind, message: String, email: String, report: DiagnosticReport?,
                         now: Date = Date()) -> Data {
        let eventID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let stamp = ISO8601DateFormatter().string(from: now)
        var contexts = Redactor.fields(report?.contexts ?? [:])
        var payload: [String: Any] = [
            "event_id": eventID, "timestamp": now.timeIntervalSince1970, "platform": "cocoa",
            "release": "cala@" + Redactor.clean(appVersion()), "tags": ["kind": kind.rawValue],
        ]
        if kind == .crash {
            payload["level"] = "fatal"
            payload["message"] = displayedMessage(message, kind: kind)
            if let crash = report?.crash {
                payload.merge(Redactor.fields(crash.eventFields)) { original, _ in original }
            }
            if !email.isEmpty { contexts["feedback"] = ["contact_email": email] }
        } else {
            var feedback = ["message": message, "source": "cala-app"]
            if !email.isEmpty { feedback["contact_email"] = email }
            contexts["feedback"] = feedback
            payload["type"] = "feedback"
            payload["level"] = "info"
        }
        payload["contexts"] = contexts

        let item = json(payload)
        var body = Data()
        for line in [json(["event_id": eventID, "sent_at": stamp, "dsn": dsn]),
                     json(["type": kind == .crash ? "event" : "feedback", "length": item.count]), item] {
            body.append(line)
            body.append(10)
        }
        return body
    }

    static func preview(kind: Kind, message: String, email: String, report: DiagnosticReport?) -> String {
        let heading = "[\(kind.rawValue)] " + displayedMessage(message, kind: kind)
        let contact = email.isEmpty ? "" : "\nContact: " + email
        return heading + contact + (report.map { "\n\n" + $0.preview } ?? "")
    }

    private static func displayedMessage(_ message: String, kind: Kind) -> String {
        kind == .crash && message.isEmpty ? "Cala closed unexpectedly" : message
    }

    static func prepare(settings: DiagnosticReport.Settings, displays: Int, crash: CrashReporter.Crash?,
                        logURL: URL = ReportLog.url, done: @escaping (DiagnosticReport) -> Void) {
        worker.async {
            let report = DiagnosticReport(settings: settings, displays: displays, crash: crash, logURL: logURL)
            DispatchQueue.main.async { done(report) }
        }
    }

    /// Builds and submits the envelope on a worker, then calls back on the main thread.
    static func send(kind: Kind, message: String, email: String, report: DiagnosticReport?,
                     dsn: String? = Telemetry.dsn, transport: @escaping Transport = perform, done: @escaping (Outcome) -> Void) {
        worker.async {
            guard let dsn, let url = endpoint(for: dsn) else {
                DispatchQueue.main.async { done(Outcome(ok: false, detail: "not configured")) }
                return
            }
            var request = URLRequest(url: url, timeoutInterval: 20)
            request.httpMethod = "POST"
            request.setValue("application/x-sentry-envelope", forHTTPHeaderField: "Content-Type")
            request.setValue("Sentry sentry_version=7, sentry_client=cala/\(appVersion()), sentry_key=\(key(of: dsn))", forHTTPHeaderField: "X-Sentry-Auth")
            request.setValue("Cala/\(appVersion())", forHTTPHeaderField: "User-Agent")
            request.httpBody = envelope(dsn: dsn, kind: kind, message: message, email: email, report: report)
            transport(request) { outcome in DispatchQueue.main.async { done(outcome) } }
        }
    }

    private static func perform(_ request: URLRequest, done: @escaping (Outcome) -> Void) {
        URLSession.shared.dataTask(with: request) { _, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            done(Outcome(ok: error == nil && (200..<300).contains(status), detail: error?.localizedDescription ?? "HTTP \(status)"))
        }.resume()
    }
}
