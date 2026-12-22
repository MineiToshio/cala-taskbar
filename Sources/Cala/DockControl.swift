import Foundation

/// Hides / restores the native macOS Dock from inside the app (no Terminal needed).
/// The Dock keeps running (we read its badges), it just never reveals itself: auto-hide on + a very long delay,
/// and `no-bouncing` on, because an app asking for attention opens the Dock whatever the delay (the bar shows that cue).
enum DockControl {
    private static let app = "com.apple.dock" as CFString
    private static let noBouncingKey = "no-bouncing"

    private static func value(_ key: String) -> Any? {
        CFPreferencesCopyAppValue(key as CFString, app)
    }
    private static func set(_ key: String, _ v: Any?) {
        CFPreferencesSetValue(key as CFString, v as CFPropertyList?, app, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }

    private static var visibility: DockVisibility {
        .init(autohide: value("autohide") as? Bool, delay: value("autohide-delay") as? Double)
    }

    private static func visibilityBackup(_ config: Config) -> DockVisibility? {
        guard config.dockBackupSaved else { return nil }
        return .init(autohide: config.dockBackupAutohide, delay: config.dockBackupDelay)
    }

    private static func write(_ desired: DockVisibility, replacing current: DockVisibility) {
        if desired.autohide != current.autohide { set("autohide", desired.autohide) }
        if desired.delay != current.delay { set("autohide-delay", desired.delay) }
    }

    private static func synchronize() -> Bool {
        CFPreferencesSynchronize(app, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }

    private static func restartDock(reason: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        p.arguments = ["Dock"]
        if (try? p.run()) != nil {
            p.waitUntilExit()
            log("dock: restart (\(reason)), exit=\(p.terminationStatus)")
        }
    }

    private static func noBouncingBackup(_ config: Config) -> DockNoBouncing.Backup {
        .init(saved: config.dockBackupNoBouncingSaved, value: config.dockBackupNoBouncing)
    }

    private static func record(_ backup: DockNoBouncing.Backup, in config: inout Config) {
        config.dockBackupNoBouncingSaved = backup.saved
        config.dockBackupNoBouncing = backup.value
    }

    private static func write(_ w: DockNoBouncing.Write) {
        switch w {
        case .keep: break
        case .set(let v): set(noBouncingKey, v)
        case .remove: set(noBouncingKey, nil)
        }
    }

    /// Cala's `no-bouncing` step. `unrecorded`: the Dock holds Cala's hidden values with no backup saying so.
    private static func noBouncingStep(_ config: Config, unrecorded: Bool) -> (backup: DockNoBouncing.Backup, write: DockNoBouncing.Write) {
        DockNoBouncing.apply(current: value(noBouncingKey) as? Bool, backup: noBouncingBackup(config), calaHidDockUnrecorded: unrecorded)
    }

    /// Starting to suppress needs no restart (the Dock reads the key on every request), but a tile already bouncing keeps
    /// going (and the hidden Dock stays open) until the Dock restarts: restart only when some app wants attention now.
    private static func finishNoBouncing() {
        if synchronize(), AppAttention.anyAppWantsAttention() { restartDock(reason: "suppress active bouncing") }
    }

    /// Hides the Dock, recording the backup before writing the override.
    private static func hide(_ store: ConfigStore, current: DockVisibility) {
        if current.isHidden {
            if !store.config.dockBackupSaved { rememberAdoption(store, current: current) }
            else { ensureNoBouncing(store, current: current) }
            return
        }
        var config = store.config
        let backup = current.backupForHide(saved: visibilityBackup(config), overridePending: config.dockOverridePending)
        config.dockBackupAutohide = backup.autohide
        config.dockBackupDelay = backup.delay
        config.dockBackupSaved = true
        config.dockOverridePending = true
        let bounce = noBouncingStep(config, unrecorded: false)
        record(bounce.backup, in: &config)
        store.config = config
        // The backup must be on disk before the Dock is touched, or the user's values could be lost.
        guard store.save() else { log("dock: config not saved, Dock left as it is"); return }
        write(bounce.write)
        write(.hidden, replacing: current)
        if synchronize() { restartDock(reason: "hide") }
    }

    private static func rememberAdoption(_ store: ConfigStore, current: DockVisibility) {
        let unrecorded = current == .hidden && !store.config.dockBackupSaved
        var config = store.config
        config.hideNativeDock = true
        config.dockBackupAutohide = true
        config.dockBackupDelay = nil
        config.dockBackupSaved = true
        config.dockOverridePending = false
        let bounce = noBouncingStep(config, unrecorded: unrecorded)
        record(bounce.backup, in: &config)
        store.config = config
        guard bounce.write != .keep else { return }
        guard store.save() else { log("dock: config not saved, no-bouncing left as it is"); return }
        write(bounce.write)
        finishNoBouncing()
    }

    /// A Dock hidden by an earlier version (its backup has no `no-bouncing`) gets the override too, keeping the user's value.
    private static func ensureNoBouncing(_ store: ConfigStore, current: DockVisibility) {
        var config = store.config
        let bounce = noBouncingStep(config, unrecorded: current == .hidden && !config.dockBackupSaved)
        guard bounce.backup != noBouncingBackup(config) || bounce.write != .keep else { return }
        record(bounce.backup, in: &config)
        store.config = config
        guard bounce.write != .keep else { return }
        guard store.save() else { log("dock: config not saved, no-bouncing left as it is"); return }
        write(bounce.write)
        finishNoBouncing()
    }

    @discardableResult
    private static func restore(_ store: ConfigStore, includeAdopted: Bool) -> Bool {
        var config = store.config
        let current = visibility
        let noBouncing = value(noBouncingKey)
        guard let plan = DockRestore.plan(.init(
            current: current, backup: visibilityBackup(config), overridePending: config.dockOverridePending,
            includeAdopted: includeAdopted, noBouncing: noBouncing as? Bool, noBouncingRecord: noBouncingBackup(config)
        )) else { return true }
        write(plan.noBouncing)
        if let desired = plan.visibility { write(desired, replacing: current) }
        let synced = plan.needsSync ? synchronize() : true
        guard DockRestore.clearsRecords(plan, synced: synced) else {
            // Not saved: put Cala's values back in memory too, so the next try still sees them and restores.
            if let desired = plan.visibility { write(current, replacing: desired) }
            if plan.noBouncing != .keep { set(noBouncingKey, noBouncing) }
            log("dock: restore not saved, backup kept")
            return false
        }
        record(plan.noBouncingRecord, in: &config)
        if config.dockBackupSaved {
            config.dockBackupSaved = false
            config.dockOverridePending = false
        }
        store.config = config
        // Bouncing only comes back after a Dock restart, even when only `no-bouncing` changed.
        if plan.restartDock { restartDock(reason: "restore") }
        return true
    }

    /// Re-apply the user's choice or adopt a Dock already hidden by hand while the bar runs.
    static func applyOnLaunch(_ store: ConfigStore) {
        _ = takeRelaunchMarker()
        let current = visibility
        if store.config.hideNativeDock && !current.isHidden {
            hide(store, current: current)
            return
        }
        guard current.isHidden, !store.configLoadFailed, !store.config.recoveredFromInvalidFields else { return }
        if !store.config.hideNativeDock {
            if store.config.dockBackupSaved, store.config.dockOverridePending != false, current == .hidden {
                store.config.hideNativeDock = true
            } else {
                rememberAdoption(store, current: current)
                return
            }
        }
        ensureNoBouncing(store, current: current)
    }

    static func setHidden(_ on: Bool, _ store: ConfigStore) {
        store.config.hideNativeDock = on
        guard ModuleRegistry.shared.isRunning(.bar) else { return }
        if on { hide(store, current: visibility) } else { restore(store, includeAdopted: true) }
    }

    static func onBarStop(_ store: ConfigStore) {
        restore(store, includeAdopted: true)
    }

    static func restoreForUninstall(_ store: ConfigStore) -> Bool {
        store.config.hideNativeDock = false
        return restore(store, includeAdopted: true)
    }

    /// Restore only a pending Cala override when launching with the bar disabled.
    static func restoreAfterCrashIfNeeded(_ store: ConfigStore) {
        _ = takeRelaunchMarker()
        restore(store, includeAdopted: false)
    }

    static func onQuit(_ store: ConfigStore) {
        let markerAge = takeRelaunchMarker()
        guard store.config.restoreDockOnQuit else { return }
        if DockRelaunch.keepsHidden(relaunching: Relaunch.isRelaunching, markerAge: markerAge) {
            log("dock: relaunch, Dock kept hidden")
            return
        }
        restore(store, includeAdopted: true)
    }

    /// Seconds since the installer's relaunch marker was written (nil: none). Reading it removes it.
    private static func takeRelaunchMarker() -> Double? {
        let url = AppPaths.supportDirectory.appendingPathComponent(DockRelaunch.markerName)
        guard let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else { return nil }
        try? FileManager.default.removeItem(at: url)
        return Date().timeIntervalSince(date)
    }
}
