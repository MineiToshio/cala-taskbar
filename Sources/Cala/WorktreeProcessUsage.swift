import Foundation
import Darwin

struct WorktreeProcessUsage {
    struct Owner: Equatable {
        let pid: pid_t
        let name: String

        var label: String { tx("In use by \(name) (pid \(pid))", "En uso por \(name) (pid \(pid))") }
    }

    private let owners: [String: Owner]
    private let paths: [String]
    let watchers: [Owner]
    let inaccessible: Int

    func owner(in path: String) -> Owner? {
        let root = WorktreeCleanupCore.realPath(path)
        if let exact = owners[root] { return exact }
        let prefix = root == "/" ? root : root + "/"
        var lower = 0, upper = paths.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if paths[middle] < prefix { lower = middle + 1 }
            else { upper = middle }
        }
        while lower < paths.count, paths[lower].hasPrefix(prefix) {
            let candidate = paths[lower]
            if WorktreeCleanupCore.realPath(candidate).hasPrefix(prefix) { return owners[candidate] }
            lower += 1
        }
        return nil
    }

    static func capture(isCancelled: () -> Bool = { false }) -> Self? {
        CleanupTiming.measure("worktree processes") { inspect(isCancelled: isCancelled) }
    }

    private static func inspect(isCancelled: () -> Bool) -> Self? {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: Int(count) + 128)
        let capacity = Int32(pids.count * MemoryLayout<pid_t>.stride)
        let received = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, capacity) }
        guard received > 0, received < pids.count else { return nil }

        var owners: [String: Owner] = [:], watchers: [Owner] = []
        var inaccessible = 0
        func record(_ path: String, owner: Owner) {
            guard path.hasPrefix("/") else { return }
            // libproc supplies the pathname of the resolved vnode. Normalize the
            // system aliases here and use realpath only on roots and matching files.
            let aliased = path == "/tmp" || path.hasPrefix("/tmp/")
                || path == "/var" || path.hasPrefix("/var/") || path == "/etc" || path.hasPrefix("/etc/")
            let key = aliased ? "/private" + path : path
            if let previous = owners[key], previous.pid <= owner.pid { return }
            owners[key] = owner
        }
        func vnodePath(_ info: inout vnode_info_path) -> String {
            withUnsafeBytes(of: &info.vip_path) { bytes in
                guard let base = bytes.baseAddress else { return "" }
                let count = strnlen(base.assumingMemoryBound(to: CChar.self), bytes.count)
                return String(decoding: bytes.prefix(count), as: UTF8.self)
            }
        }

        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: 64)
        let stride = MemoryLayout<proc_fdinfo>.stride
        let ownPID = getpid()
        for pid in pids.prefix(Int(received)) where pid > 0 && pid != ownPID {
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
            while true {
                let bytes = Int32(fds.count * stride)
                let size = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, bytes) }
                if size <= 0 {
                    if errno == EPERM || errno == EACCES { inaccessible += 1 }
                    break
                }
                if size == bytes, fds.count < 131_072 {
                    fds += [proc_fdinfo](repeating: proc_fdinfo(), count: fds.count)
                    continue
                }
                for fd in fds.prefix(Int(size) / stride) where fd.proc_fdtype == PROX_FDTYPE_VNODE {
                    var vnode = vnode_fdinfowithpath()
                    let size = Int32(MemoryLayout.size(ofValue: vnode))
                    if proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &vnode, size) == size {
                        record(vnodePath(&vnode.pvip), owner: owner)
                    }
                }
                break
            }
        }
        return Self(owners: owners, paths: owners.keys.sorted(), watchers: watchers, inaccessible: inaccessible)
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
