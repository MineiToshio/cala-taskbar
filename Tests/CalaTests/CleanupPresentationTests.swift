import AppKit
import SwiftUI
import XCTest
@testable import Cala

final class CleanupPresentationTests: XCTestCase {
    private let accountID: uid_t = 60_001
    private let root = "/Users/Shared"

    private func accountName(_ uid: uid_t) -> String { "account-\(uid)" }

    private func worktree(_ project: String, _ branch: String, days: Double = 5, bytes: Int64,
                          locked: Bool = false, shared: Bool = true) throws -> WorktreeRow {
        let temporary = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath()
        let identity = try XCTUnwrap(WorktreeDirectoryID.read(temporary.path))
        var node = WorktreeNode(path: "\(root)/\(project)/.claude/worktrees/\(branch)", branch: branch, head: "27b521c",
                                locked: locked, detached: false, identity: identity)
        node.ownershipVerified = true
        node.inMain = true
        node.verdict = locked ? .locked : .cleanMerged
        node.groupVerdict = node.verdict
        node.lastActivity = Date(timeIntervalSinceNow: -days * 86_400)
        node.previewMetadataCount = 0
        return WorktreeRow(repoRoot: "\(root)/\(project)", mainBranch: "main", node: node,
                           agentManaged: true, deleteBytes: bytes,
                           sharedAccess: .init(users: shared ? [accountID] : []))
    }

    private func dependency(_ project: String, _ name: String, days: Double = 5, bytes: Int64,
                            lock: Bool = true, shared: Bool = false) -> CleanupRow {
        let projectPath = "\(root)/\(project)"
        let path = "\(projectPath)/\(name)"
        return CleanupRow(id: "projects:" + path, source: .projects, title: project, detail: name,
                          paths: [path], measureRoots: [path], safety: .review, recognized: true, autoMarkable: false,
                          verificationFailed: !lock, sharedAccess: .init(users: shared ? [accountID] : []),
                          projectName: project, lastUsed: Date(timeIntervalSinceNow: -days * 86_400),
                          dependencyState: lock ? .regenerable : .needsVerification,
                          estimate: .init(bytes: bytes, kind: .upTo), operation: .removeItems([path]),
                          revealPath: projectPath)
    }

