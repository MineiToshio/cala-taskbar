import XCTest
@testable import Cala

final class DockerCleanupSourceTests: XCTestCase {
    // Stand in for a socket inode at a backend path. All Docker commands use the fake runner.
    private let source = DockerCleanupSource(resolveSocket: { WorktreeCleanupCore.realPath($0) },
                                             defaultSocketExists: { false },
                                             socketListener: { _, _ in "/Applications/Docker.app/Contents/MacOS/com.docker.backend" })
    private let inspect = ["context", "inspect", "--format", "{{json .Endpoints.docker.Host}}"]
    private let info = ["info", "--format", "{{json .Name}} {{json .OperatingSystem}}"]
    private let df = ["system", "df", "--format", "{{json .}}"]
    private let containers = ["container", "ls", "--all", "--no-trunc", "--format", "{{.ID}} {{.State}}"]
    private let images = ["image", "ls", "--quiet", "--no-trunc"]
    private let everyImage = ["image", "ls", "--all", "--quiet", "--no-trunc"]
    private let references = ["container", "inspect", "--format", "{{.Image}}"]
    private let volumes = ["volume", "ls", "--quiet", "--filter", "dangling=true"]
    private let creation = ["volume", "inspect", "--format", "{{.Name}} {{.CreatedAt}}"]
    private let stopped = String(repeating: "a", count: 64)
    private let running = String(repeating: "b", count: 64)
    private let used = "sha256:" + String(repeating: "c", count: 64)
    private let unused = "sha256:" + String(repeating: "d", count: 64)
    private let created = "2026-01-01T00:00:00Z"
    private let usage = """
        {"Type":"Images","Size":"5GB","Reclaimable":"1.25GB (25%)"}
        {"Type":"Containers","Size":"900MB","Reclaimable":"850MB (94%)"}
        {"Type":"Local Volumes","Size":"10.5GB","Reclaimable":"9GB (85%)"}
        {"Type":"Build Cache","Size":"700MB","Reclaimable":"600.5MB (85%)"}
        """

    func testRemovalReportsOnlyContainersStillStopped() throws {
        for count in 0...2 {
            let fixture = try docker(), ids = [stopped, running]
            let ctx = fixture.context()
            fixture.runner.outputs[containers] = .success(ids.map { $0 + " exited\n" }.joined())
            let row = try XCTUnwrap(source.discover(ctx).first { $0.id == "docker:containers" })
            fixture.runner.outputs[containers] = .success(ids.prefix(count).map { $0 + " exited\n" }.joined()
                + ids.dropFirst(count).map { $0 + " running\n" }.joined())
            let command = ["rm"] + ids.prefix(count)
            fixture.runner.outputs[command] = .success("")
            let result = source.perform(row, ctx)
            XCTAssertEqual(fixture.runner.calls.map(\.arguments).filter { $0.first == "rm" }, count == 0 ? [] : [command])
            XCTAssertEqual(result.done, count == 2)
            XCTAssertEqual(result.partialDeletion, count == 1 ? .init(deletedFolders: ["1"], keptFolders: ["1"]) : nil)
            if count > 0 {
                XCTAssertTrue(result.problems.isEmpty)
                XCTAssertFalse(result.deletionWasBlocked)
                XCTAssertEqual(result.freedBytes, 0)
            }
            if count == 1 { XCTAssertEqual(result.skippedItems, 1) }
        }
    }

    func testFailedBatchCountsOnlyConfirmedRemovals() throws {
        let list = ["container", "ls", "--all", "--no-trunc", "--format", "{{.ID}}"]
        for remaining in [nil, "invalid\n", stopped + "\n" + running + "\n", running + "\n", ""] {
            let fixture = try docker(), ctx = fixture.context()
            fixture.runner.outputs[containers] = .success(stopped + " exited\n" + running + " exited\n")
            let row = try XCTUnwrap(source.discover(ctx).first { $0.id == "docker:containers" })
            if let remaining { fixture.runner.outputs[list] = .success(remaining) }
            let result = source.perform(row, ctx)
            XCTAssertEqual(result.done, remaining == "")
            XCTAssertEqual(result.partialDeletion, remaining == running + "\n"
                ? .init(deletedFolders: ["1"], keptFolders: ["1"]) : nil)
            XCTAssertEqual(fixture.runner.calls.last?.arguments, list)
        }
    }

