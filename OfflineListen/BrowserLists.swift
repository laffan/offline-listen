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
/// the app), so a track counts here exactly when it would in Safari. Two more
/// ways in skip Listened: the toolbar's **+**, for the track or video the
/// page itself is about, and the **+** the browser puts beside each row of a
/// Spotify tracklist.

// MARK: - Links

/// A page the browser can download: a Spotify track or a YouTube video, read
/// off an address or a link and normalised to the one shape the lists and the
/// download queue use.
struct BrowserLink: Equatable {
    /// "spotify" or "youtube".
    let source: String
    let id: String
    /// `https://open.spotify.com/track/<id>` or
    /// `https://www.youtube.com/watch?v=<id>`.
    let url: String

    /// Spotify has no video; YouTube offers both.
    var modes: [DownloadMode] { source == "spotify" ? [.audio] : [.audio, .video] }

    init?(string: String?) {
        guard let string, let url = URL(string: string) else { return nil }
        self.init(url)
    }

    /// Spotify: `open.spotify.com/track/<id>`, also behind a locale prefix
    /// (`/intl-de/track/…`) or as an embed, with any query (`?si=…`).
    /// YouTube: `watch?v=`, Shorts, live and embed paths on any of its hosts,
    /// and `youtu.be/<id>`.
    init?(_ url: URL?) {
        guard let url, let host = url.host?.lowercased(),
              url.scheme?.lowercased() == "https" || url.scheme?.lowercased() == "http" else { return nil }
        var path = url.pathComponents.filter { $0 != "/" }
        switch host {
        case "open.spotify.com", "play.spotify.com":
            if let first = path.first, first.range(of: #"^intl-[a-z]{2}([_-][a-z0-9]+)?$"#,
                                                     options: [.regularExpression, .caseInsensitive]) != nil {
                path.removeFirst()
            }
            if path.first == "embed" { path.removeFirst() }
            guard path.count >= 2, path[0] == "track", Self.matches(path[1], #"^[A-Za-z0-9]{22}$"#) else { return nil }
            self.init(source: "spotify", id: path[1])
        case "www.youtube.com", "youtube.com", "m.youtube.com", "music.youtube.com":
            let id: String?
            if path == ["watch"] {
                id = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first { $0.name == "v" }?.value
            } else if path.count >= 2, ["shorts", "live", "embed"].contains(path[0]) {
                id = path[1]
            } else {
                id = nil
            }
            guard let id, Self.matches(id, Self.videoID) else { return nil }
            self.init(source: "youtube", id: id)
        case "youtu.be":
            guard let id = path.first, Self.matches(id, Self.videoID) else { return nil }
            self.init(source: "youtube", id: id)
        default:
            return nil
        }
    }

    private init(source: String, id: String) {
        self.source = source
        self.id = id
        self.url = source == "spotify"
            ? "https://open.spotify.com/track/\(id)"
            : "https://www.youtube.com/watch?v=\(id)"
    }

    private static let videoID = #"^[A-Za-z0-9_-]{11}$"#

    private static func matches(_ value: String, _ pattern: String) -> Bool {
        value.range(of: pattern, options: .regularExpression) != nil
    }
}

/// A track's length from page-side data: seconds as a number, or the
/// "2:43" / "1:02:03" a page prints. Nil for anything else, or anything
/// shorter than a second or longer than ten hours.
func browserDuration(_ value: Any?) -> Double? {
    var seconds: Double?
    if let number = value as? Double {
        seconds = number
    } else if let number = value as? Int {
        seconds = Double(number)
    } else if let text = (value as? String)?.trimmingCharacters(in: .whitespaces),
              text.range(of: #"^\d{1,2}(:\d{2}){1,2}$"#, options: .regularExpression) != nil {
        seconds = text.split(separator: ":").reduce(0) { $0 * 60 + (Double($1) ?? 0) }
    }
    guard let seconds, seconds.isFinite, seconds >= 1, seconds <= 36_000 else { return nil }
    return seconds.rounded()
}

/// A track a page offered for download — the **+** beside a Spotify
/// tracklist row, or the page the toolbar's **+** reads. Page-side data, so
/// it's checked as a played report is: the link must parse, or it's dropped.
struct BrowserPageTrack: Equatable {
    let link: BrowserLink
    let title: String
    let artist: String
    /// Seconds, when the page showed a length.
    let duration: Double?

