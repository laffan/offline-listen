// The toolbar popup: what you've listened to, each with a + that puts it on
// the Shared Download List, and the list itself with what Offline Listen has
// done with each item (read from the status file the app writes). A row's
// title goes back to its page: a click in the current tab, a ⌘-click (or a
// middle click) in a new one.

const SOURCES_MODES = {
    spotify: ["audio"],
    youtube: ["audio", "video"]
};

const STATUS = {
    waiting: { label: "On the list", icon: "clock", tone: "waiting", detail: "Waiting for Offline Listen" },
    queued: { label: "Queued", icon: "clock", tone: "queued", detail: "Queued in Offline Listen" },
    downloading: { label: "Downloading", icon: "arrow", tone: "downloading", detail: "Downloading in Offline Listen" },
    downloaded: { label: "Downloaded", icon: "check", tone: "done", detail: "Downloaded" },
    failed: { label: "Failed", icon: "alert", tone: "failed", detail: "Download failed" },
    cancelled: { label: "Cancelled", icon: "stop", tone: "cancelled", detail: "Cancelled in Offline Listen" }
};

// Static markup only — page text never goes through innerHTML.
const ICONS = {
    plus: '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><path d="M8 3v10M3 8h10"/></svg>',
    audio: '<svg viewBox="0 0 16 16" fill="currentColor"><path d="M6 2.5v7.55A2.5 2.5 0 1 0 7.5 12.3V5.6l5-1.2v4.65A2.5 2.5 0 1 0 14 11.3V1.5z"/></svg>',
    video: '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4"><rect x="1.5" y="3" width="13" height="10" rx="1.5"/><path d="M4.5 3v10M11.5 3v10M1.5 6h3M1.5 10h3M11.5 6h3M11.5 10h3"/></svg>',
    clock: '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6"><circle cx="8" cy="8" r="6.2"/><path d="M8 4.5V8l2.4 1.6" stroke-linecap="round"/></svg>',
    arrow: '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M8 2.5v9M4 8l4 4 4-4M3 14h10"/></svg>',
    check: '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M3 8.5l3.2 3.2L13 4.8"/></svg>',
    alert: '<svg viewBox="0 0 16 16" fill="currentColor"><path d="M8 1.2 15.2 14H.8zm-.75 4.3v4.2h1.5V5.5zm0 5.6v1.5h1.5v-1.5z"/></svg>',
    stop: '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6"><circle cx="8" cy="8" r="6.2"/><rect x="5.6" y="5.6" width="4.8" height="4.8" rx=".6" fill="currentColor" stroke="none"/></svg>',
    close: '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round"><path d="M4 4l8 8M12 4l-8 8"/></svg>',
    spotify: '<svg viewBox="0 0 18 18"><circle cx="9" cy="9" r="9" fill="#1ed760"/><path d="M4.6 6.6c3-.9 6.4-.6 9 .9M5.1 9.2c2.4-.7 5.1-.4 7.2.8M5.6 11.6c1.9-.5 3.9-.3 5.5.6" stroke="#000" stroke-width="1.3" stroke-linecap="round" fill="none"/></svg>',
    youtube: '<svg viewBox="0 0 18 18"><rect x="0.5" y="3" width="17" height="12" rx="3.5" fill="#ff0033"/><path d="M7.3 6.3v5.4L11.9 9z" fill="#fff"/></svg>'
};

const state = {
    tab: "listened",
    history: [],
    native: null,     // the handler's last "read" reply
    busy: false,
    chooserKey: null  // the history row whose audio/video chooser is open
};

function icon(name, className) {
    const template = document.createElement("template");
    template.innerHTML = ICONS[name];
    const svg = template.content.firstChild;
    if (className) svg.setAttribute("class", className);
    svg.setAttribute("aria-hidden", "true");
    return svg;
}

function element(tag, className, text) {
    const node = document.createElement(tag);
    if (className) node.className = className;
    if (text !== undefined) node.textContent = text;
    return node;
}

function send(message) {
    return browser.runtime.sendMessage(message);
}

