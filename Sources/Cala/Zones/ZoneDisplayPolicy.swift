import Foundation
import CoreGraphics

enum ZoneDisplayPolicy {
    static func zonesOn(key: String, state: ZonesState) -> Bool {
        state.layout(forDisplay: key) != nil
    }

    static func rightClickToggle(currentlyOn: Bool, cursorDisplayZonesOn: Bool) -> Bool {
        !currentlyOn && cursorDisplayZonesOn
    }

    static func stripAllowed(displayZonesOn: Bool, stripSetting: Bool, hasLayouts: Bool) -> Bool {
        displayZonesOn && stripSetting && hasLayouts
    }

    static func stripLayoutToSwitch(to id: UUID, forDisplay key: String, state: ZonesState) -> ZoneLayout? {
        guard zonesOn(key: key, state: state) else { return nil }
        return state.layouts.first { $0.id == id }
    }

    static func displayIndex(atCG point: CGPoint, primaryHeight: CGFloat, appKitFrames: [CGRect]) -> Int? {
        let cgFrames = appKitFrames.map { ZoneGeometry.axRect(fromAppKit: $0, primaryHeight: primaryHeight) }
        return displayIndex(atCG: point, cgFrames: cgFrames)
    }

    static func displayIndex(atCG point: CGPoint, cgFrames: [CGRect]) -> Int? {
        // CGRect containment includes the minimum and excludes the maximum on each axis.
        ZoneGeometry.screenIndex(containing: point, frames: cgFrames)
    }
}
