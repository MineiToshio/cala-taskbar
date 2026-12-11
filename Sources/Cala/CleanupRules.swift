import Foundation

/// Defines pure rules for refreshing scans and choosing compatible cleanup actions.
enum CleanupRules {
    static func selectionRoots(_ row: CleanupRow) -> [String] {
        let roots: [String]
        switch row.operation {
        case let .emptyContents(paths, _), let .removeItems(paths), let .moveToTrash(paths):
            roots = paths
        case let .projectRegenerable(_, dirs): roots = dirs.map(\.path)
        case .commands: roots = row.measureRoots + row.paths
        case .none: roots = []
        }
        return roots.map(WorktreeCleanupCore.realPath)
    }

    static func withoutOverlaps(_ rows: [CleanupRow], excluding roots: [String] = []) -> [CleanupRow] {
        var occupied = roots.map(WorktreeCleanupCore.realPath)
        return rows.filter { row in
            let candidates = selectionRoots(row)
            guard !candidates.contains(where: { CacheSourceSupport.overlaps($0, any: occupied) }) else { return false }
            occupied += candidates
            return true
        }
    }

    /// Requests a scan when forced, missing, or at least ten minutes old.
    static func worktreesStale(lastScan: Date?, now: Date, force: Bool) -> Bool {
        force || (lastScan.map { now.timeIntervalSince($0) >= CleanupLimits.rescanAfter } ?? true)
    }

    /// Allows emptying Trash only when no selected checkout is going there.
    static func emptyTrashAllowed(copiesGoingToTrash: Int) -> Bool {
        copiesGoingToTrash == 0
    }

    /// Clears a conflicting Trash selection and supplies a notice when needed.
    static func onChooseTrashGoingCopy(emptyTrashSelected: Bool) -> (emptyTrash: Bool, notice: String?) {
        (false, emptyTrashSelected ? CleanupText.trashConflict : nil)
    }

    /// Selects eligible rows and safe checkout actions, excluding active copies and moves to Trash.
    static func recommended(
        rows: [CleanupRow],
        worktrees: [(id: String, removable: Bool, canEmpty: Bool, active: Bool, goesToTrash: Bool)]
    ) -> (rows: Set<String>, actions: [String: WorktreeAction]) {
        var actions: [String: WorktreeAction] = [:]
        for copy in worktrees where !copy.active && !copy.goesToTrash {
            if copy.removable {
                actions[copy.id] = .delete
            } else if copy.canEmpty {
                actions[copy.id] = .empty
            }
        }
        return (recommendedRows(rows), actions)
    }

    static func recommendedRows(_ rows: [CleanupRow], excluding roots: [String] = []) -> Set<String> {
        let eligible = rows.filter { row in
            guard row.isRecommended, row.source != .appCaches else { return false }
            switch row.operation {
            case .none, .moveToTrash: return false
            case .emptyContents, .removeItems, .commands, .projectRegenerable: return true
            }
        }
        return Set(withoutOverlaps(eligible, excluding: roots).map(\.id))
    }
}

/// Provides localized cleanup titles, notices, disk warnings, and a completion message with measured and estimated space.

enum CleanupText: CaseIterable {
    case title, reviewAndFreeSpace, markRecommended, agentCopies, projectFolders, addFolder, removeFolder
    case tools, appsAndBrowsers, docker, xcodeAndroid, xdgCache, aiModels, agentHistory
    case biggestItems, savedWork, restore, putBack, showInFinder, removeRecord
    case trash, emptyTrash, trashConflictNotice, autoEmptyTrashNotice, savedCopiesInTrash
    case dependenciesReinstall, onlyInTrash, localSnapshots, movedCopiesToTrash
    case diskAttention, diskCritical, unrecognizedFolder, modelRedownload, ollamaHint
    case dockerUnusedImages, dockerBuildCache, dockerVolumes, dockerImageWarning, dockerSpaceDelay
    case derivedData, archives, unavailableSimulators, deviceSupport, deviceSupportWarning
    case androidSDK, androidEmulators, oldConversations, mavenLocalArtifacts, otherVolume, inUse
    case appCaches, regenerableFolders, largeFolderDetail, historyDetail, dockerVolumeDetail
    case goBuildCache, goModuleCache, cacheRegenerates, estimatePending

