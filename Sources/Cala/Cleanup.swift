import SwiftUI
import AppKit

// MARK: - Git helper

enum Git {
    struct Result { var out: String; var err: String; var status: Int32 }

    /// `/usr/bin/git` is a shim that pops up the "install developer tools" dialog when they are missing, so it is
    /// only used when a real developer directory is installed.
    static let available: Bool = {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select"); p.arguments = ["-p"]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }()

    /// Runs /usr/bin/git without ever prompting or taking optional locks. Off-main only.
    static func run(_ args: [String], timeout: TimeInterval = 180, environment: [String: String]? = nil) -> Result {
        let p = Process(), o = Pipe(), e = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = args
        var env = environment ?? ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"; env["GIT_OPTIONAL_LOCKS"] = "0"; env["LC_ALL"] = "C"
        p.environment = env
        p.standardOutput = o; p.standardError = e; p.standardInput = FileHandle.nullDevice
        guard available, (try? p.run()) != nil else { return Result(out: "", err: "git not available", status: -1) }
        var outData = Data(), errData = Data()
        let group = DispatchGroup()
        group.enter(); DispatchQueue.global().async { outData = o.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        group.enter(); DispatchQueue.global().async { errData = e.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        p.waitUntilExit(); group.wait(); killer.cancel()
        return Result(out: String(decoding: outData, as: UTF8.self), err: String(decoding: errData, as: UTF8.self), status: p.terminationStatus)
    }
}

// MARK: - Models

/// A top-level linked worktree, with its inner worktrees, as the window shows it. Its verdict is the group's: the
/// worst of the worktree and everything inside it, because removing it removes them all.
struct WorktreeRow: Identifiable, Equatable {
    var id: String { node.path }
    let repoRoot: String
    let mainBranch: String
    var node: WorktreeNode
    /// Estimated bytes freed by removing the group. Measured on the parent path only: inner worktrees live inside it.
    var bytes: Int64?
    var lastCommit: Date?
    var repoName: String { (repoRoot as NSString).lastPathComponent }
    var name: String { node.name }
    var verdict: WorktreeVerdict { node.groupVerdict }
}

/// A repository whose scan failed. It is shown as its own row with the reason; the other repositories still show.
struct WorktreeRepoProblem: Identifiable, Equatable {
    var id: String { repoRoot }
    let repoRoot: String
    let message: String
    var repoName: String { (repoRoot as NSString).lastPathComponent }
}

/// A worktree entry whose folder is gone (`git worktree list` marks it prunable).
struct WorktreeOrphanEntry: Identifiable, Equatable {
    var id: String { repoRoot + "\n" + entry.path }
    let repoRoot: String
    let entry: WorktreePrunable
    var repoName: String { (repoRoot as NSString).lastPathComponent }
}

/// Everything the worktree section shows, built from one scan per repository.
struct WorktreeInventory: Equatable {
    var rows: [WorktreeRow] = []
    var problems: [WorktreeRepoProblem] = []
    var orphans: [WorktreeOrphanEntry] = []

    /// `busyKnown` false means lsof could not be read: nothing can be proven idle, so every worktree that would
    /// otherwise be offered counts as in use.
    mutating func add(_ scan: WorktreeRepoScan, busyKnown: Bool) {
        if let error = scan.error {
            problems.append(WorktreeRepoProblem(repoRoot: scan.repoRoot, message: error))
            return
        }
        rows += scan.roots.map { WorktreeRow(repoRoot: scan.repoRoot, mainBranch: scan.mainBranch, node: busyKnown ? $0 : Self.assumeBusy($0)) }
        orphans += scan.prunable.map { WorktreeOrphanEntry(repoRoot: scan.repoRoot, entry: $0) }
    }

    mutating func removeRepos(_ repos: Set<String>) {
        rows.removeAll { repos.contains($0.repoRoot) }
        problems.removeAll { repos.contains($0.repoRoot) }
        orphans.removeAll { repos.contains($0.repoRoot) }
    }

    static func assumeBusy(_ node: WorktreeNode) -> WorktreeNode {
        var n = node
        n.children = n.children.map(assumeBusy)
        if n.verdict.severity < WorktreeVerdict.busy.severity { n.verdict = .busy }
        n.groupVerdict = n.children.reduce(n.verdict) { WorktreeVerdict.worst($0, $1.groupVerdict) }
        return n
    }
}

enum WorktreeSelectability: Equatable {
    /// Nothing would be lost: tick it freely.
    case free
    /// Unique changes: it can be ticked, and deleting asks to back up or to confirm the loss.
    case confirm
    /// Locked, in use, another repository inside or an error: never offered.
    case blocked
}

/// What deleting would lose: unique files and lines, and commits that are on no branch.
struct WorktreeLoss: Equatable {
    var files = 0, added = 0, removed = 0, orphanCommits = 0
}

/// The expandable detail of one worktree: its branch, every change with its class, orphan commits.
struct WorktreeDetail: Equatable {
    struct Change: Equatable {
        let path: String
        let label: String
        /// "+A −R" for unique changes that have line counts; the size for binaries and files over 8 MB.
        let lines: String?
        let unique: Bool
    }
    var branch: String
    var orphans: String?
    var uniqueTotal: String?
    var changes: [Change]
    var hiddenChanges: Int

    static func make(_ node: WorktreeNode, mainBranch: String, limit: Int = 40) -> WorktreeDetail {
        let order: [WorktreeChangeKind] = [.unique, .laneConfig, .identicalToCommitted, .generated]
        let sorted = node.changes.sorted { a, b in
            let ia = order.firstIndex(of: a.kind) ?? 0, ib = order.firstIndex(of: b.kind) ?? 0
            return ia != ib ? ia < ib : a.path < b.path
        }
        let changes = sorted.prefix(limit).map { c in
            Change(path: c.path, label: WorktreeText.kind(c), lines: WorktreeText.lines(c), unique: c.kind == .unique)
        }
        let unique = node.changes.filter { $0.kind == .unique }
        let total = unique.isEmpty ? nil : calendarText(
            "Unique: \(unique.count) file\(unique.count == 1 ? "" : "s") · +\(unique.reduce(0) { $0 + $1.added }) −\(unique.reduce(0) { $0 + $1.removed }) lines",
            "Únicos: \(unique.count) archivo\(unique.count == 1 ? "" : "s") · +\(unique.reduce(0) { $0 + $1.added }) −\(unique.reduce(0) { $0 + $1.removed }) líneas")
        let orphans = node.orphanCommits > 0 ? calendarText("\(node.orphanCommits) commit\(node.orphanCommits == 1 ? "" : "s") on no branch",
                                                             "\(node.orphanCommits) commit\(node.orphanCommits == 1 ? "" : "s") fuera de cualquier rama") : nil
        return WorktreeDetail(branch: WorktreeText.branch(node, mainBranch: mainBranch), orphans: orphans, uniqueTotal: total,
                              changes: Array(changes), hiddenChanges: max(0, sorted.count - limit))
    }
}

/// Every user-facing text of the worktree section, in English and Spanish.
enum WorktreeText {
    static func selectability(_ v: WorktreeVerdict) -> WorktreeSelectability {
        if v.removable { return .free }
        if v.needsBackupOrConfirm { return .confirm }
        return .blocked
    }

    static func status(_ v: WorktreeVerdict, mainBranch: String) -> String {
        switch v {
        case .locked: return calendarText("Locked · never removed", "Bloqueado · no se borra")
        case .busy: return calendarText("In use", "En uso")
        case .foreignNested: return calendarText("Contains another repository", "Contiene otro repositorio")
        case .error(let m): return core(m)
        case .cleanMerged: return calendarText("Merged into \(mainBranch) · safe", "Fusionado en \(mainBranch) · seguro")
        case .clean: return calendarText("No changes · branch is kept", "Sin cambios · la rama se conserva")
        case .disposable: return calendarText("Only config/generated · safe", "Solo config/generados · seguro")
        case .unique: return calendarText("Unique changes", "Cambios únicos")
        }
    }

    static func tone(_ v: WorktreeVerdict) -> StatusTone {
        if case .error = v { return .critical }
        switch selectability(v) {
        case .free: return .ok
        case .confirm: return .attention
        case .blocked: return .normal
        }
    }

    /// The core's own short English messages, in the app's language. Messages of git, tar or the file system are
    /// never reworded: they get a translated label in front and stay as they came.
    static func core(_ message: String) -> String {
        let tools: [(tag: String, en: String, es: String)] = [
            (WorktreeCleanupCore.tagGit, "Git error: ", "Error de git: "),
            (WorktreeCleanupCore.tagTar, "tar error: ", "Error de tar: "),
            (WorktreeCleanupCore.tagFile, "File error: ", "Error de archivo: "),
        ]
        for t in tools {
            if let r = message.range(of: t.tag) {
                return String(message[..<r.lowerBound]) + calendarText(t.en, t.es) + String(message[r.upperBound...])
            }
        }
        let phrases: [(String, String)] = [
            ("the worktree changed since it was checked; scan again", "el worktree cambió desde que se comprobó; vuelve a analizar"),
            ("not in the worktree list anymore; scan again", "ya no está en la lista de worktrees; vuelve a analizar"),
            ("has unique changes; back them up or confirm", "tiene cambios únicos; respáldalos o confirma"),
            ("could not check which folders are in use", "no se pudo comprobar qué carpetas están en uso; no se borró nada"),
            ("could not keep the orphan commits", "no se pudieron guardar los commits sin rama"),
            ("refusing to remove the main worktree", "no se quita el worktree principal"),
            ("not in the worktree list anymore", "ya no está en la lista de worktrees"),
            ("another repository inside", "otro repositorio dentro"),
            ("on a disk that is not connected", "en un disco que no está conectado"),
            ("admin folder does not match", "la carpeta de git no coincide"),
            ("could not check commits", "no se pudieron comprobar los commits"),
            ("could not read a folder", "no se pudo leer una carpeta"),
            ("folder tree too deep to check", "árbol de carpetas demasiado profundo para comprobarlo"),
            ("the backup did not check out", "el respaldo no pasó la comprobación"),
            ("git worktree remove failed", "falló git worktree remove"),
            ("not prunable anymore", "ya no está huérfana"),
            ("folder is missing", "falta la carpeta"),
            ("no worktrees listed", "git no lista ningún worktree"),
            ("git not available", "git no está disponible"),
            ("folder exists", "la carpeta existe"),
            ("not scanned", "sin analizar"),
            ("in use", "en uso"),
            ("locked", "bloqueado"),
            ("no HEAD", "sin HEAD"),
        ]
        // The phrase is the whole message or what follows "<worktree>: ", optionally with " (detail)" after it.
        for (en, es) in phrases {
            let tr = calendarText(en, es)
            if message == en { return tr }
            if message.hasPrefix(en + " (") { return tr + String(message.dropFirst(en.count)) }
            if message.hasSuffix(": " + en) { return String(message.dropLast(en.count)) + tr }
            if let r = message.range(of: ": " + en + " (") {
                return String(message[..<r.lowerBound]) + ": " + tr + " (" + String(message[r.upperBound...])
            }
        }
        return calendarText("Error: ", "Error: ") + message
    }

    /// git's reasons for a prunable entry (git runs in English inside Cala).
    static func prunableReason(_ reason: String) -> String {
        let known: [(String, String, String)] = [
            ("gitdir file points to non-existent location", "Its folder no longer exists", "Su carpeta ya no existe"),
            ("gitdir file does not exist", "Git's link file is missing", "Falta el archivo de enlace de git"),
            ("not a valid directory", "Not a valid folder", "No es una carpeta válida"),
            ("not a valid path", "Not a valid path", "No es una ruta válida"),
            ("unable to read gitdir file", "Git's link file cannot be read", "No se puede leer el archivo de enlace de git"),
            ("invalid gitdir file", "Git's link file is not valid", "El archivo de enlace de git no es válido"),
            ("prunable", "Its folder no longer exists", "Su carpeta ya no existe"),
        ]
        for (git, en, es) in known where reason.hasPrefix(git) { return calendarText(en, es) }
        return reason
    }

    /// "+A −R" for unique text changes, the size for binaries and files over 8 MB.
    static func lines(_ c: WorktreeFileChange) -> String? {
        guard c.kind == .unique else { return nil }
        if c.binary { return c.bytes > 0 ? diskBytes(c.bytes) : nil }
        return c.added + c.removed > 0 ? "+\(c.added) −\(c.removed)" : nil
    }

    static func orphanNote(_ n: Int) -> String {
        calendarText("\(n) commit\(n == 1 ? "" : "s") on no branch; kept in refs/cala-backups",
                     "\(n) commit\(n == 1 ? "" : "s") sin rama; se guardarán en refs/cala-backups")
    }

    static func kind(_ c: WorktreeFileChange) -> String {
        switch c.kind {
        case .laneConfig: return calendarText("lane config", "config por lane")
        case .identicalToCommitted: return calendarText("identical to \(c.matchedRef ?? "a commit")", "idéntico a \(c.matchedRef ?? "un commit")")
        case .generated: return calendarText("generated", "generado")
        case .unique: return calendarText("unique", "único")
        }
    }

    static func branch(_ node: WorktreeNode, mainBranch: String) -> String {
        var parts: [String] = []
        if let b = node.branch { parts.append(calendarText("Branch \(b)", "Rama \(b)")) }
        else { parts.append(calendarText("Detached HEAD at \(node.head.prefix(8))", "HEAD separado en \(node.head.prefix(8))")) }
        parts.append(node.inMain ? calendarText("in \(mainBranch)", "en \(mainBranch)") : calendarText("not in \(mainBranch)", "no está en \(mainBranch)"))
        switch node.onRemote {
        case .some(true): parts.append(calendarText("on the remote", "en el remoto"))
        case .some(false): parts.append(calendarText("not on the remote", "no está en el remoto"))
        case .none: parts.append(calendarText("no remote", "sin remoto"))
        }
        return parts.joined(separator: " · ")
    }

    static func loss(_ node: WorktreeNode) -> WorktreeLoss {
        var l = WorktreeLoss()
        for n in [node] + WorktreeCleanupCore.descendants(node) {
            let unique = n.changes.filter { $0.kind == .unique }
            l.files += unique.count
            l.added += unique.reduce(0) { $0 + $1.added }
            l.removed += unique.reduce(0) { $0 + $1.removed }
            l.orphanCommits += n.orphanCommits
        }
        return l
    }

    static func lossText(_ l: WorktreeLoss) -> String {
        var parts: [String] = []
        if l.files > 0 {
            parts.append(calendarText("\(l.files) file\(l.files == 1 ? "" : "s") and +\(l.added)/−\(l.removed) unique lines",
                                      "\(l.files) archivo\(l.files == 1 ? "" : "s") y +\(l.added)/−\(l.removed) líneas únicas"))
        }
        if l.orphanCommits > 0 {
            parts.append(calendarText("\(l.orphanCommits) commit\(l.orphanCommits == 1 ? "" : "s") on no branch",
                                      "\(l.orphanCommits) commit\(l.orphanCommits == 1 ? "" : "s") fuera de ramas"))
        }
        return parts.joined(separator: ", ")
    }

    /// One line under the row's name saying why it has its verdict.
    static func reason(_ node: WorktreeNode, mainBranch: String) -> String {
        if node.groupVerdict != node.verdict,
           let worst = WorktreeCleanupCore.descendants(node).first(where: { $0.verdict == node.groupVerdict }) {
            return calendarText("Inner worktree \(worst.name): ", "Worktree interno \(worst.name): ") + reason(worst, mainBranch: mainBranch)
        }
        switch node.verdict {
        case .locked: return calendarText("Locked with git worktree lock; unlock it to remove it.", "Bloqueado con git worktree lock; desbloquéalo para poder quitarlo.")
        case .busy: return calendarText("A running process has its working folder inside.", "Un proceso abierto trabaja dentro de esta carpeta.")
        case .foreignNested(let p): return calendarText("Inside: ", "Dentro: ") + (WorktreeCleanupCore.relative(p, to: node.path) ?? p)
        case .error(let m): return core(m)
        case .cleanMerged: return branch(node, mainBranch: mainBranch)
        case .clean:
            // Removing it keeps the branch, but the branch itself is the only copy of that work.
            guard node.branch != nil, !node.inMain, node.onRemote != true else { return branch(node, mainBranch: mainBranch) }
            return branch(node, mainBranch: mainBranch) + " · " + calendarText("Its branch is not in \(mainBranch) or on the remote (it is kept)",
                                                                                 "Su rama no está en \(mainBranch) ni en el remoto (se conserva)")
        case .disposable:
            var counts: [String] = []
            let lane = node.changes.filter { $0.kind == .laneConfig }.count
            let same = node.changes.filter { $0.kind == .identicalToCommitted }.count
            let gen = node.changes.filter { $0.kind == .generated }.count
            if lane > 0 { counts.append(calendarText("\(lane) lane config", "\(lane) config por lane")) }
            if same > 0 { counts.append(calendarText("\(same) identical to a commit", "\(same) idéntico\(same == 1 ? "" : "s") a un commit")) }
            if gen > 0 { counts.append(calendarText("\(gen) generated", "\(gen) generado\(gen == 1 ? "" : "s")")) }
            return counts.joined(separator: " · ")
        case .unique: return lossText(loss(node))
        }
    }

    /// Selection total and alert line: always an estimate.
    static func reclaimable(_ bytes: Int64) -> String {
        calendarText("≈ \(diskBytes(bytes)) freeable (estimate: APFS clones may free less)",
                     "≈ \(diskBytes(bytes)) liberables (estimado: los clones APFS pueden liberar menos)")
    }
}

/// What the user ticked, checked against the rules: blocked rows never get in.
struct WorktreeRemovalPlan: Equatable {
    var rows: [WorktreeRow]

    static func canSelect(_ row: WorktreeRow) -> Bool { WorktreeText.selectability(row.verdict) != .blocked }

    static func make(_ rows: [WorktreeRow], selected: Set<String>) -> WorktreeRemovalPlan {
        WorktreeRemovalPlan(rows: rows.filter { selected.contains($0.id) && canSelect($0) })
    }

    var unique: [WorktreeRow] { rows.filter { $0.verdict == .unique } }
    /// Paths in the order they are removed, per group: deepest inner worktree first, the group's own path last.
    var orders: [[String]] { rows.map { WorktreeCleanupCore.removalOrder($0.node) } }
    var measured: Bool { rows.allSatisfy { $0.bytes != nil } }
    var bytes: Int64 { rows.reduce(0) { $0 + ($1.bytes ?? 0) } }

    /// One line per worktree for the confirmation, plus what a unique one would lose without a backup.
    func itemLines() -> [String] { rows.flatMap(lines(for:)) }

    /// The list in the confirmation: every unique worktree and what it would lose, always, whatever the limit;
    /// the other worktrees and `others` fill up to `limit` lines, then one "…and N more" line.
    func confirmationLines(others: [String] = [], limit: Int = 16) -> [String] {
        var out = rows.filter { $0.verdict == .unique }.flatMap(lines(for:))
        let rest = rows.filter { $0.verdict != .unique }.flatMap(lines(for:)) + others
        let room = max(0, limit - out.count)
        out += rest.prefix(room)
        let bullets = out.map { $0.hasPrefix(" ") ? $0 : "• " + $0 }
        guard rest.count > room else { return bullets }
        let n = rest.count - room
        return bullets + [calendarText("• …and \(n) more line\(n == 1 ? "" : "s")", "• …y \(n) línea\(n == 1 ? "" : "s") más")]
    }

    private func lines(for r: WorktreeRow) -> [String] {
        var lines = [r.repoName + " / " + r.name + (r.bytes.map { " (≈ " + diskBytes($0) + ")" } ?? "")]
        guard r.verdict == .unique else { return lines }
        for n in [r.node] + WorktreeCleanupCore.descendants(r.node) where n.verdict == .unique {
            var own = n
            own.children = []
            let branch = n.branch.map { calendarText("branch \($0)", "rama \($0)") } ?? calendarText("detached HEAD", "HEAD separado")
            let main = n.inMain ? calendarText("in \(r.mainBranch)", "en \(r.mainBranch)") : calendarText("not in \(r.mainBranch)", "no está en \(r.mainBranch)")
            let remote = n.onRemote.map { $0 ? calendarText("on the remote", "en el remoto") : calendarText("not on the remote", "no está en el remoto") }
                ?? calendarText("no remote", "sin remoto")
            lines.append("   " + n.name + ": " + calendarText("lost without a backup: ", "se perdería sin respaldo: ")
                         + WorktreeText.lossText(WorktreeText.loss(own)) + " · " + branch + " " + main + ", " + remote)
        }
        return lines
    }

    /// Notes after the list: branches stay, the estimated total, where backups go.
    func notes(backupEnabled: Bool, backupRoot: URL) -> [String] {
        guard !rows.isEmpty else { return [] }
        var lines = [calendarText("Worktrees are removed with git, inner ones first. Branches are kept.",
                                  "Los worktrees se quitan con git, los internos primero. Las ramas se conservan.")]
        if bytes > 0 { lines.append(WorktreeText.reclaimable(bytes)) }
        let path = (backupRoot.path as NSString).abbreviatingWithTildeInPath + "/"
        if !unique.isEmpty {
            lines.append(calendarText("“Back up and delete” saves the unique changes in \(path) first.",
                                      "«Respaldar y borrar» guarda antes los cambios únicos en \(path)."))
        } else if backupEnabled && rows.contains(where: { WorktreeRemoval.hasBackupContent($0.node) }) {
            lines.append(calendarText("Changes are backed up first in \(path).", "Antes se respaldan los cambios en \(path)."))
        }
        return lines
    }
}

enum WorktreeUniqueDecision: Equatable { case backupAndRemove, removeWithoutBackup }

/// A rescan that was asked for while another scan or a removal was running is kept until they end, then runs once.
struct PendingRescan: Equatable {
    private(set) var pending = false

    /// true: run it now. false: it waits for `becameIdle`.
    mutating func request(canRun: Bool) -> Bool {
        pending = !canRun
        return canRun
    }

    /// true once, when something was waiting and it can run now.
    mutating func becameIdle(canRun: Bool) -> Bool {
        guard pending, canRun else { return false }
        pending = false
        return true
    }
}

/// Backs up and removes a confirmed plan. No UI: the window asks first, then runs this off the main thread.
enum WorktreeRemoval {
    struct Outcome: Equatable {
        var removed: [String] = []
        var problems: [String] = []
        var backups: [URL] = []
    }

    static var backupRoot: URL { AppPaths.supportDirectory.appendingPathComponent("worktree-backups", isDirectory: true) }

    /// Something a backup would keep: any change that is not generated, or commits on no branch.
    static func hasBackupContent(_ node: WorktreeNode) -> Bool {
        ([node] + WorktreeCleanupCore.descendants(node)).contains { n in
            n.orphanCommits > 0 || n.changes.contains { $0.kind != .generated }
        }
    }

    /// Unique groups follow the decision in the confirmation; the rest follow the "back up before deleting" setting.
    static func needsBackup(_ row: WorktreeRow, decision: WorktreeUniqueDecision, backupEnabled: Bool) -> Bool {
        guard hasBackupContent(row.node) else { return false }
        return row.verdict == .unique ? decision == .backupAndRemove : backupEnabled
    }

    static func run(_ plan: WorktreeRemovalPlan, decision: WorktreeUniqueDecision, backupEnabled: Bool,
                    backupRoot: URL = backupRoot, busyDirs: [String]?) -> Outcome {
        var out = Outcome()
        // Without the list of processes nothing can be proven idle: nothing is backed up or removed.
        guard let busyDirs else {
            if !plan.rows.isEmpty {
                out.problems.append(calendarText("Cala could not check which folders are in use, so no worktree was removed. Try again.",
                                                 "Cala no pudo comprobar qué carpetas están en uso, así que no se quitó ningún worktree. Vuelve a intentarlo."))
            }
            return out
        }
        for row in plan.rows {
            if needsBackup(row, decision: decision, backupEnabled: backupEnabled) {
                do {
                    out.backups.append(try WorktreeCleanupCore.backup(row.node, repoRoot: row.repoRoot, into: backupRoot))
                } catch {
                    // No backup, no removal: the worktree stays as it is.
                    out.problems.append(row.name + ": " + calendarText("backup failed, not removed: ", "falló el respaldo, no se quitó: ")
                                        + WorktreeText.core(error.localizedDescription))
                    continue
                }
            }
            if let problem = WorktreeCleanupCore.remove(row.node, repoRoot: row.repoRoot,
                                                        confirmedUnique: row.verdict == .unique, busyDirs: busyDirs) {
                out.problems.append(WorktreeText.core(problem))
            } else {
                out.removed.append(row.id)
            }
        }
        return out
    }
}

struct CacheItem: Identifiable, Equatable {
    let id: String
    let name: String
    let note: String
    /// Folders whose contents are emptied (never the folders themselves).
    let paths: [String]
    /// Folders inside `paths` that are kept and not counted (a browser's cache has its own row).
    var excluding: [String] = []
    /// Apps that must be closed before this cache can be emptied (a running browser would corrupt it).
    var bundleIDs: [String] = []
    var bytes: Int64?
}

/// A browser whose page cache gets its own row. Only folders that hold downloaded page data are listed:
/// cookies, saved passwords, history, sessions, Local Storage and IndexedDB are never touched.
struct BrowserCache {
    let name: String
    let bundleIDs: [String]
    /// Under ~/Library/Caches: the whole folder is cache.
    let caches: String
    /// Under ~/Library/Application Support: only the cache folders below are emptied, in every profile.
    let support: String?

    static let all: [BrowserCache] = [
        BrowserCache(name: "Chrome", bundleIDs: ["com.google.Chrome"], caches: "Google/Chrome", support: "Google/Chrome"),
        BrowserCache(name: "Brave", bundleIDs: ["com.brave.Browser"], caches: "BraveSoftware/Brave-Browser", support: "BraveSoftware/Brave-Browser"),
        BrowserCache(name: "Edge", bundleIDs: ["com.microsoft.edgemac"], caches: "Microsoft Edge", support: "Microsoft Edge"),
        BrowserCache(name: "Arc", bundleIDs: ["company.thebrowser.Browser"], caches: "Arc", support: "Arc/User Data"),
        BrowserCache(name: "Vivaldi", bundleIDs: ["com.vivaldi.Vivaldi"], caches: "Vivaldi", support: "Vivaldi"),
        BrowserCache(name: "Opera", bundleIDs: ["com.operasoftware.Opera"], caches: "com.operasoftware.Opera", support: "com.operasoftware.Opera"),
        BrowserCache(name: "Chromium", bundleIDs: ["org.chromium.Chromium"], caches: "Chromium", support: "Chromium"),
        BrowserCache(name: "Firefox", bundleIDs: ["org.mozilla.firefox"], caches: "Firefox", support: nil),
        // Safari's cache is protected by macOS without Full Disk Access; it only shows up when it can be read.
        BrowserCache(name: "Safari", bundleIDs: ["com.apple.Safari"], caches: "com.apple.Safari", support: nil),
    ]

    /// Cache folders inside each Chromium profile (a folder that has a Preferences file) and at the top level.
    static let profileCaches = ["Cache", "Code Cache", "GPUCache", "DawnGraphiteCache", "DawnWebGPUCache",
                                "Service Worker/CacheStorage", "Service Worker/ScriptCache"]
    static let topCaches = ["GrShaderCache", "ShaderCache", "GraphiteDawnCache", "component_crx_cache"]

    var cachesPath: String { NSHomeDirectory() + "/Library/Caches/" + caches }

    /// Existing, readable cache folders of this browser.
    func paths() -> [String] {
        var out: [String] = []
        if Cleanup.isRealFolder(cachesPath), Cleanup.isReadable(cachesPath) { out.append(cachesPath) }
        guard let support else { return out }
        let root = NSHomeDirectory() + "/Library/Application Support/" + support
        let fm = FileManager.default
        guard Cleanup.isRealFolder(root) else { return out }
        for top in Self.topCaches where Cleanup.isRealFolder(root + "/" + top) { out.append(root + "/" + top) }
        for profile in ((try? fm.contentsOfDirectory(atPath: root)) ?? []).sorted() {
            let dir = root + "/" + profile
            guard Cleanup.isRealFolder(dir), fm.fileExists(atPath: dir + "/Preferences") else { continue }
            for sub in Self.profileCaches where Cleanup.isRealFolder(dir + "/" + sub) { out.append(dir + "/" + sub) }
        }
        return out
    }
}

// MARK: - Discovery and removal

enum Cleanup {
    /// Folders where projects live: every project Claude Code or Codex has opened (exact paths from their own
    /// config files; only the paths are read) plus the extra folders from Settings → General → Disco.
    static func projectPaths(extra: [String]) -> [String] {
        let fm = FileManager.default, home = NSHomeDirectory()
        var out: [String] = []
        if let size = (try? fm.attributesOfItem(atPath: home + "/.claude.json")[.size] as? NSNumber)?.intValue, size < 40_000_000,
           let data = fm.contents(atPath: home + "/.claude.json"),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let projects = obj["projects"] as? [String: Any] {
            out += projects.keys
        }
        if let toml = try? String(contentsOfFile: home + "/.codex/config.toml", encoding: .utf8),
           let regex = try? NSRegularExpression(pattern: #"\[projects\."([^"]+)"\]"#) {
            let range = NSRange(toml.startIndex..., in: toml)
            for m in regex.matches(in: toml, range: range) { if let r = Range(m.range(at: 1), in: toml) { out.append(String(toml[r])) } }
        }
        out += ProjectsCore.configuredCloneCandidates(extra)
        var seen = Set<String>()
        return out.filter { p in
            var isDir: ObjCBool = false
            return p.hasPrefix("/") && fm.fileExists(atPath: p + "/.git") && fm.fileExists(atPath: p, isDirectory: &isDir) && isDir.boolValue && seen.insert(p).inserted
        }
    }

    /// The main worktree of every repository found, once per repository however many of its worktrees are projects.
    /// A project git cannot list is still returned, so its scan error shows on its own row.
    static func repositories(extra: [String]) -> [String] {
        guard Git.available else { return [] }
        var seen = Set<String>(), out: [String] = []
        for project in projectPaths(extra: extra) {
            let r = Git.run(["-C", project, "worktree", "list", "--porcelain"], timeout: 30)
            let first = r.out.split(separator: "\n").first.map(String.init) ?? ""
            let main = r.status == 0 && first.hasPrefix("worktree ") ? String(first.dropFirst(9)) : project
            let key = WorktreeCleanupCore.realPath(main)
            if seen.insert(key).inserted { out.append(key) }
        }
        return out
    }

    /// Working directories of this user's running processes (one `lsof` call). nil when they could not be read: then
    /// every worktree counts as in use (`WorktreeInventory.assumeBusy`), so nothing is offered for removal on a guess.
    static func busyDirectories() -> [String]? {
        let p = Process(), o = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        p.arguments = ["-a", "-d", "cwd", "-Fn", "-u", String(getuid())]
        p.standardOutput = o; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        // lsof can stall on an unreachable network volume; a stuck scan must not block the window forever.
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: killer)
        let data = o.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit(); killer.cancel()
        guard p.terminationReason == .exit, p.terminationStatus == 0 || !data.isEmpty else { return nil }
        return String(decoding: data, as: UTF8.self).split(separator: "\n").filter { $0.hasPrefix("n") }.map { String($0.dropFirst()) }
    }

    static func lastCommit(_ path: String) -> Date? {
        let t = Git.run(["-C", path, "log", "-1", "--format=%ct"], timeout: 30)
        return TimeInterval(t.out.trimmingCharacters(in: .whitespacesAndNewlines)).map { Date(timeIntervalSince1970: $0) }
    }

    // MARK: Caches

    static func caches() -> [CacheItem] {
        let h = NSHomeDirectory()
        let browserCaches = BrowserCache.all.map(\.cachesPath).filter(isRealFolder)
        let list: [(String, String, String)] = [
            (h + "/Library/Developer/Xcode/DerivedData", "Xcode DerivedData", calendarText("Build output; Xcode recreates it.", "Resultado de compilar; Xcode lo recrea.")),
            (h + "/Library/Developer/Xcode/iOS DeviceSupport", calendarText("Xcode device support", "Soporte de dispositivos de Xcode"), calendarText("Downloaded again when you connect a device.", "Se vuelve a descargar al conectar un dispositivo.")),
            (h + "/.npm/_cacache", calendarText("npm cache", "Caché de npm"), calendarText("Packages are downloaded again on demand.", "Los paquetes se vuelven a bajar cuando hacen falta.")),
            (h + "/.cache", "~/.cache", calendarText("May include downloaded models or browsers; they are fetched again.", "Puede incluir modelos o navegadores descargados; se vuelven a bajar.")),
            (h + "/.gradle/caches", calendarText("Gradle cache", "Caché de Gradle"), calendarText("Dependencies are downloaded again.", "Las dependencias se vuelven a bajar.")),
            (h + "/.bun/install/cache", calendarText("Bun cache", "Caché de Bun"), calendarText("Packages are downloaded again on demand.", "Los paquetes se vuelven a bajar cuando hacen falta.")),
            (h + "/.cargo/registry/cache", calendarText("Cargo cache", "Caché de Cargo"), calendarText("Crates are downloaded again on demand.", "Los crates se vuelven a bajar cuando hacen falta.")),
        ]
        var items: [CacheItem] = []
        let appCaches = h + "/Library/Caches"
        if isRealFolder(appCaches) {
            items.append(CacheItem(id: appCaches, name: calendarText("App caches", "Cachés de apps"),
                                   note: calendarText("Apps rebuild them as needed. Quit big apps first. Browsers have their own rows.", "Las apps las regeneran. Cierra antes las apps grandes. Los navegadores van aparte."),
                                   paths: [appCaches], excluding: browserCaches))
        }
        for b in BrowserCache.all {
            let paths = b.paths()
            guard !paths.isEmpty else { continue }
            items.append(CacheItem(id: "browser:" + b.bundleIDs[0], name: calendarText("\(b.name) — page cache", "\(b.name) — caché de páginas"),
                                   note: calendarText("Images, videos and files pages keep to load faster. Passwords, cookies, history and sessions stay.", "Imágenes, videos y archivos que las páginas guardan para cargar más rápido. Contraseñas, cookies, historial y sesiones se conservan."),
                                   paths: paths, bundleIDs: b.bundleIDs))
        }
        for (path, name, note) in list where isRealFolder(path) {
            items.append(CacheItem(id: path, name: name, note: note, paths: [path]))
        }
        return items
    }

    static func isReadable(_ path: String) -> Bool { (try? FileManager.default.contentsOfDirectory(atPath: path)) != nil }

    static func isRunning(_ bundleIDs: [String]) -> Bool {
        bundleIDs.contains { !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty }
    }

    static func size(_ item: CacheItem, cancel: ModuleCancellation) -> Int64 {
        item.paths.reduce(0) { $0 + DiskService.size(of: $1, excluding: item.excluding, cancel: cancel).bytes }
    }

    /// A directory that is not itself a symlink: a cache folder redirected elsewhere (another disk, a project) is never offered.
    static func isRealFolder(_ path: String) -> Bool {
        guard let type = (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType else { return false }
        return type == .typeDirectory
    }

    /// Deletes the contents of a cache's folders (never the folders themselves). Entries are removed as they are: a
    /// symlink inside is unlinked, never followed. Returns a problem to report, or nil.
    static func empty(_ item: CacheItem) -> String? {
        // Re-checked at deletion time, and only for the fixed list of known cache folders.
        guard let fresh = caches().first(where: { $0.id == item.id }) else { return calendarText("not found", "no encontrada") }
        if isRunning(fresh.bundleIDs) { return calendarText("close it first", "ciérralo antes") }
        var failed = 0
        for path in fresh.paths where isRealFolder(path) { failed += emptyContents(path, keeping: fresh.excluding) }
        return failed > 0 ? "\(failed) " + calendarText("item(s) could not be removed", "elemento(s) no se pudieron quitar") : nil
    }

    /// Removes every entry of `dir` except the kept folders; a folder that contains a kept one is emptied the same way.
    private static func emptyContents(_ dir: String, keeping: [String]) -> Int {
        let fm = FileManager.default
        var failed = 0
        for child in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] {
            let path = dir + "/" + child
            if keeping.contains(path) { continue }
            if keeping.contains(where: { $0.hasPrefix(path + "/") }) {
                if isRealFolder(path) { failed += emptyContents(path, keeping: keeping) }
                continue
            }
            do { try fm.removeItem(atPath: path) } catch { failed += 1 }
        }
        return failed
    }
}

// MARK: - View model

struct CleanupScanScope: OptionSet {
    let rawValue: Int
    static let worktrees = Self(rawValue: 1 << 0)
    static let caches = Self(rawValue: 1 << 1)
    static let trash = Self(rawValue: 1 << 2)

    static func onOpen(hasScannedWorktrees: Bool, force: Bool) -> Self {
        hasScannedWorktrees && !force ? [.caches, .trash] : [.worktrees, .caches, .trash]
    }

    // Worktree removal rescans only the repositories it touched, including worktrees git could only partially remove.
    static func afterRemoval(caches: Bool, trash: Bool) -> Self {
        var scope: Self = []
        if caches { scope.insert(.caches) }
        if trash { scope.insert(.trash) }
        return scope
    }
}

final class CleanupModel: ObservableObject {
    static let shared = CleanupModel()
    @Published var worktrees: [WorktreeRow] = []
    @Published var repoProblems: [WorktreeRepoProblem] = []
    @Published var orphans: [WorktreeOrphanEntry] = []
    /// lsof could not be read on the last scan: every worktree counts as in use.
    @Published var busyUnknown = false
    /// Backup folders written by the last removal, shown with "Show in Finder".
    @Published var lastBackups: [URL] = []
    @Published var caches: [CacheItem] = []
    @Published private(set) var scanningWorktrees = false { didSet { if !scanningWorktrees { runPendingRescan() } } }
    @Published private var scanningCaches = false
    @Published var working = false { didSet { if !working { runPendingRescan() } } }
    @Published var selected = Set<String>()
    @Published var message = ""
    /// nil until checked: counting the Trash goes through Finder, which makes macOS ask for permission once.
    @Published var trashCount: Int?
    @Published var trashDenied = false
    @Published var trashChecking = false { didSet { if !trashChecking { runPendingRescan() } } }
    /// Bundle IDs of running apps that block a cache (a browser must be closed before its cache is emptied).
    @Published var running = Set<String>()
    private var hasScannedWorktrees = false
    private var worktreeScanID = 0
    private var cacheScan: ModuleCancellation?
    static let trashID = "__trash"

    var scanning: Bool { scanningWorktrees || scanningCaches }
    var canRescan: Bool { !working && !scanningWorktrees && !trashChecking }
    /// A rescan asked for while one could not start (a scan or a removal running): it starts once they end.
    private var pendingRescan = PendingRescan()

    /// Scans again now, or as soon as the scan or removal in progress ends (the lane config setting changed).
    func rescanWhenIdle() {
        if pendingRescan.request(canRun: canRescan) { scan(force: true) }
    }

    private func runPendingRescan() {
        guard pendingRescan.pending else { return }
        // Deferred: the flag that just changed may be set again by the code that changed it.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.pendingRescan.becameIdle(canRun: self.canRescan) else { return }
            self.scan(force: true)
        }
    }

    init() {
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.refreshRunning() }
        }
    }

    func refreshRunning() {
        let wanted = Set(caches.flatMap(\.bundleIDs))
        running = wanted.filter { Cleanup.isRunning([$0]) }
        selected.subtract(caches.filter { blocked($0) }.map(\.id))
    }

    func blocked(_ c: CacheItem) -> Bool { c.bundleIDs.contains { running.contains($0) } }

    /// Counts the Trash on its own when Cala may already control Finder; otherwise waits for the button, so the
    /// macOS permission prompt never appears just from opening the window.
    private func autoCheckTrash() {
        guard !trashChecking else { return }
        trashCount = nil; trashDenied = false
        trashChecking = true
        TrashService.permission { status in
            switch status {
            case .granted: self.countTrash()
            case .denied: self.trashDenied = true; self.trashChecking = false
            case .notAsked: self.trashChecking = false
            }
        }
    }

    func checkTrash() {
        guard !trashChecking, !working else { return }
        trashChecking = true
        countTrash()
    }

    private func countTrash() {
        TrashService.count { n, denied in
            self.trashCount = n; self.trashDenied = denied; self.trashChecking = false
        }
    }
    var trashSelected: Bool { !trashChecking && selected.contains(Self.trashID) && (trashCount ?? 0) > 0 }

    func scan(force: Bool = false) {
        guard !working, !force || canRescan else { return }
        message = ""; selected = []
        var scope = CleanupScanScope.onOpen(hasScannedWorktrees: hasScannedWorktrees, force: force)
        if scanningCaches && !force { scope.remove(.caches) }
        scan(scope)
    }

    private func scan(_ scope: CleanupScanScope) {
        if scope.contains(.worktrees) { scanWorktrees() }
        if scope.contains(.caches) { scanCaches() }
        if scope.contains(.trash) { autoCheckTrash() }
    }

    private func scanWorktrees() {
        guard !scanningWorktrees else { return }
        scanningWorktrees = true
        worktrees = []; repoProblems = []; orphans = []
        let extra = ConfigStore.shared.config.diskFolders
        let lanes = ConfigStore.shared.config.worktreeLaneConfigPaths
        worktreeScanID += 1
        let id = worktreeScanID
        DispatchQueue.global(qos: .utility).async {
            self.scanRepos(Cleanup.repositories(extra: extra), lanes: lanes, id: id) {
                self.hasScannedWorktrees = true
                self.scanningWorktrees = false
            }
        }
    }

    /// Rescans only these repositories (after a removal or a prune) and replaces their rows.
    private func rescan(repos: Set<String>, then done: @escaping () -> Void) {
        guard !repos.isEmpty else { done(); return }
        // A full scan in flight would miss the change: start it again instead (its stale results are dropped by id).
        if scanningWorktrees { scanningWorktrees = false; scanWorktrees(); done(); return }
        scanningWorktrees = true
        let id = worktreeScanID
        let lanes = ConfigStore.shared.config.worktreeLaneConfigPaths
        DispatchQueue.global(qos: .utility).async {
            self.scanRepos(repos.sorted(), lanes: lanes, id: id, replacing: repos) {
                self.scanningWorktrees = false
                done()
            }
        }
    }

    /// Off-main: one core scan per repository, at most 4 at a time, rows published as each repository finishes.
    /// Then sizes, one group after another with one shared set of files, so what groups share is counted once.
    /// `lanes`: the user's extra per-lane config paths; each node keeps them, so backup and removal judge the same way.
    private func scanRepos(_ repos: [String], lanes: [String], id: Int, replacing: Set<String> = [], done: @escaping () -> Void) {
        let busy = Cleanup.busyDirectories()
        DispatchQueue.main.async {
            guard self.worktreeScanID == id else { return }
            self.busyUnknown = busy == nil
            self.apply { $0.removeRepos(replacing) }
        }
        let group = DispatchGroup(), limit = DispatchSemaphore(value: 4), lock = NSLock()
        var found: [WorktreeRow] = []
        for repo in repos {
            limit.wait(); group.enter()
            DispatchQueue.global(qos: .utility).async {
                defer { limit.signal(); group.leave() }
                var part = WorktreeInventory()
                part.add(WorktreeCleanupCore.scan(repoRoot: repo, busyDirs: busy, laneConfigPaths: lanes), busyKnown: busy != nil)
                for i in part.rows.indices { part.rows[i].lastCommit = Cleanup.lastCommit(part.rows[i].node.path) }
                lock.lock(); found += part.rows; lock.unlock()
                DispatchQueue.main.async {
                    guard self.worktreeScanID == id else { return }
                    self.apply { inv in
                        inv.rows += part.rows; inv.problems += part.problems; inv.orphans += part.orphans
                    }
                }
            }
        }
        group.wait()
        var seen = Set<FileID>()
        for row in found.sorted(by: { $0.id < $1.id }) {
            let bytes = WorktreeCleanupCore.reclaimableBytes(paths: [row.node.path], seen: &seen).bytes
            DispatchQueue.main.async {
                guard self.worktreeScanID == id, let i = self.worktrees.firstIndex(where: { $0.id == row.id }) else { return }
                self.worktrees[i].bytes = bytes
            }
        }
        DispatchQueue.main.async {
            guard self.worktreeScanID == id else { return }
            // A selection that is no longer allowed (the worktree changed or went away) is dropped.
            let allowed = Set(self.worktrees.filter(WorktreeRemovalPlan.canSelect).map(\.id))
            let others = Set(self.caches.map(\.id) + [Self.trashID])
            self.selected = self.selected.filter { allowed.contains($0) || others.contains($0) }
            done()
        }
    }

    private func apply(_ change: (inout WorktreeInventory) -> Void) {
        var inv = WorktreeInventory(rows: worktrees, problems: repoProblems, orphans: orphans)
        change(&inv)
        worktrees = inv.rows; repoProblems = inv.problems; orphans = inv.orphans
    }

    private func scanCaches() {
        cacheScan?.cancel()
        let scan = ModuleCancellation()
        cacheScan = scan
        scanningCaches = true
        let items = Cleanup.caches()
        caches = items
        refreshRunning()
        DispatchQueue.global(qos: .utility).async {
            for item in items {
                guard !scan.isCancelled else { return }
                let bytes = Cleanup.size(item, cancel: scan)
                DispatchQueue.main.async {
                    guard self.cacheScan === scan, let i = self.caches.firstIndex(where: { $0.id == item.id }) else { return }
                    self.caches[i].bytes = bytes
                }
            }
            DispatchQueue.main.async {
                guard self.cacheScan === scan else { return }
                self.cacheScan = nil
                self.scanningCaches = false
            }
        }
    }

    var worktreePlan: WorktreeRemovalPlan { WorktreeRemovalPlan.make(worktrees, selected: selected) }
    var selectedCaches: [CacheItem] { caches.filter { selected.contains($0.id) && !blocked($0) } }
    var selectedBytes: Int64 {
        worktreePlan.bytes + selectedCaches.reduce(0) { $0 + ($1.bytes ?? 0) }
    }

    /// Every selected worktree and cache has its size (a missing size is not shown as 0 KB).
    var selectionMeasured: Bool { worktreePlan.measured && selectedCaches.allSatisfy { $0.bytes != nil } }

    /// Ticks or unticks a worktree group (the whole group: removing it removes its inner worktrees). A blocked one
    /// (locked, in use, another repository inside, an error) is never ticked.
    func setWorktree(_ id: String, selected on: Bool) {
        guard !on || worktrees.contains(where: { $0.id == id && WorktreeRemovalPlan.canSelect($0) }) else { return }
        if on { selected.insert(id) } else { selected.remove(id) }
    }

    func selectSafe() { selected.formUnion(worktrees.filter { $0.verdict.removable }.map(\.id)) }

    /// Asks first, then cleans one orphan entry.
    func confirmPrune(_ o: WorktreeOrphanEntry) {
        guard !working, !o.entry.onUnmountedVolume else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = calendarText("Clean the orphan entry \((o.entry.path as NSString).lastPathComponent)?",
                                         "¿Limpiar la entrada huérfana \((o.entry.path as NSString).lastPathComponent)?")
        var lines = [(o.entry.path as NSString).abbreviatingWithTildeInPath,
                     calendarText("Only git's note about this worktree is removed; its folder is already gone.",
                                  "Solo se quita la nota que guarda git de este worktree; su carpeta ya no existe.")]
        if o.entry.orphanCommits > 0 { lines.append(WorktreeText.orphanNote(o.entry.orphanCommits) + ".") }
        alert.informativeText = lines.joined(separator: "\n")
        // Cancel is the default button (Return); cleaning takes a deliberate click.
        let cancel = alert.addButton(withTitle: calendarText("Cancel", "Cancelar"))
        cancel.keyEquivalent = "\r"
        let clean = alert.addButton(withTitle: calendarText("Clean", "Limpiar"))
        clean.keyEquivalent = ""
        clean.hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        prune([o])
    }

    /// Cleans only the given orphan entries, each checked again by the core; then rescans their repositories.
    func prune(_ entries: [WorktreeOrphanEntry]) {
        let entries = entries.filter { !$0.entry.onUnmountedVolume }
        guard !entries.isEmpty, !working else { return }
        working = true; message = ""
        DispatchQueue.global(qos: .utility).async {
            var problems: [String] = []
            for (repo, items) in Dictionary(grouping: entries, by: \.repoRoot) {
                let result = WorktreeCleanupCore.prune(items.map(\.entry), repoRoot: repo)
                for (path, problem) in result { if let problem { problems.append((path as NSString).lastPathComponent + ": " + WorktreeText.core(problem)) } }
            }
            DispatchQueue.main.async {
                self.working = false
                self.message = problems.isEmpty ? calendarText("Orphan entries cleaned.", "Entradas huérfanas limpiadas.") : problems.prefix(5).joined(separator: "\n")
                self.rescan(repos: Set(entries.map(\.repoRoot))) {}
            }
        }
    }

    /// Asks for confirmation (nothing is deleted before), then removes the selection in the background.
    func removeSelected() {
        let plan = worktreePlan, cs = selectedCaches, trash = trashSelected
        guard !plan.rows.isEmpty || !cs.isEmpty || trash, !working else { return }
        let backupEnabled = ConfigStore.shared.config.worktreeBackupBeforeDelete
        let alert = NSAlert()
        alert.alertStyle = .warning
        // The title says what will happen: the Trash only when only the Trash is selected, and a size only when every
        // selected item has been measured (a size still being measured used to read as 0 KB).
        let measured = plan.measured && cs.allSatisfy { $0.bytes != nil }
        let about = plan.rows.isEmpty ? "" : "≈ "
        if plan.rows.isEmpty && cs.isEmpty {
            alert.messageText = tx("Empty the Trash?", "¿Vaciar la Papelera?")
        } else if measured && selectedBytes > 0 {
            alert.messageText = tx("Free up \(about)\(diskBytes(selectedBytes))\(trash ? " and empty the Trash" : "")?", "¿Liberar \(about)\(diskBytes(selectedBytes))\(trash ? " y vaciar la Papelera" : "")?")
        } else {
            alert.messageText = tx("Delete the selected items\(trash ? " and empty the Trash" : "")?", "¿Eliminar lo seleccionado\(trash ? " y vaciar la Papelera" : "")?")
        }
        func size(_ bytes: Int64?) -> String { bytes.map(diskBytes) ?? tx("size still being measured", "tamaño aún sin medir") }
        var lines: [String] = []
        let others = cs.map { $0.name + " (" + size($0.bytes) + ")" }
            + (trash ? [calendarText("Trash (\(trashCount ?? 0) items)", "Papelera (\(trashCount ?? 0) elementos)")] : [])
        lines.append(calendarText("This will delete:", "Se va a eliminar:"))
        // Every worktree with unique changes is listed with what it would lose; only the rest is shortened.
        lines += plan.confirmationLines(others: others)
        lines.append("")
        lines += plan.notes(backupEnabled: backupEnabled, backupRoot: WorktreeRemoval.backupRoot)
        if trash { lines.append(calendarText("Everything in the Trash is deleted for good.", "Todo lo que hay en la Papelera se borra para siempre.")) }
        if !cs.isEmpty { lines.append(calendarText("Caches are rebuilt automatically when needed.", "Las cachés se reconstruyen solas cuando hacen falta.")) }
        lines.append(calendarText("Nothing else is touched. This cannot be undone.", "No se toca nada más. Esto no se puede deshacer."))
        alert.informativeText = lines.joined(separator: "\n")
        let decision: WorktreeUniqueDecision
        if plan.unique.isEmpty {
            alert.addButton(withTitle: calendarText("Cancel", "Cancelar"))
            let destructive = alert.addButton(withTitle: calendarText("Delete", "Eliminar"))
            destructive.hasDestructiveAction = true
            guard alert.runModal() == .alertSecondButtonReturn else { return }
            decision = .backupAndRemove
        } else {
            // Unique changes need an explicit choice; backing up is the default.
            alert.addButton(withTitle: calendarText("Back Up and Delete", "Respaldar y borrar"))
            let bare = alert.addButton(withTitle: calendarText("Delete Without Backup", "Borrar sin respaldo"))
            bare.hasDestructiveAction = true
            alert.addButton(withTitle: calendarText("Cancel", "Cancelar")).keyEquivalent = "\u{1b}"
            switch alert.runModal() {
            case .alertFirstButtonReturn: decision = .backupAndRemove
            case .alertSecondButtonReturn: decision = .removeWithoutBackup
            default: return
            }
        }
        working = true; message = ""; lastBackups = []
        if !cs.isEmpty {
            cacheScan?.cancel()
            cacheScan = nil
            scanningCaches = false
        }
        let before = DiskInfo.read()?.available ?? 0
        DispatchQueue.global(qos: .utility).async {
            var problems: [String] = []
            var outcome = WorktreeRemoval.Outcome()
            if !plan.rows.isEmpty {
                outcome = WorktreeRemoval.run(plan, decision: decision, backupEnabled: backupEnabled, busyDirs: Cleanup.busyDirectories())
                problems += outcome.problems
            }
            for c in cs { if let p = Cleanup.empty(c) { problems.append(c.name + ": " + p) } }
            if trash {
                let sem = DispatchSemaphore(value: 0)
                var ok = false
                TrashService.empty { ok = $0; sem.signal() }
                sem.wait()
                if !ok { problems.append(calendarText("Trash could not be emptied", "No se pudo vaciar la Papelera")) }
            }
            DispatchQueue.main.async {
                self.working = false
                self.selected = []
                self.lastBackups = outcome.backups
                let removed = Set(outcome.removed)
                if !removed.isEmpty { self.worktrees.removeAll { removed.contains($0.id) } }
                let freed = max(0, (DiskInfo.read()?.available ?? 0) - before)
                self.message = calendarText("Freed about \(diskBytes(freed)).", "Liberados unos \(diskBytes(freed)).")
                    + (problems.isEmpty ? "" : "\n" + problems.prefix(5).joined(separator: "\n"))
                log("cleanup: removed \(removed.count) worktrees, \(outcome.backups.count) backups, tried \(cs.count) caches, \(problems.count) problems")
                self.rescan(repos: Set(plan.rows.map(\.repoRoot))) {}
                self.scan(.afterRemoval(caches: !cs.isEmpty, trash: trash))
                let disk = DiskService.shared
                disk.invalidateMeasurements()
                disk.refresh(extra: ConfigStore.shared.config.diskFolders)
            }
        }
    }
}

