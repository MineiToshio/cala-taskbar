import Darwin
import Foundation

struct ClaudeUsageRenewal {
    typealias Credential = UsageService.Credential
    private static let inProcess = NSLock()
    let lockFile: URL

    private var deadlineFile: URL { lockFile.appendingPathExtension("deadline") }

    // Update directly from power notifications even when the service queue is busy reading Keychain.
    final class WakeGate {
        private let lock = NSLock()
        private var earliest = TimeInterval.infinity

        func powerChanged(asleep: Bool, uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
            lock.withLock { earliest = asleep ? .infinity : uptime + 60 }
        }

        func allowsLaunch(uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
            lock.withLock { uptime >= earliest }
        }
    }

    // Readers keep their last state if another Cala instance is writing the credential.
    func read(_ credential: () throws -> Credential?) -> Credential?? {
        try? FileManager.default.createDirectory(at: lockFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(lockFile.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        guard flock(fd, LOCK_SH | LOCK_NB) == 0 else { return nil }
        do { return .some(try credential()) } catch { return nil }
    }

    // An outer nil leaves the caller's credential unchanged. An inner nil reports a logout.
    func renew(read: () throws -> Credential?, reread: () throws -> Credential?, resolve: () -> UsageService.ClaudeInstallation?,
               mayLaunch: () -> Bool, launch: (String, Int32, String?) -> Int32, now: () -> Date = Date.init,
               report: (String) -> Void = log) -> Credential?? {
        guard Self.inProcess.try() else { return nil }
        defer { Self.inProcess.unlock() }
        try? FileManager.default.createDirectory(at: lockFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(lockFile.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, flock(fd, LOCK_EX | LOCK_NB) == 0,
              mayLaunch(), canAttempt(at: now()) else { return nil }
        // Release any inherited duplicates in descendants only after the child and reread finish.
        defer { flock(fd, LOCK_UN) }
        // Recheck under the lock in case another CLI renewed or removed the credential.
        let current: Credential?
        do { current = try read() } catch { return nil }
        guard let current, current.needsRenewal(at: now()), let installation = resolve(),
              let executable = installation.renewalExecutable, mayLaunch() else { return .some(current) }
        let started = now()
        // Reserve the failure interval before launch so it also applies if Cala exits mid-attempt.
        guard saveDeadline(started.addingTimeInterval(7_200)) else { return .some(current) }
        let status = launch(executable, fd, current.keychainService)
        let updated: Credential?
        do { updated = try reread() }
        catch {
            _ = saveDeadline(now().addingTimeInterval(7_200))
            report("claude renew status=\(status) version=\(installation.version) renewed=false")
            return nil
        }
        let finished = now()
        let renewed = updated.map {
            $0.stamp != current.stamp && $0.expiresAt.map { $0 / 1_000 > finished.timeIntervalSince1970 } == true
        } ?? false
        let deadline = renewed && status == 0 ? started.addingTimeInterval(1_800) : finished.addingTimeInterval(7_200)
        _ = saveDeadline(deadline)
        report("claude renew status=\(status) version=\(installation.version) renewed=\(renewed)")
        return .some(updated)
    }

    private func canAttempt(at now: Date) -> Bool {
        do {
            let fd = open(deadlineFile.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return errno == ENOENT }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 64,
                  let data = try handle.read(upToCount: 65) else { return false }
            let deadline = try JSONDecoder().decode(Double.self, from: data)
            return deadline <= now.timeIntervalSince1970
        } catch { return false }
    }

    private func saveDeadline(_ date: Date) -> Bool {
        do {
            let data = try JSONEncoder().encode(date.timeIntervalSince1970)
            try data.write(to: deadlineFile, options: .atomic)
            return true
        } catch { return false }
    }
}
