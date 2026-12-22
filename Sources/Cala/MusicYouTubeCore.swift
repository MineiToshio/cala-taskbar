import Foundation

enum YTMRating: String, Sendable { case like = "LIKE", dislike = "DISLIKE", neutral = "INDIFFERENT" }
enum YTMRepeat: String, CaseIterable, Sendable { case off, all, one }
enum YTMSearchKind: Hashable, Sendable {
    case songs, albums, artists, playlists

    var params: String {
        switch self {
        case .songs: "EgWKAQIIAWoMEA4QChADEAQQCRAF"
        case .albums: "EgWKAQIYAWoMEA4QChADEAQQCRAF"
        case .artists: "EgWKAQIgAWoMEA4QChADEAQQCRAF"
        case .playlists: "Eg-KAQwIABAAGAAgACgBMABqChAEEAMQCRAFEAo%3D"
        }
    }
}
enum YTMPlaylistKind: Sendable { case user, liked, mix, album }
enum YTMSession: Sendable { case unknown, signedIn, signedOut }
enum YTMError: Error {
    case sessionExpired, forbidden, quotaExceeded, rateLimited, transport(Int?)
    case timedOut, changedSchema, unsupported, unavailable, staleQueue, invalidCursor
}

enum YTMCollection: Hashable, Sendable {
    case library, mixes, playlist(String), search(String, YTMSearchKind?)
}

struct YTMContinuation: Equatable, Sendable {
    let token: String
    let inBody: Bool
}

struct YTMCursor: Sendable {
    let continuation: YTMContinuation
    let collection: YTMCollection
    let scope: String
    let offset: Int
    let seen: Set<String>
    var opaque: String { continuation.token }

    static func advance(_ continuation: YTMContinuation?, after previous: Self?, for collection: YTMCollection,
                        scope: String, count: Int) -> Self? {
        guard let continuation, !continuation.token.isEmpty else { return nil }
        var seen = previous?.seen ?? []
        guard seen.insert(continuation.token).inserted else { return nil }
        return Self(continuation: continuation, collection: collection, scope: scope,
                    offset: (previous?.offset ?? 0) + count, seen: seen)
    }
}

struct YTMPage<Item: Sendable>: Sendable {
    let items: [Item]
    let next: YTMCursor?
}
struct YTMArtist: Sendable {
    let name: String
    let browseID: String?
    let artwork: URL?
    var radioEndpoint: Data? = nil
}
struct YTMTrack: Sendable {
    let videoID: String?, title: String, artists: [YTMArtist], album: String?
    let duration: TimeInterval?, artwork: URL?
    var rating: YTMRating?
    let isPlayable: Bool
    var endpoint: Data? = nil
}
struct YTMPlaylist: Identifiable, Sendable {
    let id: String, title: String, kind: YTMPlaylistKind, artwork: URL?
    let author: String?, trackCount: Int?, isOwned: Bool?
    var endpoint: Data? = nil
}
extension YTMPlaylist {
    static func countLabels(_ count: Int) -> (english: String, spanish: String) {
        count == 1 ? ("1 playlist", "1 lista") : ("\(count) playlists", "\(count) listas")
    }
}

struct YTMMixPages {
    private(set) var items: [YTMPlaylist] = []
    private(set) var next: YTMCursor?
    private(set) var requested: YTMCursor?
    private(set) var loading = false
    private(set) var error: YTMError?
    private(set) var revision = 0

    mutating func reset() {
        let nextRevision = revision + 1
        self = Self()
        revision = nextRevision
    }

    mutating func begin() {
        loading = true
        error = nil
    }

    mutating func receive(_ page: YTMPage<YTMPlaylist>) {
        var seen = Set(items.map(\.id))
        items += page.items.filter { seen.insert($0.id).inserted }
        next = page.next
        loading = false
    }

    mutating func fail(_ error: YTMError) {
        self.error = error
        loading = false
    }

    mutating func loadMore() {
        guard let next else { return }
        requested = next
        revision += 1
    }

    mutating func retry() { revision += 1 }
}

