import Foundation

var failures = 0
func check(_ ok: Bool, _ name: String) {
    if !ok { failures += 1; print("FAIL \(name)") }
}
typealias B = DockNoBouncing.Backup

// Key absent: the backup records "absent", Cala writes true, giving it back deletes the key.
var step = DockNoBouncing.apply(current: nil, backup: B())
check(step.backup == B(saved: true, value: nil) && step.write == .set(true), "absent key backed up as nil, true written")
var back = DockNoBouncing.restore(current: true, backup: step.backup)
check(back.write == .remove && back.backup == B(), "absent key restored by deleting it")

// The user already had no-bouncing on: nothing to write either way, and it stays on.
step = DockNoBouncing.apply(current: true, backup: B())
check(step.backup == B(saved: true, value: true) && step.write == .keep, "user's true recorded, no write")
back = DockNoBouncing.restore(current: true, backup: step.backup)
check(back.write == .keep && back.backup == B(), "user's true kept on restore")

// The user had it explicitly off: restored to false, not deleted.
step = DockNoBouncing.apply(current: false, backup: B())
check(step.backup == B(saved: true, value: false) && step.write == .set(true), "user's false recorded")
back = DockNoBouncing.restore(current: true, backup: step.backup)
check(back.write == .set(false), "user's false restored")

// Applying again (relaunch, re-hide) never overwrites the first record with Cala's own value.
step = DockNoBouncing.apply(current: true, backup: B(saved: true, value: nil))
check(step.backup == B(saved: true, value: nil) && step.write == .keep, "re-apply keeps the original record")
step = DockNoBouncing.apply(current: false, backup: B(saved: true, value: nil))
check(step.backup == B(saved: true, value: nil) && step.write == .set(true), "re-apply after user turned it off keeps the record")

// Upgrade: a backup from a version that never wrote no-bouncing records the current value then.
step = DockNoBouncing.apply(current: nil, backup: B(saved: false, value: nil))
check(step.backup == B(saved: true, value: nil) && step.write == .set(true), "upgrade with key absent")
step = DockNoBouncing.apply(current: true, backup: B(saved: false, value: nil))
check(step.backup == B(saved: true, value: true) && step.write == .keep, "upgrade with user's true")

// Nothing recorded (old backup, never applied): restore leaves the key alone.
back = DockNoBouncing.restore(current: true, backup: B())
check(back.write == .keep && back.backup == B(), "no record, no restore")
// The user changed it since Cala wrote it: theirs to keep, record dropped.
back = DockNoBouncing.restore(current: false, backup: B(saved: true, value: nil))
check(back.write == .keep && back.backup == B(), "user's later change kept")
back = DockNoBouncing.restore(current: nil, backup: B(saved: true, value: false))
check(back.write == .keep && back.backup == B(), "user's later delete kept")

// Cala's hidden values with no backup (config lost or failed to load): a true found is Cala's own, recorded as absent.
step = DockNoBouncing.apply(current: true, backup: B(), calaHidDockUnrecorded: true)
check(step.backup == B(saved: true, value: nil) && step.write == .keep, "unrecorded Cala true recorded as absent")
step = DockNoBouncing.apply(current: false, backup: B(), calaHidDockUnrecorded: true)
check(step.backup == B(saved: true, value: false), "unrecorded Cala hide keeps an explicit false")
step = DockNoBouncing.apply(current: true, backup: B(saved: true, value: true), calaHidDockUnrecorded: true)
check(step.backup == B(saved: true, value: true), "an existing record is never replaced")

// Restore plans.
let nativeAutohide = DockVisibility(autohide: true, delay: nil)
func input(_ backup: DockVisibility? = nativeAutohide, pending: Bool? = true, adopted: Bool = true, current: DockVisibility = .hidden,
           bounce: Bool? = true, record: B = B(saved: true, value: nil)) -> DockRestore.Input {
    .init(current: current, backup: backup, overridePending: pending, includeAdopted: adopted,
          noBouncing: bounce, noBouncingRecord: record)
}
check(DockRestore.plan(input(nil, record: B())) == nil, "nothing recorded, nothing to do")
var plan = DockRestore.plan(input())!
check(plan.visibility == nativeAutohide && plan.noBouncing == .remove && plan.needsSync && plan.restartDock,
      "normal quit restores autohide and removes Cala's delay when the original key was absent")
