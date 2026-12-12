import Foundation

// MARK: - The two files

/// The **Shared Download List**: songs and videos picked on a computer — by
/// the Safari extension in `offline-listen-extension/` — for this app to
/// download, plus this app's account of what became of each one.
///
/// Both live in one folder the user chooses on each side (iCloud Drive,
/// Dropbox, anything Files can reach), as **two files with one writer each**:
///
///  - `offline-listen-shared-list.json` — the list. Written only by the
///    extension; this app only reads it.
///  - `offline-listen-shared-status.json` — what this app did with each item
///    (queued, downloading, downloaded, failed, cancelled). Written only by
///    this app; the extension only reads it.
///
/// One file written from both ends would be edited on two machines with a
/// sync service in between, and a cloud drive settles that by keeping one
/// side's version (iCloud) or both as a "conflicted copy" (Dropbox) — either
/// way an item added on the Mac or a download confirmed on the phone could
/// vanish. With a writer per file there is nothing to conflict over: each
/// side rewrites only what it owns, from its own record of it.
///
/// The formats are mirrored by `Extension/SharedListFile.swift` in the
/// extension project; change them together.
enum SharedListFiles {
    static let list = "offline-listen-shared-list.json"
    static let status = "offline-listen-shared-status.json"
    static let listFormat = "offline-listen.shared-list"
    static let statusFormat = "offline-listen.shared-status"
}

/// The list file as the extension writes it.
struct SharedListDocument: Codable {
    var format: String?
    var version: Int?
    var updatedAt: String?
    var items: [SharedListItem]
}

/// One thing to download: a single track or video, in one format.
struct SharedListItem: Codable, Identifiable, Equatable {
    /// Assigned by the extension when the item is added; what the status
    /// file is keyed by.
    let id: String
    /// A Spotify track link or a YouTube watch link, normalised by the
    /// extension (`https://open.spotify.com/track/…`,
    /// `https://www.youtube.com/watch?v=…`).
    let url: String
    /// "audio" or "video". Spotify items are always audio.
    let mode: String
    /// "spotify" or "youtube" — informational.
    var source: String?
    /// What the page was showing when it was added. Display only: the
    /// download names the track itself, as a pasted link would.
    var title: String?
    var artist: String?
    var addedAt: String?
    /// The track's length in seconds, as the page showed it. Only the
    /// built-in browser's items carry it (the extension's file leaves it
    /// out); without Spotify credentials it's what keeps a title search from
    /// taking a live version or a cover (`DownloadJob.pageTrack`).
    var duration: Double? = nil

    var downloadMode: DownloadMode { DownloadMode(rawValue: mode) ?? .audio }
}

/// What became of one item, as this app reports it.
enum SharedItemState: String, Codable {
    case queued
    case downloading
    case downloaded
    case failed
    case cancelled
}

/// One item's entry in the status file.
struct SharedStatusEntry: Codable, Equatable {
    /// A `SharedItemState` raw value. Kept as a string so a status file from
    /// a later build with a state this one doesn't know still decodes.
    var state: String
    /// ISO 8601, when this entry last changed.
    var updatedAt: String
    /// Why it failed, for a failure.
    var message: String?
    /// The title and artist the finished track landed with — the app's own
    /// naming, so the extension can say what actually arrived.
    var title: String?
    var artist: String?
    /// ISO 8601, set once the item first finished downloading.
    var downloadedAt: String?

    var itemState: SharedItemState? { SharedItemState(rawValue: state) }
}

/// The status file as this app writes it.
struct SharedStatusDocument: Codable {
    var format: String = SharedListFiles.statusFormat
    var version: Int = 1
    var updatedAt: String
    var items: [String: SharedStatusEntry]
}

/// The list's own failures, reported on the job that tripped them.
enum SharedListError: LocalizedError {
    /// A Spotify album, playlist or artist on the list. The list holds single
    /// tracks and videos — a collection would need the selection popup, and
    /// one item couldn't say which of its tracks had arrived.
    case notASingleTrack

    var errorDescription: String? {
        switch self {
        case .notASingleTrack:
            return "The shared list holds single tracks and videos — download an album or playlist from the Download field instead."
        }
    }
}

