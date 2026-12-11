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
        return checkBusyPaths(in: results.orderedRows(), ctx)
    }

    func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? {
        guard let cache = Cache(rowID: row.id), !ctx.isCancelled() else { return nil }
        var kind: CleanupEstimateKind = .exact
        switch cache {
        case .brew:
            if let brew = executable("brew", ctx),
               let output = query(brew, ["cleanup", "-n", "-s"], timeout: 60, ctx),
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
        let rediscovered = discover(cache.tool, ctx).filter { $0.id == row.id }
        guard let current = checkBusyPaths(in: rediscovered, ctx).first, !ctx.isCancelled() else {
            return .init(rowID: row.id, done: false, problems: ["La caché ya no está disponible."])
        }
        guard current.isSelectable, current.safety == row.safety, current.paths == row.paths,
              Self.sameAction(row.operation, current.operation) else {
            return .init(rowID: row.id, done: false, problems: [current.blockedReason ?? "La caché cambió. Vuelve a buscarla."])
        }

        switch current.operation {
        case let .emptyContents(roots, keep):
            let problems = emptyContents(roots, keep, ctx)
            return .init(rowID: row.id, done: problems.isEmpty, problems: problems)
        case let .commands(commands):
            for command in commands {
                guard !ctx.isCancelled() else { return .init(rowID: row.id, done: false) }
                let output = run(command, ctx)
                if !Self.succeeded(output) {
                    let error = output.stderr.split(whereSeparator: \.isNewline).first.map(String.init)
                        ?? (output.timedOut ? "Se agotó el tiempo de espera." : "No se pudo liberar espacio.")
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
            case .goBuild: return "Compilaciones de Go"
            case .goMod: return "Módulos de Go"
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
        case .pnpm: return queriedRow(.pnpm, tool: "pnpm", query: ["store", "path"], clean: ["store", "prune"], timeout: 600, ctx)
        case .yarn: return yarnRows(ctx)
        case .bun: return queriedRow(.bun, tool: "bun", query: ["pm", "cache"], clean: ["pm", "cache", "rm"], timeout: 120, ctx)
        case .pip: return pipRows(ctx)
        case .uv: return queriedRow(.uv, tool: "uv", query: ["cache", "dir"], clean: ["cache", "prune"], timeout: 300, ctx)
        case .cargo: return cargoRows(ctx)
        case .go: return goRows(ctx)
        case .gradle: return gradleRows(ctx)
        case .maven: return mavenRows(ctx)
        case .cocoapods:
            guard let pod = executable("pod", ctx), let cache = root(ctx.home + "/Library/Caches/CocoaPods", ctx) else { return [] }
            return [commandRow(.cocoapods, cache, pod, ["cache", "clean", "--all"], timeout: 120)]
        case .brew: return queriedRow(.brew, tool: "brew", query: ["--cache"], clean: ["cleanup", "-s"], timeout: 900, ctx)
        }
    }

    private func queriedRow(
        _ cache: Cache, tool: String, query arguments: [String], clean: [String], timeout: TimeInterval, _ ctx: CleanupContext
    ) -> [CleanupRow] {
        guard let tool = executable(tool, ctx), let root = queriedRoot(tool, arguments, ctx) else { return [] }
        return [commandRow(cache, root, tool, clean, timeout: timeout)]
    }

    private func npmRows(_ ctx: CleanupContext) -> [CleanupRow] {
        guard let npm = executable("npm", ctx), let cache = queriedRoot(npm, ["config", "get", "cache"], ctx) else { return [] }
        var rows: [CleanupRow] = []
        if let content = childRoot("_cacache", of: cache, ctx) {
            rows.append(commandRow(.npm, content, npm, ["cache", "clean", "--force"], timeout: 120))
        }
        if executable("npx", ctx) != nil, let content = childRoot("_npx", of: cache, ctx) {
            rows.append(directRow(.npx, [content]))
        }
        return rows
    }

    private func yarnRows(_ ctx: CleanupContext) -> [CleanupRow] {
        guard let yarn = executable("yarn", ctx), let version = query(yarn, ["--version"], ctx),
              let first = version.stdout.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".").first,
              let major = Int(first), major >= 1 else { return [] }
        let arguments = major == 1 ? ["cache", "dir"] : ["config", "get", "cacheFolder"]
        guard let cache = queriedRoot(yarn, arguments, ctx) else { return [] }
        let clean = major == 1 ? ["cache", "clean"] : ["cache", "clean", "--mirror"]
        return [commandRow(.yarn, cache, yarn, clean, timeout: 300)]
    }

    private func pipRows(_ ctx: CleanupContext) -> [CleanupRow] {
        guard let pip = executable("pip3", ctx) ?? executable("pip", ctx),
              let output = query(pip, ["cache", "dir"], ctx),
              !(output.stdout + "\n" + output.stderr).localizedCaseInsensitiveContains("cache is disabled"),
              let cache = root(Self.pathOutput(output.stdout), ctx) else { return [] }
        return [commandRow(.pip, cache, pip, ["cache", "purge"], timeout: 120)]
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
            rows.append(commandRow(.goBuild, builds, go, ["clean", "-cache"], timeout: 300))
        }
        if let modules = root(String(lines[1]), ctx) {
            rows.append(commandRow(.goMod, modules, go, ["clean", "-modcache"], timeout: 300, autoMarkable: false))
        }
        return rows
    }

    private func gradleRows(_ ctx: CleanupContext) -> [CleanupRow] {
        let path = toolHome("GRADLE_USER_HOME", fallback: ".gradle", ctx)
        guard let home = root(path, ctx), let cache = childRoot("caches", of: home, ctx) else { return [] }
        return [directRow(.gradle, [cache])]
    }

    private func mavenRows(_ ctx: CleanupContext) -> [CleanupRow] {
        let settings = ctx.home + "/.m2/settings.xml"
        guard let path = MavenSettings.repository(settings: settings, home: ctx.home), let cache = root(path, ctx) else { return [] }
        let cargoHome = toolHome("CARGO_HOME", fallback: ".cargo", ctx)
        let gradleHome = toolHome("GRADLE_USER_HOME", fallback: ".gradle", ctx)
        let protected = [settings, ctx.home + "/.npmrc", cargoHome + "/bin", cargoHome + "/credentials.toml",
                         cargoHome + "/credentials", cargoHome + "/config.toml", cargoHome + "/config", gradleHome + "/gradle.properties"]
            .compactMap(Self.absolutePath)
        guard !protected.contains(where: { Self.contains(cache.path, $0) || Self.contains($0, cache.path) }) else { return [] }
        var row = directRow(.maven, [cache], safety: .review)
        row.warning = "Puede eliminar paquetes que instalaste localmente con mvn install."
        return [row]
    }

    private func toolHome(_ variable: String, fallback: String, _ ctx: CleanupContext) -> String {
        guard let configured = ctx.environment.variables[variable], !configured.isEmpty else {
            return ctx.home + "/" + fallback
        }
        return configured
    }

    private func commandRow(
        _ cache: Cache, _ root: Root, _ executable: String, _ arguments: [String], timeout: TimeInterval, autoMarkable: Bool = true
    ) -> CleanupRow {
        let command = Self.command(executable, arguments, timeout: timeout)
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
        let detail = cache == .maven ? "Repositorio local de paquetes." : "Archivos que la herramienta puede volver a generar o descargar."
        return .init(id: cache.rowID, source: id, title: cache.title, detail: detail,
                     paths: paths, measureRoots: paths, safety: local ? safety : .showOnly,
                     recognized: true, autoMarkable: local && autoMarkable,
                     blockedReason: local ? nil : "La caché está en otro volumen.",
                     operation: local ? operation : .none, revealPath: paths.first)
    }

    private func checkBusyPaths(in rows: [CleanupRow], _ ctx: CleanupContext) -> [CleanupRow] {
        guard rows.contains(where: { row in
            if case .emptyContents = row.operation { return true }
            return false
        }) else { return rows }
        let busy = ctx.busyPaths()?.map { "/" + $0.split(separator: "/").joined(separator: "/") }
        return rows.map { row in
            guard case let .emptyContents(roots, _) = row.operation else { return row }
            var row = row
            guard let busy else {
                row.blockedReason = "No se pudo comprobar si la caché está en uso."
                return row
            }
            if row.id == Cache.gradle.rowID, busy.contains(where: { Self.contains(roots[0], $0) }) {
                row.blockedReason = "Gradle está usando la caché."
            } else if row.id == Cache.npx.rowID {
                let root = roots[0]
                let active = busy.filter { Self.contains(root, $0) }
                if active.contains(where: { Self.contains($0, root) }) {
                    row.blockedReason = "npx está usando la caché."
                } else if !active.isEmpty {
                    guard let children = try? FileManager.default.contentsOfDirectory(atPath: root) else {
                        row.blockedReason = "No se pudo comprobar qué carpetas de npx están en uso."
                        return row
                    }
                    let rootDepth = root.split(separator: "/").count
                    let busyChildren = Set(active.compactMap { path in
                        path.split(separator: "/").dropFirst(rootDepth).first?.lowercased()
                    })
                    let keep = children.filter { busyChildren.contains($0.lowercased()) }.sorted().map { root + "/" + $0 }
                    row.measureExcluding = keep
                    row.operation = .emptyContents(roots: roots, keep: keep)
                }
            }
            return row
        }
    }

    private static func sameAction(_ displayed: CleanupOperation, _ current: CleanupOperation) -> Bool {
        if case let .emptyContents(displayedRoots, _) = displayed,
           case let .emptyContents(currentRoots, _) = current {
            // Use the fresh exclusions if a process opened or closed an npx directory.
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

    private func root(_ raw: String, _ ctx: CleanupContext) -> Root? {
        guard let path = Self.absolutePath(raw), path != "/",
              let home = Self.absolutePath(ctx.home), !Self.contains(path, home),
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

    private func query(_ executable: String, _ arguments: [String], timeout: TimeInterval = 10, _ ctx: CleanupContext) -> ToolOutput? {
        let output = run(Self.command(executable, arguments, timeout: timeout), ctx)
        return Self.succeeded(output) && !ctx.isCancelled() ? output : nil
    }

    private static func command(_ executable: String, _ arguments: [String], timeout: TimeInterval) -> ToolCommand {
        .init(executable: executable, arguments: arguments, timeout: timeout, extraEnvironment: [
            "HOMEBREW_NO_AUTO_UPDATE": "1", "HOMEBREW_NO_ENV_HINTS": "1",
            "COREPACK_ENABLE_DOWNLOAD_PROMPT": "0", "COREPACK_ENABLE_NETWORK": "0",
            "npm_config_update_notifier": "false", "PIP_DISABLE_PIP_VERSION_CHECK": "1", "PIP_NO_INPUT": "1",
            "NO_COLOR": "1", "TERM": "dumb", "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8"
        ])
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
