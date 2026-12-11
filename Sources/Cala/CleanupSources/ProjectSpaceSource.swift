import Foundation

/// Offers regenerable data from main checkouts and shows the largest remaining folders.
struct ProjectSpaceSource: CleanupSource {
    let id: CleanupSourceID = .projects

    private let scan: (String) -> MainProjectScan
    private let empty: (String, [WorktreeRegenerableDir], [String]?) -> (emptied: [String], problems: [String])
    private let bytes: ([String], [String], () -> Bool) -> Int64

    init(scan: @escaping (String) -> MainProjectScan = WorktreeCleanupCore.scanMainProject,
         empty: @escaping (String, [WorktreeRegenerableDir], [String]?) -> (emptied: [String], problems: [String]) = WorktreeCleanupCore.emptyMainProject,
         measure: @escaping ([String], [String], () -> Bool) -> Int64 = CleanupMeasure.exact) {
        self.scan = scan
        self.empty = empty
        bytes = measure
    }

    private struct ScannedProject {
        let project: DiscoveredProject
        let scan: MainProjectScan
        let regenerable: [WorktreeRegenerableDir]
    }

    func discover(_ ctx: CleanupContext) -> [CleanupRow] {
        guard !ctx.projects.isEmpty, !ctx.isCancelled() else { return [] }
        let paths = CleanupDiscoveryPaths(home: ctx.home)
        let claimed = (ctx.claimed + CacheSourceSupport.protectedDataPaths(ctx)).map(WorktreeCleanupCore.realPath)
        let busy = ctx.busyPaths()?.map(WorktreeCleanupCore.realPath)
        let projects = parallelMap(Array(ctx.projects.prefix(CleanupLimits.maxProjects)), ctx.isCancelled) { project -> ScannedProject? in
            guard let directory = paths.directory(project.repoRoot), directory.path == project.repoRoot else { return nil }
            var result = scan(project.repoRoot)
            guard result.repoRoot == project.repoRoot else { return nil }
            let regenerable = result.error == nil ? result.regenerable.filter {
                safeDirectory($0.path, in: result.repoRoot, paths: paths)
            } : []
            let cutoff = ctx.now.addingTimeInterval(-CleanupLimits.projectQuiet)
            if !regenerable.isEmpty, let activity = result.lastActivity, activity < cutoff,
               (project.lastOpened ?? .distantPast) < cutoff {
                let newest = CleanupDiscoveryPaths.newestModification(
                    in: directory.path, cutoff: cutoff, excluding: Set(regenerable.map(\.path)), isCancelled: ctx.isCancelled
                )
                result.lastActivity = newest.map { max(activity, $0) }
            }
            return .init(project: project, scan: result, regenerable: regenerable)
        }
        guard !ctx.isCancelled() else { return [] }
        let rows = projects.compactMap { projectRow($0, claimed: claimed, busy: busy, ctx: ctx) }
        let big = largeFolders(projects, paths: paths, claimed: claimed, ctx: ctx)
        return ctx.isCancelled() ? [] : rows + big
    }

    private func projectRow(_ project: ScannedProject, claimed: [String], busy: [String]?,
                            ctx: CleanupContext) -> CleanupRow? {
        let root = project.scan.repoRoot
        let title = URL(fileURLWithPath: root).lastPathComponent
        let lastUsed = [project.scan.lastActivity, project.project.lastOpened].compactMap { $0 }.max()
        if let error = project.scan.error {
            return .init(id: "projects:" + root, source: .projects, title: title,
                         detail: tx("Could not check the project folder.", "No se pudo revisar la carpeta del proyecto."), warning: error,
                         paths: [root], safety: .showOnly, recognized: false, autoMarkable: false,
                         lastUsed: lastUsed, operation: .none, revealPath: root)
        }

        let dirs = project.regenerable.filter { dir in
            !claimed.contains { overlaps(dir.path, $0) }
        }
        guard !dirs.isEmpty else { return nil }
        let roots = dirs.map(\.path)
        let local = ctx.sameVolumeAsHome(root) && roots.allSatisfy(ctx.sameVolumeAsHome)
        let blocked: String?
        if !local {
            blocked = tx("These folders are on another volume.", "Estas carpetas están en otro volumen.")
        } else if let busy {
            blocked = roots.contains { inUse($0, busy: busy) } ? tx("Some folders are in use.", "Hay carpetas en uso.") : nil
        } else {
            blocked = tx("Could not check which folders are in use.", "No se pudo comprobar qué carpetas están en uso.")
        }
        let quiet = project.scan.lastActivity != nil
            && lastUsed.map { ctx.now.timeIntervalSince($0) > CleanupLimits.projectQuiet } == true
        let kinds = Set(dirs.map(\.kind)).sorted().joined(separator: ", ")
        return .init(id: "projects:" + root, source: .projects, title: title,
                     detail: tx("These folders can be regenerated as you work on the project. ", "Puedes volver a generar estas carpetas al trabajar en el proyecto. ") + kinds,
                     paths: roots, measureRoots: roots, safety: local ? .safe : .showOnly, recognized: true,
                     autoMarkable: quiet && blocked == nil, blockedReason: blocked, lastUsed: lastUsed,
                     operation: local ? .projectRegenerable(repoRoot: root, dirs: dirs) : .none, revealPath: root)
    }

