import Foundation

// Config decoding is exercised without initializing the app's ConfigStore.
func log(_ message: String) { print(message) }

func expect(_ name: String, _ success: Bool) {
    guard success else { fatalError("FAIL \(name)") }
    print("PASS \(name)")
}

let symbols: [([Int], String, String)] = [
    ([0], "sun.max.fill", "moon.stars.fill"),
    ([1, 2], "cloud.sun.fill", "cloud.moon.fill"),
    ([3], "cloud.fill", "cloud.fill"),
    ([45, 48], "cloud.fog.fill", "cloud.fog.fill"),
    ([51, 53, 55, 56, 57], "cloud.drizzle.fill", "cloud.drizzle.fill"),
    ([61, 63, 65, 66, 67, 80, 81, 82], "cloud.rain.fill", "cloud.rain.fill"),
    ([71, 73, 75, 77, 85, 86], "cloud.snow.fill", "cloud.snow.fill"),
    ([95, 96, 99], "cloud.bolt.rain.fill", "cloud.bolt.rain.fill"),
]
for (codes, day, night) in symbols {
    expect("WMO \(codes) maps to \(day) / \(night)", codes.allSatisfy {
        let condition = WeatherCondition(code: $0)
        return condition.symbol() == day && condition.symbol(daylight: .night) == night
    })
}
expect("Unknown or missing codes have a neutral symbol",
       WeatherCondition(code: 100).symbol() == "thermometer" && WeatherCondition(code: nil).symbol() == "thermometer")

let english = Locale(identifier: "en")
expect("Temperatures convert locally from Celsius",
       WeatherUnit.celsius.convert(12.5) == 12.5 && WeatherUnit.fahrenheit.convert(0) == 32 &&
       WeatherUnit.fahrenheit.convert(-40) == -40 && WeatherUnit.fahrenheit.convert(100) == 212)
expect("Conversion precedes display rounding and units appear in the label",
       WeatherUnit.celsius.temperature(-0.1, locale: english) == "0°C" &&
       WeatherUnit.fahrenheit.temperature(10.5, locale: english) == "51°F" &&
       WeatherUnit.celsius.temperature(nil, locale: english) == "—")
expect("Wind uses km/h with Celsius and converts to mph with Fahrenheit",
       WeatherUnit.celsius.windSymbol == "km/h" && WeatherUnit.celsius.windSpeed(13.4) == 13.4 &&
       WeatherUnit.fahrenheit.windSymbol == "mph" && abs(WeatherUnit.fahrenheit.windSpeed(16.09344) - 10) < 0.0001)
expect("Wind direction uses eight compass sectors and wraps north",
       WeatherWindDirection(degrees: 0) == .north && WeatherWindDirection(degrees: 359) == .north &&
       WeatherWindDirection(degrees: 360) == .north && WeatherWindDirection(degrees: 23) == .northeast &&
       WeatherWindDirection(degrees: 225) == .southwest && WeatherWindDirection(degrees: nil) == nil &&
       WeatherWindDirection(degrees: 361) == nil)

let uvLevels: [WeatherUVLevel] = [.low, .low, .low, .moderate, .moderate, .moderate, .high, .high,
                                 .veryHigh, .veryHigh, .veryHigh, .extreme, .extreme]
expect("Rounded UV readings use the five WHO bands at their boundaries",
       uvLevels.enumerated().allSatisfy { WeatherUVLevel(index: Double($0.offset)) == $0.element } &&
       WeatherUVLevel(index: 2.49) == .low && WeatherUVLevel(index: 2.5) == .moderate &&
       WeatherUVLevel(index: 10.5) == .extreme)

func data(at path: String) throws -> Data { try Data(contentsOf: URL(fileURLWithPath: path)) }

let forecastData = try data(at: "Checks/Weather/open-meteo.json")
let forecast = try JSONDecoder().decode(WeatherForecast.self, from: forecastData)
let days = forecast.days(around: forecast.readingTime)
let iso = ISO8601DateFormatter()
expect("Current reading uses the city’s timezone across the DST change and UTC midnight",
       forecast.timezone.identifier == "America/New_York" &&
       forecast.readingTime == iso.date(from: "2026-11-02T03:15:00Z") &&
       forecast.current.temperature == 10.5 && forecast.current.isDay == 0 &&
       forecast.current.condition.symbol(daylight: forecast.current.daylight) == "cloud.moon.fill" && days.first?.condition == .rain)
