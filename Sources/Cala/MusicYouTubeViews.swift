import SwiftUI

@MainActor
struct MusicYouTubePane: View {
    private enum Segment: String, CaseIterable {
        case library, search, queue

        var title: String {
            switch self {
            case .library: tx("Library", "Biblioteca")
            case .search: tx("Search", "Buscar")
            case .queue: tx("Queue", "Cola")
            }
        }

        var icon: String {
            switch self {
            case .library: "books.vertical"
            case .search: "magnifyingglass"
            case .queue: "list.bullet"
            }
        }
    }

    private struct LoadKey: Equatable {
        let scope: String?
        let collection: YTMCollection?
        let cursor: String?
        let revision: Int
    }

    private struct MixLoadKey: Equatable {
        let scope: String?
        let revision: Int
    }

    let client: MusicYouTubeClient
    let availableHeight: CGFloat
    let goBack: () -> Void
    let signIn: () -> Void

    @Environment(\.themeAccent) private var accent
    @State private var snapshot = YTMSnapshot()
    @State private var connectionMisses = 0
    @State private var segment = Segment.library
    @State private var detail: YTMPlaylist?
    @State private var query = ""
    @State private var playlists: [YTMPlaylist] = []
    @State private var tracks: [YTMPlaylistItem] = []
    @State private var songs: [YTMTrack] = []
    @State private var mixes = YTMMixPages()
    @State private var cursor: YTMCursor?
    @State private var requestedCursor: YTMCursor?
    @State private var revision = 0
    @State private var loading = false
    @State private var loaded = false
    @State private var loadError: YTMError?
    @State private var controlError: YTMError?
    @State private var action: Task<Void, Never>?
    @State private var pendingSeek: Task<Void, Never>?
    @State private var pendingVolume: Task<Void, Never>?
    @State private var seekDraft: Double?
    @State private var volumeDraft: Double?
    @State private var seeking = false
    @State private var adjustingVolume = false

    private var collection: YTMCollection? {
        switch segment {
        case .library: return detail.map { YTMCollection.playlist($0.id) } ?? .library
        case .search:
            let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : .search(text, .songs)
        case .queue: return nil
        }
    }

    private var key: LoadKey {
        LoadKey(scope: snapshot.scope, collection: collection, cursor: requestedCursor?.opaque, revision: revision)
    }

    private var mixKey: MixLoadKey {
        MixLoadKey(scope: collection == .library ? snapshot.scope : nil, revision: mixes.revision)
    }

