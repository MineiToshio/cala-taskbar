import Darwin
import XCTest
@testable import Cala

final class DeletionRecheckTests: XCTestCase {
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

    private func row(_ sb: WTSandbox, pending: Bool = false) throws -> WorktreeRow {
        let scan = Core.scan(repoRoot: sb.repo, busyDirs: [], readOnly: true, pinInventory: false)
        var result = WorktreeRow(repoRoot: sb.repo, mainBranch: scan.mainBranch, node: try XCTUnwrap(scan.roots.first),
                                 agentManaged: true)
        result.checkingState = pending
        result.measuringSize = pending
        return pending ? result : result.pinInventory(isCancelled: { false })
    }

    func testSearchRightsUseACLAndMembership() throws {
        let f = try CleanupShardFixture()
        defer { try? f.remove() }
        let path = try f.directory("home"), sub = try f.directory("home/Library/Caches")
        let stranger = WorktreeProcessUsage.Login(uid: geteuid() + 100, groups: [])
        var info = stat()
        XCTAssertEqual(lstat(path, &info), 0)
        let member = WorktreeProcessUsage.Login(uid: geteuid() + 100, groups: [info.st_gid])
        func search(_ login: WorktreeProcessUsage.Login) -> Bool {
            var st = stat()
            XCTAssertEqual(lstat(path, &st), 0)
            return login.canSearch(path, st)
        }
        XCTAssertEqual(chmod(path, 0o700), 0)
        XCTAssertEqual(wtRun("/bin/chmod", ["+a", "everyone deny delete", path], cwd: f.home).status, 0)
        XCTAssertFalse(search(stranger))
        XCTAssertFalse(WorktreeProcessUsage.sharedLocation(sub, login: stranger))
        XCTAssertEqual(chmod(path, 0o750), 0)
        XCTAssertFalse(search(stranger))
        XCTAssertTrue(search(member))
        XCTAssertEqual(chmod(path, 0o755), 0)
        XCTAssertTrue(search(stranger))
        XCTAssertEqual(chmod(path, 0o700), 0)
        XCTAssertEqual(wtRun("/bin/chmod", ["+a", "everyone allow search", path], cwd: f.home).status, 0)
        XCTAssertTrue(search(stranger))
        XCTAssertEqual(wtRun("/bin/chmod", ["-N", path], cwd: f.home).status, 0)
    }

    func testReachableAccountIsSectionMetadataAndObservedAccountIsInUse() throws {
        let fixture = try CleanupShardFixture()
        defer { try? fixture.remove() }
        let root = try fixture.directory("Library/Developer/Xcode/DerivedData/Example")
        let uid = geteuid() + 1
        let login = WorktreeProcessUsage.Login(uid: geteuid(), groups: [getegid()])
        let owner = WorktreeProcessUsage.Owner(pid: 9000, name: "example", identity: nil, observedUID: uid)
        let users: [String: Set<WorktreeProcessUsage.Owner>] = [root: [owner]]
        for observed in [false, true] {
            // Simulate reachability using the current UID so the fixture can keep its private permissions.
            let usage = WorktreeProcessUsage(owners: observed ? users : [:], watchers: [], inaccessible: 0,
                                             otherLogins: [], ownInspectionFailed: false, loginAccounts: [login])
            var row = CleanupRow(id: "xcode:example", source: .xcode, title: "Example", detail: "",
                                 paths: [root], safety: .safe, recognized: true, autoMarkable: true,
                                 estimate: .init(bytes: 4096, kind: .exact), operation: .removeItems([root]))
            row.reachableLoginUsers = usage.reachableLoginUsers(in: root)
            row.reviewActiveUsers(usage.users(in: root))
            let model = CleanupModel()
            model.rows = [row]
            model.filter = .all
            let section = try XCTUnwrap(model.visibleSections.first)
            XCTAssertEqual(section.items.flatMap(\.reachableUsers), [login.uid])
            XCTAssertEqual(model.visibleReachableUsers, [login.uid])
            XCTAssertTrue(model.visibleLoginAccess.isEmpty)
            XCTAssertEqual(row.observedOtherLoginUsers, observed ? [uid] : [])
            XCTAssertEqual(row.activeUser, observed ? owner : nil)
            XCTAssertFalse(row.isUnverified)
            XCTAssertEqual(CleanupItem.offer(row).visible(in: .safe), !observed)
        }
    }

