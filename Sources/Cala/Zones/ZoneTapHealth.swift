import Foundation
import CoreGraphics

/// Watchdog policy. Left-down delivery proves that an installed tap can start a drag.
struct ZoneTapHealth {
    enum Degradation: String {
        case permission, creationFailed, unresponsive
    }

    enum Action: Equatable {
        case none, reEnable, reinstall, degraded(Degradation)
    }

    struct LeftDownCounts {
        var system: UInt32 = 0
        var seen: UInt64 = 0

        func systemDelta(from previous: Self) -> UInt32? {
            guard system >= previous.system else { return nil }
            let delta = system - previous.system
            // 100 downs is well beyond ordinary input in a 3-second watchdog interval.
            return delta <= 100 ? delta : nil
        }
    }

    struct Sample {
        var portValid: Bool
        var tapEnabled: Bool
        var onConsole: Bool
        var axTrusted: Bool
        var leftDowns = LeftDownCounts()
        var receivedOtherMouseEvents = false
    }

    struct ActiveDrag: Equatable {
        var generation: UInt64
        var point: CGPoint
    }

    /// A drag ends without its mouse-up only after two samples with the button up and no drag event in between:
    /// a pointer that still drags proves the button is held, whatever the system's button state says.
    struct DragSample {
        private var released: ActiveDrag?

        mutating func shouldCancel(_ drag: ActiveDrag?, leftButtonDown: Bool) -> Bool {
            let current = leftButtonDown ? nil : drag
            defer { released = current }
            return current != nil && current == released
        }
    }

    private static let attemptLimit = 3
    private static let attemptWindow: TimeInterval = 60
    private static let backoff: TimeInterval = 30
    private static let missedLeftDownLimit: UInt32 = 3
    private static let confirmationDelay: TimeInterval = 3

    private(set) var degradation: Degradation?
    private var baseline: LeftDownCounts?
    private var missedLeftDowns: UInt32 = 0
    private var firstMissAt: TimeInterval?
    private var attemptedInstallation = false
    private var attempts: [TimeInterval] = []
    private var retryAfter: TimeInterval?

    static func action(for type: CGEventType) -> Action {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput: return .reEnable
        default: return .none
        }
    }

    mutating func evaluate(_ sample: Sample, at now: TimeInterval) -> Action {
        guard sample.onConsole else {
            baseline = nil
            return .none
        }
        guard sample.axTrusted else {
            baseline = nil
            attemptedInstallation = false
            attempts.removeAll()
            retryAfter = nil
            degradation = .permission
            return .degraded(.permission)
        }
        if degradation == .permission { degradation = nil }
        guard sample.portValid else { return repair(at: now) }
        guard sample.tapEnabled else { return .reEnable }

        let previous = baseline
        baseline = sample.leftDowns
        if let previous {
            if sample.leftDowns.seen > previous.seen {
                clearMisses()
                attempts.removeAll()
                retryAfter = nil
                degradation = nil
            } else {
                guard sample.leftDowns.seen == previous.seen,
                      let missed = sample.leftDowns.systemDelta(from: previous) else {
                    return degradation.map(Action.degraded) ?? .none
                }
                if missed > 0 {
                    missedLeftDowns = min(Self.missedLeftDownLimit, missedLeftDowns + missed)
                    if firstMissAt == nil { firstMissAt = now }
                }
            }
        }

        let silent = missedLeftDowns >= Self.missedLeftDownLimit
            && firstMissAt.map { now - $0 >= Self.confirmationDelay } == true
        if retryAfter != nil || silent { return repair(at: now) }
        return degradation.map(Action.degraded) ?? .none
    }

    mutating func repair(at now: TimeInterval) -> Action {
        if let retryAfter, let degradation {
            return now >= retryAfter ? .reinstall : .degraded(degradation)
        }
        attempts.removeAll { now - $0 >= Self.attemptWindow }
        if attempts.count >= Self.attemptLimit {
            let reason = degradation ?? .unresponsive
            degradation = reason
            retryAfter = now + Self.backoff
            return .degraded(reason)
        }
        return .reinstall
    }

    mutating func recordReinstall(at now: TimeInterval, baseline: LeftDownCounts?) {
        self.baseline = baseline
        clearMisses()
        let succeeded = baseline != nil
        // A fresh, successful install is setup. Failed creations and later repairs count toward the limit.
        attempts.removeAll { now - $0 >= Self.attemptWindow }
        if attemptedInstallation || !succeeded { attempts.append(now) }
        attemptedInstallation = true
        if !succeeded { degradation = .creationFailed }
        if retryAfter != nil || (!succeeded && attempts.count >= Self.attemptLimit) {
            retryAfter = now + Self.backoff
        }
    }

    private mutating func clearMisses() {
        missedLeftDowns = 0
        firstMissAt = nil
    }
}