    private func fixture() throws -> (CleanupModel, CleanupConfirmation) {
        var busy = try worktree("acme-web", "cleanup-ui", days: 0.085, bytes: 3_690_000_000)
        let process = WorktreeProcessUsage.Owner(
            pid: 8123, name: "git",
            identity: .init(uid: geteuid(), seconds: 1, microseconds: 0, executable: "/usr/bin/git"))
        busy.processOwner = process
        busy.processUsers = [process]
        busy.node.orphanCommits = 2
        busy.node.untrackedPaths = Set(["draft.txt", "notes.md", "demo.json", "new.swift"].map { Data($0.utf8) })
        busy.node.changes = busy.node.untrackedPaths.map {
            WorktreeFileChange(path: String(decoding: $0, as: UTF8.self), status: "??", kind: .unique,
                               matchedRef: nil, added: 0, removed: 0, bytes: 64, fingerprint: "")
        }
        var payments = try worktree("acme-web", "feat/payments", days: 4, bytes: 2_180_000_000)
        payments.sharedAccess.recentUsers = [accountID]
        payments.node.regenerable = ["node_modules", ".next"].map {
            .init(path: payments.id + "/" + $0, kind: $0, verifiedLock: true)
        }
        payments.node.ignoredPaths = Set([".env", ".env.local", "build/signing.p12", "node_modules/index.js", ".next/cache/file"].map { Data($0.utf8) })
        let merged = try worktree("acme-web", "fix/login-redirect", days: 3, bytes: 1_950_000_000)
        var locked = try worktree("notes-app", "offline", days: 6, bytes: 1_250_000_000, locked: true)
        locked.node.lockReason = "offline disk"
        locked.node = WorktreeNode(path: locked.id, branch: nil, head: "27b521c", locked: true, detached: true,
                                  identity: locked.node.identity, inMain: true, ownershipVerified: true,
                                  verdict: .locked, groupVerdict: .locked, lastActivity: locked.node.lastActivity,
                                  lockReason: "offline disk")
        var timeout = try worktree("pixel-api", "chore/deps", bytes: 261_600_000)
        timeout.node.verificationIssue = .init(.status, .timeout)
        var unmerged = try worktree("pixel-api", "feat/search", days: 3, bytes: 4_890_000_000)
        unmerged.node.inMain = false
        unmerged.node.groupVerdict = .clean
        let safe = try worktree("recipes-ios", "fix/crash-on-launch", days: 12, bytes: 2_160_000_000, shared: false)
        var notes = dependency("notes-app", "node_modules", days: 9, bytes: 1_120_000_000)
        let scratch = try CleanupShardFixture()
        defer { try? scratch.remove() }
        for index in 0..<4 { try scratch.write(Data([1]), at: "modules/package-\(index).js") }
        let inventory = try XCTUnwrap(WorktreeCleanupCore.pinnedInventory(scratch.home + "/modules"))
        notes.dependencyFolders = [.init(path: notes.paths[0], kind: "node_modules", verifiedLock: true, pinnedInventory: inventory)]
        let modules = dependency("pixel-api", "node_modules", days: 3, bytes: 1_740_000_000, shared: true)
        let python = dependency("pixel-api", "tools/scraper/.venv", days: 3, bytes: 202_300_000, lock: false, shared: true)
        let web = dependency("recipes-web", "node_modules, .next", days: 2, bytes: 2_050_000_000, shared: true)
        let design = dependency("design-kit", "node_modules", days: 1, bytes: 1_050_000_000)

        let model = CleanupModel(accountName: accountName)
        model.filter = .all
        model.hiddenWorktrees = [root + "/acme-web": ["one": accountID, "two": accountID]]
        model.worktrees = [busy, payments, merged, locked, timeout, unmerged, safe]
        model.rows = [notes, modules, python, web, design]
        let selected = [busy, payments, merged]
        model.actions = Dictionary(uniqueKeysWithValues: selected.map { ($0.id, .delete) })
        model.selected = [notes.id, python.id]
        let confirmation = CleanupConfirmation(offers: [notes, python], worktrees: selected,
                                               total: .init(freed: 8_000_000_000, estimatedFreed: 1_142_300_000), accountName: accountName)
        return (model, confirmation)
    }

    @MainActor
    func testScanIssuesOnlyAppearInAllWhenThereAreProblems() throws {
        try inSpanish {
            let model = CleanupModel()
            XCTAssertTrue(model.progress.loading("programming"))
            XCTAssertFalse(model.progress.loading("scan-issues"))
            model.filter = .all
            XCTAssertTrue(model.visibleSections.isEmpty)

            let problem = WorktreeRepoProblem(repoRoot: "/fixture/acme-web", message: "Git no responde.")
            model.applyWorktreeClassification([], [problem])
            model.filter = .safe
            XCTAssertTrue(model.visibleSections.isEmpty)

            model.filter = .all
            let section = try XCTUnwrap(model.visibleSections.first)
            XCTAssertEqual(model.visibleSections.map(\.id), ["scan-issues"])
            XCTAssertEqual(section.inlineDetail,
                           "Cala no pudo revisar estos proyectos, así que no ofrece sus worktrees. Aquí no se borra nada.")
            let row = try XCTUnwrap(section.children.first)
            XCTAssertEqual(row.title, "acme-web")
            XCTAssertEqual(row.rowStatus?.label, "Sin revisar")
            XCTAssertEqual(row.inlineDetail, problem.message)
            XCTAssertEqual(row.facts.compactMap(\.detail), [problem.message])
            XCTAssertTrue(row.items.isEmpty)

            model.applyWorktreeClassification([], [])
            XCTAssertTrue(model.visibleSections.isEmpty)
        }
    }

