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
    private var usingLocation: Bool { service.locating || store.config.weatherDevicePlace != nil }

    private var setupHint: String? {
        let modules = snapshot?.modules ?? store.config.modules
        if !modules.bar && !modules.tray {
            return tx("Turn on the Taskbar and Tray in Settings to use Weather.",
                      "Activa la Barra de tareas y la Bandeja en Ajustes para usar Clima.")
        }
        if !modules.bar {
            return tx("Turn on the Taskbar in Settings to use Weather.", "Activa la Barra de tareas en Ajustes para usar Clima.")
        }
        if !modules.tray {
            return tx("Turn on the Tray in Settings to use Weather.", "Activa la Bandeja en Ajustes para usar Clima.")
        }
        if store.config.place(trayWeather) == .hidden {
            return tx("Move Weather to the bar or More in Tray settings to search for a city.",
                      "Mueve Clima a la barra o a Más en los ajustes de Bandeja para buscar una ciudad.")
        }
        return nil
    }

    private func locationMessage(_ issue: WeatherService.LocationIssue) -> String {
        switch issue {
        case .denied:
            tx("Location access is off. You can still choose a city.", "El acceso a la ubicación está desactivado. Puedes elegir una ciudad.")
        case .unavailable:
            tx("Couldn’t find your location. You can still choose a city.", "No se pudo obtener tu ubicación. Puedes elegir una ciudad.")
        case .timedOut:
            if let name = service.place?.name {
                tx("Getting your location took too long. Using \(name) instead.",
                   "La búsqueda de tu ubicación tardó demasiado. Se usará \(name).")
            } else {
                tx("Getting your location took too long. Choose a city for the forecast.",
                   "La búsqueda de tu ubicación tardó demasiado. Elige una ciudad para ver el pronóstico.")
            }
        }
    }

    var body: some View {
        Card {
            SettingRow(title: tx("Temperature unit", "Unidad de temperatura")) {
                Picker(tx("Temperature unit", "Unidad de temperatura"), selection: $store.config.weatherUnit) {
                    Text(WeatherUnit.celsius.symbol).tag(WeatherUnit.celsius)
                    Text(WeatherUnit.fahrenheit.symbol).tag(WeatherUnit.fahrenheit)
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 110)
            }
            RowDivider()
            SettingRow(title: tx("Use my location", "Usar mi ubicación"),
                       caption: tx("Cala uses your approximate location once when you turn this on.",
                                   "Cala usa tu ubicación aproximada una sola vez al activar esta opción.")) {
                Toggle(tx("Use my location", "Usar mi ubicación"),
                       isOn: Binding(get: { usingLocation }, set: service.setUseMyLocation))
                    .labelsHidden().toggleStyle(.switch).disabled(!service.enabled)
            }
            RowDivider()
            citySearch.padding(16)
        }
        .task(id: searchID) {
            guard let searchID else { return }
            await search(searchTerm, id: searchID)
        }
        .onChange(of: service.enabled) { _, enabled in
            if !enabled { clearSearch() }
        }
    }

    private var citySearch: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let name = service.place?.name, !name.isEmpty {
                Text(tx("Forecast for \(name)", "Pronóstico para \(name)")).fontWeight(.medium)
            }
            if service.locating {
                Text(tx("Getting your approximate location…", "Obteniendo tu ubicación aproximada…")).foregroundStyle(.secondary)
            } else if let issue = service.locationIssue {
                Text(locationMessage(issue)).foregroundStyle(.secondary)
            }
            if let setupHint {
                Text(setupHint).foregroundStyle(.secondary)
            }
            HStack {
                TextField(tx("City name", "Nombre de la ciudad"), text: $query,
                          prompt: Text(tx("City name", "Nombre de la ciudad")))
                    .labelsHidden().textFieldStyle(.roundedBorder)
                    .onChange(of: query) { _, _ in clearSearch() }
                    .onSubmit(beginSearch)
                Button(tx("Search", "Buscar"), action: beginSearch)
                    .disabled(searchTerm.count < 2 || searchStatus == .searching)
            }
            .disabled(!service.enabled)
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
            Link(tx("City data: GeoNames", "Datos de ciudades: GeoNames"), destination: URL(string: "https://www.geonames.org/")!)
                .font(.caption2)
        }
    }

    private func beginSearch() {
        guard service.enabled, searchTerm.count >= 2, searchStatus != .searching else { return }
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