// MARK: - Window and view

final class CleanupWindowController {
    static let shared = CleanupWindowController()
    private var window: NSWindow?

    func show() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 660),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable],
                             backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.title = calendarText("Cala · Free up space", "Cala · Limpiar espacio")
            w.contentView = NSHostingView(rootView: CleanupView(model: CleanupModel.shared))
            w.contentMinSize = NSSize(width: 600, height: 480)
            w.center()
            window = w
        }
        CleanupModel.shared.scan()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

struct CleanupView: View {
    @ObservedObject var model: CleanupModel
    @ObservedObject var store: ConfigStore = .shared
    @State private var expanded = Set<String>()

    private func ago(_ d: Date) -> String {
        let days = Int(Date().timeIntervalSince(d) / 86400)
        if days < 1 { return calendarText("today", "hoy") }
        return calendarText("\(days) d ago", "hace \(days) d")
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(calendarText("Free up space", "Limpiar espacio")).font(.system(size: 20, weight: .semibold))
                        Card {
                            VStack(alignment: .leading, spacing: 8) {
                                explain("eye", calendarText("Opening this window deletes nothing.", "Abrir esta ventana no borra nada."),
                                        calendarText("It only lists what takes space and whether it is safe to remove.", "Solo lista lo que ocupa espacio y si es seguro quitarlo."))
                                explain("checkmark.square", calendarText("You choose what goes.", "Tú eliges qué se va."),
                                        calendarText("Nothing is selected by default. Before anything is deleted you see the full list and the total, and you can cancel.", "No hay nada marcado por defecto. Antes de borrar ves la lista completa y el total, y puedes cancelar."))
                                explain("lock.shield", calendarText("Your work is protected.", "Tu trabajo está protegido."),
                                        calendarText("Each worktree says what it holds. Unique changes are backed up before deleting, or you confirm they are lost. Locked ones, ones in use and ones with another repository inside cannot be selected. Branches are never deleted.", "Cada worktree dice qué contiene. Los cambios únicos se respaldan antes de borrar, o confirmas que se pierden. Los bloqueados, en uso o con otro repositorio dentro no se pueden marcar. Las ramas nunca se borran."))
                                explain("arrow.triangle.2.circlepath", calendarText("Caches come back by themselves.", "Las cachés vuelven solas."),
                                        calendarText("They are just downloads and build leftovers; the apps recreate them when needed.", "Son solo descargas y restos de compilación; las apps las recrean cuando hacen falta."))
                            }
                            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    SectionTitle(text: calendarText("Agent worktrees", "Worktrees de agentes"))
                    Card {
                        if model.worktrees.isEmpty && model.repoProblems.isEmpty {
                            Text(model.scanningWorktrees ? calendarText("Looking for worktrees…", "Buscando worktrees…") : calendarText("No worktrees found.", "No se encontraron worktrees."))
                                .font(.system(size: 12)).foregroundStyle(.secondary).padding(16).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        ForEach(Array(model.repoProblems.enumerated()), id: \.element.id) { i, p in
                            if i > 0 { RowDivider() }
                            problemRow(p)
                        }
                        ForEach(Array(sortedWorktrees.enumerated()), id: \.element.id) { i, r in
                            if i > 0 || !model.repoProblems.isEmpty { RowDivider() }
                            worktreeRow(r)
                        }
                    }
                    worktreeFooter
                    if !model.orphans.isEmpty {
                        SectionTitle(text: calendarText("Orphan entries", "Entradas huérfanas"))
                        Card {
                            ForEach(Array(model.orphans.enumerated()), id: \.element.id) { i, o in
                                if i > 0 { RowDivider() }
                                orphanRow(o)
                            }
                        }
                        Text(calendarText("Git still lists these worktrees but their folder is gone. Cleaning removes only git's note about them; nothing else is touched.",
                                          "Git aún lista estos worktrees pero su carpeta ya no existe. Limpiar quita solo la nota que guarda git; no se toca nada más."))
                            .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    SectionTitle(text: calendarText("Trash", "Papelera"))
                    Card { trashRow }
                    SectionTitle(text: calendarText("Caches that regenerate", "Cachés que se regeneran"))
                    Card {
                        ForEach(Array(model.caches.enumerated()), id: \.element.id) { i, c in
                            if i > 0 { RowDivider() }
                            cacheRow(c)
                        }
                    }
                }
                .padding(24)
            }
            Divider()
            HStack(spacing: 12) {
                if model.scanning || model.working { ProgressView().controlSize(.small) }
                Text(model.message.isEmpty ? (model.working ? calendarText("Working…", "Trabajando…") : "") : model.message)
                    .font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(3)
                Spacer()
                Button(tx("Rescan", "Volver a analizar")) { model.scan(force: true) }
                    .buttonStyle(.borderedPointer)
                    .disabled(!model.canRescan)
                let about = model.worktreePlan.rows.isEmpty ? "" : "≈ "
                Button(model.selectionMeasured && model.selectedBytes > 0
                       ? tx("Review and delete selected (\(about)\(diskBytes(model.selectedBytes)))…", "Revisar y eliminar lo seleccionado (\(about)\(diskBytes(model.selectedBytes)))…")
                       : tx("Review and delete selected…", "Revisar y eliminar lo seleccionado…")) { model.removeSelected() }
                    .buttonStyle(.prominentPointer)
                    .disabled(model.working || (model.worktreePlan.rows.isEmpty && model.selectedCaches.isEmpty && !model.trashSelected))
            }
            .padding(14)
        }
        .frame(minWidth: 600, minHeight: 480)
    }

