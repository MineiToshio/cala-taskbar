import Darwin
import XCTest
@testable import Cala

final class CleanupFSRemovalTests: XCTestCase {
    private func pinned(_ fixture: CacheSourceFixture, _ roots: [String]) throws -> CleanupContext {
        var ctx = fixture.context()
        var entries: [String: CleanupFS.Identity] = [:]
        for root in roots {
            entries.merge(try XCTUnwrap(CleanupFS.cacheInventory(root, ctx) { _, _ in true })) { a, _ in a }
        }
        ctx.approvedEntries = entries
        return ctx
    }

    func testStrayFileDoesNotDisableParallelDeletion() throws {
        let fixture = try CacheSourceFixture()
        let root = try fixture.directory("cache/node_modules")
        for i in 0..<64 { for j in 0..<4 { try fixture.file("cache/node_modules/p\(i)/\(j)") } }
        try fixture.file("cache/node_modules/.package-lock.json")
        let approved = try XCTUnwrap(pinned(fixture, [root]).approvedEntries)
        let fd = open(root, O_RDONLY | O_DIRECTORY)
        defer { close(fd) }
        let lock = NSLock()
        var threads = Set<UInt64>()
        let issue = CleanupFS.unlinkContents(fd, device: try XCTUnwrap(approved[root]).device, isCancelled: { false }, lookup: {
            approved[root + "/" + $0].map { ($0.inode, $0.type) }
        }, validate: { _, _ in
            var id: UInt64 = 0
            pthread_threadid_np(nil, &id)
            lock.withLock { _ = threads.insert(id) }
            usleep(500)
            return true
        }, removed: { _, _ in })
        XCTAssertNil(issue)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root), [])
        XCTAssertGreaterThan(threads.count, 1)
    }

    func testHardLinksAreCreditedOnceAndOnlyWhenEveryLinkGoes() throws {
        let fixture = try CacheSourceFixture()
        let root = try fixture.directory("cache/node_modules"), outside = try fixture.directory("outside")
        var expected: Int64 = 0
        for i in 0..<200 {
            let first = try fixture.file("cache/node_modules/p\(i % 10)/a\(i)", data: Data(repeating: 1, count: 8192))
            // Different top folders, so that different workers remove the links of one file.
            _ = try fixture.directory("cache/node_modules/p\((i + 1) % 10)")
            XCTAssertEqual(link(first, root + "/p\((i + 1) % 10)/b\(i)"), 0)
            if i.isMultiple(of: 2) { XCTAssertEqual(link(first, outside + "/\(i)"), 0) }
            else { expected += try XCTUnwrap(CleanupFS.Identity.read(first)).allocatedBytes }
        }
        let result = CleanupFS.emptyContentsMeasured(roots: [root], keep: [], context: try pinned(fixture, [root]), verifyVersions: true)
        XCTAssertEqual(result.problems, [])
        XCTAssertEqual(result.bytes, expected)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside).count, 100)
    }

    func testRunLedgerSeparatesRecoveredFromSharedBytes() throws {
        let fixture = try CacheSourceFixture()
        let one = try fixture.directory("one"), two = try fixture.directory("two")
        let inside = try fixture.file("one/both", data: Data(repeating: 1, count: 8192))
        XCTAssertEqual(link(inside, two + "/both"), 0)
        let shared = try fixture.file("one/shared", data: Data(repeating: 1, count: 16384))
        XCTAssertEqual(link(shared, fixture.home + "/survivor"), 0)
        let small = try XCTUnwrap(CleanupFS.Identity.read(inside)).allocatedBytes
        let large = try XCTUnwrap(CleanupFS.Identity.read(shared)).allocatedBytes
        let ledger = CleanupFS.RemovalLedger()
        // Two rows of one run: the first removes one name, the second the last one.
        for (root, expected) in [(one, Int64(0)), (two, small)] {
            let ctx = try pinned(fixture, [root])
            let result = CleanupFS.ledger.withValue(ledger) {
                CleanupFS.emptyContentsMeasured(roots: [root], keep: [], context: ctx)
            }
            XCTAssertEqual(result.problems, [])
            XCTAssertEqual(result.bytes, expected)
        }
        XCTAssertEqual(ledger.totals, .init(files: 3, recovered: small, sharedElsewhere: large))
    }

    func testRemovingALinkInOneItemIsNotAChangeInAnother() throws {
        let fixture = try CacheSourceFixture()
        for edited in [false, true] {
            let name = edited ? "edited" : "same"
            let one = try fixture.directory(name + "/one"), two = try fixture.directory(name + "/two")
            let first = try fixture.file(name + "/one/file", data: Data(repeating: 1, count: 8192))
            XCTAssertEqual(link(first, two + "/file"), 0)
            let scanned = try XCTUnwrap(WorktreeCleanupCore.pinnedInventory(two))
            let firstApproval = try pinned(fixture, [one]), secondApproval = try pinned(fixture, [two])
            try CleanupFS.ledger.withValue(.init()) {
                XCTAssertEqual(CleanupFS.emptyContentsMeasured(roots: [one], keep: [], context: firstApproval, verifyVersions: true).problems, [])
                if edited { try fixture.file(name + "/two/file", data: Data(repeating: 2, count: 8192)) }
                let now = try XCTUnwrap(WorktreeCleanupCore.pinnedInventory(two))
                XCTAssertEqual(scanned.covers(now), !edited)
                let result = CleanupFS.emptyContentsMeasured(roots: [two], keep: [], context: secondApproval, verifyVersions: true, keepingChanges: true)
                XCTAssertEqual(result.leftovers.isEmpty, !edited)
                XCTAssertEqual(wtExists(two + "/file"), edited)
            }
            // Outside a run, or when someone else removed the link, it still counts as a change.
            if !edited {
                let again = try fixture.file("other/one", data: Data(repeating: 1, count: 8192))
                let folder = try fixture.directory("other/two")
                XCTAssertEqual(link(again, folder + "/file"), 0)
                let before = try XCTUnwrap(WorktreeCleanupCore.pinnedInventory(folder))
                try FileManager.default.removeItem(atPath: again)
                let after = try XCTUnwrap(WorktreeCleanupCore.pinnedInventory(folder))
                CleanupFS.ledger.withValue(.init()) { XCTAssertFalse(before.covers(after)) }
            }
        }
    }

    func testNewRepositoryKeepsItsWholeFolderAndSymlinksAreNeverFollowed() throws {
        let fixture = try CacheSourceFixture()
        let root = try fixture.directory("cache"), outside = try fixture.directory("outside")
        let mine = try fixture.file("outside/mine")
        for i in 0..<10 { try fixture.file("cache/p\(i)/file") }
        try fixture.file("cache/loose")
        let ctx = try pinned(fixture, [root])
        try fixture.directory("cache/p1/.git")
        try FileManager.default.moveItem(atPath: root + "/p2", toPath: fixture.home + "/moved")
        try FileManager.default.createSymbolicLink(atPath: root + "/p2", withDestinationPath: outside)
        try FileManager.default.removeItem(atPath: root + "/p3")
        let result = CleanupFS.emptyContentsMeasured(roots: [root], keep: [], context: ctx, verifyVersions: true, keepingChanges: true)
        XCTAssertEqual(result.leftovers[root]?.added, ["p1/.git"])
        XCTAssertEqual(result.leftovers[root]?.changed, ["p2"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root).sorted(), ["p1", "p2"])
        XCTAssertTrue(wtExists(root + "/p1/file"))
        XCTAssertTrue(wtExists(mine))
        XCTAssertTrue(wtExists(fixture.home + "/moved/file"))
        XCTAssertFalse(result.completed.contains(root))
    }

    func testFileThatCannotBeDeletedDoesNotStopTheRest() throws {
        let fixture = try CacheSourceFixture()
        let root = try fixture.directory("cache")
        for i in 0..<20 { try fixture.file("cache/p\(i)/file") }
        let locked = root + "/p5/file"
        XCTAssertEqual(chflags(locked, UInt32(UF_IMMUTABLE)), 0)
        defer { chflags(locked, 0) }
        let result = CleanupFS.emptyContentsMeasured(roots: [root], keep: [], context: try pinned(fixture, [root]), keepingChanges: true)
        XCTAssertEqual(result.problems.count, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root), ["p5"])
    }

    func testBytesAndFilesOnlyGrowAndEndAtWhatWasRecovered() throws {
        let fixture = try CacheSourceFixture()
        let root = try fixture.directory("cache")
        for i in 0..<300 { try fixture.file("cache/\(i)", data: Data(repeating: 1, count: 5000)) }
        XCTAssertEqual(link(root + "/0", root + "/again"), 0)
        var ctx = try pinned(fixture, [root])
        var files: [Int] = [], bytes: [Int64] = [], totals = Set<Int64>()
        ctx.deletionProgress = {
            switch $0 {
            case .phase, .waiting, .note: break
            case let .filesDeleted(count, _): files.append(count)
            case let .bytesDeleted(count, total): bytes.append(count); totals.insert(total)
            }
        }
        let result = CleanupFS.emptyContentsMeasured(roots: [root], keep: [], context: ctx, verifyVersions: true, keepingChanges: true)
        XCTAssertEqual(result.problems, [])
        XCTAssertEqual(files, [0, 128, 256, 301])
        XCTAssertEqual(bytes, bytes.sorted())
        XCTAssertGreaterThan(bytes.count, 2)
        XCTAssertEqual(bytes.last, result.bytes)
        XCTAssertEqual(totals, [result.bytes])
    }

    func testReopenedAppStopsARootThatIsBeingEmptied() throws {
        let fixture = try CacheSourceFixture()
        let root = try fixture.directory("cache")
        for i in 0..<400 { try fixture.file("cache/\(i)") }
        let base = try pinned(fixture, [root])
        var ctx = base, asked = 0
        ctx.isCancelled = { usleep(5000); return false }
        let result = CleanupFS.emptyContentsMeasured(roots: [root], keep: [], context: ctx, keepingChanges: true, stopBeforeRemoval: {
            asked += 1
            return asked == 1 ? nil : "Open again"
        })
        XCTAssertEqual(result.problems, ["Open again"])
        XCTAssertEqual(asked, 2)
        let left = try FileManager.default.contentsOfDirectory(atPath: root).count
        XCTAssertGreaterThan(left, 0)
        XCTAssertLessThan(left, 400)
        XCTAssertFalse(result.completed.contains(root))
    }
}
