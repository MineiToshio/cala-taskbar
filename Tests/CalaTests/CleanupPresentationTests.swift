import AppKit
import SwiftUI
import XCTest
@testable import Cala

final class CleanupPresentationTests: XCTestCase {
    private let alex: uid_t = 60_001
    private let sam: uid_t = 60_002
    private let root = "/Users/Shared"

    private func accountName(_ uid: uid_t) -> String { uid == alex ? "alex" : "sam" }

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
                           agentManaged: true, deleteBytes: bytes, otherLoginUnknown: shared,
                           otherLoginUsers: shared ? [alex] : [])
    }

    private func dependency(_ project: String, _ name: String, days: Double = 5, bytes: Int64,
                            lock: Bool = true, shared: Bool = false) -> CleanupRow {
        let projectPath = "\(root)/\(project)"
        let path = "\(projectPath)/\(name)"
        return CleanupRow(id: "projects:" + path, source: .projects, title: project, detail: name,
                          paths: [path], measureRoots: [path], safety: .review, recognized: true, autoMarkable: false,
                          verificationFailed: !lock, otherLoginUsers: shared ? [alex] : [],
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
        model.worktrees = [busy, payments, merged, locked, timeout, unmerged, safe]
        model.rows = [notes, modules, python, web, design]
        let selected = [busy, payments, merged]
        model.actions = Dictionary(uniqueKeysWithValues: selected.map { ($0.id, .delete) })
        model.selected = [notes.id, python.id]
        let confirmation = CleanupConfirmation(offers: [notes, python], worktrees: selected,
                                               total: .init(freed: 9_142_300_000), accountName: accountName)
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
            XCTAssertEqual(row.rowStatus?.label, problem.message)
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
            XCTAssertTrue(leaves.allSatisfy { $0.status != nil && $0.inlineDetail == nil })
            XCTAssertTrue(nodes.filter { $0.kind != .item }.allSatisfy { $0.status == nil && model.expansion.isExpanded($0) })
            XCTAssertEqual(model.visibleLoginAccess.map(\.name), ["alex"])
            XCTAssertEqual(model.visibleLoginAccess.first?.itemIDs.count, 9)
            XCTAssertFalse(try XCTUnwrap(model.visibleLoginAccess.first).bannerText.contains("preguntará"))
            XCTAssertEqual(leaves.first { $0.title == "cleanup-ui" }?.status?.label, "En uso: git")
            XCTAssertEqual(leaves.first { $0.title == "feat/payments" }?.status?.label, "Sin copia: .env y 2 más")
            XCTAssertEqual(leaves.first { $0.title == "chore/deps" }?.status?.label, "Git no responde")
            XCTAssertEqual(leaves.first { $0.title == "tools/scraper/.venv" }?.status?.label, "Sin lockfile")
            XCTAssertEqual(leaves.first { $0.title == "27b521c" }?.displayTitle, "notes-app › 27b521c")
            XCTAssertEqual(leaves.filter { $0.status?.tone == .ok }.map(\.title), ["fix/crash-on-launch"])
            model.filter = .safe
            XCTAssertEqual(model.visibleSections.flatMap(\.items).map(\.id), [try XCTUnwrap(leaves.first { $0.status?.tone == .ok }).id])
        }
    }

    @MainActor
    func testDirectionAConfirmationKeepsLossesAndRequiresEveryApplicableAccount() throws {
        try inSpanish {
            let (_, confirmation) = try fixture()
            let payments = try XCTUnwrap(confirmation.items.first { $0.title.hasSuffix("feat/payments") })
            XCTAssertEqual(payments.consequence, .loss)
            XCTAssertTrue(payments.facts(in: .loss).contains { $0.detail?.contains(".env, .env.local, build/signing.p12") == true })
            XCTAssertTrue(payments.coverageDetails.contains { $0.contains("Se regenera: .next, node_modules") })
            XCTAssertEqual(confirmation.items(in: .rebuild).flatMap { $0.facts(in: .rebuild).compactMap(\.detail) },
                           ["4 archivos · se regeneran al instalar"])
            XCTAssertTrue(confirmation.title.contains("9,14 GB"))
            XCTAssertTrue(payments.details.joined().contains("node_modules/index.js"))
            let busy = try XCTUnwrap(confirmation.items.first)
            XCTAssertEqual(busy.consequence, .git)
            XCTAssertTrue(busy.facts.contains { $0.kind == .git && $0.detail?.contains("2 commits") == true })
            XCTAssertEqual(confirmation.processQuits.first?.action, "Cala cerrará git (pid 8123)")
            XCTAssertTrue(confirmation.processQuits.first?.detail.contains("Lo que escriba después de confirmar") == true)
            XCTAssertEqual(confirmation.defaultFocus, .cancel)
            XCTAssertEqual(confirmation.accounts.count, 1)
            XCTAssertEqual(confirmation.approvedItems(by: [alex]), confirmation.requiredApprovals)
            XCTAssertEqual(confirmation.approvedItems(by: []), [])
            var shared = dependency("pixel-api", "node_modules", bytes: 100, shared: true)
            let oneAccount = shared
            shared = dependency("notes-app", ".venv", bytes: 100, shared: true)
            shared.otherLoginUsers.insert(sam)
            let multi = CleanupConfirmation(offers: [oneAccount, shared], worktrees: [], total: .init(freed: 200), accountName: accountName)
            XCTAssertEqual(multi.approvedItems(by: [alex]), [oneAccount.id])
            XCTAssertEqual(multi.approvedItems(by: [sam]), [])
            XCTAssertEqual(multi.approvedItems(by: [alex, sam]), multi.requiredApprovals)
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
        let item = try XCTUnwrap(CleanupConfirmation(offers: [], worktrees: [row], total: .init(freed: 4000)).items.first)
        let visible = item.facts.filter { $0.kind == .loss }.compactMap(\.detail).joined(separator: "\n")
        XCTAssertTrue(visible.contains(losses[1]))
        XCTAssertTrue(visible.contains(losses[2]))
        XCTAssertTrue(visible.contains(losses[3]))
        XCTAssertFalse(visible.contains(losses[0]))
        XCTAssertTrue(item.details.joined(separator: "\n").contains(losses[0]))
    }

    func testGeneratedFolderNamesAloneNeverHideWorktreeLosses() throws {
        var row = try worktree("acme-web", "feat/payments", bytes: 4000)
        let paths = ["build/signing.p12", "dist/release-notes.md", ".cache/oauth-token.json", "Caches/db.sqlite",
                     "app/target/keep.sql", "venv/notes.txt", "node_modules_backup/x.js", ".gradle/local.properties"]
        row.node.ignoredPaths = Set(paths.map { Data($0.utf8) })
        XCTAssertEqual(row.ignoredLossSummary.explicitPaths.count, paths.count)
        XCTAssertTrue(row.ignoredLossSummary.rebuildFolders.isEmpty)
        let check = CleanupConfirmation(offers: [], worktrees: [row], total: .init(freed: 4000))
        XCTAssertTrue(check.items(in: .git).isEmpty)
        let item = try XCTUnwrap(check.items(in: .loss).first)
        let visible = try XCTUnwrap(item.facts(in: .loss).first?.detail)
        XCTAssertTrue(visible.contains("build/signing.p12"))
        XCTAssertTrue(visible.contains("8"))
        XCTAssertTrue(visible.contains(tx("and 2 more", "y 2 más")))
        for path in paths { XCTAssertTrue(item.coverageDetails.joined(separator: "\n").contains(path)) }
        row.node.groupVerdict = .locked
        let locked = CleanupConfirmation(offers: [], worktrees: [row], total: .init(freed: 4000))
        XCTAssertEqual(locked.items(in: .locked).map(\.id), [row.id])
        XCTAssertEqual(locked.items(in: .loss).map(\.id), [row.id])
    }

    @MainActor
    func testRenderDirectionASnapshots() throws {
        try inSpanish {
            let (model, confirmation) = try fixture()
            let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let output = root.appendingPathComponent(".build-a/ux-snap")
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            let content = CleanupView(model: model, disk: .init(total: 994_000_000_000, available: 182_000_000_000, purgeable: 0))
            try render(content, to: output.appendingPathComponent("todos.png"))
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
                CleanupConfirmationView(confirmation: confirmation, cancel: {}, confirm: { _ in })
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

    private func descendants(_ root: CleanupNode) -> [CleanupNode] {
        [root] + root.children.flatMap(descendants)
    }

    private func inSpanish(_ body: () throws -> Void) rethrows {
        let previous = appLanguageOverride
        appLanguageOverride = "es"
        defer { appLanguageOverride = previous }
        try body()
    }

    @MainActor
    private func render<V: View>(_ view: V, to url: URL) throws {
        let size = NSSize(width: 1100, height: 800)
        let host = NSHostingView(rootView: view.environment(\.colorScheme, .dark).frame(width: size.width, height: size.height))
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        // Allow measured scroll content to update the sheet's fitting height.
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        XCTAssertEqual(bitmap.size, size)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
    }
}
