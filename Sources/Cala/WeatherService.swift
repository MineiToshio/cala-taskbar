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
    private var locationAuthorization: CLAuthorizationStatus?
    private var requestedAuthorization = false
    private var nextLocationCheck = Date.distantPast
    private var locationTimeout: Task<Void, Never>?
    private var cityNameTask: Task<Void, Never>?
    private var cityNameTimeout: Task<Void, Never>?

    private var networkAllowed: Bool {
        enabled && store.config.place(trayWeather) != .hidden && ModulePlan.effective(store.config.modules).tray
    }

    private var automaticLocationAllowed: Bool {
        networkAllowed && store.config.weatherLocationMode == .automatic
    }

    func start() {
        guard !enabled else { return }
        enabled = true
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.store.config.weatherLocationMode == .automatic {
                    self.refreshLocationIfDue(force: true)
                } else {
                    self.refreshPolicy.reset()
                }
            }
        }
        refreshLocationIfDue()
        updatePlace()
    }

    func stop() {
        enabled = false
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
        forecastTask?.cancel()
        forecastTask = nil
        resetLocation()
    }

    func refreshIfDue(visible: Bool, openingPanel: Bool = false) {
        guard networkAllowed else { return }
        refreshLocationIfDue()
        updatePlace()
        guard visible, !locating, let place, forecastTask == nil, refreshPolicy.isDue(at: .now, openingPanel: openingPanel),
              let url = WeatherAPI.forecastURL(for: place) else { return }
        forecastTask = Task {
            defer { if !Task.isCancelled { forecastTask = nil } }
            guard networkAllowed, place.hasSameCoordinates(as: selectedPlace()) else { return }
            do {
                let result = try await request(WeatherForecast.self, from: url)
                guard !Task.isCancelled, networkAllowed, place.hasSameCoordinates(as: selectedPlace()) else { return }
                forecast = result
                forecastFailed = false
                refreshPolicy.recordSuccess(at: .now)
            } catch {
                guard !Task.isCancelled, networkAllowed, place.hasSameCoordinates(as: selectedPlace()) else { return }
                forecastFailed = true
                refreshPolicy.recordFailure(at: .now)
            }
        }
    }

    func search(query: String, language: String) async throws -> [WeatherGeocoding.City] {
        guard networkAllowed, store.config.weatherLocationMode == .manual,
              let url = WeatherAPI.geocodingURL(query: query, language: language) else {
            throw CancellationError()
        }
        let result = try await request(WeatherGeocoding.self, from: url)
        guard networkAllowed, store.config.weatherLocationMode == .manual else { throw CancellationError() }
        return result.results ?? []
    }

    func selectCity(_ city: WeatherPlace) {
        guard networkAllowed, store.config.weatherLocationMode == .manual else { return }
        store.config.weatherCity = city
        updatePlace()
    }

    func setLocationMode(_ mode: WeatherLocationMode) {
        guard store.config.weatherLocationMode != mode else { return }
        var config = store.config
        config.weatherLocationMode = mode
        if mode == .manual { config.weatherDevicePlace = nil }
        store.config = config
        resetLocation()
        refreshLocationIfDue()
        updatePlace()
    }

    private func selectedPlace() -> WeatherPlace? {
        let config = store.config
        return config.weatherLocationMode.forecastPlace(
            manual: config.weatherCity, device: config.weatherDevicePlace,
            deviceAvailable: manager?.authorizationStatus == .authorizedAlways && locationIssue == nil
        )
    }

    private func updatePlace() {
        let selected = selectedPlace()
        if refreshPolicy.updateLocation(from: place, to: selected) {
            forecastTask?.cancel()
            forecastTask = nil
            forecast = nil
            forecastFailed = false
        }
        if place != selected { place = selected }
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

    private func resetLocation() {
        cancelLocationLookup()
        discardLocationManager()
        requestedAuthorization = false
        locationAuthorization = nil
        nextLocationCheck = .distantPast
        locationIssue = nil
    }

    private func discardLocationManager() {
        manager?.delegate = nil
        manager?.stopUpdatingLocation()
        manager = nil
    }

    private func cancelLocationLookup() {
        locationTimeout?.cancel()
        locationTimeout = nil
        cancelCityNameLookup()
        locating = false
    }

    private func cancelCityNameLookup() {
        cityNameTimeout?.cancel()
        cityNameTimeout = nil
        cityNameTask?.cancel()
        cityNameTask = nil
    }

    private func refreshLocationIfDue(force: Bool = false) {
        guard automaticLocationAllowed, force || (!locating && Date.now >= nextLocationCheck) else { return }
        if locating {
            cancelLocationLookup()
            discardLocationManager()
        }
        handleAuthorization(locationManager(), refresh: true)
    }

    private func handleAuthorization(_ manager: CLLocationManager, refresh: Bool = false) {
        guard automaticLocationAllowed, self.manager === manager else { return }
        let status = manager.authorizationStatus
        guard refresh || status != locationAuthorization else { return }
        locationAuthorization = status
        switch status {
        case .authorizedAlways:
            guard !locating else { return }
            nextLocationCheck = .now.addingTimeInterval(45 * 60)
            locating = true
            locationTimeout = Task {
                do { try await Task.sleep(for: .seconds(15)) }
                catch { return }
                guard !Task.isCancelled, automaticLocationAllowed, self.manager === manager else { return }
                discardLocationManager() // Ignore late callbacks from this one-shot request.
                failLocation(.timedOut)
            }
            manager.requestLocation()
        case .denied, .restricted:
            failLocation(.denied)
        case .notDetermined:
            cancelLocationLookup()
            nextLocationCheck = .distantFuture
            if !requestedAuthorization {
                requestedAuthorization = true
                manager.requestWhenInUseAuthorization()
            }
            updatePlace()
        @unknown default:
            failLocation(.unavailable)
        }
    }

    private func failLocation(_ issue: LocationIssue) {
        cancelLocationLookup()
        if issue == .denied {
            if store.config.weatherDevicePlace != nil { store.config.weatherDevicePlace = nil }
            nextLocationCheck = .distantFuture // The authorization delegate can restart the lookup.
        } else {
            nextLocationCheck = .now.addingTimeInterval(5 * 60)
        }
        locationIssue = issue
        updatePlace()
    }

    private func cityName(for place: WeatherPlace) async -> String? {
        let location = CLLocation(latitude: place.latitude, longitude: place.longitude)
        let locale = Locale(identifier: tx("en", "es"))
        if #available(macOS 26.0, *) {
            guard let lookup = MKReverseGeocodingRequest(location: location) else { return nil }
            lookup.preferredLocale = locale
            return await withTaskCancellationHandler {
                try? await lookup.mapItems.first?.addressRepresentations?.cityName
            } onCancel: {
                Task { @MainActor in lookup.cancel() }
            }
        }
        let lookup = CLGeocoder()
        return await withTaskCancellationHandler {
            try? await lookup.reverseGeocodeLocation(location, preferredLocale: locale).first?.locality
        } onCancel: {
            Task { @MainActor in lookup.cancelGeocode() }
        }
    }

    private func finishLocation(with place: WeatherPlace, manager: CLLocationManager) {
        guard automaticLocationAllowed, self.manager === manager, locating,
              manager.authorizationStatus == .authorizedAlways else { return }
        cancelLocationLookup()
        if store.config.weatherDevicePlace != place { store.config.weatherDevicePlace = place }
        locationIssue = nil
        updatePlace()
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        MainActor.assumeIsolated { handleAuthorization(manager) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        MainActor.assumeIsolated {
            guard automaticLocationAllowed, self.manager === manager, locating, cityNameTask == nil,
                  manager.authorizationStatus == .authorizedAlways else { return }
            locationTimeout?.cancel()
            locationTimeout = nil
            guard let location = locations.last, location.horizontalAccuracy >= 0,
                  let rounded = WeatherPlace(name: "", latitude: location.coordinate.latitude,
                                             longitude: location.coordinate.longitude) else {
                failLocation(.unavailable)
                return
            }
            if let previous = store.config.weatherDevicePlace, !previous.name.isEmpty,
               previous.hasSameCoordinates(as: rounded) {
                finishLocation(with: previous, manager: manager)
                return
            }
            cityNameTimeout = Task {
                do { try await Task.sleep(for: .seconds(5)) }
                catch { return }
                guard !Task.isCancelled else { return }
                finishLocation(with: rounded, manager: manager)
            }
            cityNameTask = Task {
                guard !Task.isCancelled, automaticLocationAllowed,
                      manager.authorizationStatus == .authorizedAlways else { return }
                let name = await cityName(for: rounded)
                guard !Task.isCancelled else { return }
                let place = name.flatMap {
                    WeatherPlace(name: $0, latitude: rounded.latitude, longitude: rounded.longitude)
                } ?? rounded
                finishLocation(with: place, manager: manager)
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        MainActor.assumeIsolated {
            guard automaticLocationAllowed, self.manager === manager, locating else { return }
            if manager.authorizationStatus != .authorizedAlways {
                handleAuthorization(manager)
            } else if cityNameTask == nil {
                failLocation((error as? CLError)?.code == .denied ? .denied : .unavailable)
            }
        }
    }
}
