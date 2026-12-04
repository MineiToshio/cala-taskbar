import Foundation

enum WeatherLocationMode: String, Codable {
    case automatic, manual
}

struct WeatherLocationPolicy {
    enum Authorization { case unknown, waiting, authorized, denied }

    private static let retryMinutes = [5, 10, 20, 45]
    private var retryIndex = 0
    private var nextCheck = Date.distantPast
    private(set) var authorization: Authorization = .unknown
    var forecast = WeatherRefreshPolicy()

    func forecastPlace(mode: WeatherLocationMode, manual: WeatherPlace?, device: WeatherPlace?) -> WeatherPlace? {
        mode == .automatic && authorization == .authorized ? device ?? manual : manual
    }

    func shouldCheckLocation(mode: WeatherLocationMode, at now: Date, visible: Bool, forced: Bool = false) -> Bool {
        guard mode == .automatic else { return false }
        return forced || (visible && now >= nextCheck && authorization != .denied && authorization != .waiting)
    }

    @discardableResult
    mutating func updateAuthorization(_ status: Authorization) -> Bool {
        guard status != authorization else { return false }
        authorization = status
        resetLocationSchedule()
        return true
    }

    mutating func recordLocationSuccess(at now: Date) {
        retryIndex = 0
        nextCheck = now.addingTimeInterval(45 * 60)
    }

    mutating func recordLocationFailure(at now: Date) {
        nextCheck = now.addingTimeInterval(TimeInterval(Self.retryMinutes[retryIndex] * 60))
        retryIndex = min(retryIndex + 1, Self.retryMinutes.count - 1)
    }

    mutating func resetForWake() {
        forecast.reset()
        resetLocationSchedule()
    }

    mutating func resetLocation() {
        authorization = .unknown
        resetLocationSchedule()
    }

    private mutating func resetLocationSchedule() {
        retryIndex = 0
        nextCheck = .distantPast
    }
}

enum WeatherUnit: String, Codable {
    case celsius, fahrenheit

    var symbol: String { self == .celsius ? "°C" : "°F" }

    func convert(_ celsius: Double) -> Double {
        self == .celsius ? celsius : celsius * 9 / 5 + 32
    }

    func temperature(_ celsius: Double?, locale: Locale, separator: String = "") -> String {
        guard let celsius else { return "—" }
        let value = convert(celsius).rounded()
        let number = (value == 0 ? 0 : value).formatted(.number.locale(locale).precision(.fractionLength(0)))
        return number + separator + symbol
    }
}

struct WeatherRefreshPolicy {
    private(set) var nextRefresh = Date.distantPast
    private(set) var retryDelay: TimeInterval = 0
    private var lastFailure: Date?

    func isDue(at now: Date, openingPanel: Bool = false) -> Bool {
        if now >= nextRefresh { return true }
        guard openingPanel, let lastFailure else { return false }
        return now.timeIntervalSince(lastFailure) >= 60
    }

    mutating func recordSuccess(at now: Date) {
        retryDelay = 0
        lastFailure = nil
        nextRefresh = now.addingTimeInterval(45 * 60)
    }

    mutating func recordFailure(at now: Date) {
        retryDelay = min(max(2 * 60, retryDelay * 2), 60 * 60)
        lastFailure = now
        nextRefresh = now.addingTimeInterval(retryDelay)
    }

    mutating func updateLocation(from previous: WeatherPlace?, to selected: WeatherPlace?) -> Bool {
        guard previous != selected, previous?.hasSameCoordinates(as: selected) != true else { return false }
        reset()
        return true
    }

    mutating func reset() { self = Self() }
}

enum WeatherCondition {
    case clear, partlyCloudy, cloudy, fog, drizzle, rain, snow, thunderstorm, unknown

    init(code: Int?) {
        switch code {
        case 0: self = .clear
        case 1, 2: self = .partlyCloudy
        case 3: self = .cloudy
        case 45, 48: self = .fog
        case 51, 53, 55, 56, 57: self = .drizzle
        case 61, 63, 65, 66, 67, 80, 81, 82: self = .rain
        case 71, 73, 75, 77, 85, 86: self = .snow
        case 95, 96, 99: self = .thunderstorm
        default: self = .unknown
        }
    }

    func symbol(isDay: Bool = true) -> String {
        switch self {
        case .clear: isDay ? "sun.max.fill" : "moon.stars.fill"
        case .partlyCloudy: isDay ? "cloud.sun.fill" : "cloud.moon.fill"
        case .cloudy: "cloud.fill"
        case .fog: "cloud.fog.fill"
        case .drizzle: "cloud.drizzle.fill"
        case .rain: "cloud.rain.fill"
        case .snow: "cloud.snow.fill"
        case .thunderstorm: "cloud.bolt.rain.fill"
        case .unknown: "thermometer"
        }
    }
}

struct WeatherPlace: Codable, Equatable {
    let name: String
    let latitude: Double
    let longitude: Double

    private enum CodingKeys: String, CodingKey { case name, latitude, longitude }

