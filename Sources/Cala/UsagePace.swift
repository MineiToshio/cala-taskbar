import AppKit
import Combine
import Foundation
import SwiftUI
import UserNotifications

/// Display metadata travels with the accepted balance, including across a cache round trip.
struct UsageWindowObservation: Codable {
    let observedAt: Date
    let meter: QuotaMeter?
    let reset: Date?
    var inactive = false

    static func capture(_ reading: UsageReading, provider: UsageProvider) -> [String: Self] {
        var observations: [String: Self] = [:]
        for window in reading.windows {
            let duration = window.durationMinutes ?? window.presentationOrder.1
            let candidates = (reading.quota?.windows ?? []).filter { ($0.displayID ?? $0.id) == window.id }
            let raw = candidates.count == 1 ? candidates.first : nil
            let canonicalMeter = raw.flatMap { meter(id: $0.id, minutes: $0.durationMinutes, provider: provider) }
            observations[window.id] = Self(
                observedAt: raw?.date ?? reading.date, meter: canonicalMeter, reset: UsageJSON.boundedDate(raw?.reset),
                inactive: raw?.inactive == true || (duration == 300 && reading.quota?.short == .inactive)
            )
        }
        return observations
    }

    static func cached(_ window: UsageWindow) -> Self {
        // Provider dates cannot establish when an individual quota was observed.
        Self(observedAt: .distantPast, meter: nil, reset: UsageJSON.boundedDate(window.resetsAt))
    }

    static func cycleReset(_ reset: Date?) -> Date? {
        UsageJSON.boundedDate(reset).map(QuotaObservation.resetAnchor)
    }

    private static func meter(id: String, minutes: Double?, provider: UsageProvider) -> QuotaMeter? {
        guard let seconds = minutes.map({ $0 * 60 }), (1...31_536_000).contains(seconds), id.utf8.count <= 180,
              let scope = scope(id, provider: provider) else { return nil }
        return QuotaMeter(scope: scope, durationSeconds: Int(seconds.rounded()))
    }

    private static func scope(_ id: String, provider: UsageProvider) -> QuotaMeterScope? {
        if provider == .codex {
            if id == "shared" { return .shared }
            return id.hasPrefix("model:") ? .modelID(String(id.dropFirst(6))) : nil
        }
        switch id {
        case "session", "five_hour", "weekly_all", "seven_day": return .shared
        case "seven_day_opus", "seven_day_sonnet": return .legacyClaude(id)
        default:
            if id.hasPrefix("weekly_scoped:id:") { return .modelID(String(id.dropFirst(17))) }
            if id.hasPrefix("weekly_scoped:name:") { return .modelName(String(id.dropFirst(19))) }
            return nil
        }
    }

    struct AlertCycle {
        let base: String
        let reset: Date
        let legacySlot: String
    }

    func alertCycle(provider: UsageProvider, window: UsageWindow) -> AlertCycle? {
        guard let meter, let reset = UsageJSON.boundedDate(reset) else { return nil }
        let scope: String
        switch meter.scope {
        case .shared: scope = "shared"
        case .modelID(let id): scope = "id:" + id
        case .modelName(let name): scope = "name:" + name
        case .legacyClaude(let id): scope = "legacy:" + id
        }
        let slot = provider == .codex ? "any-slot" : window.id
        return AlertCycle(base: "\(provider.rawValue)|\(meter.durationSeconds)|\(scope)", reset: reset,
                          legacySlot: "\(provider.rawValue)|\(slot)")
    }
}

/// Coordinates learned quota forecasts. State and cache access stay on main; snapshots and replay run on a worker.
final class UsagePace {
    static let shared = UsagePace()

    struct Line {
        /// How prominent the line is; the flyout maps it to font and colour.
        enum Tone: Equatable {
            case quiet, normal, attention, critical

            var hasIcon: Bool { self == .attention || self == .critical }
            var textBudget: CGFloat { hasIcon ? 302 : 316 }
            var fontSize: CGFloat { self == .quiet ? 10.5 : 11.5 }
        }
        let text: String
        var tone: Tone = .normal
        /// A smaller secondary line, e.g. the quick estimate's learning progress.
        var detail: String? = nil
        /// Leading part of `text` drawn heavier ("~75%").
        var figure: String? = nil
        /// Trailing part of `text` drawn in secondary colour (" · quick estimate").
        var qualifier: String? = nil
        var accessibilityText: String? = nil
        var help: String? = nil
        var warn: Bool { tone == .attention }

        var spokenText: String {
            [accessibilityText ?? text, detail].compactMap { $0 }.joined(separator: ". ")
        }

        var measuredWidth: CGFloat {
            let font = NSFont.systemFont(ofSize: tone.fontSize, weight: tone.hasIcon ? .semibold : .regular)
            let measured = NSMutableAttributedString(string: text, attributes: [.font: font])
            if let figure {
                let range = (text as NSString).range(of: figure)
                if range.location != NSNotFound {
                    measured.addAttribute(.font, value: NSFont.monospacedDigitSystemFont(ofSize: tone.fontSize,
                                                                                        weight: .semibold), range: range)
                }
            }
            return measured.size().width
        }
    }

    private struct MeterKey: Hashable {
        let provider: UsageProvider
        let meter: QuotaMeter
    }

    struct ForecastKey: Equatable {
        let observation: QuotaObservation
        let cycle: QuotaCycle
        let generation = UUID()
    }

    struct CachedForecast {
        let result: ForecastResult
        let calculatedAt: Date

        var timelineStart: Date? {
            switch result.display {
            case .range: return result.timing?.range?.lowerBound
            case .nearReset:
                guard let timing = result.timing else { return nil }
                return timing.nominal?.date ?? (timing.nominalHitsAtReset ? timing.reset : nil)
            case .point: return result.timing?.nominal?.date
            default: return nil
            }
        }

        /// Recheck at the next change in what the card can say about this exact reading.
        var nextPresentationChange: Date? {
            guard let timing = result.timing else { return nil }
            let boundaries: [Date]
            switch result.display {
            case .range:
                boundaries = timing.range.map { [$0.lowerBound, $0.upperBound] } ?? []
            case .nearReset, .point:
                boundaries = timing.nominal.map { [$0.date] } ?? []
            default:
                return nil
            }
            return boundaries.first { $0 > calculatedAt && $0 < timing.reset }
        }
    }

    struct Entry {
        private(set) var key: ForecastKey
        var current: QuotaObservation { key.observation }
        private(set) var highWater: Double
        /// The result computed for exactly the current observation. Alerts use only this.
        private(set) var cached: CachedForecast?
        /// The latest result for an earlier reading of the same series and cycle. Display only.
        private(set) var carried: (forecast: CachedForecast, observation: QuotaObservation)?

