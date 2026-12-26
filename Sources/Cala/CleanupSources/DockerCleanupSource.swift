import Darwin
import Foundation

/// Offers Docker cleanup only with a running daemon in a local context.
struct DockerCleanupSource: CleanupSource {
    let id: CleanupSourceID = .docker

    var resolveSocket: (String) -> String? = DockerCleanupSource.ownedSocket

    var defaultSocketExists: () -> Bool = { WorktreeCleanupCore.pathExists("/var/run/docker.sock") }

    var socketListener: (String, (String) -> Bool) -> String? = { WorktreeProcessUsage.listenerExecutable($0, matches: $1) }

    func rediscover(_ rows: [CleanupRow], _ ctx: CleanupContext) -> [CleanupRow] { discover(ctx) }

    func discover(_ ctx: CleanupContext) -> [CleanupRow] {
        guard let docker = ctx.tools.executable("docker"), docker.hasPrefix("/"),
              let session = CleanupDeveloperToolSession(ctx) else { return [] }
        return discover(docker, session, home: ctx.home)
    }

    func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? {
        guard row.source == id, !ctx.isCancelled() else { return nil }
        return row.estimate
    }

    func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult {
        var result = CleanupRunResult(rowID: row.id, done: false,
                                      problems: [tx("Docker: this option is no longer available.", "Docker: la opción ya no está disponible.")])
        guard ["docker:containers", "docker:images"].contains(row.id) else {
            result.problems = [Self.unbounded]
            return result
        }
        var before = ""
        guard row.source == id, row.isSelectable,
              let docker = ctx.tools.executable("docker"), docker.hasPrefix("/"),
              var session = CleanupDeveloperToolSession(ctx),
              let current = discover(docker, session, home: ctx.home, onUsage: { before = $0 }).first(where: { $0.id == row.id }),
              current.isSelectable, current.identities == row.identities,
              case let .commands(approved) = row.operation, !approved.isEmpty,
              case let .commands(commands) = current.operation, let command = commands.first,
              let endpoint = command.extraEnvironment["DOCKER_HOST"], localHost(endpoint, home: ctx.home) == endpoint else { return result }
        session.environment.removeValue(forKey: "DOCKER_CONTEXT")
        session.environment["BUILDX_BUILDER"] = "default"
        session.environment.removeValue(forKey: "BUILDKIT_HOST")
        let socket = String(endpoint.dropFirst("unix://".count))
        // A command describes one target. Intersect with the fresh inventory, never
        // expand the approval when another row or process frees a resource.
        let allowed = Set(approved)
        let eligible = commands.filter { allowed.contains($0) }
        guard !eligible.isEmpty, let identity = row.identities[socket] else { return result }
        func sameDaemon() -> Bool { localListener(socket, home: ctx.home) && CleanupFS.Identity.read(socket) == identity }
        let query = Self.query(docker, session, command.extraEnvironment)
        // Each image with several tags runs alone. Docker refuses some of the others, and that must not hold these back.
        let batches = Self.batches(eligible.filter { $0.imageID == nil }) + eligible.filter { $0.imageID != nil }.map { [$0] }
        var removed = 0, notRun = 0
        var problem: String?
        let progress = CleanupFS.FileProgress(total: approved.count, bytes: row.estimate?.bytes, report: ctx.deletionProgress)
        for (index, batch) in batches.enumerated() where problem == nil || batch[0].imageID != nil {
            // Docker finishes the command it is running. The next ones wait for the owner.
            if index > 0, ctx.stopRequested() {
                notRun = batches[index...].reduce(0) { $0 + $1.count }
                break
            }
            if batch[0].imageID != nil, sameDaemon() {
                // Docker drops one of several tags even when a container uses the image, so check it all again first.
                guard let containers = Self.containers(query),
                      let unused = Self.unusedImages(containers: containers.all, query: query) else {
                    problem = problem ?? session.problem(.init(status: 1, stdout: "", stderr: "", timedOut: false, launchFailed: false), tool: "Docker")
                    break
                }
                guard unused.contains(where: { $0.id == batch[0].imageID && $0.removal == batch[0].arguments }) else { continue }
            }
            guard sameDaemon() else {
                if removed == 0, problem == nil {
                    result.deletionWasBlocked = true
                    return result
                }
                problem = problem ?? result.problems.first
                break
            }
            var action = batch[0]
            // Only combine targets from this row's identical, non-forced rm commands.
            action.arguments += batch.dropFirst().compactMap { $0.arguments.last }
            progress.start()
            let output = session.run(action)
            guard session.succeeded(output) else {
                problem = session.problem(output, tool: "Docker")
                if output.timedOut || batch[0].imageID != nil { break }
                continue
            }
            removed += batch.count
            for _ in batch { progress.removed() }
        }
        // Ask Docker again how much this kind of item takes. That is what was really freed inside its disk, which
        // can be less than its estimate: images share layers, and some items may have been kept.
        var freed: Int64?
        if removed > 0 || problem != nil, sameDaemon() {
            let output = session.run(.init(executable: docker, arguments: Self.dfArguments, timeout: 20,
                                           extraEnvironment: command.extraEnvironment))
            let type = row.id == "docker:images" ? "Images" : "Containers"
            if session.succeeded(output), let old = Self.parseDF(before, \.size)[type], let new = Self.parseDF(output.stdout, \.size)[type] {
                freed = min(max(0, old - new), row.estimate?.bytes ?? .max)
            }
        }
        progress.recovered(freed ?? 0)
        progress.finish()
        var warnings: [String] = []
        func explain() {
            warnings.append(freed.map { bytes in
                tx("Docker: \(diskBytes(bytes)) freed inside its virtual disk. macOS can take a while to get that space back, or not get it all.",
                   "Docker: se liberaron \(diskBytes(bytes)) dentro de su disco virtual. macOS puede tardar en recuperar ese espacio, o no recuperarlo todo.")
            } ?? tx("Docker: could not measure how much space was freed.", "Docker: no se pudo medir cuánto espacio se liberó."))
        }
        // A single rm can succeed for only some of its targets.
        var reconciled = false
        if removed < approved.count, localListener(socket, home: ctx.home),
           CleanupFS.Identity.read(socket) == identity,
           let count = removedCount(approved, session),
           CleanupFS.Identity.read(socket) == identity, localListener(socket, home: ctx.home) {
            removed = count
            reconciled = true
        }
        if removed > 0 { explain() }
        if removed == approved.count { return .init(rowID: row.id, done: true, freedBytes: freed, warnings: warnings) }
        if let problem { result.problems = [problem] }
        guard removed > 0 else { return result }
        notRun = min(notRun, approved.count - removed)
        let skipped = approved.count - removed - notRun
        let kept = reconciled ? String(skipped) : problem ?? String(skipped)
        return .init(rowID: row.id, done: false, problems: problem.map { [$0] } ?? [],
                     freedBytes: freed, skippedItems: skipped,
                     partialDeletion: .init(deletedFolders: [String(removed)], keptFolders: skipped == 0 ? [] : [kept],
                                            notRun: notRun == 0 ? nil : String(notRun)), warnings: warnings)
    }

