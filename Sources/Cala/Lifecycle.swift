import AppKit
import ServiceManagement

/// Open at login through macOS's own Login Items (System Settings → General → Login Items), so the user sees and
/// controls it there. Replaces the LaunchAgent that older versions wrote by hand.
enum LoginItem {
    private static let registrationPathKey = "loginItemRegistrationPath"
    private static let desiredKey = "loginItemDesired"
    private static var defaults: UserDefaults { .standard }
    static var savedPreference: Bool? { defaults.object(forKey: desiredKey) as? Bool }

    private static var status: LoginItemPolicy.Status {
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notRegistered, .notFound: return .missing
        @unknown default: return .unknown
        }
    }

    static var preference: LoginItemPolicy.Preference {
        let registeredPath = defaults.string(forKey: registrationPathKey)
        let current = status
        let path = AppLocation.bundleURL.path
        let rebind = LoginItemPolicy.rebind(desired: true, status: current, registeredPath: registeredPath,
                                           bundlePath: path, firstSharedLaunch: path == "/Applications/Cala.app")
        return LoginItemPolicy.preference(saved: savedPreference, registeredPath: registeredPath, status: current,
                                          pointsToPreviousBundle: AppLocation.isInstalled && rebind == .replace)
    }

    static func retry() {
        let choice = preference
        if choice.desired, status == .enabled { rebindAfterMove() }
        else { set(choice.desired) }
    }

    private static var legacyAgents: [URL] {
        let agents = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents")
        return ["local.cala.plist", "local.mactaskbar.plist"].map { agents.appendingPathComponent($0) }
    }

    /// Save the user's choice even if Service Management can't apply it yet.
    @discardableResult
    static func set(_ on: Bool) -> Bool {
        defaults.set(on, forKey: desiredKey)
        let current = status
        do {
            if on {
                if current == .requiresApproval { return true }
                if current != .enabled { try SMAppService.mainApp.register() }
                defaults.set(AppLocation.bundleURL.path, forKey: registrationPathKey)
            } else {
                if current != .missing { try SMAppService.mainApp.unregister() }
                defaults.removeObject(forKey: registrationPathKey)
            }
            log("login item: \(on ? "on" : "off") status=\(SMAppService.mainApp.status.rawValue)")
            return true
        } catch {
            log("login item: \(on ? "register" : "unregister") failed: \(error)")
            return false
        }
    }

    static func rebindAfterMove() {
        guard AppLocation.isInstalled else { return }
        let path = AppLocation.bundleURL.path
        let registeredPath = defaults.string(forKey: registrationPathKey)
        let current = status
        let desired = LoginItemPolicy.preference(saved: savedPreference, registeredPath: registeredPath,
                                                 status: current).desired
        // An existing registration is evidence of intent for upgrades from builds that saved no preference.
        if savedPreference == nil, desired { defaults.set(true, forKey: desiredKey) }
        let action = LoginItemPolicy.rebind(desired: desired, status: current, registeredPath: registeredPath,
                                           bundlePath: path, firstSharedLaunch: path == "/Applications/Cala.app")
        guard action != .none else {
            if current == .enabled, registeredPath == nil { defaults.set(path, forKey: registrationPathKey) }
            return
        }
        log("login item: rebinding from \(registeredPath ?? "an existing preference") to \(path)")
        if action == .replace {
            do { try SMAppService.mainApp.unregister() }
            catch {
                log("login item: unregister before rebinding failed: \(error)")
                return
            }
        }
        set(true)
    }

    /// Older versions started at login through a LaunchAgent pointing at a fixed path. Move that choice to Login Items
    /// once, keeping it on only if it was on, and only for an installed copy (never a build folder).
    static func migrateLegacy() {
        guard AppLocation.isInstalled, legacyAgents.contains(where: { FileManager.default.fileExists(atPath: $0.path) })
        else { return }
        if savedPreference == nil { defaults.set(true, forKey: desiredKey) }
        removeLegacyAgents()
    }

    static func removeLegacyAgents() {
        let fm = FileManager.default
        let found = legacyAgents.filter { fm.fileExists(atPath: $0.path) }
        guard !found.isEmpty else { return }
        for url in found { try? fm.removeItem(at: url) }
        log("login item: removed legacy launch agent(s) \(found.map(\.lastPathComponent))")
    }

    static func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