    @MainActor
    func testWorktreeDetailsUseFullTitleAndKnownRebuildSize() throws {
        try inSpanish {
            var row = try worktree("acme-web", "feat/payments", bytes: 2_000_000_000)
            row.node.regenerable = [
                .init(path: row.id + "/node_modules", kind: "node_modules", verifiedLock: true)
            ]
            row.node.ignoredPaths = [Data("node_modules/index.js".utf8)]
            XCTAssertTrue(row.cleanupFacts(fullLosses: true).contains { $0.detail == "Se regenera: node_modules" })
            row.node.regenerable[0].previewAllocatedBytes = 1_600_000_000
            let model = CleanupModel()
            model.filter = .all
            model.worktrees = [row, try worktree("acme-web", "main-fix", bytes: 100)]
            let node = try XCTUnwrap(model.visibleSections.flatMap(descendants).first { $0.id == row.id })
            XCTAssertEqual(node.displayTitle, "acme-web › feat/payments")
            XCTAssertTrue(row.cleanupFacts(fullLosses: true).contains { $0.detail == "Se regenera: node_modules · 1,6 GB" })
        }
    }

    @MainActor
    func testDirectionARowStructureShowsOneStatusAndNoRepeatedWarnings() throws {
        try inSpanish {
            let (model, _) = try fixture()
            let sections = model.visibleSections
            let nodes = sections.flatMap(descendants)
            let leaves = nodes.filter { $0.kind == .item }
            XCTAssertEqual(leaves.count, 12)
            XCTAssertTrue(leaves.allSatisfy { $0.status != nil && ($0.inlineDetail != nil) == $0.diagnostic })
            XCTAssertTrue(nodes.filter { $0.kind != .item }.allSatisfy { $0.status == nil && model.expansion.isExpanded($0) })
            XCTAssertEqual(leaves.compactMap { $0.rowSharedAccess?.label(accountName: accountName) }.count, 9)
            XCTAssertEqual(model.hiddenWorktreeFootnote, "2 worktrees son de \(accountName(accountID)). Bórralos desde esa cuenta.")
            XCTAssertEqual(leaves.first { $0.title == "cleanup-ui" }?.status?.label, "En uso: git")
            XCTAssertEqual(leaves.first { $0.title == "feat/payments" }?.status?.label, "Sin copia: .env y 2 más")
            XCTAssertEqual(leaves.first { $0.title == "chore/deps" }?.status?.label, "Bloqueado")
            XCTAssertTrue(leaves.first { $0.title == "chore/deps" }?.facts.contains { $0.label == "Git no responde" } == true)
            XCTAssertEqual(leaves.first { $0.title == "tools/scraper/.venv" }?.status?.label, "Sin lockfile")
            XCTAssertEqual(leaves.first { $0.title == "27b521c" }?.displayTitle, "notes-app › 27b521c")
            XCTAssertEqual(leaves.filter { $0.status?.tone == .ok }.map(\.title), ["fix/crash-on-launch"])
            model.filter = .safe
            XCTAssertEqual(model.visibleSections.flatMap(\.items).map(\.id), [try XCTUnwrap(leaves.first { $0.status?.tone == .ok }).id])
        }
    }

