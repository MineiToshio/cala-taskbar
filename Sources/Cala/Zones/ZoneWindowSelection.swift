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
            guard layer == 0, let id, let pid else { return nil }
            return ZoneDragCandidate.Window(key: .init(pid: pid, windowID: id), frame: bounds)
        }
    }

    enum Hit {
        case window(ZoneDragCandidate.Window)
        case blocked(Window)
        case empty
    }

    /// The event's receiving window takes precedence over visual stacking.
    static func eventTarget(_ id: CGWindowID, in windows: [Window]) -> Hit {
        guard id != 0, let window = windows.first(where: { $0.id == id }) else { return .empty }
        if let normal = window.normalWindow { return .window(normal) }
        return .blocked(window)
    }

    /// Fallback for events without a window ID. Windows are ordered front to back.
    static func windowUnder(_ point: CGPoint, in windows: [Window], dockPID: pid_t?, displays: [CGRect]) -> Hit {
        let visible = windows.filter { window in
            window.alpha != 0 && window.bounds.contains(point)
                && !ZoneDragCandidate.isDockDisplaySurface(owner: window.pid, dockPID: dockPID,
                                                            frame: window.bounds, displays: displays)
        }
        let firstNormalPID = visible.first { $0.layer == 0 }?.pid
        for window in visible {
            if let normal = window.normalWindow { return .window(normal) }
            // Treat low layers as overlays only when they cover their own app's normal window.
            let isDock = (dockPID != nil && window.pid == dockPID) || window.ownerName == "Dock"
            if !isDock, let layer = window.layer, (1..<24).contains(layer),
               let pid = window.pid, pid == firstNormalPID { continue }
            return .blocked(window)
        }
        return .empty
    }
}
