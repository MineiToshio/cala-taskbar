import Foundation
import Darwin

enum StartupDisk {
    static func withParent<T>(of path: String, unavailable: (Int32) -> T, _ body: (Int32, String) -> T) -> T {
        var components = StartupRules.pathComponents(path)
        guard let name = components.popLast() else { return unavailable(EINVAL) }
        let descriptor = open("/" + components.joined(separator: "/"), O_SEARCH | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard descriptor >= 0 else { return unavailable(errno) }
        defer { close(descriptor) }
        return body(descriptor, name)
    }

    static func openDirectory(_ path: String) -> Int32 {
        open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
    }

    static func openPlist(_ directory: Int32, _ name: String) -> Int32 {
        openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    }

    static func executableID(_ path: String) -> StartupExecutableID? {
        executableStamp(path)?.id
    }

    static func executableStamp(_ path: String) -> StartupExecutableStamp? {
        withParent(of: path, unavailable: { _ in nil }) { directory, name in
            var info = stat()
            guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == S_IFREG else { return nil }
            return StartupExecutableStamp(id: StartupExecutableID(device: info.st_dev, inode: info.st_ino),
                                          seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
        }
    }

    static func executableKind(_ path: String) -> StartupExecutableKind {
        withParent(of: path, unavailable: { _ in .unreadable }) { directory, name in
            let descriptor = openPlist(directory, name)
            guard descriptor >= 0 else { return .unreadable }
            defer { close(descriptor) }
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return .unreadable }
            var prefix: [UInt8] = [0, 0]
            let count = read(descriptor, &prefix, prefix.count)
            guard count >= 0 else { return .unreadable }
            return count == 2 && prefix == [35, 33] ? .script : .binary // #!
        }
    }

    static func readRegular(_ descriptor: Int32, limit: Int) -> Result<Data, UnreadableReason> {
        guard descriptor >= 0 else { return .failure(unreadable(errno)) }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return .failure(unreadable(errno)) }
        guard info.st_mode & S_IFMT == S_IFREG else { return .failure(.notRegularFile) }
        guard info.st_size <= limit else { return .failure(.tooLarge) }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: min(limit + 1, 16 * 1024))
        while true {
            let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress!, $0.count) }
            if count < 0 {
                let code = errno
                if code == EINTR { continue }
                return .failure(unreadable(code))
            }
            if count == 0 { return .success(data) }
            guard count <= limit - data.count else { return .failure(.tooLarge) }
            data.append(contentsOf: buffer.prefix(count))
        }
    }

    static func unreadable(_ code: Int32) -> UnreadableReason {
        switch code {
        case EACCES, EPERM: return .noPermission
        case EFTYPE, EISDIR: return .notRegularFile
        case ELOOP: return .protectedLocation
        default: return .readError(code)
        }
    }

    static func finderURL(for path: String, mountedVolumes: Set<String> = StartupScanner.mountedVolumes()) -> URL? {
        let target = StartupRules.resolve(path, mountedVolumes: mountedVolumes,
                                          fs: DarwinFileProbe(), protectedHomes: [NSHomeDirectory()])
        guard target.state == .present, target.resolved?.utf8.elementsEqual(path.utf8) == true else { return nil }
        return withParent(of: path, unavailable: { _ in nil }) { parent, name in
            var info = stat()
            guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == S_IFREG else { return nil }
            return URL(fileURLWithPath: path, isDirectory: false)
        }
    }
}

