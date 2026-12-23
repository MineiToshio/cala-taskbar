import AppKit
import Carbon
import os

var failures = 0
func check(_ ok: Bool, _ name: String) {
    if !ok { failures += 1; print("FAIL \(name)") }
}

// Auto-hide with nothing open behaves as before: hides after the delay, not before, not under the pointer.
check(PanelPolicy.barShouldHide(autoHide: true, barHidden: false, pointerNearBar: false, panelPinsBar: false, secondsSinceInside: 0.6, delay: 0.5), "hides after delay")
check(!PanelPolicy.barShouldHide(autoHide: true, barHidden: false, pointerNearBar: false, panelPinsBar: false, secondsSinceInside: 0.4, delay: 0.5), "waits for delay")
check(!PanelPolicy.barShouldHide(autoHide: true, barHidden: false, pointerNearBar: true, panelPinsBar: false, secondsSinceInside: 9, delay: 0.5), "stays under pointer")
check(!PanelPolicy.barShouldHide(autoHide: false, barHidden: false, pointerNearBar: false, panelPinsBar: false, secondsSinceInside: 9, delay: 0.5), "no auto-hide setting")
check(!PanelPolicy.barShouldHide(autoHide: true, barHidden: true, pointerNearBar: false, panelPinsBar: false, secondsSinceInside: 9, delay: 0.5), "already hidden")

// An open panel pins its bar even with the pointer far away for a long time.
check(!PanelPolicy.barShouldHide(autoHide: true, barHidden: false, pointerNearBar: false, panelPinsBar: true, secondsSinceInside: 99, delay: 0.5), "panel pins bar")
check(PanelPolicy.keepsBarVisible(panelOpen: true, panelBarIsThisBar: true), "owner bar pinned")
check(!PanelPolicy.keepsBarVisible(panelOpen: true, panelBarIsThisBar: false), "other bar not pinned")
check(!PanelPolicy.keepsBarVisible(panelOpen: false, panelBarIsThisBar: true), "closed panel pins nothing")

// Only a press elsewhere closes; the pointer leaving is not even an input.
check(PanelPolicy.pressClosesPanel(panelOpen: true, .elsewhere), "outside press closes")
check(!PanelPolicy.pressClosesPanel(panelOpen: true, .inPanel), "inside press keeps")
check(!PanelPolicy.pressClosesPanel(panelOpen: true, .onBar), "bar press left to the bar (toggle / switch)")
check(!PanelPolicy.pressClosesPanel(panelOpen: true, .onMenu), "menu press keeps")
check(!PanelPolicy.pressClosesPanel(panelOpen: false, .elsewhere), "nothing open")

// The press that cancels the More menu belongs to the menu, even outside the panel.
check(!PanelPolicy.pressClosesPanel(panelOpen: true, trackingContextMenu: true, .elsewhere), "outside press during tracking keeps More")
check(!PanelPolicy.pressClosesPanel(panelOpen: true, trackingContextMenu: true, .onMenu), "selecting a menu item keeps More during tracking")
check(PanelPolicy.pressClosesPanel(panelOpen: true, trackingContextMenu: false, .elsewhere), "a subsequent outside press closes More")
check(PanelPolicy.moreMenuResult(items: ["wifi", "battery"], refitDeferred: false) == .keep, "cancelling keeps the grid")
check(PanelPolicy.moreMenuResult(items: ["battery"], refitDeferred: false) == .keep, "unchanged dimensions need no refit")
check(PanelPolicy.moreMenuResult(items: ["battery"], refitDeferred: true) == .refit, "a pending size change refits More")
check(PanelPolicy.moreMenuResult(items: [], refitDeferred: true) == .close, "moving the last visible item closes More")

