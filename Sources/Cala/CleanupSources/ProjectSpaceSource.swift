import Foundation

/// A clean lock identifies a layout, but cannot rule out local edits inside it.
struct ProjectSpaceSource: CleanupSource {
    let id: CleanupSourceID = .projects
    var beforeDelete: ((String) -> Void)? = nil

    func rediscover(_ rows: [CleanupRow], _ ctx: CleanupContext) -> [CleanupRow] {
        let roots = Set(rows.compactMap(\.revealPath))
        var scoped = ctx
        scoped.scopedProjects = ctx.projects.filter { roots.contains($0.repoRoot) }
        return discover(scoped)
    }

    func discoverPreview(_ ctx: CleanupContext, publish: ([CleanupRow]) -> Void) -> [CleanupRow] {
        guard ctx.previewCache != nil else { return discover(ctx) }
        var configured = ctx
        configured.scopedProjects = ctx.loadConfiguredProjects()
        let preview = discover(configured)
        if !preview.isEmpty { publish(preview) }
        let earlyProjects = Dictionary(configured.projects.map { ($0.repoRoot, $0) },
                                       uniquingKeysWith: { first, _ in first })
        let byRoot = Dictionary(grouping: preview, by: \.revealPath)
        let projects = ctx.projects
        // History can contribute a newer open date for a configured checkout.
        // Only reuse rows whose activity input also survived project merging.
        let reusable = Set(projects.compactMap { project -> String? in
            guard let early = earlyProjects[project.repoRoot], early.lastOpened == project.lastOpened else { return nil }
            return project.repoRoot
        })
        var remaining = ctx
        remaining.scopedProjects = projects.filter { !reusable.contains($0.repoRoot) }
        let discovered = Dictionary(grouping: discover(remaining), by: \.revealPath)
        return projects.flatMap { project in
            (reusable.contains(project.repoRoot) ? byRoot[project.repoRoot] : discovered[project.repoRoot]) ?? []
        }
    }

    func discover(_ ctx: CleanupContext) -> [CleanupRow] {
        let projects = ctx.projects
        guard !projects.isEmpty, !ctx.isCancelled() else { return [] }
        let paths = CleanupDiscoveryPaths(home: ctx.home)
        let claimed = protectedPaths(ctx)
        let rows = parallelMap(projects, ctx.isCancelled) { project -> [CleanupRow]? in
            let root = project.repoRoot
            guard paths.directory(root)?.path == root, ctx.sameVolumeAsHome(root) else { return nil }
            let dirs = WorktreeCleanupCore.regenerableDirs(wt: root, pinInventory: !ctx.deferChecks, isCancelled: ctx.isCancelled)
            guard !dirs.isEmpty else { return nil }
            let lastUsed = lastActivity(project, preview: ctx.previewCache != nil).flatMap { lastDependencyActivity(dirs.map(\.path), since: $0) }
            var identities: [String: CleanupFS.Identity] = [:]
            let approved = dirs.filter { dir in
                guard eligible(dir.path, in: root, paths: paths, claimed: claimed, ctx: ctx),
                      let identity = CleanupFS.Identity.read(dir.path), identity.type == S_IFDIR,
                      WorktreeDirectoryID.read(dir.path) == dir.identity else { return false }
                if !ctx.deferChecks {
                    guard let busy = ctx.busyPaths(for: dir.path), !inUse(dir.path, busy: busy) else { return false }
                }
                identities[dir.path] = identity
                return true
            }
            guard !approved.isEmpty, !ctx.isCancelled() else { return nil }
            let title = URL(fileURLWithPath: root).lastPathComponent
            let recent = lastUsed.map { !isOld($0, now: ctx.now) } ?? false
            return [true, false].compactMap { verified -> CleanupRow? in
                let folders = approved.filter { $0.verifiedLock == verified }
                guard !folders.isEmpty else { return nil }
                let roots = folders.map(\.path)
                let reason = verified ? nil : tx("Could not verify how to recreate these folders.",
                                                  "No se pudo verificar cómo volver a generar estas carpetas.")
                let warning = [reason, tx("All files will be permanently deleted. Local edits may be impossible to recreate.",
                                          "Se eliminarán todos los archivos para siempre. Es posible que no se puedan recuperar los cambios locales.")]
                    .compactMap { $0 }.joined(separator: " ")
                let names = roots.compactMap { WorktreeCleanupCore.relative($0, to: root) }.joined(separator: ", ")
                var row = CleanupRow(id: Self.rowID(root, verified: verified), source: .projects, title: title,
                                     detail: names, warning: warning, paths: roots, measureRoots: roots,
                                     safety: .review, recognized: true, autoMarkable: false,
                                     verificationFailed: !verified, projectName: title, lastUsed: lastUsed, recentlyUsed: recent,
                                     dependencyState: verified ? .regenerable : .needsVerification, operation: .removeItems(roots),
                                     revealPath: root, identities: identities.filter { roots.contains($0.key) },
                                     dependencyFolders: folders, needsDependencyInventory: ctx.deferProjectInventory && ctx.previewCache != nil)
                if !ctx.deferChecks {
                    row.estimate = CacheSourceSupport.measure(row, ctx)
                    guard (row.estimate?.bytes ?? 0) > 0 else { return nil }
                }
                return row
            }
        }
        return ctx.isCancelled() ? [] : rows.flatMap { $0 }
    }

