import Foundation

enum MusicSource: String, CaseIterable, Identifiable, Sendable {
    case spotify, youtubeMusic, youtubeMusicCala

    var id: Self { self }
    var title: String {
        switch self {
        case .spotify: "Spotify"
        case .youtubeMusic: "YouTube Music (Chrome / Brave)"
        case .youtubeMusicCala: "YouTube Music (Cala)"
        }
    }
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

    case embedded

    var application: (app: MusicApp, pid: Int32)? {
        switch self {
        case let .spotify(pid): (.spotify, pid)
        case let .browser(app, pid, _, _): (app, pid)
        case .embedded: nil
        }
    }

    var source: MusicSource { application?.app.source ?? .youtubeMusicCala }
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

    var source: MusicSource { endpoint.source }
}

enum MusicFailure: Error, Equatable, Sendable {
    case automationDenied
    case javascriptDisabled
    case unavailable
    case notResponding
    case noControl
    case readFailed
    case spotifyMissing
    case playerLoadFailed

    /// Maps an Apple Event error number. -1743 is a denied Automation permission and -1744 one that still needs
    /// the user's consent. -1712 is a reply that never arrived. Chromium answers 12 when Allow JavaScript from
    /// Apple Events is off.
    static func scriptError(_ number: Int?, app: MusicApp) -> Self {
        switch number {
        case -1743, -1744: .automationDenied
        case 12 where app.source == .youtubeMusic: .javascriptDisabled
        case -600, -609: .unavailable
        case -1712: .notResponding
        default: .readFailed
        }
    }
}

struct MusicIssue: Equatable, Identifiable, Sendable {
    let app: MusicApp?
    let failure: MusicFailure
    var id: String { app?.rawValue ?? MusicSource.youtubeMusicCala.rawValue }

    func resolved(by successfulApps: Set<MusicApp>) -> Bool {
        guard failure == .automationDenied, let app else { return false }
        return successfulApps.contains(app)
    }
}

enum MusicControlReply: String {
    case ok, confirmPlayback, unavailable

    static let confirmationDelays: [TimeInterval] = [0.25, 0.5, 1]

    static func failure(for reply: String?) -> MusicFailure? {
        if reply == Self.ok.rawValue { return nil }
        return reply == Self.unavailable.rawValue ? .unavailable : .noControl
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
            let duration = try fields.decodeIfPresent(Double.self)
            let position = try fields.decodeIfPresent(Double.self)
            reading = MusicOutput.spotify(playback, title: title, artist: artist, artwork: artwork,
                                          durationMS: duration, position: position)
        }
    }

    static func spotify(_ playback: MusicPlayback, title: String?, artist: String?, artwork: String?,
                        durationMS: Double?, position: Double?) -> MusicReading {
        // Spotify reports the track length in milliseconds and the playback position in seconds.
        reading(playback, title: title, artist: artist, artwork: artworkURL(artwork),
                duration: durationMS.map { $0 / 1000 }, position: position)
    }

    /// Spotify's player state enumeration: kPSP is playing and kPSp is paused. Anything else is stopped.
    static func spotifyPlayback(_ code: UInt32) -> MusicPlayback {
        switch code {
        case 0x6B50_5350: .playing
        case 0x6B50_5370: .paused
        default: .stopped
        }
    }

    private struct BrowserPayload: Decodable {
        let state: MusicPlayback
        let session: MusicWebSession?
        let hasQueue: Bool?
        let title: String?
        let artist: String?
        let artwork: [String]?
        let duration: TimeInterval?
        let position: TimeInterval?
    }

    static func youtube(_ json: String) -> MusicReading? { youtubeState(json)?.reading }

    static func youtubeState(_ json: String) -> MusicWebReading? {
        guard let payload = try? JSONDecoder().decode(BrowserPayload.self, from: Data(json.utf8)) else { return nil }
        let artwork = payload.artwork?.lazy.compactMap { artworkURL($0) }.first
        let reading = reading(payload.state, title: payload.title, artist: payload.artist, artwork: artwork,
                              duration: payload.duration, position: payload.position)
        return MusicWebReading(session: payload.session ?? .unknown, reading: reading,
                               hasQueue: payload.hasQueue ?? (reading.track == nil ? nil : true))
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

enum MusicWebSession: String, Decodable, Sendable {
    case unknown, signedOut, signedIn
}

struct MusicWebReading: Equatable, Sendable {
    var session: MusicWebSession
    var reading: MusicReading
    var hasQueue: Bool?
}

enum MusicWebPolicy {
    enum PlayPlan: Equatable {
        case waitForQueue, control, showPlayer, loadPlaylist(URL)
    }

    static func playPlan(reading: MusicWebReading?, playlist: URL?) -> PlayPlan {
        if reading?.hasQueue == true { return .control }
        if reading?.session == .signedOut { return .showPlayer }
        guard reading?.hasQueue == false else { return .waitForQueue }
        return playlist.map(PlayPlan.loadPlaylist) ?? .showPlayer
    }

    static func isSelectable(session: MusicWebSession, reading: MusicWebReading?, failure: MusicFailure?) -> Bool {
        failure != .playerLoadFailed && (session == .signedIn || reading?.reading.playback == .playing)
    }

    static func prepareAtStartup(enabled: Bool, keepReady: Bool, signedIn: Bool) -> Bool {
        enabled && keepReady && signedIn
    }

    static let home = URL(string: "https://music.youtube.com/")!

    static func allowsNavigation(_ url: URL?) -> Bool {
        guard let url, url.scheme == "https", url.user == nil, url.password == nil,
              url.port == nil, let host = url.host else { return false }
        switch host {
        case "music.youtube.com", "accounts.google.com", "consent.google.com", "consent.youtube.com":
            return true
        case "accounts.youtube.com":
            return url.path == "/accounts/SetSID"
        case "www.youtube.com", "youtube.com":
            return ["/signin", "/redirect", "/oops"].contains(url.path)
        default:
            return false
        }
    }

    static func focusPlaylist(_ input: String) -> URL? {
        guard let input = URLComponents(string: input.trimmingCharacters(in: .whitespacesAndNewlines)),
              input.scheme == "https", input.user == nil, input.password == nil, input.port == nil,
              let host = input.host?.lowercased(), ["music.youtube.com", "youtube.com", "www.youtube.com"].contains(host),
              ["/playlist", "/watch"].contains(input.path),
              let list = input.queryItems?.first(where: { $0.name == "list" })?.value,
              !list.isEmpty,
              list.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                  || (97...122).contains($0) || $0 == 45 || $0 == 95 }) else { return nil }
        var playlist = URLComponents()
        playlist.scheme = "https"
        playlist.host = home.host
        playlist.path = "/playlist"
        playlist.queryItems = [URLQueryItem(name: "list", value: list)]
        return playlist.url
    }
}

