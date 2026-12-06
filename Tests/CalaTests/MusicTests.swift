import Foundation

#if !CALA_MUSIC_CHECK
import JavaScriptCore
import XCTest
@testable import Cala
#endif

private enum MusicCases {
    static let spotify = MusicEndpoint.spotify(pid: 10)
    static let chrome = MusicEndpoint.browser(app: .chrome, pid: 20, window: "1", tab: "2")
    static let brave = MusicEndpoint.browser(app: .brave, pid: 30, window: "3", tab: "4")
    static let embedded = MusicEndpoint.embedded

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
        ("A playing source takes precedence over the configured idle preference", {
            var selection = MusicSelection()
            let players = [player(embedded, .paused), player(spotify, .playing)]
            selection.update(players, available: [.youtubeMusicCala, .spotify])
            return selection.active(in: players, idle: .youtubeMusicCala, preferred: .youtubeMusicCala)?.endpoint == spotify
        }),
        ("Among playing sources the preference wins, with the most recent playback as the automatic tie break", {
            var selection = MusicSelection()
            let available: Set<MusicSource> = [.spotify, .youtubeMusic]
            selection.update([player(spotify, .playing), player(chrome, .paused)], available: available)
            let players = [player(spotify, .playing), player(chrome, .playing)]
            selection.update(players, available: available)
            return selection.active(in: players, idle: .spotify, preferred: nil)?.endpoint == chrome
                && selection.active(in: players, idle: .spotify, preferred: .spotify)?.endpoint == spotify
        }),
        ("A manual switch survives polling and is cleared if the source becomes unavailable", {
            var selection = MusicSelection()
            let players = [player(spotify, .playing), player(chrome, .paused)]
            selection.update(players, available: [.spotify, .youtubeMusic])
            selection.select(.youtubeMusic)
            selection.update(players, available: [.spotify, .youtubeMusic])
            guard selection.active(in: players, idle: .spotify, preferred: nil)?.endpoint == chrome else { return false }
            let remaining = [player(spotify, .paused)]
            selection.update(remaining, available: [.spotify])
            return selection.overrideSource == nil
                && selection.active(in: remaining, idle: .spotify, preferred: nil)?.endpoint == spotify
        }),
        ("YouTube Music controls follow the most recently playing browser tab", {
            var selection = MusicSelection()
            selection.update([player(chrome, .playing), player(brave, .paused)], available: [.youtubeMusic])
            let players = [player(chrome, .playing), player(brave, .playing)]
            selection.update(players, available: [.youtubeMusic])
            return selection.active(in: players, idle: .youtubeMusic, preferred: nil)?.endpoint == brave
        }),
        ("Cala YouTube Music is the default idle source when signed in, then Spotify without a tab fallback", {
            MusicSelection.idleSource(available: [.youtubeMusicCala, .spotify, .youtubeMusic],
                                      preferred: nil, embeddedEnabled: true) == .youtubeMusicCala
                && MusicSelection.idleSource(available: [.spotify], preferred: nil, embeddedEnabled: true) == .spotify
                && MusicSelection.idleSource(available: [.spotify, .youtubeMusic], preferred: nil,
                                             embeddedEnabled: false) == .spotify
        }),
        ("An available browser tab backs up unsigned Cala YouTube Music and settings can prefer Spotify", {
            MusicSelection.idleSource(available: [.spotify, .youtubeMusic], preferred: .youtubeMusicCala,
                                      embeddedEnabled: true) == .youtubeMusic
                && MusicSelection.idleSource(available: [.spotify, .youtubeMusicCala], preferred: .spotify,
                                             embeddedEnabled: true) == .spotify
                && MusicSelection.idleSource(available: [], preferred: .spotify, embeddedEnabled: false) == nil
        }),
        ("A cold Spotify source remains the idle target even with a paused browser tab", {
            let players = [player(chrome, .paused)]
            var selection = MusicSelection()
            selection.update(players, available: [.spotify, .youtubeMusic])
            return selection.active(in: players, idle: .spotify, preferred: nil) == nil
        }),
        ("YouTube reports signed out, signed in and unknown separately from queue and playback", {
            let out = MusicOutput.youtubeState(#"{"state":"stopped","session":"signedOut","hasQueue":false}"#)
            let signedIn = MusicOutput.youtubeState(#"{"state":"paused","session":"signedIn","hasQueue":true}"#)
            let unknown = MusicOutput.youtubeState(#"{"state":"stopped","session":"unknown","hasQueue":false}"#)
            return out?.session == .signedOut && out?.hasQueue == false
                && signedIn?.session == .signedIn && signedIn?.hasQueue == true && signedIn?.reading.playback == .paused
                && unknown?.session == .unknown
                && MusicOutput.youtubeState(#"{"state":"paused","title":"Legacy tab"}"#)?.hasQueue == true
        }),
        ("The embedded player only preloads after sign-in while enabled and kept ready", {
            MusicWebPolicy.prepareAtStartup(enabled: true, keepReady: true, signedIn: true)
                && !MusicWebPolicy.prepareAtStartup(enabled: true, keepReady: true, signedIn: false)
                && !MusicWebPolicy.prepareAtStartup(enabled: true, keepReady: false, signedIn: true)
                && !MusicWebPolicy.prepareAtStartup(enabled: false, keepReady: true, signedIn: true)
        }),
        ("Focus links resolve to a YouTube Music playlist and reject other origins or malformed IDs", {
            MusicWebPolicy.focusPlaylist(" https://www.youtube.com/watch?v=video&list=PL_good-123 ")?.absoluteString
                == "https://music.youtube.com/playlist?list=PL_good-123"
                && MusicWebPolicy.focusPlaylist("https://music.youtube.com/playlist?list=RDAMVM2") != nil
                && MusicWebPolicy.focusPlaylist("https://music.youtube.com.example.org/playlist?list=123") == nil
                && MusicWebPolicy.focusPlaylist("https://music.youtube.com/playlist?list=123%2F456") == nil
                && MusicWebPolicy.focusPlaylist("https://music.youtube.com/watch?v=video") == nil
        }),
        ("The player allows the YouTube login handoff and blocks unrelated top-level sites", {
            MusicWebPolicy.allowsNavigation(URL(string: "https://accounts.google.com/ServiceLogin"))
                && MusicWebPolicy.allowsNavigation(URL(string: "https://accounts.youtube.com/accounts/SetSID"))
                && MusicWebPolicy.allowsNavigation(URL(string: "https://www.youtube.com/signin"))
                && !MusicWebPolicy.allowsNavigation(URL(string: "https://accounts.youtube.com/elsewhere"))
                && !MusicWebPolicy.allowsNavigation(URL(string: "https://accounts.google.com.example.org/"))
                && !MusicWebPolicy.allowsNavigation(URL(string: "http://music.youtube.com/"))
        }),
        ("Spotify launches hidden only in response to Play with the source enabled and no running app", {
            MusicSpotifyStartup.decide(playRequested: false, enabled: true, running: false) == .ignore
                && MusicSpotifyStartup.decide(playRequested: true, enabled: false, running: false) == .ignore
                && MusicSpotifyStartup.decide(playRequested: true, enabled: true, running: true) == .useRunningApp
                && MusicSpotifyStartup.decide(playRequested: true, enabled: true, running: false) == .launchHidden
        }),
        ("A launched Spotify gets time to answer, Play repeats until it plays, and denial stops at once", {
            typealias Startup = MusicSpotifyStartup
            let launchLimit = Startup.timeout(launched: true)
            func run(_ launched: Bool, after seconds: TimeInterval) -> Startup.Run {
                var run = Startup.Run(launched: launched)
                run.advance(by: seconds)
                return run
            }
            return launchLimit > 10 && Startup.timeout(launched: false) < launchLimit
                && run(true, after: 0).next(after: .success(.playing)) == .done
                && run(true, after: 1).next(after: .success(.paused)) == .sendPlay
                && run(false, after: 1).next(after: .success(.stopped)) == .sendPlay
                // A cold Spotify times out or is not registered yet; keep waiting instead of failing.
                && run(true, after: 3).next(after: .failure(.notResponding)) == .wait
                && run(true, after: 0.5).next(after: .failure(.unavailable)) == .wait
                && run(false, after: 0.5).next(after: .failure(.unavailable)) == .fail(.unavailable)
                && run(true, after: 0).next(after: .failure(.automationDenied)) == .fail(.automationDenied)
                && run(true, after: launchLimit).next(after: .failure(.notResponding)) == .fail(.notResponding)
                && run(true, after: launchLimit).next(after: .success(.paused)) == .fail(.noControl)
        }),
        ("Waiting for the Automation consent prompt does not spend the startup time", {
            var run = MusicSpotifyStartup.Run(launched: false)
            run.advance(by: 30, consent: 29.5)
            var late = MusicSpotifyStartup.Run(launched: false)
            late.advance(by: 30, consent: 0)
            return run.elapsed == 0.5 && run.next(after: .success(.paused)) == .sendPlay
                && late.next(after: .success(.paused)) == .fail(.noControl)
        }),
        ("A Play that timed out is reported instead of a generic failure, and a later successful Play clears it", {
            var run = MusicSpotifyStartup.Run(launched: false)
            run.play(failed: .notResponding)
            run.advance(by: MusicSpotifyStartup.timeout(launched: false))
            var recovered = run
            recovered.play(failed: nil)
            return run.next(after: .success(.paused)) == .fail(.notResponding)
                && recovered.next(after: .success(.paused)) == .fail(.noControl)
        }),
        ("Cala hides only the window Spotify shows while loading and respects the user bringing it forward", {
            typealias Concealment = MusicSpotifyConcealment
            var hidden = Concealment(start: 0)
            let firstHide = hidden.step(hidden: true, active: false, cancelled: false, now: 0.1) == .wait
                && hidden.step(hidden: false, active: false, cancelled: false, now: 2) == .hide
                // The same load shows the window again without activating Spotify: hide it once more.
                && hidden.step(hidden: false, active: false, cancelled: false, now: 2.5) == .hide
                // The user brings Spotify forward from the Dock: leave it.
                && hidden.step(hidden: false, active: true, cancelled: false, now: 2.8) == .stop
                && hidden.step(hidden: false, active: false, cancelled: false, now: 2.9) == .stop
            var grace = Concealment(start: 0)
            let graceEnds = grace.step(hidden: false, active: true, cancelled: false, now: 1) == .hide
                && grace.step(hidden: true, active: false, cancelled: false, now: 1 + Concealment.grace) == .stop
            var cancelled = Concealment(start: 0)
            let cancelStops = cancelled.step(hidden: false, active: false, cancelled: true, now: 1) == .stop
                && cancelled.step(hidden: false, active: false, cancelled: false, now: 1.2) == .stop
            var ended = Concealment(start: 0)
            ended.startupEnded(at: 5)
            let endStops = ended.step(hidden: false, active: false, cancelled: false, now: 5 + Concealment.lateWindow - 0.1) == .hide
                && ended.step(hidden: true, active: false, cancelled: false, now: 5 + Concealment.lateWindow) == .stop
            var never = Concealment(start: 0)
            let deadlineStops = never.step(hidden: true, active: false, cancelled: false,
                                           now: MusicSpotifyStartup.timeout(launched: true)) == .stop
            return firstHide && graceEnds && cancelStops && endStops && deadlineStops
        }),
        ("An Apple Event budget caps each event at the time left and refuses once it is spent", {
            let now = Date()
            let budget = MusicEventBudget(deadline: now.addingTimeInterval(4))
            return MusicEventBudget(deadline: nil).timeout(2, now: now) == 2
                && budget.timeout(2, now: now) == 2
                && budget.timeout(2, now: now.addingTimeInterval(3)).map { abs($0 - 1) < 0.001 } == true
                && budget.timeout(2, now: now.addingTimeInterval(4)) == nil
        }),
        ("Spotify's player state codes and direct Apple Event values build the same reading as its JSON form", {
            let reading = MusicOutput.spotify(MusicOutput.spotifyPlayback(0x6B50_5350), title: " Song ", artist: "Artist",
                                              artwork: "https://i.scdn.co/cover", durationMS: 200_000, position: 42.5)
            return MusicOutput.spotifyPlayback(0x6B50_5370) == .paused
                && MusicOutput.spotifyPlayback(0x6B50_5353) == .stopped
                && MusicOutput.spotifyPlayback(0) == .stopped
                && reading == spotifyReading(#"["playing","Song","Artist","https://i.scdn.co/cover",200000,42.5]"#)
                && reading.track?.title == "Song" && reading.track?.duration == 200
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
        ("A missing reply, pending consent and unknown errors map to specific outcomes", {
            MusicFailure.scriptError(-1712, app: .spotify) == .notResponding
                && MusicFailure.scriptError(-1712, app: .chrome) == .notResponding
                && MusicFailure.scriptError(-1744, app: .chrome) == .automationDenied
                && MusicFailure.scriptError(-1708, app: .spotify) == .readFailed
                && MusicFailure.scriptError(-1728, app: .chrome) == .readFailed
        }),
        ("A hidden widget polls Spotify without rediscovering browsers that had no music tabs", {
            let running: [MusicApp: Int32] = [.spotify: 10, .chrome: 20, .brave: 30]
            return MusicPolling.targets(running: running, visible: false, knownTabs: [], discovering: []) == [.spotify: 10]
                && MusicPolling.targets(running: running, visible: false, knownTabs: [.brave],
                                        discovering: []) == [.spotify: 10, .brave: 30]
                && MusicPolling.targets(running: running, visible: false, knownTabs: [],
                                        discovering: [.chrome]) == [.spotify: 10, .chrome: 20]
                && MusicPolling.targets(running: running, visible: true, knownTabs: [], discovering: []) == running
                && MusicPolling.targets(running: [:], visible: true, knownTabs: [.chrome], discovering: [.brave]).isEmpty
        }),
        ("An embedded load failure excludes the saved session and falls back to the paused browser tab", {
            var available: Set<MusicSource> = [.spotify, .youtubeMusic]
            if MusicWebPolicy.isSelectable(session: .signedIn, reading: nil, failure: .playerLoadFailed) {
                available.insert(.youtubeMusicCala)
            }
            let players = [player(spotify, .paused), player(chrome, .paused)]
            let idle = MusicSelection.idleSource(available: available, preferred: .youtubeMusicCala, embeddedEnabled: true)
            var selection = MusicSelection()
            selection.update(players, available: available)
            return idle == .youtubeMusic
                && selection.active(in: players, idle: idle, preferred: .youtubeMusicCala)?.endpoint == chrome
                && MusicWebPolicy.isSelectable(session: .signedIn, reading: nil, failure: nil)
        }),
        ("A focus playlist needs a confirmed empty queue, including after a document change", {
            let unknown = MusicOutput.youtubeState(#"{"state":"stopped","session":"signedIn","hasQueue":null}"#)
            let empty = MusicOutput.youtubeState(#"{"state":"stopped","session":"signedIn","hasQueue":false}"#)
            let queued = MusicOutput.youtubeState(#"{"state":"paused","session":"signedIn","hasQueue":true}"#)
            let signedOut = MusicOutput.youtubeState(#"{"state":"stopped","session":"signedOut"}"#)
            let playlist = URL(string: "https://music.youtube.com/playlist?list=focus")!
            return MusicWebPolicy.playPlan(reading: nil, playlist: playlist) == .waitForQueue
                && MusicWebPolicy.playPlan(reading: unknown, playlist: playlist) == .waitForQueue
                && MusicWebPolicy.playPlan(reading: empty, playlist: playlist) == .loadPlaylist(playlist)
                && MusicWebPolicy.playPlan(reading: queued, playlist: playlist) == .control
                && MusicWebPolicy.playPlan(reading: signedOut, playlist: playlist) == .showPlayer
        }),
        ("External settings changes leave the embedded action locked until it finishes", {
            var gate = MusicActionGate()
            guard let embeddedID = gate.begin(source: .youtubeMusicCala) else { return false }
            gate.cancelExternal()
            guard gate.id == embeddedID, gate.begin(source: .spotify) == nil, gate.finish(embeddedID),
                  let spotifyID = gate.begin(source: .spotify) else { return false }
            gate.cancelExternal()
            guard let browserID = gate.begin(source: .youtubeMusic) else { return false }
            return !gate.finish(spotifyID) && gate.id == browserID && gate.finish(browserID)
        }),
        ("An unconfirmed Play reply remains a control error", {
            MusicControlReply.failure(for: "confirmPlayback") == .noControl
                && MusicControlReply.failure(for: "noControl") == .noControl
                && MusicControlReply.failure(for: "unavailable") == .unavailable
                && MusicControlReply.failure(for: "ok") == nil
        }),
        ("Only a successful read of the same app clears a stale Automation denial", {
            let chromeDenial = MusicIssue(app: .chrome, failure: .automationDenied)
            return chromeDenial.resolved(by: [.chrome, .spotify])
                && !chromeDenial.resolved(by: [.brave, .spotify])
                && !chromeDenial.resolved(by: [])
                && !MusicIssue(app: .chrome, failure: .noControl).resolved(by: [.chrome])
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
        for (name, check) in MusicYouTubeCases.all {
            do {
                guard try check() else { fatalError("FAIL \(name)") }
                print("PASS \(name)")
            } catch {
                fatalError("FAIL \(name): \(error)")
            }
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

    func testAppleEventErrorsKeepTheirSpecificFailure() {
        XCTAssertEqual(MusicEventError.failure(MusicEventError(code: -1743), app: .spotify), .automationDenied)
        XCTAssertEqual(MusicEventError.failure(MusicEventError(code: -1712), app: .chrome), .notResponding)
        XCTAssertEqual(MusicEventError.failure(MusicEventError(code: 12), app: .brave), .javascriptDisabled)
        XCTAssertEqual(MusicEventError.failure(MusicFailure.unavailable, app: .spotify), .unavailable)
        XCTAssertEqual(MusicEventError.failure(CocoaError(.fileNoSuchFile), app: .spotify), .readFailed)
        XCTAssertTrue(MusicEventError(code: -1728).isMissingObject)
        XCTAssertTrue(MusicEventError(code: -1719).isMissingObject)
        XCTAssertFalse(MusicEventError(code: -1712).isMissingObject)
    }

    func testShowingSpotifyNeedsNoAppleEvents() throws {
        let spotify = MusicEndpoint.spotify(pid: 10)
        let chrome = MusicEndpoint.browser(app: .chrome, pid: 20, window: "1", tab: "2")
        XCTAssertFalse(MusicAction.reveal.needsAppleEvents(on: spotify))
        XCTAssertTrue(MusicAction.play.needsAppleEvents(on: spotify))
        XCTAssertTrue(MusicAction.reveal.needsAppleEvents(on: chrome))
        // The PID check still applies: a process that is not Spotify is unavailable, and no permission is asked.
        XCTAssertThrowsError(try MusicAutomation.perform(.reveal, on: .spotify(pid: getpid()),
                                                         cancel: ModuleCancellation())) { error in
            XCTAssertEqual(error as? MusicFailure, .unavailable)
        }
    }

    func testAppleEventSpecifiersUseTheScriptingDictionaryCodes() {
        let tab = MusicEventTarget.element("CrTb", id: "42", in: MusicEventTarget.every("cwin", in: .null()))
        let property = MusicEventTarget.property("URL ", of: tab)
        XCTAssertEqual(property.descriptorType, MusicEventTarget.code("obj "))
        let record = property.coerce(toDescriptorType: MusicEventTarget.code("reco"))
        XCTAssertEqual(record?.forKeyword(MusicEventTarget.code("want"))?.typeCodeValue, MusicEventTarget.code("prop"))
        XCTAssertEqual(record?.forKeyword(MusicEventTarget.code("seld"))?.typeCodeValue, MusicEventTarget.code("URL "))
        let container = record?.forKeyword(MusicEventTarget.code("from"))?.coerce(toDescriptorType: MusicEventTarget.code("reco"))
        XCTAssertEqual(container?.forKeyword(MusicEventTarget.code("want"))?.typeCodeValue, MusicEventTarget.code("CrTb"))
        XCTAssertEqual(container?.forKeyword(MusicEventTarget.code("seld"))?.stringValue, "42")
        XCTAssertTrue(MusicAutomation.isMusicURL("https://music.youtube.com/watch?v=1"))
        XCTAssertTrue(MusicAutomation.isMusicURL("https://music.youtube.com"))
        XCTAssertFalse(MusicAutomation.isMusicURL("https://music.youtube.com.example.org/"))
        XCTAssertFalse(MusicAutomation.isMusicURL("https://www.youtube.com/"))
    }

    func testFocusPlaylistWaitsForExplicitlyEmptyQueueDespitePlayerBar() throws {
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript("""
            const location = { origin: 'https://music.youtube.com' };
            const navigator = {};
            const window = {};
            const player = { querySelector() { return null; } };
            const video = { src: '', currentSrc: '', paused: true };
            let queue;
            const document = { querySelector(selector) {
                if (selector === 'video') return video;
                if (selector === 'ytmusic-player-bar') return player;
                if (selector === 'ytmusic-player-queue') return queue;
                return null;
            } };
            """)
        let playlist = try XCTUnwrap(MusicWebPolicy.focusPlaylist("https://music.youtube.com/playlist?list=focus"))
        func plan() throws -> MusicWebPolicy.PlayPlan {
            let json = try XCTUnwrap(context.evaluateScript(MusicAutomation.browserReading)?.toString())
            let reading = try XCTUnwrap(MusicOutput.youtubeState(json))
            return MusicWebPolicy.playPlan(reading: reading, playlist: playlist)
        }

        XCTAssertEqual(try plan(), .waitForQueue)
        context.evaluateScript("video.src = 'blob:pending-track';")
        XCTAssertEqual(try plan(), .control)
        context.evaluateScript("queue = { getState() { return { queue: { items: [] } }; } };")
        XCTAssertEqual(try plan(), .control)
        context.evaluateScript("video.currentSrc = video.src; video.src = '';")
        XCTAssertEqual(try plan(), .control)
        context.evaluateScript("video.currentSrc = ''; queue.getState = () => ({queue: {items: [{}]}});")
        XCTAssertEqual(try plan(), .control)
        context.evaluateScript("queue.getState = () => ({queue: {items: [], automixItems: [{}]}});")
        XCTAssertEqual(try plan(), .control)
        context.evaluateScript("queue.getState = () => ({queue: {items: []}});")
        XCTAssertEqual(try plan(), .loadPlaylist(playlist))
        context.evaluateScript("queue.getState = () => ({});")
        XCTAssertEqual(try plan(), .waitForQueue)
        context.evaluateScript("queue.getState = () => { throw new Error('not ready'); };")
        XCTAssertEqual(try plan(), .waitForQueue)
        XCTAssertNil(context.exception)
    }

    func testDisablingEmbeddedPlayerInvalidatesQueuedControl() throws {
        var gate = MusicActionGate()
        let queued = try XCTUnwrap(gate.begin(source: .youtubeMusicCala))
        XCTAssertTrue(gate.canStartEmbedded(queued, enabled: true))
        XCTAssertFalse(gate.canStartEmbedded(queued, enabled: false))

        gate.cancelEmbedded()
        XCTAssertNil(gate.id)
        let replacement = try XCTUnwrap(gate.begin(source: .youtubeMusicCala))
        XCTAssertFalse(gate.canStartEmbedded(queued, enabled: true))
        XCTAssertFalse(gate.finish(queued))
        XCTAssertTrue(gate.canStartEmbedded(replacement, enabled: true))
        XCTAssertTrue(gate.finish(replacement))

        let spotify = try XCTUnwrap(gate.begin(source: .spotify))
        gate.cancelEmbedded()
        XCTAssertEqual(gate.id, spotify)
        XCTAssertFalse(gate.canStartEmbedded(spotify, enabled: true))
    }

    func testVideoFallbackRequiresPlaybackAfterPlayRequest() throws {
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript("""
            const location = { origin: 'https://music.youtube.com' };
            const navigator = { mediaSession: { playbackState: 'playing' } };
            const video = {
                paused: true, ended: false, readyState: 4,
                play() { return Promise.reject(new Error('Playback denied')); },
                pause() { this.paused = true; }
            };
            const document = { querySelector: selector => selector === 'video' ? video : null };
            """)
        let play = MusicAutomation.browserControl(.play)
        let probe = MusicAutomation.browserPlaybackConfirmation
        XCTAssertEqual(context.evaluateScript(play).toString(), "confirmPlayback")
        XCTAssertEqual(context.evaluateScript(probe).toString(), "noControl")

        context.evaluateScript("video.play = function () { this.paused = false; return Promise.resolve(); }; video.readyState = 2;")
        XCTAssertEqual(context.evaluateScript(play).toString(), "confirmPlayback")
        XCTAssertEqual(context.evaluateScript(probe).toString(), "noControl")
        context.evaluateScript("video.readyState = 3;")
        XCTAssertEqual(context.evaluateScript(probe).toString(), "ok")

        XCTAssertEqual(context.evaluateScript(MusicAutomation.browserControl(.toggle)).toString(), "ok")
        XCTAssertEqual(context.evaluateScript(probe).toString(), "noControl")
        XCTAssertNil(context.exception)
    }

    func testMusicSettingsMigrateAndRoundTrip() throws {
        var config = try JSONDecoder().decode(Config.self, from: Data("{}".utf8))
        XCTAssertEqual(config.place(trayMusic), .hidden)
        XCTAssertTrue(config.musicSpotifyEnabled)
        XCTAssertTrue(config.musicYouTubeEnabled)
        XCTAssertNil(config.musicEmbeddedEnabled)
        XCTAssertTrue(config.musicEmbeddedKeepReady)
        XCTAssertFalse(config.musicEmbeddedSignedIn)
        XCTAssertTrue(config.musicFocusPlaylist.isEmpty)
        XCTAssertTrue(config.musicPreferredSource.isEmpty)
        config.musicEmbeddedEnabled = true
        config.musicEmbeddedSignedIn = true
        config.musicEmbeddedKeepReady = false
        config.musicFocusPlaylist = "https://music.youtube.com/playlist?list=PL123"
        config.musicPreferredSource = MusicSource.youtubeMusicCala.rawValue
        config.trayLayout[trayMusic] = TrayPlace.more.rawValue
        config.musicYouTubeEnabled = false
        XCTAssertEqual(try JSONDecoder().decode(Config.self, from: JSONEncoder().encode(config)), config)
        XCTAssertTrue(TrayServicePlan.wanted(visible: [trayMusic], welcomeDone: true).contains(.music))
        XCTAssertFalse(TrayServicePlan.wanted(visible: [], welcomeDone: true).contains(.music))
    }
}
#endif
