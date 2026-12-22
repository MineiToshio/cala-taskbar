import Foundation
import XCTest
@testable import Cala

final class CleanupTimingTests: XCTestCase {
    /// CALA_CLEANUP_TIMING=1 swift test --disable-sandbox --filter CleanupTimingTests
    /// The benchmark uses the real home. It only calls discovery, estimates, and read-only probes.
    func testReadOnlyHomeScan() throws {
        guard ProcessInfo.processInfo.environment["CALA_CLEANUP_TIMING"] == "1" else {
            throw XCTSkip("Opt in to read-only measurement of the real home")
        }
        _ = CleanupTiming.drain()
        let home = FileManager.default.homeDirectoryForCurrentUser
        let support = home.appendingPathComponent("Library/Application Support/Cala")
        let config = (try? JSONDecoder().decode(Config.self, from: Data(contentsOf: support.appendingPathComponent("config.json")))) ?? Config()
        let token = ModuleCancellation()
        let started = ProcessInfo.processInfo.systemUptime
        let context = CleanupModel.context(config: config, serverPaths: [], apps: CleanupModel.runningAppsOnMain(),
                                           ownBundleID: nil, token: token, benchmark: true, progressive: true)
        XCTAssertNil(context.previewCache)
        func log(_ message: String) {
            print(String(format: "%7.3fs %@", ProcessInfo.processInfo.systemUptime - started, message))
            fflush(stdout)
        }
        let engine = CleanupEngine(sources: [ToolCacheSource(), XcodeSource(), DockerCleanupSource(), AppCacheSource(),
                                              ProjectSpaceSource(), AgentHistorySource()])
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            _ = CleanupReview.scan(home: home, token: token) { _ in }
            log("Review finished")
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            log("Projects: \(context.projects.count)")
            let lock = NSLock()
            var first: [String: Int] = [:]
            func describe(_ row: WorktreeRow) -> String {
                "checking=\(row.checkingState) busy=\(row.isInUse) safeView=\(CleanupItem.worktree(row).visible(in: .safe)) warning=\(row.warning ?? "-")"
            }
            let copies = CleanupModel.scanRepos(context, engine: CleanupEngine(sources: [WorktreeMeasurementSource()]),
                                                logURL: support.appendingPathComponent("trashed-worktrees.json"),
                                                readOnly: true, liveProcesses: true, onRow: { row in
                lock.withLock {
                    if first[row.id] == nil {
                        first[row.id] = first.count
                        log("First #\(first[row.id]!) \(describe(row))")
                    }
                }
            })
            for row in copies.rows { log("Final #\(first[row.id] ?? -1) \(describe(row))") }
            log("Worktrees finished: \(copies.rows.count) of \(first.count)")
            group.leave()
        }
        engine.scanProgressively(context, include: { $0.belongsInCleanupWindow }, onBatch: { category, rows in
            log("Discovered \(category): \(rows.count)")
            for row in rows where row.source == .browsers {
                log("\(row.title) \(row.detail) measuring=\(row.isMeasuring) bytes=\(row.estimate?.bytes ?? -1) open=\(row.appBlockReason(context.runningApps) != nil) selectable=\(row.isSelectable && !row.isMeasuring) blocked=\(row.blockedReason ?? "-")")
            }
        }, onRow: { row in
            if row.source == .browsers {
                log("\(row.title) \(row.detail) bytes=\(row.estimate?.bytes ?? -1) selectable=\(row.isSelectable) open=\(row.appBlockReason(context.runningApps) != nil) blocked=\(row.blockedReason ?? "-") verified=\(row.identities.count) excluded=\(row.measureExcluding.count)")
            }
            log("Measured \(row.source)")
        })
        log("Offers finished")
        group.wait()
        log("Benchmark total")
        for detail in CleanupTiming.drain() { print("  \(detail)") }
    }
}