    private var signedOut: Bool {
        if snapshot.session == .signedOut { return true }
        if case .sessionExpired? = loadError { return true }
        if case .sessionExpired? = mixes.error { return true }
        if case .sessionExpired? = controlError { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                icon("chevron.left", tx("Back to Music", "Volver a Música"), size: 12, action: goBack)
                Text(tx("Now playing", "Ahora suena")).font(.system(size: 17, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                badge(playbackStatus, active: snapshot.playing == true)
            }
            playerCard
            segments
            if let controlError, !signedOut {
                HStack(spacing: 8) {
                    Text(message(controlError)).font(.system(size: 11)).flyoutSecondary().lineLimit(2)
                    Spacer(minLength: 0)
                    actionLink(tx("Refresh", "Actualizar")) { run {} }
                }
                .padding(.horizontal, 5)
            }
            content.frame(minHeight: 78)
        }
        .task { await observe() }
        .task(id: key) { await load(key) }
        .task(id: mixKey) { await loadMixes(mixKey) }
        .onChange(of: query) { _, _ in if segment == .search { resetContent() } }
        .onDisappear {
            action?.cancel()
            pendingSeek?.cancel()
            pendingVolume?.cancel()
        }
    }

    private var playbackStatus: String {
        if snapshot.playing == true { return tx("Playing", "En reproducción") }
        if snapshot.track != nil { return tx("Paused", "En pausa") }
        return tx("Stopped", "Detenido")
    }

    private var playerCard: some View {
        let track = snapshot.track
        let liked = track?.rating == .like
        let duration = snapshot.duration ?? 0
        let position = seekDraft ?? snapshot.position ?? 0
        let volume = volumeDraft ?? snapshot.volume ?? 0
        return VStack(spacing: 7) {
            HStack(spacing: 10) {
                artwork(track?.artwork, icon: "music.note", size: 54)
                trackText(track?.title ?? tx("No track selected", "Ninguna pista seleccionada"),
                          subtitle: track?.artists.map(\.name).joined(separator: ", "), size: 14)
                Spacer(minLength: 3)
                icon(liked ? "heart.fill" : "heart", liked ? tx("Remove like", "Quitar Me gusta") : tx("Like", "Me gusta"),
                     active: liked, size: 16) {
                    guard let id = track?.videoID, let scope = snapshot.scope else { return }
                    run {
                        try await client.rateCurrent(liked ? .neutral : .like, videoID: id, accountScope: scope)
                        if detail?.id == "LM" { resetContent() }
                    }
                }
                .disabled(action != nil || track?.videoID == nil || signedOut)
            }
            HStack(spacing: 7) {
                clock(position)
                Slider(value: Binding(get: { min(max(0, position), max(1, duration)) },
                                     set: { changeSeek($0) }), in: 0...max(1, duration), onEditingChanged: { editing in
                    seeking = editing
                    if editing { pendingSeek?.cancel() }
                    else { commitSeek() }
                })
                .controlSize(.small).disabled(duration <= 0 || track?.videoID == nil || action != nil)
                .accessibilityLabel(tx("Track progress", "Progreso de la pista"))
                .accessibilityValue(time(position))
                clock(duration)
            }
            HStack(spacing: 5) {
                HStack(spacing: 4) {
                    icon("shuffle", tx("Shuffle queue", "Mezclar cola")) { run { try await client.shuffleQueue() } }
                        .disabled(!snapshot.canShuffle)
                    icon("backward.end.fill", tx("Previous track", "Pista anterior")) {
                        run { try await client.skipBackward() }
                    }
                    .disabled(track == nil)
                    icon(snapshot.playing == true ? "pause.fill" : "play.fill",
                         snapshot.playing == true ? tx("Pause", "Pausar") : tx("Play", "Reproducir"), size: 19) {
                        let playing = snapshot.playing != true
                        run { try await client.setPlaying(playing) }
                    }
                    .disabled(track == nil)
                    icon("forward.end.fill", tx("Next track", "Pista siguiente")) { run { try await client.skipForward() } }
                        .disabled(track == nil)
                    let mode = snapshot.repeatMode
                    icon(mode == .one ? "repeat.1" : "repeat", repeatLabel(mode), active: mode != nil && mode != .off) {
                        guard let mode else { return }
                        let next: YTMRepeat = mode == .off ? .all : (mode == .all ? .one : .off)
                        run { try await client.setRepeat(next) }
                    }
                    .disabled(mode == nil)
                }
                Spacer(minLength: 2)
                Image(systemName: snapshot.isMuted == true || volume == 0 ? "speaker.slash" : "speaker.wave.2")
                    .font(.system(size: 10)).flyoutSecondary().accessibilityHidden(true)
                Slider(value: Binding(get: { volume }, set: { changeVolume($0) }), in: 0...1, onEditingChanged: { editing in
                    adjustingVolume = editing
                    if editing { pendingVolume?.cancel() }
                    else { commitVolume() }
                })
                .controlSize(.small).frame(width: 62)
                .disabled(snapshot.volume == nil)
                .accessibilityLabel(tx("Volume", "Volumen"))
            }
            .disabled(action != nil)
        }
        .padding(11).flyoutSection()
    }

    private var segments: some View {
        HStack(spacing: 3) {
            ForEach(Segment.allCases, id: \.self) { tab in
                Button {
                    guard segment != tab else { return }
                    segment = tab
                    detail = nil
                    resetContent()
                } label: {
                    Label(tab.title, systemImage: tab.icon)
                        .font(.system(size: 11.5, weight: .medium))
                        .frame(maxWidth: .infinity, minHeight: 23)
                        .background(segment == tab ? accent.opacity(0.16) : .clear, in: .rect(cornerRadius: 6))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plainPointer)
                .accessibilityAddTraits(segment == tab ? .isSelected : [])
            }
        }
        .padding(3).flyoutSection()
    }

    @ViewBuilder private var content: some View {
        if signedOut {
            VStack(alignment: .leading, spacing: 8) {
                Text(tx("Sign in to see your YouTube Music library.", "Inicia sesión para ver tu biblioteca de YouTube Music."))
                    .font(.system(size: 12)).flyoutSecondary()
                actionLink(tx("Sign in", "Iniciar sesión"), action: signIn)
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(10)
        } else if snapshot.scope == nil {
            if connectionMisses >= 6 {
                VStack(alignment: .leading, spacing: 7) {
                    empty(tx("Couldn’t reach YouTube Music.", "No se pudo conectar con YouTube Music."))
                    actionLink(tx("Retry", "Reintentar")) {
                        connectionMisses = 0
                        client.recover()
                    }
                    if snapshot.session != .signedIn {
                        actionLink(tx("Open sign-in", "Abrir inicio de sesión"), action: signIn)
                    }
                }
            } else {
                loadingLine
            }
        } else {
            VStack(alignment: .leading, spacing: 7) {
                contentHeading
                if segment == .search { searchField }
                if segment == .queue {
                    queueContent
                } else if collection == nil {
                    empty(tx("Enter a song or artist to search.", "Escribe una canción o un artista para buscar."))
                } else {
                    collectionContent
                }
            }
            .padding(.horizontal, 2)
        }
    }

    private var contentHeading: some View {
        HStack(spacing: 6) {
            if detail != nil {
                icon("chevron.left", tx("Back to your playlists", "Volver a tus listas"), size: 11) {
                    detail = nil
                    resetContent()
                }
            }
            Text(heading).font(.system(size: 13.5, weight: .semibold)).lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            if segment == .queue, let queue = snapshot.queue {
                let rows = YTMQueue.currentAndUpcoming(queue, from: snapshot.queueSelectedIndex)
                let count = rows.count - (rows.first?.isCurrent == true ? 1 : 0)
                countText(tx("\(count) up next", "\(count) en espera"))
            } else if let count = detail?.trackCount ?? (detail != nil && loaded && cursor == nil ? tracks.count : nil) {
                countText(songCount(count))
            } else if segment == .library, detail == nil, loaded, cursor == nil {
                let labels = YTMPlaylist.countLabels(playlists.count)
                countText(tx(labels.english, labels.spanish))
            } else if segment == .search, loaded, cursor == nil {
                countText(songCount(songs.count))
            }
        }
    }

    private var heading: String {
        switch segment {
        case .library: detail?.title ?? tx("Your playlists", "Tus listas")
        case .search: tx("Find songs", "Buscar canciones")
        case .queue: tx("Play queue", "Cola de reproducción")
        }
    }

    private var searchField: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").font(.system(size: 11)).flyoutSecondary()
            TextField(tx("Song or artist", "Canción o artista"), text: $query)
                .textFieldStyle(.plain).font(.system(size: 12))
                .accessibilityLabel(tx("Song or artist", "Canción o artista"))
            if !query.isEmpty {
                icon("xmark.circle.fill", tx("Clear search", "Borrar búsqueda"), size: 11) { query = "" }
            }
        }
        .padding(.horizontal, 8).frame(height: 30).flyoutSection()
    }