    private func removedCount(_ approved: [ToolCommand], _ session: CleanupDeveloperToolSession) -> Int? {
        guard var list = approved.first else { return nil }
        let images = list.arguments.first == "image"
        // Without --all, Docker hides an image that is still there but has lost its tags.
        list.arguments = images ? ["image", "ls", "--all", "--quiet", "--no-trunc"]
            : ["container", "ls", "--all", "--no-trunc", "--format", "{{.ID}}"]
        list.timeout = 20
        list.stdoutLimit = 4 * 1024 * 1024
        let output = session.run(list)
        guard session.succeeded(output), output.stdoutComplete, output.stderr.isEmpty,
              output.stdout.isEmpty || output.stdout.last == "\n" else { return nil }
        let ids = Set(output.stdout.split(separator: "\n").map(String.init))
        let pattern = images ? "^sha256:[0-9a-f]{64}$" : "^[0-9a-f]{64}$"
        guard ids.allSatisfy({ $0.range(of: pattern, options: .regularExpression) != nil }) else { return nil }
        return Set(approved.compactMap { $0.imageID ?? $0.arguments.last }).subtracting(ids).count
    }

    private static var unbounded: String {
        tx("Docker cannot limit this operation to the items you reviewed. Nothing was deleted.",
           "Docker no puede limitar esta operación a los elementos revisados. No se borró nada.")
    }