    @MainActor
    func testCompactConfirmationSummarizesSizeLossAndProcessClosure() throws {
        try inSpanish {
            let (_, confirmation) = try fixture()
            XCTAssertEqual(confirmation.title, "¿Liberar ≈ 9,14 GB?")
            let pending = CleanupConfirmation(offers: [], worktrees: [], total: .init(freed: 300_000_000, isProvisional: true))
            XCTAssertEqual(pending.title, "¿Liberar espacio?")
            XCTAssertEqual(confirmation.deletionNotice, "Se borrarán 5 elementos. No irán a la Papelera.")
            XCTAssertEqual(confirmation.recoveryNotice, "Durante 30 días puedes recuperar los cambios y commits de \(confirmation.worktreeCount) worktrees.")
            XCTAssertNil(pending.recoveryNotice)
            XCTAssertEqual(confirmation.lossNotice, "3 tienen archivos sin copia que se perderán.")
            XCTAssertEqual(confirmation.processQuitNotice, "Cala cerrará: git (se puede perder lo no guardado).")

            var row = dependency("sample", "node_modules", bytes: 100)
            row.processUsers = Set(["a", "b", "c", "d", "e"].enumerated().map { index, name in
                WorktreeProcessUsage.Owner(pid: pid_t(8000 + index), name: name,
                    identity: .init(uid: geteuid(), seconds: 1, microseconds: 0, executable: "/fixture/bin/" + name))
            })
            let many = CleanupConfirmation(offers: [row], worktrees: [], total: .init(freed: 100))
            XCTAssertEqual(many.processQuitNotice, "Cala cerrará: a, b, c y 2 más (se puede perder lo no guardado).")
            XCTAssertEqual(many.itemsWithLosses, 1)
        }
    }

    func testCompactConfirmationIncludesDockerAndHistoryAndShowsLossBesideLockOrUse() throws {
        try inSpanish {
            var locked = try worktree("sample", "backup", bytes: 100, locked: true, shared: false)
            locked.node.ignoredPaths = [Data(".env".utf8)]
            var busy = try worktree("sample", "editing", bytes: 100, shared: false)
            busy.observedInUse = true
            busy.node.ignoredPaths = [Data("local.patch".utf8)]
            let volumes = CleanupRow(id: "docker:volumes", source: .docker, title: "Volumes", detail: "",
                                     safety: .review, recognized: true, autoMarkable: false,
                                     estimate: .init(bytes: 100, kind: .reported), operation: .commands([]))
            let codex = CleanupRow(id: "agentHistory:codex:olderThan30Days", source: .agentHistory, title: "Codex",
                                   detail: "", safety: .review, recognized: true, autoMarkable: false,
                                   conversationFilter: .olderThan30Days, estimate: .init(bytes: 100, kind: .exact),
                                   operation: .removeItems(["/fixture/history"]))
            let model = CleanupModel()
            model.filter = .all
            model.rows = [volumes, codex]
            model.worktrees = [locked, busy]
            let leaves = model.visibleSections.flatMap(descendants).filter { $0.item != nil }
            XCTAssertEqual(leaves.filter(\.showsLossLabel).map(\.id).sorted(), [locked.id, busy.id, volumes.id].sorted())
            XCTAssertEqual(leaves.first { $0.id == locked.id }?.rowStatus?.label, "Bloqueado")
            XCTAssertEqual(leaves.first { $0.id == busy.id }?.rowStatus?.label, "En uso")
            XCTAssertEqual(leaves.first { $0.id == codex.id }?.rowStatus?.label, "Sin copia")
            let confirmation = CleanupConfirmation(offers: [volumes, codex], worktrees: [locked, busy], total: .init(freed: 400))
            XCTAssertEqual(confirmation.itemsWithLosses, 4)
            XCTAssertEqual(confirmation.lossNotice, "4 tienen archivos sin copia que se perderán.")
        }
    }

    func testRecentConversationsDetailKeepsTheLast24Hours() throws {
        for (language, text) in [("en", "May include conversations from the last 7 days. The last 24 hours are always kept."),
                                 ("es", "Puede incluir conversaciones de los últimos 7 días. Las últimas 24 horas siempre se conservan.")] {
            inLanguage(language) {
                for filter in AgentConversationFilter.allCases {
                    let row = CleanupRow(id: "agentHistory:claude:" + filter.rawValue, source: .agentHistory, title: "Claude Code",
                                         detail: "", safety: .review, recognized: true, autoMarkable: false,
                                         conversationFilter: filter, estimate: .init(bytes: 100, kind: .exact),
                                         operation: .removeItems(["/fixture/history"]))
                    let recent = row.cleanupFacts.filter { $0.label == tx("Includes recent", "Incluye recientes") }.map(\.detail)
                    XCTAssertEqual(recent, filter.isSafe ? [] : [text])
                }
            }
        }
    }

