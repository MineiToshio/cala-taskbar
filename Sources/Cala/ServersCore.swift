import Foundation

// Pure local-servers logic (Foundation only, checked by scripts/check-servers.sh). It turns the raw listening
// processes that `ServersService` reads with libproc into the servers the panel shows: what each one is (Next.js,
// Postgres…), which project it belongs to, which ports it uses, and which processes to signal to stop it.

/// One listening TCP socket. `exposed` is true when it accepts connections from other devices (not loopback only).
struct ServerListener: Equatable {
    let port: Int
    let exposed: Bool
}

struct ServerStart: Equatable {
    let seconds: UInt64
    let microseconds: UInt64

    func precedesOrMatches(_ other: Self) -> Bool {
        (seconds, microseconds) <= (other.seconds, other.microseconds)
    }
}

struct ServerParent {
    let parent: Int32
    let name: String
    let start: ServerStart
}

/// A process of this user, as read from libproc. `listeners` is empty for processes that only matter as parents.
struct ServerProcess: Equatable {
    let pid: Int32
    let parent: Int32
    /// Executable file name (`node`, `postgres`).
    let name: String
    /// Executable path.
    let path: String
    /// argv. A process may rewrite it (Next.js shows `next-server (v15.1.0)`).
    let arguments: [String]
    /// Working directory.
    let directory: String?
    let started: Date?
    let start: ServerStart
    /// Physical footprint in bytes.
    let memory: UInt64
    var listeners: [ServerListener]
}

/// What a server is, for its icon, its name and how to reach it.
struct ServerKind: Equatable {
    let label: String
    let symbol: String
    /// Serves HTTP, so it can open in the browser.
    let web: Bool
    /// URL scheme for "Copy address" (`http`, `postgresql`…).
    let scheme: String
    /// A known server. A generic runtime (plain `node`, `python`) only counts when it runs inside a project.
    let known: Bool

    static func web(_ label: String, _ symbol: String = "globe") -> ServerKind {
        ServerKind(label: label, symbol: symbol, web: true, scheme: "http", known: true)
    }
    static func database(_ label: String, _ scheme: String) -> ServerKind {
        ServerKind(label: label, symbol: "cylinder.split.1x2", web: false, scheme: scheme, known: true)
    }
    static func runtime(_ label: String) -> ServerKind {
        ServerKind(label: label, symbol: "terminal", web: true, scheme: "http", known: false)
    }
}

struct LocalServer: Identifiable, Equatable {
    var id: Int32 { pid }
    let pid: Int32
    /// Every listening process folded into this one (the main pid first).
    let members: [Int32]
    let memberStarts: [Int32: ServerStart]
    let kind: ServerKind
    /// Sorted, without duplicates. Never empty.
    let ports: [Int]
    let exposed: Bool
    /// Project folder name (the git root, or the nearest package folder).
    let project: String?
    let projectPath: String?
    /// Where it runs inside the project when that is not the root (`apps/web`).
    let subpath: String?
    /// The folder it runs in, for servers outside a project (a database's data folder).
    let directory: String?
    /// Short command line, like `next dev` or `postgres -D funko-pg`.
    let command: String
    let memory: UInt64
    let started: Date?

    var port: Int { ports[0] }
    var address: String { "\(kind.scheme)://localhost:\(port)" }
    var url: URL? { kind.web ? URL(string: "http://localhost:\(port)") : nil }
    /// The folder to show in Finder or open in Terminal.
    var folder: String? {
        guard let projectPath else { return directory }
        return subpath.map { "\(projectPath)/\($0)" } ?? projectPath
    }

    /// The row's title: what you would call it. The app folder in a monorepo (`mission-control`), else the
    /// project (`funko-tracker`, also for its database), else what it is (`PostgreSQL`).
    var name: String {
        if let subpath { return (subpath as NSString).lastPathComponent }
        if let project { return project }
        return kind.known || command.isEmpty ? kind.label : command
    }

