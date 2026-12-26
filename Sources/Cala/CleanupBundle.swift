import CryptoKit
import Foundation

/// A private incremental Git bundle. Only branches, remotes and tags in
/// the source repository can supply prerequisite history.
struct CleanupBundle: Equatable {
    struct Record: Codable, Equatable {
        let repo: String
        let refs: [String: String]
        let date: Date
        let digest: Data
    }

    let directory: URL
    let key: String
    let record: Record
    private let bundleID: CleanupFS.Identity
    private let catalogID: CleanupFS.Identity
    static let lifetime: TimeInterval = 30 * 24 * 60 * 60

    // Window callers pass the same Application Support location as the recovery log.
    // Standalone tests supply their sandbox's support directory.
    static var applicationSupport: (String) -> URL = { _ in
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Cala")
    }

    static let folder = "Worktree Backups"
    private static let dirFlags = O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC | O_RDONLY
    private static var unavailable: WorktreeCleanupError {
        .init(message: tx("Cala could not save and verify a private backup. The worktree was kept.",
                          "Cala no pudo guardar y verificar una copia privada. Se conservó el worktree."))
    }

    private static func openDirectory(_ url: URL) -> Int32 {
        let fd = open(url.path, dirFlags)
        guard fd >= 0 else { return -1 }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == geteuid(), st.st_mode & 0o777 == 0o700,
              CleanupFS.stillAtPath(fd, url.path) else { close(fd); return -1 }
        return fd
    }

    private static func privateFile(_ dir: Int32, _ name: String, create: Bool = false) -> Int32 {
        let fd = openat(dir, name, O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | (create ? O_RDWR | O_CREAT | O_EXCL : O_RDONLY), 0o600)
        guard fd >= 0 else { return -1 }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == geteuid(), st.st_nlink == 1,
              st.st_mode & S_IFMT == S_IFREG, st.st_mode & 0o077 == 0 else { close(fd); return -1 }
        return fd
    }

    private static func checksum(_ fd: Int32) -> Data? {
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_size > 0 else { return nil }
        return CleanupFS.digest(fd, size: st.st_size, isCancelled: { false })
    }

    private static func read(_ dir: Int32, key: String) -> Record? {
        guard UUID(uuidString: key)?.uuidString == key else { return nil }
        let fd = privateFile(dir, key + ".json")
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_size <= 64 * 1024 * 1024,
              let data = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd(),
              let record = try? JSONDecoder().decode(Record.self, from: data),
              record.repo.hasPrefix("/"), !record.repo.utf8.contains(0),
              record.refs.keys.contains(where: { $0.hasPrefix("refs/cala-backups/work/") }),
              record.refs.allSatisfy({ name, sha in
                  name.hasPrefix("refs/cala-backups/") && !name.utf8.contains(0) && !name.contains(where: \.isWhitespace)
                    && [40, 64].contains(sha.count) && sha.allSatisfy(\.isHexDigit)
              }) else { return nil }
        return record
    }

    private static func pinned(dir: Int32, directory: URL, key: String) -> Self? {
        let data = privateFile(dir, key + ".bundle")
        guard data >= 0 else { return nil }
        defer { close(data) }
        let catalog = privateFile(dir, key + ".json")
        guard catalog >= 0 else { return nil }
        defer { close(catalog) }
        var a = stat(), b = stat()
        guard fstat(data, &a) == 0, fstat(catalog, &b) == 0,
              let record = read(dir, key: key),
              CleanupFS.stillAtPath(data, directory.path + "/" + key + ".bundle"),
              CleanupFS.stillAtPath(catalog, directory.path + "/" + key + ".json") else { return nil }
        return Self(directory: directory, key: key, record: record,
                    bundleID: CleanupFS.Identity(a), catalogID: CleanupFS.Identity(b))
    }

    static func list(support: URL) -> [Self] {
        let url = support.appendingPathComponent(folder, isDirectory: true)
        let fd = openDirectory(url)
        guard fd >= 0 else { return [] }
        guard let stream = fdopendir(fd) else { close(fd); return [] }
        defer { closedir(stream) }
        var result = [Self]()
        while let item = readdir(stream) {
            guard let name = withUnsafeBytes(of: item.pointee.d_name, {
                String(validatingUTF8: $0.baseAddress!.assumingMemoryBound(to: CChar.self))
            }), name.hasSuffix(".json") else { continue }
            let key = String(name.dropLast(5))
            guard UUID(uuidString: key)?.uuidString == key,
                  let bundle = pinned(dir: fd, directory: url, key: key) else { continue }
            result.append(bundle)
        }
        return result.sorted { $0.record.date > $1.record.date }
    }

