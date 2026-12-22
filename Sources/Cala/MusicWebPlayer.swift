import AppKit
import WebKit

/// Owns the one persistent YouTube Music web view. Its only visible surface is the sign-in panel; once the session
/// is confirmed the panel goes away, the web view stays alive in it and the full player takes over.
@MainActor
final class MusicWebPlayer: NSObject, WKNavigationDelegate, WKUIDelegate {
    private(set) var webView: WKWebView?
    /// Cala's own web data, apart from every browser's. Injected by the tests.
    private let dataStore: WKWebsiteDataStore
    private var signingOut = false
    private var prepareAfterSignOut = false
    private var login: MusicLoginPanel?
    private var navigation: WKNavigation?
    private(set) var navigationFailed = false
    private(set) var revision = 0
    private(set) lazy var youtube = MusicYouTubeClient(player: self)
    private(set) var state: MusicWebReading?
    private(set) var failure: MusicFailure?
    var onChange: (() -> Void)?
    /// Asked to show the player while a session exists, or right after a sign-in succeeds.
    var onOpenPlayer: (() -> Void)?
    var isPrepared: Bool { webView != nil }
    var isLoading: Bool { webView?.isLoading == true }

    init(dataStore: WKWebsiteDataStore? = nil) {
        self.dataStore = dataStore ?? .default()
        super.init()
    }

    func prepare() {
        guard webView == nil else { return }
        // A page loaded now would still use the session being deleted.
        if signingOut { prepareAfterSignOut = true; return }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore
        config.mediaTypesRequiringUserActionForPlayback = []
        let view = WKWebView(frame: .zero, configuration: config)
        view.customUserAgent = Self.safariUserAgent()
        view.navigationDelegate = self
        view.uiDelegate = self

        self.webView = view
        login = MusicLoginPanel(webView: view)
        navigation = view.load(URLRequest(url: MusicWebPolicy.home))
    }

    func recover() {
        prepare()
        if navigationFailed {
            navigation = webView?.load(URLRequest(url: MusicWebPolicy.home))
        }
    }

    var isLoginVisible: Bool { login?.isVisible == true }

    /// Shows the sign-in panel until the session is confirmed, then the full player instead. `forceSignIn` is for a
    /// session the site rejected while the page still looks signed in: the page reloads and its answer decides.
    func show(anchor: CGRect? = nil, forceSignIn: Bool = false) {
        recover()
        if forceSignIn, state?.session == .signedIn, let view = webView {
            update(MusicWebReading(session: .unknown, reading: MusicReading(playback: .stopped, track: nil), hasQueue: nil))
            navigation = view.load(URLRequest(url: MusicWebPolicy.home))
        }
        switch MusicLoginPolicy.presentation(session: state?.session ?? .unknown) {
        case .fullPlayer: onOpenPlayer?()
        case .loginPanel: login?.present(anchor: anchor ?? MusicLoginPanel.widgetFrame())
        }
    }

    /// Closing the panel never stops the web view or its audio.
    func hideLogin() { login?.orderOut(nil) }

    func release() {
        let view = webView
        webView = nil
        navigation = nil
        login?.orderOut(nil)
        login?.detachWebView()
        login = nil
        view?.stopLoading()
        youtube.invalidate()
        state = nil
        failure = nil
        navigationFailed = false
        prepareAfterSignOut = false
        revision += 1
    }

    /// Stops the player, deletes Cala's web data and, if the player was loaded, loads it again signed out.
    @discardableResult
    func signOut() -> Task<Void, Never>? {
        guard !signingOut else { return nil }
        let view = webView
        release()
        // A pending reply can keep the old page for a few seconds: empty it so it stops playing and saving data.
        view?.navigationDelegate = nil
        view?.loadHTMLString("", baseURL: nil)
        signingOut = true
        prepareAfterSignOut = view != nil
        return Task {
            await dataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
            signingOut = false
            if prepareAfterSignOut { prepare() }
        }
    }

    @discardableResult
    func refresh() async -> MusicWebReading? {
        guard let view = webView, !view.isLoading, !navigationFailed else { return nil }
        guard view.url?.host == MusicWebPolicy.home.host else {
            if view.url?.host == "accounts.google.com" {
                let reading = MusicWebReading(session: .signedOut,
                                              reading: MusicReading(playback: .stopped, track: nil), hasQueue: nil)
                update(reading, clearsLoadFailure: true)
                return reading
            }
            return nil
        }
        let revision = self.revision
        let result = try? await javascript("return " + MusicAutomation.browserReading, in: view)
        guard self.webView === view, self.revision == revision, !view.isLoading,
              let json = result as? String, let reading = MusicOutput.youtubeState(json) else { return nil }
        // The account header may be absent temporarily during client-side navigation.
        var readingWithSession = reading
        if reading.session == .unknown, let state { readingWithSession.session = state.session }
        update(readingWithSession, clearsLoadFailure: true)
        return readingWithSession
    }

