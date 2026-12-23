import Foundation

func expect(_ name: String, _ condition: Bool) {
    guard condition else {
        print("FAIL \(name)\n  events: \(Journal.shared.events)\n  alerts: \(Script.alerts.map { $0.messageText + " / " + $0.informativeText })")
        exit(1)
    }
}

/// Runs the app's uninstaller until it quits, or for a moment when it is expected to stop before.
func uninstall(answers: [NSAlert.Response], failing: Set<String> = [], helper: Bool = false, quits: Bool) {
    Journal.shared.reset()
    Script.answers = answers
    Script.failing = failing
    Script.helperInstalled = helper
    Script.alerts = []
    Uninstaller.confirmAndRun(store: ConfigStore())
    let end = Date(timeIntervalSinceNow: quits ? 5 : 0.3)
    while Date() < end, !Journal.shared.events.contains("quit") { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
    expect("no uninstall alert holds the main queue", Script.held.isEmpty)
    expect("one alert at a time", !Script.stacked)
    expect(quits ? "the uninstall finishes" : "the uninstall stops", Journal.shared.events.contains("quit") == quits)
}

let services: Set<String> = ["Mail", "Google Tasks", "Vercel", "Sentry"]
let files: Set<String> = ["disableSaving", "preferences", "remove", "trash", "cleanup"]
var events: [String] { Journal.shared.events }

CFRunLoopAddCommonMode(CFRunLoopGetMain(), CFRunLoopMode(Script.modal.rawValue as CFString))
// As in the app, something keeps waking the run loop.
RunLoop.main.add(Timer(timeInterval: 0.01, repeats: true) { _ in }, forMode: .common)

func wait(_ done: () -> Bool) {
    let end = Date(timeIntervalSinceNow: 5)
    while Date() < end, !done() { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
}

// The offer arrives in a main-queue block, as in CrashReporter.checkAtLaunch.
for (answer, opens) in [(NSAlert.Response.alertFirstButtonReturn, true), (.alertSecondButtonReturn, false)] {
    Journal.shared.reset()
    Script.answers = [answer]
    DispatchQueue.main.async { CrashReporter.offerForCheck(.init()) }
    wait { events.contains("alert") && Script.open == 0 }
    expect("the crash offer does not hold the main queue", Script.held.isEmpty)
    expect("the answer to the crash offer is kept", events == (opens ? ["alert", "report"] : ["alert"]))
}
print("PASS the crash-report offer leaves the main queue running")

// Work that now keeps running during an alert must not open another one on top of it.
Journal.shared.reset()
Script.answers = [.alertSecondButtonReturn, .alertSecondButtonReturn]
var whileFirst: [String] = []
Script.whileUp = {
    TrashService.count { _, _ in Journal.shared.add("trashCount") }
    CrashReporter.offerForCheck(.init())
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { whileFirst = events }
}
CrashReporter.offerForCheck(.init())
wait { events.count == 3 && Script.open == 0 }
expect("the Trash count and a second offer wait for the open alert", whileFirst == ["alert"])
expect("both arrive once it closes", events.sorted() == ["alert", "alert", "trashCount"])
expect("one alert at a time", !Script.stacked)
print("PASS nothing opens an alert on top of another")

// The Trash grows while an open alert holds back a count that was already read.
Journal.shared.reset()
Script.answers = [.alertSecondButtonReturn]
Script.upFor = 1.5
var counted: Int?
Script.whileUp = {
    TrashService.count { n, _ in counted = n }
    TrashService.queue.sync {}
    Script.trashItems = 5
}
CrashReporter.offerForCheck(.init())
wait { counted != nil }
expect("a Trash count held back by an alert is read again", counted == 5)
Script.upFor = 0.3
print("PASS a Trash count held back by an alert is read again")

uninstall(answers: [.alertFirstButtonReturn], quits: false)
expect("Cancel touches nothing", events == ["alert"])
uninstall(answers: [.alertSecondButtonReturn, .alertFirstButtonReturn], failing: ["loginHelper"], helper: true, quits: false)
expect("Cancel after the login helper failed keeps the sign-ins", events == ["alert", "loginHelper", "alert"])
print("PASS cancelling an uninstall deletes no saved sign-in")

// What run(store:) warns about after the login helper step must not hold the main queue either.
uninstall(answers: [.alertSecondButtonReturn], failing: ["statusLine"], helper: true, quits: false)
expect("the warning after removing the helper", events == ["alert", "loginHelper", "statusLine", "alert"])

// A second click while the helper is being removed, confirmed too.
Journal.shared.reset()
Script.answers = [.alertSecondButtonReturn, .alertSecondButtonReturn]
Script.failing = []
Script.helperInstalled = true
Uninstaller.confirmAndRun(store: ConfigStore())
Script.whileUp = {}
Uninstaller.confirmAndRun(store: ConfigStore())
wait { events.contains("quit") }
RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
expect("two confirmations uninstall once", events.filter { $0 == "statusLine" }.count == 1 && events.filter { $0 == "quit" }.count == 1)
print("PASS a second click does not start another uninstall")

uninstall(answers: [.alertSecondButtonReturn], quits: true)
let deletions = events.indices.filter { services.contains(events[$0]) }
expect("each saved sign-in is deleted once", deletions.count == 4 && Set(deletions.map { events[$0] }) == services)
expect("after everything that can still stop the uninstall",
       ["statusLine", "dock", "login"].allSatisfy { events.firstIndex(of: $0)! < deletions.first! })
expect("before the account files, settings and app go",
       files.allSatisfy { events.firstIndex(of: $0)! > deletions.last! })
expect("the Google access is revoked before quitting", events.firstIndex(of: "revoked")! < events.firstIndex(of: "quit")!)
expect("the Keychain never holds the main thread or one of Swift's", Journal.shared.misplacedCalls.isEmpty)
expect("no warning when all went", Script.alerts.count == 1)
print("PASS a confirmed uninstall deletes the saved sign-ins before the files that list them")

for (step, words) in [("statusLine", "Claude"), ("dock", "Dock"), ("login", "login")] {
    uninstall(answers: [.alertSecondButtonReturn], failing: [step], quits: false)
    expect("\(step) failure deletes nothing", services.union(files).isDisjoint(with: events))
    expect("\(step) failure is explained", Script.alerts.count == 2 && Script.alerts[1].messageText.contains(words)
           && Script.alerts[1].informativeText.hasPrefix("Cala is still installed.") && Script.alerts[1].buttons.isEmpty)
    expect("\(step) failure leaves the usage checks running", (events.last == "usage") == (step != "statusLine"))
}
uninstall(answers: [.alertSecondButtonReturn], quits: true)
print("PASS a failed system restore stops the uninstall with a warning, and it can be retried")

for step in ["dock", "login"] {
    uninstall(answers: [.alertSecondButtonReturn, .alertFirstButtonReturn], failing: [step], quits: false)
    expect("Cancel after \(step) failed again deletes nothing", services.union(files).isDisjoint(with: events))
    expect("the second \(step) failure offers to go on", Script.alerts.last?.buttons == ["Cancel", "Uninstall anyway"]
           && Script.alerts.last?.informativeText.contains("Cala’s settings stay on this Mac") == true)
    uninstall(answers: [.alertSecondButtonReturn, .alertSecondButtonReturn], failing: [step], quits: true)
    expect("going on without \(step) removes the rest", services.union(files).isSubset(of: events))
    expect("what can still restore \(step) stays", Journal.shared.logs.contains { $0.contains("keeping Application Support") })
}
print("PASS a system restore that keeps failing does not keep anyone from uninstalling")

for (language, names) in [("en", "Mail and Sentry"), ("es", "Correo y Sentry")] {
    Script.language = language
    uninstall(answers: [.alertSecondButtonReturn], failing: ["Mail", "Sentry"], quits: true)
    expect("the others are still deleted", services.isSubset(of: Set(events)))
    expect("the warning names what stays", Script.alerts.count == 2 && Script.alerts[1].informativeText.contains(names))
    expect("the warning comes before the files go", events.lastIndex(of: "alert")! < events.firstIndex(of: "disableSaving")!)
    expect("the log has the services and no account", Journal.shared.logs.contains { $0.contains("Sentry") }
           && !Journal.shared.logs.contains { $0.contains("@") })
}
print("PASS a sign-in that cannot be deleted is named and does not stop the uninstall")

let stuck = DispatchSemaphore(value: 0)
let windows = ProcessInfo.processInfo.activeProcessorCount * 2
var kept: [String]?
let began = Date()
Task {
    kept = await UninstallCredentials.remove((0..<windows).map { _ in
        .init(service: "stuck", remove: { try await UninstallCredentials.blocking { stuck.wait() } })
    } + [
        .init(service: "deleted", remove: {}, afterwards: { try? await Task.sleep(for: .seconds(60)) })
    ], limit: .milliseconds(300))
}
while kept == nil, Date().timeIntervalSince(began) < 10 { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
expect("macOS windows left open or a slow network do not hold the uninstall",
       kept == Array(repeating: "stuck", count: windows) && Date().timeIntervalSince(began) < 5)
for _ in 0..<windows { stuck.signal() }
print("PASS deleting the saved sign-ins has a total time limit")
