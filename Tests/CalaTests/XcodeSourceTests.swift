import XCTest
@testable import Cala

final class XcodeSourceTests: XCTestCase {
    private let source = XcodeSource()
    private let xcode = "Library/Developer/Xcode"
    private let devices = "Library/Developer/CoreSimulator/Devices"
    private let unavailable = ["simctl", "list", "devices", "unavailable", "--json"]
    private var delete: [String] { ["simctl", "delete", firstID, secondID] }
    private let firstID = "A1111111-1111-1111-1111-111111111111"
    private let secondID = "B2222222-2222-2222-2222-222222222222"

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

    func testNoXcodeFolderNoRows() throws {
        let fixture = try simulatorFixture()
        try FileManager.default.removeItem(at: fixture.home.appendingPathComponent(xcode))
        XCTAssertTrue(source.discover(fixture.context()).isEmpty)
        XCTAssertTrue(fixture.runner.calls.isEmpty)
    }

    func testDerivedDataBlockedWhileXcodeOpen() throws {
        let fixture = try DeveloperCleanupFixture()
        let path = WorktreeCleanupCore.realPath(try fixture.directory(xcode + "/DerivedData/Example/Build").path)
        let row = try XCTUnwrap(source.discover(fixture.context()).first)
        XCTAssertEqual(row.operation, .emptyContents(roots: [path], keep: []))
        XCTAssertTrue(row.isRecommended)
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

    func testArchivesShowOnly() throws {
        let fixture = try DeveloperCleanupFixture()
        let archive = try fixture.directory(xcode + "/Archives")
        let row = try XCTUnwrap(source.discover(fixture.context()).first)
        XCTAssertEqual(row.revealPath, archive.path)
        XCTAssertEqual(row.safety, .showOnly)
        XCTAssertEqual(row.operation, .none)
        XCTAssertFalse(source.perform(row, fixture.context()).done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: archive.path))
    }

    func testDeviceSupportEnumeratedReview() throws {
        let fixture = try DeveloperCleanupFixture()
        let folders = ["DeviceSupport", "New Platform DeviceSupport", "watchOS DeviceSupport"]
        for folder in folders {
            _ = try fixture.directory(xcode + "/" + folder)
        }
        _ = try fixture.directory(xcode + "/DeviceSupport Files")
        let other = try fixture.directory("other")
        try FileManager.default.createSymbolicLink(at: fixture.home.appendingPathComponent(xcode + "/Linked DeviceSupport"),
                                                   withDestinationURL: other)
        let rows = source.discover(fixture.context())
        XCTAssertEqual(Set(rows.map(\.title)), Set(folders))
        XCTAssertTrue(rows.allSatisfy { $0.safety == .review && !$0.isRecommended && $0.warning != nil })
    }

    func testSimctlNotCalledWithoutDeveloperTools() throws {
        let fixture = try simulatorFixture()
        fixture.locator.developerToolsInstalled = false
        XCTAssertTrue(source.discover(fixture.context()).isEmpty)
        XCTAssertTrue(fixture.runner.calls.isEmpty)
    }

    func testUnavailableSimulatorsMeasured() throws {
        let fixture = try simulatorFixture()
        let first = try fixture.directory(devices + "/" + firstID)
        let second = try fixture.directory(devices + "/" + secondID)
        fixture.runner.outputs[unavailable] = .success(deviceList([secondID, firstID]))
        fixture.runner.outputs[delete] = .success("")
        let ctx = fixture.context()
        let row = try XCTUnwrap(source.discover(ctx).first)
        XCTAssertEqual(row.measureRoots, [first.path, second.path])
        XCTAssertEqual(source.measure(row, ctx), .init(bytes: CleanupMeasure.exact(
            [first.path, second.path], excluding: [], isCancelled: { false }
        ), kind: .upTo))
        XCTAssertFalse(row.isRecommended)
        XCTAssertEqual(row.safety, .review)
        XCTAssertTrue(source.perform(row, ctx).done)
        XCTAssertEqual(fixture.runner.calls.map(\.arguments), [unavailable, unavailable, delete])
        XCTAssertEqual(fixture.runner.calls.last?.timeout, 120)
    }

    func testSimulatorDeletionTargetsOnlyApprovedStillUnavailableDevice() throws {
        let fixture = try simulatorFixture()
        _ = try fixture.directory(devices + "/" + firstID)
        _ = try fixture.directory(devices + "/" + secondID)
        fixture.runner.outputs[unavailable] = .success(deviceList([firstID]))
        let ctx = fixture.context()
        let row = try XCTUnwrap(source.discover(ctx).first)
        fixture.runner.outputs[unavailable] = .success(deviceList([firstID, secondID]))
        let approved = ["simctl", "delete", firstID]
        fixture.runner.outputs[approved] = .success("")
        XCTAssertTrue(source.perform(row, ctx).done)
        XCTAssertEqual(fixture.runner.calls.map(\.arguments), [unavailable, unavailable, approved])
    }

    func testSimulatorThatBecameAvailableCannotBeDeleted() throws {
        let fixture = try simulatorFixture()
        _ = try fixture.directory(devices + "/" + firstID)
        fixture.runner.outputs[unavailable] = .success(deviceList([firstID]))
        let ctx = fixture.context()
        let row = try XCTUnwrap(source.discover(ctx).first)
        fixture.runner.outputs[unavailable] = .success(deviceList([firstID]).replacingOccurrences(of: "false", with: "true"))
        XCTAssertFalse(source.perform(row, ctx).done)
        XCTAssertFalse(fixture.runner.calls.contains { $0.arguments.contains("delete") })
    }

    func testUnverifiedSimulatorPathsNeverOffered() throws {
        let fixture = try simulatorFixture()
        _ = try fixture.directory(devices + "/" + firstID)
        fixture.runner.outputs[unavailable] = .success(deviceList([firstID, "../outside"]))
        XCTAssertTrue(source.discover(fixture.context()).isEmpty)
    }

    func testAndroidShowOnly() throws {
        let fixture = try DeveloperCleanupFixture()
        let sdk = try fixture.directory("Custom SDK Cafe\u{301}")
        let fallback = try fixture.directory("Library/Android/sdk")
        let avd = try fixture.directory(".android/avd")
        for variables in [
            ["ANDROID_HOME": sdk.path, "ANDROID_SDK_ROOT": fallback.path],
            ["ANDROID_HOME": "relative", "ANDROID_SDK_ROOT": sdk.path],
            ["ANDROID_HOME": "/", "ANDROID_SDK_ROOT": sdk.path],
            ["ANDROID_HOME": fixture.home.path, "ANDROID_SDK_ROOT": sdk.path],
            [:]
        ] {
            let ctx = fixture.context(variables: variables)
            let rows = source.discover(ctx)
            let expectedSDK = variables.isEmpty ? fallback : sdk
            XCTAssertEqual(Set(rows.flatMap(\.paths)), Set([expectedSDK.path, avd.path]))
            for row in rows {
                XCTAssertEqual(row.safety, .showOnly)
                XCTAssertEqual(row.operation, .none)
                XCTAssertFalse(source.perform(row, ctx).done)
            }
        }
        XCTAssertTrue(fixture.runner.calls.isEmpty)
    }

    private func simulatorFixture() throws -> DeveloperCleanupFixture {
        let fixture = try DeveloperCleanupFixture()
        _ = try fixture.directory(xcode)
        _ = try fixture.directory(devices)
        fixture.locator.executables["xcrun"] = "/fake/bin/xcrun"
        fixture.locator.developerToolsInstalled = true
        return fixture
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