    func testCacheApprovalIsScopedToWarnedLogin() throws {
        let f = try CleanupShardFixture()
        defer { try? f.remove() }
        let rel = "Library/Developer/Xcode/DerivedData/App/Build/local"
        try f.write(Data("draft".utf8), at: rel)
        var ctx = f.context()
        ctx.deferChecks = true
        // Simulate a login with access to the private test tree without changing a real account.
        let login = WorktreeProcessUsage.Login(uid: geteuid(), groups: [getegid()])
        let usage = WorktreeProcessUsage(owners: [:], watchers: [], inaccessible: 1, otherLogins: [login], ownInspectionFailed: false)
        ctx.scanUsage = CleanupLookup { usage }
        ctx.liveUsage = { usage }
        let engine = CleanupEngine(sources: [XcodeSource()])
        var rows = [CleanupRow]()
        engine.discoverAll(ctx) { rows = $0 }
        var item = try XCTUnwrap(rows.first)
        item.estimate = .init(bytes: 4096, kind: .exact)
        XCTAssertEqual(item.otherLoginUsers, [login.uid])
        XCTAssertFalse(CleanupItem.offer(item).visible(in: .safe))
        XCTAssertFalse(XcodeSource().perform(item, ctx).done)
        let model = CleanupModel(scanContext: ctx)
        model.filter = .all
        model.rows = [item]
        model.toggleAllSelection()
        XCTAssertEqual(model.selectedLoginAccess.map(\.id), [login.uid])
        XCTAssertEqual(model.selectedLoginAccess.first?.itemIDs, [item.id])
        XCTAssertNil(model.requestRemoval())
        XCTAssertNotNil(model.requestRemoval(approvedAccounts: [login.uid]))
        model.discardConfirmation()
        ctx.approvedLoginUsers = item.otherLoginUsers
        var unavailable = ctx
        unavailable.liveUsage = {
            WorktreeProcessUsage(owners: [:], watchers: [], inaccessible: 2, otherLogins: [login], ownInspectionFailed: true)
        }
        XCTAssertFalse(XcodeSource().perform(item, unavailable).done)
        XCTAssertTrue(wtExists(f.home + "/" + rel))
        ctx.approvedLoginUsers = []
        item.sharedUseApproved = true
        XCTAssertTrue(try XCTUnwrap(engine.perform([item], ctx).first).done)
        XCTAssertFalse(wtExists(f.home + "/" + rel))
    }

    func testIncompleteInspectionCannotApproveWorktreeOrListener() throws {
        let (sb, wt) = try fixture()
        var candidate = try row(sb)
        let login = WorktreeProcessUsage.Login(uid: geteuid(), groups: [])
        func usage(failed: Bool) -> WorktreeProcessUsage {
            .init(owners: [:], watchers: [], inaccessible: 1, otherLogins: [login], ownInspectionFailed: failed)
        }
        candidate.otherLoginUnknown = true
        candidate.otherLoginUsers = [login.uid]
        XCTAssertNil(WorktreeRemoval.approvedUsage(candidate, snapshot: usage(failed: false)))
        candidate.sharedUseApproved = true
        XCTAssertEqual(WorktreeRemoval.approvedUsage(candidate, snapshot: usage(failed: false)), [])
        XCTAssertNil(WorktreeRemoval.approvedUsage(candidate, snapshot: usage(failed: true)))
        XCTAssertNil(WorktreeRemoval.approvedUsage(candidate, snapshot: nil))
        candidate.otherLoginUsers = []
        XCTAssertNil(WorktreeRemoval.approvedUsage(candidate, snapshot: usage(failed: false)))
        XCTAssertFalse(WorktreeProcessUsage.uninspectableSystemUID(nil))
        XCTAssertFalse(WorktreeProcessUsage.uninspectableSystemUID(geteuid()))
        XCTAssertFalse(WorktreeProcessUsage.uninspectableSystemUID(501))
        XCTAssertTrue(WorktreeProcessUsage.uninspectableSystemUID(1))
        XCTAssertTrue(wtExists(wt))
    }