    /// The row's second line: what it is, and where when the title does not say it.
    var context: String {
        var parts = [kind.label]
        if subpath != nil, let project { parts.append(project) }
        else if project == nil, let directory { parts.append((directory as NSString).lastPathComponent) }
        if name == kind.label, parts.count == 1 { return kind.label }
        return parts.filter { $0 != name }.joined(separator: " · ")
    }
}

enum ServersLogic {
    /// Files that mark the root of a package.
    static let markers = ["package.json", "pyproject.toml", "requirements.txt", "manage.py", "Gemfile", "go.mod",
                          "Cargo.toml", "composer.json", "deno.json", "pom.xml", "build.gradle"]

    /// Runners that sit between the terminal and the server (`npm run dev` → `node next dev`). Stopping a server
    /// also stops them, so the terminal returns to its prompt instead of npm restarting or hanging.
    static let runners: Set<String> = ["npm", "npx", "pnpm", "yarn", "bun", "bunx", "node", "nodemon", "tsx",
                                       "ts-node", "vite", "next", "deno"]
    static let shells: Set<String> = ["sh", "bash", "zsh", "dash", "fish"]
    private static let runtimes: Set<String> = ["node", "bun", "deno"]
    private static let runnerScripts = runners.subtracting(runtimes).union(["npm-cli", "npx-cli", "pnpm-cli"])

    // MARK: Kind

    static func kind(name: String, arguments: [String]) -> ServerKind {
        let exe = name.lowercased()
        let words = arguments.map { ($0 as NSString).lastPathComponent.lowercased() }
        let line = ([exe] + words).joined(separator: " ")
        func has(_ needle: String) -> Bool { line.contains(needle) }
        /// A whole word, or one with a version or extension (`vite`, `vite.js`, `astro@4`).
        func word(_ w: String) -> Bool {
            words.contains { $0 == w || $0.hasPrefix(w + ".") || $0.hasPrefix(w + "-") || $0.hasPrefix(w + "@") }
        }

        // Databases and services first: their names are exact.
        if exe == "postgres" || exe == "postmaster" { return .database("PostgreSQL", "postgresql") }
        if exe == "mysqld" || exe == "mariadbd" { return .database(exe == "mysqld" ? "MySQL" : "MariaDB", "mysql") }
        if exe == "redis-server" || exe == "valkey-server" { return .database(exe == "redis-server" ? "Redis" : "Valkey", "redis") }
        if exe == "mongod" { return .database("MongoDB", "mongodb") }
        if exe == "memcached" { return .database("Memcached", "memcached") }
        if exe == "ollama" { return ServerKind(label: "Ollama", symbol: "brain", web: false, scheme: "http", known: true) }
        if has("prisma") && has("studio") { return .web("Prisma Studio", "cylinder.split.1x2") }
        if has("drizzle-kit") && has("studio") { return .web("Drizzle Studio", "cylinder.split.1x2") }

        // Front-end and full-stack frameworks.
        if has("next-server") || has("next dev") || has("next start") || words.contains("next") { return .web("Next.js") }
        if has("storybook") { return .web("Storybook", "book") }
        if word("astro") { return .web("Astro") }
        if word("nuxt") { return .web("Nuxt") }
        if has("remix") || has("react-router") { return .web("Remix") }
        if has("svelte-kit") { return .web("SvelteKit") }
        if word("vite") { return .web("Vite", "bolt") }
        if word("webpack") { return .web("webpack") }
        if word("expo") || word("metro") { return .web("Expo", "iphone") }
        if word("wrangler") { return .web("Wrangler") }
        if has("vercel") && has("dev") { return .web("Vercel dev") }
        if has("firebase") && has("emulators") { return .web("Firebase emulators") }
        if has("supabase") { return .web("Supabase") }
        if word("jupyter") { return .web("Jupyter", "book") }

        // Back-end frameworks.
        if has("manage.py") && has("runserver") { return .web("Django") }
        if word("uvicorn") || has("fastapi") { return .web("Uvicorn") }
        if word("gunicorn") { return .web("Gunicorn") }
        if word("flask") { return .web("Flask") }
        if has("http.server") { return .web("Python HTTP") }
        if word("rails") || word("puma") { return .web("Rails") }
        if exe == "php" || exe.hasPrefix("php-") { return .web("PHP") }
        if exe == "hugo" { return .web("Hugo") }
        if exe == "caddy" { return .web("Caddy") }
        if exe == "nginx" { return .web("nginx") }
        if exe == "httpd" { return .web("Apache") }

        // Generic runtimes.
        if exe == "node" || exe.hasPrefix("node-") { return .runtime("Node.js") }
        if exe == "bun" { return .runtime("Bun") }
        if exe == "deno" { return .runtime("Deno") }
        if exe.hasPrefix("python") { return .runtime("Python") }
        if exe == "ruby" { return .runtime("Ruby") }
        if exe == "java" { return .runtime("Java") }
        if exe == "dotnet" { return .runtime(".NET") }
        return .runtime(name.isEmpty ? "?" : name)
    }

