import Foundation

// Stands in for everything the uninstaller touches. scripts/check-lifecycle.sh compiles the app's own `Uninstaller`,
// crash-report offer and Trash count against these types, without AppKit or the Keychain: each one hides the real type
// of the same name.

final class Journal: @unchecked Sendable {
    static let shared = Journal()
    private let lock = NSLock()
    private var recorded: [String] = [], lines: [String] = [], misplaced: [String] = []
    var events: [String] { lock.withLock { recorded } }
    var logs: [String] { lock.withLock { lines } }
    /// Keychain calls that held the main thread or one of Swift's own.
    var misplacedCalls: [String] { lock.withLock { misplaced } }
    func add(_ event: String) { lock.withLock { recorded.append(event) } }
    func addLog(_ line: String) { lock.withLock { lines.append(line) } }
    func addKeychainCall(_ event: String) {
        let wrong = Thread.isMainThread || withUnsafeCurrentTask { $0 != nil }
        lock.withLock { recorded.append(event); if wrong { misplaced.append(event) } }
    }
    func reset() { lock.withLock { recorded = []; lines = []; misplaced = [] } }
}

struct Failure: LocalizedError { var errorDescription: String? { "person@example.com" } }

/// What fails in the current scenario, and the buttons pressed in order.
enum Script {
    nonisolated(unsafe) static var failing: Set<String> = []
    nonisolated(unsafe) static var answers: [NSAlert.Response] = []
    nonisolated(unsafe) static var alerts: [NSAlert] = []
    nonisolated(unsafe) static var helperInstalled = false
    nonisolated(unsafe) static var language = "en"
    /// Titles of the alerts during which work queued on the main queue did not run.
    nonisolated(unsafe) static var held: [String] = []
    nonisolated(unsafe) static var open = 0
    /// An alert opened while another was still up.
    nonisolated(unsafe) static var stacked = false
    /// Runs while the next alert is up, which then stays up long enough for what it starts to arrive.
    nonisolated(unsafe) static var whileUp: (() -> Void)?
    nonisolated(unsafe) static var upFor = 0.3
    nonisolated(unsafe) static var trashItems: Int32 = 2
    /// AppKit's modal mode is one of the common modes, so the main queue can run in it.
    static let modal = RunLoop.Mode("NSModalPanelRunLoopMode")
    static func step(_ name: String) throws {
        Journal.shared.add(name)
        if failing.contains(name) { throw Failure() }
    }
    static func keychain(_ name: String) throws {
        Journal.shared.addKeychainCall(name)
        if failing.contains(name) { throw Failure() }
    }
}

func log(_ line: String) { Journal.shared.addLog(line) }
func tx(_ en: String, _ es: String) -> String { Script.language == "es" ? es : en }

final class NSAlert {
    enum Style { case warning, informational }
    enum Response { case alertFirstButtonReturn, alertSecondButtonReturn }
    final class Button { var hasDestructiveAction = false }
    var alertStyle = Style.warning
    var messageText = "", informativeText = ""
    var buttons: [String] = []
    @discardableResult func addButton(withTitle title: String) -> Button { buttons.append(title); return Button() }
    @discardableResult func runModal() -> Response {
        Script.alerts.append(self)
        Journal.shared.add("alert")
        stayUp()
        return Script.answers.isEmpty ? .alertFirstButtonReturn : Script.answers.removeFirst()
    }
}

extension NSAlert {
    /// Like a real one: a nested run loop in the modal mode. A main-queue block already being run cannot be re-entered,
    /// so an alert opened from one holds everything queued there.
    fileprivate func stayUp() {
        Script.open += 1
        defer { Script.open -= 1 }
        if Script.open > 1 { Script.stacked = true }
        var flowed = false
        DispatchQueue.main.async { flowed = true }
        let other = Script.whileUp
        Script.whileUp = nil
        other?()
        let shown = Date(timeIntervalSinceNow: other == nil ? 0 : Script.upFor), limit = Date(timeIntervalSinceNow: 1)
        while Date() < shown || (!flowed && Date() < limit) { _ = RunLoop.main.run(mode: Script.modal, before: limit) }
        if !flowed { Script.held.append(messageText) }
    }
}

