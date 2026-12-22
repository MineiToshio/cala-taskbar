import Darwin
import XCTest
@testable import Cala

/// Reading or deleting a copy never starts a program its repository configures. Every command here leaves a marker.
final class GitIsolationTests: XCTestCase {
    private typealias Core = WorktreeCleanupCore
    private let fm = FileManager.default

    override func setUpWithError() throws {
        WorktreeGit.ownerReader = Self.realOwner
    }

    override func tearDown() {
        WorktreeGit.ownerReader = Self.realOwner
        unsetenv("GIT_TEST_ASSUME_DIFFERENT_OWNER")
        WTSandbox.cleanupAll()
        super.tearDown()
    }

    private static let realOwner = WorktreeGit.ownerReader

    /// `then`: a filter returns its input; a hook gets arguments, which ":" ignores.
    private func command(_ marker: String, _ sb: WTSandbox, then: String = "cat") -> String {
        try? fm.createDirectory(atPath: sb.base + "/marks", withIntermediateDirectories: true)
        return "touch \(sb.base)/marks/\(marker); \(then)"
    }

    private func marks(_ sb: WTSandbox) -> [String] {
        ((try? fm.contentsOfDirectory(atPath: sb.base + "/marks")) ?? []).sorted()
    }

    /// Git commands of the fixture itself may have run the configured programs.
    private func clearMarks(_ sb: WTSandbox) throws {
        for name in marks(sb) { try fm.removeItem(atPath: sb.base + "/marks/" + name) }
    }

    private func appendConfig(_ text: Data, _ folder: String) throws {
        let file = try FileHandle(forWritingTo: URL(fileURLWithPath: folder + "/config"))
        defer { try? file.close() }
        try file.seekToEnd()
        try file.write(contentsOf: text)
    }

