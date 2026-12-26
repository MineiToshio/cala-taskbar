import Foundation

/// DerivedData can contain arbitrary local files, even inside Build.
struct XcodeSource: CleanupSource {
    let id: CleanupSourceID = .xcode
    private let xcodeBundleID = "com.apple.dt.Xcode"

    func rediscover(_ rows: [CleanupRow], _ ctx: CleanupContext) -> [CleanupRow] { discover(ctx) }

    private func candidates(_ ctx: CleanupContext) -> [String] {
        let derived = WorktreeCleanupCore.realPath(ctx.home) + "/Library/Developer/Xcode/DerivedData"
        guard !ctx.isCancelled(), CacheSourceSupport.isRealDirectory(derived), ctx.sameVolumeAsHome(derived) else { return [] }
        let shared = ["ModuleCache.noindex", "SDKStatCaches.noindex", "SymbolCache.noindex"]
        let output = ["Build", "Index.noindex", "Logs"]
        let projects = CacheSourceSupport.children(derived)
            .filter { $0.lowercased() != "sourcepackages" && !shared.contains($0) }
        let candidates = shared.map { derived + "/" + $0 }
            + projects.flatMap { project in output.map { derived + "/" + project + "/" + $0 } }
        let protected = ctx.claimed + CacheSourceSupport.protectedDataPaths(ctx) + CacheSourceSupport.modelStoragePaths(ctx)
        return candidates.filter {
            !ctx.isCancelled() && CacheSourceSupport.isRealDirectory($0) && ctx.sameVolumeAsHome($0)
                && !CacheSourceSupport.overlaps($0, any: protected)
        }.sorted()
    }

    func discover(_ ctx: CleanupContext) -> [CleanupRow] {
        let (roots, identities) = CacheSourceSupport.verifiedDirectories(candidates(ctx), layout: "xcode", ctx: ctx)
        guard !roots.isEmpty else { return [] }
        let offer = CleanupRow(id: "xcode:derived-data", source: id, title: "Xcode",
                               detail: "DerivedData",
                               warning: tx("Deletes everything in these build folders, including personal files.",
                                           "Se borrará todo en estas carpetas de compilación, incluidos los archivos personales."),
                               paths: roots, measureRoots: roots, safety: .review, recognized: true, autoMarkable: false,
                               requiresClosedApps: [xcodeBundleID], operation: .emptyContents(roots: roots, keep: []),
                               identities: identities)
        return CacheSourceSupport.checkUsage([offer], ctx)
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
        guard row.id == "xcode:derived-data", row.source == id, case let .emptyContents(roots, _) = row.operation, roots == row.paths else {
            return .init(rowID: row.id, done: false, problems: [tx("Xcode: this selection is not valid. Scan again.",
                                                                  "Xcode: esta selección no es válida. Vuelve a analizar.")])
        }
        // The scan already validated the contents. Recheck the selected roots
        // only. The descriptor walk compares every entry with its scanned inode.
        let available = Set(candidates(current))
        guard !current.isCancelled() else {
            return .init(rowID: row.id, done: false, problems: [tx("The operation was canceled.", "Se canceló la operación.")])
        }
        var fresh = row
        fresh.operation = .emptyContents(roots: roots.filter(available.contains), keep: [])
        fresh.identities = roots.reduce(into: [:]) { $0[$1] = CleanupFS.Identity.read($1) }
        return CacheSourceSupport.perform(row, fresh: [fresh], ctx: current,
                                          stopBeforeRemoval: { row.appBlockReason(ctx.refreshRunningApps()) })
    }
}
