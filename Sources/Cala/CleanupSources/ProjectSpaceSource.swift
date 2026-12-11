import Foundation

/// Offers one reversible cleanup action per project with verified dependency folders.
struct ProjectSpaceSource: CleanupSource {
    let id: CleanupSourceID = .projects

    func discover(_ ctx: CleanupContext) -> [CleanupRow] {
        guard !ctx.projects.isEmpty, !ctx.isCancelled() else { return [] }
        let paths = CleanupDiscoveryPaths(home: ctx.home)
        let claimed = protectedPaths(ctx)
        let busy = ctx.busyPaths()?.map(WorktreeCleanupCore.realPath)
        let rows = parallelMap(ctx.projects, ctx.isCancelled) { project -> CleanupRow? in
            let root = project.repoRoot
            guard paths.directory(root)?.path == root, ctx.sameVolumeAsHome(root) else { return nil }
            let dirs = WorktreeCleanupCore.regenerableDirs(wt: root, isCancelled: ctx.isCancelled)
            var identities: [String: CleanupFS.Identity] = [:]
            let roots = dirs.compactMap { dir -> String? in
                guard eligible(dir.path, in: root, paths: paths, claimed: claimed, ctx: ctx),
                      let identity = CleanupFS.Identity.read(dir.path), identity.type == S_IFDIR,
                      WorktreeDirectoryID.read(dir.path) == dir.identity else { return nil }
                identities[dir.path] = identity
                return dir.path
            }
            guard !roots.isEmpty, !ctx.isCancelled() else { return nil }
            let bytes = CleanupMeasure.exact(roots, excluding: [], isCancelled: ctx.isCancelled)
            guard bytes >= CleanupLimits.minimumOffer, !ctx.isCancelled() else { return nil }
            let commit = WorktreeCleanupCore.recentActivity(wt: root, admin: nil).commit
            let modified = ([root] + roots).compactMap { WorktreeCleanupCore.modificationTime($0) }
                .max().map { Date(timeIntervalSince1970: $0) }
            let lastUsed = [project.lastOpened, commit, modified].compactMap { $0 }.max()
            let title = URL(fileURLWithPath: root).lastPathComponent
            let blocked: String?
            if let busy {
                blocked = roots.contains { inUse($0, busy: busy) } ? tx("Some folders are in use.", "Hay carpetas en uso.") : nil
            } else {
                blocked = tx("Could not check which folders are in use.", "No se pudo comprobar qué carpetas están en uso.")
            }
            return .init(id: "projects:" + root, source: .projects, title: title,
                         detail: tx("These downloads can be restored from the Trash.", "Puedes recuperar estas descargas de la Papelera."),
                         paths: roots, measureRoots: roots, safety: .safe, recognized: true, autoMarkable: false,
                         blockedReason: blocked, projectName: title, lastUsed: lastUsed,
                         estimate: .init(bytes: bytes, kind: .exact), operation: .moveToTrash(roots),
                         revealPath: root, identities: identities)
        }
        return ctx.isCancelled() ? [] : rows
    }

    func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? {
        ctx.isCancelled() ? nil : row.estimate
    }

    func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult {
        let unavailable = CleanupRunResult(rowID: row.id, done: false,
                                           problems: [tx("The project folder is no longer available.", "La carpeta del proyecto ya no está disponible.")])
        guard !ctx.isCancelled(), row.source == .projects, row.isSelectable,
              case let .moveToTrash(planned) = row.operation, !planned.isEmpty,
              let root = row.revealPath, row.id == "projects:" + root,
              ctx.projects.contains(where: { $0.repoRoot == root }), ctx.sameVolumeAsHome(root) else { return unavailable }
        let paths = CleanupDiscoveryPaths(home: ctx.home)
        guard paths.directory(root)?.path == root else { return unavailable }
        let fresh = WorktreeCleanupCore.regenerableDirs(wt: root, isCancelled: ctx.isCancelled)
        guard !ctx.isCancelled() else { return unavailable }

        let claimed = protectedPaths(ctx)
        var problems: [String] = []
        for path in planned {
            guard let dir = fresh.first(where: { $0.path == path }), let approved = row.identities[path],
                  CleanupFS.Identity.read(path) == approved,
                  eligible(path, in: root, paths: paths, claimed: claimed, ctx: ctx),
                  let busy = ctx.busyPaths()?.map(WorktreeCleanupCore.realPath), !inUse(path, busy: busy),
                  !ctx.isCancelled() else {
                problems.append(path + ": " + tx("The folder is in use or could not be verified.", "La carpeta está en uso o no se pudo verificar."))
                continue
            }
            if let problem = moveToTrash(dir, approved: approved, ctx: ctx) { problems.append(path + ": " + problem) }
        }
        return .init(rowID: row.id, done: problems.isEmpty, problems: problems)
    }

    /// The generic Trash action excludes Git checkouts. Here the project scan verifies the specific
    /// ignored subtree, and an exclusive rename moves its directory entry without following links.
    private func moveToTrash(_ dir: WorktreeRegenerableDir, approved: CleanupFS.Identity, ctx: CleanupContext) -> String? {
        let unavailable = tx("Could not move the folder to the Trash.", "No se pudo mover la carpeta a la Papelera.")
        let components = dir.path.split(separator: "/").map(String.init)
        guard let name = components.last, let inventory = dir.inventory else { return unavailable }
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
        guard fstat(trash, &target) == 0, target.st_uid == getuid(), target.st_dev == approved.device,
              fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0, CleanupFS.Identity(current) == approved,
              WorktreeDirectoryID(current) == dir.identity, WorktreeDirectoryID.read(dir.path) == dir.identity,
              !ctx.isCancelled() else { return unavailable }
        var destination = name
        if renameatx_np(parent, name, trash, destination, UInt32(RENAME_EXCL)) != 0 {
            guard errno == EEXIST, fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  WorktreeDirectoryID(current) == dir.identity, !ctx.isCancelled() else { return unavailable }
            destination += "-" + UUID().uuidString
            guard renameatx_np(parent, name, trash, destination, UInt32(RENAME_EXCL)) == 0 else { return unavailable }
        }
        let trashed = WorktreeCleanupCore.realPath(ctx.home) + "/.Trash/" + destination
        let kept = tx("The folder changed and was kept at ", "La carpeta cambió y se conservó en ") + trashed
        guard fstatat(trash, destination, &current, AT_SYMLINK_NOFOLLOW) == 0 else { return kept }
        let moved = CleanupFS.Identity(current)
        if WorktreeDirectoryID(current) == dir.identity, WorktreeCleanupCore.treeInventory(trashed) == inventory {
            return nil
        }
        if fstatat(trash, destination, &current, AT_SYMLINK_NOFOLLOW) == 0, CleanupFS.Identity(current) == moved,
           renameatx_np(trash, destination, parent, name, UInt32(RENAME_EXCL)) == 0 {
            return tx("The folder changed and was put back.", "La carpeta cambió y se devolvió a su lugar.")
        }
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
