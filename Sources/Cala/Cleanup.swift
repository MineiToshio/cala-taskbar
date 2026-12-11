import SwiftUI
import AppKit

// MARK: - Git helper

enum Git {
    struct Result { var out: String; var err: String; var status: Int32 }

    /// Runs /usr/bin/git without ever prompting or taking optional locks. Off-main only.
    static func run(_ args: [String], timeout: TimeInterval = 180, environment: [String: String]? = nil) -> Result {
        guard WorktreeGit.available else { return Result(out: "", err: "git not available", status: -1) }
        var env = environment ?? ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"; env["GIT_OPTIONAL_LOCKS"] = "0"; env["LC_ALL"] = "C"
        let result = WorktreeGit.runProcess("/usr/bin/git", args, cwd: nil, env: env, timeout: timeout)
        return Result(out: String(decoding: result.out, as: UTF8.self), err: result.err, status: result.status)
    }
}

// MARK: - Models

/// A top-level linked worktree (an agent's working copy), with its inner worktrees, as the window shows it. Its
/// verdict is the group's: the worst of the worktree and everything inside it, because deleting it deletes them all.
struct WorktreeRow: Identifiable, Equatable {
    var id: String { node.path }
    let repoRoot: String
    let mainBranch: String
    var node: WorktreeNode
    /// Estimated bytes freed by deleting the copy (inner worktrees live inside it, so they are included).
    var deleteBytes: Int64?
    /// Estimated bytes freed by emptying its dependency and cache folders.
    var emptyBytes: Int64?
    var repoName: String { (repoRoot as NSString).lastPathComponent }
    var name: String { node.name }
    var verdict: WorktreeVerdict { node.groupVerdict }
    var nodes: [WorktreeNode] { [node] + WorktreeCleanupCore.descendants(node) }
    /// Dependency and cache folders of the whole group.
    var regenerable: [WorktreeRegenerableDir] { nodes.flatMap(\.regenerable) }
    var lastActivity: Date? { nodes.compactMap(\.lastActivity).max() }
    var lastCommit: Date? { node.lastCommit }

    /// Someone worked here in the last 24 hours: the "mark" buttons leave it alone (it can still be chosen by hand).
    func isActive(now: Date = Date()) -> Bool {
        lastActivity.map { now.timeIntervalSince($0) < WorktreeSizing.activeWindow } ?? false
    }
    /// The copy itself can go: deleted when nothing would be lost, moved to the Trash when it has unsaved work.
    var canDelete: Bool { verdict.removable || verdict.hasUniqueWork }
    var goesToTrash: Bool { verdict.hasUniqueWork }
    /// Emptying is offered only when it frees at least `WorktreeSizing.emptyThreshold`.
    var canEmpty: Bool {
        verdict.allowsEmptying && !regenerable.isEmpty && (emptyBytes ?? 0) >= WorktreeSizing.emptyThreshold
    }

    func allows(_ action: WorktreeAction) -> Bool {
        switch action {
        case .none: return true
        case .empty: return canEmpty
        case .delete: return canDelete
        }
    }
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
    /// Cala moved its folder to the Trash and it is still there: nothing is offered (the work can be put back).
    var inTrash = false
    /// Cala moved it to the Trash and the Trash was emptied since: cleaning unlocks the entry and frees its branch.
    var leftTrash: Bool { entry.trashLocked && !inTrash }
    var repoName: String { (repoRoot as NSString).lastPathComponent }
}

/// Everything the worktree section shows, built from one scan per repository.
struct WorktreeInventory: Equatable {
    var rows: [WorktreeRow] = []
    var problems: [WorktreeRepoProblem] = []
    var orphans: [WorktreeOrphanEntry] = []

    /// `busyKnown` false means lsof could not be read: nothing can be proven idle, so every worktree that would
    /// otherwise be offered counts as in use. `trashed`: copies Cala moved to the Trash.
    mutating func add(_ scan: WorktreeRepoScan, busyKnown: Bool, trashed: [WorktreeTrashRecord] = []) {
        if let error = scan.error {
            problems.append(WorktreeRepoProblem(repoRoot: scan.repoRoot, message: error))
            return
        }
        rows += scan.roots.map { WorktreeRow(repoRoot: scan.repoRoot, mainBranch: scan.mainBranch, node: busyKnown ? $0 : Self.assumeBusy($0)) }
        // An entry Cala locked for the Trash without a record of where it went counts as still in the Trash.
        orphans += scan.prunable.map {
            WorktreeOrphanEntry(repoRoot: scan.repoRoot, entry: $0, inTrash: WorktreeTrashLog.inTrash($0.path, records: trashed) ?? $0.trashLocked)
        }
        if !scan.stagingLeft.isEmpty {
            problems.append(WorktreeRepoProblem(repoRoot: scan.repoRoot, message: calendarText(
                "Some emptied folders could not be deleted yet; Cala tries again on the next scan: ",
                "Algunas carpetas vaciadas aún no se pudieron borrar; Cala lo intentará en el próximo análisis: ")
                + scan.stagingLeft.joined(separator: "; ")))
        }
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

    /// Records worth keeping after a scan: the entry is still listed, its repository could not be scanned, or the
    /// record was written after the scan started (a removal that ran meanwhile).
    static func liveTrashRecords(_ records: [WorktreeTrashRecord], scannedRepos: Set<String>, orphans: [WorktreeOrphanEntry],
                                 scanStarted: Date = .distantFuture) -> [WorktreeTrashRecord] {
        let listed = Set(orphans.map(\.entry.path))
        return records.filter {
            !scannedRepos.contains($0.repo) || listed.contains($0.path) || $0.date >= scanStarted || WorktreeTrashLog.inTrash($0)
        }
    }
}

/// What the user chose for one copy.
enum WorktreeAction: Equatable { case none, empty, delete }

/// Sizes: always estimates. `estimate` is the function that measures; tests replace it.
enum WorktreeSizing {
    /// Bytes freed if all these folders were deleted together (clones and hard links shared with other folders are
    /// not counted).
    static var estimate: ([String]) -> Int64 = { DiskEstimate.reclaimable(roots: $0) }
    /// Emptying is not offered when it would free less than this (base 10: 50 MB).
    static let emptyThreshold: Int64 = 50_000_000
    static let activeWindow: TimeInterval = 24 * 3600

    /// The folders, without those inside another one of the list.
    static func union(_ paths: [String]) -> [String] {
        let unique = Array(Set(paths)).sorted()
        return unique.filter { p in !unique.contains { $0 != p && p.hasPrefix($0 + "/") } }
    }
}

/// What deleting would lose: unique files and lines, and commits that are on no branch.
struct WorktreeLoss: Equatable {
    var files = 0, added = 0, removed = 0, orphanCommits = 0
}

/// The expandable detail of one worktree: its branch, every change with its class, orphan commits, the folders
/// that can be emptied.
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
    var regenerable: String?
    var changes: [Change]
    var hiddenChanges: Int

    static func make(_ node: WorktreeNode, mainBranch: String, limit: Int = 40) -> WorktreeDetail {
        let order: [WorktreeChangeKind] = [.unique, .identicalToCommitted, .generated]
        let sorted = node.changes.sorted { a, b in
            let ia = order.firstIndex(of: a.kind) ?? 0, ib = order.firstIndex(of: b.kind) ?? 0
            return ia != ib ? ia < ib : a.path < b.path
        }
        let changes = sorted.prefix(limit).map { c in
            Change(path: c.path, label: WorktreeText.kind(c), lines: WorktreeText.lines(c), unique: c.kind == .unique)
        }
        let unique = node.changes.filter { $0.kind != .generated }
        let total = unique.isEmpty ? nil : calendarText(
            "Unsaved: \(unique.count) file\(unique.count == 1 ? "" : "s") · +\(unique.reduce(0) { $0 + $1.added }) −\(unique.reduce(0) { $0 + $1.removed }) lines",
            "Sin guardar: \(unique.count) archivo\(unique.count == 1 ? "" : "s") · +\(unique.reduce(0) { $0 + $1.added }) −\(unique.reduce(0) { $0 + $1.removed }) líneas")
        let orphans = node.orphanCommits > 0 ? calendarText("\(node.orphanCommits) commit\(node.orphanCommits == 1 ? "" : "s") on no branch",
                                                             "\(node.orphanCommits) commit\(node.orphanCommits == 1 ? "" : "s") fuera de cualquier rama") : nil
        let regen = node.regenerable.isEmpty ? nil
            : calendarText("Dependencies and caches: ", "Dependencias y cachés: ")
              + node.regenerable.map { WorktreeCleanupCore.relative($0.path, to: node.path) ?? $0.kind }.joined(separator: ", ")
        return WorktreeDetail(branch: WorktreeText.branch(node, mainBranch: mainBranch), orphans: orphans, uniqueTotal: total,
                              regenerable: regen, changes: Array(changes), hiddenChanges: max(0, sorted.count - limit))
    }
}

/// Every user-facing text of the worktree section, in English and Spanish.
enum WorktreeText {
    /// The node of the group that gives the group its verdict (the copy itself, or an inner one).
    static func worst(_ node: WorktreeNode) -> WorktreeNode {
        if node.verdict == node.groupVerdict { return node }
        return WorktreeCleanupCore.descendants(node).first { $0.verdict == node.groupVerdict } ?? node
    }