expect("Current conditions include feels-like temperature, UV, humidity, wind and cloud cover",
       forecast.current.apparentTemperature == 8.4 && forecast.current.uvIndex == 0 && forecast.current.humidity == 82 &&
       forecast.current.windSpeed == 13.4 && forecast.current.windDirection == 225 && forecast.current.cloudCover == 45)
expect("Daily forecast starts today and includes six more days and peak precipitation probability",
       days.count == 7 && days.first?.date == iso.date(from: "2026-11-01T04:00:00Z") &&
       days.first?.minimum == 7.3 && days.first?.maximum == 16.2 && days.first?.precipitationProbability == 90 &&
       days[1].date == iso.date(from: "2026-11-02T05:00:00Z") &&
       days.last?.date == iso.date(from: "2026-11-07T05:00:00Z"))
expect("Missing daily values decode without discarding other days",
       days.last?.minimum == nil && days.last?.maximum == nil && days.last?.condition == .unknown &&
       days.last?.precipitationProbability == nil)
let afterMidnight = forecast.days(around: iso.date(from: "2026-11-02T05:00:00Z")!)
expect("Eight cached days keep seven visible when the city rolls over to the next day",
       forecast.days.count == 8 && afterMidnight.count == 7 && afterMidnight.first?.date == days[1].date &&
       afterMidnight.last?.date == iso.date(from: "2026-11-08T05:00:00Z"))

let hours = Array(forecast.upcomingHours(from: forecast.readingTime))
expect("Hourly forecast slices six future slots across local midnight and parses each new field",
       hours.count == 6 && hours.first?.date == iso.date(from: "2026-11-02T04:00:00Z") &&
       hours.first?.temperature == 10.2 && hours.first?.condition == .mostlyClear && hours.first?.isDay == 0 &&
       hours.first?.precipitationProbability == 0 && hours.last?.date == iso.date(from: "2026-11-02T09:00:00Z"))
expect("Hourly timestamps use the fixed offset from Open-Meteo during the fall clock change",
       forecast.hours.first?.date == iso.date(from: "2026-11-01T05:00:00Z") &&
       forecast.hours[1].date == iso.date(from: "2026-11-01T06:00:00Z"))
let repeatedHours = forecast.hourLabels(from: forecast.hours[0].date, locale: Locale(identifier: "en_US"))
expect("Repeated local hours have distinct offsets and spoken labels while other hours stay short",
       repeatedHours[0].id != repeatedHours[1].id && repeatedHours[0].time == repeatedHours[1].time &&
       repeatedHours[0].offset == "GMT-4" && repeatedHours[1].offset == "GMT-5" &&
       repeatedHours[0].spokenTime == "\(repeatedHours[0].time), GMT-4" &&
       repeatedHours[1].spokenTime == "\(repeatedHours[1].time), GMT-5" &&
       repeatedHours.dropFirst(2).allSatisfy { $0.offset == nil && $0.spokenTime == $0.time })
expect("The second repeated hour keeps its offset after the first hour passes",
       forecast.hourLabels(from: forecast.hours[1].date, locale: english).first?.offset == "GMT-5")
let wednesday = iso.date(from: "2026-11-04T05:00:00Z")!
let spanish = Locale(identifier: "es_ES")
expect("Weekdays can be abbreviated visually while retaining their localized full names",
       forecast.dateLabel(wednesday, template: "EEEE", locale: english) == "Wednesday" &&
       forecast.dateLabel(wednesday, template: "EEE", locale: english) == "Wed" &&
       forecast.dateLabel(wednesday, template: "EEEE", locale: spanish) == "miércoles" &&
       forecast.dateLabel(wednesday, template: "EEE", locale: spanish) == "mié")
expect("Precipitation percentages respect locale spacing and preserve zero and unavailable values",
       weatherPercent(95, locale: english) == "95%" && weatherPercent(95, locale: spanish) == "95\u{00A0}%" &&
       weatherPercent(95, locale: Locale(identifier: "es_US")) == "95\u{00A0}%" &&
       weatherPercent(0, locale: english) == "0%" && weatherPercent(nil, locale: spanish) == "—")
let finalHour = iso.date(from: "2026-11-02T12:00:00Z")!
expect("Hourly slicing includes an exact hour, handles a short forecast, and expires past the end",
       forecast.upcomingHours(from: hours[0].date).first?.id == hours[0].id &&
       forecast.upcomingHours(from: finalHour).count == 1 &&
       forecast.upcomingHours(from: finalHour.addingTimeInterval(1)).isEmpty)

