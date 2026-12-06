import CryptoKit
import Foundation
import WebKit

@MainActor
final class MusicYouTubeClient: YTMClient {
    private enum Endpoint: String {
        case browse, search, next
        case like = "like/like", dislike = "like/dislike", removeLike = "like/removelike"
        case getQueue = "music/get_queue"
    }

    private struct Context {
        let view: WKWebView
        let revision: Int
        let scope: String
        let session: YTMSession
    }

    private struct Reading {
        let context: Context
        let snapshot: YTMSnapshot
        let queue: YTMQueue?
        let videoID: String?
        let playlistID: String?
        let sourceIndex: Int?
        let setVideoID: String?
        let idle: Bool
    }

    private unowned let player: MusicWebPlayer
    private var scope: String?
    private var tracksByPlaylist: [String: [Int: YTMPlaylistItem]] = [:]
    private var trackEndpoints: [String: Data] = [:]
    private var playlistEndpoints: [String: Data] = [:]
    private var albumPlaylists: [String: String] = [:]
    private var artistEndpoints: [String: Data] = [:]
    private var confirmedRatings: [String: YTMRating] = [:]
    private var mutating = false

    init(player: MusicWebPlayer) { self.player = player }

    func recover() { if player.isPrepared { player.recover() } }

    func invalidate() {
        scope = nil
        tracksByPlaylist.removeAll()
        trackEndpoints.removeAll()
        playlistEndpoints.removeAll()
        albumPlaylists.removeAll()
        artistEndpoints.removeAll()
        confirmedRatings.removeAll()
    }

    func library(cursor: YTMCursor?) async throws -> YTMPage<YTMPlaylist> {
        let collection = YTMCollection.library
        let context = try await contextFor(.browse)
        let scope = context.scope
        let page = try await request(.browse, ["browseId": "FEmusic_liked_playlists"],
                                     context: context, cursor: cursor, collection: collection, account: true) { root in
            let rows = try YTMParser.library(root)
            return Self.page(rows.indexedItems.compactMap { YTMParser.playlist($0) }, rows: rows,
                        cursor: cursor, collection: collection, scope: scope)
        }
        cache(playlists: page.items)
        return page
    }

    func mixes(cursor: YTMCursor?) async throws -> YTMPage<YTMPlaylist> {
        let collection = YTMCollection.mixes
        let context = try await contextFor(.browse)
        let scope = context.scope
        let page = try await request(.browse, ["browseId": "FEmusic_home"], context: context,
                                     cursor: cursor, collection: collection, account: true) { root in
            let rows = try YTMParser.mixes(root)
            let mixes = rows.indexedItems.compactMap { YTMParser.playlist($0, mix: true) }
                .filter { $0.id.hasPrefix("RD") && $0.endpoint != nil }
            return Self.page(mixes, rows: rows, cursor: cursor, collection: collection, scope: scope)
        }
        cache(playlists: page.items)
        return page
    }

    func tracks(playlistID: String, cursor: YTMCursor?) async throws -> YTMPage<YTMPlaylistItem> {
        let id = YTMParser.playlistID(playlistID)
        let context = try await contextFor(.browse)
        let scope = context.scope
        let target = YTMCollection.playlist(id)
        let account = id == "LM" || (!id.hasPrefix("RD") && context.session == .signedIn)
        let usesPreview = id.hasPrefix("RD")
        let endpoint: Endpoint = usesPreview ? .next : .browse
        var payload: [String: Any] = ["browseId": id.hasPrefix("MPRE") ? id : "VL" + id]
        if usesPreview {
            payload = Self.previewPayload(videoID: nil, playlistID: id)
            if let endpoint = decode(playlistEndpoints[id]) {
                let watch = endpoint["watchPlaylistEndpoint"].dictionary ?? endpoint["watchEndpoint"].dictionary ?? [:]
                for key in ["params", "videoId", "index"] { payload[key] = watch[key] }
            }
        }
        let result = try await request(endpoint, payload, context: context, cursor: cursor,
                                       collection: target, account: account) { root in
            let rows = try usesPreview ? Self.previewRows(root) : YTMParser.tracks(root)
            let offset = cursor?.offset ?? 0
            let tracks = rows.indexedItems.enumerated().compactMap { index, row -> YTMPlaylistItem? in
                if usesPreview,
                   let parsed = YTMQueue(Self.previewQueue([row]), scope: scope)?.items.first {
                    let watch = Self.previewRenderer(row)["navigationEndpoint"]
                    var track = parsed.track
                    track.endpoint = YTMParser.watch(watch)?.data
                    return YTMPlaylistItem(track: track, sourceIndex: index + offset, setVideoID: nil)
                }
                return YTMParser.playlistItem(row, index: offset + index)
            }
            return Self.page(tracks, rows: rows, cursor: cursor, collection: target, scope: scope)
        }
        for item in result.items { tracksByPlaylist[id, default: [:]][item.sourceIndex] = item }
        return result
    }