    @ViewBuilder private var collectionContent: some View {
        let hasRows = detail != nil ? !tracks.isEmpty : (segment == .search ? !songs.isEmpty : !playlists.isEmpty)
        if collection == .library {
            list {
                ForEach(playlists) { playlistRow($0) }
                if playlists.isEmpty && loaded && cursor == nil && loadError == nil {
                    empty(tx("No playlists found.", "No se encontraron listas."))
                }
                loadFooter
                mixSection
            }
        } else if hasRows {
            list {
                if segment == .search {
                    ForEach(Array(songs.enumerated()), id: \.offset) { _, track in
                        songRow(track, play: { if let id = track.videoID { run { try await client.play(.track(videoID: id)) } } })
                    }
                } else if let detail {
                    ForEach(tracks, id: \.sourceIndex) { item in
                        songRow(item.track, play: {
                            run { try await client.play(.playlist(id: detail.id, sourceIndex: item.sourceIndex)) }
                        })
                    }
                }
                loadFooter
            }
        } else if loading || (!loaded && loadError == nil) {
            loadingLine
        } else if loadError != nil {
            loadFooter
        } else {
            empty(detail != nil ? tx("This playlist is empty.", "Esta lista está vacía.")
                  : tx("No songs found.", "No se encontraron canciones."))
            loadFooter
        }
    }

