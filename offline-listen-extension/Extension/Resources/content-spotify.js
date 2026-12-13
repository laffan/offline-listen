// Watches the Spotify web player for the track that is playing and tells the
// background script, which keeps the listening history the popup shows.
//
// Spotify's markup isn't documented and changes, so everything here is read
// several ways and the first that answers wins:
//
//  - playing: the Media Session's playback state, else the play/pause
//    button's label ("Pause" — or "Pausar", "Pausieren", … — while playing);
//  - the now-playing widget: [data-testid^="now-playing-widget"], which
//    matches the "now-playing-widget-v2" Spotify renamed it to in late 2026
//    as well as the old name;
//  - title and artist: the widget's own links, else the Media Session's
//    metadata;
//  - length: the playback bar's duration ("2:43"), when it shows one;
//  - the track's id, which the desktop web player no longer puts in the
//    widget (its title links to the album, its artists to their pages):
//      1. a link in the widget that names a track, a /track/<id> path or a
//         spotify:track:<id> in its query, which older versions had;
//      2. the row with that title and artist in a tracklist on the page
//         (an album, playlist or the queue), whose title links to the track;
//      3. the album (or playlist) the widget links to: its embed page, which
//         is on the same site, lists every track's title, length and id.
//
// A track whose id can't be found is still recorded, without a link, so the
// popup can say so rather than the track silently never appearing — and what
// was tried goes out as a "debug" message: the app writes it to its Log tab,
// and Safari's Web Inspector shows it in the page's console.
(() => {
    "use strict";

    const MIN_PLAY_MS = 5000;
    const CHECK_EVERY_MS = 2000;
    const LOOKUP_TIMEOUT_MS = 8000;
    // A track no source could name is looked up again after this long while
    // it plays on: its album page may have been opened meanwhile.
    const RETRY_AFTER_MS = 45000;
    const LOOKUPS_KEPT = 300;
    const DURATION = /^\d{1,2}(:\d{2}){1,2}$/;

    let candidate = null;
    let reported = null;
    // "title|artist" → { id, via } once a lookup answers, { id: null, notes,
    // at } once every source has been tried, or { pending: true } between.
    const lookups = new Map();
    // "album:<id>" → Promise of that embed's track list (or an error note).
    const embeds = new Map();

    function nowPlayingWidget() {
        return document.querySelector('[data-testid^="now-playing-widget"]');
    }

    function nowPlayingBar() {
        return nowPlayingWidget()
            || document.querySelector('[data-testid="now-playing-bar"]')
            || document.querySelector("footer");
    }

    function mediaSession() {
        try {
            return navigator.mediaSession || null;
        } catch (error) {
            return null;
        }
    }

    function isPlaying() {
        const session = mediaSession();
        if (session && session.playbackState === "playing") return true;
        if (session && session.playbackState === "paused") return false;
        const button = document.querySelector('[data-testid="control-button-playpause"]');
        if (!button) return false;
        return /paus/i.test(button.getAttribute("aria-label") || "");
    }

    function decoded(href) {
        try { return decodeURIComponent(href || ""); } catch (error) { return href || ""; }
    }

    function trackID(href) {
        const text = decoded(href);
        const match = text.match(/\/track\/([A-Za-z0-9]{22})(?![A-Za-z0-9])/)
            || text.match(/spotify:track:([A-Za-z0-9]{22})(?![A-Za-z0-9])/);
        return match ? match[1] : null;
    }

    // Links that may name the playing track. Only the widget's own links, and
    // with no widget only the title's: a wider net (the whole footer) can
    // catch some other track's link and download the wrong thing.
    function nameLinks(bar) {
        if (!bar) return [];
        if (bar.matches('[data-testid^="now-playing-widget"]')) {
            return Array.from(bar.querySelectorAll("a[href]"));
        }
        return Array.from(bar.querySelectorAll(
            '[data-testid="context-item-info-title"] a[href], a[data-testid="context-item-link"][href]'));
    }

    function clean(value) {
        return (value || "").replace(/\s+/g, " ").trim();
    }

    // Titles compared loosely: case, spacing, curly quotes and Unicode forms
    // aside, and as a second try with only letters and digits.
    function fold(value) {
        return clean(String(value || "").normalize("NFKC")).toLowerCase().replace(/[‘’‛′]/g, "'");
    }

    function bare(value) {
        return fold(value).replace(/[^\p{L}\p{N}]+/gu, "");
    }

    function seconds(text) {
        if (!DURATION.test(text || "")) return null;
        return text.split(":").reduce((total, part) => total * 60 + Number(part), 0);
    }

    function details(bar, link) {
        const session = mediaSession();
        const meta = session && session.metadata;
        let title = "";
        let artist = "";
        if (bar) {
            const titleLink = bar.querySelector('[data-testid="context-item-link"], [data-testid="context-item-info-title"]');
            title = clean(titleLink && titleLink.textContent);
            const artists = Array.from(bar.querySelectorAll('[data-testid="context-item-info-artist"], a[href^="/artist/"]'))
                .map((element) => clean(element.textContent))
                .filter(Boolean);
            artist = Array.from(new Set(artists)).join(", ");
        }
        if (!title && meta) title = clean(meta.title);
        if (!title && link) title = link.text;
        if (!artist && meta) artist = clean(meta.artist);
        const length = document.querySelector('[data-testid="playback-duration"]');
        const duration = clean(length && length.textContent);
        return { title, artist, duration: DURATION.test(duration) ? duration : null };
    }

    function send(message) {
        try {
            browser.runtime.sendMessage(message).catch(() => {});
        } catch (error) {
            // The extension was reloaded or turned off under this page.
        }
    }

    function debug(text) {
        try { console.debug("[Offline Listen] " + text); } catch (error) { /* no console */ }
        send({ type: "debug", message: "Spotify page: " + text });
    }

    // 1. A link in the widget that names a track, and its text.
    function fromWidget(bar) {
        for (const link of nameLinks(bar)) {
            const id = trackID(link.getAttribute("href"));
            if (id) return { id, text: clean(link.textContent) };
        }
        return null;
    }

    // 2. A tracklist row with this title, and these artists where the row
    // shows any. Two different ids for the same name answer nothing.
    function fromTracklist(title, artist) {
        const wanted = bare(title);
        const artists = artist.split(",").map(bare).filter(Boolean);
        const ids = new Set();
        let rows = 0;
        for (const row of document.querySelectorAll('[data-testid="tracklist-row"]')) {
            rows += 1;
            const link = row.querySelector('a[data-testid="internal-track-link"]')
                || Array.from(row.querySelectorAll("a[href]")).find((a) => trackID(a.getAttribute("href")));
            const id = link && trackID(link.getAttribute("href"));
            if (!id || bare(link.textContent) !== wanted) continue;
            const shown = Array.from(row.querySelectorAll('a[href*="/artist/"]')).map((a) => bare(a.textContent)).filter(Boolean);
            if (shown.length && artists.length && !shown.some((name) => artists.includes(name))) continue;
            ids.add(id);
        }
        return { id: ids.size === 1 ? Array.from(ids)[0] : null, rows, matches: ids.size };
    }

    // 3. The albums and playlists the widget links to, album first.
    function contexts(bar) {
        const found = [];
        for (const link of nameLinks(bar)) {
            const match = decoded(link.getAttribute("href")).match(/\/(album|playlist)\/([A-Za-z0-9]{22})(?![A-Za-z0-9])/);
            if (!match) continue;
            const key = match[1] + ":" + match[2];
            if (!found.some((item) => item.key === key)) found.push({ key, type: match[1], id: match[2] });
        }
        return found.sort((a, b) => (a.type === "album" ? 0 : 1) - (b.type === "album" ? 0 : 1));
    }

    function embedTracks(context) {
        if (embeds.has(context.key)) return embeds.get(context.key);
        const controller = typeof AbortController === "function" ? new AbortController() : null;
        const timer = controller ? setTimeout(() => controller.abort(), LOOKUP_TIMEOUT_MS) : null;
        const path = "/embed/" + context.type + "/" + context.id;
        const promise = fetch(path, { credentials: "omit", signal: controller ? controller.signal : undefined })
            .then((response) => {
                if (!response.ok) throw new Error(path + " answered HTTP " + response.status);
                return response.text();
            })
            .then((html) => {
                const page = new DOMParser().parseFromString(html, "text/html");
                const script = page.getElementById("__NEXT_DATA__");
                if (!script) throw new Error(path + " has no __NEXT_DATA__ (" + html.length + " bytes)");
                const data = JSON.parse(script.textContent);
                const entity = data && data.props && data.props.pageProps && data.props.pageProps.state
                    && data.props.pageProps.state.data && data.props.pageProps.state.data.entity;
                const list = entity && Array.isArray(entity.trackList) ? entity.trackList : null;
                if (!list) throw new Error(path + " lists no tracks");
                return {
                    tracks: list.map((track) => ({
                        id: trackID(track && track.uri),
                        title: clean(track && track.title),
                        seconds: track && Number(track.duration) > 0 ? Number(track.duration) / 1000 : null
                    })).filter((track) => track.id && track.title)
                };
            })
            .catch((error) => {
                // A failure isn't kept: the next track from this album asks again.
                embeds.delete(context.key);
                return { error: String((error && error.message) || error) };
            })
            .finally(() => { if (timer) clearTimeout(timer); });
        embeds.set(context.key, promise);
        return promise;
    }

    function pick(tracks, title, duration) {
        const length = seconds(duration);
        const closest = (list) => {
            if (list.length <= 1 || length == null) return list.length === 1 ? list[0] : null;
            const sorted = list.slice().sort((a, b) => Math.abs((a.seconds || 0) - length) - Math.abs((b.seconds || 0) - length));
            return sorted[0];
        };
        const exact = tracks.filter((track) => fold(track.title) === fold(title));
        if (exact.length) return closest(exact);
        const loose = tracks.filter((track) => bare(track.title) === bare(title));
        return closest(loose);
    }

    async function fromEmbeds(bar, title, duration, notes) {
        const found = contexts(bar);
        if (!found.length) notes.push("the widget links to no album or playlist");
        for (const context of found) {
            const answer = await embedTracks(context);
            if (answer.error) {
                notes.push(answer.error);
                continue;
            }
            const hit = pick(answer.tracks, title, duration);
            if (hit) return { id: hit.id, via: context.type + " embed" };
            notes.push("/embed/" + context.type + "/" + context.id + " lists " + answer.tracks.length
                + " tracks, none titled \"" + title + "\"");
        }
        return null;
    }

    function outline(bar) {
        if (!bar) return "no now-playing widget, bar or footer";
        const name = bar.getAttribute("data-testid") || bar.tagName.toLowerCase();
        const links = Array.from(bar.querySelectorAll("a[href]")).slice(0, 12).map((link) => {
            const testid = link.getAttribute("data-testid");
            return (testid ? testid + " " : "") + link.getAttribute("href");
        });
        return name + " — links: " + (links.length ? links.join(", ") : "none");
    }

    // Starts the slower lookups for a track whose id the widget doesn't name.
    function lookUp(nameKey, bar, title, artist, duration) {
        const known = lookups.get(nameKey);
        if (known && !(known.id === null && Date.now() - known.at > RETRY_AFTER_MS)) return;
        lookups.delete(nameKey);
        while (lookups.size >= LOOKUPS_KEPT) lookups.delete(lookups.keys().next().value);
        lookups.set(nameKey, { pending: true });
        const notes = [];
        const rows = fromTracklist(title, artist);
        if (rows.id) {
            lookups.set(nameKey, { id: rows.id, via: "tracklist row" });
            return;
        }
        notes.push(rows.rows ? rows.rows + " tracklist rows, " + rows.matches + " matching ids" : "no tracklist on the page");
        const deadline = new Promise((resolve) => setTimeout(() => resolve(null), LOOKUP_TIMEOUT_MS + 500));
        Promise.race([fromEmbeds(bar, title, duration, notes), deadline])
            .then((answer) => {
                if (answer) {
                    lookups.set(nameKey, answer);
                } else {
                    lookups.set(nameKey, { id: null, at: Date.now(), outline: outline(bar),
                        notes: notes.length ? notes : ["the album lookup timed out"] });
                }
            })
            .catch((error) => {
                notes.push(String((error && error.message) || error));
                lookups.set(nameKey, { id: null, at: Date.now(), notes, outline: outline(bar) });
            });
    }

    function check() {
        if (!isPlaying()) return;
        const bar = nowPlayingBar();
        const link = fromWidget(bar);
        const { title, artist, duration } = details(bar, link);
        if (!title) return;
        const nameKey = (title + "|" + artist).toLowerCase();
        let id = link ? link.id : null;
        let via = id ? "widget link" : null;
        let lookup = null;
        if (!id) {
            lookUp(nameKey, bar, title, artist, duration);
            lookup = lookups.get(nameKey);
            if (lookup && lookup.id) {
                id = lookup.id;
                via = lookup.via;
            }
        }
        const now = Date.now();
        if (!candidate || candidate.nameKey !== nameKey) {
            candidate = { nameKey, since: now };
            return;
        }
        // Wait for the lookup rather than record the track twice, once
        // without a link and again with one.
        if (now - candidate.since < MIN_PLAY_MS || (lookup && lookup.pending)) return;
        const nameOnly = "spotify-title:" + nameKey;
        const key = id ? "spotify:" + id : nameOnly;
        if (reported === key) return;
        reported = key;
        if (id) {
            debug("\"" + title + "\" → track " + id + " (from the " + via + ").");
        } else if (lookup) {
            debug("no track id for \"" + title + "\" by " + (artist || "unknown") + ". Tried: "
                + lookup.notes.join("; ") + ". Widget: " + lookup.outline + ".");
        }
        send({
            type: "played",
            track: {
                source: "spotify",
                key,
                url: id ? "https://open.spotify.com/track/" + id : null,
                title,
                artist,
                duration,
                // A first report without a link, now superseded: the
                // history keeps one entry for the track, with the link.
                replaces: id ? nameOnly : null
            }
        });
    }

    setInterval(check, CHECK_EVERY_MS);
    document.addEventListener("visibilitychange", check);
})();
