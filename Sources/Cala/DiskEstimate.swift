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
/// Symlinks are never followed; unreadable entries are skipped.
enum DiskEstimate {
    /// Bytes freed if every path in `roots` (files or directories) were deleted together.
    static func reclaimable(roots: [String]) -> Int64 {
        var walker = Walker()
        for root in roots { walker.walk(root) }
        return walker.finish()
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

    private struct LinkTally {
        var nlink: Int
        var paths: Set<String>
        var path: String
        var allocated: Int64
    }

    private struct CloneTally {
        var refCount: UInt32
        var found: Int
        var allocated: Int64
    }

    private struct Walker {
        var seen = Set<InodeKey>()
        var links: [InodeKey: LinkTally] = [:]
        var clones: [UInt64: CloneTally] = [:]
        var total: Int64 = 0

        mutating func walk(_ root: String) {
            guard let cRoot = strdup(root) else { return }
            defer { free(cRoot) }
            var argv: [UnsafeMutablePointer<CChar>?] = [cRoot, nil]
            guard let fts = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { return }
            defer { fts_close(fts) }
            while let entry = fts_read(fts) {
                let info = Int32(entry.pointee.fts_info)
                switch info {
                case FTS_DP, FTS_DNR, FTS_ERR, FTS_NS, FTS_NSOK, FTS_DC:
                    // Post-order visit, unreadable, or cycle: nothing (more) to count.
                    if info == FTS_DNR, let st = entry.pointee.fts_statp?.pointee {
                        countOther(st)
                    }
                    continue
                default:
                    break
                }
                guard let st = entry.pointee.fts_statp?.pointee else { continue }
                if (st.st_mode & S_IFMT) == S_IFREG {
                    let path = String(cString: entry.pointee.fts_path)
                    countRegular(st, path: path)
                } else {
                    countOther(st)
                }
            }
        }

        private mutating func countOther(_ st: stat) {
            guard seen.insert(InodeKey(dev: st.st_dev, ino: UInt64(st.st_ino))).inserted else { return }
            total += Int64(st.st_blocks) * 512
        }

        private mutating func countRegular(_ st: stat, path: String) {
            let key = InodeKey(dev: st.st_dev, ino: UInt64(st.st_ino))
            let allocated = Int64(st.st_blocks) * 512
            if st.st_nlink > 1 {
                var tally = links[key] ?? LinkTally(nlink: Int(st.st_nlink), paths: [], path: path, allocated: allocated)
                tally.paths.insert(path)
                links[key] = tally
                return
            }
            guard seen.insert(key).inserted else { return }
            countFile(path: path, allocated: allocated)
        }

        private mutating func countFile(path: String, allocated: Int64) {
            guard allocated > 0, let attrs = DiskEstimate.cloneAttrs(path) else {
                total += allocated
                return
            }
            if attrs.extFlags & UInt64(EF_MAY_SHARE_BLOCKS) == 0 {
                total += allocated
                return
            }
            if attrs.extFlags & UInt64(EF_SHARES_ALL_BLOCKS) != 0, attrs.cloneID != 0, attrs.refCount > 1 {
                var tally = clones[attrs.cloneID] ?? CloneTally(refCount: attrs.refCount, found: 0, allocated: allocated)
                tally.found += 1
                tally.refCount = max(tally.refCount, attrs.refCount)
                tally.allocated = max(tally.allocated, allocated)
                clones[attrs.cloneID] = tally
                return
            }
            total += max(0, attrs.privateSize)
        }

        mutating func finish() -> Int64 {
            for tally in links.values where tally.paths.count >= tally.nlink {
                countFile(path: tally.path, allocated: tally.allocated)
            }
            for tally in clones.values where tally.found >= Int(tally.refCount) {
                total += tally.allocated
            }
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