let click = ProcessInfo.processInfo.systemUptime
var dismissal = click
var menuEnds = 0
weak var closedProbe: MenuProbe?
let endObserver = NotificationCenter.default.addObserver(forName: MenuTracking.didEnd, object: nil, queue: nil) { _ in
    check(!MenuTracking.isTracking, "deferred work runs after the outermost menu")
    menuEnds += 1
}
check(!MenuTracking.isTracking, "bar work starts enabled")
MenuTracking.withMenu(origin: "check.more", eventTime: click, wasActive: false, sourceWasKey: true) { session in
    closedProbe = session
    check(MenuTracking.isTracking, "bar work pauses inside the popup")
    MenuTracking.withMenu(origin: "check.bar", eventTime: click, wasActive: false, sourceWasKey: true) { _ in
        check(MenuTracking.isTracking, "nested menu keeps the pause")
    }
    check(MenuTracking.isTracking, "closing the nested menu keeps its parent paused")
    dismissal = ProcessInfo.processInfo.systemUptime
}
NotificationCenter.default.removeObserver(endObserver)
check(menuEnds == 1, "nested menus resume deferred work just once")
check(closedProbe == nil, "closed menu observers release their probe")
check(!MenuTracking.isTracking, "bar work resumes on return")
check(MenuTracking.ownsInput(at: dismissal), "late delivery of the dismissal still belongs to the menu")
check(!MenuTracking.ownsInput(at: ProcessInfo.processInfo.systemUptime.nextUp), "the next press belongs to the panel")

// Highlight latency percentiles use the nearest rank and keep the maximum past the sample cap.
var samples = LatencySamples()
check(samples.text == "none", "no samples report none")
for ms in [4, 8, 12, 16, 120] { samples.add(Double(ms) / 1000) }
check(samples.text == "12/120/120" && samples.count == 5, "median, p95 and maximum in milliseconds")
var capped = LatencySamples()
for _ in 0..<LatencySamples.cap { capped.add(0.001) }
capped.add(0.300)
check(capped.count == LatencySamples.cap + 1 && capped.max == 0.300, "a late sample past the cap still sets the maximum")

// Each pointer event counts once however many loop turns see it; other events and clock mismatches are ignored.
var motion = MenuMotion(opened: 10)
motion.saw(.mouseMoved, at: 9, now: 10.001)
motion.saw(.mouseMoved, at: 10.000, now: 10.004)
motion.saw(.mouseMoved, at: 10.000, now: 10.020)
motion.saw(.keyDown, at: 10.005, now: 10.006)
motion.saw(.mouseMoved, at: 10.008, now: 10.010)
motion.saw(.rightMouseDragged, at: 10.016, now: 10.018)
motion.saw(.mouseMoved, at: 10.008, now: 10.019)
motion.saw(.mouseMoved, at: 11.000, now: 10.990)
check(motion.moves == 3 && motion.delivery.text == "2/4/4", "a repeated or future event is not counted again")
check(motion.movingRate == 125, "the rate counts only continuous movement")
motion.saw(.mouseMoved, at: 12.000, now: 12.001)
check(motion.movingRate == 125, "a pause while reading the menu does not dilute the rate")

var states = 0
motion.highlighted(at: 12.000, now: 12.010) { states += 1; return (true, true) }
motion.highlighted(at: 12.100, now: 12.190) { states += 1; return (false, true) }
motion.recordLead(0.004, slowIndex: nil)
motion.recordLead(0.070, slowIndex: 0)
check(motion.highlight.text == "10/90/90" && motion.behind.text == "4/70/70", "highlight lag and sampled pointer lead")
check(motion.slowCount == 1 && states == 1 && motion.slow.first?.text == "90ms/behind70ms:active=false,key=true",
      "only a slow highlight captures its state")
for i in 0..<6 { motion.highlighted(at: 13 + Double(i), now: 13.2 + Double(i)) { states += 1; return (false, false) } }
check(motion.slowCount == 7 && states == MenuMotion.maxSlowNotes && motion.slow.count == states, "bounded slow notes and state reads")
check(motion.slow[1].behind == nil, "an unsampled HID lead stays unknown")
let lead = MenuHIDLead.lead(age: 0.025, start: 1.10, end: 1.1001, event: 1.0, highlight: 1.08)
check(abs((lead ?? 0) - 0.075) < 0.0001, "a background sample recovers movement preceding the highlight")
check(MenuHIDLead.lead(age: 0.005, start: 1.10, end: 1.1001, event: 1, highlight: 1.08) == nil,
      "a later pointer event cannot inflate the highlight's lead")
