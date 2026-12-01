import Darwin
import Foundation

enum DockerProcess {
    static func run(_ path: String, _ arguments: [String], environment: [String: String],
                    timeout: TimeInterval, isCancelled: () -> Bool) throws -> DockerCommandOutput {
        guard !isCancelled() else { throw CancellationError() }

        let output = Pipe()
        let errors = Pipe()
        let stdout = output.fileHandleForReading.fileDescriptor
        let stderr = errors.fileHandleForReading.fileDescriptor
        for fd in [stdout, stderr] {
            guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw DockerCommandError.system(errno) }
        }

        var actions: posix_spawn_file_actions_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
        try check(posix_spawn_file_actions_adddup2(&actions, output.fileHandleForWriting.fileDescriptor, STDOUT_FILENO))
        try check(posix_spawn_file_actions_adddup2(&actions, errors.fileHandleForWriting.fileDescriptor, STDERR_FILENO))

        var attributes: posix_spawnattr_t?
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        try check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)))
        try check(posix_spawnattr_setpgroup(&attributes, 0))

        var argv = ([path] + arguments).map { strdup($0) } + [nil]
        var envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var pid: pid_t = 0
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        try check(posix_spawn(&pid, path, &actions, &attributes, &argv, &envp))
        output.fileHandleForWriting.closeFile()
        errors.fileHandleForWriting.closeFile()

        var status: Int32 = 0
        var standardOutput = Data()
        var standardError = Data()
        while true {
            let cancelled = isCancelled()
            if cancelled || ProcessInfo.processInfo.systemUptime >= deadline {
                // The leader is still ours to reap, so this group ID cannot have been reused.
                Darwin.kill(-pid, SIGKILL)
                let child = pid
                DispatchQueue.global(qos: .utility).async {
                    var ignored: Int32 = 0
                    while waitpid(child, &ignored, 0) == -1 && errno == EINTR {}
                }
                if cancelled { throw CancellationError() }
                throw DockerCommandError.timeout(DockerCommandOutput.summary(String(decoding: standardError, as: UTF8.self)))
            }

            let waited = waitpid(pid, &status, WNOHANG)
            if waited == -1 && errno != EINTR { throw DockerCommandError.system(errno) }
            drain(stdout, into: &standardOutput)
            drain(stderr, into: &standardError)
            if waited == pid { break }
            Thread.sleep(forTimeInterval: 0.01)
        }

        // A descendant may still hold a pipe open. Read available bytes only and return once the leader exits.
        let signal = status & 0x7f
        let code = signal == 0 ? (status >> 8) & 0xff : 128 + signal
        return DockerCommandOutput(status: code, stdout: String(decoding: standardOutput, as: UTF8.self),
                                   stderr: String(decoding: standardError, as: UTF8.self))
    }

    private static func check(_ code: Int32) throws {
        guard code == 0 else { throw DockerCommandError.system(code) }
    }

    private static func drain(_ fd: Int32, into output: inout Data) {
        var buffer = [UInt8](repeating: 0, count: 4096)
        for _ in 0..<16 {
            let count = Darwin.read(fd, &buffer, buffer.count)
            guard count > 0 else { return }
            let remaining = max(0, 32_768 - output.count)
            output.append(contentsOf: buffer.prefix(min(count, remaining)))
        }
    }
}
