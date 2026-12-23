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
            : tx("Choose a city in Weather settings.", "Elige una ciudad en la configuración de Clima.")
        return reason + " " + hint
    }
}

private extension WeatherCondition {
    var title: String {
        switch self {
        case .clear: tx("Clear", "Despejado")
        case .mostlyClear: tx("Mostly clear", "Mayormente despejado")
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

private struct WeatherIcon: View {
    @Environment(\.colorScheme) private var scheme
    let condition: WeatherCondition
    var daylight: WeatherDaylight = .day
    let size: CGFloat

    var body: some View {
        let dark = scheme == .dark
        let cloud = BarTheme.hex(dark ? 0xE1E6EF : 0x646D7B)
        let sun = StatusColor.color(.attention, dark: dark)
        let moon = BarTheme.hex(dark ? 0xBFCCFF : 0x5068B0)
        let rain = BarTheme.hex(dark ? 0x7AC4FF : 0x0866C1)
        let snow = BarTheme.hex(dark ? 0x8CE8F4 : 0x15768D)
        let thunder = BarTheme.hex(dark ? 0xC4AEFF : 0x7447BA)
        let colors: (Color, Color, Color) = switch condition {
        case .clear:
            switch daylight {
            case .day: (sun, sun, sun)
            case .night: (moon, moon, moon)
            case .unknown: (.primary, .primary, .primary)
            }
        case .mostlyClear, .partlyCloudy: (cloud, daylight == .day ? sun : moon, cloud)
        case .cloudy, .fog: (cloud, cloud, cloud)
        case .drizzle, .rain: (cloud, rain, rain)
        case .snow: (cloud, snow, snow)
        case .thunderstorm: (thunder, sun, rain)
        case .unknown: (.primary, .primary, .primary)
        }
        Image(systemName: condition.symbol(daylight: daylight))
            .symbolRenderingMode(.palette)
            .foregroundStyle(colors.0, colors.1, colors.2)
            .font(.system(size: size))
            .accessibilityHidden(true)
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
        WeatherTrayReading(current: service.forecast?.current, unit: store.config.weatherUnit)
    }
}

struct WeatherTrayReading: View {
    let current: WeatherForecast.Current?
    let unit: WeatherUnit

    var body: some View {
        VStack(spacing: 3) {
            WeatherIcon(condition: current?.condition ?? .unknown, daylight: current?.daylight ?? .unknown, size: 14)
                .environment(\.colorScheme, .dark)
                .frame(width: 20, height: 20)
                .background(FlyoutStyle.surface(dark: true), in: Circle())
                .overlay(Circle().strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
            if let current {
                Text(unit.temperature(current.temperature, locale: weatherLocale))
                    .font(.system(size: 9.5, weight: .medium)).monospacedDigit().lineLimit(1).fixedSize()
            }
        }
    }
}

struct WeatherPane: View {
    @ObservedObject private var service = WeatherService.shared
    @ObservedObject private var store = ConfigStore.shared
    let maxHeight: CGFloat

    var body: some View {
        WeatherPanelViewport(maxHeight: maxHeight) { content }
            .onAppear { service.refreshIfDue(visible: true, openingPanel: true) }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let forecast = service.forecast {
                TimelineView(.everyMinute) { context in
                    WeatherForecastContent(title: service.place?.displayName ?? TrayItems.weather.title,
                                           forecast: forecast, unit: store.config.weatherUnit, now: context.date)
                }
            } else {
                Header(title: service.place?.displayName ?? TrayItems.weather.title)
                    .accessibilityAddTraits(.isHeader)
                if service.place != nil && !service.forecastFailed {
                    Text(tx("Loading weather…", "Cargando el clima…")).flyoutSecondary()
                }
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
            Row(icon: "gearshape", title: tx("Weather settings…", "Configuración de Clima…")) {
                (NSApp.delegate as? AppDelegate)?.tray.flyout?.hide()
                SettingsWindowController.shared.show(detail: .weather)
            }
        }
    }
}

struct WeatherPanelViewport<Content: View>: View {
    let maxHeight: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        ViewThatFits(in: .vertical) {
            content.fixedSize(horizontal: false, vertical: true)
            ScrollView { content }.scrollIndicators(.visible, axes: .vertical)
                .frame(height: maxHeight)
        }
        .frame(maxHeight: maxHeight, alignment: .top)
    }
}

struct WeatherForecastContent: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    let forecast: WeatherForecast
    let unit: WeatherUnit
    let now: Date

    var body: some View {
        let days = forecast.days(around: now)
        let today = days.first { forecast.calendar.isDate($0.date, inSameDayAs: now) }
        let hours = forecast.hourLabels(from: now, locale: weatherLocale)
        let timestamp = dateLabel(forecast.readingTime, format: "MMM d jmm")
        VStack(alignment: .leading, spacing: 8) {
            Header(title: title).accessibilityAddTraits(.isHeader)
            currentConditions(today: today)
            forecastSection(tx("Hourly forecast", "Pronóstico por hora"), icon: "clock") {
                if hours.isEmpty {
                    Text(tx("Hourly forecast unavailable", "Pronóstico por hora no disponible"))
                        .font(.caption).flyoutSecondary()
                } else {
                    let showsOffsets = hours.contains { $0.offset != nil }
                    HStack(alignment: .top, spacing: 2) {
                        ForEach(hours) { hour in hourlyColumn(hour, showsOffsets: showsOffsets) }
                    }
                }
            }
            if !days.isEmpty {
                forecastSection(tx("Daily forecast", "Pronóstico diario"), icon: "calendar") {
                    dailyRows(days, today: today?.id)
                }
            }
            details
            Text(tx("Last reading · \(timestamp)", "Última lectura · \(timestamp)"))
                .font(.caption).flyoutSecondary()
        }
    }

    private func currentConditions(today: WeatherForecast.Day?) -> some View {
        let current = forecast.current
        let maximum = temperature(today?.maximum)
        let minimum = temperature(today?.minimum)
        let feelsLike = temperature(current.apparentTemperature)
        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(unit.temperature(current.temperature, locale: weatherLocale)).monospacedDigit()
                    .font(.system(size: 34, weight: .semibold))
                    .accessibilityLabel(tx("Current temperature, \(spokenTemperature(current.temperature))",
                                           "Temperatura actual, \(spokenTemperature(current.temperature))"))
                Text(current.condition.title).font(.system(size: 14, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 4) {
                    Label(maximum, systemImage: "arrow.up").labelStyle(.titleAndIcon)
                    Text("/")
                    Label(minimum, systemImage: "arrow.down").labelStyle(.titleAndIcon)
                }
                .font(.system(size: 12, weight: .medium)).monospacedDigit()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(temperatureRange(minimum: today?.minimum, maximum: today?.maximum))
                .help(tx("Today’s high and low", "Máxima y mínima de hoy"))
                Text(tx("Feels like \(feelsLike)", "Sensación térmica \(feelsLike)"))
                    .font(.system(size: 12)).flyoutSecondary()
                    .accessibilityLabel(tx("Feels like \(spokenTemperature(current.apparentTemperature))",
                                           "Sensación térmica \(spokenTemperature(current.apparentTemperature))"))
            }
            Spacer(minLength: 0)
            WeatherIcon(condition: current.condition, daylight: current.daylight, size: 48)
                .frame(width: 74)
        }
    }

    private func forecastSection<Content: View>(_ title: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Label(title, systemImage: icon).font(.system(size: 12, weight: .semibold)).flyoutSecondary()
                .accessibilityAddTraits(.isHeader)
            content()
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .flyoutSection()
    }

    private func hourlyColumn(_ label: WeatherForecast.HourLabel, showsOffsets: Bool) -> some View {
        let hour = label.hour
        return VStack(spacing: 3) {
            VStack(spacing: 0) {
                Text(label.time).font(.system(size: 10.5, weight: .medium))
                if showsOffsets {
                    Text(label.offset ?? " ").font(.system(size: 9)).flyoutSecondary()
                }
            }
            .lineLimit(1).minimumScaleFactor(0.75)
            WeatherIcon(condition: hour.condition, daylight: hour.daylight, size: 16).frame(height: 20)
            precipitation(hour.precipitationProbability, size: 10)
            Text(temperature(hour.temperature)).font(.system(size: 12, weight: .semibold))
        }
        .monospacedDigit()
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label.spokenTime), \(hour.condition.title), \(precipitationLabel(hour.precipitationProbability)), \(spokenTemperature(hour.temperature))")
    }

