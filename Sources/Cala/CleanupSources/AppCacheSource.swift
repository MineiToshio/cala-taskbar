import Darwin
import Foundation

enum BrowserCacheCategory: String, CaseIterable {
    case pages, code

    init?(rowID: String) {
        let parts = rowID.split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "browsers" else { return nil }
        self.init(rawValue: String(parts[2]))
    }

    var title: String {
        switch self {
        case .pages: return tx("Saved web pages", "Páginas web guardadas")
        case .code: return tx("Website code", "Código de sitios web")
        }
    }
}

/// One offer per profile and verified cache category. Progressive scans pin metadata and report an upper bound.
/// Removal always reopens and verifies the format of every approved file.
struct AppCacheSource: CleanupSource {
    let id: CleanupSourceID = .browsers

    func discoveryRoots(_ ctx: CleanupContext) -> [String]? {
        CleanupBrowserCache.all.map { ctx.home + "/Library/Caches/" + $0.caches }
    }

    func discover(_ ctx: CleanupContext) -> [CleanupRow] {
        let profiles = CleanupBrowserCache.all.flatMap { browser in
            browser.profiles(home: ctx.home).map { (browser, $0) }
        }
        guard ctx.deferChecks else { return profiles.flatMap { discover($0.0, profile: $0.1, ctx) } }
        // Keep profile order stable even when a large default profile finishes last.
        let lock = NSLock()
        var results = [Int: [CleanupRow]]()
        let workers = min(CleanupLimits.parallelMeasures, profiles.count)
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            for index in stride(from: worker, to: profiles.count, by: workers) {
                guard !ctx.isCancelled() else { return }
                let (browser, profile) = profiles[index]
                let rows = discover(browser, profile: profile, ctx)
                lock.withLock { results[index] = rows }
            }
        }
        return profiles.indices.flatMap { results[$0] ?? [] }
    }

    private func discover(_ browser: CleanupBrowserCache, profile: String, _ ctx: CleanupContext,
                          categories: [BrowserCacheCategory] = BrowserCacheCategory.allCases) -> [CleanupRow] {
        guard !ctx.isCancelled(), let markers = browser.markers(profile, ctx) else { return [] }
        let reserved = ctx.claimed + CacheSourceSupport.protectedDataPaths(ctx) + CacheSourceSupport.modelStoragePaths(ctx)
        return categories.compactMap { category in
            offer(browser, profile: profile, category: category, markers: markers, reserved: reserved, ctx)
        }
    }

    private func offer(_ browser: CleanupBrowserCache, profile: String, category: BrowserCacheCategory,
                       markers: [String: CleanupFS.Identity], reserved: [String], _ ctx: CleanupContext) -> CleanupRow? {
        var roots: [String] = [], excluded: [String] = []
        var identities = markers
        let preview = ctx.deferChecks && ctx.previewCache != nil
        for root in browser.paths(for: category, profile: profile, home: ctx.home, preview: preview) where !ctx.isCancelled() {
            if ctx.deferChecks, ctx.previewCache != nil {
                guard !CacheSourceSupport.overlaps(root, any: reserved),
                      let identity = browser.preview(root, category: category, ctx) else { continue }
                roots.append(root)
                identities[root] = identity
                continue
            }
            var skipped: [String] = []
            guard !CacheSourceSupport.overlaps(root, any: reserved),
                  let entries = browser.inventory(root, category: category, ctx, excluding: { skipped.append($0) }),
                  entries.values.contains(where: { $0.type == S_IFREG }) else { continue }
            roots.append(root)
            excluded += skipped
            identities.merge(entries) { first, _ in first }
        }
        guard !roots.isEmpty, !ctx.isCancelled() else { return nil }
        excluded.sort()
        var row = CleanupRow(id: browser.rowID + ":" + category.rawValue + ":" + profile, source: id, title: browser.name,
                             detail: category.title, paths: roots, measureRoots: roots, measureExcluding: excluded,
                             safety: .safe, recognized: true, autoMarkable: true,
                             requiresClosedApps: browser.bundleIDs,
                             operation: .emptyContents(roots: roots, keep: excluded), identities: identities)
        if ctx.deferChecks, ctx.previewCache != nil {
            // The sample verifies the cache root. The action only removes files
            // whose cache format is individually verified at confirmation.
            row.needsCacheInventory = true
        } else if ctx.deferChecks {
            let bytes = identities.reduce(Int64(0)) { $0 + (markers[$1.key] == nil ? $1.value.allocatedBytes : 0) }
            row.estimate = .init(bytes: bytes, kind: .upTo)
        }
        if row.appBlockReason(ctx.runningApps) != nil {
            // Open browsers are checked for in-use files after they quit.
            return row
        }
        return CacheSourceSupport.checkUsage([row], ctx).first
    }

    func rediscover(_ rows: [CleanupRow], _ ctx: CleanupContext) -> [CleanupRow] {
        rows.compactMap { row in
            guard let category = BrowserCacheCategory(rowID: row.id),
                  let browser = CleanupBrowserCache.all.first(where: { row.id.hasPrefix($0.rowID + ":") }) else { return nil }
            let profile = String(row.id.dropFirst(browser.rowID.count + category.rawValue.count + 2))
            guard browser.profiles(home: ctx.home).contains(profile) else { return nil }
            return discover(browser, profile: profile, ctx, categories: [category]).first
        }
    }

    func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? {
        if row.needsCacheInventory, let cache = ctx.previewCache {
            let sizes = row.measureRoots.compactMap { cache.allocation($0, isCancelled: ctx.isCancelled) }
            guard sizes.count == row.measureRoots.count else { return nil }
            return .init(bytes: sizes.reduce(0, +), kind: .upTo)
        }
        return row.estimate ?? CacheSourceSupport.measure(row, ctx)
    }

    func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult {
        func browserProblem() -> String? {
            let running = ctx.browserIsRunning?() ?? (row.appBlockReason(ctx.refreshRunningApps()) != nil)
            return running ? BrowserCleanupIssue(name: row.title, reason: .opened).message : nil
        }
        var current = ctx
        current.deferChecks = false
        if let reason = browserProblem() {
            return .init(rowID: row.id, done: false, problems: [reason])
        }
        current.runningApps = []
        guard let category = BrowserCacheCategory(rowID: row.id),
              let browser = CleanupBrowserCache.all.first(where: { row.id.hasPrefix($0.rowID + ":") }) else {
            return .init(rowID: row.id, done: false)
        }
        let profile = String(row.id.dropFirst(browser.rowID.count + category.rawValue.count + 2))
        guard browser.profiles(home: ctx.home).contains(profile),
              let fresh = discover(browser, profile: profile, current, categories: [category]).first else {
            return .init(rowID: row.id, done: false)
        }
        var approved = row
        var verified = fresh
        if row.needsCacheInventory {
            guard let markers = browser.markers(profile, current),
                  markers.allSatisfy({ path, pin in
                      fresh.identities[path] == pin && (row.identities[path] == pin ||
                          (ctx.browserClosedByCala && pin.type == S_IFREG))
                  }), row.measureRoots.allSatisfy({ root in
                      row.identities[root] != nil && row.identities[root] == fresh.identities[root]
                  }) else { return .init(rowID: row.id, done: false) }
            // Authorize only the verified files in the selected roots.
            let roots = row.measureRoots
            let pins = fresh.identities.filter { path, _ in
                markers[path] != nil || roots.contains { CacheSourceSupport.contains(path, in: $0) }
            }
            approved.identities = pins
            verified.operation = .emptyContents(roots: roots, keep: fresh.measureExcluding)
        } else if ctx.browserClosedByCala || row.estimate?.kind == .upTo {
            // A graceful quit rewrites Preferences and cache indexes. Re-pin the profile
            // markers only inside the original directory. Never expand the approved files.
            guard let markers = browser.markers(profile, current),
                  markers.allSatisfy({ path, identity in
                      identity == fresh.identities[path] && (row.identities[path] == identity ||
                          (ctx.browserClosedByCala && identity.type == S_IFREG))
                  }) else { return .init(rowID: row.id, done: false) }
            var keep = Set(fresh.measureExcluding)
            for root in row.measureRoots where fresh.measureRoots.contains(root) {
                guard row.identities[root] == fresh.identities[root] else { continue }
                let prefix = root + "/"
                if !ctx.browserClosedByCala && fresh.identities.contains(where: {
                    $0.key.hasPrefix(prefix) && row.identities[$0.key] != $0.value
                }) { return .init(rowID: row.id, done: false) }
                for (path, identity) in fresh.identities where path.hasPrefix(prefix) && row.identities[path] != identity {
                    keep.insert(path)
                }
                approved.identities = approved.identities.filter { !$0.key.hasPrefix(prefix) || fresh.identities[$0.key] == $0.value }
                verified.identities = verified.identities.filter { !$0.key.hasPrefix(prefix) || row.identities[$0.key] == $0.value }
            }
            approved.identities.merge(markers) { _, new in new }
            verified.operation = .emptyContents(roots: fresh.measureRoots, keep: Array(keep))
        }
        return CacheSourceSupport.perform(approved, fresh: [verified], ctx: current, stopBeforeRemoval: browserProblem) { _ in
            guard let markers = browser.markers(profile, current) else { return false }
            return markers.allSatisfy { approved.identities[$0.key] == $0.value }
        }
    }
}

