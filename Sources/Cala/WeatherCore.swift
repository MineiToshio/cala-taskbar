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

    var windSymbol: String { self == .celsius ? "km/h" : "mph" }

    func windSpeed(_ kilometersPerHour: Double) -> Double {
        self == .celsius ? kilometersPerHour : kilometersPerHour / 1.609344
    }
}

enum WeatherUVLevel: Int {
    case low, moderate, high, veryHigh, extreme

    init(index: Double) {
        switch index.rounded() {
        case ..<3: self = .low
        case ..<6: self = .moderate
        case ..<8: self = .high
        case ..<11: self = .veryHigh
        default: self = .extreme
        }
    }
}

enum WeatherWindDirection: Int {
    case north, northeast, east, southeast, south, southwest, west, northwest

    init?(degrees: Int?) {
        guard let degrees, (0...360).contains(degrees) else { return nil }
        self.init(rawValue: Int((Double(degrees) / 45).rounded()) % 8)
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

enum WeatherDaylight {
    case day, night, unknown

    init(_ value: Int?) {
        switch value {
        case 1: self = .day
        case 0: self = .night
        default: self = .unknown
        }
    }
}

enum WeatherCondition {
    case clear, mostlyClear, partlyCloudy, cloudy, fog, drizzle, rain, snow, thunderstorm, unknown

    init(code: Int?) {
        switch code {
        case 0: self = .clear
        case 1: self = .mostlyClear
        case 2: self = .partlyCloudy
        case 3: self = .cloudy
        case 45, 48: self = .fog
        case 51, 53, 55, 56, 57: self = .drizzle
        case 61, 63, 65, 66, 67, 80, 81, 82: self = .rain
        case 71, 73, 75, 77, 85, 86: self = .snow
        case 95, 96, 99: self = .thunderstorm
        default: self = .unknown
        }
    }

    func symbol(daylight: WeatherDaylight = .day) -> String {
        switch (self, daylight) {
        case (.clear, .day): "sun.max.fill"
        case (.clear, .night): "moon.stars.fill"
        case (.clear, .unknown), (.unknown, _): "thermometer"
        case (.mostlyClear, .day), (.partlyCloudy, .day): "cloud.sun.fill"
        case (.mostlyClear, .night), (.partlyCloudy, .night): "cloud.moon.fill"
        case (.mostlyClear, .unknown), (.partlyCloudy, .unknown), (.cloudy, _): "cloud.fill"
        case (.fog, _): "cloud.fog.fill"
        case (.drizzle, _): "cloud.drizzle.fill"
        case (.rain, _): "cloud.rain.fill"
        case (.snow, _): "cloud.snow.fill"
        case (.thunderstorm, _): "cloud.bolt.rain.fill"
        }
    }
}

func weatherPercent(_ value: Int?, locale: Locale) -> String {
    guard let value else { return "—" }
    // Some regions, including es_US, use a different percent spacing from Cala’s Spanish interface.
    let percentLocale = locale.language.languageCode?.identifier == "es" ? Locale(identifier: "es") : locale
    return (Double(value) / 100).formatted(.percent.locale(percentLocale).precision(.fractionLength(0)))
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
        let apparentTemperature: Double?
        let code: Int?
        let isDay: Int?
        let uvIndex: Double?
        let humidity: Int?
        let windSpeed: Double?
        let windDirection: Int?
        let cloudCover: Int?

        enum CodingKeys: String, CodingKey {
            case time
            case temperature = "temperature_2m"
            case apparentTemperature = "apparent_temperature"
            case code = "weather_code"
            case isDay = "is_day"
            case uvIndex = "uv_index"
            case humidity = "relative_humidity_2m"
            case windSpeed = "wind_speed_10m"
            case windDirection = "wind_direction_10m"
            case cloudCover = "cloud_cover"
        }

        var condition: WeatherCondition { WeatherCondition(code: code) }
        var daylight: WeatherDaylight { WeatherDaylight(isDay) }
    }

    struct Hour: Identifiable {
        let date: Date
        let temperature: Double?
        let code: Int?
        let isDay: Int?
        let precipitationProbability: Int?

        var id: Date { date }
        var condition: WeatherCondition { WeatherCondition(code: code) }
        var daylight: WeatherDaylight { WeatherDaylight(isDay) }
    }

    struct HourLabel: Identifiable {
        let hour: Hour
        let time: String
        let offset: String?

        var id: Date { hour.id }
        var spokenTime: String { offset.map { "\(time), \($0)" } ?? time }
    }

    struct Day: Identifiable {
        let date: Date
        let minimum: Double?
        let maximum: Double?
        let code: Int?
        let precipitationProbability: Int?

        var id: Date { date }
        var condition: WeatherCondition { WeatherCondition(code: code) }
    }

    private struct Hourly: Decodable {
        let time: [String?]?
        let temperatures: [Double?]?
        let codes: [Int?]?
        let daylight: [Int?]?
        let precipitationProbabilities: [Int?]?

        enum CodingKeys: String, CodingKey {
            case time
            case temperatures = "temperature_2m"
            case codes = "weather_code"
            case daylight = "is_day"
            case precipitationProbabilities = "precipitation_probability"
        }
    }

    private struct Daily: Decodable {
        let time: [String?]?
        let minimum: [Double?]?
        let maximum: [Double?]?
        let codes: [Int?]?
        let precipitationProbabilities: [Int?]?

        enum CodingKeys: String, CodingKey {
            case time
            case minimum = "temperature_2m_min"
            case maximum = "temperature_2m_max"
            case codes = "weather_code"
            case precipitationProbabilities = "precipitation_probability_max"
        }
    }

    let timezone: TimeZone
    let current: Current
    let readingTime: Date
    let hours: [Hour]
    let days: [Day]

    var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timezone
        return calendar
    }

