import AppKit
import ApplicationServices
import UniformTypeIdentifiers

// Richer right-click menus for the bar's app icons: recent projects, folders and files, plus "New…" actions.
// Everything is read off the main thread ahead of time and cached; building the menu only reads the cache.

/// One recent project, folder or file.
struct AppRecent {
    let title: String
    let tooltip: String?
    let icon: NSImage?
    let action: AppMenuAction
}

/// A "New…" action; `children` makes it a submenu (Terminal's profiles).
struct AppMenuCommand {
    let title: String
    let action: AppMenuAction?
    var children: [AppMenuCommand] = []
}

enum AppMenuAction {
    /// Opens these files or folders together with the app (a Zed workspace can hold several folders).
    case open([URL], app: URL)
    case openURL(URL)
    /// Launches the app with arguments; a running Chromium browser hands them to its open instance.
    case launch(app: URL, arguments: [String])
    /// Presses a menu item of the running app, found again by its titles when pressed.
    case press(pid: pid_t, path: [String])
}

struct AppMenuData {
    var recents: [AppRecent] = []
    var commands: [AppMenuCommand] = []
}

protocol AppMenuProvider {
    var bundleIDs: [String] { get }
    /// Files whose modification date decides when the cached items are read again.
    func sources(for bundleID: String) -> [String]
    /// Called on a background queue.
    func load(bundleID: String, app: URL, reader: ForeignDataAccess.Reader) -> AppMenuData
}

final class AppMenus {
    static let shared = AppMenus()
    static let inlineLimit = 5
    static let totalLimit = 15

    let providers: [AppMenuProvider] = [ZedMenuProvider(), FinderMenuProvider(), ChromiumMenuProvider(),
                                        VSCodeMenuProvider(), ObsidianMenuProvider()]
    private let queue = DispatchQueue(label: "cala.app-menus", qos: .utility)
    private let foreignData = ForeignDataAccess(log: log)
    private let lock = NSLock()
    private var files: [String: (stamp: [Date?], data: AppMenuData)] = [:]
    private var live: [pid_t: AppMenuData] = [:]
    private var observers: [NSObjectProtocol] = []
    private var timer: Timer?
    private var ids: () -> [String] = { [] }
    private var runID: UUID?

    private func provider(_ bundleID: String) -> AppMenuProvider? {
        providers.first { $0.bundleIDs.contains(bundleID) }
    }

    // MARK: Lifecycle