    /// The state line of a copy (or of an inner one).
    static func state(_ node: WorktreeNode, mainBranch: String, group: Bool = true) -> String {
        let v = group ? node.groupVerdict : node.verdict
        let cause = group ? worst(node) : node
        switch v {
        case .cleanMerged: return calendarText("Can be deleted · its work is already in \(mainBranch)", "Se puede borrar · su trabajo ya está en \(mainBranch)")
        case .clean: return calendarText("Can be deleted · no changes (the branch is kept)", "Se puede borrar · no tiene cambios (la rama se conserva)")
        case .disposable: return calendarText("Can be deleted · only files that regenerate", "Se puede borrar · solo tiene archivos que se regeneran")
        case .unique: return calendarText("Has unsaved work: ", "Tiene trabajo sin guardar: ") + lossText(group ? loss(node) : loss(own(node)))
        case .busy: return calendarText("In use now · left alone", "En uso ahora · no se toca")
        case .locked:
            return calendarText("Protected · left alone", "Protegida · no se toca") + (cause.lockReason.map { " (" + $0 + ")" } ?? "")
        case .foreignNested: return calendarText("Has another project inside · left alone", "Tiene otro proyecto dentro · no se toca")
        case .error(let m): return calendarText("Could not be checked · left alone", "No se pudo revisar · no se toca") + ": " + core(m)
        }
    }

    static func tone(_ v: WorktreeVerdict) -> StatusTone {
        if case .error = v { return .critical }
        if v.removable { return .ok }
        if v.hasUniqueWork { return .attention }
        return .normal
    }

    /// "Active 20 min ago" for a copy someone worked in during the last 24 hours, nil otherwise.
    static func activeTag(_ row: WorktreeRow, now: Date = Date()) -> String? {
        guard row.isActive(now: now), let d = row.lastActivity else { return nil }
        let minutes = max(0, Int(now.timeIntervalSince(d) / 60))
        if minutes < 60 { return calendarText("Active \(minutes) min ago", "Activa hace \(minutes) min") }
        let hours = minutes / 60
        return calendarText("Active \(hours) h ago", "Activa hace \(hours) h")
    }

    /// The choices of the "What to do" menu, with the size each one frees.
    static func options(_ row: WorktreeRow) -> [(action: WorktreeAction, label: String)] {
        var out: [(WorktreeAction, String)] = [(.none, calendarText("Nothing", "Nada"))]
        if row.canEmpty {
            out.append((.empty, calendarText("Empty dependencies and caches", "Vaciar dependencias y cachés") + size(row.emptyBytes)))
        }
        if row.canDelete {
            if row.goesToTrash {
                out.append((.delete, calendarText("Move copy to the Trash", "Mover copia a la Papelera")))
            } else {
                out.append((.delete, calendarText("Delete copy", "Borrar copia") + size(row.deleteBytes)))
            }
        }
        return out
    }

    private static func size(_ bytes: Int64?) -> String { " (≈ " + (bytes.map(diskBytes) ?? "…") + ")" }

    /// The core's own short English messages, in the app's language. Messages of git or the file system are
    /// never reworded: they get a translated label in front and stay as they came.
    static func core(_ message: String) -> String {
        let tools: [(tag: String, en: String, es: String)] = [
            (WorktreeCleanupCore.tagGit, "Git error: ", "Error de git: "),
            (WorktreeCleanupCore.tagFile, "File error: ", "Error de archivo: "),
        ]
        for t in tools {
            if let r = message.range(of: t.tag) {
                return String(message[..<r.lowerBound]) + calendarText(t.en, t.es) + String(message[r.upperBound...])
            }
        }
        let phrases: [(String, String)] = [
            ("the worktree changed since it was checked; scan again", "la copia cambió desde que se revisó; vuelve a analizar"),
            ("not in the worktree list anymore; scan again", "git ya no la tiene en su lista; vuelve a analizar"),
            ("has unsaved work; it can only go to the Trash", "tiene trabajo sin guardar; solo puede ir a la Papelera"),
            ("could not check which folders are in use", "no se pudo comprobar qué carpetas están en uso; no se borró nada"),
            ("the folder changed since it was checked", "la carpeta cambió desde que se revisó"),
            ("could not keep the orphan commits", "no se pudieron guardar los commits sin rama"),
            ("could not save the changes", "no se pudieron guardar los cambios"),
            ("could not lock the worktree", "no se pudo proteger la copia"),
            ("could not unlock the worktree", "no se pudo quitar la protección de la copia"),
            ("could not be emptied completely; the copy was not moved to the Trash",
             "no se pudo vaciar del todo; la copia no se movió a la Papelera"),
            ("moved out of the copy but could not be deleted; Cala tries again on the next scan",
             "se sacó de la copia pero no se pudo borrar; Cala lo intentará en el próximo análisis"),
            ("refusing to remove the main worktree", "la copia principal del proyecto no se quita"),
            ("not in the worktree list anymore", "git ya no la tiene en su lista"),
            ("another repository inside", "otro proyecto dentro"),
            ("on a disk that is not connected", "en un disco que no está conectado"),
            ("admin folder does not match", "la carpeta de git no coincide"),
            ("could not check commits", "no se pudieron comprobar los commits"),
            ("could not read a folder", "no se pudo leer una carpeta"),
            ("folder tree too deep to check", "árbol de carpetas demasiado profundo para revisarlo"),
            ("git worktree remove failed", "falló git worktree remove"),
            ("cannot be emptied", "no se puede vaciar"),
            ("not prunable anymore", "su carpeta volvió a aparecer"),
            ("folder is missing", "falta la carpeta"),
            ("no worktrees listed", "git no lista ninguna copia"),
            ("git not available", "git no está disponible"),
            ("folder exists", "la carpeta existe"),
            ("not scanned", "sin revisar"),
            ("in use", "en uso"),
            ("locked", "protegida"),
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
            ("in the Trash", "Cala moved it to the Trash", "Cala la movió a la Papelera"),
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
        case .identicalToCommitted: return calendarText("same as in \(c.matchedRef ?? "a commit")", "igual que en \(c.matchedRef ?? "un commit")")
        case .generated: return calendarText("regenerates", "se regenera")
        case .unique: return calendarText("unsaved work", "sin guardar")
        }
    }

    static func branch(_ node: WorktreeNode, mainBranch: String) -> String {
        var parts: [String] = []
        if let b = node.branch { parts.append(calendarText("Branch \(b)", "Rama \(b)")) }
        else { parts.append(calendarText("No branch (at \(node.head.prefix(8)))", "Sin rama (en \(node.head.prefix(8)))")) }
        parts.append(node.inMain ? calendarText("in \(mainBranch)", "en \(mainBranch)") : calendarText("not in \(mainBranch)", "no está en \(mainBranch)"))
        switch node.onRemote {
        case .some(true): parts.append(calendarText("on the remote", "en el remoto"))
        case .some(false): parts.append(calendarText("not on the remote", "no está en el remoto"))
        case .none: parts.append(calendarText("no remote", "sin remoto"))
        }
        return parts.joined(separator: " · ")
    }

    private static func own(_ node: WorktreeNode) -> WorktreeNode {
        var n = node
        n.children = []
        return n
    }

    static func loss(_ node: WorktreeNode) -> WorktreeLoss {
        var l = WorktreeLoss()
        for n in [node] + WorktreeCleanupCore.descendants(node) {
            let unique = n.changes.filter { $0.kind != .generated }
            l.files += unique.count
            l.added += unique.reduce(0) { $0 + $1.added }
            l.removed += unique.reduce(0) { $0 + $1.removed }
            l.orphanCommits += n.orphanCommits
        }
        return l
    }

    static func lossText(_ l: WorktreeLoss) -> String {
        var parts: [String] = []
        if l.files > 0 || l.orphanCommits == 0 {
            parts.append(calendarText("\(l.files) file\(l.files == 1 ? "" : "s")", "\(l.files) archivo\(l.files == 1 ? "" : "s")"))
        }
        if l.orphanCommits > 0 {
            parts.append(calendarText("\(l.orphanCommits) commit\(l.orphanCommits == 1 ? "" : "s") on no branch",
                                      "\(l.orphanCommits) commit\(l.orphanCommits == 1 ? "" : "s") fuera de ramas"))
        }
        return parts.joined(separator: calendarText(" and ", " y "))
    }

    /// One line under the state saying more: which inner copy gives the state, what is inside, the branch.
    static func reason(_ node: WorktreeNode, mainBranch: String) -> String {
        if node.groupVerdict != node.verdict {
            let w = worst(node)
            return calendarText("Inner copy \(w.name): ", "Copia interna \(w.name): ") + state(w, mainBranch: mainBranch, group: false)
        }
        switch node.verdict {
        case .locked, .error: return branch(node, mainBranch: mainBranch)
        case .busy: return calendarText("A program that is open is using files in this folder.", "Un programa abierto está usando archivos de esta carpeta.")
        case .foreignNested(let p): return calendarText("Inside: ", "Dentro: ") + (WorktreeCleanupCore.relative(p, to: node.path) ?? p)
        case .cleanMerged, .unique: return branch(node, mainBranch: mainBranch)
        case .clean:
            // Deleting it keeps the branch, but the branch itself is the only copy of that work.
            guard node.branch != nil, !node.inMain, node.onRemote != true else { return branch(node, mainBranch: mainBranch) }
            return branch(node, mainBranch: mainBranch) + " · " + calendarText("Its branch is not in \(mainBranch) or on the remote (it is kept)",
                                                                                 "Su rama no está en \(mainBranch) ni en el remoto (se conserva)")
        case .disposable:
            let count = node.changes.count
            return calendarText("\(count) generated items", "\(count) elementos regenerables")
        }
    }

    /// The note under every size: they are estimates, and shared dependencies are not counted.
    static var sizeNote: String {
        calendarText("Sizes are estimates (≈). Dependencies shared with other projects are not counted.",
                     "Los tamaños son aproximados (≈). No cuentan las dependencias que se comparten con otros proyectos.")
    }
}

/// What the user chose, checked against the rules: blocked rows and actions a row does not allow never get in.
struct WorktreePlan: Equatable {
    /// Copies deleted with git (nothing would be lost).
    var delete: [WorktreeRow] = []
    /// Copies with unsaved work: the whole folder goes to the Trash.
    var trash: [WorktreeRow] = []
    /// Copies whose dependency and cache folders are emptied; the copy, its code and its changes stay.
    var empty: [WorktreeRow] = []