    /// Apps and tools that listen on a port but are not servers you started: macOS services, Docker (it has its own
    /// panel), AI agents and helpers of desktop apps.
    static func isIgnored(_ process: ServerProcess, kind: ServerKind, ownPID: Int32) -> Bool {
        if process.pid == ownPID || process.pid <= 1 { return true }
        let path = process.path
        let line = ([process.name] + process.arguments).joined(separator: " ").lowercased()
        if path.contains("/Docker.app/") || process.name.hasPrefix("com.docker") || process.name == "vpnkit" { return true }
        if line.contains("claude-code") || line.contains("@openai/codex") { return true }
        if ["claude", "codex", "Cala"].contains(process.name) { return true }
        if kind.known { return false }
        // A known database or framework may live inside an app bundle (Postgres.app); anything else there is an app.
        let system = ["/System/", "/usr/libexec/", "/usr/sbin/", "/Library/Application Support/", "/Library/Printers/"]
        if system.contains(where: path.contains) { return true }
        if path.contains(".app/Contents/") { return true }
        return false
    }

    // MARK: Command

    /// A short command for the row: the script or subcommand without paths and flags (`next dev`, `vite`).
    static func shortCommand(name: String, arguments: [String]) -> String {
        guard let executable = arguments.first else { return name }
        // A rewritten title (`next-server (v15.1.0)`) arrives as one argument with spaces.
        if arguments.count == 1, executable.contains(" ") { return String(executable.prefix(48)) }
        var args = [executable]
        var rest = arguments.dropFirst().makeIterator()
        let privateOptions = ["pass", "token", "secret", "key", "auth", "credential"]
        while let arg = rest.next() {
            if arg.hasPrefix("-"),
               let option = arg.split(separator: "=", maxSplits: 1).first?.lowercased(),
               privateOptions.contains(where: option.contains) {
                if !arg.contains("=") { _ = rest.next() }
            } else {
                args.append(arg)
            }
        }
        let interpreters = ["node", "bun", "deno", "ruby", "php", "java"]
        let first = (args[0] as NSString).lastPathComponent
        if (interpreters.contains(first) || first.hasPrefix("python") || first.hasPrefix("node")), args.count > 1 {
            args.removeFirst()
            while let next = args.first, next.hasPrefix("-") {
                args.removeFirst()
                if next == "-m", let module = args.first { args[0] = module; break }
            }
        }
        guard let head = args.first else { return name }
        var parts = [clean(head)]
        for arg in args.dropFirst() {
            if parts.count >= 3 { break }
            // Flags and bare numbers (ports) say less than the data folder or subcommand next to them.
            if arg.hasPrefix("-") || arg.contains("=") || arg.allSatisfy(\.isNumber) { continue }
            parts.append(arg.contains("/") ? (arg as NSString).lastPathComponent : arg)
        }
        let text = parts.joined(separator: " ")
        return text.count > 48 ? String(text.prefix(47)) + "…" : text
    }

