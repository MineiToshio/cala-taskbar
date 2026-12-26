import XCTest
@testable import Cala

final class ProjectSpaceSourceTests: XCTestCase {
    private var fixture: CleanupShardFixture!

    override func setUpWithError() throws {
        fixture = try CleanupShardFixture()
    }

    override func tearDownWithError() throws {
        try fixture.remove()
    }

    func testIdleVerifiedProjectsStillWarnAboutLocalFiles() throws {
        let lastUsed = fixture.now.addingTimeInterval(-31 * 86_400)
        let projects = try ["one", "two", "three"].map { name in
            try project(name, lastOpened: lastUsed)
        }
        let source = ProjectSpaceSource()
        let ctx = fixture.context(projects: projects)
        let engine = CleanupEngine(sources: [source])
        var rows: [CleanupRow] = []
        engine.discoverAll(ctx) { rows = $0 }
        XCTAssertEqual(rows.compactMap(\.projectName), ["one", "two", "three"])
        for (row, project) in zip(rows, projects) {
            let dependencies = [project.repoRoot + "/node_modules"]
            XCTAssertEqual(row.source, .projects)
            XCTAssertEqual(row.operation, .removeItems(dependencies))
            XCTAssertEqual(row.measureRoots, dependencies)
            XCTAssertEqual(row.lastUsed, lastUsed)
            XCTAssertTrue(row.isSelectable)
            XCTAssertFalse(row.isRecommended)
            XCTAssertNotNil(row.warning)
            let size = try XCTUnwrap(source.measure(row, ctx))
            XCTAssertEqual(size.kind, .exact)
            XCTAssertEqual(size.bytes, DiskEstimate.reclaimable(roots: dependencies))
            XCTAssertLessThan(size.bytes, 200_000_000)
        }
    }

    func testTurboCleanupKeepsProjectSettings() throws {
        for linked in [false, true] {
            let name = linked ? "linked" : "plain"
            let checkout = try project(name, folder: false)
            try fixture.write(Data(".turbo/\n".utf8), at: name + "/.git/info/exclude")
            for file in ["cache/item", "runs/build", "turbo-1.log"] {
                try fixture.write(Data([1]), at: name + "/.turbo/" + file)
            }
            if linked { try fixture.write(Data([2]), at: name + "/.turbo/config.json") }
            let source = ProjectSpaceSource(), ctx = fixture.context(projects: [checkout])
            let row = try XCTUnwrap(source.discover(ctx).first)
            let turbo = checkout.repoRoot + "/.turbo"
            XCTAssertEqual(row.paths, [linked ? turbo + "/cache" : turbo])
            XCTAssertTrue(source.perform(row, ctx).done)
            XCTAssertFalse(wtExists(turbo + "/cache/item"))
            XCTAssertEqual(wtExists(turbo + "/config.json"), linked)
        }
    }

