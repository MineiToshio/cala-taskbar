import CoreServices
import Darwin
import Foundation

/// Finder-only results. These paths never enter a CleanupRow or a removal plan.
enum CleanupLargeFiles {
    struct File: Identifiable, Equatable {
        let url: URL
        let bytes: Int64
        let allocatedBytes: Int64
        var id: String { url.path }
    }

    static let minimum: Int64 = 1_000_000_000
    static let query = #"kMDItemFSSize >= 1000000000 && kMDItemContentTypeTree != "public.folder" && kMDItemFSInvisible == 0"#

    static func scan(home: URL, isCancelled: () -> Bool) -> [File] {
        guard !isCancelled() else { return [] }
        let root = URL(fileURLWithPath: WorktreeCleanupCore.realPath(home.path), isDirectory: true)
        let indexed = spotlight(home: root, isCancelled: isCancelled)
        return indexed.isEmpty ? fallback(home: root, isCancelled: isCancelled) : sorted(indexed)
    }

    private static func sorted(_ files: [File]) -> [File] {
        files.sorted { $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes }
    }

    private static func file(_ url: URL, _ info: stat) -> File? {
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size >= minimum,
              info.st_flags & UInt32(SF_DATALESS | UF_HIDDEN) == 0,
              !url.lastPathComponent.hasSuffix(".icloud") else { return nil }
        return File(url: url, bytes: info.st_size, allocatedBytes: Int64(info.st_blocks) * 512)
    }

    private static func spotlight(home: URL, isCancelled: () -> Bool) -> [File] {
        guard let search = MDQueryCreate(nil, query as CFString, nil, nil) else { return [] }
        MDQuerySetSearchScope(search, [home.path] as CFArray, 0)
        guard MDQueryExecute(search, CFOptionFlags(kMDQuerySynchronous.rawValue)) else { return [] }
        var results: [File] = []
        for index in 0..<MDQueryGetResultCount(search) {
            guard !isCancelled() else { return [] }
            guard let raw = MDQueryGetResultAtIndex(search, index) else { continue }
            let item = Unmanaged<MDItem>.fromOpaque(raw).takeUnretainedValue()
            guard let path = MDItemCopyAttribute(item, kMDItemPath) as? String,
                  WorktreeCleanupCore.relative(path, to: home.path) != nil else { continue }
            let fd = open(path, O_EVTONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var info = stat()
            if fstat(fd, &info) == 0, let match = file(URL(fileURLWithPath: path), info) { results.append(match) }
        }
        return results
    }

    /// Incremental directory reads keep the budget effective even for a very wide folder.
    static func fallback(home: URL, entryLimit: Int = 200_000, seconds: TimeInterval = 5,
                         isCancelled: () -> Bool) -> [File] {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let fd = open(home.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return [] }
        var root = stat()
        guard fstat(fd, &root) == 0, root.st_flags & UInt32(SF_DATALESS) == 0 else { close(fd); return [] }
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        var remaining = entryLimit
        var results: [File] = []
        func visit(_ parent: Int32, _ folder: URL, depth: Int) {
            guard let stream = fdopendir(parent) else { close(parent); return }
            defer { closedir(stream) }
            while remaining > 0, !isCancelled(), ProcessInfo.processInfo.systemUptime < deadline,
                  let entry = readdir(stream) {
                remaining -= 1
                guard let name = withUnsafeBytes(of: entry.pointee.d_name, {
                    String(validatingUTF8: $0.baseAddress!.assumingMemoryBound(to: CChar.self))
                }), !name.hasPrefix("."), !name.hasSuffix(".icloud"),
                    depth != 0 || name.lowercased() != "library" else { continue }
                var info = stat()
                guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_dev == root.st_dev,
                      info.st_flags & UInt32(SF_DATALESS | UF_HIDDEN) == 0 else { continue }
                if info.st_mode & S_IFMT == S_IFDIR {
                    guard depth < 64 else { continue }
                    let child = folder.appendingPathComponent(name, isDirectory: true)
                    guard (try? child.resourceValues(forKeys: [.isPackageKey]))?.isPackage == false else { continue }
                    let next = openat(parent, name, flags)
                    guard next >= 0 else { continue }
                    var opened = stat()
                    guard fstat(next, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino,
                          opened.st_flags & UInt32(SF_DATALESS) == 0 else { close(next); continue }
                    visit(next, child, depth: depth + 1)
                } else if info.st_size >= minimum, let match = file(folder.appendingPathComponent(name, isDirectory: false), info) {
                    results.append(match)
                }
            }
        }
        visit(fd, home, depth: 0)
        return isCancelled() ? [] : sorted(results)
    }
}
