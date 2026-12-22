import Darwin
import Foundation

/// Estimates how much disk space deleting a set of paths would really free on APFS.
///
/// A plain allocated-size sum overcounts APFS clones (pnpm `node_modules` cloned from the
/// store, `cp -c` copies) and hard links whose other names live outside the selection.
/// Rules:
/// - Regular files without `EF_MAY_SHARE_BLOCKS` count their allocated size.
/// - Whole-file clones (`EF_SHARES_ALL_BLOCKS`, refcount > 1) count one copy only when every
///   copy of that clone family was found inside the roots; otherwise nothing is freed.
/// - Partially shared files count their private size.
/// - Hard links count only when all of the file's links are inside the roots.
/// - Without the APFS attributes (other file systems) the allocated size is used.
/// Symlinks and unreadable entries are skipped.
enum DiskEstimate {
    static let cancellationState = TaskLocal<(() -> Bool)?>(wrappedValue: nil)
    static var cancellation: (() -> Bool)? { cancellationState.get() }

    /// Bytes freed if every path in `roots` (files or directories) were deleted together.
    static func reclaimable(roots: [String]) -> Int64 {
        reclaimable(roots: roots, excluding: [], isCancelled: { cancellation?() ?? false })
    }

    /// Skips excluded paths and returns zero when the walk is cancelled.
    static func reclaimable(roots: [String], excluding: [String], isCancelled: () -> Bool) -> Int64 {
        reclaimable(selection: roots.map { Root(path: $0, excluding: excluding) }, isCancelled: isCancelled)
    }

    struct Root: Hashable {
        let path: String
        let excluding: [String]
    }

    static func reclaimable(selection: [Root], isCancelled: () -> Bool) -> Int64 {
        measure(selection: selection, isCancelled: isCancelled)?.bytes ?? 0
    }

    static func reclaimableIfComplete(roots: [String], excluding: [String], isCancelled: () -> Bool) -> Int64? {
        let selection = roots.map { Root(path: $0, excluding: excluding) }
        guard let result = measure(selection: selection, isCancelled: isCancelled), result.complete else { return nil }
        return result.bytes
    }

    private static func measure(selection: [Root], isCancelled: () -> Bool) -> (bytes: Int64, complete: Bool)? {
        var walker = Walker()
        for root in selection {
            let excluded = Set(root.excluding.map(pathKey))
            guard !isCancelled() else { return nil }
            let key = pathKey(root.path)
            guard !excluded.contains(where: { $0 == "/" || key == $0 || key.hasPrefix($0 + "/") }) else { continue }
            guard walker.walk(root.path, excluding: excluded, isCancelled: isCancelled) else { return nil }
        }
        let total = walker.finish(isCancelled: isCancelled)
        return isCancelled() ? nil : (total, walker.complete)
    }

