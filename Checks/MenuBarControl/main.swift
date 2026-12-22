import Foundation

// In-memory stand-ins for the preferences and app types that MenuBarControl uses. Nothing reaches the real ones.
var preferences: [String: Any] = [:]
var saved: [String: Any] = [:]
var globalSaveFails = false
func CFPreferencesCopyAppValue(_ key: CFString, _ app: CFString) -> CFPropertyList? { preferences[key as String] as CFPropertyList? }
func CFPreferencesSetValue(_ key: CFString, _ value: CFPropertyList?, _ app: CFString, _ user: CFString, _ host: CFString) {
    preferences[key as String] = value
}
func CFPreferencesSynchronize(_ app: CFString, _ user: CFString, _ host: CFString) -> Bool {
    let local = (app as String) == "com.apple.controlcenter"
    if !local, globalSaveFails { return false }
    for key in local ? ["AutoHideMenuBarOption"] : ["_HIHideMenuBar", "AppleMenuBarVisibleInFullscreen"] { saved[key] = preferences[key] }
    return true
}
final class DistributedNotificationCenter {
    static func `default`() -> DistributedNotificationCenter { .init() }
    func postNotificationName(_ name: Notification.Name, object: String?, userInfo: [AnyHashable: Any]?, deliverImmediately: Bool) {}
}
func log(_ message: String) {}
struct Config {
    var hideMenuBar = true, restoreMenuBarOnQuit = true, menuBarBackupSaved = false
    var menuBarBackupOption: Int?, menuBarBackupHide: Bool?, menuBarBackupFullscreen: Bool?
}
final class ConfigStore {
    var config = Config(), canSave = true
    func save() -> Bool { canSave }
}
final class ModuleRegistry {
    enum Module { case bar }
    static let shared = ModuleRegistry()
    func isRunning(_ module: Module) -> Bool { true }
}

struct Mode: Equatable {
    var option: Int?, hide: Bool?, fullscreen: Bool?
    static var current: Mode {
        .init(option: preferences["AutoHideMenuBarOption"] as? Int, hide: preferences["_HIHideMenuBar"] as? Bool,
              fullscreen: preferences["AppleMenuBarVisibleInFullscreen"] as? Bool)
    }
    func apply() {
        preferences = [:]
        preferences["AutoHideMenuBarOption"] = option
        preferences["_HIHideMenuBar"] = hide
        preferences["AppleMenuBarVisibleInFullscreen"] = fullscreen
        saved = preferences
    }
}
func check(_ passed: Bool, _ name: String) {
    guard passed else { fatalError("FAIL \(name): \(Mode.current)") }
    print("PASS \(name)")
}

let system = Mode(), never = Mode(option: 3, hide: false, fullscreen: true)
let others = [Mode(option: 1, hide: true, fullscreen: true), Mode(option: 2, hide: false, fullscreen: false), never]

for original in [system] + others {
    let store = ConfigStore()
    original.apply()
    MenuBarControl.applyOnLaunch(store)
    let hidden = MenuBarControl.isHidden
    MenuBarControl.onQuit(store)
    check(hidden && Mode.current == original && !store.config.menuBarBackupSaved, "hiding and quitting gives back the original mode")
}
for newer in others {
    let store = ConfigStore()
    store.config.restoreMenuBarOnQuit = false
    system.apply()
    MenuBarControl.applyOnLaunch(store)
    MenuBarControl.onQuit(store)
    newer.apply()
    MenuBarControl.applyOnLaunch(store)
    MenuBarControl.setHidden(false, store)
    check(Mode.current == newer, "a mode chosen while Cala was closed replaces the older backup")
}
do {
    let store = ConfigStore()
    never.apply()
    globalSaveFails = true
    MenuBarControl.hide(store)
    globalSaveFails = false
    preferences = saved
    MenuBarControl.applyOnLaunch(store)
    MenuBarControl.setHidden(false, store)
    check(Mode.current == never, "an incomplete write keeps the original backup")
}
do {
    let store = ConfigStore()
    store.canSave = false
    never.apply()
    MenuBarControl.hide(store)
    check(Mode.current == never, "nothing is hidden when the backup cannot be saved")
}
