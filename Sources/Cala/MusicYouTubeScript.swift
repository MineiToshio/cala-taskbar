/// Static scripts for the existing WebKit document. Every request and control argument travels through WebKit.
enum MusicYouTubeScript {
    private static let document = #"""
        if (location.origin !== 'https://music.youtube.com') return null;
        const bridge = window.__calaYouTubeMusic ??= {
            id: crypto.randomUUID(), account: null, revision: 0, requests: new Map()
        };
        const cfg = key => window.ytcfg?.get?.(key);
        const session = () => cfg('LOGGED_IN') === false ||
            document.querySelector('ytmusic-nav-bar .sign-in-link, ytmusic-nav-bar a[href*="ServiceLogin"], ytmusic-nav-bar a[href*="/signin"]')
            ? 'signedOut' : cfg('LOGGED_IN') === true ||
                document.querySelector('ytmusic-nav-bar #avatar-btn, ytmusic-nav-bar ytmusic-account-button')
                ? 'signedIn' : 'unknown';
        const scope = () => {
            const account = JSON.stringify([session(), cfg('DATASYNC_ID'), cfg('DELEGATED_SESSION_ID'),
                cfg('SESSION_INDEX'), cfg('USER_SESSION_ID')]);
            if (account !== bridge.account) {
                bridge.account = account;
                bridge.revision++;
            }
            return bridge.id + ':' + bridge.revision;
        };
        """#

    static let abort = #"""
        if (location.origin === 'https://music.youtube.com') {
            window.__calaYouTubeMusic?.requests.get(requestID)?.abort();
        }
        """#

    static let context = document + "\n" + #"""
        return JSON.stringify({scope: scope(), session: session()});
        """#

    static let contextMatches = document + "\n" + #"""
        return scope() === expectedScope;
        """#

    static let continuationParameters = #"""
        const setContinuation = (url, token) => {
            let value = token;
            try { value = decodeURIComponent(token); } catch { /* Keep a literal percent sign. */ }
            url.searchParams.set('ctoken', value);
            url.searchParams.set('continuation', value);
        };
        """#

    static let request = document + "\n" + continuationParameters + "\n" + #"""
        if (scope() !== expectedScope) return {status: 0, type: 'stale'};
        if (session() === 'signedOut' && requiresAccount) return {status: 0, type: 'session'};
        const allowed = ['browse', 'search', 'next', 'like/like', 'like/dislike', 'like/removelike', 'music/get_queue'];
        if (!allowed.includes(endpoint)) return {status: 0, type: 'endpoint'};
        const context = cfg('INNERTUBE_CONTEXT');
        if (!context?.client) return {status: 0, type: 'context'};
        const url = new URL('/youtubei/v1/' + endpoint, location.origin);
        url.searchParams.set('alt', 'json');
        const key = cfg('INNERTUBE_API_KEY');
        if (key) url.searchParams.set('key', key);
        if (continuation) setContinuation(url, continuation);
        const headers = {'Content-Type': 'application/json', 'X-Origin': location.origin,
            'X-Goog-AuthUser': String(cfg('SESSION_INDEX') ?? 0)};
        const copy = (name, value) => { if (value != null && value !== '') headers[name] = String(value); };
        copy('X-Youtube-Client-Name', cfg('INNERTUBE_CONTEXT_CLIENT_NAME'));
        copy('X-Youtube-Client-Version', cfg('INNERTUBE_CLIENT_VERSION') ?? context.client.clientVersion);
        copy('X-Goog-Visitor-Id', cfg('VISITOR_DATA') ?? context.client.visitorData);
        copy('X-Goog-PageId', cfg('DELEGATED_SESSION_ID'));
        const controller = new AbortController();
        bridge.requests.set(requestID, controller);
        const timer = setTimeout(() => controller.abort(), 7500);
        let status = 0;
        try {
            if (authorization) headers.Authorization = authorization;
            else {
                const cookies = document.cookie.split(';').map(part => part.trim());
                const pair = cookies.find(part => part.startsWith('SAPISID='))
                    ?? cookies.find(part => part.startsWith('__Secure-3PAPISID='));
                const cookie = pair?.slice(pair.indexOf('=') + 1);
                if (cookie) {
                    const time = Math.floor(Date.now() / 1000);
                    const bytes = new TextEncoder().encode(time + ' ' + cookie + ' ' + location.origin);
                    const digest = new Uint8Array(await crypto.subtle.digest('SHA-1', bytes));
                    const hex = Array.from(digest, byte => byte.toString(16).padStart(2, '0')).join('');
                    headers.Authorization = 'SAPISIDHASH ' + time + '_' + hex;
                } else if (!checkedCookieStore && (requiresAccount || session() !== 'signedOut')) {
                    return {status: 0, type: 'cookieStore'};
                } else if (requiresAccount) return {status: 0, type: session() === 'signedIn' ? 'authMissing' : 'session'};
            }
            if (scope() !== expectedScope) return {status: 0, type: 'stale'};
            const response = await fetch(url, {method: 'POST', credentials: 'same-origin', redirect: 'error',
                headers, signal: controller.signal, body: JSON.stringify({...payload, context})});
            status = response.status;
            if (!response.ok) return {status, type: 'http'};
            const limit = 8 * 1024 * 1024;
            if (Number(response.headers.get('content-length')) > limit) return {status, type: 'size'};
            const reader = response.body?.getReader();
            if (!reader) return {status, type: 'json'};
            const decoder = new TextDecoder();
            let length = 0;
            let json = '';
            while (true) {
                const {done, value} = await reader.read();
                if (done) break;
                length += value.byteLength;
                if (length > limit) {
                    controller.abort();
                    return {status, type: 'size'};
                }
                json += decoder.decode(value, {stream: true});
            }
            json += decoder.decode();
            if (scope() !== expectedScope) return {status, type: 'stale'};
            return {status, type: 'ok', json};
        } catch {
            return {status, type: controller.signal.aborted ? 'timeout' : 'network'};
        } finally {
            clearTimeout(timer);
            bridge.requests.delete(requestID);
        }
        """#

    private static let player = document + "\n" + #"""
        const p = document.getElementById('movie_player');
        const v = document.querySelector('video');
        const bar = document.querySelector('ytmusic-player-bar');
        const queue = document.querySelector('ytmusic-player-queue');
        const readQueue = () => {
            try { return queue?.getState?.()?.queue; } catch { return null; }
        };
        const renderer = item => item?.playlistPanelVideoWrapperRenderer?.primaryRenderer?.playlistPanelVideoRenderer
            ?? item?.playlistPanelVideoRenderer
            ?? item?.automixPreviewVideoRenderer?.content?.automixPlaylistVideoRenderer;
        const variants = item => item?.playlistPanelVideoWrapperRenderer?.counterpart?.map(x =>
            x?.counterpartRenderer?.playlistPanelVideoRenderer?.videoId).filter(Boolean) ?? [];
        const videoID = () => p?.getVideoData?.()?.video_id || new URL(location.href).searchParams.get('v') || null;
        const trackTitle = () => bar?.querySelector('.title')?.textContent?.trim()
            || p?.getVideoData?.()?.title || navigator.mediaSession?.metadata?.title;
        const isIdle = (q, id, title) => !!bar && Array.isArray(q?.items) && q.items.length === 0
            && (q.automixItems == null || (Array.isArray(q.automixItems) && q.automixItems.length === 0))
            && !id && !title && !v?.currentSrc && !v?.src && !v?.srcObject && !v?.querySelector?.('source[src]');
        const playing = () => {
            const state = p?.getPlayerState?.();
            if (state === 1 || state === 3) return true;
            if ([0, 2, 5].includes(state)) return false;
            if (v?.currentSrc) return !v.paused && !v.ended;
            const media = navigator.mediaSession?.playbackState;
            return media === 'playing' ? true : media === 'paused' ? false : null;
        };
        const repeat = state => {
            const value = String(state?.repeatMode ?? bar?.getAttribute('repeat-mode') ?? '').toUpperCase();
            if (['NONE', 'OFF', 'REPEAT_MODE_OFF', 'REPEAT_MODE_NONE'].includes(value)) return 'off';
            if (['ALL', 'REPEAT_MODE_ALL'].includes(value)) return 'all';
            if (['ONE', 'REPEAT_MODE_ONE'].includes(value)) return 'one';
            return null;
        };
        const key = item => {
            if (!item) return '';
            const r = renderer(item);
            const nativeID = item.queueItemId ?? r?.queueItemId;
            // Some rows lack an assigned ID. Track the store object to distinguish duplicate videos.
            if (nativeID == null && typeof item === 'object') {
                bridge.queueRows ??= new WeakMap();
                if (!bridge.queueRows.has(item)) {
                    bridge.queueRowSequence = (bridge.queueRowSequence ?? 0) + 1;
                    bridge.queueRows.set(item, bridge.queueRowSequence);
                }
            }
            return JSON.stringify([nativeID ?? null, r?.playlistSetVideoId ?? null, r?.videoId ?? null,
                nativeID == null ? bridge.queueRows?.get(item) ?? null : null]);
        };
        const signature = state => {
            if (!Array.isArray(state?.items)) return null;
            const fingerprint = JSON.stringify([state.playlistId, state.nextQueueItemId, Array.from(state.items, key)]);
            if (bridge.queueFingerprint !== fingerprint || bridge.queueScope !== scope()) {
                bridge.queueFingerprint = fingerprint;
                bridge.queueScope = scope();
                bridge.queueGeneration = (bridge.queueGeneration ?? 0) + 1;
            }
            return String(bridge.queueGeneration);
        };
        const click = selectors => {
            const candidate = bar?.querySelector(selectors);
            const button = candidate?.querySelector('button') ?? candidate;
            if (!button || button.disabled || button.getAttribute('aria-disabled') === 'true' ||
                candidate.getAttribute('aria-disabled') === 'true') return false;
            button.click();
            return true;
        };
        """#

    static let snapshot = player + "\n" + #"""
        if (expectedScope && scope() !== expectedScope) return null;
        const metadata = navigator.mediaSession?.metadata;
        const data = p?.getVideoData?.();
        const q = readQueue();
        const id = videoID();
        const slim = item => {
            const row = renderer(item);
            if (!row) return null;
            return {
                videoId: row.videoId, title: row.title, longBylineText: row.longBylineText,
                shortBylineText: row.shortBylineText, lengthText: row.lengthText, thumbnail: row.thumbnail,
                variants: variants(item), unplayable: !!row.unplayableText || row.unplayable === true || row.isPlayable === false
            };
        };
        const title = trackTitle();
        const artist = metadata?.artist || data?.author || bar?.querySelector('.byline')?.textContent?.trim();
        const position = p?.getCurrentTime?.() ?? v?.currentTime;
        const duration = p?.getDuration?.() || v?.duration;
        const reportedVolume = p?.getVolume?.();
        const volume = Number.isFinite(reportedVolume) ? reportedVolume / 100 : v?.volume;
        const selected = q?.items?.[q.selectedItemIndex];
        const pictures = Array.from(metadata?.artwork ?? []);
        pictures.sort((a, b) => parseInt(b.sizes || '0', 10) - parseInt(a.sizes || '0', 10));
        const artwork = pictures.find(image => image.src?.startsWith('https://'))?.src
            || bar?.querySelector('img.image')?.src;
        const rating = bar?.querySelector('ytmusic-like-button-renderer')?.getAttribute('like-status');
        return JSON.stringify({scope: scope(), session: session(), videoId: id, title, artist, artwork, rating,
            selectedTrack: slim(selected), playing: playing(), position, duration, volume,
            muted: p?.isMuted?.() ?? v?.muted, repeatMode: repeat(q),
            canShuffle: Array.isArray(q?.items) && q.items.length > 1 && !!bar?.querySelector('.shuffle, #shuffle'),
            idle: isIdle(q, id, title),
            sourceIndex: renderer(selected)?.navigationEndpoint?.watchEndpoint?.index,
            setVideoID: renderer(selected)?.playlistSetVideoId,
            playlistID: new URL(location.href).searchParams.get('list') ?? q?.playlistId ?? renderer(selected)?.navigationEndpoint?.watchEndpoint?.playlistId,
            queue: Array.isArray(q?.items) ? {signature: signature(q), selected: q.selectedItemIndex,
                items: q.items.map(slim), entryKeys: Array.from(q.items, key), automix: Array.isArray(q.automixItems) ? q.automixItems.map(slim) : []} : null});
        """#

    static let control = player + "\n" + #"""
        if (scope() !== expectedScope) return 'stale';
        if (command === 'play') {
            if (playing() === args.playing) return 'ok';
            if (args.playing && typeof p?.playVideo === 'function') p.playVideo();
            else if (!args.playing && typeof p?.pauseVideo === 'function') p.pauseVideo();
            else if (v?.currentSrc) {
                if (args.playing) v.play().catch(() => {});
                else v.pause();
            } else if (!click('#play-pause-button, .play-pause-button')) return 'unsupported';
        } else if (command === 'next' || command === 'previous') {
            if (!click(command === 'next' ? '.next-button, #next-button' : '.previous-button, #previous-button')) return 'unsupported';
        } else if (command === 'seek') {
            if (videoID() !== args.videoID) return 'stale';
            if (typeof p?.seekTo === 'function') p.seekTo(args.seconds, true);
            else if (v?.currentSrc) v.currentTime = args.seconds;
            else return 'unsupported';
        } else if (command === 'volume') {
            if (typeof p?.setVolume === 'function') p.setVolume(Math.round(args.volume * 100));
            else if (v) v.volume = args.volume;
            else return 'unsupported';
        } else if (command === 'repeat' || command === 'shuffle') {
            if (!click(command === 'repeat' ? '.repeat, #repeat' : '.shuffle, #shuffle')) return 'unsupported';
        } else if (command === 'navigate') {
            if (args.onlyIfIdle && !isIdle(readQueue(), videoID(), trackTitle())) return 'stale';
            const app = document.querySelector('ytmusic-app');
            if (!app) return 'unsupported';
            app.dispatchEvent(new CustomEvent('yt-navigate', {bubbles: true, composed: true, detail: {endpoint: args.endpoint}}));
        } else if (command === 'jump' || command === 'insert' || command === 'promote') {
            const q = readQueue();
            if (typeof queue?.dispatch !== 'function' || !q) return 'unsupported';
            if (signature(q) !== args.signature || q.selectedItemIndex !== args.selected) return 'stale';
            if (command === 'jump') {
                if (!q.items[args.index]) return 'stale';
                queue.dispatch({type: 'SET_INDEX', payload: args.index});
            } else if (command === 'promote') {
                const toIndex = q.selectedItemIndex + 1;
                if (!Number.isInteger(args.index) || args.index <= toIndex || !q.items[args.index]) return 'stale';
                queue.dispatch({type: 'MOVE_ITEM', payload: {fromIndex: args.index, toIndex}});
            } else {
                if (!Number.isInteger(q.nextQueueItemId) || !q.items[q.selectedItemIndex]) return 'unsupported';
                queue.dispatch({type: 'ADD_ITEMS', payload: {nextQueueItemId: q.nextQueueItemId,
                    index: q.selectedItemIndex + 1, items: JSON.parse(args.itemsJSON), shouldAssignIds: true}});
            }
        } else return 'unsupported';
        return 'ok';
        """#
}