struct YTMPlaylistItem: Sendable {
    let track: YTMTrack, sourceIndex: Int, setVideoID: String?
}
struct YTMAlbum: Sendable {
    let browseID: String, title: String, playlistID: String?, artists: [YTMArtist], artwork: URL?
}
struct YTMSearchResults: Sendable {
    var songs: YTMPage<YTMTrack>?
    var albums: YTMPage<YTMAlbum>?
    var artists: YTMPage<YTMArtist>?
    var playlists: YTMPage<YTMPlaylist>?
}
struct YTMQueueItem: Identifiable, Sendable {
    let id: String, index: Int?, track: YTMTrack, isCurrent: Bool
    let videoIDs: [String]
}
struct YTMSnapshot: Sendable {
    var session: YTMSession = .unknown
    var track: YTMTrack?
    var playing: Bool?
    var isMuted: Bool?
    var position: TimeInterval?
    var duration: TimeInterval?
    var volume: Double?
    var repeatMode: YTMRepeat?
    var queue: [YTMQueueItem]?
    var queueSelectedIndex: Int?
    var canShuffle = false
    var scope: String?
}
struct YTMPlayerReading: Sendable {
    let pageScope: String
    let snapshot: YTMSnapshot
    let queue: YTMQueue?
    let videoID: String?
    let playlistID: String?
    let sourceIndex: Int?
    let setVideoID: String?
    let idle: Bool

    init(_ root: YTMJSON, revision: Int) throws {
        guard let pageScope = root["scope"].string else { throw YTMError.changedSchema }
        self.pageScope = pageScope
        let scope = "\(revision):\(pageScope)"
        let queue = YTMQueue(root["queue"], scope: scope)
        self.queue = queue
        let id = root["videoId"].string
        let selected = root["selectedTrack"]
        let duration = root["duration"].double.flatMap { $0 > 0 ? $0 : nil }
        let track = root["title"].text.map { title in
            let artist = (selected["longBylineText"].text ?? root["artist"].text)
                .map { [YTMArtist(name: $0, browseID: nil, artwork: nil)] } ?? []
            return YTMTrack(videoID: id, title: title, artists: artist, album: nil, duration: duration,
                            artwork: selected["thumbnail"].artwork ?? YTMJSON.https(root["artwork"].string),
                            rating: root["rating"].string.flatMap(YTMRating.init(rawValue:)), isPlayable: id != nil)
        }
        snapshot = YTMSnapshot(session: Self.session(root), track: track, playing: root["playing"].bool,
                               isMuted: root["muted"].bool, position: root["position"].double,
                               duration: duration, volume: root["volume"].double.map { min(1, max(0, $0)) },
                               repeatMode: root["repeatMode"].string.flatMap(YTMRepeat.init(rawValue:)),
                               queue: queue?.items, queueSelectedIndex: queue?.selectedIndex,
                               canShuffle: root["canShuffle"].bool == true, scope: scope)
        videoID = id
        playlistID = root["playlistID"].string
        sourceIndex = root["sourceIndex"].int
        setVideoID = root["setVideoID"].string
        idle = root["idle"].bool == true
    }

    static func session(_ root: YTMJSON) -> YTMSession {
        switch root["session"].string {
        case "signedIn": .signedIn
        case "signedOut": .signedOut
        default: .unknown
        }
    }
}
enum YTMPlayable: Sendable {
    case track(videoID: String)
    case playlist(id: String, sourceIndex: Int?)
    case album(browseID: String, sourceIndex: Int?)
    case artistRadio(browseID: String)
}
@MainActor protocol YTMClient {
    func library(cursor: YTMCursor?) async throws -> YTMPage<YTMPlaylist>
    func mixes(cursor: YTMCursor?) async throws -> YTMPage<YTMPlaylist>
    func tracks(playlistID: String, cursor: YTMCursor?) async throws -> YTMPage<YTMPlaylistItem>
    func search(_ query: String, kind: YTMSearchKind?, cursor: YTMCursor?) async throws -> YTMSearchResults
    func play(_ target: YTMPlayable) async throws
    func setPlaying(_ playing: Bool) async throws
    func skipForward() async throws
    func skipBackward() async throws
    func jump(to queueItemID: String) async throws
    func playNext(videoID: String) async throws
    func promote(queueItemID: String) async throws
    func rateCurrent(_ rating: YTMRating) async throws
    func setVolume(_ fraction: Double) async throws
    func seek(to seconds: TimeInterval) async throws
    func shuffleQueue() async throws
    func setRepeat(_ mode: YTMRepeat) async throws
    func snapshots() -> AsyncStream<YTMSnapshot>
}

