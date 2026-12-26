import Darwin
import SQLite3
import XCTest
@testable import Cala

/// One confirmed cleanup through the real sources, engine and removal, on temporary folders only.
final class CleanupEndToEndTests: XCTestCase {
    private let fm = FileManager.default
    private var sb: WTSandbox!
    private var home: String { sb.base }
    private var tools: Tools!
    private var browser: SlowBrowser!

    override func setUpWithError() throws {
        sb = try WTSandbox()
        tools = Tools()
        browser = SlowBrowser()
        tools.npmCache = home + "/npm"
        // It keeps the folder it is created with, which must outlive this test.
        _ = CleanupHistory.shared
        AppPaths.setLogDirectory(URL(fileURLWithPath: home + "/logs"))
    }

    override func tearDown() {
        AppPaths.setLogDirectory(nil)
        WTSandbox.cleanupAll()
        super.tearDown()
    }

    func testMixedSelectionDeletesEverythingButTheItemThatChanged() throws {
        let copies = home + "/copies/"
        let clean = copies + "clean", second = copies + "second", changed = copies + "changed"
        for path in [clean, second, changed] { try sb.addWorktree(path, branch: (path as NSString).lastPathComponent) }
        // One file linked from a worktree and the npm cache, and another from two worktrees.
        let cached = try file("npm/_cacache/content-v2/sha512/aa/linked", 1 << 20)
        try file("npm/_cacache/content-v2/sha512/aa/own", 20_000)
        try file("copies/clean/node_modules/pkg/own.js", 30_000)
        XCTAssertEqual(link(cached, clean + "/node_modules/pkg/cached.js"), 0)
        try file("copies/second/node_modules/pkg/shared.js", 1 << 19)
        XCTAssertEqual(link(second + "/node_modules/pkg/shared.js", clean + "/node_modules/pkg/shared.js"), 0)
        let page = try chromePage()
        let conversations = try codexConversations(3)

        let modules = try WTSandbox(), library = try WTSandbox()
        try modules.git(["-c", "protocol.file.allow=always", "submodule", "add", "-q", library.repo, "sub"])
        try modules.commit("sub")
        let submodule = modules.base + "/submodule"
        try modules.addWorktree(submodule, branch: "submodule")
        try modules.git(["-c", "protocol.file.allow=always", "submodule", "update", "-q", "--init"], in: submodule)

        let model = try scannedModel()
        let nodes = try [clean, second, changed].map { WorktreeRow(repoRoot: sb.repo, mainBranch: "main", node: try WTCases.node(sb, $0), deleteBytes: 4096) }
        let blocked = WorktreeRow(repoRoot: modules.repo, mainBranch: "main", node: try WTCases.node(modules, submodule), deleteBytes: 4096)
        model.worktrees = nodes + [blocked]
        model.toggleAllSelection()
        model.setAction(submodule, .delete)
        waitForSizes(model)

        // What cannot be deleted has no checkbox, is not in the total and says why.
        XCTAssertFalse(blocked.canSelectForCleanup)
        XCTAssertEqual(blocked.deletionObstacle, .scan(WorktreeDeletionObstacle.submodules.text))
        XCTAssertFalse(model.worktreePlan.deletions.contains { $0.id == submodule })
        let confirmation = try XCTUnwrap(model.requestRemoval())
        let npm = "toolCaches:npm", codex = "agentHistory:codex:olderThan30Days"
        let chrome = try XCTUnwrap(model.selectedRows.first { $0.source == .browsers }).id
        XCTAssertEqual(Set(model.selectedRows.map(\.id)), [npm, codex, chrome])

        // Between the confirmation and the deletion.
        try sb.write("late.txt", "work", in: changed)
        try sb.commit("late", in: changed)
        let late = try file("npm/_cacache/content-v2/sha512/aa/late", 9_000)
        tools.failNextIndexQueries = 2
        let roots = [clean, second, home + "/npm", (page as NSString).deletingLastPathComponent, home + "/.codex/sessions"]
            + nodes.prefix(2).compactMap(\.node.adminPath)
        let before = allocated(roots)
        run(model)

        let snapshot = try XCTUnwrap(model.deletionProgress.value)
        func state(_ id: String) -> CleanupDeletionRun.State? { snapshot.states[id] }
        for id in [clean, second, npm, chrome, codex] {
            guard case .deleted? = state(id) else { XCTFail("\(id): \(String(describing: state(id)))"); continue }
        }
        guard case let .kept(reason)? = state(changed) else { return XCTFail("\(String(describing: state(changed)))") }
        XCTAssertFalse(reason.isEmpty)
        XCTAssertNotNil(snapshot.nextStep(for: try XCTUnwrap(snapshot.items.first { $0.id == changed })))
        XCTAssertNil(state(submodule))
        XCTAssertEqual([snapshot.deleted, snapshot.kept, snapshot.failed, snapshot.partial, snapshot.pending], [5, 1, 0, 0, 0])
        XCTAssertEqual([clean, second, changed, submodule].map(wtExists), [false, false, true, true])
        XCTAssertEqual(([cached, page] + conversations).filter(wtExists), [])
        XCTAssertTrue(wtExists(late), "A file created after the scan is not part of the selection")
        let notes = try XCTUnwrap(model.result?.notes)
        XCTAssertTrue(notes.contains { $0.hasPrefix("npm: ") }, "\(notes)")

        // The browser needed 36 seconds, was asked once and opened again once.
        XCTAssertGreaterThanOrEqual(browser.now, 36)
        XCTAssertLessThan(browser.now, 60)
        XCTAssertEqual([browser.requests, browser.reopened.count], [1, 1])

        // Every figure against the disk: a linked file counts once, with the item that removed its last name.
        let breakdown = try XCTUnwrap(model.result?.breakdown)
        XCTAssertEqual(breakdown.selected.bytes, confirmation.total.freed + confirmation.total.estimatedFreed)
        XCTAssertEqual(breakdown.deleted, before - allocated(roots))
        XCTAssertEqual(breakdown.deleted, snapshot.deletedBytes.values.reduce(0, +))
        // The registration of each deleted worktree is saved, which takes a few blocks nobody promised.
        XCTAssertGreaterThan(breakdown.backup, 0)
        XCTAssertLessThan(breakdown.backup, 200_000)
        XCTAssertEqual(model.result?.freed, breakdown.deleted - breakdown.backup)
        XCTAssertEqual(breakdown.retained.bytes, snapshot.items.first { $0.id == changed }.flatMap(snapshot.remainingEstimate))
        XCTAssertEqual(breakdown.selected.bytes, breakdown.deleted + breakdown.retained.bytes, "\(breakdown)")
        XCTAssertEqual(breakdown.shortfalls, [.backup: breakdown.backup])
        XCTAssertEqual([breakdown.difference, breakdown.pending.bytes, breakdown.later], [breakdown.backup, 0, 0])
    }

