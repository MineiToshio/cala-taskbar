import Foundation

let weekly = 604_800
let short = 18_000
let fullRange = Date.distantPast..<Date.distantFuture

func freshness(_ duration: Int) -> TimeInterval { duration == short ? 600 : 1_800 }

enum SourceKind: String, Codable { case cala, rollouts }

func scopeName(_ scope: QuotaMeterScope) -> String {
    switch scope {
    case .shared: "shared"
    case .modelID(let id): "id:" + id
    case .modelName(let name): "name:" + name
    case .legacyClaude(let name): "legacy:" + name
    }
}

// Wire types carry only quota evidence. Profile identifiers are replaced before serialization.
struct ReplayObservation: Codable {
    let provider: UsageProvider
    let profileAlias: String
    let plan: String
    let scope: QuotaMeterScope
    let durationSeconds: Int
    let timeZoneID: String
    let observedAt: Date
    let availableAt: Date
    let used: Double
    let reset: Date
    let source: QuotaSource
    let attribution: QuotaAttribution
    let resetKind: QuotaResetKind
    let inferredReset: Bool
    let rolloutIdentified: Bool?
    let companion: QuotaCapState
    let bindingWeekly: QuotaCapState
    let hardBlockUntil: Date?

    init(_ quota: QuotaObservation, availableAt: Date? = nil, profileAlias: String? = nil,
         inferredReset: Bool = false, rolloutIdentified: Bool? = nil) {
        provider = quota.series.provider
        self.profileAlias = profileAlias ?? quota.series.profile.rawValue
        plan = quota.series.plan
        scope = quota.series.meter.scope
        durationSeconds = quota.series.meter.durationSeconds
        timeZoneID = quota.series.timeZoneID
        observedAt = quota.date
        self.availableAt = availableAt ?? quota.date
        used = quota.used
        reset = quota.reset
        source = quota.source
        attribution = quota.attribution
        resetKind = quota.resetKind
        self.inferredReset = inferredReset
        self.rolloutIdentified = rolloutIdentified
        companion = quota.companion
        bindingWeekly = quota.bindingWeekly
        hardBlockUntil = quota.hardBlockUntil
    }

    var quota: QuotaObservation {
        QuotaObservation(series: series, date: observedAt, used: used, reset: reset, source: source,
                         resetKind: resetKind, attribution: attribution, companion: companion,
                         bindingWeekly: bindingWeekly, hardBlockUntil: hardBlockUntil)
    }

    var series: QuotaSeries {
        QuotaSeries(provider: provider, profile: QuotaProfileID(rawValue: profileAlias), plan: plan,
                    meter: QuotaMeter(scope: scope, durationSeconds: durationSeconds), timeZoneID: timeZoneID)
    }
}

struct ContinuityCut: Codable {
    let date: Date
    let breaksQuiet: Bool
}

struct ObservedHit {
    let date: Date
    let reset: Date
    let segmentStart: Date
}

struct ReplaySeries {
    let source: SourceKind
    var observations: [ReplayObservation]
    var cuts: [ContinuityCut] = []
    var hits: [ObservedHit] = []
}

struct Evidence: Codable {
    let id: Int
    let observations: [ReplayObservation]
    let cuts: [ContinuityCut]
}

enum LabelKind: String, Codable {
    case hit, approximateNoHit, unresolved, open, frozen
    var scored: Bool { self == .hit || self == .approximateNoHit }
}

struct CycleLabel: Codable {
    let kind: LabelKind
    var finalUsed: Double? = nil
    var hitLo: Date? = nil
    var hitHi: Date? = nil
    var tight = false
    var terminalResetInferred: Bool? = nil
    var terminalAt: Date? = nil
}

struct Origin: Codable {
    let id: Int
    let evidenceID: Int
    let sourceKind: SourceKind
    let cycleID: Int
    let cycleReset: Date
    let checkpoint: String
    let now: Date
    let current: ReplayObservation
    let label: CycleLabel
    var frozenSeriesID: Int? = nil
    var frozenName: String? = nil
    var window: UsageWindow? = nil
}

enum ReplayInput: Codable {
    case evidence(Evidence)
    case origin(Origin)
}

struct Inventory: Codable, Equatable {
    let admitted: Int
    let excluded: Int
    let buckets: Int
    let gaps: Int
    let directSeconds: Double
    let quietSeconds: Double
    let inferredResets: Int
}

