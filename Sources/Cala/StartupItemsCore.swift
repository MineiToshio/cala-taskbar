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
    let plistPath: String
    let domain: StartupDomain
    let definition: StartupDefinition
    var resolvedProgram: String?
    var target: TargetState
    var interpreter: InterpreterUse?
    var scriptTarget: TargetState?
    var signature: SignatureStatus
    var associatedApp: AssociatedApp
    var canReveal = false
}
struct StartupFolderIssue: Equatable { let folder: StartupFolder; let errno: Int32 }
struct StartupScanResult: Equatable {
    let date: Date; let items: [StartupItem]; let unavailableFolders: [StartupFolderIssue]
    var isComplete: Bool { unavailableFolders.isEmpty }
}
struct StartupScanSummary: Codable, Equatable { let date: Date; let configurations: Int; let placeholders: Int; let unreadable: Int; let complete: Bool }
struct StartupGroupModel: Equatable { let group: SignerGroup?; let items: [StartupItem] }
struct StartupSectionModel: Equatable { let section: StartupSection; let groups: [StartupGroupModel] }

enum StartupInventoryRow: Identifiable {
    enum ID: Hashable {
        case section(StartupSection), placeholdersNote, group(SignerGroup), item(String)
    }
    case section(StartupSection, count: Int)
    case placeholdersNote
    case group(SignerGroup, count: Int)
    case item(StartupItem)

    var id: ID {
        switch self {
        case .section(let section, _): return .section(section)
        case .placeholdersNote: return .placeholdersNote
        case .group(let group, _): return .group(group)
        case .item(let item): return .item(item.id)
        }
    }
}

struct StartupInventory {
    let result: StartupScanResult
    let rows: [StartupInventoryRow]
    let bundleIDs: [String]

    init(_ result: StartupScanResult) {
        self.result = result
        rows = StartupRules.sections(result.items).flatMap { section in
            var rows: [StartupInventoryRow] = [.section(section.section, count: section.groups.reduce(0) { $0 + $1.items.count })]
            if section.section == .placeholders { rows.append(.placeholdersNote) }
            for group in section.groups {
                if let signer = group.group { rows.append(.group(signer, count: group.items.count)) }
                rows.append(contentsOf: group.items.map(StartupInventoryRow.item))
            }
            return rows
        }
        bundleIDs = Set(result.items.compactMap { item -> String? in
            if case .bundleID(let id) = item.associatedApp { return id }
            return nil
        }).sorted()
    }
}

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

    static func protection(of path: String, mountedVolumes: Set<String>) -> TargetState? {
        PathProtection(mounts: mountedVolumes, homes: []).state(of: path)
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
        var configurations = 0
        var placeholders = 0
        var unreadable = 0
        for item in result.items {
            switch item.definition {
            case .job: configurations += 1
            case .placeholder, .incomplete: placeholders += 1
            case .unreadable: unreadable += 1
            }
        }
        return StartupScanSummary(date: result.date, configurations: configurations, placeholders: placeholders,
                                  unreadable: unreadable, complete: result.isComplete)
    }

    static func encodeSummary(_ s: StartupScanSummary) -> Data {
        (try? JSONEncoder().encode(s)) ?? Data()
    }

    static func decodeSummary(_ d: Data) -> StartupScanSummary? {
        try? JSONDecoder().decode(StartupScanSummary.self, from: d)
    }
}

enum StartupText {
    private static func localized(_ en: String, _ es: String, _ lang: String?) -> String {
        calendarText(en, es, preferredLanguage: lang)
    }

    static func row(summary: StartupScanSummary?, now: Date = Date(), calendar: Calendar = .current,
                    locale: Locale = .current, lang: String? = appLanguage) -> [String] {
        let lead = localized("At startup and in the background", "Al iniciar y en segundo plano", lang)
        guard let summary else { return [lead + localized(" · Not checked yet", " · Sin revisar", lang)] }
        let date = reviewDate(summary.date, now: now, calendar: calendar, locale: locale, lang: lang)
        let suffix = summary.complete ? "" : localized(" · incomplete", " · incompleta", lang)
        let brief = localized("At startup", "Al iniciar", lang)
        return [
            lead + " · " + countText(summary.configurations, lang) + " · " + date.full + suffix,
            lead + " · \(summary.configurations) · " + date.short + suffix,
            brief + " · \(summary.configurations)" + suffix
        ]
    }

