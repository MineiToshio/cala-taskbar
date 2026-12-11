import Darwin
import XCTest
@testable import Cala

final class XDGCacheSourceTests: XCTestCase {
    func testProtectedPathsAndUnrecognizedLayoutsAreInformational() throws {
        let f = try CacheSourceFixture()
        try f.file(".config/pip/pip.conf")
        try f.file(".ssh/id_ed25519")
        let ctx = f.context(variables: ["XDG_CACHE_HOME": f.home + "/.config", "TORCH_HOME": f.home + "/.ssh"])
        let rows = XDGCacheSource().discover(ctx)
        XCTAssertEqual(Set(rows.map(\.id)), ["xdgCache:pip", "aiModels:torch"])
        XCTAssertTrue(rows.allSatisfy { !$0.isSelectable && $0.operation == .none })
        for relative in ["pip/wheels/cache/token", "uv/archive-v0/stored_tokens", "pypoetry/virtualenvs/env/bin/python",
                         "pre-commit/repo0123/.git/HEAD", "yarn/v6/package/private.key", "torch/notes.txt"] {
            try f.file(".cache/" + relative)
        }
        let candidates = XDGCacheSource().discover(f.context())
        XCTAssertEqual(candidates.count, 6)
        XCTAssertTrue(candidates.allSatisfy { !$0.isRecommended && !$0.isSelectable })
    }

