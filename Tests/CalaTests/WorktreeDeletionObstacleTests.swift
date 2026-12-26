import XCTest
@testable import Cala

/// The scan names what removal would refuse, with the same function and the same words.
final class WorktreeDeletionObstacleTests: XCTestCase {
    private typealias Core = WorktreeCleanupCore

    override func tearDown() {
        WTSandbox.cleanupAll()
        super.tearDown()
    }

    private func fixture(_ kind: String) throws -> (WTSandbox, String) {
        var sb = try WTSandbox()
        if kind == "submodule" {
            let other = try WTSandbox()
            try sb.git(["-c", "protocol.file.allow=always", "submodule", "add", "-q", other.repo, "sub"])
            try sb.commit("sub")
        }
        if kind == "shallow" || kind == "partial" {
            try sb.write("b", "2")
            try sb.commit("two")
            try sb.git(["config", "uploadpack.allowFilter", "true"])
            let origin = sb
            sb = try WTSandbox(withRepo: false)
            try FileManager.default.removeItem(atPath: sb.repo)
            try sb.git(["clone", "-q"] + (kind == "shallow" ? ["--depth", "1"] : ["--filter=blob:none"])
                       + ["file://" + origin.repo, sb.repo], in: sb.base)
        }
        if kind == "bare" {
            let origin = sb
            sb = try WTSandbox(withRepo: false)
            try FileManager.default.removeItem(atPath: sb.repo)
            try sb.git(["clone", "-q", "--bare", origin.repo, sb.repo], in: sb.base)
        }
        let wt = sb.base + "/topic"
        try sb.addWorktree(wt, branch: "topic")
        switch kind {
        case "replace":
            try sb.write("z", "z")
            try sb.commit("z")
            try sb.git(["replace", "HEAD", "HEAD~1"])
        case "grafts": try sb.write(".git/info/grafts", "")
        case "alternates":
            try FileManager.default.createDirectory(atPath: sb.base + "/alt", withIntermediateDirectories: true)
            try sb.write(".git/objects/info/alternates", sb.base + "/alt\n")
        case "redirected":
            try FileManager.default.moveItem(atPath: sb.repo + "/.git/objects/info", toPath: sb.base + "/info")
            XCTAssertEqual(symlink(sb.base + "/info", sb.repo + "/.git/objects/info"), 0)
        case "conflict", "rebase":
            try sb.write("README.md", "one\n", in: wt)
            try sb.commit("one", in: wt)
            try sb.write("README.md", "two\n")
            try sb.commit("two")
            XCTAssertNotEqual(wtRun("/usr/bin/git", [kind == "rebase" ? "rebase" : "merge", "main"], cwd: wt).status, 0)
        case "unknown":
            try sb.write("other-tool", "?", in: sb.git(["rev-parse", "--absolute-git-dir"], in: wt))
        default: break
        }
        return (sb, wt)
    }

