import AppKit

enum MusicAction: Sendable {
    case previous, play, toggle, next, reveal

    fileprivate var spotifyCommand: String? {
        // previous track, playpause and next track in Spotify.sdef.
        switch self {
        case .previous: "Prev"
        case .play: "Play"
        case .toggle: "PlPs"
        case .next: "Next"
        case .reveal: nil
        }
    }
}

enum MusicAutomation {
    typealias Players = (players: [MusicPlayer], issues: [MusicIssue], successfulApps: Set<MusicApp>)

    static func scan(_ apps: [MusicApp: pid_t], cancel: ModuleCancellation) -> Players {
        var players: [MusicPlayer] = []
        var issues: [MusicIssue] = []
        var successfulApps = Set<MusicApp>()
        for app in MusicApp.allCases {
            guard let pid = apps[app], !cancel.isCancelled else { continue }
            do {
                switch app {
                case .spotify:
                    let payload: MusicOutput.SpotifyPayload = try run(spotifyQuery, app: app, pid: pid, cancel: cancel)
                    players.append(MusicPlayer(endpoint: .spotify(pid: pid), reading: payload.reading))
                    successfulApps.insert(app)
                case .chrome, .brave:
                    let rows: [[String]] = try run(browserQuery, app: app, pid: pid, cancel: cancel)
                    successfulApps.insert(app)
                    for row in rows where row.count == 3 {
                        guard let reading = MusicOutput.youtube(row[2]) else {
                            if !issues.contains(where: { $0.app == app }) {
                                issues.append(MusicIssue(app: app, failure: .readFailed))
                            }
                            continue
                        }
                        let endpoint = MusicEndpoint.browser(app: app, pid: pid, window: row[0], tab: row[1])
                        players.append(MusicPlayer(endpoint: endpoint, reading: reading))
                    }
                }
            } catch MusicFailure.unavailable {
                // The app closed between discovery and the query.
            } catch {
                issues.append(MusicIssue(app: app, failure: error as? MusicFailure ?? .readFailed))
            }
        }
        return (players, issues, successfulApps)
    }

    static func perform(_ action: MusicAction, on endpoint: MusicEndpoint, cancel: ModuleCancellation) throws {
        guard let target = endpoint.application, let body = actionBody(action, on: endpoint) else { return }
        let result: [String] = try run(body, app: target.app, pid: target.pid, cancel: cancel)
        if result.first == MusicControlReply.confirmPlayback.rawValue,
           case let .browser(_, _, window, tab) = endpoint {
            let probe = browserCommand(browserPlaybackConfirmation, target: browserTarget(window: window, tab: tab))
            for delay in MusicControlReply.confirmationDelays {
                Thread.sleep(forTimeInterval: delay)
                let confirmation: [String] = try run(probe, app: target.app, pid: target.pid, cancel: cancel)
                if confirmation.first == MusicControlReply.ok.rawValue { return }
                if confirmation.first == MusicControlReply.unavailable.rawValue { throw MusicFailure.unavailable }
            }
            throw MusicFailure.noControl
        }
        if let failure = MusicControlReply.failure(for: result.first) { throw failure }
    }

    static func actionBody(_ action: MusicAction, on endpoint: MusicEndpoint) -> String? {
        switch endpoint {
        case .embedded: return nil
        case .spotify:
            guard let command = action.spotifyCommand else { return nil }
            return """
                my sendEvent(targetAddress, \(code("spfy")), \(code(command)), missing value, 0, missing value)
                return my musicJSON({"ok"})
                """
        case let .browser(_, _, window, tab):
            let target = browserTarget(window: window, tab: tab)
            if action != .reveal { return browserCommand(browserControl(action), target: target) }
            return target + "\n" + """
                set tabIDs to my getProperty(targetAddress, \(code("ID  ")), my allElements(\(code("CrTb")), targetWindow))
                repeat with tabNumber from 1 to tabIDs's numberOfItems()
                    set candidateID to (tabIDs's descriptorAtIndex:tabNumber)'s stringValue()
                    if candidateID is not missing value and (candidateID as text) is \(literal(tab)) then
                        my setProperty(targetAddress, \(code("acTI")), targetWindow, current application's NSAppleEventDescriptor's descriptorWithInt32:tabNumber)
                        set minimizedValue to my getProperty(targetAddress, \(code("pmnd")), targetWindow)
                        if minimizedValue's booleanValue() as boolean then
                            my setProperty(targetAddress, \(code("pmnd")), targetWindow, current application's NSAppleEventDescriptor's descriptorWithBoolean:false)
                        end if
                        my setProperty(targetAddress, \(code("pidx")), targetWindow, current application's NSAppleEventDescriptor's descriptorWithInt32:1)
                        return my musicJSON({"ok"})
                    end if
                end repeat
                return my musicJSON({"unavailable"})
                """
        }
    }