    func testSameNamedProcessesAreCountedOnceAndListedInDetails() throws {
        try inSpanish {
            func process(_ pid: pid_t, _ name: String, _ executable: String = "/fixture/bin/tool") -> WorktreeProcessUsage.Owner {
                .init(pid: pid, name: name, identity: .init(uid: geteuid(), seconds: 1, microseconds: 0, executable: executable))
            }
            let long = String(repeating: "n", count: 40)
            var modules = dependency("sample", "node_modules", bytes: 100), build = dependency("sample", ".next", bytes: 100)
            modules.processUsers = [process(8002, "node"), process(8001, "node"), process(8003, "vite")]
            build.processUsers = [process(8001, "node"), process(8004, long), process(8005, long)]
            var busy = try worktree("sample", "editing", bytes: 100, shared: false)
            busy.processUsers = [process(8001, "node"), process(8006, "node")]
            busy.processOwner = process(8006, "node")
            let confirmation = CleanupConfirmation(offers: [modules, build], worktrees: [busy], total: .init(freed: 300))
            XCTAssertEqual(confirmation.processQuitNotice,
                           "Cala cerrará: \(String(repeating: "n", count: 29))… (2), node (3), vite (se puede perder lo no guardado).")

            func uses(_ facts: [CleanupStatus]) -> [String?] { facts.filter { $0.kind == .process }.map(\.detail) }
            func closing(_ name: String) -> String { "\(name) está usando esta carpeta. Cala lo cerrará al confirmar." }
            XCTAssertEqual(uses(modules.cleanupFacts), ["node (pid 8001)", "node (pid 8002)", "vite (pid 8003)"].map(closing))
            XCTAssertEqual(uses(busy.cleanupFacts()), ["node (pid 8006)", "node (pid 8001)"].map(closing))
            XCTAssertEqual(Array(modules.cleanupFacts.dropFirst(3)).map(\.label), ["Se regenera"])

            // Nothing is closed when one of them is protected.
            modules.processUsers.insert(process(8007, "helper", "/System/helper"))
            XCTAssertEqual(uses(modules.cleanupFacts),
                           ["En uso por helper. Cala no puede cerrar el proceso de forma segura, así que se conservará este elemento."])
            XCTAssertNil(CleanupConfirmation(offers: [modules], worktrees: [], total: .init(freed: 100)).processQuitNotice)
        }
    }

    func testConfirmationListsEveryTagOfImagesWithSeveral() {
        func images(_ commands: [(tags: [String], id: String?)]) -> CleanupConfirmation {
            let row = CleanupRow(id: "docker:images", source: .docker, title: "Images", detail: "", safety: .review,
                                 recognized: true, autoMarkable: false, estimate: .init(bytes: 100, kind: .upTo),
                                 operation: .commands(commands.map {
                                     .init(executable: "/fake/docker", arguments: ["image", "rm", "--no-prune"] + $0.tags, timeout: 1, imageID: $0.id)
                                 }))
            return CleanupConfirmation(offers: [row], worktrees: [], total: .init(freed: 100))
        }
        inSpanish {
            let single = images([(["sha256:a"], nil)])
            XCTAssertNil(single.imageTagsNotice)
            XCTAssertTrue(single.imageTags.isEmpty)
            let one = images([(["sha256:a"], nil), (["app:1.2", "app:latest"], "sha256:b")])
            XCTAssertEqual(one.imageTagsNotice, "1 imagen de Docker tiene varias etiquetas. Se borrarán todas:")
            XCTAssertEqual(one.imageTags, ["app:1.2, app:latest"])
            let two = images([(["app:1", "app:2"], "sha256:b"), (["db:1", "db:2", "db:3"], "sha256:c")])
            XCTAssertEqual(two.imageTagsNotice, "2 imágenes de Docker tienen varias etiquetas. Se borrarán todas:")
            XCTAssertEqual(two.imageTags, ["app:1, app:2", "db:1, db:2, db:3"])
        }
    }

