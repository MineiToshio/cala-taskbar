import AppKit
import SwiftUI

@MainActor
enum WeatherSnapshots {
    private final class Window: NSWindow {
        override var backingScaleFactor: CGFloat { 2 }
    }

    static func run(output: URL) throws {
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let store = ConfigStore.shared
        appLanguageOverride = "es"

        let sunny = try fixture(rainy: false)
        let rainy = try fixture(rainy: true)
        for (name, forecast) in [("sunny", sunny), ("rainy", rainy)] {
            for (appearance, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                let pane = panel(forecast, title: "Surquillo", now: forecast.readingTime, maxHeight: 664)
                try write(pane, name: "weather-\(name)-\(appearance)-es", scheme: scheme, to: output, verify: { host, _ in
                    precondition(host.bounds.width == 316 && host.bounds.height < 700)
                    precondition(scrollViews(in: host).isEmpty, "A full-height forecast should fit without a scroll view")
                })
            }
        }

        let settings = SettingsDetailPage(detail: .weather, origin: .tray, store: store, back: {}, open: { _ in })
            .environment(\.settingsSnapshot, SettingsSnapshot(modules: ModuleSet(bar: true, switcher: true, tray: true, zones: true),
                layouts: ZoneTemplates.seedState(), mail: MailService.snapshot()))
            .padding(34)
            .frame(width: 640)
            .background(Color(nsColor: .windowBackgroundColor))
        try write(settings, name: "weather-settings-credits-es", scheme: .light, to: output)

        let bar = VStack(alignment: .leading, spacing: 8) {
            themeStrip("sunset", current: sunny.current, barHeight: store.barHeight)
            themeStrip("candy", current: sunny.current, barHeight: store.barHeight)
        }
        .padding(14).frame(width: 460)
        .background(FlyoutStyle.surface(dark: false))
        try write(bar, name: "weather-tray-themes-es", scheme: .light, to: output, verify: { _, bitmap in
            verifyTrayContrast(bitmap)
        })

        appLanguageOverride = "en"
        let data = try Data(contentsOf: URL(fileURLWithPath: "Checks/Weather/open-meteo.json"))
        var payload = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        var current = payload["current"] as! [String: Any]
        current["time"] = "2026-11-01T00:00"
        payload["current"] = current
        var hourly = payload["hourly"] as! [String: Any]
        hourly["time"] = (0..<6).map { String(format: "2026-11-01T%02d:00", $0) }
        payload["hourly"] = hourly
        let newYork = try JSONDecoder().decode(WeatherForecast.self, from: JSONSerialization.data(withJSONObject: payload))
        let short = panel(newYork, title: "New York", now: newYork.hours[0].date, maxHeight: 484, showNotice: true)
        let scrollExample = HStack(alignment: .top, spacing: 12) {
            short
            short
        }
        .padding(10).background(FlyoutStyle.card(dark: false))
        try write(scrollExample, name: "weather-short-scroll-en", scheme: .light, to: output, prepare: { host in
            precondition(host.bounds.width == 664 && host.bounds.height == 540, "Each short panel must fit 316 × 520 points")
            let panes = scrollViews(in: host).sorted {
                $0.convert($0.bounds, to: host).minX < $1.convert($1.bounds, to: host).minX
            }
            precondition(panes.count == 2, "Both copies of the short panel must scroll")
            let scrolled = panes[1]
            let clip = scrolled.contentView
            let travel = (scrolled.documentView?.bounds.height ?? 0) - clip.bounds.height
            precondition(travel > 0, "All forecast details must remain scrollable")
            let start = clip.bounds.origin
            clip.scroll(to: CGPoint(x: start.x, y: start.y + travel))
            scrolled.reflectScrolledClipView(clip)
            precondition(clip.bounds.origin != start, "The short forecast must scroll")
        })
    }

    private static func panel(_ forecast: WeatherForecast, title: String, now: Date, maxHeight: CGFloat,
                              showNotice: Bool = false) -> some View {
        WeatherPanelViewport(maxHeight: maxHeight) {
            VStack(alignment: .leading, spacing: 8) {
                WeatherForecastContent(title: title, forecast: forecast, unit: .celsius, now: now)
                if showNotice {
                    let place = WeatherPlace(name: title, latitude: 40.72, longitude: -73.99)
                    Text(WeatherService.LocationIssue.denied.message(fallback: place)).font(.caption).flyoutSecondary()
                    Row(icon: "location", title: tx("Open Location Services…", "Abrir Localización…")) {}
                }
                Row(icon: "gearshape", title: tx("Weather settings…", "Configuración de Clima…")) {}
            }
        }
        .buttonStyle(.automaticPointer).padding(18).frame(width: 316).flyoutControls().themedPopup().fixedSize()
    }

    private static func themeStrip(_ id: String, current: WeatherForecast.Current, barHeight: CGFloat) -> some View {
        let theme = BarTheme.named(id)
        return VStack(alignment: .leading, spacing: 4) {
            Text(theme.name).font(.system(size: 12, weight: .semibold))
            HStack {
                WeatherTrayReading(current: current, unit: .celsius).padding(.horizontal, 8)
                Spacer()
                WeatherTrayReading(current: current, unit: .celsius).padding(.horizontal, 8)
            }
            .foregroundStyle(.primary.opacity(0.85))
            .frame(height: barHeight)
            .background(theme.background)
            .environment(\.colorScheme, theme.dark == true ? .dark : .light)
        }
    }

