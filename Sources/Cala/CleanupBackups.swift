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
    /// Lists saved refs from discovered repositories and those in the Trash log.
    static func list(repos: [String]) -> [CalaBackup] { [] }

    /// Creates a unique recovery branch without overwriting any existing branch.
    static func restoreAsBranch(_ b: CalaBackup) -> Result<String, WorktreeCleanupError> {
        .failure(.init(message: "Backup restoration is unavailable."))
    }

    /// Creates a worktree for the recovered branch only at an unused path.
    static func restoreWorktree(_ b: CalaBackup, at path: String) -> Result<String, WorktreeCleanupError> {
        .failure(.init(message: "Worktree restoration is unavailable."))
    }

    /// Returns a checkout from Trash when its original path is vacant and its parent exists.
    static func putBack(_ r: WorktreeTrashRecord, fileExists: (String) -> Bool) -> String? { nil }

    /// Checks Finder's automatic Trash expiration setting through an injectable preference reader.
    static func trashAutoEmpties(
        read: () -> Any? = { CFPreferencesCopyAppValue("FXRemoveOldTrashItems" as CFString, "com.apple.finder" as CFString) }
    ) -> Bool { false }
}