    func testConfirmationNoticeCountsOnlyMarkedSharedRows() throws {
        try inSpanish {
            let scratch = try CleanupShardFixture()
            defer { try? scratch.remove() }
            let local = dependency("local", "node_modules", bytes: 100)
            let shared = dependency("shared", "node_modules", bytes: 100, shared: true)
            let unmarked = dependency("unmarked", "node_modules", bytes: 100, shared: true)
            let model = CleanupModel(scanContext: scratch.context(), accountName: accountName)
            model.filter = .all
            model.rows = [local, shared, unmarked]
            model.toggleAllSelection()
            XCTAssertEqual(model.selected, [local.id])
            XCTAssertNil(try XCTUnwrap(model.requestRemoval()).sharedNotice)
            model.discardConfirmation()
            model.setSelected(shared.id, true)
            XCTAssertEqual(try XCTUnwrap(model.requestRemoval()).sharedNotice,
                "En carpetas compartidas (1): si \(accountName(accountID)) los está usando, dejarán de funcionarle.")
        }
    }

    func testIgnoredFoldersUsePathBoundariesAndKeepEnvironmentFilesVisible() throws {
        var row = try worktree("acme-web", "feat/payments", bytes: 4000)
        row.node.regenerable = [
            .init(path: row.id + "/vendor/bundle", kind: "Bundler", verifiedLock: true),
            .init(path: row.id + "/node_modules", kind: "node_modules", verifiedLock: true),
            .init(path: row.id + "/venv", kind: "venv")
        ]
        let losses = ["vendor/bundle/gem.rb", "vendor/bundle-notes/draft.txt", "node_modules/pkg/.env.local", "venv/notes.txt"]
        row.node.ignoredPaths = Set(losses.map { Data($0.utf8) })
        XCTAssertEqual(row.ignoredLossSummary.rebuildFolders, ["vendor/bundle"])
        let visible = row.cleanupFacts(fullLosses: true).filter { $0.kind == .loss }.compactMap(\.detail).joined(separator: "\n")
        XCTAssertTrue(visible.contains(losses[1]))
        XCTAssertTrue(visible.contains(losses[2]))
        XCTAssertTrue(visible.contains(losses[3]))
        XCTAssertFalse(visible.contains(losses[0]))
        XCTAssertTrue(row.node.ignoredPaths.contains(Data(losses[0].utf8)))
    }

    func testGeneratedFolderNamesAloneNeverHideWorktreeLosses() throws {
        var row = try worktree("acme-web", "feat/payments", bytes: 4000)
        let paths = ["build/signing.p12", "dist/release-notes.md", ".cache/oauth-token.json", "Caches/db.sqlite",
                     "app/target/keep.sql", "venv/notes.txt", "node_modules_backup/x.js", ".gradle/local.properties"]
        row.node.ignoredPaths = Set(paths.map { Data($0.utf8) })
        XCTAssertEqual(row.ignoredLossSummary.explicitPaths.count, paths.count)
        XCTAssertTrue(row.ignoredLossSummary.rebuildFolders.isEmpty)
        let check = CleanupConfirmation(offers: [], worktrees: [row], total: .init(freed: 4000))
        let visible = try XCTUnwrap(row.cleanupFacts(fullLosses: true).first { $0.kind == .loss }?.detail)
        XCTAssertTrue(visible.contains("build/signing.p12"))
        XCTAssertTrue(visible.contains("8"))
        for path in paths { XCTAssertTrue(visible.contains(path)) }
        row.node.groupVerdict = .locked
        let locked = CleanupConfirmation(offers: [], worktrees: [row], total: .init(freed: 4000))
        XCTAssertEqual(check.itemsWithLosses, 1)
        XCTAssertEqual(locked.lossNotice, check.lossNotice)
    }

