import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

func expect(_ name: String, _ actual: [String], _ expected: [String]) {
    guard actual == expected else { fatalError("FAIL \(name): \(actual) != \(expected)") }
    print("PASS \(name)")
}

func log(_ message: String) { print(message) }

let preMusicConfig = """
    {
      "trayOrder": ["__t_user", "__t_disk", "__t_wifi", "__t_kb", "__t_bt", "__t_bright", "__t_vol",
                    "__t_usage_combined", "__t_system", "__t_docker", "__t_servers", "__t_projects",
                    "__t_mail", "__t_tasks", "__t_batt", "__t_downloads", "__t_trash"],
      "trayLayout": {"__t_user": "bar", "__t_disk": "more", "__t_wifi": "hidden"}
    }
    """
let upgraded = try JSONDecoder().decode(Config.self, from: Data(preMusicConfig.utf8))
let upgradedHidden = upgraded.orderedTrayIDs.filter { upgraded.place($0) == .hidden }
expect("New widgets appear once in Hidden alongside items hidden before the upgrade",
       upgradedHidden, [trayWeather, trayWifi, trayMusic])
expect("Adding widgets preserves the previous tray order",
       upgraded.orderedTrayIDs.filter { ![trayWeather, trayMusic, trayNeon].contains($0) }, upgraded.trayOrder)
guard upgraded.barTrayIDs.first == trayUser, upgraded.moreTrayIDs.first == trayDisk else {
    fatalError("FAIL adding widgets must preserve the saved bar and More placements")
}
print("PASS Adding widgets preserves the saved bar and More placements")

expect("Moving Wi-Fi preserves the relative positions of unknown saved IDs",
       mergingTrayOrder(["future-first", "wifi", "future-middle", "volume", "future-last"], with: ["volume", "wifi"]),
       ["future-first", "volume", "future-middle", "wifi", "future-last"])

expect("New visible items are saved without dropping unknown entries",
       mergingTrayOrder(["wifi", "future", "volume"], with: ["disk", "volume", "wifi"]),
       ["disk", "future", "volume", "wifi"])

let reset = resettingTrayItems(["disk", "wifi"], layout: ["wifi": "hidden", "disk": "bar", "future-a": "more",
                                                       "future-b": "future-placement", "layout-only": "hidden"],
                               order: ["future-b", "disk", "future-a", "wifi", "order-only"])
guard reset.layout == ["future-a": "more", "future-b": "future-placement", "layout-only": "hidden"] else {
    fatalError("FAIL resetting tray items should only clear known placements")
}
expect("Resetting known items preserves unknown placements and their saved order",
       reset.order, ["future-b", "future-a", "order-only"])

let groups = [TrayItemGroup(place: .bar, items: ["wifi", "volume", "disk"]),
              TrayItemGroup(place: .more, items: ["keyboard"]),
              TrayItemGroup(place: .hidden, items: [])]
let rows = groups.flatMap(\.rows)
guard rows == [.heading(.bar), .item("wifi"), .item("volume"), .item("disk"),
               .heading(.more), .item("keyboard"), .heading(.hidden), .empty(.hidden)] else {
    fatalError("FAIL native list rows include headers and a placeholder only for the empty group")
}

func expectTarget(_ name: String, source: Int, destination: Int, place: TrayPlace, index: Int) {
    guard let target = trayMoveTarget(in: rows, source: source, destination: destination),
          target.place == place, target.index == index else { fatalError("FAIL \(name): unexpected destination") }
    print("PASS \(name)")
}

expectTarget("Native drop below a group header targets its first slot",
             source: 1, destination: 5, place: .more, index: 0)
expectTarget("Native drop above the first header targets the first slot in the bar",
             source: 5, destination: 0, place: .bar, index: 0)
expectTarget("Native drop below an empty group's header targets its first slot",
             source: 2, destination: 7, place: .hidden, index: 0)
expectTarget("Native drop below the empty placeholder targets the same slot",
             source: 2, destination: 8, place: .hidden, index: 0)
expectTarget("Native drop before the next header targets the end of the preceding group",
             source: 5, destination: 4, place: .bar, index: 3)
expectTarget("Native upward move uses the insertion gap ahead of the target item",
             source: 3, destination: 1, place: .bar, index: 0)
