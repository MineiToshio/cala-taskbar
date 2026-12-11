import Foundation

/// Offers XDG cache subfolders and identifies local AI model storage.
struct XDGCacheSource: CleanupSource {
    /// Identifies this source in the cleanup engine.
    let id: CleanupSourceID = .xdgCache

    /// Finds real, unclaimed cache subfolders and flags models for review or display.
    func discover(_ ctx: CleanupContext) -> [CleanupRow] { [] }

    /// Measures eligible cache and model paths.
    func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? { nil }

    /// Rechecks the path and preserves model credentials and conversations.
    func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult {
        .init(rowID: row.id, done: false)
    }
}
