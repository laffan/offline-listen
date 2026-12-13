// The extension's background script: keeps the listening history the content
// scripts report, and is the one door to the native app extension, which
// reads and writes the Shared Download List's files (a web extension can't
// reach a folder on disk itself).
//
// Everything the popup needs goes through here as a runtime message:
//   { type: "played", track }      — from a content script
//   { type: "getHistory" }         → { history }
//   { type: "clearHistory" }       → { history: [] }
//   { type: "forget", key }        → { history }
//   { type: "native", payload }    → the native handler's reply

const HISTORY_KEY = "history";
const HISTORY_LIMIT = 300;

// Storage writes go one at a time, so two tabs reporting at once can't
// read the same history and each write back a copy missing the other's.
let queue = Promise.resolve();
function serially(work) {
    const run = queue.then(work, work);
    queue = run.catch(() => {});
    return run;
}

async function readHistory() {
    const stored = await browser.storage.local.get(HISTORY_KEY);
    return Array.isArray(stored[HISTORY_KEY]) ? stored[HISTORY_KEY] : [];
}

function recordPlay(track) {
    if (!track || typeof track.key !== "string" || !track.title) {
        return Promise.resolve({ ok: false });
    }
    return serially(async () => {
        const history = await readHistory();
        const now = new Date().toISOString();
        // The same track listed earlier by name alone, before its link was
        // found: it gives way to the entry with the link.
        let earlier = null;
        if (typeof track.replaces === "string" && track.replaces.startsWith("spotify-title:")
            && track.replaces !== track.key) {
            const old = history.findIndex((entry) => entry.key === track.replaces);
            if (old >= 0) earlier = history.splice(old, 1)[0];
        }
        const index = history.findIndex((entry) => entry.key === track.key);
        let entry;
        if (index >= 0) {
            entry = history.splice(index, 1)[0];
            entry.lastPlayed = now;
            entry.plays = (entry.plays || 1) + 1;
            // The page's naming can sharpen as it loads; keep the fuller one.
            if (track.title) entry.title = track.title;
            if (track.artist) entry.artist = track.artist;
            if (track.url) entry.url = track.url;
        } else {
            entry = {
                key: track.key,
                source: track.source,
                url: track.url || null,
                title: track.title,
                artist: track.artist || "",
                firstPlayed: (earlier && earlier.firstPlayed) || now,
                lastPlayed: now,
                plays: (earlier && earlier.plays) || 1
            };
        }
        history.unshift(entry);
        history.length = Math.min(history.length, HISTORY_LIMIT);
        await browser.storage.local.set({ [HISTORY_KEY]: history });
        return { ok: true };
    });
}

function forget(key) {
    return serially(async () => {
        const history = (await readHistory()).filter((entry) => entry.key !== key);
        await browser.storage.local.set({ [HISTORY_KEY]: history });
        return { history };
    });
}

async function callNative(payload) {
    try {
        // Safari ignores the application id and always talks to this
        // extension's own containing app.
        const reply = await browser.runtime.sendNativeMessage("application.id", payload);
        return reply || { ok: false, error: "The Offline Listen app didn't answer." };
    } catch (error) {
        return { ok: false, error: String((error && error.message) || error) };
    }
}

browser.runtime.onMessage.addListener((message) => {
    if (!message || typeof message !== "object") return undefined;
    switch (message.type) {
    case "played":
        return recordPlay(message.track);
    case "getHistory":
        return readHistory().then((history) => ({ history }));
    case "clearHistory":
        return serially(() => browser.storage.local.set({ [HISTORY_KEY]: [] }))
            .then(() => ({ history: [] }));
    case "forget":
        return forget(message.key);
    case "native":
        return callNative(message.payload);
    default:
        return undefined;
    }
});