    func testScanAndRemovalShareEveryObstacle() throws {
        let cases: [(String, WorktreeDeletionObstacle?)] = [
            ("control", nil), ("shallow", .shallow), ("partial", .partialClone), ("replace", .replacedHistory),
            ("grafts", .replacedHistory), ("alternates", .sharedObjects), ("redirected", .storage), ("bare", .layout),
            ("submodule", .submodules), ("conflict", .conflicts), ("rebase", .gitData("rebase-merge")),
            ("unknown", .gitData("other-tool")),
        ]
        for (kind, expected) in cases {
            let (sb, wt) = try fixture(kind)
            for pinned in [false, true] {
                let scan = Core.scan(repoRoot: sb.repo, busyDirs: [], readOnly: true, pinInventory: pinned)
                let node = try XCTUnwrap(scan.roots.first { $0.path == wt }, kind)
                XCTAssertEqual(node.deletionObstacle, expected, "\(kind) pinned=\(pinned)")
            }
            guard let expected else { continue }
            XCTAssertFalse(expected.text.isEmpty)
            // Removal reaches the same answer from a copy whose scan missed it.
            var node = try XCTUnwrap(Core.scan(repoRoot: sb.repo, busyDirs: []).roots.first { $0.path == wt })
            node.deletionObstacle = nil
            guard node.pinnedInventory != nil else { continue }
            let issue = Core.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedUnverified: true, approvedLoss: true)
            XCTAssertEqual(issue, node.name + ": " + expected.text, kind)
            XCTAssertTrue(wtExists(wt + "/README.md"), kind)
        }
    }

    /// The window previews a row at scan time and pins it again before deleting. `git status` may run in between.
    func testPinAfterAnIndexRefreshIsTheSameRegistration() throws {
        let sb = try WTSandbox(), wt = sb.base + "/topic"
        try sb.addWorktree(wt, branch: "topic")
        var preview = try XCTUnwrap(Core.scan(repoRoot: sb.repo, busyDirs: [], readOnly: true, pinInventory: false).roots.first)
        XCTAssertNotNil(Core.previewWorktree(&preview, isCancelled: { false }))
        func pinned() -> WorktreeNode {
            var node = preview
            Core.previewDeletion(&node, isCancelled: { false })
            return node
        }
        try sb.git(["update-index", "--index-version", "4"], in: wt)
        let refreshed = pinned()
        XCTAssertNotEqual(refreshed.adminInventory, preview.adminInventory)
        XCTAssertTrue(Core.sameRegistration(refreshed.adminInventory, preview.adminInventory))
        XCTAssertNil(Core.remove(refreshed, repoRoot: sb.repo, confirmed: true, busyDirs: [], beforeDelete: {
            throw WorktreeCleanupError(message: "stop")
        }).flatMap { $0 == "topic: stop" ? nil : $0 })
        try sb.write("README.md", "staged only", in: wt)
        try sb.git(["add", "README.md"], in: wt)
        XCTAssertFalse(Core.sameRegistration(pinned().adminInventory, preview.adminInventory))
        XCTAssertFalse(Core.sameRegistration(nil, nil))
    }

    func testObstaclesHaveTextInBothLanguages() {
        let all: [WorktreeDeletionObstacle] = [.shallow, .partialClone, .replacedHistory, .sharedObjects, .storage, .layout,
                                               .submodules, .conflicts, .gitData("rebase-merge"), .gitData("x")]
        XCTAssertEqual(Set(all.map(\.text)).count, all.count)
        XCTAssertTrue(all.allSatisfy { $0.localizedDescription == $0.text })
    }

    /// Every id computed here is the one Git gives the same bytes.
    func testBlobIDsMatchGit() throws {
        for format in ["sha1", "sha256"] {
            let sb = try WTSandbox(withRepo: false)
            try sb.git(["init", "-q", "--object-format=" + format])
            let sizes = [0, 1, 63, 64, 65, 65_535, 262_143, 262_144, 262_145, 1_000_003]
            for size in sizes {
                let data = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) })
                let path = sb.base + "/blob"
                try data.write(to: URL(fileURLWithPath: path))
                let id = try sb.git(["hash-object", "--no-filters", path])
                let fd = open(path, O_RDONLY)
                defer { close(fd) }
                XCTAssertEqual(GitFormat.blobID(data, sha256: format == "sha256"), id)
                XCTAssertEqual(GitFormat.blobID(of: fd, size: Int64(size), sha256: format == "sha256"), id)
                XCTAssertNil(GitFormat.blobID(of: fd, size: Int64(size + 1), sha256: false), "a file that shrank")
            }
        }
    }

    func testIndexMeaningIgnoresOnlyFileTimesAndCaches() throws {
        for format in ["sha1", "sha256"] {
            let sb = try WTSandbox(withRepo: false), sha256 = format == "sha256"
            try sb.git(["init", "-q", "-b", "main", "--object-format=" + format])
            for i in 0..<40 { try sb.write("dir\(i % 3)/" + String(repeating: "n", count: i) + "x", "\(i)") }
            try sb.write("long/" + Array(repeating: String(repeating: "p", count: 200), count: 4).joined(separator: "/"), "deep")
            for round in 0..<30 { try sb.write("long/" + Array(repeating: String(repeating: "q", count: 150), count: 5).joined(separator: "/") + "\(round)", "v") }
            try sb.git(["add", "-A"])
            func index() throws -> Data { try Data(contentsOf: URL(fileURLWithPath: sb.repo + "/.git/index")) }
            func meaning() throws -> Data? { GitFormat.indexMeaning(try index(), sha256: sha256) }
            let original = try XCTUnwrap(meaning())
            for version in ["4", "3", "2"] {
                try sb.git(["update-index", "--index-version", version])
                XCTAssertEqual(try meaning(), original, "version " + version)
            }
            try sb.git(["commit", "-q", "-m", "base"]) // Adds the tree cache.
            try sb.git(["update-index", "--untracked-cache"])
            try sb.git(["status"])
            XCTAssertEqual(try meaning(), original)
            for flag in ["--skip-worktree", "--assume-unchanged"] {
                try sb.git(["update-index", flag, "dir0/x"])
                XCTAssertNotEqual(try meaning(), original, flag)
                try sb.git(["update-index", flag.replacingOccurrences(of: "--", with: "--no-"), "dir0/x"])
                XCTAssertEqual(try meaning(), original)
            }
            // An empty staged file and an intent to add one list the same mode and id.
            try sb.write("new", "")
            try sb.git(["add", "-N", "new"])
            let intent = try XCTUnwrap(meaning())
            try sb.git(["add", "new"])
            XCTAssertNotEqual(try meaning(), intent)
            let data = try index()
            for cut in [0, 11, 40, data.count / 2, data.count - 1] {
                XCTAssertNil(GitFormat.indexMeaning(data.prefix(cut), sha256: sha256), "cut at \(cut)")
            }
            try sb.git(["update-index", "--split-index"])
            try sb.write("dir0/x", "again")
            try sb.git(["add", "dir0/x"])
            XCTAssertNil(try meaning(), "a split index keeps entries elsewhere")
        }
    }
}