        func displayed(at now: Date) -> CachedForecast? {
            if let cached { return cached }
            guard let (forecast, observation) = carried else { return nil }
            if forecast.result.display == .remaining { return forecast }
            // The cycle tolerates reset jitter. A timed forecast also needs the same reset
            // anchor, balance and cap inputs because they determine the displayed margin.
            guard let start = forecast.timelineStart, now < start,
                  !UsagePace.isStale(observation.date, meter: observation.series.meter, now: now),
                  current.reset == observation.reset, current.used == observation.used,
                  current.companion == observation.companion,
                  current.bindingWeekly == observation.bindingWeekly,
                  current.hardBlockUntil == observation.hardBlockUntil else { return nil }
            return forecast
        }

        func forecastDeadline(now: Date, uptime: TimeInterval, nextAllowed: TimeInterval?) -> TimeInterval {
            guard let cached else { return uptime }
            let throttle = nextAllowed ?? uptime
            guard let boundary = cached.nextPresentationChange else { return throttle }
            return min(throttle, uptime + boundary.timeIntervalSince(now))
        }

        init(key: ForecastKey) {
            self.key = key
            highWater = key.observation.used
        }

        mutating func update(_ observation: QuotaObservation) {
            if current != observation {
                if let cached { carried = (cached, current) }
                cached = nil
                key = ForecastKey(observation: observation, cycle: key.cycle)
            }
            highWater = max(highWater, observation.used)
        }

        mutating func cache(_ forecast: CachedForecast, for completedKey: ForecastKey) {
            if key == completedKey {
                cached = forecast
                carried = nil
            } else if completedKey.cycle == key.cycle, completedKey.observation.series == current.series,
                      forecast.calculatedAt >= (carried?.forecast.calculatedAt ?? .distantPast) {
                // A result that finished after a newer reading arrived still describes this cycle.
                carried = (forecast, completedKey.observation)
            }
        }

        /// The entry after a live reading. A different series, a different reset or a counter that drops
        /// (a reset) starts a fresh entry with nothing carried, so no pre-reset number is shown. A reset that
        /// wobbles by seconds between readings, as the provider's fractional resets do, is the same cycle.
        static func advanced(_ previous: Entry?, with observation: QuotaObservation) -> Entry {
            if var entry = previous, entry.current.series == observation.series,
               QuotaObservation.sameCycle(entry.key.cycle.reset, observation.reset),
               observation.used >= entry.highWater - 1 {
                entry.update(observation)
                return entry
            }
            let cycle = QuotaCycle(reset: observation.reset, segmentStart: observation.date)
            return Entry(key: ForecastKey(observation: observation, cycle: cycle))
        }
    }

    private enum CapRegime: Equatable {
        case absent, unknown, unresolved, inactive, active(Int, Date)
    }

    private static let finalWrite = DispatchGroup()
    static func waitForFinalWrite(timeout: DispatchTime) {
        _ = finalWrite.wait(timeout: timeout)
    }

    private let worker = DispatchQueue(label: "local.cala.usage.forecast", qos: .utility)
    private var entries: [MeterKey: Entry] = [:]
    private var nextAllowed: [MeterKey: TimeInterval] = [:]
    private var legacyHistory: UsageLegacyHistory? // worker only
    private var states: [UsageState] = []
    private var refreshTimer: Timer?
    private var computing = false
    private var activeForecasts = Set<UUID>()
    private var scheduledForecasts = Set<UUID>()
    private var sleeping = false
    private var refreshedAfter = Date.distantPast

    private var bag = Set<AnyCancellable>()
    private var store: ConfigStore?
    private var run: ModuleCancellation?
    private var pendingAlerts = Set<String>()
    private let firedKey = "usageAlertResetDates"

