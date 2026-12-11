import Darwin
import XCTest
@testable import Cala

final class ToolProcessTests: XCTestCase {
    private var home: String!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        home = base.appendingPathComponent("cala-tool-tests-\(UUID())", isDirectory: true).path
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(atPath: home)
    }

    func testTimeoutKillsWholeProcessGroup() throws {
        let started = ProcessInfo.processInfo.systemUptime
        let result = shell(#"""
            ( /bin/sleep 100 & printf '%s\n' "$!"; wait ) &
            wait
            """#, timeout: 0.5)
        XCTAssertTrue(result.timedOut)
        XCTAssertFalse(result.launchFailed, result.stderr)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 4)
        let grandchild = try XCTUnwrap(pid_t(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)))
        assertDead(grandchild)
    }

    func testChildIgnoringSIGTERMIsKilled() throws {
        let result = shell(#"""
            trap '' TERM
            /bin/sleep 100 &
            printf '%s\n%s\n' "$$" "$!"
            wait
            """#, timeout: 0.5)
        XCTAssertTrue(result.timedOut)
        XCTAssertEqual(result.status, 128 + SIGKILL)
        let pids = result.stdout.split(separator: "\n").compactMap { pid_t($0) }
        XCTAssertEqual(pids.count, 2)
        for pid in pids { assertDead(pid) }
    }

    func testArgumentsAreNotShellInterpreted() {
        let argument = "$(touch X); ñandú café"
        let result = shell(#"printf '%s' "$1""#, [argument])
        XCTAssertEqual(result.status, 0, result.stderr)
        XCTAssertEqual(result.stdout, argument)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home + "/X"))
    }

    func testExecutableWithSpacesAndAccentsInPath() throws {
        let executable = try makeExecutable(in: home + "/café con leche", name: "acción")
        let result = run(.init(executable: executable, arguments: [], timeout: 3))
        XCTAssertEqual(result.status, 0, result.stderr)
        XCTAssertEqual(result.stdout, "ok")
    }

    func testOutputKeepsTail() {
        let result = shell(#"""
            printf 'BEGIN'
            printf '%02097152d' 0
            printf 'TAIL'
            printf '%070000dERROR_TAIL' 0 >&2
            """#)
        XCTAssertEqual(result.status, 0, result.stderr.suffix(40).description)
        XCTAssertTrue(result.stdout.hasPrefix("BEGIN"))
        XCTAssertTrue(result.stdout.hasSuffix("TAIL"))
        XCTAssertLessThanOrEqual(result.stdout.utf8.count, (256 + 64) * 1024 + 5)
        XCTAssertTrue(result.stderr.hasSuffix("ERROR_TAIL"))
        XCTAssertEqual(result.stderr.utf8.count, 64 * 1024)
    }

    func testMissingExecutableIsLaunchFailed() {
        let result = run(.init(executable: home + "/missing", arguments: [], timeout: 3))
        XCTAssertTrue(result.launchFailed)
        XCTAssertFalse(result.timedOut)
        XCTAssertNotEqual(result.status, 0)
    }

    func testCwdIsTheToolFolder() throws {
        let cwd = try XCTUnwrap(ToolProcess.makeWorkingDirectory())
        defer { try? FileManager.default.removeItem(atPath: cwd) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cwd), [])
        let attributes = try FileManager.default.attributesOfItem(atPath: cwd)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        let result = run(.init(executable: "/bin/sh", arguments: ["-c", "pwd -P"], timeout: 3), cwd: cwd)
        XCTAssertEqual(result.status, 0, result.stderr)
        let real = try XCTUnwrap(realpath(cwd, nil))
        defer { free(real) }
        XCTAssertEqual(result.stdout.trimmingCharacters(in: .newlines),
                       String(cString: real))
    }

    func testLoginEnvironmentParseSkipsBanners() {
        let fields = ["/login/first:/login/second", home + "/cache\ncon salto", "", "", home + "/café",
                      "", "", "", "", "", "", "", home + "/pnpm", home + "/credentials/token"]
        let framed = "Welcome! __CALA_ENV__incomplete\n__CALA_ENV__\0"
            + fields.joined(separator: "\0") + "\0__CALA_ENV_END__\nGoodbye!"
        let parsed = LoginEnvironment.parse(Data(framed.utf8))
        XCTAssertEqual(parsed?["PATH"], fields[0])
        XCTAssertEqual(parsed?["XDG_CACHE_HOME"], fields[1])
        XCTAssertEqual(parsed?["HF_HOME"], fields[4])
        XCTAssertEqual(parsed?["PNPM_HOME"], fields[12])
        XCTAssertEqual(parsed?["HF_TOKEN_PATH"], fields[13])
        XCTAssertNil(parsed?["CARGO_HOME"])
        XCTAssertNil(LoginEnvironment.parse(Data("__CALA_ENV__\0/only/a/path\0".utf8)))
    }

    func testNoDeveloperToolsOrFishRetainsProtectiveEnvironmentWithoutLoadingShell() {
        let runner = TimeoutRunner()
        let variables = ["PATH": "/custom/bin", "HF_TOKEN_PATH": home + "/private/token"]
        for (installed, shell) in [(false, "zsh"), (true, "fish")] {
            let env = LoginEnvironment.load(home: home, runner: runner, developerToolsInstalled: installed,
                                            inherited: variables, shellName: { shell })
            XCTAssertEqual(env.variables["HF_TOKEN_PATH"], variables["HF_TOKEN_PATH"])
            XCTAssertEqual(env.path.first, "/custom/bin")
            XCTAssertTrue(env.path.contains(home + "/.local/bin"))
        }
        XCTAssertTrue(runner.commands.isEmpty)
    }

    func testFishUsesActualAccountShellAndRetainsProtectiveEnvironmentOnFailure() {
        let runner = TimeoutRunner()
        let env = LoginEnvironment.load(home: home, runner: runner, developerToolsInstalled: true,
                                        inherited: ["HF_TOKEN_PATH": home + "/secret"], shellName: { "/test/bin/fish" })
        XCTAssertEqual(runner.commands.map(\.executable), ["/test/bin/fish"])
        XCTAssertEqual(runner.commands.first?.arguments.first, "-ilc")
        XCTAssertEqual(env.variables["HF_TOKEN_PATH"], home + "/secret")
    }

    func testLoginEnvironmentTimeoutFallsBackToTypicalDirs() {
        let runner = TimeoutRunner()
        let environment = LoginEnvironment.load(home: home, runner: runner, developerToolsInstalled: true, inherited: [:], shellName: { "zsh" })
        XCTAssertTrue(environment.path.contains(home + "/.local/bin"))
        XCTAssertTrue(environment.path.contains(home + "/.cargo/bin"))
        XCTAssertTrue(environment.variables.isEmpty)
        XCTAssertEqual(LoginEnvironment.load(home: home, runner: runner, developerToolsInstalled: true, inherited: [:], shellName: {
            XCTFail("A cached login environment should not look up the shell again")
            return "zsh"
        }), environment)
        XCTAssertEqual(runner.commands.map(\.timeout), [3])
        XCTAssertEqual(runner.homes, [home])
    }

    func testLocatorExcludesUsrBinWithoutDeveloperTools() throws {
        let bin = home + "/bin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: false)
        let alias = "cala-test-git"
        try FileManager.default.createSymbolicLink(atPath: bin + "/" + alias, withDestinationPath: "/usr/bin/git")
        let environment = LoginEnvironment(path: [bin, "/usr/bin"], variables: [:])
        let locator = ToolLocator(environment: environment, home: home, developerToolsInstalled: false)
        XCTAssertNil(locator.executable(alias))
        if let found = locator.executable("git") { XCTAssertFalse(found.hasPrefix("/usr/bin/")) }
        let enabled = ToolLocator(environment: environment, home: home, developerToolsInstalled: true)
        XCTAssertEqual(enabled.executable(alias), bin + "/" + alias)
    }

    func testLocatorChecksDirectEnvAndForwardedInterpretersWithoutCLT() throws {
        let bin = home + "/wrappers"
        let shim = "cala-fixture-python"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: bin + "/" + shim, withDestinationPath: "/usr/bin/python3")
        let env = LoginEnvironment(path: [bin, "/usr/bin", "/bin"], variables: [:])
        let absent = ToolLocator(environment: env, home: home, developerToolsInstalled: false)
        let present = ToolLocator(environment: env, home: home, developerToolsInstalled: true)
        let bad = ["#!/usr/bin/python3", "#!/usr/bin/env python3", "#!/usr/bin/env -S " + shim,
                   "#!" + bin + "/" + shim, "#!/bin/sh\nexec /usr/bin/python3 \"$@\"",
                   "#!/usr/bin/env -S PATH=/usr/bin python3", "#!" + bin + "/cala-wrapper",
                   "#!/usr/bin/env " + shim]
        let path = try makeExecutable(in: bin, name: "cala-wrapper")
        for script in bad {
            try Data((script + "\n").utf8).write(to: URL(fileURLWithPath: path))
            XCTAssertNil(absent.executable("cala-wrapper"), script)
            XCTAssertEqual(present.executable("cala-wrapper"), path)
        }
        try Data("#!/usr/bin/env sh\nexec /bin/echo \"$@\"\n".utf8).write(to: URL(fileURLWithPath: path))
        XCTAssertEqual(absent.executable("cala-wrapper"), path)
    }

    func testLocatorPrefersLoginPathOrder() throws {
        let first = try makeExecutable(in: home + "/first", name: "cala-test-tool")
        _ = try makeExecutable(in: home + "/second", name: "cala-test-tool")
        _ = try makeExecutable(in: home + "/.local/bin", name: "cala-test-tool")
        let env = LoginEnvironment(path: ["relative", home + "/first", home + "/second"], variables: [:])
        let locator = ToolLocator(environment: env, home: home, developerToolsInstalled: true)
        XCTAssertEqual(locator.executable("cala-test-tool"), first)
        XCTAssertNil(locator.executable("../cala-test-tool"))
    }

    func testLocatorPicksNewestNvmNode() throws {
        _ = try makeExecutable(in: home + "/.nvm/versions/node/v9.9.0/bin", name: "node")
        let newest = try makeExecutable(in: home + "/.nvm/versions/node/v22.10.1/bin", name: "node")
        _ = try makeExecutable(in: home + "/.nvm/versions/node/v22.9.9/bin", name: "node")
        try FileManager.default.createDirectory(atPath: home + "/.nvm/versions/node/v99.0.0",
                                                withIntermediateDirectories: true)
        let env = LoginEnvironment(path: [], variables: [:])
        let locator = ToolLocator(environment: env, home: home, developerToolsInstalled: false)
        // A system-installed Node takes precedence over nvm in the standard fallback list.
        let typical = LoginEnvironment.load(home: home, runner: TimeoutRunner(), developerToolsInstalled: false, inherited: [:]).path
        XCTAssertTrue(typical.contains((newest as NSString).deletingLastPathComponent))
        let earlier = typical.prefix(while: { $0 != (newest as NSString).deletingLastPathComponent })
        let system = earlier.lazy.map { $0 + "/node" }.first { FileManager.default.isExecutableFile(atPath: $0) }
        XCTAssertEqual(locator.executable("node"), system ?? newest)
    }

    private func shell(_ body: String, _ arguments: [String] = [], timeout: TimeInterval = 3) -> ToolOutput {
        run(.init(executable: "/bin/sh", arguments: ["-c", body, "cala-test"] + arguments, timeout: timeout))
    }

    private func run(_ command: ToolCommand, cwd: String? = nil) -> ToolOutput {
        ToolProcess.live.run(command, environment: ["HOME": home], cwd: cwd ?? home, isCancelled: { false })
    }

    private func makeExecutable(in directory: String, name: String) throws -> String {
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let path = directory + "/" + name
        try Data("#!/bin/sh\nprintf ok\n".utf8).write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
        return path
    }

    private func assertDead(_ pid: pid_t, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = ProcessInfo.processInfo.systemUptime + 1
        repeat {
            if kill(pid, 0) == -1, errno == ESRCH { return }
            Thread.sleep(forTimeInterval: 0.01)
        } while ProcessInfo.processInfo.systemUptime < deadline
        XCTFail("Child \(pid) still exists", file: file, line: line)
    }

    private final class TimeoutRunner: ToolRunning {
        private(set) var commands: [ToolCommand] = []
        private(set) var homes: [String] = []
        func run(_ c: ToolCommand, environment: [String: String], cwd: String, isCancelled: () -> Bool) -> ToolOutput {
            commands.append(c)
            homes.append(environment["HOME"] ?? "")
            return .init(status: 137, stdout: "", stderr: "", timedOut: true, launchFailed: false)
        }
    }
}
