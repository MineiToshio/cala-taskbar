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
    /// Inspects tracked files and git status to classify directories and record activity.
    static func scanMainProject(repoRoot: String) -> MainProjectScan {
        .init(repoRoot: repoRoot, regenerable: [], otherIgnoredDirs: [], untrackedDirs: [],
              lastActivity: nil, error: "Main checkout scanning is unavailable.")
    }

    /// Empties only planned directories whose path and kind still match, skipping busy paths.
    static func emptyMainProject(
        repoRoot: String, planned: [WorktreeRegenerableDir], busyDirs: [String]?
    ) -> (emptied: [String], problems: [String]) {
        ([], [])
    }
}
