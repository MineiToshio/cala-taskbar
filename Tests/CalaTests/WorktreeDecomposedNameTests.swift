import XCTest
@testable import Cala

/// Finder and Foundation write "ñ" as "n" plus a combining tilde. Git lists the same file with a single "ñ" unless
/// core.precomposeunicode is off. Such a copy has to be deleted like any other, and come back whole.
final class WorktreeDecomposedNameTests: XCTestCase {
    private typealias Core = WorktreeCleanupCore

    override func tearDown() { WTSandbox.cleanupAll(); super.tearDown() }

    private enum Pin: CaseIterable { case window, scan, manual }

    /// Writes through C, which keeps the bytes of the name.
    private func write(_ name: String, _ text: String, in root: String) throws {
        var folder = root
        for part in name.utf8.split(separator: 47).dropLast() {
            folder += "/" + String(decoding: part, as: UTF8.self)
            XCTAssertTrue(mkdir(folder, 0o755) == 0 || errno == EEXIST, folder)
        }
        let file = try XCTUnwrap(fopen(root + "/" + name, "wb"), name)
        XCTAssertGreaterThanOrEqual(fputs(text, file), 0)
        fclose(file)
    }

    private func names(_ sb: WTSandbox, _ args: [String], in root: String) -> Set<Data> {
        let out = WorktreeGit.readData(args, cwd: root)
        XCTAssertEqual(out.status, 0)
        return Set(out.out.split(separator: 0).map { Data($0) })
    }

    private func node(_ sb: WTSandbox, _ pin: Pin, line: UInt = #line) throws -> WorktreeNode {
        var node = try XCTUnwrap(Core.scan(repoRoot: sb.repo, busyDirs: [], readOnly: true, pinInventory: false).roots.first)
        XCTAssertNil(node.deletionObstacle, line: line)
        if pin == .window { XCTAssertNotNil(Core.previewWorktree(&node, isCancelled: { false }), "preview", line: line) }
        let preview = node.ignoredPaths
        if pin == .manual { Core.pinForDeletion(&node) } else { Core.previewDeletion(&node, isCancelled: { false }) }
        XCTAssertNotNil(node.pinnedInventory, "\(pin)", line: line)
        if pin == .window { XCTAssertEqual(node.ignoredPaths, preview, line: line) }
        return node
    }

    private func delete(_ node: WorktreeNode, _ sb: WTSandbox, line: UInt = #line) throws -> CalaBackup {
        var ref = ""
        XCTAssertNil(Core.remove(node, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedUnverified: true,
                                 approvedLoss: true, afterPublish: { ref = $0 }), line: line)
        XCTAssertFalse(wtExists(node.path), line: line)
        return try XCTUnwrap(CleanupBackups.list(repos: [sb.repo], trashLog: URL(fileURLWithPath: sb.base + "/records"))
            .first { $0.ref == ref }, line: line)
    }

    private let tracked = "documentacio\u{301}n/disen\u{303}o.txt", edited = "pin\u{303}ata.txt"
    private let untracked = "sen\u{303}ales/an\u{303}o.txt", leading = "\u{303}suelto.txt"
    private let ignored = ["nin\u{303}o.local.txt", "node_modules/cig\u{308}en\u{303}a/i.js", "compilacio\u{301}n/\u{301}x.o"]