    func testWorkspaceLockfilesCoverOnlyTheirMembers() throws {
        let locks = [
            ("npm", "package-lock.json", #"{"packages":{"":{},"packages/app":{}}}"#),
            ("pnpm", "pnpm-lock.yaml", "lockfileVersion: '9.0'\nimporters:\n  .: {}\n  packages/app:\n    dependencies: {}\n"),
            ("yarn", "yarn.lock", "__metadata:\n  version: 8\n\"app@workspace:packages/app\":\n  version: 0.0.0\n"),
            ("bun", "bun.lock", "{\n // workspace lock\n \"workspaces\": {\n \"packages/app\": {\"name\": \"app\",},\n },\n}"),
        ]
        for (manager, lockName, content) in locks {
            let checkout = try project(manager, folder: false, lastOpened: fixture.now)
            if lockName != "package-lock.json" { try git(["rm", "package-lock.json"], in: checkout.repoRoot) }
            try fixture.write(Data("{\"packageManager\":\"\(manager)@1.0.0\",\"workspaces\":[\"packages/*\",\"!packages/uncovered\"]}".utf8),
                              at: manager + "/package.json")
            if manager == "pnpm" {
                try fixture.write(Data("packages:\n  - 'packages/*'\n  - '!packages/uncovered'\n".utf8),
                                  at: manager + "/pnpm-workspace.yaml")
            }
            try fixture.write(Data(content.utf8), at: manager + "/" + lockName)
            try fixture.write(Data("node_modules/\n.next/\n".utf8), at: manager + "/.gitignore")
            for member in ["app", "uncovered", "missing"] {
                let base = manager + "/packages/" + member
                try fixture.write(Data("{\"name\":\"\(member)\"}".utf8), at: base + "/package.json")
                try fixture.write(Data([1]), at: base + "/node_modules/file")
                try fixture.write(Data([1]), at: base + "/.next/file")
            }
            try git(["add", "."], in: checkout.repoRoot)
            try git(["-c", "user.name=Cala Tests", "-c", "user.email=tests@example.invalid",
                     "-c", "commit.gpgsign=false", "commit", "-qm", "workspace"], in: checkout.repoRoot)
            let ctx = fixture.context(projects: [checkout])
            let source = ProjectSpaceSource()
            let rows = source.discover(ctx)
            let regenerable = try XCTUnwrap(rows.first { $0.dependencyState == .regenerable }, manager)
            XCTAssertEqual(Set(regenerable.paths), Set(["node_modules", ".next"].map { checkout.repoRoot + "/packages/app/" + $0 }))
            XCTAssertFalse(regenerable.isUnverified)
            XCTAssertTrue(regenerable.recentlyUsed)
            XCTAssertNotNil(regenerable.warning)
            XCTAssertEqual(rows.first { $0.dependencyState == .needsVerification }?.paths.count, 4)

            try fixture.write(Data("changed".utf8), at: manager + "/" + lockName)
            XCTAssertFalse(source.perform(regenerable, ctx).done)
            XCTAssertTrue(regenerable.paths.allSatisfy { FileManager.default.fileExists(atPath: $0) })
        }
    }

    func testConfiguredPreviewRefreshesActivityFromProjectHistory() throws {
        let early = try project("configured")
        var indexed = early
        indexed.lastOpened = fixture.now
        var context = fixture.context(projects: [indexed])
        context.previewCache = CleanupPreviewCache(directory: URL(fileURLWithPath: fixture.home + "/index"))
        context.deferChecks = true
        context.loadConfiguredProjects = { [early] }
        let rows = ProjectSpaceSource().discoverPreview(context) { preview in
            XCTAssertFalse(preview.contains(where: \.recentlyUsed))
        }
        let row = try XCTUnwrap(rows.first)
        XCTAssertTrue(row.recentlyUsed)
        XCTAssertEqual(row.lastUsed, fixture.now)
        XCTAssertEqual(row.dependencyState, .regenerable)
    }

    func testVenvWithTrackedRequirementsIsRegenerable() throws {
        let checkout = try project("python-requirements", folder: false)
        try fixture.write(Data(".venv/\n".utf8), at: "python-requirements/.gitignore")
        try fixture.write(Data("example==1.0\n".utf8), at: "python-requirements/requirements.txt")
        try fixture.write(Data("home = /example\n".utf8), at: "python-requirements/.venv/pyvenv.cfg")
        try git(["add", "."], in: checkout.repoRoot)
        try git(["-c", "user.name=Cala Tests", "-c", "user.email=tests@example.invalid",
                 "-c", "commit.gpgsign=false", "commit", "-qm", "requirements"], in: checkout.repoRoot)
        let row = try XCTUnwrap(ProjectSpaceSource().discover(fixture.context(projects: [checkout])).first)
        XCTAssertEqual(row.dependencyState, .regenerable)
        XCTAssertFalse(row.isUnverified)
    }

    func testRequirementsVerifyOnlyWhenEveryPackageIsPinned() throws {
        let checkout = try project("python-unpinned", folder: false)
        try fixture.write(Data(".venv/\n".utf8), at: "python-unpinned/.gitignore")
        try fixture.write(Data("home = /example\n".utf8), at: "python-unpinned/.venv/pyvenv.cfg")
        for requirements in ["example==1.0\nother>=2\n", "example==1.*\n", "example==1.0\n-r extras.txt\n"] {
            try fixture.write(Data(requirements.utf8), at: "python-unpinned/requirements.txt")
            try git(["add", "."], in: checkout.repoRoot)
            try git(["-c", "user.name=Cala Tests", "-c", "user.email=tests@example.invalid",
                     "-c", "commit.gpgsign=false", "commit", "-qm", "requirements"], in: checkout.repoRoot)
            let row = try XCTUnwrap(ProjectSpaceSource().discover(fixture.context(projects: [checkout])).first)
            XCTAssertEqual(row.dependencyState, .needsVerification, requirements)
        }
    }

    func testBareRepositoryInProjectCacheBlocksBothInventoryPaths() throws {
        let checkout = try project("project", folder: false)
        let base = "project/node_modules/mirror/"
        for file in ["HEAD", "objects/data"] { try fixture.write(Data([1]), at: base + file) }
        let source = ProjectSpaceSource()
        var ctx = fixture.context(projects: [checkout])
        XCTAssertEqual(source.discover(ctx).count, 1)
        ctx.deferChecks = true
        let offer = try XCTUnwrap(source.discover(ctx).first)
        for file in ["refs/heads/main", "packed-refs"] {
            try fixture.write(Data([2]), at: base + file)
            XCTAssertTrue(source.prepareForMeasurement(offer, ctx).paths.isEmpty)
            XCTAssertTrue(source.discover(fixture.context(projects: [checkout])).isEmpty)
            try FileManager.default.removeItem(atPath: fixture.home + "/" + base + file)
        }
    }

    func testDirtyMarkersRequireReviewAndUnsafeFoldersStayExcluded() throws {
        let dirty = try project("dirty")
        try fixture.write(Data("{ \"changed\": true }".utf8), at: "dirty/package.json")
        let staged = try project("staged")
        try fixture.write(Data("{ \"staged\": true }".utf8), at: "staged/package.json")
        try git(["add", "package.json"], in: staged.repoRoot)
        try fixture.write(Data("{}".utf8), at: "staged/package.json")
        let linked = try project("linked", folder: false)
        let outside = try fixture.directory("outside")
        try fixture.write(Data([42]), at: "outside/payload")
        try FileManager.default.createSymbolicLink(atPath: linked.repoRoot + "/node_modules", withDestinationPath: outside)
        let unignored = try project("unignored", ignore: false)
        let small = try project("small", folder: false)
        try fixture.write(Data([1]), at: "small/node_modules/tiny")
        let ok = try project("ok")
        let ctx = fixture.context(projects: [dirty, staged, linked, unignored, small, ok])
        let rows = ProjectSpaceSource().discover(ctx)
        XCTAssertEqual(rows.compactMap(\.projectName), ["dirty", "staged", "small", "ok"])
        XCTAssertTrue(rows.prefix(2).allSatisfy { !$0.isRecommended && $0.warning != nil })
        XCTAssertTrue(rows.allSatisfy(\.isSelectable))
    }

    func testClaimedWorktreePathsAreExcluded() throws {
        let checkout = try project("main")
        let child = checkout.repoRoot + "/copy"
        try git(["worktree", "add", "-b", "copy", child], in: checkout.repoRoot)
        try fixture.write(Data(repeating: 42, count: 1_100_000), at: "main/copy/node_modules/payload")
        let source = ProjectSpaceSource()
        let projects = [checkout, DiscoveredProject(repoRoot: child, origins: [.userFolders])]
        let claims = [child]
        XCTAssertEqual(source.discover(fixture.context(projects: projects, claimed: claims)).map(\.revealPath), [checkout.repoRoot])
        XCTAssertEqual(source.discover(fixture.context(projects: projects, claimed: claims + [checkout.repoRoot + "/node_modules"])), [])
    }

    func testBusyAndOffVolumeDependenciesAreUnavailable() throws {
        let checkout = try project("checkout")
        let path = checkout.repoRoot + "/node_modules"
        let source = ProjectSpaceSource()
        for busy: [String]? in [[path + "/payload"], nil] {
            let ctx = fixture.context(projects: [checkout], busy: { busy })
            XCTAssertTrue(source.discover(ctx).isEmpty)
        }
        let ctx = fixture.context(projects: [checkout], sameVolume: { $0 != path })
        XCTAssertTrue(source.discover(ctx).isEmpty)
        let approved = try XCTUnwrap(source.discover(fixture.context(projects: [checkout])).first)
        XCTAssertFalse(source.perform(approved, ctx).done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
    }

    func testDeferredChecksStillRejectBusyOrChangedDependency() throws {
        let checkout = try project("checkout")
        let path = checkout.repoRoot + "/node_modules"
        var busy: [String] = [path]
        let source = ProjectSpaceSource()
        var ctx = fixture.context(projects: [checkout], busy: { busy })
        ctx.deferChecks = true
        let row = try XCTUnwrap(source.discover(ctx).first)
        XCTAssertNil(row.dependencyFolders.first?.pinnedInventory)
        XCTAssertNil(row.estimate)
        XCTAssertFalse(row.isSelectable)
        let approved = try progressiveOffer(source, ctx)
        XCTAssertGreaterThan(approved.estimate?.bytes ?? 0, 0)
        XCTAssertNotNil(approved.dependencyFolders.first?.pinnedInventory)
        XCTAssertFalse(source.perform(approved, ctx).done)
        busy = []
        try fixture.write(Data([42]), at: "checkout/node_modules/unique/.git/config")
        XCTAssertFalse(source.perform(approved, ctx).done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path + "/unique/.git/config"))
    }

    func testProgressiveOfferPinsBeforeSelectionAndKeepsLateNestedPatch() throws {
        let checkout = try project("checkout")
        try fixture.write(Data([2]), at: "checkout/node_modules/pkg/index.js")
        var ctx = fixture.context(projects: [checkout])
        ctx.deferChecks = true
        ctx.deferProjectInventory = true
        ctx.previewCache = CleanupPreviewCache(directory: URL(fileURLWithPath: fixture.home + "/previews"))
        let model = CleanupModel(scanContext: ctx, cleanupSources: [ProjectSpaceSource()])
        let approved = try progressiveOffer(ProjectSpaceSource(), ctx, engine: model.engine)
        XCTAssertNotNil(approved.discovery)
        XCTAssertEqual(approved.estimate?.kind, .upTo)
        XCTAssertTrue(approved.isSelectable)
        XCTAssertNotNil(approved.dependencyFolders.first?.pinnedInventory)
        model.filter = .all
        model.rows = [approved]
        model.setSelected(approved.id, true)
        XCTAssertNotNil(model.requestRemoval())

        let root = checkout.repoRoot + "/node_modules"
        let previousRoot = try XCTUnwrap(CleanupPreviewCache.Version.read(root))
        try fixture.write(Data([42]), at: "checkout/node_modules/pkg/local.patch")
        XCTAssertEqual(CleanupPreviewCache.Version.read(root), previousRoot)
        let finished = expectation(description: "project checked after confirmation")
        model.performRemoval(finished: { finished.fulfill() })
        wait(for: [finished], timeout: 5)
        XCTAssertEqual(model.deletionProgress.value?.kept, 1)
        XCTAssertTrue(model.result?.notes.contains(tx(
            "node_modules: it has new or changed files since the scan, so it was kept. Scan again to delete it.",
            "node_modules: tiene archivos nuevos o cambiados desde el análisis y se conservó. Vuelve a analizar para borrarla.")) == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root + "/pkg/local.patch"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root + "/pkg/index.js"))
    }