    private func explain(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).frame(width: 18).foregroundStyle(.secondary).padding(.top, 1)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 12.5, weight: .semibold))
                Text(detail).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func check(_ id: String, enabled: Bool) -> some View {
        Toggle("", isOn: Binding(get: { model.selected.contains(id) }, set: { on in
            if on { model.selected.insert(id) } else { model.selected.remove(id) }
        })).labelsHidden().toggleStyle(.checkbox).disabled(!enabled || model.working)
    }

    private var sortedWorktrees: [WorktreeRow] {
        model.worktrees.sorted { a, b in
            (a.bytes ?? -1) != (b.bytes ?? -1) ? (a.bytes ?? -1) > (b.bytes ?? -1) : a.id < b.id
        }
    }

    private var worktreeFooter: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.busyUnknown {
                Text(calendarText("Cala could not check which folders are in use, so every worktree counts as in use. Rescan to try again.",
                                  "Cala no pudo comprobar qué carpetas están en uso, así que todos los worktrees cuentan como en uso. Vuelve a analizar para reintentarlo."))
                    .font(.system(size: 11)).foregroundStyle(StatusColor.color(.attention)).fixedSize(horizontal: false, vertical: true)
            }
            HStack(alignment: .top) {
                Text(calendarText("Removed with git worktree remove, inner worktrees first. Branches are never deleted.",
                                  "Se quitan con git worktree remove, los internos primero. Las ramas nunca se borran."))
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button(calendarText("Select safe ones", "Seleccionar los seguros")) { model.selectSafe() }.disabled(model.working)
            }
            Toggle(isOn: $store.config.worktreeBackupBeforeDelete) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(calendarText("Back up changes before deleting", "Respaldar cambios antes de borrar")).font(.system(size: 12))
                    Text(calendarText("Saved in ~/Library/Application Support/Cala/worktree-backups/. An older backup of the same worktree is deleted only when the new one holds everything it held. Unique changes always ask.",
                                      "Se guardan en ~/Library/Application Support/Cala/worktree-backups/. Un respaldo anterior del mismo worktree solo se borra si el nuevo guarda todo lo que tenía. Los cambios únicos siempre preguntan."))
                        .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(.checkbox).disabled(model.working)
            WorktreeLaneConfigField(store: store, disabled: model.working) { model.rescanWhenIdle() }
            let plan = model.worktreePlan
            if !plan.rows.isEmpty {
                Text(calendarText("Selected worktrees: ", "Worktrees seleccionados: ") + (plan.measured ? WorktreeText.reclaimable(plan.bytes) : calendarText("size still being measured", "tamaño aún sin medir")))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            if !model.lastBackups.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "archivebox").foregroundStyle(.secondary)
                    Text(calendarText("Backup: ", "Respaldo: ") + (model.lastBackups[0].path as NSString).abbreviatingWithTildeInPath
                         + (model.lastBackups.count > 1 ? calendarText(" and \(model.lastBackups.count - 1) more", " y \(model.lastBackups.count - 1) más") : ""))
                        .font(.system(size: 11)).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                    Spacer()
                    Button(calendarText("Show in Finder", "Mostrar en Finder")) { NSWorkspace.shared.activateFileViewerSelecting(model.lastBackups) }
                }
            }
        }
    }

    private func subtitle(_ r: WorktreeRow) -> String {
        var parts: [String] = [r.repoName]
        if let b = r.node.branch { parts.append(b) }
        if let d = r.lastCommit { parts.append(calendarText("last commit ", "último commit ") + ago(d)) }
        let inner = WorktreeCleanupCore.descendants(r.node).count
        if inner > 0 { parts.append(calendarText("includes \(inner) inner worktree\(inner == 1 ? "" : "s")", "incluye \(inner) worktree\(inner == 1 ? "" : "s") interno\(inner == 1 ? "" : "s")")) }
        return parts.joined(separator: " · ")
    }

    private func worktreeRow(_ r: WorktreeRow) -> some View {
        WorktreeGroupRow(row: r, subtitle: subtitle(r),
                         isOn: Binding(get: { model.selected.contains(r.id) }, set: { model.setWorktree(r.id, selected: $0) }),
                         enabled: WorktreeRemovalPlan.canSelect(r) && !model.working,
                         open: Binding(get: { expanded.contains(r.id) }, set: { if $0 { expanded.insert(r.id) } else { expanded.remove(r.id) } }))
    }

    private func problemRow(_ p: WorktreeRepoProblem) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(StatusColor.color(.critical)).frame(width: 16)
            VStack(alignment: .leading, spacing: 3) {
                Text(p.repoName).font(.system(size: 13, weight: .medium)).lineLimit(1)
                Text(calendarText("This repository could not be checked: ", "No se pudo comprobar este repositorio: ") + WorktreeText.core(p.message))
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .help(p.repoRoot)
    }

    private func orphanRow(_ o: WorktreeOrphanEntry) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text((o.entry.path as NSString).abbreviatingWithTildeInPath).font(.system(size: 12.5, weight: .medium)).lineLimit(1).truncationMode(.middle)
                Text(o.repoName + " · " + WorktreeText.prunableReason(o.entry.reason)).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                if o.entry.orphanCommits > 0 {
                    Text(WorktreeText.orphanNote(o.entry.orphanCommits)).font(.system(size: 11))
                        .foregroundStyle(StatusColor.color(.attention)).lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            if o.entry.onUnmountedVolume {
                Text(calendarText("Volume not mounted", "Volumen no montado")).font(.system(size: 11)).foregroundStyle(.secondary)
            } else {
                Button(calendarText("Clean", "Limpiar")) { model.confirmPrune(o) }.disabled(model.working)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .help(o.entry.path)
    }

    private var trashRow: some View {
        HStack(spacing: 12) {
            check(CleanupModel.trashID, enabled: (model.trashCount ?? 0) > 0)
            VStack(alignment: .leading, spacing: 3) {
                Text(calendarText("Empty the Trash", "Vaciar la Papelera")).font(.system(size: 13, weight: .medium))
                Text(trashNote).font(.system(size: 11)).foregroundStyle(model.trashDenied ? StatusColor.color(.attention) : Color.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if model.trashChecking {
                ProgressView().controlSize(.small).scaleEffect(0.7)
            } else if model.trashCount == nil && !model.trashDenied {
                Button(calendarText("Allow and count", "Permitir y contar")) { model.checkTrash() }
            } else if model.trashDenied {
                Button(calendarText("Open Automation settings", "Abrir Automatización")) {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!)
                }
            } else if let n = model.trashCount {
                Text(calendarText("\(n) items", "\(n) elementos")).font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    private var trashNote: String {
        if model.trashDenied { return calendarText("Cala needs permission to control Finder to count and empty the Trash.", "Cala necesita permiso para controlar Finder y poder contar y vaciar la Papelera.") }
        if let n = model.trashCount {
            return n == 0 ? calendarText("The Trash is empty.", "La Papelera está vacía.") : calendarText("Deletes everything in the Trash for good.", "Borra para siempre todo lo que hay en la Papelera.")
        }
        return calendarText("Cala counts the Trash through Finder. macOS asks once whether to allow it; after that it is counted on its own.", "Cala cuenta la Papelera a través de Finder. macOS pregunta una sola vez si lo permites; después se cuenta sola.")
    }

    private func cacheRow(_ c: CacheItem) -> some View {
        let blocked = model.blocked(c)
        let app = c.name.components(separatedBy: " — ").first ?? c.name
        return HStack(spacing: 12) {
            check(c.id, enabled: !blocked)
            VStack(alignment: .leading, spacing: 3) {
                Text(c.name).font(.system(size: 13, weight: .medium))
                Text(blocked ? calendarText("Close \(app) to clean its cache.", "Cierra \(app) para limpiar su caché.") : c.note)
                    .font(.system(size: 11)).foregroundStyle(blocked ? StatusColor.color(.attention) : Color.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Text(c.bytes.map(diskBytes) ?? "…").font(.system(size: 12)).monospacedDigit().foregroundStyle(.secondary).frame(width: 70, alignment: .trailing)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .help(c.paths.joined(separator: "\n"))
    }
}

// MARK: - Worktree detail views

/// One top-level worktree: the group checkbox, its state and reason, its size and, expanded, its detail.
struct WorktreeGroupRow: View {
    let row: WorktreeRow
    let subtitle: String
    @Binding var isOn: Bool
    let enabled: Bool
    @Binding var open: Bool
    var openChildren = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 10) {
                Toggle("", isOn: $isOn).labelsHidden().toggleStyle(.checkbox).disabled(!enabled)
                WorktreeChevron(open: open) { open.toggle() }
                VStack(alignment: .leading, spacing: 3) {
                    Text(row.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                    Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    Text(WorktreeText.reason(row.node, mainBranch: row.mainBranch)).font(.system(size: 11))
                        .foregroundStyle(WorktreeBadge.color(row.verdict)).lineLimit(2)
                }
                .layoutPriority(1)
                Spacer(minLength: 8)
                WorktreeBadge(verdict: row.verdict, mainBranch: row.mainBranch)
                Text(row.bytes.map { "≈ " + diskBytes($0) } ?? "…").font(.system(size: 12)).monospacedDigit().foregroundStyle(.secondary)
                    .frame(width: 76, alignment: .trailing)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            if open {
                WorktreeNodeDetail(node: row.node, mainBranch: row.mainBranch, openChildren: openChildren)
                    .padding(.leading, 62).padding(.trailing, 16).padding(.bottom, 12)
            }
        }
        .help(row.node.path)
    }
}

struct WorktreeChevron: View {
    let open: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                .rotationEffect(.degrees(open ? 90 : 0)).frame(width: 14, height: 16).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(open ? calendarText("Hide details", "Ocultar detalle") : calendarText("Show details", "Ver detalle"))
    }
}

struct WorktreeBadge: View {
    let verdict: WorktreeVerdict
    let mainBranch: String
    static func color(_ v: WorktreeVerdict) -> Color {
        let tone = WorktreeText.tone(v)
        return tone == .normal ? .secondary : StatusColor.color(tone)
    }
    var body: some View {
        Text(WorktreeText.status(verdict, mainBranch: mainBranch)).font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(Self.color(verdict)).lineLimit(1).frame(maxWidth: 220, alignment: .trailing)
            .help(WorktreeText.status(verdict, mainBranch: mainBranch))
    }
}

/// Branch, orphan commits and every change with its class, then each inner worktree with its own state and detail.
struct WorktreeNodeDetail: View {
    let node: WorktreeNode
    let mainBranch: String
    var openChildren = false
    var body: some View {
        let d = WorktreeDetail.make(node, mainBranch: mainBranch)
        VStack(alignment: .leading, spacing: 4) {
            Text(d.branch).font(.system(size: 11)).foregroundStyle(.secondary)
            if let o = d.orphans { Text(o).font(.system(size: 11, weight: .medium)).foregroundStyle(StatusColor.color(.attention)) }
            if let t = d.uniqueTotal { Text(t).font(.system(size: 11, weight: .medium)).foregroundStyle(StatusColor.color(.attention)) }
            if d.changes.isEmpty {
                Text(calendarText("No changes", "Sin cambios")).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            ForEach(Array(d.changes.enumerated()), id: \.offset) { _, c in
                HStack(spacing: 8) {
                    Text(c.label).font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(c.unique ? StatusColor.color(.attention) : Color.secondary)
                        .frame(width: 150, alignment: .leading).lineLimit(1)
                    Text(c.path).font(.system(size: 11, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    if let lines = c.lines { Text(lines).font(.system(size: 10.5)).monospacedDigit().foregroundStyle(.secondary) }
                }
            }
            if d.hiddenChanges > 0 {
                Text(calendarText("…and \(d.hiddenChanges) more", "…y \(d.hiddenChanges) más")).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            ForEach(node.children, id: \.path) { child in
                WorktreeChildRow(node: child, parentPath: node.path, mainBranch: mainBranch, initiallyOpen: openChildren).padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct WorktreeChildRow: View {
    let node: WorktreeNode
    let parentPath: String
    let mainBranch: String
    /// Starts expanded, and so do its own inner worktrees (used to render the whole tree at once).
    let initiallyOpen: Bool
    @State private var open: Bool

    init(node: WorktreeNode, parentPath: String, mainBranch: String, initiallyOpen: Bool = false) {
        self.node = node; self.parentPath = parentPath; self.mainBranch = mainBranch; self.initiallyOpen = initiallyOpen
        _open = State(initialValue: initiallyOpen)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 8) {
                WorktreeChevron(open: open) { open.toggle() }
                VStack(alignment: .leading, spacing: 2) {
                    Text(WorktreeCleanupCore.relative(node.path, to: parentPath) ?? node.name).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                    Text(WorktreeText.reason(node, mainBranch: mainBranch)).font(.system(size: 11)).foregroundStyle(WorktreeBadge.color(node.groupVerdict)).lineLimit(2)
                }
                .layoutPriority(1)
                Spacer(minLength: 8)
                WorktreeBadge(verdict: node.verdict, mainBranch: mainBranch)
            }
            if open { WorktreeNodeDetail(node: node, mainBranch: mainBranch, openChildren: initiallyOpen).padding(.leading, 22) }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.035)))
        .help(node.path)
    }
}

/// Extra per-lane config files for the worktree list, in the style of the storage panel's extra folders field.
/// Saving scans again so the rows reflect the new list.
struct WorktreeLaneConfigField: View {
    @ObservedObject var store: ConfigStore
    let disabled: Bool
    let saved: () -> Void
    @State private var paths = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(calendarText("More per-lane config files", "Más archivos de config por lane")).font(.system(size: 12))
            Text(calendarText("Applies to every repository. Paths inside each worktree, separated by commas. Like .claude/launch.json, an unstaged edit to one of these tracked files does not block deleting; anything else (staged, new, deleted) is judged as usual.",
                              "Se aplica a todos los repositorios. Rutas dentro de cada worktree, separadas por comas. Como con .claude/launch.json, una edición sin preparar de uno de estos archivos con seguimiento no impide borrar; lo demás (preparado, nuevo, borrado) se juzga como siempre."))
                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                TextField(calendarText("More per-lane config files", "Más archivos de config por lane"),
                          text: $paths, prompt: Text(".env.lane, config/ports.json"))
                    .labelsHidden().textFieldStyle(.roundedBorder).onSubmit(apply)
                Button(calendarText("Save", "Guardar"), action: apply)
                    .disabled(paths == store.config.worktreeLaneConfigPaths.joined(separator: ", "))
            }
            ForEach(Array(WorktreeCleanupCore.checkLaneConfigPaths(store.config.worktreeLaneConfigPaths).rejected.enumerated()), id: \.offset) { _, r in
                Text(calendarText("Ignored: ", "Se ignora: ") + r.entry + " — " + Self.reason(r.reason))
                    .font(.system(size: 11)).foregroundStyle(StatusColor.color(.attention)).fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(disabled)
        .onAppear { paths = store.config.worktreeLaneConfigPaths.joined(separator: ", ") }
    }

    static func reason(_ r: WorktreeCleanupCore.LaneConfigRejection) -> String {
        switch r {
        case .absolute: return calendarText("absolute path; use a path inside the worktree", "ruta absoluta; usa una ruta dentro del worktree")
        case .home: return calendarText("“~” is not allowed; use a path inside the worktree", "no se admite «~»; usa una ruta dentro del worktree")
        case .folder: return calendarText("a folder; only files can be listed", "es una carpeta; solo se admiten archivos")
        case .invalidComponent: return calendarText("“.”, “..” or an empty part in the path", "«.», «..» o una parte vacía en la ruta")
        case .builtIn: return calendarText("already included", "ya está incluido")
        case .duplicate: return calendarText("listed twice", "repetido")
        }
    }

    private func apply() {
        let parsed = paths.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        paths = parsed.joined(separator: ", ")
        guard parsed != store.config.worktreeLaneConfigPaths else { return }
        store.config.worktreeLaneConfigPaths = parsed
        saved()
    }
}
