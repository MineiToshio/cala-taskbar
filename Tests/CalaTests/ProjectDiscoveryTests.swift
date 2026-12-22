import XCTest
@testable import Cala

final class ProjectDiscoveryTests: XCTestCase {
    private var fixture: CleanupShardFixture!
    private var inputs: ProjectDiscovery.Inputs!
    private var checkouts: [String: String] = [:]
    private var gitCalls: [String] = []

    override func setUpWithError() throws {
        fixture = try CleanupShardFixture()
        inputs = .init(home: fixture.home, claudeDir: fixture.home + "/.claude",
                       codexHome: fixture.home + "/.codex", diskFolders: [], userFolders: [], serverPaths: [])
    }

    override func tearDownWithError() throws {
        try fixture.remove()
    }

    func testWorkspaceJsonFileURIWithSpacesAccents() throws {
        let project = try repo("Café con leche #1")
        let workspace = "Library/Application Support/Independent Editor/User/workspaceStorage/one"
        try fixture.json(["folder": fileURI(project)], at: workspace + "/workspace.json")
        try fixture.date(workspace, fixture.now)
        XCTAssertEqual(discover(), [.init(repoRoot: project, origins: [.editor], lastOpened: fixture.now)])
    }

    func testRemoteURIIgnored() throws {
        let project = try repo("example")
        let base = "Library/Application Support/Independent Editor/User/workspaceStorage"
        try fixture.json(["folder": "vscode-remote://ssh-remote+host" + project], at: base + "/remote/workspace.json")
        try fixture.json(["folder": "file://host" + project], at: base + "/foreign/workspace.json")
        XCTAssertTrue(discover().isEmpty)
        XCTAssertTrue(gitCalls.isEmpty)
    }

    func testStorageJsonKeys() throws {
        let associated = try repo("associated")
        let current = try repo("current")
        let opened = try repo("opened")
        let backup = try repo("backup")
        let unrelated = try repo("unrelated")
        try fixture.json([
            "profileAssociations": ["workspaces": [fileURI(associated): "profile"]],
            "windowsState": ["lastActiveWindow": ["folder": fileURI(current)],
                             "openedWindows": [["folderUri": fileURI(opened)]]],
            "backupWorkspaces": ["folders": [["folderUri": fileURI(backup)]]],
            "unrelated": ["folder": fileURI(unrelated)]
        ], at: "Library/Application Support/Another Editor/User/globalStorage/storage.json")
        XCTAssertEqual(Set(discover().map(\.repoRoot)), [associated, current, opened, backup])
    }

    func testJetBrainsEnumeratesIDEVersionsAndReadsModernAndLegacyRecents() throws {
        let modern = try repo("A & Café")
        let older = try repo("Legacy")
        let ignored = try repo("Unrelated")
        let base = "Library/Application Support/JetBrains"
        try fixture.write(Data("""
            <application><component name="RecentProjectsManager">
              <option name="additionalInfo"><map>
                <entry key="$USER_HOME$/A &amp; Café"><value><RecentProjectMetaInfo activationTimestamp="1234000" /></value></entry>
                <entry key="ssh://remote/somewhere" />
              </map></option>
              <option name="unrelated"><map><entry key="\(ignored)" /></map></option>
            </component></application>
            """.utf8), at: base + "/IndependentIDE2025.1/options/recentProjects.xml")
        try fixture.write(Data("""
            <application><component name="RecentProjectsManager">
              <option name="recentPaths"><list><option value="\(older)" /></list></option>
            </component></application>
            """.utf8), at: base + "/AnotherIDE2030.2/options/recentProjects.xml")

        XCTAssertEqual(discover(), [
            .init(repoRoot: modern, origins: [.editor], lastOpened: Date(timeIntervalSince1970: 1234)),
            .init(repoRoot: older, origins: [.editor], lastOpened: nil)
        ])
    }