    func start(store: ConfigStore) {
        guard self.store == nil else { return }
        self.store = store
        let defaults = UserDefaults.standard
        if defaults.dictionary(forKey: firedKey) == nil {
            defaults.set(Self.migratedAlerts(defaults.dictionary(forKey: "usageAlertsFired") ?? [:]), forKey: firedKey)
        }
        let run = ModuleCancellation()
        self.run = run
        worker.async {
            if self.legacyHistory == nil {
                let url = AppPaths.supportDirectory.appendingPathComponent("usage-history.json")
                self.legacyHistory = UsageLegacyHistory(url: url, now: Date())
            }
        }

        let service = UsageService.shared
        service.quotaEvents.receive(on: DispatchQueue.main).sink { [weak self] event in
            guard let self, !run.isCancelled else { return }
            self.apply(event)
            self.refreshForecasts()
        }.store(in: &bag)
        service.$providers.receive(on: DispatchQueue.main).sink { [weak self] states in
            guard !run.isCancelled else { return }
            self?.ingest(states)
        }.store(in: &bag)
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification] {
            let observer = workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                // Workspace power notifications arrive on main, before queued service work.
                guard let self, !run.isCancelled else { return }
                self.sleeping = name == NSWorkspace.willSleepNotification
                self.refreshedAfter = Date()
                self.entries.removeAll()
                self.refreshForecasts()
            }
            AnyCancellable { workspace.removeObserver(observer) }.store(in: &bag)
        }
    }

    func stop() {
        run?.cancel()
        run = nil
        bag.removeAll()
        refreshTimer?.invalidate()
        refreshTimer = nil
        scheduledForecasts.removeAll()
        Self.finalWrite.enter()
        worker.async {
            defer { Self.finalWrite.leave() }
            self.legacyHistory?.save(now: Date(), force: true)
        }
        entries.removeAll()
        nextAllowed.removeAll()
        states.removeAll()
        sleeping = false
        refreshedAfter = .distantPast
        store = nil
    }

    // MARK: Observations and scheduling

    private func ingest(_ states: [UsageState]) {
        for state in states where !state.available && self.states.contains(where: { $0.provider == state.provider && $0.available }) {
            entries = entries.filter { $0.key.provider != state.provider }
        }
        let changed = states.filter { state in
            state.available && !self.states.contains {
                $0.provider == state.provider && $0.available && $0.reading?.date == state.reading?.date
            }
        }
        let now = Date()
        if !changed.isEmpty {
            worker.async {
                for state in changed { self.legacyHistory?.ingest(state, now: now) }
                self.legacyHistory?.save(now: now)
            }
        }
        self.states = states
        for state in states where state.available {
            evaluateThreshold(state, now: now)
        }
        refreshForecasts()
    }

    /// Applies a quota event to the forecast entries; scheduling stays with the caller.
    func apply(_ event: UsageQuotaEvent) {
        switch event {
        case .observations(let readings): accept(readings)
        case .discontinuity(let provider?):
            // Only the provider whose readings broke loses its entries; the other cards keep theirs.
            entries = entries.filter { $0.key.provider != provider }
            nextAllowed = nextAllowed.filter { $0.key.provider != provider }
        case .discontinuity(nil): entries.removeAll()
        case .importUpdated: break
        }
    }

    /// The entry kept for a provider's meter, for checks and diagnostics.
    func entry(_ provider: UsageProvider, _ meter: QuotaMeter) -> Entry? {
        entries[MeterKey(provider: provider, meter: meter)]
    }

    /// Whether a recompute of the meter waits for its throttle.
    func throttled(_ provider: UsageProvider, _ meter: QuotaMeter) -> Bool {
        let key = MeterKey(provider: provider, meter: meter)
        let uptime = ProcessInfo.processInfo.systemUptime
        return entries[key].map { $0.forecastDeadline(now: Date(), uptime: uptime, nextAllowed: nextAllowed[key]) > uptime } ?? false
    }

    /// Records a finished computation and sets the interval for refreshing an unchanged reading.
    func record(_ forecast: CachedForecast, for key: ForecastKey, started: TimeInterval) {
        let series = key.observation.series
        let meter = MeterKey(provider: series.provider, meter: series.meter)
        guard let entry = entries[meter], entry.key.cycle == key.cycle, entry.current.series == series else { return }
        nextAllowed[meter] = started + (meter.meter.durationSeconds == 18_000 ? 60 : 300)
        entries[meter]?.cache(forecast, for: key)
    }

    private func accept(_ readings: [QuotaObservation]) {
        guard !sleeping else { return }
        let now = Date()
        for current in readings where current.attribution == .live && current.date >= refreshedAfter && current.reset > now {
            let series = current.series
            entries = entries.filter { $0.key.provider != series.provider ||
                ($0.value.current.series.profile == series.profile && $0.value.current.series.timeZoneID == series.timeZoneID) }
            let meter = MeterKey(provider: series.provider, meter: series.meter)
            let previous = entries[meter]
            if let old = previous?.current, old.date > current.date ||
                (old.date == current.date && old.source.rawValue > current.source.rawValue) { continue }

            entries[meter] = Entry.advanced(previous, with: current)
        }
    }

    private static func capRegime(_ state: QuotaCapState, at date: Date) -> CapRegime {
        switch state {
        case .absent: return .absent
        case .unknown: return .unknown
        case .present(.unknown): return .unresolved
        case .present(.inactive): return .inactive
        case .present(.active(let used, let reset)):
            guard reset > date else { return .unresolved }
            if used >= 100 { return .active(100, reset) }
            if used >= 80 { return .active(80, reset) }
            return .active(0, reset)
        }
    }

    private func refreshForecasts() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        scheduledForecasts.removeAll()
        guard let run, !sleeping, !computing else { return }
        let now = Date()
        let uptime = ProcessInfo.processInfo.systemUptime
        nextAllowed = nextAllowed.filter { $0.value > uptime }
        entries = entries.filter { $0.value.current.reset > now }
        let ready = Set(states.filter(\.available).flatMap { state in
            (state.reading?.windows ?? []).compactMap { window -> MeterKey? in
                guard window.used < 100, let meter = state.observation(for: window)?.meter, Self.plans(meter) else { return nil }
                let meterKey = MeterKey(provider: state.provider, meter: meter)
                guard let entry = entries[meterKey], matches(entry, state, window, now: now) else { return nil }
                return meterKey
            }
        })
        let deadlines = ready.compactMap { meter in
            entries[meter].map { (meter: meter, deadline: $0.forecastDeadline(now: now, uptime: uptime, nextAllowed: nextAllowed[meter])) }
        }
        let due = deadlines.filter { $0.deadline <= uptime }.map(\.meter)
        guard !due.isEmpty else {
            if let next = deadlines.map(\.deadline).min() {
                let timer = Timer(timeInterval: max(0.01, next - uptime), repeats: false) { [weak self] _ in
                    self?.refreshForecasts()
                }
                scheduledForecasts = Set(ready.compactMap { entries[$0]?.key.generation })
                RunLoop.main.add(timer, forMode: .common)
                refreshTimer = timer
            }
            return
        }

        let batch = due.compactMap { entries[$0] }
        computing = true
        activeForecasts = Set(batch.map { $0.key.generation })
        worker.async { [weak self] in
            let snapshot = UsageService.shared.quotaHistorySnapshot()
            let engine: any UsageForecasting = UsageForecast()
            let results = batch.compactMap { entry -> (ForecastKey, CachedForecast, TimeInterval)? in
                guard !run.isCancelled else { return nil }
                let current = entry.current
                let calculatedAt = Date()
                guard current.reset > calculatedAt,
                      !Self.isStale(current.date, meter: current.series.meter, now: calculatedAt) else { return nil }
                var calendar = Calendar.current
                calendar.timeZone = TimeZone(identifier: current.series.timeZoneID) ?? .current
                let started = ProcessInfo.processInfo.systemUptime
                let result = engine.forecast(snapshot: snapshot, current: current, calendar: calendar, now: calculatedAt)
                return (entry.key, CachedForecast(result: result, calculatedAt: calculatedAt), started)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.computing = false
                self.activeForecasts.removeAll()
                if !run.isCancelled { self.complete(results) }
                // Observations received during the batch are already coalesced in entries.
                self.refreshForecasts()
            }
        }
    }

    private func complete(_ results: [(ForecastKey, CachedForecast, TimeInterval)]) {
        for (key, forecast, started) in results { record(forecast, for: key, started: started) }
        let now = Date()
        for state in states where state.available {
            evaluatePrediction(state, now: now)
        }
    }

    // MARK: Display identity and freshness

    private static func isStale(_ date: Date, meter: QuotaMeter?, now: Date, short: Bool = false) -> Bool {
        let short = meter.map { $0.durationSeconds == 18_000 } ?? short
        return UsageJSON.observationDate(date, now: now) == nil || now.timeIntervalSince(date) > (short ? 600 : 1800)
    }

    private func matches(_ entry: Entry, _ state: UsageState, _ window: UsageWindow, now: Date) -> Bool {
        guard let observation = state.observation(for: window) else { return false }
        let current = entry.current
        let plan = UsageQuotaCapture.plan(state.reading?.quota?.plan) ?? UsageQuotaCapture.plan(state.reading?.plan)
            ?? UsageQuotaCapture.plan(state.plan)
        return !sleeping && !observation.inactive && current.date >= refreshedAfter && current.date == observation.observedAt
            && current.used == window.used && current.reset == UsageWindowObservation.cycleReset(observation.reset)
            && (plan == nil || current.series.plan == plan)
            && current.reset > now && (window.resetsAt ?? .distantPast) > now
            && current.series.timeZoneID == TimeZone.current.identifier
            && !Self.isStale(current.date, meter: current.series.meter, now: now)
    }

    /// `display` may fall back to the carried result of an earlier reading; alerts never do.
    private func forecast(_ state: UsageState, _ window: UsageWindow, now: Date, display: Bool = false) -> ForecastResult? {
        guard let meter = state.observation(for: window)?.meter,
              let entry = entries[MeterKey(provider: state.provider, meter: meter)],
              matches(entry, state, window, now: now),
              let cached = display ? entry.displayed(at: now) : entry.cached else { return nil }
        let current = entry.current
        // Time can change a cap regime without a new provider observation.
        for cap in [current.companion, current.bindingWeekly] {
            if Self.capRegime(cap, at: cached.calculatedAt) != Self.capRegime(cap, at: now) { return nil }
        }
        if let unlock = current.hardBlockUntil, cached.calculatedAt < unlock && unlock <= now { return nil }
        return cached.result
    }

    func staleReadingDate(_ state: UsageState, _ window: UsageWindow, now: Date) -> Date? {
        guard let observation = state.observation(for: window) else { return nil }
        let date = observation.observedAt
        if sleeping || date < refreshedAfter || Self.isStale(date, meter: observation.meter, now: now, short: window.presentationOrder.0 == 0) {
            return date
        }
        return nil
    }

    func line(_ state: UsageState, _ window: UsageWindow, now: Date) -> Line? {
        let observation = state.observation(for: window)
        guard !window.isResetting(now), observation?.inactive != true,
              staleReadingDate(state, window, now: now) == nil else { return nil }
        if window.used == 100 { return Line(text: tx("Quota used up", "Cuota agotada"), tone: .critical) }

        let meter = observation?.meter
        let entry = meter.flatMap { entries[MeterKey(provider: state.provider, meter: $0)] }
        if let entry, entry.current.series.timeZoneID != TimeZone.current.identifier {
            return Line(text: tx("Waiting for data in the new time zone", "Esperando datos de la nueva zona"), tone: .quiet)
        }

        let result = forecast(state, window, now: now, display: true)
        let calculating = entry.map {
            matches($0, state, window, now: now)
                && (activeForecasts.contains($0.key.generation) || scheduledForecasts.contains($0.key.generation)
                    || (computing && $0.cached == nil && Self.plans($0.current.series.meter)))
        } ?? false
        let locale = Locale.current
        let clock = DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: locale) ?? "HH"
        var calendar = Calendar.current
        calendar.timeZone = .current
        return Self.forecastLine(result,
                                 window: window, meter: meter, now: now, calendar: calendar,
                                 locale: locale, language: appLanguage, uses24HourClock: !clock.contains("a"),
                                 pending: calculating)
    }

    /// Whether forecasts are computed for the meter at all: the 5-hour and weekly windows.
    static func plans(_ meter: QuotaMeter) -> Bool {
        meter.durationSeconds == 18_000 || meter.durationSeconds == 604_800
    }

    static func forecastLine(_ result: ForecastResult?, window: UsageWindow, meter: QuotaMeter?, now: Date,
                             calendar: Calendar, locale: Locale, language: String?, uses24HourClock: Bool,
                             pending: Bool = false) -> Line {
        let short = (meter?.durationSeconds ?? (window.presentationOrder.0 == 0 ? 18_000 : 604_800)) == 18_000
        let format = ForecastText(now: now, calendar: calendar, locale: locale, language: language,
                                  uses24HourClock: uses24HourClock, short: short)
        return format.line(result, window: window, pending: pending)
    }

    private struct ForecastText {
        let now: Date
        let calendar: Calendar
        let locale: Locale
        let language: String?
        let uses24HourClock: Bool
        let short: Bool

        func tx(_ en: String, _ es: String) -> String { calendarText(en, es, preferredLanguage: language) }

        func line(_ result: ForecastResult?, window: UsageWindow, pending: Bool) -> Line {
            let unavailable = Line(text: tx("Not enough data yet", "Aún no hay datos suficientes"), tone: .quiet)
            let waiting = pending ? Line(text: tx("Calculating…", "Calculando…"), tone: .quiet) : unavailable
            if window.used == 100 || result?.display == .exhausted {
                return Line(text: tx("Quota used up", "Cuota agotada"), tone: .critical)
            }
            guard let result else { return waiting }
            if result.hold == .capLimited {
                return Line(text: capText(result.capEvidence), tone: .quiet)
            }

            let detail: String?
            if result.readiness != .quick || result.learningDays == 0 { detail = nil }
            else if result.learningDays >= 14 {
                detail = tx("Refining the estimate · 14+ days with data", "Afinando la estimación · 14+ días con datos")
            } else {
                let days = result.learningDays
                detail = tx("Still learning · \(days) of 14 days with data", "Aún aprendiendo · \(days) de 14 días con datos")
            }
            let estimate = result.confidence == .learned ? tx("based on your usual use", "según tu uso habitual")
                : result.readiness == .quick ? tx("quick estimate", "estimación rápida")
                : tx("early estimate", "estimación inicial")
            let initial = result.confidence == .initial
            let summary = tx("You may hit the limit before reset", "Podrías agotar la cuota antes del reinicio")
            let timing = result.timing
            let reset = timing.map { min($0.reset, window.resetsAt ?? $0.reset) } ?? .distantPast
            let range = timing?.range

            switch result.display {
            case .remaining:
                return balance(result, window: window, estimate: estimate, detail: detail) ?? unavailable
            case .insufficient:
                return unavailable
            case .riskWithoutTime:
                guard now < reset else { return waiting }
                let text = tx("You may hit the limit before reset · no date yet",
                              "Podrías agotar la cuota antes del reinicio · aún sin fecha")
                let compact = tx("May run out before reset · no date yet", "Podría agotarse antes del reinicio · sin fecha")
                let accessible = summary + ". " + tx("There is not enough evidence for a date yet",
                                                       "Aún faltan datos para estimar una fecha") + ". " + estimate
                return fitted([text, compact], tone: .normal, detail: detail, accessible: accessible,
                              help: timeHoldText(result.timeHold))
            case .nearReset:
                guard reset > now else { return waiting }
                let suffix = initial ? " · " + tx("early est.", "est. inicial") : ""
                guard let date = timing?.nominal?.date else {
                    guard timing?.nominalHitsAtReset == true else { return unavailable }
                    let text = tx("You'd hit the limit at reset", "Llegarías al límite al reiniciar")
                    return fitted([text + suffix, text], tone: .quiet, detail: detail, accessible: text + " · " + estimate)
                }
                guard now < date, date < reset else { return waiting }
                let margin = marginText(reset.timeIntervalSince(date))
                let prefix = tx("May run out", "Podría agotarse")
                let relativeText = relative(date, margin: margin)
                let label = date.timeIntervalSince(now) < 60 ? nil : minuteLabel(date, reset: reset)
                let text = label.map {
                    let day: Day = short && calendar.isDate($0, inSameDayAs: now) ? .none : .weekday
                    return "\(prefix) " + clock($0, day: day) + " · \(margin) " + tx("before reset", "antes")
                } ?? relativeText
                let spoken = label == nil ? relativeText
                    : "\(prefix) " + clock(date, day: .full) + " · \(margin) " + tx("before reset", "antes del reinicio")
                let accessible = spoken + " · " + estimate
                return fitted([text + suffix, text, relativeText],
                              tone: .quiet, detail: detail, accessible: accessible, help: help(accessible, result: result, reset: reset))
            case .range:
                guard let range, range.upperBound < reset, now < range.upperBound else { return waiting }
                return rangeLine(range, reset: reset, result: result, estimate: estimate, detail: detail)
            case .point:
                guard let date = timing?.nominal?.date, now < date, date < reset else { return waiting }
                let margin = marginText(reset.timeIntervalSince(date))
                let prefix = tx("Likely out", "Se agotaría")
                let before = tx("before reset", "antes")
                let stamp = roundedLabel(date, rule: .toNearestOrAwayFromZero, reset: reset).map {
                    clock($0, day: short && calendar.isDate($0, inSameDayAs: now) ? .none : .full, approximate: true)
                }
                let candidates = stamp.map { ["\(prefix) \($0) · \(margin) \(before)", "\($0) · \(margin) \(before)"] } ?? []
                let accessible = "\(prefix) \(clock(date, day: .full)) · \(margin) " + tx("before reset", "antes del reinicio")
                    + " · " + estimate
                let description = help(accessible, result: result, reset: reset)
                return fitted(candidates + [relative(date, margin: margin), summary], tone: .attention,
                              detail: detail, accessible: description)
            case .exhausted: return unavailable // Observed exhaustion handled above.
            }
        }

        private func balance(_ result: ForecastResult, window: UsageWindow, estimate: String, detail: String?) -> Line? {
            guard let used = result.expectedUsed, used.isFinite, (0..<100).contains(used),
                  (0..<100).contains(window.used) else { return nil }
            let left = 100 - used
            let current = Int((100 - window.used).rounded())
            let rounded = left < 5 ? max(1, Int(left.rounded())) : Int((left / 5).rounded()) * 5
            let belowOne = left < 1 || current == 0
            let figure = belowOne ? tx("<1%", "<1 %") : "~\(min(current, rounded))%"
            let tail = " · " + estimate
            let balance = belowOne ? tx("You'd reach reset with \(figure) left", "Llegarías al reinicio con \(figure)")
                : tx("\(figure) left at reset", "\(figure) restante al reinicio")
            let text = balance + tail
            let help = result.capEvidence == .blocked
                ? tx("This quota is blocked until reset", "Esta cuota está bloqueada hasta el reinicio") : nil
            return fitted([text], tone: .normal, detail: detail, accessible: text, help: help, figure: figure, qualifier: tail)
        }

        private func capText(_ evidence: ForecastCapEvidence?) -> String {
            switch evidence {
            case .blocked:
                return short ? tx("Limited by the weekly quota", "Limitado por la cuota semanal")
                    : tx("Limited by the 5-hour quota", "Limitado por la cuota de 5 horas")
            case .nearLimit:
                return short ? tx("Weekly quota is near its limit", "La cuota semanal está cerca del límite")
                    : tx("5-hour quota is near its limit", "La cuota de 5 horas está cerca del límite")
            case .missing, nil:
                return short ? tx("Waiting for weekly quota data", "Faltan datos de la cuota semanal")
                    : tx("Waiting for 5-hour quota data", "Faltan datos de la cuota de 5 horas")
            }
        }

        private func timeHoldText(_ hold: ForecastTimeHold?) -> String? {
            switch hold {
            case .quickSpan, .quickDirect, .quickDays, .profileSupport, .replaySupport:
                return tx("More readings are needed to estimate when", "Hacen falta más lecturas para estimar cuándo")
            case .quickDebit, .quickPersistence:
                return tx("More sustained use is needed to estimate when", "Hace falta observar un uso más sostenido para estimar cuándo")
            case .scenarioAgreement, .wideRange:
                return tx("The estimates differ too much to show a time", "Las estimaciones difieren demasiado para mostrar una hora")
            case .profileOnly, .unresolvedRisk, nil:
                return nil
            }
        }

        private func rangeLine(_ range: ClosedRange<Date>, reset: Date, result: ForecastResult,
                               estimate: String, detail: String?) -> Line {
            let inside = now >= range.lowerBound
            let earliest = max(now, range.lowerBound)
            let margin = marginText(reset.timeIntervalSince(range.upperBound), reset.timeIntervalSince(earliest))
            let confidence = result.confidence == .initial && result.readiness != .quick
            let suffix = confidence ? " · " + tx("early est.", "inicial") : ""
            let tone: Line.Tone = result.confidence == .learned
                && reset.timeIntervalSince(range.upperBound) > (short ? 900 : 3600) ? .attention : .normal
            let summary = tx("You may hit the limit before reset", "Podrías agotar la cuota antes del reinicio")
            let beforeReset = tx("before reset", "antes del reinicio")
            let endOffset = hasOffsetChange(range)
            let end = clock(range.upperBound, day: .full, offset: endOffset)
            let relativeText = relative(range.upperBound, margin: margin, upperBound: true)
            let lower = roundedLabel(range.lowerBound, rule: .down, reset: reset)
            let upper = roundedLabel(range.upperBound, rule: .up, reset: reset)
            let relativeEnd = inside && (upper == nil || hasOffsetChange(now...max(range.upperBound, upper ?? range.upperBound)))
            let spokenInterval = inside ? tx("May run out by \(end)", "Podría agotarse de aquí a \(end)") : interval(range)
            let spoken = relativeEnd ? relativeText : (inside ? "" : summary + ". ") + spokenInterval + " · \(margin) \(beforeReset)"
            let accessible = spoken + " · " + estimate
            let originalMargin = marginText(reset.timeIntervalSince(range.upperBound), reset.timeIntervalSince(range.lowerBound))
            let original = interval(range) + " · \(originalMargin) \(beforeReset) · " + estimate
            let description = help(relativeEnd ? accessible + ". " + original : original,
                                   result: result, reset: reset, includeInterval: false)
            let before = tx("before reset", "antes")
            var candidates: [String] = []
            if let upper, !relativeEnd {
                let sameDay = calendar.isDate(earliest, inSameDayAs: upper)
                let hideDay = short && sameDay && calendar.isDate(upper, inSameDayAs: now)
                let b = clock(upper, day: inside && !hideDay ? .full : (sameDay ? .none : .full))
                if inside {
                    let text = tx("May run out by \(b)", "Podría agotarse de aquí a \(b)") + " · \(margin) \(before)"
                    candidates = [text + suffix, text]
                } else if let lower {
                    let offset = hasOffsetChange(lower...max(lower, upper))
                    let a = clock(lower, day: hideDay ? .none : .full, offset: offset)
                    let end = clock(upper, day: calendar.isDate(lower, inSameDayAs: upper) ? .none : .full, offset: offset)
                    if lower == upper {
                        candidates = [tx("Around \(a)", "En torno a \(a)") + " · \(margin) \(before)" + suffix]
                    } else if lower < upper {
                        let phrase = tx("May run out between \(a) and \(end)", "Podría agotarse entre \(a) y \(end)")
                        let full = "\(phrase) · \(margin) \(beforeReset)"
                        let shorter = "\(phrase) · \(margin) \(before)"
                        let dates = "\(a)–\(end)"
                        let conditional = tx("May run out \(dates)", "Podría agotarse \(dates)") + " · \(margin) \(before)"
                        let compact = "≈\(dates) · \(margin) " + tx("early", "antes")
                        let numericA = clock(lower, day: hideDay ? .none : .numeric, compact: true, offset: offset)
                        let numericB = clock(upper, day: calendar.isDate(lower, inSameDayAs: upper) ? .none : .numeric,
                                             compact: true, offset: offset)
                        let numeric = "≈\(numericA)–\(numericB)·\(marginText(reset.timeIntervalSince(range.upperBound), reset.timeIntervalSince(earliest), compact: true)) "
                            + tx("early", "antes")
                        candidates = [full + suffix, shorter + suffix, conditional + suffix, full, shorter, conditional,
                                      compact + suffix, numeric + (confidence ? " · est." : ""), compact, numeric]
                    }
                }
            }
            return fitted(candidates + [relativeText + suffix, relativeText, summary], tone: tone, detail: detail,
                          accessible: accessible, help: description)
        }

        private func hasOffsetChange(_ range: ClosedRange<Date>) -> Bool {
            calendar.timeZone.secondsFromGMT(for: range.lowerBound) != calendar.timeZone.secondsFromGMT(for: range.upperBound)
        }

        private func interval(_ range: ClosedRange<Date>) -> String {
            let offset = hasOffsetChange(range)
            let a = clock(range.lowerBound, day: .full, offset: offset)
            let b = clock(range.upperBound, day: .full, offset: offset)
            return tx("Between \(a) and \(b)", "Entre \(a) y \(b)")
        }

        private func help(_ description: String, result: ForecastResult, reset: Date, includeInterval: Bool = true) -> String {
            var parts = description.isEmpty ? [] : [description]
            if let timing = result.timing {
                if includeInterval, let range = timing.range { parts.append(interval(range)) }
                switch timing.rangeSource {
                case .historicalPaths:
                    parts.append(tx("Based on comparable past usage", "Según tramos de uso anteriores comparables"))
                case .scenarios:
                    parts.append(tx("Based on two usage scenarios", "Según dos escenarios de uso"))
                case nil:
                    if result.display == .nearReset && result.readiness == .provisional && timing.nominal != nil {
                        parts.append(tx("Based on your usual usage rate. With less use, you could have quota left at reset",
                                        "Según tu ritmo de uso habitual. Con menos uso, podrías llegar al reinicio con cuota"))
                    }
                }
            }
            parts.append(tx("Resets", "Se reinicia") + " " + clock(reset, day: .full))
            return parts.joined(separator: ". ")
        }

        private enum Day { case none, weekday, full, numeric }

        private func clock(_ date: Date, day: Day, compact: Bool = false, offset: Bool = false,
                           approximate: Bool = false) -> String {
            let formatter = DateFormatter()
            var components = Locale.Components(locale: locale)
            components.languageComponents.languageCode = Locale.LanguageCode(tx("en", "es"))
            formatter.locale = Locale(components: components)
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            switch day {
            case .none: formatter.dateFormat = ""
            case .weekday: formatter.dateFormat = "EEE"
            case .full: formatter.dateFormat = tx("EEE MMM d", "EEE d MMM")
            case .numeric: formatter.dateFormat = tx("EEE M/d", "EEE d/M")
            }
            let prefix = day == .none ? "" : formatter.string(from: date).replacingOccurrences(of: ".", with: "") + " "
            formatter.dateFormat = uses24HourClock ? "HH:mm" : "h:mm a"
            if compact, !uses24HourClock, tx("en", "es") == "en" {
                formatter.amSymbol = "a"
                formatter.pmSymbol = "p"
                formatter.dateFormat = "h:mma"
            }
            let time = formatter.string(from: date)
            formatter.dateFormat = "XXXXX"
            return prefix + (approximate ? "~" : "") + time + (offset ? " " + formatter.string(from: date) : "")
        }

        private func minuteLabel(_ date: Date, reset: Date) -> Date? {
            let seconds = date.timeIntervalSince1970
            let floor = Date(timeIntervalSince1970: (seconds / 60).rounded(.down) * 60)
            if now < floor, floor < reset { return floor }
            let ceil = floor.addingTimeInterval(60)
            return now < ceil && ceil < reset ? ceil : nil
        }

        private func roundedLabel(_ date: Date, rule: FloatingPointRoundingRule, reset: Date) -> Date? {
            let step = short ? 300.0 : 900.0
            let offset = Double(calendar.timeZone.secondsFromGMT(for: date))
            let local = date.timeIntervalSince1970 + offset
            let rounded = Date(timeIntervalSince1970: (local / step).rounded(rule) * step - offset)
            if now < rounded, rounded < reset, calendar.timeZone.secondsFromGMT(for: rounded) == Int(offset) { return rounded }
            return minuteLabel(date, reset: reset)
        }

        private func marginText(_ low: TimeInterval, _ high: TimeInterval? = nil, compact: Bool = false) -> String {
            func unit(_ seconds: TimeInterval) -> Double {
                seconds >= 172_800 ? 86_400 : seconds >= 3600 ? 3600 : 60
            }
            func suffix(_ divisor: Double, _ count: Int) -> String {
                if divisor == 86_400 {
                    return compact ? "d" : tx(count == 1 ? "day" : "days", count == 1 ? "día" : "días")
                }
                return divisor == 3600 ? "h" : compact ? "m" : "min"
            }
            func number(_ seconds: TimeInterval, _ divisor: Double) -> Int {
                max(1, Int((seconds / divisor).rounded()))
            }
            let separator = compact ? "" : " "
            let upper = high ?? low
            let firstUnit = unit(low)
            // Keep hours for both ends until the smaller margin reaches two days.
            let secondUnit = firstUnit == 60 && upper >= 3600 ? 3600.0 : firstUnit
            let a = number(low, firstUnit)
            let b = number(upper, secondUnit)
            let last = "\(b)\(separator)\(suffix(secondUnit, b))"
            if upper < 60 { return "<1\(separator)\(suffix(60, 1))" }
            if low < 60 {
                return compact ? "<1m–\(last)" : tx("under 1 min to \(last)", "de menos de 1 min a \(last)")
            }
            if firstUnit != secondUnit {
                return "~\(a)\(separator)\(suffix(firstUnit, a))–\(last)"
            }
            return a == b ? "~\(last)" : "~\(a)–\(last)"
        }

        private func relative(_ date: Date, margin: String, upperBound: Bool = false) -> String {
            let seconds = date.timeIntervalSince(now)
            let duration = seconds < 60 ? tx("less than 1 min", "menos de 1 min") : marginText(seconds)
            let when: String
            if upperBound, (60..<3600).contains(seconds) {
                let minutes = Int((seconds / 60).rounded(.up))
                when = tx("May run out in the next \(minutes) min", "Podría agotarse en los próximos \(minutes) min")
            } else if upperBound, seconds >= 60 {
                when = tx("May run out within \(duration)", "Podría agotarse en hasta \(duration)")
            } else {
                when = tx("May run out in \(duration)", "Podría agotarse en \(duration)")
            }
            return "\(when) · \(margin) " + tx("before reset", "antes")
        }

        private func fitted(_ candidates: [String], tone: Line.Tone, detail: String?, accessible: String,
                            help: String? = nil, figure: String? = nil, qualifier: String? = nil) -> Line {
            let text = candidates.first { candidate in
                Line(text: candidate, tone: tone, figure: figure).measuredWidth <= tone.textBudget
            } ?? candidates.last!
            return Line(text: text, tone: tone, detail: detail, figure: figure, qualifier: qualifier,
                        accessibilityText: accessible, help: help ?? accessible)
        }
    }

    // MARK: Alerts

    // Positional records contain neither duration nor scope. Preserve each possible cycle until
    // expiry so an upgraded installation recognizes a moved slot even when both slots were fired.
    static func migratedAlerts(_ old: [String: Any]) -> [String: Double] {
        var result: [String: Double] = [:]
        var latestNotification: [String: Double] = [:]
        for (key, timestamp) in old {
            var fields = key.components(separatedBy: "|")
            if fields.first == "v2" { fields.removeFirst() }
            guard fields.count >= 4, let minute = Double(fields[2]), minute.isFinite,
                  let kind = fields.last, ["thr", "proj"].contains(kind) else { continue }
            let reset = minute * 60
            if fields.count == 4 {
                let slot = fields[0] == "codex" ? "any-slot" : fields[1]
                result["legacy|\(fields[0])|\(slot)|\(kind)|\(fields[2])"] = reset
            } else {
                let scope = fields[3..<(fields.count - 1)].joined(separator: "|")
                let id = "\(fields[0])|\(fields[1])|\(scope)|\(kind)"
                if let timestamp = timestamp as? Double, timestamp >= (latestNotification[id] ?? 0) {
                    result[id] = reset
                    latestNotification[id] = timestamp
                }
                // Retain the uncertainty of an old minute-only record at the tolerance boundary.
                result["legacy|\(id)|\(fields[2])"] = reset
            }
        }
        return result
    }

    struct AlertContext {
        let cycle: UsageWindowObservation.AlertCycle
        let resetIn: String

        func id(_ kind: String) -> String { cycle.base + "|" + kind }

        func sameCycle(as other: AlertContext) -> Bool {
            cycle.base == other.cycle.base && QuotaObservation.sameCycle(cycle.reset, other.cycle.reset)
        }

        func wasFired(_ kind: String, recorded: [String: Double]) -> Bool {
            let reset = cycle.reset.timeIntervalSince1970
            if let last = recorded[id(kind)], abs(reset - last) <= QuotaObservation.explicitResetJitter { return true }
            // Old formats kept only a minute, with v2 adding two seconds before truncation.
            let aliases = ["legacy|" + id(kind) + "|", "legacy|" + cycle.legacySlot + "|" + kind + "|"]
            return recorded.contains { key, value in
                aliases.contains { key.hasPrefix($0) } && (value - 602...value + 660).contains(reset)
            }
        }
    }

    private static func alertContext(_ state: UsageState, _ window: UsageWindow, now: Date) -> AlertContext? {
        guard state.available, state.reading?.codexRolloutIdentified != false, (0...100).contains(window.used),
              let reset = UsageJSON.boundedDate(window.resetsAt), reset > now,
              let observation = state.observation(for: window), !observation.inactive,
              !isStale(observation.observedAt, meter: observation.meter, now: now),
              let cycle = observation.alertCycle(provider: state.provider, window: window) else { return nil }
        return AlertContext(cycle: cycle, resetIn: UsagePaceProjection.formatted(reset.timeIntervalSince(now)))
    }

    static func thresholdAlert(_ state: UsageState, _ window: UsageWindow, threshold: Double, now: Date) -> AlertContext? {
        guard 100 - window.used <= threshold else { return nil }
        return alertContext(state, window, now: now)
    }

    private func evaluateThreshold(_ state: UsageState, now: Date) {
        let threshold = Double(store?.config.usageAlertThreshold ?? 20)
        for window in state.orderedWindows {
            guard let context = Self.thresholdAlert(state, window, threshold: threshold, now: now) else { continue }
            let remaining = Int((100 - window.used).rounded())
            fire(context, kind: "thr",
                 title: tx("\(state.provider.title): \(remaining)% left", "\(state.provider.title): te queda \(remaining)%"),
                 body: tx("\(window.localizedTitle) · resets in \(context.resetIn)", "\(window.localizedTitle) · se reinicia en \(context.resetIn)")) { [weak self] in
                guard let self, let current = self.states.first(where: { $0.provider == state.provider }) else { return false }
                let threshold = Double(self.store?.config.usageAlertThreshold ?? 20)
                return current.orderedWindows.contains { visible in
                    visible.used == window.used
                        && Self.thresholdAlert(current, visible, threshold: threshold, now: Date())?.sameCycle(as: context) == true
                }
            }
        }
    }

    static func predictiveCrossing(_ result: ForecastResult, meter: QuotaMeter, reset: Date, now: Date) -> Date? {
        // The learned alert has its own evidence gate and can coexist with a range on the card.
        guard result.confidence == .learned, result.readiness == .likely, result.display != .nearReset,
              let eta = result.eta, let range = result.etaRange else { return nil }
        let end = min(reset, result.timing?.reset ?? reset)
        let nearBand = meter.durationSeconds == 18_000 ? 900.0 : 3600.0
        guard now < eta, eta.timeIntervalSince(now) <= 3600, eta < end,
              result.display == .range || end.timeIntervalSince(range.upperBound) > nearBand else { return nil }
        return eta
    }

    private func predictiveETA(_ state: UsageState, _ window: UsageWindow, now: Date) -> Date? {
        let threshold = Double(store?.config.usageAlertThreshold ?? 20)
        guard 100 - window.used > threshold, let observation = state.observation(for: window),
              let meter = observation.meter, let reset = window.resetsAt, let observationReset = observation.reset,
              let result = forecast(state, window, now: now) else { return nil }
        return Self.predictiveCrossing(result, meter: meter, reset: min(reset, observationReset), now: now)
    }

    private func evaluatePrediction(_ state: UsageState, now: Date) {
        for window in state.orderedWindows {
            guard let context = Self.alertContext(state, window, now: now),
                  let eta = predictiveETA(state, window, now: now) else { continue }
            let remaining = UsagePaceProjection.formatted(eta.timeIntervalSince(now))
            fire(context, kind: "proj",
                 title: tx("\(state.provider.title): estimated to hit the limit in \(remaining)",
                           "\(state.provider.title): se estima que agote la cuota en \(remaining)"),
                 body: tx("\(window.localizedTitle) · resets in \(context.resetIn)", "\(window.localizedTitle) · se reinicia en \(context.resetIn)")) { [weak self] in
                guard let self, let current = self.states.first(where: { $0.provider == state.provider && $0.available }),
                      let visible = current.orderedWindows.first(where: {
                          Self.alertContext(current, $0, now: Date())?.sameCycle(as: context) == true
                      }) else { return false }
                return self.predictiveETA(current, visible, now: Date()) == eta
            }
        }
    }

    private func fire(_ context: AlertContext, kind: String, title: String, body: String, stillValid: @escaping () -> Bool) {
        guard CalaNotifications.available, let run, store?.config.usageAlertsEnabled == true else { return }
        let defaults = UserDefaults.standard
        let id = context.id(kind)
        let fired = defaults.dictionary(forKey: firedKey) as? [String: Double] ?? [:]
        guard !context.wasFired(kind, recorded: fired), pendingAlerts.insert(id).inserted else { return }
        CalaNotifications.authorized(unavailable: { [weak self] in self?.pendingAlerts.remove(id) }) { [weak self] center in
            guard let self else { return }
            guard !run.isCancelled, self.store?.config.usageAlertsEnabled == true, stillValid() else {
                self.pendingAlerts.remove(id)
                return
            }
            CalaNotifications.deliver(center, id: id, title: title, body: body) { [weak self] delivered in
                guard let self else { return }
                self.pendingAlerts.remove(id)
                guard delivered else { return }
                let now = Date().timeIntervalSince1970
                let fired = defaults.dictionary(forKey: self.firedKey) as? [String: Double] ?? [:]
                var recent = fired.filter { $0.value > now - 10 * 86400 }
                recent[id] = context.cycle.reset.timeIntervalSince1970
                defaults.set(recent, forKey: self.firedKey)
                log("usage: alert \(id.split(separator: "|").last ?? "")")
            }
        }
    }
}