    func testFailedImageBatchRechecksTheSameDaemon() throws {
        for changed in [false, true] {
            let fixture = try docker()
            var ctx = fixture.context(), local = source
            var listener = "/Applications/Docker.app/Contents/MacOS/com.docker.backend"
            local.socketListener = { _, _ in listener }
            let other = "sha256:" + String(repeating: "e", count: 64)
            fixture.runner.outputs[images] = .success(unused + "\n" + unused + "\n" + other + "\n")
            let row = try XCTUnwrap(local.discover(ctx).first { $0.id == "docker:images" })
            ctx.deletionProgress = { _ in
                fixture.runner.outputs[self.everyImage] = .success(self.unused + "\n" + self.unused + "\n")
                if changed { listener = "/usr/bin/ssh" }
            }
            let result = local.perform(row, ctx)
            XCTAssertFalse(result.done)
            XCTAssertEqual(result.partialDeletion, changed ? nil : .init(deletedFolders: ["1"], keptFolders: ["1"]))
            XCTAssertEqual(fixture.runner.calls.filter { $0.arguments == images }.count, 2)
            XCTAssertEqual(fixture.runner.calls.filter { $0.arguments == everyImage }.count, changed ? 0 : 1)
            XCTAssertEqual(fixture.runner.calls.filter { $0.arguments.contains("rm") }.map(\.arguments),
                           [["image", "rm", "--no-prune", unused, other]])
        }
    }

    private let tags = ["image", "ls", "--no-trunc", "--format", "{{.ID}} {{.Repository}}:{{.Tag}}"]
    private let web = "sha256:" + String(repeating: "e", count: 64)
    private let api = "sha256:" + String(repeating: "f", count: 64)
    private let webTags = ["registry:5000/team/web:1.2", "web:latest"]
    private let apiTags = ["api:1", "api:2", "api:latest"]

    /// `unused` has one tag, `web` two and `api` three.
    private func dockerWithTags() throws -> DeveloperCleanupFixture {
        let fixture = try docker()
        setImages(fixture, [(used, ["base:1"]), (unused, ["old:1"]), (web, webTags.reversed()), (api, apiTags)])
        for command in [[unused], webTags, apiTags] { fixture.runner.outputs[["image", "rm", "--no-prune"] + command] = .success("") }
        return fixture
    }

    private func setImages(_ fixture: DeveloperCleanupFixture, _ list: [(id: String, tags: [String])]) {
        fixture.runner.outputs[images] = .success(list.flatMap { image in image.tags.map { _ in image.id + "\n" } }.joined())
        fixture.runner.outputs[everyImage] = fixture.runner.outputs[images]
        fixture.runner.outputs[tags] = .success(list.flatMap { image in image.tags.map { image.id + " " + $0 + "\n" } }.joined())
    }

    private func removals(_ fixture: DeveloperCleanupFixture) -> [[String]] {
        fixture.runner.calls.map(\.arguments).filter { $0.contains("rm") }.map { Array($0.dropFirst(3)) }
    }

    func testImageWithSeveralTagsIsRemovedByAllOfThemAndCountsOnce() throws {
        let single = try docker(), fixture = try dockerWithTags(), ctx = fixture.context()
        let plain = try XCTUnwrap(source.discover(single.context()).first { $0.id == "docker:images" })
        let row = try XCTUnwrap(source.discover(ctx).first { $0.id == "docker:images" })
        XCTAssertEqual(row.estimate, plain.estimate)
        guard case let .commands(commands) = row.operation else { return XCTFail() }
        XCTAssertEqual(commands.map(\.imageID), [nil, web, api])
        XCTAssertEqual(CleanupConfirmation(offers: [row], worktrees: [], total: .init(freed: 0)).imageTags,
                       [webTags, apiTags].map { $0.joined(separator: ", ") })
        let result = source.perform(row, ctx)
        XCTAssertTrue(result.done)
        XCTAssertEqual(result.freedBytes, 0)
        XCTAssertEqual(removals(fixture), [[unused], webTags, apiTags])
        XCTAssertFalse(fixture.runner.calls.contains { $0.arguments.contains("--force") || $0.arguments.contains("-f") })
    }