expectTarget("Native downward move reports the gap before removing the source",
             source: 1, destination: 3, place: .bar, index: 2)

let savedOrder = ["future-first", "wifi", "volume", "future-middle", "disk", "keyboard", "future-last"]
let savedLayout = ["keyboard": "more", "future-first": "future-placement"]

func expectMove(_ name: String, item: String, to place: TrayPlace, at index: Int,
                order: [String], layout: [String: String]) {
    guard let result = movingTrayItem(item, to: place, at: index, in: groups,
                                     savedLayout: savedLayout, savedOrder: savedOrder),
          result.layout == layout else { fatalError("FAIL \(name): unexpected placement") }
    expect(name, result.order, order)
}

expectMove("Drops can insert at index zero of another group", item: "wifi", to: .more, at: 0,
           order: ["future-first", "volume", "disk", "future-middle", "wifi", "keyboard", "future-last"],
           layout: ["wifi": "more", "keyboard": "more", "future-first": "future-placement"])
expectMove("Drops can insert into an empty group", item: "volume", to: .hidden, at: 0,
           order: ["future-first", "wifi", "disk", "future-middle", "keyboard", "volume", "future-last"],
           layout: ["volume": "hidden", "keyboard": "more", "future-first": "future-placement"])
expectMove("Moving the sole item out of a group changes its placement even if the order stays the same",
           item: "keyboard", to: .bar, at: 3, order: savedOrder,
           layout: ["keyboard": "bar", "future-first": "future-placement"])
expectMove("Within a group, the insertion index accounts for removing the dragged row",
           item: "wifi", to: .bar, at: 2,
           order: ["future-first", "volume", "wifi", "future-middle", "disk", "keyboard", "future-last"],
           layout: savedLayout)

expect("Bar menu offers More and Hide", TrayPlace.bar.menuDestinations.map(\.rawValue), ["more", "hidden"])
expect("More menu offers bar and Hide", TrayPlace.more.menuDestinations.map(\.rawValue), ["bar", "hidden"])
expect("Hidden items have no placement menu", TrayPlace.hidden.menuDestinations.map(\.rawValue), [])

let frames = [
    "wifi": CGRect(x: 100, y: 0, width: 30, height: 48),
    "usage": CGRect(x: 130, y: 0, width: 64, height: 48),
    "disk": CGRect(x: 194, y: 0, width: 26, height: 48),
    "more-button": CGRect(x: 70, y: 0, width: 30, height: 48),
    "app": CGRect(x: 0, y: 0, width: 46, height: 48),
]
let barOrder = ["wifi", "usage", "unavailable", "disk"]
guard let drag = TrayBarDrag(id: "usage", order: barOrder, frames: frames),
      TrayBarDrag(id: "unavailable", order: barOrder, frames: frames) == nil,
      TrayBarDrag(id: "more-button", order: barOrder, frames: frames) == nil else {
    fatalError("FAIL only visible, configurable bar items can start a tray drag")
}
expect("Dragging starts from the visible bar order", drag.order(at: 162), ["wifi", "usage", "disk"])
expect("A wide tray icon slides left after crossing its neighbor", drag.order(at: 146), ["usage", "wifi", "disk"])
expect("A wide tray icon slides right after crossing its neighbor", drag.order(at: 176), ["wifi", "disk", "usage"])
expect("Reversing the drag restores the original order", drag.order(at: 162), ["wifi", "usage", "disk"])
expect("Moving over the app or More area only changes order within the bar tray",
       drag.order(at: 10), ["usage", "wifi", "disk"])
guard drag.restingCenter(in: drag.order(at: 146)) == 132,
      drag.restingCenter(in: drag.order(at: 176)) == 188 else {
    fatalError("FAIL the lifted icon should settle in the new slot with mixed cell widths")
}
print("PASS Lifted icon settles in its new slot with mixed cell widths")

let complete = ["more-a", "wifi", "hidden", "usage", "unavailable", "more-b", "disk"]
expect("Saving a drag preserves More, Hidden, unavailable and unknown slots",
       savingTrayBarOrder(complete + ["future"], configuredOrder: complete,
                          currentBarOrder: ["wifi", "usage", "disk"], dragOrder: drag.order(at: 176)),
       ["more-a", "wifi", "hidden", "disk", "unavailable", "more-b", "usage", "future"])
