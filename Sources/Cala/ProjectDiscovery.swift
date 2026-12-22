import Darwin
import Foundation

/// Records where a project candidate was found.
enum ProjectOrigin: String {
    case claudeConfig, claudeHistory, codexConfig, codexHistory, editor, servers, diskFolders, userFolders
}

/// Identifies a main checkout and tracks its combined origins and latest known activity.
struct DiscoveredProject: Hashable {
    let repoRoot: String
    var origins: Set<ProjectOrigin>
    var lastOpened: Date?
}

enum ProjectDiscovery {
    struct Inputs {
        var home: String
        var claudeDir: String
        var codexHome: String
        var diskFolders: [String]
        var userFolders: [String]
        var serverPaths: [String]
    }

    /// Files are read only after their paths have passed the discovery checks.
    struct Services {
        var gitAvailable: Bool
        var git: ([String], String) -> String?
        var isLocal: (URL) -> Bool = CleanupDiscoveryPaths.isLocal
        var read: (URL, Int) -> Data? = readPrefix
        var parallelGit = false
        var cacheRollouts = false

        static var live: Self {
            .init(gitAvailable: WorktreeGit.available, git: { arguments, directory in
                let result = WorktreeGit.readText(arguments, cwd: directory, timeout: 10)
                return result.status == 0 ? result.out : nil
            }, parallelGit: true, cacheRollouts: true)
        }
    }

    private struct Candidate {
        let path: String
        let origin: ProjectOrigin
        var date: Date? = nil
    }

    private static let metadataLimit = 40_000_000
    private static let transcriptPrefix = 65_536

    private struct RolloutVersion: Codable, Equatable {
        let device: dev_t
        let inode: ino_t
        let size: Int64
        let seconds: Int
        let nanoseconds: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            seconds = info.st_mtimespec.tv_sec
            nanoseconds = info.st_mtimespec.tv_nsec
        }

