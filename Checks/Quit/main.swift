import AppKit

// The quit code of AppDelegate and Relaunch, extracted by scripts/check-lifecycle.sh, around a mail stub and no windows.
let mode = CommandLine.arguments[1]

func log(_ text: String) {}

final class MailService {
    static let shared = MailService()
    private(set) var saving = mode.hasPrefix("save")
    private var settled: (() -> Void)?

    func deferQuitIfSaving(_ done: @escaping () -> Void) -> Bool {
        guard saving else { return false }
        if settled == nil { settled = done }
        return true
    }

    func finish() {
        saving = false
        settled?()
        settled = nil
    }
}

// ToolProcess's cleanup and Git dependencies are unused by the scoped quit fixture.
enum CleanupLimits { static let rescanAfter: TimeInterval = 60 }
enum WorktreeGit { static let available = false }
enum WorktreeProcessUsage {
    static func spawn(_ executable: String, _ launch: (inout pid_t) -> Int32) -> (pid: pid_t, status: Int32) {
        var pid: pid_t = 0
        let status = launch(&pid)
        return (pid, status)
    }
}

@MainActor
final class ProjectsService {
    static let shared = ProjectsService()
    let neon = QuitNeon()
}

final class QuitNeon: @unchecked Sendable {
    private let probe = KillProbe()
    private lazy var scope = ToolProcess.GroupScope { [probe] pid in
        probe.record(kill(-pid, SIGKILL) == 0)
    }

    private final class KillProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var killed = false
        func record(_ success: Bool) { lock.withLock { killed = success } }
        var didKill: Bool { lock.withLock { killed } }
    }

    func start(ready: String) {
        let scope = self.scope
        let script = #"printf ready > "$1"; exec /bin/sleep 60"#
        let command = ToolCommand(executable: "/bin/sh", arguments: ["-c", script, "fixture", ready], timeout: 60)
        DispatchQueue.global().async {
            _ = scope.run(command, environment: [:], cwd: FileManager.default.currentDirectoryPath, isCancelled: { false })
        }
    }

    func shutdown() { scope.close() }
    var stopped: Bool { probe.didKill && !scope.isOpen && !scope.register(getpid()) }
}

extension AppDelegate {
    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            shutdownNeonForCheck()
            let outcome = Relaunch.helperReopens ? "update" : "quit"
            let mail = MailService.shared.saving ? "unsaved" : "saved"
            if mode.contains("neon") {
                print(outcome, mail, ProjectsService.shared.neon.stopped ? "neon-stopped" : "neon-running")
            } else {
                print(outcome, mail)
            }
        }
        fflush(stdout)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGTERM, SIG_IGN)
        installSignalSource()
        if mode.hasPrefix("save-ends") {
            Task.detached {
                try? await Task.sleep(for: .milliseconds(500))
                await MainActor.run { MailService.shared.finish() }
            }
        }
        let quit: @Sendable () -> Void = {
            if mode.hasSuffix("update") {
                DispatchQueue.main.async { Relaunch.quitForUpdate() }
            } else if mode.hasSuffix("quit") {
                DispatchQueue.main.async { NSApp.terminate(nil) }
            } else {
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { kill(getpid(), SIGTERM) }
            }
        }
        if mode.contains("neon") {
            let ready = CommandLine.arguments[2]
            MainActor.assumeIsolated { ProjectsService.shared.neon.start(ready: ready) }
            DispatchQueue.global().async {
                for _ in 0..<300 {
                    if FileManager.default.fileExists(atPath: ready) { quit(); return }
                    Thread.sleep(forTimeInterval: 0.01)
                }
                print("fixture did not start"); fflush(stdout); _exit(8)
            }
        } else {
            quit()
        }
        if mode.hasPrefix("modal") {
            let show: @Sendable () -> Void = {
                MainActor.assumeIsolated {
                    let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 1, height: 1), styleMask: .borderless,
                                          backing: .buffered, defer: true)
                    window.alphaValue = 0
                    NSApp.runModal(for: window)
                }
            }
            // "loop": opened from the run loop, as Cala's alerts are; otherwise from a main-queue block.
            if mode.contains("loop") { RunLoop.main.perform(inModes: [.default], block: show) }
            else { DispatchQueue.main.async(execute: show) }
        }
    }
}

if mode == "neon-cleanup" {
    // Check the production cleanup hook before running cases that require AppKit.
    MainActor.assumeIsolated {
        let neon = ProjectsService.shared.neon
        let ready = CommandLine.arguments[2]
        neon.start(ready: ready)
        for _ in 0..<300 where !FileManager.default.fileExists(atPath: ready) {
            Thread.sleep(forTimeInterval: 0.01)
        }
        let started = FileManager.default.fileExists(atPath: ready)
        AppDelegate().shutdownNeonForCheck()
        print(started && neon.stopped ? "neon-stopped" : "neon-running")
    }
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let delegate = AppDelegate()
app.delegate = delegate
DispatchQueue.global().asyncAfter(deadline: .now() + 20) { print("still running"); fflush(stdout); _exit(9) }
app.run()
