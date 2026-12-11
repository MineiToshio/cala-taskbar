import XCTest
@testable import Cala

final class DockerCleanupSourceTests: XCTestCase {
    // Stand in for a socket inode at a backend path. All Docker commands use the fake runner.
    private let source = DockerCleanupSource(resolveSocket: { WorktreeCleanupCore.realPath($0) },
                                             socketListener: { _, _ in "/Applications/Docker.app/Contents/MacOS/com.docker.backend" })
    private let inspect = ["context", "inspect", "--format", "{{json .Endpoints.docker.Host}}"]
    private let info = ["info", "--format", "{{json .Name}} {{json .OperatingSystem}}"]
    private let df = ["system", "df", "--format", "{{json .}}"]
    private let usage = """
        {"Type":"Images","Size":"5GB","Reclaimable":"1.25GB (25%)"}
        {"Type":"Containers","Size":"900MB","Reclaimable":"850MB (94%)"}
        {"Type":"Local Volumes","Size":"10.5GB","Reclaimable":"9GB (85%)"}
        {"Type":"Build Cache","Size":"700MB","Reclaimable":"600.5MB (85%)"}
        """

    func testForwardedUnixSocketDoesNotContactDaemon() throws {
        let fixture = try docker()
        fixture.runner.outputs[inspect] = .success("\"unix://" + fixture.home.path + "/forwarded.sock\"")
        XCTAssertEqual(source.discover(fixture.context()).map(\.safety), [.showOnly])
        XCTAssertEqual(fixture.runner.calls.map(\.arguments), [inspect])
    }

    func testNoDockerNoRows() throws {
        let fixture = try DeveloperCleanupFixture()
        XCTAssertTrue(source.discover(fixture.context()).isEmpty)
        XCTAssertTrue(fixture.runner.calls.isEmpty)
    }

    func testDaemonDownNoRows() throws {
        let fixture = try docker()
        fixture.runner.outputs[info] = .failure()
        XCTAssertTrue(source.discover(fixture.context()).isEmpty)
        XCTAssertEqual(fixture.runner.calls.filter { $0.executable != "/usr/sbin/lsof" }.map(\.arguments), [inspect, info])
    }

    func testRemoteContextNoRows() throws {
        for host in ["tcp://docker.example:2376", "ssh://docker.example", "unix://relative", "unix:///"] {
            let fixture = try docker()
            fixture.runner.outputs[inspect] = .success("\"\(host)\"")
            XCTAssertEqual(source.discover(fixture.context()).map(\.safety), [.showOnly])
            XCTAssertEqual(fixture.runner.calls.map(\.arguments), [inspect])
        }
    }