/// What a press of **Download Shared List** came to, for the Download tab to
/// say when it isn't obvious from the queue filling up.
enum SharedListOutcome: Identifiable, Equatable {
    /// This many items went into the queue.
    case queued(count: Int, alreadyDownloaded: Int, alreadyQueued: Int)
    /// The list was read and there was nothing on it this app hasn't
    /// already downloaded or isn't already downloading.
    case nothingNew(total: Int, alreadyDownloaded: Int, alreadyQueued: Int)
    /// The folder holds no list yet.
    case noList(folder: String)
    /// The folder couldn't be opened (provider offline, folder gone).
    case unreachable(folder: String)
    /// The list was there but couldn't be read or understood.
    case unreadable(String)

    var id: String { String(describing: self) }

    var title: String {
        switch self {
        case .queued: return "Shared List"
        case .nothingNew: return "Nothing New"
        case .noList: return "No Shared List Yet"
        case .unreachable: return "Folder Unavailable"
        case .unreadable: return "Couldn't Read the Shared List"
        }
    }

    var message: String {
        switch self {
        case .queued(let count, let downloaded, let inQueue):
            var parts = ["Queued \(count) item\(count == 1 ? "" : "s")."]
            if downloaded > 0 { parts.append("\(downloaded) already downloaded.") }
            if inQueue > 0 { parts.append("\(inQueue) already in the queue.") }
            return parts.joined(separator: " ")
        case .nothingNew(let total, let downloaded, let inQueue):
            if total == 0 { return "The shared list is empty." }
            var parts = ["All \(total) item\(total == 1 ? " is" : "s are") accounted for"]
            var detail: [String] = []
            if downloaded > 0 { detail.append("\(downloaded) downloaded") }
            if inQueue > 0 { detail.append("\(inQueue) in the queue") }
            if !detail.isEmpty { parts.append(": " + detail.joined(separator: ", ")) }
            return parts.joined() + "."
        case .noList(let folder):
            return "“\(folder)” has no \(SharedListFiles.list) in it yet. Add something with the Safari extension first, and check the extension is saving to this same folder."
        case .unreachable(let folder):
            return "“\(folder)” couldn't be opened. If it's in a cloud drive, check you're online and signed in, or choose the folder again in Settings ▸ Shared Download List."
        case .unreadable(let reason):
            return reason
        }
    }
}

// MARK: - The store

/// Reads the Shared Download List into the queue and keeps its status file
/// up to date.
///
/// The folder is its own bookmark, separate from Local Sync's roots and the
/// Every Noise data folder (the same reasoning as `ENDataFolder`): the list
/// and the music mirror have nothing to do with each other, and pointing one
/// at a folder mustn't adopt it as the other.
///
/// Status is kept locally (`Documents/shared-list-status.json`) and the
/// status file in the folder is written *from* it, so a folder that's
/// offline when a download lands costs nothing — the next write carries it.
/// A **downloaded** entry is sticky: a later cancel or failure of the same
/// item (a restart from the Download tab, say) doesn't take back a track that
/// is already in the library.
@MainActor
final class SharedDownloadListStore: ObservableObject, TrackedItemRecorder {
    /// The folder's name, kept even while it can't be resolved so Settings
    /// can say which folder is missing. Nil when none is configured.
    @Published private(set) var folderName: String?
    /// True while **Download Shared List** is reading the folder.
    @Published private(set) var isFetching = false
    /// What the last press came to, for the Download tab's alert. Cleared by
    /// the alert.
    @Published var lastOutcome: SharedListOutcome?
    /// The same for a press in the built-in browser's sidebar, which says it
    /// in place (see `downloadList(using:inline:)`).
    @Published var inlineOutcome: SharedListOutcome?
    /// The list as last read (`downloadList` or `refresh`), for the browser's
    /// sidebar. Empty until the folder has been read once.
    @Published private(set) var items: [SharedListItem] = []
    /// True while `refresh` is reading the folder.
    @Published private(set) var isReading = false
    /// Why the last `refresh` came back empty-handed, if it did.
    @Published private(set) var readProblem: SharedListOutcome?

    private var folderURL: URL?
    private var accessingFolder = false
    /// Item id → what became of it. The source of truth for the status file;
    /// published so the browser's sidebar redraws as downloads move.
    @Published private(set) var statuses: [String: SharedStatusEntry] = [:]
    /// The pending write of the status file — writes are coalesced, since a
    /// single download reports three or four states in quick succession.
    private var pendingWrite: Task<Void, Never>?