        var date: Date { Date(timeIntervalSince1970: Double(seconds) + Double(nanoseconds) / 1e9) }
    }

    private struct RolloutRecord: Codable {
        let version: RolloutVersion
        let cwd: String?
    }

    private static let rolloutLock = NSLock()
    private static var rolloutCache: [String: RolloutRecord] = [:]
    private static var loadedRolloutCaches = Set<URL>()

    private static func loadRolloutCache(_ url: URL) {
        rolloutLock.withLock {
            guard loadedRolloutCaches.insert(url).inserted,
                  let data = try? Data(contentsOf: url),
                  let saved = try? JSONDecoder().decode([String: RolloutRecord].self, from: data) else { return }
            rolloutCache.merge(saved) { current, _ in current }
        }
    }

    private static func saveRolloutCache(_ url: URL, codex: String) {
        let scoped = rolloutLock.withLock { rolloutCache.filter { $0.key.hasPrefix(codex + "/") } }
        guard let data = try? JSONEncoder().encode(scoped) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    /// Resolves candidates to real local main checkouts, sorted by latest known activity.
    static func discover(_ i: Inputs, isCancelled: @escaping () -> Bool, rolloutCacheURL: URL? = nil,
                         indexedRollouts: (() -> [String: String])? = nil,
                         onConfigured: ([DiscoveredProject]) -> Void = { _ in }) -> [DiscoveredProject] {
        discover(i, services: .live, isCancelled: isCancelled, rolloutCacheURL: rolloutCacheURL, indexedRollouts: indexedRollouts, onConfigured: onConfigured)
    }

    static func discover(_ i: Inputs, services: Services, isCancelled: @escaping () -> Bool,
                         rolloutCacheURL: URL? = nil, indexedRollouts: (() -> [String: String])? = nil,
                         onConfigured: ([DiscoveredProject]) -> Void = { _ in }) -> [DiscoveredProject] {
        guard services.gitAvailable, !isCancelled() else { onConfigured([]); return [] }
        let paths = CleanupDiscoveryPaths(home: i.home, isLocal: services.isLocal)
        let claude = paths.expandingHome(i.claudeDir)
        let codex = paths.expandingHome(i.codexHome).flatMap { paths.permittedPath($0) }
        var configured: [Candidate] = []

        for (origin, roots) in [(ProjectOrigin.servers, i.serverPaths), (.diskFolders, i.diskFolders), (.userFolders, i.userFolders)] {
            for root in roots {
                guard !isCancelled() else { onConfigured([]); return [] }
                guard let expanded = paths.expandingHome(root), let directory = paths.directory(expanded, allowSymlinks: true) else {
                    continue
                }
                configured += ProjectsCore.configuredCloneCandidates([directory.path]).map { Candidate(path: $0, origin: origin) }
            }
        }

        if let claude {
            let directory = URL(fileURLWithPath: claude, isDirectory: true)
            for location in [directory.deletingLastPathComponent(), directory] {
                if let (_, json) = readJSON(location.appendingPathComponent(".claude.json"), paths: paths, services: services),
                   let projects = json as? [String: Any], let entries = projects["projects"] as? [String: Any] {
                    configured += entries.keys.map { Candidate(path: $0, origin: .claudeConfig) }
                }
            }
        }
        if let codex, let url = metadataFile(URL(fileURLWithPath: codex + "/config.toml"), paths: paths),
           let data = services.read(url, metadataLimit), data.count < metadataLimit,
           let toml = String(data: data, encoding: .utf8) {
            configured += codexConfigPaths(toml).map { Candidate(path: $0, origin: .codexConfig) }
        }

        var resolvedPaths: [String: String] = [:]
        let explicit = CleanupTiming.measure("configured projects") {
            resolve(configured, paths: paths, services: services, resolvedPaths: &resolvedPaths, isCancelled: isCancelled)
        }
        onConfigured(explicit)
        var history: [Candidate] = []
        if let claude {
            history += claudeHistory(claude + "/projects", paths: paths, services: services, isCancelled: isCancelled)
        }
        if let codex {
            if let rolloutCacheURL, !isCancelled() { loadRolloutCache(rolloutCacheURL) }
            let indexed = indexedRollouts?()
            history += CleanupTiming.measure("Codex rollout discovery") {
                ["sessions", "archived_sessions"].flatMap {
                    codexHistory(codex + "/" + $0, paths: paths, services: services, indexed: indexed, isCancelled: isCancelled)
                }
            }
            if let rolloutCacheURL, !isCancelled() { saveRolloutCache(rolloutCacheURL, codex: codex) }
        }
        history += editorCandidates(paths: paths, services: services, isCancelled: isCancelled)
        history += jetBrainsCandidates(paths: paths, services: services, isCancelled: isCancelled)
        let discovered = resolve(history, paths: paths, services: services, resolvedPaths: &resolvedPaths, isCancelled: isCancelled)
        guard !isCancelled() else { return [] }
        var merged = Dictionary(uniqueKeysWithValues: explicit.map { ($0.repoRoot, $0) })
        for var project in discovered {
            if let old = merged[project.repoRoot] {
                project.origins.formUnion(old.origins)
                project.lastOpened = [old.lastOpened, project.lastOpened].compactMap { $0 }.max()
            }
            merged[project.repoRoot] = project
        }
        return merged.values.sorted(by: mostRecentFirst)
    }

    private static func resolve(_ candidates: [Candidate], paths: CleanupDiscoveryPaths, services: Services,
                                resolvedPaths: inout [String: String],
                                isCancelled: @escaping () -> Bool) -> [DiscoveredProject] {
        var byPath: [String: DiscoveredProject] = [:]
        var aliases = Set<String>()
        for candidate in candidates {
            guard !isCancelled() else { return [] }
            guard let path = paths.directory(candidate.path, allowSymlinks: true)?.path else { continue }
            if path != candidate.path { aliases.insert(path) }
            if var existing = byPath[path] {
                existing.origins.insert(candidate.origin)
                existing.lastOpened = [existing.lastOpened, candidate.date].compactMap { $0 }.max()
                byPath[path] = existing
            } else {
                byPath[path] = .init(repoRoot: path, origins: [candidate.origin], lastOpened: candidate.date)
            }
        }

        let order = byPath.values.sorted(by: mostRecentFirst)
        let unresolved = order.map(\.repoRoot).filter { resolvedPaths[$0] == nil }
        var directChildren: [String: String] = [:]
        let first = unresolved.filter { candidate in
            let parent = (candidate as NSString).deletingLastPathComponent
            guard !isCancelled(), byPath[parent] != nil, !aliases.contains(candidate) else { return true }
            var marker = stat()
            guard lstat(candidate + "/.git", &marker) != 0, errno == ENOENT else { return true }
            directChildren[candidate] = parent
            return false
        }
        func checkout(_ candidate: String) -> String? {
            guard let top = services.git(["rev-parse", "--show-toplevel"], candidate) else { return nil }
            return paths.directory(removingFinalNewline(top), allowSymlinks: true)?.path
        }
        var checkouts = lookup(first, parallel: services.parallelGit, isCancelled: isCancelled, read: checkout)
        let remaining = unresolved.filter { candidate in
            guard !isCancelled(), let parent = directChildren[candidate] else { return false }
            var childInfo = stat(), parentInfo = stat()
            guard checkouts[parent] == parent,
                  stat(candidate, &childInfo) == 0, stat(parent, &parentInfo) == 0,
                  childInfo.st_dev == parentInfo.st_dev else { return true }
            checkouts[candidate] = parent
            return false
        }
        checkouts.merge(lookup(remaining, parallel: services.parallelGit, isCancelled: isCancelled, read: checkout)) {
            current, _ in current
        }
        let mainByCheckout = lookup(Array(Set(checkouts.values)).sorted(), parallel: services.parallelGit, isCancelled: isCancelled) { checkout in
            guard let list = services.git(["worktree", "list", "--porcelain", "-z"], checkout),
                  let main = mainCheckout(list) else { return nil }
            return paths.directory(main, allowSymlinks: true)?.path
        }
        for (candidate, checkout) in checkouts { resolvedPaths[candidate] = mainByCheckout[checkout] }
        var projects: [String: DiscoveredProject] = [:]
        for candidate in order {
            guard !isCancelled() else { return [] }
            guard let main = resolvedPaths[candidate.repoRoot] else { continue }
            if var existing = projects[main] {
                existing.origins.formUnion(candidate.origins)
                if let date = candidate.lastOpened, existing.lastOpened.map({ $0 < date }) ?? true {
                    existing.lastOpened = date
                }
                projects[main] = existing
            } else {
                projects[main] = .init(repoRoot: main, origins: candidate.origins, lastOpened: candidate.lastOpened)
            }
        }
        return isCancelled() ? [] : projects.values.sorted(by: mostRecentFirst)
    }

    private static func lookup(_ keys: [String], parallel: Bool, isCancelled: @escaping () -> Bool,
                               read: (String) -> String?) -> [String: String] {
        let workers = min(keys.count, parallel ? CleanupLimits.progressiveWorkers : 1)
        guard workers > 0 else { return [:] }
        let lock = NSLock()
        var results: [String: String] = [:]
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            for index in stride(from: worker, to: keys.count, by: workers) {
                guard !isCancelled() else { return }
                let key = keys[index]
                if let result = WorktreeGit.withCancellation(isCancelled, { read(key) }) {
                    lock.withLock { results[key] = result }
                }
            }
        }
        return results
    }

    private static func mostRecentFirst(_ lhs: DiscoveredProject, _ rhs: DiscoveredProject) -> Bool {
        let left = lhs.lastOpened ?? .distantPast
        let right = rhs.lastOpened ?? .distantPast
        return left == right ? lhs.repoRoot < rhs.repoRoot : left > right
    }

    private static func mainCheckout(_ list: String) -> String? {
        let fields = list.split(separator: "\0", omittingEmptySubsequences: false).prefix { !$0.isEmpty }
        guard let first = fields.first, first.hasPrefix("worktree "), !fields.contains("bare") else { return nil }
        return String(first.dropFirst("worktree ".count))
    }

    private static func removingFinalNewline(_ string: String) -> String {
        string.hasSuffix("\n") ? String(string.dropLast()) : string
    }

    private static func codexConfigPaths(_ toml: String) -> [String] {
        let pattern = #"(?m)^\h*\[projects\.(?:"((?:[^"\\\r\n]|\\.)*)"|'([^'\r\n]+)')\]\h*(?:#[^\r\n]*)?\r?$"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: toml, range: NSRange(toml.startIndex..., in: toml)).compactMap { match in
            if let literal = Range(match.range(at: 2), in: toml) { return String(toml[literal]) }
            guard let quoted = Range(match.range(at: 1), in: toml) else { return nil }
            // TOML and JSON share the escapes used by normal filesystem paths.
            let value = Data(("\"" + toml[quoted] + "\"").utf8)
            return try? JSONDecoder().decode(String.self, from: value)
        }
    }

    private static func claudeHistory(_ root: String, paths: CleanupDiscoveryPaths, services: Services,
                                      isCancelled: () -> Bool) -> [Candidate] {
        var result: [Candidate] = []
        for project in paths.children(root) {
            guard !isCancelled() else { return [] }
            guard let directory = paths.directory(project.path) else { continue }
            let newest = paths.children(directory.path).filter { $0.pathExtension == "jsonl" }
                .compactMap { paths.datedFile($0.path) }.sorted(by: newestFileFirst).first
            let path = newest.flatMap { transcriptCWD($0.url, claude: true, services: services) }
                ?? decodeClaudeDirectory(directory.lastPathComponent, paths: paths, isCancelled: isCancelled)
            if let path {
                result.append(.init(path: path, origin: .claudeHistory, date: newest?.date ?? modificationDate(directory)))
            }
        }
        return result
    }

    private static func codexHistory(_ root: String, paths: CleanupDiscoveryPaths, services: Services,
                                     indexed: [String: String]?, isCancelled: () -> Bool) -> [Candidate] {
        guard let directory = paths.directory(root),
              let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        else { return [] }
        // Stream only the first record. Retain one date per cwd instead of sorting every rollout.
        var rollouts: [String] = []
        for case let file as URL in files {
            guard !isCancelled() else { return [] }
            if let info = try? file.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
               info.isSymbolicLink == true || (info.isDirectory == true && paths.directory(file.path) == nil) {
                files.skipDescendants()
                continue
            }
            guard file.lastPathComponent.hasPrefix("rollout-"),
                  file.path.hasSuffix(".jsonl") || file.path.hasSuffix(".jsonl.zst") else { continue }
            rollouts.append(file.path)
        }
        if services.cacheRollouts {
            let prefix = directory.path + "/"
            let live = Set(rollouts)
            rolloutLock.withLock { rolloutCache = rolloutCache.filter { !$0.key.hasPrefix(prefix) || live.contains($0.key) } }
        }
        guard !rollouts.isEmpty else { return [] }
        let workers = min(rollouts.count, services.parallelGit ? CleanupLimits.progressiveWorkers : 1)
        let lock = NSLock()
        var newest: [String: Date] = [:]
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            for index in stride(from: worker, to: rollouts.count, by: workers) {
                guard !isCancelled() else { return }
                let path = rollouts[index]
                var info = stat()
                guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
                let version = RolloutVersion(info)
                let cached = services.cacheRollouts ? rolloutLock.withLock { rolloutCache[path] } : nil
                let cwd: String?
                if let cached, cached.version == version {
                    cwd = cached.cwd
                } else if let project = indexed?[path] {
                    cwd = project
                } else {
                    guard let file = paths.regularFile(path),
                          let data = CleanupTiming.measure("Codex rollout cwd read", { services.read(file, transcriptPrefix) })
                    else { continue }
                    cwd = codexCWD(data)
                    if services.cacheRollouts {
                        rolloutLock.withLock { rolloutCache[path] = .init(version: version, cwd: cwd) }
                    }
                }
                if let cwd, cwd.hasPrefix("/") {
                    lock.withLock { newest[cwd] = max(newest[cwd] ?? .distantPast, version.date) }
                }
            }
        }
        return isCancelled() ? [] : newest.map { Candidate(path: $0.key, origin: .codexHistory, date: $0.value) }
    }

    private static func transcriptCWD(_ file: URL, claude: Bool, services: Services) -> String? {
        guard let data = services.read(file, transcriptPrefix) else { return nil }
        if claude {
            for line in data.split(separator: 10, omittingEmptySubsequences: false) {
                if let record = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                   let cwd = record["cwd"] as? String, cwd.hasPrefix("/") { return cwd }
            }
        } else {
            return codexCWD(data)
        }
        return nil
    }

    private static func codexCWD(_ data: Data) -> String? {
        guard let record = (try? JSONSerialization.jsonObject(with: data[..<(data.firstIndex(of: 10) ?? data.endIndex)])) as? [String: Any],
              record["type"] as? String == "session_meta", let payload = record["payload"] as? [String: Any] else { return nil }
        return payload["cwd"] as? String
    }

    /// The folder name loses separators and punctuation. Accept it only if one existing directory matches.
    private static func decodeClaudeDirectory(_ name: String, paths: CleanupDiscoveryPaths,
                                              isCancelled: () -> Bool) -> String? {
        guard name.hasPrefix("-"), name.count > 1 else { return nil }
        var pending: [(directory: String, rest: Substring)] = [("/", name.dropFirst())]
        var matches = Set<String>()
        var visited = 0
        while let (directory, rest) = pending.popLast() {
            guard !isCancelled(), visited < 512 else { return nil }
            visited += 1
            // Root is only used to match the first encoded component.
            for child in paths.children(directory) {
                let literal = child.lastPathComponent
                let encoded = String(literal.unicodeScalars.map { scalar in
                    CharacterSet.alphanumerics.contains(scalar) ? Character(scalar) : "-"
                })
                let possibleComponents = literal == encoded ? [literal] : [literal, encoded]
                for component in possibleComponents where !component.isEmpty {
                    guard rest == component || rest.hasPrefix(component + "-"),
                          let folder = paths.directory(child.path, allowSymlinks: true) else { continue }
                    if rest == component {
                        matches.insert(folder.path)
                        if matches.count > 1 { return nil }
                    } else {
                        pending.append((folder.path, rest.dropFirst(component.count + 1)))
                    }
                }
            }
        }
        return matches.first
    }

    private static func editorCandidates(paths: CleanupDiscoveryPaths, services: Services,
                                         isCancelled: () -> Bool) -> [Candidate] {
        var result: [Candidate] = []
        for editor in paths.editors() {
            guard !isCancelled() else { return [] }
            if let workspaces = editor.workspaces {
                for folder in paths.children(workspaces.path) {
                    guard !isCancelled() else { return [] }
                    guard let directory = paths.directory(folder.path),
                          let (_, json) = readJSON(directory.appendingPathComponent("workspace.json"), paths: paths, services: services),
                          let record = json as? [String: Any], let path = localFileURI(record["folder"]) else { continue }
                    result.append(.init(path: path, origin: .editor, date: modificationDate(directory)))
                }
            }
            if let storage = editor.globalStorage,
               let (url, json) = readJSON(storage.appendingPathComponent("storage.json"), paths: paths, services: services),
               let record = json as? [String: Any] {
                result += storagePaths(record).map { .init(path: $0, origin: .editor, date: modificationDate(url)) }
            }
        }
        return result
    }

    private static func storagePaths(_ record: [String: Any]) -> Set<String> {
        var paths = Set<String>()
        if let associations = record["profileAssociations"] as? [String: Any],
           let workspaces = associations["workspaces"] as? [String: Any] {
            paths.formUnion(workspaces.keys.compactMap { localFileURI($0) })
        }
        func collect(_ value: Any, depth: Int = 0) {
            guard depth < 12 else { return }
            if let objects = value as? [Any] {
                for object in objects { collect(object, depth: depth + 1) }
            } else if let object = value as? [String: Any] {
                for key in ["folder", "folderUri"] {
                    if let path = localFileURI(object[key]) { paths.insert(path) }
                }
                for value in object.values { collect(value, depth: depth + 1) }
            }
        }
        for key in ["windowsState", "backupWorkspaces"] {
            if let value = record[key] { collect(value) }
        }
        return paths
    }

    private static func jetBrainsCandidates(paths: CleanupDiscoveryPaths, services: Services,
                                            isCancelled: () -> Bool) -> [Candidate] {
        let root = paths.home + "/Library/Application Support/JetBrains"
        let limit = 2_000_000
        var candidates: [Candidate] = []
        for ide in paths.children(root) {
            guard !isCancelled() else { return [] }
            let recent = ide.appendingPathComponent("options/recentProjects.xml")
            guard let file = metadataFile(recent, paths: paths),
                  let data = services.read(file, limit), data.count < limit,
                  let xml = String(data: data, encoding: .utf8), !xml.contains("<!DOCTYPE"),
                  let document = try? XMLDocument(xmlString: xml, options: [.nodeLoadExternalEntitiesNever]) else { continue }
            let manager = "/application/component[@name='RecentProjectsManager']"
            let modern = (try? document.nodes(forXPath: manager + "/option[@name='additionalInfo']/map/entry")) ?? []
            let legacy = (try? document.nodes(forXPath: manager + "/option[@name='recentPaths']/list/option")) ?? []
            // The file's modification date applies to the list as a whole, not to individual projects.
            for (nodes, attribute) in [(modern, "key"), (legacy, "value")] {
                for case let entry as XMLElement in nodes {
                    guard !isCancelled() else { return [] }
                    guard let raw = entry.attribute(forName: attribute)?.stringValue else { continue }
                    let macro = "$USER_HOME$"
                    let expanded = raw.hasPrefix(macro + "/") ? paths.home + raw.dropFirst(macro.count) : raw
                    guard expanded.hasPrefix("/") else { continue }
                    let path = expanded.hasSuffix(".ipr") ? (expanded as NSString).deletingLastPathComponent : expanded
                    let info = (try? entry.nodes(forXPath: "value/RecentProjectMetaInfo"))?.first as? XMLElement
                    let date = info?.attribute(forName: "activationTimestamp")?.stringValue
                        .flatMap { Double($0) }.flatMap { $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0 / 1000) : nil }
                    candidates.append(Candidate(path: path, origin: .editor, date: date))
                }
            }
        }
        return candidates
    }

    private static func localFileURI(_ value: Any?) -> String? {
        guard let string = value as? String, let uri = URLComponents(string: string),
              uri.scheme?.lowercased() == "file", uri.host == nil || uri.host == "" || uri.host?.lowercased() == "localhost",
              uri.user == nil, uri.password == nil, uri.port == nil, uri.query == nil, uri.fragment == nil,
              uri.path.hasPrefix("/") else { return nil }
        return uri.path
    }

    private static func readJSON(_ path: URL, paths: CleanupDiscoveryPaths, services: Services) -> (URL, Any)? {
        guard let url = metadataFile(path, paths: paths), let data = services.read(url, metadataLimit),
              data.count < metadataLimit, let value = try? JSONSerialization.jsonObject(with: data) else { return nil }
        return (url, value)
    }

    private static func metadataFile(_ url: URL, paths: CleanupDiscoveryPaths) -> URL? {
        guard let file = paths.regularFile(url.path),
              let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
              size < metadataLimit else { return nil }
        return file
    }

    private static func readPrefix(_ url: URL, limit: Int) -> Data? {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
        #if SWIFT_PACKAGE
        if url.path.hasSuffix(".jsonl.zst") {
            let reader = ZstdReader(handle: file, limits: .init(inputChunk: 32_768))
            var data = Data()
            while !reader.finished && data.count < limit && reader.compressedBytes < limit * 4 {
                guard let chunk = try? reader.read(upTo: 1) else { return nil }
                data.append(chunk.prefix(limit - data.count))
                if data.contains(10) { break }
            }
            return data
        }
        #endif
        return try? file.read(upToCount: limit)
    }

    private static func newestFileFirst(_ a: (url: URL, date: Date), _ b: (url: URL, date: Date)) -> Bool {
        a.date == b.date ? a.url.path < b.url.path : a.date > b.date
    }

    private static func modificationDate(_ url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }
}