    func testDeepEditInOfferedProjectFolderIsKept() throws {
        let checkout = try project("checkout", folder: false)
        try fixture.write(Data(".next/\n".utf8), at: "checkout/.gitignore")
        let draft = "checkout/.next/deep/draft.tsx"
        try fixture.write(Data("draft".utf8), at: draft)
        var ctx = fixture.context(projects: [checkout])
        ctx.deferChecks = true
        ctx.deferProjectInventory = true
        let source = ProjectSpaceSource()
        let row = try progressiveOffer(source, ctx)
        XCTAssertTrue(try XCTUnwrap(row.dependencyFolders.first).verifiedLock)
        XCTAssertNotNil(row.dependencyFolders.first?.pinnedInventory)
        XCTAssertNotNil(row.warning)
        XCTAssertFalse(row.isRecommended)
        try fixture.write(Data("other".utf8), at: draft)
        let result = source.perform(row, ctx)
        XCTAssertTrue(result.deletionWasBlocked)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.home + "/" + draft))
    }

    func testConfirmationReusesScannedProjectEstimate() throws {
        let checkout = try project("checkout")
        var ctx = fixture.context(projects: [checkout])
        ctx.deferChecks = true
        ctx.deferProjectInventory = true
        ctx.previewCache = CleanupPreviewCache(directory: URL(fileURLWithPath: fixture.home + "/previews"))
        let model = CleanupModel(scanContext: ctx, cleanupSources: [ProjectSpaceSource()])
        let row = try progressiveOffer(ProjectSpaceSource(), ctx, engine: model.engine)
        let scannedBytes = try XCTUnwrap(row.estimate?.bytes)
        XCTAssertEqual(scannedBytes, row.dependencyFolders.first?.pinnedInventory?.allocatedBytes)
        model.filter = .all
        model.rows = [row]
        model.setSelected(row.id, true)
        let confirmation = try XCTUnwrap(model.requestRemoval())
        XCTAssertEqual(confirmation.total.freed, 0)
        XCTAssertEqual(confirmation.total.estimatedFreed, scannedBytes)
        XCTAssertTrue(confirmation.title.contains("≈"))
        XCTAssertFalse(model.working)
        model.discardConfirmation()
        XCTAssertTrue(FileManager.default.fileExists(atPath: row.paths[0]))
    }

    func testPerformDeletesWholeDirectoryWithoutTouchingTrash() throws {
        let checkout = try project("checkout")
        let path = checkout.repoRoot + "/node_modules"
        try fixture.write(Data([19]), at: ".Trash/node_modules/previous")
        let ctx = fixture.context(projects: [checkout])
        let source = ProjectSpaceSource()
        let row = try XCTUnwrap(source.discover(ctx).first)
        let result = source.perform(row, ctx)
        XCTAssertTrue(result.done, result.problems.joined(separator: "\n"))
        XCTAssertEqual(result.freedBytes, row.estimate?.bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkout.repoRoot + "/package.json"))
        let trashed = try FileManager.default.contentsOfDirectory(atPath: fixture.home + "/.Trash")
        XCTAssertEqual(trashed, ["node_modules"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.home + "/.Trash/node_modules/previous"))
    }

    func testNodeModulesMovesInternalAndExternalSymlinksWithoutCountingTargets() throws {
        let checkout = try project("checkout")
        let directory = checkout.repoRoot + "/node_modules"
        let bin = try fixture.directory("checkout/node_modules/.bin")
        _ = try fixture.directory("checkout/node_modules/.pnpm/pkg@1/node_modules/pkg")
        let outside = try fixture.directory("outside")
        let payload = Data(repeating: 24, count: 2_000_000)
        try fixture.write(payload, at: "outside/.git/data")
        let ctx = fixture.context(projects: [checkout])
        let source = ProjectSpaceSource()
        let before = try XCTUnwrap(source.discover(ctx).first?.estimate)
        try FileManager.default.createSymbolicLink(atPath: bin + "/tool", withDestinationPath: "../payload")
        try FileManager.default.createSymbolicLink(atPath: directory + "/pkg", withDestinationPath: ".pnpm/pkg@1/node_modules/pkg")
        try FileManager.default.createSymbolicLink(atPath: directory + "/external", withDestinationPath: outside)

        let row = try XCTUnwrap(source.discover(ctx).first)
        XCTAssertEqual(row.estimate, before)
        let result = source.perform(row, ctx)
        XCTAssertTrue(result.done, result.problems.joined(separator: "\n"))
        XCTAssertEqual(result.freedBytes, before.bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.home + "/.Trash"))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: outside + "/.git/data")), payload)
    }

    func testPythonVenvWithBinPythonSymlinkIsOffered() throws {
        let checkout = try project("python", folder: false)
        try fixture.write(Data(".venv/\n".utf8), at: "python/.gitignore")
        try fixture.write(Data("[project]\n".utf8), at: "python/pyproject.toml")
        try fixture.write(Data("# lock\n".utf8), at: "python/uv.lock")
        try git(["add", ".gitignore", "pyproject.toml", "uv.lock"], in: checkout.repoRoot)
        try git(["-c", "user.name=Cala Tests", "-c", "user.email=tests@example.invalid", "-c", "commit.gpgsign=false",
                 "commit", "-qm", "Python project"], in: checkout.repoRoot)
        try fixture.write(Data("home = /example\n".utf8), at: "python/.venv/pyvenv.cfg")
        let bin = try fixture.directory("python/.venv/bin")
        try FileManager.default.createSymbolicLink(atPath: bin + "/python", withDestinationPath: "/example/python3")
        let row = try XCTUnwrap(ProjectSpaceSource().discover(fixture.context(projects: [checkout])).first)
        XCTAssertTrue(row.isSelectable)
        XCTAssertEqual(row.operation, .removeItems([checkout.repoRoot + "/.venv"]))
    }

    func testPerformRefusesChangedManifestBusyAndReplacedFolders() throws {
        let checkout = try project("checkout")
        let path = checkout.repoRoot + "/node_modules"
        var busy: [String]? = []
        let source = ProjectSpaceSource()
        let ctx = fixture.context(projects: [checkout], busy: { busy })
        let row = try XCTUnwrap(source.discover(ctx).first)

        busy = [path + "/payload"]
        XCTAssertFalse(source.perform(row, ctx).done)
        busy = []
        try fixture.write(Data("[]".utf8), at: "checkout/package.json")
        XCTAssertFalse(source.perform(row, ctx).done)
        try fixture.write(Data("{}".utf8), at: "checkout/package.json")

        try FileManager.default.moveItem(atPath: path, toPath: checkout.repoRoot + "/original")
        try fixture.write(Data([42]), at: "checkout/node_modules/local-work")
        XCTAssertFalse(source.perform(row, ctx).done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path + "/local-work"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.home + "/.Trash"))
    }

    func testSevenDayBoundaryAffectsRecommendationAndRechecksBeforeMoving() throws {
        let checkout = try project("checkout")
        let old = Date(timeIntervalSince1970: 1_000_000_000)
        try fixture.date("checkout", old)
        try fixture.date("checkout/node_modules", old)
        let source = ProjectSpaceSource()
        let ctx = fixture.context(projects: [checkout])
        let approved = try XCTUnwrap(source.discover(ctx).first)
        XCTAssertGreaterThan(try XCTUnwrap(approved.lastUsed), old)
        var justOpened = checkout
        justOpened.lastOpened = fixture.now.addingTimeInterval(-7 * 86_400 - 1)
        XCTAssertFalse(try XCTUnwrap(source.discover(fixture.context(projects: [justOpened])).first).isRecommended)
        justOpened.lastOpened = fixture.now.addingTimeInterval(-7 * 86_400)
        let recent = try XCTUnwrap(source.discover(fixture.context(projects: [justOpened])).first)
        XCTAssertTrue(recent.isSelectable)
        XCTAssertFalse(recent.isRecommended)
        XCTAssertNotNil(recent.warning)
        XCTAssertFalse(source.perform(approved, fixture.context(projects: [justOpened])).done)
        XCTAssertFalse(source.perform(approved, fixture.context()).done)
        try fixture.date("checkout/node_modules", fixture.now)
        XCTAssertFalse(try XCTUnwrap(source.discover(ctx).first).isRecommended)
        XCTAssertFalse(source.perform(approved, ctx).done)
    }

    func testMissingAndUntrackedLocksAreSelectableOnlyAfterReview() throws {
        let project = try project("checkout")
        try git(["rm", "package-lock.json"], in: project.repoRoot)
        let source = ProjectSpaceSource()
        let ctx = fixture.context(projects: [project])
        for untracked in [false, true] {
            if untracked { try fixture.write(Data("lock".utf8), at: "checkout/pnpm-lock.yaml") }
            let offer = try XCTUnwrap(source.discover(ctx).first)
            XCTAssertFalse(offer.isRecommended)
            XCTAssertTrue(offer.isSelectable)
            XCTAssertNotNil(offer.warning)
            if untracked { XCTAssertTrue(source.perform(offer, ctx).done) }
        }
    }

    func testUnverifiedProjectChecksRemainingFoldersAfterConfirmation() throws {
        let checkout = try project("mixed")
        try git(["rm", "package-lock.json"], in: checkout.repoRoot)
        try fixture.write(Data("node_modules/\n.venv/\n".utf8), at: "mixed/.gitignore")
        try fixture.write(Data("home = /example\n".utf8), at: "mixed/.venv/pyvenv.cfg")
        var ctx = fixture.context(projects: [checkout])
        ctx.deferChecks = true
        ctx.deferProjectInventory = true
        ctx.previewCache = CleanupPreviewCache(directory: URL(fileURLWithPath: fixture.home + "/previews"))
        let source = ProjectSpaceSource()
        let model = CleanupModel(scanContext: ctx, cleanupSources: [ProjectSpaceSource()])
        let offer = try progressiveOffer(source, ctx, engine: model.engine)
        XCTAssertTrue(offer.verificationFailed)
        XCTAssertEqual(offer.paths.count, 2)
        model.rows = [offer]
        model.restoreChoices()
        XCTAssertTrue(model.visibleSections.flatMap(\.items).isEmpty)
        model.filter = .all
        model.toggleSelection(try XCTUnwrap(model.visibleSections.first))
        let missing = checkout.repoRoot + "/.venv"
        let outside = fixture.home + "/outside"
        try FileManager.default.moveItem(atPath: missing, toPath: outside)
        try FileManager.default.createSymbolicLink(atPath: missing, withDestinationPath: outside)
        XCTAssertNotNil(model.requestRemoval())
        let reduced = try XCTUnwrap(source.recheckInventory(offer, ctx))
        XCTAssertEqual(reduced.paths, [checkout.repoRoot + "/node_modules"])
        XCTAssertEqual(reduced.detail, "node_modules")
        XCTAssertEqual(reduced.dependencyFolders.count, 1)
        XCTAssertEqual(reduced.estimate?.bytes, reduced.dependencyFolders.first?.pinnedInventory?.allocatedBytes)
        XCTAssertLessThan(reduced.estimate?.bytes ?? .max, try XCTUnwrap(offer.estimate?.bytes))
        let finished = expectation(description: "project inventory pinned during progress")
        model.performRemoval(finished: { finished.fulfill() })
        wait(for: [finished], timeout: 5)
        XCTAssertEqual(model.result?.skipped, 1)
        let snapshot = try XCTUnwrap(model.deletionProgress.value)
        XCTAssertEqual(snapshot.states[offer.id], .partial(.init(deletedFolders: ["node_modules"], keptFolders: [".venv"])))
        XCTAssertEqual(snapshot.partial, 1)
        XCTAssertEqual(snapshot.kept, 0)
        XCTAssertGreaterThan(snapshot.freed, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside + "/pyvenv.cfg"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkout.repoRoot + "/node_modules"))
    }

    func testOneChangedFolderDoesNotKeepItsSiblings() throws {
        let checkout = try project("many")
        try fixture.write(Data("node_modules/\n.next/\n.turbo/\n".utf8), at: "many/.gitignore")
        for i in 0..<300 { try fixture.write(Data([1]), at: "many/node_modules/pkg\(i)/index.js") }
        try fixture.write(Data([1]), at: "many/.next/build")
        let source = ProjectSpaceSource()
        var ctx = fixture.context(projects: [checkout])
        let row = try XCTUnwrap(source.discover(ctx).first { $0.paths.count == 2 }, "\(source.discover(ctx).map(\.paths))")
        try fixture.write(Data([2]), at: "many/.next/late")
        var progress: [Int] = []
        ctx.deletionProgress = { if case let .filesDeleted(count, _) = $0 { progress.append(count) } }
        let result = source.perform(row, ctx)
        XCTAssertFalse(result.done)
        XCTAssertFalse(wtExists(checkout.repoRoot + "/node_modules"))
        XCTAssertTrue(wtExists(checkout.repoRoot + "/.next/build"))
        XCTAssertTrue(wtExists(checkout.repoRoot + "/.next/late"))
        XCTAssertEqual(result.partialDeletion, .init(deletedFolders: ["node_modules"], keptFolders: [".next"]))
        XCTAssertEqual(result.problems.count, 1)
        XCTAssertTrue(try XCTUnwrap(result.problems.first).hasPrefix(".next: "))
        XCTAssertGreaterThan(progress.count, 2)
        XCTAssertEqual(progress, progress.sorted())
    }

    func testCancelingBetweenFoldersLeavesTheRestNotRun() throws {
        let checkout = try project("canceled")
        try fixture.write(Data("node_modules/\n.next/\n".utf8), at: "canceled/.gitignore")
        try fixture.write(Data([1]), at: "canceled/node_modules/pkg/index.js")
        try fixture.write(Data([1]), at: "canceled/.next/build")
        let source = ProjectSpaceSource()
        var ctx = fixture.context(projects: [checkout])
        let row = try XCTUnwrap(source.discover(ctx).first { $0.paths.count == 2 })
        let paths = row.paths
        ctx.stopRequested = { !wtExists(paths[0]) }
        let result = source.perform(row, ctx)
        XCTAssertEqual(paths.map(wtExists), [false, true])
        XCTAssertFalse(result.done)
        XCTAssertEqual(result.problems, [])
        XCTAssertEqual(result.skippedItems, 0)
        XCTAssertEqual(result.partialDeletion, .init(deletedFolders: [(paths[0] as NSString).lastPathComponent], keptFolders: [],
                                                     notRun: (paths[1] as NSString).lastPathComponent))
    }

    func testProjectUsedSinceTheScanSaysSo() throws {
        var checkout = try project("used")
        let source = ProjectSpaceSource()
        let row = try XCTUnwrap(source.discover(fixture.context(projects: [checkout])).first)
        checkout.lastOpened = Date().addingTimeInterval(3600)
        let result = source.perform(row, fixture.context(projects: [checkout]))
        XCTAssertFalse(result.done)
        XCTAssertTrue(result.deletionWasBlocked)
        XCTAssertEqual(result.problems, [tx("used: the project was used after the scan, so it was kept. Scan again to delete it.",
                                            "used: el proyecto se usó después del análisis y se conservó. Vuelve a analizar para borrarlo.")])
    }

    func testUnverifiedEnvironmentDoesNotPreselectOrSuppressVerifiedSibling() throws {
        let checkout = try project("mixed")
        try fixture.write(Data("node_modules/\n.venv/\n".utf8), at: "mixed/.gitignore")
        try fixture.write(Data("home = /example\n".utf8), at: "mixed/.venv/pyvenv.cfg")
        let source = ProjectSpaceSource(), ctx = fixture.context(projects: [checkout])
        let offers = source.discover(ctx)
        XCTAssertEqual(offers.count, 2)
        XCTAssertTrue(offers.allSatisfy { !$0.isRecommended && $0.warning != nil })
        let safe = try XCTUnwrap(offers.first { !$0.verificationFailed })
        let review = try XCTUnwrap(offers.first { $0.verificationFailed })
        XCTAssertEqual(safe.paths, [checkout.repoRoot + "/node_modules"])
        XCTAssertEqual(review.paths, [checkout.repoRoot + "/.venv"])
        XCTAssertTrue(source.perform(safe, ctx).done)
        XCTAssertTrue(source.perform(review, ctx).done)
    }

    func testRejectsNestedPatchAddedAfterOffer() throws {
        for deferred in [false, true] {
            let name = deferred ? "progressive" : "eager"
            let checkout = try project(name)
            try fixture.write(Data([2]), at: name + "/node_modules/pkg/index.js")
            var ctx = fixture.context(projects: [checkout])
            ctx.deferChecks = deferred
            let source = ProjectSpaceSource()
            let approved = try deferred ? progressiveOffer(source, ctx) : XCTUnwrap(source.discover(ctx).first)
            XCTAssertTrue(approved.isSelectable)
            XCTAssertNotNil(approved.dependencyFolders.first?.pinnedInventory)
            let relativePatch = name + "/node_modules/pkg/local.patch"
            try fixture.write(Data([42]), at: relativePatch)
            let result = source.perform(approved, ctx)
            XCTAssertFalse(result.done)
            // Siblings visited before the unapproved entry may already be gone.
            XCTAssertNotNil(result.freedBytes)
            XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.home + "/" + relativePatch))
        }
    }

    private func progressiveOffer(_ source: ProjectSpaceSource, _ ctx: CleanupContext,
                                  engine: CleanupEngine? = nil) throws -> CleanupRow {
        let engine = engine ?? CleanupEngine(sources: [source])
        var available: CleanupRow?
        engine.scanProgressively(ctx, include: { _ in true }, onBatch: { _, previews in
            XCTAssertEqual(previews.count, 1)
            XCTAssertTrue(previews.allSatisfy { $0.isMeasuring && !$0.isSelectable })
        }, onRow: { row in
            XCTAssertFalse(row.isMeasuring)
            available = row
        })
        return try XCTUnwrap(available)
    }

    func testKeepsDependencyChangedBeforeDeletion() throws {
        let checkout = try project("checkout")
        let ctx = fixture.context(projects: [checkout])
        let source = ProjectSpaceSource(beforeDelete: { moved in
            do { try Data([42]).write(to: URL(fileURLWithPath: moved + "/new.patch")) }
            catch { XCTFail("Could not write test patch: \(error)") }
        })
        let approved = try XCTUnwrap(source.discover(ctx).first)
        let result = source.perform(approved, ctx)
        XCTAssertFalse(result.done)
        XCTAssertEqual(result.freedBytes, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkout.repoRoot + "/node_modules/new.patch"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.home + "/.Trash"))
    }

    func testKeepsDependencyWhenSymlinkChangesBeforeDeletion() throws {
        let checkout = try project("checkout")
        let ctx = fixture.context(projects: [checkout])
        let directory = checkout.repoRoot + "/node_modules"
        try FileManager.default.createSymbolicLink(atPath: directory + "/link", withDestinationPath: "payload")
        let source = ProjectSpaceSource(beforeDelete: { moved in
            do {
                try FileManager.default.removeItem(atPath: moved + "/link")
                try FileManager.default.createSymbolicLink(atPath: moved + "/link", withDestinationPath: "changed")
            } catch { XCTFail("Could not change the link: \(error)") }
        })
        let row = try XCTUnwrap(source.discover(ctx).first)
        let result = source.perform(row, ctx)
        XCTAssertFalse(result.done)
        XCTAssertEqual(result.freedBytes, 0)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: directory + "/link"), "changed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.home + "/.Trash"))
    }

    func testDirectorySwappedForSymlinkAfterPinCannotEscapeProject() throws {
        let checkout = try project("checkout")
        let ctx = fixture.context(projects: [checkout])
        let directory = checkout.repoRoot + "/node_modules"
        let outside = try fixture.directory("outside")
        try fixture.write(Data([42]), at: "outside/keep")
        let source = ProjectSpaceSource(beforeDelete: { path in
            do {
                try FileManager.default.moveItem(atPath: path, toPath: path + "-original")
                try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: outside)
            } catch { XCTFail(error.localizedDescription) }
        })
        let row = try XCTUnwrap(source.discover(ctx).first)
        let result = source.perform(row, ctx)
        XCTAssertFalse(result.done)
        XCTAssertEqual(result.freedBytes, 0)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: outside + "/keep")), Data([42]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory + "-original/payload"))
    }

    func testRechecksExternalIgnoreRuleBeforeDeletion() throws {
        for changed in [false, true] {
            let name = changed ? "changed" : "unchanged"
            let checkout = try project(name, folder: false)
            try fixture.write(Data(".next/\n".utf8), at: "excludes")
            try git(["config", "core.excludesFile", fixture.home + "/excludes"], in: checkout.repoRoot)
            try fixture.write(Data([1]), at: name + "/.next/work")
            let ctx = fixture.context(projects: [checkout])
            let engine = CleanupEngine(sources: [ProjectSpaceSource()])
            var rows: [CleanupRow] = []
            engine.discoverAll(ctx) { rows = $0 }
            let row = try XCTUnwrap(rows.first)
            if changed { try fixture.write(Data(), at: "excludes") }
            let result = try XCTUnwrap(engine.perform([row], ctx).first)
            XCTAssertEqual(result.done, !changed, result.problems.joined())
            XCTAssertEqual(wtExists(checkout.repoRoot + "/.next/work"), changed)
        }
    }

    func testRechecksCleanLockAfterCheckingUse() throws {
        let checkout = try project("checkout")
        var armed = false
        let source = ProjectSpaceSource()
        let ctx = fixture.context(projects: [checkout], busy: {
            if armed {
                do { try self.git(["rm", "package-lock.json"], in: checkout.repoRoot) }
                catch { XCTFail("Could not stage the lock removal: \(error)") }
            }
            return []
        })
        let row = try XCTUnwrap(source.discover(ctx).first)
        armed = true
        let result = source.perform(row, ctx)
        XCTAssertFalse(result.done)
        XCTAssertEqual(result.freedBytes, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkout.repoRoot + "/node_modules/payload"))
    }

    func testUncertainUseSkipsOnlyAffectedDependency() throws {
        let blocked = try project("blocked"), safe = try project("safe")
        let source = ProjectSpaceSource()
        let base = fixture.context(projects: [blocked, safe])
        let ctx = CleanupContext(home: base.home, environment: base.environment, tools: base.tools, runner: base.runner,
                                 runningApps: [], ownBundleID: nil, projects: base.projects, now: base.now,
                                 isCancelled: base.isCancelled, sameVolumeAsHome: base.sameVolumeAsHome,
                                 resourceUsage: { $0.hasPrefix(blocked.repoRoot + "/") ? nil : [] })
        XCTAssertEqual(source.discover(ctx).compactMap(\.projectName), ["safe"])
        let rows = source.discover(base)
        let blockedRow = try XCTUnwrap(rows.first(where: { $0.projectName == "blocked" }))
        let safeRow = try XCTUnwrap(rows.first(where: { $0.projectName == "safe" }))
        XCTAssertFalse(source.perform(blockedRow, ctx).done)
        XCTAssertTrue(source.perform(safeRow, ctx).done)
    }

    private func project(_ name: String, ignore: Bool = true, folder: Bool = true, lastOpened: Date? = nil) throws -> DiscoveredProject {
        let root = try fixture.directory(name)
        try git(["init", "-q", "--template="], in: root)
        try git(["config", "core.excludesFile", "/dev/null"], in: root)
        try git(["config", "core.hooksPath", "/dev/null"], in: root)
        try fixture.write(Data("{}".utf8), at: name + "/package.json")
        try fixture.write(Data("{}".utf8), at: name + "/package-lock.json")
        try fixture.write(Data((ignore ? "node_modules/\n" : "").utf8), at: name + "/.gitignore")
        try git(["add", "."], in: root)
        try git(["-c", "user.name=Cala Tests", "-c", "user.email=tests@example.invalid", "-c", "commit.gpgsign=false",
                 "commit", "-qm", "initial"], in: root)
        if folder { try fixture.write(Data(repeating: 42, count: 1_100_000), at: name + "/node_modules/payload") }
        return .init(repoRoot: root, origins: [.userFolders], lastOpened: lastOpened)
    }

    private func git(_ arguments: [String], in path: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let result = WorktreeGit.run(arguments, cwd: path)
        XCTAssertEqual(result.status, 0, result.err, file: file, line: line)
        if result.status != 0 { throw NSError(domain: "Test Git", code: Int(result.status)) }
    }
}