    func testDecomposedNamesAreDeletedAndComeBack() throws {
        for compose in ["true", "false"] {
            for pin in Pin.allCases {
                let sb = try WTSandbox(), wt = sb.base + "/copia-n\u{303}"
                try sb.git(["config", "core.precomposeunicode", compose])
                try write(".gitignore", "node_modules/\n*.local.*\ncompilaci\u{f3}n/\ncompilacio\u{301}n/\n", in: sb.repo)
                try write(tracked, "tracked", in: sb.repo)
                try write(edited, "before", in: sb.repo)
                try sb.commit("names")
                XCTAssertEqual(mkdir(wt, 0o755), 0)
                try sb.git(["worktree", "add", "-q", "-b", "topic", wt])
                // Files an app saves again are decomposed on disk, whatever name Git has for them.
                for (name, text) in [(tracked, "tracked"), (edited, "after")] {
                    XCTAssertEqual(unlink(wt + "/" + name), 0)
                    if name.contains("/") { XCTAssertEqual(rmdir(wt + "/documentacio\u{301}n"), 0) }
                    try write(name, text, in: wt)
                }
                for name in [untracked, leading] { try write(name, "new " + name, in: wt) }
                for name in ignored { try write(name, "ignored", in: wt) }
                let listed = names(sb, ["ls-files", "--cached", "--others", "--exclude-standard", "-z"], in: wt)

                let copy = try node(sb, pin)
                XCTAssertEqual(copy.ignoredPaths, Set(ignored.map { Data($0.utf8) }), "\(compose) \(pin)")
                let backup = try delete(copy, sb)
                XCTAssertEqual(names(sb, ["ls-tree", "-rz", "--name-only", backup.ref], in: sb.repo), listed, "\(compose) \(pin)")

                let back = sb.base + "/vuelta"
                XCTAssertEqual(try CleanupBackups.restoreWorktree(backup, at: back).get(), back)
                for (name, text) in [(tracked, "tracked"), (edited, "after"), (untracked, "new " + untracked), (leading, "new " + leading)] {
                    XCTAssertEqual(WTCases.text(back + "/" + name), text, "\(compose) \(pin) \(name)")
                }
                XCTAssertEqual(try sb.git(["status", "--porcelain"], in: back), "", "\(compose) \(pin)")
            }
        }
    }

    /// A repository made on Linux can name a file with the combining form, or hold both forms as two files. This Mac
    /// keeps one file for both.
    func testNamesCommittedElsewhereAreDeletedAndComeBack() throws {
        for twins in [false, true] {
            for pin in Pin.allCases {
                let sb = try WTSandbox(), wt = sb.base + "/topic"
                try sb.git(["config", "core.precomposeunicode", "false"])
                let one = try sb.git(["rev-parse", "HEAD:README.md"]), two = try sb.git(["rev-parse", "HEAD:Sources/App.swift"])
                try sb.git(["update-index", "--add", "--cacheinfo", "100644,\(one),an\u{303}o.txt"])
                if twins { try sb.git(["update-index", "--add", "--cacheinfo", "100644,\(two),a\u{f1}o.txt"]) }
                try sb.git(["commit", "-q", "-m", "elsewhere"])
                try sb.git(["config", "core.precomposeunicode", "true"])
                try sb.addWorktree(wt, branch: "topic")
                try write("an\u{303}o.txt", "only here", in: wt)
                let backup = try delete(node(sb, pin), sb)
                let saved = names(sb, ["ls-tree", "-rz", "--name-only", backup.ref], in: sb.repo)
                XCTAssertTrue(saved.contains(Data("an\u{303}o.txt".utf8)), "\(twins) \(pin)")
                for name in saved where name.starts(with: "a".utf8) {
                    XCTAssertEqual(WorktreeGit.readData(["cat-file", "blob", backup.ref + ":" + String(decoding: name, as: UTF8.self)],
                                                        cwd: sb.repo).out, Data("only here".utf8), "\(twins) \(pin)")
                }
                let back = sb.base + "/back"
                XCTAssertEqual(try CleanupBackups.restoreWorktree(backup, at: back).get(), back)
                XCTAssertEqual(WTCases.text(back + "/an\u{303}o.txt"), "only here")
            }
        }
    }

    /// Reading names loosely must not let a change go unseen.
    func testDecomposedFileChangedAfterTheScanIsKept() throws {
        let sb = try WTSandbox(), wt = sb.base + "/topic"
        try sb.addWorktree(wt, branch: "topic")
        try write(untracked, "one", in: wt)
        let copy = try node(sb, .scan)
        XCTAssertNotNil(Core.remove(copy, repoRoot: sb.repo, confirmed: true, busyDirs: [], approvedLoss: true,
                                    beforeFirstUnlink: nil, afterPublish: { _ in try self.write(self.untracked, "two", in: wt) }))
        XCTAssertEqual(WTCases.text(wt + "/" + untracked), "two")
    }
}