    func testCancelingWhileABrowserQuitsLeavesItUntouchedAndNotRun() throws {
        try file("npm/_cacache/content-v2/sha512/aa/own", 20_000)
        let page = try chromePage()
        let model = try scannedModel()
        model.toggleAllSelection()
        waitForSizes(model)
        XCTAssertNotNil(model.requestRemoval())
        browser.onSleep = { [weak model, browser] in
            if browser!.now > 5 { DispatchQueue.main.sync { model?.cancelRemoval() } }
        }
        run(model)
        let snapshot = try XCTUnwrap(model.deletionProgress.value)
        XCTAssertTrue(snapshot.cancellationRequested)
        XCTAssertEqual([snapshot.deleted, snapshot.kept, snapshot.failed, snapshot.pending], [1, 0, 0, 1])
        XCTAssertLessThan(browser.now, 6)
        XCTAssertTrue(wtExists(page))
        let breakdown = try XCTUnwrap(model.result?.breakdown)
        XCTAssertGreaterThan(breakdown.pending.bytes, 0)
        XCTAssertEqual(breakdown.selected.bytes, breakdown.deleted + breakdown.pending.bytes)
    }

    /// Saving an incompressible draft writes it twice: as Git objects and in the private bundle.
    func testTheBackupIsNeitherPromisedNorCountedAsFreed() throws {
        let copy = home + "/copies/draft"
        try sb.addWorktree(copy, branch: "draft")
        try file("copies/draft/draft.bin", 40_000_000)
        let model = try scannedModel()
        model.worktrees = [WorktreeRow(repoRoot: sb.repo, mainBranch: "main", node: try WTCases.node(sb, copy), deleteBytes: 40_000_000)]
        model.setAction(copy, .delete)
        waitForSizes(model)
        let promised = try XCTUnwrap(model.requestRemoval()).total.freed
        let before = allocated([home])
        run(model)
        let change = before - allocated([home]), freed = try XCTUnwrap(model.result?.freed)
        XCTAssertFalse(wtExists(copy))
        XCTAssertLessThan(change, 0, "The disk has less room than before")
        XCTAssertEqual(freed, 0, "disk change \(change)")
        XCTAssertLessThan(promised, 1_000_000)
        let lines = try XCTUnwrap(model.result?.breakdown?.lines)
        XCTAssertTrue(lines.contains { $0.title == tx("Saved in the backup", "Guardado en la copia") && $0.note != nil }, "\(lines)")
    }