    static func make(_ rows: [WorktreeRow], actions: [String: WorktreeAction]) -> WorktreePlan {
        var plan = WorktreePlan()
        for r in rows {
            let a = actions[r.id] ?? .none
            guard a != .none, r.allows(a) else { continue }
            if a == .empty { plan.empty.append(r) }
            else if r.goesToTrash { plan.trash.append(r) }
            else { plan.delete.append(r) }
        }
        return plan
    }

    var isEmpty: Bool { delete.isEmpty && trash.isEmpty && empty.isEmpty }
    var rows: [WorktreeRow] { delete + trash + empty }
    /// Paths in the order they go, per copy: deepest inner worktree first, the copy itself last.
    var orders: [[String]] { (delete + trash).map { WorktreeCleanupCore.removalOrder($0.node) } }

    /// What is freed now, without counting anything twice: each deleted copy, and the dependency and cache folders
    /// of copies explicitly emptied. A copy moved to the Trash still takes its space.
    var roots: [String] {
        WorktreeSizing.union(delete.map(\.id) + empty.flatMap { $0.regenerable.map(\.path) })
    }

    func estimatedBytes(_ estimate: ([String]) -> Int64 = WorktreeSizing.estimate) -> Int64 {
        let r = roots
        return r.isEmpty ? 0 : estimate(r)
    }

    /// The dialog's groups, each with its heading; `others` (caches, the Trash) come last. The copies that go to the
    /// Trash and offers with warnings are listed in full. Other copy groups are cut after `limit` items.
    func confirmationLines(others: [String] = [], limit: Int = 8) -> [String] {
        func item(_ r: WorktreeRow, _ bytes: Int64?) -> String {
            "• " + r.repoName + " / " + r.name + (bytes.map { " (≈ " + diskBytes($0) + ")" } ?? "")
        }
        func capped(_ items: [String]) -> [String] {
            guard items.count > limit else { return items }
            let n = items.count - limit
            return Array(items.prefix(limit)) + [calendarText("• …and \(n) more", "• …y \(n) más")]
        }
        var out: [String] = []
        if !delete.isEmpty {
            out.append(calendarText("Deleted (their work is already saved; branches are kept):",
                                    "Se borran (su trabajo ya está guardado; las ramas se conservan):"))
            out += capped(delete.map { item($0, $0.deleteBytes) })
        }
        if !empty.isEmpty {
            out.append(calendarText("Dependencies and caches emptied (code and changes are not touched):",
                                    "Se vacían dependencias y cachés (el código y los cambios no se tocan):"))
            out += capped(empty.map { item($0, $0.emptyBytes) })
        }
        if !trash.isEmpty {
            out.append(calendarText("Moved to the Trash (you can get them back from the Trash):",
                                    "Van a la Papelera (puedes recuperarlas desde la Papelera):"))
            out += trash.map { r in item(r, nil) + " — " + WorktreeText.state(r.node, mainBranch: r.mainBranch) }
        }
        if !others.isEmpty {
            out.append(calendarText("Also emptied:", "También se vacía:"))
            out += others.map { "• " + $0 }
        }
        return out
    }

    /// Notes after the list.
    func notes(trashAutoEmpties: () -> Bool = { CleanupBackups.trashAutoEmpties() }) -> [String] {
        var lines: [String] = []
        if !empty.isEmpty {
            lines.append(CleanupText.dependenciesReinstall.text())
        }
        if !trash.isEmpty {
            if trashAutoEmpties() { lines.append(CleanupText.autoEmptyTrash) }
            for row in trash {
                for node in row.nodes where node.verdict.hasUniqueWork {
                    let omitted = node.changes.filter {
                        $0.status == "!!" || ($0.status == "??" && $0.bytes > CleanupLimits.snapshotMaxFile)
                    }
                    if !omitted.isEmpty {
                        lines.append(CleanupText.onlyInTrash.text() + " · " + row.repoName + " / " + node.name)
                        lines += omitted.map { "• " + $0.path }
                    }
                }
            }
            lines.append(CleanupText.movedCopiesToTrash.text())
            lines.append(calendarText("While it is in the Trash its branch stays reserved for it; put it back and it works again.",
                                      "Mientras esté en la Papelera, su rama sigue reservada para ella; si la recuperas, vuelve a funcionar."))
        }
        return lines
    }
}

/// Runs a confirmed plan. No UI: the window asks first, then runs this off the main thread.
enum WorktreeRemoval {
    struct Outcome: Equatable {
        var removed: [String] = []
        var emptied: [String] = []
        /// Copies (inner ones included) moved to the Trash.
        var trashed = 0
        var problems: [String] = []
    }

    /// Where Cala remembers the copies it moved to the Trash.
    static var trashLogURL: URL { AppPaths.supportDirectory.appendingPathComponent("trashed-worktrees.json") }

    /// Moves a folder to the Trash and returns where it went.
    static let moveToTrash: (String) throws -> String? = { path in
        var out: NSURL?
        try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: &out)
        return out?.path
    }

    static func run(_ plan: WorktreePlan, busyDirs: [String]?, trash: @escaping (String) throws -> String? = moveToTrash,
                    trashLog: URL = trashLogURL) -> Outcome {
        run(plan, busy: { busyDirs }, trash: trash, trashLog: trashLog)
    }

    /// `busy` is asked again before each copy: a program opened while earlier copies were handled still counts.
    static func run(_ plan: WorktreePlan, busy: () -> [String]?, trash: @escaping (String) throws -> String? = moveToTrash,
                    trashLog: URL = trashLogURL) -> Outcome {
        var out = Outcome()
        let unknown = calendarText("Cala could not check which folders are in use, so nothing was deleted. Try again.",
                                   "Cala no pudo comprobar qué carpetas están en uso, así que no se borró nada. Vuelve a intentarlo.")
        // Without the list of open files nothing can be proven idle: nothing is touched.
        var warned = false
        func current() -> [String]? {
            let b = busy()
            if b == nil && !warned { out.problems.append(unknown); warned = true }
            return b
        }
        for row in plan.delete {
            guard let busyDirs = current() else { continue }
            if let problem = WorktreeCleanupCore.remove(row.node, repoRoot: row.repoRoot, busyDirs: busyDirs,
                                                        warnings: { out.problems.append(WorktreeText.core($0)) }) {
                out.problems.append(WorktreeText.core(problem))
            } else {
                out.removed.append(row.id)
            }
        }
        for row in plan.trash {
            guard let busyDirs = current() else { continue }
            var count = 0
            let recording: (String) throws -> String? = { path in
                var intent = try WorktreeTrashLog.begin(path: path, repo: row.repoRoot, log: trashLog)
                guard let offered = row.nodes.first(where: { $0.path == path })?.identity,
                      intent.identity == offered, WorktreeDirectoryID.read(path) == offered else {
                    throw WorktreeCleanupError(message: "La copia cambió.")
                }
                let dest: String?
                do { dest = try trash(path) }
                catch {
                    if WorktreeDirectoryID.read(path) == offered {
                        try WorktreeTrashLog.update(trashLog) { $0.removeAll { $0.path == path && $0.identity == offered } }
                    }
                    throw error
                }
                count += 1
                intent.trashPath = dest
                let moved = WorktreeTrashLog.reconciled(intent)
                do {
                    try WorktreeTrashLog.update(trashLog) { records in
                        if let i = records.lastIndex(where: { $0.path == path && $0.identity == offered }) { records[i] = moved }
                        else { records.append(moved) }
                    }
                } catch { out.problems.append(error.localizedDescription) }
                return dest
            }
            let problem = WorktreeCleanupCore.remove(row.node, repoRoot: row.repoRoot, trash: recording, busyDirs: busyDirs,
                                                     warnings: { out.problems.append(WorktreeText.core($0)) })
            out.trashed += count
            if let problem { out.problems.append(WorktreeText.core(problem)) } else { out.removed.append(row.id) }
        }
        for row in plan.empty {
            guard let busyDirs = current() else { continue }
            let r = WorktreeCleanupCore.emptyRegenerable(row.node, repoRoot: row.repoRoot, busyDirs: busyDirs)
            out.problems += r.problems.map(WorktreeText.core)
            if !r.emptied.isEmpty { out.emptied.append(row.id) }
        }
        return out
    }
}

// MARK: - Discovery and removal

enum Cleanup {
    /// Folders where projects live: every project Claude Code or Codex has opened (exact paths from their own
    /// config files; only the paths are read) plus the extra folders from Settings → General → Disco.
    static func projectPaths(extra: [String]) -> [String] {
        let fm = FileManager.default, home = FileManager.default.homeDirectoryForCurrentUser.path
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

    /// Check coverage against the kernel process list. An unprivileged lsof can silently omit
    /// other users, even with exit status zero. Its own cwd is outside any checkout.
    static func busyPaths() -> [String]? {
        var env = ProcessInfo.processInfo.environment
        env["LC_ALL"] = "en_US.UTF-8"
        var scanPIDs = Set<pid_t>()
        let result = WorktreeGit.runProcess("/usr/sbin/lsof", ["-nP", "-Fpftn"], cwd: "/", env: env,
                                            timeout: 20, onSpawn: { scanPIDs.insert($0) })
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: Int(estimate) + 64)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard count > 0, count < pids.count, pids.prefix(Int(count)).contains(1) else { return nil }
        // An exited process cannot still hold an open file. EPERM is a live process.
        let required = Set(pids.prefix(Int(count)).filter { $0 > 0 && (kill($0, 0) == 0 || errno != ESRCH) })
        var expected: [pid_t: Set<Int32>] = [:]
        for pid in required {
            guard let descriptors = vnodeDescriptors(pid) else { return nil }
            expected[pid] = descriptors
        }
        return busyPaths(from: result, required: required, scanPIDs: scanPIDs, expectedDescriptors: expected)
    }