struct YTMJSON {
    let raw: Any?
    init(_ raw: Any?) { self.raw = raw }

    init(json: String) throws {
        guard let value = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
            throw YTMError.changedSchema
        }
        self.init(value)
    }

    subscript(key: String) -> Self { Self(dictionary?[key]) }
    subscript(index: Int) -> Self { Self(array.flatMap { $0.indices.contains(index) ? $0[index].raw : nil }) }
    var dictionary: [String: Any]? { raw as? [String: Any] }
    var array: [Self]? { (raw as? [Any])?.map(Self.init) }
    var elements: [Self] { array ?? [] }
    var string: String? { (raw as? String).flatMap { $0.isEmpty ? nil : $0 } }
    var int: Int? { raw as? Int }
    var double: Double? { (raw as? Double).flatMap { $0.isFinite ? $0 : nil } }
    var bool: Bool? { raw as? Bool }

    var text: String? {
        let value = string ?? self["simpleText"].string ?? self["text"].string
            ?? self["runs"].elements.compactMap { $0["text"].string }.joined()
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var artwork: URL? {
        self["thumbnails"].elements.reversed().compactMap { Self.https($0["url"].string) }.first
    }

    var data: Data? {
        guard let dictionary else { return nil }
        return try? JSONSerialization.data(withJSONObject: dictionary)
    }

    static func https(_ string: String?) -> URL? {
        guard let string, let url = URL(string: string.hasPrefix("//") ? "https:" + string : string),
              url.scheme == "https", url.host != nil, url.user == nil, url.password == nil else { return nil }
        return url
    }
}

enum YTMParseWorker {
    static func parse<T: Sendable>(_ json: String,
                                  models: @escaping @Sendable (YTMJSON) throws -> T) async -> Result<T, Error> {
        if Task.isCancelled { return .failure(CancellationError()) }
        let worker = Task.detached(priority: .userInitiated) {
            Result {
                try Task.checkCancellation()
                let root = try YTMJSON(json: json)
                try Task.checkCancellation()
                let result = try models(root)
                try Task.checkCancellation()
                return result
            }
        }
        let result = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        return Task.isCancelled ? .failure(CancellationError()) : result
    }
}

enum YTMParser {
    struct Rows {
        let items: [YTMJSON]
        let continuation: YTMContinuation?

        // Count every slot, including unparseable and unavailable tracks, while excluding page markers.
        var indexedItems: [YTMJSON] { items.filter { $0["continuationItemRenderer"].dictionary == nil } }
    }

    static func playlistID(_ id: String) -> String { id.hasPrefix("VL") ? String(id.dropFirst(2)) : id }

    static func library(_ root: YTMJSON) throws -> Rows {
        if let rows = continuation(root, ["gridContinuation", "musicShelfContinuation"]) { return rows }
        if let grid = sections(root).flatMap(flattenSection).first(where: { $0["gridRenderer"].dictionary != nil }) {
            return try rows(grid["gridRenderer"])
        }
        if let rows = appended(root) { return rows }
        if explicitlyEmpty(root) { return Rows(items: [], continuation: nil) }
        throw YTMError.changedSchema
    }

    static func mixes(_ root: YTMJSON) throws -> Rows {
        let section = root["continuationContents"]["sectionListContinuation"]
        let groups = section["contents"].array ?? sections(root)
        guard !groups.isEmpty || section["contents"].array != nil || explicitlyEmpty(root) else {
            throw YTMError.changedSchema
        }
        let carousels = groups.flatMap(flattenSection).flatMap { $0["musicCarouselShelfRenderer"]["contents"].elements }
        let page = section.dictionary == nil ? sectionLists(root).first : section
        return Rows(items: carousels, continuation: page.flatMap(classicToken))
    }

