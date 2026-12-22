import Foundation

let start = ServerStart(seconds: 0, microseconds: 1)
var failures = 0
func expect<T: Equatable>(_ name: String, _ actual: T, _ expected: T) {
    if actual == expected { print("PASS \(name)") } else { print("FAIL \(name): \(actual) != \(expected)"); failures += 1 }
}

func proc(_ pid: Int32, parent: Int32 = 1, _ name: String, path: String? = nil, args: [String] = [], dir: String? = nil,
          ports: [Int] = [], exposed: Bool = false, memory: UInt64 = 100 << 20) -> ServerProcess {
    ServerProcess(pid: pid, parent: parent, name: name, path: path ?? "/opt/homebrew/bin/\(name)", arguments: args,
                  directory: dir, started: Date(timeIntervalSince1970: 0), start: start, memory: memory,
                  listeners: ports.map { ServerListener(port: $0, exposed: exposed) })
}

let files: Set<String> = [
    "/Users/Shared/Proyectos/funko/.git", "/Users/Shared/Proyectos/funko/package.json",
    "/Users/Shared/Proyectos/mono/.git", "/Users/Shared/Proyectos/mono/apps/web/package.json",
    "/Users/me/code/loose/package.json",
]
let exists: (String) -> Bool = { files.contains($0) }
let home = "/Users/me"

// MARK: Kind
expect("next dev is Next.js", ServersLogic.kind(name: "node", arguments: ["node", "/x/node_modules/.bin/next", "dev"]).label, "Next.js")
expect("next-server title is Next.js", ServersLogic.kind(name: "node", arguments: ["next-server (v15.1.0)"]).label, "Next.js")
expect("vite", ServersLogic.kind(name: "node", arguments: ["node", "/x/node_modules/vite/bin/vite.js"]).label, "Vite")
expect("export is not Expo", ServersLogic.kind(name: "node", arguments: ["node", "export.js"]).label, "Node.js")
expect("postgres is a database", ServersLogic.kind(name: "postgres", arguments: ["postgres", "-D", "/d"]).web, false)
expect("postgres scheme", ServersLogic.kind(name: "postgres", arguments: []).scheme, "postgresql")
expect("django", ServersLogic.kind(name: "python3.12", arguments: ["python3", "manage.py", "runserver"]).label, "Django")
expect("plain node is generic", ServersLogic.kind(name: "node", arguments: ["node", "server.js"]).known, false)

// MARK: Command
expect("short next dev", ServersLogic.shortCommand(name: "node", arguments: ["node", "/x/node_modules/.bin/next", "dev"]), "next dev")
expect("short vite", ServersLogic.shortCommand(name: "node", arguments: ["node", "/x/node_modules/vite/bin/vite.js", "--port", "5173"]), "vite")
expect("short title", ServersLogic.shortCommand(name: "node", arguments: ["next-server (v15.1.0)"]), "next-server (v15.1.0)")
expect("short postgres keeps the data folder",
       ServersLogic.shortCommand(name: "postgres", arguments: ["/opt/x/bin/postgres", "-D", "/Users/me/.local/share/funko-pg", "-p", "4032"]),
       "postgres funko-pg")
expect("short python -m", ServersLogic.shortCommand(name: "python3", arguments: ["python3", "-m", "http.server", "8000"]), "http.server")
expect("short redis command keeps the executable",
       ServersLogic.shortCommand(name: "redis-server", arguments: ["redis-server", "--requirepass", "PLACEHOLDER"]), "redis-server")
expect("short node command keeps the script and subcommand",
       ServersLogic.shortCommand(name: "node", arguments: ["node", "--token", "PLACEHOLDER", "server.js", "dev"]), "server dev")
expect("short command omits private options with either syntax",
       ServersLogic.shortCommand(name: "node", arguments: ["node", "server.js", "--api-key", "PLACEHOLDER", "--auth=VALUE", "dev"]), "server dev")

// MARK: Project
expect("git root wins", ServersLogic.project(of: "/Users/Shared/Proyectos/mono/apps/web", home: home, exists: exists)?.name, "mono")
expect("subpath inside the repo", ServersLogic.project(of: "/Users/Shared/Proyectos/mono/apps/web", home: home, exists: exists)?.subpath, "apps/web")
expect("root has no subpath", ServersLogic.project(of: "/Users/Shared/Proyectos/funko", home: home, exists: exists)?.subpath, nil)
expect("package folder without git", ServersLogic.project(of: "/Users/me/code/loose/src", home: home, exists: exists)?.name, "loose")
expect("home is not a project", ServersLogic.project(of: "/Users/me", home: home, exists: { _ in true })?.name, nil)
expect("root is not a project", ServersLogic.project(of: "/", home: home, exists: { _ in true })?.name, nil)