    private func discover(_ docker: String, _ session: CleanupDeveloperToolSession, home: String,
                          onUsage: (String) -> Void = { _ in }) -> [CleanupRow] {
        let context = session.run(.init(executable: docker, arguments: [
            "context", "inspect", "--format", "{{json .Endpoints.docker.Host}}"
        ], timeout: 5))
        let override = session.environment["DOCKER_HOST"] ?? ""
        let selected = session.environment["DOCKER_CONTEXT"] ?? ""
        if session.succeeded(context) {
            guard let host = try? JSONDecoder().decode(String.self, from: Data(context.stdout.utf8)),
                  override.isEmpty || override == host || (!selected.isEmpty && selected != "default") else { return [] }
            if let endpoint = localHost(host, home: home) {
                return discover(docker, session, home: home, verifiedHost: endpoint, onUsage: onUsage)
            }
            // Never substitute another daemon for a remote or unrecognized context.
            return []
        }
        guard !context.timedOut, !context.launchFailed, override.isEmpty, selected.isEmpty else { return [] }
        if defaultSocketExists() {
            guard let endpoint = localHost("unix:///var/run/docker.sock", home: home) else { return [] }
            return discover(docker, session, home: home, verifiedHost: endpoint, onUsage: onUsage)
        }
        var paths = ["/.docker/run/docker.sock", "/.orbstack/run/docker.sock",
                     "/Library/Containers/com.docker.docker/Data/docker.raw.sock"]
        paths += CacheSourceSupport.children(home + "/.colima").filter { !$0.hasPrefix(".") }.map { "/.colima/" + $0 + "/docker.sock" }
        for path in paths {
            guard let endpoint = localHost("unix://" + home + path, home: home) else { continue }
            let rows = discover(docker, session, home: home, verifiedHost: endpoint, onUsage: onUsage)
            if !rows.isEmpty { return rows }
        }
        return []
    }

    private func discover(_ docker: String, _ session: CleanupDeveloperToolSession, home: String,
                          verifiedHost: String, onUsage: (String) -> Void) -> [CleanupRow] {
        // Pin the inspected socket for daemon requests, even if the configured context changes.
        var local = session
        local.environment.removeValue(forKey: "DOCKER_CONTEXT")
        let endpoint = ["DOCKER_HOST": verifiedHost]
        let socket = String(verifiedHost.dropFirst("unix://".count))
        guard let identity = CleanupFS.Identity.read(socket),
              localListener(socket, home: home) else { return [] }
        let info = local.run(.init(executable: docker, arguments: [
            "info", "--format", "{{json .Name}} {{json .OperatingSystem}}"
        ], timeout: 8, extraEnvironment: endpoint))
        guard local.succeeded(info) else { return [] }
        let guest = info.stdout.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let engine: String
        if socket.contains("/.colima/") {
            engine = "Colima"
            guard guest.hasPrefix("\"colima\" ") || guest.hasPrefix("\"colima-") else { return [] }
        } else if socket.contains("/.orbstack/") {
            engine = "OrbStack"
            guard guest.hasPrefix("\"orbstack\" ") || guest.hasSuffix(" \"orbstack\"") else { return [] }
        } else {
            engine = "Docker Desktop"
            guard guest == #""docker-desktop" "docker desktop""# else { return [] }
        }
        let usage = local.run(.init(executable: docker, arguments: Self.dfArguments, timeout: 20, extraEnvironment: endpoint))
        guard local.succeeded(usage) else { return [] }

        onUsage(usage.stdout)
        let usageByType = Self.parseDF(usage.stdout)
        guard !usageByType.isEmpty else { return [] }
        let query = Self.query(docker, local, endpoint)
        let containers = Self.containers(query)
        let images = containers.flatMap { Self.unusedImages(containers: $0.all, query: query) } ?? []
        let volumes = Self.unusedVolumes(query)
        guard CleanupFS.Identity.read(socket) == identity else { return [] }
        func offer(_ key: String, _ type: String, _ title: String, _ actions: [[String]], imageIDs: [String?] = [],
                   warning: String? = nil) -> CleanupRow? {
            guard let bytes = usageByType[type], bytes > 0, !actions.isEmpty else { return nil }
            let blocked = key == "volumes" || key == "buildCache"
            return CleanupRow(id: "docker:" + key, source: id, title: engine + " · " + title,
                              detail: tx("Docker estimates this space inside its virtual disk.",
                                         "Docker estima este espacio dentro de su disco virtual."),
                              warning: blocked ? Self.unbounded : warning, safety: blocked ? .showOnly : .review,
                              recognized: true, autoMarkable: false, blockedReason: blocked ? Self.unbounded : nil, estimate: .init(bytes: bytes, kind: .upTo),
                              operation: blocked ? .none : .commands(actions.enumerated().map { index, arguments in
                                  .init(executable: docker, arguments: arguments, timeout: 120, extraEnvironment: endpoint,
                                        imageID: imageIDs.isEmpty ? nil : imageIDs[index])
                              }),
                              identities: [socket: identity], dockerVolumeCreation: key == "volumes" ? volumes : [:])
        }
        return [
            offer("containers", "Containers", tx("Stopped containers", "Contenedores detenidos"),
                  (containers?.stopped ?? []).map { ["rm", $0] },
                  warning: tx("Permanently deletes stopped containers and their local changes.",
                              "Se borran para siempre los contenedores detenidos y sus cambios locales.")),
            offer("images", "Images", tx("Unused images", "Imágenes sin uso"), images.map(\.removal),
                  imageIDs: images.map { $0.tags.isEmpty ? nil : $0.id },
                  warning: tx("Permanently deletes unused images. You may need to rebuild local images.",
                              "Se borran para siempre las imágenes sin uso. Puede que tengas que volver a crear las imágenes locales.")),
            offer("buildCache", "Build Cache", tx("Build cache", "Caché de compilación"), [["builder", "prune", "-a", "-f"]]),
            offer("volumes", "Local Volumes", tx("Unused volumes", "Volúmenes sin uso"),
                  volumes.keys.sorted().map { ["volume", "rm", $0] },
                  warning: tx("Permanently deletes unused volumes, including any databases or files in them.",
                              "Se borran para siempre los volúmenes sin uso, incluidas sus bases de datos y archivos."))
        ].compactMap { $0 }
    }