    static func tracks(_ root: YTMJSON) throws -> Rows {
        if let rows = appended(root) ?? continuation(root, ["musicPlaylistShelfContinuation", "musicShelfContinuation"]) {
            return rows
        }
        for section in sections(root).flatMap(flattenSection) {
            for key in ["musicPlaylistShelfRenderer", "musicShelfRenderer"] {
                let shelf = section[key]
                if shelf.dictionary != nil { return try rows(shelf, allowMissingContents: key == "musicPlaylistShelfRenderer") }
            }
        }
        if explicitlyEmpty(root) { return Rows(items: [], continuation: nil) }
        throw YTMError.changedSchema
    }

    static func search(_ root: YTMJSON, initial: Bool = true) throws -> [Rows] {
        if let rows = continuation(root, ["musicShelfContinuation"]) ?? appended(root) { return [rows] }
        let lists = sectionLists(root)
        guard !lists.isEmpty else {
            if initial && root["contents"].raw == nil && root["responseContext"].dictionary != nil { return [] }
            throw YTMError.changedSchema
        }
        return try lists.flatMap { list in
            try list["contents"].elements.flatMap { section -> [Rows] in
                if let card = section["musicCardShelfRenderer"].dictionary {
                    let contents = [YTMJSON(["musicCardShelfRenderer": card])] + YTMJSON(card)["contents"].elements
                    return [Rows(items: contents, continuation: nil)]
                }
                let shelf = section["musicShelfRenderer"]
                if shelf.dictionary != nil { return [try rows(shelf)] }
                return flattenSection(section).map { Rows(items: [$0], continuation: nil) }
            }
        }
    }

    static func playlist(_ item: YTMJSON, mix: Bool = false) -> YTMPlaylist? {
        let card = item["musicTwoRowItemRenderer"]
        let row = item["musicResponsiveListItemRenderer"]
        let title = card["title"].dictionary != nil ? card["title"] : row["flexColumns"][0]["musicResponsiveListItemFlexColumnRenderer"]["text"]
        let browse = card["navigationEndpoint"]["browseEndpoint"].stringID
            ?? title["runs"][0]["navigationEndpoint"]["browseEndpoint"].stringID
            ?? row["navigationEndpoint"]["browseEndpoint"].stringID
        let action = watch(card["navigationEndpoint"]) ?? watch(card["thumbnailOverlay"]["musicItemThumbnailOverlayRenderer"]["content"]["musicPlayButtonRenderer"]["playNavigationEndpoint"])
        let watchList = action?["watchPlaylistEndpoint"]["playlistId"].string ?? action?["watchEndpoint"]["playlistId"].string
        guard let name = title.text, let rawID = browse ?? watchList,
              rawID.hasPrefix("VL") || watchList != nil || rawID == "LM" else { return nil }
        let id = playlistID(rawID)
        let subtitle = card["subtitle"].dictionary != nil ? card["subtitle"] : row["flexColumns"][1]["musicResponsiveListItemFlexColumnRenderer"]["text"]
        let count = subtitle["runs"].elements.compactMap { run -> Int? in
            guard let text = run.text, text.contains(where: \.isLetter) else { return nil }
            let first = text.prefix { $0.isNumber || ",.\u{00A0}\u{202F}".contains($0) }
            return Int(first.filter(\.isNumber))
        }.last
        return YTMPlaylist(id: id, title: name, kind: id == "LM" ? .liked : (mix ? .mix : .user),
                           artwork: card["thumbnailRenderer"]["musicThumbnailRenderer"]["thumbnail"].artwork
                               ?? row["thumbnail"]["musicThumbnailRenderer"]["thumbnail"].artwork,
                           author: artists(subtitle).first?.name, trackCount: count,
                           isOwned: card["isOwned"].bool, endpoint: action?.data)
    }

