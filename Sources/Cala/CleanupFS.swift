import Darwin
import Foundation
import CryptoKit

/// Validates cleanup paths and applies filesystem actions without following symlinks.
enum CleanupFS {
    /// Verify the exact sequence returned by cat-file --batch, including its
    /// length framing. Stream payloads so large blobs never accumulate in memory.
    final class GitObjects {
        private var expected: Data
        private var header = Data()
        private var oid = Data()
        private var remaining: Int?
        private var sha1 = Insecure.SHA1()
        private var sha256 = SHA256()

        init(_ ids: Data) { expected = ids }

        var complete: Bool { expected.isEmpty && remaining == nil && header.isEmpty }

        func consume(_ bytes: ArraySlice<UInt8>) -> Bool {
            var chunk = bytes
            while !chunk.isEmpty {
                if let count = remaining {
                    if count > 0 {
                        let size = min(count, chunk.count)
                        chunk.prefix(size).withUnsafeBytes {
                            if oid.count == 40 { sha1.update(bufferPointer: $0) }
                            else { sha256.update(bufferPointer: $0) }
                        }
                        remaining = count - size
                        chunk = chunk.dropFirst(size)
                        continue
                    }
                    guard chunk.removeFirst() == 10 else { return false }
                    let digest = oid.count == 40 ? Data(sha1.finalize()) : Data(sha256.finalize())
                    let hex = Array("0123456789abcdef".utf8)
                    for (i, byte) in digest.enumerated() {
                        guard oid[2 * i] == hex[Int(byte >> 4)], oid[2 * i + 1] == hex[Int(byte & 15)] else { return false }
                    }
                    remaining = nil
                } else {
                    let end = chunk.firstIndex(of: 10) ?? chunk.endIndex
                    header.append(contentsOf: chunk[..<end])
                    guard header.count <= 128 else { return false }
                    if end == chunk.endIndex { return true }
                    chunk = chunk[(end + 1)...]
                    let fields = header.split(separator: 32)
                    guard fields.count == 3, [40, 64].contains(fields[0].count),
                          let count = Int(String(decoding: fields[2], as: UTF8.self)), count >= 0,
                          expected.starts(with: fields[0]), expected.dropFirst(fields[0].count).first == 10 else { return false }
                    oid = Data(fields[0])
                    expected = expected.dropFirst(oid.count + 1)
                    var prefix = Data(header.dropFirst(oid.count + 1))
                    prefix.append(0)
                    if oid.count == 40 { sha1 = Insecure.SHA1(); sha1.update(data: prefix) }
                    else { sha256 = SHA256(); sha256.update(data: prefix) }
                    remaining = count
                    header.removeAll(keepingCapacity: true)
                }
            }
            return true
        }
    }

