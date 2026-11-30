import AppKit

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
check(!MenuTracking.isTracking, "bar work starts enabled")
MenuTracking.withMenu(origin: "check.more", eventTime: click, wasActive: false, sourceWasKey: true) { _ in
    check(MenuTracking.isTracking, "bar work pauses inside the popup")
    MenuTracking.withMenu(origin: "check.bar", eventTime: click, wasActive: false, sourceWasKey: true) { _ in
        check(MenuTracking.isTracking, "nested menu keeps the pause")
    }
    check(MenuTracking.isTracking, "closing the nested menu keeps its parent paused")
    dismissal = ProcessInfo.processInfo.systemUptime
}
check(!MenuTracking.isTracking, "bar work resumes on return")
check(MenuTracking.ownsInput(at: dismissal), "late delivery of the dismissal still belongs to the menu")
check(!MenuTracking.ownsInput(at: ProcessInfo.processInfo.systemUptime.nextUp), "the next press belongs to the panel")

// Exercise the same synchronous focus scope as the native popup without activating a real application.
func focusEvents(active: Bool = false, settings: Bool = false, stillFrontmost: Bool = true,
                 frontmostLater: Bool = false) -> [String] {
    var events: [String] = []
    var front = stillFrontmost
    var focus = MenuFocus(activate: { events.append("activate") }, calaIsFrontmost: { front },
                          restore: { events.append("restore") })
    focus.later = { work in events.append("later"); front = frontmostLater; work() }
    focus.track(wasActive: active, keepFocus: { settings }) { events.append("popup") }
    return events
}
check(focusEvents() == ["activate", "popup", "restore"], "borrow focus before tracking and return it after dismissal")
check(focusEvents(active: true) == ["popup"], "already active Cala keeps focus")
check(focusEvents(settings: true) == ["activate", "popup"], "tray settings keeps focus")
check(focusEvents(stillFrontmost: false) == ["activate", "popup", "later"], "switching apps while tracking wins")
check(focusEvents(stillFrontmost: false, frontmostLater: true) == ["activate", "popup", "later", "restore"],
      "an activation that lands after the menu closed is given back")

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

if failures > 0 { print("\(failures) panel policy check(s) failed"); exit(1) }
print("panel policy checks passed")