/// Shared discovery rules for projects and agent/editor storage. Cleanup actions recheck paths separately.
struct CleanupDiscoveryPaths {
    struct EditorStorage {
        let name: String
        let workspaces: URL?
        let globalStorage: URL?
    }

    let home: String
    let isLocal: (URL) -> Bool
    private let canonicalHome: String
    private let protectedRoots: Set<String>

    init(home: String, isLocal: @escaping (URL) -> Bool = CleanupDiscoveryPaths.isLocal) {
        self.home = Self.normalizedPath(home)
        self.isLocal = isLocal
        canonicalHome = WorktreeCleanupCore.realPath(home)
        let restricted = ["Library/Mobile Documents", "Library/Containers", "Library/Group Containers"]
        protectedRoots = Set([self.home, canonicalHome].flatMap { base in
            restricted.map { (base + "/" + $0).lowercased() }
        })
    }

    static func isLocal(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == true
    }

    func expandingHome(_ path: String) -> String? {
        let value = path.trimmingCharacters(in: .whitespaces)
        if value == "~" { return home }
        if value.hasPrefix("~/") { return home + value.dropFirst() }
        return value.hasPrefix("/") ? value : nil
    }

    func permittedPath(_ path: String, allowSymlinks: Bool = false) -> String? {
        guard path.hasPrefix("/"), !path.contains("\0"), !protected(path) else { return nil }
        let normalized = Self.normalizedPath(path)
        guard !protected(normalized) else { return nil }
        let real = WorktreeCleanupCore.realPath(path)
        guard !protected(real) else { return nil }
        if !allowSymlinks {
            // The OS may spell the home directory itself through a filesystem alias.
            let relativeHomePath = WorktreeCleanupCore.relative(normalized, to: home)
            let expected = normalized == home ? canonicalHome : relativeHomePath.map { canonicalHome + "/" + $0 } ?? normalized
            guard expected == real else { return nil }
        }
        let url = URL(fileURLWithPath: real)
        guard isLocal(url), (try? url.resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem != true else { return nil }
        return real
    }

    private func protected(_ path: String) -> Bool {
        let key = path.lowercased()
        return protectedRoots.contains { Self.contains(key, in: $0) }
    }

    /// Compare against the original spelling without Foundation's rewriting of /private/var to /var.
    private static func normalizedPath(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/") where part != "." {
            if part == ".." { _ = parts.popLast() }
            else { parts.append(part) }
        }
        return "/" + parts.joined(separator: "/")
    }