/// The cache and the profile preferences are stored in separate macOS Library directories.
private struct CleanupBrowserCache {
    let name: String
    let bundleIDs: [String]
    let caches: String
    let chromium: Bool

    var rowID: String { "browsers:" + bundleIDs[0] }

    // Safari's WebKit cache does not have a matching Preferences/prefs profile marker.
    static let all: [CleanupBrowserCache] = [
        .init(name: "Chrome", bundleIDs: ["com.google.Chrome"], caches: "Google/Chrome", chromium: true),
        .init(name: "Brave", bundleIDs: ["com.brave.Browser"], caches: "BraveSoftware/Brave-Browser", chromium: true),
        .init(name: "Edge", bundleIDs: ["com.microsoft.edgemac"], caches: "Microsoft Edge", chromium: true),
        .init(name: "Arc", bundleIDs: ["company.thebrowser.Browser"], caches: "Arc", chromium: true),
        .init(name: "Vivaldi", bundleIDs: ["com.vivaldi.Vivaldi"], caches: "Vivaldi", chromium: true),
        .init(name: "Opera", bundleIDs: ["com.operasoftware.Opera"], caches: "com.operasoftware.Opera", chromium: true),
        .init(name: "Chromium", bundleIDs: ["org.chromium.Chromium"], caches: "Chromium", chromium: true),
        .init(name: "Firefox", bundleIDs: ["org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly", "org.mozilla.firefoxnightly"], caches: "Firefox/Profiles", chromium: false),
    ]

