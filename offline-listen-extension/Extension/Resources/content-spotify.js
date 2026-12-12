// Watches the Spotify web player for the track that is playing and tells the
// background script, which keeps the listening history the popup shows.
//
// Spotify's markup isn't documented and changes, so everything here is read
// several ways and the first that answers wins:
//
//  - playing: the Media Session's playback state, else the play/pause
//    button's label ("Pause" — or "Pausar", "Pausieren", … — while playing);
//  - the track's id: any link in the now-playing bar that names a track,
//    either a /track/<id> path or a spotify:track:<id> in its query (the
//    title link opens the album with the track highlighted);
//  - title and artist: the now-playing bar's own links, else the Media
//    Session's metadata, else the text of the link the id came from;
//  - length: the playback bar's duration ("2:43"), when it shows one.
//
// A track whose id can't be found is still recorded, without a link, so the
// popup can say so rather than the track silently never appearing.
(() => {
    "use strict";

    const MIN_PLAY_MS = 5000;
    const CHECK_EVERY_MS = 2000;

    let candidate = null;
    let reported = null;

    function nowPlayingBar() {
        return document.querySelector('[data-testid="now-playing-widget"]')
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

    // The first link in the bar that names a track, and that track's id.
    function trackLink(bar) {
        if (!bar) return null;
        for (const link of bar.querySelectorAll("a[href]")) {
            const href = link.getAttribute("href") || "";
            let decoded = href;
            try { decoded = decodeURIComponent(href); } catch (error) { /* keep raw */ }
            const match = decoded.match(/\/track\/([A-Za-z0-9]{22})/)
                || decoded.match(/spotify:track:([A-Za-z0-9]{22})/);
            if (match) return { id: match[1], element: link };
        }
        return null;
    }

    function clean(value) {
        return (value || "").replace(/\s+/g, " ").trim();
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
        if (!title && link) title = clean(link.element.textContent);
        if (!artist && meta) artist = clean(meta.artist);
        const length = document.querySelector('[data-testid="playback-duration"]');
        const duration = clean(length && length.textContent);
        return { title, artist, duration: /^\d{1,2}(:\d{2}){1,2}$/.test(duration) ? duration : null };
    }

    function send(track) {
        try {
            browser.runtime.sendMessage({ type: "played", track }).catch(() => {});
        } catch (error) {
            // The extension was reloaded or turned off under this page.
        }
    }

    function check() {
        if (!isPlaying()) return;
        const bar = nowPlayingBar();
        const link = trackLink(bar);
        const id = link ? link.id : null;
        const { title, artist, duration } = details(bar, link);
        if (!title) return;
        const key = id ? "spotify:" + id : "spotify-title:" + (title + "|" + artist).toLowerCase();
        const now = Date.now();
        if (!candidate || candidate.key !== key) {
            candidate = { key, since: now };
            return;
        }
        if (now - candidate.since < MIN_PLAY_MS || reported === key) return;
        reported = key;
        send({
            source: "spotify",
            key,
            url: id ? "https://open.spotify.com/track/" + id : null,
            title,
            artist,
            duration
        });
    }

    setInterval(check, CHECK_EVERY_MS);
    document.addEventListener("visibilitychange", check);
})();
