import Foundation

func log(_ message: String) {}

final class ModuleCancellation: @unchecked Sendable {
    var isCancelled: Bool { fatalError("Unexpected service startup in backtest") }
    func cancel() { fatalError("Unexpected service startup in backtest") }
}

enum BacktestClock {
    static let locale = Locale(identifier: "es_PE")
    nonisolated(unsafe) static var calendar = replayCalendar("America/Lima")
    static var zone: TimeZone { calendar.timeZone }

    static func clock(_ date: Date) -> String {
        let format = DateFormatter()
        format.locale = locale
        format.timeZone = zone
        format.dateFormat = "HH:mm"
        return format.string(from: date)
    }

    static func weekday(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(locale: locale, timeZone: zone).weekday(.wide))
    }
}

protocol ForecastAdapter {
    var version: String { get }
    func present(_ result: ForecastResult, inventory: Inventory, current: QuotaObservation,
                 origin: Origin, window: UsageWindow) -> Presentation
}

extension ForecastAdapter {
    func run(snapshot: QuotaHistorySnapshot, inventory: Inventory, current: QuotaObservation, origin: Origin) -> Presentation {
        BacktestClock.calendar = replayCalendar(current.series.timeZoneID)
        appLanguageOverride = "es"
        let result = UsageForecast().forecast(snapshot: snapshot, current: current, calendar: BacktestClock.calendar, now: origin.now)
        let window = origin.window ?? UsageWindow(id: "meter", title: "", used: current.used, resetsAt: current.reset,
                                                    durationMinutes: Double(current.series.meter.durationSeconds) / 60)
        return present(result, inventory: inventory, current: current, origin: origin, window: window)
    }
}

#if BACKTEST_LEGACY
struct LegacyAdapter: ForecastAdapter {
    let version: String

    func present(_ result: ForecastResult, inventory: Inventory, current: QuotaObservation,
                 origin: Origin, window: UsageWindow) -> Presentation {
        let rendered = UsagePace().backtestLine(result, current: current, window: window, now: origin.now,
                                               rolloutUnidentified: origin.current.rolloutIdentified == false)
        let line = rendered.line
        let text = line?.text ?? ""
        let highUse = text == "Uso alto · podría agotarse antes del reinicio"
        let risk = text == "Podrías agotar la cuota antes del reinicio"
        let eta = text.hasPrefix("Probablemente se agote ")
        let kind: String
        if highUse { kind = "legacyHighUse" }
        else if risk { kind = result.quickWarning ? "legacyQuickWarning" : "legacyRisk" }
        else if eta { kind = "legacyETA" }
        else if text == "Cuota agotada" { kind = "exhausted" }
        else if line?.figure != nil { kind = "remaining" }
        else { kind = "insufficient" }

        return Presentation(modelVersion: version, inventory: inventory, expectedUsed: result.expectedUsed,
                            probability: result.exhaustProbability, nominalETA: result.eta,
                            etaRangeStart: result.etaRange?.lowerBound, etaRangeEnd: result.etaRange?.upperBound,
                            quickWarning: result.quickWarning, legacyHighUse: highUse, presentation: kind,
                            text: line?.text, detail: line?.detail, tone: line.map { String(describing: $0.tone) },
                            visualWarning: highUse || risk || eta, predictiveEligible: rendered.predictiveEligible,
                            visibleETA: eta, riskCandidate: highUse || risk || eta || result.quickWarning,
                            hold: result.hold == .none ? nil : String(describing: result.hold))
    }
}
#endif

#if BACKTEST_NEW
struct NewAdapter: ForecastAdapter {
    let version = "v2"

    func present(_ result: ForecastResult, inventory: Inventory, current: QuotaObservation,
                 origin: Origin, window: UsageWindow) -> Presentation {
        let rendered = UsagePace().backtestLine(result, current: current, window: window, now: origin.now,
                                               rolloutUnidentified: origin.current.rolloutIdentified == false)
        let timing = result.timing
        let line = rendered.line
        let text = line?.text ?? ""
        let noLine = text.isEmpty || text == "Aún no hay datos suficientes" || text == "Calculando…"
        let undatedWarning = text == "Podrías agotar la cuota antes del reinicio"
            || text.hasPrefix("Podría agotarse antes del reinicio ·")
        var presentation = String(describing: result.display)
        if noLine || result.hold != .none { presentation = "insufficient" }
        else if line?.figure != nil { presentation = "remaining" }
        else if undatedWarning { presentation = "riskWithoutTime" }

        let visibleETA = presentation == "point" || (presentation == "nearReset"
            && (timing?.nominal != nil || timing?.nominalHitsAtReset == true))
        let visibleRange = presentation == "range"
        let candidate = if result.usedPathCount > 0 {
            UsageForecast.materialReplayRisk(probability: result.exhaustProbability ?? 0, hitWeeks: result.hitWeeks)
        } else {
            timing?.nominal != nil || timing?.nominalHitsAtReset == true
        }
        return Presentation(modelVersion: version, inventory: inventory, expectedUsed: result.expectedUsed,
                            confidence: String(describing: result.confidence), pathCount: result.pathCount,
                            probability: result.exhaustProbability, nominalETA: timing?.nominal?.date,
                            conservativeETA: timing?.conservative?.date, etaRangeStart: timing?.range?.lowerBound,
                            etaRangeEnd: timing?.range?.upperBound, nominalMarginSeconds: timing?.nominal?.secondsBeforeReset,
                            quickWarning: result.quickWarning, presentation: presentation,
                            text: line?.text, detail: line?.detail, tone: line.map { String(describing: $0.tone) },
                            visualWarning: presentation == "range" || presentation == "point" || presentation == "riskWithoutTime",
                            predictiveEligible: rendered.predictiveEligible, visibleETA: visibleETA, visibleRange: visibleRange,
                            riskCandidate: candidate || visibleETA || visibleRange || presentation == "riskWithoutTime",
                            engineDisplay: String(describing: result.display), timeHold: result.timeHold.map { String(describing: $0) },
                            hold: result.hold == .none ? nil : String(describing: result.hold),
                            capEvidence: result.capEvidence.map { String(describing: $0) },
                            nominalHitsAtReset: timing?.nominalHitsAtReset, forecastReset: timing?.reset,
                            earliestScenarioCrossing: timing?.earliestScenarioCrossing,
                            availablePathCount: result.availablePathCount, usedPathCount: result.usedPathCount)
    }
}
#endif

func availableAdapter(_ role: String, baselineHash: String) -> (any ForecastAdapter)? {
    #if BACKTEST_LEGACY
    if role == "baseline" { return LegacyAdapter(version: baselineHash) }
    #endif
    #if BACKTEST_NEW
    if role == "new" { return NewAdapter() }
    #endif
    return nil
}