    func search(_ query: String, kind: YTMSearchKind?, cursor: YTMCursor?) async throws -> YTMSearchResults {
        let context = try await contextFor(.search)
        let scope = context.scope
        let collection = YTMCollection.search(query, kind)
        var body = ["query": query]
        body["params"] = kind?.params
        let result = try await request(.search, body, context: context, cursor: cursor, collection: collection) { root in
            let shelves = try YTMParser.search(root, initial: cursor == nil)
            let rows = YTMParser.Rows(items: shelves.flatMap(\.indexedItems),
                                      continuation: kind == nil ? nil : shelves.compactMap(\.continuation).first)
            var result = YTMSearchResults()
            if kind == nil || kind == .songs {
                result.songs = Self.page(rows.items.compactMap { YTMParser.track($0) }, rows: rows,
                                    cursor: cursor, collection: collection, scope: scope)
            }
            if kind == nil || kind == .albums {
                result.albums = Self.page(rows.items.compactMap(YTMParser.album), rows: rows,
                                     cursor: cursor, collection: collection, scope: scope)
            }
            if kind == nil || kind == .artists {
                result.artists = Self.page(rows.items.compactMap(YTMParser.artist), rows: rows,
                                      cursor: cursor, collection: collection, scope: scope)
            }
            if kind == nil || kind == .playlists {
                result.playlists = Self.page(rows.items.compactMap { YTMParser.playlist($0) }, rows: rows,
                                        cursor: cursor, collection: collection, scope: scope)
            }
            return result
        }
        for track in result.songs?.items ?? [] {
            if let id = track.videoID, let endpoint = track.endpoint { trackEndpoints[id] = endpoint }
        }
        for album in result.albums?.items ?? [] { albumPlaylists[album.browseID] = album.playlistID }
        for artist in result.artists?.items ?? [] {
            if let id = artist.browseID { artistEndpoints[id] = artist.radioEndpoint }
        }
        cache(playlists: result.playlists?.items ?? [])
        return result
    }

    nonisolated private static func page<T: Sendable>(_ items: [T], rows: YTMParser.Rows, cursor: YTMCursor?,
                                                      collection: YTMCollection, scope: String) -> YTMPage<T> {
        YTMPage(items: items, next: .advance(rows.continuation, after: cursor, for: collection,
                                            scope: scope, count: rows.indexedItems.count))
    }

    private func cache(playlists: [YTMPlaylist]) {
        for list in playlists {
            if let endpoint = list.endpoint { playlistEndpoints[list.id] = endpoint }
        }
    }

    private func decode(_ data: Data?) -> YTMJSON? {
        data.flatMap { try? JSONSerialization.jsonObject(with: $0) }.map(YTMJSON.init)
    }

    private func acquireContext() async throws -> Context {
        guard let view = player.webView else { throw YTMError.unavailable }
        for _ in 0..<24 where view.isLoading {
            try await Task.sleep(for: .milliseconds(250))
            guard view === player.webView else { throw YTMError.unavailable }
        }
        guard !view.isLoading, !player.navigationFailed else { throw YTMError.unavailable }
        if Self.needsSignIn(view.url) { throw YTMError.sessionExpired }
        let revision = player.revision
        let reply = try await player.javascript(MusicYouTubeScript.context, in: view)
        guard let json = reply as? String else { throw YTMError.unavailable }
        let root = try YTMJSON(json: json)
        guard let scope = root["scope"].string else { throw YTMError.changedSchema }
        return acceptContext(scope: scope, session: Self.session(root), view: view, revision: revision)
    }

    private func acceptContext(scope pageScope: String, session: YTMSession, view: WKWebView, revision: Int) -> Context {
        let scope = "\(revision):\(pageScope)"
        if scope != self.scope {
            invalidate()
            self.scope = scope
        }
        return Context(view: view, revision: revision, scope: scope, session: session)
    }

    private func contextFor(_ endpoint: Endpoint) async throws -> Context {
        do { return try await acquireContext() }
        catch is CancellationError { throw CancellationError() }
        catch {
            report(endpoint, status: nil, type: Self.errorType(error))
            throw error
        }
    }

    private static func needsSignIn(_ url: URL?) -> Bool {
        guard let url else { return false }
        return ["accounts.google.com", "consent.google.com", "consent.youtube.com"].contains(url.host ?? "")
            || (["www.youtube.com", "youtube.com"].contains(url.host ?? "") && url.path == "/signin")
    }