    func testTokenWithNoShellVariableBlocksPreviouslyApprovedCache() throws {
        let f = try CacheSourceFixture()
        try f.directory(".cache/pip/wheels")
        let source = XDGCacheSource(), ctx = f.context()
        let approved = try XCTUnwrap(source.discover(ctx).first)
        XCTAssertTrue(approved.isSelectable)
        let token = try f.file(".cache/pip/wheels/token")
        XCTAssertFalse(source.perform(approved, ctx).done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: token))
    }

    func testReplacementAtApprovedRootOrFileSurvives() throws {
        for replaceRoot in [true, false] {
            let f = try CacheSourceFixture()
            let path = try f.file(".cache/pip/wheels/pkg.whl")
            let source = XDGCacheSource(), ctx = f.context()
            let row = try XCTUnwrap(source.discover(ctx).first)
            let replaced = replaceRoot ? f.home + "/.cache/pip" : path
            try FileManager.default.moveItem(atPath: replaced, toPath: f.home + "/original")
            try f.file(".cache/pip/wheels/pkg.whl")
            XCTAssertFalse(source.perform(row, ctx).done)
            XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        }
    }

    func testXDGInLibraryCachesYieldsOnlyEligibleModelContentsAndRecognizedTools() throws {
        let fixture = try CacheSourceFixture()
        let root = "Library/Caches"
        let hub = try fixture.directory(root + "/huggingface/hub")
        let models = try fixture.directory(root + "/lm-studio/models")
        let pip = try fixture.directory(root + "/pip")
        for relative in ["huggingface/stored_tokens", "lm-studio/conversations/chat", "com.apple.example/file",
                         "Google/Chrome/file", "unrecognized/file"] {
            try fixture.file(root + "/" + relative)
        }
        let ctx = fixture.context(variables: ["XDG_CACHE_HOME": fixture.home + "/" + root])
        XCTAssertEqual(Set(XDGCacheSource().discover(ctx).flatMap(\.paths)), [hub, models, pip])
    }

    func testRedirectedModelCannotTargetInactiveCacheRootCredentialsOrChats() throws {
        let fixture = try CacheSourceFixture()
        try fixture.directory("custom")
        for root in [".cache/lm-studio/conversations", "Library/Caches/huggingface"] {
            let path = try fixture.directory(root)
            try fixture.file(root + "/token")
            let ctx = fixture.context(variables: ["XDG_CACHE_HOME": fixture.home + "/custom", "TORCH_HOME": path])
            XCTAssertTrue(XDGCacheSource().discover(ctx).filter(\.isSelectable).isEmpty)
        }
    }

    func testOneRowPerSubfolderWithReadableNames() throws {
        let fixture = try CacheSourceFixture()
        let poetry = try fixture.directory(".cache/pypoetry")
        let playwright = try fixture.directory(".cache/ms-playwright")
        let index = try fixture.file(".cache/index")

        let ctx = fixture.context()
        let source = XDGCacheSource(emptyContents: fixture.emptyContents)
        let rows = source.discover(ctx)

        XCTAssertEqual(rows.map(\.paths), [[playwright], [poetry]])
        XCTAssertEqual(rows.map(\.title), ["Playwright", "Poetry"])
        XCTAssertTrue(rows.allSatisfy(\.isRecommended))
        for row in rows { XCTAssertTrue(source.perform(row, ctx).done) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: index))
    }

    func testUnknownShownNeverAuto() throws {
        let fixture = try CacheSourceFixture()
        let unknown = try fixture.directory(".cache/custom data")
        let row = try XCTUnwrap(XDGCacheSource().discover(fixture.context()).first)

        XCTAssertEqual(row.paths, [unknown])
        XCTAssertEqual(row.detail, calendarText("Cala doesn't recognize this folder.", "Cala no reconoce esta carpeta."))
        XCTAssertEqual(row.safety, .showOnly)
        XCTAssertFalse(row.recognized)
        XCTAssertFalse(row.isRecommended)
        XCTAssertFalse(row.isSelectable)
    }

    func testAIModelsWarnAndNeverAuto() throws {
        let fixture = try CacheSourceFixture()
        for key in ["huggingface/hub", "torch", "whisper", "clip", "lm-studio/models"] {
            _ = try fixture.directory(".cache/" + key)
        }
        let rows = XDGCacheSource().discover(fixture.context())

        XCTAssertEqual(Set(rows.map(\.title)), ["Hugging Face", "PyTorch", "Whisper", "CLIP", "LM Studio"])
        for row in rows {
            XCTAssertEqual(row.source, .aiModels)
            XCTAssertEqual(row.warning, calendarText("Downloading them again may take a while.", "Volver a descargarlos puede tardar."))
            XCTAssertEqual(row.safety, .review)
            XCTAssertTrue(row.recognized)
            XCTAssertFalse(row.isRecommended)
        }
    }

    func testHuggingFaceKeepsToken() throws {
        let fixture = try CacheSourceFixture()
        let token = try fixture.file("hf/token")
        let storedTokens = try fixture.file("hf/stored_tokens")
        let unusedHub = try fixture.file("hf/hub/old-model")
        let hubModel = try fixture.file("custom hub/models--org--model/blobs/abcdef")
        let hub = fixture.home + "/custom hub"
        let xet = try fixture.directory("hf/xet")
        let datasets = try fixture.directory("hf/datasets")
        let ctx = fixture.context(variables: ["HF_HOME": fixture.home + "/hf", "HF_HUB_CACHE": hub])
        let source = XDGCacheSource(emptyContents: fixture.emptyContents)
        let row = try XCTUnwrap(source.discover(ctx).first)

        XCTAssertEqual(row.operation, .emptyContents(roots: [hub, xet, datasets], keep: []))
        XCTAssertTrue(source.perform(row, ctx).done)
        XCTAssertFalse(FileManager.default.fileExists(atPath: hubModel))
        for path in [token, storedTokens, unusedHub] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        }
    }

    func testLMStudioOnlyModels() throws {
        let fixture = try CacheSourceFixture()
        let model = try fixture.file(".cache/lm-studio/models/vendor/model.gguf")
        let conversation = try fixture.file(".cache/lm-studio/conversations/chat")
        let ctx = fixture.context()
        let source = XDGCacheSource(emptyContents: fixture.emptyContents)
        let rows = source.discover(ctx)

        XCTAssertEqual(rows.map(\.paths), [[fixture.home + "/.cache/lm-studio/models"]])
        XCTAssertTrue(source.perform(try XCTUnwrap(rows.first), ctx).done)
        XCTAssertFalse(FileManager.default.fileExists(atPath: model))
        XCTAssertTrue(FileManager.default.fileExists(atPath: conversation))
    }

    func testSymlinkSubfolderSkipped() throws {
        let fixture = try CacheSourceFixture()
        let target = try fixture.directory("target")
        _ = try fixture.directory(".cache")
        try FileManager.default.createSymbolicLink(atPath: fixture.home + "/.cache/pip", withDestinationPath: target)

        XCTAssertTrue(XDGCacheSource().discover(fixture.context()).isEmpty)
    }

    func testClaimedSkipped() throws {
        let fixture = try CacheSourceFixture()
        let pip = try fixture.directory(".cache/pip")
        let uv = try fixture.directory(".cache/uv")
        let hub = try fixture.directory(".cache/huggingface/hub")
        let xet = try fixture.directory(".cache/huggingface/xet")
        let rows = XDGCacheSource().discover(fixture.context(claimed: [pip + "/wheels", hub]))

        XCTAssertEqual(rows.map(\.paths), [[uv], [xet]])
    }

    func testXDGCacheHomeRespected() throws {
        let fixture = try CacheSourceFixture()
        let defaultCache = try fixture.directory(".cache/pip")
        let customCache = try fixture.directory("custom cache/uv")
        let torch = try fixture.directory("custom torch")
        let source = XDGCacheSource()
        let redirected = fixture.context(variables: ["XDG_CACHE_HOME": fixture.home + "/custom cache/", "TORCH_HOME": torch])

        XCTAssertEqual(source.discover(redirected).map(\.paths), [[customCache], [torch]])
        let link = fixture.home + "/linked cache"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: fixture.home + "/custom cache")
        for invalid in ["relative", link] {
            XCTAssertEqual(source.discover(fixture.context(variables: ["XDG_CACHE_HOME": invalid])).map(\.paths),
                           [[defaultCache]])
        }
    }

    func testOllamaShowOnly() throws {
        let fixture = try CacheSourceFixture()
        let defaultModels = try fixture.directory(".ollama/models")
        let override = try fixture.directory(".cache/custom-models")
        let source = XDGCacheSource()
        for (variables, path) in [([:], defaultModels), (["OLLAMA_MODELS": override], override)] {
            let ctx = fixture.context(variables: variables)
            let row = try XCTUnwrap(source.discover(ctx).first { $0.id == "aiModels:ollama" })

            XCTAssertEqual(row.revealPath, path)
            XCTAssertEqual(row.measureRoots, [path])
            XCTAssertEqual(row.safety, .showOnly)
            XCTAssertEqual(row.operation, CleanupOperation.none)
            XCTAssertTrue(row.detail.contains("ollama rm"))
            XCTAssertFalse(source.perform(row, ctx).done)
        }
        XCTAssertEqual(source.discover(fixture.context(variables: ["OLLAMA_MODELS": override])).map(\.paths), [[override]])
    }

    func testOtherVolumeIsShowOnly() throws {
        let fixture = try CacheSourceFixture()
        let pip = try fixture.directory(".cache/pip")
        let ctx = fixture.context(sameVolumeAsHome: { $0 != pip })
        let row = try XCTUnwrap(XDGCacheSource().discover(ctx).first)

        XCTAssertEqual(row.measureRoots, [pip])
        XCTAssertEqual(row.safety, .showOnly)
        XCTAssertFalse(row.isSelectable)
    }
}

