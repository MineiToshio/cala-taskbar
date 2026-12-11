import XCTest
@testable import Cala

final class DockerCleanupSourceTests: XCTestCase {
    // Stand in for a socket inode at a backend path. All Docker commands use the fake runner.
    private let source = DockerCleanupSource(resolveSocket: { WorktreeCleanupCore.realPath($0) })
    private let inspect = ["context", "inspect", "--format", "{{json .Endpoints.docker.Host}}"]
    private let info = ["info", "--format", "{{json .ServerVersion}}"]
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
        XCTAssertTrue(source.discover(fixture.context()).isEmpty)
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
        XCTAssertEqual(fixture.runner.calls.map(\.arguments), [inspect, info])
    }

    func testRemoteContextNoRows() throws {
        for host in ["tcp://docker.example:2376", "ssh://docker.example", "unix://relative", "unix:///"] {
            let fixture = try docker()
            fixture.runner.outputs[inspect] = .success("\"\(host)\"")
            XCTAssertTrue(source.discover(fixture.context()).isEmpty)
            XCTAssertEqual(fixture.runner.calls.map(\.arguments), [inspect])
        }
    }

    func testAllBackendPathsAndDefaultAliasPinTheVerifiedTarget() throws {
        let fixture = try docker()
        let home = WorktreeCleanupCore.realPath(fixture.home.path)
        for suffix in [".docker/run/docker.sock", ".colima/work/docker.sock", ".orbstack/run/docker.sock", ".rd/docker.sock"] {
            let backend = home + "/" + suffix
            let source = DockerCleanupSource(resolveSocket: { _ in backend })
            for path in [backend, "/var/run/docker.sock"] {
                fixture.runner.outputs[inspect] = .success("\"unix://" + path + "\"")
                let rows = source.discover(fixture.context())
                guard case let .commands(commands)? = rows.first?.operation else { return XCTFail("Missing local daemon") }
                XCTAssertEqual(commands.first?.extraEnvironment["DOCKER_HOST"], "unix://" + backend)
            }
        }
    }

    func testKnownNameWithWrongTypeOrRedirectedTargetCannotPrune() throws {
        let fixture = try docker()
        let ctx = fixture.context()
        // The fixture uses an ordinary file where Docker would create a socket.
        XCTAssertTrue(DockerCleanupSource().discover(ctx).isEmpty)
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
        let mutations = fixture.runner.calls.map(\.arguments).filter { ![inspect, info, df].contains($0) }
        XCTAssertEqual(mutations, [["image", "prune", "-a", "-f"], ["builder", "prune", "-f"]])
        XCTAssertTrue(mutations.flatMap { $0 }.allSatisfy { !$0.contains("volume") && !$0.contains("container") && !$0.contains("system") })
        XCTAssertTrue(fixture.runner.calls.filter { $0.arguments != inspect }.allSatisfy {
            $0.extraEnvironment["DOCKER_HOST"] == "unix://" + WorktreeCleanupCore.realPath(fixture.home.path) + "/.docker/run/docker.sock"
        })
    }

    func testImagesReviewBuildCacheSafe() throws {
        let fixture = try docker()
        let ctx = fixture.context()
        let rows = source.discover(ctx)
        let images = try XCTUnwrap(rows.first { $0.id == "docker:images" })
        let cache = try XCTUnwrap(rows.first { $0.id == "docker:build-cache" })
        XCTAssertEqual(images.safety, .review)
        XCTAssertFalse(images.isRecommended)
        XCTAssertNotNil(images.warning)
        XCTAssertEqual(cache.safety, .safe)
        XCTAssertTrue(cache.isRecommended)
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
        let row = try XCTUnwrap(source.discover(ctx).first { $0.id == "docker:images" })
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
            inspect: .success("\"unix://" + socket.path + "\""), info: .success(#""28.0.1""#), df: .success(usage),
            ["image", "prune", "-a", "-f"]: .success(""),
            ["builder", "prune", "-f"]: .success("")
        ]
        return fixture
    }
}
