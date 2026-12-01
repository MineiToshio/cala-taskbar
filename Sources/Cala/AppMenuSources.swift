import Foundation
import SQLite3

/// Read-only parsers for the files where apps keep their recent projects, folders and profiles.
/// Every parser returns an empty list when the file is missing, locked or in a format it does not know.
enum AppMenuSources {

    // MARK: Zed

    /// Recent workspaces, newest first. Each workspace is one or more local folders; remote ones are left out.
    static func zedWorkspaces(db path: String, limit: Int = 30) -> [[String]] {
        let sql = """
            SELECT paths FROM workspaces
            WHERE remote_connection_id IS NULL AND paths IS NOT NULL AND paths != ''
            ORDER BY timestamp DESC LIMIT \(max(1, limit))
            """
        return SQLiteReader.strings(path, sql).compactMap { value in
            let paths = value.split(separator: "\n").map(String.init).filter { $0.hasPrefix("/") }
            return paths.isEmpty ? nil : paths
        }
    }

    // MARK: Finder

    /// Folders from Finder's Go ▸ Recent Folders, newest first.
    static func finderRecentFolders(plist data: Data) -> [URL] {
        guard let root = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let list = root["FXRecentFolders"] as? [[String: Any]] else { return [] }
        return list.compactMap { entry in
            guard let bookmark = entry["file-bookmark"] as? Data else { return nil }
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                     relativeTo: nil, bookmarkDataIsStale: &stale), url.isFileURL else { return nil }
            return url
        }
    }

    // MARK: Chromium browsers

    struct BrowserProfile: Equatable {
        let directory: String
        let name: String
    }

    /// Profiles from a Chromium `Local State`, in the browser's own order.
    static func chromiumProfiles(localState data: Data) -> [BrowserProfile] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let profile = root["profile"] as? [String: Any],
              let cache = profile["info_cache"] as? [String: Any] else { return [] }
        var order = (profile["profiles_order"] as? [String]) ?? []
        for key in cache.keys.sorted() where !order.contains(key) { order.append(key) }
        return order.compactMap { dir in
            guard let info = cache[dir] as? [String: Any] else { return nil }
            let name = (info["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return BrowserProfile(directory: dir, name: name.isEmpty ? dir : name)
        }
    }

    // MARK: VS Code family

    /// Recent folders, workspaces and files from `history.recentlyOpenedPathsList` (state.vscdb) or the older
    /// `openedPathsList` (storage.json). Remote entries are left out.
    static func vscodeRecents(json data: Data) -> [URL] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        if let entries = root["entries"] as? [[String: Any]] { return vscodeEntries(entries) }
        if let opened = root["openedPathsList"] as? [String: Any] {
            if let entries = opened["entries"] as? [[String: Any]] { return vscodeEntries(entries) }
            var out: [URL] = []
            for key in ["workspaces3", "workspaces2", "workspaces"] {
                for value in (opened[key] as? [Any]) ?? [] {
                    if let s = value as? String, let url = fileURL(s) { out.append(url) }
                    else if let d = value as? [String: Any], let s = d["configURIPath"] as? String, let url = fileURL(s) { out.append(url) }
                }
            }
            for value in (opened["files2"] as? [String]) ?? [] { if let url = fileURL(value) { out.append(url) } }
            return unique(out)
        }
        return []
    }

    static func vscodeRecents(stateDB path: String) -> [URL] {
        let sql = "SELECT value FROM ItemTable WHERE key = 'history.recentlyOpenedPathsList' LIMIT 1"
        guard let value = SQLiteReader.strings(path, sql).first, let data = value.data(using: .utf8) else { return [] }
        return vscodeRecents(json: data)
    }

    private static func vscodeEntries(_ entries: [[String: Any]]) -> [URL] {
        unique(entries.compactMap { entry in
            if let s = entry["folderUri"] as? String { return fileURL(s, directory: true) }
            if let w = entry["workspace"] as? [String: Any], let s = w["configPath"] as? String { return fileURL(s) }
            if let s = entry["fileUri"] as? String { return fileURL(s) }
            return nil
        })
    }

    /// A local `file://` URI or absolute path; anything else (vscode-remote://, untitled:) is nil.
    static func fileURL(_ value: String, directory: Bool = false) -> URL? {
        if value.hasPrefix("/") { return URL(fileURLWithPath: value, isDirectory: directory) }
        guard let url = URL(string: value), url.isFileURL, !url.path.isEmpty else { return nil }
        return URL(fileURLWithPath: url.path, isDirectory: directory)
    }

    // MARK: Obsidian

    struct Vault: Equatable {
        let id: String
        let path: String
    }

    /// Vaults from obsidian.json, most recently opened first.
    static func obsidianVaults(json data: Data) -> [Vault] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let vaults = root["vaults"] as? [String: Any] else { return [] }
        return vaults.compactMap { id, value -> (Vault, Double)? in
            guard let d = value as? [String: Any], let path = d["path"] as? String, path.hasPrefix("/") else { return nil }
            return (Vault(id: id, path: path), (d["ts"] as? NSNumber)?.doubleValue ?? 0)
        }
        .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.path < $1.0.path }
        .map(\.0)
    }

    // MARK: Menus read through Accessibility

    /// Titles of "Open Recent" in the languages macOS ships most; matched case- and accent-insensitively.
    static let openRecentTitles = [
        "open recent", "abrir reciente", "abrir recientes", "abrir recientemente", "abrir documento reciente",
        "ouvrir l’élément récent", "ouvrir l'élément récent", "ouvrir récent", "ouvrir un élément récent",
        "benutzte dokumente öffnen", "zuletzt benutzte dokumente öffnen", "zuletzt verwendete öffnen",
        "apri recente", "apri elemento recente", "abrir recente", "abrir item recente", "最近使用した項目を開く",
        "最近使用した書類を開く", "打开最近使用", "打開最近使用的項目", "최근 사용 항목 열기", "open recente",
    ]
    static let clearMenuTitles = [
        "clear menu", "borrar menú", "vaciar menú", "limpiar menú", "effacer le menu", "menü löschen",
        "cancella menu", "limpar menu", "メニューを消去", "清除菜单", "清除選單", "메뉴 지우기", "menu wissen",
    ]

    /// True for the File menu's "Open Recent" item: a known title, or a submenu whose last item is "Clear Menu".
    static func isOpenRecent(title: String, submenuTitles: [String]) -> Bool {
        if openRecentTitles.contains(fold(title)) { return true }
        guard let last = submenuTitles.last(where: { !$0.isEmpty }) else { return false }
        return clearMenuTitles.contains(fold(last))
    }

    static func isClearMenu(_ title: String) -> Bool { clearMenuTitles.contains(fold(title)) }

    /// "New…" items in English or Spanish.
    static func isNewItem(_ title: String) -> Bool {
        let low = fold(title)
        return low.hasPrefix("new") || low.hasPrefix("nuev")
    }

    static func fold(_ s: String) -> String {
        s.replacingOccurrences(of: "…", with: "").replacingOccurrences(of: "...", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    // MARK: Labels

    /// Menu titles for a list of paths: the last path component, with the parent folder added only where two
    /// entries would otherwise read the same.
    static func labels(_ paths: [[String]]) -> [String] {
        let base = paths.map { group in group.map { name($0) }.joined(separator: ", ") }
        var counts: [String: Int] = [:]
        for b in base { counts[b, default: 0] += 1 }
        return zip(base, paths).map { b, group in
            guard counts[b, default: 0] > 1, let first = group.first else { return b }
            let parent = name((first as NSString).deletingLastPathComponent)
            return parent.isEmpty ? b : "\(b) — \(parent)"
        }
    }

    static func name(_ path: String) -> String {
        let n = (path as NSString).lastPathComponent
        return n.isEmpty || n == "/" ? path : n
    }

    private static func unique(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        return urls.filter { seen.insert($0.path).inserted }
    }
}

/// Opens SQLite files strictly read-only: `mode=ro` first, then `immutable=1` when the live database is locked
/// or its WAL index cannot be used.
enum SQLiteReader {
    static func strings(_ path: String, _ sql: String) -> [String] {
        guard FileManager.default.isReadableFile(atPath: path) else { return [] }
        if let rows = query(uri(path, "mode=ro"), sql) { return rows }
        return query(uri(path, "immutable=1"), sql) ?? []
    }

    static func uri(_ path: String, _ option: String) -> String {
        var encoded = ""
        for ch in path.unicodeScalars {
            switch ch {
            case "%": encoded += "%25"
            case "?": encoded += "%3f"
            case "#": encoded += "%23"
            case " ": encoded += "%20"
            default: encoded.unicodeScalars.append(ch)
            }
        }
        return "file:\(encoded)?\(option)"
    }

    private static func query(_ uri: String, _ sql: String) -> [String]? {
        var db: OpaquePointer?
        defer { sqlite3_close_v2(db) }
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else { return nil }
        sqlite3_busy_timeout(db, 150)
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        var out: [String] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { return out }
            guard rc == SQLITE_ROW else { return nil }
            if let text = sqlite3_column_text(stmt, 0) { out.append(String(cString: text)) }
            else if let blob = sqlite3_column_blob(stmt, 0) {
                let data = Data(bytes: blob, count: Int(sqlite3_column_bytes(stmt, 0)))
                if let s = String(data: data, encoding: .utf8) { out.append(s) }
            }
        }
    }
}
