import AppKit
import SwiftUI

private var weatherLocale: Locale {
    var components = Locale.Components(locale: .current)
    components.languageComponents.languageCode = Locale.LanguageCode(tx("en", "es"))
    return Locale(components: components)
}

private extension WeatherPlace {
    var displayName: String { name.isEmpty ? tx("Current location", "Ubicación actual") : name }
}

private extension WeatherCondition {
    var title: String {
        switch self {
        case .clear: tx("Clear", "Despejado")
        case .partlyCloudy: tx("Partly cloudy", "Parcialmente nublado")
        case .cloudy: tx("Cloudy", "Nublado")
        case .fog: tx("Fog", "Niebla")
        case .drizzle: tx("Drizzle", "Llovizna")
        case .rain: tx("Rain", "Lluvia")
        case .snow: tx("Snow", "Nieve")
        case .thunderstorm: tx("Thunderstorm", "Tormenta eléctrica")
        case .unknown: tx("Conditions unavailable", "Condiciones no disponibles")
        }
    }
}

func weatherTrayTitle(_ current: WeatherForecast.Current?, unit: WeatherUnit) -> String {
    let title = TrayItems.weather.title
    guard let current else { return title }
    var parts = [title, current.condition.title]
    if let temperature = current.temperature {
        parts.append(unit.temperature(temperature, locale: weatherLocale, separator: " "))
    }
    return parts.joined(separator: ", ")
}

struct WeatherTrayFace: View {
    @ObservedObject private var service = WeatherService.shared
    @ObservedObject private var store = ConfigStore.shared

    var body: some View {
        let current = service.forecast?.current
        let condition = current?.condition ?? .unknown
        VStack(spacing: 3) {
            Image(systemName: condition.symbol(isDay: current?.isDay != 0)).font(.system(size: 14))
                .accessibilityLabel(condition.title)
            if let current {
                Text(store.config.weatherUnit.temperature(current.temperature, locale: weatherLocale))
                    .font(.system(size: 9.5, weight: .medium)).monospacedDigit().lineLimit(1).fixedSize()
            }
        }
    }
}

struct WeatherPane: View {
    @ObservedObject private var service = WeatherService.shared
    @ObservedObject private var store = ConfigStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Header(title: service.place?.displayName ?? TrayItems.weather.title)
            if let forecast = service.forecast {
                TimelineView(.everyMinute) { context in
                    forecastRows(forecast, now: context.date)
                }
                let timestamp = formatDate(forecast.readingTime, as: "MMM d jmm", in: forecast.timezone)
                Text(tx("Last reading · \(timestamp)", "Última lectura · \(timestamp)")).font(.caption).flyoutSecondary()
            } else if service.place != nil && !service.forecastFailed {
                Text(tx("Loading weather…", "Cargando el clima…")).flyoutSecondary()
            }
            if service.forecastFailed {
                Text(tx("Couldn’t update the weather. Cala will try again.", "No se pudo actualizar el clima. Cala volverá a intentarlo."))
                    .font(.caption).flyoutSecondary()
            }
            Row(icon: "location", title: service.place == nil ? tx("Set a city…", "Elegir una ciudad…")
                : tx("Weather settings…", "Ajustes de clima…")) {
                (NSApp.delegate as? AppDelegate)?.tray.flyout?.hide()
                SettingsWindowController.shared.show(detail: .weather)
            }
            if service.place != nil {
                HStack(spacing: 5) {
                    Link(tx("Weather data: Open-Meteo", "Datos: Open-Meteo"), destination: URL(string: "https://open-meteo.com/")!)
                    Text("·")
                    Link("CC BY 4.0", destination: URL(string: "https://creativecommons.org/licenses/by/4.0/")!)
                    Text("·")
                    Link(tx("Places: GeoNames", "Ciudades: GeoNames"), destination: URL(string: "https://www.geonames.org/")!)
                }
                .font(.caption2).flyoutSecondary()
            }
        }
        .onAppear { service.refreshIfDue(visible: true, openingPanel: true) }
    }

    private func forecastRows(_ forecast: WeatherForecast, now: Date) -> some View {
        let calendar = forecast.calendar
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now)
        let unit = store.config.weatherUnit
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Spacer()
                Text(tx("Min", "Mín")).frame(width: 48, alignment: .trailing)
                Text(tx("Max", "Máx")).frame(width: 48, alignment: .trailing)
            }.font(.caption).flyoutSecondary().accessibilityHidden(true)
            ForEach(forecast.days(around: now)) { day in
                let dayName = if calendar.isDate(day.date, inSameDayAs: now) {
                    tx("Today", "Hoy")
                } else if let yesterday, calendar.isDate(day.date, inSameDayAs: yesterday) {
                    tx("Yesterday (estimate)", "Ayer (estimación)")
                } else {
                    formatDate(day.date, as: "EEEE", in: forecast.timezone)
                }
                let minimum = unit.temperature(day.minimum, locale: weatherLocale)
                let maximum = unit.temperature(day.maximum, locale: weatherLocale)
                HStack {
                    Image(systemName: day.condition.symbol()).frame(width: 20)
                    Text(dayName)
                    Spacer(minLength: 4)
                    Text(minimum).frame(width: 48, alignment: .trailing)
                    Text(maximum).frame(width: 48, alignment: .trailing)
                }
                .monospacedDigit().font(.system(size: 12))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(tx("\(dayName), \(day.condition.title), minimum \(minimum), maximum \(maximum)",
                                       "\(dayName), \(day.condition.title), mínima \(minimum), máxima \(maximum)"))
            }
        }
    }

    private func formatDate(_ date: Date, as format: String, in timezone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = weatherLocale
        formatter.timeZone = timezone
        formatter.setLocalizedDateFormatFromTemplate(format)
        return formatter.string(from: date)
    }
}
