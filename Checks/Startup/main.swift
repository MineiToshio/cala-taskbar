import Foundation
import Darwin
import Security

var passes = 0
var failures = 0
func expect(_ id: String, _ ok: @autoclosure () -> Bool, _ note: String) {
    if ok() {
        passes += 1
        print("PASS \(id) \(note)")
    } else {
        failures += 1
        print("FAIL \(id) \(note)")
    }
}

func check(fixtures: URL, temporary: URL) throws {
    let fm = FileManager.default
    func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: fixtures.appendingPathComponent(name + ".plist"))
    }
    func text(_ triggers: [LaunchTrigger], _ lang: String = "es", domain: StartupDomain = .userAgents) -> String {
        StartupText.when(triggers, domain: domain, lang: lang)
    }
    func job(_ definition: StartupDefinition) -> StartupJob? {
        if case .job(let job) = definition { return job }
        return nil
    }
    func interpreted(_ job: StartupJob?) -> InterpreterUse? {
        guard let job, case .absolute(let program) = job.program else { return nil }
        return StartupRules.interpreter(program: program, arguments: job.arguments)
    }

    let names = ["run-at-load", "calendar-dict", "calendar-array", "calendar-array-many", "interval", "keepalive-dict",
                 "keepalive-true", "program-vs-args", "args-bare-name", "bundle-program", "placeholder-google", "binary",
                 "corrupt", "not-a-dict", "label-only", "program-only", "program-wrong-type", "interpreter-script",
                 "interpreter-inline", "interpreter-env", "interpreter-protected", "missing-target", "volume",
                 "watch-machservices", "disabled", "odd-types", "associated"]
    let definitions = try Dictionary(uniqueKeysWithValues: names.map { ($0, StartupRules.parse(try fixture($0))) })
    func parsed(_ name: String) -> StartupDefinition { definitions[name]! }
    func parsedJob(_ name: String) -> StartupJob? { job(parsed(name)) }
    func when(_ name: String, _ lang: String = "es", domain: StartupDomain = .userAgents) -> String {
        guard let job = parsedJob(name) else { return "" }
        return StartupText.when(job, domain: domain, lang: lang)
    }
    func calendarTextFor(_ value: Any) -> String {
        text(StartupRules.triggers(["StartCalendarInterval": value]))
    }
    let unknown = "No se puede saber cuándo arranca"
    let runAtLoad = "Al iniciar sesión"
    expect("P1", parsedJob("run-at-load")?.label == "com.example.runatload"
           && parsedJob("run-at-load")?.program == .absolute("/usr/bin/true")
           && parsedJob("run-at-load")?.triggers == [.atLoad]
           && when("run-at-load") == runAtLoad
           && when("run-at-load", domain: .daemons) == "Al encender tu Mac, antes de iniciar sesión"
           && when("run-at-load", "en") == "When you log in", "XML job, agent and daemon copy")
    expect("P2", when("calendar-dict") == "A las 3:00 (si tu Mac dormía, una vez al despertar)"
           && when("calendar-dict", "en") == "At 3:00 (if your Mac was asleep, once when it wakes)", "single calendar entry")
    expect("P3", when("calendar-array") == "Los lunes a las 9:30; el día 1 de cada mes a las 0:00 (si tu Mac dormía, una vez al despertar)"
           && when("calendar-array", "en") == "On Mondays at 9:30; on day 1 of each month at 0:00 (if your Mac was asleep, once when it wakes)",
           "multiple calendar entries")
    expect("P4", when("calendar-array-many").components(separatedBy: "; ").count == 5, "all five calendar entries in the inspector")
    let sleepSuffix = " (si tu Mac dormía, una vez al despertar)"
    expect("P5", calendarTextFor(["Minute": 0]) == "Cada hora, en el minuto 0" + sleepSuffix
           && calendarTextFor([String: Int]()) == "Cada minuto" + sleepSuffix
           && calendarTextFor(["Hour": 3]) == "Cada minuto entre las 3:00 y las 3:59" + sleepSuffix
           && calendarTextFor(["Weekday": 0]) == "Los domingos cada minuto" + sleepSuffix
           && calendarTextFor(["Weekday": 7]) == calendarTextFor(["Weekday": 0])
           && calendarTextFor(["Month": 1, "Day": 2, "Weekday": 1, "Hour": 3, "Minute": 4]) ==
                "En enero el día 2 o los lunes a las 3:04" + sleepSuffix
           && text(StartupRules.triggers(["StartCalendarInterval": ["Month": 1, "Day": 2, "Weekday": 1, "Hour": 3, "Minute": 4]]), "en") ==
                "In January on day 2 or on Mondays at 3:04 (if your Mac was asleep, once when it wakes)"
           && [["Hour": 25], ["Minute": "x"], ["Minute": true], ["Hour": 1.0], []].allSatisfy { calendarTextFor($0) == unknown },
           "wildcards, order, Sunday aliases and invalid values")
    let intervals = [(86400, "1 día"), (5400, "1 h 30 min"), (300, "5 min"), (45, "45 s"), (90, "90 s")]
    expect("P6", when("interval") == "Cada hora, solo con tu Mac despierto"
           && when("interval", "en") == "Every hour, only while your Mac is awake"
           && intervals.allSatisfy { StartupText.interval(seconds: $0.0, lang: "es") == $0.1 }
           && ([0, -5, "3600", true, 1.0] as [Any]).allSatisfy { text(StartupRules.triggers(["StartInterval": $0])) == unknown }
           && when("odd-types") == unknown, "interval formats and invalid types")
    expect("P7", when("keepalive-dict") == runAtLoad + " · Puede volver a abrirse si falla", "run at load and restart on error")
    func keepAlive(_ value: Any) -> String { text(StartupRules.triggers(["KeepAlive": value])) }
    expect("P8", when("keepalive-true") == "El archivo pide a macOS que lo mantenga en marcha y lo vuelva a abrir si se cierra."
           && keepAlive(false) == "Este archivo no indica un inicio automático."
           && keepAlive(["Crashed": true]) == "Puede volver a abrirse si se cuelga"
           && keepAlive(["Crashed": false]) == "Puede volver a abrirse salvo si se colgó"
           && keepAlive(["SuccessfulExit": true]) == runAtLoad + " · Puede volver a abrirse cuando termina bien"
           && keepAlive(["NetworkState": true]) == "Este archivo no indica un inicio automático."
           && keepAlive(["PathState": ["/opt/x": true]]) == "Puede seguir en marcha mientras se cumpla una condición"
           && keepAlive(["Foo": 1]) == unknown && keepAlive(["Crashed": 1]) == unknown, "KeepAlive variants")
    func declaredProgram(_ path: String) -> StartupDefinition {
        StartupRules.definition(from: ["Label": "com.example.test", "Program": path])
    }
    func argvReference(_ path: String) -> ProgramReference? {
        job(StartupRules.definition(from: ["Label": "com.example.test", "ProgramArguments": [path]]))?.program
    }
    expect("P9", parsedJob("program-vs-args")?.program == .absolute("/usr/bin/true")
           && parsedJob("program-vs-args")?.arguments == ["--x"]
           && parsedJob("args-bare-name")?.program == .searchPath("true")
           && argvReference("bin/true") == .unusable("bin/true") && argvReference("~/x") == .unusable("~/x")
           && declaredProgram("true") == .incomplete(.invalidProgramPath)
           && declaredProgram("bin/true") == .incomplete(.invalidProgramPath)
           && declaredProgram("") == .incomplete(.missingProgram)
           && StartupRules.definition(from: ["Label": "a", "Program": "/usr/bin/true", "ProgramArguments": [false]]) ==
                .incomplete(.invalidProgramType)
           && StartupRules.definition(from: ["Label": "a", "ProgramArguments": [""]]) == .incomplete(.missingProgram)
           && StartupRules.definition(from: ["Label": "a", "BundleProgram": ""]) == .incomplete(.missingProgram)
           && parsedJob("bundle-program")?.program == .bundleRelative("Contents/MacOS/helper"), "program precedence and forms")
    expect("P10", parsed("placeholder-google") == .placeholder
           && StartupRules.definition(from: ["Foo": 1]) == .incomplete(.missingProgram), "empty marker and incomplete configuration")
    let binary = try fixture("binary")
    expect("P11", binary.starts(with: "bplist00".utf8) && parsed("binary") == parsed("run-at-load"), "binary and XML agree")
    expect("P12", parsed("corrupt") == .unreadable(.corrupt) && parsed("not-a-dict") == .unreadable(.notADictionary), "unreadable plists")
    expect("P13", parsed("label-only") == .incomplete(.missingProgram)
           && parsed("program-only") == .incomplete(.missingLabel)
           && parsed("program-wrong-type") == .incomplete(.invalidProgramType), "incomplete plists")
    expect("P14", when("watch-machservices") ==
           "Cuando cambia un archivo o una carpeta concreta · Cuando llega algo a una carpeta · Al conectar un disco · Cuando otra app lo pide · Cuando pasa algo concreto en el sistema"
           && StartupRules.triggers(["MachServices": ["job": true], "Sockets": ["socket": [:]]]) == [.onDemand],
           "trigger ordering and deduplication")
    expect("P15", parsedJob("disabled")?.disabledHint == true
           && when("disabled").hasSuffix("El archivo pide a macOS que lo deje desactivado."), "disabled hint")
    expect("P16", parsedJob("associated")?.associatedBundleIDs == ["com.example.app"]
           && job(StartupRules.definition(from: ["Label": "a", "Program": "/usr/bin/true", "AssociatedBundleIdentifiers": 1]))?.associatedBundleIDs == [],
           "associated bundle identifiers")

    let use = StartupRules.interpreter(program:arguments:)
    let bash = interpreted(parsedJob("interpreter-script"))
    expect("I1", bash?.script == "/Users/Shared/cala-check/backup.sh" && bash?.inline == false, "bash script")
    let inline = interpreted(parsedJob("interpreter-inline"))
    expect("I2", inline?.inline == true && inline?.script == nil
           && inline.map { StartupText.interpreter($0, lang: "es").contains("Ejecuta órdenes con /bin/sh") } == true, "inline shell")
    let env = interpreted(parsedJob("interpreter-env"))
    expect("I3", env?.name == "python3" && env?.script == "/opt/x.py" && env?.launcher == "/usr/bin/env"
           && use("/usr/bin/env", ["-u", "FOO", "bash", "/opt/a.sh"])?.script == "/opt/a.sh"
           && use("/usr/bin/env", ["-S", "/CANARY"])?.path == nil
           && use("python3", ["-E", "/opt/a.py"])?.script == "/opt/a.py"
           && use("osascript", ["-l", "JavaScript", "-e", "/CANARY"])?.inline == true
           && env.map { !StartupText.interpreter($0, lang: "en").contains("Apple") } == true, "env interpreter")
    expect("I4", use("/opt/homebrew/bin/python3.12", ["/opt/x.py"])?.script == "/opt/x.py", "versioned interpreter")
    expect("I5", use("/usr/bin/osascript", ["-e", "<commands>"])?.inline == true
           && use("/usr/bin/osascript", ["/p/x.scpt"])?.script == "/p/x.scpt", "osascript forms")
    expect("I6", use("/usr/bin/java", ["-jar", "/x.jar"])?.script == "/x.jar", "Java JAR")
    expect("I7", use("/usr/bin/true", []) == nil && use("/usr/local/bin/bashful", []) == nil, "exact interpreter names")
    let restrictedScript = interpreted(parsedJob("interpreter-protected"))?.script ?? ""
    let restrictedProbe = FakeProbe()
    expect("I8", StartupRules.resolve(restrictedScript, mountedVolumes: [], fs: restrictedProbe).state == .notChecked(.protectedFolder)
           && restrictedProbe.calls.isEmpty, "protected interpreter script")

    let canary = "/CANARY-PRIVATE-ARGUMENT"
    let hiddenArgs: [[String]] = [["-lc", canary], ["-s", canary], ["-o", "posix", "-c", canary],
                                  ["--unknown", canary], ["-c", canary, "/trailing-argument"]]
    expect("I9", hiddenArgs.allSatisfy { args in
        guard let parsed = use("/bin/bash", args), parsed.script == nil else { return false }
        return ["en", "es"].allSatisfy { !StartupText.interpreter(parsed, lang: $0).contains(canary) }
    } && use("/bin/bash", ["-lc", canary])?.inline == true, "inline, stdin and ambiguous shell operands stay private")

    let fishCanary = "/bin/echo CANARY"
    let fishInlineOptions = [["-C", fishCanary], ["-c", fishCanary], ["-lC" + fishCanary],
                             ["--init-command=" + fishCanary], ["--command", fishCanary]]
    expect("I10", fishInlineOptions.allSatisfy {
        let invocation = use("/opt/bin/fish", $0)
        return invocation?.inline == true && invocation?.script == nil
    } && use("/opt/bin/fish", ["-p", "/tmp/profile", "/opt/real.fish"])?.script == "/opt/real.fish"
      && use("/opt/bin/fish", ["-C", fishCanary, "/opt/real.fish"])?.script == "/opt/real.fish",
           "fish command switches and profile operands are distinct")
    expect("I11", use("/usr/bin/ruby", ["-w", "/opt/report.rb"])?.script == "/opt/report.rb"
           && use("/opt/bin/node", ["--no-warnings", "/opt/check.js"])?.script == "/opt/check.js"
           && use("/bin/bash", ["./backup.sh"])?.script == "./backup.sh"
           && use("/usr/bin/python3", ["-B", "worker.py"])?.script == "worker.py",
           "known flags preserve absolute and relative scripts")

    let local: [String: ProbeResult] = ["/usr": .directory, "/usr/bin": .directory, "/usr/bin/true": .file]
    func resolve(_ path: String, _ fs: FakeProbe, mounts: Set<String> = []) -> (state: TargetState, resolved: String?) {
        StartupRules.resolve(path, mountedVolumes: mounts, fs: fs)
    }
    let present = resolve("/usr/bin/true", FakeProbe(local))
    expect("T1", present.state == .present && present.resolved == "/usr/bin/true", "present program")
    expect("T2", resolve("/usr/bin/absent/tool", FakeProbe(local)).state == .notFound, "missing below accessible ancestor")
    expect("T3", resolve("/usr/denied/tool", FakeProbe(local.merging(["/usr/denied": .denied(EACCES)]) { _, last in last })).state == .noAccess,
           "unreadable ancestor")
    let untouched = FakeProbe()
    expect("T4", resolve("/Volumes/Missing/x", untouched).state == .volumeUnavailable && untouched.calls.isEmpty
           && untouched.aliasLookups == ["/Volumes/Missing"], "only the local boot-alias lookup can run for an absent mount")
    expect("T5", resolve("/Volumes/Mounted/x", untouched, mounts: ["/Volumes/Mounted"]).state == .notChecked(.externalVolume)
           && untouched.calls.isEmpty, "external disk is untouched")
    let protected = ["/Users/x/Documents/a", "/Users/x/Desktop", "/Users/x/Downloads",
                     "/Users/x/Library/Mobile Documents/a", "/Users/x/Library/CloudStorage/a",
                     "/Users/x/Library/Containers/a", "/Users/x/Library/Group Containers/a",
                     "/users/X/documents/a", "/System/Volumes/Data/Users/x/Documents/a", "/Users/x/tmp/../Documents/a"]
    let allProtected = protected.allSatisfy {
        let fs = FakeProbe()
        return resolve($0, fs).state == .notChecked(.protectedFolder) && fs.calls.isEmpty
    }
    expect("T6", allProtected, "protected path spellings, zero probes each")
    let symlink = FakeProbe(["/usr": .directory, "/usr/local": .directory, "/usr/local/bin": .directory,
                             "/usr/local/bin/tool": .symlink], links: ["/usr/local/bin/tool": "/Users/x/Documents/tool"])
    expect("T7", resolve("/usr/local/bin/tool", symlink).state == .notChecked(.protectedFolder)
           && !symlink.calls.contains { $0.hasPrefix("/Users/x/Documents") }, "protected link target is untouched")
    let combining = "\u{0301}"
    let protectedCombining = FakeProbe()
    let disguisedLink = "/usr/" + combining + "link"
    let combiningProbe = FakeProbe(["/usr": .directory, disguisedLink: .symlink],
                                   links: [disguisedLink: "/Users/x/Documents/" + combining + "file"])
    expect("T6b", resolve("/Users/x/Documents/" + combining + "file", protectedCombining).state == .notChecked(.protectedFolder)
           && protectedCombining.calls.isEmpty
           && resolve(disguisedLink + "/child", combiningProbe).state == .notChecked(.protectedFolder)
           && combiningProbe.calls == ["/usr", disguisedLink, disguisedLink], "Darwin slash boundary with a combining mark")

    let backtrack = FakeProbe(["/a": .directory, "/a/link": .symlink, "/b": .directory,
                               "/b/c": .directory, "/b/x": .file, "/a/x": .file],
                              links: ["/a/link": "/b/c"])
    let dataPath = "/System/Volumes/Data/bin/x"
    let dataVolume = FakeProbe(["/System": .directory, "/System/Volumes": .directory, "/System/Volumes/Data": .directory,
                                "/System/Volumes/Data/bin": .directory, dataPath: .file])
    expect("T7b", resolve("/a/link/../x", backtrack).resolved == "/b/x" && !backtrack.calls.contains("/a/x")
           && resolve(dataPath, dataVolume).resolved == dataPath, "link backtracking and Data path preserve file identity")
    let loop = FakeProbe(["/a": .symlink, "/b": .symlink], links: ["/a": "b", "/b": "/a"])
    expect("T8", resolve("/a", loop).state == .undetermined, "relative and absolute link loop")
    expect("T9", StartupRules.resolveProgram(.searchPath("true"), mountedVolumes: [], fs: FakeProbe(local)).resolved == "/usr/bin/true"
           && StartupRules.resolveProgram(.searchPath("missing"), mountedVolumes: [], fs: FakeProbe(local)).state == .undetermined,
           "default search path")
    let boot = FakeProbe(local, links: ["/Volumes/Macintosh HD": "/"])
    expect("T10", resolve("/Volumes/Macintosh HD/usr/bin/true", boot).resolved == "/usr/bin/true"
           && resolve("/./Volumes/Macintosh HD/usr/bin/true", boot).resolved == "/usr/bin/true"
           && resolve("/Volumes/./Macintosh HD/usr/bin/true", boot).resolved == "/usr/bin/true"
           && resolve("/Volumes/Macintosh HD/Users/x/Documents/a", boot).state == .notChecked(.protectedFolder)
           && resolve("/./Volumes/./Macintosh HD/Users/x/Documents/a", boot).state == .notChecked(.protectedFolder)
           && !boot.calls.contains { $0.hasPrefix("/Volumes/") || $0.hasPrefix("/Users/x/Documents") }
           && boot.aliasLookups == Array(repeating: "/Volumes/Macintosh HD", count: 5),
           "redundant dots preserve boot alias resolution and protection")
    expect("T11", resolve("/net/h/x", untouched).state == .notChecked(.externalVolume)
           && resolve("/Network/x", untouched).state == .notChecked(.externalVolume) && untouched.calls.isEmpty,
           "network paths are untouched")

    let customMount = "/mnt/shared"
    let remote = FakeProbe(["/link": .symlink], links: ["/link": customMount + "/bin"])
    let unavailableMountTable = FakeProbe()
    expect("T12", resolve(customMount + "/" + combining + "file", remote, mounts: [customMount]).state == .notChecked(.externalVolume)
           && remote.calls.isEmpty
           && resolve("/link/file", remote, mounts: [customMount]).state == .notChecked(.externalVolume)
           && remote.calls == ["/link", "/link"] && remote.aliasLookups.isEmpty
           && resolve("/usr/bin/true", unavailableMountTable, mounts: ["/"]).state == .notChecked(.externalVolume)
           && unavailableMountTable.calls.isEmpty, "custom mount boundaries, links and missing mount table")
    expect("T13", resolve("/mnt/shared-copy/tool", FakeProbe(), mounts: [customMount]).state == .notFound,
           "mount prefixes match whole components")

    let bounded = FakeProbe(["/tool": .file])
    let tooLong = "/" + String(repeating: "./", count: 4_000) + "tool"
    let nearLimit = "/" + String(repeating: "./", count: 480) + "tool"
    let timer = ProcessInfo.processInfo.systemUptime
    let overLimit = resolve(tooLong, bounded).state
    let nearLimitWorks = (0..<64).allSatisfy { _ in resolve(nearLimit, bounded).resolved == "/tool" }
    let resolverTime = ProcessInfo.processInfo.systemUptime - timer
    expect("T14", overLimit == .undetermined && nearLimitWorks
           && bounded.calls == Array(repeating: "/tool", count: 64) && resolverTime < 0.4
           && resolve("/usr/bin/true/.", FakeProbe(local)).state == .notFound
           && resolve("/usr/bin/true/", FakeProbe(local)).state == .notFound,
           String(format: "bounded traversal of redundant components, with directory semantics (%.3f s)", resolverTime))
    let beforeBacktrack = FakeProbe(["/Users": .directory, "/Users/x": .directory])
    expect("T15", resolve("/Users/x/Documents/../tool", beforeBacktrack).state == .notChecked(.protectedFolder)
           && beforeBacktrack.calls == ["/Users", "/Users/x"],
           "a protected component is rejected before a lexical backtrack")

    let home = temporary.appendingPathComponent("home")
    let standard = StartupRules.standardFolders(home: home.path)
    let folder = URL(fileURLWithPath: standard[0].path, isDirectory: true)
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    for name in names {
        let source = fixtures.appendingPathComponent(name + ".plist")
        let destination = folder.appendingPathComponent(name == "binary" ? "binary.PLIST" : name + ".plist")
        try fm.copyItem(at: source, to: destination)
    }
    for filename in [".DS_Store", ".hidden.plist", "readme.txt"] {
        try Data().write(to: folder.appendingPathComponent(filename))
    }
    try fm.createDirectory(at: folder.appendingPathComponent("directory.plist"), withIntermediateDirectories: false)
    let apple = SignatureStatus.valid(SignerIdentity(kind: .apple, name: "Apple", teamID: nil))
    let signed = Signatures()
    var scanner = StartupScanner(folders: [standard[0]], mountedVolumes: { [] }, signature: {
        signed.paths.append($0)
        return apple
    })
    let first = scanner.scan()
    let counts = StartupRules.summary(first)
    func item(_ result: StartupScanResult, _ filename: String) -> StartupItem? {
        result.items.first { ($0.plistPath as NSString).lastPathComponent == filename }
    }
    expect("S1", counts.configurations == 21 && counts.placeholders == 4 && counts.unreadable == 2
           && first.isComplete && first.items.map(\.plistPath) == first.items.map(\.plistPath).sorted()
           && standard == [StartupFolder(domain: .userAgents, path: folder.path),
                           StartupFolder(domain: .allUsersAgents, path: "/Library/LaunchAgents"),
                           StartupFolder(domain: .daemons, path: "/Library/LaunchDaemons")], "inventory, counts and filters")

    let fifo = folder.appendingPathComponent("x.plist")
    guard mkfifo(fifo.path, 0o600) == 0 else { throw POSIXError(.EIO) }
    let fifoDone = DispatchSemaphore(value: 0)
    let fifoResult = LockedResult<StartupScanResult>()
    let fifoScanner = StartupScanner(folders: [standard[0]], mountedVolumes: { [] }, signature: { _ in .unsigned })
    DispatchQueue.global().async {
        fifoResult.set(fifoScanner.scan())
        fifoDone.signal()
    }
    guard fifoDone.wait(timeout: .now() + 5) == .success else {
        expect("S2", false, "scanning FIFO exceeded five seconds")
        print("\(passes) PASS, \(failures) FAIL")
        exit(1)
    }
    expect("S2", item(fifoResult.get(), "x.plist")?.definition == .unreadable(.notRegularFile), "FIFO without blocking")
    let documents = home.appendingPathComponent("Documents")
    try fm.createDirectory(at: documents, withIntermediateDirectories: false)
    let protectedPlist = documents.appendingPathComponent("t.plist")
    let blocked = folder.appendingPathComponent("denied.plist")
    let source = try fixture("run-at-load")
    try source.write(to: protectedPlist)
    try source.write(to: blocked)
    guard chmod(protectedPlist.path, 0) == 0, chmod(blocked.path, 0) == 0 else { throw POSIXError(.EIO) }
    defer {
        chmod(protectedPlist.path, 0o600)
        chmod(blocked.path, 0o600)
    }
    try fm.createSymbolicLink(at: folder.appendingPathComponent("protected.plist"), withDestinationURL: protectedPlist)
    try Data(count: 2 << 20).write(to: folder.appendingPathComponent("oversized.plist"))
    let observed = RecordingProbe()
    var opened: [String] = []
    scanner.fs = observed
    scanner.openPlist = { parent, name in
        opened.append(name)
        return StartupDisk.openPlist(parent, name)
    }
    let second = scanner.scan()
    expect("S3", item(second, "protected.plist")?.definition == .unreadable(.protectedLocation)
           && !observed.calls.contains { $0.hasPrefix(documents.path) }
           && !opened.contains("protected.plist") && !opened.contains("t.plist"),
           "no metadata probe or open on protected plist")
    let originalFile = folder.appendingPathComponent("run-at-load.plist")
    let rejectedLink = folder.appendingPathComponent("protected.plist")
    let linkedDirectory = temporary.appendingPathComponent("finder-alias")
    try fm.createSymbolicLink(at: linkedDirectory, withDestinationURL: folder)
    expect("S3b", item(second, "protected.plist")?.canReveal == false
           && StartupDisk.finderURL(for: rejectedLink.path, mountedVolumes: []) == nil
           && StartupDisk.finderURL(for: linkedDirectory.path + "/run-at-load.plist", mountedVolumes: []) == nil
           && StartupDisk.finderURL(for: originalFile.path, mountedVolumes: [])?.path == originalFile.path,
           "Finder preparation rejects linked files and parents")

    let replaceable = temporary.appendingPathComponent("replaceable")
    let renamed = temporary.appendingPathComponent("renamed")
    try fm.createDirectory(at: replaceable, withIntermediateDirectories: false)
    try source.write(to: replaceable.appendingPathComponent("t.plist"))
    let parent = StartupDisk.openDirectory(replaceable.path)
    guard parent >= 0 else { throw POSIXError(.EIO) }
    defer { close(parent) }
    try fm.moveItem(at: replaceable, to: renamed)
    try fm.createSymbolicLink(at: replaceable, withDestinationURL: documents)
    expect("S3c", StartupDisk.openDirectory(replaceable.path) == -1
           && DarwinFileProbe().lstat(replaceable.path + "/t.plist") != .file
           && StartupDisk.readRegular(StartupDisk.openPlist(parent, "t.plist"), limit: 4096) == .success(source),
           "a swapped ancestor cannot redirect metadata, enumeration or a pinned read")
    let linkedEntry = renamed.appendingPathComponent("replaced.plist")
    try fm.createSymbolicLink(at: linkedEntry, withDestinationURL: protectedPlist)
    expect("S3d", StartupDisk.openPlist(parent, "replaced.plist") == -1, "a swapped entry cannot redirect the read")
    if geteuid() == 0 {
        print("SKIP S4 running as root")
    } else {
        expect("S4", item(second, "denied.plist")?.definition == .unreadable(.noPermission), "unreadable only when permissions are denied")
    }
    expect("S5", item(second, "oversized.plist")?.definition == .unreadable(.tooLarge), "2 MiB plist")
    let deniedDirectory = temporary.appendingPathComponent("unavailable")
    try fm.createDirectory(at: deniedDirectory, withIntermediateDirectories: false)
    guard chmod(deniedDirectory.path, 0) == 0 else { throw POSIXError(.EIO) }
    defer { chmod(deniedDirectory.path, 0o700) }
    let absent = StartupFolder(domain: .allUsersAgents, path: temporary.appendingPathComponent("absent").path)
    let denied = StartupFolder(domain: .daemons, path: deniedDirectory.path)
    var coverageProbe: StartupFileProbe = DarwinFileProbe()
    if geteuid() == 0 { coverageProbe = DenyPathProbe(path: deniedDirectory.path) }
    let coverage = StartupScanner(folders: [absent, denied], mountedVolumes: { [] }, signature: { _ in .unsigned }, fs: coverageProbe).scan()
    expect("S6", coverage.unavailableFolders == [StartupFolderIssue(folder: denied, errno: EACCES)]
           && !StartupRules.summary(coverage).complete, "missing folder is empty and denied folder is reported")

    let protectedProgram = folder.appendingPathComponent("protected-program.plist")
    let protectedJob = try PropertyListSerialization.data(fromPropertyList: ["Label": "protected", "Program": protectedPlist.path],
                                                          format: .xml, options: 0)
    try protectedJob.write(to: protectedProgram)
    signed.paths.removeAll()
    for (name, program, args) in [("canary", "/bin/bash", ["bash", "-lc", canary]),
                                  ("stdin", "/bin/sh", ["sh", "-s", canary]),
                                  ("relative-program", "true", []),
                                  ("empty-program", "", []),
                                  ("invalid-program", "/usr/bin/true", [false])] as [(String, String, [Any])] {
        let data = try PropertyListSerialization.data(fromPropertyList: ["Label": name, "Program": program, "ProgramArguments": args],
                                                       format: .xml, options: 0)
        try data.write(to: folder.appendingPathComponent(name + ".plist"))
    }
    observed.calls.removeAll()
    let third = scanner.scan()
    let presentPrograms = Set(third.items.filter { $0.target == .present }.compactMap(\.resolvedProgram))
    let expectedPrograms: Set<String> = ["/usr/bin/true", "/bin/bash", "/bin/sh", "/usr/bin/env", "/bin/zsh"]
    expect("S7", presentPrograms == expectedPrograms && Set(signed.paths) == expectedPrograms
           && signed.paths.count == expectedPrograms.count
           && item(third, "protected-program.plist")?.signature == .notChecked
           && third.items.filter { $0.target != .present }.allSatisfy { $0.signature == .notChecked },
           "one signature per present program")
    expect("S8", item(third, "run-at-load.plist")?.target == .present
           && item(third, "missing-target.plist")?.target == .notFound
           && item(third, "volume.plist")?.target == .volumeUnavailable
           && item(third, "interpreter-protected.plist")?.scriptTarget == .notChecked(.protectedFolder), "real program and script states")

    let canaryItems = ["canary.plist", "stdin.plist"].compactMap { item(third, $0) }
    expect("S8b", canaryItems.count == 2 && canaryItems.allSatisfy {
        $0.interpreter?.script == nil && $0.scriptTarget == nil
            && !(StartupText.programPath($0) ?? "").contains(canary)
            && !StartupText.displayName(of: $0).contains(canary)
    } && !observed.calls.contains(canary)
       && !String(decoding: StartupRules.encodeSummary(StartupRules.summary(third)), as: UTF8.self).contains(canary),
           "inline and stdin arguments do not reach the UI, accessibility, probes or summary")
    let finalCounts = StartupRules.summary(third)
    expect("S8c", item(third, "relative-program.plist")?.definition == .incomplete(.invalidProgramPath)
           && item(third, "relative-program.plist")?.target == .undetermined
           && item(third, "relative-program.plist")?.signature == .notChecked
           && item(third, "empty-program.plist")?.definition == .incomplete(.missingProgram)
           && item(third, "invalid-program.plist")?.definition == .incomplete(.invalidProgramType)
           && finalCounts.configurations == counts.configurations + 3
           && finalCounts.placeholders == counts.placeholders + 3,
           "Program origin, empty values and malformed arguments do not cause signature checks")

    let scriptJobs = temporary.appendingPathComponent("script-jobs", isDirectory: true)
    try fm.createDirectory(at: scriptJobs, withIntermediateDirectories: false)
    let fakeFish = temporary.appendingPathComponent("fish", isDirectory: false)
    let presentScript = temporary.appendingPathComponent("clear script.sh", isDirectory: false)
    let missingScript = temporary.appendingPathComponent("missing-script.sh", isDirectory: false)
    try Data().write(to: fakeFish)
    try Data().write(to: presentScript)
    let scriptCommands: [(String, [String])] = [
        ("fish-init", [fakeFish.path, "-C", fishCanary]),
        ("fish-command", [fakeFish.path, "-c", fishCanary]),
        ("fish-script", [fakeFish.path, "-C", fishCanary, presentScript.path]),
        ("absolute", ["/bin/bash", presentScript.path]),
        ("missing", ["/bin/bash", missingScript.path]),
        ("relative", ["/bin/bash", "./backup.sh"])
    ]
    for (name, args) in scriptCommands {
        let plist = try PropertyListSerialization.data(fromPropertyList: ["Label": name, "ProgramArguments": args],
                                                       format: .xml, options: 0)
        try plist.write(to: scriptJobs.appendingPathComponent(name + ".plist"))
    }
    let scriptProbe = RecordingProbe()
    var scriptScanner = StartupScanner(folders: [StartupFolder(domain: .userAgents, path: scriptJobs.path)],
                                       mountedVolumes: { [] }, signature: { _ in apple }, fs: scriptProbe)
    var scriptOpens: [String] = []
    scriptScanner.openPlist = { parent, name in
        scriptOpens.append(name)
        return StartupDisk.openPlist(parent, name)
    }
    let scripts = scriptScanner.scan()
    let fishItems = ["fish-init.plist", "fish-command.plist"].compactMap { item(scripts, $0) }
    expect("S8d", fishItems.count == 2 && fishItems.allSatisfy { fish in
        fish.interpreter?.inline == true && fish.interpreter?.script == nil && fish.scriptTarget == nil
            && ["en", "es"].allSatisfy { lang in
                let sharedUI = StartupText.interpreterDetails(fish, lang: lang)
                let visible = sharedUI + [StartupText.displayName(of: fish), StartupText.programPath(fish) ?? ""]
                return sharedUI.count == 1 && visible.allSatisfy { !$0.contains("CANARY") }
            }
    } && !scriptProbe.calls.contains { $0.contains("CANARY") || $0 == "/bin/echo" }
      && !scriptOpens.contains { $0.contains("CANARY") || $0 == "echo" },
           "fish inline code is absent from card and sheet text, metadata probes and opens")
    let identifiableScript = item(scripts, "absolute.plist")
    let relativeScript = item(scripts, "relative.plist")
    let fishScript = item(scripts, "fish-script.plist")
    expect("S8e", identifiableScript?.scriptTarget == .present
           && fishScript?.interpreter?.inline == true && fishScript?.scriptTarget == .present
           && fishScript.map { StartupText.interpreterDetails($0, lang: "en").allSatisfy { !$0.contains("CANARY") } } == true
           && identifiableScript.map {
               StartupText.interpreterDetails($0, lang: "es").last == "Script: \(presentScript.path) · Está en el disco"
           } == true
           && item(scripts, "missing.plist")?.scriptTarget == .notFound
           && relativeScript?.scriptTarget == .undetermined
           && relativeScript.map {
               StartupText.interpreterDetails($0, lang: "en").last == "Script: ./backup.sh · Working directory unknown"
           } == true
           && !scriptProbe.calls.contains { $0.contains("backup.sh") },
           "absolute scripts retain their state and relative scripts are displayed without probing")

    func signedItem(_ name: String, _ status: SignatureStatus, domain: StartupDomain = .userAgents) -> StartupItem {
        StartupItem(plistPath: "/\(name).plist", domain: domain,
                    definition: StartupRules.definition(from: ["Label": name, "Program": "/usr/bin/true"]),
                    resolvedProgram: "/usr/bin/true", target: .present, signature: status, associatedApp: .none)
    }
    let extra = [
        signedItem("Zeta", .valid(SignerIdentity(kind: .appStore, name: "Zeta", teamID: "TWO"))),
        signedItem("Gamma", .valid(SignerIdentity(kind: .developerID, name: "alpha", teamID: "ONE"))),
        signedItem("Beta", .valid(SignerIdentity(kind: .developerID, name: "alpha", teamID: "ONE"))),
        signedItem("Unsigned", .unsigned, domain: .daemons),
        signedItem("Invalid", .invalid(-1)), signedItem("Failed", .failed(-1))
    ]
    let sections = StartupRules.sections(third.items + extra)
    let expectedGroups: [SignerGroup] = [.developer(name: "alpha", teamID: "ONE"), .developer(name: "Zeta", teamID: "TWO"),
                                         .apple, .unknownInAccount, .unknownAuthor, .invalidSignature, .notVerified]
    let interpreter = item(third, "interpreter-script.plist")
    expect("S9", sections.map(\.section) == [.configurations, .targetMissing, .notChecked, .placeholders, .unreadable]
           && sections.first?.groups.compactMap(\.group) == expectedGroups
           && sections.first?.groups.first?.items.map { StartupText.label(of: $0) } == ["Beta", "Gamma"]
           && sections.dropFirst().allSatisfy { $0.groups.count == 1 && $0.groups[0].group == nil }
           && interpreter.map(StartupRules.group(for:)) == .unknownInAccount && interpreter?.signature == apple
           && StartupRules.associatedApp(programPath: "/Applications/Outer.app/Contents/Inner.app/Contents/MacOS/helper", bundleIDs: ["com.example"]) ==
                .enclosingBundle(path: "/Applications/Outer.app", name: "Outer.app")
           && StartupRules.associatedApp(programPath: "/bin/true", bundleIDs: ["com.example"]) == .bundleID("com.example"),
           "section, signer, label ordering and app attribution")
    let batch = temporary.appendingPathComponent("batch")
    try fm.createDirectory(at: batch, withIntermediateDirectories: false)
    for index in 0..<200 {
        let plist = try PropertyListSerialization.data(fromPropertyList: [
            "Label": "job-\(index)", "Program": "/usr/bin/true", "AssociatedBundleIdentifiers": "com.cala.test.\(index)"
        ], format: .xml, options: 0)
        try plist.write(to: batch.appendingPathComponent("\(index).plist"))
    }
    let start = ProcessInfo.processInfo.systemUptime
    scanner = StartupScanner(folders: [StartupFolder(domain: .userAgents, path: batch.path)],
                             mountedVolumes: { [] }, signature: { _ in apple })
    let batchResult = scanner.scan()
    let prepared = StartupPresentation(batchResult)
    let elapsed = ProcessInfo.processInfo.systemUptime - start
    expect("S10", batchResult.items.count == 200 && prepared.groups.count == 200
           && Set(prepared.groups.map(\.id)).count == 200 && elapsed < 1,
           String(format: "200 plists and app groups in %.3f s", elapsed))

    let executable = URL(fileURLWithPath: CommandLine.arguments[0], isDirectory: false)
    let shell = temporary.appendingPathComponent("unsigned.sh")
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: shell)
    expect("S11", StartupDisk.executableKind(shell.path) == .script
           && StartupDisk.executableKind("/usr/bin/true") == .binary
           && StartupDisk.executableKind(temporary.appendingPathComponent("absent-executable").path) == .unreadable,
           "read-only shebang detection distinguishes scripts from binaries")
    let shellAlias = temporary.appendingPathComponent("script-alias")
    try fm.linkItem(at: shell, to: shellAlias)
    expect("S12", StartupDisk.executableID(shell.path) != nil
           && StartupDisk.executableID(shell.path) == StartupDisk.executableID(shellAlias.path),
           "file identity recognizes two names for the same executable")
    let alteredBinary = temporary.appendingPathComponent("altered")
    let signedOriginal = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: false)
    var altered = try Data(contentsOf: signedOriginal)
    altered[altered.count / 2] ^= 1
    try altered.write(to: alteredBinary)
    let firstSignature = StartupSigning.status(forExecutableAt: "/bin/bash")
    let trustError: Int32 = -2147409622 // CSSMERR_TP_NOT_TRUSTED
    if firstSignature == .failed(trustError),
       ProcessInfo.processInfo.environment["CALA_STARTUP_APPLE_FIXTURE_UNAVAILABLE"] == "1" {
        print("SKIP G1 Apple trust fixture unavailable to codesign in this environment")
    } else {
        expect("G1", { if case .valid(let signer) = firstSignature { return signer.kind == .apple && signer.name == "Apple" }; return false }(),
               "Apple signature on /bin/bash (\(firstSignature))")
    }
    #if arch(arm64)
    let expectedCheckSignature = SignatureStatus.adHoc
    #else
    let expectedCheckSignature = SignatureStatus.unsigned
    #endif
    expect("G2", StartupSigning.status(forExecutableAt: executable.path) == expectedCheckSignature, "check executable signature")
    expect("G3", StartupSigning.status(forExecutableAt: shell.path) == .unsigned, "unsigned text script")
    let alteredSignature = StartupSigning.status(forExecutableAt: alteredBinary.path)
    expect("G4", { if case .invalid = alteredSignature { return true }; return false }(), "modified executable rejected (\(alteredSignature))")
    let signingDone = DispatchSemaphore(value: 0)
    let missingSignature = LockedResult<SignatureStatus>()
    DispatchQueue.global().async {
        missingSignature.set(StartupSigning.status(forExecutableAt: absent.path))
        signingDone.signal()
    }
    let signingFinished = signingDone.wait(timeout: .now() + 5) == .success
    expect("G5", signingFinished && missingSignature.get() == .failed(ENOENT), "missing executable within five seconds")
    let copiedExecutable = temporary.appendingPathComponent("adhoc-copy", isDirectory: false)
    try fm.copyItem(at: signedOriginal, to: copiedExecutable)
    var localVolume = statfs()
    let writableLocal = statfs(copiedExecutable.path, &localVolume) == 0
        && localVolume.f_flags & UInt32(MNT_LOCAL) != 0 && localVolume.f_flags & UInt32(MNT_RDONLY) == 0
    let copiedSignature = StartupSigning.status(forExecutableAt: copiedExecutable.path)
    expect("G7", writableLocal && copiedSignature == .adHoc,
           "ad hoc executable copied to a writable local volume (\(copiedSignature))")
    if CommandLine.arguments.count >= 5 {
        let appExecutable = CommandLine.arguments[3]
        let expectedTeam = CommandLine.arguments[4]
        let appSignature = StartupSigning.status(forExecutableAt: appExecutable)
        let matchesReference: Bool
        if case .valid(let signer) = appSignature {
            matchesReference = signer.kind == .developerID && signer.teamID == expectedTeam
        } else {
            matchesReference = false
        }
        expect("G8", matchesReference, "installed Developer ID executable \(appExecutable), Team ID \(expectedTeam) (\(appSignature))")
    } else {
        print("SKIP G8 no known Developer ID fixture verified by codesign in this environment")
    }
    let trustFailure = StartupSigning.validationFailure(trustError)
    let integrityFailure = StartupSigning.validationFailure(errSecCSSignatureFailed)
    let trustGroup = StartupRules.group(for: signedItem("Trust", trustFailure))
    let integrityGroup = StartupRules.group(for: signedItem("Integrity", integrityFailure))
    expect("G9", trustFailure == .failed(trustError)
           && StartupSigning.validationFailure(errSecCSSignatureUntrusted) == .failed(errSecCSSignatureUntrusted)
           && trustGroup == .notVerified
           && StartupText.whoMade(signedItem("Trust", trustFailure), lang: "es") == "No se pudo comprobar"
           && StartupText.whoMade(signedItem("Trust", trustFailure), lang: "en") == "Couldn't check"
           && integrityFailure == .invalid(errSecCSSignatureFailed) && alteredSignature == integrityFailure
           && integrityGroup == .invalidSignature
           && StartupText.whoMade(signedItem("Integrity", integrityFailure), lang: "es") == "No se sabe: el programa no coincide con su firma"
           && StartupText.whoMade(signedItem("Integrity", integrityFailure), lang: "en") == "Unknown: the program doesn't match its signature",
           "trust and integrity failures get different signer groups and details")
    expect("G6", StartupRules.signerName(leafSummary: "Developer ID Application: Google LLC (EQHXZ8M8AV)", teamID: "EQHXZ8M8AV", kind: .developerID) == "Google LLC"
           && StartupRules.signerName(leafSummary: "Apple Development: Jane Roe (ABCDE12345)", teamID: nil, kind: .otherCertificate) == "Jane Roe"
           && StartupRules.signerName(leafSummary: nil, teamID: nil, kind: .apple) == "Apple"
           && StartupRules.signerName(leafSummary: nil, teamID: "TEAM", kind: .otherCertificate) == "TEAM", "signer names")

    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    func date(_ day: Int) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: 10, minute: 42))!
    }
    let now = date(21)
    func summary(_ count: Int, _ day: Int, complete: Bool = true) -> StartupScanSummary {
        StartupScanSummary(date: date(day), configurations: count, placeholders: 5, unreadable: 0, complete: complete)
    }
    func locale(_ lang: String) -> Locale { Locale(identifier: lang == "es" ? "es_ES" : "en_US") }
    func row(_ data: StartupScanSummary?, _ lang: String) -> StartupRowText {
        StartupText.row(summary: data, now: now, calendar: calendar, locale: locale(lang), lang: lang)
    }
    func rowAX(_ data: StartupScanSummary?, _ lang: String) -> String {
        StartupText.rowAccessibility(summary: data, now: now, calendar: calendar, locale: locale(lang), lang: lang)
    }
    let languages = ["en", "es"]
    let spanishTitle = "Programas que arrancan solos"
    let englishTitle = "Programs that start on their own"
    var counted = summary(18, 21)
    counted.starting = 16
    expect("X1", row(nil, "es") == StartupRowText(title: spanishTitle, count: "", stale: nil)
           && row(nil, "en") == StartupRowText(title: englishTitle, count: "", stale: nil)
           && row(counted, "es") == StartupRowText(title: spanishTitle, count: "16", stale: nil)
           && row(counted, "en") == StartupRowText(title: englishTitle, count: "16", stale: nil)
           && row(summary(0, 21), "es").count == "Ninguno"
           && row(summary(0, 21), "en").count == "None"
           && row(summary(16, 21, complete: false), "es").count == "16 o más"
           && row(summary(16, 21, complete: false), "en").count == "16 or more"
           && rowAX(counted, "es") == spanishTitle + ": 16. Revisado hoy."
           && rowAX(nil, "en") == englishTitle + ": not checked yet."
           && rowAX(summary(16, 21, complete: false), "es") ==
                spanishTitle + ": 16 o más. No se pudo leer una carpeta. Revisado hoy.", "row variants and accessibility")
    expect("X2", languages.allSatisfy { row(summary(1, 14), $0).stale == nil }
           && row(summary(128, 13, complete: false), "es").stale == "revisado el 13 dic."
           && row(summary(128, 13, complete: false), "en").stale == "checked Dec 13",
           "the review date appears only after seven days")

    func checked(_ day: Int, _ lang: String) -> String {
        StartupText.checkedAt(date(day), now: now, calendar: calendar, locale: locale(lang), lang: lang)
            .replacingOccurrences(of: "\u{202F}", with: " ")
    }
    expect("X3", StartupText.headerTitle(16, lang: "es") == "16 programas pueden arrancar solos"
           && StartupText.headerTitle(1, lang: "es") == "1 programa puede arrancar solo"
           && StartupText.headerTitle(1, lang: "en") == "1 program can start on its own"
           && StartupText.headerTitleAtLeast(16, lang: "en") == "At least 16 programs can start on their own"
           && StartupText.headerTitleAtLeast(16, lang: "es") == "Al menos 16 programas pueden arrancar solos"
           && StartupText.headerSubtitle(lang: "es") == "El inicio depende de cada programa y de tus ajustes. Cala no cambia nada."
           && StartupText.whatCalaChecksBody(lang: "en").contains("three folders")
           && checked(21, "es") == "Revisado hoy a las 10:42"
           && checked(20, "es") == "Revisado ayer a las 10:42"
           && checked(19, "es") == "Revisado el 19 dic. a las 10:42"
           && checked(21, "en") == "Checked today at 10:42 AM"
           && checked(20, "en") == "Checked yesterday at 10:42 AM"
           && checked(19, "en") == "Checked Dec 19 at 10:42 AM", "header copy and localized timestamps")

    let shortTriggers: [(LaunchTrigger, String, String)] = [
        (.atLoad, "Al iniciar sesión", "At login"), (.keepAlive(.always), "Mantener en marcha", "Keep running"),
        (.keepAlive(.restartOnFailure), "Volver a abrir si falla", "Reopen if it fails"),
        (.keepAlive(.restartOnSuccess), "Volver a abrir al terminar", "Reopen when it ends"),
        (.keepAlive(.restartOnCrash), "Volver a abrir si falla", "Reopen if it fails"),
        (.keepAlive(.restartUnlessCrash), "Volver a abrir al terminar", "Reopen when it ends"),
        (.keepAlive(.conditional), "Según una condición", "Under a condition"),
        (.interval(seconds: 3600), "Cada hora", "Every hour"),
        (.interval(seconds: 86400), "Cada día", "Every day"),
        (.calendar([CalendarEntry(minute: 0, hour: 3)]), "A las 3:00", "At 3:00"),
        (.calendar([CalendarEntry(hour: 3), CalendarEntry(hour: 4)]), "Según un horario", "On a schedule"),
        (.watchPaths(count: 1), "Si cambia un archivo", "When a file changes"),
        (.queueDirectories(count: 1), "Si llega un archivo", "When a file arrives"),
        (.startOnMount, "Al conectar un disco", "When a disk connects"),
        (.onDemand, "Cuando otra app lo pide", "When another app asks"),
        (.launchEvents, "Ante eventos del sistema", "On system events"),
        (.unknown(key: "test"), "Sin horario claro", "No clear schedule")
    ]
    expect("X9", shortTriggers.allSatisfy { trigger, es, en in
        StartupText.whenShort([trigger], domain: .userAgents, lang: "es") == es
            && StartupText.whenShort([trigger], domain: .userAgents, lang: "en") == en
    } && StartupText.whenShort([.atLoad], domain: .daemons, lang: "es") == "Al encender"
      && StartupText.whenShort([.atLoad, .keepAlive(.always)], domain: .userAgents, lang: "es") == "Mantener en marcha"
      && StartupText.whenShort([.atLoad, .onDemand, .startOnMount], domain: .userAgents, lang: "en") == "At login · when another app asks"
      && StartupText.whenShort([], domain: .userAgents, lang: "es") == "Sin inicio automático indicado", "short triggers, fusion and order")

    let labels = [
        ("com.google.GoogleUpdater.wake", "Google Updater (wake)"),
        ("com.google.keystone.agent", "Keystone (agent)"),
        ("com.logi.optionsplus.updater", "Optionsplus (updater)"),
        ("com.docker.vmnetd", "Vmnetd"), ("local.backup-photos", "Backup photos"),
        ("com.demo.XMLReader.x86", "XML Reader (x86)"), ("com.demo.123", "com.demo.123")
    ]
    let named = labels.map { signedItem($0.0, apple) }
    expect("X10", zip(named, labels).allSatisfy { StartupText.displayName(of: $0, lang: "en") == $1.1 }
           && StartupText.displayName(of: named[0], lang: "es") == "Google Updater (wake)"
           && StartupText.displayName(of: named[2], lang: "es") == "Optionsplus (actualizador)"
           && StartupText.displayName(of: signedItem("com.example.OldSync.helper", apple), lang: "es") == "Old Sync (auxiliar)"
           && StartupText.displayName(of: StartupItem(plistPath: "/local.backup-photos.plist", domain: .userAgents,
                                                       definition: .placeholder, target: .undetermined,
                                                       signature: .notChecked, associatedApp: .none)) == "Backup photos",
           "human program names and filename fallback")

    let developer = SignatureStatus.valid(SignerIdentity(kind: .developerID, name: "Example", teamID: "TEAM"))
    var bundle = signedItem("Zulu", developer)
    bundle.associatedApp = .bundleID("com.example.app")
    var enclosure = signedItem("Alpha", developer)
    enclosure.associatedApp = .enclosingBundle(path: "/Applications/Example.app", name: "Example.app")
    var leftover = signedItem("Old", .notChecked)
    leftover.target = .notFound
    expect("X15", StartupText.shortReason(leftover, lang: "es") == "Programa no encontrado"
           && StartupText.shortReason(leftover, lang: "en") == "Program not found"
           && StartupText.whatItIs(leftover, lang: "es") == "Este archivo apunta a un programa que Cala no encontró en el disco."
           && StartupText.headerTitle(0, lang: "es") == "Revisión de arranque"
           && StartupText.headerTitleAtLeast(0, lang: "en") == "Startup review"
           && StartupText.emptyTitle(complete: false, lang: "es").hasSuffix("que pudo leer")
           && StartupText.unreadableNote(1, lang: "es").contains("este archivo")
           && StartupText.unreadableNote(2, lang: "es").contains("estos archivos"),
           "empty reviews, unreadable files and leftovers describe only what's known")
    let samples = [bundle, enclosure, signedItem("Other", developer), signedItem("Apple", apple),
                   signedItem("Unchecked", .notChecked), signedItem("Mine", .adHoc),
                   signedItem("Unknown", .unsigned, domain: .daemons), signedItem("Invalid", .invalid(-1)), leftover]
    let result = StartupScanResult(date: now, items: samples, unavailableFolders: [])
    let presentation = StartupPresentation(result, appNames: ["com.example.app": "Example.app"],
                                           appKeys: ["com.example.app": "/Applications/Example.app"], lang: "en")
    let expectedKeys: [StartupGroupKey] = [.app("/Applications/Example.app"), .developer(name: "Example", teamID: "TEAM"),
                                          .apple, .notVerified, .unknownInAccount, .unknownAuthor, .invalidSignature]
    let appGroup = presentation.groups.first { $0.key == expectedKeys[0] }
    expect("X11", Set(presentation.groups.map(\.key)) == Set(expectedKeys)
           && presentation.groups.map { $0.key.rank } == [0, 0, 1, 2, 3, 4, 5]
           && appGroup?.title == "Example" && appGroup?.subtitle == "Example · 2 programs"
           && appGroup?.items.map { StartupText.displayName(of: $0, lang: "en") } == ["Alpha", "Zulu"],
           "app aliases, alphabetical program order and group order")
    let otherDeveloper = SignatureStatus.valid(SignerIdentity(kind: .developerID, name: "Other", teamID: "OTHER"))
    var otherBundle = bundle
    otherBundle.signature = otherDeveloper
    var otherEnclosure = enclosure
    otherEnclosure.signature = otherDeveloper
    let mixedGroups = [[bundle, otherEnclosure], [enclosure, otherBundle]].map { items in
        StartupPresentation(StartupScanResult(date: now, items: items, unavailableFolders: []),
                            appNames: ["com.example.app": "Example.app"],
                            appKeys: ["com.example.app": "/Applications/Example.app"], lang: "en").groups
    }
    expect("X11a", mixedGroups.allSatisfy { $0.count == 1 && $0[0].subtitle == "Example, Other · 2 programs"
           && $0[0].items.map { StartupText.displayName(of: $0, lang: "en") } == ["Alpha", "Zulu"] },
           "app group lists both developers in the same order regardless of which program sorts first")
    let newCounts = StartupRules.summary(result)
    expect("X12", newCounts.configurations == 9 && newCounts.starting == 8 && newCounts.leftovers == 1
           && newCounts.unknownAuthor == 2 && newCounts.invalidSignature == 1 && newCounts.notChecked == 1
           && presentation.leftovers == [leftover], "shared counts exclude leftovers from the starting total")
    let oldJSON = Data(#"{"date":0,"configurations":16,"placeholders":5,"unreadable":0,"complete":true}"#.utf8)
    let old = StartupRules.decodeSummary(oldJSON)
    expect("X13", old?.configurations == 16 && old?.starting == nil && row(old, "en").count == "16",
           "old startup-last-scan.json decodes and supplies the fallback count")
    let protectedBundle = "/Users/demo/Downloads/Protected.app"
    let iconProbe = FakeProbe([:])
    expect("X14", StartupRules.iconBundlePath(protectedBundle, mountedVolumes: [], fs: iconProbe, home: "/Users/demo") == nil
           && iconProbe.calls.isEmpty, "a protected bundle yields the fallback tile without a filesystem probe")

    func buttons(_ lang: String) -> [String] {
        [StartupText.checkAgain(lang: lang), StartupText.openLoginItems(lang: lang), StartupText.whatCalaChecks(lang: lang),
         StartupText.whatIsThis(lang: lang), StartupText.showInFinder(lang: lang)]
    }
    func surface(_ lang: String) -> [String] {
        var texts = buttons(lang) + [
            StartupText.windowTitle(lang: lang), StartupText.headerTitle(16, lang: lang),
            StartupText.headerSubtitle(lang: lang), StartupText.whatCalaChecksBody(lang: lang),
            StartupText.checking(lang: lang), StartupText.firstScan(lang: lang), StartupText.noticeIncomplete(1, lang: lang),
            StartupText.noticeIncomplete(2, lang: lang), StartupText.emptyTitle(complete: true, lang: lang), StartupText.emptyTitle(complete: false, lang: lang),
            StartupText.emptyBody(lang: lang),
            StartupText.allFailedTitle(lang: lang), StartupText.allFailedBody(lang: lang),
            StartupText.inspectorEmptyTitle(lang: lang), StartupText.inspectorEmptyBody(lang: lang), StartupText.inspectorGone(lang: lang),
            StartupText.leftoversTitle(lang: lang), StartupText.leftoversNote(lang: lang),
            StartupText.otherFilesTitle(6, lang: lang), StartupText.otherFilesNote(lang: lang),
            StartupText.emptyFilesTitle(5, lang: lang), StartupText.emptyFilesNote(lang: lang),
            StartupText.unreadableTitle(1, lang: lang), StartupText.unreadableNote(1, lang: lang), StartupText.unreadableNote(2, lang: lang),
            StartupText.chipLeftovers(2, lang: lang), StartupText.chipUnknown(2, lang: lang),
            StartupText.chipInvalid(1, lang: lang), StartupText.chipNotChecked(1, lang: lang),
            StartupText.finderUnavailable(lang: lang), StartupText.itemHint(lang: lang), StartupText.chipHint(lang: lang),
            StartupText.rowHint(lang: lang), rowAX(nil, lang), rowAX(counted, lang),
            StartupText.howToTurnItOff(lang: lang), StartupText.unknownPurpose(lang: lang),
            StartupText.badgeMaybeOff(lang: lang), StartupText.badgeDiskOff(lang: lang), StartupText.badgeScript(lang: lang),
            StartupText.badgeNotChecked(lang: lang), StartupText.scriptExplanation(hasFile: true, lang: lang), StartupText.scriptExplanation(hasFile: false, lang: lang), StartupText.appValueHelp(lang: lang), StartupText.appLabel(lang: lang),
            StartupText.whenLabel(lang: lang), StartupText.whoLabel(lang: lang), StartupText.whatLabel(lang: lang),
            StartupText.howToTurnItOffLabel(lang: lang), StartupText.technicalLabel(lang: lang),
            StartupText.hideInspector(lang: lang), StartupText.showInspector(lang: lang), checked(19, lang)
        ]
        texts += samples.flatMap { [StartupText.whoMade($0, lang: lang), StartupText.whatItIs($0, lang: lang),
                                     StartupText.appValue($0, appNames: [:], lang: lang)] }
        texts += StartupPresentation(result, lang: lang).groups.flatMap { [$0.title, $0.subtitle] }
        texts += shortTriggers.flatMap { trigger, _, _ in
            [StartupText.trigger(trigger, domain: .daemons, lang: lang),
             StartupText.whenShort([trigger], domain: .daemons, lang: lang)]
        }
        texts += StartupDomain.allCases.map { StartupText.windowsEquivalent($0, lang: lang) }
        return texts
    }
    let copy = languages.flatMap(surface)
    let technical = languages.flatMap { lang in
        StartupDomain.allCases.flatMap { [StartupText.folder($0, lang: lang), StartupText.techKind($0, lang: lang)] }
    }
    expect("X4", copy.allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty },
           "nonempty bilingual copy throughout the feature")
    let disallowed = ["optimiz", "limpi", "clean", "speed up", "acelera"]
    let jargon = ["configuración", "marcador", "destino", "daemon", "agente"]
    expect("X5", (copy + technical).allSatisfy { line in
        !line.hasSuffix("…") && !line.hasSuffix("...") && !disallowed.contains { line.lowercased().contains($0) }
    } && copy.allSatisfy { line in !jargon.contains { line.lowercased().contains($0) } }
      && buttons("en") == ["Check again", "Open Login Items", "What Cala checks", "What is this?", "Show in Finder"]
      && buttons("es") == ["Volver a revisar", "Abrir Ítems de inicio", "Qué revisa Cala", "¿Qué es esto?", "Mostrar en Finder"],
           "button labels and vocabulary without guide exceptions")
    expect("X8", bash.map {
        StartupText.interpreter($0, lang: "en") ==
            "Runs a script with /bin/bash. The interpreter’s signature doesn’t identify the script’s author."
        && StartupText.interpreter($0, lang: "es") ==
            "Ejecuta un script con /bin/bash. La firma del intérprete no identifica al autor del script."
    } == true && inline.map {
        StartupText.interpreter($0, lang: "en") ==
            "Runs commands with /bin/sh. The interpreter’s signature doesn’t identify who wrote the commands."
        && StartupText.interpreter($0, lang: "es") ==
            "Ejecuta órdenes con /bin/sh. La firma del intérprete no identifica a quien escribió las órdenes."
    } == true && env.map {
        StartupText.interpreter($0, lang: "en") ==
            "Launcher: /usr/bin/env. Runs a script with python3. The launcher’s signature doesn’t identify the script’s author."
        && StartupText.interpreter($0, lang: "es") ==
            "Lanzador: /usr/bin/env. Ejecuta un script con python3. La firma del lanzador no identifica al autor del script."
    } == true, "exact interpreter authorship copy in both languages")
    let support = temporary.appendingPathComponent("summary")
    try fm.createDirectory(at: support, withIntermediateDirectories: false)
    let store = StartupSummaryFile(directory: support.path, mountedVolumes: { [] })
    let savedFile = support.appendingPathComponent("startup-last-scan.json")
    let unrelated = temporary.appendingPathComponent("untouched.json")
    let otherSummary = summary(4, 21)
    let untouchedData = StartupRules.encodeSummary(otherSummary)
    try untouchedData.write(to: unrelated)
    try fm.createSymbolicLink(at: savedFile, withDestinationURL: unrelated)
    let deniedSummaryLink = store.load() == nil
    let replacedSummary = store.save(counts) && store.load() == counts
    let untouchedBytes = try Data(contentsOf: unrelated)
    try fm.removeItem(at: savedFile)
    func paddedSummary(_ size: Int) -> Data {
        untouchedData + Data(repeating: 32, count: size - untouchedData.count)
    }
    try paddedSummary(4096).write(to: savedFile)
    let allowedAtLimit = store.load() == otherSummary
    let oversizedSummary = paddedSummary(4097)
    try oversizedSummary.write(to: savedFile)
    let deniedLarge = StartupRules.decodeSummary(oversizedSummary) == otherSummary && store.load() == nil
    try fm.removeItem(at: savedFile)
    guard mkfifo(savedFile.path, 0o600) == 0 else { throw POSIXError(.EIO) }
    let summaryDone = DispatchSemaphore(value: 0)
    let fifoSummary = LockedResult<Bool>()
    DispatchQueue.global().async {
        fifoSummary.set(store.load() == nil)
        summaryDone.signal()
    }
    let fifoFinished = summaryDone.wait(timeout: .now() + 5) == .success
    try fm.removeItem(at: savedFile)
    try untouchedData.write(to: savedFile)
    let directSummary = store.load() == otherSummary
    let supportLink = temporary.appendingPathComponent("summary-link")
    try fm.createSymbolicLink(at: supportLink, withDestinationURL: support)
    let redirected = StartupSummaryFile(directory: supportLink.path, mountedVolumes: { [] })
    expect("X7", deniedSummaryLink && replacedSummary && untouchedBytes == untouchedData && deniedLarge
           && allowedAtLimit && fifoFinished && fifoSummary.get() && directSummary
           && redirected.load() == nil && !redirected.save(counts),
           "summary rejects links, oversized files, FIFO and a redirected support directory")
    let encoded = StartupRules.encodeSummary(counts)
    let json = String(decoding: encoded, as: UTF8.self)
    let keys = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
    expect("X6", StartupRules.decodeSummary(encoded) == counts
           && Set(keys?.keys.map { $0 } ?? []) == ["date", "configurations", "placeholders", "unreadable", "complete",
                                                "starting", "leftovers", "unknownAuthor", "invalidSignature", "notChecked"]
           && !json.contains("com.") && !json.contains("/"), "summary stores only date, counts and coverage")
}