    func control(_ action: MusicAction, playlist: URL?) async throws {
        if action == .reveal { show(); return }
        if action == .play || action == .toggle {
            prepare()
            guard let view = webView else { throw MusicFailure.unavailable }
            // A loading page and an unreadable queue are both unknown until a fresh read succeeds.
            for attempt in 0..<24 {
                if attempt > 0 { try await Task.sleep(for: .milliseconds(350)) }
                guard webView === view else { throw MusicFailure.unavailable }
                let revision = self.revision
                let reading = await refresh()
                guard webView === view else { throw MusicFailure.unavailable }
                if navigationFailed { throw MusicFailure.playerLoadFailed }
                guard self.revision == revision, !view.isLoading else { continue }
                switch MusicWebPolicy.playPlan(reading: reading, playlist: playlist) {
                case .waitForQueue: continue
                case .control: try await executeControl(MusicAutomation.browserControl(action), in: view)
                case .showPlayer: show()
                case let .loadPlaylist(url): try await playPlaylist(url)
                }
                return
            }
            throw MusicFailure.noControl
        }
        guard let view = webView else { throw MusicFailure.unavailable }
        try await executeControl(MusicAutomation.browserControl(action), in: view)
    }

    private func playPlaylist(_ playlist: URL) async throws {
        prepare()
        guard let view = webView else { throw MusicFailure.unavailable }
        navigation = view.load(URLRequest(url: playlist))
        // The site's playlist header is rendered after navigation. Only click its normal Play control.
        for _ in 0..<24 {
            try await Task.sleep(for: .milliseconds(350))
            guard webView === view else { throw MusicFailure.unavailable }
            if navigationFailed { throw MusicFailure.playerLoadFailed }
            if view.url?.host == "accounts.google.com" || state?.session == .signedOut {
                show()
                return
            }
            guard !view.isLoading, let url = view.url, MusicWebPolicy.focusPlaylist(url.absoluteString) == playlist else { continue }
            let revision = self.revision
            let outcome = try? await javascript("return " + Self.playPlaylistButton, in: view)
            if webView === view, self.revision == revision, outcome as? String == "ok" { return }
        }
        throw MusicFailure.noControl
    }

    private func executeControl(_ script: String, in view: WKWebView) async throws {
        let revision = self.revision
        var outcome = try await controlReply(script, in: view, revision: revision)
        if outcome == MusicControlReply.confirmPlayback.rawValue {
            for delay in MusicControlReply.confirmationDelays {
                try await Task.sleep(for: .seconds(delay))
                outcome = try await controlReply(MusicAutomation.browserPlaybackConfirmation, in: view, revision: revision)
                if outcome == MusicControlReply.ok.rawValue || outcome == MusicControlReply.unavailable.rawValue { break }
            }
        }
        if let failure = MusicControlReply.failure(for: outcome) { throw failure }
        await refresh()
    }

    private func controlReply(_ script: String, in view: WKWebView, revision: Int) async throws -> String? {
        guard webView === view, self.revision == revision, !view.isLoading else { throw MusicFailure.unavailable }
        let outcome = try await javascript("return " + script, in: view) as? String
        guard webView === view, self.revision == revision else { throw MusicFailure.unavailable }
        return outcome
    }

    func javascript(_ body: String, arguments: [String: Any] = [:], in view: WKWebView,
                    abortable: Bool = false) async throws -> Any? {
        let revision = self.revision
        guard isMusicDocument(view) else { throw YTMError.unavailable }
        let requestID = UUID().uuidString
        var parameters = arguments
        parameters["requestID"] = requestID
        let result = try await MusicWebReply<Any>().run(timeout: abortable ? .seconds(10) : .seconds(3), abort: {
            guard abortable, self.revision == revision, self.isMusicDocument(view) else { return }
            view.callAsyncJavaScript(MusicYouTubeScript.abort, arguments: ["requestID": requestID],
                                     in: nil, in: .page, completionHandler: nil)
        }) { completion in
            view.callAsyncJavaScript(body, arguments: parameters, in: nil, in: .page, completionHandler: completion)
        }
        try Task.checkCancellation()
        guard self.revision == revision, isMusicDocument(view) else { throw YTMError.unavailable }
        return result
    }