struct DarwinFileProbe: StartupFileProbe, StartupBootVolumeAliases {
    func lstat(_ path: String) -> ProbeResult {
        StartupDisk.withParent(of: path, unavailable: failure) { parent, name in
            var info = stat()
            guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return failure(errno) }
            switch info.st_mode & S_IFMT {
            case S_IFREG: return .file
            case S_IFDIR: return .directory
            case S_IFLNK: return .symlink
            default: return .error(EFTYPE)
            }
        }
    }

    private func failure(_ code: Int32) -> ProbeResult {
        switch code {
        case ENOENT, ENOTDIR: return .missing
        case EACCES, EPERM: return .denied(code)
        default: return .error(code)
        }
    }

    func readlink(_ path: String) -> String? {
        StartupDisk.withParent(of: path, unavailable: { _ in nil }, readlink)
    }

    private func readlink(in directory: Int32, name: String) -> String? {
        var buffer = [UInt8](repeating: 0, count: Int(PATH_MAX))
        let count = buffer.withUnsafeMutableBytes { bytes in
            readlinkat(directory, name, bytes.baseAddress!, bytes.count)
        }
        guard count > 0, count < buffer.count else { return nil }
        return String(bytes: buffer.prefix(count), encoding: .utf8)
    }

    func isBootVolumeAlias(_ path: String) -> Bool {
        // Directory entries are read from the local directory, with no lookup of mount targets.
        let descriptor = StartupDisk.openDirectory("/Volumes")
        guard descriptor >= 0 else { return false }
        guard let directory = fdopendir(descriptor) else { close(descriptor); return false }
        defer { closedir(directory) }
        let name = StartupRules.pathComponents(path).last
        while let entry = readdir(directory) {
            guard entry.pointee.d_type == DT_LNK, startupDirentName(entry) == name, let name else { continue }
            return readlink(in: dirfd(directory), name: name) == "/"
        }
        return false
    }
}

private func startupDirentName(_ entry: UnsafeMutablePointer<dirent>) -> String? {
    withUnsafeBytes(of: &entry.pointee.d_name) {
        String(bytes: $0.prefix(Int(entry.pointee.d_namlen)), encoding: .utf8)
    }
}

struct StartupScanner {
    let folders: [StartupFolder]
    var mountedVolumes: () -> Set<String> = StartupScanner.mountedVolumes
    var signature: (String) -> SignatureStatus
    var fs: StartupFileProbe = DarwinFileProbe()
    var maxPlistBytes = 1 << 20

    var openPlist: (Int32, String) -> Int32 = StartupDisk.openPlist