expect("Saving the first drag materializes the inferred tray order before reordering",
       savingTrayBarOrder([], configuredOrder: complete,
                          currentBarOrder: ["wifi", "usage", "disk"], dragOrder: drag.order(at: 176)),
       ["more-a", "wifi", "hidden", "disk", "unavailable", "more-b", "usage"])

let beforeDiskDisappears = ["wifi", "disk", "volume"]
let diskDrag = TrayBarDrag(id: "wifi", order: beforeDiskDisappears, frames: [
    "wifi": CGRect(x: 100, y: 0, width: 30, height: 48),
    "disk": CGRect(x: 130, y: 0, width: 30, height: 48),
    "volume": CGRect(x: 160, y: 0, width: 30, height: 48),
])!
expect("Disk keeps its saved middle slot when Wi-Fi is dragged to the end and Disk disappears",
       savingTrayBarOrder(beforeDiskDisappears, configuredOrder: beforeDiskDisappears,
                          currentBarOrder: ["wifi", "volume"], dragOrder: diskDrag.order(at: 180)),
       ["volume", "disk", "wifi"])

// MARK: Tray services follow placement (TrayServicePlan)

func expectServices(_ name: String, _ actual: Set<TrayService>, _ expected: Set<TrayService>) {
    guard actual == expected else {
        fatalError("FAIL \(name): \(actual.map(\.rawValue).sorted()) != \(expected.map(\.rawValue).sorted())")
    }
    print("PASS \(name)")
}

let placeable = [trayKB, trayWifi, trayBT, trayBright, trayVol, trayUsage, traySystem, trayDisk, trayWeather, trayMusic, trayDocker, trayServers, trayProjects, trayNeon, trayMail,
                 trayTasks, trayBatt, trayUser, trayDownloads, trayTrash]
func shown(hiding hidden: Set<String>, more: Set<String> = []) -> Set<String> {
    TrayServicePlan.visibleItems(placeable) { hidden.contains($0) ? .hidden : (more.contains($0) ? .more : .bar) }
}
let everything = Set(TrayService.allCases)

expectServices("Every service runs when every item is shown and the welcome is done",
               TrayServicePlan.wanted(visible: shown(hiding: []), welcomeDone: true), everything)
expectServices("Usage, Mail, Tasks, Projects, Neon and Music wait for the welcome",
               TrayServicePlan.wanted(visible: shown(hiding: []), welcomeDone: false), everything.subtracting([.usage, .mail, .tasks, .projects, .neon, .music]))
expectServices("Hiding Tasks stops only tasks",
               TrayServicePlan.wanted(visible: shown(hiding: [trayTasks]), welcomeDone: true), everything.subtracting([.tasks]))
expectServices("Hiding Mail stops only mail",
               TrayServicePlan.wanted(visible: shown(hiding: [trayMail]), welcomeDone: true), everything.subtracting([.mail]))
expectServices("Hiding Claude & Codex stops usage fetches and pace notifications",
               TrayServicePlan.wanted(visible: shown(hiding: [trayUsage]), welcomeDone: true), everything.subtracting([.usage]))
expectServices("Hiding Local servers stops only the port scan",
               TrayServicePlan.wanted(visible: shown(hiding: [trayServers]), welcomeDone: true), everything.subtracting([.servers]))
expectServices("Hiding Projects stops only projects",
               TrayServicePlan.wanted(visible: shown(hiding: [trayProjects]), welcomeDone: true), everything.subtracting([.projects]))
expectServices("Hiding Neon stops only Neon",
               TrayServicePlan.wanted(visible: shown(hiding: [trayNeon]), welcomeDone: true), everything.subtracting([.neon]))
expectServices("Neon runs in More even when Projects is hidden",
               TrayServicePlan.wanted(visible: shown(hiding: Set(placeable).subtracting([trayNeon]), more: [trayNeon]),
                                      welcomeDone: true), [.calendar, .neon])
expectServices("Hiding Docker stops only docker",
               TrayServicePlan.wanted(visible: shown(hiding: [trayDocker]), welcomeDone: true), everything.subtracting([.docker]))
expectServices("Docker in More keeps its service",
               TrayServicePlan.wanted(visible: shown(hiding: Set(placeable).subtracting([trayDocker]), more: [trayDocker]),
                                      welcomeDone: true), [.docker, .calendar])
