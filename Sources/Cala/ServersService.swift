import Foundation
import AppKit
import Darwin

/// Reads this user's listening TCP sockets with libproc (no `lsof`, no admin rights) and keeps the list of local
/// servers for the tray. It scans every 10 s in the background for the tray count, and every 2 s while the panel is
/// open. A scan takes a few milliseconds.
@MainActor
final class ServersService: ObservableObject {
    static let shared = ServersService()

    /// nil until the first scan finishes.
    @Published private(set) var servers: [LocalServer]?
    /// Servers that were sent SIGTERM and have not exited yet.
    @Published private(set) var stopping: Set<Int32> = []
    /// Servers that ignored SIGTERM: the panel offers Force Quit.
    @Published private(set) var stubborn: Set<Int32> = []
    /// Servers that Homebrew starts again after a stop.
    @Published private(set) var homebrewKept: Set<Int32> = []
    /// Servers already looked up since the panel opened, so each one is read once.
    private var homebrewChecked: [Int32: ServerStart] = [:]

    /// Folders where this user keeps projects: the parents of every project a server ran in, remembered across
    /// launches, plus the usual names. A database whose data lives elsewhere links to a project here by name.
    private var roots: [String] = {
        let home = NSHomeDirectory()
        let usual = ["Projects", "Proyectos", "Developer", "Code", "code", "dev", "src", "repos", "work", "GitHub",
                     "Documents/GitHub", "Documents/Projects"].map { "\(home)/\($0)" }
        let saved = UserDefaults.standard.stringArray(forKey: "ServersProjectRoots") ?? []
        let fm = FileManager.default
        return saved + usual.filter { !saved.contains($0) && fm.fileExists(atPath: $0) }
    }()
    private var loop: Task<Void, Never>?
    private var panelOpen = false
    private var scanning = false