function native(payload) {
    return send({ type: "native", payload });
}

function relativeTime(iso) {
    const then = Date.parse(iso);
    if (Number.isNaN(then)) return "";
    const minutes = Math.round((Date.now() - then) / 60000);
    if (minutes < 1) return "just now";
    if (minutes < 60) return `${minutes} min ago`;
    const hours = Math.round(minutes / 60);
    if (hours < 24) return `${hours} h ago`;
    const days = Math.round(hours / 24);
    if (days === 1) return "yesterday";
    if (days < 7) return `${days} days ago`;
    return new Date(then).toLocaleDateString();
}

// MARK: Shared list state

function listItems() {
    return (state.native && Array.isArray(state.native.items)) ? state.native.items : [];
}

function statusOf(item) {
    const statuses = (state.native && state.native.statuses) || {};
    const entry = statuses[item.id];
    const key = entry && STATUS[entry.state] ? entry.state : "waiting";
    return { key, entry: entry || null, ...STATUS[key] };
}

function itemsFor(url) {
    if (!url) return [];
    return listItems().filter((item) => item.url === url);
}

function canSave() {
    return !!(state.native && state.native.ok && state.native.configured);
}

// MARK: Actions

async function refresh() {
    const reply = await native({ action: "read" });
    state.native = reply;
    render();
}

async function add(entry, mode) {
    if (state.busy) return;
    state.busy = true;
    state.chooserKey = null;
    render();
    const reply = await native({
        action: "add",
        item: {
            url: entry.url,
            mode,
            source: entry.source,
            title: entry.title,
            artist: entry.artist || ""
        }
    });
    state.busy = false;
    state.native = reply;
    render();
}

async function remove(item) {
    if (state.busy) return;
    state.busy = true;
    render();
    state.native = await native({ action: "remove", id: item.id });
    state.busy = false;
    render();
}

async function openApp() {
    await native({ action: "openApp" });
    window.close();
}

// Takes the current tab to a track's page, or opens the page in a new tab.
// A new tab opens behind, as a ⌘-click on a link does in Safari (⇧ brings
// it to the front), and the popup stays open for the next one. Neither call
// needs the "tabs" permission: that only guards reading a tab's address.
async function openPage(url, inNewTab, toFront) {
    try {
        if (inNewTab) {
            await browser.tabs.create({ url, active: toFront });
            return;
        }
        const [tab] = await browser.tabs.query({ active: true, currentWindow: true });
        if (tab && tab.id !== undefined) {
            await browser.tabs.update(tab.id, { url });
        } else {
            await browser.tabs.create({ url });
        }
        window.close();
    } catch (error) {
        window.open(url, "_blank");
    }
}

// MARK: Rendering

function renderFolder() {
    const box = document.getElementById("folder");
    box.className = "folder";
    box.replaceChildren();
    const reply = state.native;
    if (!reply) {
        box.textContent = "Reading the shared list…";
        return;
    }
    if (!reply.configured) {
        box.classList.add("warning");
        box.append(element("div", "", reply.error || "Choose where the shared list is saved — somewhere your iPhone can see, like a folder in iCloud Drive."));
        const choose = element("button", "pill", "Choose Folder…");
        choose.type = "button";
        choose.addEventListener("click", openApp);
        box.append(choose);
        return;
    }
    const line = element("div");
    line.append("Saving to ", element("span", "path", reply.folder ? reply.folder.display : ""), " · ");
    const change = element("button", "link", "Change…");
    change.type = "button";
    change.addEventListener("click", openApp);
    line.append(change);
    box.append(line);
    if (!reply.ok && reply.error) {
        box.classList.add("error");
        box.append(element("div", "", reply.error));
    }
}