expectServices("Items in More keep their services",
               TrayServicePlan.wanted(visible: shown(hiding: [], more: [trayMail, trayUsage, traySystem, trayWifi]), welcomeDone: true),
               everything)
expectServices("Hiding every placeable item keeps only the clock's calendar",
               TrayServicePlan.wanted(visible: shown(hiding: Set(placeable)), welcomeDone: true), [.calendar])
expectServices("Hiding Wi-Fi, Battery, CPU and Disk stops their services",
               TrayServicePlan.wanted(visible: shown(hiding: [trayWifi, trayBatt, traySystem, trayDisk]), welcomeDone: true),
               [.weather, .music, .docker, .servers, .projects, .neon, .usage, .mail, .tasks, .calendar])
expectServices("Weather in the bar runs its own service",
               TrayServicePlan.wanted(visible: [trayWeather], welcomeDone: true), [.weather])
let onlyWeather = Set(placeable).subtracting([trayWeather])
expectServices("Weather in More runs its own service",
               TrayServicePlan.wanted(visible: shown(hiding: onlyWeather, more: [trayWeather]),
                                      welcomeDone: true), [.weather, .calendar])
let hiddenWeather = shown(hiding: [trayWeather])
expectServices("Hiding Weather stops only weather",
               TrayServicePlan.wanted(visible: hiddenWeather, welcomeDone: true), everything.subtracting([.weather]))
let hideWeather = TrayServicePlan.transition(from: everything, to: everything.subtracting([.weather]))
guard hideWeather.stop == [.weather], hideWeather.start.isEmpty,
      !TrayServicePlan.acceptsClick(trayWeather, shown: hiddenWeather, placeable: placeable) else {
    fatalError("FAIL hiding Weather stops its service and blocks late clicks")
}
print("PASS Hiding Weather stops its service and blocks late clicks")
expectServices("Items without a service change nothing when hidden",
               TrayServicePlan.wanted(visible: shown(hiding: [trayKB, trayBT, trayBright, trayVol, trayUser, trayDownloads, trayTrash]),
                                      welcomeDone: true), everything)
guard TrayServicePlan.visibleItems(placeable, place: { _ in .hidden }) == [trayClock, trayJoin] else {
    fatalError("FAIL the clock and the Join button are always shown")
}
print("PASS The clock and the Join button are always shown")
guard TrayServicePlan.readsDiskInfo([traySystem]), TrayServicePlan.readsDiskInfo([trayDisk]),
      !TrayServicePlan.readsDiskInfo([trayClock, trayWifi]) else {
    fatalError("FAIL free space is read for Disk or the restart advisor only")
}
print("PASS Free space is read for Disk or the restart advisor only")

let hideMail = TrayServicePlan.transition(from: everything, to: everything.subtracting([.mail]))
guard hideMail.stop == [.mail], hideMail.start.isEmpty else { fatalError("FAIL hiding Mail stops mail and nothing else") }
print("PASS Hiding Mail stops mail and nothing else")
let unchanged = TrayServicePlan.transition(from: [.wifi, .calendar], to: [.wifi, .calendar])
guard unchanged.stop.isEmpty, unchanged.start.isEmpty else { fatalError("FAIL an unchanged set restarts nothing") }
print("PASS An unchanged set restarts nothing")
let off = TrayServicePlan.transition(from: everything, to: [])
let on = TrayServicePlan.transition(from: [], to: everything)
guard off.stop == TrayService.allCases.reversed(), on.start == TrayService.allCases, off.start.isEmpty, on.stop.isEmpty else {
    fatalError("FAIL services stop in reverse order and start in declaration order")
}
print("PASS Services stop in reverse order and start in declaration order")
guard TrayServicePlan.summary(running: [.calendar, .wifi], stopped: [.mail], started: []) ==
        "tray services: running=wifi,calendar stopped=mail started=-" else { fatalError("FAIL tray services log line") }
