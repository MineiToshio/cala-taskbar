import Foundation

#if !CALA_MUSIC_CHECK
import XCTest
@testable import Cala
#endif

private enum MusicCases {
    static let spotify = MusicEndpoint.spotify(pid: 10)
    static let chrome = MusicEndpoint.browser(app: .chrome, pid: 20, window: "1", tab: "2")
    static let brave = MusicEndpoint.browser(app: .brave, pid: 30, window: "3", tab: "4")

    static func player(_ endpoint: MusicEndpoint, _ playback: MusicPlayback) -> MusicPlayer {
        let track = MusicTrack(title: "Track", artist: nil, artwork: nil, duration: nil, position: nil)
        return MusicPlayer(endpoint: endpoint, reading: MusicReading(playback: playback, track: track))
    }

    static func spotifyReading(_ json: String) -> MusicReading? {
        (try? JSONDecoder().decode(MusicOutput.SpotifyPayload.self, from: Data(json.utf8)))?.reading
    }

    static let all: [(String, () -> Bool)] = [
        ("Spotify retains Unicode, quotes and newlines and converts milliseconds", {
            let reading = spotifyReading(#"["playing","Café \"live\"\nVol. 2","Björk","https://i.scdn.co/cover",200000,42.5]"#)
            return reading?.playback == .playing && reading?.track?.title == "Café \"live\"\nVol. 2"
                && reading?.track?.artist == "Björk" && reading?.track?.duration == 200
                && reading?.track?.position == 42.5 && reading?.track?.artwork?.host == "i.scdn.co"
        }),
        ("Spotify accepts a stopped player and rejects truncated or invalid output", {
            spotifyReading(#"["stopped"]"#) == MusicReading(playback: .stopped, track: nil)
                && spotifyReading(#"["playing","truncated"]"#) == nil
                && spotifyReading(#"["invalid"]"#) == nil
        }),
        ("Spotify accepts missing artwork and limits progress to the track duration", {
            let reading = spotifyReading(#"["paused","Track",null,null,30000,30.5]"#)
            return reading?.track?.artwork == nil && reading?.track?.progress == 1
        }),
        ("YouTube tolerates missing metadata and picks a valid HTTPS artwork URL", {
            let reading = MusicOutput.youtube(#"{"state":"paused","title":" Song ","artwork":["http://example.com/a","https://example.com/b"],"duration":null,"position":-1}"#)
            return reading?.playback == .paused && reading?.track?.title == "Song"
                && reading?.track?.artist == nil && reading?.track?.artwork?.path == "/b"
                && reading?.track?.duration == nil && reading?.track?.position == nil
        }),
        ("YouTube distinguishes stopped media and malformed or unexpected payloads", {
            MusicOutput.youtube(#"{"state":"stopped"}"#) == MusicReading(playback: .stopped, track: nil)
                && MusicOutput.youtube(#"{"state":"loading"}"#) == nil
                && MusicOutput.youtube("bad JSON") == nil
        }),
        ("The currently playing source takes priority over prior playback", {
            var selection = MusicSelection()
            selection.update([player(spotify, .playing)])
            let players = [player(spotify, .paused), player(chrome, .playing)]
            selection.update(players)
            return selection.active(in: players)?.endpoint == chrome
        }),
        ("Both playing or both paused select the most recent play transition", {
            var selection = MusicSelection()
            selection.update([player(spotify, .playing), player(chrome, .paused)])
            let bothPlaying = [player(spotify, .playing), player(chrome, .playing)]
            selection.update(bothPlaying)
            guard selection.active(in: bothPlaying)?.endpoint == chrome else { return false }
            let bothPaused = [player(spotify, .paused), player(chrome, .paused)]
            selection.update(bothPaused)
            return selection.active(in: bothPaused)?.endpoint == chrome
        }),
        ("A manual switch survives polling, with an automatic fallback if the source closes", {
            var selection = MusicSelection()
            let players = [player(spotify, .playing), player(chrome, .paused)]
            selection.update(players)
            selection.select(.youtubeMusic)
            selection.update(players)
            guard selection.active(in: players)?.endpoint == chrome else { return false }
            selection.select(nil)
            guard selection.active(in: players)?.endpoint == spotify else { return false }
            selection.select(.youtubeMusic)
            let remaining = [player(spotify, .paused)]
            selection.update(remaining)
            return selection.overrideSource == nil && selection.active(in: remaining)?.endpoint == spotify
        }),
        ("YouTube Music controls follow the most recently playing browser tab", {
            var selection = MusicSelection()
            selection.update([player(chrome, .playing), player(brave, .paused)])
            let players = [player(chrome, .playing), player(brave, .playing)]
            selection.update(players)
            return selection.active(in: players)?.endpoint == brave
        }),
        ("The last-playing source is remembered across app closure during the session", {
            var selection = MusicSelection()
            selection.update([player(chrome, .playing)])
            selection.update([])
            let reopened = [player(spotify, .paused), player(brave, .paused)]
            selection.update(reopened)
            return selection.active(in: reopened)?.endpoint == brave
        }),
        ("Automation denial, disabled browser JavaScript and closed apps map to distinct outcomes", {
            MusicFailure.scriptError(-1743, app: .spotify) == .automationDenied
                && MusicFailure.scriptError(-1743, app: .brave) == .automationDenied
                && MusicFailure.scriptError(12, app: .chrome) == .javascriptDisabled
                && MusicFailure.scriptError(12, app: .brave) == .javascriptDisabled
                && MusicFailure.scriptError(12, app: .spotify) == .readFailed
                && MusicFailure.scriptError(-600, app: .chrome) == .unavailable
                && MusicFailure.scriptError(-609, app: .spotify) == .unavailable
                && MusicFailure.scriptError(nil, app: .spotify) == .readFailed
        }),
        ("Polling requires a running app and background discovery ends when no music tab is found", {
            !MusicPolling.shouldPoll(apps: [], visible: true, hasBrowserTab: false, discovering: true)
                && !MusicPolling.shouldPoll(apps: [.chrome], visible: false, hasBrowserTab: false, discovering: false)
                && MusicPolling.shouldPoll(apps: [.chrome], visible: true, hasBrowserTab: false, discovering: false)
                && MusicPolling.shouldPoll(apps: [.chrome], visible: false, hasBrowserTab: false, discovering: true)
                && MusicPolling.shouldPoll(apps: [.brave], visible: false, hasBrowserTab: true, discovering: false)
                && MusicPolling.shouldPoll(apps: [.spotify], visible: false, hasBrowserTab: false, discovering: false)
        })
    ]
}

#if CALA_MUSIC_CHECK
@main
enum MusicCheck {
    static func main() {
        for (name, check) in MusicCases.all {
            guard check() else { fatalError("FAIL \(name)") }
            print("PASS \(name)")
        }
    }
}
#else
final class MusicTests: XCTestCase {
    func testPlaybackCases() {
        for (name, check) in MusicCases.all {
            XCTAssertTrue(check(), name)
        }
    }

    func testMusicSettingsMigrateAndRoundTrip() throws {
        var config = try JSONDecoder().decode(Config.self, from: Data("{}".utf8))
        XCTAssertEqual(config.place(trayMusic), .hidden)
        XCTAssertTrue(config.musicSpotifyEnabled)
        XCTAssertTrue(config.musicYouTubeEnabled)
        config.trayLayout[trayMusic] = TrayPlace.more.rawValue
        config.musicYouTubeEnabled = false
        XCTAssertEqual(try JSONDecoder().decode(Config.self, from: JSONEncoder().encode(config)), config)
        XCTAssertTrue(TrayServicePlan.wanted(visible: [trayMusic], welcomeDone: true).contains(.music))
        XCTAssertFalse(TrayServicePlan.wanted(visible: [], welcomeDone: true).contains(.music))
    }
}
#endif
