import SwiftUI
import Darwin

struct CleanupStatus: Equatable {
    enum Tone {
        case ok, neutral, caution, danger

        var glyphColor: Color {
            switch self {
            case .ok: return Color(nsColor: .systemGreen)
            case .neutral: return Color(nsColor: .tertiaryLabelColor)
            case .caution: return Color(nsColor: .systemOrange)
            case .danger: return Color(nsColor: .systemRed)
            }
        }

        var textColor: Color {
            switch self {
            case .ok, .neutral: return Color(nsColor: .secondaryLabelColor)
            case .caution, .danger: return glyphColor
            }
        }
    }

    enum Kind { case context, lock, process, loss, git, rebuild }

    let tone: Tone
    let symbol: String
    let label: String
    var detail: String?
    var kind: Kind

    init(_ tone: Tone, _ symbol: String, _ label: String, _ detail: String? = nil, kind: Kind = .context) {
        self.tone = tone
        self.symbol = symbol
        self.label = label
        self.detail = detail
        self.kind = kind
    }

    static func unverified(_ detail: String, label: String = tx("Not verified", "No verificado"),
                           symbol: String = "questionmark.circle") -> Self {
        .init(.caution, symbol, label, detail, kind: .loss)
    }

    static func rebuilds(_ detail: String? = nil) -> Self {
        .init(.neutral, "arrow.clockwise", tx("Rebuilds", "Se regenera"), detail, kind: .rebuild)
    }

    static func saved(_ label: String, _ detail: String) -> Self {
        .init(.neutral, "arrow.uturn.backward", label, detail, kind: .git)
    }

    static func observedUse(_ owner: WorktreeProcessUsage.Owner?, protected: Bool) -> Self {
        if let owner, owner.isFileSync {
            return .init(.caution, "arrow.triangle.2.circlepath", tx("Syncing", "Sincronizando"),
                         tx("iCloud or another file sync is using this folder. Wait for it to finish and scan again.",
                            "iCloud u otra sincronización de archivos usa esta carpeta. Espera a que termine y vuelve a analizar."),
                         kind: .process)
        }
        return .init(.caution, "power", owner.map { tx("In use: \($0.cleanupName)", "En uso: \($0.cleanupName)") } ?? tx("In use", "En uso"),
              owner.map {
                  protected
                      ? tx("In use by \($0.cleanupName). Cala can’t safely quit the process, so this item will be kept.",
                           "En uso por \($0.cleanupName). Cala no puede cerrar el proceso de forma segura, así que se conservará este elemento.")
                      : tx("\($0.cleanupProcess) is using this folder. Cala will quit it when you confirm.",
                           "\($0.cleanupProcess) está usando esta carpeta. Cala lo cerrará al confirmar.")
              } ?? tx("An app is using this folder right now.", "Una app está usando esta carpeta ahora mismo."),
              kind: .process)
    }

    /// The first process labels the row. The others follow only when Cala will quit them all.
    static func observedUses(_ owner: WorktreeProcessUsage.Owner?, protected: Bool,
                             quitting users: Set<WorktreeProcessUsage.Owner>) -> [Self] {
        let others = protected ? [] : users.filter { $0.pid != owner?.pid }.sorted { $0.pid < $1.pid }
        return [observedUse(owner, protected: protected)] + others.map { observedUse($0, protected: false) }
    }
}

/// Why deletion would refuse a worktree, known before anything is selected. Every reason goes through
/// `WorktreeRow.deletionObstacle`: a worktree with one has no checkbox, is not in the total and shows the reason.
enum WorktreeObstacle: Equatable {
    case foreignFiles(uid_t)
    case status(WorktreeVerificationIssue)
    case unsupportedLocation
    /// A reason found while scanning (repository storage, submodules, conflicts, protected folders).
    case scan(String)
    case otherOwner(String)
    case ownerUnknown
    case useUnknown
    case process(WorktreeProcessUsage.Owner)