let partial = try JSONDecoder().decode(WeatherForecast.self, from: data(at: "Checks/Weather/open-meteo-null-current.json"))
expect("Null current readings keep the timestamp and all seven days",
       partial.current.temperature == nil && partial.current.code == nil && partial.current.isDay == nil &&
       partial.current.apparentTemperature == nil && partial.current.uvIndex == nil && partial.current.humidity == nil &&
       partial.current.windSpeed == nil && partial.current.windDirection == nil && partial.current.cloudCover == nil &&
       partial.current.condition == .unknown && partial.readingTime == forecast.readingTime && partial.days.count == 7)
expect("Null hourly readings keep the hour and represent unavailable values",
       partial.hours.count == 1 && partial.hours.first?.temperature == nil && partial.hours.first?.condition == .unknown &&
       partial.hours.first?.precipitationProbability == nil && partial.hours.first?.isDay == nil)

func withForecastChanges(_ change: (inout [String: Any]) -> Void) throws -> WeatherForecast {
    var response = try JSONSerialization.jsonObject(with: forecastData) as! [String: Any]
    change(&response)
    return try JSONDecoder().decode(WeatherForecast.self, from: JSONSerialization.data(withJSONObject: response))
}

let missingHourly = try withForecastChanges { $0.removeValue(forKey: "hourly") }
expect("An absent hourly block keeps the current reading and all eight daily rows",
       missingHourly.hours.isEmpty && missingHourly.current.temperature == 10.5 && missingHourly.days.count == 8)
let missingDaily = try withForecastChanges { $0.removeValue(forKey: "daily") }
expect("An absent daily block keeps the current reading and hourly rows",
       missingDaily.days.isEmpty && missingDaily.current.temperature == 10.5 && missingDaily.hours.count == forecast.hours.count)

let missingColumns = try withForecastChanges { response in
    var hourly = response["hourly"] as! [String: Any]
    hourly.removeValue(forKey: "precipitation_probability")
    response["hourly"] = hourly
    var daily = response["daily"] as! [String: Any]
    daily.removeValue(forKey: "temperature_2m_min")
    response["daily"] = daily
}
expect("Absent measurement columns keep valid rows and the remaining measurements",
       missingColumns.current.temperature == 10.5 && missingColumns.hours.count == forecast.hours.count &&
       missingColumns.hours.first?.temperature == 13 && missingColumns.hours.allSatisfy { $0.precipitationProbability == nil } &&
       missingColumns.days.count == 8 && missingColumns.days.first?.maximum == 16.2 &&
       missingColumns.days.allSatisfy { $0.minimum == nil })

let unevenColumns = try withForecastChanges { response in
    var hourly = response["hourly"] as! [String: Any]
    hourly["time"] = ["2026-11-01T00:00", "invalid", "2026-11-01T21:00"]
    hourly["precipitation_probability"] = [90, 80]
    response["hourly"] = hourly
    var daily = response["daily"] as! [String: Any]
    daily["time"] = ["2026-11-01", NSNull(), "2026-11-03"] as [Any]
    response["daily"] = daily
}
expect("Short columns and invalid dates preserve valid rows without shifting their measurements",
       unevenColumns.hours.count == 2 && unevenColumns.hours.last?.temperature == 11.1 &&
       unevenColumns.hours.last?.precipitationProbability == nil && unevenColumns.days.count == 2 &&
       unevenColumns.days.last?.maximum == 18.1)

let missingDaylight = try withForecastChanges { response in
    var current = response["current"] as! [String: Any]
    current.removeValue(forKey: "is_day")
    response["current"] = current
    var hourly = response["hourly"] as! [String: Any]
    hourly.removeValue(forKey: "is_day")
    response["hourly"] = hourly
}
let unknownHour = missingDaylight.upcomingHours(from: forecast.readingTime).first!
expect("A missing daylight flag uses a neutral icon for both the current reading and hourly forecasts",
       missingDaylight.current.daylight == .unknown &&
       missingDaylight.current.condition.symbol(daylight: missingDaylight.current.daylight) == "cloud.fill" &&
       unknownHour.daylight == .unknown && unknownHour.condition.symbol(daylight: unknownHour.daylight) == "cloud.fill" &&
       WeatherCondition.clear.symbol(daylight: WeatherDaylight(nil)) == "thermometer")