/// Shared delivery for tray alerts, including banners while Cala is in front.
final class CalaNotifications: NSObject, UNUserNotificationCenterDelegate {
    private static let delegate = CalaNotifications()
    static var available: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    static func authorized(unavailable: @escaping () -> Void = {}, perform: @escaping (UNUserNotificationCenter) -> Void) {
        guard available else { unavailable(); return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            let authorized = [.authorized, .provisional].contains(settings.authorizationStatus)
            DispatchQueue.main.async {
                guard authorized else { unavailable(); return }
                center.delegate = delegate
                perform(center)
            }
        }
    }

    static func deliver(_ center: UNUserNotificationCenter, id: String, title: String, body: String,
                        completion: @escaping (Bool) -> Void = { _ in }) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil)) { error in
            DispatchQueue.main.async { completion(error == nil) }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}

/// The rollback file keeps the original two-column format and lives independently of forecast buckets.
struct UsageLegacyHistory {
    private let url: URL
    private var history = UsagePaceHistory()
    private var dirty = false
    private var lastSaved = Date.distantPast

    init(url: URL, now: Date) {
        self.url = url
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size < 2_000_000,
              let data = try? Data(contentsOf: url),
              let raw = try? JSONDecoder().decode([String: [[Double]]].self, from: data) else { return }
        history.restore(raw, now: now)
        dirty = raw != history.persistedSamples
    }

