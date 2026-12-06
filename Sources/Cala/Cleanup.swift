import SwiftUI
import AppKit

// MARK: - Git helper

enum Git {
    struct Result { var out: String; var err: String; var status: Int32 }

    /// `/usr/bin/git` is a shim that pops up the "install developer tools" dialog when they are missing, so it is
    /// only used when a real developer directory is installed.
    static let available: Bool = {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select"); p.arguments = ["-p"]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }()

    /// Runs /usr/bin/git without ever prompting or taking optional locks. Off-main only.
    static func run(_ args: [String], timeout: TimeInterval = 180, environment: [String: String]? = nil) -> Result {
        let p = Process(), o = Pipe(), e = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = args
        var env = environment ?? ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"; env["GIT_OPTIONAL_LOCKS"] = "0"; env["LC_ALL"] = "C"
        p.environment = env
        p.standardOutput = o; p.standardError = e; p.standardInput = FileHandle.nullDevice
        guard available, (try? p.run()) != nil else { return Result(out: "", err: "git not available", status: -1) }
        var outData = Data(), errData = Data()
        let group = DispatchGroup()
        group.enter(); DispatchQueue.global().async { outData = o.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        group.enter(); DispatchQueue.global().async { errData = e.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        p.waitUntilExit(); group.wait(); killer.cancel()
        return Result(out: String(decoding: outData, as: UTF8.self), err: String(decoding: errData, as: UTF8.self), status: p.terminationStatus)
    }
}

// MARK: - Models

struct WorktreeEntry: Equatable {
    var path: String
    var head = ""
    var branch: String?
    var locked = false
}

struct WorktreeGroup: Identifiable, Equatable {
    var id: String { path }
    let path: String
    let repoRoot: String
    let repoName: String
    let head: String
    let mainHead: String
    var branch: String?
    var locked = false
    /// Linked worktrees physically inside this one, deepest first. They are removed before it.
    var children: [WorktreeEntry] = []
    var bytes: Int64?
    var lastCommit: Date?
    var dirty: Bool?
    var childrenDirty = false
    /// Detached HEAD whose commits are on no branch: removing the worktree would lose them.
    var orphanCommits = false
    var integrated = false
    /// A running process (an agent session, a terminal, a dev server) has its working directory inside.
    var busy = false
    var name: String { (path as NSString).lastPathComponent }
    var checked: Bool { dirty != nil }
    /// Safe = nothing would be lost: clean tree (also untracked files), clean inner worktrees, commits kept on a branch.
    var safe: Bool { checked && dirty == false && !childrenDirty && !orphanCommits && !locked && !busy }
    var reason: String? {
        if locked { return calendarText("Locked", "Bloqueado") }
        if busy { return calendarText("In use", "En uso") }
        if dirty == true { return calendarText("Unsaved changes", "Cambios sin guardar") }
        if childrenDirty { return calendarText("Inner worktree has changes", "Un worktree interno tiene cambios") }
        if orphanCommits { return calendarText("Commits not on any branch", "Commits que no están en ninguna rama") }
        return nil
    }
}

struct CacheItem: Identifiable, Equatable {
    let id: String
    let name: String
    let note: String
    /// Folders whose contents are emptied (never the folders themselves).
    let paths: [String]
    /// Folders inside `paths` that are kept and not counted (a browser's cache has its own row).
    var excluding: [String] = []
    /// Apps that must be closed before this cache can be emptied (a running browser would corrupt it).
    var bundleIDs: [String] = []
    var bytes: Int64?
}

/// A browser whose page cache gets its own row. Only folders that hold downloaded page data are listed:
/// cookies, saved passwords, history, sessions, Local Storage and IndexedDB are never touched.
struct BrowserCache {
    let name: String
    let bundleIDs: [String]
    /// Under ~/Library/Caches: the whole folder is cache.
    let caches: String
    /// Under ~/Library/Application Support: only the cache folders below are emptied, in every profile.
    let support: String?

    static let all: [BrowserCache] = [
        BrowserCache(name: "Chrome", bundleIDs: ["com.google.Chrome"], caches: "Google/Chrome", support: "Google/Chrome"),
        BrowserCache(name: "Brave", bundleIDs: ["com.brave.Browser"], caches: "BraveSoftware/Brave-Browser", support: "BraveSoftware/Brave-Browser"),
        BrowserCache(name: "Edge", bundleIDs: ["com.microsoft.edgemac"], caches: "Microsoft Edge", support: "Microsoft Edge"),
        BrowserCache(name: "Arc", bundleIDs: ["company.thebrowser.Browser"], caches: "Arc", support: "Arc/User Data"),
        BrowserCache(name: "Vivaldi", bundleIDs: ["com.vivaldi.Vivaldi"], caches: "Vivaldi", support: "Vivaldi"),
        BrowserCache(name: "Opera", bundleIDs: ["com.operasoftware.Opera"], caches: "com.operasoftware.Opera", support: "com.operasoftware.Opera"),
        BrowserCache(name: "Chromium", bundleIDs: ["org.chromium.Chromium"], caches: "Chromium", support: "Chromium"),
        BrowserCache(name: "Firefox", bundleIDs: ["org.mozilla.firefox"], caches: "Firefox", support: nil),
        // Safari's cache is protected by macOS without Full Disk Access; it only shows up when it can be read.
        BrowserCache(name: "Safari", bundleIDs: ["com.apple.Safari"], caches: "com.apple.Safari", support: nil),
    ]

    /// Cache folders inside each Chromium profile (a folder that has a Preferences file) and at the top level.
    static let profileCaches = ["Cache", "Code Cache", "GPUCache", "DawnGraphiteCache", "DawnWebGPUCache",
                                "Service Worker/CacheStorage", "Service Worker/ScriptCache"]
    static let topCaches = ["GrShaderCache", "ShaderCache", "GraphiteDawnCache", "component_crx_cache"]

    var cachesPath: String { NSHomeDirectory() + "/Library/Caches/" + caches }

    /// Existing, readable cache folders of this browser.
    func paths() -> [String] {
        var out: [String] = []
        if Cleanup.isRealFolder(cachesPath), Cleanup.isReadable(cachesPath) { out.append(cachesPath) }
        guard let support else { return out }
        let root = NSHomeDirectory() + "/Library/Application Support/" + support
        let fm = FileManager.default
        guard Cleanup.isRealFolder(root) else { return out }
        for top in Self.topCaches where Cleanup.isRealFolder(root + "/" + top) { out.append(root + "/" + top) }
        for profile in ((try? fm.contentsOfDirectory(atPath: root)) ?? []).sorted() {
            let dir = root + "/" + profile
            guard Cleanup.isRealFolder(dir), fm.fileExists(atPath: dir + "/Preferences") else { continue }
            for sub in Self.profileCaches where Cleanup.isRealFolder(dir + "/" + sub) { out.append(dir + "/" + sub) }
        }
        return out
    }
}

// MARK: - Discovery and removal

enum Cleanup {
    /// Folders where projects live: every project Claude Code or Codex has opened (exact paths from their own
    /// config files; only the paths are read) plus the extra folders from Settings → General → Disco.
    static func projectPaths(extra: [String]) -> [String] {
        let fm = FileManager.default, home = NSHomeDirectory()
        var out: [String] = []
        if let size = (try? fm.attributesOfItem(atPath: home + "/.claude.json")[.size] as? NSNumber)?.intValue, size < 40_000_000,
           let data = fm.contents(atPath: home + "/.claude.json"),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let projects = obj["projects"] as? [String: Any] {
            out += projects.keys
        }
        if let toml = try? String(contentsOfFile: home + "/.codex/config.toml", encoding: .utf8),
           let regex = try? NSRegularExpression(pattern: #"\[projects\."([^"]+)"\]"#) {
            let range = NSRange(toml.startIndex..., in: toml)
            for m in regex.matches(in: toml, range: range) { if let r = Range(m.range(at: 1), in: toml) { out.append(String(toml[r])) } }
        }
        out += ProjectsCore.configuredCloneCandidates(extra)
        var seen = Set<String>()
        return out.filter { p in
            var isDir: ObjCBool = false
            return p.hasPrefix("/") && fm.fileExists(atPath: p + "/.git") && fm.fileExists(atPath: p, isDirectory: &isDir) && isDir.boolValue && seen.insert(p).inserted
        }
    }

    private static func parse(_ porcelain: String) -> [WorktreeEntry] {
        var entries: [WorktreeEntry] = []
        for block in porcelain.components(separatedBy: "\n\n") {
            var e: WorktreeEntry?
            for line in block.split(separator: "\n") {
                if line.hasPrefix("worktree ") { e = WorktreeEntry(path: String(line.dropFirst(9))) }
                else if line.hasPrefix("HEAD ") { e?.head = String(line.dropFirst(5)) }
                else if line.hasPrefix("branch ") { e?.branch = String(line.dropFirst(7)).replacingOccurrences(of: "refs/heads/", with: "") }
                else if line.hasPrefix("locked") { e?.locked = true }
            }
            if let e { entries.append(e) }
        }
        return entries
    }

    /// Top-level linked worktrees of every repository found (the main worktree is never offered).
    static func discover(extra: [String]) -> [WorktreeGroup] {
        var seenMain = Set<String>(), groups: [WorktreeGroup] = []
        for project in projectPaths(extra: extra) {
            guard let entries = worktreeEntries(in: project) else { continue }
            guard let main = entries.first, seenMain.insert(main.path).inserted else { continue }
            groups += worktreeGroups(main: main, linked: entries.dropFirst())
        }
        return groups
    }

    private static func worktreeEntries(in project: String) -> [WorktreeEntry]? {
        let r = Git.run(["-C", project, "worktree", "list", "--porcelain"], timeout: 30)
        return r.status == 0 ? parse(r.out) : nil
    }

    private static func worktreeGroups(main: WorktreeEntry, linked: ArraySlice<WorktreeEntry>) -> [WorktreeGroup] {
        let existing = linked.filter { FileManager.default.fileExists(atPath: $0.path) }
        let paths = existing.map(\.path)
        return existing.filter { e in !paths.contains(where: { e.path.hasPrefix($0 + "/") }) }.map { e in
            var g = WorktreeGroup(path: e.path, repoRoot: main.path, repoName: (main.path as NSString).lastPathComponent,
                                  head: e.head, mainHead: main.head, branch: e.branch)
            g.locked = e.locked
            g.children = existing.filter { $0.path.hasPrefix(e.path + "/") }.sorted { $0.path.count > $1.path.count }
            return g
        }
    }

    /// Tracked or untracked changes in `path`, ignoring anything that lives inside `nested` worktrees.
    private static func isDirty(_ path: String, nested: [String]) -> Bool {
        let r = Git.run(["-C", path, "status", "--porcelain", "--untracked-files=all"])
        guard r.status == 0 else { return true }          // unknown counts as "not safe"
        let skip = nested.map { String($0.dropFirst(path.count + 1)) + "/" }
        for line in r.out.split(separator: "\n") {
            let rel = String(line.dropFirst(3)).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            if skip.contains(where: { rel == String($0.dropLast()) || rel.hasPrefix($0) }) { continue }
            return true
        }
        return false
    }

    /// Working directories of this user's running processes (one `lsof` call). nil when they could not be read: then
    /// every worktree counts as in use, so nothing is offered for removal on a guess.
    static func busyDirectories() -> [String]? {
        let p = Process(), o = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        p.arguments = ["-a", "-d", "cwd", "-Fn", "-u", String(getuid())]
        p.standardOutput = o; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        // lsof can stall on an unreachable network volume; a stuck scan must not block the window forever.
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: killer)
        let data = o.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit(); killer.cancel()
        guard p.terminationReason == .exit, p.terminationStatus == 0 || !data.isEmpty else { return nil }
        return String(decoding: data, as: UTF8.self).split(separator: "\n").filter { $0.hasPrefix("n") }.map { String($0.dropFirst()) }
    }

    static func details(_ group: WorktreeGroup, busyDirs: [String]?) -> WorktreeGroup {
        measured(safetyChecked(group, busyDirs: busyDirs))
    }

    private static func measured(_ group: WorktreeGroup) -> WorktreeGroup {
        var g = group
        g.bytes = DiskService.size(of: g.path).bytes
        let t = Git.run(["-C", g.path, "log", "-1", "--format=%ct"], timeout: 30)
        if let secs = TimeInterval(t.out.trimmingCharacters(in: .whitespacesAndNewlines)) { g.lastCommit = Date(timeIntervalSince1970: secs) }
        g.integrated = !g.head.isEmpty && Git.run(["-C", g.repoRoot, "merge-base", "--is-ancestor", g.head, g.mainHead], timeout: 30).status == 0
        return g
    }

    private static func safetyChecked(_ group: WorktreeGroup, busyDirs: [String]?) -> WorktreeGroup {
        var g = group
        let children = g.children.map(\.path)
        g.busy = busyDirs?.contains { $0 == g.path || $0.hasPrefix(g.path + "/") } ?? true
        g.locked = g.locked || g.children.contains(where: \.locked)
        g.dirty = isDirty(g.path, nested: children)
        g.childrenDirty = children.contains { child in isDirty(child, nested: children.filter { $0.hasPrefix(child + "/") }) }
        func hasOrphanCommits(head: String, branch: String?) -> Bool {
            guard branch == nil else { return false }
            guard !head.isEmpty else { return true }
            let b = Git.run(["-C", group.repoRoot, "branch", "--contains", head], timeout: 30)
            return b.status != 0 || b.out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        g.orphanCommits = hasOrphanCommits(head: g.head, branch: g.branch)
            || g.children.contains { hasOrphanCommits(head: $0.head, branch: $0.branch) }
        return g
    }

    private static func isMissing(_ path: String) -> Bool {
        do {
            _ = try FileManager.default.attributesOfItem(atPath: path)
            return false
        } catch let error as NSError {
            return error.domain == NSCocoaErrorDomain
                && (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError)
        }
    }

    static func remove(_ cached: WorktreeGroup, busyDirs: [String]?) -> (remaining: WorktreeGroup?, problem: String?) {
        func currentGroup() -> WorktreeGroup? {
            guard let entries = worktreeEntries(in: cached.repoRoot),
                  let main = entries.first, main.path == cached.repoRoot else { return nil }
            return worktreeGroups(main: main, linked: entries.dropFirst()).first { $0.id == cached.id }
        }

        let changed = tx("Worktree list changed or could not be checked; rescan to update it.",
                         "La lista de worktrees cambió o no se pudo comprobar. Vuelve a analizar para actualizarla.")
        if isMissing(cached.path) { return (nil, nil) }
        guard let current = currentGroup() else {
            return isMissing(cached.path) ? (nil, nil) : (cached, cached.name + ": " + changed)
        }
        guard cached.head == current.head, cached.branch == current.branch, current.children.allSatisfy({ child in
            cached.children.contains { $0.path == child.path && $0.head == child.head && $0.branch == child.branch }
        }) else {
            return (details(current, busyDirs: busyDirs), cached.name + ": " + changed)
        }
        let checked = safetyChecked(current, busyDirs: busyDirs)
        guard checked.safe else {
            return (measured(checked), cached.name + ": " + (checked.reason ?? changed))
        }
        if let problem = removeChecked(checked) {
            // Some children may already have been removed before git reported the failure.
            if let remaining = currentGroup() { return (details(remaining, busyDirs: busyDirs), problem) }
            if isMissing(cached.path) { return (nil, problem) }
            var remaining = checked
            remaining.children.removeAll { isMissing($0.path) }
            return (details(remaining, busyDirs: busyDirs), problem)
        }
        return (nil, nil)
    }

    /// `git worktree remove` without --force: git itself refuses a worktree with changes, so a mistake in our own
    /// checks still cannot delete unsaved work. Inner worktrees go first. Branches are left untouched.
    private static func removeChecked(_ g: WorktreeGroup) -> String? {
        for path in g.children.map(\.path) + [g.path] {
            let r = Git.run(["-C", g.repoRoot, "worktree", "remove", path], timeout: 600)
            if r.status != 0 {
                let line = r.err.split(separator: "\n").first.map(String.init) ?? tx("git worktree remove failed", "falló git worktree remove")
                return (path as NSString).lastPathComponent + ": " + line
            }
        }
        _ = Git.run(["-C", g.repoRoot, "worktree", "prune"], timeout: 60)
        return nil
    }

    // MARK: Caches

    static func caches() -> [CacheItem] {
        let h = NSHomeDirectory()
        let browserCaches = BrowserCache.all.map(\.cachesPath).filter(isRealFolder)
        let list: [(String, String, String)] = [
            (h + "/Library/Developer/Xcode/DerivedData", "Xcode DerivedData", calendarText("Build output; Xcode recreates it.", "Resultado de compilar; Xcode lo recrea.")),
            (h + "/Library/Developer/Xcode/iOS DeviceSupport", calendarText("Xcode device support", "Soporte de dispositivos de Xcode"), calendarText("Downloaded again when you connect a device.", "Se vuelve a descargar al conectar un dispositivo.")),
            (h + "/.npm/_cacache", calendarText("npm cache", "Caché de npm"), calendarText("Packages are downloaded again on demand.", "Los paquetes se vuelven a bajar cuando hacen falta.")),
            (h + "/.cache", "~/.cache", calendarText("May include downloaded models or browsers; they are fetched again.", "Puede incluir modelos o navegadores descargados; se vuelven a bajar.")),
            (h + "/.gradle/caches", calendarText("Gradle cache", "Caché de Gradle"), calendarText("Dependencies are downloaded again.", "Las dependencias se vuelven a bajar.")),
            (h + "/.bun/install/cache", calendarText("Bun cache", "Caché de Bun"), calendarText("Packages are downloaded again on demand.", "Los paquetes se vuelven a bajar cuando hacen falta.")),
            (h + "/.cargo/registry/cache", calendarText("Cargo cache", "Caché de Cargo"), calendarText("Crates are downloaded again on demand.", "Los crates se vuelven a bajar cuando hacen falta.")),
        ]
        var items: [CacheItem] = []
        let appCaches = h + "/Library/Caches"
        if isRealFolder(appCaches) {
            items.append(CacheItem(id: appCaches, name: calendarText("App caches", "Cachés de apps"),
                                   note: calendarText("Apps rebuild them as needed. Quit big apps first. Browsers have their own rows.", "Las apps las regeneran. Cierra antes las apps grandes. Los navegadores van aparte."),
                                   paths: [appCaches], excluding: browserCaches))
        }
        for b in BrowserCache.all {
            let paths = b.paths()
            guard !paths.isEmpty else { continue }
            items.append(CacheItem(id: "browser:" + b.bundleIDs[0], name: calendarText("\(b.name) — page cache", "\(b.name) — caché de páginas"),
                                   note: calendarText("Images, videos and files pages keep to load faster. Passwords, cookies, history and sessions stay.", "Imágenes, videos y archivos que las páginas guardan para cargar más rápido. Contraseñas, cookies, historial y sesiones se conservan."),
                                   paths: paths, bundleIDs: b.bundleIDs))
        }
        for (path, name, note) in list where isRealFolder(path) {
            items.append(CacheItem(id: path, name: name, note: note, paths: [path]))
        }
        return items
    }

    static func isReadable(_ path: String) -> Bool { (try? FileManager.default.contentsOfDirectory(atPath: path)) != nil }

    static func isRunning(_ bundleIDs: [String]) -> Bool {
        bundleIDs.contains { !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty }
    }

    static func size(_ item: CacheItem, cancel: ModuleCancellation) -> Int64 {
        item.paths.reduce(0) { $0 + DiskService.size(of: $1, excluding: item.excluding, cancel: cancel).bytes }
    }

    /// A directory that is not itself a symlink: a cache folder redirected elsewhere (another disk, a project) is never offered.
    static func isRealFolder(_ path: String) -> Bool {
        guard let type = (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType else { return false }
        return type == .typeDirectory
    }

    /// Deletes the contents of a cache's folders (never the folders themselves). Entries are removed as they are: a
    /// symlink inside is unlinked, never followed. Returns a problem to report, or nil.
    static func empty(_ item: CacheItem) -> String? {
        // Re-checked at deletion time, and only for the fixed list of known cache folders.
        guard let fresh = caches().first(where: { $0.id == item.id }) else { return calendarText("not found", "no encontrada") }
        if isRunning(fresh.bundleIDs) { return calendarText("close it first", "ciérralo antes") }
        var failed = 0
        for path in fresh.paths where isRealFolder(path) { failed += emptyContents(path, keeping: fresh.excluding) }
        return failed > 0 ? "\(failed) " + calendarText("item(s) could not be removed", "elemento(s) no se pudieron quitar") : nil
    }

    /// Removes every entry of `dir` except the kept folders; a folder that contains a kept one is emptied the same way.
    private static func emptyContents(_ dir: String, keeping: [String]) -> Int {
        let fm = FileManager.default
        var failed = 0
        for child in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] {
            let path = dir + "/" + child
            if keeping.contains(path) { continue }
            if keeping.contains(where: { $0.hasPrefix(path + "/") }) {
                if isRealFolder(path) { failed += emptyContents(path, keeping: keeping) }
                continue
            }
            do { try fm.removeItem(atPath: path) } catch { failed += 1 }
        }
        return failed
    }
}

// MARK: - View model

struct CleanupScanScope: OptionSet {
    let rawValue: Int
    static let worktrees = Self(rawValue: 1 << 0)
    static let caches = Self(rawValue: 1 << 1)
    static let trash = Self(rawValue: 1 << 2)

    static func onOpen(hasScannedWorktrees: Bool, force: Bool) -> Self {
        hasScannedWorktrees && !force ? [.caches, .trash] : [.worktrees, .caches, .trash]
    }

    // Worktree removal already returns updated rows, including worktrees that git could only partially remove.
    static func afterRemoval(caches: Bool, trash: Bool) -> Self {
        var scope: Self = []
        if caches { scope.insert(.caches) }
        if trash { scope.insert(.trash) }
        return scope
    }
}

final class CleanupModel: ObservableObject {
    static let shared = CleanupModel()
    @Published var groups: [WorktreeGroup] = []
    @Published var caches: [CacheItem] = []
    @Published private(set) var scanningWorktrees = false
    @Published private var scanningCaches = false
    @Published var working = false
    @Published var selected = Set<String>()
    @Published var message = ""
    /// nil until checked: counting the Trash goes through Finder, which makes macOS ask for permission once.
    @Published var trashCount: Int?
    @Published var trashDenied = false
    @Published var trashChecking = false
    /// Bundle IDs of running apps that block a cache (a browser must be closed before its cache is emptied).
    @Published var running = Set<String>()
    private var hasScannedWorktrees = false
    private var cacheScan: ModuleCancellation?
    static let trashID = "__trash"

    var scanning: Bool { scanningWorktrees || scanningCaches }
    var canRescan: Bool { !working && !scanningWorktrees && !trashChecking }

    init() {
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.refreshRunning() }
        }
    }

    func refreshRunning() {
        let wanted = Set(caches.flatMap(\.bundleIDs))
        running = wanted.filter { Cleanup.isRunning([$0]) }
        selected.subtract(caches.filter { blocked($0) }.map(\.id))
    }

    func blocked(_ c: CacheItem) -> Bool { c.bundleIDs.contains { running.contains($0) } }

    /// Counts the Trash on its own when Cala may already control Finder; otherwise waits for the button, so the
    /// macOS permission prompt never appears just from opening the window.
    private func autoCheckTrash() {
        guard !trashChecking else { return }
        trashCount = nil; trashDenied = false
        trashChecking = true
        TrashService.permission { status in
            switch status {
            case .granted: self.countTrash()
            case .denied: self.trashDenied = true; self.trashChecking = false
            case .notAsked: self.trashChecking = false
            }
        }
    }

    func checkTrash() {
        guard !trashChecking, !working else { return }
        trashChecking = true
        countTrash()
    }

    private func countTrash() {
        TrashService.count { n, denied in
            self.trashCount = n; self.trashDenied = denied; self.trashChecking = false
        }
    }
    var trashSelected: Bool { !trashChecking && selected.contains(Self.trashID) && (trashCount ?? 0) > 0 }

    func scan(force: Bool = false) {
        guard !working, !force || canRescan else { return }
        message = ""; selected = []
        var scope = CleanupScanScope.onOpen(hasScannedWorktrees: hasScannedWorktrees, force: force)
        if scanningCaches && !force { scope.remove(.caches) }
        scan(scope)
    }

    private func scan(_ scope: CleanupScanScope) {
        if scope.contains(.worktrees) { scanWorktrees() }
        if scope.contains(.caches) { scanCaches() }
        if scope.contains(.trash) { autoCheckTrash() }
    }

    private func scanWorktrees() {
        guard !scanningWorktrees else { return }
        scanningWorktrees = true
        groups = []
        let extra = ConfigStore.shared.config.diskFolders
        DispatchQueue.global(qos: .utility).async {
            let found = Cleanup.discover(extra: extra)
            DispatchQueue.main.async { self.groups = found }
            let busy = Cleanup.busyDirectories()
            let done = DispatchGroup(), limit = DispatchSemaphore(value: 4)
            for g in found {
                limit.wait(); done.enter()
                DispatchQueue.global(qos: .utility).async {
                    let d = Cleanup.details(g, busyDirs: busy)
                    DispatchQueue.main.async {
                        if let i = self.groups.firstIndex(where: { $0.id == d.id }) { self.groups[i] = d }
                    }
                    limit.signal(); done.leave()
                }
            }
            done.wait()
            DispatchQueue.main.async {
                self.hasScannedWorktrees = true
                self.scanningWorktrees = false
            }
        }
    }

    private func scanCaches() {
        cacheScan?.cancel()
        let scan = ModuleCancellation()
        cacheScan = scan
        scanningCaches = true
        let items = Cleanup.caches()
        caches = items
        refreshRunning()
        DispatchQueue.global(qos: .utility).async {
            for item in items {
                guard !scan.isCancelled else { return }
                let bytes = Cleanup.size(item, cancel: scan)
                DispatchQueue.main.async {
                    guard self.cacheScan === scan, let i = self.caches.firstIndex(where: { $0.id == item.id }) else { return }
                    self.caches[i].bytes = bytes
                }
            }
            DispatchQueue.main.async {
                guard self.cacheScan === scan else { return }
                self.cacheScan = nil
                self.scanningCaches = false
            }
        }
    }

    var selectedGroups: [WorktreeGroup] { groups.filter { selected.contains($0.id) && $0.safe } }
    var selectedCaches: [CacheItem] { caches.filter { selected.contains($0.id) && !blocked($0) } }
    var selectedBytes: Int64 {
        selectedGroups.reduce(0) { $0 + ($1.bytes ?? 0) } + selectedCaches.reduce(0) { $0 + ($1.bytes ?? 0) }
    }

    /// Every selected worktree and cache has its size (a missing size is not shown as 0 KB).
    var selectionMeasured: Bool { selectedGroups.allSatisfy { $0.bytes != nil } && selectedCaches.allSatisfy { $0.bytes != nil } }

    func selectSafe() { selected.formUnion(groups.filter(\.safe).map(\.id)) }

    /// Asks for confirmation (nothing is deleted before), then removes the selection in the background.
    func removeSelected() {
        let gs = selectedGroups, cs = selectedCaches, trash = trashSelected
        guard !gs.isEmpty || !cs.isEmpty || trash, !working else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        // The title says what will happen: the Trash only when only the Trash is selected, and a size only when every
        // selected item has been measured (a size still being measured used to read as 0 KB).
        let measured = gs.allSatisfy { $0.bytes != nil } && cs.allSatisfy { $0.bytes != nil }
        if gs.isEmpty && cs.isEmpty {
            alert.messageText = tx("Empty the Trash?", "¿Vaciar la Papelera?")
        } else if measured && selectedBytes > 0 {
            alert.messageText = tx("Free up \(diskBytes(selectedBytes))\(trash ? " and empty the Trash" : "")?", "¿Liberar \(diskBytes(selectedBytes))\(trash ? " y vaciar la Papelera" : "")?")
        } else {
            alert.messageText = tx("Delete the selected items\(trash ? " and empty the Trash" : "")?", "¿Eliminar lo seleccionado\(trash ? " y vaciar la Papelera" : "")?")
        }
        func size(_ bytes: Int64?) -> String { bytes.map(diskBytes) ?? tx("size still being measured", "tamaño aún sin medir") }
        var lines: [String] = []
        let items = gs.map { $0.repoName + " / " + $0.name + " (" + size($0.bytes) + ")" }
            + cs.map { $0.name + " (" + size($0.bytes) + ")" }
            + (trash ? [calendarText("Trash (\(trashCount ?? 0) items)", "Papelera (\(trashCount ?? 0) elementos)")] : [])
        lines.append(calendarText("This will delete:", "Se va a eliminar:"))
        lines += items.prefix(12).map { "• " + $0 }
        if items.count > 12 { lines.append(calendarText("• …and \(items.count - 12) more", "• …y \(items.count - 12) más")) }
        lines.append("")
        if !gs.isEmpty { lines.append(calendarText("Worktrees are removed with git; your branches and commits stay.", "Los worktrees se quitan con git; tus ramas y commits se conservan.")) }
        if trash { lines.append(calendarText("Everything in the Trash is deleted for good.", "Todo lo que hay en la Papelera se borra para siempre.")) }
        if !cs.isEmpty { lines.append(calendarText("Caches are rebuilt automatically when needed.", "Las cachés se reconstruyen solas cuando hacen falta.")) }
        lines.append(calendarText("Nothing else is touched. This cannot be undone.", "No se toca nada más. Esto no se puede deshacer."))
        alert.informativeText = lines.joined(separator: "\n")
        alert.addButton(withTitle: calendarText("Cancel", "Cancelar"))
        let destructive = alert.addButton(withTitle: calendarText("Delete", "Eliminar"))
        destructive.hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        working = true; message = ""
        if !cs.isEmpty {
            cacheScan?.cancel()
            cacheScan = nil
            scanningCaches = false
        }
        let before = DiskInfo.read()?.available ?? 0
        DispatchQueue.global(qos: .utility).async {
            var problems: [String] = []
            var removed = Set<String>(), remaining: [WorktreeGroup] = []
            let busy = gs.isEmpty ? nil : Cleanup.busyDirectories()
            for g in gs {
                let result = Cleanup.remove(g, busyDirs: busy)
                if let problem = result.problem { problems.append(problem) }
                if let group = result.remaining { remaining.append(group) } else { removed.insert(g.id) }
            }
            for c in cs { if let p = Cleanup.empty(c) { problems.append(c.name + ": " + p) } }
            if trash {
                let sem = DispatchSemaphore(value: 0)
                var ok = false
                TrashService.empty { ok = $0; sem.signal() }
                sem.wait()
                if !ok { problems.append(calendarText("Trash could not be emptied", "No se pudo vaciar la Papelera")) }
            }
            DispatchQueue.main.async {
                self.working = false
                self.selected = []
                if !removed.isEmpty { self.groups.removeAll { removed.contains($0.id) } }
                for group in remaining {
                    if let i = self.groups.firstIndex(where: { $0.id == group.id }) { self.groups[i] = group }
                }
                let freed = max(0, (DiskInfo.read()?.available ?? 0) - before)
                self.message = calendarText("Freed about \(diskBytes(freed)).", "Liberados unos \(diskBytes(freed)).")
                    + (problems.isEmpty ? "" : "\n" + problems.prefix(5).joined(separator: "\n"))
                log("cleanup: removed \(removed.count) worktrees, tried \(cs.count) caches, \(problems.count) problems")
                self.scan(.afterRemoval(caches: !cs.isEmpty, trash: trash))
                let disk = DiskService.shared
                disk.invalidateMeasurements()
                disk.refresh(extra: ConfigStore.shared.config.diskFolders)
            }
        }
    }
}

// MARK: - Window and view

final class CleanupWindowController {
    static let shared = CleanupWindowController()
    private var window: NSWindow?

