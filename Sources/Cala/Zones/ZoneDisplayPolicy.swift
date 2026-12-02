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

    static func displayIndex(atCG point: CGPoint, primaryHeight: CGFloat, appKitFrames: [CGRect]) -> Int? {
        let appKitPoint = ZoneGeometry.appKitPoint(fromCG: point, primaryHeight: primaryHeight)
        return ZoneGeometry.screenIndex(containing: appKitPoint, frames: appKitFrames)
    }
}