    private func dailyRows(_ days: [WeatherForecast.Day], today: Date?) -> some View {
        let low = days.compactMap(\.minimum).min() ?? 0
        let high = days.compactMap(\.maximum).max() ?? low
        let span = max(1, high - low)
        return VStack(spacing: 0) {
            ForEach(days) { day in
                let isToday = day.id == today
                let dayName = isToday ? tx("Today", "Hoy") : dateLabel(day.date, format: "EEEE")
                HStack(spacing: 6) {
                    ViewThatFits(in: .horizontal) {
                        Text(dayName).fixedSize()
                        Text(dateLabel(day.date, format: "EEE")).lineLimit(1)
                    }
                    .fontWeight(isToday ? .semibold : .regular)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    precipitation(day.precipitationProbability, size: 11).frame(width: 47, alignment: .trailing)
                    WeatherIcon(condition: day.condition, size: 14).frame(width: 20)
                    Text(temperature(day.minimum)).flyoutSecondary().lineLimit(1).minimumScaleFactor(0.8)
                        .frame(width: 30, alignment: .trailing)
                    rangeBar(minimum: day.minimum, maximum: day.maximum, low: low, span: span)
                        .frame(width: 40, height: 4)
                    Text(temperature(day.maximum)).fontWeight(.semibold).lineLimit(1).minimumScaleFactor(0.8)
                        .frame(width: 30, alignment: .trailing)
                }
                .font(.system(size: 12)).monospacedDigit().frame(minHeight: 19)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(dayName), \(day.condition.title), \(precipitationLabel(day.precipitationProbability)), \(temperatureRange(minimum: day.minimum, maximum: day.maximum))")
                if day.id != days.last?.id { Divider().accessibilityHidden(true) }
            }
        }
    }