    private static func session(_ root: YTMJSON) -> YTMSession {
        switch root["session"].string {
        case "signedIn": .signedIn
        case "signedOut": .signedOut
        default: .unknown
        }
    }

    private func requireCurrent(_ context: Context) throws {
        try Task.checkCancellation()
        guard context.view === player.webView, player.revision == context.revision, scope == context.scope else {
            throw YTMError.unavailable
        }
    }

    private func javascriptScope(_ context: Context) -> String {
        String(context.scope.split(separator: ":", maxSplits: 1)[1])
    }

    private func request<T: Sendable>(_ endpoint: Endpoint, _ payload: [String: Any], context: Context,
                                      cursor: YTMCursor? = nil, collection: YTMCollection? = nil, account: Bool = false,
                                      writing: Bool = false, parse: @escaping @Sendable (YTMJSON) throws -> T) async throws -> T {
        var body = payload
        var continuation = ""
        if let cursor {
            guard cursor.collection == collection, cursor.scope == context.scope else {
                report(endpoint, status: nil, type: "invalidCursor")
                throw YTMError.invalidCursor
            }
            if cursor.continuation.inBody { body = ["continuation": cursor.opaque] }
            else { continuation = cursor.opaque }
        }
        for attempt in 0...1 {
            var status: Int?
            var replyType: String?
            do {
                try requireCurrent(context)
                var args: [String: Any] = ["endpoint": endpoint.rawValue, "payload": body, "continuation": continuation,
                                           "expectedScope": javascriptScope(context), "requiresAccount": account,
                                           "authorization": "", "checkedCookieStore": false]
                var reply = try await requestReply(args, context: context)
                if reply["type"].string == "cookieStore" {
                    let authorization = try await cookieAuthorization(context, endpoint: endpoint) ?? ""
                    args["authorization"] = authorization
                    args["checkedCookieStore"] = true
                    reply = try await requestReply(args, context: context)
                }
                status = reply["status"].int.flatMap { $0 > 0 ? $0 : nil }
                let type = reply["type"].string
                guard type == "ok", let json = reply["json"].string else {
                    replyType = type
                    throw Self.requestError(type: type, status: status)
                }
                let parsed = await YTMParseWorker.parse(json) { root in
                    try Self.checkBody(root)
                    return try parse(root)
                }
                try await validateResponseContext(context)
                return try parsed.get()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                report(endpoint, status: status, type: replyType == "http" || replyType == "ok" || replyType == nil
                       ? Self.errorType(error) : Self.responseType(replyType))
                if case YTMError.sessionExpired = error { invalidate() }
                let transient = status == 429 || status.map { (500...599).contains($0) } == true
                guard !writing, attempt == 0, transient || status == 403 else { throw error }
                try await Task.sleep(for: .milliseconds(transient ? 700 : 250))
            }
        }
        throw YTMError.unavailable
    }

    private func validateResponseContext(_ context: Context) async throws {
        try requireCurrent(context)
        let matches = try await player.javascript(MusicYouTubeScript.contextMatches,
            arguments: ["expectedScope": javascriptScope(context)], in: context.view)
        try requireCurrent(context)
        guard matches as? Bool == true else { throw YTMError.invalidCursor }
    }

    private func requestReply(_ args: [String: Any], context: Context) async throws -> YTMJSON {
        try requireCurrent(context)
        let reply = try await player.javascript(MusicYouTubeScript.request, arguments: args, in: context.view, abortable: true)
        try requireCurrent(context)
        return YTMJSON(reply)
    }

    private func cookieAuthorization(_ context: Context, endpoint: Endpoint) async throws -> String? {
        let store = context.view.configuration.websiteDataStore.httpCookieStore
        let cookies = try await MusicWebReply<[HTTPCookie]>().run(timeout: .seconds(3)) { complete in
            store.getAllCookies { complete(.success($0)) }
        }
        try requireCurrent(context)
        let path = "/youtubei/v1/" + endpoint.rawValue
        let now = Date()
        let usable = cookies.filter { cookie in
            let domain = cookie.domain.lowercased()
            let host = "music.youtube.com"
            let domainMatches = host == domain || (domain.hasPrefix(".") && host.hasSuffix(domain))
            let pathMatches = path == cookie.path || (path.hasPrefix(cookie.path) &&
                (cookie.path.hasSuffix("/") || path.dropFirst(cookie.path.count).first == "/"))
            return domainMatches && pathMatches && (cookie.expiresDate.map { $0 > now } ?? true) && !cookie.value.isEmpty
        }
        let cookie = ["SAPISID", "__Secure-3PAPISID"].lazy.compactMap { name in
            usable.filter { $0.name == name }.max { $0.path.count < $1.path.count }
        }.first
        guard let cookie else { return nil }
        let time = Int(now.timeIntervalSince1970)
        let bytes = Data("\(time) \(cookie.value) https://music.youtube.com".utf8)
        let hex = Insecure.SHA1.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return "SAPISIDHASH \(time)_\(hex)"
    }