    var status: CleanupStatus {
        let cannotDelete = tx("Can’t delete", "No se puede borrar")
        switch self {
        case .foreignFiles(let uid):
            let owner = CleanupSharedAccess.accountName(uid) ?? tx("another account", "otra cuenta")
            let label = tx("Has files from \(owner)", "Tiene archivos de \(owner)")
            return .init(.caution, "lock", label, label, kind: .lock)
        case .status(let issue):
            return .init(.caution, "lock", tx("Locked", "Bloqueado"), issue.text, kind: .lock)
        case .unsupportedLocation:
            return .init(.neutral, "minus.circle", cannotDelete,
                         tx("It contains another worktree or is outside local storage.",
                            "Contiene otro worktree o está fuera del disco local."), kind: .lock)
        case .scan(let reason):
            return .init(.neutral, "minus.circle", cannotDelete, reason, kind: .lock)
        case .otherOwner(let owner):
            return .init(.caution, "lock", cannotDelete,
                         tx("The Git metadata belongs to \(owner).", "Los datos de Git son de \(owner)."), kind: .lock)
        case .ownerUnknown:
            return .init(.caution, "questionmark.circle", cannotDelete,
                         tx("Couldn’t check who owns the repository. Scan again to retry.",
                            "No se pudo comprobar de quién es el repositorio. Vuelve a analizar para reintentarlo."), kind: .lock)
        case .useUnknown:
            return .init(.caution, "questionmark.circle", tx("Use not checked", "Uso sin comprobar"),
                         tx("Couldn’t check which apps use it, so Cala won’t delete it. Scan again to retry.",
                            "No se pudo comprobar qué apps lo usan, así que Cala no lo borrará. Vuelve a analizar para reintentarlo."), kind: .lock)
        case .process(let owner):
            return .observedUse(owner, protected: true)
        }
    }
}

extension WorktreeProcessUsage.Owner {
    var cleanupProcess: String { "\(cleanupName) (pid \(pid))" }
}

extension WorktreeRow {
    var hasUnbackedLoss: Bool {
        !ignoredLossSummary.explicitPaths.isEmpty || !node.omittedFiles.isEmpty
    }

