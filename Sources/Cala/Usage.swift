import AppKit
import Foundation
import Combine
import CoreServices
import CryptoKit
import Darwin

struct UsageState: Identifiable {
    var provider: UsageProvider
    var id: String { provider.rawValue }
    var enabled = true
    var signedIn = false
    var didDetectSession = false
    var detection = tx("Checking…", "Comprobando…")
    var reading: UsageReading?
    var windowObservations: [String: UsageWindowObservation] = [:]
    var error: String?
    var plan: String?
    var fetching = false
    var cooldownUntil: Date?
    var resets = UsageResetState()
    var available: Bool { enabled && signedIn }

    mutating func setClaudeSession(signedIn: Bool, plan: String?, detection: String) {
        if self.signedIn != signedIn || !signedIn { error = nil }
        self.signedIn = signedIn
        self.plan = plan
        self.detection = detection
        didDetectSession = true
        if !signedIn { clearReading() }
    }

    mutating func setClaudeCredentialPresent(_ present: Bool, plan: String? = nil) {
        setClaudeSession(signedIn: present, plan: plan,
                         detection: UsageService.connectionMessage(for: .claude, connected: present))
    }

    mutating func clearReading() {
        reading = nil
        windowObservations.removeAll()
    }

    func allowsProviderRequests(at now: Date) -> Bool {
        available && (cooldownUntil ?? .distantPast) <= now
    }

    mutating func applyRateLimit(retryAfter: TimeInterval, previousFailures: Int, at now: Date) {
        let backoff = min(1800, 60 * pow(2, Double(min(previousFailures, 5))))
        let deadline = now.addingTimeInterval(max(backoff, retryAfter))
        cooldownUntil = max(cooldownUntil ?? .distantPast, deadline)
    }

    var orderedWindows: [UsageWindow] {
        (reading?.windows ?? []).enumerated().sorted { a, b in
            let lhs = a.element.presentationOrder, rhs = b.element.presentationOrder
            if lhs.0 != rhs.0 { return lhs.0 < rhs.0 }
            if lhs.1 != rhs.1 { return lhs.1 < rhs.1 }
            return a.offset < b.offset
        }.map(\.element)
    }
    func remaining(_ now: Date) -> Int? {
        guard available, let first = orderedWindows.first else { return nil }
        return Int((100 - first.effectiveUsed(now)).rounded())
    }

    mutating func acceptReading(_ reading: UsageReading, original: UsageReading?) {
        let observed = original ?? reading
        var observations = UsageWindowObservation.capture(observed, provider: provider)
        if original != nil {
            for window in reading.windows where observations[window.id] == nil {
                observations[window.id] = observation(for: window)
            }
        }
        self.reading = reading
        windowObservations = observations
    }

    func observation(for window: UsageWindow) -> UsageWindowObservation? {
        guard reading != nil else { return nil }
        return windowObservations[window.id] ?? .cached(window)
    }
}

// Subprocess gateway, called only off-main.
enum UsageProcess {
    struct Result { var data: Data; var status: Int32; var timedOut: Bool }
    struct RPC {
        let method: String
        let params: [String: Any]
        var followUp: (([String: Any]) -> RPC?)? = nil
    }
    static func readClaudeKeychain(service: String, account: String, cancel: ModuleCancellation) -> Result {
        run("/usr/bin/security", ["find-generic-password", "-s", service, "-a", account, "-w"], timeout: 3, cancel: cancel)
    }

    static func codexRPC(_ executable: String, request: RPC, timeout: TimeInterval,
                         environment: [String: String], cancel: ModuleCancellation) -> Result {
        run(executable, ["app-server"], timeout: timeout, environment: environment, rpc: request, cancel: cancel)
    }

    static func codexSchema(_ executable: String, directory: URL,
                            environment: [String: String], cancel: ModuleCancellation) -> Result {
        run(executable, ["app-server", "generate-json-schema", "--out", directory.path],
            timeout: 5, environment: environment, cancel: cancel)
    }

    static func renewClaudeCredential(executable: String, environment: [String: String], lockFD: Int32,
                                      uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                                      mayLaunch: () -> Bool) -> Int32 {
        guard executable.hasPrefix("/"), !executable.utf8.contains(0), lockFD > STDERR_FILENO,
              environment["CLAUDE_CODE_OAUTH_TOKEN"] == nil, environment["ANTHROPIC_API_KEY"] == nil else { return -1 }
        // Use macOS's per-user temporary directory, independent of the launching project's TMPDIR.
        var base = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &base, base.count)
        guard length > 1, length <= base.count else { return -1 }
        let cwd = URL(fileURLWithPath: String(cString: base)).appendingPathComponent("cala-renew-\(UUID())")
        guard mkdir(cwd.path, 0o700) == 0 else { return -1 }
        defer { try? FileManager.default.removeItem(at: cwd) }

        var actions: posix_spawn_file_actions_t?, attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return -1 }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { return -1 }
        defer { posix_spawnattr_destroy(&attributes) }
        let chdirError: Int32
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) { chdirError = posix_spawn_file_actions_addchdir(&actions, cwd.path) }
        else { chdirError = posix_spawn_file_actions_addchdir_np(&actions, cwd.path) }
        #else
        chdirError = posix_spawn_file_actions_addchdir_np(&actions, cwd.path)
        #endif
        // Cala ignores SIGTERM itself. Restore the default and isolate the child's process group.
        var defaults = sigset_t(), mask = sigset_t()
        sigemptyset(&defaults)
        sigaddset(&defaults, SIGTERM)
        sigemptyset(&mask)
        let flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        guard chdirError == 0,
              posix_spawnattr_setflags(&attributes, Int16(flags)) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0,
              posix_spawnattr_setsigdefault(&attributes, &defaults) == 0,
              posix_spawnattr_setsigmask(&attributes, &mask) == 0,
              posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0,
              // Share the open file description so an unexpected Cala exit needn't drop the lock.
              posix_spawn_file_actions_adddup2(&actions, lockFD, lockFD == 3 ? 4 : 3) == 0 else { return -1 }
        let arguments = [executable, "-p", "ok", "--model", "haiku", "--max-turns", "1", "--tools", ""]
        var argv = arguments.map { strdup($0) } + [nil]
        var envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        var pid: pid_t = 0
        guard !argv.dropLast().contains(nil), !envp.dropLast().contains(nil), mayLaunch(),
              posix_spawn(&pid, executable, &actions, &attributes, &argv, &envp) == 0 else { return -1 }

        let started = uptime()
        var status: Int32 = 0, attemptedTerm = false, sentTerm = false
        while true {
            let result = waitpid(pid, &status, attemptedTerm ? 0 : WNOHANG)
            if result == -1 && errno == EINTR { continue }
            guard result >= 0 else { return -1 }
            if result == pid {
                if sentTerm { return 124 }
                let signal = status & 0x7f
                return signal == 0 ? (status >> 8) & 0xff : 128 + signal
            }
            // Only this thread reaps pid. Keep waiting, even if the one SIGTERM is ignored.
            if uptime() - started >= 180 {
                attemptedTerm = true
                sentTerm = kill(pid, SIGTERM) == 0
            } else { Thread.sleep(forTimeInterval: 0.25) }
        }
    }

    // Bounded stdout reader for Keychain and Codex. Reaps even children that ignore SIGTERM.
    private static func run(_ executable: String, _ args: [String], timeout: TimeInterval,
                    environment: [String: String]? = nil, rpc: RPC? = nil, cancel: ModuleCancellation? = nil) -> Result {
        guard cancel?.isCancelled != true else { return Result(data: Data(), status: -1, timedOut: false) }
        let p = Process(), output = Pipe(), input = Pipe()
        p.executableURL = URL(fileURLWithPath: executable); p.arguments = args
        p.environment = environment
        p.standardOutput = output; p.standardError = FileHandle.nullDevice
        p.standardInput = rpc == nil ? FileHandle.nullDevice : input
        guard (try? p.run()) != nil else { return Result(data: Data(), status: -1, timedOut: false) }
        let fd = output.fileHandleForReading.fileDescriptor
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        func send(_ object: [String: Any]) {
            if let data = try? JSONSerialization.data(withJSONObject: object) {
                try? input.fileHandleForWriting.write(contentsOf: data + Data([10]))
            }
        }
        if rpc != nil { send(["id": 1, "method": "initialize", "params": ["clientInfo": ["name": "cala", "title": "Cala", "version": "1.0"]]]) }
        var data = Data(), pending = Data(), reply = Data()
        var currentRequest = rpc, requestID = 1
        let deadline = Date().addingTimeInterval(timeout)
        var complete = false
        while Date() < deadline && !complete && cancel?.isCancelled != true {
            var buffer = [UInt8](repeating: 0, count: 8192)
            let n = read(fd, &buffer, buffer.count)
            if n > 0 {
                let chunk = Data(buffer.prefix(n))
                if rpc != nil {
                    pending.append(chunk)
                    while let end = pending.firstIndex(of: 10) {
                        let line = Data(pending[..<end]); pending.removeSubrange(...end)
                        guard let obj = UsageJSON.object(line), obj["id"] as? Int == requestID,
                              cancel?.isCancelled != true else { continue }
                        if requestID == 1 {
                            guard obj["result"] is [String: Any] else { complete = true; break }
                            send(["method": "initialized"])
                        } else {
                            currentRequest = currentRequest?.followUp?(obj)
                        }
                        guard let request = currentRequest else {
                            reply = line
                            complete = true
                            break
                        }
                        guard cancel?.isCancelled != true, Date() < deadline else {
                            complete = true
                            break
                        }
                        requestID += 1
                        send(["id": requestID, "method": request.method, "params": request.params])
                    }
                    if pending.count > 1_048_576 { break }
                } else {
                    data.append(chunk)
                    if data.count > 1_048_576 { break }
                }
            } else if n == 0 { break }
            else if errno != EAGAIN && errno != EINTR { break }
            else { Thread.sleep(forTimeInterval: 0.01) }
        }
        let timedOut = Date() >= deadline && !complete
        if rpc == nil && !timedOut && p.isRunning {
            let exitDeadline = Date().addingTimeInterval(0.1)
            while p.isRunning && Date() < exitDeadline { Thread.sleep(forTimeInterval: 0.005) }
        }
        if p.isRunning {
            p.terminate()
            let grace = Date().addingTimeInterval(0.25)
            while p.isRunning && Date() < grace { Thread.sleep(forTimeInterval: 0.01) }
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        }
        p.waitUntilExit()
        try? input.fileHandleForWriting.close(); try? output.fileHandleForReading.close()
        return Result(data: rpc == nil ? data : reply, status: p.terminationStatus, timedOut: timedOut)
    }
}

enum UsageCredentials {
    static func profilePath(_ value: String, home: URL) -> String {
        let expanded = (value as NSString).expandingTildeInPath
        let base = URL(fileURLWithPath: home.path, isDirectory: true)
        return URL(fileURLWithPath: expanded, relativeTo: base).standardizedFileURL.path
            .precomposedStringWithCanonicalMapping
    }

    static func fingerprint(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    static func accounts(_ user: String) -> [String] {
        let valid = !user.isEmpty && user.range(of: "^[a-zA-Z0-9._-]+$", options: .regularExpression) != nil
        return valid && user != "claude-code-user" ? [user, "claude-code-user"] : ["claude-code-user"]
    }
    static func services(custom: String, rawEnvironment: String?, secure: String?, directory: String, defaultDirectory: String) -> [String] {
        let base = "Claude Code-credentials"
        var candidates: [String] = []
        func add(_ value: String) { if !candidates.contains(value) { candidates.append(value) } }
        func hashed(_ value: String) -> String { base + "-" + fingerprint(value.precomposedStringWithCanonicalMapping).prefix(8) }
        let custom = custom.trimmingCharacters(in: .whitespacesAndNewlines)
        let isDefault = directory.precomposedStringWithCanonicalMapping == defaultDirectory.precomposedStringWithCanonicalMapping
        let home = URL(fileURLWithPath: defaultDirectory).deletingLastPathComponent()
        let inheritedDirectory = rawEnvironment.flatMap { $0.isEmpty ? nil : profilePath($0, home: home) }
        if !custom.isEmpty && inheritedDirectory != directory {
            if isDefault { return [base] }
            add(hashed(custom)); add(hashed(directory))
        } else if let secure, !secure.isEmpty {
            add(hashed(secure)); add(hashed((secure as NSString).standardizingPath))
        } else if let rawEnvironment, !rawEnvironment.isEmpty {
            add(hashed(rawEnvironment)); add(hashed(directory))
        }
        let nothingExplicit = custom.isEmpty && (rawEnvironment ?? "").isEmpty && (secure ?? "").isEmpty
        if isDefault || nothingExplicit { add(base) }
        return candidates
    }
}

// Deny redirects for both bearer-authenticated HTTP integrations.
final class UsageNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

// FSEvents watches trees without opening a descriptor per session directory. Queue confined.
final class UsageWatcher {
    private static let failureLock = NSLock()
    private static var startFailureLogged = false
    private static func reportStartFailure() {
        failureLock.lock()
        let shouldLog = !startFailureLogged
        startFailureLogged = true
        failureLock.unlock()
        if shouldLog { log("usage: FSEvents failed to start; local Codex session events unavailable") }
    }
    static func resolvedPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }
    private var stream: FSEventStreamRef?
    private let changed: ([String], [FSEventStreamEventFlags]) -> Void
    init(paths: [String], queue: DispatchQueue, changed: @escaping ([String], [FSEventStreamEventFlags]) -> Void) {
        self.changed = changed
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        stream = FSEventStreamCreate(nil, { _, info, count, paths, flags, _ in
            guard let info else { return }
            let events = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String] ?? []
            Unmanaged<UsageWatcher>.fromOpaque(info).takeUnretainedValue().changed(events, Array(UnsafeBufferPointer(start: flags, count: count)))
        }, &context, paths as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1,
        FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagUseCFTypes))
        if let stream {
            FSEventStreamSetDispatchQueue(stream, queue)
            if !FSEventStreamStart(stream) { Self.reportStartFailure() }
        }
    }
    deinit { if let stream { FSEventStreamStop(stream); FSEventStreamInvalidate(stream); FSEventStreamRelease(stream) } }
}

