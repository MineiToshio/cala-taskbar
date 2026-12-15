import Foundation
import Darwin

struct WorktreeProcessUsage {
    struct Owner: Hashable {
        let pid: pid_t
        let name: String

        var label: String { tx("In use by \(name) (pid \(pid))", "En uso por \(name) (pid \(pid))") }
    }

    private let owners: [String: Set<Owner>]
    private let paths: [String]
    let watchers: [Owner]
    let inaccessible: Int
    let otherLoginInaccessible: Bool
    let ownInspectionFailed: Bool

    func mayBeUsedByAnotherLogin(_ path: String) -> Bool {
        otherLoginInaccessible && Self.sharedLocation(path)
    }

    static func sharedLocation(_ path: String) -> Bool {
        var path = WorktreeCleanupCore.realPath(path)
        while path != "/" && !path.isEmpty {
            var st = stat()
            guard lstat(path, &st) == 0 else { return true }
            if st.st_uid == geteuid(), st.st_mode & S_IFMT == S_IFDIR, st.st_mode & 0o011 == 0 {
                if let acl = acl_get_file(path, ACL_TYPE_EXTENDED) {
                    acl_free(UnsafeMutableRawPointer(acl))
                } else if errno == ENOENT { return false }
            }
            path = (path as NSString).deletingLastPathComponent
        }
        return true
    }

    private static func uid(_ pid: pid_t) -> uid_t? {
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ucred.cr_uid
    }

    /// A process can exit between listing its files and walking its regions.
    /// Zombies still have a UID and PID, but no longer hold mappings or files.
    private static func stillRunning(_ pid: pid_t) -> Bool {
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        if sysctl(&mib, 4, &info, &size, nil, 0) == 0 {
            return size > 0 && info.kp_proc.p_stat != SZOMB
        }
        return kill(pid, 0) == 0 || errno != ESRCH
    }

    func owner(in path: String) -> Owner? {
        users(in: path).min { $0.pid < $1.pid }
    }

