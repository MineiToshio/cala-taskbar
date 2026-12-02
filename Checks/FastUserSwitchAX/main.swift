import Foundation

typealias AX = FastUserSwitchAX

var checks = 0
func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError(message) }
    checks += 1
}

func button(_ title: String) -> AX.Labels { AX.Labels(role: "AXButton", title: title) }

func matchID(_ result: AX.Match<Int>) -> Int? {
    switch result {
    case .unique(let id): return id
    case .missing: return nil
    case .ambiguous: return -1
    }
}

func find(_ tree: AX.Tree<Int>, excluded: Set<Int> = [], pressable: Set<Int> = [],
          names: [String] = ["José Trabajo", "jtrabajo"]) -> Int? {
    let ignored = Set(["Ventana de inicio de sesión…", "Users & Groups Settings…"].map(AX.normalized))
    return matchID(AX.accountMatch(tree, names: names, excludedLabels: ignored,
                                   excluded: excluded.contains, supportsPress: pressable.contains))
}

func tree(_ branches: [Int: (AX.Labels, [Int])], roots: [Int] = [0]) -> AX.Tree<Int> {
    AX.walk(roots) { branches[$0, default: (AX.Labels(), [])] }
}

let exact = tree([
    0: (AX.Labels(role: "AXWindow"), [1, 2]), 1: (AX.Labels(role: "AXGroup"), [3]),
    2: (button("José Trabajo (signed in)"), []),
    3: (AX.Labels(role: "AXButton", title: "  JOSE TRABAJO\n", description: "jtrabajo"), [])
])
expect(find(exact) == 3, "exact folded full name, with multiple attributes on one element")
expect(find(exact, excluded: [3]) == nil, "excluded module element is never the account")
expect(find(tree([0: (button("José Trabajo (signed in)"), [])])) == nil, "partial label cannot match")
expect(find(tree([0: (button(""), [])]), names: [" ", ""]) == nil, "blank names cannot match")

let short = tree([0: (AX.Labels(role: "AXRow", attributedDescription: " JTRABAJO "), [])])
expect(find(short, pressable: [0]) == 0, "an explicitly actionable role can match the short name")
expect(find(short) == nil, "a non-actionable row cannot match")
expect(find(tree([0: (AX.Labels(role: "AXButton", description: "Jose Trabajo"), [])])) == 0,
       "plain description can match the full name")
expect(find(tree([0: (AX.Labels(role: "AXButton", title: "jtrabajo", enabled: false), [])])) == nil,
       "a disabled button is skipped")
expect(find(tree([0: (AX.Labels(role: "AXButton", title: "jtrabajo", description: "Ventana de inicio de sesión…"), [])])) == nil,
       "the login window cannot match even when another field matches")
expect(find(tree([0: (button("Users & Groups Settings…"), [])]), names: ["Users & Groups Settings…"]) == nil,
       "settings cannot match even if the account has the same name")

let duplicate = tree([0: (AX.Labels(), [1, 2]), 1: (button("jtrabajo"), []), 2: (button("José Trabajo"), [])])
expect(find(duplicate) == -1, "two different matches are ambiguous")
let shared = tree([0: (AX.Labels(), [1, 2]), 1: (AX.Labels(), [2]), 2: (button("jtrabajo"), [0])], roots: [0, 1])
expect(find(shared) == 2 && shared.visits.count == 3, "shared elements and cycles are visited once")

let depth = AX.walk([0]) { (button($0 >= 8 ? "jtrabajo" : "other"), [$0 + 1]) }
expect(depth.visits.map(\.depth) == Array(0...8), "depth limit is eight")
expect(find(depth) == 8, "depth limit excludes deeper matches")
let wide = AX.walk([0]) { index in (button(index == 1 ? "jtrabajo" : "other"), index == 0 ? Array(1...450) : []) }
expect(wide.visits.count == 400 && !wide.complete, "node limit is four hundred")
expect(find(wide) == nil, "truncation cannot prove uniqueness")

let module = AX.Labels(role: "AXButton", identifier: "controlcenter-user")
let localizedModule = button("  CAMBIO RÁPIDO DE USUARIO ")
let accountRow = AX.Labels(role: "AXButton", identifier: "user-jtrabajo", title: "jtrabajo")
let modules = tree([0: (AX.Labels(), [1, 2, 3]), 1: (localizedModule, []), 2: (accountRow, []), 3: (module, [])])
expect(matchID(AX.moduleMatch(modules, supportsPress: { _ in false })) == 3, "the verified identifier outranks the localized title")
expect(matchID(AX.moduleMatch(tree([1: (localizedModule, []), 2: (accountRow, [])], roots: [1, 2]),
                              supportsPress: { _ in false })) == 1, "the localized title finds the module when the identifier is absent")
expect(matchID(AX.moduleMatch(tree([2: (accountRow, [])], roots: [2]), supportsPress: { _ in false })) == nil,
       "an account identifier containing user is not the module")
expect(matchID(AX.moduleMatch(tree([1: (module, []), 2: (module, [])], roots: [1, 2]),
                              supportsPress: { _ in false })) == -1, "two exact module identifiers are ambiguous")
let actionModule = AX.Labels(role: "AXGroup", identifier: "controlcenter-user")
expect(matchID(AX.moduleMatch(tree([0: (actionModule, [])]), supportsPress: { $0 == 0 })) == 0,
       "a module can be discovered through an explicitly pressable role")
