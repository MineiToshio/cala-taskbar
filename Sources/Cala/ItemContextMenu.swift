import AppKit
import SwiftUI

enum ContextMenuPlacement {
    static func top(for rect: NSRect, menuHeight: CGFloat, visibleFrame: NSRect) -> CGFloat {
        let gap: CGFloat = 4
        let above = visibleFrame.maxY - rect.maxY
        let below = rect.minY - visibleFrame.minY
        if above >= menuHeight + gap { return rect.maxY + gap + menuHeight }
        if below >= menuHeight + gap { return rect.minY - gap }
        if above >= menuHeight { return rect.maxY + menuHeight }
        if below >= menuHeight { return rect.minY }

        // Give AppKit the roomier side when it needs to fit an oversized menu on screen.
        return above >= below ? rect.maxY + menuHeight : rect.minY
    }
}

extension NSView {
    /// Convert a frame reported by SwiftUI in the hosting view's top-down coordinates.
    func rectFromTop(_ rect: NSRect) -> NSRect {
        NSRect(x: bounds.minX + rect.minX,
               y: isFlipped ? bounds.minY + rect.minY : bounds.maxY - rect.maxY,
               width: rect.width, height: rect.height)
    }
}

extension NSMenu {
    func popUpAbove(_ hoverRect: NSRect, in view: NSView, event: NSEvent?, origin: MenuOrigin) {
        guard let window = view.window, let screen = window.screen else { return }
        if let event, event.window !== window { return }
        let rect = window.convertToScreen(view.convert(hoverRect, to: nil))
        let x = event.map { window.convertPoint(toScreen: $0.locationInWindow).x } ?? rect.midX
        let top = ContextMenuPlacement.top(for: rect, menuHeight: size.height, visibleFrame: screen.visibleFrame)

        // With no positioning item, AppKit anchors the top of the menu at this point.
        // Convert back through the window so flipped and unflipped views use the same screen-space geometry.
        let point = view.convert(window.convertPoint(fromScreen: NSPoint(x: x, y: top)), from: nil)
        MenuTracking.withMenu(self, origin: origin, event: event, sourceWasKey: window.isKeyWindow) { probe in
            let previousDelegate = delegate
            delegate = probe
            defer { delegate = previousDelegate }
            popUp(positioning: nil, at: point, in: view)
            probe.sourceKeyAtReturn = window.isKeyWindow
        }
    }
}

extension View {
    /// A background the size of the highlighted row. FlyoutPanel routes secondary presses to it.
    func widgetContextMenu(enabled: Bool = true, _ makeMenu: @escaping () -> NSMenu) -> some View {
        modifier(WidgetContextMenu(enabled: enabled, makeMenu: makeMenu))
    }
}

private struct WidgetContextMenu: ViewModifier {
    let enabled: Bool
    let makeMenu: () -> NSMenu
    @State private var anchor = WidgetContextMenuAnchor.Reference()

    func body(content: Content) -> some View {
        content
            .background(WidgetContextMenuAnchor(reference: anchor, makeMenu: enabled ? makeMenu : nil)
                .allowsHitTesting(false))
            .accessibilityActions {
                if enabled {
                    Button { anchor.view?.showMenu() } label: {
                        Text(verbatim: tx("Show Context Menu", "Mostrar menú contextual"))
                    }
                }
            }
    }
}

private struct WidgetContextMenuAnchor: NSViewRepresentable {
    final class Reference {
        weak var view: WidgetContextMenuView?
    }

    let reference: Reference
    let makeMenu: (() -> NSMenu)?

    func makeNSView(context: Context) -> WidgetContextMenuView { WidgetContextMenuView() }

    func updateNSView(_ view: WidgetContextMenuView, context: Context) {
        reference.view = view
        view.makeMenu = makeMenu
    }
}

final class WidgetContextMenuView: NSView {
    var makeMenu: (() -> NSMenu)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        (window as? FlyoutPanel)?.widgetMenuAnchors.add(self)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    @discardableResult
    func showMenu(for event: NSEvent? = nil) -> Bool {
        guard window?.isVisible == true, !isHiddenOrHasHiddenAncestor, !MenuTracking.isTracking,
              !visibleRect.isEmpty, let makeMenu else { return false }
        if let event {
            guard window === event.window, visibleRect.contains(convert(event.locationInWindow, from: nil)) else { return false }
        }
        makeMenu().popUpAbove(bounds, in: self, event: event, origin: .swiftui)
        return true
    }
}
