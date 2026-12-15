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
        let candidates = results.orderedRows()
        let rows = ctx.deferToolValidation ? candidates : candidates.map { validated($0, ctx) }
        return checkBusyPaths(in: rows, ctx).filter { row in
            guard row.isSelectable || (row.id == Cache.npm.rowID && row.blockedReason != nil),
                  !row.measureRoots.contains(where: { CacheSourceSupport.overlaps($0, any: claimed) }) else { return false }
            claimed += row.measureRoots
            return true
        }
    }

    func prepareForMeasurement(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRow {
        ctx.deferToolValidation ? validated(row, ctx) : row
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
        if cache == .pnpm, let root = offer.paths.first,
           offer.identities[root + "/links"] != nil || offer.identities[root + "/projects"] != nil {
            // A global virtual store can be the live target of node_modules symlinks.
            // Only pnpm may prune it, and only after an explicit review.
            offer.safety = .review
            offer.autoMarkable = false
            offer.warning = tx("Projects may link to this shared store. Pruning it can break them until you reinstall dependencies.",
                               "Hay proyectos que pueden usar enlaces a este almacén compartido. Si lo limpias, podrían dejar de funcionar hasta que reinstales sus dependencias.")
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
        guard row.source == id, row.isSelectable, let cache = Cache(rowID: row.id), !ctx.isCancelled() else {
            return .init(rowID: row.id, done: false)
        }
        let rediscovered = discover(cache.tool, ctx).filter { $0.id == row.id }.map { validated($0, ctx) }
        if cache == .pnpm {
            // Some versions append a version to --store-dir. Check the same executable and flags before inspecting processes.
            guard let store = rediscovered.first, store.paths == row.paths,
                  store.operation == row.operation, case let .commands(commands) = store.operation,
                  let command = commands.first, let path = store.paths.first,
                  queriedRoot(command.executable, ["store", "path"] + Self.pnpmStoreOption(path), ctx)?.path == path else {
                return .init(rowID: row.id, done: false, problems: [tx("Could not verify the approved pnpm store.", "No se pudo verificar el almacén de pnpm aprobado.")])
            }
        }
        var verification = ctx
        verification.deferChecks = false
        guard let current = checkBusyPaths(in: rediscovered, verification).first, !ctx.isCancelled() else {
            return .init(rowID: row.id, done: false, problems: [tx("The cache is no longer available.", "La caché ya no está disponible.")])
        }
        if cache == .npm, row.verificationFailed {
            guard current.isSelectable, current.verificationFailed, let folder = row.dependencyFolders.first,
                  row.dependencyFolders == current.dependencyFolders, row.identities == current.identities,
                  row.paths == [folder.path], row.operation == .removeItems(row.paths),
                  let approved = row.identities[folder.path] else {
                return .init(rowID: row.id, done: false, problems: [current.blockedReason ??
                    tx("Could not verify the npm cache again. Scan again.", "No se pudo volver a verificar la caché de npm. Vuelve a analizar.")])
            }
            let bytes = CleanupMeasure.exact(row.paths, excluding: [], isCancelled: ctx.isCancelled)
            let problem = CleanupFS.deletePinnedFolder(folder, approved: approved, ctx: ctx)
            return .init(rowID: row.id, done: problem == nil, problems: [problem].compactMap { $0 },
                         freedBytes: problem == nil ? bytes : 0)
        }
        guard current.isSelectable, row.identities == current.identities, current.safety == row.safety, current.paths == row.paths,
              row.operation == current.operation, case let .commands(commands) = current.operation else {
            return .init(rowID: row.id, done: false, problems: [current.blockedReason ?? tx("The cache changed. Scan again.", "La caché cambió. Vuelve a buscarla.")])
        }

        for command in commands {
            guard !ctx.isCancelled() else { return .init(rowID: row.id, done: false) }
            if cache == .pnpm, let root = row.paths.first {
                for name in ["links", "projects"] {
                    let path = root + "/" + name
                    guard CleanupFS.Identity.read(path) == row.identities[path] else {
                        return .init(rowID: row.id, done: false, problems: [tx("The store changed. Scan again.", "El almacén cambió. Vuelve a analizar.")])
                    }
                }
            }
            // Usage probes can block. Re-pin after them, immediately before the
            // tool applies its own cache semantics (notably pnpm's shared store).
            let verified = CacheSourceSupport.validated(current, layout: cache.rawValue, ctx: ctx)
            guard verified.operation == row.operation, verified.identities == row.identities else {
                return .init(rowID: row.id, done: false, problems: [tx("The cache changed.", "La caché cambió.")])
            }
            let output = run(command, ctx)
            if !Self.succeeded(output) {
                let error = output.timedOut ? tx("The operation timed out.", "Se agotó el tiempo de espera.")
                    : tx("Could not free up space.", "No se pudo liberar espacio.")
                return .init(rowID: row.id, done: false, problems: ["\(current.title): \(error)"])
            }
        }
        // These commands do not consistently report reclaimed bytes. A directory size
        // change during the command could also include changes by a different process.
        return .init(rowID: row.id, done: true)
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
                     paths: [root.path], measureRoots: [root.path], safety: .safe, recognized: true,
                     autoMarkable: cache == .goBuild, operation: .commands([command]))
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
              ctx.sameVolumeAsHome(path), isAcceptableRoot(path, ctx.home) else { return nil }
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
        let output = run(Self.command(executable, arguments, timeout: timeout, environment: environment), ctx)
        return Self.succeeded(output) && !ctx.isCancelled() ? output : nil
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
        defer { try? FileManager.default.removeItem(atPath: cwd) }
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
