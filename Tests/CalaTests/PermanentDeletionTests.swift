import Darwin
import XCTest
@testable import Cala

final class PermanentDeletionTests: XCTestCase {
    private typealias Core = WorktreeCleanupCore
    private let fm = FileManager.default

    override func tearDown() {
        WTSandbox.cleanupAll()
        super.tearDown()
    }

    private func fixture() throws -> (WTSandbox, String) {
        let sb = try WTSandbox(), wt = sb.repo + "/.claude/worktrees/topic"
        try sb.addWorktree(wt, branch: "topic")
        return (sb, wt)
    }

    private func preview(_ sb: WTSandbox) throws -> WorktreeRow {
        let scan = Core.scan(repoRoot: sb.repo, busyDirs: [], readOnly: true, pinInventory: false)
        return WorktreeRow(repoRoot: sb.repo, mainBranch: scan.mainBranch, node: try XCTUnwrap(scan.roots.first),
                           agentManaged: true).pinInventory(isCancelled: { false })
    }

    private func object(_ sb: WTSandbox, _ id: String) -> String {
        sb.repo + "/.git/objects/" + String(id.prefix(2)) + "/" + id.dropFirst(2)
    }

    func testCorruptOrRedirectedStorage() throws {
        for mode in ["corrupt", "link", "alternate", "replace", "promisor", "partial", "pack"] {
            let (sb, wt) = try fixture()
            try sb.write("local", "only staged copy", in: wt)
            try sb.git(["add", "local"], in: wt)
            let oid = try sb.git(["rev-parse", ":local"], in: wt)
            let file = object(sb, oid)
            let node = try WTCases.node(sb, wt)
            switch mode {
            case "corrupt":
                try fm.removeItem(atPath: file)
                try Data("invalid".utf8).write(to: URL(fileURLWithPath: file))
            case "link":
                try fm.createDirectory(atPath: wt + "/node_modules", withIntermediateDirectories: true)
                try fm.moveItem(atPath: file, toPath: wt + "/node_modules/blob")
                try fm.createSymbolicLink(atPath: file, withDestinationPath: wt + "/node_modules/blob")
            case "alternate":
                let root = wt + "/node_modules/objects"
                let suffix = String(file.dropFirst((sb.repo + "/.git/objects").count))
                try fm.createDirectory(atPath: root + "/" + oid.prefix(2), withIntermediateDirectories: true)
                try fm.moveItem(atPath: file, toPath: root + suffix)
                try sb.write(".git/objects/info/alternates", root + "\n")
            case "replace": try sb.git(["update-ref", "refs/replace/" + oid, oid])
            case "promisor": try sb.git(["config", "remote.origin.promisor", "true"])
            case "partial": try sb.git(["config", "extensions.partialClone", "origin"])
            default: try sb.write(".git/objects/pack/empty.promisor", "")
            }
            let offered = mode == "link" || mode == "alternate" ? try WTCases.node(sb, wt) : node
            XCTAssertNotNil(Core.remove(offered, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true), mode)
            XCTAssertEqual(WTCases.text(wt + "/local"), "only staged copy")
        }
    }