    private func rangeBar(minimum: Double?, maximum: Double?, low: Double, span: Double) -> some View {
        GeometryReader { geometry in
            Capsule().fill(Color.primary.opacity(0.09))
                .overlay(alignment: .leading) {
                    if let minimum, let maximum, maximum >= minimum {
                        let width = geometry.size.width - geometry.size.height
                        Capsule().fill(FlyoutStyle.controlAccent(dark: scheme == .dark))
                            .frame(width: geometry.size.height + width * (maximum - minimum) / span)
                            .offset(x: width * (minimum - low) / span)
                    }
                }
        }
        .accessibilityHidden(true)
    }

    private var details: some View {
        let current = forecast.current
        let direction = WeatherWindDirection(degrees: current.windDirection)
        let windSpeed = current.windSpeed.map { number(unit.windSpeed($0)) + " " + unit.windSymbol }
        let wind = [windSpeed, direction?.abbreviation].compactMap { $0 }.joined(separator: " · ")
        let windLabel = [windSpeed, direction?.title].compactMap { $0 }.joined(separator: ", ")
        return Grid(horizontalSpacing: 8, verticalSpacing: 8) {
            GridRow {
                uvTile(current.uvIndex)
                detailTile(tx("Humidity", "Humedad"), icon: "humidity", value: percent(current.humidity))
            }
            GridRow {
                detailTile(tx("Wind", "Viento"), icon: "wind", value: wind.isEmpty ? "—" : wind,
                           spokenValue: windLabel.isEmpty ? unavailable : windLabel)
                detailTile(tx("Cloud cover", "Nubosidad"), icon: "cloud", value: percent(current.cloudCover))
            }
        }
    }

    private func uvTile(_ index: Double?) -> some View {
        let title = tx("UV index", "Índice UV")
        let value = index.map { "\(number($0.rounded())) · \(WeatherUVLevel(index: $0).title)" } ?? "—"
        return detailTile(title, icon: "sun.max", value: value) {
            if let index { uvScale(index) }
        }
    }

