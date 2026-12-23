import XCTest
@testable import Cala

final class JoinCandidateTests: XCTestCase {
    func testDisplayedMeetingWinsUntilItIsIneligible() {
        let now = Date(timeIntervalSince1970: 1_000)
        let link = URL(string: "https://example.com")!
        var first = UpcomingEvent(id: "A", eventIdentifier: "1", title: "A",
                                  start: now.addingTimeInterval(-240), end: now.addingTimeInterval(1_800), joinURL: link)
        let second = UpcomingEvent(id: "B", eventIdentifier: "2", title: "B",
                                   start: now.addingTimeInterval(250), end: now.addingTimeInterval(1_800), joinURL: link)
        let click = now.addingTimeInterval(10)
        XCTAssertEqual(CalendarLogic.joinCandidate([first, second], now: now, dismissed: [])?.id, "A")
        XCTAssertEqual(CalendarLogic.joinCandidate([first, second], now: click, dismissed: [])?.id, "B")
        XCTAssertEqual(CalendarLogic.joinCandidate([first, second], now: click, dismissed: [], preferredID: "A")?.id, "A")
        XCTAssertEqual(CalendarLogic.joinCandidate([first, second], now: click, dismissed: ["A"], preferredID: "A")?.id, "B")
        first.end = click
        XCTAssertEqual(CalendarLogic.joinCandidate([first, second], now: click, dismissed: [], preferredID: "A")?.id, "B")
    }
}
