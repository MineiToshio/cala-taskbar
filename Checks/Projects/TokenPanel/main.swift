import Foundation

func expect(_ name: String, _ condition: @autoclosure () -> Bool) {
    if condition() { print("PASS \(name)") } else { print("FAIL \(name)"); exit(1) }
}

typealias Panel = ProjectsTokenPanel

func resolve(_ token: ProjectsTokenState?, _ connection: ProjectsConnection,
             test: ProjectsTokenTestRecord? = nil, editing: Bool = false) -> Panel {
    Panel.resolve(token: token, connection: connection, lastTest: test, editing: editing)
}

func expectPanel(_ name: String, _ actual: Panel, _ mode: Panel.Mode, _ status: Panel.Status) {
    expect(name, actual.mode == mode && actual.status == status)
}

expectPanel("token panel: missing token shows the field", resolve(.missing, .disconnected), .entry, .missing)
expectPanel("token panel: re-paste beats a connected tray", resolve(.needsRepaste, .connected), .entry, .repaste)
expectPanel("token panel: stored and connected is a summary", resolve(.stored, .connected), .summary, .connected)
expectPanel("token panel: editing a connected token is the change mode", resolve(.stored, .connected, editing: true), .change, .connected)
expectPanel("token panel: an invalid token needs the field even when editing",
            resolve(.stored, .failed(.invalidToken), editing: true), .entry, .rejected(.invalidToken))
expectPanel("token panel: Sentry without organizations is rejected",
            resolve(.stored, .failed(.sentryNoOrganizations)), .entry, .rejected(.sentryNoOrganizations))
expectPanel("token panel: offline keeps the token and is not verified",
            resolve(.stored, .failed(.offline)), .summary, .unverified(.offline))
expectPanel("token panel: Keychain restart with a saved token", resolve(.stored, .failed(.keychainRestart)),
            .summary, .keychain(.keychainRestart, tokenKnown: true))
expectPanel("token panel: Keychain error with unknown presence claims no token",
            resolve(nil, .failed(.keychain)), .summary, .keychain(.keychain, tokenKnown: false))
expectPanel("token panel: partial connection", resolve(.stored, .partial([ProjectsScope(id: "team", label: "Team"): .accessDenied])), .summary, .partial)
expectPanel("token panel: checking", resolve(.stored, .checking), .summary, .checking)
expectPanel("token panel: stored and disconnected is saved, not checking", resolve(.stored, .disconnected), .summary, .saved)
expectPanel("token panel: no token and disconnected is missing", resolve(nil, .disconnected), .entry, .missing)
expectPanel("token panel: unknown presence and connected is connected", resolve(nil, .connected), .summary, .connected)

let offline = ProjectsTokenTestRecord(result: .passed, against: .failed(.network))
expectPanel("token panel: a passed test against the same connection wins",
            resolve(.stored, .failed(.network), test: offline), .summary, .connected)
expectPanel("token panel: a newer connection beats an older test",
            resolve(.stored, .failed(.invalidToken), test: offline), .entry, .rejected(.invalidToken))
let denied = ProjectsTokenTestRecord(result: .failed(.accessDenied), against: .connected)
expectPanel("token panel: a failed test against the same connection beats connected",
            resolve(.stored, .connected, test: denied), .entry, .rejected(.accessDenied))
expectPanel("token panel: a stale failed test is ignored",
            resolve(.stored, .partial([:]), test: denied), .summary, .partial)
expectPanel("token panel: a failed offline test is not verified",
            resolve(.stored, .connected, test: ProjectsTokenTestRecord(result: .failed(.offline), against: .connected)),
            .summary, .unverified(.offline))
expectPanel("token panel: a test cannot override a missing token",
            resolve(.missing, .connected, test: ProjectsTokenTestRecord(result: .passed, against: .connected)), .entry, .missing)

