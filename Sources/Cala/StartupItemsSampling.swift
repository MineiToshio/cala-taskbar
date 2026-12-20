import Foundation
import Darwin

enum StartupLiveSampler {
    private static let timebase: mach_timebase_info_data_t = {
        var value = mach_timebase_info_data_t()
        mach_timebase_info(&value)
        return value
    }()

    static func schedule(on queue: DispatchQueue, matcher: StartupLiveMatcher, cancel: ModuleCancellation,
                         deliver: @escaping @MainActor @Sendable ([String: StartupLiveState]) -> Void) {
        schedule(on: queue, matcher: matcher, cancel: cancel, previous: nil, cache: StartupExecutableCache(), deliver: deliver)
    }

    private static func schedule(on queue: DispatchQueue, matcher: StartupLiveMatcher, cancel: ModuleCancellation,
                                 previous: StartupLiveSample?, cache: StartupExecutableCache,
                                 deliver: @escaping @MainActor @Sendable ([String: StartupLiveState]) -> Void) {
        let delay = previous.map { max(0, $0.nextCapture - ProcessInfo.processInfo.systemUptime) } ?? 0
        queue.asyncAfter(deadline: .now() + delay) {
            guard !cancel.isCancelled else { return }
            var updatedCache = cache
            let current = capture(matcher, cancel: cancel, cache: &updatedCache)
            guard !cancel.isCancelled else { return }
            let states = current.states(since: previous)
            DispatchQueue.main.async {
                if !cancel.isCancelled { deliver(states) }
            }
            schedule(on: queue, matcher: matcher, cancel: cancel, previous: current, cache: updatedCache, deliver: deliver)
        }
    }

    static func capture(_ matcher: StartupLiveMatcher, cancel: ModuleCancellation,
                        cache: inout StartupExecutableCache) -> StartupLiveSample {
        let jobs = matcher.hasAgents ? launchJobs(cancel: cancel) : [:]
        let parentTable = SystemMonitor.processTable(includeShortNames: true)
        let pids = parentTable.flatMap { $0.isEmpty ? nil : Array($0.keys) }
            ?? WorktreeProcessUsage.processIDs().flatMap { $0.isEmpty ? nil : $0 }
        let volumes = StartupScanner.mountedVolumes()
        let homes = [NSHomeDirectory()]
        func stamp(_ path: String) -> StartupExecutableStamp? {
            guard StartupRules.protection(of: path, mountedVolumes: volumes, protectedHomes: homes) == nil else { return nil }
            return StartupDisk.executableStamp(path)
        }
        let current = matcher.revalidated { path in
            if cancel.isCancelled { return nil }
            let currentStamp = stamp(path)
            return cache.validatedID(at: path, stamp: currentStamp) {
                let kind = StartupDisk.executableKind(path)
                return stamp(path) == currentStamp ? kind : .unreadable
            }
        }
        var executables: [Data: StartupLiveMatcher.Executable] = [:]
        var candidates: [Int32: StartupLiveMatcher.Candidate] = [:]
        var births: [Int32: ProcessBirth] = [:]
        for pid in pids ?? [] {
            if cancel.isCancelled { break }
            let info = processInfo(pid)
            if let info, info.pbi_status == SZOMB { continue }
            births[pid] = info.map(ProcessBirth.init)
            let path = executablePath(pid)
            let executable: StartupLiveMatcher.Executable?
            if let path {
                let key = Data(path.utf8)
                if let cached = executables[key] {
                    executable = cached
                } else {
                    let normalized = StartupRules.normalize(path)
                    let identified = StartupLiveMatcher.Executable.identify(path, directID: stamp(normalized)?.id) {
                        guard let resolved = StartupRules.resolve(path, mountedVolumes: volumes,
                                                                  fs: DarwinFileProbe(), protectedHomes: homes).resolved
                        else { return nil }
                        return .init(path: StartupRules.normalize(resolved), fileID: StartupDisk.executableID(resolved))
                    }
                    executables[key] = identified
                    executable = identified
                }
            } else {
                executable = nil
            }
            candidates[pid] = .init(parent: info.map { Int32($0.pbi_ppid) } ?? parentTable?[pid]?.parent,
                                    executable: executable,
                                    shortName: path == nil ? shortName(info) ?? parentTable?[pid]?.shortName : nil)
        }

        let attribution = current.attribute(candidates, jobs: jobs, enumerated: pids != nil)
        var lost: Set<String> = []
        var readings: [Int32: StartupLiveSample.Reading] = [:]
        for (pid, itemID) in attribution.owners {
            if cancel.isCancelled { break }
            let uptime = ProcessInfo.processInfo.systemUptime
            errno = 0
            let metrics = SystemMonitor.rusageCounters(pid, timebase: timebase)
            let usageError = errno
            let replaced = births[pid].map { birth in processInfo(pid).map(ProcessBirth.init) != birth } ?? false
            if replaced || (metrics == nil && usageError == ESRCH) {
                lost.insert(itemID)
                guard attribution.launchRoots.contains(pid) else { continue }
                // launchd saw this root, but its resource reading can't be tied to the same process.
                readings[pid] = .init(itemID: itemID, path: nil, fileID: nil, uptime: uptime, metrics: nil)
                continue
            }
            let executable = candidates[pid]?.executable
            readings[pid] = .init(itemID: itemID, path: executable?.path, fileID: executable?.fileID,
                                  uptime: uptime, metrics: metrics)
        }
        return StartupLiveSample(processes: readings, attribution: attribution, lost: lost,
                                 finishedAt: ProcessInfo.processInfo.systemUptime, observedPIDs: Set(candidates.keys))
    }

    private static func launchJobs(cancel: ModuleCancellation) -> [String: StartupLaunchJob]? {
        let result = ToolProcess.live.run(ToolCommand(executable: "/bin/launchctl", arguments: ["list"], timeout: 1),
                                          environment: [:], cwd: "/", isCancelled: { cancel.isCancelled })
        return StartupLaunchJob.query(result.stdout, status: result.status, timedOut: result.timedOut,
                                      launchFailed: result.launchFailed, stdoutComplete: result.stdoutComplete)
    }

    private static func executablePath(_ pid: pid_t) -> String? {
        errno = 0
        let path = WorktreeProcessUsage.executablePath(pid)
        let error = errno
        return StartupLiveMatcher.executablePath(vnode: path, error: error) {
            var mib = [CTL_KERN, KERN_PROCARGS2, pid]
            var bytes = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
            var size = bytes.count
            guard sysctl(&mib, UInt32(mib.count), &bytes, &size, nil, 0) == 0, size <= bytes.count else { return nil }
            return bytes.prefix(size)
        }
    }

    private static func shortName(_ info: proc_bsdinfo?) -> Data? {
        guard var info else { return nil }
        return withUnsafeBytes(of: &info.pbi_comm) { Data($0.prefix(16).prefix { $0 != 0 }) }
    }

    private struct ProcessBirth: Equatable {
        let seconds: UInt64
        let microseconds: UInt64

        init(_ info: proc_bsdinfo) {
            seconds = info.pbi_start_tvsec
            microseconds = info.pbi_start_tvusec
        }
    }

    private static func processInfo(_ pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size && info.pbi_pid == pid ? info : nil
    }

}
