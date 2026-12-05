import SwiftUI

struct MusicSettingsPane: View {
    @ObservedObject var store: ConfigStore

    var body: some View {
        Card {
            SettingRow(title: MusicSource.spotify.title) {
                Toggle(MusicSource.spotify.title, isOn: $store.config.musicSpotifyEnabled).labelsHidden()
            }
            RowDivider()
            SettingRow(title: MusicSource.youtubeMusic.title,
                       caption: tx("In Google Chrome or Brave", "En Google Chrome o Brave")) {
                Toggle(MusicSource.youtubeMusic.title, isOn: $store.config.musicYouTubeEnabled).labelsHidden()
            }
            if store.config.place(trayMusic) == .hidden {
                RowDivider()
                Text(tx("Move Music to the bar or More in Tray settings to enable it.",
                        "Mueve Música a la barra o a Más en los ajustes de Bandeja para activarla."))
                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(16)
            }
        }
    }
}