    /// Ordered by priority in the list. Details keep the full explanation.
    func cleanupFacts(fullLosses: Bool = false) -> [CleanupStatus] {
        var facts: [CleanupStatus] = []
        if isLocked {
            let reason = node.lockReason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let detail = reason.isEmpty
                ? tx("Someone locked it with git worktree lock. Check it only if you no longer need it.",
                     "Alguien lo bloqueó con git worktree lock. Márcalo solo si ya no lo necesitas.")
                : tx("Locked with the reason “\(reason)”. Check it only if you no longer need it.",
                     "Bloqueado con el motivo «\(reason)». Márcalo solo si ya no lo necesitas.")
            facts.append(.init(.danger, "lock.fill", tx("Locked", "Bloqueado"), detail, kind: .lock))
        }
        if isInUse, deletionObstacle != .useUnknown {
            let protected = processUsers.filter { !$0.canTerminate }.min { $0.pid < $1.pid }
            let owner = protected ?? processOwner
            facts += CleanupStatus.observedUses(owner, protected: protected != nil || owner?.canTerminate == false, quitting: processUsers)
        }
        facts += cleanupVerificationFacts

        let ignored = ignoredLossSummary.explicitPaths
        if let firstPath = ignored.first {
            let first = String(decoding: firstPath, as: UTF8.self)
            let more = ignored.count - 1
            let name = (first as NSString).lastPathComponent
            let label = more == 0 ? tx("Not backed up: \(name)", "Sin copia: \(name)")
                : tx("Not backed up: \(name) and \(more) more", "Sin copia: \(name) y \(more) más")
            let detail: String
            if fullLosses {
                let names = ignored.map { String(decoding: $0, as: UTF8.self) }.joined(separator: ", ")
                let title = ignored.count == 1
                    ? tx("1 ignored file deleted without a copy", "1 archivo ignorado se borra sin copia")
                    : tx("\(ignored.count) ignored files deleted without a copy", "\(ignored.count) archivos ignorados se borran sin copia")
                detail = title + ": " + names
            } else {
                detail = label
            }
            facts.append(.init(.caution, "exclamationmark.triangle", label, detail, kind: .loss))
        }
        if !node.omittedFiles.isEmpty {
            let paths = node.omittedFiles.sorted()
            let first = (paths[0] as NSString).lastPathComponent
            let names = paths.joined(separator: ", ")
            let count = paths.count
            let label = count == 1 ? tx("Not backed up: \(first)", "Sin copia: \(first)")
                : tx("Large files not backed up", "Archivos grandes sin copia")
            let limit = count == 1
                ? tx("1 file exceeds the backup limit (100 MB per file, 200 MB per worktree) and will be deleted without a copy: \(names)",
                     "1 archivo supera el límite de la copia (100 MB por archivo, 200 MB por worktree) y se borrará sin copia: \(names)")
                : tx("\(count) files exceed the backup limit (100 MB per file, 200 MB per worktree) and will be deleted without a copy: \(names)",
                     "\(count) archivos superan el límite de la copia (100 MB por archivo, 200 MB por worktree) y se borrarán sin copia: \(names)")
            facts.append(.init(.caution, "exclamationmark.triangle", label, limit, kind: .loss))
        }
        if let filter = node.filterReview {
            let count = filter.count
            let driver = filter.driver
            let uncompared = count == 1 ? tx("1 file couldn’t be compared.", "No se pudo comparar 1 archivo.")
                : tx("\(count) files couldn’t be compared.", "No se pudieron comparar \(count) archivos.")
            let detail = (filter.missingLFS
                ? tx("Uses Git LFS and git-lfs isn’t installed. ", "Usa Git LFS y git-lfs no está instalado. ")
                : tx("Uses the Git filter \(driver). ", "Usa el filtro de Git \(driver). ")) + uncompared
            facts.append(.unverified(detail, label: filter.missingLFS
                ? tx("Not compared (LFS)", "Sin comparar (LFS)") : tx("Not compared", "Sin comparar")))
        }
        let unsaved = node.changes.filter { $0.status != "!!" }
        if !unsaved.isEmpty && verdict != .disposable {
            let count = unsaved.count, copy = node.backupEstimate
            facts.append(.saved(tx("Unsaved changes", "Sin guardar"),
                                (count == 1
                                    ? tx("Git saves 1 unsaved file. Get it back with “Recover a worktree…”.",
                                         "Git guarda 1 archivo sin guardar. Lo recuperas con «Recuperar un worktree…».")
                                    : tx("Git saves \(count) unsaved files. Get them back with “Recover a worktree…”.",
                                         "Git guarda \(count) archivos sin guardar. Los recuperas con «Recuperar un worktree…»."))
                                + (copy < 1_000_000 ? "" : tx(" The copy can take up to \(diskBytes(copy)), so less space is freed.",
                                                              " La copia puede ocupar hasta \(diskBytes(copy)), así que se libera menos espacio."))))
        }
        if node.orphanCommits > 0 {
            let count = node.orphanCommits
            facts.append(.saved(tx("Own commits", "Commits propios"),
                                count == 1
                                    ? tx("Git saves 1 commit that exists only here.", "Git guarda 1 commit que solo está aquí.")
                                    : tx("Git saves \(count) commits that exist only here.", "Git guarda \(count) commits que solo están aquí.")))
        }
        if node.outsideBase || verdict == .clean {
            facts.append(.saved(tx("Not merged", "Sin integrar"),
                                tx("It has commits that aren’t in \(mainBranch). Git saves them before deleting.",
                                   "Tiene commits que no están en \(mainBranch). Git los guarda antes de borrar.")))
        }
        if node.ignoredActivityIncomplete {
            facts.append(.init(.caution, "clock.badge.questionmark", tx("Activity unconfirmed", "Actividad sin confirmar"),
                               tx("Couldn’t check for recent changes in ignored files.",
                                  "No se pudo comprobar si hubo cambios recientes en archivos ignorados.")))
        }
        if isActive() {
            facts.append(.init(.neutral, "clock", tx("Recent", "Reciente"),
                               tx("Used in the last 24 hours.", "Se usó en las últimas 24 horas.")))
        }
        if node.branch == mainBranch {
            facts.append(.init(.neutral, "arrow.triangle.branch", tx("Default branch", "Rama principal"),
                               tx("This is the repository’s default branch.", "Es la rama principal del repositorio.")))
        }
        if !agentManaged {
            facts.append(.init(.neutral, "person", tx("Not from an agent", "No es de un agente"),
                               tx("It’s outside the folders where Claude Code and Codex create worktrees. It may be yours.",
                                  "Está fuera de las carpetas donde Claude Code y Codex crean worktrees. Puede ser tuyo.")))
        }
        if verdict == .disposable {
            facts.append(.init(.neutral, "arrow.clockwise", tx("Only rebuildable", "Solo regenerables"),
                               tx("Its changes are generated files that get rebuilt.", "Sus cambios son archivos generados que se vuelven a crear."),
                               kind: .rebuild))
        }
        if node.inMain, unsaved.isEmpty, node.orphanCommits == 0, !node.outsideBase {
            let ok = CleanupItem.worktree(self).recommended
            facts.append(.init(ok ? .ok : .neutral, ok ? "circle.fill" : "circle", tx("Merged", "Integrado"),
                               tx("Merged into \(mainBranch). Nothing to save.", "Integrado en \(mainBranch). Nada que guardar."), kind: .git))
        }
        if !ignoredLossSummary.rebuildFolders.isEmpty {
            let folders = ignoredLossSummary.rebuildFolders.joined(separator: ", ")
            let rebuildFolders = regenerable.filter {
                guard let relative = WorktreeCleanupCore.relative($0.path, to: id) else { return false }
                return $0.verifiedLock && ignoredLossSummary.rebuildFolders.contains(relative)
            }
            let bytes = rebuildFolders.compactMap { $0.previewAllocatedBytes ?? $0.pinnedInventory?.allocatedBytes }
            let suffix = !bytes.isEmpty && bytes.count == rebuildFolders.count ? " · \(diskBytes(bytes.reduce(0, +)))" : ""
            facts.append(.rebuilds(tx("Rebuilds: \(folders)", "Se regenera: \(folders)") + suffix))
        }
        if let count = node.pinnedInventory?.metadataCount ?? node.previewMetadataCount, count > 0 {
            facts.append(.init(.neutral, "info.circle", "",
                               count == 1
                                   ? tx("The copy doesn’t keep extended attributes or hard links (1 file).",
                                        "La copia no conserva atributos extendidos ni enlaces duros (1 archivo).")
                                   : tx("The copy doesn’t keep extended attributes or hard links (\(count) files).",
                                        "La copia no conserva atributos extendidos ni enlaces duros (\(count) archivos)."), kind: .loss))
        }
        if let statusBlock { facts.insert(WorktreeObstacle.status(statusBlock).status, at: 0) }
        if let obstacle = deletionObstacle?.status {
            facts.removeAll { $0.detail == obstacle.detail }
            facts.insert(obstacle, at: 0)
        }
        if facts.first?.label.isEmpty != false {
            facts.insert(.unverified(tx("Git could not confirm what this worktree contains.", "Git no pudo comprobar qué contiene este worktree.")), at: 0)
        }
        return facts
    }

