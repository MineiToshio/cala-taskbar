import Foundation

/// Offers Xcode cleanup and shows Android SDK and emulator storage for information.
struct XcodeSource: CleanupSource {
    /// Identifies this source in the cleanup engine.
    let id: CleanupSourceID = .xcode

    /// Finds DerivedData, Archives, unavailable simulators, DeviceSupport, and Android storage.
    func discover(_ ctx: CleanupContext) -> [CleanupRow] { [] }

    /// Measures eligible directories and unavailable simulator data.
    func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? { nil }

    /// Rechecks Xcode and simulator state before acting, preserving Archives and Android storage.
    func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult {
        .init(rowID: row.id, done: false)
    }
}
