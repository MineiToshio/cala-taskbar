import Foundation

/// Offers Xcode cleanup and shows Android SDK and emulator storage for information.
struct XcodeSource: CleanupSource {
    let id: CleanupSourceID = .xcode
    private let xcodeBundleID = "com.apple.dt.Xcode"

    func discover(_ ctx: CleanupContext) -> [CleanupRow] {
        guard !ctx.isCancelled() else { return [] }
        var rows = fileRows(ctx)
        if xcodeFolder(ctx) != nil, let session = simulatorSession(ctx),
           let simulators = simulatorRow(session.tool, session.session, ctx) {
            rows.append(simulators)
        }
        return rows + androidRows(ctx)
    }

    func measure(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupEstimate? {
        guard row.source == id, !ctx.isCancelled(), !row.measureRoots.isEmpty else { return nil }
        let bytes = CleanupMeasure.exact(row.measureRoots, excluding: row.measureExcluding, isCancelled: ctx.isCancelled)
        guard !ctx.isCancelled() else { return nil }
        return .init(bytes: bytes, kind: row.id == "xcode:unavailable-simulators" ? .upTo : .exact)
    }

    func perform(_ row: CleanupRow, _ ctx: CleanupContext) -> CleanupRunResult {
        let unavailable = CleanupRunResult(rowID: row.id, done: false,
                                           problems: [tx("Xcode: this option is no longer available.", "Xcode: la opción ya no está disponible.")])
        guard row.source == id, row.isSelectable, !ctx.isCancelled() else { return unavailable }
        if let reason = row.appBlockReason(ctx.runningApps) {
            return .init(rowID: row.id, done: false, problems: [reason])
        }

        if row.id == "xcode:unavailable-simulators" {
            guard xcodeFolder(ctx) != nil, let (tool, session) = simulatorSession(ctx),
                  let current = simulatorRow(tool, session, ctx), current.isSelectable,
                  case let .commands(approved) = row.operation, approved.count == 1,
                  approved[0] == deleteSimulators(tool, paths: row.paths) else { return unavailable }
            let availableForDeletion = Set(current.paths)
            let paths = row.paths.filter(availableForDeletion.contains)
            guard !paths.isEmpty else { return unavailable }
            let output = session.run(deleteSimulators(tool, paths: paths))
            guard session.succeeded(output) else {
                return .init(rowID: row.id, done: false, problems: [session.problem(output, tool: "simctl")])
            }
            let complete = paths.count == row.paths.count
            return .init(rowID: row.id, done: complete, problems: complete ? [] : [tx("Simulators that changed were kept.", "Se conservaron los simuladores que cambiaron.")])
        }

        guard let current = fileRows(ctx).first(where: { $0.id == row.id }),
              current.isSelectable, current.operation == row.operation,
              case let .emptyContents(roots, keep) = current.operation,
              roots.allSatisfy({ CleanupFS.isAcceptableRoot($0, home: ctx.home) }), !ctx.isCancelled() else { return unavailable }
        var context = ctx
        context.approvedEntries = row.identities
        let problems = CleanupFS.emptyContents(roots: roots, keep: keep, context: context)
        return .init(rowID: row.id, done: problems.isEmpty, problems: problems)
    }

    private func xcodeFolder(_ ctx: CleanupContext) -> URL? {
        homeDirectory("Library/Developer/Xcode", ctx)
    }

    private func fileRows(_ ctx: CleanupContext) -> [CleanupRow] {
        guard let xcode = xcodeFolder(ctx) else { return [] }
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: xcode, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        let derived = realDirectory(xcode.appendingPathComponent("DerivedData"))
        let support = entries.filter { $0.lastPathComponent.hasSuffix("DeviceSupport") }
            .compactMap(realDirectory).sorted { $0.path < $1.path }
        let isXcodeOpen = ctx.runningApps.contains { $0.bundleID?.caseInsensitiveCompare(xcodeBundleID) == .orderedSame }
        let needsUsageCheck = ([derived].compactMap { $0 } + support).contains { ctx.sameVolumeAsHome($0.path) }
        let busy = needsUsageCheck && !isXcodeOpen ? ctx.busyPaths() : nil
        var rows: [CleanupRow] = []
        if let derived {
            // Only approve named build outputs. SourcePackages can contain edited checkouts,
            // untracked files and local commits even when the Git working tree looks clean.
            let shared = ["ModuleCache.noindex", "SDKStatCaches.noindex", "SymbolCache.noindex"]
            let output = ["Build", "Index.noindex", "Logs"]
            var roots = shared.compactMap { realDirectory(derived.appendingPathComponent($0)) }
            let children = (try? FileManager.default.contentsOfDirectory(at: derived, includingPropertiesForKeys: nil)) ?? []
            for project in children where project.lastPathComponent.lowercased() != "sourcepackages" {
                guard !ctx.isCancelled(), realDirectory(project) != nil, !shared.contains(project.lastPathComponent) else { continue }
                roots += output.compactMap { realDirectory(project.appendingPathComponent($0)) }
            }
            if let row = cacheRow(derived, roots: roots, key: "derived-data", title: tx("Xcode build data", "Datos de compilación de Xcode"),
                                  detail: tx("Xcode regenerates this data when you build again.", "Xcode los genera cuando vuelves a compilar."), safety: .safe,
                                  isXcodeOpen: isXcodeOpen, busy: busy, ctx: ctx) { rows.append(row) }
        }
        if let archives = realDirectory(xcode.appendingPathComponent("Archives")) {
            rows.append(informationRow(archives, key: "archives", title: tx("Xcode archives", "Archivos de Xcode"),
                                       detail: tx("Builds archived for distribution. You can view them in Finder.", "Compilaciones archivadas para distribución. Puedes verlas en Finder.")))
        }
        for directory in support {
            if let row = cacheRow(directory, roots: [directory], key: "device-support:" + directory.lastPathComponent,
                                 title: directory.lastPathComponent,
                                 detail: tx("Support files for debugging on devices.", "Archivos de soporte para depurar en dispositivos."),
                                 warning: tx("Xcode will copy them from the device again. This may take a while.", "Xcode volverá a copiarlos desde el dispositivo. Puede tardar."),
                                 safety: .review, isXcodeOpen: isXcodeOpen, busy: busy, ctx: ctx) { rows.append(row) }
        }
        return rows
    }

    private func cacheRow(_ directory: URL, roots: [URL], key: String, title: String, detail: String, warning: String? = nil,
                          safety: CleanupSafety, isXcodeOpen: Bool, busy: [String]?, ctx: CleanupContext) -> CleanupRow? {
        let path = directory.path
        let protected = CacheSourceSupport.protectedDataPaths(ctx)
        let eligible = roots.map(\.path).filter {
            !CacheSourceSupport.overlaps($0, any: protected)
        }.sorted()
        guard !eligible.isEmpty else { return nil }
        guard ctx.sameVolumeAsHome(path), eligible.allSatisfy(ctx.sameVolumeAsHome) else {
            return informationRow(directory, key: key, title: title, detail: tx("This folder is on another volume.", "Esta carpeta está en otro volumen."))
        }
        let reason: String?
        if isXcodeOpen {
            // The window tracks Xcode independently. The usage check runs again before cleanup.
            reason = nil
        } else if let busy {
            let inUse = busy.contains { CacheSourceSupport.contains(WorktreeCleanupCore.realPath($0), in: path) }
            reason = inUse ? tx("The folder is in use.", "La carpeta está en uso.") : nil
        } else {
            reason = tx("Could not check whether the folder is in use.", "No se pudo comprobar si la carpeta está en uso.")
        }
        let offer = CleanupRow(id: "xcode:" + key, source: id, title: title, detail: detail, warning: warning,
                     paths: eligible, measureRoots: eligible, safety: safety, recognized: true,
                     autoMarkable: safety == .safe, requiresClosedApps: [xcodeBundleID], blockedReason: reason,
                     operation: .emptyContents(roots: eligible, keep: []), revealPath: path)
        return CacheSourceSupport.validated(offer, layout: "xcode", ctx: ctx)
    }

    private func simulatorSession(_ ctx: CleanupContext) -> (tool: String, session: CleanupDeveloperToolSession)? {
        guard ctx.tools.developerToolsInstalled, let tool = ctx.tools.executable("xcrun"), tool.hasPrefix("/"),
              var session = CleanupDeveloperToolSession(ctx) else { return nil }
        session.environment.removeValue(forKey: "SIMULATOR_DEVICE_SET_PATH")
        return (tool, session)
    }

    private func simulatorRow(_ tool: String, _ session: CleanupDeveloperToolSession, _ ctx: CleanupContext) -> CleanupRow? {
        struct DeviceList: Decodable {
            struct Device: Decodable {
                let udid: String
                let dataPath: String?
                let isAvailable: Bool?
            }
            let devices: [String: [Device]]
        }

        guard let deviceRoot = homeDirectory("Library/Developer/CoreSimulator/Devices", ctx) else { return nil }
        let output = session.run(.init(executable: tool,
                                       arguments: ["simctl", "list", "devices", "unavailable", "--json"], timeout: 10))
        guard session.succeeded(output),
              let list = try? JSONDecoder().decode(DeviceList.self, from: Data(output.stdout.utf8)) else { return nil }
        let protected = CacheSourceSupport.protectedDataPaths(ctx)
        var roots: Set<String> = []
        for device in list.devices.values.joined() {
            guard device.isAvailable == false, UUID(uuidString: device.udid) != nil,
                  let directory = realDirectory(deviceRoot.appendingPathComponent(device.udid)),
                  ctx.sameVolumeAsHome(directory.path),
                  !CacheSourceSupport.overlaps(directory.path, any: protected) else { return nil }
            if let dataPath = device.dataPath {
                let expected = directory.appendingPathComponent("data").path
                guard dataPath.hasPrefix("/"), WorktreeCleanupCore.realPath(dataPath) == expected else { return nil }
            }
            roots.insert(directory.path)
        }
        guard !roots.isEmpty else { return nil }
        let paths = roots.sorted()
        return .init(id: "xcode:unavailable-simulators", source: id, title: tx("Unavailable simulators", "Simuladores no disponibles"),
                     detail: tx("Virtual devices whose runtimes are no longer available.", "Dispositivos virtuales cuyos runtimes ya no están disponibles."),
                     warning: tx("The data on these simulators will be deleted.", "Se eliminarán los datos de estos simuladores."),
                     paths: paths, measureRoots: paths, safety: .review, recognized: true, autoMarkable: false,
                     operation: .commands([deleteSimulators(tool, paths: paths)]))
    }

    private func deleteSimulators(_ tool: String, paths: [String]) -> ToolCommand {
        let ids = paths.map { URL(fileURLWithPath: $0).lastPathComponent }
        return .init(executable: tool, arguments: ["simctl", "delete"] + ids, timeout: 120)
    }

    private func androidRows(_ ctx: CleanupContext) -> [CleanupRow] {
        var rows: [CleanupRow] = []
        let variables = ctx.environment.variables
        let home = URL(fileURLWithPath: WorktreeCleanupCore.realPath(ctx.home))
        let sdk = [variables["ANDROID_HOME"], variables["ANDROID_SDK_ROOT"], home.appendingPathComponent("Library/Android/sdk").path]
            .compactMap { $0 }
            .lazy.filter { $0.hasPrefix("/") }
            .compactMap { realDirectory(URL(fileURLWithPath: $0)) }
            .first { $0.path != "/" && $0.path != home.path && !home.path.hasPrefix($0.path + "/") }
        if let sdk {
            rows.append(informationRow(sdk, key: "android-sdk", title: tx("Android SDK", "SDK de Android"),
                                       detail: tx("You can manage SDK packages in Android Studio.", "Puedes administrar los paquetes del SDK desde Android Studio.")))
        }
        if let avd = homeDirectory(".android/avd", ctx), avd.path != sdk?.path {
            rows.append(informationRow(avd, key: "android-avd", title: tx("Android emulators", "Emuladores de Android"),
                                       detail: tx("You can manage virtual devices in Android Studio.", "Puedes administrar los dispositivos virtuales desde Android Studio.")))
        }
        return rows
    }

    private func informationRow(_ directory: URL, key: String, title: String, detail: String) -> CleanupRow {
        .init(id: "xcode:" + key, source: id, title: title, detail: detail,
              paths: [directory.path], measureRoots: [directory.path], safety: .showOnly,
              recognized: true, autoMarkable: false, operation: .none, revealPath: directory.path)
    }

    private func homeDirectory(_ relative: String, _ ctx: CleanupContext) -> URL? {
        realDirectory(URL(fileURLWithPath: WorktreeCleanupCore.realPath(ctx.home)).appendingPathComponent(relative))
    }

    private func realDirectory(_ url: URL) -> URL? {
        CacheSourceSupport.isRealDirectory(url.path) ? url : nil
    }
}
