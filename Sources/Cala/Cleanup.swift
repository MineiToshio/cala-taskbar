import SwiftUI
import AppKit
import CoreServices
import Darwin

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
/// verdict is the group's: the worst of the worktree and everything inside it, so the detail can explain which copy needs attention.
struct WorktreeRow: Identifiable, Equatable {
    var id: String { node.path }
    let repoRoot: String
    let mainBranch: String
    var node: WorktreeNode
    /// Size of the physical copy, including nested worktrees.
    var agentManaged = false
    var deleteBytes: Int64?
    var checkingState = false
    var measuringSize = false
    /// Estimated bytes freed by emptying its dependency and cache folders.
    var emptyBytes: Int64?
    var repoName: String { (repoRoot as NSString).lastPathComponent }
    var name: String { node.name }
    var verdict: WorktreeVerdict {
        // A detailed Git audit also lists ignored files for recovery. They stay in the physical copy.
        if agentManaged, node.children.isEmpty, node.orphanCommits == 0, !node.changes.isEmpty,
           node.groupVerdict == .unique, node.changes.allSatisfy({ $0.status == "!!" }) {
            return node.inMain ? .cleanMerged : .clean
        }
        return node.groupVerdict
    }
    var nodes: [WorktreeNode] { [node] + WorktreeCleanupCore.descendants(node) }
    /// Dependency and cache folders of the whole group.
    var regenerable: [WorktreeRegenerableDir] { nodes.flatMap(\.regenerable) }
    var lastActivity: Date? { nodes.compactMap(\.lastActivity).max() }
    var lastCommit: Date? { node.lastCommit }

    /// Recent worktrees start unchecked and remain available for manual selection when finished.
    func isActive(now: Date = Date()) -> Bool {
        lastActivity.map { now.timeIntervalSince($0) <= WorktreeSizing.activeWindow } ?? false
    }
    var canDelete: Bool { node.children.isEmpty && (verdict.removable || verdict.hasUniqueWork) }
    /// Emptying is offered only when it frees at least `WorktreeSizing.emptyThreshold`.
    var canEmpty: Bool {
        node.children.isEmpty && verdict.allowsEmptying && !regenerable.isEmpty && (emptyBytes ?? 0) >= WorktreeSizing.emptyThreshold
    }

    func allows(_ action: WorktreeAction) -> Bool {
        switch action {
        case .none: return true
        case .empty: return canEmpty
        case .delete: return canDelete
        }
    }

    /// Includes individually reviewable copies. Selection still requires the pinned physical inventory.
    var finishedForCleanup: Bool { isFinishedCandidate && node.trashInventory != nil }

    private var isFinishedCandidate: Bool {
        canDelete && node.identity != nil && lastActivity != nil && id != repoRoot
    }

    var blockedReason: String? {
        if verdict == .busy || verdict == .locked { return tx("In use", "En uso ahora") }
        if !checkingState && !finishedForCleanup { return tx("Could not verify", "No se pudo verificar") }
        return nil
    }

    var warning: String? {
        guard finishedForCleanup else { return nil }
        if node.changes.contains(where: { $0.status != "!!" }) {
            return tx("Unsaved changes", "Cambios sin guardar")
        }
        if verdict != .cleanMerged {
            return tx("Not merged into " + mainBranch, "Sin integrar en " + mainBranch)
        }
        return isActive() ? tx("Recently used", "Usado hace poco") : nil
    }

    func pinInventory(isCancelled: () -> Bool) -> WorktreeRow {
        var row = self
        if isFinishedCandidate, let identity = node.identity, WorktreeDirectoryID.read(id) == identity,
           let inventory = WorktreeCleanupCore.trashInventory(id, linkedWorktree: true, isCancelled: isCancelled),
           WorktreeDirectoryID.read(id) == identity {
            row.node.trashInventory = inventory
        }
        return row
    }

    func preselectedForCleanup(now: Date = Date()) -> Bool {
        agentManaged && finishedForCleanup && verdict == .cleanMerged && !isActive(now: now)
    }

    var cleanupState: String {
        blockedReason ?? warning ?? tx("Finished", "Terminado")
    }