    private static func browserTarget(window: String, tab: String) -> String {
        """
        set targetWindow to my elementByID(\(code("cwin")), \(literal(window)), rootObject)
        set targetTab to my elementByID(\(code("CrTb")), \(literal(tab)), targetWindow)
        if not my isMusicURL(my getProperty(targetAddress, \(code("URL ")), targetTab)) then return my musicJSON({"unavailable"})
        """
    }

    private static func browserCommand(_ script: String, target: String) -> String {
        target + "\n" + """
            set outcome to my executeJavaScript(targetAddress, targetTab, \(literal(script)))
            if outcome is missing value then return my musicJSON({"noControl"})
            return my musicJSON({outcome as text})
            """
    }

    static func startSpotify(pid: pid_t, cancel: ModuleCancellation) throws {
        let readiness = """
            my getProperty(targetAddress, \(code("pPlS")), rootObject)
            return my musicJSON({"ready"})
            """
        var lastFailure = MusicFailure.unavailable
        for delay in MusicSpotifyStartup.delays {
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
            guard !cancel.isCancelled, running(.spotify, pid: pid) != nil else { throw MusicFailure.unavailable }
            do {
                let _: [String] = try run(readiness, app: .spotify, pid: pid, cancel: cancel)
                try perform(.play, on: .spotify(pid: pid), cancel: cancel)
                return
            } catch MusicFailure.automationDenied {
                throw MusicFailure.automationDenied
            } catch {
                lastFailure = error as? MusicFailure ?? .readFailed
            }
        }
        throw lastFailure
    }

    static func running(_ app: MusicApp, pid: pid_t) -> NSRunningApplication? {
        guard let running = NSRunningApplication(processIdentifier: pid), !running.isTerminated,
              running.bundleIdentifier == app.rawValue else { return nil }
        return running
    }

    private static func run<T: Decodable>(_ body: String, app: MusicApp, pid: pid_t, cancel: ModuleCancellation) throws -> T {
        guard !cancel.isCancelled, running(app, pid: pid) != nil else { throw MusicFailure.unavailable }
        let target = NSAppleEventDescriptor(processIdentifier: pid)
        if let descriptor = target.aeDesc {
            let permission = AEDeterminePermissionToAutomateTarget(descriptor, AEEventClass(typeWildCard),
                                                                   AEEventID(typeWildCard), true)
            guard permission == noErr else { throw MusicFailure.scriptError(Int(permission), app: app) }
        }
        guard !cancel.isCancelled, running(app, pid: pid) != nil else { throw MusicFailure.unavailable }
        let process = UsageProcess.run("/usr/bin/osascript", ["-e", script(body, app: app, pid: pid)],
                                       timeout: 4, cancel: cancel)
        if cancel.isCancelled { throw MusicFailure.unavailable }
        guard process.status == 0, !process.timedOut else { throw MusicFailure.readFailed }
        if let output = String(data: process.data, encoding: .utf8), output.hasPrefix("error:") {
            let number = Int(output.dropFirst(6).trimmingCharacters(in: .whitespacesAndNewlines))
            throw MusicFailure.scriptError(number, app: app)
        }
        guard let value = try? JSONDecoder().decode(T.self, from: process.data) else { throw MusicFailure.readFailed }
        return value
    }

