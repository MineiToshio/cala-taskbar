import AppKit
import SwiftUI

private var weatherLocale: Locale {
    var components = Locale.Components(locale: .current)
    components.languageComponents.languageCode = Locale.LanguageCode(tx("en", "es"))
    return Locale(components: components)
}

extension WeatherPlace {
    var displayName: String {
        guard name.isEmpty else { return name }
        let format = FloatingPointFormatStyle<Double>.number.locale(weatherLocale).precision(.fractionLength(2))
        let latitude = self.latitude.formatted(format)
        let longitude = self.longitude.formatted(format)
        return tx("Current location", "Ubicación actual") + " (\(latitude) · \(longitude))"
    }
}

extension WeatherService.LocationIssue {
    func message(fallback: WeatherPlace?, inSettings: Bool = false) -> String {
        let reason = switch self {
        case .denied: tx("Location access is off.", "El acceso a la ubicación está desactivado.")
        case .unavailable: tx("Couldn’t find your location.", "No se pudo obtener tu ubicación.")
        case .timedOut: tx("Getting your location took too long.", "La búsqueda de tu ubicación tardó demasiado.")
        }
        if let name = fallback?.displayName {
            return reason + " " + tx("Using \(name) for the forecast.", "Se usa \(name) para el pronóstico.")
        }
        let hint = inSettings
            ? tx("Switch to Choose a city to pick one.", "Cambia a Elegir una ciudad para seleccionar una.")
            : tx("Choose a city in Weather settings.", "Elige una ciudad en los ajustes de Clima.")
        return reason + " " + hint
    }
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
            if let issue = service.locationIssue {
                Text(issue.message(fallback: service.place)).font(.caption).flyoutSecondary()
                Row(icon: "location", title: tx("Open Location Services…", "Abrir Localización…")) {
                    PermissionCenter.shared.openSettings(.location)
                }
            } else if service.waitingForLocationPermission {
                Text(tx("Waiting for Location permission…", "Esperando el permiso de ubicación…"))
                    .font(.caption).flyoutSecondary()
            } else if service.locating && service.place == nil {
                Text(tx("Getting your approximate location…", "Obteniendo tu ubicación aproximada…"))
                    .font(.caption).flyoutSecondary()
            }
            Row(icon: "gearshape", title: tx("Weather settings…", "Ajustes de Clima…")) {
                (NSApp.delegate as? AppDelegate)?.tray.flyout?.hide()
                SettingsWindowController.shared.show(detail: .weather)
            }
            if service.place != nil {
                HStack(spacing: 5) {
                    Link(tx("Weather data: Open-Meteo", "Datos: Open-Meteo"), destination: URL(string: "https://open-meteo.com/")!)
                    Text("·")
                    Link("CC BY 4.0", destination: URL(string: "https://creativecommons.org/licenses/by/4.0/")!)
                    if store.config.weatherLocationMode == .manual {
                        Text("·")
                        Link(tx("Places: GeoNames", "Ciudades: GeoNames"), destination: URL(string: "https://www.geonames.org/")!)
                    }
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