    func testJetBrainsSkipsSymlinkedMetadataAndDTD() throws {
        let project = try repo("Nested")
        let base = "Library/Application Support/JetBrains"
        let metadata = "external.xml"
        let recent = """
            <application><component name="RecentProjectsManager">
              <option name="recentPaths"><list><option value="\(project)" /></list></option>
            </component></application>
            """
        try fixture.write(Data(recent.utf8), at: metadata)
        let options = try fixture.directory(base + "/LinkedIDE/options")
        try FileManager.default.createSymbolicLink(atPath: options + "/recentProjects.xml",
                                                   withDestinationPath: fixture.home + "/" + metadata)
        try fixture.write(Data(("<!DOCTYPE application>" + recent).utf8),
                          at: base + "/DTDIDE/options/recentProjects.xml")
        XCTAssertTrue(discover().isEmpty)
        XCTAssertTrue(gitCalls.isEmpty)
    }

    func testCwdFromClaudeAndCodexHeads() throws {
        let claude = try repo("claude project")
        let codex = try repo("codex project")
        let newest = ".claude/projects/encoded/newest.jsonl"
        try fixture.write(
            Data("{}\n".utf8) + (try JSONSerialization.data(withJSONObject: ["cwd": claude])) + Data("\n".utf8), at: newest
        )
        try fixture.json(["cwd": codex], at: ".claude/projects/encoded/older.jsonl")
        try fixture.date(newest, fixture.now)
        try fixture.json(["type": "session_meta", "payload": ["cwd": codex]],
                         at: ".codex/sessions/2030/01/01/rollout-one.jsonl")
        let results = Dictionary(uniqueKeysWithValues: discover().map { ($0.repoRoot, $0.origins) })
        XCTAssertEqual(results, [claude: [.claudeHistory], codex: [.codexHistory]])
    }

    func testAllRolloutsIncludingOldAndCompressedProjectsAreConsidered() throws {
        let old = try repo("old"), recent = try repo("recent"), compressed = try repo("compressed")
        let folder = ".codex/sessions/2030/01/01/"
        for i in 0...301 {
            let name = folder + "rollout-" + String(i) + ".jsonl"
            try fixture.json(["type": "session_meta", "payload": ["cwd": i == 0 ? old : recent]], at: name)
            try fixture.date(name, fixture.now + Double(i))
        }
        let body = try JSONSerialization.data(withJSONObject: ["type": "session_meta", "payload": ["cwd": compressed]]) + Data([10])
        let header = body.count << 3 | 1
        let frame = Data([0x28, 0xb5, 0x2f, 0xfd, 0, 0x38, UInt8(truncatingIfNeeded: header), UInt8(header >> 8), 0]) + body
        try fixture.write(frame, at: ".codex/archived_sessions/rollout-older.jsonl.zst")
        let found = discover()
        XCTAssertEqual(Set(found.map(\.repoRoot)), [old, recent, compressed])
        XCTAssertEqual(found.first { $0.repoRoot == recent }?.lastOpened, fixture.now + 301)
    }

    func testCancellationDuringParallelRolloutReadsDiscardsProjects() throws {
        let project = try repo("checkout")
        let files = [".codex/sessions/rollout-one.jsonl", ".codex/sessions/rollout-two.jsonl"]
        for file in files {
            try fixture.json(["type": "session_meta", "payload": ["cwd": project]], at: file)
        }
        let token = ModuleCancellation()
        let services = ProjectDiscovery.Services(gitAvailable: true, git: { _, _ in
            XCTFail("Cancelled discovery reached Git")
            return nil
        }, isLocal: { _ in true }, read: { url, _ in
            let data = try? Data(contentsOf: url)
            token.cancel()
            return data
        }, parallelGit: true)
        XCTAssertTrue(ProjectDiscovery.discover(inputs, services: services, isCancelled: { token.isCancelled }).isEmpty)
        XCTAssertTrue(token.isCancelled)
    }

