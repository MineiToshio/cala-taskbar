import Darwin
import Foundation

func checkClaudeRenewal(in root: URL) throws {
    let home = root.appendingPathComponent("renewal-home")
    let local = home.appendingPathComponent(".local")
    let bin = local.appendingPathComponent("bin")
    let credentials = home.appendingPathComponent(".credentials.json")
    let lockFile = home.appendingPathComponent("claude-renew.lock")
    let claudeDirectory = local.appendingPathComponent("share/claude")
    let versions = claudeDirectory.appendingPathComponent("versions")
    let bundles = versions.appendingPathComponent("bundles")
    let fm = FileManager.default
    try fm.createDirectory(at: bin, withIntermediateDirectories: true)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: local.path)
    let link = bin.appendingPathComponent("claude")
    func install(_ version: String, bundled: Bool = false) throws -> URL {
        try fm.createDirectory(at: versions, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let entry = versions.appendingPathComponent(version)
        let bundlePath = "bundles/\(version)@ab4ef419b2ae.d7bf3e28/claude.app/Contents/MacOS/claude"
        let binary = bundled ? versions.appendingPathComponent(bundlePath) : entry
        try fm.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: binary)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        if bundled {
            try fm.setAttributes([.posixPermissions: 0o775], ofItemAtPath: claudeDirectory.path)
            try fm.setAttributes([.posixPermissions: 0o775], ofItemAtPath: versions.path)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: bundles.path)
            try fm.createSymbolicLink(atPath: entry.path, withDestinationPath: bundlePath)
        }
        try? fm.removeItem(at: link)
        try fm.createSymbolicLink(at: link, withDestinationURL: entry)
        return binary.resolvingSymlinksInPath()
    }
    var clock = Date()
    func writeCredential(expiresIn seconds: TimeInterval, renewed: Bool = false, refresh: Bool = true) throws {
        try JSONSerialization.data(withJSONObject: ["claudeAiOauth": [
            "accessToken": renewed ? "fixture-renewed" : "fixture-expired",
            "refreshToken": refresh ? "fixture-present" : "",
            "expiresAt": clock.addingTimeInterval(seconds).timeIntervalSince1970 * 1_000
        ]]).write(to: credentials)
    }
    let cancel = ModuleCancellation(fixture: true)
    var launches: [String] = [], requestTokens: [String] = [], messages: [String] = [], fetchMessages: [String] = []
    var launchBody: () -> Int32 = { 1 }
    let gate = ClaudeUsageRenewal.WakeGate()
    let diagnostics = ClaudeUsageRenewal.Diagnostics()
    gate.powerChanged(asleep: false, uptime: 0)
    func fetch() -> UsageService.FetchResult {
        let renewal = ClaudeUsageRenewal(lockFile: lockFile, diagnostics: diagnostics)
        return UsageService.fetchClaude(directory: home.path, services: [], cancel: cancel,
            transport: { url, headers in
                requestTokens.append(headers["Authorization"] ?? "")
                return (Data(#"{"five_hour":{"utilization":25}}"#.utf8),
                        HTTPURLResponse(url: URL(string: url)!, statusCode: 200, httpVersion: nil, headerFields: nil))
            }, credentialLock: renewal, renew: {
                renewal.renew(read: { try UsageService.readClaudeCredential(directory: home.path, services: [], cancel: cancel) },
                              reread: { try UsageService.readClaudeCredential(directory: home.path, services: [], cancel: cancel) },
                              resolve: { UsageService.claudeInstallation(home: home, binDirectories: [bin.path]) },
                              mayLaunch: { gate.allowsLaunch(uptime: clock.timeIntervalSince1970) },
                              launch: { path, _, _ in launches.append(path); return launchBody() },
                              now: { clock }, report: { messages.append($0) })
            }, now: { clock }, report: { fetchMessages.append($0) })
    }

    // Exercise the real spawn and wait path using only this check's own executable.
    let probeFD = open(lockFile.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard probeFD > 2, flock(probeFD, LOCK_EX | LOCK_NB) == 0 else { throw POSIXError(.EIO) }
    var probeUptime: TimeInterval = 0
    let probe = UsageProcess.renewClaudeCredential(executable: CommandLine.arguments[0],
        environment: ["CALA_FIXTURE_LOCK": lockFile.path], lockFD: probeFD, uptime: {
            defer { probeUptime = 130 }
            return probeUptime
        }, mayLaunch: { true })
    close(probeFD)
    expect("The test child verifies argv, null stdio, private empty cwd and an inherited lock", probe == 0)

    try writeCredential(expiresIn: -1)
    func keychainRead(_ status: Int32, _ value: String, timeout: Bool = false) throws -> UsageService.Credential? {
        try UsageService.readClaudeCredential(directory: home.path, services: ["fixture"], cancel: cancel,
            keychain: { _, _ in UsageProcess.Result(data: Data(value.utf8), status: status, timedOut: timeout) })
    }
    let emptyKeychain = try keychainRead(0, #"{"claudeAiOauth":{"accessToken":""}}"#)
    let absentKeychain = try keychainRead(44, "")
    expect("An empty Keychain login overrides a stale file, only a missing item permits fallback",
           emptyKeychain == nil && absentKeychain?.hasRefreshToken == true)
    let transient = UsageService.fetchClaude(directory: home.path, services: [], cancel: cancel,
        credentialReader: { try keychainRead(1, "", timeout: true) }, renew: { fatalError("unexpected renewal") })
    expect("A transient Keychain failure cannot hide the row or renew", transient.skipped && !transient.missingClaudeCredential)
    let badData = ClaudeUsageRenewal(lockFile: lockFile).read { try keychainRead(0, "{") }
    expect("A partial credential is not a logout", badData == nil)
    let absent = ClaudeUsageRenewal(lockFile: lockFile).renew(read: { nil }, reread: { nil },
        resolve: { fatalError("logout must end renewal") }, mayLaunch: { true },
        launch: { _, _, _ in fatalError("unexpected launch") })
    expect("A logout between detection and exclusive lock aborts the launch", absent.map { $0 == nil } == true)
    expect("An unknown Claude version never renews", fetch().expired && launches.isEmpty)
    expect("A skipped renewal and expired fetch each log their reason once",
           messages == ["claude renew skipped=installation-unrecognized"]
           && fetchMessages == ["usage: claude fetch skipped=credential-expired"])
    _ = try install("2.1.4")
    expect("Claude 2.1.4 is numerically older than 2.1.352", fetch().expired && launches.isEmpty)
    let later = try install("2.10.0")
    expect("Claude 2.10.0 is numerically newer than 2.1.352",
           UsageService.claudeInstallation(home: home, binDirectories: [bin.path])?.renewalExecutable == later.path)
    try fm.removeItem(at: later)
    _ = try install("2.1.351")
    expect("Claude Code below 2.1.352 never renews", fetch().expired && launches.isEmpty)
    let supported = try install("2.1.352", bundled: true)
    expect("The native macOS bundle is resolved through both Claude symlinks",
           UsageService.claudeInstallation(home: home, binDirectories: [bin.path])?.renewalExecutable == supported.path)
    expect("The verified native bundle is also found without a PATH entry",
           UsageService.claudeInstallation(home: home, binDirectories: [])?.renewalExecutable == supported.path)
    let installation = UsageService.claudeInstallation(home: home, binDirectories: [bin.path])
    expect("The open Claude executable is rejected for a different owner",
           installation?.renewalExecutable(for: getuid() ^ 1) == nil && installation?.renewalExecutable == supported.path)
    for permissions in [0o720, 0o702] {
        try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: supported.path)
        expect("The open Claude executable rejects group or world write permission (\(String(permissions, radix: 8)))",
               installation?.renewalExecutable == nil)
    }
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: supported.path)

    func rejectsNativeInstallation() -> Bool {
        UsageService.claudeInstallation(home: home, binDirectories: [bin.path])?.renewalExecutable == nil
            && UsageService.claudeInstallation(home: home, binDirectories: [])?.renewalExecutable == nil
    }
    let relocatedVersions = home.appendingPathComponent("redirected-versions")
    try fm.moveItem(at: versions, to: relocatedVersions)
    try fm.createSymbolicLink(at: versions, withDestinationURL: relocatedVersions)
    expect("A symlink cannot redirect the versions root", fm.isExecutableFile(atPath: link.path) && rejectsNativeInstallation())
    try fm.removeItem(at: versions)
    try fm.moveItem(at: relocatedVersions, to: versions)
    try fm.setAttributes([.posixPermissions: 0o777], ofItemAtPath: versions.path)
    expect("A world-writable 0777 versions root blocks renewal",
           rejectsNativeInstallation() && fetch().expired && launches.isEmpty)
    try fm.setAttributes([.posixPermissions: 0o775], ofItemAtPath: versions.path)
    let outside = versions.deletingLastPathComponent().appendingPathComponent("outside-bundles")
    try fm.moveItem(at: bundles, to: outside)
    try fm.createSymbolicLink(atPath: bundles.path, withDestinationPath: "../outside-bundles")
    expect("A bundle symlink cannot escape the versions root through ..",
           fm.isExecutableFile(atPath: link.path) && rejectsNativeInstallation())
    try fm.removeItem(at: bundles)
    try fm.moveItem(at: outside, to: bundles)

    try Data(#"{"claudeAiOauth":{"accessToken":" ","refreshToken":"fixture-present","expiresAt":1}}"#.utf8).write(to: credentials)
    var state = UsageState(provider: .claude, signedIn: true)
    let empty = fetch()
    state.setClaudeCredentialPresent(!empty.missingClaudeCredential)
    expect("An empty Claude credential hides the row and never renews",
           empty.missingClaudeCredential && !state.available && launches.isEmpty && requestTokens.isEmpty)
    try Data(#"{"claudeAiOauth":{"accessToken":"fixture","refreshToken":"fixture"}}"#.utf8).write(to: credentials)
    expect("An unknown expiry cannot start renewal", fetch().reading != nil && launches.isEmpty)
    try writeCredential(expiresIn: -1, refresh: false)
    expect("An expired credential without a refresh token never renews", fetch().expired && launches.isEmpty)
    try writeCredential(expiresIn: 301)
    expect("A credential with more than five minutes left never renews", fetch().reading != nil && launches.isEmpty)
    try writeCredential(expiresIn: -1)
    gate.powerChanged(asleep: true)
    expect("No timer may renew while asleep", fetch().expired && launches.isEmpty)
    gate.powerChanged(asleep: false, uptime: clock.timeIntervalSince1970 - 59)
    expect("Claude renewal waits at least 60 seconds after wake", fetch().expired && launches.isEmpty)

    clock = clock.addingTimeInterval(1)
    state.setClaudeCredentialPresent(true)
    state.acceptReading(UsageJSON.claude(["five_hour": ["utilization": 40]], at: clock), original: nil)
    let login = QuotaLogin(directory: "fixture", profile: QuotaProfileID(rawValue: "one"), identified: true, switchedAt: nil)
    let cache = UsageService.Cache(directories: ["claude": login.directory], readings: ["claude": state.reading!],
                                   cooldowns: [:], failures: [:], observations: ["claude": state.windowObservations],
                                   claudeProfile: login.profile)
    var restored = UsageState(provider: .claude, signedIn: true)
    let other = QuotaLogin(directory: "fixture", profile: QuotaProfileID(rawValue: "other"), identified: true, switchedAt: nil)
    cache.restoreClaudeReading(into: &restored, login: other, now: clock)
    expect("A different account cannot restore cached Claude usage", restored.reading == nil)
    cache.restoreClaudeReading(into: &restored, login: login, now: clock)
    expect("The identified account recovers its last reading after a restart", restored.remaining(clock) == 60)
    var resaved = UsageService.Cache(directories: ["claude": login.directory], readings: [:],
                                     cooldowns: [:], failures: [:], observations: [:])
    resaved.preservePendingClaude(cache)
    let cacheFile = home.appendingPathComponent("resaved-usage.json")
    try resaved.write(to: cacheFile)
    let reopened = try JSONDecoder().decode(UsageService.Cache.self, from: Data(contentsOf: cacheFile))
    var pending = UsageState(provider: .claude, signedIn: true)
    reopened.restoreClaudeReading(into: &pending, login: other, now: clock)
    expect("An unrelated save does not let a different account restore pending Claude usage", pending.reading == nil)
    reopened.restoreClaudeReading(into: &pending, login: login, now: clock)
    expect("An unrelated save preserves the pending Claude reading and observations",
           pending.reading?.date == state.reading?.date && pending.windowObservations.mapValues(\.observedAt) == state.windowObservations.mapValues(\.observedAt))
    resaved = UsageService.Cache(directories: ["claude": "elsewhere"], readings: [:], cooldowns: [:], failures: [:])
    resaved.preservePendingClaude(cache)
    expect("An unrelated save never moves pending Claude usage to a different folder", resaved.readings.isEmpty)
    state.fetching = true
    let readingDate = state.reading?.date
    launchBody = {
        let fd = open(lockFile.path, O_RDONLY | O_CLOEXEC)
        let result = fd >= 0 ? flock(fd, LOCK_EX | LOCK_NB) : -1
        let lockError = errno
        if fd >= 0 { close(fd) }
        expect("Renewal holds the file lock for the whole child exit and skips overlapping reads",
               fd >= 0 && result == -1 && lockError == EWOULDBLOCK && fetch().skipped)
        expect("The Claude row stays visible with its original reading while renewal is running",
               state.available && state.remaining(clock) == 60 && state.reading?.date == readingDate)
        let overlap = ClaudeUsageRenewal(lockFile: home.appendingPathComponent("other.lock")).renew(
            read: { fatalError("process guard bypassed") }, reread: { nil }, resolve: { nil },
            mayLaunch: { true }, launch: { _, _, _ in fatalError("unexpected launch") })
        expect("An overlapping in-process trigger is skipped even on another descriptor", overlap == nil)
        clock = clock.addingTimeInterval(200)
        return 1
    }
    let messagesBeforeFailure = messages.count
    let fetchMessagesBeforeFailure = fetchMessages.count
    let failure = fetch()
    state.fetching = false
    expect("Failed renewal keeps the old reading visible without adding an error",
           failure.retainClaudeReading(in: &state) && state.available && state.remaining(clock) == 60
           && state.reading?.date == readingDate && state.error == nil)
    expect("An expired credential starts one resolved Claude binary and logs only the result",
           failure.expired && launches == [supported.path]
           && Array(messages.dropFirst(messagesBeforeFailure)) == ["claude renew status=1 version=2.1.352 renewed=false"])
    clock = clock.addingTimeInterval(120)
    let firstBackoff = fetch()
    clock = clock.addingTimeInterval(120)
    let repeatedBackoff = fetch()
    clock = clock.addingTimeInterval(7_199 - 240)
    expect("Failure backoff persists across coordinator instances for two hours",
           fetch().expired && launches.count == 1 && messages.last == "claude renew skipped=backoff")
    let backoffMessages = messages.dropFirst(messagesBeforeFailure).filter { $0 == "claude renew skipped=backoff" }
    let expiredMessages = fetchMessages.dropFirst(fetchMessagesBeforeFailure).filter { $0 == "usage: claude fetch skipped=credential-expired" }
    expect("Repeated backoff polls report the renewal skip and unchanged expiry only once",
           firstBackoff.expired && repeatedBackoff.expired && backoffMessages.count == 1 && expiredMessages.count == 1)

    clock = clock.addingTimeInterval(1)
    try writeCredential(expiresIn: 300)
    launchBody = {
        try! writeCredential(expiresIn: 28_800, renewed: true)
        return 0
    }
    expect("At five minutes, a successful renewal fetches usage immediately with the new token",
           fetch().reading?.windows.first?.used == 25 && requestTokens.last == "Bearer fixture-renewed"
           && launches.count == 2 && messages.last == "claude renew status=0 version=2.1.352 renewed=true")
    try writeCredential(expiresIn: -1)
    clock = clock.addingTimeInterval(1_799)
    expect("Success still enforces the 30-minute minimum", fetch().expired && launches.count == 2)
    clock = clock.addingTimeInterval(1)
    let messagesBeforeSuccess = messages.count
    let fetchMessagesBeforeSuccess = fetchMessages.count
    let installerModes = [(local, 0o700), (claudeDirectory, 0o775), (versions, 0o775), (bundles, 0o700), (supported, 0o755)]
    let matchesInstallerModes = try installerModes.allSatisfy { url, mode in
        try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == mode
    }
    expect("The native installer modes allow one renewal after backoff and a fetch with the new credential",
           matchesInstallerModes && fetch().reading?.windows.first?.used == 25
           && requestTokens.last == "Bearer fixture-renewed" && launches.count == 3)
    let successMessages = fetchMessages.dropFirst(fetchMessagesBeforeSuccess)
    expect("Successful bundled renewal and usage each log one result",
           Array(messages.dropFirst(messagesBeforeSuccess)) == ["claude renew status=0 version=2.1.352 renewed=true"]
           && successMessages.count == 1 && successMessages.first?.hasPrefix("usage: claude fetch status=200 ") == true
           && successMessages.first?.hasSuffix(" outcome=ok") == true)

    let clean = UsageService.claudeRenewalEnvironment(home: home, directory: home.path + "/.claude", custom: "",
        inherited: ["CLAUDE_CODE_OAUTH_TOKEN": "fixture", "ANTHROPIC_API_KEY": "fixture",
                    "NODE_OPTIONS": "fixture", "SHELL": "fixture", "PATH": bin.path])
    expect("The child receives a clean environment without auth overrides or shell options",
           clean["CLAUDE_CODE_OAUTH_TOKEN"] == nil && clean["ANTHROPIC_API_KEY"] == nil
           && clean["NODE_OPTIONS"] == nil && clean["SHELL"] == nil && clean["HOME"] == home.path)
}
