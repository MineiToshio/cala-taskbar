import Combine
import Foundation

@MainActor
final class NeonQuotaStore: ObservableObject {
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
    private let config: ConfigStore
    private let defaults: UserDefaults
    private let now: () -> Date
    private let read: Read
    private let locateOnDisk: @Sendable () -> NeonQuotaReader.Tool?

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
        self.init(config: config, defaults: defaults, now: now, read: read ?? Self.liveRead,
                  locateOnDisk: { NeonQuotaReader.locateOnDisk(home: NSHomeDirectory()) })
    }

    init(config: ConfigStore, defaults: UserDefaults, now: @escaping () -> Date,
         read: @escaping Read, locateOnDisk: @escaping @Sendable () -> NeonQuotaReader.Tool?) {
        self.config = config
        self.defaults = defaults
        self.now = now
        self.read = read
        self.locateOnDisk = locateOnDisk
        connected = config.config.neonConnected
    }

    private static let liveRead: Read = { cached, previous in
        let home = NSHomeDirectory()
        let runner = ToolProcess.live
        return NeonQuotaReader.read(cached: cached, previous: previous, home: home,
                                   inherited: ProcessInfo.processInfo.environment, runner: runner,
                                   locate: { NeonQuotaReader.locate(home: home, deep: $0, runner: runner) },
                                   now: Date.init, isCancelled: { Task.isCancelled })
    }

    func start() {
        guard !active else { return }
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
    }

    func checkTool() {
        guard toolCheck == nil else { return }
        let id = UUID()
        toolCheck = id
        let lookup = locateOnDisk
        let task = Task.detached(priority: .utility) { lookup() }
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
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                self?.tick()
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
        pendingAlerts.removeAll()
        connecting = false
        refreshing = false
    }

    private func readIfIdle(_ kind: ReadKind) {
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
                apply(result, kind: kind, elapsed: ProcessInfo.processInfo.systemUptime - startedUptime)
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
        let generation = self.generation
        for alert in plan.alerts where pendingAlerts[alert.key] == nil {
            let delivery = UUID()
            pendingAlerts[alert.key] = delivery
            deliver(alert, { [weak self] in
                guard let self, self.generation == generation, pendingAlerts[alert.key] == delivery else { return false }
                return canDeliver(alert)
            }, { [weak self] delivered in
                guard let self, self.generation == generation, pendingAlerts[alert.key] == delivery else { return }
                pendingAlerts[alert.key] = nil
                if delivered { recordDelivery(alert) }
            })
        }
    }

    private func canDeliver(_ alert: NeonQuota.Alert) -> Bool {
        guard connected, config.config.neonNotify, let snapshot else { return false }
        // Replan from the latest snapshot so an old callback cannot deliver an outdated level.
        return NeonQuota.planAlerts(snapshot, records: records ?? [:], now: now()).alerts.contains {
            $0.key == alert.key && $0.level == alert.level && NeonQuota.sameCycle($0.cycleEnd, alert.cycleEnd)
        }
    }

    private func recordDelivery(_ alert: NeonQuota.Alert) {
        var next = records ?? [:]
        if let saved = next[alert.key] {
            if NeonQuota.sameCycle(saved.cycleEnd, alert.cycleEnd) {
                guard alert.level > saved.level else { return }
            } else if saved.cycleEnd > alert.cycleEnd {
                return
            }
        }
        next[alert.key] = .init(cycleEnd: alert.cycleEnd, level: alert.level)
        saveRecords(next)
    }
}
