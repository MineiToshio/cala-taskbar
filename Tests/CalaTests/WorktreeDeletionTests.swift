import Darwin
import XCTest
@testable import Cala

final class WorktreeDeletionTests: XCTestCase {
    override func tearDown() {
        WTSandbox.cleanupAll()
        super.tearDown()
    }

    func testTurboSettingsAreExplicitInPreviewAndInventory() throws {
        let sb = try WTSandbox(), wt = sb.base + "/topic"
        try sb.write("package.json", "{}")
        try sb.write("package-lock.json", "{}")
        try sb.write(".gitignore", ".turbo/\n")
        try sb.commit("package")
        try sb.addWorktree(wt, branch: "topic")
        for file in ["cache/item", "cookies/id", "daemon/log", "runs/build", "turbo-1.log"] {
            try sb.write(".turbo/" + file, "generated", in: wt)
        }
        let config = ".turbo/config.json"
        for linked in [false, true] {
            if linked { try sb.write(config, "settings", in: wt) }
            let scan = WorktreeCleanupCore.scan(repoRoot: sb.repo, busyDirs: [], readOnly: true, pinInventory: false)
            var node = try XCTUnwrap(scan.roots.first)
            XCTAssertNotNil(WorktreeCleanupCore.previewWorktree(&node, isCancelled: { false }))
            let preview = node.ignoredLossSummary
            XCTAssertEqual(preview.explicitPaths, linked ? [Data(config.utf8)] : [])
            XCTAssertEqual(preview.rebuildFolders, [".turbo"])
            WorktreeCleanupCore.pinForDeletion(&node)
            XCTAssertNotNil(node.pinnedInventory)
            XCTAssertEqual(node.ignoredLossSummary, preview)
        }
    }

    func testIgnoredDraftAndPatch() throws {
        let sb = try WTSandbox(), wt = sb.repo + "/.claude/worktrees/topic"
        try sb.write(".git/info/exclude", ".next/\n")
        try sb.addWorktree(wt, branch: "topic")
        let files = [".next/borrador.tsx", "node_modules/pkg/local.patch"]
        for path in files { try sb.write(path, "unique", in: wt) }
        let fixture = try CleanupShardFixture()
        defer { try? fixture.remove() }
        let ctx = fixture.context(projects: [.init(repoRoot: sb.repo, origins: [.userFolders])])
        let scan = CleanupModel.scanRepos(ctx, engine: CleanupEngine(sources: [WorktreeMeasurementSource()]),
                                          logURL: URL(fileURLWithPath: sb.base + "/log"), readOnly: true)
        let row = try XCTUnwrap(scan.rows.first)
        XCTAssertEqual(row.node.ignoredPaths, Set(files.map { Data($0.utf8) }))
        XCTAssertFalse(row.preselectedForCleanup(now: .distantFuture))
        XCTAssertTrue(try XCTUnwrap(row.snapshotWarning).contains("2"))
        XCTAssertNotNil(WorktreeCleanupCore.remove(row.node, repoRoot: sb.repo, confirmed: true, busyDirs: []))
        XCTAssertTrue(files.allSatisfy { wtExists(wt + "/" + $0) })
        let model = CleanupModel()
        model.filter = .all
        model.worktrees = [row]
        model.toggleAllSelection()
        let confirmation = try XCTUnwrap(model.requestRemoval())
        XCTAssertEqual(confirmation.itemsWithLosses, 1)
        let loss = try XCTUnwrap(model.worktrees.first?.cleanupFacts(fullLosses: true).first { $0.kind == .loss }?.detail)
        for path in files { XCTAssertTrue(loss.contains(path)) }
        let outcome = WorktreeRemoval.run(model.worktreePlan, busy: { [] }, finishedOnly: true)
        XCTAssertEqual(outcome.removed, [wt], outcome.problems.joined())
        let ref = try XCTUnwrap(WTCases.calaRefs(sb).first)
        for path in files { XCTAssertNotEqual(wtRun("/usr/bin/git", ["cat-file", "-e", ref + ":" + path], cwd: sb.repo).status, 0) }
    }

