import Foundation

#if canImport(YoutubeDL)
import YoutubeDL
#endif

#if canImport(PythonKit)
import PythonKit
#endif

/// One entry of a resolved playlist, shown in the selection popup before
/// downloading.
struct PlaylistEntry: Identifiable, Hashable {
    let id = UUID()
    /// The entry's title (falls back to a numbered placeholder when missing).
    let title: String
    /// The downloadable URL for this entry.
    let url: String
    /// Album-art URL for the finished download to wear, when the resolver knew
    /// one (Spotify entries do; YouTube playlist entries don't).
    var artworkURL: String? = nil
    /// The song's own name and artist, when the entry was matched from a
    /// catalogue (a Spotify track) — what an album filed whole names its
    /// tracks by, as Discography's Download Album does.
    var trackName: String? = nil
    var trackArtist: String? = nil
}

/// A playlist resolved into the individual entries we can download.
struct ResolvedPlaylist {
    /// The playlist's own title — used to name the folder its tracks land in.
    let title: String
    /// The entries, in playlist order.
    let entries: [PlaylistEntry]
}

/// Decides whether a pasted link points at a playlist (so we should expand it
/// into a folder of downloads) rather than a single video.
///
/// Detection is deliberately URL-based and YouTube-scoped: it's cheap (no
/// network) and predictable. A real `list=` id triggers playlist mode for both
/// the dedicated `/playlist?list=…` page and a `watch?v=…&list=…` link opened
/// from within a playlist. Auto-generated **mixes/radios** (`RD…`) and the
/// auth-only **Watch Later** / **Liked** lists (`WL`/`LL`) are excluded — they
/// aren't fixed playlists worth foldering.
enum PlaylistURL {
    static func isYouTubeHost(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased()
        return host == "youtu.be"
            || host.hasSuffix("youtube.com")
            || host.hasSuffix("youtube-nocookie.com")
    }

    /// The downloadable playlist id in `url`, or nil when there isn't one (or
    /// it's an auto-mix / auth-only list we don't expand).
    static func playlistID(in url: URL) -> String? {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let list = comps.queryItems?.first(where: { $0.name == "list" })?.value,
              !list.isEmpty else { return nil }
        if list.hasPrefix("RD") || list == "WL" || list == "LL" { return nil }
        return list
    }

    static func isPlaylistURL(_ string: String) -> Bool {
        guard let url = URL(string: string) else { return false }
        return isYouTubeHost(url) && playlistID(in: url) != nil
    }
}

