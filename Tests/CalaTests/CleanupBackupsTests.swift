import Foundation
import XCTest
@testable import Cala

final class CleanupBackupsTests: XCTestCase {
    override func tearDown() {
        WTSandbox.cleanupAll()
        super.tearDown()
    }

    private func installRef(_ name: String, in sb: WTSandbox, commit: String = "HEAD") throws -> String {
        let sha = try sb.git(["rev-parse", commit])
        let ref = "refs/cala-backups/" + name + "-" + sha.prefix(8)
        try sb.git(["update-ref", ref, sha])
        return ref
    }

    private func list(_ sb: WTSandbox) -> [CalaBackup] {
        CleanupBackups.list(repos: [sb.repo], trashLog: URL(fileURLWithPath: sb.base + "/records"))
    }

    func testListKinds() throws {
        let sb = try WTSandbox()
        let log = URL(fileURLWithPath: sb.base + "/records")
        try WorktreeTrashLog.add(.init(path: sb.base + "/gone", repo: sb.repo, date: Date()), to: log)
        for suffix in ["", "-changes", "-reflog", "-work"] { _ = try installRef("my-copy" + suffix, in: sb) }
        try sb.git(["update-ref", "refs/cala-backups/unknown", "HEAD"])
        let refs = CleanupBackups.list(repos: [], trashLog: log)
        XCTAssertEqual(Set(refs.map(\.kind)), [.orphan, .reflog, .work, .legacyChanges])
        XCTAssertEqual(Set(refs.map(\.name)), ["my-copy"])
        XCTAssertEqual(CleanupBackups.list(repos: [sb.repo, sb.repo], trashLog: log), refs)
    }

    func testRestoreBranchNeverOverwrites() throws {
        let sb = try WTSandbox()
        _ = try installRef("copy-work", in: sb)
        let backup = try XCTUnwrap(list(sb).first)
        let base = "cala/restaurado-copy-" + backup.sha.prefix(8)
        try sb.write("new", "later")
        try sb.commit("later")
        let later = try sb.head(in: sb.repo)
        try sb.git(["branch", base, later])
        XCTAssertEqual(try CleanupBackups.restoreAsBranch(backup).get(), base + "-2")
        XCTAssertEqual(try sb.git(["rev-parse", base]), later)
        XCTAssertEqual(try sb.git(["rev-parse", base + "-2"]), backup.sha)
        try sb.git(["update-ref", backup.ref, later])
        XCTAssertThrowsError(try CleanupBackups.restoreAsBranch(backup).get())
    }

    func testLegacyStashRestore() throws {
        let sb = try WTSandbox()
        let initial = try sb.head(in: sb.repo)
        try sb.write("README.md", "legacy work")
        let sha = try sb.git(["stash", "create"])
        _ = try installRef("copy-changes", in: sb, commit: sha)
        let branch = try CleanupBackups.restoreAsBranch(XCTUnwrap(list(sb).first)).get()
        XCTAssertEqual(try sb.git(["show", branch + ":README.md"]), "legacy work")
        XCTAssertEqual(try sb.git(["show", "-s", "--format=%P", branch]), initial)
        XCTAssertEqual(try sb.head(in: sb.repo), initial)
    }

    func testRestoreWorktreeRequiresUnusedPath() throws {
        let sb = try WTSandbox()
        _ = try installRef("original-work", in: sb)
        let b = try XCTUnwrap(list(sb).first)
        let path = sb.base + "/restored"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
        XCTAssertThrowsError(try CleanupBackups.restoreWorktree(b, at: path).get())
        try FileManager.default.removeItem(atPath: path)
        XCTAssertEqual(try CleanupBackups.restoreWorktree(b, at: path).get(), path)
        XCTAssertEqual(try sb.head(in: path), b.sha)
    }

    func testPutBackRefusesExistingPath() throws {
        let sb = try WTSandbox()
        let trash = sb.base + "/trash/item", dest = sb.base + "/back"
        try sb.write("file", "only copy", in: trash)
        let record = WorktreeTrashRecord(path: dest, repo: sb.repo, trashPath: trash, date: Date())
        try FileManager.default.createDirectory(atPath: dest, withIntermediateDirectories: false)
        XCTAssertNotNil(CleanupBackups.putBack(record, fileExists: wtExists))
        try FileManager.default.removeItem(atPath: dest)
        try FileManager.default.createSymbolicLink(atPath: dest, withDestinationPath: sb.base + "/absent")
        XCTAssertNotNil(CleanupBackups.putBack(record, fileExists: wtExists))
        XCTAssertTrue(wtExists(trash + "/file"))
        try FileManager.default.removeItem(atPath: dest)
        XCTAssertNil(CleanupBackups.putBack(record, fileExists: wtExists))
        XCTAssertEqual(try String(contentsOfFile: dest + "/file"), "only copy")
    }

    func testFXPrefReader() {
        XCTAssertTrue(CleanupBackups.trashAutoEmpties { true })
        XCTAssertFalse(CleanupBackups.trashAutoEmpties { false })
        XCTAssertFalse(CleanupBackups.trashAutoEmpties { nil })
        XCTAssertFalse(CleanupBackups.trashAutoEmpties { "false" })
    }
}
