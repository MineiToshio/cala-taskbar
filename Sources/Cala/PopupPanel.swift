import AppKit
import SwiftUI

enum PopupSurface {
    static func shape(radius: CGFloat = 18) -> RoundedRectangle {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
    }

    static func contains(_ point: CGPoint, in frame: CGRect) -> Bool {
        frame.contains(point) && shape().path(in: frame).contains(point)
    }
}

extension NSPanel {
    func installPopupContent(_ view: NSView) {
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        contentView = view
    }

    func installPopupContent(_ effect: NSVisualEffectView, radius: CGFloat) {
        // A content-view material mask also determines the shape of AppKit's window shadow.
        effect.maskImage = NSImage(size: effect.bounds.size, flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.setFillColor(NSColor.white.cgColor)
            context.addPath(PopupSurface.shape(radius: radius).path(in: rect).cgPath)
            context.fillPath()
            return true
        }
        installPopupContent(effect)
    }

    func refreshPopupShadow() {
        contentView?.layoutSubtreeIfNeeded()
        displayIfNeeded()
        invalidateShadow()
    }
}