    func start(ids: @escaping () -> [String]) {
        let pids = Set(NSWorkspace.shared.runningApplications.filter { !$0.isTerminated }.map(\.processIdentifier))
        let started = lock.withLock {
            guard runID == nil else { return false }
            runID = UUID()
            live = live.filter { pids.contains($0.key) }
            return true
        }
        guard started else { return }
        self.ids = ids
        let nc = NSWorkspace.shared.notificationCenter
        observers.append(nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let self, let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self.prefetch(app, delay: 0.8)
            self.refreshFiles()
        })
        observers.append(nc.addObserver(forName: NSWorkspace.didDeactivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let self, let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self.prefetch(app, delay: 0.3)
        })
        observers.append(nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let self, let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self.prefetch(app, delay: 2.5)
        })
        observers.append(nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let self, let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self.lock.withLock { _ = self.live.removeValue(forKey: app.processIdentifier) }
        })
        timer = Timer.scheduledTimer(withTimeInterval: 90, repeats: true) { [weak self] _ in self?.refreshFiles() }
        refreshFiles()
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            prefetch(app, delay: 1.5)
        }
    }

    func stop() {
        lock.withLock { runID = nil }
        observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        observers.removeAll()
        timer?.invalidate()
        timer = nil
    }

    // MARK: Refresh

    /// Re-reads each provider's files whose modification date changed, on the background queue.
    private func refreshFiles(opened bundleID: String? = nil) {
        guard lock.withLock({ runID != nil }) else { return }
        let wanted = (bundleID.map { [$0] } ?? ids()).filter { provider($0) != nil }
        guard !wanted.isEmpty else { return }
        queue.async { [weak self] in
            guard let self else { return }
            for id in Set(wanted) {
                guard let provider = self.provider(id),
                      let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { continue }
                let paths = provider.sources(for: id)
                let reader = self.foreignData.reader(provider: id, paths: paths, explicitlyOpened: id == bundleID)
                let stamp = paths.map(reader.modificationDate)
                if reader.retryPaths.isEmpty, let cached = self.lock.withLock({ self.files[id] }), cached.stamp == stamp { continue }
                let data = provider.load(bundleID: id, app: app, reader: reader)
                self.lock.withLock { self.files[id] = (stamp, data) }
            }
        }
    }

    /// Reads the running app's File menu ("New…" items and "Open Recent") through Accessibility.
    func prefetch(_ app: NSRunningApplication, delay: TimeInterval) {
        guard let run = lock.withLock({ runID }), app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              app.activationPolicy == .regular, AXIsProcessTrusted() else { return }
        let pid = app.processIdentifier
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.lock.withLock({ self.runID == run }), !app.isTerminated else { return }
            let data = FileMenuReader.read(pid: pid)
            self.lock.withLock {
                if self.runID == run, !app.isTerminated { self.live[pid] = data }
            }
        }
    }

    /// Cached items for an icon; never touches the disk or another process.
    func data(for item: AppItem) -> AppMenuData {
        lock.withLock {
            let file = files[item.key]?.data ?? AppMenuData()
            let running = item.pid.flatMap { live[$0] } ?? AppMenuData()
            var out = AppMenuData()
            // A provider's own recents are more complete than the app's "Open Recent" menu.
            out.recents = file.recents.isEmpty ? running.recents : file.recents
            out.commands = running.commands + file.commands
            return out
        }
    }

    // MARK: Menu

    /// Adds the "Recent" section and the "New…" actions at the top of an icon's menu.
    func populate(_ menu: NSMenu, item: AppItem, run: ModuleCancellation, feedback: @escaping () -> Void) {
        let data = data(for: item)
        if !data.recents.isEmpty {
            menu.addItem(NSMenuItem.sectionHeader(title: tx("Recent", "Recientes")))
            let recents = Array(data.recents.prefix(Self.totalLimit))
            for recent in recents.prefix(Self.inlineLimit) {
                menu.addItem(menuItem(recent, run: run, feedback: feedback))
            }
            if recents.count > Self.inlineLimit {
                let more = NSMenu()
                for recent in recents.dropFirst(Self.inlineLimit) { more.addItem(menuItem(recent, run: run, feedback: feedback)) }
                let moreItem = NSMenuItem(title: tx("More…", "Más…"), action: nil, keyEquivalent: "")
                moreItem.submenu = more
                menu.addItem(moreItem)
            }
            menu.addItem(.separator())
        }
        if !data.commands.isEmpty {
            for command in data.commands { menu.addItem(menuItem(command, run: run, feedback: feedback)) }
            menu.addItem(.separator())
        }
        // Read again after the menu, so the next one shows what changed meanwhile.
        DispatchQueue.main.async { [weak self] in
            self?.refreshFiles(opened: item.key)
            if let pid = item.pid, let app = NSRunningApplication(processIdentifier: pid) { self?.prefetch(app, delay: 0.5) }
        }
    }

    private func menuItem(_ recent: AppRecent, run: ModuleCancellation, feedback: @escaping () -> Void) -> NSMenuItem {
        let mi = BlockItem(recent.title) { Self.perform(recent.action, run: run); feedback() }
        mi.image = recent.icon
        mi.toolTip = recent.tooltip
        return mi
    }

    private func menuItem(_ command: AppMenuCommand, run: ModuleCancellation, feedback: @escaping () -> Void) -> NSMenuItem {
        guard command.children.isEmpty, let action = command.action else {
            let mi = NSMenuItem(title: command.title, action: nil, keyEquivalent: "")
            let sub = NSMenu()
            for child in command.children { sub.addItem(menuItem(child, run: run, feedback: feedback)) }
            mi.submenu = sub
            return mi
        }
        return BlockItem(command.title) { Self.perform(action, run: run); feedback() }
    }

    static func perform(_ action: AppMenuAction, run: ModuleCancellation) {
        guard !run.isCancelled else { return }
        switch action {
        case .open(let urls, let app):
            let existing = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
            guard !existing.isEmpty else { return }
            NSWorkspace.shared.open(existing, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        case .openURL(let url):
            NSWorkspace.shared.open(url)
        case .launch(let app, let arguments):
            let config = NSWorkspace.OpenConfiguration()
            config.arguments = arguments
            config.createsNewApplicationInstance = true
            NSWorkspace.shared.openApplication(at: app, configuration: config)
        case .press(let pid, let path):
            guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return }
            bringFront(app)
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.15) {
                guard !run.isCancelled, !app.isTerminated else { return }
                FileMenuReader.press(pid: pid, path: path)
            }
        }
    }

    // MARK: Helpers for providers

    static func icon(_ path: String) -> NSImage {
        let image = (NSWorkspace.shared.icon(forFile: path).copy() as? NSImage) ?? NSImage()
        image.size = NSSize(width: 16, height: 16)
        return image
    }

    /// Recents for local paths: missing ones are dropped, duplicate names get their parent folder.
    static func recents(_ groups: [[String]], app: URL, limit: Int = totalLimit) -> [AppRecent] {
        let fm = FileManager.default
        let present = Array(groups.map { $0.filter { fm.fileExists(atPath: $0) } }.filter { !$0.isEmpty }.prefix(limit))
        let titles = AppMenuSources.labels(present)
        return zip(present, titles).map { paths, title in
            AppRecent(title: title, tooltip: paths.joined(separator: "\n"), icon: icon(paths[0]),
                      action: .open(paths.map { URL(fileURLWithPath: $0) }, app: app))
        }
    }

    static var support: String { NSHomeDirectory() + "/Library/Application Support/" }
}

