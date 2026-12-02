import Foundation

/// Centralised filesystem locations for the app.
enum AppPaths {
    /// Where everything the app owns lives — downloaded audio, the library
    /// index, artwork, the logs. All of it on local disk, so it survives
    /// relaunches and works fully offline.
    ///
    /// On iOS that's the sandbox's Documents directory, which belongs to the app
    /// alone. The Mac target isn't sandboxed (it has to spawn `yt-dlp`), so the
    /// same call there would return the user's *real* `~/Documents` and strew a
    /// music library, an index and a log file through it. Application Support is
    /// where a Mac app is supposed to keep this, and a named subdirectory keeps
    /// it all together and easy to throw away.
    static var documents: URL {
        #if os(macOS)
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask)[0]
        let home = base.appendingPathComponent("OfflineListen", isDirectory: true)
        // Unlike the iOS Documents directory, this one isn't created for us.
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
        #else
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        #endif
    }

    static var libraryIndex: URL {
        documents.appendingPathComponent("library.json")
    }

    static var foldersIndex: URL {
        documents.appendingPathComponent("folders.json")
    }

    /// Persisted download history (completed/failed/cancelled jobs), so the
    /// Download tab survives relaunches instead of clearing on quit.
    static var downloadsHistory: URL {
        documents.appendingPathComponent("downloads.json")
    }

    /// The listening log behind the Library's **Recent** folder.
    static var recentListens: URL {
        documents.appendingPathComponent("recents.json")
    }

    /// The tracks kept in the Recent tab's **Pinned** list.
    /// Separate from the log for the same reason the log is separate from the
    /// library: it records what you decided about a listen, not what's on disk.
    static var recentPins: URL {
        documents.appendingPathComponent("recent-pins.json")
    }

    /// When each track was last played, for the Recent tab's **Ignored** list.
    /// Kept apart from the log because the log forgets — it holds 200 plays and
    /// Clear empties it — and "what haven't I heard in longest?" needs a date
    /// for everything that has ever been played.
    static var lastPlayed: URL {
        documents.appendingPathComponent("last-played.json")
    }

    /// The videos that have been watched to the end, for the video library's
    /// **Watched** section. Its own record because a finished video's saved
    /// playhead goes back to 0 — which is also what a video never started
    /// reads as.
    static var watchedVideos: URL {
        documents.appendingPathComponent("watched-videos.json")
    }

    /// The user-chosen sync folders, resolved from their security-scoped
    /// bookmarks by `LocalSyncStore` at launch, keyed by each root's id.
    /// These are *replicas*: the app never plays from them — synced files are
    /// copied in and out of the per-root local stores, which is what the
    /// library actually uses. Cloud providers (Dropbox, iCloud Drive) serve
    /// placeholders and can evict files, so only a local copy is dependable.
    /// (An unresolvable root — provider offline — is simply absent here.)
    static var syncRootURLs: [UUID: URL] = [:]

    /// The app-local home of synced files: `Documents/Synced/`, with one
    /// subdirectory per sync root (named by its id), each mirroring that sync
    /// folder's directory structure. Synced tracks play from here — always
    /// materialized, always offline.
    static var syncLocalStore: URL {
        let url = documents.appendingPathComponent("Synced", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// The local store for one sync root.
    static func syncLocalStore(for rootID: UUID) -> URL {
        let url = syncLocalStore.appendingPathComponent(rootID.uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Downloaded album art, one file per track (`<track-id>.jpg`). App-local
    /// and never synced or exported — it's display metadata, not media; a
    /// track whose art fetch failed simply keeps the placeholder.
    static var artwork: URL {
        let url = documents.appendingPathComponent("Artwork", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Cover art for folders, one file per folder (`<folder-id>.jpg`) — an
    /// album filed whole from a discography keeps its release cover here, and
    /// the Library's folder rows draw it as a thumbnail. App-local display
    /// metadata like `artwork`: never synced or exported, deleted with the
    /// folder.
    static var folderArtwork: URL {
        let url = documents.appendingPathComponent("FolderArtwork", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Downloaded subtitles, one WebVTT file per track (`<track-id>.vtt`) — an
    /// English caption track captured best-effort alongside a video download.
    /// App-local display metadata like `artwork`: never synced or exported,
    /// deleted with the track.
    static var subtitles: URL {
        let url = documents.appendingPathComponent("Subtitles", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Where cover images for *unsynced* mixtape folders live (a synced
    /// mixtape's cover lives in its directory's `.mixtapedata` instead).
    static var mixtapeCovers: URL {
        let url = documents.appendingPathComponent("MixtapeCovers", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// The hidden per-folder directory a synced mixtape keeps its cover image
    /// and style in, so the mixtape travels with the files.
    static let mixtapeDataDirName = ".mixtapedata"

    /// True for the mixtape sidecar directory — under the name it is written
    /// with, or under one a file provider has given it.
    ///
    /// `.mixtapedata` is a name with no base and nothing but an extension,
    /// which not every provider is willing to store: some hand the item a
    /// display name instead and the directory comes back as
    /// "Unknown file.mixtapedata". It is the app's own bookkeeping either way
    /// — never library content, never something to walk into — and it is still
    /// the marker that says the folder around it is a mixtape, so the scan has
    /// to recognise it under whichever name it is wearing.
    static func isMixtapeDataDirectory(_ name: String) -> Bool {
        name.lowercased().hasSuffix(mixtapeDataDirName)
    }

    /// A file name based on `base` that doesn't collide with anything already
    /// in `directory`, disambiguating with " (2)", " (3)", … if needed.
    /// `ext` may be empty for a directory name.
    static func uniqueName(base: String, ext: String, in directory: URL) -> String {
        let suffix = ext.isEmpty ? "" : ".\(ext)"
        var candidate = "\(base)\(suffix)"
        var counter = 2
        while FileManager.default.fileExists(atPath: directory.appendingPathComponent(candidate).path) {
            candidate = "\(base) (\(counter))\(suffix)"
            counter += 1
        }
        return candidate
    }

    /// Scratch directory used while a download/convert is in flight.
    static var work: URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A Documents file name based on `base` that doesn't collide with an
    /// existing file, disambiguating with " (2)", " (3)", … if needed.
    static func uniqueDocumentName(base: String, ext: String) -> String {
        let directory = documents
        var candidate = "\(base).\(ext)"
        var counter = 2
        while FileManager.default.fileExists(atPath: directory.appendingPathComponent(candidate).path) {
            candidate = "\(base) (\(counter)).\(ext)"
            counter += 1
        }
        return candidate
    }
}

/// What the user wants from a download: just the audio, or the full video.
enum DownloadMode: String, Codable, CaseIterable, Identifiable {
    case audio
    case video

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .audio: return "Audio"
        case .video: return "Video"
        }
    }

    /// The Library's own glyphs for the two kinds of thing a download can
    /// become, so the mode picker in the Download field reads as the same
    /// distinction the library rows draw.
    var icon: String {
        switch self {
        case .audio: return "music.note"
        case .video: return "film"
        }
    }
}

/// Preferred resolution for a video download (the preview modal's quality
/// picker). `best` takes the tallest stream offered; a capped tier takes the
/// tallest at or below its height. Always constrained by what the source
/// actually offers in a device-playable codec — a preference can't conjure a
/// rendition YouTube didn't serve.
enum VideoQuality: String, Codable, CaseIterable, Identifiable {
    /// Decide when the real list is known: the extractor resolves the source's
    /// renditions, then asks (see `VideoQualityChooser`). Only a *download*
    /// uses this — a preview picks a tier up front, since it's meant to start
    /// playing rather than to stop and ask. Anywhere it isn't resolved it
    /// behaves exactly like `best`, so it can never strand a download.
    case ask
    case best
    case p1080
    case p720
    case p480
    case p360

    var id: String { rawValue }

    /// The tiers a picker offers as a standing preference — everything but
    /// `ask`, which is a way of deciding rather than a resolution.
    static var presets: [VideoQuality] { allCases.filter { $0 != .ask } }

    /// The resolution cap, nil for `best` (and for an unresolved `ask`).
    var maxHeight: Int? {
        switch self {
        case .ask, .best: return nil
        case .p1080: return 1080
        case .p720: return 720
        case .p480: return 480
        case .p360: return 360
        }
    }

    var displayName: String {
        switch self {
        case .ask: return "Ask"
        case .best: return "Best"
        case .p1080: return "1080p"
        case .p720: return "720p"
        case .p480: return "480p"
        case .p360: return "360p"
        }
    }

    /// The candidate that best honours this preference: the tallest at or
    /// below the cap, or — when everything on offer is above it — the lowest
    /// offered, so a strict cap degrades to "smallest available" rather than
    /// failing.
    func pick<T>(from candidates: [T], height: (T) -> Int,
                 preference: (T) -> Int = { _ in 0 }) -> T? {
        Self.pick(from: candidates, maxHeight: maxHeight, height: height, preference: preference)
    }

    /// The same rule against a cap worked out at runtime — what a rendition
    /// chosen from the source's own list gives, which needn't be one of the
    /// tiers above (a source that offers 240p and nothing else, say).
    ///
    /// `preference` settles a tie between two renditions of the same height —
    /// higher wins. Video passes `PlayableVideoCodec.preference`, so a 1080p
    /// offered as both H.264 and AV1 comes down as H.264, and AV1 is taken
    /// only where it's the one reaching a height nothing else does.
    static func pick<T>(from candidates: [T], maxHeight: Int?, height: (T) -> Int,
                        preference: (T) -> Int = { _ in 0 }) -> T? {
        func shorter(_ a: T, _ b: T) -> Bool {
            height(a) != height(b) ? height(a) < height(b) : preference(a) < preference(b)
        }
        guard let cap = maxHeight else {
            return candidates.max(by: shorter)
        }
        let within = candidates.filter { height($0) <= cap }
        if !within.isEmpty {
            return within.max(by: shorter)
        }
        // The lowest height on offer — and at that height, still the
        // preferred codec.
        return candidates.min(by: {
            height($0) != height($1) ? height($0) < height($1) : preference($0) > preference($1)
        })
    }
}

/// Library list filter.
/// Which of the Library's two libraries is showing: the **audio** one (its
/// Folders / Random / Watch / All tabs) or the **video** one (a grid of
/// thumbnails). Picked from the toggle in the Library's top-left corner.
enum LibraryMedia: String, CaseIterable, Identifiable {
    case audio
    case video

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .audio: return "Audio"
        case .video: return "Video"
        }
    }

    /// The Library's own music and film glyphs.
    var icon: String {
        switch self {
        case .audio: return "music.note"
        case .video: return "film"
        }
    }

    func matches(_ track: Track) -> Bool {
        track.isVideo == (self == .video)
    }
}

enum LibraryFilter: String, CaseIterable, Identifiable {
    case all
    case music
    case podcasts
    case video

    var id: String { rawValue }

    /// What the audio library's **All** tab offers. Video has a library of its
    /// own now, so the filter no longer needs to reach it.
    static var audioCases: [LibraryFilter] { [.all, .music, .podcasts] }

    var displayName: String {
        switch self {
        case .all: return "All"
        case .music: return "Music"
        case .podcasts: return "Podcasts"
        case .video: return "Video"
        }
    }

    func matches(_ track: Track) -> Bool {
        switch self {
        case .all: return true
        case .music: return !track.isVideo && track.kind == .song
        case .podcasts: return !track.isVideo && track.kind == .podcast
        case .video: return track.isVideo
        }
    }
}

/// How the folder list is ordered: the user's hand-set drag order,
/// alphabetically by name, or by what's been listened to most recently.
enum FolderSort: String, CaseIterable, Identifiable {
    case userOrder
    case name
    /// Newest listen first, taken from the same log the **Recent** tab draws:
    /// a folder is as recent as the last track played out of it. Folders
    /// nothing has been played from keep to the back, in name order, so the
    /// list still has a shape before anything has been listened to.
    case recentlyPlayed

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .userOrder: return "User Order"
        case .name: return "Name"
        case .recentlyPlayed: return "Recently Played"
        }
    }
}

/// How the Folders tab draws what it holds: one flat list (the original), or
/// **covers** — albums as a grid of their sleeves, then mixtapes, then plain
/// folders. Either way the chosen `FolderSort` orders each group.
enum FolderViewMode: String, CaseIterable, Identifiable {
    case list
    case cover

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .list: return "List"
        case .cover: return "Covers"
        }
    }

    /// The glyph the Folders tab's view picker shows for this mode.
    var icon: String {
        switch self {
        case .list: return "list.bullet"
        case .cover: return "square.grid.2x2"
        }
    }
}

/// How a track behaves on playback. Songs always start from the beginning;
/// podcasts resume from their saved playhead.
enum TrackKind: String, Codable {
    case song
    case podcast
}

/// The three media categories autoplay keeps to: when one track finishes,
/// playback advances to the next track of the *same* category, skipping over
/// the others until the list ends. Mirrors the library's Song/Podcast/Video
/// distinction (a video is a video regardless of its song/podcast kind).
enum PlaybackCategory: Hashable {
    case song
    case podcast
    case video
}

/// A single chapter marker within a track (as exposed by YouTube / yt-dlp).
/// `start`/`end` are seconds from the start of the track.
struct Chapter: Identifiable, Codable, Hashable {
    let id: UUID
    var title: String
    var start: Double
    var end: Double

    init(id: UUID = UUID(), title: String, start: Double, end: Double) {
        self.id = id
        self.title = title
        self.start = start
        self.end = end
    }
}

extension Array where Element == Chapter {
    /// Index of the chapter that contains `time` (the last whose start is at or
    /// before it), or nil when there are no chapters.
    func index(at time: Double) -> Int? {
        guard !isEmpty else { return nil }
        var result = 0
        for (i, chapter) in enumerated() where chapter.start <= time + 0.001 {
            result = i
        }
        return result
    }

    /// The chapter that contains `time`, if any.
    func chapter(at time: Double) -> Chapter? {
        guard let i = index(at: time) else { return nil }
        return self[i]
    }
}

/// File types the library recognises as playable, used when scanning the
/// local sync folder. Mirrors what the download pipeline can produce plus the
/// other containers AVFoundation decodes.
enum PlayableMedia {
    static let audioExtensions: Set<String> = ["m4a", "mp3", "aac", "wav", "aiff", "aif"]
    static let videoExtensions: Set<String> = ["mp4", "mov", "m4v"]

    static func isVideo(extension ext: String) -> Bool {
        videoExtensions.contains(ext.lowercased())
    }

    static func isPlayable(extension ext: String) -> Bool {
        let lower = ext.lowercased()
        return audioExtensions.contains(lower) || videoExtensions.contains(lower)
    }
}

/// What an ordered folder leaves beside its audio in a sync folder, so the
/// running order survives the round trip: `tracks.json`.
///
/// A synced folder is only a directory of files, and a directory of files has
/// no way to say "these songs go in this order, by this artist". Without it a
/// record that went out whole came back as a plain folder of filenames —
/// alphabetical, artist-less, coverless — which is the gap this closes. The
/// companion `cover.jpg` sits beside it, deliberately under the name every
/// other music player already looks for.
///
/// Written by **albums and mixtapes alike**, because order is exactly what
/// both of them are: an album is a record's running order and a mixtape is a
/// sequence somebody chose, and alphabetical-by-filename destroys each as
/// thoroughly as the other. Which one wrote it is written down (`kind`) rather
/// than inferred from the hidden `.mixtapedata` sitting beside it — see the
/// note on `Kind`.
///
/// It is written plainly rather than hidden away in a dot-directory (the way
/// a mixtape's *style* is): a tracklist and a sleeve are things somebody
/// might reasonably want to see, or hand to another program, and nothing
/// about them needs concealing.
struct TracklistManifest: Codable, Equatable {
    static let fileName = "tracks.json"
    static let coverFileName = "cover.jpg"

    /// Which of the two the record came from.
    ///
    /// It used to go unwritten, and be inferred on the way back in from
    /// whether a `.mixtapedata` directory sat beside the file. That put the
    /// one fact that decides what a folder *is* inside a **hidden** directory
    /// in somebody else's cloud folder — which a provider is free to withhold,
    /// deliver late, or refuse to create at all. Whenever it wasn't there the
    /// same directory read as an unambiguous album (a `tracks.json`, and
    /// nothing to contradict it), and the importer duly took the mixtape flag
    /// off a folder the user had just converted. The visible file says so
    /// itself now; `.mixtapedata` remains a marker, but no longer the only one.
    enum Kind: String, Codable {
        case album, mixtape
    }

    /// One track, by the file name it has *inside the album's directory* —
    /// which is what survives being copied through a sync folder, where ids
    /// and paths do not.
    struct Entry: Codable, Equatable {
        var file: String
        var title: String
        var artist: String?
        var trackNumber: Int?
    }

    /// Bumped only if the shape changes in a way a reader must know about;
    /// an unknown version is read as far as it makes sense and no further.
    var version = 1
    /// What wrote this record. Optional so a `tracks.json` written before the
    /// field existed still decodes — such a file simply doesn't say, and
    /// `.mixtapedata` decides for it exactly as it used to.
    var kind: Kind?
    /// The folder's own name — the record's title, or the mixtape's. The key
    /// keeps its original spelling so a file written before mixtapes shared
    /// this format still reads.
    var album: String
    /// The one artist the tracks agree on, when they do.
    var albumArtist: String?
    /// The tracklist **in album order** — the order is the array's, not the
    /// track numbers', so a record whose numbering is patchy still comes back
    /// in the right sequence.
    var tracks: [Entry]

    /// True when the record names itself a mixtape. A file that doesn't say
    /// is not a mixtape *on its own evidence* — the caller still weighs
    /// `.mixtapedata` alongside this.
    var isMixtape: Bool { kind == .mixtape }
}

/// How a mixtape folder draws its title banner: which part of the cover image
/// shows behind the title (a non-destructive crop — the original image is kept
/// untouched, separately framed for the tall header and the short list row),
/// which font/colour the title uses, whether it sits on a tape chip, and how
/// it's justified in the list row. Persisted in `folders.json` and, for synced
/// mixtapes, mirrored to the folder's `.mixtapedata/style.json` so the look
/// travels with the files.
struct MixtapeStyle: Codable, Hashable {
    /// Font family/PostScript name for the title, nil for the system font.
    var fontName: String?
    /// Title colour as "#RRGGBB", nil for white.
    var textColorHex: String?
    /// True to centre the title in the folder-list row (default left).
    var centered: Bool
    /// True to draw a tape-like chip behind the title.
    var tape: Bool
    /// Tape colour as "#RRGGBB", nil for masking-tape white.
    var tapeColorHex: String?
    /// Header-banner crop: zoom applied on top of aspect-fill (1…4) and pan as
    /// a fraction of the banner's size (clamped at render to the image's
    /// actual overflow, so a short banner can legitimately store values well
    /// past ±1).
    var zoom: Double
    var offsetX: Double
    var offsetY: Double
    /// The list row's own crop — the row is much shorter than the header, so
    /// it gets its own framing.
    var rowZoom: Double
    var rowOffsetX: Double
    var rowOffsetY: Double

    /// The default tape colour: masking-tape white.
    static let defaultTapeHex = "#F2EBDC"

    init(fontName: String? = nil, textColorHex: String? = nil,
         centered: Bool = false, tape: Bool = false, tapeColorHex: String? = nil,
         zoom: Double = 1, offsetX: Double = 0, offsetY: Double = 0,
         rowZoom: Double = 1, rowOffsetX: Double = 0, rowOffsetY: Double = 0) {
        self.fontName = fontName
        self.textColorHex = textColorHex
        self.centered = centered
        self.tape = tape
        self.tapeColorHex = tapeColorHex
        self.zoom = zoom
        self.offsetX = offsetX
        self.offsetY = offsetY
        self.rowZoom = rowZoom
        self.rowOffsetX = rowOffsetX
        self.rowOffsetY = rowOffsetY
    }

    private enum CodingKeys: String, CodingKey {
        case fontName, textColorHex, centered, tape, tapeColorHex
        case zoom, offsetX, offsetY, rowZoom, rowOffsetX, rowOffsetY
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fontName = try c.decodeIfPresent(String.self, forKey: .fontName)
        textColorHex = try c.decodeIfPresent(String.self, forKey: .textColorHex)
        centered = try c.decodeIfPresent(Bool.self, forKey: .centered) ?? false
        tape = try c.decodeIfPresent(Bool.self, forKey: .tape) ?? false
        tapeColorHex = try c.decodeIfPresent(String.self, forKey: .tapeColorHex)
        zoom = try c.decodeIfPresent(Double.self, forKey: .zoom) ?? 1
        offsetX = try c.decodeIfPresent(Double.self, forKey: .offsetX) ?? 0
        offsetY = try c.decodeIfPresent(Double.self, forKey: .offsetY) ?? 0
        rowZoom = try c.decodeIfPresent(Double.self, forKey: .rowZoom) ?? 1
        rowOffsetX = try c.decodeIfPresent(Double.self, forKey: .rowOffsetX) ?? 0
        rowOffsetY = try c.decodeIfPresent(Double.self, forKey: .rowOffsetY) ?? 0
    }
}

/// A user-created folder that groups library tracks. Deleting a folder never
/// deletes its tracks — they just return to the main library list. Folders can
/// nest (`parentID`); a folder that mirrors a directory in the local sync
/// folder is `isSynced` and remembers its directory as `syncedPath`.
struct Folder: Identifiable, Codable, Hashable {
    let id: UUID
    var name: String
    var dateCreated: Date
    /// True when the folder (and everything inside it) has been archived. Like a
    /// track's `isArchived`, this hides the folder from the main library and
    /// surfaces it in the Archive instead.
    var isArchived: Bool
    /// The folder this folder lives in, or nil at the root of the library.
    var parentID: UUID?
    /// True when the folder mirrors a directory inside a sync folder.
    var isSynced: Bool
    /// Which sync root the folder belongs to (only while `isSynced`).
    var syncRootID: UUID?
    /// Directory path relative to the sync root (only while `isSynced`).
    var syncedPath: String?
    /// True when the folder is a mixtape: its title draws over a cover-image
    /// banner and it can't contain subfolders.
    var isMixtape: Bool
    /// The mixtape's banner style (crop + font). Meaningful while `isMixtape`.
    var mixtape: MixtapeStyle
    /// Cover art for the folder, in `AppPaths.folderArtwork`. An album
    /// downloaded whole from a discography carries the release's cover here,
    /// and the Library's folder rows draw it as a thumbnail in place of the
    /// folder icon. App-local display metadata, exactly like a track's
    /// `artworkFileName` — never synced or exported, and quite separate from a
    /// mixtape's hand-framed `coverURL`.
    var artworkFileName: String?
    /// True when the folder is an **album**: it wears a square cover and its
    /// songs share it. A folder downloaded whole from a discography is one by
    /// construction (the release cover lands on it); any other folder becomes
    /// one through **Convert to Album**.
    var isAlbum: Bool
    /// The square cover the *user* assigned (`<folder-id>-cover.jpg`, also in
    /// `AppPaths.folderArtwork`). Kept apart from `artworkFileName` — the
    /// cover the download brought — so **Reset** can put that one back.
    var customArtworkFileName: String?
    /// The colour an album with no cover at all falls back to, as "#RRGGBB":
    /// a folder the user turned into an album before picking an image, or one
    /// whose custom art was reset with no downloaded cover to return to.
    var albumColorHex: String?

    init(id: UUID = UUID(), name: String, dateCreated: Date = Date(), isArchived: Bool = false,
         parentID: UUID? = nil, isSynced: Bool = false, syncRootID: UUID? = nil, syncedPath: String? = nil,
         isMixtape: Bool = false, mixtape: MixtapeStyle = MixtapeStyle(),
         artworkFileName: String? = nil, isAlbum: Bool = false,
         customArtworkFileName: String? = nil, albumColorHex: String? = nil) {
        self.id = id
        self.name = name
        self.dateCreated = dateCreated
        self.isArchived = isArchived
        self.parentID = parentID
        self.isSynced = isSynced
        self.syncRootID = syncRootID
        self.syncedPath = syncedPath
        self.isMixtape = isMixtape
        self.mixtape = mixtape
        self.artworkFileName = artworkFileName
        self.isAlbum = isAlbum
        self.customArtworkFileName = customArtworkFileName
        self.albumColorHex = albumColorHex
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, dateCreated, isArchived, parentID, isSynced, syncRootID, syncedPath, isMixtape, mixtape
        case artworkFileName, isAlbum, customArtworkFileName, albumColorHex
    }

    // Custom decode so folders.json saved before newer fields existed still loads.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        dateCreated = try c.decode(Date.self, forKey: .dateCreated)
        isArchived = try c.decodeIfPresent(Bool.self, forKey: .isArchived) ?? false
        parentID = try c.decodeIfPresent(UUID.self, forKey: .parentID)
        isSynced = try c.decodeIfPresent(Bool.self, forKey: .isSynced) ?? false
        syncRootID = try c.decodeIfPresent(UUID.self, forKey: .syncRootID)
        syncedPath = try c.decodeIfPresent(String.self, forKey: .syncedPath)
        isMixtape = try c.decodeIfPresent(Bool.self, forKey: .isMixtape) ?? false
        mixtape = try c.decodeIfPresent(MixtapeStyle.self, forKey: .mixtape) ?? MixtapeStyle()
        artworkFileName = try c.decodeIfPresent(String.self, forKey: .artworkFileName)
        // Albums predate the flag: every folder that already carried a
        // downloaded release cover was one, so a file saved before this reads
        // back as the album it always was.
        isAlbum = try c.decodeIfPresent(Bool.self, forKey: .isAlbum) ?? (artworkFileName != nil)
        customArtworkFileName = try c.decodeIfPresent(String.self, forKey: .customArtworkFileName)
        albumColorHex = try c.decodeIfPresent(String.self, forKey: .albumColorHex)
    }

    /// The synced folder's directory inside its root's app-local sync store
    /// (`Documents/Synced/<root-id>/…`), nil while unsynced. The matching
    /// directory in the replica (the user's sync folder) is maintained by the
    /// exporter.
    var syncedDirectoryURL: URL? {
        guard isSynced, let rootID = syncRootID, let path = syncedPath else { return nil }
        return AppPaths.syncLocalStore(for: rootID).appendingPathComponent(path, isDirectory: true)
    }

    /// Where this mixtape's cover image lives. Always app-local; a synced
    /// mixtape's `.mixtapedata/cover.jpg` in the replica is an exported copy.
    var coverURL: URL? {
        guard isMixtape else { return nil }
        return AppPaths.mixtapeCovers.appendingPathComponent("\(id.uuidString).jpg")
    }

    /// The downloaded cover art file, when the folder has one.
    var artworkFileURL: URL? {
        artworkFileName.map { AppPaths.folderArtwork.appendingPathComponent($0) }
    }

    /// The user-assigned square cover file, when one has been set.
    var customArtworkFileURL: URL? {
        customArtworkFileName.map { AppPaths.folderArtwork.appendingPathComponent($0) }
    }

    /// The cover file the folder actually shows: the user's pick first, then
    /// whatever the download brought.
    var coverArtworkFileName: String? { customArtworkFileName ?? artworkFileName }

    /// Where a hand-picked album cover is written — beside the downloaded one
    /// rather than over it, so a reset has something to go back to.
    static func customArtworkName(for id: UUID) -> String { "\(id.uuidString)-cover.jpg" }
}

/// One entry in the listening log behind the Library's **Recent** folder.
///
/// A *log*, not a set: the same track legitimately appears more than once
/// (you played it on Tuesday and again on Friday), so each play is its own
/// entry with its own identity. Only *consecutive* repeats are collapsed —
/// restarting the track you're already on, or an autoplay loop, shouldn't fill
/// the list with the same row.
struct RecentListen: Identifiable, Codable, Hashable {
    let id: UUID
    let trackID: UUID
    let date: Date

    init(id: UUID = UUID(), trackID: UUID, date: Date = Date()) {
        self.id = id
        self.trackID = trackID
        self.date = date
    }
}

/// One row of the Recent list: a logged play resolved against the live library.
/// Identified by the *entry*, not the track, so the same track listed twice is
/// two distinct rows.
struct RecentListenRow: Identifiable {
    let entry: RecentListen
    let track: Track

    var id: UUID { entry.id }
}

/// A single downloaded track stored in the library.
struct Track: Identifiable, Codable, Hashable {
    let id: UUID
    var title: String
    var artist: String
    /// File name only (relative to `AppPaths.documents`) so the library survives
    /// the sandbox path changing between installs.
    var fileName: String
    var sourceURL: String
    var duration: Double
    var dateAdded: Date
    var isArchived: Bool
    var kind: TrackKind
    /// Saved playhead in seconds; used to resume podcasts between sessions.
    var lastPosition: Double
    /// True if this is a video file (plays with picture); false for audio-only.
    var isVideo: Bool
    /// The folder this track lives in, or nil for the main library list.
    var folderID: UUID?
    /// True once playback of the track has been started at least once; tracks
    /// where this is false make up the Inbox.
    var hasBeenPlayed: Bool
    /// The title the track was downloaded with, recorded on first rename so
    /// "Reset to Original" can restore it. Nil while never renamed.
    var originalTitle: String?
    /// YouTube/yt-dlp chapter markers, in order. Empty when the source had none.
    var chapters: [Chapter]
    /// True when this track has been pushed to the Apple Watch for offline
    /// listening. The phone is the source of truth; the "Watch" virtual folder
    /// lists every track where this is set (see `LibraryStore.watchTracks`).
    var sentToWatch: Bool
    /// The saved album-art file in `AppPaths.artwork` (nil when none was ever
    /// fetched). Written best-effort after a download whose enqueue carried an
    /// artwork URL — Spotify-sourced tracks, mostly.
    var artworkFileName: String?
    /// The saved subtitle file in `AppPaths.subtitles` (nil when none was ever
    /// captured). Written best-effort after a **video** download, from the
    /// source's own English caption track — see `SubtitleFetcher`.
    var subtitleFileName: String?
    /// True when the track is mirrored to a sync folder. Its file lives in
    /// that root's app-local sync store (`Documents/Synced/<root-id>/…`) and
    /// `fileName` is a path relative to that store (it may contain directory
    /// components); the same relative path names its exported copy in the
    /// replica.
    var isSynced: Bool
    /// Which sync root the track belongs to (only while `isSynced`).
    var syncRootID: UUID?

    init(id: UUID = UUID(),
         title: String,
         artist: String = "Unknown",
         fileName: String,
         sourceURL: String,
         duration: Double = 0,
         dateAdded: Date = Date(),
         isArchived: Bool = false,
         kind: TrackKind = .song,
         lastPosition: Double = 0,
         isVideo: Bool = false,
         folderID: UUID? = nil,
         hasBeenPlayed: Bool = false,
         originalTitle: String? = nil,
         chapters: [Chapter] = [],
         sentToWatch: Bool = false,
         artworkFileName: String? = nil,
         subtitleFileName: String? = nil,
         isSynced: Bool = false,
         syncRootID: UUID? = nil) {
        self.id = id
        self.title = title
        self.artist = artist
        self.fileName = fileName
        self.sourceURL = sourceURL
        self.duration = duration
        self.dateAdded = dateAdded
        self.isArchived = isArchived
        self.kind = kind
        self.lastPosition = lastPosition
        self.isVideo = isVideo
        self.folderID = folderID
        self.hasBeenPlayed = hasBeenPlayed
        self.originalTitle = originalTitle
        self.chapters = chapters
        self.sentToWatch = sentToWatch
        self.artworkFileName = artworkFileName
        self.subtitleFileName = subtitleFileName
        self.isSynced = isSynced
        self.syncRootID = syncRootID
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, artist, fileName, sourceURL, duration, dateAdded, isArchived, kind, lastPosition, isVideo, folderID, hasBeenPlayed, originalTitle, chapters, sentToWatch, artworkFileName, subtitleFileName, isSynced, syncRootID
    }

    // Custom decode so libraries saved before these fields existed still load.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        artist = try c.decode(String.self, forKey: .artist)
        fileName = try c.decode(String.self, forKey: .fileName)
        sourceURL = try c.decode(String.self, forKey: .sourceURL)
        duration = try c.decode(Double.self, forKey: .duration)
        dateAdded = try c.decode(Date.self, forKey: .dateAdded)
        isArchived = try c.decodeIfPresent(Bool.self, forKey: .isArchived) ?? false
        kind = try c.decodeIfPresent(TrackKind.self, forKey: .kind) ?? .song
        lastPosition = try c.decodeIfPresent(Double.self, forKey: .lastPosition) ?? 0
        isVideo = try c.decodeIfPresent(Bool.self, forKey: .isVideo) ?? false
        folderID = try c.decodeIfPresent(UUID.self, forKey: .folderID)
        hasBeenPlayed = try c.decodeIfPresent(Bool.self, forKey: .hasBeenPlayed) ?? false
        originalTitle = try c.decodeIfPresent(String.self, forKey: .originalTitle)
        chapters = try c.decodeIfPresent([Chapter].self, forKey: .chapters) ?? []
        sentToWatch = try c.decodeIfPresent(Bool.self, forKey: .sentToWatch) ?? false
        artworkFileName = try c.decodeIfPresent(String.self, forKey: .artworkFileName)
        subtitleFileName = try c.decodeIfPresent(String.self, forKey: .subtitleFileName)
        isSynced = try c.decodeIfPresent(Bool.self, forKey: .isSynced) ?? false
        syncRootID = try c.decodeIfPresent(UUID.self, forKey: .syncRootID)
    }

    /// Absolute on-disk location resolved at access time. A synced track lives
    /// in its root's app-local sync store (`Documents/Synced/<root-id>/…`) —
    /// never in the user's sync folder itself, whose files may be cloud
    /// placeholders.
    var fileURL: URL {
        if isSynced, let rootID = syncRootID {
            return AppPaths.syncLocalStore(for: rootID).appendingPathComponent(fileName)
        }
        return AppPaths.documents.appendingPathComponent(fileName)
    }

    /// The track's saved album art on disk, nil when none was ever fetched.
    var artworkFileURL: URL? {
        artworkFileName.map { AppPaths.artwork.appendingPathComponent($0) }
    }

    /// The track's saved subtitle file on disk, nil when none was captured.
    var subtitleFileURL: URL? {
        subtitleFileName.map { AppPaths.subtitles.appendingPathComponent($0) }
    }

    /// On-disk size in bytes (0 when the file is missing/unreadable).
    var fileSizeBytes: Int {
        (try? FileManager.default.attributesOfItem(atPath: fileURL.path))?[.size] as? Int ?? 0
    }

    /// On-disk size in KB (0 when the file is missing/unreadable); for logs/UI.
    var fileSizeKB: Int { fileSizeBytes / 1024 }

    /// True when the track carries chapter markers worth surfacing.
    var hasChapters: Bool { chapters.count > 1 }

    /// The artist this track can be looked up by — its own, unless that's
    /// blank or the "Unknown" placeholder every download starts with. It's
    /// what decides whether a row prints an artist line and whether the
    /// touch-and-hold menu can offer their discography.
    var namedArtist: String? {
        let trimmed = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.lowercased() != "unknown" else { return nil }
        return trimmed
    }

    /// The media category autoplay keeps to when advancing through a list.
    var playbackCategory: PlaybackCategory {
        if isVideo { return .video }
        return kind == .podcast ? .podcast : .song
    }

    /// Whether the track resumes from its saved playhead instead of starting
    /// over. Podcasts and videos remember where you left off; songs always
    /// start at 0. (Gates position save/restore and the library progress bar.)
    var remembersPosition: Bool {
        playbackCategory == .podcast || playbackCategory == .video
    }
}

extension String {
    /// A filesystem-safe version of the string suitable for a file name:
    /// path-illegal and control characters removed, whitespace collapsed, and
    /// trimmed to `maxLength` characters. Falls back to "audio" if empty.
    func sanitizedFileName(maxLength: Int = 50) -> String {
        let illegal = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        var cleaned = components(separatedBy: illegal).joined(separator: " ")
        cleaned = cleaned
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if cleaned.count > maxLength {
            cleaned = String(cleaned.prefix(maxLength))
        }
        // Trailing dots/spaces are problematic in file names.
        cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return cleaned.isEmpty ? "audio" : cleaned
    }
}

extension String {
    /// Pads the string on the left with `pad` until it's at least `width` long.
    func leftPadded(to width: Int, with pad: Character) -> String {
        count >= width ? self : String(repeating: pad, count: width - count) + self
    }
}

extension Double {
    /// Formats a number of seconds as `m:ss` (or `h:mm:ss`).
    var asPlaybackTime: String {
        guard isFinite, self >= 0 else { return "0:00" }
        let total = Int(self.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }
}