    private static func pathKey(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    // MARK: - Implementation

    private struct InodeKey: Hashable {
        let dev: Int32
        let ino: UInt64
    }

    private struct CloneAttrs {
        var privateSize: Int64
        var cloneID: UInt64
        var extFlags: UInt64
        var refCount: UInt32
    }

    private struct DirectoryEntry: Hashable {
        let parent: InodeKey
        let name: Data

        init?(_ path: String) {
            let parentPath = (path as NSString).deletingLastPathComponent
            var parentInfo = stat()
            guard stat(parentPath, &parentInfo) == 0 else { return nil }
            parent = InodeKey(dev: parentInfo.st_dev, ino: UInt64(parentInfo.st_ino))
            // ATTR_CMN_NAME returns the stored spelling for this link, even if the caller used
            // another case or Unicode spelling to reach it on a case-insensitive volume.
            var attrs = attrlist()
            attrs.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
            attrs.commonattr = attrgroup_t(ATTR_CMN_NAME)
            var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN) + 16)
            let length = buffer.count
            guard getattrlist(path, &attrs, &buffer, length, UInt32(FSOPT_NOFOLLOW)) == 0 else { return nil }
            let ref = buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: attrreference_t.self) }
            let start = 4 + Int(ref.attr_dataoffset)
            let end = start + Int(ref.attr_length)
            guard start >= 12, end > start + 1, end <= length, buffer[end - 1] == 0 else { return nil }
            name = Data(buffer[start..<(end - 1)])
        }
    }

    private struct LinkTally {
        var nlink: Int
        var paths: Set<DirectoryEntry>
        var path: String
        var allocated: Int64
    }

    private struct CloneTally {
        var refCount: UInt32
        var found: Int
        var allocated: Int64
    }

    /// Clone identifiers are unique only within a device.
    struct CloneFamilies {
        private struct Key: Hashable {
            let device: dev_t
            let cloneID: UInt64
        }
        private var tallies: [Key: CloneTally] = [:]

        mutating func record(device: dev_t, cloneID: UInt64, refCount: UInt32, allocated: Int64) {
            let key = Key(device: device, cloneID: cloneID)
            var tally = tallies[key] ?? CloneTally(refCount: refCount, found: 0, allocated: allocated)
            tally.found += 1
            tally.refCount = max(tally.refCount, refCount)
            tally.allocated = max(tally.allocated, allocated)
            tallies[key] = tally
        }

        func reclaimable(isCancelled: () -> Bool) -> Int64 {
            var bytes: Int64 = 0
            for tally in tallies.values {
                if isCancelled() { return 0 }
                if tally.found == Int(tally.refCount) { bytes += tally.allocated }
            }
            return bytes
        }
    }

    static func fallbackAllocation(_ allocated: Int64, supportsCloning: Bool?) -> Int64 {
        supportsCloning == false ? allocated : 0
    }

    private struct Walker {
        var seen = Set<InodeKey>()
        var links: [InodeKey: LinkTally] = [:]
        var clones = CloneFamilies()
        var total: Int64 = 0
        var complete = true

        mutating func walk(_ root: String, excluding: Set<String>, isCancelled: () -> Bool) -> Bool {
            guard let cRoot = strdup(root) else { complete = false; return true }
            defer { free(cRoot) }
            var argv: [UnsafeMutablePointer<CChar>?] = [cRoot, nil]
            guard let fts = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { complete = false; return true }
            defer { fts_close(fts) }
            while !isCancelled() {
                errno = 0
                guard let entry = fts_read(fts) else {
                    if errno != 0 { complete = false }
                    return true
                }
                let info = Int32(entry.pointee.fts_info)
                if !excluding.isEmpty, excluding.contains(DiskEstimate.pathKey(String(cString: entry.pointee.fts_path))) {
                    if info == FTS_D { fts_set(fts, entry, FTS_SKIP) }
                    continue
                }
                switch info {
                case FTS_SL, FTS_SLNONE:
                    continue
                case FTS_DP:
                    continue
                case FTS_DNR, FTS_ERR, FTS_NS, FTS_NSOK, FTS_DC:
                    complete = false
                    if info == FTS_DNR, let st = entry.pointee.fts_statp?.pointee {
                        countOther(st)
                    }
                    continue
                default:
                    break
                }
                guard let st = entry.pointee.fts_statp?.pointee else { complete = false; continue }
                if (st.st_mode & S_IFMT) == S_IFREG {
                    let path = String(cString: entry.pointee.fts_path)
                    countRegular(st, path: path)
                } else {
                    countOther(st)
                }
            }
            return false
        }

        private mutating func countOther(_ st: stat) {
            guard seen.insert(InodeKey(dev: st.st_dev, ino: UInt64(st.st_ino))).inserted else { return }
            total += Int64(st.st_blocks) * 512
        }

        private mutating func countRegular(_ st: stat, path: String) {
            let key = InodeKey(dev: st.st_dev, ino: UInt64(st.st_ino))
            let allocated = Int64(st.st_blocks) * 512
            if st.st_nlink > 1 {
                guard let entry = DirectoryEntry(path) else { complete = false; return }
                let nlink = Int(st.st_nlink)
                let tally = LinkTally(nlink: nlink, paths: [], path: path, allocated: allocated)
                links[key, default: tally].paths.insert(entry)
                links[key, default: tally].nlink = max(links[key]?.nlink ?? 0, nlink)
                return
            }
            guard seen.insert(key).inserted else { return }
            countFile(path: path, device: st.st_dev, allocated: allocated)
        }

        private mutating func countFile(path: String, device: dev_t, allocated: Int64) {
            guard allocated > 0 else { return }
            guard let attrs = DiskEstimate.cloneAttrs(path) else {
                let volume = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeSupportsFileCloningKey])
                if volume?.volumeSupportsFileCloning != false { complete = false }
                total += DiskEstimate.fallbackAllocation(allocated, supportsCloning: volume?.volumeSupportsFileCloning)
                return
            }
            if attrs.extFlags & UInt64(EF_MAY_SHARE_BLOCKS) == 0 {
                total += allocated
                return
            }
            if attrs.extFlags & UInt64(EF_SHARES_ALL_BLOCKS) != 0, attrs.cloneID != 0, attrs.refCount > 1 {
                clones.record(device: device, cloneID: attrs.cloneID, refCount: attrs.refCount, allocated: allocated)
                return
            }
            total += max(0, attrs.privateSize)
        }

        mutating func finish(isCancelled: () -> Bool) -> Int64 {
            guard !isCancelled() else { return 0 }
            for (key, tally) in links where tally.paths.count >= tally.nlink {
                guard !isCancelled() else { return 0 }
                countFile(path: tally.path, device: key.dev, allocated: tally.allocated)
            }
            total += clones.reclaimable(isCancelled: isCancelled)
            if isCancelled() { return 0 }
            return total
        }
    }

    /// Reads the APFS clone attributes of `path` without following symlinks.
    /// Returns nil when the file system does not report them (non-APFS) or on error.
    private static func cloneAttrs(_ path: String) -> CloneAttrs? {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        request.forkattr = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE | ATTR_CMNEXT_CLONEID
            | ATTR_CMNEXT_EXT_FLAGS | ATTR_CMNEXT_CLONE_REFCNT)
        let size = 256
        var buffer = [UInt8](repeating: 0, count: size)
        let status = buffer.withUnsafeMutableBytes { raw in
            getattrlist(path, &request, raw.baseAddress, size,
                        UInt32(FSOPT_NOFOLLOW | FSOPT_ATTR_CMN_EXTENDED))
        }
        guard status == 0 else { return nil }
        return buffer.withUnsafeBytes { raw -> CloneAttrs? in
            let length = Int(raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
            var offset = 4
            guard length >= offset + MemoryLayout<attribute_set_t>.size else { return nil }
            let returned = raw.loadUnaligned(fromByteOffset: offset, as: attribute_set_t.self)
            offset += MemoryLayout<attribute_set_t>.size
            let fork = returned.forkattr
            let need = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE) | attrgroup_t(ATTR_CMNEXT_EXT_FLAGS)
            guard fork & need == need else { return nil }

            func read<T>(_ type: T.Type) -> T? {
                guard offset + MemoryLayout<T>.size <= min(length, size) else { return nil }
                let value = raw.loadUnaligned(fromByteOffset: offset, as: T.self)
                offset += MemoryLayout<T>.size
                return value
            }
            var attrs = CloneAttrs(privateSize: -1, cloneID: 0, extFlags: 0, refCount: 0)
            // Attributes are packed in bit order: PRIVATESIZE, CLONEID, EXT_FLAGS, CLONE_REFCNT.
            guard let priv = read(Int64.self) else { return nil }
            attrs.privateSize = priv
            if fork & attrgroup_t(ATTR_CMNEXT_CLONEID) != 0 {
                guard let id = read(UInt64.self) else { return nil }
                attrs.cloneID = id
            }
            guard let flags = read(UInt64.self) else { return nil }
            attrs.extFlags = flags
            if fork & attrgroup_t(ATTR_CMNEXT_CLONE_REFCNT) != 0 {
                guard let ref = read(UInt32.self) else { return nil }
                attrs.refCount = ref
            }
            return attrs
        }
    }
}