enum MusicSpotifyStartup: Equatable {
    case ignore, useRunningApp, launchHidden

    static func decide(playRequested: Bool, enabled: Bool, running: Bool) -> Self {
        guard playRequested, enabled else { return .ignore }
        return running ? .useRunningApp : .launchHidden
    }

    /// A cold Spotify takes several seconds to answer Apple Events and to load its player.
    static func timeout(launched: Bool) -> TimeInterval { launched ? 20 : 3 }
    /// Pause between probes. Each probe reads the player state and resends the idempotent Play while it is not playing.
    static let retryInterval: TimeInterval = 0.5

    enum Probe: Equatable { case done, sendPlay, wait, fail(MusicFailure) }

    /// One startup. Its clock counts only the time spent waiting for Spotify, never the time the user takes to
    /// answer the Automation consent prompt, and it keeps the last failed Play to report it if playback never starts.
    struct Run: Equatable {
        let launched: Bool
        private(set) var elapsed: TimeInterval = 0
        private(set) var playFailure: MusicFailure?

        init(launched: Bool) { self.launched = launched }

        mutating func advance(by seconds: TimeInterval, consent: TimeInterval = 0) {
            elapsed += max(0, seconds - max(0, consent))
        }

        mutating func play(failed failure: MusicFailure?) { playFailure = failure }

        /// What to do after reading the player state, or failing to.
        func next(after reading: Result<MusicPlayback, MusicFailure>) -> Probe {
            switch reading {
            case .success(.playing): return .done
            case .failure(.automationDenied): return .fail(.automationDenied)
            case .failure(.unavailable) where !launched: return .fail(.unavailable)
            case _ where elapsed >= timeout(launched: launched):
                if case let .failure(failure) = reading { return .fail(failure) }
                return .fail(playFailure ?? .noControl)
            case .success: return .sendPlay
            case .failure: return .wait
            }
        }
    }
}

/// Hides the window a Spotify launched by Cala shows while it loads, and nothing after that.
/// Spotify ignores the hidden launch option. Once hidden, it is hidden again only if it reappears without becoming
/// the active app, within a short grace. An active Spotify after the first hide is the user's choice.
struct MusicSpotifyConcealment {
    enum Step: Equatable { case hide, wait, stop }

    static let grace: TimeInterval = 1.5
    /// Spotify can show its window shortly after it starts playing.
    static let lateWindow: TimeInterval = 3
    static let interval: TimeInterval = 0.15

    private(set) var deadline: TimeInterval
    private(set) var hiddenAt: TimeInterval?
    private(set) var stopped = false

    init(start: TimeInterval) { deadline = start + MusicSpotifyStartup.timeout(launched: true) }

