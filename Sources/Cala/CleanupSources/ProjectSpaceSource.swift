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
            guard paths.directory(root)?.path == root, ctx.ownsRoot(root), ctx.sameVolumeAsHome(root) else { return nil }
            let dirs = WorktreeCleanupCore.regenerableDirs(wt: root, pinInventory: !ctx.deferChecks, isCancelled: ctx.isCancelled, entryOwner: ctx.entryOwner)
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
        var checked = row
        let folders = row.dependencyFolders.compactMap { offered -> WorktreeRegenerableDir? in
            if offered.pinnedInventory != nil { return offered }
            return pin(offered, in: row, ctx)
        }
        apply(folders, to: &checked)
        return checked
    }

    func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? {
        guard !ctx.isCancelled(), !row.dependencyFolders.isEmpty else { return nil }
        if !ctx.deferChecks { return row.estimate ?? CacheSourceSupport.measure(row, ctx) }
        return estimate(row.dependencyFolders)
    }

    /// The measured offer owns the approval. A fresh inventory may narrow it. Each folder answers for itself:
    /// `onKept` gives the reason of every one left out, or nil if it no longer exists.
    func recheckInventory(_ row: CleanupRow, _ ctx: CleanupContext,
                          onKept: ((_ path: String, _ reason: String?) -> Void)? = nil) -> CleanupRow? {
        var folders: [WorktreeRegenerableDir] = []
        for offered in row.dependencyFolders where !ctx.isCancelled() {
            var info = stat()
            if lstat(offered.path, &info) != 0, errno == ENOENT {
                onKept?(offered.path, nil)
                continue
            }
            guard WorktreeDirectoryID.read(offered.path) == offered.identity else {
                onKept?(offered.path, tx("the folder was replaced after the scan, so it was kept. Scan again to delete it.",
                                         "la carpeta se reemplazó después del análisis y se conservó. Vuelve a analizar para borrarla."))
                continue
            }
            var foreign = false, repository = false
            guard let approved = offered.pinnedInventory,
                  let checked = pin(offered, in: row, ctx, onForeignOwner: { _ in foreign = true }, onRepository: { repository = true }),
                  let current = checked.pinnedInventory else {
                onKept?(offered.path, foreign ? CleanupFS.foreignFilesMessage
                    : repository ? tx("it contains a Git repository, so it was kept.", "contiene un repositorio de Git y se conservó.")
                    : tx("Cala could not check all its files, so it was kept. Scan again.",
                         "Cala no pudo revisar todos sus archivos y la conservó. Vuelve a analizar."))
                continue
            }
            guard approved.covers(current) else {
                onKept?(offered.path, tx("it has new or changed files since the scan, so it was kept. Scan again to delete it.",
                                         "tiene archivos nuevos o cambiados desde el análisis y se conservó. Vuelve a analizar para borrarla."))
                continue
            }
            folders.append(checked)
        }
        guard !folders.isEmpty, !ctx.isCancelled() else { return nil }
        var checked = row
        apply(folders, to: &checked)
        checked.estimate = estimate(folders)
        return checked
    }

    private func pin(_ offered: WorktreeRegenerableDir, in row: CleanupRow, _ ctx: CleanupContext,
                     onForeignOwner: ((uid_t) -> Void)? = nil, onRepository: (() -> Void)? = nil) -> WorktreeRegenerableDir? {
        guard !ctx.isCancelled(), let root = row.revealPath,
              let relative = WorktreeCleanupCore.relative(offered.path, to: root),
              CacheSourceSupport.isRealDirectory(root), WorktreeCleanupCore.realDirectoryChain(wt: root, rel: relative),
              WorktreeDirectoryID.read(offered.path) == offered.identity,
              let inventory = WorktreeCleanupCore.pinnedInventory(offered.path, isCancelled: ctx.isCancelled, entryOwner: ctx.entryOwner, onForeignOwner: onForeignOwner)
        else { return nil }
        guard !inventory.holdsBareRepository else { onRepository?(); return nil }
        guard WorktreeDirectoryID.read(offered.path) == offered.identity else { return nil }
        var pinned = offered
        pinned.pinnedInventory = inventory
        return pinned
    }

    private func apply(_ folders: [WorktreeRegenerableDir], to row: inout CleanupRow) {
        row.dependencyFolders = folders
        row.needsDependencyInventory = false
        let roots = folders.map(\.path)
        guard roots != row.measureRoots else { return }
        row.paths = roots
        row.measureRoots = roots
        row.canonicalSelectionRoots = roots
        if let repo = row.revealPath {
            row.detail = roots.compactMap { WorktreeCleanupCore.relative($0, to: repo) }.joined(separator: ", ")
        }
        row.identities = row.identities.filter { roots.contains($0.key) }
        row.operation = roots.isEmpty ? .none : .removeItems(roots)
    }

    private func estimate(_ folders: [WorktreeRegenerableDir]) -> CleanupEstimate? {
        let sizes = folders.compactMap { $0.pinnedInventory?.allocatedBytes }
        guard sizes.count == folders.count else { return nil }
        return .init(bytes: sizes.reduce(0, +), kind: .upTo)
    }

    func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult {
        func refused(_ reason: String) -> CleanupRunResult {
            .init(rowID: row.id, done: false, problems: [reason], freedBytes: 0, deletionWasBlocked: true)
        }
        let cancelled = tx("The operation was canceled.", "Se canceló la operación.")
        guard !ctx.isCancelled() else { return refused(cancelled) }
        guard row.source == .projects, row.isSelectable,
              case let .removeItems(planned) = row.operation, !planned.isEmpty,
              planned == row.dependencyFolders.map(\.path),
              let root = row.revealPath, let first = row.dependencyFolders.first,
              row.id == Self.rowID(root, verified: first.verifiedLock),
              row.dependencyFolders.allSatisfy({ $0.verifiedLock == first.verifiedLock }) else {
            return refused(tx("\(row.title): this selection is not valid. Scan again.",
                              "\(row.title): esta selección no es válida. Vuelve a analizar."))
        }
        let paths = CleanupDiscoveryPaths(home: ctx.home)
        guard paths.directory(root)?.path == root else {
            return refused(tx("\(row.title): the project folder is no longer available.",
                              "\(row.title): la carpeta del proyecto ya no está disponible."))
        }
        guard ctx.sameVolumeAsHome(root) else {
            return refused(tx("\(row.title): the project is on another volume, so it was kept.",
                              "\(row.title): el proyecto está en otro volumen y se conservó."))
        }
        guard let project = ctx.refreshProjects().first(where: { $0.repoRoot == root }) else {
            return refused(tx("\(row.title): Cala no longer finds this project, so it was kept. Scan again.",
                              "\(row.title): Cala ya no encuentra este proyecto y lo conservó. Vuelve a analizar."))
        }
        func name(_ path: String) -> String { WorktreeCleanupCore.relative(path, to: root) ?? path }
        // The scan's newest activity may belong to another group in this
        // project. Only more recent activity on the selected roots is a veto.
        if first.verifiedLock, let scanned = row.lastUsed, let opened = project.lastOpened, opened > scanned {
            return refused(tx("\(row.title): the project was used after the scan, so it was kept. Scan again to delete it.",
                              "\(row.title): el proyecto se usó después del análisis y se conservó. Vuelve a analizar para borrarlo."))
        }
        var problems: [String] = []
        var completed: Set<String> = []
        let current = recheckInventory(row, ctx) { path, reason in
            if let reason { problems.append(name(path) + ": " + reason) } else { completed.insert(path) }
        }
        guard !ctx.isCancelled() else { return refused(cancelled) }
        guard let current else {
            return .init(rowID: row.id, done: problems.isEmpty, problems: problems, freedBytes: 0,
                         skippedItems: problems.count, deletionWasBlocked: !problems.isEmpty)
        }
        if !row.sharedAccess.users.isEmpty && current.paths != planned { return refused(CleanupRow.sharedUseWarning) }

        let claimed = protectedPaths(ctx)
        let blocked = problems.count
        var freedBytes: Int64 = 0
        var deleted: [String] = []
        let retry = CleanupFS.UsageRetry()
        let progress = CleanupFS.FileProgress(total: current.dependencyFolders.reduce(0) { $0 + ($1.pinnedInventory?.fileCount ?? 0) },
                                              bytes: row.estimate?.bytes, report: ctx.deletionProgress)
        var notRun: [String] = []
        for (index, offered) in current.dependencyFolders.enumerated() {
            let path = offered.path
            if index > 0, ctx.stopRequested() { notRun.append(path); continue }
            func keep(_ reason: String) { problems.append(name(path) + ": " + reason) }
            guard !ctx.isCancelled() else { keep(cancelled); continue }
            if offered.verifiedLock, let scanned = row.lastUsed {
                guard let latest = lastDependencyActivity([path], since: .distantPast), latest <= scanned else {
                    keep(CleanupFS.changedSinceScan)
                    continue
                }
            }
            guard let approved = row.identities[path], CleanupFS.Identity.read(path) == approved else {
                keep(CleanupFS.changedSinceScan)
                continue
            }
            guard eligible(path, in: root, paths: paths, claimed: claimed, ctx: ctx) else {
                keep(tx("this folder now belongs to other work or a protected location, so it was kept.",
                        "esta carpeta ahora pertenece a otro trabajo o a una ubicación protegida y se conservó."))
                continue
            }
            var didUnlink = false, protected = true
            let problem = CleanupFS.deletePinnedFolder(offered, approved: approved, ctx: ctx, beforeDelete: beforeDelete, validate: {
                guard let permission = offered.projectPermission else { protected = false; return false }
                protected = WorktreeCleanupCore.isIgnored(wt: root, path: path)
                    && WorktreeCleanupCore.projectPermission(wt: root, path: path) == permission
                return protected && WorktreeDirectoryID.read(path) == offered.identity
            }, recordDeletedBytes: { freedBytes += $0; progress.recovered($0) }, retry: retry, willDelete: progress.start, didUnlink: { isDirectory in
                didUnlink = true
                if !isDirectory { progress.removed() }
            })
            if didUnlink { deleted.append(path) }
            if let problem {
                keep(protected ? problem
                    : tx("the project’s Git rules or lockfile changed after the scan, so it was kept. Scan again.",
                         "las reglas de Git o el archivo de bloqueo del proyecto cambiaron después del análisis, y se conservó. Vuelve a analizar."))
            } else { completed.insert(path) }
        }
        progress.finish()
        func names(_ paths: [String]) -> [String] { paths.map(name).sorted() }
        let retained = Set(planned).subtracting(completed).subtracting(notRun)
        let partial = !notRun.isEmpty || (!deleted.isEmpty && !retained.isEmpty)
            ? CleanupPartialDeletion(deletedFolders: names(deleted), keptFolders: names(Array(retained)),
                                     notRun: notRun.isEmpty ? nil : names(notRun).joined(separator: ", ")) : nil
        return .init(rowID: row.id, done: problems.isEmpty && notRun.isEmpty, problems: problems,
                     freedBytes: freedBytes, skippedItems: problems.count,
                     deletionWasBlocked: blocked > 0 || (!problems.isEmpty && deleted.isEmpty), partialDeletion: partial)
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
            && ctx.ownsRoot(path) && ctx.sameVolumeAsHome(path) && !CleanupFS.overlapsArchives(path, home: ctx.home)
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