    func testChangedTagListKeepsTheWholeImage() throws {
        let base = (used, ["base:1"]), old = (unused, ["old:1"])
        let changes: [[(id: String, tags: [String])]] = [
            [base, old, (web, webTags + ["web:new"]), (api, apiTags)],
            [base, old, (web, [webTags[1]]), (api, apiTags)],
            // One tag, or all of them, now names another image.
            [base, old, (web, [webTags[0], "web:old"]), (stoppedImage, [webTags[1]]), (api, apiTags)],
            [base, old, (web, ["<none>:<none>"]), (stoppedImage, webTags), (api, apiTags)]
        ]
        for change in changes {
            let fixture = try dockerWithTags(), ctx = fixture.context()
            let row = try XCTUnwrap(source.discover(ctx).first { $0.id == "docker:images" })
            setImages(fixture, change)
            let result = source.perform(row, ctx)
            XCTAssertEqual(removals(fixture), [[unused], apiTags])
            XCTAssertFalse(result.done)
            // The new scan cannot keep the old mark.
            let fresh = try XCTUnwrap(source.discover(ctx).first { $0.id == "docker:images" })
            XCTAssertFalse(fresh.staysWithin(row))
        }
    }

    func testKeptImageThatDockerNoLongerListsIsNotReportedAsDeleted() throws {
        let fixture = try dockerWithTags()
        var ctx = fixture.context()
        let row = try XCTUnwrap(source.discover(ctx).first { $0.id == "docker:images" })
        // Both tags of `web` moved to a new image. Docker lists the old one only with --all.
        setImages(fixture, [(used, ["base:1"]), (unused, ["old:1"]), (stoppedImage, webTags), (api, apiTags)])
        var removing = 0
        ctx.deletionProgress = {
            guard case .phase = $0 else { return }
            removing += 1
            guard removing == 2 else { return }
            self.setImages(fixture, [(self.used, ["base:1"]), (self.stoppedImage, self.webTags)])
            fixture.runner.outputs[self.everyImage] = .success([self.used, self.stoppedImage, self.web].map { $0 + "\n" }.joined())
        }
        let result = source.perform(row, ctx)
        XCTAssertEqual(removals(fixture), [[unused], apiTags])
        XCTAssertFalse(result.done)
        XCTAssertEqual(result.skippedItems, 1)
        XCTAssertEqual(result.partialDeletion, .init(deletedFolders: ["2"], keptFolders: ["1"]))
    }

    private var stoppedImage: String { "sha256:" + String(repeating: "9", count: 64) }

    func testUnreadableTagsKeepTheCommandByID() throws {
        let lists: [String?] = [nil, web + " web:latest\n", web + " web:latest\n" + web + " team/web:<none>\n",
                                web + " web:latest\n" + web + " --force:latest\n", web + " web:latest\n" + web + " sha256:abc\n"]
        for list in lists {
            let fixture = try docker(), ctx = fixture.context()
            fixture.runner.outputs[images] = .success(used + "\n" + web + "\n" + web + "\n")
            if let list { fixture.runner.outputs[tags] = .success(list) }
            let row = try XCTUnwrap(source.discover(ctx).first { $0.id == "docker:images" })
            XCTAssertEqual(row.operation, .commands([.init(executable: "/fake/bin/docker", arguments: ["image", "rm", "--no-prune", web],
                timeout: 120, extraEnvironment: ["DOCKER_HOST": "unix://" + fixture.home.path + "/.docker/run/docker.sock"])]))
            // Tags that become readable later were never shown.
            fixture.runner.outputs[tags] = .success(web + " web:1\n" + web + " web:latest\n")
            XCTAssertFalse(source.perform(row, ctx).done)
            XCTAssertTrue(removals(fixture).isEmpty)
        }
    }

    func testImageThatBecomesUsedOrChangesMidwayLosesNoTag() throws {
        let late = String(repeating: "1", count: 64)
        let changes: [(DeveloperCleanupFixture) -> Void] = [
            { fixture in // Even a stopped container keeps the image.
                fixture.runner.outputs[self.containers] = .success(self.stopped + " exited\n" + late + " exited\n")
                fixture.runner.outputs[self.references + [late, self.stopped]] = .success(self.api + "\n" + self.used + "\n")
            },
            { self.setImages($0, [(self.used, ["base:1"]), (self.api, ["api:1", "api:2"]), (self.stoppedImage, ["api:latest"])]) },
            { $0.runner.outputs[self.containers] = .failure() }
        ]
        for change in changes {
            let fixture = try dockerWithTags()
            var ctx = fixture.context()
            let row = try XCTUnwrap(source.discover(ctx).first { $0.id == "docker:images" })
            // Runs right before each removal: the third one is `api`.
            var removals = 0
            ctx.deletionProgress = {
                guard case .phase = $0 else { return }
                removals += 1
                guard removals == 2 else { return }
                self.setImages(fixture, [(self.used, ["base:1"]), (self.api, self.apiTags)])
                change(fixture)
            }
            let result = source.perform(row, ctx)
            XCTAssertEqual(self.removals(fixture), [[unused], webTags])
            XCTAssertFalse(result.done)
            XCTAssertEqual(result.skippedItems, 1)
            XCTAssertEqual(result.partialDeletion?.deletedFolders, ["2"])
        }
    }

