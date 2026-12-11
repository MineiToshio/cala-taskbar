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
                                           problems: ["Xcode: la opción ya no está disponible."])
        guard row.source == id, row.isSelectable, !ctx.isCancelled() else { return unavailable }

        if row.id == "xcode:unavailable-simulators" {
            guard xcodeFolder(ctx) != nil, let (tool, session) = simulatorSession(ctx),
                  let current = simulatorRow(tool, session, ctx), current.isSelectable,
                  current.paths == row.paths, current.operation == row.operation,
                  case let .commands(commands) = current.operation, let command = commands.first else { return unavailable }
            let output = session.run(command)
            let done = session.succeeded(output)
            return .init(rowID: row.id, done: done, problems: done ? [] : [session.problem(output, tool: "simctl")])
        }

        guard let current = fileRows(ctx).first(where: { $0.id == row.id }),
              current.isSelectable, current.operation == row.operation,
              case let .emptyContents(roots, keep) = current.operation,
              roots.allSatisfy({ CleanupFS.isAcceptableRoot($0, home: ctx.home) }), !ctx.isCancelled() else { return unavailable }
        let problems = CleanupFS.emptyContents(roots: roots, keep: keep, context: ctx)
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
            rows.append(cacheRow(derived, key: "derived-data", title: "Datos de compilación de Xcode",
                                 detail: "Xcode los genera cuando vuelves a compilar.", safety: .safe,
                                 isXcodeOpen: isXcodeOpen, busy: busy, ctx: ctx))
        }
        if let archives = realDirectory(xcode.appendingPathComponent("Archives")) {
            rows.append(informationRow(archives, key: "archives", title: "Archivos de Xcode",
                                       detail: "Compilaciones archivadas para distribución. Puedes verlas en Finder."))
        }
        for directory in support {
            rows.append(cacheRow(directory, key: "device-support:" + directory.lastPathComponent,
                                 title: directory.lastPathComponent,
                                 detail: "Archivos de soporte para depurar en dispositivos.",
                                 warning: "Xcode volverá a copiarlos desde el dispositivo. Puede tardar.",
                                 safety: .review, isXcodeOpen: isXcodeOpen, busy: busy, ctx: ctx))
        }
        return rows
    }

    private func cacheRow(_ directory: URL, key: String, title: String, detail: String, warning: String? = nil,
                          safety: CleanupSafety, isXcodeOpen: Bool, busy: [String]?, ctx: CleanupContext) -> CleanupRow {
        let path = directory.path
        guard ctx.sameVolumeAsHome(path) else {
            return informationRow(directory, key: key, title: title, detail: "Esta carpeta está en otro volumen.")
        }
        let reason: String?
        if isXcodeOpen {
            reason = "Cierra Xcode para liberar este espacio."
        } else if let busy {
            reason = busy.contains { $0 == path || $0.hasPrefix(path + "/") } ? "La carpeta está en uso." : nil
        } else {
            reason = "No se pudo comprobar si la carpeta está en uso."
        }
        return .init(id: "xcode:" + key, source: id, title: title, detail: detail, warning: warning,
                     paths: [path], measureRoots: [path], safety: safety, recognized: true,
                     autoMarkable: safety == .safe, requiresClosedApps: [xcodeBundleID], blockedReason: reason,
                     operation: .emptyContents(roots: [path], keep: []), revealPath: path)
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
        var roots: Set<String> = []
        for device in list.devices.values.joined() {
            guard device.isAvailable != true, UUID(uuidString: device.udid) != nil,
                  let directory = realDirectory(deviceRoot.appendingPathComponent(device.udid)),
                  ctx.sameVolumeAsHome(directory.path) else { return nil }
            if let dataPath = device.dataPath {
                let expected = directory.appendingPathComponent("data").path
                guard dataPath.hasPrefix("/"), URL(fileURLWithPath: dataPath).resolvingSymlinksInPath().path == expected else { return nil }
            }
            roots.insert(directory.path)
        }
        guard !roots.isEmpty else { return nil }
        let paths = roots.sorted()
        return .init(id: "xcode:unavailable-simulators", source: id, title: "Simuladores no disponibles",
                     detail: "Dispositivos virtuales cuyos runtimes ya no están disponibles.",
                     paths: paths, measureRoots: paths, safety: .safe, recognized: true, autoMarkable: true,
                     operation: .commands([.init(executable: tool, arguments: ["simctl", "delete", "unavailable"], timeout: 120)]))
    }

    private func androidRows(_ ctx: CleanupContext) -> [CleanupRow] {
        var rows: [CleanupRow] = []
        let variables = ctx.environment.variables
        let home = URL(fileURLWithPath: ctx.home).resolvingSymlinksInPath()
        let sdk = [variables["ANDROID_HOME"], variables["ANDROID_SDK_ROOT"], home.appendingPathComponent("Library/Android/sdk").path]
            .compactMap { $0 }
            .lazy.filter { $0.hasPrefix("/") }
            .compactMap { realDirectory(URL(fileURLWithPath: $0)) }
            .first { $0.path != "/" && $0.path != home.path && !home.path.hasPrefix($0.path + "/") }
        if let sdk {
            rows.append(informationRow(sdk, key: "android-sdk", title: "SDK de Android",
                                       detail: "Puedes administrar los paquetes del SDK desde Android Studio."))
        }
        if let avd = homeDirectory(".android/avd", ctx), avd.path != sdk?.path {
            rows.append(informationRow(avd, key: "android-avd", title: "Emuladores de Android",
                                       detail: "Puedes administrar los dispositivos virtuales desde Android Studio."))
        }
        return rows
    }

    private func informationRow(_ directory: URL, key: String, title: String, detail: String) -> CleanupRow {
        .init(id: "xcode:" + key, source: id, title: title, detail: detail,
              paths: [directory.path], measureRoots: [directory.path], safety: .showOnly,
              recognized: true, autoMarkable: false, operation: .none, revealPath: directory.path)
    }

    private func homeDirectory(_ relative: String, _ ctx: CleanupContext) -> URL? {
        realDirectory(URL(fileURLWithPath: ctx.home).resolvingSymlinksInPath().appendingPathComponent(relative))
    }

    private func realDirectory(_ url: URL) -> URL? {
        let canonical = url.resolvingSymlinksInPath()
        guard canonical.path == url.standardizedFileURL.path,
              let properties = try? canonical.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              properties.isDirectory == true, properties.isSymbolicLink == false else { return nil }
        return canonical
    }

}