let now = forecast.readingTime
func after(_ seconds: TimeInterval) -> Date { now.addingTimeInterval(seconds) }
var refresh = WeatherRefreshPolicy()
expect("Weather starts due", refresh.isDue(at: now))
refresh.recordFailure(at: now)
expect("The first background retry is after two minutes",
       refresh.retryDelay == 120 && !refresh.isDue(at: after(119)) && refresh.isDue(at: after(120)))
expect("Reopening the forecast can retry after one minute",
       !refresh.isDue(at: after(59), openingPanel: true) &&
       refresh.isDue(at: after(60), openingPanel: true) && !refresh.isDue(at: after(60)))

refresh.recordFailure(at: after(120))
expect("A second failure doubles the delay and starts a fresh quiet period",
       refresh.retryDelay == 240 && refresh.nextRefresh == after(360) &&
       !refresh.isDue(at: after(179), openingPanel: true))
for _ in 0..<6 { refresh.recordFailure(at: refresh.nextRefresh) }
expect("Repeated failures cap the delay at one hour", refresh.retryDelay == 3600)

let wake = refresh.nextRefresh.addingTimeInterval(-1800)
refresh.reset()
expect("Resetting the forecast clears the backoff and makes the next visible refresh due immediately",
       refresh.retryDelay == 0 && refresh.isDue(at: wake))
refresh.recordFailure(at: wake)
expect("The first failure after waking retries in two minutes", refresh.retryDelay == 120)

let recovered = wake.addingTimeInterval(120)
refresh.recordSuccess(at: recovered)
expect("Success returns to the 45-minute schedule and closes the early retry",
       refresh.retryDelay == 0 && !refresh.isDue(at: recovered.addingTimeInterval(60), openingPanel: true) &&
       !refresh.isDue(at: recovered.addingTimeInterval(2699)) && refresh.isDue(at: recovered.addingTimeInterval(2700)))
refresh.recordFailure(at: recovered.addingTimeInterval(2700))
expect("A failure after a success starts the backoff at two minutes again", refresh.retryDelay == 120)

let place = WeatherPlace(name: "Lima", latitude: -12.0464, longitude: -77.0428)!
let devicePlace = WeatherPlace(name: "", latitude: -12.1234, longitude: -77.0098)!
let decoder = JSONDecoder()
func decodeConfig(_ json: String) throws -> Config { try decoder.decode(Config.self, from: Data(json.utf8)) }
let emptyConfig = try decodeConfig("{}")
expect("New and empty settings default to this Mac’s location",
       Config().weatherLocationMode == .automatic && emptyConfig.weatherLocationMode == .automatic)
let savedCity = "\"weatherCity\": {\"name\": \"Lima\", \"latitude\": -12.05, \"longitude\": -77.04}"
let legacyManual = try decodeConfig("{\(savedCity)}")
expect("An existing manual city stays selected on upgrade",
       legacyManual.weatherLocationMode == .manual && legacyManual.weatherCity == place)
let legacyAutomatic = try decodeConfig("""
    {\(savedCity), "weatherDevicePlace": {"name": "", "latitude": -12.12, "longitude": -77.01}}
    """)
expect("Previous device-location opt-in stays automatic and retains the manual fallback",
       legacyAutomatic.weatherLocationMode == .automatic && legacyAutomatic.weatherCity == place &&
       legacyAutomatic.weatherDevicePlace == devicePlace)
let explicitAutomatic = try decodeConfig("{\(savedCity), \"weatherLocationMode\": \"automatic\"}")
let reloadedAutomatic = try decoder.decode(Config.self, from: JSONEncoder().encode(explicitAutomatic))
expect("Explicit automatic mode survives a reload with a saved city and no device fix",
       reloadedAutomatic.weatherLocationMode == .automatic && reloadedAutomatic.weatherCity == place)

var location = WeatherLocationPolicy()
location.updateAuthorization(.authorized)
func automaticPlace(_ policy: WeatherLocationPolicy, manual: WeatherPlace? = place) -> WeatherPlace? {
    policy.forecastPlace(mode: .automatic, manual: manual, device: devicePlace)
}
func locationDue(_ policy: WeatherLocationPolicy, at time: Date, visible: Bool = true, forced: Bool = false) -> Bool {
    policy.shouldCheckLocation(mode: .automatic, at: time, visible: visible, forced: forced)
}
expect("Automatic forecasts use the device place when available",
       automaticPlace(location) == devicePlace)