    private static func clean(_ arg: String) -> String {
        var base = (arg as NSString).lastPathComponent
        for ext in [".js", ".mjs", ".cjs", ".ts", ".py", ".rb"] where base.hasSuffix(ext) {
            base.removeLast(ext.count)
        }
        // `node_modules/next/dist/bin/next` → `next`; `…/vite/bin/vite.js` → `vite`.
        return base
    }

    // MARK: Project

    /// The project a folder belongs to: the closest git root, else the closest package folder.
    /// `exists(path)` reports whether a file or folder exists. Stops at `/`, `/Users` and the home folder.
    static func project(of directory: String, home: String, exists: (String) -> Bool)
        -> (name: String, path: String, subpath: String?)? {
        var path = (directory as NSString).standardizingPath
        guard path.hasPrefix("/"), path != "/" else { return nil }
        let stops: Set<String> = ["/", "/Users", "/Users/Shared", "/private", "/private/tmp", "/tmp", "/opt", "/opt/homebrew",
                                  "/usr", "/usr/local", (home as NSString).standardizingPath]
        var package: String?
        while !stops.contains(path) {
            if exists(path + "/.git") { return entry(root: path, from: directory) }
            if package == nil, markers.contains(where: { exists(path + "/" + $0) }) { package = path }
            let parent = (path as NSString).deletingLastPathComponent
            if parent == path { break }
            path = parent
        }
        return package.map { entry(root: $0, from: directory) }
    }

    private static func entry(root: String, from directory: String) -> (name: String, path: String, subpath: String?) {
        let full = (directory as NSString).standardizingPath
        let sub = full.count > root.count ? String(full.dropFirst(root.count + 1)) : nil
        return ((root as NSString).lastPathComponent, root, sub?.isEmpty == true ? nil : sub)
    }

    // MARK: Build

    /// The servers among `processes`. Listening children of a listening process fold into it (Next.js starts a
    /// `next-server` under `next dev`; a worker pool listens on the same port), so each server shows once.
    static func servers(_ processes: [ServerProcess], ownPID: Int32, home: String, roots: [String] = [],
                        exists: (String) -> Bool) -> [LocalServer] {
        let byPID = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        var candidates: [Int32: (ServerProcess, ServerKind)] = [:]
        for process in processes where !process.listeners.isEmpty {
            let kind = kind(name: process.name, arguments: process.arguments)
            if !isIgnored(process, kind: kind, ownPID: ownPID) { candidates[process.pid] = (process, kind) }
        }
        // Workers share a port with their parent. Next also opens a separate port for next-server.
        func owner(_ pid: Int32) -> Int32 {
            var top = pid, current = byPID[pid]?.parent ?? 0, hops = 0
            while current > 1, hops < 8 {
                if let (parent, kind) = candidates[current], let (child, childKind) = candidates[top] {
                    let sharesPort = child.listeners.contains { listener in
                        parent.listeners.contains { $0.port == listener.port }
                    }
                    guard sharesPort || (kind.label == "Next.js" && childKind == kind) else { break }
                    top = current
                }
                current = byPID[current]?.parent ?? 0
                hops += 1
            }
            return top
        }
        var families: [Int32: [Int32]] = [:]
        for pid in candidates.keys { families[owner(pid), default: []].append(pid) }

        var out: [LocalServer] = []
        for (main, pids) in families {
            guard let (process, mainKind) = candidates[main] else { continue }
            let members = [main] + pids.filter { $0 != main }.sorted()
            let listeners = members.flatMap { candidates[$0]?.0.listeners ?? [] }
            // A specific kind from a child (next-server under node) beats a generic runtime on the parent.
            let kind = mainKind.known ? mainKind
                : members.compactMap { candidates[$0]?.1 }.first(where: \.known) ?? mainKind
            let directory = process.directory ?? members.lazy.compactMap { candidates[$0]?.0.directory }.first
            var found = directory.flatMap { project(of: $0, home: home, exists: exists) }
            if found == nil, !kind.web, let directory, let linked = linkedProject(dataFolder: directory, home: home,
                                                                                 roots: roots, exists: exists) {
                found = (linked.name, linked.path, nil)
            }
            if !kind.known && found == nil { continue }
            let ports = Array(Set(listeners.map(\.port))).sorted()
            guard !ports.isEmpty else { continue }
            let commandSource = members.compactMap { candidates[$0]?.0 }
                .first { kind.known ? self.kind(name: $0.name, arguments: $0.arguments) == kind : true } ?? process
            out.append(LocalServer(
                pid: main, members: members,
                memberStarts: Dictionary(uniqueKeysWithValues: members.compactMap { pid in
                    candidates[pid].map { (pid, $0.0.start) }
                }),
                kind: kind, ports: ports,
                exposed: listeners.contains(where: \.exposed),
                project: found?.name, projectPath: found?.path, subpath: found?.subpath,
                directory: found == nil || !kind.web ? directory.flatMap { $0 == "/" ? nil : $0 } : nil,
                command: shortCommand(name: commandSource.name, arguments: commandSource.arguments),
                memory: members.reduce(0) { $0 + (candidates[$1]?.0.memory ?? 0) },
                started: process.started))
        }
        return out.sorted { ($0.port, $0.pid) < ($1.port, $1.pid) }
    }