// A test taken against one publish of the connection goes stale when the same value is published again.
let sameValue = ProjectsTokenTestRecord(result: .failed(.offline), against: .connected, revision: 3)
expectPanel("token panel: a test is current while the connection revision is unchanged",
            Panel.resolve(token: .stored, connection: .connected, lastTest: sameValue, revision: 3, editing: false),
            .summary, .unverified(.offline))
expectPanel("token panel: the same connection value published again makes a failed test stale",
            Panel.resolve(token: .stored, connection: .connected, lastTest: sameValue, revision: 4, editing: false),
            .summary, .connected)
let passedOffline = ProjectsTokenTestRecord(result: .passed, against: .failed(.network), revision: 1)
expectPanel("token panel: a passed test goes stale when the tray publishes the same failure again",
            Panel.resolve(token: .stored, connection: .failed(.network), lastTest: passedOffline, revision: 2, editing: false),
            .summary, .unverified(.network))
expect("token panel: a current record stands for its result, a stale one leaves the connection alone",
       sameValue.connection(over: .connected, revision: 3) == .failed(.offline)
       && sameValue.connection(over: .connected, revision: 4) == .connected
       && sameValue.connection(over: .partial([:]), revision: 3) == .partial([:])
       && passedOffline.connection(over: .failed(.network), revision: 1) == .connected)

// One helper decides what the card treats as a rejected saved token.
expect("token panel: Sentry without organizations counts as a rejection", ProjectsProblem.sentryNoOrganizations.rejectsSavedToken)
expect("token panel: offline and Keychain problems do not reject the token",
       ![ProjectsProblem.offline, .network, .keychain, .keychainRestart].contains(where: \.rejectsSavedToken))
func isRejected(_ status: Panel.Status) -> Bool {
    if case .rejected = status { return true }
    return false
}
for problem in [ProjectsProblem.invalidToken, .accessDenied, .vercelProjectToken, .sentryNoOrganizations, .offline, .network] {
    expect("token panel: rejectsSavedToken matches the rejected status for \(problem)",
           problem.rejectsSavedToken == isRejected(Panel.classify(problem, token: .stored).status))
}

// A success notice is dropped for statuses that say the token fails.
expect("token panel: failing statuses contradict a success notice",
       Panel.classify(.invalidToken, token: .stored).contradictsSuccess
       && Panel.classify(.offline, token: .stored).contradictsSuccess
       && Panel.classify(.keychain, token: .stored).contradictsSuccess
       && resolve(.missing, .disconnected).contradictsSuccess)
expect("token panel: healthy statuses keep a success notice",
       !resolve(.stored, .connected).contradictsSuccess && !resolve(.stored, .partial([:])).contradictsSuccess
       && !resolve(.stored, .checking).contradictsSuccess && !resolve(.stored, .disconnected).contradictsSuccess)

expectPanel("token panel: unreadable token must be pasted again", Panel.classify(.unreadableToken, token: .stored), .entry, .repaste)
expectPanel("token panel: no stored token is missing", Panel.classify(.noStoredToken, token: nil), .entry, .missing)
expectPanel("token panel: a check already running is checking", Panel.classify(.tokenCheckInProgress, token: .stored), .summary, .checking)
expectPanel("token panel: a project token is rejected", Panel.classify(.vercelProjectToken, token: .stored), .entry, .rejected(.vercelProjectToken))
expectPanel("token panel: a rate limit is not verified", Panel.classify(.rateLimited(nil), token: .stored), .summary, .unverified(.rateLimited(nil)))

let five = Panel.scopes(["a", "b", "c", "d", "e"])
expect("token panel: five scopes show three and hide two", five.shown == ["a", "b", "c"] && five.hidden == 2)
let none = Panel.scopes([])
expect("token panel: no scopes", none.shown.isEmpty && none.hidden == 0)
let two = Panel.scopes(["a", "b"])
expect("token panel: two scopes are all shown", two.shown == ["a", "b"] && two.hidden == 0)
print("token panel checks passed")
