import AppKit

enum MusicAction: Sendable {
    case previous, play, toggle, next, reveal

    fileprivate var spotifyCommand: String? {
        // previous track, play, playpause and next track in Spotify.sdef.
        switch self {
        case .previous: "Prev"
        case .play: "Play"
        case .toggle: "PlPs"
        case .next: "Next"
        case .reveal: nil
        }
    }

    /// Showing Spotify is a plain activation. Every other action sends Apple Events to the player.
    func needsAppleEvents(on endpoint: MusicEndpoint) -> Bool {
        switch endpoint {
        case .embedded: false
        case .spotify: self != .reveal
        case .browser: true
        }
    }
}

/// Sends the scripting dictionary commands as Apple Events from Cala's own process, addressed by PID.
/// A bundle-addressed event can relaunch an app that quits after the running check; one sent to its old PID fails.
/// Events used to go through `osascript` and AppleScriptObjC, but macOS never delivers the replies to
/// NSAppleEventDescriptor events sent from there: every query timed out with -1712 although the target received it.
enum MusicAutomation {
    typealias Players = (players: [MusicPlayer], issues: [MusicIssue], successfulApps: Set<MusicApp>)

    /// The longest one app's scan may take, counted after any Automation consent prompt.
    static let scanBudget: TimeInterval = 4

    static func scan(_ apps: [MusicApp: pid_t], cancel: ModuleCancellation) -> Players {
        var players: [MusicPlayer] = []
        var issues: [MusicIssue] = []
        var successfulApps = Set<MusicApp>()
        for app in MusicApp.allCases {
            guard let pid = apps[app], !cancel.isCancelled else { continue }
            do {
                // The scan shares the serial queue with controls, so each app gets one bounded budget.
                let budget = MusicEventBudget(deadline: Date().addingTimeInterval(scanBudget))
                let target = try MusicEventTarget(app: app, pid: pid, cancel: cancel, budget: budget)
                switch app {
                case .spotify:
                    players.append(MusicPlayer(endpoint: .spotify(pid: pid), reading: try spotifyReading(target)))
                    successfulApps.insert(app)
                case .chrome, .brave:
                    let rows = try browserTabs(target)
                    successfulApps.insert(app)
                    for row in rows {
                        guard let reading = MusicOutput.youtube(row.payload) else {
                            if !issues.contains(where: { $0.app == app }) {
                                issues.append(MusicIssue(app: app, failure: .readFailed))
                            }
                            continue
                        }
                        let endpoint = MusicEndpoint.browser(app: app, pid: pid, window: row.window, tab: row.tab)
                        players.append(MusicPlayer(endpoint: endpoint, reading: reading))
                    }
                }
                MusicEventLog.recover(app)
            } catch {
                let failure = MusicEventError.failure(error, app: app)
                MusicEventLog.failed(app, "scan", error: error)
                // An app that closed between discovery and the query is not an issue.
                if failure != .unavailable { issues.append(MusicIssue(app: app, failure: failure)) }
            }
        }
        return (players, issues, successfulApps)
    }

    static func perform(_ action: MusicAction, on endpoint: MusicEndpoint, cancel: ModuleCancellation) throws {
        guard let application = endpoint.application else { return }
        guard action.needsAppleEvents(on: endpoint) else {
            // Showing Spotify only activates it, which MusicService does after this returns. No Automation needed.
            guard !cancel.isCancelled, running(application.app, pid: application.pid) != nil else {
                throw MusicFailure.unavailable
            }
            return
        }
        do {
            let target = try MusicEventTarget(app: application.app, pid: application.pid, cancel: cancel)
            switch endpoint {
            case .embedded:
                return
            case .spotify:
                guard let command = action.spotifyCommand else { return }
                try target.send("spfy", command)
            case let .browser(_, _, window, tab):
                guard let (windowObject, tabObject) = try browserTab(target, window: window, tab: tab) else {
                    throw MusicFailure.unavailable
                }
                if action == .reveal {
                    try reveal(target, window: windowObject, tab: tab)
                    return
                }
                let reply = try target.javaScript(browserControl(action), in: tabObject)
                if reply == MusicControlReply.confirmPlayback.rawValue {
                    for delay in MusicControlReply.confirmationDelays {
                        Thread.sleep(forTimeInterval: delay)
                        let confirmation = try target.javaScript(browserPlaybackConfirmation, in: tabObject)
                        if confirmation == MusicControlReply.ok.rawValue { return }
                        if confirmation == MusicControlReply.unavailable.rawValue { throw MusicFailure.unavailable }
                    }
                    throw MusicFailure.noControl
                }
                if let failure = MusicControlReply.failure(for: reply) { throw failure }
            }
        } catch {
            MusicEventLog.failed(application.app, "\(action)", error: error)
            throw MusicEventError.failure(error, app: application.app)
        }
    }