    func testRefuseOtherDeletionRootAndUnknownOwnership() throws {
        let (sb, wt) = try fixture()
        let node = try WTCases.node(sb, wt)
        let database = sb.repo + "/.git/objects"
        let issue = Core.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], deletionRoots: [database])
        XCTAssertNotNil(issue)
        XCTAssertTrue(wtExists(wt + "/README.md"))
        XCTAssertFalse(Core.owned(sb.base + "/gone"))
        try fm.createSymbolicLink(atPath: sb.base + "/alias", withDestinationPath: database)
        XCTAssertFalse(Core.owned(sb.base + "/alias"))
    }

    func testMissingPublishedBlob() throws {
        let (sb, wt) = try fixture()
        try sb.write("draft", "only copy", in: wt)
        var reached = false
        let issue = Core.remove(try WTCases.node(sb, wt), repoRoot: sb.repo, confirmed: true, busyDirs: [], afterPublish: { ref in
            try self.fm.removeItem(atPath: self.object(sb, try sb.git(["rev-parse", ref + ":draft"])))
            reached = true
        })
        XCTAssertTrue(reached, issue ?? "")
        XCTAssertNotNil(issue)
        XCTAssertTrue(wtExists(wt + "/draft"))
    }

    func testMappedEditsDuringReviewAndPublication() throws {
        for rel in ["node_modules/draft", "draft"] {
            let (sb, wt) = try fixture()
            try sb.write(rel, "AAAAA", in: wt)
            let fd = open(wt + "/" + rel, O_RDWR)
            let ptr = try XCTUnwrap(mmap(nil, 5, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0))
            close(fd)
            guard ptr != MAP_FAILED else { return XCTFail("mmap") }
            defer { munmap(ptr, 5) }
            ptr.storeBytes(of: UInt8(66), as: UInt8.self)
            let row = try preview(sb)
            if rel == "draft" {
                let approved = try XCTUnwrap(row.confirmedInventory(isCancelled: { false }))
                var reached = false
                let error = Core.remove(approved.node, repoRoot: sb.repo, confirmed: true, busyDirs: [], afterPublish: { _ in
                    reached = true
                    ptr.storeBytes(of: UInt8(67), as: UInt8.self)
                })
                XCTAssertTrue(reached, error ?? "")
                XCTAssertNotNil(error)
            } else {
                ptr.storeBytes(of: UInt8(67), as: UInt8.self)
                XCTAssertNil(row.confirmedInventory(isCancelled: { false }))
            }
            XCTAssertEqual(WTCases.text(wt + "/" + rel), "CAAAA")
            let usage = try XCTUnwrap(WorktreeProcessUsage.capture(includeSelf: true, pids: [getpid()]))
            XCTAssertTrue(usage.users(in: wt).contains { $0.pid == getpid() })
        }
    }

    func testRewriteAtIsolationRestoresName() throws {
        let (sb, wt) = try fixture()
        try sb.write("draft", "first", in: wt)
        let parent = open(wt, O_RDONLY | O_DIRECTORY)
        defer { close(parent) }
        var st = stat()
        XCTAssertEqual(fstatat(parent, "draft", &st, AT_SYMLINK_NOFOLLOW), 0)
        let result = CleanupFS.isolatedUnlink(parent: parent, name: "draft", path: wt + "/draft", expected: st,
            isCancelled: { false }, beforeMove: {
                let fd = openat(parent, "draft", O_WRONLY)
                XCTAssertEqual(pwrite(fd, "other", 5, 0), 5)
                XCTAssertEqual(futimens(fd, [st.st_atimespec, st.st_mtimespec]), 0)
                close(fd)
            })
        XCTAssertNotNil(result)
        XCTAssertEqual(WTCases.text(wt + "/draft"), "other")
    }

    func testStagingReplacementSurvives() throws {
        let (sb, wt) = try fixture()
        let base = sb.base
        let existing = Set(try fm.contentsOfDirectory(atPath: base))
        var path: String?
        let issue = Core.remove(try WTCases.node(sb, wt), repoRoot: sb.repo, confirmed: true, busyDirs: [], afterPublish: { _ in
            let created = try self.fm.contentsOfDirectory(atPath: base).filter { !existing.contains($0) && $0.hasPrefix("cala-objects-") }
            guard created.count == 1, let name = created.first else { return XCTFail("missing staging") }
            let dir = base + "/" + name
            try self.fm.moveItem(atPath: dir, toPath: sb.base + "/old")
            try sb.write("draft", "foreign", in: dir)
            path = dir
        }, temporaryDirectory: URL(fileURLWithPath: base))
        let dir = try XCTUnwrap(path, issue ?? "")
        defer { try? fm.removeItem(atPath: dir) }
        XCTAssertNotNil(issue)
        XCTAssertEqual(WTCases.text(dir + "/draft"), "foreign")
    }

    func testLockAfterFirstUnlink() throws {
        let (sb, wt) = try fixture()
        var count = 0
        let result = Core.remove(try WTCases.node(sb, wt), repoRoot: sb.repo, confirmed: true, busyDirs: [], afterUnlink: { _ in
            count += 1
            if count == 1 { XCTAssertEqual(wtRun("/usr/bin/git", ["worktree", "lock", wt], cwd: sb.repo).status, 0) }
        })
        XCTAssertNotNil(result)
        XCTAssertEqual(count, 1, result ?? "")
        XCTAssertTrue(wtExists(wt + "/.git"))
    }

    func testWorktreeProgressCountsFilesFromTheApprovedInventory() throws {
        let (sb, wt) = try fixture()
        try sb.write("nested/extra.txt", "saved", in: wt)
        let total = try sb.git(["ls-files", "--cached", "--others", "--exclude-standard", "-z"], in: wt)
            .split(separator: "\0").count + 1 // Git's worktree marker is also a file.
        let checkoutBytes = DiskEstimate.reclaimable(roots: [wt])
        var deletedBytes: Int64 = 0
        var phases: [CleanupDeletionPhase] = []
        var counts: [CleanupDeletionRun.Files] = []
        let issue = Core.remove(try WTCases.node(sb, wt), repoRoot: sb.repo, confirmed: true, busyDirs: [],
                                progress: { update in
            switch update {
            case let .phase(phase): phases.append(phase)
            case let .filesDeleted(deleted, total): counts.append(.init(deleted: deleted, total: total))
            }
        }, recordDeletedBytes: { deletedBytes += $0 })
        XCTAssertNil(issue)
        XCTAssertGreaterThanOrEqual(deletedBytes, checkoutBytes)
        XCTAssertGreaterThan(deletedBytes, 0)
        XCTAssertFalse(wtExists(wt))
        XCTAssertTrue(phases.contains(.backingUp))
        XCTAssertTrue(phases.contains(.verifying))
        XCTAssertEqual(phases.last, .deleting)
        XCTAssertEqual(counts, (0...total).map { .init(deleted: $0, total: total) })
    }

    func testPruneRetainsOnlyIndex() throws {
        let (sb, wt) = try fixture()
        try sb.write("stage", "only in index", in: wt)
        try sb.git(["add", "stage"], in: wt)
        try fm.removeItem(atPath: wt)
        let entry = try XCTUnwrap(Core.scan(repoRoot: sb.repo, busyDirs: [], readOnly: true).prunable.first)
        let result = Core.prune([entry], repoRoot: sb.repo, processUsage: { WTSandbox.idleUsage })
        XCTAssertFalse(result.values.compactMap { $0 }.isEmpty)
        XCTAssertTrue(wtExists(entry.adminDir + "/index"))
    }

    func testProjectBusyOrNewlyTracked() throws {
        for tracked in [false, true] {
            let (sb, _) = try fixture()
            try sb.write("package.json", "{}")
            try sb.commit("layout")
            try sb.write("node_modules/draft", "local")
            let f = try CleanupShardFixture()
            defer { try? f.remove() }
            var busy = false
            let ctx = f.context(projects: [.init(repoRoot: sb.repo, origins: [.userFolders])],
                                busy: { busy ? [sb.repo + "/node_modules/draft"] : [] })
            let source = ProjectSpaceSource(beforeDelete: { _ in
                if tracked { XCTAssertEqual(wtRun("/usr/bin/git", ["add", "-f", "node_modules/draft"], cwd: sb.repo).status, 0) }
                else { busy = true }
            })
            let row = try XCTUnwrap(source.discover(ctx).first)
            XCTAssertFalse(source.perform(row, ctx).done)
            XCTAssertTrue(wtExists(sb.repo + "/node_modules/draft"))
        }
    }

    func testCacheBecomesBusyAtRemoval() throws {
        let fixture = try CleanupShardFixture()
        defer { try? fixture.remove() }
        let root = try fixture.directory("Library/Caches/temporary")
        try fixture.write(Data([1]), at: "Library/Caches/temporary/local")
        var busy = false
        let ctx = fixture.context(busy: { busy ? [root + "/local"] : [] })
        let result = CleanupFS.emptyContentsMeasured(roots: [root], keep: [], context: ctx, stopBeforeRemoval: {
            busy = true
            return nil
        })
        XCTAssertTrue(busy)
        XCTAssertFalse(result.problems.isEmpty)
        XCTAssertTrue(wtExists(root + "/local"))
    }

    func testFirstRowWithLiveProcesses() throws {
        let (sb, _) = try fixture()
        let f = try CleanupShardFixture()
        defer { try? f.remove() }
        let projects = [DiscoveredProject(repoRoot: sb.repo, origins: [.userFolders])]
        var ctx = f.context(projects: projects)
        ctx.loadConfiguredProjects = { projects }
        ctx.scanUsage = CleanupLookup { WTSandbox.idleUsage }
        var first: TimeInterval?
        let start = ProcessInfo.processInfo.systemUptime
        _ = CleanupModel.scanRepos(ctx, engine: CleanupEngine(sources: [WorktreeMeasurementSource()]),
            logURL: URL(fileURLWithPath: sb.base + "/log"), readOnly: true, liveProcesses: true, onRow: { _ in
                if first == nil { first = ProcessInfo.processInfo.systemUptime - start }
            })
        let elapsed = try XCTUnwrap(first)
        print("First worktree row with live processes: \(elapsed) s")
        XCTAssertLessThan(elapsed, 2)
    }

    func testXcodePersonalRewrite() throws {
        let f = try CleanupShardFixture()
        defer { try? f.remove() }
        let ctx = f.context(), path = "Library/Developer/Xcode/DerivedData/Example/Build/draft"
        try f.write(Data("first".utf8), at: path)
        let source = XcodeSource(), row = try XCTUnwrap(source.discover(ctx).first)
        XCTAssertFalse(row.isRecommended)
        let fd = open(f.home + "/" + path, O_WRONLY | O_NOFOLLOW_ANY)
        var info = stat()
        XCTAssertEqual(fstat(fd, &info), 0)
        XCTAssertEqual(pwrite(fd, "other", 5, 0), 5)
        XCTAssertEqual(futimens(fd, [info.st_atimespec, info.st_mtimespec]), 0)
        close(fd)
        XCTAssertFalse(source.perform(row, ctx).done)
        XCTAssertEqual(WTCases.text(f.home + "/" + path), "other")
    }

    func testFailedInventoryRetriedAndReported() throws {
        let (sb, wt) = try fixture()
        try sb.write("node_modules/package/.git", "nested", in: wt)
        let row = try preview(sb)
        XCTAssertNotNil(row.inventoryIssue)
        let model = CleanupModel()
        model.filter = .all
        model.worktrees = [row]
        model.toggleAllSelection()
        XCTAssertNotNil(model.requestRemoval())
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !model.preparingConfirmation }, object: nil)
        wait(for: [ready], timeout: 5)
        let confirmation = try XCTUnwrap(model.confirmation)
        let warning = try XCTUnwrap(confirmation.items.first?.warning)
        XCTAssertTrue(warning.contains(tx("This worktree will be kept.", "Se conservará este worktree.")))
        let finished = expectation(description: "kept with explanation")
        model.performRemoval(runWorktrees: { plan in
            XCTAssertEqual(plan.deletions.first?.inventoryRetryFailed, true)
            return WorktreeRemoval.run(plan, busy: { [] }, finishedOnly: true)
        }, finished: { finished.fulfill() })
        wait(for: [finished], timeout: 5)
        XCTAssertEqual(model.result?.skipped, 1)
        XCTAssertTrue(wtExists(wt + "/node_modules/package/.git"))
    }

    func testSharedLoginAllowsBulkButLateLockNeedsIndividualClick() throws {
        let (sb, wt) = try fixture()
        let model = CleanupModel()
        _ = model.beginWindowSession()
        model.filter = .all
        var row = try preview(sb)
        row.checkingState = true
        model.worktrees = [row]
        model.toggleAllSelection()
        XCTAssertTrue(model.hasSelectionIntent)
        model.closeWindow()
        try sb.git(["worktree", "lock", wt])
        _ = model.beginWindowSession()
        model.worktrees = [try preview(sb)]
        model.restoreChoices()
        XCTAssertTrue(model.worktreePlan.isEmpty)
        try sb.git(["worktree", "unlock", wt])
        row = try preview(sb)
        row.otherLoginUnknown = true
        model.worktrees = [row]
        model.restoreChoices()
        XCTAssertFalse(row.preselectedForCleanup(now: .distantFuture))
        model.toggleAllSelection()
        XCTAssertEqual(model.worktreePlan.deletions.count, 1)
        XCTAssertFalse(try XCTUnwrap(model.worktreePlan.deletions.first).individuallyApproved)
        XCTAssertFalse(CleanupItem.worktree(row).visible(in: .safe))
        XCTAssertTrue(WorktreeRemoval.run(model.worktreePlan, busy: { [] }, finishedOnly: true).removed.isEmpty)
        XCTAssertTrue(try XCTUnwrap(model.requestRemoval()?.items.first?.warning).contains(try XCTUnwrap(row.sharedUseWarning)))
        model.closeWindow()
    }

    func testRediscoveryAndLongRestore() throws {
        for name in [String(repeating: "a", count: 240), String(repeating: "ñ", count: 100)] {
            let sb = try WTSandbox(), wt = sb.base + "/" + name
            try sb.addWorktree(wt, branch: "topic")
            let f = try CleanupShardFixture()
            defer { try? f.remove() }
            let roots = URL(fileURLWithPath: f.home + "/roots.json"), trash = URL(fileURLWithPath: f.home + "/trash.json")
            let engine = CleanupEngine(sources: [WorktreeMeasurementSource()])
            let ctx = f.context(projects: [.init(repoRoot: sb.repo, origins: [.userFolders])])
            let first = CleanupModel.scanRepos(ctx, engine: engine, logURL: trash, cachedRootsURL: roots)
            XCTAssertEqual(first.rows.count, 1)
            let result = WorktreeRemoval.run(.init(deletions: first.rows), usage: { _ in [] }, finishedOnly: true, recoveryLog: trash)
            XCTAssertEqual(CleanupBackups.list(repos: [], trashLog: trash).count, 1)
            XCTAssertEqual(result.removed, [wt], result.problems.joined())
            for _ in 0..<2 {
                let list = CleanupModel.scanRepos(f.context(), engine: engine, logURL: trash, cachedRootsURL: roots)
                let backup = try XCTUnwrap(list.backups.first)
                let branch = try CleanupBackups.restoreAsBranch(backup).get()
                XCTAssertEqual(try sb.git(["rev-parse", branch]), backup.sha)
            }
        }
    }

    func testFilterAndLossNames() throws {
        let (sb, wt) = try fixture()
        try sb.write(".gitattributes", "README.md filter=lfs\n", in: wt)
        XCTAssertNotNil(try preview(sb).node.filterReview)
        try sb.git(["config", "filter.lfs.clean", "cat"])
        try sb.write("README.md", "real modification", in: wt)
        try sb.write("draft", "untracked", in: wt)
        try sb.write("node_modules/private", "ignored", in: wt)
        try sb.git(["worktree", "lock", wt])
        let row = try preview(sb)
        XCTAssertTrue(row.node.changes.contains { $0.path == "README.md" })
        XCTAssertTrue(row.lossDetails.contains { $0.contains("draft") })
        XCTAssertTrue(row.lossDetails.contains { $0.contains("node_modules/private") })
    }

    func testKnownGitFilesAndSampledActivity() throws {
        let (sb, wt) = try fixture()
        try sb.write("note", "x", in: wt)
        try sb.commit("edited msg", in: wt)
        try sb.git(["fetch", "-q", sb.repo, "main"], in: wt)
        let admin = try sb.git(["rev-parse", "--absolute-git-dir"], in: wt)
        try sb.write("COMMIT_EDITMSG", "edited msg\n\n# Please enter a message\n", in: admin)
        try sb.write("MERGE_MSG", "pending merge message", in: admin)
        try sb.write("AUTO_MERGE", try sb.git(["rev-parse", "HEAD^{tree}"]) + "\n", in: admin)
        try sb.write("ORIG_HEAD", try sb.git(["rev-parse", "HEAD"]) + "\n", in: admin)
        var row = try preview(sb)
        row.node.lastActivity = .distantPast
        let result = WorktreeRemoval.run(.init(deletions: [row]), busy: { [] }, finishedOnly: true)
        XCTAssertEqual(result.removed, [wt], result.problems.joined())
    }

    func testRunningBinaryBlocksDeletion() throws {
        let sb = try WTSandbox(), wt = sb.base + "/topic"
        try sb.addWorktree(wt, branch: "topic")
        let source = sb.base + "/s.c", binary = wt + "/tool"
        try Data("#include <unistd.h>\nint main(){sleep(30);return 0;}\n".utf8).write(to: URL(fileURLWithPath: source))
        XCTAssertEqual(wtRun("/usr/bin/cc", ["-o", binary, source], cwd: sb.base).status, 0)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        try process.run()
        defer { process.terminate() }
        usleep(300_000)
        let node = try WTCases.node(sb, wt)
        let busy = try XCTUnwrap(Cleanup.busyPaths(for: wt, includeSelf: false, processUsage: {
            WorktreeProcessUsage.capture(includeSelf: $0, pids: [process.processIdentifier])
        }))
        XCTAssertEqual(busy, [wt])
        let issue = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: busy, approvedLoss: true)
        XCTAssertNotNil(issue, "deleted a worktree whose executable is running")
    }

    func testReadDoesNotRunGpg() throws {
        let sb = try WTSandbox()
        let script = sb.base + "/fakegpg.sh", marker = sb.base + "/marker.txt"
        try Data("""
        #!/bin/sh
        echo "RAN $*" >> "\(marker)"
        if echo "$*" | grep -q -- "-bsau"; then cat >/dev/null; echo "[GNUPG:] SIG_CREATED " >&2; printf -- "-----BEGIN PGP SIGNATURE-----\\n\\nAAAA\\n-----END PGP SIGNATURE-----\\n"; fi
        exit 0
        """.utf8).write(to: URL(fileURLWithPath: script))
        chmod(script, 0o755)
        try sb.git(["-c", "gpg.program=" + script, "commit", "-q", "--allow-empty", "-S", "-m", "signed"])
        try? FileManager.default.removeItem(atPath: marker)
        try sb.git(["config", "gpg.program", script])
        try sb.git(["config", "log.showSignature", "true"])
        _ = WorktreeCleanupCore.recentActivity(wt: sb.repo, admin: nil)
        let ran = (try? String(contentsOfFile: marker, encoding: .utf8)) ?? ""
        XCTAssertTrue(ran.isEmpty, "a read-only Cala git call executed the repository's gpg.program")
    }

    /// Cost of isolated unlink compared with a plain recursive removal.
    func testIsolatedUnlinkCost() throws {
        let base = wtReal(NSTemporaryDirectory()) + "/reviewo-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: base) }
        func make(_ dir: String) throws {
            for d in 0..<50 {
                let sub = dir + "/d\(d)"
                try FileManager.default.createDirectory(atPath: sub, withIntermediateDirectories: true)
                for f in 0..<100 { try Data("x".utf8).write(to: URL(fileURLWithPath: sub + "/f\(f)")) }
            }
        }
        let a = base + "/a", b = base + "/b"
        try make(a); try make(b)
        let inventory = try XCTUnwrap(WorktreeCleanupCore.pinnedInventory(a))
        let identity = try XCTUnwrap(WorktreeDirectoryID.read(a))
        var start = Date()
        let issue = WorktreeCleanupCore.deletePinnedTree(a, identity: identity, inventory: inventory)
        let pinned = Date().timeIntervalSince(start)
        start = Date()
        try FileManager.default.removeItem(atPath: b)
        let plain = Date().timeIntervalSince(start)
        XCTAssertNil(issue)
        print("5000 files: deletePinnedTree \(pinned)s (issue \(issue ?? "nil")), FileManager.removeItem \(plain)s")
    }
}
