import Foundation
import MachO

enum LoginFocusHelper {
    enum Status { case absent, current, outdated, unreachable }
    enum Action: String { case install, remove }
    static let directSwitchFailedKey = "loginFocusDirectSwitchFailed"

    private enum Unavailable: Error, CustomStringConvertible {
        case missingPlist, invalidProxy, timedOut, xpc(String, Int), incompatible(Int32)

        var description: String {
            switch self {
            case .missingPlist: return "missing daemon plist"
            case .invalidProxy: return "invalid XPC proxy"
            case .timedOut: return "XPC timed out after 1 s"
            case let .xpc(domain, code): return "XPC \(domain) (\(code))"
            case let .incompatible(revision): return "incompatible protocol \(revision)"
            }
        }
    }

    private static let bundleID = Bundle.main.bundleIdentifier.flatMap { id in
        id.utf8.count <= 220 && id.range(of: #"\A[A-Za-z0-9.-]+\z"#, options: .regularExpression) != nil ? id : nil
    }
    private static let serviceName = bundleID.map { $0 + loginFocusServiceSuffix }
    private static var hasPlist: Bool {
        serviceName.map { FileManager.default.fileExists(atPath: "/Library/LaunchDaemons/\($0).plist") } ?? false
    }

    static var hasInstalledFiles: Bool {
        guard let serviceName else { return false }
        return hasPlist || FileManager.default.fileExists(atPath: "/Library/PrivilegedHelperTools/\(serviceName)")
    }

    // Querying the system Mach service can start the daemon on demand; call from a worker.
    static func status() -> Status {
        guard hasInstalledFiles else { return .absent }
        do {
            let revision = try connected { _, revision, _ in revision }
            return revision == loginFocusRevision ? .current : .outdated
        } catch Unavailable.incompatible(_) {
            return .outdated
        } catch {
            return .unreachable
        }
    }

    // Called on the switch worker, before asking loginwindow to display the account list.
    static func prioritize(_ shortName: String) {
        do {
            let code: Int32 = try connected { proxy, _, deadline in
                let reply = Reply<Int32>()
                let proxy = try proxy(reply.fail)
                proxy.prioritize(shortName, before: deadline.uptimeNanoseconds) { reply.finish(.success($0)) }
                return try reply.wait(until: deadline)
            }
            switch code {
            case 0: log("switch user: login focus helper -> ok (\(shortName) first)")
            case EACCES: log("switch user: login focus helper failed: hidden account")
            default: log("switch user: login focus helper failed: helper returned \(code)")
            }
        } catch {
            log("switch user: login focus helper unavailable (\(error))")
        }
    }

    private typealias Proxy = (@escaping (Error) -> Void) throws -> LoginFocusXPC

    private static func connected<Value>(_ work: (Proxy, Int32, DispatchTime) throws -> Value) throws -> Value {
        guard hasPlist, let serviceName else { throw Unavailable.missingPlist }
        let deadline = DispatchTime.now() + .seconds(1)
        let connection = NSXPCConnection(machServiceName: serviceName, options: .privileged)
        defer { connection.invalidate() }
        connection.remoteObjectInterface = NSXPCInterface(with: LoginFocusXPC.self)
        connection.resume()
        let proxy: Proxy = { errorHandler in
            guard let proxy = connection.remoteObjectProxyWithErrorHandler(errorHandler) as? LoginFocusXPC
            else { throw Unavailable.invalidProxy }
            return proxy
        }
        let reply = Reply<(Int32, Int32)>()
        try proxy(reply.fail).version { revision, wireProtocol in reply.finish(.success((revision, wireProtocol))) }
        let (revision, wireProtocol) = try reply.wait(until: deadline)
        guard wireProtocol == loginFocusProtocol else { throw Unavailable.incompatible(wireProtocol) }
        guard DispatchTime.now() < deadline else { throw Unavailable.timedOut }
        return try work(proxy, revision, deadline)
    }

    private final class Reply<Value> {
        private let lock = NSLock()
        private let ready = DispatchSemaphore(value: 0)
        private var result: Result<Value, Unavailable>?

        func fail(_ error: Error) {
            let error = error as NSError
            finish(.failure(.xpc(error.domain, error.code)))
        }

        func finish(_ result: Result<Value, Unavailable>) {
            lock.withLock {
                guard self.result == nil else { return }
                self.result = result
                ready.signal()
            }
        }

        func wait(until deadline: DispatchTime) throws -> Value {
            guard ready.wait(timeout: deadline) == .success else { throw Unavailable.timedOut }
            return try lock.withLock { try (result ?? .failure(.timedOut)).get() }
        }
    }

    // The installer and expected hash are in the running app's signed Mach-O, away from mutable bundle resources.
    private static func embeddedText(_ section: String) -> String? {
        guard let header = _dyld_get_image_header(0) else { return nil }
        var count: UInt = 0
        let text = header.withMemoryRebound(to: mach_header_64.self, capacity: 1) {
            getsectiondata($0, "__TEXT", section, &count)
        }
        guard let text, count > 0 else { return nil }
        return String(bytes: UnsafeBufferPointer(start: text, count: Int(count)), encoding: .utf8)
    }

    static func installBundlePath(_ path: String) -> String? {
        guard let app = canonicalPath(path), app.hasSuffix(".app") else { return nil }
        let helper = app + "/Contents/Helpers/cala-login-focus"
        guard canonicalPath(helper) == helper, FileManager.default.isExecutableFile(atPath: helper) else { return nil }
        return app
    }

    private static func canonicalPath(_ path: String) -> String? {
        guard let buffer = realpath(path, nil) else { return nil }
        defer { free(buffer) }
        return String(validatingCString: buffer)
    }

    // Run only after a user presses a helper action. osascript presents the system administrator dialog.
    static func manage(_ action: Action) -> Bool {
        guard let bundleID, let script = embeddedText("__cala_focus_sh") else { return false }
        var args = [script, action.rawValue, bundleID]
        if action == .install {
            guard let app = installBundlePath(Bundle.main.bundleURL.path),
                  let digest = embeddedText("__cala_focus_sha") else { return false }
            args += [app, digest]
        }
        let appleScript = """
        on run argv
            set commandLine to "/bin/zsh -f -c " & quoted form of (item 1 of argv) & " cala-login-focus"
            repeat with arg in items 2 thru -1 of argv
                set commandLine to commandLine & " " & quoted form of (contents of arg)
            end repeat
            do shell script commandLine with administrator privileges
        end run
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", appleScript, "--"] + args
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            if process.terminationStatus == 0 { return true }
            log("login focus helper \(action.rawValue) failed: osascript exited \(process.terminationStatus)")
        } catch {
            let error = error as NSError
            log("login focus helper \(action.rawValue) failed: \(error.domain) (\(error.code))")
        }
        return false
    }
}
