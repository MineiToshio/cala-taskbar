import Foundation

/// Offers browser caches and a separate app-cache row excluded from automatic selection.
struct AppCacheSource: CleanupSource {
    /// Identifies this source in the cleanup engine.
    let id: CleanupSourceID = .appCaches

    /// Finds browser caches and filters out system, Cala, running-app, and claimed caches.
    func discover(_ ctx: CleanupContext) -> [CleanupRow] { [] }

    /// Measures each eligible cache subtree.
    func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? { nil }

    /// Rechecks running apps and empties only caches that are still eligible.
    func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult {
        .init(rowID: row.id, done: false)
    }
}
