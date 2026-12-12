import Darwin
import Foundation

/// Validates cleanup paths and applies filesystem actions without following symlinks.
enum CleanupFS {
    struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
        let type: mode_t
        let size: off_t
        let allocatedBytes: Int64
        let modifiedSeconds: Int
        let modifiedNanos: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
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
        func scan(_ fd: Int32, _ parent: String) -> Bool {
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
                guard key != ".git", let entry = entry(at: fd, name: name),
                      entry.st_dev == info.st_dev else { return false }
                guard !protectedCacheKey(key), entry.st_uid == getuid(),
                      accepts(relative, Identity(entry)) else {
                    guard let excluding else { return false }
                    excluding(path + "/" + relative)
                    continue
                }
                result[path + "/" + relative] = Identity(entry)
                if entry.st_mode & S_IFMT == S_IFDIR {
                    let child = openat(fd, name, directoryFlags)
                    guard child >= 0 else { return false }
                    defer { close(child) }
                    var opened = stat()
                    guard fstat(child, &opened) == 0, sameEntry(entry, opened), scan(child, relative) else { return false }
                }
            }
            return false
        }
        guard info.st_uid == getuid(), scan(fd, "") else { return nil }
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
                                      stopBeforeRemoval: () -> String? = { nil },
                                      verifyRoot: (String) -> Bool = { _ in true })
        -> (problems: [String], bytes: Int64) {
        var bytes: Int64 = 0
        let problems = empty(roots: roots, keep: keep, context: context,
                             stopBeforeRemoval: stopBeforeRemoval, verifyRoot: verifyRoot) { bytes += $0 }
        return (problems, bytes)
    }

    private static func empty(roots: [String], keep: [String], context: CleanupContext,
                              stopBeforeRemoval: () -> String?,
                              verifyRoot: (String) -> Bool,
                              record: @escaping (Int64) -> Void) -> [String] {
        guard !roots.isEmpty else { return [] }
        guard !context.isCancelled() else { return [cancelled] }
        guard let device = homeDevice(context.home) else { return [homeUnavailable] }
        var problems: [String] = []
        for root in roots {
            if context.isCancelled() { return problems + [cancelled] }
            guard let path = allowedPath(root, home: context.home), context.sameVolumeAsHome(path) else {
                problems.append(problem(root, tx("The folder cannot be emptied safely.", "La carpeta no se puede vaciar de forma segura.")))
                continue
            }
            guard let busy = context.busyPaths(for: path) else {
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
            guard fstat(fd, &info) == 0, info.st_dev == device,
                  context.approvedEntries.map({ $0[path] == Identity(info) }) ?? true else {
                problems.append(problem(root, tx("The folder is on another volume.", "La carpeta está en otro volumen.")))
                continue
            }
            guard outsideCheckout(fd, home: context.home), treeWithoutCheckout(fd, isCancelled: context.isCancelled) else {
                problems.append(problem(root, protectedTree))
                continue
            }
            guard verifyRoot(root) else {
                problems.append(problem(root, tx("The folder changed or is in use.", "La carpeta cambió o está en uso.")))
                continue
            }
            if let reason = stopBeforeRemoval() { return problems + [reason] }
            let kept = keep.compactMap { absolutePath($0.hasPrefix("/") ? $0 : path + "/" + $0) }.map(pathKey)
            if kept.contains(where: { contains($0, rootKey) }) { continue }
            let walk = Removal(
                approved: context.approvedEntries, device: device, home: context.home,
                keep: kept.filter { contains(rootKey, $0) },
                busy: scopedBusy, isCancelled: context.isCancelled, record: record
            )
            if let issue = walk.empty(fd, path: path) { problems.append(issue) }
        }
        return problems
    }

    /// Removes explicitly named entries. If lsof could not read busy paths, nothing is removed.
    static func removeItems(_ paths: [String], context: CleanupContext) -> [String] {
        changeItems(paths, context: context) { parent, name, path, device in
            Removal(device: device, home: context.home, keep: [], busy: [], isCancelled: context.isCancelled)
                .remove(at: parent, name: name, path: path)
        }
    }

    /// The worktree caller checks the Git snapshot and inventory on both sides of this rename.
    /// Pin the parent descriptors too, so a substituted ancestor cannot redirect the move.
    static func trashLinkedCopy(_ path: String, identity: WorktreeDirectoryID, home: String) -> String? {
        guard allowedPath(path, home: home) == path else { return nil }
        let homeFD = openDirectory(home)
        guard homeFD >= 0 else { return nil }
        defer { close(homeFD) }
        guard mkdirat(homeFD, ".Trash", 0o700) == 0 || errno == EEXIST else { return nil }
        let trash = openat(homeFD, ".Trash", directoryFlags)
        guard trash >= 0 else { return nil }
        defer { close(trash) }
        var target = stat()
        guard fstat(trash, &target) == 0, target.st_uid == getuid(), target.st_dev == identity.device else { return nil }
        return withParent(of: path) { parent, name -> String? in
            for destination in [name, name + "-" + UUID().uuidString] {
                guard let current = entry(at: parent, name: name), WorktreeDirectoryID(current) == identity else { return nil }
                if renameatx_np(parent, name, trash, destination, UInt32(RENAME_EXCL)) == 0 {
                    return home + "/.Trash/" + destination
                }
                if errno != EEXIST { break }
            }
            return nil
        } ?? nil
    }

    /// Move only the pinned directory entry. Recheck its physical inventory in the Trash
    /// and put it back without replacing anything if it changed during the move.
    static func movePinnedFolder(_ dir: WorktreeRegenerableDir, approved: CleanupFS.Identity, ctx: CleanupContext,
                                 recoveryLocations: inout [String], afterTrashMove: ((String) -> Void)? = nil) -> String? {
        let unavailable = tx("Could not move the folder to the Trash.", "No se pudo mover la carpeta a la Papelera.")
        let components = dir.path.split(separator: "/").map(String.init)
        guard CacheSourceSupport.absolutePath(dir.path) == dir.path,
              let name = components.last, let inventory = dir.trashInventory else { return unavailable }
        let parent = WorktreeCleanupCore.openNoFollow("/", components.dropLast())
        guard parent >= 0 else { return unavailable }
        defer { close(parent) }
        let home = WorktreeCleanupCore.realPath(ctx.home).split(separator: "/").map(String.init)
        guard !home.isEmpty else { return unavailable }
        let homeFD = WorktreeCleanupCore.openNoFollow("/", home[...])
        guard homeFD >= 0 else { return unavailable }
        defer { close(homeFD) }
        guard mkdirat(homeFD, ".Trash", 0o700) == 0 || errno == EEXIST else { return unavailable }
        let trash = openat(homeFD, ".Trash", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard trash >= 0 else { return unavailable }
        defer { close(trash) }

        var target = stat(), current = stat()
        func stillApproved() -> Bool {
            WorktreeCleanupCore.trashInventory(dir.path, isCancelled: ctx.isCancelled) == inventory
                && fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0 && CleanupFS.Identity(current) == approved
                && WorktreeDirectoryID(current) == dir.identity && WorktreeDirectoryID.read(dir.path) == dir.identity
                && !ctx.isCancelled()
        }
        guard fstat(trash, &target) == 0, target.st_uid == getuid(), target.st_dev == approved.device,
              stillApproved() else { return unavailable }
        var destination = name
        if renameatx_np(parent, name, trash, destination, UInt32(RENAME_EXCL)) != 0 {
            guard errno == EEXIST, stillApproved() else { return unavailable }
            destination += "-" + UUID().uuidString
            guard renameatx_np(parent, name, trash, destination, UInt32(RENAME_EXCL)) == 0 else { return unavailable }
        }
        let trashed = WorktreeCleanupCore.realPath(ctx.home) + "/.Trash/" + destination
        let kept = tx("The folder changed and was kept at ", "La carpeta cambió y se conservó en ") + trashed
        guard fstatat(trash, destination, &current, AT_SYMLINK_NOFOLLOW) == 0 else { return kept }
        let moved = current
        afterTrashMove?(trashed)
        if WorktreeDirectoryID(moved) == dir.identity, WorktreeCleanupCore.trashInventory(trashed) == inventory {
            return nil
        }
        if fstatat(trash, destination, &current, AT_SYMLINK_NOFOLLOW) == 0, WorktreeCleanupCore.sameMovedEntry(current, moved),
           renameatx_np(trash, destination, parent, name, UInt32(RENAME_EXCL)) == 0 {
            return tx("The folder changed and was put back.", "La carpeta cambió y se devolvió a su lugar.")
        }
        recoveryLocations.append(trashed)
        return kept
    }

    /// Moves entries to the home Trash using an exclusive rename on the same volume.
    static func moveToTrash(_ paths: [String], context: CleanupContext) -> [String] {
        guard !paths.isEmpty else { return [] }
        guard !context.isCancelled() else { return [cancelled] }
        guard let home = absolutePath(context.home) else { return [homeUnavailable] }
        let homeFD = openDirectory(home)
        guard homeFD >= 0 else { return [homeUnavailable] }
        defer { close(homeFD) }

        guard mkdirat(homeFD, ".Trash", 0o700) == 0 || errno == EEXIST else { return [homeUnavailable] }
        let trashFD = openat(homeFD, ".Trash", directoryFlags)
        guard trashFD >= 0 else { return [homeUnavailable] }
        defer { close(trashFD) }
        var trash = stat()
        guard fstat(trashFD, &trash) == 0, trash.st_uid == getuid() else { return [homeUnavailable] }

        struct Member {
            let parent: Int32
            let name: String
            let path: String
            let identity: Identity
        }
        var members: [Member] = []
        defer { for member in members { close(member.parent) } }
        let issues = changeItems(paths, context: context) { parent, name, path, device in
            guard trash.st_dev == device, let info = entry(at: parent, name: name),
                  context.approvedEntries.map({ $0[path] == Identity(info) }) ?? true,
                  !members.contains(where: { pathKey($0.name) == pathKey(name) }) else {
                return problem(path, tx("Could not verify the group.", "No se pudo verificar el grupo."))
            }
            let saved = dup(parent)
            guard saved >= 0 else { return problem(path, tx("Could not open the folder.", "No se pudo abrir la carpeta.")) }
            members.append(Member(parent: saved, name: name, path: path, identity: Identity(info)))
            return nil
        }
        guard issues.isEmpty else { return issues }

        var destination = trashFD
        var group: String?
        if members.contains(where: { entry(at: trashFD, name: $0.name) != nil || errno != ENOENT }) {
            let name = "Cala-" + UUID().uuidString
            guard mkdirat(trashFD, name, 0o700) == 0 else { return [homeUnavailable] }
            destination = openat(trashFD, name, directoryFlags)
            guard destination >= 0 else { return [homeUnavailable] }
            group = name
        }
        defer {
            if let group {
                close(destination)
                _ = unlinkat(trashFD, group, AT_REMOVEDIR) // succeeds only after a complete rollback
            }
        }

        var moved: [Member] = []
        for member in members {
            guard !context.isCancelled(), outsideCheckout(member.parent, home: home),
                  entry(at: member.parent, name: member.name).map(Identity.init) == member.identity,
                  renameatx_np(member.parent, member.name, destination, member.name, UInt32(RENAME_EXCL)) == 0 else {
                var problems = [problem(member.path, tx("Could not move the group to the Trash.", "No se pudo mover el grupo a la Papelera."))]
                for previous in moved.reversed() {
                    guard entry(at: destination, name: previous.name).map(Identity.init) == previous.identity,
                          renameatx_np(destination, previous.name, previous.parent, previous.name, UInt32(RENAME_EXCL)) == 0 else {
                        problems.append(problem(previous.path, tx("The item remains in the Trash.", "El elemento permanece en la Papelera.")))
                        continue
                    }
                }
                return problems
            }
            moved.append(member)
        }
        return []
    }

    private static func changeItems(_ paths: [String], context: CleanupContext,
                                    action: (Int32, String, String, dev_t) -> String?) -> [String] {
        guard !paths.isEmpty else { return [] }
        guard !context.isCancelled() else { return [cancelled] }
        guard let device = homeDevice(context.home) else { return [homeUnavailable] }

        var problems: [String] = []
        for requested in paths {
            if context.isCancelled() { return problems + [cancelled] }
            guard let path = allowedPath(requested, home: context.home), context.sameVolumeAsHome(path) else {
                problems.append(problem(requested, tx("The item cannot be changed safely.", "El elemento no se puede modificar de forma segura.")))
                continue
            }
            guard let busy = context.busyPaths(for: path) else {
                problems.append(problem(path, busyUnavailable))
                continue
            }
            let busyPaths = busy.compactMap(absolutePath).map(pathKey)
            let key = pathKey(path)
            guard !busyPaths.contains(where: { contains(key, $0) }) else {
                problems.append(problem(path, tx("The item is in use.", "El elemento está en uso.")))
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
                guard let current = entry(at: parent, name: name), sameEntry(info, current),
                      !context.isCancelled() else { return problem(path, tx("The item changed or the operation was canceled.", "El elemento cambió o se canceló la operación.")) }
                guard outsideCheckout(parent, home: context.home) else { return problem(path, protectedTree) }
                return action(parent, name, path, device)
            } ?? problem(path, tx("The folder containing the item changed or is unavailable.", "La carpeta que contiene el elemento no está disponible o cambió."))
            if let issue { problems.append(issue) }
        }
        return problems
    }

    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    private static var busyUnavailable: String { tx("Could not check which files are in use.", "No se pudo comprobar qué archivos están en uso.") }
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

    private static func allowedPath(_ path: String, home: String) -> String? {
        guard let path = absolutePath(path), let home = absolutePath(home), home != "/" else { return nil }
        let key = pathKey(path), homeKey = pathKey(home)
        guard !contains(key, homeKey), !overlapsArchives(path, home: home) else { return nil }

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

        private func reclaimableBytes(at path: String, info: stat) -> Int64 {
            let identity = Identity(info)
            guard record != nil, info.st_nlink == 1, Identity.read(path) == identity else { return 0 }
            let bytes = DiskEstimate.reclaimable(roots: [path], excluding: [], isCancelled: isCancelled)
            return Identity.read(path) == identity ? bytes : 0
        }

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
                if firstProblem == nil { firstProblem = issue }
            }
            return firstProblem
        }

        func remove(at parent: Int32, name: String, path: String) -> String? {
            if isCancelled() { return cancelled }
            guard pathKey(name) != ".git", hasNoGitMarker(parent) else { return problem(path, protectedTree) }
            let key = pathKey(path)
            if keep.contains(key) || busy.contains(where: { contains(key, $0) }) { return nil }
            let keepDescendant = keep.contains { contains(key, $0) }

            guard let info = entry(at: parent, name: name) else {
                return errno == ENOENT ? nil : problem(path, tx("Could not verify the item.", "No se pudo verificar el elemento."))
            }
            guard info.st_dev == device, approved.map({ $0[path] == Identity(info) }) ?? true else { return problem(path, tx("The item changed.", "El elemento cambió.")) }
            if (info.st_mode & S_IFMT) != S_IFDIR {
                if keepDescendant { return nil }
                guard outsideCheckout(parent, home: home) else { return problem(path, protectedTree) }
                let bytes = reclaimableBytes(at: path, info: info)
                guard !isCancelled(), entry(at: parent, name: name).map(Identity.init) == Identity(info) else {
                    return problem(path, tx("The item changed.", "El elemento cambió."))
                }
                // unlinkat removes the directory entry itself, including a symbolic link.
                if unlinkat(parent, name, 0) == 0 {
                    record?(bytes)
                    return nil
                }
                return errno == ENOENT ? nil : problem(path, tx("Could not delete the item.", "No se pudo borrar el elemento."))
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
            guard let current = entry(at: parent, name: name), sameEntry(opened, current) else {
                return problem(path, tx("The folder changed.", "La carpeta cambió."))
            }
            guard outsideCheckout(fd, home: home) else { return problem(path, protectedTree) }
            guard unlinkat(parent, name, AT_REMOVEDIR) == 0 else {
                return problem(path, tx("Could not delete the folder.", "No se pudo borrar la carpeta."))
            }
            record?(Int64(current.st_blocks) * 512)
            return nil
        }
    }
}
