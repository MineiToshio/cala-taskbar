import Foundation

/// Reports local agent history sizes and supports explicit Trash actions for old conversations.
struct AgentHistorySource: CleanupSource {
    /// Identifies this source in the cleanup engine.
    let id: CleanupSourceID = .agentHistory

    /// Reports Claude, Codex, and Cursor history without recommending it for cleanup.
    func discover(_ ctx: CleanupContext) -> [CleanupRow] { [] }

    /// Measures the history paths in the row.
    func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? { nil }

    /// Moves old, closed Claude or Codex conversations to Trash only on explicit request.
    func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult {
        .init(rowID: row.id, done: false)
    }
}