    private var translations: (english: String, spanish: String) {
        switch self {
        case .title: return ("Free up space", "Liberar espacio")
        case .reviewAndFreeSpace: return ("Review and free up space…", "Revisar y liberar espacio…")
        case .markRecommended: return ("Select recommended items", "Marcar lo recomendado")
        case .agentCopies: return ("Agent worktrees", "Copias de agentes")
        case .projectFolders: return ("Project folders", "Carpetas de proyectos")
        case .addFolder: return ("Add folder…", "Añadir carpeta…")
        case .removeFolder: return ("Remove", "Quitar")
        case .tools: return ("Tools", "Herramientas")
        case .appsAndBrowsers: return ("Apps and browsers", "Apps y navegadores")
        case .docker: return ("Docker", "Docker")
        case .xcodeAndroid: return ("Xcode and Android", "Xcode y Android")
        case .xdgCache: return ("User caches (~/.cache)", "Cachés de usuario (~/.cache)")
        case .aiModels: return ("AI models", "Modelos de IA")
        case .agentHistory: return ("Agent history", "Historial de agentes")
        case .biggestItems: return ("Largest items", "Lo que más ocupa")
        case .savedWork: return ("Work saved by Cala", "Trabajo guardado por Cala")
        case .restore: return ("Restore", "Restaurar")
        case .putBack: return ("Put back from Trash", "Devolver de la Papelera")
        case .showInFinder: return ("Show in Finder", "Mostrar en Finder")
        case .removeRecord: return ("Remove record", "Quitar registro")
        case .trash: return ("Trash", "Papelera")
        case .emptyTrash: return ("Empty the Trash", "Vaciar la Papelera")
        case .trashConflictNotice:
            return ("You can empty the Trash in a separate run after moving the copies there.",
                    "No se puede vaciar en la misma limpieza en la que mandas copias a la Papelera. Vacíala después.")
        case .autoEmptyTrashNotice:
            return ("macOS automatically removes items from the Trash after 30 days.",
                    "macOS elimina automáticamente los elementos de la Papelera después de 30 días.")
        case .savedCopiesInTrash:
            return ("The Trash contains copies moved by Cala. Emptying it deletes those copies permanently.",
                    "La Papelera contiene copias movidas por Cala. Al vaciarla, se eliminan de forma permanente.")
        case .dependenciesReinstall:
            return ("Dependencies will be reinstalled the next time the project runs.",
                    "Las dependencias se reinstalan la próxima vez que se ejecute el proyecto.")
        case .onlyInTrash: return ("Only kept in the Trash", "Solo quedan en la Papelera")
        case .localSnapshots:
            return ("Local snapshots may keep some of that space in use.",
                    "Las instantáneas locales pueden seguir ocupando parte de ese espacio.")
        case .movedCopiesToTrash:
            return ("Copies moved to the Trash still take up space until the Trash is emptied.",
                    "Las copias movidas a la Papelera siguen ocupando espacio hasta que se vacíe.")
        case .diskAttention: return ("Disk space is running low.", "Queda poco espacio en disco.")
        case .diskCritical: return ("Disk space is critically low.", "Queda muy poco espacio en disco.")
        case .unrecognizedFolder: return ("Cala does not recognize this folder.", "Cala no reconoce esta carpeta.")
        case .modelRedownload: return ("Downloading them again may take a while.", "Volver a descargarlos puede tardar.")
        case .ollamaHint: return ("Use ollama rm to remove models.", "Usa ollama rm para quitar modelos.")
        case .dockerUnusedImages: return ("Unused images", "Imágenes sin usar")
        case .dockerBuildCache: return ("Build cache", "Caché de compilación")
        case .dockerVolumes: return ("Volumes", "Volúmenes")
        case .dockerImageWarning:
            return ("You will need to rebuild local images that are unavailable in a registry.",
                    "Tendrás que volver a construir las imágenes locales que no estén disponibles en un registro.")
        case .dockerSpaceDelay:
            return ("The Mac may take a while to recover the space, depending on the virtual machine.",
                    "El Mac puede tardar en recuperar el espacio. Depende de la máquina virtual.")
        case .derivedData: return ("Derived Data", "Datos de compilación")
        case .archives: return ("Archives", "Archivos de compilaciones")
        case .unavailableSimulators: return ("Unavailable simulators", "Simuladores no disponibles")
        case .deviceSupport: return ("Device support files", "Archivos de soporte de dispositivos")
        case .deviceSupportWarning:
            return ("Copying these files from the device again may take a while.",
                    "Volver a copiar estos archivos desde el dispositivo puede tardar.")
        case .androidSDK: return ("Android SDK", "SDK de Android")
        case .androidEmulators: return ("Android emulators", "Emuladores de Android")
        case .oldConversations:
            return ("Move conversations older than 6 months to the Trash…",
                    "Mover a la Papelera las conversaciones de hace más de 6 meses…")
        case .mavenLocalArtifacts:
            return ("Local artifacts may need to be rebuilt with mvn install.",
                    "Puede que tengas que volver a compilar los artefactos locales con mvn install.")
        case .otherVolume: return ("This folder is on another volume.", "Esta carpeta está en otro volumen.")
        case .inUse: return ("Files are in use.", "Hay archivos en uso.")
        case .appCaches: return ("App caches", "Cachés de apps")
        case .regenerableFolders: return ("Dependencies and caches", "Dependencias y cachés")
        case .largeFolderDetail: return ("Review this folder in Finder.", "Revisa esta carpeta en Finder.")
        case .historyDetail: return ("Saved conversations and agent data.", "Conversaciones guardadas y datos del agente.")
        case .dockerVolumeDetail:
            return ("Volumes can contain persistent app data.", "Los volúmenes pueden contener datos persistentes de las apps.")
        case .goBuildCache: return ("Go build cache", "Caché de compilación de Go")
        case .goModuleCache: return ("Go module cache", "Caché de módulos de Go")
        case .cacheRegenerates:
            return ("The tool recreates its cache as needed.", "La herramienta vuelve a crear su caché cuando la necesita.")
        case .estimatePending: return ("Measuring…", "Midiendo…")
        }
    }

