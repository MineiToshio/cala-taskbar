import AppKit
import ApplicationServices

enum DockBadges {
    /// Reads Dock tiles, including tiles without a badge, to detect ambiguous names.
    static func read() -> [DockBadgeState.Tile] {
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return [] }
        let ax = AXUIElementCreateApplication(dock.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 0.5)
        var out: [DockBadgeState.Tile] = []
        guard let lists = axAttr(ax, kAXChildrenAttribute) as? [AXUIElement] else { return out }
        for list in lists {
            guard let items = axAttr(list, kAXChildrenAttribute) as? [AXUIElement] else { continue }
            for it in items {
                let subrole = axAttr(it, kAXSubroleAttribute) as? String
                let name = axAttr(it, kAXTitleAttribute) as? String
                let url = axAttr(it, kAXURLAttribute) as? URL
                let label = axAttr(it, "AXStatusLabel") as? String
                let path = url.map { $0.isFileURL ? $0.standardizedFileURL.path : $0.absoluteString }
                out.append(.init(subrole: subrole, name: name, path: path, label: label))
            }
        }
        return out
    }
}
