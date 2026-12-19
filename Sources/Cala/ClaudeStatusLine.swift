import Foundation
import Darwin

/// Tracks where Cala installed its command so cleanup can finish across tray stops and process restarts.
struct ClaudeStatusLine {
    enum Outcome: Equatable {
        case installed, alreadyInstalled, removed, folderMissing
        case existingCommand(String)
    }

    enum ReconciliationError: LocalizedError {
        case concurrentEdits
        case symbolicLink

        var errorDescription: String? {
            switch self {
            case .concurrentEdits: return "Claude settings kept changing during the update."
            case .symbolicLink: return "Claude settings or their backup is a symbolic link."
            }
        }
    }

    let support: URL
    let legacySupport: URL
    var beforeReplace: ((URL) throws -> Void)? = nil
    private var script: URL { support.appendingPathComponent("claude-statusline.sh") }
    private var record: URL { support.appendingPathComponent("claude-statusline-directory") }

    static func matchesProfile(_ reported: Any?, directory: String) -> Bool {
        guard let path = reported as? String, path.hasPrefix("/") else { return false }
        func resolved(_ path: String) -> String {
            URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
                .precomposedStringWithCanonicalMapping
        }
        return resolved(path) == resolved(directory)
    }

    var hasRecordedInstallation: Bool { FileManager.default.fileExists(atPath: record.path) }
    var hasInstallationEvidence: Bool {
        let fm = FileManager.default
        return hasRecordedInstallation || fm.fileExists(atPath: script.path)
            || fm.fileExists(atPath: legacySupport.appendingPathComponent(script.lastPathComponent).path)
    }

    func reconcilePreference(_ preference: Bool?, directory: String, previousDirectory: String? = nil) throws -> Outcome? {
        guard let preference else { return nil }
        return try reconcile(enabled: preference, directory: directory, previousDirectory: previousDirectory)
    }

    func reconcile(enabled: Bool, directory: String, previousDirectory: String? = nil,
                   requireReadableCandidates: Bool = false) throws -> Outcome {
        let tracked: String?
        do {
            tracked = try String(contentsOf: record, encoding: .utf8)
        } catch CocoaError.fileReadNoSuchFile {
            tracked = nil
        }
        let paths = Set([tracked, previousDirectory, enabled ? nil : directory].compactMap { $0 })
        for old in paths.sorted() where !enabled || old != directory {
            try remove(from: old, requireReadable: old == tracked || requireReadableCandidates)
        }
        if !enabled || (tracked != nil && tracked != directory) {
            do { try FileManager.default.removeItem(at: record) }
            catch CocoaError.fileNoSuchFile {}
        }
        guard enabled else { return .removed }
        return try install(in: directory)
    }