    /// Read exactly the pinned length without disturbing another reader's offset.
    static func digest(_ fd: Int32, size: Int64, isCancelled: () -> Bool) -> Data? {
        guard size >= 0 else { return nil }
        var hash = SHA256(), offset: Int64 = 0
        var buffer = [UInt8](repeating: 0, count: Int(min(size, 256 * 1024)))
        while offset < size {
            guard !isCancelled() else { return nil }
            let n = pread(fd, &buffer, min(buffer.count, Int(size - offset)), offset)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { return nil }
            buffer.withUnsafeBytes { hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0.prefix(n))) }
            offset += Int64(n)
        }
        return Data(hash.finalize())
    }

    static func content(_ parent: Int32, _ name: String, _ st: stat, _ cancelled: () -> Bool) -> Data? {
        let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0, opened.st_mode & S_IFMT == S_IFREG, Identity(opened) == Identity(st),
              let bytes = digest(fd, size: st.st_size, isCancelled: cancelled),
              fstat(fd, &opened) == 0, Identity(opened) == Identity(st) else { return nil }
        return bytes
    }

    struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
        let birthSeconds: Int
        let birthNanos: Int
        let type: mode_t
        let size: off_t
        let allocatedBytes: Int64
        let modifiedSeconds: Int
        let modifiedNanos: Int

        let changedSeconds: Int
        let changedNanos: Int
        func matches(_ info: stat) -> Bool { self == Identity(info) }

        init(_ info: stat) {
            changedSeconds = info.st_mode & S_IFMT == S_IFREG ? info.st_ctimespec.tv_sec : 0
            changedNanos = info.st_mode & S_IFMT == S_IFREG ? info.st_ctimespec.tv_nsec : 0
            device = info.st_dev
            inode = info.st_ino
            birthSeconds = info.st_birthtimespec.tv_sec
            birthNanos = info.st_birthtimespec.tv_nsec
            type = info.st_mode & S_IFMT
            allocatedBytes = type == S_IFREG ? Int64(info.st_blocks) * 512 : 0
            size = type == S_IFDIR ? 0 : info.st_size
            modifiedSeconds = type == S_IFDIR ? 0 : info.st_mtimespec.tv_sec
            modifiedNanos = type == S_IFDIR ? 0 : info.st_mtimespec.tv_nsec
        }

        static func read(_ path: String) -> Self? {
            var info = stat()
            return lstat(path, &info) == 0 ? Self(info) : nil
        }
    }

    static func owner(of path: String, lookup: (String, uid_t) -> uid_t) -> uid_t? {
        var info = stat()
        return lstat(path, &info) == 0 ? lookup(path, info.st_uid) : nil
    }

    static var foreignFilesMessage: String {
        tx("Has files from another account and was not deleted.", "Tiene archivos de otra cuenta, no se borró.")
    }

    enum OwnershipCheck: Equatable {
        case complete, missing, incomplete, foreign(uid_t)

        var problem: String? {
            switch self {
            case .complete, .missing: return nil
            case .incomplete: return CleanupFS.incompleteInventoryMessage
            case .foreign: return CleanupFS.foreignFilesMessage
            }
        }
    }

    static var incompleteInventoryMessage: String {
        tx("Could not check everything, so it was not deleted.", "No se pudo revisar todo, no se borró.")
    }

    /// Require a complete physical walk before allowing any unlink in a root.
    static func checkOwnership(in path: String, lookup: (String, uid_t) -> uid_t,
                               isCancelled: () -> Bool) -> OwnershipCheck {
        var root = stat()
        guard lstat(path, &root) == 0 else { return errno == ENOENT ? .missing : .incomplete }
        func owner(_ path: String, _ info: stat) -> uid_t {
            info.st_uid == getuid() ? lookup(path, info.st_uid) : info.st_uid
        }
        let rootOwner = owner(path, root)
        if rootOwner != getuid() { return .foreign(rootOwner) }
        guard !isCancelled() else { return .incomplete }
        guard root.st_mode & S_IFMT == S_IFDIR else { return .complete }

        var result: OwnershipCheck = .complete
        func inspect(_ path: String, _ kind: Int32, _ info: stat?) -> Bool {
            guard let info, info.st_dev == root.st_dev,
                  kind != FTS_DNR, kind != FTS_ERR, kind != FTS_NS, kind != FTS_NSOK, kind != FTS_DC else {
                result = .incomplete
                return false
            }
            let uid = owner(path, info)
            if uid != getuid() { result = .foreign(uid) }
            return result == .complete && kind == FTS_D
        }
        func stopped() -> Bool { result != .complete || isCancelled() }
        if !WorktreeCleanupCore.walkMetadata(path, isCancelled: stopped, inspect) {
            if case .foreign = result { return result }
            guard !isCancelled() else { return .incomplete }
            result = .complete
            WorktreeCleanupCore.walk(path, shouldContinue: { !stopped() }, inspect)
        }
        guard result == .complete else { return result }
        var current = stat()
        guard !isCancelled(), lstat(path, &current) == 0, sameEntry(root, current),
              root.st_ctimespec.tv_sec == current.st_ctimespec.tv_sec,
              root.st_ctimespec.tv_nsec == current.st_ctimespec.tv_nsec else { return .incomplete }
        return .complete
    }

    /// Inspect the offered entries through directory descriptors. Any incomplete listing
    /// makes the entire root informational, including when a mount or checkout is encountered.
    static func cacheInventory(_ path: String, _ ctx: CleanupContext, excluding: ((String) -> Void)? = nil,
                               accepts: (String, Identity) -> Bool) -> [String: Identity]? {
        CleanupTiming.measure("inventory pinning") { readCacheInventory(path, ctx, excluding: excluding, accepts: accepts) }
    }

    private static func readCacheInventory(_ path: String, _ ctx: CleanupContext, excluding: ((String) -> Void)?,
                                           accepts: (String, Identity) -> Bool) -> [String: Identity]? {
        guard allowedPath(path, home: ctx.home) != nil, ctx.sameVolumeAsHome(path) else { return nil }
        let fd = openDirectory(path)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, outsideCheckout(fd, home: ctx.home) else { return nil }
        var result = [path: Identity(info)]
        func scan(_ fd: Int32, _ parent: String, retained: Bool = false) -> Bool {
            let listing = openat(fd, ".", directoryFlags)
            guard listing >= 0 else { return false }
            guard let dir = fdopendir(listing) else { close(listing); return false }
            defer { closedir(dir) }
            while !ctx.isCancelled() {
                errno = 0
                guard let item = readdir(dir) else { return errno == 0 }
                guard let name = withUnsafeBytes(of: item.pointee.d_name, {
                    String(validatingUTF8: $0.baseAddress!.assumingMemoryBound(to: CChar.self))
                }) else { return false }
                if name == "." || name == ".." { continue }
                let relative = parent.isEmpty ? name : parent + "/" + name
                let key = pathKey(name)
                let absolute = path + "/" + relative
                guard let entry = entry(at: fd, name: name), entry.st_dev == info.st_dev,
                      entry.st_uid == getuid(), ctx.entryOwner(absolute, entry.st_uid) == getuid() else { return false }
                let pinned: Bool
                if retained {
                    pinned = false
                } else {
                    guard key != ".git", !isRecoveryName(key) else { return false }
                    let identity = Identity(entry)
                    pinned = !protectedCacheKey(key) && accepts(relative, identity)
                    if pinned { result[absolute] = identity }
                    else {
                        guard let excluding else { return false }
                        excluding(absolute)
                    }
                }
                if entry.st_mode & S_IFMT == S_IFDIR {
                    let child = openat(fd, name, directoryFlags)
                    guard child >= 0 else { return false }
                    defer { close(child) }
                    var opened = stat()
                    guard fstat(child, &opened) == 0, sameEntry(entry, opened), scan(child, relative, retained: !pinned) else { return false }
                }
            }
            return false
        }
        guard info.st_uid == getuid(), ctx.entryOwner(path, info.st_uid) == getuid(), scan(fd, "") else { return nil }
        return result
    }

    private static let protectedNames: Set<String> = [
        ".git", ".config", ".ssh", ".gnupg", ".aws", ".kube", ".docker", "keychains",
        "application support", "preferences", "token", "stored_tokens", "conversations",
        "localhistory", "virtualenvs", ".npmrc", ".pypirc", ".netrc"
    ]

    static func protectedCacheName(_ name: String) -> Bool { protectedCacheKey(pathKey(name)) }

    private static func protectedCacheKey(_ key: String) -> Bool {
        protectedNames.contains(key)
            || key.hasPrefix("credentials") || key.hasPrefix("id_")
            || [".pem", ".key", ".conf", ".toml", ".ini", ".cfg"].contains(where: key.hasSuffix)
    }

    static func previewCacheRoot(_ path: String, home: String) -> Identity? {
        guard allowedPath(path, home: home) == path else { return nil }
        let fd = openDirectory(path)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), outsideCheckout(fd, home: home) else { return nil }
        return Identity(info)
    }

    static func isAcceptableRoot(_ path: String, home: String) -> Bool {
        guard let path = allowedPath(path, home: home) else { return false }
        let fd = openDirectory(path)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return outsideCheckout(fd, home: home) && treeWithoutCheckout(fd, isCancelled: { false })
    }

    static func sameVolumeAsHome(_ path: String, home: String) -> Bool {
        guard let path = absolutePath(path), let device = homeDevice(home) else { return false }
        if path == "/" {
            var info = stat()
            return lstat(path, &info) == 0 && info.st_dev == device
        }
        return withParent(of: path) { parent, name in
            guard let info = entry(at: parent, name: name) else { return false }
            return info.st_dev == device && (info.st_mode & S_IFMT) != S_IFLNK
        } ?? false
    }

    /// Empties validated roots, preserving each root and entries that are kept or in use.
    static func emptyContents(roots: [String], keep: [String], context: CleanupContext) -> [String] {
        emptyContentsMeasured(roots: roots, keep: keep, context: context).problems
    }

    static func emptyContentsMeasured(roots: [String], keep: [String], context: CleanupContext,
                                      verifyVersions: Bool = false, stopBeforeRemoval: () -> String? = { nil },
                                      verifyRoot: (String) -> Bool = { _ in true })
        -> (problems: [String], bytes: Int64, unlinked: Set<String>, completed: Set<String>) {
        var bytes: Int64 = 0
        var unlinked = Set<String>(), completed = Set<String>()
        let problems = empty(roots: roots, keep: keep, context: context, verifyVersions: verifyVersions,
                             stopBeforeRemoval: stopBeforeRemoval, verifyRoot: verifyRoot,
                             didUnlink: { unlinked.insert($0) }, didEmpty: { completed.insert($0) }) { bytes += $0 }
        return (problems, bytes, unlinked, completed)
    }

    private static func empty(roots: [String], keep: [String], context: CleanupContext,
                              verifyVersions: Bool, stopBeforeRemoval: () -> String?,
                              verifyRoot: (String) -> Bool,
                              didUnlink: (String) -> Void, didEmpty: (String) -> Void,
                              record: @escaping (Int64) -> Void) -> [String] {
        guard !roots.isEmpty else { return [] }
        guard !context.isCancelled() else { return [cancelled] }
        if roots.count > 1 {
            for path in roots {
                if let reason = checkOwnership(in: path, lookup: context.entryOwner, isCancelled: context.isCancelled).problem {
                    return [problem(path, reason)]
                }
            }
        }
        guard let device = homeDevice(context.home) else { return [homeUnavailable] }
        var problems: [String] = []
        // Share a recent process snapshot across small roots. Each root still checks its own access and identity.
        var usageContext = context
        if let capture = context.liveUsage {
            var reading: (usage: WorktreeProcessUsage, taken: TimeInterval)?
            usageContext.liveUsage = {
                let now = ProcessInfo.processInfo.systemUptime
                if let reading, now - reading.taken < 2 { return reading.usage }
                guard let usage = capture(), !usage.ownInspectionFailed else { return nil }
                reading = (usage, now)
                return usage
            }
        }
        for root in roots {
            if context.isCancelled() { return problems + [cancelled] }
            guard let path = allowedPath(root, home: context.home), context.sameVolumeAsHome(path) else {
                problems.append(problem(root, tx("The folder cannot be emptied safely.", "La carpeta no se puede vaciar de forma segura.")))
                continue
            }
            let scannedRoot = Identity.read(path)
            let ownership = checkOwnership(in: path, lookup: context.entryOwner, isCancelled: context.isCancelled)
            guard ownership == .complete else {
                return problems + [problem(path, ownership.problem ?? incompleteInventoryMessage)]
            }
            if context.approvedEntries == nil {
                let checked: Bool = {
                    let fd = openDirectory(path)
                    guard fd >= 0 else { return false }
                    defer { close(fd) }
                    var info = stat()
                    return fstat(fd, &info) == 0 && scannedRoot?.matches(info) == true
                        && outsideCheckout(fd, home: context.home) && treeWithoutCheckout(fd, isCancelled: context.isCancelled)
                }()
                guard checked else {
                    problems.append(problem(root, protectedTree))
                    continue
                }
            }
            // The ownership walk has closed its descriptors. Opening the root before
            // checking use could make Cala's own descriptor look like an active writer.
            guard let busy = usageContext.busyPaths(for: path) else {
                problems.append(problem(path, busyUnavailable))
                continue
            }
            let busyPaths = busy.compactMap(absolutePath).map(pathKey)
            let rootKey = pathKey(path)
            let scopedBusy = busyPaths.filter { contains(rootKey, $0) }
            guard !scopedBusy.contains(rootKey), context.approvedEntries == nil || scopedBusy.isEmpty else {
                problems.append(problem(root, tx("The folder is in use.", "La carpeta está en uso.")))
                continue
            }
            let fd = openDirectory(path)
            guard fd >= 0 else {
                problems.append(problem(root, tx("The folder changed or is unavailable.", "La carpeta no está disponible o cambió.")))
                continue
            }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, scannedRoot?.matches(info) == true, info.st_uid == getuid(), info.st_dev == device,
                  context.approvedEntries.map({ $0[path]?.matches(info) == true }) ?? true else {
                problems.append(problem(root, tx("The folder is on another volume.", "La carpeta está en otro volumen.")))
                continue
            }
            guard outsideCheckout(fd, home: context.home) else {
                problems.append(problem(root, protectedTree))
                continue
            }
            guard verifyRoot(root) else {
                problems.append(problem(root, tx("The folder changed or is in use.", "La carpeta cambió o está en uso.")))
                continue
            }
            if let reason = stopBeforeRemoval() { return problems + [reason] }
            guard stillAtPath(fd, path), !context.isCancelled() else {
                return problems + [problem(path, incompleteInventoryMessage)]
            }
            context.deletionProgress?(.phase(.deleting))
            let kept = keep.compactMap { absolutePath($0.hasPrefix("/") ? $0 : path + "/" + $0) }.map(pathKey)
            if kept.contains(where: { contains($0, rootKey) }) { continue }
            if let approved = context.approvedEntries {
                let prefix = path + "/"
                let exclusions = Set(kept.filter { contains(rootKey, $0) })
                let parents = CleanupRules.PathIndex(Array(exclusions))
                var unlinked = false
                let issue = unlinkContents(fd, device: device, isCancelled: context.isCancelled,
                    skip: { !exclusions.isEmpty && exclusions.contains(pathKey(prefix + $0)) },
                    retain: { !exclusions.isEmpty && parents.overlaps([prefix + $0]) },
                    lookup: { relative in
                    guard let pin = approved[prefix + relative], pin.device == device else { return nil }
                    return (pin.inode, pin.type)
                }, validate: { relative, info in
                    !verifyVersions || approved[prefix + relative]?.matches(info) == true
                }, removed: { _, st in
                    unlinked = true
                    if st.st_nlink == 1 || st.st_mode & S_IFMT == S_IFDIR { record(Int64(st.st_blocks) * 512) }
                })
                if unlinked { didUnlink(root) }
                if let issue { problems.append(problem(path, issue)) }
                else { didEmpty(root) }
                continue
            }
            let walk = Removal(
                approved: context.approvedEntries, device: device, home: context.home,
                keep: kept.filter { contains(rootKey, $0) },
                busy: scopedBusy, isCancelled: context.isCancelled, record: record
            )
            if let issue = walk.empty(fd, path: path) { problems.append(issue) }
        }
        return problems
    }

    /// Removes explicitly named entries. If process inspection fails, nothing is removed.
    static func removeItems(_ paths: [String], context: CleanupContext,
                            approvedProcesses: Set<WorktreeProcessUsage.Owner> = [],
                            verifySession: @escaping (Bool) -> Bool = { _ in true },
                            recordDeletedBytes: ((Int64) -> Void)? = nil) -> [String] {
        // Preflight every member before deleting the first transcript or companion.
        for path in paths {
            if let reason = checkOwnership(in: path, lookup: context.entryOwner, isCancelled: context.isCancelled).problem {
                return [problem(path, reason)]
            }
        }
        let issues = changeItems(paths, context: context) { parent, name, path, _ in
            guard let info = entry(at: parent, name: name),
                  context.approvedEntries.map({ $0[path]?.matches(info) == true }) ?? true else {
                return problem(path, tx("The item changed.", "El elemento cambió."))
            }
            return nil
        }
        guard issues.isEmpty else { return issues }
        return changeItems(paths, context: context, beforeFirstRemoval: {
            var closedProcesses = false
            if let capture = context.liveUsage {
                guard let users = context.processUsers(for: paths, capture: capture) else { return busyUnavailable }
                if !users.isEmpty {
                    guard context.allowProcessTermination, users.isSubset(of: approvedProcesses),
                          approvedProcesses.allSatisfy(\.canTerminate),
                          let entries = context.approvedEntries, paths.allSatisfy({ entries[$0] != nil && Identity.read($0) == entries[$0] }),
                          WorktreeProcessUsage.terminate(users) else { return itemInUse }
                    closedProcesses = true
                }
            } else {
                for path in paths {
                    guard let busy = context.busyPaths(for: path) else { return busyUnavailable }
                    let root = pathKey(path)
                    if busy.compactMap(absolutePath).map(pathKey).contains(where: { contains(root, $0) }) { return itemInUse }
                }
            }
            guard verifySession(closedProcesses) else { return itemInUse }
            guard closedProcesses else { return nil }
            // Check again after shutdown and session revalidation, before any member is unlinked.
            guard let capture = context.liveUsage,
                  let users = context.processUsers(for: paths, capture: capture) else { return busyUnavailable }
            guard users.isEmpty else {
                return tx("The item is in use again and was kept.", "El elemento volvió a estar en uso y se conservó.")
            }
            return nil
        }) { parent, name, path, device in
            context.deletionProgress?(.phase(.deleting))
            return Removal(approved: context.approvedEntries, device: device, home: context.home,
                    keep: [], busy: [], isCancelled: context.isCancelled, record: recordDeletedBytes)
                .remove(at: parent, name: name, path: path)
        }
    }

    static func deletePinnedFolder(_ dir: WorktreeRegenerableDir, approved: Identity, ctx: CleanupContext,
                                   beforeDelete: ((String) -> Void)? = nil, validate: (() -> Bool)? = nil,
                                   recordDeletedBytes: ((Int64) -> Void)? = nil,
                                   didUnlink: (() -> Void)? = nil) -> String? {
        guard allowedPath(dir.path, home: ctx.home) == dir.path,
              let identity = dir.identity, let inventory = dir.pinnedInventory,
              Identity.read(dir.path) == approved, approved.device == homeDevice(ctx.home) else {
            return tx("Could not verify the folder.", "No se pudo verificar la carpeta.")
        }
        beforeDelete?(dir.path)
        let ownership = checkOwnership(in: dir.path, lookup: ctx.entryOwner, isCancelled: ctx.isCancelled)
        guard ownership == .complete else { return ownership.problem ?? incompleteInventoryMessage }
        guard let users = ctx.busyPaths(for: dir.path), !CacheSourceSupport.overlaps(dir.path, any: users),
              WorktreeDirectoryID.read(dir.path) == identity, validate?() != false else {
            return tx("The folder changed or is in use.", "La carpeta cambió o está en uso.")
        }
        return WorktreeCleanupCore.deletePinnedTree(dir.path, identity: identity, inventory: inventory,
            isCancelled: ctx.isCancelled, didUnlink: didUnlink.map { notify in { _, _ in notify() } },
            willDelete: ctx.deletionProgress.map { progress in { progress(.phase(.deleting)) } },
            recordDeletedBytes: recordDeletedBytes)
    }

    /// Open each directory relative to its pinned parent. Only the final stat and
    /// unlink touch ordinary leaves. Never traverse a symlink or cross a device.
    static func unlinkContents(_ root: Int32, device: dev_t, isCancelled: () -> Bool,
                               skip: (String) -> Bool = { _ in false },
                               retain: (String) -> Bool = { _ in false },
                               lookup: (String) -> (inode: ino_t, type: mode_t)?,
                               validate: (String, stat) -> Bool = { _, _ in true },
                               removed: (String, stat) -> Void) -> String? {
        let changed = tx("An item changed. Remaining files were kept.", "Un elemento cambió. Se conservaron los archivos restantes.")
        let user = geteuid()
        let lock = NSLock()
        typealias Child = (name: String, relative: String, inode: ino_t, type: mode_t)
        func visit(_ fd: Int32, _ prefix: String, parallel: Bool) -> String? {
            let listing = dup(fd)
            guard listing >= 0 else { return changed }
            guard let dir = fdopendir(listing) else { close(listing); return changed }
            defer { closedir(dir) }
            var children: [Child] = []
            var marker: Child?
            while true {
                errno = 0
                guard let item = readdir(dir) else {
                    if errno != 0 { return changed }
                    break
                }
                guard let name = withUnsafeBytes(of: item.pointee.d_name, {
                    String(validatingUTF8: $0.baseAddress!.assumingMemoryBound(to: CChar.self))
                }) else { return changed }
                if name == "." || name == ".." { continue }
                let relative = prefix + name
                if skip(relative) { continue }
                guard let pin = lookup(relative), pin.inode == item.pointee.d_ino else { return changed }
                let child = (name, relative, pin.inode, pin.type)
                if name == ".git" { marker = child } else { children.append(child) }
            }
            func remove(_ child: Child, parallel: Bool) -> String? {
                let (name, relative, inode, type) = child
                guard !isCancelled() else { return cancelled }
                var info = stat()
                if type == S_IFDIR {
                    let child = openat(fd, name, directoryFlags)
                    guard child >= 0 else { return changed }
                    defer { close(child) }
                    guard fstat(child, &info) == 0, info.st_dev == device, info.st_ino == inode,
                          info.st_uid == user else { return changed }
                    if let issue = visit(child, relative + "/", parallel: parallel) { return issue }
                    if retain(relative) { return nil }
                }
                if name == ".git" {
                    // Leave the checkout registered if new files arrived during deletion.
                    rewinddir(dir)
                    while true {
                        errno = 0
                        guard let entry = readdir(dir) else {
                            if errno != 0 { return changed }
                            break
                        }
                        let leaf = withUnsafeBytes(of: entry.pointee.d_name) {
                            String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self))
                        }
                        guard leaf == "." || leaf == ".." || leaf == ".git" else { return changed }
                    }
                }
                guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_dev == device,
                      info.st_ino == inode, info.st_mode & S_IFMT == type, info.st_uid == user,
                      validate(relative, info) else { return changed }
                guard unlinkat(fd, name, type == S_IFDIR ? AT_REMOVEDIR : 0) == 0 else {
                    return problem(relative, String(cString: strerror(errno)))
                }
                lock.withLock { removed(relative, info) }
                return nil
            }
            // Disjoint package directories can drain concurrently. Fan out only
            // once per branch, and finish all workers before removing .git.
            if !parallel, children.count >= 8, children.allSatisfy({ $0.type == S_IFDIR }) {
                var next = 0, failure: String?
                DispatchQueue.concurrentPerform(iterations: 4) { _ in
                    while let child = lock.withLock({ () -> Child? in
                        guard failure == nil, next < children.count else { return nil }
                        defer { next += 1 }
                        return children[next]
                    }) {
                        if let issue = remove(child, parallel: true) {
                            lock.withLock { failure = failure ?? issue }
                            break
                        }
                    }
                }
                if let failure { return failure }
            } else {
                for child in children {
                    if let issue = remove(child, parallel: parallel) { return issue }
                }
            }
            return marker.flatMap { remove($0, parallel: parallel) }
        }
        return visit(root, "", parallel: false)
    }

    /// A directory descriptor remains valid even after a rename out of the approved tree.
    static func stillAtPath(_ fd: Int32, _ path: String) -> Bool {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        return fcntl(fd, F_GETPATH, &buffer) == 0 && String(validatingUTF8: buffer) == path
    }

    private static let recoveryPrefix = ".cala-recovery-"

    static func isRecoveryName(_ name: String) -> Bool {
        name.hasPrefix(recoveryPrefix) && UUID(uuidString: String(name.dropFirst(recoveryPrefix.count))) != nil
    }

    /// One lazily created holder per open parent. Never recurse into a holder:
    /// an unexpected entry, or one we couldn't restore, must survive.
    final class Isolation {
        let holder = recoveryPrefix + UUID().uuidString
        private(set) var fd: Int32 = -1
        private var identity: WorktreeDirectoryID?
        private let parent: Int32
        private let base: String

        init(_ parent: Int32, _ base: String) {
            self.parent = parent
            self.base = base
        }

        func prepare(device: dev_t) -> Bool {
            if fd >= 0 { return inPlace() }
            guard stillAtPath(parent, base), mkdirat(parent, holder, 0o700) == 0 else { return false }
            fd = openat(parent, holder, directoryFlags)
            var info = stat()
            guard fd >= 0, fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
                  info.st_dev == device else { return false }
            identity = WorktreeDirectoryID(info)
            return inPlace()
        }

        func inPlace() -> Bool {
            identity != nil && entry(at: parent, name: holder).flatMap(WorktreeDirectoryID.init) == identity
                && stillAtPath(parent, base)
        }

        deinit {
            if fd >= 0 {
                if inPlace() { _ = unlinkat(parent, holder, AT_REMOVEDIR) }
                close(fd)
            }
        }
    }

    /// A public name can change even after its last fstatat. Move just that entry
    /// into a fresh sibling directory and verify what actually moved. The original
    /// parent and leaf are encoded by the layout, even if the process stops here.
    static func isolatedUnlink(parent: Int32, name: String, path: String, expected: stat,
                               isCancelled: () -> Bool, digest: Data? = nil, isolation: Isolation? = nil,
                               authorize: (() -> Bool)? = nil, beforeMove: (() -> Void)? = nil,
                               verify: (Int32, stat) -> Bool = { _, _ in true }) -> String? {
        let changed = tx("The item changed or could not be isolated safely.", "El elemento cambió o no se pudo aislar de forma segura.")
        let space = isolation ?? Isolation(parent, (path as NSString).deletingLastPathComponent)
        defer { withExtendedLifetime(space) {} }
        guard name != ".", name != "..", !name.isEmpty, !name.contains("/"), !isRecoveryName(name),
              !isCancelled(), space.prepare(device: expected.st_dev) else { return changed }
        let fd = space.fd
        func matches(_ a: stat, _ b: stat, includingChangeTime: Bool) -> Bool {
            WorktreeCleanupCore.sameMovedEntry(a, b) && a.st_size == b.st_size
                && a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec
                && a.st_mode == b.st_mode && a.st_nlink == b.st_nlink
                && a.st_uid == b.st_uid && a.st_gid == b.st_gid && a.st_flags == b.st_flags
                && (!includingChangeTime || (a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec
                    && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec))
        }
        guard !isCancelled(), let current = entry(at: parent, name: name),
              matches(expected, current, includingChangeTime: true) else { return changed }
        let bytes = expected.st_mode & S_IFMT == S_IFREG ? digest ?? content(parent, name, current, isCancelled) : nil
        guard expected.st_mode & S_IFMT != S_IFREG || bytes != nil else { return changed }
        beforeMove?()
        guard renameatx_np(parent, name, fd, name, UInt32(RENAME_EXCL)) == 0 else { return changed }
        // Rename updates ctime. Pin the new ctime before any further content checks.
        if let moved = entry(at: fd, name: name), matches(current, moved, includingChangeTime: false),
           verify(fd, moved), bytes == nil || content(fd, name, moved, isCancelled) == bytes, !isCancelled(), space.inPlace(), authorize?() != false,
           let final = entry(at: fd, name: name), matches(moved, final, includingChangeTime: true),
           unlinkat(fd, name, final.st_mode & S_IFMT == S_IFDIR ? AT_REMOVEDIR : 0) == 0 { return nil }
        if renameatx_np(fd, name, parent, name, UInt32(RENAME_EXCL)) == 0 { return changed }
        return tx("Deletion stopped. Check the item kept at ", "Se detuvo la eliminación. Revisa el elemento conservado en ")
            + (path as NSString).deletingLastPathComponent + "/" + space.holder + "/" + name
    }

    private static func changeItems(_ paths: [String], context: CleanupContext,
                                    beforeFirstRemoval: (() -> String?)? = nil,
                                    action: (Int32, String, String, dev_t) -> String?) -> [String] {
        guard !paths.isEmpty else { return [] }
        guard !context.isCancelled() else { return [cancelled] }
        guard let device = homeDevice(context.home) else { return [homeUnavailable] }

        var problems: [String] = []
        let removing = beforeFirstRemoval != nil
        var beforeFirstRemoval = beforeFirstRemoval
        for requested in paths {
            if context.isCancelled() { return problems + [cancelled] }
            guard let path = allowedPath(requested, home: context.home), context.sameVolumeAsHome(path) else {
                problems.append(problem(requested, tx("The item cannot be changed safely.", "El elemento no se puede modificar de forma segura.")))
                continue
            }
            let issue = withParent(of: path) { parent, name -> String? in
                guard let info = entry(at: parent, name: name), (info.st_mode & S_IFMT) != S_IFLNK,
                      info.st_dev == device else {
                    return problem(path, tx("The item changed or is unavailable.", "El elemento no está disponible o cambió."))
                }
                guard outsideCheckout(parent, home: context.home), pathKey(name) != ".git" else {
                    return problem(path, protectedTree)
                }
                if (info.st_mode & S_IFMT) == S_IFDIR {
                    let fd = openat(parent, name, directoryFlags)
                    guard fd >= 0 else { return problem(path, protectedTree) }
                    defer { close(fd) }
                    var opened = stat()
                    guard fstat(fd, &opened) == 0, sameEntry(info, opened),
                          treeWithoutCheckout(fd, isCancelled: context.isCancelled) else {
                        return problem(path, protectedTree)
                    }
                }
                if removing {
                    let ownership = checkOwnership(in: path, lookup: context.entryOwner, isCancelled: context.isCancelled)
                    guard ownership == .complete else { return problem(path, ownership.problem ?? incompleteInventoryMessage) }
                }
                if let reason = beforeFirstRemoval?() { return problem(path, reason) }
                guard let current = entry(at: parent, name: name), sameEntry(info, current),
                      context.approvedEntries.map({ $0[path]?.matches(current) == true }) ?? true,
                      !context.isCancelled() else { return problem(path, tx("The item changed or the operation was canceled.", "El elemento cambió o se canceló la operación.")) }
                guard outsideCheckout(parent, home: context.home) else { return problem(path, protectedTree) }
                beforeFirstRemoval = nil
                return action(parent, name, path, device)
            } ?? problem(path, tx("The folder containing the item changed or is unavailable.", "La carpeta que contiene el elemento no está disponible o cambió."))
            if let issue {
                problems.append(issue)
                if beforeFirstRemoval != nil { break }
            }
        }
        return problems
    }

    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    private static var busyUnavailable: String { tx("Could not check which files are in use.", "No se pudo comprobar qué archivos están en uso.") }
    private static var itemInUse: String { tx("The item is in use.", "El elemento está en uso.") }
    private static var protectedTree: String { tx("The folder contains Git work or its contents could not be checked.", "La carpeta contiene trabajo de Git o no se pudo comprobar su contenido.") }
    private static var homeUnavailable: String { tx("Could not verify the home folder.", "No se pudo verificar la carpeta de inicio.") }
    private static var cancelled: String { tx("The operation was canceled.", "Se canceló la operación.") }

    private static func problem(_ path: String, _ reason: String) -> String { "\(path): \(reason)" }

    private static func absolutePath(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
        let components = path.split(separator: "/")
        guard !components.contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        return "/" + components.joined(separator: "/")
    }

    private static func pathKey(_ path: String) -> String {
        // Protect common macOS paths even when the volume is case-insensitive.
        let lower = path.lowercased()
        return lower.utf8.allSatisfy { $0 < 128 } ? lower : lower.precomposedStringWithCanonicalMapping
    }

    private static func contains(_ root: String, _ path: String) -> Bool {
        root == "/" || root == path || path.hasPrefix(root + "/")
    }

    static func overlapsArchives(_ path: String, home: String) -> Bool {
        guard let home = absolutePath(home), let path = absolutePath(path) else { return true }
        let archives = pathKey(home + "/Library/Developer/Xcode/Archives")
        let candidate = pathKey(path)
        return contains(archives, candidate) || contains(candidate, archives)
    }

    static func allowedPath(_ path: String, home: String) -> String? {
        guard let path = absolutePath(path), let home = absolutePath(home), home != "/" else { return nil }
        let key = pathKey(path), homeKey = pathKey(home)
        guard !contains(key, homeKey), !overlapsArchives(path, home: home),
              !key.split(separator: "/").contains(where: { isRecoveryName(String($0)) }) else { return nil }

        let system = ["/applications", "/system", "/library", "/usr", "/bin", "/sbin", "/dev",
                      "/private/etc", "/private/var/db", homeKey + "/.trash", homeKey + "/.git"]
        guard !system.contains(where: { contains($0, key) || contains(key, $0) }) else { return nil }

        let homeFolders = ["library", "documents", "desktop", "downloads", "library/application support"]
        guard !homeFolders.contains(where: { key == homeKey + "/" + $0 }) else { return nil }

        // The locator knows the standard Homebrew prefixes and other installation paths.
        let (armBrew, intelBrew) = ToolLocator.homebrewPrefixes
        guard ![armBrew, intelBrew].map(pathKey).contains(where: { contains(key, $0) }) else { return nil }
        return path
    }

    private static func openDirectory(_ path: String) -> Int32 {
        let components = path.split(separator: "/").map(String.init)
        return WorktreeCleanupCore.openNoFollow("/", components[...])
    }

    private static func homeDevice(_ home: String) -> dev_t? {
        guard let home = absolutePath(home) else { return nil }
        let fd = openDirectory(home)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        return fstat(fd, &info) == 0 ? info.st_dev : nil
    }

    private static func withParent<T>(of path: String, _ body: (Int32, String) -> T) -> T? {
        guard let last = path.lastIndex(of: "/"), last != path.index(before: path.endIndex) else { return nil }
        let parent = last == path.startIndex ? "/" : String(path[..<last])
        let fd = openDirectory(parent)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        return body(fd, String(path[path.index(after: last)...]))
    }

    private static func entry(at parent: Int32, name: String) -> stat? {
        var info = stat()
        return fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 ? info : nil
    }

    private static func sameEntry(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino && (a.st_mode & S_IFMT) == (b.st_mode & S_IFMT)
    }

    // A .git directory, gitfile (linked worktree), or even a dangling marker protects the tree.
    // A failed lookup is only evidence of absence when the kernel reports ENOENT.
    private static func hasNoGitMarker(_ fd: Int32) -> Bool {
        var info = stat()
        return fstatat(fd, ".git", &info, AT_SYMLINK_NOFOLLOW) == -1 && errno == ENOENT
    }

    private static func outsideCheckout(_ fd: Int32, home: String) -> Bool {
        var boundary = stat()
        guard lstat(home, &boundary) == 0 else { return false }
        var current = dup(fd)
        guard current >= 0 else { return false }
        defer { close(current) }
        while true {
            var here = stat()
            guard fstat(current, &here) == 0 else { return false }
            if sameEntry(here, boundary) { return hasNoGitMarker(current) }
            guard hasNoGitMarker(current) else { return false }
            let parent = openat(current, "..", directoryFlags)
            guard parent >= 0 else { return false }
            close(current)
            current = parent
            var above = stat()
            guard fstat(parent, &above) == 0 else { return false }
            if sameEntry(here, above) { return true } // A cache outside home was checked up to /.
        }
    }

    /// Verify the whole tree before deleting even its first sibling. Walk only real directories.
    private static func treeWithoutCheckout(_ fd: Int32, isCancelled: () -> Bool) -> Bool {
        guard !isCancelled(), hasNoGitMarker(fd) else { return false }
        var root = stat()
        guard fstat(fd, &root) == 0 else { return false }
        let listing = openat(fd, ".", directoryFlags)
        guard listing >= 0 else { return false }
        guard let dir = fdopendir(listing) else { close(listing); return false }
        defer { closedir(dir) }
        while !isCancelled() {
            errno = 0
            guard let item = readdir(dir) else { return errno == 0 }
            let type = Int32(item.pointee.d_type)
            guard type == DT_DIR || type == DT_UNKNOWN else { continue }
            let safe = withUnsafeBytes(of: item.pointee.d_name) { raw -> Bool in
                let name = raw.baseAddress!.assumingMemoryBound(to: CChar.self)
                if strcmp(name, ".") == 0 || strcmp(name, "..") == 0 { return true }
                if isRecoveryName(String(cString: name)) { return false }
                if type == DT_UNKNOWN {
                    var info = stat()
                    guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return false }
                    if info.st_mode & S_IFMT != S_IFDIR { return true }
                }
                let child = openat(fd, name, directoryFlags)
                guard child >= 0 else { return false }
                defer { close(child) }
                var info = stat()
                return fstat(child, &info) == 0 && info.st_dev == root.st_dev
                    && treeWithoutCheckout(child, isCancelled: isCancelled)
            }
            if !safe { return false }
        }
        return false
    }

    private struct Removal {
        var approved: [String: Identity]? = nil
        let device: dev_t
        let home: String
        let keep: [String]
        let busy: [String]
        let isCancelled: () -> Bool
        var record: ((Int64) -> Void)?

        func empty(_ fd: Int32, path: String) -> String? {
            guard outsideCheckout(fd, home: home) else { return problem(path, protectedTree) }
            let listingFD = openat(fd, ".", directoryFlags)
            guard listingFD >= 0 else { return problem(path, tx("Could not read the folder.", "No se pudo leer la carpeta.")) }
            guard let directory = fdopendir(listingFD) else {
                close(listingFD)
                return problem(path, tx("Could not read the folder.", "No se pudo leer la carpeta."))
            }
            defer { closedir(directory) }
            var names: [String] = []
            var firstProblem: String?
            while true {
                if isCancelled() { return cancelled }
                errno = 0
                guard let item = readdir(directory) else {
                    if errno != 0 { return problem(path, tx("Could not read the entire folder.", "No se pudo leer la carpeta completa.")) }
                    break
                }
                let name = withUnsafeBytes(of: item.pointee.d_name) {
                    String(validatingUTF8: $0.baseAddress!.assumingMemoryBound(to: CChar.self))
                }
                guard let name else {
                    firstProblem = problem(path, tx("Could not read a file name.", "No se pudo leer un nombre de archivo."))
                    continue
                }
                if name != ".", name != ".." { names.append(name) }
            }
            for name in names {
                if isCancelled() { return cancelled }
                let issue = remove(at: fd, name: name, path: path + "/" + name)
                if let issue { return issue }
            }
            return firstProblem
        }

        func remove(at parent: Int32, name: String, path: String) -> String? {
            if isCancelled() { return cancelled }
            guard pathKey(name) != ".git", !isRecoveryName(name), hasNoGitMarker(parent) else { return problem(path, protectedTree) }
            let key = pathKey(path)
            if keep.contains(key) || busy.contains(where: { contains(key, $0) }) { return nil }
            let keepDescendant = keep.contains { contains(key, $0) }

            guard let info = entry(at: parent, name: name) else {
                return errno == ENOENT ? nil : problem(path, tx("Could not verify the item.", "No se pudo verificar el elemento."))
            }
            guard info.st_uid == geteuid(), info.st_dev == device, approved.map({ $0[path]?.matches(info) == true }) ?? true else { return problem(path, tx("The item changed.", "El elemento cambió.")) }
            if (info.st_mode & S_IFMT) != S_IFDIR {
                if keepDescendant { return nil }
                guard outsideCheckout(parent, home: home) else { return problem(path, protectedTree) }
                let bytes = info.st_nlink == 1 ? Int64(info.st_blocks) * 512 : 0
                guard !isCancelled(), CleanupFS.stillAtPath(parent, (path as NSString).deletingLastPathComponent),
                      entry(at: parent, name: name).map(Identity.init) == Identity(info) else {
                    return problem(path, tx("The item changed.", "El elemento cambió."))
                }
                guard unlinkat(parent, name, 0) == 0 else { return problem(path, String(cString: strerror(errno))) }
                record?(bytes)
                return nil
            }

            let fd = openat(parent, name, directoryFlags)
            guard fd >= 0 else { return problem(path, tx("The folder changed or is unavailable.", "La carpeta no está disponible o cambió.")) }
            defer { close(fd) }
            var opened = stat()
            guard fstat(fd, &opened) == 0, sameEntry(info, opened) else {
                return problem(path, tx("The folder changed.", "La carpeta cambió."))
            }
            if let issue = empty(fd, path: path) { return issue }
            if keepDescendant { return nil }
            if isCancelled() { return cancelled }
            guard outsideCheckout(fd, home: home), CleanupFS.stillAtPath(fd, path),
                  let current = entry(at: parent, name: name), Identity(opened) == Identity(current) else {
                return problem(path, tx("The folder changed.", "La carpeta cambió."))
            }
            guard unlinkat(parent, name, AT_REMOVEDIR) == 0 else { return problem(path, String(cString: strerror(errno))) }
            record?(Int64(current.st_blocks) * 512)
            return nil
        }
    }
}
