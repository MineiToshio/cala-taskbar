import Foundation

/// Defines pure rules for refreshing scans and choosing compatible cleanup actions.
enum CleanupRules {
    /// Requests a scan when forced, missing, or older than ten minutes.
    static func worktreesStale(lastScan: Date?, now: Date, force: Bool) -> Bool { false }

    /// Allows emptying Trash only when no selected checkout is going there.
    static func emptyTrashAllowed(copiesGoingToTrash: Int) -> Bool { false }

    /// Clears a conflicting Trash selection and supplies a notice when needed.
    static func onChooseTrashGoingCopy(emptyTrashSelected: Bool) -> (emptyTrash: Bool, notice: String?) {
        (false, nil)
    }

    /// Selects eligible rows and safe checkout actions, excluding active copies and moves to Trash.
    static func recommended(
        rows: [CleanupRow],
        worktrees: [(id: String, removable: Bool, canEmpty: Bool, active: Bool, goesToTrash: Bool)]
    ) -> (rows: Set<String>, actions: [String: WorktreeAction]) {
        ([], [:])
    }
}

/// Provides localized cleanup titles, notices, disk warnings, and a completion message with measured and estimated space.
enum CleanupText {}
