import SwiftUI
import Combine
import AppKit
import CoreServices
import Darwin

// MARK: - Git helper

enum Git {
    struct Result { var out: String; var err: String; var status: Int32 }

    /// Reads Git without ever prompting or taking optional locks. Off-main only.
    static func run(_ args: [String], timeout: TimeInterval = 180, environment: [String: String]? = nil) -> Result {
        let result = WorktreeGit.readText(args, cwd: nil, timeout: timeout, environment: environment)
        return Result(out: result.out, err: result.err, status: result.status)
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
    var agentManaged = false
    /// Size of the physical copy, including nested worktrees.
    var deleteBytes: Int64?
    var usageUnknown = false
    var individuallyApproved = false
    var inventoryRetryFailed = false
    var sharedAccess = CleanupSharedAccess()
    var ignoredLossSummary: WorktreeIgnoredLossSummary { node.ignoredLossSummary }
    var sharedUseApproved = false
    var requiresIndividualApproval: Bool { isLocked }
    var observedInUse = false
    var processOwner: WorktreeProcessUsage.Owner?
    var processUsers = Set<WorktreeProcessUsage.Owner>()
    var inventoryIssue: WorktreeVerificationIssue?
    /// Set by the scan when deletion would always refuse this worktree. Shown as it is.
    var scanObstacle: String?
    var sizeUnavailable = false
    var checkingState = false
    var measuringSize = false
    /// Estimated bytes freed by emptying its dependency and cache folders.
    var emptyBytes: Int64?
    var repoName: String { (repoRoot as NSString).lastPathComponent }
    var name: String { node.name }
    var verdict: WorktreeVerdict {
        // Ignored files have a separate loss warning even when the Git branch is clean.
        if node.children.isEmpty, node.orphanCommits == 0, !node.changes.isEmpty,
           node.groupVerdict == .unique, node.changes.allSatisfy({ $0.status == "!!" }) {
            return node.inMain ? .cleanMerged : .clean
        }
        return node.groupVerdict
    }
    var nodes: [WorktreeNode] { [node] + WorktreeCleanupCore.descendants(node) }
    /// Dependency and cache folders of the whole group.
    var regenerable: [WorktreeRegenerableDir] { nodes.flatMap(\.regenerable) }
    var lastActivity: Date? { node.children.isEmpty ? node.lastActivity : nodes.compactMap(\.lastActivity).max() }
    var lastCommit: Date? { node.lastCommit }

    /// Recent worktrees start unchecked and remain available for manual selection when finished.
    func isActive(now: Date = Date()) -> Bool {
        lastActivity.map { now.timeIntervalSince($0) <= WorktreeSizing.activeWindow } ?? false
    }
    var canDelete: Bool {
        guard node.children.isEmpty, node.identity != nil, Self.isLinkedCopy(id, repo: repoRoot) else { return false }
        if case .foreignNested = verdict { return false }
        return true
    }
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

    var finishedForCleanup: Bool {
        canSelectForCleanup && !isLocked && !isInUse && !isUnverified && sharedAccess.users.isEmpty && (node.pinnedInventory != nil || node.previewMetadataCount != nil)
    }

    var isLocked: Bool { node.locked || verdict == .locked }
    var isInUse: Bool { processOwner != nil || observedInUse || verdict == .busy }

    var verificationReason: String? {
        if inventoryRetryFailed { return tx("Could not verify the files. This worktree will be kept.", "No se pudieron verificar los archivos. Se conservará este worktree.") }
        if let inventoryIssue { return inventoryIssue.text }
        if !node.ownershipVerified && node.otherOwner == nil && node.identity != nil {
            return tx("Could not verify ownership of the repository.", "No se pudo verificar quién es el propietario del repositorio.")
        }
        if let issue = node.verificationIssue { return issue.text }
        if let problem = node.verificationProblem { return problem }
        if case .error(let message) = verdict { return message }
        if sizeUnavailable { return tx("Size could not be measured", "No se pudo medir el tamaño") }
        if usageUnknown { return WorktreeVerificationIssue(.processes, .unavailable).text }
        if lastActivity == nil { return WorktreeVerificationIssue(.activity, .unavailable).text }
        return nil
    }

    var isUnverified: Bool { verificationReason != nil }

    var ownerWarning: String? {
        node.otherOwner.map { tx("Belongs to another user of this Mac (\($0))", "Es de otro usuario de este Mac (\($0))") }
    }

    var lockWarning: String? {
        guard isLocked else { return nil }
        let reason = node.lockReason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return reason.isEmpty ? tx("Locked", "Bloqueado") : tx("Locked: \(reason)", "Bloqueado: \(reason)")
    }

    var warning: String? {
        if let obstacle = node.deletionObstacle { return obstacle.text }
        let use = processOwner?.label ?? (isInUse ? tx("In use now", "En uso ahora") : nil)
        if let lockWarning { return [lockWarning, use].compactMap { $0 }.joined(separator: " · ") }
        if let use { return use }
        if !node.cleanupClassification, let snapshotWarning, !isUnverified { return snapshotWarning }
        if node.changes.contains(where: { $0.status != "!!" }) {
            return tx("Unsaved changes", "Cambios sin guardar")
        }
        if node.orphanCommits > 0 {
            return tx("Commits only in this worktree", "Commits solo en este worktree")
        }
        if node.outsideBase || (!node.cleanupClassification && verdict == .clean) {
            return tx("Not merged into " + mainBranch, "Sin integrar en " + mainBranch)
        }
        if let ownerWarning { return ownerWarning }
        if let filter = node.filterReview { return filter.text }
        if isUnverified { return CleanupWindowText.unverified }
        if let snapshotWarning { return snapshotWarning }
        if node.branch == mainBranch { return tx("Default branch", "Rama principal") }
        if !agentManaged { return tx("Outside agent folders", "Fuera de las carpetas de agentes") }
        if node.ignoredActivityIncomplete { return tx("Review recent activity", "Revisa la actividad reciente") }
        return isActive() ? tx("Recently used", "Usado hace poco") : nil
    }

    var snapshotWarning: String? {
        var messages: [String] = []
        let count = node.omittedFiles.count
        if count > 0 {
            messages.append(count == 1
                ? tx("1 file exceeds the backup limit", "1 archivo supera el límite de la copia")
                : tx("\(count) files exceed the backup limit", "\(count) archivos superan el límite de la copia"))
            messages.append(tx("Git saves up to 100 MB per file and 200 MB per worktree.",
                               "Git guarda hasta 100 MB por archivo y 200 MB por worktree."))
        }
        if node.ignoredFiles > 0 {
            messages.append(tx("Ignored files will be lost (\(node.ignoredFiles)).",
                               "Se perderán los archivos ignorados (\(node.ignoredFiles))."))
        }
        if let count = node.pinnedInventory?.metadataCount ?? node.previewMetadataCount, count > 0 {
            messages.append(count == 1
                ? tx("Git does not preserve extended attributes or hard links (1 file).",
                     "Git no conserva los atributos extendidos ni los enlaces duros (1 archivo).")
                : tx("Git does not preserve extended attributes or hard links (\(count) files).",
                     "Git no conserva los atributos extendidos ni los enlaces duros (\(count) archivos)."))
        }
        return messages.isEmpty ? nil : messages.joined(separator: " ")
    }

    var statusBlock: WorktreeVerificationIssue? {
        node.verificationIssue?.step == .status ? node.verificationIssue : nil
    }

    /// The one place that decides whether deletion would refuse this worktree whatever the owner confirms.
    var deletionObstacle: WorktreeObstacle? {
        if let uid = node.foreignFilesOwner { return .foreignFiles(uid) }
        if let statusBlock { return .status(statusBlock) }
        if let reason = scanObstacle ?? node.deletionObstacle?.text { return .scan(reason) }
        if !canDelete { return .unsupportedLocation }
        if let owner = node.otherOwner { return .otherOwner(owner) }
        if !node.ownershipVerified && node.identity != nil && !checkingState { return .ownerUnknown }
        if usageUnknown { return .useUnknown }
        return processUsers.filter { !$0.canTerminate }.min { $0.pid < $1.pid }.map(WorktreeObstacle.process)
    }

    var canSelectForCleanup: Bool { deletionObstacle == nil }

    /// What deleting it removes: the folder and the data Git keeps about it inside the repository.
    var spaceRoots: [String] { [id] + [node.adminPath].compactMap { $0 } }

    /// What the backup of its uncommitted files can take. The promise leaves it out.
    var backupCost: CleanupBackupCost { .init(roots: spaceRoots, bytes: node.backupEstimate, size: deleteBytes) }

    /// The promise of a worktree nobody has measured on disk yet.
    var netDeleteBytes: Int64 { max(0, (deleteBytes ?? 0) - node.backupEstimate) }

    /// The part of its size that is not counted because the backup can take it, when it is enough to explain.
    var backupHeld: Int64 {
        let held = (deleteBytes ?? 0) - netDeleteBytes
        return held >= 1_000_000 || (held > 0 && netDeleteBytes == 0) ? held : 0
    }

    static func backupNote(_ held: Int64) -> String? {
        guard held > 0 else { return nil }
        let size = diskBytes(held)
        return tx("Not counted: up to \(size) for the backup of unsaved work.",
                  "No se cuenta: hasta \(size) para la copia del trabajo sin guardar.")
    }

    var displayName: String { node.branch ?? (node.head.isEmpty ? name : String(node.head.prefix(7))) }

    func pinInventory(isCancelled: () -> Bool, entryOwner: (String, uid_t) -> uid_t = { _, uid in uid }) -> WorktreeRow {
        var row = self
        if canDelete {
            WorktreeCleanupCore.previewDeletion(&row.node, isCancelled: isCancelled, entryOwner: entryOwner)
            if row.node.pinnedInventory == nil, !isCancelled() {
                row.inventoryIssue = .init(.inventory, .unavailable)
            }
        }
        return row
    }

    func prepareInventory(isCancelled: () -> Bool, entryOwner: (String, uid_t) -> uid_t = { _, uid in uid },
                          onForeignOwner: ((uid_t) -> Void)? = nil) -> WorktreeRow? {
        guard !isCancelled(), WorktreeCleanupCore.matchesScan(node) else { return nil }
        if node.pinnedInventory != nil { return self }
        guard inventoryIssue == nil else { return nil }
        var checked = pinInventory(isCancelled: isCancelled, entryOwner: entryOwner)
        if let uid = checked.node.foreignFilesOwner { onForeignOwner?(uid) }
        guard let pin = checked.node.pinnedInventory,
              WorktreeCleanupCore.sameRegistration(checked.node.adminInventory, node.adminInventory) else { return nil }
        checked.deleteBytes = pin.allocatedBytes
        return checked
    }

    func matchesPreviewLosses(_ checked: WorktreeRow) -> Bool {
        checked.node.ignoredPaths == node.ignoredPaths && checked.ignoredLossSummary == ignoredLossSummary
            && checked.node.untrackedPaths == node.untrackedPaths
            && checked.node.omittedFiles.isSubset(of: node.omittedFiles)
            && checked.node.pinnedInventory?.metadataCount == (node.pinnedInventory?.metadataCount ?? node.previewMetadataCount)
    }

    func confirmedInventory(isCancelled: () -> Bool) -> WorktreeRow? {
        guard let checked = prepareInventory(isCancelled: isCancelled), matchesPreviewLosses(checked) else { return nil }
        return checked
    }

    /// A first successful pin is a new offer, never approval of the failed one.
    func retryInventory(isCancelled: @escaping () -> Bool) -> WorktreeRow? {
        guard inventoryIssue != nil, node.pinnedInventory == nil else { return nil }
        var refreshed = self
        WorktreeCleanupCore.pinForDeletion(&refreshed.node, isCancelled: isCancelled)
        guard let pin = refreshed.node.pinnedInventory, !isCancelled() else { return nil }
        refreshed.inventoryIssue = nil
        refreshed.inventoryRetryFailed = false
        refreshed.individuallyApproved = false
        refreshed.sharedUseApproved = false
        refreshed.sizeUnavailable = false
        refreshed.deleteBytes = pin.allocatedBytes
        return refreshed
    }

    func preselectedForCleanup(now: Date = Date()) -> Bool {
        agentManaged && !checkingState && node.ownershipVerified && node.otherOwner == nil && node.filterReview == nil
            && finishedForCleanup && node.inMain && node.branch != mainBranch
            && node.branch != "main" && node.branch != "master" && !node.ignoredActivityIncomplete
            && verdict == .cleanMerged && snapshotWarning == nil && !isActive(now: now)
    }

    var cleanupState: String {
        warning ?? tx("Finished", "Terminado")
    }

    /// Callers only pass entries from git worktree list after dropping its primary checkout.
    static func isLinkedCopy(_ path: String, repo: String) -> Bool {
        CacheSourceSupport.absolutePath(path) == path && path != repo && !repo.hasPrefix(path + "/")
    }

    static func isAgentCopy(_ path: String, repo: String, codexHome: String) -> Bool {
        guard isLinkedCopy(path, repo: repo) else { return false }
        if path.hasPrefix(repo + "/.claude/worktrees/") { return true }
        guard let home = CacheSourceSupport.absolutePath(codexHome) else { return false }
        return path.hasPrefix(home + "/worktrees/")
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

    /// `busyKnown` false means process inspection failed: nothing can be proven idle, so every worktree that would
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
                      WorktreeRow.isLinkedCopy(node.path, repo: row.repoRoot),
                      context.sameVolumeAsHome(node.path) else { return nil }
                let usage = context.busyPaths(for: node.path)
                let idle = usage.map { paths in !paths.contains { CacheSourceSupport.contains($0, in: node.path) } } ?? false
                return WorktreeRow(repoRoot: row.repoRoot, mainBranch: row.mainBranch,
                                   node: idle ? node : Self.assumeBusy(node),
                                   agentManaged: WorktreeRow.isAgentCopy(node.path, repo: row.repoRoot, codexHome: codexHome))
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
    /// Whole checkouts deleted after saving a Git snapshot.
    var deletions: [WorktreeRow] = []
    /// Copies whose dependency and cache folders are emptied; the copy, its code and its changes stay.
    var empty: [WorktreeRow] = []
    var otherDeletionRoots: [String] = []

    static func make(_ rows: [WorktreeRow], actions: [String: WorktreeAction]) -> WorktreePlan {
        var plan = WorktreePlan()
        for r in rows {
            let a = actions[r.id] ?? .none
            guard a != .none, r.allows(a) else { continue }
            if a == .empty { plan.empty.append(r) }
            else { plan.deletions.append(r) }
        }
        return plan
    }

    var isEmpty: Bool { deletions.isEmpty && empty.isEmpty }
    var rows: [WorktreeRow] { deletions + empty }
    var roots: [String] {
        WorktreeSizing.union(deletions.map(\.id) + empty.flatMap { $0.regenerable.map(\.path) })
    }

    var affectedRoots: [String] { deletions.map(\.id) + empty.flatMap { $0.regenerable.map(\.path) } }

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
        var problems: [String] = []
        var integrityWarnings: [String] = []
        var deletedBytes: [String: Int64] = [:]
        /// What saving the work of each worktree took in its repository and in Cala's private copy.
        var backupBytes: [String: Int64] = [:]
        var reasons: [String: String] = [:]
        var nextSteps: [String: CleanupNextStep] = [:]
        /// Stopped by the last check, so nothing was deleted even though the deletion phase had begun.
        var keptBeforeUnlink = Set<String>()
    }

    /// Why an approved worktree cannot be deleted right now because of who is using it.
    static func usageProblem(_ row: WorktreeRow, snapshot: WorktreeProcessUsage?,
                             home: String) -> (reason: String, next: CleanupNextStep) {
        guard let snapshot, !snapshot.ownInspectionFailed else { return (CleanupUse.notChecked, .scanAgain) }
        let new = snapshot.users(in: row.id).subtracting(row.isInUse ? row.processUsers : [])
        if !new.isEmpty { return (CleanupUse.inUse(by: new), .free(new)) }
        return (tx("Who can use this folder changed after the scan.", "Cambió quién puede usar esta carpeta después del análisis."), .scanAgain)
    }

    /// Where Cala remembers the copies it moved to the Trash.
    static var trashLogURL: URL {
        let directory = AppPaths.isRunningTests ? AppPaths.logDirectory : AppPaths.supportDirectory
        return directory.appendingPathComponent("trashed-worktrees.json")
    }

    static func run(_ plan: WorktreePlan, busyDirs: [String]?) -> Outcome {
        run(plan, usage: { _ in busyDirs })
    }

    static func approvedUsage(_ row: WorktreeRow, snapshot: WorktreeProcessUsage?,
                              home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> Set<WorktreeProcessUsage.Owner>? {
        // A shared-location warning covers only the logins named by that scan.
        // It cannot approve a failure to inspect our own processes or a new writer.
        guard let snapshot, !snapshot.ownInspectionFailed,
              snapshot.sharedUsers(in: row.id, home: home) == (row.sharedUseApproved ? row.sharedAccess.users : []) else { return nil }
        let current = snapshot.users(in: row.id)
        if current.isEmpty { return [] }
        guard row.isInUse, current.isSubset(of: row.processUsers) else { return nil }
        return current
    }

    static func runLive(_ plan: WorktreePlan, captureUsage: @escaping () -> WorktreeProcessUsage?, allowTermination: Bool,
                        recoveryLog: URL, shouldStart: ((WorktreeRow) -> Bool)? = nil,
                        progress: ((CleanupDeletionUpdate) -> Void)? = nil,
                        home: String = FileManager.default.homeDirectoryForCurrentUser.path,
                        entryOwner: @escaping (String, uid_t) -> uid_t = { _, uid in uid },
                        didFinish: ((WorktreeRow, Bool, Int64, String?, Bool) -> Void)? = nil) -> Outcome {
        let rows = Dictionary(plan.deletions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var refusals: [String: (reason: String, next: CleanupNextStep)] = [:]
        return run(plan, usage: { path in
            let snapshot = captureUsage()
            guard let row = rows[path] else { return nil }
            guard let usage = approvedUsage(row, snapshot: snapshot, home: home) else {
                refusals[path] = usageProblem(row, snapshot: snapshot, home: home)
                return nil
            }
            guard !usage.isEmpty else { return [] }
            guard allowTermination, row.processUsers.allSatisfy(\.canTerminate) else {
                refusals[path] = (CleanupUse.inUse(by: usage), .free(usage))
                return nil
            }
            let matches = WorktreeCleanupCore.matchesScan(row.node) && row.node.ownershipVerified && row.node.otherOwner == nil
            if matches { progress?(.phase(.closing)) }
            // Nothing may run between this look at the folder and the signal: a swapped folder has other users.
            guard matches, WorktreeDirectoryID.read(path) == row.node.identity else {
                refusals[path] = (CleanupWindowText.worktreeChanged, .scanAgain)
                return nil
            }
            guard WorktreeProcessUsage.terminate(usage) else {
                refusals[path] = (CleanupUse.notClosed(usage), .closeApps)
                return nil
            }
            progress?(.phase(.checking))
            return []
        }, finishedOnly: true, home: home, recoveryLog: recoveryLog, shouldStart: shouldStart, progress: progress,
           confirmIdleBeforeUnlink: { row in
               let snapshot = captureUsage()
               let usage = approvedUsage(row, snapshot: snapshot, home: home)
               if usage == [] { return true }
               refusals[row.id] = usage.map { (CleanupUse.inUse(by: $0), .free($0)) } ?? usageProblem(row, snapshot: snapshot, home: home)
               return false
           }, refusal: { refusals[$0] }, entryOwner: entryOwner, didFinish: didFinish)
    }

    static func run(_ plan: WorktreePlan, busy: @escaping () -> [String]?, finishedOnly: Bool = false) -> Outcome {
        run(plan, usage: { _ in busy() }, finishedOnly: finishedOnly)
    }

    static func run(_ plan: WorktreePlan, usage: @escaping (String) -> [String]?,
                    finishedOnly: Bool = false, home: String = FileManager.default.homeDirectoryForCurrentUser.path,
                    recoveryLog: URL? = nil, shouldStart: ((WorktreeRow) -> Bool)? = nil,
                    progress: ((CleanupDeletionUpdate) -> Void)? = nil,
                    confirmIdleBeforeUnlink: ((WorktreeRow) -> Bool)? = nil,
                    refusal: @escaping (String) -> (reason: String, next: CleanupNextStep)? = { _ in nil },
                    entryOwner: @escaping (String, uid_t) -> uid_t = { _, uid in uid },
                    didFinish: ((WorktreeRow, Bool, Int64, String?, Bool) -> Void)? = nil) -> Outcome {
        var out = Outcome()
        let unavailable = tx("The worktree is in use or unavailable.", "El worktree está en uso o no está disponible.")
        for proposed in plan.deletions {
            guard shouldStart?(proposed) != false else { return out }
            var problem: String?
            var deleted = false
            var keptBeforeUnlink = false
            var bytes: Int64 = 0, reported: Int64 = 0, backup: Int64 = 0
            defer {
                out.deletedBytes[proposed.id] = bytes
                if backup > 0 { out.backupBytes[proposed.id] = backup }
                out.reasons[proposed.id] = problem
                if !deleted {
                    out.nextSteps[proposed.id] = refusal(proposed.id)?.next ?? CleanupNextStep.after(problem ?? "")
                    if keptBeforeUnlink { out.keptBeforeUnlink.insert(proposed.id) }
                }
                didFinish?(proposed, deleted, bytes, problem, keptBeforeUnlink)
            }
            func recordProblem(_ reason: String, note: String? = nil) {
                problem = reason
                out.problems.append(note ?? reason)
            }
            let path = proposed.id
            guard proposed.statusBlock == nil, !proposed.inventoryRetryFailed, proposed.sharedAccess.users.isEmpty || proposed.sharedUseApproved,
                  !proposed.requiresIndividualApproval || proposed.individuallyApproved else {
                let reason = proposed.verificationReason ?? proposed.warning ?? unavailable
                recordProblem(reason, note: proposed.displayName + " · " + reason)
                continue
            }
            let row = proposed
            // Only the copy named in the confirmation may bypass the idle check.
            let approvedBusy = finishedOnly && row.isInUse
            func checkedUsage() -> [String]? {
                guard let paths = usage(path) else { return nil }
                if !approvedBusy && paths.contains(where: { CacheSourceSupport.contains($0, in: path) }) { return nil }
                return paths
            }
            guard CleanupFS.allowedPath(path, home: home) == path,
                  !finishedOnly || (row.canDelete && row.node.pinnedInventory != nil && !row.checkingState && !row.measuringSize),
                  let busyDirs = checkedUsage() else {
                let reason = refusal(path)?.reason ?? row.processOwner.map { $0.label + " · " + tx("Could not safely close this process.", "No se pudo cerrar el proceso de forma segura.") } ?? unavailable
                let note: String? = if confirmIdleBeforeUnlink != nil { row.displayName + ": " + reason }
                    else { row.processOwner.map { _ in row.displayName + " · " + reason } }
                recordProblem(reason, note: note)
                continue
            }
            let issue = WorktreeCleanupCore.remove(row.node, repoRoot: row.repoRoot, confirmed: true,
                busyDirs: busyDirs, finishedOnly: finishedOnly, approvedBusy: approvedBusy,
                approvedLocked: finishedOnly && row.isLocked, approvedUnverified: finishedOnly && row.isUnverified, approvedLoss: row.snapshotWarning != nil,
                checkAvailability: {
                    guard CleanupFS.sameVolumeAsHome(path, home: home),
                          WorktreeDirectoryID.read(path) == row.node.identity else {
                        throw WorktreeCleanupError(message: unavailable)
                    }
                }, beforeFirstUnlink: {
                    guard confirmIdleBeforeUnlink?(row) != false else {
                        throw WorktreeCleanupError(message: refusal(path)?.reason ?? unavailable)
                    }
                }, keptBeforeUnlink: { keptBeforeUnlink = true }, afterPublish: { ref in
                    guard let recoveryLog else { return }
                    do { try CleanupBackups.remember(repo: row.repoRoot, ref: ref, trashLog: recoveryLog) }
                    catch {
                        throw WorktreeCleanupError(message: tx("Could not record where to recover this backup. The worktree was kept.",
                                                                "No se pudo registrar dónde recuperar la copia. Se conservó el worktree."))
                    }
                }, deletionRoots: plan.affectedRoots + plan.otherDeletionRoots,
                   bundleSupport: recoveryLog?.deletingLastPathComponent(), warnings: { out.problems.append($0) },
                   integrityFailure: { out.integrityWarnings.append($0) },
                   progress: progress, recordDeletedBytes: {
                       bytes += $0
                       if bytes - reported >= 4_000_000 { reported = bytes; progress?(.bytesDeleted(bytes, total: 0)) }
                   }, recordBackupBytes: { backup += $0 }, entryOwner: entryOwner)
            if let issue {
                let note = CleanupText.worktreeProblem(issue)
                let prefix = row.node.name + ": "
                recordProblem(note.hasPrefix(prefix) ? String(note.dropFirst(prefix.count)) : note, note: note)
            } else {
                deleted = true
                out.removed.append(path)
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
    static func projectPaths(extra: [String], home: String = FileManager.default.homeDirectoryForCurrentUser.path,
                             isCancelled: () -> Bool = { Task.isCancelled }) -> [String] {
        guard !isCancelled() else { return [] }
        let fm = FileManager.default
        var out: [String] = []
        if let size = (try? fm.attributesOfItem(atPath: home + "/.claude.json")[.size] as? NSNumber)?.intValue, size < 40_000_000,
           let data = fm.contents(atPath: home + "/.claude.json"),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let projects = obj["projects"] as? [String: Any] {
            out += projects.keys
        }
        guard !isCancelled() else { return [] }
        if let toml = try? String(contentsOfFile: home + "/.codex/config.toml", encoding: .utf8) {
            out += ProjectDiscovery.codexConfigPaths(toml)
        }
        for root in extra {
            guard !isCancelled() else { return [] }
            out += ProjectsCore.configuredCloneCandidates([root])
        }
        var seen = Set<String>(), result: [String] = []
        for path in out {
            guard !isCancelled() else { return [] }
            var isDir: ObjCBool = false
            if path.hasPrefix("/"), fm.fileExists(atPath: path + "/.git"),
               fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue, seen.insert(path).inserted {
                result.append(path)
            }
        }
        return result
    }

    /// The last barrier holds our own traversal descriptors. Inspect other processes only.
    static func busyPaths(for path: String) -> [String]? {
        busyPaths(for: path, includeSelf: false)
    }

    static func busyPaths(for path: String, includeSelf: Bool,
                          processUsage: (Bool) -> WorktreeProcessUsage? = { WorktreeProcessUsage.capture(includeSelf: $0) }) -> [String]? {
        guard let identity = CleanupFS.Identity.read(path), [S_IFDIR, S_IFREG].contains(identity.type),
              let usage = processUsage(includeSelf), !usage.ownInspectionFailed, usage.sharedUsers(in: path, home: FileManager.default.homeDirectoryForCurrentUser.path).isEmpty,
              CleanupFS.Identity.read(path) == identity else { return nil }
        return usage.owner(in: path) == nil ? [] : [path]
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

    init(checked: Int, total: Int) {
        self = checked == 0 ? .off : checked == total ? .on : .mixed
    }
}

enum CleanupFilter: CaseIterable {
    case safe, all

    var title: String {
        switch self {
        case .safe: return tx("Safe", "Seguros")
        case .all: return tx("All", "Todos")
        }
    }
}

enum CleanupWindowText {
    static var unverified: String { tx("Could not verify", "No se pudo verificar") }
    static var calculating: String { tx("Measuring…", "Midiendo…") }
    static var temporary: String { tx("Temporary files", "Archivos temporales") }
    static var conversations: String { tx("AI conversations", "Conversaciones con IA") }
    static var programming: String { tx("Development", "Programación") }
    static var dependencies: String { tx("Project dependencies", "Dependencias de proyectos") }
    static var searchProjects: String { tx("Search for projects in another folder…", "Buscar proyectos en otra carpeta…") }
    static var recoverWorktree: String { tx("Recover a worktree…", "Recuperar un worktree…") }
    static var freeUp: String { tx("Free up", "Liberar") }
    static var cancel: String { tx("Cancel", "Cancelar") }
    static var done: String { tx("Done", "Listo") }

    static var worktreeChanged: String { tx("It changed after the scan.", "Cambió después del análisis.") }

    static func age(_ date: Date, now: Date = Date()) -> String {
        let seconds = Int(max(0, now.timeIntervalSince(date)))
        switch seconds {
        case ..<60: return tx("just now", "ahora mismo")
        case ..<3600:
            let minutes = seconds / 60
            return tx("\(minutes) min ago", "hace \(minutes) min")
        case ..<86_400:
            let hours = seconds / 3600
            return hours == 1 ? tx("1 hour ago", "hace 1 hora") : tx("\(hours) hours ago", "hace \(hours) horas")
        default:
            let days = seconds / 86_400
            return days == 1 ? tx("1 day ago", "hace 1 día") : tx("\(days) days ago", "hace \(days) días")
        }
    }
}

extension CleanupRow {
    var isCodexHistory: Bool { id.hasPrefix("agentHistory:codex:") }
    var isClaudeHistory: Bool { id.hasPrefix("agentHistory:claude:") }

    var browserCategoryID: String? {
        guard source == .browsers, let bundleID = requiresClosedApps.first,
              let category = BrowserCacheCategory(rowID: id) else { return nil }
        return "browser:" + bundleID + ":" + category.rawValue
    }

    var needsExtraReview: Bool {
        source == .docker || (conversationFilter != nil && !isClaudeHistory)
    }

    var canOfferCleanup: Bool {
        if awaitingClaims && conversationFilter != nil { return true }
        guard operation != .none, isEligible, isMeasuring || (estimate != nil && deletionObstacle == nil) else { return false }
        // Progressive tool previews reserve paths before the cache format and ownership are known.
        if source == .toolCaches && isMeasuring && discovery != nil && identities.isEmpty { return false }
        return isSelectable || needsDependencyInventory || (source == .projects && isMeasuring)
    }

    /// Why deletion would refuse this row whatever the owner confirms. It is shown without a checkbox.
    var deletionObstacle: String? {
        if let blockedReason { return blockedReason }
        if let openAppReason { return openAppReason }
        // Browsers quit through their own session, and conversations are checked and kept one by one.
        guard source != .browsers, conversationItems == nil else { return nil }
        if usageInspectionFailed { return CleanupUse.notChecked }
        let protected = processUsers.filter { !$0.canTerminate }
        return protected.isEmpty ? nil : CleanupUse.inUse(by: protected)
    }

    var isShownBlocked: Bool {
        belongsInCleanupWindow && !isMeasuring && !awaitingClaims && deletionObstacle != nil
    }

    func staysWithin(_ old: CleanupRow) -> Bool {
        guard source == old.source, safety == old.safety, warning == old.warning,
              sharedAccess.users == old.sharedAccess.users, processUsers.isSubset(of: old.processUsers),
              !isUnverified || old.isUnverified, conversationFilter == old.conversationFilter,
              Set(CleanupRules.operationRoots(self)).isSubset(of: Set(CleanupRules.operationRoots(old))),
              identities.allSatisfy({ old.identities[$0.key] == $0.value }),
              dockerVolumeCreation.allSatisfy({ old.dockerVolumeCreation[$0.key] == $0.value }) else { return false }
        switch (operation, old.operation) {
        case let (.emptyContents(_, keep), .emptyContents(_, previous)) where keep == previous: break
        case (.removeItems, .removeItems): break
        case let (.commands(now), .commands(before)) where Set(now).isSubset(of: Set(before)): break
        default: guard operation == old.operation else { return false }
        }
        if let items = conversationItems {
            guard let previous = old.conversationItems else { return false }
            let byID = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            guard items.allSatisfy({ byID[$0.id] == $0 }) else { return false }
        } else if old.conversationItems != nil { return false }
        return dependencyFolders.allSatisfy { folder in
            old.dependencyFolders.contains {
                guard $0.path == folder.path, $0.identity == folder.identity, $0.verifiedLock == folder.verifiedLock else { return false }
                guard let before = $0.pinnedInventory, let after = folder.pinnedInventory else { return $0 == folder }
                return before.covers(after)
            }
        }
    }

    var confirmationName: String {
        if isCodexHistory { return "Codex" }
        if isClaudeHistory { return "Claude Code" }
        if let projectName, projectName != title { return "\(projectName) · \(title)" }
        return title
    }

    var isGoCache: Bool { source == .toolCaches && id.contains("go") }

    var belongsInCleanupWindow: Bool {
        switch source {
        case .agentHistory: return conversationFilter != nil
        case .browsers, .xcode, .toolCaches, .docker, .projects:
            return operation != .none || blockedReason != nil || isMeasuring
        default: return false
        }
    }
}

enum CleanupItem {
    case offer(CleanupRow)
    case worktree(WorktreeRow)

    var id: String {
        switch self {
        case .offer(let row): return row.id
        case .worktree(let row): return row.id
        }
    }

    var recommended: Bool {
        switch self {
        case .offer(let row):
            return row.isRecommended && row.warning == nil && !row.isUnverified && !row.needsExtraReview
        case .worktree(let row): return row.preselectedForCleanup()
        }
    }

    var pending: Bool {
        switch self {
        case .offer(let row): return row.isMeasuring
        case .worktree(let row): return row.checkingState || row.measuringSize
        }
    }

    /// What deleting it gives back, which is what the title, the sections and the rows add up.
    var bytes: Int64? {
        switch self {
        case .offer(let row): return row.estimate?.bytes
        case .worktree(let row): return row.deleteBytes == nil ? nil : row.netDeleteBytes
        }
    }

    var selectionID: String {
        if case .offer(let row) = self { return row.browserCategoryID ?? row.id }
        return id
    }

    func matchesSharedSelection(_ other: Self) -> Bool {
        guard id == other.id, sharedAccess.sameReachability(as: other.sharedAccess) else { return false }
        switch (self, other) {
        case let (.offer(a), .offer(b)):
            return a.source == b.source && a.paths == b.paths && a.measureRoots == b.measureRoots
                && a.identities == b.identities && a.operation == b.operation && a.warning == b.warning
                && a.canonicalSelectionRoots == b.canonicalSelectionRoots
                && a.conversationFilter == b.conversationFilter && a.conversationItems == b.conversationItems
                && a.dependencyFolders == b.dependencyFolders && a.revealPath == b.revealPath
                && !a.usageInspectionFailed && !b.usageInspectionFailed
        case let (.worktree(a), .worktree(b)):
            return a.repoRoot == b.repoRoot && a.node.identity == b.node.identity
                && a.node.head == b.node.head && a.node.adminPath == b.node.adminPath
                && WorktreeCleanupCore.sameRegistration(a.node.adminInventory, b.node.adminInventory) && a.node.pinnedInventory == b.node.pinnedInventory
                && a.node.lockIdentity == b.node.lockIdentity && a.warning == b.warning
                && !a.usageUnknown && !b.usageUnknown
        default:
            return false
        }
    }

    func visible(in filter: CleanupFilter) -> Bool {
        switch self {
        case .offer(let row):
            guard row.canOfferCleanup, filter == .all || (!row.awaitingClaims && !row.needsCacheInventory) else { return false }
            if let age = row.conversationFilter { return filter == .all || (age.isSafe && !row.isUnverified && row.sharedAccess.users.isEmpty && row.processUsers.isEmpty) }
            return filter == .all || (row.safety == .safe && row.recognized && row.warning == nil
                && !row.isUnverified && row.sharedAccess.users.isEmpty && row.processUsers.isEmpty)
        case .worktree(let row):
            return filter == .all || (row.preselectedForCleanup() && row.warning == nil)
        }
    }
}

struct CleanupNode: Identifiable {
    enum Kind { case section, group, worktreeProject, dependencyProject, item }

    let id: String
    var title: String
    var kind: Kind = .item
    var subtitle: String? = nil
    var date: String? = nil
    var status: CleanupStatus? = nil
    var facts: [CleanupStatus] = []
    var detail: String? = nil
    var noteSymbol = "info.circle"
    var projectPrefix: String? = nil
    var childCount: String? = nil
    var removalResults: [CleanupStatus] = []
    var help: String? = nil
    var showsAgePicker = false
    var hasOtherAges = false
    var children: [Self] = []
    var item: CleanupItem? = nil
    var groupedItems: [CleanupItem] = []

    var displayTitle: String {
        projectPrefix.map { "\($0) › \(title)" } ?? title
    }

    var removalDetail: String? {
        guard !removalResults.isEmpty else { return nil }
        return removalResults.map { "\($0.label) · \($0.detail ?? "")" }.joined(separator: "\n")
    }

    var rowStatus: CleanupStatus? { removalResults.first { $0.tone == .danger } ?? removalResults.first ?? status }
    var hasUnbackedLoss: Bool {
        switch item {
        case .worktree(let row): return row.hasUnbackedLoss
        case .offer(let row): return row.hasUnbackedLoss
        case nil: return false
        }
    }

    var showsLossLabel: Bool {
        hasUnbackedLoss && rowStatus?.label.localizedCaseInsensitiveContains(tx("not backed up", "sin copia")) != true
            && rowStatus?.label != tx("No backup", "Sin copia")
    }
    var inlineDetail: String? { removalDetail ?? (kind == .item ? blockedDetail : detail) }

    /// A row without a checkbox says why under its name, unless its status already says the same.
    private var blockedDetail: String? {
        // The status can be about something else, for example a lock, which alone does not block it.
        guard diagnostic, let reason = detail ?? status?.detail, reason != status?.label else { return nil }
        return reason
    }

    var checking: Bool {
        if case .worktree(let row) = item { return row.checkingState }
        return false
    }

    var diagnostic = false
    var diagnosticSharedAccess: CleanupSharedAccess?
    var rowSharedAccess: CleanupSharedAccess? { item?.sharedAccess ?? diagnosticSharedAccess }
    var cachedItems: [CleanupItem]?
    var selectableItems: [CleanupItem]?
    var items: [CleanupItem] { cachedItems ?? (item.map { [$0] } ?? groupedItems + children.flatMap(\.items)) }

    static func bulkItems(_ items: [CleanupItem]) -> [CleanupItem] {
        items.filter {
            guard $0.sharedAccess.users.isEmpty else { return false }
            switch $0 {
            case .worktree(let row): return !row.requiresIndividualApproval && row.canSelectForCleanup
            case .offer(let row): return row.canOfferCleanup
            }
        }
    }

    func cachingAggregates() -> Self {
        var node = self
        node.children = children.map { $0.cachingAggregates() }
        let leaves = item.map { [$0] } ?? groupedItems + node.children.flatMap(\.items)
        node.cachedItems = leaves
        node.selectableItems = Self.bulkItems(leaves)
        if id == "worktrees" || id == "dependencies" { node.childCount = String(node.leafCount) }
        return node
    }
    /// Every row under this one, also those that cannot be selected.
    private var leafCount: Int { children.isEmpty ? 1 : children.reduce(0) { $0 + $1.leafCount } }
    var canExpand: Bool { !children.isEmpty }
    var expandableNodes: [Self] { (canExpand ? [self] : []) + children.flatMap(\.expandableNodes) }

    func filtered(_ filter: CleanupFilter) -> Self? {
        if filter == .safe, rowSharedAccess?.users.isEmpty == false { return nil }
        if diagnostic { return filter == .all || removalDetail != nil ? self : nil }
        if let item { return item.visible(in: filter) || removalDetail != nil ? self : nil }
        var node = self
        node.groupedItems = groupedItems.filter { $0.visible(in: filter) }
        node.children = children.compactMap { $0.filtered(filter) }
        switch kind {
        case .worktreeProject:
            let count = node.children.count
            node.childCount = count == 1 ? tx("1 worktree", "1 worktree") : tx("\(count) worktrees", "\(count) worktrees")
        case .dependencyProject:
            let count = node.children.count
            node.childCount = count == 1 ? tx("1 folder", "1 carpeta") : tx("\(count) folders", "\(count) carpetas")
        default: break
        }
        if !groupedItems.isEmpty, !node.groupedItems.isEmpty {
            node.status = Self.categoryStatus(node.groupedItems)
            node.facts = node.groupedItems.flatMap { item in
                if case .offer(let row) = item { return row.cleanupFacts }
                return []
            }.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
        }
        return node.canExpand || !node.groupedItems.isEmpty || hasOtherAges || removalDetail != nil ? node : nil
    }

    private static func categoryStatus(_ items: [CleanupItem]) -> CleanupStatus? {
        let rows = items.compactMap { item -> CleanupRow? in
            if case .offer(let row) = item { return row }
            return nil
        }
        if let active = rows.first(where: { $0.activeUser != nil }) { return active.cleanupFacts.first }
        if let unchecked = rows.first(where: \.isUnverified) { return unchecked.cleanupFacts.first }
        if items.allSatisfy(\.recommended) { return rows.first?.cleanupFacts.first }
        return .rebuilds()
    }

    func suppressingDefaults(in unchecked: Set<String>) -> [String] {
        if unchecked.contains(id) { return items.map(\.id) }
        return children.flatMap { $0.suppressingDefaults(in: unchecked) }
    }
}

struct CleanupSizeLabel {
    let total: String
    let selected: String?
    let isFullySelected: Bool

    var totalRemainder: String { tx("of \(total)", "de \(total)") }
    var compactTotalRemainder: String { "/\(total)" }

    init?(items: [CleanupItem], isSelected: (CleanupItem) -> Bool) {
        guard let total = Self.size(of: items) else { return nil }
        let markedItems = items.filter(isSelected)
        self.total = total
        isFullySelected = markedItems.count == items.count
        selected = isFullySelected ? nil : Self.size(of: markedItems)
    }

    private static func size(of items: [CleanupItem]) -> String? {
        let measurements = items.compactMap(\.bytes)
        guard !measurements.isEmpty else { return nil }
        let approximate = items.contains { item in
            switch item {
            case .offer(let row): return row.estimate?.kind != .exact
            // The preview counts every file, also those that share space with others.
            case .worktree(let row): return row.deleteBytes == nil || row.node.previewMetadataCount != nil
            }
        }
        return (approximate ? "≈ " : "") + diskBytes(measurements.reduce(0, +))
    }
}

struct CleanupExpansion {
    private var bulkExpansion: Bool?
    private var choices: [String: Bool] = [:]

    func isExpanded(_ node: CleanupNode) -> Bool {
        choices[node.id] ?? bulkExpansion ?? true
    }

    mutating func toggle(_ node: CleanupNode) {
        choices[node.id] = !isExpanded(node)
    }

    func allExpanded(_ nodes: [CleanupNode]) -> Bool {
        !nodes.isEmpty && nodes.allSatisfy(isExpanded)
    }

    mutating func toggleAll(_ nodes: [CleanupNode]) {
        guard !nodes.isEmpty else { return }
        bulkExpansion = !allExpanded(nodes)
        choices.removeAll()
    }
}

struct CleanupSummary: Equatable {
    var freed: Int64
    var estimatedFreed: Int64 = 0
    var isProvisional = false
    var incomplete = false

    var displaySize: String? {
        guard !incomplete else { return nil }
        let size = diskBytes(freed + estimatedFreed)
        return estimatedFreed > 0 ? "≈ " + size : size
    }

    var title: String {
        guard let size = displaySize else { return tx("Size unavailable", "Tamaño no disponible") }
        return tx("Free up \(size)", "Liberas \(size)")
    }

    var provisionalLine: String? {
        guard isProvisional else { return nil }
        return tx("Still measuring the selected items.", "Todavía se está midiendo la selección.")
    }
}

struct CleanupConfirmation: Identifiable {
    let id = UUID()
    let total: CleanupSummary
    let count: Int
    let worktreeCount: Int
    let itemsWithLosses: Int
    let backupNotice: String?
    let approvedBrowserIDs: Set<String>
    private let quitNames: [(name: String, processes: Int)]
    let sharedNotice: String?
    /// The tags of each Docker image that has several, one image per line.
    let imageTags: [String]

    init(offers: [CleanupRow], worktrees: [WorktreeRow], total: CleanupSummary, apps: [RunningAppInfo] = [],
         accountName: (uid_t) -> String? = CleanupSharedAccess.accountName) {
        self.total = total
        worktreeCount = worktrees.count
        backupNotice = WorktreeRow.backupNote(worktrees.reduce(0) { $0 + $1.backupHeld })
        count = worktrees.count + Set(offers.map { CleanupItem.offer($0).selectionID }).count
        itemsWithLosses = worktrees.filter(\.hasUnbackedLoss).count
            + Set(offers.filter(\.hasUnbackedLoss).map { CleanupItem.offer($0).selectionID }).count

        let shared = (offers.map(CleanupItem.offer) + worktrees.map(CleanupItem.worktree)).filter { !$0.sharedAccess.users.isEmpty }
        if shared.isEmpty {
            sharedNotice = nil
        } else {
            let count = Set(shared.map(\.selectionID)).count
            let accounts = Set(shared.flatMap { $0.sharedAccess.users })
            let names = CleanupSharedAccess.names(for: accounts, lookup: accountName)
            sharedNotice = accounts.count == 1
                ? tx("In shared folders (\(count)): if \(names) is using them, they will stop working for that account.",
                     "En carpetas compartidas (\(count)): si \(names) los está usando, dejarán de funcionarle.")
                : tx("In shared folders (\(count)): if \(names) are using them, they will stop working for those accounts.",
                     "En carpetas compartidas (\(count)): si \(names) los están usando, dejarán de funcionarles.")
        }
        imageTags = offers.flatMap { row -> [String] in
            guard case let .commands(commands) = row.operation else { return [] }
            return commands.filter { $0.imageID != nil }.map { $0.arguments.dropFirst(3).joined(separator: ", ") }
        }
        let openBrowsers = offers.map { ($0.title, $0.openBrowserIDs(apps)) }.filter { !$0.1.isEmpty }
        approvedBrowserIDs = Set(openBrowsers.flatMap { $0.1 })
        // Conversation rows never close processes; their open conversations are kept instead.
        let users = worktrees.map(\.processUsers) + offers.filter { $0.conversationItems == nil }.map(\.processUsers)
        let processes = Dictionary(grouping: users.filter { $0.allSatisfy(\.canTerminate) }.joined(), by: \.cleanupName)
            .mapValues { Set($0.map(\.pid)).count }
        quitNames = Set(openBrowsers.map { $0.0 } + processes.keys).sorted().map { ($0, processes[$0] ?? 1) }
    }

    var title: String {
        guard !total.isProvisional, let size = total.displaySize else { return tx("Free up space?", "¿Liberar espacio?") }
        return tx("Free up \(size)?", "¿Liberar \(size)?")
    }

    var deletionNotice: String {
        // Worktrees leave a copy that can be recovered, so "permanently" would not be true for them.
        guard worktreeCount == 0 else {
            return count == 1
                ? tx("1 item will be deleted. It won’t go to the Trash.", "Se borrará 1 elemento. No irá a la Papelera.")
                : tx("\(count) items will be deleted. They won’t go to the Trash.", "Se borrarán \(count) elementos. No irán a la Papelera.")
        }
        return count == 1
            ? tx("1 item will be permanently deleted.", "Se borrará 1 elemento para siempre.")
            : tx("\(count) items will be permanently deleted.", "Se borrarán \(count) elementos para siempre.")
    }

    var recoveryNotice: String? {
        guard worktreeCount > 0 else { return nil }
        let days = Int(CleanupBundle.lifetime / 86_400)
        return worktreeCount == 1
            ? tx("For \(days) days you can recover the changes and commits of 1 worktree.",
                 "Durante \(days) días puedes recuperar los cambios y commits de 1 worktree.")
            : tx("For \(days) days you can recover the changes and commits of \(worktreeCount) worktrees.",
                 "Durante \(days) días puedes recuperar los cambios y commits de \(worktreeCount) worktrees.")
    }

    var lossNotice: String? {
        guard itemsWithLosses > 0 else { return nil }
        return itemsWithLosses == 1
            ? tx("1 has files without a backup that will be lost.", "1 tiene archivos sin copia que se perderán.")
            : tx("\(itemsWithLosses) have files without a backup that will be lost.",
                 "\(itemsWithLosses) tienen archivos sin copia que se perderán.")
    }

    var imageTagsNotice: String? {
        guard !imageTags.isEmpty else { return nil }
        return imageTags.count == 1
            ? tx("1 Docker image has several tags. All of them will be deleted:",
                 "1 imagen de Docker tiene varias etiquetas. Se borrarán todas:")
            : tx("\(imageTags.count) Docker images have several tags. All of them will be deleted:",
                 "\(imageTags.count) imágenes de Docker tienen varias etiquetas. Se borrarán todas:")
    }

    var processQuitNotice: String? {
        guard !quitNames.isEmpty else { return nil }
        var names = quitNames.prefix(3).map { name, processes in
            let singleLine = name.components(separatedBy: .controlCharacters).joined(separator: " ")
            let short = singleLine.count > 30 ? String(singleLine.prefix(29)) + "…" : singleLine
            return processes > 1 ? "\(short) (\(processes))" : short
        }.joined(separator: ", ")
        let remaining = quitNames.count - 3
        if remaining > 0 { names += tx(" and \(remaining) more", " y \(remaining) más") }
        return tx("Cala will quit: \(names) (unsaved work may be lost).",
                  "Cala cerrará: \(names) (se puede perder lo no guardado).")
    }
}

struct CleanupResult: Identifiable {
    let id = UUID()
    var freed: Int64
    var browserIssues: [BrowserCleanupIssue]
    var skipped: Int
    /// Of those, the ones that failed. What was kept on purpose already says why.
    var failed: Int? = nil
    var cleanupNotes: [String] = []
    var integrityWarnings: [String] = []
    var breakdown: CleanupDeletionBreakdown? = nil
    var title: String { CleanupWindowText.done }
    var measured = true
    var freedText: String {
        guard measured else { return tx("Could not measure the space freed.", "No se pudo medir el espacio liberado.") }
        let size = diskBytes(freed)
        return tx("Freed \(size)", "Liberaste \(size)")
    }
    var notes: [String] {
        var lines: [String] = []
        lines += cleanupNotes
        lines += browserIssues.map(\.message).sorted()
        let failed = failed ?? skipped
        if failed == 1 {
            lines.append(tx("1 item could not be fully deleted.", "No se pudo eliminar 1 elemento por completo."))
        } else if failed > 1 {
            lines.append(tx("\(failed) items could not be fully deleted.",
                            "No se pudieron eliminar \(failed) elementos por completo."))
        }
        return lines
    }
}

struct CleanupScanReuse {
    enum Trigger { case reopen, manual, cleanup }

    private var completedAt: Date?

    mutating func shouldStart(_ trigger: Trigger, windowOpen: Bool, busy: Bool, scanning: Bool,
                              now: Date = Date()) -> Bool {
        if trigger == .cleanup { completedAt = nil }
        guard windowOpen, !busy, !scanning else { return false }
        if trigger == .reopen, let completedAt, now.timeIntervalSince(completedAt) <= 30 * 60 {
            return false
        }
        completedAt = nil
        return true
    }

    mutating func finished(at date: Date = Date()) { completedAt = date }
    mutating func invalidate() { completedAt = nil }
}

final class CleanupSizeObservation: ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
}

private extension CleanupSourceID {
    var cleanupSection: String {
        switch self {
        case .browsers: return "temporary"
        case .agentHistory: return "conversations"
        case .worktrees: return "worktrees"
        default: return "programming"
        }
    }
}

final class CleanupModel: ObservableObject {
    static let shared = CleanupModel()

    private var worktreeRows: [WorktreeRow] = []
    var worktrees: [WorktreeRow] {
        get { worktreeRows }
        set {
            let marked = Set(actions.keys).union(pendingMarks.keys).union(sharedChoices.keys)
            let previous = worktreeRows.filter { marked.contains($0.id) }.map(CleanupItem.worktree)
            objectWillChange.send()
            worktreeRows = newValue
            worktreeIndices = Dictionary(newValue.enumerated().map { ($0.element.id, $0.offset) },
                                         uniquingKeysWith: { first, _ in first })
            invalidateOffers(in: ["worktrees"])
            reconcileSharedMarks(previous)
        }
    }

    private var offerRows: [CleanupRow] = []
    private var offerIndices: [String: Int] = [:]
    var rows: [CleanupRow] {
        get { offerRows }
        set {
            let marked = selected.union(pendingMarks.keys).union(sharedChoices.keys)
            let previous = offerRows.filter { marked.contains($0.id) }.map(CleanupItem.offer)
            objectWillChange.send()
            offerRows = newValue
            indexOffers()
            invalidateOffers()
            reconcileSharedMarks(previous)
        }
    }

    private func indexOffers() {
        offerIndices = Dictionary(offerRows.enumerated().map { ($0.element.id, $0.offset) },
                                  uniquingKeysWith: { first, _ in first })
        offerPathIndex = nil
    }

    func applyOfferSection(_ category: CleanupSourceID, _ batch: [CleanupRow]) {
        let preview = batch.first?.awaitingClaims == true
        guard !batch.isEmpty || offerRows.contains(where: { $0.source == category && $0.awaitingClaims }) else { return }
        CleanupTiming.measure("main apply offer section") {
            objectWillChange.send()
            offerRows.removeAll { $0.source == category && $0.awaitingClaims }
            offerRows += batch
            indexOffers()
            invalidateOffers(in: [category.cleanupSection])
            if !preview { restoreChoices() }
        }
    }

    @Published private(set) var backups: [CalaBackup] = []
    @Published private(set) var trashedCopies: [WorktreeTrashRecord] = []
    @Published private(set) var disk: DiskInfo?
    private var diskSequence = 0

    /// Shows a free-space reading unless a newer one (started later) was already shown. Main thread.
    func publishDisk(_ reading: DiskSpaceCache.Reading) {
        guard reading.sequence >= diskSequence else { return }
        diskSequence = reading.sequence
        if let info = reading.info, disk != info { disk = info }
    }
    let scanProgress = CleanupProgressObservation()
    var progress: CleanupScanProgress {
        get { scanProgress.value }
        set {
            let sections = ["worktrees", "conversations", "temporary", "programming"]
            let placeholders = Set(sections.filter { id in
                guard progress.loading(id) != newValue.loading(id) else { return false }
                return sectionParts.values.contains { parts in
                    guard let part = parts[id] else { return false }
                    return part.isEmpty || (part.first?.detail == nil && part.first?.items.isEmpty == true)
                }
            })
            if !placeholders.isEmpty { invalidateSections(placeholders) }
            scanProgress.value = newValue
        }
    }
    @Published private(set) var worktreeProblems: [WorktreeRepoProblem] = [] { didSet { invalidateSections(["scan-issues"]) } }
    private var enrichingWorktrees = false
    @Published private(set) var scanningWorktrees = false
    @Published private(set) var scanningRows = false
    @Published private(set) var discoveringConversations = true
    @Published private(set) var reviewing = false
    @Published private(set) var review = CleanupReview(cards: CleanupReview.Place.allCases.map { .init(place: $0, updating: true) })
    @Published var working = false
    @Published var message = ""
    @Published var result: CleanupResult?
    let deletionProgress = CleanupDeletionObservation()
    private var deletionRun: CleanupDeletionRun?
    private var removalRefresh: ModuleCancellation?
    @Published private(set) var recheckingRemoval = false
    private var removalDetails: [String: CleanupStatus] = [:]
    @Published var showRemoval = false
    @Published var showRecovery = false
    @Published var selected = Set<String>() {
        didSet {
            if selected != oldValue {
                cachedSelected = nil
                invalidateGroupSelection()
                refreshSelectionSize()
            }
        }
    }
    @Published var actions: [String: WorktreeAction] = [:] {
        didSet {
            if actions != oldValue {
                cachedPlan = nil
                invalidateGroupSelection()
                // Section visibility depends on the overlap between selected worktrees and offered project folders.
                let hadOverlaps = windowOfferOverlap
                let hasOverlaps = hasWorktreeOfferOverlap()
                if hadOverlaps != false || hasOverlaps { invalidateOffers() }
                windowOfferOverlap = hasOverlaps
                refreshSelectionSize()
            }
        }
    }
    @Published private(set) var selectionBytes: Int64 = 0
    @Published private var estimatingSelection = false
    /// Selected items whose size is already part of `selectionBytes`.
    private var measuredSelection = Set<String>()
    /// Several measured items: until their shared blocks are resolved the total is only a lower bound.
    /// A single estimate already reads as “≈”, so it does not hide the figure.
    private var jointSelection = false
    @Published private var runningApps: [RunningAppInfo] = [] { didSet { invalidateOffers() } }
    @Published var filter: CleanupFilter = .safe {
        didSet {
            guard oldValue != filter else { return }
            invalidateGroupSelection()
            guard filter == .safe else { return }
            sharedChoices.removeAll()
            cachedPlan = nil
            cachedSelected = nil
            if !conversationFilter.isSafe { conversationFilter = .olderThan30Days }
            _ = visibleSections
            let visible = cachedVisibleIDs[filter] ?? []
            actions = actions.filter { visible.contains($0.key) }
            selected.formIntersection(visible)
            pendingMarks = pendingMarks.filter { visible.contains($0.key) }
            sourceChoices = sourceChoices.filter { !$0.value.checked || visible.contains($0.key) }
            worktreeChoices = worktreeChoices.filter { !$0.value.checked || visible.contains($0.key) }
        }
    }
    @Published var expansion = CleanupExpansion()
    @Published private(set) var confirmation: CleanupConfirmation?
    @Published private(set) var conversationFilter: AgentConversationFilter = .olderThan30Days {
        didSet { invalidateSections(["conversations"]); cachedSelected = nil }
    }

    private var cachedPlan: WorktreePlan?
    private var cachedOffers: [CleanupRow]?
    private var cachedOfferIDs = Set<String>()
    private var cachedSelected: [CleanupRow]?
    private var cachedSections: [CleanupFilter: [CleanupNode]] = [:]
    private var sectionParts: [CleanupFilter: [String: [CleanupNode]]] = [:]
    private var sizeNodesByRow: [String: Set<String>] = [:]
    private var sizeObservations: [String: CleanupSizeObservation] = [:]
    private(set) var selectionSizeRevision = 0
    private(set) var sectionBuildCount = 0
    private var cachedVisibleIDs: [CleanupFilter: Set<String>] = [:]
    private var cachedCheckAll: [CleanupFilter: [CleanupItem]] = [:]
    private var cachedGroupSelections: [String: CleanupGroupSelection] = [:]
    private var cachedSizeLabels: [String: CleanupSizeLabel] = [:]
    private var windowOfferOverlap: Bool?
    private var offerPathIndex: CleanupRules.PathIndex?
    private var worktreeIndices: [String: Int] = [:]

    private func invalidateSections(_ changed: Set<String>? = nil) {
        if let changed {
            for filter in CleanupFilter.allCases {
                for id in changed { sectionParts[filter]?.removeValue(forKey: id) }
            }
        } else {
            sectionParts.removeAll()
            sizeNodesByRow.removeAll()
        }
        cachedSections.removeAll()
        cachedVisibleIDs.removeAll()
        cachedCheckAll.removeAll()
        invalidateGroupSelection()
    }

    private func invalidateGroupSelection() {
        cachedGroupSelections.removeAll()
        cachedSizeLabels.removeAll()
        selectionSizeRevision += 1
    }

    private func hasWorktreeOfferOverlap() -> Bool {
        let selection = worktreePlan.affectedRoots
        guard !selection.isEmpty else { return false }
        if offerPathIndex == nil {
            offerPathIndex = CleanupRules.PathIndex(rows.flatMap(CleanupRules.preparedSelectionRoots))
        }
        return offerPathIndex?.overlaps(selection) ?? false
    }

    private func invalidateOffers(in sections: Set<String>? = nil) {
        cachedPlan = nil
        cachedOffers = nil
        cachedSelected = nil
        invalidateSections(sections)
        windowOfferOverlap = nil
    }

    private var scanToken: ModuleCancellation?
    private var reviewToken: ModuleCancellation?
    private var scanContext: CleanupContext?
    private var selectionRequest = UUID()
    private struct SizeKey: Hashable {
        let id: String
        let bytes: Int64
        let generation: UUID?
    }
    private var previousSelection = Set<SizeKey>()
    private var isWindowOpen = false
    private var recoveredTrashPaths = Set<String>()
    private var isConfirming = false
    private var observers: [NSObjectProtocol] = []
    private var uncheckedGroups = Set<String>()
    private var suppressDefaults = false
    @Published private var pendingMarks: [String: CleanupItem] = [:] {
        didSet { invalidateGroupSelection() }
    }
    private var approvedRemoval: Removal?
    private var sharedChoices: [String: CleanupItem] = [:]
    private var invalidatedMarks = Set<String>()
    private var sourceChoices: [String: (row: CleanupRow, checked: Bool)] = [:]
    private var individualChoices: [String: WorktreeRow] = [:] { didSet { cachedPlan = nil } }
    private var worktreeChoices: [String: (identity: WorktreeDirectoryID, warning: String?, loginUsers: Set<uid_t>, checked: Bool)] = [:]
    let accountName: (uid_t) -> String?
    @Published var hiddenWorktrees: [String: [String: uid_t]] = [:]

    var hiddenWorktreeFootnote: String? {
        guard filter == .all else { return nil }
        let copies = hiddenWorktrees.values.reduce(into: [String: uid_t]()) { all, repo in
            all.merge(repo) { uid, _ in uid }
        }
        let counts = Dictionary(grouping: copies.values, by: accountName)
        guard !counts.isEmpty else { return nil }
        return counts.keys.sorted { ($0 ?? "") < ($1 ?? "") }.map { name in
            let count = counts[name, default: []].count
            let owner = name ?? tx("another account", "otra cuenta")
            return count == 1
                ? tx("1 worktree belongs to \(owner). Delete it from that account.",
                     "1 worktree es de \(owner). Bórralo desde esa cuenta.")
                : tx("\(count) worktrees belong to \(owner). Delete them from that account.",
                     "\(count) worktrees son de \(owner). Bórralos desde esa cuenta.")
        }.joined(separator: " ")
    }
    let engine: CleanupEngine
    private var scanReuse: CleanupScanReuse
    var scanOverride: ((CleanupScanReuse.Trigger) -> Void)?
    private var dependencyProjectOrder: [String] = []

    // Keep the displayed inventory together until the replacement scan has verified it.
    private struct ScanReplacement {
        var rows: [CleanupRow] = []
        var indices: [String: Int] = [:]
        var review: CleanupReview?

        mutating func append(_ batch: [CleanupRow]) {
            for row in batch {
                indices[row.id] = rows.count
                rows.append(row)
            }
        }

        mutating func apply(_ row: CleanupRow) {
            if let index = indices[row.id] { rows[index] = row }
        }
    }
    private var scanReplacement: ScanReplacement?

    // Worker callbacks can finish hundreds of measurements in a burst. Publish the
    // newest version of each row together, and flush before the final scan swap.
    private var queuedWorktrees: [String: WorktreeRow] = [:]
    private var queuedOffers: [String: CleanupRow] = [:]
    private var queuedProgress: (done: Int, total: Int)?
    private var scheduledFlush = false

    private func scheduleFlush(_ token: ModuleCancellation) {
        guard !scheduledFlush else { return }
        scheduledFlush = true
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
            guard let self, self.scanToken === token else { return }
            self.scheduledFlush = false
            self.flushUpdates()
        }
    }

    private func flushUpdates() {
        if let queuedProgress {
            progress.worktrees = queuedProgress
            self.queuedProgress = nil
        }
        if !queuedWorktrees.isEmpty {
            let updated = queuedWorktrees.keys.sorted().compactMap { queuedWorktrees[$0] }
            queuedWorktrees.removeAll()
            applyScannedRows(worktrees: updated)
        }
        if !queuedOffers.isEmpty {
            let updated = Array(queuedOffers.values)
            queuedOffers.removeAll()
            applyScannedRows(offers: updated)
            var updatedProgress = progress
            for row in updated { updatedProgress.measured(row.source) }
            progress = updatedProgress
        }
    }

    /// Measurements update the authoritative row in place. Cached sections keep
    /// their order and membership until a classification or eligibility changes.
    func applyScannedRows(offers: [CleanupRow] = [], worktrees: [WorktreeRow] = []) {
        CleanupTiming.measure("main apply row batch") {
            var changedSections = Set<String>(), measuredIDs = Set<String>()
            var reconcile = false, selectedSizeChanged = false
            var previousMarks: [CleanupItem] = []
            for row in offers {
                guard let index = offerIndices[row.id] else { continue }
                let old = offerRows[index]
                if selected.contains(old.id) || pendingMarks[old.id] != nil || sharedChoices[old.id] != nil { previousMarks.append(.offer(old)) }
                var comparison = old
                comparison.estimate = row.estimate
                comparison.isMeasuring = row.isMeasuring
                if comparison != row || old.canOfferCleanup != row.canOfferCleanup || old.isSelectable != row.isSelectable {
                    changedSections.insert(row.source.cleanupSection)
                } else if old.estimate != row.estimate || old.isMeasuring != row.isMeasuring {
                    measuredIDs.insert(row.id)
                    selectedSizeChanged = selectedSizeChanged || selected.contains(row.id)
                    if old.isMeasuring != row.isMeasuring {
                        let defaults = !suppressDefaults && sourceChoices[row.id] == nil && CleanupItem.offer(row).recommended
                        reconcile = reconcile || pendingMarks[row.id] != nil || sourceChoices[row.id]?.checked == true || defaults
                    }
                }
                offerRows[index] = row
            }
            for row in worktrees {
                let index = worktreeIndices[row.id] ?? worktreeRows.count
                if index == worktreeRows.count {
                    worktreeIndices[row.id] = index
                    worktreeRows.append(row)
                    changedSections.insert("worktrees")
                    continue
                }
                let old = worktreeRows[index]
                if actions[old.id] != nil || pendingMarks[old.id] != nil || sharedChoices[old.id] != nil { previousMarks.append(.worktree(old)) }
                var comparison = old
                comparison.deleteBytes = row.deleteBytes
                comparison.emptyBytes = row.emptyBytes
                comparison.measuringSize = row.measuringSize
                if comparison != row {
                    changedSections.insert("worktrees")
                } else if old.deleteBytes != row.deleteBytes || old.emptyBytes != row.emptyBytes || old.measuringSize != row.measuringSize {
                    measuredIDs.insert(row.id)
                    selectedSizeChanged = selectedSizeChanged || actions[row.id] != nil
                    if old.measuringSize != row.measuringSize {
                        let defaults = !suppressDefaults && worktreeChoices[row.id] == nil && row.preselectedForCleanup()
                        reconcile = reconcile || pendingMarks[row.id] != nil || worktreeChoices[row.id]?.checked == true || defaults
                    }
                }
                worktreeRows[index] = row
            }
            if !changedSections.isEmpty {
                objectWillChange.send()
                offerPathIndex = nil
                invalidateOffers(in: changedSections)
            }
            reconcileSharedMarks(previousMarks)
            if selectedSizeChanged {
                cachedPlan = nil
                cachedSelected = nil
            }
            if reconcile || !changedSections.isEmpty {
                restoreChoices()
            } else if selectedSizeChanged {
                objectWillChange.send()
                refreshSelectionSize()
            }
            let affected = Set(measuredIDs.flatMap { sizeNodesByRow[$0] ?? [] })
            if !affected.isEmpty { sizeObservations["visible-inventory"]?.objectWillChange.send() }
            for id in affected {
                cachedSizeLabels.removeValue(forKey: id)
                sizeObservations[id]?.objectWillChange.send()
            }
        }
    }

    private func currentOffer(_ row: CleanupRow) -> CleanupRow {
        offerIndices[row.id].map { offerRows[$0] } ?? row
    }

    private func currentItem(_ item: CleanupItem) -> CleanupItem {
        switch item {
        case .offer(let row): return .offer(currentOffer(row))
        case .worktree(let row): return .worktree(worktreeIndices[row.id].map { worktreeRows[$0] } ?? row)
        }
    }

    func sizeObservation(_ id: String) -> CleanupSizeObservation {
        if let observation = sizeObservations[id] { return observation }
        let observation = CleanupSizeObservation()
        sizeObservations[id] = observation
        return observation
    }

    var inventorySizeObservation: CleanupSizeObservation { sizeObservation("visible-inventory") }

    func inventoryBytes(_ sections: [CleanupNode]) -> Int64 {
        sections.reduce(0) { total, section in
            total + section.items.reduce(0) { $0 + (currentItem($1).bytes ?? 0) }
        }
    }

    func hasPendingSize(_ node: CleanupNode) -> Bool {
        node.items.contains { currentItem($0).pending }
    }

    private let worktreeEngine = CleanupEngine(sources: [WorktreeMeasurementSource()])
    // A cancelled pass must leave each engine before a new pass can replace its discovery generation.
    private let offerScanQueue = DispatchQueue(label: "cala.cleanup.offers", qos: .userInitiated)
    private let worktreeScanQueue = DispatchQueue(label: "cala.cleanup.worktrees", qos: .userInitiated)

    var scanning: Bool { scanningWorktrees || scanningRows }
    var refreshingRecovery: Bool { scanningWorktrees || enrichingWorktrees || recheckingRemoval }
    var showsScanProgress: Bool { scanReplacement == nil && (scanning || reviewing || enrichingWorktrees) }
    var canRescan: Bool { !working && !isConfirming && !scanning && !reviewing }
    var calculating: Bool { scanning || reviewing || enrichingWorktrees || discoveringConversations || estimatingSelection }
    var canRemove: Bool {
        !working && !isConfirming && !recheckingRemoval && scanReplacement == nil && pendingMarks.isEmpty
            && (!worktreePlan.isEmpty || !selectedRows.isEmpty)
    }

    init(selectionEstimator: CleanupSelectionEstimator = .init(), runningApps: [RunningAppInfo] = [],
         scanContext: CleanupContext? = nil, cleanupSources: [CleanupSource]? = nil,
         scanReuse: CleanupScanReuse = .init(),
         accountName: @escaping (uid_t) -> String? = CleanupSharedAccess.accountName) {
        self.accountName = accountName
        self.runningApps = runningApps
        self.scanContext = scanContext
        self.scanReuse = scanReuse
        engine = CleanupEngine(sources: cleanupSources ?? [AppCacheSource(), XcodeSource(), ToolCacheSource(), DockerCleanupSource(),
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

    var readRunningApps: () -> [RunningAppInfo] = CleanupModel.currentApps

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

    private func refreshRunning() {
        guard isWindowOpen else { return }
        let apps = readRunningApps()
        guard Set(apps) != Set(runningApps) else { return }
        let selectionChanged = rows.contains { $0.appBlockReason(apps) != $0.appBlockReason(runningApps) }
        runningApps = apps
        if selectionChanged && !working { restoreChoices() }
    }

    /// The open app that makes deletion refuse this row. Cala closes only browsers, through their own session.
    func appBlockReason(_ row: CleanupRow) -> String? {
        row.openBrowserIDs(runningApps).isEmpty ? row.appBlockReason(runningApps) : nil
    }

    /// The row as the window shows it, with the open app that blocks it as one more obstacle.
    private func checkingApps(_ row: CleanupRow) -> CleanupRow {
        var row = row
        row.openAppReason = appBlockReason(row)
        return row
    }

    func canSelect(_ row: CleanupRow) -> Bool {
        if cachedOffers == nil { _ = windowOffers }
        return !row.awaitingClaims && cachedOfferIDs.contains(row.id)
    }

    private var windowOffers: [CleanupRow] {
        if let cachedOffers { return cachedOffers }
        let occupied = CleanupRules.PathIndex(worktreePlan.affectedRoots)
        let available = rows.filter {
            $0.belongsInCleanupWindow && $0.canOfferCleanup && appBlockReason($0) == nil
                && !occupied.overlaps(CleanupRules.preparedSelectionRoots($0))
        }
        cachedOffers = available
        cachedOfferIDs = Set(available.map(\.id))
        return available
    }

    var conversationOffers: [CleanupRow] {
        windowOffers.map(currentOffer).filter { $0.conversationFilter == conversationFilter && CleanupItem.offer($0).visible(in: filter) }
    }

    var availableConversationFilters: [AgentConversationFilter] {
        AgentConversationFilter.allCases.filter { filter == .all || $0.isSafe }
    }

    func chooseConversation(_ filter: AgentConversationFilter) {
        guard filter != conversationFilter, availableConversationFilters.contains(filter) else { return }
        let keepClaude = conversationOffers.contains {
            !$0.isCodexHistory && $0.sharedAccess.users.isEmpty && selected.contains($0.id)
        }
        for row in conversationOffers {
            sharedChoices.removeValue(forKey: row.id)
            sourceChoices.removeValue(forKey: row.id)
            pendingMarks.removeValue(forKey: row.id)
        }
        conversationFilter = filter
        if keepClaude {
            setItems(conversationOffers.filter { !$0.isCodexHistory }.map(CleanupItem.offer), true)
        }
        restoreChoices()
    }

    func checkConversation(_ checked: Bool) {
        if let row = conversationOffers.first(where: { !$0.isCodexHistory }) { setSelected(row.id, checked) }
    }

    func isSelected(_ item: CleanupItem) -> Bool {
        if currentItem(item).pending { return pendingMarks[item.id] != nil }
        switch item {
        case .offer(let row): return selected.contains(row.id)
        case .worktree(let row): return actions[row.id] == .delete
        }
    }

    func canSelect(_ item: CleanupItem) -> Bool {
        guard item.visible(in: filter) else { return false }
        if !item.sharedAccess.users.isEmpty && (filter != .all || item.pending) { return false }
        switch item {
        case .offer(let row): return canSelect(row)
        case .worktree(let row): return row.canSelectForCleanup
        }
    }

    func groupSelection(_ node: CleanupNode) -> CleanupGroupSelection {
        if let item = node.item { return isSelected(item) ? .on : .off }
        if let cached = cachedGroupSelections[node.id] { return cached }
        let items = groupItems(node)
        let selection = CleanupGroupSelection(checked: items.reduce(0) { $0 + (isSelected($1) ? 1 : 0) }, total: items.count)
        cachedGroupSelections[node.id] = selection
        return selection
    }

    func sizeLabel(_ node: CleanupNode) -> CleanupSizeLabel? {
        if let cached = cachedSizeLabels[node.id] { return cached }
        let label = CleanupSizeLabel(items: node.items.map(currentItem), isSelected: isSelected)
        cachedSizeLabels[node.id] = label
        return label
    }

    /// Why a worktree row counts less than the folder takes.
    func backupNote(_ node: CleanupNode) -> String? {
        guard let item = node.item, case .worktree(let row) = currentItem(item) else { return nil }
        return WorktreeRow.backupNote(row.backupHeld)
    }

    private func groupItems(_ node: CleanupNode) -> [CleanupItem] {
        (node.selectableItems ?? CleanupNode.bulkItems(node.items)).filter { $0.visible(in: filter) }
    }

    func canToggle(_ node: CleanupNode) -> Bool {
        if let item = node.item { return canSelect(item) }
        return !groupItems(node).isEmpty
    }

    func toggleSelection(_ node: CleanupNode) {
        if let item = node.item {
            setIndividualItem(item, !isSelected(item))
            return
        }
        let items = groupItems(node)
        guard !items.isEmpty else { return }
        if items.contains(where: { !isSelected($0) }) {
            uncheckedGroups.remove(node.id)
            setItems(items, true)
        } else {
            uncheckedGroups.insert(node.id)
            setItems(items, false)
        }
    }

    var selectionCount: Int {
        let marked = selectedRows.map(CleanupItem.offer) + Array(pendingMarks.values)
        return worktreePlan.rows.count + Set(marked.map(\.selectionID)).count
    }

    var hasSelectionIntent: Bool {
        !selected.isEmpty || !actions.isEmpty || !pendingMarks.isEmpty
    }

    private var checkAllItems: [CleanupItem] {
        _ = visibleSections
        return cachedCheckAll[filter] ?? []
    }

    var canToggleAll: Bool { !checkAllItems.isEmpty }
    var allVisibleSelected: Bool { canToggleAll && checkAllItems.allSatisfy(isSelected) }

    func toggleAllSelection() {
        if allVisibleSelected {
            suppressDefaults = true
            sourceChoices.removeAll()
            let manual = Set(worktrees.filter(\.requiresIndividualApproval).map(\.id))
            sharedChoices = sharedChoices.filter { manual.contains($0.key) }
            worktreeChoices = worktreeChoices.filter { manual.contains($0.key) }
            pendingMarks = pendingMarks.filter { manual.contains($0.key) }
            selected = []
            actions = actions.filter { manual.contains($0.key) }
        } else {
            setItems(checkAllItems, true)
        }
    }

    func setSelected(_ id: String, _ on: Bool) {
        guard let row = rows.first(where: { $0.id == id }) else { return }
        setIndividualItem(.offer(row), on)
    }

    func setSelected(_ offers: [CleanupRow], _ on: Bool) {
        setItems(offers.map(CleanupItem.offer), on)
    }

    private func hasSharedApproval(_ item: CleanupItem) -> Bool {
        guard !item.sharedAccess.users.isEmpty else { return true }
        return filter == .all && sharedChoices[item.id]?.matchesSharedSelection(item) == true
    }

    private func setIndividualItem(_ shown: CleanupItem, _ on: Bool) {
        let item = currentItem(shown)
        if on {
            guard canSelect(item) else { return }
            if !item.sharedAccess.users.isEmpty {
                guard !shown.sharedAccess.users.isEmpty, shown.matchesSharedSelection(item) else { return }
                sharedChoices[item.id] = item
            }
        }
        if case .worktree(let row) = item, row.requiresIndividualApproval {
            guard filter == .all, case .worktree(let displayed) = shown,
                  !on || displayed.isLocked && displayed.node.lockIdentity == row.node.lockIdentity else { return }
            individualChoices[row.id] = on ? displayed : nil
        }
        setItems([item], on, individually: true)
    }

    private func reconcileSharedMarks(_ previous: [CleanupItem]) {
        let invalid = Set(previous.compactMap { old -> String? in
            let current: CleanupItem?
            switch old {
            case .offer: current = offerIndices[old.id].map { .offer(offerRows[$0]) }
            case .worktree: current = worktreeIndices[old.id].map { .worktree(worktreeRows[$0]) }
            }
            let hasSharedAccess = !old.sharedAccess.users.isEmpty || current.map { !$0.sharedAccess.users.isEmpty } == true
            guard hasSharedAccess, current.map({ old.matchesSharedSelection($0) }) != true else { return nil }
            return old.id
        })
        invalidateMarks(invalid)
    }

    private func invalidateMarks(_ invalid: Set<String>) {
        guard !invalid.isEmpty else { return }
        invalidatedMarks.formUnion(invalid)
        for id in invalid {
            sharedChoices.removeValue(forKey: id)
            individualChoices.removeValue(forKey: id)
            sourceChoices.removeValue(forKey: id)
            worktreeChoices.removeValue(forKey: id)
            pendingMarks.removeValue(forKey: id)
        }
        selected.subtract(invalid)
        actions = actions.filter { !invalid.contains($0.key) }
    }

    private func setItems(_ items: [CleanupItem], _ on: Bool, individually: Bool = false) {
        var updated = selected, updatedActions = actions, marks = pendingMarks
        for old in items {
            let item = currentItem(old)
            if on {
                guard item.visible(in: filter) else { continue }
                if !item.sharedAccess.users.isEmpty && (!individually || !hasSharedApproval(item)) { continue }
                invalidatedMarks.remove(item.id)
            } else {
                sharedChoices.removeValue(forKey: item.id)
                updated.remove(item.id)
                updatedActions.removeValue(forKey: item.id)
                marks.removeValue(forKey: item.id)
            }
            if on && item.pending {
                if canSelect(item) { marks[item.id] = item }
                continue
            }
            switch item {
            case .offer(let row):
                if canSelect(row) {
                    sourceChoices[row.id] = (row, on)
                    if on { updated.insert(row.id) }
                } else if !on {
                    sourceChoices.removeValue(forKey: row.id)
                }
            case .worktree(let row):
                if row.canSelectForCleanup, let identity = row.node.identity {
                    worktreeChoices[row.id] = (identity, row.warning, row.sharedAccess.users, on)
                    if on { updatedActions[row.id] = .delete }
                } else if !on {
                    worktreeChoices.removeValue(forKey: row.id)
                }
            }
        }
        if marks.keys != pendingMarks.keys { pendingMarks = marks }
        if actions != updatedActions { actions = updatedActions }
        if selected != updated { selected = updated }
    }

    func setAction(_ id: String, _ action: WorktreeAction) {
        guard action != .empty, let index = worktreeIndices[id], worktrees[index].canSelectForCleanup else { return }
        setIndividualItem(.worktree(worktrees[index]), action == .delete)
    }

    private var historyWarmup: ModuleCancellation?

    func scheduleHistoryIndex(config: Config) {
        guard historyWarmup == nil, !isWindowOpen else { return }
        let token = ModuleCancellation()
        historyWarmup = token
        DispatchQueue.global(qos: .background).asyncAfter(deadline: .now() + 2) { [weak self] in
            guard !token.isCancelled else { return }
            let context = Self.context(config: config, serverPaths: [], apps: [], ownBundleID: nil,
                                       token: token, progressive: true, historyIndexOnly: true)
            if !token.isCancelled { AgentHistorySource.prepareIndex(context) }
            DispatchQueue.main.async {
                if self?.historyWarmup === token { self?.historyWarmup = nil }
            }
        }
    }

    static func context(config: Config, serverPaths: [String], apps: [RunningAppInfo],
                                ownBundleID: String?, token: ModuleCancellation, benchmark: Bool = false,
                                progressive: Bool = false, historyIndexOnly: Bool = false, usageLookup: CleanupLookup<WorktreeProcessUsage?>? = nil,
                                projectContext: (() -> CleanupContext)? = nil) -> CleanupContext {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let runner = ToolProcess.live
        var environment = (benchmark || projectContext != nil || historyIndexOnly) ? LoginEnvironment(path: (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init),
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
        let configuredReady = DispatchGroup()
        var configured: [DiscoveredProject] = []
        if projectContext == nil && !historyIndexOnly { configuredReady.enter() }
        let tools = ToolLocator(environment: environment, home: home, developerToolsInstalled: !historyIndexOnly && WorktreeGit.available)
        let sameVolume: (String) -> Bool = { CleanupFS.sameVolumeAsHome($0, home: home) }
        let codexIndex = progressive && projectContext == nil && !historyIndexOnly ? CleanupLookup {
            AgentHistorySource.readCodexIndex(CleanupContext(home: home, environment: environment, tools: tools,
                runner: runner, runningApps: apps, ownBundleID: ownBundleID, projects: [], now: Date(),
                isCancelled: { token.isCancelled }, sameVolumeAsHome: sameVolume))
        } : nil
        let discoverProjects = {
            ProjectDiscovery.discover(inputs, isCancelled: { token.isCancelled },
                                      rolloutCacheURL: progressive && !benchmark ? AppPaths.supportDirectory.appendingPathComponent("codex-rollout-cwds.json") : nil,
                                      indexedRollouts: codexIndex.map { index in
                { AgentHistorySource.projectDirectories(index.wait() ?? [:]) }
            },
                                      onConfigured: {
                configured = $0
                configuredReady.leave()
            })
        }
        let projects = progressive || projectContext != nil || historyIndexOnly ? [] : discoverProjects()
        let projectTask = progressive && projectContext == nil && !historyIndexOnly ? CleanupLookup(discoverProjects) : nil
        let loadProjects = projectContext.map { deferred in { deferred().projects } }
            ?? projectTask.map { task in { task.wait() } }
        var context = CleanupContext(home: home, environment: environment,
                     tools: tools,
                     runner: runner, runningApps: apps, ownBundleID: ownBundleID,
                     projects: projects, now: Date(),
                     isCancelled: { token.isCancelled },
                     sameVolumeAsHome: sameVolume,
                     refreshRunningApps: { runningAppsOnMain() }, resourceUsage: { Cleanup.busyPaths(for: $0, includeSelf: false) },
                     refreshProjects: { ProjectDiscovery.discover(inputs, isCancelled: { false }) },
                     loadProjects: loadProjects)
        if progressive {
            if !benchmark {
                context.previewCache = CleanupPreviewCache(directory: AppPaths.supportDirectory.appendingPathComponent("cleanup-scan", isDirectory: true))
            }
            context.codexThreadIndex = codexIndex
            if !historyIndexOnly {
                context.scanUsage = usageLookup ?? CleanupLookup { WorktreeProcessUsage.capture(ignoreManagedGit: true, isCancelled: { token.isCancelled }) }
            }
        }
        context.liveUsage = { WorktreeProcessUsage.capture() }
        context.historyIndexOnly = historyIndexOnly
        context.deferChecks = progressive
        context.deferProjectInventory = progressive
        context.loadConfiguredProjects = {
            if let projectContext { return projectContext().loadConfiguredProjects() }
            configuredReady.wait()
            return configured
        }
        return context
    }

    func scan(_ trigger: CleanupScanReuse.Trigger) {
        guard scanReuse.shouldStart(trigger, windowOpen: isWindowOpen, busy: working || isConfirming,
                                    scanning: scanning || reviewing || (enrichingWorktrees && trigger != .manual)) else { return }
        historyWarmup?.cancel()
        historyWarmup = nil
        if enrichingWorktrees { cancelScan() }
        cancelRemovalRefresh()
        if trigger == .manual {
            message = ""
            removalDetails.removeAll()
        }
        if !rows.isEmpty || !worktrees.isEmpty {
            dependencyProjectOrder = orderedDependencyKeys(dependencyProjects(in: rows))
            scanReplacement = ScanReplacement()
        }
        let keepingResults = scanReplacement != nil
        scanningRows = true
        scanningWorktrees = true
        enrichingWorktrees = true
        invalidateSections()
        let token = ModuleCancellation()
        scanToken = token
        recoveredTrashPaths.removeAll()
        if let scanOverride { scanOverride(trigger); return }
        let config = ConfigStore.shared.config
        let serverPaths = MainActor.assumeIsolated { ServersService.shared.servers?.compactMap(\.projectPath) ?? [] }
        let apps = Self.currentApps()
        let ownBundleID = Bundle.main.bundleIdentifier
        runningApps = apps
        discoveringConversations = !keepingResults
        progress = CleanupScanProgress()
        let scanStarted = Date()
        scanReview()
        let engine = self.engine
        let worktreeEngine = self.worktreeEngine
        let usageLookup = CleanupLookup { WorktreeProcessUsage.capture(ignoreManagedGit: true, isCancelled: { token.isCancelled }) }
        let contextTask = CleanupLookup {
            Self.context(config: config, serverPaths: serverPaths, apps: apps, ownBundleID: ownBundleID,
                         token: token, progressive: true, usageLookup: usageLookup)
        }
        worktreeScanQueue.async {
            guard !token.isCancelled else { return }
            let context = Self.context(config: config, serverPaths: serverPaths, apps: apps, ownBundleID: ownBundleID,
                                       token: token, progressive: true, usageLookup: usageLookup, projectContext: contextTask.wait)
            let copies = Self.scanRepos(context, engine: worktreeEngine, logURL: WorktreeRemoval.trashLogURL,
                cachedRootsURL: Self.worktreeRootsURL, liveProcesses: true,
                resolvedCodexHome: { contextTask.wait().environment.variables["CODEX_HOME"] },
                onProgress: { done, total in
                    guard !keepingResults else { return }
                    DispatchQueue.main.async {
                        guard self.scanToken === token else { return }
                        self.queuedProgress = (done, total)
                        self.scheduleFlush(token)
                    }
                }, onRow: { row in
                    DispatchQueue.main.async {
                        guard self.scanToken === token else { return }
                        self.queuedWorktrees[row.id] = row
                        self.scheduleFlush(token)
                    }
                }, onClassified: { ids, issues in
                    DispatchQueue.main.async {
                        guard self.scanToken === token else { return }
                        self.flushUpdates()
                        self.applyWorktreeClassification(ids, issues)
                        self.scanningWorktrees = false
                        CleanupTiming.event("worktree classification applied on main", since: scanStarted, count: ids.count)
                        self.finishScanUpdate()
                    }
                })
            DispatchQueue.main.async {
                guard self.scanToken === token else { return }
                self.flushUpdates()
                self.hiddenWorktrees = copies.hidden
                self.backups = copies.backups
                self.trashedCopies = copies.trashed.filter { !self.recoveredTrashPaths.contains($0.path) }
                self.enrichingWorktrees = false
                self.progress.finish(.worktrees)
                self.finishScanUpdate()
            }
        }
        offerScanQueue.async {
            guard !token.isCancelled else { return }
            // The window just opened or a rescan began: the owner needs the real figure.
            let disk = DiskSpaceCache.shared.freshReading()
            let context = contextTask.wait()
            guard !token.isCancelled else { return }
            DispatchQueue.main.async {
                guard self.scanToken === token else { return }
                self.publishDisk(disk)
                self.scanContext = context
            }
            engine.scanProgressively(context, include: { row in
                row.belongsInCleanupWindow
            }, onBatch: { category, rows in
                DispatchQueue.main.async {
                    guard self.scanToken === token else { return }
                    if self.scanReplacement != nil { self.scanReplacement?.append(rows) }
                    else {
                        self.applyOfferSection(category, rows)
                        if category == .agentHistory {
                            self.discoveringConversations = false
                            CleanupTiming.event("history ready on main", since: scanStarted, count: rows.count)
                        }
                        self.progress.discovered(category, rows: rows)
                    }
                }
            }, onPreview: { category, rows in
                DispatchQueue.main.async {
                    guard self.scanToken === token, self.scanReplacement == nil else { return }
                    self.applyOfferSection(category, rows)
                }
            }, onRow: { row in
                DispatchQueue.main.async {
                    guard self.scanToken === token else { return }
                    if self.scanReplacement != nil {
                        self.scanReplacement?.apply(row)
                    } else {
                        self.queuedOffers[row.id] = row
                        self.scheduleFlush(token)
                    }
                }
            })
            context.previewCache?.save()
            DispatchQueue.main.async {
                guard self.scanToken === token else { return }
                self.flushUpdates()
                self.scanningRows = false
                CleanupTiming.event("offer sizes ready on main", since: scanStarted, count: self.rows.count)
                self.progress.finishOffers()
                self.discoveringConversations = false
                if self.scanReplacement != nil { self.scanReplacement?.rows.removeAll(where: \.isMeasuring) }
                else if self.rows.contains(where: \.isMeasuring) { self.rows.removeAll(where: \.isMeasuring) }
                self.finishScanUpdate()
            }
        }
    }

    func closeWindow() {
        isWindowOpen = false
        sizeObservations.removeAll()
        if recheckingRemoval { scanReuse.invalidate() }
        cancelRemovalRefresh()
        discardConfirmation()
        showRemoval = false
        showRecovery = false
        result = nil
        cancelScan()
    }

    static func retainingOrder<Row, ID: Hashable>(_ previous: [Row], replacingWith fresh: [Row],
                                                   id: (Row) -> ID) -> [Row] {
        var remaining = Dictionary(fresh.map { (id($0), $0) }, uniquingKeysWith: { _, last in last })
        return previous.compactMap { remaining.removeValue(forKey: id($0)) }
            + fresh.compactMap { remaining.removeValue(forKey: id($0)) }
    }

    private func finishScanUpdate() {
        let replaced = scanReplacement != nil
        if let replacement = scanReplacement {
            guard !scanningRows, !reviewing, let review = replacement.review else { return }
            scanReplacement = nil
            rows = Self.retainingOrder(rows, replacingWith: replacement.rows, id: \.id)
            self.review = review
        }
        restoreChoices(refreshMeasurement: replaced)
        if !scanning && !enrichingWorktrees && !pendingMarks.isEmpty {
            pendingMarks.removeAll()
            reportCancelledMark()
        }
        guard !scanning, !reviewing, !enrichingWorktrees else { return }
        dependencyProjectOrder = orderedDependencyKeys(dependencyProjects(in: rows))
        CleanupTiming.log()
        scanReuse.finished()
        scheduledFlush = false
        scanToken = nil
    }

    private func cancelScan() {
        pendingMarks.removeAll()
        individualChoices.removeAll()
        worktreeChoices = worktreeChoices.filter { !$0.value.checked || worktreeIndices[$0.key].map { !worktrees[$0].requiresIndividualApproval } == true }
        queuedWorktrees.removeAll()
        queuedOffers.removeAll()
        queuedProgress = nil
        scheduledFlush = false
        if estimatingSelection {
            engine.selectionEstimator.cancel()
            selectionRequest = UUID()
            estimatingSelection = false
            previousSelection = []
            selectionBytes = 0
        }
        scanToken?.cancel()
        reviewToken?.cancel()
        scanToken = nil
        reviewToken = nil
        scanReplacement = nil
        scanningWorktrees = false
        enrichingWorktrees = false
        scanningRows = false
        reviewing = false
        discoveringConversations = false
    }

    func applyReviewCards(_ cards: [CleanupReview.Card]) {
        let updates = Dictionary(cards.map { ($0.place, $0) }, uniquingKeysWith: { _, latest in latest })
        review.cards = review.cards.map { updates[$0.place] ?? $0 }
    }

    private func scanReview() {
        let token = ModuleCancellation()
        reviewToken = token
        reviewing = true
        if scanReplacement == nil {
            review.cards = CleanupReview.Place.allCases.map { place in
                var card = review.cards.first { $0.place == place } ?? .init(place: place)
                card.updating = true
                return card
            }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            guard !token.isCancelled else { return }
            let review = CleanupReview.scan(home: FileManager.default.homeDirectoryForCurrentUser, token: token) { cards in
                DispatchQueue.main.async {
                    guard self.reviewToken === token, self.scanReplacement == nil else { return }
                    self.applyReviewCards(cards)
                }
            }
            DispatchQueue.main.async {
                guard self.reviewToken === token else { return }
                if self.scanReplacement != nil { self.scanReplacement?.review = review }
                else { self.review = review }
                self.reviewing = false
                self.progress.finishReview()
                self.reviewToken = nil
                self.finishScanUpdate()
            }
        }
    }

    @discardableResult
    func beginWindowSession() -> Bool {
        guard !isWindowOpen else { return false }
        isWindowOpen = true
        refreshRunning()
        if deletionRun != nil { showRemoval = true }
        refreshSelectionSize()
        return true
    }

    private func reportCancelledMark() {
        message = tx("A pending selection is no longer available. Review the remaining items.",
                     "Una selección pendiente ya no está disponible. Revisa los elementos restantes.")
    }

    func restoreChoices(refreshMeasurement: Bool = false) {
        let suppressed = uncheckedGroups.isEmpty ? [] : Set(sections.flatMap { $0.suppressingDefaults(in: uncheckedGroups) })
        var marks = pendingMarks
        let updatedActions = Dictionary(worktrees.compactMap { row -> (String, WorktreeAction)? in
            guard row.canSelectForCleanup, !invalidatedMarks.contains(row.id),
                  hasSharedApproval(.worktree(row)) else { return nil }
            guard !row.checkingState, !row.measuringSize, let identity = row.node.identity else { return nil }
            if let mark = marks.removeValue(forKey: row.id), case .worktree(let approved) = mark,
               approved.requiresIndividualApproval == row.requiresIndividualApproval,
               (!row.requiresIndividualApproval || hasIndividualApproval(row)),
               (approved.checkingState || approved.warning == row.warning),
               approved.sharedAccess.users == row.sharedAccess.users,
               approved.node.identity == nil || approved.node.identity == identity {
                worktreeChoices[row.id] = (identity, row.warning, row.sharedAccess.users, true)
            }
            guard !row.requiresIndividualApproval || hasIndividualApproval(row) else { return nil }
            let choice = worktreeChoices[row.id].flatMap {
                $0.identity == identity && (!$0.checked || ($0.warning == row.warning && $0.loginUsers == row.sharedAccess.users))
                    ? $0.checked : nil
            }
            guard choice ?? (row.warning == nil && !suppressDefaults && !suppressed.contains(row.id) && row.preselectedForCleanup()) else { return nil }
            return (row.id, .delete)
        }, uniquingKeysWith: { _, last in last })

        if updatedActions != actions { actions = updatedActions }
        let updated = Set(windowOffers.map(currentOffer).compactMap { row -> String? in
            guard !row.isMeasuring, row.conversationFilter == nil || row.conversationFilter == conversationFilter,
                  !invalidatedMarks.contains(row.id), hasSharedApproval(.offer(row)) else { return nil }
            if let mark = marks.removeValue(forKey: row.id), case .offer(let approved) = mark {
                if approved.warning == row.warning, approved.operation == row.operation, approved.paths == row.paths,
                   approved.identities == row.identities, approved.safety == row.safety,
                   approved.sharedAccess.users == row.sharedAccess.users {
                    sourceChoices[row.id] = (row, true)
                }
            }
            if let choice = sourceChoices[row.id], choice.row.identities == row.identities,
               choice.row.paths == row.paths, choice.row.operation == row.operation, choice.row.warning == row.warning,
               choice.row.sharedAccess.users == row.sharedAccess.users,
               choice.row.dockerVolumeCreation == row.dockerVolumeCreation,
               choice.row.dependencyFolders == row.dependencyFolders, choice.row.conversationItems == row.conversationItems {
                return choice.checked ? row.id : nil
            }
            return !suppressDefaults && !suppressed.contains(row.id) && CleanupItem.offer(row).recommended ? row.id : nil
        })
        if updated != selected { selected = updated }
        if !marks.isEmpty {
            let pending = Set(worktrees.filter { $0.canSelectForCleanup && ($0.checkingState || $0.measuringSize) }.map(\.id)
                + windowOffers.map(currentOffer).filter { $0.isMeasuring && ($0.conversationFilter == nil || $0.conversationFilter == conversationFilter) }.map(\.id))
            let retained = marks.filter { pending.contains($0.key) }
            if retained.count != marks.count { reportCancelledMark() }
            marks = retained
        }
        if marks.count != pendingMarks.count { pendingMarks = marks }
        refreshSelectionSize(force: refreshMeasurement)
    }

    private static var worktreeRootsURL: URL {
        AppPaths.supportDirectory.appendingPathComponent("worktree-scan-roots.json")
    }

    func applyWorktreeClassification(_ ids: Set<String>, _ issues: [WorktreeRepoProblem]) {
        if worktrees.contains(where: { !ids.contains($0.id) }) { worktrees.removeAll { !ids.contains($0.id) } }
        worktreeProblems = issues
    }

    static func scanRepos(_ ctx: CleanupContext, engine: CleanupEngine, logURL: URL, readOnly: Bool = false,
                          cachedRootsURL: URL? = nil, liveProcesses: Bool = false, onlyRepos: Set<String>? = nil,
                          resolvedCodexHome: () -> String? = { nil },
                          onProgress: @escaping (Int, Int) -> Void = { _, _ in },
                          onRow: @escaping (WorktreeRow) -> Void = { _ in },
                          onClassified: @escaping (Set<String>, [WorktreeRepoProblem]) -> Void = { _, _ in })
        -> (rows: [WorktreeRow], backups: [CalaBackup], trashed: [WorktreeTrashRecord], hidden: [String: [String: uid_t]]) {
        guard !ctx.isCancelled() else { return ([], [], [], [:]) }
        let started = Date()
        let paths = CleanupDiscoveryPaths(home: ctx.home)
        let trashed = WorktreeTrashLog.load(logURL)
        var codexHome = paths.expandingHome(ctx.environment.variables["CODEX_HOME"] ?? ctx.home + "/.codex") ?? ""
        let usage = liveProcesses ? (ctx.scanUsage?.wait() ?? WorktreeProcessUsage.capture(ignoreManagedGit: true, isCancelled: ctx.isCancelled)) : nil
        if let usage {
            CleanupTiming.processes(watchers: usage.watchers.map { "\($0.name)(\($0.pid))" }, inaccessible: usage.inaccessible)
        }
        engine.invalidateMeasurements()
        let classification = OperationQueue()
        classification.qualityOfService = .userInitiated
        classification.maxConcurrentOperationCount = 3
        let inventory = OperationQueue()
        inventory.qualityOfService = .userInitiated
        inventory.maxConcurrentOperationCount = CleanupLimits.parallelMeasures
        inventory.isSuspended = true
        let lock = NSLock()
        var repos: [String] = [], seen = Set<String>()
        var rootsWithCopies = Set<String>(), classifiedRepos = Set<String>()
        var displayed: [String: WorktreeRow] = [:]
        var hidden: [String: [String: uid_t]] = [:]
        var problems: [WorktreeRepoProblem] = [], orphans: [WorktreeOrphanEntry] = []
        var completed = 0, total = 0
        func publishLocked(_ classified: WorktreeRow) {
            guard !ctx.isCancelled() else { return }
            var row = classified
            row.agentManaged = WorktreeRow.isAgentCopy(row.id, repo: row.repoRoot, codexHome: codexHome)
            if displayed.isEmpty { CleanupTiming.event("first worktree row", since: started, count: 1) }
            displayed[row.id] = row
            onRow(row)
        }
        func publish(_ row: WorktreeRow) {
            lock.withLock { publishLocked(row) }
        }
        func queueRepo(_ proposed: String) {
            guard !ctx.isCancelled(), let directory = paths.directory(proposed),
                  seen.insert(directory.path).inserted else { return }
            let repo = directory.path
            repos.append(repo)
            classification.addOperation {
                guard !ctx.isCancelled() else { return }
                WorktreeGit.withCancellation(ctx.isCancelled) {
                    let listing: [WorktreeListEntry]
                    switch RepoContext.list(repo) {
                    case .success(let entries): listing = entries
                    case .failure(let failure):
                        lock.withLock { problems.append(.init(repoRoot: repo, message: failure.message)) }
                        return
                    }
                    guard let repoKey = listing.first?.path,
                          lock.withLock({ classifiedRepos.insert(repoKey).inserted }) else { return }
                    let linked = listing.dropFirst().filter { !$0.bare && $0.prunable == nil }
                    lock.withLock {
                        total += linked.count
                        if !linked.isEmpty { rootsWithCopies.insert(repoKey) }
                        onProgress(completed, total)
                    }
                    guard !linked.isEmpty || trashed.contains(where: { $0.repo == repo })
                            || listing.dropFirst().contains(where: { $0.prunable != nil || $0.locked }) else { return }
                    let scan = WorktreeCleanupCore.scan(repoRoot: repo, busyDirs: [], readOnly: readOnly, pinInventory: false,
                                                        listing: listing, isCancelled: ctx.isCancelled) { root, branch, node in
                        for copy in [node] + WorktreeCleanupCore.descendants(node) {
                            guard !ctx.isCancelled(), WorktreeRow.isLinkedCopy(copy.path, repo: root) else { continue }
                            guard let uid = CleanupFS.owner(of: copy.path, lookup: ctx.entryOwner) else { continue }
                            guard uid == getuid() else {
                                lock.withLock { hidden[root, default: [:]][copy.path] = uid }
                                continue
                            }
                            var row = WorktreeRow(repoRoot: root, mainBranch: branch, node: copy)
                            if CleanupFS.allowedPath(row.id, home: ctx.home) != row.id {
                                row.scanObstacle = tx("It is in a folder Cala never deletes from.", "Está en una carpeta de la que Cala nunca borra.")
                            }
                            guard row.canDelete, ctx.sameVolumeAsHome(row.id) else {
                                let reason = row.node.deletionObstacle?.text ?? row.verificationReason ?? tx("Contains another worktree or is outside local storage.",
                                                                         "Contiene otro worktree o está fuera del almacenamiento local.")
                                lock.withLock { problems.append(.init(repoRoot: row.id, message: reason)) }
                                continue
                            }
                            if liveProcesses {
                                row.processUsers = usage?.users(in: row.id) ?? []
                                row.processOwner = row.processUsers.min { $0.pid < $1.pid }
                                row.usageUnknown = usage?.ownInspectionFailed ?? true
                                if let usage {
                                    row.sharedAccess = CleanupSharedAccess(roots: [row.id],
                                        activityRoots: [row.repoRoot, row.node.adminPath].compactMap { $0 }, usage: usage, context: ctx)
                                }
                            } else if let observed = ctx.busyPaths(for: row.id) {
                                row.observedInUse = CacheSourceSupport.overlaps(row.id, any: observed)
                            } else {
                                row.usageUnknown = true
                            }
                            row.checkingState = true
                            row.measuringSize = true
                            publish(row)
                            let classified = row
                            inventory.addOperation {
                                guard !ctx.isCancelled() else { return }
                                var row = classified
                                if ctx.previewCache != nil {
                                    row.deleteBytes = CleanupTiming.measure("worktree loss and size preview") {
                                        WorktreeCleanupCore.previewWorktree(&row.node, isCancelled: ctx.isCancelled, entryOwner: ctx.entryOwner)
                                    }
                                    if row.deleteBytes == nil && !ctx.isCancelled() {
                                        row.inventoryIssue = .init(.inventory, .unavailable)
                                    }
                                } else {
                                    row = WorktreeGit.withCancellation(ctx.isCancelled) {
                                        classified.pinInventory(isCancelled: ctx.isCancelled, entryOwner: ctx.entryOwner)
                                    }
                                    row.checkingState = false
                                    publish(row)
                                    row.deleteBytes = row.node.pinnedInventory?.allocatedBytes
                                }
                                row.checkingState = false
                                row.measuringSize = false
                                row.sizeUnavailable = row.deleteBytes == nil
                                publish(row)
                            }
                        }
                    }
                    var found = WorktreeInventory()
                    found.add(scan, busyKnown: true, trashed: trashed)
                    lock.withLock {
                        problems += found.problems
                        orphans += found.orphans
                        completed += linked.count
                        onProgress(completed, total)
                    }
                }
            }
        }

        if let onlyRepos {
            onlyRepos.sorted().forEach(queueRepo)
        } else {
            if let url = cachedRootsURL, let data = try? Data(contentsOf: url),
               let cached = try? JSONDecoder().decode([String].self, from: data) {
                // The last checkout may have been the only discovery hint. Preserve
                // known main repositories across scans, including offline volumes.
                rootsWithCopies.formUnion(cached)
                cached.forEach(queueRepo)
            }
            // Prefer configured main checkouts with registrations. A missing marker is
            // only a scheduling hint (separate git dirs and aliases must still be listed).
            var remaining: [String] = []
            for project in ctx.loadConfiguredProjects() {
                let root = project.repoRoot
                if WorktreeCleanupCore.isRealDirectory(root + "/.git/worktrees") { queueRepo(root) }
                else { remaining.append(root) }
            }
            remaining.forEach(queueRepo)
            if let preferred = resolvedCodexHome().flatMap(paths.expandingHome) {
                lock.withLock {
                    if preferred != codexHome {
                        codexHome = preferred
                        for row in Array(displayed.values) where row.agentManaged != WorktreeRow.isAgentCopy(
                            row.id, repo: row.repoRoot, codexHome: preferred) {
                            publishLocked(row)
                        }
                    }
                }
            }
            ctx.projects.map(\.repoRoot).forEach(queueRepo)
        }
        classification.waitUntilAllOperationsAreFinished()
        if ctx.isCancelled() { inventory.cancelAllOperations() }
        inventory.isSuspended = false
        if !ctx.isCancelled() {
            let ids = lock.withLock { Set(displayed.keys) }
            CleanupTiming.event("worktrees classified", since: started, count: ids.count)
            onClassified(ids, problems.sorted { $0.repoRoot < $1.repoRoot })
            if !readOnly, let url = cachedRootsURL, let data = try? JSONEncoder().encode(rootsWithCopies.sorted()) {
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: url, options: .atomic)
            }
        }
        let scanned = Set(repos).subtracting(problems.map(\.repoRoot))
        if !readOnly, !ctx.isCancelled() {
            try? WorktreeTrashLog.update(logURL) {
                $0 = WorktreeInventory.liveTrashRecords($0.map(WorktreeTrashLog.reconciled), scannedRepos: scanned,
                                                        orphans: orphans, scanStarted: started)
            }
        }
        let backups = ctx.isCancelled() ? [] : WorktreeGit.withCancellation(ctx.isCancelled) {
            CleanupTiming.measure("worktree backups") {
                CleanupBackups.list(repos: repos, trashLog: logURL) {
                    (onlyRepos?.contains($0) ?? true) && paths.directory($0) != nil
                }
            }
        }
        if ctx.isCancelled() { inventory.cancelAllOperations() }
        inventory.waitUntilAllOperationsAreFinished()
        guard !ctx.isCancelled() else { return ([], [], [], [:]) }
        let records = WorktreeTrashLog.load(logURL).filter(WorktreeTrashLog.inTrash).sorted { $0.date > $1.date }
        CleanupTiming.event("worktree inventories and sizes completed", since: started, count: displayed.count)
        return (displayed.values.sorted { ($0.repoRoot, $0.id) < ($1.repoRoot, $1.id) }, backups, records, hidden)
    }

    private func hasIndividualApproval(_ row: WorktreeRow) -> Bool {
        guard let prior = individualChoices[row.id] else { return false }
        return prior.node.identity == row.node.identity && prior.lockWarning == row.lockWarning
            && prior.sharedAccess.users == row.sharedAccess.users
            && prior.node.head == row.node.head
            && (!row.isLocked || (prior.node.lockIdentity != nil && prior.node.lockIdentity == row.node.lockIdentity
                && row.node.lockIdentity == row.node.adminPath.flatMap { CleanupFS.Identity.read($0 + "/locked") }))
    }

    var worktreePlan: WorktreePlan {
        if let cachedPlan { return cachedPlan }
        let copies = actions.keys.compactMap { worktreeIndices[$0] }.sorted().map { worktrees[$0] }
        let plan = WorktreePlan.make(copies.filter {
            actions[$0.id] == .delete && !$0.measuringSize && !$0.checkingState
                && $0.canSelectForCleanup && hasSharedApproval(.worktree($0))
                && (!$0.requiresIndividualApproval || hasIndividualApproval($0))
        }.map { row in
            var copy = row
            copy.individuallyApproved = hasIndividualApproval(row)
            return copy
        }, actions: actions)
        cachedPlan = plan
        return plan
    }

    var selectedRows: [CleanupRow] {
        guard !selected.isEmpty else { return [] }
        if let cachedSelected { return cachedSelected }
        let eligible = windowOffers.map(currentOffer).filter {
            !$0.isMeasuring && selected.contains($0.id) && hasSharedApproval(.offer($0))
                && ($0.conversationFilter == nil || $0.conversationFilter == conversationFilter)
        }
        let result = CleanupRules.withoutPreparedOverlaps(eligible)
        cachedSelected = result
        return result
    }

    private static func estimates(_ offers: [CleanupRow]) -> Int64 {
        offers.reduce(0) { $0 + ($1.estimate?.kind == .exact ? 0 : $1.estimate?.bytes ?? 0) }
    }

    var summary: CleanupSummary {
        let unmeasured = worktreePlan.deletions.filter { !measuredSelection.contains($0.id) }
        return CleanupSummary(freed: selectionBytes,
                       estimatedFreed: Self.estimates(selectedRows.filter { !measuredSelection.contains($0.id) })
                           + unmeasured.filter { $0.node.previewMetadataCount != nil }.reduce(0) { $0 + $1.netDeleteBytes },
                       isProvisional: estimatingSelection && jointSelection, incomplete: unmeasured.contains(where: \.sizeUnavailable))
    }

    /// The part of `summary.freed` that is freed inside Docker. macOS may not get it back.
    var selectedDockerBytes: Int64 {
        selectedRows.filter { $0.source == .docker && $0.estimate?.kind == .exact }.reduce(0) { $0 + ($1.estimate?.bytes ?? 0) }
    }

    private func refreshSelectionSize(force: Bool = false) {
        // One rule for everything that is a folder: walk it and count shared blocks once. Conversations and
        // tools without folders have no overlap to resolve, so their own figure is added.
        let measured = selectedRows.filter { $0.conversationFilter == nil && !$0.measureRoots.isEmpty && $0.source != .docker }
        let measuredIDs = Set(measured.map(\.id))
        let others = selectedRows.filter { !measuredIDs.contains($0.id) && $0.estimate?.kind == .exact }
        let offers = measured + others, copies = worktreePlan.deletions
        func isExact(_ row: WorktreeRow) -> Bool { row.node.previewMetadataCount == nil && row.deleteBytes != nil }
        let keys = Set(offers.map { SizeKey(id: $0.id, bytes: $0.estimate?.bytes ?? 0, generation: $0.discovery?.generation) }
            + copies.map { SizeKey(id: $0.id, bytes: $0.deleteBytes ?? 0, generation: nil) })
        guard force || keys != previousSelection else { return }
        let grew = previousSelection.isSubset(of: keys)
        previousSelection = keys
        if !grew { measuredSelection = [] }
        let additive = others.reduce(Int64(0)) { $0 + ($1.estimate?.bytes ?? 0) }
        let request = UUID()
        selectionRequest = request
        let largest = max(measured.filter { $0.estimate?.kind == .exact }.compactMap { $0.estimate?.bytes }.max() ?? 0,
                          copies.filter(isExact).map(\.netDeleteBytes).max() ?? 0)
        let lowerBound = additive + largest
        selectionBytes = grew ? max(selectionBytes, lowerBound) : lowerBound
        jointSelection = measured.filter { $0.estimate?.kind == .exact }.count + copies.filter(isExact).count > 1
        estimatingSelection = measured.count > 1 || !copies.isEmpty || measured.contains { $0.estimate?.kind != .exact }
        guard estimatingSelection else {
            engine.selectionEstimator.cancel()
            return
        }
        guard scanReplacement == nil else { return }
        let ids = measuredIDs.union(copies.map(\.id))
        engine.selectionEstimator.request(exactRows: measured, additionalRoots: copies.flatMap(\.spaceRoots), additive: additive,
                                          backups: copies.map(\.backupCost).filter { $0.bytes > 0 }) { [weak self] in
            guard let self, self.selectionRequest == request else { return }
            self.selectionBytes = $0
            self.measuredSelection = ids
            self.estimatingSelection = false
        }
    }

    func addFolder(to window: NSWindow) {
        guard !working else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = tx("Add Folder", "Añadir carpeta")
        panel.beginSheetModal(for: window) { answer in
            guard answer == .OK, let path = panel.url?.standardizedFileURL.path else { return }
            let store = ConfigStore.shared
            if !store.config.cleanupProjectFolders.contains(path) { store.config.cleanupProjectFolders.append(path) }
            self.message = tx("Choose Scan again to look for projects in this folder.",
                              "Pulsa «Volver a analizar» para buscar proyectos en esta carpeta.")
        }
    }

    private func forgetBundles(_ keys: Set<String>) {
        guard !keys.isEmpty else { return }
        for i in backups.indices {
            if let bundle = backups[i].bundle, keys.contains(bundle.key) { backups[i].bundle = nil }
        }
    }

    func pruneBackups(support: URL) {
        worktreeScanQueue.async {
            let removed = CleanupBundle.prune(support: support)
            DispatchQueue.main.async { self.forgetBundles(removed) }
        }
    }

    func discardBackup(_ backup: CalaBackup) {
        guard !working, let bundle = backup.bundle else { return }
        working = true
        worktreeScanQueue.async {
            let removed = bundle.discard()
            DispatchQueue.main.async {
                self.working = false
                if removed { self.forgetBundles([bundle.key]) }
                self.message = removed
                    ? tx("Private backup discarded. Git references were left unchanged.",
                         "Se descartó la copia privada. Las referencias de Git se conservaron.")
                    : tx("Could not safely discard the private backup.", "No se pudo descartar la copia privada de forma segura.")
            }
        }
    }

    func restore(_ backup: CalaBackup) {
        guard !working else { return }
        working = true
        worktreeScanQueue.async {
            let result = CleanupBackups.restoreAsBranch(backup)
            let removed = backup.bundle.flatMap { bundle in
                CleanupBundle.list(support: bundle.directory.deletingLastPathComponent()).contains { $0.key == bundle.key }
                    ? nil : bundle.key
            }
            DispatchQueue.main.async {
                self.working = false
                switch result {
                case .success(let name):
                    if let removed { self.forgetBundles([removed]) }
                    if backup.kind == .message {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: name)])
                    }
                    self.message = tx("Saved work recovered under \(name).", "Se recuperó el trabajo guardado con el nombre \(name).")
                case .failure(let error):
                    self.message = error.message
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
                if problem == nil {
                    self.trashedCopies.removeAll { $0.path == record.path }
                    self.recoveredTrashPaths.insert(record.path)
                }
            }
        }
    }

    private struct Removal {
        let plan: WorktreePlan
        let offers: [CleanupRow]
        let context: CleanupContext?
        let approvedBrowserIDs: Set<String>
        let allowTermination: Bool
    }

    @discardableResult
    func requestRemoval() -> CleanupConfirmation? {
        guard canRemove else { return nil }
        var offers = selectedRows
        var plan = worktreePlan
        let allowTermination = filter == .all
        if !allowTermination {
            let marked = offers.map(CleanupItem.offer) + plan.deletions.map(CleanupItem.worktree)
            let invalid = Set(marked.filter { !$0.visible(in: .safe) }.map(\.id))
            if !invalid.isEmpty {
                invalidateMarks(invalid)
                reportCancelledMark()
                return nil
            }
        }
        guard allowTermination || (!offers.contains { !$0.sharedAccess.users.isEmpty || ($0.conversationItems == nil && !$0.processUsers.isEmpty) }
            && !plan.deletions.contains { !$0.sharedAccess.users.isEmpty || $0.isInUse }) else { return nil }
        guard offers.isEmpty || scanContext != nil else { return nil }
        for i in offers.indices {
            offers[i].sharedUseApproved = !offers[i].sharedAccess.users.isEmpty && hasSharedApproval(.offer(offers[i]))
        }
        for i in plan.deletions.indices {
            let row = plan.deletions[i]
            plan.deletions[i].sharedUseApproved = !row.sharedAccess.users.isEmpty && hasSharedApproval(.worktree(row))
        }
        plan.otherDeletionRoots = offers.flatMap(\.measureRoots)

        result = nil
        deletionProgress.value = nil
        let details = CleanupConfirmation(offers: offers, worktrees: plan.deletions, total: summary, apps: runningApps, accountName: accountName)
        approvedRemoval = Removal(plan: plan, offers: offers, context: scanContext,
                                  approvedBrowserIDs: details.approvedBrowserIDs, allowTermination: allowTermination)
        isConfirming = true
        confirmation = details
        return details
    }

    func discardConfirmation() {
        approvedRemoval = nil
        confirmation = nil
        isConfirming = false
    }

    private enum Preparation {
        case ready(WorktreeRow)
        /// This one stays. `refreshed` replaces its row so the window shows what the check found.
        case kept(String, refreshed: WorktreeRow?)
    }

    /// The last look at one worktree, right before deleting it.
    private static func prepare(_ row: WorktreeRow, entryOwner: @escaping (String, uid_t) -> uid_t,
                                isCancelled: @escaping () -> Bool) -> Preparation {
        guard row.node.pinnedInventory == nil else { return .ready(row) }
        if row.inventoryIssue != nil {
            if let refreshed = row.retryInventory(isCancelled: isCancelled) {
                return .kept(tx("The files have now been checked. Review and select this worktree again.",
                                "Ya se revisaron los archivos. Revisa y vuelve a marcar este worktree."), refreshed: refreshed)
            }
            var failed = row
            failed.inventoryRetryFailed = true
            return .ready(failed)
        }
        var foreignOwner: uid_t?
        guard let checked = row.prepareInventory(isCancelled: isCancelled, entryOwner: entryOwner,
                                                 onForeignOwner: { foreignOwner = $0 }) else {
            if let foreignOwner {
                var refreshed = row
                refreshed.node.foreignFilesOwner = foreignOwner
                return .kept(CleanupFS.foreignFilesMessage, refreshed: refreshed)
            }
            return .kept(CleanupWindowText.worktreeChanged, refreshed: nil)
        }
        guard row.matchesPreviewLosses(checked) else {
            return .kept(tx("The files changed. Review and select this worktree again.",
                            "Los archivos cambiaron. Revisa y vuelve a marcar este worktree."), refreshed: checked)
        }
        return .ready(checked)
    }

    private func keepWorktree(_ id: String, refreshed: WorktreeRow?) {
        actions[id] = nil
        pendingMarks[id] = nil
        individualChoices[id] = nil
        guard let refreshed else { return }
        worktreeChoices[id] = refreshed.node.identity.map { ($0, refreshed.warning, refreshed.sharedAccess.users, false) }
        if let i = worktreeIndices[id] { worktrees[i] = refreshed }
    }

    /// Actual free blocks on the data volume. Other apps move this figure too, so it only goes to the history.
    private static func availableBytes() -> Int64? {
        var info = statfs()
        guard statfs(FileManager.default.homeDirectoryForCurrentUser.path, &info) == 0 else { return nil }
        return Int64(info.f_bavail) * Int64(info.f_bsize)
    }

    func cancelRemoval() { deletionRun?.requestCancel() }

    func dismissRemoval() {
        discardConfirmation()
        result = nil
        if deletionRun == nil { deletionProgress.value = nil }
    }

    func performRemoval(
        freeBytes: @escaping () -> Int64? = CleanupModel.availableBytes,
        runWorktrees: ((WorktreePlan) -> WorktreeRemoval.Outcome)? = nil,
        makeBrowserSession: @escaping (Set<String>) -> CleanupBrowserSession = {
            .init(approved: $0, controller: WorkspaceBrowserController())
        },
        rechecked: (() -> Void)? = nil,
        finished: (() -> Void)? = nil
    ) {
        guard let removal = approvedRemoval, let confirmation, !working else { return }
        let plan = removal.plan, offers = removal.offers
        working = true
        DiskSpaceCache.shared.deletionInProgress = true
        // One focus guard for the whole deletion, browser relaunches included.
        if finished == nil { CleanupFocusReturnWatcher.beginOperation() }
        discardConfirmation()
        let interrupted = scanning || reviewing || enrichingWorktrees
        cancelScan()
        let measured = engine.selectionEstimator.measuredFolders
        @Sendable func measuredBytes(_ roots: [String]) -> Int64? {
            let known = roots.compactMap { measured[$0]?.bytes }
            return roots.isEmpty || known.count < roots.count ? nil : known.reduce(0, +)
        }
        @Sendable func worktreeItem(_ row: WorktreeRow) -> CleanupDeletionRun.Item {
            .init(id: row.id, name: row.displayName, path: row.id, estimatedBytes: measuredBytes(row.spaceRoots) ?? row.deleteBytes,
                  backupEstimate: row.node.backupEstimate, history: .init(id: row.id, title: row.displayName, source: "worktrees", kind: "worktree",
                                 paths: [row.id], estimatedBytes: row.deleteBytes))
        }
        /// Folders whose blocks are counted. Conversations report each file as it goes; Docker's are inside its machine.
        @Sendable func spaceRoots(_ row: CleanupRow) -> [String] {
            row.source == .docker || row.conversationFilter != nil ? [] : row.measureRoots
        }
        @Sendable func offerItem(_ row: CleanupRow) -> CleanupDeletionRun.Item {
            .init(id: row.id, name: row.title, path: row.paths.first ?? row.revealPath ?? row.measureRoots.first ?? row.identities.keys.min(),
                  estimatedBytes: measuredBytes(spaceRoots(row)) ?? row.estimate?.bytes,
                  recoversLater: row.source == .docker, history: row.historyInfo)
        }
        let history = CleanupHistory.shared.beginRun(.init(
            appVersion: Telemetry.appVersion(), appBuild: Telemetry.appBuild(), account: NSUserName(),
            tab: filter == .safe ? "safe" : "all", conversationFilter: conversationFilter.rawValue,
            rows: offers.map { .init(id: $0.id, title: $0.title, source: $0.source.rawValue, filter: $0.conversationFilter?.rawValue) },
            worktrees: plan.deletions.map { .init(id: $0.id, title: $0.displayName, source: "worktrees") },
            selectedItems: confirmation.count,
            estimatedBytes: confirmation.total.incomplete ? nil
                : CleanupDeletionBreakdown.Estimate.sum(confirmation.total.freed, confirmation.total.estimatedFreed),
            estimateIncomplete: confirmation.total.incomplete || confirmation.total.isProvisional))
        let run = CleanupDeletionRun(items: plan.deletions.map(worktreeItem) + offers.map(offerItem),
                                     selection: confirmation.total, history: history)
        deletionRun = run
        run.observe { [weak self] snapshot in
            guard let self else { return }
            self.deletionProgress.value = snapshot
            guard let completion = snapshot.completion else { return }
            self.deletionRun = nil
            self.applyRemoval(snapshot, completion: completion)
            DiskSpaceCache.shared.deletionInProgress = false
            DiskSpaceCache.shared.invalidate()
            // Show the new free space now, without waiting for the rescan below.
            DispatchQueue.global(qos: .utility).async {
                let disk = DiskSpaceCache.shared.freshReading()
                DispatchQueue.main.async { self.publishDisk(disk) }
            }
            self.result = completion.result
            self.working = false
            if finished == nil {
                DiskService.shared.invalidateMeasurements()
                CleanupFocusReturnWatcher.resultShown()
            }
            self.recheckRemoval(snapshot, plan: plan, offers: offers, context: removal.context) { [weak self] in
                if interrupted { self?.scan(.cleanup) }
                rechecked?()
            }
            finished?()
        }
        let engine = self.engine
        // The owner is watching this: a lower priority made it several times slower.
        DispatchQueue.global(qos: .userInitiated).async {
            let isCancelled = { run.snapshot().cancellationRequested }
            // One count for the whole run: the names of a file can be in a worktree, a cache and a conversation.
            let ledger = CleanupFS.RemovalLedger()
            let space = CleanupRecoveredSpace(known: measured, isCancelled: isCancelled)
            let before = freeBytes()
            history.recordFreeSpace(before: before, after: nil)
            var removed = Set<String>(), skipped = 0
            var notes: [String] = [], integrityWarnings: [String] = []
            let entryOwner = removal.context?.entryOwner ?? { _, uid in uid }
            // One at a time: a worktree that fails its last check stays, and the others go on.
            for proposed in plan.deletions {
                guard run.begin(worktreeItem(proposed)) else { break }
                let row: WorktreeRow
                switch Self.prepare(proposed, entryOwner: entryOwner, isCancelled: isCancelled) {
                case .ready(let checked): row = checked
                case let .kept(reason, refreshed):
                    if isCancelled() { run.abandon(); continue }
                    run.finish(deleted: false, bytes: 0, reason: reason, kept: true, nextStep: CleanupNextStep.after(reason).text)
                    notes.append(proposed.displayName + " · " + reason)
                    skipped += 1
                    DispatchQueue.main.async { self.keepWorktree(proposed.id, refreshed: refreshed) }
                    continue
                }
                if isCancelled() { run.abandon(); break }
                var single = plan
                single.deletions = [row]
                single.empty = []
                // Links into something else that is also being deleted do not count as someone else's.
                single.otherDeletionRoots = plan.affectedRoots.filter { $0 != row.id } + plan.otherDeletionRoots
                let start = space.before(row.spaceRoots), linked = ledger.totals.sharedElsewhere
                // That walk can take a while, and nothing has been touched yet.
                if isCancelled() { run.abandon(); break }
                let outcome: WorktreeRemoval.Outcome
                if let runWorktrees {
                    outcome = runWorktrees(single)
                } else {
                    let capture = removal.context?.liveUsage ?? { WorktreeProcessUsage.capture() }
                    outcome = CleanupFS.ledger.withValue(ledger) {
                        WorktreeRemoval.runLive(single, captureUsage: capture, allowTermination: removal.allowTermination,
                            recoveryLog: WorktreeRemoval.trashLogURL, progress: run.report,
                            home: removal.context?.home ?? FileManager.default.homeDirectoryForCurrentUser.path, entryOwner: entryOwner)
                    }
                }
                let deleted = outcome.removed.contains(row.id), problem = outcome.reasons[row.id] ?? outcome.problems.first
                let bytes = space.recovered(recorded: outcome.deletedBytes[row.id] ?? 0, done: deleted, before: start)
                let partial = !deleted && bytes > 0 ? CleanupPartialDeletion(deletedFolders: [diskBytes(bytes)],
                    keptFolders: [problem ?? tx("Cala could not complete the operation.", "Cala no pudo completar la operación.")]) : nil
                run.finish(deleted: deleted, bytes: bytes, reason: problem,
                           // Without a reason per item the executor is a test's stand-in, and its refusals are failures.
                           kept: outcome.keptBeforeUnlink.contains(row.id) ? true : outcome.reasons[row.id] == nil ? false : nil,
                           partial: partial, nextStep: partial == nil ? outcome.nextSteps[row.id]?.text : nil,
                           backup: outcome.backupBytes[row.id] ?? 0,
                           shared: space.sharedAfterAll(row.spaceRoots, before: start, linked: ledger.totals.sharedElsewhere - linked))
                if deleted { removed.insert(row.id) } else { skipped += 1 }
                notes += outcome.problems
                integrityWarnings += outcome.integrityWarnings
            }
            if !plan.empty.isEmpty, !isCancelled() {
                var rest = plan
                rest.deletions = []
                notes += CleanupFS.ledger.withValue(ledger) {
                    WorktreeRemoval.runLive(rest, captureUsage: removal.context?.liveUsage ?? { WorktreeProcessUsage.capture() },
                        allowTermination: removal.allowTermination, recoveryLog: WorktreeRemoval.trashLogURL).problems
                }
            }
            var executions: [CleanupEngine.Execution] = []
            var discovery: (previous: UUID, current: UUID)?
            if var context = removal.context, !offers.isEmpty {
                context.now = Date()
                context.allowProcessTermination = removal.allowTermination
                // Stops the checks and the waits. An item that is already being deleted is finished.
                context.isCancelled = run.shouldStopPreparing
                context.stopRequested = isCancelled
                let session = makeBrowserSession(removal.approvedBrowserIDs)
                session.stopWaiting = isCancelled
                session.onWaiting = run.reportWaiting
                var start: CleanupRecoveredSpace.Before?, linked: Int64 = 0
                // Wait for a canceled offer scan to leave the engine before rotating approvals.
                self.offerScanQueue.sync {
                    // Bound here, on the queue that deletes: a task-local value does not follow a queue hop.
                    executions = CleanupFS.ledger.withValue(ledger) { engine.performMeasured(offers, context, browsers: session,
                        shouldStart: { row in
                            guard run.begin(offerItem(row)) else { return false }
                            start = space.before(spaceRoots(row))
                            linked = ledger.totals.sharedElsewhere
                            return true
                        }, progress: run.report, didPostpone: { _ in run.abandon() }, didFinish: { execution in
                            let result = execution.result
                            // Canceled while it was being checked or waited for: nothing was deleted, so it was not run.
                            let untouched = !result.done && (result.freedBytes ?? 0) == 0
                            if untouched, run.shouldStopPreparing() { return run.abandon() }
                            if untouched, result.problems.isEmpty, let partial = result.partialDeletion,
                               partial.notRun != nil, partial.deletedFolders.isEmpty { return run.abandon() }
                            let row = offers.first { $0.id == result.rowID }, roots = row.map(spaceRoots) ?? []
                            run.finish(deleted: result.done,
                                       bytes: row?.source == .docker ? result.freedBytes
                                           : space.recovered(recorded: result.freedBytes, done: result.done, before: start),
                                       reason: execution.browserIssue?.message ?? result.problems.first,
                                       kept: execution.browserIssue != nil || result.deletionWasBlocked ? true : nil,
                                       partial: result.partialDeletion,
                                       nextStep: execution.browserIssue?.nextStep ?? result.nextStep,
                                       shared: space.sharedAfterAll(roots, before: start, linked: ledger.totals.sharedElsewhere - linked))
                        }, didChangeDiscovery: { discovery = ($0, $1) }) }
                }
            }
            let stopped = run.snapshot()
            let stayed = (plan.deletions.map { ($0.id, $0.spaceRoots) } + offers.map { ($0.id, spaceRoots($0)) }).filter { id, roots in
                if case .deleted? = stopped.states[id] { return false }
                return roots.contains { measured[$0]?.shared != false }
            }
            // Now that the rest is gone, what stayed may be the only owner of blocks it shared.
            if !stayed.isEmpty { run.measureRemaining { space.remaining(stayed.map { (id: $0.0, roots: $0.1) }) } }
            let after = freeBytes()
            history.recordFreeSpace(before: nil, after: after)
            let browsers = Array(Set(executions.compactMap(\.browserIssue)))
            // What was canceled before it began did not fail.
            let attempted = executions.filter { stopped.states[$0.result.rowID] != nil }
            skipped += attempted.filter { execution in
                let partial = execution.result.partialDeletion
                return !execution.result.done && execution.browserIssue == nil && !(partial?.notRun != nil && partial?.keptFolders.isEmpty == true)
            }.reduce(0) { $0 + max(0, $1.result.skippedItems ?? 1) }
            notes += attempted.filter { !$0.result.done }.flatMap { $0.result.problems } + executions.flatMap(\.result.warnings)
            let final = run.snapshot()
            let result = CleanupResult(freed: final.freed, browserIssues: browsers, skipped: skipped, failed: final.unfinished,
                                       cleanupNotes: notes, integrityWarnings: integrityWarnings, breakdown: final.breakdown)
            run.complete(.init(result: result, removedWorktrees: removed, processedOfferIDs: executions.map(\.result.rowID),
                               diskChange: before.flatMap { start in after.map { $0 - start } }, discovery: discovery))
        }
    }

    private func applyRemoval(_ snapshot: CleanupDeletionRun.Snapshot, completion: CleanupDeletionRun.Completion) {
        let deleted = Set(snapshot.states.compactMap { id, state -> String? in
            if case .deleted = state { return id }
            return nil
        })
        let steps = Dictionary(snapshot.items.map { ($0.id, snapshot.nextStep(for: $0)) }, uniquingKeysWith: { first, _ in first })
        for (id, state) in snapshot.states {
            func advised(_ reason: String) -> String { [reason, steps[id] ?? nil].compactMap { $0 }.joined(separator: " ") }
            switch state {
            case let .kept(reason):
                removalDetails[id] = .init(.neutral, "checkmark.shield", tx("Kept", "Conservado"), advised(reason))
            case let .partial(partial):
                removalDetails[id] = .init(.caution, "circle.lefthalf.filled", tx("Partly deleted", "Borrado en parte"),
                                           advised(snapshot.reasons[id].map { partial.detail + ". " + $0 } ?? partial.detail))
            case let .notExecuted(reason):
                removalDetails[id] = .init(.neutral, "minus.circle", tx("Not run", "Sin ejecutar"), reason)
            case let .failed(reason):
                removalDetails[id] = .init(.danger, "xmark.octagon", tx("Failed", "Falló"), advised(reason))
            case .deleted: removalDetails[id] = nil
            default: break
            }
        }
        let deletedOffers = deleted.subtracting(completion.removedWorktrees)
        func rebased(_ row: CleanupRow) -> CleanupRow {
            guard let change = completion.discovery, let discovery = row.discovery,
                  discovery.generation == change.previous else { return row }
            var current = row
            current.discovery = .init(generation: change.current, home: discovery.home, claimed: discovery.claimed)
            return current
        }
        rows = rows.filter { !deletedOffers.contains($0.id) }.map(rebased)
        for id in sourceChoices.keys where !deletedOffers.contains(id) {
            if let choice = sourceChoices[id] { sourceChoices[id] = (rebased(choice.row), choice.checked) }
        }
        for id in deletedOffers { sourceChoices.removeValue(forKey: id) }
        for id in completion.removedWorktrees { worktreeChoices.removeValue(forKey: id) }
        worktrees.removeAll { completion.removedWorktrees.contains($0.id) }
        selected.subtract(deletedOffers)
        actions = actions.filter { !completion.removedWorktrees.contains($0.key) }
        refreshSelectionSize(force: true)
    }

    private func cancelRemovalRefresh() {
        removalRefresh?.cancel()
        removalRefresh = nil
        recheckingRemoval = false
    }

    private func recheckRemoval(_ snapshot: CleanupDeletionRun.Snapshot, plan: WorktreePlan, offers: [CleanupRow],
                                context: CleanupContext?, finished: (() -> Void)?) {
        let processed = Set(snapshot.states.compactMap { id, state in
            if case .notExecuted = state { return nil as String? }
            return id
        })
        let repos = Set(plan.deletions.filter { processed.contains($0.id) }.map(\.repoRoot))
        let attempted = offers.filter { processed.contains($0.id) }
        let affectedPaths = CleanupRules.PathIndex(attempted.flatMap(CleanupRules.preparedSelectionRoots)
                                                 + plan.deletions.filter { processed.contains($0.id) }.map(\.id))
        let groupMembers = rows.filter { affectedPaths.overlaps(CleanupRules.preparedSelectionRoots($0)) }
        let groups = Set((attempted + groupMembers).map(CleanupEngine.refreshGroup))
        let candidates = rows.filter { groups.contains(CleanupEngine.refreshGroup(for: $0)) }
        guard !processed.isEmpty else { finished?(); return }
        let token = ModuleCancellation()
        removalRefresh = token
        recheckingRemoval = true
        var scopedContext = context
        scopedContext?.isCancelled = { token.isCancelled }
        scopedContext?.scanUsage = nil
        let refreshedContext = scopedContext
        let engine = self.engine, worktreeEngine = self.worktreeEngine, worktreeQueue = worktreeScanQueue
        let markedCopies = worktrees.filter { repos.contains($0.repoRoot) && actions[$0.id] == .delete }
        offerScanQueue.async { [weak self] in
            guard !token.isCancelled else { return }
            let refreshed = refreshedContext.map { engine.recheckAfterRemoval(candidates, $0) } ?? []
            let copies = refreshedContext.flatMap { context in
                repos.isEmpty ? nil : worktreeQueue.sync {
                    Self.scanRepos(context, engine: worktreeEngine, logURL: WorktreeRemoval.trashLogURL,
                                   readOnly: true, liveProcesses: true, onlyRepos: repos)
                }
            }
            let disk = DiskSpaceCache.shared.freshReading()
            let newRows = Dictionary(refreshed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let newCopies = Dictionary((copies?.rows ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            // These walk whole inventories, which can hold hundreds of thousands of files. Keep them off the main thread.
            let within = Set(candidates.filter { old in newRows[old.id].map { $0.staysWithin(old) } == true }.map(\.id))
            let unchanged = Set(markedCopies.filter { old in newCopies[old.id].map { old.matchesPreviewLosses($0) } == true }.map(\.id))
            DispatchQueue.main.async {
                guard let self, self.removalRefresh === token else { return }
                let checkedIDs = Set(candidates.map(\.id))
                var invalid = Set<String>()
                if !checkedIDs.isEmpty, refreshedContext != nil {
                    self.rows = self.rows.map { old in
                        guard checkedIDs.contains(old.id) else { return old }
                        if self.selected.contains(old.id) {
                            if let new = newRows[old.id], within.contains(old.id) {
                                self.sourceChoices[old.id] = (new, true)
                            } else { invalid.insert(old.id) }
                        }
                        if let new = newRows[old.id] { return new }
                        var unavailable = old
                        unavailable.operation = .none
                        unavailable.estimate = nil
                        unavailable.isMeasuring = false
                        return unavailable
                    }
                }
                if let copies {
                    let hiddenPaths = Set(copies.hidden.values.flatMap { $0.keys })
                    for old in self.worktrees where repos.contains(old.repoRoot) && self.actions[old.id] == .delete {
                        guard let row = newCopies[old.id], row.node.identity == old.node.identity,
                              row.node.head == old.node.head, row.warning == old.warning,
                              row.sharedAccess.users == old.sharedAccess.users, row.processUsers.isSubset(of: old.processUsers),
                              !row.usageUnknown, unchanged.contains(old.id) else {
                            invalid.insert(old.id)
                            continue
                        }
                    }
                    self.worktrees = self.worktrees.filter { !hiddenPaths.contains($0.id) }.map { old in
                        guard var current = newCopies[old.id] else { return old }
                        if current.usageUnknown { current.sharedAccess = old.sharedAccess }
                        return current
                    }
                    for repo in repos { self.hiddenWorktrees[repo] = copies.hidden[repo] }
                    self.backups = (self.backups.filter { !repos.contains($0.repoRoot) } + copies.backups)
                        .sorted { $0.date > $1.date }
                }
                if !invalid.isEmpty {
                    self.invalidateMarks(invalid)
                    self.reportCancelledMark()
                }
                self.publishDisk(disk)
                self.refreshSelectionSize(force: true)
                self.cancelRemovalRefresh()
                finished?()
            }
        }
    }
}

extension CleanupModel {
    var visibleSections: [CleanupNode] {
        if let cached = cachedSections[filter] { return cached }
        let result = ["temporary", "worktrees", "conversations", "programming", "scan-issues"].flatMap { id -> [CleanupNode] in
            if let part = sectionParts[filter]?[id] { return part }
            let part = CleanupTiming.measure("main build cleanup section") { () -> [CleanupNode] in
                sectionBuildCount += 1
                let section = section(id)
                if let visible = section.filtered(filter) {
                    let node = visible.cachingAggregates()
                    indexSizeNodes(node)
                    return [node]
                }
                guard section.children.isEmpty, showsScanProgress && scanning && progress.loading(id) else { return [] }
                return [CleanupNode(id: id, title: section.title, kind: .section)]
            }
            sectionParts[filter, default: [:]][id] = part
            return part
        }
        cachedSections[filter] = result
        cachedVisibleIDs[filter] = Set(result.flatMap(\.items).filter { $0.visible(in: filter) }.map(\.id))
        cachedCheckAll[filter] = result.flatMap(groupItems)
        return result
    }

    private func indexSizeNodes(_ node: CleanupNode) {
        for item in node.items { sizeNodesByRow[item.id, default: []].insert(node.id) }
        for child in node.children { indexSizeNodes(child) }
    }

    private var sections: [CleanupNode] {
        ["temporary", "worktrees", "conversations", "programming", "scan-issues"].map(section)
    }

    private func section(_ id: String) -> CleanupNode {
        let offers: [CleanupRow]
        if id == "worktrees" || id == "scan-issues" { offers = [] }
        else {
            offers = windowOffers.filter { $0.source.cleanupSection == id } + offerRows.map(checkingApps).filter {
                $0.source.cleanupSection == id && (removalDetails[$0.id] != nil || $0.isShownBlocked) && !cachedOfferIDs.contains($0.id)
            }
        }
        switch id {
        case "temporary":
            let browsers = offers.filter { $0.source == .browsers }
            let browserProfiles = Dictionary(grouping: browsers) { $0.requiresClosedApps.first ?? $0.id }
            let browserGroups = browserProfiles.keys.sorted().compactMap { key -> CleanupNode? in
                guard let profiles = browserProfiles[key], let first = profiles.first else { return nil }
                let categories = Dictionary(grouping: profiles) { BrowserCacheCategory(rowID: $0.id) ?? .pages }
                let children = BrowserCacheCategory.allCases.compactMap { category -> [CleanupNode]? in
                    guard let rows = categories[category] else { return nil }
                    let ordinary = rows.filter { $0.sharedAccess.users.isEmpty && !$0.isShownBlocked }
                    let details = ordinary.compactMap { removalDetails[$0.id] }
                    let categoryNode = CleanupNode(id: "browser:" + key + ":" + category.rawValue, title: category.title,
                                                   removalResults: details, groupedItems: ordinary.map(CleanupItem.offer))
                    return [categoryNode].filter { !$0.groupedItems.isEmpty } + rows.filter { !$0.sharedAccess.users.isEmpty || $0.isShownBlocked }.map(offerNode)
                }.flatMap { $0 }
                let quitNote = first.openBrowserIDs(runningApps).isEmpty ? nil :
                    tx("Cala will quit \(first.title) and reopen it.", "Cala cerrará \(first.title) y lo volverá a abrir.")
                return CleanupNode(id: "browser:" + key, title: first.title, kind: .group,
                                   detail: quitNote, noteSymbol: "arrow.clockwise", children: children)
            }
            return CleanupNode(id: id, title: CleanupWindowText.temporary, kind: .section,
                detail: tx("Browsers recreate these files as needed.", "Los navegadores vuelven a crear estos archivos."),
                children: browserGroups)
        case "worktrees":
            let projects = Dictionary(grouping: worktrees, by: \.repoRoot)
            return CleanupNode(id: id, title: "Worktrees", kind: .section,
                detail: tx("Before deleting, Git saves changes and commits. Get them back with “Recover a worktree…”. Dependencies and build output (node_modules, .next…) aren’t copied. They rebuild.",
                           "Antes de borrar, Git guarda los cambios y commits. Los recuperas con «Recuperar un worktree…». Las dependencias y compilados (node_modules, .next…) no se copian. Se regeneran."),
                children: projects.keys.sorted().compactMap { path in projects[path].map { worktreeProject(path, $0) } })
        case "scan-issues":
            let issues = worktreeProblems.map { problem in
                let reason = CleanupStatus.unverified(problem.message, label: tx("Not checked", "Sin revisar"))
                return CleanupNode(id: "worktree-problem:" + problem.repoRoot, title: problem.repoName,
                                   status: reason, facts: [reason], help: problem.repoRoot, diagnostic: true)
            }
            return CleanupNode(id: id, title: tx("Scan issues", "Problemas del análisis"), kind: .section,
                detail: tx("Cala couldn’t check these projects, so it doesn’t offer their worktrees. Nothing here is deleted.",
                           "Cala no pudo revisar estos proyectos, así que no ofrece sus worktrees. Aquí no se borra nada."),
                children: issues)
        case "conversations":
            let histories = offers.filter {
                $0.conversationFilter != nil && (filter == .all || $0.sharedAccess.users.isEmpty)
                    && (removalDetails[$0.id] != nil || CleanupItem.offer($0).visible(in: filter))
            }
            let current = histories.filter { $0.conversationFilter == conversationFilter }
                .sorted { !$0.isCodexHistory && $1.isCodexHistory }
            return CleanupNode(id: id, title: CleanupWindowText.conversations, kind: .section,
                subtitle: tx("Claude Code and Codex", "Claude Code y Codex"),
                detail: !current.isEmpty
                    ? tx("Deleted forever. Cala keeps open conversations, those from the last 24 hours, and agent memory.",
                         "Se borran para siempre. Cala conserva las abiertas, las de las últimas 24 horas y la memoria de los agentes.")
                    : tx("There are no conversations for this age and filter.", "No hay conversaciones para esta antigüedad y este filtro."),
                showsAgePicker: true, hasOtherAges: !histories.isEmpty,
                children: current.map(offerNode))
        default:
            let projectsByKey = dependencyProjects(in: offers)
            let projectNodes = orderedDependencyKeys(projectsByKey).compactMap { key in
                projectsByKey[key].map { dependencyProject(key, $0) }
            }
            let dependencyGroup = CleanupNode(id: "dependencies", title: CleanupWindowText.dependencies, kind: .group,
                subtitle: "node_modules, .next, .venv, .build…",
                detail: tx("They’re recreated when you install or build (npm install, pip install…). Anything you edited inside these folders is lost.",
                           "Se vuelven a crear al instalar o compilar (npm install, pip install…). Lo que hayas editado dentro de estas carpetas se pierde."),
                noteSymbol: "arrow.clockwise", children: projectNodes)
            let tools = offers.filter { $0.source == .toolCaches && !$0.isGoCache }
            let toolGroup = CleanupNode(id: "tools", title: tx("Tool caches", "Cachés de herramientas"), kind: .group,
                detail: tx("Tools recreate them when needed. All of their contents are deleted.",
                           "Las herramientas las vuelven a crear cuando las necesitan. Se borra todo su contenido."),
                noteSymbol: "arrow.clockwise", children: tools.map(offerNode))
            let xcode = offers.filter { $0.source == .xcode }
            let xcodeGroup = CleanupNode(id: "xcode", title: tx("Xcode build files", "Archivos de compilación de Xcode"),
                kind: .group, detail: tx("Xcode recreates them when building.", "Xcode los vuelve a crear al compilar."),
                noteSymbol: "arrow.clockwise", children: xcode.map(offerNode))
            let docker = offers.filter { $0.source == .docker }
            let dockerGroup = CleanupNode(id: "docker", title: "Docker", kind: .group,
                detail: tx("Deleted through Docker. Volumes may hold databases.", "Se borran con Docker. Los volúmenes pueden tener bases de datos."),
                children: docker.map(offerNode))
            return CleanupNode(id: id, title: CleanupWindowText.programming, kind: .section,
                children: [dependencyGroup, toolGroup, xcodeGroup].filter(\.canExpand)
                    + offers.filter(\.isGoCache).map(offerNode) + [dockerGroup].filter(\.canExpand))
        }
    }

    private func dependencyProjects(in offers: [CleanupRow]) -> [String: [CleanupRow]] {
        Dictionary(grouping: offers.filter { $0.source == .projects }) { $0.revealPath ?? $0.projectName ?? $0.id }
    }

    private func orderedDependencyKeys(_ projects: [String: [CleanupRow]]) -> [String] {
        let sorted = projects.map { key, rows in
            (key: key, lastUsed: rows.compactMap(\.lastUsed).max() ?? .distantFuture,
             title: rows.first.map { $0.projectName ?? $0.title } ?? key)
        }.sorted {
            if $0.lastUsed != $1.lastUsed { return $0.lastUsed < $1.lastUsed }
            let comparison = $0.title.localizedStandardCompare($1.title)
            return comparison == .orderedSame ? $0.key < $1.key : comparison == .orderedAscending
        }
        return Self.retainingOrder(dependencyProjectOrder, replacingWith: sorted.map(\.key), id: { $0 })
    }

    private func offerNode(_ row: CleanupRow) -> CleanupNode {
        let facts = row.cleanupFacts
        let title = row.isGoCache ? tx("Go build cache", "Caché de compilación de Go") : row.confirmationName
        return CleanupNode(id: row.id, title: title, date: row.lastUsed.map { CleanupWindowText.age($0) },
                           status: facts.first, facts: facts, detail: row.blockedReason ?? row.openAppReason,
                           removalResults: removalDetails[row.id].map { [$0] } ?? [], help: row.detail, item: row.isShownBlocked ? nil : .offer(row), diagnostic: row.isShownBlocked,
                           diagnosticSharedAccess: row.isShownBlocked ? row.sharedAccess : nil)
    }

    private func dependencyProject(_ key: String, _ rows: [CleanupRow]) -> CleanupNode {
        guard let first = rows.first else { return CleanupNode(id: key, title: key, kind: .group) }
        let name = first.projectName ?? first.title
        if rows.count == 1 {
            var node = offerNode(first)
            node.title = name
            node.subtitle = first.detail.isEmpty ? nil : first.detail
            return node
        }
        return CleanupNode(id: "project:" + key, title: name, kind: .dependencyProject, children: rows.map { row in
            var node = offerNode(row)
            if !row.detail.isEmpty { node.title = row.detail }
            return node
        })
    }

    private func worktreeProject(_ path: String, _ rows: [WorktreeRow]) -> CleanupNode {
        let name = (path as NSString).lastPathComponent
        let leaves = rows.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
            .map { row in
                let facts = row.cleanupFacts()
                return CleanupNode(id: row.id, title: row.displayName,
                    date: row.lastActivity.map { CleanupWindowText.age($0) },
                    status: facts.first, facts: facts, detail: row.deletionObstacle?.status.detail, projectPrefix: name,
                    removalResults: removalDetails[row.id].map { [$0] } ?? [], help: row.id,
                    item: row.canSelectForCleanup ? .worktree(row) : nil, diagnostic: !row.canSelectForCleanup,
                    diagnosticSharedAccess: row.canSelectForCleanup ? nil : row.sharedAccess)
            }
        if let only = leaves.first, leaves.count == 1 { return only }
        return CleanupNode(id: "worktree-project:" + path, title: name,
                           kind: .worktreeProject, help: path, children: leaves)
    }

}

struct CleanupReview {
    enum LargeFileSearch: Equatable {
        case failed, empty, matches
    }

    enum Place: String, CaseIterable {
        case downloads, documents, desktop, trash, largeFiles

        var title: String {
            switch self {
            case .downloads: return tx("Downloads", "Descargas")
            case .documents: return tx("Documents", "Documentos")
            case .desktop: return tx("Desktop", "Escritorio")
            case .trash: return tx("Trash", "Papelera")
            case .largeFiles: return tx("Files larger than 1 GB", "Archivos de más de 1 GB")
            }
        }

        func url(home: URL) -> URL {
            let folder: String
            switch self {
            case .downloads: folder = "Downloads"
            case .documents: folder = "Documents"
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
            let folder = place.url(home: home)
            if place != .largeFiles {
                workspace.open(folder)
            } else if !largeFiles.isEmpty {
                workspace.activateFileViewerSelecting(largeFiles.map(\.url))
            } else {
                DispatchQueue.global(qos: .userInitiated).async {
                    guard let search = CleanupReview.savedSearch(query: CleanupReview.largeFilesQuery, scope: folder, title: place.title) else { return }
                    DispatchQueue.main.async { NSWorkspace.shared.open(search) }
                }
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

    static let manualPlaces: [Place] = [.downloads, .documents, .desktop, .trash]

    var manualCards: [Card] {
        Self.manualPlaces.map { place in cards.first { $0.place == place } ?? Card(place: place) }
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

    fileprivate func searchProjects() {
        guard let window, window.attachedSheet == nil else { return }
        CleanupModel.shared.addFolder(to: window)
    }

    func show() {
        let model = CleanupModel.shared
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 800),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable],
                             backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.delegate = self
            let host = NSHostingView(rootView: CleanupView(model: model))
            // The document window sets its size independently of the changing scan content.
            host.sizingOptions = []
            w.contentView = host
            w.contentMinSize = NSSize(width: 710, height: 460)
            w.center()
            window = w
        }
        guard let window else { return }
        window.title = CleanupText.title.text()
        NSApp.activate(ignoringOtherApps: true)
        if window.isMiniaturized { window.deminiaturize(nil) }
        (window.attachedSheet ?? window).makeKeyAndOrderFront(nil)
        CleanupHistory.shared.pruneIfDue()
        if model.beginWindowSession() {
            model.scan(.reopen)
            model.pruneBackups(support: WorktreeRemoval.trashLogURL.deletingLastPathComponent())
        }
    }

    /// Returns the open window to the front without rescanning or touching its content. Never pulls the owner
    /// to another Space: a window that is not on the visible one is left alone (returns false).
    @discardableResult
    func bringToFront() -> Bool {
        guard let window, window.isVisible, !window.isMiniaturized, window.isOnActiveSpace else { return false }
        NSApp.activate(ignoringOtherApps: true)
        (window.attachedSheet ?? window).makeKeyAndOrderFront(nil)
        return true
    }

    func handleApplicationReopen() -> Bool {
        guard let window, window.isMiniaturized || window.isMainWindow || window.attachedSheet?.isKeyWindow == true else {
            return false
        }
        show()
        return true
    }

    func windowWillClose(_ notification: Notification) {
        CleanupModel.shared.closeWindow()
    }
}

struct CleanupGroupCheckbox: NSViewRepresentable {
    let title: String
    let selection: CleanupGroupSelection
    let enabled: Bool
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
        button.setAccessibilityLabel(title)
        button.isEnabled = enabled
        switch selection {
        case .off: button.state = .off
        case .mixed: button.state = .mixed
        case .on: button.state = .on
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSButton, context: Context) -> CGSize? {
        nsView.intrinsicContentSize
    }
}

private struct CleanupTextLink<Label: View>: View {
    let action: () -> Void
    @ViewBuilder let label: (Bool) -> Label
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            label(hovering && isEnabled)
        }
        .buttonStyle(.plain)
        .settingsPointer()
        .onHover { hovering = $0 }
    }
}

private extension View {
    func cleanupCard() -> some View {
        background {
            let shape = RoundedRectangle(cornerRadius: 10)
            shape.fill(Color(nsColor: .controlBackgroundColor))
            shape.fill(.primary.opacity(0.035))
        }
            .overlay {
                RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.08))
                    .allowsHitTesting(false)
            }
    }
}

private struct CleanupNodeView: View {
    let node: CleanupNode
    let indent: Int
    let model: CleanupModel
    let expansion: CleanupExpansion
    let selectionRevision: Int
    let filter: CleanupFilter
    let working: Bool

    @State private var hovered = false
    @State private var showingInfo = false
    @FocusState private var infoFocused: Bool

    private var expanded: Bool { expansion.isExpanded(node) }
    private var titleInset: CGFloat { CGFloat(indent) * 18 }
    private var childIndent: Int { indent + (node.kind == .worktreeProject || node.kind == .dependencyProject ? 1 : 0) }
    private var isSection: Bool { node.kind == .section }
    private var disclosureLabel: String {
        expanded ? tx("Hide \(node.title)", "Ocultar \(node.title)") : tx("Show \(node.title)", "Mostrar \(node.title)")
    }

    var body: some View {
        if !isSection { Divider().opacity(0.65) }
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                disclosure.frame(width: 20)
                checkbox.frame(width: 26, alignment: .leading)
                title
                    .padding(.leading, titleInset)
                    .padding(.trailing, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !node.showsAgePicker {
                    Text(node.childCount ?? node.date ?? "")
                        .font(.caption)
                        .foregroundStyle(node.childCount == nil ? Color.secondary : Color(nsColor: .tertiaryLabelColor))
                        .lineLimit(1)
                        .frame(width: 104, alignment: .leading)
                }
                if filter == .all || node.showsAgePicker || node.hasUnbackedLoss {
                    ZStack(alignment: .leading) {
                        Color.clear.accessibilityHidden(true)
                        statusColumn
                    }
                    .frame(width: node.showsAgePicker ? 190 : 182)
                    .frame(minHeight: 22)
                }
                CleanupSizeColumn(node: node, model: model, observation: model.sizeObservation(node.id),
                                  selectionRevision: selectionRevision)
                    .frame(width: isSection ? 145 : (node.kind == .item ? 96 : 118), alignment: .trailing)
            }
            .padding(.leading, 8)
            .padding(.trailing, 16)
            .padding(.vertical, 4)
            .fixedSize(horizontal: false, vertical: true)
            .frame(minHeight: isSection ? 40 : 32)
            .contentShape(Rectangle())
            .background(.primary.opacity(hovered && node.kind == .item ? 0.045 : 0))
            .onHover { hovered = $0 }
            .disabled(working)

            if let detail = node.inlineDetail {
                Label(detail, systemImage: node.removalResults.isEmpty ? node.noteSymbol : (node.rowStatus?.symbol ?? node.noteSymbol))
                    .font(.caption)
                    .foregroundStyle(node.removalResults.isEmpty ? Color.secondary : (node.rowStatus?.tone.textColor ?? .secondary))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 54 + titleInset)
                    .padding(.trailing, 16)
                    .padding(.bottom, 9)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            CleanupBackupNote(node: node, model: model, leading: 54 + titleInset,
                              observation: model.sizeObservation(node.id))
        }
        if expanded && node.canExpand {
            VStack(spacing: 0) {
                ForEach(node.children) { child in
                    CleanupNodeView(node: child, indent: childIndent, model: model, expansion: expansion,
                                    selectionRevision: selectionRevision, filter: filter, working: working)
                }
            }
        }
    }

    @ViewBuilder private var disclosure: some View {
        if node.canExpand {
            Button {
                model.expansion.toggle(node)
            } label: {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .settingsPointer()
            .accessibilityLabel(disclosureLabel)
        } else {
            Color.clear.accessibilityHidden(true)
        }
    }

    @ViewBuilder private var checkbox: some View {
        if node.diagnostic || node.items.isEmpty {
            Color.clear.accessibilityHidden(true)
        } else {
            CleanupGroupCheckbox(title: node.displayTitle, selection: model.groupSelection(node), enabled: !working && model.canToggle(node)) {
                model.toggleSelection(node)
            }
        }
    }

    @ViewBuilder private var title: some View {
        if node.canExpand {
            CleanupTextLink {
                model.expansion.toggle(node)
            } label: { hovering in
                titleLabel(underlined: hovering).contentShape(Rectangle())
            }
            .accessibilityHint(disclosureLabel)
        } else {
            HStack(spacing: 8) {
                titleLabel(underlined: false)
                if node.kind == .item { infoButton }
            }
        }
    }

    /// Names are never cut: what does not fit on one line goes below, and a long name wraps.
    private func titleLabel(underlined: Bool) -> some View {
        let project = indent == 0 ? node.projectPrefix : nil
        let shared = node.rowSharedAccess?.label(accountName: model.accountName)
        return Group {
            if project == nil && node.subtitle == nil && shared == nil {
                titleText(underlined)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 7) {
                        if let project {
                            Text(project).foregroundStyle(.secondary)
                            Image(systemName: "chevron.right").font(.system(size: 8)).foregroundStyle(.tertiary).accessibilityHidden(true)
                        }
                        titleParts(underlined, shared: shared)
                    }
                    .lineLimit(1)
                    VStack(alignment: .leading, spacing: 2) {
                        if let project { Text(project).foregroundStyle(.secondary) }
                        titleParts(underlined, shared: shared)
                    }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .help(node.help.flatMap { $0.isEmpty ? nil : $0 } ?? node.displayTitle)
    }

    private func titleText(_ underlined: Bool) -> some View {
        Text(node.title).underline(underlined)
            .font(.system(size: isSection ? 14 : 13, weight: node.kind == .item ? .regular : .semibold))
    }

    @ViewBuilder private func titleParts(_ underlined: Bool, shared: String?) -> some View {
        titleText(underlined)
        if let subtitle = node.subtitle {
            Text(subtitle).underline(underlined).font(.caption).foregroundStyle(.secondary)
        }
        if let shared {
            Text(shared).font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("cleanup-shared-label")
        }
    }

    private var infoButton: some View {
        Button { showingInfo.toggle() } label: {
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
                .frame(width: 18, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable()
        .focused($infoFocused)
        .opacity(hovered || infoFocused || showingInfo ? 1 : 0.01)
        .accessibilityLabel(tx("Details for \(node.displayTitle)", "Detalles de \(node.displayTitle)"))
        .accessibilityHint(node.facts.first?.detail ?? tx("Shows what happens when you delete this item.", "Muestra qué pasa al eliminar este elemento."))
        .popover(isPresented: $showingInfo, arrowEdge: .bottom) {
            CleanupItemDetails(node: node, accountName: model.accountName)
        }
    }

    @ViewBuilder private var statusColumn: some View {
        if node.showsAgePicker {
            Picker(tx("Conversation age", "Antigüedad de las conversaciones"), selection: Binding(
                get: { model.conversationFilter }, set: model.chooseConversation
            )) {
                ForEach(model.availableConversationFilters, id: \.self) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .controlSize(.small)
            .help(model.conversationFilter.title)
        } else {
            HStack(spacing: 8) {
                if node.checking && node.rowStatus?.kind != .lock && node.rowStatus?.kind != .process {
                    ProgressView().controlSize(.mini).accessibilityHidden(true)
                    Text(tx("Checking…", "Revisando…")).foregroundStyle(.secondary)
                } else if let status = node.rowStatus, !status.label.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: status.symbol).foregroundStyle(status.tone.glyphColor).accessibilityHidden(true)
                        Text(node.showsLossLabel && status.kind == .process ? tx("In use", "En uso") : status.label)
                            .foregroundStyle(status.tone.textColor)
                    }
                    .help(status.label)
                    .accessibilityIdentifier("cleanup-status")
                }
                if node.showsLossLabel {
                    Text(tx("No backup", "Sin copia"))
                        .foregroundStyle(CleanupStatus.Tone.caution.textColor)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .font(.system(size: 12))
        }
    }
}

struct CleanupItemDetails: View {
    let node: CleanupNode
    var accountName: (uid_t) -> String? = CleanupSharedAccess.accountName

    private var path: String? { node.item?.revealPath ?? node.groupedItems.first?.revealPath ?? (node.diagnostic ? node.help : nil) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(node.displayTitle).font(.headline)
            ViewThatFits(in: .vertical) {
                facts
                ScrollView { facts }.frame(height: 290)
            }
            if let path {
                Divider()
                HStack(alignment: .top) {
                    Text(path).foregroundStyle(.secondary).textSelection(.enabled)
                    Spacer(minLength: 6)
                    Button(tx("Reveal", "Mostrar")) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
                        .buttonStyle(.link)
                }
            }
        }
        .font(.callout)
        .padding(14)
        .frame(width: 375)
        .frame(maxHeight: 400)
    }

    private var facts: some View {
        let details = if case .worktree(let row) = node.item { row.cleanupFacts(fullLosses: true) } else { node.facts }
        return VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(details.enumerated()), id: \.offset) { _, fact in
                if let detail = fact.detail {
                    Label {
                        Text(detail).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    } icon: {
                        Image(systemName: fact.symbol).foregroundStyle(fact.tone.glyphColor).accessibilityHidden(true)
                    }
                }
            }
            if let help = node.rowSharedAccess?.help(accountName: accountName) {
                Label(help, systemImage: "person.2").fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct CleanupSizeColumn: View {
    let node: CleanupNode
    let model: CleanupModel
    @ObservedObject var observation: CleanupSizeObservation
    let selectionRevision: Int

    var body: some View {
        let pending = model.hasPendingSize(node)
        let isHeader = node.kind != .item
        return HStack(spacing: 5) {
            if pending { ProgressView().controlSize(.mini).accessibilityLabel(CleanupWindowText.calculating) }
            if let label = model.sizeLabel(node) {
                if node.kind == .section, let selected = label.selected {
                    partialSize(selected, label: label)
                } else {
                    Text(label.total)
                        .foregroundStyle(!isHeader || label.isFullySelected ? Color.primary : Color.secondary)
                }
            } else if case .worktree(let row) = node.item, row.sizeUnavailable {
                Text("—").foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 12, weight: node.kind == .section ? .semibold : .regular).monospacedDigit())
        .lineLimit(1)
        .minimumScaleFactor(0.75)
    }

    private func partialSize(_ selected: String, label: CleanupSizeLabel) -> some View {
        let marked = Text(selected).fontWeight(.semibold).foregroundColor(.primary)
        let total = Text(label.totalRemainder).foregroundColor(.secondary)
        let compactTotal = Text(label.compactTotalRemainder).foregroundColor(.secondary)
        return ViewThatFits(in: .horizontal) {
            Text("\(marked) \(total)").fixedSize()
            Text("\(marked)\(compactTotal)").fixedSize()
            Text(label.total).foregroundStyle(.secondary).fixedSize()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(selected) \(label.totalRemainder)")
    }
}

/// Follows the measurements, like the size of its row.
private struct CleanupBackupNote: View {
    let node: CleanupNode
    let model: CleanupModel
    let leading: CGFloat
    @ObservedObject var observation: CleanupSizeObservation

    var body: some View {
        if let note = model.backupNote(node) {
            Label(note, systemImage: "arrow.uturn.backward")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, leading)
                .padding(.trailing, 16)
                .padding(.bottom, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct CleanupInventoryTitle: View {
    let sections: [CleanupNode]
    let model: CleanupModel
    @ObservedObject var observation: CleanupSizeObservation

    var body: some View {
        let bytes = model.inventoryBytes(sections)
        let size = diskBytes(bytes)
        Text(bytes > 0 ? tx("\(size) to free up", "\(size) para liberar") : tx("Free up space", "Liberar espacio"))
            .font(.system(size: 20, weight: .bold))
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize()
    }
}

struct CleanupView: View {
    @ObservedObject var model: CleanupModel
    var disk: DiskInfo? = nil
    var recordFrame: ((String, CGRect) -> Void)? = nil
    @State private var pendingDiscard: CalaBackup?

    var body: some View {
        let sections = model.visibleSections
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                header(sections)
                toolbar(sections)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 10)

            ScrollView {
                // Measure the current section heights together as the scan inserts and expands rows.
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(sections) { section in
                        VStack(spacing: 0) {
                            CleanupNodeView(node: section, indent: 0, model: model, expansion: model.expansion,
                                            selectionRevision: model.selectionSizeRevision, filter: model.filter, working: model.working)
                            if model.expansion.isExpanded(section) && model.showsScanProgress && model.scanning
                                && model.progress.loading(section.id) {
                                CleanupSkeleton()
                            }
                        }
                        .cleanupCard()
                        .modifier(CleanupFrameProbe(id: section.id, record: recordFrame))
                        if section.id == "worktrees" { hiddenWorktreeFootnote }
                    }
                    if sections.isEmpty && !model.scanning {
                        Text(tx("There’s nothing to clean up with this filter.", "No hay elementos para liberar con este filtro."))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)
                    }
                    if !sections.contains(where: { $0.id == "worktrees" }) { hiddenWorktreeFootnote }
                    reviewSection
                }
                .padding(.horizontal, 24)
                .padding(.top, 2)
                .padding(.bottom, 22)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            footer.background(.primary.opacity(0.025))
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .sheet(isPresented: $model.showRemoval, onDismiss: {
            model.dismissRemoval()
        }) {
            if model.working || model.result != nil {
                CleanupDeletionView(observation: model.deletionProgress, cancel: model.cancelRemoval) { model.showRemoval = false }
            } else if let confirmation = model.confirmation {
                CleanupConfirmationView(confirmation: confirmation) {
                    model.discardConfirmation()
                    model.showRemoval = false
                } confirm: {
                    model.performRemoval()
                }.id(confirmation.id)
            }
        }
        .sheet(isPresented: $model.showRecovery) { recovery }
    }

    @ViewBuilder private var hiddenWorktreeFootnote: some View {
        if let footnote = model.hiddenWorktreeFootnote {
            Text(footnote).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 4)
                .accessibilityIdentifier("cleanup-hidden-worktrees")
                .modifier(CleanupFrameProbe(id: "hidden-worktrees", record: recordFrame))
        }
    }

    private func header(_ sections: [CleanupNode]) -> some View {
        let summary = model.summary
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 14) {
                CleanupInventoryTitle(sections: sections, model: model, observation: model.inventorySizeObservation)
                if let disk = disk ?? model.disk { diskStatus(disk, summary: summary) }
                else { Spacer(minLength: 0) }
                Button {
                    model.scan(.manual)
                } label: {
                    HStack(spacing: 5) {
                        if model.scanning || model.reviewing { sizeProgress() }
                        else { Image(systemName: "arrow.clockwise") }
                        Text(model.scanning || model.reviewing ? tx("Scanning…", "Analizando…") : tx("Scan again", "Volver a analizar"))
                    }
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(!model.canRescan)
            }
            CleanupTextLink {
                CleanupWindowController.shared.searchProjects()
            } label: { hovering in
                Text(CleanupWindowText.searchProjects).underline(hovering)
            }
            .disabled(model.working)
            if model.showsScanProgress {
                CleanupProgressView(observation: model.scanProgress)
            }
            if let line = summary.provisionalLine { hint(line) }
            if model.selectedDockerBytes >= 1_000_000 {
                let docker = diskBytes(model.selectedDockerBytes)
                hint(tx("\(docker) of the selection is inside Docker. The Mac may not get it back right away.",
                        "De lo marcado, \(docker) están dentro de Docker. El Mac puede no recuperarlos enseguida."))
            }
            if !model.message.isEmpty { hint(model.message) }
        }
        .padding(.horizontal, 4)
    }

    private func diskStatus(_ disk: DiskInfo, summary: CleanupSummary) -> some View {
        let free = diskBytes(disk.freeBytes), total = diskBytes(disk.total)
        let freed = max(0, summary.freed - model.selectedDockerBytes)
        let after = diskBytes(min(disk.total, disk.freeBytes + freed))
        return HStack(spacing: 12) {
            Canvas { context, size in
                let occupiedWidth = size.width * (1 - disk.freeFraction)
                let now = min(occupiedWidth, size.width * CGFloat(Double(freed) / Double(max(1, disk.total))))
                let used = occupiedWidth - now
                context.fill(Path(CGRect(x: 0, y: 0, width: used, height: size.height)), with: .color(.secondary.opacity(0.65)))
                context.fill(Path(CGRect(x: used, y: 0, width: now, height: size.height)), with: .color(.accentColor))
            }
            .frame(height: 8)
            .background(.primary.opacity(0.08))
            .clipShape(Capsule())
            .accessibilityHidden(true)
            hint(freed > 0 ? tx("\(free) free → \(after) of \(total)", "\(free) libres → \(after) de \(total)")
                 : tx("\(free) free of \(total)", "\(free) libres de \(total)"))
                .monospacedDigit()
        }
    }

    private func toolbar(_ sections: [CleanupNode]) -> some View {
        let groups = sections.flatMap(\.expandableNodes)
        let expanded = model.expansion.allExpanded(groups)
        return HStack(spacing: 12) {
            Picker(tx("Filter cleanup items", "Filtrar elementos para liberar"), selection: $model.filter) {
                ForEach(CleanupFilter.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            Spacer(minLength: 0)
            CleanupTextLink {
                model.expansion.toggleAll(groups)
            } label: { hovering in
                Text(expanded ? tx("Collapse all", "Contraer todos") : tx("Expand all", "Expandir todos"))
                    .underline(hovering).foregroundStyle(groups.isEmpty || model.working ? Color.secondary : Color.accentColor)
            }
            .disabled(groups.isEmpty)
            CleanupTextLink {
                model.toggleAllSelection()
            } label: { hovering in
                Text(model.allVisibleSelected ? tx("Uncheck all", "Desmarcar todo") : tx("Check all", "Marcar todo"))
                    .underline(hovering).foregroundStyle(model.canToggleAll && !model.working ? Color.accentColor : Color.secondary)
            }
            .disabled(!model.canToggleAll)
        }
        .font(.callout)
        .padding(.horizontal, 4)
        .disabled(model.working)
    }

    private var reviewSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(tx("Review yourself", "Revisa tú mismo")).font(.system(size: 14, weight: .semibold))
                hint(tx("Open these folders in Finder to review them.",
                        "Abre estas carpetas en Finder para revisarlas."))
            }
            .padding(.horizontal, 4)
            .modifier(CleanupFrameProbe(id: "review-heading", record: recordFrame))
            HStack(spacing: 8) {
                ForEach(model.review.manualCards) { card in reviewTile(card) }
            }
            if let card = model.review.cards.first(where: { $0.place == .largeFiles && !$0.largeFiles.isEmpty }) {
                largeFilesCard(card)
            }
            if let tip = model.review.photosTip { hint(tip) }
        }
        .padding(.top, 4)
    }

    private func largeFilesCard(_ card: CleanupReview.Card) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Label(card.place.title, systemImage: "doc")
                .font(.callout.weight(.semibold))
                .padding(10)
            ForEach(card.largeFiles) { file in
                Divider()
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(file.url.lastPathComponent)
                        hint(file.url.deletingLastPathComponent().path)
                    }
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Text(diskBytes(file.allocatedBytes)).monospacedDigit()
                    Button(tx("Reveal", "Mostrar")) {
                        NSWorkspace.shared.activateFileViewerSelecting([file.url])
                    }
                    .controlSize(.small)
                    .accessibilityLabel(tx("Reveal \(file.url.lastPathComponent) in Finder",
                                           "Mostrar \(file.url.lastPathComponent) en Finder"))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cleanupCard()
    }

    private func reviewTile(_ card: CleanupReview.Card) -> some View {
        let icon: String
        switch card.place {
        case .downloads: icon = "folder"
        case .documents, .largeFiles: icon = "doc"
        case .desktop: icon = "desktopcomputer"
        case .trash: icon = "trash"
        }
        return CleanupTextLink {
            card.open()
        } label: { hovering in
            HStack(spacing: 8) {
                Image(systemName: icon).foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(card.place.title).underline(hovering).font(.caption).foregroundStyle(.secondary)
                    if card.updating { sizeProgress() }
                    else if let size = card.sizeText { Text(size).font(.system(size: 14, weight: .semibold).monospacedDigit()) }
                    else { hint(card.denied ? tx("No permission", "Sin permiso") : tx("Open in Finder", "Abrir en Finder")) }
                }
                .lineLimit(1)
                .modifier(CleanupFrameProbe(id: card.place.rawValue + "-label", record: recordFrame))
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
            .padding(10)
            .contentShape(Rectangle())
            .cleanupCard()
            .modifier(CleanupFrameProbe(id: card.place.rawValue + "-tile", record: recordFrame))
        }
        .accessibilityHint(tx("Open in Finder", "Abrir en Finder"))
    }

    private var footer: some View {
        HStack(spacing: 14) {
            CleanupTextLink {
                model.showRecovery = true
            } label: { hovering in
                Label {
                    Text(CleanupWindowText.recoverWorktree).underline(hovering)
                } icon: {
                    Image(systemName: "arrow.uturn.backward")
                }
            }
            .disabled(model.working)
            Spacer(minLength: 0)
            VStack(alignment: .trailing, spacing: 3) {
                Text(model.summary.title)
                    .font(.callout.weight(.semibold).monospacedDigit())
                let count = model.selectionCount
                if count > 0 {
                    hint(count == 1 ? tx("1 item selected", "1 elemento marcado")
                         : tx("\(count) items selected", "\(count) elementos marcados"))
                }
            }
            Button {
                model.showRemoval = model.requestRemoval() != nil
            } label: {
                Text(CleanupWindowText.freeUp).frame(minWidth: 110)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!model.canRemove)
        }
        .padding(.horizontal, 18)
        .frame(minHeight: 58)
    }

    private var recovery: some View {
        let details = CleanupBackups.details(model.backups)
        return VStack(alignment: .leading, spacing: 10) {
            Text(tx("Recover a worktree", "Recuperar un worktree")).font(.title2.weight(.semibold))
            if model.refreshingRecovery {
                hint(CleanupWindowText.calculating)
            } else if model.trashedCopies.isEmpty && model.backups.isEmpty {
                hint(tx("There are no worktrees to recover.", "No hay worktrees para recuperar."))
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(model.trashedCopies, id: \.path) { record in
                            recoveryRow((record.path as NSString).lastPathComponent,
                                        action: tx("Put back", "Devolver")) { model.putBack(record) }
                        }
                        ForEach(model.backups) { backup in
                            HStack {
                                recoveryRow(backup.name, detail: details[backup.id], action: tx("Recover saved work", "Recuperar trabajo guardado")) { model.restore(backup) }
                                if backup.kind == .work, backup.bundle != nil {
                                    Button(tx("Discard copy…", "Descartar copia…")) { pendingDiscard = backup }
                                        .disabled(model.working)
                                }
                            }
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
        .frame(width: 550)
        .alert(item: $pendingDiscard) { backup in
            let name = backup.name + (details[backup.id].map { " (\($0))" } ?? "")
            return Alert(title: Text(tx("Discard the private backup of \(name)?", "¿Descartar la copia privada de \(name)?")),
                  message: Text(tx("This permanently removes the private backup, including its drafts. If Git loses its copy, you won’t be able to recover it.",
                                   "Se eliminará de forma permanente la copia privada, incluidos sus borradores. Si Git pierde su copia, no podrás recuperarla.")),
                  primaryButton: .destructive(Text(tx("Discard copy", "Descartar copia"))) { model.discardBackup(backup) },
                  secondaryButton: .cancel())
        }
    }

    private func recoveryRow(_ name: String, detail: String? = nil, action: String, run: @escaping () -> Void) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                if let detail { hint(detail) }
            }
            Spacer()
            Button(action, action: run).fixedSize().disabled(model.working)
        }
    }

    private func hint(_ text: String) -> some View { Text(text).font(.caption).foregroundStyle(.secondary) }

    private func sizeProgress() -> some View {
        ProgressView().controlSize(.mini)
            .accessibilityLabel(CleanupWindowText.calculating)
    }

}

private struct CleanupFrameProbe: ViewModifier {
    let id: String
    let record: ((String, CGRect) -> Void)?

    @ViewBuilder func body(content: Content) -> some View {
        if let record {
            content.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { record(id, $0) }
        } else {
            content
        }
    }
}

struct CleanupConfirmationView: View {
    let confirmation: CleanupConfirmation
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(confirmation.title).font(.headline.monospacedDigit())
            VStack(alignment: .leading, spacing: 4) {
                Text(confirmation.deletionNotice)
                if let notice = confirmation.recoveryNotice { Text(notice) }
                if let notice = confirmation.backupNotice { Text(notice) }
                if let notice = confirmation.lossNotice { Text(notice) }
                if let notice = confirmation.processQuitNotice { Text(notice) }
                if let notice = confirmation.sharedNotice { Text(notice) }
                if let notice = confirmation.imageTagsNotice {
                    Text(notice)
                    // As tall as the list, up to a height that cuts a line, so it is clear that there is more.
                    ScrollView { imageTags }
                        .scrollBounceBehavior(.basedOnSize)
                        .scrollIndicatorsFlash(onAppear: true)
                        .frame(maxHeight: 142)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 8) {
                Spacer()
                Button(CleanupWindowText.cancel, action: cancel).keyboardShortcut(.cancelAction)
                Button(role: .destructive, action: confirm) {
                    Text(CleanupWindowText.freeUp)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .font(.callout)
        .padding(20)
        .frame(width: 430)
    }

    private var imageTags: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(confirmation.imageTags.enumerated()), id: \.offset) { _, tags in
                Text(tags).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