    static func rowAccessibility(summary: StartupScanSummary?, now: Date = Date(), calendar: Calendar = .current,
                                 locale: Locale = .current, lang: String? = appLanguage) -> String {
        let title = localized("At startup and in the background", "Al iniciar y en segundo plano", lang)
        let action = localized("Opens What starts on your Mac.", "Abre Qué arranca en tu Mac.", lang)
        guard let summary else {
            return title + localized(": Not checked yet. ", ": Sin revisar. ", lang) + action
        }
        let date = reviewDate(summary.date, now: now, calendar: calendar, locale: locale, lang: lang).full
        let status = summary.complete ? "" : localized(", incomplete", ", incompleta", lang)
        return title + ": " + countText(summary.configurations, lang) + ", " + date + status + ". " + action
    }

    static func rowHint(lang: String? = appLanguage) -> String {
        localized("Only shows information; changes nothing", "Solo muestra información; no cambia nada", lang)
    }

    static func review(lang: String? = appLanguage) -> String { localized("Review…", "Revisar…", lang) }

    private static func countText(_ count: Int, _ lang: String?) -> String {
        switch count {
        case 0: return localized("none found", "ninguna configuración", lang)
        case 1: return localized("1 configuration", "1 configuración", lang)
        default: return localized("\(count) configurations", "\(count) configuraciones", lang)
        }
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

    private static func reviewDate(_ date: Date, now: Date, calendar: Calendar, locale: Locale,
                                   lang: String?) -> (full: String, short: String) {
        switch dayRelation(date, now: now, calendar: calendar) {
        case .today: return (localized("reviewed today", "revisado hoy", lang), localized("today", "hoy", lang))
        case .yesterday:
            return (localized("reviewed yesterday", "revisado ayer", lang), localized("yesterday", "ayer", lang))
        case .earlier:
            let day = dateText(date, calendar: calendar, locale: locale, lang: lang)
            return (localized("reviewed \(day)", "revisado el \(day)", lang), day)
        }
    }

    static func windowTitle(lang: String? = appLanguage) -> String { localized("What starts on your Mac", "Qué arranca en tu Mac", lang) }
    static func inventoryTab(lang: String? = appLanguage) -> String { localized("What starts", "Qué arranca", lang) }
    static func guideTab(lang: String? = appLanguage) -> String { localized("Mac for Windows users", "Mac para quien viene de Windows", lang) }
    static func tabs(lang: String? = appLanguage) -> [String] { [inventoryTab(lang: lang), guideTab(lang: lang)] }

    static func intro(lang: String? = appLanguage) -> String {
        localized("Settings other apps left so macOS opens programs on its own: at startup, at login or every so often. On Windows you'd see this under Startup in Task Manager and in Services.",
                  "Configuraciones que otras apps dejaron para que macOS abra programas solos: al encender, al iniciar sesión o cada cierto tiempo. En Windows lo verías en Inicio del Administrador de tareas y en Servicios.", lang)
    }

    static func coverage(lang: String? = appLanguage) -> String {
        localized("This list shows what is in three folders. Items may be turned off or may never have started. To see everything that opens when you log in, check System Settings.",
                  "Esta lista muestra lo que hay en tres carpetas. Puede estar desactivado o no haber arrancado nunca. Para ver todo lo que se abre al iniciar sesión, consulta Ajustes.", lang)
    }

    static func openSettings(lang: String? = appLanguage) -> String { localized("Open System Settings", "Abrir Ajustes", lang) }
    static func readOnly(lang: String? = appLanguage) -> String {
        localized("Cala only shows this: nothing changes.", "Cala solo lo muestra: nada cambia.", lang)
    }

    static func scanned(_ date: Date, now: Date = Date(), calendar: Calendar = .current,
                        locale: Locale = .current, lang: String? = appLanguage) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.timeStyle = .short
        let time = formatter.string(from: date)
        switch dayRelation(date, now: now, calendar: calendar) {
        case .today: return localized("Checked today \(time)", "Revisado hoy \(time)", lang)
        case .yesterday: return localized("Checked yesterday \(time)", "Revisado ayer \(time)", lang)
        case .earlier:
            let day = dateText(date, calendar: calendar, locale: locale, lang: lang)
            return localized("Checked \(day), \(time)", "Revisado el \(day), \(time)", lang)
        }
    }