    init?(name: String, latitude: Double, longitude: Double) {
        guard (-90...90).contains(latitude), (-180...180).contains(longitude) else { return nil }
        self.name = name
        self.latitude = (latitude * 100).rounded() / 100
        self.longitude = (longitude * 100).rounded() / 100
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let name = try values.decode(String.self, forKey: .name)
        let latitude = try values.decode(Double.self, forKey: .latitude)
        let longitude = try values.decode(Double.self, forKey: .longitude)
        guard let place = Self(name: name, latitude: latitude, longitude: longitude) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid weather coordinates"))
        }
        self = place
    }

    func hasSameCoordinates(as other: WeatherPlace?) -> Bool {
        latitude == other?.latitude && longitude == other?.longitude
    }

    // A fix can cross a rounding boundary while the Mac is stationary. Keep the last cell in that case.
    func stabilized(against previous: WeatherPlace?) -> WeatherPlace {
        guard let previous else { return self }
        let latitudeSteps = Int((abs(latitude - previous.latitude) * 100).rounded())
        let longitudeSteps = Int((abs(longitude - previous.longitude) * 100).rounded())
        return latitudeSteps <= 1 && min(longitudeSteps, 36_000 - longitudeSteps) <= 1 ? previous : self
    }
}

struct WeatherGeocoding: Decodable {
    struct City: Decodable, Identifiable {
        let id: Int
        let name: String
        let admin1: String?
        let admin2: String?
        let country: String?
        let latitude: Double
        let longitude: Double

        var region: String {
            let area = [admin1, admin2].compactMap { $0 }.first { $0 != name && $0 != country }
            return [area, country].compactMap { $0 }.joined(separator: ", ")
        }

        var place: WeatherPlace? { WeatherPlace(name: name, latitude: latitude, longitude: longitude) }
    }

    let results: [City]?
}

struct WeatherForecast: Decodable {
    struct Current: Decodable {
        let time: String
        let temperature: Double?
        let code: Int?
        let isDay: Int?

        enum CodingKeys: String, CodingKey {
            case time
            case temperature = "temperature_2m"
            case code = "weather_code"
            case isDay = "is_day"
        }

        var condition: WeatherCondition { WeatherCondition(code: code) }
    }

    struct Day: Identifiable {
        let date: Date
        let minimum: Double?
        let maximum: Double?
        let code: Int?

        var id: Date { date }
        var condition: WeatherCondition { WeatherCondition(code: code) }
    }

    private struct Daily: Decodable {
        let time: [String]
        let minimum: [Double?]
        let maximum: [Double?]
        let codes: [Int?]

        enum CodingKeys: String, CodingKey {
            case time
            case minimum = "temperature_2m_min"
            case maximum = "temperature_2m_max"
            case codes = "weather_code"
        }
    }

    let timezone: TimeZone
    let current: Current
    let readingTime: Date
    let days: [Day]

    var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timezone
        return calendar
    }

    private enum CodingKeys: String, CodingKey { case timezone, current, daily }

    init(from decoder: Decoder) throws {
        let response = try decoder.container(keyedBy: CodingKeys.self)
        let zone = try response.decode(String.self, forKey: .timezone)
        guard let timezone = TimeZone(identifier: zone) else {
            throw DecodingError.dataCorruptedError(forKey: .timezone, in: response, debugDescription: "Invalid timezone")
        }
        self.timezone = timezone
        current = try response.decode(Current.self, forKey: .current)

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timezone
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm"
        guard let readingTime = formatter.date(from: current.time) else {
            throw DecodingError.dataCorruptedError(forKey: .current, in: response, debugDescription: "Invalid reading time")
        }
        self.readingTime = readingTime

        let daily = try response.decode(Daily.self, forKey: .daily)
        guard daily.time.count == daily.minimum.count, daily.time.count == daily.maximum.count,
              daily.time.count == daily.codes.count else {
            throw DecodingError.dataCorruptedError(forKey: .daily, in: response, debugDescription: "Mismatched daily columns")
        }
        formatter.dateFormat = "yyyy-MM-dd"
        days = try daily.time.enumerated().map { index, value in
            guard let date = formatter.date(from: value) else {
                throw DecodingError.dataCorruptedError(forKey: .daily, in: response, debugDescription: "Invalid forecast date")
            }
            return Day(date: date, minimum: daily.minimum[index], maximum: daily.maximum[index], code: daily.codes[index])
        }
    }

    func days(around now: Date) -> [Day] {
        let today = calendar.startOfDay(for: now)
        guard let yesterday = calendar.date(byAdding: .day, value: -1, to: today),
              let end = calendar.date(byAdding: .day, value: 6, to: today) else { return [] }
        return days.filter { $0.date >= yesterday && $0.date < end }
    }
}

enum WeatherAPI {
    static func forecastURL(for place: WeatherPlace) -> URL? {
        guard let rounded = WeatherPlace(name: place.name, latitude: place.latitude, longitude: place.longitude) else { return nil }
        return url(host: "api.open-meteo.com", path: "/v1/forecast", parameters: [
            ("latitude", String(rounded.latitude)), ("longitude", String(rounded.longitude)),
            ("current", "temperature_2m,weather_code,is_day"),
            ("daily", "weather_code,temperature_2m_min,temperature_2m_max"),
            ("past_days", "1"), ("forecast_days", "6"), ("timezone", "auto"), ("temperature_unit", "celsius"),
        ])
    }

    static func geocodingURL(query: String, language: String) -> URL? {
        url(host: "geocoding-api.open-meteo.com", path: "/v1/search", parameters: [
            ("name", query), ("count", "10"), ("language", language),
        ])
    }

    private static func url(host: String, path: String, parameters: [(String, String)]) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = path
        components.queryItems = parameters.map { URLQueryItem(name: $0.0, value: $0.1) }
        return components.url
    }
}
