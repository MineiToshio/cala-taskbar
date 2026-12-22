import Foundation

/// Shared discovery and execution safeguards for cache sources.
enum CacheSourceSupport {
    static var otherVolume: String {
        calendarText("This cache is on another volume.", "Esta caché está en otro volumen.")
    }

    private static func cacheRoots(_ ctx: CleanupContext) -> [String] {
        [ctx.home + "/.cache", ctx.home + "/Library/Caches", ctx.environment.variables["XDG_CACHE_HOME"]]
            .compactMap { $0.flatMap(absolutePath) }
    }

    static func modelStoragePaths(_ ctx: CleanupContext) -> [String] {
        let variables = ctx.environment.variables
        let known = cacheRoots(ctx).flatMap { root in
            ["huggingface", "lm-studio", "torch", "whisper", "clip"].map { root + "/" + $0 }
        }
        return known + [ctx.home + "/.ollama/models"] + ["HF_HOME", "HF_HUB_CACHE", "TORCH_HOME", "OLLAMA_MODELS"]
            .compactMap { variables[$0].flatMap(absolutePath) }
    }

    /// Independent of which source claims a row or whether model files exist.
    static func protectedDataPaths(_ ctx: CleanupContext) -> [String] {
        let variables = ctx.environment.variables
        let roots = cacheRoots(ctx)
        let hfHomes = [ctx.home + "/.huggingface"] + roots.map { $0 + "/huggingface" } + [variables["HF_HOME"]].compactMap { $0 }
        let paths = [ctx.home + "/.lmstudio/conversations"] + hfHomes.flatMap { [$0 + "/token", $0 + "/stored_tokens"] }
            + roots.map { $0 + "/lm-studio/conversations" } + [variables["HF_TOKEN_PATH"]].compactMap { $0 }
        // Include the physical spelling when a configured parent is a symlink.
        return paths.filter { $0.hasPrefix("/") }.flatMap {
            let url = URL(fileURLWithPath: $0)
            return [$0, WorktreeCleanupCore.realPath($0),
                    WorktreeCleanupCore.realPath(url.deletingLastPathComponent().path) + "/" + url.lastPathComponent]
        }
    }

    /// Match the entries that a tool produces at its cache root. Unknown layouts
    /// stay visible. Never infer ownership from a configured path alone.
    private static let layouts: [String: String] = [
        "pip": "http(-v2)?|selfcheck|wheels",
        "uv": "(archive|builds|interpreter|environments|sdists|wheels|simple|git|flat-index)-v[0-9]+|CACHEDIR[.]TAG|[.]gitignore|[.]lock",
        "npm": "(content|index)-v[0-9]+|tmp",
        "yarn": "v[0-9]+|npm-.+|.+-[0-9a-f]{10,}[.]zip|[.]yarn-metadata[.]json|[.]tmp",
        "pnpm": "v[0-9]+|files|index|index[.]db|links|projects|dir-clone-cache", "bun": ".+@[0-9]+[.].+|[0-9a-f]+[.]npm",
        "go-build": "[0-9a-f]{2}|README|trim[.]txt", "cocoapods": "Pods|Specs|VERSION"
    ]

    static func verifiedDirectories(_ candidates: [String], layout: String, ctx: CleanupContext)
        -> (roots: [String], identities: [String: CleanupFS.Identity]) {
        var roots: [String] = []
        var identities: [String: CleanupFS.Identity] = [:]
        for root in candidates where !ctx.isCancelled() {
            guard !isConfigurationPath(root, ctx), let entries = inventory(root, layout: layout, ctx: ctx) else { continue }
            roots.append(root)
            identities.merge(entries) { previous, _ in previous }
        }
        return (roots, identities)
    }

    static func validated(_ offer: CleanupRow, layout: String, ctx: CleanupContext) -> CleanupRow {
        let (roots, identities) = verifiedDirectories(offer.measureRoots, layout: layout, ctx: ctx)
        var row = offer
        guard roots == row.measureRoots, !identities.contains(where: { path, entry in
            // The modern store records projects with direct symlinks. Never walk their targets.
            guard entry.type == S_IFLNK else { return false }
            return layout != "pnpm" || !roots.contains { (path as NSString).deletingLastPathComponent == $0 + "/projects" }
        }) else {
            row.operation = .none
            row.safety = .showOnly
            row.autoMarkable = false
            return row
        }
        row.identities = identities
        return row
    }

