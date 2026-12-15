import XCTest
@testable import Cala

final class XcodeSourceTests: XCTestCase {
    private let source = XcodeSource()
    private let xcode = "Library/Developer/Xcode"
    func testDerivedDataKeepsPackageCheckoutWithLocalFiles() throws {
        let fixture = try DeveloperCleanupFixture()
        let base = xcode + "/DerivedData/Example"
        let checkout = try fixture.directory(base + "/SourcePackages/checkouts/package")
        let build = try fixture.directory(base + "/Build")
        let patch = checkout.appendingPathComponent("local.patch")
        let output = build.appendingPathComponent("compiled")
        try Data([1]).write(to: patch)
        try Data([2]).write(to: output)
        let ctx = fixture.context()
        let row = try XCTUnwrap(source.discover(ctx).first)
        XCTAssertEqual(row.measureRoots, [build.path])
        XCTAssertEqual(row.operation, .emptyContents(roots: [build.path], keep: []))
        XCTAssertTrue(source.perform(row, ctx).done)
        XCTAssertEqual(try Data(contentsOf: patch), Data([1]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    func testArchivesAndDeviceSupportAreOmitted() throws {
        let fixture = try DeveloperCleanupFixture()
        _ = try fixture.directory(xcode + "/Archives")
        _ = try fixture.directory(xcode + "/DeviceSupport")
        XCTAssertTrue(source.discover(fixture.context()).isEmpty)
        XCTAssertTrue(fixture.runner.calls.isEmpty)
    }

    func testNoXcodeFolderNoRows() throws {
        let fixture = try DeveloperCleanupFixture()
        _ = try fixture.directory("Library/Developer/CoreSimulator/Devices")
        _ = try fixture.directory("Library/Android/sdk")
        XCTAssertTrue(source.discover(fixture.context()).isEmpty)
        XCTAssertTrue(fixture.runner.calls.isEmpty)
    }

    func testDerivedDataBlockedWhileXcodeOpen() throws {
        let fixture = try DeveloperCleanupFixture()
        let path = WorktreeCleanupCore.realPath(try fixture.directory(xcode + "/DerivedData/Example/Build").path)
        let row = try XCTUnwrap(source.discover(fixture.context()).first)
        XCTAssertEqual(row.operation, .emptyContents(roots: [path], keep: []))
        XCTAssertFalse(row.isRecommended)
        XCTAssertEqual(row.safety, .review)
        let app = RunningAppInfo(bundleID: "com.apple.dt.Xcode", name: "Xcode", executableName: "Xcode")
        let opened = fixture.context(apps: [app])
        let blocked = try XCTUnwrap(source.discover(opened).first)
        XCTAssertEqual(blocked.requiresClosedApps, ["com.apple.dt.Xcode"])
        XCTAssertNil(blocked.blockedReason)
        XCTAssertNotNil(blocked.appBlockReason(opened.runningApps))
        XCTAssertNil(blocked.appBlockReason([]))
        XCTAssertFalse(source.perform(row, opened).done)
    }

    func testDerivedDataBlockedWithBusyOrUnknownFiles() throws {
        let fixture = try DeveloperCleanupFixture()
        let path = WorktreeCleanupCore.realPath(try fixture.directory(xcode + "/DerivedData/Example/Build").path)
        for busy: [String]? in [[path + "/Build/cache"], nil] {
            let row = try XCTUnwrap(source.discover(fixture.context(busy: busy)).first)
            XCTAssertNotNil(row.blockedReason)
            XCTAssertFalse(row.isSelectable)
        }
    }

    private func deviceList(_ ids: [String]) -> String {
        let devices = ids.map { #"{"isAvailable":false,"udid":"\#($0)"}"# }.joined(separator: ",")
        return #"{"devices":{"runtime":[\#(devices)]}}"#
    }
}

final class DeveloperCleanupFixture {
    let home: URL
    let runner = DeveloperCleanupFakeRunner()
    let locator = DeveloperCleanupFakeLocator()

    init() throws {
        home = URL(fileURLWithPath: WorktreeCleanupCore.realPath(FileManager.default.temporaryDirectory.path))
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
    }

    deinit { try? FileManager.default.removeItem(at: home) }

    func directory(_ relative: String) throws -> URL {
        let url = home.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func context(apps: [RunningAppInfo] = [], busy: [String]? = [], variables: [String: String] = [:]) -> CleanupContext {
        .init(home: home.path, environment: .init(path: [], variables: variables), tools: locator, runner: runner,
              runningApps: apps, ownBundleID: nil, busyPaths: { busy }, projects: [], now: Date(),
              isCancelled: { false }, sameVolumeAsHome: { _ in true })
    }
}

final class DeveloperCleanupFakeLocator: ToolLocating {
    var executables: [String: String] = [:]
    var developerToolsInstalled = false

    func executable(_ name: String) -> String? { executables[name] }
}

final class DeveloperCleanupFakeRunner: ToolRunning {
    enum Reply {
        case success(String)
        case failure(timedOut: Bool = false)
    }

    var calls: [ToolCommand] = []
    var outputs: [[String]: Reply] = [:]

    func run(_ c: ToolCommand, environment: [String: String], cwd: String, isCancelled: () -> Bool) -> ToolOutput {
        calls.append(c)
        switch outputs[c.arguments] ?? .failure() {
        case let .success(stdout):
            return .init(status: 0, stdout: stdout, stderr: "", timedOut: false, launchFailed: false)
        case let .failure(timedOut):
            return .init(status: 1, stdout: "", stderr: "fake tool failure", timedOut: timedOut, launchFailed: false)
        }
    }
}