    func testTruncatedJsonlSafe() throws {
        let project = try repo("project")
        let prefix = "{\"padding\":\"" + String(repeating: "x", count: 65_536)
        let data = Data((prefix + "\",\"cwd\":\"" + project + "\"}\n").utf8)
        try fixture.write(data, at: ".claude/projects/undecodable/transcript.jsonl")
        try fixture.write(Data("{\"type\":\"session_meta\",\"payload\":".utf8),
                          at: ".codex/sessions/rollout-broken.jsonl")
        XCTAssertTrue(discover().isEmpty)
    }

    func testClaudeDirNameDecodeAmbiguousIsNil() throws {
        let single = try repo("one-two")
        let nested = try repo("one/two")
        let encoded = single.replacingOccurrences(of: "/", with: "-")
        try fixture.write(Data("{".utf8), at: ".claude/projects/" + encoded + "/transcript.jsonl")
        XCTAssertTrue(discover().isEmpty)
        try FileManager.default.removeItem(atPath: nested)
        XCTAssertEqual(discover().map(\.repoRoot), [single])
    }

    func testNonGitSkipped() throws {
        let folder = try fixture.directory("ordinary")
        try fixture.json(["projects": [folder: [:]]], at: ".claude.json")
        XCTAssertTrue(discover().isEmpty)
        XCTAssertEqual(gitCalls, [folder])
    }

    func testSubfolderResolvesToTopLevel() throws {
        let main = try repo("top")
        let subfolder = try fixture.directory("top/subfolder")
        inputs.serverPaths = [subfolder]
        XCTAssertEqual(discover(), [.init(repoRoot: main, origins: [.servers], lastOpened: nil)])
    }

    func testLinkedWorktreeResolvesToMain() throws {
        let main = try repo("main")
        let linked = try repo("elsewhere/linked", main: main)
        try fixture.json(["projects": [linked: [:]]], at: ".claude.json")
        inputs.diskFolders = [main]
        XCTAssertEqual(discover(), [.init(repoRoot: main, origins: [.claudeConfig, .diskFolders], lastOpened: nil)])
    }