    static func track(_ item: YTMJSON, fromPlaylist: Bool = false) -> YTMTrack? {
        let row = item["musicResponsiveListItemRenderer"]
        let card = item["musicCardShelfRenderer"]
        let columns = row["flexColumns"].elements.map { $0["musicResponsiveListItemFlexColumnRenderer"]["text"] }
        let title = columns.first ?? YTMJSON(nil)
        let details = columns.count > 1 ? Array(columns.dropFirst()) : [card["subtitle"]]
        let runs = details.flatMap { $0["runs"].array ?? [$0] }
        let play = row["overlay"]["musicItemThumbnailOverlayRenderer"]["content"]["musicPlayButtonRenderer"]
        let edit = row["menu"]["menuRenderer"]["items"].elements.lazy
            .flatMap { $0["menuServiceItemRenderer"]["serviceEndpoint"]["playlistEditEndpoint"]["actions"].elements }
            .first { $0["removedVideoId"].string != nil || $0["setVideoId"].string != nil }
        let endpoint = watch(play["playNavigationEndpoint"]) ?? watch(title["runs"][0]["navigationEndpoint"])
            ?? watch(row["navigationEndpoint"]) ?? watch(card["onTap"]) ?? watch(card["title"]["runs"][0]["navigationEndpoint"])
            ?? card["buttons"].elements.lazy.compactMap { watch($0["buttonRenderer"]["navigationEndpoint"]) }.first
        let id = endpoint?["watchEndpoint"]["videoId"].string ?? row["playlistItemData"]["videoId"].string
            ?? edit?["removedVideoId"].string
        let displayPolicy = row["musicItemRendererDisplayPolicy"].string ?? ""
        let playable = id != nil && !displayPolicy.contains("GREY_OUT") && row["isPlayable"].bool != false
        guard let name = title.text ?? card["title"].text, playable || fromPlaylist else { return nil }
        let albumRun = runs.first {
            let browse = $0["navigationEndpoint"]["browseEndpoint"]
            return browse.stringID?.hasPrefix("MPRE") == true
                || browse["browseEndpointContextSupportedConfigs"]["browseEndpointContextMusicConfig"]["pageType"].string == "MUSIC_PAGE_TYPE_ALBUM"
        }
        // Playlist shelves can put the unlinked album title in its own column.
        let playlistAlbum = fromPlaylist && columns.count > 2 ? columns[2].text : nil
        let album = albumRun?.text ?? playlistAlbum.flatMap { duration($0) == nil ? $0 : nil }
        let linked = linkedArtists(in: runs)
        let trackArtists = linked.isEmpty ? details.first.map { artists($0) } ?? [] : linked
        let like = row["menu"]["menuRenderer"]["topLevelButtons"].elements
            .compactMap { $0["likeButtonRenderer"]["likeStatus"].string }.first
        let fixed = row["fixedColumns"].elements
            .compactMap { duration($0["musicResponsiveListItemFixedColumnRenderer"]["text"].text) }.first
        return YTMTrack(videoID: id, title: name, artists: trackArtists, album: album,
                        duration: fixed ?? runs.lazy.filter { $0["navigationEndpoint"].dictionary == nil }
                            .compactMap { duration($0.text) }.first,
                        artwork: row["thumbnail"]["musicThumbnailRenderer"]["thumbnail"].artwork
                            ?? card["thumbnail"]["musicThumbnailRenderer"]["thumbnail"].artwork,
                        rating: like.flatMap(YTMRating.init(rawValue:)), isPlayable: playable, endpoint: endpoint?.data)
    }

    static func playlistItem(_ item: YTMJSON, index: Int) -> YTMPlaylistItem? {
        guard let track = track(item, fromPlaylist: true) else { return nil }
        let row = item["musicResponsiveListItemRenderer"]
        let setID = row["playlistItemData"]["playlistSetVideoId"].string ?? row["playlistItemData"]["setVideoId"].string
            ?? row["menu"]["menuRenderer"]["items"].elements.lazy
                .flatMap { $0["menuServiceItemRenderer"]["serviceEndpoint"]["playlistEditEndpoint"]["actions"].elements }
                .compactMap { $0["setVideoId"].string }.first
        return YTMPlaylistItem(track: track, sourceIndex: index, setVideoID: setID)
    }

