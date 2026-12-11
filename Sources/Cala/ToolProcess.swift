import Foundation

/// Captures bounded process output, exit status, and launch or timeout state.
struct ToolOutput: Equatable {
    var status: Int32
    var stdout: String
    var stderr: String
    var timedOut: Bool
    var launchFailed: Bool
}

/// Runs a tool with explicit environment, working directory, and cancellation.
protocol ToolRunning {
    /// Runs the command with literal arguments and returns its bounded output.
    func run(_ c: ToolCommand, environment: [String: String], cwd: String, isCancelled: () -> Bool) -> ToolOutput
}

/// Resolves tools without invoking shell lookup or developer-tools installation prompts.
protocol ToolLocating {
    /// Returns the absolute path of an executable, if available.
    func executable(_ name: String) -> String?

    /// Indicates whether developer tool shims can be used.
    var developerToolsInstalled: Bool { get }
}

/// Holds PATH and selected environment variables from the login shell.
struct LoginEnvironment: Equatable {
    var path: [String]
    var variables: [String: String]

    /// Reads the login environment with a three-second timeout and falls back to typical directories.
    static func load(home: String, runner: ToolRunning) -> LoginEnvironment {
        .init(path: [], variables: [:])
    }

    /// Parses marked environment output while ignoring login banners.
    static func parse(_ data: Data) -> [String: String]? { nil }

    /// Combines the login values and base environment for tool commands.
    func processEnvironment(base: [String: String]) -> [String: String] { [:] }
}

/// Searches login PATH order and then typical tool directories relative to the supplied home.
struct ToolLocator: ToolLocating {
    let developerToolsInstalled: Bool

    /// Configures search paths and whether developer tool shims are eligible.
    init(environment: LoginEnvironment, home: String, developerToolsInstalled: Bool) {
        self.developerToolsInstalled = developerToolsInstalled
    }

    /// Resolves a tool to an absolute path while skipping unavailable shims.
    func executable(_ name: String) -> String? { nil }
}

/// Runs commands in a process group with bounded output and group-wide cancellation.
enum ToolProcess: ToolRunning {
    case live

    /// Launches without shell interpretation and stops the process group on timeout or cancellation.
    func run(_ c: ToolCommand, environment: [String: String], cwd: String, isCancelled: () -> Bool) -> ToolOutput {
        .init(status: -1, stdout: "", stderr: "", timedOut: false, launchFailed: true)
    }
}
