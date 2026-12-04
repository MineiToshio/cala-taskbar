import Foundation

/// Salted local identifier for a provider login in a resolved configuration directory.
struct QuotaProfileID: Hashable, Codable, Sendable {
    let rawValue: String
}

/// The quota scope supplied by the provider. Legacy Claude names remain independent.
enum QuotaMeterScope: Hashable, Codable, Sendable {
    case shared, modelID(String), modelName(String), legacyClaude(String)
}

/// A transport-independent quota meter and its advertised window length.
struct QuotaMeter: Hashable, Codable, Sendable {
    let scope: QuotaMeterScope
    let durationSeconds: Int
    var bucketSeconds: Int { durationSeconds == 18_000 ? 1_800 : 3_600 }
}

/// The complete partition key. Calendar profiles only combine evidence in the same recorded zone.
struct QuotaSeries: Hashable, Codable, Sendable {
    let provider: UsageProvider
    let profile: QuotaProfileID
    let plan: String
    let meter: QuotaMeter
    let timeZoneID: String
}

/// Absolute bounds of a local hour or half-hour, clipped where a time-zone offset changes.
enum QuotaCalendarBuckets {
    static func interval(containing date: Date, timeZoneID: String, seconds: Int) -> DateInterval {
        let zone = TimeZone(identifier: timeZoneID) ?? TimeZone(secondsFromGMT: 0)!
        let offset = zone.secondsFromGMT(for: date)
        let width = Double(seconds)
        let wallTime = date.timeIntervalSince1970 + Double(offset)
        var start = Date(timeIntervalSince1970: floor(wallTime / width) * width - Double(offset))
        var end = start.addingTimeInterval(width)
        // Some zones change by half an hour. Their repeated/skipped local hour has shorter bounds.
        if (zone.secondsFromGMT(for: start) != offset || zone.secondsFromGMT(for: end.addingTimeInterval(-0.001)) != offset),
           let transition = zone.nextDaylightSavingTimeTransition(after: start.addingTimeInterval(-0.001)),
           transition < end {
            if transition <= date { start = max(start, transition) }
            else { end = transition }
        }
        return DateInterval(start: start, end: end)
    }
}

/// Origin of the counter, ordered by precedence when readings share a timestamp.
enum QuotaSource: Int, Codable, Sendable {
    case rollout = 0, statusLine, api
}

/// How positively the evidence is attributed to the active profile.
enum QuotaAttribution: Int, Codable, Sendable {
    case provisional = 0, verifiedArchive, live
}

/// Whether the applicable companion meter exists and its state in the same payload.
enum QuotaCapState: Equatable, Codable, Sendable {
    case absent, present(QuotaCapActivity), unknown
}

/// The activity of an applicable companion meter.
enum QuotaCapActivity: Equatable, Codable, Sendable {
    case inactive, active(used: Double, reset: Date), unknown
}

enum QuotaCapBand: CaseIterable {
    case absent, inactive, low, near, full, unknown, unresolved

    init(_ cap: QuotaCapState, at date: Date) {
        switch cap {
        case .absent: self = .absent
        case .unknown: self = .unknown
        case .present(.inactive): self = .inactive
        case .present(.unknown): self = .unresolved
        case .present(.active(let used, let reset)):
            if reset <= date || !(0...100).contains(used) { self = .unresolved }
            else if used == 100 { self = .full }
            else { self = used >= 80 ? .near : .low }
        }
    }

    var nearLimit: Bool { self == .near || self == .full }
}

/// Whether the reset was advertised directly or calculated from a countdown.
enum QuotaResetKind: Int, Codable, Sendable {
    case explicit, calculated
}

/// One original, unmerged quota counter with any simultaneously observed cap context.
/// A hard block requires positive evidence independent of the included allowance percentage.
struct QuotaObservation: Equatable, Codable, Sendable {
    let series: QuotaSeries
    let date: Date
    let used: Double
    let reset: Date
    let source: QuotaSource
    var resetKind: QuotaResetKind = .explicit
    var attribution: QuotaAttribution = .live
    var companion: QuotaCapState = .unknown
    var bindingWeekly: QuotaCapState = .unknown
    var hardBlockUntil: Date? = nil
}

extension QuotaObservation {
    /// Providers report a reset per reading, and the same window drifts by seconds (fractional resets) to a few
    /// minutes (Codex) between readings. Explicit resets this close belong to one cycle; real cycles of one meter are
    /// at least 5 h apart. Shared by the history, the forecast, the card coordinator and alerts.
    static let explicitResetJitter: TimeInterval = 600

    /// Whether two resets of one meter name the same cycle.
    static func sameCycle(_ first: Date, _ second: Date) -> Bool {
        abs(first.timeIntervalSince(second)) <= explicitResetJitter
    }
}

/// One continuous segment within an advertised reset. Manual resets can change either component.
struct QuotaCycle: Hashable, Codable, Sendable {
    let reset: Date
    let segmentStart: Date
}