    nonisolated private static func requestError(type: String?, status: Int?) -> YTMError {
        if type == "session" || status == 401 { return .sessionExpired }
        if status == 403 || type == "authMissing" { return .forbidden }
        if status == 429 { return .rateLimited }
        if type == "timeout" { return .timedOut }
        if type == "size" || type == "json" || type == "endpoint" { return .changedSchema }
        if type == "stale" { return .invalidCursor }
        return .transport(status)
    }

    nonisolated private static func checkBody(_ root: YTMJSON) throws {
        let error = root["error"]
        let alerts = root["alerts"].elements
        let actions = root["actions"].elements
        let accountPrompt = alerts.contains { $0["alertWithButtonRenderer"]["button"]["buttonRenderer"]["navigationEndpoint"]["signInEndpoint"].dictionary != nil }
            || actions.contains { $0["openPopupAction"]["popup"]["confirmDialogRenderer"]["confirmButton"]["buttonRenderer"]["navigationEndpoint"]["signInEndpoint"].dictionary != nil }
        if accountPrompt || error["status"].string == "UNAUTHENTICATED" || error["code"].int == 401 { throw YTMError.sessionExpired }
        if error.dictionary != nil {
            let reasons = error["errors"].elements.compactMap { $0["reason"].string }
            if reasons.contains("quotaExceeded") { throw YTMError.quotaExceeded }
            throw requestError(type: "http", status: error["code"].int)
        }
        if alerts.contains(where: { $0["alertRenderer"]["type"].string == "ERROR" || $0["alertWithButtonRenderer"]["type"].string == "ERROR" })
            || actions.contains(where: { $0["openPopupAction"]["popup"]["confirmDialogRenderer"].dictionary != nil }) {
            throw YTMError.unavailable
        }
    }

    private static func responseType(_ type: String?) -> String {
        switch type {
        case "session", "authMissing", "size", "json", "endpoint", "context", "stale", "network", "timeout":
            return type ?? "response"
        default: return "response"
        }
    }

    private static func errorType(_ error: Error) -> String {
        switch error {
        case YTMError.sessionExpired: "session"
        case YTMError.forbidden: "forbidden"
        case YTMError.quotaExceeded: "quota"
        case YTMError.rateLimited: "rateLimited"
        case YTMError.transport: "transport"
        case YTMError.timedOut: "timeout"
        case YTMError.changedSchema: "schema"
        case YTMError.invalidCursor: "invalidCursor"
        case YTMError.unsupported: "unsupported"
        case YTMError.unavailable: "unavailable"
        case YTMError.staleQueue: "staleQueue"
        default: "webkit"
        }
    }

    private func report(_ endpoint: Endpoint, status: Int?, type: String) {
        log("music: InnerTube \(endpoint.rawValue) HTTP \(status.map(String.init) ?? "none") \(type)")
    }

    func snapshots() -> AsyncStream<YTMSnapshot> {
        // Unfolding ties the WebKit read and its timeout to the consuming view task's lifetime.
        AsyncStream(unfolding: { [weak self] in
            guard let self, !Task.isCancelled else { return nil }
            let result = await self.sample()
            do { try await Task.sleep(for: .milliseconds(700)) } catch { return nil }
            return result
        })
    }

    func sample() async -> YTMSnapshot {
        do { return try await reading().snapshot }
        catch YTMError.sessionExpired { return YTMSnapshot(session: .signedOut) }
        catch { return YTMSnapshot() }
    }

