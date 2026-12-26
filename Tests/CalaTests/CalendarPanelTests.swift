import XCTest
import SwiftUI
@testable import Cala

/// The clock panel's month view, driven with real clicks in an off-screen window. The panel is anchored at its bottom
/// edge (FlyoutController), so the harness bottom-aligns it: a height change moves the arrows here as it does on screen.
/// Set CAL_SNAPSHOTS to a folder to also write PNGs.
@MainActor
final class CalendarPanelTests: XCTestCase {
    private typealias Node = NSObject

    private final class Panel {
        let host: NSHostingView<AnyView>
        let window: NSWindow
        private final class Box { var height: CGFloat = 0 }
        private let box = Box()
        var agenda: CalendarService
        let calendar: Calendar
        let today: Date
        let room: CGFloat
        var height: CGFloat { box.height }

        @MainActor
        init(agenda: CalendarService, calendar: Calendar = .current, today: Date = Date(), room: CGFloat = 900) {
            _ = NSApplication.shared
            // SwiftUI only builds its accessibility tree once a client asks for it.
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            self.agenda = agenda; self.calendar = calendar; self.today = today; self.room = room
            host = NSHostingView(rootView: AnyView(EmptyView()))
            host.sizingOptions = []
            window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 344, height: 900), styleMask: [.borderless],
                              backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFrontRegardless()
            show(agenda)
        }

        /// Replaces the events while the panel stays open, as a finished load does. The chosen month is view state.
        @MainActor
        func show(_ agenda: CalendarService) {
            self.agenda = agenda
            let box = box
            host.rootView = AnyView(CalendarPane(store: ConfigStore.shared, agenda: agenda, room: room,
                                                 cal: calendar, today: today)
                .frame(width: 344).fixedSize()
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { box.height = $0 }
                .frame(width: 344, height: 900, alignment: .bottom))
            settle(0.15)
        }

        @MainActor
        func settle(_ seconds: Double = 0.03) {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
            host.layoutSubtreeIfNeeded()
        }

        private func all(_ node: Node) -> [Node] {
            let children = node.responds(to: NSSelectorFromString("accessibilityChildren"))
                ? (node.value(forKey: "accessibilityChildren") as? [Node]) ?? [] : []
            return [node] + children.flatMap(all)
        }
        private func string(_ node: Node, _ key: String) -> String? {
            node.responds(to: NSSelectorFromString(key)) ? node.value(forKey: key) as? String : nil
        }
        @MainActor
        func element(_ id: String) -> NSObject? { all(host).first { string($0, "accessibilityIdentifier") == id } }
        @MainActor
        func frame(_ id: String) -> CGRect {
            guard let node = element(id), let value = node.value(forKey: "accessibilityFrame") as? NSValue else {
                XCTFail("No element \(id)"); return .zero
            }
            return value.rectValue
        }
        @MainActor
        var month: String {
            guard let node = element("calendar.month") else { XCTFail("No month title"); return "" }
            return (string(node, "accessibilityValue") ?? string(node, "accessibilityLabel") ?? "").lowercased()
        }
        func title(offset: Int) -> String {
            calendar.date(byAdding: .month, value: offset, to: today)!
                .formatted(.dateTime.month(.wide).year()).lowercased()
        }

