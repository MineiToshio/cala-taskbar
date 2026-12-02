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

        func isDock(_ dockPID: pid_t?) -> Bool {
            (dockPID != nil && pid == dockPID) || ownerName == "Dock"
        }
    }

    enum Hit {
        case window(ZoneDragCandidate.Window, eventField: Int?)
        case blocked(Window)
        case empty
    }

    /// Prefer the event's normal window, then walk the window list from front to back.
    static func windowUnder(_ point: CGPoint, in windows: [Window], receiverID: CGWindowID = 0,
                            pointedID: CGWindowID = 0, dockPID: pid_t?, displays: [CGRect]) -> Hit {
        func preferred(_ id: CGWindowID) -> ZoneDragCandidate.Window? {
            guard id != 0, let window = windows.first(where: { $0.id == id }),
                  window.alpha != 0, window.bounds.contains(point), !window.isDock(dockPID) else { return nil }
            return window.normalWindow
        }
        if let normal = preferred(receiverID) { return .window(normal, eventField: 92) }
        if let normal = preferred(pointedID) { return .window(normal, eventField: 91) }

        for window in windows where window.alpha != 0 && window.bounds.contains(point) {
            if ZoneDragCandidate.isDockDisplaySurface(owner: window.pid, dockPID: dockPID,
                                                      frame: window.bounds, displays: displays) { continue }
            if window.isDock(dockPID) || (window.layer ?? 0) >= 24 { return .blocked(window) }
            if let normal = window.normalWindow { return .window(normal, eventField: nil) }
        }
        return .empty
    }
}