// MARK: - Accessibility: the running app's File menu

enum FileMenuReader {
    /// Index of the File menu in the menu bar (Apple menu, app menu, File).
    static let fileMenuIndex = 2

    static func read(pid: pid_t) -> AppMenuData {
        guard let items = fileMenuItems(pid: pid) else { return AppMenuData() }
        var data = AppMenuData()
        for it in items {
            guard let title = attr(it, kAXTitleAttribute) as? String, !title.isEmpty else { continue }
            let children = submenuItems(it)
            let childTitles = children.map { (attr($0, kAXTitleAttribute) as? String) ?? "" }
            if !children.isEmpty, data.recents.isEmpty, AppMenuSources.isOpenRecent(title: title, submenuTitles: childTitles) {
                data.recents = recents(children, titles: childTitles, pid: pid, parent: title)
                continue
            }
            guard AppMenuSources.isNewItem(title), data.commands.count < 4, enabled(it) else { continue }
            if children.isEmpty {
                data.commands.append(AppMenuCommand(title: title, action: .press(pid: pid, path: [title])))
            } else {
                // One level of submenu, such as Terminal's New Window ▸ profiles.
                var sub: [AppMenuCommand] = []
                for (child, childTitle) in zip(children, childTitles) where !childTitle.isEmpty && enabled(child) {
                    sub.append(AppMenuCommand(title: childTitle, action: .press(pid: pid, path: [title, childTitle])))
                    if sub.count >= 20 { break }
                }
                if !sub.isEmpty { data.commands.append(AppMenuCommand(title: title, action: nil, children: sub)) }
            }
        }
        return data
    }