    private func reading(expected: Context? = nil) async throws -> Reading {
        if let expected { try requireCurrent(expected) }
        guard let view = player.webView, !view.isLoading else { throw YTMError.unavailable }
        if Self.needsSignIn(view.url) { invalidate(); throw YTMError.sessionExpired }
        let revision = player.revision
        let result = try await player.javascript(MusicYouTubeScript.snapshot,
            arguments: ["expectedScope": expected.map(javascriptScope) ?? ""], in: view)
        guard let json = result as? String else { throw YTMError.unavailable }
        let root = try YTMJSON(json: json)
        guard let scope = root["scope"].string else { throw YTMError.changedSchema }
        let context = acceptContext(scope: scope, session: Self.session(root), view: view, revision: revision)
        if let expected { try requireCurrent(expected) }
        let queue = YTMQueue(root["queue"], scope: context.scope)
        let id = root["videoId"].string
        let selected = root["selectedTrack"]
        let duration = root["duration"].double.flatMap { $0 > 0 ? $0 : nil }
        let track = root["title"].text.map { title in
            let artist = (selected["longBylineText"].text ?? root["artist"].text)
                .map { [YTMArtist(name: $0, browseID: nil, artwork: nil)] } ?? []
            let reportedRating = root["rating"].string.flatMap(YTMRating.init(rawValue:))
            let rating = id.flatMap { confirmedRatings[$0] } ?? reportedRating
            if let id, confirmedRatings[id] == reportedRating { confirmedRatings[id] = nil }
            return YTMTrack(videoID: id, title: title, artists: artist, album: nil, duration: duration,
                            artwork: selected["thumbnail"].artwork ?? YTMJSON.https(root["artwork"].string),
                            rating: rating, isPlayable: id != nil)
        }
        let snapshot = YTMSnapshot(session: context.session, track: track, playing: root["playing"].bool,
                                  isMuted: root["muted"].bool, position: root["position"].double,
                                  duration: duration, volume: root["volume"].double.map { min(1, max(0, $0)) },
                                  repeatMode: root["repeatMode"].string.flatMap(YTMRepeat.init(rawValue:)),
                                  queue: queue?.items, queueSelectedIndex: queue?.selectedIndex,
                                  canShuffle: root["canShuffle"].bool == true, scope: context.scope)
        return Reading(context: context, snapshot: snapshot, queue: queue, videoID: id,
                       playlistID: root["playlistID"].string, sourceIndex: root["sourceIndex"].int,
                       setVideoID: root["setVideoID"].string, idle: root["idle"].bool == true)
    }

    func withMutation<T>(_ work: () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        guard !mutating else { throw YTMError.unavailable }
        mutating = true
        defer { mutating = false }
        return try await work()
    }

    private func control(_ command: String, _ args: [String: Any] = [:], in context: Context) async throws {
        try requireCurrent(context)
        let reply = try await player.javascript(MusicYouTubeScript.control,
            arguments: ["command": command, "args": args, "expectedScope": javascriptScope(context)], in: context.view)
        try requireCurrent(context)
        switch reply as? String {
        case "ok": return
        case "stale": throw YTMError.staleQueue
        case "unsupported": throw YTMError.unsupported
        default: throw YTMError.unavailable
        }
    }

    private func waitFor(_ expected: Context?, attempts: Int = 16,
                         until condition: (Reading) -> Bool) async throws -> Reading {
        for attempt in 0..<attempts {
            try Task.checkCancellation()
            if attempt > 0 { try await Task.sleep(for: .milliseconds(200)) }
            if let expected { try requireCurrent(expected) }
            if let reading = try? await reading(expected: expected), condition(reading) { return reading }
        }
        try Task.checkCancellation()
        throw YTMError.unavailable
    }

    func play(_ target: YTMPlayable) async throws {
        try await withMutation {
            let context = try await acquireContext()
            switch target {
            case .track(let id):
                try await start(videoID: id, playlistID: nil, sourceIndex: nil, endpoint: trackEndpoints[id], in: context)
            case .playlist(let id, let index):
                try await startPlaylist(YTMParser.playlistID(id), index: index, in: context)
            case .album(let id, let index):
                if tracksByPlaylist[id]?[index ?? 0] == nil { _ = try await tracks(playlistID: id, cursor: nil) }
                let item = tracksByPlaylist[id]?[index ?? 0]
                guard let item, item.track.isPlayable else { throw YTMError.unavailable }
                let watch = decode(item.track.endpoint)?["watchEndpoint"]
                let playlistID = watch?["playlistId"].string ?? albumPlaylists[id]
                try await start(videoID: item.track.videoID, playlistID: playlistID, sourceIndex: playlistID == nil ? nil : item.sourceIndex,
                                endpoint: item.track.endpoint, setVideoID: item.setVideoID, in: context)
            case .artistRadio(let id):
                let endpoint: Data
                if let cached = artistEndpoints[id] { endpoint = cached }
                else {
                    endpoint = try await request(.browse, ["browseId": id], context: context) { root in
                        let header = root["header"]
                        let renderers = ["musicImmersiveHeaderRenderer", "musicVisualHeaderRenderer", "musicHeaderRenderer"]
                        for key in renderers {
                            let renderer = header[key]
                            let menu = renderer["menu"]["menuRenderer"]["items"].elements
                            let radio = YTMParser.watch(renderer["startRadioButton"]["buttonRenderer"]["navigationEndpoint"])?.data
                            if let radio = radio ?? YTMParser.radioEndpoint(menu) { return radio }
                        }
                        throw YTMError.unsupported
                    }
                }
                let decoded = decode(endpoint)
                let videoID = decoded?["watchEndpoint"]["videoId"].string
                let playlistID = decoded?["watchEndpoint"]["playlistId"].string ?? decoded?["watchPlaylistEndpoint"]["playlistId"].string
                try await start(videoID: videoID, playlistID: playlistID, sourceIndex: nil, endpoint: endpoint, in: context)
            }
        }
    }

