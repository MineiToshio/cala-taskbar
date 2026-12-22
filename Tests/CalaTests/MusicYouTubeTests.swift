import Foundation

#if !CALA_MUSIC_CHECK
import JavaScriptCore
import XCTest
@testable import Cala
#endif

enum MusicYouTubeCases {
    // Minimal payloads follow ytmusicapi's library, playlist, search and continuation renderer paths.
    static let library = #"""
    {"contents":{"singleColumnBrowseResultsRenderer":{"tabs":[{},{"tabRenderer":{"content":{
     "sectionListRenderer":{"contents":[{"itemSectionRenderer":{"contents":[{"gridRenderer":{
       "items":[{"musicTwoRowItemRenderer":{"title":{"runs":[{"text":"New playlist"}]}}},
                {"musicTwoRowItemRenderer":{"title":{"runs":[{"text":"Foco","navigationEndpoint":{"browseEndpoint":{"browseId":"VLPL-focus"}}}]},
                   "subtitle":{"runs":[{"text":"12 canciones"}]},"thumbnailRenderer":{"musicThumbnailRenderer":{
                      "thumbnail":{"thumbnails":[{"url":"https://example.com/cover"}]}}}}}],
       "continuations":[{"nextContinuationData":{"continuation":"lib+/%=="}}]
     }}]}}]}
    }}}]}}}
    """#

    static let playlist = #"""
    {"contents":{"twoColumnBrowseResultsRenderer":{"secondaryContents":{"sectionListRenderer":{"contents":[{
      "musicPlaylistShelfRenderer":{"contents":[
        {"musicResponsiveListItemRenderer":{
          "flexColumns":[{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Luz"}]}}},
                         {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Björk","navigationEndpoint":{"browseEndpoint":{"browseId":"UCartist"}}}]}}}],
          "fixedColumns":[{"musicResponsiveListItemFixedColumnRenderer":{"text":{"runs":[{"text":"3:42"}]}}}],
          "overlay":{"musicItemThumbnailOverlayRenderer":{"content":{"musicPlayButtonRenderer":{
            "playNavigationEndpoint":{"watchEndpoint":{"videoId":"same","playlistId":"PL-focus","index":0,"params":"opaque%3D"}}
          }}}},"playlistItemData":{"playlistSetVideoId":"set-a"},
          "menu":{"menuRenderer":{"topLevelButtons":[{"likeButtonRenderer":{"likeStatus":"LIKE"}}]}}
        }}, null,
        {"musicResponsiveListItemRenderer":{
          "flexColumns":[{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Unavailable"}]}}}],
          "musicItemRendererDisplayPolicy":"MUSIC_ITEM_RENDERER_DISPLAY_POLICY_GREY_OUT",
          "menu":{"menuRenderer":{"items":[{"menuServiceItemRenderer":{"serviceEndpoint":{"playlistEditEndpoint":{
             "actions":[{"removedVideoId":"blocked","setVideoId":"set-b"}]}}}}]}}
        }},
        {"continuationItemRenderer":{"continuationEndpoint":{"commandExecutorCommand":{"commands":[
           {"continuationCommand":{"request":"OTHER","token":"ignore"}},
           {"continuationCommand":{"request":"CONTINUATION_REQUEST_TYPE_BROWSE","token":"playlist-2"}}
        ]}}}}
      ]}
    }]}}}}}
    """#

    static let appendedPlaylist = #"""
    {"onResponseReceivedActions":[{},{"appendContinuationItemsAction":{"continuationItems":[
       {"musicResponsiveListItemRenderer":{"playlistItemData":{"videoId":"same","playlistSetVideoId":"set-c"},
           "flexColumns":[{"musicResponsiveListItemFlexColumnRenderer":{"text":{"simpleText":"Luz again"}}}]}},
       {"continuationItemRenderer":{"continuationEndpoint":{"continuationCommand":{"token":"playlist-2"}}}}
    ]}}]}
    """#

    static let search = #"""
    {"contents":{"tabbedSearchResultsRenderer":{"tabs":[{"tabRenderer":{"content":{"sectionListRenderer":{"contents":[
        {"musicShelfRenderer":{"contents":[
           {"musicResponsiveListItemRenderer":{"flexColumns":[
              {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Luz","navigationEndpoint":{"watchEndpoint":{"videoId":"v1"}}}]}}},
              {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Björk","navigationEndpoint":{"browseEndpoint":{"browseId":"UCartist"}}},{"text":" • "},{"text":"3:42"}]}}}
           ]}}, {"musicResponsiveListItemRenderer":{"flexColumns":[]}}
        ],"continuations":[{"nextContinuationData":{"continuation":"s2"}}]}}
    ]}}}}]}}}
    """#

    static let queue = #"""
    {"signature":"7","selected":2,"items":[
      {"playlistPanelVideoRenderer":{"videoId":"same","title":{"simpleText":"First"}}},
      null,
      {"playlistPanelVideoWrapperRenderer":{
          "primaryRenderer":{"playlistPanelVideoRenderer":{"videoId":"same","title":{"runs":[{"text":"Again"}]}}},
          "counterpart":[{"counterpartRenderer":{"playlistPanelVideoRenderer":{"videoId":"alternate"}}}]
      }},
      {"playlistPanelVideoRenderer":{"videoId":"blocked","title":{"simpleText":"Blocked"},"unplayable":true}}
    ],"automix":[{"videoId":"suggested","title":{"simpleText":"Suggestion"}}]}
    """#

    static let all: [(String, () throws -> Bool)] = [
        ("YouTube Music direct and wrapped queue rows respect the same availability flags", {
            let flags: [[String: Any]] = [["unplayable": true], ["isPlayable": false], ["unplayableText": ""], [:]]
            for wrapped in [false, true] {
                let rows = flags.map { flags -> [String: Any] in
                    let track = flags.merging(["title": "Song", "videoId": "v"]) { current, _ in current }
                    let renderer = ["playlistPanelVideoRenderer": track]
                    return wrapped ? ["playlistPanelVideoWrapperRenderer": ["primaryRenderer": renderer]] : renderer
                }
                let queue = YTMQueue(YTMJSON(["signature": "fixture", "items": rows]), scope: "fixture")
                guard queue?.items.map(\.track.isPlayable) == [false, false, false, true],
                      queue?.items.compactMap(\.index) == [0, 1, 2, 3] else { return false }
            }
            return true
        }),
        ("YouTube Music library finds the populated tab, skips creation and retains the classic cursor", {
            let rows = try YTMParser.library(YTMJSON(json: library))
            let lists = rows.items.compactMap { YTMParser.playlist($0) }
            return lists.map(\.id) == ["PL-focus"] && lists.first?.trackCount == 12
                && lists.first?.artwork?.host == "example.com"
                && rows.continuation == YTMContinuation(token: "lib+/%==", inBody: false)
        }),
        ("YouTube Music grid continuation handles an empty page and an opaque cursor", {
            let rows = try YTMParser.library(YTMJSON(json: #"""
            {"continuationContents":{"gridContinuation":{"items":[],"continuations":[{"nextContinuationData":{"continuation":"next"}}]}}}
            """#))
            return rows.items.isEmpty && rows.continuation == YTMContinuation(token: "next", inBody: false)
        }),
        ("YouTube Music playlist parses duration, rating, endpoint and unavailable rows with original positions", {
            let rows = try YTMParser.tracks(YTMJSON(json: playlist))
            let items = rows.indexedItems.enumerated().compactMap { YTMParser.playlistItem($0.element, index: $0.offset) }
            let endpoint = try items.first?.track.endpoint.flatMap { String(data: $0, encoding: .utf8) }.map(YTMJSON.init(json:))
            return items.map(\.sourceIndex) == [0, 2] && items.map(\.setVideoID) == ["set-a", "set-b"]
                && items.first?.track.duration == 222 && items.first?.track.rating == .like
                && items.first?.track.artists.first?.name == "Björk" && items.last?.track.isPlayable == false
                && endpoint?["watchEndpoint"]["params"].string == "opaque%3D"
                && rows.continuation == YTMContinuation(token: "playlist-2", inBody: true)
        }),
        ("YouTube Music continuation preserves duplicate tracks and stops at a repeated token", {
            let rows = try YTMParser.tracks(YTMJSON(json: playlist))
            let collection = YTMCollection.playlist("PL-focus")
            let cursor = YTMCursor.advance(rows.continuation, after: nil, for: collection, scope: "account",
                                           count: rows.indexedItems.count)
            let next = try YTMParser.tracks(YTMJSON(json: appendedPlaylist))
            let item = next.indexedItems.first.flatMap { YTMParser.playlistItem($0, index: cursor?.offset ?? -1) }
            return cursor?.collection == collection && cursor?.scope == "account" && item?.sourceIndex == 3
                && item?.track.videoID == "same" && item?.setVideoID == "set-c"
                && YTMCursor.advance(next.continuation, after: cursor, for: collection, scope: "account", count: 1) == nil
        }),
        ("YouTube Music search skips incomplete rows and handles classic pagination and no results", {
            let rows = try YTMParser.search(YTMJSON(json: search))
            let songs = rows.flatMap(\.items).compactMap { YTMParser.track($0) }
            let next = try YTMParser.search(YTMJSON(json: #"""
            {"continuationContents":{"musicShelfContinuation":{"contents":[]}}}
            """#))
            let empty = try YTMParser.search(YTMJSON(json: #"""
            {"contents":{"sectionListRenderer":{"contents":[{"itemSectionRenderer":{"contents":[{"musicMessageRenderer":{}}]}}]}}}
            """#))
            let noContents = try YTMParser.search(YTMJSON(json: #"{"responseContext":{}}"#))
            return noContents.isEmpty && songs.map(\.videoID) == ["v1"] && songs.first?.duration == 222
                && rows.first?.continuation == YTMContinuation(token: "s2", inBody: false)
                && next.count == 1 && next[0].items.isEmpty && next[0].continuation == nil
                && empty.flatMap(\.items).compactMap { YTMParser.track($0) }.isEmpty
        }),
        ("YouTube Music distinguishes unexpected schema from an empty playlist", {
            let empty = try YTMParser.tracks(YTMJSON(json: #"""
            {"contents":{"twoColumnBrowseResultsRenderer":{"secondaryContents":{"sectionListRenderer":{"contents":[{"musicPlaylistShelfRenderer":{}}]}}}}}
            """#))
            return empty.items.isEmpty && (try? YTMParser.tracks(YTMJSON(json: #"{"contents":{"newRenderer":{}}}"#))) == nil
        }),
        ("YouTube Music queue keeps holes, wrapped variants, duplicate IDs and nonselectable suggestions", {
            let root = try YTMJSON(json: queue)
            guard let queue = YTMQueue(root, scope: "a"), queue.items.count == 4 else { return false }
            let selected = queue.items[1]
            let afterAccountChange = YTMQueue(root, scope: "b")
            let blocked = queue.items[2]
            let resolved = try queue.resolve(selected.id)
            return queue.items.map(\.index) == [0, 2, 3, nil] && Set(queue.items.map(\.id)).count == 4
                && selected.isCurrent && selected.videoIDs == ["same", "alternate"]
                && resolved.index == 2
                && (try? queue.resolve(blocked.id)) == nil && (try? queue.resolve(queue.items[3].id)) == nil
                && (try? afterAccountChange?.resolve(selected.id)) == nil
        }),
        ("YouTube Music search reads the third-column duration and keeps album metadata typed", {
            let raw = #"""
            {"musicResponsiveListItemRenderer":{"playlistItemData":{"videoId":"v"},"flexColumns":[
              {"musicResponsiveListItemFlexColumnRenderer":{"text":{"simpleText":"Song"}}},
              {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[
                {"text":"Artist","navigationEndpoint":{"browseEndpoint":{"browseId":"UCartist"}}}
              ]}}},
              {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"3:42"}]}}}
            ]}}
            """#
            let durationOnly = try YTMParser.track(YTMJSON(json: raw))
            let durationAndAlbum = raw.replacingOccurrences(of: #"{"text":"3:42"}"#, with: #"""
            {"text":"Album","navigationEndpoint":{"browseEndpoint":{"browseId":"MPREalbum"}}},
            {"text":" • "},{"text":"3:42"}
            """#)
            let both = try YTMParser.track(YTMJSON(json: durationAndAlbum))
            return durationOnly?.duration == 222 && durationOnly?.album == nil
                && both?.duration == 222 && both?.album == "Album" && both?.artists.first?.name == "Artist"
        }),
        ("YouTube Music mixes can continue an empty first page and retry the failed cursor", {
            let home = try YTMJSON(json: #"""
            {"contents":{"sectionListRenderer":{"contents":[{"musicCarouselShelfRenderer":{"contents":[]}}],
              "continuations":[{"nextContinuationData":{"continuation":"home%3D"}}]}}}
            """#)
            let first = try YTMParser.mixes(home)
            let next = YTMCursor.advance(first.continuation, after: nil, for: .mixes, scope: "a", count: 0)
            var state = YTMMixPages()
            state.begin()
            state.receive(YTMPage(items: [], next: next))
            guard state.items.isEmpty, state.next?.opaque == "home%3D" else { return false }
            state.loadMore()
            state.begin()
            state.fail(.transport(503))
            let failedRevision = state.revision
            guard state.error != nil, state.requested?.opaque == "home%3D" else { return false }
            state.retry()
            state.begin()
            guard state.revision > failedRevision, state.requested?.opaque == "home%3D", state.error == nil else { return false }
            let continuation = try YTMJSON(json: #"""
            {"continuationContents":{"sectionListContinuation":{"contents":[{"musicCarouselShelfRenderer":{"contents":[
              {"musicTwoRowItemRenderer":{"title":{"simpleText":"Mix"},
                 "navigationEndpoint":{"watchPlaylistEndpoint":{"playlistId":"RDmix"}}}}
            ]}}]}}}
            """#)
            let second = try YTMParser.mixes(continuation)
            state.receive(YTMPage(items: second.items.compactMap { YTMParser.playlist($0, mix: true) }, next: nil))
            return state.items.map(\.id) == ["RDmix"] && state.next == nil && !state.loading
        }),
        ("YouTube Music queue starts at the selected occurrence and preserves its source indices", {
            let root = try YTMJSON(json: queue)
            guard let parsed = YTMQueue(root, scope: "a") else { return false }
            let visible = YTMQueue.currentAndUpcoming(parsed.items, from: parsed.selectedIndex)
            let withoutCurrent = YTMQueue.currentAndUpcoming(parsed.items.filter { !$0.isCurrent }, from: parsed.selectedIndex)
            return visible.first?.isCurrent == true && visible.map(\.index) == [2, 3]
                && visible.map(\.id) == parsed.items[1...2].map(\.id) && withoutCurrent.map(\.index) == [3]
        }),
        ("YouTube Music play-next waits for queue readiness and checks for unparsed automix entries", {
            let unknown = YTMQueue(YTMJSON(nil), scope: "a")
            let empty = try YTMQueue(YTMJSON(json: #"{"signature":"1","items":[],"automix":[]}"#), scope: "a")
            let automix = try YTMQueue(YTMJSON(json: #"{"signature":"1","items":[],"automix":[null]}"#), scope: "a")
            let restoring = try YTMQueue(YTMJSON(json: #"{"signature":"1","items":[null],"selected":0,"automix":[]}"#), scope: "a")
            let ready = try YTMQueue(YTMJSON(json: queue), scope: "a")
            return unknown?.nextPlacement(idle: true) == nil && automix?.nextPlacement(idle: true) == nil
                && restoring?.nextPlacement(idle: false) == nil && empty?.nextPlacement(idle: false) == nil
                && empty?.nextPlacement(idle: true) == .start && ready?.nextPlacement(idle: false) == .insert(after: 2)
        }),
        ("YouTube Music promotes exactly one duplicate occurrence and preserves the rest of the queue", {
            let root = try YTMJSON(json: #"""
            {"signature":"1","selected":0,"entryKeys":["a","b","c-first","c-second"],"items":[
              {"videoId":"a","title":"A"},{"videoId":"b","title":"B"},
              {"videoId":"c","title":"C first"},{"videoId":"c","title":"C second"}]}
            """#)
            guard let queue = YTMQueue(root, scope: "a") else { return false }
            let move = try queue.promotion(of: queue.items[3].id)
            let alreadyNext = try queue.promotion(of: queue.items[1].id)
            return move?.fromIndex == 3 && move?.expectedKeys == ["a", "c-second", "b", "c-first"]
                && alreadyNext == nil && (try? queue.promotion(of: queue.items[0].id)) == nil
        }),
        ("YouTube Music playlist count uses the singular in both languages", {
            let one = YTMPlaylist.countLabels(1)
            let zero = YTMPlaylist.countLabels(0)
            let two = YTMPlaylist.countLabels(2)
            return one.english == "1 playlist" && one.spanish == "1 lista"
                && zero.english == "0 playlists" && zero.spanish == "0 listas"
                && two.english == "2 playlists" && two.spanish == "2 listas"
        }),
        ("YouTube Music rejects invalid track durations and insecure artwork URLs", {
            YTMParser.duration("1:00:05") == 3605 && YTMParser.duration("1:60") == nil
                && YTMParser.duration("NaN:01") == nil && YTMJSON.https("http://example.com/a") == nil
                && YTMJSON.https("//example.com/a")?.scheme == "https"
        })
    ]
}

#if !CALA_MUSIC_CHECK
final class MusicYouTubeTests: XCTestCase {
    func testInnerTubeAndQueueFixtures() throws {
        for (name, check) in MusicYouTubeCases.all { XCTAssertTrue(try check(), name) }
    }

    @MainActor func testLargeInnerTubePageDecodesAndBuildsModelsOffMainThread() async throws {
        let row = #"{"musicResponsiveListItemRenderer":{"playlistItemData":{"videoId":"v"},"flexColumns":[{"musicResponsiveListItemFlexColumnRenderer":{"text":{"simpleText":"A title"}}}]}}"#
        let page = #"{"continuationContents":{"musicShelfContinuation":{"contents":["#
            + Array(repeating: row, count: 1_000).joined(separator: ",") + "]}}}"
        let parsed = await YTMParseWorker.parse(page) { root in
            let rows = try YTMParser.tracks(root)
            return (Thread.isMainThread, rows.indexedItems.compactMap { YTMParser.track($0) }.count)
        }
        let (mainThread, count) = try parsed.get()
        XCTAssertFalse(mainThread)
        XCTAssertEqual(count, 1_000)

        let queueRow = #"{"videoId":"v","title":"A title"}"#
        let snapshot = #"{"scope":"fixture","queue":{"signature":"7","selected":499,"items":["#
            + Array(repeating: queueRow, count: 500).joined(separator: ",") + "]}}"
        let sampled = await YTMParseWorker.parse(snapshot) { root in
            (Thread.isMainThread, try YTMPlayerReading(root, revision: 4))
        }
        let (queueOnMain, reading) = try sampled.get()
        XCTAssertFalse(queueOnMain)
        XCTAssertEqual(reading.snapshot.queue?.count, 500)
        XCTAssertEqual(reading.snapshot.queue?.last?.id, "4:fixture:7:item:499")
        XCTAssertEqual(reading.snapshot.queueSelectedIndex, 499)

        let cancelled = Task { @MainActor in
            await YTMParseWorker.parse(page) { _ in 1 }
        }
        cancelled.cancel()
        guard case .failure(let error) = await cancelled.value else {
            return XCTFail("A cancelled page must never return models")
        }
        XCTAssertTrue(error is CancellationError)
    }

    func testClassicContinuationEncodesOnceAndKeepsRawPlus() throws {
        let js = try XCTUnwrap(JSContext())
        js.evaluateScript(MusicYouTubeScript.continuationParameters + """
        function encode(token) {
            const params = [];
            setContinuation({searchParams: {set: (key, value) => params.push(key + '=' + encodeURIComponent(value))}}, token);
            return params.join('&');
        }
        """)
        let encode = try XCTUnwrap(js.objectForKeyedSubscript("encode"))
        let expected = "ctoken=TOKEN%2B%2F%3D&continuation=TOKEN%2B%2F%3D"
        XCTAssertEqual(encode.call(withArguments: ["TOKEN+/="])?.toString(), expected)
        XCTAssertEqual(encode.call(withArguments: ["TOKEN%2B%2F%3D"])?.toString(), expected)
        XCTAssertEqual(encode.call(withArguments: ["TOKEN%253D"])?.toString(), "ctoken=TOKEN%253D&continuation=TOKEN%253D")
        XCTAssertNil(js.exception)
    }

    func testIdleSnapshotAndNavigateGuardRefuseToReplaceARestoringQueue() throws {
        let js = try playerFixture()
        let read = try XCTUnwrap(js.objectForKeyedSubscript("read"))
        let control = try XCTUnwrap(js.objectForKeyedSubscript("control"))
        func idle() throws -> Bool {
            let snapshot = try XCTUnwrap(read.call(withArguments: [""])?.toString())
            return try YTMJSON(json: snapshot)["idle"].bool ?? false
        }

        js.evaluateScript("state = null;")
        XCTAssertFalse(try idle())
        js.evaluateScript("state = {items: []};")
        XCTAssertTrue(try idle())
        for signal in ["state.automixItems = [null]", "video = {currentSrc: 'stream'}",
                       "video = {src: 'restoring'}", "video = {srcObject: {}}",
                       "video = {querySelector: () => ({})}", "navigator.mediaSession.metadata = {title: 'Song'}"] {
            js.evaluateScript("state = {items: []}; video = null; navigator.mediaSession.metadata = null; " + signal)
            XCTAssertFalse(try idle(), signal)
        }

        js.evaluateScript("state = {items: []}; video = null; navigator.mediaSession.metadata = null;")
        XCTAssertTrue(try idle())
        let command: [Any] = ["navigate", ["onlyIfIdle": true, "endpoint": [:]], "test:1"]
        XCTAssertEqual(control.call(withArguments: command)?.toString(), "ok")
        XCTAssertEqual(js.evaluateScript("event")?.toString(), "navigate")
        js.evaluateScript("state = null; event = null;")
        XCTAssertEqual(control.call(withArguments: command)?.toString(), "stale")
        XCTAssertTrue(js.evaluateScript("event === null")?.toBool() == true)
        XCTAssertNil(js.exception)
    }

    func testMoveDispatchPromotesOneOccurrenceAndPreservesDuplicates() throws {
        let js = try playerFixture()
        js.evaluateScript("""
        const a = {playlistPanelVideoRenderer: {videoId: 'a'}};
        const b = {playlistPanelVideoRenderer: {videoId: 'b'}};
        const c1 = {playlistPanelVideoRenderer: {videoId: 'c'}};
        const c2 = {playlistPanelVideoRenderer: {videoId: 'c'}};
        state = {items: [a, b, c1, c2], selectedItemIndex: 0};
        """)
        let read = try XCTUnwrap(js.objectForKeyedSubscript("read"))
        let control = try XCTUnwrap(js.objectForKeyedSubscript("control"))
        let beforeJSON = try XCTUnwrap(read.call(withArguments: [""])?.toString())
        let before = try XCTUnwrap(YTMQueue(try YTMJSON(json: beforeJSON)["queue"], scope: "a"))
        // These rows have the same video ID and no assigned row ID.
        XCTAssertEqual(Set(before.entryKeys.suffix(2)).count, 2)
        XCTAssertEqual(control.call(withArguments: ["promote", ["signature": before.signature, "selected": 0, "index": 3], "test:1"])?.toString(), "ok")
        XCTAssertEqual(js.evaluateScript("event.type")?.toString(), "MOVE_ITEM")
        XCTAssertTrue(js.evaluateScript("state.items[0] === a && state.items[1] === c2 && state.items[2] === b && state.items[3] === c1")?.toBool() == true)
        XCTAssertEqual(control.call(withArguments: ["promote", ["signature": before.signature, "selected": 0, "index": 3], "test:1"])?.toString(), "stale")
        XCTAssertNil(js.exception)
    }

    func testResponseScopeRejectsAnAccountChangeDuringParsing() throws {
        let js = try playerFixture()
        js.evaluateScript("function matches(expectedScope) {\n" + MusicYouTubeScript.contextMatches + "\n}")
        let matches = try XCTUnwrap(js.objectForKeyedSubscript("matches"))
        XCTAssertTrue(matches.call(withArguments: ["test:1"])?.toBool() == true)
        js.evaluateScript("accountIndex = 1;")
        XCTAssertFalse(matches.call(withArguments: ["test:1"])?.toBool() == true)
        XCTAssertNil(js.exception)
    }

    private func playerFixture() throws -> JSContext {
        let js = try XCTUnwrap(JSContext())
        js.evaluateScript("""
        const location = { origin: 'https://music.youtube.com', href: 'https://music.youtube.com/' };
        let accountIndex = 0;
        const window = { ytcfg: { get: key => key === 'LOGGED_IN' ? true : key === 'SESSION_INDEX' ? accountIndex : null } };
        const crypto = { randomUUID: () => 'test' };
        const navigator = {mediaSession: {metadata: null}};
        const URL = class { constructor() { this.searchParams = {get: () => null}; } };
        const CustomEvent = class {};
        let event = null;
        let state = null;
        let video = null;
        const bar = {querySelector: () => null, getAttribute: () => null};
        const app = {dispatchEvent: () => { event = 'navigate'; }};
        const queue = {getState: () => ({queue: state}), dispatch: value => {
            event = value;
            if (value.type === 'MOVE_ITEM') {
                const [item] = state.items.splice(value.payload.fromIndex, 1);
                state.items.splice(value.payload.toIndex, 0, item);
            }
        }};
        const document = {getElementById: () => null, querySelector: s =>
            s === 'ytmusic-player-queue' ? queue : s === 'ytmusic-player-bar' ? bar :
            s === 'video' ? video : s === 'ytmusic-app' ? app : null};
        """)
        js.evaluateScript("function read(expectedScope) {\n" + MusicYouTubeScript.snapshot + "\n}")
        js.evaluateScript("function control(command, args, expectedScope) {\n" + MusicYouTubeScript.control + "\n}")
        return js
    }

    @MainActor func testWebReplyTimeoutAndCancellationFinishOnce() async {
        let reply = MusicWebReply<String>()
        var completions: [@MainActor @Sendable (Result<String, Error>) -> Void] = []
        var aborts = 0
        do {
            _ = try await reply.run(timeout: .milliseconds(10), abort: { aborts += 1 }) { completions.append($0) }
            XCTFail("The missing JavaScript response should time out")
        } catch YTMError.timedOut {} catch { XCTFail("Unexpected error: \(error)") }
        completions.first?(.success("late"))
        XCTAssertEqual(aborts, 1)

        let started = expectation(description: "cancellable reply started")
        let task = Task { @MainActor in
            try await MusicWebReply<String>().run(timeout: .seconds(3), abort: { aborts += 1 }) {
                completions.append($0)
                started.fulfill()
            }
        }
        guard await XCTWaiter().fulfillment(of: [started], timeout: 2) == .completed else {
            task.cancel()
            _ = await task.result
            return XCTFail("The cancellable reply did not start")
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("The cancelled response should fail")
        } catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        completions.last?(.success("late"))
        XCTAssertEqual(aborts, 2)
    }

    func testQueueDispatchUsesAValidatedOccurrenceAndRejectsAStaleSelection() throws {
        let js = try XCTUnwrap(JSContext())
        js.evaluateScript("""
        const location = { origin: 'https://music.youtube.com' };
        const window = { ytcfg: { get: key => key === 'LOGGED_IN' ? true : null } };
        const crypto = { randomUUID: () => 'test' };
        let event;
        const items = [{playlistPanelVideoRenderer:{videoId:'a'}}, null, {playlistPanelVideoRenderer:{videoId:'a'}}];
        const q = {items, selectedItemIndex: 0, nextQueueItemId: 8};
        const queue = {getState: () => ({queue: q}), dispatch: value => { event = value; }};
        const document = {getElementById: () => null, querySelector: s => s === 'ytmusic-player-queue' ? queue : null};
        """)
        // The wrapper represents WebKit's named arguments without embedding any user input.
        js.evaluateScript("function control(command, args, expectedScope) {\n" + MusicYouTubeScript.control + "\n}")
        let control = try XCTUnwrap(js.objectForKeyedSubscript("control"))
        XCTAssertEqual(control.call(withArguments: ["jump", ["signature": "1", "selected": 0, "index": 2], "test:1"]).toString(), "ok")
        XCTAssertEqual(js.evaluateScript("event.payload").toInt32(), 2)
        js.evaluateScript("q.selectedItemIndex = 2; event = null;")
        XCTAssertEqual(control.call(withArguments: ["jump", ["signature": "1", "selected": 0, "index": 0], "test:1"]).toString(), "stale")
        XCTAssertTrue(js.evaluateScript("event === null").toBool())
        XCTAssertNil(js.exception)
    }
}
#endif