    private var cleanupVerificationFacts: [CleanupStatus] {
        var facts: [CleanupStatus] = []
        if inventoryRetryFailed {
            facts.append(.init(.neutral, "checkmark.shield", tx("Will be kept", "Se conservará"),
                               tx("Its files couldn’t be checked, so Cala won’t delete it.",
                                  "No se pudieron comprobar sus archivos, así que Cala no lo borrará."), kind: .loss))
        }
        let issues = [inventoryIssue, node.verificationIssue].compactMap { $0 }
        for issue in issues {
            facts.append(.unverified(issue.cleanupDetail, label: issue.cause == .timeout
                ? tx("Git not responding", "Git no responde") : tx("Not verified", "No verificado")))
        }
        if let problem = node.verificationProblem {
            if issues.isEmpty { facts.append(.unverified(WorktreeCleanupCore.firstLine(problem, or: problem))) }
        } else if case .error(let message) = verdict, issues.isEmpty {
            facts.append(.unverified(WorktreeCleanupCore.firstLine(message, or: message)))
        }
        if sizeUnavailable {
            facts.append(.unverified(tx("Couldn’t measure its size.", "No se pudo medir cuánto ocupa."), label: tx("Not measured", "Sin medir")))
        }
        if lastActivity == nil {
            facts.append(.unverified(tx("Couldn’t tell when it was last used.", "No se pudo saber cuándo se usó por última vez."),
                                     label: tx("Activity unknown", "Actividad desconocida")))
        }
        return facts
    }
}