    func testIgnoredBareRepositoryBlocksPreviewAndPin() throws {
        let sb = try WTSandbox(), wt = sb.base + "/topic"
        try sb.write(".gitignore", ".build/\n")
        try sb.write("Package.swift", "// package")
        try sb.write("Package.resolved", "{}")
        for file in ["HEAD", "objects/data", "refs/heads/main"] { try sb.write("fixture/" + file, "tracked") }
        try sb.commit("package")
        try sb.addWorktree(wt, branch: "topic")
        try sb.write(".build/HEAD", "build", in: wt)
        try sb.write(".build/objects/data", "generated", in: wt)
        func check(blocked: Bool) throws {
            let scan = WorktreeCleanupCore.scan(repoRoot: sb.repo, busyDirs: [], readOnly: true, pinInventory: false)
            var node = try XCTUnwrap(scan.roots.first)
            var preview = node
            XCTAssertEqual(WorktreeCleanupCore.previewWorktree(&preview, isCancelled: { false }) == nil, blocked)
            WorktreeCleanupCore.previewDeletion(&node, isCancelled: { false })
            XCTAssertEqual(node.pinnedInventory == nil, blocked)
            WorktreeCleanupCore.pinForDeletion(&node)
            XCTAssertEqual(node.pinnedInventory == nil, blocked)
        }
        try check(blocked: false)
        let bare = wt + "/.build/repositories/local"
        try sb.git(["init", "-q", "--bare", bare])
        let tree = try sb.git(["write-tree"], in: bare)
        let commit = try sb.git(["commit-tree", tree, "-m", "local only"], in: bare)
        try sb.git(["update-ref", "refs/heads/topic", commit], in: bare)
        try check(blocked: true)
        try sb.git(["pack-refs", "--all", "--prune"], in: bare)
        try check(blocked: true)
        XCTAssertEqual(try sb.git(["show", "-s", "--format=%s", "refs/heads/topic"], in: bare), "local only")
    }

