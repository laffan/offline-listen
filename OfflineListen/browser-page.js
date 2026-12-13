// The built-in browser's own additions to a page (the iOS app's Search tab;
// not part of the Safari extension). Runs after the extension's content
// scripts, in the app's JavaScript world, where `browser.runtime.sendMessage`
// posts to the app (`WebBrowserModel.pageScript`).
//
//  - offlineListenPageTrack() names the track or video the page is about,
//    for the toolbar's +.
//  - On open.spotify.com, a red Download Song button goes beside the "…"
//    button of every tracklist row and downloads that row's track;
//    offlineListenStates(map) tells the buttons how each link's download
//    stands ({ url: "queued" | "downloading" | "downloaded" | "failed" |
//    "cancelled" }).
//  - On an album's page, a Download Album button goes in the header's row of
//    actions and sends the album with its tracks (from the album's embed
//    page, else the rows on screen); offlineListenAlbumStates(map) tells it
//    how that album stands ({ albumID: { phase, done, total, missed } }).
//
// Spotify's markup isn't documented and changes, so the rows are found by
// their test ids and a /track/ link, and everything else is optional: a row
// with no artist links (an artist's own page) is sent without an artist, and
// the app reads the track's own page for the rest when it downloads.
(() => {
    "use strict";

    const DURATION = /^\d{1,2}(:\d{2}){1,2}$/;

    function clean(value) {
        return (value || "").replace(/\s+/g, " ").trim();
    }

    function unique(values) {
        return Array.from(new Set(values.filter(Boolean)));
    }

    function send(message) {
        try {
            browser.runtime.sendMessage(message);
        } catch (error) {
            // Nothing to tell: the app isn't listening.
        }
    }

    function meta(name) {
        const element = document.querySelector(`meta[property="${name}"], meta[name="${name}"]`);
        return element ? clean(element.getAttribute("content")) : "";
    }

    function spotifyTrackID(href) {
        let decoded = href || "";
        try { decoded = decodeURIComponent(decoded); } catch (error) { /* keep raw */ }
        const match = decoded.match(/\/track\/([A-Za-z0-9]{22})/)
            || decoded.match(/spotify:track:([A-Za-z0-9]{22})/);
        return match ? match[1] : null;
    }

    // MARK: The page's track, for the toolbar's +

    function spotifyPageTrack() {
        const id = spotifyTrackID(location.pathname);
        if (!id) return null;

        // Playing now: the now-playing widget names it best, and knows its
        // length. It's "now-playing-widget-v2" since late 2026, and its links
        // go to the album rather than the track, so it counts as this track
        // when it links here (older versions) or shows the page's title.
        const bar = document.querySelector('[data-testid^="now-playing-widget"]');
        const titleLink = bar && bar.querySelector('[data-testid="context-item-link"], [data-testid="context-item-info-title"]');
        const heading = document.querySelector("main h1") || document.querySelector("h1");
        const playingHere = bar && (Array.from(bar.querySelectorAll("a[href]"))
            .some((link) => spotifyTrackID(link.getAttribute("href")) === id)
            || (titleLink && heading && clean(titleLink.textContent).toLowerCase() === clean(heading.textContent).toLowerCase()));
        if (playingHere) {
            const title = clean(titleLink && titleLink.textContent);
            const artist = unique(Array.from(bar.querySelectorAll('[data-testid="context-item-info-artist"], a[href*="/artist/"]'))
                .map((element) => clean(element.textContent))).join(", ");
            const length = document.querySelector('[data-testid="playback-duration"]');
            const duration = clean(length && length.textContent);
            if (title) return { title, artist, duration: DURATION.test(duration) ? duration : null };
        }

        // The page Spotify serves a phone carries the track in its meta tags.
        if (meta("og:url").includes(id) && meta("og:title")) {
            const seconds = Number(meta("music:duration"));
            return {
                title: meta("og:title"),
                artist: meta("music:musician_description") || meta("og:description").split(" · ")[0] || "",
                duration: seconds > 0 ? seconds : null
            };
        }

        // "Title - song and lyrics by Artist, Artist | Spotify"
        const named = document.title.match(/^(.+?) - (?:song and lyrics by|song by|single by) (.+?) \| Spotify$/i);
        if (named) return { title: clean(named[1]), artist: clean(named[2]), duration: null };

        // The web player's header: the title, and the artists linked under it.
        const artist = unique(Array.from(document.querySelectorAll('[data-testid="creator-link"]'))
            .map((element) => clean(element.textContent))).join(", ");
        return { title: clean(heading && heading.textContent), artist, duration: null };
    }

    function youTubePageTrack() {
        const session = (() => {
            try { return navigator.mediaSession && navigator.mediaSession.metadata; } catch (error) { return null; }
        })();
        const music = location.hostname === "music.youtube.com";
        const title = (music && clean(session && session.title))
            || clean(document.title.replace(/ - YouTube( Music)?$/, ""))
            || clean(session && session.title);
        const owner = document.querySelector("#owner #channel-name a, ytd-video-owner-renderer #channel-name a, .slim-owner-channel-name, ytm-slim-owner-renderer .slim-owner-channel-name");
        const artist = (music && clean(session && session.artist)) || clean(owner && owner.textContent)
            || clean(session && session.artist);
        const video = document.querySelector("video");
        const duration = video && Number.isFinite(video.duration) && video.duration > 0 ? Math.round(video.duration) : null;
        return { title, artist, duration };
    }

    globalThis.offlineListenPageTrack = () => {
        if (location.hostname === "open.spotify.com") return spotifyPageTrack();
        if (/^(www|m|music)\.youtube\.com$/.test(location.hostname)) return youTubePageTrack();
        return null;
    };

    // MARK: Download buttons on Spotify: every tracklist row, and an album

    if (location.hostname !== "open.spotify.com") return;

    const ROW = '[data-testid="tracklist-row"]';
    const BUTTON_CLASS = "offline-listen-add";
    const ALBUM_CLASS = "offline-listen-album";
    // An album tapped with no word back from the app is shown as on its way
    // for this long at most.
    const ALBUM_PENDING_MS = 30000;
    const EMBED_TIMEOUT_MS = 10000;
    const LOOKS = {
        none: { label: "Download Song", hint: "Download with Offline Listen", busy: false },
        queued: { label: "Queued", hint: "Queued in Offline Listen", busy: true },
        downloading: { label: "Downloading…", hint: "Downloading in Offline Listen", busy: true },
        downloaded: { label: "Downloaded", hint: "Downloaded to Offline Listen", busy: true },
        failed: { label: "Retry Download", hint: "Didn't download — tap to try again", busy: false },
        cancelled: { label: "Download Song", hint: "Cancelled — tap to download again", busy: false }
    };

    let states = {};
    // Tapped, and the app hasn't said anything about it yet.
    const pending = new Set();
    // Album id → { phase: "finding" | "downloading" | "downloaded" | "failed"
    // | "cancelled", done, total, missed }, from the app.
    let albumStates = {};
    // Album id → { at, before }: tapped, and the app's word on it hasn't
    // changed since (`before` is what it said then).
    const albumPending = new Map();

    // Filled red pills with words on them, so they can't be taken for
    // Spotify's own round "+" (Add to Liked Songs).
    function addStyle() {
        if (document.getElementById("offline-listen-style")) return;
        const style = document.createElement("style");
        style.id = "offline-listen-style";
        style.textContent = `
            button.${BUTTON_CLASS}, button.${ALBUM_CLASS} {
                display: inline-flex; align-items: center; justify-content: center; flex: none;
                box-sizing: border-box; border: 0; border-radius: 999px;
                background: #e22134; color: #fff;
                font-family: -apple-system, BlinkMacSystemFont, "Helvetica Neue", Helvetica, Arial, sans-serif;
                font-weight: 700; line-height: 1; letter-spacing: 0.01em; white-space: nowrap;
                cursor: pointer; -webkit-tap-highlight-color: transparent;
                transition: background-color 0.1s ease, transform 0.1s ease;
            }
            button.${BUTTON_CLASS} { height: 30px; padding: 0 14px; margin: 0 8px; font-size: 13px; }
            button.${ALBUM_CLASS} { height: 44px; padding: 0 22px; margin: 0 12px; font-size: 15px; }
            button.${BUTTON_CLASS}:hover, button.${ALBUM_CLASS}:hover { background: #f0394b; transform: scale(1.04); }
            button.${BUTTON_CLASS}:active, button.${ALBUM_CLASS}:active { background: #b81a2a; transform: none; }
            button.${BUTTON_CLASS}[data-state="queued"], button.${BUTTON_CLASS}[data-state="downloading"],
            button.${ALBUM_CLASS}[data-state="queued"], button.${ALBUM_CLASS}[data-state="downloading"] {
                background: #8c1622; color: #ffd9dd; cursor: default; transform: none;
            }
            button.${BUTTON_CLASS}[data-state="downloaded"], button.${ALBUM_CLASS}[data-state="downloaded"] {
                background: #3e3e3e; color: #fff; cursor: default; transform: none;
            }
        `;
        (document.head || document.documentElement).appendChild(style);
    }

    function trackFrom(link, row) {
        const id = link && spotifyTrackID(link.getAttribute("href"));
        if (!id) return null;
        const artist = unique(Array.from(row.querySelectorAll('a[href*="/artist/"]'))
            .map((a) => clean(a.textContent))).join(", ");
        let duration = null;
        for (const node of row.querySelectorAll("div, span")) {
            const text = clean(node.textContent);
            if (node.childElementCount === 0 && DURATION.test(text)) {
                duration = text;
                break;
            }
        }
        return {
            source: "spotify",
            url: "https://open.spotify.com/track/" + id,
            title: clean(link.textContent),
            artist,
            duration
        };
    }

    // What a row is showing. Rows are recycled as the list scrolls, so this
    // is read again on every pass rather than remembered.
    function rowTrack(row) {
        const link = row.querySelector('a[data-testid="internal-track-link"]')
            || Array.from(row.querySelectorAll("a[href]")).find((a) => spotifyTrackID(a.getAttribute("href")));
        return trackFrom(link, row);
    }

    function stateOf(url) {
        if (states[url] && LOOKS[states[url]]) return states[url];
        return pending.has(url) ? "queued" : "none";
    }

    function paint(button) {
        const track = button.offlineListenTrack;
        const state = stateOf(track.url);
        if (button.dataset.state === state && button.dataset.url === track.url) return;
        const look = LOOKS[state];
        button.dataset.state = state;
        button.dataset.url = track.url;
        button.disabled = look.busy;
        button.setAttribute("aria-label", `${look.label}: ${track.title}`);
        button.title = look.hint;
        button.textContent = look.label;
    }

    // The row selects on a press and plays on a double tap, and the album's
    // header has handlers of its own; a tap on these must do neither.
    function guard(button) {
        const keep = (event) => event.stopPropagation();
        for (const type of ["pointerdown", "pointerup", "mousedown", "mouseup", "touchstart", "touchend", "dblclick", "keydown", "contextmenu"]) {
            button.addEventListener(type, keep);
        }
    }

    function makeButton() {
        const button = document.createElement("button");
        button.type = "button";
        button.className = BUTTON_CLASS;
        guard(button);
        button.addEventListener("click", (event) => {
            event.preventDefault();
            event.stopPropagation();
            const track = button.offlineListenTrack;
            if (!track || button.disabled) return;
            pending.add(track.url);
            delete states[track.url];
            paint(button);
            send({ type: "add", track });
        });
        return button;
    }

    // MARK: The album on screen

    function albumID() {
        const match = location.pathname.match(/^\/(?:intl-[a-z]{2}(?:[_-][A-Za-z0-9]+)?\/)?album\/([A-Za-z0-9]{22})(?:\/|$)/);
        return match ? match[1] : null;
    }

    function albumLook(id) {
        const waiting = albumPending.get(id);
        if (waiting && Date.now() - waiting.at < ALBUM_PENDING_MS) {
            return { state: "queued", label: "Getting Album…", hint: "Reading the album's songs", busy: true };
        }
        const status = albumStates[id];
        const count = status && status.total > 0 ? ` ${status.done}/${status.total}` : "";
        switch (status && status.phase) {
        case "finding":
            return { state: "queued", label: "Finding Songs" + count, hint: "Matching the album's songs", busy: true };
        case "downloading":
            return { state: "downloading", label: "Downloading" + count, hint: "Downloading the album in Offline Listen", busy: true };
        case "downloaded":
            return status.missed > 0
                ? { state: "failed", label: `Retry ${status.missed} Missing`, hint: `${status.missed} song(s) didn't download — tap to try them again`, busy: false }
                : { state: "downloaded", label: "Album Downloaded", hint: "Downloaded to Offline Listen", busy: true };
        case "failed":
            return { state: "failed", label: "Retry Album", hint: "The album didn't download — tap to try again", busy: false };
        default:
            return { state: "none", label: "Download Album", hint: "Download every song with Offline Listen", busy: false };
        }
    }

    function paintAlbum(button) {
        const id = button.dataset.album;
        const look = albumLook(id);
        if (button.dataset.state === look.state && button.textContent === look.label && button.dataset.painted === id) return;
        button.dataset.state = look.state;
        button.dataset.painted = id;
        button.disabled = look.busy;
        button.title = look.hint;
        button.setAttribute("aria-label", look.label);
        button.textContent = look.label;
    }

    function embedEntity(html) {
        const page = new DOMParser().parseFromString(html, "text/html");
        const script = page.getElementById("__NEXT_DATA__");
        if (!script) return null;
        const data = JSON.parse(script.textContent);
        return (data && data.props && data.props.pageProps && data.props.pageProps.state
            && data.props.pageProps.state.data && data.props.pageProps.state.data.entity) || null;
    }

    // The album's embed page, on the same site: every track's title,
    // artists, length and id, which the page itself only shows as far as
    // it has scrolled.
    async function embedAlbum(id) {
        const controller = typeof AbortController === "function" ? new AbortController() : null;
        const timer = controller ? setTimeout(() => controller.abort(), EMBED_TIMEOUT_MS) : null;
        try {
            const response = await fetch("/embed/album/" + id, { credentials: "omit", signal: controller ? controller.signal : undefined });
            if (!response.ok) return null;
            const entity = embedEntity(await response.text());
            if (!entity) return null;
            const tracks = (Array.isArray(entity.trackList) ? entity.trackList : []).map((track) => {
                const trackID = spotifyTrackID(track && track.uri);
                if (!trackID) return null;
                const length = Number(track.duration);
                return {
                    source: "spotify",
                    url: "https://open.spotify.com/track/" + trackID,
                    title: clean(track.title),
                    artist: clean(track.subtitle),
                    duration: length > 0 ? Math.round(length / 1000) : null
                };
            }).filter(Boolean);
            const images = (entity.coverArt && entity.coverArt.sources) || (entity.visualIdentity && entity.visualIdentity.image) || [];
            const widest = (Array.isArray(images) ? images : [])
                .filter((image) => image && /^https:\/\//.test(image.url || ""))
                .sort((a, b) => (b.width || b.maxWidth || 0) - (a.width || a.maxWidth || 0))[0];
            const artists = Array.isArray(entity.artists) ? entity.artists.map((artist) => clean(artist && artist.name)) : [];
            return {
                title: clean(entity.name || entity.title),
                artist: clean(entity.subtitle) || unique(artists).join(", "),
                image: widest ? widest.url : "",
                tracks
            };
        } catch (error) {
            return null;
        } finally {
            if (timer) clearTimeout(timer);
        }
    }

    function rowTracks() {
        const seen = new Set();
        return Array.from(document.querySelectorAll(ROW)).map(rowTrack).filter((track) => {
            if (!track || seen.has(track.url)) return false;
            seen.add(track.url);
            return true;
        });
    }

    // The album as the page names it, with its tracks from the embed page,
    // or failing that the rows on screen. The app reads the album through
    // Spotify's API instead when it can; this is what it goes on otherwise.
    async function albumFromPage(id) {
        const named = document.title.match(/^(.+?) - (?:Album|Single|EP|Compilation) by (.+?) \| Spotify$/i);
        const heading = document.querySelector("main h1") || document.querySelector("h1");
        const creators = unique(Array.from(document.querySelectorAll('main [data-testid="creator-link"]'))
            .map((link) => clean(link.textContent))).join(", ");
        const embed = await embedAlbum(id);
        const cover = document.querySelector('main img[src*="i.scdn.co/image/"]');
        return {
            id,
            title: clean(heading && heading.textContent) || (embed && embed.title) || (named ? clean(named[1]) : ""),
            artist: creators || (embed && embed.artist) || (named ? clean(named[2]) : ""),
            image: (embed && embed.image) || (cover ? cover.src : ""),
            tracks: embed && embed.tracks.length ? embed.tracks : rowTracks(),
            listedBy: embed && embed.tracks.length ? "embed" : "rows"
        };
    }

    function makeAlbumButton() {
        const button = document.createElement("button");
        button.type = "button";
        button.className = ALBUM_CLASS;
        guard(button);
        button.addEventListener("click", async (event) => {
            event.preventDefault();
            event.stopPropagation();
            const id = button.dataset.album;
            if (!id || button.disabled) return;
            albumPending.set(id, { at: Date.now(), before: JSON.stringify(albumStates[id] || null) });
            paintAlbum(button);
            const album = await albumFromPage(id);
            send({ type: "addAlbum", album });
        });
        return button;
    }

    // Where the button goes: the album header's row of actions (play, save,
    // "…"), else under the album's title.
    function albumSpot() {
        const bar = document.querySelector('main [data-testid="action-bar-row"]')
            || document.querySelector('[data-testid="action-bar-row"]');
        if (bar) return { parent: bar, after: null };
        const heading = document.querySelector("main h1");
        if (heading && heading.parentElement) return { parent: heading.parentElement, after: heading };
        return null;
    }

    function decorateAlbum() {
        const id = albumID();
        let button = document.querySelector(`button.${ALBUM_CLASS}`);
        if (!id) {
            if (button) button.remove();
            return;
        }
        const spot = albumSpot();
        if (!spot) return;
        if (!button) button = makeAlbumButton();
        const placed = button.parentElement === spot.parent
            && (!spot.after || button.previousElementSibling === spot.after);
        if (!placed) {
            if (spot.after) spot.after.insertAdjacentElement("afterend", button);
            else spot.parent.appendChild(button);
        }
        button.dataset.album = id;
        paintAlbum(button);
    }

    function decorate() {
        addStyle();
        for (const row of document.querySelectorAll(ROW)) {
            const track = rowTrack(row);
            let button = row.querySelector(`button.${BUTTON_CLASS}`);
            if (!track) {
                if (button) button.remove();
                continue;
            }
            if (!button) {
                button = makeButton();
                const more = row.querySelector('button[data-testid="more-button"]');
                if (more && more.parentElement) {
                    more.parentElement.insertBefore(button, more);
                } else {
                    (row.lastElementChild || row).appendChild(button);
                }
            }
            button.offlineListenTrack = track;
            paint(button);
        }
        decorateAlbum();
    }

    globalThis.offlineListenAlbumStates = (map) => {
        albumStates = map && typeof map === "object" ? map : {};
        for (const [id, waiting] of albumPending) {
            if (JSON.stringify(albumStates[id] || null) !== waiting.before) albumPending.delete(id);
        }
        decorate();
    };

    globalThis.offlineListenStates = (map) => {
        states = map && typeof map === "object" ? map : {};
        Object.keys(states).forEach((url) => pending.delete(url));
        decorate();
    };

    let scheduled = false;
    function schedule() {
        if (scheduled) return;
        scheduled = true;
        setTimeout(() => {
            scheduled = false;
            decorate();
        }, 150);
    }
    new MutationObserver(schedule).observe(document.documentElement, {
        childList: true,
        subtree: true,
        attributes: true,
        attributeFilter: ["href"]
    });
    setInterval(decorate, 2000);
    decorate();
})();