    static func isConfigurationPath(_ root: String, _ ctx: CleanupContext) -> Bool {
        let protected = [".config", ".ssh", ".gnupg", ".aws", ".kube", ".docker", "Library/Keychains",
                         "Library/Preferences", "Library/Application Support"].map { ctx.home + "/" + $0 }
        let relative = WorktreeCleanupCore.relative(root, to: ctx.home) ?? root
        return overlaps(root, any: protected) || relative.split(separator: "/").contains { CleanupFS.protectedCacheName(String($0)) }
    }

    static func acceptsNpmEntry(_ relative: String) -> Bool {
        let name = (relative as NSString).lastPathComponent.lowercased()
        return !name.contains(".sqlite") && ![".db", "-wal", "-shm"].contains(where: name.hasSuffix)
            && !["memory", "settings.json", "auth.json"].contains(name)
    }

    private static func inventory(_ root: String, layout: String, ctx: CleanupContext) -> [String: CleanupFS.Identity]? {
        let pattern = layouts[layout.lowercased()].flatMap { try? NSRegularExpression(pattern: "^(?:" + $0 + ")$") }
        return CleanupFS.cacheInventory(root, ctx) { relative, entry in
            guard entry.type == S_IFDIR || entry.type == S_IFREG || entry.type == S_IFLNK else { return false }
            if layout == "npm", !acceptsNpmEntry(relative) { return false }
            if layout == "xcode" { return true } // The caller selects individual cache leaves.
            let components = relative.split(separator: "/")
            let name = String(components[0])
            guard let pattern else { return false }
            let range = NSRange(name.startIndex..., in: name)
            guard pattern.firstMatch(in: name, range: range)?.range == range else { return false }
            if layout == "pnpm", name == "index.db" {
                return components.count == 1 && entry.type == S_IFREG
            }
            if layout == "yarn", name.range(of: #"^v[0-9]+$"#, options: .regularExpression) != nil {
                // Classic puts package entries inside the version directory.
                if components.count == 1 { return entry.type == S_IFDIR }
                return components[1].hasPrefix("npm-")
            }
            if layout == "pip" {
                if entry.type == S_IFDIR { return true }
                let leaf = String(components.last!)
                switch name {
                case "wheels": return components.count > 1 && (leaf.hasSuffix(".whl") || leaf == "origin.json")
                default:
                    let hash = leaf.hasSuffix(".body") ? String(leaf.dropLast(5)) : leaf
                    return hash.count >= 32 && hash.allSatisfy(\.isHexDigit)
                }
            }
            if components.count == 1 && entry.type != S_IFDIR {
                switch layout {
                case "go-build": return ["README", "trim.txt"].contains(name)
                case "bun": return name.hasSuffix(".npm")
                case "yarn": return name.hasSuffix(".zip") || name == ".yarn-metadata.json"
                default: return ["CACHEDIR.TAG", ".gitignore", ".lock", "VERSION", "db.db", "README"].contains(name)
                }
            }
            return true
        }
    }

    static func absolutePath(_ value: String) -> String? {
        let parts = value.split(separator: "/")
        guard value.hasPrefix("/"), !parts.isEmpty, !value.utf8.contains(0),
              parts.allSatisfy({ $0 != "." && $0 != ".." }) else { return nil }
        return "/" + parts.joined(separator: "/")
    }

    static func contains(_ path: String, in root: String) -> Bool {
        let path = path.precomposedStringWithCanonicalMapping.lowercased()
        let root = root.precomposedStringWithCanonicalMapping.lowercased()
        return path == root || path.hasPrefix(root + "/")
    }

    static func overlaps(_ path: String, any roots: [String]) -> Bool {
        roots.contains { contains(path, in: $0) || contains($0, in: path) }
    }

    static func isRealDirectory(_ path: String) -> Bool {
        guard let path = absolutePath(path) else { return false }
        // Inspect every component so redirecting a parent cannot expose its target.
        var current = ""
        for part in path.split(separator: "/") {
            current += "/" + part
            let attributes = try? FileManager.default.attributesOfItem(atPath: current)
            guard attributes?[.type] as? FileAttributeType == .typeDirectory else { return false }
        }
        return true
    }

    static func children(_ path: String) -> [String] {
        guard isRealDirectory(path) else { return [] }
        return ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted()
    }

