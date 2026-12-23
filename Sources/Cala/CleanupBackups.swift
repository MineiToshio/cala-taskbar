import Foundation

/// Identifies a saved git ref that can be recovered as a branch.
struct CalaBackup: Identifiable, Equatable {
    /// Distinguishes saved work, legacy stashes, orphan commits, and reflog commits.
    enum Kind {
        case work, legacyChanges, orphan, reflog, message
    }

    /// Uniquely identifies the ref within its repository.
    var id: String { repoRoot + "\n" + ref }
    let repoRoot: String
    let ref: String
    let sha: String
    let name: String
    let kind: Kind
    let date: Date
    /// The matching blob preserves config.worktree verbatim, outside the checkout tree.
    /// Never activate a saved Git configuration automatically.
    var worktreeConfigRef: String? = nil
    var bundle: CleanupBundle?
    var messageDirectory: URL?
}

/// Discovers saved work and restores git refs or checkouts moved to Trash.
enum CleanupBackups {
    // Keep a recovery index independent of the scan cache and legacy Trash
    // journal. A missing session must not make the final checkout disappear.
    private static let recoveryLock = NSLock()

    private static func registry(_ log: URL) -> URL {
        log.deletingLastPathComponent().appendingPathComponent("saved-worktrees.json")
    }