// Only no-bouncing changes (crash restore of a user-hidden Dock): still restarts so bouncing comes back.
plan = DockRestore.plan(input(pending: false, adopted: false))!
check(plan.visibility == nil && plan.noBouncing == .remove && plan.restartDock, "no-bouncing-only restore restarts the Dock")
plan = DockRestore.plan(input(nil, record: B(saved: true, value: false)))!
check(plan.visibility == nil && plan.noBouncing == .set(false) && plan.restartDock, "restoring false restarts the Dock")
// Restoring the user's own true changes nothing: no restart needed.
plan = DockRestore.plan(input(nil, record: B(saved: true, value: true)))!
check(plan.noBouncing == .keep && !plan.needsSync && !plan.restartDock, "user's true: no write, no restart")
for ownership in [true, false, nil] as [Bool?] {
    plan = DockRestore.plan(input(.hidden, pending: ownership, record: B(saved: true, value: true)))!
    check(plan.visibility == nil && !plan.needsSync && !plan.restartDock, "matching backup: no write or restart (ownership \(String(describing: ownership)))")
    check(DockRestore.clearsRecords(plan, synced: false), "matching backup clears without sync")
}
// The user unhid the Dock themselves: their Dock settings stay, Cala's no-bouncing goes.
plan = DockRestore.plan(input(current: nativeAutohide))!
check(plan.visibility == nil && plan.noBouncing == .remove && plan.restartDock, "user unhid: only no-bouncing restored")
// A failed synchronize keeps every backup for the next try; nothing written needs no sync.
plan = DockRestore.plan(input())!
check(!DockRestore.clearsRecords(plan, synced: false), "failed sync keeps backups")
check(DockRestore.clearsRecords(plan, synced: true), "synced restore clears backups")
plan = DockRestore.plan(input(current: nativeAutohide, bounce: false))!
check(!plan.needsSync && DockRestore.clearsRecords(plan, synced: false), "nothing to write clears without sync")

let original = DockVisibility(autohide: false, delay: 0.4)
let recovered = nativeAutohide.backupForHide(saved: original, overridePending: true)
check(recovered == original && DockRestore.plan(input(recovered, adopted: false))?.visibility == original,
      "reapplying a missing delay preserves the original settings for crash recovery with the bar off")
check(nativeAutohide.backupForHide(saved: original, overridePending: false) == nativeAutohide,
      "a past adoption does not replace the current preferences when Cala takes over")
let edited = DockVisibility(autohide: true, delay: 0.8)
check(edited.backupForHide(saved: original, overridePending: true) == edited,
      "an explicit delay is the new backup when hiding again")
let toggledOff = DockVisibility(autohide: false, delay: DockVisibility.hidden.delay)
for delay in [nil, 0.4] as [Double?] {
    let backup = DockVisibility(autohide: true, delay: delay)
    let expected = DockVisibility(autohide: false, delay: delay)
    plan = DockRestore.plan(input(backup, current: toggledOff, record: B()))!
    check(plan.visibility == expected && plan.restartDock, "quit restores the delay without undoing the native toggle")
    check(toggledOff.backupForHide(saved: backup, overridePending: true) == expected,
          "hiding again keeps the original delay and the new auto-hide choice")
}
check(toggledOff.backupForHide(saved: original, overridePending: false) == .init(autohide: false, delay: nil),
      "a retired record is not reused when replacing an orphaned delay")

// A quit for a relaunch keeps the Dock hidden, so the Dock is not restarted twice (each restart shows it).
check(DockRelaunch.keepsHidden(relaunching: true, markerAge: nil), "in-app relaunch keeps the Dock hidden")
check(DockRelaunch.keepsHidden(relaunching: false, markerAge: 1), "installer marker keeps the Dock hidden")
check(!DockRelaunch.keepsHidden(relaunching: false, markerAge: nil), "a plain quit gives the Dock back")
check(!DockRelaunch.keepsHidden(relaunching: false, markerAge: DockRelaunch.markerMaxAge + 1),
      "a marker left by a failed install does not keep the Dock hidden")
check(!DockRelaunch.keepsHidden(relaunching: false, markerAge: -60), "a marker dated in the future is ignored")

// Attention cue: shown while wanted, held a minimum so a ~1 s request is noticed, dropped on activation.
var cue = AttentionCue.State()
check(AttentionCue.update(&cue, wanting: [], frontmost: 1, now: 0).isEmpty, "nothing wanted, no cue")
check(AttentionCue.update(&cue, wanting: [7], frontmost: 1, now: 10) == [7], "cue starts")
check(AttentionCue.update(&cue, wanting: [], frontmost: 1, now: 11) == [7], "short request held")
check(AttentionCue.update(&cue, wanting: [], frontmost: 1, now: 11.7).isEmpty, "cue ends after the minimum")
check(AttentionCue.update(&cue, wanting: [7, 8], frontmost: 1, now: 20) == [7, 8], "two apps")
check(AttentionCue.update(&cue, wanting: [7, 8], frontmost: 1, now: 60) == [7, 8], "critical request stays")
check(AttentionCue.update(&cue, wanting: [8], frontmost: 7, now: 60.1) == [8], "activating the app ends its cue at once")
check(AttentionCue.update(&cue, wanting: [8], frontmost: 7, now: 60.2) == [8] && cue.since[8] == 20, "start time kept while wanted")
check(AttentionCue.update(&cue, wanting: [9], frontmost: 9, now: 61) == [], "frontmost app never cues")
let diff = AttentionCue.changes(from: [1, 2], to: [2, 3])
check(diff.started == [3] && diff.stopped == [1], "start/stop changes")