    func profiles(home: String) -> [String] {
        let base = home + "/Library/Caches/" + caches
        return CacheSourceSupport.children(base) + (chromium ? [""] : [])
    }

    func paths(for category: BrowserCacheCategory, profile: String, home: String, preview: Bool = false) -> [String] {
        let base = home + "/Library/Caches/" + caches + (profile.isEmpty ? "" : "/" + profile)
        let roots: [String]
        switch category {
        case .pages:
            let leaf = base + (chromium ? "/Cache" : "/cache2/entries")
            let modern = leaf + "/Cache_Data"
            let modernExists = preview ? WorktreeCleanupCore.isRealDirectory(modern) : CacheSourceSupport.isRealDirectory(modern)
            roots = [chromium && modernExists ? modern : leaf]
        case .code:
            roots = chromium ? [base + "/Code Cache/js", base + "/Code Cache/wasm"] : []
        }
        return preview ? roots : roots.filter(CacheSourceSupport.isRealDirectory)
    }

    // macOS may deny reading Preferences. Pin only metadata from the corresponding
    // profile directory, without requesting access to the contents of personal files.
    func markers(_ profile: String, _ ctx: CleanupContext) -> [String: CleanupFS.Identity]? {
        let base = ctx.home + "/Library/Application Support/" + caches + (profile.isEmpty ? "" : "/" + profile)
        // macOS can deny open() on the entire profile even when lstat is permitted.
        // Walk every component with lstat, and pin the owned directory and marker on the home device.
        var info = stat(), home = stat()
        guard lstat(ctx.home, &home) == 0, ctx.sameVolumeAsHome(ctx.home) else { return nil }
        var current = ""
        for part in base.split(separator: "/") {
            current += "/" + part
            guard lstat(current, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        }
        guard info.st_uid == getuid(), info.st_dev == home.st_dev else { return nil }
        var result = [base: CleanupFS.Identity(info)]
        let names = chromium ? ["Preferences", "Secure Preferences", "History", "Web Data"] : ["prefs.js"]
        for name in names {
            let path = base + "/" + name
            guard lstat(path, &info) == 0, info.st_size > 0,
                  info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG, info.st_dev == home.st_dev else { continue }
            result[path] = CleanupFS.Identity(info)
            if name == names.first || result.count >= 3 { return result }
        }
        return nil
    }

    func preview(_ root: String, category: BrowserCacheCategory, _ ctx: CleanupContext) -> CleanupFS.Identity? {
        guard !CacheSourceSupport.isConfigurationPath(root, ctx),
              let identity = CleanupFS.previewCacheRoot(root, home: ctx.home) else { return nil }
        func recognized(_ relative: String) -> Bool {
            let path = root + "/" + relative
            guard let item = CleanupFS.Identity.read(path), item.type == S_IFREG, item.device == identity.device else { return false }
            return verifiedFile(path, item, checks: { fd in
                chromium ? chromiumFile(relative, fd: fd, size: item.size, code: category == .code)
                    : firefoxFile(relative, fd: fd, size: item.size)
            })
        }
        if chromium && (recognized("index") || recognized("index-dir/the-real-index")) { return identity }
        let fd = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        guard let directory = fdopendir(fd) else { close(fd); return nil }
        defer { closedir(directory) }
        var attempts = 0
        while attempts < 32, !ctx.isCancelled(), let entry = readdir(directory) {
            guard Int(entry.pointee.d_namlen) == (chromium ? 18 : 40), let name = withUnsafeBytes(of: entry.pointee.d_name, {
                String(validatingUTF8: $0.baseAddress!.assumingMemoryBound(to: CChar.self))
            }) else { continue }
            attempts += 1
            if recognized(name) { return identity }
        }
        return nil
    }

    func inventory(_ root: String, category: BrowserCacheCategory, _ ctx: CleanupContext,
                   excluding: @escaping (String) -> Void) -> [String: CleanupFS.Identity]? {
        guard !CacheSourceSupport.isConfigurationPath(root, ctx) else { return nil }
        var recognized = false
        return CleanupFS.cacheInventory(root, ctx, excluding: excluding) { relative, entry in
            if chromium, relative == "index-dir" { return entry.type == S_IFDIR }
            guard entry.type == S_IFREG else { return false }
            // Before showing an estimate establish that the root really contains a
            // recognized cache. Pin plausible siblings, but don't authorize them yet.
            if ctx.deferChecks && recognized {
                if !chromium { return relative.utf8.count == 40 && relative.allSatisfy(\.isHexDigit) }
                if relative == "index" || relative == "index-dir/the-real-index" || relative == "index-dir/temp-index" { return true }
                return relative.utf8.count == 18 && relative.prefix(16).allSatisfy(\.isHexDigit)
                    && ["_0", "_1", "_s"].contains(relative.suffix(2))
            }
            let valid = verifiedFile(root + "/" + relative, entry) { fd in
                chromium ? chromiumFile(relative, fd: fd, size: entry.size, code: category == .code)
                    : firefoxFile(relative, fd: fd, size: entry.size)
            }
            if valid && entry.allocatedBytes > 0 { recognized = true }
            return valid
        }
    }

    private func verifiedFile(_ path: String, _ identity: CleanupFS.Identity, checks: (Int32) -> Bool) -> Bool {
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        return fstat(fd, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_uid == getuid()
            && CleanupFS.Identity(info) == identity && checks(fd)
            && fstat(fd, &info) == 0 && CleanupFS.Identity(info) == identity
    }

    private func read(_ fd: Int32, at offset: off_t, count: Int) -> Data? {
        var data = Data(count: count)
        let readCount = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, offset) }
        return readCount == count ? data : nil
    }

