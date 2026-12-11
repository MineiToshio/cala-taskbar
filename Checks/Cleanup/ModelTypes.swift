import Foundation

// Model types used by CleanupRules when the app's UI and system panels are not compiled.
enum WorktreeAction: Equatable { case none, empty, delete }
enum SystemLevel: Int, Comparable {
    case normal, attention, critical
    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}
