import XCTest
import SwiftUI
@testable import Cala

/// The clock panel as FlyoutController sizes and places it on a screen of a given size, driven with real clicks.
/// The panel window sits outside every display. Set CAL_SNAPSHOTS to a folder to also write PNGs.
@MainActor
final class CalendarPanelScreenTests: XCTestCase {
    /// Points of the display. 32 is the menu bar of a notched Mac, the taller of the two.
    private let screens: [(width: CGFloat, height: CGFloat)] = [(1147, 716), (1024, 665), (1024, 640), (960, 600), (1728, 1117)]
    private let menuBar: CGFloat = 32

    private final class Screen {
        let controller: FlyoutController
        let model: TaskbarModel
        let visible: NSRect
        let barTop: CGFloat
        var panel: NSPanel { controller.panel }
        var host: NSView { controller.panel.contentView! }

        @MainActor
        init(width: CGFloat, height: CGFloat, menuBar: CGFloat, barHeight: CGFloat, agenda: CalendarService, today: Date) {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let screen = NSRect(x: -6000, y: -6000, width: width, height: height)
            visible = NSRect(x: screen.minX, y: screen.minY, width: width, height: height - menuBar)
            barTop = screen.minY + barHeight
            model = TaskbarModel(store: ConfigStore.shared, run: ModuleCancellation())
            controller = FlyoutController(model: model) { _, _, _ in }
            var calendar = Calendar(identifier: .gregorian)
            calendar.locale = .current; calendar.timeZone = .current; calendar.firstWeekday = 2
            controller.fm.clockAgenda = agenda
            controller.fm.clockCalendar = calendar
            controller.fm.clockToday = today
            controller.preparePresentation(kind: trayClock, barTop: barTop, centerX: screen.midX,
                                           screenFrame: screen, visibleFrame: visible)
            controller.panel.orderFrontRegardless()
            settle(0.3)
        }