    static func checkUsage(_ rows: [CleanupRow], _ ctx: CleanupContext) -> [CleanupRow] {
        guard !ctx.deferChecks else { return rows }
        return rows.map { offer in
            guard offer.isSelectable else { return offer }
            var row = offer
            var firstProblem: String?
            let available = row.measureRoots.filter { root in
                let problem: String
                if let busy = ctx.busyPaths(for: root) {
                    guard busy.contains(where: { contains($0, in: root) }) else { return true }
                    problem = calendarText("The folder is in use.", "La carpeta está en uso.")
                } else {
                    problem = calendarText("Could not verify which files are in use.", "No se pudo verificar qué archivos están en uso.")
                }
                if firstProblem == nil { firstProblem = problem }
                return false
            }
            guard available != row.measureRoots else { return row }
            if !available.isEmpty, case let .emptyContents(_, keep) = row.operation {
                row.paths = available
                row.measureRoots = available
                row.operation = .emptyContents(roots: available, keep: keep)
            } else { row.blockedReason = firstProblem }
            return row
        }
    }

    static func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? {
        guard !ctx.isCancelled() else { return nil }
        guard let bytes = DiskEstimate.reclaimableIfComplete(roots: row.measureRoots, excluding: row.measureExcluding, isCancelled: ctx.isCancelled) else { return nil }
        return ctx.isCancelled() ? nil : .init(bytes: bytes, kind: .exact)
    }

    /// Compare only deletable entries. A browser's profile markers are checked separately.
    static func matchesOfferedInventory(_ current: CleanupRow, _ offered: CleanupRow) -> Bool {
        let roots = current.measureRoots.filter { offered.measureRoots.contains($0) }
        guard !roots.isEmpty, roots.allSatisfy({ offered.identities[$0] != nil && current.identities[$0] == offered.identities[$0] }) else {
            return false
        }
        let prefixes = roots.map { $0 + "/" }
        return current.identities.allSatisfy { path, identity in
            !prefixes.contains(where: { path.hasPrefix($0) }) || offered.identities[path] == identity
        }
    }

    static func changedInventory(_ row: CleanupRow) -> CleanupRunResult {
        .init(rowID: row.id, done: false,
              problems: [tx("\(row.title): the cache changed since the scan and was kept.",
                            "\(row.title): la caché cambió desde el análisis, no se borró.")], deletionWasBlocked: true)
    }

    static func perform(_ row: CleanupRow, fresh rows: [CleanupRow], ctx: CleanupContext,
                        stopBeforeRemoval: () -> String? = { nil },
                        verifyRoot: (String) -> Bool = { _ in true }) -> CleanupRunResult {
        let fresh = rows.first { $0.id == row.id && $0.source == row.source }
        guard row.isSelectable, let fresh, fresh.isSelectable, !ctx.isCancelled(),
              case let .emptyContents(offered, _) = row.operation,
              case let .emptyContents(eligible, keep) = fresh.operation else {
            let problem = fresh?.blockedReason ?? calendarText("The cache is no longer available.", "La caché ya no está disponible.")
            return .init(rowID: row.id, done: false, problems: [problem])
        }
        let available = Set(eligible)
        let roots = offered.filter { root in
            available.contains(root) && row.identities[root] != nil && row.identities[root] == fresh.identities[root]
        }
        let changed = calendarText("The cache changed.", "La caché cambió.")
        guard !roots.isEmpty else { return .init(rowID: row.id, done: false, problems: [changed]) }
        var context = ctx
        context.approvedEntries = row.identities
        let verifyVersions = row.source == .toolCaches || row.source == .browsers
        let removal = CleanupFS.emptyContentsMeasured(roots: roots, keep: keep, context: context,
                                                      verifyVersions: verifyVersions, stopBeforeRemoval: stopBeforeRemoval, verifyRoot: verifyRoot)
        var problems = removal.problems
        if roots.count < offered.count { problems.append(changed) }
        let retained = Set(offered).subtracting(removal.completed)
        func names(_ paths: Set<String>) -> [String] {
            let prefix = offered.reduce(roots[0]) { $0.commonPrefix(with: $1) }
            let parent = String(prefix.prefix(upTo: prefix.lastIndex(of: "/") ?? prefix.startIndex))
            return paths.map { WorktreeCleanupCore.relative($0, to: parent) ?? $0 }.sorted()
        }
        let partial = !removal.unlinked.isEmpty && !retained.isEmpty
            ? CleanupPartialDeletion(deletedFolders: names(removal.unlinked), keptFolders: names(retained)) : nil
        return .init(rowID: row.id, done: problems.isEmpty, problems: problems, freedBytes: removal.bytes, partialDeletion: partial)
    }
}