    @ViewBuilder private var mixSection: some View {
        let mainIDs = Set(playlists.map(\.id))
        let visible = mixes.items.filter { !mainIDs.contains($0.id) }
        if !visible.isEmpty || mixes.next != nil || mixes.error != nil || mixes.loading {
            Text(tx("Mixes for you", "Mixes para ti"))
                .font(.system(size: 11, weight: .semibold)).flyoutSecondary().padding(.top, 7)
            ForEach(visible) { playlistRow($0) }
            if let error = mixes.error {
                Text(message(error)).font(.system(size: 11.5)).flyoutSecondary()
                actionLink(tx("Retry mixes", "Reintentar mixes")) { mixes.retry() }.padding(.vertical, 5)
            } else if mixes.loading {
                loadingLine
            } else if mixes.next != nil {
                actionLink(tx("Load more mixes", "Cargar más mixes")) { mixes.loadMore() }.padding(.vertical, 8)
            }
        }
    }

    @ViewBuilder private var loadFooter: some View {
        if let loadError {
            VStack(alignment: .leading, spacing: 5) {
                Text(message(loadError)).font(.system(size: 11.5)).flyoutSecondary()
                actionLink(tx("Retry", "Reintentar")) { revision += 1 }
            }.padding(.vertical, 5)
        } else if loading {
            loadingLine
        } else if let cursor {
            actionLink(tx("Load more", "Cargar más")) { requestedCursor = cursor }
                .padding(.vertical, 8)
        }
    }

    @ViewBuilder private var queueContent: some View {
        let queue = snapshot.queue ?? []
        let upcoming = YTMQueue.currentAndUpcoming(queue, from: snapshot.queueSelectedIndex)
        let suggestions = queue.filter { $0.index == nil }
        if !upcoming.isEmpty || !suggestions.isEmpty {
            list {
                let nextIndex = snapshot.queueSelectedIndex.map { $0 + 1 }
                ForEach(upcoming) { item in
                    songRow(item.track, current: item.isCurrent, next: item.index == nextIndex,
                            queueItemID: item.id, play: {
                        run { try await client.jump(to: item.id) }
                    })
                }
                if !suggestions.isEmpty {
                    Text(tx("Suggested by YouTube Music", "Sugerencias de YouTube Music"))
                        .font(.system(size: 11, weight: .semibold)).flyoutSecondary().padding(.top, 7)
                    ForEach(suggestions) { item in
                        songRow(item.track)
                    }
                }
            }
        } else if snapshot.queue == nil && snapshot.track != nil {
            if connectionMisses >= 6 {
                empty(tx("The queue is unavailable.", "La cola no está disponible."))
                actionLink(tx("Retry", "Reintentar")) { connectionMisses = 0 }
            } else { loadingLine }
        } else {
            empty(tx("The queue is empty.", "La cola está vacía."))
        }
    }