print("PASS Tray services log line")
let mailHidden = shown(hiding: [trayMail, trayBT])
guard !TrayServicePlan.acceptsClick(trayMail, shown: mailHidden, placeable: placeable),
      !TrayServicePlan.acceptsClick(trayBT, shown: mailHidden, placeable: placeable),
      TrayServicePlan.acceptsClick(trayWifi, shown: mailHidden, placeable: placeable),
      TrayServicePlan.acceptsClick(trayWifi, shown: shown(hiding: [], more: [trayWifi]), placeable: placeable),
      TrayServicePlan.acceptsClick(trayMore, shown: mailHidden, placeable: placeable),
      TrayServicePlan.acceptsClick(trayClock, shown: mailHidden, placeable: placeable) else {
    fatalError("FAIL a late click on a hidden item opens nothing; More, the clock and items in More still open")
}
print("PASS A late click on a hidden item opens nothing; More, the clock and items in More still open")

// Opening Music's player after sign-in: from its bar icon, or through More when it lives there (it has no icon).
guard TrayServicePlan.panelRoute(for: .more) == .more,
      TrayServicePlan.panelRoute(for: .hidden) == nil,
      TrayServicePlan.panelRoute(for: .bar) == .bar,
      TrayServicePlan.acceptsClick(trayMore, shown: shown(hiding: [], more: [trayMusic]), placeable: placeable),
      TrayServicePlan.acceptsClick(trayMusic, shown: shown(hiding: [], more: [trayMusic]), placeable: placeable) else {
    fatalError("FAIL Music opens from the bar, through More when placed there, and not at all when hidden")
}
print("PASS Music opens from the bar, through More when placed there, and not at all when hidden")

// MARK: More panel grid and drag
let moreSpan: (String) -> Int = { $0 == "u" ? 2 : 1 }
let moreRows = trayMoreRows(["a", "b", "u", "c", "d"], columns: 3, span: moreSpan)
guard moreRows == [["a", "b"], ["u", "c"], ["d"]] else { fatalError("FAIL More rows: a two-slot item that does not fit starts the next row, got \(moreRows)") }
print("PASS More rows: a two-slot item that does not fit starts the next row")
let moreOrder = ["a", "b", "c", "d", "e"]
func moreDrag(_ id: String, _ x: CGFloat, _ y: CGFloat) -> [String]? {
    trayMoreDragOrder(moreOrder, moving: id, to: CGPoint(x: x, y: y), columns: 3, slot: 40, rowHeight: 30, span: { _ in 1 })
}
expect("More drag onto a later item takes its place", moreDrag("a", 90, 10) ?? [], ["b", "c", "a", "d", "e"])
expect("More drag to the next row", moreDrag("a", 10, 40) ?? [], ["b", "c", "d", "a", "e"])
expect("More drag up to the first slot", moreDrag("e", 5, 5) ?? [], ["e", "a", "b", "c", "d"])
expect("More drag past the last item goes to the end", moreDrag("b", 110, 45) ?? [], ["a", "c", "d", "e", "b"])
guard moreDrag("c", 90, 10) == nil else { fatalError("FAIL More drag over itself changes nothing") }
print("PASS More drag over itself changes nothing")
let uOrigin = trayMoreSlotOrigin(["a", "b", "u", "c", "d"], of: "c", columns: 3, slot: 40, rowHeight: 30, span: moreSpan)
guard uOrigin == CGPoint(x: 80, y: 30) else { fatalError("FAIL More slot origin after a two-slot item, got \(String(describing: uOrigin))") }
guard trayMoreSlotOrigin(["a"], of: "z", columns: 3, slot: 40, rowHeight: 30, span: moreSpan) == nil else { fatalError("FAIL More slot origin of a missing item") }
print("PASS More slot origin follows the grid, two-slot items included")

// A directory makes the read fail even when the fixture runs as root.
let directory = AppPaths.supportDirectory
let unreadable = directory.appendingPathComponent("config.json", isDirectory: true)
let bad = directory.appendingPathComponent("config.json.bad")
let previousBackup = Data("previous backup".utf8)
try FileManager.default.createDirectory(at: unreadable, withIntermediateDirectories: false)
try previousBackup.write(to: bad)
let store = ConfigStore.shared
guard store.existedAtLaunch, store.configLoadFailed, !store.save(),
      FileManager.default.fileExists(atPath: unreadable.path),
      try Data(contentsOf: bad) == previousBackup else {
    fatalError("FAIL a configuration read error must preserve both files and block saves")
}
print("PASS configuration read errors preserve the original and existing backup")
