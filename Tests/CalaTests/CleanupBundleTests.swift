import Darwin
import XCTest
@testable import Cala

final class CleanupBundleTests: XCTestCase {
    private typealias Core = WorktreeCleanupCore
    private let fm = FileManager.default

    override func tearDown() {
        WTSandbox.cleanupAll()
        super.tearDown()
    }

    private func fixture() throws -> (WTSandbox, String) {
        let sb = try WTSandbox(), wt = sb.base + "/topic"
        try sb.addWorktree(wt, branch: "topic")
        return (sb, wt)
    }

    private func drop(_ oid: String, _ sb: WTSandbox) throws {
        guard [40, 64].contains(oid.count), oid.allSatisfy(\.isHexDigit) else { throw WTSetupError(description: "Invalid object") }
        try fm.removeItem(atPath: sb.repo + "/.git/objects/" + String(oid.prefix(2)) + "/" + oid.dropFirst(2))
    }

    private func list(_ sb: WTSandbox) -> [CalaBackup] {
        CleanupBackups.list(repos: [], trashLog: URL(fileURLWithPath: sb.base + "/log"))
    }

    func testLossAtLastAvailabilityKeepsOnlyDraft() throws {
        let (sb, wt) = try fixture()
        for file in try fm.contentsOfDirectory(atPath: wt) where file != ".git" {
            try fm.removeItem(atPath: wt + "/" + file)
        }
        try sb.write("only-draft", "unique", in: wt)
        var oid = "", triggered = false, count = 0
        let issue = Core.remove(try WTCases.node(sb, wt), repoRoot: sb.repo, confirmed: true, busyDirs: [],
            checkAvailability: {
                if !oid.isEmpty && !triggered {
                    try self.drop(oid, sb)
                    triggered = true
                }
            }, afterPublish: { oid = try sb.git(["rev-parse", $0 + ":only-draft"]) }, afterUnlink: { _ in count += 1 })
        XCTAssertTrue(triggered)
        XCTAssertNotNil(issue)
        XCTAssertEqual(count, 0)
        XCTAssertEqual(WTCases.text(wt + "/only-draft"), "unique")
    }

    func testIndependentBundleAfterSecondSibling() throws {
        let (sb, wt) = try fixture()
        let files = (1...12).map { "inbox/draft-\($0)" }
        for name in files { try sb.write(name, "new " + name, in: wt) }
        try sb.write("staged", "index only", in: wt)
        try sb.git(["add", "staged"], in: wt)
        try sb.write("staged", "working only", in: wt)
        let staged = try sb.git(["rev-parse", ":staged"], in: wt)
        var ref = "", nested = 0, triggered = false
        let issue = Core.remove(try WTCases.node(sb, wt), repoRoot: sb.repo, confirmed: true, busyDirs: [],
            afterPublish: { ref = $0 }, afterUnlink: { path in
                guard path.hasPrefix(wt + "/inbox/") else { return }
                nested += 1
                guard nested == 2 else { return }
                do {
                    let victim = try XCTUnwrap(files.first { wtExists(wt + "/" + $0) })
                    try self.drop(sb.git(["rev-parse", ref + ":" + victim]), sb)
                    try self.drop(staged, sb)
                    triggered = true
                } catch { XCTFail("\(error)") }
            })
        XCTAssertTrue(triggered, issue ?? "")
        XCTAssertNil(issue)
        XCTAssertFalse(wtExists(wt))
        let backup = try XCTUnwrap(list(sb).first { $0.ref == ref })
        let branch = try CleanupBackups.restoreAsBranch(backup).get()
        for file in files { XCTAssertEqual(try sb.git(["show", branch + ":" + file]), "new " + file) }
        XCTAssertEqual(try sb.git(["show", branch + ":staged"]), "working only")
        XCTAssertEqual(try sb.git(["cat-file", "blob", staged]), "index only")
    }

