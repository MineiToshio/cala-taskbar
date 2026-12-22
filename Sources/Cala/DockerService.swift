import Darwin
import Foundation

enum DockerLocal {
    #if DOCKER_CHECK
    private static let accountLock = NSLock()
    #else
    private static let accountLock = WorktreeProcessUsage.accountLock
    #endif

    static func discover(home: String = NSHomeDirectory(), preferredApp: DockerRuntime? = nil) -> DockerResolution {
        let config = DockerDiscovery.Config.read(try? Data(contentsOf: URL(fileURLWithPath: home + "/.docker/config.json")))
        let root = URL(fileURLWithPath: home + "/.docker/contexts/meta", isDirectory: true)
        let folders = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        let metadata = folders.sorted().compactMap {
            try? Data(contentsOf: root.appendingPathComponent($0).appendingPathComponent("meta.json"))
        }
        let profiles = (try? FileManager.default.contentsOfDirectory(atPath: home + "/.colima")) ?? []
        let known = DockerDiscovery.knownPaths(home: home, colimaProfiles: profiles.filter { !$0.hasPrefix(".") })
        let paths = Set(known.map(\.path) + DockerDiscovery.contextPaths(metadata, home: home) + [DockerDiscovery.defaultPath])
        let canonicalHome = realSocketPath(home) ?? home
        let otherHomes = accountLock.withLock {
            var homes: [String] = []
            setpwent()
            defer { endpwent() }
            while let account = getpwent() {
                let uid = account.pointee.pw_uid
                guard (uid == 0 || uid >= 500), uid != getuid(),
                      let directory = account.pointee.pw_dir else { continue }
                let path = String(cString: directory)
                if path.hasPrefix("/"), path != "/", let canonical = realSocketPath(path) {
                    homes.append(canonical)
                }
            }
            return homes
        }
        let resolved = Dictionary(uniqueKeysWithValues: paths.compactMap { path in
            realSocketPath(path).map { (path, $0) }
        })
        let existing = Set(resolved.values).filter {
            DockerDiscovery.ownsSocket($0, home: canonicalHome, otherHomes: otherHomes) && isSocket($0)
        }
        return DockerDiscovery.resolve(home: home, config: config, metadata: metadata,
                                       existing: existing, resolved: resolved, known: known,
                                       preferredApp: preferredApp, canonicalHome: canonicalHome, otherHomes: otherHomes)
    }

    static func isSocket(_ path: String) -> Bool {
        var info = stat()
        return stat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK
    }

    static func realSocketPath(_ path: String) -> String? {
        if let real = realpath(path, nil) {
            defer { free(real) }
            return String(cString: real)
        }
        // Resolve every existing component even when the final socket doesn't exist yet.
        // A dangling symlink can still point into another account's home.
        var remaining = Array(path.split(separator: "/").reversed())
        var prefix: [Substring] = []
        var links = 0
        while let part = remaining.popLast() {
            if part == "." { continue }
            if part == ".." { _ = prefix.popLast(); continue }
            let candidate = "/" + (prefix + [part]).joined(separator: "/")
            if let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: candidate) {
                links += 1
                guard links <= 32 else { return nil }
                if destination.hasPrefix("/") { prefix.removeAll() }
                remaining.append(contentsOf: destination.split(separator: "/").reversed())
            } else {
                prefix.append(part)
            }
        }
        return "/" + prefix.joined(separator: "/")
    }

    static func socketPath(for endpoint: DockerEndpoint, home: String = NSHomeDirectory()) -> String? {
        let ownHome = realSocketPath(home) ?? home
        guard let real = realSocketPath(endpoint.path), real == endpoint.resolvedPath,
              DockerDiscovery.ownsSocket(real, home: ownHome) else { return nil }
        return real
    }
}

/// The worker closes each descriptor. Cancellation shuts it down under the same lock so a
/// late cancellation cannot touch a descriptor the OS already reused.
final class DockerIO: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var sockets = Set<Int32>()

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func add(_ fd: Int32) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { throw CancellationError() }
        sockets.insert(fd)
    }

    func close(_ fd: Int32) {
        lock.lock()
        defer { lock.unlock() }
        sockets.remove(fd)
        Darwin.close(fd)
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        for fd in sockets { Darwin.shutdown(fd, SHUT_RDWR) }
    }
}

enum DockerSocketError: Error {
    case path, endpointChanged, posix(Int32), command
}

enum DockerSocket {
    static func deadline(method: String, timeout: Int) -> TimeInterval {
        // A mutation can still be making progress after one full idle timeout.
        ProcessInfo.processInfo.systemUptime + TimeInterval(timeout) * (method == "GET" ? 1 : 4)
    }

    static func request(_ endpoint: DockerEndpoint, _ path: String, method: String = "GET",
                        timeout: Int = 15, io: DockerIO = DockerIO()) throws -> DockerHTTPResponse {
        let deadline = deadline(method: method, timeout: timeout)
        return try connection(endpoint, path, method: method, timeout: timeout, io: io) { fd in
            try readResponse(fd, io: io, deadline: deadline, idle: timeout)
        }
    }

    static func readResponse(_ fd: Int32, io: DockerIO, deadline: TimeInterval, idle: Int = 15) throws -> DockerHTTPResponse {
        var response = Data()
        while let data = try read(fd, io: io, deadline: deadline, idle: idle) { response.append(data) }
        let parsed = try DockerHTTPResponse.parse(response)
        guard (200...299).contains(parsed.head.status) else { throw DockerHTTPError.status(parsed.head.status) }
        return parsed
    }

