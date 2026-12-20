import Foundation

struct StartupWindowVisibility {
    enum Event {
        case shown, becameKey, miniaturized, deminiaturized, closed
        case occlusionChanged(visible: Bool)
    }

    private var isOpen = false
    private var isMiniaturized = false

    mutating func update(_ event: Event) -> Bool {
        switch event {
        case .shown:
            isOpen = true
            isMiniaturized = false
        case .becameKey:
            break
        case .miniaturized:
            isMiniaturized = true
        case .deminiaturized:
            isMiniaturized = false
        case .closed:
            isOpen = false
        case .occlusionChanged(let visible):
            return isOpen && !isMiniaturized && visible
        }
        return isOpen && !isMiniaturized
    }
}

extension StartupScanResult {
    func liveSummary(for states: [String: StartupLiveState], lang: String? = appLanguage) -> String? {
        let jobStates = items.compactMap { item -> StartupLiveState? in
            guard case .job = item.definition else { return nil }
            return states[item.id, default: .unknown]
        }
        return StartupText.liveSummary(jobStates, complete: isComplete, lang: lang)
    }
}

enum StartupLiveState: Equatable, Sendable {
    // CPU coverage is tracked separately from memory and process ownership.
    case running(memoryBytes: UInt64?, cpuPercent: Double?, processCount: Int,
                 complete: Bool = true, cpuComplete: Bool = true)
    case notRunning
    case unknown

    static func group(_ states: [Self]) -> Self? {
        var memory: UInt64? = states.contains(.unknown) ? nil : 0
        var cpu: Double? = states.contains(.unknown) ? nil : 0
        var running = 0
        var count = 0
        for case .running(let bytes, let percent, let processes, let complete, let cpuComplete) in states {
            memory = complete ? memory.flatMap { sum in bytes.map { sum + $0 } } : nil
            cpu = cpuComplete ? cpu.flatMap { sum in percent.map { sum + $0 } } : nil
            running += 1
            count += processes
        }
        return running < 2 ? nil : .running(memoryBytes: memory, cpuPercent: cpu, processCount: count)
    }
}

struct StartupExecutableID: Hashable, Sendable {
    let device: Int32
    let inode: UInt64
}

enum StartupExecutableKind: Equatable { case binary, script, unreadable }

struct StartupExecutableStamp: Equatable {
    let id: StartupExecutableID
    let seconds: Int
    let nanoseconds: Int
}

struct StartupExecutableCache {
    private var entries: [String: (StartupExecutableStamp, StartupExecutableKind)] = [:]

    mutating func validatedID(at path: String, stamp: StartupExecutableStamp?,
                              kind: () -> StartupExecutableKind) -> StartupExecutableID? {
        guard let stamp else {
            entries.removeValue(forKey: path)
            return nil
        }
        if let (previous, kind) = entries[path], stamp == previous {
            return kind == .binary ? stamp.id : nil
        }
        let result = kind()
        // Retry transient read errors during the next capture.
        if result == .unreadable { entries.removeValue(forKey: path) }
        else { entries[path] = (stamp, result) }
        return result == .binary ? stamp.id : nil
    }
}

struct StartupLaunchJob: Equatable {
    let pid: Int32?
    let status: Int32

    static func query(_ output: String, status: Int32 = 0, timedOut: Bool = false,
                      launchFailed: Bool = false, stdoutComplete: Bool = true) -> [String: Self]? {
        guard status == 0, !timedOut, !launchFailed, stdoutComplete else { return nil }
        var jobs: [String: Self] = [:]
        var header = false
        for line in output.split(whereSeparator: \.isNewline) {
            let words = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
            if words.isEmpty { continue }
            if words == ["PID", "Status", "Label"] {
                header = true
                continue
            }
            let tabbed = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            let useTabs = tabbed.count == 3 && !tabbed[0].contains(where: \.isWhitespace)
                && Int32(tabbed[1].trimmingCharacters(in: .whitespaces)) != nil
            let fields = useTabs ? tabbed : words
            guard fields.count == 3, let status = Int32(fields[1].trimmingCharacters(in: .whitespaces)) else { return nil }
            let pid = Int32(fields[0]).flatMap { $0 > 0 ? $0 : nil }
            let label = useTabs ? String(fields[2]) : String(fields[2].drop(while: \.isWhitespace))
            guard !label.isEmpty, fields[0] == "-" || pid != nil, jobs[label] == nil else { return nil }
            jobs[label] = Self(pid: pid, status: status)
        }
        return header || !jobs.isEmpty ? jobs : nil
    }
}

enum StartupLiveSource: String { case launchd, path = "ruta" }

struct StartupLiveAttribution {
    let owners: [Int32: String]
    let sources: [String: StartupLiveSource]
    let uncertain: Set<String>
    let launchRoots: Set<Int32>
}

struct StartupLiveSample {
    static let rest: TimeInterval = 3

