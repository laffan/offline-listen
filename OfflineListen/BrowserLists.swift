import Foundation

// MARK: - The built-in browser's lists

/// What the Search tab's built-in browser (`WebBrowserView.swift`, iOS) keeps:
/// every track its pages played long enough to count — **Listened** — and
/// what was downloaded from them with **+** — **Added**. The same two things
/// the Safari extension's popup shows, with one difference: the extension
/// can only put an item on the Shared Download List for this app to fetch
/// later, while here the app *is* the downloader, so **+** queues the
/// download straight away.
///
/// The pages are watched by the extension's own content scripts
/// (`offline-listen-extension/Extension/Resources/content-*.js`, bundled into
/// the app), so a track counts here exactly when it would in Safari.

/// A track a page reported, as the content scripts send it.
struct BrowserPlayedTrack: Equatable {
    /// "spotify" or "youtube".
    let source: String
    /// What the history is keyed by: `spotify:<id>`, `youtube:<id>`, or
    /// `spotify-title:…` when the page didn't show the track's link.
    let key: String
    /// The normalised link (`https://open.spotify.com/track/…`,
    /// `https://www.youtube.com/watch?v=…`), or nil when the page didn't give
    /// it away — such a track is listed but can't be added.
    let url: String?
    let title: String
    let artist: String