    /// Mounts excluded from traversal. A missing table excludes the entire filesystem.
    static func mountedVolumes() -> Set<String> {
        var buffer: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&buffer, MNT_NOWAIT)
        defer { free(buffer) }
        guard count > 0, let buffer else { return ["/"] }
        var paths: Set<String> = []
        for record in UnsafeBufferPointer(start: buffer, count: Int(count)) {
            let path = withUnsafeBytes(of: record.f_mntonname) {
                String(bytes: $0.prefix(while: { $0 != 0 }), encoding: .utf8)
            }
            guard let path else { return ["/"] }
            let flags = record.f_flags
            let local = flags & UInt32(MNT_LOCAL) != 0
            let removableOrAutomatic = flags & UInt32(MNT_REMOVABLE | MNT_AUTOMOUNTED) != 0
            // Allow only the local startup volumes. Other mount points include local disk
            // images and custom external mounts that can also report MNT_LOCAL.
            if !local || removableOrAutomatic || (path != "/" && path != "/System/Volumes/Data") {
                paths.insert(path)
            }
        }
        return paths
    }

    func scan(now: Date = Date(), isCancelled: () -> Bool = { false }) -> StartupScanResult {
        let volumes = mountedVolumes()
        var protectedHomes = [NSHomeDirectory()]
        for folder in folders where folder.domain == .userAgents {
            let parts = StartupRules.pathComponents(StartupRules.normalize(folder.path))
            if parts.suffix(2).map({ $0.lowercased() }) == ["library", "launchagents"] {
                protectedHomes.append("/" + parts.dropLast(2).joined(separator: "/"))
            }
        }

        var items: [StartupItem] = []
        var issues: [StartupFolderIssue] = []
        var signatures: [String: SignatureStatus] = [:]
        var executables: [String: (StartupExecutableKind, StartupExecutableID?)] = [:]
        for folder in folders {
            if isCancelled() { break }
            let result = StartupRules.resolve(folder.path, mountedVolumes: volumes, fs: fs, protectedHomes: protectedHomes)
            guard let path = result.resolved else {
                if let code = folderError(result.state) { issues.append(StartupFolderIssue(folder: folder, errno: code)) }
                continue
            }
            if folder.domain == .userAgents, path.lowercased().hasSuffix("/library/launchagents") {
                let home = String(path.dropLast("/library/launchagents".count))
                if !protectedHomes.contains(home) { protectedHomes.append(home) }
            }

            let descriptor = StartupDisk.openDirectory(path)
            guard descriptor >= 0 else {
                if errno != ENOENT { issues.append(StartupFolderIssue(folder: folder, errno: errno)) }
                continue
            }
            guard let directory = fdopendir(descriptor) else {
                let code = errno
                close(descriptor)
                issues.append(StartupFolderIssue(folder: folder, errno: code))
                continue
            }
            defer { closedir(directory) }
            let (entries, code) = listPlists(in: directory, isCancelled: isCancelled)
            if let code { issues.append(StartupFolderIssue(folder: folder, errno: code)) }
            for entry in entries {
                if isCancelled() { break }
                let plistPath = folder.path + "/" + entry.name
                let definition = readPlist(path + "/" + entry.name, directory: dirfd(directory), name: entry.name,
                                           mountedVolumes: volumes, protectedHomes: protectedHomes)
                var item = StartupItem(plistPath: plistPath, domain: folder.domain, definition: definition,
                                       target: .undetermined, signature: .notChecked, associatedApp: .none)
                if path.utf8.elementsEqual(folder.path.utf8), entry.type == DT_REG, definition != .unreadable(.protectedLocation) {
                    item.canReveal = true
                }
                if case .job(let job) = definition {
                    let result = StartupRules.resolveProgram(job.program, mountedVolumes: volumes, fs: fs,
                                                             protectedHomes: protectedHomes)
                    item.target = result.state
                    item.resolvedProgram = result.resolved
                    let declaredPath: String?
                    switch job.program {
                    case .absolute(let path), .searchPath(let path): declaredPath = path
                    case .bundleRelative, .unusable: declaredPath = nil
                    }
                    item.associatedApp = StartupRules.associatedApp(programPath: result.resolved ?? declaredPath,
                                                                    bundleIDs: job.associatedBundleIDs)
                    if let program = declaredPath {
                        let displayPath = StartupRules.isAbsolute(program) ? program : result.resolved ?? program
                        item.interpreter = StartupRules.interpreter(program: displayPath, arguments: job.arguments)
                    }
                    if item.interpreter == nil, let program = result.resolved, program != declaredPath {
                        item.interpreter = StartupRules.interpreter(program: program, arguments: job.arguments)
                    }
                    if let script = item.interpreter?.script {
                        item.scriptTarget = StartupRules.isAbsolute(script)
                            ? StartupRules.resolve(script, mountedVolumes: volumes, fs: fs, protectedHomes: protectedHomes).state
                            : .undetermined
                    }
                    if item.interpreter == nil, let program = result.resolved, !isCancelled() {
                        let metadata = executables[program] ?? (StartupDisk.executableKind(program), StartupDisk.executableID(program))
                        executables[program] = metadata
                        (item.executableKind, item.executableID) = metadata
                    }
                    if StartupRules.shouldCheckSignature(item), let program = result.resolved, !isCancelled() {
                        let status = signatures[program] ?? signature(program)
                        signatures[program] = status
                        item.signature = status
                    }
                }
                items.append(item)
            }
        }
        return StartupScanResult(date: now, items: items.sorted { $0.plistPath < $1.plistPath },
                                 unavailableFolders: issues)
    }

    private func folderError(_ state: TargetState) -> Int32? {
        switch state {
        case .notFound: return nil
        case .noAccess, .notChecked: return EACCES
        case .volumeUnavailable: return ENODEV
        case .failed(let code): return code
        default: return EIO
        }
    }

    private func listPlists(in directory: UnsafeMutablePointer<DIR>, isCancelled: () -> Bool)
        -> (entries: [(name: String, type: UInt8)], errno: Int32?) {
        var names: [(String, UInt8)] = []
        while !isCancelled() {
            errno = 0
            guard let entry = readdir(directory) else {
                let code = errno
                return (names, code == 0 ? nil : code)
            }
            guard entry.pointee.d_type != DT_DIR, let name = startupDirentName(entry),
                  !name.hasPrefix("."), name.lowercased().hasSuffix(".plist") else { continue }
            names.append((name, entry.pointee.d_type))
        }
        return (names, nil)
    }

    private func readPlist(_ path: String, directory: Int32, name: String,
                           mountedVolumes: Set<String>, protectedHomes: [String]) -> StartupDefinition {
        let target = StartupRules.resolve(path, mountedVolumes: mountedVolumes, fs: fs, protectedHomes: protectedHomes)
        guard let resolved = target.resolved else {
            switch target.state {
            case .notChecked, .volumeUnavailable: return .unreadable(.protectedLocation)
            case .noAccess: return .unreadable(.noPermission)
            case .notFound: return .unreadable(.readError(ENOENT))
            case .failed(let code): return .unreadable(StartupDisk.unreadable(code))
            default: return .unreadable(.readError(ELOOP))
            }
        }

        let data: Result<Data, UnreadableReason>
        if resolved.utf8.elementsEqual(path.utf8) {
            data = StartupDisk.readRegular(openPlist(directory, name), limit: maxPlistBytes)
        } else {
            data = StartupDisk.withParent(of: resolved, unavailable: { .failure(StartupDisk.unreadable($0)) }) { parent, filename in
                StartupDisk.readRegular(openPlist(parent, filename), limit: maxPlistBytes)
            }
        }
        switch data {
        case .success(let bytes): return StartupRules.parse(bytes)
        case .failure(let reason): return .unreadable(reason)
        }
    }
}