    private typealias Query = ([String]) -> [String]?

    private static func query(_ docker: String, _ session: CleanupDeveloperToolSession, _ endpoint: [String: String]) -> Query {
        { arguments in
            let output = session.run(.init(executable: docker, arguments: arguments, timeout: 20,
                                           extraEnvironment: endpoint, stdoutLimit: 4 * 1024 * 1024))
            guard session.succeeded(output), output.stderr.isEmpty,
                  output.stdout.isEmpty || output.stdout.last == "\n" else { return nil }
            return output.stdout.split(separator: "\n").map(String.init)
        }
    }

    private struct UnusedImage {
        let id: String
        /// Every tag of an image that has several, sorted. Empty for the rest.
        let tags: [String]

        /// Docker refuses to delete an image with several tags by its ID, so those go by their tags. Never forced.
        var removal: [String] { ["image", "rm", "--no-prune"] + (tags.isEmpty ? [id] : tags) }
    }

    private static func batches<T>(_ items: [T]) -> [[T]] {
        stride(from: 0, to: items.count, by: 128).map { Array(items[$0..<min(items.count, $0 + 128)]) }
    }

    private static func containers(_ query: Query) -> (all: [String], stopped: [String])? {
        guard let lines = query(["container", "ls", "--all", "--no-trunc", "--format", "{{.ID}} {{.State}}"]) else { return nil }
        var all = Set<String>(), stopped = [String]()
        for line in lines {
            let fields = line.components(separatedBy: " ")
            guard fields.count == 2, fields[0].range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
                  all.insert(fields[0]).inserted else { return nil }
            if fields[1] == "exited" { stopped.append(fields[0]) }
        }
        return (all.sorted(), stopped.sorted())
    }

