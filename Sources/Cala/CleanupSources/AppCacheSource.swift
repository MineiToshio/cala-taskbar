import Darwin
import Foundation

/// Supplies a verified offer per browser so the window can group them and exclude open browsers.
struct AppCacheSource: CleanupSource {
    let id: CleanupSourceID = .browsers

    func discover(_ ctx: CleanupContext) -> [CleanupRow] {
        CleanupBrowserCache.all.compactMap { discover($0, ctx) }
    }

    private func discover(_ browser: CleanupBrowserCache, _ ctx: CleanupContext) -> CleanupRow? {
        guard !ctx.isCancelled() else { return nil }
        let reserved = ctx.claimed + CacheSourceSupport.protectedDataPaths(ctx) + CacheSourceSupport.modelStoragePaths(ctx)
        var roots: [String] = []
        var identities: [String: CleanupFS.Identity] = [:]
        for root in browser.paths(home: ctx.home).sorted() where !ctx.isCancelled() {
            guard let marker = browser.profileMarker(for: root, home: ctx.home),
                  let markerID = browser.profileIdentity(marker, ctx),
                  !CacheSourceSupport.overlaps(root, any: reserved),
                  let entries = browser.inventory(root, ctx), entries.count > 1 else { continue }
            roots.append(root)
            identities.merge(entries) { first, _ in first }
            identities[marker] = markerID
        }
        guard !roots.isEmpty, !ctx.isCancelled() else { return nil }
        let row = CleanupRow(id: browser.rowID, source: id, title: browser.name,
                             detail: tx("Keeps your sessions and passwords.", "No cierra sesiones ni borra contraseñas."),
                             paths: roots, measureRoots: roots, safety: .safe, recognized: true, autoMarkable: true,
                             requiresClosedApps: browser.bundleIDs, operation: .emptyContents(roots: roots, keep: []),
                             identities: identities)
        if row.appBlockReason(ctx.runningApps) != nil { return row }
        return CacheSourceSupport.checkUsage([row], ctx).first
    }

    func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? {
        CacheSourceSupport.measure(row, ctx)
    }

    func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult {
        var current = ctx
        current.deferChecks = false
        current.runningApps = ctx.refreshRunningApps()
        if let reason = row.appBlockReason(current.runningApps) {
            return .init(rowID: row.id, done: false, problems: [reason])
        }
        guard let browser = CleanupBrowserCache.all.first(where: { $0.rowID == row.id }) else {
            return .init(rowID: row.id, done: false)
        }
        let fresh = discover(browser, current)
        return CacheSourceSupport.perform(row, fresh: fresh.map { [$0] } ?? [], ctx: current) { root in
            guard let marker = browser.profileMarker(for: root, home: ctx.home),
                  let expected = row.identities[marker] else { return false }
            return row.appBlockReason(ctx.refreshRunningApps()) == nil && browser.profileIdentity(marker, ctx) == expected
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

    func paths(home: String) -> [String] {
        let base = home + "/Library/Caches/" + caches
        var profiles = CacheSourceSupport.children(base).map { base + "/" + $0 }
        if chromium { profiles.append(base) }
        return profiles.compactMap { profile in
            let leaf = profile + (chromium ? "/Cache" : "/cache2/entries")
            let modern = leaf + "/Cache_Data"
            let root = chromium && CacheSourceSupport.isRealDirectory(modern) ? modern : leaf
            return CacheSourceSupport.isRealDirectory(root) ? root : nil
        }
    }

    func profileMarker(for root: String, home: String) -> String? {
        let base = home + "/Library/Caches/" + caches
        let suffix = chromium ? (root.hasSuffix("/Cache/Cache_Data") ? "/Cache/Cache_Data" : "/Cache") : "/cache2/entries"
        guard root.hasPrefix(base + "/"), root.hasSuffix(suffix) else { return nil }
        let profile = root.dropLast(suffix.count).dropFirst(base.count)
        return home + "/Library/Application Support/" + caches + profile + (chromium ? "/Preferences" : "/prefs.js")
    }

    func profileIdentity(_ marker: String, _ ctx: CleanupContext) -> CleanupFS.Identity? {
        guard ctx.sameVolumeAsHome(marker), let identity = CleanupFS.Identity.read(marker), identity.size > 0,
              verifiedFile(marker, identity, checks: { _ in true }) else { return nil }
        return identity
    }

    func inventory(_ root: String, _ ctx: CleanupContext) -> [String: CleanupFS.Identity]? {
        guard !CacheSourceSupport.isConfigurationPath(root, ctx) else { return nil }
        return CleanupFS.cacheInventory(root, ctx) { relative, entry in
            if chromium, relative == "index-dir" { return entry.type == S_IFDIR }
            guard entry.type == S_IFREG else { return false }
            return verifiedFile(root + "/" + relative, entry) { fd in
                chromium ? chromiumFile(relative, fd: fd, size: entry.size)
                    : firefoxFile(relative, fd: fd, size: entry.size)
            }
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
    private func chromiumFile(_ name: String, fd: Int32, size: off_t) -> Bool {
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