    @MainActor
    func testRenderDirectionASnapshots() throws {
        try inSpanish {
            let (model, confirmation) = try fixture()
            let output = FileManager.default.temporaryDirectory.appendingPathComponent("ux-snap-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: output) }
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            var frames: [String: CGRect] = [:]
            let content = CleanupView(model: model,
                                      disk: .init(total: 994_000_000_000, available: 182_000_000_000, purgeable: 0),
                                      recordFrame: { frames[$0] = $1 })
            try render(content, to: output.appendingPathComponent("todos.png"))
            let worktreesTop = try XCTUnwrap(frames["worktrees"]).minY
            XCTAssertLessThan(try XCTUnwrap(frames["hidden-worktrees"]).maxY, 742)
            let privateModel = CleanupModel(accountName: accountName)
            privateModel.filter = .all
            privateModel.worktrees = model.worktrees.map { row in
                var row = row
                row.sharedAccess = .init()
                return row
            }
            var privateWorktrees: CGRect?
            let privateHost = makeHost(CleanupView(model: privateModel,
                disk: .init(total: 994_000_000_000, available: 182_000_000_000, purgeable: 0),
                recordFrame: { if $0 == "worktrees" { privateWorktrees = $1 } }))
            settleLayout(privateHost)
            XCTAssertEqual(try XCTUnwrap(privateWorktrees).minY, worktreesTop, accuracy: 1)
            let node = try XCTUnwrap(model.visibleSections.flatMap(descendants).first { $0.title == "feat/payments" })
            let popoverBackground = Color(nsColor: .windowBackgroundColor)
            try render(content.overlay(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: -1) {
                    CleanupItemDetails(node: node, accountName: accountName).fixedSize(horizontal: false, vertical: true)
                        .background {
                            RoundedRectangle(cornerRadius: 10).fill(popoverBackground)
                            RoundedRectangle(cornerRadius: 10).fill(.white.opacity(0.08))
                        }
                    Image(systemName: "triangle.fill")
                        .rotationEffect(.degrees(180))
                        .foregroundStyle(popoverBackground)
                        .padding(.leading, 48)
                }
                .shadow(color: .black.opacity(0.6), radius: 14, y: 6)
                .padding(.leading, 160)
                .padding(.top, 60)
            }, to: output.appendingPathComponent("popover.png"))
            try render(ZStack(alignment: .top) {
                content
                Color.black.opacity(0.48)
                CleanupConfirmationView(confirmation: confirmation, cancel: {}, confirm: {})
                    .background {
                        let shape = RoundedRectangle(cornerRadius: 12)
                        shape.fill(Color(nsColor: .windowBackgroundColor))
                        shape.fill(.white.opacity(0.045))
                    }
                    .shadow(color: .black.opacity(0.55), radius: 24, y: 12)
                    .padding(.top, 2)
            }, to: output.appendingPathComponent("confirm.png"))
        }
    }

