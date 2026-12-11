import Darwin
import Foundation

/// Validates cleanup paths and applies filesystem actions without following symlinks.
enum CleanupFS {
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
        guard !roots.isEmpty else { return [] }
        guard !context.isCancelled() else { return [cancelled] }
        guard let busy = context.busyPaths() else { return [busyUnavailable] }
        guard let device = homeDevice(context.home) else { return [homeUnavailable] }
        let busyPaths = busy.compactMap(absolutePath).map(pathKey)
        var problems: [String] = []
        for root in roots {
            if context.isCancelled() { return problems + [cancelled] }
            guard let path = allowedPath(root, home: context.home), context.sameVolumeAsHome(path) else {
                problems.append(problem(root, "La carpeta no se puede vaciar de forma segura."))
                continue
            }
            let rootKey = pathKey(path)
            guard !busyPaths.contains(rootKey) else {
                problems.append(problem(root, "La carpeta está en uso."))
                continue
            }
            let fd = openDirectory(path)
            guard fd >= 0 else {
                problems.append(problem(root, "La carpeta no está disponible o cambió."))
                continue
            }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_dev == device else {
                problems.append(problem(root, "La carpeta está en otro volumen."))
                continue
            }
            guard outsideCheckout(fd, home: context.home), treeWithoutCheckout(fd, isCancelled: context.isCancelled) else {
                problems.append(problem(root, protectedTree))
                continue
            }
            let kept = keep.compactMap { absolutePath($0.hasPrefix("/") ? $0 : path + "/" + $0) }.map(pathKey)
            if kept.contains(where: { contains($0, rootKey) }) { continue }
            let walk = Removal(
                device: device, home: context.home,
                keep: kept.filter { contains(rootKey, $0) },
                busy: busyPaths.filter { contains(rootKey, $0) },
                isCancelled: context.isCancelled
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

    /// Moves entries to the home Trash using an exclusive rename on the same volume.
    static func moveToTrash(_ paths: [String], context: CleanupContext) -> [String] {
        guard !paths.isEmpty else { return [] }
        guard !context.isCancelled() else { return [cancelled] }
        guard let home = absolutePath(context.home) else { return [homeUnavailable] }
        let homeFD = openDirectory(home)
        guard homeFD >= 0 else { return [homeUnavailable] }
        defer { close(homeFD) }

        var trashFD: Int32 = -1
        defer { if trashFD >= 0 { close(trashFD) } }

        return changeItems(paths, context: context) { parent, name, path, device in
            if trashFD < 0 {
                guard mkdirat(homeFD, ".Trash", 0o700) == 0 || errno == EEXIST else {
                    return problem(path, "No se pudo abrir la Papelera.")
                }
                trashFD = openat(homeFD, ".Trash", directoryFlags)
                var info = stat()
                guard trashFD >= 0, fstat(trashFD, &info) == 0, info.st_dev == device, info.st_uid == getuid() else {
                    if trashFD >= 0 { close(trashFD) }
                    trashFD = -1
                    return problem(path, "No se pudo verificar la Papelera.")
                }
            }
            if renameatx_np(parent, name, trashFD, name, UInt32(RENAME_EXCL)) == 0 { return nil }
            if errno == EEXIST, renameatx_np(parent, name, trashFD, UUID().uuidString, UInt32(RENAME_EXCL)) == 0 {
                return nil
            }
            return problem(path, "No se pudo mover a la Papelera.")
        }
    }

    private static func changeItems(_ paths: [String], context: CleanupContext,
                                    action: (Int32, String, String, dev_t) -> String?) -> [String] {
        guard !paths.isEmpty else { return [] }
        guard !context.isCancelled() else { return [cancelled] }
        guard let busy = context.busyPaths() else { return [busyUnavailable] }
        guard let device = homeDevice(context.home) else { return [homeUnavailable] }
        let busyPaths = busy.compactMap(absolutePath).map(pathKey)

        var problems: [String] = []
        for requested in paths {
            if context.isCancelled() { return problems + [cancelled] }
            guard let path = allowedPath(requested, home: context.home), context.sameVolumeAsHome(path) else {
                problems.append(problem(requested, "El elemento no se puede modificar de forma segura."))
                continue
            }
            let key = pathKey(path)
            guard !busyPaths.contains(where: { contains(key, $0) }) else {
                problems.append(problem(path, "El elemento está en uso."))
                continue
            }
            let issue = withParent(of: path) { parent, name -> String? in
                guard let info = entry(at: parent, name: name), (info.st_mode & S_IFMT) != S_IFLNK,
                      info.st_dev == device else {
                    return problem(path, "El elemento no está disponible o cambió.")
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
                      !context.isCancelled() else { return problem(path, "El elemento cambió o se canceló la operación.") }
                guard outsideCheckout(parent, home: context.home) else { return problem(path, protectedTree) }
                return action(parent, name, path, device)
            } ?? problem(path, "La carpeta que contiene el elemento no está disponible o cambió.")
            if let issue { problems.append(issue) }
        }
        return problems
    }

    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    private static let busyUnavailable = "No se pudo comprobar qué archivos están en uso."
    private static let protectedTree = "La carpeta contiene trabajo de Git o no se pudo comprobar su contenido."
    private static let homeUnavailable = "No se pudo verificar la carpeta de inicio."
    private static let cancelled = "Se canceló la operación."

    private static func problem(_ path: String, _ reason: String) -> String { "\(path): \(reason)" }

    private static func absolutePath(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
        let components = path.split(separator: "/")
        guard !components.contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        return "/" + components.joined(separator: "/")
    }

    private static func pathKey(_ path: String) -> String {
        // Protect common macOS paths even when the volume is case-insensitive.
        path.lowercased().precomposedStringWithCanonicalMapping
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
                      "/private/etc", "/private/var/db", homeKey + "/.trash"]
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
        while hasNoGitMarker(current) {
            var here = stat()
            guard fstat(current, &here) == 0 else { return false }
            if sameEntry(here, boundary) { return true }
            let parent = openat(current, "..", directoryFlags)
            guard parent >= 0 else { return false }
            close(current)
            current = parent
            var above = stat()
            guard fstat(parent, &above) == 0 else { return false }
            if sameEntry(here, above) { return true } // A cache outside home was checked up to /.
        }
        return false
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
        let device: dev_t
        let home: String
        let keep: [String]
        let busy: [String]
        let isCancelled: () -> Bool

        func empty(_ fd: Int32, path: String) -> String? {
            guard outsideCheckout(fd, home: home) else { return problem(path, protectedTree) }
            let listingFD = openat(fd, ".", directoryFlags)
            guard listingFD >= 0 else { return problem(path, "No se pudo leer la carpeta.") }
            guard let directory = fdopendir(listingFD) else {
                close(listingFD)
                return problem(path, "No se pudo leer la carpeta.")
            }
            defer { closedir(directory) }
            var names: [String] = []
            var firstProblem: String?
            while true {
                if isCancelled() { return cancelled }
                errno = 0
                guard let item = readdir(directory) else {
                    if errno != 0 { return problem(path, "No se pudo leer la carpeta completa.") }
                    break
                }
                let name = withUnsafeBytes(of: item.pointee.d_name) {
                    String(validatingUTF8: $0.baseAddress!.assumingMemoryBound(to: CChar.self))
                }
                guard let name else {
                    firstProblem = problem(path, "No se pudo leer un nombre de archivo.")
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
                return errno == ENOENT ? nil : problem(path, "No se pudo verificar el elemento.")
            }
            guard info.st_dev == device else { return problem(path, "El elemento está en otro volumen.") }
            if (info.st_mode & S_IFMT) != S_IFDIR {
                if keepDescendant { return nil }
                guard outsideCheckout(parent, home: home) else { return problem(path, protectedTree) }
                // unlinkat removes the directory entry itself, including a symbolic link.
                return unlinkat(parent, name, 0) == 0 || errno == ENOENT
                    ? nil : problem(path, "No se pudo borrar el elemento.")
            }

            let fd = openat(parent, name, directoryFlags)
            guard fd >= 0 else { return problem(path, "La carpeta no está disponible o cambió.") }
            defer { close(fd) }
            var opened = stat()
            guard fstat(fd, &opened) == 0, sameEntry(info, opened) else {
                return problem(path, "La carpeta cambió.")
            }
            if let issue = empty(fd, path: path) { return issue }
            if keepDescendant { return nil }
            if isCancelled() { return cancelled }
            guard let current = entry(at: parent, name: name), sameEntry(opened, current) else {
                return problem(path, "La carpeta cambió.")
            }
            guard outsideCheckout(fd, home: home) else { return problem(path, protectedTree) }
            return unlinkat(parent, name, AT_REMOVEDIR) == 0 ? nil : problem(path, "No se pudo borrar la carpeta.")
        }
    }
}