    /// A cwd alone does not establish permission to inspect another account's open files.
    private static func vnodeDescriptors(_ pid: pid_t) -> Set<Int32>? {
        let estimate = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard estimate > 0 else { return nil }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(estimate) / stride + 16)
        let used = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard used > 0, Int(used) < fds.count * stride, Int(used) % stride == 0 else { return nil }
        return Set(fds.prefix(Int(used) / stride).filter { $0.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) }.map(\.proc_fd))
    }

    static func busyPaths(from result: (status: Int32, out: Data, err: String), required: Set<pid_t> = [], scanPIDs: Set<pid_t> = [],
                          expectedDescriptors: [pid_t: Set<Int32>] = [:]) -> [String]? {
        guard result.status == 0, result.err.isEmpty,
              result.out.first == UInt8(ascii: "p"), result.out.last == UInt8(ascii: "\n") else { return nil }
        var cwd = false, pid: pid_t?, covered = Set<pid_t>(), paths = Set<String>(), ordered: [String] = []
        var needsPath = false, descriptor: Int32?
        var missing = expectedDescriptors
        for field in result.out.split(separator: UInt8(ascii: "\n")) {
            let value = field.dropFirst()
            if field.first == UInt8(ascii: "p") || field.first == UInt8(ascii: "f") {
                guard !needsPath else { return nil }
            }
            switch field.first {
            case UInt8(ascii: "p"):
                pid = pid_t(String(decoding: value, as: UTF8.self))
                guard let pid, pid > 0 else { return nil }
                cwd = false
                descriptor = nil
            case UInt8(ascii: "f"):
                descriptor = Int32(String(decoding: value, as: UTF8.self))
                cwd = value.elementsEqual("cwd".utf8)
                if value.elementsEqual("err".utf8) { return nil }
            case UInt8(ascii: "t"):
                needsPath = ["REG", "DIR", "LINK"].contains(String(decoding: value, as: UTF8.self))
            case UInt8(ascii: "n"):
                guard let pid else { return nil }
                guard value.first == UInt8(ascii: "/") else {
                    let reason = String(decoding: value, as: UTF8.self).lowercased()
                    if needsPath || cwd || reason.contains("permission denied") || reason.contains("operation not permitted") { return nil }
                    continue
                }
                needsPath = false
                if let descriptor { missing[pid]?.remove(descriptor) }
                if cwd { covered.insert(pid) }
                if scanPIDs.contains(pid) { continue }
                var path = decodeLsofName(value)
                if path.hasSuffix(" (deleted)") { path = String(path.dropLast(10)) }
                if paths.insert(path).inserted { ordered.append(path) }
            default: break
            }
        }
        guard !needsPath, required.subtracting(scanPIDs).isSubset(of: covered),
              missing.allSatisfy({ scanPIDs.contains($0.key) || $0.value.isEmpty }) else { return nil }
        return ordered
    }

    /// lsof writes bytes it does not print as `\xNN` and a backslash as `\\` (also `\n`, `\t`, `\r`, `\b`, `\f`).
    static func decodeLsofName(_ raw: Data.SubSequence) -> String {
        let b = Array(raw)
        var out: [UInt8] = []
        out.reserveCapacity(b.count)
        func hex(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: return c - 48
            case 65...70: return c - 55
            case 97...102: return c - 87
            default: return nil
            }
        }
        var i = 0
        while i < b.count {
            if b[i] == 92, i + 1 < b.count {
                let n = b[i + 1]
                if n == 120, i + 3 < b.count, let h = hex(b[i + 2]), let l = hex(b[i + 3]) { out.append(h << 4 | l); i += 4; continue }
                let simple: [UInt8: UInt8] = [92: 92, 110: 10, 116: 9, 114: 13, 98: 8, 102: 12]
                if let c = simple[n] { out.append(c); i += 2; continue }
            }
            out.append(b[i]); i += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

}

// MARK: - View model

struct CleanupScanScope: OptionSet {
    let rawValue: Int
    static let worktrees = Self(rawValue: 1 << 0)
    static let sources = Self(rawValue: 1 << 1)
    static let trash = Self(rawValue: 1 << 2)

    static func onOpen(lastWorktreeScan: Date?, now: Date = Date(), force: Bool) -> Self {
        CleanupRules.worktreesStale(lastScan: lastWorktreeScan, now: now, force: force)
            ? [.worktrees, .sources, .trash] : [.sources, .trash]
    }

    // Worktree removal rescans only the repositories it touched, including worktrees git could only partially remove.
    static func afterRemoval(sources: Bool, trash: Bool) -> Self {
        var scope: Self = []
        if sources { scope.insert(.sources) }
        if trash { scope.insert(.trash) }
        return scope
    }
}

/// Worktree rows still use the git classifier. Their two sizes share the engine's cache and worker limit.
private struct WorktreeMeasurementSource: CleanupSource {
    let id: CleanupSourceID = .worktrees

    func discover(_ ctx: CleanupContext) -> [CleanupRow] { [] }

    func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? {
        .init(bytes: CleanupMeasure.exact(row.measureRoots, excluding: [], isCancelled: ctx.isCancelled), kind: .exact)
    }

    func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult {
        .init(rowID: row.id, done: false)
    }
}

final class CleanupModel: ObservableObject {
    static let shared = CleanupModel()
    static let trashID = "__trash"

    @Published var worktrees: [WorktreeRow] = []
    @Published var repoProblems: [WorktreeRepoProblem] = []
    @Published var orphans: [WorktreeOrphanEntry] = []
    @Published var busyUnknown = false
    @Published private(set) var rows: [CleanupRow] = []
    @Published private(set) var backups: [CalaBackup] = []
    @Published private(set) var trashedCopies: [WorktreeTrashRecord] = []
    var hasTrashedCopies: Bool { !trashedCopies.isEmpty || orphans.contains { $0.entry.trashLocked && $0.inTrash } }
    @Published private(set) var diskLevel: SystemLevel?
    @Published private(set) var scanningWorktrees = false
    @Published private var scanningRows = false
    @Published var working = false
    @Published var selected = Set<String>() {
        didSet { if selected != oldValue { refreshSelectionSize() } }
    }
    @Published var actions: [String: WorktreeAction] = [:] {
        didSet { if actions != oldValue { refreshSelectionSize() } }
    }
    @Published private(set) var selectionBytes: Int64? = 0
    @Published private(set) var recommendedBytes: Int64?
    @Published var message = ""
    @Published private(set) var trashNotice: String?
    @Published var trashCount: Int?
    @Published var trashDenied = false
    @Published var trashChecking = false
    @Published private var runningApps: [RunningAppInfo] = []

    var emptyTrash: (@escaping (Bool) -> Void) -> Void = TrashService.empty

    private var lastWorktreeScan: Date?
    private var scanToken: ModuleCancellation?
    private var scanContext: CleanupContext?
    private let recommendationEstimator = CleanupSelectionEstimator()
    private lazy var measurementCache = CleanupMeasurementCache(
        selectionEstimator: CleanupSelectionEstimator { WorktreeSizing.estimate($0) },
        additionalEstimators: [recommendationEstimator]
    )
    private let worktreeScanQueue = DispatchQueue(label: "cala.cleanup.worktrees", qos: .utility)
    private let history = AgentHistorySource()
    private lazy var engine = CleanupEngine(
        sources: [ToolCacheSource(), XcodeSource(), DockerCleanupSource(), XDGCacheSource(), AppCacheSource(),
                  ProjectSpaceSource(), history, WorktreeMeasurementSource()],
        cache: measurementCache
    )

    var scanning: Bool { scanningWorktrees || scanningRows }
    var canRescan: Bool { !working && !scanning && !trashChecking }