    static func album(_ item: YTMJSON) -> YTMAlbum? {
        let row = item["musicResponsiveListItemRenderer"]
        let card = item["musicCardShelfRenderer"]
        let title = row["flexColumns"][0]["musicResponsiveListItemFlexColumnRenderer"]["text"]
        guard let id = (row["navigationEndpoint"]["browseEndpoint"].stringID
                        ?? title["runs"][0]["navigationEndpoint"]["browseEndpoint"].stringID
                        ?? card["title"]["runs"][0]["navigationEndpoint"]["browseEndpoint"].stringID),
              id.hasPrefix("MPRE"), let name = title.text ?? card["title"].text else { return nil }
        let play = row["overlay"]["musicItemThumbnailOverlayRenderer"]["content"]["musicPlayButtonRenderer"]["playNavigationEndpoint"]
        return YTMAlbum(browseID: id, title: name,
                        playlistID: play["watchPlaylistEndpoint"]["playlistId"].string ?? play["watchEndpoint"]["playlistId"].string,
                        artists: artists(row["flexColumns"][1]["musicResponsiveListItemFlexColumnRenderer"]["text"]),
                        artwork: row["thumbnail"]["musicThumbnailRenderer"]["thumbnail"].artwork)
    }

    static func artist(_ item: YTMJSON) -> YTMArtist? {
        let row = item["musicResponsiveListItemRenderer"]
        let card = item["musicCardShelfRenderer"]
        let title = row["flexColumns"][0]["musicResponsiveListItemFlexColumnRenderer"]["text"]
        guard let id = row["navigationEndpoint"]["browseEndpoint"].stringID
                ?? title["runs"][0]["navigationEndpoint"]["browseEndpoint"].stringID
                ?? card["title"]["runs"][0]["navigationEndpoint"]["browseEndpoint"].stringID,
              id.hasPrefix("UC") || id.hasPrefix("MPLA"), let name = title.text ?? card["title"].text else { return nil }
        return YTMArtist(name: name, browseID: id, artwork: row["thumbnail"]["musicThumbnailRenderer"]["thumbnail"].artwork,
                         radioEndpoint: radioEndpoint(row["menu"]["menuRenderer"]["items"].elements))
    }

    static func radioEndpoint(_ menu: [YTMJSON]) -> Data? {
        let endpoints = menu.compactMap { watch($0["menuNavigationItemRenderer"]["navigationEndpoint"]) }
        return (endpoints.first { endpoint in
            let id = endpoint["watchEndpoint"]["playlistId"].string ?? endpoint["watchPlaylistEndpoint"]["playlistId"].string
            return id?.hasPrefix("RD") == true
        } ?? endpoints.first)?.data
    }

    static func duration(_ raw: String?) -> TimeInterval? {
        guard let raw else { return nil }
        let pieces = raw.split(separator: ":", omittingEmptySubsequences: false)
        let numbers = pieces.compactMap { Double($0) }
        guard (2...3).contains(pieces.count), numbers.count == pieces.count,
              numbers.allSatisfy({ $0.isFinite && $0 >= 0 }), numbers.dropFirst().allSatisfy({ $0 < 60 }) else { return nil }
        let total = numbers.reduce(0) { $0 * 60 + $1 }
        return total.isFinite ? total : nil
    }

    private static func linkedArtists(in runs: [YTMJSON]) -> [YTMArtist] {
        runs.compactMap { run in
            guard let id = run["navigationEndpoint"]["browseEndpoint"].stringID, let name = run.text,
                  id.hasPrefix("UC") || id.hasPrefix("MPLA") else { return nil }
            return YTMArtist(name: name, browseID: id, artwork: nil)
        }
    }

