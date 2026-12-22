import AppKit

struct Config {
    var calendarEnabled = true
    var calendarJoinEnabled = true
    var calendarDays = 7
    var calendarExcludedIDs: [String] = []
}

enum MenuTracking {
    static let isTracking = false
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
    let title: String? = "Fixture meeting"
    let isAllDay = false
    let location: String? = nil
    let notes: String? = nil
    let url = URL(string: "https://meet.google.com/fixture")
}

final class EKEventStore {
    static var status = EKAuthorizationStatus.fullAccess
    static func authorizationStatus(for entity: Entity) -> EKAuthorizationStatus { status }

    func reset() {}
    func requestFullAccessToEvents(_ reply: (Bool, Error?) -> Void) {
        preconditionFailure("A background refresh must never request access")
    }
    func calendars(for entity: Entity) -> [EventCalendar] { [EventCalendar()] }
    func predicateForEvents(withStart start: Date, end: Date, calendars: [EventCalendar]) -> Int { calendars.count }
    func events(matching predicate: Int) -> [Event] { [Event()] }
}

func calendarText(_ english: String, _ spanish: String) -> String { english }

func waitForRefresh(_ service: CalendarService) {
    let deadline = Date().addingTimeInterval(5)
    while service.loading && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    precondition(!service.loading, "Calendar refresh did not finish")
}

let service = CalendarService()
let config = Config()
service.start()
service.backgroundRefresh(config: config)
waitForRefresh(service)
precondition(CalendarLogic.joinCandidate(service.events, now: Date(), dismissed: []) != nil)

EKEventStore.status = .denied
service.backgroundRefresh(config: config)
precondition(service.events.isEmpty && service.calendars.isEmpty, "A denied tick must clear the previous snapshot")
precondition(service.permission == .denied)
waitForRefresh(service)

let unopened = CalendarService(makeStore: { preconditionFailure("A denied idle tick must not create a store") })
unopened.start()
unopened.backgroundRefresh(config: config)
precondition(!unopened.loading)
print("PASS calendar clears a denied snapshot and skips idle denied refreshes")