    private static func recents(_ children: [AXUIElement], titles: [String], pid: pid_t, parent: String) -> [AppRecent] {
        var out: [AppRecent] = []
        for (child, title) in zip(children, titles) {
            guard !title.isEmpty, !AppMenuSources.isClearMenu(title), enabled(child) else { continue }
            let url = (attr(child, kAXURLAttribute) as? URL) ?? (attr(child, "AXFilename") as? String).map { URL(fileURLWithPath: $0) }
            let ext = (title as NSString).pathExtension
            let icon: NSImage
            if let url, url.isFileURL { icon = AppMenus.icon(url.path) }
            else {
                let type = ext.isEmpty ? nil : UTType(filenameExtension: ext)
                icon = (NSWorkspace.shared.icon(for: type ?? .data).copy() as? NSImage) ?? NSImage()
            }
            icon.size = NSSize(width: 16, height: 16)
            out.append(AppRecent(title: title, tooltip: url?.path, icon: icon,
                                 action: .press(pid: pid, path: [parent, title])))
            if out.count >= AppMenus.totalLimit { break }
        }
        return out
    }

    /// Finds the item again by its titles and presses it; nothing happens if the menu changed meanwhile.
    static func press(pid: pid_t, path: [String]) {
        guard var items = fileMenuItems(pid: pid) else { return }
        for (i, title) in path.enumerated() {
            guard let match = items.first(where: { (attr($0, kAXTitleAttribute) as? String) == title }) else { return }
            if i == path.count - 1 {
                AXUIElementPerformAction(match, kAXPressAction as CFString)
                return
            }
            items = submenuItems(match)
        }
    }

