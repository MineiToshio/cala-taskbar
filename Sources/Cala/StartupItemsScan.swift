import Foundation
import Darwin

struct DarwinFileProbe: StartupFileProbe, StartupBootVolumeAliases {
    func lstat(_ path: String) -> ProbeResult {
        var info = stat()
        guard Darwin.lstat(path, &info) == 0 else {
            let code = errno
            switch code {
            case ENOENT, ENOTDIR: return .missing
            case EACCES, EPERM: return .denied(code)
            default: return .error(code)
            }
        }
        switch info.st_mode & S_IFMT {
        case S_IFREG: return .file
        case S_IFDIR: return .directory
        case S_IFLNK: return .symlink
        default: return .error(EFTYPE)
        }
    }

    func readlink(_ path: String) -> String? {
        var buffer = [UInt8](repeating: 0, count: Int(PATH_MAX))
        let count = buffer.withUnsafeMutableBytes { bytes in
            Darwin.readlink(path, bytes.baseAddress!, bytes.count)
        }
        guard count > 0, count < buffer.count else { return nil }
        return String(bytes: buffer.prefix(count), encoding: .utf8)
    }

    func isBootVolumeAlias(_ path: String) -> Bool {
        // Only examine link entries in the local directory. A disk mount is never probed.
        guard let directory = opendir("/Volumes") else { return false }
        defer { closedir(directory) }
        let name = (path as NSString).lastPathComponent
        while let entry = readdir(directory) {
            guard entry.pointee.d_type == DT_LNK, startupDirentName(entry) == name else { continue }
            return readlink(path) == "/"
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

    private static let mountTableLock = NSLock()

    static func mountedVolumes() -> Set<String> {
        mountTableLock.lock()
        defer { mountTableLock.unlock() }
        var buffer: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&buffer, MNT_NOWAIT)
        guard count > 0, let buffer else { return [] }
        var paths: Set<String> = []
        for index in 0..<Int(count) {
            let path = withUnsafeBytes(of: &buffer[index].f_mntonname) {
                String(bytes: $0.prefix(while: { $0 != 0 }), encoding: .utf8)
            }
            if let path, path.hasPrefix("/Volumes/") { paths.insert(path) }
        }
        return paths
    }

    func scan(now: Date = Date(), isCancelled: () -> Bool = { false }) -> StartupScanResult {
        let volumes = mountedVolumes()
        var protectedHomes = [NSHomeDirectory()]
        for folder in folders where folder.domain == .userAgents {
            let parts = StartupRules.normalize(folder.path).split(separator: "/")
            if parts.suffix(2).map({ $0.lowercased() }) == ["library", "launchagents"] {
                protectedHomes.append("/" + parts.dropLast(2).joined(separator: "/"))
            }
        }

        var items: [StartupItem] = []
        var issues: [StartupFolderIssue] = []
        var signatures: [String: SignatureStatus] = [:]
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

            let (entries, code) = listPlists(in: path, isCancelled: isCancelled)
            if let code { issues.append(StartupFolderIssue(folder: folder, errno: code)) }
            for name in entries {
                if isCancelled() { break }
                let plistPath = (folder.path as NSString).appendingPathComponent(name)
                let definition = readPlist((path as NSString).appendingPathComponent(name),
                                           mountedVolumes: volumes, protectedHomes: protectedHomes)
                var item = StartupItem(plistPath: plistPath, domain: folder.domain, definition: definition,
                                       target: .undetermined, signature: .notChecked, associatedApp: .none)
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
                        let displayPath = program.hasPrefix("/") ? program : result.resolved ?? program
                        item.interpreter = StartupRules.interpreter(program: displayPath, arguments: job.arguments)
                    }
                    if item.interpreter == nil, let program = result.resolved, program != declaredPath {
                        item.interpreter = StartupRules.interpreter(program: program, arguments: job.arguments)
                    }
                    if let script = item.interpreter?.script {
                        item.scriptTarget = StartupRules.resolve(script, mountedVolumes: volumes, fs: fs,
                                                                 protectedHomes: protectedHomes).state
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

    private func listPlists(in path: String, isCancelled: () -> Bool) -> (names: [String], errno: Int32?) {
        guard let directory = opendir(path) else {
            let code = errno
            return ([], code == ENOENT ? nil : code)
        }
        defer { closedir(directory) }
        var names: [String] = []
        while !isCancelled() {
            errno = 0
            guard let entry = readdir(directory) else {
                let code = errno
                return (names, code == 0 ? nil : code)
            }
            guard entry.pointee.d_type != DT_DIR, let name = startupDirentName(entry),
                  !name.hasPrefix("."), name.lowercased().hasSuffix(".plist") else { continue }
            names.append(name)
        }
        return (names, nil)
    }

    private func readPlist(_ path: String, mountedVolumes: Set<String>, protectedHomes: [String]) -> StartupDefinition {
        let target = StartupRules.resolve(path, mountedVolumes: mountedVolumes, fs: fs, protectedHomes: protectedHomes)
        guard let resolved = target.resolved else {
            switch target.state {
            case .notChecked, .volumeUnavailable: return .unreadable(.protectedLocation)
            case .noAccess: return .unreadable(.noPermission)
            case .notFound: return .unreadable(.readError(ENOENT))
            case .failed(let code): return unreadable(code)
            default: return .unreadable(.readError(ELOOP))
            }
        }

        let descriptor = open(resolved, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return unreadable(errno) }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return unreadable(errno) }
        guard info.st_mode & S_IFMT == S_IFREG else { return .unreadable(.notRegularFile) }
        guard info.st_size <= maxPlistBytes else { return .unreadable(.tooLarge) }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress!, $0.count) }
            if count < 0 {
                let code = errno
                if code == EINTR { continue }
                return unreadable(code)
            }
            if count == 0 { return StartupRules.parse(data) }
            guard count <= maxPlistBytes - data.count else { return .unreadable(.tooLarge) }
            data.append(contentsOf: buffer.prefix(count))
        }
    }

    private func unreadable(_ code: Int32) -> StartupDefinition {
        switch code {
        case EACCES, EPERM: return .unreadable(.noPermission)
        case EFTYPE, EISDIR: return .unreadable(.notRegularFile)
        default: return .unreadable(.readError(code))
        }
    }
}
