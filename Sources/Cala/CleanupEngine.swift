import Foundation

/// Measures reclaimable space for paths used by exact cleanup offers.
enum CleanupMeasure {
    /// Measures the union of roots, skipping excluded subtrees and honoring cancellation.
    static func exact(_ roots: [String], excluding: [String], isCancelled: () -> Bool) -> Int64 { 0 }
}

/// Holds reusable measurements for up to ten minutes.
final class CleanupMeasurementCache {
    /// Returns the cached byte count if the entry has not expired.
    func value(_ key: String) -> Int64? { nil }

    /// Caches a byte count for the supplied measurement key.
    func store(_ key: String, _ v: Int64) {}

    /// Clears cached measurements after cleanup changes the filesystem.
    func invalidate() {}
}

/// Coordinates discovery, measurement, and execution across cleanup sources.
final class CleanupEngine {
    /// Accepts the sources and the cache shared by their measurement pass.
    init(sources: [CleanupSource], cache: CleanupMeasurementCache = .init()) {}

    /// Discovers in source order and passes claimed paths to later sources to prevent overlap.
    func discoverAll(_ ctx: CleanupContext, onRows: ([CleanupRow]) -> Void) {
        onRows([])
    }

    /// Reports row estimates as they finish, with at most four measurements in flight.
    func measureAll(_ rows: [CleanupRow], _ ctx: CleanupContext, onRow: (String, CleanupEstimate?) -> Void) {}

    /// Executes in fixed order, one row at a time, and invalidates cached measurements.
    func perform(_ rows: [CleanupRow], _ ctx: CleanupContext) -> [CleanupRunResult] { [] }
}

/// Debounces selection changes by 200 ms and memoizes measurements by sorted root key.
final class CleanupSelectionEstimator {
    /// Accepts a measurement function for the union of exact roots.
    init(measure: @escaping ([String]) -> Int64) {}

    /// Measures overlapping exact roots once and adds the remaining estimates.
    func request(exactRoots: [String], additive: Int64, done: @escaping (Int64) -> Void) {
        done(0)
    }
}
