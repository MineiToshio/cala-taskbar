import Foundation
import SQLite3

var failures = 0
func check(_ ok: Bool, _ name: String) {
    if !ok { failures += 1; print("FAIL \(name)") }
}

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cala-app-menus-\(UUID().uuidString)/with space")
try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp.deletingLastPathComponent()) }

let suiteName = "cala-app-menus-\(UUID().uuidString)"
let defaults = UserDefaults(suiteName: suiteName)!
defer { defaults.removePersistentDomain(forName: suiteName) }
var logLines: [String] = []
func newAccess(protectsAppData: Bool = true) -> ForeignDataAccess {
    ForeignDataAccess(defaults: defaults, protectsAppData: protectsAppData) { logLines.append($0) }
}
let access = newAccess()
let protectedPath = NSHomeDirectory() + "/Library/example/protected"
let provider = "test.app"
let permission = NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
let background = access.reader(provider: provider, paths: [protectedPath])
check(background.read(protectedPath) { () -> Data in throw permission } == nil, "read denial is caught")
check(logLines == ["app data: test.app read of ~/Library/example/protected denied by macOS; not retrying until next explicit open"],
      "denial logged once with a home-relative path")
var touches = 0
func touch() -> Data { touches += 1; return Data() }
_ = background.read(protectedPath, touch)
_ = background.read(protectedPath, allowRetry: false, touch)
check(touches == 0, "background contents and metadata stay blocked")

let retry = access.reader(provider: provider, paths: [protectedPath], explicitlyOpened: true)
_ = retry.read(protectedPath, allowRetry: false, touch)
check(touches == 0, "metadata does not consume a protected file's explicit content retry")
_ = retry.read(protectedPath) { () -> Data in
    _ = touch()
    throw POSIXError(.EPERM)
}
_ = access.reader(provider: provider, paths: [protectedPath], explicitlyOpened: true).read(protectedPath, touch)
check(touches == 1 && logLines.count == 1, "failed explicit retry is limited to once per session")

let legacy = newAccess(protectsAppData: false)
let legacyPath = protectedPath + "-legacy"
let legacyReader = legacy.reader(provider: provider, paths: [protectedPath, legacyPath], explicitlyOpened: true)
_ = legacyReader.read(legacyPath) { () -> Data in throw POSIXError(.EACCES) }
check(legacyReader.retryPaths.isEmpty && legacyReader.read(protectedPath) { Data() } != nil &&
      legacyReader.read(legacyPath) { Data() } != nil && logLines.count == 1,
      "macOS before 27 ignores persisted denials and transient EACCES")

let restarted = newAccess()
check(restarted.reader(provider: provider, paths: [legacyPath]).read(legacyPath) { Data() } != nil,
      "macOS before 27 does not persist new denials")
_ = restarted.reader(provider: provider, paths: [protectedPath]).read(protectedPath, touch)
check(touches == 1, "persisted denial blocks background access on restart")
_ = restarted.reader(provider: provider, paths: [protectedPath], explicitlyOpened: true).read(protectedPath, touch)
_ = newAccess().reader(provider: provider, paths: [protectedPath]).read(protectedPath, touch)
check(touches == 3, "successful explicit retry clears the persisted denial")

let reader = restarted.reader(provider: provider, paths: [])
let cycle = protectedPath + "-cycle"
let cycleLogCount = logLines.count
_ = reader.read(cycle) { () -> Data in throw permission }
let firstRetry = restarted.reader(provider: provider, paths: [cycle], explicitlyOpened: true)
check(firstRetry.read(cycle) { Data() } != nil, "explicit retry can recover a newly denied path")
_ = reader.read(cycle) { () -> Data in throw permission }
check(logLines.count == cycleLogCount + 1, "a second denial in the same session is not logged again")
check(restarted.reader(provider: provider, paths: [cycle], explicitlyOpened: true).read(cycle) { Data() } == nil,
      "a successful retry still consumes the session's explicit retry")

// Zed: newest first, several folders per workspace, remote and empty rows left out. The path has a space.
let zed = tmp.appendingPathComponent("db.sqlite").path
var db: OpaquePointer?
check(sqlite3_open(zed, &db) == SQLITE_OK, "zed fixture opens")
let setup = """
    PRAGMA journal_mode=WAL;
    CREATE TABLE remote_connections (id INTEGER PRIMARY KEY);
    CREATE TABLE workspaces (workspace_id INTEGER PRIMARY KEY, paths TEXT, paths_order TEXT,
      remote_connection_id INTEGER, timestamp TEXT NOT NULL);
    INSERT INTO remote_connections VALUES (1);
    INSERT INTO workspaces VALUES (1, '/p/old', '0', NULL, '2026-01-01 10:00:00');
    INSERT INTO workspaces VALUES (2, '/p/new', '0', NULL, '2026-03-01 10:00:00');
    INSERT INTO workspaces VALUES (3, '/srv/remote', '0', 1, '2026-04-01 10:00:00');
    INSERT INTO workspaces VALUES (4, NULL, NULL, NULL, '2026-05-01 10:00:00');
    INSERT INTO workspaces VALUES (5, '/p/a' || char(10) || '/p/b', '0,1', NULL, '2026-02-01 10:00:00');
    """