struct Presentation: Codable {
    let modelVersion: String
    let inventory: Inventory
    var expectedUsed: Double? = nil
    var confidence: String? = nil
    var pathCount: Int? = nil
    var probability: Double? = nil
    var nominalETA: Date? = nil
    var conservativeETA: Date? = nil
    var etaRangeStart: Date? = nil
    var etaRangeEnd: Date? = nil
    var nominalMarginSeconds: Double? = nil
    var quickWarning: Bool? = nil
    var legacyHighUse: Bool? = nil
    var presentation = "insufficient"
    var text: String? = nil
    var detail: String? = nil
    var tone: String? = nil
    var visualWarning = false
    var predictiveEligible = false
    var visibleETA = false
    var visibleRange = false
    var riskCandidate: Bool? = nil
    var engineDisplay: String? = nil
    var timeHold: String? = nil
    var hold: String? = nil
    var capEvidence: String? = nil
    var nominalHitsAtReset: Bool? = nil
    var forecastReset: Date? = nil
    var earliestScenarioCrossing: Date? = nil
    var availablePathCount: Int? = nil
    var usedPathCount: Int? = nil
}

struct ResultRow: Codable {
    let schemaVersion: Int
    let originID: Int
    let sourceKind: SourceKind
    let provider: UsageProvider
    let profileAlias: String
    let plan: String
    let scope: String
    let durationSeconds: Int
    let timeZoneID: String
    let cycleID: Int
    let checkpoint: String
    let observedAt: Date
    let asOf: Date
    let reset: Date
    let currentUsed: Double
    let resetInferred: Bool
    let labelKind: LabelKind
    let finalUsed: Double?
    let hitLo: Date?
    let hitHi: Date?
    let tightTerminal: Bool
    let terminalResetInferred: Bool?
    let terminalAt: Date?
    let frozenName: String?
    let result: Presentation

    init(_ origin: Origin, _ result: Presentation) {
        schemaVersion = 1
        originID = origin.id
        sourceKind = origin.sourceKind
        provider = origin.current.provider
        profileAlias = origin.current.profileAlias
        plan = origin.current.plan
        scope = scopeName(origin.current.scope)
        durationSeconds = origin.current.durationSeconds
        timeZoneID = origin.current.timeZoneID
        cycleID = origin.cycleID
        checkpoint = origin.checkpoint
        observedAt = origin.current.observedAt
        asOf = origin.now
        reset = origin.cycleReset
        currentUsed = origin.current.used
        resetInferred = origin.current.inferredReset
        labelKind = origin.label.kind
        finalUsed = origin.label.finalUsed
        hitLo = origin.label.hitLo
        hitHi = origin.label.hitHi
        tightTerminal = origin.label.tight
        terminalResetInferred = origin.label.terminalResetInferred
        terminalAt = origin.label.terminalAt
        frozenName = origin.frozenName
        self.result = result
    }

    // Flatten the scored row so column names stay stable across adapters and in jq.
    func encoded() throws -> Data {
        let encoder = wireEncoder()
        var row = try JSONSerialization.jsonObject(with: encoder.encode(self)) as! [String: Any]
        let model = row.removeValue(forKey: "result") as! [String: Any]
        row.merge(model) { current, _ in current }
        for key in ["expectedUsed", "confidence", "pathCount", "probability", "nominalETA", "conservativeETA",
                    "etaRangeStart", "etaRangeEnd", "nominalMarginSeconds", "quickWarning", "legacyHighUse",
                    "text", "detail", "tone", "finalUsed", "hitLo", "hitHi"] where row[key] == nil {
            row[key] = NSNull()
        }
        return try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    static func decode(_ data: Data) throws -> Self {
        let decoder = wireDecoder()
        var row = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        row["result"] = row
        return try decoder.decode(Self.self, from: JSONSerialization.data(withJSONObject: row))
    }
}

func wireEncoder() -> JSONEncoder {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .secondsSince1970
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return encoder
}

func wireDecoder() -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .secondsSince1970
    return decoder
}

func readLines(_ path: String) throws -> [Data] {
    try Data(contentsOf: URL(fileURLWithPath: path)).split(separator: 10).map { Data($0) }
}

func stamp(_ date: Date) -> String { ISO8601DateFormatter().string(from: date) }
