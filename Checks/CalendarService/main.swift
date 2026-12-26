import AppKit
import Combine

struct Config {
    var calendarEnabled = true
    var calendarJoinEnabled = true
    var calendarDays = 7
    var calendarExcludedIDs: [String] = []
}

enum MenuTracking {
    static var isTracking = false
    static let didEnd = Notification.Name("fixture.menuEnded")
    static func noteSource(_ source: String) {}
}

extension Notification.Name {
    static let EKEventStoreChanged = Notification.Name("fixture.eventStoreChanged")
}

enum EKAuthorizationStatus { case fullAccess, denied, restricted, writeOnly, notDetermined }
enum Entity { case event }
enum EventStatus { case confirmed, canceled }

struct CalendarSource {
    let sourceIdentifier = "source"
    let title = "Fixture"
}

struct EventCalendar {
    let calendarIdentifier = "calendar"
    let title = "Fixture"
    let source: CalendarSource? = CalendarSource()
    let cgColor: CGColor? = nil
}

struct Event {
    let startDate: Date? = Date().addingTimeInterval(-60)
    let endDate: Date? = Date().addingTimeInterval(600)
    let status = EventStatus.confirmed
    let calendar: EventCalendar? = EventCalendar()
    let eventIdentifier: String? = "meeting"
    let calendarItemIdentifier = "meeting"
    let title: String?
    let isAllDay = false
    let location: String? = nil
    let notes: String? = nil
    let url = URL(string: "https://meet.google.com/fixture")
}

final class EKEventStore {
    static let readStarted = DispatchSemaphore(value: 0)
    static let resumeRead = DispatchSemaphore(value: 0)
    private static let lock = NSLock()
    private static var readCount = 0
    private static var holdNextRead = false
    private static var access = EKAuthorizationStatus.fullAccess
    private static var meetingTitle = "Fixture meeting"
    private static var expectsRequest = false
    private static var requestCount = 0

    static var status: EKAuthorizationStatus {
        get { lock.withLock { access } }
        set { lock.withLock { access = newValue } }
    }
    static func authorizationStatus(for entity: Entity) -> EKAuthorizationStatus {
        precondition(!Thread.isMainThread)
        return status
    }
    static func useMeeting(_ title: String) { lock.withLock { meetingTitle = title } }

    static var reads: Int { lock.withLock { readCount } }
    static var requests: Int { lock.withLock { requestCount } }
    static func holdRead() { lock.withLock { holdNextRead = true } }
    static func expectAccessRequest() { lock.withLock { expectsRequest = true } }

    init() { precondition(!Thread.isMainThread) }
    func reset() { precondition(!Thread.isMainThread) }
    func requestFullAccessToEvents(_ reply: (Bool, Error?) -> Void) {
        precondition(!Thread.isMainThread)
        Self.lock.withLock {
            precondition(Self.expectsRequest, "A background refresh must never request access")
            Self.expectsRequest = false
            Self.requestCount += 1
            Self.access = .fullAccess
        }
        reply(true, nil)
    }
    func calendars(for entity: Entity) -> [EventCalendar] {
        precondition(!Thread.isMainThread)
        return [EventCalendar()]
    }
    func predicateForEvents(withStart start: Date, end: Date, calendars: [EventCalendar]) -> Int { calendars.count }
    func events(matching predicate: Int) -> [Event] {
        precondition(!Thread.isMainThread)
        // The title is taken when the read starts, so a slow read returns what the calendar held then.
        let (held, title) = Self.lock.withLock {
            Self.readCount += 1
            defer { Self.holdNextRead = false }
            return (Self.holdNextRead, Self.meetingTitle)
        }
        if held {
            Self.readStarted.signal()
            precondition(Self.resumeRead.wait(timeout: .now() + 5) == .success)
        }
        return [Event(title: title)]
    }
}

func calendarText(_ english: String, _ spanish: String) -> String { english }

func waitUntil(_ message: String, _ condition: () -> Bool) {
    let deadline = Date().addingTimeInterval(5)
    while !condition() && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    precondition(condition(), message)
}

func waitForRefresh(_ service: CalendarService) {
    waitUntil("Calendar refresh did not finish") { !service.loading }
}

let workspace = NotificationCenter()
let service = CalendarService(workspaceNotifications: workspace)
let config = Config()
service.start()
service.backgroundRefresh(config: config)
waitUntil("First background refresh did not load meetings") { !service.events.isEmpty }
precondition(CalendarLogic.joinCandidate(service.events, now: Date(), dismissed: []) != nil)

EKEventStore.status = .denied
MenuTracking.isTracking = true
service.backgroundRefresh(config: config)
waitUntil("A denied refresh must clear meetings even while a menu is open") { service.permission == .denied }
precondition(service.events.isEmpty && service.calendars.isEmpty, "A denied tick must clear the previous snapshot")
waitForRefresh(service)
MenuTracking.isTracking = false
NotificationCenter.default.post(name: MenuTracking.didEnd, object: nil)
waitForRefresh(service)