    struct Reading {
        let itemID: String
        let path: String?
        let fileID: StartupExecutableID?
        let uptime: TimeInterval
        let metrics: (counters: EnergyCounters, memoryBytes: UInt64)?

        func cpu(since before: Self) -> Double? {
            let elapsed = uptime - before.uptime
            guard itemID == before.itemID, let current = metrics?.counters, let old = before.metrics?.counters,
                  SystemRules.deltaWindowUsable(elapsed: elapsed), elapsed <= 4 else { return nil }
            if current.start != old.start { return 0 } // The PID now belongs to a new process.
            if let fileID, let oldID = before.fileID, fileID != oldID { return nil }
            return current.cpuPercent(since: old, elapsed: elapsed)
        }
    }

    let processes: [Int32: Reading]
    let attribution: StartupLiveAttribution
    var lost: Set<String> = []
    var finishedAt: TimeInterval = 0
    var observedPIDs: Set<Int32> = []

    var nextCapture: TimeInterval { finishedAt + Self.rest }

    func states(since previous: Self? = nil) -> [String: StartupLiveState] {
        var totals: [String: StartupLiveTotal] = [:]
        for (pid, process) in processes {
            let id = process.itemID
            var cpu: Double?
            if let previous, previous.attribution.sources[id] == attribution.sources[id],
               !previous.attribution.uncertain.contains(id), !previous.lost.contains(id) {
                if let before = previous.processes[pid] {
                    cpu = process.cpu(since: before)
                } else if process.metrics != nil, !previous.observedPIDs.contains(pid),
                          (SystemRules.minDeltaWindow...4).contains(process.uptime - previous.finishedAt) {
                    cpu = 0
                }
            }
            totals[id, default: StartupLiveTotal()].add(memory: process.metrics?.memoryBytes, cpu: cpu)
        }
        return attribution.sources.reduce(into: [:]) { states, entry in
            let id = entry.key
            let certain = !attribution.uncertain.contains(id) && !lost.contains(id)
            states[id] = totals[id]?.running(hasBaseline: previous != nil, ownershipComplete: certain)
                ?? (certain ? .notRunning : .unknown)
        }
    }
}

struct StartupLiveMatcher: Sendable {
    struct Executable {
        let path: String
        let fileID: StartupExecutableID?

        static func identify(_ path: String, directID: StartupExecutableID?, resolve: () -> Self?) -> Self {
            let direct = Self(path: StartupRules.normalize(path), fileID: directID)
            // Without an identity, even a basename different from every configured target can be an alias.
            return directID == nil ? resolve() ?? direct : direct
        }
    }

    struct Candidate {
        let parent: Int32?
        let executable: Executable?
        let shortName: Data?
    }

    private var programs: [Data: Set<String>] = [:]
    private var expected: [String: StartupExecutableID] = [:]
    private var names: [Data: Set<String>] = [:]
    private var prepared: Set<String> = []
    private var agentLabels: [String: [String]] = [:]
    private(set) var visible: Set<String> = []

    var hasAgents: Bool { !agentLabels.isEmpty }

    init(_ items: [StartupItem]) {
        for item in items {
            guard case .job(let job) = item.definition else { continue }
            visible.insert(item.id)
            if item.domain != .daemons { agentLabels[job.label, default: []].append(item.id) }
            guard let program = item.resolvedProgram, item.interpreter == nil,
                  item.executableKind == .binary, item.target == .present else { continue }
            let path = StartupRules.normalize(program)
            prepared.insert(item.id)
            names[Self.shortName(path), default: []].insert(item.id)
            programs[Data(path.utf8), default: []].insert(item.id)
            expected[item.id] = item.executableID
        }
    }

    private static func shortName(_ path: String) -> Data {
        Data((path as NSString).lastPathComponent.utf8.prefix(16))
    }

    func revalidated(identity: (String) -> StartupExecutableID?) -> Self {
        var result = self
        for (path, ids) in programs {
            if let file = identity(String(decoding: path, as: UTF8.self)) {
                for id in ids { result.expected[id] = file }
            } else {
                result.prepared.subtract(ids)
            }
        }
        return result
    }

    static func executablePath(vnode: String, error: Int32, execRecord: () -> ArraySlice<UInt8>?) -> String? {
        if !vnode.isEmpty { return vnode }
        guard error == ENOENT || error == EPERM || error == EACCES, let payload = execRecord() else { return nil }
        // KERN_PROCARGS2 starts with argc and the recorded exec path, followed by argv and environment.
        let record = payload.dropFirst(MemoryLayout<Int32>.size)
        guard let end = record.firstIndex(of: 0),
              let path = String(bytes: record[..<end], encoding: .utf8), StartupRules.isAbsolute(path) else { return nil }
        return path
    }

