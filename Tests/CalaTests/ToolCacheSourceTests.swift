import Foundation
import XCTest
@testable import Cala

final class ToolCacheSourceTests: XCTestCase {
    private var home: URL!
    private var runner: FakeRunner!
    private var source: ToolCacheSource!

    override func setUpWithError() throws {
        let temporary = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(temporary) }
        home = URL(fileURLWithPath: String(cString: temporary), isDirectory: true)
            .appendingPathComponent("cala-tool-cache-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        runner = FakeRunner()
        source = ToolCacheSource()
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: home)
    }

    func testNoToolsNoRows() throws {
        try directory(".cargo/registry/cache")
        try directory("Library/Caches/CocoaPods")

        XCTAssertTrue(source.discover(context()).isEmpty)
        XCTAssertTrue(runner.calls.isEmpty)
    }

    func testNpmUsesReportedCacheAndOfficialCommand() throws {
        let cache = try directory("custom/npm/_cacache")
        runner.respond("npm", ["config", "get", "cache"], [.success(home.path + "/custom/npm\n")])
        let clean = ["cache", "clean", "--force", "--cache", home.path + "/custom/npm"]
        runner.respond("npm", clean, [.success()])
        let ctx = context(["npm"])

        let row = try XCTUnwrap(source.discover(ctx).only)
        XCTAssertEqual(row.paths, [cache])
        XCTAssertEqual(row.measureRoots, [cache])
        XCTAssertEqual(source.measure(row, ctx)?.kind, .exact)
        XCTAssertTrue(row.isRecommended)
        assertCommand(row, "npm", clean, timeout: 120)
        XCTAssertEqual(source.perform(row, ctx), CleanupRunResult(rowID: row.id, done: true))
        XCTAssertEqual(runner.calls.map(\.command.arguments), [
            ["config", "get", "cache"], ["config", "get", "cache"], clean
        ])
        XCTAssertEqual(runner.calls.map(\.command.timeout), [10, 10, 120])
        for call in runner.calls {
            XCTAssertEqual(call.command.extraEnvironment, Self.fixedEnvironment)
            XCTAssertEqual(call.environment["HOME"], home.path)
            XCTAssertTrue(Self.fixedEnvironment.allSatisfy { call.environment[$0.key] == $0.value })
            XCTAssertTrue(call.cwdWasEmpty)
            XCTAssertEqual(call.cwdPermissions, 0o700)
            XCTAssertNotEqual(call.cwd, home.path)
        }
    }

    func testNpxBusyHashKept() throws {
        let busyHash = try directory("npm/_npx/a13d/node_modules/pkg")
        let otherHash = try directory("npm/_npx/f24e/node_modules/pkg")
        let root = home.path + "/npm/_npx"
        runner.respond("npm", ["config", "get", "cache"], [.success(home.path + "/npm\n")])
        runner.respond("npm", ["cache", "npx", "ls", "--cache", home.path + "/npm"], [.success("a13d: first\nf24e: second\n")])
        var busy = [busyHash, root + "-other/unrelated"]
        let ctx = context(["npm", "npx"], busy: { busy })

        let row = try XCTUnwrap(source.discover(ctx).only)
        XCTAssertEqual(row.id, "toolCaches:npx")
        XCTAssertEqual(row.measureExcluding, [root + "/a13d"])
        assertCommand(row, "npm", ["cache", "npx", "rm", "f24e", "--cache", home.path + "/npm"], timeout: 120)
        XCTAssertTrue(row.isRecommended)

        busy = [otherHash]
        XCTAssertFalse(source.perform(row, ctx).done)
        XCTAssertFalse(runner.calls.contains { $0.command.arguments.contains("rm") })
    }

    func testNpxOnlyDeletesHashesUnusedInBothScans() throws {
        let previouslyBusy = try writeFile("npm/_npx/aaa/package.json")
        let nowBusy = try writeFile("npm/_npx/bbb/package.json")
        _ = try writeFile("npm/_npx/ccc/package.json")
        let args = ["cache", "npx", "rm", "ccc", "--cache", home.path + "/npm"]
        runner.respond("npm", args, [.success("")])
        runner.respond("npm", ["config", "get", "cache"], [.success(home.path + "/npm")])
        runner.respond("npm", ["cache", "npx", "ls", "--cache", home.path + "/npm"], [.success("aaa: first\nbbb: second\nccc: third\n")])
        var busy = [previouslyBusy]
        let ctx = context(["npm", "npx"], busy: { busy })
        let row = try XCTUnwrap(source.discover(ctx).only)
        busy = [nowBusy]
        XCTAssertTrue(source.perform(row, ctx).done)
        XCTAssertEqual(FileManager.default.contents(atPath: previouslyBusy), Data("fixture".utf8))
        XCTAssertEqual(FileManager.default.contents(atPath: nowBusy), Data("fixture".utf8))
        XCTAssertEqual(runner.calls.filter { $0.command.arguments.contains("rm") }.map(\.command.arguments), [args])
    }

    func testUnverifiedNpxEntriesStayViewOnly() throws {
        _ = try writeFile("npm/_npx/aaa/draft")
        runner.respond("npm", ["config", "get", "cache"], [.success(home.path + "/npm")])
        runner.respond("npm", ["cache", "npx", "ls", "--cache", home.path + "/npm"],
                       [.failure("unsupported"), .success("aaa: (unknown)")])
        let ctx = context(["npm", "npx"])
        for _ in 0..<2 {
            let row = try XCTUnwrap(source.discover(ctx).only)
            XCTAssertEqual(row.operation, .none)
            XCTAssertFalse(source.perform(row, ctx).done)
        }
    }

    func testToolReportingHomeRootOrAncestorIsRejected() throws {
        try directory("_cacache")
        for path in [home.path, home.deletingLastPathComponent().path, "/", "~", home.path + "/.."] {
            runner.respond("npm", ["config", "get", "cache"], [.success(path + "\n")])
            XCTAssertTrue(source.discover(context(["npm"])).isEmpty, path)
        }
    }

    func testTimedOutQueryHidesRowAndReturns() throws {
        try directory("npm/_cacache")
        let uvPath = try directory("uv")
        let ctx = context(["npm", "uv"])
        runner.respond("npm", ["config", "get", "cache"], [
            .init(status: 0, stdout: home.path + "/npm", stderr: "", timedOut: true, launchFailed: false)
        ])
        runner.respond("uv", ["cache", "dir"], [.success(uvPath + "\n")])

        XCTAssertEqual(source.discover(ctx).map(\.id), ["toolCaches:uv"])
        XCTAssertEqual(runner.calls.first { $0.command.executable == FakeLocator.path("npm") }?.command.timeout, 10)
    }

    func testPipCacheDisabledHidden() throws {
        let path = try directory("pip")
        let message = "ERROR: pip cache commands can not function since cache is disabled."
        runner.respond("pip3", ["cache", "dir"], [
            .failure(message), .init(status: 0, stdout: path, stderr: message, timedOut: false, launchFailed: false)
        ])
        runner.respond("pip", ["cache", "dir"], [.success(path)])
        let ctx = context(["pip3", "pip"])

        XCTAssertTrue(source.discover(ctx).isEmpty)
        XCTAssertTrue(source.discover(ctx).isEmpty)
        XCTAssertEqual(runner.calls.map(\.command.executable), [FakeLocator.path("pip3"), FakeLocator.path("pip3")])
    }

    func testYarnClassicVsBerry() throws {
        let classic = try directory("yarn-classic")
        let berry = try directory("yarn-berry")
        let ctx = context(["yarn"])
        runner.respond("yarn", ["--version"], [.success("1.22.22\n"), .success("4.5.1\n")])
        runner.respond("yarn", ["cache", "dir"], [.success(classic + "\n")])
        runner.respond("yarn", ["config", "get", "cacheFolder"], [.success(berry + "\n")])

        let classicRow = try XCTUnwrap(source.discover(ctx).only)
        XCTAssertEqual(classicRow.paths, [classic])
        assertCommand(classicRow, "yarn", ["cache", "clean", "--cache-folder", classic], timeout: 300)
        XCTAssertEqual(source.measure(classicRow, ctx)?.kind, .upTo)
        let berryRow = try XCTUnwrap(source.discover(ctx).only)
        XCTAssertEqual(berryRow.paths, [berry])
        assertCommand(berryRow, "yarn", ["cache", "clean"], timeout: 300, environment: [
            "YARN_CACHE_FOLDER": berry, "YARN_ENABLE_GLOBAL_CACHE": "false", "YARN_ENABLE_MIRROR": "false"
        ])
        XCTAssertEqual(source.measure(berryRow, ctx)?.kind, .upTo)
        XCTAssertEqual(runner.calls.map(\.command.arguments), [
            ["--version"], ["cache", "dir"], ["--version"], ["config", "get", "cacheFolder"]
        ])
    }

    func testYarnCommandRefusesPersonalFolderInsideVersionDirectory() throws {
        let document = try writeFile("yarn/v6/personal/Report.docx")
        runner.respond("yarn", ["--version"], [.success("1.22")])
        runner.respond("yarn", ["cache", "dir"], [.success(home.path + "/yarn")])
        let ctx = context(["yarn"])
        let row = try XCTUnwrap(source.discover(ctx).only)
        XCTAssertEqual(row.operation, .none)
        XCTAssertFalse(source.perform(row, ctx).done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: document))
    }

    func testBrewDryRunParsed() throws {
        let path = try directory("brew")
        runner.respond("brew", ["--cache"], [.success(path + "\n")])
        runner.respond("brew", ["cleanup", "-n", "-s"], [
            .success("Would remove: object\n==> This operation would free approximately 512KB of disk space.\n"),
            .success("==> This operation would free approximately 1.25 MB of disk space.\n"),
            .init(status: 0, stdout: "", stderr: "This operation would free approximately 2.5GB of disk space.", timedOut: false, launchFailed: false),
            .failure("unavailable")
        ])
        let ctx = context(["brew"])

        let row = try XCTUnwrap(source.discover(ctx).only)
        XCTAssertEqual(row.paths, [path])
        XCTAssertEqual(row.operation, .none)
        XCTAssertEqual(row.safety, .showOnly)
        XCTAssertFalse(source.perform(row, ctx).done)
        XCTAssertFalse(row.isRecommended)
        XCTAssertEqual(row.detail, calendarText("Use brew cleanup if you want. It also removes older installed versions.",
                                                "Usa brew cleanup si quieres; también quita versiones antiguas instaladas"))
        for bytes: Int64 in [524_288, 1_310_720, 2_684_354_560] {
            XCTAssertEqual(source.measure(row, ctx), .init(bytes: bytes, kind: .reported))
        }
        XCTAssertEqual(source.measure(row, ctx)?.kind, .upTo)
        XCTAssertEqual(runner.calls.map(\.command.timeout), [10, 60, 60, 60, 60])
    }

    func testBrewDisablesAutoremoveForEstimateAndExecution() throws {
        let path = try directory("brew")
        let ctx = context(["brew"], variables: ["HOMEBREW_NO_AUTOREMOVE": "0", "HOMEBREW_CACHE": home.path + "/other"])
        runner.respond("brew", ["--cache"], [.success(path)])
        runner.respond("brew", ["cleanup", "-n", "-s"], [.success("This operation would free approximately 2 MB.")])
        runner.respond("brew", ["cleanup", "-s"], [.success()])
        let row = try XCTUnwrap(source.discover(ctx).only)
        XCTAssertEqual(source.measure(row, ctx)?.kind, .reported)
        XCTAssertFalse(source.perform(row, ctx).done)
        XCTAssertEqual(runner.calls.map(\.command.timeout), [10, 60])
        for call in runner.calls where call.command.arguments.first == "cleanup" {
            XCTAssertEqual(call.environment["HOMEBREW_CACHE"], path)
            XCTAssertEqual(call.environment["HOMEBREW_NO_AUTOREMOVE"], "1")
        }
    }

    func testGoModcacheNotRecommended() throws {
        let build = try directory("go-build")
        let modules = try directory("go modules")
        runner.respond("go", ["env", "GOCACHE", "GOMODCACHE"], [.success("\(build)\n\(modules)\n")])
        let ctx = context(["go"])
        let rows = source.discover(ctx)

        let buildRow = try XCTUnwrap(rows.first { $0.id == "toolCaches:go-build" })
        let modRow = try XCTUnwrap(rows.first { $0.id == "toolCaches:go-mod" })
        XCTAssertEqual(buildRow.paths, [build])
        XCTAssertEqual(modRow.paths, [modules])
        XCTAssertTrue(buildRow.isRecommended)
        XCTAssertEqual(modRow.safety, .safe)
        XCTAssertTrue(modRow.isSelectable)
        XCTAssertFalse(modRow.isRecommended)
        assertCommand(buildRow, "go", ["clean", "-cache"], timeout: 300, environment: ["GOCACHE": build])
        assertCommand(modRow, "go", ["clean", "-modcache"], timeout: 300, environment: ["GOMODCACHE": modules])
        XCTAssertEqual(source.measure(modRow, ctx)?.kind, .exact)
        XCTAssertEqual(runner.calls.count, 1)
    }

    func testMavenReviewNeverAuto() throws {
        let path = try directory("maven & cache")
        let version = "maven & cache/org/example/lib/1.2"
        let pom = try writeFile(version + "/lib-1.2.pom")
        let jar = try writeFile(version + "/lib-1.2.jar")
        let metadata = try writeFile(version + "/_remote.repositories")
        let checksum = try writeFile(version + "/lib-1.2.jar.sha1")
        try directory(".m2/repository")
        try writeSettings("${user.home}/maven &amp; cache")

        let row = try XCTUnwrap(source.discover(context()).only)
        XCTAssertEqual(row.paths, [path])
        XCTAssertEqual(row.operation, .removeItems([jar, pom]))
        XCTAssertEqual(row.measureRoots, [jar, pom])
        XCTAssertEqual(row.safety, .review)
        XCTAssertTrue(row.isSelectable)
        XCTAssertFalse(row.isRecommended)
        XCTAssertTrue(row.warning?.contains("mvn install") == true)
        XCTAssertTrue(source.perform(row, context()).done)
        for path in [pom, jar] { XCTAssertFalse(FileManager.default.fileExists(atPath: path)) }
        for path in [metadata, checksum] { XCTAssertEqual(FileManager.default.contents(atPath: path), Data("fixture".utf8)) }
        XCTAssertTrue(runner.calls.isEmpty)
    }

    func testGradleBusyBlocks() throws {
        let path = try directory("gradle home/caches")
        var busy = [path + "-other/daemon.lock"]
        let ctx = context(variables: ["GRADLE_USER_HOME": home.path + "/gradle home"], busy: { busy })
        let initial = try XCTUnwrap(source.discover(ctx).only)
        XCTAssertFalse(initial.isRecommended)
        XCTAssertEqual(initial.operation, .none)

        busy = [path + "/daemon.lock"]
        let active = try XCTUnwrap(source.discover(ctx).only)
        XCTAssertFalse(active.isSelectable)
        XCTAssertEqual(active.safety, .showOnly)
        XCTAssertFalse(source.perform(initial, ctx).done)
        XCTAssertTrue(runner.calls.isEmpty)
    }

    func testCargoOnlyRegistryCacheAndSrc() throws {
        let cache = try directory("cargo home/registry/cache")
        let src = try directory("cargo home/registry/src")
        let cargoHome = home.appendingPathComponent("cargo home")
        try directory("cargo home/bin")
        try directory("cargo home/registry/index")
        try Data("test fixture".utf8).write(to: cargoHome.appendingPathComponent("credentials.toml"))
        try Data("test fixture".utf8).write(to: cargoHome.appendingPathComponent("config.toml"))

        let row = try XCTUnwrap(source.discover(context(["cargo"], variables: ["CARGO_HOME": cargoHome.path])).only)
        XCTAssertEqual(row.paths, [cache, src])
        XCTAssertEqual(row.measureRoots, [cache, src])
        XCTAssertEqual(row.operation, .none)
        XCTAssertFalse(row.isRecommended)
        XCTAssertTrue(runner.calls.isEmpty)
    }

    func testCachePathWithSpacesAndNFDAccents() throws {
        let path = try directory("Cache café con espacios".decomposedStringWithCanonicalMapping)
        runner.respond("bun", ["pm", "cache"], [.success(path + "\n")])

        let row = try XCTUnwrap(source.discover(context(["bun"])).only)
        XCTAssertEqual(Array(row.paths[0].utf8), Array(path.utf8))
        assertCommand(row, "bun", ["pm", "cache", "rm"], timeout: 120, environment: ["BUN_INSTALL_CACHE_DIR": path])
    }

    func testZeroBytesNotSelectable() throws {
        let path = try directory("empty")
        runner.respond("brew", ["--cache"], [.success(path)])
        runner.respond("brew", ["cleanup", "-n", "-s"], [.success("This operation would free approximately 0B.")])
        let ctx = context(["brew"])

        var row = try XCTUnwrap(source.discover(ctx).only)
        row.estimate = try XCTUnwrap(source.measure(row, ctx))
        XCTAssertEqual(row.estimate, .init(bytes: 0, kind: .reported))
        XCTAssertFalse(row.isSelectable)
        XCTAssertFalse(row.isRecommended)
        XCTAssertFalse(source.perform(row, ctx).done)
        XCTAssertEqual(runner.calls.count, 2)
    }

    func testOtherVolumeIsShowOnly() throws {
        let path = try directory("npm/_cacache")
        let npmRoot = home.path + "/npm"
        runner.respond("npm", ["config", "get", "cache"], [.success(npmRoot)])
        let ctx = context(["npm"], sameVolume: { $0 != npmRoot })

        let row = try XCTUnwrap(source.discover(ctx).only)
        XCTAssertEqual(row.paths, [path])
        XCTAssertEqual(row.safety, .showOnly)
        XCTAssertEqual(row.operation, .none)
        XCTAssertFalse(row.isSelectable)
        XCTAssertFalse(row.autoMarkable)
        XCTAssertFalse(source.perform(row, ctx).done)
        XCTAssertEqual(runner.calls.count, 1)
    }

    func testUsrBinPip3IgnoredWithoutDeveloperTools() throws {
        let path = try directory("pip")
        runner.respond("pip", ["cache", "dir"], [.success(path)])
        let shim = ["pip3": "/usr/bin/pip3"]
        let ctx = context(overrides: shim)

        XCTAssertTrue(source.discover(ctx).isEmpty)
        XCTAssertTrue(runner.calls.isEmpty)
        let row = try XCTUnwrap(source.discover(context(["pip"], overrides: shim)).only)
        XCTAssertEqual(runner.calls.map(\.command.executable), [FakeLocator.path("pip")])
        assertCommand(row, "pip", ["cache", "purge", "--cache-dir", path], timeout: 120)
    }

    func testPerformRediscoversAndRefusesChangedRow() throws {
        try directory("old/_cacache")
        try directory("new/_cacache")
        runner.respond("npm", ["config", "get", "cache"], [.success(home.path + "/old"), .success(home.path + "/new")])
        let ctx = context(["npm"])

        let row = try XCTUnwrap(source.discover(ctx).only)
        let result = source.perform(row, ctx)
        XCTAssertFalse(result.done)
        XCTAssertFalse(result.problems.isEmpty)
        XCTAssertEqual(runner.calls.map(\.command.arguments), [["config", "get", "cache"], ["config", "get", "cache"]])
    }

    func testPnpmUVAndCocoaPodsOperations() throws {
        let pnpm = try directory("pnpm/store/v10")
        let uv = try directory("uv")
        let pods = try directory("Library/Caches/CocoaPods")
        runner.respond("pnpm", ["store", "path"], [.success(pnpm)])
        runner.respond("uv", ["cache", "dir"], [.success(uv)])
        let ctx = context(["pnpm", "uv", "pod"])

        let rows = source.discover(ctx)
        XCTAssertEqual(rows.map(\.paths), [[pnpm], [uv], [pods]])
        assertCommand(rows[0], "pnpm", ["store", "prune", "--config.cache-dir=.", "--store-dir", home.path + "/pnpm/store"], timeout: 600)
        assertCommand(rows[1], "uv", ["cache", "prune", "--cache-dir", uv], timeout: 300)
        assertCommand(rows[2], "pod", ["cache", "clean", "--all"], timeout: 120, environment: ["CP_CACHE_DIR": pods])
        XCTAssertEqual(rows.map { source.measure($0, ctx)?.kind }, [.upTo, .upTo, .exact])
        XCTAssertTrue(rows.allSatisfy(\.isRecommended))
    }

    func testPnpmRechecksStoreUseAfterConfirmationAndRefusesUnknownUsage() throws {
        let base = try directory("store")
        let store = try directory("store/v10")
        runner.respond("pnpm", ["store", "path"], [.success(store)])
        runner.respond("pnpm", ["store", "path", "--store-dir", base], [.success(store)])
        let clean = ["store", "prune", "--config.cache-dir=.", "--store-dir", base]
        runner.respond("pnpm", clean, [.success()])
        var busy: [String]? = [store + "-other/a"]
        let ctx = context(["pnpm"], busy: { busy })
        let row = try XCTUnwrap(source.discover(ctx).only)
        XCTAssertTrue(row.isSelectable)
        for paths: [String]? in [[store], [store + "/files/ab/package"], nil] {
            busy = paths
            XCTAssertFalse(try XCTUnwrap(source.discover(ctx).only).isSelectable)
            XCTAssertFalse(source.perform(row, ctx).done)
        }
        XCTAssertFalse(runner.calls.contains { $0.command.arguments.contains("prune") })
        busy = []
        runner.respond("pnpm", ["store", "path", "--store-dir", base], [.success(base)])
        XCTAssertFalse(source.perform(row, ctx).done)
        XCTAssertFalse(runner.calls.contains { $0.command.arguments.contains("prune") })
        runner.respond("pnpm", ["store", "path", "--store-dir", base], [.success(store)])
        XCTAssertTrue(source.perform(row, ctx).done)
        XCTAssertEqual(runner.calls.last?.command.arguments, clean)
    }

    func testMavenChecksOwnershipAndHomeRepository() throws {
        var info = stat()
        info.st_uid = getuid()
        XCTAssertTrue(MavenArtifact.owned(info))
        info.st_uid = getuid() + 1
        XCTAssertFalse(MavenArtifact.owned(info))
        let jar = try writeFile(".m2/repository/org/name/1/name-1.jar")
        let ctx = context()
        let approved = try XCTUnwrap(source.discover(ctx).only)
        try directory(".git")
        XCTAssertFalse(source.discover(ctx).contains(where: \.isSelectable))
        XCTAssertFalse(source.perform(approved, ctx).done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: jar))
    }

    func testMavenRejectsCheckoutsArchivesAndUnrecognizedTrees() throws {
        for (index, marker) in [".git", "org/.git", "org/example/lib/1/.git", "untracked.txt",
                                "org/example/lib/1/notes.jar", "_remote.repositories"].enumerated() {
            let repo = "repo-\(index)"
            let jar = try writeFile(repo + "/org/example/lib/1/lib-1.jar")
            let protected = try writeFile(repo + "/" + marker)
            try writeSettings(home.path + "/" + repo)
            let row = try XCTUnwrap(source.discover(context()).only)
            XCTAssertEqual(row.safety, .showOnly, marker)
            XCTAssertEqual(row.operation, .none, marker)
            XCTAssertFalse(source.perform(row, context()).done, marker)
            XCTAssertTrue(FileManager.default.fileExists(atPath: jar))
            XCTAssertTrue(FileManager.default.fileExists(atPath: protected))
        }
        try directory("checkout/.git")
        for repo in ["checkout/deps", "Library/Developer/Xcode/Archives", "export/App.xcarchive/deps"] {
            try writeFile(repo + "/org/example/lib/1/lib-1.pom")
            try writeSettings(home.path + "/" + repo)
            XCTAssertEqual(try XCTUnwrap(source.discover(context()).only).safety, .showOnly, repo)
        }
    }

    func testMavenRetainsReinstalledAndEditedArtifactWithSameCoordinates() throws {
        let jar = try writeFile(".m2/repository/org/example/lib/1/lib-1.jar")
        for replace in [true, false] {
            let ctx = context()
            let approved = try XCTUnwrap(source.discover(ctx).only)
            try Data((replace ? "reinstalled" : "modified in place").utf8)
                .write(to: URL(fileURLWithPath: jar), options: replace ? .atomic : [])
            XCTAssertFalse(source.perform(approved, ctx).done)
            XCTAssertTrue(FileManager.default.fileExists(atPath: jar))
        }
    }

    func testTwoToolsClaimingOneStoreCannotBothContributeToSelection() throws {
        let path = try directory("shared")
        runner.respond("yarn", ["--version"], [.success("1.22")])
        runner.respond("yarn", ["cache", "dir"], [.success(path)])
        runner.respond("uv", ["cache", "dir"], [.success(path)])
        let rows = source.discover(context(["yarn", "uv"]))
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.filter(\.isSelectable).count, 1)
    }

    func testReportedCacheWithUnrelatedContentsOrConfigRootOffersNoAction() throws {
        for relative in ["data", ".ssh/cache", "Library/Preferences/files"] {
            let path = try directory(relative)
            try writeFile(relative + "/notes.txt")
            runner.respond("bun", ["pm", "cache"], [.success(path)])
            let ctx = context(["bun"])
            let row = try XCTUnwrap(source.discover(ctx).only)
            XCTAssertFalse(row.isSelectable)
            XCTAssertFalse(source.perform(row, ctx).done)
        }
    }

    func testMavenRejectsSymlinksAndNewFilesAfterConfirmation() throws {
        let version = ".m2/repository/org/example/lib/1"
        let jar = try writeFile(version + "/lib-1.jar")
        let ctx = context()
        let approved = try XCTUnwrap(source.discover(ctx).only)
        XCTAssertTrue(approved.isSelectable)
        let added = try writeFile(version + "/lib-1.pom")
        XCTAssertFalse(source.perform(approved, ctx).done)
        for path in [jar, added] { XCTAssertTrue(FileManager.default.fileExists(atPath: path)) }
        let target = try writeFile("other/lib-1-sources.jar")
        try FileManager.default.createSymbolicLink(atPath: home.path + "/" + version + "/lib-1-sources.jar",
                                                   withDestinationPath: target)
        XCTAssertFalse(try XCTUnwrap(source.discover(ctx).only).isSelectable)
        XCTAssertFalse(source.perform(approved, ctx).done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: target))
    }

    func testMavenRechecksUsageAndCheckoutBeforeUnlinking() throws {
        let repo = try directory(".m2/repository")
        let jar = try writeFile(".m2/repository/org/example/lib/1/lib-1.jar")
        var busy: [String]? = []
        let ctx = context(busy: { busy })
        let approved = try XCTUnwrap(source.discover(ctx).only)
        XCTAssertTrue(approved.isSelectable)
        for paths: [String]? in [[jar], [repo], nil] {
            busy = paths
            XCTAssertFalse(source.perform(approved, ctx).done)
            XCTAssertTrue(FileManager.default.fileExists(atPath: jar))
        }
        busy = []
        try directory(".m2/repository/.git")
        XCTAssertFalse(source.perform(approved, ctx).done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: jar))
    }

    func testMavenCannotEmptyItsSettingsDirectory() throws {
        try writeSettings("${user.home}/.m2")
        XCTAssertTrue(source.discover(context()).isEmpty)
    }

    func testToolRejectsWholeCacheRootsAndConfiguredProtectedData() throws {
        let xdgRoot = try directory(".cache")
        let appRoot = try directory("Library/Caches")
        let tokens = try directory(".cache/huggingface")
        for path in [xdgRoot, appRoot, tokens] {
            runner.respond("bun", ["pm", "cache"], [.success(path)])
            XCTAssertTrue(source.discover(context(["bun"])).isEmpty, path)
        }

        let cache = try directory("reported-cache")
        runner.respond("bun", ["pm", "cache"], [.success(cache)])
        let approved = try XCTUnwrap(source.discover(context(["bun"])).only)
        let newToken = try writeFile("reported-cache/credentials/token")
        let changed = context(["bun"], variables: ["HF_TOKEN_PATH": newToken])
        XCTAssertTrue(source.discover(changed).isEmpty)
        XCTAssertFalse(source.perform(approved, changed).done)
        XCTAssertFalse(runner.calls.contains { $0.command.arguments.contains("rm") })
        XCTAssertTrue(FileManager.default.fileExists(atPath: newToken))
    }

    func testMavenRefusesAnArtifactConfiguredAsAProtectedToken() throws {
        let artifact = try writeFile(".m2/repository/org/example/lib/1/lib-1.jar")
        let approved = try XCTUnwrap(source.discover(context()).only)
        let changed = context(variables: ["HF_TOKEN_PATH": artifact])
        XCTAssertTrue(source.discover(changed).isEmpty)
        XCTAssertFalse(source.perform(approved, changed).done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: artifact))
    }

    func testUnknownBusyPathsBlockDirectActions() throws {
        try directory(".cargo/registry/cache")
        let ctx = context(["cargo"], busy: { nil })
        let row = try XCTUnwrap(source.discover(ctx).only)
        XCTAssertEqual(row.operation, .none)
        XCTAssertFalse(row.isSelectable)
        XCTAssertFalse(source.perform(row, ctx).done)
    }

    func testFailedCleanupReportsAnErrorInTheAppLanguage() throws {
        let path = try directory("bun")
        runner.respond("bun", ["pm", "cache"], [.success(path)])
        runner.respond("bun", ["pm", "cache", "rm"], [.failure("Cache is locked\nAdditional detail\n")])
        let ctx = context(["bun"])
        let row = try XCTUnwrap(source.discover(ctx).only)

        let previous = appLanguageOverride
        defer { appLanguageOverride = previous }
        appLanguageOverride = "es"
        XCTAssertEqual(source.perform(row, ctx), .init(rowID: row.id, done: false, problems: ["bun: No se pudo liberar espacio."]))
        appLanguageOverride = "en"
        XCTAssertEqual(source.perform(row, ctx), .init(rowID: row.id, done: false, problems: ["bun: Could not free up space."]))
        let cleanup = try XCTUnwrap(runner.calls.last)
        XCTAssertEqual(cleanup.environment["BUN_INSTALL_CACHE_DIR"], path)
        XCTAssertEqual(cleanup.environment["TMPDIR"], cleanup.cwd)
    }

    private func context(
        _ tools: [String] = [], overrides: [String: String] = [:], variables: [String: String] = [:],
        busy: @escaping () -> [String]? = { [] }, sameVolume: @escaping (String) -> Bool = { _ in true }
    ) -> CleanupContext {
        .init(home: home.path, environment: .init(path: [], variables: variables),
              tools: FakeLocator(tools: tools, overrides: overrides), runner: runner, runningApps: [], ownBundleID: nil,
              busyPaths: busy, projects: [], now: Date(), isCancelled: { false }, sameVolumeAsHome: sameVolume)
    }

    @discardableResult
    private func directory(_ relative: String) throws -> String {
        let url = home.appendingPathComponent(relative, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    @discardableResult
    private func writeFile(_ relative: String) throws -> String {
        let url = home.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: url)
        return url.path
    }

    private func writeSettings(_ repository: String) throws {
        try directory(".m2")
        let xml = """
        <settings xmlns="http://maven.apache.org/SETTINGS/1.0.0">
          <localRepository>\(repository)</localRepository>
        </settings>
        """
        try Data(xml.utf8).write(to: home.appendingPathComponent(".m2/settings.xml"))
    }

    private func assertCommand(
        _ row: CleanupRow, _ tool: String, _ arguments: [String], timeout: TimeInterval,
        environment: [String: String] = [:], file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(row.operation, .commands([.init(executable: FakeLocator.path(tool), arguments: arguments,
                                                       timeout: timeout, extraEnvironment: Self.fixedEnvironment.merging(environment) { _, value in value })]), file: file, line: line)
    }

    private static let fixedEnvironment = [
        "HOMEBREW_NO_AUTO_UPDATE": "1", "HOMEBREW_NO_ENV_HINTS": "1", "COREPACK_ENABLE_DOWNLOAD_PROMPT": "0",
        "COREPACK_ENABLE_NETWORK": "0", "npm_config_update_notifier": "false", "PIP_DISABLE_PIP_VERSION_CHECK": "1",
        "PIP_NO_INPUT": "1", "NO_COLOR": "1", "TERM": "dumb", "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8"
    ]
}