expect("The initial automatic location check waits for visibility",
       locationDue(location, at: now) && !locationDue(location, at: now, visible: false))
expect("Automatic forecasts use the manual city before the first device fix",
       location.forecastPlace(mode: .automatic, manual: place, device: nil) == place)
expect("Manual forecasts use the chosen city even if the device place is available",
       location.forecastPlace(mode: .manual, manual: place, device: devicePlace) == place)

location.recordLocationSuccess(at: now)
location.recordLocationFailure(at: after(2700))
expect("A transient location error keeps the last device fix with or without a manual city",
       automaticPlace(location) == devicePlace && automaticPlace(location, manual: nil) == devicePlace)
location.recordLocationFailure(at: after(3000))
expect("A timeout keeps the last device fix while the request manager is replaced",
       !location.updateAuthorization(.authorized) && automaticPlace(location) == devicePlace &&
       !locationDue(location, at: after(3599)) && locationDue(location, at: after(3600)))
location.updateAuthorization(.denied)
expect("Denied location uses the manual city and blocks the cached device coordinates and periodic requests",
       automaticPlace(location) == place && automaticPlace(location, manual: nil) == nil &&
       !locationDue(location, at: after(7200)))
location.updateAuthorization(.waiting)
expect("Waiting for permission prevents periodic requests",
       !locationDue(location, at: after(7200)))
location.updateAuthorization(.authorized)
expect("An authorization change makes location due and resets the first retry to five minutes",
       locationDue(location, at: now))
location.recordLocationFailure(at: now)
expect("The first failure after authorization changes waits five minutes",
       !locationDue(location, at: after(299)) && locationDue(location, at: after(300)))

location.recordLocationSuccess(at: now)
expect("Automatic checks run on the 45-minute schedule only when visible",
       !locationDue(location, at: after(2699)) && locationDue(location, at: after(2700)) &&
       !locationDue(location, at: after(7200), visible: false))
var attempt = after(2700)
for minutes in [5, 10, 20, 45, 45] {
    location.recordLocationFailure(at: attempt)
    attempt = attempt.addingTimeInterval(TimeInterval(minutes * 60))
    expect("Location failure backs off for \(minutes) minutes and waits until visible",
           !locationDue(location, at: attempt.addingTimeInterval(-1)) && locationDue(location, at: attempt) &&
           !locationDue(location, at: attempt, visible: false))
}
location.recordLocationSuccess(at: attempt)
location.recordLocationFailure(at: attempt.addingTimeInterval(2700))
expect("Location success resets backoff to five minutes",
       !locationDue(location, at: attempt.addingTimeInterval(2999)) &&
       locationDue(location, at: attempt.addingTimeInterval(3000)))
location.recordLocationFailure(at: attempt.addingTimeInterval(3000))
location.forecast.recordFailure(at: attempt)
location.resetForWake()
expect("Wake resets the forecast backoff in automatic mode and forces a location check even while hidden",
       automaticPlace(location) == devicePlace && location.forecast.isDue(at: attempt) &&
       location.forecast.retryDelay == 0 && locationDue(location, at: attempt, visible: false, forced: true) &&
       !location.shouldCheckLocation(mode: .manual, at: attempt, visible: true, forced: true))
location.recordLocationFailure(at: attempt)
expect("The first location failure after wake waits five minutes",
       !locationDue(location, at: attempt.addingTimeInterval(299)) && locationDue(location, at: attempt.addingTimeInterval(300)))

expect("Selecting a new forecast location resets its schedule",
       refresh.updateLocation(from: nil, to: place) && refresh.isDue(at: now) && refresh.retryDelay == 0)
refresh.recordSuccess(at: now)
let previous = (location: place, unit: WeatherUnit.celsius)
let updated = (location: previous.location, unit: WeatherUnit.fahrenheit)
expect("Switching temperature units updates the label without scheduling another fetch",
       !refresh.updateLocation(from: previous.location, to: updated.location) &&
       refresh.nextRefresh == after(2700) && !refresh.isDue(at: after(60), openingPanel: true) &&
       previous.unit.temperature(12, locale: english, separator: " ") == "12 °C" &&
       updated.unit.temperature(12, locale: english, separator: " ") == "54 °F")
let sameArea = WeatherPlace(name: "", latitude: -12.0512, longitude: -77.0381)!
expect("A new name and a fix at the same rounded coordinates preserve the forecast schedule",
       !refresh.updateLocation(from: place, to: sameArea) && refresh.nextRefresh == after(2700))