    private func startPlaylist(_ id: String, index: Int?, in context: Context) async throws {
        let item = index.flatMap { tracksByPlaylist[id]?[$0] }
        if index != nil, item?.track.isPlayable != true { throw YTMError.unavailable }
        try await start(videoID: item?.track.videoID, playlistID: id, sourceIndex: index,
                        endpoint: index == nil ? playlistEndpoints[id] : item?.track.endpoint,
                        setVideoID: item?.setVideoID, in: context)
    }

    private func start(videoID: String?, playlistID: String?, sourceIndex: Int?, endpoint: Data?,
                       setVideoID: String? = nil, onlyIfIdle: Bool = false, in context: Context) async throws {
        let watch = decode(endpoint)
        var navigation = watch?.dictionary
        let watchIndex = watch?["watchEndpoint"]["index"].int
        let watchPlaylist = watch?["watchEndpoint"]["playlistId"].string ?? watch?["watchPlaylistEndpoint"]["playlistId"].string
        let requiresIndexedURL = playlistID != nil && sourceIndex != nil && watchPlaylist == nil
        if navigation == nil, let videoID, playlistID == nil { navigation = ["watchEndpoint": ["videoId": videoID]] }
        if navigation == nil, let playlistID, sourceIndex == nil { navigation = ["watchPlaylistEndpoint": ["playlistId": playlistID]] }

        let arrived: (Reading) -> Bool = { reading in
            guard let current = reading.videoID, let queue = reading.queue, let selected = queue.selectedIndex,
                  let item = queue.items.first(where: { $0.isCurrent }), item.videoIDs.contains(current),
                  reading.snapshot.duration != nil else { return false }
            if let videoID, !item.videoIDs.contains(videoID) { return false }
            if let playlistID, reading.playlistID.map(YTMParser.playlistID) != playlistID { return false }
            guard let sourceIndex else { return true }
            if let setVideoID, let actual = reading.setVideoID { return actual == setVideoID }
            return (reading.sourceIndex ?? selected) == (watchIndex ?? sourceIndex)
        }

        if let navigation, !requiresIndexedURL {
            do {
                try await control("navigate", ["endpoint": navigation, "onlyIfIdle": onlyIfIdle], in: context)
                let reading = try await waitFor(context, until: arrived)
                try await ensurePlaying(reading)
                return
            } catch is CancellationError { throw CancellationError() }
            catch {
                try requireCurrent(context)
                // An original mix or radio endpoint can carry parameters an ordinary URL cannot express.
                if onlyIfIdle || (playlistID?.hasPrefix("RD") == true && navigation["watchPlaylistEndpoint"] != nil) {
                    throw error
                }
            }
        }

        guard !onlyIfIdle, let videoID else { throw YTMError.unavailable }
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = "music.youtube.com"
        parts.path = "/watch"
        var query = [URLQueryItem(name: "v", value: videoID)]
        if let playlistID { query.append(URLQueryItem(name: "list", value: playlistID)) }
        if let sourceIndex { query.append(URLQueryItem(name: "index", value: String((watchIndex ?? sourceIndex) + 1))) }
        if let params = watch?["watchEndpoint"]["params"].string { query.append(URLQueryItem(name: "params", value: params.removingPercentEncoding ?? params)) }
        parts.queryItems = query
        guard let url = parts.url else { throw YTMError.unavailable }
        try requireCurrent(context)
        context.view.load(URLRequest(url: url))
        try await Task.sleep(for: .milliseconds(250))
        let reading = try await waitFor(nil, attempts: 30) { reading in
            reading.context.view === context.view && reading.context.session == context.session && arrived(reading)
        }
        try await ensurePlaying(reading)
    }

    private func ensurePlaying(_ reading: Reading) async throws {
        if reading.snapshot.playing != true {
            try await control("play", ["playing": true], in: reading.context)
            _ = try await waitFor(reading.context) { $0.snapshot.playing == true && $0.videoID == reading.videoID }
        }
    }

    func setPlaying(_ playing: Bool) async throws {
        try await withMutation {
            let reading = try await reading()
            try await control("play", ["playing": playing], in: reading.context)
            _ = try await waitFor(reading.context) { $0.snapshot.playing == playing }
        }
    }

    func skipForward() async throws { try await skip("next") }
    func skipBackward() async throws { try await skip("previous") }