    /// Never prune by pathname or age alone. Pin both members before moving
    /// either one, and compare their bytes inside a private isolation folder.
    @discardableResult
    func discard() -> Bool {
        let dir = Self.openDirectory(directory)
        guard dir >= 0 else { return false }
        defer { close(dir) }
        let file = key + ".bundle", json = key + ".json"
        var data = stat(), metadata = stat()
        guard Self.pinned(dir: dir, directory: directory, key: key) == self,
              fstatat(dir, file, &data, AT_SYMLINK_NOFOLLOW) == 0, bundleID.matches(data),
              fstatat(dir, json, &metadata, AT_SYMLINK_NOFOLLOW) == 0, catalogID.matches(metadata),
              let digest = CleanupFS.content(dir, json, metadata, { false }),
              CleanupFS.content(dir, file, data, { false }) == record.digest else { return false }
        func remove(_ name: String, _ info: stat, _ expected: Data) -> Bool {
            CleanupFS.isolatedUnlink(parent: dir, name: name, path: directory.path + "/" + name,
                                     expected: info, isCancelled: { false }, digest: expected) == nil
        }
        guard remove(file, data, record.digest), remove(json, metadata, digest) else { return false }
        let marker = key + ".keep"
        let fd = Self.privateFile(dir, marker)
        if fd >= 0 {
            defer { close(fd) }
            var pinned = stat(), current = stat()
            guard fstat(fd, &pinned) == 0, pinned.st_size == 0,
                  fstatat(dir, marker, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  CleanupFS.Identity(pinned).matches(current), unlinkat(dir, marker, 0) == 0 else { return false }
        }
        return fsync(dir) == 0
    }

    // Keep the catalog immutable. A durable companion marker overrides age,
    // including if a later repair makes the repository pass verification.
    func preventExpiry() -> Bool {
        let dir = Self.openDirectory(directory)
        guard dir >= 0 else { return false }
        defer { close(dir) }
        let fd = Self.privateFile(dir, key + ".keep", create: true)
        guard fd >= 0 else { return errno == EEXIST }
        defer { close(fd) }
        return fsync(fd) == 0 && fsync(dir) == 0
    }

    var mayExpire: Bool {
        let dir = Self.openDirectory(directory)
        guard dir >= 0 else { return false }
        defer { close(dir) }
        var info = stat()
        return fstatat(dir, key + ".keep", &info, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT
    }

    @discardableResult
    static func prune(support: URL, now: Date = Date()) -> Set<String> {
        var removed = Set<String>()
        for bundle in list(support: support) where now.timeIntervalSince(bundle.record.date) >= lifetime {
            guard bundle.mayExpire,
                  (try? WorktreeCleanupCore.verifyPublished(bundle.record.refs, config: nil, repo: bundle.record.repo)) != nil,
                  bundle.mayExpire else { continue }
            if bundle.discard() { removed.insert(bundle.key) }
        }
        return removed
    }

    private static func check(_ fd: Int32, _ record: Record, environment: [String: String] = [:],
                              unpack: [String: String]) throws {
        // Git reads the pinned descriptor. Verify against the source repository
        // before testing the pack in a private object directory.
        func git(_ action: String) throws -> Data {
            guard lseek(fd, 0, SEEK_SET) == 0 else { throw unavailable }
            let result = WorktreeGit.runData(["bundle", action, "/dev/fd/3"],
                                             cwd: record.repo, timeout: 600, extraEnv: action == "unbundle" ? unpack : environment, files: [fd])
            guard result.status == 0 else { throw unavailable }
            return result.out
        }
        _ = try git("verify")
        let lines = try git("list-heads").split(separator: 10).map { Data($0) }
        let expected = Set(record.refs.map { Data("\($0.value) \($0.key)".utf8) })
        guard lines.count == expected.count, Set(lines) == expected else { throw unavailable }
        _ = try git("unbundle")
    }

    /// Disk space of the copy and its record.
    var allocatedBytes: Int64 {
        [".bundle", ".json"].reduce(0) { $0 + WorktreeCleanupCore.allocatedBlocks(directory.path + "/" + key + $1) }
    }

    static func save(repo: String, refs: [String: String], support: URL, excluding roots: [String],
                     verificationEnvironment: [String: String], verifying: (() -> Void)? = nil) throws -> Self {
        let url = support.appendingPathComponent(folder, isDirectory: true)
        let path = url.path
        guard !roots.contains(where: {
            let root = WorktreeCleanupCore.realPath($0).lowercased(), candidate = path.lowercased()
            return root == candidate || candidate.hasPrefix(root + "/") || root.hasPrefix(candidate + "/")
        }) else { throw unavailable }
        let parent = open(support.path, dirFlags)
        guard parent >= 0 else { throw unavailable }
        defer { close(parent) }
        var st = stat()
        guard fstat(parent, &st) == 0, st.st_uid == geteuid(), CleanupFS.stillAtPath(parent, support.path),
              mkdirat(parent, folder, 0o700) == 0 || errno == EEXIST else { throw unavailable }
        let dir = openDirectory(url)
        guard dir >= 0 else { throw unavailable }
        defer { close(dir) }
        var named = stat(), opened = stat()
        guard fstatat(parent, folder, &named, AT_SYMLINK_NOFOLLOW) == 0, fstat(dir, &opened) == 0,
              WorktreeDirectoryID(named) == WorktreeDirectoryID(opened) else { throw unavailable }
        let key = UUID().uuidString
        var published = false
        func finish(_ fd: Int32, _ name: String) {
            defer { close(fd) }
            var info = stat()
            if !published, fstat(fd, &info) == 0, info.st_nlink == 1,
               CleanupFS.stillAtPath(fd, path + "/" + name) {
                _ = CleanupFS.isolatedUnlink(parent: dir, name: name, path: path + "/" + name,
                                             expected: info, isCancelled: { false })
            }
        }
        let fd = privateFile(dir, key + ".bundle", create: true)
        guard fd >= 0 else { throw unavailable }
        defer { finish(fd, key + ".bundle") }
        // Positive revisions arrive on stdin. --not applies only to the
        // three command-line namespaces, never to other Cala snapshots.
        let input = Data((refs.keys.sorted().joined(separator: "\n") + "\n").utf8)
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let result = WorktreeGit.readData(["bundle", "create", "-", "--stdin", "--not", "--branches", "--remotes", "--tags"], cwd: repo,
                                          timeout: 600, input: input, consume: { bytes in
            do { try output.write(contentsOf: Data(bytes)); return true } catch { return false }
        })
        guard result.status == 0, fsync(fd) == 0, let digest = checksum(fd) else { throw unavailable }
        let record = Record(repo: repo, refs: refs, date: Date(), digest: digest)
        verifying?()
        try check(fd, record, unpack: verificationEnvironment)
        let metadata = privateFile(dir, key + ".json", create: true)
        guard metadata >= 0 else { throw unavailable }
        defer { finish(metadata, key + ".json") }
        try FileHandle(fileDescriptor: metadata, closeOnDealloc: false).write(contentsOf: JSONEncoder().encode(record))
        guard fsync(metadata) == 0, fsync(dir) == 0, fsync(parent) == 0,
              read(dir, key: key) == record, CleanupFS.stillAtPath(dir, path),
              CleanupFS.stillAtPath(fd, path + "/" + key + ".bundle"),
              CleanupFS.stillAtPath(metadata, path + "/" + key + ".json") else { throw unavailable }
        guard let result = pinned(dir: dir, directory: url, key: key), result.record == record else { throw unavailable }
        published = true
        return result
    }

    // A dangling Cala blob ref can make bundle verify reject even an intact
    // base. Supply Git with just the current protected refs and the actual
    // repository object directory. No refs in the repository are hidden or
    // modified for other callers.
    private func importPack(_ fd: Int32, dir: Int32, objects: String) throws {
        let refs = WorktreeGit.readData(["for-each-ref", "--format=%(objectname) %(refname)",
                                         "refs/heads", "refs/remotes", "refs/tags"], cwd: record.repo)
        var info = stat()
        let view = CleanupFS.Isolation(dir, directory.path)
        guard refs.status == 0, refs.err.isEmpty, fstat(dir, &info) == 0, view.prepare(device: info.st_dev),
              mkdirat(view.fd, "refs", 0o700) == 0 else { throw Self.unavailable }
        let base = directory.path + "/" + view.holder
        var files: [(String, stat)] = []
        defer {
            for (name, original) in files.reversed() where view.inPlace() {
                _ = CleanupFS.isolatedUnlink(parent: view.fd, name: name, path: base + "/" + name,
                                             expected: original, isCancelled: { false })
            }
        }
        guard fstatat(view.fd, "refs", &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw Self.unavailable }
        files.append(("refs", info))
        func write(_ name: String, _ data: Data) throws {
            let file = Self.privateFile(view.fd, name, create: true)
            guard file >= 0 else { throw Self.unavailable }
            defer { close(file) }
            try FileHandle(fileDescriptor: file, closeOnDealloc: false).write(contentsOf: data)
            var st = stat()
            guard fstat(file, &st) == 0 else { throw Self.unavailable }
            files.append((name, st))
        }
        try write("HEAD", Data("ref: refs/heads/main\n".utf8))
        try write("packed-refs", refs.out)
        if record.refs.values.first?.count == 64 {
            try write("config", Data("[core]\nrepositoryformatversion = 1\n[extensions]\nobjectformat = sha256\n".utf8))
        }
        let env = ["GIT_DIR": base, "GIT_OBJECT_DIRECTORY": objects]
        guard view.inPlace() else { throw Self.unavailable }
        try Self.check(fd, record, environment: env, unpack: env)
        try WorktreeCleanupCore.verifyObjects(record.refs, repo: record.repo)
    }

    func restore() throws {
        let repo = record.repo
        guard case let .success(ctx) = RepoContext.load(repo), ctx.mainPath == repo else { throw Self.unavailable }
        try WorktreeCleanupCore.verifyStorage(ctx, excluding: [])
        let dir = Self.openDirectory(directory)
        guard dir >= 0 else { throw Self.unavailable }
        defer { close(dir) }
        guard Self.read(dir, key: key) == record else { throw Self.unavailable }
        let fd = Self.privateFile(dir, key + ".bundle")
        guard fd >= 0 else { throw Self.unavailable }
        defer { close(fd) }
        guard Self.checksum(fd) == record.digest else { throw Self.unavailable }
        try importPack(fd, dir: dir, objects: ctx.commonDir + "/objects")
        // Never replace a ref that now points at different work.
        var commands = ""
        for (name, oid) in record.refs {
            let ref = WorktreeGit.readText(["show-ref", "--verify", "--hash", name], cwd: repo)
            if ref.status == 0 {
                guard ref.out == oid + "\n" else { throw Self.unavailable }
                commands += "verify " + name + "\0" + oid + "\0"
            } else { commands += "create " + name + "\0" + oid + "\0" }
        }
        let result = WorktreeGit.runData(["update-ref", "--no-deref", "--stdin", "-z"],
                                          cwd: repo, input: Data(commands.utf8))
        guard result.status == 0 else { throw Self.unavailable }
    }

    static func exportMessage(directory: URL, repo: String, ref: String, oid: String) throws -> String {
        guard ref == "refs/cala-backups/admin/COMMIT_EDITMSG/" + oid,
              [40, 64].contains(oid.count), oid.allSatisfy(\.isHexDigit) else { throw Self.unavailable }
        let dir = Self.openDirectory(directory)
        guard dir >= 0 else { throw Self.unavailable }
        defer { close(dir) }
        let file = "COMMIT_EDITMSG-" + UUID().uuidString + ".txt"
        let fd = Self.privateFile(dir, file, create: true)
        guard fd >= 0 else { throw Self.unavailable }
        defer { close(fd) }
        let result = WorktreeGit.readData(["cat-file", "blob", oid], cwd: repo)
        guard result.status == 0 else { throw Self.unavailable }
        try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: result.out)
        guard fsync(fd) == 0, CleanupFS.stillAtPath(dir, directory.path) else { throw Self.unavailable }
        return directory.appendingPathComponent(file).path
    }
}

/// Git's own formats, read in this process instead of starting Git once per file.
enum GitFormat {
    /// The id `git hash-object --no-filters` gives these exact bytes. No attribute, filter or line-ending rule applies.
    static func blobID(_ data: Data, sha256: Bool) -> String {
        let header = Data("blob \(data.count)\0".utf8)
        if sha256 {
            var hash = SHA256()
            hash.update(data: header)
            hash.update(data: data)
            return hex(hash.finalize())
        }
        var hash = Insecure.SHA1()
        hash.update(data: header)
        hash.update(data: data)
        return hex(hash.finalize())
    }