expect(matchID(AX.moduleMatch(tree([0: (actionModule, [])]), supportsPress: { _ in false })) == nil,
       "a non-actionable grouping is not the module")

func listMatch(_ tree: AX.Tree<Int>, names: [String] = ["jtrabajo"]) -> Int? {
    matchID(AX.accountListMatch(tree, names: names, supportsPress: { _ in false }))
}

let marker = AX.Labels(role: "AXMenuItem", title: "Ventana de inicio de sesión…")
let group = AX.Labels(role: "AXGroup")
let window = AX.Labels(role: "AXWindow")
let row = AX.Labels(role: "AXRow")
let siblings = [
    0: (window, [1, 2]), 1: (button("jtrabajo"), []),
    2: (group, [3, 4, 5]), 3: (row, [6]),
    4: (marker, []), 5: (AX.Labels(), []), 6: (accountRow, [])
]
expect(listMatch(tree(siblings, roots: [2])) == 6, "the expanded module qualifies its account row")
expect(listMatch(tree(siblings)) == 6, "a sibling module with the short name is outside the marked container")
expect(listMatch(tree(siblings, roots: [1])) == nil, "a collapsed panel has no account-list marker")
expect(listMatch(tree([0: (window, [1, 2]), 1: (accountRow, []), 2: (group, [3]), 3: (marker, [])])) == nil,
       "a marker in another container never qualifies a candidate")
expect(listMatch(tree(siblings), names: ["Ventana de inicio de sesión…"]) == nil, "the marker is never a target")
expect(listMatch(tree([0: (group, [1, 2]), 1: (accountRow, []), 2: (button("Users & Groups Settings…"), [])])) == 1,
       "the settings label can also identify an expanded account list")

let panelWindows = [0, 7]
let beforeExpansion = Set(panelWindows)
let inPlaceRoots = AX.accountWindowRoots(panelWindows, panel: 0, beforeExpansion: beforeExpansion)
let collapsedPanel = [0: (window, [1, 2]), 1: (button("jtrabajo"), []), 2: (module, [])]
var expandedPanel = collapsedPanel
expandedPanel[0] = (window, [1, 2, 3])
expandedPanel[3] = (group, [4, 5])
expandedPanel[4] = (marker, [])
expandedPanel[5] = (accountRow, [])
expect(listMatch(tree(collapsedPanel, roots: inPlaceRoots + [2])) == nil, "the panel has no list before expansion")
expect(listMatch(tree(expandedPanel, roots: [2])) == nil, "the list is a sibling of the module, outside its subtree")
expect(listMatch(tree(expandedPanel, roots: inPlaceRoots + [2])) == 5,
       "the same window reveals the expanded list without selecting its unrelated module")
expect(AX.accountWindowRoots([0, 7, 8], panel: 0, beforeExpansion: beforeExpansion) == [0, 8],
       "the existing panel and new windows are searched, excluding unrelated pre-existing windows")

let setupStarted = ContinuousClock.now
expect(!AX.hasAccountPressBudget(from: setupStarted, until: setupStarted + .milliseconds(299)),
       "299 ms remaining cannot send the account press")
expect(AX.hasAccountPressBudget(from: setupStarted, until: setupStarted + .milliseconds(300)),
       "300 ms remaining is sufficient to send the account press")
let pressedAt = setupStarted + .milliseconds(1900)
let accepted = AX.AccountPress(started: pressedAt, result: .success)
let uncertain = AX.AccountPress(started: pressedAt, result: .cannotComplete)
expect(accepted == .sent(pressedAt), "accepted press cannot fall back")
expect(uncertain == .sent(pressedAt), "IPC timeout cannot fall back")
expect(AX.AccountPress(started: pressedAt, result: .failure) == .sent(pressedAt),
       "a generic error cannot prove the press was rejected")
expect(AX.AccountPress(started: pressedAt, result: .actionUnsupported) == .rejected(.actionUnsupported),
       "an unsupported action was never delivered")

func verify(_ press: AX.AccountPress, step: Duration, cancelled: Bool = false,
            leavesConsole: (Duration) -> Bool = { _ in false }) -> (AX.ConsoleExit?, Duration) {
    guard case .sent(let started) = press else { return (nil, .zero) }
    var time = pressedAt
    let outcome = AX.pollForConsoleExit(since: started, now: { time }, wait: { time += step },
                                        isCancelled: { cancelled }, onConsole: { !leavesConsole(started.duration(to: time)) })
    return (outcome, pressedAt.duration(to: time))
}

let late = verify(accepted, step: .milliseconds(250), leavesConsole: { $0 >= .milliseconds(2750) })
expect(late.0 == .switched && late.1 == .milliseconds(2750), "time spent opening the panel does not cut verification short")
let unconfirmed = verify(uncertain, step: .milliseconds(250))
expect(unconfirmed.0 == .stillWaiting && unconfirmed.1 == .seconds(3), "an uncertain press gets three seconds from the press")
expect(verify(accepted, step: .seconds(7)).0 == .delayed, "a wake more than six seconds after the press is delayed")
expect(verify(accepted, step: .milliseconds(250), cancelled: true).0 == .cancelled, "verification observes cancellation")
print("PASS fast user switching AX: \(checks) checks")