    private static let bookmarkKey = "sharedListFolderBookmark"
    private static var localStatusURL: URL {
        AppPaths.documents.appendingPathComponent("shared-list-status.json")
    }
    /// How long a status change waits for others before the file is written.
    private static let writeDelay: UInt64 = 2_000_000_000

    init() {
        loadLocalStatuses()
        resolve()
    }

    var isConfigured: Bool { folderName != nil }
    var folderUnreachable: Bool { isConfigured && folderURL == nil }

    // MARK: Configuration

    /// Adopts a folder picked in Settings. The caller must still hold its
    /// security scope (the file importer grants it) for the bookmark.
    @discardableResult
    func choose(_ folder: URL) -> Bool {
        let accessing = folder.startAccessingSecurityScopedResource()
        defer { if accessing { folder.stopAccessingSecurityScopedResource() } }
        do {
            let bookmark = try folder.bookmarkData()
            UserDefaults.standard.set(bookmark, forKey: Self.bookmarkKey)
        } catch {
            appLog("Couldn't bookmark the shared list folder: \(error.localizedDescription)",
                   level: .error, category: "Shared List")
            return false
        }
        release()
        resolve()
        appLog("Shared Download List folder set to \"\(folder.lastPathComponent)\".",
               level: .success, category: "Shared List")
        // Whatever this app has already done with the list's items goes into
        // the new folder straight away.
        if !statuses.isEmpty { scheduleWrite(immediately: true) }
        return folderURL != nil
    }

    /// Forgets the folder. Its files stay where they are, and the local
    /// status record is kept, so choosing the folder again picks up where it
    /// left off.
    func clear() {
        release()
        UserDefaults.standard.removeObject(forKey: Self.bookmarkKey)
        folderName = nil
        items = []
        readProblem = nil
        inlineOutcome = nil
        appLog("Stopped using a Shared Download List folder.", category: "Shared List")
    }

