// Watches YouTube (www, m. and music.) for what is actually playing and tells
// the background script, which keeps the listening history the popup shows.
//
// A video counts once it has been seen playing — not an ad, not paused — at
// two checks at least MIN_PLAY_MS apart, so skimming past something doesn't
// put it in the history. Checks run off the media element's own timeupdate
// events (which keep firing in a background tab, where Safari slows timers
// down) with a timer as a backstop.
(() => {
    "use strict";

    const MIN_PLAY_MS = 5000;
    const CHECK_EVERY_MS = 2000;
    const isMusic = location.hostname === "music.youtube.com";

    // The video id first seen playing, and when; reset when it changes.
    let candidate = null;
    // The last id sent, so a long video isn't reported on every check.
    let reported = null;
    let lastCheck = 0;

    function videoID() {
        const url = new URL(location.href);
        if (url.pathname === "/watch") {
            const id = url.searchParams.get("v");
            return id && /^[A-Za-z0-9_-]{11}$/.test(id) ? id : null;
        }
        const match = url.pathname.match(/^\/(?:shorts|live)\/([A-Za-z0-9_-]{11})/);
        return match ? match[1] : null;
    }

    function mainVideo() {
        return document.querySelector("#movie_player video, video.html5-main-video")
            || document.querySelector("video");
    }

    function isPlaying(video) {
        return !!video && !video.paused && !video.ended && video.currentTime > 0 && video.readyState > 2;
    }

    function adShowing() {
        const player = document.querySelector("#movie_player, .html5-video-player");
        return !!player && (player.classList.contains("ad-showing")
            || player.classList.contains("ad-interrupting"));
    }

    function text(selector) {
        const element = document.querySelector(selector);
        return element ? element.textContent.replace(/\s+/g, " ").trim() : "";
    }

    function mediaSessionMetadata() {
        try {
            return (navigator.mediaSession && navigator.mediaSession.metadata) || null;
        } catch (error) {
            return null;
        }
    }

    // Title and channel (or artist) of the video `id`, or null while the page
    // still shows the previous one's — YouTube swaps pages without reloading,
    // and the metadata block can lag the address bar.
    function metadata(id) {
        if (isMusic) {
            const session = mediaSessionMetadata();
            const title = text("ytmusic-player-bar .title") || (session && session.title) || "";
            const byline = text("ytmusic-player-bar .byline");
            const artist = (byline ? byline.split("•")[0].trim() : "") || (session && session.artist) || "";
            return { title, artist };
        }
        if (location.pathname === "/watch") {
            const flexy = document.querySelector("ytd-watch-flexy");
            const shownID = flexy && flexy.getAttribute("video-id");
            if (shownID && shownID !== id) return null;
        }
        // The mobile site (m.youtube.com, which the app's own browser gets on
        // an iPhone) has none of the desktop page's elements; the Media
        // Session the player fills in, then the tab title, stand in.
        const session = mediaSessionMetadata();
        const title = text("ytd-watch-metadata #title h1")
            || text("h1.ytd-watch-metadata")
            || text("#title h1")
            || (session && session.title)
            || document.title.replace(/^\(\d+\)\s*/, "").replace(/\s*-\s*YouTube$/, "").trim();
        const artist = text("ytd-watch-metadata ytd-channel-name a")
            || text("#owner #channel-name a")
            || text("ytd-video-owner-renderer #channel-name a")
            || text(".slim-owner-channel-name")
            || (session && session.artist)
            || "";
        return { title, artist };
    }

    function send(track) {
        try {
            browser.runtime.sendMessage({ type: "played", track }).catch(() => {});
        } catch (error) {
            // The extension was reloaded or turned off under this page.
        }
    }

    function check() {
        lastCheck = Date.now();
        const id = videoID();
        if (!id || !isPlaying(mainVideo()) || adShowing()) return;
        const now = Date.now();
        if (!candidate || candidate.id !== id) {
            candidate = { id, since: now };
            return;
        }
        if (now - candidate.since < MIN_PLAY_MS || reported === id) return;
        const meta = metadata(id);
        if (!meta || !meta.title) return;
        reported = id;
        send({
            source: "youtube",
            key: "youtube:" + id,
            url: "https://www.youtube.com/watch?v=" + id,
            title: meta.title,
            artist: meta.artist || ""
        });
    }

    // Media events don't bubble, but they can be caught on the way down.
    document.addEventListener("timeupdate", () => {
        if (Date.now() - lastCheck >= CHECK_EVERY_MS) check();
    }, true);
    document.addEventListener("playing", check, true);
    setInterval(check, CHECK_EVERY_MS);
})();