private struct FakeLocator: ToolLocating {
    let tools: [String]
    let overrides: [String: String]
    let developerToolsInstalled = false

    static func path(_ name: String) -> String { "/fake-tools/\(name)" }

    func executable(_ name: String) -> String? {
        overrides[name] ?? (tools.contains(name) ? Self.path(name) : nil)
    }
}

private final class FakeRunner: ToolRunning {
    struct Call {
        let command: ToolCommand
        let environment: [String: String]
        let cwd: String
        let cwdWasEmpty: Bool
        let cwdPermissions: Int?
    }

    private struct Key: Hashable {
        let executable: String
        let arguments: [String]
    }

    private let lock = NSLock()
    private var responses: [Key: [ToolOutput]] = [:]
    private var history: [Call] = []

    var calls: [Call] { lock.withLock { history } }

    func respond(_ tool: String, _ arguments: [String], _ outputs: [ToolOutput]) {
        lock.withLock { responses[Key(executable: FakeLocator.path(tool), arguments: arguments)] = outputs }
    }

    func run(_ command: ToolCommand, environment: [String: String], cwd: String, isCancelled: () -> Bool) -> ToolOutput {
        let files = try? FileManager.default.contentsOfDirectory(atPath: cwd)
        let attributes = try? FileManager.default.attributesOfItem(atPath: cwd)
        return lock.withLock {
            history.append(.init(command: command, environment: environment, cwd: cwd, cwdWasEmpty: files?.isEmpty == true,
                                 cwdPermissions: attributes?[.posixPermissions] as? Int))
            let key = Key(executable: command.executable, arguments: command.arguments)
            guard let output = responses[key]?.first else { return .failure("Unexpected command") }
            if let count = responses[key]?.count, count > 1 { responses[key]?.removeFirst() }
            return output
        }
    }
}

private extension ToolOutput {
    static func success(_ stdout: String = "") -> ToolOutput {
        .init(status: 0, stdout: stdout, stderr: "", timedOut: false, launchFailed: false)
    }

    static func failure(_ stderr: String) -> ToolOutput {
        .init(status: 1, stdout: "", stderr: stderr, timedOut: false, launchFailed: false)
    }
}

private extension Array {
    var only: Element? { count == 1 ? first : nil }
}
