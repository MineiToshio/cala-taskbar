import AppKit
import Combine

final class TrayModule: CalaModule {
    let id = ModuleID.tray
    private(set) var isRunning = false
    private(set) var flyout: FlyoutController?
    private let store: ConfigStore
    private unowned let bar: BarModule
    private var shellReady = false
    private var runID: UUID?
    private var wakeObserver: NSObjectProtocol?
    private var placeObserver: AnyCancellable?
    private var musicPlayerObserver: NSObjectProtocol?
    /// The services running now; `reconcile` keeps it equal to `TrayServicePlan.wanted` for the shown items.
    private(set) var services = Set<TrayService>()
    private var lastTray = Date.distantPast
    private var lastCalendar = Date.distantPast
    private var lastMonitor = Date.distantPast

    init(store: ConfigStore, bar: BarModule) {
        self.store = store
        self.bar = bar
    }

    func start() {
        guard !isRunning, let controller = bar.controller else { return }
        isRunning = true
        let run = UUID()
        runID = run
        lastTray = .distantPast; lastCalendar = .distantPast; lastMonitor = .distantPast
        MenuBarIcons.apply(store)
        controller.model.startTray()
        // Back within the 3 s grace after turning the tray off: keep mail's cached bodies even if Mail stays hidden.
        MainActor.assumeIsolated { MailService.shared.cancelPendingPurge() }
        // Hiding or showing an item starts or stops only its own services; other layout changes do nothing.
        placeObserver = store.$config.map(Self.shownItems).removeDuplicates().dropFirst()
            .receive(on: DispatchQueue.main).sink { [weak self] shown in
                guard let self, self.runID == run else { return }
                self.reconcile(shown)
            }
        reconcile(Self.shownItems(store.config))
        musicPlayerObserver = NotificationCenter.default.addObserver(forName: .musicOpenPlayer, object: nil, queue: .main) { [weak self] _ in
            self?.openMusicPlayer()
        }
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        runID = nil
        placeObserver?.cancel()
        placeObserver = nil
        if let musicPlayerObserver { NotificationCenter.default.removeObserver(musicPlayerObserver) }
        musicPlayerObserver = nil
        Users.cancelSwitch()
        flyout?.stop()
        flyout = nil
        bar.controller?.closeFlyout()
        for service in TrayServicePlan.transition(from: services, to: []).stop { stop(service) }
        services.removeAll()
        MainActor.assumeIsolated {
            // Also when Mail was hidden (its service already stopped): a sign-in started from Settings still holds an
            // IMAP socket, and stop() closes it. It is idempotent.
            MailService.shared.stop()
            MailKeychainNoticeController.shared.dismiss()
            // Turning the tray off deletes mail's cached bodies, also when a hidden Mail item had already stopped
            // sync; quitting (or an update relaunch) keeps them.
            if shellReady, !ModuleRegistry.shared.isShuttingDown { MailService.shared.purgeCache() }
        }
        bar.controller?.model.stopTray()
        if ModuleRegistry.shared.isShuttingDown { MenuBarIcons.onQuit(store) }
        else { MenuBarIcons.restoreForTrayStop(store) }
    }

    func finishOnboarding() {
        guard !shellReady else { return }
        shellReady = true
        if isRunning { reconcile(Self.shownItems(store.config)) }
    }

    /// Placeable items in the bar or in More, plus the clock: a hidden item is not shown anywhere.
    private static func shownItems(_ config: Config) -> Set<String> {
        TrayServicePlan.visibleItems(TrayItems.all.map(\.id), place: config.place)
    }

    /// Starts the services the shown items need and stops the rest (TrayServicePlan, pure and checked).
    private func reconcile(_ shown: Set<String>) {
        guard isRunning, let controller = bar.controller else { return }
        controller.model.shownTray = shown
        if let flyout, flyout.isVisible, TrayItems.info(flyout.kind) != nil, !shown.contains(flyout.kind) {
            controller.closeFlyout() // Its item was just hidden: its panel goes with the service behind it.
        }
        let (stops, starts) = TrayServicePlan.transition(
            from: services, to: TrayServicePlan.wanted(visible: shown, welcomeDone: shellReady))
        for service in stops {
            stop(service)
            services.remove(service)
        }
        for service in starts {
            start(service)
            services.insert(service)
        }
        if !stops.isEmpty || !starts.isEmpty {
            log(TrayServicePlan.summary(running: services, stopped: stops, started: starts))
        }
        // An item that just came back shows fresh values instead of the ones from before it was hidden.
        lastTray = .distantPast; lastMonitor = .distantPast
    }

