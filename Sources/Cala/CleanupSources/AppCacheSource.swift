import Foundation

/// Offers browser caches and a separate app-cache row excluded from automatic selection.
struct AppCacheSource: CleanupSource {
    let id: CleanupSourceID = .appCaches
    var emptyContents: CacheSourceSupport.EmptyContents = CleanupFS.emptyContents

    func discover(_ ctx: CleanupContext) -> [CleanupRow] {
        let cacheRoot = ctx.home + "/Library/Caches"
        let supportRoot = ctx.home + "/Library/Application Support"
        let runningIDs = Set(ctx.runningApps.compactMap { $0.bundleID?.lowercased() })
        let protected = CacheSourceSupport.protectedDataPaths(ctx) + CacheSourceSupport.modelStoragePaths(ctx)
        var rows: [CleanupRow] = []
        for browser in CleanupBrowserCache.all where !ctx.isCancelled() {
            let paths = browser.paths(cacheRoot: cacheRoot, supportRoot: supportRoot).filter {
                !CacheSourceSupport.overlaps($0, any: ctx.claimed + protected)
            }
            guard !paths.isEmpty else { continue }
            let running = browser.bundleIDs.contains { prefix in
                runningIDs.contains { $0 == prefix.lowercased() || (browser.caches == "Firefox" && $0.hasPrefix("org.mozilla.firefox")) }
            }
            let blockedReason = running
                ? calendarText("Close \(browser.name) before clearing its cache.", "Cierra \(browser.name) antes de vaciar su caché.")
                : nil
            let cachePaths = paths.filter { !CacheSourceSupport.isConfigurationPath($0, ctx) }
            let informational = paths.filter { !cachePaths.contains($0) }
            if !informational.isEmpty {
                rows.append(.init(id: "browsers:support:" + browser.bundleIDs[0], source: .browsers,
                                  title: browser.name, detail: calendarText("Browser profile data.", "Datos del perfil del navegador."),
                                  paths: informational, measureRoots: informational, safety: .showOnly,
                                  recognized: true, autoMarkable: false, operation: .none, revealPath: informational.first))
            }
            guard !cachePaths.isEmpty else { continue }
            let sameVolume = cachePaths.allSatisfy(ctx.sameVolumeAsHome)
            let offer = CleanupRow(id: "browsers:" + browser.bundleIDs[0], source: .browsers,
                              title: calendarText("\(browser.name) — page cache", "\(browser.name) — caché de páginas"),
                              detail: calendarText("Images, videos and files that help pages load faster.",
                                                   "Imágenes, videos y archivos que ayudan a cargar las páginas más rápido."),
                              paths: cachePaths, measureRoots: cachePaths, safety: sameVolume ? .safe : .showOnly,
                              recognized: true, autoMarkable: sameVolume, requiresClosedApps: browser.bundleIDs,
                              blockedReason: sameVolume ? blockedReason : CacheSourceSupport.otherVolume,
                              operation: sameVolume ? .emptyContents(roots: cachePaths, keep: []) : .none,
                              revealPath: cachePaths.first)
            rows.append(CacheSourceSupport.validated(offer, layout: "browser", ctx: ctx))
        }

        // Reserve browser folders even when a running browser blocks its cache.
        let reserved = ctx.claimed + protected + CleanupBrowserCache.all.map { cacheRoot + "/" + $0.caches }
        let runningNames = Set(ctx.runningApps.flatMap { [$0.name, $0.executableName].compactMap { $0?.lowercased() } })
        let ownID = ctx.ownBundleID?.lowercased()

        for name in CacheSourceSupport.children(cacheRoot) where !ctx.isCancelled() {
            let key = name.lowercased()
            let path = cacheRoot + "/" + name
            guard !key.hasPrefix("com.apple."), !Self.matches(key, bundleID: ownID),
                  !CacheSourceSupport.overlaps(path, any: reserved),
                  CacheSourceSupport.isRealDirectory(path),
                  FileManager.default.isReadableFile(atPath: path) else { continue }
            guard !runningNames.contains(key), !runningIDs.contains(where: { Self.matches(key, bundleID: $0) }) else {
                continue
            }
            var offer = CleanupRow(id: "appCaches:" + name, source: .appCaches, title: name,
                                   detail: calendarText("Cala doesn't recognize this folder.", "Cala no reconoce esta carpeta."),
                                   paths: [path], measureRoots: [path], safety: .showOnly, recognized: false,
                                   autoMarkable: false, operation: .none, revealPath: path)
            if let tool = XDGCacheSource.cacheNames[key], ctx.sameVolumeAsHome(path) {
                offer.title = tool
                offer.safety = .review
                offer.recognized = true
                offer.operation = .emptyContents(roots: [path], keep: [])
                offer.detail = calendarText("Downloaded cache files.", "Archivos descargados en caché.")
                offer = CacheSourceSupport.validated(offer, layout: key, ctx: ctx)
            }
            rows.append(offer)
        }
        return CacheSourceSupport.checkUsage(rows, ctx)
    }

