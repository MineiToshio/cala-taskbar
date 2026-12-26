import CryptoKit
import Darwin
import Foundation

/// Offers caches reported by installed development tools.
struct ToolCacheSource: CleanupSource {
    let id: CleanupSourceID = .toolCaches

    private let isAcceptableRoot: (String, String) -> Bool
    init(isAcceptableRoot: @escaping (String, String) -> Bool = CleanupFS.isAcceptableRoot) {
        self.isAcceptableRoot = isAcceptableRoot
    }

    func discover(_ ctx: CleanupContext) -> [CleanupRow] {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 4
        let results = DiscoveryResults()
        for tool in Tool.allCases {
            queue.addOperation {
                results.store(discover(tool, ctx), for: tool)
            }
        }
        queue.waitUntilAllOperationsAreFinished()
        guard !ctx.isCancelled() else { return [] }
        var claimed = ctx.claimed
        let candidates = results.orderedRows().compactMap { preview($0, ctx) }
        let rows = ctx.deferToolValidation ? candidates : candidates.map { validated($0, ctx) }
        return checkBusyPaths(in: rows, ctx).filter { row in
            guard row.isSelectable || (row.id == Cache.npm.rowID && row.blockedReason != nil),
                  !row.measureRoots.contains(where: { CacheSourceSupport.overlaps($0, any: claimed) }) else { return false }
            claimed += row.measureRoots
            return true
        }.map(restrictSharedStore)
    }

    func rediscover(_ rows: [CleanupRow], _ ctx: CleanupContext) -> [CleanupRow] {
        var deferred = ctx
        deferred.deferToolValidation = true
        return rows.compactMap { row in
            guard let cache = Cache(rowID: row.id) else { return nil }
            return discover(cache.tool, deferred).first { $0.id == row.id }.flatMap { preview($0, deferred) }
        }
    }

