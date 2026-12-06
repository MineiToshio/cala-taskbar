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

        let task = Task { @MainActor in
            try await MusicWebReply<String>().run(timeout: .seconds(3), abort: { aborts += 1 }) { completions.append($0) }
        }
        while completions.count < 2 { await Task.yield() }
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
