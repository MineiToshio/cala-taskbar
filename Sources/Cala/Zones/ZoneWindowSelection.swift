import Foundation
import CoreGraphics

enum ZoneWindowSelection {
    struct Window {
        let id: CGWindowID?
        let pid: pid_t?
        let ownerName: String?
        let layer: Int?
        let alpha: Double
        let bounds: CGRect

        var normalWindow: ZoneDragCandidate.Window? {
            guard layer == 0, alpha != 0, let id, let pid else { return nil }
            return ZoneDragCandidate.Window(key: .init(pid: pid, windowID: id), frame: bounds)
        }
    }

    enum Hit {
        case window(ZoneDragCandidate.Window)
        case blocked(Window)
        case empty
    }

    /// Windows are ordered front to back, as reported by Core Graphics.
    static func windowUnder(_ point: CGPoint, in windows: [Window], dockPID: pid_t?, displays: [CGRect]) -> Hit {
        for window in windows where window.alpha != 0 && window.bounds.contains(point) {
            if ZoneDragCandidate.isDockDisplaySurface(owner: window.pid, dockPID: dockPID,
                                                      frame: window.bounds, displays: displays) { continue }
            // Floating overlays can cover the app's draggable window. Menus and the Dock bar still block.
            let isDock = (dockPID != nil && window.pid == dockPID) || window.ownerName == "Dock"
            if !isDock, let layer = window.layer, (1..<24).contains(layer) { continue }
            if let normal = window.normalWindow { return .window(normal) }
            return .blocked(window)
        }
        return .empty
    }
}
