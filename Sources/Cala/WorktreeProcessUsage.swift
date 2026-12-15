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

        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: 64)
        let ownPID = getpid()
        for pid in pids where includeSelf || pid != ownPID {
            guard !isCancelled() else { return nil }
            var nameBuffer = [CChar](repeating: 0, count: 256)
            let nameSize = proc_name(pid, &nameBuffer, UInt32(nameBuffer.count))
            let name = nameSize > 0 ? String(cString: nameBuffer) : tx("process", "proceso")
            let owner = Owner(pid: pid, name: name)
            if isWatcher(name, arguments: name == "git" ? arguments(pid) : []) {
                watchers.append(owner)
                continue
            }
            var cwd = proc_vnodepathinfo()
            let cwdSize = Int32(MemoryLayout.size(ofValue: cwd))
            if proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &cwd, cwdSize) == cwdSize {
                record(vnodePath(&cwd.pvi_cdir), owner: owner)
            }
            guard let count = descriptors(pid, into: &fds) else { return nil }
            if count == 0 && (errno == EPERM || errno == EACCES) { inaccessible += 1 }
            for fd in fds.prefix(count) where fd.proc_fdtype == PROX_FDTYPE_VNODE {
                var vnode = vnode_fdinfowithpath()
                let size = Int32(MemoryLayout.size(ofValue: vnode))
                if proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &vnode, size) == size {
                    record(vnodePath(&vnode.pvip), owner: owner)
                }
            }
        }
        guard !owners.isEmpty else { return nil }
        return Self(owners: owners, paths: owners.keys.sorted(), watchers: watchers, inaccessible: inaccessible)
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

    private static func descriptors(_ pid: pid_t, into fds: inout [proc_fdinfo]) -> Int? {
        let stride = MemoryLayout<proc_fdinfo>.stride
        while true {
            let bytes = Int32(fds.count * stride)
            let size = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, bytes) }
            if size <= 0 {
                return 0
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
            guard let count = descriptors(pid, into: &fds) else { return nil }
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