    /// Same size, older date: Git has to read the file, through its filter if it has one.
    private func touchContents(_ path: String, _ text: String) throws {
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: path)
    }

    /// A repository with a linked copy whose only file uses the filter `name`.
    private func filtered(_ name: Data, marker: String) throws -> (WTSandbox, String) {
        let sb = try WTSandbox(), wt = sb.base + "/topic"
        try sb.write("asset", "one\n")
        try (Data("asset filter=".utf8) + name + Data("\n".utf8)).write(to: URL(fileURLWithPath: sb.repo + "/.gitattributes"))
        try sb.commit("asset")
        try sb.addWorktree(wt, branch: "topic")
        try appendConfig(Data("[filter \"".utf8) + name + Data("\"]\n\tclean = \"\(command(marker, sb))\"\n".utf8), sb.repo + "/.git")
        try touchContents(wt + "/asset", "two\n")
        return (sb, wt)
    }

    func testFilterNamesCannotEscapeTheScan() throws {
        for name in [Data("plain".utf8), Data("a=b".utf8), Data([0xff, 0xfe])] {
            let (sb, wt) = try filtered(name, marker: "clean")
            for pin in [false, true] {
                let scan = Core.scan(repoRoot: sb.repo, busyDirs: [], readOnly: true, pinInventory: pin)
                let node = try XCTUnwrap(WTCases.find(scan, wt))
                XCTAssertEqual(marks(sb), [], "\(name as NSData) pin \(pin)")
                if pin { XCTAssertNotNil(node.verificationProblem) }
                else { XCTAssertEqual(node.verdict, .unique); XCTAssertEqual(node.filterReview?.count, 1) }
            }
        }
    }

    /// `folder/lib` as a populated submodule whose own configuration has a filter.
    private func addSubmodule(_ folder: String, _ sb: WTSandbox) throws {
        let lib = folder + "/lib"
        try fm.createDirectory(atPath: lib, withIntermediateDirectories: true)
        try sb.git(["init", "-q", "-b", "main"], in: lib)
        try sb.write("code", "one\n", in: lib)
        try sb.write(".gitattributes", "* filter=sub\n", in: lib)
        try sb.commit("lib", in: lib)
        try sb.git(["update-index", "--add", "--cacheinfo", "160000," + sb.head(in: lib) + ",lib"], in: folder)
        try sb.git(["commit", "-q", "-m", "link"], in: folder)
        try appendConfig(Data("[filter \"sub\"]\n\tclean = \"\(command("sub", sb))\"\n".utf8), lib + "/.git")
        try touchContents(lib + "/code", "two\n")
    }

    func testSubmoduleConfigurationNeverRuns() throws {
        let sb = try WTSandbox(), wt = sb.base + "/topic"
        try sb.addWorktree(wt, branch: "topic")
        try addSubmodule(sb.repo, sb)
        try addSubmodule(wt, sb)
        try clearMarks(sb)
        let edited = Date().addingTimeInterval(3600)
        try fm.setAttributes([.modificationDate: edited], ofItemAtPath: sb.repo + "/lib")
        for preview in [true, false] {
            let main = Core.scanMainProject(repoRoot: sb.repo, activityOnly: preview)
            XCTAssertNil(main.error)
            XCTAssertEqual(try XCTUnwrap(main.lastActivity).timeIntervalSince(edited), 0, accuracy: 1)
        }
        XCTAssertEqual(marks(sb), [])
        let pinned = try XCTUnwrap(WTCases.find(Core.scan(repoRoot: sb.repo, busyDirs: [], readOnly: true), wt))
        XCTAssertTrue(WTCases.isForeign(pinned.verdict))
        XCTAssertNotNil(Core.remove(pinned, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true))
        XCTAssertTrue(wtExists(wt + "/lib/code"))
        XCTAssertEqual(marks(sb), [])
    }

    func testChangedSubmoduleKeepsItsDependencyFolder() throws {
        let sb = try WTSandbox(), cache = sb.repo + "/node_modules", dependency = cache + "/pkg"
        try fm.createDirectory(atPath: dependency, withIntermediateDirectories: true)
        try sb.git(["init", "-q", "-b", "main"], in: dependency)
        try sb.git(["commit", "-q", "--allow-empty", "-m", "base"], in: dependency)
        let lib = dependency + "/lib"
        try fm.createDirectory(atPath: lib, withIntermediateDirectories: true)
        try sb.git(["init", "-q", "-b", "main"], in: lib)
        try sb.write("code", "one\n", in: lib)
        try sb.commit("lib", in: lib)
        try sb.git(["update-index", "--add", "--cacheinfo", "160000," + sb.head(in: lib) + ",lib"], in: dependency)
        try sb.git(["commit", "-q", "-m", "link"], in: dependency)
        for repo in [dependency, lib] { try sb.git(["update-ref", "refs/remotes/origin/main", "HEAD"], in: repo) }
        XCTAssertEqual(Core.dependencyCache(cache), .none)
        try sb.write("code", "local work\n", in: lib)
        XCTAssertNotEqual(Core.dependencyCache(cache), .none)
    }

    func testAnotherAccountsRepositoryIsReadWithoutItsConfiguration() throws {
        let (sb, wt) = try filtered(Data("a=b".utf8), marker: "foreign")
        try addSubmodule(sb.repo, sb)
        try clearMarks(sb)
        setenv("GIT_TEST_ASSUME_DIFFERENT_OWNER", "1", 1)
        XCTAssertNotNil(Core.scan(repoRoot: sb.repo, busyDirs: [], readOnly: true, pinInventory: false).error, "Git's own check is active")
        WorktreeGit.ownerReader = { _ in 1 }
        let scan = Core.scan(repoRoot: sb.repo, busyDirs: [], readOnly: true, pinInventory: false)
        XCTAssertNil(scan.error)
        let node = try XCTUnwrap(WTCases.find(scan, wt))
        XCTAssertNotNil(node.otherOwner)
        XCTAssertEqual(node.verdict, .unique)
        _ = Core.scanMainProject(repoRoot: sb.repo, activityOnly: true)
        XCTAssertEqual(marks(sb), [])
    }

    func testConfigurationChangedDuringTheScanHasNoEffect() throws {
        let sb = try WTSandbox(), wt = sb.base + "/topic"
        try sb.write("asset", "one\n")
        try sb.write(".gitattributes", "asset filter=late\n")
        try sb.commit("asset")
        try sb.addWorktree(wt, branch: "topic")
        try touchContents(wt + "/asset", "two\n")
        let config = URL(fileURLWithPath: sb.repo + "/.git/config")
        let quiet = try Data(contentsOf: config)
        let changed = quiet + Data("[filter \"late\"]\n\tclean = \"\(command("late", sb))\"\n".utf8)
        let done = DispatchSemaphore(value: 0), lock = NSLock()
        var stop = false
        Thread.detachNewThread {
            while !lock.withLock({ stop }) {
                for version in [quiet, changed] { try? version.write(to: config, options: .atomic); usleep(4000) }
            }
            done.signal()
        }
        for _ in 0..<30 { _ = Core.scan(repoRoot: sb.repo, busyDirs: [], readOnly: true, pinInventory: false) }
        lock.withLock { stop = true }
        done.wait()
        XCTAssertEqual(marks(sb), [])
    }

    func testComparingFilesNeedsAnIsolatedConfiguration() throws {
        let sb = try WTSandbox()
        for args in [["status"], ["-c", "a.b=c", "diff", "HEAD"], ["worktree", "add", sb.base + "/new"]] {
            XCTAssertNotEqual(WorktreeGit.readText(args, cwd: sb.repo).status, 0)
        }
        XCTAssertFalse(wtExists(sb.base + "/new"))
    }

    private func deletable() throws -> (WTSandbox, String) {
        let sb = try WTSandbox(), wt = sb.base + "/topic"
        try sb.addWorktree(wt, branch: "topic")
        try sb.write("draft", "unsaved", in: wt)
        return (sb, wt)
    }

    func testConfiguredHooksNeverRunDuringDeletion() throws {
        let (sb, wt) = try deletable()
        for name in ["plain", "a=b"] {
            for event in ["reference-transaction", "post-index-change"] {
                try appendConfig(Data("[hook \"\(name)-\(event)\"]\n\tevent = \(event)\n\tcommand = \"\(command(event, sb, then: ":"))\"\n".utf8), sb.repo + "/.git")
            }
        }
        try sb.git(["update-ref", "refs/test/probe", "HEAD"])
        try XCTSkipIf(marks(sb).isEmpty, "this Git has no configured hooks")
        try clearMarks(sb)
        XCTAssertNil(Core.remove(try WTCases.node(sb, wt), repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true))
        XCTAssertFalse(wtExists(wt))
        XCTAssertEqual(marks(sb), [])
    }

    func testHookThatCannotBeNamedKeepsTheCopy() throws {
        let (sb, wt) = try deletable()
        try appendConfig(Data("[hook \"".utf8) + Data([0xff]) + Data("\"]\n\tevent = reference-transaction\n\tcommand = \"\(command("raw", sb, then: ":"))\"\n".utf8), sb.repo + "/.git")
        XCTAssertNotNil(Core.remove(try WTCases.node(sb, wt), repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true))
        XCTAssertEqual(WTCases.text(wt + "/draft"), "unsaved")
        XCTAssertEqual(marks(sb), [])
    }

    func testBackupCheckIgnoresAlternateRefsCommand() throws {
        let (sb, wt) = try deletable()
        try appendConfig(Data("[core]\n\talternateRefsCommand = \"\(command("alternate", sb, then: ":"))\"\n".utf8), sb.repo + "/.git")
        XCTAssertNil(Core.remove(try WTCases.node(sb, wt), repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true))
        XCTAssertFalse(wtExists(wt))
        XCTAssertEqual(marks(sb), [])
    }

    func testRestoreRunsNoHookScript() throws {
        let (sb, wt) = try deletable()
        XCTAssertNil(Core.remove(try WTCases.node(sb, wt), repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true))
        let hook = sb.repo + "/.git/hooks/reference-transaction"
        try fm.createDirectory(atPath: sb.repo + "/.git/hooks", withIntermediateDirectories: true)
        try "#!/bin/sh\n\(command("script", sb)) >/dev/null\nexit 1\n".write(toFile: hook, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook)
        let backups = CleanupBackups.list(repos: [sb.repo], trashLog: URL(fileURLWithPath: sb.base + "/log"))
        let branch = try CleanupBackups.restoreAsBranch(XCTUnwrap(backups.first { $0.kind == .work })).get()
        XCTAssertEqual(marks(sb), [])
        try fm.removeItem(atPath: hook)
        XCTAssertEqual(try sb.git(["show", branch + ":draft"]), "unsaved")
    }

    func testConfirmationReadLeavesTheIndexAlone() throws {
        let sb = try WTSandbox(), wt = sb.base + "/topic"
        try sb.addWorktree(wt, branch: "topic")
        try sb.write("README.md", "changed\n", in: wt)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: wt + "/Sources/App.swift")
        let index = sb.repo + "/.git/worktrees/topic/index"
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: index)
        let before = try Data(contentsOf: URL(fileURLWithPath: index))
        _ = try WTCases.node(sb, wt)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: index)), before)
        XCTAssertEqual(Core.modificationTime(index), 1_700_000_000)
    }
}