    @MainActor
    func testSafeTabRendersAfterStreamedSectionsAndCardSizes() throws {
        try inSpanish {
            let model = CleanupModel()
            let disk = DiskInfo(total: 494_330_000_000, available: 116_480_000_000, purgeable: 0)
            var frames: [String: CGRect] = [:]
            let host = makeHost(CleanupView(model: model, disk: disk, recordFrame: { frames[$0] = $1 }))
            settleLayout(host)
            XCTAssertTrue(model.visibleSections.isEmpty)
            XCTAssertTrue(model.review.manualCards.allSatisfy(\.updating))

            let browsers = [("Brave", "com.brave.Browser", 90_900_000), ("Chrome", "com.google.Chrome", 2_620_000_000)]
            let caches = browsers.flatMap { name, bundleID, bytes in
                BrowserCacheCategory.allCases.map { category in
                    let path = "/fixture/cache/\(bundleID)/\(category.rawValue)"
                    return CleanupRow(id: "browsers:\(bundleID):\(category.rawValue):default", source: .browsers,
                                      title: name, detail: "", paths: [path], safety: .safe,
                                      recognized: true, autoMarkable: true, requiresClosedApps: [bundleID],
                                      estimate: .init(bytes: Int64(bytes / 2), kind: .exact), operation: .removeItems([path]))
                }
            }
            model.applyOfferSection(.browsers, caches)
            model.applyReviewCards([.init(place: .documents, bytes: 617_300_000)])
            settleLayout(host)
            XCTAssertEqual(model.visibleSections.map(\.id), ["temporary"])
            XCTAssertFalse(model.review.manualCards[1].updating)

            let conversations = CleanupRow(id: "agentHistory:claude:olderThan30Days", source: .agentHistory,
                                           title: "Claude Code", detail: "", paths: ["/fixture/history"],
                                           safety: .review, recognized: true, autoMarkable: false,
                                           conversationFilter: .olderThan30Days,
                                           estimate: .init(bytes: 5_920_000_000, kind: .exact),
                                           operation: .removeItems(["/fixture/history"]))
            model.applyOfferSection(.agentHistory, [conversations])
            model.applyReviewCards([.init(place: .downloads, bytes: 1_760_000_000),
                                    .init(place: .desktop, bytes: 8192), .init(place: .trash, denied: true)])
            settleLayout(host)
            XCTAssertEqual(model.filter, .safe)
            XCTAssertEqual(model.visibleSections.map(\.id), ["temporary", "conversations"])
            XCTAssertEqual(model.review.manualCards.map(\.place), [.downloads, .documents, .desktop, .trash])
            XCTAssertEqual(model.review.manualCards.map(\.bytes), [1_760_000_000, 617_300_000, 8192, nil])
            XCTAssertTrue(model.review.manualCards.allSatisfy { !$0.updating })

            let conversationsFrame = try XCTUnwrap(frames["conversations"])
            let heading = try XCTUnwrap(frames["review-heading"])
            XCTAssertFalse(conversationsFrame.intersects(heading))
            XCTAssertLessThanOrEqual(conversationsFrame.maxY, heading.minY)
            for place in CleanupReview.manualPlaces {
                let tile = try XCTUnwrap(frames[place.rawValue + "-tile"])
                let label = try XCTUnwrap(frames[place.rawValue + "-label"])
                XCTAssertFalse(label.isEmpty)
                XCTAssertTrue(tile.contains(label))
                XCTAssertLessThanOrEqual(heading.maxY, tile.minY)
            }

            let output = FileManager.default.temporaryDirectory.appendingPathComponent("ux-snap-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: output) }
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            try saveSnapshot(host, to: output.appendingPathComponent("seguros-streamed.png"))
        }
    }

    private func descendants(_ root: CleanupNode) -> [CleanupNode] {
        [root] + root.children.flatMap(descendants)
    }

    private func inSpanish(_ body: () throws -> Void) rethrows { try inLanguage("es", body) }

    private func inLanguage(_ language: String, _ body: () throws -> Void) rethrows {
        let previous = appLanguageOverride
        appLanguageOverride = language
        defer { appLanguageOverride = previous }
        try body()
    }

    @MainActor
    private func render<V: View>(_ view: V, to url: URL) throws {
        let host = makeHost(view)
        settleLayout(host)
        try saveSnapshot(host, to: url)
    }

    @MainActor
    private func makeHost<V: View>(_ view: V) -> NSView {
        let size = NSSize(width: 1100, height: 800)
        let host = NSHostingView(rootView: view.environment(\.colorScheme, .dark).frame(width: size.width, height: size.height))
        host.sizingOptions = []
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = NSRect(origin: .zero, size: size)
        return host
    }

    @MainActor
    private func settleLayout(_ host: NSView) {
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        host.layoutSubtreeIfNeeded()
    }

    @MainActor
    private func saveSnapshot(_ host: NSView, to url: URL) throws {
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        XCTAssertEqual(bitmap.size, host.bounds.size)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
    }
}