    private static func unusedImages(containers: [String], query: Query) -> [UnusedImage]? {
        func valid(_ id: String) -> Bool { id.range(of: "^sha256:[0-9a-f]{64}$", options: .regularExpression) != nil }
        guard let ids = query(["image", "ls", "--quiet", "--no-trunc"]), ids.allSatisfy(valid) else { return nil }
        var unused = Set(ids)
        // Even stopped containers hold a reference. Inspect the immutable image ID, not a tag.
        for batch in batches(containers) {
            guard let used = query(["container", "inspect", "--format", "{{.Image}}"] + batch),
                  used.count == batch.count, used.allSatisfy(valid) else { return nil }
            unused.subtract(used)
        }
        // Docker lists an image once per tag.
        let listed = Dictionary(ids.map { ($0, 1) }, uniquingKeysWith: +)
        var tags: [String: Set<String>] = [:]
        if unused.contains(where: { listed[$0, default: 0] > 1 }) {
            for line in query(["image", "ls", "--no-trunc", "--format", "{{.ID}} {{.Repository}}:{{.Tag}}"]) ?? [] {
                let fields = line.components(separatedBy: " ")
                if fields.count == 2 { tags[fields[0], default: []].insert(fields[1]) }
            }
        }
        // Never a name Docker could read as an option or as an image ID.
        let tag = "^(?!sha256:)[a-zA-Z0-9][a-zA-Z0-9._:/-]*:[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,127}$"
        return unused.sorted().map { id in
            let names = tags[id] ?? []
            // Unless every reference is a readable tag, the ID stays and Docker decides.
            guard names.count > 1, names.count == listed[id],
                  names.allSatisfy({ $0.range(of: tag, options: .regularExpression) != nil }) else { return .init(id: id, tags: []) }
            return .init(id: id, tags: names.sorted())
        }
    }

    private static func unusedVolumes(_ query: Query) -> [String: String] {
        guard let names = query(["volume", "ls", "--quiet", "--filter", "dangling=true"]),
              names.allSatisfy({ $0.range(of: "^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,254}$", options: .regularExpression) != nil })
        else { return [:] }
        var volumes = [String: String]()
        for batch in batches(names.sorted()) {
            guard let records = query(["volume", "inspect", "--format", "{{.Name}} {{.CreatedAt}}"] + batch),
                  records.count == batch.count else { return [:] }
            for (name, record) in zip(batch, records) {
                let fields = record.components(separatedBy: " ")
                guard fields.count == 2, fields[0] == name, !fields[1].isEmpty else { return [:] }
                volumes[name] = fields[1]
            }
        }
        return volumes
    }

    /// An owned UNIX socket can still be forwarded. Check the actual listening process.
    private func localListener(_ socket: String, home: String) -> Bool {
        guard let relative = WorktreeCleanupCore.relative(socket, to: WorktreeCleanupCore.realPath(home)) else { return false }
        func matches(_ executable: String) -> Bool {
            if relative.hasPrefix(".colima/") {
                let tool = (executable as NSString).lastPathComponent
                return ["limactl", "lima", "colima"].contains(tool)
                    && ["/opt/homebrew/", "/usr/local/"].contains(where: executable.hasPrefix)
            }
            if relative == ".orbstack/run/docker.sock" {
                return executable.hasPrefix("/Applications/OrbStack.app/Contents/")
            }
            return [".docker/run/docker.sock", "Library/Containers/com.docker.docker/Data/docker.raw.sock"].contains(relative)
                && executable == "/Applications/Docker.app/Contents/MacOS/com.docker.backend"
        }
        guard let executable = socketListener(socket, matches) else { return false }
        return matches(executable)
    }

    private static func ownedSocket(_ path: String) -> String? {
        var info = stat()
        if path == "/var/run/docker.sock" {
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFLNK else { return nil }
        }
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        guard lstat(resolved, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK,
              info.st_uid == getuid() else { return nil }
        return String(cString: resolved)
    }

    private func localHost(_ host: String, home: String) -> String? {
        guard host.hasPrefix("unix:///") else { return nil }
        let path = String(host.dropFirst("unix://".count))
        guard CacheSourceSupport.absolutePath(path) == path else { return nil }
        func known(_ path: String, under home: String) -> Bool {
            guard let relative = WorktreeCleanupCore.relative(path, to: home) else { return false }
            switch relative {
            case ".docker/run/docker.sock", ".orbstack/run/docker.sock", ".rd/docker.sock",
                 "Library/Containers/com.docker.docker/Data/docker.raw.sock": return true
            default:
                let parts = relative.split(separator: "/")
                return parts.count == 3 && parts[0] == ".colima" && parts[2] == "docker.sock"
            }
        }
        let canonicalHome = WorktreeCleanupCore.realPath(home)
        guard path == "/var/run/docker.sock" || known(path, under: home) || known(path, under: canonicalHome),
              let physical = resolveSocket(path), known(physical, under: canonicalHome) else { return nil }
        return "unix://" + physical
    }

    private static let dfArguments = ["system", "df", "--format", "{{json .}}"]

    struct DFEntry: Decodable {
        let type: String
        let size: String?
        let reclaimable: String?

        enum CodingKeys: String, CodingKey {
            case type = "Type", size = "Size", reclaimable = "Reclaimable"
        }
    }

    static func parseDF(_ output: String, _ field: KeyPath<DFEntry, String?> = \.reclaimable) -> [String: Int64] {
        let decoder = JSONDecoder()
        var totals: [String: Int64] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            guard let entry = try? decoder.decode(DFEntry.self, from: Data(line.utf8)) else { return [:] }
            guard ["Containers", "Images", "Build Cache", "Local Volumes"].contains(entry.type) else { continue }
            guard totals[entry.type] == nil else { return [:] }
            totals[entry.type] = entry[keyPath: field].flatMap(parseSize)
        }
        return totals
    }

