import Foundation

/// Identifies a saved git ref that can be recovered as a branch.
struct CalaBackup: Identifiable, Equatable {
    /// Distinguishes saved work, legacy stashes, orphan commits, and reflog commits.
    enum Kind {
        case work, legacyChanges, orphan, reflog
    }

    /// Uniquely identifies the ref within its repository.
    var id: String { repoRoot + "\n" + ref }
    let repoRoot: String
    let ref: String
    let sha: String
    let name: String
    let kind: Kind
    let date: Date
}

/// Discovers saved work and restores git refs or checkouts moved to Trash.
enum CleanupBackups {
    static func list(repos: [String]) -> [CalaBackup] {
        // Discovery is read-only. AppPaths.supportDirectory can migrate the old support folder.
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let current = support.appendingPathComponent("Cala/trashed-worktrees.json")
        let legacy = support.appendingPathComponent("MacTaskbar/trashed-worktrees.json")
        return list(repos: repos, trashLog: FileManager.default.fileExists(atPath: current.path) ? current : legacy)
    }

    static func list(repos: [String], trashLog: URL) -> [CalaBackup] {
        list(repos: repos, trashLog: trashLog, includeRepo: { _ in true })
    }

    static func list(repos: [String], trashLog: URL, includeRepo: (String) -> Bool) -> [CalaBackup] {
        let roots = (repos + WorktreeTrashLog.load(trashLog).map(\.repo)).filter(includeRepo)
        var backups: [CalaBackup] = []
        for repo in Set(roots.map(WorktreeCleanupCore.realPath)) where WorktreeCleanupCore.isRealDirectory(repo) {
            let result = WorktreeGit.run(["for-each-ref", "--format=%(refname)%00%(objectname)%00%(creatordate:unix)%00%(objecttype)",
                                          "refs/cala-backups/"], cwd: repo)
            guard result.status == 0 else { continue }
            for line in result.out.split(separator: "\n") {
                let fields = line.components(separatedBy: "\0")
                guard fields.count == 4, fields[3] == "commit", let seconds = TimeInterval(fields[2]),
                      let (name, kind) = parseRef(fields[0], sha: fields[1]) else { continue }
                backups.append(CalaBackup(repoRoot: repo, ref: fields[0], sha: fields[1], name: name, kind: kind,
                                          date: Date(timeIntervalSince1970: seconds)))
            }
        }
        return backups.sorted { $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date }
    }

    private static func parseRef(_ ref: String, sha: String) -> (String, CalaBackup.Kind)? {
        let namespace = "refs/cala-backups/", suffix = "-" + sha.prefix(8)
        guard [40, 64].contains(sha.count), sha.allSatisfy(\.isHexDigit),
              ref.hasPrefix(namespace), ref.hasSuffix(suffix) else { return nil }
        var name = String(ref.dropFirst(namespace.count).dropLast(suffix.count))
        var kind = CalaBackup.Kind.orphan
        for (tag, type) in [("-work", CalaBackup.Kind.work), ("-changes", .legacyChanges), ("-reflog", .reflog)] where name.hasSuffix(tag) {
            name = String(name.dropLast(tag.count))
            kind = type
            break
        }
        guard !name.isEmpty, !name.contains("/") else { return nil }
        return (name, kind)
    }

    /// Git creates the branch atomically. Only a name collision retries with the next suffix.
    static func restoreAsBranch(_ b: CalaBackup) -> Result<String, WorktreeCleanupError> {
        guard let (name, kind) = parseRef(b.ref, sha: b.sha) else { return .failure(.init(message: "Referencia de copia inválida.")) }
        let current = WorktreeGit.run(["show-ref", "--verify", "--hash", b.ref], cwd: b.repoRoot)
        guard current.status == 0, current.out == b.sha + "\n" else {
            return .failure(.init(message: "La copia guardada cambió. Vuelve a analizar."))
        }
        var commit = b.sha
        if kind == .legacyChanges {
            let r = WorktreeGit.run(["commit-tree", b.sha + "^{tree}", "-p", b.sha + "^1", "-m", "Cala: trabajo de " + name],
                                    cwd: b.repoRoot, extraEnv: WorktreeCleanupCore.backupIdentity)
            guard r.status == 0 else { return .failure(.init(message: WorktreeCleanupCore.gitMessage(r.err, or: "No se pudo recuperar la copia."))) }
            commit = r.out.trimmingCharacters(in: .newlines)
        }
        let base = "cala/restaurado-" + name + "-" + b.sha.prefix(8)
        var number = 1
        while true {
            let branch = number == 1 ? base : base + "-\(number)"
            let r = WorktreeGit.run(["branch", "--no-track", "--", branch, commit], cwd: b.repoRoot)
            if r.status == 0 { return .success(branch) }
            guard WorktreeGit.run(["show-ref", "--verify", "--quiet", "refs/heads/" + branch], cwd: b.repoRoot).status == 0 else {
                return .failure(.init(message: WorktreeCleanupCore.gitMessage(r.err, or: "No se pudo crear la rama.")))
            }
            number += 1
        }
    }

    static func restoreWorktree(_ b: CalaBackup, at path: String) -> Result<String, WorktreeCleanupError> {
        // git accepts an existing empty directory. Reserve a new one before creating any branch.
        guard path.hasPrefix("/"), !path.utf8.contains(0), mkdir(path, 0o700) == 0 else {
            return .failure(.init(message: "Se necesita una ruta nueva para recuperar la copia."))
        }
        switch restoreAsBranch(b) {
        case .failure(let error):
            _ = rmdir(path)
            return .failure(error)
        case .success(let branch):
            let r = WorktreeGit.run(["worktree", "add", "--", path, branch], cwd: b.repoRoot)
            guard r.status == 0 else {
                _ = rmdir(path)
                return .failure(.init(message: "La rama " + branch + " está guardada. " + WorktreeCleanupCore.gitMessage(r.err, or: "No se pudo abrir la copia.")))
            }
            return .success(path)
        }
    }

    static func putBack(_ r: WorktreeTrashRecord, fileExists: (String) -> Bool) -> String? {
        guard let source = r.trashPath, source.hasPrefix("/"), r.path.hasPrefix("/"),
              !source.utf8.contains(0), !r.path.utf8.contains(0),
              fileExists(source), WorktreeCleanupCore.isRealDirectory(source),
              !fileExists(r.path), fileExists((r.path as NSString).deletingLastPathComponent) else {
            return "No se pudo devolver la copia. Comprueba la Papelera y su carpeta original."
        }
        guard renamex_np(source, r.path, UInt32(RENAME_EXCL)) == 0 else {
            return "No se pudo devolver la copia: " + String(cString: strerror(errno))
        }
        return nil
    }

    static func trashAutoEmpties(
        read: () -> Any? = { CFPreferencesCopyAppValue("FXRemoveOldTrashItems" as CFString, "com.apple.finder" as CFString) }
    ) -> Bool { (read() as? Bool) == true }
}