/// Where the running copy lives, and moving it to Applications.
enum AppLocation {
    static var bundleURL: URL { Bundle.main.bundleURL.resolvingSymlinksInPath() }

    /// In /Applications or ~/Applications.
    static var isInstalled: Bool {
        let path = bundleURL.deletingLastPathComponent().path
        let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path
        return path == "/Applications" || path == home
    }

    /// macOS runs a downloaded app from a random read-only folder until it is moved ("App Translocation").
    static var isTranslocated: Bool { bundleURL.path.contains("/AppTranslocation/") }

    /// Opened from the disk image itself.
    static var onDiskImage: Bool { bundleURL.path.hasPrefix("/Volumes/") }

    /// The original location of a translocated app (where the user double-clicked it), if macOS tells us.
    private static func originalURL() -> URL? {
        guard isTranslocated,
              let handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY) else { return nil }
        defer { dlclose(handle) }
        typealias Fn = @convention(c) (CFURL, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFURL>?
        guard let sym = dlsym(handle, "SecTranslocateCreateOriginalPathForURL") else { return nil }
        let fn = unsafeBitCast(sym, to: Fn.self)
        return fn(bundleURL as CFURL, nil)?.takeRetainedValue() as URL?
    }

    /// Copies Cala into /Applications (or ~/Applications when that is not writable), moves the downloaded copy to the
    /// Trash when possible, and opens the new copy. Returns an error message for the user, or nil on success.
    static func moveToApplications() -> String? {
        let fm = FileManager.default
        let system = URL(fileURLWithPath: "/Applications", isDirectory: true)
        let user = fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        let folder = fm.isWritableFile(atPath: system.path) ? system : user
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = folder.appendingPathComponent(bundleURL.lastPathComponent)
        let source = originalURL() ?? bundleURL
        let staged = folder.appendingPathComponent(".cala-move-\(UUID().uuidString)")
        var trashed: NSURL?
        defer { try? fm.removeItem(at: staged) }
        do {
            try fm.copyItem(at: bundleURL, to: staged)
            if fm.fileExists(atPath: destination.path) {
                // An older copy: put it in the Trash rather than deleting it.
                try fm.trashItem(at: destination, resultingItemURL: &trashed)
            }
            try fm.moveItem(at: staged, to: destination)
        } catch {
            if let trashed = trashed as URL? {
                do { try fm.moveItem(at: trashed, to: destination) }
                catch { log("move: could not put back the previous copy: \(error)") }
            }
            log("move: copy to \(folder.path) failed: \(error)")
            return tx("Could not copy Cala to \(folder.path). Drag it to Applications in Finder instead.",
                      "No se pudo copiar Cala a \(folder.path). Arrástrala a Aplicaciones en Finder.")
        }
        // Only the downloaded copy: never the disk image (read-only) and never the new copy.
        if !source.path.hasPrefix("/Volumes/"), source.standardizedFileURL != destination.standardizedFileURL {
            try? fm.trashItem(at: source, resultingItemURL: nil)
        }
        log("move: installed at \(destination.path)")
        Relaunch.open(destination)
        return nil
    }
}

enum Relaunch {
    private static var pending: (app: URL, inBackground: Bool)?
    /// The update helper is watching and opens Cala again (new or rolled back) once this copy has quit.
    private static var helperReopens = false

    /// True while quitting for a relaunch, so the Dock and the like are not given back just to be taken again.
    static var isRelaunching: Bool { pending != nil || helperReopens }

    static func open(_ app: URL = AppLocation.bundleURL, inBackground: Bool = false) {
        guard pending == nil else { return }
        pending = (app, inBackground)
        defer { pending = nil }
        NSApp.terminate(nil)
    }

    /// Quit so the update helper can swap the bundle and reopen Cala.
    static func quitForUpdate() {
        // Outside the caller's main-queue block, so a mail account being saved can finish while AppKit waits.
        RunLoop.main.perform(inModes: [.common]) {
            helperReopens = true
            defer { helperReopens = false }
            NSApp.terminate(nil)
        }
    }