    private static func saved(_ log: URL) throws -> [String: Set<String>] {
        let fd = open(registry(log).path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { return [:] }
            throw CocoaError(.fileReadUnknown)
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == geteuid(), st.st_mode & S_IFMT == S_IFREG else {
            throw CocoaError(.fileReadNoPermission)
        }
        let bytes = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data()
        return try JSONDecoder().decode([String: Set<String>].self, from: bytes)
    }

    static func remember(repo: String, ref: String, trashLog: URL) throws {
        try recoveryLock.withLock {
            let url = registry(trashLog), folder = url.deletingLastPathComponent().path
            let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC
            if !WorktreeCleanupCore.pathExists(folder), errno == ENOENT {
                let parent = open((folder as NSString).deletingLastPathComponent, flags)
                guard parent >= 0 else { throw CocoaError(.fileWriteNoPermission) }
                defer { close(parent) }
                guard mkdirat(parent, (folder as NSString).lastPathComponent, 0o700) == 0 else { throw CocoaError(.fileWriteUnknown) }
            }
            let dir = open(folder, flags)
            guard dir >= 0 else { throw CocoaError(.fileWriteNoPermission) }
            defer { close(dir) }
            var info = stat()
            guard fstat(dir, &info) == 0, info.st_uid == geteuid(), CleanupFS.stillAtPath(dir, folder) else {
                throw CocoaError(.fileWriteNoPermission)
            }
            var index = try saved(trashLog)
            if index[repo, default: []].insert(ref).inserted {
                let tmp = ".saved-" + UUID().uuidString
                let fd = openat(dir, tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
                defer { close(fd) }
                let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
                try file.write(contentsOf: JSONEncoder().encode(index))
                try file.synchronize()
                guard CleanupFS.stillAtPath(dir, folder), renameat(dir, tmp, dir, url.lastPathComponent) == 0,
                      fsync(dir) == 0 else { throw CocoaError(.fileWriteUnknown) }
            }
            guard CleanupFS.stillAtPath(dir, folder), try saved(trashLog) == index,
                  list(repos: [], trashLog: trashLog, includeRepo: { $0 == repo }).contains(where: { $0.ref == ref && $0.kind == .work })
            else { throw CocoaError(.fileReadUnknown) }
        }
    }

    static func list(repos: [String]) -> [CalaBackup] {
        // Discovery is read-only. AppPaths.supportDirectory can migrate the old support folder.
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let current = support.appendingPathComponent("Cala/trashed-worktrees.json")
        let legacy = support.appendingPathComponent("MacTaskbar/trashed-worktrees.json")
        let remembered = (try? saved(current)) ?? [:]
        let legacyRepos = WorktreeTrashLog.load(legacy).map(\.repo) + Array(((try? saved(legacy)) ?? [:]).keys)
        return list(repos: repos + Array(remembered.keys) + legacyRepos, trashLog: current)
    }

    static func list(repos: [String], trashLog: URL) -> [CalaBackup] {
        list(repos: repos, trashLog: trashLog, includeRepo: { _ in true })
    }

    static func list(repos: [String], trashLog: URL, includeRepo: (String) -> Bool) -> [CalaBackup] {
        let remembered = (try? saved(trashLog)) ?? [:]
        let roots = (repos + WorktreeTrashLog.load(trashLog).map(\.repo) + Array(remembered.keys)).filter(includeRepo)
        var backups: [CalaBackup] = []
        for repo in Set(roots.map(WorktreeCleanupCore.realPath)) where WorktreeCleanupCore.isRealDirectory(repo) {
            let result = WorktreeGit.run(["for-each-ref", "--format=%(refname)%00%(objectname)%00%(creatordate:unix)%00%(objecttype)",
                                          "refs/cala-backups/"], cwd: repo)
            guard result.status == 0 else { continue }
            let records = result.out.split(separator: "\n")
            let configs = Set(records.compactMap { line -> String? in
                let fields = line.components(separatedBy: "\0")
                guard fields.count == 4, fields[3] == "blob", fields[0].hasPrefix("refs/cala-backups/config/") else { return nil }
                return fields[0]
            })
            for line in records {
                let fields = line.components(separatedBy: "\0")
                guard fields.count == 4 else { continue }
                if fields[3] == "blob", fields[0] == "refs/cala-backups/admin/COMMIT_EDITMSG/" + fields[1] {
                    // Message refs remain recoverable when their private bundle expires.
                    backups.append(CalaBackup(repoRoot: repo, ref: fields[0], sha: fields[1],
                        name: "COMMIT_EDITMSG · " + (repo as NSString).lastPathComponent,
                        kind: .message, date: .distantPast,
                        messageDirectory: trashLog.deletingLastPathComponent().appendingPathComponent(CleanupBundle.folder)))
                    continue
                }
                guard fields[3] == "commit", let seconds = TimeInterval(fields[2]),
                      let (name, kind) = parseRef(fields[0], sha: fields[1], repo: repo) else { continue }
                let config = "refs/cala-backups/config/" + name + "-" + fields[1].prefix(8)
                backups.append(CalaBackup(repoRoot: repo, ref: fields[0], sha: fields[1], name: name, kind: kind,
                                          date: Date(timeIntervalSince1970: seconds),
                                          worktreeConfigRef: kind == .work && configs.contains(config) ? config : nil))
            }
        }
        // A single missing admin blob can break for-each-ref for the entire
        // repository. The private catalog is independent of that command.
        var indices = Dictionary(uniqueKeysWithValues: backups.enumerated().map { ($1.id, $0) })
        for bundle in CleanupBundle.list(support: trashLog.deletingLastPathComponent()) {
            let record = bundle.record
            guard includeRepo(record.repo) else { continue }
            for (ref, oid) in record.refs {
                let name: String, kind: CalaBackup.Kind
                if ref == "refs/cala-backups/admin/COMMIT_EDITMSG/" + oid {
                    name = "COMMIT_EDITMSG · " + (record.repo as NSString).lastPathComponent
                    kind = .message
                } else if let parsed = parseRef(ref, sha: oid, repo: record.repo) {
                    (name, kind) = parsed
                } else { continue }
                var backup = CalaBackup(repoRoot: record.repo, ref: ref, sha: oid, name: name, kind: kind,
                                        date: record.date, bundle: bundle, messageDirectory: kind == .message ? bundle.directory : nil)
                if kind == .work {
                    let config = ref.replacingOccurrences(of: "/work/", with: "/config/")
                    if record.refs[config] != nil { backup.worktreeConfigRef = config }
                }
                if let index = indices[backup.id] {
                    if backups[index].bundle == nil { backups[index] = backup }
                } else {
                    indices[backup.id] = backups.count
                    backups.append(backup)
                }
            }
        }
        return backups.sorted {
            if ($0.kind == .message) != ($1.kind == .message) { return $1.kind == .message }
            return $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date }
    }

    /// Repository and date of the copies that share a name, by id, with the short commit when those match too.
    static func details(_ backups: [CalaBackup]) -> [String: String] {
        let repeated = Dictionary(grouping: backups, by: \.name).values.filter { $0.count > 1 }.joined()
        let format = Date.FormatStyle.dateTime.day().month(.abbreviated).year().hour().minute().locale(Locale(identifier: tx("en", "es")))
        let details = repeated.map { backup in
            // A commit message found only in Git has no date.
            let date = backup.date == .distantPast ? nil : backup.date.formatted(format)
            return (backup, [(backup.repoRoot as NSString).lastPathComponent, date].compactMap { $0 }.joined(separator: " · "))
        }
        let shown = Dictionary(grouping: details) { $0.0.name + "\n" + $0.1 }
        return Dictionary(details.map { backup, detail in
            (backup.id, shown[backup.name + "\n" + detail]?.count == 1 ? detail : detail + " · " + backup.sha.prefix(8))
        }, uniquingKeysWith: { first, _ in first })
    }

    private static func parseRef(_ ref: String, sha: String, repo: String) -> (String, CalaBackup.Kind)? {
        let namespace = "refs/cala-backups/", suffix = "-" + sha.prefix(8)
        guard [40, 64].contains(sha.count), sha.allSatisfy(\.isHexDigit),
              ref.hasPrefix(namespace), ref.hasSuffix(suffix) else { return nil }
        var name = String(ref.dropFirst(namespace.count).dropLast(suffix.count))
        let parts = name.components(separatedBy: "/")
        if parts.count == 2 {
            let types: [String: CalaBackup.Kind] = ["orphan": .orphan, "reflog": .reflog, "work": .work]
            guard let kind = types[parts[0]], !parts[1].isEmpty else { return nil }
            return (parts[1], kind)
        }
        var kind = CalaBackup.Kind.orphan
        for (tag, type) in [("-work", CalaBackup.Kind.work), ("-changes", .legacyChanges), ("-reflog", .reflog)] where name.hasSuffix(tag) {
            if type == .legacyChanges {
                // stash create writes W(H,I), with an index commit I whose only parent is H.
                let w = WorktreeGit.readText(["show", "--no-show-signature", "--no-ext-diff", "--no-textconv", "-s", "--format=%P", sha], cwd: repo)
                let parents = w.out.split(whereSeparator: \.isWhitespace)
                guard w.status == 0, parents.count == 2 else { break }
                let index = WorktreeGit.readText(["show", "--no-show-signature", "--no-ext-diff", "--no-textconv", "-s", "--format=%P%n%s", String(parents[1])], cwd: repo)
                guard index.status == 0, index.out.hasPrefix(String(parents[0]) + "\nindex on ") else { break }
            }
            name = String(name.dropLast(tag.count))
            kind = type
            break
        }
        guard !name.isEmpty, !name.contains("/") else { return nil }
        return (name, kind)
    }

    /// Git creates the branch atomically. Only a name collision retries with the next suffix.
    static func restoreAsBranch(_ b: CalaBackup, discardAfterSuccess: Bool = true) -> Result<String, WorktreeCleanupError> {
        if let bundle = b.bundle {
            do {
                guard bundle.record.refs[b.ref] == b.sha, bundle.record.repo == b.repoRoot else {
                    throw WorktreeCleanupError(message: "Invalid recovery record")
                }
                do {
                    try WorktreeCleanupCore.verifyPublished(bundle.record.refs, config: nil, repo: b.repoRoot)
                } catch {
                    // Import every tip together, including staged work and administrative blobs.
                    try bundle.restore()
                }
            } catch {
                return .failure(.init(message: tx("Could not recover this copy. The private backup was kept.",
                                                   "No se pudo recuperar esta copia. Se conservó la copia privada.")))
            }
        }
        if b.bundle == nil, (try? WorktreeCleanupCore.verifyObjects([b.ref: b.sha], repo: b.repoRoot)) == nil {
            return .failure(.init(message: tx("Git could not verify the saved objects.", "Git no pudo verificar los objetos guardados.")))
        }
        let current = WorktreeGit.readText(["show-ref", "--verify", "--hash", b.ref], cwd: b.repoRoot)
        guard current.status == 0, current.out == b.sha + "\n" else {
            return .failure(.init(message: tx("The saved copy changed. Scan again.", "La copia guardada cambió. Vuelve a analizar.")))
        }
        if b.kind == .message {
            guard let directory = b.messageDirectory,
                  let file = try? CleanupBundle.exportMessage(directory: directory, repo: b.repoRoot, ref: b.ref, oid: b.sha) else {
                return .failure(.init(message: tx("Could not recover the draft message.", "No se pudo recuperar el borrador del mensaje.")))
            }
            return .success(file)
        }
        guard let (name, kind) = parseRef(b.ref, sha: b.sha, repo: b.repoRoot) else {
            return .failure(.init(message: tx("Invalid backup reference.", "Referencia de copia inválida.")))
        }
        var commit = b.sha
        if kind == .legacyChanges {
            let r = WorktreeGit.run(["commit-tree", b.sha + "^{tree}", "-p", b.sha + "^1", "-m", tx("Cala: work from \(name)", "Cala: trabajo de \(name)")],
                                    cwd: b.repoRoot, extraEnv: WorktreeCleanupCore.backupIdentity)
            guard r.status == 0 else { return .failure(.init(message: tx("Could not restore the copy.", "No se pudo recuperar la copia."))) }
            commit = r.out.trimmingCharacters(in: .newlines)
        }
        let shortName = name.utf8.count > 200 ? "worktree" : name
        var base = "cala/restaurado-" + shortName + "-" + b.sha.prefix(8)
        var number = 1
        while true {
            let branch = number == 1 ? base : base + "-\(number)"
            let r = WorktreeGit.run(["branch", "--no-track", "--", branch, commit], cwd: b.repoRoot)
            if r.status == 0 {
                if discardAfterSuccess && kind == .work { b.bundle?.discard() }
                return .success(branch)
            }
            guard WorktreeGit.readText(["show-ref", "--verify", "--quiet", "refs/heads/" + branch], cwd: b.repoRoot).status == 0 else {
                if base.hasPrefix("cala/") {
                    base = "cala-restaurado-" + b.sha.prefix(12)
                    number = 1
                    continue
                }
                return .failure(.init(message: tx("Could not create the branch.", "No se pudo crear la rama.")))
            }
            number += 1
        }
    }

    static var beforePublish: ((String) -> Void)?

    static func restoreWorktree(_ b: CalaBackup, at path: String) -> Result<String, WorktreeCleanupError> {
        let failure = WorktreeCleanupError(message: tx("Choose a new location to restore the copy.", "Se necesita una ruta nueva para recuperar la copia."))
        let parent = (path as NSString).deletingLastPathComponent
        guard b.kind != .message, path.hasPrefix("/"), !path.utf8.contains(0), !WorktreeCleanupCore.pathExists(path),
              WorktreeCleanupCore.isRealDirectory(parent) else { return .failure(failure) }
        var template = (parent + "/.cala-restore-XXXXXX").utf8CString
        guard let temp = template.withUnsafeMutableBufferPointer({ mkdtemp($0.baseAddress!).map { String(cString: $0) } })
        else { return .failure(failure) }
        guard let temporaryID = WorktreeDirectoryID.read(temp) else { return .failure(failure) }
        defer { if WorktreeDirectoryID.read(temp) == temporaryID { _ = rmdir(temp) } }
        let checkout = temp + "/checkout"
        do {
            let branch = try restoreAsBranch(b, discardAfterSuccess: false).get()
            let r = WorktreeGit.run(["-c", "worktree.useRelativePaths=false", "-c", "core.hooksPath=/dev/null",
                                     "worktree", "add", "--", checkout, branch], cwd: b.repoRoot)
            guard r.status == 0 else {
                return .failure(.init(message: tx("Could not open the copy. Branch \(branch) was saved.", "No se pudo abrir la copia. La rama \(branch) está guardada.")))
            }
            // Resolve the backlink while the checkout is private. Updating only the known admin file
            // after publication avoids reopening (or writing into) a replacement at the chosen path.
            let admin = WorktreeGit.readText(["rev-parse", "--absolute-git-dir"], cwd: checkout)
            guard admin.status == 0, admin.out.hasPrefix("/"), admin.out.hasSuffix("\n") else {
                return .failure(.init(message: tx("The copy was kept at \(checkout).", "Se conservó la copia en \(checkout).")))
            }
            let backlink = URL(fileURLWithPath: String(admin.out.dropLast())).appendingPathComponent("gitdir")
            guard let checkoutID = WorktreeDirectoryID.read(checkout) else { return .failure(failure) }
            beforePublish?(path)
            guard WorktreeDirectoryID.read(temp) == temporaryID, WorktreeDirectoryID.read(checkout) == checkoutID,
                  renamex_np(checkout, path, UInt32(RENAME_EXCL)) == 0 else {
                return .failure(.init(message: tx("The destination changed. Check the copy at \(checkout).",
                                                  "El destino cambió. Revisa la copia en \(checkout).")))
            }
            do { try Data((WorktreeCleanupCore.realPath(parent) + "/" + (path as NSString).lastPathComponent + "/.git\n").utf8).write(to: backlink, options: .atomic) }
            catch { return .failure(.init(message: tx("The copy was restored at \(path), but its Git record could not be updated.", "Se recuperó la copia en \(path), pero no se pudo actualizar su registro de Git."))) }
            if b.kind == .work { b.bundle?.discard() }
            return .success(path)
        } catch { return .failure(.init(message: tx("Could not restore the checkout.", "No se pudo restaurar la copia."))) }
    }

    static func putBack(_ r: WorktreeTrashRecord, fileExists: (String) -> Bool) -> String? {
        let problem = tx("Could not put the copy back. Check its original folder.", "No se pudo devolver la copia. Comprueba la carpeta original.")
        let r = WorktreeTrashLog.reconciled(r)
        guard let source = r.trashPath, source.hasPrefix("/"), r.path.hasPrefix("/"),
              !source.utf8.contains(0), !r.path.utf8.contains(0), fileExists(source),
              let identity = WorktreeDirectoryID.read(source), r.identity == nil || identity == r.identity,
              !fileExists(r.path), fileExists((r.path as NSString).deletingLastPathComponent),
              case .success(let ctx) = RepoContext.load(r.repo),
              let entry = ctx.entries.dropFirst().first(where: { $0.path == WorktreeCleanupCore.realPath(r.path) }),
              entry.locked, (entry.lockReason ?? "") == (r.existingLock ?? WorktreeCleanupCore.trashLockReason),
              let admin = ctx.adminDir(for: r.path), WorktreeCleanupCore.isRegularFile(source + "/.git"),
              WorktreeCleanupCore.fileSize(source + "/.git") < 65_536,
              let link = try? String(contentsOfFile: source + "/.git", encoding: .utf8), link.hasPrefix("gitdir: ")
        else { return problem }
        let pointer = String(link.dropFirst(8)).trimmingCharacters(in: .newlines)
        let resolved = pointer.hasPrefix("/") ? pointer : r.path + "/" + pointer
        guard WorktreeCleanupCore.realPath(resolved) == WorktreeCleanupCore.realPath(admin),
              renamex_np(source, r.path, UInt32(RENAME_EXCL)) == 0 else { return problem }
        guard WorktreeDirectoryID.read(r.path) == identity else {
            _ = renamex_np(r.path, source, UInt32(RENAME_EXCL))
            return problem
        }
        return nil
    }

    static func trashAutoEmpties(
        read: () -> Any? = { CFPreferencesCopyAppValue("FXRemoveOldTrashItems" as CFString, "com.apple.finder" as CFString) }
    ) -> Bool { (read() as? Bool) == true }
}
