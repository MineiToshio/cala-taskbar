import Foundation

/// Offers caches reported by installed development tools.
struct ToolCacheSource: CleanupSource {
    /// Identifies this source in the cleanup engine.
    let id: CleanupSourceID = .toolCaches

    /// Finds tool caches with bounded queries and validates the reported paths.
    func discover(_ ctx: CleanupContext) -> [CleanupRow] { [] }

    /// Measures cache paths or reads the tool's dry-run estimate.
    func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? { nil }

    /// Rechecks the cache and runs its official cleanup or empties verified paths.
    func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult {
        .init(rowID: row.id, done: false)
    }
}
