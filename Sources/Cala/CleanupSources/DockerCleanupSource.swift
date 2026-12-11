import Darwin
import Foundation

/// Offers Docker cleanup only with a running daemon in a local context.
struct DockerCleanupSource: CleanupSource {
    let id: CleanupSourceID = .docker

    var resolveSocket: (String) -> String? = DockerCleanupSource.ownedSocket

    var socketListener: (Int32, Int32) -> String? = DockerCleanupSource.listenerExecutable

    private func information(_ title: String) -> CleanupRow {
        .init(id: "docker:info:" + title, source: id, title: title,
              detail: calendarText("Cala could not verify a local container engine.",
                                   "Cala no pudo verificar que el motor de contenedores sea local."),
              safety: .showOnly, recognized: true, autoMarkable: false, operation: .none)
    }

    func discover(_ ctx: CleanupContext) -> [CleanupRow] {
        var rows = ["Podman", "Lima", "Finch"].filter {
            ctx.tools.executable($0 == "Lima" ? "limactl" : $0.lowercased()) != nil
        }.map(information)
        if let docker = ctx.tools.executable("docker"), docker.hasPrefix("/"),
           let session = CleanupDeveloperToolSession(ctx) {
            rows += discover(docker, session, home: ctx.home)
        }
        return rows
    }

    func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? {
        guard row.source == id, !ctx.isCancelled() else { return nil }
        return row.estimate
    }

    func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult {
        var result = CleanupRunResult(rowID: row.id, done: false,
                                      problems: [tx("Docker: this option is no longer available.", "Docker: la opción ya no está disponible.")])
        guard row.source == id, row.isSelectable,
              let docker = ctx.tools.executable("docker"), docker.hasPrefix("/"),
              var session = CleanupDeveloperToolSession(ctx),
              let current = discover(docker, session, home: ctx.home).first(where: { $0.id == row.id }),
              current.isSelectable, current.operation == row.operation, current.identities == row.identities,
              case let .commands(commands) = current.operation, let command = commands.first,
              let endpoint = command.extraEnvironment["DOCKER_HOST"], localHost(endpoint, home: ctx.home) == endpoint else { return result }
        session.environment.removeValue(forKey: "DOCKER_CONTEXT")
        session.environment["BUILDX_BUILDER"] = "default"
        session.environment.removeValue(forKey: "BUILDKIT_HOST")
        let socket = String(endpoint.dropFirst("unix://".count))
        guard desktopListener(socket, home: ctx.home, session),
              let identity = row.identities[socket], CleanupFS.Identity.read(socket) == identity else { return result }
        let output = session.run(command)
        result.done = session.succeeded(output)
        result.problems = result.done ? [] : [session.problem(output, tool: "Docker")]
        return result
    }

    private func discover(_ docker: String, _ session: CleanupDeveloperToolSession, home: String) -> [CleanupRow] {
        let context = session.run(.init(executable: docker, arguments: [
            "context", "inspect", "--format", "{{json .Endpoints.docker.Host}}"
        ], timeout: 5))
        guard session.succeeded(context),
              let host = try? JSONDecoder().decode(String.self, from: Data(context.stdout.utf8)) else { return [] }
        let unverified = [information("Docker")]
        guard let verifiedHost = localHost(host, home: home) else { return unverified }
        if let override = session.environment["DOCKER_HOST"], !override.isEmpty, override != host,
           (session.environment["DOCKER_CONTEXT"] ?? "").isEmpty || session.environment["DOCKER_CONTEXT"] == "default" {
            return unverified
        }

        // Pin the inspected socket for daemon requests, even if the configured context changes.
        var local = session
        local.environment.removeValue(forKey: "DOCKER_CONTEXT")
        let endpoint = ["DOCKER_HOST": verifiedHost]
        let socket = String(verifiedHost.dropFirst("unix://".count))
        guard let identity = CleanupFS.Identity.read(socket),
              desktopListener(socket, home: home, local) else { return unverified }
        let info = local.run(.init(executable: docker, arguments: [
            "info", "--format", "{{json .Name}} {{json .OperatingSystem}}"
        ], timeout: 8, extraEnvironment: endpoint))
        guard local.succeeded(info) else { return [] }
        guard info.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == #""docker-desktop" "Docker Desktop""# else {
            return unverified
        }
        let usage = local.run(.init(executable: docker, arguments: [
            "system", "df", "--format", "{{json .}}"
        ], timeout: 20, extraEnvironment: endpoint))
        guard local.succeeded(usage) else { return [] }