// A row's title, as a link to the page it came from when there is one.
function titleLink(text, url) {
    if (!url) return element("div", "title", text);
    const link = element("a", "title page", text);
    link.href = url;
    link.title = `${url}\nClick to open here · ⌘-click for a new tab`;
    link.addEventListener("click", (event) => {
        event.preventDefault();
        event.stopPropagation();
        openPage(url, event.metaKey || event.ctrlKey, event.shiftKey);
    });
    // A middle click, as on any link.
    link.addEventListener("auxclick", (event) => {
        if (event.button !== 1) return;
        event.preventDefault();
        event.stopPropagation();
        openPage(url, true, event.shiftKey);
    });
    return link;
}

function statusChip(item) {
    const status = statusOf(item);
    const chip = element("span", `chip ${status.tone}`);
    chip.append(icon(item.mode === "video" ? "video" : "audio"), icon(status.icon), status.label);
    let tip = `${item.mode === "video" ? "Video" : "Audio"} · ${status.detail}`;
    if (status.entry && status.entry.message) tip += `: ${status.entry.message}`;
    chip.title = tip;
    return chip;
}

function chooser(entry, onList) {
    const box = element("div", "chooser");
    for (const mode of ["audio", "video"]) {
        const taken = onList.includes(mode);
        const button = element("button");
        button.type = "button";
        button.disabled = taken || state.busy;
        button.title = taken ? `Already on the list as ${mode}` : `Add as ${mode}`;
        button.append(icon(mode), mode === "audio" ? "Audio" : "Video");
        button.addEventListener("click", (event) => {
            event.stopPropagation();
            add(entry, mode);
        });
        box.append(button);
    }
    box.addEventListener("click", (event) => event.stopPropagation());
    return box;
}

function historyRow(entry) {
    const row = element("div", "row");
    row.append(icon(entry.source === "spotify" ? "spotify" : "youtube", "source"));

    const text = element("div", "text");
    text.append(titleLink(entry.title, entry.url));
    const when = relativeTime(entry.lastPlayed);
    text.append(element("div", "subtitle", [entry.artist, when].filter(Boolean).join(" · ")));
    row.append(text);

    const actions = element("div", "actions");
    const onListItems = itemsFor(entry.url);
    onListItems.forEach((item) => actions.append(statusChip(item)));

    const modes = SOURCES_MODES[entry.source] || ["audio"];
    const onList = onListItems.map((item) => item.mode);
    const remaining = modes.filter((mode) => !onList.includes(mode));
    if (remaining.length > 0) {
        const plus = element("button", "add");
        plus.type = "button";
        plus.append(icon("plus"));
        if (!entry.url) {
            plus.disabled = true;
            plus.title = "Couldn't find this track's link on the page";
        } else if (!canSave()) {
            plus.disabled = true;
            plus.title = "Choose where the shared list is saved first";
        } else {
            plus.disabled = state.busy;
            plus.title = modes.length > 1 ? "Add to the shared list…" : "Add to the shared list";
            plus.addEventListener("click", (event) => {
                event.stopPropagation();
                if (modes.length > 1) {
                    state.chooserKey = state.chooserKey === entry.key ? null : entry.key;
                    render();
                } else {
                    add(entry, modes[0]);
                }
            });
        }
        actions.append(plus);
    }
    row.append(actions);

    if (state.chooserKey === entry.key) row.append(chooser(entry, onList));
    return row;
}

function listRow(item) {
    const row = element("div", "row");
    row.append(icon(item.source === "spotify" ? "spotify" : "youtube", "source"));

    const status = statusOf(item);
    const text = element("div", "text");
    const named = (status.entry && status.entry.title) || item.title || item.url;
    text.append(titleLink(named, item.url));
    let line;
    if (status.key === "failed") {
        line = `Failed${status.entry && status.entry.message ? `: ${status.entry.message}` : ""}`;
    } else if (status.key === "downloaded") {
        line = `Downloaded ${relativeTime(status.entry.downloadedAt || status.entry.updatedAt)}`;
    } else if (status.key === "waiting") {
        line = `Added ${relativeTime(item.addedAt)} · waiting for Offline Listen`;
    } else {
        line = `${status.detail} · ${relativeTime(status.entry.updatedAt)}`;
    }
    const artist = (status.entry && status.entry.artist) || item.artist;
    if (artist && status.key !== "failed") line = `${artist} · ${line}`;
    text.append(element("div", status.key === "failed" ? "subtitle failed" : "subtitle", line));
    row.append(text);

    const actions = element("div", "actions");
    const chip = statusChip(item);
    actions.append(chip);
    const removeButton = element("button", "remove");
    removeButton.type = "button";
    removeButton.title = "Remove from the shared list";
    removeButton.disabled = state.busy;
    removeButton.append(icon("close"));
    removeButton.addEventListener("click", () => remove(item));
    actions.append(removeButton);
    row.append(actions);
    return row;
}