    private static func rowID(_ root: String, verified: Bool) -> String {
        (verified ? "projects:" : "projects:review:") + root
    }

    func prepareForMeasurement(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRow {
        guard ctx.deferProjectInventory, ctx.previewCache != nil else { return pin(row, ctx) }
        var preview = row
        preview.needsDependencyInventory = true
        return preview
    }

    func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? {
        guard !ctx.isCancelled(), !row.dependencyFolders.isEmpty else { return nil }
        guard ctx.deferProjectInventory else { return row.estimate ?? CacheSourceSupport.measure(row, ctx) }
        if let cache = ctx.previewCache {
            let sizes = row.measureRoots.compactMap { cache.allocation($0, isCancelled: ctx.isCancelled) }
            guard sizes.count == row.measureRoots.count else { return nil }
            return .init(bytes: sizes.reduce(0, +), kind: .upTo)
        }
        // The same walk supplies the allocation ceiling and the versions being offered.
        let sizes = row.dependencyFolders.compactMap { $0.pinnedInventory?.allocatedBytes }
        guard sizes.count == row.dependencyFolders.count else { return nil }
        return .init(bytes: sizes.reduce(0, +), kind: .upTo)
    }

    func prepareMeasured(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRow {
        guard row.estimate != nil else { return row }
        var checked = row
        if row.needsDependencyInventory && !ctx.deferProjectInventory {
            checked = pin(row, ctx)
            let sizes = checked.dependencyFolders.compactMap { $0.pinnedInventory?.allocatedBytes }
            checked.estimate = sizes.isEmpty ? nil : .init(bytes: sizes.reduce(0, +), kind: .upTo)
        }
        checked.needsDependencyInventory = ctx.deferProjectInventory
        return checked
    }

    private func pin(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRow {
        var checked = row
        checked.dependencyFolders = row.dependencyFolders.compactMap { offered in
            guard !ctx.isCancelled(), let root = row.revealPath,
                  let relative = WorktreeCleanupCore.relative(offered.path, to: root),
                  CacheSourceSupport.isRealDirectory(root), WorktreeCleanupCore.realDirectoryChain(wt: root, rel: relative),
                  WorktreeDirectoryID.read(offered.path) == offered.identity,
                  let inventory = offered.pinnedInventory ?? WorktreeCleanupCore.pinnedInventory(offered.path, isCancelled: ctx.isCancelled),
                  WorktreeDirectoryID.read(offered.path) == offered.identity else { return nil }
            var pinned = offered
            pinned.pinnedInventory = inventory
            return pinned
        }
        let roots = checked.dependencyFolders.map(\.path)
        if roots != row.measureRoots {
            checked.paths = roots
            checked.measureRoots = roots
            checked.canonicalSelectionRoots = roots
            checked.identities = checked.identities.filter { roots.contains($0.key) }
            checked.operation = roots.isEmpty ? .none : .removeItems(roots)
        }
        return checked
    }

    func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult {
        let unavailable = CleanupRunResult(rowID: row.id, done: false,
                                           problems: [tx("The project folder is no longer available.", "La carpeta del proyecto ya no está disponible.")])
        guard !ctx.isCancelled(), row.source == .projects, row.isSelectable,
              case let .removeItems(planned) = row.operation, !planned.isEmpty,
              planned == row.dependencyFolders.map(\.path),
              let root = row.revealPath, let first = row.dependencyFolders.first,
              row.id == Self.rowID(root, verified: first.verifiedLock),
              row.dependencyFolders.allSatisfy({ $0.verifiedLock == first.verifiedLock }),
              ctx.sameVolumeAsHome(root), let project = ctx.refreshProjects().first(where: { $0.repoRoot == root }) else { return unavailable }
        let paths = CleanupDiscoveryPaths(home: ctx.home)
        guard paths.directory(root)?.path == root else { return unavailable }
        // The scan's newest activity may belong to another group in this
        // project. Only more recent activity on the selected roots is a veto.
        if first.verifiedLock, let scanned = row.lastUsed {
            guard let latest = lastDependencyActivity(planned, since: project.lastOpened ?? .distantPast),
                  latest <= scanned else { return unavailable }
        }
        guard !ctx.isCancelled() else { return unavailable }

        let claimed = protectedPaths(ctx)
        var problems: [String] = []
        var freedBytes: Int64 = 0
        for offered in row.dependencyFolders {
            let path = offered.path
            guard offered.pinnedInventory != nil,
                  let approved = row.identities[path],
                  CleanupFS.Identity.read(path) == approved,
                  eligible(path, in: root, paths: paths, claimed: claimed, ctx: ctx),
                  !ctx.isCancelled() else {
                problems.append(path + ": " + tx("The folder is in use or could not be verified.", "La carpeta está en uso o no se pudo verificar."))
                continue
            }
            if let problem = CleanupFS.deletePinnedFolder(offered, approved: approved, ctx: ctx, beforeDelete: beforeDelete, validate: {
                guard let permission = offered.projectPermission else { return false }
                return WorktreeCleanupCore.projectPermission(wt: root, path: path) == permission
                    && WorktreeDirectoryID.read(path) == offered.identity
            }, recordDeletedBytes: { freedBytes += $0 }) {
                problems.append(path + ": " + problem)
            }
        }
        return .init(rowID: row.id, done: problems.isEmpty, problems: problems,
                     freedBytes: freedBytes, skippedItems: problems.count)
    }

    private func lastActivity(_ project: DiscoveredProject, preview: Bool) -> Date? {
        let root = project.repoRoot
        guard let modified = WorktreeCleanupCore.modificationTime(root) else { return nil }
        let scan = WorktreeCleanupCore.scanMainProject(repoRoot: root, activityOnly: preview)
        guard scan.error == nil else { return nil }
        // A directory's date is a veto for recent changes, rather than proof of historical use.
        guard let use = [project.lastOpened, scan.lastActivity].compactMap({ $0 }).max() else { return nil }
        return max(use, Date(timeIntervalSince1970: modified))
    }

    private func lastDependencyActivity(_ paths: [String], since activity: Date) -> Date? {
        var newest = activity
        for path in paths {
            guard let modified = WorktreeCleanupCore.modificationTime(path) else { return nil }
            newest = max(newest, Date(timeIntervalSince1970: modified))
        }
        return newest
    }

    private func isOld(_ date: Date, now: Date) -> Bool {
        now.timeIntervalSince(date) > CleanupLimits.projectQuiet
    }

    private func protectedPaths(_ ctx: CleanupContext) -> [String] {
        (ctx.claimed + CacheSourceSupport.protectedDataPaths(ctx) + [ctx.home + "/.Trash"])
            .map(WorktreeCleanupCore.realPath)
    }

    private func eligible(_ path: String, in root: String, paths: CleanupDiscoveryPaths,
                          claimed: [String], ctx: CleanupContext) -> Bool {
        WorktreeCleanupCore.relative(path, to: root) != nil && paths.directory(path)?.path == path
            && ctx.sameVolumeAsHome(path) && !CleanupFS.overlapsArchives(path, home: ctx.home)
            && !CacheSourceSupport.overlaps(path, any: claimed)
    }

    private func inUse(_ root: String, busy: [String]) -> Bool {
        busy.contains { CleanupDiscoveryPaths.contains(WorktreeCleanupCore.realPath($0), in: root) }
    }

    private func parallelMap<Input, Output>(_ inputs: [Input], _ isCancelled: () -> Bool,
                                            _ transform: (Input) -> Output?) -> [Output] {
        let workers = min(inputs.count, CleanupLimits.progressiveWorkers)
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