        let totals = Self.parseDF(usage.stdout)
        let detail = tx("It may take a while for the virtual machine to return space to your Mac.", "El espacio del Mac puede tardar en volver. Depende de la máquina virtual.")
        var rows: [CleanupRow] = []
        if let images = totals["Images"], images >= CleanupLimits.minimumOffer {
            rows.append(.init(id: "docker:images", source: id, title: tx("Unused Docker images", "Imágenes de Docker sin usar"),
                              detail: detail, warning: tx("You'll need to rebuild local images that aren't in a registry.", "Tendrás que volver a construir las imágenes locales que no estén en un registro."),
                              safety: .review, recognized: true, autoMarkable: false,
                              estimate: .init(bytes: images, kind: .upTo),
                              operation: .commands([.init(executable: docker, arguments: ["image", "prune", "-a", "-f"],
                                                           timeout: 120, extraEnvironment: endpoint)])))
        }
        if let cache = totals["Build Cache"], cache >= CleanupLimits.minimumOffer {
            rows.append(.init(id: "docker:build-cache", source: id, title: tx("Docker build cache", "Caché de compilación de Docker"),
                              detail: detail, safety: .safe, recognized: true, autoMarkable: true,
                              estimate: .init(bytes: cache, kind: .upTo),
                              operation: .commands([.init(executable: docker, arguments: ["builder", "prune", "-f"],
                                                           timeout: 120, extraEnvironment: endpoint)])))
        }
        if let volumes = totals["Local Volumes"] {
            rows.append(.init(id: "docker:volumes", source: id, title: tx("Docker volumes", "Volúmenes de Docker"),
                              detail: tx("Volumes store Docker data. \(detail)", "Los volúmenes conservan los datos de Docker. \(detail)"),
                              safety: .showOnly, recognized: true, autoMarkable: false,
                              estimate: .init(bytes: volumes, kind: .reported), operation: .none))
        }
        guard CleanupFS.Identity.read(socket) == identity else { return unverified }
        return rows.map { offer in
            var row = offer
            row.identities = [socket: identity]
            return row
        }
    }

    /// A forwarded UNIX socket has the same file type and owner. Require a listening
    /// descriptor in the Desktop backend itself and the expected guest identity.
    private func desktopListener(_ socket: String, home: String, _ session: CleanupDeveloperToolSession) -> Bool {
        let paths = ["/.docker/run/docker.sock", "/Library/Containers/com.docker.docker/Data/docker.raw.sock"]
        guard paths.contains(where: { WorktreeCleanupCore.realPath(home) + $0 == socket }) else { return false }
        let result = session.run(.init(executable: "/usr/sbin/lsof",
                                       arguments: ["-nP", "-Fpuftn", "--", socket], timeout: 5))
        guard session.succeeded(result), result.stderr.isEmpty, result.stdout.last == "\n" else { return false }
        var pid: Int32?, fd: Int32?, owned = false, unix = false
        var listeners = 0
        for line in result.stdout.split(whereSeparator: \.isNewline) {
            let value = line.dropFirst()
            switch line.first {
            case "p": pid = Int32(value); owned = false; fd = nil; unix = false
            case "u": owned = UInt32(value) == getuid()
            case "f": fd = Int32(value); unix = false
            case "t": unix = value == "unix"
            case "n":
                guard value == socket, let pid, owned, unix, let fd,
                      let executable = socketListener(pid, fd),
                      executable == "/Applications/Docker.app/Contents/MacOS/com.docker.backend" else { return false }
                listeners += 1
            default: return false
            }
        }
        return listeners == 1
    }

    private static func listenerExecutable(_ pid: Int32, _ fd: Int32) -> String? {
        var info = socket_fdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidfdinfo(pid, fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
              info.psi.soi_family == AF_UNIX, Int32(info.psi.soi_options) & SO_ACCEPTCONN != 0 else { return nil }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
        return String(cString: path)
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

    static func parseDF(_ output: String) -> [String: Int64] {
        struct Entry: Decodable {
            let type: String
            let size: String?
            let reclaimable: String?

            enum CodingKeys: String, CodingKey {
                case type = "Type", size = "Size", reclaimable = "Reclaimable"
            }
        }

        let decoder = JSONDecoder()
        var totals: [String: Int64] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            guard let entry = try? decoder.decode(Entry.self, from: Data(line.utf8)) else { return [:] }
            let value: String?
            switch entry.type {
            case "Images", "Build Cache": value = entry.reclaimable
            case "Local Volumes": value = entry.size
            default: continue
            }
            guard totals[entry.type] == nil else { return [:] }
            totals[entry.type] = value.flatMap(parseSize)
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

        init?() {
            do {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
            } catch { return nil }
        }

        deinit { try? FileManager.default.removeItem(at: url) }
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