/// Evidence qualifiers. Coverage counts only resolved seconds, including in censored buckets.
struct QuotaBucketFlags: OptionSet, Codable, Sendable {
    let rawValue: Int
    static let split = Self(rawValue: 1 << 0)
    static let rollout = Self(rawValue: 1 << 1)
    static let provisional = Self(rawValue: 1 << 2)
    // The sample hit 100%. Resolved seconds before the hit remain usable.
    static let censored = Self(rawValue: 1 << 3)
    static let localizedGap = Self(rawValue: 1 << 4)
    static let roundedPlateau = Self(rawValue: 1 << 5)
}

/// Latest counter and companion context observed within an individual cycle/bucket row.
struct QuotaBucketSample: Equatable, Codable, Sendable {
    let date: Date
    let used: Double
    let source: QuotaSource
    let attribution: QuotaAttribution
    let companion: QuotaCapState
    let bindingWeekly: QuotaCapState
    let hardBlockUntil: Date?

    init(_ observation: QuotaObservation) {
        self.init(date: observation.date, used: observation.used, source: observation.source,
                  attribution: observation.attribution, companion: observation.companion,
                  bindingWeekly: observation.bindingWeekly, hardBlockUntil: observation.hardBlockUntil)
    }

    init(date: Date, used: Double, source: QuotaSource, attribution: QuotaAttribution, companion: QuotaCapState,
         bindingWeekly: QuotaCapState, hardBlockUntil: Date?) {
        self.date = date
        self.used = used
        self.source = source
        self.attribution = attribution
        self.companion = companion
        self.bindingWeekly = bindingWeekly
        self.hardBlockUntil = hardBlockUntil
    }
}

/// Localized debit and evidence exposure in one absolute bucket, possibly shared by several segments.
/// Covered seconds count direct intervals. Quiet seconds count lower-weight bridges and are disjoint.
struct QuotaBucket: Equatable, Sendable {
    let series: QuotaSeries
    let cycle: QuotaCycle
    let start: Date
    var deltaHundredths: Int
    var coveredSeconds: Double
    var quietSeconds: Double
    var flags: QuotaBucketFlags
    var latest: QuotaBucketSample?
    var firstHit: Date? = nil
    var earlierCompanionSamples: [QuotaBucketSample] = []
    var end: Date {
        QuotaCalendarBuckets.interval(containing: start, timeZoneID: series.timeZoneID, seconds: series.meter.bucketSeconds).end
    }
    var delta: Double { Double(deltaHundredths) / 100 }
}

/// A positive debit across a sparse interval. Localized gaps are already included in their bucket.
struct QuotaGap: Equatable, Sendable {
    let series: QuotaSeries
    let cycle: QuotaCycle
    let start: Date
    let end: Date
    let deltaHundredths: Int
    let source: QuotaSource
    let attribution: QuotaAttribution
    let localized: Bool
    var canLocalizeToHour = true

    /// Hour containing both endpoints. A short-window gap can have an hourly total without a known
    /// distribution across its two half-hour cells. Only `localized` totals are already in bucket rows.
    var localizedHourStart: Date? {
        guard canLocalizeToHour else { return nil }
        let hour = QuotaCalendarBuckets.interval(containing: start, timeZoneID: series.timeZoneID, seconds: 3600)
        return end < hour.end ? hour.start : nil
    }
}

/// Value snapshot indexed by series and absolute time. Queries return whole overlapping cells;
/// callers can clip the boundary cells and map them using a calendar in the recorded time zone.
struct QuotaHistorySnapshot: Sendable {
    struct SegmentHighWater: Sendable {
        let cycle: QuotaCycle
        let through: Date
        let used: Double
    }

    private let rows: [QuotaSeries: [QuotaBucket]]
    private let gapsBySeries: [QuotaSeries: [QuotaGap]]
    private let samples: [QuotaSeries: [(QuotaCycle, QuotaBucketSample)]]
    private let liveHighWater: [QuotaSeries: [SegmentHighWater]]
    let series: Set<QuotaSeries>

    init(buckets: [QuotaBucket] = [], gaps: [QuotaGap] = [], liveHighWater: [QuotaSeries: [SegmentHighWater]] = [:]) {
        self.liveHighWater = liveHighWater
        rows = Dictionary(grouping: buckets, by: \.series).mapValues {
            $0.sorted { ($0.start, $0.cycle.segmentStart) < ($1.start, $1.cycle.segmentStart) }
        }
        gapsBySeries = Dictionary(grouping: gaps, by: \.series).mapValues { $0.sorted { $0.end < $1.end } }
        samples = rows.mapValues { $0.compactMap { row in row.latest.map { (row.cycle, $0) } }.sorted { $0.1.date < $1.1.date } }
        series = Set(rows.keys).union(gapsBySeries.keys)
    }