    static func contains(_ path: String, in root: String) -> Bool {
        path == root || WorktreeCleanupCore.relative(path, to: root) != nil
    }

    func directory(_ path: String, allowSymlinks: Bool = false) -> URL? {
        guard let real = permittedPath(path, allowSymlinks: allowSymlinks),
              allowSymlinks || !isSymlink(path), WorktreeCleanupCore.isDirectory(real) else { return nil }
        return URL(fileURLWithPath: real, isDirectory: true)
    }

    func regularFile(_ path: String) -> URL? {
        guard let real = permittedPath(path), !isSymlink(path), WorktreeCleanupCore.isRegularFile(real) else { return nil }
        return URL(fileURLWithPath: real, isDirectory: false)
    }

    private func isSymlink(_ path: String) -> Bool {
        let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isSymbolicLinkKey])
        return values?.isSymbolicLink == true
    }

    func datedFile(_ path: String) -> (url: URL, date: Date)? {
        guard let url = regularFile(path),
              let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else { return nil }
        return (url, date)
    }

    func children(_ path: String) -> [URL] {
        guard let directory = directory(path) else { return [] }
        return (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
    }

    /// Inspects directory entries incrementally so even a very wide directory respects the budget.
    /// A partial walk can prove recent activity but cannot prove that a tree is old.
    static func newestModification(in root: String, cutoff: Date, excluding: Set<String> = [],
                                   history: Bool = false, isCancelled: () -> Bool) -> Date? {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let rootFD = open(root, flags)
        guard rootFD >= 0 else { return nil }
        defer { close(rootFD) }
        var rootInfo = stat()
        guard fstat(rootFD, &rootInfo) == 0 else { return nil }
        func modified(_ info: stat) -> Date {
            Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
        }

        var newest = modified(rootInfo)
        var remaining = 4096
        func walk(_ fd: Int32, _ path: String, depth: Int) -> Bool {
            guard depth <= 64, let stream = fdopendir(fd) else { close(fd); return false }
            defer { closedir(stream) }
            while newest < cutoff {
                guard !isCancelled() else { return false }
                errno = 0
                guard let entry = readdir(stream) else { return errno == 0 }
                guard let name = withUnsafeBytes(of: entry.pointee.d_name, {
                    String(validatingUTF8: $0.baseAddress!.assumingMemoryBound(to: CChar.self))
                }) else { return false }
                if name == "." || name == ".." { continue }
                guard remaining > 0 else { return false }
                remaining -= 1
                let child = path + "/" + name
                if excluding.contains(child) || (!history && name == ".git") { continue }
                var info = stat()
                guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_dev == rootInfo.st_dev else { return false }
                let type = info.st_mode & S_IFMT
                if history && type != S_IFDIR && type != S_IFREG { return false }
                newest = max(newest, modified(info))
                if type == S_IFDIR, newest < cutoff {
                    let childFD = openat(fd, name, flags)
                    guard childFD >= 0 else { return false }
                    var opened = stat()
                    guard fstat(childFD, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino else {
                        close(childFD)
                        return false
                    }
                    newest = max(newest, modified(opened))
                    guard walk(childFD, child, depth: depth + 1) else { return false }
                }
            }
            return true
        }
        let fd = dup(rootFD)
        guard fd >= 0, walk(fd, root, depth: 0), !isCancelled() else { return nil }
        return newest
    }

    /// Finds compatible storage layouts without requiring known editor names or bundle IDs.
    func editors() -> [EditorStorage] {
        children(home + "/Library/Application Support").compactMap { app in
            let user = app.path + "/User"
            let workspaces = directory(user + "/workspaceStorage")
            let global = directory(user + "/globalStorage")
            guard workspaces != nil || global != nil else { return nil }
            return .init(name: app.lastPathComponent, workspaces: workspaces, globalStorage: global)
        }.sorted { $0.name < $1.name }
    }
}