    /// Panel order: apps first, then databases; newest first inside each, so the one you just started is on
    /// top. Ties by port.
    static func ordered(_ servers: [LocalServer]) -> [LocalServer] {
        servers.sorted { a, b in
            if a.kind.web != b.kind.web { return a.kind.web }
            let x = a.started ?? .distantPast, y = b.started ?? .distantPast
            return x != y ? x > y : a.port < b.port
        }
    }

    /// Suffixes a database's data folder adds to the project's name (`funko-tracker-pg`, `shop_data`).
    static let dataSuffixes = ["postgresql", "postgres", "database", "mongodb", "mongo", "mysql", "redis", "data",
                               "pgdata", "pg", "db"]

    /// The project a database belongs to when its data folder lives outside it, by name: `funko-tracker-pg` in
    /// `~/.local/share` belongs to `funko-tracker` in a folder where your other projects live (`roots`).
    static func linkedProject(dataFolder: String, home: String, roots: [String], exists: (String) -> Bool)
        -> (name: String, path: String)? {
        var name = (dataFolder as NSString).lastPathComponent
        for suffix in dataSuffixes {
            for separator in ["-", "_", "."] where name.lowercased().hasSuffix(separator + suffix) {
                name = String(name.dropLast(suffix.count + 1))
            }
        }
        guard !name.isEmpty else { return nil }
        for root in roots {
            let candidate = (root as NSString).appendingPathComponent(name)
            if let found = project(of: candidate, home: home, exists: exists), found.path == candidate {
                return (found.name, found.path)
            }
        }
        return nil
    }

    // MARK: Stop