    /// Callers only pass entries from git worktree list after dropping its primary checkout.
    static func isAgentCopy(_ path: String, repo: String, codexHome _: String) -> Bool {
        path.hasPrefix("/") && path != repo && !repo.hasPrefix(path + "/")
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
    /// The registered folder has since left the Trash.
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
                "Folders kept after an interrupted cleanup: ",
                "Carpetas conservadas tras una limpieza interrumpida: ")
                + scan.stagingLeft.joined(separator: "; ")))
        }
    }

    /// Rows originate in git's registered linked checkouts. Exclude the main
    /// checkout and query each candidate separately, including when a sibling is inaccessible.
    func agentCopies(codexHome: String, context: CleanupContext) -> [WorktreeRow] {
        rows.flatMap { row in
            row.nodes.compactMap { node -> WorktreeRow? in
                guard !context.isCancelled(),
                      WorktreeRow.isAgentCopy(node.path, repo: row.repoRoot, codexHome: codexHome),
                      context.sameVolumeAsHome(node.path) else { return nil }
                let usage = context.busyPaths(for: node.path)
                let idle = usage.map { paths in !paths.contains { CacheSourceSupport.contains($0, in: node.path) } } ?? false
                return WorktreeRow(repoRoot: row.repoRoot, mainBranch: row.mainBranch,
                                   node: idle ? node : Self.assumeBusy(node), agentManaged: true)
            }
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

/// What the user chose, checked against the rules: blocked rows and actions a row does not allow never get in.
struct WorktreePlan: Equatable {
    /// Whole checkouts moved to the Trash.
    var trash: [WorktreeRow] = []
    /// Copies whose dependency and cache folders are emptied; the copy, its code and its changes stay.
    var empty: [WorktreeRow] = []

    static func make(_ rows: [WorktreeRow], actions: [String: WorktreeAction]) -> WorktreePlan {
        var plan = WorktreePlan()
        for r in rows {
            let a = actions[r.id] ?? .none
            guard a != .none, r.allows(a) else { continue }
            if a == .empty { plan.empty.append(r) }
            else { plan.trash.append(r) }
        }
        return plan
    }

    var isEmpty: Bool { trash.isEmpty && empty.isEmpty }
    var rows: [WorktreeRow] { trash + empty }
    /// Only emptied folders free space immediately. A copy in the Trash still occupies its space.
    var roots: [String] {
        WorktreeSizing.union(empty.flatMap { $0.regenerable.map(\.path) })
    }

    var affectedRoots: [String] { roots + trash.map(\.id) }

    func estimatedBytes(_ estimate: ([String]) -> Int64 = WorktreeSizing.estimate) -> Int64 {
        let r = roots
        return r.isEmpty ? 0 : estimate(r)
    }


}

/// Runs a confirmed plan. No UI: the window asks first, then runs this off the main thread.
enum WorktreeRemoval {
    struct Outcome: Equatable {
        var removed: [String] = []
        var emptied: [String] = []
        /// Copies moved to the Trash.
        var trashed = 0
        var trashedBytes: Int64 = 0
        var recoveryLocations: [String] = []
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
    static func run(_ plan: WorktreePlan, busy: @escaping () -> [String]?, trash: @escaping (String) throws -> String? = moveToTrash,
                    trashLog: URL = trashLogURL, finishedOnly: Bool = false) -> Outcome {
        run(plan, usage: { _ in busy() }, trash: trash, trashLog: trashLog, finishedOnly: finishedOnly)
    }

    static func run(_ plan: WorktreePlan, usage: @escaping (String) -> [String]?,
                    trash: @escaping (String) throws -> String? = moveToTrash,
                    trashLog: URL = trashLogURL, finishedOnly: Bool = false) -> Outcome {
        var out = Outcome()
        let unavailable = tx("The worktree is in use or unavailable.", "El worktree está en uso o no está disponible.")
        for row in plan.trash {
            let path = row.id
            guard let busyDirs = usage(path) else { out.problems.append(unavailable); continue }
            if finishedOnly && !row.finishedForCleanup { continue }
            var intent: WorktreeTrashRecord?
            var destination: String?
            var bytes: Int64 = 0
            let prepare = {
                bytes = DiskEstimate.reclaimable(roots: [path])
                if finishedOnly {
                    guard let latest = usage(path), !latest.contains(where: { CacheSourceSupport.contains($0, in: path) }),
                          CleanupFS.sameVolumeAsHome(path, home: FileManager.default.homeDirectoryForCurrentUser.path) else {
                        throw WorktreeCleanupError(message: unavailable)
                    }
                }
                guard let identity = row.node.identity, WorktreeDirectoryID.read(path) == identity else {
                    throw WorktreeCleanupError(message: tx("The copy changed.", "La copia cambió."))
                }
                let record = try WorktreeTrashLog.begin(path: path, repo: row.repoRoot, log: trashLog)
                intent = record
                guard record.identity == identity else {
                    throw WorktreeCleanupError(message: tx("The copy changed.", "La copia cambió."))
                }
            }
            let problem = WorktreeCleanupCore.remove(row.node, repoRoot: row.repoRoot, trash: {
                destination = try trash($0)
                return destination
            }, busyDirs: busyDirs, finishedOnly: finishedOnly, beforeMove: prepare,
               warnings: { out.problems.append(CleanupText.worktreeProblem($0)) })
            if var record = intent {
                record.trashPath = destination
                do {
                    try WorktreeTrashLog.update(trashLog) { records in
                        records.removeAll { $0.path == path && $0.identity == record.identity }
                        if WorktreeDirectoryID.read(path) != record.identity {
                            records.append(WorktreeTrashLog.reconciled(record))
                        }
                    }
                } catch { out.problems.append(tx("Could not update Cala’s Trash record.", "No se pudo actualizar el registro de la Papelera de Cala.")) }
            }
            if let problem {
                if let destination, FileManager.default.fileExists(atPath: destination) { out.recoveryLocations.append(destination) }
                out.problems.append(CleanupText.worktreeProblem(problem))
            } else {
                out.removed.append(path)
                out.trashed += 1
                out.trashedBytes += bytes
            }
        }
        for row in plan.empty {
            guard let busyDirs = usage(row.id) else { out.problems.append(unavailable); continue }
            let r = WorktreeCleanupCore.emptyRegenerable(row.node, repoRoot: row.repoRoot, busyDirs: busyDirs)
            out.problems += r.problems.map(CleanupText.worktreeProblem)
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

    /// Query only the selected inode or directory tree. The probe descriptor must
    /// appear in lsof's answer before an otherwise empty result can establish disuse.
    static func busyPaths(for path: String) -> [String]? {
        CleanupTiming.measure("lsof") { queryBusyPaths(for: path) }
    }

    private static func queryBusyPaths(for path: String) -> [String]? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { return nil }
        let arguments: [String]
        switch info.st_mode & S_IFMT {
        case S_IFDIR: arguments = ["+D", path]
        case S_IFREG: arguments = [path]
        default: return nil
        }
        let result = WorktreeGit.runProcess("/usr/sbin/lsof", ["-nP", "-Fpf"] + arguments, cwd: "/",
                                            env: ["LC_ALL": "C", "PATH": "/usr/bin:/bin"], timeout: 20)
        guard result.status == 0, result.err.isEmpty, result.out.last == 10,
              let fields = String(data: result.out, encoding: .utf8) else { return nil }
        var process: pid_t?
        var sawProbe = false
        var inUse = false
        for field in fields.split(separator: "\n") {
            switch field.first {
            case "p":
                guard let id = pid_t(field.dropFirst()), id > 0 else { return nil }
                process = id
            case "f":
                guard let process, field.count > 1 else { return nil }
                if process == getpid(), Int32(field.dropFirst()) == fd { sawProbe = true }
                else { inUse = true }
            default: return nil
            }
        }
        guard sawProbe, CleanupFS.Identity.read(path) == CleanupFS.Identity(info) else { return nil }
        return inUse ? [path] : []
    }

}

// MARK: - View model

/// Measures worktree sizes without changing their git classification.
struct WorktreeMeasurementSource: CleanupSource {
    let id: CleanupSourceID = .worktrees

    func discover(_ ctx: CleanupContext) -> [CleanupRow] { [] }

    func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? {
        CacheSourceSupport.measure(row, ctx)
    }

    func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult {
        .init(rowID: row.id, done: false)
    }
}

enum CleanupGroupSelection: Equatable {
    case off, mixed, on
}

enum CleanupOfferGroup: CaseIterable, Hashable {
    case browsers, builds, downloads, projects

    static let minimumBytes: Int64 = 100_000_000

    func includes(_ row: CleanupRow) -> Bool {
        switch self {
        case .browsers: return row.source == .browsers
        case .builds: return row.source == .xcode || row.id == "toolCaches:go-build"
        case .downloads: return row.source == .docker || (row.source == .toolCaches && row.id != "toolCaches:go-build")
        case .projects: return row.source == .projects && row.projectName != nil && row.movesToTrash
        }
    }

    var startsChecked: Bool { self == .browsers || self == .builds }
}

enum CleanupWindowText {
    static var calculating: String { tx("Calculating…", "Calculando…") }
    static var conversations: String { tx("Claude Code and Codex conversations", "Conversaciones de Claude Code y Codex") }
    static var builds: String { tx("Files Xcode recreates", "Archivos que Xcode vuelve a crear") }
    static var downloads: String { tx("Downloads saved by your tools", "Descargas guardadas por tus herramientas") }
    static var projects: String { tx("Downloads from your projects", "Descargas de tus proyectos") }
    static var searchProjects: String { tx("Search for projects in another folder…", "Buscar proyectos en otra carpeta…") }
    static var recoverWorktree: String { tx("Recover a worktree…", "Recuperar un worktree…") }
    static var move: String { tx("Move to Trash", "Mover a la Papelera") }
    static var done: String { tx("Done", "Listo") }

    static func buildTitle(_ rows: [CleanupRow]) -> String {
        guard rows.contains(where: { $0.source == .toolCaches }) else { return builds }
        if rows.contains(where: { $0.source == .xcode }) {
            return tx("Files Xcode and other tools recreate", "Archivos que Xcode y otras herramientas vuelven a crear")
        }
        return tx("Files your tools recreate", "Archivos que tus herramientas vuelven a crear")
    }

    static func browserTitle(_ rows: [CleanupRow]) -> String {
        let names = rows.map(\.title)
        let first = Array(names.prefix(3))
        let list: String
        if names.count > first.count {
            let shown = first.joined(separator: ", ")
            list = tx("\(shown) and others", "\(shown) y otros")
        } else {
            list = joined(first)
        }
        return tx("Temporary files from \(list)", "Archivos temporales de \(list)")
    }

    static func joined(_ titles: [String]) -> String {
        guard let last = titles.last, titles.count > 1 else { return titles.first ?? "" }
        let beginning = titles.dropLast().joined(separator: ", ")
        return tx("\(beginning) and \(last)", "\(beginning) y \(last)")
    }

    static func age(_ date: Date, now: Date = Date()) -> String {
        let days = Int(max(0, now.timeIntervalSince(date)) / 86_400)
        switch days {
        case 0: return tx("today", "hoy")
        case 1: return tx("1 day ago", "hace 1 día")
        default: return tx("\(days) days ago", "hace \(days) días")
        }
    }

    static func projects(count: Int) -> String {
        if count == 1 { return tx("Downloads from 1 project unused for a month", "Descargas de 1 proyecto sin usar hace un mes") }
        return tx("Downloads from \(count) projects unused for a month", "Descargas de \(count) proyectos sin usar hace un mes")
    }

    static func projectAge(_ date: Date) -> String {
        if Date().timeIntervalSince(date) < 86_400 {
            return tx("Opened today", "Abierto hoy")
        }
        let relative = age(date)
        return tx("Opened \(relative)", "Sin abrir \(relative)")
    }
}


struct CleanupSummary: Equatable {
    var freed: Int64
    var trashed: Int64
    var hasPermanent: Bool
    var hasTrash: Bool
    var estimatedFreed: Int64 = 0
    var isProvisional = false

    var title: String {
        if isProvisional { return progressTitle }
        if freed == 0, estimatedFreed > 0 { return tx("Estimated space to free up", "Espacio estimado por liberar") }
        let size = diskBytes(freed)
        return tx("You can free up \(size)", "Puedes liberar \(size)")
    }

    var progressTitle: String {
        if freed == 0, estimatedFreed > 0 { return tx("Estimated space to free up", "Espacio estimado por liberar") }
        let size = diskBytes(freed)
        return tx("You can free up at least \(size)", "Puedes liberar al menos \(size)")
    }

    var estimateLine: String? {
        guard estimatedFreed > 0 else { return nil }
        let size = diskBytes(estimatedFreed)
        return tx("Additional estimated space of \(size)", "Espacio adicional estimado de \(size)")
    }

    var trashLine: String? {
        guard hasTrash else { return nil }
        let size = diskBytes(trashed)
        return tx("· and \(size) more will go to the Trash", "· y \(size) más irán a la Papelera")
    }

    var button: String {
        if !hasPermanent && hasTrash { return CleanupWindowText.move }
        if isProvisional || (freed == 0 && estimatedFreed > 0) { return confirmationButton }
        let size = diskBytes(freed)
        return tx("Free up \(size)", "Liberar \(size)")
    }

    var confirmation: String {
        if !hasPermanent && hasTrash { return tx("Move to Trash?", "¿Mover a la Papelera?") }
        if isProvisional || estimatedFreed > 0 { return tx("Free up space?", "¿Liberar espacio?") }
        let size = diskBytes(freed)
        return tx("Free up \(size)?", "¿Liberar \(size)?")
    }

    var confirmationButton: String {
        hasPermanent ? tx("Free up", "Liberar") : CleanupWindowText.move
    }
}

struct CleanupResult: Identifiable {
    let id = UUID()
    var freed: Int64
    var trashed: Int64
    var openBrowsers: [String]
    var skipped: Int
    var codexWasOpen = false
    var recoveryLocations: [String] = []
    var title: String {
        let size = diskBytes(freed)
        return tx("Done. You freed up \(size).", "Listo. Liberaste \(size).")
    }
    var notes: [String] {
        var lines: [String] = []
        if trashed > 0 {
            let size = diskBytes(trashed)
            lines.append(tx("\(size) stayed in the Trash in case you need them.", "\(size) quedaron en la Papelera por si los necesitas."))
        }
        lines += openBrowsers.map {
            tx("\($0) was open and was left for next time.", "\($0) estaba abierto y se dejó para la próxima vez.")
        }
        lines += recoveryLocations.map { path in
            tx("The folder could not be put back. Look for it at \(path)", "No se pudo devolver la carpeta. Búscala en \(path)")
        }
        if codexWasOpen { lines.append(AgentHistorySource.codexOpenNote) }
        if skipped == 1 {
            lines.append(tx("1 item changed or could not be cleaned up and was skipped.", "1 elemento cambió o no se pudo quitar y se dejó intacto."))
        } else if skipped > 1 {
            lines.append(tx("\(skipped) items changed or could not be cleaned up and were skipped.",
                            "\(skipped) elementos cambiaron o no se pudieron quitar y se dejaron intactos."))
        }
        return lines
    }
}

private final class CleanupProjectLookup: @unchecked Sendable {
    private let ready = DispatchGroup()
    private var projects: [DiscoveredProject] = []

    init(_ discover: @escaping () -> [DiscoveredProject]) {
        ready.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            self.projects = discover()
            self.ready.leave()
        }
    }

    func wait() -> [DiscoveredProject] {
        ready.wait()
        return projects
    }
}

final class CleanupModel: ObservableObject {
    static let shared = CleanupModel()

    @Published var worktrees: [WorktreeRow] = []
    @Published var rows: [CleanupRow] = []
    @Published private(set) var backups: [CalaBackup] = []
    @Published private(set) var trashedCopies: [WorktreeTrashRecord] = []
    @Published private(set) var disk: DiskInfo?
    @Published private(set) var scanningWorktrees = false
    @Published private(set) var scanningRows = false
    @Published private(set) var discoveringConversations = true
    @Published private(set) var reviewing = false
    @Published private(set) var review = CleanupReview(cards: CleanupReview.Place.allCases.map { .init(place: $0, updating: true) })
    @Published var working = false
    @Published var message = ""
    @Published var result: CleanupResult?
    @Published var showRecovery = false
    @Published var selected = Set<String>() {
        didSet { if selected != oldValue { refreshSelectionSize() } }
    }
    @Published var actions: [String: WorktreeAction] = [:] {
        didSet { if actions != oldValue { refreshSelectionSize() } }
    }
    @Published private(set) var selectionBytes: Int64 = 0
    @Published private var estimatingSelection = false
    @Published private var runningApps: [RunningAppInfo] = []
    @Published private(set) var conversationFilter: AgentConversationFilter = .olderThan30Days

    private var scanToken: ModuleCancellation?
    private var reviewToken: ModuleCancellation?
    private var scanContext: CleanupContext?
    private var lastScan: TimeInterval?
    private var selectionRequest = UUID()
    private var previousSelection: [CleanupRow] = []
    private var isWindowOpen = false
    private var isWindowActive = false
    private var isConfirming = false
    private var observers: [NSObjectProtocol] = []
    private var uncheckedGroups = Set<CleanupOfferGroup>()
    private var sourceChoices: [String: (row: CleanupRow, checked: Bool)] = [:]
    private var worktreeChoices: [String: (identity: WorktreeDirectoryID, checked: Bool)] = [:]
    private var checkedConversation = false
    private var approvedConversations: [CleanupRow]?
    private let engine: CleanupEngine

    private let worktreeEngine = CleanupEngine(sources: [WorktreeMeasurementSource()])

    var scanning: Bool { scanningWorktrees || scanningRows }
    var canRescan: Bool { !working && !scanning }
    var calculating: Bool { scanning || reviewing || discoveringConversations || estimatingSelection }
    var canRemove: Bool { !working && !isConfirming && (!worktreePlan.isEmpty || !selectedRows.isEmpty) }

    init(selectionEstimator: CleanupSelectionEstimator = .init()) {
        engine = CleanupEngine(sources: [AppCacheSource(), XcodeSource(), ToolCacheSource(), DockerCleanupSource(),
                                         ProjectSpaceSource(), AgentHistorySource()],
                               cache: .init(selectionEstimator: selectionEstimator))
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.refreshRunning()
            })
        }
    }

    deinit {
        for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    }

    static func currentApps() -> [RunningAppInfo] {
        NSWorkspace.shared.runningApplications.map {
            .init(bundleID: $0.bundleIdentifier, name: $0.localizedName, executableName: $0.executableURL?.lastPathComponent)
        }
    }

    /// AppKit is read on main, including a fresh snapshot immediately before every engine action.
    static func runningAppsOnMain(read: () -> [RunningAppInfo] = currentApps) -> [RunningAppInfo] {
        if Thread.isMainThread { return read() }
        return DispatchQueue.main.sync(execute: read)
    }

    func focus(_ active: Bool) {
        isWindowActive = active
        if active, !isConfirming, result == nil { scan() }
    }

    private func refreshRunning() {
        let apps = Self.currentApps()
        guard apps != runningApps else { return }
        let affected = rows.filter { $0.appBlockReason(apps) != $0.appBlockReason(runningApps) }
        runningApps = apps
        guard isWindowOpen, !affected.isEmpty else { return }
        // Block newly open apps immediately. A rescan verifies still-closed browsers before reselecting.
        selected.subtract(affected.filter { $0.appBlockReason(apps) != nil }.map(\.id))
        refreshSelectionSize()
        if isWindowActive && !isConfirming && !working && result == nil { scan() }
    }

    func appBlockReason(_ row: CleanupRow) -> String? { row.appBlockReason(runningApps) }

    private func isAvailable(_ row: CleanupRow) -> Bool {
        row.isSelectable && row.operation != .none && !row.isMeasuring && row.estimate != nil && appBlockReason(row) == nil
    }

    func canSelect(_ row: CleanupRow) -> Bool {
        canSelect(row, excluding: worktreePlan.affectedRoots)
    }

    private func canSelect(_ row: CleanupRow, excluding roots: [String]) -> Bool {
        isAvailable(row) && !CleanupRules.preparedSelectionRoots(row).contains { CacheSourceSupport.overlaps($0, any: roots) }
    }

    func offers(_ group: CleanupOfferGroup) -> [CleanupRow] {
        let visible = rows.filter { row in
            group.includes(row) && (row.isMeasuring || (row.estimate?.bytes ?? 0) > 0)
                && (group == .browsers || ((row.isMeasuring || row.isSelectable) && appBlockReason(row) == nil))
        }
        let total = visible.reduce(0) { $0 + ($1.estimate?.bytes ?? 0) }
        return total >= CleanupOfferGroup.minimumBytes || visible.contains(where: \.isMeasuring) ? visible : []
    }

    var conversation: CleanupRow? {
        rows.first { $0.conversationFilter == conversationFilter }
    }

    var hasConversations: Bool {
        discoveringConversations || rows.contains { $0.conversationFilter != nil && ($0.estimate?.bytes ?? 0) > 0 }
    }

    func chooseConversation(_ filter: AgentConversationFilter) {
        conversationFilter = filter
        approvedConversations = conversation?.conversationItems
        applyConversationSelection()
    }

    func checkConversation(_ checked: Bool) {
        checkedConversation = checked
        approvedConversations = checked ? conversation?.conversationItems : nil
        applyConversationSelection()
    }

    private func applyConversationSelection() {
        var updated = selected.subtracting(rows.filter { $0.conversationFilter != nil }.map(\.id))
        if checkedConversation, let conversation, approvedConversations == conversation.conversationItems,
           canSelect(conversation) { updated.insert(conversation.id) }
        else { checkedConversation = false }
        selected = updated
    }

    func groupSelection(_ group: CleanupOfferGroup) -> CleanupGroupSelection {
        let roots = worktreePlan.affectedRoots
        let available = offers(group).filter { canSelect($0, excluding: roots) }
        let checked = available.filter { selected.contains($0.id) }.count
        if checked == 0 { return .off }
        return checked == available.count ? .on : .mixed
    }

    func setGroupSelected(_ group: CleanupOfferGroup, _ on: Bool) {
        if on { uncheckedGroups.remove(group) } else { uncheckedGroups.insert(group) }
        sourceChoices = sourceChoices.filter { !group.includes($0.value.row) }
        selected.subtract(rows.filter(group.includes).map(\.id))
        if on { setSelected(offers(group), true) }
    }

    func setSelected(_ id: String, _ on: Bool) {
        guard let row = rows.first(where: { $0.id == id }) else { return }
        setSelected([row], on)
    }

    func setSelected(_ offers: [CleanupRow], _ on: Bool) {
        var updated = selected
        for row in offers where canSelect(row) {
            sourceChoices[row.id] = (row, on)
            if on { updated.insert(row.id) } else { updated.remove(row.id) }
        }
        selected = updated
    }

    func setAction(_ id: String, _ action: WorktreeAction) {
        guard let row = worktrees.first(where: { $0.id == id }), row.finishedForCleanup,
              !row.checkingState,
              let identity = row.node.identity, action != .empty else { return }
        worktreeChoices[id] = (identity, action == .delete)
        actions[id] = action == .delete ? .delete : nil
    }

    static func context(config: Config, serverPaths: [String], apps: [RunningAppInfo],
                                ownBundleID: String?, token: ModuleCancellation, benchmark: Bool = false, progressive: Bool = false) -> CleanupContext {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let runner = ToolProcess.live
        var environment = benchmark ? LoginEnvironment(path: (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init),
                               variables: ProcessInfo.processInfo.environment)
            : LoginEnvironment.load(home: home, runner: runner)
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
        let discoverProjects = { ProjectDiscovery.discover(inputs, isCancelled: { token.isCancelled }) }
        let projects = progressive ? [] : discoverProjects()
        let projectTask = progressive ? CleanupProjectLookup(discoverProjects) : nil
        var context = CleanupContext(home: home, environment: environment,
                     tools: ToolLocator(environment: environment, home: home, developerToolsInstalled: WorktreeGit.available),
                     runner: runner, runningApps: apps, ownBundleID: ownBundleID,
                     projects: projects, now: Date(),
                     isCancelled: { token.isCancelled },
                     sameVolumeAsHome: { CleanupFS.sameVolumeAsHome($0, home: home) },
                     refreshRunningApps: { runningAppsOnMain() }, resourceUsage: Cleanup.busyPaths(for:),
                     refreshProjects: { ProjectDiscovery.discover(inputs, isCancelled: { false }) },
                     loadProjects: projectTask.map { task in { task.wait() } })
        context.deferChecks = progressive
        return context
    }

    func scan(force: Bool = false) {
        guard isWindowOpen, !working, !isConfirming, !scanning || force else { return }
        cancelScan()
        scanningRows = true
        scanningWorktrees = true
        let token = ModuleCancellation()
        scanToken = token
        let config = ConfigStore.shared.config
        let serverPaths = MainActor.assumeIsolated { ServersService.shared.servers?.compactMap(\.projectPath) ?? [] }
        let apps = Self.currentApps()
        let ownBundleID = Bundle.main.bundleIdentifier
        runningApps = apps
        discoveringConversations = true
        let now = ProcessInfo.processInfo.systemUptime
        if let lastScan, now - lastScan < CleanupLimits.rescanAfter {
            for index in rows.indices { rows[index].isMeasuring = true }
            for index in worktrees.indices {
                worktrees[index].checkingState = true
                worktrees[index].measuringSize = true
            }
        } else {
            rows = []
            worktrees = []
            review = CleanupReview()
        }
        lastScan = now
        selected = []
        actions = [:]
        scanReview()
        let engine = self.engine
        let worktreeEngine = self.worktreeEngine
        DispatchQueue.global(qos: .userInitiated).async {
            guard !token.isCancelled else { return }
            let disk = DiskInfo.read()
            DispatchQueue.main.async {
                if self.scanToken === token { self.disk = disk }
            }
            let context = Self.context(config: config, serverPaths: serverPaths, apps: apps, ownBundleID: ownBundleID,
                                       token: token, progressive: true)
            guard !token.isCancelled else { return }
            DispatchQueue.main.async {
                if self.scanToken === token { self.scanContext = context }
            }
            DispatchQueue.global(qos: .userInitiated).async {
                let copies = Self.scanRepos(context, engine: worktreeEngine, logURL: WorktreeRemoval.trashLogURL,
                    onRows: { repo, rows in
                        DispatchQueue.main.async {
                            guard self.scanToken === token else { return }
                            self.worktrees.removeAll { $0.repoRoot == repo }
                            self.worktrees += rows
                            self.restoreChoices()
                        }
                    })
                DispatchQueue.main.async {
                    guard self.scanToken === token else { return }
                    self.worktrees = copies.rows
                    self.backups = copies.backups
                    self.trashedCopies = copies.trashed
                    self.scanningWorktrees = false
                    self.restoreChoices()
                }
            }
            engine.scanProgressively(context, include: { row in
                row.conversationFilter != nil || (row.operation != .none && row.safety != .showOnly &&
                    CleanupOfferGroup.allCases.contains { $0.includes(row) })
            }, onBatch: { category, rows in
                DispatchQueue.main.async {
                    guard self.scanToken === token else { return }
                    self.rows.removeAll { $0.source == category }
                    self.rows += rows
                    if category == .agentHistory { self.discoveringConversations = false }
                    self.restoreChoices()
                }
            }, onRow: { row in
                DispatchQueue.main.async {
                    guard self.scanToken === token, let index = self.rows.firstIndex(where: { $0.id == row.id }) else { return }
                    self.rows[index] = row
                    self.restoreChoices()
                }
            })
            DispatchQueue.main.async {
                guard self.scanToken === token else { return }
                self.scanningRows = false
            }
        }
    }

    func closeWindow() {
        isWindowOpen = false
        isWindowActive = false
        cancelScan()
        selected = []
        actions = [:]
    }

    func cancelScan() {
        engine.selectionEstimator.cancel()
        selectionRequest = UUID()
        estimatingSelection = false
        previousSelection = []
        selectionBytes = 0
        scanToken?.cancel()
        reviewToken?.cancel()
        scanToken = nil
        reviewToken = nil
        scanContext = nil
        scanningWorktrees = false
        scanningRows = false
        reviewing = false
    }

    private func scanReview() {
        let token = ModuleCancellation()
        reviewToken = token
        reviewing = true
        review.cards = CleanupReview.Place.allCases.map { place in
            var card = review.cards.first { $0.place == place } ?? .init(place: place)
            card.updating = true
            return card
        }
        DispatchQueue.global(qos: .userInitiated).async {
            guard !token.isCancelled else { return }
            let review = CleanupReview.scan(home: FileManager.default.homeDirectoryForCurrentUser, token: token) { cards in
                DispatchQueue.main.async {
                    guard self.reviewToken === token else { return }
                    for card in cards {
                        if let index = self.review.cards.firstIndex(where: { $0.place == card.place }) {
                            self.review.cards[index] = card
                        }
                    }
                }
            }
            DispatchQueue.main.async {
                guard self.reviewToken === token else { return }
                self.review = review
                self.reviewing = false
                self.reviewToken = nil
            }
        }
    }

    func beginWindowSession() {
        isWindowOpen = true
        if !working { cancelScan() }
        sourceChoices.removeAll()
        uncheckedGroups.removeAll()
        worktreeChoices.removeAll()
        approvedConversations = nil
        checkedConversation = false
        conversationFilter = .olderThan30Days
        selected = []
        actions = [:]
        result = nil
        showRecovery = false
    }

    func restoreChoices() {
        actions = Dictionary(uniqueKeysWithValues: worktrees.compactMap { row in
            guard row.finishedForCleanup, !row.checkingState else { return nil }
            let choice = worktreeChoices[row.id]
            let checked = choice?.identity == row.node.identity ? choice?.checked : nil
            guard checked ?? row.preselectedForCleanup() else { return nil }
            return (row.id, .delete)
        })
        let roots = worktreePlan.affectedRoots
        let offers = CleanupOfferGroup.allCases.flatMap { group in
            self.offers(group).filter { row in
                guard self.canSelect(row, excluding: roots) else { return false }
                if let choice = sourceChoices[row.id], choice.row.identities == row.identities,
                   choice.row.operation == row.operation, choice.row.dependencyFolders == row.dependencyFolders { return choice.checked }
                return group.startsChecked && !self.uncheckedGroups.contains(group)
            }
        }
        selected = Set(offers.map(\.id))
        applyConversationSelection()
        refreshSelectionSize()
    }

    static func scanRepos(_ ctx: CleanupContext, engine: CleanupEngine, logURL: URL, readOnly: Bool = false,
                          onRows: @escaping (String, [WorktreeRow]) -> Void = { _, _ in })
        -> (rows: [WorktreeRow], backups: [CalaBackup], trashed: [WorktreeTrashRecord]) {
        guard !ctx.isCancelled() else { return ([], [], []) }
        let started = Date()
        let paths = CleanupDiscoveryPaths(home: ctx.home)
        let repos = ctx.projects.map(\.repoRoot).filter { paths.directory($0) != nil }
        let trashed = WorktreeTrashLog.load(logURL)
        let codexHome = ctx.environment.variables["CODEX_HOME"] ?? ctx.home + "/.codex"
        let group = DispatchGroup(), measurements = DispatchGroup(), lock = NSLock()
        let limit = DispatchSemaphore(value: CleanupLimits.progressiveWorkers)
        var found = WorktreeInventory()
        var displayed: [String: [WorktreeRow]] = [:]

        for repo in repos {
            limit.wait()
            if ctx.isCancelled() { limit.signal(); break }
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { limit.signal(); group.leave() }
                let listing: [WorktreeListEntry]
                switch RepoContext.list(repo) {
                case .success(let entries): listing = entries
                case .failure:
                    lock.withLock { found.problems.append(.init(repoRoot: repo, message: "")) }
                    onRows(repo, [])
                    return
                }
                let previews = listing.dropFirst().compactMap { entry -> WorktreeRow? in
                    guard !entry.bare, entry.prunable == nil,
                          WorktreeRow.isAgentCopy(entry.path, repo: repo, codexHome: codexHome),
                          ctx.sameVolumeAsHome(entry.path) else { return nil }
                    let node = WorktreeNode(path: entry.path, branch: entry.branch, head: entry.head,
                                            locked: entry.locked, detached: entry.detached, children: [])
                    let offer = Self.worktreeMeasurement(entry.path)
                    return .init(repoRoot: repo, mainBranch: "", node: node, agentManaged: true,
                                 deleteBytes: engine.preview(offer, ctx).estimate?.bytes,
                                 checkingState: true, measuringSize: true)
                }
                lock.withLock {
                    displayed[repo] = previews
                    if !ctx.isCancelled() { onRows(repo, previews) }
                }
                let hasTrashRecords = trashed.contains { $0.repo == repo }
                let hasLockedCopies = listing.dropFirst().contains { $0.locked }
                guard (!previews.isEmpty || hasTrashRecords || hasLockedCopies), !ctx.isCancelled() else { return }
                var sizeReady: [String: DispatchGroup] = [:]
                for row in previews where sizeReady[row.id] == nil {
                    let ready = DispatchGroup()
                    sizeReady[row.id] = ready
                    ready.enter()
                    measurements.enter()
                    engine.enqueueMeasurement(Self.worktreeMeasurement(row.id), ctx) { measured in
                        defer { ready.leave(); measurements.leave() }
                        lock.withLock {
                            guard !ctx.isCancelled(), let index = displayed[repo]?.firstIndex(where: { $0.id == row.id }) else { return }
                            displayed[repo]?[index].deleteBytes = measured?.estimate?.bytes
                            displayed[repo]?[index].measuringSize = false
                            onRows(repo, displayed[repo] ?? [])
                        }
                    }
                }
                let scan = WorktreeCleanupCore.scan(repoRoot: repo, busyDirs: [], readOnly: readOnly,
                                                     pinInventory: false, listing: listing)
                var inventory = WorktreeInventory()
                inventory.add(scan, busyKnown: true, trashed: trashed)
                let copies = inventory.rows.flatMap { $0.nodes }.compactMap { node -> WorktreeRow? in
                    guard !ctx.isCancelled(), previews.contains(where: { $0.id == node.path }) else { return nil }
                    return WorktreeRow(repoRoot: repo, mainBranch: scan.mainBranch, node: node,
                                       agentManaged: true)
                }
                lock.withLock {
                    found.problems += inventory.problems
                    found.orphans += inventory.orphans
                    let previous = displayed[repo] ?? []
                    displayed[repo] = copies.map { copy in
                        var row = copy
                        let measured = previous.first { $0.id == row.id }
                        row.deleteBytes = measured?.deleteBytes
                        row.measuringSize = measured?.measuringSize ?? false
                        row.checkingState = row.verdict.severity < WorktreeVerdict.busy.severity
                        return row
                    }
                    if !ctx.isCancelled() { onRows(repo, displayed[repo] ?? []) }
                }
                // Locked or unreadable copies already have a stronger classification.
                for row in copies where row.verdict.severity < WorktreeVerdict.busy.severity && !ctx.isCancelled() {
                    let usage = ctx.busyPaths(for: row.id)
                    let idle = usage.map { !CacheSourceSupport.overlaps(row.id, any: $0) } ?? false
                    var checked = row
                    if !idle {
                        checked.node = WorktreeInventory.assumeBusy(row.node)
                    } else if row.canDelete {
                        sizeReady[row.id]?.wait()
                        if !ctx.isCancelled() { checked = row.pinInventory(isCancelled: ctx.isCancelled) }
                    }
                    lock.withLock {
                        guard !ctx.isCancelled(), let index = displayed[repo]?.firstIndex(where: { $0.id == row.id }) else { return }
                        displayed[repo]?[index].node = checked.node
                        displayed[repo]?[index].checkingState = false
                        onRows(repo, displayed[repo] ?? [])
                    }
                }
            }
        }
        group.wait()
        measurements.wait()
        guard !ctx.isCancelled() else { return ([], [], []) }
        let scanned = Set(repos).subtracting(found.problems.map(\.repoRoot))
        if !readOnly {
            try? WorktreeTrashLog.update(logURL) {
                $0 = WorktreeInventory.liveTrashRecords($0.map(WorktreeTrashLog.reconciled), scannedRepos: scanned,
                                                        orphans: found.orphans, scanStarted: started)
            }
        }
        let backups = CleanupBackups.list(repos: repos, trashLog: logURL) { paths.directory($0) != nil }
        let records = WorktreeTrashLog.load(logURL).filter(WorktreeTrashLog.inTrash).sorted { $0.date > $1.date }
        return (repos.flatMap { displayed[$0] ?? [] }, backups, records)
    }

    private static func worktreeMeasurement(_ path: String) -> CleanupRow {
        CleanupRow(id: path, source: .worktrees, title: "", detail: "", measureRoots: [path],
                   safety: .showOnly, recognized: true, autoMarkable: false, operation: .none)
    }

    var worktreePlan: WorktreePlan {
        WorktreePlan.make(worktrees.filter { $0.finishedForCleanup && !$0.checkingState && !$0.measuringSize && $0.deleteBytes != nil }, actions: actions.filter { $0.value == .delete })
    }

    var selectedRows: [CleanupRow] {
        guard !selected.isEmpty else { return [] }
        let roots = worktreePlan.affectedRoots
        let visible = CleanupOfferGroup.allCases.flatMap { offers($0) } + [conversation].compactMap { $0 }
        return CleanupRules.withoutPreparedOverlaps(visible.filter {
            selected.contains($0.id) && canSelect($0, excluding: roots)
        })
    }

    var summary: CleanupSummary {
        let offers = selectedRows
        let copies = worktreePlan.trash
        return .init(freed: selectionBytes, trashed: offers.reduce(0) { $0 + $1.selectedTrashBytes }
                     + copies.reduce(0) { $0 + ($1.deleteBytes ?? 0) },
                     hasPermanent: offers.contains(where: \.hasPermanentItems),
                     hasTrash: offers.contains(where: \.hasTrashItems) || !copies.isEmpty,
                     estimatedFreed: offers.reduce(0) { $0 + $1.permanentBytes { $0 != .exact } },
                     isProvisional: estimatingSelection)
    }

    private func refreshSelectionSize() {
        let permanent = selectedRows.filter(\.hasPermanentItems)
        guard permanent != previousSelection else { return }
        let selectionOnlyGrew = previousSelection.allSatisfy { permanent.contains($0) }
        previousSelection = permanent
        let exact = permanent.filter { $0.conversationItems == nil && $0.estimate?.kind == .exact && !$0.measureRoots.isEmpty }
        let additive = permanent.filter { $0.conversationItems != nil || $0.measureRoots.isEmpty }
            .reduce(Int64(0)) { $0 + $1.permanentBytes { $0 == .exact } }
        let request = UUID()
        selectionRequest = request
        // Both files can refer to the same allocated blocks. The largest single exact
        // estimate is a lower bound until the joint measurement deduplicates them.
        let lowerBound = additive + (exact.map(\.selectedPermanentBytes).max() ?? 0)
        selectionBytes = selectionOnlyGrew ? max(selectionBytes, lowerBound) : lowerBound
        estimatingSelection = exact.count > 1
        guard estimatingSelection else {
            engine.selectionEstimator.cancel()
            return
        }
        engine.selectionEstimator.request(exactRows: exact, additive: additive) { [weak self] in
            guard let self, self.selectionRequest == request else { return }
            self.selectionBytes = $0
            self.estimatingSelection = false
        }
    }

    func addFolder() {
        guard !working else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = tx("Search", "Buscar")
        isConfirming = true
        let answer = panel.runModal()
        isConfirming = false
        guard answer == .OK, let path = panel.url?.standardizedFileURL.path else { return }
        let store = ConfigStore.shared
        if !store.config.cleanupProjectFolders.contains(path) { store.config.cleanupProjectFolders.append(path) }
        scan(force: true)
    }

    func restore(_ backup: CalaBackup) {
        guard !working else { return }
        working = true
        DispatchQueue.global(qos: .utility).async {
            let result = CleanupBackups.restoreAsBranch(backup)
            DispatchQueue.main.async {
                self.working = false
                switch result {
                case .success(let name):
                    self.message = tx("Saved work recovered under \(name).", "Se recuperó el trabajo guardado con el nombre \(name).")
                case .failure:
                    self.message = tx("Cala could not recover the saved work.", "Cala no pudo recuperar el trabajo guardado.")
                }
            }
        }
    }

    func putBack(_ record: WorktreeTrashRecord) {
        guard !working else { return }
        working = true
        DispatchQueue.global(qos: .utility).async {
            let problem = CleanupBackups.putBack(record, fileExists: FileManager.default.fileExists(atPath:))
            DispatchQueue.main.async {
                self.working = false
                self.message = problem == nil
                    ? tx("Worktree returned to its original folder.", "Worktree devuelto a su carpeta original.")
                    : tx("Cala could not put the worktree back.", "Cala no pudo devolver el worktree a su carpeta original.")
                self.scan(force: true)
            }
        }
    }

    static func confirm(_ title: String, _ lines: [String], button: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = lines.joined(separator: "\n")
        alert.addButton(withTitle: tx("Cancel", "Cancelar")).keyEquivalent = "\r"
        let go = alert.addButton(withTitle: button)
        go.keyEquivalent = ""
        go.hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    static func confirmationLines(_ offers: [CleanupRow], worktrees: [WorktreeRow], total: CleanupSummary) -> [String] {
        var lines: [String] = []
        if total.isProvisional {
            let size = diskBytes(total.freed)
            lines.append(tx("The combined size is still being calculated. The provisional minimum is \(size).",
                            "El tamaño conjunto todavía se está calculando. El mínimo provisional es de \(size)."))
        } else if total.estimatedFreed > 0 && total.freed > 0 {
            lines.append(total.title)
        }
        if let estimate = total.estimateLine { lines.append(estimate) }
        let permanent = offers.filter(\.hasPermanentItems)
        let trash = offers.filter(\.hasTrashItems)
        var regenerable: [String] = []
        let browsers = permanent.filter(CleanupOfferGroup.browsers.includes)
        if !browsers.isEmpty { regenerable.append(CleanupWindowText.browserTitle(browsers)) }
        let builds = permanent.filter(CleanupOfferGroup.builds.includes)
        if !builds.isEmpty { regenerable.append(CleanupWindowText.buildTitle(builds)) }
        if permanent.contains(where: CleanupOfferGroup.downloads.includes) { regenerable.append(CleanupWindowText.downloads) }
        if !regenerable.isEmpty {
            let names = CleanupWindowText.joined(regenerable.map { $0.prefix(1).lowercased() + $0.dropFirst() })
            lines.append(tx("Cala will delete \(names). They come back as needed.",
                            "Se borrarán \(names). Esos archivos se volverán a crear cuando hagan falta."))
        }
        if permanent.contains(where: { $0.conversationFilter != nil }) {
            lines.append(tx("The selected Codex conversations will be deleted permanently.",
                            "Se borrarán definitivamente las conversaciones seleccionadas de Codex."))
        }
        if total.hasTrash {
            var items: [String] = []
            if !worktrees.isEmpty {
                let count = worktrees.count
                items.append(count == 1 ? "1 worktree" : "\(count) worktrees")
            }
            if trash.contains(where: CleanupOfferGroup.projects.includes) { items.append(CleanupWindowText.projects) }
            if trash.contains(where: { $0.conversationFilter != nil }) { items.append(CleanupWindowText.conversations) }
            let names = CleanupWindowText.joined(items)
            let size = diskBytes(total.trashed)
            lines.append(tx("To the Trash: \(names) (\(size)).", "Van a la Papelera: \(names) (\(size))."))
        }
        return lines
    }

    func removeSelected(
        confirm: (String, [String], String) -> Bool = CleanupModel.confirm,
        runWorktrees: @escaping (WorktreePlan) -> WorktreeRemoval.Outcome = {
            WorktreeRemoval.run($0, usage: Cleanup.busyPaths(for:), finishedOnly: true)
        },
        finished: (() -> Void)? = nil
    ) {
        let plan = worktreePlan, offers = selectedRows, total = summary
        let context = scanContext
        guard canRemove, offers.isEmpty || context != nil else { return }
        let openBrowsers = self.offers(.browsers).filter { appBlockReason($0) != nil }.map(\.title)
        isConfirming = true
        var approved = confirm(total.confirmation, Self.confirmationLines(offers, worktrees: plan.trash, total: total),
                               total.confirmationButton)
        if approved && offers.contains(where: { $0.conversationFilter == .allExceptOpen }) {
            approved = confirm(tx("Continue with all closed conversations?", "¿Continuar con todas las conversaciones cerradas?"),
                               [tx("This includes recent conversations that are closed.",
                                   "Esto incluye conversaciones recientes que están cerradas.")], total.confirmationButton)
        }
        isConfirming = false
        guard approved else { return }
        working = true
        cancelScan()
        lastScan = nil
        let engine = self.engine
        DispatchQueue.global(qos: .utility).async {
            let outcome = plan.isEmpty ? WorktreeRemoval.Outcome() : runWorktrees(plan)
            var executions: [CleanupEngine.Execution] = []
            if var context, !offers.isEmpty {
                context.now = Date()
                context.isCancelled = { false }
                executions = engine.performMeasured(offers, context)
            }
            let removed = Set(outcome.removed)
            let copied = plan.trash.filter { removed.contains($0.id) }
            let trashed = outcome.trashedBytes + executions.reduce(0) { $0 + $1.trashed }
            let freed = executions.reduce(0) { $0 + $1.freed }
            let browsers = Array(Set(openBrowsers + executions.compactMap(\.openBrowser))).sorted()
            let locations = outcome.recoveryLocations + executions.flatMap { $0.result.recoveryLocations }
            let skipped = executions.filter { !$0.result.done && $0.openBrowser == nil }
                .reduce(plan.trash.count - copied.count) { $0 + max(0, ($1.result.skippedItems ?? 1) - $1.result.codexSkippedItems) }
            DispatchQueue.main.async {
                self.working = false
                self.selected = []
                self.actions = [:]
                self.checkedConversation = false
                self.result = .init(freed: freed, trashed: trashed, openBrowsers: browsers, skipped: max(0, skipped - locations.count),
                                    codexWasOpen: executions.contains { $0.result.codexSkippedItems > 0 }, recoveryLocations: locations)
                if let finished { finished(); return }
                let disk = DiskService.shared
                disk.invalidateMeasurements()
                if self.isWindowOpen {
                    disk.refresh(extra: ConfigStore.shared.config.diskFolders)
                    self.scan(force: true)
                }
            }
        }
    }
}