    func testStoppingOrFailingHalfwayKeepsTheRestAndSaysWhy() throws {
        for cancelled in [true, false] {
            let fixture = try dockerWithTags()
            var ctx = fixture.context(), stop = false, removing = 0
            ctx.isCancelled = { stop }
            let row = try XCTUnwrap(source.discover(ctx).first { $0.id == "docker:images" })
            ctx.deletionProgress = {
                guard case .phase = $0 else { return }
                removing += 1
                guard removing == 2 else { return }
                if cancelled { stop = true } else { fixture.runner.outputs[self.containers] = .failure() }
            }
            let result = source.perform(row, ctx)
            // The runner is not called again once cancelled.
            XCTAssertEqual(removals(fixture), cancelled ? [[unused]] : [[unused], webTags])
            XCTAssertFalse(result.done)
            XCTAssertEqual(result.problems, [cancelled ? tx("Docker: the operation was canceled.", "Docker: se canceló la operación.")
                : tx("Docker: could not complete the operation.", "Docker: no se pudo completar la operación.")])
        }
    }

    func testImageRefusedByDockerDoesNotHoldBackTheTaggedOnes() throws {
        let fixture = try dockerWithTags()
        var ctx = fixture.context()
        fixture.runner.outputs[["image", "rm", "--no-prune", unused]] = .failure()
        fixture.runner.outputs[["image", "rm", "--no-prune"] + apiTags] = .failure()
        let row = try XCTUnwrap(source.discover(ctx).first { $0.id == "docker:images" })
        var removals = 0
        ctx.deletionProgress = {
            guard case .phase = $0 else { return }
            removals += 1
            // `api` lost a tag before Docker refused the rest: the image is still there, so it counts as kept.
            if removals == 3 { self.setImages(fixture, [(self.used, ["base:1"]), (self.unused, ["old:1"]), (self.api, ["api:2"])]) }
        }
        let result = source.perform(row, ctx)
        XCTAssertEqual(self.removals(fixture), [[unused], webTags, apiTags])
        XCTAssertFalse(result.done)
        XCTAssertEqual(result.skippedItems, 2)
        XCTAssertEqual(result.partialDeletion, .init(deletedFolders: ["1"], keptFolders: ["2"]))
    }

    func testForwardedDaemonAfterARefusalStopsTheTaggedImages() throws {
        let fixture = try dockerWithTags()
        var ctx = fixture.context(), local = source
        var listener = "/Applications/Docker.app/Contents/MacOS/com.docker.backend"
        local.socketListener = { _, _ in listener }
        fixture.runner.outputs[["image", "rm", "--no-prune", unused]] = .failure()
        let row = try XCTUnwrap(local.discover(ctx).first { $0.id == "docker:images" })
        ctx.deletionProgress = { _ in listener = "/usr/bin/ssh" }
        let result = local.perform(row, ctx)
        XCTAssertEqual(removals(fixture), [[unused]])
        XCTAssertFalse(result.done)
        XCTAssertFalse(result.deletionWasBlocked)
        XCTAssertEqual(result.problems.count, 1)
    }

    func testFailedSecondBatchReportsFirstBatchAsDeleted() throws {
        let fixture = try docker()
        let ctx = fixture.context()
        let ids = (0...128).map { String(format: "%064x", $0) }
        fixture.runner.outputs[containers] = .success(ids.map { $0 + " exited\n" }.joined())
        fixture.runner.outputs[["rm"] + ids.prefix(128)] = .success("")
        let row = try XCTUnwrap(source.discover(ctx).first { $0.id == "docker:containers" })
        let result = source.perform(row, ctx)
        XCTAssertEqual(fixture.runner.calls.filter { $0.arguments.first == "rm" }.count, 2)
        XCTAssertFalse(result.done)
        XCTAssertEqual(result.freedBytes, 0)
        XCTAssertEqual(result.skippedItems, 1)
        XCTAssertEqual(result.partialDeletion?.deletedFolders, ["128"])
        XCTAssertEqual(result.partialDeletion?.keptFolders, [try XCTUnwrap(result.problems.first)])
    }

