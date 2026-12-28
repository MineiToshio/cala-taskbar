import Combine
import Foundation

protocol NeonQuotaPreferences: AnyObject {
    var config: Config { get set }
}

extension ConfigStore: NeonQuotaPreferences {}

extension NeonQuotaPreferences where Self == ConfigStore {
    static var shared: ConfigStore { ConfigStore.shared }
}

@MainActor
final class NeonQuotaStore: ObservableObject {
    static let shared = NeonQuotaStore()

    typealias Deliver = @MainActor (_ alert: NeonQuota.Alert,
                                    _ isCurrent: @escaping @MainActor () -> Bool,
                                    _ done: @escaping @MainActor (Bool) -> Void) -> Void
    typealias Read = @Sendable (_ cached: NeonQuotaReader.Tool?, _ previous: NeonQuota.Snapshot?) async
        -> NeonQuotaReader.Outcome

    @Published private(set) var connected: Bool
    @Published private(set) var connecting = false
    @Published private(set) var refreshing = false
    @Published private(set) var snapshot: NeonQuota.Snapshot?
    @Published private(set) var problem: NeonProblem?
    @Published private(set) var toolName: String?
    @Published private(set) var toolChecked = false
    @Published private(set) var bar: NeonQuota.BarItem?
    var deliver: Deliver = { _, _, done in done(false) }

    private enum ReadKind { case connect, refresh }

    private static let recordsKey = "neonAlertRecords"
    private let config: NeonQuotaPreferences
    private let defaults: UserDefaults
    private let now: () -> Date
    private let read: Read
    private let locateOnDisk: @Sendable () -> NeonQuotaReader.Tool?
    private let isExecutable: @Sendable (NeonQuotaReader.Tool) -> Bool
    private let waitForTick: @Sendable () async throws -> Void
    private let processScope: ToolProcess.GroupScope?
    private var shuttingDown = false

    private var active = false
    private var generation = UUID()
    private var timer: Task<Void, Never>?
    private var worker: Task<ReadResult, Never>?
    private var pendingRead: ReadKind?
    private var toolCheck: UUID?
    private var lastAttempt: Date?
    private var failures = 0
    private var tool: NeonQuotaReader.Tool?
    private var records: [String: NeonQuota.AlertRecord]?
    private var pendingAlerts: [String: UUID] = [:]

    private struct ReadResult: Sendable {
        let outcome: NeonQuotaReader.Outcome
        let storedRecords: [String: NeonQuota.AlertRecord]?
    }

    convenience init(config: ConfigStore = .shared, defaults: UserDefaults = .standard,
                     now: @escaping () -> Date = Date.init, read: Read? = nil) {
        let scope = ToolProcess.GroupScope()
        self.init(config: config, defaults: defaults, now: now, read: read ?? Self.liveRead(scope),
                  locateOnDisk: { NeonQuotaReader.locateOnDisk(home: NSHomeDirectory()) }, processScope: scope)
    }

