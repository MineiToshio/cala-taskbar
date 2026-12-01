import AppKit
import os

/// A session tap serviced on a dedicated run loop. Creation and teardown never wait for its thread.
final class SessionEventTap: @unchecked Sendable {
    static let location: CGEventTapLocation = .cgSessionEventTap

    private struct State {
        var stopped = false
        var port: CFMachPort?
        var source: CFRunLoopSource?
        var loop: CFRunLoop?
        var setupFinished = false
        var didInstall = false
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let handle: (CGEventType, CGEvent) -> Bool
    private let onDisabled: () -> Void
    private let onReady: () -> Void

    /// Return true from handle to consume an event. Both handlers run on the tap thread.
    /// `location` defaults to the session placement. Only a tap that must win against WindowServer's symbolic hotkeys
    /// (the Dock's Cmd+Tab) uses `.cghidEventTap`; it is still suspended whenever this session is off console.
    init(name: String, location: CGEventTapLocation = SessionEventTap.location, options: CGEventTapOptions, mask: CGEventMask,
         handle: @escaping (CGEventType, CGEvent) -> Bool,
         onDisabled: @escaping () -> Void = {}, onReady: @escaping () -> Void = {}) {
        self.handle = handle
        self.onDisabled = onDisabled
        self.onReady = onReady
        let thread = Thread { [self] in run(location: location, options: options, mask: mask) }
        thread.name = name
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    var setupFinished: Bool { state.withLockUnchecked { $0.setupFinished } }
    var didInstall: Bool { state.withLockUnchecked { $0.didInstall } }
    var isEnabled: Bool {
        let port = state.withLockUnchecked { $0.port }
        return port.map { CFMachPortIsValid($0) && CGEvent.tapIsEnabled(tap: $0) } ?? false
    }

    func stop() {
        let (port, source, loop) = state.withLockUnchecked { state in
            state.stopped = true
            defer { state.port = nil; state.source = nil; state.loop = nil }
            return (state.port, state.source, state.loop)
        }
        if let port, let source, let loop {
            CGEvent.tapEnable(tap: port, enable: false)
            CFRunLoopRemoveSource(loop, source, Self.mode)
            CFMachPortInvalidate(port)
            CFRunLoopWakeUp(loop)
        }
    }

    private static let mode = CFRunLoopMode("Cala.sessionInput" as CFString)

    private func run(location: CGEventTapLocation, options: CGEventTapOptions, mask: CGEventMask) {
        let port = install(location: location, options: options, mask: mask)
        state.withLockUnchecked { $0.setupFinished = true }
        onReady()
        if let port {
            // Only this tap belongs to the mode, even if AppKit adds sources to the default mode.
            while !state.withLockUnchecked({ $0.stopped }), CFMachPortIsValid(port) {
                if CFRunLoopRunInMode(Self.mode, 3600, false) == .finished { break }
            }
            CFMachPortInvalidate(port)
        }
    }

    private func install(location: CGEventTapLocation, options: CGEventTapOptions, mask: CGEventMask) -> CFMachPort? {
        guard SessionActivity.shared.isOnConsole, !state.withLockUnchecked({ $0.stopped }) else { return nil }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let port = CGEvent.tapCreate(tap: location, place: .headInsertEventTap, options: options,
                                          eventsOfInterest: mask, callback: { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let tap = Unmanaged<SessionEventTap>.fromOpaque(context).takeUnretainedValue()
            return tap.receive(type, event) ? nil : Unmanaged.passUnretained(event)
        }, userInfo: refcon) else { return nil }
        guard let source = CFMachPortCreateRunLoopSource(nil, port, 0) else {
            CFMachPortInvalidate(port)
            return nil
        }
        let loop = CFRunLoopGetCurrent()!
        CFRunLoopAddSource(loop, source, Self.mode)
        let installed = state.withLockUnchecked { state in
            guard !state.stopped, SessionActivity.shared.isOnConsole else { return false }
            state.port = port
            state.source = source
            state.loop = loop
            CGEvent.tapEnable(tap: port, enable: true)
            state.didInstall = true
            return true
        }
        if installed { return port }
        CFRunLoopRemoveSource(loop, source, Self.mode)
        CFMachPortInvalidate(port)
        return nil
    }

    private func receive(_ type: CGEventType, _ event: CGEvent) -> Bool {
        guard SessionActivity.shared.isOnConsole, !state.withLockUnchecked({ $0.stopped }) else { return false }
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            state.withLockUnchecked { state in
                if let port = state.port, SessionActivity.shared.isOnConsole {
                    CGEvent.tapEnable(tap: port, enable: true)
                }
            }
            onDisabled()
            return false
        }
        return handle(type, event)
    }
}
