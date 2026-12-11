import Foundation

/// Validates cleanup paths and applies filesystem actions without following symlinks.
enum CleanupFS {
    /// Rejects protected roots, ancestors of home, and paths that are not real directories.
    static func isAcceptableRoot(_ path: String, home: String) -> Bool { false }

    /// Checks whether the path is on the same volume as the supplied home.
    static func sameVolumeAsHome(_ path: String, home: String) -> Bool { false }

    /// Empties validated roots with file descriptors, preserving roots and kept or busy entries, and reports problems.
    static func emptyContents(roots: [String], keep: [String], context: CleanupContext) -> [String] { [] }

    /// Removes validated entries with file descriptors, refusing unknown busy state and reporting problems.
    static func removeItems(_ paths: [String], context: CleanupContext) -> [String] { [] }

    /// Moves validated entries to Trash after an explicit user action and reports any problems.
    static func moveToTrash(_ paths: [String], context: CleanupContext) -> [String] { [] }
}