final class FakeProbe: StartupFileProbe, StartupBootVolumeAliases {
    let results: [String: ProbeResult]
    let links: [String: String]
    var calls: [String] = []
    var aliasLookups: [String] = []

    init(_ results: [String: ProbeResult] = [:], links: [String: String] = [:]) {
        self.results = results
        self.links = links
    }

    func lstat(_ path: String) -> ProbeResult {
        calls.append(path)
        return results[path] ?? .missing
    }
    func readlink(_ path: String) -> String? {
        calls.append(path)
        return links[path]
    }
    func isBootVolumeAlias(_ path: String) -> Bool {
        aliasLookups.append(path)
        return links[path] == "/"
    }
}

struct DenyPathProbe: StartupFileProbe {
    let path: String
    func lstat(_ candidate: String) -> ProbeResult { candidate == path ? .denied(EACCES) : DarwinFileProbe().lstat(candidate) }
    func readlink(_ candidate: String) -> String? { DarwinFileProbe().readlink(candidate) }
}

final class Signatures {
    var paths: [String] = []
}

final class RecordingProbe: StartupFileProbe, StartupBootVolumeAliases {
    private let disk = DarwinFileProbe()
    var calls: [String] = []

    func lstat(_ path: String) -> ProbeResult {
        calls.append(path)
        return disk.lstat(path)
    }
    func readlink(_ path: String) -> String? {
        calls.append(path)
        return disk.readlink(path)
    }
    func isBootVolumeAlias(_ path: String) -> Bool { disk.isBootVolumeAlias(path) }
}