    /// Start the helper only after AppKit commits to quitting and module cleanup has finished.
    static func openAfterTermination() {
        guard let request = pending else { return }
        pending = nil
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        let script = """
        for i in $(/usr/bin/seq 1 600); do
            kill -0 "$1" 2>/dev/null || break
            /bin/sleep 0.1
        done
        shift
        exec /usr/bin/open "$@" "$0"
        """
        p.arguments = ["-c", script, request.app.path, String(ProcessInfo.processInfo.processIdentifier)]
        if request.inBackground { p.arguments?.append("-g") }
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { log("relaunch: could not schedule: \(error)") }
    }
}

/// Removes everything Cala added to this Mac and then moves the app to the Trash.
enum Uninstaller {
    /// The saved sign-ins are being deleted: a second click must not start another uninstall.
    private static var running = false
    /// What macOS already refused to put back in an earlier try.
    private static var refused: Set<String> = []

    static func confirmAndRun(store: ConfigStore) {
        guard !running else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = tx("Uninstall Cala?", "¿Desinstalar Cala?")
        alert.informativeText = tx("""
        Cala will put back the Dock and menu bar as they were, stop opening at login, remove its settings, its logs \
        and the passwords and sign-ins saved for Mail, Google Tasks, Vercel and Sentry (and its Claude Code statusLine \
        entry, if you turned it on) and move itself to the Trash.

        Permissions you granted stay listed in System Settings → Privacy & Security until you remove them there.
        """, """
        Cala devolverá el Dock y la barra de menús a como estaban, dejará de abrirse al iniciar sesión, borrará sus \
        ajustes, sus registros y las contraseñas y accesos guardados de Correo, Google Tasks, Vercel y Sentry (y su \
        entrada statusLine de Claude Code, si la activaste) y se moverá a la Papelera.

        Los permisos que diste siguen en Ajustes del Sistema → Privacidad y seguridad hasta que los quites allí.
        """)
        alert.addButton(withTitle: tx("Cancel", "Cancelar"))
        alert.addButton(withTitle: tx("Uninstall", "Desinstalar")).hasDestructiveAction = true
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        guard LoginFocusHelper.hasInstalledFiles else { run(store: store); return }
        DispatchQueue.global(qos: .userInitiated).async {
            let removed = LoginFocusHelper.manage(.remove)
            // From the run loop: the alerts here and in run(store:) must not hold the main queue while they are up.
            // Default mode only, so they wait for an alert or menu that is already open.
            DispatchQueue.main.async {
                RunLoop.main.perform(inModes: [.default]) {
                    if removed {
                        run(store: store)
                    } else {
                        let alert = NSAlert()
                        alert.messageText = tx("Cala couldn't remove its login helper", "Cala no pudo quitar su ayudante de inicio de sesión")
                        alert.informativeText = tx("If you continue, the helper stays in /Library. To remove it later, put Cala back from the Trash, open it, and choose Settings → Tray → Remove helper.",
                                                   "Si continúas, el ayudante seguirá en /Library. Para quitarlo más adelante, recupera Cala de la Papelera, ábrela y elige Configuración → Bandeja → Quitar ayudante.")
                        alert.addButton(withTitle: tx("Cancel", "Cancelar"))
                        alert.addButton(withTitle: tx("Uninstall anyway", "Desinstalar de todos modos")).hasDestructiveAction = true
                        if alert.runModal() == .alertSecondButtonReturn { run(store: store) }
                    }
                }
            }
        }
    }