    static func parseSize(_ text: String) -> Int64? {
        let fields = text.split(whereSeparator: \.isWhitespace)
        guard fields.count <= 3, let amount = fields.first else { return nil }
        let number = amount.prefix { ("0"..."9").contains($0) || $0 == "." }
        let suffix = amount.dropFirst(number.count)
        let unit = suffix.isEmpty && fields.count > 1 ? fields[1] : suffix
        let scales: [String: Decimal] = [
            "b": 1, "kb": 1_000, "mb": 1_000_000, "gb": 1_000_000_000,
            "tb": 1_000_000_000_000, "pb": 1_000_000_000_000_000
        ]
        let fieldCount = suffix.isEmpty ? 2 : 1
        guard fields.count == fieldCount || (fields.count == fieldCount + 1 && fields.last?.first == "(" && fields.last?.last == ")"),
              number.range(of: #"^[0-9]+(\.[0-9]+)?$"#, options: .regularExpression) != nil,
              let scale = scales[unit.lowercased()],
              let quantity = Decimal(string: String(number), locale: Locale(identifier: "en_US_POSIX")) else { return nil }
        var bytes = quantity * scale
        guard !bytes.isNaN, bytes <= Decimal(Int64.max) else { return nil }
        var rounded = Decimal()
        NSDecimalRound(&rounded, &bytes, 0, .down)
        return NSDecimalNumber(decimal: rounded).int64Value
    }
}

/// Provides an empty working directory for CLI queries and actions.
struct CleanupDeveloperToolSession {
    private final class WorkingDirectory {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cala-tools-" + UUID().uuidString)

        let identity: WorktreeDirectoryID

        init?() {
            do {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
            } catch { return nil }
            guard let id = WorktreeDirectoryID.read(url.path) else { return nil }
            identity = id
        }

        deinit { if WorktreeDirectoryID.read(url.path) == identity { _ = rmdir(url.path) } }
    }

    private let directory: WorkingDirectory
    private let context: CleanupContext
    var environment: [String: String]

    init?(_ ctx: CleanupContext) {
        guard !ctx.isCancelled(), let directory = WorkingDirectory() else { return nil }
        self.directory = directory
        context = ctx
        environment = ctx.environment.processEnvironment(base: ProcessInfo.processInfo.environment)
        environment["HOME"] = ctx.home
        environment["LC_ALL"] = "en_US.UTF-8"
    }

    func run(_ command: ToolCommand) -> ToolOutput {
        guard !context.isCancelled() else {
            return .init(status: -1, stdout: "", stderr: "", timedOut: false, launchFailed: false)
        }
        let values = environment.merging(command.extraEnvironment) { _, value in value }
        return context.runner.run(command, environment: values, cwd: directory.url.path, isCancelled: context.isCancelled)
    }

    func succeeded(_ output: ToolOutput) -> Bool {
        !context.isCancelled() && !output.launchFailed && !output.timedOut && output.status == 0
    }

    func problem(_ output: ToolOutput, tool: String) -> String {
        if context.isCancelled() { return tx("\(tool): the operation was canceled.", "\(tool): se canceló la operación.") }
        if output.timedOut { return tx("\(tool): the operation timed out.", "\(tool): se agotó el tiempo de espera.") }
        return tx("\(tool): could not complete the operation.", "\(tool): no se pudo completar la operación.")
    }
}