struct CleanupReview {
    enum LargeFileSearch: Equatable {
        case failed, empty, matches
    }

    enum Place: String, CaseIterable {
        case downloads, movies, desktop, trash, largeFiles

        var title: String {
            switch self {
            case .downloads: return tx("Downloads", "Descargas")
            case .movies: return tx("Movies", "Películas")
            case .desktop: return tx("Desktop", "Escritorio")
            case .trash: return tx("Trash", "Papelera")
            case .largeFiles: return tx("Files larger than 1 GB", "Archivos de más de 1 GB")
            }
        }

        func url(home: URL) -> URL {
            let folder: String
            switch self {
            case .downloads: folder = "Downloads"
            case .movies: folder = "Movies"
            case .desktop: folder = "Desktop"
            case .trash: folder = ".Trash"
            case .largeFiles: return home
            }
            return home.appendingPathComponent(folder, isDirectory: true)
        }
    }

    struct Card: Identifiable {
        var id: Place { place }
        let place: Place
        var bytes: Int64? = nil
        var partial = false
        var denied = false
        var updating = false
        var largeFileSearch: LargeFileSearch? = nil
        var largeFiles: [CleanupLargeFiles.File] = []

        var sizeText: String? {
            bytes.map {
                let size = diskBytes($0)
                return partial ? tx("More than \(size)", "Más de \(size)") : size
            }
        }