// Start with two instances of the same app and a poll still in flight when they exit.
typealias BadgeApp = DockBadgeState.App
typealias BadgeTile = DockBadgeState.Tile
let whatsappID = "com.example.WhatsApp"
let whatsappPath = "/Applications/WhatsApp.app"
func whatsapp(_ pid: pid_t?) -> BadgeApp {
    .init(id: whatsappID, pid: pid, name: "WhatsApp", path: whatsappPath)
}
let whatsappTile = BadgeTile(name: "WhatsApp", path: whatsappPath, label: "1")
var badges = DockBadgeState()
let initialApps = [whatsapp(10), whatsapp(11)]
badges.beginPoll(apps: initialApps)
badges.finishPoll(tiles: [whatsappTile], apps: initialApps)
check(badges.labels == [whatsappID: "1"], "two instances share a badge by bundle identity")
badges.beginPoll(apps: initialApps)
badges.appTerminated(id: whatsappID, pid: 11, apps: initialApps)
check(badges.labels == [whatsappID: "1"], "closing the representative instance preserves the badge immediately")
badges.finishPoll(tiles: [whatsappTile], apps: [whatsapp(10)])
check(badges.labels == [whatsappID: "1"], "a late poll still applies while another instance lives")

badges.beginPoll(apps: [whatsapp(10)])
badges.appTerminated(id: whatsappID, pid: 10, apps: [whatsapp(10)])
check(badges.labels.isEmpty, "the last termination clears the badge before a poll returns")
badges.finishPoll(tiles: [whatsappTile], apps: [whatsapp(nil)])
check(badges.labels.isEmpty, "a late poll cannot restore the badge while the app stays closed")
badges.beginPoll(apps: [whatsapp(nil)])
badges.finishPoll(tiles: [whatsappTile], apps: [whatsapp(nil)])
check(badges.labels.isEmpty, "later polls ignore lingering Dock labels for closed apps")

badges.beginPoll(apps: [whatsapp(12)])
badges.appTerminated(id: whatsappID, pid: 12, apps: [])
badges.finishPoll(tiles: [whatsappTile], apps: [whatsapp(13)])
check(badges.labels.isEmpty, "a rapid relaunch still discards the previous lifetime's pending poll")
badges.beginPoll(apps: [whatsapp(13)])
badges.finishPoll(tiles: [whatsappTile], apps: [whatsapp(13)])
check(badges.labels == [whatsappID: "1"], "a fresh poll shows the reopened app's reported badge")

for terminationArrivesFirst in [true, false] {
    var quickRelaunch = DockBadgeState()
    quickRelaunch.beginPoll(apps: [whatsapp(12)])
    quickRelaunch.finishPoll(tiles: [whatsappTile], apps: [whatsapp(12)])
    quickRelaunch.beginPoll(apps: [whatsapp(12)])
    if terminationArrivesFirst {
        quickRelaunch.appTerminated(id: whatsappID, pid: 12, apps: [whatsapp(13)])
        check(quickRelaunch.labels.isEmpty, "termination clears PID 12's cached badge even when PID 13 is already visible")
    }
    quickRelaunch.finishPoll(tiles: [whatsappTile], apps: [whatsapp(13)])
    check(quickRelaunch.labels.isEmpty, "PID 13 cannot inherit PID 12's pending reading, regardless of notification order")
}

var overlappingLaunch = DockBadgeState()
overlappingLaunch.beginPoll(apps: [whatsapp(12)])
overlappingLaunch.finishPoll(tiles: [whatsappTile], apps: [whatsapp(12)])
overlappingLaunch.appLaunched(id: whatsappID, apps: [whatsapp(12), whatsapp(13)])
overlappingLaunch.appTerminated(id: whatsappID, pid: 12, apps: [whatsapp(13)])
check(overlappingLaunch.labels == [whatsappID: "1"], "an observed overlapping app instance keeps the existing badge")

