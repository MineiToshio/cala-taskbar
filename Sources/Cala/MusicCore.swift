import Foundation

enum MusicSource: String, CaseIterable, Identifiable, Sendable {
    case spotify, youtubeMusic

    var id: Self { self }
    var title: String { self == .spotify ? "Spotify" : "YouTube Music" }
}

enum MusicApp: String, CaseIterable, Sendable {
    case spotify = "com.spotify.client"
    case chrome = "com.google.Chrome"
    case brave = "com.brave.Browser"

    var source: MusicSource { self == .spotify ? .spotify : .youtubeMusic }
    var title: String {
        switch self {
        case .spotify: "Spotify"
        case .chrome: "Chrome"
        case .brave: "Brave"
        }
    }
}

enum MusicEndpoint: Hashable, Sendable {
    case spotify(pid: Int32)
    case browser(app: MusicApp, pid: Int32, window: String, tab: String)

    var app: MusicApp {
        switch self {
        case .spotify: .spotify
        case let .browser(app, _, _, _): app
        }
    }

    var pid: Int32 {
        switch self {
        case let .spotify(pid), let .browser(_, pid, _, _): pid
        }
    }
}

enum MusicPlayback: String, Decodable, Sendable {
    case playing, paused, stopped
}

struct MusicTrack: Equatable, Sendable {
    let title: String
    let artist: String?
    let artwork: URL?
    let duration: TimeInterval?
    let position: TimeInterval?

    var progress: Double? {
        guard let duration, duration > 0, let position else { return nil }
        return min(1, position / duration)
    }
}

struct MusicReading: Equatable, Sendable {
    let playback: MusicPlayback
    let track: MusicTrack?
}

struct MusicPlayer: Equatable, Sendable {
    let endpoint: MusicEndpoint
    let reading: MusicReading

    var source: MusicSource { endpoint.app.source }
}

enum MusicFailure: Error, Equatable, Sendable {
    case automationDenied
    case javascriptDisabled
    case unavailable
    case noControl
    case readFailed

    static func scriptError(_ number: Int?, app: MusicApp) -> Self {
        switch number {
        case -1743: .automationDenied
        case 12 where app.source == .youtubeMusic: .javascriptDisabled
        case -600, -609: .unavailable
        default: .readFailed
        }
    }
}

enum MusicOutput {
    // The structured AppleScript list keeps quotes, newlines and Unicode in metadata intact.
    struct SpotifyPayload: Decodable {
        let reading: MusicReading

        init(from decoder: Decoder) throws {
            var fields = try decoder.unkeyedContainer()
            let playback = try fields.decode(MusicPlayback.self)
            if fields.isAtEnd {
                reading = MusicReading(playback: playback, track: nil)
                return
            }
            guard fields.count == 6 else {
                throw DecodingError.dataCorruptedError(in: fields, debugDescription: "Unexpected Spotify fields")
            }
            let title = try fields.decodeIfPresent(String.self)
            let artist = try fields.decodeIfPresent(String.self)
            let artwork = try fields.decodeIfPresent(String.self)
            // Spotify reports the track length in milliseconds and the playback position in seconds.
            let duration = try fields.decodeIfPresent(Double.self).map { $0 / 1000 }
            let position = try fields.decodeIfPresent(Double.self)
            reading = MusicOutput.reading(playback, title: title, artist: artist, artwork: MusicOutput.artworkURL(artwork),
                                          duration: duration, position: position)
        }
    }

    private struct BrowserPayload: Decodable {
        let state: String
        let title: String?
        let artist: String?
        let artwork: [String]?
        let duration: TimeInterval?
        let position: TimeInterval?
    }

    static func youtube(_ json: String) -> MusicReading? {
        guard let payload = try? JSONDecoder().decode(BrowserPayload.self, from: Data(json.utf8)),
              let playback = MusicPlayback(rawValue: payload.state) else { return nil }
        let artwork = payload.artwork?.lazy.compactMap { artworkURL($0) }.first
        return reading(playback, title: payload.title, artist: payload.artist, artwork: artwork,
                       duration: payload.duration, position: payload.position)
    }

    private static func artworkURL(_ raw: String?) -> URL? {
        guard let raw, let url = URL(string: raw), url.scheme?.lowercased() == "https", url.host != nil else { return nil }
        return url
    }

    private static func reading(_ playback: MusicPlayback, title: String?, artist: String?, artwork: URL?,
                                duration: TimeInterval?, position: TimeInterval?) -> MusicReading {
        func text(_ value: String?) -> String? {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
            return trimmed
        }
        func time(_ value: TimeInterval?) -> TimeInterval? {
            guard let value, value.isFinite, value >= 0 else { return nil }
            return value
        }
        let track = text(title).map {
            MusicTrack(title: $0, artist: text(artist), artwork: artwork,
                       duration: time(duration), position: time(position))
        }
        return MusicReading(playback: playback, track: track)
    }
}

/// Play transitions update recency. A paused source stays selectable while its app or tab remains available.
struct MusicSelection {
    private(set) var overrideSource: MusicSource?
    private var playing = Set<MusicEndpoint>()
    private var recentEndpoints: [MusicEndpoint] = []
    private var recentSources: [MusicSource] = []

    mutating func select(_ source: MusicSource?) { overrideSource = source }

    mutating func update(_ players: [MusicPlayer]) {
        let available = Set(players.map(\.endpoint))
        let nowPlaying = players.filter { $0.reading.playback == .playing }
        recentEndpoints.removeAll { !available.contains($0) }
        // One poll cannot order simultaneous transitions. Use the stable input order for that tie.
        for player in nowPlaying.reversed() where !playing.contains(player.endpoint) {
            recentEndpoints.removeAll { $0 == player.endpoint }
            recentEndpoints.insert(player.endpoint, at: 0)
            recentSources.removeAll { $0 == player.source }
            recentSources.insert(player.source, at: 0)
        }
        playing = Set(nowPlaying.map(\.endpoint))
        if let overrideSource, !players.contains(where: { $0.source == overrideSource }) {
            self.overrideSource = nil
        }
    }

    func active(in players: [MusicPlayer]) -> MusicPlayer? {
        let choices = overrideSource.map { source in players.filter { $0.source == source } } ?? players
        let playing = choices.filter { $0.reading.playback == .playing }
        let candidates = playing.isEmpty ? choices : playing
        let source = recentSources.first { source in candidates.contains { $0.source == source } }
            ?? candidates.first(where: { $0.reading.track != nil })?.source
            ?? candidates.first?.source
        let matching = candidates.filter { $0.source == source }
        return recentEndpoints.lazy.compactMap { endpoint in matching.first { $0.endpoint == endpoint } }.first
            ?? matching.first(where: { $0.reading.track != nil }) ?? matching.first
    }
}

enum MusicPolling {
    static let interval: TimeInterval = 2.5

    static func shouldPoll(apps: Set<MusicApp>, visible: Bool, hasBrowserTab: Bool, discovering: Bool) -> Bool {
        !apps.isEmpty && (visible || apps.contains(.spotify) || hasBrowserTab || discovering)
    }
}
