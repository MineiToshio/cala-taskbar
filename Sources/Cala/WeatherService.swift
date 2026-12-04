import AppKit
import Combine
import CoreLocation
import Foundation
import MapKit

@MainActor
final class WeatherService: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = WeatherService()

    @Published private(set) var enabled = false
    @Published private(set) var place: WeatherPlace?
    @Published private(set) var forecast: WeatherForecast?
    @Published private(set) var forecastFailed = false
    @Published private(set) var locating = false
    @Published private(set) var locationIssue: LocationIssue?

    enum LocationIssue { case denied, unavailable, timedOut }

    private let store = ConfigStore.shared
    private let session: URLSession = {
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 20
        settings.timeoutIntervalForResource = 30
        settings.waitsForConnectivity = true
        settings.urlCache = nil
        settings.httpShouldSetCookies = false
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "macOS"
        settings.httpAdditionalHeaders = ["User-Agent": "Cala/\(version) (https://github.com/MineiToshio/cala-taskbar)"]
        return URLSession(configuration: settings)
    }()
    private var forecastTask: Task<Void, Never>?
    private var refreshPolicy = WeatherRefreshPolicy()
    private var wakeObserver: NSObjectProtocol?
    private var manager: CLLocationManager?
    private var locationRequested = false
    private var locationTimeout: Task<Void, Never>?
    private var cityNameTask: Task<Void, Never>?

    private var networkAllowed: Bool {
        enabled && store.config.place(trayWeather) != .hidden && ModulePlan.effective(store.config.modules).tray
    }

    func start() {
        guard !enabled else { return }
        enabled = true
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshPolicy.reset() }
        }
        updatePlace()
    }

    func stop() {
        enabled = false
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
        forecastTask?.cancel()
        forecastTask = nil
        cancelLocationLookup()
    }

    func refreshIfDue(visible: Bool, openingPanel: Bool = false) {
        guard networkAllowed else { return }
        updatePlace()
        guard visible, let place, forecastTask == nil, refreshPolicy.isDue(at: .now, openingPanel: openingPanel),
              let url = WeatherAPI.forecastURL(for: place) else { return }
        forecastTask = Task {
            defer { if !Task.isCancelled { forecastTask = nil } }
            guard networkAllowed, selectedPlace() == place else { return }
            do {
                let result = try await request(WeatherForecast.self, from: url)
                guard !Task.isCancelled, networkAllowed, selectedPlace() == place else { return }
                forecast = result
                forecastFailed = false
                refreshPolicy.recordSuccess(at: .now)
            } catch {
                guard !Task.isCancelled, networkAllowed, selectedPlace() == place else { return }
                forecastFailed = true
                refreshPolicy.recordFailure(at: .now)
            }
        }
    }

    func search(query: String, language: String) async throws -> [WeatherGeocoding.City] {
        guard networkAllowed, let url = WeatherAPI.geocodingURL(query: query, language: language) else {
            throw CancellationError()
        }
        let result = try await request(WeatherGeocoding.self, from: url)
        guard networkAllowed else { throw CancellationError() }
        return result.results ?? []
    }

    func selectCity(_ city: WeatherPlace) {
        guard networkAllowed else { return }
        cancelLocationLookup()
        locationIssue = nil
        var config = store.config
        config.weatherCity = city
        config.weatherDevicePlace = nil
        store.config = config
        updatePlace()
    }

    func setUseMyLocation(_ use: Bool) {
        guard networkAllowed else { return }
        locationIssue = nil
        if !use {
            cancelLocationLookup()
            store.config.weatherDevicePlace = nil
            updatePlace()
            return
        }
        guard !locating, store.config.weatherDevicePlace == nil else { return }
        locating = true
        let manager = locationManager()
        locationTimeout = Task {
            do { try await Task.sleep(for: .seconds(15)) }
            catch { return }
            guard !Task.isCancelled, self.manager === manager, locating else { return }
            cancelLocationLookup()
            locationIssue = .timedOut
            updatePlace()
        }
        if manager.authorizationStatus == .notDetermined {
            manager.requestWhenInUseAuthorization()
        } else {
            handleAuthorization(manager)
        }
    }

    private func selectedPlace() -> WeatherPlace? {
        if let device = store.config.weatherDevicePlace,
           locationManager().authorizationStatus == .authorizedAlways { return device }
        return store.config.weatherCity
    }

    private func updatePlace() {
        let selected = selectedPlace()
        guard refreshPolicy.updateLocation(from: place, to: selected) else { return }
        forecastTask?.cancel()
        forecastTask = nil
        forecast = nil
        forecastFailed = false
        place = selected
    }

    private func request<T: Decodable>(_ type: T.Type, from url: URL) async throws -> T {
        try Task.checkCancellation()
        let (data, response) = try await session.data(from: url)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(type, from: data)
    }

    private func locationManager() -> CLLocationManager {
        if let manager { return manager }
        let manager = CLLocationManager()
        self.manager = manager
        // Use reduced accuracy for Weather even when permission was already granted for Wi-Fi.
        manager.desiredAccuracy = kCLLocationAccuracyReduced
        manager.delegate = self
        return manager
    }

    private func cancelLocationLookup() {
        locationTimeout?.cancel()
        locationTimeout = nil
        manager?.delegate = nil
        manager?.stopUpdatingLocation()
        manager = nil
        cityNameTask?.cancel()
        cityNameTask = nil
        locationRequested = false
        locating = false
    }

    private func handleAuthorization(_ manager: CLLocationManager) {
        guard networkAllowed, self.manager === manager else { return }
        switch manager.authorizationStatus {
        case .authorizedAlways:
            if locating && !locationRequested {
                locationRequested = true
                manager.requestLocation()
            }
        case .denied, .restricted:
            revokeLocation()
        case .notDetermined:
            if store.config.weatherDevicePlace != nil { revokeLocation() }
        @unknown default: break
        }
    }

    private func revokeLocation() {
        cancelLocationLookup()
        if store.config.weatherDevicePlace != nil { store.config.weatherDevicePlace = nil }
        locationIssue = .denied
        updatePlace()
    }

    private func cityName(for place: WeatherPlace) async -> String? {
        let location = CLLocation(latitude: place.latitude, longitude: place.longitude)
        let locale = Locale(identifier: tx("en", "es"))
        if #available(macOS 26.0, *) {
            guard let lookup = MKReverseGeocodingRequest(location: location) else { return nil }
            lookup.preferredLocale = locale
            return try? await lookup.mapItems.first?.addressRepresentations?.cityName
        }
        return try? await CLGeocoder().reverseGeocodeLocation(location, preferredLocale: locale).first?.locality
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        MainActor.assumeIsolated { handleAuthorization(manager) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        MainActor.assumeIsolated {
            guard networkAllowed, self.manager === manager, locating, cityNameTask == nil else { return }
            guard let coordinates = locations.last?.coordinate,
                  let rounded = WeatherPlace(name: "", latitude: coordinates.latitude, longitude: coordinates.longitude) else {
                cancelLocationLookup()
                locationIssue = .unavailable
                return
            }
            cityNameTask = Task {
                guard !Task.isCancelled, networkAllowed else { return }
                let name = await cityName(for: rounded)
                guard !Task.isCancelled, networkAllowed, manager.authorizationStatus == .authorizedAlways else { return }
                locationTimeout?.cancel()
                locationTimeout = nil
                store.config.weatherDevicePlace = name.flatMap {
                    WeatherPlace(name: $0, latitude: rounded.latitude, longitude: rounded.longitude)
                } ?? rounded
                cityNameTask = nil
                locating = false
                updatePlace()
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        MainActor.assumeIsolated {
            guard networkAllowed, self.manager === manager, locating else { return }
            if (error as? CLError)?.code == .denied {
                handleAuthorization(manager)
                if !locating { return }
            }
            cancelLocationLookup()
            locationIssue = .unavailable
        }
    }
}