let unopened = CalendarService(workspaceNotifications: workspace, makeStore: {
    preconditionFailure("A denied idle tick must not create a store")
})
unopened.start()
unopened.backgroundRefresh(config: config)
waitUntil("The idle refresh did not check authorization") { unopened.permission == .denied }
precondition(!unopened.loading)
unopened.stop()
print("PASS calendar clears a denied snapshot and skips idle denied refreshes")

func queueRefreshBurst() {
    EKEventStore.holdRead()
    service.refreshWithoutRequest(config: config)
    precondition(EKEventStore.readStarted.wait(timeout: .now() + 5) == .success)
    for _ in 0..<10 { service.refresh() }
}

EKEventStore.status = .fullAccess
service.refreshWithoutRequest(config: config)
waitForRefresh(service)
let shownMeeting = service.events.first?.id
precondition(shownMeeting != nil)
queueRefreshBurst()
precondition(service.loading)
precondition(service.events.first?.id == shownMeeting, "In-flight refreshes should keep the granted snapshot visible")
let beforeBurstDrains = EKEventStore.reads
EKEventStore.resumeRead.signal()
waitForRefresh(service)
precondition(EKEventStore.reads == beforeBurstDrains + 1, "Only the newest queued refresh should read events")

queueRefreshBurst()
service.stop()
let beforeRestart = EKEventStore.reads
service.start()
service.backgroundRefresh(config: config)
EKEventStore.resumeRead.signal()
waitUntil("The restarted tray did not reload meetings") { !service.events.isEmpty }
precondition(EKEventStore.reads == beforeRestart + 1, "Only the new tray run should read events after stop")
print("PASS calendar skips superseded and stopped refreshes")

for (notification, title) in [(NSWorkspace.didWakeNotification, "After wake"),
                              (NSWorkspace.sessionDidBecomeActiveNotification, "After returning to the session"),
                              (.EKEventStoreChanged, "After a Calendar account update")] {
    EKEventStore.holdRead()
    EKEventStore.useMeeting(title)
    let previous = service.events.first?.title
    let center = notification == .EKEventStoreChanged ? NotificationCenter.default : workspace
    center.post(name: notification, object: nil)
    precondition(EKEventStore.readStarted.wait(timeout: .now() + 5) == .success)
    precondition(service.events.first?.title == previous && service.permission == .granted)
    EKEventStore.resumeRead.signal()
    waitUntil("Calendar did not refresh after \(notification)") { service.events.first?.title == title }
}
EKEventStore.holdRead()
service.backgroundRefresh(config: config)
precondition(EKEventStore.readStarted.wait(timeout: .now() + 5) == .success)
EKEventStore.status = .denied
EKEventStore.resumeRead.signal()
waitUntil("A read that started with access must honor revocation before publication") {
    service.permission == .denied && service.events.isEmpty && service.calendars.isEmpty
}
service.stop()
workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
precondition(service.events.isEmpty && !service.loading)
print("PASS calendar preserves granted meetings and refreshes after wake, session return and account changes")

service.start()
EKEventStore.status = .fullAccess
EKEventStore.holdRead()
service.refreshWithoutRequest(config: config)
precondition(EKEventStore.readStarted.wait(timeout: .now() + 5) == .success)
EKEventStore.expectAccessRequest()
EKEventStore.status = .notDetermined
service.open(config: config)
service.refresh()
EKEventStore.resumeRead.signal()
waitUntil("A superseding refresh erased the explicit permission request") {
    EKEventStore.requests == 1 && service.permission == .granted && !service.events.isEmpty
}
service.stop()
print("PASS calendar honors an explicit permission request queued before an automatic refresh")

service.start()
EKEventStore.useMeeting("Before the slow read")
service.refreshWithoutRequest(config: config)
waitUntil("The service did not reload") { service.events.first?.title == "Before the slow read" }
var published: [String] = []
let watching = service.$events.sink { published.append(contentsOf: $0.map(\.title)) }
EKEventStore.useMeeting("Slow and outdated")
EKEventStore.holdRead()
service.refreshWithoutRequest(config: config)
precondition(EKEventStore.readStarted.wait(timeout: .now() + 5) == .success)
EKEventStore.useMeeting("Newest")
let asked = Date()
for _ in 0..<20 { service.open(config: config) }
precondition(Date().timeIntervalSince(asked) < 1, "Asking for events must not wait for a read in progress")
precondition(service.events.first?.title == "Before the slow read", "The last events stay while a read is slow")
EKEventStore.resumeRead.signal()
waitUntil("The newest events did not arrive") { service.events.first?.title == "Newest" }
precondition(!published.contains("Slow and outdated"), "A superseded slow read must never be published")
watching.cancel()
service.stop()
print("PASS calendar never waits for a slow read and never publishes a superseded one")
