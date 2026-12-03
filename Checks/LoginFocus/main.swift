import Foundation

func log(_ message: String) {}

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError(message) }
    print("PASS \(message)")
}

expect(RecentUsers.isValidShortName("Trabajo"), "accepts uppercase short names")
expect(RecentUsers.isValidShortName("work.2-admin_local"), "accepts short-name punctuation")
expect(RecentUsers.isValidShortName(String(repeating: "a", count: 255)), "accepts a 255-byte short name")
expect(!RecentUsers.isValidShortName(String(repeating: "a", count: 256)), "rejects a 256-byte short name")
for invalid in ["", "_daemon", ".", "-flag", "name with spaces", "a/b", "a:b", "a\n", "a\0", "é"] {
    expect(!RecentUsers.isValidShortName(invalid), "rejects invalid short name \(invalid.debugDescription)")
}

expect(RecentUsers.prioritizing("Trabajo", in: ["sergio", "Trabajo", "invited", "sergio", "Trabajo"]) ==
       ["Trabajo", "sergio", "invited"], "moves the target first and removes repeats in surviving order")
expect(RecentUsers.prioritizing("Trabajo", in: ["sergio", "invited"]) ==
       ["Trabajo", "sergio", "invited"], "inserts a missing target without reordering other entries")
expect(RecentUsers.prioritizing("Trabajo", in: []) == ["Trabajo"], "handles a missing or empty list")
expect(RecentUsers.prioritizing("Trabajo", in: ["Trabajo", "trabajo"]) ==
       ["Trabajo", "trabajo"], "matches existing names with exact case")
expect(RecentUsers.prioritizing("K", in: ["K", "K"]).count == 2, "keeps distinct UTF-8 spellings")

func visible(_ preferences: [String: Any] = [:], names: [String] = ["Trabajo", "work"],
             hidden: Any? = nil, admin: Bool = false) -> Bool {
    LoginVisibility(preferences: preferences)?.shows(names: names, hiddenAttribute: hidden, isAdmin: admin) == true
}

expect(visible(), "shows a local account with no hiding policy")
expect(!visible(["HiddenUsersList": ["WoRk"]]), "checks all record names against the hidden list")
expect(!visible(["HiddenUsersList": "Trabajo"]), "rejects a hidden list with the wrong type")
expect(!visible(["HiddenUsersList": ["unrelated", 2]]), "rejects a mixed-type hidden list")
expect(!visible(hidden: ["1"]) && !visible(hidden: 1), "rejects hidden and malformed IsHidden attributes")
expect(visible(hidden: ["0"]), "accepts an explicitly visible IsHidden attribute")
expect(!visible(names: ["Guest"]), "excludes Guest")
expect(!visible(["HideLocalUsers": true]), "respects a hidden local-user list")
expect(!visible(["HideAdminUsers": true], admin: true), "respects hidden administrators")
expect(visible(["HideAdminUsers": true]), "keeps a standard account visible when admins are hidden")
expect(!visible(["SHOWFULLNAME": true]), "requires a named account row on the login screen")
expect(visible(["SHOWOTHERUSERS_MANAGED": true]) && visible(["SHOWOTHERUSERS_MANAGED": false]),
       "the managed Other row setting does not control visibility of named accounts")

let directory = CommandLine.arguments[1]
let bundle = directory + "/Cala's test.app"
let helper = bundle + "/Contents/Helpers/cala-login-focus"
let manager = FileManager.default
try manager.createDirectory(atPath: bundle + "/Contents/Helpers", withIntermediateDirectories: true)
expect(manager.createFile(atPath: helper, contents: Data(), attributes: [.posixPermissions: 0o755]),
       "creates a temporary executable for canonical path checks")
let temporaryAlias = String(bundle.dropFirst("/private".count))
expect(LoginFocusHelper.installBundlePath(temporaryAlias) == bundle && LoginFocusHelper.installBundlePath(bundle) == bundle,
       "canonicalizes /tmp and /private/tmp to the same bundle path")
try manager.moveItem(atPath: helper, toPath: directory + "/outside")
try manager.createSymbolicLink(atPath: helper, withDestinationPath: directory + "/outside")
expect(LoginFocusHelper.installBundlePath(temporaryAlias) == nil, "rejects a helper symlink outside the bundle")