        func open(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
            let workspace = NSWorkspace.shared
            if denied {
                if let privacy = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") {
                    workspace.open(privacy)
                }
                return
            }
            let folder = place.url(home: home)
            if place == .trash {
                workspace.open(folder)
                return
            }
            if place == .largeFiles, !largeFiles.isEmpty {
                workspace.activateFileViewerSelecting(largeFiles.map(\.url))
                return
            }
            let query = place == .largeFiles ? CleanupReview.largeFilesQuery : #"kMDItemFSName == "*""#
            if let search = CleanupReview.savedSearch(query: query, scope: folder, title: place.title) {
                workspace.open(search)
            } else if place != .largeFiles {
                workspace.open(folder)
            }
        }
    }

    static let largeFilesQuery = CleanupLargeFiles.query

    var cards: [Card] = []
    var photos: Int64?
    var photosSizeUnknown = false
    var photosTip: String? {
        guard let photos else {
            return photosSizeUnknown ? tx("Turn on “Optimize Mac Storage” in Photos › Settings › iCloud.",
                                          "Activa «Optimizar almacenamiento del Mac» en Fotos › Ajustes › iCloud.") : nil
        }
        let size = diskBytes(photos)
        return tx("Photos uses \(size). Turn on “Optimize Mac Storage” in Photos › Settings › iCloud.",
                  "Fotos ocupa \(size). Activa «Optimizar almacenamiento del Mac» en Fotos › Ajustes › iCloud.")
    }

    static func ordered(_ cards: [Card]) -> [Card] {
        let ranked = cards.filter { $0.place != .largeFiles }.sorted {
            let left = $0.bytes ?? 0
            let right = $1.bytes ?? 0
            return left == right ? $0.place.rawValue < $1.place.rawValue : left > right
        }
        let large = cards.first { $0.place == .largeFiles }
        return Array(ranked.prefix(large == nil ? 4 : 3)) + [large].compactMap { $0 }
    }

    static func scan(home: URL, token: ModuleCancellation, onCards: ([Card]) -> Void) -> Self {
        let lock = NSLock()
        var cards: [Place: Card] = [:]
        DispatchQueue.concurrentPerform(iterations: Place.allCases.count) { index in
            guard !token.isCancelled else { return }
            let place = Place.allCases[index]
            let card = measure(place, home: home, token: token)
            lock.withLock {
                guard !token.isCancelled else { return }
                cards[place] = card
                onCards([card])
            }
        }
        let pictures = home.appendingPathComponent("Pictures", isDirectory: true).path
        let libraries = CacheSourceSupport.isRealDirectory(pictures)
            ? try? FileManager.default.contentsOfDirectory(atPath: pictures) : nil
        let photosSizes = (libraries ?? []).filter { $0.hasSuffix(".photoslibrary") }.map {
            allocatedSize(pictures + "/" + $0, token: token)
        }
        let photos = photosSizes.compactMap { size -> Int64? in
            guard let size, !size.partial, size.bytes >= 10_000_000_000 else { return nil }
            return size.bytes
        }.max()
        return .init(cards: Place.allCases.compactMap { cards[$0] }, photos: photos,
                     photosSizeUnknown: libraries == nil || photosSizes.contains { $0?.partial != false })
    }

    private static func measure(_ place: Place, home: URL, token: ModuleCancellation) -> Card {
        if place == .largeFiles {
            let files = CleanupTiming.measure("large files") {
                CleanupLargeFiles.scan(home: home, isCancelled: { token.isCancelled })
            }
            var card = largeFileCard(files.isEmpty ? .empty : .matches)
            card.largeFiles = files
            return card
        }
        let path = place.url(home: home).path
        guard let size = CleanupTiming.measure("review " + place.rawValue, { allocatedSize(path, token: token) }) else {
            return Card(place: place)
        }
        if size.denied { return Card(place: place, denied: true) }
        return Card(place: place, bytes: size.bytes, partial: size.partial)
    }

    struct AllocatedSize {
        var bytes: Int64 = 0
        var partial = false
        var denied = false
        var hasEntries = false
    }

    /// Only metadata is read. A dataless directory is skipped before fts enumerates its children.
    static func allocatedSize(_ path: String, token: ModuleCancellation) -> AllocatedSize? {
        CleanupTiming.measure("folder size") { readAllocatedSize(path, token: token) }
    }

    private static func readAllocatedSize(_ path: String, token: ModuleCancellation) -> AllocatedSize? {
        var info = stat()
        if lstat(path, &info) != 0 {
            return errno == EACCES || errno == EPERM ? .init(partial: true, denied: true) : nil
        }
        let parent = (path as NSString).deletingLastPathComponent
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_flags & UInt32(SF_DATALESS) == 0,
              CacheSourceSupport.isRealDirectory(parent), let pathCopy = strdup(path) else { return nil }
        defer { free(pathCopy) }
        var roots: [UnsafeMutablePointer<CChar>?] = [pathCopy, nil]
        guard let walk = fts_open(&roots, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { return nil }
        defer { fts_close(walk) }
        var result = AllocatedSize()
        var links = Set<ino_t>()
        while !token.isCancelled, let next = fts_read(walk) {
            let entry = next.pointee
            let type = Int32(entry.fts_info)
            if type == FTS_DP { continue }
            if entry.fts_level > 0 { result.hasEntries = true }
            if [FTS_DNR, FTS_ERR, FTS_NS, FTS_DC].contains(type) {
                result.partial = true
                if entry.fts_level == 0 && (entry.fts_errno == EACCES || entry.fts_errno == EPERM) {
                    result.denied = true
                }
                continue
            }
            guard let item = entry.fts_statp?.pointee else { continue }
            if item.st_dev != info.st_dev || item.st_flags & UInt32(SF_DATALESS) != 0
                || String(cString: entry.fts_path).hasSuffix(".icloud") {
                if type == FTS_D { fts_set(walk, next, FTS_SKIP) }
                continue
            }
            guard type == FTS_F, item.st_nlink == 1 || links.insert(item.st_ino).inserted else { continue }
            result.bytes += Int64(item.st_blocks) * 512
        }
        return token.isCancelled ? nil : result
    }

    static func largeFileCard(_ result: LargeFileSearch) -> Card {
        Card(place: .largeFiles, bytes: result == .empty ? 0 : nil, largeFileSearch: result)
    }

    static func searchPropertyList(query: String, scope: URL) -> [String: Any] {
        let paths = [scope.path]
        let list: [String: Any] = [
            "sortColumn": "size",
            "columns": [
                ["identifier": "name", "ascending": true, "visible": true, "width": 400],
                ["identifier": "size", "ascending": false, "visible": true, "width": 100]
            ],
            "iconSize": 16, "textSize": 12, "viewOptionsVersion": 1
        ]
        return [
            "CompatibleVersion": 1,
            "RawQuery": query,
            "RawQueryDict": ["FinderFilesOnly": true, "RawQuery": query, "SearchScopes": paths, "UserFilesOnly": true],
            "SearchCriteria": [
                "CurrentFolderPath": paths, "FXScopeArrayOfPaths": paths, "FXScope": 1_396_925_814,
                "FXCriteriaSlices": [[
                    "criteria": ["com_apple_RawQueryAttribute", 104],
                    "displayValues": [tx("Raw query", "Consulta"), query], "rowType": 0, "subrows": []
                ]]
            ],
            "ViewSettings": ["ExtendedListViewSettings": list]
        ]
    }

    private static func savedSearch(query: String, scope: URL, title: String) -> URL? {
        let folder = AppPaths.supportDirectory.appendingPathComponent("Cleanup Searches", isDirectory: true)
        let location = folder.appendingPathComponent(title).appendingPathExtension("savedSearch")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: searchPropertyList(query: query, scope: scope),
                                                          format: .xml, options: 0)
            try data.write(to: location, options: .atomic)
            return location
        } catch {
            return nil
        }
    }
}

