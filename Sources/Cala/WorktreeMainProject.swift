import Foundation

/// Captures regenerable, other ignored, and untracked directories in a main checkout.
struct MainProjectScan: Equatable {
    var repoRoot: String
    var regenerable: [WorktreeRegenerableDir]
    var otherIgnoredDirs: [String]
    var untrackedDirs: [String]
    var lastActivity: Date?
    var error: String?
}

extension WorktreeCleanupCore {
    static func scanMainProject(repoRoot: String, activityOnly: Bool = false) -> MainProjectScan {
        let root = realPath(repoRoot)
        var result = MainProjectScan(repoRoot: root, regenerable: [], otherIgnoredDirs: [], untrackedDirs: [])
        guard !overlapsArchives(root) else { result.error = tx("Xcode archives", "Archivos de Xcode"); return result }
        do {
            func read(_ args: [String]) throws -> String {
                let r = WorktreeGit.readData(args, cwd: root)
                guard r.status == 0, readWarning(r.err) == nil, let value = String(data: r.out, encoding: .utf8) else {
                    throw WorktreeCleanupError(message: tx("Could not check the main checkout.", "No se pudo revisar la copia principal."))
                }
                return value
            }
            let entries = RepoContext.parseList(try read(["worktree", "list", "--porcelain", "-z"]), nulSeparated: true)
            guard let main = entries.first, main.path == root, !main.bare,
                  try read(["rev-parse", "--show-toplevel"]) == root + "\n" else {
                throw WorktreeCleanupError(message: tx("This folder is not the main checkout.", "La carpeta no es la copia principal."))
            }
            let children = entries.dropFirst().compactMap { relative($0.path, to: root) }
            let folders = try read(["rev-parse", "--path-format=absolute", "--git-dir", "--git-common-dir"])
                .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            guard folders.count == 3 else {
                throw WorktreeCleanupError(message: tx("Could not check the main checkout.", "No se pudo revisar la copia principal."))
            }
            let admin = folders[0]
            var configError = ""
            guard let view = WorktreeConfigView.open(root, gitDir: admin, commonDir: folders[1], error: &configError), !view.hasFilters else {
                throw WorktreeCleanupError(message: tx("Could not rule out external Git filters.", "No se pudieron descartar filtros externos de Git."))
            }
            let index = try read(["ls-files", "--stage", "-z"]).split(separator: "\0").compactMap { record in
                record.firstIndex(of: "\t").map { (link: record.hasPrefix("160000 "), path: String(record[record.index(after: $0)...])) }
            }
            let tracked = Set(index.map(\.path))
            let checked = view.status(["--ignored=matching", "--untracked-files=normal"])
            guard checked.status == 0, readWarning(checked.err) == nil else {
                throw WorktreeCleanupError(message: tx("Could not check the main checkout.", "No se pudo revisar la copia principal."))
            }
            let status = checked.out
            var ignored: [String] = [], untracked: [String] = []
            result.lastActivity = recentActivity(wt: root, admin: admin).newest
            // Status does not look inside submodules, so each one counts as active on its folder's date, changed or not.
            for link in index where link.link && pathExists(root + "/" + link.path + "/.git") {
                guard let t = modificationTime(root + "/" + link.path) else { continue }
                let date = Date(timeIntervalSince1970: t)
                result.lastActivity = max(result.lastActivity ?? date, date)
            }
            for (xy, path) in parseStatusXY(status) {
                let rel = path.hasSuffix("/") ? String(path.dropLast()) : path
                if children.contains(where: { rel == $0 || rel.hasPrefix($0 + "/") || $0.hasPrefix(rel + "/") }) { continue }
                if xy != "!!", let t = modificationTime(root + "/" + rel) {
                    let date = Date(timeIntervalSince1970: t)
                    result.lastActivity = max(result.lastActivity ?? date, date)
                }
                guard !activityOnly, path.hasSuffix("/"), realDirectoryChain(wt: root, rel: rel) else { continue }
                if xy == "!!" { ignored.append(rel) }
                if xy == "??" { untracked.append(root + "/" + rel) }
            }
            if activityOnly { return result }
            result.regenerable = regenerableDirs(wt: root, ignored: ignored, tracked: tracked, childRels: children)
            let safe = Set(result.regenerable.map(\.path))
            result.otherIgnoredDirs = ignored.map { root + "/" + $0 }.filter { !safe.contains($0) }.sorted()
            result.untrackedDirs = untracked.sorted()
        } catch {
            result.error = (error as? WorktreeCleanupError)?.message ?? tx("Could not read the project.", "No se pudo leer el proyecto.")
        }
        return result
    }

    static func emptyMainProject(
        repoRoot: String, planned: [WorktreeRegenerableDir], busyDirs: [String]?
    ) -> (emptied: [String], problems: [String]) {
        guard let busyDirs else { return ([], [tx("Could not check which folders are in use.", "No se pudo comprobar qué carpetas están en uso.")]) }
        let busy = Set(busyDirs + busyDirs.map(realPath))
        let root = realPath(repoRoot)
        var emptied: [String] = [], problems: [String] = []
        for dir in planned {
            beforeEmptyHook?(dir.path)
            let current = scanMainProject(repoRoot: root)
            if let error = current.error { problems.append(error); break }
            guard let fresh = current.regenerable.first(where: { $0 == dir }) else {
                problems.append(tx("The folder changed since it was checked: ", "La carpeta cambió desde que se revisó: ") + dir.path)
                continue
            }
            guard !busy.contains(where: { $0 == dir.path || $0.hasPrefix(dir.path + "/") }) else {
                problems.append(tx("Folder in use: ", "Carpeta en uso: ") + dir.path)
                continue
            }
            guard let staging = stagingRoot(worktree: root) else {
                problems.append(tx("Could not prepare to empty ", "No se pudo preparar el vaciado de ") + dir.path)
                continue
            }
            if let error = discard(fresh, worktree: root, stagingRoot: staging) { problems.append(dir.path + ": " + CleanupText.worktreeProblem(error)) }
            else { emptied.append(dir.path) }
        }
        return (emptied, problems)
    }
}
