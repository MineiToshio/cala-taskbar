import SwiftUI

struct WeatherSettingsPane: View {
    @ObservedObject var store: ConfigStore
    @ObservedObject private var service = WeatherService.shared
    @Environment(\.settingsSnapshot) private var snapshot
    @State private var query = ""
    @State private var searchID: UUID?
    @State private var results: [WeatherGeocoding.City] = []
    @State private var searchStatus: SearchStatus = .idle

    private enum SearchStatus { case idle, searching, empty, failed }

    private var searchTerm: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var locationMode: WeatherLocationMode { store.config.weatherLocationMode }

    private var setupHint: String? {
        let modules = snapshot?.modules ?? store.config.modules
        if !modules.bar && !modules.tray {
            return tx("Turn on the Taskbar and Tray in Settings to use Weather.",
                      "Activa la Barra de tareas y la Bandeja en Configuración para usar Clima.")
        }
        if !modules.bar {
            return tx("Turn on the Taskbar in Settings to use Weather.", "Activa la Barra de tareas en Configuración para usar Clima.")
        }
        if !modules.tray {
            return tx("Turn on the Tray in Settings to use Weather.", "Activa la Bandeja en Configuración para usar Clima.")
        }
        if store.config.place(trayWeather) == .hidden {
            return tx("Move Weather to the bar or More in Tray settings to enable it.",
                      "Mueve Clima a la barra o a Más en la configuración de Bandeja para activarlo.")
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            weatherCard
            Text(LocalizedStringKey(tx(
                "Weather data: [Open-Meteo](https://open-meteo.com/) ([CC BY 4.0](https://creativecommons.org/licenses/by/4.0/))",
                "Datos meteorológicos: [Open-Meteo](https://open-meteo.com/) ([CC BY 4.0](https://creativecommons.org/licenses/by/4.0/))"
            )))
            .font(.caption).foregroundStyle(.secondary).padding(.leading, 4)
        }
        .task(id: searchID) {
            guard let searchID else { return }
            await search(searchTerm, id: searchID)
        }
        .onChange(of: service.enabled) { _, enabled in
            if !enabled { clearSearch() }
        }
        .onChange(of: locationMode) { _, _ in clearSearch() }
    }

    private var weatherCard: some View {
        Card {
            SettingRow(title: tx("Temperature unit", "Unidad de temperatura")) {
                Picker(tx("Temperature unit", "Unidad de temperatura"), selection: $store.config.weatherUnit) {
                    Text(WeatherUnit.celsius.symbol).tag(WeatherUnit.celsius)
                    Text(WeatherUnit.fahrenheit.symbol).tag(WeatherUnit.fahrenheit)
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 110)
            }
            RowDivider()
            SettingRow(title: tx("Location", "Ubicación")) {
                Picker(tx("Location", "Ubicación"), selection: Binding(get: { locationMode }, set: service.setLocationMode)) {
                    Text(tx("Automatic (this Mac)", "Automática (este Mac)")).tag(WeatherLocationMode.automatic)
                    Text(tx("Choose a city", "Elegir una ciudad")).tag(WeatherLocationMode.manual)
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 300)
            }
            if setupHint != nil || service.place != nil || service.locating || service.waitingForLocationPermission ||
                service.locationIssue != nil || locationMode == .manual {
                RowDivider()
                locationDetails.padding(16)
            }
        }
    }

    private var locationDetails: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let setupHint {
                Text(setupHint).foregroundStyle(.secondary)
            } else if let name = service.place?.displayName {
                Text(tx("Forecast for \(name)", "Pronóstico para \(name)")).fontWeight(.medium)
            }
            if let issue = service.locationIssue {
                Text(issue.message(fallback: service.place, inSettings: true)).foregroundStyle(.secondary)
                Button(tx("Open Location Services…", "Abrir Localización…")) {
                    PermissionCenter.shared.openSettings(.location)
                }
            } else if service.waitingForLocationPermission {
                Text(tx("Waiting for Location permission…", "Esperando el permiso de ubicación…")).foregroundStyle(.secondary)
            } else if service.locating {
                Text(tx("Getting your approximate location…", "Obteniendo tu ubicación aproximada…")).foregroundStyle(.secondary)
            }
            if locationMode == .manual {
                citySearch.disabled(!service.enabled)
                Link(tx("City data: GeoNames", "Datos de ciudades: GeoNames"), destination: URL(string: "https://www.geonames.org/")!)
                    .font(.caption2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var citySearch: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField(tx("City name", "Nombre de la ciudad"), text: $query,
                          prompt: Text(tx("City name", "Nombre de la ciudad")))
                    .labelsHidden().textFieldStyle(.roundedBorder)
                    .onChange(of: query) { _, _ in clearSearch() }
                    .onSubmit(beginSearch)
                Button(tx("Search", "Buscar"), action: beginSearch)
                    .disabled(searchTerm.count < 2 || searchStatus == .searching)
            }
            switch searchStatus {
            case .idle: EmptyView()
            case .searching: Text(tx("Searching…", "Buscando…"))
            case .empty: Text(tx("No cities found.", "No se encontraron ciudades."))
            case .failed: Text(tx("Couldn’t search for cities. Try again.", "No se pudo buscar ciudades. Vuelve a intentarlo."))
            }
            ForEach(results) { city in
                if let place = city.place {
                    Button {
                        service.selectCity(place)
                        query = ""
                        clearSearch()
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(city.name)
                                if !city.region.isEmpty { Text(city.region).font(.caption).foregroundStyle(.secondary) }
                            }
                            Spacer()
                        }
                        .padding(6).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
        }
    }

    private func beginSearch() {
        guard service.enabled, locationMode == .manual, searchTerm.count >= 2, searchStatus != .searching else { return }
        results = []
        searchStatus = .searching
        searchID = UUID()
    }

    private func clearSearch() {
        searchID = nil
        searchStatus = .idle
        results = []
    }

    private func search(_ term: String, id: UUID) async {
        defer { if !Task.isCancelled, searchID == id { searchID = nil } }
        do {
            let matches = try await service.search(query: term, language: tx("en", "es"))
            guard !Task.isCancelled, searchID == id, term == searchTerm else { return }
            results = matches
            searchStatus = matches.isEmpty ? .empty : .idle
        } catch {
            guard !Task.isCancelled, searchID == id, term == searchTerm else { return }
            searchStatus = .failed
        }
    }
}
