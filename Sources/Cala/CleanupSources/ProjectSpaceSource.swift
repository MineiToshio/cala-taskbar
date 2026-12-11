import Foundation

/// Offers one reversible cleanup action per project with verified dependency folders.
struct ProjectSpaceSource: CleanupSource {
    let id: CleanupSourceID = .projects
    var afterTrashMove: ((String) -> Void)? = nil

    private static let quietPeriod: TimeInterval = 30 * 86_400

    func discover(_ ctx: CleanupContext) -> [CleanupRow] {
        guard !ctx.projects.isEmpty, !ctx.isCancelled() else { return [] }
        let paths = CleanupDiscoveryPaths(home: ctx.home)
        let claimed = protectedPaths(ctx)
        let rows = parallelMap(ctx.projects, ctx.isCancelled) { project -> CleanupRow? in
            let root = project.repoRoot
            guard paths.directory(root)?.path == root, ctx.sameVolumeAsHome(root) else { return nil }
            if let opened = project.lastOpened, !isOld(opened, now: ctx.now) { return nil }
            guard let activity = lastActivity(project), isOld(activity, now: ctx.now) else { return nil }
            let dirs = WorktreeCleanupCore.regenerableDirs(wt: root, pinInventory: !ctx.deferChecks, isCancelled: ctx.isCancelled)
            guard let lastUsed = lastDependencyActivity(dirs.map(\.path), since: activity), isOld(lastUsed, now: ctx.now) else { return nil }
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
            let roots = approved.map(\.path)
            guard !roots.isEmpty, !ctx.isCancelled() else { return nil }
            let title = URL(fileURLWithPath: root).lastPathComponent
            var row = CleanupRow(id: "projects:" + root, source: .projects, title: title,
                                 detail: tx("These downloads can be restored from the Trash.", "Puedes recuperar estas descargas de la Papelera."),
                                 paths: roots, measureRoots: roots, safety: .safe, recognized: true, autoMarkable: false,
                                 projectName: title, lastUsed: lastUsed, operation: .moveToTrash(roots),
                                 revealPath: root, identities: identities, dependencyFolders: approved)
            if !ctx.deferChecks {
                row.estimate = CacheSourceSupport.measure(row, ctx)
                guard (row.estimate?.bytes ?? 0) > 0 else { return nil }
            }
            return row
        }
        return ctx.isCancelled() ? [] : rows
    }

    func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? {
        row.estimate ?? CacheSourceSupport.measure(row, ctx)
    }

