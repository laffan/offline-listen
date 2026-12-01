import Foundation
import AVFoundation

/// Persists the list of downloaded tracks to a JSON index in Documents and owns
/// the lifecycle of the underlying audio files.
@MainActor
final class LibraryStore: ObservableObject {
    @Published private(set) var tracks: [Track] = [] {
        didSet { invalidateTrackDerived() }
    }
    @Published private(set) var folders: [Folder] = [] {
        didSet { invalidateFolderDerived() }
    }
    /// The listening log behind the **Recent** folder, newest first. Persisted
    /// separately from the library (`recents.json`) — it's a record of
    /// behaviour, not of what's on disk.
    @Published private(set) var recentListens: [RecentListen] = []
    /// The tracks in the Recent tab's **Pinned** list, newest
    /// pin first (`recent-pins.json`). Unlike the log this is a *set*: a track
    /// is pinned or it isn't, however many times you've played it.
    @Published private(set) var pinnedRecentIDs: [UUID] = []
    /// When each track was last played (`last-played.json`) — the measure the
    /// **Ignored** list sorts by. Not published: it changes only as a track
    /// starts, which writes the log in the same breath, and the log is.
    private var lastPlayedDates: [UUID: Date] = [:]
    /// The videos watched to the end (`watched-videos.json`) — the video
    /// library's **Watched** section. Set when a video plays out, or its saved
    /// playhead reaches the last couple of percent; cleared by hand.
    @Published private(set) var watchedVideoIDs: Set<UUID> = []
    /// Bumped whenever a mixtape cover image is (re)written, so views that
    /// render covers from disk know to reload even when the style is unchanged.
    @Published private(set) var coverRevision = 0
    /// How the library's folder list is ordered. Persisted so the choice sticks
    /// across launches.
    @Published var folderSort: FolderSort = .userOrder {
        didSet {
            guard folderSort != oldValue else { return }
            UserDefaults.standard.set(folderSort.rawValue, forKey: Self.folderSortKey)
        }
    }
    /// Whether the Folders tab draws one list or the cover view (albums as a
    /// grid, then mixtapes, then plain folders). Persisted like the sort — a
    /// display choice, so it sticks across launches and changes nothing else.
    @Published var folderViewMode: FolderViewMode = .list {
        didSet {
            guard folderViewMode != oldValue else { return }
            UserDefaults.standard.set(folderViewMode.rawValue, forKey: Self.folderViewModeKey)
        }
    }

    /// Purely cosmetic: when on, the folders that mirror a sync folder are
    /// collected under a single "Synced" row at the root of the library's
    /// folder list instead of sitting among the user's own folders. Nothing
    /// moves on disk and no folder's `parentID` changes — it's a display
    /// grouping, so it can be flipped either way at any time.
    @Published var groupSyncedFolders: Bool = false {
        didSet {
            guard groupSyncedFolders != oldValue else { return }
            UserDefaults.standard.set(groupSyncedFolders, forKey: Self.groupSyncedKey)
        }
    }

    private static let folderSortKey = "folderSort"
    private static let folderViewModeKey = "folderViewMode"
    static let groupSyncedKey = "groupSyncedFolders"

    /// Set by `LocalSyncStore`: receives a `SyncOp` (with the sync root it
    /// applies to) for every in-app change to synced content, so the change is
    /// written through to that sync folder (immediately, or later if it's
    /// unreachable). Local file operations never wait on it — the replica
    /// catches up.
    var syncExporter: ((SyncOp, UUID) -> Void)?

    private func exportOp(_ op: SyncOp, rootID: UUID?) {
        guard let rootID else { return }
        syncExporter?(op, rootID)
    }

    // MARK: - Derived state (caches)
    //
    // Every screen reads these dozens of times per render pass — a track row
    // asks whether its folder is archived, a folder row asks how many tracks it
    // holds, search asks both for each of hundreds of tracks. Computed from
    // scratch each time they were quadratic in the library's size, which is what
    // made search take seconds to respond on a few hundred tracks. They're
    // memoized instead and thrown away whenever `tracks`/`folders` change, so
    // the answers can never go stale.

    private var cachedArchivedFolderIDs: Set<UUID>?
    private var cachedActiveTracks: [Track]?
    private var cachedAddedTracks: [Track]?
    private var cachedTrackIndexByID: [UUID: Int]?
    private var cachedFolderTrackCounts: [UUID: Int]?
    private var cachedTracksByFolder: [UUID: [Track]]?
    private var cachedFolderArtists: [UUID: String]?
    private var cachedSearchKeys: [UUID: String]?
    private var cachedTrackIDsBySource: [String: UUID]?
    /// The Recently Played folder order, and the log state it was built from.
    private var cachedLastPlayed: [UUID: Date]?
    private var cachedLastPlayedStamp: String?

    private func invalidateTrackDerived() {
        cachedActiveTracks = nil
        cachedAddedTracks = nil
        cachedTrackIndexByID = nil
        cachedFolderTrackCounts = nil
        cachedTracksByFolder = nil
        cachedFolderArtists = nil
        cachedSearchKeys = nil
        cachedTrackIDsBySource = nil
        // A track moving folders changes which folder a logged play belongs to.
        cachedLastPlayed = nil
    }

    private func invalidateFolderDerived() {
        cachedArchivedFolderIDs = nil
        // Which tracks are active depends on which folders are archived.
        cachedActiveTracks = nil
        cachedAddedTracks = nil
    }

    /// Every folder id that is archived, directly or by inheritance — the
    /// closure of `isArchived` over the parent links, computed in one pass.
    private var archivedFolderIDs: Set<UUID> {
        if let cached = cachedArchivedFolderIDs { return cached }
        var archived = Set(folders.filter(\.isArchived).map(\.id))
        var childIDs: [UUID: [UUID]] = [:]
        for folder in folders {
            guard let parentID = folder.parentID else { continue }
            childIDs[parentID, default: []].append(folder.id)
        }
        var frontier = Array(archived)
        while let id = frontier.popLast() {
            for child in childIDs[id] ?? [] where archived.insert(child).inserted {
                frontier.append(child)
            }
        }
        cachedArchivedFolderIDs = archived
        return archived
    }

    /// True when a folder — or any of its ancestors — has been archived, so the
    /// whole subtree hides from the main library.
    func folderArchived(_ folderID: UUID?) -> Bool {
        guard let folderID else { return false }
        return archivedFolderIDs.contains(folderID)
    }

    /// A track by id, without a linear scan — the lookup behind the Recent log,
    /// the "is this playing here?" row checks, and the Browse play buttons.
    func track(withID id: UUID) -> Track? {
        if cachedTrackIndexByID == nil {
            var index: [UUID: Int] = Dictionary(minimumCapacity: tracks.count)
            for (offset, track) in tracks.enumerated() { index[track.id] = offset }
            cachedTrackIndexByID = index
        }
        guard let offset = cachedTrackIndexByID?[id], tracks.indices.contains(offset) else { return nil }
        return tracks[offset]
    }

    /// How many active tracks a folder holds — what every folder row shows.
    /// Counted for all folders at once rather than filtering the library per row.
    func trackCount(in folderID: UUID) -> Int {
        if cachedFolderTrackCounts == nil {
            var counts: [UUID: Int] = [:]
            for track in tracks where !track.isArchived {
                guard let id = track.folderID else { continue }
                counts[id, default: 0] += 1
            }
            cachedFolderTrackCounts = counts
        }
        return cachedFolderTrackCounts?[folderID] ?? 0
    }

    /// The artist a folder belongs to — the one every track in it credits. An
    /// album pulled down whole from a discography is exactly that, so its row
    /// can print the artist under the album title, and its screen offers the
    /// **Discography** button; a folder of unrelated songs agrees on nobody and
    /// gets neither.
    ///
    /// "Agrees" is read the way a record's credits actually vary, not as
    /// string equality (see `commonArtist`): a single "feat." or a "Prince and
    /// the Revolution" among a dozen "Prince"s used to take the button away
    /// from a perfectly good album.
    ///
    /// Derived from the tracks rather than stored on the folder, so it follows
    /// an Edit Metadata or Edit Album fix the moment it's saved (the cache goes
    /// with any change to `tracks`), and an album assembled by hand earns it
    /// too. Computed for every folder in one pass and memoized beside the
    /// counts — the folder list asks per row, per redraw.
    func folderArtist(of folderID: UUID) -> String? {
        if cachedFolderArtists == nil {
            var credits: [UUID: [String]] = [:]
            for track in tracks where !track.isArchived {
                guard let id = track.folderID else { continue }
                credits[id, default: []].append(track.artist)
            }
            var byFolder: [UUID: String] = [:]
            for (id, folderCredits) in credits {
                if let artist = Self.commonArtist(of: folderCredits) {
                    byFolder[id] = artist
                }
            }
            cachedFolderArtists = byFolder
        }
        return cachedFolderArtists?[folderID]
    }

    /// The artist every one of `credits` names, or nil when they don't share
    /// one — or when any of them names nobody ("Unknown", the placeholder a
    /// download starts with, or blank).
    ///
    /// Exact agreement, ignoring case, accents and stray spacing, comes first
    /// and answers with the credit as written. Failing that, each credit is
    /// broken into the names in it — "A feat. B", "A & B", "A, B", "A x B",
    /// "A with B" all credit A — and the first name of the first credit that
    /// every other credit also contains is the answer. A duo whose name has an
    /// "&" in it survives that, since the whole credit is always one of the
    /// candidates and is tried first.
    nonisolated static func commonArtist(of credits: [String]) -> String? {
        var cleaned: [String] = []
        for credit in credits {
            let artist = credit.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !artist.isEmpty, artist.lowercased() != "unknown" else { return nil }
            cleaned.append(artist)
        }
        guard let first = cleaned.first else { return nil }
        let firstKey = artistKey(first)
        if cleaned.allSatisfy({ artistKey($0) == firstKey }) { return first }

        let nameKeys = cleaned.map { Set(artistNames(in: $0).map(artistKey)) }
        for name in artistNames(in: first) {
            let key = artistKey(name)
            if nameKeys.allSatisfy({ $0.contains(key) }) { return name }
        }
        return nil
    }

