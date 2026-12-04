import Foundation

struct Scan {
    let rows: [ReplayObservation]
    let candidates: Int
    let identified: Int
    let truncated: Bool
    let unsupported: Int
    let files: Int
    let incompleteFiles: Int
    let incompleteDays: Int
    let compressedFiles: Int
    let bytes: Int
    let compressedBytes: Int
    let seconds: Double
    let foreignSeen: Bool
    let timeline: UsageCodexBackfill.AccountTimeline
}

func scan(root: URL, asOf: Date, calendar: Calendar, key: QuotaImportKey, account: QuotaAccount?) -> Scan {
    var limits = UsageCodexBackfill.Limits()
    // Keep the production line and observation bounds. Offline replay gets longer wall-clock budgets.
    limits.elapsed = 120
    limits.finalElapsed = 600
    limits.pause = 0
    let started = ProcessInfo.processInfo.systemUptime
    let importer = UsageCodexBackfill(sessionsRoot: root, now: asOf, calendar: calendar, account: account, limits: limits)
    let done = DispatchSemaphore(value: 0)
    var pass: UsageCodexBackfill.Pass?
    func receive(_ result: UsageCodexBackfill.Pass) {
        pass = result
        done.signal()
    }
    importer.scanNextPass(receive)
    done.wait()
    if pass!.moreFiles {
        importer.scanNextPass(receive)
        done.wait()
    }
    let result = pass!
    var unsupported = 0
    let rows = result.replayCandidates.flatMap { candidate -> [ReplayObservation] in
        // There is no live anchor in a replay. Admit only directly parseable rows (unlabeled, or identified by the
        // login next to the archive), with no inferred plan, duration, or future same-cycle anchor.
        let reading = candidate.reading
        return UsageQuotaCapture.observations(reading, provider: .codex, profile: key.profile,
                                        timeZoneID: key.timeZoneID, source: .rollout, attribution: .provisional,
                                        now: asOf).compactMap { quota -> ReplayObservation? in
            guard quota.series.meter.durationSeconds == weekly || quota.series.meter.durationSeconds == short else {
                unsupported += 1
                return nil
            }
            let available = max(quota.date, reading.date)
            return available <= asOf ? ReplayObservation(quota, availableAt: available, rolloutIdentified: candidate.identified) : nil
        }
    }
    return Scan(rows: rows, candidates: result.replayCandidates.count,
                identified: result.replayCandidates.filter(\.identified).count, truncated: result.truncated, unsupported: unsupported,
                files: result.files, incompleteFiles: result.incompleteFiles, incompleteDays: result.incompleteDays,
                compressedFiles: result.compressedFiles, bytes: result.bytesRead, compressedBytes: result.compressedBytesRead,
                seconds: ProcessInfo.processInfo.systemUptime - started, foreignSeen: result.foreignSeen,
                timeline: UsageCodexBackfill.accountTimeline(result.replayCandidates, key: key, now: asOf))
}