    func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? {
        CacheSourceSupport.measure(row, ctx)
    }

    func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult {
        CacheSourceSupport.perform(row, fresh: discover(ctx), ctx: ctx, emptyContents: emptyContents)
    }

    private static func matches(_ name: String, bundleID: String?) -> Bool {
        guard let bundleID, !bundleID.isEmpty else { return false }
        return name == bundleID || name.hasPrefix(bundleID + ".")
    }
}

/// Port of the page-cache catalog. Chromium profile roots require a Preferences file.
private struct CleanupBrowserCache {
    let name: String
    let bundleIDs: [String]
    let caches: String
    let support: String?

    static let all: [CleanupBrowserCache] = [
        CleanupBrowserCache(name: "Chrome", bundleIDs: ["com.google.Chrome"], caches: "Google/Chrome", support: "Google/Chrome"),
        CleanupBrowserCache(name: "Brave", bundleIDs: ["com.brave.Browser"], caches: "BraveSoftware/Brave-Browser", support: "BraveSoftware/Brave-Browser"),
        CleanupBrowserCache(name: "Edge", bundleIDs: ["com.microsoft.edgemac"], caches: "Microsoft Edge", support: "Microsoft Edge"),
        CleanupBrowserCache(name: "Arc", bundleIDs: ["company.thebrowser.Browser"], caches: "Arc", support: "Arc/User Data"),
        CleanupBrowserCache(name: "Vivaldi", bundleIDs: ["com.vivaldi.Vivaldi"], caches: "Vivaldi", support: "Vivaldi"),
        CleanupBrowserCache(name: "Opera", bundleIDs: ["com.operasoftware.Opera"], caches: "com.operasoftware.Opera", support: "com.operasoftware.Opera"),
        CleanupBrowserCache(name: "Chromium", bundleIDs: ["org.chromium.Chromium"], caches: "Chromium", support: "Chromium"),
        CleanupBrowserCache(name: "Firefox", bundleIDs: ["org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly", "org.mozilla.firefoxnightly"], caches: "Firefox", support: nil),
        // macOS may protect Safari's cache unless Cala has Full Disk Access.
        CleanupBrowserCache(name: "Safari", bundleIDs: ["com.apple.Safari"], caches: "com.apple.Safari", support: nil),
    ]

    static let profileCaches = ["Cache", "Code Cache", "GPUCache", "DawnGraphiteCache", "DawnWebGPUCache",
                                "Service Worker/ScriptCache"]
    static let topCaches = ["GrShaderCache", "ShaderCache", "GraphiteDawnCache", "component_crx_cache"]

    func paths(cacheRoot: String, supportRoot: String) -> [String] {
        let fm = FileManager.default
        let cachesPath = cacheRoot + "/" + caches
        var paths: [String] = []
        if support != nil {
            // Profiles under Library/Caches do not carry Preferences. Select cache leaves there
            // too, so a Service Worker store cannot be reached by emptying a profile ancestor.
            let profiles = CacheSourceSupport.children(cachesPath)
            paths += Self.topCaches.map { cachesPath + "/" + $0 }.filter(CacheSourceSupport.isRealDirectory)
            for profile in profiles {
                paths += Self.profileCaches.map { cachesPath + "/" + profile + "/" + $0 }.filter(CacheSourceSupport.isRealDirectory)
            }
        } else if caches == "Firefox" {
            let profiles = cachesPath + "/Profiles"
            for profile in CacheSourceSupport.children(profiles) {
                paths += ["cache2", "startupCache"].map { profiles + "/" + profile + "/" + $0 }.filter(CacheSourceSupport.isRealDirectory)
            }
        } else {
            paths += ["WebKitCache", "fsCachedData"].map { cachesPath + "/" + $0 }.filter(CacheSourceSupport.isRealDirectory)
        }
        guard let support else { return paths }
        let root = supportRoot + "/" + support
        paths += Self.topCaches.map { root + "/" + $0 }.filter(CacheSourceSupport.isRealDirectory)
        for profile in CacheSourceSupport.children(root) {
            let dir = root + "/" + profile
            guard CacheSourceSupport.isRealDirectory(dir),
                  let preferences = try? fm.attributesOfItem(atPath: dir + "/Preferences"),
                  preferences[.type] as? FileAttributeType == .typeRegular else { continue }
            paths += Self.profileCaches.map { dir + "/" + $0 }.filter(CacheSourceSupport.isRealDirectory)
        }
        return paths
    }
}