    mutating func ingest(_ state: UsageState, now: Date) {
        guard let reading = state.reading else { return }
        let samples = history.persistedSamples
        for window in reading.windows {
            guard let key = UsagePaceHistory.key(state.provider, window),
                  let date = state.observation(for: window)?.observedAt,
                  date <= now.addingTimeInterval(5), now.timeIntervalSince(date) <= 43_200,
                  date.timeIntervalSince1970 > (samples[key]?.last?.first ?? -.infinity) else { continue }
            history.ingest(UsageReading(windows: [window], plan: reading.plan, date: date), for: state.provider, now: now)
            dirty = true
        }
    }

    mutating func save(now: Date, force: Bool = false) {
        guard force || (dirty && now.timeIntervalSince(lastSaved) >= 60) else { return }
        let previous = history.persistedSamples
        history.restore(previous, now: now)
        let recent = history.persistedSamples
        dirty = dirty || previous != recent
        guard dirty else { return }
        do {
            let data = try JSONEncoder().encode(recent)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            lastSaved = now
            dirty = false
        } catch { log("usage: legacy history write failed") }
    }
}

/// The existing forecast and learning rows, shared with the offscreen usage check.
struct UsageForecastRow: View {
    let line: UsagePace.Line
    let secondary: Color
    let tertiary: Color
    let iconColor: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            forecast
            if let detail = line.detail {
                Text(detail).font(.system(size: 9.5)).foregroundStyle(tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var forecast: some View {
        switch line.tone {
        case .quiet:
            Text(line.text).font(.system(size: line.tone.fontSize)).foregroundStyle(secondary)
                .fixedSize(horizontal: false, vertical: true)
        case .normal:
            Text(styled).font(.system(size: line.tone.fontSize)).foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        case .attention, .critical:
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Image(systemName: line.tone == .critical ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(iconColor)
                Text(line.text).font(.system(size: line.tone.fontSize, weight: .semibold)).foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var styled: AttributedString {
        var text = AttributedString(line.text)
        if let figure = line.figure, let range = text.range(of: figure) {
            text[range].font = Font.system(size: line.tone.fontSize, weight: .semibold).monospacedDigit()
        }
        if let qualifier = line.qualifier, let range = text.range(of: qualifier, options: .backwards) {
            text[range].foregroundColor = secondary
        }
        return text
    }
}