    /// Send the scripting dictionary commands from AppleScript using a process address. A bundle-addressed tell
    /// can relaunch an app that quits after the running check. An event sent to its old PID fails instead.
    static func script(_ body: String, app: MusicApp, pid: pid_t) -> String {
        """
        use framework "Foundation"
        use framework "AppKit"

        on musicJSON(rows)
            set jsonData to current application's NSJSONSerialization's dataWithJSONObject:rows options:0 |error|:(missing value)
            set jsonText to current application's NSString's alloc()'s initWithData:jsonData encoding:(current application's NSUTF8StringEncoding)
            return jsonText as text
        end musicJSON

        \(eventHandlers)
        \(app == .spotify ? "" : browserHandlers)

        try
            set targetApp to current application's NSRunningApplication's runningApplicationWithProcessIdentifier:\(pid)
            if targetApp is missing value then return "error:-600"
            if (targetApp's isTerminated() as boolean) then return "error:-600"
            if (targetApp's bundleIdentifier() as text) is not "\(app.rawValue)" then return "error:-600"
            set targetAddress to current application's NSAppleEventDescriptor's descriptorWithProcessIdentifier:\(pid)
            set rootObject to current application's NSAppleEventDescriptor's nullDescriptor()
            \(body)
        on error number scriptNumber
            return "error:" & scriptNumber
        end try
        """
    }

    private static let eventHandlers = """
        on sendEvent(address, eventClass, eventKind, directObject, argumentKey, argumentValue)
            set messageEvent to current application's NSAppleEventDescriptor's appleEventWithEventClass:eventClass eventID:eventKind targetDescriptor:address returnID:-1 transactionID:0
            if directObject is not missing value then messageEvent's setParamDescriptor:directObject forKeyword:\(code("----"))
            if argumentValue is not missing value then messageEvent's setParamDescriptor:argumentValue forKeyword:argumentKey
            set {eventReply, sendError} to messageEvent's sendEventWithOptions:\(kAEWaitReply | kAENeverInteract) |timeout|:2 |error|:(reference)
            if sendError is not missing value then error number (sendError's code() as integer)
            if eventReply is missing value then error number -1708
            set replyError to eventReply's paramDescriptorForKeyword:\(code("errn"))
            if replyError is not missing value then
                set replyNumber to replyError's int32Value() as integer
                if replyNumber is not 0 then error number replyNumber
            end if
            return eventReply's paramDescriptorForKeyword:\(code("----"))
        end sendEvent

        on objectSpecifier(desiredClass, keyForm, selectorValue, containerValue)
            set descriptors to current application's NSAppleEventDescriptor
            set specifierRecord to descriptors's recordDescriptor()
            specifierRecord's setDescriptor:(descriptors's descriptorWithTypeCode:desiredClass) forKeyword:\(code("want"))
            specifierRecord's setDescriptor:(descriptors's descriptorWithEnumCode:keyForm) forKeyword:\(code("form"))
            specifierRecord's setDescriptor:selectorValue forKeyword:\(code("seld"))
            specifierRecord's setDescriptor:containerValue forKeyword:\(code("from"))
            return specifierRecord's coerceToDescriptorType:\(code("obj "))
        end objectSpecifier

        on propertyOf(propertyCode, containerValue)
            set propertyKey to current application's NSAppleEventDescriptor's descriptorWithTypeCode:propertyCode
            return my objectSpecifier(\(code("prop")), \(code("prop")), propertyKey, containerValue)
        end propertyOf

        on getProperty(address, propertyCode, containerValue)
            return my sendEvent(address, \(code("core")), \(code("getd")), my propertyOf(propertyCode, containerValue), 0, missing value)
        end getProperty

        on textOf(valueDescriptor)
            if valueDescriptor is missing value then return ""
            set valueText to valueDescriptor's stringValue()
            if valueText is missing value then return ""
            return valueText as text
        end textOf
        """