function renderListened() {
    const section = document.getElementById("listened");
    section.replaceChildren();
    if (state.history.length === 0) {
        section.append(element("div", "empty", "Nothing yet. Play something on open.spotify.com or YouTube and it shows up here after a few seconds."));
        return;
    }
    state.history.forEach((entry) => section.append(historyRow(entry)));
}

function renderList() {
    const section = document.getElementById("list");
    section.replaceChildren();
    const items = listItems().slice().reverse();
    document.getElementById("list-count").textContent = items.length ? String(items.length) : "";
    if (!state.native) {
        section.append(element("div", "empty", "Reading the shared list…"));
        return;
    }
    if (items.length === 0) {
        section.append(element("div", "empty", canSave()
            ? "The shared list is empty. Use + on the Listened tab to add to it."
            : "No shared list yet."));
        return;
    }
    items.forEach((item) => section.append(listRow(item)));
}

function renderFooter() {
    const footer = document.getElementById("footer");
    footer.replaceChildren();
    if (state.tab === "listened") {
        if (state.history.length === 0) return;
        footer.append(element("span", "", `${state.history.length} played`));
        const clear = element("button", "link", "Clear History");
        clear.type = "button";
        clear.addEventListener("click", async () => {
            const reply = await send({ type: "clearHistory" });
            state.history = reply.history;
            render();
        });
        footer.append(clear);
        return;
    }
    const items = listItems();
    if (items.length === 0) return;
    const counts = {};
    items.forEach((item) => {
        const key = statusOf(item).key;
        counts[key] = (counts[key] || 0) + 1;
    });
    const parts = [];
    if (counts.downloaded) parts.push(`${counts.downloaded} downloaded`);
    const waiting = (counts.waiting || 0) + (counts.queued || 0) + (counts.downloading || 0);
    if (waiting) parts.push(`${waiting} to come`);
    if (counts.failed) parts.push(`${counts.failed} failed`);
    if (counts.cancelled) parts.push(`${counts.cancelled} cancelled`);
    footer.append(element("span", "", parts.join(" · ")));
    const updated = state.native && state.native.statusUpdatedAt;
    if (updated) footer.append(element("span", "", `App updated ${relativeTime(updated)}`));
}

function render() {
    document.querySelectorAll(".tabs button").forEach((button) => {
        const active = button.dataset.tab === state.tab;
        button.classList.toggle("active", active);
        button.setAttribute("aria-selected", String(active));
    });
    document.getElementById("listened").hidden = state.tab !== "listened";
    document.getElementById("list").hidden = state.tab !== "list";
    renderFolder();
    renderListened();
    renderList();
    renderFooter();
}

document.addEventListener("DOMContentLoaded", async () => {
    document.querySelectorAll(".tabs button").forEach((button) => {
        button.addEventListener("click", () => {
            state.tab = button.dataset.tab;
            state.chooserKey = null;
            render();
        });
    });
    document.addEventListener("click", () => {
        if (state.chooserKey) {
            state.chooserKey = null;
            render();
        }
    });

    await loadHistory();
    render();
    await refresh();
    // A track may start counting, or the app finish something, while the
    // popup is open.
    setInterval(async () => {
        await loadHistory();
        await refresh();
    }, 15000);
});

async function loadHistory() {
    const stored = await send({ type: "getHistory" });
    state.history = (stored && stored.history) || [];
}