final class LockedResult<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value?

    func set(_ result: Value) {
        lock.lock()
        value = result
        lock.unlock()
    }
    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value!
    }
}

func run() throws {
    let fm = FileManager.default
    guard let canonical = realpath(fm.temporaryDirectory.path, nil) else { throw POSIXError(.EIO) }
    defer { free(canonical) }
    let temporary = URL(fileURLWithPath: String(cString: canonical), isDirectory: true)
        .appendingPathComponent("cala-startup-" + UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: temporary, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: temporary) }
    try check(fixtures: URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true), temporary: temporary)
}

func checkLive() {
    func item(_ label: String, path: String?, domain: StartupDomain = .userAgents,
              kind: StartupExecutableKind = .binary, fileID: StartupExecutableID? = nil) -> StartupItem {
        let job = StartupJob(label: label, program: path.map(ProgramReference.absolute) ?? .unusable(""),
                             arguments: [], triggers: [.atLoad], disabledHint: false, associatedBundleIDs: [])
        return StartupItem(plistPath: label, domain: domain, definition: .job(job),
                           resolvedProgram: path, target: path == nil ? .undetermined : .present,
                           executableKind: kind, executableID: fileID, signature: .notChecked,
                           associatedApp: StartupRules.associatedApp(programPath: path, bundleIDs: []))
    }

    func candidate(_ parent: Int32, _ path: String? = nil, name: String? = nil,
                   id: StartupExecutableID? = nil) -> StartupLiveMatcher.Candidate {
        .init(parent: parent, executable: path.map { .init(path: $0, fileID: id) },
              shortName: name.map { Data($0.utf8.prefix(16)) })
    }

    typealias Metrics = (at: Double, cpu: UInt64, bytes: UInt64, birth: UInt64)
    func sample(_ attribution: StartupLiveAttribution, metrics: [Int32: Metrics] = [:]) -> StartupLiveSample {
        let readings = attribution.owners.map { pid, owner in
            let measured = metrics[pid]
            let counters = measured.map { EnergyCounters(start: $0.birth, cpuNanoseconds: $0.cpu, wakeups: 0) }
            return (pid, StartupLiveSample.Reading(itemID: owner, path: nil, fileID: nil, uptime: measured?.at ?? 0,
                                                  metrics: counters.flatMap { value in measured.map { (value, $0.bytes) } }))
        }
        return StartupLiveSample(processes: Dictionary(uniqueKeysWithValues: readings), attribution: attribution,
                                 finishedAt: metrics.values.map(\.at).max() ?? 0)
    }

    let postgresPath = "/opt/homebrew/Cellar/postgresql@17/17.11_1/bin/postgres"
    let bridgePath = "/Library/Printers/Brother/Utilities/Server/HttpToUsbBridge.app/Contents/MacOS/HttpToUsbBridge"
    let dockerPath = "/Library/PrivilegedHelperTools/com.docker.vmnetd"
    let postgres = item("com.pandatrack.postgres", path: postgresPath)
    let bridge = item("com.brother.HttpToUsbBridge", path: bridgePath, domain: .allUsersAgents)
    let daemon = item("com.docker.vmnetd", path: dockerPath, domain: .daemons)
    let updater = item("com.google.GoogleUpdater.wake", path: "/opt/GoogleUpdater", domain: .allUsersAgents)
    let absent = item("local.absent", path: "/opt/absent")
    let keystone = item("com.google.keystone", path: nil)
    let longA = item("local.long-a", path: "/opt/0123456789abcdefAlpha")
    let longB = item("local.long-b", path: "/opt/0123456789abcdefBeta")
    let script = item("local.script", path: "/opt/watch.sh", kind: .script)
    let unreadable = item("local.unreadable", path: "/opt/private-tool", kind: .unreadable)
    let matcher = StartupLiveMatcher([postgres, bridge, daemon, updater, absent, keystone, longA, longB, script, unreadable])
    let printedList = """
    PID	Status	Label
    37656	0	com.pandatrack.postgres
    77985 -9 com.brother.HttpToUsbBridge
    -	0	com.google.GoogleUpdater.wake
    90225	0	com.docker.vmnetd
    """
    let jobs = StartupLaunchJob.query(printedList)!
    expect("L1", jobs[postgres.id] == .init(pid: 37656, status: 0)
           && jobs[bridge.id] == .init(pid: 77985, status: -9)
           && jobs[updater.id] == .init(pid: nil, status: 0)
           && jobs[absent.id] == nil && StartupLaunchJob.query("11  bad  bad-status") == nil,
           "launchctl list distinguishes a PID, a dash, and an absent label")

    let candidates: [Int32: StartupLiveMatcher.Candidate] = [
        37656: candidate(1, postgresPath),
        37658: candidate(37656, postgresPath),
        37659: candidate(37658, "/opt/postgres-worker"),
        25678: candidate(1, postgresPath),
        25679: candidate(25678, postgresPath),
        71121: candidate(1, postgresPath),
        77985: candidate(1, bridgePath),
        637: candidate(1, dockerPath),
        638: candidate(637, dockerPath),
        639: candidate(638, "/opt/network-child"),
        42: candidate(1, "/opt/GoogleUpdater"),
        51: candidate(1, nil, name: "0123456789abcdef"),
        52: candidate(1, nil, name: "unrelated"),
        53: candidate(1, "/tmp/absent", name: "absent")
    ]
    let ownership = matcher.attribute(candidates, jobs: jobs)
    func pids(_ owner: StartupItem, in attribution: StartupLiveAttribution) -> Set<Int32> {
        Set(attribution.owners.filter { $0.value == owner.id }.keys)
    }
    expect("L2", pids(postgres, in: ownership) == [37656, 37658, 37659]
           && pids(bridge, in: ownership) == [77985]
           && ownership.sources[postgres.id] == .launchd && ownership.sources[bridge.id] == .launchd,
           "launchd owns only the registered Postgres tree, including nonmatching grandchildren")
    expect("L3", ownership.sources[updater.id] == .launchd && pids(updater, in: ownership).isEmpty
           && sample(ownership).states()[updater.id] == .notRunning,
           "a stopped launchd job wins over a matching executable elsewhere")
    expect("L4", pids(daemon, in: ownership) == [637, 638, 639] && ownership.sources[daemon.id] == .path
           && ownership.owners[90225] == nil,
           "fallback starts from matching roots and descends, ignoring GUI launchd entries for daemons")
    let fallback = matcher.attribute(candidates, jobs: [:])
    expect("L5", fallback.sources[postgres.id] == .path && pids(postgres, in: fallback) == [25678, 25679, 37656, 37658, 37659, 71121],
           "a job absent from launchctl falls back to path and file identity")
    let baseline = sample(ownership, metrics: [37656: (10, 100_000_000, 180, 1), 37658: (10, 100_000_000, 20, 1),
                                               37659: (10, 100_000_000, 10, 1), 77985: (10.2, 100_000_000, 60, 1)])
    let states = baseline.states()
    expect("L6", states[absent.id] == .notRunning && states[longA.id] == .unknown && states[longB.id] == .unknown
           && states[script.id] == .unknown && states[unreadable.id] == .unknown && states[keystone.id] == .unknown
           && keystone.displayedLiveState(states[keystone.id]) == nil,
           "a pathless p_comm affects only matching 16-byte prefixes, and unresolvable leftovers have no badge")
    expect("L7", states[postgres.id] == .running(memoryBytes: 210, cpuPercent: nil, processCount: 3)
           && states[bridge.id] == .running(memoryBytes: 60, cpuPercent: nil, processCount: 1)
           && states[daemon.id] == .running(memoryBytes: nil, cpuPercent: nil, processCount: 3, cpuComplete: false),
           "first sample includes memory; fully measured and wholly denied jobs are not partial")

    var withWorker = candidates
    withWorker[37660] = candidate(37656, "/opt/new-worker")
    let later = sample(matcher.attribute(withWorker, jobs: jobs), metrics: [
        37656: (11.5, 130_000_000, 180, 1), 37658: (12, 120_000_000, 20, 1),
        37659: (11.5, 130_000_000, 10, 2), 37660: (11.5, 50_000_000, 5, 1),
        77985: (12.2, 120_000_000, 60, 1), 637: (12, 100_000_000, 15, 1)
    ])
    let current = later.states(since: baseline)
    expect("L8", current[postgres.id] == .running(memoryBytes: 215, cpuPercent: 3, processCount: 4)
           && current[bridge.id] == .running(memoryBytes: 60, cpuPercent: 1, processCount: 1),
           "per-process CPU intervals survive new workers and reused PIDs")
    let mixed = StartupLiveState.running(memoryBytes: 15, cpuPercent: nil, processCount: 3, complete: false, cpuComplete: false)
    expect("L9", current[daemon.id] == mixed && StartupText.liveDetails(mixed, lang: "en").hasSuffix("Partial reading")
           && StartupText.liveDetails(states[daemon.id]!, lang: "es") == "Corriendo",
           "only an item with both measured and unavailable processes is partial")
    let missingRoot = matcher.attribute([:], jobs: [postgres.id: .init(pid: 37656, status: 0)])
    expect("L10", sample(missingRoot).states()[postgres.id] == .running(memoryBytes: nil, cpuPercent: nil, processCount: 1, cpuComplete: false),
           "a positive launchd PID is authoritative when process details are inaccessible")

    let logiPath = "/Library/Application Support/Logitech.localized/LogiOptionsPlus/logioptionsplus_agent.app/Contents/MacOS/logioptionsplus_agent"
    let logiID = StartupExecutableID(device: 7, inode: 1274502612)
    let agent = item("com.logi.cp-dev-mgr", path: logiPath, fileID: logiID)
    let logi = StartupLiveMatcher([agent])
    let argc: [UInt8] = [1, 0, 0, 0]
    let payload = argc + Array(logiPath.utf8) + [0, 0] + Array("/ignored/argv0".utf8) + [0]
    let recorded = StartupLiveMatcher.executablePath(vnode: "", error: ENOENT) { payload[...] }
    let execAlias = logiPath.replacingOccurrences(of: "Logitech.localized", with: "LOGITECH.localized")
    let recovered = logi.attribute([34837: candidate(1, recorded), 34_838: candidate(1, execAlias, id: logiID)], jobs: [:])
    expect("L11", recorded == logiPath && pids(agent, in: recovered) == [34837, 34838]
           && StartupLiveMatcher.executablePath(vnode: "", error: EPERM) { payload[...] } == logiPath
           && StartupLiveMatcher.executablePath(vnode: "/vnode", error: 0) { payload[...] } == "/vnode",
           "ENOENT and EPERM use the recorded exec path, and a usable vnode path takes priority")
    let truncated = argc + Array(logiPath.utf8)
    expect("L12", StartupLiveMatcher.executablePath(vnode: "", error: ENOENT) { truncated[...] } == nil
           && StartupLiveMatcher.executablePath(vnode: "", error: ESRCH) { payload[...] } == nil,
           "truncated records and vanished processes don't yield executable paths")
    let independent = logi.attribute([34837: candidate(1, execAlias, id: .init(device: 8, inode: logiID.inode)),
                                      34838: candidate(1, logiPath + "-other"),
                                      34839: candidate(1, logiPath.replacingOccurrences(of: "logioptionsplus_agent", with: "helper"))],
                                     jobs: [:])
    expect("L13", sample(independent).states()[agent.id] == .notRunning,
           "a different volume, spelling, or executable within a bundle cannot seed a path tree")

    let measured = StartupLiveState.running(memoryBytes: 180 * 1_048_576, cpuPercent: 2, processCount: 2)
    let large = StartupLiveState.running(memoryBytes: (1 << 30) + 32 * 1_048_576, cpuPercent: 0.4, processCount: 1)
    let unmeasured = StartupLiveState.running(memoryBytes: nil, cpuPercent: nil, processCount: 1)
    let summaryMeasured = StartupLiveState.running(memoryBytes: 960 * 1_048_576, cpuPercent: 1, processCount: 1)
    let four = [measured, measured, summaryMeasured, unmeasured]
    expect("L14", StartupText.liveSummary(four, complete: true, lang: "es")
           == "4 están corriendo. 3 usan 1,3 GB; macOS no deja medir el otro."
           && StartupText.liveSummary(four, complete: true, lang: "en")
           == "4 are running. 3 of them use 1.3 GB; macOS doesn't let Cala measure the other one."
           && StartupText.liveSummary([measured, unmeasured, unmeasured], complete: true, lang: "es")
           == "3 están corriendo. 1 usa 180 MB; macOS no deja medir los otros 2.",
           "bilingual summary counts measured and unmeasured programs and handles plural forms")
    expect("L15", StartupText.liveSummary([measured, measured], complete: true, lang: "en") == "2 are running and use 360 MB."
           && StartupText.liveSummary([.notRunning], complete: true, lang: "es") == "Ahora mismo no hay ninguno corriendo."
           && StartupText.liveSummary([], complete: true, lang: "en") == nil
           && StartupText.liveSummary([.unknown], complete: true, lang: "es") == "Cala no pudo confirmar qué programas están corriendo.",
           "complete, empty and unknown inventory summaries")
    expect("L16", StartupText.liveDetails(measured, lang: "en") == "Running · 180 MB · 2%"
           && StartupText.liveDetails(large, lang: "es") == "Corriendo · 1,0 GB · <1 %"
           && StartupText.liveDetails(.notRunning, lang: "es") == "No está corriendo"
           && StartupText.liveDetails(.notRunning, lang: "en") == "Not running"
           && StartupText.liveDetails(.unknown, lang: "es") == "Estado desconocido"
           && StartupText.liveDetails(.unknown, lang: "en") == "Status unknown"
           && StartupText.liveMemory(1_288_490_189, lang: "es") == "1,2 GB", "bilingual states and one-decimal memory above 1 GB")
    expect("L17", StartupLiveState.group([measured]) == nil
           && StartupLiveState.group([measured, .notRunning]) == nil
           && StartupLiveState.group([measured, .unknown]) == nil
           && StartupLiveState.group([measured, unmeasured]) == .running(memoryBytes: nil, cpuPercent: nil, processCount: 3)
           && StartupLiveState.group([measured, measured]) == .running(memoryBytes: 360 * 1_048_576, cpuPercent: 4, processCount: 4),
           "an app card totals only groups with at least two running programs")
    expect("L18", StartupText.liveNote(measured, lang: "es") == nil
           && StartupText.liveNote(unmeasured, lang: "es") == "macOS no deja a Cala medir este programa."
           && StartupText.liveNote(.notRunning, lang: "es") == "Mientras no está corriendo no gasta CPU ni memoria."
           && StartupText.liveNote(.unknown, lang: "es") == "Cala no pudo comprobar si está corriendo.",
           "each inspector state has its own note")

    let failedQueries = [StartupLaunchJob.query(""), StartupLaunchJob.query(printedList, status: 1),
                         StartupLaunchJob.query(printedList, timedOut: true),
                         StartupLaunchJob.query(printedList, launchFailed: true),
                         StartupLaunchJob.query(printedList, stdoutComplete: false)]
    expect("L19", failedQueries.allSatisfy {
        let failed = matcher.attribute(candidates, jobs: $0)
        return pids(postgres, in: failed).isEmpty && sample(failed).states()[postgres.id] == .unknown
            && pids(daemon, in: failed) == [637, 638, 639]
    } && StartupLaunchJob.query("PID\tStatus\tLabel") == [:],
           "launchctl failures cannot claim unrelated Postgres trees, and a header-only listing is valid")
    let formats = StartupLaunchJob.query("PID\tStatus\tLabel\n42    -9     label with words\n-\t0\tlabel\twith tab")
    expect("L20", formats?["label with words"] == .init(pid: 42, status: -9)
           && formats?["label\twith tab"] == .init(pid: nil, status: 0)
           && StartupLaunchJob.query("PID\tStatus\tLabel\n…\n42\t0\tlabel") == nil,
           "space and TSV delimiters preserve internal label characters and reject truncated text")

    let prior = sample(ownership, metrics: [37656: (10, 100_000_000, 10, 1), 37659: (10, 100_000_000, 10, 1),
                                           77985: (10, 100_000_000, 60, 1)])
    let intervalFailure = sample(ownership, metrics: [37656: (13, 130_000_000, 25, 1),
                                                      37658: (13, 130_000_000, 25, 1),
                                                      37659: (14.8, 100_000_000, 25, 1),
                                                      77985: (14.8, 100_000_000, 60, 1)])
        .states(since: prior)
    expect("L21", intervalFailure[bridge.id] == .running(memoryBytes: 60, cpuPercent: nil, processCount: 1, cpuComplete: false)
           && intervalFailure[postgres.id] == .running(memoryBytes: 75, cpuPercent: 1, processCount: 3, cpuComplete: false),
           "4.8-second intervals and denied baselines leave CPU incomplete while memory remains complete")

    let duplicate = item("local.duplicate-daemon", path: dockerPath, domain: .daemons)
    for order in [[daemon, duplicate], [duplicate, daemon]] {
        let ambiguous = StartupLiveMatcher(order).attribute([637: candidate(1, dockerPath)], jobs: [:])
        expect("L22", ambiguous.owners.isEmpty && sample(ambiguous).states()[daemon.id] == .unknown
               && sample(ambiguous).states()[duplicate.id] == .unknown, "shared exact executable is ambiguous in either order")
    }
    let lostTable = matcher.attribute([:], jobs: jobs, enumerated: false)
    expect("L23", sample(lostTable).states()[daemon.id] == .unknown
           && sample(lostTable).states()[updater.id] == .notRunning
           && sample(lostTable).states()[postgres.id] == .running(memoryBytes: nil, cpuPercent: nil, processCount: 1,
                                                                 complete: false, cpuComplete: false),
           "failure of both enumerations preserves launchd evidence and withholds inferred totals")
    let possibleRoot = matcher.attribute([637: candidate(1, dockerPath), 638: candidate(637, dockerPath),
                                          640: candidate(1, name: "com.docker.vmnetd")], jobs: [:])
    expect("L24", sample(possibleRoot, metrics: [637: (10, 10, 180, 1), 638: (10, 10, 80, 1)]).states()[daemon.id]
           == .running(memoryBytes: nil, cpuPercent: nil, processCount: 2, complete: false, cpuComplete: false),
           "a second potential root with an unreadable path invalidates totals from a confirmed root")

    let unresolved = matcher.attribute([303: candidate(1)], jobs: [keystone.id: .init(pid: 303, status: 0)])
    let unresolvedState = sample(unresolved, metrics: [303: (10, 10, 120, 1)]).states()[keystone.id]
    expect("L25", unresolved.sources[keystone.id] == .launchd
           && keystone.displayedLiveState(unresolvedState) == .running(memoryBytes: 120, cpuPercent: nil, processCount: 1)
           && StartupText.liveSummary([.notRunning, states[keystone.id]!], complete: true, lang: "en")
           == "Cala couldn't confirm which programs are running.", "launchd can verify unresolved agents; the summary includes unchecked jobs")
    expect("L26", StartupLiveSample(processes: [:], attribution: ownership, finishedAt: 24).nextCapture == 27
           && StartupLiveSample(processes: [:], attribution: ownership, finishedAt: 31).nextCapture == 34,
           "every capture gets three seconds of rest regardless of how long it took")

    let cyclic = matcher.attribute([637: candidate(638, dockerPath), 638: candidate(637, dockerPath),
                                    71121: candidate(71121, postgresPath)], jobs: [:])
    let cycleStates = sample(cyclic).states()
    expect("L27", cyclic.owners.isEmpty && cycleStates[daemon.id] == .unknown && cycleStates[postgres.id] == .unknown,
           "a two-process cycle and a self-parent both have no reliable executable root")

    let oldID = StartupExecutableID(device: 7, inode: 300)
    let newID = StartupExecutableID(device: 7, inode: 301)
    let installed = item("local.replaced", path: "/opt/replaced", fileID: oldID)
    let oldMatcher = StartupLiveMatcher([installed])
    let replacement: [Int32: StartupLiveMatcher.Candidate] = [123: candidate(1, "/opt/replaced", id: newID)]
    let conflict = oldMatcher.attribute(replacement, jobs: [:])
    let validated = oldMatcher.revalidated { _ in newID }.attribute(replacement, jobs: [:])
    let unverified = oldMatcher.revalidated { _ in nil }.attribute(replacement, jobs: [:])
    expect("L28", conflict.owners.isEmpty && sample(conflict).states()[installed.id] == .unknown
           && validated.owners[123] == installed.id && sample(unverified).states()[installed.id] == .unknown,
           "matching path with a contradictory inode waits for revalidation")

    var cache = StartupExecutableCache()
    var kindReads = 0
    func validatedID(_ id: StartupExecutableID, mtime: Int, kind: StartupExecutableKind) -> StartupExecutableID? {
        cache.validatedID(at: "/opt/replaced", stamp: .init(id: id, seconds: mtime, nanoseconds: 0)) {
            kindReads += 1
            return kind
        }
    }
    expect("L29", validatedID(oldID, mtime: 1, kind: .binary) == oldID
           && validatedID(oldID, mtime: 1, kind: .script) == oldID && kindReads == 1
           && validatedID(newID, mtime: 1, kind: .binary) == newID && kindReads == 2
           && validatedID(newID, mtime: 2, kind: .script) == nil && kindReads == 3,
           "the identity cache reuses unchanged data and revalidates inode and mtime changes")
    expect("L30", StartupText.liveSummary([measured, .unknown], complete: true, lang: "es") == "1 está corriendo y usa 180 MB."
           && StartupText.liveSummary([measured, .unknown], complete: true, lang: "en") == "1 is running and uses 180 MB.",
           "a live summary with running jobs leaves author coverage to the existing chip")

    let vim = item("local.vim", path: "/usr/bin/vim", fileID: newID)
    let alias = StartupLiveMatcher.Executable.identify("/usr/bin/vi", directID: nil) {
        .init(path: "/usr/bin/vim", fileID: newID)
    }
    let unresolvedAlias = StartupLiveMatcher.Executable.identify("/usr/bin/vi", directID: nil) { nil }
    let aliasMatch = StartupLiveMatcher([vim]).attribute(
        [42: .init(parent: 1, executable: alias, shortName: nil)], jobs: [:])
    expect("L31", aliasMatch.owners[42] == vim.id && unresolvedAlias.path == "/usr/bin/vi",
           "a differently named symlink resolves to the configured executable, and a failed lookup retains the reported path")

    let sharedBridge = StartupItem(plistPath: "shared-bridge.plist", domain: .userAgents, definition: bridge.definition,
                                   resolvedProgram: bridgePath, target: .present, executableKind: .binary,
                                   signature: .notChecked, associatedApp: bridge.associatedApp)
    let bridgeDaemon = item("local.bridge-daemon", path: bridgePath, domain: .daemons)
    let reserved = StartupLiveMatcher([bridge, sharedBridge, bridgeDaemon]).attribute(
        [77985: candidate(1, bridgePath)], jobs: jobs)
    let reservedStates = sample(reserved).states()
    let withParent = StartupLiveMatcher([bridge, sharedBridge, bridgeDaemon]).attribute(
        [637: candidate(1, bridgePath), 77985: candidate(637, bridgePath)], jobs: jobs)
    expect("L32", reserved.owners[77985] == nil && reservedStates[bridge.id] == .unknown
           && reservedStates[sharedBridge.id] == .unknown && reservedStates[bridgeDaemon.id] == .notRunning
           && withParent.owners[637] == bridgeDaemon.id && withParent.owners[77985] == nil,
           "an ambiguous launchd claim reserves its PID from path matching")

    let denied = sample(ownership).states(since: baseline)[bridge.id]
    let deniedState = StartupLiveState.running(memoryBytes: nil, cpuPercent: nil, processCount: 1, cpuComplete: false)
    expect("L33", denied == deniedState && StartupText.liveDetails(deniedState, lang: "es") == "Corriendo",
           "a wholly denied current reading has incomplete CPU coverage and no figures")

    let leadingTabs = StartupLaunchJob.query("42\t0\t  label\twith tab")
    expect("L34", leadingTabs?["  label\twith tab"] == .init(pid: 42, status: 0)
           && leadingTabs?["label\twith tab"] == nil, "TSV preserves leading spaces and internal tabs in labels")

    let inventory = StartupScanResult(date: Date(), items: [postgres, absent], unavailableFolders: [])
    expect("L35", postgres.displayedLiveState(nil) == .unknown
           && inventory.liveSummary(for: [:], lang: "es") == "Cala no pudo confirmar qué programas están corriendo."
           && postgres.displayedLiveState(current[postgres.id]).map { StartupText.liveDetails($0, lang: "es") }
                == "Corriendo · 215 bytes · 3 %"
           && absent.displayedLiveState(current[absent.id]) == .notRunning
           && inventory.liveSummary(for: current, lang: "es") == "1 está corriendo y usa 215 bytes.",
           "the same sample updates row and inspector figures and the inventory summary by item ID")
}

func checkWindowVisibility() {
    var visibility = StartupWindowVisibility()
    expect("W1", !visibility.update(.occlusionChanged(visible: true))
           && visibility.update(.shown),
           "opening starts sampling before any visible occlusion notification")
    expect("W2", !visibility.update(.occlusionChanged(visible: false))
           && visibility.update(.becameKey)
           && !visibility.update(.occlusionChanged(visible: false))
           && visibility.update(.occlusionChanged(visible: true)),
           "covering pauses sampling; focusing or exposing the window resumes it")
    expect("W3", !visibility.update(.miniaturized)
           && !visibility.update(.occlusionChanged(visible: true))
           && visibility.update(.deminiaturized),
           "minimizing stops sampling and restoring starts it without an occlusion notification")
    expect("W4", !visibility.update(.closed)
           && !visibility.update(.becameKey)
           && !visibility.update(.occlusionChanged(visible: true))
           && visibility.update(.shown),
           "callbacks after closing cannot restart sampling; reopening can")
}

do { try run() }
catch { expect("setup", false, String(describing: error)) }
checkLive()
checkWindowVisibility()
print("\(passes) PASS, \(failures) FAIL")
exit(failures == 0 ? 0 : 1)