/// Reuses upper bounds while a directory's identity and modification time match.
final class CleanupPreviewCache: @unchecked Sendable {
    struct Version: Codable, Equatable {
        let device: Int32
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanos: Int
        let changedSeconds: Int
        let changedNanos: Int

        init(_ st: stat) {
            device = st.st_dev
            inode = st.st_ino
            size = st.st_size
            modifiedSeconds = st.st_mtimespec.tv_sec
            modifiedNanos = st.st_mtimespec.tv_nsec
            changedSeconds = st.st_ctimespec.tv_sec
            changedNanos = st.st_ctimespec.tv_nsec
        }

        static func read(_ path: String) -> Self? {
            var info = stat()
            return lstat(path, &info) == 0 ? .init(info) : nil
        }
    }

    private struct Allocation: Codable {
        let version: Version
        let bytes: Int64
        let measured: Date
    }

    struct ToolResult: Codable {
        let inputs: [String: Version]
        let environmentKey: String
        let stdout: String
        let status: Int32
        let cacheDisabled: Bool
        let checked: Date
    }

    private struct Contents: Codable {
        var allocations: [String: Allocation] = [:]
        var tools: [String: ToolResult] = [:]
    }

    let directory: URL
    private let lock = NSLock()
    private var saved: Contents?
    private let url: URL

