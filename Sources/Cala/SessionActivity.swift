import AppKit
import os

/// Console ownership applies to the entire login session, even when Cala is an inactive app.
final class SessionActivity {
    static let shared = SessionActivity(center: NSWorkspace.shared.notificationCenter,
                                       unlockCenter: DistributedNotificationCenter.default(), onConsole: {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?[kCGSessionOnConsoleKey as String] as? Bool ?? false
    })

    private let active = OSAllocatedUnfairLock(initialState: false)
    private let center: NotificationCenter
    private let unlockCenter: NotificationCenter?
    private var unlockObserver: NSObjectProtocol?
    private var reconciliation: Timer?
    private var observers: [NSObjectProtocol] = []
    private var clients: [UUID: (Bool) -> Void] = [:]

    init(center: NotificationCenter, unlockCenter: NotificationCenter? = nil, onConsole: @escaping () -> Bool) {
        self.center = center
        self.unlockCenter = unlockCenter
        for (name, value) in [(NSWorkspace.sessionDidResignActiveNotification, false),
                              (NSWorkspace.sessionDidBecomeActiveNotification, true)] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                let ownsConsole = value && onConsole()
                self?.reconciliation?.fireDate = Date(timeIntervalSinceNow: value && !ownsConsole ? 0.25 : 5)
                self?.transition(to: ownsConsole)
            })
        }
        let refresh: () -> Void = { [weak self] in self?.transition(to: onConsole()) }
        // loginwindow's unlock notification is a hint. Only the console dictionary decides ownership.
        unlockObserver = unlockCenter?.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"),
                                                   object: nil, queue: .main) { _ in refresh() }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in refresh() })
        }
        // A lock/unlock need not switch login sessions. Recover from a missed notification
        // or a temporarily unavailable console dictionary without relying on a matching unlock event.
        let timer = Timer(timeInterval: 5, repeats: true) { _ in refresh() }
        timer.tolerance = 1
        reconciliation = timer
        RunLoop.main.add(timer, forMode: .common)
        refresh()
    }

    deinit {
        reconciliation?.invalidate()
        if let unlockObserver { unlockCenter?.removeObserver(unlockObserver) }
        observers.forEach(center.removeObserver)
    }

    /// Safe to read on a tap thread. Subscriptions and resource changes are main-thread only.
    var isOnConsole: Bool { active.withLock { $0 } }

    @discardableResult
    func observe(_ change: @escaping (Bool) -> Void) -> UUID {
        precondition(Thread.isMainThread)
        let id = UUID()
        clients[id] = change
        change(isOnConsole)
        return id
    }

    func remove(_ id: UUID?) {
        precondition(Thread.isMainThread)
        if let id { clients.removeValue(forKey: id) }
    }

    private func transition(to value: Bool) {
        precondition(Thread.isMainThread)
        let changed = active.withLock { current in
            guard current != value else { return false }
            current = value
            return true
        }
        guard changed else { return }
        for id in Array(clients.keys) {
            guard isOnConsole == value else { break }
            clients[id]?(value)
        }
    }
}
