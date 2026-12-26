import XCTest
@testable import Cala

/// What removal does with a rewritten index, hard links and unusual files. Real repositories in a temporary folder.
final class WorktreeCoreBehaviorTests: XCTestCase {
    private typealias Core = WorktreeCleanupCore

    override func tearDown() {
        Core.beforeSnapshotVerification = nil
        WTSandbox.cleanupAll()
        super.tearDown()
    }

    private func copy() throws -> (WTSandbox, String) {
        let sb = try WTSandbox(), wt = sb.base + "/topic"
        try sb.addWorktree(wt, branch: "topic")
        return (sb, wt)
    }

    private func index(_ sb: WTSandbox, _ wt: String) throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: sb.git(["rev-parse", "--absolute-git-dir"], in: wt) + "/index"))
    }

    /// An editor saves the same bytes, then `git status` stores the new file time in the index.
    private func refreshIndex(_ sb: WTSandbox, _ wt: String) throws {
        let before = try index(sb, wt)
        try sb.git(["update-index", "--refresh"], in: wt)
        var times = [timeval(tv_sec: 1_700_000_000, tv_usec: 0), timeval(tv_sec: 1_700_000_000, tv_usec: 0)]
        XCTAssertEqual(utimes(wt + "/README.md", &times), 0)
        try sb.git(["status"], in: wt)
        XCTAssertNotEqual(try index(sb, wt), before, "the fixture must rewrite the index")
    }

    func testIndexRefreshedByGitStatusDoesNotKeepTheWorktree() throws {
        let (sb, wt) = try copy()
        let node = try WTCases.node(sb, wt), admin = try XCTUnwrap(node.adminPath)
        try refreshIndex(sb, wt)
        XCTAssertNil(Core.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: []))
        XCTAssertFalse(wtExists(wt))
        XCTAssertFalse(wtExists(admin), "the registration is removed too")
    }

    func testIndexRefreshedDuringTheBackupDoesNotKeepTheWorktree() throws {
        let (sb, wt) = try copy()
        let node = try WTCases.node(sb, wt), admin = try XCTUnwrap(node.adminPath)
        var warnings = [String]()
        let issue = Core.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], afterPublish: { _ in
            let before = try self.index(sb, wt)
            // Rewrites the index without touching any file of the copy.
            try sb.git(["update-index", "--index-version", "4"], in: wt)
            XCTAssertNotEqual(try self.index(sb, wt), before)
        }, warnings: { warnings.append($0) })
        XCTAssertNil(issue)
        XCTAssertEqual(warnings, [])
        XCTAssertFalse(wtExists(wt))
        XCTAssertFalse(wtExists(admin))
    }

    func testRealIndexChangesStillKeepTheWorktree() throws {
        let changes: [(String, (WTSandbox, String) throws -> Void)] = [
            ("staged content", { sb, wt in
                try sb.write("README.md", "staged only\n", in: wt)
                try sb.git(["add", "README.md"], in: wt)
            }),
            ("staged mode", { sb, wt in try sb.git(["update-index", "--chmod=+x", "README.md"], in: wt) }),
            ("unstaged file", { sb, wt in try sb.git(["rm", "-q", "--cached", "README.md"], in: wt) }),
            ("skip-worktree", { sb, wt in try sb.git(["update-index", "--skip-worktree", "README.md"], in: wt) }),
            ("assume-unchanged", { sb, wt in try sb.git(["update-index", "--assume-unchanged", "README.md"], in: wt) }),
            ("intent to add", { sb, wt in
                try sb.write("new", "", in: wt)
                try sb.git(["add", "-N", "new"], in: wt)
            }),
            ("another HEAD", { sb, wt in try sb.git(["checkout", "-q", "--detach"], in: wt) }),
        ]
        for (name, change) in changes {
            let (sb, wt) = try copy()
            let node = try WTCases.node(sb, wt)
            try change(sb, wt)
            XCTAssertFalse(Core.matchesScan(node), name)
            XCTAssertNotNil(Core.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: []), name)
            XCTAssertTrue(wtExists(wt + "/README.md"), name)
        }
    }

    func testHardLinksInsideTheTreeAreCreditedOnce() throws {
        let (sb, wt) = try copy()
        let size = 1 << 20, files = 40
        // Several folders, so four workers unlink names of the same file at once.
        for i in 0..<files { try sb.write("node_modules/a0/f\(i)", String(repeating: "x", count: size), in: wt) }
        for folder in 1..<8 {
            try FileManager.default.createDirectory(atPath: wt + "/node_modules/a\(folder)", withIntermediateDirectories: true)
            for i in 0..<files {
                XCTAssertEqual(link(wt + "/node_modules/a0/f\(i)", wt + "/node_modules/a\(folder)/f\(i)"), 0)
            }
        }
        // One name of this file stays outside: deleting the copy frees none of it.
        try sb.write("outside", String(repeating: "y", count: 8 * size), in: sb.base)
        XCTAssertEqual(link(sb.base + "/outside", wt + "/node_modules/a0/shared"), 0)
        let node = try WTCases.node(sb, wt)
        var freed: Int64 = 0
        XCTAssertNil(Core.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true,
                                 recordDeletedBytes: { freed += $0 }))
        XCTAssertGreaterThanOrEqual(freed, Int64(files * size))
        XCTAssertLessThan(freed, Int64((files + 1) * size))
        XCTAssertTrue(wtExists(sb.base + "/outside"))
    }

    /// The saved tree holds the exact bytes on disk, whatever the attributes say.
    func testBackupKeepsRawBytesOfUnusualFiles() throws {
        for format in ["sha1", "sha256"] {
            let sb = try WTSandbox(withRepo: false), wt = sb.base + "/topic"
            try sb.git(["init", "-q", "-b", "main", "--object-format=" + format])
            try sb.git(["config", "core.autocrlf", "true"])
            try sb.write(".gitattributes", "*.lfs filter=lfs -text\n*.txt text eol=crlf\n*.up filter=upper\n*.utf16 text working-tree-encoding=UTF-16\n")
            try sb.write("same.txt", "a\r\nb\r\n")
            try sb.commit("base")
            try sb.addWorktree(wt, branch: "topic")
            let files: [String: Data] = [
                "line\nbreak": Data("newline in name".utf8), "\"quoted\"": Data("q".utf8), "tab\there": Data("t".utf8),
                "crlf.txt": Data("a\r\nb\nc\r".utf8), "big.lfs": Data("raw lfs bytes".utf8), "x.up": Data("lower".utf8),
                "wide.utf16": Data([0xff, 0xfe, 0x61, 0]), "empty": Data(), "binary": Data((0...255).map { UInt8($0) }),
                "año/ñ": Data("accents".utf8), "large": Data(repeating: 7, count: 700_001),
            ]
            for (name, bytes) in files {
                if name.contains("/") { XCTAssertEqual(mkdir(wt + "/" + name.split(separator: "/")[0], 0o755), 0) }
                // Foundation decomposes accents in a path. Keep the name as written.
                let file = try XCTUnwrap(fopen(wt + "/" + name, "wb"))
                XCTAssertEqual(bytes.withUnsafeBytes { fwrite($0.baseAddress, 1, $0.count, file) }, bytes.count)
                fclose(file)
            }
            XCTAssertEqual(symlink("missing\ntarget", wt + "/link"), 0)
            XCTAssertEqual(chmod(wt + "/binary", 0o755), 0)
            let ids = try files.keys.reduce(into: [String: String]()) { ids, name in
                ids[name] = try sb.git(["hash-object", "--no-filters", "--", wt + "/" + name])
            }
            // The scan reads its own way (see the obstacle and filter tests). Only the backup is under test.
            var node = try XCTUnwrap(Core.scan(repoRoot: sb.repo, busyDirs: [], readOnly: true, pinInventory: false).roots.first)
            Core.previewDeletion(&node, isCancelled: { false })
            XCTAssertNotNil(node.pinnedInventory, format)
            var ref = ""
            let issue = Core.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedUnverified: true,
                                    approvedLoss: true, afterPublish: { ref = $0 })
            XCTAssertNil(issue, format)
            XCTAssertFalse(wtExists(wt), format)
            var saved = [String: String]()
            for record in try sb.git(["ls-tree", "-rz", ref]).split(separator: "\0") {
                let parts = record.split(separator: "\t", maxSplits: 1)
                saved[String(parts[1])] = String(parts[0].split(separator: " ")[2])
            }
            for (name, id) in ids { XCTAssertEqual(saved[name], id, name.debugDescription) }
            XCTAssertEqual(wtRun("/usr/bin/git", ["cat-file", "blob", ref + ":link"], cwd: sb.repo).out, "missing\ntarget")
            XCTAssertTrue(try sb.git(["ls-tree", ref, "binary"]).hasPrefix("100755 "))
        }
    }

    func testBackupStoresManyFilesWithFewGitProcesses() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CALA_CLEANUP_TIMING"] == "1", "needs the timing counters")
        let sb = try WTSandbox(), wt = sb.base + "/topic"
        for i in 0..<400 { try sb.write("src/\(i)", "file \(i)") }
        try sb.commit("files")
        try sb.addWorktree(wt, branch: "topic")
        for i in 0..<100 { try sb.write("src/\(i)", "changed \(i)", in: wt) }
        let node = try WTCases.node(sb, wt)
        _ = CleanupTiming.drain()
        XCTAssertNil(Core.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: []))
        let line = CleanupTiming.drain().first { $0.hasPrefix("git hash-object") } ?? ""
        XCTAssertTrue(line.contains("(1 calls)"), line)
    }
}