    func testCancelingBetweenImagesLeavesTheRestNotRun() throws {
        let fixture = try dockerWithTags()
        var ctx = fixture.context()
        let row = try XCTUnwrap(source.discover(ctx).first { $0.id == "docker:images" })
        fixture.runner.after[["image", "rm", "--no-prune", unused]] = { _ in
            self.setImages(fixture, [(self.used, ["base:1"]), (self.web, self.webTags), (self.api, self.apiTags)])
        }
        ctx.stopRequested = { !self.removals(fixture).isEmpty }
        let result = source.perform(row, ctx)
        XCTAssertEqual(removals(fixture), [[unused]])
        XCTAssertFalse(result.done)
        XCTAssertEqual(result.problems, [])
        XCTAssertEqual(result.skippedItems, 0)
        XCTAssertEqual(result.partialDeletion, .init(deletedFolders: ["1"], keptFolders: [], notRun: "2"))
    }

    func testCreditsWhatDockerSaysItFreed() throws {
        let fixture = try docker()
        func line(_ size: String, _ reclaimable: String) -> String {
            #"{"Type":"Images","Size":"\#(size)","Reclaimable":"\#(reclaimable)"}"# + "\n"
        }
        fixture.runner.outputs[df] = .success(line("5GB", "2GB (40%)"))
        let ctx = fixture.context()
        let row = try XCTUnwrap(source.discover(ctx).first { $0.id == "docker:images" })
        XCTAssertEqual(row.estimate?.bytes, 2_000_000_000)
        fixture.runner.after[["image", "rm", "--no-prune", unused]] = { runner in
            runner.outputs[self.df] = .success(line("3.5GB", "500MB (14%)"))
        }
        let result = source.perform(row, ctx)
        XCTAssertTrue(result.done)
        XCTAssertEqual(result.freedBytes, 1_500_000_000)
        XCTAssertFalse(result.warnings.isEmpty)
    }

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

