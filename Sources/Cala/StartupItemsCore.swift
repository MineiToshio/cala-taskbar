import Foundation

enum StartupDomain: String, Codable, CaseIterable { case userAgents, allUsersAgents, daemons }
struct StartupFolder: Equatable { let domain: StartupDomain; let path: String }

enum ProgramReference: Equatable {
    case absolute(String), searchPath(String), bundleRelative(String), unusable(String)
}
enum KeepAliveRule: Equatable { case always, restartOnFailure, restartOnSuccess, restartOnCrash, restartUnlessCrash, conditional }
struct CalendarEntry: Equatable { var minute, hour, day, weekday, month: Int? }
enum LaunchTrigger: Equatable {
    case atLoad, keepAlive(KeepAliveRule), interval(seconds: Int), calendar([CalendarEntry]),
         watchPaths(count: Int), queueDirectories(count: Int), startOnMount, onDemand, launchEvents,
         unknown(key: String)
}
struct StartupJob: Equatable {
    let label: String
    let program: ProgramReference
    let arguments: [String]
    let triggers: [LaunchTrigger]
    let disabledHint: Bool
    let associatedBundleIDs: [String]
}

enum UnreadableReason: Equatable, Error { case noPermission, corrupt, notADictionary, tooLarge, notRegularFile, protectedLocation, readError(Int32) }
enum IncompleteReason: Equatable { case missingLabel, missingProgram, invalidProgramType, invalidProgramPath }
enum StartupDefinition: Equatable { case job(StartupJob), placeholder, incomplete(IncompleteReason), unreadable(UnreadableReason) }

struct InterpreterUse: Equatable {
    let name: String?
    let path: String?
    let script: String?
    let inline: Bool
    let launcher: String?
}

enum NotCheckedReason: Equatable { case protectedFolder, externalVolume }
enum TargetState: Equatable { case present, notFound, noAccess, volumeUnavailable, notChecked(NotCheckedReason), undetermined, failed(Int32) }

enum SignerKind: Equatable { case apple, appStore, developerID, otherCertificate }
struct SignerIdentity: Equatable { let kind: SignerKind; let name: String; let teamID: String? }
enum SignatureStatus: Equatable { case valid(SignerIdentity), adHoc, unsigned, invalid(Int32), notChecked, failed(Int32) }

enum AssociatedApp: Equatable { case enclosingBundle(path: String, name: String), bundleID(String), none }
enum SignerGroup: Hashable { case developer(name: String, teamID: String?), apple, unknownInAccount, unknownAuthor, invalidSignature, notVerified }
enum StartupSection: Int, CaseIterable { case configurations, targetMissing, notChecked, placeholders, unreadable }

struct StartupItem: Identifiable, Equatable {
    var id: String { plistPath }
    var showsLiveState: Bool {
        guard case .job = definition else { return false }
        return resolvedProgram != nil && target != .notFound
    }
    func displayedLiveState(_ state: StartupLiveState?) -> StartupLiveState? {
        if case .running = state { return state }
        return showsLiveState ? state ?? .unknown : nil
    }
    let plistPath: String
    let domain: StartupDomain
    let definition: StartupDefinition
    var resolvedProgram: String?
    var target: TargetState
    var interpreter: InterpreterUse?
    var scriptTarget: TargetState?
    var executableKind: StartupExecutableKind = .unreadable
    var executableID: StartupExecutableID?
    var signature: SignatureStatus
    var associatedApp: AssociatedApp
    var canReveal = false
}
struct StartupFolderIssue: Equatable { let folder: StartupFolder; let errno: Int32 }
struct StartupScanResult: Equatable {
    let date: Date; let items: [StartupItem]; let unavailableFolders: [StartupFolderIssue]
    var isComplete: Bool { unavailableFolders.isEmpty }
}
struct StartupScanSummary: Codable, Equatable {
    let date: Date
    let configurations: Int
    let placeholders: Int
    let unreadable: Int
    let complete: Bool
    var starting: Int?
    var leftovers: Int?
    var unknownAuthor: Int?
    var invalidSignature: Int?
    var notChecked: Int?
}
struct StartupGroupModel: Equatable { let group: SignerGroup?; let items: [StartupItem] }
struct StartupSectionModel: Equatable { let section: StartupSection; let groups: [StartupGroupModel] }

enum ProbeResult: Equatable { case file, directory, symlink, missing, denied(Int32), error(Int32) }
protocol StartupFileProbe { func lstat(_ path: String) -> ProbeResult; func readlink(_ path: String) -> String? }

// Boot aliases are identified from the local /Volumes directory, independently of target probes.
protocol StartupBootVolumeAliases {
    func isBootVolumeAlias(_ path: String) -> Bool
}

enum StartupRules {
    static let defaultSearchPath = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
    static let interpreterNames: Set<String> = [
        "sh", "bash", "zsh", "dash", "ksh", "csh", "tcsh", "fish",
        "python", "python2", "python3", "perl", "ruby", "node", "nodejs", "deno", "bun",
        "osascript", "php", "lua", "tclsh", "wish", "pwsh", "java", "swift"
    ]

    static func standardFolders(home: String) -> [StartupFolder] {
        [
            StartupFolder(domain: .userAgents, path: (home as NSString).appendingPathComponent("Library/LaunchAgents")),
            StartupFolder(domain: .allUsersAgents, path: "/Library/LaunchAgents"),
            StartupFolder(domain: .daemons, path: "/Library/LaunchDaemons")
        ]
    }

