import Darwin
import Foundation

// Model types used by CleanupRules when the app's UI and system panels are not compiled.
enum WorktreeAction: Equatable { case none, empty, delete }
enum SystemLevel: Int, Comparable {
    case normal, attention, critical
    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

// Standalone smoke checks. All filesystem actions use a temporary home and all tools are fake.
func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    guard condition() else { throw Failure(message: message) }
}

struct Failure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

struct FakeTools: ToolLocating, ToolRunning {
    let developerToolsInstalled = false

    func executable(_ name: String) -> String? { nil }

    func run(_ c: ToolCommand, environment: [String: String], cwd: String, isCancelled: () -> Bool) -> ToolOutput {
        preconditionFailure("The cleanup check must not run external commands")
    }
}

func runChecks() throws {
    let files = FileManager.default
    guard let temp = realpath(files.temporaryDirectory.path, nil) else {
        throw Failure(message: "cannot resolve temporary directory")
    }
    defer { free(temp) }
    let base = URL(fileURLWithPath: String(cString: temp), isDirectory: true)
        .appendingPathComponent("cala-check-cleanup-\(UUID())", isDirectory: true)
    defer { try? files.removeItem(at: base) }
    let home = base.appendingPathComponent("home", isDirectory: true)
    let root = home.appendingPathComponent("cache", isDirectory: true)
    let keep = root.appendingPathComponent("keep", isDirectory: true)
    try files.createDirectory(at: keep, withIntermediateDirectories: true)
    let outside = base.appendingPathComponent("outside")
    try Data("protected".utf8).write(to: outside)
    try files.createSymbolicLink(at: root.appendingPathComponent("symlink"), withDestinationURL: outside)
    let removable = root.appendingPathComponent("remove")
    try Data(repeating: 42, count: 16 * 1024).write(to: removable)
    let keptFile = keep.appendingPathComponent("data")
    try Data(repeating: 43, count: 16 * 1024).write(to: keptFile)
    let fake = FakeTools()
    let ctx = CleanupContext(home: home.path, environment: .init(path: [], variables: [:]),
                             tools: fake, runner: fake, runningApps: [], ownBundleID: nil,
                             busyPaths: { [] }, projects: [], now: Date(), isCancelled: { false },
                             sameVolumeAsHome: { CleanupFS.sameVolumeAsHome($0, home: home.path) })

    try expect(!CleanupFS.isAcceptableRoot(home.path, home: home.path), "home cannot be a cleanup root")
    try expect(!CleanupFS.isAcceptableRoot(base.path, home: home.path), "a home ancestor cannot be a cleanup root")
    try expect(CleanupFS.isAcceptableRoot(root.path, home: home.path), "cache should be a cleanup root")
    let all = CleanupMeasure.exact([root.path], excluding: [], isCancelled: { false })
    let partial = CleanupMeasure.exact([root.path], excluding: [keep.path], isCancelled: { false })
    try expect(partial > 0 && partial < all, "exclusion must skip the kept subtree")
    try expect(CleanupMeasure.exact([root.path], excluding: [], isCancelled: { true }) == 0,
               "cancellation must discard the estimate")
    try expect(CleanupFS.emptyContents(roots: [root.path], keep: [keep.path], context: ctx).isEmpty,
               "emptying the cache should succeed")
    try expect(files.fileExists(atPath: keptFile.path), "the kept directory should survive")
    try expect(!files.fileExists(atPath: removable.path), "the removable file should be deleted")
    let untouched = try String(contentsOf: outside, encoding: .utf8)
    try expect(untouched == "protected", "a symlink target outside the root must survive")

    appLanguageOverride = "es"
    defer { appLanguageOverride = nil }
    try expect(CleanupText.archives.text() == "Archivos de compilaciones", "cleanup must use the app language")

    let cache = CleanupMeasurementCache()
    cache.store("row", 123)
    try expect(cache.value("row") == 123, "measurements should be reusable")
    cache.invalidate()
    try expect(cache.value("row") == nil, "cleanup must be able to invalidate measurements")

    try expect(CleanupText.title.text(lang: "es") == "Liberar espacio", "cleanup uses the shared language formatter")
    try expect(!CleanupRules.emptyTrashAllowed(copiesGoingToTrash: 1), "copies must stay in the Trash")

    let fields = ["/first:/second"] + Array(repeating: "", count: 12)
    let frame = Data(("banner\n__CALA_ENV__\0" + fields.joined(separator: "\0") + "\0__CALA_ENV_END__").utf8)
    try expect(LoginEnvironment.parse(frame)?["PATH"] == "/first:/second", "login banners should be ignored")
}

do {
    try runChecks()
    print("OK cleanup paths, filesystem actions, estimates, cache and login environment")
} catch {
    FileHandle.standardError.write(Data("FAIL cleanup: \(error)\n".utf8))
    exit(1)
}