    func users(in path: String) -> Set<Owner> {
        let root = WorktreeCleanupCore.realPath(path)
        var found = owners[root] ?? []
        let prefix = root == "/" ? root : root + "/"
        var lower = 0, upper = paths.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if paths[middle] < prefix { lower = middle + 1 }
            else { upper = middle }
        }
        while lower < paths.count, paths[lower].hasPrefix(prefix) {
            let candidate = paths[lower]
            if WorktreeCleanupCore.realPath(candidate).hasPrefix(prefix), let users = owners[candidate] { found.formUnion(users) }
            lower += 1
        }
        return found
    }

    static func capture(includeSelf: Bool = false, isCancelled: () -> Bool = { false }) -> Self? {
        CleanupTiming.measure("worktree processes") { inspect(includeSelf: includeSelf, isCancelled: isCancelled) }
    }

    private static func inspect(includeSelf: Bool, isCancelled: () -> Bool) -> Self? {
        guard let pids = processIDs() else { return nil }
        var owners: [String: Set<Owner>] = [:], watchers: [Owner] = []
        var inaccessible = 0
        func record(_ path: String, owner: Owner) {
            guard path.hasPrefix("/") else { return }
            // libproc supplies the pathname of the resolved vnode. Normalize the
            // system aliases here and use realpath only on roots and matching files.
            let aliased = path == "/tmp" || path.hasPrefix("/tmp/")
                || path == "/var" || path.hasPrefix("/var/") || path == "/etc" || path.hasPrefix("/etc/")
            let key = aliased ? "/private" + path : path
            owners[key, default: []].insert(owner)
        }
        func vnodePath(_ info: inout vnode_info_path) -> String {
            withUnsafeBytes(of: &info.vip_path) { bytes in
                guard let base = bytes.baseAddress else { return "" }
                let count = strnlen(base.assumingMemoryBound(to: CChar.self), bytes.count)
                return String(decoding: bytes.prefix(count), as: UTF8.self)
            }
        }

        let ownPID = getpid(), lock = NSLock()
        var otherLogin = false, unresolved = Set<pid_t>()
        let workers = min(12, pids.count)
        var next = 0
        DispatchQueue.concurrentPerform(iterations: workers) { _ in
            var fds = [proc_fdinfo](repeating: .init(), count: 64)
            var region = proc_regionwithpathinfo()
            let regionSize = Int32(MemoryLayout.size(ofValue: region))
            while let index = lock.withLock({ () -> Int? in
                guard next < pids.count else { return nil }
                defer { next += 1 }
                return next
            }) {
                if isCancelled() { return }
                let pid = pids[index]
                if !includeSelf && pid == ownPID { continue }
                var paths = Set<String>()
                var nameBuffer = [CChar](repeating: 0, count: 256)
                let nameSize = proc_name(pid, &nameBuffer, UInt32(nameBuffer.count))
                let name = nameSize > 0 ? String(cString: nameBuffer) : tx("process", "proceso")
                let owner = Owner(pid: pid, name: name)
                var executable = [CChar](repeating: 0, count: Int(MAXPATHLEN))
                let hasPath = proc_pidpath(pid, &executable, UInt32(executable.count)) > 0
                let binary = String(cString: executable)
                if hasPath { paths.insert(binary) }
                var redacted = false
                var cwd = proc_vnodepathinfo()
                let cwdSize = Int32(MemoryLayout.size(ofValue: cwd))
                var failed = !hasPath
                if proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &cwd, cwdSize) == cwdSize {
                    paths.insert(vnodePath(&cwd.pvi_cdir))
                } else { failed = true }
                if let count = descriptors(pid, into: &fds) {
                    for fd in fds.prefix(count) where fd.proc_fdtype == PROX_FDTYPE_VNODE {
                        var vnode = vnode_fdinfowithpath()
                        let size = Int32(MemoryLayout.size(ofValue: vnode))
                        if proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &vnode, size) == size {
                            paths.insert(vnodePath(&vnode.pvip))
                        } else if errno != EBADF && errno != ENOENT && errno != ESRCH {
                            // macOS redacts individual protected vnodes even from
                            // readable system services. Keep all other evidence.
                            if errno == EPERM && (binary.hasPrefix("/System/Library/") || binary.hasPrefix("/usr/libexec/")) {
                                redacted = true
                            } else { failed = true }
                        }
                    }
                } else { failed = true }
                var address: UInt64 = 0
                while true {
                    guard proc_pidinfo(pid, PROC_PIDREGIONPATHINFO, address, &region, regionSize) == regionSize else {
                        // EINVAL at the top of the address space ends a successful walk.
                        if address == 0 || errno != EINVAL { failed = true }
                        break
                    }
                    if region.prp_vip.vip_path.0 != 0 { paths.insert(vnodePath(&region.prp_vip)) }
                    let (end, overflow) = region.prp_prinfo.pri_address.addingReportingOverflow(region.prp_prinfo.pri_size)
                    guard !overflow, end > address else { failed = true; break }
                    address = end
                }
                let user = failed || redacted ? uid(pid) : nil
                let watcher = isWatcher(name, arguments: name == "git" ? arguments(pid) : [])
                lock.withLock {
                    // Observer names are diagnostic only. A renamed process cannot opt out.
                    if watcher { watchers.append(owner) }
                    for path in paths { record(path, owner: owner) }
                    if failed || redacted {
                        if let user {
                            inaccessible += 1
                            if user >= 501 && user != geteuid() { otherLogin = true }
                            if failed && user == geteuid() { unresolved.insert(pid) }
                        } else { unresolved.insert(pid) }
                    }
                }
            }
        }
        guard !isCancelled(), !owners.isEmpty else { return nil }
        return Self(owners: owners, paths: owners.keys.sorted(), watchers: watchers, inaccessible: inaccessible,
                    otherLoginInaccessible: otherLogin, ownInspectionFailed: unresolved.contains(where: stillRunning))
    }

    private static func processIDs() -> [pid_t]? {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: Int(count) + 128)
        let capacity = Int32(pids.count * MemoryLayout<pid_t>.stride)
        let received = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, capacity) }
        guard received > 0, received < pids.count else { return nil }

        return pids.prefix(Int(received)).filter { $0 > 0 }
    }

    private static func descriptors(_ pid: pid_t, into fds: inout [proc_fdinfo], skipInaccessible: Bool = false) -> Int? {
        let stride = MemoryLayout<proc_fdinfo>.stride
        while true {
            let bytes = Int32(fds.count * stride)
            errno = 0
            let size = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, bytes) }
            if size <= 0 {
                return errno == 0 || skipInaccessible ? 0 : nil
            }
            if size == bytes {
                guard fds.count < 131_072 else { return nil }
                fds += [proc_fdinfo](repeating: proc_fdinfo(), count: fds.count)
                continue
            }
            guard size % Int32(stride) == 0 else { return nil }
            return Int(size) / stride
        }
    }

    /// Docker needs the bound UNIX listener, not a process holding a vnode.
    static func listenerExecutable(_ socket: String) -> String? {
        guard let pids = processIDs() else { return nil }
        var fds = [proc_fdinfo](repeating: .init(), count: 64)
        var listener: String?
        for pid in pids {
            guard let count = descriptors(pid, into: &fds, skipInaccessible: true) else { return nil }
            for fd in fds.prefix(count) where fd.proc_fdtype == PROX_FDTYPE_SOCKET {
                var info = socket_fdinfo()
                let size = Int32(MemoryLayout.size(ofValue: info))
                guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
                      info.psi.soi_family == AF_UNIX, Int32(info.psi.soi_options) & SO_ACCEPTCONN != 0 else { continue }
                let bound = withUnsafeBytes(of: &info.psi.soi_proto.pri_un.unsi_addr.ua_sun.sun_path) {
                    String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8)
                }
                guard bound == socket else { continue }
                var user = proc_bsdinfo()
                let length = Int32(MemoryLayout.size(ofValue: user))
                var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
                guard listener == nil, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &user, length) == length,
                      user.pbi_uid == getuid(), proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
                listener = String(cString: path)
            }
        }
        return listener
    }

    static func isWatcher(_ name: String, arguments: [String]) -> Bool {
        if name == "mds" || name == "mds_stores" || name.hasPrefix("mdworker") || name == "fseventsd" { return true }
        guard name == "git" else { return false }
        var args = arguments.dropFirst()
        while let arg = args.popFirst() {
            if !arg.hasPrefix("-") { return arg == "fsmonitor--daemon" }
            if ["-c", "-C", "--git-dir", "--work-tree", "--namespace"].contains(arg) { _ = args.popFirst() }
        }
        return false
    }

    private static func arguments(_ pid: pid_t) -> [String] {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
        var data = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &data, &size, nil, 0) == 0 else { return [] }
        let count = data.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        guard count > 0 else { return [] }
        let strings = data.prefix(size).dropFirst(MemoryLayout<Int32>.size).split(separator: 0)
        return strings.dropFirst().prefix(count).map { String(decoding: $0, as: UTF8.self) }
    }
}