    private enum CodingKeys: String, CodingKey {
        case timezone, current, hourly, daily
        case utcOffset = "utc_offset_seconds"
    }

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
        // ISO times use a single offset for the whole response, even across DST transitions.
        let utcOffset = try response.decode(Int.self, forKey: .utcOffset)
        guard let responseTimezone = TimeZone(secondsFromGMT: utcOffset) else {
            throw DecodingError.dataCorruptedError(forKey: .utcOffset, in: response, debugDescription: "Invalid UTC offset")
        }
        formatter.timeZone = responseTimezone
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm"
        guard let readingTime = formatter.date(from: current.time) else {
            throw DecodingError.dataCorruptedError(forKey: .current, in: response, debugDescription: "Invalid reading time")
        }
        self.readingTime = readingTime

        let hourly = try response.decodeIfPresent(Hourly.self, forKey: .hourly)
        hours = (hourly?.time ?? []).enumerated().compactMap { index, value in
            guard let value, let date = formatter.date(from: value) else { return nil }
            return Hour(date: date, temperature: Self.measurement(hourly?.temperatures, at: index),
                        code: Self.measurement(hourly?.codes, at: index), isDay: Self.measurement(hourly?.daylight, at: index),
                        precipitationProbability: Self.measurement(hourly?.precipitationProbabilities, at: index))
        }

        let daily = try response.decodeIfPresent(Daily.self, forKey: .daily)
        // Daily values are labeled by local calendar date.
        formatter.timeZone = timezone
        formatter.dateFormat = "yyyy-MM-dd"
        days = (daily?.time ?? []).enumerated().compactMap { index, value in
            guard let value, let date = formatter.date(from: value) else { return nil }
            return Day(date: date, minimum: Self.measurement(daily?.minimum, at: index),
                       maximum: Self.measurement(daily?.maximum, at: index), code: Self.measurement(daily?.codes, at: index),
                       precipitationProbability: Self.measurement(daily?.precipitationProbabilities, at: index))
        }
    }

    private static func measurement<T>(_ column: [T?]?, at index: Int) -> T? {
        guard let column, column.indices.contains(index) else { return nil }
        return column[index]
    }

    func days(around now: Date) -> [Day] {
        let today = calendar.startOfDay(for: now)
        return Array(days.lazy.filter { $0.date >= today }.prefix(7))
    }

    func upcomingHours(from now: Date) -> ArraySlice<Hour> {
        hours.drop(while: { $0.date < now }).prefix(6)
    }

    func dateLabel(_ date: Date, template: String, locale: Locale) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timezone
        formatter.setLocalizedDateFormatFromTemplate(template)
        return formatter.string(from: date)
    }

    func hourLabels(from now: Date, locale: Locale) -> [HourLabel] {
        // A clock time can occur at two different UTC instants when clocks move back.
        func localTime(_ date: Date) -> Date {
            date.addingTimeInterval(TimeInterval(timezone.secondsFromGMT(for: date)))
        }
        let times = Dictionary(grouping: hours, by: { localTime($0.date) })
        let offsetFormatter = DateFormatter()
        offsetFormatter.locale = locale
        offsetFormatter.timeZone = timezone
        offsetFormatter.dateFormat = "O"
        return upcomingHours(from: now).map { hour in
            let template = calendar.component(.minute, from: hour.date) == 0 ? "j" : "jmm"
            let repeated = times[localTime(hour.date)]?.contains { $0.date != hour.date } == true
            return HourLabel(hour: hour, time: dateLabel(hour.date, template: template, locale: locale),
                             offset: repeated ? offsetFormatter.string(from: hour.date) : nil)
        }
    }
}

enum WeatherAPI {
    static func forecastURL(for place: WeatherPlace) -> URL? {
        guard let rounded = WeatherPlace(name: place.name, latitude: place.latitude, longitude: place.longitude) else { return nil }
        return url(host: "api.open-meteo.com", path: "/v1/forecast", parameters: [
            ("latitude", String(rounded.latitude)), ("longitude", String(rounded.longitude)),
            ("current", "temperature_2m,apparent_temperature,weather_code,is_day,uv_index,relative_humidity_2m,wind_speed_10m,wind_direction_10m,cloud_cover"),
            ("hourly", "temperature_2m,weather_code,is_day,precipitation_probability"),
            ("daily", "weather_code,temperature_2m_min,temperature_2m_max,precipitation_probability_max"),
            ("forecast_days", "8"), ("timezone", "auto"), ("temperature_unit", "celsius"), ("wind_speed_unit", "kmh"),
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
