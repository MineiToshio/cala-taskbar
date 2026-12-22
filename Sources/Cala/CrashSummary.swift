import Foundation

/// Projects a macOS .ips onto the technical fields used in the crash report.
struct CrashSummary {
    struct Frame {
        let image: String
        let imageUUID: UUID
        let symbol: String
        let offset: UInt64

        var fields: [String: Any] {
            ["module": image, "image_uuid": imageUUID.uuidString, "function": symbol,
             "instruction_addr": "0x" + String(offset, radix: 16)]
        }

        var fingerprintKey: String { symbol == "<redacted>" ? "\(imageUUID.uuidString)+\(offset)" : symbol }
    }

    let type: String
    let codes: String?
    let termination: String?
    let appVersion: String?
    let appBuild: String?
    let osVersion: String?
    let frames: [Frame]
    let capturedAt: Date?

    var eventFields: [String: Any] {
        let value = [codes, termination].compactMap { $0 }.joined(separator: " · ")
        let exception: [String: Any] = ["type": type, "value": value,
                                        "mechanism": ["type": "generic", "handled": false],
                                        "stacktrace": ["frames": frames.map(\.fields)]]
        let innermost = frames.reversed().filter { $0.image == "Cala" }
        let top = (innermost.isEmpty ? Array(frames.reversed().prefix(2)) : Array(innermost.prefix(3)))
        let fingerprint = ["cala-crash", type] + top.map(\.fingerprintKey)
        return ["exception": ["values": [exception]], "fingerprint": fingerprint]
    }

    var context: [String: String] {
        var values: [String: String] = [:]
        if let appVersion { values["app_version"] = appVersion }
        if let appBuild { values["app_build"] = appBuild }
        if let osVersion { values["os_version"] = osVersion }
        return values
    }

    enum ReadResult {
        case report(CrashSummary)
        case otherApp
        case unreadable
    }

