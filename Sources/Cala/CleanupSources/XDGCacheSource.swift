import Foundation

/// Offers individual XDG caches and separates downloaded models from ordinary caches.
struct XDGCacheSource: CleanupSource {
    let id: CleanupSourceID = .xdgCache
    var emptyContents: CacheSourceSupport.EmptyContents = CleanupFS.emptyContents

    static let cacheNames = [
        "pip": "pip", "uv": "uv", "pre-commit": "pre-commit", "node-gyp": "node-gyp",
        "yarn": "Yarn", "pnpm": "pnpm", "bun": "Bun", "deno": "Deno", "go-build": "Go",
        "golangci-lint": "golangci-lint", "typescript": "TypeScript", "prisma": "Prisma",
        "turbo": "Turborepo", "nx": "Nx", "electron": "Electron", "electron-builder": "electron-builder",
        "puppeteer": "Puppeteer", "selenium": "Selenium", "ms-playwright": "Playwright",
        "black": "Black", "ruff": "Ruff", "mypy": "mypy", "pypoetry": "Poetry", "pdm": "PDM",
        "hatch": "Hatch", "matplotlib": "Matplotlib", "fontconfig": "Fontconfig",
        "sccache": "sccache", "bazel": "Bazel", "coursier": "Coursier", "zig": "Zig",
    ]

    func discover(_ ctx: CleanupContext) -> [CleanupRow] {
        guard !ctx.isCancelled() else { return [] }
        let defaultRoot = ctx.home + "/.cache"
        let defaultOllama = ctx.home + "/.ollama/models"
        let modelDirectories = ["huggingface", "torch", "whisper", "clip", "lm-studio"]
        let configuredModelDirectories = ["HF_HOME", "HF_HUB_CACHE", "TORCH_HOME", "OLLAMA_MODELS"].compactMap {
            configuredPath($0, ctx)
        }
        let modelRoots = modelDirectories.map { defaultRoot + "/" + $0 } + configuredModelDirectories + [defaultOllama]
        let root = configuredPath("XDG_CACHE_HOME", ctx).flatMap {
            let path = $0
            return CacheSourceSupport.isRealDirectory(path) &&
                !modelRoots.contains(where: { CacheSourceSupport.contains(path, in: $0) }) ? path : nil
        } ?? defaultRoot
        let hfDefault = root + "/huggingface"
        let hfHome = configuredPath("HF_HOME", ctx) ?? hfDefault
        let hfHub = configuredPath("HF_HUB_CACHE", ctx) ?? hfHome + "/hub"
        let torch = configuredPath("TORCH_HOME", ctx) ?? root + "/torch"
        let ollama = configuredPath("OLLAMA_MODELS", ctx) ?? defaultOllama

        let huggingFaceHomes = hfHome == hfDefault ? [hfHome] : [hfHome, hfDefault]
        let lmStudio = root + "/lm-studio"
        let protectedModelPaths = CacheSourceSupport.protectedDataPaths(ctx)
        let huggingFaceCaches = [hfHub] + huggingFaceHomes.flatMap { home in
            (home == hfHome ? ["xet", "datasets"] : ["hub", "xet", "datasets"]).map { home + "/" + $0 }
        }
        let models: [(key: String, title: String, paths: [String])] = [
            ("huggingface", "Hugging Face", huggingFaceCaches),
            ("torch", "PyTorch", [torch, root + "/torch"]),
            ("whisper", "Whisper", [root + "/whisper"]),
            ("clip", "CLIP", [root + "/clip"]),
            ("lm-studio", "LM Studio", [lmStudio + "/models"]),
            ("ollama", "Ollama", [ollama]),
        ]
        let reserved = huggingFaceHomes + [lmStudio, ollama, defaultOllama] + models.flatMap(\.paths) + protectedModelPaths
        var claimed = ctx.claimed + [ollama, defaultOllama]

        var rows = CacheSourceSupport.children(root).compactMap { name -> CleanupRow? in
            let path = root + "/" + name
            guard !ctx.isCancelled(), CacheSourceSupport.isRealDirectory(path),
                  !CacheSourceSupport.overlaps(path, any: claimed + reserved) else { return nil }
            let title = Self.cacheNames[name.lowercased()]
            // When the two cache roots coincide, AppCacheSource owns app and browser folders.
            if CacheSourceSupport.contains(root, in: ctx.home + "/Library/Caches"), title == nil { return nil }
            return row(key: name, source: .xdgCache, title: title ?? name,
                       detail: title == nil
                           ? calendarText("Cala doesn't recognize this folder.", "Cala no reconoce esta carpeta.")
                           : calendarText("The tool rebuilds this cache as needed.", "La herramienta regenera esta caché cuando la necesita."),
                       paths: [path], safety: title == nil ? .review : .safe,
                       recognized: title != nil, ctx: ctx)
        }
        for model in models where !ctx.isCancelled() {
            var paths: [String] = []
            for path in model.paths {
                let exclusions = model.key == "ollama" ? ctx.claimed : claimed + protectedModelPaths
                guard CacheSourceSupport.isRealDirectory(path),
                      !CacheSourceSupport.overlaps(path, any: exclusions + paths) else { continue }
                paths.append(path)
            }
            guard !paths.isEmpty else { continue }
            let isOllama = model.key == "ollama"
            rows.append(row(key: model.key, source: .aiModels, title: model.title,
                            detail: isOllama
                                ? calendarText("Use ollama rm to remove a model.", "Usa ollama rm para quitar un modelo.")
                                : calendarText("Model files and related data.", "Archivos de modelos y datos asociados."),
                            paths: paths, safety: .showOnly, recognized: true, ctx: ctx))
            claimed += paths
        }
        return CacheSourceSupport.checkUsage(rows, ctx)
    }

