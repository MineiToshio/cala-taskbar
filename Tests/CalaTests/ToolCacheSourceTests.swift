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

    func testNpmUsesPinnedFilesAndNeverRunsClean() throws {
        let cache = try directory("custom/npm/_cacache")
        runner.respond("npm", ["config", "get", "cache"], [.success(home.path + "/custom/npm\n")])
        let clean = ["cache", "clean", "--force", "--cache", home.path + "/custom/npm"]
        runner.respond("npm", clean, [.success()])
        let ctx = context(["npm"])

        let row = try XCTUnwrap(source.discover(ctx).only)
        XCTAssertEqual(row.paths, [cache])
        XCTAssertEqual(row.measureRoots, [cache])
        XCTAssertEqual(source.measure(row, ctx)?.kind, .exact)
        XCTAssertFalse(row.isRecommended)
        assertCommand(row, "npm", clean, timeout: 120)
        XCTAssertTrue(source.perform(row, ctx).done)
        XCTAssertEqual(runner.calls.map(\.command.arguments), [
            ["config", "get", "cache"], ["config", "get", "cache"]
        ])
        XCTAssertEqual(runner.calls.map(\.command.timeout), [10, 10])
        for call in runner.calls {
            XCTAssertEqual(call.command.extraEnvironment, Self.fixedEnvironment)
            XCTAssertEqual(call.environment["HOME"], home.path)
            XCTAssertTrue(Self.fixedEnvironment.allSatisfy { call.environment[$0.key] == $0.value })
            XCTAssertTrue(call.cwdWasEmpty)
            XCTAssertEqual(call.cwdPermissions, 0o700)
            XCTAssertNotEqual(call.cwd, home.path)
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
        XCTAssertTrue(source.discover(ctx).isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: document))
    }

    func testCachePathWithSpacesAndNFDAccents() throws {
        let path = try directory("Cache café con espacios".decomposedStringWithCanonicalMapping)
        runner.respond("bun", ["pm", "cache"], [.success(path + "\n")])

        let row = try XCTUnwrap(source.discover(context(["bun"])).only)
        XCTAssertEqual(Array(row.paths[0].utf8), Array(path.utf8))
        assertCommand(row, "bun", ["pm", "cache", "rm"], timeout: 120, environment: ["BUN_INSTALL_CACHE_DIR": path])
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

    func testGlobalPnpmStoreRequiresReviewAndNeverFollowsProjectLinks() throws {
        let store = try directory("store/v11")
        try writeFile("store/v11/index.db")
        try writeFile("store/v11/files/ab/hash")
        let project = try directory("app")
        let links = try directory("store/v11/links/pkg")
        let projects = try directory("store/v11/projects")
        try FileManager.default.createSymbolicLink(atPath: project + "/node_modules", withDestinationPath: links)
        try FileManager.default.createSymbolicLink(atPath: projects + "/app", withDestinationPath: project)
        runner.respond("pnpm", ["store", "path"], [.success(store)])
        let offer = try XCTUnwrap(source.discover(context(["pnpm"])).only)
        XCTAssertEqual(offer.safety, .review)
        XCTAssertFalse(offer.isRecommended)
        XCTAssertNotNil(offer.warning)
        XCTAssertNil(offer.identities[project + "/node_modules"])
        XCTAssertFalse(runner.calls.contains { $0.command.arguments.contains("prune") })
    }

    func testProgressiveToolValidationNeverPublishesAnUnverifiedSafeCache() throws {
        let cache = try directory("npm")
        try writeFile("npm/_cacache/content-v2/credentials")
        runner.respond("npm", ["config", "get", "cache"], [.success(cache)])
        var ctx = context(["npm"])
        ctx.deferChecks = true
        var finished: [CleanupRow] = []
        CleanupEngine(sources: [source]).scanProgressively(ctx, include: { _ in true }, onBatch: { _, batch in
            XCTAssertTrue(batch.allSatisfy { $0.isMeasuring && !CleanupItem.offer($0).visible(in: .safe) })
        }, onRow: { finished.append($0) })
        let row = try XCTUnwrap(finished.only)
        XCTAssertNotNil(row.blockedReason)
        XCTAssertFalse(CleanupItem.offer(row).visible(in: .safe))
        XCTAssertFalse(row.isSelectable)
    }

    func testProgressiveNpmKeepsCacheWhenAnUnknownFormatAppears() throws {
        let cache = try directory("npm")
        let offered = try writeFile("npm/_cacache/content-v2/file")
        runner.respond("npm", ["config", "get", "cache"], [.success(cache)])
        var ctx = context(["npm"])
        ctx.deferChecks = true
        ctx.previewCache = CleanupPreviewCache(directory: home.appendingPathComponent("previews"))
        let engine = CleanupEngine(sources: [source])
        var measured: CleanupRow?
        engine.scanProgressively(ctx, include: { _ in true }, onBatch: { _, _ in }, onRow: { measured = $0 })
        let row = try XCTUnwrap(measured)
        XCTAssertTrue(row.isSelectable)
        XCTAssertFalse(row.verificationFailed)
        let unknown = try writeFile("npm/_cacache/new-format/local.patch")
        let result = try XCTUnwrap(engine.perform([row], ctx).first)
        XCTAssertFalse(result.done)
        XCTAssertTrue(result.deletionWasBlocked)
        XCTAssertTrue(result.problems.contains(tx("npm: the cache format changed since the scan. It was kept.",
                                                 "npm: el formato de la caché cambió desde el análisis, no se borró.")))
        XCTAssertTrue(FileManager.default.fileExists(atPath: offered))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unknown))
    }

    func testProgressiveCocoaPodsKeepsFilesAddedOrEditedAfterOffer() throws {
        let root = "Library/Caches/CocoaPods/Pods"
        let existing = try writeFile(root + "/existing")
        var ctx = context(["pod"])
        ctx.deferChecks = true
        ctx.previewCache = CleanupPreviewCache(directory: home.appendingPathComponent("previews"))
        let engine = CleanupEngine(sources: [source])
        for change in ["add", "edit"] {
            var measured: CleanupRow?
            engine.scanProgressively(ctx, include: { _ in true }, onBatch: { _, _ in }, onRow: { measured = $0 })
            let row = try XCTUnwrap(measured)
            XCTAssertNotNil(row.identities[existing])
            let changed: String
            if change == "add" {
                changed = try writeFile(root + "/local.patch")
            } else {
                changed = existing
                let writer = try FileHandle(forWritingTo: URL(fileURLWithPath: changed))
                try writer.write(contentsOf: Data("changed".utf8))
                try writer.close()
            }
            let result = try XCTUnwrap(engine.perform([row], ctx).first)
            XCTAssertEqual(result.done, change == "add")
            XCTAssertEqual(result.deletionWasBlocked, change == "edit")
            XCTAssertEqual(FileManager.default.fileExists(atPath: existing), change == "edit")
            XCTAssertTrue(FileManager.default.fileExists(atPath: changed))
            if change == "add" { try FileManager.default.removeItem(atPath: changed); try writeFile(root + "/existing") }
        }
    }

    func testOneNewOrTouchedFileKeepsOnlyItself() throws {
        for change in ["add", "touch"] {
            let cache = try directory(change)
            let base = change + "/_cacache/content-v2/sha512/"
            var files: [String] = []
            for i in 0..<400 { files.append(try writeFile(base + "\(i % 20)/\(i)")) }
            runner.respond("npm", ["config", "get", "cache"], [.success(cache)])
            let ctx = context(["npm"])
            let row = try XCTUnwrap(source.discover(ctx).only)
            let kept = try writeFile(change == "add" ? base + "3/new" : base + "0/0")
            var progress: [Int] = []
            var observed = ctx
            observed.deletionProgress = { if case let .filesDeleted(count, _) = $0 { progress.append(count) } }
            let result = source.perform(row, observed)
            XCTAssertEqual(result.done, change == "add", result.problems.joined())
            XCTAssertFalse((result.problems + result.warnings).isEmpty)
            XCTAssertEqual(files.filter(wtExists), change == "add" ? [] : [kept])
            XCTAssertTrue(wtExists(kept))
            XCTAssertGreaterThan(result.freedBytes ?? 0, 0)
            XCTAssertGreaterThan(progress.count, 2)
            XCTAssertEqual(progress, progress.sorted())
            XCTAssertEqual(progress.last, change == "add" ? 400 : 399)
        }
    }

    func testReplacedCacheRootKeepsEverything() throws {
        let cache = try directory("npm")
        let file = try writeFile("npm/_cacache/content-v2/file")
        runner.respond("npm", ["config", "get", "cache"], [.success(cache)])
        let ctx = context(["npm"])
        let row = try XCTUnwrap(source.discover(ctx).only)
        try FileManager.default.moveItem(atPath: cache + "/_cacache", toPath: cache + "/old")
        try writeFile("npm/_cacache/content-v2/file")
        let result = source.perform(row, ctx)
        XCTAssertFalse(result.done)
        XCTAssertTrue(wtExists(file))
        XCTAssertTrue(wtExists(cache + "/old/content-v2/file"))
    }

    func testSharedStoresExposeTheirReasonAndSizeAfterMeasuring() throws {
        for tool in ["pnpm", "uv"] {
            let store = try directory(tool == "pnpm" ? "store/v11" : "uv-cache")
            try writeFile(tool == "pnpm" ? "store/v11/files/ab/hash" : "uv-cache/wheels-v5/file")
            runner.respond(tool, tool == "pnpm" ? ["store", "path"] : ["cache", "dir"], [.success(store)])
            var ctx = context([tool])
            ctx.deferChecks = true
            var measured: CleanupRow?
            CleanupEngine(sources: [source]).scanProgressively(ctx, include: { _ in true }, onBatch: { _, _ in }, onRow: { measured = $0 })
            let row = try XCTUnwrap(measured)
            XCTAssertEqual(row.blockedReason, ToolCacheSource.sharedStore)
            XCTAssertFalse(row.isSelectable)
            XCTAssertGreaterThan(row.estimate?.bytes ?? 0, 0)
        }
    }

    func testUnknownNpmLayoutDeletesOnlyItsPinnedFolder() throws {
        let cache = try directory("npm")
        try writeFile("npm/_cacache/new-format/file")
        let target = try writeFile("other/data")
        try FileManager.default.createSymbolicLink(atPath: cache + "/_cacache/link", withDestinationPath: target)
        runner.respond("npm", ["config", "get", "cache"], [.success(cache)])
        let ctx = context(["npm"])
        var row = try XCTUnwrap(source.discover(ctx).only)
        row.estimate = source.measure(row, ctx)
        XCTAssertTrue(row.verificationFailed)
        XCTAssertFalse(CleanupItem.offer(row).visible(in: .safe))
        XCTAssertTrue(CleanupItem.offer(row).visible(in: .all))
        let model = CleanupModel(scanContext: ctx)
        model.filter = .all
        model.rows = [row]
        model.setSelected(row.id, true)
        let details = try XCTUnwrap(model.requestRemoval())
        XCTAssertEqual(details.count, 1)
        XCTAssertEqual(details.total.freed, row.estimate?.bytes)
        let result = source.perform(row, ctx)
        XCTAssertTrue(result.done, result.problems.joined())
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.path + "/.Trash/_cacache/new-format/file"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache + "/_cacache"))
        XCTAssertEqual(try String(contentsOfFile: target), "fixture")
        XCTAssertFalse(runner.calls.contains { $0.command.arguments.contains("clean") })
    }

    func testNpmRejectsDatabasesAndSidecarsInKnownAndUnknownLayouts() throws {
        let cache = try directory("npm")
        runner.respond("npm", ["config", "get", "cache"], [.success(cache)])
        let ctx = context(["npm"])
        for layout in ["content-v2", "new-format"] {
            for name in ["cache.DB", "data-wal", "data-SHM", "history.sqlite3"] {
                let file = try writeFile("npm/_cacache/" + layout + "/" + name)
                let row = try XCTUnwrap(source.discover(ctx).only)
                XCTAssertFalse(row.isSelectable, file)
                XCTAssertNotNil(row.blockedReason)
                try FileManager.default.removeItem(atPath: file)
            }
        }
    }

    func testNpmRecheckExplainsChangedUnverifiedCache() throws {
        let cache = try directory("npm")
        let file = try writeFile("npm/_cacache/new-format/file")
        runner.respond("npm", ["config", "get", "cache"], [.success(cache)])
        let ctx = context(["npm"])
        let row = try XCTUnwrap(source.discover(ctx).only)
        XCTAssertTrue(row.verificationFailed)
        try writeFile("npm/_cacache/new-format/late")
        let result = source.perform(row, ctx)
        XCTAssertFalse(result.done)
        XCTAssertTrue(try XCTUnwrap(result.problems.first).contains("npm"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file))
        XCTAssertFalse(runner.calls.contains { $0.command.arguments.contains("clean") })
    }

    func testUnverifiableNpmCacheIsBlocked() throws {
        let cache = try directory("npm")
        try writeFile("npm/_cacache/content-v2/credentials")
        runner.respond("npm", ["config", "get", "cache"], [.success(cache)])
        let ctx = context(["npm"])
        let row = try XCTUnwrap(source.discover(ctx).only)
        XCTAssertNotNil(row.blockedReason)
        XCTAssertFalse(row.isSelectable)
        XCTAssertFalse(source.perform(row, ctx).done)
        XCTAssertFalse(runner.calls.contains { $0.command.arguments.contains("clean") })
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
        for store in rows.prefix(2) {
            XCTAssertFalse(store.isSelectable)
            XCTAssertFalse(source.perform(store, ctx).done)
            XCTAssertEqual(store.operation, .none)
        }
        assertCommand(rows[2], "pod", ["cache", "clean", "--all"], timeout: 120, environment: ["CP_CACHE_DIR": pods])
        XCTAssertEqual(rows.map { source.measure($0, ctx)?.kind }, [.upTo, .upTo, .exact])
        XCTAssertFalse(rows.contains(where: \.isRecommended))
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
        XCTAssertFalse(row.isSelectable)
        for paths: [String]? in [[store], [store + "/files/ab/package"], nil] {
            busy = paths
            XCTAssertTrue(source.discover(ctx).isEmpty)
            XCTAssertFalse(source.perform(row, ctx).done)
        }
        XCTAssertFalse(runner.calls.contains { $0.command.arguments.contains("prune") })
        busy = []
        runner.respond("pnpm", ["store", "path", "--store-dir", base], [.success(base)])
        XCTAssertFalse(source.perform(row, ctx).done)
        XCTAssertFalse(runner.calls.contains { $0.command.arguments.contains("prune") })
        runner.respond("pnpm", ["store", "path", "--store-dir", base], [.success(store)])
        XCTAssertFalse(source.perform(row, ctx).done)
        XCTAssertFalse(runner.calls.contains { $0.command.arguments == clean })
    }

    func testTwoToolsClaimingOneStoreCannotBothContributeToSelection() throws {
        let path = try directory("shared")
        runner.respond("yarn", ["--version"], [.success("1.22")])
        runner.respond("yarn", ["cache", "dir"], [.success(path)])
        runner.respond("uv", ["cache", "dir"], [.success(path)])
        let rows = source.discover(context(["yarn", "uv"]))
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.filter(\.isSelectable).count, 1)
    }

    func testReportedCacheWithUnrelatedContentsOrConfigRootOffersNoAction() throws {
        for relative in ["data", ".ssh/cache", "Library/Preferences/files"] {
            let path = try directory(relative)
            try writeFile(relative + "/notes.txt")
            runner.respond("bun", ["pm", "cache"], [.success(path)])
            let ctx = context(["bun"])
            XCTAssertTrue(source.discover(ctx).isEmpty)
        }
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

    func testChangedBunCacheReportsTheReasonInSpanish() throws {
        let path = try directory("bun")
        runner.respond("bun", ["pm", "cache"], [.success(path)])
        let ctx = context(["bun"])
        let row = try XCTUnwrap(source.discover(ctx).only)

        try writeFile("bun/new-file")
        let previous = appLanguageOverride
        defer { appLanguageOverride = previous }
        appLanguageOverride = "es"
        let result = source.perform(row, ctx)
        XCTAssertFalse(result.done)
        XCTAssertEqual(result.problems, ["La caché cambió. Vuelve a buscarla."])
        XCTAssertFalse(runner.calls.contains { $0.command.arguments.contains("rm") })
        XCTAssertTrue(FileManager.default.fileExists(atPath: path + "/new-file"))
    }

    func testOnlySupportedDownloadsAndGoBuildsAreOffered() throws {
        let builds = try directory("go-build")
        try directory("go/pkg/mod")
        runner.respond("go", ["env", "GOCACHE"], [.success(builds)])
        let rows = source.discover(context(["go", "brew", "npx", "cargo", "gradle", "mvn"]))
        let row = try XCTUnwrap(rows.only)
        XCTAssertEqual(row.id, "toolCaches:go-build")
        XCTAssertFalse(row.isRecommended)
        assertCommand(row, "go", ["clean", "-cache"], timeout: 300, environment: ["GOCACHE": builds])
        XCTAssertEqual(runner.calls.map(\.command.arguments), [["env", "GOCACHE"]])
    }

    func testToolOnAnotherVolumeOrWithUnknownUsageIsOmitted() throws {
        let cache = try directory("bun")
        runner.respond("bun", ["pm", "cache"], [.success(cache)])
        XCTAssertTrue(source.discover(context(["bun"], sameVolume: { _ in false })).isEmpty)
        XCTAssertTrue(source.discover(context(["bun"], busy: { nil })).isEmpty)
    }

    func testZeroBytesNotSelectable() throws {
        let path = try directory("empty")
        runner.respond("bun", ["pm", "cache"], [.success(path)])
        let ctx = context(["bun"])
        var row = try XCTUnwrap(source.discover(ctx).only)
        row.estimate = try XCTUnwrap(source.measure(row, ctx))
        XCTAssertEqual(row.estimate?.bytes, 0)
        XCTAssertFalse(row.isSelectable)
        XCTAssertFalse(row.isRecommended)
        XCTAssertFalse(source.perform(row, ctx).done)
        XCTAssertEqual(runner.calls.map(\.command.arguments), [["pm", "cache"]])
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
