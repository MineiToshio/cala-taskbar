import Darwin
import Foundation

struct ClaudeUsageRenewal {
    typealias Credential = UsageService.Credential
    private static let inProcess = NSLock()
    let lockFile: URL
    let diagnostics: Diagnostics

    init(lockFile: URL, diagnostics: Diagnostics = Diagnostics()) {
        self.lockFile = lockFile
        self.diagnostics = diagnostics
    }

    private var deadlineFile: URL { lockFile.appendingPathExtension("deadline") }

    final class Diagnostics: @unchecked Sendable {
        enum Stage: String {
            case renewal = "claude renew"
            case fetch = "usage: claude fetch"
        }

        private let lock = NSLock()
        private var lastSkip: [Stage: String] = [:]

        func reportSkip(_ reason: String, for stage: Stage, report: (String) -> Void) {
            let changed = lock.withLock {
                guard lastSkip[stage] != reason else { return false }
                lastSkip[stage] = reason
                return true
            }
            if changed { report("\(stage.rawValue) skipped=\(reason)") }
        }

        func clearSkip(for stage: Stage) {
            lock.withLock { lastSkip[stage] = nil }
        }
    }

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
        func skip(_ reason: String, retaining credential: Credential?? = nil) -> Credential?? {
            diagnostics.reportSkip(reason, for: .renewal, report: report)
            return credential
        }
        guard Self.inProcess.try() else { return skip("in-process-busy") }
        defer { Self.inProcess.unlock() }
        try? FileManager.default.createDirectory(at: lockFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(lockFile.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return skip("lock-unavailable") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return skip("invalid-lock-file") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return skip("lock-not-acquired") }
        // Release any inherited duplicates in descendants only after the child and reread finish.
        defer { flock(fd, LOCK_UN) }
        guard mayLaunch() else { return skip("wake-or-service-gate") }
        if let reason = attemptBlockReason(at: now()) { return skip(reason) }
        // Recheck under the lock in case another CLI renewed or removed the credential.
        let current: Credential?
        do { current = try read() } catch { return skip("credential-read-failed") }
        guard let current else { return skip("credential-missing", retaining: .some(nil)) }
        guard current.needsRenewal(at: now()) else { return skip("renewal-unneeded", retaining: .some(current)) }
        guard let installation = resolve() else { return skip("installation-unrecognized", retaining: .some(current)) }
        guard let executable = installation.renewalExecutable else {
            return skip("executable-ineligible version=\(installation.version)", retaining: .some(current))
        }
        guard mayLaunch() else { return skip("wake-or-service-gate", retaining: .some(current)) }
        let started = now()
        // Reserve the failure interval before launch so it also applies if Cala exits mid-attempt.
        guard saveDeadline(started.addingTimeInterval(7_200)) else {
            return skip("deadline-write-failed", retaining: .some(current))
        }
        defer { diagnostics.clearSkip(for: .renewal) }
        let status = launch(executable, fd, current.keychainService)
        let updated: Credential?
        do { updated = try reread() }
        catch {
            _ = saveDeadline(now().addingTimeInterval(7_200))
            report("claude renew status=\(status) version=\(installation.version) renewed=false reread=failed")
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

    private func attemptBlockReason(at now: Date) -> String? {
        do {
            let fd = open(deadlineFile.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return errno == ENOENT ? nil : "deadline-unreadable" }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 64,
                  let data = try handle.read(upToCount: 65) else { return "deadline-unreadable" }
            let deadline = try JSONDecoder().decode(Double.self, from: data)
            return deadline <= now.timeIntervalSince1970 ? nil : "backoff"
        } catch { return "deadline-unreadable" }
    }

    private func saveDeadline(_ date: Date) -> Bool {
        do {
            let data = try JSONEncoder().encode(date.timeIntervalSince1970)
            try data.write(to: deadlineFile, options: .atomic)
            return true
        } catch { return false }
    }
}