    func testLostCommitMessageAndBrokenRefListing() throws {
        let (sb, wt) = try fixture()
        let admin = try sb.git(["rev-parse", "--absolute-git-dir"], in: wt)
        try sb.write("COMMIT_EDITMSG", "not yet committed\n", in: admin)
        try sb.write("config.worktree", "[custom]\n value = private\n", in: admin)
        try sb.write("draft", "content", in: wt)
        var message = "", config = "", lost = false
        let issue = Core.remove(try WTCases.node(sb, wt), repoRoot: sb.repo, confirmed: true, busyDirs: [],
            afterPublish: { _ in
                message = try sb.git(["for-each-ref", "--format=%(objectname)", "refs/cala-backups/admin/COMMIT_EDITMSG"])
                config = try sb.git(["for-each-ref", "--format=%(objectname)", "refs/cala-backups/config"])
            }, afterUnlink: { _ in
                guard !lost else { return }
                do {
                    try self.drop(message, sb)
                    try self.drop(config, sb)
                    lost = true
                } catch { XCTFail("\(error)") }
            })
        XCTAssertNil(issue)
        XCTAssertTrue(lost)
        XCTAssertNotEqual(wtRun("/usr/bin/git", ["for-each-ref", "--format=%(objecttype)", "refs/cala-backups"], cwd: sb.repo).status, 0)
        let entries = CleanupBackups.list(repos: [sb.repo], trashLog: URL(fileURLWithPath: sb.base + "/log"))
        let work = try XCTUnwrap(entries.first { $0.kind == .work })
        let draft = try XCTUnwrap(entries.first { $0.kind == .message && $0.sha == message })
        XCTAssertNotNil(work.worktreeConfigRef)
        let branch = try CleanupBackups.restoreAsBranch(work).get()
        XCTAssertEqual(try sb.git(["show", branch + ":draft"]), "content")
        XCTAssertEqual(try sb.git(["cat-file", "blob", message]), "not yet committed")
        XCTAssertTrue(try sb.git(["cat-file", "blob", config]).contains("private"))
        XCTAssertTrue(CleanupBundle.list(support: URL(fileURLWithPath: sb.base)).isEmpty)
        let afterRestore = CleanupBackups.list(repos: [sb.repo], trashLog: URL(fileURLWithPath: sb.base + "/log"))
        let messageOnly = try XCTUnwrap(afterRestore.first { $0.ref == draft.ref })
        XCTAssertNil(messageOnly.bundle)
        let file = try CleanupBackups.restoreAsBranch(messageOnly).get()
        XCTAssertEqual(WTCases.text(file), "not yet committed\n")
    }