// MARK: Build
let table = [
    proc(10, "zsh", args: ["-zsh"]),
    proc(11, parent: 10, "node", args: ["npm run dev"]),
    proc(12, parent: 11, "bash", args: ["sh", "-c", "next dev"]),
    proc(13, parent: 12, "node", args: ["node", "/x/.bin/next", "dev"], dir: "/Users/Shared/Proyectos/funko", ports: [3000], exposed: true),
    proc(14, parent: 13, "node", args: ["next-server (v15.1.0)"], dir: "/Users/Shared/Proyectos/funko", ports: [53001]),
    proc(20, "postgres", args: ["postgres", "-D", "/Users/me/.local/share/funko-pg"], dir: "/Users/me/.local/share/funko-pg", ports: [5432, 5432]),
    proc(30, "ControlCenter", path: "/System/Library/CoreServices/ControlCenter.app/Contents/MacOS/ControlCenter", dir: "/", ports: [5000]),
    proc(31, "claude", path: "/Users/me/Library/Application Support/Claude/claude.app/Contents/MacOS/claude",
         dir: "/Users/Shared/Proyectos/funko", ports: [50005]),
    proc(32, "node", args: ["node", "helper.js"], dir: "/", ports: [4000]),
    proc(33, "node", args: ["node", "server.js"], dir: "/Users/me/code/loose", ports: [8080]),
    proc(34, "figma_agent", path: "/Users/me/Library/Application Support/Figma/FigmaAgent.app/Contents/MacOS/figma_agent", dir: "/", ports: [44950]),
    proc(35, "com.docker.backend", path: "/Applications/Docker.app/Contents/MacOS/com.docker.backend", dir: "/", ports: [6379]),
    proc(99, "Cala", path: "/Applications/Cala.app/Contents/MacOS/Cala", dir: "/", ports: [9999]),
]
let servers = ServersLogic.servers(table, ownPID: 99, home: home, roots: ["/Users/Shared/Proyectos"], exists: exists)
expect("only real servers", servers.map(\.pid), [13, 20, 33])
let next = servers.first { $0.pid == 13 }
expect("next-server folds into next dev", next?.members, [13, 14])
expect("folded ports", next?.ports, [3000, 53001])
expect("main port is the lowest", next?.port, 3000)
expect("folded kind", next?.kind.label, "Next.js")
expect("folded memory", next?.memory, 200 << 20)
expect("exposed", next?.exposed, true)
expect("project", next?.project, "funko")
expect("url", next?.url?.absoluteString, "http://localhost:3000")
let pg = servers.first { $0.pid == 20 }
expect("duplicate v4/v6 ports collapse", pg?.ports, [5432])
expect("database has no browser url", pg?.url, nil)
expect("database address", pg?.address, "postgresql://localhost:5432")
expect("database keeps its data folder", pg?.directory, "/Users/me/.local/share/funko-pg")
expect("database links to its project by folder name", pg?.project, "funko")
expect("linked database opens the project folder", pg?.folder, "/Users/Shared/Proyectos/funko")
expect("linked database title is the project", pg?.name, "funko")
expect("linked database line says what it is", pg?.context, "PostgreSQL")
let unlinked = ServersLogic.servers(table, ownPID: 99, home: home, exists: exists).first { $0.pid == 20 }
expect("without project roots it stays loose", unlinked?.project, nil)
expect("loose database title is what it is", unlinked?.name, "PostgreSQL")
expect("loose database line shows its folder", unlinked?.context, "funko-pg")
expect("strip data suffixes", ServersLogic.linkedProject(dataFolder: "/d/funko_db", home: home,
       roots: ["/Users/Shared/Proyectos"], exists: exists)?.name, "funko")
expect("no project of that name", ServersLogic.linkedProject(dataFolder: "/d/shop-pg", home: home,
       roots: ["/Users/Shared/Proyectos"], exists: exists)?.name, nil)
let mono = LocalServer(pid: 50, members: [50], memberStarts: [50: start], kind: .web("Next.js"), ports: [3000], exposed: false, project: "mono",
                       projectPath: "/Users/Shared/Proyectos/mono", subpath: "apps/web", directory: nil, command: "next dev",
                       memory: 0, started: nil)
expect("monorepo app title is its folder", mono.name, "web")
expect("monorepo app line names the repo", mono.context, "Next.js · mono")
expect("generic node inside a project counts", servers.first { $0.pid == 33 }?.kind.label, "Node.js")

