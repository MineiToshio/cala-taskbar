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

    func testStagedBytesMayReduceButNeverAddPreviewOmissions() throws {
        let (sb, wt) = try fixture()
        func resize(_ name: String, to megabytes: UInt64) throws {
            let file = try FileHandle(forWritingTo: URL(fileURLWithPath: wt + "/" + name))
            defer { try? file.close() }
            try file.truncate(atOffset: megabytes * 1024 * 1024)
        }
        for name in ["a", "b", "c"] {
            try sb.write(name, "", in: wt)
            try resize(name, to: 72)
        }
        try sb.git(["add", "a"], in: wt)
        var preview = try row(sb, pending: true)
        XCTAssertNotNil(Core.previewWorktree(&preview.node, isCancelled: { false }))
        XCTAssertEqual(preview.node.omittedFiles, ["c"])
        let checked = try XCTUnwrap(preview.prepareInventory(isCancelled: { false }))
        XCTAssertTrue(checked.node.omittedFiles.isEmpty)
        XCTAssertTrue(preview.matchesPreviewLosses(checked))
        try resize("b", to: 101)
        let grown = try XCTUnwrap(preview.prepareInventory(isCancelled: { false }))
        XCTAssertTrue(grown.node.omittedFiles.contains("b"))
        XCTAssertFalse(preview.matchesPreviewLosses(grown))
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

    private func loginUsage(_ uid: uid_t, failed: Bool = false) -> WorktreeProcessUsage {
        .init(owners: [:], watchers: [], inaccessible: 1, loginAccounts: [.init(uid: uid, groups: [getegid()])],
              ownInspectionFailed: failed)
    }

    func testHomeItemNeedsNoSharedLabelOrApproval() throws {
        let f = try CleanupShardFixture()
        defer { try? f.remove() }
        let rel = "Library/Developer/Xcode/DerivedData/App/Build/local"
        try f.write(Data("draft".utf8), at: rel)
        var ctx = f.context()
        ctx.deferChecks = true
        let usage = loginUsage(geteuid() + 100)
        ctx.scanUsage = CleanupLookup { usage }
        ctx.liveUsage = { usage }
        let engine = CleanupEngine(sources: [XcodeSource()])
        var rows = [CleanupRow]()
        engine.discoverAll(ctx) { rows = $0 }
        let item = try XCTUnwrap(rows.first)
        XCTAssertNil(item.sharedAccess.label(accountName: { _ in "Account" }))
        XCTAssertTrue(try XCTUnwrap(engine.perform([item], ctx).first).done)
        XCTAssertFalse(wtExists(f.home + "/" + rel))
    }

    func testReachableOutsideHomeRequiresManualSelectionAndShowsRecentActivity() throws {
        let scratch = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString).path
        let home = scratch + "/home", shared = scratch + "/shared"
        defer { try? fm.removeItem(atPath: scratch) }
        for path in [home, shared] {
            try fm.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        }
        XCTAssertEqual(chmod(scratch, 0o755), 0)
        let owner = geteuid() + 100
        let usage = loginUsage(owner)
        let env = LoginEnvironment(path: [], variables: [:])
        var ctx = CleanupContext(home: home, environment: env, tools: ToolLocator(environment: env, home: home, developerToolsInstalled: false),
                                 runner: ToolProcess.live, runningApps: [], ownBundleID: nil,
                                 projects: [], now: Date(), isCancelled: { false }, sameVolumeAsHome: { _ in true })
        XCTAssertTrue(WorktreeProcessUsage.sharedLocation(shared, login: .init(uid: owner, groups: [getegid()]),
                                                         assumeAccessOnError: false))
        XCTAssertEqual(usage.sharedUsers(in: home, home: home), [])
        let row = CleanupRow(id: "toolCaches:sample", source: .toolCaches, title: "Cache", detail: "",
                             paths: [shared], measureRoots: [shared], safety: .safe, recognized: true, autoMarkable: true,
                             estimate: .init(bytes: 2_000_000, kind: .exact), operation: .emptyContents(roots: [shared], keep: []),
                             identities: [shared: try XCTUnwrap(CleanupFS.Identity.read(shared))])
        let previous = appLanguageOverride
        appLanguageOverride = "es"
        defer { appLanguageOverride = previous }
        let name: (uid_t) -> String? = { "Cuenta \($0)" }
        let engine = CleanupEngine(sources: [SharedTestSource(row: row)])
        ctx.scanUsage = CleanupLookup { usage }
        var rows: [CleanupRow] = []
        engine.discoverAll(ctx) { rows = $0 }
        let item = try XCTUnwrap(rows.first)
        XCTAssertEqual(item.sharedAccess.label(accountName: name), "Compartido")
        XCTAssertTrue(item.sharedAccess.help(accountName: name)?.contains("fuera de tu carpeta personal") == true)
        XCTAssertFalse(item.isRecommended)
        let model = CleanupModel(scanContext: ctx, accountName: name)
        model.rows = rows
        model.restoreChoices()
        model.toggleAllSelection()
        XCTAssertTrue(model.selected.isEmpty)
        XCTAssertTrue(model.visibleSections.isEmpty)
        model.filter = .all
        model.toggleAllSelection()
        XCTAssertTrue(model.selected.isEmpty)
        model.setSelected(item.id, true)
        XCTAssertNotNil(model.requestRemoval()?.sharedNotice)
        ctx.liveUsage = { usage }
        XCTAssertFalse(try XCTUnwrap(engine.perform([item], ctx).first).done)
        var approved = item
        approved.discovery = nil
        approved.sharedUseApproved = true
        ctx.liveUsage = { self.loginUsage(owner + 1) }
        XCTAssertFalse(try XCTUnwrap(engine.perform([approved], ctx).first).done)
        ctx.liveUsage = { usage }
        XCTAssertTrue(try XCTUnwrap(engine.perform([approved], ctx).first).done)

        let repo = scratch + "/repo", index = repo + "/.git/index"
        try fm.createDirectory(atPath: repo + "/.git", withIntermediateDirectories: true)
        try Data([1]).write(to: URL(fileURLWithPath: index))
        ctx.entryOwner = { path, uid in path == index ? owner : uid }
        let access = CleanupSharedAccess(roots: [shared], activityRoots: [repo], usage: usage, context: ctx)
        XCTAssertEqual(access.label(accountName: name), "Compartido · Cuenta \(owner) lo usó hace poco")
        ctx.now.addTimeInterval(2 * 86_400)
        XCTAssertTrue(CleanupSharedAccess(roots: [shared], activityRoots: [repo], usage: usage, context: ctx).recentUsers.isEmpty)
    }

    private struct SharedTestSource: CleanupSource {
        let row: CleanupRow
        let id = CleanupSourceID.toolCaches
        func discover(_ ctx: CleanupContext) -> [CleanupRow] { [row] }
        func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? { row.estimate }
        func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult { .init(rowID: row.id, done: true) }
    }

    func testIncompleteInspectionCannotApproveWorktreeOrListener() throws {
        let (sb, wt) = try fixture()
        let candidate = try row(sb)
        XCTAssertEqual(WorktreeRemoval.approvedUsage(candidate, snapshot: loginUsage(geteuid() + 100)), [])
        XCTAssertNil(WorktreeRemoval.approvedUsage(candidate, snapshot: loginUsage(geteuid() + 100, failed: true)))
        XCTAssertNil(WorktreeRemoval.approvedUsage(candidate, snapshot: nil))
        XCTAssertFalse(WorktreeProcessUsage.uninspectableSystemUID(nil))
        XCTAssertFalse(WorktreeProcessUsage.uninspectableSystemUID(geteuid()))
        XCTAssertFalse(WorktreeProcessUsage.uninspectableSystemUID(501))
        XCTAssertTrue(WorktreeProcessUsage.uninspectableSystemUID(1))
        XCTAssertTrue(wtExists(wt))
    }

    /// A socket this process listens on. `serve` answers one request on it.
    private func dockerSocket() throws -> (path: String, fd: Int32, serve: () -> Void) {
        let path = NSTemporaryDirectory() + "cala-\(UUID().uuidString.prefix(8)).sock"
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(fd, 5), 0)
        addTeardownBlock { close(fd); unlink(path) }
        return (path, fd, {
            Thread.detachNewThread {
                let client = accept(fd, nil, nil)
                var request = [UInt8](repeating: 0, count: 256)
                guard client >= 0, recv(client, &request, request.count, 0) > 0 else { return }
                send(client, "HTTP/1.1 200 OK\r\n\r\n", 19, 0)
                Thread.sleep(forTimeInterval: 1)
                close(client)
            }
        })
    }

    private func child(_ executable: String, _ arguments: [String], input: Int32? = nil) throws -> pid_t {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let input { process.standardInput = FileHandle(fileDescriptor: input, closeOnDealloc: false) }
        try process.run()
        addTeardownBlock { process.terminate(); process.waitUntilExit() }
        return process.processIdentifier
    }

    /// Looks for the listener as if `other` were a process of `user` that Cala cannot read.
    private func listener(_ socket: String, other: pid_t, user: uid_t?, matches: (String) -> Bool = { _ in true }) -> String? {
        WorktreeProcessUsage.listenerExecutable(socket, matches: matches, pids: [other, getpid()], listDescriptors: { pid, fds in
            guard pid == other else { return WorktreeProcessUsage.descriptors(pid, &fds) }
            errno = EPERM
            return nil
        }, user: { $0 == other ? user : getuid() })
    }

    func testDockerListenerWithAnotherAccountLoggedIn() throws {
        let docker = try dockerSocket(), other = try child("/bin/sleep", ["60"])
        docker.serve()
        XCTAssertEqual(listener(docker.path, other: other, user: geteuid() + 100), WorktreeProcessUsage.executablePath(getpid()))
        // Without another account there is nothing else to prove, so the socket is left alone.
        XCTAssertEqual(listener(docker.path, other: other, user: 1), WorktreeProcessUsage.executablePath(getpid()))
        XCTAssertNil(listener(docker.path, other: other, user: geteuid()))
        XCTAssertNil(listener(docker.path, other: other, user: nil))
    }

    func testUnrecognizedDockerListenerIsNotContacted() throws {
        let docker = try dockerSocket(), other = try child("/bin/sleep", ["60"])
        XCTAssertEqual(fcntl(docker.fd, F_SETFL, O_NONBLOCK), 0)
        XCTAssertNil(listener(docker.path, other: other, user: geteuid() + 100, matches: { _ in false }))
        XCTAssertEqual(accept(docker.fd, nil, nil), -1)
        // A recognized one is.
        XCTAssertNil(listener(docker.path, other: other, user: geteuid() + 100))
        let client = accept(docker.fd, nil, nil)
        XCTAssertGreaterThanOrEqual(client, 0)
        close(client)
    }

    func testDockerListenerAnsweredByAnotherAccountIsRefused() throws {
        let answer = #"accept(C, STDIN); sysread(C, $r, 256); syswrite(C, "HTTP/1.1 200 OK\r\n\r\n"); sleep 60"#
        // The other account serves the socket this process also holds.
        let shared = try dockerSocket()
        XCTAssertNil(listener(shared.path, other: try child("/usr/bin/perl", ["-e", answer], input: shared.fd), user: geteuid() + 100))
        // The path now leads to a different socket. This process still listens on the old one.
        let replaced = try dockerSocket()
        unlink(replaced.path)
        let script = "use Socket; socket(STDIN, PF_UNIX, SOCK_STREAM, 0); bind(STDIN, sockaddr_un($ARGV[0])); listen(STDIN, 5); " + answer
        let other = try child("/usr/bin/perl", ["-e", script, replaced.path])
        for _ in 0..<100 where !fm.fileExists(atPath: replaced.path) { usleep(20_000) }
        usleep(100_000)
        XCTAssertNil(listener(replaced.path, other: other, user: geteuid() + 100))
        // Nobody answers.
        let silent = try dockerSocket()
        XCTAssertNil(listener(silent.path, other: try child("/bin/sleep", ["60"]), user: geteuid() + 100))
    }

    func testForeignWorktreeRootIsHiddenAndCounted() throws {
        let (sb, wt) = try fixture()
        let f = try CleanupShardFixture()
        defer { try? f.remove() }
        let foreign = geteuid() + 100
        var ctx = f.context()
        ctx.entryOwner = { path, uid in path == wt ? foreign : uid }
        let scan = CleanupModel.scanRepos(ctx, engine: CleanupEngine(sources: []),
            logURL: URL(fileURLWithPath: sb.base + "/log"), readOnly: true, onlyRepos: [sb.repo],
            onRow: { _ in XCTFail("A foreign worktree was streamed") })
        XCTAssertTrue(scan.rows.isEmpty)
        XCTAssertTrue(scan.hidden[sb.repo]?[wt] == foreign)
        XCTAssertTrue(wtExists(wt))
        let previous = appLanguageOverride
        appLanguageOverride = "es"
        defer { appLanguageOverride = previous }
        let model = CleanupModel(accountName: { _ in nil })
        model.hiddenWorktrees = scan.hidden
        XCTAssertNil(model.hiddenWorktreeFootnote)
        model.filter = .all
        XCTAssertEqual(model.hiddenWorktreeFootnote, "1 worktree es de otra cuenta. Bórralo desde esa cuenta.")
        XCTAssertTrue(model.visibleSections.isEmpty)
    }

    func testMixedOwnershipCacheOmittedAtScanAndKeptAfterConfirmation() throws {
        let f = try CleanupShardFixture()
        defer { try? f.remove() }
        let base = "Library/Developer/Xcode/DerivedData/App/Build"
        try f.write(Data([1]), at: base + "/mine")
        var ctx = f.context()
        let foreignFile = f.home + "/" + base + "/nested/theirs"
        ctx.entryOwner = { path, uid in path == foreignFile ? uid + 100 : uid }
        let engine = CleanupEngine(sources: [XcodeSource()])
        var rows: [CleanupRow] = []
        engine.discoverAll(ctx) { rows = $0 }
        let offer = try XCTUnwrap(rows.first)
        try f.write(Data([2]), at: base + "/nested/theirs")
        let result = try XCTUnwrap(engine.perform([offer], ctx).first)
        XCTAssertFalse(result.done)
        XCTAssertTrue(result.deletionWasBlocked)
        XCTAssertEqual(result.problems, [CleanupFS.foreignFilesMessage])
        XCTAssertTrue(wtExists(foreignFile))
        XCTAssertTrue(wtExists(f.home + "/" + base + "/mine"))
        engine.discoverAll(ctx) { rows = $0 }
        XCTAssertTrue(rows.isEmpty)
    }

    func testMixedOwnershipWorktreeLockedAtScanAndKeptAfterConfirmation() throws {
        let (sb, wt) = try fixture()
        try sb.write("node_modules/pkg/same-owner", "generated", in: wt)
        let approved = try row(sb)
        let path = wt + "/node_modules/pkg/foreign"
        let foreign = geteuid() + 100
        try sb.write("node_modules/pkg/foreign", "generated by another account", in: wt)
        let lookup: (String, uid_t) -> uid_t = { name, uid in name == path ? foreign : uid }
        let issue = Core.remove(approved.node, repoRoot: sb.repo, confirmed: true, busyDirs: [],
                                approvedLoss: true, entryOwner: lookup)
        XCTAssertTrue(issue?.contains(CleanupFS.foreignFilesMessage) == true)
        XCTAssertTrue(wtExists(path))
        XCTAssertTrue(wtExists(wt + "/node_modules/pkg/same-owner"))
        let f = try CleanupShardFixture()
        defer { try? f.remove() }
        var ctx = f.context()
        ctx.entryOwner = lookup
        let scanned = CleanupModel.scanRepos(ctx, engine: CleanupEngine(sources: []),
            logURL: URL(fileURLWithPath: sb.base + "/log"), readOnly: true, onlyRepos: [sb.repo])
        let locked = try XCTUnwrap(scanned.rows.first)
        XCTAssertEqual(locked.node.foreignFilesOwner, foreign)
        XCTAssertFalse(locked.canSelectForCleanup)
        XCTAssertFalse(locked.preselectedForCleanup())
    }

    func testIncompleteOwnershipWalkKeepsWholeXcodeRoot() throws {
        let f = try CleanupShardFixture()
        defer { try? f.remove() }
        let relative = "Library/Developer/Xcode/DerivedData/App/Build"
        try f.write(Data([1]), at: relative + "/first")
        try f.write(Data([2]), at: relative + "/unreadable/theirs")
        let root = f.home + "/" + relative
        var context = f.context()
        let source = XcodeSource()
        let row = try XCTUnwrap(source.discover(context).first)
        context.entryOwner = { path, uid in path == root + "/unreadable/theirs" ? uid + 100 : uid }
        XCTAssertEqual(chmod(root + "/unreadable", 0), 0)
        defer { chmod(root + "/unreadable", 0o755) }
        let result = source.perform(row, context)
        XCTAssertFalse(result.done)
        XCTAssertEqual(result.freedBytes, 0)
        XCTAssertTrue(result.problems.contains { $0.contains(CleanupFS.incompleteInventoryMessage) })
        XCTAssertTrue(wtExists(root + "/first"))
        XCTAssertEqual(chmod(root + "/unreadable", 0o755), 0)
        XCTAssertTrue(wtExists(root + "/unreadable/theirs"))
    }

    func testStatusWarningOrErrorLocksMixedWorktreeDuringScan() throws {
        for warning in [true, false] {
            let (sb, wt) = try fixture()
            let f = try CleanupShardFixture()
            defer { try? f.remove() }
            let nested = wt + "/private"
            try sb.write("private/unreadable", "keep", in: wt)
            try sb.write("node_modules/foreign", "keep", in: wt)
            if warning { XCTAssertEqual(chmod(nested, 0), 0) }
            else {
                let index = try sb.git(["rev-parse", "--git-path", "index"], in: wt)
                try Data("broken index".utf8).write(to: URL(fileURLWithPath: index))
            }
            defer { chmod(nested, 0o755) }
            var context = f.context()
            context.previewCache = CleanupPreviewCache(directory: URL(fileURLWithPath: f.home + "/previews"))
            context.entryOwner = { path, uid in path == wt + "/node_modules/foreign" ? uid + 100 : uid }
            let scan = CleanupModel.scanRepos(context, engine: CleanupEngine(sources: []),
                logURL: URL(fileURLWithPath: sb.base + "/log"), readOnly: true, onlyRepos: [sb.repo],
                onRow: { XCTAssertFalse($0.canSelectForCleanup) })
            let locked = try XCTUnwrap(scan.rows.first)
            let issue = try XCTUnwrap(locked.statusBlock)
            let model = CleanupModel()
            model.filter = .all
            model.worktrees = [locked]
            let leaf = try XCTUnwrap(model.visibleSections.first?.children.first)
            XCTAssertTrue(leaf.facts.contains { $0.kind == .lock && $0.detail == issue.text })
            XCTAssertFalse(model.canToggle(leaf))
            model.toggleSelection(leaf)
            XCTAssertNil(model.requestRemoval())
            if !warning { XCTAssertEqual(locked.node.foreignFilesOwner, getuid() + 100) }
            XCTAssertTrue(wtExists(wt + "/README.md"))
        }
    }

    func testUncertainGroupAccessOutsideHomeIsSharedAtScanAndExecution() throws {
        let parent = "/private/tmp/" + UUID().uuidString
        defer { try? fm.removeItem(atPath: parent) }
        let home = parent + "/home", outside = parent + "/shared"
        try fm.createDirectory(atPath: home, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: outside, withIntermediateDirectories: true)
        XCTAssertEqual(chmod(parent, 0o755), 0)
        for path in [home, outside] { XCTAssertEqual(chmod(path, 0o750), 0) }
        let unknown = WorktreeProcessUsage.Login(uid: .max - 10)
        XCTAssertNil(unknown.groups)
        let usage = WorktreeProcessUsage(owners: [:], watchers: [], inaccessible: 1, loginAccounts: [unknown], ownInspectionFailed: false)
        XCTAssertEqual(usage.sharedUsers(in: home, home: home), [])
        XCTAssertEqual(usage.sharedUsers(in: outside, home: home), [unknown.uid])
        var ctx = CleanupContext(home: home, environment: .init(path: [], variables: [:]),
            tools: ToolLocator(environment: .init(path: [], variables: [:]), home: home, developerToolsInstalled: false),
            runner: ToolProcess.live, runningApps: [], ownBundleID: nil, projects: [], now: Date(),
            isCancelled: { false }, sameVolumeAsHome: { _ in true })
        let access = CleanupSharedAccess(roots: [outside], usage: usage, context: ctx)
        XCTAssertEqual(access.users, [unknown.uid])
        ctx.liveUsage = { usage }
        XCTAssertNil(ctx.busyPaths(for: outside))
        ctx.approvedSharedAccess = access
        XCTAssertEqual(ctx.busyPaths(for: outside), [])
    }

    func testFinalAppAndWorktreeProcessChecksFollowOwnershipWalk() throws {
        let f = try CleanupShardFixture()
        defer { try? f.remove() }
        let relative = "Library/Developer/Xcode/DerivedData/App/Build/child"
        try f.write(Data([1]), at: relative)
        let path = f.home + "/" + relative
        var busy = false, opened = false
        let base = f.context()
        var context = CleanupContext(home: base.home, environment: base.environment, tools: base.tools, runner: base.runner,
            runningApps: [], ownBundleID: nil, projects: [], now: base.now, isCancelled: { false },
            sameVolumeAsHome: base.sameVolumeAsHome, refreshRunningApps: {
                opened ? [.init(bundleID: "com.apple.dt.Xcode", name: "Xcode", executableName: "Xcode")] : []
            }, resourceUsage: { busy ? [$0] : [] })
        let source = XcodeSource()
        let row = try XCTUnwrap(source.discover(context).first)
        context.entryOwner = { name, uid in
            if name == path { opened = true }
            return uid
        }
        let result = source.perform(row, context)
        XCTAssertFalse(result.done)
        XCTAssertTrue(result.problems.contains { $0.contains("Xcode") })
        XCTAssertTrue(wtExists(path))
        opened = false
        context.entryOwner = { name, uid in
            if name == path { busy = true }
            return uid
        }
        XCTAssertFalse(source.perform(row, context).done)
        XCTAssertTrue(wtExists(path))

        let (sb, wt) = try fixture()
        let node = try XCTUnwrap(Core.scan(repoRoot: sb.repo, busyDirs: []).roots.first)
        var backedUp = false, ownershipChecked = false, idleChecked = false
        let issue = Core.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], beforeFirstUnlink: {
            XCTAssertTrue(ownershipChecked)
            idleChecked = true
            throw WorktreeCleanupError(message: "busy test fixture")
        }, afterPublish: { _ in backedUp = true }, entryOwner: { path, uid in
            if backedUp && path == wt + "/README.md" { ownershipChecked = true }
            return uid
        })
        XCTAssertTrue(idleChecked)
        XCTAssertNotNil(issue)
        XCTAssertTrue(wtExists(wt + "/README.md"))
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

    func testFailedPreparationKeepsOnlyThatWorktree() throws {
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
        let finished = expectation(description: "the others were deleted")
        var reached: [String] = []
        model.performRemoval(runWorktrees: { plan in
            reached += plan.deletions.map(\.id)
            return WorktreeRemoval.run(plan, usage: { _ in [] }, finishedOnly: true)
        }, finished: { finished.fulfill() })
        wait(for: [finished], timeout: 30)
        let snapshot = try XCTUnwrap(model.deletionProgress.value)
        XCTAssertEqual([snapshot.kept, snapshot.deleted, snapshot.notExecuted, snapshot.pending], [1, 4, 0, 0])
        XCTAssertEqual(reached, siblings.map(\.id))
        XCTAssertEqual(model.result?.skipped, 1)
        XCTAssertTrue(wtExists(wt))
        for sibling in siblings { XCTAssertFalse(wtExists(sibling.id)) }
        guard case let .kept(reason)? = snapshot.states[blocked.id] else { return XCTFail("Expected a reason for the kept worktree") }
        XCTAssertFalse(reason.isEmpty)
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

    func testFetchedTagsRequireARefForTheAnnotatedObject() throws {
        for kind in ["annotated", "removed", "lightweight"] {
            let (sb, wt) = try fixture()
            try sb.git(kind == "lightweight" ? ["tag", "v1"] : ["tag", "-a", "v1", "-m", "release"])
            try sb.git(["fetch", "-q", sb.repo, "refs/tags/v1"], in: wt)
            XCTAssertEqual(try sb.git(["cat-file", "-t", "FETCH_HEAD"], in: wt), kind == "lightweight" ? "commit" : "tag")
            if kind == "removed" { try sb.git(["tag", "-d", "v1"]) }
            let result = WorktreeRemoval.run(.init(deletions: [try row(sb)]), busy: { [] }, finishedOnly: true)
            XCTAssertEqual(result.removed, kind == "removed" ? [] : [wt], result.problems.joined())
            XCTAssertEqual(wtExists(wt + "/.git"), kind == "removed")
        }
    }

    func testUnreadableFetchHeadExplainsWhy() throws {
        let (sb, wt) = try fixture()
        let admin = try sb.git(["rev-parse", "--absolute-git-dir"], in: wt)
        try sb.write("FETCH_HEAD", String(repeating: "f", count: 40) + "\t\tbranch\n", in: admin)
        let result = WorktreeRemoval.run(.init(deletions: [try row(sb)]), busy: { [] }, finishedOnly: true)
        XCTAssertTrue(result.problems.joined().contains("FETCH_HEAD"), result.problems.joined())
        XCTAssertTrue(wtExists(wt + "/.git"))
    }

    func testCommentOnlyCommitDraft() throws {
        let draft = "#123 Fix login\n# details\n"
        for text in [draft, "\n# Please enter the commit message\n", "#1 Done\n"] {
            let (sb, wt) = try fixture()
            try sb.git(["commit", "--allow-empty", "-qm", "#1 Done"], in: wt)
            let admin = try sb.git(["rev-parse", "--absolute-git-dir"], in: wt)
            try sb.write("COMMIT_EDITMSG", text, in: admin)
            let result = WorktreeRemoval.run(.init(deletions: [try row(sb)]), busy: { [] }, finishedOnly: true)
            XCTAssertEqual(result.removed, [wt], result.problems.joined())
            let oid = try sb.git(["for-each-ref", "--format=%(objectname)", "refs/cala-backups/admin/COMMIT_EDITMSG"])
            if text == draft {
                XCTAssertEqual(wtRun("/usr/bin/git", ["cat-file", "blob", oid], cwd: sb.repo).out, draft)
            } else {
                XCTAssertTrue(oid.isEmpty)
            }
        }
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
