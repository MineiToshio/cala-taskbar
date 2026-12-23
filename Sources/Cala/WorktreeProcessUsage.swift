import Foundation
import Darwin
import Darwin.membership

@_silgen_name("csops")
private func cala_csops(_ pid: pid_t, _ ops: UInt32, _ useraddr: UnsafeMutableRawPointer?, _ usersize: Int) -> Int32

struct WorktreeProcessUsage {
    struct Owner: Hashable {
        let pid: pid_t
        let name: String
        var identity: Identity?
        var isGitFSMonitor = false

        var parentPID: pid_t? { identity?.parentPID }
        var canTerminate: Bool {
            guard pid > 1, pid != getpid(), let identity, identity.uid >= 501,
                  identity.uid == geteuid(), identity.uid == getuid(), !identity.executable.isEmpty else { return false }
            let binary = identity.executable
            return !binary.hasPrefix("/System/") && !binary.hasPrefix("/usr/libexec/")
                && !binary.hasPrefix("/sbin/") && !binary.hasPrefix("/usr/sbin/")
                && name != "launchd" && name != "Cala"
        }

        /// Stands for an open file libproc could not place: it keeps an item but never names a process,
        /// so it can never be signalled (and no set that contains it can be).
        static let uncertain = Owner(pid: 0, name: tx("an open file Cala cannot locate", "un archivo abierto que Cala no puede ubicar"))
        var isUncertain: Bool { pid == 0 && identity == nil }

        var label: String {
            if isUncertain {
                return tx("May be in use: an open file Cala cannot locate", "Puede estar en uso: un archivo abierto que Cala no puede ubicar")
            }
            if isGitFSMonitor {
                return tx("In use by Git fsmonitor (pid \(pid))", "En uso por Git fsmonitor (pid \(pid))")
            }
            return tx("In use by \(name) (pid \(pid))", "En uso por \(name) (pid \(pid))")
        }
    }

    struct Identity: Hashable {
        let uid: uid_t
        let seconds: UInt64
        let microseconds: UInt64
        let executable: String
        var parentPID: pid_t? = nil