check(sqlite3_exec(db, setup, nil, nil, nil) == SQLITE_OK, "zed fixture written")
// Keep the connection open so the rows live in the WAL, as with Zed running.
let zedRows = AppMenuSources.zedWorkspaces(db: zed, reader: reader)
check(zedRows == [["/p/new"], ["/p/a", "/p/b"], ["/p/old"]], "zed workspaces newest first, remote and empty dropped: \(zedRows)")
check(AppMenuSources.zedWorkspaces(db: zed, reader: reader, limit: 1) == [["/p/new"]], "zed limit")
let wal = zed + "-wal"
_ = reader.read(wal) { () -> Date in throw POSIXError(.EACCES) }
check(AppMenuSources.zedWorkspaces(db: zed, reader: reader).isEmpty, "SQLite skips a known denied WAL")
let legacySQLite = newAccess(protectsAppData: false).reader(provider: provider, paths: [zed, wal])
check(AppMenuSources.zedWorkspaces(db: zed, reader: legacySQLite) == zedRows,
      "macOS before 27 reads SQLite despite a persisted WAL denial")
check(sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil) == SQLITE_OK, "WAL checkpoint succeeds")
check(sqlite3_close(db) == SQLITE_OK, "WAL fixture closes")
// Some SQLite builds keep the empty WAL after close. Remove it to exercise the missing-WAL case.
if FileManager.default.fileExists(atPath: wal) { try! FileManager.default.removeItem(atPath: wal) }
let walRetry = restarted.reader(provider: provider, paths: [zed, wal], explicitlyOpened: true)
check(walRetry.retryPaths.contains(wal) && walRetry.modificationDate(wal) == nil,
      "explicit retry sees the missing WAL")
check(AppMenuSources.zedWorkspaces(db: zed, reader: walRetry) == zedRows, "SQLite resumes after the WAL disappears")
let afterWAL = newAccess().reader(provider: provider, paths: [zed, wal])
check(AppMenuSources.zedWorkspaces(db: zed, reader: afterWAL) == zedRows, "missing WAL clears the persisted denial")
check(AppMenuSources.zedWorkspaces(db: tmp.appendingPathComponent("missing.sqlite").path, reader: reader).isEmpty, "zed missing db is empty")
let junk = tmp.appendingPathComponent("junk.sqlite")
try! Data("not a database".utf8).write(to: junk)
check(AppMenuSources.zedWorkspaces(db: junk.path, reader: reader).isEmpty, "zed corrupt db is empty")
check(SQLiteReader.uri("/a b/c?d#e%f", "mode=ro") == "file:/a%20b/c%3fd%23e%25f?mode=ro", "sqlite uri escaping")

// Finder: folders from bookmarks, bad entries skipped.
let folderA = tmp.appendingPathComponent("Alpha"), folderB = tmp.appendingPathComponent("Beta")
for f in [folderA, folderB] { try! FileManager.default.createDirectory(at: f, withIntermediateDirectories: true) }
let finder: [String: Any] = ["FXRecentFolders": [
    ["file-bookmark": try! folderA.bookmarkData(), "name": "Alpha"],
    ["file-bookmark": Data("garbage".utf8), "name": "Broken"],
    ["name": "No bookmark"],
    ["file-bookmark": try! folderB.bookmarkData(), "name": "Beta"],
]]
let finderData = try! PropertyListSerialization.data(fromPropertyList: finder, format: .binary, options: 0)
let finderFolders = AppMenuSources.finderRecentFolders(plist: finderData).map { $0.resolvingSymlinksInPath().path }
check(finderFolders == [folderA, folderB].map { $0.resolvingSymlinksInPath().path }, "finder recent folders: \(finderFolders)")
check(AppMenuSources.finderRecentFolders(plist: Data("x".utf8)).isEmpty, "finder bad plist is empty")
check(AppMenuSources.finderRecentFolders(plist: try! PropertyListSerialization.data(fromPropertyList: ["a": 1], format: .xml, options: 0)).isEmpty, "finder plist without key")