    func buckets(for series: QuotaSeries, in range: Range<Date>) -> ArraySlice<QuotaBucket> {
        guard let values = rows[series], !range.isEmpty else { return [] }
        let first = Self.bound(in: values) { $0.end > range.lowerBound }
        let last = Self.bound(in: values) { $0.start >= range.upperBound }
        return values[first..<last]
    }

    func gaps(for series: QuotaSeries, in range: Range<Date>) -> [QuotaGap] {
        guard let values = gapsBySeries[series], !range.isEmpty else { return [] }
        let first = Self.bound(in: values) { $0.end > range.lowerBound }
        return values[first...].filter { $0.start < range.upperBound }
    }

    func latestQuota(for series: QuotaSeries, atOrBefore date: Date) -> (cycle: QuotaCycle, sample: QuotaBucketSample)? {
        guard let values = samples[series] else { return nil }
        let end = Self.bound(in: values) { $0.1.date > date }
        return end > 0 ? values[end - 1] : nil
    }

    /// Use the confirmed cursor or the last state in the reorder buffer through this reading.
    func highWater(for series: QuotaSeries, in cycle: QuotaCycle, atOrBefore date: Date) -> Double? {
        guard let maximum = liveHighWater[series]?.last(where: { $0.through <= date }),
              maximum.cycle == cycle else { return nil }
        return maximum.used
    }

    private static func bound<T>(in values: [T], where predicate: (T) -> Bool) -> Int {
        var lo = 0, hi = values.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if predicate(values[mid]) { hi = mid } else { lo = mid + 1 }
        }
        return lo
    }
}

/// Display readiness after coverage, calibration and ETA gates. `learning` has no number yet; `quick` is the
/// cold-start estimate from a default activity profile, shown until the `provisional` gate passes.
enum ForecastReadiness: Equatable, Sendable {
    case learning, quick, provisional, normal, risk, likely, exhausted
}

enum ForecastConfidence: Equatable, Sendable {
    case insufficient, initial, learned
}

enum ForecastDisplay: Equatable, Sendable {
    case insufficient, remaining, nearReset, range, point, exhausted, riskWithoutTime
}

struct ForecastCrossing: Equatable, Sendable {
    let date: Date
    let secondsBeforeReset: TimeInterval
}

enum ForecastRangeSource: Equatable, Sendable {
    case scenarios, historicalPaths
}

struct ForecastTiming: Equatable, Sendable {
    let reset: Date
    let nominal: ForecastCrossing?
    let conservative: ForecastCrossing?
    let range: ClosedRange<Date>?
    let rangeSource: ForecastRangeSource?
    var nominalHitsAtReset = false
    var earliestScenarioCrossing: Date? = nil

    var marginRangeSeconds: ClosedRange<TimeInterval>? {
        range.map { reset.timeIntervalSince($0.upperBound)...reset.timeIntervalSince($0.lowerBound) }
    }
}

enum ForecastTimeHold: Equatable, Sendable {
    case quickSpan, quickDirect, quickDebit, quickDays, quickPersistence
    case profileSupport, profileOnly, replaySupport, scenarioAgreement, wideRange, unresolvedRisk
}

struct ForecastQuickEvidence: Equatable, Sendable {
    let liveSpanSeconds: TimeInterval
    let liveDirectSeconds: TimeInterval
    let liveDebit: Double
    let liveDays: Int
    let minimumDebit: Double
    let separatedDebit: Bool
}

enum ForecastCapEvidence: Equatable, Sendable {
    case missing, nearLimit, blocked
}

/// Forecast values in percentage points, probability (0...1), and absolute crossing times.
struct ForecastResult: Equatable, Sendable {
    var expectedUsed: Double?
    var exhaustProbability: Double?
    /// Legacy ETA fields for compatibility and the independent learned alert gate.
    var eta: Date?
    var etaRange: ClosedRange<Date>?
    var readiness: ForecastReadiness
    var hitWeeks: Int
    var effectiveWeeks: Double
    /// `quick` only: distinct local days with live data for the series, capped at 14.
    var learningDays = 0
    /// Legacy quick warning signal for compatibility and diagnostics. It does not select the new alert.
    var quickWarning = false
    /// `learning` only: why there is no number yet.
    var hold: ForecastHold = .none
    var confidence: ForecastConfidence = .insufficient
    var display: ForecastDisplay = .insufficient
    var timing: ForecastTiming? = nil
    var pathCount: Int = 0
    var availablePathCount: Int = 0
    var usedPathCount: Int = 0
    var timeHold: ForecastTimeHold? = nil
    var quickEvidence: ForecastQuickEvidence? = nil
    var capEvidence: ForecastCapEvidence? = nil
}

/// Why a `learning` result has no number: a short warm-up, the companion or binding quota, or neither.
enum ForecastHold: Equatable, Sendable {
    case none, warmingUp, capLimited
}

/// Pure forecast interface for the next wave. The caller supplies the current live counter and calendar.
protocol UsageForecasting {
    func forecast(snapshot: QuotaHistorySnapshot, current: QuotaObservation, calendar: Calendar, now: Date) -> ForecastResult
}