    private func quote(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func owns(_ value: Any?) -> Bool {
        guard let entry = value as? [String: Any], entry["type"] as? String == "command",
              let command = entry["command"] as? String else { return false }
        let legacy = legacySupport.appendingPathComponent(script.lastPathComponent).path
        return [script.path, quote(script.path), legacy, quote(legacy)].contains(command)
    }

    private func bytes(at url: URL) throws -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            if errno == ELOOP { throw ReconciliationError.symbolicLink }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EINVAL) }
        return try handle.readToEnd() ?? Data()
    }

    private func backupExists(for settings: URL) throws -> Bool {
        let url = settings.appendingPathExtension("mactaskbar.bak")
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return false }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & S_IFMT != S_IFLNK else { throw ReconciliationError.symbolicLink }
        return true
    }

    private func read(_ settings: URL) throws -> (Data?, [String: Any]) {
        _ = try backupExists(for: settings)
        guard let data = try bytes(at: settings) else { return (nil, [:]) }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return (data, object)
    }

    /// Stage the update beside the real file, then compare the bytes again just before replacing it.
    /// A changed file is read and reconciled from scratch, including a fresh ownership check.
    private func write(_ object: [String: Any], to settings: URL, replacing original: Data?,
                       beforeCommit: () throws -> Void = {}) throws -> Bool {
        let fm = FileManager.default
        let temporary = settings.deletingLastPathComponent().appendingPathComponent(".cala-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: temporary) }

        let staged = temporary.appendingPathComponent(settings.lastPathComponent)
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: staged)
        var info = stat()
        let permissions = lstat(settings.path, &info) == 0 ? Int(info.st_mode & 0o777) : 0o600
        try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: staged.path)

        try beforeReplace?(settings)
        guard try bytes(at: settings) == original else { return false }
        let backup = settings.appendingPathExtension("mactaskbar.bak")
        let hasBackup = try backupExists(for: settings)
        if let original, !hasBackup {
            let stagedBackup = temporary.appendingPathComponent(backup.lastPathComponent)
            try original.write(to: stagedBackup)
            try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: stagedBackup.path)
            if renamex_np(stagedBackup.path, backup.path, UInt32(RENAME_EXCL)) != 0, errno != EEXIST {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }

        _ = try backupExists(for: settings)
        guard try bytes(at: settings) == original else { return false }
        try beforeCommit()
        guard try bytes(at: settings) == original else { return false }
        // If the file didn’t exist, a writer creating it after the comparison must still win.
        if original == nil {
            if renamex_np(staged.path, settings.path, UInt32(RENAME_EXCL)) == 0 { return true }
            if errno == EEXIST { return false }
        } else if rename(staged.path, settings.path) == 0 {
            return true
        }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private func remove(from directory: String, requireReadable: Bool) throws {
        let settings = URL(fileURLWithPath: directory).resolvingSymlinksInPath().appendingPathComponent("settings.json")
        for attempt in 0..<3 {
            let original: Data?
            var object: [String: Any]
            do { (original, object) = try read(settings) }
            catch ReconciliationError.symbolicLink { throw ReconciliationError.symbolicLink }
            catch {
                // After finding our command, inability to read a newer version must also keep the retry state.
                if requireReadable || attempt > 0 { throw error }
                return
            }
            guard owns(object["statusLine"]) else { return }
            object.removeValue(forKey: "statusLine")
            if try write(object, to: settings, replacing: original) { return }
        }
        throw ReconciliationError.concurrentEdits
    }

    private func install(in directory: String) throws -> Outcome {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue else { return .folderMissing }
        let settings = URL(fileURLWithPath: directory).resolvingSymlinksInPath().appendingPathComponent("settings.json")
        let command = quote(script.path)
        try fm.createDirectory(at: support, withIntermediateDirectories: true)
        for _ in 0..<3 {
            let (original, saved) = try read(settings)
            let owned = owns(saved["statusLine"])
            try updateScript()
            if saved["statusLine"] != nil && !owned {
                return .existingCommand("printf '%s' \"$input\" | " + command + " >/dev/null # input must contain your original stdin JSON")
            }
            func recordInstallation() throws {
                try directory.write(to: record, atomically: true, encoding: .utf8)
            }
            if owned {
                try recordInstallation()
                return .alreadyInstalled
            }
            var object = saved
            object["statusLine"] = ["type": "command", "command": command]
            // Record the directory before replacing settings so cleanup can recover after interruption.
            if try write(object, to: settings, replacing: original, beforeCommit: recordInstallation) { return .installed }
        }
        throw ReconciliationError.concurrentEdits
    }

    private func updateScript() throws {
        // JXA is provided by macOS.
        let body = """
        #!/bin/sh
        exec /usr/bin/osascript -l JavaScript -e '\
        ObjC.import("Foundation");
        function run(argv) {
          var input = $.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile;
          var text = ObjC.unwrap($.NSString.alloc.initWithDataEncoding(input, $.NSUTF8StringEncoding));
          try {
            var d = JSON.parse(text);
            var directory = ObjC.unwrap($.NSProcessInfo.processInfo.environment.objectForKey("CLAUDE_CONFIG_DIR"));
            var profile = directory ? $(directory).stringByExpandingTildeInPath
                                    : $.NSHomeDirectory().stringByAppendingPathComponent(".claude");
            if (!ObjC.unwrap(profile).startsWith("/")) {
              profile = $.NSFileManager.defaultManager.currentDirectoryPath.stringByAppendingPathComponent(profile);
            }
            var out = JSON.stringify({timestamp: Date.now()/1000, profile: ObjC.unwrap(profile), rate_limits: d.rate_limits || {}});
            var base = $(argv[0]).stringByDeletingLastPathComponent.stringByAppendingPathComponent("claude-usage.json");
            var data = $(out).dataUsingEncoding($.NSUTF8StringEncoding);
            data.writeToFileAtomically(base, true);
            var name = (d.model || {}).display_name || "Claude";
            $.NSFileHandle.fileHandleWithStandardOutput.writeData($(name + "\\n").dataUsingEncoding($.NSUTF8StringEncoding));
          } catch (_) {}
        }
        ' "$0"
        """
        let bytes = Data(body.utf8)
        guard (try? self.bytes(at: script)) != bytes else { return }
        try bytes.write(to: script, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    }
}
