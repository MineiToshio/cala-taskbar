import Foundation

enum VercelBilling {
    static let timeZone = TimeZone(identifier: "America/Los_Angeles")!
    static let refreshInterval: TimeInterval = 15 * 60
    static let includedCredit: Decimal = 20
    static let creditCurrency = "USD"

    struct Summary: Sendable {
        let cycleStart: Date
        let cycleEnd: Date
        let dataThrough: Date
        let currency: String
        let spent: Decimal
        let appliedCredits: Decimal?
        let services: [Service]

        var lastUsageDay: Date { dataThrough.addingTimeInterval(-1) }

        func current(at date: Date) -> Self? {
            cycleStart <= date && date < cycleEnd ? self : nil
        }

        var remaining: Decimal? {
            currency == creditCurrency ? max(0, includedCredit - spent) : nil
        }

        var overage: Decimal? {
            currency == creditCurrency ? max(0, spent - includedCredit) : nil
        }

        var creditProgress: Double? {
            guard currency == creditCurrency else { return nil }
            return NSDecimalNumber(decimal: min(1, max(0, spent / includedCredit))).doubleValue
        }

        var meter: Meter? { VercelBilling.meter(spent: spent, currency: currency) }
    }

    /// How much of the included credit a cycle has used. `high` starts at `highUsage`; `over` once spending passes the credit.
    struct Meter: Equatable, Sendable {
        enum Level: Equatable, Sendable { case normal, high, over }
        let fraction: Double
        let level: Level
        let remaining: Decimal
        let over: Decimal
        /// Where the credit ends along a bar that holds the whole spend: 1 unless the spend went over the credit.
        let creditPosition: Double
    }

    static let highUsage = 0.75

    /// nil when the amount isn't in the credit's currency or there's no credit to measure against.
    static func meter(spent: Decimal, currency: String, credit: Decimal = includedCredit) -> Meter? {
        guard currency == creditCurrency, credit > 0 else { return nil }
        let used = max(0, spent)
        let ratio = NSDecimalNumber(decimal: used / credit).doubleValue
        let over = max(0, used - credit)
        let level: Meter.Level = over > 0 ? .over : ratio >= highUsage ? .high : .normal
        return Meter(fraction: min(1, ratio), level: level, remaining: max(0, credit - used), over: over,
                     creditPosition: ratio > 1 ? 1 / ratio : 1)
    }

    struct Service: Identifiable, Sendable {
        let name: String
        let cost: Decimal
        let quantities: [Quantity]

        var id: String { name }
    }

    struct Quantity: Identifiable, Sendable {
        let unit: String
        let amount: Decimal

        var id: String { unit }
    }

    enum Problem: Error, Equatable, Sendable {
        case noData, malformed, mixedCurrencies, unauthorized, forbidden, notFound
        case unavailable(retryAt: Date?)
        case rateLimited(retryAt: Date)
        case request(ProjectsProblem)

        var retryAt: Date? {
            switch self {
            case .unavailable(let date): date
            case .rateLimited(let date): date
            default: nil
            }
        }
    }

    static func canRefresh(lastAttempt: Date, retryAt: Date?, now: Date, force: Bool) -> Bool {
        (retryAt ?? .distantPast) <= now && (force || now.timeIntervalSince(lastAttempt) >= refreshInterval)
    }