final class CleanupWindowController: NSObject, NSWindowDelegate {
    static let shared = CleanupWindowController()
    private var window: NSWindow?

    func addMenuItems(to menu: NSMenu) {
        menu.addItem(BlockItem(CleanupWindowText.searchProjects) {
            self.show()
            CleanupModel.shared.addFolder()
        })
        menu.addItem(BlockItem(CleanupWindowText.recoverWorktree) {
            self.show()
            CleanupModel.shared.showRecovery = true
        })
    }

    func show() {
        if window?.isVisible != true { CleanupModel.shared.beginWindowSession() }
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 620),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable],
                             backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.contentView = NSHostingView(rootView: CleanupView(model: CleanupModel.shared))
            w.contentMinSize = NSSize(width: 570, height: 420)
            w.center()
            window = w
        }
        window?.title = CleanupText.title.text()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowDidBecomeKey(_ notification: Notification) { CleanupModel.shared.focus(true) }
    func windowDidResignKey(_ notification: Notification) { CleanupModel.shared.focus(false) }

    func windowWillClose(_ notification: Notification) {
        CleanupModel.shared.closeWindow()
    }
}

private struct CleanupGroupCheckbox: NSViewRepresentable {
    let title: String
    let selection: CleanupGroupSelection
    let enabled: Bool
    var hidesTitle = false
    let change: () -> Void