    private static func fileMenuItems(pid: pid_t) -> [AXUIElement]? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.6)
        guard let bar = attr(app, kAXMenuBarAttribute),
              let tops = attr(bar as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement], tops.count > fileMenuIndex,
              let menus = attr(tops[fileMenuIndex], kAXChildrenAttribute) as? [AXUIElement], let menu = menus.first,
              let items = attr(menu, kAXChildrenAttribute) as? [AXUIElement] else { return nil }
        return items
    }

    private static func submenuItems(_ item: AXUIElement) -> [AXUIElement] {
        guard let menus = attr(item, kAXChildrenAttribute) as? [AXUIElement], let menu = menus.first else { return [] }
        return (attr(menu, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    }

    private static func enabled(_ el: AXUIElement) -> Bool { (attr(el, kAXEnabledAttribute) as? Bool) != false }

    private static func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? { WindowService.attr(el, name) }
}

// MARK: - Providers

struct ZedMenuProvider: AppMenuProvider {
    let bundleIDs = ["dev.zed.Zed", "dev.zed.Zed-Preview"]

    private func db(_ id: String) -> String {
        AppMenus.support + "Zed/db/\(id == "dev.zed.Zed-Preview" ? "0-preview" : "0-stable")/db.sqlite"
    }

    func sources(for bundleID: String) -> [String] { [db(bundleID), db(bundleID) + "-wal"] }

    func load(bundleID: String, app: URL, reader: ForeignDataAccess.Reader) -> AppMenuData {
        AppMenuData(recents: AppMenus.recents(AppMenuSources.zedWorkspaces(db: db(bundleID), reader: reader), app: app))
    }
}

struct FinderMenuProvider: AppMenuProvider {
    let bundleIDs = ["com.apple.finder"]
    private let plist = NSHomeDirectory() + "/Library/Preferences/com.apple.finder.plist"

    func sources(for bundleID: String) -> [String] { [plist] }

    func load(bundleID: String, app: URL, reader: ForeignDataAccess.Reader) -> AppMenuData {
        guard let data = reader.data(plist) else { return AppMenuData() }
        let folders = AppMenuSources.finderRecentFolders(plist: data).map { [$0.path] }
        return AppMenuData(recents: AppMenus.recents(folders, app: app))
    }
}

struct ChromiumMenuProvider: AppMenuProvider {
    static let folders = [
        "com.google.Chrome": "Google/Chrome",
        "com.google.Chrome.beta": "Google/Chrome Beta",
        "com.brave.Browser": "BraveSoftware/Brave-Browser",
        "com.microsoft.edgemac": "Microsoft Edge",
        "org.chromium.Chromium": "Chromium",
        "com.vivaldi.Vivaldi": "Vivaldi",
    ]
    var bundleIDs: [String] { Array(Self.folders.keys) }

    func sources(for bundleID: String) -> [String] {
        Self.folders[bundleID].map { [AppMenus.support + $0 + "/Local State"] } ?? []
    }

    func load(bundleID: String, app: URL, reader: ForeignDataAccess.Reader) -> AppMenuData {
        guard let path = sources(for: bundleID).first, let data = reader.data(path) else { return AppMenuData() }
        let profiles = AppMenuSources.chromiumProfiles(localState: data)
        // With a single profile "New Window" already covers it.
        guard profiles.count > 1 else { return AppMenuData() }
        let children = profiles.map { p in
            AppMenuCommand(title: p.name, action: .launch(app: app, arguments: ["--profile-directory=\(p.directory)"]))
        }
        return AppMenuData(commands: [AppMenuCommand(title: tx("New window with profile", "Nueva ventana con perfil"),
                                                     action: nil, children: children)])
    }
}

struct VSCodeMenuProvider: AppMenuProvider {
    static let folders = [
        "com.microsoft.VSCode": "Code",
        "com.microsoft.VSCodeInsiders": "Code - Insiders",
        "com.todesktop.230313mzl4w4u92": "Cursor",
        "com.vscodium": "VSCodium",
        "com.exafunction.windsurf": "Windsurf",
    ]
    var bundleIDs: [String] { Array(Self.folders.keys) }

    private func base(_ id: String) -> String { AppMenus.support + (Self.folders[id] ?? "Code") + "/User/globalStorage/" }

    func sources(for bundleID: String) -> [String] {
        let b = base(bundleID)
        return [b + "state.vscdb", b + "state.vscdb-wal", b + "storage.json"]
    }

    func load(bundleID: String, app: URL, reader: ForeignDataAccess.Reader) -> AppMenuData {
        let b = base(bundleID)
        let json = b + "storage.json"
        var urls = AppMenuSources.vscodeRecents(stateDB: b + "state.vscdb", reader: reader)
        if urls.isEmpty {
            urls = reader.data(json).map(AppMenuSources.vscodeRecents(json:)) ?? []
        } else if reader.retryPaths.contains(json) {
            _ = reader.data(json)
        }
        return AppMenuData(recents: AppMenus.recents(urls.map { [$0.path] }, app: app))
    }
}

struct ObsidianMenuProvider: AppMenuProvider {
    let bundleIDs = ["md.obsidian"]
    private let file = AppMenus.support + "obsidian/obsidian.json"

    func sources(for bundleID: String) -> [String] { [file] }

    func load(bundleID: String, app: URL, reader: ForeignDataAccess.Reader) -> AppMenuData {
        guard let data = reader.data(file) else { return AppMenuData() }
        let vaults = AppMenuSources.obsidianVaults(json: data).filter { FileManager.default.fileExists(atPath: $0.path) }
        let titles = AppMenuSources.labels(vaults.map { [$0.path] })
        let recents: [AppRecent] = zip(vaults, titles).compactMap { vault, title in
            var c = URLComponents()
            c.scheme = "obsidian"
            c.host = "open"
            c.queryItems = [URLQueryItem(name: "path", value: vault.path)]
            guard let url = c.url else { return nil }
            return AppRecent(title: title, tooltip: vault.path, icon: AppMenus.icon(vault.path), action: .openURL(url))
        }
        return AppMenuData(recents: Array(recents.prefix(AppMenus.totalLimit)))
    }
}
