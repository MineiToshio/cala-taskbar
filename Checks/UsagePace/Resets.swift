import Foundation

func checkClaudeVersion(in directory: URL) throws {
    let home = directory.appendingPathComponent("version-home")
    let fm = FileManager.default
    let versions = home.appendingPathComponent(".local/share/claude/versions")
    let bin = home.appendingPathComponent(".local/bin")
    func version(_ directories: [URL]) -> String {
        UsageService.claudeVersion(home: home, binDirectories: directories.map(\.path))
    }
    func executable(_ url: URL) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }
    expect("Claude version falls back when no local metadata exists", version([bin]) == "2.1.286")
    for name in ["2.1.9", "2.1.10", "latest"] { try executable(versions.appendingPathComponent(name)) }
    try fm.createDirectory(at: versions.appendingPathComponent("2.1.999"), withIntermediateDirectories: false)
    try fm.createDirectory(at: bin, withIntermediateDirectories: true)
    expect("Claude version fallback sorts numeric version components and ignores directories", version([bin]) == "2.1.10")
    try fm.createSymbolicLink(atPath: bin.appendingPathComponent("claude").path,
                              withDestinationPath: "../share/claude/versions/2.1.9")
    expect("Claude version prefers the selected symlink target", version([bin]) == "2.1.9")

    let npm = home.appendingPathComponent("node/bin")
    let package = home.appendingPathComponent("node/lib/node_modules/@anthropic-ai/claude-code")
    let npmTarget = package.appendingPathComponent("bin/claude.exe")
    try fm.createDirectory(at: npm, withIntermediateDirectories: true)
    try executable(npmTarget)
    try Data(#"{"name":"@anthropic-ai/claude-code","version":"2.1.250"}"#.utf8).write(to: package.appendingPathComponent("package.json"))
    try fm.createSymbolicLink(atPath: npm.appendingPathComponent("claude").path,
                              withDestinationPath: "../lib/node_modules/@anthropic-ai/claude-code/bin/claude.exe")
    expect("Claude version reads npm metadata from the selected PATH entry", version([npm, bin]) == "2.1.250")
    expect("An older npm install is never eligible to launch for renewal",
           UsageService.claudeInstallation(home: home, binDirectories: [npm.path, bin.path])?.renewalExecutable == nil)
    try Data(#"{"name":"@anthropic-ai/claude-code","version":"2.1.352"}"#.utf8).write(to: package.appendingPathComponent("package.json"))
    expect("An eligible npm install resolves directly to the executable inside its package",
           UsageService.claudeInstallation(home: home, binDirectories: [npm.path])?.renewalExecutable
               == npmTarget.resolvingSymlinksInPath().path)
    try Data(#"{"name":"@anthropic-ai/claude-code","version":"2.1.250"}"#.utf8).write(to: package.appendingPathComponent("package.json"))

    let fakeVersion = package.appendingPathComponent("2.1.999")
    try executable(fakeVersion)
    try fm.removeItem(at: npm.appendingPathComponent("claude"))
    try fm.createSymbolicLink(at: npm.appendingPathComponent("claude"), withDestinationURL: fakeVersion)
    expect("A numeric filename inside npm cannot override old package metadata",
           UsageService.claudeInstallation(home: home, binDirectories: [npm.path])?.renewalExecutable == nil)
    let brew = home.appendingPathComponent("brew/bin")
    let brewTarget = home.appendingPathComponent("brew/Caskroom/claude-code@latest/2.1.52/claude")
    try fm.createDirectory(at: brew, withIntermediateDirectories: true)
    try executable(brewTarget)
    try fm.createSymbolicLink(at: brew.appendingPathComponent("claude"), withDestinationURL: brewTarget)
    expect("Claude version reads the active Homebrew cask version", version([brew, npm, bin]) == "2.1.52")
    try fm.removeItem(at: brewTarget)
    expect("Claude version ignores a dangling cask symlink", version([brew, npm, bin]) == "2.1.250")
    let search = UsageService.executableDirectories(home: home, environment: ["PATH": npm.path + ":.:/usr/bin"])
    expect("Executable search uses inherited absolute PATH and retains GUI package manager defaults",
           search.first == npm.path && search.contains(bin.path) && search.contains("/opt/homebrew/bin") && !search.contains("."))

    let profile = UsageCredentials.profilePath("profiles/work", home: home)
    let standard = home.appendingPathComponent(".claude").path
    let fromEnvironment = UsageCredentials.services(custom: "", rawEnvironment: "profiles/work", secure: "work-keychain",
                                                    directory: profile, defaultDirectory: standard)
    let sameProfile = UsageCredentials.services(custom: profile, rawEnvironment: "profiles/work", secure: "work-keychain",
                                                directory: profile, defaultDirectory: standard)
    let otherProfile = UsageCredentials.services(custom: standard, rawEnvironment: "profiles/work", secure: "work-keychain",
                                                 directory: standard, defaultDirectory: standard)
    expect("An explicit folder for the inherited profile preserves its Keychain override",
           profile == home.appendingPathComponent("profiles/work").path && !fromEnvironment.isEmpty && fromEnvironment == sameProfile)
    expect("A different profile does not reuse the inherited Keychain override",
           otherProfile == ["Claude Code-credentials"] && fromEnvironment != otherProfile)
}

func checkUsageResets() {
    var resets = UsageResetState()
    expect("Resets have no failure before the first request", !resets.couldNotLoad)
    resets.lastAttempt = Date(timeIntervalSince1970: 1_800_000_000)
    resets.loading = true
    expect("An active reset request shows progress", !resets.couldNotLoad)
    resets.loading = false
    expect("A completed reset request without inventory offers a retry", resets.couldNotLoad)
    resets.inventory = UsageResetInventory()
    expect("Returned inventory is displayed", !resets.couldNotLoad)
    resets.failed = true
    expect("An explicit failure still offers a retry", resets.couldNotLoad)

    func json(_ source: String) -> [String: Any] {
        guard let object = UsageJSON.object(Data(source.utf8)) else { fatalError("Invalid reset fixture") }
        return object
    }

    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let rpc = json("""
        {
          "rateLimits": {},
          "rateLimitResetCredits": {
            "availableCount": 4,
            "credits": [
              {"id":"later","resetType":"codexRateLimits","status":"available","expiresAt":1800259200},
              {"id":"undated","resetType":"codexRateLimits","status":"available","expiresAt":null},
              {"id":"far","resetType":"codexRateLimits","status":"available","expiresAt":220000000000},
              {"id":"sooner","resetType":"codexRateLimits","status":"available","expiresAt":1800086400},
              {"id":"spent","resetType":"codexRateLimits","status":"redeemed","expiresAt":1800086400}
            ]
          }
        }
        """)
    let codex = UsageResetInventory.codex(rpc, rpc: true, at: now)
    expect("Codex RPC sorts Unix expiries ascending and puts undated credits last",
           codex?.rows.map(\.id) == ["sooner", "later", "far", "undated"]
           && codex?.rows.first?.expiresAt == now.addingTimeInterval(86_400))
    expect("Codex reset credits are full resets; expired rows no longer contribute to the count",
           codex?.rows.allSatisfy { $0.kind == .full } == true
           && codex?.count(at: now.addingTimeInterval(86_400)) == 3)

    let http = json("""
        {
          "available_count": 2,
          "credits": [
            {"id":"http","reset_type":"codex_rate_limits","status":"available","expires_at":"2027-04-12T17:00:00.000Z"},
            {"id":"unsupported","reset_type":"codex_rate_limits","status":"available","is_supported_by_plan":false},
            {"id":"spent","reset_type":"codex_rate_limits","status":"redeemed"}
          ]
        }
        """)
    let fallback = UsageResetInventory.codex(http, rpc: false, at: now)
    expect("Codex HTTP decodes ISO expiry and filters credits by status and plan support",
           fallback?.rows.map(\.id) == ["http"] && fallback?.rows.first?.expiresAt != nil
           && fallback?.count(at: now) == 1)
    expect("Codex RPC and HTTP preserve count-only data without creating actionable rows",
           UsageResetInventory.codex(json(#"{"rateLimitResetCredits":{"availableCount":4,"credits":null}}"#), rpc: true, at: now)
            == UsageResetInventory(unlistedCount: 4)
           && UsageResetInventory.codex(json(#"{"available_count":5,"credits":null}"#), rpc: false, at: now)
            == UsageResetInventory(unlistedCount: 5))
    expect("A capped Codex list preserves the count of unlisted credits",
           UsageResetInventory.codex(json("""
             {"available_count":3,"credits":[{"id":"known","reset_type":"codex_rate_limits","status":"available","expires_at":null}]}
             """), rpc: false, at: now)?.unlistedCount == 2)
    expect("Codex tolerates a missing list, ignores malformed rows and requires a valid summary",
           UsageResetInventory.codex(json(#"{"available_count":2}"#), rpc: false, at: now)?.unlistedCount == 2
           && UsageResetInventory.codex(json(#"{"available_count":0,"credits":[{},null]}"#), rpc: false, at: now)?.rows.isEmpty == true
           && UsageResetInventory.codex(json(#"{"rateLimits":{}}"#), rpc: true, at: now) == nil
           && UsageResetInventory.codex(json(#"{"available_count":true}"#), rpc: false, at: now) == nil)

    for wireRPC in [true, false] {
        let expiryKey = wireRPC ? "expiresAt" : "expires_at"
        let type = wireRPC ? ["resetType": "codexRateLimits"] : ["reset_type": "codex_rate_limits"]
        let invalid: [(String, Any)] = [
            ("zero", 0), ("unreadable", "not a date"),
            ("expired", wireRPC ? 1_799_999_999 as Any : "2020-01-01T00:00:00Z"),
            ("just expired", wireRPC ? 1_800_000_000 as Any : "2027-01-15T08:00:00Z")
        ]
        func credit(_ id: String, expiry: Any? = nil) -> [String: Any] {
            var fields: [String: Any] = type
            fields["id"] = id
            fields["status"] = "available"
            fields[expiryKey] = expiry
            return fields
        }
        let rows = invalid.map { credit($0.0, expiry: $0.1) } + [credit("missing"), credit("undated", expiry: NSNull())]
        let summary: [String: Any] = [wireRPC ? "availableCount" : "available_count": rows.count, "credits": rows]
        let report = UsageResetInventory.codex(wireRPC ? ["rateLimitResetCredits": summary] : summary, rpc: wireRPC, at: now)
        expect("Codex \(wireRPC ? "RPC" : "HTTP") treats only explicit null as undated and drops invalid and expired entries",
               report?.rows.map(\.id) == ["undated"] && report?.rows.first?.expiresAt == nil && report?.count(at: now) == 1)
    }
    let exactISO = json("""
        {"available_count":4,"credits":[
          {"id":"nonexistent","reset_type":"codex_rate_limits","status":"available","expires_at":"2099-02-30T17:00:00Z"},
          {"id":"junk","reset_type":"codex_rate_limits","status":"available","expires_at":"2099-12-12T17:00:00Zjunk"},
          {"id":"not-a-leap-year","reset_type":"codex_rate_limits","status":"available","expires_at":"2099-02-29T17:00:00Z"},
          {"id":"leap-day","reset_type":"codex_rate_limits","status":"available","expires_at":"2096-02-29T17:00:00.500+05:30"}
        ]}
        """)
    let validISO = UsageResetInventory.codex(exactISO, rpc: false, at: now)
    expect("Codex HTTP rejects normalized calendar dates and trailing text, and accepts a valid leap day and offset",
           validISO?.rows.map(\.id) == ["leap-day"]
           && validISO?.rows.first?.expiresAt == UsageJSON.date("2096-02-29T11:30:00.500Z"))

    let grants = json("""
        {"cedar_ember":{"eligible":true,"grants":[
          {"id":"c","label":"Full limit reset","resets_left":2,"ends_at":"2027-04-20T17:00:00Z",
           "clears":["five_hour","seven_day","seven_day_overage_included"],"gives_back_weekly":false},
          {"id":"b","label":"Fable reset","resets_left":1,"ends_at":"2027-04-10T17:00:00Z",
           "clears":["five_hour","seven_day_overage_included"],"gives_back_weekly":true,"usable_now":false},
          {"id":"a","label":"Fable reset","resets_left":1,"ends_at":"2027-04-10T17:00:00Z",
           "clears":["seven_day_overage_included","five_hour"],"gives_back_weekly":true,"paused":false},
          {"id":"d","label":"Fable reset","resets_left":2,"ends_at":"2027-04-20T17:00:00Z",
           "clears":["five_hour","seven_day_overage_included"],"gives_back_weekly":true},
          {"id":"paused","resets_left":1,"ends_at":"2027-04-21T17:00:00Z","paused":true},
          {"id":"missingExpiry","resets_left":1},
          {"id":"empty","resets_left":0,"ends_at":"2027-04-21T17:00:00Z"},
          {"id":"missingCount","ends_at":"2027-04-21T17:00:00Z"}
        ]}}
        """)
    let claude = UsageResetInventory.claude(grants)
    expect("Claude groups equivalent grants by scope and expiry and preserves resets_left",
           claude?.rows.map(\.id) == ["a", "c", "d"] && claude?.rows.map(\.count) == [2, 2, 2]
           && claude?.count(at: now) == 6)
    expect("Claude distinguishes resetting all weekly usage from returning Fable usage",
           claude?.rows.map(\.kind) == [.fable, .full, .fable])
    let mixed = UsageResetInventory.claude(json("""
        {"cedar_ember":{"eligible":true,"grants":[null,
          {"id":"valid","resets_left":2,"ends_at":"2027-04-20T17:00:00Z","clears":["five_hour","seven_day"]},
          "malformed",{"resets_left":2}
        ]}}
        """))
    expect("Claude keeps a valid two-use grant beside null and malformed grants",
           mixed?.rows.map(\.id) == ["valid"] && mixed?.count(at: now) == 2)
    let invalidClaudeExpiry = UsageResetInventory.claude(json("""
        {"cedar_ember":{"eligible":true,"grants":[
          {"id":"invalid","resets_left":1,"ends_at":"2099-02-30T17:00:00Z"},
          {"id":"junk","resets_left":1,"ends_at":"2099-12-12T17:00:00Zjunk"}
        ]}}
        """))
    expect("Claude also rejects malformed calendar dates and trailing text", invalidClaudeExpiry?.rows.isEmpty == true)
    expect("Claude handles explicit ineligibility and optional or missing fields",
           UsageResetInventory.claude(json(#"{"cedar_ember":{"eligible":false,"ineligible_reason":"surface"}}"#))
            == UsageResetInventory(eligible: false)
           && UsageResetInventory.claude(json(#"{"cedar_ember":{"eligible":true}}"#)) == UsageResetInventory()
           && UsageResetInventory.claude(json(#"{"cedar_ember":{"grants":[]}}"#)) == nil
           && UsageResetInventory.claude(json("{}")) == nil)

    let language = appLanguageOverride
    appLanguageOverride = "es"
    expect("Reset labels and quota descriptions are localized in Spanish",
           UsageReset.Kind.full.title == "Restablecimiento completo" && UsageReset.Kind.full.detail == "5 h y semanal"
           && UsageReset.Kind.fable.title == "Restablecimiento de Fable" && UsageReset.Kind.fable.detail == "5 h y cuota de Fable")
    appLanguageOverride = "en"
    expect("Full and Fable labels are localized in English",
           UsageReset.Kind.full.title == "Full reset" && UsageReset.Kind.fable.title == "Fable reset")
    appLanguageOverride = language

    let deadline = now.addingTimeInterval(48 * 3600)
    let credit = UsageReset(id: "deadline", kind: .full, expiresAt: deadline)
    expect("Expiry warning applies strictly inside 48 hours and before expiration",
           !credit.urgent(at: now) && credit.urgent(at: now.addingTimeInterval(1))
           && !credit.urgent(at: deadline) && !credit.available(at: deadline)
           && codex?.rows.last?.urgent(at: now) == false)
    expect("Reset polling uses a five-minute cycle and a separate one-minute tab threshold",
           !UsageResetRefresh.cycle.isDue(at: now, lastAttempt: now.addingTimeInterval(-299))
           && UsageResetRefresh.cycle.isDue(at: now, lastAttempt: now.addingTimeInterval(-300))
           && !UsageResetRefresh.opened.isDue(at: now, lastAttempt: now.addingTimeInterval(-60))
           && UsageResetRefresh.opened.isDue(at: now, lastAttempt: now.addingTimeInterval(-61)))
    expect("Manual reset retries wait five minutes while opening and post-consume keep their exceptions",
           !UsageResetRefresh.retry.isDue(at: now, lastAttempt: now.addingTimeInterval(-15))
           && !UsageResetRefresh.retry.isDue(at: now, lastAttempt: now.addingTimeInterval(-299))
           && UsageResetRefresh.retry.isDue(at: now, lastAttempt: now.addingTimeInterval(-300))
           && UsageResetRefresh.opened.isDue(at: now, lastAttempt: now.addingTimeInterval(-61))
           && UsageResetRefresh.afterUse.isDue(at: now, lastAttempt: now))
    expect("Codex consume replies distinguish success, empty windows, missing credits and unsupported methods",
           UsageResetOutcome(reply: json(#"{"result":{"outcome":"alreadyRedeemed"}}"#)) == .reset
           && UsageResetOutcome(reply: json(#"{"result":{"outcome":"nothingToReset"}}"#)) == .nothingToReset
           && UsageResetOutcome(reply: json(#"{"result":{"outcome":"noCredit"}}"#)) == .noCredit
           && UsageResetOutcome(reply: json(#"{"error":{"code":-32601}}"#)) == .unsupported
           && UsageResetOutcome(reply: nil) == .uncertain)
}

private func resetRPCReply(account: String?, credit: String? = "credit", id: Int = 2) -> [String: Any] {
    let credits: [[String: Any]] = credit.map {
        [["id": $0, "resetType": "codexRateLimits", "status": "available", "expiresAt": NSNull()]]
    } ?? []
    let payload: [String: Any] = [
        "rateLimits": ["primary": ["usedPercent": 73, "windowDurationMins": 300, "resetsAt": 1_800_018_000]],
        "accountId": account as Any? ?? NSNull(),
        "rateLimitResetCredits": ["availableCount": credits.count, "credits": credits]
    ]
    return ["id": id, "result": payload]
}

// Exercises the real stdio framing without starting Codex or touching the network.
func runResetServerDouble(arguments: [String]) {
    guard arguments.count == 2 else { return }
    let trace = URL(fileURLWithPath: arguments[1])
    var methods: [String] = []
    while let line = readLine(), let request = UsageJSON.object(Data(line.utf8)),
          let method = request["method"] as? String {
        guard let id = request["id"] as? Int else { continue }
        let reply: [String: Any]
        switch method {
        case "initialize": reply = ["id": id, "result": [:]]
        case "account/rateLimits/read":
            methods.append(method)
            reply = resetRPCReply(account: arguments[0], id: id)
        case "account/rateLimitResetCredit/consume":
            let params = request["params"] as? [String: Any]
            let validated = methods == ["account/rateLimits/read"] && params?["creditId"] as? String == "credit"
            methods.append(method)
            reply = ["id": id, "result": ["outcome": validated ? "reset" : "noCredit"]]
        default: return
        }
        guard let data = try? JSONSerialization.data(withJSONObject: reply) else { return }
        try? Data(methods.joined(separator: "\n").utf8).write(to: trace, options: .atomic)
        try? FileHandle.standardOutput.write(contentsOf: data + Data([10]))
    }
}

func checkResetRequests(in directory: URL) {
    let clock = Date(timeIntervalSince1970: 1_800_000_000)
    let a = CodexResetAccount(QuotaAccount(account: "A", subject: "user-a"))
    let b = CodexResetAccount(QuotaAccount(account: "B", subject: "user-b"))
    var methods: [String] = []
    func rpcRead(_ accountID: String?, readsResets: Bool = true) -> UsageService.FetchResult {
        UsageService.fetchCodexRPC(readsResets: readsResets, clock: { clock }) { request in
            if request.params["excludeResetCreditDetails"] as? Bool == false { methods.append(request.method) }
            let fixture = try! JSONSerialization.data(withJSONObject: resetRPCReply(account: accountID))
            return UsageProcess.Result(data: fixture, status: 0, timedOut: false)
        }
    }
    var resets = UsageResetState()
    let readA = rpcRead("A").codexResets
    resets.acceptCodex(readA, requestedFor: a, activeAccount: a, supportsConsume: true)
    expect("Matching Codex RPC and auth identities enable native consume",
           methods == ["account/rateLimits/read"] && resets.inventory?.count(at: clock) == 1
           && resets.canConsume && resets.codexConsumeAccount == a)
    resets.acceptCodex(rpcRead("B").codexResets, requestedFor: a, activeAccount: a, supportsConsume: true)
    expect("Codex rejects B's RPC data and clears previous actionable rows while auth remains A",
           resets.failed && resets.inventory == nil && !resets.canConsume)
    resets.acceptCodex(rpcRead(nil).codexResets, requestedFor: a, activeAccount: a, supportsConsume: true)
    expect("Codex inventory with unverified RPC origin offers the web action only",
           resets.inventory?.count(at: clock) == 1 && !resets.canConsume)
    resets.acceptCodex(readA, requestedFor: a, activeAccount: b, supportsConsume: true)
    expect("Codex invalidates results if the local account changes while a read is in flight",
           resets.failed && resets.inventory == nil && !resets.canConsume)
    var mixedRead = readA
    mixedRead.httpAccountID = "B"
    resets.acceptCodex(mixedRead, requestedFor: a, activeAccount: a, supportsConsume: true)
    expect("A fallback with a different Codex auth identity cannot authorize the RPC",
           resets.failed && resets.inventory == nil && !resets.canConsume)

    for includeResets in [true, false] {
        var foreign = rpcRead("B", readsResets: includeResets)
        let hadUsage = foreign.reading?.windows.first?.used == 73 && foreign.reading?.quota?.windows.count == 1
        foreign.discardForeignCodexUsage(requestedFor: a, activeAccount: a)
        expect("Codex discards B's windows and quota payload for A when includeResets=\(includeResets)",
               hadUsage && foreign.reading == nil && foreign.error != nil)
    }
    var matchingUsage = rpcRead("A", readsResets: false)
    matchingUsage.discardForeignCodexUsage(requestedFor: a, activeAccount: a)
    expect("Matching Codex account usage remains available for display and history",
           matchingUsage.reading?.windows.first?.used == 73 && matchingUsage.reading?.quota?.windows.count == 1)
    matchingUsage.discardForeignCodexUsage(requestedFor: a, activeAccount: b)
    expect("Codex discards previously valid usage after the local account changes", matchingUsage.reading == nil)

    let attemptsFile = directory.appendingPathComponent("reset-attempts-fixture.json")
    do {
        let attempts = CodexResetAttempts(file: attemptsFile)
        func pending(_ store: CodexResetAttempts, account: CodexResetAccount, credit: String = "credit") throws -> CodexResetAttempts.Attempt {
            guard let attempt = try store.begin(account: account, creditID: credit) else { throw CocoaError(.coderValueNotFound) }
            return attempt
        }
        let first = try pending(attempts, account: a)
        var sent: [(method: String, credit: String?, key: String?)] = []
        func fakeTransport(_ request: UsageProcess.RPC, credit: String? = "credit", response: Data = Data(),
                           timedOut: Bool = false) -> UsageProcess.Result {
            let reply = resetRPCReply(account: "A", credit: credit)
            guard let consume = request.followUp?(reply) else {
                return UsageProcess.Result(data: Data(), status: -1, timedOut: false)
            }
            sent.append((consume.method, consume.params["creditId"] as? String, consume.params["idempotencyKey"] as? String))
            return UsageProcess.Result(data: response, status: timedOut ? -1 : 0, timedOut: timedOut)
        }
        func serverDouble(_ attempt: CodexResetAttempts.Attempt, account: String) -> (UsageResetOutcome, String?) {
            let trace = directory.appendingPathComponent("reset-rpc-\(account).log")
            let outcome = attempt.consume(isCurrentAccount: { true }, clock: { clock }) { request in
                UsageProcess.codexRPC(CommandLine.arguments[0], request: request, timeout: 5,
                                      environment: ["CALA_FIXTURE_CODEX_ACCOUNT": account, "CALA_FIXTURE_CODEX_TRACE": trace.path],
                                      cancel: ModuleCancellation(fixture: true))
            }
            return (outcome, try? String(contentsOf: trace, encoding: .utf8))
        }
        let wireStore = CodexResetAttempts(file: directory.appendingPathComponent("wire-attempts-fixture.json"))
        let wireAttempt = try pending(wireStore, account: a)
        let rejectedServer = serverDouble(wireAttempt, account: "B")
        expect("A displayed A credit cannot send consume on a new connection that identifies itself as B",
               rejectedServer.0 == .accountChanged && rejectedServer.1 == "account/rateLimits/read")
        let acceptedServer = serverDouble(wireAttempt, account: "A")
        expect("The wire transport sends read and consume in one initialized A connection",
               acceptedServer.0 == .reset
               && acceptedServer.1 == "account/rateLimits/read\naccount/rateLimitResetCredit/consume")
        try wireStore.finish(wireAttempt, outcome: acceptedServer.0)

        let lost = first.consume(isCurrentAccount: { true }, clock: { clock }) { fakeTransport($0, timedOut: true) }
        try attempts.finish(first, outcome: lost)

        // A new store instance loads the pending key from disk, even alongside a fresh usage state.
        let restarted = CodexResetAttempts(file: attemptsFile)
        var restartedState = UsageResetState()
        restartedState.acceptCodex(readA, requestedFor: a, activeAccount: a, supportsConsume: true)
        let retry = try pending(restarted, account: restartedState.codexConsumeAccount ?? b)
        let wrongAccount = retry.consume(isCurrentAccount: { false }, clock: { clock }) { fakeTransport($0) }
        try restarted.finish(retry, outcome: wrongAccount)
        let missingCredit = retry.consume(isCurrentAccount: { true }, clock: { clock }) { fakeTransport($0, credit: nil) }
        try restarted.finish(retry, outcome: missingCredit)
        let stillPending = try pending(restarted, account: a)
        expect("Changing accounts after confirmation aborts the simulated send and retains the unresolved key",
               wrongAccount == .accountChanged && sent.count == 1 && stillPending.key == retry.key)
        expect("A matching connection without the selected credit aborts without losing the pending key",
               missingCredit == .creditUnavailable && sent.count == 1 && stillPending.key == retry.key)
        let otherAccount = try pending(restarted, account: b)
        let otherCredit = try pending(restarted, account: a, credit: "another-credit")
        let resolved = retry.consume(isCurrentAccount: { true }, clock: { clock }) {
            fakeTransport($0, response: Data(#"{"result":{"outcome":"alreadyRedeemed"}}"#.utf8))
        }
        expect("A simulated timeout followed by restart and stale inventory reuses the exact credit ID and UUID",
               lost == .uncertain && resolved == .reset && sent.count == 2
               && sent.allSatisfy { $0.method == "account/rateLimitResetCredit/consume" && $0.credit == "credit" && $0.key == first.key.uuidString }
               && UUID(uuidString: sent.last?.key ?? "") == retry.key)
        expect("Pending keys are isolated by Codex account and credit",
               first.key != otherAccount.key && first.key != otherCredit.key)
        try restarted.finish(retry, outcome: resolved)

        let reopened = CodexResetAttempts(file: attemptsFile)
        var staleRead = readA
        if let inventory = staleRead.inventory { staleRead.inventory = try reopened.unspent(inventory, account: a) }
        restartedState = UsageResetState()
        restartedState.acceptCodex(staleRead, requestedFor: a, activeAccount: a, supportsConsume: true)
        if let extra = try reopened.begin(account: a, creditID: "credit") {
            _ = extra.consume(isCurrentAccount: { true }, clock: { clock }) { fakeTransport($0) }
        }
        expect("A persisted success hides the credit in stale inventory and prevents any second consume after restart",
               restartedState.inventory?.rows.isEmpty == true && !restartedState.canConsume && sent.count == 2)
        let accountBKey = try pending(reopened, account: b)
        expect("A spent mark does not block a different account's credit", accountBKey.key == otherAccount.key)
    } catch {
        expect("Codex fixtures can open and persist pending attempts in their temporary directory", false)
    }

    var claude = UsageState(provider: .claude, signedIn: true)
    claude.reading = UsageReading(windows: [], plan: nil, date: clock, apiDate: clock)
    claude.resets.lastAttempt = clock.addingTimeInterval(-301)
    let resetResponse = UsageService.fetchClaude(directory: "", services: [], cancel: ModuleCancellation(fixture: true),
        credentialReader: { UsageService.Credential(token: "fixture", plan: nil, expiresAt: nil) },
        transport: { address, headers in
            let url = URL(string: address)!
            expect("The simulated Claude reset request uses the reset query and CLI user agent",
                   url.query == "cedar_ember=1&skip_spend=1" && headers["User-Agent"] == "claude-cli/2.1.286 (external, cli)")
            return (Data(), HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "3600"]))
        }, resolveResetVersion: { "2.1.286" })
    var failures = 0
    let finished = clock.addingTimeInterval(1)
    let applied = resetResponse.recordRateLimit(in: &claude, failures: &failures, at: finished)
    expect("A reset-only Claude 429 blocks normal usage and resets for the entire Retry-After",
           resetResponse.status == 429 && resetResponse.retryAfter == 3600 && failures == 1
           && !claude.allowsProviderRequests(at: clock.addingTimeInterval(121))
           && !claude.allowsProviderRequests(at: finished.addingTimeInterval(3599))
           && claude.allowsProviderRequests(at: finished.addingTimeInterval(3600)))
    let cooldownURL = directory.appendingPathComponent("reset-cooldown-fixture.json")
    do {
        guard applied, let deadline = claude.cooldownUntil else { throw CocoaError(.coderValueNotFound) }
        let cache = UsageService.Cache(directories: ["claude": "fixture"], readings: [:],
                                       cooldowns: ["claude": deadline], failures: ["claude": failures])
        try cache.write(to: cooldownURL)
        let restored = try JSONDecoder().decode(UsageService.Cache.self, from: Data(contentsOf: cooldownURL))
        let reopenedAt = finished.addingTimeInterval(60)
        var relaunched = UsageState(provider: .claude, signedIn: true)
        restored.restoreCooldown(into: &relaunched, now: reopenedAt)
        expect("A reset-only 429 survives restart without clipping the original deadline to 30 minutes",
               relaunched.cooldownUntil == finished.addingTimeInterval(3600)
               && !relaunched.allowsProviderRequests(at: reopenedAt.addingTimeInterval(1801))
               && relaunched.allowsProviderRequests(at: deadline))
    } catch {
        expect("The rate-limit fixture can write and reopen the usage cache", false)
    }
}
