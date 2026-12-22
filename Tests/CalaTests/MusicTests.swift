import Foundation

#if !CALA_MUSIC_CHECK
import JavaScriptCore
import XCTest
@testable import Cala
#endif

private enum MusicCases {
    static let chrome = MusicEndpoint.browser(app: .chrome, pid: 20, window: "1", tab: "2")
    static let brave = MusicEndpoint.browser(app: .brave, pid: 30, window: "3", tab: "4")
    static let embedded = MusicEndpoint.embedded

    static func player(_ endpoint: MusicEndpoint, _ playback: MusicPlayback) -> MusicPlayer {
        let track = MusicTrack(title: "Track", artist: nil, artwork: nil, duration: nil, position: nil)
        return MusicPlayer(endpoint: endpoint, reading: MusicReading(playback: playback, track: track))
    }

    static let all: [(String, () -> Bool)] = [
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
        ("A playing browser tab takes precedence over the idle Cala player", {
            var selection = MusicSelection()
            let players = [player(embedded, .paused), player(chrome, .playing)]
            selection.update(players, available: [.youtubeMusicCala, .youtubeMusic])
            return selection.active(in: players, idle: .youtubeMusicCala, preferred: .youtubeMusicCala)?.endpoint == chrome
        }),
        ("Among playing sources the preference wins, with the most recent playback as the automatic tie break", {
            var selection = MusicSelection()
            let available: Set<MusicSource> = [.youtubeMusicCala, .youtubeMusic]
            selection.update([player(embedded, .playing), player(chrome, .paused)], available: available)
            let players = [player(embedded, .playing), player(chrome, .playing)]
            selection.update(players, available: available)
            return selection.active(in: players, idle: .youtubeMusicCala, preferred: nil)?.endpoint == chrome
                && selection.active(in: players, idle: .youtubeMusicCala, preferred: .youtubeMusicCala)?.endpoint == embedded
        }),
        ("A manual switch survives polling and is cleared if the source becomes unavailable", {
            var selection = MusicSelection()
            let players = [player(embedded, .playing), player(chrome, .paused)]
            selection.update(players, available: [.youtubeMusicCala, .youtubeMusic])
            selection.select(.youtubeMusic)
            selection.update(players, available: [.youtubeMusicCala, .youtubeMusic])
            guard selection.active(in: players, idle: .youtubeMusicCala, preferred: nil)?.endpoint == chrome else { return false }
            let remaining = [player(embedded, .paused)]
            selection.update(remaining, available: [.youtubeMusicCala])
            return selection.overrideSource == nil
                && selection.active(in: remaining, idle: .youtubeMusicCala, preferred: nil)?.endpoint == embedded
        }),
        ("YouTube Music controls follow the most recently playing browser tab", {
            var selection = MusicSelection()
            selection.update([player(chrome, .playing), player(brave, .paused)], available: [.youtubeMusic])
            let players = [player(chrome, .playing), player(brave, .playing)]
            selection.update(players, available: [.youtubeMusic])
            return selection.active(in: players, idle: .youtubeMusic, preferred: nil)?.endpoint == brave
        }),
        ("Cala YouTube Music is the default idle source, then a browser tab, and nothing else", {
            MusicSelection.idleSource(available: [.youtubeMusicCala, .youtubeMusic],
                                      preferred: nil, embeddedEnabled: true) == .youtubeMusicCala
                && MusicSelection.idleSource(available: [.youtubeMusic], preferred: nil, embeddedEnabled: true) == .youtubeMusic
                && MusicSelection.idleSource(available: [.youtubeMusic], preferred: nil, embeddedEnabled: false) == .youtubeMusic
                && MusicSelection.idleSource(available: [], preferred: nil, embeddedEnabled: true) == nil
        }),
        ("An available browser tab backs up unsigned Cala YouTube Music and settings can prefer either source", {
            MusicSelection.idleSource(available: [.youtubeMusic], preferred: .youtubeMusicCala,
                                      embeddedEnabled: true) == .youtubeMusic
                && MusicSelection.idleSource(available: [.youtubeMusic, .youtubeMusicCala], preferred: .youtubeMusic,
                                             embeddedEnabled: true) == .youtubeMusic
                && MusicSelection.idleSource(available: [], preferred: .youtubeMusicCala, embeddedEnabled: false) == nil
        }),
        ("A paused browser tab is the player shown when it is the only source", {
            let players = [player(chrome, .paused)]
            var selection = MusicSelection()
            selection.update(players, available: [.youtubeMusic])
            return selection.active(in: players, idle: .youtubeMusic, preferred: nil)?.endpoint == chrome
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
        ("An Apple Event budget caps each event at the time left and refuses once it is spent", {
            let now = Date()
            let budget = MusicEventBudget(deadline: now.addingTimeInterval(4))
            return MusicEventBudget(deadline: nil).timeout(2, now: now) == 2
                && budget.timeout(2, now: now) == 2
                && budget.timeout(2, now: now.addingTimeInterval(3)).map { abs($0 - 1) < 0.001 } == true
                && budget.timeout(2, now: now.addingTimeInterval(4)) == nil
        }),
        ("Automation denial, disabled browser JavaScript and closed apps map to distinct outcomes", {
            MusicFailure.scriptError(-1743, app: .chrome) == .automationDenied
                && MusicFailure.scriptError(-1743, app: .brave) == .automationDenied
                && MusicFailure.scriptError(12, app: .chrome) == .javascriptDisabled
                && MusicFailure.scriptError(12, app: .brave) == .javascriptDisabled
                && MusicFailure.scriptError(-600, app: .chrome) == .unavailable
                && MusicFailure.scriptError(-609, app: .brave) == .unavailable
                && MusicFailure.scriptError(nil, app: .chrome) == .readFailed
        }),
        ("A missing reply, pending consent and unknown errors map to specific outcomes", {
            MusicFailure.scriptError(-1712, app: .brave) == .notResponding
                && MusicFailure.scriptError(-1712, app: .chrome) == .notResponding
                && MusicFailure.scriptError(-1744, app: .chrome) == .automationDenied
                && MusicFailure.scriptError(-1708, app: .brave) == .readFailed
                && MusicFailure.scriptError(-1728, app: .chrome) == .readFailed
        }),
        ("A hidden widget only polls browsers that had music tabs or are being discovered", {
            let running: [MusicApp: Int32] = [.chrome: 20, .brave: 30]
            return MusicPolling.targets(running: running, visible: false, knownTabs: [], discovering: []).isEmpty
                && MusicPolling.targets(running: running, visible: false, knownTabs: [.brave],
                                        discovering: []) == [.brave: 30]
                && MusicPolling.targets(running: running, visible: false, knownTabs: [],
                                        discovering: [.chrome]) == [.chrome: 20]
                && MusicPolling.targets(running: running, visible: true, knownTabs: [], discovering: []) == running
                && MusicPolling.targets(running: [:], visible: true, knownTabs: [.chrome], discovering: [.brave]).isEmpty
        }),
        ("An embedded load failure excludes the saved session and falls back to the paused browser tab", {
            var available: Set<MusicSource> = [.youtubeMusic]
            if MusicWebPolicy.isSelectable(session: .signedIn, reading: nil, failure: .playerLoadFailed) {
                available.insert(.youtubeMusicCala)
            }
            let players = [player(chrome, .paused)]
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
            guard gate.id == embeddedID, gate.begin(source: .youtubeMusic) == nil, gate.finish(embeddedID),
                  let firstID = gate.begin(source: .youtubeMusic) else { return false }
            gate.cancelExternal()
            guard let browserID = gate.begin(source: .youtubeMusic) else { return false }
            return !gate.finish(firstID) && gate.id == browserID && gate.finish(browserID)
        }),
        ("An unconfirmed Play reply remains a control error", {
            MusicControlReply.failure(for: "confirmPlayback") == .noControl
                && MusicControlReply.failure(for: "noControl") == .noControl
                && MusicControlReply.failure(for: "unavailable") == .unavailable
                && MusicControlReply.failure(for: "ok") == nil
        }),
        ("Opening the pane retries a failed prepared player once it can load", {
            MusicWebPolicy.shouldRecover(enabled: true, prepared: true, failed: true, loading: false)
                && !MusicWebPolicy.shouldRecover(enabled: false, prepared: true, failed: true, loading: false)
                && !MusicWebPolicy.shouldRecover(enabled: true, prepared: false, failed: true, loading: false)
                && !MusicWebPolicy.shouldRecover(enabled: true, prepared: true, failed: false, loading: false)
                && !MusicWebPolicy.shouldRecover(enabled: true, prepared: true, failed: true, loading: true)
        }),
        ("A current browser scan wins over its control failure and a replaced process loses its failure", {
            let old = MusicIssue(app: .chrome, failure: .noControl)
            let scan = MusicIssue(app: .chrome, failure: .javascriptDisabled)
            return MusicIssue.merging([scan], action: old) == [scan]
                && MusicIssue.merging([], action: old) == [old]
                && old.isCurrent(running: [.chrome: 20], previous: [.chrome: 20])
                && !old.isCurrent(running: [.chrome: 21], previous: [.chrome: 20])
        }),
        ("Only a successful read of the same app clears a stale Automation denial", {
            let chromeDenial = MusicIssue(app: .chrome, failure: .automationDenied)
            return chromeDenial.resolved(by: [.chrome, .brave])
                && !chromeDenial.resolved(by: [.brave])
                && !chromeDenial.resolved(by: [])
                && !MusicIssue(app: .chrome, failure: .noControl).resolved(by: [.chrome])
        }),
        ("The sign-in panel shows until the session is confirmed, closes by itself and then the full player opens", {
            MusicLoginPolicy.presentation(session: .signedOut) == .loginPanel
                && MusicLoginPolicy.presentation(session: .unknown) == .loginPanel
                && MusicLoginPolicy.presentation(session: .signedIn) == .fullPlayer
                && MusicLoginPolicy.completes(session: .signedIn, panelVisible: true)
                && !MusicLoginPolicy.completes(session: .signedIn, panelVisible: false)
                && !MusicLoginPolicy.completes(session: .signedOut, panelVisible: true)
                && !MusicLoginPolicy.completes(session: .unknown, panelVisible: true)
        }),
        ("The sign-in panel hangs from its widget, stays on screen and falls back to the middle of the screen", {
            let screen = CGRect(x: 0, y: 25, width: 1440, height: 875)
            let widget = CGRect(x: 600, y: 60, width: 316, height: 300)
            let beside = MusicLoginPolicy.frame(anchor: widget, visible: screen)
            let edge = MusicLoginPolicy.frame(anchor: CGRect(x: 1300, y: 60, width: 316, height: 300), visible: screen)
            let tall = MusicLoginPolicy.frame(anchor: widget, visible: CGRect(x: 0, y: 0, width: 1280, height: 500))
            let alone = MusicLoginPolicy.frame(anchor: nil, visible: screen)
            return beside.size == MusicLoginPolicy.size && beside.midX == widget.midX && beside.minY == widget.minY
                && edge.maxX == screen.maxX - MusicLoginPolicy.margin
                && tall.height == 500 - 2 * MusicLoginPolicy.margin && tall.maxY <= 500 - MusicLoginPolicy.margin
                && alone.midX == screen.midX && alone.midY == screen.midY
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
        XCTAssertEqual(MusicEventError.failure(MusicEventError(code: -1743), app: .chrome), .automationDenied)
        XCTAssertEqual(MusicEventError.failure(MusicEventError(code: -1712), app: .chrome), .notResponding)
        XCTAssertEqual(MusicEventError.failure(MusicEventError(code: 12), app: .brave), .javascriptDisabled)
        XCTAssertEqual(MusicEventError.failure(MusicFailure.unavailable, app: .brave), .unavailable)
        XCTAssertEqual(MusicEventError.failure(CocoaError(.fileNoSuchFile), app: .chrome), .readFailed)
        XCTAssertTrue(MusicEventError(code: -1728).isMissingObject)
        XCTAssertTrue(MusicEventError(code: -1719).isMissingObject)
        XCTAssertFalse(MusicEventError(code: -1712).isMissingObject)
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

        let browser = try XCTUnwrap(gate.begin(source: .youtubeMusic))
        gate.cancelEmbedded()
        XCTAssertEqual(gate.id, browser)
        XCTAssertFalse(gate.canStartEmbedded(browser, enabled: true))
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

    func testRetiredSpotifySettingsDecodeAndFallBackToYouTubeMusic() throws {
        // A config saved by an older Cala that preferred Spotify and still carries its enabled flag.
        let old = #"{"musicSpotifyEnabled":false,"musicPreferredSource":"spotify","musicEmbeddedEnabled":true}"#
        let config = try JSONDecoder().decode(Config.self, from: Data(old.utf8))
        XCTAssertEqual(config.musicPreferredSource, "")
        XCTAssertNil(MusicSource(rawValue: "spotify"))
        XCTAssertEqual(Config.musicSourceIDs, Set(MusicSource.allCases.map(\.rawValue)).union([""]))
        XCTAssertEqual(MusicSelection.idleSource(available: [.youtubeMusicCala, .youtubeMusic],
                                                 preferred: MusicSource(rawValue: config.musicPreferredSource),
                                                 embeddedEnabled: true), .youtubeMusicCala)
        let saved = try String(decoding: JSONEncoder().encode(config), as: UTF8.self)
        XCTAssertFalse(saved.contains("musicSpotifyEnabled"))
        // A valid preference is kept.
        let kept = try JSONDecoder().decode(Config.self, from: Data(#"{"musicPreferredSource":"youtubeMusic"}"#.utf8))
        XCTAssertEqual(kept.musicPreferredSource, MusicSource.youtubeMusic.rawValue)
    }
}
#endif