    /// The startup ended: allow only a short wait for a window that loads late.
    mutating func startupEnded(at now: TimeInterval) { deadline = min(deadline, now + Self.lateWindow) }


    mutating func step(hidden: Bool, active: Bool, cancelled: Bool, now: TimeInterval) -> Step {
        if stopped || cancelled || now >= deadline { stopped = true; return .stop }
        guard let hiddenAt else {
            if hidden { return .wait }
            self.hiddenAt = now
            return .hide
        }
        if now >= hiddenAt + Self.grace || (!hidden && active) { stopped = true; return .stop }
        return hidden ? .wait : .hide
    }
}

/// A time budget shared by the Apple Events of one operation, such as a scan of one app.
struct MusicEventBudget {
    let deadline: Date?

    /// The timeout for the next event, or nil once the budget is spent.
    func timeout(_ requested: TimeInterval, now: Date = Date()) -> TimeInterval? {
        guard let deadline else { return requested }
        let remaining = deadline.timeIntervalSince(now)
        return remaining > 0.05 ? min(requested, remaining) : nil
    }
}

/// Tracks playback transitions so ties between playing sources and browser tabs are stable.
struct MusicSelection {
    private(set) var overrideSource: MusicSource?
    private var playing = Set<MusicEndpoint>()
    private var recentEndpoints: [MusicEndpoint] = []
    private var recentSources: [MusicSource] = []

    mutating func select(_ source: MusicSource?) { overrideSource = source }

    mutating func update(_ players: [MusicPlayer], available: Set<MusicSource>) {
        let endpoints = Set(players.map(\.endpoint))
        let nowPlaying = players.filter { $0.reading.playback == .playing }
        recentEndpoints.removeAll { !endpoints.contains($0) }
        for player in nowPlaying.reversed() where !playing.contains(player.endpoint) {
            recentEndpoints.removeAll { $0 == player.endpoint }
            recentEndpoints.insert(player.endpoint, at: 0)
            recentSources.removeAll { $0 == player.source }
            recentSources.insert(player.source, at: 0)
        }
        playing = Set(nowPlaying.map(\.endpoint))
        if let overrideSource, !available.contains(overrideSource) { self.overrideSource = nil }
    }

    static func idleSource(available: Set<MusicSource>, preferred: MusicSource?, embeddedEnabled: Bool) -> MusicSource? {
        if let preferred, available.contains(preferred) { return preferred }
        if available.contains(.youtubeMusicCala) { return .youtubeMusicCala }
        if embeddedEnabled && available.contains(.youtubeMusic) { return .youtubeMusic }
        if available.contains(.spotify) { return .spotify }
        return available.contains(.youtubeMusic) ? .youtubeMusic : nil
    }

    func active(in players: [MusicPlayer], idle: MusicSource?, preferred: MusicSource?) -> MusicPlayer? {
        let nowPlaying = players.filter { $0.reading.playback == .playing }
        let source = overrideSource
            ?? preferred.flatMap { preference in nowPlaying.contains { $0.source == preference } ? preference : nil }
            ?? recentSources.first { source in nowPlaying.contains { $0.source == source } }
            ?? nowPlaying.first?.source ?? idle
        let matching = players.filter { $0.source == source }
        let playingMatches = matching.filter { $0.reading.playback == .playing }
        let choices = playingMatches.isEmpty ? matching : playingMatches
        return recentEndpoints.lazy.compactMap { endpoint in choices.first { $0.endpoint == endpoint } }.first
            ?? choices.first(where: { $0.reading.track != nil }) ?? choices.first
    }
}

enum MusicPolling {
    static let interval: TimeInterval = 2.5

    static func targets(running: [MusicApp: Int32], visible: Bool, knownTabs: Set<MusicApp>,
                        discovering: Set<MusicApp>) -> [MusicApp: Int32] {
        running.filter { app, _ in
            app == .spotify || visible || knownTabs.contains(app) || discovering.contains(app)
        }
    }
}

/// One control at a time. Reconfiguring Apple Events must not unlock an in-flight WebKit control.
struct MusicActionGate {
    private(set) var id: UUID?
    private var source: MusicSource?

    mutating func begin(source: MusicSource) -> UUID? {
        guard id == nil else { return nil }
        let id = UUID()
        self.id = id
        self.source = source
        return id
    }

    mutating func finish(_ id: UUID) -> Bool {
        guard self.id == id else { return false }
        reset()
        return true
    }

    mutating func cancelExternal() {
        if source != .youtubeMusicCala { reset() }
    }

    mutating func cancelEmbedded() {
        if source == .youtubeMusicCala { reset() }
    }

    func canStartEmbedded(_ id: UUID, enabled: Bool) -> Bool {
        enabled && self.id == id && source == .youtubeMusicCala
    }

    mutating func reset() {
        id = nil
        source = nil
    }
}