    static func query(teamID: String, now: Date) -> [URLQueryItem] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let monthStart = calendar.dateInterval(of: .month, for: now)!.start
        // Include the start of any shifted monthly cycle and let the charges identify it.
        let lookback = calendar.date(byAdding: .day, value: -35, to: calendar.startOfDay(for: now))!
        let iso = ISO8601DateFormatter()
        return [
            URLQueryItem(name: "teamId", value: teamID),
            URLQueryItem(name: "from", value: iso.string(from: min(monthStart, lookback))),
            URLQueryItem(name: "to", value: iso.string(from: now))
        ]
    }

    static func responseProblem(status: Int, retryAfter: String?, reset: String? = nil, now: Date = Date()) -> Problem? {
        switch status {
        case 200..<300: nil
        case 401: .unauthorized
        case 403: .forbidden
        case 404: .notFound
        case 429: .rateLimited(retryAt: VercelCore.rateLimit(retryAfter: retryAfter, reset: reset, now: now).retryAt)
        case 503: .unavailable(retryAt: VercelCore.retryAfterDate(retryAfter, now: now))
        default: .request(.response)
        }
    }

    static func formatDay(_ date: Date, language: String) -> String {
        date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted,
                                        locale: Locale(identifier: language), timeZone: timeZone))
    }

    static func summarize(_ data: Data, now: Date = Date()) throws -> Summary {
        let decoder = JSONDecoder()
        let iso = ISO8601DateFormatter()
        let fractionalISO = ISO8601DateFormatter()
        fractionalISO.formatOptions.insert(.withFractionalSeconds)
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(String.self)
            guard let date = iso.date(from: value) ?? fractionalISO.date(from: value) else { throw Problem.malformed }
            return date
        }

        var cycle: Cycle?
        for line in data.split(separator: 0x0A) {
            if line.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }) { continue }
            let charge: Charge
            do { charge = try decoder.decode(Charge.self, from: Data(line)) }
            catch { throw Problem.malformed }
            if charge.periodStart < (cycle?.start ?? .distantPast) { continue }
            if cycle?.start != charge.periodStart { cycle = Cycle(charge) }
            cycle?.add(charge)
        }
        guard let cycle, cycle.start <= now, now < cycle.end else { throw Problem.noData }
        return try cycle.summary()
    }

    private struct Cycle {
        let start: Date
        let end: Date
        var dataThrough: Date
        var currencies = Set<String>()
        var spent: Decimal = 0
        var credits: Decimal?
        var services: [String: ServiceTotals] = [:]

        init(_ first: Charge) {
            start = first.periodStart
            end = first.periodEnd
            dataThrough = first.chargeEnd
        }

        mutating func add(_ charge: Charge) {
            dataThrough = max(dataThrough, charge.chargeEnd)
            if let currency = charge.currency { currencies.insert(currency) }
            switch charge.category {
            case .usage:
                spent += charge.cost
                services[charge.service, default: ServiceTotals()].add(charge)
            case .credit:
                credits = (credits ?? 0) + charge.cost
            case .other:
                break
            }
        }

        func summary() throws -> Summary {
            guard currencies.count <= 1 else { throw Problem.mixedCurrencies }
            let ordered = services.sorted { lhs, rhs in
                lhs.value.cost == rhs.value.cost ? lhs.key < rhs.key : lhs.value.cost > rhs.value.cost
            }
            let top = ordered.prefix(5).map { name, total in
                let quantities = total.quantities.sorted(by: { $0.key < $1.key }).map {
                    Quantity(unit: $0.key, amount: $0.value)
                }
                return Service(name: name, cost: total.cost, quantities: quantities)
            }
            return Summary(cycleStart: start, cycleEnd: end, dataThrough: dataThrough,
                           currency: currencies.first ?? creditCurrency, spent: spent, appliedCredits: credits, services: top)
        }
    }

    private struct ServiceTotals {
        var cost: Decimal = 0
        var quantities: [String: Decimal] = [:]

        mutating func add(_ charge: Charge) {
            cost += charge.cost
            if let unit = charge.unit, let quantity = charge.quantity {
                quantities[unit, default: 0] += quantity
            }
        }
    }

    private struct Charge: Decodable {
        enum Category: String { case usage, credit, other }
        enum Key: String, CodingKey {
            case service = "ServiceName", description = "ChargeDescription", category = "ChargeCategory"
            case quantity = "ConsumedQuantity", unit = "ConsumedUnit", cost = "EffectiveCost"
            case periodStart = "BillingPeriodStart", periodEnd = "BillingPeriodEnd"
            case chargeEnd = "ChargePeriodEnd", currency = "BillingCurrency"
        }

        let service: String
        let category: Category
        let quantity: Decimal?
        let unit: String?
        let cost: Decimal
        let periodStart: Date
        let periodEnd: Date
        let chargeEnd: Date
        let currency: String?

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Key.self)
            let categoryName = try fields.decode(String.self, forKey: .category)
            category = Category(rawValue: categoryName.lowercased()) ?? .other
            cost = if category == .other { 0 } else { try Self.number(fields, .cost) }
            let name = try fields.decodeIfPresent(String.self, forKey: .service)
            let description = try fields.decodeIfPresent(String.self, forKey: .description)
            if category == .usage, (name ?? "").isEmpty, (description ?? "").isEmpty { throw Problem.malformed }
            service = (name?.isEmpty == false ? name : description) ?? ""
            quantity = if category == .usage, fields.contains(.quantity), try !fields.decodeNil(forKey: .quantity) {
                try Self.number(fields, .quantity)
            } else { nil }
            unit = try fields.decodeIfPresent(String.self, forKey: .unit)
            periodStart = try fields.decode(Date.self, forKey: .periodStart)
            periodEnd = try fields.decode(Date.self, forKey: .periodEnd)
            chargeEnd = try fields.decode(Date.self, forKey: .chargeEnd)
            guard periodStart < periodEnd else { throw Problem.malformed }
            let code = try fields.decodeIfPresent(String.self, forKey: .currency)
            currency = code?.isEmpty == false ? code?.uppercased() : nil
        }

        private static func number(_ fields: KeyedDecodingContainer<Key>, _ key: Key) throws -> Decimal {
            if let number = try? fields.decode(Decimal.self, forKey: key), !number.isNaN { return number }
            let string = try fields.decode(String.self, forKey: key)
            guard string.range(of: #"^[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?$"#,
                               options: .regularExpression) != nil,
                  let number = Decimal(string: string, locale: Locale(identifier: "en_US_POSIX")),
                  !number.isNaN else { throw Problem.malformed }
            return number
        }
    }
}
