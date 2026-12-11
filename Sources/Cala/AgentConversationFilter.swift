/// Filter contract shared with the conversation source.
enum AgentConversationFilter: CaseIterable, Hashable {
    case olderThan30Days, olderThan7Days, archivedOnly, allExceptOpen
}