check(MenuHIDLead.lead(age: 0.200, start: 1.10, end: 1.1001, event: 1, highlight: 1.08) == nil,
      "a stale HID reading cannot fabricate a zero lead")

// The process state used to compare slow and smooth menus is readable without root.
check(ProcessState.role != "unknown", "task role is readable")
check(ProcessState.napped == false, "an active check process is not napped")

var loop = MenuLoopStats()
loop.wake(at: 0)
loop.ran("timer")
loop.sleep(at: 0.010)
loop.wake(at: 5)
loop.finish(at: 5.010)
check(loop.over16 == 1 && loop.over50 == 0, "awake work on both sides of a five-second idle wait counts once")
loop.wake(at: 5.010)
loop.ran("callback")
loop.ran("callback")
loop.finish(at: 5.070)
check(abs(loop.longest - 0.060) < 0.0001 && loop.over16 == 2 && loop.over50 == 1, "counts busy iterations without sleeping")
check(loop.longestSources == ["callback": 2] && loop.slowSources == ["timer": 1, "callback": 2], "sources belong to the corresponding slow iterations")

// Exercise the installed CF observers in the same nested run-loop mode without opening a window.
let trackingMode = RunLoop.Mode.eventTracking
var probe: MenuProbe?
MenuTracking.withMenu(origin: "check.more", eventTime: click, wasActive: false, sourceWasKey: true) { session in
    probe = session
    let work = Timer(timeInterval: 0.01, repeats: false) { _ in
        MenuTracking.noteSource("check.busy")
        Thread.sleep(forTimeInterval: 0.06) // Simulate a blocking callback on the main thread.
        CFRunLoopStop(CFRunLoopGetMain())
    }
    RunLoop.main.add(work, forMode: trackingMode)
    CFRunLoopRunInMode(CFRunLoopMode(trackingMode.rawValue as CFString), 1, false)
    work.invalidate()
}
check((probe?.loop.over50 ?? 0) > 0 && probe?.loop.slowSources["check.busy"] == 1,
      "native event-tracking loop attributes a real 60 ms stall")
check(!MenuTracking.isTracking, "nested native loop restored bar work")

// Exercise the workspace notifications without installing real event taps or monitors.
let workspace = NotificationCenter()
var consoleOwner = false
let unlockCenter = NotificationCenter()
let activity = SessionActivity(center: workspace, unlockCenter: unlockCenter, onConsole: { consoleOwner })
var tapInstalls = 0
var tapRemovals = 0
var monitorInstalls = 0
var monitorRemovals = 0
var hasTap = false
var hasMonitor = false
let tapClient = activity.observe { onConsole in
    check(activity.isOnConsole == onConsole, "tap callbacks see the new console state first")
    if onConsole && !hasTap { tapInstalls += 1 }
    if !onConsole && hasTap { tapRemovals += 1 }
    hasTap = onConsole
}
let monitorClient = activity.observe { onConsole in
    if onConsole && !hasMonitor { monitorInstalls += 1 }
    if !onConsole && hasMonitor { monitorRemovals += 1 }
    hasMonitor = onConsole
}
check(!hasTap && !hasMonitor && !activity.isOnConsole, "an off-console launch starts suspended")
workspace.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
check(!hasTap && !hasMonitor, "a stale activation cannot install hooks off console")
consoleOwner = true
for _ in 0..<2 { workspace.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil) }
check(hasTap && hasMonitor && tapInstalls == 1 && monitorInstalls == 1, "active installs both resources once")
for _ in 0..<2 { workspace.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil) }
check(!hasTap && !hasMonitor && tapRemovals == 1 && monitorRemovals == 1, "resign removes both resources once")
workspace.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
workspace.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
check(tapInstalls == 2 && tapRemovals == 2 && monitorInstalls == 2 && monitorRemovals == 2,
      "the next session switch resumes and balances both resources")