    func testRefAndReflogSymlinksRefusedBeforePublication() throws {
        for leaf in ["refs/cala-backups", "logs/refs/cala-backups", "refs/cala-backups/work"] {
            let (sb, wt) = try fixture()
            let outside = sb.base + "/outside", link = sb.repo + "/.git/" + leaf
            try fm.createDirectory(atPath: outside, withIntermediateDirectories: false)
            try fm.createDirectory(atPath: (link as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: link, withDestinationPath: outside)
            let issue = Core.remove(try WTCases.node(sb, wt), repoRoot: sb.repo, confirmed: true, busyDirs: [])
            XCTAssertNotNil(issue)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: outside), [])
            XCTAssertTrue(wtExists(wt + "/.git"))
        }
    }

    func testRefusesRedirectedOrDoomedBundleLocation() throws {
        for link in [true, false] {
            let (sb, wt) = try fixture()
            let support = URL(fileURLWithPath: sb.base)
            if link { try fm.createSymbolicLink(atPath: sb.base + "/" + CleanupBundle.folder, withDestinationPath: wt) }
            var count = 0
            let issue = Core.remove(try WTCases.node(sb, wt), repoRoot: sb.repo, confirmed: true, busyDirs: [],
                afterUnlink: { _ in count += 1 }, deletionRoots: link ? [] : [sb.base + "/" + CleanupBundle.folder],
                bundleSupport: support)
            XCTAssertNotNil(issue)
            XCTAssertEqual(count, 0)
            XCTAssertTrue(wtExists(wt + "/.git"))
        }
    }

    func testNewUserAfterSecondDirectoryChild() throws {
        let (sb, wt) = try fixture()
        for i in 1...14 { try sb.write("drafts/item-\(i)", "notes \(i)", in: wt) }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        child.currentDirectoryURL = URL(fileURLWithPath: wt)
        defer { if child.isRunning { child.terminate(); child.waitUntilExit() } }
        var started = false, seen = false, count = 0, later = 0
        let result = Core.remove(try WTCases.node(sb, wt), repoRoot: sb.repo, confirmed: true, busyDirs: [],
            checkAvailability: {
                if started {
                    seen = WorktreeProcessUsage.capture()?.users(in: wt).contains { $0.pid == child.processIdentifier } == true
                    if seen { throw WorktreeCleanupError(message: "busy") }
                }
            }, afterUnlink: { path in
                if started { later += 1; return }
                if path.hasPrefix(wt + "/drafts/") {
                    count += 1
                    if count == 2 { do { try child.run(); started = true } catch { XCTFail("\(error)") } }
                }
            })
        XCTAssertNotNil(result)
        XCTAssertTrue(seen)
        XCTAssertEqual(later, 0)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: wt + "/drafts").count, 12)
    }

    func testLateCacheUserAndProjectIndexStopRemainingEntries() throws {
        for project in [true, false] {
            let (sb, _) = try fixture()
            let f = try CleanupShardFixture()
            defer { try? f.remove() }
            let root = project ? sb.repo + "/node_modules" : f.home + "/cache/test"
            try sb.write("package.json", "{}")
            try sb.commit("layout")
            for name in ["a","b","c","d"] { try sb.write(name, "draft " + name, in: root) }
            var ctx = f.context(projects: [.init(repoRoot: sb.repo, origins: [.userFolders])])
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/bin/sleep")
            child.arguments = ["30"]
            child.currentDirectoryURL = URL(fileURLWithPath: root)
            defer { if child.isRunning { child.terminate(); child.waitUntilExit() } }
            var started = false
            ctx.isCancelled = {
                if !started, let entries = try? self.fm.contentsOfDirectory(atPath: root),
                   let box = entries.first(where: { $0.hasPrefix(".cala-recovery-") }),
                   entries.filter({ $0.count == 1 }).count == 3,
                   (try? self.fm.contentsOfDirectory(atPath: root + "/" + box).isEmpty) == true {
                    started = true
                    do {
                        if project { try sb.git(["add", "-f"] + entries.filter { $0.count == 1 }.map { "node_modules/" + $0 }) }
                        else { try child.run() }
                    } catch { XCTFail("\(error)") }
                }
                return false
            }
            if project {
                let source = ProjectSpaceSource()
                let row = try XCTUnwrap(source.discover(ctx).first)
                XCTAssertFalse(source.perform(row, ctx).done)
                XCTAssertEqual(try sb.git(["ls-files", "node_modules"]).split(separator: "\n").count, 3)
            } else {
                ctx.liveUsage = { WorktreeProcessUsage.capture() }
                ctx.approvedEntries = try XCTUnwrap(CleanupFS.cacheInventory(root, ctx) { _, _ in true })
                XCTAssertFalse(CleanupFS.emptyContents(roots: [root], keep: [], context: ctx).isEmpty)
            }
            XCTAssertTrue(started)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: root).count, 3)
        }
    }

    func testNestedDependencyLayoutRechecksManifestAndLock() throws {
        let sb = try WTSandbox()
        try sb.write(".gitignore", "/app/vendor/bundle/\n")
        try sb.write("app/Gemfile", "# packages\n")
        try sb.write("app/Gemfile.lock", "# pinned\n")
        try sb.commit("Ruby project")
        try sb.write("app/vendor/bundle/pkg", "generated")
        let path = sb.repo + "/app/vendor/bundle"
        let offered = try XCTUnwrap(Core.regenerableDirs(wt: sb.repo, only: path, isCancelled: { false }).first)
        let permission = try XCTUnwrap(offered.projectPermission)
        XCTAssertNotNil(permission[sb.repo + "/app/Gemfile"])
        XCTAssertNotNil(permission[sb.repo + "/app/Gemfile.lock"])
        try sb.write("app/Gemfile.lock", "# changed\n")
        XCTAssertNotEqual(Core.projectPermission(wt: sb.repo, path: path), permission)
    }

    func testBulkSelectionNeedsSeparateNamedApproval() throws {
        let (sb, wt) = try fixture()
        let model = CleanupModel()
        var row = WorktreeRow(repoRoot: sb.repo, mainBranch: "main", node: try WTCases.node(sb, wt))
        row.otherLoginUsers = [geteuid()]
        row.otherLoginUnknown = true
        model.filter = .all
        model.worktrees = [row]
        model.toggleAllSelection()
        let confirmation = try XCTUnwrap(model.requestRemoval())
        XCTAssertEqual(confirmation.requiredApprovals, [wt])
        XCTAssertTrue(try XCTUnwrap(confirmation.items.first).approvalLabel.contains("UID \(geteuid())"))
        model.performRemoval(runWorktrees: { _ in XCTFail("automatic approval"); return .init() })
        XCTAssertNotNil(model.confirmation)
        let done = expectation(description: "approved")
        model.performRemoval(approvedSharedRows: [wt], runWorktrees: { plan in
            XCTAssertTrue(plan.deletions.first?.sharedUseApproved == true)
            return .init()
        }, finished: { done.fulfill() })
        wait(for: [done], timeout: 5)
    }

    func testKnownCacheUserIsNeverRecommended() throws {
        let f = try CleanupShardFixture()
        defer { try? f.remove() }
        let rel = "Library/Caches/Google/Chrome/Default/Cache/Cache_Data/0123456789abcdef_0"
        try f.write(Data("{}".utf8), at: "Library/Application Support/Google/Chrome/Default/Preferences")
        let key = Data("https://example.test/".utf8)
        var data = Data([0x30,0x5c,0x72,0xa7,0x1b,0x6d,0xfb,0xfc,5,0,0,0,UInt8(key.count)])
        data.append(Data(count: 11))
        data.append(key)
        data.append(Data(repeating: 1, count: 8192))
        data.append(contentsOf: [0xd8,0x41,0x0d,0x97,0x45,0x6f,0xfa,0xf4])
        data.append(Data(count: 16))
        try f.write(data, at: rel)
        var ctx = f.context()
        ctx.deferChecks = true
        let usage = WorktreeProcessUsage(owners: [f.home + "/" + rel: [.init(pid: 789, name: "editor")]],
            watchers: [], inaccessible: 0, otherLogins: [], ownInspectionFailed: false)
        ctx.scanUsage = CleanupLookup { usage }
        let engine = CleanupEngine(sources: [AppCacheSource()])
        var rows = [CleanupRow]()
        engine.scanProgressively(ctx, include: { _ in true }, onBatch: { _, batch in rows += batch },
            onRow: { item in rows.removeAll { $0.id == item.id }; rows.append(item) })
        let row = try XCTUnwrap(rows.first)
        XCTAssertFalse(CleanupItem.offer(row).visible(in: .safe))
        XCTAssertFalse(row.isRecommended)
        XCTAssertTrue(row.warning?.contains("editor") == true)
    }

    private func save(_ sb: WTSandbox, refs: [String: String]) throws -> CleanupBundle {
        let store = sb.base + "/verification-" + UUID().uuidString
        try fm.createDirectory(atPath: store, withIntermediateDirectories: false)
        return try CleanupBundle.save(repo: sb.repo, refs: refs, support: URL(fileURLWithPath: sb.base),
            excluding: [sb.repo], verificationEnvironment: ["GIT_OBJECT_DIRECTORY": store,
                                                             "GIT_ALTERNATE_OBJECT_DIRECTORIES": sb.repo + "/.git/objects"])
    }

    private func snapshot(_ sb: WTSandbox, at path: String) throws -> [String: String] {
        let tree = try sb.git(["write-tree"], in: path)
        let oid = try sb.git(["commit-tree", tree, "-p", "HEAD", "-m", "snapshot"], in: path)
        let ref = "refs/cala-backups/work/fixture-" + String(oid.prefix(8))
        try sb.git(["update-ref", ref, oid])
        return [ref: oid]
    }

    func testExpiryAndExplicitDiscardLeaveGitAndUnrelatedFilesIntact() throws {
        let sb = try WTSandbox(), support = URL(fileURLWithPath: sb.base)
        let refs = try snapshot(sb, at: sb.repo)
        let saved = try save(sb, refs: refs)
        let file = saved.directory.path + "/" + saved.key
        try sb.write("unrelated", "mine", in: saved.directory.path)
        let expiry = saved.record.date.addingTimeInterval(30 * 86400)
        XCTAssertTrue(CleanupBundle.prune(support: support, now: expiry.addingTimeInterval(-1)).isEmpty)
        XCTAssertTrue(wtExists(file + ".bundle"))
        XCTAssertEqual(CleanupBundle.prune(support: support, now: expiry), [saved.key])
        XCTAssertFalse(wtExists(file + ".bundle"))
        XCTAssertFalse(wtExists(file + ".json"))
        XCTAssertEqual(WTCases.text(saved.directory.path + "/unrelated"), "mine")
        let second = try save(sb, refs: refs)
        XCTAssertTrue(second.discard())
        XCTAssertTrue(CleanupBundle.list(support: support).isEmpty)
        for (ref, oid) in refs { XCTAssertEqual(try sb.git(["rev-parse", ref]), oid) }
    }

    func testPruningRefusesSubstitutionsAndSymlinks() throws {
        let sb = try WTSandbox(), support = URL(fileURLWithPath: sb.base)
        let saved = try save(sb, refs: snapshot(sb, at: sb.repo))
        let file = saved.directory.path + "/" + saved.key + ".bundle"
        try fm.moveItem(atPath: file, toPath: file + ".original")
        try fm.copyItem(atPath: file + ".original", toPath: file)
        XCTAssertFalse(saved.discard(), "Even equal bytes must not authorize a different inode")
        try Data("mine".utf8).write(to: URL(fileURLWithPath: file))
        let now = saved.record.date.addingTimeInterval(31 * 86400)
        XCTAssertTrue(CleanupBundle.prune(support: support, now: now).isEmpty)
        XCTAssertEqual(WTCases.text(file), "mine")
        try fm.moveItem(atPath: file, toPath: file + ".other")
        try fm.createSymbolicLink(atPath: file, withDestinationPath: file + ".other")
        XCTAssertTrue(CleanupBundle.prune(support: support, now: now).isEmpty)
        XCTAssertEqual(WTCases.text(file), "mine")
        XCTAssertTrue(wtExists(saved.directory.path + "/" + saved.key + ".json"))
    }

    func testMissingPrerequisitePreventsRestoreAndKeepsBundle() throws {
        let sb = try WTSandbox()
        let base = try sb.git(["rev-parse", "HEAD"])
        let refs = try snapshot(sb, at: sb.repo)
        let saved = try save(sb, refs: refs)
        let path = saved.directory.path + "/" + saved.key + ".bundle"
        XCTAssertTrue(try sb.git(["bundle", "verify", path]).contains(base))
        let row = try XCTUnwrap(list(sb).first)
        try sb.git(["update-ref", "-d", row.ref])
        try drop(base, sb)
        XCTAssertNotEqual(wtRun("/usr/bin/git", ["bundle", "verify", path], cwd: sb.repo).status, 0)
        XCTAssertThrowsError(try CleanupBackups.restoreAsBranch(row).get())
        XCTAssertTrue(wtExists(path))
        XCTAssertEqual(CleanupBundle.list(support: URL(fileURLWithPath: sb.base)), [saved])
    }

    func testMismatchedPublishedTipLeavesNoPrivateFiles() throws {
        let sb = try WTSandbox()
        let refs = try snapshot(sb, at: sb.repo)
        let wrong = try sb.git(["rev-parse", "HEAD"])
        XCTAssertThrowsError(try save(sb, refs: refs.mapValues { _ in wrong }))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: sb.base + "/" + CleanupBundle.folder), [])
        for (ref, oid) in refs { XCTAssertEqual(try sb.git(["rev-parse", ref]), oid) }
    }

    func testOnlyBranchesRemotesAndTagsSupplyPrerequisites() throws {
        let sb = try WTSandbox()
        for prefix in ["refs/heads/", "refs/remotes/origin/", "refs/tags/"] {
            let protected = try sb.git(["commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", prefix])
            try sb.git(["update-ref", prefix + "protected", protected])
            let local = try sb.git(["commit-tree", "HEAD^{tree}", "-p", protected, "-m", "local"])
            try sb.git(["update-ref", "refs/cala-backups/orphan/earlier", local])
            let tip = try sb.git(["commit-tree", "HEAD^{tree}", "-p", local, "-m", "snapshot"])
            let ref = "refs/cala-backups/work/fixture-" + String(tip.prefix(8))
            try sb.git(["update-ref", ref, tip])
            let saved = try save(sb, refs: [ref: tip])
            let path = saved.directory.path + "/" + saved.key + ".bundle"
            let verification = try sb.git(["bundle", "verify", path])
            XCTAssertTrue(verification.contains(protected), verification)
            XCTAssertFalse(verification.contains(local), verification)
        }
    }

    func testThinBundleWithFiftyThousandHistoricalObjects() throws {
        let sb = try WTSandbox()
        // A distinct root forces an exact count. 500 commits, 500 trees and
        // 49,000 unique blobs, cycling through 5,000 tracked paths.
        var stream = Data()
        for revision in 0..<500 {
            stream.append(contentsOf: "commit refs/heads/history\ncommitter Test <test@example.org> \(1700000000 + revision) +0000\ndata 1\nx\n".utf8)
            for i in 0..<98 {
                let n = revision * 98 + i
                let text = "let historicalValue = \(n)\n"
                stream.append(contentsOf: "M 100644 inline file-\(n % 5000).swift\ndata \(text.utf8.count)\n\(text)\n".utf8)
            }
            stream.append(10)
        }
        let imported = WorktreeGit.runData(["fast-import", "--quiet"], cwd: sb.repo, input: stream)
        XCTAssertEqual(imported.status, 0, imported.err)
        let objects = try sb.git(["rev-list", "--objects", "--no-object-names", "history"])
        XCTAssertEqual(objects.split(separator: "\n").count, 50_000)
        let wt = sb.base + "/topic"
        try sb.addWorktree(wt, from: "history", detach: true)
        let parent = try sb.head(in: wt)
        try sb.write("file-0.swift", "let local = true\n", in: wt)
        try sb.commit("only local commit", in: wt)
        let local = try sb.head(in: wt)
        var refs = try snapshot(sb, at: wt)
        let orphan = "refs/cala-backups/orphan/topic-" + String(local.prefix(8))
        try sb.git(["update-ref", orphan, local])
        refs[orphan] = local
        let small = try save(sb, refs: refs)
        let path = small.directory.path + "/" + small.key + ".bundle"
        let verification = try sb.git(["bundle", "verify", path])
        XCTAssertTrue(verification.contains(parent))
        var st = stat(), fullBytes = 0
        let pack = WorktreeGit.readData(["pack-objects", "--stdout", "--revs"], cwd: sb.repo,
            timeout: 120, input: Data((refs.keys.joined(separator: "\n") + "\n").utf8), consume: { fullBytes += $0.count; return true })
        XCTAssertEqual(pack.status, 0, pack.err)
        XCTAssertEqual(lstat(path, &st), 0)
        XCTAssertLessThan(st.st_size * 10, Int64(fullBytes))
        print("One local commit: \(st.st_size) bytes vs full pack \(fullBytes) bytes")
        for i in 0..<5000 {
            try Data("let editedValue = \(i)\n".utf8).write(to: URL(fileURLWithPath: wt + "/file-\(i).swift"))
        }
        try sb.git(["add", "-A"], in: wt)
        XCTAssertEqual(try sb.git(["diff", "--cached", "--name-only"], in: wt).split(separator: "\n").count, 5000)
        var changed = try snapshot(sb, at: wt)
        changed[orphan] = local
        let start = ProcessInfo.processInfo.systemUptime
        let saved = try save(sb, refs: changed)
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        XCTAssertEqual(lstat(saved.directory.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o700)
        XCTAssertEqual(lstat(saved.directory.path + "/" + saved.key + ".bundle", &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)
        print("Thin bundle 50000 historical objects / 5000 edits: \(st.st_size) bytes, \(elapsed) s including verification")
        try drop(local, sb)
        try saved.restore()
        XCTAssertEqual(try sb.git(["show", orphan + ":file-0.swift"]), "let local = true")
    }
}