// MARK: Order
func server(_ pid: Int32, web: Bool, started: TimeInterval, port: Int = 1) -> LocalServer {
    LocalServer(pid: pid, members: [pid], memberStarts: [pid: start], kind: web ? .web("Vite") : .database("Redis", "redis"), ports: [port],
                exposed: false, project: nil, projectPath: nil, subpath: nil, directory: nil, command: "", memory: 0,
                started: Date(timeIntervalSince1970: started))
}
expect("apps first, newest first", ServersLogic.ordered([server(1, web: false, started: 9), server(2, web: true, started: 1),
                                                          server(3, web: true, started: 5)]).map(\.pid), [3, 2, 1])

// MARK: Stop targets
func stopTargets(_ server: LocalServer, _ processes: [ServerProcess],
                 changed: [Int32: ServerParent] = [:]) -> [Int32] {
    var parents = Dictionary(uniqueKeysWithValues: processes.map { ($0.pid, ServerParent(parent: $0.parent, name: $0.name, start: $0.start)) })
    parents.merge(changed) { _, replacement in replacement }
    let listening = Set(processes.filter { !$0.listeners.isEmpty }.map(\.pid))
    return ServersLogic.stopTargets(server, table: parents, listening: listening) { pid in
        processes.first { $0.pid == pid }?.arguments ?? []
    }
}
expect("stop walks up runners, never the shell", next.map { stopTargets($0, table) }, [14, 13, 12, 11])
expect("database stops alone", pg.map { stopTargets($0, table) }, [20])
let vscodeShell = [proc(40, "zsh"), proc(41, parent: 40, "bash"), proc(42, parent: 41, "node")]
let lone = LocalServer(pid: 42, members: [42], memberStarts: [42: start], kind: .runtime("Node.js"), ports: [1], exposed: false, project: nil,
                       projectPath: nil, subpath: nil, directory: nil, command: "", memory: 0, started: nil)
expect("a shell not run by a runner stays", stopTargets(lone, vscodeShell), [42])
let shared = [proc(40, "node", args: ["node", "supervisor.js"]), proc(42, parent: 40, "node", ports: [3000]),
              proc(43, parent: 40, "node", ports: [4000])]
expect("shared node supervisor stays", stopTargets(lone, shared), [42])
let pnpm = proc(40, "node", args: ["node", "/tools/pnpm.cjs", "-r", "dev"])
let children = [proc(41, parent: 40, "bash", args: ["sh", "-c", "node web.js"]), proc(42, parent: 41, "node", ports: [3000]),
                proc(43, parent: 40, "bash"), proc(44, parent: 43, "node", ports: [4000])]
expect("recursive pnpm stays", stopTargets(lone, [pnpm] + children), [42, 41])
expect("esbuild helper does not make runner shared",
       stopTargets(lone, [pnpm] + children.prefix(2) + [proc(45, parent: 40, "esbuild")]), [42, 41, 40])
let agent = [proc(38, "node", args: ["node", "agent.js"]), proc(39, parent: 38, "zsh"),
             proc(40, parent: 39, "node", args: ["node", "/tools/npm-cli.js", "run", "dev"])]
expect("stopping npm leaves its caller alone", stopTargets(lone, agent + children.prefix(2)), [42, 41, 40])
let later = ServerStart(seconds: 0, microseconds: 2)
expect("replaced main is skipped with its new ancestors",
       next.map { stopTargets($0, table, changed: [13: ServerParent(parent: 11, name: "node", start: later)]) }, [])
expect("replaced worker is skipped",
       next.map { stopTargets($0, table, changed: [14: ServerParent(parent: 13, name: "node", start: later)]) }, [13, 12, 11])

let supervisor = [proc(40, "node", args: ["node", "supervisor.js"], dir: "/Users/me/code/loose", ports: [9229]),
                  proc(42, parent: 40, "node", args: ["node", "vite"], ports: [3000]),
                  proc(43, parent: 40, "node", args: ["node", "vite"], ports: [4000])]
let supervised = ServersLogic.servers(supervisor, ownPID: 99, home: home, exists: exists)
expect("listeners under a supervisor keep separate targets",
       supervised.first { $0.port == 3000 }.map { stopTargets($0, supervisor) }, [42])
expect("a runner with another node job stays",
       stopTargets(lone, [pnpm] + children.prefix(2) + [proc(46, parent: 40, "node", args: ["node", "api.js"])]), [42, 41])
expect("an interactive shell under a package manager stays",
       stopTargets(lone, [pnpm, proc(41, parent: 40, "zsh", args: ["-zsh"]), children[1]]), [42])