consoleOwner = true
unlockCenter.post(name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
check(hasTap && hasMonitor, "unlock recovers the console session without a become-active event")
workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
check(tapInstalls == 3 && monitorInstalls == 3, "unlock and wake reconcile ownership once")
consoleOwner = false
unlockCenter.post(name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
check(!hasTap && !hasMonitor, "waking an off-console session leaves input suspended")
activity.remove(tapClient)
activity.remove(monitorClient)
workspace.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
check(!hasTap && !hasMonitor, "unsubscribed modules stay stopped")
check(SessionEventTap.location == .cgSessionEventTap, "input taps default to the session placement (the switcher alone opts into HID for Cmd+Tab)")
let pointerMask: CGEventMask = [CGEventType.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
    .reduce(0) { $0 | (1 << $1.rawValue) }
check(MenuDelivery.motionMask == pointerMask, "the menu listener subscribes exclusively to pointer motion")
check(MenuOrigin.allCases.map(\.rawValue) == ["bar.app", "bar.tray", "bar.settings", "more", "status", "zones", "swiftui"],
      "origin names distinguish all menu entry points")

let gap = MenuMoveGap(frame: CGRect(x: 0, y: 0, width: 20, height: 20), hardware: [
    .init(time: 10.001, point: CGPoint(x: 4, y: 4)),
    .init(time: 10.002, point: CGPoint(x: 21, y: 4)),
    .init(time: 10.031, point: CGPoint(x: 4, y: 4)),
    .init(time: 10.095, point: CGPoint(x: 4, y: 4)),
    .init(time: 10.110, point: CGPoint(x: 4, y: 4))
], receipts: [.init(eventTime: 10.000, observed: 10.005), .init(eventTime: 10.095, observed: 10.100)])
check(gap.inside == 4 && gap.outside == 1 && gap.unmatched == 1, "counts inside, outside and unpaired hardware moves")
check(LatencySamples.ms(gap.gap.max) == "99" && LatencySamples.ms(gap.gap.p95) == "99",
      "coalesced hardware moves use the next actual loop receipt")

let stale = MenuMoveGap(frame: CGRect(x: 0, y: 0, width: 20, height: 20),
                        hardware: [.init(time: 10.060, point: .zero)],
                        receipts: [.init(eventTime: 10.010, observed: 10.100),
                                   .init(eventTime: 10.200, observed: 10.210, segment: 2)])
check(stale.unmatched == 1, "a delayed older event or a later tracking segment cannot acknowledge a lost move")

func keyEvent(_ key: CGKeyCode, _ flags: CGEventFlags, down: Bool = true) -> CGEvent {
    let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down)!
    event.flags = flags
    return event
}
var keys = SwitcherKeys()
check(!keys.handle(.keyDown, keyEvent(48, .maskCommand)).0, "unconfigured Cmd-Tab reaches macOS")
keys.replaceCmdTab = true
let (swallowed, opening) = keys.handle(.keyDown, keyEvent(48, [.maskCommand, .maskShift]))
if case .open(let token, true) = opening {
    check(swallowed && keys.selection == token, "configured Cmd-Shift-Tab is swallowed and opens backwards")
    let (consumed, release) = keys.handle(.flagsChanged, keyEvent(55, []))
    if case .commit(let committed) = release {
        check(!consumed && committed == token, "modifier release commits without swallowing the flags event")
    } else { check(false, "modifier release commits the switcher") }
} else { check(false, "Cmd-Shift-Tab opens the switcher") }
check(keys.handle(.keyUp, keyEvent(48, [], down: false)).0, "the intercepted Tab key-up is swallowed")
check(keys.handle(.keyDown, keyEvent(48, .maskCommand)).0,
      "rapid Cmd-Tab is still intercepted while main is finishing the previous presentation")
let repeatLeft = keyEvent(123, .maskCommand)
repeatLeft.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
check(!keys.handle(.keyDown, repeatLeft).0, "a held key whose down went to the app keeps its repeats")
keys.reset()
check(keys.handle(.keyDown, keyEvent(48, .maskAlternate)).0, "Option-Tab still opens the switcher")
keys.reset()
check(!keys.handle(.keyUp, keyEvent(48, [], down: false)).0, "reset clears a missed key-up")

// The tap thread must not translate keys with AppKit: Text Input Sources traps there once the app has used a text field.
let appKitOffMain = OSAllocatedUnfairLock(initialState: 0)
let translators: [(AnyClass, String)] = [(NSEvent.self, "charactersIgnoringModifiers"), (object_getClass(NSEvent.self)!, "eventWithCGEvent:")]
for (type, name): (AnyClass, String) in translators {
    let method = class_getInstanceMethod(type, NSSelectorFromString(name))!
    typealias Original = @convention(c) (AnyObject, Selector, AnyObject?) -> AnyObject?
    let original = unsafeBitCast(method_getImplementation(method), to: Original.self)
    let block: @convention(block) (AnyObject, AnyObject?) -> AnyObject? = { target, argument in
        if !Thread.isMainThread { appKitOffMain.withLock { $0 += 1 } }
        return original(target, NSSelectorFromString(name), name.hasSuffix(":") ? argument : nil)
    }
    method_setImplementation(method, imp_implementationWithBlock(block))
}

/// Installed layouts are only read here; the selected one never changes.
func keyMap(_ name: String) -> SwitcherKeyMap? {
    let filter = [kTISPropertyInputSourceID: "com.apple.keylayout." + name] as CFDictionary
    guard let source = (TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource])?.first,
          let map = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
    return SwitcherKeyMap(Unmanaged<CFData>.fromOpaque(map).takeUnretainedValue() as Data)
}

/// Types a key in the open switcher from another thread, as the tap does. Returns whether it was swallowed and its text.
func typeOffMain(_ key: CGKeyCode, _ flags: CGEventFlags, _ map: SwitcherKeyMap?) -> (swallowed: Bool, typed: String?) {
    var result: (Bool, String?) = (false, nil)
    let done = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
        var keys = SwitcherKeys()
        keys.keyMap = map
        _ = keys.handle(.keyDown, keyEvent(48, .maskAlternate))
        let (swallowed, command) = keys.handle(.keyDown, keyEvent(key, flags.union(.maskAlternate)))
        if case .navigate(_, _, _, let typed) = command { result = (swallowed, typed) } else { result = (swallowed, nil) }
        done.signal()
    }
    done.wait()
    return result
}
for (name, key, flags, expected) in [
    ("US", 0, [], "a"), ("US", 0, .maskShift, "a"), ("US", 18, [], "1"), ("US", 18, .maskShift, nil), ("US", 49, [], " "),
    ("US", 44, [], "/"), ("US", 27, [], nil), ("US", 122, [], nil), ("French", 12, [], "a"), ("French", 18, [], nil),
    ("French", 18, .maskShift, "1"), ("German", 16, [], "z"), ("German", 26, .maskShift, "/"), ("LatinAmerican", 41, [], "ñ"),
    ("LatinAmerican", 33, [], nil), ("USInternational-PC", 39, [], nil),
] as [(String, CGKeyCode, CGEventFlags, String?)] {
    guard let map = keyMap(name) else { check(false, "\(name) layout is installed"); continue }
    let result = typeOffMain(key, flags, map)
    check(result.typed == expected && result.swallowed == (expected != nil),
          "\(name) key \(key)\(flags.isEmpty ? "" : " with Shift") \(expected.map { "types \"\($0)\"" } ?? "reaches the app")")
}
check(typeOffMain(0, [], nil) == (false, nil), "a key reaches the app while no layout is known")
check(typeOffMain(125, [], nil).swallowed, "arrows need no layout")
check(appKitOffMain.withLock { $0 } == 0, "typing in the switcher uses no AppKit event off the main thread")

check(PanelPolicy.keepsPreviewVisible(overAppIcon: true, overPreview: false), "app icon keeps preview alive")
check(PanelPolicy.keepsPreviewVisible(overAppIcon: false, overPreview: true), "preview keeps itself alive")
check(!PanelPolicy.keepsPreviewVisible(overAppIcon: false, overPreview: false), "Start, clock, tray and empty space let the preview expire")
for front: pid_t? in [1, 2, 3, nil] {
    check(PanelPolicy.shouldRestorePeek(front: front, saved: 1, firstPeek: 2, lastPeek: 3), "restore with saved, peeked, or unknown front app")
}
check(!PanelPolicy.shouldRestorePeek(front: 4, saved: 1, firstPeek: 2, lastPeek: 3), "keep the newly selected front app")

if failures > 0 { print("\(failures) panel policy check(s) failed"); exit(1) }
print("panel policy checks passed")