    /// Waits for a Spotify that may still be starting, then sends Play until the player reports playback.
    static func startSpotify(pid: pid_t, launched: Bool, cancel: ModuleCancellation) throws {
        var run = MusicSpotifyStartup.Run(launched: launched)
        while true {
            guard !cancel.isCancelled, running(.spotify, pid: pid) != nil else { throw MusicFailure.unavailable }
            let started = Date()
            var consent: TimeInterval = 0
            let reading: Result<MusicPlayback, MusicFailure>
            var target: MusicEventTarget?
            do {
                // The consent prompt blocks here until the user answers; that wait is not Spotify's startup.
                let candidate = try MusicEventTarget(app: .spotify, pid: pid, cancel: cancel)
                consent = Date().timeIntervalSince(started)
                target = candidate
                reading = .success(try spotifyPlayback(candidate, timeout: 1))
            } catch {
                if target == nil { consent = Date().timeIntervalSince(started) }
                MusicEventLog.failed(.spotify, "startup", error: error)
                reading = .failure(MusicEventError.failure(error, app: .spotify))
            }
            run.advance(by: Date().timeIntervalSince(started), consent: consent)
            switch run.next(after: reading) {
            case .done:
                return
            case let .fail(failure):
                throw failure
            case .sendPlay:
                let sent = Date()
                do {
                    try target?.send("spfy", "Play", timeout: 1)
                    run.play(failed: nil)
                } catch {
                    MusicEventLog.failed(.spotify, "startup play", error: error)
                    let failure = MusicEventError.failure(error, app: .spotify)
                    if failure == .automationDenied { throw failure }
                    run.play(failed: failure)
                }
                run.advance(by: Date().timeIntervalSince(sent))
            case .wait:
                break
            }
            Thread.sleep(forTimeInterval: MusicSpotifyStartup.retryInterval)
            run.advance(by: MusicSpotifyStartup.retryInterval)
        }
    }

    static func running(_ app: MusicApp, pid: pid_t) -> NSRunningApplication? {
        guard let running = NSRunningApplication(processIdentifier: pid), !running.isTerminated,
              running.bundleIdentifier == app.rawValue else { return nil }
        return running
    }

    // MARK: Spotify

    private static func spotifyPlayback(_ target: MusicEventTarget, timeout: TimeInterval = 2) throws -> MusicPlayback {
        let state = try target.get("pPlS", of: .null(), timeout: timeout)
        return MusicOutput.spotifyPlayback(state?.enumCodeValue ?? 0)
    }

    private static func spotifyReading(_ target: MusicEventTarget) throws -> MusicReading {
        let playback = try spotifyPlayback(target)
        let track = MusicEventTarget.property("pTrk", of: .null())
        let title: String
        do {
            title = MusicEventTarget.text(try target.get("pnam", of: track))
        } catch let error as MusicEventError where error.isMissingObject {
            return MusicReading(playback: playback, track: nil)
        }
        if title.isEmpty { return MusicReading(playback: playback, track: nil) }
        let artist = MusicEventTarget.text(try target.get("pArt", of: track))
        let artwork = MusicEventTarget.text(try target.get("aUrl", of: track))
        let duration = try target.get("pDur", of: track)?.doubleValue
        let position = try target.get("pPos", of: .null())?.doubleValue
        return MusicOutput.spotify(playback, title: title, artist: artist, artwork: artwork,
                                   durationMS: duration, position: position)
    }

    // MARK: Browsers