final class CacheSourceFixture {
    let home: String

    init() throws {
        // Foundation can keep the /var alias on macOS even after resolving a file URL.
        let temporary = FileManager.default.temporaryDirectory
        guard let root = temporary.withUnsafeFileSystemRepresentation({ realpath($0, nil) }) else {
            throw POSIXError(.ENOENT)
        }
        defer { free(root) }
        home = String(cString: root) + "/" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: false)
    }

    deinit { try? FileManager.default.removeItem(atPath: home) }

    @discardableResult
    func directory(_ relative: String) throws -> String {
        let path = home + "/" + relative
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    @discardableResult
    func file(_ relative: String) throws -> String {
        let url = URL(fileURLWithPath: home + "/" + relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: url)
        return url.path
    }

    func context(variables: [String: String] = [:], runningApps: [RunningAppInfo] = [], ownBundleID: String? = nil,
                 busyPaths: @escaping () -> [String]? = { [] }, sameVolumeAsHome: @escaping (String) -> Bool = { _ in true },
                 claimed: [String] = []) -> CleanupContext {
        .init(home: home, environment: .init(path: [], variables: variables), tools: NoTools(), runner: NoTools(),
              runningApps: runningApps, ownBundleID: ownBundleID, busyPaths: busyPaths, projects: [],
              now: Date(), isCancelled: { false }, sameVolumeAsHome: sameVolumeAsHome, claimed: claimed)
    }

    // Exercises the source's deletion plan independently of the shared filesystem shard.
    func emptyContents(_ roots: [String], _ keep: [String], _ ctx: CleanupContext) -> [String] {
        XCTAssertEqual(ctx.home, home)
        let fm = FileManager.default
        do {
            for root in roots {
                guard root.hasPrefix(home + "/") else { return ["Path outside fixture"] }
                for name in try fm.contentsOfDirectory(atPath: root) {
                    let path = root + "/" + name
                    if !keep.contains(path) { try fm.removeItem(atPath: path) }
                }
            }
            return []
        } catch {
            return [error.localizedDescription]
        }
    }

    private struct NoTools: ToolLocating, ToolRunning {
        let developerToolsInstalled = false
        func executable(_ name: String) -> String? { nil }
        func run(_ c: ToolCommand, environment: [String: String], cwd: String, isCancelled: () -> Bool) -> ToolOutput {
            XCTFail("Cache discovery or removal tried to run a tool")
            return .init(status: -1, stdout: "", stderr: "", timedOut: false, launchFailed: true)
        }
    }
}