    private func skip(_ command: String) async throws {
        try await withMutation {
            let before = try await reading()
            try await control(command, in: before.context)
            _ = try await waitFor(before.context) {
                $0.videoID != before.videoID || $0.queue?.selectedIndex != before.queue?.selectedIndex
                    || (command == "previous" && ($0.snapshot.position ?? .infinity) < 1.5
                        && (before.snapshot.position ?? 0) > 2)
            }
        }
    }

    func jump(to queueItemID: String) async throws {
        try await withMutation {
            let before = try await reading()
            guard let queue = before.queue, let selected = queue.selectedIndex else { throw YTMError.staleQueue }
            let item = try queue.resolve(queueItemID)
            guard let index = item.index else { throw YTMError.staleQueue }
            try await control("jump", ["signature": queue.signature, "selected": selected, "index": index], in: before.context)
            let reading = try await waitFor(before.context) {
                $0.queue?.selectedIndex == index && $0.videoID.map(item.videoIDs.contains) == true
            }
            try await ensurePlaying(reading)
        }
    }

    func promote(queueItemID: String) async throws {
        try await withMutation {
            let before = try await reading()
            guard let queue = before.queue, let selected = queue.selectedIndex else { throw YTMError.staleQueue }
            guard let move = try queue.promotion(of: queueItemID) else { return }
            try await control("promote", ["signature": queue.signature, "selected": selected, "index": move.fromIndex],
                              in: before.context)
            _ = try await waitFor(before.context) {
                $0.queue?.selectedIndex == selected && $0.queue?.entryKeys == move.expectedKeys
            }
        }
    }

    func playNext(videoID: String) async throws {
        try await withMutation {
            let before = try await reading()
            let ready: Reading
            if before.queue?.nextPlacement(idle: before.idle) != nil { ready = before }
            else {
                ready = try await waitFor(before.context) { $0.queue?.nextPlacement(idle: $0.idle) != nil }
            }
            guard let queue = ready.queue, let placement = queue.nextPlacement(idle: ready.idle) else {
                throw YTMError.staleQueue
            }
            switch placement {
            case .start:
                try await start(videoID: videoID, playlistID: nil, sourceIndex: nil, endpoint: nil,
                                onlyIfIdle: true, in: ready.context)
            case .insert(let selected):
                let scope = ready.context.scope
                let itemsJSON = try await request(.getQueue, ["videoIds": [videoID]], context: ready.context) { root in
                    let items = root["queueDatas"].elements.map { $0["content"] }
                    let preview = Self.previewQueue(items)
                    let queue = YTMQueue(preview, scope: scope)
                    guard queue?.items.first?.videoIDs.contains(videoID) == true,
                          let data = try? JSONSerialization.data(withJSONObject: preview["items"].raw ?? []),
                          let json = String(data: data, encoding: .utf8) else { throw YTMError.changedSchema }
                    return json
                }
                try await control("insert", ["signature": queue.signature, "selected": selected, "itemsJSON": itemsJSON],
                                  in: ready.context)
                _ = try await waitFor(ready.context) {
                    $0.queue?.signature != queue.signature && $0.queue?.selectedIndex == selected
                        && $0.queue?.items.first(where: { $0.index == selected + 1 })?.videoIDs.contains(videoID) == true
                }
            }
        }
    }

    func rateCurrent(_ rating: YTMRating) async throws {
        try await rateCurrent(rating, videoID: nil)
    }

    func rateCurrent(_ rating: YTMRating, videoID expected: String?, accountScope: String? = nil) async throws {
        try await withMutation {
            let reading = try await reading()
            guard let videoID = reading.videoID, expected == nil || expected == videoID,
                  accountScope == nil || accountScope == reading.context.scope else {
                throw YTMError.unavailable
            }
            let endpoint: Endpoint = switch rating {
            case .like: .like
            case .dislike: .dislike
            case .neutral: .removeLike
            }
            try await request(endpoint, ["target": ["videoId": videoID]], context: reading.context,
                              account: true, writing: true) { root in
                guard root["responseContext"].dictionary != nil || root["actions"].array != nil else {
                    throw YTMError.changedSchema
                }
            }
            let next = try? await request(.next, Self.previewPayload(videoID: videoID, playlistID: reading.playlistID),
                                          context: reading.context, account: true) { root in
                Self.previewRating(try Self.previewRows(root).items, videoID: videoID)
            }
            try requireCurrent(reading.context)
            // The write was acknowledged. A neutral read alone cannot distinguish dislike from no rating.
            let observed = next ?? nil
            confirmedRatings[videoID] = observed == rating || observed == nil || observed == .neutral ? rating : observed
        }
    }

    func seek(to seconds: TimeInterval) async throws {
        try await seek(to: seconds, videoID: nil)
    }