private extension WorktreeVerificationIssue {
    var cleanupDetail: String {
        let subject: String
        switch step {
        case .listing: subject = tx("the worktree list", "la lista de worktrees")
        case .repository: subject = tx("the repository", "el repositorio")
        case .status: subject = tx("the Git status", "el estado de Git")
        case .index: subject = tx("the Git index", "el índice de Git")
        case .attributes: subject = tx("the Git attributes", "los atributos de Git")
        case .base: subject = tx("the base branch", "la rama base")
        case .commits: subject = tx("the local commits", "los commits locales")
        case .activity: subject = tx("the last activity", "la última actividad")
        case .processes: subject = tx("which apps use it", "qué apps lo usan")
        case .inventory: subject = tx("the files that would be lost", "los archivos que se perderían")
        case .storage: subject = tx("the worktree folder", "la carpeta del worktree")
        }
        let reason: String
        switch cause {
        case .timeout: reason = tx("Git didn’t respond in time", "Git no respondió a tiempo")
        case .otherUser: reason = tx("it belongs to another account on this Mac", "es de otra cuenta de este Mac")
        case .unavailable: reason = tx("couldn’t be read", "no se pudo leer")
        case .git(let detail): reason = detail
        }
        return tx("Couldn’t read \(subject) (\(reason)).", "No se pudo leer \(subject) (\(reason)).")
    }
}

extension CleanupRow {
    var hasUnbackedLoss: Bool {
        switch source {
        case .agentHistory: return conversationFilter != nil
        case .docker: return id != "docker:buildCache"
        case .projects, .xcode: return true
        case .toolCaches: return verificationFailed && operation != .none
        default: return false
        }
    }

    var cleanupFacts: [CleanupStatus] {
        if let openAppReason {
            return [.init(.neutral, "minus.circle", tx("App open", "App abierta"), openAppReason, kind: .process)]
        }
        var facts: [CleanupStatus] = []
        let uncertainUse = processUsers.contains(where: \.isUncertain)
        if !uncertainUse, let owner = activeUser {
            let protected = processUsers.filter { !$0.canTerminate }.min { $0.pid < $1.pid }
            // Conversation rows never close processes.
            facts += CleanupStatus.observedUses(protected ?? owner, protected: protected != nil,
                                                quitting: conversationItems == nil ? processUsers : [])
        }
        if usageInspectionFailed || uncertainUse {
            facts.append(.unverified(tx("File use could not be checked.", "No se pudo comprobar el uso de los archivos."),
                                     label: tx("May be in use", "Puede estar en uso")))
        }
        if let blockedReason = blockedReason ?? (deletionObstacle == nil || !facts.isEmpty ? nil : deletionObstacle) {
            let shared = source == .toolCaches && blockedReason == ToolCacheSource.sharedStore
            facts.append(.init(.neutral, "minus.circle", shared ? tx("Shared", "Compartida") : tx("Unavailable", "No disponible"),
                               blockedReason))
            return facts
        }
        if verificationFailed && source != .projects {
            let detail = cleanupWarningWithoutProcess ?? CleanupWindowText.unverified
            facts.append(.unverified(detail, label: source == .toolCaches
                ? tx("Unknown format", "Formato desconocido") : tx("Not verified", "No verificado")))
        }

        switch source {
        case .projects:
            if dependencyState == .needsVerification || verificationFailed {
                facts.append(.unverified(
                    tx("There’s no unchanged lockfile (package-lock.json, poetry.lock…). Reinstalling may bring different versions.",
                       "No hay un archivo de bloqueo sin cambios (package-lock.json, poetry.lock…). Al reinstalar pueden cambiar las versiones."),
                    label: tx("No lockfile", "Sin lockfile"), symbol: "exclamationmark.triangle"))
            }
            if lastUsed == nil {
                facts.append(.unverified(tx("Couldn’t tell when the project was last used.", "No se pudo saber cuándo se usó el proyecto por última vez."),
                                         label: tx("Activity unknown", "Actividad desconocida")))
            } else if recentlyUsed, let lastUsed {
                let age = CleanupWindowText.age(lastUsed)
                facts.append(.init(.neutral, "clock", tx("Recent", "Reciente"),
                                   tx("Used \(age). Reinstalls with the package manager.", "Usado \(age). Se reinstala con el gestor de paquetes.")))
            }
            facts.append(.rebuilds(tx("Reinstalling or building recreates these folders. Any edits you made inside them are lost.",
                                      "Al instalar o compilar se vuelven a crear estas carpetas. Se pierde lo que hayas editado dentro.")))
        case .docker:
            facts.append(dockerCleanupFact)
        case .agentHistory:
            if isCodexHistory {
                facts.append(.init(.caution, "exclamationmark.triangle", tx("No backup", "Sin copia"),
                                   tx("Codex sessions are deleted forever.", "Las sesiones de Codex se borran para siempre."), kind: .loss))
            }
            if conversationFilter?.isSafe == false {
                facts.append(.init(.caution, "clock.badge.exclamationmark", tx("Includes recent", "Incluye recientes"),
                                   tx("May include conversations from the last 7 days. The last 24 hours are always kept.",
                                      "Puede incluir conversaciones de los últimos 7 días. Las últimas 24 horas siempre se conservan."), kind: .loss))
            }
            if !isCodexHistory {
                facts.append(.init(.neutral, "circle", tx("Closed", "Cerradas"),
                                   tx("These conversations are deleted forever.", "Estas conversaciones se borran para siempre."), kind: .loss))
            }
        case .xcode:
            facts.append(.rebuilds(tx("Xcode rebuilds it on the next build. Files of yours stored here are lost.",
                                      "Xcode lo vuelve a crear al compilar. Si guardaste archivos tuyos aquí, se pierden.")))
        case .toolCaches:
            let warning = isUnverified ? nil : cleanupWarningWithoutProcess
            facts.append(.rebuilds(warning ?? tx("Tools recreate the cache as needed. All of its contents are deleted.",
                                                 "Las herramientas vuelven a crear la caché cuando la necesitan. Se borra todo su contenido.")))
        default:
            facts.append(.rebuilds())
        }
        if CleanupItem.offer(self).recommended, facts.first?.tone == .neutral, facts.first?.kind != .loss {
            facts[0] = .init(.ok, "circle.fill", facts[0].label, facts[0].detail, kind: facts[0].kind)
        }
        return facts
    }

