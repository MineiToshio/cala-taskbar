import Foundation

/// Keep verified and unverified folders separate so a missing lock cannot preselect a sibling.
struct ProjectSpaceSource: CleanupSource {
    let id: CleanupSourceID = .projects
    var afterTrashMove: ((String) -> Void)? = nil

    func discover(_ ctx: CleanupContext) -> [CleanupRow] {
        guard !ctx.projects.isEmpty, !ctx.isCancelled() else { return [] }
        let paths = CleanupDiscoveryPaths(home: ctx.home)
        let claimed = protectedPaths(ctx)
        let rows = parallelMap(ctx.projects, ctx.isCancelled) { project -> [CleanupRow]? in
            let root = project.repoRoot
            guard paths.directory(root)?.path == root, ctx.sameVolumeAsHome(root) else { return nil }
            let activity = lastActivity(project)
            let dirs = WorktreeCleanupCore.regenerableDirs(wt: root, pinInventory: !ctx.deferChecks, isCancelled: ctx.isCancelled)
            let lastUsed = activity.flatMap { lastDependencyActivity(dirs.map(\.path), since: $0) }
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
            let idle = lastUsed.map { isOld($0, now: ctx.now) } ?? false
            return [true, false].compactMap { verified -> CleanupRow? in
                let folders = approved.filter { $0.verifiedLock == verified }
                guard !folders.isEmpty else { return nil }
                let roots = folders.map(\.path)
                let recommend = verified && idle
                let unverified = !verified || lastUsed == nil
                let warning: String? = unverified
                    ? tx("Could not verify the lockfile or project activity.", "No se pudo verificar el archivo de bloqueo o la actividad del proyecto.")
                    : idle ? nil : tx("Recently used", "Usado hace poco")
                let names = roots.compactMap { WorktreeCleanupCore.relative($0, to: root) }.joined(separator: ", ")
                var row = CleanupRow(id: Self.rowID(root, verified: verified), source: .projects, title: title,
                                     detail: names, warning: warning, paths: roots, measureRoots: roots,
                                     safety: recommend ? .safe : .review, recognized: true, autoMarkable: recommend,
                                     verificationFailed: unverified, projectName: title, lastUsed: lastUsed, operation: .moveToTrash(roots),
                                     revealPath: root, identities: identities.filter { roots.contains($0.key) },
                                     dependencyFolders: folders)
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

    func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? {
        guard ctx.deferProjectInventory else { return row.estimate ?? CacheSourceSupport.measure(row, ctx) }
        // An allocation sum is a ceiling, not an APFS reclaimable measurement.
        // It never contributes to the exact headline. Pin the full tree before confirmation.
        var bytes: Int64 = 0
        for root in row.measureRoots {
            guard let device = row.identities[root]?.device else { return nil }
            var valid = true
            WorktreeCleanupCore.walk(root, shouldContinue: { valid && !ctx.isCancelled() }) { path, info, st in
                guard let st, st.st_dev == device, [FTS_F, FTS_D, FTS_SL, FTS_SLNONE].contains(info),
                      path.suffix(5).lowercased() != "/.git" else { valid = false; return false }
                if info == FTS_F { bytes += Int64(st.st_blocks) * 512 }
                return info == FTS_D
            }
            guard valid, !ctx.isCancelled() else { return nil }
        }
        return .init(bytes: bytes, kind: .upTo)
    }

    func prepareMeasured(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRow {
        guard row.estimate != nil, row.dependencyFolders.contains(where: { $0.trashInventory == nil }) else { return row }
        var checked = row
        checked.needsDependencyInventory = ctx.deferProjectInventory
        if checked.needsDependencyInventory { return checked }
        checked.dependencyFolders = row.dependencyFolders.compactMap { offered in
            guard !ctx.isCancelled(), let root = row.revealPath,
                  let relative = WorktreeCleanupCore.relative(offered.path, to: root),
                  CacheSourceSupport.isRealDirectory(root), WorktreeCleanupCore.realDirectoryChain(wt: root, rel: relative),
                  WorktreeDirectoryID.read(offered.path) == offered.identity,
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
        }
        if roots != row.measureRoots || row.estimate?.kind != .exact {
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
              let root = row.revealPath, let first = row.dependencyFolders.first,
              row.id == Self.rowID(root, verified: first.verifiedLock),
              row.dependencyFolders.allSatisfy({ $0.verifiedLock == first.verifiedLock }),
              ctx.sameVolumeAsHome(root), let project = ctx.refreshProjects().first(where: { $0.repoRoot == root }) else { return unavailable }
        let paths = CleanupDiscoveryPaths(home: ctx.home)
        guard paths.directory(root)?.path == root else { return unavailable }
        let activity = lastActivity(project)
        let fresh = WorktreeCleanupCore.regenerableDirs(wt: root, isCancelled: ctx.isCancelled)
        let lastUsed = activity.flatMap { lastDependencyActivity(fresh.map(\.path), since: $0) }
        // Moving a verified sibling changes the parent mtime. An explicitly reviewed group
        // still needs unchanged markers, directory identities, inventories and an idle process check.
        guard !ctx.isCancelled(), !row.autoMarkable || (first.verifiedLock && lastUsed == row.lastUsed
            && lastUsed.map({ isOld($0, now: ctx.now) }) == true) else { return unavailable }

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
            if let problem = CleanupFS.movePinnedFolder(offered, approved: approved, ctx: ctx,
                                                      recoveryLocations: &recoveryLocations, afterTrashMove: afterTrashMove) {
                problems.append(path + ": " + problem)
            } else { trashedBytes += bytes }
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
