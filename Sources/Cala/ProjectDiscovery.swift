import Foundation

/// Records where a project candidate was found.
enum ProjectOrigin: String {
    case claudeConfig, claudeHistory, codexConfig, codexHistory, editor, servers, diskFolders, userFolders
}

/// Identifies a main checkout and tracks its combined origins and latest known activity.
struct DiscoveredProject: Hashable {
    let repoRoot: String
    var origins: Set<ProjectOrigin>
    var lastOpened: Date?
}

/// Finds and deduplicates local main checkouts from agent, editor, and configured paths.
enum ProjectDiscovery {
    /// Supplies the home, agent directories, and configured candidate paths.
    struct Inputs {
        var home: String
        var claudeDir: String
        var codexHome: String
        var diskFolders: [String]
        var userFolders: [String]
        var serverPaths: [String]
    }

    /// Resolves candidates to real local main checkouts and returns up to 150 of the most recent projects.
    static func discover(_ i: Inputs, isCancelled: () -> Bool) -> [DiscoveredProject] { [] }
}