    /// What two spellings of one artist have in common: no case, no accents,
    /// single spaces.
    nonisolated static func artistKey(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    /// The names a credit is made of, most inclusive first: the whole credit,
    /// then what comes before any "feat."/"ft."/"featuring", then each name
    /// once the joiners ("&", ",", "x", "and", "with", "/") are split apart.
    nonisolated static func artistNames(in credit: String) -> [String] {
        let delimiter = "\u{1F}"
        func splitting(_ text: String, on separators: [String]) -> [String] {
            var marked = text
            for separator in separators {
                marked = marked.replacingOccurrences(of: separator, with: delimiter,
                                                     options: .caseInsensitive)
            }
            return marked.components(separatedBy: delimiter)
                .map { $0.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "()[]"))) }
                .filter { !$0.isEmpty }
        }
        let featuring = [" feat. ", " feat ", " ft. ", " ft ", " featuring ",
                         "(feat. ", "(feat ", "(ft. ", "(ft ", "[feat. ", "[ft. "]
        let joiners = [" & ", ", ", " x ", " × ", " and ", " with ", " / ", " + "]
        var names = [credit]
        if let primary = splitting(credit, on: featuring).first { names.append(primary) }
        names += splitting(credit, on: featuring + joiners)
        // Keep the order, drop repeats.
        var seen: Set<String> = []
        return names.filter { seen.insert(artistKey($0)).inserted }
    }

    /// The artist an album's **Edit** sheet offers to standardize on: the one
    /// its tracks agree on, or failing that the credit most of them carry.
    func suggestedArtist(of folderID: UUID) -> String {
        if let agreed = folderArtist(of: folderID) { return agreed }
        var counts: [String: Int] = [:]
        for track in tracks(in: folderID) {
            let artist = track.artist.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !artist.isEmpty, artist.lowercased() != "unknown" else { continue }
            counts[artist, default: 0] += 1
        }
        return counts.max { $0.value < $1.value || ($0.value == $1.value && $0.key > $1.key) }?.key ?? ""
    }

    /// True when `trackID` is an active member of `folderID` — the check that
    /// lights a folder row up while something inside it plays.
    func folder(_ folderID: UUID, contains trackID: UUID?) -> Bool {
        guard let trackID, let track = self.track(withID: trackID) else { return false }
        return track.folderID == folderID && !track.isArchived
    }

    /// Folders the user has archived (directly or via an ancestor) are hidden
    /// from the main library.
    var activeFolders: [Folder] { folders.filter { !folderArchived($0.id) } }
    /// Directly-archived folders, surfaced inside the Archive. (Their
    /// descendants ride along and are reached by opening them there.)
    var archivedFolders: [Folder] { folders.filter { $0.isArchived } }

    /// Active folders in the order the library should display them: the user's
    /// hand-set drag order, or alphabetically by name. With the "Synced"
    /// grouping on, the synced roots are lifted out into their own row.
    var displayedFolders: [Folder] {
        sorted(activeFolders.filter { $0.parentID == nil && !isGroupedUnderSynced($0) })
    }

    /// The synced folders the "Synced" row collects: every root-level folder
    /// that mirrors a sync folder's directory, in display order. (Synced
    /// folders always sit at the root — the synced tree mirrors the sync
    /// folder, so they're never filed inside a user folder.)
    var syncedRootFolders: [Folder] {
        sorted(activeFolders.filter { $0.parentID == nil && $0.isSynced })
    }

    /// True when the folder is one the "Synced" row has taken over listing.
    private func isGroupedUnderSynced(_ folder: Folder) -> Bool {
        groupSyncedFolders && folder.isSynced && folder.parentID == nil
    }

    /// A folder's active subfolders, in display order.
    func childFolders(of folderID: UUID) -> [Folder] {
        sorted(activeFolders.filter { $0.parentID == folderID })
    }

    /// True when the folder contains subfolders (which bars it from becoming a
    /// mixtape — mixtapes can't contain folders).
    func hasSubfolders(_ folderID: UUID) -> Bool {
        folders.contains { $0.parentID == folderID }
    }

    func folder(withID id: UUID) -> Folder? {
        folders.first { $0.id == id }
    }

    private func sorted(_ list: [Folder]) -> [Folder] {
        switch folderSort {
        case .userOrder:
            return list
        case .name:
            return list.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        case .recentlyPlayed:
            let played = lastPlayedByFolder
            return list.sorted { a, b in
                switch (played[a.id], played[b.id]) {
                case let (dateA?, dateB?): return dateA > dateB
                // Anything that has been played outranks everything that
                // hasn't; the unplayed tail keeps to name order so it doesn't
                // look shuffled.
                case (_?, nil): return true
                case (nil, _?): return false
                default: return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
                }
            }
        }
    }

    /// Folder id → when something was last played out of it, walked once over
    /// the listening log rather than once per folder. Memoized against the
    /// log's own length and newest entry, since that's all that can change it.
    private var lastPlayedByFolder: [UUID: Date] {
        let stamp = "\(recentListens.count)|\(recentListens.first?.id.uuidString ?? "")"
        if let cached = cachedLastPlayed, cachedLastPlayedStamp == stamp { return cached }
        var result: [UUID: Date] = [:]
        // Newest first, so the first sighting of a folder is its latest play.
        for entry in recentListens {
            guard let folderID = track(withID: entry.trackID)?.folderID,
                  result[folderID] == nil else { continue }
            result[folderID] = entry.date
        }
        cachedLastPlayed = result
        cachedLastPlayedStamp = stamp
        return result
    }

    var activeTracks: [Track] {
        if let cached = cachedActiveTracks { return cached }
        let archived = archivedFolderIDs
        let value = tracks.filter { track in
            !track.isArchived && !(track.folderID.map { archived.contains($0) } ?? false)
        }
        cachedActiveTracks = value
        return value
    }
    /// The Recent tab's **Added** list: every active audio track, newest
    /// download first. Sorted on `dateAdded` rather than the array's order,
    /// because the two disagree — a download inserts at the top, a sync import
    /// appends at the bottom, and reordering a folder moves tracks wholesale.
    /// Videos are left out; the video library already lists them by arrival.
    var addedTracks: [Track] {
        if let cached = cachedAddedTracks { return cached }
        let value = activeTracks.filter { !$0.isVideo }.sorted { $0.dateAdded > $1.dateAdded }
        cachedAddedTracks = value
        return value
    }

    /// Individually-archived loose tracks (not those merely living in an
    /// archived folder, which are reached by opening the folder in the Archive).
    var archivedTracks: [Track] { tracks.filter { $0.isArchived } }
    /// Active tracks not assigned to any folder — the main library list.
    var unfiledActiveTracks: [Track] { activeTracks.filter { $0.folderID == nil } }

    /// Every mixtape, **the one added to most recently first**.
    ///
    /// The order a "which mixtape?" list wants: the tape you are filling is
    /// overwhelmingly the tape you are about to fill again, and having it at
    /// the top is the difference between one tap and a scroll through everything
    /// you have ever made.
    ///
    /// "Added to" is the newest `dateAdded` among the tracks it holds. A
    /// mixtape with nothing in it yet has no such date and falls back to when
    /// it was *made*, which is the same question asked of an empty tape; ties
    /// (two empty ones from the same moment) settle by name so the list never
    /// shuffles itself between redraws.
    var mixtapesByRecentAddition: [Folder] {
        let mixtapes = activeFolders.filter { $0.isMixtape }
        guard !mixtapes.isEmpty else { return [] }
        var lastAdded: [UUID: Date] = [:]
        for track in activeTracks {
            guard let id = track.folderID else { continue }
            if let known = lastAdded[id], known >= track.dateAdded { continue }
            lastAdded[id] = track.dateAdded
        }
        return mixtapes.sorted { left, right in
            let leftDate = lastAdded[left.id] ?? left.dateCreated
            let rightDate = lastAdded[right.id] ?? right.dateCreated
            if leftDate != rightDate { return leftDate > rightDate }
            return left.name.localizedCaseInsensitiveCompare(right.name) == .orderedAscending
        }
    }
    /// How many songs the **Random** tab deals.
    static let randomListSize = 50

    /// The Library's **Random** tab: `count` active songs picked at random —
    /// songs only, since a podcast or a video dropped into a shuffle of music
    /// is an interruption rather than a pick. Not memoized, unlike the other
    /// derived lists: a different answer each time is the point, and the tab
    /// holds on to the hand it was dealt rather than asking again on redraw.
    func randomSongs(count: Int) -> [Track] {
        Array(activeTracks.filter { $0.playbackCategory == .song }.shuffled().prefix(count))
    }

    /// The **Recent** folder: one row per logged play, newest first, resolved
    /// against the live library so a deleted track simply drops out. Repeats
    /// are kept (it's a log of listening, not a set of tracks) — each entry
    /// carries its own id, so the list can show the same track twice.
    var recentListenEntries: [RecentListenRow] {
        recentListens.compactMap { entry in
            guard let track = self.track(withID: entry.trackID) else { return nil }
            return RecentListenRow(entry: entry, track: track)
        }
    }

    /// The distinct tracks behind the Recent list, in first-heard-most-recently
    /// order — the playback queue for that screen (a queue with the same track
    /// twice would confuse next/previous).
    var recentTracks: [Track] {
        var seen = Set<UUID>()
        return recentListenEntries.compactMap { seen.insert($0.track.id).inserted ? $0.track : nil }
    }

    /// The Recent tab's **Pinned** list, newest pin first,
    /// resolved against the live library — so a pinned track that's since been
    /// deleted simply drops out, exactly as it does from the log. It doubles as
    /// that folder's playback queue: tap a row and the pinned set plays on in
    /// list order, the way any curated folder does.
    var pinnedRecentTracks: [Track] {
        pinnedRecentIDs.compactMap { track(withID: $0) }
    }

    // MARK: - Search

    /// Normalizes text for matching: case- and diacritic-insensitive, so
    /// "beyonce" still finds "Beyoncé".
    ///
    /// Folding once, up front, is the whole trick. `localizedStandardContains`
    /// re-derives the same collation on *every* comparison, which for a library
    /// of a few hundred tracks (title + artist, re-run for each keystroke and
    /// again for each rendered row) added up to seconds of stalling before the
    /// first results appeared. Both sides are folded here instead, and the
    /// comparison itself is a plain literal substring search.
    private static func searchKey(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                     locale: nil)
    }

    /// Folded "title artist" haystack per track, rebuilt only when the library
    /// itself changes.
    private var searchKeys: [UUID: String] {
        if let cached = cachedSearchKeys { return cached }
        var keys: [UUID: String] = Dictionary(minimumCapacity: tracks.count)
        for track in tracks {
            keys[track.id] = Self.searchKey("\(track.title) \(track.artist)")
        }
        cachedSearchKeys = keys
        return keys
    }

    /// Active tracks whose title or artist matches `query` — the Library's
    /// search. Unlike the main list this reaches **into folders**, since
    /// "where did I put that track" is the question search exists to answer.
    func searchTracks(matching query: String) -> [Track] {
        let needle = Self.searchKey(query.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !needle.isEmpty else { return [] }
        let keys = searchKeys
        return activeTracks.filter { track in
            guard let haystack = keys[track.id] else { return false }
            return haystack.range(of: needle, options: .literal) != nil
        }
    }

    /// Non-archived folders whose name matches `query`, so search can offer the
    /// folder itself alongside the tracks inside it.
    func searchFolders(matching query: String) -> [Folder] {
        let needle = Self.searchKey(query.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !needle.isEmpty else { return [] }
        return folders.filter {
            !$0.isArchived && Self.searchKey($0.name).range(of: needle, options: .literal) != nil
        }
    }

    /// The library track a link produced, if any — keyed by YouTube video id
    /// (falling back to the URL itself) so a Browse row can play what it
    /// downloaded, whatever URL shape the source handed over.
    func track(forSourceURL url: String) -> Track? {
        let key = Self.sourceKey(url)
        guard !key.isEmpty else { return nil }
        if cachedTrackIDsBySource == nil {
            var index: [String: UUID] = Dictionary(minimumCapacity: tracks.count)
            // Newest first (the library inserts at the top), so a re-download
            // resolves to the copy the user just made.
            for track in tracks.reversed() where !track.sourceURL.isEmpty {
                index[Self.sourceKey(track.sourceURL)] = track.id
            }
            cachedTrackIDsBySource = index
        }
        guard let id = cachedTrackIDsBySource?[key] else { return nil }
        return self.track(withID: id)
    }

    private static func sourceKey(_ url: String) -> String {
        guard let parsed = URL(string: url),
              let videoID = YouTubeKitExtractor.videoID(from: parsed) else { return url }
        return videoID
    }

    /// Tracks pushed to the Apple Watch — the "Watch" virtual folder. Like the
    /// Inbox, these still live wherever they normally do in the library; this is
    /// just a filtered view for managing what's on the watch.
    var watchTracks: [Track] { activeTracks.filter { $0.sentToWatch } }

    /// Active tracks in a folder, in library order (which doubles as the
    /// folder's user-set order; see `moveTracks(in:fromOffsets:toOffset:)`).
    ///
    /// Grouped for every folder in one pass and memoized beside the counts:
    /// the Folders tab's cover view asks per album, per redraw (each one needs
    /// its tracks to work out the artwork they share), and filtering the whole
    /// library per cell would be quadratic in the library's size.
    func tracks(in folderID: UUID) -> [Track] {
        if cachedTracksByFolder == nil {
            var grouped: [UUID: [Track]] = [:]
            for track in tracks where !track.isArchived {
                guard let id = track.folderID else { continue }
                grouped[id, default: []].append(track)
            }
            cachedTracksByFolder = grouped
        }
        return cachedTracksByFolder?[folderID] ?? []
    }

    /// Set once the library has been swept for doubled durations recorded
    /// before `MediaDuration` existed. Versioned, so a later correction can
    /// ask for the sweep again.
    private static let durationsRecheckedKey = "durationsRechecked.v1"

    init() {
        if let raw = UserDefaults.standard.string(forKey: Self.folderSortKey),
           let sort = FolderSort(rawValue: raw) {
            folderSort = sort
        }
        if let raw = UserDefaults.standard.string(forKey: Self.folderViewModeKey),
           let mode = FolderViewMode(rawValue: raw) {
            folderViewMode = mode
        }
        groupSyncedFolders = UserDefaults.standard.bool(forKey: Self.groupSyncedKey)
        load()
        recheckDurationsIfNeeded()
    }

    func load() {
        loadRecents()
        loadRecentPins()
        loadLastPlayed()
        loadWatchedVideos()
        defer {
            loadFolders()
            // Not in `loadRecents`: the log is only ids, and resolving them
            // into the titles the widget shows needs the tracks, which are
            // decoded below it.
            WidgetBridge.publishSongs(from: self)
        }
        guard let data = try? Data(contentsOf: AppPaths.libraryIndex) else {
            tracks = []
            return
        }
        do {
            tracks = try JSONDecoder().decode([Track].self, from: data)
        } catch {
            print("[LibraryStore] failed to decode index: \(error)")
            tracks = []
        }
    }

    // MARK: - Recent listens

    /// How many plays the log keeps. Generous enough to scroll back through a
    /// few weeks, bounded so the file can't grow forever.
    private static let recentListenLimit = 200

    private func loadRecents() {
        guard let data = try? Data(contentsOf: AppPaths.recentListens) else { return }
        do {
            recentListens = try JSONDecoder().decode([RecentListen].self, from: data)
        } catch {
            print("[LibraryStore] failed to decode recents: \(error)")
            recentListens = []
        }
    }

    private func saveRecents() {
        do {
            let data = try JSONEncoder().encode(recentListens)
            try data.write(to: AppPaths.recentListens, options: .atomic)
        } catch {
            print("[LibraryStore] failed to save recents: \(error)")
        }
        // Every change to the log funnels through here, so this is the one
        // place the home-screen widget's song rows need to be republished from.
        WidgetBridge.publishSongs(from: self)
    }

    /// Logs a play for the Recent folder. Called the moment playback *starts*
    /// — a track doesn't have to finish to count as listened to. A repeat of
    /// whatever is already at the top is ignored, so restarting the current
    /// track (or an autoplay that circles back to it) doesn't stack identical
    /// rows; a repeat with anything in between is kept, because that really is
    /// a separate listen.
    func recordListen(_ trackID: UUID) {
        // The date moves on every start, repeat or not: restarting a track is
        // still hearing it.
        lastPlayedDates[trackID] = Date()
        saveLastPlayed()
        guard recentListens.first?.trackID != trackID else { return }
        recentListens.insert(RecentListen(trackID: trackID), at: 0)
        if recentListens.count > Self.recentListenLimit {
            recentListens.removeLast(recentListens.count - Self.recentListenLimit)
        }
        saveRecents()
    }

    /// Removes one logged play (the Recent list's swipe action).
    func removeRecentListen(_ id: UUID) {
        guard let index = recentListens.firstIndex(where: { $0.id == id }) else { return }
        recentListens.remove(at: index)
        saveRecents()
    }

    /// Empties the listening log. Deletes nothing — Recent is a view of what
    /// you played, not a place tracks live — and leaves the pinned folder
    /// alone: what you pinned is what you meant to keep hold of.
    func clearRecentListens() {
        guard !recentListens.isEmpty else { return }
        recentListens.removeAll()
        saveRecents()
        appLog("Cleared the Recent listening log.", category: "Library")
    }

    // MARK: - Last played, and the Ignored list

    /// How many songs the Recent tab's **Ignored** list shows.
    static let ignoredListSize = 50

    /// Reads the dates, then fills in any the log knows and the file doesn't —
    /// which on the first launch with this file is all of them, so the list
    /// isn't blank for the songs you've played lately. The log only reaches
    /// back 200 plays; a song played before that and since fallen out of it
    /// has no date, and is measured from its arrival instead (see
    /// `ignoredSongs`).
    private func loadLastPlayed() {
        if let data = try? Data(contentsOf: AppPaths.lastPlayed) {
            do {
                lastPlayedDates = try JSONDecoder().decode([UUID: Date].self, from: data)
            } catch {
                print("[LibraryStore] failed to decode last-played dates: \(error)")
            }
        }
        var filled = false
        for entry in recentListens {
            if let known = lastPlayedDates[entry.trackID], known >= entry.date { continue }
            lastPlayedDates[entry.trackID] = entry.date
            filled = true
        }
        if filled { saveLastPlayed() }
    }

    private func saveLastPlayed() {
        do {
            let data = try JSONEncoder().encode(lastPlayedDates)
            try data.write(to: AppPaths.lastPlayed, options: .atomic)
        } catch {
            print("[LibraryStore] failed to save last-played dates: \(error)")
        }
    }

    /// When the track was last played, if that's known.
    func lastPlayed(_ trackID: UUID) -> Date? {
        lastPlayedDates[trackID]
    }

    // MARK: - Watched videos

    func isWatched(_ trackID: UUID) -> Bool {
        watchedVideoIDs.contains(trackID)
    }

    /// Files a video under **Watched**, or takes it back out. Starting a
    /// watched video again leaves it there — seeing something twice doesn't
    /// unsee it — so the way back is the cell's menu.
    func setWatched(_ trackID: UUID, _ watched: Bool) {
        let changed = watched
            ? watchedVideoIDs.insert(trackID).inserted
            : watchedVideoIDs.remove(trackID) != nil
        guard changed else { return }
        saveWatchedVideos()
    }

    private func loadWatchedVideos() {
        guard let data = try? Data(contentsOf: AppPaths.watchedVideos) else { return }
        do {
            watchedVideoIDs = try JSONDecoder().decode(Set<UUID>.self, from: data)
        } catch {
            print("[LibraryStore] failed to decode watched videos: \(error)")
        }
    }

    private func saveWatchedVideos() {
        do {
            let data = try JSONEncoder().encode(watchedVideoIDs)
            try data.write(to: AppPaths.watchedVideos, options: .atomic)
        } catch {
            print("[LibraryStore] failed to save watched videos: \(error)")
        }
    }

    /// The Recent tab's **Ignored** list: the `count` active songs that have
    /// gone longest without being played, longest first.
    ///
    /// A song is measured from its last play, or — if it has never been played,
    /// or was played too long ago for anything to have recorded when — from
    /// when it arrived: either way, that's how long it has sat unheard. Songs
    /// only, as in the Random tab; a podcast you haven't got to is a backlog,
    /// not a song you've forgotten. Not memoized: the tab takes a snapshot of
    /// it per visit rather than reading it on every redraw.
    func ignoredSongs(count: Int) -> [Track] {
        let songs = activeTracks.filter { $0.playbackCategory == .song }
        let keyed = songs.map { (track: $0, since: lastPlayedDates[$0.id] ?? $0.dateAdded) }
        return keyed.sorted { left, right in
            if left.since != right.since { return left.since < right.since }
            return left.track.title.localizedCaseInsensitiveCompare(right.track.title) == .orderedAscending
        }
        .prefix(count)
        .map { $0.track }
    }

    // MARK: - The Recent tab's Pinned list

    /// How many tracks the pinned folder holds. Hand-curated a swipe at a time,
    /// so it's a bound on the file rather than a limit anyone should meet.
    private static let pinnedRecentLimit = 200

    private func loadRecentPins() {
        guard let data = try? Data(contentsOf: AppPaths.recentPins) else { return }
        do {
            // Deduped on the way in, not merely on the way out. The pinned
            // folder is a *set*, and `pinnedRecentTracks` resolves each id to a
            // `Track` — so a file that somehow carried an id twice would hand
            // `ForEach` two rows claiming the same identity, which is a `List`
            // that cannot diff itself. Cheap to make impossible here.
            var seen = Set<UUID>()
            pinnedRecentIDs = try JSONDecoder().decode([UUID].self, from: data)
                .filter { seen.insert($0).inserted }
        } catch {
            print("[LibraryStore] failed to decode recent pins: \(error)")
            pinnedRecentIDs = []
        }
    }

    private func saveRecentPins() {
        do {
            let data = try JSONEncoder().encode(pinnedRecentIDs)
            try data.write(to: AppPaths.recentPins, options: .atomic)
        } catch {
            print("[LibraryStore] failed to save recent pins: \(error)")
        }
    }

    func isPinnedInRecent(_ trackID: UUID) -> Bool {
        pinnedRecentIDs.contains(trackID)
    }

    /// Puts a track in the pinned folder, newest first. A track already there
    /// is lifted back to the top rather than listed twice — it's a set, and the
    /// same track played again is the same pin.
    func pinInRecent(_ trackID: UUID) {
        pinnedRecentIDs.removeAll { $0 == trackID }
        pinnedRecentIDs.insert(trackID, at: 0)
        if pinnedRecentIDs.count > Self.pinnedRecentLimit {
            pinnedRecentIDs.removeLast(pinnedRecentIDs.count - Self.pinnedRecentLimit)
        }
        saveRecentPins()
    }

    /// Takes a track back out of the pinned folder. Nothing is moved or
    /// deleted: the track stays wherever it lives, as it does for every other
    /// action on this screen.
    func unpinFromRecent(_ trackID: UUID) {
        guard pinnedRecentIDs.contains(trackID) else { return }
        pinnedRecentIDs.removeAll { $0 == trackID }
        saveRecentPins()
    }

    /// What the swipe action does: one gesture, either way.
    func toggleRecentPin(_ trackID: UUID) {
        isPinnedInRecent(trackID) ? unpinFromRecent(trackID) : pinInRecent(trackID)
    }

    private func loadFolders() {
        guard let data = try? Data(contentsOf: AppPaths.foldersIndex) else {
            folders = []
            return
        }
        do {
            folders = try JSONDecoder().decode([Folder].self, from: data)
        } catch {
            print("[LibraryStore] failed to decode folders: \(error)")
            folders = []
        }
    }

    private func save() {
        do {
            let data = try JSONEncoder().encode(tracks)
            try data.write(to: AppPaths.libraryIndex, options: .atomic)
        } catch {
            print("[LibraryStore] failed to save index: \(error)")
        }
    }

    private func saveFolders() {
        do {
            let data = try JSONEncoder().encode(folders)
            try data.write(to: AppPaths.foldersIndex, options: .atomic)
        } catch {
            print("[LibraryStore] failed to save folders: \(error)")
        }
    }

    // MARK: - Folders

    @discardableResult
    func createFolder(named name: String, parent parentID: UUID? = nil) -> Folder? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var newFolder = Folder(name: trimmed, parentID: parentID)
        // A folder created inside a synced folder mirrors a real directory.
        if let parentID, let parent = folder(withID: parentID), parent.isSynced,
           let parentDir = parent.syncedDirectoryURL, let parentPath = parent.syncedPath {
            let dirName = AppPaths.uniqueName(base: trimmed.sanitizedFileName(), ext: "", in: parentDir)
            do {
                try FileManager.default.createDirectory(
                    at: parentDir.appendingPathComponent(dirName, isDirectory: true),
                    withIntermediateDirectories: true)
            } catch {
                appLog("Couldn't create synced folder: \(error.localizedDescription)",
                       level: .error, category: "Sync")
                return nil
            }
            newFolder.name = dirName
            newFolder.isSynced = true
            newFolder.syncRootID = parent.syncRootID
            newFolder.syncedPath = "\(parentPath)/\(dirName)"
            exportOp(.createRemoteDir(rel: "\(parentPath)/\(dirName)"), rootID: parent.syncRootID)
        }
        folders.append(newFolder)
        saveFolders()
        return newFolder
    }

    func renameFolder(_ folder: Folder, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let index = folders.firstIndex(where: { $0.id == folder.id }) else { return }
        // A synced folder mirrors a directory in its root's local sync store,
        // so renaming renames it there (rewriting every path recorded under
        // it) and queues the same rename for the replica.
        if folders[index].isSynced, let oldPath = folders[index].syncedPath,
           let rootID = folders[index].syncRootID {
            let local = AppPaths.syncLocalStore(for: rootID)
            let parentPath = (oldPath as NSString).deletingLastPathComponent
            let parentDir = parentPath.isEmpty
                ? local
                : local.appendingPathComponent(parentPath, isDirectory: true)
            let newDirName = AppPaths.uniqueName(base: trimmed.sanitizedFileName(), ext: "", in: parentDir)
            do {
                try FileManager.default.moveItem(
                    at: local.appendingPathComponent(oldPath, isDirectory: true),
                    to: parentDir.appendingPathComponent(newDirName, isDirectory: true))
            } catch {
                appLog("Couldn't rename synced folder: \(error.localizedDescription)",
                       level: .error, category: "Sync")
                return
            }
            let newPath = parentPath.isEmpty ? newDirName : "\(parentPath)/\(newDirName)"
            rewriteSyncedPaths(from: oldPath, to: newPath, rootID: rootID)
            folders[index].name = newDirName
            saveFolders()
            save()
            exportOp(.moveRemote(from: oldPath, to: newPath), rootID: rootID)
            return
        }
        folders[index].name = trimmed
        saveFolders()
    }

    /// Rewrites the recorded sync paths of everything at or under `oldPrefix`
    /// (within one root) after its directory moved to `newPrefix`.
    private func rewriteSyncedPaths(from oldPrefix: String, to newPrefix: String, rootID: UUID) {
        for index in folders.indices where folders[index].isSynced && folders[index].syncRootID == rootID {
            guard let path = folders[index].syncedPath else { continue }
            if path == oldPrefix {
                folders[index].syncedPath = newPrefix
            } else if path.hasPrefix(oldPrefix + "/") {
                folders[index].syncedPath = newPrefix + path.dropFirst(oldPrefix.count)
            }
        }
        for index in tracks.indices where tracks[index].isSynced && tracks[index].syncRootID == rootID {
            if tracks[index].fileName.hasPrefix(oldPrefix + "/") {
                tracks[index].fileName = newPrefix + tracks[index].fileName.dropFirst(oldPrefix.count)
            }
        }
    }

    /// Every track filed at or under `folderID`, archived ones included —
    /// what "delete the folder's contents too" would take with it, and the
    /// figure the delete confirmation quotes.
    func containedTrackCount(of folderID: UUID) -> Int {
        let ids = Set([folderID] + descendantFolderIDs(of: folderID))
        return tracks.filter { $0.folderID.map(ids.contains) ?? false }.count
    }

    /// Removes the folder. By default its tracks keep their files and return
    /// to the main library list, and any subfolders move up to the deleted
    /// folder's parent; a synced folder additionally moves its files back to
    /// Documents (recursively) before its directory is removed.
    ///
    /// `deletingTracks` is the other reading of "delete this folder", and the
    /// one an album wants: every track at or under it goes too — file,
    /// artwork, synced copy and all — and the subfolders go with them rather
    /// than being promoted into the library empty. Deliberately a decision the
    /// caller has to make rather than a default, because it's the only
    /// irreversible one (Archive remains the reversible way out).
    func deleteFolder(_ folder: Folder, deletingTracks: Bool = false) {
        guard let current = folders.first(where: { $0.id == folder.id }) else { return }
        // The subtree, when the tracks are going: having just deleted a
        // subfolder's songs, promoting the empty subfolder into the library
        // would be a strange thing to leave behind.
        let subtree = deletingTracks ? Set([current.id] + descendantFolderIDs(of: current.id)) : []
        if deletingTracks {
            // Done first, so the teardown below finds nothing left to move out
            // of the sync store (which leaves its directory free to remove)
            // or to re-file into the main list.
            deleteTracks(where: { $0.folderID.map(subtree.contains) ?? false })
        }
        var doomed: Set<UUID> = [current.id]
        if current.isSynced {
            unsyncSubtree(of: current.id)
            doomed.formUnion(descendantFolderIDs(of: current.id))
            // Drop the doomed mixtapes' local covers.
            for target in folders where doomed.contains(target.id) && target.isMixtape {
                if let cover = target.coverURL {
                    try? FileManager.default.removeItem(at: cover)
                }
            }
            // Only remove the local directory once nothing playable is left
            // inside — removeItem is recursive, and a file whose move failed
            // must not be deleted with it.
            if let dir = current.syncedDirectoryURL, let path = current.syncedPath {
                let stillInside = tracks.contains {
                    $0.isSynced && $0.syncRootID == current.syncRootID
                        && $0.fileName.hasPrefix(path + "/")
                }
                if stillInside {
                    appLog("Left \"\(current.name)\" in place — some files couldn't be moved out.",
                           level: .warning, category: "Sync")
                } else {
                    try? FileManager.default.removeItem(at: dir)
                    // Mirror the removal to the replica (its copies go too).
                    exportOp(.removeRemote(rel: path), rootID: current.syncRootID)
                }
            }
            folders.removeAll { doomed.contains($0.id) }
        } else if deletingTracks {
            doomed.formUnion(subtree)
            for target in folders where doomed.contains(target.id) && target.isMixtape {
                if let cover = target.coverURL {
                    try? FileManager.default.removeItem(at: cover)
                }
            }
            folders.removeAll { doomed.contains($0.id) }
        } else {
            if let cover = current.coverURL {
                try? FileManager.default.removeItem(at: cover)
            }
            for index in folders.indices where folders[index].parentID == current.id {
                folders[index].parentID = current.parentID
            }
            folders.removeAll { $0.id == current.id }
        }
        // Downloaded folder covers are app-local display metadata, so they go
        // with the folders that carried them (the same rule a track's artwork
        // follows).
        for id in doomed {
            // Both covers a folder can carry: the downloaded release art and
            // the square one the user framed over it.
            for name in ["\(id.uuidString).jpg", Folder.customArtworkName(for: id)] {
                try? FileManager.default.removeItem(at: AppPaths.folderArtwork.appendingPathComponent(name))
                FolderArtwork.invalidate(fileName: name)
            }
        }
        saveFolders()
        var changed = false
        for index in tracks.indices {
            guard let folderID = tracks[index].folderID, doomed.contains(folderID) else { continue }
            tracks[index].folderID = nil
            changed = true
        }
        if changed { save() }
    }

    /// Every folder id nested (at any depth) under `folderID`.
    private func descendantFolderIDs(of folderID: UUID) -> [UUID] {
        var result: [UUID] = []
        var frontier = [folderID]
        while let current = frontier.popLast() {
            let children = folders.filter { $0.parentID == current }.map { $0.id }
            result.append(contentsOf: children)
            frontier.append(contentsOf: children)
        }
        return result
    }

    /// Moves every synced file at or under `folderID` out of the local sync
    /// store into Documents and unfiles the tracks, bottom-up, so the
    /// directory tree can be removed without deleting anything playable. Each
    /// move queues the matching removal for the replica (else the next import
    /// would copy the file straight back in).
    private func unsyncSubtree(of folderID: UUID) {
        for child in folders where child.parentID == folderID {
            unsyncSubtree(of: child.id)
        }
        for index in tracks.indices where tracks[index].folderID == folderID && tracks[index].isSynced {
            let source = tracks[index].fileURL
            let oldRel = tracks[index].fileName
            let oldRoot = tracks[index].syncRootID
            let last = (oldRel as NSString).lastPathComponent
            let newName = AppPaths.uniqueDocumentName(
                base: (last as NSString).deletingPathExtension,
                ext: (last as NSString).pathExtension)
            do {
                try FileManager.default.moveItem(
                    at: source, to: AppPaths.documents.appendingPathComponent(newName))
                tracks[index].fileName = newName
                tracks[index].isSynced = false
                tracks[index].syncRootID = nil
                tracks[index].folderID = nil
                exportOp(.removeRemote(rel: oldRel), rootID: oldRoot)
            } catch {
                appLog("Couldn't move \"\(tracks[index].title)\" out of the sync folder: \(error.localizedDescription)",
                       level: .error, category: "Sync")
            }
        }
    }

    /// Archives or unarchives a folder. The folder's tracks ride along — they
    /// stay assigned to it and reappear in the library when it's unarchived.
    func setFolderArchived(_ folder: Folder, _ archived: Bool) {
        guard let index = folders.firstIndex(where: { $0.id == folder.id }) else { return }
        folders[index].isArchived = archived
        saveFolders()
    }

    /// Reorders the active root folders, setting the persisted "User Order".
    /// The root folders are permuted among the slots they occupy in the full
    /// folders array, so archived and nested folders keep their positions.
    /// The slots match `displayedFolders` exactly — including the synced
    /// folders the "Synced" grouping lifts out of the list — since that's the
    /// list the drag offsets come from.
    func moveFolders(fromOffsets source: IndexSet, toOffset destination: Int) {
        let slots = folders.indices.filter {
            folders[$0].parentID == nil && !folderArchived(folders[$0].id)
                && !isGroupedUnderSynced(folders[$0])
        }
        var active = slots.map { folders[$0] }
        active.move(fromOffsets: source, toOffset: destination)
        for (slot, folder) in zip(slots, active) {
            folders[slot] = folder
        }
        saveFolders()
    }

    /// Moves a track into a folder (or out of all folders with nil). When the
    /// move crosses the local-sync boundary the file is physically relocated
    /// too — the sync folder mirrors the library, so a track's file must live
    /// where the library says it does. A failed relocation aborts the move.
    func setFolder(_ track: Track, _ folderID: UUID?) {
        guard let index = tracks.firstIndex(where: { $0.id == track.id }) else { return }
        guard relocateFile(at: index, toFolder: folderID) else { return }
        tracks[index].folderID = folderID
        save()
    }

    /// Physically moves a track's file to match a folder assignment: into the
    /// destination's directory in the local sync store when that folder is
    /// synced, back to Documents when a synced track leaves the synced tree —
    /// queueing the matching replica op either way. Returns false (after
    /// logging) when a required move failed; pure library moves return true
    /// untouched.
    private func relocateFile(at index: Int, toFolder folderID: UUID?) -> Bool {
        let track = tracks[index]
        let destFolder = folderID.flatMap { folder(withID: $0) }
        let last = (track.fileName as NSString).lastPathComponent
        let base = (last as NSString).deletingPathExtension
        let ext = (last as NSString).pathExtension

        if let destFolder, destFolder.isSynced, let dirPath = destFolder.syncedPath,
           let destRoot = destFolder.syncRootID, let dir = destFolder.syncedDirectoryURL {
            // Already in exactly that directory — nothing to move.
            if track.isSynced, track.syncRootID == destRoot,
               (track.fileName as NSString).deletingLastPathComponent == dirPath {
                return true
            }
            let newName = AppPaths.uniqueName(base: base, ext: ext, in: dir)
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: track.fileURL, to: dir.appendingPathComponent(newName))
            } catch {
                appLog("Couldn't move \"\(track.title)\" into the synced folder: \(error.localizedDescription)",
                       level: .error, category: "Sync")
                return false
            }
            let oldRel = track.fileName
            let oldRoot = track.syncRootID
            let newRel = "\(dirPath)/\(newName)"
            tracks[index].fileName = newRel
            tracks[index].isSynced = true
            tracks[index].syncRootID = destRoot
            if let oldRoot, oldRoot == destRoot {
                // Same root: a rename within one replica.
                exportOp(.moveRemote(from: oldRel, to: newRel), rootID: destRoot)
            } else {
                // Crossing roots (or entering the synced tree): remove from
                // the old replica, copy out to the new one.
                if let oldRoot {
                    exportOp(.removeRemote(rel: oldRel), rootID: oldRoot)
                }
                exportOp(.copyOut(rel: newRel), rootID: destRoot)
            }
            return true
        }

        // Destination is the plain library (or an unsynced folder): a synced
        // file returns to Documents and its replica copy is removed.
        guard track.isSynced else { return true }
        let newName = AppPaths.uniqueDocumentName(base: base, ext: ext)
        do {
            try FileManager.default.moveItem(at: track.fileURL,
                                             to: AppPaths.documents.appendingPathComponent(newName))
        } catch {
            appLog("Couldn't move \"\(track.title)\" out of the sync folder: \(error.localizedDescription)",
                   level: .error, category: "Sync")
            return false
        }
        exportOp(.removeRemote(rel: track.fileName), rootID: track.syncRootID)
        tracks[index].fileName = newName
        tracks[index].isSynced = false
        tracks[index].syncRootID = nil
        return true
    }

    /// Reorders a folder's tracks. The folder's members are permuted among the
    /// array slots they already occupy, so every other track keeps its position.
    func moveTracks(in folderID: UUID, fromOffsets source: IndexSet, toOffset destination: Int) {
        let slots = tracks.indices.filter { tracks[$0].folderID == folderID && !tracks[$0].isArchived }
        var folderTracks = slots.map { tracks[$0] }
        folderTracks.move(fromOffsets: source, toOffset: destination)
        for (slot, track) in zip(slots, folderTracks) {
            tracks[slot] = track
        }
        save()
        // Reordering an album *is* the thing `tracks.json` records.
        refreshTracklistSidecar(folderID)
    }

    /// Takes a track out of whatever folder it is in, back to the main
    /// library list. A synced track leaves the sync folder in the process,
    /// like any move out of the synced tree.
    ///
    /// This used to be "Move to Inbox", and additionally marked the track
    /// unlistened — which is what put it back in a list of things not yet
    /// heard. That list is now a log of what was recently *added*, so the
    /// second half of the action had nothing left to mean.
    func removeFromFolder(_ track: Track) {
        setFolder(track, nil)
    }

    // MARK: - Local sync

    /// True once at least one sync folder has been configured and resolved,
    /// gating the "Sync to Local" actions.
    var isSyncAvailable: Bool { !AppPaths.syncRootURLs.isEmpty }

    /// Moves a track's file into a root's local sync store (at its top
    /// level), marks it synced, and queues the copy-out to that replica. It
    /// behaves like any other track afterwards — it just wears the sync icon
    /// and mirrors to the sync folder.
    func syncToLocal(_ track: Track, rootID: UUID) {
        guard AppPaths.syncRootURLs[rootID] != nil,
              let index = tracks.firstIndex(where: { $0.id == track.id }),
              !tracks[index].isSynced else { return }
        let local = AppPaths.syncLocalStore(for: rootID)
        let last = (tracks[index].fileName as NSString).lastPathComponent
        let newName = AppPaths.uniqueName(
            base: (last as NSString).deletingPathExtension,
            ext: (last as NSString).pathExtension,
            in: local)
        do {
            try FileManager.default.moveItem(at: tracks[index].fileURL,
                                             to: local.appendingPathComponent(newName))
        } catch {
            appLog("Couldn't sync \"\(track.title)\" to local: \(error.localizedDescription)",
                   level: .error, category: "Sync")
            return
        }
        tracks[index].fileName = newName
        tracks[index].isSynced = true
        tracks[index].syncRootID = rootID
        tracks[index].folderID = nil
        save()
        exportOp(.copyOut(rel: newName), rootID: rootID)
        appLog("Synced \"\(track.title)\" to local.", level: .success, category: "Sync")
    }

    /// Moves a folder — tracks, subfolders and all — into a root's local sync
    /// store as a directory tree at its top level and queues the exports. A
    /// mixtape brings its style and cover along as a `.mixtapedata` write.
    func syncToLocal(_ folder: Folder, rootID: UUID) {
        guard AppPaths.syncRootURLs[rootID] != nil,
              let index = folders.firstIndex(where: { $0.id == folder.id }),
              !folders[index].isSynced else { return }
        let local = AppPaths.syncLocalStore(for: rootID)
        let dirName = AppPaths.uniqueName(base: folder.name.sanitizedFileName(), ext: "", in: local)
        do {
            try FileManager.default.createDirectory(
                at: local.appendingPathComponent(dirName, isDirectory: true),
                withIntermediateDirectories: true)
        } catch {
            appLog("Couldn't create \"\(dirName)\" in the sync store: \(error.localizedDescription)",
                   level: .error, category: "Sync")
            return
        }
        markSynced(at: index, path: dirName, name: dirName, rootID: rootID)
        // The synced tree mirrors the sync folder, so a synced folder always
        // sits at the root of the library's folder list.
        folders[index].parentID = nil
        syncContents(of: folder.id)
        saveFolders()
        save()
        // Last, because the record names the files, and the files only just
        // took their places in the sync store.
        writeSidecarIfNeeded(folder.id)
        appLog("Synced folder \"\(folders[index].name)\" to local.", level: .success, category: "Sync")
    }

    /// Marks a folder synced at `path` under `rootID` and queues its replica
    /// directory (and, for a mixtape, its `.mixtapedata`). The cover image
    /// stays app-local.
    private func markSynced(at index: Int, path: String, name: String, rootID: UUID) {
        folders[index].name = name
        folders[index].isSynced = true
        folders[index].syncRootID = rootID
        folders[index].syncedPath = path
        exportOp(.createRemoteDir(rel: path), rootID: rootID)
        if folders[index].isMixtape {
            exportOp(.writeMixtapeData(dir: path, folderID: folders[index].id), rootID: rootID)
        }
    }

    /// Queued *after* a folder's contents have been moved into the sync store,
    /// since an album's record names the files it ends up holding.
    private func writeSidecarIfNeeded(_ folderID: UUID) {
        refreshTracklistSidecar(folderID)
    }

    /// Recursively moves a folder's tracks and subfolders into its (already
    /// created) directory in its root's local sync store, queueing each
    /// export.
    private func syncContents(of folderID: UUID) {
        guard let parent = folder(withID: folderID),
              let parentPath = parent.syncedPath,
              let rootID = parent.syncRootID,
              let parentDir = parent.syncedDirectoryURL else { return }
        for index in tracks.indices where tracks[index].folderID == folderID && !tracks[index].isSynced {
            let last = (tracks[index].fileName as NSString).lastPathComponent
            let newName = AppPaths.uniqueName(
                base: (last as NSString).deletingPathExtension,
                ext: (last as NSString).pathExtension,
                in: parentDir)
            do {
                try FileManager.default.moveItem(at: tracks[index].fileURL,
                                                 to: parentDir.appendingPathComponent(newName))
                tracks[index].fileName = "\(parentPath)/\(newName)"
                tracks[index].isSynced = true
                tracks[index].syncRootID = rootID
                exportOp(.copyOut(rel: "\(parentPath)/\(newName)"), rootID: rootID)
            } catch {
                appLog("Couldn't sync \"\(tracks[index].title)\": \(error.localizedDescription)",
                       level: .error, category: "Sync")
            }
        }
        for index in folders.indices where folders[index].parentID == folderID && !folders[index].isSynced {
            let dirName = AppPaths.uniqueName(
                base: folders[index].name.sanitizedFileName(), ext: "", in: parentDir)
            do {
                try FileManager.default.createDirectory(
                    at: parentDir.appendingPathComponent(dirName, isDirectory: true),
                    withIntermediateDirectories: true)
            } catch {
                appLog("Couldn't sync folder \"\(folders[index].name)\": \(error.localizedDescription)",
                       level: .error, category: "Sync")
                continue
            }
            markSynced(at: index, path: "\(parentPath)/\(dirName)", name: dirName, rootID: rootID)
            syncContents(of: folders[index].id)
        }
    }

    // MARK: - Local sync: importer primitives (driven by LocalSyncStore)

    /// Reconciles one root's synced folders against its replica's directory
    /// list: new directories appear as folders (parents before children),
    /// vanished ones disappear, and mixtape styles are adopted for the paths
    /// the importer says actually changed remotely. Returns the path →
    /// folder-id map and re-derives the root's synced tracks' folder
    /// membership from their paths.
    func reconcileSyncedFolders(_ dirs: [SyncSnapshot.Directory],
                                adoptStyleFor adopt: Set<String>,
                                adoptAlbumFor adoptAlbum: Set<String>,
                                rootID: UUID) -> [String: UUID] {
        var foldersChanged = false
        var tracksChanged = false

        var byPath: [String: UUID] = [:]
        for folder in folders where folder.isSynced && folder.syncRootID == rootID {
            if let path = folder.syncedPath { byPath[path] = folder.id }
        }

        for dir in dirs.sorted(by: {
            $0.relativePath.components(separatedBy: "/").count <
                $1.relativePath.components(separatedBy: "/").count
        }) {
            if let id = byPath[dir.relativePath],
               let index = folders.firstIndex(where: { $0.id == id }) {
                // Album-ness is adopted on its own terms, and before the
                // mixtape gate below returns: the two records are separate
                // files and either can change without the other.
                // Judged on the directory's own markers rather than on what
                // the folder currently is — and "mixtape" is the answer
                // whenever *either* marker says so (`Directory.isMixtape`), so
                // a directory arriving as both in the same pass can't come out
                // wearing both flags, and one whose hidden `.mixtapedata`
                // isn't in sight can't be read as the album its `tracks.json`
                // would otherwise make it.
                if adoptAlbum.contains(dir.relativePath), !dir.isMixtape {
                    let shouldBeAlbum = dir.album != nil
                    if folders[index].isAlbum != shouldBeAlbum {
                        folders[index].isAlbum = shouldBeAlbum
                        if shouldBeAlbum, folders[index].coverArtworkFileName == nil,
                           folders[index].albumColorHex == nil {
                            folders[index].albumColorHex = AlbumColor.randomHex(excluding: nil)
                        }
                        foldersChanged = true
                    }
                }
                guard adopt.contains(dir.relativePath) else { continue }
                if dir.isMixtape {
                    if !folders[index].isMixtape {
                        folders[index].isMixtape = true
                        // One thing or the other, never both.
                        folders[index].isAlbum = false
                        foldersChanged = true
                    }
                    // Only a style that actually read back: nil means the
                    // remote style is unknown (absent, evicted, half-written),
                    // and the one the user framed stands until something
                    // legible replaces it.
                    if let style = dir.mixtapeStyle, folders[index].mixtape != style {
                        folders[index].mixtape = style
                        foldersChanged = true
                    }
                } else if folders[index].isMixtape {
                    // Both markers gone — Convert to Folder, on some other
                    // device. A plain folder again.
                    if let cover = folders[index].coverURL {
                        try? FileManager.default.removeItem(at: cover)
                    }
                    folders[index].isMixtape = false
                    folders[index].mixtape = MixtapeStyle()
                    foldersChanged = true
                }
            } else {
                let parentPath = (dir.relativePath as NSString).deletingLastPathComponent
                // A directory carrying `tracks.json` arrives as the album it
                // is, rather than as a plain folder that turns into one a
                // moment later when its record is read — unless the record
                // says it is a mixtape, in which case it arrives as that.
                let isAlbum = !dir.isMixtape && dir.album != nil
                let newFolder = Folder(
                    name: (dir.relativePath as NSString).lastPathComponent,
                    parentID: parentPath.isEmpty ? nil : byPath[parentPath],
                    isSynced: true,
                    syncRootID: rootID,
                    syncedPath: dir.relativePath,
                    isMixtape: dir.isMixtape,
                    mixtape: dir.mixtapeStyle ?? MixtapeStyle(),
                    isAlbum: isAlbum,
                    albumColorHex: isAlbum ? AlbumColor.randomHex(excluding: nil) : nil)
                folders.append(newFolder)
                byPath[dir.relativePath] = newFolder.id
                foldersChanged = true
            }
        }

        let livePaths = Set(dirs.map { $0.relativePath })
        let vanished = folders.filter {
            $0.isSynced && $0.syncRootID == rootID && !livePaths.contains($0.syncedPath ?? "")
        }
        if !vanished.isEmpty {
            let doomed = Set(vanished.map { $0.id })
            for gone in vanished where gone.isMixtape {
                if let cover = gone.coverURL {
                    try? FileManager.default.removeItem(at: cover)
                }
            }
            folders.removeAll { doomed.contains($0.id) }
            for path in vanished.compactMap({ $0.syncedPath }) { byPath[path] = nil }
            foldersChanged = true
        }

        // Membership follows the path (covers a directory that was recreated
        // and got a fresh folder id).
        for index in tracks.indices where tracks[index].isSynced && tracks[index].syncRootID == rootID {
            let dirPath = (tracks[index].fileName as NSString).deletingLastPathComponent
            let expected = dirPath.isEmpty ? nil : byPath[dirPath]
            if tracks[index].folderID != expected {
                tracks[index].folderID = expected
                tracksChanged = true
            }
        }

        if foldersChanged { saveFolders() }
        if tracksChanged { save() }
        return byPath
    }

    /// Removes every synced track of one root whose replica file is gone,
    /// deleting its local copy too. Everything else is never touched.
    func removeSyncedTracks(notIn remotePaths: Set<String>, rootID: UUID) {
        let victims = tracks.filter {
            $0.isSynced && $0.syncRootID == rootID && !remotePaths.contains($0.fileName)
        }
        guard !victims.isEmpty else { return }
        let wasOnWatch = victims.contains { $0.sentToWatch }
        for victim in victims {
            try? FileManager.default.removeItem(at: victim.fileURL)
        }
        let ids = Set(victims.map { $0.id })
        tracks.removeAll { ids.contains($0.id) }
        save()
        if wasOnWatch { syncWatch() }
    }

    func hasSyncedTrack(at relativePath: String, rootID: UUID) -> Bool {
        tracks.contains { $0.isSynced && $0.syncRootID == rootID && $0.fileName == relativePath }
    }

    /// Registers a synced track for a file the importer just copied in (or
    /// refreshes an existing one's folder/duration).
    func ensureSyncedTrack(at relativePath: String, folderID: UUID?, rootID: UUID) {
        if let index = tracks.firstIndex(where: {
            $0.isSynced && $0.syncRootID == rootID && $0.fileName == relativePath
        }) {
            if tracks[index].folderID != folderID {
                tracks[index].folderID = folderID
                save()
            }
            if tracks[index].duration <= 0 {
                loadDurations(for: [tracks[index].id])
            }
            return
        }
        let last = (relativePath as NSString).lastPathComponent
        let track = Track(
            title: (last as NSString).deletingPathExtension,
            fileName: relativePath,
            sourceURL: "",
            isVideo: PlayableMedia.isVideo(extension: (last as NSString).pathExtension),
            folderID: folderID,
            isSynced: true,
            syncRootID: rootID)
        tracks.append(track)
        save()
        loadDurations(for: [track.id])
    }

    /// Lets the importer signal that a cover image file changed on disk.
    func bumpCoverRevision() {
        coverRevision += 1
    }

    /// Removing a sync folder removes its synced content from the library:
    /// the root's tracks and folders (and their mixtape covers) go, the
    /// replica's files are untouched. The root's local store directory is
    /// removed by `LocalSyncStore`.
    func removeSynced(rootID: UUID) {
        let victimTracks = tracks.filter { $0.isSynced && $0.syncRootID == rootID }
        let victimFolders = folders.filter { $0.isSynced && $0.syncRootID == rootID }
        let wasOnWatch = victimTracks.contains { $0.sentToWatch }
        for gone in victimFolders where gone.isMixtape {
            if let cover = gone.coverURL {
                try? FileManager.default.removeItem(at: cover)
            }
        }
        let trackIDs = Set(victimTracks.map { $0.id })
        let folderIDs = Set(victimFolders.map { $0.id })
        if !trackIDs.isEmpty {
            tracks.removeAll { trackIDs.contains($0.id) }
            save()
        }
        if !folderIDs.isEmpty {
            folders.removeAll { folderIDs.contains($0.id) }
            saveFolders()
        }
        if wasOnWatch { syncWatch() }
    }

    /// One-time migration: items synced before multiple sync folders existed
    /// carry no root id — adopt them into the migrated root.
    func assignLegacyRoot(_ rootID: UUID) {
        var changedTracks = false
        var changedFolders = false
        for index in tracks.indices where tracks[index].isSynced && tracks[index].syncRootID == nil {
            tracks[index].syncRootID = rootID
            changedTracks = true
        }
        for index in folders.indices where folders[index].isSynced && folders[index].syncRootID == nil {
            folders[index].syncRootID = rootID
            changedFolders = true
        }
        if changedTracks { save() }
        if changedFolders { saveFolders() }
    }

    /// Best-effort duration probe for tracks that appeared via a sync scan
    /// (downloads know their duration; external files don't until read).
    private func loadDurations(for ids: [UUID]) {
        Task {
            var changed = false
            for id in ids {
                guard let index = tracks.firstIndex(where: { $0.id == id }) else { continue }
                let url = tracks[index].fileURL
                let isVideo = tracks[index].isVideo
                guard let duration = await MediaDuration.measure(at: url, isVideo: isVideo),
                      let liveIndex = tracks.firstIndex(where: { $0.id == id }) else { continue }
                tracks[liveIndex].duration = duration
                changed = true
            }
            if changed { save() }
        }
    }

    /// Re-reads the durations of tracks recorded before the over-read was
    /// checked for, once, and corrects the ones that were doubled.
    ///
    /// A track that came in through a sync folder has no source metadata to
    /// take a length from, so its duration *is* AVFoundation's reading of the
    /// container — which is the reading that doubles on HE-AAC/SBR audio (see
    /// `MediaDuration`). The Player's over-read defence works by catching the
    /// file claiming far more than the recorded figure, so a recorded figure
    /// taken *from* the file leaves nothing to catch: the scrubber showed
    /// twice the length and the track played out a song's worth of silence
    /// before the queue moved on.
    ///
    /// Newly imported tracks are measured properly now. This is for the ones
    /// already in the library: one pass, at launch, off the main actor, asking
    /// only the cheap question (the decoder's own length, no asset load) and
    /// writing back only where the stored figure is about double it.
    private func recheckDurationsIfNeeded() {
        guard !UserDefaults.standard.bool(forKey: Self.durationsRecheckedKey) else { return }
        let candidates = tracks.map {
            (id: $0.id, url: $0.fileURL, stored: $0.duration, isVideo: $0.isVideo)
        }
        guard !candidates.isEmpty else {
            UserDefaults.standard.set(true, forKey: Self.durationsRecheckedKey)
            return
        }
        Task.detached(priority: .utility) { [weak self] in
            var corrections: [UUID: Double] = [:]
            for candidate in candidates {
                guard let fixed = MediaDuration.correction(for: candidate.stored,
                                                           at: candidate.url,
                                                           isVideo: candidate.isVideo) else { continue }
                corrections[candidate.id] = fixed
            }
            await MainActor.run {
                self?.applyDurationCorrections(corrections, checked: candidates.count)
            }
        }
    }

    private func applyDurationCorrections(_ corrections: [UUID: Double], checked: Int) {
        UserDefaults.standard.set(true, forKey: Self.durationsRecheckedKey)
        guard !corrections.isEmpty else { return }
        var changed = false
        for (id, duration) in corrections {
            guard let index = tracks.firstIndex(where: { $0.id == id }),
                  tracks[index].duration != duration else { continue }
            tracks[index].duration = duration
            changed = true
        }
        if changed { save() }
        appLog("Re-read \(checked) track length(s): \(corrections.count) had been recorded at about double and are corrected.",
               level: .success, category: "Library")
    }

    // MARK: - Mixtapes

    /// Turns a folder into a mixtape. Only childless folders qualify —
    /// mixtapes can't contain folders. A synced folder queues its
    /// `.mixtapedata` for the replica.
    func convertToMixtape(_ folder: Folder) {
        guard let index = folders.firstIndex(where: { $0.id == folder.id }),
              !folders[index].isMixtape,
              !hasSubfolders(folder.id) else { return }
        folders[index].isMixtape = true
        // A folder is a mixtape or a record, never both: an album that becomes
        // a mixtape stops being an album, so Convert to Folder later lands on
        // a plain folder rather than springing back into the album grid.
        folders[index].isAlbum = false
        folders[index].albumColorHex = nil
        if folders[index].isSynced, let path = folders[index].syncedPath {
            exportOp(.writeMixtapeData(dir: path, folderID: folders[index].id),
                     rootID: folders[index].syncRootID)
        }
        saveFolders()
        // A mixtape is an order somebody chose, so it writes one down too.
        refreshTracklistSidecar(folder.id)
    }

    /// Turns a mixtape back into a plain folder, discarding its cover image
    /// and style (and queueing removal of a synced mixtape's `.mixtapedata`).
    func convertToFolder(_ folder: Folder) {
        guard let index = folders.firstIndex(where: { $0.id == folder.id }),
              folders[index].isMixtape else { return }
        if let cover = folders[index].coverURL {
            try? FileManager.default.removeItem(at: cover)
        }
        folders[index].isMixtape = false
        folders[index].mixtape = MixtapeStyle()
        if folders[index].isSynced, let path = folders[index].syncedPath {
            exportOp(.removeMixtapeData(dir: path), rootID: folders[index].syncRootID)
        }
        saveFolders()
        // Neither mixtape nor album now, so the tracklist goes with it.
        refreshTracklistSidecar(folder.id)
    }

    /// Applies the cover editor's result: the banner style and, when the user
    /// picked a new image, the cover JPEG itself. A synced mixtape queues the
    /// `.mixtapedata` rewrite for the replica.
    func setMixtapeStyle(_ folder: Folder, _ style: MixtapeStyle, coverImageData: Data? = nil) {
        guard let index = folders.firstIndex(where: { $0.id == folder.id }),
              folders[index].isMixtape else { return }
        folders[index].mixtape = style
        if let coverImageData, let cover = folders[index].coverURL {
            do {
                try FileManager.default.createDirectory(
                    at: cover.deletingLastPathComponent(), withIntermediateDirectories: true)
                try coverImageData.write(to: cover, options: .atomic)
                coverRevision += 1
            } catch {
                appLog("Couldn't save mixtape cover: \(error.localizedDescription)",
                       level: .error, category: "Library")
            }
        }
        if folders[index].isSynced, let path = folders[index].syncedPath {
            exportOp(.writeMixtapeData(dir: path, folderID: folders[index].id),
                     rootID: folders[index].syncRootID)
        }
        saveFolders()
        // A new banner image is a new `cover.jpg` beside the tracks as well.
        if coverImageData != nil { refreshTracklistSidecar(folder.id) }
    }

    // MARK: - Albums

    /// True when the folder is an album — it wears a square cover above its
    /// tracks and as its thumbnail, and its songs share that cover. Mixtapes
    /// are their own thing and never count as one.
    func isAlbumFolder(_ folder: Folder) -> Bool {
        !folder.isMixtape && folder.isAlbum
    }

    /// Reads "Artist - Title" out of each track's **file name** and puts it on
    /// the track, answering with the artist they agree on (nil when they
    /// don't, or when none of them was named that way).
    ///
    /// This is what makes a folder of synced files look like the record it is:
    /// a downloaded track is named by a UUID and carries its metadata in the
    /// library, but a file that arrived through a sync folder has only its
    /// name — and "Artist - Title" is what that name almost always says. A
    /// file that doesn't parse is left completely alone, so this can never
    /// turn "Track 04" into an artist called "Track 04".
    ///
    /// Once the tracks carry an artist, the rest follows on its own: the
    /// folder's rows show artist under title, and the **Discography** row
    /// appears at the foot of the album, because both of those were only ever
    /// waiting on a single agreed artist to exist.
    @discardableResult
    func applyFileNameMetadata(in folderID: UUID) -> String? {
        var changed = false
        var named: [String] = []
        for index in tracks.indices where tracks[index].folderID == folderID && !tracks[index].isArchived {
            let file = (tracks[index].fileName as NSString).lastPathComponent
            let base = (file as NSString).deletingPathExtension
            guard let parsed = AlbumIdentifier.split(fileName: base) else { continue }
            named.append(parsed.artist)
            if tracks[index].artist != parsed.artist {
                tracks[index].artist = parsed.artist
                changed = true
            }
            if !parsed.title.isEmpty, tracks[index].title != parsed.title {
                tracks[index].title = parsed.title
                changed = true
            }
        }
        if changed {
            save()
            appLog("Read artist and title from \(named.count) file name(s).",
                   level: .debug, category: "Library")
        }
        guard let first = named.first,
              named.allSatisfy({ $0.localizedCaseInsensitiveCompare(first) == .orderedSame }) else {
            return nil
        }
        return first
    }

    /// Puts a folder's tracks into the order a tracklist gives, matching on
    /// title. Anything the tracklist doesn't name keeps its place at the end —
    /// a bonus track, or a song whose file was named unhelpfully, is still
    /// part of the record.
    func orderTracks(in folderID: UUID, byTitles titles: [String]) {
        guard !titles.isEmpty else { return }
        let slots = tracks.indices.filter { tracks[$0].folderID == folderID && !tracks[$0].isArchived }
        let current = slots.map { tracks[$0] }
        func position(of track: Track) -> Int? {
            titles.firstIndex { discographyNamesMatch($0, track.title) }
        }
        let ordered = current.enumerated().sorted { left, right in
            let a = position(of: left.element) ?? (titles.count + left.offset)
            let b = position(of: right.element) ?? (titles.count + right.offset)
            return a == b ? left.offset < right.offset : a < b
        }.map(\.element)
        guard ordered.map(\.id) != current.map(\.id) else { return }
        for (slot, track) in zip(slots, ordered) { tracks[slot] = track }
        save()
        refreshTracklistSidecar(folderID)
        appLog("Put \(ordered.count) track(s) into album order.", category: "Library")
    }

    /// The folder as `tracks.json` describes it — the tracklist in the order
    /// the folder shows it, each song by the file name it has *inside* that
    /// directory, since that is the only identity that survives being copied
    /// through somebody's Dropbox.
    ///
    /// Written for **albums and mixtapes**: both are an order somebody meant,
    /// and both came back from a sync folder alphabetical without it.
    func tracklistManifest(forFolder id: UUID) -> TracklistManifest? {
        guard let folder = folder(withID: id),
              isAlbumFolder(folder) || folder.isMixtape else { return nil }
        let ordered = tracks(in: id)
        guard !ordered.isEmpty else { return nil }
        let entries = ordered.enumerated().map { position, track in
            TracklistManifest.Entry(file: (track.fileName as NSString).lastPathComponent,
                                title: track.title,
                                artist: track.namedArtist,
                                trackNumber: position + 1)
        }
        let kind: TracklistManifest.Kind = folder.isMixtape ? .mixtape : .album
        return TracklistManifest(kind: kind,
                                 album: folder.name,
                                 albumArtist: folderArtist(of: id),
                                 tracks: entries)
    }

    /// The sleeve as bytes, for writing beside the tracks: an album's cover,
    /// or a mixtape's banner image.
    ///
    /// A mixtape's copy is **outward-facing only**. Its `.mixtapedata` still
    /// carries the authoritative cover — along with the crop, font and colours
    /// that make it a mixtape rather than a picture — and that is what an
    /// import reads. This one is here so the folder looks like what it is in
    /// Files, and in whatever else opens it.
    func sidecarCoverData(forFolder id: UUID) -> Data? {
        guard let folder = folder(withID: id) else { return nil }
        if folder.isMixtape {
            guard let cover = folder.coverURL else { return nil }
            return try? Data(contentsOf: cover)
        }
        guard let name = folder.coverArtworkFileName else { return nil }
        return try? Data(contentsOf: AppPaths.folderArtwork.appendingPathComponent(name))
    }

    /// Puts an album back together from the record that came in with it: the
    /// folder becomes an album again, its songs get their titles and artists
    /// back, and they are returned to tracklist order.
    ///
    /// Matching is by **file name within the directory**, which is what a copy
    /// through a sync folder preserves. A song the record doesn't name keeps
    /// its place at the end rather than being dropped — a file somebody added
    /// to the folder by hand is still theirs.
    func applyTracklistManifest(_ manifest: TracklistManifest, toFolder id: UUID) {
        guard let folderIndex = folders.firstIndex(where: { $0.id == id }) else { return }
        // A mixtape gets its order and its names back exactly as an album
        // does — it is the same loss either way. Only the album *flag* is
        // withheld, and on the record's own word: a manifest that names itself
        // a mixtape never makes one, whatever the folder currently thinks it
        // is (a fresh import has not been told yet).
        if !manifest.isMixtape, !folders[folderIndex].isMixtape, !folders[folderIndex].isAlbum {
            folders[folderIndex].isAlbum = true
            if folders[folderIndex].coverArtworkFileName == nil, folders[folderIndex].albumColorHex == nil {
                folders[folderIndex].albumColorHex = AlbumColor.randomHex(excluding: nil)
            }
            saveFolders()
        }

        var position: [String: Int] = [:]
        for (index, entry) in manifest.tracks.enumerated() {
            position[entry.file.lowercased()] = index
        }
        var changed = false
        for index in tracks.indices where tracks[index].folderID == id {
            let file = (tracks[index].fileName as NSString).lastPathComponent.lowercased()
            guard let slot = position[file] else { continue }
            let entry = manifest.tracks[slot]
            if !entry.title.isEmpty, tracks[index].title != entry.title {
                tracks[index].title = entry.title
                changed = true
            }
            if let artist = entry.artist, !artist.isEmpty, tracks[index].artist != artist {
                tracks[index].artist = artist
                changed = true
            }
        }

        // The folder's slots are permuted into tracklist order, the way
        // `moveTracks` does it, so every track outside this folder stays put.
        let slots = tracks.indices.filter { tracks[$0].folderID == id && !tracks[$0].isArchived }
        let current = slots.map { tracks[$0] }
        let ordered = current.enumerated().sorted { left, right in
            let a = position[(left.element.fileName as NSString).lastPathComponent.lowercased()]
                ?? (manifest.tracks.count + left.offset)
            let b = position[(right.element.fileName as NSString).lastPathComponent.lowercased()]
                ?? (manifest.tracks.count + right.offset)
            return a == b ? left.offset < right.offset : a < b
        }.map(\.element)
        if ordered.map(\.id) != current.map(\.id) {
            for (slot, track) in zip(slots, ordered) { tracks[slot] = track }
            changed = true
        }
        if changed {
            save()
            appLog("Restored album \"\(manifest.album)\" from its sync record: \(manifest.tracks.count) track(s) in order.",
                   category: "Sync")
        }
    }

    /// The importer has copied an album's `cover.jpg` into the folder-artwork
    /// directory; hang it on the folder.
    func adoptSyncedAlbumCover(folderID: UUID) {
        let name = "\(folderID.uuidString).jpg"
        FolderArtwork.invalidate(fileName: name)
        setFolderArtwork(for: folderID, fileName: name)
        coverRevision += 1
    }

    /// Queues this album's `tracks.json` and `cover.jpg` for its replica — or
    /// their removal, once it stops being an album. A no-op for anything
    /// that isn't a **synced** folder, which is most of the library, so it is
    /// safe to call from anywhere an album changes.
    ///
    /// Deliberately *not* called when a record is applied *from* the replica:
    /// writing back what was just read would change the file's stamp, which
    /// the next pass would read as a remote edit, which would write it
    /// again — a loop that never settles.
    func refreshTracklistSidecar(_ folderID: UUID?) {
        guard let folderID, let folder = folder(withID: folderID), folder.isSynced,
              let path = folder.syncedPath, let rootID = folder.syncRootID else { return }
        if isAlbumFolder(folder) || folder.isMixtape {
            exportOp(.writeAlbumData(dir: path, folderID: folderID), rootID: rootID)
        } else {
            exportOp(.removeAlbumData(dir: path), rootID: rootID)
        }
    }

    /// Turns a plain folder into an album. With no cover to show yet it takes
    /// a random colour, so it reads as an album in the folder grid straight
    /// away; picking an image is the next step (tap the cover).
    func convertToAlbum(_ folder: Folder) {
        guard let index = folders.firstIndex(where: { $0.id == folder.id }),
              !folders[index].isMixtape,
              !folders[index].isAlbum else { return }
        folders[index].isAlbum = true
        if folders[index].coverArtworkFileName == nil, folders[index].albumColorHex == nil {
            folders[index].albumColorHex = AlbumColor.randomHex(excluding: nil)
        }
        saveFolders()
        refreshTracklistSidecar(folder.id)
    }

    /// Turns an album back into a plain folder, discarding the cover the user
    /// picked (and its colour) the way `convertToFolder` discards a mixtape's.
    /// A cover the *download* brought stays — it's the record's own art, and
    /// re-downloading the album would only fetch it again. The songs keep
    /// whatever they're wearing.
    func convertAlbumToFolder(_ folder: Folder) {
        guard let index = folders.firstIndex(where: { $0.id == folder.id }),
              folders[index].isAlbum else { return }
        if let name = folders[index].customArtworkFileName {
            try? FileManager.default.removeItem(
                at: AppPaths.folderArtwork.appendingPathComponent(name))
            FolderArtwork.invalidate(fileName: name)
            folders[index].customArtworkFileName = nil
        }
        folders[index].isAlbum = false
        folders[index].albumColorHex = nil
        coverRevision += 1
        saveFolders()
        refreshTracklistSidecar(folder.id)
    }

    /// Applies a square cover the user framed: it becomes the album's own art
    /// and is copied onto **every song in the folder**, so the record wears it
    /// in the Player, on the lock screen and in the mini player — the same
    /// places a Spotify-sourced download's art shows. Written beside any
    /// downloaded cover rather than over it, which is what `resetAlbumArtwork`
    /// goes back to.
    func setAlbumArtwork(_ folder: Folder, imageData: Data) {
        guard let index = folders.firstIndex(where: { $0.id == folder.id }) else { return }
        let name = Folder.customArtworkName(for: folder.id)
        do {
            try imageData.write(to: AppPaths.folderArtwork.appendingPathComponent(name),
                                options: .atomic)
        } catch {
            appLog("Couldn't save the album cover: \(error.localizedDescription)",
                   level: .error, category: "Library")
            return
        }
        FolderArtwork.invalidate(fileName: name)
        folders[index].customArtworkFileName = name
        folders[index].isAlbum = true
        folders[index].albumColorHex = nil
        saveFolders()
        applyArtwork(imageData, toTracksIn: folder.id)
        coverRevision += 1
        refreshTracklistSidecar(folder.id)
        appLog("Set album art on \"\(folders[index].name)\".", level: .success, category: "Library")
    }

    /// Puts an album's cover back where it started: the one the download
    /// brought, when there is one, and otherwise a fresh random colour. The
    /// songs follow — they get the release cover back, or lose the copy the
    /// custom art left on them (a song wearing art of its own is left alone).
    func resetAlbumArtwork(_ folder: Folder) {
        guard let index = folders.firstIndex(where: { $0.id == folder.id }) else { return }
        // Read before it's deleted: it's what identifies the copies this
        // cover left on the tracks.
        let customData = folders[index].customArtworkFileURL.flatMap { try? Data(contentsOf: $0) }
        if let name = folders[index].customArtworkFileName {
            try? FileManager.default.removeItem(
                at: AppPaths.folderArtwork.appendingPathComponent(name))
            FolderArtwork.invalidate(fileName: name)
            folders[index].customArtworkFileName = nil
        }
        if let downloaded = folders[index].artworkFileURL,
           let data = try? Data(contentsOf: downloaded) {
            folders[index].albumColorHex = nil
            saveFolders()
            applyArtwork(data, toTracksIn: folder.id)
        } else {
            folders[index].albumColorHex = AlbumColor.randomHex(excluding: folders[index].albumColorHex)
            saveFolders()
            if let customData { clearTrackArtwork(matching: customData, in: folder.id) }
            FolderCover.invalidate()
        }
        coverRevision += 1
    }

    /// Writes one image onto every active track in a folder (as each track's
    /// own `<track-id>.jpg`, which is where all the artwork readers look) in a
    /// single library save.
    private func applyArtwork(_ data: Data, toTracksIn folderID: UUID) {
        var changed = false
        for index in tracks.indices where tracks[index].folderID == folderID && !tracks[index].isArchived {
            let name = "\(tracks[index].id.uuidString).jpg"
            do {
                try data.write(to: AppPaths.artwork.appendingPathComponent(name), options: .atomic)
            } catch {
                appLog("Couldn't put the album cover on \"\(tracks[index].title)\": \(error.localizedDescription)",
                       level: .warning, category: "Library")
                continue
            }
            TrackArtwork.invalidate(fileName: name)
            if tracks[index].artworkFileName != name {
                tracks[index].artworkFileName = name
                changed = true
            }
        }
        // The shared-cover verdict compares these very files.
        FolderCover.invalidate()
        if changed { save() }
    }

    /// Removes the album cover's copies from a folder's songs, matched on
    /// content — a song carrying different art (one added after the cover was
    /// applied, say) keeps it.
    private func clearTrackArtwork(matching data: Data, in folderID: UUID) {
        var changed = false
        for index in tracks.indices where tracks[index].folderID == folderID {
            guard let name = tracks[index].artworkFileName else { continue }
            let url = AppPaths.artwork.appendingPathComponent(name)
            guard let current = try? Data(contentsOf: url), current == data else { continue }
            try? FileManager.default.removeItem(at: url)
            TrackArtwork.invalidate(fileName: name)
            tracks[index].artworkFileName = nil
            changed = true
        }
        if changed { save() }
    }

    // MARK: - Apple Watch

    /// Whether a track is currently pushed to the watch.
    func isOnWatch(_ track: Track) -> Bool {
        tracks.first(where: { $0.id == track.id })?.sentToWatch ?? false
    }

    /// Pushes a single track to the watch. Video isn't supported on the watch, so
    /// it's a no-op for video tracks. Sending never changes the track's place in
    /// the library — only the `sentToWatch` flag.
    func sendToWatch(_ track: Track) {
        guard let index = tracks.firstIndex(where: { $0.id == track.id }),
              !tracks[index].isVideo,
              !tracks[index].sentToWatch else { return }
        tracks[index].sentToWatch = true
        save()
        syncWatch()
    }

    /// Pushes every audio track in a folder to the watch, tagged (via the
    /// manifest) with the folder's name so they group as a playlist on the watch.
    func sendFolderToWatch(_ folder: Folder) {
        var changed = false
        for index in tracks.indices
        where tracks[index].folderID == folder.id && !tracks[index].isVideo && !tracks[index].sentToWatch {
            tracks[index].sentToWatch = true
            changed = true
        }
        if changed {
            save()
            syncWatch()
        }
    }

    /// Removes a single track from the watch (the file is deleted on the watch by
    /// the next manifest prune). The track itself is untouched in the library.
    func removeFromWatch(_ track: Track) {
        guard let index = tracks.firstIndex(where: { $0.id == track.id }),
              tracks[index].sentToWatch else { return }
        tracks[index].sentToWatch = false
        save()
        syncWatch()
    }

    /// Clears the whole Watch folder — used both by the phone and in response to
    /// the watch's "Clear all Tracks".
    func clearAllFromWatch() {
        var changed = false
        for index in tracks.indices where tracks[index].sentToWatch {
            tracks[index].sentToWatch = false
            changed = true
        }
        if changed {
            save()
            syncWatch()
        }
    }

    /// Pushes the current watch set over to the paired watch.
    func syncWatch() {
        let folderNames = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0.name) })
        WatchSync.shared.push(tracks: watchTracks, folderNames: folderNames)
    }

    // MARK: - Played state

    /// Records that a track has been listened to. Nothing in the library is
    /// filed by this any more — the Inbox that used to empty itself on it is
    /// now a log of what was recently added — but playback still writes it
    /// down, and it costs a boolean.
    func markPlayed(_ id: UUID, _ played: Bool = true) {
        guard let index = tracks.firstIndex(where: { $0.id == id }),
              tracks[index].hasBeenPlayed != played else { return }
        tracks[index].hasBeenPlayed = played
        save()
    }

    /// Adds a freshly downloaded track to the top of the library.
    func add(_ track: Track) {
        tracks.insert(track, at: 0)
        save()
    }

    /// Adds a track that belongs at a known place inside its folder.
    ///
    /// A folder shows its tracks in the order they sit in the master array,
    /// and downloads land in whatever order the queue finishes them — so an
    /// album pulled down whole would otherwise be shuffled by how fast each
    /// song happened to download. `order` maps each of the release's source
    /// URLs to its position in the tracklist; each arrival is inserted ahead
    /// of the first sibling that belongs after it, which puts the folder in
    /// tracklist order no matter what sequence they arrive in. Tracks the
    /// caller has no place for (a single pick dropped into the same folder
    /// later) go to the top, exactly like `add`.
    func add(_ track: Track, orderedWithin folderID: UUID, by order: [String: Int]) {
        guard let mine = order[track.sourceURL] else {
            add(track)
            return
        }
        var lastSiblingBefore: Int?
        var firstSiblingAfter: Int?
        for (slot, sibling) in tracks.enumerated() where sibling.folderID == folderID {
            guard let theirs = order[sibling.sourceURL] else { continue }
            if theirs < mine {
                lastSiblingBefore = slot
            } else if firstSiblingAfter == nil {
                firstSiblingAfter = slot
                break
            }
        }
        let slot = firstSiblingAfter ?? lastSiblingBefore.map { $0 + 1 } ?? 0
        tracks.insert(track, at: min(slot, tracks.count))
        save()
        // A record downloaded into a folder that is already synced gains a
        // track; its written tracklist has to gain one too.
        refreshTracklistSidecar(folderID)
    }

    /// Inserts several tracks at the top of the library, keeping their order.
    func addTracks(_ newTracks: [Track]) {
        guard !newTracks.isEmpty else { return }
        tracks.insert(contentsOf: newTracks, at: 0)
        save()
    }

    // MARK: - Chapters → playlist

    /// Breaks a track that has chapter markers into a folder of one track per
    /// chapter, exporting a slice of the original file for each. The new folder
    /// is named after the original track. When `deleteOriginal` is true the
    /// source track is removed once the slices are in place; otherwise it stays
    /// in the library alongside the new playlist. Runs the exports off the main
    /// actor; library mutation stays on the main actor.
    func breakChaptersIntoPlaylist(_ track: Track, deleteOriginal: Bool) {
        guard track.hasChapters else { return }
        guard let current = tracks.first(where: { $0.id == track.id }) else { return }
        let chapters = current.chapters
        let sourceURL = current.fileURL
        let isVideo = current.isVideo
        let kind = current.kind
        let sourceURLString = current.sourceURL
        // The original's known duration bounds the final chapter when yt-dlp's
        // end_time is missing or runs past the file.
        let totalDuration = current.duration

        appLog("Breaking \"\(current.title)\" into \(chapters.count) chapters…",
               level: .warning, category: "Chapters")

        guard let folder = createFolder(named: current.title) else { return }

        Task { [weak self] in
            var newTracks: [Track] = []
            for (offset, chapter) in chapters.enumerated() {
                let start = chapter.start
                // Prefer the chapter's own end; fall back to the next chapter's
                // start, then the file duration.
                var end = chapter.end
                if end <= start {
                    end = offset + 1 < chapters.count ? chapters[offset + 1].start : totalDuration
                }
                if totalDuration > 0 { end = min(end, totalDuration) }
                guard end > start else {
                    appLog("Skipping zero-length chapter \(offset + 1) (\(chapter.title)).",
                           level: .warning, category: "Chapters")
                    continue
                }
                do {
                    let prefix = String(offset + 1).leftPadded(to: 2, with: "0")
                    let fileName = try await ChapterSplitter.exportSlice(
                        from: sourceURL, start: start, end: end, isVideo: isVideo,
                        baseName: "\(prefix) \(chapter.title)")
                    let chapterTrack = Track(
                        title: chapter.title,
                        fileName: fileName,
                        sourceURL: sourceURLString,
                        duration: end - start,
                        kind: kind,
                        isVideo: isVideo,
                        folderID: folder.id,
                        hasBeenPlayed: true)
                    newTracks.append(chapterTrack)
                    appLog("Exported chapter \(offset + 1)/\(chapters.count): \(chapter.title)",
                           category: "Chapters")
                } catch {
                    appLog("Chapter \(offset + 1) (\(chapter.title)) failed: \(error.localizedDescription)",
                           level: .error, category: "Chapters")
                }
            }

            await MainActor.run {
                guard let self else { return }
                guard !newTracks.isEmpty else {
                    // Nothing exported — undo the empty folder we created.
                    self.deleteFolder(folder)
                    appLog("Breaking into playlist produced no files — leaving the original in place.",
                           level: .error, category: "Chapters")
                    return
                }
                self.addTracks(newTracks)
                if deleteOriginal {
                    self.delete(track)
                }
                appLog("Created playlist \"\(folder.name)\" with \(newTracks.count) chapter track(s)\(deleteOriginal ? "; removed the original." : "; kept the original.")",
                       level: .success, category: "Chapters")
            }
        }
    }

    /// Renames a track. The first rename records the download title so
    /// `resetTitle` can restore it later.
    func rename(_ track: Track, to title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let index = tracks.firstIndex(where: { $0.id == track.id }),
              tracks[index].title != trimmed else { return }
        if tracks[index].originalTitle == nil {
            tracks[index].originalTitle = tracks[index].title
        }
        tracks[index].title = trimmed
        save()
        if tracks[index].sentToWatch { syncWatch() }
    }

    /// Restores a renamed track's original (download) title.
    func resetTitle(_ track: Track) {
        guard let index = tracks.firstIndex(where: { $0.id == track.id }),
              let original = tracks[index].originalTitle else { return }
        tracks[index].title = original
        save()
    }

    /// Manual metadata edit (title + artist) from the "Edit Metadata" sheet. A
    /// title change records `originalTitle` on first edit (like a rename) so it
    /// can still be reset to the download title; an empty artist falls back to
    /// "Unknown". A blank title is ignored so a track can't lose its name.
    func editMetadata(_ track: Track, title: String, artist: String) {
        guard let index = tracks.firstIndex(where: { $0.id == track.id }) else { return }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)

        if !trimmedTitle.isEmpty, tracks[index].title != trimmedTitle {
            if tracks[index].originalTitle == nil {
                tracks[index].originalTitle = tracks[index].title
            }
            tracks[index].title = trimmedTitle
        }

        let newArtist = trimmedArtist.isEmpty ? "Unknown" : trimmedArtist
        if tracks[index].artist != newArtist {
            tracks[index].artist = newArtist
        }
        save()
        if tracks[index].sentToWatch { syncWatch() }
    }

    /// An album's **Edit** sheet: its name (the folder's) and one artist for
    /// every track in it. The artist is written in a single change to the
    /// library rather than track by track — a record's worth of edits is one
    /// redraw, and the folder's agreed artist (and with it the Discography
    /// button) is re-derived from the result.
    func editAlbum(_ folder: Folder, name: String, artist: String) {
        if name.trimmingCharacters(in: .whitespacesAndNewlines) != folder.name {
            renameFolder(folder, to: name)
        }
        let trimmedArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedArtist.isEmpty else { return }
        var updated = tracks
        var changed = false
        var touchesWatch = false
        for index in updated.indices
        where updated[index].folderID == folder.id && !updated[index].isArchived
            && updated[index].artist != trimmedArtist {
            updated[index].artist = trimmedArtist
            changed = true
            touchesWatch = touchesWatch || updated[index].sentToWatch
        }
        guard changed else { return }
        tracks = updated
        save()
        // The artists are part of what `tracks.json` records.
        refreshTracklistSidecar(folder.id)
        if touchesWatch { syncWatch() }
        appLog("Album \"\(folder.name)\": artist set to \"\(trimmedArtist)\" on every track.",
               level: .success, category: "Library")
    }

    /// Swaps a track's file for its trimmed copy (the Player's **Trim**),
    /// keeping everything else that makes it this track — its id, folder and
    /// place in it, pins, plays and art — and moving what's measured in time
    /// along with the cut: the length, a saved playhead, chapter markers (a
    /// chapter cut away entirely goes; one cut into is clipped).
    ///
    /// Answers the *old* file's location, for the caller to remove once
    /// nothing is reading it — the player may still have it open. Synced
    /// tracks aren't trimmed: their file is someone's own, mirrored from a
    /// folder outside the app.
    func applyTrim(to trackID: UUID, fileName: String, duration: Double,
                   removedFromStart start: Double) -> URL? {
        guard let index = tracks.firstIndex(where: { $0.id == trackID }),
              !tracks[index].isSynced else { return nil }
        var track = tracks[index]
        let oldURL = track.fileURL
        track.fileName = fileName
        track.duration = duration
        track.lastPosition = min(max(0, track.lastPosition - start), duration)
        track.chapters = track.chapters.compactMap { chapter in
            let from = max(0, chapter.start - start)
            let to = min(duration, chapter.end - start)
            guard to > from else { return nil }
            return Chapter(id: chapter.id, title: chapter.title, start: from, end: to)
        }
        tracks[index] = track
        save()
        if track.sentToWatch { syncWatch() }
        return oldURL
    }

    /// Archives or unarchives a track.
    func setArchived(_ track: Track, _ archived: Bool) {
        guard let index = tracks.firstIndex(where: { $0.id == track.id }) else { return }
        tracks[index].isArchived = archived
        save()
    }

    /// Classifies a track as a song or podcast. Switching to song clears any
    /// saved playhead (songs always start from the beginning).
    func setKind(_ track: Track, _ kind: TrackKind) {
        guard let index = tracks.firstIndex(where: { $0.id == track.id }) else { return }
        tracks[index].kind = kind
        if kind == .song { tracks[index].lastPosition = 0 }
        save()
    }

    /// Applies an AI organization result to a track in one save: sets the
    /// music/podcast kind and, for music, a clean title and artist when the model
    /// supplied them. A title change records `originalTitle` (like a manual
    /// rename) so "Reset to Original" can still restore the download title.
    func applyAIOrganization(to id: UUID, kind: TrackKind, cleanTitle: String?, artist: String?) {
        guard let index = tracks.firstIndex(where: { $0.id == id }) else { return }

        tracks[index].kind = kind
        if kind == .song { tracks[index].lastPosition = 0 }

        if let cleanTitle, !cleanTitle.isEmpty, tracks[index].title != cleanTitle {
            if tracks[index].originalTitle == nil {
                tracks[index].originalTitle = tracks[index].title
            }
            tracks[index].title = cleanTitle
        }

        if let artist, !artist.isEmpty {
            tracks[index].artist = artist
        }

        save()
    }

    /// Records a freshly fetched album-art file on a track (the image itself
    /// is already written to `AppPaths.artwork` — this just points the track
    /// at it). Called best-effort after a download; see `ArtworkFetcher`.
    func setArtwork(for id: UUID, fileName: String) {
        guard let index = tracks.firstIndex(where: { $0.id == id }),
              tracks[index].artworkFileName != fileName else { return }
        tracks[index].artworkFileName = fileName
        save()
    }

    /// Records a captured subtitle file on a track (the WebVTT itself is
    /// already written to `AppPaths.subtitles`). Called best-effort after a
    /// video download; see `SubtitleFetcher`.
    func setSubtitles(for id: UUID, fileName: String) {
        guard let index = tracks.firstIndex(where: { $0.id == id }),
              tracks[index].subtitleFileName != fileName else { return }
        tracks[index].subtitleFileName = fileName
        save()
    }

    /// Records chapter markers captured after the track landed. Chapters
    /// aren't in the stream the extractors resolve, so reading them costs a
    /// metadata-only yt-dlp lookup — a full second inside the Python gate. The
    /// queue slot isn't free until the track is added, so paying that before
    /// the add delayed the *next* download; it's paid afterwards instead and
    /// patched in here, exactly as artwork and subtitles are.
    func setChapters(for id: UUID, chapters: [Chapter]) {
        // Never overwrite markers the extractor already supplied — a
        // `Chapter` carries a fresh UUID per parse, so equality can't tell
        // "the same chapters again" from "different ones"; "we already have
        // some" is the question that actually matters.
        guard !chapters.isEmpty,
              let index = tracks.firstIndex(where: { $0.id == id }),
              tracks[index].chapters.isEmpty else { return }
        tracks[index].chapters = chapters
        save()
    }

    /// The folder equivalent: points a folder at a cover already written to
    /// `AppPaths.folderArtwork`. An album downloaded whole from a discography
    /// wears its release cover in the Library's folder list this way — and a
    /// folder handed a release's cover *is* an album, which is what flags it
    /// as one for the folder grid and the discography button.
    func setFolderArtwork(for id: UUID, fileName: String) {
        guard let index = folders.firstIndex(where: { $0.id == id }),
              folders[index].artworkFileName != fileName || !folders[index].isAlbum else { return }
        folders[index].artworkFileName = fileName
        folders[index].isAlbum = true
        // A real cover supersedes the stand-in colour.
        folders[index].albumColorHex = nil
        saveFolders()
        refreshTracklistSidecar(id)
    }

    /// Records a podcast's playhead. No-ops for tiny changes to limit churn.
    /// Forwards the new position to the watch when the track is a podcast that's
    /// been sent there, so the two stay in sync.
    func updatePosition(for id: UUID, to position: Double) {
        guard let index = tracks.firstIndex(where: { $0.id == id }) else { return }
        guard abs(tracks[index].lastPosition - position) >= 1 else { return }
        tracks[index].lastPosition = position
        save()
        // Stopping in the closing credits is as good as the end.
        let track = tracks[index]
        if track.isVideo, track.duration > 0, position >= track.duration * 0.98 {
            setWatched(id, true)
        }
        if tracks[index].kind == .podcast, tracks[index].sentToWatch {
            WatchSync.shared.sendPosition(id: id, position: position)
        }
    }

    /// Applies a podcast playhead update received *from* the watch. Updates the
    /// saved position only (active phone playback is untouched) and does not echo
    /// it back to the watch.
    func applyWatchPosition(_ id: UUID, _ position: Double) {
        guard let index = tracks.firstIndex(where: { $0.id == id }) else { return }
        guard abs(tracks[index].lastPosition - position) >= 1 else { return }
        tracks[index].lastPosition = position
        save()
    }

    /// Swaps one track for another that has just arrived: **Convert to
    /// Video/Audio**, which re-downloads the same source in the other format,
    /// and **Find Alternative**, which brings back a different recording of
    /// the same song.
    ///
    /// The replacement inherits everything that describes the *song* rather
    /// than the file — name, artist, classification, album art — joins the
    /// folder the original was in, and takes its place in it. Only then does
    /// the original, file and all, leave the library: called after the new
    /// file is on disk, so a download that failed never costs the original.
    ///
    /// The name and the place are what the caller cannot supply. A conversion
    /// used to come back wearing the raw video title, throwing away a rename
    /// or an AI-cleaned name; and either kind of replacement, added at the top
    /// of the library like any download, arrived at the *head* of the record
    /// it joined rather than in the slot the song it replaced was sitting in.
    func replaceTrack(originalID: UUID, with newID: UUID) {
        guard originalID != newID,
              let original = tracks.first(where: { $0.id == originalID }),
              let arriving = tracks.first(where: { $0.id == newID }) else { return }
        if let artworkName = original.artworkFileName, arriving.artworkFileName == nil {
            // Copy (not move): `delete` below removes the original's file.
            let newName = "\(newID.uuidString).jpg"
            let source = AppPaths.artwork.appendingPathComponent(artworkName)
            let destination = AppPaths.artwork.appendingPathComponent(newName)
            try? FileManager.default.removeItem(at: destination)
            if (try? FileManager.default.copyItem(at: source, to: destination)) != nil {
                setArtwork(for: newID, fileName: newName)
            }
        }
        guard let newIndex = tracks.firstIndex(where: { $0.id == newID }) else { return }
        // The replacement is the same song in a different file, so it wears
        // the name, artist and classification the original had rather than
        // whatever the download happened to be called. The download's own
        // title is kept as the "original" so Edit Metadata ▸ Reset still has
        // somewhere to go back to.
        let downloadedAs = tracks[newIndex].title
        tracks[newIndex].title = original.title
        tracks[newIndex].artist = original.artist
        tracks[newIndex].kind = original.kind
        if tracks[newIndex].originalTitle == nil, downloadedAs != original.title {
            tracks[newIndex].originalTitle = downloadedAs
        }
        // It joins the folder the original was in. The queue path already
        // filed it there (the job carried the folder), but a replacement saved
        // straight out of the preview modal arrives unfiled — and when the
        // destination is a synced folder, filing it is also what moves its
        // file into the sync store.
        if tracks[newIndex].folderID != original.folderID {
            setFolder(tracks[newIndex], original.folderID)
        }
        // And it takes the original's *place*. A folder shows its tracks in
        // the order they sit in the master array, so a replacement left at the
        // top of the library would arrive at the head of the record it joined
        // — which is not where the song it replaced was.
        if let liveIndex = tracks.firstIndex(where: { $0.id == newID }) {
            let moving = tracks.remove(at: liveIndex)
            let slot = tracks.firstIndex(where: { $0.id == originalID }) ?? 0
            tracks.insert(moving, at: slot)
        }
        delete(original)
        refreshTracklistSidecar(original.folderID)
        appLog("Replaced \"\(original.title)\" with the new download, in the same place.",
               level: .success, category: "Queue")
    }

    /// Puts a **second copy** of a track into another folder: its own file,
    /// its own id, its own row — so the same song can sit in a mixtape and on
    /// the record it came from without either being a reference to the other.
    ///
    /// A copy rather than a shared reference because everything else about a
    /// track is per-track: rename one, give it different art, send it to the
    /// watch, sync it to a local folder, and none of that should reach the
    /// other. The cost is a duplicated file, which for a song is a few
    /// megabytes and for the alternative — a library where deleting a track
    /// from one playlist silently guts another — is not a cost at all.
    ///
    /// The copy lands at the **end** of the destination folder, which is where
    /// adding something to a playlist puts it.
    @discardableResult
    func copy(_ track: Track, toFolder folderID: UUID) -> Track? {
        guard let source = tracks.first(where: { $0.id == track.id }),
              folder(withID: folderID) != nil else { return nil }
        let last = (source.fileName as NSString).lastPathComponent
        let base = (last as NSString).deletingPathExtension
        let ext = (last as NSString).pathExtension
        let fileName = AppPaths.uniqueDocumentName(base: base, ext: ext)
        do {
            try FileManager.default.copyItem(at: source.fileURL,
                                             to: AppPaths.documents.appendingPathComponent(fileName))
        } catch {
            appLog("Couldn't copy \"\(source.title)\": \(error.localizedDescription)",
                   level: .error, category: "Library")
            return nil
        }
        var duplicate = Track(
            title: source.title,
            artist: source.artist,
            fileName: fileName,
            sourceURL: source.sourceURL,
            duration: source.duration,
            kind: source.kind,
            isVideo: source.isVideo,
            folderID: folderID,
            originalTitle: source.originalTitle,
            chapters: source.chapters)
        // Artwork and captions are per-track files named after the id, so the
        // copy gets its own of each rather than pointing at the original's —
        // deleting either track has to be able to take its own files with it.
        duplicate.artworkFileName = copiedSidecar(source.artworkFileName,
                                                  in: AppPaths.artwork, for: duplicate.id, ext: "jpg")
        duplicate.subtitleFileName = copiedSidecar(source.subtitleFileName,
                                                   in: AppPaths.subtitles, for: duplicate.id, ext: "vtt")
        // At the end of the destination folder, and nowhere near the tracks
        // that merely happen to sit next to it in the array.
        let slot = (tracks.lastIndex { $0.folderID == folderID }).map { $0 + 1 } ?? 0
        tracks.insert(duplicate, at: min(slot, tracks.count))
        save()
        // A synced destination wants the file in its own store, and the move
        // across that boundary is the one `setFolder` already knows how to do.
        setFolder(duplicate, folderID)
        refreshTracklistSidecar(folderID)
        appLog("Copied \"\(source.title)\" into \"\(folder(withID: folderID)?.name ?? "a folder")\".",
               level: .success, category: "Library")
        return tracks.first { $0.id == duplicate.id }
    }

    /// Duplicates one of a track's app-local sidecar files (artwork, captions)
    /// under the copy's own id. Nil when there was nothing to copy, or when
    /// the copy failed — both of which just leave the duplicate without it.
    private func copiedSidecar(_ name: String?, in directory: URL,
                               for id: UUID, ext: String) -> String? {
        guard let name else { return nil }
        let newName = "\(id.uuidString).\(ext)"
        let destination = directory.appendingPathComponent(newName)
        try? FileManager.default.removeItem(at: destination)
        guard (try? FileManager.default.copyItem(at: directory.appendingPathComponent(name),
                                                 to: destination)) != nil else { return nil }
        return newName
    }

    /// Removes a track from the library and deletes its audio file from disk.
    /// A synced track's replica copy is queued for removal too.
    func delete(_ track: Track) {
        guard let current = tracks.first(where: { $0.id == track.id }) else { return }
        try? FileManager.default.removeItem(at: current.fileURL)
        if let art = current.artworkFileURL {
            try? FileManager.default.removeItem(at: art)
        }
        if let captions = current.subtitleFileURL {
            try? FileManager.default.removeItem(at: captions)
        }
        if current.isSynced {
            exportOp(.removeRemote(rel: current.fileName), rootID: current.syncRootID)
        }
        tracks.removeAll { $0.id == track.id }
        // The pinned folder holds ids, and `pinnedRecentTracks` already drops
        // one it can't resolve — but leaving it in the file means the id
        // outlives the track for good, and a fresh track can never reuse it to
        // reappear pinned out of nowhere. Deleting the track deletes the pin.
        unpinFromRecent(current.id)
        save()
        if current.sentToWatch { syncWatch() }
    }

    /// Deletes every track matching `predicate` in one pass — one save and at
    /// most one watch sync, however many go. (Calling `delete(_:)` in a loop
    /// would write the index once per track.)
    private func deleteTracks(where predicate: (Track) -> Bool) {
        let doomed = tracks.filter(predicate)
        guard !doomed.isEmpty else { return }
        var wasOnWatch = false
        for track in doomed {
            try? FileManager.default.removeItem(at: track.fileURL)
            if let art = track.artworkFileURL {
                try? FileManager.default.removeItem(at: art)
            }
            if let captions = track.subtitleFileURL {
                try? FileManager.default.removeItem(at: captions)
            }
            if track.isSynced {
                exportOp(.removeRemote(rel: track.fileName), rootID: track.syncRootID)
            }
            if track.sentToWatch { wasOnWatch = true }
        }
        let ids = Set(doomed.map(\.id))
        tracks.removeAll { ids.contains($0.id) }
        save()
        if wasOnWatch { syncWatch() }
    }

    func delete(at offsets: IndexSet) {
        let wasOnWatch = offsets.contains { tracks[$0].sentToWatch }
        for index in offsets {
            try? FileManager.default.removeItem(at: tracks[index].fileURL)
            if let art = tracks[index].artworkFileURL {
                try? FileManager.default.removeItem(at: art)
            }
            if let captions = tracks[index].subtitleFileURL {
                try? FileManager.default.removeItem(at: captions)
            }
            if tracks[index].isSynced {
                exportOp(.removeRemote(rel: tracks[index].fileName), rootID: tracks[index].syncRootID)
            }
        }
        tracks.remove(atOffsets: offsets)
        save()
        if wasOnWatch { syncWatch() }
    }
}