    init?(message track: [String: Any]) {
        guard let link = BrowserLink(string: track["url"] as? String) else { return nil }
        self.init(link: link,
                  title: track["title"] as? String ?? "",
                  artist: track["artist"] as? String ?? "",
                  duration: browserDuration(track["duration"]))
    }

    /// A blank title reads as the link's kind ("Spotify track"), which the
    /// queue shows until the download names it.
    init(link: BrowserLink, title: String, artist: String, duration: Double?) {
        self.link = link
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.title = title.isEmpty
            ? (link.source == "spotify" ? "Spotify track" : "YouTube video")
            : String(title.prefix(300))
        self.artist = String(artist.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))
        self.duration = duration
    }
}

/// An album as Spotify's album page offers it, for the built-in browser's
/// **Download Album** (`browser-page.js`): its id and naming, and its tracks
/// as the page could list them — from the album's embed page, or failing
/// that the tracklist rows on screen. With Spotify credentials saved the app
/// reads the album through the API instead, which also gives each track's
/// ISRC; these tracks are what it goes on otherwise.
///
/// Page-side data, so it's all checked: the id must be a Spotify id, every
/// track a Spotify track link (others are dropped, as are repeats), the
/// cover an https address, and nothing runs past the sizes the app takes.
struct BrowserPageAlbum: Equatable {
    /// As many tracks as one Spotify link resolves (`SpotifyResolver.maxTracks`).
    static let maxTracks = 200

    let id: String
    let title: String
    let artist: String
    let imageURL: String?
    let tracks: [BrowserPageTrack]

    var url: String { "https://open.spotify.com/album/\(id)" }