    static func parse(_ data: Data) -> StartupDefinition {
        guard let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) else {
            return .unreadable(.corrupt)
        }
        return definition(from: object)
    }

    static func definition(from object: Any) -> StartupDefinition {
        guard let plist = object as? [String: Any] else { return .unreadable(.notADictionary) }
        guard !plist.isEmpty else { return .placeholder }

        let arguments = plist["ProgramArguments"] as? [String]
        if plist["ProgramArguments"] != nil && arguments == nil { return .incomplete(.invalidProgramType) }
        if let bundle = plist["BundleProgram"], !(bundle is String) { return .incomplete(.invalidProgramType) }
        let program: ProgramReference
        if let value = plist["Program"] {
            guard let value = value as? String else { return .incomplete(.invalidProgramType) }
            guard usableProgramText(value) else { return .incomplete(.missingProgram) }
            guard isAbsolute(value) else { return .incomplete(.invalidProgramPath) }
            program = .absolute(value)
        } else if let first = arguments?.first {
            guard usableProgramText(first) else { return .incomplete(.missingProgram) }
            program = programReference(first)
        } else if let value = plist["BundleProgram"] as? String, usableProgramText(value) {
            program = .bundleRelative(value)
        } else {
            return .incomplete(.missingProgram)
        }
        guard let label = plist["Label"] as? String, !label.isEmpty else { return .incomplete(.missingLabel) }

        let ids = plist["AssociatedBundleIdentifiers"]
        let bundleIDs = (ids as? String).map { [$0] } ?? (ids as? [String] ?? [])
        return .job(StartupJob(label: label, program: program, arguments: Array((arguments ?? []).dropFirst()),
                               triggers: triggers(plist), disabledHint: boolean(plist["Disabled"]) == true,
                               associatedBundleIDs: bundleIDs))
    }

    private static func programReference(_ value: String) -> ProgramReference {
        if isAbsolute(value) { return .absolute(value) }
        if value.utf8.contains(47) { return .unusable(value) }
        return .searchPath(value)
    }

    private static func usableProgramText(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !value.utf8.contains(0)
    }

    static func pathComponents(_ path: String) -> [String] {
        path.utf8.split(separator: 47).map { String(decoding: $0, as: UTF8.self) }
    }

    static func isAbsolute(_ path: String) -> Bool { path.utf8.first == 47 }

    // NSNumber bridges 0/1 to Bool and integral reals to Int. The plist types still differ.
    private static func boolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, number === NSNumber(value: number.boolValue) else { return nil }
        return number.boolValue
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, boolean(number) == nil,
              !["f", "d"].contains(String(cString: number.objCType)) else { return nil }
        return number as? Int
    }

    static func triggers(_ plist: [String: Any]) -> [LaunchTrigger] {
        var result: [LaunchTrigger] = []
        var unknown: [LaunchTrigger] = []
        func append(_ key: String, _ trigger: (Any) -> [LaunchTrigger]?) {
            guard let value = plist[key] else { return }
            if let entries = trigger(value) { result.append(contentsOf: entries) }
            else { unknown.append(.unknown(key: key)) }
        }
        func flag(_ value: Any, _ trigger: LaunchTrigger) -> [LaunchTrigger]? {
            boolean(value).map { $0 ? [trigger] : [] }
        }
        append("RunAtLoad") { flag($0, .atLoad) }
        append("KeepAlive") {
            guard let rules = keepAliveTriggers($0) else { return nil }
            if !result.contains(.atLoad),
               rules.contains(.keepAlive(.restartOnFailure)) || rules.contains(.keepAlive(.restartOnSuccess)) {
                return [.atLoad] + rules
            }
            return rules
        }
        append("StartInterval") {
            guard let seconds = integer($0), seconds > 0 else { return nil }
            return [.interval(seconds: seconds)]
        }
        append("StartCalendarInterval") { calendarEntries($0).map { [.calendar($0)] } }
        append("WatchPaths") {
            guard let paths = $0 as? [String], !paths.isEmpty else { return nil }
            return [.watchPaths(count: paths.count)]
        }
        append("QueueDirectories") {
            guard let paths = $0 as? [String], !paths.isEmpty else { return nil }
            return [.queueDirectories(count: paths.count)]
        }
        append("StartOnMount") { flag($0, .startOnMount) }
        for key in ["MachServices", "Sockets"] {
            append(key) {
                guard let dictionary = $0 as? [String: Any], !dictionary.isEmpty else { return nil }
                return result.contains(.onDemand) ? [] : [.onDemand]
            }
        }
        append("LaunchEvents") {
            guard let dictionary = $0 as? [String: Any], !dictionary.isEmpty else { return nil }
            return [.launchEvents]
        }
        if let disabled = plist["Disabled"], boolean(disabled) == nil { unknown.append(.unknown(key: "Disabled")) }
        return result + unknown
    }

    private static func keepAliveTriggers(_ value: Any) -> [LaunchTrigger]? {
        if let enabled = boolean(value) { return enabled ? [.keepAlive(.always)] : [] }
        guard let rules = value as? [String: Any] else { return nil }

        var result: [LaunchTrigger] = []
        if let value = rules["SuccessfulExit"] {
            guard let enabled = boolean(value) else { return nil }
            result.append(.keepAlive(enabled ? .restartOnSuccess : .restartOnFailure))
        }
        if let value = rules["Crashed"] {
            guard let enabled = boolean(value) else { return nil }
            result.append(.keepAlive(enabled ? .restartOnCrash : .restartUnlessCrash))
        }
        var conditional = false
        for (key, value) in rules {
            switch key {
            case "SuccessfulExit", "Crashed": continue
            case "PathState", "OtherJobEnabled":
                guard let conditions = value as? [String: Any],
                      conditions.values.allSatisfy({ boolean($0) != nil }) else { return nil }
            case "NetworkState":
                guard boolean(value) != nil else { return nil }
                continue
            case "AfterInitialDemand":
                guard boolean(value) != nil else { return nil }
            default: return nil
            }
            conditional = true
        }
        if conditional { result.append(.keepAlive(.conditional)) }
        return result
    }

    static func calendarEntries(_ value: Any) -> [CalendarEntry]? {
        let dictionaries: [[String: Any]]
        if let dictionary = value as? [String: Any] { dictionaries = [dictionary] }
        else if let array = value as? [[String: Any]], !array.isEmpty { dictionaries = array }
        else { return nil }

        let fields: [(String, ClosedRange<Int>, WritableKeyPath<CalendarEntry, Int?>)] = [
            ("Minute", 0...59, \.minute), ("Hour", 0...23, \.hour), ("Day", 1...31, \.day),
            ("Weekday", 0...7, \.weekday), ("Month", 1...12, \.month)
        ]
        var entries: [CalendarEntry] = []
        for dictionary in dictionaries {
            var entry = CalendarEntry()
            for (key, range, property) in fields {
                guard let value = dictionary[key] else { continue }
                guard let number = integer(value), range.contains(number) else { return nil }
                entry[keyPath: property] = number
            }
            guard dictionary.count == fields.filter({ dictionary[$0.0] != nil }).count else { return nil }
            entries.append(entry)
        }
        return entries
    }

    static func interpreter(program: String, arguments: [String]) -> InterpreterUse? {
        var path = program
        var args = arguments[...]
        let launcher = pathComponents(program).last == "env" ? program : nil
        if let launcher {
            let unknown = InterpreterUse(name: nil, path: nil, script: nil, inline: false, launcher: launcher)
            guard let command = envCommand(&args) else { return unknown }
            path = command
        }
        guard let name = pathComponents(path).last else { return nil }
        let runtime = name.replacingOccurrences(of: #"^(python|perl|ruby|php|node|lua|tclsh)[0-9.]*$"#,
                                                with: "$1", options: .regularExpression)
        guard interpreterNames.contains(runtime) else {
            return launcher.map { InterpreterUse(name: nil, path: nil, script: nil, inline: false, launcher: $0) }
        }
        let invocation = scriptInvocation(runtime, args: args)
        let script = invocation.script.flatMap { candidate in
            candidate == "-" || candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                candidate.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) ? nil : candidate
        }
        return InterpreterUse(name: name, path: path, script: script, inline: invocation.inline, launcher: launcher)
    }

    private static func envCommand(_ args: inout ArraySlice<String>) -> String? {
        var options = true
        while let arg = args.popFirst() {
            if options {
                switch arg {
                case "--": options = false; continue
                case "-", "-i": continue
                case "-u", "-P":
                    guard args.popFirst() != nil else { return nil }
                    continue
                default:
                    if arg.hasPrefix("-") { return nil }
                }
            }
            if arg.range(of: #"^[^=/]+="#, options: .regularExpression) != nil { options = false; continue }
            return arg
        }
        return nil
    }

    private struct ShellOptions {
        var flags: String
        var valueOptions = ""
        var longFlags: Set<String> = []
        var longValues: Set<String> = []
        var inlineFlags = "c"
        var longInline: Set<String> = []
        var inlinePreludeFlag: Character?
        var longInlinePrelude: Set<String> = []
        var stdinFlag: Character? = "s"
        var acceptsPlus = false

        enum Effect { case proceed, inline, inlinePrelude, ambiguous }

        func consume(_ argument: String, from args: inout ArraySlice<String>) -> Effect {
            if argument.hasPrefix("--") {
                let option = argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let name = String(option[0])
                if longInline.contains(name) { return .inline }
                if longInlinePrelude.contains(name) {
                    return option.count == 2 || args.popFirst() != nil ? .inlinePrelude : .inline
                }
                if longFlags.contains(name), option.count == 1 { return .proceed }
                if longValues.contains(name) {
                    return option.count == 2 || args.popFirst() != nil ? .proceed : .ambiguous
                }
                return .ambiguous
            }

            let minus = argument.hasPrefix("-")
            guard minus || acceptsPlus, argument.count > 1 else { return .ambiguous }
            let group = argument.dropFirst()
            for index in group.indices {
                let flag = group[index]
                if minus, inlineFlags.contains(flag) { return .inline }
                if minus, flag == inlinePreludeFlag {
                    return group.index(after: index) != group.endIndex || args.popFirst() != nil ? .inlinePrelude : .inline
                }
                if minus, flag == stdinFlag { return .ambiguous }
                if valueOptions.contains(flag) {
                    return group.index(after: index) != group.endIndex || args.popFirst() != nil ? .proceed : .ambiguous
                }
                if !flags.contains(flag) { return .ambiguous }
            }
            return .proceed
        }
    }

    private static let shellOptions: [String: ShellOptions] = [
        "bash": ShellOptions(flags: "aefhiklmnptuvxBCEHPT", valueOptions: "oO",
                             longFlags: ["--login", "--noprofile", "--norc", "--posix"],
                             longValues: ["--rcfile", "--init-file"], acceptsPlus: true),
        "sh": ShellOptions(flags: "aefhilmnptuvx", valueOptions: "o", acceptsPlus: true),
        "dash": ShellOptions(flags: "aefilmnuvx", valueOptions: "o", acceptsPlus: true),
        "ksh": ShellOptions(flags: "aefhiklmnprtuvxBC", valueOptions: "o", acceptsPlus: true),
        "zsh": ShellOptions(flags: "defiklnrtuvx", valueOptions: "o", longFlags: ["--login"], acceptsPlus: true),
        "csh": ShellOptions(flags: "efinVvXx"),
        "tcsh": ShellOptions(flags: "efinVvXx"),
        "fish": ShellOptions(flags: "ilNnP", valueOptions: "dopf",
                             longFlags: ["--interactive", "--login", "--no-config", "--no-execute", "--private"],
                             longValues: ["--debug", "--debug-output", "--profile", "--profile-startup", "--features"],
                             longInline: ["--command"], inlinePreludeFlag: "C",
                             longInlinePrelude: ["--init-command", "--init-cmd"], stdinFlag: nil)
    ]

    private static func scriptInvocation(_ runtime: String, args: ArraySlice<String>) -> (script: String?, inline: Bool) {
        var args = args
        var inlinePrelude = false
        while let arg = args.popFirst() {
            if arg == "-" { return (nil, inlinePrelude) }
            if arg == "--", runtime != "java" { return (args.first, inlinePrelude) }
            if !arg.hasPrefix("-"), !arg.hasPrefix("+"), runtime != "java" { return (arg, inlinePrelude) }

            if let shell = shellOptions[runtime] {
                switch shell.consume(arg, from: &args) {
                case .proceed: continue
                case .inline: return (nil, true)
                case .inlinePrelude: inlinePrelude = true; continue
                case .ambiguous: return (nil, inlinePrelude)
                }
            }

            switch runtime {
            case "python":
                if arg.hasPrefix("-c") || arg.hasPrefix("-m") { return (nil, true) }
                if arg == "-W" || arg == "-X" {
                    guard args.popFirst() != nil else { return (nil, false) }
                    continue
                }
                if arg.hasPrefix("-W") || arg.hasPrefix("-X") { continue }
                if arg.dropFirst().allSatisfy({ "bBdEiIOPqRsSuvx".contains($0) }) { continue }
            case "osascript":
                if arg == "-e" { return (nil, true) }
                if arg == "-l" || arg == "-s" {
                    guard args.popFirst() != nil else { return (nil, false) }
                    continue
                }
            case "perl", "ruby", "lua":
                if runtime == "ruby", ["-w", "--verbose", "--debug"].contains(arg) { continue }
                if arg.hasPrefix("-e") || (runtime == "perl" && arg.hasPrefix("-E")) { return (nil, true) }
                if arg == "-I" || (runtime == "lua" && arg == "-l") {
                    guard args.popFirst() != nil else { return (nil, false) }
                    continue
                }
            case "node", "nodejs":
                if ["--no-warnings", "--trace-warnings"].contains(arg) { continue }
                if ["-e", "--eval", "-p", "--print"].contains(arg) || arg.hasPrefix("--eval=") || arg.hasPrefix("--print=") {
                    return (nil, true)
                }
                if ["-r", "--require", "--import", "--loader"].contains(arg) {
                    guard args.popFirst() != nil else { return (nil, false) }
                    continue
                }
            case "java":
                if arg == "-jar" { return (args.first, false) }
                if ["-cp", "-classpath", "--class-path", "-p", "--module-path"].contains(arg) {
                    guard args.popFirst() != nil else { return (nil, false) }
                    continue
                }
                if arg.hasPrefix("-D") || arg.hasPrefix("-X") { continue }
            case "php":
                if arg == "-r" { return (nil, true) }
                if arg == "-f" { return (args.first, false) }
            case "swift":
                if arg == "-e" { return (nil, true) }
            case "pwsh":
                switch arg.lowercased() {
                case "-command", "-encodedcommand", "-c": return (nil, true)
                case "-file", "-f": return (args.first, false)
                default: break
                }
            default: break
            }
            // An unknown option may take an operand or change how input is interpreted.
            return (nil, false)
        }
        return (nil, inlinePrelude)
    }

    static func normalize(_ path: String) -> String {
        let absolute = isAbsolute(path)
        var components: [String] = []
        for component in pathComponents(path) {
            switch component {
            case ".": continue
            case "..":
                if let last = components.last, last != ".." { components.removeLast() }
                else if !absolute { components.append(component) }
            default: components.append(component)
            }
        }
        if absolute, components.prefix(3).map({ $0.lowercased() }) == ["system", "volumes", "data"] {
            components.removeFirst(3)
        }
        if components.isEmpty { return absolute ? "/" : "." }
        return (absolute ? "/" : "") + components.joined(separator: "/")
    }

    private static let protectedHomeFolders: Set<String> = ["desktop", "documents", "downloads", "pictures", "movies", "music"]
    private static let protectedLibraryFolders: Set<String> = [
        "mobile documents", "cloudstorage", "containers", "group containers", "mail", "messages", "safari",
        "calendars", "reminders", "cookies", "homekit", "identityservices", "suggestions",
        "application support/addressbook", "application support/com.apple.tcc", "application support/callhistorydb",
        "metadata/corespotlight"
    ]

    static func protection(of path: String, mountedVolumes: Set<String>, protectedHomes: [String] = []) -> TargetState? {
        PathProtection(mounts: mountedVolumes, homes: protectedHomes).state(of: path)
    }

    private struct PathProtection {
        let mounts: [[String]]
        let homes: [[String]]

        init(mounts: Set<String>, homes: [String]) {
            self.mounts = mounts.map { StartupRules.pathComponents(StartupRules.normalize($0).lowercased()) }
            self.homes = homes.map { StartupRules.pathComponents(StartupRules.normalize($0).lowercased()) }
        }

        func state(of path: String) -> TargetState? {
            state(ofCanonical: StartupRules.pathComponents(StartupRules.normalize(path).lowercased())[...])
        }

        // The traversal supplies lowercase components of the resolved prefix.
        func state(of components: [String]) -> TargetState? {
            let parts = components.starts(with: ["system", "volumes", "data"])
                ? components.dropFirst(3) : components[...]
            return state(ofCanonical: parts)
        }

        private func state(ofCanonical parts: ArraySlice<String>) -> TargetState? {
            if mounts.contains(where: { parts.starts(with: $0) }) { return .notChecked(.externalVolume) }
            guard let root = parts.first else { return nil }
            if root == "net" || root == "network" { return .notChecked(.externalVolume) }
            if root == "volumes", parts.count >= 2 { return .volumeUnavailable }
            if root == "users", protectedSuffix(parts.dropFirst(2)) { return .notChecked(.protectedFolder) }
            if homes.contains(where: { parts.starts(with: $0) && protectedSuffix(parts.dropFirst($0.count)) }) {
                return .notChecked(.protectedFolder)
            }
            return nil
        }

        private func protectedSuffix(_ suffix: ArraySlice<String>) -> Bool {
            guard let top = suffix.first else { return false }
            if StartupRules.protectedHomeFolders.contains(top) { return true }
            guard top == "library" else { return false }
            let library = suffix.dropFirst()
            return StartupRules.protectedLibraryFolders.contains(library.prefix(1).joined(separator: "/"))
                || StartupRules.protectedLibraryFolders.contains(library.prefix(2).joined(separator: "/"))
        }
    }

    static func resolve(_ path: String, mountedVolumes: Set<String>, fs: StartupFileProbe,
                        maxHops: Int = 16) -> (state: TargetState, resolved: String?) {
        resolve(path, mountedVolumes: mountedVolumes, fs: fs, maxHops: maxHops, protectedHomes: [])
    }

    private static let pathByteLimit = 1023 // Darwin MAXPATHLEN excluding its terminating NUL.

    static func resolve(_ path: String, mountedVolumes: Set<String>, fs: StartupFileProbe, maxHops: Int = 16,
                        protectedHomes: [String]) -> (state: TargetState, resolved: String?) {
        guard isAbsolute(path), path.utf8.count <= pathByteLimit, !path.utf8.contains(0) else {
            return (.undetermined, nil)
        }
        let protection = PathProtection(mounts: mountedVolumes, homes: protectedHomes)
        func components(_ path: String) -> [String] {
            let parts = pathComponents(path)
            let requiresDirectory = path.utf8.last == 47 || parts.last == "."
            return parts.filter { $0 != "." } + (requiresDirectory ? ["."] : [])
        }

        var pending = components(path)[...]
        var prefix: [UInt8] = []
        var parents: [String] = []
        var componentLengths: [Int] = []
        var hops = 0
        var needsPreflight = true

        func popParent() {
            if let length = componentLengths.popLast() {
                prefix.removeLast(length)
                parents.removeLast()
            }
        }

        func followBootAlias(named name: String) -> Bool {
            guard hops < maxHops, protection.state(of: ["volumes"]) == nil,
                  protection.state(of: ["volumes", name.lowercased()]) == .volumeUnavailable,
                  let volumes = fs as? StartupBootVolumeAliases,
                  volumes.isBootVolumeAlias("/Volumes/" + name) else { return false }
            hops += 1
            return true
        }

        while true {
            // Lexical preflight rejects protected paths even before probing their ancestors.
            // Only a new link destination requires checking the unconsumed suffix again.
            if needsPreflight {
                let remaining = String(decoding: prefix, as: UTF8.self) + "/" + pending.joined(separator: "/")
                guard remaining.utf8.count <= pathByteLimit else { return (.undetermined, nil) }
                if let state = protection.state(of: remaining) {
                    // An alias is eligible only under the actual local /Volumes directory.
                    guard state == .volumeUnavailable, parents.isEmpty, pending.count >= 2,
                          pending[pending.startIndex].lowercased() == "volumes",
                          followBootAlias(named: pending[pending.startIndex + 1]) else { return (state, nil) }
                    pending = pending.dropFirst(2)
                    continue
                }
                needsPreflight = false
            }

            guard let component = pending.popFirst() else {
                return (.present, prefix.isEmpty ? "/" : String(decoding: prefix, as: UTF8.self))
            }
            if component == "." { continue }
            if component == ".." { popParent(); continue }

            prefix.append(47)
            prefix.append(contentsOf: component.utf8)
            parents.append(component.lowercased())
            componentLengths.append(component.utf8.count + 1)
            if let state = protection.state(of: parents) {
                // Lexical ".." may have hidden this mount during the preflight.
                guard state == .volumeUnavailable, parents.count == 2, parents.first == "volumes",
                      followBootAlias(named: component) else { return (state, nil) }
                popParent()
                popParent()
                needsPreflight = true
                continue
            }
            let current = String(decoding: prefix, as: UTF8.self)
            switch fs.lstat(current) {
            case .file: return pending.isEmpty ? (.present, current) : (.notFound, nil)
            case .directory: break
            case .missing: return (.notFound, nil)
            case .denied: return (.noAccess, nil)
            case .error(let code): return (code == EACCES || code == EPERM ? .noAccess : .failed(code), nil)
            case .symlink:
                guard hops < maxHops, let link = fs.readlink(current), !link.isEmpty,
                      link.utf8.count <= pathByteLimit, !link.utf8.contains(0) else { return (.undetermined, nil) }
                popParent()
                let absolute = isAbsolute(link)
                if absolute {
                    parents.removeAll()
                    componentLengths.removeAll()
                    prefix.removeAll()
                }
                let target = absolute ? link : String(decoding: prefix, as: UTF8.self) + "/" + link
                if let state = protection.state(of: target), state != .volumeUnavailable { return (state, nil) }
                pending = (components(link) + pending)[...]
                hops += 1
                needsPreflight = true
            }
        }
    }

    static func resolveProgram(_ ref: ProgramReference, mountedVolumes: Set<String>,
                               fs: StartupFileProbe) -> (state: TargetState, resolved: String?) {
        resolveProgram(ref, mountedVolumes: mountedVolumes, fs: fs, protectedHomes: [])
    }

    static func resolveProgram(_ ref: ProgramReference, mountedVolumes: Set<String>, fs: StartupFileProbe,
                               protectedHomes: [String]) -> (state: TargetState, resolved: String?) {
        switch ref {
        case .absolute(let path):
            return resolve(path, mountedVolumes: mountedVolumes, fs: fs, protectedHomes: protectedHomes)
        case .searchPath(let name):
            guard !name.isEmpty, !name.utf8.contains(47), name != ".", name != ".." else { return (.undetermined, nil) }
            for folder in defaultSearchPath {
                let result = resolve(folder + "/" + name, mountedVolumes: mountedVolumes, fs: fs, protectedHomes: protectedHomes)
                if result.state != .notFound { return result }
            }
            return (.undetermined, nil)
        case .bundleRelative, .unusable: return (.undetermined, nil)
        }
    }

    static func associatedApp(programPath: String?, bundleIDs: [String]) -> AssociatedApp {
        if let path = programPath, isAbsolute(path) {
            let parts = pathComponents(path)
            if let index = parts.firstIndex(where: { $0.lowercased().hasSuffix(".app") }) {
                return .enclosingBundle(path: "/" + parts[...index].joined(separator: "/"), name: String(parts[index]))
            }
        }
        return bundleIDs.first.map(AssociatedApp.bundleID) ?? .none
    }

    static func signerName(leafSummary: String?, teamID: String?, kind: SignerKind) -> String {
        if kind == .apple { return "Apple" }
        var name = (leafSummary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixes = ["Developer ID Application: ", "Apple Development: ", "Apple Distribution: ",
                        "3rd Party Mac Developer Application: ", "Mac Developer: "]
        if let prefix = prefixes.first(where: { name.hasPrefix($0) }) { name.removeFirst(prefix.count) }
        if prefixes.contains(where: { $0.dropLast() == name }) { name = "" }
        name = name.replacingOccurrences(of: #" ?\([A-Z0-9]{10}\)$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { return name }
        return teamID.flatMap { $0.isEmpty ? nil : $0 } ?? "?"
    }

    static func shouldCheckSignature(_ item: StartupItem) -> Bool {
        guard case .job = item.definition else { return false }
        return item.target == .present
    }

    static func group(for item: StartupItem) -> SignerGroup {
        let unknown: SignerGroup = item.domain == .userAgents ? .unknownInAccount : .unknownAuthor
        if item.interpreter != nil { return unknown }
        switch item.signature {
        case .valid(let signer):
            return signer.kind == .apple ? .apple : .developer(name: signer.name, teamID: signer.teamID)
        case .adHoc, .unsigned: return unknown
        case .invalid: return .invalidSignature
        case .notChecked, .failed: return .notVerified
        }
    }

    static func section(for item: StartupItem) -> StartupSection {
        switch item.definition {
        case .job:
            switch item.target {
            case .present: return .configurations
            case .notFound: return .targetMissing
            default: return .notChecked
            }
        case .placeholder, .incomplete: return .placeholders
        case .unreadable: return .unreadable
        }
    }

    static func sections(_ items: [StartupItem]) -> [StartupSectionModel] {
        let bySection = Dictionary(grouping: items, by: section(for:))
        return StartupSection.allCases.compactMap { section in
            guard let items = bySection[section] else { return nil }
            let groups: [StartupGroupModel]
            if section == .configurations {
                let bySigner = Dictionary(grouping: items, by: group(for:))
                groups = bySigner.keys.sorted(by: precedes).map {
                    StartupGroupModel(group: $0, items: sortedItems(bySigner[$0, default: []]))
                }
            } else {
                groups = [StartupGroupModel(group: nil, items: sortedItems(items))]
            }
            return StartupSectionModel(section: section, groups: groups)
        }
    }

    private static func sortedItems(_ items: [StartupItem]) -> [StartupItem] {
        items.sorted {
            let order = StartupText.label(of: $0).localizedCaseInsensitiveCompare(StartupText.label(of: $1))
            return order == .orderedSame ? $0.plistPath < $1.plistPath : order == .orderedAscending
        }
    }

    private static func precedes(_ lhs: SignerGroup, _ rhs: SignerGroup) -> Bool {
        func rank(_ group: SignerGroup) -> Int {
            switch group {
            case .developer: return 0
            case .apple: return 1
            case .unknownInAccount: return 2
            case .unknownAuthor: return 3
            case .invalidSignature: return 4
            case .notVerified: return 5
            }
        }
        if case .developer(let first, let firstTeam) = lhs, case .developer(let second, let secondTeam) = rhs {
            let order = first.localizedCaseInsensitiveCompare(second)
            if order != .orderedSame { return order == .orderedAscending }
            if first != second { return first < second }
            return (firstTeam ?? "") < (secondTeam ?? "")
        }
        return rank(lhs) < rank(rhs)
    }

    static func summary(_ result: StartupScanResult) -> StartupScanSummary {
        let counts = StartupCounts(result.items)
        return StartupScanSummary(date: result.date, configurations: counts.starting + counts.leftovers,
                                  placeholders: counts.emptyFiles, unreadable: counts.unreadable, complete: result.isComplete,
                                  starting: counts.starting, leftovers: counts.leftovers, unknownAuthor: counts.unknownAuthor,
                                  invalidSignature: counts.invalidSignature, notChecked: counts.notChecked)
    }

    static func encodeSummary(_ s: StartupScanSummary) -> Data {
        (try? JSONEncoder().encode(s)) ?? Data()
    }

    static func decodeSummary(_ d: Data) -> StartupScanSummary? {
        try? JSONDecoder().decode(StartupScanSummary.self, from: d)
    }
}

extension StartupRules {
    static func iconBundlePath(_ path: String, mountedVolumes: Set<String>, fs: StartupFileProbe, home: String) -> String? {
        guard protection(of: path, mountedVolumes: mountedVolumes) == nil else { return nil }
        let result = resolve(path, mountedVolumes: mountedVolumes, fs: fs, protectedHomes: [home])
        guard result.state == .present, let path = result.resolved, path.lowercased().hasSuffix(".app") else { return nil }
        return path
    }
}

enum StartupGroupKey: Hashable {
    case app(String), developer(name: String, teamID: String?), apple, notVerified
    case unknownInAccount, unknownAuthor, invalidSignature

    init(item: StartupItem) {
        switch StartupRules.group(for: item) {
        case .developer(let name, let teamID):
            self = Self.appKey(item.associatedApp) ?? .developer(name: name, teamID: teamID)
        case .apple: self = Self.appKey(item.associatedApp) ?? .apple
        case .unknownInAccount: self = .unknownInAccount
        case .unknownAuthor: self = .unknownAuthor
        case .invalidSignature: self = .invalidSignature
        case .notVerified: self = .notVerified
        }
    }

    private static func appKey(_ app: AssociatedApp) -> Self? {
        switch app {
        case .enclosingBundle(let path, _): return .app(path)
        case .bundleID(let id): return .app(id)
        case .none: return nil
        }
    }

    var rank: Int {
        switch self {
        case .app, .developer: return 0
        case .apple: return 1
        case .notVerified: return 2
        case .unknownInAccount: return 3
        case .unknownAuthor: return 4
        case .invalidSignature: return 5
        }
    }

    var attention: Bool { rank >= 3 }
}

struct StartupCounts: Equatable {
    var starting = 0
    var leftovers = 0
    var emptyFiles = 0
    var unreadable = 0
    var unknownAuthor = 0
    var invalidSignature = 0
    var notChecked = 0

    init(_ items: [StartupItem]) {
        for item in items {
            switch StartupRules.section(for: item) {
            case .targetMissing: leftovers += 1
            case .placeholders: emptyFiles += 1
            case .unreadable: unreadable += 1
            case .configurations, .notChecked:
                starting += 1
                switch StartupRules.group(for: item) {
                case .unknownAuthor, .unknownInAccount: unknownAuthor += 1
                case .invalidSignature: invalidSignature += 1
                case .notVerified: notChecked += 1
                case .apple, .developer: break
                }
            }
        }
    }
}

struct StartupGroup: Identifiable {
    var id: StartupGroupKey { key }
    let key: StartupGroupKey
    let title: String
    let subtitle: String
    let items: [StartupItem]
    var attention: Bool { key.attention }
}

struct StartupPresentation {
    let groups: [StartupGroup]
    let leftovers: [StartupItem]
    let emptyFiles: [StartupItem]
    let unreadable: [StartupItem]
    let counts: StartupCounts

    init(_ result: StartupScanResult, appNames: [String: String] = [:], appKeys: [String: String] = [:],
         lang: String? = appLanguage) {
        let items = result.items.map { (item: $0, name: StartupText.displayName(of: $0, lang: lang)) }.sorted {
            let order = $0.name.localizedCaseInsensitiveCompare($1.name)
            return order == .orderedSame ? $0.item.id < $1.item.id : order == .orderedAscending
        }.map(\.item)
        let bySection = Dictionary(grouping: items, by: StartupRules.section(for:))
        leftovers = bySection[.targetMissing, default: []]
        emptyFiles = bySection[.placeholders, default: []]
        unreadable = bySection[.unreadable, default: []]
        counts = StartupCounts(items)
        let jobs = items.filter { item in
            let section = StartupRules.section(for: item)
            return section == .configurations || section == .notChecked
        }
        groups = Dictionary(grouping: jobs) { item in
            let key = StartupGroupKey(item: item)
            if case .app(let id) = key, let path = appKeys[id] { return StartupGroupKey.app(path) }
            return key
        }.compactMap { key, items in
            guard let copy = StartupText.group(key, items: items, appNames: appNames, lang: lang) else { return nil }
            return StartupGroup(key: key, title: copy.title, subtitle: copy.subtitle, items: items)
        }.sorted {
            if $0.key.rank != $1.key.rank { return $0.key.rank < $1.key.rank }
            let order = $0.title.localizedCaseInsensitiveCompare($1.title)
            return order == .orderedSame ? $0.items[0].id < $1.items[0].id : order == .orderedAscending
        }
    }
}

struct StartupRowText: Equatable {
    let title: String
    let count: String
    let stale: String?
}

enum StartupText {
    private static func localized(_ en: String, _ es: String, _ lang: String?) -> String {
        calendarText(en, es, preferredLanguage: lang)
    }

    static func rowTitle(lang: String? = appLanguage) -> String {
        localized("Programs that start on their own", "Programas que arrancan solos", lang)
    }

    static func rowHint(lang: String? = appLanguage) -> String {
        localized("Opens the list. It only shows information.", "Abre la lista. Solo muestra información.", lang)
    }

    static func headerSubtitle(lang: String? = appLanguage) -> String {
        localized("Startup depends on each program and your settings. Cala changes nothing.",
                  "El inicio depende de cada programa y de tus ajustes. Cala no cambia nada.", lang)
    }

    static func whatCalaChecks(lang: String? = appLanguage) -> String {
        localized("What Cala checks", "Qué revisa Cala", lang)
    }

    static func whatCalaChecksBody(lang: String? = appLanguage) -> String {
        localized("Cala reads startup instructions in three folders. While this window is visible, it checks which programs your session started and looks for others by file location. Some programs can't be identified or measured. System Settings lists more login and background items, including items inside apps.",
                  "Cala lee instrucciones de inicio en tres carpetas. Mientras esta ventana está visible, comprueba qué programas arrancó tu sesión y busca los demás por la ubicación de sus archivos. Algunos no se pueden identificar o medir. En Ajustes del Sistema hay más ítems de inicio y en segundo plano, incluidos los que van dentro de las apps.", lang)
    }

    static func liveStatus(_ state: StartupLiveState, lang: String? = appLanguage) -> String {
        switch state {
        case .running: return localized("Running", "Corriendo", lang)
        case .notRunning: return localized("Not running", "No está corriendo", lang)
        case .unknown: return localized("Status unknown", "Estado desconocido", lang)
        }
    }

    static func liveDetails(_ state: StartupLiveState, lang: String? = appLanguage) -> String {
        var parts = [liveStatus(state, lang: lang)]
        if case .running(let memory, let cpu, _, let complete, let cpuComplete) = state {
            if let memory { parts.append(liveMemory(memory, lang: lang)) }
            if let cpu { parts.append(liveCPU(cpu, lang: lang)) }
            if !complete || (!cpuComplete && memory != nil) {
                parts.append(localized("Partial reading", "Medición parcial", lang))
            }
        }
        return parts.joined(separator: " · ")
    }

    static func liveMemory(_ bytes: UInt64, lang: String? = appLanguage) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .memory
        formatter.allowsNonnumericFormatting = false
        let count = Int64(clamping: bytes)
        let digits = NumberFormatter()
        digits.numberStyle = .decimal
        let largerUnits: [(UInt64, ByteCountFormatter.Units)] = [
            (1 << 60, .useEB), (1 << 50, .usePB), (1 << 40, .useTB), (1 << 30, .useGB)
        ]
        let value: NSNumber?
        let original: String
        if let (unitBytes, unit) = largerUnits.first(where: { bytes >= $0.0 }) {
            formatter.allowedUnits = unit
            value = NSNumber(value: Double(bytes) / Double(unitBytes))
            original = value?.stringValue ?? ""
            digits.minimumFractionDigits = 1
            digits.maximumFractionDigits = 1
        } else {
            formatter.includesUnit = false
            original = formatter.string(fromByteCount: count)
            value = digits.number(from: original)
        }
        digits.locale = Locale(identifier: localized("en", "es", lang))
        formatter.includesCount = false
        formatter.includesUnit = true
        return (value.flatMap { digits.string(from: $0) } ?? original) + " " + formatter.string(fromByteCount: count)
    }

    static func liveCPU(_ percent: Double, lang: String? = appLanguage) -> String {
        let number = percent < 1 ? "<1" : percent.rounded().formatted(.number.locale(Locale(identifier: localized("en", "es", lang))))
        return number + localized("%", " %", lang)
    }

    static func liveSummary(_ states: [StartupLiveState], complete: Bool, lang: String? = appLanguage) -> String? {
        guard !states.isEmpty else { return nil }
        var running = 0
        var measured = 0
        var bytes: UInt64 = 0
        var partialReadings = false
        for case .running(let memory, _, _, let covered, _) in states {
            running += 1
            partialReadings = partialReadings || !covered
            if let memory {
                measured += 1
                bytes += memory
            }
        }
        let unknown = !complete || states.contains(.unknown)
        if running == 0 {
            return unknown
                ? localized("Cala couldn't confirm which programs are running.", "Cala no pudo confirmar qué programas están corriendo.", lang)
                : localized("No programs are running right now.", "Ahora mismo no hay ninguno corriendo.", lang)
        }
        let start = running == 1
            ? localized("1 is running", "1 está corriendo", lang)
            : localized("\(running) are running", "\(running) están corriendo", lang)
        if partialReadings {
            return start + localized(". Process readings are incomplete.", ". Las mediciones de los procesos están incompletas.", lang)
        }
        if measured == 0 {
            return start + (running == 1
                ? localized(". macOS doesn't let Cala measure it.", ". macOS no deja a Cala medirlo.", lang)
                : localized(". macOS doesn't let Cala measure them.", ". macOS no deja a Cala medirlos.", lang))
        }
        let memory = liveMemory(bytes, lang: lang)
        if measured == running {
            return start + (running == 1
                ? localized(" and uses \(memory).", " y usa \(memory).", lang)
                : localized(" and use \(memory).", " y usan \(memory).", lang))
        }
        let subtotal = measured == 1
            ? localized("1 of them uses \(memory)", "1 usa \(memory)", lang)
            : localized("\(measured) of them use \(memory)", "\(measured) usan \(memory)", lang)
        let missing = running - measured
        let denied = missing == 1
            ? localized("macOS doesn't let Cala measure the other one.", "macOS no deja medir el otro.", lang)
            : localized("macOS doesn't let Cala measure the other \(missing).", "macOS no deja medir los otros \(missing).", lang)
        return start + ". " + subtotal + "; " + denied
    }

    static func liveNow() -> String { localized("Now", "Ahora", appLanguage) }
    static func liveMemoryLabel() -> String { localized("Memory", "Memoria", appLanguage) }
    static func liveCPULabel() -> String { localized("CPU", "CPU", appLanguage) }
    static func liveProcessCount(_ count: Int, lang: String? = appLanguage) -> String {
        localized("Uses \(count) processes", "Usa \(count) procesos", lang)
    }
    static func liveUnavailable() -> String { localized("Unavailable", "No disponible", appLanguage) }
    static func liveNote(_ state: StartupLiveState, lang: String? = appLanguage) -> String? {
        switch state {
        case .running(_, _, _, false, _):
            return localized("Cala couldn’t measure all of this program’s processes.",
                             "Cala no pudo medir todos los procesos de este programa.", lang)
        case .running(nil, nil, _, _, _):
            return localized("macOS doesn't let Cala measure this program.", "macOS no deja a Cala medir este programa.", lang)
        case .running(_, _, _, true, false):
            return localized("Cala couldn’t measure all of this program’s CPU use.",
                             "Cala no pudo medir todo el uso de CPU de este programa.", lang)
        case .running: return nil
        case .notRunning:
            return localized("It uses no CPU or memory while it isn't running.",
                             "Mientras no está corriendo no gasta CPU ni memoria.", lang)
        case .unknown:
            return localized("Cala couldn't check whether it's running.", "Cala no pudo comprobar si está corriendo.", lang)
        }
    }

    static func checkAgain(lang: String? = appLanguage) -> String {
        localized("Check again", "Volver a revisar", lang)
    }

    static func checking(lang: String? = appLanguage) -> String {
        localized("Checking", "Revisando", lang)
    }

    static func openLoginItems(lang: String? = appLanguage) -> String {
        localized("Open Login Items", "Abrir Ítems de inicio", lang)
    }

    static func firstScan(lang: String? = appLanguage) -> String {
        localized("Looking for programs that start on their own", "Buscando programas que arrancan solos", lang)
    }

    static func reviewTitle(lang: String? = appLanguage) -> String {
        localized("Startup review", "Revisión de arranque", lang)
    }

    static func emptyTitle(complete: Bool, lang: String? = appLanguage) -> String {
        complete
            ? localized("Cala found no programs in the folders it checked", "Cala no encontró programas en las carpetas revisadas", lang)
            : localized("Cala found no programs in the folders it could read", "Cala no encontró programas en las carpetas que pudo leer", lang)
    }

    static func emptyBody(lang: String? = appLanguage) -> String {
        localized("System Settings may list other login items.", "En Ajustes del Sistema puede haber otros ítems de inicio.", lang)
    }

    static func allFailedTitle(lang: String? = appLanguage) -> String {
        localized("Couldn't check", "No se pudo revisar", lang)
    }

    static func allFailedBody(lang: String? = appLanguage) -> String {
        localized("Cala couldn't read any of the three folders.", "Cala no pudo leer ninguna de las tres carpetas.", lang)
    }

    static func inspectorEmptyTitle(lang: String? = appLanguage) -> String {
        localized("Choose a program", "Elige un programa", lang)
    }

    static func inspectorEmptyBody(lang: String? = appLanguage) -> String {
        localized("See how it can start and what Cala knows about its author.",
                  "Consulta cómo puede arrancar y qué sabe Cala de su autor.", lang)
    }

    static func inspectorGone(lang: String? = appLanguage) -> String {
        localized("It's no longer in the list.", "Ya no está en la lista.", lang)
    }

    static func leftoversTitle(lang: String? = appLanguage) -> String {
        localized("Leftover files", "Restos de programas", lang)
    }

    static func leftoversNote(lang: String? = appLanguage) -> String {
        localized("These files point to programs Cala couldn't find on disk. You don't need to do anything.",
                  "Estos archivos apuntan a programas que Cala no encontró en el disco. No hace falta hacer nada.", lang)
    }

    static func otherFilesNote(lang: String? = appLanguage) -> String {
        localized("Files that are empty, incomplete or couldn't be read.",
                  "Archivos vacíos, incompletos o que Cala no pudo leer.", lang)
    }

    static func emptyFilesNote(lang: String? = appLanguage) -> String {
        localized("They start nothing. Some apps leave them so an old version doesn't come back.", "No arrancan nada. Algunas apps los dejan para que no vuelva una versión antigua.", lang)
    }

    static func unreadableNote(_ count: Int, lang: String? = appLanguage) -> String {
        count == 1
            ? localized("Cala couldn't read this file and can't tell what program it could open.",
                        "Cala no pudo leer este archivo y desconoce qué programa podría abrir.", lang)
            : localized("Cala couldn't read these files and can't tell what programs they could open.",
                        "Cala no pudo leer estos archivos y desconoce qué programas podrían abrir.", lang)
    }

    static func badgeMaybeOff(lang: String? = appLanguage) -> String {
        localized("May be disabled", "Puede estar desactivado", lang)
    }

    static func badgeScript(lang: String? = appLanguage) -> String {
        localized("Script", "Script", lang)
    }

    static func badgeDiskOff(lang: String? = appLanguage) -> String {
        localized("Disk not connected", "Disco no conectado", lang)
    }

    static func badgeNotChecked(lang: String? = appLanguage) -> String {
        localized("Not checked", "Sin comprobar", lang)
    }

    static func scriptExplanation(hasFile: Bool, lang: String? = appLanguage) -> String {
        hasFile
            ? localized("A script is a file with instructions for the interpreter.",
                        "Un script es un archivo de instrucciones para el intérprete.", lang)
            : localized("An interpreter can run instructions directly or read them from a script.",
                        "Un intérprete puede ejecutar instrucciones directamente o leerlas de un script.", lang)
    }

    static func whenLabel(lang: String? = appLanguage) -> String {
        localized("When it can start", "Cuándo puede arrancar", lang)
    }

    static func whoLabel(lang: String? = appLanguage) -> String {
        localized("Who made it", "Quién lo hizo", lang)
    }

    static func appLabel(lang: String? = appLanguage) -> String {
        localized("App", "App", lang)
    }

    static func whatLabel(lang: String? = appLanguage) -> String {
        localized("What it is", "Qué es", lang)
    }

    static func howToTurnItOffLabel(lang: String? = appLanguage) -> String {
        localized("How to disable it", "Cómo desactivarlo", lang)
    }

    static func technicalLabel(lang: String? = appLanguage) -> String {
        localized("Technical details", "Detalle técnico", lang)
    }

    static func appValueHelp(lang: String? = appLanguage) -> String {
        localized("Cala infers it from where the program is or from what the file says.", "Cala lo deduce de dónde está el programa o de lo que dice el archivo.", lang)
    }

    static func unknownPurpose(lang: String? = appLanguage) -> String {
        localized("If you don't recognize the program, find out what it does before disabling it.",
                  "Si no reconoces el programa, averigua para qué sirve antes de desactivarlo.", lang)
    }

    static func showInFinder(lang: String? = appLanguage) -> String {
        localized("Show in Finder", "Mostrar en Finder", lang)
    }

    static func finderUnavailable(lang: String? = appLanguage) -> String {
        localized("Finder can't show this file.", "Finder no puede mostrar este archivo.", lang)
    }

    static func whatIsThis(lang: String? = appLanguage) -> String {
        localized("What is this?", "¿Qué es esto?", lang)
    }

    static func hideInspector(lang: String? = appLanguage) -> String {
        localized("Hide details (⌘I)", "Ocultar detalle (⌘I)", lang)
    }

    static func showInspector(lang: String? = appLanguage) -> String {
        localized("Show details (⌘I)", "Mostrar detalle (⌘I)", lang)
    }

    static func chipHint(lang: String? = appLanguage) -> String {
        localized("Goes to the section", "Va a la sección", lang)
    }

    static func itemHint(lang: String? = appLanguage) -> String {
        localized("Shows what it is and who made it", "Muestra qué es y quién lo hizo", lang)
    }

    static func techLabel(lang: String? = appLanguage) -> String {
        localized("Label", "Etiqueta", lang)
    }

    static func techFile(lang: String? = appLanguage) -> String {
        localized("File", "Archivo", lang)
    }

    static func techProgram(lang: String? = appLanguage) -> String {
        localized("Program", "Programa", lang)
    }

    static func techScript(lang: String? = appLanguage) -> String {
        localized("Script", "Script", lang)
    }

    static func techFolder(lang: String? = appLanguage) -> String {
        localized("Folder", "Carpeta", lang)
    }

    static func techTeam(lang: String? = appLanguage) -> String {
        localized("Team ID", "Equipo", lang)
    }

    static func techKind(lang: String? = appLanguage) -> String {
        localized("Kind", "Tipo", lang)
    }

    static func techStatus(lang: String? = appLanguage) -> String {
        localized("Status", "Estado", lang)
    }

    static func otherFilesTitle(_ n: Int, lang: String? = appLanguage) -> String {
        localized("Other files · \(n)", "Otros archivos · \(n)", lang)
    }

    static func emptyFilesTitle(_ n: Int, lang: String? = appLanguage) -> String {
        localized("Empty or incomplete · \(n)", "Vacíos o incompletos · \(n)", lang)
    }

    static func unreadableTitle(_ n: Int, lang: String? = appLanguage) -> String {
        localized("Couldn't read · \(n)", "Sin leer · \(n)", lang)
    }

    static func chipInvalid(_ n: Int, lang: String? = appLanguage) -> String {
        localized("\(n) with an invalid signature", "\(n) con firma no válida", lang)
    }

    static func chipNotChecked(_ n: Int, lang: String? = appLanguage) -> String {
        localized("\(n) not checked", "\(n) sin comprobar", lang)
    }

    static func windowTitle(lang: String? = appLanguage) -> String { rowTitle(lang: lang) }

    static func rowCount(_ n: Int, lang: String? = appLanguage) -> String {
        n == 0 ? localized("None", "Ninguno", lang) : String(n)
    }

    static func rowCountAtLeast(_ n: Int, lang: String? = appLanguage) -> String {
        localized("\(n) or more", "\(n) o más", lang)
    }

    static func rowStale(_ date: Date, calendar: Calendar = .current, locale: Locale? = nil,
                         lang: String? = appLanguage) -> String {
        let day = dateText(date, calendar: calendar, locale: locale ?? dateLocale(lang), lang: lang)
        return localized("checked \(day)", "revisado el \(day)", lang)
    }

    static func row(summary: StartupScanSummary?, now: Date = Date(), calendar: Calendar = .current,
                    locale: Locale? = nil, lang: String? = appLanguage) -> StartupRowText {
        guard let summary else { return StartupRowText(title: rowTitle(lang: lang), count: "", stale: nil) }
        let n = summary.starting ?? summary.configurations
        let count = summary.complete ? rowCount(n, lang: lang) : rowCountAtLeast(n, lang: lang)
        let cutoff = calendar.date(byAdding: .day, value: -7, to: now)
        let stale = cutoff.map { summary.date < $0 } == true
            ? rowStale(summary.date, calendar: calendar, locale: locale, lang: lang) : nil
        return StartupRowText(title: rowTitle(lang: lang), count: count, stale: stale)
    }

    static func rowAccessibility(summary: StartupScanSummary?, now: Date = Date(), calendar: Calendar = .current,
                                 locale: Locale? = nil, lang: String? = appLanguage) -> String {
        let row = row(summary: summary, now: now, calendar: calendar, locale: locale, lang: lang)
        guard let summary else { return row.title + localized(": not checked yet.", ": aún sin revisar.", lang) }
        let issue = summary.complete ? "" : localized(" A folder couldn't be read.", " No se pudo leer una carpeta.", lang)
        let checked: String
        switch dayRelation(summary.date, now: now, calendar: calendar) {
        case .today: checked = localized("Checked today", "Revisado hoy", lang)
        case .yesterday: checked = localized("Checked yesterday", "Revisado ayer", lang)
        case .earlier: checked = capitalizedFirst(rowStale(summary.date, calendar: calendar, locale: locale, lang: lang))
        }
        return "\(row.title): \(row.count).\(issue) \(checked)" + (checked.hasSuffix(".") ? "" : ".")
    }

    private static func dateLocale(_ lang: String?) -> Locale {
        localized("en_US", "es_ES", lang) == "es_ES" ? Locale(identifier: "es_ES") : Locale(identifier: "en_US")
    }

    static func headerTitle(_ n: Int, lang: String? = appLanguage) -> String {
        if n == 0 { return reviewTitle(lang: lang) }
        return n == 1 ? localized("1 program can start on its own", "1 programa puede arrancar solo", lang)
                      : localized("\(n) programs can start on their own", "\(n) programas pueden arrancar solos", lang)
    }

    static func headerTitleAtLeast(_ n: Int, lang: String? = appLanguage) -> String {
        if n == 0 { return reviewTitle(lang: lang) }
        return localized("At least \(headerTitle(n, lang: "en"))", "Al menos \(headerTitle(n, lang: "es"))", lang)
    }

    static func chipLeftovers(_ n: Int, lang: String? = appLanguage) -> String {
        n == 1 ? localized("1 leftover file", "1 resto", lang)
               : localized("\(n) leftover files", "\(n) restos", lang)
    }

    static func chipUnknown(_ n: Int, lang: String? = appLanguage) -> String {
        n == 1 ? localized("1 from an unknown author", "1 de autor desconocido", lang)
               : localized("\(n) from unknown authors", "\(n) de autor desconocido", lang)
    }

    static func noticeIncomplete(_ n: Int, lang: String? = appLanguage) -> String {
        n == 1 ? localized("Cala couldn't read one of the folders, so there may be more.",
                           "Cala no pudo leer una de las carpetas, así que puede haber más.", lang)
               : localized("Cala couldn't read \(n) of the folders, so there may be more.",
                           "Cala no pudo leer \(n) de las carpetas, así que puede haber más.", lang)
    }

    static func groupCount(_ n: Int, lang: String? = appLanguage) -> String {
        n == 1 ? localized("1 program", "1 programa", lang) : localized("\(n) programs", "\(n) programas", lang)
    }

    static func group(_ key: StartupGroupKey, items: [StartupItem], appNames: [String: String] = [:],
                      lang: String? = appLanguage) -> (title: String, subtitle: String)? {
        guard let item = items.first else { return nil }
        let count = items.count
        let suffix = count > 1 ? " · " + groupCount(count, lang: lang) : ""
        switch key {
        case .app(let id):
            let title = appName(item, appNames: appNames) ?? id
            return (title, signerNames(items).joined(separator: ", ") + suffix)
        case .developer(let name, _):
            return (name, localized("No app identified", "Sin app identificada", lang) + suffix)
        case .apple:
            return ("Apple", localized("Signed by Apple", "Firmados por Apple", lang))
        case .notVerified:
            return (badgeNotChecked(lang: lang),
                    localized("Cala couldn't reach the program to see who made it.",
                              "Cala no pudo llegar al programa para ver quién lo hizo.", lang))
        case .unknownInAccount:
            return (localized("Unknown author, in your account", "Autor desconocido, en tu cuenta", lang),
                    localized("It may be something you or a tool you use created.",
                              "Puede ser algo que creaste tú o una herramienta que usas.", lang))
        case .unknownAuthor:
            return (localized("Unknown author", "Autor desconocido", lang),
                    localized("No identified developer signed it.", "Ningún desarrollador identificado lo firma.", lang))
        case .invalidSignature:
            return (localized("Invalid signature", "Firma no válida", lang),
                    localized("The program doesn't match its signature: it may have changed after it was installed.",
                              "El programa no coincide con su firma: pudo cambiar después de instalarse.", lang))
        }
    }

    static func signerName(_ item: StartupItem) -> String? {
        guard item.interpreter == nil, case .valid(let signer) = item.signature else { return nil }
        return signer.kind == .apple ? "Apple" : signer.name
    }

    static func signerNames(_ items: [StartupItem]) -> [String] {
        Set(items.compactMap(signerName)).sorted()
    }

    static func appName(_ item: StartupItem, appNames: [String: String]) -> String? {
        let name: String
        switch item.associatedApp {
        case .enclosingBundle(let path, let fallback): name = appNames[path] ?? fallback
        case .bundleID(let id): name = appNames[id] ?? humanize(id)
        case .none: return nil
        }
        return name.lowercased().hasSuffix(".app") ? String(name.dropLast(4)) : name
    }

    static func displayName(of item: StartupItem, lang: String? = appLanguage) -> String {
        humanize(label(of: item), lang: lang)
    }

    private static func capitalizedFirst(_ value: String) -> String {
        value.prefix(1).uppercased() + value.dropFirst()
    }

    private static func humanize(_ label: String, lang: String? = nil) -> String {
        let domains: Set<String> = ["com", "org", "net", "io", "app", "dev", "co", "me", "de", "us", "local"]
        var parts = ArraySlice(label.split(separator: "."))
        if parts.count >= 3, let first = parts.first, domains.contains(String(first)) {
            parts = parts.dropFirst(2)
        } else if parts.count == 2, parts.first == "local" {
            parts = parts.dropFirst()
        }
        let qualifier = parts.last.flatMap { last -> Substring? in
            guard parts.count >= 2, last.count <= 8, last == last.lowercased(), last.contains(where: \.isLowercase) else { return nil }
            return last
        }
        let words = (qualifier == nil ? parts : parts.dropLast()).joined(separator: " ")
            .replacingOccurrences(of: "([[:upper:]])([[:upper:]][[:lower:]])", with: "$1 $2", options: .regularExpression)
            .replacingOccurrences(of: "([[:lower:][:digit:]])([[:upper:]])", with: "$1 $2", options: .regularExpression)
            .split(whereSeparator: { $0.isWhitespace || $0 == "-" || $0 == "_" })
        let name = capitalizedFirst(words.joined(separator: " "))
        guard name.count >= 3, !name.allSatisfy({ $0.isNumber || $0.isWhitespace }) else { return label }
        guard let qualifier else { return name }
        let function: String
        switch qualifier {
        case "helper": function = localized("helper", "auxiliar", lang)
        case "updater": function = localized("updater", "actualizador", lang)
        default: function = String(qualifier)
        }
        return name + " (" + function + ")"
    }

    static func badges(for item: StartupItem, inGroup group: StartupGroupKey?, lang: String? = appLanguage) -> [String] {
        guard case .job(let job) = item.definition else { return [] }
        var badges: [String] = []
        if job.disabledHint { badges.append(badgeMaybeOff(lang: lang)) }
        if item.interpreter != nil { badges.append(badgeScript(lang: lang)) }
        if item.target == .volumeUnavailable {
            badges.append(badgeDiskOff(lang: lang))
        } else if StartupRules.section(for: item) == .notChecked, group != .notVerified {
            badges.append(badgeNotChecked(lang: lang))
        }
        return badges
    }

    static func whenShort(_ job: StartupJob, domain: StartupDomain, lang: String? = appLanguage) -> String {
        whenShort(job.triggers, domain: domain, lang: lang)
    }

    static func whenShort(_ triggers: [LaunchTrigger], domain: StartupDomain, lang: String? = appLanguage) -> String {
        if triggers.isEmpty { return localized("No automatic start specified", "Sin inicio automático indicado", lang) }
        let always = triggers.contains(.keepAlive(.always))
        let pieces = triggers.filter { !always || $0 != .atLoad }.prefix(2).map { shortTrigger($0, domain: domain, lang: lang) }
        return pieces.enumerated().map { index, piece in
            index == 0 ? piece : piece.prefix(1).lowercased() + piece.dropFirst()
        }.joined(separator: " · ")
    }

    private static func shortTrigger(_ trigger: LaunchTrigger, domain: StartupDomain, lang: String?) -> String {
        switch trigger {
        case .atLoad:
            return domain == .daemons ? localized("At startup", "Al encender", lang) : localized("At login", "Al iniciar sesión", lang)
        case .keepAlive(.always): return localized("Keep running", "Mantener en marcha", lang)
        case .keepAlive(.restartOnFailure), .keepAlive(.restartOnCrash): return localized("Reopen if it fails", "Volver a abrir si falla", lang)
        case .keepAlive(.restartOnSuccess), .keepAlive(.restartUnlessCrash): return localized("Reopen when it ends", "Volver a abrir al terminar", lang)
        case .keepAlive(.conditional): return localized("Under a condition", "Según una condición", lang)
        case .interval(3600): return localized("Every hour", "Cada hora", lang)
        case .interval(86400): return localized("Every day", "Cada día", lang)
        case .interval(let seconds): return localized("Every", "Cada", lang) + " " + interval(seconds: seconds, lang: lang)
        case .calendar(let entries):
            if entries.count == 1, let entry = entries.first { return capitalizedFirst(calendarEntry(entry, lang: lang)) }
            return localized("On a schedule", "Según un horario", lang)
        case .watchPaths: return localized("When a file changes", "Si cambia un archivo", lang)
        case .queueDirectories: return localized("When a file arrives", "Si llega un archivo", lang)
        case .startOnMount: return localized("When a disk connects", "Al conectar un disco", lang)
        case .onDemand: return localized("When another app asks", "Cuando otra app lo pide", lang)
        case .launchEvents: return localized("On system events", "Ante eventos del sistema", lang)
        case .unknown: return localized("No clear schedule", "Sin horario claro", lang)
        }
    }

    static func when(_ job: StartupJob, domain: StartupDomain, lang: String? = appLanguage) -> String {
        when(job.triggers, domain: domain, disabledHint: job.disabledHint, lang: lang)
    }

    static func when(_ triggers: [LaunchTrigger], domain: StartupDomain, disabledHint: Bool = false,
                     lang: String? = appLanguage) -> String {
        var pieces = triggers.map { trigger($0, domain: domain, lang: lang) }
        if let unknown = triggers.first(where: { if case .unknown = $0 { return true }; return false }) {
            pieces = [trigger(unknown, domain: domain, lang: lang)]
        } else if pieces.isEmpty {
            pieces = [localized("This file doesn't specify an automatic start trigger.",
                                "Este archivo no indica un inicio automático.", lang)]
        }
        if disabledHint {
            pieces.append(localized("The file asks macOS to leave it disabled.",
                                    "El archivo pide a macOS que lo deje desactivado.", lang))
        }
        return pieces.joined(separator: " · ")
    }

    static func trigger(_ trigger: LaunchTrigger, domain: StartupDomain, lang: String? = appLanguage) -> String {
        switch trigger {
        case .atLoad:
            return domain == .daemons
                ? localized("When your Mac starts up, before anyone logs in", "Al encender tu Mac, antes de iniciar sesión", lang)
                : localized("When you log in", "Al iniciar sesión", lang)
        case .keepAlive(.always):
            return localized("The file asks macOS to keep it running and reopen it if it quits.", "El archivo pide a macOS que lo mantenga en marcha y lo vuelva a abrir si se cierra.", lang)
        case .keepAlive(.restartOnFailure): return localized("Can open again if it fails", "Puede volver a abrirse si falla", lang)
        case .keepAlive(.restartOnSuccess): return localized("Can open again when it finishes normally", "Puede volver a abrirse cuando termina bien", lang)
        case .keepAlive(.restartOnCrash): return localized("Can open again if it crashes", "Puede volver a abrirse si se cuelga", lang)
        case .keepAlive(.restartUnlessCrash): return localized("Can open again unless it crashed", "Puede volver a abrirse salvo si se colgó", lang)
        case .keepAlive(.conditional):
            return localized("May stay running while a condition is met", "Puede seguir en marcha mientras se cumpla una condición", lang)
        case .interval:
            return shortTrigger(trigger, domain: domain, lang: lang)
                + localized(", only while your Mac is awake", ", solo con tu Mac despierto", lang)
        case .calendar(let entries):
            return capitalizedFirst(entries.map { calendarEntry($0, lang: lang) }.joined(separator: "; "))
                + localized(" (if your Mac was asleep, once when it wakes)", " (si tu Mac dormía, una vez al despertar)", lang)
        case .watchPaths: return localized("When a specific file or folder changes", "Cuando cambia un archivo o una carpeta concreta", lang)
        case .queueDirectories: return localized("When something arrives in a folder", "Cuando llega algo a una carpeta", lang)
        case .startOnMount: return localized("When a disk is connected", "Al conectar un disco", lang)
        case .onDemand: return localized("When another app asks for it", "Cuando otra app lo pide", lang)
        case .launchEvents: return localized("When something specific happens in the system", "Cuando pasa algo concreto en el sistema", lang)
        case .unknown: return localized("Can't tell when it starts", "No se puede saber cuándo arranca", lang)
        }
    }

    static func whoMade(_ item: StartupItem, lang: String? = appLanguage) -> String {
        if item.interpreter != nil {
            return localized("Unknown: the interpreter's signature doesn't identify who wrote the instructions",
                             "No se sabe: la firma del intérprete no identifica a quien escribió las instrucciones", lang)
        }
        switch item.signature {
        case .valid(let signer):
            let name = signer.kind == .apple ? "Apple" : signer.name
            return localized("\(name) · verified signature", "\(name) · firma verificada", lang)
        case .adHoc: return localized("Unknown: signed without a developer identity", "No se sabe: está firmado sin identidad de desarrollador", lang)
        case .unsigned: return localized("Unknown: it isn't signed", "No se sabe: no tiene firma", lang)
        case .invalid: return localized("Unknown: the program doesn't match its signature", "No se sabe: el programa no coincide con su firma", lang)
        case .notChecked, .failed: return localized("Couldn't check", "No se pudo comprobar", lang)
        }
    }

    static func appValue(_ item: StartupItem, appNames: [String: String], lang: String? = appLanguage) -> String {
        guard let name = appName(item, appNames: appNames) else { return localized("Not identified", "Sin identificar", lang) }
        return localized("\(name) (likely)", "\(name) (probable)", lang)
    }

    static func whatItIs(_ item: StartupItem, lang: String? = appLanguage) -> String {
        switch item.definition {
        case .placeholder:
            return localized("An empty file. It starts nothing. Some apps leave them so an old version doesn't come back.",
                             "Un archivo vacío. No arranca nada. Algunas apps los dejan para que no vuelva una versión antigua.", lang)
        case .incomplete(let reason): return incomplete(reason, lang: lang)
        case .unreadable(let reason): return unreadable(reason, lang: lang)
        case .job:
            if item.target == .notFound {
                return localized("This file points to a program Cala couldn't find on disk.",
                                 "Este archivo apunta a un programa que Cala no encontró en el disco.", lang)
            }
            switch item.domain {
            case .userAgents:
                return localized("This file registers a program for your login session.",
                                 "Este archivo registra un programa para tu sesión.", lang)
            case .allUsersAgents:
                return localized("This file registers a program for anyone who logs in to this Mac.",
                                 "Este archivo registra un programa para cualquier persona que inicie sesión en tu Mac.", lang)
            case .daemons:
                return localized("This file registers a program for the whole Mac. It can start before anyone logs in.",
                                 "Este archivo registra un programa para todo tu Mac. Puede arrancar antes de que alguien inicie sesión.", lang)
            }
        }
    }

    static func windowsEquivalent(_ domain: StartupDomain, lang: String? = appLanguage) -> String {
        domain == .daemons ? localized("On Windows: a service.", "En Windows: un servicio.", lang)
                           : localized("On Windows: a startup program.", "En Windows: un programa de Inicio.", lang)
    }

    static func howToTurnItOff(osMajor: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
                              lang: String? = appLanguage) -> String {
        let section: String
        if osMajor >= 27 {
            section = localized("Background App Activity", "Actividad de apps en segundo plano", lang)
        } else if osMajor == 26 {
            section = localized("App Background Activity", "Actividad en segundo plano de las apps", lang)
        } else {
            section = localized("Allow in the Background", "Permitir en segundo plano", lang)
        }
        let pane = osMajor == 14 ? localized("Login Items", "Ítems de inicio", lang)
                                 : localized("Login Items & Extensions", "Ítems de inicio y extensiones", lang)
        return localized("If the program appears under “\(section)” in System Settings › General › \(pane), you can disable or re-enable it there.",
                         "Si el programa aparece en «\(section)», en Ajustes del Sistema › General › \(pane), puedes desactivarlo o volver a activarlo ahí.", lang)
    }

    static func techKind(_ domain: StartupDomain, lang: String? = appLanguage) -> String {
        domain == .daemons ? localized("launchd daemon (LaunchDaemon)", "Daemon de launchd (LaunchDaemon)", lang)
                           : localized("launchd agent (LaunchAgent)", "Agente de launchd (LaunchAgent)", lang)
    }

    static func target(_ state: TargetState, lang: String? = appLanguage) -> String {
        switch state {
        case .present: return localized("On disk", "Está en el disco", lang)
        case .notFound: return localized("Not on disk", "No está en el disco", lang)
        case .noAccess: return localized("No access to its folder", "Sin acceso a su carpeta", lang)
        case .volumeUnavailable: return localized("On a disk that isn't connected", "En un disco que no está conectado", lang)
        case .notChecked(.protectedFolder):
            return localized("Not checked: it's in a protected macOS folder", "No comprobado: está en una carpeta protegida de macOS", lang)
        case .notChecked(.externalVolume): return localized("Not checked: it's on an external disk", "No comprobado: está en un disco externo", lang)
        case .undetermined: return localized("Couldn't tell which program it is", "No se pudo saber cuál es", lang)
        case .failed: return localized("Couldn't check", "No se pudo comprobar", lang)
        }
    }

    static func shortReason(_ item: StartupItem, lang: String? = appLanguage) -> String {
        switch item.definition {
        case .job where item.target == .notFound:
            return localized("Program not found", "Programa no encontrado", lang)
        case .job(let job): return whenShort(job, domain: item.domain, lang: lang)
        case .placeholder: return localized("Empty file", "Archivo vacío", lang)
        case .incomplete: return localized("Incomplete file", "Archivo incompleto", lang)
        case .unreadable: return localized("Couldn't read", "Sin leer", lang)
        }
    }

    static func programPath(_ item: StartupItem) -> String? {
        if let path = item.resolvedProgram { return path }
        guard case .job(let job) = item.definition, case .absolute(let path) = job.program else { return nil }
        return path
    }

    private enum DayRelation { case today, yesterday, earlier }
    private static func dayRelation(_ date: Date, now: Date, calendar: Calendar) -> DayRelation {
        if calendar.isDate(date, inSameDayAs: now) { return .today }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) { return .yesterday }
        return .earlier
    }

    private static func dateText(_ date: Date, calendar: Calendar, locale: Locale, lang: String?) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.setLocalizedDateFormatFromTemplate(localized("MMMd", "dMMM", lang))
        let day = formatter.string(from: date)
        if day.last?.isLetter == true, !day.hasSuffix(".") { return day + localized("", ".", lang) }
        return day
    }

    static func checkedAt(_ date: Date, now: Date = Date(), calendar: Calendar = .current,
                        locale: Locale? = nil, lang: String? = appLanguage) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale ?? dateLocale(lang)
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.timeStyle = .short
        let time = formatter.string(from: date)
        switch dayRelation(date, now: now, calendar: calendar) {
        case .today: return localized("Checked today at \(time)", "Revisado hoy a las \(time)", lang)
        case .yesterday: return localized("Checked yesterday at \(time)", "Revisado ayer a las \(time)", lang)
        case .earlier:
            let day = dateText(date, calendar: calendar, locale: locale ?? dateLocale(lang), lang: lang)
            return localized("Checked \(day) at \(time)", "Revisado el \(day) a las \(time)", lang)
        }
    }

    static func folder(_ domain: StartupDomain, lang: String? = appLanguage) -> String {
        switch domain {
        case .userAgents: return localized("~/Library/LaunchAgents (your account)", "~/Library/LaunchAgents (tu cuenta)", lang)
        case .allUsersAgents: return localized("/Library/LaunchAgents (all accounts)", "/Library/LaunchAgents (todas las cuentas)", lang)
        case .daemons: return localized("/Library/LaunchDaemons (whole Mac)", "/Library/LaunchDaemons (todo el Mac)", lang)
        }
    }

    static func label(of item: StartupItem) -> String {
        if case .job(let job) = item.definition { return job.label }
        return ((item.plistPath as NSString).lastPathComponent as NSString).deletingPathExtension
    }

    static func interval(seconds: Int, lang: String? = appLanguage) -> String {
        if seconds.isMultiple(of: 86400) {
            let days = seconds / 86400
            return days == 1 ? localized("1 day", "1 día", lang) : localized("\(days) days", "\(days) días", lang)
        }
        if seconds.isMultiple(of: 3600) { return localized("\(seconds / 3600) h", "\(seconds / 3600) h", lang) }
        if seconds.isMultiple(of: 60) {
            let minutes = seconds / 60
            return minutes >= 60
                ? localized("\(minutes / 60) h \(minutes % 60) min", "\(minutes / 60) h \(minutes % 60) min", lang)
                : localized("\(minutes) min", "\(minutes) min", lang)
        }
        return localized("\(seconds) s", "\(seconds) s", lang)
    }

    static func calendarEntry(_ entry: CalendarEntry, lang: String? = appLanguage) -> String {
        var parts: [String] = []
        if let month = entry.month, (1...12).contains(month) {
            let english = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"]
            let spanish = ["enero", "febrero", "marzo", "abril", "mayo", "junio", "julio", "agosto", "septiembre", "octubre", "noviembre", "diciembre"]
            parts.append(localized("in \(english[month - 1])", "en \(spanish[month - 1])", lang))
        }
        if let day = entry.day {
            parts.append(entry.month == nil
                ? localized("on day \(day) of each month", "el día \(day) de cada mes", lang)
                : localized("on day \(day)", "el día \(day)", lang))
        }
        if let weekday = entry.weekday, (0...7).contains(weekday) {
            let english = ["Sundays", "Mondays", "Tuesdays", "Wednesdays", "Thursdays", "Fridays", "Saturdays"]
            let spanish = ["domingos", "lunes", "martes", "miércoles", "jueves", "viernes", "sábados"]
            if entry.day != nil { parts.append(localized("or", "o", lang)) }
            parts.append(localized("on \(english[weekday % 7])", "los \(spanish[weekday % 7])", lang))
        }
        switch (entry.hour, entry.minute) {
        case (let hour?, let minute?):
            let time = "\(hour):" + String(format: "%02d", minute)
            parts.append(localized("at \(time)", "a las \(time)", lang))
        case (nil, let minute?):
            parts.append(localized("every hour at minute \(minute)", "cada hora, en el minuto \(minute)", lang))
        case (let hour?, nil):
            parts.append(localized("every minute from \(hour):00 to \(hour):59", "cada minuto entre las \(hour):00 y las \(hour):59", lang))
        case (nil, nil):
            parts.append(localized("every minute", "cada minuto", lang))
        }
        return parts.joined(separator: " ")
    }

    static func interpreter(_ use: InterpreterUse, lang: String? = appLanguage) -> String {
        guard let path = use.path else {
            return localized("Launcher: \(use.launcher ?? "env"). The command was not identified.",
                             "Lanzador: \(use.launcher ?? "env"). No se identificó el comando.", lang)
        }
        let description: String
        if use.inline, use.script != nil {
            description = localized("Runs commands and a script with \(path).", "Ejecuta órdenes y un script con \(path).", lang)
        } else if use.inline {
            description = localized("Runs commands with \(path).", "Ejecuta órdenes con \(path).", lang)
        } else if use.script != nil {
            description = localized("Runs a script with \(path).", "Ejecuta un script con \(path).", lang)
        } else {
            description = localized("Interpreter: \(path).", "Intérprete: \(path).", lang)
        }
        let introduction = use.launcher.map { launcher in
            localized("Launcher: \(launcher).", "Lanzador: \(launcher).", lang) + " " + description
        } ?? description
        if use.inline, use.script != nil {
            let authorship = use.launcher == nil
                ? localized("The interpreter’s signature doesn’t identify who wrote the commands or the script.",
                            "La firma del intérprete no identifica a quien escribió las órdenes o el script.", lang)
                : localized("The launcher’s signature doesn’t identify who wrote the commands or the script.",
                            "La firma del lanzador no identifica a quien escribió las órdenes o el script.", lang)
            return introduction + " " + authorship
        }
        if use.inline {
            let authorship = use.launcher == nil
                ? localized("The interpreter’s signature doesn’t identify who wrote the commands.",
                            "La firma del intérprete no identifica a quien escribió las órdenes.", lang)
                : localized("The launcher’s signature doesn’t identify who wrote the commands.",
                            "La firma del lanzador no identifica a quien escribió las órdenes.", lang)
            return introduction + " " + authorship
        }
        if use.script != nil {
            let authorship = use.launcher == nil
                ? localized("The interpreter’s signature doesn’t identify the script’s author.",
                            "La firma del intérprete no identifica al autor del script.", lang)
                : localized("The launcher’s signature doesn’t identify the script’s author.",
                            "La firma del lanzador no identifica al autor del script.", lang)
            return introduction + " " + authorship
        }
        return introduction
    }

    static func interpreterDetails(_ item: StartupItem, lang: String? = appLanguage) -> [String] {
        guard let use = item.interpreter else { return [] }
        let explanation = interpreter(use, lang: lang)
        guard let path = use.script else { return [explanation] }
        let status = item.scriptTarget ?? .undetermined
        if !StartupRules.isAbsolute(path) {
            return [explanation, localized("Script: \(path) · Working directory unknown",
                                           "Script: \(path) · Directorio de trabajo desconocido", lang)]
        }
        return [explanation, script(path, state: status, lang: lang)]
    }

    static func script(_ path: String, state: TargetState, lang: String? = appLanguage) -> String {
        let status = target(state, lang: lang)
        return localized("Script: \(path) · \(status)", "Script: \(path) · \(status)", lang)
    }

    static func unreadable(_ reason: UnreadableReason, lang: String? = appLanguage) -> String {
        switch reason {
        case .noPermission: return localized("Cala isn't allowed to read this file.", "Cala no tiene permiso para leer este archivo.", lang)
        case .corrupt: return localized("The file is damaged or isn't in the expected format.", "El archivo está dañado o no tiene el formato esperado.", lang)
        case .notADictionary: return localized("It isn't in the expected format.", "No tiene el formato esperado.", lang)
        case .tooLarge:
            return localized("It's too large; Cala doesn't open it, to be safe.", "Es demasiado grande; Cala no lo abre por seguridad.", lang)
        case .notRegularFile: return localized("It isn't a regular file; Cala doesn't open it.", "No es un archivo normal; Cala no lo abre.", lang)
        case .protectedLocation:
            return localized("It points into a protected macOS folder; Cala doesn't open it so it won't ask you for permissions.",
                             "Apunta a una carpeta protegida de macOS; Cala no la abre para no pedirte permisos.", lang)
        case .readError: return localized("Couldn't read the file.", "No se pudo leer el archivo.", lang)
        }
    }

    static func incomplete(_ reason: IncompleteReason, lang: String? = appLanguage) -> String {
        if reason == .invalidProgramPath {
            return localized("macOS can't start it: the program doesn't have a full path.", "macOS no puede arrancarlo: el programa no tiene una ruta completa.", lang)
        }
        return localized("It's missing its name or program, so macOS can't start it.", "Le falta el nombre o el programa, así que macOS no puede arrancarlo.", lang)
    }

}