    private static func browserTabs(_ target: MusicEventTarget) throws -> [(window: String, tab: String, payload: String)] {
        var found: [(window: String, tab: String, payload: String)] = []
        guard let windowIDs = try target.get("ID  ", of: MusicEventTarget.every("cwin", in: .null())) else { return found }
        for windowIDs in MusicEventTarget.items(windowIDs) {
            do {
                let windowID = MusicEventTarget.text(windowIDs)
                let window = MusicEventTarget.element("cwin", id: windowID, in: .null())
                let allTabs = MusicEventTarget.every("CrTb", in: window)
                guard let urls = try target.get("URL ", of: allTabs) else { continue }
                var tabIDs: [NSAppleEventDescriptor]?
                for (index, url) in MusicEventTarget.items(urls).enumerated() where isMusicURL(MusicEventTarget.text(url)) {
                    do {
                        if tabIDs == nil { tabIDs = try target.get("ID  ", of: allTabs).map(MusicEventTarget.items) }
                        guard let ids = tabIDs, index < ids.count else { continue }
                        let tabID = MusicEventTarget.text(ids[index])
                        guard !tabID.isEmpty else { continue }
                        let tab = MusicEventTarget.element("CrTb", id: tabID, in: window)
                        guard isMusicURL(MusicEventTarget.text(try target.get("URL ", of: tab))) else { continue }
                        if let payload = try target.javaScript(browserReading, in: tab), !payload.isEmpty {
                            found.append((windowID, tabID, payload))
                        }
                    } catch let error as MusicEventError where error.isMissingObject {
                        // The tab closed or moved during the scan.
                    }
                }
            } catch let error as MusicEventError where error.isMissingObject {
                // The window closed during the scan.
            }
        }
        return found
    }

    private static func browserTab(_ target: MusicEventTarget, window: String,
                                   tab: String) throws -> (NSAppleEventDescriptor, NSAppleEventDescriptor)? {
        let windowObject = MusicEventTarget.element("cwin", id: window, in: .null())
        let tabObject = MusicEventTarget.element("CrTb", id: tab, in: windowObject)
        do {
            guard isMusicURL(MusicEventTarget.text(try target.get("URL ", of: tabObject))) else { return nil }
        } catch let error as MusicEventError where error.isMissingObject {
            return nil
        }
        return (windowObject, tabObject)
    }

    private static func reveal(_ target: MusicEventTarget, window: NSAppleEventDescriptor, tab: String) throws {
        let ids = try target.get("ID  ", of: MusicEventTarget.every("CrTb", in: window)).map(MusicEventTarget.items) ?? []
        guard let index = ids.firstIndex(where: { MusicEventTarget.text($0) == tab }) else {
            throw MusicFailure.unavailable
        }
        try target.set("acTI", of: window, to: NSAppleEventDescriptor(int32: Int32(index + 1)))
        if try target.get("pmnd", of: window)?.booleanValue == true {
            try target.set("pmnd", of: window, to: NSAppleEventDescriptor(boolean: false))
        }
        try target.set("pidx", of: window, to: NSAppleEventDescriptor(int32: 1))
    }

    static func isMusicURL(_ url: String) -> Bool {
        url == "https://music.youtube.com" || url.hasPrefix("https://music.youtube.com/")
    }

