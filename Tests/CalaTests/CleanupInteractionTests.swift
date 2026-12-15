import Combine
import XCTest
@testable import Cala

final class CleanupInteractionTests: XCTestCase {
    func testSizeBatchUpdatesRowAndTotalsWithoutRebuildingSections() throws {
        let model = CleanupModel()
        model.filter = .all
        var row = CleanupRow(id: "projects:fixture", source: .projects, title: "Fixture",
                             detail: "", safety: .review, recognized: true, autoMarkable: false,
                             isMeasuring: true, operation: .removeItems(["/fixture/node_modules"]),
                             needsDependencyInventory: true)
        model.rows = [row]
        let section = try XCTUnwrap(model.visibleSections.first)
        let initialBuilds = model.sectionBuildCount
        XCTAssertTrue(model.hasPendingSize(section))
        var localUpdates = 0, modelUpdates = 0
        let local = model.sizeObservation(section.id).objectWillChange.sink { localUpdates += 1 }
        let global = model.objectWillChange.sink { modelUpdates += 1 }
        defer { local.cancel(); global.cancel() }

        row.isMeasuring = false
        row.estimate = .init(bytes: 1_234_567, kind: .upTo)
        model.applyScannedRows(offers: [row])
        XCTAssertEqual(model.visibleSections.first?.items.map(\.id), [row.id])
        XCTAssertEqual(model.sectionBuildCount, initialBuilds)
        XCTAssertEqual(model.rows, [row])
        XCTAssertFalse(model.hasPendingSize(section))
        XCTAssertNotNil(model.sizeLabel(section))
        XCTAssertEqual(localUpdates, 1)
        XCTAssertEqual(modelUpdates, 0)

        model.toggleSelection(section)
        XCTAssertEqual(model.selectedRows.first?.estimate, row.estimate)
        XCTAssertEqual(model.summary.estimatedFreed, 1_234_567)
    }

    func testWorktreeInteractionBudgetWith200Rows() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let inventory = try XCTUnwrap(WorktreeCleanupCore.pinnedInventory(WorktreeCleanupCore.realPath(dir.path)))
        let identity = try XCTUnwrap(WorktreeDirectoryID.read(dir.path))
        let model = CleanupModel(selectionEstimator: .init { _ in
            XCTAssertFalse(Thread.isMainThread)
            return 1
        })
        model.worktrees = (0..<200).map { i in
            var node = WorktreeNode(path: "/fixture/copy-\(i)", branch: "feature-\(i)", head: "abc",
                                    locked: false, detached: false, identity: identity, pinnedInventory: inventory)
            node.groupVerdict = .cleanMerged
            node.inMain = true
            node.lastActivity = .distantPast
            return WorktreeRow(repoRoot: "/fixture/repo-\(i / 20)", mainBranch: "main", node: node,
                               agentManaged: true, deleteBytes: 4096)
        }
        let paths = (0..<500).map { "/fixture/sessions/rollout-\($0).jsonl" }
        let codex = CleanupRow(id: "agentHistory:codex:olderThan30Days", source: .agentHistory, title: "Codex",
            detail: "", paths: paths, measureRoots: paths, safety: .review, recognized: true, autoMarkable: false,
            conversationFilter: .olderThan30Days, estimate: .init(bytes: 2048000, kind: .exact),
            operation: .commands([]), canonicalSelectionRoots: paths)
        model.rows = [codex]
        model.actions = Dictionary(uniqueKeysWithValues: model.worktrees.prefix(10).map { ($0.id, .delete) })
        model.filter = .all
        let project = try XCTUnwrap(model.visibleSections.first { $0.id == "worktrees" }?.children.first)
        let leaf = try XCTUnwrap(project.children.first)
        func measureInteraction(_ name: String, _ action: () -> Void) {
            let samples = (0..<20).map { _ -> Double in
                let start = DispatchTime.now().uptimeNanoseconds
                action()
                _ = model.visibleSections
                _ = model.summary
                _ = model.selectionCount
                _ = model.canRemove
                return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
            }.sorted()
            let median = (samples[9] + samples[10]) / 2
            let p95 = samples[18]
            print(String(format: "cleanup 200 rows %@ median %.3f ms p95 %.3f ms", name, median, p95))
            XCTAssertLessThan(median, 20, name)
            XCTAssertLessThan(p95, 50, name)
        }
        measureInteraction("toggle") { model.toggleSelection(leaf) }
        XCTAssertFalse(model.selected.contains(codex.id))
        measureInteraction("expand") { model.expansion.toggle(project) }
        measureInteraction("filter") { model.filter = model.filter == .all ? .safe : .all }
        model.closeWindow()
    }
}