    func show() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 660),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable],
                             backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.title = calendarText("Cala · Free up space", "Cala · Limpiar espacio")
            w.contentView = NSHostingView(rootView: CleanupView(model: CleanupModel.shared))
            w.contentMinSize = NSSize(width: 600, height: 480)
            w.center()
            window = w
        }
        CleanupModel.shared.scan()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

struct CleanupView: View {
    @ObservedObject var model: CleanupModel

    private func ago(_ d: Date) -> String {
        let days = Int(Date().timeIntervalSince(d) / 86400)
        if days < 1 { return calendarText("today", "hoy") }
        return calendarText("\(days) d ago", "hace \(days) d")
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(calendarText("Free up space", "Limpiar espacio")).font(.system(size: 20, weight: .semibold))
                        Card {
                            VStack(alignment: .leading, spacing: 8) {
                                explain("eye", calendarText("Opening this window deletes nothing.", "Abrir esta ventana no borra nada."),
                                        calendarText("It only lists what takes space and whether it is safe to remove.", "Solo lista lo que ocupa espacio y si es seguro quitarlo."))
                                explain("checkmark.square", calendarText("You choose what goes.", "Tú eliges qué se va."),
                                        calendarText("Nothing is selected by default. Before anything is deleted you see the full list and the total, and you can cancel.", "No hay nada marcado por defecto. Antes de borrar ves la lista completa y el total, y puedes cancelar."))
                                explain("lock.shield", calendarText("Your work is protected.", "Tu trabajo está protegido."),
                                        calendarText("Worktrees with unsaved changes, or in use, cannot be selected. Git refuses to remove them anyway, and branches and commits are never deleted.", "Los worktrees con cambios sin guardar, o en uso, no se pueden marcar. Git los rechaza igualmente, y las ramas y los commits nunca se borran."))
                                explain("arrow.triangle.2.circlepath", calendarText("Caches come back by themselves.", "Las cachés vuelven solas."),
                                        calendarText("They are just downloads and build leftovers; the apps recreate them when needed.", "Son solo descargas y restos de compilación; las apps las recrean cuando hacen falta."))
                            }
                            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    SectionTitle(text: calendarText("Agent worktrees", "Worktrees de agentes"))
                    Card {
                        if model.groups.isEmpty {
                            Text(model.scanningWorktrees ? calendarText("Looking for worktrees…", "Buscando worktrees…") : calendarText("No worktrees found.", "No se encontraron worktrees."))
                                .font(.system(size: 12)).foregroundStyle(.secondary).padding(16).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        ForEach(Array(model.groups.sorted { ($0.bytes ?? -1) > ($1.bytes ?? -1) }.enumerated()), id: \.element.id) { i, g in
                            if i > 0 { RowDivider() }
                            worktreeRow(g)
                        }
                    }
                    HStack {
                        Text(calendarText("Removed with git: it refuses a worktree with unsaved changes, and branches stay.", "Se quitan con git: rechaza un worktree con cambios sin guardar y las ramas se conservan."))
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                        Spacer()
                        Button(calendarText("Select safe ones", "Seleccionar los seguros")) { model.selectSafe() }.disabled(model.working)
                    }
                    SectionTitle(text: calendarText("Trash", "Papelera"))
                    Card { trashRow }
                    SectionTitle(text: calendarText("Caches that regenerate", "Cachés que se regeneran"))
                    Card {
                        ForEach(Array(model.caches.enumerated()), id: \.element.id) { i, c in
                            if i > 0 { RowDivider() }
                            cacheRow(c)
                        }
                    }
                }
                .padding(24)
            }
            Divider()
            HStack(spacing: 12) {
                if model.scanning || model.working { ProgressView().controlSize(.small) }
                Text(model.message.isEmpty ? (model.working ? calendarText("Working…", "Trabajando…") : "") : model.message)
                    .font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(3)
                Spacer()
                Button(tx("Rescan", "Volver a analizar")) { model.scan(force: true) }
                    .buttonStyle(.borderedPointer)
                    .disabled(!model.canRescan)
                Button(model.selectionMeasured && model.selectedBytes > 0
                       ? tx("Review and delete selected (\(diskBytes(model.selectedBytes)))…", "Revisar y eliminar lo seleccionado (\(diskBytes(model.selectedBytes)))…")
                       : tx("Review and delete selected…", "Revisar y eliminar lo seleccionado…")) { model.removeSelected() }
                    .buttonStyle(.prominentPointer)
                    .disabled(model.working || (model.selectedGroups.isEmpty && model.selectedCaches.isEmpty && !model.trashSelected))
            }
            .padding(14)
        }
        .frame(minWidth: 600, minHeight: 480)
    }

    private func explain(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).frame(width: 18).foregroundStyle(.secondary).padding(.top, 1)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 12.5, weight: .semibold))
                Text(detail).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func check(_ id: String, enabled: Bool) -> some View {
        Toggle("", isOn: Binding(get: { model.selected.contains(id) }, set: { on in
            if on { model.selected.insert(id) } else { model.selected.remove(id) }
        })).labelsHidden().toggleStyle(.checkbox).disabled(!enabled || model.working)
    }

    private func subtitle(_ g: WorktreeGroup) -> String {
        var parts: [String] = [g.repoName]
        if let b = g.branch { parts.append(b) }
        if let d = g.lastCommit { parts.append(calendarText("last commit ", "último commit ") + ago(d)) }
        if !g.children.isEmpty { parts.append(calendarText("includes \(g.children.count) inner worktrees", "incluye \(g.children.count) worktrees internos")) }
        return parts.joined(separator: " · ")
    }

    private func worktreeRow(_ g: WorktreeGroup) -> some View {
        HStack(spacing: 12) {
            check(g.id, enabled: g.safe)
            VStack(alignment: .leading, spacing: 3) {
                Text(g.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                Text(subtitle(g)).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if let reason = g.reason {
                Text(reason).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(StatusColor.color(.attention))
            } else if g.checked {
                Text(g.integrated ? calendarText("Merged", "Integrado") : calendarText("Safe", "Seguro")).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.green)
            } else {
                ProgressView().controlSize(.small).scaleEffect(0.7)
            }
            Text(g.bytes.map(diskBytes) ?? "…").font(.system(size: 12)).monospacedDigit().foregroundStyle(.secondary).frame(width: 70, alignment: .trailing)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .help(g.path)
    }

    private var trashRow: some View {
        HStack(spacing: 12) {
            check(CleanupModel.trashID, enabled: (model.trashCount ?? 0) > 0)
            VStack(alignment: .leading, spacing: 3) {
                Text(calendarText("Empty the Trash", "Vaciar la Papelera")).font(.system(size: 13, weight: .medium))
                Text(trashNote).font(.system(size: 11)).foregroundStyle(model.trashDenied ? StatusColor.color(.attention) : Color.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if model.trashChecking {
                ProgressView().controlSize(.small).scaleEffect(0.7)
            } else if model.trashCount == nil && !model.trashDenied {
                Button(calendarText("Allow and count", "Permitir y contar")) { model.checkTrash() }
            } else if model.trashDenied {
                Button(calendarText("Open Automation settings", "Abrir Automatización")) {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!)
                }
            } else if let n = model.trashCount {
                Text(calendarText("\(n) items", "\(n) elementos")).font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    private var trashNote: String {
        if model.trashDenied { return calendarText("Cala needs permission to control Finder to count and empty the Trash.", "Cala necesita permiso para controlar Finder y poder contar y vaciar la Papelera.") }
        if let n = model.trashCount {
            return n == 0 ? calendarText("The Trash is empty.", "La Papelera está vacía.") : calendarText("Deletes everything in the Trash for good.", "Borra para siempre todo lo que hay en la Papelera.")
        }
        return calendarText("Cala counts the Trash through Finder. macOS asks once whether to allow it; after that it is counted on its own.", "Cala cuenta la Papelera a través de Finder. macOS pregunta una sola vez si lo permites; después se cuenta sola.")
    }

    private func cacheRow(_ c: CacheItem) -> some View {
        let blocked = model.blocked(c)
        let app = c.name.components(separatedBy: " — ").first ?? c.name
        return HStack(spacing: 12) {
            check(c.id, enabled: !blocked)
            VStack(alignment: .leading, spacing: 3) {
                Text(c.name).font(.system(size: 13, weight: .medium))
                Text(blocked ? calendarText("Close \(app) to clean its cache.", "Cierra \(app) para limpiar su caché.") : c.note)
                    .font(.system(size: 11)).foregroundStyle(blocked ? StatusColor.color(.attention) : Color.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Text(c.bytes.map(diskBytes) ?? "…").font(.system(size: 12)).monospacedDigit().foregroundStyle(.secondary).frame(width: 70, alignment: .trailing)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .help(c.paths.joined(separator: "\n"))
    }
}