    static let browserReading = #"""
        (() => {
            if (location.origin !== 'https://music.youtube.com') return '';
            const session = navigator.mediaSession;
            const metadata = session?.metadata;
            const video = document.querySelector('video');
            const player = document.querySelector('ytmusic-player-bar');
            let state = session?.playbackState;
            if (video?.ended) state = 'stopped';
            else if (state !== 'playing' && state !== 'paused') {
                state = video?.currentSrc ? (video.paused ? 'paused' : 'playing') : 'stopped';
            }
            const title = metadata?.title || player?.querySelector('.title')?.textContent;
            let hasQueue = video?.currentSrc || video?.src || video?.srcObject || title?.trim() ? true : null;
            if (hasQueue === null) {
                try {
                    const queue = document.querySelector('ytmusic-player-queue')?.getState?.()?.queue;
                    // The player bar can appear before an existing queue has loaded.
                    if (Array.isArray(queue?.items)) {
                        hasQueue = queue.items.length > 0 || (queue.automixItems?.length ?? 0) > 0;
                    }
                } catch {
                    // An unreadable queue stays unknown.
                }
            }
            const signIn = document.querySelector(
                'ytmusic-nav-bar .sign-in-link, ytmusic-nav-bar a[href*="ServiceLogin"], ' +
                'ytmusic-nav-bar a[href*="/signin"], ytmusic-nav-bar [aria-label="Sign in"], ' +
                'ytmusic-nav-bar [aria-label="Iniciar sesión"]'
            );
            const account = document.querySelector(
                'ytmusic-nav-bar #avatar-btn, ytmusic-nav-bar ytmusic-settings-button img, ' +
                'ytmusic-nav-bar ytmusic-account-button'
            );
            const loggedIn = window.ytcfg?.get?.('LOGGED_IN');
            const accountState = signIn || loggedIn === false ? 'signedOut'
                : account || loggedIn === true ? 'signedIn' : 'unknown';
            return JSON.stringify({
                state,
                session: accountState,
                hasQueue,
                title,
                artist: metadata?.artist || player?.querySelector('.byline')?.textContent,
                artwork: metadata?.artwork?.map(image => image.src).reverse(),
                duration: video?.duration,
                position: video?.currentTime
            });
        })()
        """#

    static func browserControl(_ action: MusicAction) -> String {
        let selectors: String
        switch action {
        case .play, .toggle: selectors = "#play-pause-button, .play-pause-button, button[data-title-no-tooltip='Play'], button[data-title-no-tooltip='Pause']"
        case .next: selectors = ".next-button, #next-button, button[data-title-no-tooltip='Next']"
        case .previous: selectors = ".previous-button, #previous-button, button[data-title-no-tooltip='Previous']"
        case .reveal: return ""
        }
        return """
            (() => {
                if (location.origin !== 'https://music.youtube.com') return 'unavailable';
                const player = document.querySelector('ytmusic-player-bar');
                const video = document.querySelector('video');
                \(action == .play ? "if (video ? !video.paused && !video.ended : navigator.mediaSession?.playbackState === 'playing') return 'ok';" : "")
                for (const candidate of player?.querySelectorAll("\(selectors)") ?? []) {
                    const button = candidate.querySelector('button') ?? candidate;
                    if (!button.disabled && button.getAttribute('aria-disabled') !== 'true' &&
                        candidate.getAttribute('aria-disabled') !== 'true') {
                        button.click();
                        return 'ok';
                    }
                }
                \(action == .toggle || action == .play ? videoToggle : "")
                return 'noControl';
            })()
            """
    }

    private static let videoToggle = """
        if (video) {
            if (video.paused || video.ended) {
                video.play().catch(() => {});
                return 'confirmPlayback';
            }
            video.pause();
            return video.paused ? 'ok' : 'noControl';
        }
        """

    // Chromium's scripting reply is synchronous. Check the video separately after Play has settled.
    static let browserPlaybackConfirmation = """
        (() => {
            if (location.origin !== 'https://music.youtube.com') return 'unavailable';
            const video = document.querySelector('video');
            return video && !video.paused && !video.ended && video.readyState >= 3 ? 'ok' : 'noControl';
        })()
        """
}

/// An Apple Event error number, as the target or the Apple Event Manager reported it.
struct MusicEventError: Error, Equatable {
    let code: Int

    /// errAENoSuchObject and errAEIllegalIndex: the window or tab went away.
    var isMissingObject: Bool { code == -1728 || code == -1719 }

    static func failure(_ error: Error, app: MusicApp) -> MusicFailure {
        if let failure = error as? MusicFailure { return failure }
        if let error = error as? MusicEventError { return MusicFailure.scriptError(error.code, app: app) }
        return .readFailed
    }
}

/// One target process. Every event waits for its reply and never shows UI in the target.
struct MusicEventTarget {
    let app: MusicApp
    let pid: pid_t
    let cancel: ModuleCancellation
    private let address: NSAppleEventDescriptor
    private let budget: MusicEventBudget

    /// A budget's clock starts after the permission check, so a consent prompt does not spend it.
    init(app: MusicApp, pid: pid_t, cancel: ModuleCancellation, budget: MusicEventBudget? = nil) throws {
        guard !cancel.isCancelled, MusicAutomation.running(app, pid: pid) != nil else { throw MusicFailure.unavailable }
        self.app = app
        self.pid = pid
        self.cancel = cancel
        address = NSAppleEventDescriptor(processIdentifier: pid)
        let checked = Date()
        if let descriptor = address.aeDesc {
            // Asks once when the user has not decided yet, then answers from the Automation settings.
            let permission = AEDeterminePermissionToAutomateTarget(descriptor, AEEventClass(typeWildCard),
                                                                   AEEventID(typeWildCard), true)
            guard permission == noErr else { throw MusicEventError(code: Int(permission)) }
        }
        self.budget = MusicEventBudget(deadline: budget?.deadline?.addingTimeInterval(Date().timeIntervalSince(checked)))
    }

    @discardableResult
    func send(_ eventClass: String, _ eventID: String, direct: NSAppleEventDescriptor? = nil,
              parameter: (key: String, value: NSAppleEventDescriptor)? = nil,
              timeout: TimeInterval = 2) throws -> NSAppleEventDescriptor? {
        guard !cancel.isCancelled, MusicAutomation.running(app, pid: pid) != nil else { throw MusicFailure.unavailable }
        guard let timeout = budget.timeout(timeout) else { throw MusicEventError(code: -1712) }
        let event = NSAppleEventDescriptor.appleEvent(withEventClass: Self.code(eventClass), eventID: Self.code(eventID),
                                                      targetDescriptor: address,
                                                      returnID: AEReturnID(kAutoGenerateReturnID),
                                                      transactionID: AETransactionID(kAnyTransactionID))
        if let direct { event.setParam(direct, forKeyword: keyDirectObject) }
        if let parameter { event.setParam(parameter.value, forKeyword: Self.code(parameter.key)) }
        let reply: NSAppleEventDescriptor
        do {
            reply = try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: timeout)
        } catch {
            throw MusicEventError(code: (error as NSError).code)
        }
        if let number = reply.paramDescriptor(forKeyword: keyErrorNumber)?.int32Value, number != 0 {
            throw MusicEventError(code: Int(number))
        }
        return reply.paramDescriptor(forKeyword: keyDirectObject)
    }

    func get(_ property: String, of container: NSAppleEventDescriptor,
             timeout: TimeInterval = 2) throws -> NSAppleEventDescriptor? {
        try send("core", "getd", direct: Self.property(property, of: container), timeout: timeout)
    }

    func set(_ property: String, of container: NSAppleEventDescriptor, to value: NSAppleEventDescriptor) throws {
        try send("core", "setd", direct: Self.property(property, of: container), parameter: ("data", value))
    }

    /// Chromium's `execute javascript`. The reply is the script's synchronous result as text.
    func javaScript(_ source: String, in tab: NSAppleEventDescriptor) throws -> String? {
        try send("CrSu", "ExJa", direct: tab, parameter: ("JvSc", NSAppleEventDescriptor(string: source)))?.stringValue
    }

    static func property(_ code: String, of container: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        specifier("prop", form: "prop", selector: NSAppleEventDescriptor(typeCode: Self.code(code)), in: container)
    }

    static func element(_ elementClass: String, id: String, in container: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        specifier(elementClass, form: "ID  ", selector: NSAppleEventDescriptor(string: id), in: container)
    }

    static func every(_ elementClass: String, in container: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let all = NSAppleEventDescriptor(descriptorType: code("abso"), data: NSAppleEventDescriptor(typeCode: code("all ")).data)
        return specifier(elementClass, form: "indx", selector: all ?? .null(), in: container)
    }

    static func items(_ list: NSAppleEventDescriptor) -> [NSAppleEventDescriptor] {
        guard list.numberOfItems > 0 else { return [] }
        return (1...list.numberOfItems).compactMap { list.atIndex($0) }
    }

    static func text(_ value: NSAppleEventDescriptor?) -> String { value?.stringValue ?? "" }

    private static func specifier(_ wanted: String, form: String, selector: NSAppleEventDescriptor,
                                  in container: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let record = NSAppleEventDescriptor.record()
        record.setDescriptor(NSAppleEventDescriptor(typeCode: code(wanted)), forKeyword: code("want"))
        record.setDescriptor(NSAppleEventDescriptor(enumCode: code(form)), forKeyword: code("form"))
        record.setDescriptor(selector, forKeyword: code("seld"))
        record.setDescriptor(container, forKeyword: code("from"))
        return record.coerce(toDescriptorType: code("obj ")) ?? record
    }

    static func code(_ fourCC: String) -> UInt32 {
        fourCC.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
    }
}

/// Writes each app's Apple Event failure to debug.log once, until a scan of that app succeeds again.
enum MusicEventLog {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var reported: [MusicApp: Int] = [:]

    static func failed(_ app: MusicApp, _ operation: String, error: Error) {
        let code = (error as? MusicEventError)?.code
        let failure = MusicEventError.failure(error, app: app)
        if operation == "scan" {
            let key = code ?? -1
            let isNew = lock.withLock {
                defer { reported[app] = key }
                return reported[app] != key
            }
            guard isNew else { return }
        }
        log("music: \(app.title) \(operation) failed: \(failure)\(code.map { " (Apple Event error \($0))" } ?? "")")
    }

    static func recover(_ app: MusicApp) {
        lock.withLock { _ = reported.removeValue(forKey: app) }
    }
}
