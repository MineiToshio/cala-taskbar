import Foundation

enum NeonQuotaReader {
    enum Command: Equatable {
        case organizations, projects(orgID: String), project(id: String)

        var arguments: [String]? {
            let args: [String]
            switch self {
            case .organizations:
                args = ["orgs", "list"]
            case .projects(let orgID):
                guard NeonQuota.validID(orgID) else { return nil }
                args = ["projects", "list", "--org-id", orgID]
            case .project(let id):
                guard NeonQuota.validID(id) else { return nil }
                args = ["projects", "get", id]
            }
            return args + ["-o", "json", "--no-analytics"]
        }
    }

    struct Tool: Equatable, Sendable {
        let path: String
        let searchPath: [String]
        var name: String { (path as NSString).lastPathComponent }
    }

    enum Outcome: Equatable, Sendable {
        case success(NeonQuota.Snapshot, tool: Tool)
        case failure(NeonProblem)
        case incomplete(NeonQuota.Snapshot, tool: Tool, problem: NeonProblem)
        case cancelled
    }

    private static let emptyEnvironment = LoginEnvironment(path: [], variables: [:])
    private static let systemPath = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
    private static let forwardedKeys = ["TMPDIR", "USER", "LOGNAME", "XDG_CONFIG_HOME",
                                        "NEON_CONFIG_DIR", "NEONCTL_CONFIG_DIR", "NEON_PROFILE"]

    /// Deep lookup also refreshes PATH when the shallow result cannot start its Node interpreter.
    static func locate(home: String, deep: Bool, runner: ToolRunning = ToolProcess.live) -> Tool? {
        locate(home: home, deep: deep, runner: runner, developerTools: WorktreeGit.available,
               inherited: ProcessInfo.processInfo.environment)
    }

    static func locate(home: String, deep: Bool, runner: ToolRunning, developerTools: Bool,
                       inherited: [String: String], shellName: (() -> String?)? = nil) -> Tool? {
        var environment = emptyEnvironment
        if deep {
            let filtered = inherited.filter { $0.key == "PATH" || ["USER", "LOGNAME", "TMPDIR"].contains($0.key) }
            if let shellName {
                environment = LoginEnvironment.load(home: home, runner: runner, developerToolsInstalled: developerTools,
                                                    inherited: filtered, shellName: shellName, usesCache: false)
            } else {
                environment = LoginEnvironment.load(home: home, runner: runner, developerToolsInstalled: developerTools,
                                                    inherited: filtered, usesCache: false)
            }
        }
        let locator = ToolLocator(environment: environment, home: home, developerToolsInstalled: developerTools)
        return resolveTool(loginPath: environment.path, executable: locator.executable)
    }

    static func executable(_ tool: Tool) -> Bool {
        guard tool.path.hasPrefix("/"),
              let attributes = try? FileManager.default.attributesOfItem(
                atPath: URL(fileURLWithPath: tool.path).resolvingSymlinksInPath().path),
              attributes[.type] as? FileAttributeType == .typeRegular else { return false }
        return FileManager.default.isExecutableFile(atPath: tool.path)
    }

    /// Settings only reports files it can see. The real reader checks launchability before using them.
    static func locateOnDisk(home: String) -> Tool? {
        let locator = ToolLocator(environment: emptyEnvironment, home: home, developerToolsInstalled: true)
        return resolveTool(loginPath: [], executable: locator.executable)
    }

    static func resolveTool(loginPath: [String], executable: (String) -> String?) -> Tool? {
        guard let path = executable("neonctl") ?? executable("neon") else { return nil }
        let directory = (path as NSString).deletingLastPathComponent
        let node = executable("node").map { ($0 as NSString).deletingLastPathComponent }
        let paths = [directory] + [node].compactMap { $0 } + loginPath + systemPath
        var seen = Set<String>()
        return Tool(path: path, searchPath: paths.filter { seen.insert($0).inserted })
    }

    /// Blocking. The store runs this on a detached utility task.
    static func read(cached: Tool?, previous: NeonQuota.Snapshot?, home: String,
                     inherited: [String: String], runner: ToolRunning,
                     locate: (_ deep: Bool) -> Tool?, now: () -> Date,
                     isCancelled: () -> Bool) -> Outcome {
        read(cached: cached, previous: previous, home: home, inherited: inherited, runner: runner,
             locate: locate, now: now, isCancelled: isCancelled, uptime: { ProcessInfo.processInfo.systemUptime })
    }