    /// Reads exactly `size` bytes of an open file. nil when it is shorter or cannot be read. The caller compares the
    /// file's version afterwards, which also covers one that grew.
    static func blobID(of fd: Int32, size: Int64, sha256: Bool) -> String? {
        sha256 ? blobID(of: fd, size: size, SHA256()) : blobID(of: fd, size: size, Insecure.SHA1())
    }

    private static func blobID<H: HashFunction>(of fd: Int32, size: Int64, _ function: H) -> String? {
        guard size >= 0 else { return nil }
        var hash = function
        hash.update(data: Data("blob \(size)\0".utf8))
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: Int(max(1, min(size, 256 * 1024))), alignment: 16)
        defer { buffer.deallocate() }
        var offset: Int64 = 0
        while offset < size {
            let n = pread(fd, buffer.baseAddress, Int(min(Int64(buffer.count), size - offset)), offset)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { return nil }
            hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[..<n]))
            offset += Int64(n)
        }
        return hex(hash.finalize())
    }

    private static func hex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
        let digits = Array("0123456789abcdef".utf8)
        var text = [UInt8]()
        text.reserveCapacity(64)
        for byte in digest {
            text.append(digits[Int(byte >> 4)])
            text.append(digits[Int(byte & 15)])
        }
        return String(decoding: text, as: UTF8.self)
    }

    /// What an index says, without the file times, sizes and caches that `git status` rewrites: for each entry its
    /// path, mode, object, conflict stage and flags (assume-unchanged, skip-worktree, intent-to-add), and any
    /// extension that is not a known cache. nil when a part is not understood, so the caller cannot call it unchanged.
    static func indexMeaning(_ data: Data, sha256: Bool) -> Data? {
        let idLength = sha256 ? 32 : 20
        return data.withUnsafeBytes { bytes -> Data? in
            func number(_ at: Int, _ count: Int) -> Int { bytes[at..<(at + count)].reduce(0) { $0 << 8 | Int($1) } }
            let end = bytes.count - idLength // The last bytes are a checksum of the file.
            guard end >= 12, bytes[..<4].elementsEqual("DIRC".utf8) else { return nil }
            let version = number(4, 4), count = number(8, 4)
            guard (2...4).contains(version) else { return nil }
            var hash = SHA256(), at = 12, path = [UInt8]()
            func add(_ value: Int) { withUnsafeBytes(of: UInt64(value).bigEndian) { hash.update(bufferPointer: $0) } }
            add(count)
            for _ in 0..<count {
                let start = at
                // Ten 4-byte fields: only the seventh, the mode, is content.
                guard end - at >= 40 + idLength + 2 else { return nil }
                let mode = number(at + 24, 4), id = (at + 40)..<(at + 40 + idLength)
                at = id.upperBound
                var flags = number(at, 2)
                at += 2
                if flags & 0x4000 != 0 {
                    guard version >= 3, end - at >= 2 else { return nil }
                    flags |= number(at, 2) << 16
                    at += 2
                }
                if version == 4 {
                    // Each path only stores what differs from the previous one.
                    var drop = 0, first = true
                    while true {
                        guard at < end, drop < 1 << 32 else { return nil }
                        let byte = Int(bytes[at])
                        at += 1
                        drop = ((first ? 0 : drop + 1) << 7) | (byte & 0x7f)
                        first = false
                        if byte & 0x80 == 0 { break }
                    }
                    guard drop <= path.count else { return nil }
                    path.removeLast(drop)
                } else { path.removeAll(keepingCapacity: true) }
                guard let zero = bytes[at..<end].firstIndex(of: 0) else { return nil }
                path.append(contentsOf: bytes[at..<zero])
                at = version == 4 ? zero + 1 : start + ((zero - start) / 8 + 1) * 8
                guard at <= end, !path.isEmpty else { return nil }
                add(mode)
                add(flags & ~0x4fff)
                hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: bytes[id]))
                add(path.count)
                hash.update(data: path)
            }
            while at < end {
                guard end - at >= 8 else { return nil }
                let name = String(decoding: bytes[at..<(at + 4)], as: UTF8.self), size = number(at + 4, 4)
                at += 8
                guard size <= end - at else { return nil }
                defer { at += size }
                // Tree ids, untracked files, file system events and offsets, all rebuilt from what is above.
                if ["TREE", "UNTR", "FSMN", "EOIE", "IEOT"].contains(name) { continue }
                // A split index keeps entries in another file.
                guard name != "link" else { return nil }
                hash.update(data: Data(name.utf8))
                add(size)
                hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: bytes[at..<(at + size)]))
            }
            return Data(hash.finalize())
        }
    }
}