    func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? {
        CacheSourceSupport.measure(row, ctx)
    }

    func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult {
        CacheSourceSupport.perform(row, fresh: discover(ctx), ctx: ctx, emptyContents: emptyContents)
    }

    private func configuredPath(_ key: String, _ ctx: CleanupContext) -> String? {
        let protectedHome = ["Library", "Documents", "Desktop", "Downloads", ".Trash"].map { ctx.home + "/" + $0 }
        let protectedSystem = ["/Applications", "/System", "/Library", "/usr", "/bin", "/sbin"]
        guard let value = ctx.environment.variables[key],
              let path = CacheSourceSupport.absolutePath(value),
              !CacheSourceSupport.contains(ctx.home, in: path),
              !CacheSourceSupport.overlaps(path, any: protectedSystem) else { return nil }
        // This specific shared cache root can be enumerated by XDG. A model override
        // pointing at another app's Library data must not turn it into a model cache.
        if key == "XDG_CACHE_HOME", path.caseInsensitiveCompare(ctx.home + "/Library/Caches") == .orderedSame { return path }
        guard !CacheSourceSupport.overlaps(path, any: protectedHome) else { return nil }
        return path
    }

    private func row(key: String, source: CleanupSourceID, title: String, detail: String, warning: String? = nil,
                     paths: [String], safety: CleanupSafety, recognized: Bool, ctx: CleanupContext) -> CleanupRow {
        let sameVolume = paths.allSatisfy(ctx.sameVolumeAsHome)
        let level = sameVolume && recognized ? safety : .showOnly
        let offer = CleanupRow(id: source.rawValue + ":" + key, source: source, title: title, detail: detail,
                          warning: warning, paths: paths, measureRoots: paths, safety: level,
                          recognized: recognized, autoMarkable: level == .safe && recognized,
                          blockedReason: sameVolume ? nil : CacheSourceSupport.otherVolume,
                          operation: level == .showOnly ? .none : .emptyContents(roots: paths, keep: []),
                          revealPath: paths.first)
        return CacheSourceSupport.validated(offer, layout: key, ctx: ctx)
    }
}