    func testDedupAndKeepEveryProjectInRecencyOrder() throws {
        let base = "Library/Application Support/Independent Editor/User/workspaceStorage"
        let count = 151
        var repos: [String] = []
        for index in 0..<count {
            let project = try repo("repo-\(index)")
            repos.append(project)
            let workspace = base + "/\(index)"
            try fixture.json(["folder": fileURI(project)], at: workspace + "/workspace.json")
            try fixture.date(workspace, fixture.now.addingTimeInterval(Double(index)))
        }
        let newest = try XCTUnwrap(repos.last)
        let alias = fixture.home + "/alias"
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: newest)
        inputs.userFolders = [alias]
        let projects = discover()
        XCTAssertEqual(projects.map(\.repoRoot), Array(repos.reversed()))
        XCTAssertEqual(projects.first?.origins, [.userFolders, .editor])
        XCTAssertEqual(Set(gitCalls), Set(repos))
        XCTAssertEqual(gitCalls.count, 2 * count)
    }

    func testICloudAndNonLocalSkipped() throws {
        let cloud = try repo("Library/Mobile Documents/projects/cloud")
        let nonLocal = try repo("network/unavailable")
        let local = try repo("local")
        try fixture.json(["projects": [cloud: [:], nonLocal: [:], local: [:]]], at: ".claude.json")
        XCTAssertEqual(discover(isLocal: { $0.path != nonLocal }).map(\.repoRoot), [local])
        XCTAssertFalse(gitCalls.contains(cloud))
        XCTAssertFalse(gitCalls.contains(nonLocal))
    }

    func testNeverReadsContainers() throws {
        let project = try repo("ordinary")
        for container in ["Containers", "Group Containers"] {
            let base = "Library/" + container
            try fixture.json(["projects": [project: [:]]], at: base + "/.claude.json")
            try fixture.write(Data("[projects.\"\(project)\"]".utf8), at: base + "/agent/config.toml")
            inputs.diskFolders.append(fixture.home + "/" + base)
        }
        inputs.claudeDir = fixture.home + "/Library/Containers/agent"
        inputs.codexHome = fixture.home + "/Library/Group Containers/agent"
        let alias = fixture.home + "/Library/Application Support/Redirect"
        try fixture.directory("Library/Application Support")
        try fixture.json(["folder": fileURI(project)], at: "Library/Containers/Editor/User/workspaceStorage/one/workspace.json")
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: fixture.home + "/Library/Containers/Editor")
        var reads: [String] = []
        XCTAssertTrue(discover(read: { url, _ in
            reads.append(url.path)
            return try? Data(contentsOf: url)
        }).isEmpty)
        XCTAssertTrue(reads.isEmpty)
        XCTAssertTrue(gitCalls.isEmpty)
    }

    func testCustomAgentConfigurationsAndConfiguredChildren() throws {
        let claude = try repo("from-claude")
        let codex = try repo("from-codex")
        let child = try repo("parent/child")
        inputs.claudeDir = "~/agents/claude"
        inputs.codexHome = "~/agents/codex"
        inputs.userFolders = ["~/parent"]
        try fixture.json(["projects": [claude: [:]]], at: "agents/.claude.json")
        try fixture.write(Data("[projects.\"\(codex)\"] # trusted\n".utf8), at: "agents/codex/config.toml")
        let results = Dictionary(uniqueKeysWithValues: discover().map { ($0.repoRoot, $0.origins) })
        XCTAssertEqual(results, [claude: [.claudeConfig], codex: [.codexConfig], child: [.userFolders]])
    }

    func testMissingDeveloperToolsSkipsFilesAndGit() throws {
        let project = try repo("repo")
        try fixture.json(["projects": [project: [:]]], at: ".claude.json")
        XCTAssertTrue(discover(gitAvailable: false, read: { _, _ in
            XCTFail("Discovery should not read metadata without git")
            return nil
        }).isEmpty)
        XCTAssertTrue(gitCalls.isEmpty)
    }

    func testConfiguredCheckoutReusesGitRootForOrdinaryChildren() throws {
        let root = try repo("root")
        let nested = try repo("root/nested")
        _ = try fixture.directory("root/.git")
        try fixture.write(Data("gitdir: fixture".utf8), at: "root/nested/.git")
        for index in 0..<250 {
            _ = try fixture.directory("root/child-\(index)")
        }
        inputs.diskFolders = [root]
        inputs.userFolders = [root + "/child-0"]
        let projects = Dictionary(uniqueKeysWithValues: discover().map { ($0.repoRoot, $0.origins) })
        XCTAssertEqual(projects, [root: [.diskFolders, .userFolders], nested: [.diskFolders]])
        XCTAssertEqual(gitCalls.count, 4)
    }

    func testConfiguredProjectsArriveBeforeHistoryAndRolloutCacheTracksChanges() throws {
        let configured = try repo("configured"), first = try repo("first"), next = try repo("next")
        try fixture.write(Data("[projects.\"\(configured)\"]\ntrust_level = \"trusted\"\n".utf8),
                          at: ".codex/config.toml")
        let rollout = ".codex/sessions/rollout-cache-test.jsonl"
        func writeRollout(_ path: String) throws {
            try fixture.json(["type": "session_meta", "payload": ["cwd": path]], at: rollout)
        }
        var reads = 0
        var delivered = false
        func scan() -> [DiscoveredProject] {
            delivered = false
            return discover(cacheRollouts: true, onConfigured: {
                XCTAssertEqual($0.map(\.repoRoot), [configured])
                delivered = true
            }, read: { url, _ in
                if url.lastPathComponent.hasPrefix("rollout-") {
                    XCTAssertTrue(delivered)
                    reads += 1
                }
                return try? Data(contentsOf: url)
            })
        }
        try writeRollout(first)
        XCTAssertEqual(Set(scan().map(\.repoRoot)), [configured, first])
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(Set(scan().map(\.repoRoot)), [configured, first])
        XCTAssertEqual(reads, 1)
        try writeRollout(next)
        try fixture.date(rollout, fixture.now)
        XCTAssertEqual(Set(scan().map(\.repoRoot)), [configured, next])
        XCTAssertEqual(reads, 2)
    }

    private func repo(_ path: String, main: String? = nil) throws -> String {
        let checkout = try fixture.directory(path)
        checkouts[checkout] = main ?? checkout
        return checkout
    }

    private func fileURI(_ path: String) -> String {
        URL(fileURLWithPath: path, isDirectory: true).absoluteString
    }

    private func discover(gitAvailable: Bool = true, isLocal: @escaping (URL) -> Bool = { _ in true },
                          cacheRollouts: Bool = false, onConfigured: ([DiscoveredProject]) -> Void = { _ in },
                          read: ((URL, Int) -> Data?)? = nil) -> [DiscoveredProject] {
        var services = ProjectDiscovery.Services(gitAvailable: gitAvailable, git: { arguments, path in
            self.gitCalls.append(path)
            if arguments == ["rev-parse", "--show-toplevel"] {
                let top = self.checkouts.keys.filter { CleanupDiscoveryPaths.contains(path, in: $0) }.max {
                    $0.count < $1.count
                }
                return top.map { $0 + "\n" }
            }
            XCTAssertEqual(arguments, ["worktree", "list", "--porcelain", "-z"])
            guard let main = self.checkouts[path] else { return nil }
            return "worktree \(main)\0HEAD hash\0branch refs/heads/main\0\0"
        }, isLocal: isLocal)
        if let read { services.read = read }
        services.cacheRollouts = cacheRollouts
        return ProjectDiscovery.discover(inputs, services: services, isCancelled: { false }, onConfigured: onConfigured)
    }
}

