import AppKit
import SwiftUI
import WebKit

/// The sign-in surface of YouTube Music in Cala. It hosts the one persistent web view in a panel that looks like the
/// tray panels (rounded surface, shadow, own header) instead of a browser window. The panel is ordered out, never
/// closed: the web view keeps its session and its audio. While it is hidden the web view keeps a desktop-sized frame,
/// so the player pages lay out as they did when they lived in a window.
@MainActor
final class MusicLoginPanel: NSPanel {
    static let hiddenContentSize = NSSize(width: 720, height: 500)

    private let content: MusicLoginContent

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(webView: WKWebView) {
        content = MusicLoginContent(webView: webView)
        super.init(contentRect: NSRect(origin: .zero, size: Self.hiddenContentSize),
                   styleMask: [.borderless], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        content.onClose = { [weak self] in self?.orderOut(nil) }
        installPopupContent(content)
    }

    /// The tray panel that is open, which is the widget this panel hangs from.
    static func widgetFrame() -> CGRect? {
        NSApp.windows.first { $0 is FlyoutPanel && $0.isVisible }?.frame
    }

    func present(anchor: CGRect?) {
        let screen = anchor.flatMap { anchor in NSScreen.screens.first { $0.frame.intersects(anchor) } }
            ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }
        content.applyTheme()
        setFrame(MusicLoginPolicy.frame(anchor: anchor, visible: screen.visibleFrame), display: true)
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
        refreshPopupShadow()
    }

    override func orderOut(_ sender: Any?) {
        let wasVisible = isVisible
        super.orderOut(sender)
        if wasVisible { setContentSize(Self.hiddenContentSize) }
    }

    /// Esc closes the panel only when nothing inside handled it: the web page gets the key first, so Google's account
    /// chooser, autocomplete and dialogs keep their own Esc. What the page leaves unhandled reaches the window here.
    override func cancelOperation(_ sender: Any?) {
        orderOut(nil)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { orderOut(nil) } else { super.keyDown(with: event) }
    }

    /// The web view goes away with the player, not with the panel.
    func detachWebView() {
        content.webView.removeFromSuperview()
        contentView = nil
    }
}

@MainActor
private final class MusicLoginContent: NSView {
    static let headerHeight: CGFloat = 64
    static let radius: CGFloat = 18

    let webView: WKWebView
    var onClose: (() -> Void)?
    private var header: NSHostingView<MusicLoginHeader>!
    private let border = MusicLoginBorder()

    init(webView: WKWebView) {
        self.webView = webView
        super.init(frame: NSRect(origin: .zero, size: MusicLoginPanel.hiddenContentSize))
        wantsLayer = true
        layer?.cornerRadius = Self.radius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        header = NSHostingView(rootView: MusicLoginHeader(close: { [weak self] in self?.onClose?() }))
        addSubview(webView)
        addSubview(header)
        addSubview(border)
        applyTheme()
    }

    required init?(coder: NSCoder) { nil }

    /// Same palette as every tray panel: the theme tints an opaque neutral surface.
    func applyTheme() {
        let theme = BarTheme.named(ConfigStore.shared.config.theme)
        let dark = theme.dark ?? (effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
        layer?.backgroundColor = NSColor(FlyoutStyle.surface(dark: dark)).cgColor
        border.layer?.borderColor = (dark ? NSColor.white.withAlphaComponent(0.10)
                                          : NSColor.black.withAlphaComponent(0.08)).cgColor
        header.rootView = MusicLoginHeader(close: { [weak self] in self?.onClose?() })
    }

    override func layout() {
        super.layout()
        let headerHeight = min(Self.headerHeight, bounds.height)
        header.frame = NSRect(x: 0, y: bounds.height - headerHeight, width: bounds.width, height: headerHeight)
        webView.frame = NSRect(x: 0, y: 0, width: bounds.width, height: bounds.height - headerHeight)
        border.frame = bounds
    }
}

/// The hairline around the panel, above the web page and transparent to the pointer.
private final class MusicLoginBorder: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 18
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

struct MusicLoginHeader: View {
    let close: () -> Void
    @Environment(\.colorScheme) private var systemScheme
    @State private var overClose = false

    var body: some View {
        let theme = BarTheme.named(ConfigStore.shared.config.theme)
        let dark = theme.dark ?? (systemScheme == .dark)
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(tx("Sign in to YouTube Music", "Inicia sesión en YouTube Music"))
                    .font(.system(size: 14, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(tx("Only once; your session stays on this Mac", "Solo una vez; tu sesión queda en este Mac"))
                    .font(.system(size: 11.5)).flyoutSecondary()
            }
            Spacer(minLength: 8)
            Button(action: close) {
                Image(systemName: "xmark").font(.system(size: 12, weight: .semibold))
                    .frame(width: 28, height: 28)
                    .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(overClose ? 0.16 : 0.06)))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { overClose = $0 }
            .help(tx("Close", "Cerrar"))
            .accessibilityLabel(tx("Close", "Cerrar"))
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            FlyoutStyle.surface(dark: dark)
            if !theme.colors.isEmpty {
                LinearGradient(colors: theme.colors, startPoint: .topLeading, endPoint: .bottomTrailing).opacity(0.08)
            }
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(dark ? Color.white.opacity(0.10) : Color.black.opacity(0.08)).frame(height: 0.5)
        }
        .foregroundStyle(.primary)
        .tint(theme.accent)
        .environment(\.themeAccent, theme.accent)
        .environment(\.colorScheme, theme.dark.map { $0 ? .dark : .light } ?? systemScheme)
    }
}