    // Chromium Simple Cache entry and index signatures, from net/disk_cache/simple.
    private func chromiumFile(_ name: String, fd: Int32, size: off_t, code: Bool) -> Bool {
        let entryMagic: UInt64 = 0xfcfb6d1ba7725c30
        let eofMagic: UInt64 = 0xf4fa6f45970d41d8
        let indexMagic: UInt64 = 0x656e74657220796f
        guard let header = read(fd, at: 0, count: 16) else { return false }
        let first = header.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
        let version = header.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self)) }
        switch name {
        case "index":
            return size == 24 && first == entryMagic && (8...9).contains(version)
        case "index-dir/the-real-index", "index-dir/temp-index":
            let magic = header.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self)) }
            guard magic == indexMagic, let version = read(fd, at: 16, count: 4) else { return false }
            let indexVersion = version.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
            return size >= 36 && (8...9).contains(indexVersion)
        default:
            let parts = name.split(separator: "_", omittingEmptySubsequences: false)
            guard parts.count == 2, parts[0].utf8.count == 16,
                  parts[0].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  ["0", "1", "s"].contains(parts[1]), first == entryMagic else { return false }
            let keySize = header.withUnsafeBytes {
                Int64(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 12, as: UInt32.self)))
            }
            guard keySize > 0, keySize <= size - 24 else { return false }
            if code {
                // Generated code is keyed by a resource key or a SHA-256 digest.
                guard parts[1] != "s", let key = read(fd, at: 24, count: Int(min(64, keySize))),
                      key.starts(with: "_key".utf8) || (keySize == 64 && key.allSatisfy({
                          (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
                      })) else { return false }
            }
            if parts[1] == "s" {
                guard version == 9, let record = read(fd, at: 24 + keySize, count: 32) else { return false }
                return record.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) } == 0xeb97bf016553676b
            }
            guard version == 5, size >= 48 + keySize, let footer = read(fd, at: size - 24, count: 24) else { return false }
            return footer.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) } == eofMagic
        }
    }

    // Firefox cache2 stores an HTTP key and metadata at the offset given in its trailer.
    private func firefoxFile(_ name: String, fd: Int32, size: off_t) -> Bool {
        guard name.utf8.count == 40, name.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) }),
              size >= 41, let trailer = read(fd, at: size - 4, count: 4) else { return false }
        let dataSize = trailer.withUnsafeBytes { Int64(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
        let chunkSize: Int64 = 256 * 1024
        let headerOffset = dataSize + 4 + 2 * ((dataSize + chunkSize - 1) / chunkSize)
        guard headerOffset <= size - 37, let header = read(fd, at: headerOffset, count: 32) else { return false }
        let version = header.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)) }
        let keySize = header.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: 24, as: UInt32.self))) }
        guard (2...4).contains(version), (1...65_536).contains(keySize), headerOffset + 32 + Int64(keySize) < size - 4,
              let key = read(fd, at: headerOffset + 32, count: keySize + 1), key.last == 0,
              let keyText = String(data: key.dropLast(), encoding: .utf8) else { return false }
        return keyText.contains(":https://") || keyText.contains(":http://")
    }
}