    func prepareMeasured(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRow {
        guard row.estimate != nil, row.dependencyFolders.contains(where: { $0.trashInventory == nil }) else { return row }
        var checked = row
        checked.dependencyFolders = row.dependencyFolders.compactMap { offered in
            guard !ctx.isCancelled(), WorktreeDirectoryID.read(offered.path) == offered.identity,
                  let inventory = WorktreeCleanupCore.trashInventory(offered.path, isCancelled: ctx.isCancelled),
                  WorktreeDirectoryID.read(offered.path) == offered.identity else { return nil }
            var pinned = offered
            pinned.trashInventory = inventory
            return pinned
        }
        let roots = checked.dependencyFolders.map(\.path)
        if roots != row.measureRoots {
            checked.paths = roots
            checked.measureRoots = roots
            checked.canonicalSelectionRoots = roots
            checked.identities = checked.identities.filter { roots.contains($0.key) }
            checked.operation = roots.isEmpty ? .none : .moveToTrash(roots)
            checked.estimate = roots.isEmpty ? nil : CacheSourceSupport.measure(checked, ctx)
        }
        return checked
    }

    func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult {
        let unavailable = CleanupRunResult(rowID: row.id, done: false,
                                           problems: [tx("The project folder is no longer available.", "La carpeta del proyecto ya no está disponible.")])
        guard !ctx.isCancelled(), row.source == .projects, row.isSelectable,
              case let .moveToTrash(planned) = row.operation, !planned.isEmpty,
              planned == row.dependencyFolders.map(\.path),
              let root = row.revealPath, row.id == "projects:" + root,
              ctx.sameVolumeAsHome(root), let project = ctx.refreshProjects().first(where: { $0.repoRoot == root }) else { return unavailable }
        let paths = CleanupDiscoveryPaths(home: ctx.home)
        guard paths.directory(root)?.path == root,
              let activity = lastActivity(project), isOld(activity, now: ctx.now) else { return unavailable }
        let fresh = WorktreeCleanupCore.regenerableDirs(wt: root, isCancelled: ctx.isCancelled)
        guard !ctx.isCancelled(),
              let lastUsed = lastDependencyActivity(fresh.map(\.path), since: activity),
              isOld(lastUsed, now: ctx.now) else { return unavailable }

        let claimed = protectedPaths(ctx)
        var problems: [String] = []
        var trashedBytes: Int64 = 0
        var recoveryLocations: [String] = []
        for offered in row.dependencyFolders {
            let path = offered.path
            guard offered.trashInventory != nil, fresh.contains(offered),
                  let approved = row.identities[path],
                  CleanupFS.Identity.read(path) == approved,
                  eligible(path, in: root, paths: paths, claimed: claimed, ctx: ctx),
                  let busy = ctx.busyPaths(for: path), !inUse(path, busy: busy),
                  !ctx.isCancelled() else {
                problems.append(path + ": " + tx("The folder is in use or could not be verified.", "La carpeta está en uso o no se pudo verificar."))
                continue
            }
            let bytes = CleanupMeasure.exact([path], excluding: [], isCancelled: ctx.isCancelled)
            guard WorktreeCleanupCore.regenerableDirs(wt: root, only: path, isCancelled: ctx.isCancelled).first == offered else {
                problems.append(path + ": " + tx("The folder changed before it could be moved.", "La carpeta cambió antes de poder moverla."))
                continue
            }
            if let problem = moveToTrash(offered, approved: approved, ctx: ctx, recoveryLocations: &recoveryLocations) { problems.append(path + ": " + problem) }
            else { trashedBytes += bytes }
        }
        return .init(rowID: row.id, done: problems.isEmpty, problems: problems,
                     trashedBytes: trashedBytes, skippedItems: problems.count, recoveryLocations: recoveryLocations)
    }

    private func lastActivity(_ project: DiscoveredProject) -> Date? {
        let root = project.repoRoot
        guard let modified = WorktreeCleanupCore.modificationTime(root) else { return nil }
        let scan = WorktreeCleanupCore.scanMainProject(repoRoot: root)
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
        now.timeIntervalSince(date) > Self.quietPeriod
    }

    /// The generic Trash action excludes Git checkouts. Here the project scan verifies the specific
    /// ignored subtree, and an exclusive rename moves its directory entry without following links.
    private func moveToTrash(_ dir: WorktreeRegenerableDir, approved: CleanupFS.Identity, ctx: CleanupContext,
                             recoveryLocations: inout [String]) -> String? {
        let unavailable = tx("Could not move the folder to the Trash.", "No se pudo mover la carpeta a la Papelera.")
        let components = dir.path.split(separator: "/").map(String.init)
        guard let name = components.last, let inventory = dir.trashInventory else { return unavailable }
        let parent = WorktreeCleanupCore.openNoFollow("/", components.dropLast())
        guard parent >= 0 else { return unavailable }
        defer { close(parent) }
        let home = WorktreeCleanupCore.realPath(ctx.home).split(separator: "/").map(String.init)
        guard !home.isEmpty else { return unavailable }
        let homeFD = WorktreeCleanupCore.openNoFollow("/", home[...])
        guard homeFD >= 0 else { return unavailable }
        defer { close(homeFD) }
        guard mkdirat(homeFD, ".Trash", 0o700) == 0 || errno == EEXIST else { return unavailable }
        let trash = openat(homeFD, ".Trash", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard trash >= 0 else { return unavailable }
        defer { close(trash) }

        var target = stat(), current = stat()
        func stillApproved() -> Bool {
            WorktreeCleanupCore.trashInventory(dir.path, isCancelled: ctx.isCancelled) == inventory
                && fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0 && CleanupFS.Identity(current) == approved
                && WorktreeDirectoryID(current) == dir.identity && WorktreeDirectoryID.read(dir.path) == dir.identity
                && !ctx.isCancelled()
        }
        guard fstat(trash, &target) == 0, target.st_uid == getuid(), target.st_dev == approved.device,
              stillApproved() else { return unavailable }
        var destination = name
        if renameatx_np(parent, name, trash, destination, UInt32(RENAME_EXCL)) != 0 {
            guard errno == EEXIST, stillApproved() else { return unavailable }
            destination += "-" + UUID().uuidString
            guard renameatx_np(parent, name, trash, destination, UInt32(RENAME_EXCL)) == 0 else { return unavailable }
        }
        let trashed = WorktreeCleanupCore.realPath(ctx.home) + "/.Trash/" + destination
        let kept = tx("The folder changed and was kept at ", "La carpeta cambió y se conservó en ") + trashed
        guard fstatat(trash, destination, &current, AT_SYMLINK_NOFOLLOW) == 0 else { return kept }
        let moved = current
        afterTrashMove?(trashed)
        if WorktreeDirectoryID(moved) == dir.identity, WorktreeCleanupCore.trashInventory(trashed) == inventory {
            return nil
        }
        if fstatat(trash, destination, &current, AT_SYMLINK_NOFOLLOW) == 0, WorktreeCleanupCore.sameMovedEntry(current, moved),
           renameatx_np(trash, destination, parent, name, UInt32(RENAME_EXCL)) == 0 {
            return tx("The folder changed and was put back.", "La carpeta cambió y se devolvió a su lugar.")
        }
        recoveryLocations.append(trashed)
        return kept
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