/// Shared temporary files and no-op tools for the three cleanup source test suites.
struct CleanupShardFixture {
    let home: String
    let now = Date(timeIntervalSince1970: 2_000_000_000)

    init() throws {
        let tmp = WorktreeCleanupCore.realPath(FileManager.default.temporaryDirectory.path)
        home = tmp + "/CleanupTests-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    }

    func directory(_ relative: String) throws -> String {
        let path = home + "/" + relative
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    func remove() throws {
        try FileManager.default.removeItem(atPath: home)
    }

    func json(_ object: [String: Any], at relative: String) throws {
        try write(JSONSerialization.data(withJSONObject: object), at: relative)
    }

    func write(_ data: Data, at relative: String) throws {
        let url = URL(fileURLWithPath: home + "/" + relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    func date(_ relative: String, _ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: home + "/" + relative)
    }

    func context(projects: [DiscoveredProject] = [], busy: @escaping () -> [String]? = { [] },
                 environment: [String: String] = [:], sameVolume: @escaping (String) -> Bool = { _ in true },
                 claimed: [String] = []) -> CleanupContext {
        .init(home: home, environment: .init(path: [], variables: environment), tools: FakeLocator(),
              runner: FakeRunner(), runningApps: [], ownBundleID: nil, busyPaths: busy,
              projects: projects, now: now, isCancelled: { false }, sameVolumeAsHome: sameVolume, claimed: claimed)
    }

    private struct FakeLocator: ToolLocating {
        let developerToolsInstalled = false
        func executable(_ name: String) -> String? { nil }
    }

    private struct FakeRunner: ToolRunning {
        func run(_ c: ToolCommand, environment: [String: String], cwd: String, isCancelled: () -> Bool) -> ToolOutput {
            XCTFail("Cleanup tests must not launch real tools")
            return .init(status: -1, stdout: "", stderr: "", timedOut: false, launchFailed: true)
        }
    }
}
