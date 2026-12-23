import SwiftUI

struct MusicSettingsPane: View {
    @ObservedObject var store: ConfigStore

    var body: some View {
        Card {
            SettingRow(title: MusicSource.youtubeMusicCala.title) {
                Toggle(MusicSource.youtubeMusicCala.title, isOn: Binding(
                    get: { store.config.musicEmbeddedEnabled == true },
                    set: { store.config.musicEmbeddedEnabled = $0 }
                )).labelsHidden()
            }
            RowDivider()
            SettingRow(title: tx("Keep player ready", "Mantener reproductor listo"),
                       caption: tx("Load YouTube Music at startup after you sign in.",
                                   "Carga YouTube Music al arrancar Cala después de iniciar sesión.")) {
                Toggle(tx("Keep player ready", "Mantener reproductor listo"), isOn: $store.config.musicEmbeddedKeepReady)
                    .labelsHidden().disabled(store.config.musicEmbeddedEnabled != true)
            }
            RowDivider()
            SettingRow(title: tx("Focus playlist URL", "URL de lista de foco"),
                       caption: tx("Use this playlist when there’s nothing in the YouTube Music queue.",
                                   "Usa esta lista si no hay nada en cola en YouTube Music.")) {
                TextField(tx("Focus playlist URL", "URL de lista de foco"), text: $store.config.musicFocusPlaylist,
                          prompt: Text("https://music.youtube.com/playlist?list=…"))
                    .labelsHidden().textFieldStyle(.roundedBorder).frame(width: 240)
                    .disabled(store.config.musicEmbeddedEnabled != true)
            }
            if !store.config.musicFocusPlaylist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               MusicWebPolicy.focusPlaylist(store.config.musicFocusPlaylist) == nil {
                Text(tx("Enter a YouTube playlist link.", "Introduce un enlace a una lista de YouTube."))
                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding([.horizontal, .bottom], 16)
            }
            if MusicService.isSignedIn(store.config) {
                RowDivider()
                SettingRow(title: tx("Sign out of YouTube Music", "Cerrar sesión en YouTube Music")) {
                    Button(tx("Sign out", "Cerrar sesión")) { MusicService.shared.signOutEmbedded(store: store) }
                }
            }
            RowDivider()
            SettingRow(title: MusicSource.youtubeMusic.title, caption: tx("Browser tab fallback", "Pestaña alternativa")) {
                Toggle(MusicSource.youtubeMusic.title, isOn: $store.config.musicYouTubeEnabled).labelsHidden()
            }
            RowDivider()
            SettingRow(title: tx("Preferred source", "Fuente preferida")) {
                Picker(tx("Preferred source", "Fuente preferida"), selection: $store.config.musicPreferredSource) {
                    Text(tx("Automatic", "Automática")).tag("")
                    ForEach(MusicSource.allCases) { source in Text(source.title).tag(source.rawValue) }
                }
                .labelsHidden().fixedSize()
            }
            if store.config.place(trayMusic) == .hidden {
                RowDivider()
                Text(tx("Move Music to the bar or More in Tray settings to enable it.",
                        "Mueve Música a la barra o a Más en la configuración de Bandeja para activarla."))
                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(16)
            }
        }
    }
}
