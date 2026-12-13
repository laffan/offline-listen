// Zooms a page out on an iPhone by rewriting its viewport, for the built-in
// browser. A desktop site asked for on a phone often still says
// "width=device-width, initial-scale=1" (Spotify's web player does), so its
// desktop layout is squeezed into the phone's 390 points and shown at full
// size. Rewritten as "width=device-width, initial-scale=0.5", WebKit lays the
// page out twice the screen's width (it widens the layout until the page
// fits at that scale) and shows it at half size: twice as much of the page
// fits, as Safari's own page zoom gives. WKWebView's pageZoom property would
// be the obvious way, but on an iPhone it hasn't behaved (WebKit bug 213603).
//
// Only a viewport that follows the device's width is rewritten: a page with
// no viewport of its own, or a fixed width, is already laid out wide and
// shown to fit. Whatever the page said is kept on the tag and put back at
// 100%.
//
// Runs at document start in the app's own JavaScript world. The app puts the
// zoom per site in globalThis.offlineListenZoomConfig ahead of this —
// { fallback: 1, sites: { "spotify.com": 0.5 } } — and calls
// globalThis.offlineListenZoom(z) to change the page on screen.
(() => {
    "use strict";

    const ORIGINAL = "data-offline-listen-original";
    const WROTE = "data-offline-listen-wrote";
    const config = globalThis.offlineListenZoomConfig || { fallback: 1, sites: {} };

    function valid(value) {
        const number = Number(value);
        return number >= 0.25 && number <= 1 ? number : 1;
    }

    // The longest site the host is, or is under.
    function zoomFor(host) {
        let best = "";
        for (const site of Object.keys(config.sites || {})) {
            if ((host === site || host.endsWith("." + site)) && site.length > best.length) best = site;
        }
        return valid(best ? config.sites[best] : config.fallback);
    }

    let zoom = zoomFor(location.hostname.toLowerCase());

    function settings(content) {
        const found = {};
        for (const part of String(content || "").split(/[,;]/)) {
            const [key, value] = part.split("=").map((side) => (side || "").trim().toLowerCase());
            if (key) found[key] = value || "";
        }
        return found;
    }

    // Laid out to the device's width: an explicit device-width, or no width
    // with a scale given.
    function followsDevice(content) {
        const found = settings(content);
        return found.width === "device-width" || (!("width" in found) && "initial-scale" in found);
    }

    function wanted() {
        const scale = String(Math.round(zoom * 100) / 100);
        return "width=device-width, initial-scale=" + scale + ", minimum-scale=" + scale;
    }

    function viewports() {
        return Array.from(document.querySelectorAll("meta[name]"))
            .filter((meta) => (meta.getAttribute("name") || "").toLowerCase() === "viewport");
    }

    // Each tag remembers what the page said (ORIGINAL) and what was written
    // over it (WROTE): content that still matches WROTE is this script's, and
    // anything else is the page's own, newly set.
    function apply() {
        for (const meta of viewports()) {
            const content = meta.getAttribute("content") || "";
            const ours = meta.hasAttribute(WROTE) && meta.getAttribute(WROTE) === content;
            const original = ours ? (meta.getAttribute(ORIGINAL) || "") : content;
            if (zoom === 1 || !followsDevice(original)) {
                if (ours) meta.setAttribute("content", original);
                meta.removeAttribute(ORIGINAL);
                meta.removeAttribute(WROTE);
                continue;
            }
            const target = wanted();
            if (ours && content === target) continue;
            meta.setAttribute(ORIGINAL, original);
            meta.setAttribute(WROTE, target);
            meta.setAttribute("content", target);
        }
    }

    let queued = false;
    const observer = new MutationObserver(() => {
        if (queued) return;
        queued = true;
        Promise.resolve().then(() => { queued = false; apply(); });
    });
    observer.observe(document, { childList: true, subtree: true, attributes: true, attributeFilter: ["content", "name"] });
    apply();

    globalThis.offlineListenZoom = (value) => {
        zoom = valid(value);
        apply();
        return zoom;
    };
})();