    private func isMusicDocument(_ view: WKWebView) -> Bool {
        guard webView === view, !view.isLoading, !navigationFailed, let url = view.url else { return false }
        return url.scheme == "https" && url.host == MusicWebPolicy.home.host && (url.port == nil || url.port == 443)
    }

    private func update(_ reading: MusicWebReading?, clearsLoadFailure: Bool = false) {
        let loginCompleted = MusicLoginPolicy.completes(session: reading?.session ?? .unknown, panelVisible: isLoginVisible)
        defer {
            if loginCompleted {
                hideLogin()
                onOpenPlayer?()
            }
        }
        let recovered = clearsLoadFailure && failure != nil
        if recovered { failure = nil }
        guard reading != state || recovered else { return }
        state = reading
        onChange?()
    }

    func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard webView === view else { return .cancel }
        if action.targetFrame?.isMainFrame == false { return .allow }
        return MusicWebPolicy.allowsNavigation(action.request.url) ? .allow : .cancel
    }

    func webView(_ view: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if view === webView, navigationAction.targetFrame == nil, MusicWebPolicy.allowsNavigation(navigationAction.request.url) {
            navigation = view.load(navigationAction.request)
        }
        return nil
    }

    func webView(_ view: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard view === webView else { return }
        self.navigation = navigation
        revision += 1
        navigationFailed = false
        if let state {
            // Retain the last confirmed session while the new document loads.
            update(MusicWebReading(session: state.session, reading: MusicReading(playback: .stopped, track: nil),
                                   hasQueue: nil))
        }
        onChange?()
    }

    func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) {
        guard view === webView, navigation === self.navigation else { return }
        Task { await refresh() }
    }

    func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if navigation === self.navigation, (error as NSError).code != NSURLErrorCancelled { loadFailed(view) }
    }

    func webView(_ view: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if navigation === self.navigation, (error as NSError).code != NSURLErrorCancelled { loadFailed(view) }
    }

    func webViewWebContentProcessDidTerminate(_ view: WKWebView) { loadFailed(view) }

    private func loadFailed(_ view: WKWebView) {
        guard view === webView else { return }
        revision += 1
        navigationFailed = true
        failure = .playerLoadFailed
        update(nil)
        onChange?()
    }

    private static func safariUserAgent() -> String {
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari")
            ?? URL(fileURLWithPath: "/Applications/Safari.app")
        let version = Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "26.0"
        return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(version) Safari/605.1.15"
    }

    private static let playPlaylistButton = """
        (() => {
            if (location.origin !== 'https://music.youtube.com' || location.pathname !== '/playlist') return 'unavailable';
            const control = document.querySelector(
                'ytmusic-responsive-header-renderer #play-button, ytmusic-detail-header-renderer #play-button, ' +
                'ytmusic-responsive-header-renderer ytmusic-play-button-renderer, ' +
                'ytmusic-detail-header-renderer ytmusic-play-button-renderer'
            );
            const button = control?.querySelector('button') ?? control;
            if (!button || button.disabled || button.getAttribute('aria-disabled') === 'true') return 'noControl';
            button.click();
            return 'ok';
        })()
        """
}

/// WebKit's completion can arrive after cancellation, a deadline, or document replacement.
@MainActor
final class MusicWebReply<Value> {
    private var continuation: CheckedContinuation<Value, Error>?
    private var deadline: Task<Void, Never>?

    func run(timeout: Duration, abort: @escaping @MainActor () -> Void = {},
             start: (@escaping @MainActor @Sendable (Result<Value, Error>) -> Void) -> Void) async throws -> Value {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.continuation = continuation
                deadline = Task {
                    do { try await Task.sleep(for: timeout) } catch { return }
                    if finish(.failure(YTMError.timedOut)) { abort() }
                }
                start { [weak self] result in self?.finish(result) }
            }
        } onCancel: {
            Task { @MainActor in
                if self.finish(.failure(CancellationError())) { abort() }
            }
        }
    }

    @discardableResult
    private func finish(_ result: Result<Value, Error>) -> Bool {
        guard let continuation else { return false }
        self.continuation = nil
        deadline?.cancel()
        deadline = nil
        continuation.resume(with: result)
        return true
    }
}
