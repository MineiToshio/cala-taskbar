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

    struct Overlay: Equatable {
        let ownerName: String?
        let layer: Int
    }

    enum Hit {
        case window(ZoneDragCandidate.Window, eventField: Int?, skippedOverlay: Overlay?)
        case blocked(Window, eventField: Int?)
        case empty
    }

    /// Respect the window receiving the click, then use the pointer hint or window list.
    static func windowUnder(_ point: CGPoint, in windows: [Window], receiverID: CGWindowID = 0,
                            pointedID: CGWindowID = 0, dockPID: pid_t?, displays: [CGRect]) -> Hit {
        func dockSurface(_ window: Window) -> Bool {
            ZoneDragCandidate.isDockDisplaySurface(owner: window.pid, dockPID: dockPID,
                                                   frame: window.bounds, displays: displays)
        }
        func eligible(_ window: Window) -> ZoneDragCandidate.Window? {
            guard window.alpha != 0, window.bounds.contains(point), !window.isDock(dockPID) else { return nil }
            return window.normalWindow
        }
        if receiverID != 0, let receiver = windows.first(where: { $0.id == receiverID }), !dockSurface(receiver) {
            if receiver.isDock(dockPID) || (receiver.layer ?? 0) >= 24 {
                return .blocked(receiver, eventField: 92)
            }
            if let normal = eligible(receiver) { return .window(normal, eventField: 92, skippedOverlay: nil) }
        }
        if pointedID != 0, let pointed = windows.first(where: { $0.id == pointedID }),
           let normal = eligible(pointed) {
            return .window(normal, eventField: 91, skippedOverlay: nil)
        }

        var skippedOverlay: Overlay?
        for window in windows where window.alpha != 0 && window.bounds.contains(point) {
            if dockSurface(window) { continue }
            if window.isDock(dockPID) { return .blocked(window, eventField: nil) }
            if let layer = window.layer, layer >= 24 {
                // Capture indicators and screenshot overlays may be click-through. Confirm by movement.
                if skippedOverlay == nil { skippedOverlay = Overlay(ownerName: window.ownerName, layer: layer) }
                continue
            }
            if let normal = window.normalWindow { return .window(normal, eventField: nil, skippedOverlay: skippedOverlay) }
        }
        return .empty
    }
}