    init(directory: URL) {
        self.directory = directory
        url = directory.appendingPathComponent("cleanup-previews.json")
    }

    private func load() -> Contents {
        if let saved { return saved }
        let contents = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Contents.self, from: $0) } ?? Contents()
        saved = contents
        return contents
    }

    func allocation(_ root: String, isCancelled: () -> Bool) -> Int64? {
        guard !isCancelled(), let version = Version.read(root) else { return nil }
        if let old = lock.withLock({ load().allocations[root] }), old.version == version,
           Date().timeIntervalSince(old.measured) < CleanupLimits.rescanAfter { return old.bytes }
        guard let bytes = DiskEstimate.allocatedPreview(root, isCancelled: isCancelled),
              Version.read(root) == version else { return nil }
        lock.withLock {
            var contents = load()
            contents.allocations[root] = .init(version: version, bytes: bytes, measured: Date())
            saved = contents
        }
        return bytes
    }

    func tool(_ key: String) -> ToolResult? { lock.withLock { load().tools[key] } }

    func storeTool(_ result: ToolResult, key: String) {
        lock.withLock {
            var contents = load()
            contents.tools[key] = result
            saved = contents
        }
    }

    func save() {
        lock.withLock {
            guard var contents = saved else { return }
            contents.allocations = contents.allocations.filter { Date().timeIntervalSince($0.value.measured) < 86_400 }
            contents.tools = contents.tools.filter { Date().timeIntervalSince($0.value.checked) < 86_400 }
            guard let data = try? JSONEncoder().encode(contents) else { return }
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try? data.write(to: url, options: .atomic)
            saved = contents
        }
    }
}

extension DiskEstimate {
    /// Allocated space before APFS sharing, suitable for a preview labelled “up to”.
    static func allocatedPreview(_ root: String, isCancelled: () -> Bool) -> Int64? {
        var bytes: Int64 = 0
        var links = Set<ino_t>()
        var rootInfo = stat()
        guard lstat(root, &rootInfo) == 0, rootInfo.st_mode & S_IFMT == S_IFDIR else { return nil }
        let device = rootInfo.st_dev
        var complete = true
        func count(_ path: String, _ kind: Int32, _ info: stat?) -> Bool {
            if kind == FTS_ERR || kind == FTS_DNR || kind == FTS_NS { complete = false }
            guard let info, info.st_dev == device else { return false }
            if kind == FTS_F, info.st_nlink == 1 || links.insert(info.st_ino).inserted {
                bytes += Int64(info.st_blocks) * 512
            }
            return kind == FTS_D
        }
        if WorktreeCleanupCore.walkMetadata(root, isCancelled: isCancelled, count), complete { return bytes }
        guard !isCancelled() else { return nil }
        bytes = 0
        links.removeAll()
        complete = true
        WorktreeCleanupCore.walk(root, shouldContinue: { !isCancelled() }, count)
        return complete && !isCancelled() ? bytes : nil
    }
}