enum CrashReporter { struct Crash {} }
final class FeedbackWindowController {
    nonisolated(unsafe) static let shared = FeedbackWindowController()
    func show(crash: CrashReporter.Crash) { Journal.shared.add("report") }
}
struct FakeDescriptor { let int32Value = Script.trashItems }
enum TrashService {
    static let queue = DispatchQueue(label: "check.trash")
    static let notAuthorized = -1743
    static func run(_ source: String) -> (value: FakeDescriptor?, errorNumber: Int?) { (FakeDescriptor(), nil) }
}

final class FakeApp {
    func activate(ignoringOtherApps: Bool) {}
    func terminate(_ sender: Any?) { Journal.shared.add("quit") }
}
nonisolated(unsafe) let NSApp = FakeApp()

struct FakeConfig { var relaunchOnCrash = true, menuBarBackupSaved = false, menuBarIconBackupV2: [String: String] = [:] }
final class ConfigStore {
    var config = FakeConfig()
    func disableSaving() { Journal.shared.add("disableSaving") }
}

enum LoginFocusHelper {
    enum Action { case remove }
    static var hasInstalledFiles: Bool { Script.helperInstalled }
    static func manage(_ action: Action) -> Bool { (try? Script.step("loginHelper")) != nil }
}
final class UsageService {
    nonisolated(unsafe) static let shared = UsageService()
    func removeStatusLineNow(config: FakeConfig) throws { try Script.step("statusLine") }
    func start(store: ConfigStore, visible: Bool) { Journal.shared.add("usage") }
}
enum DockControl { static func restoreForUninstall(_ store: ConfigStore) -> Bool { (try? Script.step("dock")) != nil } }
enum MenuBarControl {
    static func setHidden(_ on: Bool, _ store: ConfigStore) { Journal.shared.add("menuBar") }
    static func onBarStop(_ store: ConfigStore) {}
}
enum MenuBarIcons { static func restoreForTrayStop(_ store: ConfigStore) {} }
final class ModuleRegistry {
    enum Module { case bar }
    enum Service { case usage }
    struct Tray { func isServiceRunning(_ service: Service) -> Bool { true } }
    nonisolated(unsafe) static let shared = ModuleRegistry()
    let tray = Tray()
    func isRunning(_ module: Module) -> Bool { true }
}
enum LoginItem {
    static func set(_ on: Bool) -> Bool { (try? Script.step("login")) != nil }
    static func removeLegacyAgents() { Journal.shared.add("legacyAgents") }
}
enum Watchdog {
    static func cleanExit() { Journal.shared.add("watchdog") }
    static func sync(_ store: ConfigStore) {}
}

@MainActor final class MailService {
    static let shared = MailService()
    func credentialRemovalForUninstall() -> @Sendable () throws -> Void { { try Script.keychain("Mail") } }
}
@MainActor final class TasksService {
    static let shared = TasksService()
    func disconnectForUninstall() async throws { try Script.step("Google Tasks") }
    func finishRevocation() async { Journal.shared.add("revoked") }
}
enum ProjectsProvider: String, CaseIterable, Sendable { case vercel = "Vercel", sentry = "Sentry"; var name: String { rawValue } }
final class ProjectsTokenStore: Sendable {
    static let shared = ProjectsTokenStore()
    func removeForUninstall(_ provider: ProjectsProvider) throws { try Script.keychain(provider.name) }
}

let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
enum AppLocation { static let bundleURL = root.appendingPathComponent("Cala.app") }
enum AppPaths {
    static let supportDirectory = root.appendingPathComponent("Support/Cala")
    static let legacySupportDirectory = root.appendingPathComponent("Support/MacTaskbar")
}
final class Bundle {
    nonisolated(unsafe) static let main = Bundle()
    let bundleIdentifier: String? = "local.cala"
}
final class UserDefaults {
    nonisolated(unsafe) static let standard = UserDefaults()
    func removePersistentDomain(forName: String) { Journal.shared.add("preferences") }
    @discardableResult func synchronize() -> Bool { true }
}
final class FileManager {
    enum Directory { case applicationSupportDirectory }
    enum Domain { case userDomainMask }
    nonisolated(unsafe) static let `default` = FileManager()
    let homeDirectoryForCurrentUser = root
    func removeItem(at url: URL) throws { Journal.shared.add("remove") }
    func trashItem(at url: URL, resultingItemURL: Any?) throws { Journal.shared.add("trash") }
    func urls(for: Directory, in: Domain) -> [URL] { [root.appendingPathComponent("Support")] }
}
final class Process {
    var executableURL: URL?, arguments: [String]?, standardOutput: Any?, standardError: Any?
    func run() throws { Journal.shared.add("cleanup") }
}