    static func checkAgain(lang: String? = appLanguage) -> String { localized("Check again", "Volver a revisar", lang) }
    static func checking(lang: String? = appLanguage) -> String { localized("Checking…", "Revisando…", lang) }
    static func incomplete(_ domain: StartupDomain, lang: String? = appLanguage) -> String {
        let folder = self.folder(domain, lang: lang)
        return localized("Couldn't read \(folder). The list is incomplete.", "No se pudo leer \(folder). La lista está incompleta.", lang)
    }
    static func allFailed(lang: String? = appLanguage) -> String {
        localized("Couldn't read any of the three folders.", "No se pudo leer ninguna de las tres carpetas.", lang)
    }
    static func empty(lang: String? = appLanguage) -> String {
        localized("There are no startup configurations in these three folders. Some apps may still open at login from System Settings.",
                  "No hay configuraciones de arranque en estas tres carpetas. Aun así, algunas apps se abren al iniciar sesión desde Ajustes.", lang)
    }
    static func firstScan(lang: String? = appLanguage) -> String {
        localized("Checking the three folders…", "Revisando las tres carpetas…", lang)
    }
    static func footerNote(lang: String? = appLanguage) -> String {
        localized("Cala only explains: no status in this list asks you to do anything.",
                  "Cala solo lo explica: ningún estado de esta lista pide que hagas nada.", lang)
    }

    static func folder(_ domain: StartupDomain, lang: String? = appLanguage) -> String {
        switch domain {
        case .userAgents: return localized("~/Library/LaunchAgents (your account)", "~/Library/LaunchAgents (tu cuenta)", lang)
        case .allUsersAgents: return localized("/Library/LaunchAgents (all accounts)", "/Library/LaunchAgents (todas las cuentas)", lang)
        case .daemons: return localized("/Library/LaunchDaemons (whole Mac)", "/Library/LaunchDaemons (todo el Mac)", lang)
        }
    }

    static func section(_ section: StartupSection, count: Int, lang: String? = appLanguage) -> String {
        let title: String
        switch section {
        case .configurations: title = localized("Configurations", "Configuraciones", lang)
        case .targetMissing: title = localized("Target not found", "Destino no encontrado", lang)
        case .notChecked: title = localized("Couldn't check", "No se pudo comprobar", lang)
        case .placeholders: title = localized("Placeholders with no configuration", "Marcadores sin configuración", lang)
        case .unreadable: title = localized("Couldn't read", "No se pudo leer", lang)
        }
        return title + " · \(count)"
    }

    static func placeholdersNote(lang: String? = appLanguage) -> String {
        localized("Empty files some apps leave to stop an old version from coming back. They start nothing and use nothing.",
                  "Archivos vacíos que algunas apps dejan para impedir que vuelva una versión antigua. No arrancan nada y no gastan nada.", lang)
    }

    static func group(_ group: SignerGroup, count: Int, lang: String? = appLanguage) -> String {
        let title: String
        switch group {
        case .developer(let name, _): title = validDeveloper(name, lang)
        case .apple: title = validApple(lang)
        case .unknownInAccount: title = localized("In your account, unknown author", "En tu cuenta, autor desconocido", lang)
        case .unknownAuthor: title = localized("Unknown author", "Autor desconocido", lang)
        case .invalidSignature: title = localized("Invalid signature", "Firma no válida", lang)
        case .notVerified: title = localized("Signature not checked", "Firma sin comprobar", lang)
        }
        return title + " · \(count)"
    }

    static func label(of item: StartupItem) -> String {
        if case .job(let job) = item.definition { return job.label }
        return ((item.plistPath as NSString).lastPathComponent as NSString).deletingPathExtension
    }

    static func cardTitle(_ item: StartupItem, appNames: [String: String] = [:], lang: String? = appLanguage) -> String {
        let label = label(of: item)
        guard let name = appName(item, appNames: appNames) else { return label }
        return label + localized(" · likely app: \(name)", " · app asociada (probable): \(name)", lang)
    }