        @MainActor
        func settle(_ seconds: Double = 0.25) {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
            host.layoutSubtreeIfNeeded()
        }
        private func all(_ node: NSObject) -> [NSObject] {
            let children = node.responds(to: NSSelectorFromString("accessibilityChildren"))
                ? (node.value(forKey: "accessibilityChildren") as? [NSObject]) ?? [] : []
            return [node] + children.flatMap(all)
        }
        @MainActor
        func element(_ id: String) -> NSObject? {
            all(host).first { $0.responds(to: NSSelectorFromString("accessibilityIdentifier"))
                && $0.value(forKey: "accessibilityIdentifier") as? String == id }
        }
        @MainActor
        func frame(_ id: String) -> CGRect {
            guard let value = element(id)?.value(forKey: "accessibilityFrame") as? NSValue else {
                XCTFail("No element \(id)"); return .zero
            }
            return value.rectValue
        }
        @MainActor
        func click(_ point: CGPoint) {
            let location = panel.convertPoint(fromScreen: point)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                panel.sendEvent(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: 1)!)
            }
            settle(0.12)
        }
        @MainActor
        func save(to url: URL, dark: Bool) throws {
            panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            settle(0.3)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
        }
        @MainActor
        func close() { controller.stop(); model.teardown() }
    }

    private func events(_ count: Int) -> [UpcomingEvent] {
        (0..<count).map { index in
            let start = Date().addingTimeInterval(TimeInterval(3_600 + index * 7_200))
            return UpcomingEvent(id: "event\(index)", eventIdentifier: "\(index)", title: "Meeting \(index + 1)",
                                 start: start, end: start.addingTimeInterval(1_800), location: index % 2 == 0 ? "Room 4" : "")
        }
    }
    private var states: [(name: String, make: () -> CalendarService)] {
        [("no events", { CalendarService(preview: true, permission: .granted) }),
         ("many events", { CalendarService(preview: true, permission: .granted, events: self.events(30)) }),
         ("loading", { CalendarService(preview: true, permission: .notRequested, loading: true) }),
         ("denied", { CalendarService(preview: true, permission: .denied) })]
    }
    private var february: Date {
        Calendar(identifier: .gregorian).date(from: DateComponents(year: 2027, month: 2, day: 15, hour: 12))!
    }

    override func setUpWithError() throws {
        try XCTSkipUnless(ConfigStore.shared.config.calendarEnabled, "Upcoming events are turned off in this Mac's config")
    }

    func testThePanelFitsTheScreenAndNeverMoves() {
        for size in screens {
            // 48 is the default bar; 64, the tallest, leaves the shortest screen too little even for the compact panel.
            for barHeight: CGFloat in size.height == 600 ? [48, 64] : [48] {
                var height: CGFloat?, arrows: [CGRect]?
                for state in states {
                    let screen = Screen(width: size.width, height: size.height, menuBar: menuBar, barHeight: barHeight,
                                        agenda: state.make(), today: february)
                    defer { screen.close() }
                    let previous = screen.frame("calendar.previous"), next = screen.frame("calendar.next")
                    let back = CGPoint(x: previous.midX, y: previous.midY), forward = CGPoint(x: next.midX, y: next.midY)
                    // February 2027 has 4 weeks, January 5, May 6. Every click is at the same spot.
                    for (month, clicks) in [("February", []), ("January", [back]), ("May", [forward, forward, forward, forward])] {
                        clicks.forEach(screen.click)
                        let what = "\(Int(size.width))×\(Int(size.height)), bar \(Int(barHeight)), \(state.name), \(month)"
                        let frame = screen.panel.frame
                        XCTAssertLessThanOrEqual(frame.maxY, screen.visible.maxY, "off the top: \(what)")
                        XCTAssertGreaterThanOrEqual(frame.minY, screen.barTop, "over the bar: \(what)")
                        XCTAssertLessThanOrEqual(screen.host.fittingSize.height, frame.height + 0.5, "content cut off: \(what)")
                        let now = [screen.frame("calendar.previous"), screen.frame("calendar.next")]
                        XCTAssertEqual(frame.height, height ?? frame.height, accuracy: 0.5, "height changed: \(what)")
                        XCTAssertEqual(now, arrows ?? now, "arrows moved: \(what)")
                        XCTAssertEqual(screen.element("calendar.previous")?.value(forKey: "accessibilityLabel") as? String,
                                       calendarText("Previous month", "Mes anterior"), what)
                        XCTAssertEqual(screen.element("calendar.next")?.value(forKey: "accessibilityLabel") as? String,
                                       calendarText("Next month", "Mes siguiente"), what)
                        for id in ["calendar.month", "calendar.previous", "calendar.next"] {
                            XCTAssertTrue(screen.visible.contains(screen.frame(id)), "\(id) off screen: \(what)")
                        }
                        height = height ?? frame.height
                        arrows = arrows ?? now
                        if frame.maxY > screen.visible.maxY || frame.height != height || now != arrows { return }
                    }
                }
            }
        }
    }

    func testShortScreenSnapshots() throws {
        guard let folder = ProcessInfo.processInfo.environment["CAL_SNAPSHOTS"], !folder.isEmpty else { return }
        let out = URL(fileURLWithPath: folder, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for (screenName, width, height, barHeight) in [("1728x1117", 1728, 1117, 48), ("1147x716", 1147, 716, 48), ("1024x665", 1024, 665, 48),
                                                       ("1024x640", 1024, 640, 48), ("960x600", 960, 600, 48), ("960x600-bar64", 960, 600, 64)] as [(String, CGFloat, CGFloat, CGFloat)] {
            for state in states where state.name == "many events" || state.name == "denied" {
                for dark in [false, true] {
                    let screen = Screen(width: width, height: height, menuBar: menuBar, barHeight: barHeight,
                                        agenda: state.make(), today: february)
                    defer { screen.close() }
                    let name = "screen\(screenName)-\(state.name.replacingOccurrences(of: " ", with: "-"))-\(dark ? "dark" : "light")"
                    try screen.save(to: out.appendingPathComponent(name + ".png"), dark: dark)
                }
            }
        }
    }
}