    private func preview(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRow? {
        guard ctx.deferChecks, ctx.previewCache != nil else { return row }
        guard let path = row.paths.first, !CacheSourceSupport.isConfigurationPath(path, ctx),
              let identity = CleanupFS.previewCacheRoot(path, home: ctx.home) else { return nil }
        var offer = row
        offer.identities = [path: identity]
        offer.needsCacheInventory = true
        return offer
    }

    private func restrictSharedStore(_ row: CleanupRow) -> CleanupRow {
        guard row.id == Cache.pnpm.rowID || row.id == Cache.uv.rowID else { return row }
        var blocked = row
        blocked.blockedReason = Self.sharedStore
        blocked.warning = Self.sharedStore
        blocked.operation = .none
        return blocked
    }

    func prepareForMeasurement(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRow {
        if row.needsCacheInventory {
            var checked = restrictSharedStore(validated(row, ctx))
            checked.needsCacheInventory = false
            return checked
        }
        return ctx.deferToolValidation ? restrictSharedStore(validated(row, ctx)) : row
    }

    private func validated(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRow {
        guard let cache = Cache(rowID: row.id) else { return row }
        var offer = CacheSourceSupport.validated(row, layout: cache.rawValue, ctx: ctx)
        if cache == .npm && offer.operation == .none {
            // An unfamiliar layout forbids npm clean. A physically verified, user-owned
            // _cacache can still be deleted, without touching its siblings or link targets.
            if let path = row.paths.first, row.paths == [path], path.hasSuffix("/_cacache"),
               !CacheSourceSupport.isConfigurationPath(path, ctx),
               access((path as NSString).deletingLastPathComponent, W_OK | X_OK) == 0,
               let entries = CleanupFS.cacheInventory(path, ctx, accepts: { relative, entry in
                   [S_IFDIR, S_IFREG, S_IFLNK].contains(entry.type) && CacheSourceSupport.acceptsNpmEntry(relative)
               }), let identity = WorktreeDirectoryID.read(path),
               let inventory = WorktreeCleanupCore.pinnedInventory(path, isCancelled: ctx.isCancelled),
               WorktreeDirectoryID.read(path) == identity {
                offer.safety = .review
                offer.warning = tx("Could not verify the cache format.", "No se pudo verificar el formato de la caché.")
                offer.verificationFailed = true
                offer.operation = .removeItems([path])
                offer.identities = entries
                offer.dependencyFolders = [.init(path: path, kind: "_cacache", identity: identity, pinnedInventory: inventory)]
                return offer
            }
            offer.blockedReason = tx("Some npm files cannot be verified or belong to another user.",
                                     "Algunos archivos de npm no se pueden verificar o pertenecen a otro usuario.")
        }
        return offer
    }

    func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? {
        guard let cache = Cache(rowID: row.id) else { return nil }
        if ctx.deferChecks, [.pnpm, .yarn, .pip, .uv].contains(cache), !row.identities.isEmpty {
            return .init(bytes: row.identities.values.reduce(0) { $0 + $1.allocatedBytes }, kind: .upTo)
        }
        guard var estimate = CacheSourceSupport.measure(row, ctx) else { return nil }
        if [.pnpm, .yarn, .pip, .uv].contains(cache) { estimate.kind = .upTo }
        return estimate
    }

    func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult {
        if let reason = row.blockedReason { return .init(rowID: row.id, done: false, problems: [reason]) }
        guard row.source == id, row.isSelectable, let cache = Cache(rowID: row.id), !ctx.isCancelled() else {
            return .init(rowID: row.id, done: false)
        }
        guard !row.needsCacheInventory else { return CacheSourceSupport.changedInventory(row) }
        let rediscovered = discover(cache.tool, ctx).filter { $0.id == row.id }
        guard cache != .pnpm, cache != .uv else {
            return .init(rowID: row.id, done: false, problems: [Self.sharedStore])
        }
        var verification = ctx
        verification.deferChecks = false
        guard let fresh = rediscovered.first,
              let current = checkBusyPaths(in: [validated(fresh, verification)], verification).first,
              !ctx.isCancelled() else {
            return .init(rowID: row.id, done: false, problems: [tx("The cache is no longer available.", "La caché ya no está disponible.")])
        }
        guard current.paths == row.paths, row.paths.allSatisfy({ path in
            row.identities[path] != nil && CleanupFS.Identity.read(path) == row.identities[path]
        }) else {
            return .init(rowID: row.id, done: false, problems: [tx("The cache changed.", "La caché cambió.")])
        }
        if cache == .npm, current.verificationFailed, !row.verificationFailed {
            let changed = tx("npm: the cache format changed since the scan. It was kept.",
                             "npm: el formato de la caché cambió desde el análisis, no se borró.")
            return .init(rowID: row.id, done: false, problems: [changed], deletionWasBlocked: true)
        }
        if cache == .npm, row.verificationFailed {
            guard current.isSelectable, let folder = row.dependencyFolders.first,
                  let approvedInventory = folder.pinnedInventory,
                  let currentInventory = current.dependencyFolders.first?.pinnedInventory,
                  approvedInventory.covers(currentInventory),
                  row.paths == [folder.path], row.operation == .removeItems(row.paths),
                  let approved = row.identities[folder.path] else {
                return .init(rowID: row.id, done: false, problems: [current.blockedReason ??
                    tx("npm: the cache changed since the scan. It was kept.", "npm: la caché cambió desde el análisis, no se borró.")],
                    deletionWasBlocked: true)
            }
            var bytes: Int64 = 0
            let progress = CleanupFS.FileProgress(total: approvedInventory.fileCount, bytes: row.estimate?.bytes, report: ctx.deletionProgress)
            let problem = CleanupFS.deletePinnedFolder(folder, approved: approved, ctx: ctx, validate: {
                CleanupFS.isAcceptableRoot(folder.path, home: ctx.home) && !CacheSourceSupport.isConfigurationPath(folder.path, ctx)
            }, recordDeletedBytes: { bytes += $0; progress.recovered($0) }, willDelete: progress.start, didUnlink: { if !$0 { progress.removed() } })
            progress.finish()
            return .init(rowID: row.id, done: problem == nil, problems: [problem].compactMap { $0.map { "npm · " + $0 } }, freedBytes: bytes)
        }
        guard current.isSelectable, current.safety == row.safety,
              row.operation == current.operation, case let .commands(commands) = current.operation else {
            return .init(rowID: row.id, done: false, problems: [current.blockedReason ?? tx("The cache changed. Scan again.", "La caché cambió. Vuelve a buscarla.")])
        }

        // Keep the scanned entries as the unlink authority. The layout and the root were verified again above, so
        // whatever is new or changed inside is kept by itself.
        guard !commands.isEmpty else { return CacheSourceSupport.changedInventory(row) }
        var approved = row, checked = current
        approved.operation = .emptyContents(roots: row.paths, keep: [])
        checked.operation = approved.operation
        return CacheSourceSupport.perform(approved, fresh: [checked], ctx: ctx)
    }

    static var sharedStore: String {
        tx("Your projects share these files, so Cala can’t delete them safely.",
           "Tus proyectos comparten estos archivos, así que Cala no puede borrarlos sin riesgo.")
    }

    private enum Tool: CaseIterable {
        case npm, pnpm, yarn, bun, pip, uv, go, cocoapods
    }

    private enum Cache: String {
        case npm, pnpm, yarn, bun, pip, uv, cocoapods
        case goBuild = "go-build"

        var rowID: String { "\(CleanupSourceID.toolCaches.rawValue):\(rawValue)" }

        init?(rowID: String) {
            let prefix = "\(CleanupSourceID.toolCaches.rawValue):"
            guard rowID.hasPrefix(prefix) else { return nil }
            self.init(rawValue: String(rowID.dropFirst(prefix.count)))
        }

        var tool: Tool {
            switch self {
            case .npm: return .npm
            case .pnpm: return .pnpm
            case .yarn: return .yarn
            case .bun: return .bun
            case .pip: return .pip
            case .uv: return .uv
            case .goBuild: return .go
            case .cocoapods: return .cocoapods
            }
        }

        var title: String {
            switch self {
            case .goBuild: return "Go"
            case .yarn: return "Yarn"
            case .bun: return "Bun"
            case .cocoapods: return "CocoaPods"
            default: return rawValue
            }
        }
    }

    private struct Root {
        let path: String
        let sameVolume: Bool
    }

    private final class DiscoveryResults: @unchecked Sendable {
        private let lock = NSLock()
        private var rows: [Tool: [CleanupRow]] = [:]

        func store(_ result: [CleanupRow], for tool: Tool) {
            lock.withLock { rows[tool] = result }
        }

        func orderedRows() -> [CleanupRow] {
            lock.withLock { Tool.allCases.flatMap { rows[$0] ?? [] } }
        }
    }

    private func discover(_ tool: Tool, _ ctx: CleanupContext) -> [CleanupRow] {
        guard !ctx.isCancelled() else { return [] }
        switch tool {
        case .npm: return npmRows(ctx)
        case .pnpm: return pnpmRows(ctx)
        case .yarn: return yarnRows(ctx)
        case .bun: return queriedRow(.bun, query: ["pm", "cache"], ctx)
        case .pip: return pipRows(ctx)
        case .uv: return queriedRow(.uv, query: ["cache", "dir"], ctx)
        case .go: return goRows(ctx)
        case .cocoapods:
            guard let pod = executable("pod", ctx), let cache = root(ctx.home + "/Library/Caches/CocoaPods", ctx) else { return [] }
            return [commandRow(.cocoapods, cache, pod, ["cache", "clean", "--all"], timeout: 120,
                               environment: ["CP_CACHE_DIR": cache.path])]
        }
    }

    private func queriedRow(
        _ cache: Cache, query arguments: [String], _ ctx: CleanupContext
    ) -> [CleanupRow] {
        guard let tool = executable(cache.rawValue, ctx), let root = queriedRoot(tool, arguments, ctx) else { return [] }
        switch cache {
        case .uv:
            return [commandRow(cache, root, tool, ["cache", "prune", "--cache-dir", root.path], timeout: 300)]
        case .bun:
            return [commandRow(cache, root, tool, ["pm", "cache", "rm"], timeout: 120,
                               environment: ["BUN_INSTALL_CACHE_DIR": root.path])]
        default:
            return []
        }
    }

    private func pnpmRows(_ ctx: CleanupContext) -> [CleanupRow] {
        guard let tool = executable("pnpm", ctx), let output = query(tool, ["store", "path"], ctx) else { return [] }
        let reported = Self.pathOutput(output.stdout)
        var store = root(reported, ctx)
        // A private temporary cwd can make pnpm report a missing per-volume store.
        // Ask the CLI to resolve its normal macOS base, and verify that exact path again before prune.
        if store == nil, reported.contains("/.pnpm-store/"), !WorktreeCleanupCore.pathExists(reported) {
            let base = ctx.home + "/Library/pnpm/store"
            guard CacheSourceSupport.isRealDirectory(base),
                  let candidate = queriedRoot(tool, ["store", "path", "--store-dir", base], ctx),
                  (candidate.path as NSString).deletingLastPathComponent == base,
                  CacheSourceSupport.isRealDirectory(candidate.path + "/files") else { return [] }
            store = candidate
        }
        guard let store else { return [] }
        // Keep registry metadata and dlx cleanup scoped to the private, empty cwd.
        let arguments = ["store", "prune", "--config.cache-dir=."] + Self.pnpmStoreOption(store.path)
        return [commandRow(.pnpm, store, tool, arguments, timeout: 600)]
    }

    private static func pnpmStoreOption(_ path: String) -> [String] {
        let url = URL(fileURLWithPath: path)
        let version = url.lastPathComponent
        let versioned = version.range(of: #"^v[0-9]+$"#, options: .regularExpression) != nil
        return ["--store-dir", versioned ? url.deletingLastPathComponent().path : path]
    }

    private func npmRows(_ ctx: CleanupContext) -> [CleanupRow] {
        guard let npm = executable("npm", ctx), let cache = queriedRoot(npm, ["config", "get", "cache"], ctx),
              let content = childRoot("_cacache", of: cache, ctx) else { return [] }
        return [commandRow(.npm, content, npm, ["cache", "clean", "--force", "--cache", cache.path], timeout: 120)]
    }

    private func yarnRows(_ ctx: CleanupContext) -> [CleanupRow] {
        guard let yarn = executable("yarn", ctx), let version = query(yarn, ["--version"], ctx),
              let first = version.stdout.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".").first,
              let major = Int(first), major >= 1 else { return [] }
        let arguments = major == 1 ? ["cache", "dir"] : ["config", "get", "cacheFolder"]
        guard let cache = queriedRoot(yarn, arguments, ctx) else { return [] }
        if major == 1 {
            // Classic removes the entire --cache-folder, even though cache dir reports its versioned child.
            return [commandRow(.yarn, cache, yarn, ["cache", "clean", "--cache-folder", cache.path], timeout: 300)]
        }
        return [commandRow(.yarn, cache, yarn, ["cache", "clean"], timeout: 300, environment: [
            "YARN_CACHE_FOLDER": cache.path, "YARN_ENABLE_GLOBAL_CACHE": "false", "YARN_ENABLE_MIRROR": "false"
        ])]
    }

    private func pipRows(_ ctx: CleanupContext) -> [CleanupRow] {
        guard let pip = executable("pip3", ctx) ?? executable("pip", ctx),
              let output = query(pip, ["cache", "dir"], ctx),
              !(output.stdout + "\n" + output.stderr).localizedCaseInsensitiveContains("cache is disabled"),
              let cache = root(Self.pathOutput(output.stdout), ctx) else { return [] }
        return [commandRow(.pip, cache, pip, ["cache", "purge", "--cache-dir", cache.path], timeout: 120)]
    }

    private func goRows(_ ctx: CleanupContext) -> [CleanupRow] {
        guard let go = executable("go", ctx), let build = queriedRoot(go, ["env", "GOCACHE"], ctx) else { return [] }
        return [commandRow(.goBuild, build, go, ["clean", "-cache"], timeout: 300, environment: ["GOCACHE": build.path])]
    }

    private func commandRow(
        _ cache: Cache, _ root: Root, _ executable: String, _ arguments: [String], timeout: TimeInterval,
        environment: [String: String] = [:]
    ) -> CleanupRow {
        let command = Self.command(executable, arguments, timeout: timeout, environment: environment)
        return .init(id: cache.rowID, source: id, title: cache.title, detail: "",
                     warning: tx("All files in this cache will be deleted, including local changes.",
                                 "Se borrarán todos los archivos de esta caché, incluidos los cambios locales."),
                     paths: [root.path], measureRoots: [root.path], safety: .review, recognized: true,
                     autoMarkable: false, operation: .commands([command]))
    }

    private func checkBusyPaths(in rows: [CleanupRow], _ ctx: CleanupContext) -> [CleanupRow] {
        CacheSourceSupport.checkUsage(rows, ctx)
    }

    private static func contains(_ root: String, _ path: String) -> Bool {
        let root = root.lowercased()
        let path = path.lowercased()
        return path == root || path.hasPrefix(root + "/")
    }

    private static func absolutePath(_ raw: String) -> String? {
        guard raw.hasPrefix("/"), !raw.contains("\0"), !raw.contains(where: \.isNewline) else { return nil }
        let components = raw.split(separator: "/")
        guard !components.contains("."), !components.contains("..") else { return nil }
        return "/" + components.joined(separator: "/")
    }

    private static func candidatePath(_ raw: String, _ ctx: CleanupContext) -> String? {
        guard let path = Self.absolutePath(raw), path != "/",
              let home = Self.absolutePath(ctx.home), !Self.contains(path, home),
              !CacheSourceSupport.overlaps(path, any: CacheSourceSupport.protectedDataPaths(ctx) + CacheSourceSupport.modelStoragePaths(ctx) + ctx.claimed) else { return nil }
        return path
    }

    private func root(_ raw: String, _ ctx: CleanupContext) -> Root? {
        guard let path = Self.candidatePath(raw, ctx),
              ctx.sameVolumeAsHome(path) else { return nil }
        if ctx.previewCache != nil, ctx.deferChecks || ctx.deferToolValidation {
            guard CleanupFS.previewCacheRoot(path, home: ctx.home) != nil else { return nil }
        } else if !isAcceptableRoot(path, ctx.home) { return nil }
        return .init(path: path, sameVolume: ctx.sameVolumeAsHome(path))
    }

    private func childRoot(_ component: String, of parent: Root, _ ctx: CleanupContext) -> Root? {
        guard let child = root(parent.path + "/" + component, ctx) else { return nil }
        return .init(path: child.path, sameVolume: parent.sameVolume && child.sameVolume)
    }

    private func queriedRoot(_ executable: String, _ arguments: [String], _ ctx: CleanupContext) -> Root? {
        guard let output = query(executable, arguments, ctx) else { return nil }
        return root(Self.pathOutput(output.stdout), ctx)
    }

    private static func pathOutput(_ stdout: String) -> String {
        stdout.trimmingCharacters(in: .newlines)
    }

    private func executable(_ name: String, _ ctx: CleanupContext) -> String? {
        guard let located = ctx.tools.executable(name), let path = Self.absolutePath(located), path != "/",
              ctx.tools.developerToolsInstalled || !Self.contains("/usr/bin", path) else { return nil }
        return path
    }

    private func query(_ executable: String, _ arguments: [String], timeout: TimeInterval = 10,
                       environment: [String: String] = [:], _ ctx: CleanupContext) -> ToolOutput? {
        let cache = ctx.deferChecks ? ctx.previewCache : nil
        let key = ([executable] + arguments).joined(separator: "\0")
        let settings = ctx.environment.variables.filter { name, _ in
            let key = name.lowercased()
            return ["home", "path", "xdg_", "npm", "pnpm", "yarn", "bun", "pip", "uv_", "go", "corepack"]
                .contains { key.hasPrefix($0) }
        }
        let environmentText = settings.sorted(by: { $0.key < $1.key }).map { $0.key + "=" + $0.value }.joined(separator: "\0")
        let environmentKey = SHA256.hash(data: Data(environmentText.utf8)).map { String(format: "%02x", $0) }.joined()
        let config = [".npmrc", ".yarnrc", ".yarnrc.yml", ".config/pnpm/rc", ".config/pip/pip.conf",
                      ".pip/pip.conf", "Library/Application Support/pip/pip.conf", ".config/uv/uv.toml",
                      ".config/go/env", ".bunfig.toml", "bunfig.toml"].map { ctx.home + "/" + $0 }
        let paths = config + [executable, WorktreeCleanupCore.realPath(executable), "/etc/npmrc", "/etc/pip.conf"]
            + settings.values.filter { $0.hasPrefix("/") && !$0.contains(":") }
        func inputs() -> [String: CleanupPreviewCache.Version] {
            var result: [String: CleanupPreviewCache.Version] = [:]
            for path in paths {
                if let version = CleanupPreviewCache.Version.read(path) { result[path] = version }
            }
            return result
        }
        let versions = cache == nil ? [:] : inputs()
        if let hit = cache?.tool(key), hit.environmentKey == environmentKey, hit.inputs == versions,
           Date().timeIntervalSince(hit.checked) < CleanupLimits.rescanAfter {
            return hit.status == 0
                ? .init(status: 0, stdout: hit.stdout, stderr: hit.cacheDisabled ? "cache is disabled" : "", timedOut: false, launchFailed: false)
                : nil
        }
        let output = run(Self.command(executable, arguments, timeout: timeout, environment: environment), ctx)
        guard !ctx.isCancelled() else { return nil }
        let success = Self.succeeded(output)
        if let cache, !output.launchFailed, !output.timedOut, versions == inputs() {
            let disabled = (output.stdout + "\n" + output.stderr).localizedCaseInsensitiveContains("cache is disabled")
            cache.storeTool(.init(inputs: versions, environmentKey: environmentKey, stdout: success ? output.stdout : "",
                                  status: output.status, cacheDisabled: disabled, checked: Date()), key: key)
        }
        return success ? output : nil
    }

    private static func command(_ executable: String, _ arguments: [String], timeout: TimeInterval,
                                environment: [String: String]) -> ToolCommand {
        .init(executable: executable, arguments: arguments, timeout: timeout, extraEnvironment: [
            "HOMEBREW_NO_AUTO_UPDATE": "1", "HOMEBREW_NO_ENV_HINTS": "1",
            "COREPACK_ENABLE_DOWNLOAD_PROMPT": "0", "COREPACK_ENABLE_NETWORK": "0",
            "npm_config_update_notifier": "false", "PIP_DISABLE_PIP_VERSION_CHECK": "1", "PIP_NO_INPUT": "1",
            "NO_COLOR": "1", "TERM": "dumb", "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8"
        ].merging(environment) { _, pinned in pinned })
    }

    private func run(_ command: ToolCommand, _ ctx: CleanupContext) -> ToolOutput {
        // Keep every invocation in an empty private directory, away from project configuration.
        let prefix = FileManager.default.temporaryDirectory.appendingPathComponent("cala-tools-\(getuid())-XXXXXX").path
        var template = Array(prefix.utf8CString)
        guard !ctx.isCancelled(), mkdtemp(&template) != nil else {
            return .init(status: -1, stdout: "", stderr: "", timedOut: false, launchFailed: true)
        }
        let cwd = String(cString: template)
        let identity = WorktreeDirectoryID.read(cwd)
        defer { if let identity, WorktreeDirectoryID.read(cwd) == identity { _ = rmdir(cwd) } }
        var environment = ctx.environment.processEnvironment(base: ProcessInfo.processInfo.environment)
        environment["HOME"] = ctx.home
        environment["PWD"] = cwd
        if command.extraEnvironment["BUN_INSTALL_CACHE_DIR"] != nil {
            // Older Bun versions also purge bunx packages from the temporary directory.
            environment["TMPDIR"] = cwd
        }
        environment.merge(command.extraEnvironment) { _, fixed in fixed }
        return ctx.runner.run(command, environment: environment, cwd: cwd, isCancelled: ctx.isCancelled)
    }

    private static func succeeded(_ output: ToolOutput) -> Bool {
        output.status == 0 && !output.timedOut && !output.launchFailed
    }
}