    init() {
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.refreshRunning() }
        }
    }

    private static func currentApps() -> [RunningAppInfo] {
        NSWorkspace.shared.runningApplications.map {
            .init(bundleID: $0.bundleIdentifier, name: $0.localizedName, executableName: $0.executableURL?.lastPathComponent)
        }
    }

    /// AppKit is read on main, including a fresh snapshot immediately before every engine action.
    static func runningAppsOnMain(read: () -> [RunningAppInfo] = currentApps) -> [RunningAppInfo] {
        if Thread.isMainThread { return read() }
        return DispatchQueue.main.sync(execute: read)
    }

    private func refreshRunning() {
        let apps = Self.currentApps()
        guard apps != runningApps else { return }
        runningApps = apps
        selected.subtract(rows.filter { appIsOpen($0) }.map(\.id))
        refreshRecommendation()
    }

    func appIsOpen(_ row: CleanupRow) -> Bool {
        let ids = Set(row.requiresClosedApps.map { $0.lowercased() })
        return runningApps.contains { $0.bundleID.map { ids.contains($0.lowercased()) } == true }
    }

    func canSelect(_ row: CleanupRow) -> Bool {
        row.isSelectable && row.operation != .none && row.estimate != nil && !appIsOpen(row)
    }

    private static func context(config: Config, serverPaths: [String], apps: [RunningAppInfo],
                                ownBundleID: String?, token: ModuleCancellation) -> CleanupContext {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let runner = ToolProcess.live
        var environment = LoginEnvironment.load(home: home, runner: runner)
        let defaults = ProcessInfo.processInfo.environment
        for (key, custom, fallback) in [("CLAUDE_CONFIG_DIR", config.usageClaudeConfigDir, home + "/.claude"),
                                        ("CODEX_HOME", config.usageCodexHome, home + "/.codex")] {
            let path = custom.isEmpty ? (environment.variables[key] ?? defaults[key] ?? fallback) : custom
            environment.variables[key] = CleanupDiscoveryPaths(home: home).expandingHome(path) ?? fallback
        }
        let inputs = ProjectDiscovery.Inputs(
            home: home, claudeDir: environment.variables["CLAUDE_CONFIG_DIR"] ?? home + "/.claude",
            codexHome: environment.variables["CODEX_HOME"] ?? home + "/.codex", diskFolders: config.diskFolders,
            userFolders: config.cleanupProjectFolders, serverPaths: serverPaths
        )
        let projects = ProjectDiscovery.discover(inputs, isCancelled: { token.isCancelled })
        return .init(home: home, environment: environment,
                     tools: ToolLocator(environment: environment, home: home, developerToolsInstalled: WorktreeGit.available),
                     runner: runner, runningApps: apps, ownBundleID: ownBundleID,
                     busyPaths: { Cleanup.busyPaths() }, projects: projects, now: Date(),
                     isCancelled: { token.isCancelled },
                     sameVolumeAsHome: { CleanupFS.sameVolumeAsHome($0, home: home) },
                     refreshRunningApps: { runningAppsOnMain() })
    }

    private static func datedContext(_ context: CleanupContext) -> CleanupContext {
        var context = context
        context.now = Date()
        return context
    }

    private func autoCheckTrash() {
        guard !trashChecking else { return }
        trashCount = nil
        trashDenied = false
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

    var trashAllowed: Bool { CleanupRules.emptyTrashAllowed(copiesGoingToTrash: worktreePlan.trash.count) }
    var trashCheckboxEnabled: Bool { trashAllowed && !trashChecking && (trashCount ?? 0) > 0 }
    var trashSelected: Bool { trashCheckboxEnabled && selected.contains(Self.trashID) }

    func setSelected(_ id: String, _ on: Bool) {
        guard on else { selected.remove(id); return }
        if id == Self.trashID {
            guard trashCheckboxEnabled else { return }
        } else {
            guard let row = rows.first(where: { $0.id == id }), canSelect(row) else { return }
        }
        selected.insert(id)
    }

    func scan(force: Bool = false) {
        guard !working, !scanning, !force || canRescan else { return }
        message = ""; trashNotice = nil; selected = []; actions = [:]
        diskLevel = DiskInfo.read()?.level
        if force { measurementCache.invalidate() }
        scan(CleanupScanScope.onOpen(lastWorktreeScan: lastWorktreeScan, force: force))
    }

    func cancelScan() {
        guard let token = scanToken else { return }
        token.cancel()
        scanToken = nil
        scanContext = nil
        if scanningWorktrees { lastWorktreeScan = nil }
        scanningWorktrees = false
        scanningRows = false
    }

    private func scan(_ scope: CleanupScanScope, replacing: Set<String>? = nil) {
        if scope.contains(.trash) { autoCheckTrash() }
        guard !scope.intersection([.sources, .worktrees]).isEmpty else { return }
        scanningWorktrees = scope.contains(.worktrees)
        scanningRows = scope.contains(.sources)
        recommendedBytes = nil
        let token = ModuleCancellation()
        scanToken = token
        let config = ConfigStore.shared.config
        let serverPaths = MainActor.assumeIsolated { ServersService.shared.servers?.compactMap(\.projectPath) ?? [] }
        let apps = Self.currentApps()
        let ownBundleID = Bundle.main.bundleIdentifier
        runningApps = apps
        let engine = self.engine
        let logURL = WorktreeRemoval.trashLogURL
        DispatchQueue.global(qos: .utility).async {
            let context = Self.context(config: config, serverPaths: serverPaths, apps: apps, ownBundleID: ownBundleID, token: token)
            guard !token.isCancelled else { return }
            // Discovery starts a generation. Start both measurement batches after it is established.
            var discovered: [CleanupRow] = []
            if scope.contains(.sources) {
                engine.discoverAll(context) { discovered = $0 }
            }
            guard !token.isCancelled else { return }
            let repos = context.projects.map(\.repoRoot)
            if scope.contains(.worktrees) {
                self.worktreeScanQueue.async {
                    guard !token.isCancelled else { return }
                    let (inventory, busyKnown) = Self.scanRepos(replacing?.sorted() ?? repos, ctx: context, engine: engine, logURL: logURL)
                    guard !token.isCancelled else { return }
                    let saved = Self.savedWork(repos: repos, home: context.home, logURL: logURL)
                    DispatchQueue.main.async {
                        guard self.scanToken === token else { return }
                        self.apply(inventory, replacing: replacing)
                        self.busyUnknown = !busyKnown
                        if replacing == nil, busyKnown { self.lastWorktreeScan = Date() }
                        self.backups = saved.backups
                        self.trashedCopies = saved.copies
                        self.scanningWorktrees = false
                        self.finishScan(context)
                    }
                }
            }
            if scope.contains(.sources) {
                var estimates: [String: CleanupEstimate] = [:]
                engine.measureAll(discovered, context) { estimates[$0] = $1 }
                let measured = discovered.compactMap { row -> CleanupRow? in
                    var row = row
                    row.estimate = estimates[row.id]
                    if let estimate = row.estimate, estimate.bytes < CleanupLimits.minimumOffer, row.safety != .showOnly {
                        return nil
                    }
                    return row
                }
                guard !token.isCancelled else { return }
                let saved = scope.contains(.worktrees) ? nil : Self.savedWork(repos: repos, home: context.home, logURL: logURL)
                DispatchQueue.main.async {
                    guard self.scanToken === token else { return }
                    self.rows = measured
                    if let saved {
                        self.backups = saved.backups
                        self.trashedCopies = saved.copies
                    }
                    self.scanningRows = false
                    self.finishScan(context)
                }
            }
        }
    }

    private func finishScan(_ context: CleanupContext) {
        guard !scanning else { return }
        scanContext = context
        scanToken = nil
        diskLevel = DiskInfo.read()?.level
        refreshRunning()
        selected.formIntersection(Set(rows.filter(canSelect).map(\.id)).union([Self.trashID]))
        refreshSelectionSize()
        refreshRecommendation()
    }

    private static func savedWork(repos: [String], home: String, logURL: URL) -> (backups: [CalaBackup], copies: [WorktreeTrashRecord]) {
        let records = WorktreeTrashLog.load(logURL)
        let paths = CleanupDiscoveryPaths(home: home)
        let backups = CleanupBackups.list(repos: repos, trashLog: logURL) { paths.directory($0) != nil }
        return (backups, records.filter(WorktreeTrashLog.inTrash).sorted { $0.date > $1.date })
    }

    private static func scanRepos(_ repos: [String], ctx: CleanupContext, engine: CleanupEngine,
                                  logURL: URL) -> (WorktreeInventory, Bool) {
        let started = Date()
        let paths = CleanupDiscoveryPaths(home: ctx.home)
        let repos = repos.filter { paths.directory($0) != nil }
        let busy = repos.isEmpty ? [] : ctx.busyPaths()
        let trashed = WorktreeTrashLog.load(logURL)
        let group = DispatchGroup(), limit = DispatchSemaphore(value: CleanupLimits.parallelMeasures), lock = NSLock()
        var found = WorktreeInventory()
        for repo in repos {
            limit.wait()
            if ctx.isCancelled() { limit.signal(); break }
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                defer { limit.signal(); group.leave() }
                let scan = WorktreeCleanupCore.scan(repoRoot: repo, busyDirs: busy)
                lock.withLock { found.add(scan, busyKnown: busy != nil, trashed: trashed) }
            }
        }
        group.wait()
        guard !ctx.isCancelled() else { return (.init(), false) }
        let scanned = Set(repos).subtracting(found.problems.map(\.repoRoot))
        do {
            try WorktreeTrashLog.update(logURL) {
                $0 = WorktreeInventory.liveTrashRecords($0.map(WorktreeTrashLog.reconciled), scannedRepos: scanned, orphans: found.orphans, scanStarted: started)
            }
        } catch {
            found.problems.append(.init(repoRoot: logURL.path, message: error.localizedDescription))
        }
        let measurements = found.rows.flatMap { row in
            [worktreeMeasureRow("delete:" + row.id, roots: [row.id]),
             worktreeMeasureRow("empty:" + row.id, roots: row.regenerable.map(\.path))]
        }
        var sizes: [String: CleanupEstimate] = [:]
        engine.measureAll(measurements, ctx) { sizes[$0] = $1 }
        found.rows = found.rows.map { row in
            var row = row
            row.deleteBytes = sizes["delete:" + row.id]?.bytes
            row.emptyBytes = sizes["empty:" + row.id]?.bytes
            return row
        }
        return (found, busy != nil)
    }

    private static func worktreeMeasureRow(_ id: String, roots: [String]) -> CleanupRow {
        .init(id: id, source: .worktrees, title: "", detail: "", measureRoots: roots,
              safety: .showOnly, recognized: true, autoMarkable: false, operation: .none)
    }

    private func apply(_ found: WorktreeInventory, replacing: Set<String>?) {
        var inventory = WorktreeInventory()
        if let replacing {
            inventory = .init(rows: worktrees, problems: repoProblems, orphans: orphans)
            inventory.removeRepos(replacing)
        }
        worktrees = inventory.rows + found.rows
        repoProblems = (inventory.problems + found.problems).sorted { $0.id < $1.id }
        orphans = (inventory.orphans + found.orphans).sorted { $0.id < $1.id }
        actions = actions.filter { id, action in worktrees.contains { $0.id == id && $0.allows(action) } }
    }

    var worktreePlan: WorktreePlan { WorktreePlan.make(worktrees, actions: actions) }
    var selectedRows: [CleanupRow] { rows.filter { selected.contains($0.id) && canSelect($0) } }

    private func estimate(_ plan: WorktreePlan, rows: [CleanupRow], with estimator: CleanupSelectionEstimator,
                          done: @escaping (Int64) -> Void) {
        let exact = rows.filter { $0.estimate?.kind == .exact && !$0.measureRoots.isEmpty }
        let additive = rows.filter { $0.estimate?.kind != .exact || $0.measureRoots.isEmpty }
            .reduce(Int64(0)) { total, row in
                let (sum, overflow) = total.addingReportingOverflow(max(0, row.estimate?.bytes ?? 0))
                return overflow ? Int64.max : sum
            }
        estimator.request(exactRows: exact, additionalRoots: plan.roots, additive: additive, done: done)
    }

    private func refreshSelectionSize() {
        let plan = worktreePlan, rows = selectedRows
        selectionBytes = plan.roots.isEmpty && rows.isEmpty ? 0 : nil
        estimate(plan, rows: rows, with: engine.selectionEstimator) { [weak self] in self?.selectionBytes = $0 }
    }

    private func recommendation(now: Date = Date()) -> (rows: Set<String>, actions: [String: WorktreeAction]) {
        CleanupRules.recommended(rows: rows.filter(canSelect), worktrees: worktrees.map {
            ($0.id, $0.verdict.removable, $0.canEmpty, $0.isActive(now: now), $0.goesToTrash)
        })
    }

    private func refreshRecommendation() {
        guard !scanning else { return }
        let suggested = recommendation()
        let plan = WorktreePlan.make(worktrees, actions: suggested.actions)
        let rows = rows.filter { suggested.rows.contains($0.id) }
        recommendedBytes = nil
        estimate(plan, rows: rows, with: recommendationEstimator) { [weak self] in self?.recommendedBytes = $0 }
    }

    func markRecommended() {
        let suggested = recommendation()
        selected = suggested.rows
        actions = suggested.actions
        trashNotice = nil
    }

    func setAction(_ id: String, _ action: WorktreeAction) {
        guard let row = worktrees.first(where: { $0.id == id }), row.allows(action) else { return }
        actions[id] = action == .none ? nil : action
        if row.goesToTrash && action == .delete {
            let decision = CleanupRules.onChooseTrashGoingCopy(emptyTrashSelected: selected.contains(Self.trashID))
            if !decision.emptyTrash { selected.remove(Self.trashID) }
            if let notice = decision.notice { trashNotice = notice }
        }
        if trashAllowed { trashNotice = nil }
    }

    func markDeletable(now: Date = Date()) {
        var a = actions
        for r in worktrees where r.verdict.removable && !r.isActive(now: now) { a[r.id] = .delete }
        actions = a
    }

    func markEmptiable(now: Date = Date()) {
        var a = actions
        for r in worktrees where a[r.id] == nil && r.canEmpty && !r.isActive(now: now) { a[r.id] = .empty }
        actions = a
    }

    func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = CleanupText.addFolder.text()
        guard panel.runModal() == .OK, let path = panel.url?.standardizedFileURL.path else { return }
        let store = ConfigStore.shared
        guard !store.config.cleanupProjectFolders.contains(path) else { return }
        store.config.cleanupProjectFolders.append(path)
        scan(force: true)
    }

    /// Asks first, then removes one orphan entry.
    func confirmPrune(_ o: WorktreeOrphanEntry) {
        guard !working, !scanning, !o.entry.onUnmountedVolume, !o.inTrash else { return }
        let name = (o.entry.path as NSString).lastPathComponent
        guard Self.confirm(tx("Remove the record for \(name)?", "¿Quitar el registro de \(name)?"),
                           Self.pruneLines(o), button: CleanupText.removeRecord.text()) else { return }
        prune([o])
    }

    /// The text of the confirmation for removing a worktree record.
    static func pruneLines(_ o: WorktreeOrphanEntry) -> [String] {
        var lines = [(o.entry.path as NSString).abbreviatingWithTildeInPath]
        if o.leftTrash {
            lines.append(calendarText("Cala moved this copy to the Trash and it is not there anymore. Only git's note about it is removed, which frees its branch.",
                                      "Cala movió esta copia a la Papelera y ya no está allí. Solo se quita la nota que guarda git de ella, lo que libera su rama."))
            lines.append(calendarText("If you took it out of the Trash, put it back in its original place first.",
                                      "Si la sacaste de la Papelera, devuélvela primero a su lugar original."))
        } else {
            lines.append(calendarText("Only git's note about this copy is removed; its folder is already gone.",
                                      "Solo se quita la nota que guarda git de esta copia; su carpeta ya no existe."))
        }
        if o.entry.orphanCommits > 0 { lines.append(WorktreeText.orphanNote(o.entry.orphanCommits) + ".") }
        return lines
    }

    func prune(_ entries: [WorktreeOrphanEntry]) {
        let entries = entries.filter { !$0.entry.onUnmountedVolume && !$0.inTrash }
        guard !entries.isEmpty, !working, !scanning else { return }
        working = true; message = ""
        DispatchQueue.global(qos: .utility).async {
            var problems: [String] = []
            for (repo, items) in Dictionary(grouping: entries, by: \.repoRoot) {
                let result = WorktreeCleanupCore.prune(items.map(\.entry), repoRoot: repo)
                for (path, problem) in result {
                    if let problem { problems.append((path as NSString).lastPathComponent + ": " + WorktreeText.core(problem)) }
                }
            }
            DispatchQueue.main.async {
                self.working = false
                self.message = problems.isEmpty ? tx("Records removed.", "Registros quitados.") : problems.prefix(5).joined(separator: "\n")
                self.scan(.worktrees, replacing: Set(entries.map(\.repoRoot)))
            }
        }
    }

    func restore(_ backup: CalaBackup) {
        guard !working, !scanning else { return }
        working = true; message = ""
        DispatchQueue.global(qos: .utility).async {
            let result = CleanupBackups.restoreAsBranch(backup)
            DispatchQueue.main.async {
                self.working = false
                switch result {
                case .success(let branch):
                    self.message = tx("Work restored as branch \(branch).", "Trabajo restaurado en la rama \(branch).")
                case .failure(let error):
                    self.message = WorktreeText.core(error.message)
                }
            }
        }
    }

    func putBack(_ record: WorktreeTrashRecord) {
        guard !working, !scanning else { return }
        working = true; message = ""
        DispatchQueue.global(qos: .utility).async {
            let problem = CleanupBackups.putBack(record, fileExists: FileManager.default.fileExists(atPath:))
            DispatchQueue.main.async {
                self.working = false
                self.message = problem ?? tx("Copy returned to its original folder.", "Copia devuelta a su carpeta original.")
                self.scan([.worktrees, .sources, .trash], replacing: [record.repo])
            }
        }
    }

    func confirmOldConversations() {
        guard !working, !scanning, let context = scanContext else { return }
        working = true
        message = ""
        let engine = self.engine, history = self.history
        DispatchQueue.global(qos: .utility).async {
            let offer = history.oldConversationsAction(Self.datedContext(context))
            DispatchQueue.main.async {
                guard let offer else {
                    self.working = false
                    self.message = tx("No old conversations were found that Cala could move safely.",
                                      "No se encontraron conversaciones antiguas que Cala pudiera mover de forma segura.")
                    return
                }
                let count = offer.paths.count
                var lines = [tx("\(count) files and folders from conversations older than six months will move to the Trash.",
                                "\(count) archivos y carpetas de conversaciones de hace más de seis meses irán a la Papelera.")]
                if CleanupBackups.trashAutoEmpties() { lines.append(CleanupText.autoEmptyTrash) }
                lines += offer.paths.map { "• " + ($0 as NSString).abbreviatingWithTildeInPath }
                let move = tx("Move to Trash", "Mover a la Papelera")
                guard Self.confirm(CleanupText.oldConversations.text(), lines, button: move) else {
                    self.working = false
                    return
                }
                self.selected.remove(Self.trashID)
                DispatchQueue.global(qos: .utility).async {
                    let results = engine.perform([offer], Self.datedContext(context))
                    DispatchQueue.main.async {
                        self.working = false
                        self.message = results.allSatisfy(\.done)
                            ? tx("Old conversations moved to the Trash.", "Conversaciones antiguas movidas a la Papelera.")
                            : results.flatMap(\.problems).joined(separator: "\n")
                        self.scan([.sources, .trash])
                    }
                }
            }
        }
    }

    static func confirmationTitle(copies: Bool, rows: Bool, trash: Bool, total: Int64?) -> String {
        if !copies && !rows { return tx("Empty the Trash?", "¿Vaciar la Papelera?") }
        if let total, total > 0 {
            return tx("Free up ≈ \(diskBytes(total))\(trash ? " and empty the Trash" : "")?",
                      "¿Liberar ≈ \(diskBytes(total))\(trash ? " y vaciar la Papelera" : "")?")
        }
        return tx("Free up space\(trash ? " and empty the Trash" : "")?", "¿Liberar espacio\(trash ? " y vaciar la Papelera" : "")?")
    }

    static func confirm(_ title: String, _ lines: [String], button: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        let detail = lines.joined(separator: "\n")
        if lines.count > 12 || detail.count > 900 {
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 240))
            scroll.hasVerticalScroller = true
            let view = NSTextView(frame: scroll.contentView.bounds)
            view.isEditable = false
            view.isVerticallyResizable = true
            view.autoresizingMask = [.width]
            view.textContainerInset = NSSize(width: 6, height: 6)
            view.textContainer?.widthTracksTextView = true
            view.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            view.string = detail
            scroll.documentView = view
            alert.accessoryView = scroll
        } else {
            alert.informativeText = detail
        }
        alert.addButton(withTitle: tx("Cancel", "Cancelar")).keyEquivalent = "\r"
        let go = alert.addButton(withTitle: button)
        go.keyEquivalent = ""
        go.hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    /// Asks for confirmation and executes the approved plan. Hooks keep AppKit, git and Finder out of the test.
    func removeSelected(
        confirm: (String, [String], String) -> Bool = CleanupModel.confirm,
        runWorktrees: @escaping (WorktreePlan) -> WorktreeRemoval.Outcome = {
            WorktreeRemoval.run($0, busy: { Cleanup.busyPaths() })
        },
        diskInfo: @escaping () -> DiskInfo? = DiskInfo.read,
        finished: (() -> Void)? = nil
    ) {
        let plan = worktreePlan, offers = selectedRows
        let requestedTrash = selected.contains(Self.trashID) && !trashChecking && (trashCount ?? 0) > 0
        let trash = requestedTrash && CleanupRules.emptyTrashAllowed(copiesGoingToTrash: plan.trash.count)
        guard !working, !scanning, let estimated = selectionBytes,
              !plan.isEmpty || !offers.isEmpty || trash, offers.isEmpty || scanContext != nil else { return }
        let title = Self.confirmationTitle(copies: !plan.isEmpty, rows: !offers.isEmpty, trash: trash, total: estimated)
        var others = offers.map { row in
            row.title + " (" + Self.estimateText(row.estimate) + ")" + (row.warning.map { " · " + $0 } ?? "")
        }
        if trash { others.append(tx("Trash (\(trashCount ?? 0) items)", "Papelera (\(trashCount ?? 0) elementos)")) }
        var lines = plan.notes()
        if !lines.isEmpty { lines.append("") }
        lines += plan.confirmationLines(others: others)
        if trash {
            lines.append(tx("Everything in the Trash is deleted for good.", "Todo lo que hay en la Papelera se borra para siempre."))
            if hasTrashedCopies { lines.append(CleanupText.savedCopiesInTrash.text()) }
        }
        guard confirm(title, lines, CleanupText.title.text()) else { return }

        working = true; message = ""
        let engine = self.engine, context = scanContext, emptyTrash = self.emptyTrash
        DispatchQueue.global(qos: .utility).async {
            let before = diskInfo()?.available
            let outcome = plan.isEmpty ? WorktreeRemoval.Outcome() : runWorktrees(plan)
            var problems = outcome.problems
            if let context, !offers.isEmpty {
                let titles = Dictionary(uniqueKeysWithValues: offers.map { ($0.id, $0.title) })
                for result in engine.perform(offers, Self.datedContext(context)) where !result.done {
                    let detail = result.problems.isEmpty ? tx("Action unavailable", "Acción no disponible") : result.problems.joined(separator: "\n")
                    problems.append((titles[result.rowID] ?? result.rowID) + ": " + detail)
                }
            }
            let mayEmptyTrash = trash
                && CleanupRules.emptyTrashAllowed(copiesGoingToTrash: plan.trash.count + outcome.trashed)
            if mayEmptyTrash {
                let sem = DispatchSemaphore(value: 0)
                var ok = false
                emptyTrash { ok = $0; sem.signal() }
                sem.wait()
                if !ok { problems.append(tx("Trash could not be emptied", "No se pudo vaciar la Papelera")) }
            }
            let after = diskInfo()
            let freed = before.flatMap { initial in after.map { max(0, $0.available - initial) } } ?? 0
            DispatchQueue.main.async {
                self.working = false
                self.selected = []
                self.actions = [:]
                self.trashNotice = nil
                self.worktrees.removeAll { outcome.removed.contains($0.id) }
                self.diskLevel = after?.level
                self.message = CleanupText.doneMessage(freed: freed, estimated: estimated, trashed: outcome.trashed)
                    + (problems.isEmpty ? "" : "\n" + problems.prefix(5).joined(separator: "\n"))
                guard finished == nil else { finished?(); return }
                let repos = Set(plan.rows.map(\.repoRoot))
                var scope = CleanupScanScope.afterRemoval(sources: !offers.isEmpty || !repos.isEmpty,
                                                          trash: mayEmptyTrash || outcome.trashed > 0)
                if !repos.isEmpty { scope.insert(.worktrees) }
                self.scan(scope, replacing: repos.isEmpty ? nil : repos)
                let disk = DiskService.shared
                disk.invalidateMeasurements()
                disk.refresh(extra: ConfigStore.shared.config.diskFolders)
            }
        }
    }

    static func estimateText(_ estimate: CleanupEstimate?) -> String {
        guard let estimate else { return CleanupText.estimatePending.text() }
        let bytes = diskBytes(estimate.bytes)
        return estimate.kind == .upTo ? tx("Up to \(bytes)", "Hasta \(bytes)") : "≈ " + bytes
    }
}

