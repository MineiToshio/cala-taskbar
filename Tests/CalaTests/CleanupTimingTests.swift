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
        var context = timed("projects and environment") {
            CleanupModel.context(config: config, serverPaths: [], apps: CleanupModel.runningAppsOnMain(),
                                 ownBundleID: nil, token: token, benchmark: true)
        }
        context.deferChecks = true
        print("Projects: \(context.projects.count)")
        let worktrees = WorktreeMeasurementSource()
        let sources: [CleanupSource] = [ToolCacheSource(), XcodeSource(), DockerCleanupSource(), AppCacheSource(),
                                        ProjectSpaceSource(), AgentHistorySource(), worktrees]
        let engine = CleanupEngine(sources: sources)
        var contextWithClaims = context
        for source in sources {
            let rows = timed("\(source.id.rawValue) discover") { source.discover(contextWithClaims) }
            if source.id == .agentHistory {
                print("Conversation items by filter: \(rows.map { $0.conversationItems?.count ?? 0 })")
            }
            timed("\(source.id.rawValue) measure (\(rows.count) rows)") {
                let pending = DispatchGroup()
                for row in rows {
                    pending.enter()
                    engine.enqueueMeasurement(row, contextWithClaims) { _ in pending.leave() }
                }
                pending.wait()
            }
            contextWithClaims.claimed += rows.flatMap { $0.paths + $0.measureRoots }
        }
        timed("worktrees list, state and size") {
            let start = ProcessInfo.processInfo.systemUptime
            var firstListing: TimeInterval?
            let lock = NSLock()
            let copies = CleanupModel.scanRepos(context, engine: engine,
                                                logURL: support.appendingPathComponent("trashed-worktrees.json"),
                                                readOnly: true, onRows: { _, rows in
                lock.withLock {
                    if firstListing == nil, rows.contains(where: \.checkingState) {
                        firstListing = ProcessInfo.processInfo.systemUptime - start
                    }
                }
            })
            print("Worktrees: \(copies.rows.count)")
            if let firstListing { print(String(format: "First worktree list %.3fs", firstListing)) }
        }
        timed("review folders and Spotlight") {
            _ = CleanupReview.scan(home: home, token: token) { _ in }
        }
        print(String(format: "Benchmark total %.3fs", ProcessInfo.processInfo.systemUptime - started))
    }

    @discardableResult
    private func timed<T>(_ phase: String, _ body: () -> T) -> T {
        let started = ProcessInfo.processInfo.systemUptime
        let result = body()
        print(String(format: "Cleanup timing %@ %.3fs", phase, ProcessInfo.processInfo.systemUptime - started))
        for detail in CleanupTiming.drain() { print("  \(detail)") }
        fflush(stdout)
        return result
    }
}