    private static func artists(_ text: YTMJSON) -> [YTMArtist] {
        let runs = text["runs"].elements
        let linked = linkedArtists(in: runs)
        if !linked.isEmpty { return linked }
        let first = runs.first
        guard let name = first?.text ?? text["simpleText"].text, duration(name) == nil,
              first?["navigationEndpoint"]["browseEndpoint"].stringID == nil else { return [] }
        return [YTMArtist(name: name, browseID: nil, artwork: nil)]
    }

    static func watch(_ endpoint: YTMJSON) -> YTMJSON? {
        endpoint["watchEndpoint"]["videoId"].string != nil
            || endpoint["watchEndpoint"]["playlistId"].string != nil
            || endpoint["watchPlaylistEndpoint"]["playlistId"].string != nil ? endpoint : nil
    }

    private static func sectionLists(_ root: YTMJSON) -> [YTMJSON] {
        let contents = root["contents"]
        let twoColumn = contents["twoColumnBrowseResultsRenderer"]
        let tabs = ["singleColumnBrowseResultsRenderer", "tabbedSearchResultsRenderer", "twoColumnBrowseResultsRenderer"]
            .flatMap { contents[$0]["tabs"].elements }
        return ([twoColumn["secondaryContents"]["sectionListRenderer"], contents["sectionListRenderer"],
                 root["sectionListRenderer"]] + tabs.map { $0["tabRenderer"]["content"]["sectionListRenderer"] })
            .filter { $0.dictionary != nil }
    }

    private static func sections(_ root: YTMJSON) -> [YTMJSON] {
        sectionLists(root).flatMap { $0["contents"].elements }
    }

    private static func flattenSection(_ section: YTMJSON) -> [YTMJSON] {
        section["itemSectionRenderer"]["contents"].array ?? [section]
    }

    private static func explicitlyEmpty(_ root: YTMJSON) -> Bool {
        let lists = sectionLists(root)
        return !lists.isEmpty && lists.allSatisfy { list in
            guard let items = list["contents"].array else { return false }
            return items.flatMap(flattenSection).allSatisfy { $0["musicMessageRenderer"].dictionary != nil
                || $0["messageRenderer"].dictionary != nil }
        }
    }

    private static func rows(_ renderer: YTMJSON, allowMissingContents: Bool = false) throws -> Rows {
        guard let items = renderer["items"].array ?? renderer["contents"].array else {
            if allowMissingContents && renderer["contents"].raw == nil {
                return Rows(items: [], continuation: classicToken(renderer))
            }
            throw YTMError.changedSchema
        }
        return Rows(items: items, continuation: itemToken(items) ?? classicToken(renderer))
    }

    private static func classicToken(_ renderer: YTMJSON) -> YTMContinuation? {
        for continuation in renderer["continuations"].elements {
            for key in ["nextContinuationData", "nextRadioContinuationData"] {
                if let token = continuation[key]["continuation"].string {
                    return YTMContinuation(token: token, inBody: false)
                }
            }
        }
        return nil
    }

    private static func itemToken(_ items: [YTMJSON]) -> YTMContinuation? {
        for item in items.reversed() {
            let endpoint = item["continuationItemRenderer"]["continuationEndpoint"]
            let command = endpoint["commandExecutorCommand"]["commands"].elements
                .first { $0["continuationCommand"]["request"].string == "CONTINUATION_REQUEST_TYPE_BROWSE" }
            if let token = endpoint["continuationCommand"]["token"].string ?? command?["continuationCommand"]["token"].string {
                return YTMContinuation(token: token, inBody: true)
            }
        }
        return nil
    }

    private static func appended(_ root: YTMJSON) -> Rows? {
        let batches = root["onResponseReceivedActions"].elements.compactMap {
            $0["appendContinuationItemsAction"]["continuationItems"].array
        }
        guard !batches.isEmpty else { return nil }
        let items = batches.flatMap { $0 }
        return Rows(items: items, continuation: itemToken(items))
    }

    private static func continuation(_ root: YTMJSON, _ keys: [String]) -> Rows? {
        keys.lazy.compactMap { try? rows(root["continuationContents"][$0]) }.first
    }
}

