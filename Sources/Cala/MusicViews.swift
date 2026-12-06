import SwiftUI

struct MusicTrayFace: View {
    @ObservedObject private var service = MusicService.shared
    @Environment(\.themeAccent) private var accent

    var body: some View {
        let playing = service.snapshot.active?.reading.playback == .playing
        Image(systemName: TrayItems.music.symbol).font(.system(size: 14))
            .foregroundStyle(playing ? accent : Color.primary)
            .accessibilityHidden(true)
    }
}

@MainActor
struct MusicPane: View {
    @ObservedObject private var service = MusicService.shared

    @Binding var fullPlayer: Bool
    let availableHeight: CGFloat

    var body: some View {
        Group {
            if fullPlayer && service.snapshot.enabled.contains(.youtubeMusicCala) {
                MusicYouTubePane(client: service.youtubePlayer, availableHeight: availableHeight,
                                 goBack: { fullPlayer = false }, signIn: service.showEmbedded)
            } else {
                widget
            }
        }
        .onChange(of: service.snapshot.enabled) { _, enabled in
            if !enabled.contains(.youtubeMusicCala) { fullPlayer = false }
        }
    }

    private var widget: some View {
        let snapshot = service.snapshot
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(TrayItems.music.title).font(.system(size: 14, weight: .semibold))
                Spacer()
                if snapshot.available.count > 1 {
                    Picker(tx("Music source", "Fuente de música"), selection: Binding(
                        get: { service.snapshot.overrideSource }, set: { service.select($0) }
                    )) {
                        Text(tx("Automatic", "Automática")).tag(nil as MusicSource?)
                        ForEach(snapshot.available) { source in Text(source.title).tag(Optional(source)) }
                    }
                    .labelsHidden().controlSize(.small).fixedSize()
                }
            }
            if let player = snapshot.active {
                playerCard(player)
            } else {
                emptyCard(snapshot)
            }
            let source = snapshot.active?.source ?? snapshot.overrideSource ?? snapshot.idleSource
            if (source == .youtubeMusicCala || snapshot.active == nil) && snapshot.enabled.contains(.youtubeMusicCala) {
                Button(action: openEmbeddedPlayer) {
                    Label(tx("Open player", "Abrir reproductor"), systemImage: "music.note.list")
                        .font(.system(size: 12, weight: .medium))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plainPointer).padding(10).flyoutSection()
            }
            if snapshot.canShowEmbedded {
                embeddedEntry(snapshot.embeddedSession)
            }
            ForEach(snapshot.issues) { issue in
                issueCard(issue)
            }
        }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { _ in
            NotificationCenter.default.post(name: .flyoutRefit, object: nil)
        }
    }

    private func openEmbeddedPlayer() {
        service.prepareEmbeddedPlayer()
        fullPlayer = true
    }

    private func playerCard(_ player: MusicPlayer) -> some View {
        let track = player.reading.track
        let playback = player.reading.playback
        return VStack(spacing: 9) {
            HStack(spacing: 10) {
                artwork(track?.artwork)
                VStack(alignment: .leading, spacing: 3) {
                    if let track {
                        Button {
                            if player.source == .youtubeMusicCala { openEmbeddedPlayer() }
                            else { service.perform(.reveal, on: player.endpoint) }
                        } label: {
                            Text(track.title).font(.system(size: 13, weight: .semibold)).lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }
                        .buttonStyle(.plainPointer)
                        .help(tx("Show player", "Mostrar reproductor"))
                        .disabled(service.acting)
                        if let artist = track.artist {
                            Text(artist).font(.system(size: 11.5)).lineLimit(1).flyoutSecondary()
                        }
                    } else {
                        Text(tx("No track selected", "Ninguna pista seleccionada")).font(.system(size: 13, weight: .medium))
                    }
                    Text("\(player.source.title) · \(status(playback))")
                        .font(.system(size: 11)).lineLimit(1).flyoutTertiary()
                }
                Spacer(minLength: 0)
            }
            if let progress = track?.progress {
                ProgressView(value: progress)
                    .controlSize(.small)
                    .accessibilityLabel(tx("Track progress", "Progreso de la pista"))
            }
            HStack(spacing: 16) {
                control(.previous, "backward.end.fill", tx("Previous track", "Pista anterior"), player)
                control(.toggle, playback == .playing ? "pause.fill" : "play.fill",
                        playback == .playing ? tx("Pause", "Pausar") : tx("Play", "Reproducir"), player)
                control(.next, "forward.end.fill", tx("Next track", "Pista siguiente"), player)
            }
            .disabled(service.acting)
        }
        .padding(12).flyoutSection()
    }

    private func artwork(_ url: URL?) -> some View {
        AsyncImage(url: url) { phase in
            if let image = phase.image {
                image.resizable().scaledToFill()
            } else {
                Image(systemName: "music.note").font(.system(size: 19)).flyoutSecondary()
            }
        }
        .frame(width: 52, height: 52)
        .background(.primary.opacity(0.07))
        .clipShape(.rect(cornerRadius: 7))
        .accessibilityHidden(true)
    }

    private func control(_ action: MusicAction, _ icon: String, _ label: String, _ player: MusicPlayer) -> some View {
        Button { service.perform(action, on: player.endpoint) } label: {
            Image(systemName: icon).font(.system(size: action == .toggle ? 17 : 12, weight: .semibold))
                .frame(width: 34, height: 29).contentShape(Rectangle())
        }
        .buttonStyle(.plainPointer).help(label).accessibilityLabel(label)
    }

    private func emptyCard(_ snapshot: MusicService.Snapshot) -> some View {
        let preferred = snapshot.overrideSource ?? snapshot.idleSource
        let canPlayYouTube = snapshot.available.contains(.youtubeMusicCala)
        let canPlaySpotify = snapshot.enabled.contains(.spotify)
        return VStack(spacing: 8) {
            Text(snapshot.enabled.isEmpty && !snapshot.canShowEmbedded
                 ? tx("Enable a source in Music settings.", "Activa una fuente en los ajustes de Música.")
                 : tx("No music playing", "Sin música en reproducción"))
                .font(.system(size: 12, weight: .medium))
            if preferred == .youtubeMusicCala && canPlayYouTube {
                playButton(tx("Play in YouTube Music", "Reproducir en YouTube Music"), action: service.playEmbedded)
            }
            if canPlaySpotify {
                playButton(tx("Play in Spotify", "Reproducir en Spotify"), action: service.playSpotify)
            }
            if preferred != .youtubeMusicCala && canPlayYouTube {
                playButton(tx("Play in YouTube Music", "Reproducir en YouTube Music"), action: service.playEmbedded)
            }
        }
        .frame(maxWidth: .infinity).padding(12).flyoutSection()
    }

    private func playButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Label(title, systemImage: "play.fill") }
            .buttonStyle(.plainPointer).font(.system(size: 11.5, weight: .medium))
            .disabled(service.acting)
    }

    private func embeddedEntry(_ session: MusicWebSession) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if session == .signedOut {
                Text(tx("You’re signed out of YouTube Music in Cala.", "No has iniciado sesión en YouTube Music dentro de Cala."))
                    .font(.system(size: 11.5)).flyoutSecondary()
            }
            Button(action: service.showEmbedded) {
                Label(session == .signedIn ? tx("Show YouTube Music window", "Mostrar ventana de YouTube Music")
                      : tx("Sign in to YouTube Music", "Iniciar sesión en YouTube Music"),
                      systemImage: "macwindow")
            }
            .buttonStyle(.plainPointer).font(.system(size: 11.5, weight: .medium))
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(10).flyoutSection()
    }

    private func status(_ playback: MusicPlayback) -> String {
        switch playback {
        case .playing: tx("Playing", "En reproducción")
        case .paused: tx("Paused", "En pausa")
        case .stopped: tx("Stopped", "Detenido")
        }
    }

    private func issueCard(_ issue: MusicIssue) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(message(issue)).font(.system(size: 11.5)).flyoutSecondary()
                .fixedSize(horizontal: false, vertical: true)
            if issue.failure == .automationDenied {
                Button(tx("Open Automation settings…", "Abrir ajustes de Automatización…")) {
                    NSWorkspace.shared.open(PermissionKind.automation.settingsURL)
                }
                .buttonStyle(.plainPointer).font(.system(size: 11.5, weight: .medium))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(10).flyoutSection()
    }

    private func message(_ issue: MusicIssue) -> String {
        let app = issue.app?.title ?? MusicSource.youtubeMusicCala.title
        switch issue.failure {
        case .automationDenied:
            return tx("Allow Cala to control \(app) in System Settings → Privacy & Security → Automation.",
                      "Permite que Cala controle \(app) en Ajustes del Sistema → Privacidad y seguridad → Automatización.")
        case .javascriptDisabled:
            return tx("Turn on View > Developer > Allow JavaScript from Apple Events in \(app).",
                      "Activa Ver > Desarrollador > Permitir JavaScript desde Apple Events en \(app).")
        case .unavailable:
            return tx("Reopen the player to control it from Cala.", "Vuelve a abrir el reproductor para controlarlo desde Cala.")
        case .notResponding:
            return tx("\(app) isn’t responding. Wait for it to finish opening, or restart it.",
                      "\(app) no responde. Espera a que termine de abrirse o reinícialo.")
        case .noControl:
            return tx("Use the playback controls in \(app) and try again.", "Usa los controles de reproducción en \(app) y vuelve a intentarlo.")
        case .spotifyMissing:
            return tx("Install Spotify to play music from Cala.", "Instala Spotify para reproducir música desde Cala.")
        case .playerLoadFailed:
            return tx("Show the player to reload YouTube Music.", "Muestra el reproductor para volver a cargar YouTube Music.")
        case .readFailed:
            return tx("Couldn’t reach the player in \(app). Check that it’s responding.",
                      "No se pudo consultar el reproductor en \(app). Comprueba que responda.")
        }
    }
}
