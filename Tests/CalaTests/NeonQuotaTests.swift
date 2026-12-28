import Foundation
import XCTest
@testable import Cala

final class NeonQuotaTests: XCTestCase {
    private static let date = Date(timeIntervalSince1970: 1_894_147_200)
    private static let day: TimeInterval = 86_400
    private static let orgID = "org-fake-00000001"
    private static let otherOrgID = "org-fake-00000002"
    private static let shopID = "fake-shop-11111111"
    private static let blogID = "fake-blog-22222222"
    private static let tool = NeonQuotaReader.Tool(path: "/fake/bin/neonctl", searchPath: ["/fake/bin", "/usr/bin"])
    private static let orgsJSON = #"""
        [{"id":"org-fake-00000001","name":"Fake Studio","plan":"free"},
         {"id":"org-fake-00000002","name":"Fake Labs","plan":"launch"}]
        """#
    private static let listJSON = #"""
        [{"id":"fake-shop-11111111","name":"fake-shop"},{"id":"fake-blog-22222222","name":"fake-blog"}]
        """#
    private static let shopJSON = #"""
        {"id":"fake-shop-11111111","name":"fake-shop","data_transfer_bytes":3900000000,"compute_time_seconds":149400,
         "consumption_period_start":"2030-01-01T00:00:00Z","consumption_period_end":"2030-02-01T00:00:00Z",
         "owner":{"subscription_type":"free_v3"}}
        """#
    private static let blogJSON = #"""
        {"project":{"id":"fake-blog-22222222","name":"fake-blog","data_transfer_bytes":"120000000",
         "consumption_period_start":"2030-01-01T00:00:00.000Z","consumption_period_end":"2030-02-01T00:00:00.000Z"}}
        """#

    private static func project(used: Double? = 0.78, compute: Double? = nil, plan: NeonQuota.Plan = .free,
                                at date: Date = date, elapsed: Double = 5, cycleDays: Double = 30) -> NeonQuota.Project {
        let start = date.addingTimeInterval(-elapsed * day)
        return .init(id: shopID, name: "fake-shop", orgID: orgID, orgName: "Fake Studio", plan: plan,
                     transferBytes: used.map { $0 * NeonQuota.transferLimit },
                     computeSeconds: compute.map { $0 * NeonQuota.computeLimit },
                     cycle: .init(start: start, end: start.addingTimeInterval(cycleDays * day)), readAt: date)
    }

    private static func snapshot(_ projects: [NeonQuota.Project], at date: Date = date) -> NeonQuota.Snapshot {
        .init(projects: projects, orgCount: 1, unreadProjects: 0, unreadOrgs: 0, readAt: date)
    }

    func testJSONAcceptsListsWrappersDatesAndOptionalFields() throws {
        let organizations = try NeonQuota.organizations(Data(Self.orgsJSON.utf8))
        XCTAssertEqual(organizations.map(\.id), [Self.orgID, Self.otherOrgID])
        let wrapped = Data(#"{"organizations":[{"id":"org-fake-00000001","name":"Fake Studio","plan":"free_v3"}]}"#.utf8)
        XCTAssertEqual(try NeonQuota.organizations(wrapped).first?.plan, "free_v3")

        let list = try NeonQuota.projectList(Data(Self.listJSON.utf8))
        let wrappedList = Data(#"{"projects":[{"id":"fake-shop-11111111","name":"fake-shop"}],"pagination":{"cursor":"fake"}}"#.utf8)
        XCTAssertEqual(try NeonQuota.projectList(wrappedList), Array(list.prefix(1)))
        for key in ["items", "data"] {
            XCTAssertEqual(try NeonQuota.projectList(Data("{\"\(key)\":\(Self.listJSON)}".utf8)), list)
            XCTAssertEqual(try NeonQuota.organizations(Data("{\"\(key)\":\(Self.orgsJSON)}".utf8)), organizations)
        }

        let shop = try NeonQuota.project(Data(Self.shopJSON.utf8), listed: list[0], org: organizations[0], readAt: Self.date)
        let blog = try NeonQuota.project(Data(Self.blogJSON.utf8), listed: list[1], org: organizations[0], readAt: Self.date)
        XCTAssertEqual(shop.transferBytes, 3_900_000_000)
        XCTAssertEqual(shop.computeSeconds, 149_400)
        XCTAssertEqual(blog.transferBytes, 120_000_000)
        XCTAssertNil(blog.computeSeconds)
        XCTAssertEqual(shop.cycle, blog.cycle)
        XCTAssertNotNil(shop.cycle?.start)
        XCTAssertEqual(shop.readAt, Self.date)
        XCTAssertEqual(shop.plan, .free)
        XCTAssertEqual(blog.plan, .free)
        XCTAssertThrowsError(try NeonQuota.project(Data(Self.shopJSON.utf8), listed: list[1], org: organizations[0], readAt: Self.date))
    }

    func testMalformedEntriesDoNotEraseValidOnes() throws {
        let text = #"[{"id":"fake-shop-11111111"},null,{"id":"--help"},{"id":"fake-blog-22222222"}]"#
        let found = try NeonQuota.projectList(Data(text.utf8))
        XCTAssertEqual(found.map(\.id), [Self.shopID, Self.blogID])
        XCTAssertEqual(found.map(\.name), [Self.shopID, Self.blogID])
        XCTAssertEqual(try NeonQuota.projectList(Data("[]".utf8)), [])
        XCTAssertEqual(try NeonQuota.organizations(Data(#"{"items":[]}"#.utf8)), [])
        for bad in [#"[{"id":"bad/id"}]"#, "<html>error</html>", #"{"projects":"invalid"}"#] {
            XCTAssertThrowsError(try NeonQuota.projectList(Data(bad.utf8)))
        }
        let org = NeonQuota.Organization(id: Self.orgID, name: "Fake Studio", plan: nil)
        let malformed = #"""
            {"id":"fake-shop-11111111","compute_time_seconds":"Infinity","data_transfer_bytes":-2,
             "active_time_seconds":240,"consumption_period_end":"2030-02-01T00:00:00Z",
             "consumption_period_start":"2030-02-02T00:00:00Z"}
            """#
        let project = try NeonQuota.project(Data(malformed.utf8), listed: found[0], org: org, readAt: Self.date)
        XCTAssertNil(project.computeSeconds)
        XCTAssertNil(project.transferBytes)
        XCTAssertNil(project.cycle?.start)
        XCTAssertNotNil(project.cycle?.end)
        XCTAssertEqual(project.plan, .unknown)
        let other = #"""
            {"id":"fake-shop-11111111","data_transfer_bytes":12.5,"compute_time_seconds":true,
             "consumption_period_end":"not a date"}
            """#
        let decoded = try NeonQuota.project(Data(other.utf8), listed: found[0], org: org, readAt: Self.date)
        XCTAssertNil(decoded.cycle)
        XCTAssertNil(decoded.computeSeconds)
        XCTAssertEqual(decoded.transferBytes, 12.5)
    }

    func testPlansMetersAndThresholds() {
        XCTAssertEqual(NeonQuota.plan(project: " FREE_v3 ", organization: "free"), .free)
        XCTAssertEqual(NeonQuota.plan(project: "UNKNOWN", organization: "free"), .free)
        XCTAssertEqual(NeonQuota.plan(project: nil, organization: "launch"), .other)
        XCTAssertEqual(NeonQuota.plan(project: "UNKNOWN", organization: ""), .unknown)
        XCTAssertEqual(NeonQuota.plan(project: nil, organization: nil), .unknown)
        XCTAssertEqual(NeonQuota.plan(project: "launch", organization: "free_v3"), .unknown)
        XCTAssertEqual(NeonQuota.plan(project: "free_v", organization: nil), .other)

        let levels: [(Double, NeonQuota.Level, Int)] = [
            (0, .ok, 100), (0.7499, .ok, 25), (0.75, .warning, 25), (0.8999, .warning, 10),
            (0.90, .critical, 10), (0.9999, .critical, 1), (1, .limit, 0), (1.1, .limit, 0),
        ]
        for (fraction, level, remaining) in levels {
            var project = Self.project(used: fraction, compute: fraction)
            project.cycle = nil
            for metric in NeonQuota.Metric.allCases {
                let meter = NeonQuota.meter(metric, of: project, now: Self.date)
                XCTAssertEqual(meter?.level, level, "\(metric) at \(fraction)")
                XCTAssertEqual(meter?.leftPercent, remaining)
            }
        }
        let project = Self.project(used: nil, compute: 1)
        XCTAssertNil(NeonQuota.meter(.transfer, of: project, now: Self.date))
        XCTAssertEqual(NeonQuota.meter(.compute, of: project, now: Self.date)?.used, 360_000)
        for plan in [NeonQuota.Plan.other, .unknown] {
            let meter = NeonQuota.meter(.transfer, of: Self.project(used: 1.1, plan: plan), now: Self.date)
            XCTAssertEqual(meter?.used, 5_500_000_000)
            XCTAssertNil(meter?.fraction)
            XCTAssertNil(meter?.remaining)
            XCTAssertNil(meter?.leftPercent)
        }
    }

    func testPaceAndFreshness() {
        func meter(used: Double, elapsed: Double, cycleDays: Double = 30) -> NeonQuota.Meter? {
            NeonQuota.meter(.transfer, of: Self.project(used: used, elapsed: elapsed, cycleDays: cycleDays), now: Self.date)
        }
        XCTAssertEqual(meter(used: 0.07, elapsed: 2)?.level, .ok)
        XCTAssertEqual(meter(used: 0.12, elapsed: 2)?.level, .pace)
        XCTAssertEqual(meter(used: 0.08, elapsed: 3, cycleDays: 35)?.level, .ok)
        XCTAssertEqual(meter(used: 0.09, elapsed: 3, cycleDays: 35)?.level, .pace)
        XCTAssertNil(meter(used: 0.5, elapsed: 5, cycleDays: 10)?.runOut)
        XCTAssertNil(meter(used: 0, elapsed: 5)?.runOut)
        var project = Self.project(used: 0.3)
        XCTAssertNotNil(NeonQuota.meter(.transfer, of: project, now: Self.date)?.runOut)
        project.cycle?.start = nil
        XCTAssertNil(NeonQuota.meter(.transfer, of: project, now: Self.date)?.runOut)

        project = Self.project(used: 0.92)
        let threeHours = Self.date.addingTimeInterval(10_800)
        let stale = threeHours.addingTimeInterval(1)
        XCTAssertEqual(NeonQuota.freshness(project, now: threeHours), .current)
        XCTAssertEqual(NeonQuota.freshness(project, now: stale), .stale)
        XCTAssertNil(NeonQuota.meter(.transfer, of: project, now: stale)?.runOut)
        let snapshot = Self.snapshot([project])
        XCTAssertEqual(NeonQuota.barItem(snapshot, now: threeHours)?.stale, false)
        XCTAssertEqual(NeonQuota.barItem(snapshot, now: stale)?.stale, true)
        let end = try! XCTUnwrap(project.cycle?.end)
        XCTAssertEqual(NeonQuota.freshness(project, now: end), .cycleEnded)
        XCTAssertNil(NeonQuota.barItem(snapshot, now: end))
        project.readAt = nil
        XCTAssertEqual(NeonQuota.freshness(project, now: Self.date), .neverRead)
    }

    func testWorstAndSortingUseBothMetricsAndSkipMissingPercentages() {
        var paid = Self.project(used: 5, plan: .other)
        paid.id = Self.blogID
        paid.name = "fake-blog"
        var compute = Self.project(used: 0.75, compute: 0.90)
        compute.id = "fake-worker"
        compute.name = "fake-worker"
        let transfer = Self.project(used: 0.78)
        let all = [paid, transfer, compute]
        XCTAssertEqual(NeonQuota.sorted(all, now: Self.date).map(\.id), [compute.id, transfer.id, paid.id])
        XCTAssertEqual(NeonQuota.worst(all, now: Self.date)?.1.metric, .compute)
        XCTAssertEqual(NeonQuota.barItem(Self.snapshot(all), now: Self.date)?.projectName, compute.name)
        XCTAssertNil(NeonQuota.barItem(Self.snapshot([Self.project(used: 0.7499)]), now: Self.date))
        compute.cycle?.end = Self.date
        XCTAssertEqual(NeonQuota.barItem(Self.snapshot([compute, transfer]), now: Self.date)?.metric, .transfer)
    }

    func testAlertBaselinesJumpsAndCycleChange() throws {
        var project = Self.project(used: 0.92, compute: 0.74)
        let baseline = NeonQuota.planAlerts(Self.snapshot([project]), records: [:], now: Self.date)
        XCTAssertTrue(baseline.alerts.isEmpty)
        let transferKey = NeonQuota.alertKey(projectID: project.id, metric: .transfer)
        let computeKey = NeonQuota.alertKey(projectID: project.id, metric: .compute)
        XCTAssertEqual(baseline.records[transferKey]?.level, .critical)
        project.transferBytes = NeonQuota.transferLimit * 0.74
        project.computeSeconds = NeonQuota.computeLimit * 0.91
        project.cycle?.end.addTimeInterval(4 * 3_600)
        let jump = NeonQuota.planAlerts(Self.snapshot([project]), records: baseline.records, now: Self.date)
        XCTAssertEqual(jump.alerts.map(\.key), [computeKey])
        let compute = try XCTUnwrap(jump.alerts.first)
        XCTAssertEqual(compute.level, .critical)
        XCTAssertEqual(jump.records, baseline.records)
        XCTAssertEqual(compute.notificationID,
                       "neon|\(computeKey)|\(Int(compute.cycleEnd.timeIntervalSince1970))|3")
        var delivered = jump.records
        delivered[computeKey] = .init(cycleEnd: compute.cycleEnd, level: .critical)
        XCTAssertTrue(NeonQuota.planAlerts(Self.snapshot([project]), records: delivered, now: Self.date).alerts.isEmpty)
        project.cycle?.end.addTimeInterval(Self.day)
        project.transferBytes = NeonQuota.transferLimit
        let nextCycle = NeonQuota.planAlerts(Self.snapshot([project]), records: delivered, now: Self.date)
        XCTAssertEqual(nextCycle.alerts.map(\.level), [.limit, .critical])
        let staleTime = Self.date.addingTimeInterval(10_801)
        XCTAssertTrue(NeonQuota.planAlerts(Self.snapshot([project]), records: delivered, now: staleTime).alerts.isEmpty)
        XCTAssertTrue(NeonQuota.planAlerts(Self.snapshot([project]), records: delivered, now: compute.cycleEnd + 50 * Self.day).records.isEmpty)
    }

    func testAutomaticReadBackoffCapsAtSixHours() {
        for (failures, minutes) in [60, 5, 10, 20, 40, 80, 160, 320, 360, 360].enumerated() {
            XCTAssertEqual(NeonQuota.nextAutomaticRead(lastAttempt: Self.date, failures: failures),
                           Self.date.addingTimeInterval(Double(minutes * 60)))
        }
    }

    func testProblemClassificationAndPrecedence() {
        let failures: [(String, NeonProblem)] = [
            ("This tool requires Node.js 20.19", .nodeOutdated),
            ("Could not reach the Neon API. Authentication failed", .offline),
            ("TypeError: fetch failed", .offline),
            ("ENOTFOUND", .offline),
            ("Request timed out", .timeout),
            ("ERROR: HTTP 429 Too Many Requests | /projects", .rateLimited),
            ("rate limit", .rateLimited),
            ("ERROR: Cannot run interactive auth in CI", .signedOut),
            ("ERROR: The Neon authorization server rejected the stored session: invalid_grant", .signedOut),
            ("Authentication failed", .signedOut), ("Not signed in", .signedOut),
            ("no refresh token", .signedOut), ("HTTP 401", .signedOut),
            ("Unknown diagnostic", .unexpected),
        ]
        for (stderr, problem) in failures {
            XCTAssertEqual(NeonQuota.problem(status: 1, stderr: stderr, timedOut: false, launchFailed: false), problem)
        }
        for status: Int32 in [126, 127] {
            XCTAssertEqual(NeonQuota.problem(status: status, stderr: "", timedOut: false, launchFailed: false), .nodeMissing)
        }
        XCTAssertEqual(NeonQuota.problem(status: 127, stderr: "", timedOut: true, launchFailed: false), .timeout)
        XCTAssertEqual(NeonQuota.problem(status: 127, stderr: "", timedOut: true, launchFailed: true), .toolMissing)
        XCTAssertNil(NeonQuota.problem(status: 0, stderr: "rate limit", timedOut: false, launchFailed: false))
    }

    private final class Runner: ToolRunning {
        var calls: [(command: ToolCommand, environment: [String: String], cwd: String)] = []
        var responses: [ToolOutput]
        var onCall: (Int) -> Void = { _ in }

        init(_ responses: ToolOutput...) { self.responses = responses }

        func run(_ command: ToolCommand, environment: [String: String], cwd: String, isCancelled: () -> Bool) -> ToolOutput {
            calls.append((command, environment, cwd))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cwd), [])
            onCall(calls.count)
            guard !responses.isEmpty else {
                XCTFail("Unexpected tool invocation")
                return .init(status: 1, stdout: "", stderr: "", timedOut: false, launchFailed: false)
            }
            return responses.removeFirst()
        }
    }

    private static func output(_ text: String = "", status: Int32 = 0, stderr: String = "",
                               timedOut: Bool = false, complete: Bool = true) -> ToolOutput {
        .init(status: status, stdout: text, stderr: stderr, timedOut: timedOut, launchFailed: false, stdoutComplete: complete)
    }

    private func read(_ runner: Runner, cached: NeonQuotaReader.Tool? = nil,
                      previous: NeonQuota.Snapshot? = nil, inherited: [String: String] = [:],
                      locate: (Bool) -> NeonQuotaReader.Tool? = { _ in NeonQuotaTests.tool },
                      cancelled: () -> Bool = { false }, uptime: () -> TimeInterval = { 0 },
                      isExecutable: (NeonQuotaReader.Tool) -> Bool = { _ in true }) -> NeonQuotaReader.Outcome {
        NeonQuotaReader.read(cached: cached, previous: previous, home: "/fake/home", inherited: inherited, runner: runner,
                             locate: locate, now: { Self.date }, isCancelled: cancelled, uptime: uptime, isExecutable: isExecutable)
    }

    func testReaderLimitsCommandsEnvironmentAndIDs() throws {
        let runner = Runner(Self.output(Self.orgsJSON), Self.output(Self.listJSON), Self.output("[]"),
                            Self.output(Self.shopJSON), Self.output(Self.blogJSON))
        for bad in ["--help", "", "fake id", "fake/id", "fake\n", "é", String(repeating: "a", count: 129)] {
            XCTAssertFalse(NeonQuota.validID(bad))
            XCTAssertNil(NeonQuotaReader.Command.projects(orgID: bad).arguments)
            XCTAssertNil(NeonQuotaReader.Command.project(id: bad).arguments)
        }
        XCTAssertTrue(NeonQuota.validID("a" + String(repeating: "_", count: 127)))
        let allowed = ["USER": "fake", "LOGNAME": "fake", "TMPDIR": "/fake/tmp", "XDG_CONFIG_HOME": "/fake/xdg",
                       "NEON_CONFIG_DIR": "/fake/neon", "NEONCTL_CONFIG_DIR": "/fake/neonctl", "NEON_PROFILE": "fake"]
        let inherited = allowed.merging(["NEON_API_KEY": "fake", "NEON_API_HOST": "fake", "DEBUG": "true", "HOME": "/wrong"]) { current, _ in current }
        let outcome = read(runner, inherited: inherited)
        guard case .success(let value, let tool) = outcome else { return XCTFail("Expected success") }
        XCTAssertEqual(value.orgCount, 2)
        XCTAssertEqual(value.projects.map(\.id), [Self.shopID, Self.blogID])
        XCTAssertEqual(tool, Self.tool)
        let flags = ["-o", "json", "--no-analytics"]
        XCTAssertEqual(runner.calls.map { $0.command.arguments }, [
            ["orgs", "list"] + flags, ["projects", "list", "--org-id", Self.orgID] + flags,
            ["projects", "list", "--org-id", Self.otherOrgID] + flags,
            ["projects", "get", Self.shopID] + flags, ["projects", "get", Self.blogID] + flags,
        ])
        let directory = try XCTUnwrap(runner.calls.first?.cwd)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory))
        for call in runner.calls {
            XCTAssertEqual(call.cwd, directory)
            XCTAssertEqual(call.command.timeout, 30)
            XCTAssertEqual(call.command.stdoutLimit, 4 * 1024 * 1024)
            XCTAssertEqual(call.environment, allowed.merging(
                ["HOME": "/fake/home", "PATH": "/fake/bin:/usr/bin", "CI": "true", "NO_COLOR": "1"]) { current, _ in current })
        }
        let invalid = Runner(Self.output(#"[{"id":"--help"}]"#))
        XCTAssertEqual(read(invalid), .failure(.unexpected))
        XCTAssertEqual(invalid.calls.count, 1)
    }

    func testToolSelectionAndDeepRetry() {
        let bins = ["neon": "/fake/neon/bin/neon", "neonctl": "/fake/neonctl/bin/neonctl", "node": "/fake/node/bin/node"]
        for (omit, expected) in [(["neonctl"], "neon"), (["neon"], "neonctl"), ([], "neonctl")] {
            let tool = NeonQuotaReader.resolveTool(loginPath: ["/fake/node/bin", "/fake/login", "/usr/bin"]) {
                omit.contains($0) ? nil : bins[$0]
            }
            XCTAssertEqual(tool?.name, expected)
            XCTAssertEqual(tool?.searchPath,
                           ["/fake/\(expected)/bin", "/fake/node/bin", "/fake/login", "/usr/bin", "/bin", "/usr/sbin", "/sbin"])
        }
        XCTAssertNil(NeonQuotaReader.resolveTool(loginPath: []) { _ in nil })
        XCTAssertEqual(read(Runner(), locate: { _ in nil }), .failure(.toolMissing))
        let deep = NeonQuotaReader.Tool(path: "/fake/deep/neon", searchPath: ["/fake/deep", "/fake/node"])
        let runner = Runner(Self.output(status: 127), Self.output("[]"))
        var lookups: [Bool] = []
        let result = read(runner, cached: Self.tool, locate: { lookups.append($0); return deep })
        XCTAssertEqual(result, .success(.init(projects: [], orgCount: 0, unreadProjects: 0, unreadOrgs: 0, readAt: Self.date), tool: deep))
        XCTAssertEqual(lookups, [true])
        XCTAssertEqual(runner.calls.map { $0.command.executable }, [Self.tool.path, deep.path])
        XCTAssertEqual(runner.calls.last?.environment["PATH"], "/fake/deep:/fake/node")
        let bothFail = Runner(Self.output(status: 127), Self.output(status: 126))
        XCTAssertEqual(read(bothFail), .failure(.nodeMissing))
        XCTAssertEqual(bothFail.calls.count, 2)
        let onlyDeep = Runner(Self.output(status: 127))
        XCTAssertEqual(read(onlyDeep, locate: { $0 ? deep : nil }), .failure(.nodeMissing))
        XCTAssertEqual(onlyDeep.calls.count, 1)
    }

    func testReaderPreservesPartialDataAndRemovesDeletedProjects() {
        var oldShop = Self.project(at: Self.date - Self.day)
        oldShop.name = "fake-old-shop"
        var oldBlog = oldShop
        oldBlog.id = Self.blogID
        var deleted = oldShop
        deleted.id = "fake-deleted"
        var oldLab = oldShop
        oldLab.id = "fake-lab"
        oldLab.orgID = Self.otherOrgID
        let previous = Self.snapshot([oldShop, oldBlog, deleted, oldLab])
        let runner = Runner(Self.output(Self.orgsJSON), Self.output(Self.listJSON), Self.output("<html>"),
                            Self.output(Self.shopJSON), Self.output(timedOut: true))
        guard case .success(let result, _) = read(runner, previous: previous) else { return XCTFail("Expected partial result") }
        XCTAssertEqual(result.unreadOrgs, 1)
        XCTAssertEqual(result.unreadProjects, 1)
        XCTAssertEqual(result.projects.map(\.id), [Self.shopID, Self.blogID, oldLab.id])
        XCTAssertEqual(result.projects[0].readAt, Self.date)
        XCTAssertEqual(result.projects.dropFirst().map(\.readAt), [oldBlog.readAt, oldLab.readAt])
        XCTAssertEqual(result.projects.dropFirst().map(\.lastReadFailed), [true, true])
        XCTAssertEqual(result.projects.last?.plan, .other)

        let new = Runner(Self.output(Self.orgsJSON), Self.output(Self.listJSON), Self.output("[]"),
                         Self.output(Self.shopJSON), Self.output(timedOut: true))
        guard case .success(let partial, _) = read(new) else { return XCTFail("Expected partial result") }
        XCTAssertNil(partial.projects.last?.readAt)
        XCTAssertNil(partial.projects.last?.transferBytes)
        let allFail = Runner(Self.output(Self.orgsJSON), Self.output(timedOut: true), Self.output("<html>"))
        guard case .incomplete(_, _, .timeout) = read(allFail) else { return XCTFail("Expected the first error") }
    }

    func testReaderAbortsOnSessionLossCancellationAndTruncatedOutput() {
        let signedOut = Runner(Self.output(Self.orgsJSON), Self.output(Self.listJSON), Self.output("[]"), Self.output(Self.shopJSON),
                               Self.output(status: 1, stderr: "rejected the stored session"))
        XCTAssertEqual(read(signedOut), .failure(.signedOut))
        XCTAssertEqual(signedOut.calls.count, 5)
        let truncated = Runner(Self.output("[]", complete: false))
        XCTAssertEqual(read(truncated), .failure(.unexpected))
        let cancelled = Runner(Self.output(Self.orgsJSON))
        XCTAssertEqual(read(cancelled, cancelled: { !cancelled.calls.isEmpty }), .cancelled)
        XCTAssertEqual(cancelled.calls.count, 1)
        let empty = Runner()
        XCTAssertEqual(read(empty, cancelled: { true }), .cancelled)
        XCTAssertTrue(empty.calls.isEmpty)
    }

    func testReaderCapsIndividualCommandsAndTotalTime() {
        var elapsed: TimeInterval = 0
        let runner = Runner(Self.output(Self.orgsJSON), Self.output(Self.listJSON), Self.output("<html>"),
                            Self.output(Self.shopJSON), Self.output(timedOut: true))
        runner.onCall = { call in
            if call == 4 { elapsed = 235 }
            if call == 5 { elapsed = 240 }
        }
        guard case .success(let result, _) = read(runner, uptime: { elapsed }) else { return XCTFail("Expected partial result") }
        XCTAssertEqual(runner.calls.map { $0.command.timeout }, [30, 30, 30, 30, 5])
        XCTAssertEqual(result.unreadOrgs, 1)
        XCTAssertEqual(result.unreadProjects, 1)
        XCTAssertEqual(result.projects.first?.readAt, Self.date)
        XCTAssertNil(result.projects.last?.readAt)
    }
}

extension NeonQuotaTests {
    private actor ReadGate {
        var outcomes: [NeonQuotaReader.Outcome]
        var calls = 0
        var inFlight = 0
        var peak = 0
        private var pauseNext = false
        private var paused: CheckedContinuation<Void, Never>?

        init(_ outcomes: [NeonQuotaReader.Outcome]) { self.outcomes = outcomes }

        func pause() { pauseNext = true }

        func release() {
            paused?.resume()
            paused = nil
        }

        func read() async -> NeonQuotaReader.Outcome {
            calls += 1
            inFlight += 1
            peak = max(peak, inFlight)
            defer { inFlight -= 1 }
            let result = outcomes.isEmpty ? .cancelled : outcomes.removeFirst()
            if pauseNext {
                pauseNext = false
                await withCheckedContinuation { paused = $0 }
            }
            return result
        }
    }

    @MainActor
    private final class Clock {
        var date = NeonQuotaTests.date
    }

    private static func success(_ used: Double, compute: Double? = nil, at date: Date = date) -> NeonQuotaReader.Outcome {
        .success(snapshot([project(used: used, compute: compute, at: date)], at: date), tool: tool)
    }

    private final class TestPreferences: NeonQuotaPreferences {
        var config = Config()
    }

    @MainActor
    private func withPreferences(_ body: (TestPreferences, UserDefaults) async throws -> Void) async throws {
        let suite = "CalaTests.Neon.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try await body(TestPreferences(), defaults)
    }

    @MainActor
    private func waitUntil(_ reason: String, _ predicate: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await predicate() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail(reason)
        throw TestTimeout()
    }

    private struct TestTimeout: Error {}

    func testSavedTrayOrderInsertsNeonAfterProjects() throws {
        let saved = Data("""
            {"trayOrder":["__t_mail","__t_projects","__t_docker"],"trayLayout":{"__t_mail":"more"},
             "neonConnected":true,"neonNotify":false}
            """.utf8)
        let config = try JSONDecoder().decode(Config.self, from: saved)
        let projects = try XCTUnwrap(config.barTrayIDs.firstIndex(of: trayProjects))
        XCTAssertEqual(Array(config.barTrayIDs.dropFirst(projects).prefix(3)), [trayProjects, trayNeon, trayDocker])
        XCTAssertEqual(config.place(trayMail), .more)
        XCTAssertTrue(config.neonConnected)
        XCTAssertFalse(config.neonNotify)
    }

    @MainActor
    func testNeonReadsWhenProjectsIsHiddenAndStopsWhenNeonIsHidden() async throws {
        try await withPreferences { preferences, defaults in
            preferences.config.neonConnected = true
            preferences.config.trayLayout[trayProjects] = TrayPlace.hidden.rawValue
            let gate = ReadGate([Self.success(0.74), Self.success(0.92)])
            let service = NeonQuotaStore(config: preferences, defaults: defaults, now: { Self.date },
                                         read: { _, _ in await gate.read() })
            defer { service.stop() }
            func wanted() -> Set<TrayService> {
                let shown = TrayServicePlan.visibleItems(TrayItems.all.map(\.id), place: preferences.config.place)
                return TrayServicePlan.wanted(visible: shown, welcomeDone: true)
            }
            for place in [TrayPlace.bar, .more] {
                preferences.config.trayLayout[trayNeon] = place.rawValue
                XCTAssertTrue(wanted().contains(.neon))
                XCTAssertFalse(wanted().contains(.projects))
            }
            service.start()
            try await waitUntil("Neon did not read with Projects hidden") { service.snapshot != nil }
            var canSend: (@MainActor () -> Bool)?
            service.deliver = { _, check, _ in canSend = check }
            service.refresh()
            try await waitUntil("Neon must be ready to send an alert") { canSend != nil }
            XCTAssertEqual(canSend?(), true)

            preferences.config.trayLayout[trayNeon] = TrayPlace.hidden.rawValue
            XCTAssertFalse(wanted().contains(.neon))
            XCTAssertEqual(canSend?(), false)
            service.stop()
            service.refresh()
            service.panelOpened()
            let calls = await gate.calls
            XCTAssertEqual(calls, 2)
        }
    }

    @MainActor
    func testStoreConnectionAndDiskOnlyCheck() async throws {
        try await withPreferences { config, defaults in
            let gate = ReadGate([.failure(.signedOut), Self.success(0.92)])
            let store = NeonQuotaStore(config: config, defaults: defaults, now: { Self.date },
                                       read: { _, _ in await gate.read() }, locateOnDisk: {
                XCTAssertFalse(Thread.isMainThread)
                return Self.tool
            })
            defer { store.stop() }
            store.checkTool()
            try await waitUntil("Tool check did not finish") { store.toolChecked }
            XCTAssertEqual(store.toolName, "neonctl")
            store.start()
            store.panelOpened()
            store.refresh()
            let idleCalls = await gate.calls
            XCTAssertEqual(idleCalls, 0)
            store.stop()

            store.connect()
            try await waitUntil("Failed connection did not finish") { !store.connecting }
            XCTAssertEqual(store.problem, .signedOut)
            XCTAssertFalse(store.connected)
            XCTAssertFalse(config.config.neonConnected)

            store.deliver = { _, _, done in
                XCTFail("First connection should establish the baseline silently")
                done(false)
            }
            store.connect()
            try await waitUntil("Successful connection did not finish") { !store.connecting }
            XCTAssertTrue(store.connected)
            XCTAssertTrue(config.config.neonConnected)
            XCTAssertNil(store.problem)
            XCTAssertEqual(store.bar?.level, .critical)
            store.refresh()
            let calls = await gate.calls
            XCTAssertEqual(calls, 2)

            store.disconnect()
            XCTAssertFalse(config.config.neonConnected)
            XCTAssertNil(store.snapshot)
            XCTAssertNil(store.bar)
            XCTAssertNil(defaults.data(forKey: "neonAlertRecords"))
        }
    }

    @MainActor
    func testStoreSerializesCancellationAndRejectsLateResults() async throws {
        try await withPreferences { config, defaults in
            let gate = ReadGate([Self.success(0.92), .failure(.signedOut), Self.success(0.78)])
            let store = NeonQuotaStore(config: config, defaults: defaults, now: { Self.date },
                                       read: { _, _ in await gate.read() })
            defer { store.stop() }
            await gate.pause()
            store.connect()
            store.connect()
            try await waitUntil("First read did not start") { await gate.calls == 1 }
            store.disconnect()
            XCTAssertFalse(store.connecting)
            store.connect()
            XCTAssertTrue(store.connecting)
            let callsWhilePaused = await gate.calls
            XCTAssertEqual(callsWhilePaused, 1)
            await gate.release()
            try await waitUntil("Replacement read did not finish") { !store.connecting }
            XCTAssertFalse(store.connected)
            XCTAssertNil(store.snapshot)
            XCTAssertEqual(store.problem, .signedOut)
            let peak = await gate.peak
            XCTAssertEqual(peak, 1)

            await gate.pause()
            store.connect()
            try await waitUntil("Third read did not start") { await gate.calls == 3 }
            store.stop()
            await gate.release()
            try await waitUntil("Cancelled read did not finish") { await gate.inFlight == 0 }
            XCTAssertFalse(store.connected)
            XCTAssertNil(store.snapshot)
            XCTAssertFalse(config.config.neonConnected)
        }
    }

    @MainActor
    func testStorePanelCadenceBackoffAndClockRollback() async throws {
        try await withPreferences { config, defaults in
            let clock = Clock()
            let gate = ReadGate([Self.success(0.74), .failure(.offline), .failure(.offline), .failure(.rateLimited),
                                 Self.success(0.74), Self.success(0.74)])
            let store = NeonQuotaStore(config: config, defaults: defaults, now: { clock.date },
                                       read: { _, _ in await gate.read() })
            defer { store.stop() }
            store.start()
            store.connect()
            try await waitUntil("Connection did not finish") { store.connected && !store.connecting }
            clock.date += 9 * 60
            store.panelOpened()
            XCTAssertFalse(store.refreshing)
            clock.date += 2 * 60
            store.panelOpened()
            try await waitUntil("Panel did not refresh after eleven minutes") { !store.refreshing && store.problem == .offline }
            store.refresh()
            try await waitUntil("Second failure did not finish") {
                let calls = await gate.calls
                return !store.refreshing && calls >= 3
            }
            store.refresh()
            try await waitUntil("Rate limit did not finish") { !store.refreshing && store.problem == .rateLimited }
            XCTAssertNotNil(store.snapshot)
            clock.date += 11 * 60
            store.panelOpened()
            XCTAssertFalse(store.refreshing)
            clock.date += 9 * 60
            store.panelOpened()
            try await waitUntil("Rate-limit wait did not expire") { !store.refreshing && store.problem == nil }

            store.stop()
            clock.date += 20 * 60
            store.start()
            XCTAssertFalse(store.refreshing)
            clock.date = Self.date
            store.panelOpened()
            try await waitUntil("Clock rollback did not trigger a read") {
                let calls = await gate.calls
                return !store.refreshing && calls == 6
            }
        }
    }

    @MainActor
    func testStoreRetriesFailedDeliveryPersistsSuccessAndAdvancesWhenMuted() async throws {
        try await withPreferences { config, defaults in
            let gate = ReadGate([Self.success(0.74, compute: 0.74), Self.success(0.91, compute: 0.74),
                                 Self.success(0.91, compute: 0.74), Self.success(0.91, compute: 0.92),
                                 Self.success(0.91, compute: 0.92), Self.success(1, compute: 0.92)])
            let first = NeonQuotaStore(config: config, defaults: defaults, now: { Self.date },
                                       read: { _, _ in await gate.read() })
            first.start()
            defer { first.stop() }
            var offered: [NeonQuota.Alert] = []
            first.deliver = { alert, isCurrent, done in
                XCTAssertTrue(isCurrent())
                offered.append(alert)
                done(offered.count > 1)
            }
            first.connect()
            try await waitUntil("Connection did not finish") { !first.connecting }
            XCTAssertTrue(offered.isEmpty)
            first.refresh()
            try await waitUntil("First delivery was not attempted") { !first.refreshing && offered.count == 1 }
            first.refresh()
            try await waitUntil("Failed notification was not retried") { !first.refreshing && offered.count == 2 }
            XCTAssertEqual(offered.map(\.level), [.critical, .critical])

            config.config.neonNotify = false
            first.refresh()
            try await waitUntil("Muted refresh did not finish") {
                let calls = await gate.calls
                return !first.refreshing && calls == 4
            }
            config.config.neonNotify = true
            first.refresh()
            try await waitUntil("Unmuted refresh did not finish") {
                let calls = await gate.calls
                return !first.refreshing && calls == 5
            }
            XCTAssertEqual(offered.count, 2)
            first.stop()

            let restarted = NeonQuotaStore(config: config, defaults: defaults, now: { Self.date },
                                           read: { _, _ in await gate.read() })
            defer { restarted.stop() }
            restarted.deliver = { alert, _, done in offered.append(alert); done(true) }
            restarted.start()
            try await waitUntil("Restored connection did not refresh") { !restarted.refreshing && restarted.snapshot != nil }
            XCTAssertEqual(offered.map(\.level), [.critical, .critical, .limit])
            XCTAssertEqual(offered.last?.metric, .transfer)
        }
    }

    @MainActor
    func testStoreDeduplicatesDeliveryAndInvalidatesCallbacksOnDisconnect() async throws {
        try await withPreferences { config, defaults in
            let gate = ReadGate([Self.success(0.74), Self.success(0.91), Self.success(0.91)])
            let store = NeonQuotaStore(config: config, defaults: defaults, now: { Self.date },
                                       read: { _, _ in await gate.read() })
            defer { store.stop() }
            var checks: [@MainActor () -> Bool] = []
            var completions: [@MainActor (Bool) -> Void] = []
            store.deliver = { _, isCurrent, done in
                checks.append(isCurrent)
                completions.append(done)
            }
            store.start()
            store.connect()
            try await waitUntil("Connection did not finish") { !store.connecting }
            store.refresh()
            try await waitUntil("Notification not offered") { !store.refreshing && checks.count == 1 }
            store.refresh()
            try await waitUntil("Duplicate check did not finish") {
                let calls = await gate.calls
                return !store.refreshing && calls == 3
            }
            XCTAssertEqual(checks.count, 1)
            let current = try XCTUnwrap(checks.first)
            let complete = try XCTUnwrap(completions.first)
            XCTAssertTrue(current())
            store.disconnect()
            XCTAssertFalse(current())
            complete(true)
            XCTAssertNil(defaults.data(forKey: "neonAlertRecords"))
        }
    }
}

extension NeonQuotaTests {
    func testAlertKeysAreOpaqueAndAnomalousCyclesArePruned() throws {
        let project = Self.project(used: 0.95)
        let view = Self.snapshot([project])
        let key = NeonQuota.alertKey(projectID: project.id, metric: .transfer)
        XCTAssertEqual(key, "653562b42292b6f82c8b8fe93ec7c06a")
        XCTAssertNotEqual(key, NeonQuota.alertKey(projectID: project.id, metric: .compute))
        let old: [String: NeonQuota.AlertRecord] = [
            key: .init(cycleEnd: try XCTUnwrap(project.cycle?.end), level: .ok),
            "anomalous": .init(cycleEnd: Self.date + 400 * Self.day, level: .ok)
        ]
        let result = NeonQuota.planAlerts(view, records: old, now: Self.date)
        let alert = try XCTUnwrap(result.alerts.first)
        XCTAssertNil(result.records["anomalous"])
        XCTAssertFalse(alert.notificationID.contains(project.id))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(result.records), as: UTF8.self).contains(project.id))
        let anomaly = Self.project(used: 0.98, cycleDays: 400)
        XCTAssertTrue(NeonQuota.planAlerts(Self.snapshot([anomaly]), records: [:], now: Self.date).records.isEmpty)
    }

    func testFutureReadingIsStaleBeyondClockTolerance() {
        let project = Self.project(used: 0.75, at: Self.date + 1)
        XCTAssertEqual(NeonQuota.freshness(project, now: Self.date), .current)
        let rolledBack = Self.date - 60
        XCTAssertEqual(NeonQuota.freshness(project, now: rolledBack), .stale)
        XCTAssertNil(NeonQuota.meter(.transfer, of: project, now: rolledBack)?.runOut)
        let key = NeonQuota.alertKey(projectID: project.id, metric: .transfer)
        let prior = [key: NeonQuota.AlertRecord(cycleEnd: Self.date + Self.day * 25, level: .ok)]
        XCTAssertTrue(NeonQuota.planAlerts(Self.snapshot([project]), records: prior, now: rolledBack).alerts.isEmpty)
    }

    func testRealDeepLocatorUsesFilteredLoginEnvironment() throws {
        let directory = try XCTUnwrap(ToolProcess.makeWorkingDirectory())
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/neonctl"
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
        let frame = (["__CALA_ENV__", directory] + Array(repeating: "", count: 13) + ["__CALA_ENV_END__"]).joined(separator: "\0")
        let runner = Runner(Self.output(frame))
        let inherited = ["PATH": "/usr/bin", "USER": "fake", "NEON_API_KEY": "fake", "DEBUG": "1",
                         "NODE_OPTIONS": "--inspect", "AWS_SECRET_ACCESS_KEY": "fake", "ZDOTDIR": "/fake"]
        let tool = NeonQuotaReader.locate(home: directory, deep: true, runner: runner, developerTools: true,
                                         inherited: inherited, shellName: { "/bin/zsh" })
        XCTAssertEqual(tool?.path, path)
        XCTAssertEqual(runner.calls.map { $0.command.executable }, ["/bin/zsh"])
        XCTAssertEqual(runner.calls.first?.environment, ["HOME": directory, "PATH": "/usr/bin", "USER": "fake"])
        XCTAssertTrue(NeonQuotaReader.executable(try XCTUnwrap(tool)))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        XCTAssertFalse(NeonQuotaReader.executable(try XCTUnwrap(tool)))
    }

    func testReaderRelocatesAnUnusableCachedPath() {
        let runner = Runner(Self.output("[]"))
        let old = NeonQuotaReader.Tool(path: "/missing/fake-neonctl", searchPath: [])
        let result = read(runner, cached: old, isExecutable: NeonQuotaReader.executable)
        guard case .success(_, let found) = result else { return XCTFail("Expected relocation") }
        XCTAssertEqual(found, Self.tool)
        XCTAssertEqual(runner.calls.map { $0.command.executable }, [Self.tool.path])
    }

    func testReaderPrioritizesNeverReadThenOldestAcrossOrganizations() {
        let newProject = "fake-new"
        let otherList = "[{\"id\":\"\(newProject)\"}]"
        let previousShop = Self.project(at: Self.date - 60)
        var previousBlog = Self.project(at: Self.date - 600)
        previousBlog.id = Self.blogID
        let runner = Runner(Self.output(Self.orgsJSON), Self.output(Self.listJSON), Self.output(otherList),
                            Self.output("{\"id\":\"\(newProject)\"}"), Self.output(Self.blogJSON))
        var elapsed: TimeInterval = 0
        runner.onCall = { if $0 == 5 { elapsed = 240 } }
        let outcome = read(runner, previous: Self.snapshot([previousShop, previousBlog]), uptime: { elapsed })
        guard case .success(let result, _) = outcome else { return XCTFail("Expected partial result") }
        XCTAssertEqual(runner.calls.suffix(2).map { $0.command.arguments[2] }, [newProject, Self.blogID])
        XCTAssertEqual(result.projects.first?.readAt, previousShop.readAt)
        XCTAssertEqual(result.unreadProjects, 1)
    }

    func testRetainedDetailUsesCurrentOrganizationPlan() {
        let runner = Runner(Self.output(Self.orgsJSON.replacingOccurrences(of: "\"free\"", with: "\"launch\"")),
                            Self.output(Self.listJSON), Self.output("[]"),
                            Self.output(Self.blogJSON), Self.output(timedOut: true))
        let old = Self.project(at: Self.date - 60)
        guard case .success(let result, _) = read(runner, previous: Self.snapshot([old])) else {
            return XCTFail("Expected partial result")
        }
        XCTAssertEqual(result.projects.first?.plan, .other)
        XCTAssertEqual(result.projects.first?.readAt, old.readAt)
        XCTAssertEqual(result.projects.first?.transferBytes, old.transferBytes)
    }
}

extension NeonQuotaTests {
    @MainActor
    func testSettingsKeepsKnownExecutableAndDisconnectClearsCachedTool() async throws {
        try await withPreferences { config, defaults in
            let gate = ReadGate([Self.success(0.74), Self.success(0.74)])
            let checkedKnownPath = expectation(description: "Checks the executable from the previous read")
            let checkedAfterDisconnect = expectation(description: "Looks on disk after disconnect")
            let alternative = NeonQuotaReader.Tool(path: "/fake/bin/neon", searchPath: [])
            let store = NeonQuotaStore(config: config, defaults: defaults, now: { Self.date }, read: { cached, _ in
                XCTAssertNil(cached)
                return await gate.read()
            }, locateOnDisk: {
                checkedAfterDisconnect.fulfill()
                return alternative
            }, isExecutable: {
                XCTAssertEqual($0, Self.tool)
                checkedKnownPath.fulfill()
                return true
            })
            defer { store.stop() }
            store.connect()
            try await waitUntil("Connection did not finish") { store.connected }
            store.checkTool()
            await fulfillment(of: [checkedKnownPath], timeout: 1)
            XCTAssertEqual(store.toolName, Self.tool.name)
            store.disconnect()
            await fulfillment(of: [checkedAfterDisconnect], timeout: 1)
            try await waitUntil("Disk lookup did not publish") { store.toolChecked && store.toolName == "neon" }
            store.connect()
            try await waitUntil("Reconnection did not finish") { store.connected }
        }
    }

    @MainActor
    func testDeliveryCompletionImmediatelyOffersTheHigherPendingLevel() async throws {
        try await withPreferences { config, defaults in
            let gate = ReadGate([Self.success(0.74), Self.success(0.76), Self.success(0.92)])
            let store = NeonQuotaStore(config: config, defaults: defaults, now: { Self.date },
                                       read: { _, _ in await gate.read() })
            defer { store.stop() }
            var offered: [NeonQuota.Level] = []
            var check: (@MainActor () -> Bool)?
            var finish: (@MainActor (Bool) -> Void)?
            store.deliver = { alert, current, done in
                offered.append(alert.level)
                if alert.level == .warning {
                    check = current
                    finish = done
                } else {
                    XCTAssertTrue(current())
                    done(true)
                }
            }
            store.start()
            store.connect()
            try await waitUntil("Connection did not finish") { !store.connecting }
            store.refresh()
            try await waitUntil("Warning was not offered") { offered == [.warning] && !store.refreshing }
            store.refresh()
            try await waitUntil("Higher reading did not finish") { store.bar?.level == .critical && !store.refreshing }
            XCTAssertEqual(offered, [.warning])
            XCTAssertEqual(check?(), false)
            finish?(false)
            XCTAssertEqual(offered, [.warning, .critical])
        }
    }

    @MainActor
    func testHideInvalidatesAnOfferButStillRecordsAlreadySentDelivery() async throws {
        try await withPreferences { config, defaults in
            let gate = ReadGate([Self.success(0.74), Self.success(0.92), Self.success(0.92)])
            let clock = Clock()
            let store = NeonQuotaStore(config: config, defaults: defaults, now: { clock.date },
                                       read: { _, _ in await gate.read() })
            defer { store.stop() }
            var completion: (@MainActor (Bool) -> Void)?
            var current: (@MainActor () -> Bool)?
            var offers = 0
            store.deliver = { _, isCurrent, done in
                offers += 1
                current = isCurrent
                completion = done
            }
            store.start()
            store.connect()
            try await waitUntil("Connection did not finish") { !store.connecting }
            store.refresh()
            try await waitUntil("Offer did not appear") { offers == 1 && !store.refreshing }
            XCTAssertEqual(current?(), true)
            store.stop()
            XCTAssertEqual(current?(), false)
            completion?(true)
            clock.date += 3_601
            store.start()
            try await waitUntil("Restart did not read") {
                let calls = await gate.calls
                return calls == 3 && !store.refreshing
            }
            XCTAssertEqual(offers, 1)
        }
    }

    private actor TickGate {
        var ticks = 0
        private var continuation: CheckedContinuation<Void, Error>?

        func wait() async throws {
            ticks += 1
            try await withCheckedThrowingContinuation { continuation = $0 }
        }

        func fire(cancelled: Bool = false) {
            if cancelled {
                continuation?.resume(throwing: CancellationError())
            } else {
                continuation?.resume()
            }
            continuation = nil
        }
    }

    @MainActor
    func testTimerUsesInjectedClockAndWakeup() async throws {
        try await withPreferences { config, defaults in
            let clock = Clock()
            let timer = TickGate()
            let reads = ReadGate([Self.success(0.74), Self.success(0.92)])
            let store = NeonQuotaStore(config: config, defaults: defaults, now: { clock.date },
                                       read: { _, _ in await reads.read() }, waitForTick: { try await timer.wait() })
            defer {
                store.stop()
                Task { await timer.fire(cancelled: true) }
            }
            store.start()
            store.connect()
            try await waitUntil("Timer did not start") { await timer.ticks == 1 }
            clock.date += 3_599
            await timer.fire()
            try await waitUntil("Timer did not schedule another tick") { await timer.ticks == 2 }
            let earlyCalls = await reads.calls
            XCTAssertEqual(earlyCalls, 1)
            clock.date += 1
            await timer.fire()
            try await waitUntil("Timer did not refresh when due") { store.bar?.level == .critical && !store.refreshing }
        }
    }

    private final class GroupProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var groups: [Int32] = []
        func kill(_ group: Int32) { lock.withLock { groups.append(group) } }
        var killed: [Int32] { lock.withLock { groups } }
    }

    @MainActor
    func testQuitStopsWaitingIfSpawnHoldsTheGroupLock() {
        let probe = GroupProbe()
        let scope = ToolProcess.GroupScope(killGroup: { probe.kill($0) })
        let spawning = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let worker = DispatchGroup()
        DispatchQueue.global().async(group: worker) {
            _ = scope.spawn {
                spawning.signal()
                _ = release.wait(timeout: .now() + 3)
                return (42, 0)
            }
        }
        let ready = spawning.wait(timeout: .now() + 1)
        XCTAssertEqual(ready, .success)
        if ready == .success {
            let started = ProcessInfo.processInfo.systemUptime
            scope.close()
            XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 1.5)
            XCTAssertTrue(probe.killed.isEmpty)
        }
        release.signal()
        XCTAssertEqual(worker.wait(timeout: .now() + 1), .success)
        scope.close()
        XCTAssertEqual(probe.killed, [42])
    }

    @MainActor
    func testQuitClosesLiveGroupsEvenWhenProjectsIsHidden() async throws {
        try await withPreferences { config, defaults in
            let gate = ReadGate([Self.success(0.92)])
            let probe = GroupProbe()
            let scope = ToolProcess.GroupScope(killGroup: { probe.kill($0) })
            let store = NeonQuotaStore(config: config, defaults: defaults, now: { Self.date }, read: { _, _ in
                // Simulate the process group of a pending read without running a tool.
                XCTAssertEqual(scope.spawn { (42, 0) }.1, 0)
                return await gate.read()
            }, processScope: scope)
            await gate.pause()
            store.connect()
            try await waitUntil("Hidden connection did not start") { await gate.calls == 1 }
            store.shutdown()
            XCTAssertEqual(probe.killed, [42])
            XCTAssertEqual(scope.spawn {
                XCTFail("Quit allowed another launch")
                return (43, 0)
            }.1, ECANCELED)
            store.shutdown()
            store.connect()
            let calls = await gate.calls
            XCTAssertEqual(calls, 1)
            await gate.release()
            XCTAssertFalse(store.connected)
            XCTAssertEqual(probe.killed, [42])
        }
    }
}

extension NeonQuotaTests {
    func testConfirmedMoveWinsAndFailedListsReconcilePlans() throws {
        let freeOrg = #"{"id":"org-fake-00000001","name":"Fake Studio","plan":"launch"}"#
        let otherOrg = #"{"id":"org-fake-00000002","name":"Fake Labs","plan":"free"}"#
        let newList = "[{\"id\":\"\(Self.shopID)\"}]"
        let contender = Runner(Self.output("[\(freeOrg),\(otherOrg)]"), Self.output(timedOut: true),
                               Self.output(newList), Self.output(Self.shopJSON))
        let shop = Self.project()
        var blog = Self.project()
        blog.id = Self.blogID
        guard case .success(let result, _) = read(contender, previous: Self.snapshot([shop, blog])) else {
            return XCTFail("Expected a partial result")
        }
        XCTAssertEqual(result.projects.map(\.id), [Self.shopID, Self.blogID])
        XCTAssertEqual(result.projects.first?.orgID, Self.otherOrgID)
        XCTAssertEqual(result.projects.last?.plan, .other)
        XCTAssertEqual(result.projects.last?.lastReadFailed, true)
        XCTAssertEqual(result.projects.last?.readAt, blog.readAt)
    }

    func testFailedDetailNeverPromotesOldPaidOrConflictingPlans() {
        for plan in [NeonQuota.Plan.other, .unknown] {
            let runner = Runner(Self.output(Self.orgsJSON), Self.output(Self.listJSON), Self.output("[]"),
                                Self.output(Self.blogJSON), Self.output(timedOut: true))
            let old = Self.project(used: 0.9, plan: plan, at: Self.date - 60)
            guard case .success(let result, _) = read(runner, previous: Self.snapshot([old])) else {
                return XCTFail("Expected a partial result")
            }
            XCTAssertEqual(result.projects.first?.plan, .unknown)
            XCTAssertEqual(result.projects.first?.readAt, old.readAt)
            XCTAssertEqual(result.projects.first?.lastReadFailed, true)
            XCTAssertEqual(result.projects.last?.lastReadFailed, false)
        }
    }

    func testFailedDetailAfterMoveKeepsTheNameWithoutTheOldOrganizationUsage() throws {
        let old = Self.project(used: 0.95, compute: 0.8, at: Self.date - 60)
        let orgs = Self.orgsJSON.replacingOccurrences(of: "launch", with: "free")
        let destination = "[{\"id\":\"\(old.id)\",\"name\":\"fake-renamed\"}]"
        let runner = Runner(Self.output(orgs), Self.output("[]"), Self.output(destination), Self.output(timedOut: true))
        guard case .success(let result, _) = read(runner, previous: Self.snapshot([old])) else {
            return XCTFail("Expected a partial result")
        }
        let moved = try XCTUnwrap(result.projects.first)
        XCTAssertEqual(moved.orgID, Self.otherOrgID)
        XCTAssertEqual(moved.name, old.name)
        XCTAssertNil(moved.transferBytes)
        XCTAssertNil(moved.computeSeconds)
        XCTAssertNil(moved.cycle)
        XCTAssertNil(moved.readAt)
        XCTAssertTrue(moved.lastReadFailed)
    }

    func testAllTimedOutDetailsMoveBehindUnattemptedProjects() {
        var uptime: TimeInterval = 0
        let first = Runner(Self.output(Self.orgsJSON), Self.output(Self.listJSON), Self.output("<html>"),
                           Self.output(timedOut: true))
        first.onCall = { if $0 == 4 { uptime = 240 } }
        guard case .incomplete(let saved, _, _) = read(first, uptime: { uptime }) else {
            return XCTFail("Expected the failed attempt to preserve its progress")
        }
        XCTAssertNotNil(saved.projects.first?.lastAttemptAt)
        XCTAssertNil(saved.projects.last?.lastAttemptAt)
        let next = Runner(Self.output(Self.orgsJSON), Self.output(Self.listJSON), Self.output("[]"),
                          Self.output(Self.blogJSON), Self.output(timedOut: true))
        guard case .success(let result, _) = read(next, previous: saved) else { return XCTFail("Expected progress") }
        XCTAssertEqual(next.calls[3].command.arguments[2], Self.blogID)
        XCTAssertEqual(result.projects.last?.readAt, Self.date)
        XCTAssertEqual(result.projects.first?.lastReadFailed, true)
    }

    func testLeastRemainingExcludesEndedCyclesAndIgnoresPaceRanking() throws {
        var expired = Self.project(used: 1)
        expired.cycle?.end = Self.date
        var pace = Self.project(used: 0.2)
        pace.id = "fake-paced"
        pace.cycle?.start = Self.date - Self.day
        var greater = Self.project(used: 0.7)
        greater.id = "fake-greater"
        greater.cycle?.start = nil
        XCTAssertEqual(NeonQuota.meter(.transfer, of: pace, now: Self.date)?.level, .pace)
        let (project, meter) = try XCTUnwrap(NeonQuota.worst([expired, pace, greater], now: Self.date))
        XCTAssertEqual(project.id, greater.id)
        XCTAssertEqual(meter.leftPercent, 30)
    }

    @MainActor
    func testFirstFailedReadAfterRestartHasNoLastSuccessfulDate() async throws {
        try await withPreferences { config, defaults in
            config.config.neonConnected = true
            let runner = Runner(Self.output(Self.orgsJSON), Self.output(Self.listJSON), Self.output(timedOut: true),
                                Self.output(timedOut: true), Self.output(timedOut: true))
            let failed = read(runner)
            let nextRead = Self.date + 60
            let gate = ReadGate([failed, Self.success(0.8, at: nextRead)])
            let store = NeonQuotaStore(config: config, defaults: defaults, now: { Self.date }, read: { _, _ in await gate.read() })
            defer { store.stop() }
            store.start()
            try await waitUntil("First read did not report its failure") { store.problem == .timeout && !store.refreshing }
            let progress = try XCTUnwrap(store.snapshot)
            XCTAssertNil(progress.readAt)
            XCTAssertNotNil(progress.projects.first?.lastAttemptAt)
            store.refresh()
            try await waitUntil("Second read did not publish its successful date") {
                !store.refreshing && store.snapshot?.readAt == nextRead
            }
        }
    }

    @MainActor
    func testCorrectedEarlierCycleIsRecordedAndDeliveryUsesLatestValues() async throws {
        try await withPreferences { config, defaults in
            func outcome(_ used: Double, end: Date) -> NeonQuotaReader.Outcome {
                var project = Self.project(used: used)
                project.cycle?.end = end
                return .success(Self.snapshot([project]), tool: Self.tool)
            }
            let original = Self.date + 25 * Self.day
            let corrected = original - 2 * Self.day
            let gate = ReadGate([outcome(0.93, end: original), outcome(0.76, end: corrected),
                                 outcome(0.89, end: corrected), outcome(0.89, end: corrected)])
            let store = NeonQuotaStore(config: config, defaults: defaults, now: { Self.date },
                                       read: { _, _ in await gate.read() })
            defer { store.stop() }
            var offer: NeonQuota.Alert?
            var allowed: (@MainActor () -> Bool)?
            var confirm: (@MainActor (Bool) -> Void)?
            var offers = 0
            store.deliver = { alert, check, done in
                offers += 1
                offer = alert
                allowed = check
                confirm = done
            }
            store.start()
            store.connect()
            try await waitUntil("Baseline did not finish") { !store.connecting }
            store.refresh()
            try await waitUntil("Corrected cycle was not offered") { offers == 1 && !store.refreshing }
            store.refresh()
            try await waitUntil("Newer data did not arrive") { !store.refreshing && store.bar?.leftPercent == 11 }
            XCTAssertEqual(allowed?(), true)
            let latest = store.currentAlert(for: try XCTUnwrap(offer))
            XCTAssertEqual(latest?.leftPercent, 11)
            let message = try XCTUnwrap(latest.flatMap { NeonQuotaNotifier.message(for: $0) })
            XCTAssertTrue(message.title.contains("11%"))
            confirm?(true)
            store.refresh()
            try await waitUntil("Confirmation read did not finish") {
                let calls = await gate.calls
                return calls == 4 && !store.refreshing
            }
            XCTAssertEqual(offers, 1)
        }
    }
}