    static func read(_ file: URL, bundleIdentifier: String) -> ReadResult {
        let limit = 4 * 1024 * 1024
        guard let handle = try? FileHandle(forReadingFrom: file) else { return .unreadable }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: limit + 1), data.count <= limit else { return .unreadable }
        return parse(data, bundleIdentifier: bundleIdentifier)
    }

    private static func parse(_ data: Data, bundleIdentifier: String) -> ReadResult {
        guard let newline = data.firstIndex(of: 10),
              let body = try? JSONSerialization.jsonObject(with: data[data.index(after: newline)...]) as? [String: Any]
        else { return .unreadable }
        let header = try? JSONSerialization.jsonObject(with: data[..<newline]) as? [String: Any]
        let bundle = dict(body["bundleInfo"])
        let ids = [body["bundleID"], header?["bundleID"], bundle["CFBundleIdentifier"]]
            .compactMap { $0 as? String }.filter { !$0.isEmpty }
        guard ids.contains(bundleIdentifier) || (body["procName"] as? String) == bundleIdentifier else {
            return header != nil && !ids.isEmpty ? .otherApp : .unreadable
        }
        let executablePath = Bundle.main.bundleIdentifier == bundleIdentifier ? Bundle.main.executableURL?.standardizedFileURL.path : nil
        let processPath = normalizedPath(body["procPath"])
        let executablePaths = [processPath, executablePath].compactMap { $0 }
        let exception = dict(body["exception"])
        let kind = identifier(exception["type"], prefix: "EXC_") ?? "crash"
        let signal = identifier(exception["signal"], prefix: "SIG")
        let type = signal.map { "\(kind) (\($0))" } ?? kind
        let codes = bounded(exception["codes"], limit: 128, alphabet: "0123456789abcdefABCDEFxX, ")
            ?? (exception["rawCodes"] as? [UInt64]).map { $0.prefix(4).map { "0x" + String($0, radix: 16) }.joined(separator: ", ") }

        // The namespace and code describe the termination. The indicator and reasons may contain free text.
        let termination = dict(body["termination"])
        let namespace = bounded(termination["namespace"], limit: 32, alphabet: "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_")
        let reason = (termination["code"] as? UInt64).map { "\(namespace ?? "UNKNOWN") code \($0)" } ?? namespace

        let threads = body["threads"] as? [[String: Any]] ?? []
        let fault = body["faultingThread"] as? Int ?? threads.firstIndex { $0["triggered"] as? Bool == true }
        let images = body["usedImages"] as? [[String: Any]] ?? []
        let rawFrames = fault.flatMap { threads.indices.contains($0) ? threads[$0]["frames"] as? [[String: Any]] : nil } ?? []
        let frames = rawFrames.prefix(40).reversed().compactMap { frame -> Frame? in
            guard let index = frame["imageIndex"] as? Int, images.indices.contains(index),
                  let uuid = images[index]["uuid"] as? String, let imageUUID = UUID(uuidString: uuid),
                  let offset = frame["imageOffset"] as? UInt64 else { return nil }
            let image = imageName(images[index], bundleIdentifier: bundleIdentifier, executablePaths: executablePaths)
            return Frame(image: image, imageUUID: imageUUID, symbol: safeSymbol(frame["symbol"]) ?? "<redacted>", offset: offset)
        }

        let os = dict(body["osVersion"])
        let version = numberVersion(header?["app_version"]) ?? numberVersion(bundle["CFBundleShortVersionString"])
        let build = numberVersion(header?["build_version"]) ?? numberVersion(bundle["CFBundleVersion"])
        let headerOS = (header?["os_version"] as? String)?.split(separator: " ").first { $0.first?.isASCII == true && $0.first?.isNumber == true }
        let osTrain = (os["train"] as? String)?.split(separator: " ").last
        let osVersion = numberVersion(osTrain.map(String.init)) ?? numberVersion(headerOS.map(String.init))
        let osBuild = bounded(os["build"], limit: 24, alphabet: "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz")
        let osDisplay = osVersion.map { version in osBuild.map { "\(version) (\($0))" } ?? version }
        let capturedAt = captureDate(body["captureTime"]) ?? captureDate(header?["timestamp"])
        return .report(CrashSummary(type: type, codes: codes, termination: reason, appVersion: version, appBuild: build,
                                    osVersion: osDisplay, frames: frames, capturedAt: capturedAt))
    }

    private static func captureDate(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        for pattern in ["yyyy-MM-dd HH:mm:ss.SSS Z", "yyyy-MM-dd HH:mm:ss Z"] {
            formatter.dateFormat = pattern
            if let date = formatter.date(from: text) { return date }
        }
        return nil
    }

    private static func dict(_ value: Any?) -> [String: Any] { value as? [String: Any] ?? [:] }

    private static func normalizedPath(_ value: Any?) -> String? {
        guard let value = value as? String, value.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: value).standardizedFileURL.path
    }

    private static func imageName(_ image: [String: Any], bundleIdentifier: String, executablePaths: [String]) -> String {
        let imageBundle = image["bundleID"] as? String ?? image["bundleIdentifier"] as? String ?? image["CFBundleIdentifier"] as? String
        let path = normalizedPath(image["path"])
        if imageBundle == bundleIdentifier || (path.map { executablePaths.contains($0) && $0.hasSuffix("/Contents/MacOS/Cala") } ?? false) {
            return "Cala"
        }
        // An allowlisted path provides the name directly. The .ips name field is free text.
        guard let path, path.hasPrefix("/System/") || path.hasPrefix("/usr/lib/"),
              let name = bounded((path as NSString).lastPathComponent, limit: 128,
                                 alphabet: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._+- "),
              Redactor.clean(name) == name else { return "<other>" }
        return name
    }

    private static func safeSymbol(_ value: Any?) -> String? {
        guard let symbol = value as? String, !symbol.isEmpty, symbol.count <= 200,
              !symbol.contains("/"), !symbol.contains("@"), !symbol.contains("  "),
              !symbol.contains(where: { $0.isWhitespace && $0 != " " }),
              !symbol.utf8.contains(where: { $0 < 32 || $0 == 127 }),
              !(symbol.contains("{") && symbol.contains("\"")) else { return nil }
        var run = 0
        for byte in symbol.utf8 {
            let base64URL = (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || byte == 45 || byte == 95
            run = base64URL ? run + 1 : 0
            if run >= 20 { return nil }
        }
        return Redactor.clean(symbol) == symbol ? symbol : nil
    }

    private static func identifier(_ value: Any?, prefix: String) -> String? {
        guard let value = bounded(value, limit: 48, alphabet: "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_"),
              value.hasPrefix(prefix) else { return nil }
        return safeSymbol(value)
    }

    private static func numberVersion(_ value: Any?) -> String? {
        guard let value = bounded(value, limit: 24, alphabet: "0123456789."), value.first?.isNumber == true else { return nil }
        return value
    }

    private static func bounded(_ value: Any?, limit: Int, alphabet: String) -> String? {
        guard let value = value as? String, !value.isEmpty, value.utf8.count <= limit,
              value.utf8.allSatisfy(alphabet.utf8.contains) else { return nil }
        return value
    }
}