/// Shared discovery and execution safeguards for cache sources.
enum CacheSourceSupport {
    typealias EmptyContents = ([String], [String], CleanupContext) -> [String]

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
        "npm": "(content|index)-v[0-9]+|tmp", "npx": "[0-9a-f]+",
        "yarn": "v[0-9]+|npm-.+|.+-[0-9a-f]{10,}[.]zip|[.]yarn-metadata[.]json|[.]tmp",
        "pnpm": "v[0-9]+|files|index", "bun": ".+@[0-9]+[.].+|[0-9a-f]+[.]npm",
        "go-build": "[0-9a-f]{2}|README|trim[.]txt", "go-mod": "cache|.+[.].+",
        "cargo": ".+-[0-9a-f]{16}", "gradle": "[0-9]+([.][0-9]+)+|modules-[0-9.]+|jars-[0-9]+|transforms-[0-9]+|journal-[0-9]+|CACHEDIR[.]TAG",
        "brew": "downloads|api|Cask|Formula|.+[.]bottle([.].+)?[.]tar[.]gz",
        "cocoapods": "Pods|Specs|VERSION", "pypoetry": "artifacts|cache",
        "pre-commit": "repo[a-z0-9_]+|db[.]db|README|[.]lock",
        "ms-playwright": "(chromium|chromium_headless_shell|firefox|webkit|ffmpeg)-[0-9]+|[.]links",
        "node-gyp": "[0-9]+[.][0-9]+[.][0-9]+", "ruff": "[0-9]+[.][0-9]+[.][0-9]+|CACHEDIR[.]TAG|[.]gitignore",
        "torch": "hub|kernels", "whisper": ".+[.]pt", "clip": ".+[.]pt",
        "lm-studio": "[^/]+", "huggingface": "(models|datasets|spaces)--.+|[.]locks|version[.]txt"
    ]

    static func validated(_ offer: CleanupRow, layout: String, ctx: CleanupContext) -> CleanupRow {
        guard offer.operation != .none else { return offer }
        var row = offer
        var identities: [String: CleanupFS.Identity] = [:]
        for root in row.measureRoots {
            let verifiedLayout: Bool
            switch row.operation {
            case .commands: verifiedLayout = true
            default: verifiedLayout = ["pip", "browser", "xcode"].contains(layout)
            }
            let entries = verifiedLayout && !isConfigurationPath(root, ctx) ? inventory(root, layout: layout, ctx: ctx) : nil
            let allowsLinks: Bool
            switch row.operation {
            case .commands: allowsLinks = false
            default: allowsLinks = true
            }
            guard let entries, allowsLinks || !entries.values.contains(where: { $0.type == S_IFLNK }) else {
                row.operation = .none
                row.safety = .showOnly
                row.autoMarkable = false
                row.recognized = false
                row.detail = calendarText("This folder may contain personal data.", "Esta carpeta puede contener datos personales.")
                return row
            }
            identities.merge(entries) { previous, _ in previous }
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

    private static func inventory(_ root: String, layout: String, ctx: CleanupContext) -> [String: CleanupFS.Identity]? {
        let pattern = layouts[layout.lowercased()].flatMap { try? NSRegularExpression(pattern: "^(?:" + $0 + ")$") }
        return CleanupFS.cacheInventory(root, ctx) { relative, entry in
            guard entry.type == S_IFDIR || entry.type == S_IFREG || entry.type == S_IFLNK else { return false }
            if layout == "browser" || layout == "xcode" { return true } // The caller selects individual cache leaves.
            let components = relative.split(separator: "/")
            let name = String(components[0])
            if layout == "lm-studio" {
                return entry.type == S_IFDIR || (components.count >= 2 && relative.lowercased().hasSuffix(".gguf"))
            }
            if layout == "huggingface", root.hasSuffix("/xet") || root.hasSuffix("/datasets") {
                return name.hasPrefix("https___") || name.contains("___")
            }
            guard let pattern else { return false }
            let range = NSRange(name.startIndex..., in: name)
            guard pattern.firstMatch(in: name, range: range)?.range == range else { return false }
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
                case "whisper", "clip": return entry.type == S_IFREG
                case "go-build": return ["README", "trim.txt"].contains(name)
                case "bun": return name.hasSuffix(".npm")
                case "yarn": return name.hasSuffix(".zip") || name == ".yarn-metadata.json"
                case "huggingface": return name == "version.txt"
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
        guard rows.contains(where: { $0.isSelectable }) else { return rows }
        let busy = ctx.busyPaths()
        return rows.map { offer in
            guard offer.isSelectable else { return offer }
            var row = offer
            if let busy {
                if busy.contains(where: { path in row.measureRoots.contains { contains(path, in: $0) } }) {
                    row.blockedReason = calendarText("The folder is in use.", "La carpeta está en uso.")
                }
            } else {
                row.blockedReason = calendarText("Could not verify which files are in use.", "No se pudo verificar qué archivos están en uso.")
            }
            return row
        }
    }

    static func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? {
        guard !ctx.isCancelled() else { return nil }
        let bytes = CleanupMeasure.exact(row.measureRoots, excluding: row.measureExcluding, isCancelled: ctx.isCancelled)
        return ctx.isCancelled() ? nil : .init(bytes: bytes, kind: .exact)
    }

    static func perform(_ row: CleanupRow, fresh rows: [CleanupRow], ctx: CleanupContext,
                        emptyContents: EmptyContents) -> CleanupRunResult {
        let fresh = rows.first { $0.id == row.id && $0.source == row.source }
        guard row.isSelectable, let fresh, fresh.isSelectable, !ctx.isCancelled(),
              case let .emptyContents(offered, _) = row.operation,
              case let .emptyContents(eligible, keep) = fresh.operation else {
            let problem = fresh?.blockedReason ?? calendarText("The cache is no longer available.", "La caché ya no está disponible.")
            return .init(rowID: row.id, done: false, problems: [problem])
        }
        let offeredPaths = Set(offered)
        let roots = eligible.filter { offeredPaths.contains($0) }
        guard roots.allSatisfy({ row.identities[$0] != nil && row.identities[$0] == fresh.identities[$0] }),
              fresh.identities.allSatisfy({ row.identities[$0.key] == $0.value || !CacheSourceSupport.overlaps($0.key, any: roots) }) else {
            return .init(rowID: row.id, done: false, problems: [calendarText("The cache changed.", "La caché cambió.")])
        }
        guard !roots.isEmpty, ctx.busyPaths() != nil else {
            return .init(rowID: row.id, done: false,
                         problems: [calendarText("The cache could not be verified.", "No se pudo verificar la caché.")])
        }
        var context = ctx
        context.approvedEntries = row.identities
        let problems = emptyContents(roots, keep, context)
        return .init(rowID: row.id, done: problems.isEmpty, problems: problems)
    }
}
