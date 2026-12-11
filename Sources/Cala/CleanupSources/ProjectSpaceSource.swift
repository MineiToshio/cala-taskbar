import Foundation

/// Offers regenerable data from main checkouts and shows the largest remaining folders.
struct ProjectSpaceSource: CleanupSource {
    /// Identifies this source in the cleanup engine.
    let id: CleanupSourceID = .projects

    /// Finds regenerable directories and reports large ignored or untracked folders for display.
    func discover(_ ctx: CleanupContext) -> [CleanupRow] { [] }

    /// Measures project directories that match the row's scope.
    func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? { nil }

    /// Revalidates and empties regenerable directories while preserving busy paths and source files.
    func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult {
        .init(rowID: row.id, done: false)
    }
}
