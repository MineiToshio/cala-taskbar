import Darwin
import Foundation

/// Captures bounded process output, exit status, and launch or timeout state.
struct ToolOutput: Equatable {
    var status: Int32
    var stdout: String
    var stderr: String
    var timedOut: Bool
    var launchFailed: Bool
    var stdoutComplete = true
}

/// Runs a tool with explicit environment, working directory, and cancellation.
protocol ToolRunning {
    func run(_ c: ToolCommand, environment: [String: String], cwd: String, isCancelled: () -> Bool) -> ToolOutput
}

/// Resolves tools without invoking shell lookup or developer-tools installation prompts.
protocol ToolLocating {
    func executable(_ name: String) -> String?
    var developerToolsInstalled: Bool { get }
}

/// Holds PATH and selected environment variables from the login shell.
struct LoginEnvironment: Equatable {
    var path: [String]
    var variables: [String: String]

    private static let marker = Data("__CALA_ENV__\0".utf8)
    private static let keys = [
        "PATH", "XDG_CACHE_HOME", "CARGO_HOME", "GRADLE_USER_HOME", "HF_HOME", "HF_HUB_CACHE",
        "TORCH_HOME", "OLLAMA_MODELS", "CLAUDE_CONFIG_DIR", "CODEX_HOME", "ANDROID_HOME",
        "ANDROID_SDK_ROOT", "PNPM_HOME", "HF_TOKEN_PATH"
    ]
    private static let script = #"""
        builtin printf '__CALA_ENV__\0%s\0%s\0%s\0%s\0%s\0%s\0%s\0%s\0%s\0%s\0%s\0%s\0%s\0%s\0__CALA_ENV_END__' "$PATH" "$XDG_CACHE_HOME" "$CARGO_HOME" "$GRADLE_USER_HOME" "$HF_HOME" "$HF_HUB_CACHE" "$TORCH_HOME" "$OLLAMA_MODELS" "$CLAUDE_CONFIG_DIR" "$CODEX_HOME" "$ANDROID_HOME" "$ANDROID_SDK_ROOT" "$PNPM_HOME" "$HF_TOKEN_PATH"
        """#

    private struct CacheEntry {
        let environment: LoginEnvironment
        let expires = ProcessInfo.processInfo.systemUptime + CleanupLimits.rescanAfter
        init(_ environment: LoginEnvironment) { self.environment = environment }
    }
    private static var cache: [String: CacheEntry] = [:]
    private static let loadLock = NSLock()

    /// Reads the login environment once per refresh interval, with a three-second command timeout.
    static func load(home: String, runner: ToolRunning, developerToolsInstalled: Bool = WorktreeGit.available,
                     inherited: [String: String] = ProcessInfo.processInfo.environment, shellName: () -> String? = accountShellPath,
                     usesCache: Bool = true) -> LoginEnvironment {
        loadLock.lock()
        defer { loadLock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        let inheritedPath = (inherited["PATH"] ?? "").split(separator: ":").map(String.init)
        let fallback = Self(path: ToolLocator.absoluteDirectories(inheritedPath + ToolLocator.typicalDirectories(home: home)),
                            variables: inherited.filter { keys.contains($0.key) && $0.key != "PATH" && !$0.value.isEmpty })
        guard developerToolsInstalled else { return fallback }
        if usesCache, let existing = cache[home], existing.expires > now { return existing.environment }
        cache = cache.filter { $0.value.expires > now }
        let environment = read(home: home, runner: runner, shell: shellName(), fallback: fallback, inherited: inherited)
        if usesCache { cache[home] = CacheEntry(environment) }
        return environment
    }

    private static func read(home: String, runner: ToolRunning, shell: String?, fallback: Self, inherited: [String: String]) -> LoginEnvironment {
        let name = shell.map { ($0 as NSString).lastPathComponent }
        let executable: String
        switch name {
        case "fish":
            guard let shell, shell.hasPrefix("/") else { return fallback }
            executable = shell
        case "bash": executable = "/bin/bash"
        case "zsh": executable = "/bin/zsh"
        default: return fallback
        }
        guard let cwd = ToolProcess.makeWorkingDirectory() else { return fallback }
        defer { try? FileManager.default.removeItem(atPath: cwd) }
        let command = ToolCommand(executable: executable,
                                  arguments: ["-ilc", script], timeout: 3)
        var base = inherited
        base["HOME"] = home
        let output = runner.run(command, environment: base, cwd: cwd, isCancelled: { false })
        guard !output.launchFailed, !output.timedOut, output.status == 0,
              var values = parse(Data(output.stdout.utf8)) else { return fallback }
        let loginPath = (values.removeValue(forKey: "PATH") ?? "").split(separator: ":").map(String.init)
        return Self(path: ToolLocator.absoluteDirectories(loginPath + fallback.path), variables: fallback.variables.merging(values) { _, login in login })
    }

    private static func accountShellPath() -> String? {
        var record = passwd()
        var result: UnsafeMutablePointer<passwd>?
        let size = max(4096, sysconf(_SC_GETPW_R_SIZE_MAX))
        var buffer = [CChar](repeating: 0, count: size)
        return buffer.withUnsafeMutableBufferPointer {
            guard getpwuid_r(getuid(), &record, $0.baseAddress!, $0.count, &result) == 0,
                  result != nil, let shell = record.pw_shell else { return nil }
            return String(cString: shell)
        }
    }

    /// Reads a complete NUL-delimited frame, ignoring other shell output.
    static func parse(_ data: Data) -> [String: String]? {
        var from = data.startIndex
        while let opening = data.range(of: marker, in: from..<data.endIndex) {
            from = opening.upperBound
            var fields: [String: String] = [:]
            var cursor = from
            for key in keys {
                guard let end = data[cursor...].firstIndex(of: 0),
                      let value = String(data: data[cursor..<end], encoding: .utf8) else { break }
                fields[key] = value
                cursor = data.index(after: end)
            }
            if fields.count == keys.count, data[cursor...].starts(with: "__CALA_ENV_END__".utf8) {
                return fields.filter { $0.key == "PATH" || !$0.value.isEmpty }
            }
        }
        return nil
    }

    func processEnvironment(base: [String: String]) -> [String: String] {
        var result = base.merging(variables) { _, login in login }
        let directories = ToolLocator.absoluteDirectories(path)
        if !directories.isEmpty { result["PATH"] = directories.joined(separator: ":") }
        return result
    }
}

/// Searches login PATH order and then typical tool directories relative to the supplied home.
struct ToolLocator: ToolLocating {
    let developerToolsInstalled: Bool
    private let directories: [String]
    private let interpreterPath: [String]

    init(environment: LoginEnvironment, home: String, developerToolsInstalled: Bool) {
        self.developerToolsInstalled = developerToolsInstalled
        interpreterPath = Self.absoluteDirectories(environment.path)
        directories = Self.absoluteDirectories(environment.path + Self.typicalDirectories(home: home))
    }

    func executable(_ name: String) -> String? {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.utf8.contains(0) else {
            return nil
        }
        for directory in directories {
            let path = directory + "/" + name
            guard Self.isExecutableFile(path) else { continue }
            if !developerToolsInstalled, !canLaunchWithoutCLT(path, seen: []) { continue }
            return path
        }
        return nil
    }

    private static func isExecutableFile(_ path: String) -> Bool {
        var info = stat()
        return stat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && access(path, X_OK) == 0
    }

    private func interpreter(_ name: String) -> String? {
        if name.hasPrefix("/") { return name }
        guard !name.contains("/"), !name.isEmpty else { return nil }
        // env and shell wrappers invoke the FIRST executable on the actual child PATH, including
        // a developer shim. They do not apply the locator's fallback or skip unsafe candidates.
        return interpreterPath.lazy.map { $0 + "/" + name }.first(where: Self.isExecutableFile)
    }

    private func canLaunchWithoutCLT(_ path: String, seen: Set<String>) -> Bool {
        guard seen.count < 8, Self.isExecutableFile(path), let resolved = realpath(path, nil) else { return false }
        defer { free(resolved) }
        let target = String(cString: resolved)
        guard !path.lowercased().hasPrefix("/usr/bin/"), !target.lowercased().hasPrefix("/usr/bin/"), !seen.contains(target) else { return false }
        let fd = open(target, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var bytes = [UInt8](repeating: 0, count: 4096)
        let count = read(fd, &bytes, bytes.count)
        guard count >= 4 else { return false }
        let prefix = bytes.prefix(count)
        if !prefix.starts(with: [35, 33]) {
            // Only native executables may terminate the chain. A shell can reinterpret plain text.
            let magic = prefix.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            return [0xfeedface, 0xcefaedfe, 0xfeedfacf, 0xcffaedfe, 0xcafebabe,
                    0xbebafeca, 0xcafebabf, 0xbfbafeca].contains(magic)
        }
        guard let newline = prefix.firstIndex(of: 10),
              let line = String(bytes: prefix[2..<newline], encoding: .utf8) else { return false }
        var words = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard let first = words.first, first.hasPrefix("/") else { return false }
        var program = first
        words.removeFirst()
        if URL(fileURLWithPath: first).resolvingSymlinksInPath().path == "/usr/bin/env" {
            if words.first == "-S" { words.removeFirst() }
            guard words.count == 1, let name = words.first, !name.hasPrefix("-"), !name.contains("="),
                  let executable = interpreter(name) else { return false }
            program = executable
            words.removeAll()
        }
        let visited = seen.union([target])
        guard canLaunchWithoutCLT(program, seen: visited) else { return false }
        let shell = URL(fileURLWithPath: program).resolvingSymlinksInPath().lastPathComponent
        guard ["sh", "bash", "zsh", "ksh", "dash", "fish", "csh", "tcsh"].contains(shell) else { return true }

        // Dynamic shell wrappers can delegate to a shim even with a /bin/sh shebang. Accept a
        // literal forwarding command only when we can validate its destination without executing it.
        guard words.isEmpty, count < bytes.count,
              let body = String(bytes: prefix[(newline + 1)...], encoding: .utf8) else { return false }
        let lines = body.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        guard lines.count == 1 else { return false }
        let tokens = lines[0].split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        // Literal shell builtins do not spawn an interpreter.
        if let command = tokens.first, [":", "true", "false", "echo", "printf", "exit"].contains(command) {
            return tokens.dropFirst().allSatisfy { $0.range(of: #"^[a-zA-Z0-9._%-]+$"#, options: .regularExpression) != nil }
        }
        guard tokens.first == "exec", tokens.count == 2 || (tokens.count == 3 && tokens[2] == #""$@""#),
              tokens[1].range(of: #"^[a-zA-Z0-9_./+-]+$"#, options: .regularExpression) != nil,
              let forwarded = interpreter(tokens[1]) else { return false }
        return canLaunchWithoutCLT(forwarded, seen: visited)
    }

    fileprivate static func absoluteDirectories(_ paths: [String]) -> [String] {
        var seen = Set<String>()
        return paths.compactMap { path in
            guard path.hasPrefix("/"), !path.utf8.contains(0), !path.contains(":"),
                  !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
            let directory = "/" + path.split(separator: "/").joined(separator: "/")
            return seen.insert(directory).inserted ? directory : nil
        }
    }

    static let homebrewPrefixes = (arm: "/opt/homebrew", intel: "/usr/local")

    fileprivate static func typicalDirectories(home: String) -> [String] {
        let nodeVersions = home + "/.nvm/versions/node"
        let versions = (try? FileManager.default.contentsOfDirectory(atPath: nodeVersions)) ?? []
        let node = versions.filter { name in
            guard name.range(of: #"^v[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil else {
                return false
            }
            return FileManager.default.isExecutableFile(atPath: nodeVersions + "/" + name + "/bin/node")
        }.max { $0.compare($1, options: .numeric) == .orderedAscending }

        let (armBrew, intelBrew) = homebrewPrefixes
        var directories = [armBrew + "/bin", armBrew + "/sbin", intelBrew + "/bin", intelBrew + "/go/bin"]
        directories += [".local/bin", ".cargo/bin", ".bun/bin", ".volta/bin", "Library/pnpm",
                        ".local/share/pnpm"].map { home + "/" + $0 }
        if let node { directories.append(nodeVersions + "/" + node + "/bin") }
        directories += [".local/share/mise/shims", ".asdf/shims", ".docker/bin", ".orbstack/bin",
                        ".rd/bin"].map { home + "/" + $0 }
        directories += ["/Applications/Docker.app/Contents/Resources/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        return absoluteDirectories(directories)
    }
}

/// Runs commands in a process group with bounded output and group-wide cancellation.
enum ToolProcess: ToolRunning {
    case live

    static var workingDirectories: String {
        FileManager.default.temporaryDirectory.appendingPathComponent("cala-tools-\(getuid())", isDirectory: true).path
    }

    /// Makes an empty private cwd. The caller removes the returned directory after the command.
    static func makeWorkingDirectory() -> String? {
        let parent = workingDirectories
        guard mkdir(parent, 0o700) == 0 || errno == EEXIST else { return nil }
        var info = stat()
        guard lstat(parent, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == getuid(), (info.st_mode & 0o777) == 0o700 else { return nil }
        var template = (parent + "/run-XXXXXX").utf8CString
        return template.withUnsafeMutableBufferPointer {
            mkdtemp($0.baseAddress!).map { String(cString: $0) }
        }
    }

    /// Owns the live groups of one service so quitting can stop them before AppKit exits.
    final class GroupScope: ToolRunning, @unchecked Sendable {
        private let lock = NSLock()
        private let killGroup: @Sendable (pid_t) -> Void
        private var pids = Set<pid_t>()
        private var closed = false

        init(killGroup: @escaping @Sendable (pid_t) -> Void = { _ = kill(-$0, SIGKILL) }) {
            self.killGroup = killGroup
        }

        func close() {
            lock.withLock {
                guard !closed else { return }
                closed = true
                pids.forEach(killGroup)
            }
        }

        var isOpen: Bool { lock.withLock { !closed } }

        /// The launcher has not run the tool yet. A single nonblocking byte permits exec.
        /// No spawn, pipe creation, file access or process wait runs under this lock.
        func register(_ pid: pid_t, permit: Int32? = nil) -> Bool {
            lock.withLock {
                guard !closed else { return false }
                if let permit {
                    var byte: UInt8 = 10
                    guard Darwin.write(permit, &byte, 1) == 1 else { return false }
                }
                pids.insert(pid)
                return true
            }
        }

        func forget(_ pid: pid_t) {
            _ = lock.withLock { pids.remove(pid) }
        }

        func run(_ c: ToolCommand, environment: [String: String], cwd: String, isCancelled: () -> Bool) -> ToolOutput {
            ToolProcess.live.run(c, environment: environment, cwd: cwd, isCancelled: isCancelled, scope: self)
        }
    }

    /// Executes literal arguments and retains only the bounded head and/or tail of each stream.
    func run(_ c: ToolCommand, environment: [String: String], cwd: String, isCancelled: () -> Bool) -> ToolOutput {
        run(c, environment: environment, cwd: cwd, isCancelled: isCancelled, scope: nil)
    }

    private func run(_ c: ToolCommand, environment: [String: String], cwd: String,
                     isCancelled: () -> Bool, scope: GroupScope?) -> ToolOutput {
        let env = environment.merging(c.extraEnvironment) { _, extra in extra }
        // A scoped launcher blocks on stdin before exec. If close races posix_spawn, the
        // launcher gets EOF instead of permission, including if the app exits mid-spawn.
        let executable = scope == nil ? c.executable : "/bin/sh"
        let gate = scope == nil ? nil : Pipe()
        let launcher = ["/bin/sh", "-c", #"IFS= read -r permit && exec "$@" </dev/null"#, "cala-tool"]
        let argvStrings = (scope == nil ? [] : launcher) + [c.executable] + c.arguments
        let envStrings = env.map { "\($0.key)=\($0.value)" }
        guard c.executable.hasPrefix("/"), cwd.hasPrefix("/"), !cwd.utf8.contains(0),
              c.timeout.isFinite, c.timeout >= 0,
              !argvStrings.contains(where: { $0.utf8.contains(0) }),
              !envStrings.contains(where: { $0.utf8.contains(0) }),
              !env.keys.contains(where: { $0.isEmpty || $0.contains("=") }) else {
            return Self.launchError(EINVAL)
        }
        if isCancelled() { return .init(status: 128 + SIGTERM, stdout: "", stderr: "", timedOut: false, launchFailed: false) }
        if scope?.isOpen == false { return Self.launchError(ECANCELED) }
        if let gate, fcntl(gate.fileHandleForWriting.fileDescriptor, F_SETFL, O_NONBLOCK) == -1 {
            return Self.launchError(errno)
        }

        let output = Pipe(), errors = Pipe()
        let stdout = output.fileHandleForReading.fileDescriptor
        let stderr = errors.fileHandleForReading.fileDescriptor
        for fd in [stdout, stderr] {
            guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return Self.launchError(errno) }
        }

        var actions: posix_spawn_file_actions_t?
        let actionError = posix_spawn_file_actions_init(&actions)
        guard actionError == 0 else { return Self.launchError(actionError) }
        defer { posix_spawn_file_actions_destroy(&actions) }

        var attributes: posix_spawnattr_t?
        let attributeError = posix_spawnattr_init(&attributes)
        guard attributeError == 0 else { return Self.launchError(attributeError) }
        defer { posix_spawnattr_destroy(&attributes) }

        let chdirError: Int32
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            chdirError = posix_spawn_file_actions_addchdir(&actions, cwd)
        } else {
            chdirError = posix_spawn_file_actions_addchdir_np(&actions, cwd)
        }
        #else
        chdirError = posix_spawn_file_actions_addchdir_np(&actions, cwd)
        #endif
        let configuration = [
            chdirError,
            gate.map { posix_spawn_file_actions_adddup2(&actions, $0.fileHandleForReading.fileDescriptor, STDIN_FILENO) }
                ?? posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0),
            posix_spawn_file_actions_adddup2(&actions, output.fileHandleForWriting.fileDescriptor, STDOUT_FILENO),
            posix_spawn_file_actions_adddup2(&actions, errors.fileHandleForWriting.fileDescriptor, STDERR_FILENO),
            posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)),
            posix_spawnattr_setpgroup(&attributes, 0)
        ]
        if let error = configuration.first(where: { $0 != 0 }) { return Self.launchError(error) }

        var argv = argvStrings.map { strdup($0) } + [nil]
        var envp = envStrings.map { strdup($0) } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        guard !argv.dropLast().contains(nil), !envp.dropLast().contains(nil) else { return Self.launchError(ENOMEM) }

        let deadline = ProcessInfo.processInfo.systemUptime + c.timeout
        let (pid, spawnError) = WorktreeProcessUsage.spawn(executable) {
            posix_spawn(&$0, executable, &actions, &attributes, &argv, &envp)
        }
        guard spawnError == 0 else { return Self.launchError(spawnError) }
        if let scope, let gate {
            let permitted = !isCancelled() && scope.register(pid, permit: gate.fileHandleForWriting.fileDescriptor)
            gate.fileHandleForWriting.closeFile()
            gate.fileHandleForReading.closeFile()
            if !permitted {
                kill(-pid, SIGKILL)
                Self.reapInBackground(pid)
                return Self.launchError(ECANCELED)
            }
        }
        output.fileHandleForWriting.closeFile()
        errors.fileHandleForWriting.closeFile()
        return Self.collect(pid, stdout: stdout, stderr: stderr, stdoutLimit: c.stdoutLimit,
                            deadline: deadline, isCancelled: isCancelled, scope: scope)
    }

    private static func collect(_ pid: pid_t, stdout: Int32, stderr: Int32, stdoutLimit: Int, deadline: TimeInterval,
                                isCancelled: () -> Bool, scope: GroupScope?) -> ToolOutput {
        var output = Capture(headLimit: min(max(0, stdoutLimit), 16 * 1024 * 1024)), errors = Capture(headLimit: 0)
        var buffer = [UInt8](repeating: 0, count: 8192)
        var graceDeadline: TimeInterval?
        var timedOut = false

        while true {
            output.drain(stdout, buffer: &buffer)
            errors.drain(stderr, buffer: &buffer)
            let now = ProcessInfo.processInfo.systemUptime
            if let graceDeadline {
                if now >= graceDeadline {
                    kill(-pid, SIGKILL)
                    scope?.forget(pid)
                    reapInBackground(pid)
                    return .init(status: 128 + SIGKILL, stdout: output.text, stderr: errors.text,
                                 timedOut: timedOut, launchFailed: false)
                }
            } else {
                // Check for completion without releasing the process-group ID while a signal may still be needed.
                if output.finished, errors.finished {
                    var info = siginfo_t()
                    let checked = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
                    if checked == 0, info.si_pid == pid {
                        scope?.forget(pid)
                        var status: Int32 = 0
                        var waited: pid_t
                        repeat { waited = waitpid(pid, &status, 0) } while waited == -1 && errno == EINTR
                        let signal = status & 0x7f
                        let code = waited == pid ? (signal == 0 ? (status >> 8) & 0xff : 128 + signal) : -1
                        return .init(status: code, stdout: output.text, stderr: errors.text,
                                     timedOut: false, launchFailed: false, stdoutComplete: output.complete)
                    }
                    if checked != 0, errno != EINTR {
                        scope?.forget(pid)
                        return .init(status: -1, stdout: output.text, stderr: errors.text,
                                     timedOut: false, launchFailed: false)
                    }
                }

                let cancelled = isCancelled()
                if cancelled || now >= deadline {
                    timedOut = !cancelled
                    kill(-pid, SIGTERM)
                    graceDeadline = now + 2
                }
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
    }

    private static func reapInBackground(_ pid: pid_t) {
        DispatchQueue.global(qos: .utility).async {
            var status: Int32 = 0
            while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
        }
    }

    private static func launchError(_ code: Int32) -> ToolOutput {
        .init(status: -1, stdout: "", stderr: String(cString: strerror(code)), timedOut: false, launchFailed: true)
    }

    private struct Capture {
        let headLimit: Int
        private let tailLimit = 64 * 1024
        private var head = Data()
        private var tail = Data()
        private var truncated = false
        private var failed = false
        private(set) var finished = false
        var complete: Bool { finished && !truncated && !failed }

        var text: String {
            var data = head
            if truncated, headLimit > 0 { data.append(contentsOf: "\n…\n".utf8) }
            data.append(tail)
            return String(decoding: data, as: UTF8.self)
        }

        mutating func drain(_ fd: Int32, buffer: inout [UInt8]) {
            guard !finished else { return }
            // Bound work per pass so a writer cannot prevent deadline or cancellation checks.
            for _ in 0..<32 {
                let count = Darwin.read(fd, &buffer, buffer.count)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else {
                    finished = count == 0 || (errno != EAGAIN && errno != EWOULDBLOCK)
                    failed = count < 0 && finished
                    return
                }
                let prefix = min(count, headLimit - head.count)
                head.append(contentsOf: buffer[..<prefix])
                let overflow = max(0, tail.count + count - prefix - tailLimit)
                if overflow > 0 {
                    tail.removeFirst(overflow)
                    truncated = true
                }
                tail.append(contentsOf: buffer[prefix..<count])
            }
        }
    }
}
