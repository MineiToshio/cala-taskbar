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
    @Published private(set) var waitingForLocationPermission = false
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
    private var policy = WeatherLocationPolicy()
    private var wakeObserver: NSObjectProtocol?
    private var manager: CLLocationManager?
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
                self?.refreshAfterWake()
            }
        }
        if automaticLocationAllowed { updateAuthorization(from: locationManager()) }
        updatePlace()
    }

    func stop() {
        enabled = false
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
        cancelForecastRequest()
        resetLocation()
    }

    private func refreshAfterWake() {
        guard networkAllowed else { return }
        cancelForecastRequest()
        policy.resetForWake()
        refreshLocationIfDue(visible: false, forced: true)
    }

    func refreshIfDue(visible: Bool, openingPanel: Bool = false) {
        guard networkAllowed else { return }
        refreshLocationIfDue(visible: visible)
        updatePlace()
        guard visible, !locating, let place, forecastTask == nil, policy.forecast.isDue(at: .now, openingPanel: openingPanel),
              let url = WeatherAPI.forecastURL(for: place) else { return }
        forecastTask = Task {
            defer { if !Task.isCancelled { forecastTask = nil } }
            guard networkAllowed, place.hasSameCoordinates(as: selectedPlace()) else { return }
            do {
                let result = try await request(WeatherForecast.self, from: url)
                guard !Task.isCancelled, networkAllowed, place.hasSameCoordinates(as: selectedPlace()) else { return }
                forecast = result
                forecastFailed = false
                policy.forecast.recordSuccess(at: .now)
            } catch {
                guard !Task.isCancelled, networkAllowed, place.hasSameCoordinates(as: selectedPlace()) else { return }
                forecastFailed = true
                policy.forecast.recordFailure(at: .now)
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
        if automaticLocationAllowed { updateAuthorization(from: locationManager()) }
        updatePlace()
    }

    private func selectedPlace() -> WeatherPlace? {
        let config = store.config
        return policy.forecastPlace(mode: config.weatherLocationMode, manual: config.weatherCity, device: config.weatherDevicePlace)
    }

    private func updatePlace() {
        let selected = selectedPlace()
        if policy.forecast.updateLocation(from: place, to: selected) {
            cancelForecastRequest()
            forecast = nil
            forecastFailed = false
        }
        if place != selected { place = selected }
    }

    private func cancelForecastRequest() {
        forecastTask?.cancel()
        forecastTask = nil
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
        policy.resetLocation()
        waitingForLocationPermission = false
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

    private func refreshLocationIfDue(visible: Bool, forced: Bool = false) {
        guard automaticLocationAllowed, forced || !locating,
              policy.shouldCheckLocation(mode: store.config.weatherLocationMode, at: .now, visible: visible, forced: forced) else { return }
        if locating {
            cancelLocationLookup()
            discardLocationManager()
        }
        let manager = locationManager()
        updateAuthorization(from: manager)
        if policy.authorization == .unknown { failLocation(.unavailable) }
        guard policy.authorization == .authorized else { return }
        locating = true
        locationTimeout = Task {
            do { try await Task.sleep(for: .seconds(15)) }
            catch { return }
            guard !Task.isCancelled, automaticLocationAllowed, self.manager === manager else { return }
            discardLocationManager() // Ignore late callbacks from this one-shot request.
            failLocation(.timedOut)
            updateAuthorization(from: locationManager()) // Keep observing permission changes during backoff.
        }
        manager.requestLocation()
    }

    private func updateAuthorization(from manager: CLLocationManager) {
        guard automaticLocationAllowed, self.manager === manager else { return }
        switch manager.authorizationStatus {
        case .authorizedAlways: applyAuthorization(.authorized)
        case .denied, .restricted: applyAuthorization(.denied)
        case .notDetermined: applyAuthorization(.waiting)
        @unknown default: applyAuthorization(.unknown)
        }
    }

    private func applyAuthorization(_ status: WeatherLocationPolicy.Authorization) {
        guard policy.updateAuthorization(status) else { return }
        waitingForLocationPermission = status == .waiting
        switch status {
        case .authorized:
            if locationIssue == .denied { locationIssue = nil }
            updatePlace()
        case .waiting:
            cancelLocationLookup()
            locationIssue = nil
            updatePlace()
            manager?.requestWhenInUseAuthorization()
        case .denied:
            cancelLocationLookup()
            if store.config.weatherDevicePlace != nil { store.config.weatherDevicePlace = nil }
            locationIssue = .denied
            updatePlace()
        case .unknown:
            cancelLocationLookup()
            updatePlace()
        }
    }

    private func failLocation(_ issue: LocationIssue) {
        cancelLocationLookup()
        policy.recordLocationFailure(at: .now)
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
        policy.recordLocationSuccess(at: .now)
        if store.config.weatherDevicePlace != place { store.config.weatherDevicePlace = place }
        locationIssue = nil
        updatePlace()
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        MainActor.assumeIsolated { updateAuthorization(from: manager) }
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
            let stable = rounded.stabilized(against: store.config.weatherDevicePlace)
            if !stable.name.isEmpty {
                finishLocation(with: stable, manager: manager)
                return
            }
            cityNameTimeout = Task {
                do { try await Task.sleep(for: .seconds(5)) }
                catch { return }
                guard !Task.isCancelled else { return }
                finishLocation(with: stable, manager: manager)
            }
            cityNameTask = Task {
                guard !Task.isCancelled, automaticLocationAllowed,
                      manager.authorizationStatus == .authorizedAlways else { return }
                let name = await cityName(for: stable)
                guard !Task.isCancelled else { return }
                let place = name.flatMap {
                    WeatherPlace(name: $0, latitude: stable.latitude, longitude: stable.longitude)
                } ?? stable
                finishLocation(with: place, manager: manager)
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        MainActor.assumeIsolated {
            guard automaticLocationAllowed, self.manager === manager, locating else { return }
            if manager.authorizationStatus != .authorizedAlways {
                updateAuthorization(from: manager)
            } else if (error as? CLError)?.code == .denied {
                applyAuthorization(.denied)
            } else if cityNameTask == nil {
                failLocation(.unavailable)
            }
        }
    }
}