    static func read(cached: Tool?, previous: NeonQuota.Snapshot?, home: String,
                     inherited: [String: String], runner: ToolRunning,
                     locate: (_ deep: Bool) -> Tool?, now: () -> Date, isCancelled: () -> Bool,
                     uptime: () -> TimeInterval, isExecutable: (Tool) -> Bool = executable) -> Outcome {
        let deadline = uptime() + 240

        func checkCancellation() throws {
            if isCancelled() { throw CancellationError() }
        }

        do {
            try checkCancellation()
            let shallow = cached.flatMap { isExecutable($0) ? $0 : nil } ?? locate(false)
            guard var tool = shallow ?? locate(true) else {
                try checkCancellation()
                return .failure(.toolMissing)
            }
            try checkCancellation()
            guard let cwd = ToolProcess.makeWorkingDirectory() else { return .failure(.unexpected) }
            defer { try? FileManager.default.removeItem(atPath: cwd) }

            func execute(_ command: Command, willRun: () -> Void = {}) throws -> Data {
                try checkCancellation()
                let remaining = deadline - uptime()
                guard remaining > 0 else { throw NeonProblem.timeout }
                guard let args = command.arguments else { throw NeonProblem.unexpected }
                var environment = inherited.filter { forwardedKeys.contains($0.key) }
                environment["HOME"] = home
                environment["PATH"] = tool.searchPath.joined(separator: ":")
                environment["CI"] = "true"
                environment["NO_COLOR"] = "1"
                let task = ToolCommand(executable: tool.path, arguments: args, timeout: min(30, remaining),
                                       stdoutLimit: 4 * 1024 * 1024)
                willRun()
                let output = runner.run(task, environment: environment, cwd: cwd, isCancelled: isCancelled)
                try checkCancellation()
                guard output.stdoutComplete else { throw NeonProblem.unexpected }
                if let problem = NeonQuota.problem(status: output.status, stderr: output.stderr,
                                                   timedOut: output.timedOut, launchFailed: output.launchFailed) {
                    throw problem
                }
                return Data(output.stdout.utf8)
            }

            let orgData: Data
            do {
                orgData = try execute(.organizations)
            } catch NeonProblem.nodeMissing where shallow != nil && uptime() < deadline {
                try checkCancellation()
                if let found = locate(true) { tool = found }
                orgData = try execute(.organizations)
            }
            let orgs = try NeonQuota.organizations(orgData)
            let previousProjects = previous?.projects ?? []
            let previousByOrg = Dictionary(grouping: previousProjects, by: \.orgID)
            let previousByID = Dictionary(previousProjects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var confirmed = Set<String>()
            var unconfirmed: [(project: NeonQuota.Project, org: NeonQuota.Organization)] = []
            var projects: [NeonQuota.Project] = []
            var pending: [(index: Int, entry: NeonQuota.ListedProject, org: NeonQuota.Organization)] = []
            var unreadOrgs = 0
            var unreadProjects = 0
            var firstFailure: NeonProblem?
            var readAny = orgs.isEmpty

            func notePartial(_ error: Error) throws {
                try checkCancellation()
                let problem = error as? NeonProblem ?? .unexpected
                switch problem {
                case .timeout, .unexpected:
                    if firstFailure == nil { firstFailure = problem }
                case .signedOut, .offline, .rateLimited, .nodeMissing, .nodeOutdated, .toolMissing:
                    throw problem
                }
            }

            func retained(_ previous: NeonQuota.Project, in org: NeonQuota.Organization) -> NeonQuota.Project {
                var project = previous
                let plan = NeonQuota.plan(project: nil, organization: org.plan)
                project.plan = plan == .free && previous.readAt != nil && previous.plan != .free ? .unknown : plan
                if previous.orgID != org.id {
                    project.transferBytes = nil
                    project.computeSeconds = nil
                    project.cycle = nil
                    project.readAt = nil
                }
                project.orgID = org.id
                project.orgName = org.name
                project.lastReadFailed = true
                return project
            }

            for org in orgs {
                let listed: [NeonQuota.ListedProject]
                do {
                    listed = try NeonQuota.projectList(execute(.projects(orgID: org.id)))
                } catch {
                    try notePartial(error)
                    unreadOrgs += 1
                    unconfirmed += (previousByOrg[org.id] ?? []).map { ($0, org) }
                    continue
                }
                if listed.isEmpty { readAny = true }
                for entry in listed where confirmed.insert(entry.id).inserted {
                    let plan = NeonQuota.plan(project: nil, organization: org.plan)
                    let fallback = previousByID[entry.id].map { retained($0, in: org) } ?? NeonQuota.Project(
                        id: entry.id, name: entry.name, orgID: org.id, orgName: org.name, plan: plan,
                        transferBytes: nil, computeSeconds: nil, cycle: nil, readAt: nil, lastReadFailed: true
                    )
                    pending.append((projects.count, entry, org))
                    projects.append(fallback)
                }
            }
            for (project, org) in unconfirmed where confirmed.insert(project.id).inserted {
                projects.append(retained(project, in: org))
            }
            // Keep the attempt time even when every command failed. A timeout goes to the
            // back of the queue instead of repeatedly outranking projects we never reached.
            pending.sort {
                let lhs = projects[$0.index].lastAttemptAt ?? projects[$0.index].readAt ?? .distantPast
                let rhs = projects[$1.index].lastAttemptAt ?? projects[$1.index].readAt ?? .distantPast
                return lhs == rhs ? $0.index < $1.index : lhs < rhs
            }
            for (index, entry, org) in pending {
                do {
                    let data = try execute(.project(id: entry.id)) { projects[index].lastAttemptAt = now() }
                    projects[index] = try NeonQuota.project(data, listed: entry, org: org, readAt: now())
                    readAny = true
                } catch {
                    try notePartial(error)
                    unreadProjects += 1
                }
            }
            try checkCancellation()
            let snapshot = NeonQuota.Snapshot(projects: projects, orgCount: orgs.count, unreadProjects: unreadProjects,
                                              unreadOrgs: unreadOrgs, readAt: readAny ? now() : previous?.readAt)
            if !readAny, let firstFailure { return .incomplete(snapshot, tool: tool, problem: firstFailure) }
            return .success(snapshot, tool: tool)
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .failure(error as? NeonProblem ?? .unexpected)
        }
    }
}