    private func uvScale(_ index: Double) -> some View {
        let dark = scheme == .dark
        let colors: [Color] = [StatusColor.color(.ok, dark: dark), BarTheme.hex(dark ? 0xF6D75C : 0xDAB000),
                               StatusColor.color(.attention, dark: dark), StatusColor.color(.critical, dark: dark),
                               BarTheme.hex(dark ? 0xC4AEFF : 0x7447BA)]
        return GeometryReader { geometry in
            Capsule().fill(LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing))
                .frame(height: 4)
                .frame(height: geometry.size.height)
                .overlay(alignment: .leading) {
                    Circle().fill(FlyoutStyle.card(dark: dark))
                        .overlay(Circle().strokeBorder(Color.primary, lineWidth: 1))
                        .frame(width: 8, height: 8)
                        .offset(x: (geometry.size.width - 8) * min(1, max(0, index.rounded() / 11)))
                }
        }
        .frame(height: 8)
        .accessibilityHidden(true)
    }

    private func detailTile(_ title: String, icon: String, value: String, spokenValue: String? = nil) -> some View {
        detailTile(title, icon: icon, value: value, spokenValue: spokenValue) { EmptyView() }
    }

    private func detailTile<Content: View>(_ title: String, icon: String, value: String, spokenValue: String? = nil,
                                          @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(title, systemImage: icon).font(.system(size: 11, weight: .medium)).flyoutSecondary()
            Text(value).font(.system(size: 14, weight: .semibold)).monospacedDigit()
            content()
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .flyoutSection()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(spokenValue ?? (value == "—" ? unavailable : value))
    }

    private func precipitation(_ probability: Int?, size: CGFloat) -> some View {
        HStack(spacing: 2) {
            Image(systemName: "umbrella.fill").font(.system(size: size - 1))
            Text(percent(probability)).font(.system(size: size)).fixedSize()
        }
        .flyoutSecondary()
        .help(precipitationLabel(probability))
    }

    private var unavailable: String { tx("unavailable", "no disponible") }

    private func number(_ value: Double) -> String {
        value.formatted(.number.locale(weatherLocale).precision(.fractionLength(0)))
    }

    private func percent(_ value: Int?) -> String {
        weatherPercent(value, locale: weatherLocale)
    }

    private func precipitationLabel(_ value: Int?) -> String {
        let label = value.map { percent($0) } ?? unavailable
        return tx("Chance of precipitation \(label)", "Probabilidad de precipitación \(label)")
    }

    private func temperature(_ value: Double?) -> String {
        guard let value else { return "—" }
        let rounded = unit.convert(value).rounded()
        return number(rounded == 0 ? 0 : rounded) + "°"
    }

    private func spokenTemperature(_ value: Double?) -> String {
        guard let value else { return unavailable }
        return unit.temperature(value, locale: weatherLocale, separator: " ")
    }

    private func temperatureRange(minimum: Double?, maximum: Double?) -> String {
        let min = spokenTemperature(minimum)
        let max = spokenTemperature(maximum)
        return tx("High \(max), low \(min)", "Máxima \(max), mínima \(min)")
    }

    private func dateLabel(_ date: Date, format: String) -> String {
        forecast.dateLabel(date, template: format, locale: weatherLocale)
    }
}

private extension WeatherUVLevel {
    var title: String {
        switch self {
        case .low: tx("Low", "Bajo")
        case .moderate: tx("Moderate", "Moderado")
        case .high: tx("High", "Alto")
        case .veryHigh: tx("Very high", "Muy alto")
        case .extreme: tx("Extreme", "Extremo")
        }
    }
}

private extension WeatherWindDirection {
    var abbreviation: String {
        let names = tx("N NE E SE S SW W NW", "N NE E SE S SO O NO")
        return String(names.split(separator: " ")[rawValue])
    }

    var title: String {
        switch self {
        case .north: tx("from the north", "del norte")
        case .northeast: tx("from the northeast", "del noreste")
        case .east: tx("from the east", "del este")
        case .southeast: tx("from the southeast", "del sureste")
        case .south: tx("from the south", "del sur")
        case .southwest: tx("from the southwest", "del suroeste")
        case .west: tx("from the west", "del oeste")
        case .northwest: tx("from the northwest", "del noroeste")
        }
    }
}