    func attribute(_ candidates: [Int32: Candidate], jobs: [String: StartupLaunchJob]?,
                   enumerated: Bool = true) -> StartupLiveAttribution {
        var sources = Dictionary(uniqueKeysWithValues: visible.map { ($0, StartupLiveSource.path) })
        var uncertain = visible.subtracting(prepared)
        var claims: [Int32: Set<String>] = [:]
        for (label, ids) in agentLabels {
            if jobs != nil, jobs?[label] == nil { continue }
            for id in ids { sources[id] = .launchd }
            guard let job = jobs?[label] else {
                uncertain.formUnion(ids)
                continue
            }
            if let pid = job.pid { claims[pid, default: []].formUnion(ids) }
            else { uncertain.subtract(ids) }
        }
        var launchRoots: [Int32: String] = [:]
        for (pid, ids) in claims {
            if ids.count == 1, let id = ids.first {
                launchRoots[pid] = id
                if enumerated { uncertain.remove(id) } else { uncertain.insert(id) }
            } else {
                uncertain.formUnion(ids)
            }
        }
        var children: [Int32: [Int32]] = [:]
        for (pid, candidate) in candidates {
            if let parent = candidate.parent, parent != pid { children[parent, default: []].append(pid) }
        }
        let reserved = Set(claims.keys)
        var owners = launchRoots
        Self.includeDescendants(of: Array(launchRoots.keys), children: children, reserved: reserved, owners: &owners)

        let eligible = prepared.filter { sources[$0] == .path }
        if !enumerated { uncertain.formUnion(eligible) }
        var identities: [StartupExecutableID: Set<String>] = [:]
        for id in eligible {
            if let file = expected[id] { identities[file, default: []].insert(id) }
        }
        var matches: [Int32: String] = [:]
        for (pid, candidate) in candidates where owners[pid] == nil && !reserved.contains(pid) {
            guard let file = candidate.executable else { continue }
            let exact = (programs[Data(file.path.utf8)] ?? []).intersection(eligible)
            let conflicts = exact.filter { id in
                guard let known = expected[id], let observed = file.fileID else { return false }
                return known != observed
            }
            uncertain.formUnion(conflicts)
            let byID = file.fileID.flatMap { identities[$0] } ?? []
            let possible = exact.subtracting(conflicts).union(byID)
            if possible.count == 1 { matches[pid] = possible.first }
            else { uncertain.formUnion(possible) }
        }
        let rootless = Self.rootless(candidates)
        var roots: [Int32] = []
        for (pid, owner) in matches {
            guard !rootless.contains(pid) else {
                uncertain.insert(owner)
                continue
            }
            if candidates[pid]?.parent.flatMap({ matches[$0] }) != owner {
                owners[pid] = owner
                roots.append(pid)
            }
        }
        Self.includeDescendants(of: roots, children: children, reserved: reserved, owners: &owners)
        for (pid, candidate) in candidates where owners[pid] == nil && !reserved.contains(pid) && candidate.executable == nil {
            if let name = candidate.shortName, let possible = names[name] {
                uncertain.formUnion(possible.intersection(eligible))
            }
        }
        return StartupLiveAttribution(owners: owners, sources: sources, uncertain: uncertain,
                                      launchRoots: Set(launchRoots.keys))
    }

    private static func rootless(_ candidates: [Int32: Candidate]) -> Set<Int32> {
        var checked: Set<Int32> = []
        var rootless: Set<Int32> = []
        for pid in candidates.keys where !checked.contains(pid) {
            var chain: Set<Int32> = []
            var next: Int32? = pid
            while let current = next, let candidate = candidates[current], !checked.contains(current) {
                guard chain.insert(current).inserted else { break }
                next = candidate.parent
            }
            if let next, chain.contains(next) || rootless.contains(next) { rootless.formUnion(chain) }
            checked.formUnion(chain)
        }
        return rootless
    }

    private static func includeDescendants(of roots: [Int32], children: [Int32: [Int32]],
                                           reserved: Set<Int32>,
                                           owners: inout [Int32: String]) {
        var pending = roots
        while let pid = pending.popLast(), let owner = owners[pid] {
            for child in children[pid] ?? [] where owners[child] == nil && !reserved.contains(child) {
                owners[child] = owner
                pending.append(child)
            }
        }
    }
}

private struct StartupLiveTotal {
    private var memory: UInt64 = 0
    private var cpu: Double = 0
    private var memoryCount = 0
    private var cpuCount = 0
    private var count = 0

    mutating func add(memory: UInt64?, cpu: Double?) {
        count += 1
        if let memory {
            self.memory += memory
            memoryCount += 1
        }
        if let cpu {
            self.cpu += cpu
            cpuCount += 1
        }
    }

    func running(hasBaseline: Bool, ownershipComplete: Bool) -> StartupLiveState {
        .running(memoryBytes: ownershipComplete && memoryCount > 0 ? memory : nil,
                 cpuPercent: ownershipComplete && cpuCount > 0 ? cpu : nil,
                 processCount: count, complete: ownershipComplete && (memoryCount == 0 || memoryCount == count),
                 cpuComplete: ownershipComplete && memoryCount > 0 && (!hasBaseline || cpuCount == count))
    }
}