    func text(lang: String? = appLanguage) -> String {
        let pair = translations
        return calendarText(pair.english, pair.spanish, preferredLanguage: lang)
    }

    /// Translates status messages shared with the worktree checker.
    static func worktreeProblem(_ message: String) -> String {
        let tools: [(String, String, String)] = [
            (WorktreeCleanupCore.tagGit, "Git could not complete the operation.", "Git no pudo completar la operación."),
            (WorktreeCleanupCore.tagFile, "Could not complete the file operation.", "No se pudo completar la operación con archivos."),
        ]
        for (tag, en, es) in tools {
            if let r = message.range(of: tag) {
                return String(message[..<r.lowerBound]) + calendarText(en, es)
            }
        }
        let phrases: [(String, String)] = [
            ("the worktree changed since it was checked; scan again", "la copia cambió desde que se revisó; vuelve a analizar"),
            ("not in the worktree list anymore; scan again", "git ya no la tiene en su lista; vuelve a analizar"),
            ("has unsaved work; it can only go to the Trash", "tiene trabajo sin guardar; solo puede ir a la Papelera"),
            ("could not check which folders are in use", "no se pudo comprobar qué carpetas están en uso; no se borró nada"),
            ("the folder changed since it was checked", "la carpeta cambió desde que se revisó"),
            ("could not keep the orphan commits", "no se pudieron guardar los commits sin rama"),
            ("could not save the changes", "no se pudieron guardar los cambios"),
            ("could not lock the worktree", "no se pudo proteger la copia"),
            ("could not unlock the worktree", "no se pudo quitar la protección de la copia"),
            ("could not be emptied completely; the copy was not moved to the Trash",
             "no se pudo vaciar del todo; la copia no se movió a la Papelera"),
            ("moved out of the copy but could not be deleted; Cala tries again on the next scan",
             "se sacó de la copia pero no se pudo borrar; Cala lo intentará en el próximo análisis"),
            ("refusing to remove the main worktree", "la copia principal del proyecto no se quita"),
            ("not in the worktree list anymore", "git ya no la tiene en su lista"),
            ("another repository inside", "otro proyecto dentro"),
            ("on a disk that is not connected", "en un disco que no está conectado"),
            ("admin folder does not match", "la carpeta de git no coincide"),
            ("could not check commits", "no se pudieron comprobar los commits"),
            ("could not read a folder", "no se pudo leer una carpeta"),
            ("folder tree too deep to check", "árbol de carpetas demasiado profundo para revisarlo"),
            ("git worktree remove failed", "falló git worktree remove"),
            ("cannot be emptied", "no se puede vaciar"),
            ("not prunable anymore", "su carpeta volvió a aparecer"),
            ("folder is missing", "falta la carpeta"),
            ("no worktrees listed", "git no lista ninguna copia"),
            ("git not available", "git no está disponible"),
            ("folder exists", "la carpeta existe"),
            ("not scanned", "sin revisar"),
            ("in use", "en uso"),
            ("locked", "protegida"),
            ("no HEAD", "sin HEAD"),
            ("Xcode Archives", "Archivos de Xcode"),
            ("git status failed", "no se pudo leer el estado de Git"),
            ("git ls-files failed", "no se pudieron listar los archivos de Git"),
            ("git update-ref failed", "no se pudo actualizar la referencia de Git"),
            ("git worktree list failed", "no se pudieron listar las copias de Git"),
            ("git rev-parse failed", "no se pudo consultar el repositorio de Git"),
        ]
        // The phrase is the whole message or what follows "<worktree>: ", optionally with " (detail)" after it.
        for (en, es) in phrases {
            let tr = calendarText(en, es)
            if message == en { return tr }
            if message.hasPrefix(en + " (") { return tr + String(message.dropFirst(en.count)) }
            if message.hasSuffix(": " + en) { return String(message.dropLast(en.count)) + tr }
            if let r = message.range(of: ": " + en + " (") {
                return String(message[..<r.lowerBound]) + ": " + tr + " (" + String(message[r.upperBound...])
            }
        }
        return message
    }