let workspaceProcesses = [(app: whatsapp(13), isRegular: true), (app: whatsapp(14), isRegular: false)]
let eligible = workspaceProcesses.filter { BadgeApp.isEligible(isRegular: $0.isRegular, isTerminated: false) }.map(\.app)
var auxiliaryBadge = DockBadgeState()
auxiliaryBadge.beginPoll(apps: eligible)
auxiliaryBadge.finishPoll(tiles: [whatsappTile], apps: eligible)
auxiliaryBadge.appTerminated(id: whatsappID, pid: 13, apps: eligible)
check(auxiliaryBadge.labels.isEmpty, "a non-regular same-bundle process cannot keep the badge after the regular app quits")

let otherApp = BadgeApp(id: "com.example.Other", pid: 20, name: "WhatsApp", path: "/Applications/Other.app")
let otherTile = BadgeTile(name: "WhatsApp", path: otherApp.path, label: "•")
let unnamedPathTile = BadgeTile(name: nil, path: otherApp.path, label: "•")
let nameOnlyTile = BadgeTile(name: "WhatsApp", path: nil, label: "•")
func badgeLabels(_ tiles: [BadgeTile], apps: [BadgeApp]) -> [String: String] {
    var state = DockBadgeState()
    state.beginPoll(apps: apps)
    state.finishPoll(tiles: tiles, apps: apps)
    return state.labels
}
check(badgeLabels([whatsappTile], apps: [otherApp]).isEmpty,
      "a conflicting Dock path forbids name fallback even when only one app is running")
check(badgeLabels([whatsappTile, otherTile], apps: [whatsapp(nil), otherApp]) == [otherApp.id: "•"],
      "same-name Dock tiles match the running app's path")
check(badgeLabels([unnamedPathTile], apps: [otherApp]) == [otherApp.id: "•"],
      "an exact path also works without a Dock title")
check(badgeLabels([nameOnlyTile], apps: [otherApp]) == [otherApp.id: "•"],
      "an unambiguous pathless tile can match by name")
check(badgeLabels([nameOnlyTile], apps: [whatsapp(nil), otherApp]).isEmpty,
      "a same-name closed pinned app makes a pathless tile ambiguous")
check(badgeLabels([nameOnlyTile, BadgeTile(name: "WhatsApp", path: whatsappPath, label: nil)], apps: [otherApp]).isEmpty,
      "an unbadged same-name Dock tile also makes name fallback ambiguous")
let folder = BadgeTile(subrole: "AXFolderDockItem", name: "WhatsApp", path: "/tmp/WhatsApp", label: nil)
check(badgeLabels([nameOnlyTile, folder], apps: [otherApp]) == [otherApp.id: "•"],
      "a same-name folder does not make the application title ambiguous")
let secondTile = BadgeTile(name: "WhatsApp", path: whatsappPath, label: "2")
let emptyTile = BadgeTile(name: "WhatsApp", path: whatsappPath, label: "")
check(badgeLabels([whatsappTile, secondTile, emptyTile], apps: [whatsapp(12)]) == [whatsappID: "2"],
      "duplicate paths use the last nonempty label in Dock order")

check(!AppQuit.isAllowed(bundleID: "com.apple.finder", isRegular: true), "Finder is never quit")
check(!AppQuit.isAllowed(bundleID: "com.apple.Finder", isRegular: true), "Finder is matched in any case")
check(!AppQuit.isAllowed(bundleID: "com.apple.dock", isRegular: true), "the Dock is never quit")
check(!AppQuit.isAllowed(bundleID: "com.example.agent", isRegular: false), "an app without a Dock icon is not quit")
check(AppQuit.isAllowed(bundleID: "com.apple.Safari", isRegular: true) && AppQuit.isAllowed(bundleID: nil, isRegular: true),
      "other apps can be quit")

var budget = WindowReadBudget()
budget.record(timedOut: true)
budget.record(timedOut: false)
check(!budget.exhausted, "one timeout leaves room for more windows")
budget.record(timedOut: true)
check(budget.exhausted, "two timeouts end the enumeration")

var slots = Set<String>()
check(AppSlot.id(key: "app", pid: 1, seen: &slots, reserved: ["app"]) == "app", "first app keeps its key")
check(AppSlot.id(key: "app", pid: 2, seen: &slots, reserved: ["app"]) == "app#2", "second app has its own slot")
check(AppSlot.id(key: "app", pid: 3, seen: &slots, reserved: ["app", "app#3"]) != "app#3", "reserved keys keep their slots")
check(AppSlot.order(["app", "app", "other"]) == ["app", "other"], "saved order contains one key per app")

if failures > 0 { print("\(failures) dock rules check(s) failed"); exit(1) }
print("dock rules checks passed")