    private static func write<V: View>(_ view: V, name: String, scheme: ColorScheme, to output: URL,
                                       prepare: ((NSView) -> Void)? = nil,
                                       verify: ((NSView, NSBitmapImageRep) -> Void)? = nil) throws {
        let host = NSHostingView(rootView: view.environment(\.colorScheme, scheme)
            .environment(\.controlActiveState, .active))
        let window = Window(contentRect: CGRect(x: 0, y: 0, width: 316, height: 100),
                            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = host
        defer { window.close() }
        let size = host.fittingSize
        window.setContentSize(size)
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        host.layoutSubtreeIfNeeded()
        prepare?(host)
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            throw CocoaError(.fileWriteUnknown)
        }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try png.write(to: output.appendingPathComponent(name + ".png"))
        verify?(host, bitmap)
        print("PASS \(name).png · \(Int(size.width)) × \(Int(size.height)) pt")
    }

    private static func scrollViews(in view: NSView) -> [NSScrollView] {
        (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap { scrollViews(in: $0) }
    }

    private static func verifyTrayContrast(_ bitmap: NSBitmapImageRep) {
        // Check pixels from both ends of both gradients. The opaque backing must survive theme changes.
        let middleY = bitmap.pixelsHigh / 2
        let xRanges = [(16..<110), ((bitmap.pixelsWide - 110)..<(bitmap.pixelsWide - 16))]
        let yRanges = [(0..<middleY), (middleY..<bitmap.pixelsHigh)]
        for xRange in xRanges {
            for yRange in yRanges {
                var sun: NSColor?
                var backing: NSColor?
                for y in yRange {
                    for x in xRange {
                        guard let pixel = sRGBPixel(bitmap, x: x, y: y) else { continue }
                        if near(pixel, red: 255, green: 179, blue: 64) { sun = pixel }
                        if near(pixel, red: 37, green: 39, blue: 45) { backing = pixel }
                        if sun != nil && backing != nil { break }
                    }
                    if sun != nil && backing != nil { break }
                }
                guard let sun, let backing else { preconditionFailure("Missing tray sun or its backing on a theme") }
                let contrast = (luminance(sun) + 0.05) / (luminance(backing) + 0.05)
                precondition(contrast >= 4.5, "Tray icon contrast was \(contrast):1")
            }
        }
        print("PASS Weather tray contrasts at both ends of Atardecer and Chicle")
    }

    // colorAt labels the raw components Generic RGB, but they belong to the bitmap's (the display's) color space.
    private static func sRGBPixel(_ bitmap: NSBitmapImageRep, x: Int, y: Int) -> NSColor? {
        guard let raw = bitmap.colorAt(x: x, y: y), bitmap.colorSpace.numberOfColorComponents == 3 else { return nil }
        let components = [raw.redComponent, raw.greenComponent, raw.blueComponent, raw.alphaComponent]
        return NSColor(colorSpace: bitmap.colorSpace, components: components, count: components.count).usingColorSpace(.sRGB)
    }

    private static func near(_ color: NSColor, red: CGFloat, green: CGFloat, blue: CGFloat) -> Bool {
        abs(color.redComponent * 255 - red) <= 18 && abs(color.greenComponent * 255 - green) <= 18 &&
        abs(color.blueComponent * 255 - blue) <= 18
    }

    private static func luminance(_ color: NSColor) -> CGFloat {
        func linear(_ value: CGFloat) -> CGFloat {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent) + 0.0722 * linear(color.blueComponent)
    }

    private static func fixture(rainy: Bool) throws -> WeatherForecast {
        let firstHour = rainy ? 15 : 10
        let hours = (firstHour..<(firstHour + 8)).map { String(format: "2026-12-04T%02d:00", $0) }
        let days = (4...11).map { String(format: "2026-12-%02d", $0) }
        let current: [String: Any] = [
            "time": String(format: "2026-12-04T%02d:15", firstHour),
            "temperature_2m": rainy ? 19 : 27, "apparent_temperature": rainy ? 17 : 30,
            "weather_code": rainy ? 61 : 0, "is_day": 1, "uv_index": rainy ? 2.1 : 8.2,
            "relative_humidity_2m": rainy ? 94 : 57, "wind_speed_10m": rainy ? 21.4 : 13.1,
            "wind_direction_10m": rainy ? 225 : 180, "cloud_cover": rainy ? 98 : 12,
        ]
        let hourly: [String: Any] = [
            "time": hours, "temperature_2m": rainy ? [19, 19, 18, 18, 17, 16, 16, 15] : [27, 28, 29, 30, 30, 29, 28, 27],
            "weather_code": rainy ? [61, 61, 95, 80, 51, 3, 1, 0] : [0, 0, 1, 2, 3, 2, 0, 0],
            "is_day": rainy ? [1, 1, 1, 1, 0, 0, 0, 0] : Array(repeating: 1, count: 8),
            "precipitation_probability": rainy ? [98, 100, 95, 86, 65, 18, 4, 0] : [0, 0, 0, 1, 3, 2, 0, 0],
        ]
        let daily: [String: Any] = [
            "time": days, "weather_code": rainy ? [95, 61, 51, 48, 3, 2, 0, 0] : [2, 0, 1, 2, 3, 48, 61, 2],
            "temperature_2m_min": rainy ? [16, 15, 16, 16, 15, 17, 18, 18] : [22, 23, 22, 23, 23, 21, 20, 22],
            "temperature_2m_max": rainy ? [20, 19, 21, 22, 22, 24, 25, 25] : [30, 31, 29, 30, 28, 27, 26, 27],
            "precipitation_probability_max": rainy ? [100, 92, 78, 28, 21, 10, 1, 1] : [5, 0, 0, 4, 14, 24, 62, 12],
        ]
        let data = try JSONSerialization.data(withJSONObject: [
            "timezone": "America/Lima", "utc_offset_seconds": -18000, "current": current, "hourly": hourly, "daily": daily,
        ])
        return try JSONDecoder().decode(WeatherForecast.self, from: data)
    }
}
