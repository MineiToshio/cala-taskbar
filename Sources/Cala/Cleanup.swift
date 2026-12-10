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
        return records.filter { !scannedRepos.contains($0.repo) || listed.contains($0.path) || $0.date >= scanStarted }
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
                // Only its dependencies and caches are freed now; the rest still takes space in the Trash.
                out.append((.delete, calendarText("Move copy to the Trash", "Mover copia a la Papelera")
                            + (row.regenerable.isEmpty ? "" : size(row.emptyBytes))))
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
        case .laneConfig: return calendarText("port settings", "ajuste de puertos")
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
            var counts: [String] = []
            let lane = node.changes.filter { $0.kind == .laneConfig }.count
            let same = node.changes.filter { $0.kind == .identicalToCommitted }.count
            let gen = node.changes.filter { $0.kind == .generated }.count
            if lane > 0 { counts.append(calendarText("\(lane) port setting\(lane == 1 ? "" : "s")", "\(lane) ajuste\(lane == 1 ? "" : "s") de puertos")) }
            if same > 0 { counts.append(calendarText("\(same) same as a commit", "\(same) igual\(same == 1 ? "" : "es") que en un commit")) }
            if gen > 0 { counts.append(calendarText("\(gen) that regenerate\(gen == 1 ? "s" : "")", "\(gen) que se regenera\(gen == 1 ? "" : "n")")) }
            return counts.joined(separator: " · ")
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
    /// Copies with unsaved work: their dependencies and caches are emptied, then the folder goes to the Trash.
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
    /// of copies emptied or moved to the Trash (a copy in the Trash still takes its space until the Trash is emptied).
    var roots: [String] {
        WorktreeSizing.union(delete.map(\.id) + (empty + trash).flatMap { $0.regenerable.map(\.path) })
    }

    func estimatedBytes(_ estimate: ([String]) -> Int64 = WorktreeSizing.estimate) -> Int64 {
        let r = roots
        return r.isEmpty ? 0 : estimate(r)
    }

    /// The dialog's groups, each with its heading; `others` (caches, the Trash) come last. The copies that go to the
    /// Trash are always listed in full; the other groups are cut after `limit` items with "…and N more".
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
            out += trash.map { r in item(r, r.regenerable.isEmpty ? nil : r.emptyBytes) + " — " + WorktreeText.state(r.node, mainBranch: r.mainBranch) }
        }
        if !others.isEmpty {
            out.append(calendarText("Also emptied:", "También se vacía:"))
            out += capped(others.map { "• " + $0 })
        }
        return out
    }

    /// Notes after the list.
    func notes() -> [String] {
        var lines: [String] = []
        if !empty.isEmpty || trash.contains(where: { !$0.regenerable.isEmpty }) {
            lines.append(calendarText("Dependencies are installed again when you or the agent run the project again; it can take a few minutes and needs internet.",
                                      "Las dependencias se reinstalan cuando tú o el agente volváis a ejecutar el proyecto; puede tardar unos minutos y necesita internet."))
        }
        if !trash.isEmpty {
            lines.append(calendarText("A copy in the Trash keeps taking space until you empty the Trash.",
                                      "Una copia en la Papelera sigue ocupando espacio hasta que vacíes la Papelera."))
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
                let dest = try trash(path)
                count += 1
                try? WorktreeTrashLog.add(WorktreeTrashRecord(path: path, repo: row.repoRoot, trashPath: dest, date: Date()), to: trashLog)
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

    /// Working folders and open files of this user's running processes (one `lsof` call), except Cala's own and those
    /// of the processes it started (git during a scan, lsof itself). nil when they could not be read: then every
    /// worktree counts as in use (`WorktreeInventory.assumeBusy`), so nothing is offered on a guess. lsof runs with a
    /// UTF-8 locale; whatever it still escapes (`\xNN`, `\\`) is decoded by `parseLsof`.
    static func busyPaths(excludingDescendantsOf root: pid_t? = getpid()) -> [String]? {
        let p = Process(), o = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        p.arguments = ["-w", "-u", String(getuid()), "-FpRn"]
        var env = ProcessInfo.processInfo.environment
        env["LC_ALL"] = "en_US.UTF-8"
        p.environment = env
        p.standardOutput = o; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        // lsof can stall on an unreachable network volume; a stuck scan must not block the window forever.
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: killer)
        let data = o.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit(); killer.cancel()
        guard p.terminationReason == .exit, p.terminationStatus == 0 || !data.isEmpty else { return nil }
        return parseLsof(data, excludingDescendantsOf: root)
    }

    /// The paths of `lsof -FpRn` output ("n/…" lines), once each, decoded. Sockets, pipes and the like are not paths.
    /// `root`: that process and every process below it (by the "R" parent field) are left out.
    static func parseLsof(_ data: Data, excludingDescendantsOf root: pid_t? = nil) -> [String] {
        var parent: [pid_t: pid_t] = [:]
        var byPid: [(pid: pid_t, path: String)] = []
        var pid: pid_t = 0
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard let field = line.first else { continue }
            let value = line.dropFirst()
            switch field {
            case UInt8(ascii: "p"): pid = pid_t(String(decoding: value, as: UTF8.self)) ?? 0
            case UInt8(ascii: "R"): parent[pid] = pid_t(String(decoding: value, as: UTF8.self)) ?? 0
            case UInt8(ascii: "n") where value.first == UInt8(ascii: "/"):
                var path = decodeLsofName(value)
                if path.hasSuffix(" (deleted)") { path = String(path.dropLast(10)) }
                byPid.append((pid, path))
            default: break
            }
        }
        var excluded = Set<pid_t>()
        if let root {
            excluded.insert(root)
            var grew = true
            while grew {
                grew = false
                for (child, p) in parent where !excluded.contains(child) && excluded.contains(p) { excluded.insert(child); grew = true }
            }
        }
        var seen = Set<String>(), out: [String] = []
        for (p, path) in byPid where !excluded.contains(p) {
            if seen.insert(path).inserted { out.append(path) }
        }
        return out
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
    @Published var worktrees: [WorktreeRow] = [] { didSet { refreshSelectionSize() } }
    @Published var repoProblems: [WorktreeRepoProblem] = []
    @Published var orphans: [WorktreeOrphanEntry] = []
    /// lsof could not be read on the last scan: every worktree counts as in use.
    @Published var busyUnknown = false
    @Published var caches: [CacheItem] = []
    @Published private(set) var scanningWorktrees = false
    @Published private var scanningCaches = false
    @Published var working = false
    /// Caches and the Trash that are ticked.
    @Published var selected = Set<String>()
    /// What to do with each copy (missing means nothing).
    @Published var actions: [String: WorktreeAction] = [:] { didSet { refreshSelectionSize() } }
    /// Estimated bytes the chosen copies free together; nil while being measured.
    @Published private(set) var worktreeSelectionBytes: Int64? = 0
    @Published var message = ""
    /// nil until checked: counting the Trash goes through Finder, which makes macOS ask for permission once.
    @Published var trashCount: Int?
    @Published var trashDenied = false
    @Published var trashChecking = false
    /// Bundle IDs of running apps that block a cache (a browser must be closed before its cache is emptied).
    @Published var running = Set<String>()
    private var hasScannedWorktrees = false
    private var worktreeScanID = 0
    private var selectionSizeID = 0
    private var cacheScan: ModuleCancellation?
    static let trashID = "__trash"

    var scanning: Bool { scanningWorktrees || scanningCaches }
    var canRescan: Bool { !working && !scanningWorktrees && !trashChecking }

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
        message = ""; selected = []; actions = [:]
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
        worktreeScanID += 1
        let id = worktreeScanID
        DispatchQueue.global(qos: .utility).async {
            self.scanRepos(Cleanup.repositories(extra: extra), id: id) {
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
        DispatchQueue.global(qos: .utility).async {
            self.scanRepos(repos.sorted(), id: id, replacing: repos) {
                self.scanningWorktrees = false
                done()
            }
        }
    }

    /// Off-main: one core scan per repository, at most 4 at a time, rows published as each repository finishes.
    /// Then the sizes of each copy: deleting it, and emptying its dependency and cache folders.
    private func scanRepos(_ repos: [String], id: Int, replacing: Set<String> = [], done: @escaping () -> Void) {
        let started = Date()
        let busy = Cleanup.busyPaths()
        let logURL = WorktreeRemoval.trashLogURL
        let trashed = WorktreeTrashLog.load(logURL)
        DispatchQueue.main.async {
            guard self.worktreeScanID == id else { return }
            self.busyUnknown = busy == nil
            self.apply { $0.removeRepos(replacing) }
        }
        let group = DispatchGroup(), limit = DispatchSemaphore(value: 4), lock = NSLock()
        var found = WorktreeInventory()
        for repo in repos {
            limit.wait(); group.enter()
            DispatchQueue.global(qos: .utility).async {
                defer { limit.signal(); group.leave() }
                var part = WorktreeInventory()
                part.add(WorktreeCleanupCore.scan(repoRoot: repo, busyDirs: busy), busyKnown: busy != nil, trashed: trashed)
                lock.lock(); found.rows += part.rows; found.orphans += part.orphans; found.problems += part.problems; lock.unlock()
                DispatchQueue.main.async {
                    guard self.worktreeScanID == id else { return }
                    self.apply { inv in
                        inv.rows += part.rows; inv.problems += part.problems; inv.orphans += part.orphans
                    }
                }
            }
        }
        group.wait()
        // Forget copies whose entry git no longer lists (cleaned, or put back from the Trash).
        let scanned = Set(repos).subtracting(found.problems.map(\.repoRoot))
        try? WorktreeTrashLog.update(logURL) {
            $0 = WorktreeInventory.liveTrashRecords($0, scannedRepos: scanned, orphans: found.orphans, scanStarted: started)
        }
        for row in found.rows.sorted(by: { $0.id < $1.id }) {
            let deleteBytes = WorktreeSizing.estimate([row.id])
            let dirs = row.regenerable.map(\.path)
            let emptyBytes = dirs.isEmpty ? 0 : WorktreeSizing.estimate(dirs)
            DispatchQueue.main.async {
                guard self.worktreeScanID == id, let i = self.worktrees.firstIndex(where: { $0.id == row.id }) else { return }
                self.worktrees[i].deleteBytes = deleteBytes
                self.worktrees[i].emptyBytes = emptyBytes
            }
        }
        DispatchQueue.main.async {
            guard self.worktreeScanID == id else { return }
            // A choice that is no longer allowed (the copy changed or went away) is dropped.
            self.actions = self.actions.filter { id, a in self.worktrees.contains { $0.id == id && $0.allows(a) } }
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

    var worktreePlan: WorktreePlan { WorktreePlan.make(worktrees, actions: actions) }
    var selectedCaches: [CacheItem] { caches.filter { selected.contains($0.id) && !blocked($0) } }

    /// The chosen copies' total, measured together (what several copies share counts once), off the main thread.
    private func refreshSelectionSize() {
        selectionSizeID += 1
        let token = selectionSizeID
        let plan = worktreePlan
        guard !plan.roots.isEmpty else { worktreeSelectionBytes = 0; return }
        worktreeSelectionBytes = nil
        let estimate = WorktreeSizing.estimate
        DispatchQueue.global(qos: .userInitiated).async {
            let bytes = plan.estimatedBytes(estimate)
            DispatchQueue.main.async {
                guard self.selectionSizeID == token else { return }
                self.worktreeSelectionBytes = bytes
            }
        }
    }

    var selectedBytes: Int64 { (worktreeSelectionBytes ?? 0) + selectedCaches.reduce(0) { $0 + ($1.bytes ?? 0) } }

    /// Every chosen copy and cache has its size (a missing size is not shown as 0 KB).
    var selectionMeasured: Bool { worktreeSelectionBytes != nil && selectedCaches.allSatisfy { $0.bytes != nil } }

    /// Sets what to do with one copy; an action the copy does not allow is ignored.
    func setAction(_ id: String, _ action: WorktreeAction) {
        guard let row = worktrees.first(where: { $0.id == id }), row.allows(action) else { return }
        actions[id] = action == .none ? nil : action
    }

    /// "Mark the ones that can be deleted": every copy whose deletion loses nothing, except the ones someone worked
    /// in during the last 24 hours (they can still be chosen by hand).
    func markDeletable(now: Date = Date()) {
        var a = actions
        for r in worktrees where r.verdict.removable && !r.isActive(now: now) { a[r.id] = .delete }
        actions = a
    }

    /// "Also mark dependencies and caches": every copy still without a choice that can be emptied, except the ones
    /// someone worked in during the last 24 hours.
    func markEmptiable(now: Date = Date()) {
        var a = actions
        for r in worktrees where a[r.id] == nil && r.canEmpty && !r.isActive(now: now) { a[r.id] = .empty }
        actions = a
    }

    /// Asks first, then cleans one orphan entry.
    func confirmPrune(_ o: WorktreeOrphanEntry) {
        guard !working, !o.entry.onUnmountedVolume, !o.inTrash else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = calendarText("Clean the record of \((o.entry.path as NSString).lastPathComponent)?",
                                         "¿Limpiar el registro de \((o.entry.path as NSString).lastPathComponent)?")
        alert.informativeText = Self.pruneLines(o).joined(separator: "\n")
        // Cancel is the default button (Return); cleaning takes a deliberate click.
        let cancel = alert.addButton(withTitle: calendarText("Cancel", "Cancelar"))
        cancel.keyEquivalent = "\r"
        let clean = alert.addButton(withTitle: calendarText("Clean", "Limpiar"))
        clean.keyEquivalent = ""
        clean.hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        prune([o])
    }

    /// The text of the "clean this record?" dialog.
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

    /// Cleans only the given orphan entries, each checked again by the core; then rescans their repositories.
    func prune(_ entries: [WorktreeOrphanEntry]) {
        let entries = entries.filter { !$0.entry.onUnmountedVolume && !$0.inTrash }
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
                self.message = problems.isEmpty ? calendarText("Records cleaned.", "Registros limpiados.") : problems.prefix(5).joined(separator: "\n")
                self.rescan(repos: Set(entries.map(\.repoRoot))) {}
            }
        }
    }

    /// The confirmation's title for what is chosen. `total` nil: still being measured.
    static func confirmationTitle(copies: Bool, caches: Bool, trash: Bool, total: Int64?) -> String {
        if !copies && !caches { return tx("Empty the Trash?", "¿Vaciar la Papelera?") }
        if let total, total > 0 {
            return tx("Free up ≈ \(diskBytes(total))\(trash ? " and empty the Trash" : "")?",
                      "¿Liberar ≈ \(diskBytes(total))\(trash ? " y vaciar la Papelera" : "")?")
        }
        return tx("Free up space\(trash ? " and empty the Trash" : "")?", "¿Liberar espacio\(trash ? " y vaciar la Papelera" : "")?")
    }

    /// Asks for confirmation (nothing is deleted before), then runs the choices in the background.
    func removeSelected() {
        let plan = worktreePlan, cs = selectedCaches, trash = trashSelected
        // Not while a scan runs: what it is about to show may differ from what was chosen.
        guard !plan.isEmpty || !cs.isEmpty || trash, !working, !scanningWorktrees else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = Self.confirmationTitle(copies: !plan.isEmpty, caches: !cs.isEmpty, trash: trash,
                                                   total: selectionMeasured ? selectedBytes : nil)
        func size(_ bytes: Int64?) -> String { bytes.map(diskBytes) ?? tx("size still being measured", "tamaño aún sin medir") }
        let others = cs.map { $0.name + " (" + size($0.bytes) + ")" }
            + (trash ? [calendarText("Trash (\(trashCount ?? 0) items)", "Papelera (\(trashCount ?? 0) elementos)")] : [])
        var lines = plan.confirmationLines(others: others)
        lines.append("")
        lines += plan.notes()
        if trash { lines.append(calendarText("Everything in the Trash is deleted for good.", "Todo lo que hay en la Papelera se borra para siempre.")) }
        if !cs.isEmpty { lines.append(calendarText("Caches are rebuilt automatically when needed.", "Las cachés se reconstruyen solas cuando hacen falta.")) }
        alert.informativeText = lines.joined(separator: "\n")
        // Cancel is the default button (Return); freeing space takes a deliberate click.
        let cancel = alert.addButton(withTitle: calendarText("Cancel", "Cancelar"))
        cancel.keyEquivalent = "\r"
        let go = alert.addButton(withTitle: calendarText("Free Up Space", "Liberar espacio"))
        go.keyEquivalent = ""
        go.hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        working = true; message = ""
        if !cs.isEmpty {
            cacheScan?.cancel()
            cacheScan = nil
            scanningCaches = false
        }
        let before = DiskInfo.read()?.available ?? 0
        DispatchQueue.global(qos: .utility).async {
            var problems: [String] = []
            var outcome = WorktreeRemoval.Outcome()
            if !plan.isEmpty {
                outcome = WorktreeRemoval.run(plan, busy: { Cleanup.busyPaths() })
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
                self.actions = [:]
                let removed = Set(outcome.removed)
                if !removed.isEmpty { self.worktrees.removeAll { removed.contains($0.id) } }
                let freed = max(0, (DiskInfo.read()?.available ?? 0) - before)
                self.message = Self.doneMessage(freed: freed, trashed: outcome.trashed)
                    + (problems.isEmpty ? "" : "\n" + problems.prefix(5).joined(separator: "\n"))
                log("cleanup: removed \(removed.count) worktrees, trashed \(outcome.trashed), emptied \(outcome.emptied.count), tried \(cs.count) caches, \(problems.count) problems")
                self.rescan(repos: Set(plan.rows.map(\.repoRoot))) {}
                self.scan(.afterRemoval(caches: !cs.isEmpty, trash: trash))
                let disk = DiskService.shared
                disk.invalidateMeasurements()
                disk.refresh(extra: ConfigStore.shared.config.diskFolders)
            }
        }
    }

    /// "Done: X freed. N copies are in the Trash."
    static func doneMessage(freed: Int64, trashed: Int) -> String {
        var text = calendarText("Done: \(diskBytes(freed)) freed.", "Listo: liberados \(diskBytes(freed)).")
        if trashed > 0 {
            text += " " + calendarText("\(trashed) cop\(trashed == 1 ? "y is" : "ies are") in the Trash.",
                                       "\(trashed) copia\(trashed == 1 ? " está" : "s están") en la Papelera.")
        }
        return text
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
                                        calendarText("A copy with unsaved work is never deleted: it goes to the Trash. Protected copies, copies in use and copies with another project inside are left alone. Branches are never deleted.", "Una copia con trabajo sin guardar nunca se borra: va a la Papelera. Las protegidas, las que están en uso y las que tienen otro proyecto dentro no se tocan. Las ramas nunca se borran."))
                                explain("arrow.triangle.2.circlepath", calendarText("Caches come back by themselves.", "Las cachés vuelven solas."),
                                        calendarText("They are just downloads and build leftovers; the apps recreate them when needed.", "Son solo descargas y restos de compilación; las apps las recrean cuando hacen falta."))
                            }
                            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    SectionTitle(text: calendarText("Agents' working copies", "Copias de trabajo de agentes"))
                    Text(calendarText("Claude Code, Codex and other agents make a copy of the project to work in parallel. Here you see how much each one takes and what can go without losing work.",
                                      "Claude Code, Codex y otros agentes crean una copia del proyecto para trabajar en paralelo. Aquí ves cuánto ocupa cada una y qué se puede quitar sin perder trabajo."))
                        .font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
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
                        Text(calendarText("Git still remembers these copies but their folder is gone. Cleaning removes only git's note about them; nothing else is touched. A copy Cala moved to the Trash shows “In the Trash” and keeps its branch reserved: put it back from the Trash and it works again above; once you empty the Trash, “Clean” frees the branch.",
                                          "Git aún recuerda estas copias pero su carpeta ya no existe. Limpiar quita solo la nota que guarda git; no se toca nada más. Una copia que Cala movió a la Papelera dice «En la Papelera» y mantiene su rama reservada: si la recuperas desde la Papelera, vuelve a funcionar arriba; cuando vacíes la Papelera, «Limpiar» libera la rama."))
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
                Button(model.selectionMeasured && model.selectedBytes > 0
                       ? tx("Review and free up ≈ \(diskBytes(model.selectedBytes))…", "Revisar y liberar ≈ \(diskBytes(model.selectedBytes))…")
                       : tx("Review and free up space…", "Revisar y liberar espacio…")) { model.removeSelected() }
                    .buttonStyle(.prominentPointer)
                    .disabled(model.working || model.scanningWorktrees || (model.worktreePlan.isEmpty && model.selectedCaches.isEmpty && !model.trashSelected))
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
            .disabled(model.working || model.worktrees.isEmpty)
            Text(calendarText("Copies someone worked in during the last 24 hours are not marked; you can still choose them by hand. Branches are never deleted.",
                              "Las copias en las que alguien trabajó en las últimas 24 horas no se marcan; puedes elegirlas a mano. Las ramas nunca se borran."))
                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !model.worktreePlan.isEmpty {
                Text(calendarText("Chosen copies: ", "Copias elegidas: ")
                     + (model.worktreeSelectionBytes.map { calendarText("≈ \(diskBytes($0)) freed", "se liberan ≈ \(diskBytes($0))") }
                        ?? calendarText("size still being measured", "tamaño aún sin medir")))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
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
                         enabled: !model.working,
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