// Watch the exact Claude file descriptor, rearming after atomic replacement. A missing
// file is retried by cheap maintenance checks, without subscribing to the support directory.
final class UsageFileWatcher {
    private let path: String
    private let queue: DispatchQueue
    private let changed: () -> Void
    private let descriptors: DispatchGroup
    private var source: DispatchSourceFileSystemObject?
    init(path: String, queue: DispatchQueue, descriptors: DispatchGroup, changed: @escaping () -> Void) {
        self.path = path; self.queue = queue; self.descriptors = descriptors; self.changed = changed
        refresh()
    }
    func refresh(notify: Bool = true) {
        guard source == nil else { return }
        let fd = open(path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return }
        let watcher = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .delete, .rename, .revoke], queue: queue)
        source = watcher
        descriptors.enter()
        watcher.setCancelHandler { [descriptors] in
            close(fd)
            descriptors.leave()
        }
        watcher.setEventHandler { [weak self] in
            guard let self, let source = self.source else { return }
            if !source.data.intersection([.delete, .rename, .revoke]).isEmpty {
                source.cancel(); self.source = nil; self.refresh(notify: false)
            }
            self.changed()
        }
        watcher.resume()
        if notify { changed() }
    }
    deinit { source?.cancel() }
}

enum UsageQuotaEvent {
    case observations([QuotaObservation])
    /// The provider's earlier readings no longer continue, or every provider's when nil (sleep, wake, stop).
    case discontinuity(UsageProvider?)
    case importUpdated
}

final class UsageService: ObservableObject {
    static let shared = UsageService()
    @Published private(set) var providers = UsageProvider.allCases.map { UsageState(provider: $0) }
    @Published private(set) var statusLineMessage = ""
    private let queue = DispatchQueue(label: "local.cala.usage", qos: .utility)
    // Keep resource teardown independent of credential subprocesses and file reads on the service queue.
    private let resourceQueue = DispatchQueue(label: "local.cala.usage.resources", qos: .utility)
    private let fileDescriptors = DispatchGroup()
    private static let finalWrites = DispatchGroup()
    private var states = UsageProvider.allCases.map { UsageState(provider: $0) }
    private var config = Config()
    private var subscription: AnyCancellable?
    // Accessed only on resourceQueue.
    private var timer: DispatchSourceTimer?
    private var codexWatcher: UsageWatcher?
    private var watchedCodexPath: String?
    private var recentCodexRollouts: [URL]?
    private var codexCreators: [URL: CodexCreator] = [:]
    private var claudeWatcher: UsageFileWatcher?
    private let environment = ProcessInfo.processInfo.environment
    private var hasLoadedCache = false
    private var claudeDir = "", codexHome = "", executable: String?
    private var services = ["Claude Code-credentials"]
    private var lastDetection = Date.distantPast
    private var nextPeriodic = Date.distantPast
    private var failures: [UsageProvider: Int] = [:]
    private var errorCounts: [UsageProvider: Int] = [:]
    private var retryNotBefore: [UsageProvider: Date] = [:]
    private var blockedClaudeStamp: CredentialStamp?
    private var knownClaudeStamp: CredentialStamp?
    private var pendingClaudeCache: Cache?
    private var knownCodexCredential: String?
    private var rejectedCodexCredential: String?
    private var lastCredentialCheck = Date.distantPast
    private var claudeLocalSince = Date.distantPast
    static let credentialCheckInterval: TimeInterval = 15
    private var lastAttempt: [UsageProvider: Date] = [:]
    private var consumedResets = Set<String>()
    private var visible = false
    // These two are accessed only by the main-thread visibility hook.
    private var mainVisible = false, mainAlwaysVisible = false
    private var mainRun: ModuleCancellation?
    private var run: ModuleCancellation? // service queue only
    private var generations: [UsageProvider: Int] = [:]
    private var active = Set<UsageProvider>()
    private var pendingResetRefreshes: [UsageProvider: UsageResetRefresh] = [:]
    private var codexResetRPC: (path: String, supported: Bool)?
    private var consumingCodexReset = false
    private let codexResetAttempts = CodexResetAttempts(file: AppPaths.supportDirectory.appendingPathComponent("usage-codex-reset-attempts.json"))
    private var refreshAfterDetection = false
    private let support = AppPaths.supportDirectory
    private let claudeRenewal = ClaudeUsageRenewal(lockFile: AppPaths.supportDirectory.appendingPathComponent("claude-renew.lock"))
    private let quotaHistory = UsageQuotaHistory(directory: AppPaths.supportDirectory.appendingPathComponent("usage-forecast-v1"),
                                                report: { log($0) })
    private var quotaLogins: [UsageProvider: QuotaLogin] = [:]
    private var quotaAccounts: [UsageProvider: QuotaAccount] = [:]
    private var quotaLocalSince: [UsageProvider: Date] = [:]
    private var quotaWakeObservers: [NSObjectProtocol] = []
    private var asleep = false
    private var lastQuotaWake = Date.distantPast
    private let claudeWake = ClaudeUsageRenewal.WakeGate()
    private var quotaEpoch = 0
    private var quotaContext: [UsageProvider: Set<QuotaSeries>] = [:]
    private struct BackfillJob {
        let key: QuotaImportKey
        let cancel: ModuleCancellation
        let scanner: UsageCodexBackfill
    }
    private var backfill: BackfillJob?
    private let importPlanner = UsageCodexImportPlanner()
    private var reattributing = false
    private let quotaFeed = PassthroughSubject<UsageQuotaEvent, Never>()
    var quotaEvents: AnyPublisher<UsageQuotaEvent, Never> { quotaFeed.eraseToAnyPublisher() }

    /// The next wave can take an immutable history snapshot from its forecast worker.
    func quotaHistorySnapshot() -> QuotaHistorySnapshot { quotaHistory.snapshot() }

    private func index(_ p: UsageProvider) -> Int { p == .claude ? 0 : 1 }
    private func publish() {
        let copy = states
        let run = run
        DispatchQueue.main.async {
            guard let run, self.mainRun === run else { return }
            self.providers = copy
        }
    }

    private func message(_ message: String) {
        let run = run
        DispatchQueue.main.async {
            guard self.mainRun === run else { return }
            self.statusLineMessage = message
        }
    }