    /// Reads a `{ type: "played", track: {…} }` message's track. Page-side
    /// data, so everything is checked: the link must be one of the two
    /// shapes the scripts produce, or it's dropped.
    init?(message track: [String: Any]) {
        guard let source = track["source"] as? String, ["spotify", "youtube"].contains(source),
              let key = track["key"] as? String, !key.isEmpty, key.count < 500,
              let title = (track["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else { return nil }
        self.source = source
        self.key = key
        self.title = String(title.prefix(300))
        self.artist = String(((track["artist"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))
        self.url = (track["url"] as? String).flatMap(Self.validURL)
    }

    init(source: String, key: String, url: String?, title: String, artist: String) {
        self.source = source
        self.key = key
        self.url = url
        self.title = title
        self.artist = artist
    }

    private static func validURL(_ string: String) -> String? {
        let spotify = #"^https://open\.spotify\.com/track/[A-Za-z0-9]{22}$"#
        let youtube = #"^https://www\.youtube\.com/watch\?v=[A-Za-z0-9_-]{11}$"#
        if string.range(of: spotify, options: .regularExpression) != nil
            || string.range(of: youtube, options: .regularExpression) != nil {
            return string
        }
        return nil
    }
}

/// One entry in the browser's listening history.
struct BrowserHistoryEntry: Codable, Identifiable, Equatable {
    let key: String
    var source: String
    var url: String?
    var title: String
    var artist: String
    var firstPlayed: Date
    var lastPlayed: Date
    var plays: Int

    var id: String { key }
    /// Spotify has no video; everything else offers both.
    var modes: [DownloadMode] { source == "spotify" ? [.audio] : [.audio, .video] }
}

/// One thing downloaded from the browser, and how its download is going.
struct BrowserAddition: Codable, Identifiable, Equatable {
    /// `browser:<UUID>`. Carried on the download job as its
    /// `sharedItemID`; the prefix is how `DownloadManager` tells the
    /// browser's jobs from the Shared Download List's.
    let id: String
    let url: String
    let mode: DownloadMode
    var source: String
    var title: String
    var artist: String
    var addedAt: Date
    var state: SharedItemState
    /// Why it failed, for a failure.
    var message: String?
    var updatedAt: Date
    var downloadedAt: Date?
}

/// Anything that wants to hear what became of a download it asked for: the
/// Shared Download List (whose status file the Safari extension reads) or
/// the browser's Added list.
@MainActor
protocol TrackedItemRecorder: AnyObject {
    func record(_ itemID: String, state: SharedItemState, message: String?,
                title: String?, artist: String?)
}

// MARK: - The store

/// The browser's Listened and Added lists, saved in `Documents/`
/// (`browser-history.json`, `browser-added.json`). Like the extension's
/// history, Listened holds the newest 300 tracks, and a track played again
/// moves back to the top.
@MainActor
final class BrowserListStore: ObservableObject, TrackedItemRecorder {
    /// Newest first.
    @Published private(set) var history: [BrowserHistoryEntry] = []
    /// Newest first.
    @Published private(set) var additions: [BrowserAddition] = []

    static let historyLimit = 300
    nonisolated static let idPrefix = "browser:"

    /// Whether a job's tracked id is one of the browser's.
    nonisolated static func owns(_ itemID: String) -> Bool { itemID.hasPrefix(idPrefix) }

    private static var historyURL: URL {
        AppPaths.documents.appendingPathComponent("browser-history.json")
    }
    private static var additionsURL: URL {
        AppPaths.documents.appendingPathComponent("browser-added.json")
    }

    init() {
        history = Self.load([BrowserHistoryEntry].self, from: Self.historyURL) ?? []
        additions = Self.load([BrowserAddition].self, from: Self.additionsURL) ?? []
    }

    // MARK: Listened

    func recordPlay(_ track: BrowserPlayedTrack) {
        let now = Date()
        if let index = history.firstIndex(where: { $0.key == track.key }) {
            var entry = history.remove(at: index)
            entry.lastPlayed = now
            entry.plays += 1
            // The page's naming can sharpen as it loads; keep the latest.
            entry.title = track.title
            if !track.artist.isEmpty { entry.artist = track.artist }
            if let url = track.url { entry.url = url }
            history.insert(entry, at: 0)
        } else {
            history.insert(BrowserHistoryEntry(key: track.key, source: track.source, url: track.url,
                                               title: track.title, artist: track.artist,
                                               firstPlayed: now, lastPlayed: now, plays: 1), at: 0)
        }
        if history.count > Self.historyLimit {
            history.removeLast(history.count - Self.historyLimit)
        }
        saveHistory()
    }

    func forget(_ entry: BrowserHistoryEntry) {
        history.removeAll { $0.key == entry.key }
        saveHistory()
    }

    func clearHistory() {
        history = []
        saveHistory()
    }

    // MARK: Added

    /// What has been added from a link, newest first.
    func additions(for url: String?) -> [BrowserAddition] {
        guard let url else { return [] }
        return additions.filter { $0.url == url }
    }

    /// Whether **+** still offers `mode` for a link: it hasn't been added in
    /// that mode, or the last try failed or was cancelled.
    func canAdd(_ url: String?, mode: DownloadMode) -> Bool {
        guard let url else { return false }
        guard let latest = additions.first(where: { $0.url == url && $0.mode == mode }) else { return true }
        return latest.state == .failed || latest.state == .cancelled
    }

    /// Downloads a listened track — straight into the queue, as the Shared
    /// Download List's items go (`DownloadManager.enqueueShared`): a Spotify
    /// link is matched to YouTube first, and a video takes the best quality
    /// on offer without asking.
    func add(_ entry: BrowserHistoryEntry, mode: DownloadMode, using downloads: DownloadManager) {
        guard let url = entry.url else { return }
        add(url: url, mode: entry.source == "spotify" ? .audio : mode, source: entry.source,
            title: entry.title, artist: entry.artist, using: downloads)
    }

    /// Tries a failed or cancelled addition again.
    func retry(_ addition: BrowserAddition, using downloads: DownloadManager) {
        add(url: addition.url, mode: addition.mode, source: addition.source,
            title: addition.title, artist: addition.artist, using: downloads)
    }

    private func add(url: String, mode: DownloadMode, source: String, title: String, artist: String,
                     using downloads: DownloadManager) {
        guard canAdd(url, mode: mode) else { return }
        // A retry replaces the failed or cancelled entry rather than stacking
        // a second one under it.
        additions.removeAll { $0.url == url && $0.mode == mode }
        let now = Date()
        let addition = BrowserAddition(id: Self.idPrefix + UUID().uuidString, url: url, mode: mode,
                                       source: source, title: title, artist: artist,
                                       addedAt: now, state: .queued, message: nil,
                                       updatedAt: now, downloadedAt: nil)
        additions.insert(addition, at: 0)
        saveAdditions()
        let item = SharedListItem(id: addition.id, url: url, mode: mode.rawValue, source: source,
                                  title: title, artist: artist.isEmpty ? nil : artist, addedAt: nil)
        downloads.enqueueShared([item], from: "the browser")
    }

    /// Takes an item off the Added list. Its download, if it's still going,
    /// carries on in the Download tab; a finished one stays in the library.
    func remove(_ addition: BrowserAddition) {
        additions.removeAll { $0.id == addition.id }
        saveAdditions()
    }

    func clearFinished() {
        additions.removeAll { $0.state == .downloaded }
        saveAdditions()
    }

    /// Called by `DownloadManager` as a browser job moves through the queue.
    /// **Downloaded** is sticky, as on the Shared Download List: a later
    /// cancel or failure of a restarted copy doesn't take it back.
    func record(_ itemID: String, state: SharedItemState, message: String?,
                title: String?, artist: String?) {
        guard let index = additions.firstIndex(where: { $0.id == itemID }) else { return }
        let previous = additions[index]
        if previous.state == .downloaded && state != .downloaded { return }
        var updated = previous
        updated.state = state
        updated.message = state == .failed ? message : nil
        if state == .downloaded {
            if let title, !title.isEmpty { updated.title = title }
            if let artist, !artist.isEmpty { updated.artist = artist }
        }
        guard updated != previous else { return }
        let now = Date()
        updated.updatedAt = now
        if state == .downloaded, updated.downloadedAt == nil { updated.downloadedAt = now }
        additions[index] = updated
        saveAdditions()
    }

    // MARK: Persistence

    private func saveHistory() { Self.save(history, to: Self.historyURL) }
    private func saveAdditions() { Self.save(additions, to: Self.additionsURL) }

    private static func load<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(type, from: data)
        } catch {
            appLog("Couldn't read \(url.lastPathComponent): \(error.localizedDescription)",
                   level: .warning, category: "Browser")
            return nil
        }
    }

    private static func save<T: Encodable>(_ value: T, to url: URL) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        do {
            try encoder.encode(value).write(to: url, options: .atomic)
        } catch {
            appLog("Couldn't save \(url.lastPathComponent): \(error.localizedDescription)",
                   level: .warning, category: "Browser")
        }
    }
}