    private func largeFolders(_ projects: [ScannedProject], paths: CleanupDiscoveryPaths, claimed: [String],
                              ctx: CleanupContext) -> [CleanupRow] {
        let excluded = claimed + projects.flatMap { $0.regenerable.map(\.path) }
        var candidates = Set<String>()
        for project in projects where project.scan.error == nil {
            guard !ctx.isCancelled() else { return [] }
            let root = project.scan.repoRoot
            let shallowUntracked = project.scan.untrackedDirs.filter {
                guard let relative = WorktreeCleanupCore.relative($0, to: root) else { return false }
                return relative.split(separator: "/").count <= 3
            }
            for folder in project.scan.otherIgnoredDirs + shallowUntracked {
                guard !ctx.isCancelled() else { return [] }
                if safeDirectory(folder, in: root, paths: paths),
                   !excluded.contains(where: { CleanupDiscoveryPaths.contains(folder, in: $0) }) {
                    candidates.insert(folder)
                }
            }
        }

        let rows = parallelMap(candidates.sorted(), ctx.isCancelled) { folder -> CleanupRow? in
            let excluding = excluded.filter { CleanupDiscoveryPaths.contains($0, in: folder) }
            let count = bytes([folder], excluding, ctx.isCancelled)
            guard count >= CleanupLimits.bigFolderMinimum else { return nil }
            return .init(id: "bigFolders:" + folder, source: .bigFolders,
                         title: URL(fileURLWithPath: folder).lastPathComponent,
                         detail: tx("Project folder. You can review it in Finder.", "Carpeta del proyecto. Puedes revisarla en Finder."),
                         paths: [folder], measureRoots: [folder], measureExcluding: excluding,
                         safety: .showOnly, recognized: false, autoMarkable: false,
                         estimate: .init(bytes: count, kind: .exact), operation: .none, revealPath: folder)
        }
        return Array(rows.sorted {
            let left = $0.estimate?.bytes ?? 0
            let right = $1.estimate?.bytes ?? 0
            return left == right ? $0.id < $1.id : left > right
        }.prefix(CleanupLimits.bigFolderCount))
    }

    func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? {
        guard !ctx.isCancelled(), !row.measureRoots.isEmpty else { return nil }
        if row.source == .bigFolders, let estimate = row.estimate { return estimate }
        let measured = bytes(row.measureRoots, row.measureExcluding, ctx.isCancelled)
        return ctx.isCancelled() ? nil : .init(bytes: measured, kind: .exact)
    }

    func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult {
        let unavailable = CleanupRunResult(rowID: row.id, done: false, problems: [tx("The project folder is no longer available.", "La carpeta del proyecto ya no está disponible.")])
        guard !ctx.isCancelled(), row.source == .projects, row.isSelectable,
              case let .projectRegenerable(root, planned) = row.operation, !planned.isEmpty,
              row.id == "projects:" + root, ctx.projects.contains(where: { $0.repoRoot == root }),
              ctx.sameVolumeAsHome(root) else { return unavailable }
        let paths = CleanupDiscoveryPaths(home: ctx.home)
        guard paths.directory(root)?.path == root else { return unavailable }
        let fresh = scan(root)
        guard fresh.repoRoot == root, fresh.error == nil, !ctx.isCancelled() else { return unavailable }
        guard let busy = ctx.busyPaths()?.map(WorktreeCleanupCore.realPath) else {
            return .init(rowID: row.id, done: false, problems: [tx("Could not check which folders are in use.", "No se pudo comprobar qué carpetas están en uso.")])
        }

        let claimed = (ctx.claimed + CacheSourceSupport.protectedDataPaths(ctx)).map(WorktreeCleanupCore.realPath)
        var allowed: [WorktreeRegenerableDir] = []
        var problems: [String] = []
        for dir in planned {
            guard !inUse(dir.path, busy: busy) else {
                problems.append(tx("\(dir.path) is in use.", "\(dir.path) está en uso."))
                continue
            }
            guard fresh.regenerable.contains(dir),
                  safeDirectory(dir.path, in: root, paths: paths), ctx.sameVolumeAsHome(dir.path),
                  !claimed.contains(where: { overlaps(dir.path, $0) }) else {
                problems.append(tx("\(dir.path) changed since it was checked.", "\(dir.path) cambió desde la revisión."))
                continue
            }
            if !allowed.contains(dir) { allowed.append(dir) }
        }
        if !allowed.isEmpty, !ctx.isCancelled() {
            let result = empty(root, allowed, busy)
            problems += result.problems
            if result.problems.isEmpty && !allowed.allSatisfy({ result.emptied.contains($0.path) }) {
                problems.append(tx("Some folders could not be emptied.", "Algunas carpetas no se pudieron vaciar."))
            }
        }
        return .init(rowID: row.id, done: problems.isEmpty && !ctx.isCancelled(), problems: problems)
    }

    private func safeDirectory(_ path: String, in root: String, paths: CleanupDiscoveryPaths) -> Bool {
        WorktreeCleanupCore.relative(path, to: root) != nil && paths.directory(path)?.path == path
    }

    private func overlaps(_ lhs: String, _ rhs: String) -> Bool {
        CacheSourceSupport.overlaps(lhs, any: [rhs])
    }

    private func inUse(_ root: String, busy: [String]) -> Bool {
        busy.contains { CleanupDiscoveryPaths.contains($0, in: root) }
    }

    private func parallelMap<Input, Output>(_ inputs: [Input], _ isCancelled: () -> Bool,
                                            _ transform: (Input) -> Output?) -> [Output] {
        let workers = min(inputs.count, CleanupLimits.parallelMeasures)
        guard workers > 0 else { return [] }
        let lock = NSLock()
        var results = Array<Output?>(repeating: nil, count: inputs.count)
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            for index in stride(from: worker, to: inputs.count, by: workers) {
                guard !isCancelled() else { return }
                let result = transform(inputs[index])
                lock.lock()
                results[index] = result
                lock.unlock()
            }
        }
        return results.compactMap { $0 }
    }
}