        /// A press and release at a screen point, without waiting for anything in between.
        @MainActor
        func click(_ point: CGPoint, count: Int = 1) {
            let location = window.convertPoint(fromScreen: point)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: count, pressure: 1)!)
            }
        }
        @MainActor
        func press(_ id: String) {
            let frame = frame(id)
            click(CGPoint(x: frame.midX, y: frame.midY))
            settle()
        }
        @MainActor
        func close() { window.contentView = nil; window.close() }
    }

    private func gregorian(firstWeekday: Int) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = .current
        calendar.timeZone = .current
        calendar.firstWeekday = firstWeekday
        return calendar
    }
    private func day(_ year: Int, _ month: Int) -> Date {
        gregorian(firstWeekday: 1).date(from: DateComponents(year: year, month: month, day: 15, hour: 12))!
    }
    private func weeks(_ calendar: Calendar, _ date: Date) -> Int {
        calendar.range(of: .weekOfMonth, in: .month, for: date)!.count
    }

    private func events(_ count: Int) -> [UpcomingEvent] {
        let now = Date()
        return (0..<count).map { index in
            let start = now.addingTimeInterval(TimeInterval(3_600 + index * 7_200))
            return UpcomingEvent(id: "event\(index)", eventIdentifier: "\(index)",
                                 title: index == 1 ? "A meeting with a title long enough to be cut off at the edge" : "Meeting \(index + 1)",
                                 start: start, end: start.addingTimeInterval(1_800),
                                 location: index % 2 == 0 ? "Room 4" : "",
                                 joinURL: index % 3 == 0 ? URL(string: "https://meet.google.com/abc") : nil)
        }
    }
    private func agenda(_ permission: CalendarPermission = .granted, events count: Int = 0, loading: Bool = false) -> CalendarService {
        CalendarService(preview: true, permission: permission, events: events(count), loading: loading)
    }
    private var states: [(name: String, agenda: CalendarService)] {
        [("no events", agenda()), ("one event", agenda(events: 1)), ("many events", agenda(events: 30)),
         ("loading", agenda(events: 0, loading: true)), ("first load", agenda(.notRequested, loading: true)),
         ("not requested", agenda(.notRequested)), ("requesting", agenda(.requesting, loading: true)),
         ("denied", agenda(.denied)), ("restricted", agenda(.restricted)), ("write only", agenda(.writeOnly))]
    }

    override func setUpWithError() throws {
        try XCTSkipUnless(ConfigStore.shared.config.calendarEnabled, "Upcoming events are turned off in this Mac's config")
    }

    func testTheWholeArrowButtonChangesTheMonth() {
        let panel = Panel(agenda: agenda())
        defer { panel.close() }
        var offset = 0
        // The buttons are 26 × 22; the chevron drawn inside is about 10 × 6.
        for point in [CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 8), CGPoint(x: 0, y: -8), CGPoint(x: 10, y: 0), CGPoint(x: -10, y: 7)] {
            for (id, step) in [("calendar.previous", -1), ("calendar.previous", -1), ("calendar.next", 1)] {
                let frame = panel.frame(id)
                panel.click(CGPoint(x: frame.midX + point.x, y: frame.midY + point.y))
                panel.settle()
                offset += step
                XCTAssertEqual(panel.month, panel.title(offset: offset), "\(id) at \(point) from its center")
                offset = (-60...60).first { panel.title(offset: $0) == panel.month } ?? offset
            }
        }
    }

    /// The pointer stays where it is while the clicks come in, as it does when someone pages through months.
    func testRapidClicksFromOneSpotAreNeverLost() {
        for state in [agenda(events: 0, loading: true), agenda(events: 3)] {
            let panel = Panel(agenda: state)
            defer { panel.close() }
            let previous = panel.frame("calendar.previous"), next = panel.frame("calendar.next")
            let back = CGPoint(x: previous.midX, y: previous.midY), forward = CGPoint(x: next.midX, y: next.midY)
            var offset = 0
            for (point, step, times) in [(back, -1, 14), (forward, 1, 5), (back, -1, 3), (forward, 1, 12)] {
                for click in 1...times {
                    panel.click(point, count: click)
                    offset += step
                    panel.settle(0.01)
                    XCTAssertEqual(panel.month, panel.title(offset: offset), "click \(click) of a burst of \(times)")
                    if panel.month != panel.title(offset: offset) { return }
                }
            }
            // Clicks queued faster than the panel redraws.
            for click in 1...8 { panel.click(back, count: click) }
            panel.settle(0.1)
            XCTAssertEqual(panel.month, panel.title(offset: offset - 8), "8 clicks with no redraw in between")
        }
    }

    func testHeightAndArrowsNeverMove() {
        for (firstWeekday, february) in [(1, 2026), (2, 2027)] {
            let calendar = gregorian(firstWeekday: firstWeekday)
            XCTAssertEqual(weeks(calendar, day(february, 2)), 4, "February \(february) must be a 4-week month here")
            var reference: (height: CGFloat, previous: CGRect, next: CGRect)?
            var seen = Set<Int>()
            for state in states {
                let panel = Panel(agenda: state.agenda, calendar: calendar, today: day(february, 2))
                defer { panel.close() }
                var offset = 0
                for target in [0, -1, -3, 0, 3, 6] {
                    while offset != target {
                        panel.press(target < offset ? "calendar.previous" : "calendar.next")
                        offset += target < offset ? -1 : 1
                    }
                    seen.insert(weeks(calendar, calendar.date(byAdding: .month, value: offset, to: panel.today)!))
                    let now = (height: panel.height, previous: panel.frame("calendar.previous"), next: panel.frame("calendar.next"))
                    let first = reference ?? now
                    reference = first
                    let what = "first weekday \(firstWeekday), \(state.name), \(panel.title(offset: offset))"
                    XCTAssertEqual(now.height, first.height, accuracy: 0.5, "height: \(what)")
                    XCTAssertEqual(now.previous, first.previous, "previous arrow: \(what)")
                    XCTAssertEqual(now.next, first.next, "next arrow: \(what)")
                    if abs(now.height - first.height) > 0.5 || now.previous != first.previous { return }
                }
            }
            XCTAssertEqual(seen, [4, 5, 6])
        }
    }

    func testEventsThatArriveLateChangeNeitherTheMonthNorTheLayout() {
        let panel = Panel(agenda: agenda(.notRequested, loading: true))
        defer { panel.close() }
        for _ in 0..<3 { panel.press("calendar.previous") }
        let month = panel.month, height = panel.height, arrow = panel.frame("calendar.previous")
        XCTAssertEqual(month, panel.title(offset: -3))
        for late in [agenda(events: 30), agenda(), agenda(.denied)] {
            panel.show(late)
            XCTAssertEqual(panel.month, month)
            XCTAssertEqual(panel.height, height, accuracy: 0.5)
            XCTAssertEqual(panel.frame("calendar.previous"), arrow)
        }
    }

    func testHiddenEventsAreAnnouncedUntilTheEndOfTheList() throws {
        let few = Panel(agenda: agenda(events: 1))
        defer { few.close() }
        XCTAssertNil(few.element("calendar.more"))

        let many = Panel(agenda: agenda(events: 30))
        defer { many.close() }
        XCTAssertNotNil(many.element("calendar.more"))
        let scroll = try XCTUnwrap(Self.scrollView(in: many.host), "The events must scroll inside their area")
        // The list measures rows as it reaches them, so go to the end twice.
        for _ in 0..<3 {
            let document = try XCTUnwrap(scroll.documentView)
            let end = document.isFlipped ? max(0, document.frame.height - scroll.contentView.bounds.height) : 0
            scroll.contentView.scroll(to: CGPoint(x: 0, y: end))
            scroll.reflectScrolledClipView(scroll.contentView)
            many.settle(0.1)
        }
        XCTAssertNil(many.element("calendar.more"), "No cue once the last event is in view")
    }

    private static func scrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        return view.subviews.lazy.compactMap(scrollView).first
    }

    func testSnapshots() throws {
        guard let folder = ProcessInfo.processInfo.environment["CAL_SNAPSHOTS"], !folder.isEmpty else { return }
        let out = URL(fileURLWithPath: folder, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let previousLanguage = appLanguageOverride
        defer { appLanguageOverride = previousLanguage }
        // Large screens; CalendarPanelScreenTests draws the short ones.
        let cases: [(name: String, year: Int, month: Int, state: CalendarService, room: CGFloat, language: String)] = [
            ("4weeks-empty", 2027, 2, agenda(), 852, "es"),
            ("5weeks-one-event", 2027, 1, agenda(events: 1), 852, "es"),
            ("6weeks-many-events", 2027, 5, agenda(events: 30), 852, "es"),
            ("5weeks-loading", 2027, 3, agenda(.notRequested, loading: true), 852, "es"),
            ("4weeks-many-events-en", 2027, 2, agenda(events: 30), 852, "en"),
            ("6weeks-denied", 2027, 5, agenda(.denied), 852, "es"),
        ]
        for item in cases {
            for dark in [false, true] {
                appLanguageOverride = item.language
                let view = CalendarPane(store: ConfigStore.shared, agenda: item.state, room: item.room,
                                        cal: gregorian(firstWeekday: 2), today: day(item.year, item.month))
                    .frame(width: 344).padding(18).flyoutControls().themedPopup().fixedSize()
                    .environment(\.colorScheme, dark ? .dark : .light)
                let host = NSHostingView(rootView: view)
                host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 380, height: 900), styleMask: [.borderless],
                                      backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.appearance = host.appearance
                window.contentView = host
                window.orderFrontRegardless()
                for _ in 0..<3 {
                    host.layoutSubtreeIfNeeded()
                    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
                    window.setContentSize(host.fittingSize)
                }
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: out.appendingPathComponent("\(item.name)-\(dark ? "dark" : "light").png"))
                window.contentView = nil
                window.close()
            }
        }
    }
}