    func testConventionalSocketNeedsLocalListenerAndMatchingGuest() throws {
        let fixture = try docker()
        let socket = fixture.home.path + "/.docker/run/docker.sock"
        let query = ["-nP", "-Fpuftn", "--", socket]
        let approved = try XCTUnwrap(source.discover(fixture.context()).first { $0.id == "docker:build-cache" })
        XCTAssertTrue(approved.isSelectable)
        var forwarded = source
        forwarded.socketListener = { _, _ in "/usr/bin/ssh" }
        XCTAssertFalse(forwarded.perform(approved, fixture.context()).done)
        for (command, output) in [(info, #""remote" "Linux""#), (query, "p42\nu" + String(getuid() + 1) + "\nf9\ntunix\nn" + socket + "\n")] {
            let previous = fixture.runner.outputs[command]
            fixture.runner.outputs[command] = .success(output)
            XCTAssertEqual(source.discover(fixture.context()).map(\.safety), [.showOnly])
            XCTAssertFalse(source.perform(approved, fixture.context()).done)
            fixture.runner.outputs[command] = previous
        }
        let colima = fixture.home.path + "/.colima/work/docker.sock"
        fixture.runner.outputs[inspect] = .success("\"" + "unix://" + colima + "\"")
        XCTAssertEqual(source.discover(fixture.context()).map(\.safety), [.showOnly])
        XCTAssertFalse(fixture.runner.calls.contains { $0.arguments.contains("prune") })
    }

    func testAlternateRuntimesVisibleWithoutPruneOrDockerCLI() throws {
        let f = try DeveloperCleanupFixture()
        for tool in ["podman", "limactl", "finch"] { f.locator.executables[tool] = "/tools/" + tool }
        let rows = source.discover(f.context())
        XCTAssertEqual(rows.map(\.title), ["Podman", "Lima", "Finch"])
        XCTAssertTrue(rows.allSatisfy { $0.operation == .none && !$0.isSelectable })
        XCTAssertTrue(f.runner.calls.isEmpty)
    }

    func testKnownNameWithWrongTypeOrRedirectedTargetCannotPrune() throws {
        let fixture = try docker()
        let ctx = fixture.context()
        // The fixture uses an ordinary file where Docker would create a socket.
        XCTAssertEqual(DockerCleanupSource().discover(ctx).map(\.safety), [.showOnly])
        let selected = try XCTUnwrap(source.discover(ctx).first)
        let outside = fixture.home.appendingPathComponent("forwarded.sock")
        try Data().write(to: outside)
        let path = fixture.home.appendingPathComponent(".docker/run/docker.sock")
        try FileManager.default.removeItem(at: path)
        try FileManager.default.createSymbolicLink(at: path, withDestinationURL: outside)
        XCTAssertFalse(source.perform(selected, ctx).done)
        XCTAssertFalse(fixture.runner.calls.contains { $0.arguments.contains("prune") })
    }

    func testDfParsing() {
        XCTAssertEqual(DockerCleanupSource.parseDF(usage), [
            "Images": 1_250_000_000, "Build Cache": 600_500_000, "Local Volumes": 10_500_000_000
        ])
        XCTAssertTrue(DockerCleanupSource.parseDF(usage + "\n{truncated").isEmpty)
    }

    func testSizeParser() {
        let examples: [(String, Int64)] = [
            ("0B", 0), ("42 B", 42), ("1.25 kB", 1_250), ("1.2MB (16%)", 1_200_000),
            ("2 GB", 2_000_000_000), ("1.5TB", 1_500_000_000_000), ("1PB", 1_000_000_000_000_000)
        ]
        for (text, bytes) in examples {
            XCTAssertEqual(DockerCleanupSource.parseSize(text), bytes, text)
        }
        for invalid in ["", "-10kB", "12MiB", "1,2MB", "1.2.3 GB", "999999999999999999999PB", "1 MB junk"] {
            XCTAssertNil(DockerCleanupSource.parseSize(invalid), invalid)
        }
    }

    func testVolumesNeverInAnyCommand() throws {
        let fixture = try docker()
        let ctx = fixture.context()
        let rows = source.discover(ctx)
        let volumes = try XCTUnwrap(rows.first { $0.id == "docker:volumes" })
        XCTAssertEqual(volumes.safety, .showOnly)
        XCTAssertEqual(volumes.operation, .none)
        XCTAssertFalse(volumes.isSelectable)
        XCTAssertEqual(source.measure(volumes, ctx), .init(bytes: 10_500_000_000, kind: .reported))
        XCTAssertFalse(source.perform(volumes, ctx).done)
        for row in rows where row.isSelectable {
            XCTAssertTrue(source.perform(row, ctx).done)
        }

        // Only the documented read-only accounting query may use the system namespace.
        let mutations = fixture.runner.calls.filter { $0.executable != "/usr/sbin/lsof" }.map(\.arguments).filter { ![inspect, info, df].contains($0) }
        XCTAssertEqual(mutations, [["builder", "prune", "-f"]])
        XCTAssertTrue(mutations.flatMap { $0 }.allSatisfy { !$0.contains("volume") && !$0.contains("container") && !$0.contains("system") })
        XCTAssertTrue(fixture.runner.calls.filter { $0.arguments != inspect && $0.executable != "/usr/sbin/lsof" }.allSatisfy {
            $0.extraEnvironment["DOCKER_HOST"] == "unix://" + WorktreeCleanupCore.realPath(fixture.home.path) + "/.docker/run/docker.sock"
        })
    }

    func testImagesShowOnlyAndBuildCacheRequiresReview() throws {
        let fixture = try docker()
        let ctx = fixture.context()
        let rows = source.discover(ctx)
        let images = try XCTUnwrap(rows.first { $0.id == "docker:images" })
        let cache = try XCTUnwrap(rows.first { $0.id == "docker:build-cache" })
        XCTAssertEqual(images.safety, .showOnly)
        XCTAssertFalse(images.isRecommended)
        XCTAssertEqual(images.operation, .none)
        XCTAssertFalse(source.perform(images, ctx).done)
        XCTAssertEqual(cache.safety, .review)
        XCTAssertFalse(cache.isRecommended)
        XCTAssertEqual(source.measure(cache, ctx), .init(bytes: 600_500_000, kind: .upTo))
    }

    func testTimeoutsHide() throws {
        for (query, timeout): ([String], TimeInterval) in [(inspect, 5), (info, 8), (df, 20)] {
            let fixture = try docker()
            fixture.runner.outputs[query] = .failure(timedOut: true)
            XCTAssertTrue(source.discover(fixture.context()).isEmpty)
            XCTAssertEqual(fixture.runner.calls.last?.timeout, timeout)
        }
    }

    func testPerformRefusesChangedSocket() throws {
        let fixture = try docker()
        let ctx = fixture.context()
        let row = try XCTUnwrap(source.discover(ctx).first { $0.id == "docker:build-cache" })
        fixture.runner.outputs[inspect] = .success(#""unix:///var/run/another.sock""#)
        XCTAssertFalse(source.perform(row, ctx).done)
        XCTAssertFalse(fixture.runner.calls.contains { $0.arguments.contains("prune") })
    }

    private func docker() throws -> DeveloperCleanupFixture {
        let fixture = try DeveloperCleanupFixture()
        fixture.locator.executables["docker"] = "/fake/bin/docker"
        let folder = try fixture.directory(".docker/run")
        let socket = folder.appendingPathComponent("docker.sock")
        try Data().write(to: socket)
        fixture.runner.outputs = [
            inspect: .success("\"unix://" + socket.path + "\""), info: .success(#""docker-desktop" "Docker Desktop""#), df: .success(usage),
            ["-nP", "-Fpuftn", "--", socket.path]: .success("p42\nu" + String(getuid()) + "\nf9\ntunix\nn" + socket.path + "\n"),
            ["image", "prune", "-a", "-f"]: .success(""),
            ["builder", "prune", "-f"]: .success("")
        ]
        return fixture
    }
}