    var count: Int { servers?.count ?? 0 }

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                let open = self?.panelOpen ?? false
                try? await Task.sleep(for: .seconds(open ? 2 : 10))
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
        servers = nil
        stopping = []
        stubborn = []
        homebrewKept = []
        homebrewChecked = [:]
    }

    func panelOpened() {
        panelOpen = true
        homebrewChecked = [:]
        Task { await refresh() }
        // Wake the loop so it switches to the faster pace now, not after the current 10 s sleep.
        if loop != nil { loop?.cancel(); loop = nil; start() }
    }

    func panelClosed() { panelOpen = false }

    func refresh() async {
        guard !scanning else { return }
        scanning = true
        defer { scanning = false }
        let roots = roots
        let found = await Task.detached(priority: .utility) { ServersScan.servers(roots: roots) }.value
        guard loop != nil || panelOpen else { return }
        learnRoots(found)
        let previous = Dictionary(uniqueKeysWithValues: (servers ?? []).compactMap { server in
            server.memberStarts[server.pid].map { (server.pid, $0) }
        })
        let alive = Set(found.filter { $0.memberStarts[$0.pid] == previous[$0.pid] }.map(\.pid))
        stopping = stopping.filter(alive.contains)
        stubborn = stubborn.filter(alive.contains)
        if servers != found { servers = found }
        if panelOpen { await checkHomebrew(found) }
    }

    private func checkHomebrew(_ found: [LocalServer]) async {
        let new = found.filter { homebrewChecked[$0.pid] != $0.memberStarts[$0.pid] }
        guard !new.isEmpty else { return }
        for server in new { homebrewChecked[server.pid] = server.memberStarts[server.pid] }
        let kept = await Task.detached(priority: .utility) { ServersScan.keptByHomebrew(new) }.value
        let next = homebrewKept.subtracting(new.map(\.pid)).union(kept).intersection(found.map(\.pid))
        if homebrewKept != next { homebrewKept = next }
    }

    private func learnRoots(_ found: [LocalServer]) {
        let seen = found.filter(\.kind.web).compactMap(\.projectPath).map { ($0 as NSString).deletingLastPathComponent }
        let new = seen.filter { !roots.contains($0) && $0 != NSHomeDirectory() && $0 != "/" }
        guard !new.isEmpty else { return }
        roots.insert(contentsOf: Set(new), at: 0)
        var saved = UserDefaults.standard.stringArray(forKey: "ServersProjectRoots") ?? []
        saved = Array((Array(Set(new)) + saved.filter { !new.contains($0) }).prefix(12))
        UserDefaults.standard.set(saved, forKey: "ServersProjectRoots")
    }

    /// Sends SIGTERM to the server and the runners above it (npm, `node next dev`). If it is still there after
    /// 4 s, the row offers Force Quit.
    func stop(_ server: LocalServer) {
        let targets = stopTargets(server)
        guard !targets.isEmpty else { Task { await refresh() }; return }
        stopping.insert(server.pid)
        stubborn.remove(server.pid)
        ServersScan.signal(targets, SIGTERM)
        Task {
            for _ in 0..<8 {
                try? await Task.sleep(for: .milliseconds(500))
                await refresh()
                if !contains(server) { return }
            }
            stopping.remove(server.pid)
            stubborn.insert(server.pid)
        }
    }

    func forceQuit(_ server: LocalServer) {
        let targets = stopTargets(server)
        guard !targets.isEmpty else { Task { await refresh() }; return }
        stubborn.remove(server.pid)
        stopping.insert(server.pid)
        ServersScan.signal(targets, SIGKILL)
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            await refresh()
            if contains(server) { stopping.remove(server.pid) }
        }
    }

    private func contains(_ server: LocalServer) -> Bool {
        servers?.contains {
            $0.pid == server.pid && $0.memberStarts[$0.pid] == server.memberStarts[server.pid]
        } == true
    }

    private func stopTargets(_ server: LocalServer) -> [(pid: Int32, start: ServerStart)] {
        let table = ServersScan.processTable()
        let listening = Set((servers ?? []).flatMap(\.members))
        return ServersLogic.stopTargets(server, table: table, listening: listening, arguments: ServersScan.arguments)
            .compactMap { pid in table[pid].map { (pid, $0.start) } }
    }

    func stopAll() {
        for server in servers ?? [] where !stopping.contains(server.pid) { stop(server) }
    }

    // MARK: Actions

    func open(_ server: LocalServer) {
        if let url = server.url { NSWorkspace.shared.open(url) }
    }

    func copyAddress(_ server: LocalServer) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(server.address, forType: .string)
    }

    func reveal(_ server: LocalServer) {
        guard let folder = server.folder else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: folder)])
    }

    func openTerminal(_ server: LocalServer) {
        guard let folder = server.folder,
              let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else { return }
        NSWorkspace.shared.open([URL(fileURLWithPath: folder, isDirectory: true)], withApplicationAt: terminal,
                                configuration: NSWorkspace.OpenConfiguration())
    }

    var editor: (name: String, url: URL)? {
        ProjectsEditor.resolve(preference: ConfigStore.shared.config.preferredCodeEditor) {
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0)
        }
    }

    func openInEditor(_ server: LocalServer) {
        guard let folder = server.projectPath ?? server.folder else { return }
        Task { try? await openFolderInEditor(folder) }
    }

    func openFolderInEditor(_ folder: String) async throws {
        try await ProjectsEditor.openFolder(URL(fileURLWithPath: folder, isDirectory: true), editor: editor?.url) { folder, editor in
            try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, Error>) in
                NSWorkspace.shared.open([folder], withApplicationAt: editor, configuration: NSWorkspace.OpenConfiguration()) { app, error in
                    if let error { completion.resume(throwing: error) }
                    else if app == nil { completion.resume(throwing: ProjectsEditor.OpenError.unavailable) }
                    else { completion.resume() }
                }
            }
        }
    }
}

/// libproc reads. Every call only sees this user's processes, which is what the panel shows.
enum ServersScan {
    static func servers(roots: [String]) -> [LocalServer] {
        let me = getuid()
        var processes: [ServerProcess] = []
        for pid in allPIDs() {
            guard let bsd = processInfo(pid, uid: me) else { continue }
            let listening = listeners(pid)
            let name = withUnsafeBytes(of: bsd.pbi_comm) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            guard !listening.isEmpty else {
                // Parents matter only to fold children together; their path and arguments are not read.
                processes.append(ServerProcess(pid: pid, parent: Int32(bsd.pbi_ppid), name: name, path: "", arguments: [],
                                               directory: nil, started: nil, start: startTime(bsd), memory: 0, listeners: []))
                continue
            }
            let path = executablePath(pid)
            processes.append(ServerProcess(
                pid: pid, parent: Int32(bsd.pbi_ppid),
                name: path.isEmpty ? name : (path as NSString).lastPathComponent,
                path: path, arguments: arguments(pid), directory: workingDirectory(pid),
                started: Date(timeIntervalSince1970: TimeInterval(bsd.pbi_start_tvsec)),
                start: startTime(bsd),
                memory: footprint(pid), listeners: listening))
        }
        let fm = FileManager.default
        return ServersLogic.servers(processes, ownPID: getpid(), home: NSHomeDirectory(), roots: roots,
                                    exists: { fm.fileExists(atPath: $0) })
    }

