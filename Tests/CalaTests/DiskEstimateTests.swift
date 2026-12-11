import XCTest
import Darwin
@testable import Cala

final class DiskEstimateTests: XCTestCase {
    private var base: URL!
    private let fileSize = 1 << 20 // 1 MiB
    private let slack: Int64 = 64 * 1024 // directory entries, metadata rounding

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiskEstimateTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: base)
    }

    // MARK: - Helpers

    private func dir(_ name: String) throws -> String {
        let url = base.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    private func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        arc4random_buf(&bytes, count)
        return Data(bytes)
    }

    private func writeFile(_ path: String, size: Int) throws {
        try randomBytes(size).write(to: URL(fileURLWithPath: path))
        syncFile(path)
    }

    private func syncFile(_ path: String) {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return }
        _ = fcntl(fd, F_FULLFSYNC)
        close(fd)
    }

    private func clone(_ src: String, _ dst: String) throws {
        guard clonefile(src, dst, 0) == 0 else {
            throw XCTSkip("clonefile unsupported here (errno \(errno)); needs APFS")
        }
    }

    private func allocated(_ path: String) -> Int64 {
        var st = stat()
        guard lstat(path, &st) == 0 else { return 0 }
        return Int64(st.st_blocks) * 512
    }

    private func assertNear(_ value: Int64, _ expected: Int64, tolerance: Int64? = nil,
                            file: StaticString = #filePath, line: UInt = #line) {
        let tol = tolerance ?? slack
        XCTAssertLessThanOrEqual(abs(value - expected), tol,
                                 "got \(value), expected ~\(expected) ±\(tol)", file: file, line: line)
    }

    // MARK: - Tests

    func testPlainFileCountsAllocatedSize() throws {
        let root = try dir("plain")
        let path = root + "/f.bin"
        try writeFile(path, size: fileSize)
        XCTAssertEqual(DiskEstimate.reclaimable(roots: [path]), allocated(path))
        assertNear(DiskEstimate.reclaimable(roots: [root]), allocated(path))
    }

    func testCloneOfFileOutsideRootsCountsAboutZero() throws {
        let outside = try dir("store")
        let root = try dir("worktree")
        try writeFile(outside + "/orig.bin", size: fileSize)
        try clone(outside + "/orig.bin", root + "/copy.bin")
        assertNear(DiskEstimate.reclaimable(roots: [root]), 0)
        assertNear(DiskEstimate.reclaimable(roots: [root + "/copy.bin"]), 0)
    }

    func testClonePairInsideRootsCountsOnce() throws {
        let root = try dir("pair")
        try writeFile(root + "/a.bin", size: fileSize)
        try clone(root + "/a.bin", root + "/b.bin")
        let one = allocated(root + "/a.bin")
        assertNear(DiskEstimate.reclaimable(roots: [root]), one)
        // Both files given as separate roots also count once.
        assertNear(DiskEstimate.reclaimable(roots: [root + "/a.bin", root + "/b.bin"]), one)
        // Only one of the two copies selected: nothing is freed.
        assertNear(DiskEstimate.reclaimable(roots: [root + "/a.bin"]), 0)
    }

    func testSameCloneIDOnTwoDevicesOnlyCountsCompleteFamilies() {
        var families = DiskEstimate.CloneFamilies()
        families.record(device: 1, cloneID: 42, refCount: 2, allocated: 4096)
        families.record(device: 2, cloneID: 42, refCount: 2, allocated: 8192)
        XCTAssertEqual(families.reclaimable(isCancelled: { false }), 0)
        families.record(device: 2, cloneID: 42, refCount: 2, allocated: 8192)
        XCTAssertEqual(families.reclaimable(isCancelled: { false }), 8192)
        families.record(device: 1, cloneID: 42, refCount: 2, allocated: 4096)
        XCTAssertEqual(families.reclaimable(isCancelled: { false }), 12288)
    }

    func testHardLinkSplitAcrossRoots() throws {
        let r1 = try dir("r1")
        let r2 = try dir("r2")
        try writeFile(r1 + "/f.bin", size: fileSize)
        guard link(r1 + "/f.bin", r2 + "/f.bin") == 0 else { return XCTFail("link failed: \(errno)") }
        let one = allocated(r1 + "/f.bin")
        assertNear(DiskEstimate.reclaimable(roots: [r1, r2]), one)
        assertNear(DiskEstimate.reclaimable(roots: [r1]), 0)
        assertNear(DiskEstimate.reclaimable(roots: [r2]), 0)
        // Overlapping roots must not double-count the link.
        assertNear(DiskEstimate.reclaimable(roots: [r1, r1 + "/f.bin"]), 0)
    }

    func testCaseAliasDoesNotPretendToSelectSurvivingHardLink() throws {
        let root = try dir("links")
        let file = root + "/Data.bin", alias = root + "/data.bin", other = root + "/other.bin"
        try writeFile(file, size: fileSize)
        XCTAssertEqual(link(file, other), 0)
        XCTAssertEqual(DiskEstimate.reclaimable(roots: [file, alias]), 0)
        XCTAssertEqual(DiskEstimate.reclaimable(roots: [file, other]), allocated(file))
    }

    func testPartialCloneCountsPrivateSize() throws {
        let outside = try dir("src")
        let root = try dir("partial")
        try writeFile(outside + "/orig.bin", size: fileSize)
        let copy = root + "/copy.bin"
        try clone(outside + "/orig.bin", copy)
        let modified = 256 * 1024
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: copy))
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: randomBytes(modified))
        try handle.synchronize()
        try handle.close()
        syncFile(copy)
        assertNear(DiskEstimate.reclaimable(roots: [root]), Int64(modified))
    }

    func testSymlinkIsNotFollowed() throws {
        let target = try dir("target")
        let root = try dir("links")
        try writeFile(target + "/big.bin", size: fileSize)
        try FileManager.default.createSymbolicLink(atPath: root + "/to-dir", withDestinationPath: target)
        try FileManager.default.createSymbolicLink(atPath: root + "/to-file", withDestinationPath: target + "/big.bin")
        assertNear(DiskEstimate.reclaimable(roots: [root]), 0)
        assertNear(DiskEstimate.reclaimable(roots: [root + "/to-file"]), 0)
    }

    func testMissingCloneAttributesOnlyCountConfirmedNonCloningVolumes() {
        XCTAssertEqual(DiskEstimate.fallbackAllocation(4096, supportsCloning: true), 0)
        XCTAssertEqual(DiskEstimate.fallbackAllocation(4096, supportsCloning: nil), 0)
        XCTAssertEqual(DiskEstimate.fallbackAllocation(4096, supportsCloning: false), 4096)
    }

    func testMissingRootIsZero() {
        XCTAssertEqual(DiskEstimate.reclaimable(roots: [base.path + "/does-not-exist"]), 0)
        XCTAssertEqual(DiskEstimate.reclaimable(roots: []), 0)
    }

    func testExcludingSkipsSubtree() throws {
        let root = try dir("selection")
        let kept = try dir("selection/keep")
        let nested = try dir("selection/keep/nested")
        let removable = root + "/remove.bin"
        try writeFile(removable, size: fileSize)
        try writeFile(nested + "/kept.bin", size: 3 * fileSize)

        let excluding = DiskEstimate.reclaimable(roots: [root, nested], excluding: [kept + "/"],
                                                 isCancelled: { false })
        assertNear(excluding, allocated(removable))
        XCTAssertGreaterThan(DiskEstimate.reclaimable(roots: [root]), excluding + Int64(fileSize))
    }

    func testCancellationStopsWalk() throws {
        let root = try dir("cancel")
        for n in 0..<16 { try writeFile(root + "/\(n)", size: 4096) }
        XCTAssertGreaterThan(DiskEstimate.reclaimable(roots: [root]), 0)
        var checks = 0
        let estimate = DiskEstimate.reclaimable(roots: [root], excluding: []) {
            checks += 1
            return checks == 5
        }
        XCTAssertEqual(estimate, 0)
        XCTAssertEqual(checks, 5)
    }
}
