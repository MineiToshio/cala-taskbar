import Foundation

extension CleanupHistory {
    /// The history in the app's log folder (a throwaway folder under XCTest). Reassign to redirect it.
    static var shared = CleanupHistory(directory: AppPaths.logDirectory)
}

extension CleanupRow {
    /// What the cleanup history records about this row. A conversation row lists each of its conversations.
    var historyInfo: CleanupHistory.ItemInfo {
        let conversations = (conversationItems ?? []).map { item -> CleanupHistory.Conversation in
            var isCodex = false
            if case .commands = item.operation { isCodex = true }
            return .init(id: item.id, source: isCodex ? "codex" : "claude", paths: item.paths,
                         lastActivity: item.lastUsed, bytes: item.estimate?.bytes)
        }
        return .init(id: id, title: title, source: source.rawValue, kind: "offer",
                     paths: conversationItems == nil ? paths : [], estimatedBytes: estimate?.bytes,
                     conversations: conversations)
    }
}
