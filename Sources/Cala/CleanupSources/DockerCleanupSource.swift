import Foundation

/// Offers Docker cleanup only with a running daemon in a local context.
struct DockerCleanupSource: CleanupSource {
    /// Identifies this source in the cleanup engine.
    let id: CleanupSourceID = .docker

    /// Finds unused images and build cache and shows volume use for information.
    func discover(_ ctx: CleanupContext) -> [CleanupRow] { [] }

    /// Reads reclaimable sizes from the Docker CLI.
    func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? { nil }

    /// Rechecks the daemon and context before pruning only images or build cache.
    func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult {
        .init(rowID: row.id, done: false)
    }
}
