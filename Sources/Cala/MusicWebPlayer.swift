import AppKit
import WebKit

@MainActor
final class MusicWebPlayer: NSObject, NSWindowDelegate, WKNavigationDelegate, WKUIDelegate {
    private var webView: WKWebView?
    private var window: NSWindow?
    private var navigation: WKNavigation?
    private var navigationFailed = false
    private var revision = 0
    private(set) var state: MusicWebReading?
    private(set) var failure: MusicFailure?
    var onChange: (() -> Void)?
    var isPrepared: Bool { webView != nil }

    func prepare() {
        guard webView == nil else { return }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.mediaTypesRequiringUserActionForPlayback = []
        let view = WKWebView(frame: .zero, configuration: config)
        view.customUserAgent = Self.safariUserAgent()
        view.navigationDelegate = self
        view.uiDelegate = self

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 500),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = MusicSource.youtubeMusicCala.title
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 460, height: 360)
        window.contentView = view
        window.delegate = self
        window.center()
        self.webView = view
        self.window = window
        navigation = view.load(URLRequest(url: MusicWebPolicy.home))
    }

    func show() {
        prepare()
        if navigationFailed {
            navigation = webView?.load(URLRequest(url: MusicWebPolicy.home))
        }
        window?.deminiaturize(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func release() {
        let view = webView
        webView = nil
        navigation = nil
        window?.orderOut(nil)
        window?.contentView = nil
        window = nil
        view?.stopLoading()
        state = nil
        failure = nil
        navigationFailed = false
        revision += 1
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        return false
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
        let result = try? await view.evaluateJavaScript(MusicAutomation.browserReading)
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
            let outcome = try? await view.evaluateJavaScript(Self.playPlaylistButton)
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
        let outcome = try await view.evaluateJavaScript(script) as? String
        guard webView === view, self.revision == revision else { throw MusicFailure.unavailable }
        return outcome
    }

    private func update(_ reading: MusicWebReading?, clearsLoadFailure: Bool = false) {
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