    func testCacheChecksUsageOnceBeforeDeletion() throws {
        let f = try CleanupShardFixture()
        defer { try? f.remove() }
        let root = try f.directory("Library/Caches/Foo")
        for i in 1...3 { try f.write(Data([1]), at: "Library/Caches/Foo/\(i)") }
        var calls = 0
        var ctx = f.context(busy: { calls += 1; return calls == 1 ? [] : nil })
        ctx.approvedEntries = try XCTUnwrap(CleanupFS.cacheInventory(root, ctx) { _, _ in true })
        XCTAssertTrue(CleanupFS.emptyContents(roots: [root], keep: [], context: ctx).isEmpty)
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: root).isEmpty)
        XCTAssertEqual(calls, 1)
    }

    func testLostSnapshotBetweenTopLevelEntries() throws {
        for loseRef in [false, true] {
            let (sb, wt) = try fixture()
            let drafts = (0..<5).map { "draft\($0)" }
            for path in drafts { try sb.write(path, "unique \(path)", in: wt) }
            var ref = "", survivor = "", count = 0, notices = [String]()
            let issue = Core.remove(try WTCases.node(sb, wt), repoRoot: sb.repo, confirmed: true, busyDirs: [],
                afterPublish: { ref = $0 }, afterUnlink: { _ in
                    count += 1
                    guard count == 1 else { return }
                    do {
                        survivor = try XCTUnwrap(drafts.first { wtExists(wt + "/" + $0) })
                        if loseRef { try sb.git(["update-ref", "-d", ref]) }
                        else {
                            let id = try sb.git(["rev-parse", ref + ":" + survivor])
                            try self.fm.removeItem(atPath: sb.repo + "/.git/objects/" + String(id.prefix(2)) + "/" + id.dropFirst(2))
                        }
                    } catch { XCTFail("\(error)") }
                }, integrityFailure: { notices.append($0) })
            XCTAssertNil(issue)
            XCTAssertTrue(notices.contains { $0.contains("will not expire") || $0.contains("no caducará") }, notices.joined())
            XCTAssertFalse(try XCTUnwrap(CleanupBundle.list(support: URL(fileURLWithPath: sb.base)).first).mayExpire)
            XCTAssertGreaterThan(count, 1)
            XCTAssertFalse(wtExists(wt))
            let backups = CleanupBackups.list(repos: [], trashLog: URL(fileURLWithPath: sb.base + "/log"))
            let backup = try XCTUnwrap(backups.first { $0.ref == ref })
            let branch = try CleanupBackups.restoreAsBranch(backup).get()
            for draft in drafts { XCTAssertEqual(try sb.git(["show", branch + ":" + draft]), "unique " + draft) }
        }
    }

    func testInPlaceEditAfterBackupPublicationKeepsWorktree() throws {
        let (sb, wt) = try fixture()
        let file = wt + "/draft.txt"
        try sb.write("draft.txt", "original", in: wt)
        let original = try XCTUnwrap(CleanupFS.Identity.read(file))
        let modified = try XCTUnwrap(fm.attributesOfItem(atPath: file)[.modificationDate] as? Date)
        var savedRef: String?
        let issue = Core.remove(try WTCases.node(sb, wt), repoRoot: sb.repo, confirmed: true, busyDirs: [],
            afterPublish: { ref in
                savedRef = ref
                let writer = try FileHandle(forWritingTo: URL(fileURLWithPath: file))
                try writer.write(contentsOf: Data("modified".utf8))
                try writer.close()
                try self.fm.setAttributes([.modificationDate: modified], ofItemAtPath: file)
                XCTAssertEqual(CleanupFS.Identity.read(file)?.inode, original.inode)
                XCTAssertEqual(CleanupFS.Identity.read(file)?.size, original.size)
            })
        XCTAssertTrue(try XCTUnwrap(issue).contains(tx("changed during backup", "cambió durante el respaldo")))
        XCTAssertEqual(WTCases.text(file), "modified")
        XCTAssertEqual(try sb.git(["show", try XCTUnwrap(savedRef) + ":draft.txt"]), "original")
        XCTAssertTrue(wtExists(wt + "/.git"))
    }

    func testOnlyReachableObjectsAreVerified() throws {
        let (sb, wt) = try fixture()
        try sb.write("unrelated", "not in any ref")
        let id = try sb.git(["hash-object", "-w", "unrelated"])
        let path = sb.repo + "/.git/objects/" + String(id.prefix(2)) + "/" + id.dropFirst(2)
        try fm.removeItem(atPath: String(path))
        try Data("bad".utf8).write(to: URL(fileURLWithPath: String(path)))
        let node = try WTCases.node(sb, wt)
        let start = ProcessInfo.processInfo.systemUptime
        let issue = Core.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [])
        print("Scoped Git deletion: \(ProcessInfo.processInfo.systemUptime - start) s")
        XCTAssertNil(issue)
        XCTAssertFalse(wtExists(wt))
    }

    func testHashMismatchWithValidZlibIsRejected() throws {
        let (sb, wt) = try fixture()
        try sb.write("draft", "only data", in: wt)
        try sb.write("wrong", "bad bytes")
        let other = try sb.git(["hash-object", "-w", "wrong"])
        func object(_ id: String) -> String {
            sb.repo + "/.git/objects/" + String(id.prefix(2)) + "/" + id.dropFirst(2)
        }
        var replaced = false
        let issue = Core.remove(try WTCases.node(sb, wt), repoRoot: sb.repo, confirmed: true, busyDirs: [], afterPublish: { ref in
            let file = object(try sb.git(["rev-parse", ref + ":draft"]))
            try self.fm.removeItem(atPath: file)
            try self.fm.copyItem(atPath: object(other), toPath: file)
            replaced = true
        })
        XCTAssertTrue(replaced, issue ?? "")
        XCTAssertNotNil(issue)
        XCTAssertEqual(WTCases.text(wt + "/draft"), "only data")
    }

    func testRegistrationAndBranchAfterAvailability() throws {
        for moveHead in [true, false] {
            let (sb, wt) = try fixture()
            let new = try sb.git(["commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "other"])
            let node = try WTCases.node(sb, wt), admin = try XCTUnwrap(node.adminPath)
            var published = false, changed = false, count = 0
            let issue = Core.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], checkAvailability: {
                guard published && !changed else { return }
                if moveHead { try sb.git(["update-ref", "refs/heads/topic", new]) }
                else { try sb.write("gitdir", sb.base + "/other/.git\n", in: admin) }
                changed = true
            }, afterPublish: { _ in published = true }, afterUnlink: { _ in count += 1 })
            XCTAssertTrue(changed, issue ?? "")
            XCTAssertNotNil(issue)
            XCTAssertEqual(count, 0)
            XCTAssertTrue(wtExists(wt + "/README.md"))
        }
    }

    func testNoProcessProbeDuringDeletion() throws {
        let (sb, wt) = try fixture()
        let busy = WTSandbox.usage(at: wt)
        var count = 0, found = false
        let usage = { count == 0 ? WTSandbox.idleUsage : busy }
        let issue = Core.remove(try WTCases.node(sb, wt), repoRoot: sb.repo, confirmed: true, busyDirs: [], checkAvailability: {
            found = usage().owner(in: wt) != nil
            if found { throw WorktreeCleanupError(message: "busy") }
        }, afterUnlink: { _ in count += 1 })
        XCTAssertNil(issue)
        XCTAssertFalse(found)
        XCTAssertGreaterThan(count, 1)
        XCTAssertFalse(wtExists(wt))
    }

    func testMappedWriterWarningWithoutRehash() throws {
        let (sb, wt) = try fixture()
        let file = "node_modules/package/draft"
        try sb.write(file, "AAAAA", in: wt)
        let child = Process(), input = Pipe(), output = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-c", """
            import mmap, os, sys
            with open(sys.argv[1], 'r+b') as f:
                page = mmap.mmap(f.fileno(), 5)
            for value in [66, 67]:
                page[0] = value
                os.write(1, bytes([value]))
                os.read(0, 1)
            page.close()
            """, wt + "/" + file]
        child.standardInput = input
        child.standardOutput = output
        try child.run()
        defer { if child.isRunning { child.terminate(); child.waitUntilExit() } }
        XCTAssertEqual(output.fileHandleForReading.readData(ofLength: 1), Data([66]))
        let f = try CleanupShardFixture()
        defer { try? f.remove() }
        var ctx = f.context(projects: [.init(repoRoot: sb.repo, origins: [.userFolders])])
        ctx.scanUsage = CleanupLookup { WorktreeProcessUsage.capture(pids: [child.processIdentifier]) }
        let scan = CleanupModel.scanRepos(ctx, engine: CleanupEngine(sources: [WorktreeMeasurementSource()]),
            logURL: URL(fileURLWithPath: sb.base + "/log"), readOnly: true, liveProcesses: true)
        let preview = try XCTUnwrap(scan.rows.first)
        XCTAssertEqual(preview.node.pinnedInventory?.aggregateCount, 1)
        XCTAssertTrue(preview.processUsers.contains { $0.pid == child.processIdentifier })
        XCTAssertTrue(preview.node.ignoredPaths.contains(Data(file.utf8)))
        XCTAssertFalse(CleanupItem.worktree(preview).visible(in: .safe))
        input.fileHandleForWriting.write(Data([1]))
        XCTAssertEqual(output.fileHandleForReading.readData(ofLength: 1), Data([67]))
        // Keep the dirty mapping live. No close, fsync or extra write may help the comparison.
        XCTAssertNotNil(preview.confirmedInventory(isCancelled: { false }))
        XCTAssertEqual(WTCases.text(wt + "/" + file), "CAAAA")
        let model = CleanupModel()
        model.filter = .all
        model.worktrees = [preview]
        model.toggleSelection(try XCTUnwrap(model.visibleSections.first?.children.first))
        let warning = try XCTUnwrap(model.requestRemoval()?.processQuitNotice)
        XCTAssertTrue(warning.contains(try XCTUnwrap(preview.processUsers.first).cleanupName))
        XCTAssertTrue(warning.contains(tx("unsaved work may be lost", "se puede perder lo no guardado")))
        model.closeWindow()
        input.fileHandleForWriting.closeFile()
        child.waitUntilExit()
        try sb.write(file, "DAAAA", in: wt)
        XCTAssertNotNil(preview.confirmedInventory(isCancelled: { false }))
        XCTAssertEqual(WTCases.text(wt + "/" + file), "DAAAA")
    }

    func testRetryRepinsAndRequiresNewSelection() throws {
        let (sb, wt) = try fixture()
        try sb.write("node_modules/package/.git", "nested", in: wt)
        try sb.write("node_modules/package/draft", "first", in: wt)
        let preview = try row(sb)
        XCTAssertNotNil(preview.inventoryIssue)
        try fm.removeItem(atPath: wt + "/node_modules/package/.git")
        try sb.write("node_modules/package/draft", "second", in: wt)
        XCTAssertNil(preview.confirmedInventory(isCancelled: { false }))
        let model = CleanupModel()
        model.filter = .all
        model.worktrees = [preview]
        model.toggleAllSelection()
        XCTAssertNotNil(model.requestRemoval())
        XCTAssertNil(model.worktrees.first?.node.pinnedInventory)
        XCTAssertFalse(model.working)
        model.discardConfirmation()
        XCTAssertNil(model.worktrees.first?.node.pinnedInventory)
        XCTAssertEqual(model.worktreePlan.deletions.count, 1)
        XCTAssertNotNil(model.requestRemoval())
        let finished = expectation(description: "inventory checked after confirmation")
        model.performRemoval(runWorktrees: { _ in XCTFail("changed selection reached deletion"); return .init() },
                             finished: { finished.fulfill() })
        wait(for: [finished], timeout: 5)
        XCTAssertNil(model.confirmation)
        XCTAssertTrue(model.worktreePlan.isEmpty)
        XCTAssertNotNil(model.worktrees.first?.node.pinnedInventory)
        XCTAssertEqual(WTCases.text(wt + "/node_modules/package/draft"), "second")
        model.toggleAllSelection()
        XCTAssertEqual(model.worktreePlan.deletions.count, 1)
        model.closeWindow()
    }

    func testPreparationAbortMarksEveryOtherSelectionNotExecuted() throws {
        let (sb, wt) = try fixture()
        try sb.write("node_modules/package/.git", "nested", in: wt)
        let blocked = try row(sb)
        XCTAssertNotNil(blocked.inventoryIssue)
        let siblings = try (1...4).map { index -> WorktreeRow in
            let path = sb.repo + "/.claude/worktrees/copy-\(index)"
            try sb.addWorktree(path, branch: "copy-\(index)")
            return WorktreeRow(repoRoot: sb.repo, mainBranch: "main", node: try WTCases.node(sb, path))
        }
        let model = CleanupModel()
        model.filter = .all
        model.worktrees = [blocked] + siblings
        model.toggleAllSelection()
        XCTAssertEqual(model.requestRemoval()?.count, 5)
        try fm.removeItem(atPath: wt + "/node_modules/package/.git")
        let finished = expectation(description: "batch aborted before any deletion")
        model.performRemoval(runWorktrees: { _ in XCTFail("Aborted batch reached deletion"); return .init() },
                             finished: { finished.fulfill() })
        wait(for: [finished], timeout: 5)
        let snapshot = try XCTUnwrap(model.deletionProgress.value)
        XCTAssertEqual(snapshot.kept, 1)
        XCTAssertEqual(snapshot.notExecuted, 4)
        XCTAssertEqual(snapshot.pending, 0)
        XCTAssertEqual(model.result?.skipped, 5)
        for sibling in siblings {
            guard case let .notExecuted(reason)? = snapshot.states[sibling.id] else {
                XCTFail("Expected a reason for the unexecuted selection")
                continue
            }
            XCTAssertTrue(reason.contains(blocked.displayName))
            XCTAssertTrue(wtExists(sibling.id))
        }
    }

    func testRecoveryIndexRejectsSymlinkAndFlatBranchFallback() throws {
        for redirect in [true, false] {
            let (sb, wt) = try fixture()
            try sb.write("draft", "saved", in: wt)
            let dir = sb.base + "/support"
            if redirect { try fm.createSymbolicLink(atPath: dir, withDestinationPath: sb.base) }
            else { try sb.git(["branch", "cala"]) }
            let log = URL(fileURLWithPath: dir + "/trash.json")
            let result = WorktreeRemoval.run(.init(deletions: [try row(sb)]), usage: { _ in [] }, finishedOnly: true, recoveryLog: log)
            if redirect {
                XCTAssertFalse(result.problems.isEmpty)
                XCTAssertTrue(wtExists(wt + "/draft"))
                XCTAssertFalse(wtExists(sb.base + "/saved-worktrees.json"))
            } else {
                XCTAssertEqual(result.removed, [wt], result.problems.joined())
                let backup = try XCTUnwrap(CleanupBackups.list(repos: [], trashLog: log).first)
                let branch = try CleanupBackups.restoreAsBranch(backup).get()
                XCTAssertEqual(try sb.git(["show", branch + ":draft"]), "saved")
            }
        }
    }

    func testLockIntentSurvivesOnlyUnchangedLock() throws {
        let (sb, wt) = try fixture()
        try sb.git(["worktree", "lock", wt])
        let model = CleanupModel()
        _ = model.beginWindowSession()
        model.filter = .all
        let pending = try row(sb, pending: true)
        model.worktrees = [pending]
        model.toggleAllSelection()
        XCTAssertFalse(model.hasSelectionIntent)
        model.toggleSelection(try XCTUnwrap(model.visibleSections.first?.children.first))
        XCTAssertTrue(model.hasSelectionIntent)
        var pinned = pending.pinInventory(isCancelled: { false })
        pinned.measuringSize = false
        pinned.checkingState = false
        model.worktrees = [pinned]
        model.restoreChoices()
        XCTAssertEqual(model.worktreePlan.deletions.count, 1)
        try sb.git(["worktree", "unlock", wt])
        try sb.git(["worktree", "lock", wt])
        model.worktrees = [try row(sb)]
        model.restoreChoices()
        XCTAssertTrue(model.worktreePlan.isEmpty)
        model.closeWindow()
    }

    func testParentIsOutsideSelectableWorktrees() throws {
        let (sb, wt) = try fixture()
        let inner = wt + "/.claude/worktrees/inner"
        try sb.addWorktree(inner, branch: "inner")
        let f = try CleanupShardFixture()
        defer { try? f.remove() }
        let ctx = f.context(projects: [.init(repoRoot: sb.repo, origins: [.userFolders])])
        var problems = [WorktreeRepoProblem]()
        let result = CleanupModel.scanRepos(ctx, engine: CleanupEngine(sources: [WorktreeMeasurementSource()]),
            logURL: URL(fileURLWithPath: sb.base + "/log"), readOnly: true, onClassified: { _, issues in problems = issues })
        let model = CleanupModel()
        model.filter = .all
        model.worktrees = result.rows
        model.applyWorktreeClassification(Set(result.rows.map(\.id)), problems)
        XCTAssertEqual(model.worktrees.map(\.id), [inner])
        XCTAssertTrue(problems.contains { $0.repoRoot == wt })
        XCTAssertTrue(model.visibleSections.contains { $0.id == "scan-issues" })
        let copies = try XCTUnwrap(model.visibleSections.first { $0.id == "worktrees" })
        XCTAssertEqual(copies.children.count, 1)
        XCTAssertTrue(model.canToggle(try XCTUnwrap(copies.children.first)))
    }

    func testGroupedHardLinkMetadataNeedsNoNewApproval() throws {
        let (sb, wt) = try fixture()
        let path = wt + "/node_modules/pkg/patch"
        try sb.write("node_modules/pkg/patch", "draft", in: wt)
        try fm.linkItem(atPath: path, toPath: path + "-alias")
        let preview = try row(sb)
        XCTAssertNotNil(preview.confirmedInventory(isCancelled: { false }))
        var st = stat()
        XCTAssertEqual(lstat(path, &st), 0)
        XCTAssertEqual(chmod(path, (st.st_mode & 0o777) ^ 0o100), 0)
        XCTAssertEqual(chmod(path, st.st_mode & 0o777), 0)
        XCTAssertNotNil(preview.confirmedInventory(isCancelled: { false }))
        XCTAssertEqual(WTCases.text(path), "draft")
    }

    func testOwnershipRequiredForSafe() throws {
        let (sb, _) = try fixture()
        var item = try row(sb)
        XCTAssertTrue(item.node.ownershipVerified)
        XCTAssertTrue(item.preselectedForCleanup(now: .distantFuture))
        item.node.ownershipVerified = false
        XCTAssertNotNil(item.verificationReason)
        XCTAssertFalse(item.preselectedForCleanup(now: .distantFuture))
        item.node.otherOwner = "another"
        XCTAssertNotNil(item.ownerWarning)
        XCTAssertFalse(item.preselectedForCleanup(now: .distantFuture))
    }

    func testUnreadableFetchHeadExplainsWhy() throws {
        let (sb, wt) = try fixture()
        let admin = try sb.git(["rev-parse", "--absolute-git-dir"], in: wt)
        try sb.write("FETCH_HEAD", String(repeating: "f", count: 40) + "\t\tbranch\n", in: admin)
        let result = WorktreeRemoval.run(.init(deletions: [try row(sb)]), busy: { [] }, finishedOnly: true)
        XCTAssertTrue(result.problems.joined().contains("FETCH_HEAD"), result.problems.joined())
        XCTAssertTrue(wtExists(wt + "/.git"))
    }

    func testVerboseCommitAndUnsavedDraft() throws {
        for draft in [false, true] {
            let (sb, wt) = try fixture()
            try sb.write("note.txt", "x\n", in: wt)
            try sb.git(["add", "-A"], in: wt)
            let editor = sb.base + "/editor.sh"
            try Data("#!/bin/sh\nprintf 'verbose msg\\n' > \"$1.new\"; cat \"$1\" >> \"$1.new\"; mv \"$1.new\" \"$1\"\n".utf8).write(to: URL(fileURLWithPath: editor))
            XCTAssertEqual(chmod(editor, 0o755), 0)
            let run = wtRun("/bin/sh", ["-c", "GIT_EDITOR='\(editor)' git -c commit.verbose=true commit -q"], cwd: wt)
            XCTAssertEqual(run.status, 0, run.out)
            let admin = try sb.git(["rev-parse", "--absolute-git-dir"], in: wt)
            XCTAssertTrue(WTCases.text(admin + "/COMMIT_EDITMSG")?.contains(">8") == true)
            if draft { try sb.write("COMMIT_EDITMSG", "unfinished\n", in: admin) }
            let result = WorktreeRemoval.run(.init(deletions: [try row(sb)]), busy: { [] }, finishedOnly: true)
            XCTAssertEqual(result.removed, [wt], result.problems.joined())
            if draft {
                let oid = try sb.git(["for-each-ref", "--format=%(objectname)", "refs/cala-backups/admin/COMMIT_EDITMSG"])
                XCTAssertEqual(try sb.git(["cat-file", "blob", oid]), "unfinished")
            }
        }
    }
}