    private static func appName(_ item: StartupItem, appNames: [String: String]) -> String? {
        switch item.associatedApp {
        case .enclosingBundle(_, let name): return name
        case .bundleID(let id): return appNames[id]
        case .none: return nil
        }
    }

    static func scope(_ domain: StartupDomain, lang: String? = appLanguage) -> String {
        if domain == .daemons {
            return localized("Runs for the whole Mac, even before anyone logs in", "Funciona para todo el Mac, incluso antes de iniciar sesión", lang)
        }
        return localized("Runs while you're logged in", "Funciona con tu sesión", lang)
    }

    static func whatIsThis(lang: String? = appLanguage) -> String { localized("What is this?", "¿Qué es esto?", lang) }
    static func showInFinder(lang: String? = appLanguage) -> String { localized("Show in Finder", "Mostrar en Finder", lang) }

    static func when(_ job: StartupJob, domain: StartupDomain, lang: String? = appLanguage) -> String {
        when(job.triggers, domain: domain, disabledHint: job.disabledHint, lang: lang)
    }

    static func when(_ triggers: [LaunchTrigger], domain: StartupDomain, disabledHint: Bool = false,
                     lang: String? = appLanguage) -> String {
        var pieces: [String]
        if triggers.contains(where: { if case .unknown = $0 { return true }; return false }) {
            pieces = [localized("Can't tell when it starts", "No se puede saber cuándo arranca", lang)]
        } else if triggers.isEmpty {
            pieces = [localized("Doesn't ask to start on its own: only if something launches it",
                                "No pide arrancar solo: solo si algo lo lanza", lang)]
        } else {
            pieces = triggers.map { trigger($0, domain: domain, lang: lang) }
        }
        if disabledHint {
            pieces.append(localized("The file asks not to load it; macOS decides the real state",
                                    "El archivo pide no cargarlo; el estado real lo decide macOS", lang))
        }
        return pieces.joined(separator: " · ")
    }

