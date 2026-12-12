import Darwin
import Foundation

/// Offers Docker cleanup only with a running daemon in a local context.
struct DockerCleanupSource: CleanupSource {
    let id: CleanupSourceID = .docker

    var resolveSocket: (String) -> String? = DockerCleanupSource.ownedSocket

    var socketListener: (Int32, Int32) -> String? = DockerCleanupSource.listenerExecutable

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
        guard localListener(socket, home: ctx.home, session),
              let identity = row.identities[socket], CleanupFS.Identity.read(socket) == identity else { return result }
        let output = session.run(command)
        result.done = session.succeeded(output)
        result.problems = result.done ? [] : [session.problem(output, tool: "Docker")]
        let prefix = "Total reclaimed space:"
        let bytes = output.stdout.split(whereSeparator: \.isNewline).first { $0.hasPrefix(prefix) }.flatMap {
            Self.parseSize(String($0.dropFirst(prefix.count)))
        } ?? 0
        result.freedBytes = result.done ? bytes : 0
        return result
    }

    private func discover(_ docker: String, _ session: CleanupDeveloperToolSession, home: String) -> [CleanupRow] {
        let context = session.run(.init(executable: docker, arguments: [
            "context", "inspect", "--format", "{{json .Endpoints.docker.Host}}"
        ], timeout: 5))
        let override = session.environment["DOCKER_HOST"] ?? ""
        let selected = session.environment["DOCKER_CONTEXT"] ?? ""
        if session.succeeded(context) {
            guard let host = try? JSONDecoder().decode(String.self, from: Data(context.stdout.utf8)),
                  override.isEmpty || override == host || (!selected.isEmpty && selected != "default") else { return [] }
            if let endpoint = localHost(host, home: home) {
                return discover(docker, session, home: home, verifiedHost: endpoint)
            }
            // Never substitute another daemon for a remote or unrecognized context.
            guard host == "unix:///var/run/docker.sock" else { return [] }
        }
        guard !context.timedOut, !context.launchFailed, override.isEmpty, selected.isEmpty else { return [] }
        var paths = ["/.docker/run/docker.sock", "/.orbstack/run/docker.sock",
                     "/Library/Containers/com.docker.docker/Data/docker.raw.sock"]
        paths += CacheSourceSupport.children(home + "/.colima").filter { !$0.hasPrefix(".") }.map { "/.colima/" + $0 + "/docker.sock" }
        for path in paths {
            guard let endpoint = localHost("unix://" + home + path, home: home) else { continue }
            let rows = discover(docker, session, home: home, verifiedHost: endpoint)
            if !rows.isEmpty { return rows }
        }
        return []
    }

    private func discover(_ docker: String, _ session: CleanupDeveloperToolSession, home: String,
                          verifiedHost: String) -> [CleanupRow] {
        // Pin the inspected socket for daemon requests, even if the configured context changes.
        var local = session
        local.environment.removeValue(forKey: "DOCKER_CONTEXT")
        let endpoint = ["DOCKER_HOST": verifiedHost]
        let socket = String(verifiedHost.dropFirst("unix://".count))
        guard let identity = CleanupFS.Identity.read(socket),
              localListener(socket, home: home, local) else { return [] }
        let info = local.run(.init(executable: docker, arguments: [
            "info", "--format", "{{json .Name}} {{json .OperatingSystem}}"
        ], timeout: 8, extraEnvironment: endpoint))
        guard local.succeeded(info) else { return [] }
        let guest = info.stdout.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if socket.contains("/.colima/") {
            guard guest.hasPrefix("\"colima\" ") || guest.hasPrefix("\"colima-") else { return [] }
        } else if socket.contains("/.orbstack/") {
            guard guest.hasPrefix("\"orbstack\" ") || guest.hasSuffix(" \"orbstack\"") else { return [] }
        } else {
            guard guest == #""docker-desktop" "docker desktop""# else { return [] }
        }
        let usage = local.run(.init(executable: docker, arguments: [
            "system", "df", "--format", "{{json .}}"
        ], timeout: 20, extraEnvironment: endpoint))
        guard local.succeeded(usage) else { return [] }

        guard CleanupFS.Identity.read(socket) == identity else { return [] }
        let usageByType = Self.parseDF(usage.stdout)
        func offer(_ key: String, _ type: String, _ title: String, _ arguments: [String], warning: String? = nil) -> CleanupRow? {
            guard let bytes = usageByType[type], bytes > 0 else { return nil }
            return CleanupRow(id: "docker:" + key, source: id, title: title,
                              detail: tx("Docker estimates this space inside its virtual disk.",
                                         "Docker estima este espacio dentro de su disco virtual."),
                              warning: warning, safety: warning == nil ? .safe : .review,
                              recognized: true, autoMarkable: warning == nil, estimate: .init(bytes: bytes, kind: .upTo),
                              operation: .commands([.init(executable: docker, arguments: arguments, timeout: 120,
                                                          extraEnvironment: endpoint)]), identities: [socket: identity])
        }
        return [
            offer("containers", "Containers", tx("Stopped containers", "Contenedores detenidos"), ["container", "prune", "-f"],
                  warning: tx("Permanently deletes stopped containers and their local changes.",
                              "Se borran para siempre los contenedores detenidos y sus cambios locales.")),
            offer("images", "Images", tx("Unused images", "Imágenes sin uso"), ["image", "prune", "-a", "-f"],
                  warning: tx("Locally built images may need to be rebuilt.", "Puede que tengas que volver a crear las imágenes locales.")),
            offer("buildCache", "Build Cache", tx("Build cache", "Caché de compilación"), ["builder", "prune", "-a", "-f"]),
            offer("volumes", "Local Volumes", tx("Unused volumes", "Volúmenes sin uso"), ["volume", "prune", "-a", "-f"],
                  warning: tx("Permanently deletes unused volumes, including any databases or files in them.",
                              "Se borran para siempre los volúmenes sin uso, incluidas sus bases de datos y archivos."))
        ].compactMap { $0 }
    }

    /// An owned UNIX socket can still be forwarded. Check the actual listening process.
    private func localListener(_ socket: String, home: String, _ session: CleanupDeveloperToolSession) -> Bool {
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
                      matches(executable) else { return false }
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
            let reclaimable: String?

            enum CodingKeys: String, CodingKey {
                case type = "Type", reclaimable = "Reclaimable"
            }
        }

        let decoder = JSONDecoder()
        var totals: [String: Int64] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            guard let entry = try? decoder.decode(Entry.self, from: Data(line.utf8)) else { return [:] }
            let value: String?
            switch entry.type {
            case "Containers", "Images", "Build Cache", "Local Volumes": value = entry.reclaimable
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