    init(config: NeonQuotaPreferences, defaults: UserDefaults, now: @escaping () -> Date,
         read: @escaping Read,
         locateOnDisk: @escaping @Sendable () -> NeonQuotaReader.Tool? = { NeonQuotaReader.locateOnDisk(home: NSHomeDirectory()) },
         isExecutable: @escaping @Sendable (NeonQuotaReader.Tool) -> Bool = { NeonQuotaReader.executable($0) },
         waitForTick: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(60)) },
         processScope: ToolProcess.GroupScope? = nil) {
        self.config = config
        self.defaults = defaults
        self.now = now
        self.read = read
        self.locateOnDisk = locateOnDisk
        self.isExecutable = isExecutable
        self.waitForTick = waitForTick
        self.processScope = processScope
        connected = config.config.neonConnected
    }

    private static func liveRead(_ runner: ToolProcess.GroupScope) -> Read {
        { cached, previous in
            let home = NSHomeDirectory()
            return NeonQuotaReader.read(cached: cached, previous: previous, home: home,
                                       inherited: ProcessInfo.processInfo.environment, runner: runner,
                                       locate: { NeonQuotaReader.locate(home: home, deep: $0, runner: runner) },
                                       now: Date.init, isCancelled: { Task.isCancelled })
        }
    }

    func start() {
        guard !active, !shuttingDown else { return }
        active = true
        startTimer()
        tick()
    }

    func stop() {
        active = false
        timer?.cancel()
        timer = nil
        if worker != nil { lastAttempt = nil }
        cancelRead()
    }

    func shutdown() {
        guard !shuttingDown else { return }
        shuttingDown = true
        processScope?.close()
        stop()
    }

    func panelOpened() {
        let date = now()
        updateBar(at: date)
        guard active, connected else { return }
        if problem == .rateLimited {
            if automaticReadDue(at: date) { readIfIdle(.refresh) }
        } else if lastAttempt.map({ date < $0 || date.timeIntervalSince($0) > 600 }) ?? true {
            readIfIdle(.refresh)
        }
    }

    func refresh() {
        guard active, connected else { return }
        readIfIdle(.refresh)
    }

    func connect() {
        guard !connected else { return }
        readIfIdle(.connect)
    }

    func disconnect() {
        cancelRead()
        pendingAlerts.removeAll()
        tool = nil
        toolCheck = nil
        toolName = nil
        toolChecked = false
        timer?.cancel()
        timer = nil
        connected = false
        config.config.neonConnected = false
        snapshot = nil
        problem = nil
        lastAttempt = nil
        failures = 0
        records = [:]
        defaults.removeObject(forKey: Self.recordsKey)
        updateBar(at: now())
        checkTool()
    }

    func checkTool() {
        guard toolCheck == nil, !shuttingDown else { return }
        let id = UUID()
        toolCheck = id
        let lookup = locateOnDisk
        let cached = tool
        let isExecutable = self.isExecutable
        let task = Task.detached(priority: .utility) {
            cached.flatMap { isExecutable($0) ? $0 : nil } ?? lookup()
        }
        Task { [weak self] in
            let found = await task.value
            guard let self, toolCheck == id else { return }
            toolCheck = nil
            toolName = found?.name
            toolChecked = true
        }
    }

    private func startTimer() {
        guard active, connected, timer == nil else { return }
        let waitForTick = self.waitForTick
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await waitForTick() } catch { return }
                guard !Task.isCancelled, let self else { return }
                tick()
            }
        }
    }

    private func tick() {
        let date = now()
        updateBar(at: date)
        if active, connected, automaticReadDue(at: date) { readIfIdle(.refresh) }
    }

    private func automaticReadDue(at date: Date) -> Bool {
        guard let lastAttempt else { return true }
        return date < lastAttempt || date >= NeonQuota.nextAutomaticRead(lastAttempt: lastAttempt, failures: failures)
    }

    private func updateBar(at date: Date) {
        let next = NeonQuota.barItem(snapshot, now: date)
        if bar != next { bar = next }
    }

    private func cancelRead() {
        generation = UUID()
        worker?.cancel()
        pendingRead = nil
        connecting = false
        refreshing = false
    }

    private func readIfIdle(_ kind: ReadKind) {
        guard !shuttingDown, config.config.place(trayNeon) != .hidden else { return }
        if let worker {
            // Keep the slot until the cancelled task and its process group have finished.
            if worker.isCancelled {
                pendingRead = kind
                connecting = kind == .connect
                refreshing = kind == .refresh
            }
            return
        }

        connecting = kind == .connect
        refreshing = kind == .refresh
        let started = now()
        let startedUptime = ProcessInfo.processInfo.systemUptime
        lastAttempt = started
        let id = generation
        let read = self.read
        let cached = tool
        let previous = snapshot
        let data = records == nil ? defaults.data(forKey: Self.recordsKey) : nil
        let task = Task.detached(priority: .utility) {
            let saved = data.flatMap { try? JSONDecoder().decode([String: NeonQuota.AlertRecord].self, from: $0) }
            let outcome = await read(cached, previous)
            return ReadResult(outcome: outcome, storedRecords: saved)
        }
        worker = task
        Task { [weak self] in
            let result = await task.value
            guard let self else { return }
            worker = nil
            if generation == id {
                if config.config.place(trayNeon) != .hidden {
                    apply(result, kind: kind, elapsed: ProcessInfo.processInfo.systemUptime - startedUptime)
                } else {
                    lastAttempt = nil
                }
                connecting = false
                refreshing = false
            }
            if let next = pendingRead {
                pendingRead = nil
                readIfIdle(next)
            }
        }
    }

    private func apply(_ result: ReadResult, kind: ReadKind, elapsed: TimeInterval) {
        switch result.outcome {
        case .cancelled:
            return
        case .incomplete(let value, let found, let failure):
            snapshot = value
            tool = found
            toolCheck = nil
            toolName = found.name
            toolChecked = true
            failures = min(failures + 1, 8)
            problem = failure
            log("neon: read failed \(failure)")
        case .failure(let failure):
            failures = min(failures + 1, 8)
            problem = failure
            if failure == .toolMissing {
                tool = nil
                toolCheck = nil
                toolName = nil
                toolChecked = true
            }
            log("neon: read failed \(failure)")
        case .success(let value, let found):
            failures = 0
            problem = nil
            tool = found
            toolCheck = nil
            toolName = found.name
            toolChecked = true
            snapshot = value
            if kind == .connect {
                config.config.neonConnected = true
                connected = true
                records = [:]
                startTimer()
            }
            if records == nil { records = result.storedRecords ?? [:] }
            planAlerts(for: value)
            let unread = value.unreadOrgs + value.unreadProjects
            log("neon: read ok orgs=\(value.orgCount) projects=\(value.projects.count) unread=\(unread) ms=\(Int(elapsed * 1_000))")
        }
        updateBar(at: now())
    }

    private func saveRecords(_ next: [String: NeonQuota.AlertRecord]) {
        guard records != next else { return }
        records = next
        if let data = try? JSONEncoder().encode(next) { defaults.set(data, forKey: Self.recordsKey) }
    }

    private func planAlerts(for snapshot: NeonQuota.Snapshot) {
        let plan = NeonQuota.planAlerts(snapshot, records: records ?? [:], now: now())
        var next = plan.records
        guard config.config.neonNotify else {
            for alert in plan.alerts {
                next[alert.key] = .init(cycleEnd: alert.cycleEnd, level: alert.level)
            }
            saveRecords(next)
            return
        }
        saveRecords(next)
        for alert in plan.alerts { offer(alert) }
    }

    private func offer(_ alert: NeonQuota.Alert) {
        guard pendingAlerts[alert.key] == nil else { return }
        let generation = self.generation
        let delivery = UUID()
        pendingAlerts[alert.key] = delivery
        var sent = alert
        deliver(alert, { [weak self] in
            guard let self, self.generation == generation, pendingAlerts[alert.key] == delivery,
                  let latest = currentAlert(for: alert) else { return false }
            sent = latest
            return true
        }, { [weak self] delivered in
            guard let self, pendingAlerts[alert.key] == delivery else { return }
            pendingAlerts[alert.key] = nil
            if delivered { recordDelivery(sent) }
            guard active, connected, config.config.place(trayNeon) != .hidden,
                  config.config.neonNotify, let snapshot else { return }
            let plan = NeonQuota.planAlerts(snapshot, records: records ?? [:], now: now())
            if let pending = plan.alerts.first(where: {
                $0.key == alert.key && ($0.level != alert.level || !NeonQuota.sameCycle($0.cycleEnd, alert.cycleEnd))
            }) {
                offer(pending)
            }
        })
    }

    func currentAlert(for offer: NeonQuota.Alert) -> NeonQuota.Alert? {
        guard active, connected, config.config.place(trayNeon) != .hidden,
              config.config.neonNotify, let snapshot else { return nil }
        return NeonQuota.planAlerts(snapshot, records: records ?? [:], now: now()).alerts.first {
            $0.key == offer.key && $0.level == offer.level && NeonQuota.sameCycle($0.cycleEnd, offer.cycleEnd)
        }
    }

    private func recordDelivery(_ alert: NeonQuota.Alert) {
        // A confirmed alert may replace an older record even when Neon moved the cycle end back.
        // A callback from an obsolete cycle must never overwrite the latest cycle.
        guard let project = snapshot?.projects.first(where: {
            NeonQuota.alertKey(projectID: $0.id, metric: alert.metric) == alert.key
        }), let end = project.cycle?.end, NeonQuota.sameCycle(end, alert.cycleEnd) else { return }
        var next = records ?? [:]
        if let saved = next[alert.key], NeonQuota.sameCycle(saved.cycleEnd, end), alert.level <= saved.level { return }
        next[alert.key] = .init(cycleEnd: end, level: alert.level)
        saveRecords(next)
    }
}