    private static func run(store: ConfigStore) {
        // Two confirmations can get here when the second click came while the login helper was being removed.
        guard !running else { return }
        log("uninstall: start")
        do {
            try UsageService.shared.removeStatusLineNow(config: store.config)
        } catch {
            log("uninstall: Claude statusLine cleanup failed: \(error)")
            warn(tx("Cala couldn’t remove its Claude Code command", "Cala no pudo retirar su comando de Claude Code"),
                 tx("Cala is still installed. Check the Claude Code settings file and retry. \(error.localizedDescription)",
                    "Cala sigue instalada. Revisa el archivo de ajustes de Claude Code y vuelve a intentarlo. \(error.localizedDescription)"))
            return
        }
        // 1. Give back what Cala changed in the system. If macOS refuses, stop while Cala can still try again.
        let dockRestored = DockControl.restoreForUninstall(store)
        guard dockRestored || goesOn(without: "the Dock", store,
            tx("Cala couldn’t put the Dock back", "Cala no pudo devolver el Dock a como estaba"),
            retry: tx("Cala is still installed. Wait a moment and try again.",
                      "Cala sigue instalada. Espera un momento y vuelve a intentarlo."),
            anyway: tx("If you continue, Cala’s settings stay on this Mac and the Dock may stay hidden. To show it, turn off “Automatically hide and show the Dock” in System Settings → Desktop & Dock.",
                       "Si continúas, los ajustes de Cala se quedan en este Mac y el Dock puede seguir oculto. Para mostrarlo, desactiva “Ocultar y mostrar el Dock automáticamente” en Ajustes del Sistema → Escritorio y Dock."))
        else { return }
        MenuBarControl.setHidden(false, store)
        if !ModuleRegistry.shared.isRunning(.bar) { MenuBarControl.onBarStop(store) }
        MenuBarIcons.restoreForTrayStop(store)
        // 2. Stop starting at login and stop the crash watchdog.
        let loginRemoved = LoginItem.set(false)
        guard loginRemoved || goesOn(without: "the login item", store,
            tx("Cala couldn’t stop opening at login", "Cala no pudo dejar de abrirse al iniciar sesión"),
            retry: tx("Cala is still installed. Remove Cala in System Settings → General → Login Items and try again.",
                      "Cala sigue instalada. Quita Cala en Ajustes del Sistema → General → Ítems de inicio y vuelve a intentarlo."),
            anyway: tx("If you continue, Cala’s settings stay on this Mac and Cala may stay listed in System Settings → General → Login Items. You can remove it there.",
                       "Si continúas, los ajustes de Cala se quedan en este Mac y Cala puede seguir en la lista de Ajustes del Sistema → General → Ítems de inicio. Puedes quitarla allí."))
        else { return }
        // 3. The saved sign-ins, while the files that list their accounts still exist.
        running = true
        Task { @MainActor in
            let kept = await UninstallCredentials.remove(savedCredentials())
            // On the run loop, not the main queue: quitting may have to wait for work on that queue.
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue) {
                running = false
                if !kept.isEmpty {
                    let names = ListFormatter()
                    names.locale = Locale(identifier: tx("en", "es"))
                    let services = names.string(from: kept) ?? kept.joined(separator: ", ")
                    warn(tx("Some saved sign-ins are still on this Mac", "Algunos accesos guardados siguen en este Mac"),
                         tx("Cala couldn’t delete what it saved for \(services). To delete it yourself, open Keychain Access and search for “Cala”. Cala will now finish uninstalling.",
                            "Cala no pudo borrar lo que guardó para \(services). Para borrarlo tú, abre Acceso a Llaveros y busca “Cala”. Ahora Cala terminará de desinstalarse."))
                }
                removeFiles(store: store, dockRestored: dockRestored, loginRemoved: loginRemoved)
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }

    /// The first time macOS refuses, the uninstall stops while Cala can still try again. If it keeps refusing, the person
    /// may go on without it: otherwise nobody in that state could ever uninstall Cala.
    private static func goesOn(without what: String, _ store: ConfigStore, _ title: String, retry: String, anyway: String) -> Bool {
        let firstTime = refused.insert(what).inserted
        let goesOn = warn(title, firstTime ? retry : anyway, offersToGoOn: !firstTime)
        log("uninstall: \(goesOn ? "going on" : "stopped"), macOS did not restore \(what)")
        // Cala stays: bring back the usage checks that removing the Claude command stopped.
        if !goesOn, ModuleRegistry.shared.tray.isServiceRunning(.usage) { UsageService.shared.start(store: store, visible: true) }
        return goesOn
    }

    @discardableResult
    private static func warn(_ title: String, _ text: String, offersToGoOn: Bool = false) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = text
        if offersToGoOn {
            alert.addButton(withTitle: tx("Cancel", "Cancelar"))
            alert.addButton(withTitle: tx("Uninstall anyway", "Desinstalar de todos modos")).hasDestructiveAction = true
        }
        return alert.runModal() == .alertSecondButtonReturn
    }