    /// The processes to signal to stop `server`, children first: its listening members, then the runners above it
    /// (`node next dev`, the `sh -c` npm uses for scripts, npm itself). The terminal's shell is never included.
    static func stopTargets(_ server: LocalServer, table: [Int32: ServerParent], listening: Set<Int32>,
                            arguments: (Int32) -> [String]) -> [Int32] {
        guard let main = table[server.pid], main.start == server.memberStarts[server.pid] else { return [] }
        var out = server.members.reversed().filter { pid in
            guard let entry = table[pid] else { return false }
            return entry.start == server.memberStarts[pid]
        }
        let children = Dictionary(grouping: table.keys) { table[$0]?.parent ?? 0 }
        var runnersByPID: [Int32: Bool] = [:]
        func isRunner(_ pid: Int32) -> Bool {
            if let known = runnersByPID[pid] { return known }
            guard let name = table[pid]?.name.lowercased() else { return false }
            let result: Bool
            if runtimes.contains(name) {
                let args = arguments(pid)
                let script = args.dropFirst().first
                let title = args.first?.split(separator: " ", maxSplits: 1) ?? []
                result = title.count == 2 && title[0] == "npm" && title[1].hasPrefix("run ")
                    || (name == "node" && script == "--watch")
                    || args.first.map { runnerScripts.contains(clean($0)) } == true
                    || script.map { !$0.hasPrefix("-") && (runnerScripts.contains(clean($0))
                        || $0.hasSuffix("/tsx/dist/cli.mjs") || $0.hasSuffix("/tsx/dist/cli.cjs")) } == true
            } else {
                result = runners.contains(name)
            }
            runnersByPID[pid] = result
            return result
        }
        func hasOtherBranch(_ pid: Int32, below child: Int32) -> Bool {
            var pending = (children[pid] ?? []).filter { $0 != child }
            var visited: Set<Int32> = [pid]
            while let other = pending.popLast() {
                guard visited.insert(other).inserted else { continue }
                let name = table[other]?.name.lowercased() ?? ""
                if listening.contains(other) || shells.contains(name) || runners.contains(name) {
                    return true
                }
                pending.append(contentsOf: children[other] ?? [])
            }
            return false
        }
        var child = server.pid
        var current = main.parent
        var hops = 0
        while current > 1, hops < 6, let entry = table[current] {
            guard let childStart = table[child]?.start, entry.start.precedesOrMatches(childStart),
                  !listening.contains(current),
                  isRunner(current) || (shells.contains(entry.name.lowercased())
                    && arguments(current).dropFirst().first == "-c"
                    && table[entry.parent]?.start.precedesOrMatches(entry.start) == true && isRunner(entry.parent)),
                  !hasOtherBranch(current, below: child) else { break }
            out.append(current)
            child = current
            current = entry.parent
            hops += 1
        }
        return out
    }

    // MARK: Homebrew

    /// The launchd job that runs `server`: the server itself, or the script that starts it (`mysqld_safe`).
    static func launchRoot(_ server: LocalServer, table: [Int32: ServerParent]) -> Int32? {
        guard let main = table[server.pid], main.start == server.memberStarts[server.pid] else { return nil }
        if main.parent == 1 { return server.pid }
        guard let parent = table[main.parent], parent.parent == 1, shells.contains(parent.name.lowercased()) else { return nil }
        return main.parent
    }

    /// The Homebrew service, if any, that launchd runs as `root`. `jobs` are the running jobs' pids by label.
    static func homebrewLabel(root: Int32, jobs: [String: Int32]) -> String? {
        jobs.first { $0.value == root && $0.key.hasPrefix("homebrew.mxcl.") }?.key
    }

    /// Where the service's plist can be: installed at login, or run once from the formula (`brew services run`).
    static func homebrewPlists(_ label: String, home: String) -> [String] {
        let formula = label.dropFirst("homebrew.mxcl.".count)
        return ["\(home)/Library/LaunchAgents/\(label).plist"]
            + ["/opt/homebrew", "/usr/local"].map { "\($0)/opt/\(formula)/\(label).plist" }
    }

    /// launchd starts the job again after any exit. With conditions (only after a crash) a normal stop lasts.
    static func alwaysRestarts(plist: Data) -> Bool {
        let job = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any]
        return job?["KeepAlive"] as? Bool == true
    }

    // MARK: Text

    static func memoryText(_ bytes: UInt64) -> String {
        let mb = Double(bytes) / 1_048_576
        if mb >= 1024 { return String(format: "%.1f GB", mb / 1024) }
        return "\(Int(mb.rounded())) MB"
    }

    /// Compact time since start: `45 s`, `12 min`, `3 h`, `2 d`.
    static func uptimeText(since start: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        if seconds < 60 { return "\(seconds) s" }
        if seconds < 3600 { return "\(seconds / 60) min" }
        if seconds < 86_400 { return "\(seconds / 3600) h" }
        return "\(seconds / 86_400) d"
    }
}