    private static let browserHandlers = """
        on setProperty(address, propertyCode, containerValue, newValue)
            my sendEvent(address, \(code("core")), \(code("setd")), my propertyOf(propertyCode, containerValue), \(code("data")), newValue)
        end setProperty

        on elementByID(desiredClass, identifier, containerValue)
            set identifierDescriptor to current application's NSAppleEventDescriptor's descriptorWithString:identifier
            return my objectSpecifier(desiredClass, \(code("ID  ")), identifierDescriptor, containerValue)
        end elementByID

        on allElements(desiredClass, containerValue)
            set descriptors to current application's NSAppleEventDescriptor
            set allCode to descriptors's descriptorWithTypeCode:\(code("all "))
            set ordinal to descriptors's descriptorWithDescriptorType:\(code("abso")) |data|:(allCode's |data|())
            return my objectSpecifier(desiredClass, \(code("indx")), ordinal, containerValue)
        end allElements

        on executeJavaScript(address, tabObject, sourceText)
            set scriptDescriptor to current application's NSAppleEventDescriptor's descriptorWithString:sourceText
            set javascriptResult to my sendEvent(address, \(code("CrSu")), \(code("ExJa")), tabObject, \(code("JvSc")), scriptDescriptor)
            if javascriptResult is missing value then return missing value
            return javascriptResult's stringValue()
        end executeJavaScript

        on isMusicURL(urlDescriptor)
            set tabURL to my textOf(urlDescriptor)
            return tabURL is "https://music.youtube.com" or tabURL starts with "https://music.youtube.com/"
        end isMusicURL
        """

    static let spotifyQuery = """
        set musicState to "stopped"
        set spotifyState to my getProperty(targetAddress, \(code("pPlS")), rootObject)
        set stateCode to spotifyState's enumCodeValue() as integer
        if stateCode is \(code("kPSP")) then set musicState to "playing"
        if stateCode is \(code("kPSp")) then set musicState to "paused"
        set trackObject to my propertyOf(\(code("pTrk")), rootObject)
        try
            set trackTitle to my textOf(my getProperty(targetAddress, \(code("pnam")), trackObject))
        on error number -1728
            return my musicJSON({musicState})
        end try
        if trackTitle is "" then return my musicJSON({musicState})
        set trackArtist to my textOf(my getProperty(targetAddress, \(code("pArt")), trackObject))
        set coverURL to my textOf(my getProperty(targetAddress, \(code("aUrl")), trackObject))
        set durationMS to (my getProperty(targetAddress, \(code("pDur")), trackObject))'s doubleValue() as real
        set positionSeconds to (my getProperty(targetAddress, \(code("pPos")), rootObject))'s doubleValue() as real
        return my musicJSON({musicState, trackTitle, trackArtist, coverURL, durationMS, positionSeconds})
        """

    static let browserQuery = """
        set foundTabs to {}
        set windowIDs to my getProperty(targetAddress, \(code("ID  ")), my allElements(\(code("cwin")), rootObject))
        if windowIDs is missing value then return my musicJSON(foundTabs)
        repeat with windowNumber from 1 to windowIDs's numberOfItems()
            try
                set windowID to my textOf(windowIDs's descriptorAtIndex:windowNumber)
                set musicWindow to my elementByID(\(code("cwin")), windowID, rootObject)
                set allTabs to my allElements(\(code("CrTb")), musicWindow)
                set tabURLs to my getProperty(targetAddress, \(code("URL ")), allTabs)
                if tabURLs is not missing value then
                    set tabIDs to missing value
                    repeat with tabNumber from 1 to tabURLs's numberOfItems()
                        if my isMusicURL(tabURLs's descriptorAtIndex:tabNumber) then
                            try
                                if tabIDs is missing value then set tabIDs to my getProperty(targetAddress, \(code("ID  ")), allTabs)
                                set tabID to my textOf(tabIDs's descriptorAtIndex:tabNumber)
                                if tabID is not "" then
                                    set musicTab to my elementByID(\(code("CrTb")), tabID, musicWindow)
                                    if my isMusicURL(my getProperty(targetAddress, \(code("URL ")), musicTab)) then
                                        set payload to my executeJavaScript(targetAddress, musicTab, \(literal(browserReading)))
                                        if payload is not missing value and (payload as text) is not "" then
                                            set end of foundTabs to {windowID, tabID, payload as text}
                                        end if
                                    end if
                                end if
                            on error number tabError
                                if tabError is not -1728 and tabError is not -1719 then error number tabError
                            end try
                        end if
                    end repeat
                end if
            on error number windowError
                if windowError is not -1728 and windowError is not -1719 then error number windowError
            end try
        end repeat
        return my musicJSON(foundTabs)
        """

    private static func code(_ fourCC: String) -> UInt32 {
        fourCC.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    private static func literal(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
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
