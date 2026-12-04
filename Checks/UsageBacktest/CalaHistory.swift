import Foundation

struct FrozenCase {
    let current: ReplayObservation
    let seriesID: Int
    let name: String
    let window: UsageWindow
}

struct CalaHistory {
    private struct Manifest: Decodable {
        struct Track: Decodable {
            struct Cursor: Decodable { let previous: QuotaObservation? }
            let series: QuotaSeries
            let tail: [QuotaObservation]
            let cursor: Cursor
            let apiAnchor: QuotaObservation?
            let boundaries: [ContinuityCut]
            var originals: [QuotaObservation] { tail + [cursor.previous, apiAnchor].compactMap { $0 } }
        }
        let series: [Int: QuotaSeries]
        let tracks: [Track]
    }

    private struct Cache: Decodable {
        let readings: [String: UsageReading]
        let observations: [String: [String: UsageWindowObservation]]
    }

    private let manifest: Manifest
    let snapshot: QuotaHistorySnapshot

    init(directory: URL, asOf: Date) throws {
        manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: directory.appendingPathComponent("manifest.json")))
        let store = UsageQuotaHistory(directory: directory, clock: { asOf }, report: { warn("Cala history: \($0)") })
        snapshot = store.snapshot()
    }

    private var aliases: [QuotaProfileID: String] {
        var result: [QuotaProfileID: String] = [:]
        for (id, series) in manifest.series.sorted(by: { $0.key < $1.key }) where result[series.profile] == nil {
            result[series.profile] = "cala-\(id)"
        }
        return result
    }

    func series(id: Int) -> QuotaSeries? { manifest.series[id] }

    func retrospective(asOf: Date) -> [ReplaySeries] {
        let aliases = aliases
        return manifest.series.sorted(by: { $0.key < $1.key }).compactMap { _, series in
            guard series.meter.durationSeconds == weekly || series.meter.durationSeconds == short else { return nil }
            let alias = aliases[series.profile]!
            let tracks = manifest.tracks.filter { $0.series == series }
            let originals = tracks.flatMap(\.originals)
            let buckets = snapshot.buckets(for: series, in: fullRange)
            var observations = originals.map { ReplayObservation($0, profileAlias: alias) }
            var hits: [ObservedHit] = []
            for bucket in buckets {
                if let hit = bucket.firstHit, hit <= asOf {
                    hits.append(ObservedHit(date: hit, reset: bucket.cycle.reset, segmentStart: bucket.cycle.segmentStart))
                }
                for sample in bucket.earlierCompanionSamples + [bucket.latest].compactMap({ $0 }) {
                    let quota = QuotaObservation(series: series, date: sample.date, used: sample.used, reset: bucket.cycle.reset,
                                                 source: sample.source, attribution: sample.attribution,
                                                 companion: sample.companion, bindingWeekly: sample.bindingWeekly,
                                                 hardBlockUntil: sample.hardBlockUntil)
                    // Buckets retain a segment anchor but not the sample's reset provenance.
                    observations.append(ReplayObservation(quota, profileAlias: alias, inferredReset: true))
                }
            }
            return ReplaySeries(source: .cala, observations: observations, cuts: tracks.flatMap(\.boundaries), hits: hits)
        }
    }

    func frozen(cacheURL: URL, asOf: Date) throws -> [FrozenCase] {
        let cache = try JSONDecoder().decode(Cache.self, from: Data(contentsOf: cacheURL))
        let aliases = aliases
        var cases: [FrozenCase] = []
        for key in cache.readings.keys.sorted() {
            guard let provider = UsageProvider(rawValue: key), let reading = cache.readings[key], reading.date <= asOf,
                  let observations = cache.observations[key] else { continue }
            let plan = UsageQuotaCapture.plan(reading.quota?.plan ?? reading.plan)
            for window in reading.windows {
                guard let observation = observations[window.id], !observation.inactive,
                      let meter = observation.meter, let reset = UsageWindowObservation.cycleReset(observation.reset),
                      observation.observedAt <= asOf, reset > asOf else { continue }
                let tracks = manifest.tracks.filter {
                    $0.series.provider == provider && $0.series.meter == meter && $0.series.plan == plan
                }
                let candidates = tracks.flatMap(\.originals).filter {
                    $0.date <= observation.observedAt && QuotaObservation.sameCycle($0.reset, reset)
                }
                guard Set(candidates.map(\.series)).count == 1,
                      let saved = candidates.filter({ $0.source == .api }).max(by: { $0.date < $1.date }),
                      let id = manifest.series.first(where: { $0.value == saved.series })?.key else {
                    warn("Cala cache: no unambiguous API track for \(key)/\(window.id)")
                    continue
                }
                let rows = snapshot.buckets(for: saved.series, in: fullRange)
                guard !rows.contains(where: {
                    ($0.latest?.date ?? .distantPast) > asOf || ($0.firstHit ?? .distantPast) > asOf
                }), !snapshot.gaps(for: saved.series, in: fullRange).contains(where: { $0.end > asOf }) else {
                    warn("Cala cache: frozen history contains observations after the cutoff for \(key)/\(window.id)")
                    continue
                }
                let pairedDuration = meter.durationSeconds == short ? weekly : short
                let other = reading.windows.first { observations[$0.id]?.meter == QuotaMeter(scope: .shared, durationSeconds: pairedDuration) }
                var cap: QuotaCapState = .unknown
                if let other, let otherObservation = observations[other.id], otherObservation.observedAt == observation.observedAt {
                    if otherObservation.inactive { cap = .present(.inactive) }
                    else if let pairedReset = other.resetsAt, pairedReset > observation.observedAt,
                            pairedReset.timeIntervalSince(observation.observedAt) <= Double(pairedDuration) {
                        cap = .present(.active(used: other.used, reset: pairedReset))
                    }
                }
                let quota = QuotaObservation(series: saved.series, date: observation.observedAt, used: window.used, reset: reset,
                                             source: .api, companion: meter.durationSeconds == short ? .unknown : cap,
                                             bindingWeekly: meter.durationSeconds == short ? cap : .unknown)
                guard let current = quota.normalized(now: asOf) else { continue }
                let name = "\(key)/\(window.id)"
                if saved != current {
                    var previousWindow = window
                    previousWindow.used = saved.used
                    previousWindow.resetsAt = saved.reset
                    cases.append(FrozenCase(current: ReplayObservation(saved, profileAlias: aliases[saved.series.profile]!),
                                            seriesID: id, name: name + "/persistedAPI", window: previousWindow))
                }
                cases.append(FrozenCase(current: ReplayObservation(current, profileAlias: aliases[saved.series.profile]!),
                                        seriesID: id, name: name, window: window))
            }
        }
        return cases
    }
}