    private var dockerCleanupFact: CleanupStatus {
        switch id {
        case "docker:volumes":
            return .init(.danger, "cylinder.split.1x2", tx("Holds data", "Con datos"),
                         tx("Volumes may hold databases and files. They’re deleted forever.",
                            "Los volúmenes pueden contener bases de datos y archivos. Se borran para siempre."), kind: .loss)
        case "docker:containers":
            return .init(.caution, "shippingbox", tx("Local changes", "Cambios locales"),
                         tx("Changes made inside stopped containers are lost.", "Se pierden los cambios hechos dentro de los contenedores detenidos."), kind: .loss)
        case "docker:images":
            return .init(.caution, "shippingbox", tx("Local images", "Imágenes locales"),
                         tx("Images you built yourself will need rebuilding.", "Las imágenes que creaste tú tendrás que volver a construirlas."), kind: .loss)
        case "docker:buildCache":
            return .rebuilds()
        default:
            return .init(.caution, "shippingbox", tx("May hold data", "Pueden tener datos"), warning, kind: .loss)
        }
    }
}

extension CleanupSharedAccess {
    func label(accountName: (uid_t) -> String?) -> String? {
        guard !users.isEmpty else { return nil }
        guard !recentUsers.isEmpty else { return tx("Shared", "Compartido") }
        let names = Self.names(for: recentUsers, lookup: accountName)
        return recentUsers.count == 1
            ? tx("Shared · \(names) used it recently", "Compartido · \(names) lo usó hace poco")
            : tx("Shared · \(names) used it recently", "Compartido · \(names) lo usaron hace poco")
    }

    func help(accountName: (uid_t) -> String?) -> String? {
        guard !users.isEmpty else { return nil }
        let names = Self.names(for: users, lookup: accountName)
        return users.count == 1
            ? tx("It’s outside your home folder and \(names) can also use it. Cala can’t see what that account uses.",
                 "Está fuera de tu carpeta personal y \(names) también puede usarlo. Cala no puede ver qué usa esa cuenta.")
            : tx("It’s outside your home folder and \(names) can also use it. Cala can’t see what those accounts use.",
                 "Está fuera de tu carpeta personal y \(names) también pueden usarlo. Cala no puede ver qué usan esas cuentas.")
    }
}

extension CleanupItem {
    var sharedAccess: CleanupSharedAccess {
        switch self {
        case .offer(let row): return row.sharedAccess
        case .worktree(let row): return row.sharedAccess
        }
    }

    var revealPath: String? {
        switch self {
        case .offer(let row): return row.paths.first ?? row.revealPath ?? row.measureRoots.first
        case .worktree(let row): return row.id
        }
    }
}

extension CleanupRow {
    var cleanupWarningWithoutProcess: String? {
        let parts = warning?.components(separatedBy: " · ").filter { part in
            part != activeUser?.label
        } ?? []
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
