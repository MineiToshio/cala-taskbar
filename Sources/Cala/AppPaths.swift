import Foundation

/// Shared on-disk locations. The app used to be called MacTaskbar; its data folder is migrated once.
enum AppPaths {
    private static let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]

    /// Former data folder. After migration it is a symlink to `supportDirectory`, so a statusLine command
    /// already saved in Claude's settings.json (which points here) keeps working.
    static let legacySupportDirectory = base.appendingPathComponent("MacTaskbar", isDirectory: true)

    /// `~/Library/Application Support/Cala`. First access moves the old MacTaskbar folder here if the new one
    /// does not exist yet, then leaves a symlink at the old path.
    static let supportDirectory: URL = {
        let fm = FileManager.default
        let new = base.appendingPathComponent("Cala", isDirectory: true)
        let old = legacySupportDirectory
        var isDirectory: ObjCBool = false
        let oldIsRealFolder = fm.fileExists(atPath: old.path, isDirectory: &isDirectory) && isDirectory.boolValue
            && (try? fm.destinationOfSymbolicLink(atPath: old.path)) == nil
        if oldIsRealFolder && !fm.fileExists(atPath: new.path) {
            do {
                try fm.moveItem(at: old, to: new)
                try? fm.createSymbolicLink(at: old, withDestinationURL: new)
            } catch {
                // Keep using the old folder rather than losing the user's settings.
                return old
            }
        }
        return new
    }()

    /// True only inside a test process: XCTest is loaded and the process is a test runner (or hosts a `.xctest`
    /// bundle). An environment variable alone never counts, so the installed app cannot be tricked into it.
    static let isRunningTests: Bool = {
        guard NSClassFromString("XCTestCase") != nil else { return false }
        let info = ProcessInfo.processInfo
        let runners: Set<String> = ["xctest", "swiftpm-testing-helper"]
        return runners.contains(info.processName)
            || Bundle.main.bundlePath.hasSuffix(".xctest")
            || info.arguments.contains { $0.hasSuffix(".xctest") }
            || Bundle.allBundles.contains { $0.bundlePath.hasSuffix(".xctest") }
    }()

    private static let logDirectoryLock = NSLock()
    private static var logDirectoryOverride: URL?

    /// Where the debug log and the cleanup history live: `supportDirectory`, except under XCTest, which gets a
    /// throwaway folder so tests never write into the owner's real logs. `setLogDirectory` replaces it.
    static var logDirectory: URL {
        logDirectoryLock.withLock { logDirectoryOverride } ?? defaultLogDirectory
    }

    static func setLogDirectory(_ url: URL?) {
        logDirectoryLock.withLock { logDirectoryOverride = url }
    }

    private static let defaultLogDirectory: URL = isRunningTests
        ? FileManager.default.temporaryDirectory.appendingPathComponent("cala-test-logs-\(getpid())", isDirectory: true)
        : supportDirectory
}
