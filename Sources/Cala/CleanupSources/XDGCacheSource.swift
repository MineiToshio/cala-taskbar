import Foundation

/// Offers individual XDG caches and separates downloaded models from ordinary caches.
struct XDGCacheSource: CleanupSource {
    let id: CleanupSourceID = .xdgCache
    var emptyContents: CacheSourceSupport.EmptyContents = CleanupFS.emptyContents

    private static let cacheNames = [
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
                                : calendarText("Downloaded models and related cache files.", "Modelos descargados y archivos de caché asociados."),
                            warning: isOllama ? nil : calendarText("Downloading them again may take a while.", "Volver a descargarlos puede tardar."),
                            paths: paths, safety: isOllama ? .showOnly : .review, recognized: true, ctx: ctx))
            claimed += paths
        }
        return rows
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
        let level = sameVolume ? safety : .showOnly
        return CleanupRow(id: source.rawValue + ":" + key, source: source, title: title, detail: detail,
                          warning: warning, paths: paths, measureRoots: paths, safety: level,
                          recognized: recognized, autoMarkable: level == .safe && recognized,
                          blockedReason: sameVolume ? nil : CacheSourceSupport.otherVolume,
                          operation: level == .showOnly ? .none : .emptyContents(roots: paths, keep: []),
                          revealPath: paths.first)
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
        guard !roots.isEmpty, ctx.busyPaths() != nil else {
            return .init(rowID: row.id, done: false,
                         problems: [calendarText("The cache could not be verified.", "No se pudo verificar la caché.")])
        }
        let problems = emptyContents(roots, keep, ctx)
        return .init(rowID: row.id, done: problems.isEmpty, problems: problems)
    }
}