    /// Current process identities and parents, for the runners a stop also signals.
    static func processTable() -> [Int32: ServerParent] {
        var table: [Int32: ServerParent] = [:]
        let me = getuid()
        for pid in allPIDs() {
            guard let bsd = processInfo(pid, uid: me) else { continue }
            let name = withUnsafeBytes(of: bsd.pbi_comm) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            table[pid] = ServerParent(parent: Int32(bsd.pbi_ppid), name: name, start: startTime(bsd))
        }
        return table
    }

    /// The servers among `servers` that a Homebrew service always starts again. Asks launchd only when one may be a job.
    static func keptByHomebrew(_ servers: [LocalServer]) -> Set<Int32> {
        let table = processTable()
        let roots = servers.compactMap { server in ServersLogic.launchRoot(server, table: table).map { (server.pid, $0) } }
        guard !roots.isEmpty else { return [] }
        let result = ToolProcess.live.run(ToolCommand(executable: "/bin/launchctl", arguments: ["list"], timeout: 1),
                                          environment: [:], cwd: "/", isCancelled: { false })
        guard let jobs = StartupLaunchJob.query(result.stdout, status: result.status, timedOut: result.timedOut,
                                                launchFailed: result.launchFailed, stdoutComplete: result.stdoutComplete)?
            .compactMapValues(\.pid) else { return [] }
        return Set(roots.filter { _, root in
            guard let label = ServersLogic.homebrewLabel(root: root, jobs: jobs),
                  let plist = ServersLogic.homebrewPlists(label, home: NSHomeDirectory()).lazy
                    .compactMap({ FileManager.default.contents(atPath: $0) }).first else { return false }
            return ServersLogic.alwaysRestarts(plist: plist)
        }.map(\.0))
    }

    static func signal(_ targets: [(pid: Int32, start: ServerStart)], _ signal: Int32) {
        let own = getpid(), uid = getuid()
        for (pid, start) in targets where pid > 1 && pid != own {
            guard let bsd = processInfo(pid, uid: uid), startTime(bsd) == start else { continue }
            kill(pid, signal)
        }
    }

    private static func processInfo(_ pid: pid_t, uid: uid_t) -> proc_bsdinfo? {
        var bsd = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, size) == size, bsd.pbi_uid == uid else { return nil }
        return bsd
    }

    private static func startTime(_ bsd: proc_bsdinfo) -> ServerStart {
        ServerStart(seconds: bsd.pbi_start_tvsec, microseconds: bsd.pbi_start_tvusec)
    }

    private static func allPIDs() -> [pid_t] {
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(estimate) + 64)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        return Array(pids.prefix(Int(max(0, count)))).filter { $0 > 0 }
    }

    private static func listeners(_ pid: pid_t) -> [ServerListener] {
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 8)
        let used = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard used > 0 else { return [] }
        var out: [ServerListener] = []
        for fd in fds.prefix(Int(used) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            let want = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, want) == want,
                  info.psi.soi_kind == Int32(SOCKINFO_TCP) else { continue }
            let tcp = info.psi.soi_proto.pri_tcp
            guard tcp.tcpsi_state == TSI_S_LISTEN else { continue }
            let ini = tcp.tcpsi_ini
            let port = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_lport)))
            var loopback: Bool
            if ini.insi_vflag & UInt8(INI_IPV4) != 0 {
                loopback = UInt32(bigEndian: ini.insi_laddr.ina_46.i46a_addr4.s_addr) >> 24 == 127
            } else {
                var v6 = ini.insi_laddr.ina_6
                let bytes = withUnsafeBytes(of: &v6) { Array($0) }
                loopback = bytes[0..<15].allSatisfy { $0 == 0 } && bytes[15] == 1
            }
            if port > 0 { out.append(ServerListener(port: port, exposed: !loopback)) }
        }
        return out
    }

    private static func executablePath(_ pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: 4096)
        return proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : ""
    }

    private static func workingDirectory(_ pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        return path.isEmpty ? nil : path
    }

    private static func footprint(_ pid: pid_t) -> UInt64 {
        var usage = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return result == 0 ? usage.ri_phys_footprint : 0
    }

    /// argv from KERN_PROCARGS2: argc, the executable path, padding, then the arguments.
    static func arguments(_ pid: pid_t) -> [String] {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > 4 else { return [] }
        let argc = Int(buffer.withUnsafeBytes { $0.load(as: Int32.self) })
        var i = 4
        while i < size && buffer[i] != 0 { i += 1 }
        while i < size && buffer[i] == 0 { i += 1 }
        var out: [String] = []
        while out.count < argc && i < size {
            var j = i
            while j < size && buffer[j] != 0 { j += 1 }
            out.append(String(decoding: buffer[i..<j], as: UTF8.self))
            i = j + 1
        }
        return out
    }
}