let adjacentCell = WeatherPlace(name: "", latitude: -12.06, longitude: -77.03)!
expect("An adjacent rounded fix keeps the last place and its forecast schedule",
       adjacentCell.stabilized(against: place) == place &&
       !refresh.updateLocation(from: place, to: adjacentCell.stabilized(against: place)) && refresh.nextRefresh == after(2700))
expect("Travel to different rounded coordinates makes the forecast due",
       refresh.updateLocation(from: sameArea, to: devicePlace.stabilized(against: sameArea)) && refresh.isDue(at: now))

let decodedPlace = try decoder.decode(WeatherPlace.self, from: Data("""
    {"name": "Lima", "latitude": -12.0464, "longitude": -77.0428}
    """.utf8))
let invalidPlace = try? decoder.decode(WeatherPlace.self, from: Data("""
    {"name": "", "latitude": 91, "longitude": -77.0428}
    """.utf8))
expect("Decoded coordinates are rounded and out-of-range coordinates are rejected", decodedPlace == place && invalidPlace == nil)

let deviceQuery = URLComponents(url: WeatherAPI.forecastURL(for: devicePlace)!, resolvingAgainstBaseURL: false)?.queryItems ?? []
expect("Device coordinates are rounded before reverse geocoding and in the forecast request",
       devicePlace.latitude == -12.12 && devicePlace.longitude == -77.01 &&
       deviceQuery.contains(URLQueryItem(name: "latitude", value: "-12.12")) &&
       deviceQuery.contains(URLQueryItem(name: "longitude", value: "-77.01")))

let query = URLComponents(url: WeatherAPI.forecastURL(for: place)!, resolvingAgainstBaseURL: false)?.queryItems ?? []
expect("Forecast requests two-decimal coordinates, eight days from today and a local timezone",
       query.contains(URLQueryItem(name: "latitude", value: "-12.05")) &&
       query.contains(URLQueryItem(name: "longitude", value: "-77.04")) &&
       !query.contains { $0.name == "past_days" } &&
       query.contains(URLQueryItem(name: "forecast_days", value: "8")) &&
       query.contains(URLQueryItem(name: "timezone", value: "auto")) &&
       query.contains(URLQueryItem(name: "temperature_unit", value: "celsius")) &&
       query.contains(URLQueryItem(name: "wind_speed_unit", value: "kmh")))
func fields(_ name: String) -> Set<String> {
    Set(query.first { $0.name == name }?.value?.components(separatedBy: ",") ?? [])
}
expect("Forecast requests the current weather and detail fields",
       fields("current") == ["temperature_2m", "apparent_temperature", "weather_code", "is_day", "uv_index",
                             "relative_humidity_2m", "wind_speed_10m", "wind_direction_10m", "cloud_cover"])
expect("Forecast requests hourly conditions and daily highs, lows and precipitation probabilities",
       fields("hourly") == ["temperature_2m", "weather_code", "is_day", "precipitation_probability"] &&
       fields("daily") == ["weather_code", "temperature_2m_min", "temperature_2m_max", "precipitation_probability_max"])
let search = URLComponents(url: WeatherAPI.geocodingURL(query: "León & Oeste", language: "es")!,
                           resolvingAgainstBaseURL: false)?.queryItems ?? []
expect("City search preserves its text and language as separate query parameters",
       search.contains(URLQueryItem(name: "name", value: "León & Oeste")) &&
       search.contains(URLQueryItem(name: "language", value: "es")))
let noCities = try JSONDecoder().decode(WeatherGeocoding.self, from: Data("{}".utf8))
expect("A geocoding response with no results decodes", noCities.results == nil)

if CommandLine.arguments.count == 3 {
    let liveForecast = try JSONDecoder().decode(WeatherForecast.self, from: data(at: CommandLine.arguments[1]))
    let liveDays = liveForecast.days(around: liveForecast.readingTime)
    expect("Live Open-Meteo forecast · \(liveDays.count) days · \(liveForecast.timezone.identifier)",
           liveDays.count == 7 && liveForecast.timezone.identifier == "America/Lima")
    let liveGeocoding = try JSONDecoder().decode(WeatherGeocoding.self, from: data(at: CommandLine.arguments[2]))
    let cities = liveGeocoding.results ?? []
    expect("Live Open-Meteo geocoding · \(cities.count) matches",
           cities.contains { $0.name == "Lima" && $0.country == "Perú" && $0.place != nil })
}
