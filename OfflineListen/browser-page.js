// The built-in browser's own additions to a page (the iOS app's Search tab;
// not part of the Safari extension). Runs after the extension's content
// scripts, in the app's JavaScript world, where `browser.runtime.sendMessage`
// posts to the app (`WebBrowserModel.pageScript`).
//
//  - offlineListenPageTrack() names the track or video the page is about,
//    for the toolbar's +.
//  - On open.spotify.com, a + goes beside the "…" button of every tracklist
//    row and downloads that row's track; offlineListenStates(map) tells the
//    buttons how each link's download stands ({ url: "queued" | "downloading"
//    | "downloaded" | "failed" | "cancelled" }).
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

    // MARK: A + beside every Spotify tracklist row

    if (location.hostname !== "open.spotify.com") return;

    const ROW = '[data-testid="tracklist-row"]';
    const BUTTON_CLASS = "offline-listen-add";
    const SVG = "http://www.w3.org/2000/svg";
    // Drawn with DOM calls rather than markup: the page's content policy
    // can refuse innerHTML.
    const ICONS = {
        add: [["circle", { cx: 8, cy: 8, r: 6.6, fill: "none", stroke: "currentColor", "stroke-width": 1.4 }],
              ["path", { d: "M8 4.8v6.4M4.8 8h6.4", fill: "none", stroke: "currentColor", "stroke-width": 1.6, "stroke-linecap": "round" }]],
        coming: [["circle", { cx: 8, cy: 8, r: 6.6, fill: "none", stroke: "currentColor", "stroke-width": 1.4 }],
                 ["path", { d: "M8 4.6v6M5.4 8.4 8 11l2.6-2.6", fill: "none", stroke: "currentColor", "stroke-width": 1.5, "stroke-linecap": "round", "stroke-linejoin": "round" }]],
        done: [["circle", { cx: 8, cy: 8, r: 7.3, fill: "currentColor" }],
               ["path", { d: "M4.9 8.3 7 10.4l4.1-4.3", fill: "none", stroke: "#000", "stroke-width": 1.6, "stroke-linecap": "round", "stroke-linejoin": "round" }]],
        failed: [["circle", { cx: 8, cy: 8, r: 6.6, fill: "none", stroke: "currentColor", "stroke-width": 1.4 }],
                 ["path", { d: "M8 4.6v4.2M8 11.2v.2", fill: "none", stroke: "currentColor", "stroke-width": 1.7, "stroke-linecap": "round" }]]
    };
    const LOOKS = {
        none: { icon: "add", label: "Download with Offline Listen", busy: false },
        queued: { icon: "coming", label: "Queued in Offline Listen", busy: true },
        downloading: { icon: "coming", label: "Downloading in Offline Listen", busy: true },
        downloaded: { icon: "done", label: "Downloaded to Offline Listen", busy: true },
        failed: { icon: "failed", label: "Didn't download — tap to try again", busy: false },
        cancelled: { icon: "add", label: "Cancelled — tap to download again", busy: false }
    };

    let states = {};
    // Tapped, and the app hasn't said anything about it yet.
    const pending = new Set();

    function icon(name) {
        const svg = document.createElementNS(SVG, "svg");
        svg.setAttribute("viewBox", "0 0 16 16");
        svg.setAttribute("aria-hidden", "true");
        for (const [tag, attributes] of ICONS[name]) {
            const shape = document.createElementNS(SVG, tag);
            for (const [key, value] of Object.entries(attributes)) shape.setAttribute(key, String(value));
            svg.appendChild(shape);
        }
        return svg;
    }

    function addStyle() {
        if (document.getElementById("offline-listen-style")) return;
        const style = document.createElement("style");
        style.id = "offline-listen-style";
        style.textContent = `
            button.${BUTTON_CLASS} {
                display: inline-flex; align-items: center; justify-content: center; flex: none;
                width: 32px; height: 32px; margin: 0 2px; padding: 0;
                border: 0; border-radius: 50%; background: transparent;
                color: #b3b3b3; cursor: pointer; -webkit-tap-highlight-color: transparent;
            }
            button.${BUTTON_CLASS}:hover { color: #fff; }
            button.${BUTTON_CLASS} svg { width: 18px; height: 18px; }
            button.${BUTTON_CLASS}[data-state="queued"],
            button.${BUTTON_CLASS}[data-state="downloading"],
            button.${BUTTON_CLASS}[data-state="downloaded"] { color: #1ed760; cursor: default; }
            button.${BUTTON_CLASS}[data-state="failed"] { color: #f15e6c; }
        `;
        (document.head || document.documentElement).appendChild(style);
    }

    // What a row is showing. Rows are recycled as the list scrolls, so this
    // is read again on every pass rather than remembered.
    function rowTrack(row) {
        const link = row.querySelector('a[data-testid="internal-track-link"]')
            || Array.from(row.querySelectorAll("a[href]")).find((a) => spotifyTrackID(a.getAttribute("href")));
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
        button.title = look.label;
        button.replaceChildren(icon(look.icon));
    }

    function makeButton() {
        const button = document.createElement("button");
        button.type = "button";
        button.className = BUTTON_CLASS;
        // The row selects on a press and plays on a double tap; a tap here
        // must do neither.
        const keep = (event) => event.stopPropagation();
        for (const type of ["pointerdown", "pointerup", "mousedown", "mouseup", "touchstart", "touchend", "dblclick", "keydown", "contextmenu"]) {
            button.addEventListener(type, keep);
        }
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
    }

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
