
// Compiled only by the offline replay. Seed the exact reading without starting the service or sending notifications.
extension UsagePace {
    func backtestLine(_ result: ForecastResult, current: QuotaObservation, window: UsageWindow, now: Date,
                      rolloutUnidentified: Bool)
        -> (line: Line?, predictiveEligible: Bool) {
        let meter = current.series.meter
        var reading = UsageReading(windows: [window], plan: current.series.plan, date: current.date)
        if rolloutUnidentified { reading.codexRolloutIdentified = false }
        let state = UsageState(provider: current.series.provider, signedIn: true, reading: reading,
                               windowObservations: [window.id: UsageWindowObservation(observedAt: current.date,
                                                                                      meter: meter, reset: current.reset)])
        let meterKey = MeterKey(provider: current.series.provider, meter: meter)
        let entry = Entry.advanced(nil, with: current)
        entries[meterKey] = entry
        record(.init(result: result, calculatedAt: now), for: entry.key, started: 0)
        let hasContext = Self.alertContext(state, window, now: now) != nil
        #if BACKTEST_LEGACY
        let predicts = predictiveETA(state, window, now: now) != nil || quickWarning(state, window, now: now)
        return (line(state, window, now: now), hasContext && predicts)
        #elseif BACKTEST_NEW_LINE
        #if BACKTEST_NEW_CAP
        let cap = meter.durationSeconds == short ? current.bindingWeekly : current.companion
        let rendered = Self.forecastLine(result, window: window, meter: meter, now: now,
                                         calendar: BacktestClock.calendar, locale: BacktestClock.locale,
                                         language: "es", uses24HourClock: true,
                                         capConfirmed: QuotaCapBand(cap, at: now).nearLimit)
        #else
        let rendered = Self.forecastLine(result, window: window, meter: meter, now: now,
                                         calendar: BacktestClock.calendar, locale: BacktestClock.locale,
                                         language: "es", uses24HourClock: true)
        #endif
        return (rendered, hasContext && predictiveETA(state, window, now: now) != nil)
        #else
        return (nil, hasContext)
        #endif
    }
}