    @MainActor private static func savedCredentials() -> [UninstallCredentials.Step] {
        let mail = MailService.shared.credentialRemovalForUninstall()
        var steps = [
            UninstallCredentials.Step(service: tx("Mail", "Correo"), remove: { try await UninstallCredentials.blocking(mail) }),
            UninstallCredentials.Step(service: "Google Tasks",
                                      remove: { try await TasksService.shared.disconnectForUninstall() },
                                      afterwards: { await TasksService.shared.finishRevocation() })
        ]
        for provider in ProjectsProvider.allCases {
            steps.append(.init(service: provider.name, remove: {
                try await UninstallCredentials.blocking { try ProjectsTokenStore.shared.removeForUninstall(provider) }
            }))
        }
        return steps
    }

    private static func removeFiles(store: ConfigStore, dockRestored: Bool, loginRemoved: Bool) {
        let fm = FileManager.default
        LoginItem.removeLegacyAgents()
        Watchdog.cleanExit()
        // The settings file can outlive an incomplete cleanup: keep the user's own choice in it.
        store.disableSaving()
        store.config.relaunchOnCrash = false
        Watchdog.sync(store)
        // 4. Settings, logs, caches and preferences.
        let menuBarRestored = !store.config.menuBarBackupSaved && store.config.menuBarIconBackupV2.isEmpty
        let removeSupport = dockRestored && loginRemoved && menuBarRestored
        if !removeSupport { log("uninstall: system cleanup incomplete, keeping Application Support") }
        let app = AppLocation.bundleURL
        let support = AppPaths.supportDirectory
        let legacy = AppPaths.legacySupportDirectory
        var webData: [String] = []
        if let id = Bundle.main.bundleIdentifier, !id.isEmpty, id != ".", id != "..", !id.contains("/") {
            UserDefaults.standard.removePersistentDomain(forName: id)
            UserDefaults.standard.synchronize()
            let library = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library")
            for path in ["Caches/\(id)", "Saved Application State/\(id).savedState"] {
                try? fm.removeItem(at: library.appendingPathComponent(path))
            }
            webData = ["HTTPStorages/\(id)", "HTTPStorages/\(id).binarycookies", "WebKit/\(id)"]
                .map { library.appendingPathComponent($0).standardizedFileURL.path }
        }
        // 5. The app goes to the Trash (recoverable; a running app can be moved). The support folder is removed by a
        // helper once Cala has quit, because the log and the watchdog live there.
        do { try fm.trashItem(at: app, resultingItemURL: nil) } catch { log("uninstall: could not trash the app: \(error)") }
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].standardizedFileURL.path
        let folders = (removeSupport ? [support, legacy] : []).map(\.standardizedFileURL.path).filter {
            // Only Cala's own folders, never anything else.
            ($0 == base + "/Cala" || $0 == base + "/MacTaskbar")
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        let script = """
        while kill -0 "$1" 2>/dev/null; do /bin/sleep 0.1; done
        shift
        while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do
            f="$1"
            shift
            backups="$f/Worktree Backups"
            if [ ! -L "$f" ] && [ -d "$backups" ] &&
                { [ -L "$backups" ] || ! contents=$(/usr/bin/find "$backups" -mindepth 1 -maxdepth 1 -print -quit) || [ -n "$contents" ]; }; then
                /usr/bin/find "$f" -mindepth 1 -maxdepth 1 ! -name 'Worktree Backups' -exec /bin/rm -rf -- {} +
            else
                /bin/rm -rf -- "$f"
            fi
        done
        if [ "$#" -gt 0 ]; then shift; fi
        for f in "$@"; do /bin/rm -rf -- "$f"; done
        """
        p.arguments = ["-c", script, "cala-uninstall", String(ProcessInfo.processInfo.processIdentifier)] + folders + ["--"] + webData
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try? p.run()
        log("uninstall: done, quitting")
        NSApp.terminate(nil)
    }
}