    func testTheBarOfALinkedWorktreeNeverGoesBack() throws {
        for big in ["b", "z", "dist", "lib"] {
            let copy = home + "/copies/s-" + big
            try sb.addWorktree(copy, branch: "s" + big)
            try fm.createDirectory(atPath: copy + "/node_modules/a", withIntermediateDirectories: true)
            for i in 0..<1500 {
                let store = home + "/store-\(big)\(i)"
                try Data("x".utf8).write(to: URL(fileURLWithPath: store))
                XCTAssertEqual(link(store, copy + "/node_modules/a/\(i).js"), 0)
            }
            for i in 0..<10 { try file("copies/s-\(big)/\(big)/\(i).bin", 5_000_000) }
            var row = WorktreeRow(repoRoot: sb.repo, mainBranch: "main", node: try WTCases.node(sb, copy), deleteBytes: 50_000_000)
            row.individuallyApproved = true
            let item = CleanupDeletionRun.Item(id: row.id, name: "w", path: nil, estimatedBytes: 50_000_000)
            let run = CleanupDeletionRun(items: [item], logger: { _ in })
            XCTAssertTrue(run.begin(item))
            var trail = [0.0]
            let lock = NSLock()
            let outcome = WorktreeRemoval.runLive(WorktreePlan.make([row], actions: [row.id: .delete]), captureUsage: { WTSandbox.idleUsage },
                allowTermination: false, recoveryLog: URL(fileURLWithPath: home + "/support/trash.json"), progress: { update in
                    lock.withLock { run.report(update); trail.append(run.snapshot().fraction) }
                })
            XCTAssertEqual(outcome.removed, [row.id], "\(outcome.reasons)")
            XCTAssertGreaterThan(trail.count, 10)
            XCTAssertEqual(zip(trail, trail.dropFirst()).map { $0 - $1 }.max() ?? 1, 0, accuracy: 0.000_001, big)
        }
    }

    // MARK: Fixtures

    /// Discovers and measures with the model's own engine, as a scan does.
    private func scannedModel() throws -> CleanupModel {
        let browser = self.browser!, tools = self.tools!
        var ctx = CleanupContext(home: home, environment: .init(path: [], variables: [:]), tools: tools, runner: tools,
                                 runningApps: browser.apps, ownBundleID: nil, projects: [], now: Date(),
                                 isCancelled: { false }, sameVolumeAsHome: { _ in true },
                                 refreshRunningApps: { browser.apps })
        ctx.liveUsage = { WTSandbox.idleUsage }
        let model = CleanupModel(runningApps: browser.apps, scanContext: ctx, cleanupSources: [
            ToolCacheSource(), AppCacheSource(), AgentHistorySource(codexCLIIsRunning: { false }, retryDelays: [0.01, 0.01, 0.01])
        ])
        let lock = NSLock()
        var found: [String: CleanupRow] = [:]
        model.engine.scanProgressively(ctx, include: \.belongsInCleanupWindow, onBatch: { _, rows in
            lock.withLock {
                for var row in rows {
                    if row.estimate != nil { row.isMeasuring = false }
                    found[row.id] = row
                }
            }
        }, onRow: { row in lock.withLock { found[row.id] = row } })
        model.filter = .all
        model.rows = found.values.sorted { $0.id < $1.id }
        return model
    }

    private func waitForSizes(_ model: CleanupModel) {
        let measured = XCTNSPredicateExpectation(predicate: .init { _, _ in !model.summary.isProvisional }, object: nil)
        wait(for: [measured], timeout: 10)
    }

    private func run(_ model: CleanupModel) {
        let browser = self.browser!
        let finished = expectation(description: "cleanup finished")
        model.performRemoval(freeBytes: { 500 }, makeBrowserSession: {
            CleanupBrowserSession(approved: $0, controller: browser, clock: { browser.now }, sleep: browser.sleep)
        }, finished: { finished.fulfill() })
        wait(for: [finished], timeout: 120)
    }

    @discardableResult
    private func file(_ name: String, _ size: Int) throws -> String {
        var bytes = [UInt8](repeating: 0, count: size)
        arc4random_buf(&bytes, size)
        return try write(name, Data(bytes))
    }