// MARK: - Window and view

final class CleanupWindowController: NSObject, NSWindowDelegate {
    static let shared = CleanupWindowController()
    private var window: NSWindow?

    func show() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 660),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable],
                             backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.contentView = NSHostingView(rootView: CleanupView(model: CleanupModel.shared))
            w.contentMinSize = NSSize(width: 600, height: 480)
            w.center()
            window = w
        }
        window?.title = "Cala · " + CleanupText.title.text()
        CleanupModel.shared.scan()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        CleanupModel.shared.cancelScan()
    }
}

struct CleanupView: View {
    @ObservedObject var model: CleanupModel
    @State private var expanded = Set<String>()

    private func ago(_ d: Date) -> String {
        let days = Int(Date().timeIntervalSince(d) / 86400)
        if days < 1 { return calendarText("today", "hoy") }
        return calendarText("\(days) d ago", "hace \(days) d")
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    Text(CleanupText.title.text()).font(.system(size: 20, weight: .semibold))
                    if let warning = CleanupText.lowDisk(model.diskLevel), let level = model.diskLevel {
                        Label(warning, systemImage: "exclamationmark.triangle")
                            .font(.system(size: 12, weight: .medium)).foregroundStyle(StatusColor.color(StatusTone(level)))
                    }
                    recommendation
                    SectionTitle(text: CleanupText.agentCopies.text())
                    Card {
                        if model.worktrees.isEmpty && model.repoProblems.isEmpty {
                            Text(model.scanningWorktrees ? calendarText("Looking for copies…", "Buscando copias…") : calendarText("No copies found.", "No se encontraron copias."))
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
                        SectionTitle(text: calendarText("Copies whose folder is gone", "Copias cuya carpeta ya no existe"))
                        Card {
                            ForEach(Array(model.orphans.enumerated()), id: \.element.id) { i, o in
                                if i > 0 { RowDivider() }
                                orphanRow(o)
                            }
                        }
                    }
                    projectSection
                    sourceSection(.tools, sources: [.toolCaches])
                    sourceSection(.appsAndBrowsers, sources: [.appCaches, .browsers])
                    sourceSection(.docker, sources: [.docker])
                    sourceSection(.xcodeAndroid, sources: [.xcode])
                    sourceSection(.xdgCache, sources: [.xdgCache, .aiModels])
                    biggestItems
                    savedWork
                    SectionTitle(text: CleanupText.trash.text())
                    Card { trashRow }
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
                Button(reviewTitle) { model.removeSelected() }
                    .buttonStyle(.prominentPointer)
                    .disabled(model.working || model.scanning || model.selectionBytes == nil
                              || (model.worktreePlan.isEmpty && model.selectedRows.isEmpty && !model.trashSelected))
            }
            .padding(14)
        }
        .frame(minWidth: 600, minHeight: 480)
    }

    private var reviewTitle: String {
        guard let bytes = model.selectionBytes, bytes > 0 else { return CleanupText.reviewAndFreeSpace.text() }
        let size = diskBytes(bytes)
        return tx("Review and free up ≈ \(size)…", "Revisar y liberar ≈ \(size)…")
    }

    private var recommendation: some View {
        Card {
            HStack(spacing: 12) {
                Image(systemName: "sparkles").foregroundStyle(.secondary)
                if let bytes = model.recommendedBytes {
                    Text(bytes > 0 ? CleanupText.recommendedSummary(diskBytes(bytes))
                         : tx("No recommended items found.", "No se encontraron elementos recomendados."))
                        .font(.system(size: 13, weight: .medium))
                } else {
                    Text(CleanupText.estimatePending.text()).font(.system(size: 13))
                }
                Spacer()
                Button(CleanupText.markRecommended.text()) { model.markRecommended() }
                    .disabled(model.working || model.scanning || (model.recommendedBytes ?? 0) == 0)
            }
            .padding(16)
        }
    }

    private func check(_ id: String, enabled: Bool, label: String) -> some View {
        Toggle(label, isOn: Binding(get: { model.selected.contains(id) }, set: { model.setSelected(id, $0) }))
            .labelsHidden().toggleStyle(.checkbox).disabled(!enabled || model.working || model.scanning)
    }

    private var sortedWorktrees: [WorktreeRow] {
        model.worktrees.sorted { a, b in
            (a.deleteBytes ?? -1) != (b.deleteBytes ?? -1) ? (a.deleteBytes ?? -1) > (b.deleteBytes ?? -1) : a.id < b.id
        }
    }

    private var worktreeFooter: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.busyUnknown {
                Text(calendarText("Cala could not check which folders are in use, so every copy counts as in use. Rescan to try again.",
                                  "Cala no pudo comprobar qué carpetas están en uso, así que todas las copias cuentan como en uso. Vuelve a analizar para reintentarlo."))
                    .font(.system(size: 11)).foregroundStyle(StatusColor.color(.attention)).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Button(calendarText("Mark the ones that can be deleted", "Marcar las que se pueden borrar")) { model.markDeletable() }
                Button(calendarText("Also mark dependencies and caches", "Marcar también dependencias y cachés")) { model.markEmptiable() }
                Spacer()
            }
            .disabled(model.working || model.scanning || model.worktrees.isEmpty)
            Text(calendarText("Copies someone worked in during the last 24 hours are not marked; you can still choose them by hand. Branches are never deleted.",
                              "Las copias en las que alguien trabajó en las últimas 24 horas no se marcan; puedes elegirlas a mano. Las ramas nunca se borran."))
                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text(WorktreeText.sizeNote).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func subtitle(_ r: WorktreeRow) -> String {
        var parts: [String] = [r.repoName]
        if let b = r.node.branch { parts.append(b) }
        if let d = r.lastCommit { parts.append(calendarText("last commit ", "último commit ") + ago(d)) }
        let inner = WorktreeCleanupCore.descendants(r.node).count
        if inner > 0 { parts.append(calendarText("includes \(inner) inner cop\(inner == 1 ? "y" : "ies")", "incluye \(inner) copia\(inner == 1 ? "" : "s") interna\(inner == 1 ? "" : "s")")) }
        return parts.joined(separator: " · ")
    }

    private func worktreeRow(_ r: WorktreeRow) -> some View {
        WorktreeGroupRow(row: r, subtitle: subtitle(r),
                         action: Binding(get: { model.actions[r.id] ?? .none }, set: { model.setAction(r.id, $0) }),
                         enabled: !model.working && !model.scanning,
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
            if o.inTrash {
                Text(calendarText("In the Trash", "En la Papelera")).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            } else if o.entry.onUnmountedVolume {
                Text(calendarText("Volume not mounted", "Volumen no montado")).font(.system(size: 11)).foregroundStyle(.secondary)
            } else {
                Button(CleanupText.removeRecord.text()) { model.confirmPrune(o) }.disabled(model.working || model.scanning)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .help(o.entry.path)
    }

    private var trashRow: some View {
        HStack(spacing: 12) {
            check(CleanupModel.trashID, enabled: model.trashCheckboxEnabled, label: CleanupText.emptyTrash.text())
            VStack(alignment: .leading, spacing: 3) {
                Text(CleanupText.emptyTrash.text()).font(.system(size: 13, weight: .medium))
                Text(trashNote).font(.system(size: 11)).foregroundStyle(model.trashDenied ? StatusColor.color(.attention) : Color.secondary).fixedSize(horizontal: false, vertical: true)
                if !model.trashAllowed {
                    Text(model.trashNotice ?? CleanupText.trashConflict)
                        .font(.system(size: 11)).foregroundStyle(StatusColor.color(.attention))
                        .fixedSize(horizontal: false, vertical: true)
                }
                if model.hasTrashedCopies {
                    Text(CleanupText.savedCopiesInTrash.text())
                        .font(.system(size: 11)).foregroundStyle(StatusColor.color(.attention))
                        .fixedSize(horizontal: false, vertical: true)
                }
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

    private var projectSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                SectionTitle(text: CleanupText.projectFolders.text())
                Spacer()
                Button(CleanupText.addFolder.text()) { model.addFolder() }
                    .disabled(model.working || model.scanning || model.trashChecking)
            }
            let projects = model.rows.filter { $0.source == .projects }
            if !projects.isEmpty { rowCard(projects) }
        }
    }

    @ViewBuilder
    private func sourceSection(_ title: CleanupText, sources: Set<CleanupSourceID>) -> some View {
        let rows = model.rows.filter { sources.contains($0.source) }
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                SectionTitle(text: title.text())
                rowCard(rows)
            }
        }
    }

    @ViewBuilder
    private var biggestItems: some View {
        let rows = model.rows.filter { $0.source == .bigFolders || $0.source == .agentHistory }.sorted {
            let lhs = $0.estimate?.bytes ?? 0, rhs = $1.estimate?.bytes ?? 0
            return lhs == rhs ? $0.id < $1.id : lhs > rhs
        }
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                SectionTitle(text: CleanupText.biggestItems.text())
                rowCard(rows)
                if rows.contains(where: { $0.source == .agentHistory }) {
                    Button(CleanupText.oldConversations.text()) { model.confirmOldConversations() }
                        .disabled(model.working || model.scanning)
                }
            }
        }
    }

    @ViewBuilder
    private var savedWork: some View {
        if !model.backups.isEmpty || !model.trashedCopies.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                SectionTitle(text: CleanupText.savedWork.text())
                Card {
                    ForEach(Array(model.backups.enumerated()), id: \.element.id) { index, backup in
                        if index > 0 { RowDivider() }
                        savedRow(backup.name, detail: (backup.repoRoot as NSString).abbreviatingWithTildeInPath,
                                 revealPath: backup.repoRoot, button: CleanupText.restore.text()) {
                            model.restore(backup)
                        }
                    }
                    ForEach(Array(model.trashedCopies.enumerated()), id: \.element.path) { index, record in
                        if index > 0 || !model.backups.isEmpty { RowDivider() }
                        savedRow((record.path as NSString).lastPathComponent,
                                 detail: CleanupText.trash.text() + " · " + (record.path as NSString).abbreviatingWithTildeInPath,
                                 revealPath: record.trashPath, button: record.trashPath.map { _ in CleanupText.putBack.text() }) {
                            model.putBack(record)
                        }
                    }
                }
            }
        }
    }

    private func savedRow(_ title: String, detail: String, revealPath: String?, button: String?,
                          action: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13, weight: .medium))
                Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).truncationMode(.middle).lineLimit(1)
            }
            Spacer(minLength: 8)
            if let revealPath { finderButton(revealPath) }
            if let button { Button(button, action: action).disabled(model.working || model.scanning) }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .help(detail)
    }

    private func rowCard(_ rows: [CleanupRow]) -> some View {
        Card {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                if index > 0 { RowDivider() }
                cleanupRow(row)
            }
        }
    }

    private func finderButton(_ path: String) -> some View {
        Button(CleanupText.showInFinder.text()) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        }
    }

    private func cleanupRow(_ row: CleanupRow) -> some View {
        let blocked = model.appIsOpen(row)
        let app = row.title.components(separatedBy: " — ").first ?? row.title
        return HStack(spacing: 12) {
            if row.safety != .showOnly && row.operation != .none {
                check(row.id, enabled: model.canSelect(row), label: row.title)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(row.title).font(.system(size: 13, weight: .medium))
                let detail = blocked && row.source == .browsers ? CleanupText.closeApp(app) : row.detail
                Text(detail).font(.system(size: 11)).foregroundStyle(blocked ? StatusColor.color(.attention) : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let reason = row.blockedReason, !blocked || row.source != .browsers {
                    Text(reason).font(.system(size: 11)).foregroundStyle(StatusColor.color(.attention))
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let warning = row.warning {
                    Text(warning).font(.system(size: 11)).foregroundStyle(StatusColor.color(.attention))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            if let path = row.revealPath { finderButton(path) }
            if row.estimate != nil || !row.measureRoots.isEmpty {
                Text(CleanupModel.estimateText(row.estimate)).font(.system(size: 12)).monospacedDigit()
                    .foregroundStyle(.secondary).fixedSize()
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .help(row.paths.joined(separator: "\n"))
    }
}

// MARK: - Worktree detail views

/// One copy: its state and why, a tag when someone worked in it recently, the "What to do" menu with the size each
/// choice frees and, expanded, its detail.
struct WorktreeGroupRow: View {
    let row: WorktreeRow
    let subtitle: String
    @Binding var action: WorktreeAction
    let enabled: Bool
    @Binding var open: Bool
    var openChildren = false

    var body: some View {
        let options = WorktreeText.options(row)
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 10) {
                WorktreeChevron(open: open) { open.toggle() }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(row.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                        if let tag = WorktreeText.activeTag(row) {
                            Text(tag).font(.system(size: 10, weight: .semibold)).foregroundStyle(StatusColor.color(.attention))
                                .padding(.horizontal, 6).padding(.vertical, 1)
                                .background(Capsule().fill(StatusColor.color(.attention).opacity(0.14)))
                        }
                    }
                    Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    Text(WorktreeText.state(row.node, mainBranch: row.mainBranch)).font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(WorktreeBadge.color(row.verdict)).lineLimit(2)
                    let more = WorktreeText.reason(row.node, mainBranch: row.mainBranch)
                    if !more.isEmpty { Text(more).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2) }
                }
                .layoutPriority(1)
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(calendarText("What to do", "Qué hacer")).font(.system(size: 10)).foregroundStyle(.secondary)
                    Picker(calendarText("What to do", "Qué hacer"), selection: $action) {
                        ForEach(Array(options.enumerated()), id: \.offset) { _, o in Text(o.label).tag(o.action) }
                    }
                    .labelsHidden().pickerStyle(.menu).frame(width: 270)
                    .disabled(!enabled || options.count < 2)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            if open {
                WorktreeNodeDetail(node: row.node, mainBranch: row.mainBranch, openChildren: openChildren)
                    .padding(.leading, 40).padding(.trailing, 16).padding(.bottom, 12)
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

enum WorktreeBadge {
    static func color(_ v: WorktreeVerdict) -> Color {
        let tone = WorktreeText.tone(v)
        return tone == .normal ? .secondary : StatusColor.color(tone)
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
            if let r = d.regenerable { Text(r).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle) }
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
                    Text(WorktreeText.state(node, mainBranch: mainBranch, group: false)).font(.system(size: 11, weight: .medium))
                        .foregroundStyle(WorktreeBadge.color(node.verdict)).lineLimit(2)
                    if node.groupVerdict != node.verdict {
                        Text(WorktreeText.reason(node, mainBranch: mainBranch)).font(.system(size: 11))
                            .foregroundStyle(WorktreeBadge.color(node.groupVerdict)).lineLimit(2)
                    }
                }
                .layoutPriority(1)
                Spacer(minLength: 8)
            }
            if open { WorktreeNodeDetail(node: node, mainBranch: mainBranch, openChildren: initiallyOpen).padding(.leading, 22) }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.035)))
        .help(node.path)
    }
}