    static var trashConflict: String { CleanupText.trashConflictNotice.text() }
    static var autoEmptyTrash: String { CleanupText.autoEmptyTrashNotice.text() }

    static func sectionTitle(_ source: CleanupSourceID, lang: String? = appLanguage) -> String {
        let title: CleanupText
        switch source {
        case .toolCaches: title = .tools
        case .xcode: title = .xcodeAndroid
        case .docker: title = .docker
        case .xdgCache: title = .xdgCache
        case .worktrees: title = .agentCopies
        case .aiModels: title = .aiModels
        case .browsers, .appCaches: title = .appsAndBrowsers
        case .projects: title = .projectFolders
        case .bigFolders: title = .biggestItems
        case .agentHistory: title = .agentHistory
        }
        return title.text(lang: lang)
    }

    static func recommendedSummary(_ size: String, lang: String? = appLanguage) -> String {
        calendarText("You can free up ≈ \(size) without losing anything",
                     "Puedes liberar ≈ \(size) sin perder nada", preferredLanguage: lang)
    }

    static func lowDisk(_ level: SystemLevel?, lang: String? = appLanguage) -> String? {
        switch level {
        case .attention: return diskAttention.text(lang: lang)
        case .critical: return diskCritical.text(lang: lang)
        case .normal, nil: return nil
        }
    }

    static func doneMessage(freed: Int64, estimated: Int64, trashed: Int, lang: String? = appLanguage) -> String {
        let actual = diskBytes(max(0, freed))
        let estimate = diskBytes(max(0, estimated))
        var lines = [calendarText("Done: freed \(actual) (estimated \(estimate)).",
                                  "Listo: liberados \(actual) (estimado \(estimate)).", preferredLanguage: lang)]
        if trashed > 0 {
            lines.append(movedCopiesToTrash.text(lang: lang))
        }
        // A small fluctuation in available space is normal. Explain a shortfall of over half the estimate.
        if estimated > 0 && max(0, freed) < estimated - estimated / 2 {
            lines.append(localSnapshots.text(lang: lang))
        }
        return lines.joined(separator: "\n")
    }

    static func appCacheDetail(apps: Int, openApps: Int, lang: String? = appLanguage) -> String {
        calendarText("\(apps) apps · Open apps skipped: \(openApps)",
                     "\(apps) apps · Omitidas por estar abiertas: \(openApps)", preferredLanguage: lang)
    }

    static func closeApp(_ name: String, lang: String? = appLanguage) -> String {
        calendarText("Close \(name) to empty its cache.",
                     "Cierra \(name) para vaciar su caché.", preferredLanguage: lang)
    }

    static func toolCacheTitle(_ name: String, lang: String? = appLanguage) -> String {
        calendarText("\(name) cache", "Caché de \(name)", preferredLanguage: lang)
    }
}
