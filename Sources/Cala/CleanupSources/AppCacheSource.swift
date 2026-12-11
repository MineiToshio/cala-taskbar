import Foundation

/// Supplies a verified offer per browser so the window can group them and exclude open browsers.
struct AppCacheSource: CleanupSource {
    let id: CleanupSourceID = .browsers
    var emptyContents: CacheSourceSupport.EmptyContents = CleanupFS.emptyContents

    func discover(_ ctx: CleanupContext) -> [CleanupRow] {
        let reserved = ctx.claimed + CacheSourceSupport.protectedDataPaths(ctx) + CacheSourceSupport.modelStoragePaths(ctx)
        let rows = CleanupBrowserCache.all.compactMap { browser -> CleanupRow? in
            guard !ctx.isCancelled() else { return nil }
            let candidates = browser.paths(cacheRoot: ctx.home + "/Library/Caches").filter {
                ctx.sameVolumeAsHome($0) && !CacheSourceSupport.overlaps($0, any: reserved)
            }.sorted()
            let (roots, identities) = CacheSourceSupport.verifiedDirectories(candidates, layout: "browser", ctx: ctx)
            guard !roots.isEmpty else { return nil }
            return CleanupRow(id: "browsers:" + browser.bundleIDs[0], source: id, title: browser.name,
                                   detail: tx("Keeps your sessions and passwords.", "No cierra sesiones ni borra contraseñas."),
                                   paths: roots, measureRoots: roots, safety: .safe, recognized: true, autoMarkable: true,
                                   requiresClosedApps: browser.bundleIDs, operation: .emptyContents(roots: roots, keep: []),
                                   identities: identities)
        }
        let closed = rows.filter { $0.appBlockReason(ctx.runningApps) == nil }
        let checked = CacheSourceSupport.checkUsage(closed, ctx)
        let byID = Dictionary(uniqueKeysWithValues: checked.map { ($0.id, $0) })
        return rows.map { byID[$0.id] ?? $0 }
    }

    func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? {
        CacheSourceSupport.measure(row, ctx)
    }

    func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult {
        var current = ctx
        current.runningApps = ctx.refreshRunningApps()
        if let reason = row.appBlockReason(current.runningApps) {
            return .init(rowID: row.id, done: false, problems: [reason])
        }
        let fresh = discover(current)
        if let reason = row.appBlockReason(ctx.refreshRunningApps()) {
            return .init(rowID: row.id, done: false, problems: [reason])
        }
        return CacheSourceSupport.perform(row, fresh: fresh, ctx: current, emptyContents: emptyContents)
    }
}

/// Browser page-cache leaves. Profile and offline storage stay outside the catalog.
private struct CleanupBrowserCache {
    let name: String
    let bundleIDs: [String]
    let caches: String
    let chromium: Bool

    static let all: [CleanupBrowserCache] = [
        CleanupBrowserCache(name: "Chrome", bundleIDs: ["com.google.Chrome"], caches: "Google/Chrome", chromium: true),
        CleanupBrowserCache(name: "Brave", bundleIDs: ["com.brave.Browser"], caches: "BraveSoftware/Brave-Browser", chromium: true),
        CleanupBrowserCache(name: "Edge", bundleIDs: ["com.microsoft.edgemac"], caches: "Microsoft Edge", chromium: true),
        CleanupBrowserCache(name: "Arc", bundleIDs: ["company.thebrowser.Browser"], caches: "Arc", chromium: true),
        CleanupBrowserCache(name: "Vivaldi", bundleIDs: ["com.vivaldi.Vivaldi"], caches: "Vivaldi", chromium: true),
        CleanupBrowserCache(name: "Opera", bundleIDs: ["com.operasoftware.Opera"], caches: "com.operasoftware.Opera", chromium: true),
        CleanupBrowserCache(name: "Chromium", bundleIDs: ["org.chromium.Chromium"], caches: "Chromium", chromium: true),
        CleanupBrowserCache(name: "Firefox", bundleIDs: ["org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly", "org.mozilla.firefoxnightly"], caches: "Firefox", chromium: false),
        // macOS may protect Safari's cache unless Cala has Full Disk Access.
        CleanupBrowserCache(name: "Safari", bundleIDs: ["com.apple.Safari"], caches: "com.apple.Safari", chromium: false),
    ]

    func paths(cacheRoot: String) -> [String] {
        let cachesPath = cacheRoot + "/" + caches
        var paths: [String] = []
        if chromium {
            // Library/Caches mirrors the browser profile hierarchy.
            let profiles = CacheSourceSupport.children(cachesPath)
            for profile in [cachesPath] + profiles.map({ cachesPath + "/" + $0 }) {
                let leaf = profile + "/Cache"
                if CacheSourceSupport.isRealDirectory(leaf) { paths.append(leaf) }
            }
        } else if caches == "Firefox" {
            let profiles = cachesPath + "/Profiles"
            for profile in CacheSourceSupport.children(profiles) {
                paths += [profiles + "/" + profile + "/cache2"].filter(CacheSourceSupport.isRealDirectory)
            }
        } else {
            paths += ["WebKitCache", "fsCachedData"].map { cachesPath + "/" + $0 }.filter(CacheSourceSupport.isRealDirectory)
        }
        return paths
    }
}