    static func events(_ endpoint: DockerEndpoint, io: DockerIO,
                       onReady: () -> Void, onEvent: (DockerEvent) -> Void) throws {
        let filter = dockerURLComponent(#"{"type":["container"]}"#)
        try connection(endpoint, "/events?filters=" + filter, io: io) { fd in
            try readEvents(fd, io: io, onReady: onReady, onEvent: onEvent)
        }
    }

    static func readEvents(_ fd: Int32, io: DockerIO, onReady: () -> Void, onEvent: (DockerEvent) -> Void) throws {
        var header = Data()
        while let bytes = try read(fd, io: io) {
            header.append(bytes)
            let response: (head: DockerHTTPHead, remainder: Data)
            do { response = try DockerHTTPHead.parse(header) }
            catch DockerHTTPError.incomplete { continue }
            guard response.head.status == 200 else { throw DockerHTTPError.status(response.head.status) }
            // A peer that already closed can reject this change. Still deliver the buffered events.
            var wait = timeval()
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout.size(ofValue: wait)))
            onReady()
            var stream = DockerEventStream(chunked: response.head.isChunked)
            for event in try stream.append(response.remainder) { onEvent(event) }
            while !stream.finished, let bytes = try read(fd, io: io, allowIdle: true) {
                for event in try stream.append(bytes) { onEvent(event) }
            }
            return
        }
        throw DockerHTTPError.incomplete
    }

    private static func connection<Value>(_ endpoint: DockerEndpoint, _ path: String, method: String = "GET",
                                          timeout: Int = 15, io: DockerIO, use: (Int32) throws -> Value) throws -> Value {
        guard !io.isCancelled else { throw CancellationError() }
        guard let socketPath = DockerLocal.socketPath(for: endpoint) else { throw DockerSocketError.path }
        var address = sockaddr_un()
        let name = Array(socketPath.utf8)
        guard name.count < MemoryLayout.size(ofValue: address.sun_path) else { throw DockerSocketError.path }
        let length = MemoryLayout<sockaddr_un>.offset(of: \.sun_path)! + name.count + 1
        address.sun_len = UInt8(length)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { bytes in bytes.copyBytes(from: name) }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DockerSocketError.posix(errno) }
        defer { io.close(fd) }
        try io.add(fd)

        var noSignal: Int32 = 1
        var wait = timeval(tv_sec: timeout, tv_usec: 0)
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout.size(ofValue: noSignal))) == 0,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout.size(ofValue: wait))) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &wait, socklen_t(MemoryLayout.size(ofValue: wait))) == 0
        else { throw DockerSocketError.posix(errno) }

        // A full listener backlog must not hold up a worker. The Unix connect itself is local.
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { throw DockerSocketError.posix(errno) }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(length)) }
        }
        guard connected == 0, fcntl(fd, F_SETFL, 0) != -1 else { throw DockerSocketError.posix(errno) }
        guard !io.isCancelled else { throw CancellationError() }

        let content = method == "POST" ? "Content-Length: 0\r\n" : ""
        let request = Data("\(method) \(path) HTTP/1.1\r\nHost: docker\r\nConnection: close\r\n\(content)\r\n".utf8)
        try request.withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress else { return }
            var sent = 0
            while sent < bytes.count {
                let count = Darwin.write(fd, start.advanced(by: sent), bytes.count - sent)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw DockerSocketError.posix(errno) }
                sent += count
            }
        }
        return try use(fd)
    }

    private static func read(_ fd: Int32, io: DockerIO, allowIdle: Bool = false, deadline: TimeInterval? = nil, idle: Int = 15) throws -> Data? {
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while !io.isCancelled {
            var flags: Int32 = 0
            if let deadline {
                let remaining = min(TimeInterval(idle), deadline - ProcessInfo.processInfo.systemUptime)
                guard remaining > 0 else { throw DockerSocketError.posix(EAGAIN) }
                let seconds = Int(remaining)
                let microseconds = max(1, Int32((remaining - Double(seconds)) * 1_000_000))
                var wait = timeval(tv_sec: seconds, tv_usec: microseconds)
                if setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout.size(ofValue: wait))) != 0 {
                    // After peer close, drain any buffered bytes and EOF without waiting.
                    guard errno == EINVAL else { throw DockerSocketError.posix(errno) }
                    flags = MSG_DONTWAIT
                }
            }
            let count = Darwin.recv(fd, &buffer, buffer.count, flags)
            if count > 0 { return Data(buffer.prefix(count)) }
            if count == 0 { return nil }
            let error = errno
            if error == EINTR || (allowIdle && error == EAGAIN) { continue }
            throw DockerSocketError.posix(error)
        }
        throw CancellationError()
    }
}

#if !DOCKER_CHECK
import AppKit
import Combine

enum DockerTab: CaseIterable, Hashable { case containers, images, volumes }

enum DockerContainerAction: String {
    case start, stop, restart, remove

    var timeout: Int { self == .stop || self == .restart ? 35 : 15 }
}

@MainActor
final class DockerStartupWindows {
    private let bundles: [String]
    private let onWindow: (NSRunningApplication) -> Bool
    private let startedAt = ProcessInfo.processInfo.systemUptime
    private var observer: NSObjectProtocol?
    private var finished = false

