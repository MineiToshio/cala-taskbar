import Darwin
import Foundation

/// Offers caches reported by installed development tools.
struct ToolCacheSource: CleanupSource {
    let id: CleanupSourceID = .toolCaches

    private let isAcceptableRoot: (String, String) -> Bool
    private let emptyContents: ([String], [String], CleanupContext) -> [String]

    init(
        isAcceptableRoot: @escaping (String, String) -> Bool = CleanupFS.isAcceptableRoot,
        emptyContents: @escaping ([String], [String], CleanupContext) -> [String] = CleanupFS.emptyContents
    ) {
        self.isAcceptableRoot = isAcceptableRoot
        self.emptyContents = emptyContents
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
        return checkBusyPaths(in: results.orderedRows().map { validated($0, ctx) }, ctx).map { offer in
            var row = offer
            if row.isSelectable {
                if row.measureRoots.contains(where: { CacheSourceSupport.overlaps($0, any: claimed) }) {
                    row.safety = .showOnly
                    row.operation = .none
                    row.autoMarkable = false
                } else {
                    claimed += row.measureRoots
                }
            }
            return row
        }
    }

    private func validated(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRow {
        guard let cache = Cache(rowID: row.id), cache != .maven else { return row }
        return CacheSourceSupport.validated(row, layout: cache.rawValue, ctx: ctx)
    }

    func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? {
        guard let cache = Cache(rowID: row.id), !ctx.isCancelled() else { return nil }
        var kind: CleanupEstimateKind = .exact
        switch cache {
        case .brew:
            if let path = row.paths.first, let brew = executable("brew", ctx),
               let output = query(brew, ["cleanup", "-n", "-s"], timeout: 60, environment: Self.brewEnvironment(path), ctx),
               let bytes = Self.brewReclaimableBytes(output.stdout + "\n" + output.stderr), !ctx.isCancelled() {
                return .init(bytes: bytes, kind: .reported)
            }
            kind = .upTo
        case .pnpm, .yarn, .uv:
            kind = .upTo
        default:
            break
        }
        guard !ctx.isCancelled(), !row.measureRoots.isEmpty else { return nil }
        let bytes = CleanupMeasure.exact(row.measureRoots, excluding: row.measureExcluding, isCancelled: ctx.isCancelled)
        return ctx.isCancelled() ? nil : .init(bytes: bytes, kind: kind)
    }

    func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult {
        guard row.source == id, row.isSelectable, let cache = Cache(rowID: row.id), !ctx.isCancelled() else {
            return .init(rowID: row.id, done: false)
        }
        if cache == .maven { return performMaven(row, ctx) }
        let rediscovered = discover(cache.tool, ctx).filter { $0.id == row.id }.map { validated($0, ctx) }
        if cache == .pnpm {
            // Some versions append a version to --store-dir. Check the same executable and flags before lsof.
            guard let store = rediscovered.first, store.paths == row.paths,
                  store.operation == row.operation, case let .commands(commands) = store.operation,
                  let command = commands.first, let path = store.paths.first,
                  queriedRoot(command.executable, ["store", "path"] + Self.pnpmStoreOption(path), ctx)?.path == path else {
                return .init(rowID: row.id, done: false, problems: [tx("Could not verify the approved pnpm store.", "No se pudo verificar el almacén de pnpm aprobado.")])
            }
        }
        guard let current = checkBusyPaths(in: rediscovered, ctx).first, !ctx.isCancelled() else {
            return .init(rowID: row.id, done: false, problems: [tx("The cache is no longer available.", "La caché ya no está disponible.")])
        }
        guard current.isSelectable, row.identities == current.identities, current.safety == row.safety, current.paths == row.paths,
              (cache == .npx || Self.sameAction(row.operation, current.operation)) else {
            return .init(rowID: row.id, done: false, problems: [current.blockedReason ?? tx("The cache changed. Scan again.", "La caché cambió. Vuelve a buscarla.")])
        }

        switch current.operation {
        case let .emptyContents(roots, keep):
            guard case let .emptyContents(_, approvedKeep) = row.operation else { return .init(rowID: row.id, done: false) }
            let exclusions = Set(approvedKeep + keep + row.measureExcluding + current.measureExcluding)
            var context = ctx
            context.approvedEntries = row.identities
            let problems = emptyContents(roots, exclusions.sorted(), context)
            return .init(rowID: row.id, done: problems.isEmpty, problems: problems)
        case let .commands(commands):
            guard case let .commands(approved) = row.operation else { return .init(rowID: row.id, done: false) }
            let eligible = commands.filter(approved.contains)
            guard !eligible.isEmpty else {
                return .init(rowID: row.id, done: false, problems: [tx("No approved cache entries are available.", "No hay entradas de caché aprobadas disponibles.")])
            }
            for command in eligible {
                guard !ctx.isCancelled() else { return .init(rowID: row.id, done: false) }
                let output = run(command, ctx)
                if !Self.succeeded(output) {
                    let error = output.timedOut ? tx("The operation timed out.", "Se agotó el tiempo de espera.")
                        : tx("Could not free up space.", "No se pudo liberar espacio.")
                    return .init(rowID: row.id, done: false, problems: ["\(current.title): \(error)"])
                }
            }
            return .init(rowID: row.id, done: true)
        default:
            return .init(rowID: row.id, done: false)
        }
    }

    private enum Tool: CaseIterable {
        case npm, pnpm, yarn, bun, pip, uv, cargo, go, gradle, maven, cocoapods, brew
    }

    private enum Cache: String {
        case npm, npx, pnpm, yarn, bun, pip, uv, cargo, gradle, maven, cocoapods, brew
        case goBuild = "go-build"
        case goMod = "go-mod"

        var rowID: String { "\(CleanupSourceID.toolCaches.rawValue):\(rawValue)" }

        init?(rowID: String) {
            let prefix = "\(CleanupSourceID.toolCaches.rawValue):"
            guard rowID.hasPrefix(prefix) else { return nil }
            self.init(rawValue: String(rowID.dropFirst(prefix.count)))
        }

        var tool: Tool {
            switch self {
            case .npm, .npx: return .npm
            case .pnpm: return .pnpm
            case .yarn: return .yarn
            case .bun: return .bun
            case .pip: return .pip
            case .uv: return .uv
            case .cargo: return .cargo
            case .goBuild, .goMod: return .go
            case .gradle: return .gradle
            case .maven: return .maven
            case .cocoapods: return .cocoapods
            case .brew: return .brew
            }
        }

        var title: String {
            switch self {
            case .goBuild: return tx("Go build cache", "Compilaciones de Go")
            case .goMod: return tx("Go modules", "Módulos de Go")
            case .cargo: return "Cargo"
            case .gradle: return "Gradle"
            case .maven: return "Maven"
            case .cocoapods: return "CocoaPods"
            case .brew: return "Homebrew"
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
        case .pnpm: return queriedRow(.pnpm, query: ["store", "path"], ctx)
        case .yarn: return yarnRows(ctx)
        case .bun: return queriedRow(.bun, query: ["pm", "cache"], ctx)
        case .pip: return pipRows(ctx)
        case .uv: return queriedRow(.uv, query: ["cache", "dir"], ctx)
        case .cargo: return cargoRows(ctx)
        case .go: return goRows(ctx)
        case .gradle: return gradleRows(ctx)
        case .maven: return mavenOffer(ctx).map { [$0.row] } ?? []
        case .cocoapods:
            guard let pod = executable("pod", ctx), let cache = root(ctx.home + "/Library/Caches/CocoaPods", ctx) else { return [] }
            return [commandRow(.cocoapods, cache, pod, ["cache", "clean", "--all"], timeout: 120,
                               environment: ["CP_CACHE_DIR": cache.path])]
        case .brew: return queriedRow(.brew, query: ["--cache"], ctx)
        }
    }

    private func queriedRow(
        _ cache: Cache, query arguments: [String], _ ctx: CleanupContext
    ) -> [CleanupRow] {
        guard let tool = executable(cache.rawValue, ctx), let root = queriedRoot(tool, arguments, ctx) else { return [] }
        switch cache {
        case .pnpm:
            // prune also evicts registry metadata and dlx entries from cache-dir. Use the private, empty cwd.
            let arguments = ["store", "prune", "--config.cache-dir=."] + Self.pnpmStoreOption(root.path)
            return [commandRow(cache, root, tool, arguments, timeout: 600)]
        case .uv:
            return [commandRow(cache, root, tool, ["cache", "prune", "--cache-dir", root.path], timeout: 300)]
        case .bun:
            return [commandRow(cache, root, tool, ["pm", "cache", "rm"], timeout: 120,
                               environment: ["BUN_INSTALL_CACHE_DIR": root.path])]
        case .brew:
            var info = row(.brew, [root], operation: .none, safety: .showOnly, autoMarkable: false)
            info.detail = tx("Use brew cleanup if you want. It also removes older installed versions.",
                             "Usa brew cleanup si quieres; también quita versiones antiguas instaladas")
            return [info]
        default:
            return []
        }
    }

    private static func pnpmStoreOption(_ path: String) -> [String] {
        let url = URL(fileURLWithPath: path)
        let version = url.lastPathComponent
        let versioned = version.range(of: #"^v[0-9]+$"#, options: .regularExpression) != nil
        return ["--store-dir", versioned ? url.deletingLastPathComponent().path : path]
    }

    private static func brewEnvironment(_ path: String) -> [String: String] {
        ["HOMEBREW_CACHE": path, "HOMEBREW_NO_AUTOREMOVE": "1"]
    }

    private func npmRows(_ ctx: CleanupContext) -> [CleanupRow] {
        guard let npm = executable("npm", ctx), let cache = queriedRoot(npm, ["config", "get", "cache"], ctx) else { return [] }
        var rows: [CleanupRow] = []
        if let content = childRoot("_cacache", of: cache, ctx) {
            rows.append(commandRow(.npm, content, npm, ["cache", "clean", "--force", "--cache", cache.path], timeout: 120))
        }
        if executable("npx", ctx) != nil, let content = childRoot("_npx", of: cache, ctx) {
            let keys = CacheSourceSupport.children(content.path)
            let listing = query(npm, ["cache", "npx", "ls", "--cache", cache.path], ctx)
            let listed = Set((listing?.stdout ?? "").split(whereSeparator: \.isNewline).compactMap { line -> String? in
                guard let separator = line.range(of: ": "), !line[separator.upperBound...].hasPrefix("(") else { return nil }
                return String(line[..<separator.lowerBound])
            })
            guard !keys.isEmpty, keys.allSatisfy({ $0.allSatisfy(\.isHexDigit) && listed.contains($0) }) else {
                rows.append(row(.npx, [content], operation: .none, safety: .showOnly, autoMarkable: false))
                return rows
            }
            let commands = keys.map {
                Self.command(npm, ["cache", "npx", "rm", $0, "--cache", cache.path], timeout: 120, environment: [:])
            }
            rows.append(row(.npx, [content], operation: .commands(commands), safety: .safe, autoMarkable: true))
        }
        return rows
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

    private func cargoRows(_ ctx: CleanupContext) -> [CleanupRow] {
        guard executable("cargo", ctx) != nil,
              let home = root(toolHome("CARGO_HOME", fallback: ".cargo", ctx), ctx) else { return [] }
        let caches = ["registry/cache", "registry/src"].compactMap { childRoot($0, of: home, ctx) }
        return caches.isEmpty ? [] : [directRow(.cargo, caches)]
    }

    private func goRows(_ ctx: CleanupContext) -> [CleanupRow] {
        guard let go = executable("go", ctx), let output = query(go, ["env", "GOCACHE", "GOMODCACHE"], ctx) else { return [] }
        let lines = output.stdout.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard lines.count == 2 || (lines.count == 3 && lines[2].isEmpty) else { return [] }
        var rows: [CleanupRow] = []
        if let builds = root(String(lines[0]), ctx) {
            rows.append(commandRow(.goBuild, builds, go, ["clean", "-cache"], timeout: 300, environment: ["GOCACHE": builds.path]))
        }
        if let modules = root(String(lines[1]), ctx) {
            rows.append(commandRow(.goMod, modules, go, ["clean", "-modcache"], timeout: 300, autoMarkable: false,
                                   environment: ["GOMODCACHE": modules.path]))
        }
        return rows
    }

    private func gradleRows(_ ctx: CleanupContext) -> [CleanupRow] {
        let path = toolHome("GRADLE_USER_HOME", fallback: ".gradle", ctx)
        guard let home = root(path, ctx), let cache = childRoot("caches", of: home, ctx) else { return [] }
        return [directRow(.gradle, [cache])]
    }

    private func mavenOffer(_ ctx: CleanupContext) -> (row: CleanupRow, files: [MavenArtifact])? {
        let settings = ctx.home + "/.m2/settings.xml"
        guard let configured = MavenSettings.repository(settings: settings, home: ctx.home),
              let path = Self.candidatePath(configured, ctx) else { return nil }
        let cache = Root(path: path, sameVolume: ctx.sameVolumeAsHome(path))
        let cargoHome = toolHome("CARGO_HOME", fallback: ".cargo", ctx)
        let gradleHome = toolHome("GRADLE_USER_HOME", fallback: ".gradle", ctx)
        let protected = [settings, ctx.home + "/.npmrc", cargoHome + "/bin", cargoHome + "/credentials.toml",
                         cargoHome + "/credentials", cargoHome + "/config.toml", cargoHome + "/config", gradleHome + "/gradle.properties"]
            .compactMap(Self.absolutePath)
        guard !protected.contains(where: { Self.contains(cache.path, $0) || Self.contains($0, cache.path) }) else { return nil }
        let archives = ctx.home + "/Library/Developer/Xcode/Archives"
        let acceptable = isAcceptableRoot(cache.path, ctx.home) && !CacheSourceSupport.isConfigurationPath(cache.path, ctx)
        guard acceptable, cache.sameVolume, !Self.contains(cache.path, archives), !Self.contains(archives, cache.path),
              !ctx.projects.contains(where: { Self.contains($0.repoRoot, cache.path) || Self.contains(cache.path, $0.repoRoot) }),
              let files = MavenArtifact.inventory(cache.path, ctx) else {
            var info = row(.maven, [cache], operation: .none, safety: .showOnly, autoMarkable: false)
            info.detail = tx("Could not verify that this folder contains only a Maven repository.", "No se pudo verificar que esta carpeta contenga solo un repositorio de Maven.")
            info.recognized = false
            if !acceptable {
                let fd = WorktreeCleanupCore.openNoFollow("/", path.split(separator: "/").map(String.init)[...])
                guard fd >= 0 else { return nil }
                close(fd)
                info.measureRoots = []
            }
            return (info, [])
        }
        let paths = files.map(\.path)
        var offer = row(.maven, [cache], operation: .removeItems(paths), safety: .review, autoMarkable: false)
        offer.identities = Dictionary(uniqueKeysWithValues: files.map { ($0.path, CleanupFS.Identity($0.info)) })
        offer.measureRoots = paths
        offer.warning = tx("This may remove packages you installed locally with mvn install.", "Puede eliminar paquetes que instalaste localmente con mvn install.")
        return (offer, files)
    }

    private func performMaven(_ approved: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult {
        guard let busy = ctx.busyPaths(), let current = mavenOffer(ctx), current.row.isSelectable,
              current.row.identities == approved.identities, current.row.safety == approved.safety, current.row.paths == approved.paths, current.row.operation == approved.operation,
              let root = current.row.paths.first, !busy.contains(where: { Self.contains(root, $0) }) else {
            return .init(rowID: approved.id, done: false, problems: [tx("The Maven repository changed or is in use.", "El repositorio de Maven cambió o está en uso.")])
        }
        for file in current.files {
            guard !ctx.isCancelled(), file.removeIfUnchanged(home: ctx.home) else {
                return .init(rowID: approved.id, done: false, problems: [tx("Could not delete the Maven file: ", "No se pudo borrar el archivo de Maven: ") + file.path])
            }
        }
        return .init(rowID: approved.id, done: true)
    }

    private func toolHome(_ variable: String, fallback: String, _ ctx: CleanupContext) -> String {
        guard let configured = ctx.environment.variables[variable], !configured.isEmpty else {
            return ctx.home + "/" + fallback
        }
        return configured
    }

    private func commandRow(
        _ cache: Cache, _ root: Root, _ executable: String, _ arguments: [String], timeout: TimeInterval, autoMarkable: Bool = true,
        environment: [String: String] = [:]
    ) -> CleanupRow {
        let command = Self.command(executable, arguments, timeout: timeout, environment: environment)
        return row(cache, [root], operation: .commands([command]), safety: .safe, autoMarkable: autoMarkable)
    }

    private func directRow(_ cache: Cache, _ roots: [Root], safety: CleanupSafety = .safe) -> CleanupRow {
        row(cache, roots, operation: .emptyContents(roots: roots.map(\.path), keep: []), safety: safety, autoMarkable: safety == .safe)
    }

    private func row(
        _ cache: Cache, _ roots: [Root], operation: CleanupOperation, safety: CleanupSafety, autoMarkable: Bool
    ) -> CleanupRow {
        let paths = roots.map(\.path)
        let local = roots.allSatisfy(\.sameVolume)
        let detail = cache == .maven ? tx("Local package repository.", "Repositorio local de paquetes.") : tx("Files the tool can regenerate or download again.", "Archivos que la herramienta puede volver a generar o descargar.")
        return .init(id: cache.rowID, source: id, title: cache.title, detail: detail,
                     paths: paths, measureRoots: paths, safety: local ? safety : .showOnly,
                     recognized: true, autoMarkable: local && autoMarkable,
                     blockedReason: local ? nil : tx("The cache is on another volume.", "La caché está en otro volumen."),
                     operation: local ? operation : .none, revealPath: paths.first)
    }

    private func checkBusyPaths(in rows: [CleanupRow], _ ctx: CleanupContext) -> [CleanupRow] {
        func needsUsageCheck(_ row: CleanupRow) -> Bool {
            switch row.operation {
            case .emptyContents, .removeItems: return true
            case .commands: return true
            default: return false
            }
        }
        guard rows.contains(where: needsUsageCheck) else { return rows }
        let busy = ctx.busyPaths()?.map { "/" + $0.split(separator: "/").joined(separator: "/") }
        return rows.map { row in
            guard needsUsageCheck(row), let root = row.paths.first else { return row }
            var row = row
            guard let busy else {
                row.blockedReason = tx("Could not check whether the cache is in use.", "No se pudo comprobar si la caché está en uso.")
                return row
            }
            if row.id != Cache.npx.rowID, busy.contains(where: { path in row.paths.contains { Self.contains($0, path) } }) {
                row.blockedReason = tx("The cache is in use.", "La caché está en uso.")
            } else if row.id == Cache.npx.rowID {
                let active = busy.filter { Self.contains(root, $0) }
                if active.contains(where: { Self.contains($0, root) }) {
                    row.blockedReason = tx("npx is using the cache.", "npx está usando la caché.")
                } else if !active.isEmpty {
                    guard let children = try? FileManager.default.contentsOfDirectory(atPath: root) else {
                        row.blockedReason = tx("Could not check which npx folders are in use.", "No se pudo comprobar qué carpetas de npx están en uso.")
                        return row
                    }
                    let rootDepth = root.split(separator: "/").count
                    let busyChildren = Set(active.compactMap { path in
                        path.split(separator: "/").dropFirst(rootDepth).first?.lowercased()
                    })
                    let keep = children.filter { busyChildren.contains($0.lowercased()) }.sorted().map { root + "/" + $0 }
                    row.measureExcluding = keep
                    if case let .commands(commands) = row.operation {
                        row.operation = .commands(commands.filter { !busyChildren.contains($0.arguments[3].lowercased()) })
                    }
                }
            }
            return row
        }
    }

    private static func sameAction(_ displayed: CleanupOperation, _ current: CleanupOperation) -> Bool {
        if case let .emptyContents(displayedRoots, _) = displayed,
           case let .emptyContents(currentRoots, _) = current {
            // Exclusions from both scans are kept at execution.
            return displayedRoots == currentRoots
        }
        return displayed == current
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
              !CacheSourceSupport.overlaps(path, any: CacheSourceSupport.protectedDataPaths(ctx)) else { return nil }
        return path
    }

    private func root(_ raw: String, _ ctx: CleanupContext) -> Root? {
        guard let path = Self.candidatePath(raw, ctx),
              isAcceptableRoot(path, ctx.home) else { return nil }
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

    private static func brewReclaimableBytes(_ text: String) -> Int64? {
        let pattern = #"would free approximately\s+([0-9]+(?:\.[0-9]+)?)\s*(B|[KMGT]i?B)\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let result = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let amount = Range(result.range(at: 1), in: text), let value = Double(text[amount]),
              let unit = Range(result.range(at: 2), in: text),
              let multiplier = ["B": 1.0, "K": 1024, "M": 1_048_576, "G": 1_073_741_824, "T": 1_099_511_627_776][String(text[unit].prefix(1)).uppercased()]
        else { return nil }
        return Int64(exactly: (value * multiplier).rounded(.down))
    }
}

/// A Maven repository is configurable and may actually be a checkout or a directory of user files.
/// Only regular files matching group/artifact/version/artifact-version[-classifier].{jar,pom} are candidates.
struct MavenArtifact {
    let path: String
    let info: stat

    static func inventory(_ root: String, _ ctx: CleanupContext) -> [MavenArtifact]? {
        let components = root.split(separator: "/").map(String.init)
        guard !components.contains(where: { $0.lowercased() == ".git" || $0.lowercased().hasSuffix(".xcarchive") }),
              outsideCheckout(root, home: ctx.home) else { return nil }
        let fd = WorktreeCleanupCore.openNoFollow("/", components[...])
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        var files: [MavenArtifact] = []
        guard fstat(fd, &info) == 0, owned(info), scan(fd, path: root, parts: [], device: info.st_dev, files: &files, ctx) else { return nil }
        return files.sorted { $0.path < $1.path }
    }

    static func owned(_ info: stat) -> Bool { info.st_uid == getuid() }

    private static func outsideCheckout(_ path: String, home: String) -> Bool {
        var directory = path
        var info = stat()
        while !directory.isEmpty {
            guard lstat(directory + "/.git", &info) == -1, errno == ENOENT else { return false }
            if directory == home { return true }
            guard let slash = directory.lastIndex(of: "/") else { return false }
            directory = String(directory[..<slash])
        }
        return true
    }

    private static func scan(_ fd: Int32, path: String, parts: [String], device: dev_t,
                             files: inout [MavenArtifact], _ ctx: CleanupContext) -> Bool {
        guard !ctx.isCancelled(), parts.count < 64 else { return false }
        let listing = dup(fd)
        guard listing >= 0 else { return false }
        guard let dir = fdopendir(listing) else { close(listing); return false }
        defer { closedir(dir) }
        let start = files.count
        var regular: [String: stat] = [:]
        while !ctx.isCancelled() {
            errno = 0
            guard let entry = readdir(dir) else {
                guard errno == 0 else { return false }
                break
            }
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(validatingUTF8: $0.baseAddress!.assumingMemoryBound(to: CChar.self))
            }
            guard let name else { return false }
            if name == "." || name == ".." { continue }
            guard validComponent(name), !CleanupFS.protectedCacheName(name) else { return false }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, owned(info), info.st_dev == device else { return false }
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                guard !name.lowercased().hasSuffix(".xcarchive") else { return false }
                let child = openat(fd, name, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else { return false }
                defer { close(child) }
                var opened = stat()
                guard fstat(child, &opened) == 0, owned(opened), opened.st_dev == device, opened.st_ino == info.st_ino,
                      scan(child, path: path + "/" + name, parts: parts + [name], device: device, files: &files, ctx)
                else { return false }
            case S_IFREG: regular[name] = info
            default: return false
            }
        }
        guard !ctx.isCancelled() else { return false }
        let artifacts = Set(regular.keys.filter { isArtifact($0, parts: parts) })
        for (name, info) in regular {
            if artifacts.contains(name) {
                files.append(.init(path: path + "/" + name, info: info))
            } else {
                // Metadata and checksums are evidence of layout, never deletion targets.
                let ext = (name as NSString).pathExtension
                let base = ["md5", "sha1", "sha256", "sha512"].contains(ext) ? (name as NSString).deletingPathExtension : name
                let metadata = base == "maven-metadata.xml" || (base.hasPrefix("maven-metadata-") && base.hasSuffix(".xml"))
                guard (!parts.isEmpty && metadata) || (!artifacts.isEmpty && name == "_remote.repositories") ||
                        (name != base && artifacts.contains(base)) else { return false }
            }
        }
        // Every branch, including each top-level group, must lead to at least one coordinate-matched artifact.
        return files.count > start
    }

    private static func validComponent(_ name: String) -> Bool {
        !name.hasPrefix(".") && name.utf8.allSatisfy { byte in
            (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) ||
                [43, 45, 46, 95].contains(byte)
        }
    }

    private static func isArtifact(_ name: String, parts: [String]) -> Bool {
        guard parts.count >= 3, name.hasSuffix(".jar") || name.hasSuffix(".pom") else { return false }
        let stem = name.dropLast(4)
        let coordinate = parts[parts.count - 2] + "-" + parts[parts.count - 1]
        return stem == coordinate || (stem.hasPrefix(coordinate + "-") && stem.count > coordinate.count + 1)
    }

    func removeIfUnchanged(home: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        let parent = url.deletingLastPathComponent().path
        guard Self.outsideCheckout(parent, home: home) else { return false }
        let fd = WorktreeCleanupCore.openNoFollow("/", parent.split(separator: "/").map(String.init)[...])
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var current = stat()
        let name = url.lastPathComponent
        guard fstatat(fd, name, &current, AT_SYMLINK_NOFOLLOW) == 0, Self.owned(current), current.st_mode & S_IFMT == S_IFREG,
              CleanupFS.Identity(current) == CleanupFS.Identity(info),
              current.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec,
              current.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec else { return false }
        // No recursive operation: even a last-instant directory replacement cannot have its contents removed.
        return unlinkat(fd, name, 0) == 0
    }
}

private final class MavenSettings: NSObject, XMLParserDelegate {
    private var elements: [String] = []
    private var localRepository: String?
    private var valid = true

    static func repository(settings: String, home: String) -> String? {
        let defaultPath = home + "/.m2/repository"
        let descriptor = open(settings, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return errno == ENOENT ? defaultPath : nil }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        let limit = 1_048_576
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit,
              let data = try? file.read(upToCount: limit + 1), data.count <= limit else { return nil }
        let settings = MavenSettings()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = settings
        guard parser.parse(), settings.valid else { return nil }
        guard let configured = settings.localRepository?.trimmingCharacters(in: .whitespacesAndNewlines), !configured.isEmpty else {
            return defaultPath
        }
        let path = configured.replacingOccurrences(of: "${user.home}", with: home)
        return path.contains("${") ? nil : path
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        if (elements.isEmpty && name != "settings") || elements == ["settings", "localRepository"] {
            valid = false
        }
        elements.append(name)
        if elements == ["settings", "localRepository"] {
            if localRepository != nil { valid = false }
            localRepository = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if elements == ["settings", "localRepository"] { localRepository?.append(string) }
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        if let string = String(data: data, encoding: .utf8) { self.parser(parser, foundCharacters: string) }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        elements.removeLast()
    }
}
