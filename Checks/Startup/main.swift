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
    let runAtLoad = "Al cargarse (normalmente al iniciar sesión)"
    expect("P1", parsedJob("run-at-load")?.label == "com.example.runatload"
           && parsedJob("run-at-load")?.program == .absolute("/usr/bin/true")
           && parsedJob("run-at-load")?.triggers == [.atLoad]
           && when("run-at-load") == runAtLoad
           && when("run-at-load", domain: .daemons) == "Al cargarse (normalmente al encender el Mac)"
           && when("run-at-load", "en") == "When loaded (usually at login)", "XML job, agent and daemon copy")
    expect("P2", when("calendar-dict") == "A las 3:00 (si dormía, una vez al despertar)"
           && when("calendar-dict", "en") == "At 3:00 (if asleep, once on waking)", "single calendar entry")
    expect("P3", when("calendar-array") == "Los lunes a las 9:30; el día 1 de cada mes a las 0:00 (si dormía, una vez al despertar)"
           && when("calendar-array", "en") == "On Mondays at 9:30; on day 1 of each month at 0:00 (if asleep, once on waking)",
           "multiple calendar entries")
    expect("P4", when("calendar-array-many") == "En 5 horarios (si dormía, una vez al despertar)", "long calendar summary")
    let sleepSuffix = " (si dormía, una vez al despertar)"
    expect("P5", calendarTextFor(["Minute": 0]) == "Cada hora, en el minuto 0" + sleepSuffix
           && calendarTextFor([String: Int]()) == "Cada minuto" + sleepSuffix
           && calendarTextFor(["Hour": 3]) == "Cada minuto entre las 3:00 y las 3:59" + sleepSuffix
           && calendarTextFor(["Weekday": 0]) == "Los domingos cada minuto" + sleepSuffix
           && calendarTextFor(["Weekday": 7]) == calendarTextFor(["Weekday": 0])
           && calendarTextFor(["Month": 1, "Day": 2, "Weekday": 1, "Hour": 3, "Minute": 4]) ==
                "En enero el día 2 o los lunes a las 3:04" + sleepSuffix
           && text(StartupRules.triggers(["StartCalendarInterval": ["Month": 1, "Day": 2, "Weekday": 1, "Hour": 3, "Minute": 4]]), "en") ==
                "In January on day 2 or on Mondays at 3:04 (if asleep, once on waking)"
           && [["Hour": 25], ["Minute": "x"], ["Minute": true], ["Hour": 1.0], []].allSatisfy { calendarTextFor($0) == unknown },
           "wildcards, order, Sunday aliases and invalid values")
    let intervals = [(86400, "1 día"), (5400, "1 h 30 min"), (300, "5 min"), (45, "45 s"), (90, "90 s")]
    expect("P6", when("interval") == "Intervalo solicitado: 1 h (se salta si el Mac duerme)"
           && when("interval", "en") == "Requested interval: 1 h (skipped while the Mac sleeps)"
           && intervals.allSatisfy { StartupText.interval(seconds: $0.0, lang: "es") == $0.1 }
           && ([0, -5, "3600", true, 1.0] as [Any]).allSatisfy { text(StartupRules.triggers(["StartInterval": $0])) == unknown }
           && when("odd-types") == unknown, "interval formats and invalid types")
    expect("P7", when("keepalive-dict") == runAtLoad + " · Se reinicia si se cierra con error", "run at load and restart on error")
    func keepAlive(_ value: Any) -> String { text(StartupRules.triggers(["KeepAlive": value])) }
    expect("P8", when("keepalive-true") == "Siempre activo: si se cierra, macOS lo vuelve a abrir"
           && keepAlive(false) == "No pide arrancar solo: solo si algo lo lanza"
           && keepAlive(["Crashed": true]) == "Se reinicia si se bloquea"
           && keepAlive(["Crashed": false]) == "Se reinicia salvo si se bloqueó"
           && keepAlive(["SuccessfulExit": true]) == runAtLoad + " · Se reinicia si termina sin error"
           && keepAlive(["NetworkState": true]) == "No pide arrancar solo: solo si algo lo lanza"
           && keepAlive(["PathState": ["/opt/x": true]]) == "Se mantiene activo según una condición"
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
           "Cuando cambia un archivo o carpeta concreta · Cuando aparece algo en una carpeta · Al conectar un disco · Cuando otra app lo pide · Ante ciertos eventos del sistema"
           && StartupRules.triggers(["MachServices": ["job": true], "Sockets": ["socket": [:]]]) == [.onDemand],
           "trigger ordering and deduplication")
    expect("P15", parsedJob("disabled")?.disabledHint == true
           && when("disabled").hasSuffix("El archivo pide no cargarlo; el estado real lo decide macOS"), "disabled hint")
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
            && !StartupText.program($0).contains(canary)
            && !StartupText.cardAction(StartupText.showInFinder(), item: $0).contains(canary)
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
                let visible = sharedUI + [StartupText.cardTitle(fish, lang: lang), StartupText.program(fish, lang: lang)]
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
               StartupText.interpreterDetails($0, lang: "es").last == "Script: \(presentScript.path) · Programa presente"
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
    let prepared = StartupInventory(batchResult)
    let elapsed = ProcessInfo.processInfo.systemUptime - start
    expect("S10", batchResult.items.count == 200 && prepared.bundleIDs.count == 200
           && prepared.rows.count == 202 && Set(prepared.rows.map(\.id)).count == 202 && elapsed < 1,
           String(format: "200 plists and inventory rows in %.3f s", elapsed))

    let executable = URL(fileURLWithPath: CommandLine.arguments[0], isDirectory: false)
    let shell = temporary.appendingPathComponent("unsigned.sh")
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: shell)
    let alteredBinary = temporary.appendingPathComponent("altered")
    let signedOriginal = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: false)
    var altered = try Data(contentsOf: signedOriginal)
    altered[altered.count / 2] ^= 1
    try altered.write(to: alteredBinary)
    let firstSignature = StartupSigning.status(forExecutableAt: "/bin/bash")
    expect("G1", { if case .valid(let signer) = firstSignature { return signer.kind == .apple && signer.name == "Apple" }; return false }(),
           "Apple signature on /bin/bash (\(firstSignature))")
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
    let trustError: Int32 = -2147409622 // CSSMERR_TP_NOT_TRUSTED, also returned for G1 in the sandbox.
    let trustFailure = StartupSigning.validationFailure(trustError)
    let integrityFailure = StartupSigning.validationFailure(errSecCSSignatureFailed)
    let trustGroup = StartupRules.group(for: signedItem("Trust", trustFailure))
    let integrityGroup = StartupRules.group(for: signedItem("Integrity", integrityFailure))
    expect("G9", trustFailure == .failed(trustError)
           && StartupSigning.validationFailure(errSecCSSignatureUntrusted) == .failed(errSecCSSignatureUntrusted)
           && trustGroup == .notVerified && StartupText.group(trustGroup, count: 1, lang: "es") == "Firma sin comprobar · 1"
           && StartupText.signature(trustFailure, lang: "es") == "No se pudo comprobar la firma"
           && StartupText.signature(trustFailure, lang: "en") == "Couldn't check the signature"
           && integrityFailure == .invalid(errSecCSSignatureFailed) && alteredSignature == integrityFailure
           && integrityGroup == .invalidSignature && StartupText.group(integrityGroup, count: 1, lang: "es") == "Firma no válida · 1"
           && StartupText.signature(integrityFailure, lang: "es") == "Firma no válida: el archivo no coincide con su firma"
           && StartupText.signature(integrityFailure, lang: "en") == "Invalid signature: the file doesn't match its signature",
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
    func row(_ data: StartupScanSummary?, _ lang: String) -> [String] {
        StartupText.row(summary: data, now: now, calendar: calendar, locale: locale(lang), lang: lang)
    }
    let es = row(summary(16, 21), "es")
    let en = row(summary(16, 21), "en")
    let oldES = row(summary(16, 19), "es")[0].components(separatedBy: " · ").last ?? ""
    let oldEN = row(summary(16, 19), "en")[0].components(separatedBy: " · ").last ?? ""
    expect("X1", row(nil, "en") == ["At startup and in the background · Not checked yet"]
           && row(nil, "es") == ["Al iniciar y en segundo plano · Sin revisar"]
           && en == ["At startup and in the background · 16 configurations · reviewed today",
                     "At startup and in the background · 16 · today", "At startup · 16"]
           && es == ["Al iniciar y en segundo plano · 16 configuraciones · revisado hoy",
                     "Al iniciar y en segundo plano · 16 · hoy", "Al iniciar · 16"]
           && row(summary(1, 21), "en")[0].contains(" · 1 configuration · ")
           && row(summary(1, 21), "es")[0].contains(" · 1 configuración · ")
           && row(summary(0, 21), "en")[0].contains(" · none found · ")
           && row(summary(0, 21), "es")[0].contains(" · ninguna configuración · ")
           && row(summary(1, 20), "en")[0].hasSuffix(" · reviewed yesterday")
           && row(summary(1, 20), "es")[0].hasSuffix(" · revisado ayer")
           && oldES.hasPrefix("revisado el ") && oldES.contains("19")
           && oldEN.hasPrefix("reviewed ") && oldEN.contains("19")
           && row(summary(1, 21, complete: false), "en").allSatisfy { $0.hasSuffix(" · incomplete") }
           && row(summary(1, 21, complete: false), "es").allSatisfy { $0.hasSuffix(" · incompleta") }
           && StartupText.rowAccessibility(summary: summary(16, 21), now: now, calendar: calendar, locale: locale("en"), lang: "en") ==
                "At startup and in the background: 16 configurations, reviewed today. Opens What starts on your Mac."
           && StartupText.rowAccessibility(summary: summary(16, 21), now: now, calendar: calendar, locale: locale("es"), lang: "es") ==
                "Al iniciar y en segundo plano: 16 configuraciones, revisado hoy. Abre Qué arranca en tu Mac.", "row variants and accessibility")
    let languages = ["en", "es"]
    expect("X2", languages.allSatisfy { lang in
        [nil, summary(0, 19), summary(1, 20), summary(16, 21, complete: false)].allSatisfy {
            let variants = row($0, lang)
            return variants.count == ($0 == nil ? 1 : 3) && zip(variants, variants.dropFirst()).allSatisfy { $0.count > $1.count }
        }
    }, "row variants use descending length")

    func header(_ lang: String) -> [String] {
        [StartupText.windowTitle(lang: lang)] + StartupText.tabs(lang: lang) + [
            StartupText.intro(lang: lang), StartupText.coverage(lang: lang), StartupText.openSettings(lang: lang),
            StartupText.readOnly(lang: lang), StartupText.checkAgain(lang: lang), StartupText.checking(lang: lang),
            StartupText.incomplete(.userAgents, lang: lang), StartupText.incomplete(.allUsersAgents, lang: lang),
            StartupText.incomplete(.daemons, lang: lang), StartupText.allFailed(lang: lang),
            StartupText.empty(lang: lang), StartupText.firstScan(lang: lang), StartupText.footerNote(lang: lang)
        ]
    }
    func scanned(_ day: Int, _ lang: String) -> String {
        StartupText.scanned(date(day), now: now, calendar: calendar, locale: locale(lang), lang: lang)
    }
    expect("X3", header("en") == [
        "What starts on your Mac", "What starts", "Mac for Windows users",
        "Settings other apps left so macOS opens programs on its own: at startup, at login or every so often. On Windows you'd see this under Startup in Task Manager and in Services.",
        "This list shows what is in three folders. Items may be turned off or may never have started. To see everything that opens when you log in, check System Settings.",
        "Open System Settings", "Cala only shows this: nothing changes.", "Check again", "Checking…",
        "Couldn't read ~/Library/LaunchAgents (your account). The list is incomplete.",
        "Couldn't read /Library/LaunchAgents (all accounts). The list is incomplete.",
        "Couldn't read /Library/LaunchDaemons (whole Mac). The list is incomplete.", "Couldn't read any of the three folders.",
        "There are no startup configurations in these three folders. Some apps may still open at login from System Settings.",
        "Checking the three folders…", "Cala only explains: no status in this list asks you to do anything."
    ] && header("es") == [
        "Qué arranca en tu Mac", "Qué arranca", "Mac para quien viene de Windows",
        "Configuraciones que otras apps dejaron para que macOS abra programas solos: al encender, al iniciar sesión o cada cierto tiempo. En Windows lo verías en Inicio del Administrador de tareas y en Servicios.",
        "Esta lista muestra lo que hay en tres carpetas. Puede estar desactivado o no haber arrancado nunca. Para ver todo lo que se abre al iniciar sesión, consulta Ajustes.",
        "Abrir Ajustes", "Cala solo lo muestra: nada cambia.", "Volver a revisar", "Revisando…",
        "No se pudo leer ~/Library/LaunchAgents (tu cuenta). La lista está incompleta.",
        "No se pudo leer /Library/LaunchAgents (todas las cuentas). La lista está incompleta.",
        "No se pudo leer /Library/LaunchDaemons (todo el Mac). La lista está incompleta.", "No se pudo leer ninguna de las tres carpetas.",
        "No hay configuraciones de arranque en estas tres carpetas. Aun así, algunas apps se abren al iniciar sesión desde Ajustes.",
        "Revisando las tres carpetas…", "Cala solo lo explica: ningún estado de esta lista pide que hagas nada."
    ] && scanned(21, "es") == "Revisado hoy 10:42" && scanned(20, "es") == "Revisado ayer 10:42"
      && scanned(19, "es") == "Revisado el 19 dic., 10:42"
      && scanned(21, "en").replacingOccurrences(of: "\u{202F}", with: " ") == "Checked today 10:42 AM"
      && scanned(20, "en").replacingOccurrences(of: "\u{202F}", with: " ") == "Checked yesterday 10:42 AM"
      && scanned(19, "en").replacingOccurrences(of: "\u{202F}", with: " ") == "Checked Dec 19, 10:42 AM", "exact header copy and localized timestamps")

    let states: [TargetState] = [.present, .notFound, .noAccess, .volumeUnavailable, .notChecked(.protectedFolder),
                                 .notChecked(.externalVolume), .undetermined, .failed(EIO)]
    let reasons: [UnreadableReason] = [.noPermission, .corrupt, .notADictionary, .tooLarge, .notRegularFile, .protectedLocation, .readError(EIO)]
    let signatures: [SignatureStatus] = [apple, .valid(SignerIdentity(kind: .developerID, name: "Example", teamID: nil)),
                                         .adHoc, .unsigned, .invalid(-1), .notChecked, .failed(-1)]
    let allTriggers: [LaunchTrigger] = [.atLoad, .keepAlive(.always), .keepAlive(.restartOnFailure), .keepAlive(.restartOnSuccess),
        .keepAlive(.restartOnCrash), .keepAlive(.restartUnlessCrash), .keepAlive(.conditional), .interval(seconds: 3600),
        .calendar([CalendarEntry(minute: 0, hour: 3)]), .watchPaths(count: 1), .queueDirectories(count: 1), .startOnMount,
        .onDemand, .launchEvents, .unknown(key: "test")]
    func buttons(_ lang: String) -> [String] {
        [StartupText.review(lang: lang), StartupText.openSettings(lang: lang), StartupText.checkAgain(lang: lang),
         StartupText.whatIsThis(lang: lang), StartupText.showInFinder(lang: lang), StartupText.done(lang: lang),
         StartupText.openActivityMonitor(lang: lang), StartupText.openConsole(lang: lang)]
    }
    func allText(_ lang: String) -> [String] {
        var texts = header(lang) + buttons(lang) + row(nil, lang) + row(summary(16, 21), lang)
        texts += [StartupText.rowHint(lang: lang), StartupText.rowAccessibility(summary: nil, lang: lang),
                  StartupText.rowAccessibility(summary: summary(16, 21), now: now, calendar: calendar, locale: locale(lang), lang: lang),
                  scanned(21, lang), scanned(20, lang), scanned(19, lang), StartupText.placeholdersNote(lang: lang),
                  StartupText.whatItIs(lang: lang), StartupText.signatureLabel(lang: lang), StartupText.signatureLabel(forLauncher: true, lang: lang),
                  StartupText.associatedAppLabel(lang: lang), StartupText.finderUnavailable(lang: lang),
                  StartupText.whenLabel(lang: lang), StartupText.fileLabel(lang: lang), StartupText.programLabel(lang: lang),
                  StartupText.howToTurnItOffLabel(lang: lang), StartupText.howToTurnItOff(lang: lang), StartupText.sheetNote(lang: lang),
                  StartupText.whereThingsAre(lang: lang), StartupText.notNeeded(lang: lang),
                  StartupText.memoryPressureHelp(lang: lang), StartupText.compressedMemoryHelp(lang: lang), StartupText.memoryOnDiskHelp(lang: lang)]
        texts += StartupDomain.allCases.flatMap { [StartupText.folder($0, lang: lang), StartupText.scope($0, lang: lang),
                                                   StartupText.whatItIs($0, lang: lang), StartupText.incomplete($0, lang: lang)] }
        texts += StartupSection.allCases.map { StartupText.section($0, count: 1, lang: lang) }
        texts += expectedGroups.map { StartupText.group($0, count: 1, lang: lang) }
        texts += states.map { StartupText.target($0, lang: lang) }
        texts += reasons.map { StartupText.unreadable($0, lang: lang) }
        texts += signatures.map { StartupText.signature($0, lang: lang) }
        texts += ([.missingLabel, .missingProgram, .invalidProgramType, .invalidProgramPath] as [IncompleteReason]).map { StartupText.incomplete($0, lang: lang) }
        texts += allTriggers.map { StartupText.trigger($0, domain: .userAgents, lang: lang) }
        texts += [StartupText.when([], domain: .daemons, disabledHint: true, lang: lang),
                  StartupText.trigger(.atLoad, domain: .daemons, lang: lang), StartupText.interval(seconds: 86400, lang: lang),
                  StartupText.calendarEntry(CalendarEntry(day: 1, weekday: 1, month: 1), lang: lang),
                  StartupText.script("/example.sh", state: .present, lang: lang)]
        let unknownLauncher = use("/usr/bin/env", ["-S", fishCanary])
        texts += [bash, inline, env, unknownLauncher].compactMap { $0 }.map { StartupText.interpreter($0, lang: lang) }
        texts += [identifiableScript, relativeScript, fishScript].compactMap { $0 }.flatMap { StartupText.interpreterDetails($0, lang: lang) }
        texts += [StartupText.cardAction(StartupText.showInFinder(lang: lang), item: extra[0], lang: lang),
                  StartupText.cardAction(StartupText.whatIsThis(lang: lang), item: extra[0], lang: lang)]
        var appItem = extra[0]
        appItem.associatedApp = .enclosingBundle(path: "/Example.app", name: "Example.app")
        texts += [StartupText.cardTitle(appItem, lang: lang), StartupText.associatedApp(appItem, lang: lang),
                  StartupText.associatedApp(extra[0], lang: lang), StartupText.program(appItem, lang: lang)]
        texts += StartupText.guideRows(lang: lang).flatMap { [$0.windows, $0.mac] }
        texts += StartupText.notNeededRows(lang: lang)
        return texts
    }
    expect("X4", languages.flatMap(allText).allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty },
           "nonempty bilingual copy throughout the feature")
    let expectedGuideExceptions = [
        "Cleaning the registry: There's no registry: each app keeps its settings separately.",
        "Limpiar el registro: No hay registro: cada app guarda sus ajustes aparte.",
        "\"Optimize everything\": No such button really works. If something is slow, the System panel tells you what.",
        "«Optimizar todo»: No existe un botón así que funcione. Si algo va lento, el panel Sistema te dice qué es."
    ]
    let literalGuideRows = languages.flatMap { StartupText.notNeededRows(lang: $0) }
    let disallowed = ["optimiz", "limpi", "clean", "speed up", "acelera"]
    let matching = languages.flatMap(allText).filter { line in disallowed.contains { line.lowercased().contains($0) } }
    expect("X5", matching.sorted() == expectedGuideExceptions.sorted()
           && expectedGuideExceptions.allSatisfy(literalGuideRows.contains)
           && languages.allSatisfy { StartupText.guideRows(lang: $0).count == 9 && StartupText.notNeededRows(lang: $0).count == 6 }
           && buttons("en") == ["Review…", "Open System Settings", "Check again", "What is this?", "Show in Finder", "Done", "Open Activity Monitor", "Open Console"]
           && buttons("es") == ["Revisar…", "Abrir Ajustes", "Volver a revisar", "¿Qué es esto?", "Mostrar en Finder", "Listo", "Abrir Monitor de Actividad", "Abrir Consola"],
           "button labels and wording, including the Windows guide")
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
    } == true
       && StartupText.cardAction("Show in Finder", item: extra[0], lang: "en") ==
            "Show in Finder · Zeta · ~/Library/LaunchAgents (your account) · Zeta.plist"
       && StartupText.cardAction("¿Qué es esto?", item: extra[0], lang: "es") ==
            "¿Qué es esto? · Zeta · ~/Library/LaunchAgents (tu cuenta) · Zeta.plist",
           "exact authorship copy and contextual accessible actions in both languages")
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
           && Set(keys?.keys.map { $0 } ?? []) == ["date", "configurations", "placeholders", "unreadable", "complete"]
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

do { try run() }
catch { expect("setup", false, String(describing: error)) }
print("\(passes) PASS, \(failures) FAIL")
exit(failures == 0 ? 0 : 1)