private extension YTMJSON {
    var stringID: String? { self["browseId"].string }
}

struct YTMQueue: Sendable {
    enum NextPlacement: Equatable {
        case start, insert(after: Int)
    }

    struct Promotion {
        let fromIndex: Int
        let expectedKeys: [String]
    }

    let signature: String
    let selectedIndex: Int?
    let items: [YTMQueueItem]
    let entryKeys: [String]
    private let isEmpty: Bool

    init?(_ root: YTMJSON, scope: String) {
        guard let entries = root["items"].array, let signature = root["signature"].string else { return nil }
        self.signature = signature
        selectedIndex = root["selected"].int.flatMap { entries.indices.contains($0) ? $0 : nil }
        let keys = root["entryKeys"].elements.compactMap { $0.raw as? String }
        entryKeys = keys.count == entries.count ? keys : []
        let automix = root["automix"].elements
        isEmpty = entries.isEmpty && automix.isEmpty
        let selected = selectedIndex
        let group = "\(scope):\(signature)"
        items = entries.enumerated().compactMap { index, entry in
            Self.item(entry, id: "\(group):item:\(index)", index: index, current: index == selected)
        } + automix.enumerated().compactMap { index, entry in
            Self.item(entry, id: "\(group):automix:\(index)", index: nil, current: false)
        }
    }

    func nextPlacement(idle: Bool) -> NextPlacement? {
        if let selectedIndex, items.contains(where: \.isCurrent) { return .insert(after: selectedIndex) }
        return idle && isEmpty ? .start : nil
    }

    func promotion(of id: String) throws -> Promotion? {
        let item = try resolve(id)
        guard let source = item.index, let selectedIndex, source > selectedIndex else { throw YTMError.staleQueue }
        let destination = selectedIndex + 1
        if source == destination { return nil }
        guard entryKeys.indices.contains(source) else { throw YTMError.staleQueue }
        var expectedKeys = entryKeys
        let key = expectedKeys.remove(at: source)
        expectedKeys.insert(key, at: destination)
        return Promotion(fromIndex: source, expectedKeys: expectedKeys)
    }

    static func currentAndUpcoming(_ items: [YTMQueueItem], from selectedIndex: Int?) -> [YTMQueueItem] {
        items.filter { $0.index.map { $0 >= (selectedIndex ?? 0) } ?? false }
    }

    func resolve(_ id: String) throws -> YTMQueueItem {
        guard let item = items.first(where: { $0.id == id && $0.index != nil && $0.track.isPlayable }) else {
            throw YTMError.staleQueue
        }
        return item
    }

    private static func item(_ item: YTMJSON, id: String, index: Int?, current: Bool) -> YTMQueueItem? {
        let wrapper = item["playlistPanelVideoWrapperRenderer"]
        let primary = wrapper["primaryRenderer"]["playlistPanelVideoRenderer"]
        let direct = item["playlistPanelVideoRenderer"]
        let row = primary.dictionary != nil ? primary : (direct.dictionary != nil ? direct : item)
        guard let title = row["title"].text else { return nil }
        let videoID = row["videoId"].string
        let artist = (row["longBylineText"].text ?? row["shortBylineText"].text)
            .map { [YTMArtist(name: $0, browseID: nil, artwork: nil)] } ?? []
        let variants = wrapper["counterpart"].elements.compactMap {
            $0["counterpartRenderer"]["playlistPanelVideoRenderer"]["videoId"].string
        } + item["variants"].elements.compactMap(\.string)
        let track = YTMTrack(videoID: videoID, title: title, artists: artist, album: nil,
                             duration: YTMParser.duration(row["lengthText"].text), artwork: row["thumbnail"].artwork,
                             rating: nil, isPlayable: videoID != nil && row["unplayable"].bool != true
                                 && row["isPlayable"].bool != false && row["unplayableText"].raw == nil)
        return YTMQueueItem(id: id, index: index, track: track, isCurrent: current,
                            videoIDs: [videoID].compactMap { $0 } + variants)
    }
}