    static func trigger(_ trigger: LaunchTrigger, domain: StartupDomain, lang: String? = appLanguage) -> String {
        switch trigger {
        case .atLoad:
            return domain == .daemons
                ? localized("When loaded (usually at startup)", "Al cargarse (normalmente al encender el Mac)", lang)
                : localized("When loaded (usually at login)", "Al cargarse (normalmente al iniciar sesión)", lang)
        case .keepAlive(let rule):
            switch rule {
            case .always: return localized("Always on: if it quits, macOS reopens it", "Siempre activo: si se cierra, macOS lo vuelve a abrir", lang)
            case .restartOnFailure: return localized("Restarts if it quits with an error", "Se reinicia si se cierra con error", lang)
            case .restartOnSuccess: return localized("Restarts if it exits normally", "Se reinicia si termina sin error", lang)
            case .restartOnCrash: return localized("Restarts if it crashes", "Se reinicia si se bloquea", lang)
            case .restartUnlessCrash: return localized("Restarts unless it crashed", "Se reinicia salvo si se bloqueó", lang)
            case .conditional: return localized("Kept running under a condition", "Se mantiene activo según una condición", lang)
            }
        case .interval(let seconds):
            let time = interval(seconds: seconds, lang: lang)
            return localized("Requested interval: \(time) (skipped while the Mac sleeps)", "Intervalo solicitado: \(time) (se salta si el Mac duerme)", lang)
        case .calendar(let entries):
            let text = entries.count > 3
                ? localized("at \(entries.count) set times", "en \(entries.count) horarios", lang)
                : entries.map { calendarEntry($0, lang: lang) }.joined(separator: "; ")
            return text.prefix(1).uppercased() + text.dropFirst()
                + localized(" (if asleep, once on waking)", " (si dormía, una vez al despertar)", lang)
        case .watchPaths: return localized("When a specific file or folder changes", "Cuando cambia un archivo o carpeta concreta", lang)
        case .queueDirectories: return localized("When something appears in a folder", "Cuando aparece algo en una carpeta", lang)
        case .startOnMount: return localized("When a disk is connected", "Al conectar un disco", lang)
        case .onDemand: return localized("When another app asks for it", "Cuando otra app lo pide", lang)
        case .launchEvents: return localized("On certain system events", "Ante ciertos eventos del sistema", lang)
        case .unknown: return localized("Can't tell when it starts", "No se puede saber cuándo arranca", lang)
        }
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

    static func target(_ state: TargetState, lang: String? = appLanguage) -> String {
        switch state {
        case .present: return localized("Program present", "Programa presente", lang)
        case .notFound:
            return localized("Target not found: it points to a program that isn't on this disk. It may be left over from an app you deleted.",
                             "Destino no encontrado: apunta a un programa que no existe en este disco. Puede ser un resto de una app que borraste.", lang)
        case .noAccess: return localized("No access to the program's folder", "Sin acceso a la carpeta del programa", lang)
        case .volumeUnavailable:
            return localized("Volume unavailable: the program is on a disk that isn't connected",
                             "Volumen no disponible: el programa está en un disco que no está conectado", lang)
        case .notChecked(.protectedFolder):
            return localized("Not checked: it's in a protected macOS folder", "No comprobado: está en una carpeta protegida de macOS", lang)
        case .notChecked(.externalVolume):
            return localized("Not checked: it's on an external disk", "No comprobado: está en un disco externo", lang)
        case .undetermined: return localized("Couldn't determine the program", "No se pudo determinar el programa", lang)
        case .failed: return localized("Couldn't check", "No se pudo comprobar", lang)
        }
    }

    private static func validDeveloper(_ name: String, _ lang: String?) -> String {
        localized("Executable signed by \(name) (valid signature)", "Ejecutable firmado por \(name) (firma válida)", lang)
    }
    private static func validApple(_ lang: String?) -> String {
        localized("Apple executable (valid signature)", "Ejecutable de Apple (firma válida)", lang)
    }

    static func signature(_ status: SignatureStatus, lang: String? = appLanguage) -> String {
        switch status {
        case .valid(let signer): return signer.kind == .apple ? validApple(lang) : validDeveloper(signer.name, lang)
        case .adHoc: return localized("Ad hoc signature (no developer identity)", "Firma ad hoc (sin identidad de desarrollador)", lang)
        case .unsigned: return localized("Not signed", "Sin firma", lang)
        case .invalid:
            return localized("Invalid signature: the file doesn't match its signature",
                             "Firma no válida: el archivo no coincide con su firma", lang)
        case .notChecked, .failed: return localized("Couldn't check the signature", "No se pudo comprobar la firma", lang)
        }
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

    static func finderUnavailable(lang: String? = appLanguage) -> String {
        localized("Finder can only select a verified local file.",
                  "Finder solo puede seleccionar un archivo local comprobado.", lang)
    }

    static func cardAction(_ action: String, item: StartupItem, lang: String? = appLanguage) -> String {
        let file = StartupRules.pathComponents(item.plistPath).last ?? item.plistPath
        return "\(action) · \(label(of: item)) · \(folder(item.domain, lang: lang)) · \(file)"
    }

    static func script(_ path: String, state: TargetState, lang: String? = appLanguage) -> String {
        let status = target(state, lang: lang)
        return localized("Script: \(path) · \(status)", "Script: \(path) · \(status)", lang)
    }

    static func unreadable(_ reason: UnreadableReason, lang: String? = appLanguage) -> String {
        switch reason {
        case .noPermission: return localized("Cala isn't allowed to read this file.", "Cala no tiene permiso para leer este archivo.", lang)
        case .corrupt: return localized("The file is damaged or isn't a valid configuration.", "El archivo está dañado o no es una configuración válida.", lang)
        case .notADictionary: return localized("It isn't in the format of a configuration.", "No tiene el formato de una configuración.", lang)
        case .tooLarge:
            return localized("It's too large to be a configuration; Cala doesn't open it.", "Es demasiado grande para ser una configuración; Cala no lo abre.", lang)
        case .notRegularFile: return localized("It isn't a regular file; Cala doesn't open it.", "No es un archivo normal; Cala no lo abre.", lang)
        case .protectedLocation:
            return localized("It points into a protected macOS folder; Cala doesn't open it so it won't ask you for permissions.",
                             "Apunta a una carpeta protegida de macOS; Cala no la abre para no pedirte permisos.", lang)
        case .readError: return localized("Couldn't read the file.", "No se pudo leer el archivo.", lang)
        }
    }

    static func incomplete(_ reason: IncompleteReason, lang: String? = appLanguage) -> String {
        if reason == .invalidProgramPath {
            return localized("macOS requires a full path for this program.", "macOS requiere una ruta absoluta para este programa.", lang)
        }
        return localized("It's missing its name or program: macOS can't start it.", "Le falta el nombre o el programa: macOS no puede arrancarlo.", lang)
    }

    static func whatItIs(lang: String? = appLanguage) -> String { localized("What it is", "Qué es", lang) }
    static func whatItIs(_ domain: StartupDomain, lang: String? = appLanguage) -> String {
        switch domain {
        case .userAgents:
            return localized("An agent in your account: a program without a window that runs while you're logged in. The closest thing to a Windows startup program.",
                             "Un agente de tu cuenta: un programa sin ventana que funciona mientras tienes la sesión abierta. Es lo más parecido a un programa de Inicio de Windows.", lang)
        case .allUsersAgents:
            return localized("An agent for every account: it runs in the session of anyone who logs in to this Mac. The closest thing to a Windows startup program.",
                             "Un agente para todas las cuentas: funciona en la sesión de cada persona que entra en este Mac. Es lo más parecido a un programa de Inicio de Windows.", lang)
        case .daemons:
            return localized("A daemon: a program without a window that runs for the whole Mac, even before anyone logs in. The closest thing to a Windows service.",
                             "Un daemon: un programa sin ventana que funciona para todo el Mac, incluso antes de iniciar sesión. Es lo más parecido a un servicio de Windows.", lang)
        }
    }

    static func done(lang: String? = appLanguage) -> String { localized("Done", "Listo", lang) }
    static func signatureLabel(forLauncher: Bool = false, lang: String? = appLanguage) -> String {
        if forLauncher { return localized("Launcher signature", "Firma del lanzador", lang) }
        return localized("Signature", "Firma", lang)
    }
    static func associatedAppLabel(lang: String? = appLanguage) -> String { localized("Associated app", "App asociada", lang) }
    static func associatedApp(_ item: StartupItem, appNames: [String: String] = [:], lang: String? = appLanguage) -> String {
        guard let name = appName(item, appNames: appNames) else { return localized("Not identified", "Sin identificar", lang) }
        return localized("\(name) (likely)", "\(name) (probable)", lang)
    }
    static func whenLabel(lang: String? = appLanguage) -> String { localized("When", "Cuándo", lang) }
    static func fileLabel(lang: String? = appLanguage) -> String { localized("File", "Archivo", lang) }
    static func programLabel(lang: String? = appLanguage) -> String { localized("Program", "Programa", lang) }
    static func program(_ item: StartupItem, lang: String? = appLanguage) -> String {
        let status = target(item.target, lang: lang)
        if let path = item.resolvedProgram { return path + " · " + status }
        return status
    }
    static func howToTurnItOffLabel(lang: String? = appLanguage) -> String { localized("How to turn it off", "Cómo apagarlo", lang) }
    static func howToTurnItOff(lang: String? = appLanguage) -> String {
        localized("System Settings → General → Login Items & Extensions, in the background activity section (its name varies by language). Click (i) if it appears. You can turn it back on in the same place.",
                  "Ajustes del Sistema → General → Ítems de inicio y extensiones, en la sección de actividad en segundo plano (el nombre cambia según el idioma). Pulsa (i) si aparece. Se vuelve a encender en el mismo sitio.", lang)
    }
    static func sheetNote(lang: String? = appLanguage) -> String {
        localized("Cala doesn't know what it does. If you don't recognize the app, look it up before turning it off.",
                  "Cala no sabe qué hace. Si no reconoces la app, búscala antes de apagarlo.", lang)
    }

    static func whereThingsAre(lang: String? = appLanguage) -> String { localized("Where things are", "Dónde está cada cosa", lang) }
    static func guideRows(lang: String? = appLanguage) -> [(windows: String, mac: String)] {
        [
            (localized("Task Manager", "Administrador de tareas", lang),
             localized("Activity Monitor (or Cala's System panel)", "Monitor de Actividad (o el panel Sistema de Cala)", lang)),
            (localized("Startup / Services", "Inicio / Servicios", lang),
             localized("This window, and System Settings → Login Items", "Esta ventana, y Ajustes → Ítems de inicio", lang)),
            (localized("Event Viewer", "Visor de eventos", lang), localized("Console", "Consola", lang)),
            (localized("Windows Update", "Windows Update", lang),
             localized("System Settings → General → Software Update", "Ajustes → General → Actualización de software", lang)),
            (localized("Defender", "Defender", lang), localized("Built in: Gatekeeper and XProtect", "Ya incluido: Gatekeeper y XProtect", lang)),
            (localized("Firewall", "Firewall", lang),
             localized("System Settings → Network → Firewall (incoming only)", "Ajustes → Red → Firewall (solo entrantes)", lang)),
            (localized("Page file", "Archivo de paginación", lang),
             localized("\"Memory on disk\" (swap): automatic", "«Memoria en disco» (swap): automático", lang)),
            (localized("Programs & Features", "Programas y características", lang),
             localized("Finder → Applications (use the vendor's uninstaller if there is one)",
                       "Finder → Aplicaciones (usa el desinstalador del proveedor si existe)", lang)),
            (localized("Restore point", "Punto de restauración", lang), localized("Time Machine", "Time Machine", lang))
        ]
    }

    static func notNeeded(lang: String? = appLanguage) -> String { localized("Not needed on a Mac", "En Mac esto no hace falta", lang) }
    static func notNeededRows(lang: String? = appLanguage) -> [String] {
        [
            localized("Defragmenting: The internal disk is an SSD and macOS runs TRIM on its own.",
                      "Desfragmentar: El disco interno es SSD y macOS hace TRIM solo.", lang),
            localized("Cleaning the registry: There's no registry: each app keeps its settings separately.",
                      "Limpiar el registro: No hay registro: cada app guarda sus ajustes aparte.", lang),
            localized("Freeing RAM: Look at memory pressure: when it's green, there's enough memory.",
                      "Liberar RAM: Mira la presión: en verde, la memoria alcanza.", lang),
            localized("Removing Apple apps: The essential ones are protected. Review the optional ones one by one.",
                      "Quitar apps de Apple: Las esenciales están protegidas. Las opcionales que se pueden quitar, revísalas una a una.", lang),
            localized("Resetting SMC/NVRAM: On Apple silicon the SMC resets itself; a restart is enough.",
                      "Resetear SMC/NVRAM: En Apple silicon el SMC se restablece solo; basta con reiniciar.", lang),
            localized("\"Optimize everything\": No such button really works. If something is slow, the System panel tells you what.",
                      "«Optimizar todo»: No existe un botón así que funcione. Si algo va lento, el panel Sistema te dice qué es.", lang)
        ]
    }

    static func openActivityMonitor(lang: String? = appLanguage) -> String {
        localized("Open Activity Monitor", "Abrir Monitor de Actividad", lang)
    }
    static func openConsole(lang: String? = appLanguage) -> String { localized("Open Console", "Abrir Consola", lang) }

    static func memoryPressureHelp(lang: String? = appLanguage) -> String {
        localized("Shows whether memory is short right now. When it's green there's enough, even if \"In use\" looks high. CPU and energy are checked separately.",
                  "Indica si falta memoria ahora. En verde, la memoria alcanza aunque «En uso» parezca alto. CPU y energía se revisan aparte.", lang)
    }
    static func compressedMemoryHelp(lang: String? = appLanguage) -> String {
        localized("macOS compresses what you aren't using so it doesn't have to use the disk. This is normal.",
                  "macOS comprime lo que no usas para no ir al disco. Es normal.", lang)
    }
    static func memoryOnDiskHelp(lang: String? = appLanguage) -> String {
        localized("Like the Windows page file. If it grows along with pressure while things feel slow, check what you have open.",
                  "Como el archivo de paginación de Windows. Si sube junto con la presión mientras notas lentitud, revisa qué tienes abierto.", lang)
    }
}