    final class Coordinator: NSObject {
        var change: () -> Void = {}
        @objc func clicked() { change() }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(checkboxWithTitle: "", target: context.coordinator, action: #selector(Coordinator.clicked))
        button.allowsMixedState = true
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.change = change
        button.title = hidesTitle ? "" : title
        button.setAccessibilityLabel(title)
        button.isEnabled = enabled
        switch selection {
        case .off: button.state = .off
        case .mixed: button.state = .mixed
        case .on: button.state = .on
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSButton, context: Context) -> CGSize? {
        let size = nsView.intrinsicContentSize
        return CGSize(width: min(size.width, proposal.width ?? size.width), height: size.height)
    }
}

struct CleanupView: View {
    @ObservedObject var model: CleanupModel

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    header
                    browserSection
                    worktreeSection
                    conversationsSection
                    programmingSection
                    reviewSection
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 17)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            footer
        }
        .sheet(item: $model.result) { result in
            VStack(alignment: .leading, spacing: 10) {
                Text(result.title).font(.title2.weight(.semibold))
                ForEach(result.notes, id: \.self) { Text($0).foregroundStyle(.secondary) }
                Button(CleanupWindowText.done) { model.result = nil }
                    .keyboardShortcut(.defaultAction)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(22)
            .frame(minWidth: 340, maxWidth: 460, alignment: .leading)
        }
        .sheet(isPresented: $model.showRecovery) { recovery }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(model.working ? tx("Freeing up space…", "Liberando espacio…")
                : (model.calculating ? model.summary.progressTitle : model.summary.title))
                .font(.system(size: 27, weight: .semibold))
            if !model.working && model.calculating { hint(CleanupWindowText.calculating) }
            if let line = model.summary.estimateLine { hint(line) }
            if let line = model.summary.trashLine { hint(line) }
            if let disk = model.disk {
                let available = diskBytes(disk.available), total = diskBytes(disk.total)
                hint(tx("You have \(available) free out of \(total).", "Tienes \(available) libres de \(total)."))
            }
            hint(tx("Cala never deletes your photos, documents or passwords.",
                    "Cala nunca borra tus fotos, documentos ni contraseñas."))
            if !model.scanning && !model.working && !model.hasConversations && model.worktrees.isEmpty
                && CleanupOfferGroup.allCases.allSatisfy({ model.offers($0).allSatisfy { !model.canSelect($0) } }) {
                Text(tx("Your Mac is fine. There’s nothing worth deleting.",
                        "Tu Mac está bien: no hay nada que valga la pena borrar."))
                    .font(.callout)
                    .padding(.top, 4)
            }
            if !model.message.isEmpty { hint(model.message) }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var browserSection: some View {
        let browsers = model.offers(.browsers)
        if !browsers.isEmpty {
            section(tx("Safe to delete", "Se puede borrar")) {
                VStack(alignment: .leading, spacing: 3) {
                    groupRow(.browsers, CleanupWindowText.browserTitle(browsers), browsers.filter { model.appBlockReason($0) == nil },
                             detail: browsers[0].detail)
                    ForEach(browsers.filter { model.appBlockReason($0) != nil && $0.estimate != nil }) { row in
                        let size = diskBytes(row.estimate?.bytes ?? 0)
                        hint(tx("Close \(row.title) to include \(size).", "Cierra \(row.title) para incluir \(size)."))
                            .padding(.leading, 21)
                    }
                }
            }
        }
    }

    @ViewBuilder private var worktreeSection: some View {
        if !model.worktrees.isEmpty {
            let groups = Dictionary(grouping: model.worktrees, by: \.repoRoot)
            section("Worktrees", uppercase: false) {
                ForEach(groups.keys.sorted(), id: \.self) { path in
                    if let rows = groups[path], let project = rows.first?.repoName {
                        DisclosureGroup(project) {
                            VStack(alignment: .leading, spacing: 5) {
                                ForEach(rows.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) { row in
                                    HStack(spacing: 8) {
                                        if row.finishedForCleanup && !row.checkingState {
                                            check(row.name, checked: .init(get: { model.actions[row.id] == .delete },
                                                                          set: { model.setAction(row.id, $0 ? .delete : .none) }))
                                                .disabled(row.measuringSize || row.deleteBytes == nil)
                                        } else {
                                            Text(row.name).foregroundStyle(.secondary)
                                        }
                                        Spacer(minLength: 5)
                                        hint(row.lastActivity.map { CleanupWindowText.age($0) } ?? tx("Date unknown", "Fecha desconocida"))
                                        if row.checkingState { hint(CleanupWindowText.calculating) }
                                        else { hint(row.cleanupState) }
                                        size(row.deleteBytes, faded: !row.finishedForCleanup, updating: row.measuringSize)
                                    }
                                }
                            }
                            .padding(.top, 5)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private var conversationsSection: some View {
        if model.hasConversations {
            section(CleanupWindowText.conversations) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        check(CleanupWindowText.conversations, checked: .init(
                            get: { model.conversation.map { model.selected.contains($0.id) } ?? false },
                            set: model.checkConversation
                        ))
                        .labelsHidden()
                        .disabled(model.conversation.map { !model.canSelect($0) } ?? true)
                        Spacer()
                        Picker(tx("Conversation age", "Antigüedad de las conversaciones"), selection: Binding(
                            get: { model.conversationFilter }, set: model.chooseConversation
                        )) {
                            ForEach(AgentConversationFilter.allCases, id: \.self) { filter in
                                Text(filter.title).tag(filter)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .fixedSize()
                        size(model.conversation?.estimate?.bytes ?? (model.discoveringConversations ? nil : 0),
                             updating: model.discoveringConversations || model.conversation?.isMeasuring == true)
                    }
                    hint(model.conversation?.detail ?? tx("Open conversations and agent memory are kept.",
                                                           "Las abiertas y la memoria de los agentes no se tocan."))
                        .padding(.leading, 21)
                }
            }
        }
    }

    @ViewBuilder private var programmingSection: some View {
        let build = model.offers(.builds)
        let download = model.offers(.downloads)
        let projects = model.offers(.projects)
        if !build.isEmpty || !download.isEmpty || !projects.isEmpty {
            section(tx("For development", "De programación")) {
                if !build.isEmpty {
                    groupRow(.builds, CleanupWindowText.buildTitle(build), build,
                             detail: tx("They are recreated when needed.", "Se vuelven a crear cuando hagan falta."))
                }
                if !download.isEmpty {
                    groupRow(.downloads, CleanupWindowText.downloads, download,
                             detail: tx("They download again when needed.", "Se vuelven a bajar cuando hagan falta."))
                }
                if !projects.isEmpty {
                    HStack(alignment: .top, spacing: 4) {
                        groupToggle(.projects, title: CleanupWindowText.projects, offers: projects, hidesTitle: true)
                        DisclosureGroup {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(projects.sorted {
                                    ($0.projectName ?? $0.title).localizedStandardCompare($1.projectName ?? $1.title) == .orderedAscending
                                }) { project in
                                    HStack {
                                        check(project.projectName ?? project.title, checked: .init(
                                            get: { model.selected.contains(project.id) },
                                            set: { model.setSelected(project.id, $0) }
                                        ))
                                        .disabled(!model.canSelect(project))
                                        Spacer(minLength: 4)
                                        if let used = project.lastUsed { hint(CleanupWindowText.projectAge(used)) }
                                        size(project.estimate?.bytes, updating: project.isMeasuring)
                                    }
                                }
                            }
                            .padding(.top, 4)
                        } label: {
                            HStack {
                                Button(CleanupWindowText.projects(count: projects.count)) {
                                    model.setGroupSelected(.projects, model.groupSelection(.projects) == .off)
                                }
                                    .buttonStyle(.plain)
                                    .disabled(!projects.contains(where: model.canSelect))
                                Spacer()
                                size(groupSize(projects), updating: projects.contains(where: \.isMeasuring))
                            }
                        }
                    }
                    hint(tx("Your code stays. These files go to the Trash.", "El código no se toca. Van a la Papelera."))
                        .padding(.leading, 21)
                }
            }
        }
    }

    @ViewBuilder private var reviewSection: some View {
        if model.reviewing || !model.review.cards.isEmpty || model.review.photosTip != nil {
            section(tx("Review yourself", "Para revisar tú")) {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                    ForEach(model.review.cards) { card in
                        HStack(spacing: 5) {
                            Text(card.place.title).fontWeight(.medium)
                            Spacer(minLength: 4)
                            if card.denied {
                                hint(tx("No permission", "Sin permiso"))
                            } else if card.largeFileSearch == .failed {
                                hint(tx("Search unavailable", "Búsqueda no disponible"))
                            } else if let size = card.sizeText {
                                hint(size)
                            }
                            if card.updating { sizeProgress() }
                            Button(card.denied ? tx("Grant permission", "Dar permiso") : tx("Open", "Abrir")) { card.open() }
                                .controlSize(.small)
                        }
                        .font(.callout)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 7))
                    }
                }
                if let tip = model.review.photosTip { hint(tip) }
            }
        }
    }

    private var footer: some View {
        HStack(alignment: .center, spacing: 13) {
            Button(CleanupWindowText.recoverWorktree) { model.showRecovery = true }
                .disabled(model.working)
            Spacer(minLength: 0)
            Button {
                model.scan(force: true)
            } label: {
                Image(systemName: "arrow.clockwise")
                    .accessibilityLabel(tx("Scan again", "Volver a analizar"))
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(model.working)
            .help(tx("Scan again (⌘R)", "Volver a analizar (⌘R)"))
            Button(model.summary.button) { model.removeSelected() }
                .buttonStyle(.borderedProminent)
                .disabled(!model.canRemove)
        }
        .buttonStyle(.link)
        .font(.caption)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private var recovery: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(tx("Recover a worktree", "Recuperar un worktree")).font(.title2.weight(.semibold))
            if model.scanningWorktrees {
                hint(CleanupWindowText.calculating)
            } else if model.trashedCopies.isEmpty && model.backups.isEmpty {
                hint(tx("There are no worktrees to recover.", "No hay worktrees para recuperar."))
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(model.trashedCopies, id: \.path) { record in
                            recoveryRow(URL(fileURLWithPath: record.path).lastPathComponent,
                                        action: tx("Put back", "Devolver")) { model.putBack(record) }
                        }
                        ForEach(model.backups) { backup in
                            recoveryRow(backup.name, action: tx("Recover saved work", "Recuperar trabajo guardado")) { model.restore(backup) }
                        }
                    }
                }
                .frame(maxHeight: 240)
            }
            if !model.message.isEmpty { hint(model.message) }
            Button(CleanupWindowText.done) { model.showRecovery = false }
                .keyboardShortcut(.defaultAction)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(20)
        .frame(width: 420)
    }

    private func recoveryRow(_ name: String, action: String, run: @escaping () -> Void) -> some View {
        HStack {
            Text(name)
            Spacer()
            Button(action, action: run).disabled(model.working)
        }
    }

    private func section<Content: View>(_ title: String, uppercase: Bool = true, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(uppercase ? title.uppercased() : title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 5, content: content)
                .disabled(model.working)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func hint(_ text: String) -> some View { Text(text).font(.caption).foregroundStyle(.secondary) }

    private func sizeProgress() -> some View {
        ProgressView().controlSize(.mini)
            .accessibilityLabel(CleanupWindowText.calculating)
    }

    private func size(_ bytes: Int64?, faded: Bool = false, updating: Bool = false) -> some View {
        HStack(spacing: 4) {
            if let bytes { Text(diskBytes(bytes)) }
            else if !updating { Text("—") }
            if updating { sizeProgress() }
        }
        .font(.callout.monospacedDigit())
        .foregroundStyle(faded ? .secondary : .primary)
        .fixedSize(horizontal: true, vertical: false)
    }

    private func check(_ title: String, checked: Binding<Bool>) -> some View {
        Toggle(title, isOn: checked).toggleStyle(.checkbox)
    }

    private func groupToggle(_ group: CleanupOfferGroup, title: String, offers: [CleanupRow],
                             hidesTitle: Bool = false) -> some View {
        CleanupGroupCheckbox(title: title, selection: model.groupSelection(group),
                             enabled: !model.working && offers.contains(where: model.canSelect), hidesTitle: hidesTitle) {
            model.setGroupSelected(group, model.groupSelection(group) == .off)
        }
    }

    private func groupSize(_ offers: [CleanupRow]) -> Int64? {
        let sizes = offers.compactMap { $0.estimate?.bytes }
        return sizes.isEmpty ? nil : sizes.reduce(0, +)
    }

    private func groupRow(_ group: CleanupOfferGroup, _ title: String, _ offers: [CleanupRow], detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                if offers.isEmpty {
                    Text(title).foregroundStyle(.secondary)
                } else {
                    groupToggle(group, title: title, offers: offers)
                }
                Spacer()
                if !offers.isEmpty { size(groupSize(offers), updating: offers.contains(where: \.isMeasuring)) }
            }
            hint(detail).padding(.leading, 21)
        }
    }
}