    private func resolve() {
        guard let bookmark = UserDefaults.standard.data(forKey: Self.bookmarkKey) else { return }
        var stale = false
        do {
            let resolved = try URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &stale)
            folderName = resolved.lastPathComponent
            // iOS hands out a security scope with the bookmark; the Mac app
            // isn't sandboxed and has none to open, so a false here is only
            // fatal where a read then fails.
            accessingFolder = resolved.startAccessingSecurityScopedResource()
            if stale, let fresh = try? resolved.bookmarkData() {
                UserDefaults.standard.set(fresh, forKey: Self.bookmarkKey)
            }
            folderURL = resolved
        } catch {
            folderURL = nil
            appLog("Couldn't open the shared list folder: \(error.localizedDescription)",
                   level: .warning, category: "Shared List")
        }
    }

    private func release() {
        if accessingFolder { folderURL?.stopAccessingSecurityScopedResource() }
        accessingFolder = false
        folderURL = nil
    }

    // MARK: Download Shared List

    /// Reads the newest list from the folder and queues every item this app
    /// hasn't downloaded and isn't already downloading. Videos take the best
    /// quality on offer without asking (see `DownloadManager.enqueueShared`).
    /// The outcome goes to `lastOutcome` (the Download tab's alert), or with
    /// `inline` to `inlineOutcome`, which the built-in browser's sidebar
    /// shows in place — an alert bound in another tab would try to present
    /// from a screen that isn't up.
    func downloadList(using downloads: DownloadManager, inline: Bool = false) {
        guard !isFetching else { return }
        isFetching = true
        appLog("Reading the shared list…", category: "Shared List")
        Task {
            defer { isFetching = false }
            let outcome: SharedListOutcome
            switch await readFolder() {
            case .failed(let problem):
                outcome = problem
            case .read(let items):
                var fresh: [SharedListItem] = []
                var downloaded = 0
                var inQueue = 0
                for item in items {
                    if statuses[item.id]?.itemState == .downloaded {
                        downloaded += 1
                    } else if downloads.hasUnfinishedJob(forSharedItem: item.id) {
                        inQueue += 1
                    } else {
                        fresh.append(item)
                    }
                }
                appLog("Shared list: \(items.count) item(s) — \(fresh.count) to queue, \(downloaded) downloaded, \(inQueue) already queued.",
                       category: "Shared List")
                if fresh.isEmpty {
                    outcome = .nothingNew(total: items.count, alreadyDownloaded: downloaded,
                                          alreadyQueued: inQueue)
                } else {
                    downloads.enqueueShared(fresh)
                    outcome = .queued(count: fresh.count, alreadyDownloaded: downloaded,
                                      alreadyQueued: inQueue)
                }
                // The status file is brought up to date even when nothing new
                // was queued: the folder may be new, or last time's write may
                // not have reached it.
                scheduleWrite(immediately: true)
            }
            if inline { inlineOutcome = outcome } else { lastOutcome = outcome }
        }
    }

    /// Reads the list and the status file without queueing anything, so the
    /// browser's sidebar can show what's on the list and how each item went.
    func refresh() async {
        guard isConfigured, !isFetching, !isReading else { return }
        isReading = true
        defer { isReading = false }
        switch await readFolder() {
        case .read:
            readProblem = nil
        case .failed(let problem):
            readProblem = problem
        }
    }

    /// What this app last reported for an item, if anything.
    func status(for itemID: String) -> SharedStatusEntry? {
        statuses[itemID]
    }

    private enum FolderRead {
        case read([SharedListItem])
        case failed(SharedListOutcome)
    }

    /// Reads the newest list and status file from the folder. Another device
    /// on the same folder may have downloaded some items already, so its
    /// statuses are folded in first; the list's items become `items`.
    private func readFolder() async -> FolderRead {
        if folderURL == nil { resolve() }
        guard let folder = folderURL else {
            return .failed(.unreachable(folder: folderName ?? "The shared list folder"))
        }
        let name = folderName ?? folder.lastPathComponent
        let listData = await Self.readNewest(folder.appendingPathComponent(SharedListFiles.list))
        let statusData = try? await Self.readNewest(folder.appendingPathComponent(SharedListFiles.status)).get()

        if let statusData,
           let remote = try? JSONDecoder().decode(SharedStatusDocument.self, from: statusData) {
            adopt(remote.items)
        }

        let data: Data
        switch listData {
        case .success(let read):
            data = read
        case .failure(let error):
            if Self.isMissingFile(error) {
                appLog("No shared list in \"\(name)\" yet.", level: .warning, category: "Shared List")
                items = []
                return .failed(.noList(folder: name))
            }
            appLog("Couldn't read the shared list: \(error.localizedDescription)",
                   level: .error, category: "Shared List")
            return .failed(.unreachable(folder: name))
        }

        let document: SharedListDocument
        do {
            document = try JSONDecoder().decode(SharedListDocument.self, from: data)
        } catch {
            appLog("The shared list isn't in a format this app reads: \(error.localizedDescription)",
                   level: .error, category: "Shared List")
            return .failed(.unreadable("\(SharedListFiles.list) in “\(name)” isn't in a format this version of Offline Listen understands."))
        }

        let read = document.items.filter {
            !$0.id.isEmpty && !$0.url.trimmingCharacters(in: .whitespaces).isEmpty
        }
        items = read
        return .read(read)
    }

    // MARK: Status

    /// Records what became of one item — called by `DownloadManager` as a
    /// shared item's job moves through the queue.
    func record(_ itemID: String, state: SharedItemState, message: String? = nil,
                title: String? = nil, artist: String? = nil) {
        let previous = statuses[itemID]
        if previous?.itemState == .downloaded && state != .downloaded { return }
        let now = Self.timestamp()
        let entry = SharedStatusEntry(
            state: state.rawValue,
            updatedAt: now,
            message: state == .failed ? message : nil,
            title: title ?? previous?.title,
            artist: artist ?? previous?.artist,
            downloadedAt: state == .downloaded ? (previous?.downloadedAt ?? now) : previous?.downloadedAt)
        // Same state, same words: nothing for the extension to learn.
        if let previous, previous.state == entry.state, previous.message == entry.message,
           previous.title == entry.title, previous.artist == entry.artist {
            return
        }
        statuses[itemID] = entry
        if state == .downloaded {
            appLog("Shared list item downloaded: \(title ?? itemID)", level: .success, category: "Shared List")
        }
        saveLocalStatuses()
        scheduleWrite()
    }

    /// Takes in another device's account of the list: anything it downloaded
    /// counts here too, and otherwise the newer word wins.
    private func adopt(_ remote: [String: SharedStatusEntry]) {
        let merged = Self.merge(statuses, remote)
        guard merged != statuses else { return }
        statuses = merged
        saveLocalStatuses()
    }

    nonisolated static func merge(_ local: [String: SharedStatusEntry],
                                  _ remote: [String: SharedStatusEntry]) -> [String: SharedStatusEntry] {
        var merged = local
        for (id, theirs) in remote {
            guard let ours = merged[id] else {
                merged[id] = theirs
                continue
            }
            let oursDone = ours.itemState == .downloaded
            let theirsDone = theirs.itemState == .downloaded
            if theirsDone && !oursDone {
                merged[id] = theirs
            } else if theirsDone == oursDone && theirs.updatedAt > ours.updatedAt {
                // ISO 8601 in UTC sorts as text.
                merged[id] = theirs
            }
        }
        return merged
    }

    private func scheduleWrite(immediately: Bool = false) {
        pendingWrite?.cancel()
        pendingWrite = Task { [weak self] in
            if !immediately {
                try? await Task.sleep(nanoseconds: Self.writeDelay)
            }
            guard !Task.isCancelled else { return }
            self?.writeStatusFile()
        }
    }

    /// Writes the status file into the folder, merged with whatever is there
    /// (a second device on the same folder keeps its entries).
    private func writeStatusFile() {
        guard let folder = folderURL else { return }
        let local = statuses
        let url = folder.appendingPathComponent(SharedListFiles.status)
        Task.detached(priority: .utility) {
            let remote = Self.readCoordinated(url).flatMap { data in
                try? JSONDecoder().decode(SharedStatusDocument.self, from: data)
            }?.items ?? [:]
            let document = SharedStatusDocument(updatedAt: Self.timestamp(),
                                                items: Self.merge(local, remote))
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            guard let data = try? encoder.encode(document) else { return }
            Self.coordinatedWrite(data, to: url)
        }
    }

    private func loadLocalStatuses() {
        guard let data = try? Data(contentsOf: Self.localStatusURL),
              let document = try? JSONDecoder().decode(SharedStatusDocument.self, from: data) else { return }
        statuses = document.items
    }

    private func saveLocalStatuses() {
        let document = SharedStatusDocument(updatedAt: Self.timestamp(), items: statuses)
        do {
            try JSONEncoder().encode(document).write(to: Self.localStatusURL, options: .atomic)
        } catch {
            appLog("Couldn't save the shared list's status: \(error.localizedDescription)",
                   level: .warning, category: "Shared List")
        }
    }

    // MARK: File access

    nonisolated static func timestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: Date())
    }

    nonisolated private static func isMissingFile(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain,
           ns.code == NSFileReadNoSuchFileError || ns.code == NSFileNoSuchFileError {
            return true
        }
        if ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOENT) { return true }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error { return isMissingFile(underlying) }
        return false
    }

    /// Reads a file in the folder at its newest. For iCloud Drive that means
    /// asking for the latest version and waiting (a little) for it to land —
    /// a file that's already on the device can still be an older copy than
    /// the one the Mac just wrote. Other providers fetch on the coordinated
    /// read itself.
    nonisolated private static func readNewest(_ url: URL) async -> Result<Data, Error> {
        var probe = url
        if (try? probe.resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem == true {
            try? FileManager.default.startDownloadingUbiquitousItem(at: url)
            for _ in 0..<20 {
                probe.removeAllCachedResourceValues()
                let status = (try? probe.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]))?
                    .ubiquitousItemDownloadingStatus
                if status == .current { break }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        return await Task.detached(priority: .userInitiated) {
            var coordinationError: NSError?
            var result: Result<Data, Error> = .failure(CocoaError(.fileReadUnknown))
            NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readURL in
                do {
                    result = .success(try Data(contentsOf: readURL))
                } catch {
                    result = .failure(error)
                }
            }
            if let coordinationError { return .failure(coordinationError) }
            return result
        }.value
    }

    nonisolated private static func readCoordinated(_ url: URL) -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        var data: Data?
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readURL in
            data = try? Data(contentsOf: readURL)
        }
        return data
    }

    nonisolated private static func coordinatedWrite(_ data: Data, to url: URL) {
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing,
                                       error: &coordinationError) { writeURL in
            do {
                try data.write(to: writeURL, options: .atomic)
                appLog("Wrote \(SharedListFiles.status) to the shared list folder.",
                       level: .debug, category: "Shared List")
            } catch {
                appLog("Couldn't write the shared list's status file: \(error.localizedDescription)",
                       level: .warning, category: "Shared List")
            }
        }
        if let coordinationError {
            appLog("Shared list folder unavailable: \(coordinationError.localizedDescription)",
                   level: .warning, category: "Shared List")
        }
    }
}