    func testChangedPublishedRefs() throws {
        for change in ["delete", "move", "symbolic", "config", "history"] {
            let sb = try WTSandbox(), wt = sb.base + "/topic"
            try sb.addWorktree(wt, branch: "topic")
            let admin = try sb.git(["rev-parse", "--absolute-git-dir"], in: wt)
            try sb.write("config.worktree", "[custom]\n value = private\n", in: admin)
            let privateID = try sb.git(["commit-tree", "HEAD^{tree}", "-m", "private"])
            try sb.git(["update-ref", "refs/worktree/private", privateID], in: wt)
            try sb.write("draft", "local", in: wt)
            let node = try WTCases.node(sb, wt)
            var changed = false
            let issue = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], afterPublish: { ref in
                switch change {
                case "move": try sb.git(["update-ref", ref, "HEAD"])
                case "symbolic":
                    try sb.git(["update-ref", "refs/heads/same", ref])
                    try sb.git(["symbolic-ref", ref, "refs/heads/same"])
                case "config": try sb.git(["update-ref", "-d", ref.replacingOccurrences(of: "/work/", with: "/config/")])
                case "history":
                    let history = try sb.git(["for-each-ref", "--format=%(refname)", "refs/cala-backups/reflog"])
                    try sb.git(["update-ref", "-d", history])
                default: try sb.git(["update-ref", "-d", ref])
                }
                changed = true
            })
            XCTAssertTrue(changed, issue ?? change)
            XCTAssertNotNil(issue)
            XCTAssertTrue(wtExists(wt + "/draft"))
            XCTAssertTrue(wtExists(admin + "/HEAD"))
        }
    }

    func testFailedProcessInspection() throws {
        let sb = try WTSandbox(), wt = sb.base + "/topic"
        try sb.addWorktree(wt, branch: "topic")
        let node = try WTCases.node(sb, wt)
        for busy in [true, false] {
            let row = WorktreeRow(repoRoot: sb.repo, mainBranch: "main", node: node,
                                  usageUnknown: !busy, observedInUse: busy)
            var checks = 0
            let result = WorktreeRemoval.run(.init(deletions: [row]), usage: { _ in
                checks += 1
                return nil
            }, finishedOnly: true)
            XCTAssertEqual(checks, 1)
            XCTAssertFalse(result.problems.isEmpty)
            XCTAssertTrue(result.removed.isEmpty)
            XCTAssertTrue(wtExists(wt + "/README.md"))
        }
    }

    func testLateRegistrationOrProcess() throws {
        for change in ["lock", "index", "head", "registration", "usage"] {
            let sb = try WTSandbox(), wt = sb.base + "/topic"
            try sb.addWorktree(wt, branch: "topic")
            try sb.write("draft", "recover", in: wt)
            let admin = try sb.git(["rev-parse", "--absolute-git-dir"], in: wt)
            let node = try WTCases.node(sb, wt)
            var published = false
            let busy = WTSandbox.usage(at: wt)
            let usage = { published ? busy : WTSandbox.idleUsage }
            let issue = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [],
                checkAvailability: {
                    if change == "usage", usage().owner(in: wt) != nil {
                        throw WorktreeCleanupError(message: "busy")
                    }
                }, afterPublish: { _ in
                    switch change {
                    case "lock": try sb.git(["worktree", "lock", wt])
                    case "index": try sb.git(["add", "draft"], in: wt)
                    case "head":
                        let id = try sb.git(["commit-tree", "HEAD^{tree}", "-m", "new head"])
                        try sb.git(["update-ref", "refs/heads/topic", id])
                    case "registration": try sb.write("gitdir", sb.base + "/other/.git\n", in: admin)
                    default: break
                    }
                    published = true
                })
            XCTAssertTrue(published, issue ?? change)
            XCTAssertNotNil(issue, change)
            XCTAssertTrue(wtExists(wt + "/draft"))
            XCTAssertTrue(wtExists(admin + "/HEAD"))
            XCTAssertEqual(try sb.git(["show", XCTUnwrap(WTCases.calaRefs(sb).first) + ":draft"]), "recover")
        }
    }

    func testInterruptedDeletion() throws {
        let sb = try WTSandbox(), wt = sb.base + "/topic"
        try sb.addWorktree(wt, branch: "topic")
        try sb.write("draft", "recover", in: wt)
        let node = try WTCases.node(sb, wt)
        var first: String?
        let issue = WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], afterUnlink: { path in
            if first == nil {
                first = path
                do { try sb.write("new", "keep", in: wt) } catch { XCTFail(error.localizedDescription) }
            }
        })
        XCTAssertNotNil(first)
        XCTAssertTrue(try XCTUnwrap(issue).contains("refs/cala-backups/work/"))
        XCTAssertTrue(wtExists(wt + "/new"))
        XCTAssertTrue(wtExists(wt + "/.git"))
        let backups = CleanupBackups.list(repos: [sb.repo], trashLog: URL(fileURLWithPath: sb.base + "/log"))
        let branch = try CleanupBackups.restoreAsBranch(XCTUnwrap(backups.first { $0.kind == .work })).get()
        XCTAssertEqual(try sb.git(["show", branch + ":draft"]), "recover")
    }

    func testUnknownAdminData() throws {
        for path in ["unpublished-note", "cala-emptying/residual/draft"] {
            let sb = try WTSandbox(), wt = sb.base + "/topic"
            try sb.addWorktree(wt, branch: "topic")
            let admin = try sb.git(["rev-parse", "--absolute-git-dir"], in: wt)
            try sb.write(path, "keep", in: admin)
            let node = try WTCases.node(sb, wt)
            XCTAssertNotNil(WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true))
            XCTAssertTrue(wtExists(wt + "/.git"))
            XCTAssertTrue(wtExists(admin + "/" + path))
        }
    }

    func testMetadataNeedsApproval() throws {
        let sb = try WTSandbox(), wt = sb.base + "/topic"
        try sb.addWorktree(wt, branch: "topic")
        let path = wt + "/README.md"
        XCTAssertEqual(setxattr(path, "user.notes", "draft", 5, 0, 0), 0)
        let node = try WTCases.node(sb, wt)
        XCTAssertEqual(node.pinnedInventory?.metadataCount, 1)
        XCTAssertNotNil(WorktreeRow(repoRoot: sb.repo, mainBranch: "main", node: node).snapshotWarning)
        XCTAssertNotNil(WorktreeCleanupCore.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: []))
        XCTAssertTrue(wtExists(path))
    }

    func testSwapAtFirstUnlink() throws {
        let sb = try WTSandbox(), root = sb.base + "/tree"
        try sb.write("leaf", "approved", in: root)
        try sb.write("outside", "keep", in: sb.base)
        let pin = try XCTUnwrap(WorktreeCleanupCore.pinnedInventory(root))
        let id = try XCTUnwrap(WorktreeDirectoryID.read(root))
        let problem = WorktreeCleanupCore.deletePinnedTree(root, identity: id, inventory: pin, beforeFirstUnlink: {
            try FileManager.default.moveItem(atPath: root + "/leaf", toPath: sb.base + "/original")
            try FileManager.default.createSymbolicLink(atPath: root + "/leaf", withDestinationPath: sb.base + "/outside")
        })
        XCTAssertNotNil(problem)
        XCTAssertTrue(wtExists(root + "/leaf"))
        XCTAssertEqual(try String(contentsOfFile: sb.base + "/outside"), "keep")
        XCTAssertEqual(try String(contentsOfFile: sb.base + "/original"), "approved")
    }

    func testSwapAfterLastStat() throws {
        let sb = try WTSandbox(), root = sb.base + "/tree"
        try sb.write("leaf", "approved", in: root)
        try sb.write("outside", "untouched", in: sb.base)
        let fd = open(root, O_DIRECTORY | O_RDONLY | O_NOFOLLOW_ANY)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        var expected = stat()
        XCTAssertEqual(fstatat(fd, "leaf", &expected, AT_SYMLINK_NOFOLLOW), 0)
        let issue = CleanupFS.isolatedUnlink(parent: fd, name: "leaf", path: root + "/leaf",
                                             expected: expected, isCancelled: { false }, beforeMove: {
            XCTAssertEqual(renameat(fd, "leaf", fd, "original"), 0)
            XCTAssertEqual(symlinkat(sb.base + "/outside", fd, "leaf"), 0)
        })
        XCTAssertNotNil(issue)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: root + "/leaf"), sb.base + "/outside")
        XCTAssertEqual(try String(contentsOfFile: sb.base + "/outside"), "untouched")
        XCTAssertEqual(try String(contentsOfFile: root + "/original"), "approved")
    }

    func testRecoveryAfterNameCollision() throws {
        let sb = try WTSandbox(), root = sb.base + "/tree"
        try sb.write("leaf", "keep", in: root)
        let fd = open(root, O_DIRECTORY | O_RDONLY | O_NOFOLLOW_ANY)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        var expected = stat()
        XCTAssertEqual(fstatat(fd, "leaf", &expected, AT_SYMLINK_NOFOLLOW), 0)
        let issue = CleanupFS.isolatedUnlink(parent: fd, name: "leaf", path: root + "/leaf",
                                             expected: expected, isCancelled: { false }, verify: { _, _ in
            do { try sb.write("leaf", "new", in: root) } catch { XCTFail(error.localizedDescription) }
            return false
        })
        let holder = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: root).first(where: CleanupFS.isRecoveryName))
        let recovered = root + "/" + holder + "/leaf"
        XCTAssertTrue(try XCTUnwrap(issue).contains(recovered))
        XCTAssertNil(WorktreeCleanupCore.pinnedInventory(root))
        XCTAssertNil(CleanupFS.allowedPath(recovered, home: sb.base))
        XCTAssertEqual(try String(contentsOfFile: recovered), "keep")
        XCTAssertEqual(try String(contentsOfFile: root + "/leaf"), "new")
    }

    func testHardLinkRewriteKeepsIdentity() throws {
        let sb = try WTSandbox(), wt = sb.base + "/links"
        try sb.write("a", "first", in: wt)
        XCTAssertEqual(link(wt + "/a", wt + "/b"), 0)
        let inventory = try XCTUnwrap(WorktreeCleanupCore.pinnedInventory(wt))
        let identity = try XCTUnwrap(WorktreeDirectoryID.read(wt))
        var st = stat()
        XCTAssertEqual(lstat(wt + "/a", &st), 0)
        var visited = 0
        let error = WorktreeCleanupCore.deletePinnedTree(wt, identity: identity, inventory: inventory, beforeEntry: { path in
            if path == wt { return }
            visited += 1
            if visited == 2 {
                let fd = open(path, O_WRONLY | O_NOFOLLOW)
                XCTAssertGreaterThanOrEqual(fd, 0)
                defer { close(fd) }
                XCTAssertEqual(pwrite(fd, "other", 5, 0), 5)
                XCTAssertEqual(futimens(fd, [st.st_atimespec, st.st_mtimespec]), 0)
            }
        })
        XCTAssertNil(error)
        XCTAssertEqual(visited, 2)
        XCTAssertFalse(wtExists(wt))
    }

    func testRedirectedAncestorAndIndex() throws {
        let sb = try WTSandbox(), wt = sb.base + "/parent/topic"
        try sb.addWorktree(wt, branch: "topic")
        let node = try WTCases.node(sb, wt)
        let admin = try XCTUnwrap(node.adminPath)
        let fm = FileManager.default
        try fm.moveItem(atPath: admin + "/index", toPath: sb.base + "/original")
        try fm.createSymbolicLink(atPath: admin + "/index", withDestinationPath: sb.base + "/original")
        XCTAssertThrowsError(try WorktreeCleanupCore.snapshot(node))
        try fm.removeItem(atPath: admin + "/index")
        try fm.moveItem(atPath: sb.base + "/original", toPath: admin + "/index")
        try fm.moveItem(atPath: sb.base + "/parent", toPath: sb.base + "/other")
        try fm.createSymbolicLink(atPath: sb.base + "/parent", withDestinationPath: sb.base + "/other")
        XCTAssertLessThan(WorktreeCleanupCore.openNoFollow(wt, []), 0)
        XCTAssertThrowsError(try WorktreeCleanupCore.snapshot(node))
        XCTAssertTrue(wtExists(sb.base + "/other/topic/.git"))
    }

    func testIntegrationOutcomes() throws {
        let sb = try WTSandbox()
        let ctx = try RepoContext.load(sb.repo).get()
        let outside = try sb.git(["commit-tree", "HEAD^{tree}", "-m", "unrelated"])
        XCTAssertFalse(try ctx.integration(outside).get())
        guard case let .failure(error) = ctx.integration(String(repeating: "f", count: 40)) else { return XCTFail() }
        XCTAssertEqual(error.step, .base)
        try sb.git(["branch", "-m", "topic"])
        guard case let .failure(missing) = try RepoContext.load(sb.repo).get().integration(outside) else { return XCTFail() }
        XCTAssertEqual(missing.step, .base)
        XCTAssertNotEqual(missing.text, error.text)
    }

    func testDefaultAndBulkDiagnostics() throws {
        let sb = try WTSandbox(), model = CleanupModel()
        XCTAssertTrue(model.beginWindowSession())
        XCTAssertEqual(model.filter, .safe)
        model.filter = .all
        for name in ["ready", "locked", "failed", "checking"] {
            let path = sb.base + "/" + name
            try sb.addWorktree(path, branch: name)
            if name == "locked" { try sb.git(["worktree", "lock", path]) }
            var row = WorktreeRow(repoRoot: sb.repo, mainBranch: "main", node: try WTCases.node(sb, path))
            if name == "failed" { row.inventoryIssue = .init(.inventory, .unavailable) }
            if name == "checking" { row.checkingState = true }
            model.worktrees.append(row)
        }
        let leaves = try XCTUnwrap(model.visibleSections.first?.children.first?.children)
        let failed = try XCTUnwrap(leaves.first { $0.title == "failed" })
        XCTAssertFalse(failed.diagnostic)
        XCTAssertNotNil(failed.item)
        XCTAssertTrue(model.canToggle(failed))
        XCTAssertTrue(leaves.compactMap(\.item).allSatisfy(model.canSelect))
        model.toggleAllSelection()
        XCTAssertEqual(model.selectionCount, 3)
        model.worktrees[3].checkingState = false
        model.restoreChoices()
        XCTAssertEqual(Set(model.worktreePlan.rows.map(\.name)), ["ready", "failed", "checking"])
        model.toggleSelection(try XCTUnwrap(leaves.first { $0.title == "locked" }))
        XCTAssertEqual(model.selectionCount, 4)
        model.closeWindow()
    }
}
