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

extension AppDelegate {
    func applicationWillTerminate(_ notification: Notification) {
        print(Relaunch.helperReopens ? "update" : "quit", MailService.shared.saving ? "unsaved" : "saved")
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
        if mode.hasSuffix("update") {
            DispatchQueue.main.async { Relaunch.quitForUpdate() }
        } else if mode.hasSuffix("quit") {
            DispatchQueue.main.async { NSApp.terminate(nil) }
        } else {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { kill(getpid(), SIGTERM) }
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

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let delegate = AppDelegate()
app.delegate = delegate
DispatchQueue.global().asyncAfter(deadline: .now() + 20) { print("still running"); fflush(stdout); _exit(9) }
app.run()