    init?(message album: [String: Any]) {
        guard let id = album["id"] as? String,
              id.range(of: "^[A-Za-z0-9]{22}$", options: .regularExpression) != nil else { return nil }
        var seen = Set<String>()
        var tracks: [BrowserPageTrack] = []
        for case let item as [String: Any] in (album["tracks"] as? [Any]) ?? [] {
            guard tracks.count < Self.maxTracks else { break }
            guard let track = BrowserPageTrack(message: item), track.link.source == "spotify",
                  seen.insert(track.link.url).inserted else { continue }
            tracks.append(track)
        }
        let image = (album["image"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.init(id: id,
                  title: album["title"] as? String ?? "",
                  artist: album["artist"] as? String ?? "",
                  imageURL: image.flatMap { URL(string: $0)?.scheme == "https" && $0.count <= 2000 ? $0 : nil },
                  tracks: tracks)
    }

    /// A blank title reads "Spotify album", which the album's own name
    /// replaces once it's read.
    init(id: String, title: String, artist: String, imageURL: String?, tracks: [BrowserPageTrack]) {
        self.id = id
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.title = title.isEmpty ? "Spotify album" : String(title.prefix(300))
        self.artist = String(artist.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))
        self.imageURL = imageURL
        self.tracks = tracks
    }
}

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
    /// Seconds, when the page showed a length.
    var duration: Double? = nil
    /// The `spotify-title:…` key this track was listed under before its link
    /// was found (the page looks the id up after the track starts): that
    /// entry gives way to this one.
    var replaces: String? = nil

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
        self.duration = browserDuration(track["duration"])
        if let replaces = track["replaces"] as? String, replaces.hasPrefix("spotify-title:"),
           replaces.count < 500, replaces != key {
            self.replaces = replaces
        }
    }

    init(source: String, key: String, url: String?, title: String, artist: String,
         duration: Double? = nil, replaces: String? = nil) {
        self.source = source
        self.key = key
        self.url = url
        self.title = title
        self.artist = artist
        self.duration = duration
        self.replaces = replaces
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
    /// Seconds, when the page showed a length.
    var duration: Double? = nil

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
    /// Seconds, when the page showed a length — passed to the queue with the
    /// link, and kept for a retry.
    var duration: Double? = nil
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
        // The same track listed by name alone before its link was found.
        var earlier: BrowserHistoryEntry?
        if let replaces = track.replaces, let index = history.firstIndex(where: { $0.key == replaces }) {
            earlier = history.remove(at: index)
        }
        if let index = history.firstIndex(where: { $0.key == track.key }) {
            var entry = history.remove(at: index)
            entry.lastPlayed = now
            entry.plays += 1
            // The page's naming can sharpen as it loads; keep the latest.
            entry.title = track.title
            if !track.artist.isEmpty { entry.artist = track.artist }
            if let url = track.url { entry.url = url }
            if let duration = track.duration { entry.duration = duration }
            history.insert(entry, at: 0)
        } else {
            history.insert(BrowserHistoryEntry(key: track.key, source: track.source, url: track.url,
                                               title: track.title, artist: track.artist,
                                               firstPlayed: earlier?.firstPlayed ?? now, lastPlayed: now,
                                               plays: earlier?.plays ?? 1,
                                               duration: track.duration), at: 0)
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

    /// The modes **+** still offers for a link, in the link's own order.
    func remainingModes(for link: BrowserLink) -> [DownloadMode] {
        link.modes.filter { canAdd(link.url, mode: $0) }
    }

    /// How each link's newest addition stands, keyed by link — what the
    /// **+** buttons drawn into a Spotify page show.
    static func states(of additions: [BrowserAddition]) -> [String: SharedItemState] {
        var states: [String: SharedItemState] = [:]
        for addition in additions where states[addition.url] == nil {
            states[addition.url] = addition.state
        }
        return states
    }

    /// Downloads a listened track — straight into the queue, as the Shared
    /// Download List's items go (`DownloadManager.enqueueShared`): a Spotify
    /// link is matched to YouTube first, and a video takes the best quality
    /// on offer without asking.
    func add(_ entry: BrowserHistoryEntry, mode: DownloadMode, using downloads: DownloadManager) {
        guard let url = entry.url else { return }
        add(url: url, mode: entry.source == "spotify" ? .audio : mode, source: entry.source,
            title: entry.title, artist: entry.artist, duration: entry.duration, using: downloads)
    }

    /// Downloads a track a page offered — the toolbar's **+**, or one drawn
    /// beside a Spotify tracklist row. Nothing goes on Listened: it wasn't
    /// played.
    func add(_ track: BrowserPageTrack, mode: DownloadMode, using downloads: DownloadManager) {
        add(url: track.link.url, mode: track.link.source == "spotify" ? .audio : mode,
            source: track.link.source, title: track.title, artist: track.artist,
            duration: track.duration, using: downloads)
    }

    /// Tries a failed or cancelled addition again.
    func retry(_ addition: BrowserAddition, using downloads: DownloadManager) {
        add(url: addition.url, mode: addition.mode, source: addition.source,
            title: addition.title, artist: addition.artist, duration: addition.duration,
            using: downloads)
    }

    private func add(url: String, mode: DownloadMode, source: String, title: String, artist: String,
                     duration: Double?, using downloads: DownloadManager) {
        guard canAdd(url, mode: mode) else { return }
        // A retry replaces the failed or cancelled entry rather than stacking
        // a second one under it.
        additions.removeAll { $0.url == url && $0.mode == mode }
        let now = Date()
        let addition = BrowserAddition(id: Self.idPrefix + UUID().uuidString, url: url, mode: mode,
                                       source: source, title: title, artist: artist,
                                       addedAt: now, state: .queued, message: nil,
                                       updatedAt: now, downloadedAt: nil, duration: duration)
        additions.insert(addition, at: 0)
        saveAdditions()
        let item = SharedListItem(id: addition.id, url: url, mode: mode.rawValue, source: source,
                                  title: title, artist: artist.isEmpty ? nil : artist, addedAt: nil,
                                  duration: duration)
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