// Chromium: profiles_order first, then the rest; blank names fall back to the directory.
let localState = """
    {"profile": {"profiles_order": ["Profile 3", "Default"], "info_cache": {
      "Default": {"name": "Personal"}, "Profile 3": {"name": "Work"}, "Profile 7": {"name": "  "}}}}
    """
check(AppMenuSources.chromiumProfiles(localState: Data(localState.utf8)) == [
    .init(directory: "Profile 3", name: "Work"), .init(directory: "Default", name: "Personal"),
    .init(directory: "Profile 7", name: "Profile 7")], "chromium profiles")
check(AppMenuSources.chromiumProfiles(localState: Data("{}".utf8)).isEmpty, "chromium without profiles")
check(AppMenuSources.chromiumProfiles(localState: Data("[".utf8)).isEmpty, "chromium bad json")

// VS Code family: new list format, old storage.json format, remote entries dropped.
let recentList = """
    {"entries": [{"folderUri": "file:///Users/me/My%20Project"},
      {"folderUri": "vscode-remote://ssh-remote+box/home/me/x"},
      {"workspace": {"id": "1", "configPath": "file:///Users/me/w.code-workspace"}},
      {"fileUri": "file:///Users/me/notes.md"},
      {"folderUri": "file:///Users/me/My%20Project"}]}
    """
check(AppMenuSources.vscodeRecents(json: Data(recentList.utf8)).map(\.path) ==
      ["/Users/me/My Project", "/Users/me/w.code-workspace", "/Users/me/notes.md"], "vscode recent list")
let storage = """
    {"openedPathsList": {"workspaces3": ["file:///Users/me/a", {"configURIPath": "file:///Users/me/b.code-workspace"},
      "vscode-remote://x/y"], "files2": ["file:///Users/me/c.txt"]}}
    """
check(AppMenuSources.vscodeRecents(json: Data(storage.utf8)).map(\.path) ==
      ["/Users/me/a", "/Users/me/b.code-workspace", "/Users/me/c.txt"], "vscode storage.json")
let storageEntries = #"{"openedPathsList": {"entries": [{"folderUri": "file:///Users/me/d"}]}}"#
check(AppMenuSources.vscodeRecents(json: Data(storageEntries.utf8)).map(\.path) == ["/Users/me/d"], "vscode storage.json entries")
check(AppMenuSources.vscodeRecents(json: Data("nope".utf8)).isEmpty, "vscode bad json")

let vscdb = tmp.appendingPathComponent("state.vscdb").path
check(sqlite3_open(vscdb, &db) == SQLITE_OK, "vscdb fixture opens")
let escaped = recentList.replacingOccurrences(of: "'", with: "''")
check(sqlite3_exec(db, "CREATE TABLE ItemTable (key TEXT UNIQUE ON CONFLICT REPLACE, value BLOB); INSERT INTO ItemTable VALUES ('history.recentlyOpenedPathsList', '\(escaped)');", nil, nil, nil) == SQLITE_OK, "vscdb fixture written")
sqlite3_close(db)
check(AppMenuSources.vscodeRecents(stateDB: vscdb, reader: reader).count == 3, "vscode state.vscdb")

// Obsidian: most recent vault first.
let obsidian = #"{"vaults": {"a": {"path": "/v/old", "ts": 100}, "b": {"path": "/v/new", "ts": 300, "open": true}, "c": {"path": "relative"}}}"#
check(AppMenuSources.obsidianVaults(json: Data(obsidian.utf8)).map(\.path) == ["/v/new", "/v/old"], "obsidian vaults")
check(AppMenuSources.obsidianVaults(json: Data("{}".utf8)).isEmpty, "obsidian empty")

// Labels: the parent only where names repeat.
check(AppMenuSources.labels([["/a/app"], ["/b/app"], ["/c/site"], ["/x/one", "/y/two"]]) ==
      ["app — a", "app — b", "site", "one, two"], "labels disambiguate duplicates")

// Menus read through Accessibility.
check(AppMenuSources.isOpenRecent(title: "Open Recent", submenuTitles: []), "open recent english")
check(AppMenuSources.isOpenRecent(title: "Abrir recientes", submenuTitles: []), "open recent spanish")
check(AppMenuSources.isOpenRecent(title: "Öffnen zuletzt", submenuTitles: ["a.txt", "", "Menü löschen"]), "open recent by clear menu")
check(!AppMenuSources.isOpenRecent(title: "Export", submenuTitles: ["PDF", "PNG"]), "other submenu is not open recent")
check(AppMenuSources.isNewItem("New Window") && AppMenuSources.isNewItem("Nueva pestaña") && !AppMenuSources.isNewItem("Open…"), "new items")

if failures > 0 { print("\(failures) app menu check(s) failed"); exit(1) }
print("app menu checks passed")