        static func read(_ pid: pid_t, binary: String? = nil) -> Identity? {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout.size(ofValue: info))
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                  info.pbi_pid == pid, info.pbi_status != SZOMB, info.pbi_uid == info.pbi_ruid else { return nil }
            return .init(uid: info.pbi_uid, seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec,
                         executable: binary ?? executablePath(pid), parentPID: pid_t(info.pbi_ppid))
        }
    }

    // Serialize registration with scan lookups so a just-spawned PID cannot
    // be attributed before its start time is recorded. Keep recent exits for
    // captures that started before waitpid, with identity checks for PID reuse.
    private static let childLock = NSLock()
    private static var gitChildren: [pid_t: (identity: Identity, seen: TimeInterval)] = [:]
    private static var lastPrune: TimeInterval = 0

    static func spawn(_ executable: String, _ launch: (inout pid_t) -> Int32) -> (pid: pid_t, status: Int32) {
        var pid: pid_t = 0
        guard (executable as NSString).lastPathComponent == "git" else {
            let status = launch(&pid)
            return (pid, status)
        }
        return childLock.withLock {
            let status = launch(&pid)
            if status == 0, let identity = Identity.read(pid) {
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastPrune >= 60 {
                    gitChildren = gitChildren.filter { now - $0.value.seen < 600 || stillRunning($0.key) }
                    lastPrune = now
                }
                gitChildren[pid] = (identity, now)
            }
            return (pid, status)
        }
    }

    static func isManagedGit(_ pid: pid_t, identity: Identity?) -> Bool {
        guard let identity, identity.parentPID == getpid(),
              (identity.executable as NSString).lastPathComponent == "git" else { return false }
        return childLock.withLock {
            guard let child = gitChildren[pid]?.identity else { return false }
            // The system Git shim can exec the selected developer tool in the same process.
            return child.uid == identity.uid && child.seconds == identity.seconds
                && child.microseconds == identity.microseconds && child.parentPID == identity.parentPID
        }
    }

    static func executablePath(_ pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return "" }
        return String(cString: buffer)
    }

    /// The caller supplies exactly the identities displayed by the confirmation.
    /// Recheck even between TERM and KILL. Never signal a replacement process.
    static func terminate(_ users: Set<Owner>) -> Bool {
        guard !users.isEmpty else { return true }
        guard users.allSatisfy(\.canTerminate) else { return false }
        func signal(_ user: Owner, _ number: Int32) -> Bool {
            guard stillRunning(user.pid) else { return true }
            guard Identity.read(user.pid) == user.identity else { return false }
            let result = kill(user.pid, number)
            let gone = result != 0 && errno == ESRCH
            NSLog("Cala cleanup signal %d pid %d (%@) result %d", number, user.pid, user.name, result)
            if result == 0 { CleanupHistory.activeRun?.noteClosedProcess(pid: user.pid, name: user.name) }
            return result == 0 || gone
        }
        func wait(_ pending: Set<Owner>, seconds: Double) -> Set<Owner> {
            let deadline = ProcessInfo.processInfo.systemUptime + seconds
            var remaining = pending
            repeat {
                remaining = remaining.filter { stillRunning($0.pid) }
                if remaining.isEmpty { break }
                usleep(10_000)
            } while ProcessInfo.processInfo.systemUptime < deadline
            return remaining
        }
        guard users.allSatisfy({ signal($0, SIGTERM) }) else { return false }
        let survivors = wait(users, seconds: 2)
        guard survivors.allSatisfy({ signal($0, SIGKILL) }) else { return false }
        return wait(survivors, seconds: 0.5).isEmpty
    }

    private let owners: [String: Set<Owner>]
    private let paths: [String]
    /// Open files libproc identified only by device and inode (no usable path).
    struct FileID: Hashable { let device: Int32; let inode: UInt64 }
    /// Open files known by device and inode. `located` also had a path; `unlocated` did not.
    struct OpenFiles {
        var located: [FileID: Set<Owner>] = [:]
        var unlocated: [FileID: Set<Owner>] = [:]
        /// Path-less files with only a device (or nothing usable beyond an inode) known.
        var partialDevices = Set<Int32>()
        var partialAnywhere = false
        var isEmpty: Bool { located.isEmpty && unlocated.isEmpty && partialDevices.isEmpty && !partialAnywhere }
    }
    private let files: OpenFiles
    let watchers: [Owner]
    let inaccessible: Int
    struct Login {
        let uid: uid_t
        let groups: Set<gid_t>?

        init(uid: uid_t, groups: Set<gid_t>? = nil) {
            self.uid = uid
            self.groups = groups ?? Self.memberships(uid)
        }

        private static func memberships(_ uid: uid_t) -> Set<gid_t>? {
            var user = passwd(), result: UnsafeMutablePointer<passwd>?
            var buffer = [CChar](repeating: 0, count: 16384)
            return buffer.withUnsafeMutableBufferPointer { bytes in
                guard getpwuid_r(uid, &user, bytes.baseAddress!, bytes.count, &result) == 0, result != nil else { return nil }
                var count: Int32 = 128
                var groups = [Int32](repeating: 0, count: Int(count))
                if getgrouplist(user.pw_name, Int32(bitPattern: user.pw_gid), &groups, &count) < 0 {
                    guard count > 0, count <= 65536 else { return nil }
                    groups = [Int32](repeating: 0, count: Int(count))
                    guard getgrouplist(user.pw_name, Int32(bitPattern: user.pw_gid), &groups, &count) == 0 else { return nil }
                }
                return Set(groups.prefix(Int(count)).map { gid_t(bitPattern: $0) }).union([user.pw_gid])
            }
        }

        private func matches(_ qualifier: UnsafeMutableRawPointer) -> Bool? {
            var id = qualifier.loadUnaligned(as: uuid_t.self)
            if UUID(uuid: id).uuidString == "ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C" { return true } // everyone
            var value: id_t = 0, type: Int32 = 0
            guard mbr_uuid_to_id(&id, &value, &type) == 0 else { return nil }
            if type == ID_TYPE_UID { return uid == value }
            if type == ID_TYPE_GID { return groups?.contains(value) }
            return nil
        }

        func canSearch(_ path: String, _ st: stat, assumeAccessOnError: Bool = true) -> Bool {
            let mode = st.st_mode
            let posix: Bool
            if st.st_uid == uid { posix = mode & S_IXUSR != 0 }
            else if let groups { posix = mode & (groups.contains(st.st_gid) ? S_IXGRP : S_IXOTH) != 0 }
            else {
                let search = S_IXGRP | S_IXOTH
                posix = assumeAccessOnError ? mode & search != 0 : mode & search == search
            }
            guard let acl = acl_get_file(path, ACL_TYPE_EXTENDED) else { return errno == ENOENT ? posix : assumeAccessOnError }
            defer { acl_free(UnsafeMutableRawPointer(acl)) }
            var which = ACL_FIRST_ENTRY
            while true {
                var entry: acl_entry_t?, permissions: acl_permset_t?, flags: acl_flagset_t?
                var tag = ACL_EXTENDED_DENY
                guard acl_get_entry(acl, Int32(which.rawValue), &entry) == 0, let entry else {
                    return errno == EINVAL ? posix : assumeAccessOnError
                }
                which = ACL_NEXT_ENTRY
                guard acl_get_tag_type(entry, &tag) == 0,
                      acl_get_permset(entry, &permissions) == 0, let permissions,
                      acl_get_flagset_np(UnsafeMutableRawPointer(entry), &flags) == 0, let flags else { return assumeAccessOnError }
                if acl_get_perm_np(permissions, ACL_SEARCH) == 0 || acl_get_flag_np(flags, ACL_ENTRY_ONLY_INHERIT) == 1 { continue }
                guard let qualifier = acl_get_qualifier(entry) else { return assumeAccessOnError }
                defer { acl_free(qualifier) }
                if let applies = matches(qualifier) {
                    if applies { return tag == ACL_EXTENDED_ALLOW }
                } else if tag == ACL_EXTENDED_ALLOW || !assumeAccessOnError { return assumeAccessOnError }
            }
        }
    }

    let loginAccounts: [Login]
    private let uninspectableUsers: [Login]
    let ownInspectionFailed: Bool

    init(owners: [String: Set<Owner>], watchers: [Owner], inaccessible: Int,
         loginAccounts: [Login], ownInspectionFailed: Bool, uninspectableUsers: [Login] = [],
         files: OpenFiles = .init()) {
        self.owners = owners
        self.files = files
        paths = owners.keys.sorted()
        self.watchers = watchers
        self.inaccessible = inaccessible
        self.loginAccounts = loginAccounts
        self.uninspectableUsers = uninspectableUsers
        self.ownInspectionFailed = ownInspectionFailed
    }

    // Account and session records each have a process-wide enumeration cursor.
    static let accountLock = NSLock()
    private static let sessionLock = NSLock()

    private static func terminalLoginUIDs() -> Set<uid_t> {
        sessionLock.withLock {
            setutxent()
            defer { endutxent() }
            var users = Set<uid_t>()
            while let session = getutxent() {
                guard session.pointee.ut_type == USER_PROCESS else { continue }
                var name = session.pointee.ut_user
                let uid = withUnsafeBytes(of: &name) { bytes -> uid_t? in
                    guard let start = bytes.baseAddress?.assumingMemoryBound(to: CChar.self),
                          strnlen(start, bytes.count) < bytes.count else { return nil }
                    var account = passwd(), result: UnsafeMutablePointer<passwd>?
                    var buffer = [CChar](repeating: 0, count: 16_384)
                    guard getpwnam_r(start, &account, &buffer, buffer.count, &result) == 0, result != nil else { return nil }
                    return account.pw_uid
                }
                if let uid, uid >= 501, uid != geteuid() { users.insert(uid) }
            }
            return users
        }
    }

    func sharedUsers(in path: String, home: String) -> Set<uid_t> {
        let root = WorktreeCleanupCore.realPath(path), privateRoot = WorktreeCleanupCore.realPath(home)
        guard root != privateRoot, WorktreeCleanupCore.relative(root, to: privateRoot) == nil else { return [] }
        return Set(loginAccounts.compactMap { login in
            guard login.uid != geteuid(), Self.sharedLocation(root, login: login) else { return nil }
            return login.uid
        })
    }

    // Pruning Git registrations has no per-row approval, so keep its conservative process check.
    func registrationMayBeInUse(_ path: String) -> Bool {
        uninspectableUsers.contains { Self.sharedLocation(path, login: $0) }
    }

    static func sharedLocation(_ path: String, login: Login, assumeAccessOnError: Bool = true) -> Bool {
        var current = WorktreeCleanupCore.realPath(path)
        guard current.hasPrefix("/") else { return assumeAccessOnError }
        while true {
            var st = stat()
            guard lstat(current, &st) == 0 else { return assumeAccessOnError }
            if st.st_mode & S_IFMT == S_IFDIR && !login.canSearch(current, st, assumeAccessOnError: assumeAccessOnError) { return false }
            if current == "/" { return true }
            current = (current as NSString).deletingLastPathComponent
        }
    }

    private static func uid(_ pid: pid_t) -> uid_t? {
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ucred.cr_uid
    }

    /// Apple platform binaries only (code-signing status of the running process). Unknown counts as not.
    private static func isPlatformBinary(_ pid: pid_t) -> Bool {
        var flags: UInt32 = 0
        return cala_csops(pid, 0 /* CS_OPS_STATUS */, &flags, MemoryLayout<UInt32>.size) == 0
            && flags & 0x0400_0000 /* CS_PLATFORM_BINARY */ != 0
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

    /// Processes using `path`. Proven use (a path or an exact device and inode match) names the process.
    /// Uncertain use (a path-less open file that could be inside a folder) adds only `Owner.uncertain`,
    /// which keeps the item and can never authorize closing anything. With a complete inode `inventory`
    /// of a folder, path-less files are matched against it instead, and a non-match is not use.
    func users(in path: String, inventory: Set<FileID>? = nil) -> Set<Owner> {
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
        if !files.isEmpty {
            var info = stat()
            var uncertain = false
            if lstat(root, &info) == 0 {
                let device = info.st_dev
                let partial = files.partialAnywhere || files.partialDevices.contains(device)
                if info.st_mode & S_IFMT != S_IFDIR {
                    let id = FileID(device: device, inode: UInt64(info.st_ino))
                    found.formUnion(files.located[id] ?? [])
                    found.formUnion(files.unlocated[id] ?? [])
                    uncertain = partial
                } else if let inventory {
                    for id in inventory {
                        found.formUnion(files.located[id] ?? [])
                        found.formUnion(files.unlocated[id] ?? [])
                    }
                    uncertain = partial
                } else {
                    uncertain = partial || files.unlocated.keys.contains { $0.device == device }
                }
            } else {
                uncertain = files.partialAnywhere || !files.partialDevices.isEmpty || !files.unlocated.isEmpty
            }
            if uncertain { found.insert(.uncertain) }
        }
        return found
    }

    // Darwin's PROC_PIDREGIONPATHINFO2 uses the same structure as
    // PROC_PIDREGIONPATHINFO, but skips anonymous VM regions in the kernel.
    // Probe with our own executable and fall back on older systems.
    private static let regionFlavor: Int32 = {
        let mappedVnodes: Int32 = 22
        var region = proc_regionwithpathinfo()
        let size = Int32(MemoryLayout.size(ofValue: region))
        return proc_pidinfo(getpid(), mappedVnodes, 0, &region, size) == size
            && region.prp_prinfo.pri_size > 0 ? mappedVnodes : PROC_PIDREGIONPATHINFO
    }()

    /// A caller inspecting a known group can supply its PIDs. Cleanup safety checks use the full process list.
    /// `listDescriptors` and `describeDescriptor` are the libproc calls; tests replace them to inject failures.
    static func capture(includeSelf: Bool = false, ignoreManagedGit: Bool = false, pids: [pid_t]? = nil, executable: (pid_t) -> String = executablePath,
                        listDescriptors: (pid_t, inout [proc_fdinfo]) -> Int? = descriptors,
                        describeDescriptor: (pid_t, Int32, inout vnode_fdinfowithpath) -> Bool = vnodeDescriptor,
                        isCancelled: () -> Bool = { false }) -> Self? {
        CleanupTiming.measure("worktree processes") {
            guard let pids = pids ?? processIDs(), !pids.isEmpty else { return nil }
            return inspect(pids, includeSelf: includeSelf, ignoreManagedGit: ignoreManagedGit, executable: executable,
                           listDescriptors: listDescriptors, describeDescriptor: describeDescriptor, isCancelled: isCancelled)
        }
    }

    static func vnodeDescriptor(_ pid: pid_t, _ fd: Int32, _ vnode: inout vnode_fdinfowithpath) -> Bool {
        let size = Int32(MemoryLayout.size(ofValue: vnode))
        return proc_pidfdinfo(pid, fd, PROC_PIDFDVNODEPATHINFO, &vnode, size) == size
    }

    private static func inspect(_ pids: [pid_t], includeSelf: Bool, ignoreManagedGit: Bool, executable: (pid_t) -> String,
                                listDescriptors: (pid_t, inout [proc_fdinfo]) -> Int?,
                                describeDescriptor: (pid_t, Int32, inout vnode_fdinfowithpath) -> Bool,
                                isCancelled: () -> Bool) -> Self? {
        var owners: [String: Set<Owner>] = [:], watchers: [Owner] = []
        var openFiles = OpenFiles()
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
        var guiLogins = Set<uid_t>(), uninspectableUIDs = Set<uid_t>()
        var ownFailed = false
        let workers = min(12, pids.count)
        var next = 0
        DispatchQueue.concurrentPerform(iterations: workers) { _ in
            var fds = [proc_fdinfo](repeating: .init(), count: 64)
            var region = proc_regionwithpathinfo()
            let regionSize = Int32(MemoryLayout.size(ofValue: region))
            var again: Int?, retryUntil: TimeInterval?
            while let index = again ?? lock.withLock({ () -> Int? in
                guard next < pids.count else { return nil }
                defer { next += 1 }
                return next
            }) {
                if isCancelled() { return }
                if again == nil { retryUntil = nil }
                again = nil
                let pid = pids[index]
                if !includeSelf && pid == ownPID { continue }
                var paths = Set<String>(), located = Set<FileID>(), unlocated = Set<FileID>()
                var partialDevices = Set<Int32>(), partialAnywhere = false
                var nameBuffer = [CChar](repeating: 0, count: 256)
                let nameSize = proc_name(pid, &nameBuffer, UInt32(nameBuffer.count))
                let name = nameSize > 0 ? String(cString: nameBuffer) : tx("process", "proceso")
                // Fast user switching keeps the other user’s loginwindow alive.
                if name == "loginwindow", let user = uid(pid), user >= 501, user != geteuid() {
                    lock.withLock { _ = guiLogins.insert(user) }
                }
                let binary = executable(pid)
                var identity = Identity.read(pid, binary: binary)
                let isGit = name == "git" || (binary as NSString).lastPathComponent == "git"
                let fsmonitor = isGit && isWatcher("git", arguments: arguments(pid))
                if ignoreManagedGit, isGit, !fsmonitor, isManagedGit(pid, identity: identity) { continue }
                if !binary.isEmpty { paths.insert(binary) }
                var cwd = proc_vnodepathinfo()
                let cwdSize = Int32(MemoryLayout.size(ofValue: cwd))
                var failed = false, hiddenFiles = false
                if proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &cwd, cwdSize) == cwdSize {
                    paths.insert(vnodePath(&cwd.pvi_cdir))
                } else { failed = true }
                if let count = listDescriptors(pid, &fds) {
                    for fd in fds.prefix(count) where fd.proc_fdtype == PROX_FDTYPE_VNODE {
                        var vnode = vnode_fdinfowithpath()
                        errno = 0
                        if describeDescriptor(pid, fd.proc_fd, &vnode) {
                            let path = vnodePath(&vnode.pvip)
                            let file = vnode.pvip.vip_vi.vi_stat
                            let id = FileID(device: Int32(bitPattern: file.vst_dev), inode: file.vst_ino)
                            let complete = file.vst_dev != 0 && file.vst_ino != 0
                            if path.hasPrefix("/") {
                                paths.insert(path)
                                if complete { located.insert(id) }
                            } else if complete {
                                // No usable path: the file is known only by device and inode.
                                unlocated.insert(id)
                            } else if file.vst_dev != 0 {
                                partialDevices.insert(id.device)
                            } else if file.vst_ino != 0 {
                                partialAnywhere = true
                            } else {
                                hiddenFiles = true
                            }
                        } else if errno == EPERM {
                            // The kernel withholds this one file (a protected location), not the whole list.
                            hiddenFiles = true
                        } else if errno != EBADF && errno != ENOENT && errno != ESRCH {
                            failed = true
                        }
                    }
                } else { failed = true }
                var address: UInt64 = 0
                while true {
                    guard proc_pidinfo(pid, regionFlavor, address, &region, regionSize) == regionSize else {
                        // EINVAL at the top of the address space ends a successful walk.
                        if address == 0 || errno != EINVAL { failed = true }
                        break
                    }
                    if region.prp_vip.vip_path.0 != 0 { paths.insert(vnodePath(&region.prp_vip)) }
                    let (end, overflow) = region.prp_prinfo.pri_address.addingReportingOverflow(region.prp_prinfo.pri_size)
                    guard !overflow, end > address else { failed = true; break }
                    address = end
                }
                let watcher = fsmonitor || isWatcher(name, arguments: [])
                // Keep paths from a live Git process if its identity changed during inspection.
                // A stale identity must never authorize signalling the current PID.
                if ignoreManagedGit, isGit, identity == nil || Identity.read(pid) != identity {
                    guard stillRunning(pid) else { continue }
                    identity = nil
                    failed = true
                }
                let owner = Owner(pid: pid, name: name, identity: identity, isGitFSMonitor: fsmonitor)
                // A live process of this account (or of an unknown account) whose files could not all be
                // listed might hold any of them open, so the whole capture is unverifiable. A process that
                // exited during the walk holds no files any more. Apple's own daemons keep a few files in
                // protected locations whose paths the kernel withholds; only those are tolerated.
                let unreadable = failed
                let unverified = failed || (hiddenFiles && !isPlatformBinary(pid))
                failed = failed || hiddenFiles
                let inaccessibleUID = failed ? identity?.uid ?? uid(pid) : nil
                let ownFailure = unverified && (inaccessibleUID == nil || inaccessibleUID == geteuid()) && stillRunning(pid)
                // The kernel cannot describe a process for an instant while it starts or exits. Read it again:
                // one that stays unreadable still makes the capture unverifiable.
                if ownFailure, unreadable {
                    let now = ProcessInfo.processInfo.systemUptime, limit = retryUntil ?? now + 0.25
                    retryUntil = limit
                    if now < limit { again = index; usleep(2_000); continue }
                }
                lock.withLock {
                    if ownFailure { ownFailed = true }
                    // Observer names are diagnostic only. A renamed process cannot opt out.
                    if watcher { watchers.append(owner) }
                    for path in paths { record(path, owner: owner) }
                    for id in located { openFiles.located[id, default: []].insert(owner) }
                    for id in unlocated { openFiles.unlocated[id, default: []].insert(owner) }
                    openFiles.partialDevices.formUnion(partialDevices)
                    if partialAnywhere { openFiles.partialAnywhere = true }
                    if failed || binary.isEmpty { inaccessible += 1 }
                    if let user = inaccessibleUID, user >= 501, user != geteuid() { uninspectableUIDs.insert(user) }
                }
            }
        }
        guard !isCancelled() else { return nil }
        let logins = guiLogins.union(terminalLoginUIDs()).map { Login(uid: $0) }
        return Self(owners: owners, watchers: watchers, inaccessible: inaccessible,
                    loginAccounts: logins, ownInspectionFailed: ownFailed,
                    uninspectableUsers: uninspectableUIDs.map { Login(uid: $0) }, files: openFiles)
    }

    static func processIDs() -> [pid_t]? {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: Int(count) + 128)
        let capacity = Int32(pids.count * MemoryLayout<pid_t>.stride)
        let received = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, capacity) }
        guard received > 0, received < pids.count else { return nil }

        return pids.prefix(Int(received)).filter { $0 > 0 }
    }

    static func descriptors(_ pid: pid_t, _ fds: inout [proc_fdinfo]) -> Int? {
        let stride = MemoryLayout<proc_fdinfo>.stride
        while true {
            let bytes = Int32(fds.count * stride)
            errno = 0
            let size = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, bytes) }
            if size <= 0 {
                return errno == 0 ? 0 : nil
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

    static func uninspectableSystemUID(_ user: uid_t?) -> Bool {
        guard let user else { return false }
        return user < 501 && user != geteuid()
    }

    /// Docker needs the bound UNIX listener, not a process holding a vnode.
    /// Another login account's processes cannot be read. With any of those, the listener found here must also be
    /// the process that answers on the socket. Only a listener that `matches` accepts is asked.
    static func listenerExecutable(_ socket: String, matches: (String) -> Bool = { _ in true },
                                   pids: [pid_t]? = processIDs(),
                                   listDescriptors: (pid_t, inout [proc_fdinfo]) -> Int? = descriptors,
                                   user: (pid_t) -> uid_t? = uid) -> String? {
        guard let pids else { return nil }
        var fds = [proc_fdinfo](repeating: .init(), count: 64)
        var listener: (pid: pid_t, executable: String)?
        var otherLogin = false
        func canSkip(_ pid: pid_t) -> Bool {
            let owner = user(pid)
            if uninspectableSystemUID(owner) { return true }
            guard let owner, owner != geteuid() else { return false }
            otherLogin = true
            return true
        }
        for pid in pids {
            guard let count = listDescriptors(pid, &fds) else {
                if errno == ESRCH || !stillRunning(pid) { continue }
                guard canSkip(pid) else { return nil }
                continue
            }
            for fd in fds.prefix(count) where fd.proc_fdtype == PROX_FDTYPE_SOCKET {
                var info = socket_fdinfo()
                let size = Int32(MemoryLayout.size(ofValue: info))
                guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size else {
                    if errno == EBADF || errno == ESRCH || !stillRunning(pid) { continue }
                    guard canSkip(pid) else { return nil }
                    continue
                }
                guard info.psi.soi_family == AF_UNIX, Int32(info.psi.soi_options) & SO_ACCEPTCONN != 0 else { continue }
                let bound = withUnsafeBytes(of: &info.psi.soi_proto.pri_un.unsi_addr.ua_sun.sun_path) {
                    String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8)
                }
                guard bound == socket else { continue }
                var process = proc_bsdinfo()
                let length = Int32(MemoryLayout.size(ofValue: process))
                var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
                guard listener == nil, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &process, length) == length,
                      process.pbi_uid == getuid(), proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
                listener = (pid, String(cString: path))
            }
        }
        guard let listener, matches(listener.executable),
              !otherLogin || answeringProcess(socket) == listener.pid else { return nil }
        return listener.executable
    }

    /// The process that answers a Docker ping on this socket, if this user started listening on it.
    /// Until the reply arrives, the kernel may still name the process that created the socket.
    private static func answeringProcess(_ socket: String) -> pid_t? {
        var address = sockaddr_un()
        let path = Array(socket.utf8)
        guard path.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path) }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var on: Int32 = 1, limit = timeval(tv_sec: 2, tv_usec: 0)
        let limitSize = socklen_t(MemoryLayout<timeval>.size)
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, limitSize) == 0,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, limitSize) == 0,
              withUnsafePointer(to: &address, {
                  $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
              }) == 0 else { return nil }
        var owner = uid_t.max, group = gid_t.max
        guard getpeereid(fd, &owner, &group) == 0, owner == getuid() else { return nil }
        let ping = Array("GET /_ping HTTP/1.1\r\nHost: docker\r\n\r\n".utf8)
        var reply: UInt8 = 0
        guard send(fd, ping, ping.count, 0) == ping.count, recv(fd, &reply, 1, 0) == 1 else { return nil }
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0 else { return nil }
        return pid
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