    @discardableResult
    private func write(_ name: String, _ data: Data) throws -> String {
        let path = home + "/" + name
        try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: path))
        let fd = open(path, O_RDONLY)
        _ = fcntl(fd, F_FULLFSYNC)
        close(fd)
        return path
    }

    private func chromePage() throws -> String {
        try write("Library/Application Support/Google/Chrome/Default/Preferences", Data("{}".utf8))
        let key = Data("https://example.test/".utf8)
        var page = Data([0x30, 0x5c, 0x72, 0xa7, 0x1b, 0x6d, 0xfb, 0xfc, 5, 0, 0, 0, UInt8(key.count)]) + Data(count: 11) + key
        page += Data(repeating: 1, count: 8192) + Data([0xd8, 0x41, 0x0d, 0x97, 0x45, 0x6f, 0xfa, 0xf4]) + Data(count: 16)
        return try write("Library/Caches/Google/Chrome/Default/Cache/0123456789abcdef_0", page)
    }

    private func codexConversations(_ count: Int) throws -> [String] {
        let old = Date().addingTimeInterval(-60 * 86_400)
        var rows = "", paths: [String] = []
        for _ in 0..<count {
            let id = UUID().uuidString.lowercased()
            let text = """
                {"type":"session_meta","payload":{"id":"\(id)"}}
                {"type":"response_item","payload":{"type":"message","role":"user"},"timestamp":"\(ISO8601DateFormatter().string(from: old))"}

                """
            let path = try write(".codex/sessions/rollout-" + id + ".jsonl", Data(text.utf8))
            try fm.setAttributes([.modificationDate: old], ofItemAtPath: path)
            tools.conversations[id] = path
            paths.append(path)
            rows += "INSERT INTO threads VALUES ('\(id)', \(Int(old.timeIntervalSince1970)), 0, '\(path)');"
        }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open(home + "/.codex/state_5.sqlite", &db) == SQLITE_OK, sqlite3_exec(db, """
            CREATE TABLE threads(id TEXT PRIMARY KEY, updated_at INTEGER, archived INTEGER, rollout_path TEXT);
            CREATE TABLE thread_spawn_edges(parent_thread_id TEXT, child_thread_id TEXT PRIMARY KEY);
            """ + rows, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        return paths
    }

    /// Blocks on disk under these folders, each file once whatever its names. What the disk really holds.
    private func allocated(_ roots: [String]) -> Int64 {
        var seen = Set<ino_t>(), bytes: Int64 = 0
        for root in roots {
            for path in [root] + ((try? fm.subpathsOfDirectory(atPath: root)) ?? []).map({ root + "/" + $0 }) {
                var info = stat()
                if lstat(path, &info) == 0, seen.insert(info.st_ino).inserted { bytes += Int64(info.st_blocks) * 512 }
            }
        }
        return bytes
    }

    /// Still open for 36 simulated seconds after it is asked to quit. Only `sleep` moves its clock.
    private final class SlowBrowser: BrowserAppController {
        private let url = URL(fileURLWithPath: "/fixture/Browser.app")
        private(set) var now: TimeInterval = 0
        private(set) var requests = 0
        private(set) var reopened: [URL] = []
        var onSleep: () -> Void = {}
        private var isOpen: Bool { requests == 0 || now < 36 }
        var apps: [RunningAppInfo] {
            isOpen ? [.init(bundleID: "com.google.Chrome", name: "Chrome", executableName: nil)] : []
        }

        func sleep(_ seconds: TimeInterval) {
            now += seconds
            onSleep()
        }
        func requestQuit(bundleIDs: Set<String>) -> [URL] {
            XCTAssertEqual(bundleIDs, ["com.google.chrome"])
            requests += 1
            return [url]
        }
        func hasProcesses(in bundles: [URL]) -> Bool { isOpen }
        func reopen(_ url: URL) { reopened.append(url) }
    }

    private final class Tools: ToolRunning, ToolLocating {
        let developerToolsInstalled = false
        var npmCache = ""
        var conversations: [String: String] = [:]
        /// Another Codex process holds the index for this many readings.
        var failNextIndexQueries = 0
        private let lock = NSLock()

        func executable(_ name: String) -> String? { ["npm", "codex"].contains(name) ? "/fake-tools/" + name : nil }

        func run(_ command: ToolCommand, environment: [String: String], cwd: String, isCancelled: () -> Bool) -> ToolOutput {
            func answer(_ status: Int32, _ out: String = "") -> ToolOutput {
                .init(status: status, stdout: out, stderr: "", timedOut: false, launchFailed: false)
            }
            switch command.executable {
            case "/usr/bin/sqlite3":
                let fails = lock.withLock { () -> Bool in
                    guard command.arguments.contains("-json"), failNextIndexQueries > 0 else { return false }
                    failNextIndexQueries -= 1
                    return true
                }
                return fails ? answer(1) : ToolProcess.live.run(command, environment: environment, cwd: cwd, isCancelled: isCancelled)
            case "/fake-tools/npm":
                return command.arguments == ["config", "get", "cache"] ? answer(0, npmCache + "\n") : answer(1)
            case "/fake-tools/codex":
                if command.arguments == ["delete", "--help"] { return answer(0, "Usage: codex delete [OPTIONS] <SESSION>\n --force") }
                guard command.arguments.starts(with: ["delete", "--force"]), let id = command.arguments.last,
                      let path = conversations[id], unlink(path) == 0 else { return answer(1) }
                return answer(0)
            default:
                XCTFail("Unexpected tool: \(command.executable)")
                return answer(1)
            }
        }
    }
}