let watcher = proc(41, parent: 40, "node", args: ["node", "/app/node_modules/tsx/dist/cli.mjs", "watch", "app.ts"])
expect("tsx watch under npm stops with its server", stopTargets(lone, [agent[2], watcher, children[1]]), [42, 41, 40])
let nodeWatch = proc(41, parent: 40, "node", args: ["node", "--watch", "app.js"])
expect("node watch under npm stops with its server", stopTargets(lone, [agent[2], nodeWatch, children[1]]), [42, 41, 40])
let watchCaller = proc(41, parent: 40, "node", args: ["node", "agent.js", "--watch"])
expect("a script option does not make its caller a watcher", stopTargets(lone, [agent[2], watchCaller, children[1]]), [42])
for name in ["tmux", "screen", "Code Helper", "claude", "codex", "turbo", "foreman", "concurrently"] {
    expect("leave \(name) running", stopTargets(lone, [proc(40, name)] + children.prefix(2)), [42])
}
expect("launchd is never a target", stopTargets(lone, [proc(42, "node")]), [42])
expect("missing main is skipped", stopTargets(lone, [pnpm]), [])
expect("a newer parent is skipped", stopTargets(lone, [pnpm] + children.prefix(2),
       changed: [40: ServerParent(parent: 1, name: "node", start: later)]), [42])

// MARK: Text
expect("memory MB", ServersLogic.memoryText(412 << 20), "412 MB")
expect("memory GB", ServersLogic.memoryText(3 << 29), "1.5 GB")
// MARK: Homebrew
func launchRoot(_ parents: [Int32: (Int32, String)], started: ServerStart = start) -> Int32? {
    ServersLogic.launchRoot(server(70, web: false, started: 0),
                            table: parents.mapValues { ServerParent(parent: $0.0, name: $0.1, start: started) })
}
expect("a server run by launchd is its own job", launchRoot([70: (1, "redis-server")]), 70)
expect("a server under its start script belongs to the script's job", launchRoot([70: (71, "mysqld"), 71: (1, "bash")]), 71)
expect("a server in a terminal kept by a service is not its job",
       launchRoot([70: (71, "redis-server"), 71: (72, "zsh"), 72: (1, "tmux")]), nil)
expect("a server started by another service is not its job", launchRoot([70: (71, "redis-server"), 71: (1, "skhd")]), nil)
expect("a reused process ID is not the server",
       launchRoot([70: (1, "redis-server")], started: ServerStart(seconds: 9, microseconds: 0)), nil)
let jobs: [String: Int32] = ["homebrew.mxcl.redis": 70, "com.example.db": 71]
expect("finds the Homebrew service", ServersLogic.homebrewLabel(root: 70, jobs: jobs), "homebrew.mxcl.redis")
expect("ignores other launchd jobs", ServersLogic.homebrewLabel(root: 71, jobs: jobs), nil)
expect("looks for the service's plist", ServersLogic.homebrewPlists("homebrew.mxcl.postgresql@17", home: "/Users/me"),
       ["/Users/me/Library/LaunchAgents/homebrew.mxcl.postgresql@17.plist",
        "/opt/homebrew/opt/postgresql@17/homebrew.mxcl.postgresql@17.plist",
        "/usr/local/opt/postgresql@17/homebrew.mxcl.postgresql@17.plist"])
func restarts(_ job: [String: Any]) -> Bool {
    ServersLogic.alwaysRestarts(plist: try! PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0))
}
expect("a kept service starts again", restarts(["KeepAlive": true]), true)
expect("a service not kept stays stopped", restarts(["KeepAlive": false]) || restarts(["RunAtLoad": true]), false)
expect("a service kept only after a crash stays stopped", restarts(["KeepAlive": ["SuccessfulExit": false]]), false)
expect("an unreadable plist says nothing", ServersLogic.alwaysRestarts(plist: Data("x".utf8)), false)

let now = Date(timeIntervalSince1970: 100_000)
expect("uptime s", ServersLogic.uptimeText(since: now.addingTimeInterval(-45), now: now), "45 s")
expect("uptime min", ServersLogic.uptimeText(since: now.addingTimeInterval(-720), now: now), "12 min")
expect("uptime h", ServersLogic.uptimeText(since: now.addingTimeInterval(-3 * 3600 - 5), now: now), "3 h")
expect("uptime d", ServersLogic.uptimeText(since: now.addingTimeInterval(-2 * 86_400), now: now), "2 d")

if failures > 0 { print("\(failures) failed"); exit(1) }
print("All servers checks passed")