    func testConventionalSocketNeedsLocalListenerAndMatchingGuest() throws {
        let fixture = try docker()
        let approved = try XCTUnwrap(source.discover(fixture.context()).first { $0.id == "docker:containers" })
        XCTAssertTrue(approved.isSelectable)
        var forwarded = source
        forwarded.socketListener = { _, _ in "/usr/bin/ssh" }
        XCTAssertFalse(forwarded.perform(approved, fixture.context()).done)
        forwarded.socketListener = { _, _ in nil }
        XCTAssertTrue(forwarded.discover(fixture.context()).isEmpty)
        XCTAssertFalse(forwarded.perform(approved, fixture.context()).done)
        let previous = fixture.runner.outputs[info]
        fixture.runner.outputs[info] = .success(#""remote" "Linux""#)
        XCTAssertTrue(source.discover(fixture.context()).isEmpty)
        XCTAssertFalse(source.perform(approved, fixture.context()).done)
        fixture.runner.outputs[info] = previous
        let colima = fixture.home.path + "/.colima/work/docker.sock"
        fixture.runner.outputs[inspect] = .success("\"" + "unix://" + colima + "\"")
        XCTAssertTrue(source.discover(fixture.context()).isEmpty)
        XCTAssertFalse(fixture.runner.calls.contains { $0.arguments.contains("prune") })
    }

    func testAlternateRuntimesAreOmitted() throws {
        let f = try DeveloperCleanupFixture()
        for tool in ["podman", "limactl", "finch"] { f.locator.executables[tool] = "/tools/" + tool }
        let rows = source.discover(f.context())
        XCTAssertTrue(rows.isEmpty)
        XCTAssertTrue(f.runner.calls.isEmpty)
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
            "Images": 1_250_000_000, "Build Cache": 600_500_000, "Local Volumes": 9_000_000_000, "Containers": 850_000_000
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

    func testBuildCacheNeverPrunesVolumesOrContainers() throws {
        let fixture = try docker()
        let ctx = fixture.context()
        let rows = source.discover(ctx)
        let cache = try XCTUnwrap(rows.first { $0.id == "docker:buildCache" })
        XCTAssertEqual(rows.map(\.id), ["docker:containers", "docker:images", "docker:buildCache", "docker:volumes"])
        fixture.runner.outputs[["builder", "prune", "-a", "-f"]] = .success("Total reclaimed space: 12.5MB\n")
        let execution = try XCTUnwrap(CleanupEngine(sources: [source]).performMeasured([cache], ctx).first)
        XCTAssertFalse(execution.result.done)
        XCTAssertEqual(execution.freed, 0, "Space reclaimed inside Docker is not host disk space")

        // Only the documented read-only accounting query may use the system namespace.
        let mutations = fixture.runner.calls.map(\.arguments).filter { $0.contains("rm") || $0.contains("prune") }
        XCTAssertTrue(mutations.isEmpty)
        XCTAssertTrue(mutations.flatMap { $0 }.allSatisfy { !$0.contains("volume") && !$0.contains("container") && !$0.contains("system") })
        XCTAssertTrue(fixture.runner.calls.filter { $0.arguments != inspect }.allSatisfy {
            $0.extraEnvironment["DOCKER_HOST"] == "unix://" + WorktreeCleanupCore.realPath(fixture.home.path) + "/.docker/run/docker.sock"
        })
    }

    func testPermanentDataRequiresReviewAndOnlyReclaimableBytesCount() throws {
        let fixture = try docker()
        let ctx = fixture.context()
        let rows = source.discover(ctx)
        let cache = try XCTUnwrap(rows.first { $0.id == "docker:buildCache" })
        XCTAssertEqual(rows.map(\.id), ["docker:containers", "docker:images", "docker:buildCache", "docker:volumes"])
        XCTAssertEqual(cache.safety, .showOnly)
        XCTAssertFalse(cache.isRecommended)
        XCTAssertEqual(rows.compactMap { $0.estimate?.bytes }, [850_000_000, 1_250_000_000, 600_500_000, 9_000_000_000])
        XCTAssertTrue(rows.allSatisfy { $0.title.contains("Docker Desktop") })
        for row in [rows[0], rows[1], rows[3]] {
            XCTAssertFalse(row.isRecommended)
            XCTAssertNotNil(row.warning)
            XCTAssertEqual(row.isSelectable, row.id != "docker:volumes")
        }
        XCTAssertEqual(source.measure(cache, ctx), .init(bytes: 600_500_000, kind: .upTo))
    }

    func testLocalRuntimesWithVerifiedListenersAndSocketFallback() throws {
        for (path, listener, guest) in [
            (".colima/default", "/opt/homebrew/bin/limactl", #""colima" "Ubuntu""#),
            (".orbstack/run", "/Applications/OrbStack.app/Contents/MacOS/OrbStack", #""orbstack" "OrbStack""#)
        ] {
            let fixture = try docker()
            let socket = try fixture.directory(path).appendingPathComponent("docker.sock")
            try Data().write(to: socket)
            fixture.runner.outputs[inspect] = .failure()
            fixture.runner.outputs[info] = .success(guest)
            var local = source
            local.socketListener = { _, _ in listener }
            let rows = local.discover(fixture.context())
            XCTAssertEqual(rows.count, 4)
            XCTAssertTrue(rows.allSatisfy { $0.identities[socket.path] != nil })
            XCTAssertTrue(rows.allSatisfy { $0.title.contains(path.hasPrefix(".colima") ? "Colima" : "OrbStack") })
            XCTAssertFalse(fixture.runner.calls.contains { $0.arguments.contains("prune") })
        }
    }

    func testUnknownDefaultSocketNeverFallsBackToAnotherEngine() throws {
        let fixture = try docker()
        var local = source
        local.defaultSocketExists = { true }
        local.resolveSocket = { $0 == "/var/run/docker.sock" ? fixture.home.path + "/unrecognized.sock" : $0 }
        fixture.runner.outputs[inspect] = .success(#""unix:///var/run/docker.sock""#)
        XCTAssertTrue(local.discover(fixture.context()).isEmpty)
        fixture.runner.outputs[inspect] = .failure()
        XCTAssertTrue(local.discover(fixture.context()).isEmpty)
        XCTAssertEqual(fixture.runner.calls.map(\.arguments), [inspect, inspect])
    }

    func testVolumesNeverPrunedAndNewlyUnusedObjectsNotRemoved() throws {
        let fixture = try docker()
        let ctx = fixture.context()
        let rows = source.discover(ctx)
        let late = String(repeating: "e", count: 64)
        fixture.runner.outputs[containers] = .success(stopped + " exited\n" + running + " exited\n" + late + " exited\n")
        fixture.runner.outputs[references + [stopped, running, late]] = .success(String(repeating: used + "\n", count: 3))
        fixture.runner.outputs[volumes] = .success("late\ndata\n")
        fixture.runner.outputs[creation + ["data", "late"]] = .success("data " + created + "\nlate " + created + "\n")
        for id in ["docker:containers", "docker:volumes", "docker:images"] {
            if id == "docker:images" {
                // Removing containers made a formerly referenced image eligible.
                fixture.runner.outputs[containers] = .success("")
            }
            let row = try XCTUnwrap(rows.first { $0.id == id })
            XCTAssertEqual(source.perform(row, ctx).done, id != "docker:volumes")
        }
        let mutations = fixture.runner.calls.map(\.arguments).filter { $0.contains("prune") || $0.contains("rm") }
        XCTAssertEqual(mutations, [["rm", stopped], ["image", "rm", "--no-prune", unused]])
    }

    func testOnlyStillEligibleSubsetRunsAndChangedVolumeLosesApproval() throws {
        let fixture = try docker()
        let ctx = fixture.context()
        fixture.runner.outputs[volumes] = .success("data\nother\n")
        fixture.runner.outputs[creation + ["data", "other"]] = .success("data " + created + "\nother " + created + "\n")
        let approved = try XCTUnwrap(source.discover(ctx).last)
        let model = CleanupModel()
        model.rows = [approved]
        model.setSelected(approved.id, true)
        XCTAssertFalse(model.selected.contains(approved.id))

        fixture.runner.outputs[creation + ["data", "other"]] = .success("data " + created + "\nother 2026-03-01T00:00:00Z\n")
        model.rows = source.discover(ctx)
        model.restoreChoices()
        XCTAssertFalse(model.selected.contains(approved.id))
        let result = source.perform(approved, ctx)
        XCTAssertFalse(result.done)
        XCTAssertFalse(result.problems.isEmpty)
        XCTAssertFalse(fixture.runner.calls.contains { $0.arguments.contains("rm") })
    }

    func testLiveObjectsAndRecreatedVolumeWithSameNameAreKept() throws {
        let fixture = try docker()
        let ctx = fixture.context()
        let rows = source.discover(ctx)
        fixture.runner.outputs[containers] = .success(stopped + " running\n" + running + " exited\n")
        fixture.runner.outputs[references + [stopped, running]] = .success(unused + "\n" + unused + "\n")
        fixture.runner.outputs[creation + ["data"]] = .success("data 2026-02-01T00:00:00Z\n")
        for row in rows where row.id != "docker:buildCache" {
            XCTAssertFalse(source.perform(row, ctx).done)
        }
        fixture.runner.outputs[volumes] = .success("")
        XCTAssertFalse(source.perform(try XCTUnwrap(rows.last), ctx).done)
        XCTAssertFalse(fixture.runner.calls.contains { $0.arguments.contains("prune") || $0.arguments.contains("rm") })
    }

    func testMalformedOrTruncatedInventoryFailsClosed() throws {
        let fixture = try docker()
        fixture.runner.outputs[volumes] = .success("--force\n")
        fixture.runner.outputs[containers] = .success("abc exited\n")
        XCTAssertEqual(source.discover(fixture.context()).map(\.id), ["docker:buildCache"])
        fixture.runner.outputs[containers] = .success(stopped + " exited\n" + running + " running\n")
        fixture.runner.outputs[references + [stopped, running]] = .success(used + "\n")
        XCTAssertFalse(source.discover(fixture.context()).contains { $0.id == "docker:images" })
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
            inspect: .success("\"unix://" + socket.path + "\""), info: .success(#""docker-desktop" "Docker Desktop""#), df: .success(usage),
            containers: .success(stopped + " exited\n" + running + " running\n"),
            images: .success(used + "\n" + unused + "\n" + unused + "\n"),
            references + [stopped, running]: .success(used + "\n" + used + "\n"),
            volumes: .success("data\n"),
            creation + ["data"]: .success("data " + created + "\n"),
            ["rm", stopped]: .success(""),
            ["image", "rm", "--no-prune", unused]: .success(""),
            ["volume", "rm", "data"]: .success(""),
            ["builder", "prune", "-a", "-f"]: .success("")
        ]
        return fixture
    }
}