    func seek(to seconds: TimeInterval, videoID expected: String?) async throws {
        guard seconds.isFinite else { throw YTMError.unavailable }
        try await withMutation {
            let reading = try await reading()
            guard let id = reading.videoID, expected == nil || expected == id,
                  let duration = reading.snapshot.duration else { throw YTMError.unavailable }
            let target = min(duration, max(0, seconds))
            try await control("seek", ["videoID": id, "seconds": target], in: reading.context)
            _ = try await waitFor(reading.context) {
                $0.videoID == id && abs(($0.snapshot.position ?? .infinity) - target) < 2
            }
        }
    }

    func setVolume(_ fraction: Double) async throws {
        guard fraction.isFinite else { throw YTMError.unavailable }
        try await withMutation {
            let context = try await acquireContext()
            let value = min(1, max(0, fraction))
            try await control("volume", ["volume": value], in: context)
            _ = try await waitFor(context) { abs(($0.snapshot.volume ?? .infinity) - value) < 0.015 }
        }
    }

    func shuffleQueue() async throws {
        try await withMutation {
            let before = try await reading()
            guard before.snapshot.canShuffle, let queue = before.queue else { throw YTMError.unsupported }
            try await control("shuffle", in: before.context)
            _ = try await waitFor(before.context) { $0.videoID == before.videoID && $0.queue?.signature != queue.signature }
        }
    }

    func setRepeat(_ mode: YTMRepeat) async throws {
        try await withMutation {
            var before = try await reading()
            for _ in 0..<3 {
                guard let current = before.snapshot.repeatMode else { throw YTMError.unsupported }
                if current == mode { return }
                try await control("repeat", in: before.context)
                before = try await waitFor(before.context) { $0.snapshot.repeatMode != nil && $0.snapshot.repeatMode != current }
            }
            guard before.snapshot.repeatMode == mode else { throw YTMError.unsupported }
        }
    }

    private static func previewPayload(videoID: String?, playlistID: String?) -> [String: Any] {
        var body: [String: Any] = ["enablePersistentPlaylistPanel": true, "isAudioOnly": true,
                                   "tunerSettingValue": "AUTOMIX_SETTING_NORMAL"]
        body["playlistId"] = playlistID ?? videoID.map { "RDAMVM" + $0 }
        body["videoId"] = videoID
        if videoID != nil {
            body["watchEndpointMusicSupportedConfigs"] = [
                "watchEndpointMusicConfig": ["hasPersistentPlaylistPanel": true, "musicVideoType": "MUSIC_VIDEO_TYPE_ATV"]
            ]
        }
        return body
    }

    nonisolated private static func previewRows(_ root: YTMJSON) throws -> YTMParser.Rows {
        let continuation = root["continuationContents"]["playlistPanelContinuation"]
        let tabbed = root["contents"]["singleColumnMusicWatchNextResultsRenderer"]["tabbedRenderer"]
        let tabs = tabbed["watchNextTabbedResultsRenderer"]["tabs"]
        let panel = continuation.dictionary != nil ? continuation
            : tabs[0]["tabRenderer"]["content"]["musicQueueRenderer"]["content"]["playlistPanelRenderer"]
        guard let items = panel["contents"].array else { throw YTMError.changedSchema }
        let token = panel["continuations"].elements.compactMap {
            $0["nextRadioContinuationData"]["continuation"].string ?? $0["nextContinuationData"]["continuation"].string
        }.first
        return YTMParser.Rows(items: items, continuation: token.map { YTMContinuation(token: $0, inBody: false) })
    }

    nonisolated private static func previewQueue(_ items: [YTMJSON]) -> YTMJSON {
        YTMJSON(["signature": "preview", "items": items.compactMap(\.dictionary)])
    }

    nonisolated private static func previewRenderer(_ item: YTMJSON) -> YTMJSON {
        let wrapped = item["playlistPanelVideoWrapperRenderer"]["primaryRenderer"]["playlistPanelVideoRenderer"]
        return wrapped.dictionary != nil ? wrapped : item["playlistPanelVideoRenderer"]
    }

    nonisolated private static func previewRating(_ items: [YTMJSON], videoID: String) -> YTMRating? {
        let row = items.map(previewRenderer).first { $0["videoId"].string == videoID }
        if let explicit = row?["likeStatus"].string.flatMap(YTMRating.init(rawValue:)), explicit != .neutral { return explicit }
        let like = row?["menu"]["menuRenderer"]["items"].elements.lazy.compactMap {
            $0["toggleMenuServiceItemRenderer"]["defaultServiceEndpoint"]["likeEndpoint"]["status"].string
        }.first
        return like == "INDIFFERENT" ? .like : nil
    }
}