    func start(store: ConfigStore, visible: Bool) {
        guard mainRun == nil else { return }
        let run = ModuleCancellation()
        mainRun = run
        claudeWake.powerChanged(asleep: false)
        let workspace = NSWorkspace.shared.notificationCenter
        quotaWakeObservers = [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification].map { name in
            workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.workspacePowerChanged(asleep: name == NSWorkspace.willSleepNotification, run: run)
            }
        }
        let alwaysVisible = !store.config.autoHide
        mainVisible = visible; mainAlwaysVisible = alwaysVisible
        resourceQueue.sync {
            let timer = DispatchSource.makeTimerSource(queue: resourceQueue)
            timer.schedule(deadline: .now() + 5, repeating: 5)
            timer.setEventHandler { [weak self] in
                self?.queue.async { [weak self] in
                    guard !run.isCancelled else { return }
                    self?.maintenance()
                }
            }
            self.timer = timer; timer.resume()
        }
        queue.async {
            guard !run.isCancelled else { return }
            self.run = run
            self.asleep = false
            self.visible = visible
            self.lastDetection = .distantPast
        }
        subscription = store.$config.removeDuplicates().sink { [weak self] config in
            self?.queue.async {
                guard !run.isCancelled else { return }
                self?.configure(config)
            }
        }
    }

    static func waitForFinalWrites(timeout: DispatchTime) {
        _ = finalWrites.wait(timeout: timeout)
        UsagePace.waitForFinalWrite(timeout: timeout)
    }

    func stop() {
        guard let run = mainRun else { return }
        mainRun = nil
        run.cancel()
        for observer in quotaWakeObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        quotaWakeObservers.removeAll()
        let stoppedAt = Date()
        // Order the final flush after this run's service work and before a subsequent start.
        Self.finalWrites.enter()
        queue.async {
            defer { Self.finalWrites.leave() }
            self.quotaHistory.breakCoverage(at: stoppedAt, allowsQuiet: true, flush: true)
            // Hidden item or tray off: an unwritable history folder no longer keeps a 60 s retry alive.
            self.quotaHistory.cancelScheduledFlush()
            guard self.run === run else { return }
            self.run = nil
            self.cancelBackfill()
            self.visible = false
            self.nextPeriodic = .distantPast
            for provider in self.active {
                self.lastAttempt[provider] = nil
                self.states[self.index(provider)].fetching = false
            }
            self.active.removeAll()
            self.pendingResetRefreshes.removeAll()
            for p in UsageProvider.allCases { self.clearResetState(p) }
        }
        quotaFeed.send(.discontinuity(nil))
        subscription?.cancel()
        subscription = nil
        resourceQueue.sync {
            timer?.cancel()
            timer = nil
            codexWatcher = nil
            watchedCodexPath = nil
            claudeWatcher = nil
        }
        fileDescriptors.wait()
        mainVisible = false; mainAlwaysVisible = false
        providers = providers.map { provider in
            var provider = provider
            provider.fetching = false
            provider.didDetectSession = false
            provider.resets = UsageResetState()
            return provider
        }
    }
    func setStatusLineEnabled(_ enabled: Bool, store: ConfigStore) {
        store.config.usageClaudeStatusLine = enabled
        // Also queue removal explicitly: stopping the tray can cancel an update queued by the live subscription.
        if !enabled {
            let config = store.config
            queue.async { self.reconcileDisabledStatusLine(config: config) }
        }
    }

    /// Finishes an interrupted opt-out even if the tray stays off after relaunch.
    func finishStatusLineCleanup(config: Config) {
        guard config.usageClaudeStatusLine == false else { return }
        queue.async { self.reconcileDisabledStatusLine(config: config) }
    }

    /// Complete cleanup before the uninstaller removes the script or the recorded directory.
    func removeStatusLineNow(config: Config) throws {
        try queue.sync {
            let installationExpected = config.usageClaudeStatusLine == true || statusLine.hasInstallationEvidence
            _ = try statusLine.reconcile(enabled: false, directory: statusLineDirectory(config),
                                         previousDirectory: previousStatusLineDirectory,
                                         requireReadableCandidates: installationExpected)
        }
        stop()
    }

    private func statusLineDirectory(_ config: Config) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return folder(config.usageClaudeConfigDir, "CLAUDE_CONFIG_DIR",
                      home + "/.claude")
    }

    private func reconcileDisabledStatusLine(config: Config) {
        reconcileStatusLine(preference: config.usageClaudeStatusLine, directory: statusLineDirectory(config))
    }

    func settingsOpened() {
        guard let run = mainRun else { return }
        queue.async {
            guard !run.isCancelled else { return }
            self.detect(force: true); self.publish()
        }
    }

    // Settings can check local logins even when the tray's usage service is paused.
    func pausedProviderDetection(config: Config) async -> [UsageProvider: String] {
        let cancel = ModuleCancellation()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                enqueuePausedProviderDetection(config: config, cancel: cancel, continuation: continuation)
            }
        } onCancel: {
            cancel.cancel()
        }
    }

    private func enqueuePausedProviderDetection(config: Config, cancel: ModuleCancellation,
                                                continuation: CheckedContinuation<[UsageProvider: String], Never>) {
        queue.async { continuation.resume(returning: self.pausedProviderDetection(config: config, cancel: cancel)) }
    }

    private func pausedProviderDetection(config: Config, cancel: ModuleCancellation) -> [UsageProvider: String] {
        let running = run?.isCancelled == false
        let checkClaude = !running || !config.usageEnabled || !config.usageClaudeEnabled
        let checkCodex = !running || !config.usageEnabled || !config.usageCodexEnabled
        guard !cancel.isCancelled, checkClaude || checkCodex else { return [:] }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var detection: [UsageProvider: String] = [:]
        if checkClaude {
            let directory = folder(config.usageClaudeConfigDir, "CLAUDE_CONFIG_DIR", home + "/.claude")
            let services = Self.claudeServices(config: config, directory: directory, home: home, environment: environment)
            if let credential = claudeRenewal.read({ try Self.readClaudeCredential(directory: directory, services: services, cancel: cancel) }) {
                detection[.claude] = Self.connectionMessage(for: .claude, connected: credential != nil)
            }
        }
        if checkCodex {
            let directory = folder(config.usageCodexHome, "CODEX_HOME", home + "/.codex")
            let credential = Self.codexCredentialFingerprint(home: directory)
            detection[.codex] = Self.connectionMessage(for: .codex, connected: credential != nil
                                                       && (directory != codexHome || credential != rejectedCodexCredential))
        }
        return detection
    }

    func refresh(_ provider: UsageProvider? = nil, force: Bool = false) {
        guard let run = mainRun else { Self.logFetchSkip(provider, reason: "service-inactive"); return }
        queue.async {
            guard !run.isCancelled else { Self.logFetchSkip(provider, reason: "cancelled"); return }
            guard !self.asleep else { Self.logFetchSkip(provider, reason: "asleep"); return }
            if provider == nil && !force && Date().timeIntervalSince(self.lastQuotaWake) < 1 {
                Self.logFetchSkip(provider, reason: "just-woke")
                return
            }
            let previousCheck = self.lastCredentialCheck
            self.detect(force: false)
            if provider != .codex, self.states[0].enabled,
               (force && self.lastCredentialCheck == previousCheck
                || Date().timeIntervalSince(self.lastCredentialCheck) >= Self.credentialCheckInterval) {
                self.detectClaudeSession(run: run)
                self.publish()
            }
            for p in provider.map({ [$0] }) ?? UsageProvider.allCases { self.fetch(p, force: force) }
        }
    }
    func refreshResets(_ provider: UsageProvider? = nil, retry: Bool = false) {
        guard let run = mainRun else { return }
        queue.async {
            guard !run.isCancelled, !self.asleep else { return }
            self.detect(force: false)
            for p in provider.map({ [$0] }) ?? UsageProvider.allCases {
                self.fetch(p, force: false, resets: retry ? .retry : .opened)
            }
        }
    }
    func visibility(visible: Bool, alwaysVisible: Bool) {
        guard let run = mainRun, mainVisible != visible || mainAlwaysVisible != alwaysVisible else { return }
        let revealed = visible && !mainVisible
        mainVisible = visible; mainAlwaysVisible = alwaysVisible
        queue.async {
            guard !run.isCancelled else { return }
            self.visible = visible
            if revealed { for p in UsageProvider.allCases { self.fetch(p, force: false) } }
        }
    }
    private func configure(_ new: Config) {
        guard let run, !run.isCancelled else { return }
        let first = !hasLoadedCache
        let reconcileIntegration = lastDetection == .distantPast
            || new.usageClaudeStatusLine != config.usageClaudeStatusLine
            || new.usageClaudeConfigDir != config.usageClaudeConfigDir
        if lastDetection != .distantPast && hasLoadedCache && new.usageEnabled == config.usageEnabled && new.usageClaudeEnabled == config.usageClaudeEnabled && new.usageCodexEnabled == config.usageCodexEnabled && new.usageClaudeConfigDir == config.usageClaudeConfigDir && new.usageCodexHome == config.usageCodexHome && new.usageClaudeStatusLine == config.usageClaudeStatusLine {
            config = new; return
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let changedProviders = UsageProvider.allCases.filter {
            $0 == .claude ? folder(new.usageClaudeConfigDir, "CLAUDE_CONFIG_DIR", home + "/.claude") != claudeDir : folder(new.usageCodexHome, "CODEX_HOME", home + "/.codex") != codexHome
        }
        let enabled = new.usageEnabled && (!config.usageEnabled || (new.usageClaudeEnabled && !config.usageClaudeEnabled) || (new.usageCodexEnabled && !config.usageCodexEnabled))
        config = new
        if first {
            loadCache()
            hasLoadedCache = true
            refreshAfterDetection = true
        }
        if !first && !changedProviders.isEmpty {
            for p in changedProviders {
                if let old = quotaLogins.removeValue(forKey: p) { quotaHistory.deactivate(old, at: Date()) }
                quotaLocalSince[p] = Date()
                quotaContext[p] = nil
                if p == .codex { cancelBackfill(); recentCodexRollouts = nil; codexCreators.removeAll() }
                let i = index(p), cooldown = states[index(p)].cooldownUntil
                generations[p] = (generations[p] ?? 0) + 1
                clearResetState(p)
                states[i] = UsageState(provider: p)
                states[i].cooldownUntil = cooldown
                states[i].fetching = active.contains(p)
                errorCounts[p] = 0; retryNotBefore[p] = nil
                if p == .claude { pendingClaudeCache = nil; blockedClaudeStamp = nil; knownClaudeStamp = nil; claudeLocalSince = Date() }
                else { knownCodexCredential = nil; rejectedCodexCredential = nil }
            }
            consumedResets.removeAll()
            refreshAfterDetection = true
        }
        if reconcileIntegration {
            let directory = folder(config.usageClaudeConfigDir, "CLAUDE_CONFIG_DIR", home + "/.claude")
            reconcileStatusLine(preference: config.usageClaudeStatusLine, directory: directory)
        }
        guard !run.isCancelled else { return }
        detect(force: true)
        guard !run.isCancelled else { return }
        if enabled || refreshAfterDetection {
            refreshAfterDetection = false
            if visible || !config.autoHide { for p in UsageProvider.allCases { fetch(p, force: false) } }
        }
        publish()
    }
    private func folder(_ custom: String, _ env: String, _ fallback: String) -> String {
        let raw = custom.trimmingCharacters(in: .whitespacesAndNewlines)
        let chosen = raw.isEmpty ? (environment[env].flatMap { $0.isEmpty ? nil : $0 } ?? fallback) : raw
        return UsageCredentials.profilePath(chosen, home: FileManager.default.homeDirectoryForCurrentUser)
    }
    private func detect(force: Bool) {
        guard let run, !run.isCancelled, hasLoadedCache, force || Date().timeIntervalSince(lastDetection) >= 300 else { return }
        lastDetection = Date()
        let fm = FileManager.default, home = fm.homeDirectoryForCurrentUser.path
        claudeDir = folder(config.usageClaudeConfigDir, "CLAUDE_CONFIG_DIR", home + "/.claude")
        codexHome = folder(config.usageCodexHome, "CODEX_HOME", home + "/.codex")
        services = Self.claudeServices(config: config, directory: claudeDir, home: home, environment: environment)
        states[0].enabled = config.usageEnabled && config.usageClaudeEnabled
        if states[0].enabled {
            detectClaudeSession(run: run, updateLogin: true)
        } else {
            markClaudeSignedOut()
        }
        guard !run.isCancelled else { return }
        executable = codexExecutable()
        states[1].enabled = config.usageEnabled && config.usageCodexEnabled
        detectCodexSession(updateLogin: true)
        let codexPath = states[1].enabled ? UsageWatcher.resolvedPath(codexHome + "/sessions") : nil
        let claudePath = states[0].enabled && config.usageClaudeStatusLine == true
            ? support.appendingPathComponent("claude-usage.json").path : nil
        updateWatchers(codexPath: codexPath, claudePath: claudePath, run: run)
        readLocal(); publish()
    }

    private static func claudeServices(config: Config, directory: String, home: String, environment: [String: String]) -> [String] {
        UsageCredentials.services(custom: config.usageClaudeConfigDir, rawEnvironment: environment["CLAUDE_CONFIG_DIR"],
                                  secure: environment["CLAUDE_SECURESTORAGE_CONFIG_DIR"],
                                  directory: directory, defaultDirectory: home + "/.claude")
    }

    static func connectionMessage(for provider: UsageProvider, connected: Bool) -> String {
        if connected { return tx("Connected", "Conectado") }
        switch provider {
        case .claude: return tx("Not detected. Open Claude Code and run /login.",
                                "No detectado. Abre Claude Code y ejecuta /login.")
        case .codex: return tx("Not detected. Run codex login and sign in with ChatGPT.",
                               "No detectado. Ejecuta codex login e inicia sesión con ChatGPT.")
        }
    }

    private func detectCodexSession(updateLogin: Bool = false) {
        let credential = states[1].enabled ? Self.codexCredentialFingerprint(home: codexHome) : nil
        let changed = credential != knownCodexCredential
        let wasDisconnected = (states[1].didDetectSession && !states[1].signedIn)
            || (rejectedCodexCredential != nil && rejectedCodexCredential == knownCodexCredential)
        guard changed || updateLogin else { return }
        if changed { states[1].error = nil }
        knownCodexCredential = credential
        states[1].didDetectSession = states[1].enabled
        states[1].signedIn = credential != nil
        states[1].detection = Self.connectionMessage(for: .codex, connected: credential != nil && credential != rejectedCodexCredential)
        updateQuotaLogin(.codex, signedIn: states[1].signedIn)
        if changed && wasDisconnected && states[1].available {
            executable = codexExecutable()
            lastAttempt[.codex] = nil
            fetch(.codex, force: true)
        }
        if changed && !updateLogin { publish() }
    }

    private func detectClaudeSession(run: ModuleCancellation, updateLogin: Bool = false) {
        lastCredentialCheck = Date()
        guard let credential = claudeRenewal.read({ try Self.readClaudeCredential(directory: claudeDir, services: services, cancel: run) }),
              !run.isCancelled else { return }
        guard let credential else { markClaudeSignedOut(); return }
        let stamp = credential.stamp
        let signedInAgain = !states[0].signedIn && (states[0].didDetectSession || !updateLogin)
        let replacedToken = knownClaudeStamp.map { $0 != stamp } ?? false
        knownClaudeStamp = stamp
        if blockedClaudeStamp != stamp { blockedClaudeStamp = nil }
        states[0].setClaudeCredentialPresent(true, plan: credential.plan)
        if updateLogin || signedInAgain || replacedToken || quotaLogins[.claude] == nil
            || Self.claudeTokenExpired(stamp.expiresAt, at: lastCredentialCheck) {
            updateQuotaLogin(.claude, signedIn: true, refreshAccount: replacedToken || signedInAgain)
        }
        if replacedToken {
            // The completion checks the stamp, so a request already using the new one can still finish.
            clearResetState(.claude)
            states[0].clearReading()
            saveCache()
            states[0].error = nil
        }
        if claudeLocalSince == .distantPast || signedInAgain || replacedToken {
            claudeLocalSince = lastCredentialCheck
        }
        if signedInAgain || replacedToken {
            errorCounts[.claude] = nil
            retryNotBefore[.claude] = nil
            lastAttempt[.claude] = nil
            fetch(.claude, force: true)
        } else if credential.needsRenewal(at: lastCredentialCheck), visible || !config.autoHide,
                  claudeWake.allowsLaunch(), canFetch(.claude, force: false) {
            fetch(.claude, force: false)
        }
    }

    private func markClaudeSignedOut(at cut: Date? = nil) {
        lastCredentialCheck = Date()
        let hadSession = states[0].signedIn
        let hadReading = states[0].reading != nil
        if hadSession || !states[0].didDetectSession { claudeLocalSince = lastCredentialCheck }
        if hadSession {
            generations[.claude, default: 0] += 1
            clearResetState(.claude)
        }
        knownClaudeStamp = nil
        pendingClaudeCache = nil
        blockedClaudeStamp = nil
        lastAttempt[.claude] = nil
        states[0].setClaudeCredentialPresent(false)
        if states[0].enabled || quotaLogins[.claude] != nil {
            updateQuotaLogin(.claude, signedIn: false, at: cut ?? lastCredentialCheck)
        }
        if hadReading { saveCache() }
    }

    private func updateWatchers(codexPath: String?, claudePath: String?, run: ModuleCancellation) {
        resourceQueue.async { [weak self] in
            guard let self, !run.isCancelled else { return }
            if self.watchedCodexPath != codexPath {
                self.codexWatcher = codexPath.map { root in
                    UsageWatcher(paths: [root], queue: self.resourceQueue) { [weak self] paths, flags in
                        self?.queue.async { [weak self] in
                            guard let self, !run.isCancelled else { return }
                            self.localCodexEvents(paths, flags: flags, root: root)
                        }
                    }
                }
                self.watchedCodexPath = codexPath
            }
            if let claudePath {
                if self.claudeWatcher == nil {
                    self.claudeWatcher = UsageFileWatcher(path: claudePath, queue: self.resourceQueue,
                                                          descriptors: self.fileDescriptors) { [weak self] in
                        self?.queue.async { [weak self] in
                            guard !run.isCancelled else { return }
                            self?.readLocal(codex: false)
                        }
                    }
                }
                self.claudeWatcher?.refresh()
            } else {
                self.claudeWatcher = nil
            }
        }
    }

    struct CredentialStamp: Equatable {
        var fingerprint: String
        var expiresAt: Double?
        var expired: Bool { UsageService.claudeTokenExpired(expiresAt) }
    }
    struct Credential {
        var token: String; var plan: String?; var expiresAt: Double?
        var hasRefreshToken = false
        var keychainService: String?
        var expired: Bool { UsageService.claudeTokenExpired(expiresAt) }
        var stamp: CredentialStamp { CredentialStamp(fingerprint: UsageCredentials.fingerprint(token), expiresAt: expiresAt) }
        func needsRenewal(at now: Date) -> Bool {
            hasRefreshToken && token.contains { !$0.isWhitespace } && UsageService.claudeTokenExpired(expiresAt, at: now.addingTimeInterval(300))
        }
    }
    private static func claudeTokenExpired(_ expiresAt: Double?, at now: Date = Date()) -> Bool {
        expiresAt.map { $0 / 1_000 <= now.timeIntervalSince1970 } ?? false
    }
    static func readClaudeCredential(directory: String, services: [String], cancel: ModuleCancellation,
                                     keychain: ((String, String) -> UsageProcess.Result)? = nil) throws -> Credential? {
        func parse(_ data: Data, service: String? = nil) throws -> Credential? {
            if data.allSatisfy({ [9, 10, 13, 32].contains($0) }) { return nil }
            guard let object = UsageJSON.object(data) else { throw CocoaError(.fileReadCorruptFile) }
            guard let oauth = object["claudeAiOauth"] as? [String: Any], let token = oauth["accessToken"] as? String,
                  !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let hasRefreshToken = (oauth["refreshToken"] as? String)?.contains { !$0.isWhitespace } == true
            return Credential(token: token, plan: oauth["rateLimitTier"] as? String ?? oauth["subscriptionType"] as? String,
                              expiresAt: UsageJSON.number(oauth["expiresAt"]), hasRefreshToken: hasRefreshToken,
                              keychainService: service)
        }
        for service in services {
            for account in UsageCredentials.accounts(NSUserName()) {
                guard !cancel.isCancelled else { throw CancellationError() }
                let result = keychain?(service, account)
                    ?? UsageProcess.readClaudeKeychain(service: service, account: account, cancel: cancel)
                // security returns the low byte of errSecItemNotFound (-25300). Only absence permits fallback.
                guard !result.timedOut else { throw POSIXError(.ETIMEDOUT) }
                if result.status == 44 { continue }
                guard result.status == 0 else { throw POSIXError(.EIO) }
                return try parse(result.data, service: service)
            }
        }
        guard !cancel.isCancelled else { throw CancellationError() }
        let file = URL(fileURLWithPath: directory).appendingPathComponent(".credentials.json")
        do {
            let values = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile == true, let size = values.fileSize, size <= 1_048_576 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return try parse(Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile { return nil }
        catch CocoaError.fileNoSuchFile { return nil }
    }
    static func executableDirectories(home: URL, environment: [String: String]) -> [String] {
        let inherited = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let packageManagers = ["NVM_BIN", "PNPM_HOME"].compactMap { environment[$0] }
        let userDirectories = [".local/bin", ".npm-global/bin", ".volta/bin", ".bun/bin", "Library/pnpm"]
            .map { home.appendingPathComponent($0).path }
        var seen = Set<String>()
        return (inherited + packageManagers + userDirectories + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"])
            .filter { $0.hasPrefix("/") && seen.insert($0).inserted }
    }

    private static func isExecutableFile(_ path: String) -> Bool {
        var info = stat()
        return stat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && access(path, X_OK) == 0
    }

    private func codexEnvironment(home: String, executable: String?) -> [String: String] {
        var env = environment
        env["CODEX_HOME"] = home
        var dirs = Self.executableDirectories(home: FileManager.default.homeDirectoryForCurrentUser, environment: env)
        if let executable {
            let bin = URL(fileURLWithPath: executable).deletingLastPathComponent().path
            if !dirs.contains(bin) { dirs.append(bin) }
        }
        env["PATH"] = dirs.joined(separator: ":")
        return env
    }
    private func codexExecutable() -> String? {
        let fm = FileManager.default, home = fm.homeDirectoryForCurrentUser.path
        let releases = URL(fileURLWithPath: codexHome + "/packages/standalone/releases")
        let versions = ((try? fm.contentsOfDirectory(at: releases, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []).sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a > b
        }
        let bin = Self.executableDirectories(home: fm.homeDirectoryForCurrentUser, environment: environment)
        let candidates = versions.map { $0.appendingPathComponent("bin/codex").path } + bin.map { $0 + "/codex" }
            + [home + "/.npm-global/lib/node_modules/@openai/codex/bin/codex.js", "/opt/homebrew/lib/node_modules/@openai/codex/bin/codex", "/opt/homebrew/lib/node_modules/@openai/codex/bin/codex.js", "/usr/local/lib/node_modules/@openai/codex/bin/codex.js", "/Applications/Codex.app/Contents/Resources/codex", home + "/Applications/Codex.app/Contents/Resources/codex"]
        return candidates.first(where: Self.isExecutableFile)
    }
    private func maintenance() {
        guard let run, !run.isCancelled, !asleep else { return }
        resourceQueue.async { [weak self] in
            if !run.isCancelled { self?.claudeWatcher?.refresh() }
        }
        detect(force: false)
        let now = Date()
        detectCodexSession()
        if states[0].enabled, now.timeIntervalSince(lastCredentialCheck) >= Self.credentialCheckInterval {
            detectClaudeSession(run: run)
            publish()
        }
        for state in states where visible && state.available {
            for w in state.reading?.windows ?? [] where w.isResetting(now) {
                let key = state.id + w.id + String(w.resetsAt?.timeIntervalSince1970 ?? 0)
                if !consumedResets.contains(key), canFetch(state.provider, force: false) {
                    consumedResets.insert(key); fetch(state.provider, force: false)
                }
            }
        }
        if config.usageEnabled && now >= nextPeriodic {
            nextPeriodic = now.addingTimeInterval(900 + Double.random(in: 0...90))
            for p in UsageProvider.allCases { fetch(p, force: false, scheduled: true) }
        }
    }
    private func canFetch(_ p: UsageProvider, force: Bool) -> Bool {
        let s = states[index(p)], now = Date()
        guard !asleep, s.allowsProviderRequests(at: now), !s.fetching, !active.contains(p) else { return false }
        if force {
            return (errorCounts[p] ?? 0) == 0 || now.timeIntervalSince(lastAttempt[p] ?? .distantPast) >= 15
        }
        let sourceDate = s.reading?.apiDate
        return (retryNotBefore[p] ?? .distantPast) <= now && now.timeIntervalSince(sourceDate ?? .distantPast) >= p.interval && now.timeIntervalSince(lastAttempt[p] ?? .distantPast) >= p.interval
    }
    private static func failureDelay(_ count: Int) -> TimeInterval { min(1800, 120 * pow(2, Double(max(0, min(count, 4))))) }
    private func recordOutcome(_ result: FetchResult, provider p: UsageProvider, captureQuota: Bool) {
        let i = index(p)
        if result.skipped || result.status == 429 { return }
        if result.status == 200, let reading = result.reading {
            if result.providerRetryAfter == nil { failures[p] = 0; states[i].cooldownUntil = nil }
            errorCounts[p] = 0; retryNotBefore[p] = nil
            if p == .codex && (!captureQuota || reading.windows.isEmpty) { return }
            accept(reading, provider: p, source: captureQuota ? .api : nil)
        } else {
            let count = errorCounts[p] ?? 0
            retryNotBefore[p] = Date().addingTimeInterval(Self.failureDelay(count))
            errorCounts[p] = min(30, count + 1)
        }
        saveCache()
    }
    struct FetchResult {
        var reading: UsageReading?
        var status = 0
        var error: String?
        var retryAfter: TimeInterval = 0
        var expired = false
        var credentialStamp: CredentialStamp?
        var missingClaudeCredential = false
        var rejectedClaudeCredential = false
        var claudeAccessLostAt: Date?
        var claudeCredentialReplacedAfter401 = false
        var skipped = false
        var resets: UsageResetInventory?
        var codexResets = CodexResetRead()
        var codexUsageAccountID: String?
        var resetRetryAfter: TimeInterval?

        var providerRetryAfter: TimeInterval? { status == 429 ? retryAfter : resetRetryAfter }

        func retainClaudeReading(in state: inout UsageState) -> Bool {
            guard expired else { return false }
            state.error = nil
            return true
        }

        @discardableResult
        func recordRateLimit(in state: inout UsageState, failures: inout Int, at now: Date) -> Bool {
            guard let retryAfter = providerRetryAfter else { return false }
            state.applyRateLimit(retryAfter: retryAfter, previousFailures: failures, at: now)
            failures = min(failures + 1, 30)
            return true
        }

        mutating func discardForeignCodexUsage(requestedFor: CodexResetAccount?, activeAccount: CodexResetAccount?,
                                               profileConflict: Bool = false) {
            // Missing local claims during an auth.json rewrite do not contradict a usage response.
            func differ(_ a: String?, _ b: String?) -> Bool {
                guard let a, let b else { return false }
                return a != b
            }
            guard reading != nil,
                  profileConflict || differ(requestedFor?.id, activeAccount?.id) || differ(requestedFor?.subject, activeAccount?.subject)
                  || differ(requestedFor?.user, activeAccount?.user)
                  || differ(codexUsageAccountID, activeAccount?.id ?? requestedFor?.id) else { return }
            reading = nil
            error = tx("Codex account did not match", "La cuenta de Codex no coincidía")
        }

        // A 401 clears the in-memory account. If auth.json lacks an account at completion,
        // login will retain the stored profile, so check its account before resuming capture.
        mutating func validateCodexUsage(requestedFor: CodexResetAccount?, activeAccount: CodexResetAccount?,
                                        history: UsageQuotaHistory, directory: String) -> Bool {
            guard status == 200, !expired, reading?.windows.isEmpty == false else { return false }
            let conflict = activeAccount == nil && history.codexAccountDiffers(codexUsageAccountID, directory: directory)
            discardForeignCodexUsage(requestedFor: requestedFor, activeAccount: activeAccount, profileConflict: conflict)
            return reading != nil
        }
    }
    private static func logFetchSkip(_ provider: UsageProvider?, reason: String) {
        if provider != .codex { log("usage: claude fetch skipped=\(reason)") }
    }

    private func fetch(_ p: UsageProvider, force: Bool, scheduled: Bool = false, resets trigger: UsageResetRefresh = .cycle) {
        guard let run, !run.isCancelled else { Self.logFetchSkip(p, reason: "service-inactive"); return }
        guard !asleep else { Self.logFetchSkip(p, reason: "asleep"); return }
        if scheduled, p == .claude, !visible && config.autoHide { Self.logFetchSkip(p, reason: "hidden"); return }
        let i = index(p), started = Date(), currentGeneration = generations[p] ?? 0
        let resetState = states[i].resets
        let wantsResets = states[i].available && trigger.isDue(at: started, lastAttempt: resetState.lastAttempt)
        if active.contains(p) || (p == .codex && consumingCodexReset) {
            if wantsResets && !resetState.loading && trigger != .cycle { pendingResetRefreshes[p] = trigger }
            Self.logFetchSkip(p, reason: "already-active")
            return
        }
        let usageDue = canFetch(p, force: force || trigger == .afterUse)
        let resetAllowed = states[i].allowsProviderRequests(at: started)
        let readsResets = wantsResets && resetAllowed && (usageDue || trigger != .cycle)
        let readsUsage = usageDue && (readsResets || trigger == .cycle || trigger == .afterUse)
        if wantsResets && !resetAllowed && trigger != .cycle && resetState.inventory == nil {
            states[i].resets.failed = true
            publish()
        }
        guard readsUsage || readsResets else {
            let reason = !states[i].available ? "session-unavailable" : (!resetAllowed ? "provider-cooldown" : "not-due")
            Self.logFetchSkip(p, reason: reason)
            return
        }
        let login = quotaLogins[p], epoch = quotaEpoch
        let requestedCodexAccount = quotaAccounts[.codex].map(CodexResetAccount.init)
        active.insert(p)
        if readsUsage { states[i].fetching = true; lastAttempt[p] = started }
        if readsResets {
            states[i].resets.loading = true
            states[i].resets.lastAttempt = started
        }
        publish()
        // Capture paths on the service queue. Recheck the workspace just before any renewal.
        let dir = claudeDir, home = codexHome, exe = executable, keychainServices = services
        let processEnvironment = p == .codex ? codexEnvironment(home: home, executable: exe) : environment
        let cachedCodexRPC = codexResetRPC
        let claudeStampAtStart = knownClaudeStamp
        let blockedClaudeStamp = self.blockedClaudeStamp
        let claudeRenewal = self.claudeRenewal
        let customClaudeDirectory = config.usageClaudeConfigDir
        let codexCredentialAtStart = knownCodexCredential
        DispatchQueue.global(qos: .utility).async {
            var codexRPC: (path: String, supported: Bool)?
            let result: FetchResult
            if p == .claude {
                let cliHome = FileManager.default.homeDirectoryForCurrentUser
                let binDirectories = Self.executableDirectories(home: cliHome, environment: processEnvironment)
                func read(_ cancel: ModuleCancellation) throws -> Credential? {
                    try Self.readClaudeCredential(directory: dir, services: keychainServices, cancel: cancel)
                }
                func mayLaunch() -> Bool {
                    self.queue.sync {
                        self.run === run && !run.isCancelled && !self.asleep && self.states[0].enabled
                            && (self.generations[.claude] ?? 0) == currentGeneration
                            && self.claudeWake.allowsLaunch()
                    }
                }
                result = Self.fetchClaude(directory: dir, services: keychainServices, cancel: run, credentialReader: { try read(run) },
                                          credentialLock: claudeRenewal, blockedStamp: blockedClaudeStamp, renew: {
                    claudeRenewal.renew(read: { try read(run) }, reread: { try read(ModuleCancellation()) },
                                       resolve: { Self.claudeInstallation(home: cliHome, binDirectories: binDirectories) },
                                       mayLaunch: mayLaunch, launch: { path, fd, service in
                        let clean = Self.claudeRenewalEnvironment(home: cliHome, directory: dir, custom: customClaudeDirectory,
                                                                  inherited: processEnvironment, keychainService: service)
                        return UsageProcess.renewClaudeCredential(executable: path, environment: clean, lockFD: fd) {
                            Self.claudeInstallation(home: cliHome, binDirectories: binDirectories)?.renewalExecutable == path
                                && mayLaunch()
                        }
                    })
                },
                                          resolveResetVersion: {
                    guard readsResets else { return nil }
                    return Self.claudeVersion(home: cliHome, binDirectories: binDirectories)
                })
            } else {
                var fetched = Self.fetchCodex(home: home, executable: exe, environment: processEnvironment, cancel: run,
                                              readsUsage: readsUsage, readsResets: readsResets)
                if readsResets, fetched.status != 429, !fetched.codexResets.conflicts(with: requestedCodexAccount),
                   fetched.codexResets.inventory == nil || (fetched.codexResets.inventory?.unlistedCount ?? 0) > 0 {
                    let fallback = Self.fetchCodexResets(home: home, cancel: run)
                    if let inventory = fallback.inventory, inventory.rows.count >= (fetched.codexResets.inventory?.rows.count ?? 0) {
                        fetched.codexResets.inventory = inventory
                    }
                    fetched.codexResets.httpAccountID = fallback.accountID
                    fetched.resetRetryAfter = fallback.retryAfter
                }
                if readsResets, fetched.codexResets.inventory?.rows.isEmpty == false,
                   let requestedCodexAccount, fetched.codexResets.rpcAccountID == requestedCodexAccount.id,
                   !fetched.codexResets.conflicts(with: requestedCodexAccount), let exe, !run.isCancelled {
                    let path = UsageWatcher.resolvedPath(exe)
                    let supported = cachedCodexRPC?.path == path ? cachedCodexRPC?.supported : nil
                    codexRPC = (path, supported ?? Self.supportsCodexReset(executable: exe, environment: processEnvironment, cancel: run))
                }
                result = fetched
            }
            let detectedCodexRPC = codexRPC
            self.queue.async {
                guard self.run === run, !run.isCancelled else { return }
                var result = result
                self.active.remove(p)
                self.states[i].fetching = false
                defer {
                    let newScope = readsResets && self.states[i].available && resetState.scope != self.states[i].resets.scope
                    if let pending = self.pendingResetRefreshes.removeValue(forKey: p) ?? (newScope ? .opened : nil) {
                        self.fetch(p, force: false, resets: pending)
                    }
                }
                guard currentGeneration == (self.generations[p] ?? 0) else { self.publish(); self.fetch(p, force: false); return }
                if p == .codex, codexCredentialAtStart != self.knownCodexCredential {
                    if readsResets { self.states[i].resets.loading = false }
                    self.publish()
                    return
                }
                let codexLogin = p == .codex && result.reading != nil ? self.currentCodexLogin() : nil
                let usageSucceeded: Bool
                let stampChanged = p == .claude && result.credentialStamp != nil && result.credentialStamp != claudeStampAtStart
                if p == .claude {
                    let replacedWhileFetching = self.knownClaudeStamp != claudeStampAtStart
                        && self.knownClaudeStamp != result.credentialStamp
                    guard self.states[i].available, !replacedWhileFetching else {
                        if readsResets { self.states[i].resets.loading = false }
                        self.publish()
                        if self.states[i].available && replacedWhileFetching {
                            self.lastAttempt[p] = nil
                            self.fetch(p, force: true)
                        }
                        return
                    }
                    // Process the cut before every exit, including missing/expired replacement credentials.
                    let cut = result.claudeAccessLostAt ?? (result.expired ? Date() : nil)
                    if result.missingClaudeCredential {
                        self.markClaudeSignedOut(at: cut)
                        self.publish()
                        return
                    }
                    if let cut { self.updateQuotaLogin(p, signedIn: false, at: cut) }
                    if let stamp = result.credentialStamp { self.knownClaudeStamp = stamp }
                    if result.reading != nil { self.blockedClaudeStamp = nil }
                    if result.rejectedClaudeCredential { self.blockedClaudeStamp = result.credentialStamp }
                    if result.retainClaudeReading(in: &self.states[i]) {
                        if readsResets { self.states[i].resets.loading = false }
                        self.publish()
                        return
                    }
                    usageSucceeded = result.reading != nil
                } else {
                    usageSucceeded = result.validateCodexUsage(requestedFor: requestedCodexAccount,
                        activeAccount: codexLogin?.account.map(CodexResetAccount.init), history: self.quotaHistory,
                        directory: UsageWatcher.resolvedPath(home))
                    if result.expired { self.rejectedCodexCredential = codexCredentialAtStart }
                    else if usageSucceeded { self.rejectedCodexCredential = nil }
                }
                if let detectedCodexRPC { self.codexResetRPC = detectedCodexRPC }
                if result.reading != nil || result.expired || readsResets || stampChanged {
                    self.updateQuotaLogin(p, signedIn: self.states[i].signedIn && !result.expired,
                                          usageSucceeded: usageSucceeded, refreshAccount: stampChanged, codexLogin: codexLogin)
                }
                if result.recordRateLimit(in: &self.states[i], failures: &self.failures[p, default: 0], at: Date()) {
                    self.saveCache()
                }
                let activeCodexAccount = self.quotaAccounts[.codex].map(CodexResetAccount.init)
                if p == .codex {
                    if self.states[i].available, codexCredentialAtStart == self.knownCodexCredential,
                       result.expired || result.reading != nil {
                        self.states[i].detection = Self.connectionMessage(for: .codex, connected: !result.expired)
                    }
                }
                if readsResets, resetState.scope == self.states[i].resets.scope {
                    self.states[i].resets.loading = false
                    if p == .codex {
                        var read = result.codexResets
                        if let account = activeCodexAccount, let inventory = read.inventory, !read.conflicts(with: account) {
                            read.inventory = try? self.codexResetAttempts.unspent(inventory, account: account)
                        }
                        self.states[i].resets.acceptCodex(read, requestedFor: requestedCodexAccount,
                                                        activeAccount: activeCodexAccount,
                                                        supportsConsume: detectedCodexRPC?.supported == true)
                    } else {
                        self.states[i].resets.failed = result.resets == nil
                        if let inventory = result.resets { self.states[i].resets.inventory = inventory }
                    }
                }
                // A reset-only request can renew too. Keep its fresh usage instead of discarding it.
                let refreshedClaude = stampChanged && result.reading != nil
                if (!readsUsage && !refreshedClaude) || result.skipped {
                    if readsUsage { self.lastAttempt[p] = nil }
                    self.publish()
                    return
                }
                if p == .claude, result.reading == nil, self.states[i].reading != nil,
                   Self.claudeTokenExpired(result.credentialStamp?.expiresAt, at: Date().addingTimeInterval(300)) {
                    self.states[i].error = nil
                } else {
                    self.states[i].error = result.error
                }
                let currentLogin = self.quotaLogins[p]
                self.recordOutcome(result, provider: p, captureQuota: currentLogin != nil
                                   && (refreshedClaude || login == nil || login?.profile == currentLogin?.profile)
                                   && epoch == self.quotaEpoch && !self.asleep)
                if p == .codex {
                    let cooldown = UsagePaceProjection.wholeSeconds(self.states[i].cooldownUntil?.timeIntervalSinceNow ?? 0) ?? 0
                    let milliseconds = UsagePaceProjection.wholeSeconds(Date().timeIntervalSince(started) * 1000) ?? 0
                    log("usage: codex fetch status=\(result.status) duration=\(milliseconds)ms cooldown=\(cooldown)s outcome=\(result.reading == nil ? "unavailable" : "ok")")
                }
                self.publish()
            }
        }
    }

    private func clearResetState(_ provider: UsageProvider) {
        states[index(provider)].resets = UsageResetState()
        pendingResetRefreshes[provider] = nil
    }

    func consumeCodexReset(_ creditID: String, scope: UUID) {
        guard let run = mainRun else { return }
        queue.async {
            let provider = UsageProvider.codex, i = self.index(provider)
            let state = self.states[i]
            guard self.run === run, !run.isCancelled, !self.asleep, state.available,
                  state.resets.scope == scope, !state.resets.failed,
                  !self.consumingCodexReset, let executable = self.executable,
                  let account = state.resets.codexConsumeAccount,
                  account == self.quotaAccounts[provider].map(CodexResetAccount.init),
                  state.resets.inventory?.available(at: Date()).contains(where: { $0.id == creditID }) == true else { return }
            guard !self.active.contains(provider) else {
                self.states[i].resets.consume = .failed
                self.publish()
                return
            }
            let home = self.codexHome
            let path = UsageWatcher.resolvedPath(executable)
            guard self.codexResetRPC?.path == path, self.codexResetRPC?.supported == true else {
                self.states[i].resets.codexConsumeAccount = nil
                self.publish()
                return
            }
            guard let attempt = try? self.codexResetAttempts.begin(account: account, creditID: creditID) else {
                self.states[i].resets.consume = .failed
                self.publish()
                return
            }
            let processEnvironment = self.codexEnvironment(home: home, executable: executable)
            self.consumingCodexReset = true
            self.states[i].resets.consume = .pending
            self.publish()
            DispatchQueue.global(qos: .utility).async {
                let auth = URL(fileURLWithPath: home).appendingPathComponent("auth.json")
                let outcome = attempt.consume(isCurrentAccount: {
                    Self.codexAccount(Self.readJSON(auth)).map(CodexResetAccount.init) == account
                }, transport: { request in
                    UsageProcess.codexRPC(executable, request: request, timeout: 15, environment: processEnvironment, cancel: run)
                })
                self.queue.async {
                    do { try self.codexResetAttempts.finish(attempt, outcome: outcome) }
                    catch { log("usage: could not save Codex reset outcome") }
                    self.consumingCodexReset = false
                    guard self.run === run, !run.isCancelled else {
                        self.fetch(provider, force: false, resets: .opened)
                        return
                    }
                    self.pendingResetRefreshes[provider] = nil
                    if self.states[i].resets.scope == scope {
                        self.states[i].resets.consume = outcome
                        if outcome == .reset {
                            self.states[i].resets.inventory?.rows.removeAll { $0.id == creditID }
                        }
                        if outcome == .unsupported {
                            self.codexResetRPC = (path, false)
                            self.states[i].resets.codexConsumeAccount = nil
                        }
                    }
                    self.detect(force: false)
                    self.publish()
                    self.fetch(provider, force: true, resets: .afterUse)
                }
            }
        }
    }
    private static func http(_ address: String, headers: [String: String], cancel: ModuleCancellation) -> (Data, HTTPURLResponse?) {
        guard !cancel.isCancelled, let url = URL(string: address) else { return (Data(), nil) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10; configuration.timeoutIntervalForResource = 10
        configuration.httpCookieStorage = nil; configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: UsageNoRedirect(), delegateQueue: nil)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.allHTTPHeaderFields = headers
        final class Response: @unchecked Sendable { var data = Data(); var response: HTTPURLResponse? }
        let output = Response(), semaphore = DispatchSemaphore(value: 0)
        let task = session.dataTask(with: request) { data, response, _ in
            output.data = data ?? Data(); output.response = response as? HTTPURLResponse; semaphore.signal()
        }
        task.resume()
        defer { session.invalidateAndCancel() }
        let deadline = DispatchTime.now() + 11
        while !cancel.isCancelled, DispatchTime.now() < deadline {
            if semaphore.wait(timeout: min(deadline, .now() + .milliseconds(100))) == .success {
                return (output.data, output.response)
            }
        }
        return (Data(), nil)
    }
    private static func retryAfter(_ response: HTTPURLResponse?) -> TimeInterval {
        guard let s = response?.value(forHTTPHeaderField: "Retry-After") else { return 0 }
        if let n = Double(s), n.isFinite { return n }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(secondsFromGMT: 0); f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return f.date(from: s)?.timeIntervalSinceNow ?? 0
    }
    static func fetchClaude(directory: String, services: [String], cancel: ModuleCancellation, credentialReader: (() throws -> Credential?)? = nil,
                            transport: ((String, [String: String]) -> (Data, HTTPURLResponse?))? = nil,
                            credentialLock: ClaudeUsageRenewal? = nil, blockedStamp: CredentialStamp? = nil,
                            renew: () -> Credential?? = { nil }, resolveResetVersion: () -> String? = { nil },
                            now: () -> Date = Date.init, report: (String) -> Void = log) -> FetchResult {
        let started = Date()
        var accessLostAt: Date?
        var credentialReplacedAfter401 = false
        func marked(_ result: FetchResult) -> FetchResult {
            var result = result
            result.claudeAccessLostAt = accessLostAt
            result.claudeCredentialReplacedAfter401 = credentialReplacedAfter401
            return result
        }
        func finish(_ result: FetchResult, outcome: String) -> FetchResult {
            credentialLock?.diagnostics.clearSkip(for: .fetch)
            let milliseconds = UsagePaceProjection.wholeSeconds(Date().timeIntervalSince(started) * 1000) ?? 0
            report("usage: claude fetch status=\(result.status) duration=\(milliseconds)ms outcome=\(outcome)")
            return marked(result)
        }
        func skip(_ reason: String, result: FetchResult = FetchResult(skipped: true)) -> FetchResult {
            if let credentialLock {
                credentialLock.diagnostics.reportSkip(reason, for: .fetch, report: report)
            } else {
                report("usage: claude fetch skipped=\(reason)")
            }
            return marked(result)
        }
        let read = credentialReader ?? { try readClaudeCredential(directory: directory, services: services, cancel: cancel) }
        func readCoordinated() -> Credential?? {
            if let credentialLock { return credentialLock.read(read) }
            do { return .some(try read()) } catch { return nil }
        }
        let send = transport ?? { http($0, headers: $1, cancel: cancel) }
        let missing = FetchResult(status: 401, missingClaudeCredential: true)
        guard !cancel.isCancelled else { return skip("cancelled") }
        guard var credential = readCoordinated() else { return skip("credential-read-deferred") }
        if claudeTokenExpired(credential?.expiresAt, at: now()) { accessLostAt = now() }
        if credential?.needsRenewal(at: now()) == true, let updated = renew() { credential = updated }
        var resetVersion: String?
        for attempt in 0...1 {
            guard !cancel.isCancelled else { return skip("cancelled") }
            guard let current = credential else { return skip("credential-missing", result: missing) }
            let stamp = current.stamp
            if stamp == blockedStamp {
                return skip("credential-already-rejected", result: FetchResult(status: 401, expired: true, credentialStamp: stamp,
                                                                                rejectedClaudeCredential: true))
            }
            if attempt == 0, !claudeTokenExpired(current.expiresAt, at: now()) {
                resetVersion = resolveResetVersion()
            }
            guard !cancel.isCancelled else { return skip("cancelled") }
            guard !claudeTokenExpired(current.expiresAt, at: now()) else {
                return skip(current.hasRefreshToken ? "credential-expired" : "expired-without-refresh-token",
                            result: FetchResult(status: 401, expired: true, credentialStamp: stamp))
            }
            var address = "https://api.anthropic.com/api/oauth/usage"
            var headers = ["Authorization": "Bearer " + current.token, "anthropic-beta": "oauth-2025-04-20", "Accept": "application/json"]
            if let resetVersion {
                address += "?cedar_ember=1&skip_spend=1"
                headers["Content-Type"] = "application/json"
                headers["User-Agent"] = "claude-cli/\(resetVersion) (external, cli)"
            }
            let (data, response) = send(address, headers)
            let status = response?.statusCode ?? 0
            if status == 401 && attempt == 0 {
                accessLostAt = accessLostAt ?? now()
                guard let reread = readCoordinated() else {
                    return skip("credential-reread-deferred-after-401",
                                result: FetchResult(status: 401, expired: true, credentialStamp: stamp,
                                                    rejectedClaudeCredential: true))
                }
                guard let reread else { return skip("credential-missing-after-401", result: missing) }
                if reread.stamp != stamp {
                    credentialReplacedAfter401 = true
                    credential = reread
                    continue
                }
                return finish(FetchResult(status: status, expired: true, credentialStamp: stamp, rejectedClaudeCredential: true),
                              outcome: "unauthorized")
            }
            if status == 429 {
                return finish(FetchResult(status: status, error: tx("Rate-limited", "Límite de uso alcanzado"),
                                          retryAfter: retryAfter(response), credentialStamp: stamp), outcome: "rate-limited")
            }
            guard status == 200, let obj = UsageJSON.object(data) else {
                return finish(FetchResult(status: status, error: status == 401 ? nil : tx("n/a — usage unavailable", "n/d: uso no disponible"),
                                          expired: status == 401, credentialStamp: stamp, rejectedClaudeCredential: status == 401),
                              outcome: "unavailable")
            }
            var reading = UsageJSON.claude(obj, at: Date())
            reading.plan = current.plan
            let recognized = !reading.windows.isEmpty
            return finish(FetchResult(reading: recognized ? reading : nil, status: status,
                                      error: recognized ? nil : tx("n/a — unrecognized usage data", "n/d: datos de uso no reconocidos"),
                                      credentialStamp: stamp, resets: resetVersion == nil ? nil : UsageResetInventory.claude(obj)),
                          outcome: recognized ? "ok" : "unrecognized-usage")
        }
        return finish(FetchResult(error: "n/a"), outcome: "unavailable")
    }
    private static func fetchCodex(home: String, executable: String?, environment: [String: String], cancel: ModuleCancellation,
                                   readsUsage: Bool, readsResets: Bool) -> FetchResult {
        guard !cancel.isCancelled else { return FetchResult() }
        if let executable {
            return fetchCodexRPC(readsResets: readsResets) { request in
                UsageProcess.codexRPC(executable, request: request, timeout: 10, environment: environment, cancel: cancel)
            }
        }
        guard readsUsage else { return FetchResult() }
        guard let headers = codexHTTPHeaders(home: home) else { return FetchResult(error: tx("n/a — usage unavailable", "n/d: uso no disponible")) }
        let (data, response) = http("https://chatgpt.com/backend-api/wham/usage", headers: headers, cancel: cancel)
        let status = response?.statusCode ?? 0
        if status == 429 { return FetchResult(status: status, error: tx("Rate-limited", "Límite de uso alcanzado"), retryAfter: retryAfter(response)) }
        guard status == 200, let obj = UsageJSON.object(data), var limits = obj["rate_limit"] as? [String: Any] else { return FetchResult(status: status, error: tx("n/a — usage unavailable", "n/d: uso no disponible"), expired: status == 401) }
        limits["plan_type"] = obj["plan_type"]
        let reading = UsageJSON.codex(limits, at: Date(), format: "http")
        return FetchResult(reading: reading.windows.isEmpty ? nil : reading, status: status,
                           error: reading.windows.isEmpty ? tx("n/a — unrecognized usage data", "n/d: datos de uso no reconocidos") : nil,
                           codexUsageAccountID: headers["ChatGPT-Account-Id"])
    }

    static func fetchCodexRPC(readsResets: Bool, clock: () -> Date = Date.init,
                              transport: (UsageProcess.RPC) -> UsageProcess.Result) -> FetchResult {
        let request = UsageProcess.RPC(method: "account/rateLimits/read", params: ["excludeResetCreditDetails": !readsResets])
        let result = transport(request)
        guard let obj = UsageJSON.object(result.data) else { return FetchResult(error: result.timedOut ? tx("n/a — Codex timed out", "n/d: Codex tardó demasiado") : tx("n/a — Codex unavailable", "n/d: Codex no disponible")) }
        if let error = obj["error"] as? [String: Any] {
            // Inspect the message for classification, never publish or log arbitrary server text.
            let text = (error["message"] as? String ?? "").lowercased()
            let rateLimited = text.contains("429") || text.contains("rate limit")
            let expired = text.contains("unauthorized") || text.contains("not logged") || text.contains("401")
            return FetchResult(status: rateLimited ? 429 : (expired ? 401 : -1), error: rateLimited ? tx("Rate-limited", "Límite de uso alcanzado") : tx("n/a — Codex unavailable", "n/d: Codex no disponible"), expired: expired)
        }
        let now = clock()
        let payload = obj["result"] as? [String: Any]
        let reading = (payload?["rateLimits"] as? [String: Any]).map { UsageJSON.codex($0, at: now, format: "rpc") }
        let resetRead = payload.map { CodexResetRead.rpc($0, includeCredits: readsResets, at: now) }
        let recognized = reading?.windows.isEmpty == false
        let accountID = resetRead?.rpcAccountID.flatMap { $0.isEmpty ? nil : $0 }
        return FetchResult(reading: recognized ? reading : nil, status: 200,
                           error: recognized ? nil : tx("n/a — unrecognized usage data", "n/d: datos de uso no reconocidos"),
                           codexResets: resetRead ?? CodexResetRead(), codexUsageAccountID: accountID)
    }

    static func codexCredentialFingerprint(home: String) -> String? {
        let auth = readJSON(URL(fileURLWithPath: home + "/auth.json"))
        let tokens = auth?["tokens"] as? [String: Any]
        for case let value as String in [tokens?["access_token"], auth?["OPENAI_API_KEY"]]
            where !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return UsageCredentials.fingerprint(value)
        }
        return nil
    }

    private static func codexHTTPHeaders(home: String) -> [String: String]? {
        guard let tokens = readJSON(URL(fileURLWithPath: home + "/auth.json"))?["tokens"] as? [String: Any],
              let token = tokens["access_token"] as? String, !token.isEmpty,
              let account = tokens["account_id"] as? String, !account.isEmpty else { return nil }
        return ["Authorization": "Bearer " + token, "ChatGPT-Account-Id": account, "Accept": "application/json"]
    }

    private static func fetchCodexResets(home: String, cancel: ModuleCancellation)
        -> (inventory: UsageResetInventory?, accountID: String?, retryAfter: TimeInterval?) {
        guard let headers = codexHTTPHeaders(home: home) else { return (nil, nil, nil) }
        let account = headers["ChatGPT-Account-Id"]
        let (data, response) = http("https://chatgpt.com/backend-api/wham/rate-limit-reset-credits", headers: headers, cancel: cancel)
        if response?.statusCode == 429 { return (nil, account, retryAfter(response)) }
        guard response?.statusCode == 200, let payload = UsageJSON.object(data) else { return (nil, account, nil) }
        return (UsageResetInventory.codex(payload, rpc: false, at: Date()), account, nil)
    }

    private static func supportsCodexReset(executable: String, environment: [String: String], cancel: ModuleCancellation) -> Bool {
        // App-server does not negotiate individual methods at initialization. Inspect the local CLI's schema once.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cala-codex-schema-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        guard (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)) != nil else { return false }
        let result = UsageProcess.codexSchema(executable, directory: directory, environment: environment, cancel: cancel)
        guard result.status == 0,
              let schema = try? Data(contentsOf: directory.appendingPathComponent("ClientRequest.json")) else { return false }
        return schema.range(of: Data("\"account/rateLimitResetCredit/consume\"".utf8)) != nil
    }

    struct ClaudeInstallation {
        let version: String
        fileprivate let executable: String?
        var renewalExecutable: String? { renewalExecutable(for: getuid()) }

        func renewalExecutable(for uid: uid_t) -> String? {
            guard version.compare("2.1.352", options: .numeric) != .orderedAscending,
                  let executable, executable.hasPrefix("/") else { return nil }
            // A shell wrapper can redirect to an entirely different installation.
            let fd = open(executable, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == uid,
                  info.st_mode & S_IXUSR != 0, info.st_mode & (S_IWGRP | S_IWOTH) == 0 else { return nil }
            var header = [UInt8](repeating: 0, count: 128)
            let count = Darwin.read(fd, &header, header.count)
            guard count >= 0 else { return nil }
            if header.starts(with: [35, 33]) {
                guard executable.hasSuffix("/cli.js"),
                      String(decoding: header.prefix(count).prefix { $0 != 10 }, as: UTF8.self) == "#!/usr/bin/env node"
                else { return nil }
            }
            return executable
        }
    }

    static func claudeVersion(home: URL, binDirectories: [String]) -> String {
        claudeInstallation(home: home, binDirectories: binDirectories)?.version ?? "2.1.286"
    }

    static func claudeInstallation(home: URL, binDirectories: [String]) -> ClaudeInstallation? {
        func isVersion(_ value: String) -> Bool {
            value.range(of: #"\A(?:0|[1-9][0-9]{0,8})(?:\.(?:0|[1-9][0-9]{0,8})){2}\z"#, options: .regularExpression) != nil
        }
        // Resolve the parent only. The versions directory itself must never be a symlink.
        let directory = home.appendingPathComponent(".local/share/claude").resolvingSymlinksInPath()
            .appendingPathComponent("versions", isDirectory: false)
        var info = stat()
        let realVersions = lstat(directory.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
        // The native installer can create versions with mode 0775.
        let trustedVersions = realVersions && info.st_uid == getuid() && info.st_mode & S_IWOTH == 0
        func bundledVersion(at target: URL) -> String? {
            guard trustedVersions else { return nil }
            let path = target.pathComponents
            let bundles = directory.pathComponents + ["bundles"]
            guard path.count == bundles.count + 5, path.starts(with: bundles),
                  path.suffix(4) == ["claude.app", "Contents", "MacOS", "claude"] else { return nil }
            let name = path[bundles.count].components(separatedBy: "@")
            // The native installer links versions/<version> to the executable inside its macOS bundle.
            guard name.count == 2, isVersion(name[0]),
                  name[1].range(of: #"\A[0-9a-f]+\.[0-9a-f]+\z"#, options: .regularExpression) != nil,
                  directory.appendingPathComponent(name[0]).resolvingSymlinksInPath().path == target.path else { return nil }
            return name[0]
        }
        if let binary = binDirectories.lazy.filter({ $0.hasPrefix("/") }).map({ $0 + "/claude" }).first(where: isExecutableFile) {
            let target = URL(fileURLWithPath: binary).resolvingSymlinksInPath()
            if target.deletingLastPathComponent().pathComponents.suffix(2) == ["claude", "versions"],
               isVersion(target.lastPathComponent) {
                let verified = trustedVersions && target.deletingLastPathComponent().path == directory.path
                return ClaudeInstallation(version: target.lastPathComponent, executable: verified ? target.path : nil)
            }
            if let version = bundledVersion(at: target) {
                return ClaudeInstallation(version: version, executable: target.path)
            }

            let path = target.pathComponents
            if let caskroom = path.lastIndex(of: "Caskroom"), path.endIndex - caskroom == 4, ["claude", "claude-code"].contains(target.lastPathComponent),
               ["claude-code", "claude-code@latest"].contains(path[caskroom + 1]),
               isVersion(path[caskroom + 2]) {
                return ClaudeInstallation(version: path[caskroom + 2], executable: target.path)
            }

            let packageName = "@anthropic-ai/claude-code"
            let prefix = URL(fileURLWithPath: binary).deletingLastPathComponent().deletingLastPathComponent()
            var packages = [prefix.appendingPathComponent("lib/node_modules/" + packageName)]
            // npm may link to either a JS entry point or the native executable in bin/.
            if let index = path.lastIndex(of: "node_modules"), path.dropFirst(index + 1).starts(with: ["@anthropic-ai", "claude-code"]) {
                packages.insert(URL(fileURLWithPath: NSString.path(withComponents: Array(path.prefix(index + 3)))), at: 0)
            }
            for package in packages {
                if let metadata = readJSON(package.appendingPathComponent("package.json")),
                   metadata["name"] as? String == packageName, let version = metadata["version"] as? String, isVersion(version) {
                    // Adjacent metadata is useful for the request header, but can't prove a wrapper's version.
                    let root = package.resolvingSymlinksInPath()
                    let insidePackage = ["cli.js", "bin/claude", "bin/claude.exe"].contains {
                        root.appendingPathComponent($0).path == target.path
                    }
                    return ClaudeInstallation(version: version, executable: insidePackage ? target.path : nil)
                }
            }
            return nil
        }
        guard realVersions else { return nil }
        let versions = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        let version = versions.filter { isVersion($0) && isExecutableFile(directory.appendingPathComponent($0).path) }
            .max { $0.compare($1, options: .numeric) == .orderedAscending }
        guard let version else { return nil }
        let binary = directory.appendingPathComponent(version).resolvingSymlinksInPath()
        let expected = directory.appendingPathComponent(version)
        // A version can still supply the request header when its directory is ineligible for renewal.
        let verified = trustedVersions && (binary.path == expected.path || bundledVersion(at: binary) == version)
        return ClaudeInstallation(version: version, executable: verified ? binary.path : nil)
    }

    static func claudeRenewalEnvironment(home: URL, directory: String, custom: String,
                                         inherited: [String: String], keychainService: String? = nil) -> [String: String] {
        let allowed = ["USER", "LOGNAME", "LANG", "LC_ALL"]
        var clean = inherited.filter { allowed.contains($0.key) }
        clean["HOME"] = home.path
        // npm's CLI may use a Node shebang. Claude itself is always launched by absolute path.
        clean["PATH"] = executableDirectories(home: home, environment: [:]).joined(separator: ":")
        let raw = inherited["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : $0 }
        if raw.map({ UsageCredentials.profilePath($0, home: home) }) == directory
            || custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            clean["CLAUDE_CONFIG_DIR"] = raw.map { $0.hasPrefix("/") ? $0 : directory }
            clean["CLAUDE_SECURESTORAGE_CONFIG_DIR"] = inherited["CLAUDE_SECURESTORAGE_CONFIG_DIR"]
                ?? raw.flatMap { $0.hasPrefix("/") ? nil : $0 }
        } else if directory != home.appendingPathComponent(".claude").path {
            clean["CLAUDE_CONFIG_DIR"] = directory
        }
        // Point Claude at the same Keychain item even when detection used an alternate path spelling.
        if let keychainService {
            let base = "Claude Code-credentials"
            if keychainService == base {
                clean["CLAUDE_CONFIG_DIR"] = nil
                clean["CLAUDE_SECURESTORAGE_CONFIG_DIR"] = nil
            } else {
                let secure = inherited["CLAUDE_SECURESTORAGE_CONFIG_DIR"]
                let candidates = [secure, secure.map { ($0 as NSString).standardizingPath }, raw,
                                  custom.trimmingCharacters(in: .whitespacesAndNewlines), directory]
                clean["CLAUDE_SECURESTORAGE_CONFIG_DIR"] = candidates.compactMap { $0 }.first {
                    base + "-" + UsageCredentials.fingerprint($0.precomposedStringWithCanonicalMapping).prefix(8) == keychainService
                }
            }
        }
        return clean
    }
    private static func readJSON(_ url: URL, limit: Int = 1_048_576) -> [String: Any]? {
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= limit,
              let data = try? Data(contentsOf: url) else { return nil }
        return UsageJSON.object(data)
    }

    private struct ClaudeAccountFile {
        let size: Int
        let modified: Date
        let account: QuotaAccount?
    }
    private static let claudeAccountLock = NSLock()
    private static var claudeAccountFiles: [String: ClaudeAccountFile] = [:]
    private static var claudeAccountOversized = Set<String>()
    static let claudeAccountLimit = 16 * 1_048_576

    /// The Claude Code login named by `oauthAccount`. A configuration directory can hold its own `.claude.json`, and
    /// the standard `~/.claude` also has `~/.claude.json`. Older Claude Code versions leave a stale nested file without
    /// the account, so of the files that name a valid account the most recently modified wins. `~/.claude.json` keeps
    /// every project's history and grows well past a megabyte, and this runs on every status-line event, so each file
    /// is cached between events. Credential changes and successful usage fetches bypass this cache.
    static func claudeAccount(directory: String, home: URL, forceRead: Bool = false) -> QuotaAccount? {
        let standard = UsageWatcher.resolvedPath(home.appendingPathComponent(".claude").path)
        var files = [URL(fileURLWithPath: directory).appendingPathComponent(".claude.json")]
        if directory == standard { files.append(home.appendingPathComponent(".claude.json")) }
        var newest: (modified: Date, account: QuotaAccount)?
        for file in files {
            guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  let size = values.fileSize, let modified = values.contentModificationDate,
                  let account = claudeAccount(in: file, size: size, modified: modified, forceRead: forceRead),
                  modified > (newest?.modified ?? .distantPast) else { continue }
            newest = (modified, account)
        }
        return newest?.account
    }

    private static func claudeAccount(in file: URL, size: Int, modified: Date, forceRead: Bool) -> QuotaAccount? {
        claudeAccountLock.lock()
        defer { claudeAccountLock.unlock() }
        if !forceRead, let cached = claudeAccountFiles[file.path], cached.size == size, cached.modified == modified { return cached.account }
        var account: QuotaAccount?
        if size > claudeAccountLimit {
            if claudeAccountOversized.insert(file.path).inserted { log("usage: a .claude.json is over 16 MiB; its account is not read") }
        } else if let oauth = readJSON(file, limit: claudeAccountLimit)?["oauthAccount"] as? [String: Any],
                  let user = quotaIdentifier(oauth["accountUuid"]).flatMap(UUID.init(uuidString:)) {
            let org = quotaIdentifier(oauth["organizationUuid"]).flatMap(UUID.init(uuidString:))
            account = QuotaAccount(account: user.uuidString, subject: org?.uuidString)
        }
        claudeAccountFiles[file.path] = ClaudeAccountFile(size: size, modified: modified, account: account)
        return account
    }
    private func readJSON(_ url: URL) -> [String: Any]? { Self.readJSON(url) }

    private static func quotaIdentifier(_ value: Any?) -> String? {
        guard let text = value as? String, !text.isEmpty, text.utf8.count <= 256 else { return nil }
        return text
    }

    private static func codexAccount(_ auth: [String: Any]?) -> QuotaAccount? { UsageJSON.codexAccount(auth) }

    private func currentCodexLogin() -> (account: QuotaAccount?, signedOut: Bool) {
        let auth = readJSON(URL(fileURLWithPath: UsageWatcher.resolvedPath(codexHome)).appendingPathComponent("auth.json"))
        let signedOut = auth != nil && (auth?["tokens"] == nil || auth?["tokens"] is NSNull)
            && (auth?["OPENAI_API_KEY"] == nil || auth?["OPENAI_API_KEY"] is NSNull)
        return (Self.codexAccount(auth), signedOut)
    }

    private func updateQuotaLogin(_ provider: UsageProvider, signedIn: Bool, at now: Date = Date(),
                                  usageSucceeded: Bool = false, refreshAccount: Bool = false,
                                  codexLogin: (account: QuotaAccount?, signedOut: Bool)? = nil) {
        let state = states[index(provider)]
        let previous = quotaLogins[provider]
        let previousCreator = quotaAccounts[provider]?.creatorUser
        guard state.enabled else {
            if previous != nil || state.resets.lastAttempt != nil { clearResetState(provider) }
            if let previous {
                quotaHistory.deactivate(previous, at: now)
                quotaFeed.send(.discontinuity(provider))
            }
            quotaLogins[provider] = nil
            quotaAccounts[provider] = nil
            quotaContext[provider] = nil
            quotaLocalSince[provider] = now
            if provider == .codex { cancelBackfill() }
            return
        }
        let directory = UsageWatcher.resolvedPath(provider == .codex ? codexHome : claudeDir)
        var signedIn = signedIn
        if provider == .claude {
            signedIn = signedIn && knownClaudeStamp != nil && blockedClaudeStamp != knownClaudeStamp
                && !Self.claudeTokenExpired(knownClaudeStamp?.expiresAt, at: now)
        } else if let rejectedCodexCredential, rejectedCodexCredential == knownCodexCredential {
            signedIn = false
        }
        var account: QuotaAccount?
        if signedIn && provider == .codex {
            // Use the same auth snapshot that validated the RPC, even during a credential rewrite.
            let local = codexLogin ?? currentCodexLogin()
            account = local.account
            signedIn = !local.signedOut
        } else if signedIn {
            account = Self.claudeAccount(directory: directory, home: FileManager.default.homeDirectoryForCurrentUser,
                                         forceRead: refreshAccount || usageSucceeded)
        }
        let login = quotaHistory.login(provider: provider, directory: directory, account: account, signedIn: signedIn, now: now,
                                       allowResume: usageSucceeded)
        quotaLogins[provider] = login
        quotaAccounts[provider] = account
        if provider == .claude, let login, let cache = pendingClaudeCache {
            pendingClaudeCache = nil
            if cache.directories[states[0].id] == claudeDir {
                cache.restoreClaudeReading(into: &states[0], login: login, now: now)
            }
        }
        if provider == .codex, let reading = state.reading {
            if let login {
                if reading.date < (login.switchedAt ?? .distantPast)
                    || (reading.codexProfile != nil && reading.codexProfile != login.profile.rawValue) {
                    states[index(provider)].clearReading()
                }
            } else if signedIn && quotaHistory.codexAccountDiffers(account?.account, directory: directory) {
                states[index(provider)].clearReading()
            }
        }
        if provider == .codex && account == nil && states[index(provider)].reading?.codexRolloutIdentified == true {
            states[index(provider)].reading?.codexRolloutIdentified = false
        }
        let changedProfile = login != nil && (login?.switchedAt == now || (previous != nil && previous?.profile != login?.profile))
        let suspended = previous != nil && login == nil
        if changedProfile || suspended {
            if provider == .claude && changedProfile {
                states[index(provider)].clearReading()
            }
            clearResetState(provider)
            quotaLocalSince[provider] = now
            quotaContext[provider] = nil
            if provider == .codex { cancelBackfill() }
            quotaFeed.send(.discontinuity(provider))
        } else if let previousCreator, let creator = account?.creatorUser, creator != previousCreator {
            clearResetState(provider)
        }
    }

    private func captureQuota(_ reading: UsageReading, provider: UsageProvider, source: QuotaSource) {
        guard let run, !run.isCancelled, !asleep, reading.quota != nil else { return }
        guard let login = quotaLogins[provider] else { return }
        let now = Date()
        let zone = TimeZone.current.identifier
        let key = QuotaImportKey(profile: login.profile, timeZoneID: zone)
        if source != .api && reading.date < (quotaLocalSince[provider] ?? login.switchedAt ?? .distantPast) { return }
        if source == .statusLine {
            // The existing hook writes one shared file. Require the installation record for this CLI profile.
            let record = support.appendingPathComponent("claude-statusline-directory")
            guard let size = (try? record.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= 4096,
                  let path = try? String(contentsOf: record, encoding: .utf8),
                  UsageWatcher.resolvedPath(path) == UsageWatcher.resolvedPath(claudeDir) else { return }
        }
        let fallback = provider == .claude ? states[index(provider)].plan : nil
        if source == .rollout && reading.codexRolloutIdentified != true { return }
        var observations = UsageQuotaCapture.observations(reading, provider: provider, profile: login.profile,
                                                          timeZoneID: zone, source: source, attribution: .live,
                                                          now: now, fallbackPlan: fallback)
        if source != .api {
            observations.removeAll { $0.date < (quotaLocalSince[provider] ?? login.switchedAt ?? .distantPast) }
        }
        let previousAPI = (!login.identified || login.adopted) && source == .api ? quotaHistory.liveAnchors(for: key) : []
        if UsageQuotaCapture.contradicts(previous: previousAPI, with: observations), let first = observations.map(\.date).min() {
            quotaHistory.breakCoverage(for: login.profile, at: first)
            quotaFeed.send(.discontinuity(provider))
        }
        if source == .api && !observations.isEmpty {
            let current = Set(observations.map(\.series))
            if let previous = quotaContext[provider],
               Set(previous.map(\.plan)) != Set(current.map(\.plan)) || Set(previous.map(\.timeZoneID)) != Set(current.map(\.timeZoneID)) {
                quotaHistory.breakCoverage(for: login.profile, at: observations.map(\.date).min() ?? now)
                quotaFeed.send(.discontinuity(provider))
            }
            quotaContext[provider] = current
        }
        let epoch = quotaEpoch
        quotaHistory.ingest(observations, now: now) { [weak self] accepted in
            self?.queue.async { [weak self] in
                guard let self, self.run === run, !run.isCancelled, self.quotaEpoch == epoch,
                      self.quotaLogins[provider]?.profile == accepted.first?.series.profile else { return }
                self.quotaFeed.send(.observations(accepted))
            }
        }
        if provider == .codex, source == .api, !observations.isEmpty { startBackfill(now: now) }
    }

    private func workspacePowerChanged(asleep: Bool, run: ModuleCancellation) {
        guard mainRun === run else { return }
        claudeWake.powerChanged(asleep: asleep)
        let date = Date()
        queue.async {
            guard self.run === run, !run.isCancelled else { return }
            self.asleep = asleep
            self.quotaEpoch += 1
            self.quotaHistory.breakCoverage(at: date, allowsQuiet: true, flush: asleep)
            self.quotaFeed.send(.discontinuity(nil))
            if asleep { self.cancelBackfill(); self.recentCodexRollouts = nil }
            else {
                self.lastQuotaWake = date
                for provider in UsageProvider.allCases { self.quotaLocalSince[provider] = date }
                self.detect(force: false)
                self.nextPeriodic = date.addingTimeInterval(900 + Double.random(in: 0...90))
                for provider in UsageProvider.allCases { self.fetch(provider, force: false, scheduled: true) }
            }
        }
    }

    private func cancelBackfill() {
        backfill?.cancel.cancel()
        backfill = nil
    }

    private func startBackfill(now: Date) {
        guard let run, !run.isCancelled, !asleep, let login = quotaLogins[.codex] else { return }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let key = QuotaImportKey(profile: login.profile, timeZoneID: calendar.timeZone.identifier)
        let step = importPlanner.step(for: key, account: quotaAccounts[.codex])
        if case .reattribute(let candidates) = step {
            reattributeDeferred(candidates, key: key, login: login, run: run)
            return
        }
        if let backfill, backfill.key == key { return }
        cancelBackfill()
        guard !quotaHistory.importComplete(key), case .scan = step else { return }
        let cancel = ModuleCancellation()
        let scanner = UsageCodexBackfill(sessionsRoot: URL(fileURLWithPath: codexHome).appendingPathComponent("sessions"),
                                         now: now, calendar: calendar, account: quotaAccounts[.codex],
                                         cancelled: { cancel.isCancelled || run.isCancelled })
        let job = BackfillJob(key: key, cancel: cancel, scanner: scanner)
        backfill = job
        scanBackfill(job, login: login, run: run, final: false)
    }

    /// A live reading arrived after a scan that had to wait for one: attribute its candidates again, no file I/O.
    private func reattributeDeferred(_ candidates: [UsageCodexBackfill.Candidate], key: QuotaImportKey,
                                     login: QuotaLogin, run: ModuleCancellation) {
        guard !reattributing else { return }
        reattributing = true
        let anchors = quotaHistory.liveAnchors(for: key)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let now = Date()
            let decision = UsageCodexBackfill.attribute(candidates, key: key, anchors: anchors,
                                                        switchedAt: login.switchedAt, now: now)
            self?.queue.async {
                guard let self else { return }
                self.reattributing = false
                guard self.run === run, !run.isCancelled, !decision.awaitsLiveReading else { return }
                self.importPlanner.reattributed(key: key, decision: decision)
                self.quotaHistory.replaceImport(decision.observations, for: key, complete: true, now: now,
                                                cancelled: { run.isCancelled },
                                                updated: { [weak self] in self?.quotaFeed.send(.importUpdated) })
                log("usage forecast: a live Codex reading arrived; the unlabeled history was attributed without scanning again (\(decision.observations.count) rows kept)")
            }
        }
    }

    private func scanBackfill(_ job: BackfillJob, login: QuotaLogin, run: ModuleCancellation, final: Bool) {
        let cancelled = { job.cancel.isCancelled || run.isCancelled }
        job.scanner.scanNextPass { [weak self] pass in
            guard let self, !cancelled() else { return }
            let now = Date()
            let decision = UsageCodexBackfill.attribute(pass.candidates, key: job.key,
                                                        anchors: self.quotaHistory.liveAnchors(for: job.key),
                                                        switchedAt: login.switchedAt, now: now)
            let finished = final || !pass.moreFiles
            // Several accounts and no fresh live reading at all: import nothing yet; the next live reading
            // re-attributes these candidates from memory instead of scanning again.
            let complete = finished && !decision.awaitsLiveReading
            self.quotaHistory.replaceImport(decision.observations, for: job.key, complete: complete,
                                            now: now, cancelled: cancelled,
                                            updated: { [weak self] in self?.quotaFeed.send(.importUpdated) })
            if finished && decision.mixed {
                let timeline = decision.timeline
                log("usage forecast: unlabeled Codex history shows more than one account (\(timeline.earlyStarts) early cycle starts, \(timeline.returns) returns to an earlier cycle, \(timeline.restarts) fresh restarts not counted); "
                    + (decision.awaitsLiveReading ? "nothing is kept until a live reading arrives" : "only the live cycle is kept"))
            }
            if finished {
                self.queue.async {
                    guard self.backfill?.cancel === job.cancel else { return }
                    self.importPlanner.scanFinished(key: job.key, candidates: pass.candidates, decision: decision)
                }
            }
            if pass.truncated && (final || !pass.moreFiles) {
                log("usage forecast: Codex history left \(pass.incompleteFiles) rollouts incomplete of \(pass.files) (\(pass.compressedFiles) compressed)")
            }
            if !final && pass.moreFiles { self.continueBackfillWhenIdle(job, login: login, run: run) }
        }
    }

    private func continueBackfillWhenIdle(_ job: BackfillJob, login: QuotaLogin, run: ModuleCancellation) {
        queue.asyncAfter(deadline: .now() + 1) {
            guard !job.cancel.isCancelled, !run.isCancelled, !self.asleep, self.backfill?.cancel === job.cancel else { return }
            if self.active.isEmpty {
                self.scanBackfill(job, login: login, run: run, final: true)
            } else { self.continueBackfillWhenIdle(job, login: login, run: run) }
        }
    }

    private func accept(_ reading: UsageReading, provider: UsageProvider, source: QuotaSource? = nil,
                        original: UsageReading? = nil) {
        if source == .statusLine { updateQuotaLogin(provider, signedIn: states[index(provider)].signedIn) }
        let i = index(provider)
        let now = Date()
        if let source { captureQuota(original ?? reading, provider: provider, source: source) }
        let liveReplacingRollout = provider == .codex && source == .api && states[i].reading?.apiDate == nil
        let previous = states[i].reading
        let revisedIdentity = source == .rollout && reading.date == previous?.date
            && reading.codexRolloutIdentified != previous?.codexRolloutIdentified
        guard reading.date <= now.addingTimeInterval(5),
              liveReplacingRollout || revisedIdentity || reading.date > (previous?.date ?? .distantPast) else { return }
        var reading = reading
        if provider == .codex { reading.codexProfile = quotaLogins[provider]?.profile.rawValue }
        if reading.plan == nil { reading.plan = states[i].reading?.plan ?? states[i].plan }
        states[i].acceptReading(reading, original: original)
        if !reading.windows.isEmpty { states[i].error = nil }
        saveCache()
    }
    private func localCodexEvents(_ paths: [String], flags: [FSEventStreamEventFlags], root: String) {
        guard states[1].enabled, !asleep, root == UsageWatcher.resolvedPath(codexHome + "/sessions") else { return }
        let now = Date()
        // Events skipped during the API window can change all three newest files.
        if Self.hasFreshCodexAPI(states[1].reading, now: now) { recentCodexRollouts = nil }
        let changed = Self.changedCodexRollouts(paths, flags: flags, enabled: states[1].enabled,
                                               current: states[1].reading, now: now, baseline: recentCodexRollouts)
        if changed?.isEmpty != true { readLocal(claude: false, changedCodex: changed) }
    }

    // nil requests a full scan; an empty list needs no scan.
    static func changedCodexRollouts(_ paths: [String], flags: [FSEventStreamEventFlags], enabled: Bool,
                                     current: UsageReading?, now: Date, baseline: [URL]?) -> [URL]? {
        guard enabled, !hasFreshCodexAPI(current, now: now) else { return [] }
        let rescan = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
            | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagRootChanged)
        guard let baseline, paths.count == flags.count, !flags.contains(where: { $0 & rescan != 0 }) else { return nil }
        let removed = FSEventStreamEventFlags(kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed)
        let known = Set(baseline.map(\.path))
        if zip(paths, flags).contains(where: { known.contains($0.0) && $0.1 & removed != 0 }) { return nil }
        return paths.map { URL(fileURLWithPath: $0) }.filter(isCodexRollout)
    }

    private static func isCodexRollout(_ url: URL) -> Bool {
        url.lastPathComponent.hasPrefix("rollout-") && url.pathExtension == "jsonl"
    }

    private static func hasFreshCodexAPI(_ reading: UsageReading?, now: Date) -> Bool {
        guard let reading, !reading.windows.isEmpty, let api = reading.apiDate else { return false }
        return now.timeIntervalSince(api) <= 900
    }

    static func mergingClaudeLocal(_ reading: UsageReading, previous: UsageReading?) -> UsageReading {
        var merged = reading
        merged.apiDate = previous?.apiDate
        for window in previous?.windows ?? [] where window.id.hasPrefix("weekly_scoped") || window.id == "seven_day_opus" || window.id == "seven_day_sonnet" {
            if !merged.windows.contains(where: { $0.id == window.id || $0.titleKey == window.titleKey }) { merged.windows.append(window) }
        }
        return merged
    }
    private func readLocal(codex: Bool = true, claude: Bool = true, changedCodex: [URL]? = nil) {
        guard let run, !run.isCancelled, !asleep else { return }
        let fm = FileManager.default
        let root = URL(fileURLWithPath: UsageWatcher.resolvedPath(codexHome + "/sessions"))
        var newest: [(URL, Date)] = []
        if codex && states[1].enabled && !Self.hasFreshCodexAPI(states[1].reading, now: Date()) {
            let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey]
            func consider(_ url: URL) {
                guard Self.isCodexRollout(url),
                      let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else { return }
                newest.append((url, values.contentModificationDate ?? .distantPast))
                newest.sort { $0.1 > $1.1 }
                if newest.count > 3 { newest.removeLast() }
            }
            var complete = true
            if let changedCodex, let recentCodexRollouts {
                // Re-create URLs so resource values from a previous walk are not reused.
                var seen = Set<String>()
                for path in (recentCodexRollouts + changedCodex).map(\.path) where seen.insert(path).inserted {
                    guard path.hasPrefix(root.path + "/"), !path.dropFirst(root.path.count).contains("/.") else { continue }
                    guard !run.isCancelled else { return }
                    consider(URL(fileURLWithPath: path))
                }
            } else if let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) {
                let deadline = Date().addingTimeInterval(2)
                for case let url as URL in enumerator {
                    guard !run.isCancelled else { return }
                    if Date() >= deadline { complete = false; log("usage: local scan reached time budget"); break }
                    consider(url)
                }
            } else { complete = false }
            let selected = newest.map { $0.0 }
            recentCodexRollouts = complete ? selected : nil
            codexCreators = codexCreators.filter { selected.contains($0.key) }
        } else if codex {
            recentCodexRollouts = nil
        }
        // The active login may have changed since the last periodic identity check.
        if !newest.isEmpty { updateQuotaLogin(.codex, signedIn: states[index(.codex)].signedIn) }
        let activeAccount = quotaAccounts[.codex]
        var events: [UsageJSON.CodexRollout] = []
        for (url, _) in newest {
            guard !run.isCancelled else { return }
            guard let h = try? FileHandle(forReadingFrom: url) else { continue }
            defer { try? h.close() }
            events += Self.readCodexRollouts(h, creator: &codexCreators[url])
        }
        if let best = Self.latestCodexRollout(events, activeAccount: activeAccount,
                                             since: quotaLogins[.codex]?.switchedAt, now: Date(), current: states[index(.codex)].reading) {
            accept(best.reading, provider: .codex, source: .rollout)
        }
        if claude && states[0].available && config.usageClaudeStatusLine == true, let obj = readJSON(support.appendingPathComponent("claude-usage.json")),
           ClaudeStatusLine.matchesProfile(obj["profile"], directory: claudeDir),
           let date = UsageJSON.date(obj["timestamp"]), date >= claudeLocalSince, let limits = obj["rate_limits"] as? [String: Any] {
            let reading = UsageJSON.claude(limits, at: date, local: true)
            if !reading.windows.isEmpty {
                accept(Self.mergingClaudeLocal(reading, previous: states[0].reading), provider: .claude,
                       source: .statusLine, original: reading)
            }
        }
        publish()
    }
    struct CodexCreator {
        let device: dev_t
        let inode: ino_t
        let ids: (account: String?, user: String?)?
    }

    static func readCodexRollouts(_ file: FileHandle, creator: inout CodexCreator?) -> [UsageJSON.CodexRollout] {
        let limit = 262_144
        var info = stat()
        guard fstat(file.fileDescriptor, &info) == 0 else { return [] }
        if creator?.device != info.st_dev || creator?.inode != info.st_ino {
            creator = nil
            if (try? file.seek(toOffset: 0)) != nil, let head = try? file.read(upToCount: limit + 1),
               let end = head.firstIndex(of: 10) {
                let ids = UsageJSON.object(Data(head[..<end])).flatMap(UsageJSON.codexSessionCreator)
                creator = CodexCreator(device: info.st_dev, inode: info.st_ino, ids: ids)
            }
        }
        guard let size = try? file.seekToEnd() else { return [] }
        let offset = size > UInt64(limit) ? size - UInt64(limit) : 0
        guard (try? file.seek(toOffset: offset)) != nil, let data = try? file.read(upToCount: limit) else { return [] }
        var lines = data.split(separator: 10)
        if offset > 0 && !lines.isEmpty { lines.removeFirst() }
        return lines.compactMap {
            guard var event = UsageJSON.codexRollout(Data($0)) else { return nil }
            event.creator = creator?.ids
            return event
        }
    }

    static func latestCodexRollout(_ events: [UsageJSON.CodexRollout], activeAccount: QuotaAccount?, since: Date?, now: Date,
                                   current: UsageReading? = nil)
        -> (reading: UsageReading, identified: Bool)? {
        if hasFreshCodexAPI(current, now: now) { return nil }
        let latest = events.filter {
            !$0.reading.windows.isEmpty && $0.reading.date >= (since ?? .distantPast)
                && UsageJSON.observationDate($0.reading.date, now: now) != nil
                && (activeAccount == nil || $0.identity(for: activeAccount) != .foreign)
        }.max { lhs, rhs in
            if lhs.reading.date == rhs.reading.date { return lhs.identity(for: activeAccount) != .matching && rhs.identity(for: activeAccount) == .matching }
            return lhs.reading.date < rhs.reading.date
        }
        guard let latest else { return nil }
        var reading = latest.reading
        let identified = latest.identity(for: activeAccount) == .matching
        reading.codexRolloutIdentified = identified
        return (reading, identified)
    }

    struct Cache: Codable {
        var directories: [String: String]
        var readings: [String: UsageReading]
        var cooldowns: [String: Date]
        var failures: [String: Int]
        var observations: [String: [String: UsageWindowObservation]]? = nil
        var claudeProfile: QuotaProfileID? = nil

        func restoreClaudeReading(into state: inout UsageState, login: QuotaLogin?, now: Date) {
            guard let login, login.identified, login.profile == claudeProfile, state.available, state.reading == nil else { return }
            restoreReading(into: &state, now: now)
        }

        mutating func preservePendingClaude(_ pending: Cache?) {
            let key = UsageProvider.claude.rawValue
            guard readings[key] == nil, let pending, let directory = directories[key],
                  pending.directories[key] == directory, let reading = pending.readings[key] else { return }
            readings[key] = reading
            observations?[key] = pending.observations?[key]
            claudeProfile = pending.claudeProfile
        }

        func write(to url: URL) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(self).write(to: url, options: .atomic)
        }

        func restoreCooldown(into state: inout UsageState, now: Date) {
            if let cooldown = UsageJSON.boundedDate(cooldowns[state.id]), cooldown > now {
                state.cooldownUntil = cooldown
            }
        }

        func restoreReading(into state: inout UsageState, now: Date) {
            let id = state.id
            guard var reading = readings[id], UsageJSON.observationDate(reading.date, now: now) != nil else { return }
            reading.windows = reading.windows.compactMap { window in
                guard window.used.isFinite else { return nil }
                var window = window
                window.used = max(0, min(100, window.used))
                window.resetsAt = UsageJSON.boundedDate(window.resetsAt)
                return window
            }
            reading.apiDate = UsageJSON.observationDate(reading.apiDate, now: now)
            if state.provider == .codex && reading.apiDate == nil && reading.codexRolloutIdentified == nil {
                reading.codexRolloutIdentified = false
            }
            state.reading = reading
            state.windowObservations = (observations?[id] ?? [:]).filter {
                UsageJSON.observationDate($0.value.observedAt, now: now) != nil
            }
        }
    }
    private func loadCache() {
        let url = support.appendingPathComponent("usage-cache.json")
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= 1_048_576,
              let data = try? Data(contentsOf: url),
              let cache = try? JSONDecoder().decode(Cache.self, from: data) else { return }
        let now = Date()
        for p in UsageProvider.allCases {
            let path = p == .claude ? folder(config.usageClaudeConfigDir, "CLAUDE_CONFIG_DIR", FileManager.default.homeDirectoryForCurrentUser.path + "/.claude") : folder(config.usageCodexHome, "CODEX_HOME", FileManager.default.homeDirectoryForCurrentUser.path + "/.codex")
            guard cache.directories[p.rawValue] == path else { continue }
            if p == .codex { cache.restoreReading(into: &states[index(p)], now: now) }
            else { pendingClaudeCache = cache }
            cache.restoreCooldown(into: &states[index(p)], now: now)
            failures[p] = cache.failures[p.rawValue].map { max(0, min(30, $0)) }
        }
    }
    private func saveCache() {
        var readings: [String: UsageReading] = [:], cooldowns: [String: Date] = [:], counts: [String: Int] = [:]
        for s in states { readings[s.id] = s.reading; cooldowns[s.id] = s.cooldownUntil; counts[s.id] = failures[s.provider] }
        let observations = Dictionary(uniqueKeysWithValues: states.map { ($0.id, $0.windowObservations) })
        var cache = Cache(directories: ["claude": claudeDir, "codex": codexHome], readings: readings,
                          cooldowns: cooldowns, failures: counts, observations: observations,
                          claudeProfile: quotaLogins[.claude].flatMap { $0.identified ? $0.profile : nil })
        cache.preservePendingClaude(pendingClaudeCache)
        do {
            try cache.write(to: support.appendingPathComponent("usage-cache.json"))
        } catch { log("usage: cache write failed") }
    }
    private var statusLine: ClaudeStatusLine {
        ClaudeStatusLine(support: support, legacySupport: AppPaths.legacySupportDirectory)
    }

    private var previousStatusLineDirectory: String? {
        let cacheURL = support.appendingPathComponent("usage-cache.json")
        return (try? Data(contentsOf: cacheURL))
            .flatMap { try? JSONDecoder().decode(Cache.self, from: $0) }?.directories["claude"]
    }

    private func reconcileStatusLine(preference: Bool?, directory: String) {
        do {
            guard let result = try statusLine.reconcilePreference(preference, directory: directory,
                                                                  previousDirectory: previousStatusLineDirectory) else { return }
            switch result {
            case .installed: message(tx("Live updates enabled for new Claude Code sessions.", "Actualizaciones en vivo activadas para las nuevas sesiones de Claude Code."))
            case .alreadyInstalled: message(tx("Live updates already configured.", "Las actualizaciones en vivo ya están configuradas."))
            case .removed: message("")
            case .folderMissing:
                message(tx("Claude’s configuration folder must already exist.", "La carpeta de configuración de Claude debe existir."))
            case let .existingCommand(snippet):
                message(tx("You already have a statusLine; add this line to your script: ", "Ya tienes una statusLine; añade esta línea a tu script: ") + snippet)
            }
        } catch ClaudeStatusLine.ReconciliationError.symbolicLink {
            message(tx("Claude’s settings file and backup must be regular files. A symbolic link was found.",
                       "Los ajustes de Claude y su respaldo deben ser archivos regulares. Se encontró un enlace simbólico."))
            log("usage: statusLine refused a symbolic link")
        } catch {
            message(tx("Could not update Claude settings. Check that settings.json is valid and writable.",
                       "No se pudieron actualizar los ajustes de Claude. Comprueba el formato y los permisos de settings.json."))
            log("usage: statusLine configuration failed")
        }
    }
}