    private func list<Content: View>(@ViewBuilder _ rows: () -> Content) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2, content: rows)
                .padding(.trailing, 4)
        }
        .frame(height: min(max(62, availableHeight - 300), 276))
        .defaultScrollAnchor(.top)
        .id(detail?.id ?? segment.rawValue)
    }

    private func playlistRow(_ playlist: YTMPlaylist) -> some View {
        Button {
            detail = playlist
            resetContent()
        } label: {
            HStack(spacing: 8) {
                artwork(playlist.artwork, icon: playlist.kind == .liked ? "heart.fill" : "music.note.list", size: 32)
                trackText(playlist.title, subtitle: playlist.author, size: 12)
                Spacer(minLength: 3)
                if let count = playlist.trackCount { countText(songCount(count)) }
                Image(systemName: "chevron.right").font(.system(size: 9)).flyoutSecondary()
            }
            .padding(.horizontal, 4).frame(minHeight: 40).contentShape(Rectangle())
        }
        .buttonStyle(.plainPointer)
        .accessibilityLabel(tx("Open \(playlist.title)", "Abrir \(playlist.title)"))
    }

    private func songRow(_ track: YTMTrack, current: Bool = false, next: Bool = false,
                         queueItemID: String? = nil, play: (() -> Void)? = nil) -> some View {
        HStack(spacing: 7) {
            artwork(track.artwork, icon: current ? "waveform" : "music.note", size: 32)
            trackText(track.title, subtitle: track.isPlayable ? track.artists.map(\.name).joined(separator: ", ")
                      : tx("Unavailable", "No disponible"), size: 12)
            Spacer(minLength: 2)
            if current {
                badge(tx("Current", "Actual"), active: true)
            } else {
                if next { badge(tx("Next", "Siguiente"), active: true) }
                else if let duration = track.duration { clock(duration) }
                if let play {
                    icon("play.fill", tx("Play \(track.title)", "Reproducir \(track.title)"), size: 11, action: play)
                        .disabled(!track.isPlayable || action != nil)
                }
                if let id = track.videoID, track.isPlayable {
                    icon("text.badge.plus", tx("Play next: \(track.title)", "Reproducir a continuación: \(track.title)"),
                         size: 12) {
                        run {
                            if let queueItemID { try await client.promote(queueItemID: queueItemID) }
                            else { try await client.playNext(videoID: id) }
                        }
                    }
                        .disabled(action != nil)
                }
            }
        }
        .padding(.horizontal, 4).frame(minHeight: 40)
        .background(current ? accent.opacity(0.15) : .clear, in: .rect(cornerRadius: 7))
    }

    private func artwork(_ url: URL?, icon symbol: String, size: CGFloat) -> some View {
        AsyncImage(url: url) { phase in
            if let image = phase.image { image.resizable().scaledToFill() }
            else { Image(systemName: symbol).font(.system(size: size * 0.38)).flyoutSecondary() }
        }
        .frame(width: size, height: size).background(.primary.opacity(0.07))
        .clipShape(.rect(cornerRadius: 7)).accessibilityHidden(true)
    }

    private func trackText(_ title: String, subtitle: String?, size: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: size, weight: .medium)).lineLimit(size > 12 ? 2 : 1)
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle).font(.system(size: 11)).lineLimit(1).flyoutSecondary()
            }
        }
    }

    private func icon(_ symbol: String, _ label: String, active: Bool = false, size: CGFloat = 13,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: size, weight: .semibold))
                .foregroundStyle(active ? accent : Color.primary)
                .frame(width: size >= 16 ? 30 : 22, height: 25).contentShape(Rectangle())
        }
        .buttonStyle(.plainPointer).help(label).accessibilityLabel(label)
    }

    private func actionLink(_ text: String, action: @escaping () -> Void) -> some View {
        Button(text, action: action).buttonStyle(.plainPointer)
            .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(accent)
    }

    private func badge(_ title: String, active: Bool) -> some View {
        Text(title).font(.system(size: 10.5, weight: .medium)).lineLimit(1)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(active ? accent.opacity(0.15) : .primary.opacity(0.06), in: Capsule())
    }

    private func countText(_ text: String) -> some View {
        Text(text).font(.system(size: 11)).monospacedDigit().lineLimit(1).flyoutTertiary()
    }

    private func clock(_ value: Double) -> some View {
        Text(time(value)).font(.system(size: 10.5)).monospacedDigit().flyoutTertiary()
    }

    private func time(_ value: Double) -> String {
        guard value.isFinite, value >= 0, value < Double(Int.max) else { return "–:––" }
        let value = Int(value)
        return String(format: "%d:%02d", value / 60, value % 60)
    }

    private func songCount(_ count: Int) -> String {
        count == 1 ? tx("1 song", "1 canción") : tx("\(count) songs", "\(count) canciones")
    }

    private func empty(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).flyoutSecondary().padding(.vertical, 7)
    }

    private var loadingLine: some View {
        HStack(spacing: 7) {
            ProgressView().controlSize(.small)
            Text(tx("Loading…", "Cargando…")).font(.system(size: 11.5)).flyoutSecondary()
        }.padding(.vertical, 6)
    }

    private func repeatLabel(_ mode: YTMRepeat?) -> String {
        switch mode {
        case .all: tx("Repeat all", "Repetir toda la cola")
        case .one: tx("Repeat track", "Repetir pista")
        default: tx("Repeat off", "Repetición desactivada")
        }
    }

    private func message(_ error: YTMError) -> String {
        switch error {
        case .rateLimited, .quotaExceeded:
            tx("YouTube Music received too many requests. Try again shortly.", "YouTube Music recibió demasiadas solicitudes. Inténtalo en un momento.")
        case .forbidden:
            tx("YouTube Music denied access.", "YouTube Music denegó el acceso.")
        case .changedSchema, .unsupported:
            tx("YouTube Music didn’t provide the expected controls or data.", "YouTube Music no devolvió los controles o datos esperados.")
        case .staleQueue, .invalidCursor:
            tx("YouTube Music changed. Refresh and try again.", "YouTube Music cambió. Actualiza y vuelve a intentarlo.")
        default:
            tx("Couldn’t complete the request.", "No se pudo completar la solicitud.")
        }
    }

    private func resetContent() {
        tracks = []
        songs = []
        playlists = []
        mixes.reset()
        cursor = nil
        requestedCursor = nil
        loadError = nil
        loaded = false
        loading = false
        revision += 1
    }

    private func observe() async {
        for await update in client.snapshots() {
            if Task.isCancelled { return }
            let misses = update.scope == nil || (update.track != nil && update.queue == nil)
            connectionMisses = misses && update.session != .signedOut ? min(6, connectionMisses + 1) : 0
            if snapshot.scope != update.scope, update.scope != nil || update.session == .signedOut {
                if snapshot.scope != nil { detail = nil }
                controlError = nil
                resetContent()
            }
            if update.track?.videoID != snapshot.track?.videoID {
                seekDraft = nil
                pendingSeek?.cancel()
            }
            // Keep the last data across a transient unreadable sample.
            if update.scope != nil || update.session == .signedOut || connectionMisses >= 6 {
                snapshot = update
            }
        }
    }

    private func load(_ target: LoadKey) async {
        guard let scope = target.scope, let collection = target.collection, !signedOut else { return }
        let next = requestedCursor
        loadError = nil
        loading = true
        do {
            switch collection {
            case .library:
                let result = try await client.library(cursor: next)
                try check(target)
                var lists = result.items
                if next == nil, !lists.contains(where: { $0.id == "LM" }) {
                    lists.insert(YTMPlaylist(id: "LM", title: tx("Liked songs", "Me gusta"), kind: .liked,
                                             artwork: nil, author: nil, trackCount: nil, isOwned: true), at: 0)
                }
                var seen = Set(playlists.map(\.id))
                playlists += lists.filter { seen.insert($0.id).inserted }
                cursor = result.next
            case .playlist(let id):
                let result = try await client.tracks(playlistID: id, cursor: next)
                try check(target)
                tracks += result.items
                cursor = result.next
            case .search(let query, let kind):
                if next == nil { try await Task.sleep(for: .milliseconds(250)) }
                let results = try await client.search(query, kind: kind, cursor: next)
                try check(target)
                songs += results.songs?.items ?? []
                cursor = results.songs?.next
            case .mixes: break
            }
            loaded = true
        } catch is CancellationError {
            return
        } catch {
            guard target == key, snapshot.scope == scope else { return }
            if case YTMError.invalidCursor = error, next != nil {
                resetContent()
                return
            }
            loadError = error as? YTMError ?? .unavailable
        }
        loading = false
    }

    private func loadMixes(_ target: MixLoadKey) async {
        guard target.scope != nil, !signedOut else { return }
        let cursor = mixes.requested
        mixes.begin()
        do {
            let page = try await client.mixes(cursor: cursor)
            try Task.checkCancellation()
            guard target == mixKey else { return }
            mixes.receive(page)
        } catch is CancellationError {
            return
        } catch {
            guard target == mixKey, !Task.isCancelled else { return }
            mixes.fail(error as? YTMError ?? .unavailable)
        }
    }

    private func check(_ target: LoadKey) throws {
        try Task.checkCancellation()
        guard target == key else { throw CancellationError() }
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        guard action == nil else { return }
        controlError = nil
        action = Task {
            defer { action = nil }
            do { try await work() }
            catch is CancellationError { return }
            catch { controlError = error as? YTMError ?? .unavailable }
            if !Task.isCancelled {
                let updated = await client.sample()
                // The observer must process a scope transition and clear the old account's lists.
                if !Task.isCancelled && snapshot.scope == updated.scope { snapshot = updated }
            }
        }
    }

    private func changeSeek(_ value: Double) {
        seekDraft = value
        if seeking { return }
        pendingSeek?.cancel()
        pendingSeek = Task {
            do { try await Task.sleep(for: .milliseconds(175)) } catch { return }
            commitSeek()
        }
    }

    private func commitSeek() {
        guard let value = seekDraft, let id = snapshot.track?.videoID else { return }
        if action != nil { seekDraft = nil; return }
        run {
            defer { seekDraft = nil }
            try await client.seek(to: value, videoID: id)
        }
    }

    private func changeVolume(_ value: Double) {
        volumeDraft = value
        if adjustingVolume { return }
        pendingVolume?.cancel()
        pendingVolume = Task {
            do { try await Task.sleep(for: .milliseconds(175)) } catch { return }
            commitVolume()
        }
    }

    private func commitVolume() {
        guard let value = volumeDraft else { return }
        if action != nil { volumeDraft = nil; return }
        run {
            defer { volumeDraft = nil }
            try await client.setVolume(value)
        }
    }
}