    private func start(_ service: TrayService) {
        switch service {
        case .wifi: WifiInfo.shared.start()
        case .power: bar.controller?.model.startPowerWatch()
        case .system: SystemMonitor.shared.start()
        case .disk: break // The folder scan runs when the Disk panel opens.
        case .weather: MainActor.assumeIsolated { WeatherService.shared.start() }
        case .music: MainActor.assumeIsolated { MusicService.shared.start(store: store) }
        case .docker: MainActor.assumeIsolated { DockerService.shared.start() }
        case .servers: MainActor.assumeIsolated { ServersService.shared.start() }
        case .projects: MainActor.assumeIsolated { ProjectsService.shared.start(store: store) }
        case .neon:
            MainActor.assumeIsolated {
                NeonQuotaStore.shared.deliver = NeonQuotaNotifier.deliver
                NeonQuotaStore.shared.start()
            }
        case .usage:
            let visible = usageVisible
            UsageService.shared.start(store: store, visible: visible)
            UsagePace.shared.start(store: store)
            bar.controller?.model.startUsageFeed()
            let run = runID
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                guard let self, self.runID == run, self.services.contains(.usage), self.usageVisible else { return }
                UsageService.shared.refresh()
            }
            if visible { UsageService.shared.refresh() }
        case .mail:
            MainActor.assumeIsolated {
                // Warm the message web view (rule list, data store, WebContent process) only when mail is set up.
                if !MailService.shared.accounts.isEmpty { MailWebBody.prewarm() }
                MailService.shared.start(explainingKeychain: MailKeychainNoticeController.shared.show,
                                         dismissing: MailKeychainNoticeController.shared.dismiss)
            }
        case .tasks: MainActor.assumeIsolated { TasksService.shared.start() }
        case .calendar:
            CalendarService.shared.start()
            lastCalendar = Date()
            CalendarService.shared.backgroundRefresh(config: store.config)
        }
    }

    private func stop(_ service: TrayService) {
        switch service {
        case .wifi: WifiInfo.shared.stop()
        case .power: bar.controller?.model.stopPowerWatch()
        case .system: SystemMonitor.shared.stop()
        case .disk: DiskService.shared.stop()
        case .weather: MainActor.assumeIsolated { WeatherService.shared.stop() }
        case .music: MainActor.assumeIsolated { MusicService.shared.stop() }
        case .docker: MainActor.assumeIsolated { DockerService.shared.stop() }
        case .servers: MainActor.assumeIsolated { ServersService.shared.stop() }
        case .projects: MainActor.assumeIsolated { ProjectsService.shared.stop() }
        case .neon: MainActor.assumeIsolated { NeonQuotaStore.shared.stop() }
        case .usage:
            if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
            wakeObserver = nil
            bar.controller?.model.stopUsageFeed()
            UsagePace.shared.stop()
            UsageService.shared.stop()
        case .mail:
            MainActor.assumeIsolated {
                // Hiding Mail stops sync and keeps the cached bodies; `stop()` purges them when the tray turns off.
                MailService.shared.stop()
                MailKeychainNoticeController.shared.dismiss()
                MailWebBody.cool()
            }
        case .tasks: MainActor.assumeIsolated { TasksService.shared.stop() }
        case .calendar: CalendarService.shared.stop()
        }
    }

    private var usageVisible: Bool {
        !store.config.autoHide || bar.controller?.bars.contains(where: { !$0.hidden }) == true
    }

    private func updateVisibleControls(_ controller: BarController, opening: String? = nil) -> Bool {
        let kind = opening ?? (flyout?.isVisible == true ? flyout?.kind : nil)
        let barVisible = controller.bars.contains { !$0.hidden }
        let visible = Set([trayVol, trayBT].filter { id in
            guard controller.model.onConsole, controller.model.shownTray.contains(id) else { return false }
            return kind == id || (store.config.place(id) == .bar ? barVisible : kind == trayMore)
        })
        let appeared = !visible.isSubset(of: controller.model.visibleTrayControls)
        controller.model.visibleTrayControls = visible
        return appeared
    }

    func tick() {
        guard isRunning, let controller = bar.controller else { return }
        let now = Date()
        if services.contains(.usage) {
            UsageService.shared.visibility(visible: controller.bars.contains(where: { !$0.hidden }),
                                           alwaysVisible: !store.config.autoHide)
        }
        if services.contains(.music) {
            let kind = flyout?.isVisible == true ? flyout?.kind : nil
            let visible = kind == trayMusic || (store.config.place(trayMusic) == .more
                ? kind == trayMore : controller.bars.contains { !$0.hidden })
            MainActor.assumeIsolated { MusicService.shared.tick(visible: visible) }
        }
        if updateVisibleControls(controller) || now.timeIntervalSince(lastTray) > 3 {
            lastTray = now
            controller.model.refreshTray(polling: true)
            if services.contains(.weather) {
                let kind = flyout?.isVisible == true ? flyout?.kind : nil
                let barVisible = controller.bars.contains { !$0.hidden }
                let visible = kind == trayWeather || (store.config.place(trayWeather) == .more ? kind == trayMore : barVisible)
                MainActor.assumeIsolated { WeatherService.shared.refreshIfDue(visible: visible) }
            }
        }
        if services.contains(.system), now.timeIntervalSince(lastMonitor) > 3 {
            lastMonitor = now
            SystemMonitor.shared.tick()
            RestartAdvisor.shared.refresh(disk: controller.model.disk)
        }
        if services.contains(.calendar), now.timeIntervalSince(lastCalendar) > 60 {
            lastCalendar = now
            CalendarService.shared.backgroundRefresh(config: store.config)
        }
    }

    func openSystemPanel() {
        guard isRunning, services.contains(.system), let controller = bar.controller, let first = controller.bars.first else { return }
        click(traySystem, bar: first, controller: controller)
    }

    /// Opens the Music panel on its full player: after a sign-in succeeds, or when the player is asked for while signed in.
    func openMusicPlayer() {
        guard isRunning, services.contains(.music), let controller = bar.controller else { return }
        if let flyout, flyout.isVisible, flyout.kind == trayMusic {
            flyout.fm.musicPlayerOpen = true
            return
        }
        guard let route = TrayServicePlan.panelRoute(for: store.config.place(trayMusic)),
              let target = controller.flyoutBar ?? controller.bars.first else { return }
        switch route {
        case .bar:
            click(trayMusic, bar: target, controller: controller)
            flyout?.fm.musicPlayerOpen = flyout?.isVisible == true && flyout?.kind == trayMusic
        case .more:
            // Music has no icon in the bar: open More, then its Music sub-pane the way a tap on its cell does.
            if flyout?.isVisible != true || flyout?.kind != trayMore {
                click(trayMore, bar: target, controller: controller)
            }
            guard let flyout, flyout.isVisible, flyout.kind == trayMore else { return }
            flyout.fm.fromMore = true
            flyout.fm.kind = trayMusic
            flyout.fm.token += 1
            flyout.fm.musicPlayerOpen = true
        }
    }

    /// Whether a service runs now (callers outside the tray, e.g. the Cleanup window's disk rescan).
    func isServiceRunning(_ service: TrayService) -> Bool { isRunning && services.contains(service) }

    func click(_ id: String, bar: Bar, controller: BarController) {
        // A click that arrives after its item was hidden (late event, accessibility action) opens nothing.
        guard isRunning, TrayServicePlan.acceptsClick(id, shown: controller.model.shownTray,
                                                      placeable: TrayItems.all.map(\.id)),
              id != trayNeon || controller.model.trayAvailable(id) else { return }
        if id == trayJoin {
            controller.closeFlyout()
            if let e = CalendarLogic.joinCandidate(CalendarService.shared.events, now: Date(),
                                                   preferredID: bar.presentation.joinOccurrenceID), let url = e.joinURL {
                NSWorkspace.shared.open(url)
                // Joined: the button has done its job and stops taking bar space for this meeting.
                JoinDismissals.shared.dismiss(e.id)
            }
            return
        }
        let flyout = self.flyout ?? FlyoutController(model: controller.model) { [weak controller] flyout, id, event in
            guard let controller, let bar = controller.flyoutBar else { return }
            controller.showTrayMenu(id, bar: bar, event: event, from: flyout)
        }
        self.flyout = flyout
        if flyout.isVisible && flyout.kind == id { controller.closeFlyout(); return }
        _ = updateVisibleControls(controller, opening: id)
        controller.model.refreshTray()
        controller.overlayBar = bar
        controller.flyoutBar = bar
        flyout.show(kind: id, barTop: controller.barFrame(bar, hidden: false).maxY,
                    centerX: controller.iconCenterX(bar, id, fallback: NSEvent.mouseLocation.x), screen: bar.screen)
    }
}