/// Resolves a playlist URL into its entries via the on-device yt-dlp (Python)
/// module, using a **flat** extraction (`extract_flat`) that lists the entries
/// without resolving each video's stream URLs — fast and metadata-only, the same
/// lightweight footing as `ChapterFetcher`.
///
/// Like `ChapterFetcher`, it only runs when the yt-dlp Python module is already
/// present (so it never triggers the tens-of-MB module download on its own) and
/// returns nil when PythonKit/YoutubeDL aren't linked. A nil result means "treat
/// the link as a single download" — the caller falls back gracefully.
enum PlaylistResolver {
    static func resolve(url: URL) async -> ResolvedPlaylist? {
        // See `ChapterFetcher.fetch`: the Mac goes through the yt-dlp binary.
        #if os(macOS)
        return await MacYtDlp.playlist(for: url)
        #elseif canImport(YoutubeDL) && canImport(PythonKit)
        let category = "Playlist"
        guard FileManager.default.fileExists(atPath: YoutubeDL.pythonModuleURL.path) else {
            appLog("yt-dlp module not present — can't resolve playlist.", level: .warning, category: category)
            return nil
        }
        do {
            // The whole Python section — instantiation, the flat extract, and
            // the entry parse — runs under the app-wide gate so it can't
            // overlap another pipeline slot's interpreter work.
            let resolved: (title: String, entries: [PlaylistEntry])? = try await PythonGate.shared.run {
                // Start the interpreter if nothing has yet this session —
                // resolving a playlist is very often the *first* thing a launch
                // does, and touching Python uninitialized kills the process
                // outright rather than throwing (mirrors ChapterFetcher).
                guard PythonBridge.ensurePythonRunning() else {
                    appLog("Embedded Python isn't running and can't be started — can't resolve the playlist.",
                           level: .warning, category: category)
                    return nil
                }
                // Instantiating YoutubeDL configures the wrapper's own state so
                // `import yt_dlp` resolves (mirrors ChapterFetcher).
                _ = YoutubeDL()
                let ytdlpModule = try PythonBridge.Memory.module("yt_dlp")
                let options: PythonObject = [
                    "quiet": true,
                    // List entries without resolving each video — fast, no nsig work.
                    "extract_flat": "in_playlist",
                    // Skip entries that error rather than aborting the whole playlist.
                    "ignoreerrors": true,
                    "nocheckcertificate": true,
                ]
                let ytdlp = try PythonBridge.Memory.call(ytdlpModule.YoutubeDL, [options])
                // A playlist's flat entry list is small, but the instance that
                // built it isn't, and nothing frees it on its own.
                defer { PythonBridge.Memory.release(ytdlp: ytdlp) }
                let info = try ytdlp.extract_info.throwing.dynamicallyCall(withKeywordArguments: [
                    "": url.absoluteString, "download": false, "process": false,
                ])
                let entriesObj = info.get("entries")
                if entriesObj == Python.None { return nil }

                let rawTitle = String(info.get("title")) ?? ""
                let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)

                var entries: [PlaylistEntry] = []
                for entry in entriesObj {
                    if entry == Python.None { continue }
                    guard let entryURL = entryURL(from: entry) else { continue }
                    let rawEntryTitle = (String(entry.get("title")) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let entryTitle = rawEntryTitle.isEmpty ? "Item \(entries.count + 1)" : rawEntryTitle
                    entries.append(PlaylistEntry(title: entryTitle, url: entryURL))
                }
                return (title, entries)
            }
            guard let resolved else { return nil }
            guard !resolved.entries.isEmpty else {
                appLog("Playlist resolved to no playable entries.", level: .warning, category: category)
                return nil
            }
            appLog("Resolved playlist \"\(resolved.title)\" → \(resolved.entries.count) entries.", level: .success, category: category)
            return ResolvedPlaylist(title: resolved.title.isEmpty ? "Playlist" : resolved.title,
                                    entries: resolved.entries)
        } catch {
            appLog("Playlist resolution failed: \(error.localizedDescription)", level: .error, category: category)
            return nil
        }
        #else
        return nil
        #endif
    }

    #if canImport(PythonKit)
    /// Pulls a downloadable URL out of one flat playlist entry. Prefers a clean
    /// `watch?v=<id>` built from the id (so it carries no `list=` param and won't
    /// be re-detected as a playlist, and the native YouTubeKit path can take it),
    /// then `webpage_url`, then the entry's own `url`.
    private static func entryURL(from entry: PythonObject) -> String? {
        if let id = String(entry.get("id")), !id.isEmpty {
            let ie = (String(entry.get("ie_key")) ?? "").lowercased()
            // Flat YouTube entries carry only the bare 11-char id; build a watch URL.
            if ie.contains("youtube") || (id.count == 11 && entry.get("url") == Python.None) {
                return "https://www.youtube.com/watch?v=\(id)"
            }
        }
        if let webpage = String(entry.get("webpage_url")),
           webpage.lowercased().hasPrefix("http") {
            return webpage
        }
        if let raw = String(entry.get("url")), raw.lowercased().hasPrefix("http") {
            return raw
        }
        // Last resort: a bare id with no ie_key — assume YouTube.
        if let id = String(entry.get("id")), !id.isEmpty {
            return "https://www.youtube.com/watch?v=\(id)"
        }
        return nil
    }
    #endif
}
