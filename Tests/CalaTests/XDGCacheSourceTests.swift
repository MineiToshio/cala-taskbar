import Darwin
import XCTest
@testable import Cala

final class XDGCacheSourceTests: XCTestCase {
    func testChangedRootIsPartialOnlyAfterAnUnlink() throws {
        let fixture = try CacheSourceFixture()
        let build = try fixture.directory("Build"), logs = try fixture.directory("Logs")
        let file = try fixture.file("Build/file", data: Data(repeating: 1, count: 8192))
        var row = CleanupRow(id: "xcode:test", source: .xcode, title: "Xcode", detail: "",
                             safety: .review, recognized: true, autoMarkable: false,
                             operation: .emptyContents(roots: [build, logs], keep: []))
        for path in [build, logs, file] { row.identities[path] = try XCTUnwrap(CleanupFS.Identity.read(path)) }
        let changed = try fixture.file("Logs/log")
        row.identities[changed] = try XCTUnwrap(CleanupFS.Identity.read(changed))
        try FileManager.default.removeItem(atPath: changed)
        try fixture.file("Logs/placeholder")
        try fixture.file("Logs/log", data: Data([2]))
        let blocked = CacheSourceSupport.perform(row, fresh: [row], ctx: fixture.context(), stopBeforeRemoval: { "Stopped" })
        XCTAssertNil(blocked.partialDeletion)
        XCTAssertFalse(blocked.done)
        XCTAssertTrue(wtExists(file))
        let result = CacheSourceSupport.perform(row, fresh: [row], ctx: fixture.context())
        XCTAssertFalse(result.done)
        XCTAssertFalse(wtExists(file))
        XCTAssertTrue(wtExists(changed))
        let bytes = try XCTUnwrap(result.freedBytes)
        XCTAssertGreaterThan(bytes, 0)
        XCTAssertEqual(result.partialDeletion?.deletedFolders, ["Build"])
        XCTAssertEqual(result.partialDeletion?.keptFolders, ["Logs"])
        XCTAssertEqual(result.problems.count, 1)
    }

    func testConfiguredCredentialAndModelStorageStayProtectedWithoutAListingSource() throws {
        let fixture = try CacheSourceFixture()
        let token = try fixture.file("private/access")
        let models = try fixture.directory("custom-models")
        let ctx = fixture.context(variables: ["HF_TOKEN_PATH": token, "OLLAMA_MODELS": models])
        XCTAssertTrue(CacheSourceSupport.protectedDataPaths(ctx).contains(token))
        XCTAssertTrue(CacheSourceSupport.modelStoragePaths(ctx).contains(models))
        XCTAssertTrue(CacheSourceSupport.modelStoragePaths(ctx).contains(fixture.home + "/.cache/huggingface"))
    }
}

final class CacheSourceFixture {
    let home: String

    init() throws {
        // Foundation can keep the /var alias on macOS even after resolving a file URL.
        let temporary = FileManager.default.temporaryDirectory
        guard let root = temporary.withUnsafeFileSystemRepresentation({ realpath($0, nil) }) else {
            throw POSIXError(.ENOENT)
        }
        defer { free(root) }
        home = String(cString: root) + "/" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: false)
    }

    deinit { try? FileManager.default.removeItem(atPath: home) }

    @discardableResult
    func directory(_ relative: String) throws -> String {
        let path = home + "/" + relative
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    @discardableResult
    func file(_ relative: String, data: Data = Data([1])) throws -> String {
        let url = URL(fileURLWithPath: home + "/" + relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return url.path
    }

    func context(variables: [String: String] = [:], runningApps: [RunningAppInfo] = [], ownBundleID: String? = nil,
                 busyPaths: @escaping () -> [String]? = { [] }, sameVolumeAsHome: @escaping (String) -> Bool = { _ in true },
                 claimed: [String] = [], resourceUsage: ((String) -> [String]?)? = nil) -> CleanupContext {
        .init(home: home, environment: .init(path: [], variables: variables), tools: NoTools(), runner: NoTools(),
              runningApps: runningApps, ownBundleID: ownBundleID, busyPaths: busyPaths, projects: [],
              now: Date(), isCancelled: { false }, sameVolumeAsHome: sameVolumeAsHome, claimed: claimed,
              resourceUsage: resourceUsage)
    }

    // Exercises the source's deletion plan independently of the shared filesystem shard.
    func emptyContents(_ roots: [String], _ keep: [String], _ ctx: CleanupContext) -> [String] {
        XCTAssertEqual(ctx.home, home)
        let fm = FileManager.default
        do {
            for root in roots {
                guard root.hasPrefix(home + "/") else { return ["Path outside fixture"] }
                for name in try fm.contentsOfDirectory(atPath: root) {
                    let path = root + "/" + name
                    if !keep.contains(path) { try fm.removeItem(atPath: path) }
                }
            }
            return []
        } catch {
            return [error.localizedDescription]
        }
    }

    private struct NoTools: ToolLocating, ToolRunning {
        let developerToolsInstalled = false
        func executable(_ name: String) -> String? { nil }
        func run(_ c: ToolCommand, environment: [String: String], cwd: String, isCancelled: () -> Bool) -> ToolOutput {
            XCTFail("Cache discovery or removal tried to run a tool")
            return .init(status: -1, stdout: "", stderr: "", timedOut: false, launchFailed: true)
        }
    }
}