    init(bundles: [String], onWindow: @escaping (NSRunningApplication) -> Bool) {
        self.bundles = bundles
        self.onWindow = onWindow
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let bundleID = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            MainActor.assumeIsolated {
                guard let self, let bundleID, self.bundles.contains(bundleID) else { return }
                self.checkSoon(DockerQuietStart.launchDelays)
            }
        }
        checkSoon(DockerQuietStart.checkDelays)
        DispatchQueue.main.asyncAfter(deadline: .now() + DockerQuietStart.window + 1) { [weak self] in
            MainActor.assumeIsolated { self?.finish() }
        }
    }

    func finish() {
        guard !finished else { return }
        finished = true
        if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        observer = nil
    }

    private func checkSoon(_ delays: [Double]) {
        for delay in delays {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.finished else { return }
                    self.checkWindows()
                }
            }
        }
    }

    private func checkWindows() {
        guard DockerQuietStart.isFresh(startedAt: startedAt, now: ProcessInfo.processInfo.systemUptime) else { return finish() }
        for app in Self.visibleApps(bundles: bundles) {
            if onWindow(app) {
                finish()
                return
            }
        }
    }

    static func visibleApps(bundles: [String]) -> [NSRunningApplication] {
        bundles.flatMap(NSRunningApplication.runningApplications(withBundleIdentifier:)).filter {
            !$0.isHidden && !$0.isTerminated && hasVisibleWindow($0.processIdentifier)
        }
    }

    private static func hasVisibleWindow(_ pid: pid_t) -> Bool {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.contains { window in
            guard (window[kCGWindowOwnerPID as String] as? Int32) == pid,
                  (window[kCGWindowLayer as String] as? Int) == 0,
                  (window[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let bounds = window[kCGWindowBounds as String] as? [String: Double] else { return false }
            return (bounds["Width"] ?? 0) >= 100 && (bounds["Height"] ?? 0) >= 100
        }
    }
}

@MainActor
final class DockerService: ObservableObject {
    static let shared = DockerService()

    @Published private(set) var state: DockerEngineState = .notInstalled
    @Published private(set) var endpoint: DockerEndpoint?
    @Published private(set) var listing: DockerListing?
    @Published private(set) var engines: [DockerEndpoint] = []
    @Published private(set) var runtime: DockerRuntime = .unknown
    @Published private(set) var containers: [DockerContainer]?
    @Published private(set) var images: [DockerImage]?
    @Published private(set) var volumes: [DockerVolume]?
    @Published private(set) var usage: DockerDiskUsage?
    @Published private(set) var ram: Int64?
    @Published private(set) var crashed = Set<String>()
    @Published private(set) var busy: [String: DockerContainerAction] = [:]
    @Published private(set) var pendingRows = Set<String>()
    @Published private(set) var errors: [String: String] = [:]
    @Published private(set) var signedIn = false
    @Published private(set) var dockerCLI: String?
    @Published private(set) var switchingContext = false
    @Published private(set) var showsDockerDashboardTip = false
    @Published private(set) var tab: DockerTab = .containers
    @Published private(set) var failedLoads = Set<DockerTab>()
    @Published private(set) var usageFailed = false

    private let detection = DispatchQueue(label: "Cala.docker.discovery", qos: .utility)
    private let requests = DispatchQueue(label: "Cala.docker.http", qos: .utility)
    private let diskRequests = DispatchQueue(label: "Cala.docker.usage", qos: .utility)
    private let mutations = DispatchQueue(label: "Cala.docker.actions", qos: .utility)
    private let events = DispatchQueue(label: "Cala.docker.events", qos: .utility)
    private let commands = DispatchQueue(label: "Cala.docker.commands", qos: .utility)
    private var lifetime: DockerIO?
    private var discoveryID: UUID?
    private var preferredApp: DockerRuntime?
    private var connection = DockerIO()
    private var eventIO: DockerIO?
    private var panelIO: DockerIO?
    private var watcher: DispatchSourceTimer?
    private var statsTimer: DispatchSourceTimer?
    private var observers: [NSObjectProtocol] = []
    private static let dashboardTipDismissedKey = "dockerDashboardTipDismissed"
    private var startupWindows: DockerStartupWindows?
    private var deadline: TimeInterval?
    @Published private var engineOperation: DockerIO?
    var engineBusy: Bool { engineOperation != nil }
    private var probing = false
    private var retryProbe = false
    private var refreshing = false
    private var refreshAgain = false
    private var completedActions = Set<String>()
    private var loadingTabs = Set<DockerTab>()
    private var reloadTabs = Set<DockerTab>()
    private var usageLoad = DockerUsageLoad()
    private var statsTask: Task<Void, Never>?
    private var refreshWork: DispatchWorkItem?
    private var refreshRetry: DispatchWorkItem?
    private var usageWork: DispatchWorkItem?
    private var errorWork: [String: DispatchWorkItem] = [:]
    private var crashHistory = DockerCrashes()
    private var refreshDebounce = DockerEventDebounce()
    private var panelVisible = false

    var available: Bool { state != .notInstalled }
    var selectableContexts: [DockerEndpoint] {
        DockerDiscovery.selectableContexts(engines, active: endpoint, hasCLI: dockerCLI != nil)
    }
    var runningCount: Int { containers?.filter(\.isRunning).count ?? 0 }
    var glyph: DockerGlyphState { .resolve(state, running: runningCount, crashed: !crashed.isEmpty) }

    #if DEBUG
    private var isFixture = false

    static func fixture(state: DockerEngineState, tab: DockerTab, containers: [DockerContainer],
                        images: [DockerImage]?, volumes: [DockerVolume]?, usage: DockerDiskUsage?,
                        ram: Int64?, crashed: Set<String>) -> DockerService {
        let service = DockerService()
        service.isFixture = true
        service.state = state
        service.tab = tab
        service.runtime = .desktop
        service.endpoint = DockerEndpoint(context: "desktop-linux", path: "/fixture/docker.sock",
                                          resolvedPath: "/fixture/docker.sock", runtime: .desktop, isContext: true)
        service.listing = DockerListing(socket: "/fixture/docker.sock")
        service.containers = containers
        service.images = images
        service.volumes = volumes
        service.usage = usage
        service.ram = ram
        service.crashed = crashed
        service.dockerCLI = "/usr/local/bin/docker"
        return service
    }
    #endif

    var canToggle: Bool {
        #if DEBUG
        if isFixture { return true }
        #endif
        guard let command = runtime.command(start: state != .running && state != .stopping) else { return false }
        switch command {
        case .executable(let name, _): return Self.executable(name) != nil
        case .desktop(let id, let start):
            return !start || dockerCLI != nil || NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) != nil ||
                FileManager.default.isExecutableFile(atPath: DockerDesktopCLI.bundledPlugin(appPath: nil))
        case .startApp(let id, let name, _):
            return Self.executable(name) != nil || NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) != nil
        case .openHiddenApp(let id): return NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) != nil
        case .terminateApp: return true
        }
    }

    var canOpenRuntime: Bool {
        #if DEBUG
        if isFixture { return true }
        #endif
        return runtime.appID.flatMap(NSWorkspace.shared.urlForApplication(withBundleIdentifier:)) != nil
    }

    func start() {
        guard lifetime == nil else { return }
        lifetime = DockerIO()
        discover()
    }

    private func updateWorkspaceObservers() {
        guard lifetime != nil, state.observesRuntimeApps else {
            removeWorkspaceObservers()
            return
        }
        guard observers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let bundleID = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
                guard DockerRuntime.appRuntimes.contains(where: { $0.appID == bundleID }) else { return }
                MainActor.assumeIsolated {
                    guard let self, self.state.observesRuntimeApps, !self.switchingContext else { return }
                    self.discover()
                }
            })
        }
    }

    private func removeWorkspaceObservers() {
        observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        observers.removeAll()
    }

    func stop() {
        guard let lifetime else { return }
        lifetime.cancel()
        self.lifetime = nil
        discoveryID = nil
        preferredApp = nil
        engineOperation?.cancel()
        engineOperation = nil
        clearError("engine")
        startupWindows?.finish()
        startupWindows = nil
        watcher?.cancel()
        watcher = nil
        panelClosed()
        resetConnection()
        removeWorkspaceObservers()
        endpoint = nil
        engines = []
        runtime = .unknown
        state = .notInstalled
        dockerCLI = nil
        signedIn = false
        switchingContext = false
        deadline = nil
    }

    func panelOpened() {
        guard lifetime != nil, !panelVisible else { return }
        panelVisible = true
        crashHistory.clear()
        crashed = []
        if !switchingContext { discover() }
    }

    func panelClosed() {
        panelVisible = false
        clearPanelReads()
    }

    func select(_ tab: DockerTab) {
        self.tab = tab
        loadTab(tab)
        if tab != .containers { loadUsage() }
    }

    func openRuntime() {
        guard lifetime != nil, let id = runtime.appID,
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return }
        startupWindows?.finish()
        startupWindows = nil
        for bundle in runtime == .desktop ? [] : runtime.quietBundles {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundle) where app.isHidden { app.unhide() }
        }
        NSWorkspace.shared.open(url)
    }

    private func discover(probeAfter: Bool = true) {
        guard let lifetime else { return }
        let app = DockerRuntime.appRuntimes.first {
            $0.appID.flatMap(NSWorkspace.shared.urlForApplication(withBundleIdentifier:)) != nil
        }
        let generation = UUID()
        discoveryID = generation
        detection.async { [weak self] in
            guard !lifetime.isCancelled else { return }
            let detected = DockerLocal.discover(preferredApp: app)
            let cli = Self.executable("docker")
            DispatchQueue.main.async { [weak self] in
                guard let self, self.lifetime === lifetime, self.discoveryID == generation else { return }
                self.discoveryID = nil
                self.applyDiscovery(detected, cli: cli, app: app, probeAfter: probeAfter)
            }
        }
    }

    private func applyDiscovery(_ detected: DockerResolution, cli: String?, app: DockerRuntime?, probeAfter: Bool) {
        preferredApp = app
        if dockerCLI != cli { dockerCLI = cli }
        if signedIn != detected.signedIn { signedIn = detected.signedIn }
        if engines != detected.engines { engines = detected.engines }
        let next = detected.active
        let nextRuntime = next?.runtime ?? .unknown
        if runtime != nextRuntime { runtime = nextRuntime }
        if next?.resolvedPath != endpoint?.resolvedPath {
            resetConnection()
            if state == .running { state = .stopped }
        }
        if endpoint != next { endpoint = next }
        if next == nil, state == .stopping {
            deadline = nil
            state = .unreachable(.context)
        } else if !detected.hasSocket && dockerCLI == nil && app == nil {
            if state != .starting && state != .stopping {
                if state != .notInstalled { resetConnection() }
                state = .notInstalled
                watcher?.cancel()
                watcher = nil
                removeWorkspaceObservers()
            }
            return
        }
        if state == .notInstalled { state = .stopped }
        if state != .running {
            if next == nil && deadline == nil && state != .unreachable(.context) { state = .unreachable(.context) }
            if watcher == nil { watch() }
            if probeAfter { probe(coalesce: false) }
        } else if panelVisible {
            refreshContainers()
            startPanelReads()
        }
    }

    private func resetConnection(keepContainers: Bool = false) {
        connection.cancel()
        connection = DockerIO()
        listing = nil
        disconnectEvents()
        clearPanelReads()
        if !keepContainers { containers = nil }
        failedLoads = []
        crashHistory = DockerCrashes()
        crashed = []
        probing = false
        retryProbe = false
        refreshing = false
        refreshAgain = false
        completedActions.removeAll()
        busy = [:]
        pendingRows = []
        for work in errorWork.values { work.cancel() }
        errorWork.removeAll()
        errors = [:]
    }

    private func disconnectEvents() {
        eventIO?.cancel()
        eventIO = nil
        refreshWork?.cancel()
        refreshWork = nil
        refreshRetry?.cancel()
        refreshRetry = nil
        refreshDebounce.reset()
    }

    private func watch(immediate: Bool = false) {
        updateWorkspaceObservers()
        watcher?.cancel()
        watcher = nil
        guard lifetime != nil, available else { return }
        let fast = state == .starting
        let cadence = fast ? 1 : 10
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .seconds(cadence), repeating: .seconds(cadence),
                       leeway: .milliseconds(fast ? 100 : 3000))
        timer.setEventHandler { [weak self] in self?.watchTick() }
        watcher = timer
        timer.resume()
        if immediate { probe(coalesce: false) }
    }

    private func watchTick() {
        guard lifetime != nil, !switchingContext, discoveryID == nil else { return }
        switch state {
        case .stopped, .unreachable:
            // A runtime started outside Cala can create a socket or select a different context.
            discover()
        case .starting, .stopping:
            probe(coalesce: false)
        default:
            break
        }
    }

    private func probe(coalesce: Bool = true) {
        guard lifetime != nil, !switchingContext, discoveryID == nil else { return }
        if let deadline, uptime >= deadline {
            self.deadline = nil
            if state == .starting {
                state = .unreachable(.timedOut)
                disconnectEvents()
                watch()
                return
            }
        }
        guard let endpoint else { return }
        if probing {
            retryProbe = retryProbe || coalesce
            return
        }
        probing = true
        let io = connection
        requests.async { [weak self] in
            guard !io.isCancelled else { return }
            let socket = DockerLocal.socketPath(for: endpoint)
            let exists = socket.map(DockerLocal.isSocket) == true
            let up = exists && (try? DockerSocket.request(endpoint, "/_ping", io: io)) != nil
            DispatchQueue.main.async { [weak self] in
                guard let self, self.connection === io else { return }
                if socket == nil && self.state == .starting {
                    self.probing = false
                    // Refresh a retargeted alias, then let the next timer tick probe it.
                    self.discover(probeAfter: false)
                } else {
                    self.probed(io: io, exists: exists, up: up)
                }
            }
        }
    }

    private func probed(io: DockerIO, exists: Bool, up: Bool) {
        guard lifetime != nil, connection === io else { return }
        probing = false
        defer {
            if retryProbe {
                retryProbe = false
                if state != .running { probe(coalesce: false) }
            }
        }
        if up {
            if state == .stopping {
                guard deadline == nil, !engineBusy else { return }
                if errors["engine"] == nil { showError("engine", tx("Docker is still running.", "Docker sigue en marcha.")) }
            }
            if state != .running { connected() }
        } else if state != .starting {
            let wasUp = state == .running || state == .stopping
            if wasUp { engineWentDown(exists: exists) }
            let settled: DockerEngineState = exists ? .unreachable(.connection) : .stopped
            if state != settled && state != .unreachable(.timedOut) && state != .unreachable(.command) { state = settled }
            if wasUp { watch() }
        }
    }

    private func connected() {
        guard let endpoint else { return }
        if let io = eventIO {
            if listing != nil { eventStreamReady(io: io, endpoint: endpoint) }
            return
        }
        let io = DockerIO()
        eventIO = io
        events.async { [weak self] in
            try? DockerSocket.events(endpoint, io: io, onReady: { [weak self] in
                DispatchQueue.main.async { [weak self] in self?.eventStreamReady(io: io, endpoint: endpoint) }
            }, onEvent: { [weak self] event in
                DispatchQueue.main.async { [weak self] in self?.received(event, io: io) }
            })
            guard !io.isCancelled else { return }
            let exists = DockerLocal.socketPath(for: endpoint).map(DockerLocal.isSocket) == true
            DispatchQueue.main.async { [weak self] in
                guard let self, self.eventIO === io else { return }
                self.engineWentDown(exists: exists)
                self.watch()
            }
        }
    }

    private func eventStreamReady(io: DockerIO, endpoint: DockerEndpoint) {
        guard eventIO === io else { return }
        if listing == nil {
            containers = nil
            listing = DockerListing(socket: endpoint.resolvedPath)
        }
        watcher?.cancel()
        watcher = nil
        deadline = nil
        state = .running
        removeWorkspaceObservers()
        refreshContainers()
        if panelVisible && discoveryID == nil { startPanelReads() }
    }

    private func engineWentDown(exists: Bool) {
        resetConnection(keepContainers: true)
        deadline = nil
        state = exists ? .unreachable(.connection) : .stopped
    }

    private var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private func received(_ event: DockerEvent, io: DockerIO) {
        guard eventIO === io else { return }
        guard event.changesList || (failedLoads.contains(.containers) && !refreshing && refreshRetry == nil) else { return }
        let delay = refreshDebounce.delay(afterEventAt: uptime)
        crashHistory.receive(event, now: uptime)
        if crashed != crashHistory.ids { crashed = crashHistory.ids }
        refreshWork?.cancel()
        if delay == 0 {
            refreshWork = nil
            refreshDebounce.reset()
            refreshContainers()
            return
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.eventIO === io else { return }
            self.refreshWork = nil
            self.refreshDebounce.reset()
            self.refreshContainers()
        }
        refreshWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func decode<T: Decodable>(_: T.Type, _ path: String, at endpoint: DockerEndpoint, io: DockerIO,
                                      queue: DispatchQueue? = nil) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            (queue ?? requests).async {
                continuation.resume(with: Result {
                    let response = try DockerSocket.request(endpoint, path, io: io)
                    return try JSONDecoder().decode(T.self, from: response.body)
                })
            }
        }
    }

    private func refreshContainers(retrying: Bool = false) {
        guard state == .running, listing != nil, let endpoint else { return }
        if refreshing { refreshAgain = true; return }
        refreshRetry?.cancel()
        refreshRetry = nil
        refreshing = true
        // Only release rows for actions that finished before this read was queued.
        let completed = completedActions
        completedActions.removeAll()
        let io = connection
        Task { [self] in
            let list = try? await decode([DockerContainer].self, "/containers/json?all=1", at: endpoint, io: io)
            guard lifetime != nil, connection === io else { return }
            refreshing = false
            for id in completed { busy[id] = nil }
            if let list, state == .running {
                containers = list.filter { !$0.id.isEmpty }
                failedLoads.remove(.containers)
                if ram == nil { refreshRAM() }
            } else if state == .running {
                failedLoads.insert(.containers)
                if retrying && !refreshAgain { containers = nil }
            }
            if refreshAgain {
                refreshAgain = false
                refreshContainers()
            } else if list == nil, state == .running, !retrying {
                let work = DispatchWorkItem { [weak self] in self?.refreshContainers(retrying: true) }
                refreshRetry = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
            }
        }
    }

    private func startPanelReads() {
        guard panelVisible, state == .running, panelIO == nil else { return }
        panelIO = DockerIO()
        loadTab(tab)
        if tab == .containers {
            let work = DispatchWorkItem { [weak self] in self?.loadUsage() }
            usageWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(180), execute: work)
        } else {
            loadUsage()
        }
        refreshRAM()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 5, repeating: 5, leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in self?.refreshRAM() }
        statsTimer = timer
        timer.resume()
    }

    private func clearPanelReads() {
        panelIO?.cancel()
        panelIO = nil
        statsTimer?.cancel()
        statsTimer = nil
        statsTask?.cancel()
        statsTask = nil
        usageWork?.cancel()
        usageWork = nil
        images = nil
        volumes = nil
        usage = nil
        ram = nil
        loadingTabs = []
        reloadTabs = []
        failedLoads = failedLoads.intersection([.containers])
        usageFailed = false
        usageLoad.invalidate()
    }

    private func refreshRAM() {
        guard statsTask == nil, let io = panelIO, let endpoint else { return }
        if containers == nil {
            // The first list is already queued; it will start the opening sample.
            return
        }
        let ids = containers?.filter(\.isRunning).map(\.id) ?? []
        statsTask = Task {
            var values: [Int64?] = []
            for id in ids {
                guard !Task.isCancelled else { return }
                let path = "/containers/" + dockerURLComponent(id) + "/stats?stream=false&one-shot=true"
                let stats = try? await decode(DockerStats.self, path, at: endpoint, io: io)
                values.append(stats?.ram)
            }
            guard panelIO === io else { return }
            statsTask = nil
            ram = values.contains { $0 == nil } ? nil : dockerTotal(values)
        }
    }

    private func loadTab(_ tab: DockerTab, reload: Bool = false) {
        guard let io = panelIO, let endpoint, tab != .containers else { return }
        if loadingTabs.contains(tab) {
            if reload { reloadTabs.insert(tab) }
            return
        }
        if !reload && (tab == .images ? images != nil : volumes != nil) { return }
        loadingTabs.insert(tab)
        failedLoads.remove(tab)
        Task {
            switch tab {
            case .images:
                let list = try? await decode([DockerImage].self, "/images/json", at: endpoint, io: io)
                guard panelIO === io else { return }
                if let list { images = list.filter { !$0.id.isEmpty } }
                else { failedLoads.insert(tab) }
            case .volumes:
                let list = try? await decode(DockerVolumes.self, "/volumes", at: endpoint, io: io)
                guard panelIO === io else { return }
                if let list { volumes = (list.Volumes ?? []).filter { !$0.id.isEmpty } }
                else { failedLoads.insert(tab) }
            case .containers: break
            }
            loadingTabs.remove(tab)
            if reloadTabs.remove(tab) != nil { loadTab(tab, reload: true) }
        }
    }

    private func loadUsage() {
        guard let io = panelIO, let endpoint, let token = usageLoad.begin() else { return }
        Task {
            let result = try? await decode(DockerDiskUsage.self, "/system/df?verbose=true", at: endpoint, io: io, queue: diskRequests)
            guard panelIO === io else { return }
            guard usageLoad.accepts(token) else { return }
            usage = result
            usageFailed = result == nil
        }
    }

    private func invalidateUsage() {
        guard panelIO != nil else { return }
        usageWork?.cancel()
        usageWork = nil
        usageLoad.invalidate()
        usage = nil
        usageFailed = false
        loadUsage()
    }

    private func actionEndpoint(for shown: DockerListing?) -> DockerEndpoint? {
        guard panelVisible, state == .running, discoveryID == nil, !switchingContext,
              shown?.matches(current: listing, endpoint: endpoint) == true else { return nil }
        return endpoint
    }

    func act(_ action: DockerContainerAction, on container: DockerContainer, shown: DockerListing?) {
        act(action, on: [container], shown: shown)
    }

    func act(_ action: DockerContainerAction, on containers: [DockerContainer], shown: DockerListing?) {
        guard let endpoint = actionEndpoint(for: shown) else { return }
        let targets = containers.filter { busy[$0.id] == nil }
        for container in targets { busy[container.id] = action; clearError(container.id) }
        let io = connection
        Task {
            var removed = false
            for container in targets {
                guard connection === io, state == .running, !switchingContext else { break }
                let id = container.id
                if action == .stop || action == .restart {
                    crashHistory.suppressStop(id, until: uptime + Double(action.timeout) + 15)
                }
                let path = "/containers/" + dockerURLComponent(id) + (action == .remove ? "" : "/" + action.rawValue)
                let method = action == .remove ? "DELETE" : "POST"
                let error = await mutate(endpoint, path, method: method, timeout: action.timeout, io: io)
                guard connection === io else { return }
                if let error {
                    if case DockerSocketError.endpointChanged = error {
                        reloadEngine()
                        return
                    }
                    if case DockerHTTPError.status = error, action == .stop || action == .restart {
                        crashHistory.cancelStop(id)
                    }
                    showError(id, actionError(error))
                } else if action == .remove { removed = true }
            }
            guard connection === io else { return }
            if state == .running {
                completedActions.formUnion(targets.map(\.id))
                refreshContainers()
            } else {
                for container in targets { busy[container.id] = nil }
            }
            if removed { invalidateUsage() }
        }
    }

    func removeImage(_ image: DockerImage, shown: DockerListing?) {
        guard let containers, !image.inUse(by: containers) else { return }
        resourceAction("image:" + image.id, "/images/" + dockerURLComponent(image.id), tab: .images, shown: shown,
                       image: image.tags.count > 1 ? image : nil)
    }

    func pruneImages(shown: DockerListing?) {
        let filter = dockerURLComponent(#"{"dangling":["false"]}"#)
        resourceAction("prune", "/images/prune?filters=" + filter, method: "POST", tab: .images, shown: shown)
    }

    func removeVolume(_ volume: DockerVolume, shown: DockerListing?) {
        guard let containers, volume.usedBy(containers).isEmpty else { return }
        resourceAction("volume:" + volume.id, "/volumes/" + dockerURLComponent(volume.id),
                       tab: .volumes, shown: shown, volume: volume)
    }

    private func resourceAction(_ key: String, _ path: String, method: String = "DELETE", tab: DockerTab,
                                shown: DockerListing?, volume: DockerVolume? = nil, image: DockerImage? = nil) {
        guard let endpoint = actionEndpoint(for: shown), pendingRows.insert(key).inserted else { return }
        clearError(key)
        let io = connection
        Task {
            let error = await mutate(endpoint, path, method: method, io: io, volume: volume, image: image)
            guard connection === io else { return }
            pendingRows.remove(key)
            if let error {
                if case DockerSocketError.endpointChanged = error { reloadEngine() }
                else {
                    showError(key, actionError(error))
                    if image != nil { loadTab(tab, reload: true) } // Some of its tags may be gone.
                    else if volume != nil, case DockerHTTPError.status(404) = error { loadTab(tab, reload: true) }
                }
            } else {
                loadTab(tab, reload: true)
                invalidateUsage()
            }
        }
    }

    private func reloadEngine() {
        resetConnection()
        state = .stopped
        if !switchingContext { discover() }
    }

    private func mutate(_ endpoint: DockerEndpoint, _ path: String, method: String, timeout: Int = 15,
                        io: DockerIO, volume: DockerVolume? = nil, image: DockerImage? = nil) async -> Error? {
        let app = preferredApp
        return await withCheckedContinuation { continuation in
            mutations.async {
                do {
                    guard !io.isCancelled else { throw CancellationError() }
                    // The context may also have been changed by a terminal outside Cala.
                    guard DockerLocal.discover(preferredApp: app).active?.resolvedPath == endpoint.resolvedPath else {
                        throw DockerSocketError.endpointChanged
                    }
                    if let image {
                        try image.removeTags { try DockerSocket.request(endpoint, $1, method: $0, timeout: timeout, io: io).body }
                        continuation.resume(returning: nil)
                        return
                    }
                    if let volume {
                        let response = try DockerSocket.request(endpoint, path, io: io)
                        let inspected = try JSONDecoder().decode(DockerVolume.self, from: response.body)
                        guard volume.matchesInspection(inspected) else { throw DockerHTTPError.status(404) }
                    }
                    _ = try DockerSocket.request(endpoint, path, method: method, timeout: timeout, io: io)
                    continuation.resume(returning: nil)
                } catch { continuation.resume(returning: error) }
            }
        }
    }

    private func actionError(_ error: Error) -> String {
        switch error {
        case DockerHTTPError.status(404): return tx("This item is no longer there.", "Este elemento ya no existe.")
        case DockerHTTPError.status(409): return tx("This item is busy or in use.", "Este elemento está en uso.")
        case DockerSocketError.posix(EAGAIN): return tx("Docker took too long to respond.", "Docker tardó demasiado en responder.")
        default: return tx("Docker couldn't complete the action.", "Docker no pudo completar la acción.")
        }
    }

    func setEngine(_ start: Bool, shown: DockerEndpoint?) {
        guard let lifetime, let shown, shown == endpoint, available, discoveryID == nil,
              !switchingContext, engineOperation == nil, state != .starting, state != .stopping,
              start != (state == .running), canToggle,
              let command = runtime.command(start: start) else { return }
        let app = preferredApp
        let valid = DockerIO()
        engineOperation = valid
        Task {
            let current = await withCheckedContinuation { continuation in
                detection.async {
                    guard !lifetime.isCancelled, !valid.isCancelled else { continuation.resume(returning: false); return }
                    let safe = DockerLocal.discover(preferredApp: app).active == shown &&
                        DockerLocal.socketPath(for: shown) != nil
                    continuation.resume(returning: safe)
                }
            }
            guard self.lifetime === lifetime, engineOperation === valid else { return }
            engineOperation = nil
            guard current, shown == endpoint else { reloadEngine(); return }
            guard !switchingContext, start != (state == .running) else { return }
            runEngineCommand(command, start: start)
        }
    }

    private func runEngineCommand(_ command: DockerCommand, start: Bool) {
        clearError("engine")
        let io = DockerIO()
        engineOperation = io
        state = start ? .starting : .stopping
        if !start {
            for container in containers ?? [] where container.isActive {
                crashHistory.suppressStop(container.id, until: uptime + 50)
            }
            clearPanelReads()
        }
        deadline = uptime + (start ? 180 : 45)
        startupWindows?.finish()
        startupWindows = nil
        if start { observeStartupWindows(for: command) }
        watch(immediate: start)
        // The socket may settle before the command or the workspace callback returns.
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self, self.engineOperation === io else { return }
            io.cancel()
            self.engineOperation = nil
            self.engineCommandFailed(DockerCommandError.timeout(nil), start: start)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + (start ? 150 : 50), execute: watchdog)
        Task {
            defer {
                watchdog.cancel()
                if engineOperation === io { engineOperation = nil }
            }
            do {
                try await run(command, io: io)
                guard engineOperation === io else { return }
                if state == .stopping { probe() }
            } catch {
                guard engineOperation === io else { return }
                engineCommandFailed(error, start: start)
            }
        }
    }

    private func engineCommandFailed(_ error: Error, start: Bool) {
        deadline = nil
        showError("engine", commandError(error))
        if start, state == .starting {
            state = .unreachable(.command)
            watch()
        } else if !start, state == .stopping {
            probe()
        }
    }

    private func commandError(_ error: Error) -> String {
        switch error {
        case DockerCommandError.exit(let code, let detail):
            return detail ?? tx("Docker command exited with code \(code).", "El comando de Docker terminó con código \(code).")
        case DockerCommandError.timeout(let detail):
            return detail ?? tx("The Docker command timed out.", "Se agotó el tiempo del comando de Docker.")
        case DockerCommandError.system(let code):
            return tx("Couldn't run the Docker command (error \(code)).", "No se pudo ejecutar el comando de Docker (error \(code)).")
        case DockerCommandError.invalidHelp(let name, let detail):
            return detail ?? tx("Couldn't determine if \(name) supports Docker Desktop.", "No se pudo comprobar si \(name) admite Docker Desktop.")
        default:
            return DockerCommandOutput.summary(error.localizedDescription) ??
                tx("Couldn't control Docker Desktop.", "No se pudo controlar Docker Desktop.")
        }
    }

    private func observeStartupWindows(for command: DockerCommand) {
        switch DockerStartupWindowAction.afterStart(runtime: runtime, command: command) {
        case .suggestDockerSetting:
            guard !showsDockerDashboardTip, !UserDefaults.standard.bool(forKey: Self.dashboardTipDismissedKey),
                  DockerStartupWindows.visibleApps(bundles: runtime.quietBundles).isEmpty else { return }
            startupWindows = DockerStartupWindows(bundles: runtime.quietBundles) { [weak self] _ in
                self?.showsDockerDashboardTip = true
                return true
            }
        case .hide:
            startupWindows = DockerStartupWindows(bundles: runtime.quietBundles) { app in
                app.hide()
                return false
            }
        case nil:
            break
        }
    }

    func dismissDockerDashboardTip() {
        UserDefaults.standard.set(true, forKey: Self.dashboardTipDismissedKey)
        showsDockerDashboardTip = false
    }

    func useContext(_ selected: DockerEndpoint) {
        guard let lifetime, selectableContexts.contains(selected),
              !switchingContext, !engineBusy, state != .starting, state != .stopping else { return }
        switchingContext = true
        discoveryID = nil
        clearError("engine")
        Task {
            do {
                try await run(.executable("docker", ["context", "use", "--", selected.context]), io: lifetime)
                guard self.lifetime === lifetime else { return }
                switchingContext = false
                discover()
            } catch {
                guard self.lifetime === lifetime else { return }
                switchingContext = false
                showError("engine", commandError(error))
                discover()
            }
        }
    }

    private func run(_ command: DockerCommand, io: DockerIO) async throws {
        guard !io.isCancelled else { throw CancellationError() }
        switch command {
        case .desktop(let bundle, let start):
            let appPath = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle)?.path
            let selected = try await withCheckedThrowingContinuation { continuation in
                commands.async {
                    continuation.resume(with: Result {
                        try DockerDesktopCLI.command(
                            start: start, bundle: bundle, appPath: appPath, home: NSHomeDirectory(),
                            isExecutable: FileManager.default.isExecutableFile(atPath:),
                            help: { path, args in try Self.runProcess(path, args, io: io, timeout: 3) })
                    })
                }
            }
            guard !io.isCancelled else { throw CancellationError() }
            if start { observeStartupWindows(for: selected) }
            try await run(selected, io: io)
        case .startApp(let bundle, let name, let args):
            if Self.executable(name) != nil {
                do { return try await run(.executable(name, args), io: io) } catch { if io.isCancelled { throw error } }
            }
            try await run(.openHiddenApp(bundle), io: io)
        case .openHiddenApp(let bundle):
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else { throw DockerSocketError.command }
            let options = NSWorkspace.OpenConfiguration()
            options.activates = false
            options.hides = true
            options.addsToRecentItems = false
            _ = try await NSWorkspace.shared.openApplication(at: url, configuration: options)
        case .terminateApp(let bundle):
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundle) {
                guard app.terminate() else { throw DockerSocketError.command }
            }
        case .executable(let name, let args):
            guard let path = name.hasPrefix("/") ? name : Self.executable(name) else { throw DockerSocketError.command }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                commands.async {
                    continuation.resume(with: Result {
                        let timeout: TimeInterval
                        switch args {
                        case ["desktop", "start"]: timeout = 120
                        case ["desktop", "stop"]: timeout = 30
                        default: timeout = 18
                        }
                        try Self.runProcess(path, args, io: io, timeout: timeout).requireSuccess()
                    })
                }
            }
        }
    }

    private nonisolated static func runProcess(_ path: String, _ args: [String], io: DockerIO,
                                               timeout: TimeInterval) throws -> DockerCommandOutput {
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = searchDirectories.joined(separator: ":")
        environment["DOCKER_CONTEXT"] = nil
        environment["DOCKER_HOST"] = nil
        environment["DOCKER_CONFIG"] = NSHomeDirectory() + "/.docker"
        return try DockerProcess.run(path, args, environment: environment, timeout: timeout, isCancelled: { io.isCancelled })
    }

    private nonisolated static var searchDirectories: [String] {
        let home = NSHomeDirectory()
        return ["/opt/homebrew/bin", "/usr/local/bin", home + "/.docker/bin", home + "/.orbstack/bin",
                home + "/.rd/bin", "/Applications/Docker.app/Contents/Resources/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
    }

    private nonisolated static func executable(_ name: String) -> String? {
        searchDirectories.lazy.map { $0 + "/" + name }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func logs(_ container: DockerContainer, shown: DockerListing?) {
        guard let endpoint = actionEndpoint(for: shown) else { return }
        terminal(["logs", "-f", "--tail", "200", "--", container.name], on: endpoint, errorKey: container.id)
    }

    func shell(_ container: DockerContainer, shown: DockerListing?) {
        guard let endpoint = actionEndpoint(for: shown) else { return }
        terminal(["exec", "-it", "--", container.name, "sh", "-c", "command -v bash >/dev/null && exec bash || exec sh"],
                 on: endpoint, errorKey: container.id)
    }

    func login() {
        guard discoveryID == nil, !switchingContext, let endpoint else { return }
        terminal(["login"], on: endpoint, errorKey: "login")
    }

    private func terminal(_ args: [String], on endpoint: DockerEndpoint, errorKey: String) {
        guard let lifetime, let dockerCLI else { return }
        let io = connection
        let app = preferredApp
        detection.async { [weak self] in
            guard !lifetime.isCancelled, !io.isCancelled else { return }
            let active = DockerLocal.discover(preferredApp: app).active?.resolvedPath
            let socket = active == endpoint.resolvedPath ? DockerLocal.socketPath(for: endpoint) : nil
            DispatchQueue.main.async { [weak self] in
                guard let self, self.lifetime === lifetime, self.connection === io, self.panelVisible, !self.switchingContext else { return }
                guard let socket else { self.reloadEngine(); return }
                self.openTerminal(args, cli: dockerCLI, socket: socket, errorKey: errorKey)
            }
        }
    }

    private func openTerminal(_ args: [String], cli: String, socket: String, errorKey: String) {
        do {
            let home = URL(fileURLWithPath: NSHomeDirectory())
            let bundle = Bundle.main.bundleIdentifier ?? "local.cala"
            let directory = home.appendingPathComponent("Library/Caches/\(bundle)/Docker", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let script = directory.appendingPathComponent(UUID().uuidString + ".command")
            let path = dockerShellQuote(Self.searchDirectories.joined(separator: ":"))
            let config = dockerShellQuote(home.appendingPathComponent(".docker").path)
            var body = "#!/bin/zsh -f\n/bin/rm -f -- \"$0\"\nexport PATH=\(path)\nexport DOCKER_CONFIG=\(config)\nunset DOCKER_HOST DOCKER_CONTEXT\n"
            let quotedSocket = dockerShellQuote(socket)
            body += "socket=\(quotedSocket)\n[[ ${socket:A} == \"$socket\" ]] || exit 1\n"
            body += "export DOCKER_HOST=" + dockerShellQuote("unix://" + socket) + "\n"
            body += "exec " + ([cli] + args).map(dockerShellQuote).joined(separator: " ") + "\n"
            try body.write(to: script, atomically: true, encoding: .utf8)
            do {
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
                guard NSWorkspace.shared.open(script) else { throw DockerSocketError.command }
            } catch {
                try? FileManager.default.removeItem(at: script)
                throw error
            }
        } catch {
            showError(errorKey, tx("Couldn't open Terminal.", "No se pudo abrir Terminal."))
        }
    }

    private func clearError(_ key: String) {
        errorWork.removeValue(forKey: key)?.cancel()
        errors[key] = nil
    }

    private func showError(_ key: String, _ message: String) {
        clearError(key)
        errors[key] = message
        guard key != "engine" else { return }
        let work = DispatchWorkItem { [weak self] in self?.clearError(key) }
        errorWork[key] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
    }
}
#endif
