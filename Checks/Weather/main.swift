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
        return condition.symbol() == day && condition.symbol(isDay: false) == night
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

func data(at path: String) throws -> Data { try Data(contentsOf: URL(fileURLWithPath: path)) }

let forecast = try JSONDecoder().decode(WeatherForecast.self, from: data(at: "Checks/Weather/open-meteo.json"))
let days = forecast.days(around: forecast.readingTime)
let iso = ISO8601DateFormatter()
expect("Current reading uses the city’s timezone across the DST change and UTC midnight",
       forecast.timezone.identifier == "America/New_York" &&
       forecast.readingTime == iso.date(from: "2026-11-02T03:15:00Z") &&
       forecast.current.temperature == 10.5 && forecast.current.isDay == 0 &&
       forecast.current.condition.symbol(isDay: false) == "cloud.moon.fill")
expect("Forecast includes yesterday’s estimate, today, and five future days in the city’s timezone",
       days.count == 7 && days.first?.date == iso.date(from: "2026-10-31T04:00:00Z") &&
       days.first?.minimum == 6.2 && days.first?.maximum == 15.9 &&
       days[1].date == iso.date(from: "2026-11-01T04:00:00Z") &&
       days.last?.date == iso.date(from: "2026-11-06T05:00:00Z"))
expect("Missing daily values decode without discarding other days",
       days.last?.minimum == nil && days.last?.maximum == nil && days.last?.condition == .unknown)
expect("After local midnight the cached dates move with the forecast window",
       forecast.days(around: iso.date(from: "2026-11-02T06:00:00Z")!).count == 6)

let partial = try JSONDecoder().decode(WeatherForecast.self, from: data(at: "Checks/Weather/open-meteo-null-current.json"))
expect("Null current temperature, code and daylight keep the timestamp and all seven days",
       partial.current.temperature == nil && partial.current.code == nil && partial.current.isDay == nil &&
       partial.current.condition == .unknown && partial.readingTime == forecast.readingTime && partial.days.count == 7)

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
expect("Wake clears the backoff and makes the next visible refresh due immediately",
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

let mode = WeatherLocationMode.automatic
expect("Automatic forecasts use the device place when available",
       mode.forecastPlace(manual: place, device: devicePlace, deviceAvailable: true) == devicePlace)
expect("Denied or unavailable location uses the manual city and never the cached device coordinates",
       mode.forecastPlace(manual: place, device: devicePlace, deviceAvailable: false) == place &&
       mode.forecastPlace(manual: nil, device: devicePlace, deviceAvailable: false) == nil)
expect("Manual forecasts use the chosen city even if the device place is available",
       WeatherLocationMode.manual.forecastPlace(manual: place, device: devicePlace, deviceAvailable: true) == place)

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
expect("Travel to different rounded coordinates makes the forecast due",
       refresh.updateLocation(from: sameArea, to: devicePlace) && refresh.isDue(at: now))

let deviceQuery = URLComponents(url: WeatherAPI.forecastURL(for: devicePlace)!, resolvingAgainstBaseURL: false)?.queryItems ?? []
expect("Device coordinates are rounded before reverse geocoding and in the forecast request",
       devicePlace.latitude == -12.12 && devicePlace.longitude == -77.01 &&
       deviceQuery.contains(URLQueryItem(name: "latitude", value: "-12.12")) &&
       deviceQuery.contains(URLQueryItem(name: "longitude", value: "-77.01")))

let query = URLComponents(url: WeatherAPI.forecastURL(for: place)!, resolvingAgainstBaseURL: false)?.queryItems ?? []
expect("Forecast requests two-decimal coordinates, one past day, six forecast days and a local timezone",
       query.contains(URLQueryItem(name: "latitude", value: "-12.05")) &&
       query.contains(URLQueryItem(name: "longitude", value: "-77.04")) &&
       query.contains(URLQueryItem(name: "past_days", value: "1")) &&
       query.contains(URLQueryItem(name: "forecast_days", value: "6")) &&
       query.contains(URLQueryItem(name: "timezone", value: "auto")))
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