struct StartupSummaryFile {
    let directory: String
    var mountedVolumes: () -> Set<String> = StartupScanner.mountedVolumes

    private static let name = "startup-last-scan.json"
    private static let limit = 4096

    func load() -> StartupScanSummary? {
        let parent = openSupportDirectory()
        guard parent >= 0 else { return nil }
        defer { close(parent) }
        let descriptor = StartupDisk.openPlist(parent, Self.name)
        guard case .success(let data) = StartupDisk.readRegular(descriptor, limit: Self.limit) else { return nil }
        return StartupRules.decodeSummary(data)
    }

    @discardableResult
    func save(_ summary: StartupScanSummary) -> Bool {
        let parent = openSupportDirectory()
        guard parent >= 0 else { return false }
        defer { close(parent) }
        let temporary = "." + Self.name + "." + UUID().uuidString
        let descriptor = openat(parent, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return false }
        var committed = false
        defer {
            close(descriptor)
            if !committed { unlinkat(parent, temporary, 0) }
        }
        let data = StartupRules.encodeSummary(summary)
        let wroteAll = data.withUnsafeBytes { bytes -> Bool in
            guard let address = bytes.baseAddress else { return false }
            var offset = 0
            while offset < bytes.count {
                let count = write(descriptor, address.advanced(by: offset), bytes.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
        guard wroteAll, renameat(parent, temporary, parent, Self.name) == 0 else { return false }
        committed = true
        return true
    }

    private func openSupportDirectory() -> Int32 {
        let target = StartupRules.resolve(directory, mountedVolumes: mountedVolumes(),
                                          fs: DarwinFileProbe(), protectedHomes: [NSHomeDirectory()])
        guard target.state == .present, target.resolved?.utf8.elementsEqual(directory.utf8) == true else { return -1 }
        return StartupDisk.openDirectory(directory)
    }
}
