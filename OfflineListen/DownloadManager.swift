import Foundation
#if os(iOS)
import BackgroundTasks
import UIKit
#endif

/// One item in the download queue. An `ObservableObject` so each row updates
/// independently as its state/progress changes.
@MainActor
final class DownloadJob: ObservableObject, Identifiable {
    let id = UUID()
    let url: String
    let mode: DownloadMode
    /// When true this job doesn't download a file: it resolves a playlist URL
    /// (or a Spotify reference) into a folder and enqueues one child job per
    /// entry.
    let isPlaylist: Bool
    /// The Spotify reference this job resolves, when the queued token was a
    /// Spotify link or URI. Set on live jobs only — a restored history row
    /// re-parses its URL if it's restarted.
    let spotifyRef: SpotifyRef?
    /// The folder a finished track should be filed into, or nil for the main
    /// library list. Set on the child jobs a playlist expands into.
    let folderID: UUID?
    /// Album-art URL to fetch (best-effort) once the track lands — carried by
    /// Spotify-sourced enqueues, where the album cover is known up front.
    let artworkURL: String?
    /// The library track this download **replaces** once it lands — set by
    /// the Library's Convert to Video/Audio, which re-downloads a track's
    /// source in the other format, and by **Find Alternative**, which swaps a
    /// recording for a different one of the same song. Replacement happens
    /// only on success, so a failed job never costs the original.
    let replacesTrackID: UUID?
    /// Track metadata already known when the job was queued. A discography
    /// download knows the release's real song title and artist from Spotify,
    /// so the finished track can read properly straight away instead of
    /// wearing a YouTube video title until the AI gets to it — or for good,
    /// when there's no Anthropic key to do the cleaning.
    let knownTitle: String?
    let knownArtist: String?
    /// Which resolution a video job takes. `.ask` stops once the extractor
    /// knows what the source offers and puts the list up (see
    /// `VideoQualityChooser`); everything queued as part of a *batch* carries
    /// the standing preference instead, since forty prompts is not a feature.
    let quality: VideoQuality
    /// The release this job is one track of, set only by `enqueueAlbum` —
    /// **Download Album**. It's what folds the record's tracks into one
    /// collapsible group in the Download tab, and it's deliberately narrower
    /// than "has a `folderID`": a playlist files its picks into a folder too,
    /// and a dozen unrelated songs are a dozen downloads, not a record.
    let albumTitle: String?
    /// What the queue row should read *before* the download has resolved
    /// anything — the name and artist the list it was queued from already knew.
    ///
    /// Display only, and that's the whole point of it being separate from
    /// `knownTitle`/`knownArtist`: a Browse feed's title is a video name, not
    /// catalogue metadata, so it's worth showing in the queue but must not name
    /// the finished track or talk the AI organizer out of its go at it.
    let queuedTitle: String?
    let queuedArtist: String?
    /// The track's length as the page that queued it showed it, in seconds —
    /// carried by a Spotify link from the built-in browser (or a Shared
    /// Download List that recorded one) for `pageTrack(id:)`. Live jobs only:
    /// a row restored from history has none, and its match simply skips the
    /// length check.
    let queuedDuration: TimeInterval?
    /// The list item this job is downloading, when it came from one
    /// (`enqueueShared`): the **Shared Download List**, or — for an id
    /// starting `browser:` — the built-in browser's Added list. Carried
    /// through a Spotify link's resolution to the download it hands on to,
    /// through a restart, and across a relaunch, so the list can say what
    /// became of the item (`SharedDownloadListStore`, `BrowserListStore`).
    let sharedItemID: String?

    @Published var title: String
    /// A live sub-status shown in place of the state label while a long
    /// resolution runs ("Resolving 42 of 137…"), so a big playlist doesn't
    /// look hung. Nil for every other job.
    @Published var progressNote: String?
    /// The artist, once known — snapshotted from the finished track so restored
    /// history still reads right if the track is later deleted. The live row
    /// prefers the library track's current artist while it exists.
    @Published var artist: String? = nil
    @Published var state: State {
        didSet { if state != oldValue { onStateChange?(self) } }
    }
    /// Told whenever `state` moves. Set only on shared-list jobs, by
    /// `DownloadManager.watchShared`, which is how the list hears about
    /// every way a job can end — finished, failed, cancelled from the queue,
    /// parked at launch — without each of those places knowing about it.
    var onStateChange: (@MainActor (DownloadJob) -> Void)?
    /// The album this job files whole, when it came from the built-in
    /// browser's **Download Album** (`enqueuePageAlbum`). Live jobs only; a
    /// restart carries it over.
    var pageAlbum: PageAlbumRequest?
    @Published var progress: Double = 0
    /// The library track produced by this job, once finished (for tap-to-play).
    @Published var trackID: UUID?
    /// How many times this job has been *started* without ever reaching a
    /// verdict, carried across launches in `downloads.json`. Reset the moment
    /// the job finishes, fails or is cancelled — so it only ever counts starts
    /// that went nowhere. See `DownloadManager.maxStartAttempts`.
    var startAttempts = 0
    /// The answer this job's quality question got, once it has one — nil
    /// until then, and always nil for a job that doesn't ask. Saved with the
    /// job, so a download restarted by a relaunch (an interrupted 4K
    /// conversion, say) carries on with what was chosen instead of asking
    /// again or falling back to the standing preference.
    var qualityChoice: VideoQualityChoice?

    init(url: String, mode: DownloadMode, isPlaylist: Bool = false,
         spotifyRef: SpotifyRef? = nil, folderID: UUID? = nil,
         artworkURL: String? = nil, replacesTrackID: UUID? = nil,
         knownTitle: String? = nil, knownArtist: String? = nil,
         albumTitle: String? = nil,
         queuedTitle: String? = nil, queuedArtist: String? = nil,
         queuedDuration: TimeInterval? = nil,
         quality: VideoQuality = .best,
         sharedItemID: String? = nil) {
        self.url = url
        self.queuedDuration = queuedDuration.flatMap { $0 > 0 ? $0 : nil }
        self.mode = mode
        self.quality = quality
        self.sharedItemID = sharedItemID
        self.isPlaylist = isPlaylist
        self.spotifyRef = spotifyRef
        self.folderID = folderID
        self.artworkURL = artworkURL
        self.replacesTrackID = replacesTrackID
        self.knownTitle = Self.cleaned(knownTitle)
        self.knownArtist = Self.cleaned(knownArtist)
        self.albumTitle = Self.cleaned(albumTitle)
        self.queuedTitle = Self.cleaned(queuedTitle)
        self.queuedArtist = Self.cleaned(queuedArtist)
        // A row used to read as the raw URL until the extraction came back with
        // a title, which is the least useful thing a queue of forty links can
        // say. Anything the caller already knew goes up straight away instead —
        // the catalogue's own title first, then whatever the list it came from
        // was showing — and the extracted title replaces it when it lands.
        // (A Spotify link from the shared list arrives with the name the
        // web player was showing, which beats "Spotify track".)
        if let named = self.knownTitle ?? self.queuedTitle {
            self.title = named
        } else if let spotifyRef {
            self.title = DownloadJob.spotifyPlaceholder(for: spotifyRef)
        } else {
            self.title = isPlaylist ? "Playlist" : url
        }
        self.artist = self.knownArtist ?? self.queuedArtist
        self.state = .queued
    }

    /// Blank-or-whitespace metadata is the same as none — a caller that has
    /// only half a pair (the YouTube-ranked Top 10 carries song titles but no
    /// artist) shouldn't have empty strings written over the real thing.
    private static func cleaned(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    /// What the queue row reads while a Spotify reference is being resolved —
    /// replaced by the track's or collection's real name as soon as the
    /// metadata lands.
    private static func spotifyPlaceholder(for ref: SpotifyRef) -> String {
        switch ref {
        case .direct(let kind, _): return "Spotify \(kind.rawValue)"
        case .shortLink: return "Spotify link"
        case .unsupported: return "Spotify link"
        }
    }

    /// The Spotify track `id` as the page that queued it named it. A link from
    /// the built-in browser or the Shared Download List arrives with the
    /// title and artists the web player showed (and, from the browser, the
    /// length), which is all `SpotifyResolver.youTubeURL(for:)` searches by
    /// once there's no ISRC — so with no Spotify credentials saved and the
    /// track's own page not answering (`SpotifyTrackPage`), that's how such
    /// a link is still matched to YouTube.
    ///
    /// Nil for a job that came with no naming (a pasted link), or whose only
    /// naming is the placeholder a row restored from history carries. The
    /// artists stay one string, as the page joined them: a name can hold a
    /// comma ("Tyler, The Creator"), and the search takes them all anyway.
    func pageTrack(id: String) -> SpotifyTrack? {
        guard sharedItemID != nil, let title = queuedTitle else { return nil }
        let placeholders = ["track", "album", "playlist", "artist", "link"].map { "Spotify \($0)" }
        guard !placeholders.contains(title) else { return nil }
        let artists = queuedArtist.map { [$0] } ?? []
        return SpotifyTrack(id: id, name: title, artists: artists, albumName: "",
                            durationMS: Int(((queuedDuration ?? 0) * 1000).rounded()),
                            isrc: nil, trackNumber: nil, albumImageURL: artworkURL)
    }

    enum State: Equatable {
        case queued
        case extracting
        case downloading
        case converting
        case finished
        case cancelled
        case failed(String)

        var label: String {
            switch self {
            case .queued: return "Queued"
            case .extracting: return "Preparing…"
            case .downloading: return "Downloading"
            case .converting: return "Saving"
            case .finished: return "Done"
            case .cancelled: return "Cancelled"
            case .failed(let message): return "Failed: \(message)"
            }
        }

        var isActive: Bool {
            switch self {
            case .extracting, .downloading, .converting: return true
            default: return false
            }
        }

        /// True once the job has stopped for any reason (won't run again on its own).
        var isFinishedOrStopped: Bool {
            switch self {
            case .finished, .cancelled, .failed: return true
            default: return false
            }
        }
    }
}

/// A resolved playlist awaiting the user's pick of which entries to download.
/// Presented as a popup via `.sheet(item:)`; `decide` delivers the chosen
/// entries back to the waiting download job (nil/empty means cancel).
struct PendingPlaylist: Identifiable {
    let id = UUID()
    /// The playlist job this selection belongs to (so a cancel can match it up).
    let jobID: UUID
    let title: String
    let entries: [PlaylistEntry]
    let mode: DownloadMode
    let decide: ([PlaylistEntry]?) -> Void
}

/// "Only the first caller wins" — for the pairs where two things race to
/// finish one job exactly once (a background window draining or expiring).
final class OneShotFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !claimed else { return false }
        claimed = true
        return true
    }
}

/// Thread-safe one-shot bridge between the playlist popup and the suspended
/// download job: whichever of the popup's answer or the job's cancellation
/// arrives first resumes the continuation; later calls are ignored.
final class PlaylistDecisionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<[PlaylistEntry]?, Never>?
    private var resumed = false
    private var pending: [PlaylistEntry]??

    func attach(_ continuation: CheckedContinuation<[PlaylistEntry]?, Never>) {
        lock.lock(); defer { lock.unlock() }
        if resumed { return }
        if let pending {
            resumed = true
            continuation.resume(returning: pending)
        } else {
            self.continuation = continuation
        }
    }

    func resume(_ value: [PlaylistEntry]?) {
        lock.lock(); defer { lock.unlock() }
        guard !resumed else { return }
        if let continuation {
            resumed = true
            continuation.resume(returning: value)
            self.continuation = nil
        } else {
            // Answer arrived before `attach`; hand it over when attach runs.
            pending = .some(value)
        }
    }
}

// MARK: - Choosing a video quality

/// One rendition a source is actually offering, as the picker lists it.
/// Everything here comes from the extraction that just ran — this is not a
/// menu of tiers the app hopes exist.
struct VideoRendition: Identifiable, Hashable {
    /// The extractor's own format id, which is what makes two renditions of
    /// the same height distinct.
    let id: String
    let height: Int
    /// "H.264" / "HEVC" / "VP9" — spelled for a person, not a codec string.
    let codec: String
    /// True when this stream carries no sound and the app will download the
    /// best audio alongside it and mux the two (`VideoMerger`). Worth saying:
    /// it's why the higher resolutions exist at all.
    let needsMerge: Bool
    /// Stream size in bytes when the source declared one.
    let bytes: Int?
    /// True when the stream doesn't play here as served and is converted to
    /// HEVC after it downloads (`VideoConverter`) — YouTube's 1440p and 4K,
    /// which come only as VP9 or AV1.
    var converts: Bool = false

    var label: String { "\(height)p" }

    var detail: String {
        var parts = [converts ? "\(codec) → HEVC" : codec]
        if let bytes, bytes > 0 {
            parts.append("~\(bytes / 1024 / 1024) MB")
        }
        if converts {
            parts.append("converted on this device")
        } else {
            parts.append(needsMerge ? "video + audio, merged" : "video with audio")
        }
        return parts.joined(separator: " · ")
    }

    /// Which of two same-height renditions the row stands for: one that plays
    /// as served ahead of one that needs converting — the order the download
    /// itself takes them in — so the row never describes a route it won't use.
    var codecRank: Int { converts ? 0 : 1 }
}

/// What became of a quality question.
enum VideoQualityAnswer {
    /// Download at this height or below; nil is the tallest on offer.
    case height(Int?)
    /// Closed without a choice — Cancel, a swipe down, or nobody there to
    /// answer it. The download is cancelled: nothing is fetched unless a
    /// stream was picked.
    case declined
}

/// What one download's quality question was answered with: a height cap, or
/// nil for the best available.
struct VideoQualityChoice: Codable, Equatable, Sendable {
    let cap: Int?
}

/// The download a quality question belongs to, for the length of its
/// extraction (`DownloadManager.run` sets it). One download resolves several
/// times — YouTubeKit, yt-dlp's default extraction, each forced client, a
/// mid-download refresh — and every pass comes through
/// `VideoQualityChooser.cap`; the first with something to offer asks, and the
/// rest take its answer from here.
struct VideoQualityScope: Sendable {
    let recall: @MainActor @Sendable () -> VideoQualityChoice?
    let record: @MainActor @Sendable (VideoQualityChoice) -> Void

    @TaskLocal static var current: VideoQualityScope?
}

/// A download paused on "which of these?" — the same shape as
/// `PendingPlaylist`, and presented the same way.
struct PendingVideoQuality: Identifiable {
    let id: UUID
    let title: String
    /// Tallest first, one row per distinct height.
    let renditions: [VideoRendition]
    /// Said under the list when the source goes taller than anything on it,
    /// but only in a codec this device can't decode or convert. Nil when
    /// nothing is missing.
    let withheldNote: String?
    /// Said under the list when some of its rows are conversions: what that
    /// costs. Nil when every row plays as served.
    let conversionNote: String?
    /// Answers this question. Bound to it by id, so a late call from a sheet
    /// that has already gone can't answer the one after it.
    let decide: (VideoQualityAnswer) -> Void
}

/// Asks which resolution a video download should take, once the extractor
/// knows what the source actually offers.
///
/// The alternative — a standing Best/1080p/720p preference chosen in advance —
/// is what the preview modal has, and it's the wrong shape for a download: it
/// can only name tiers the app guessed at, and YouTube's answer varies per
/// video (a 4K upload with H.264 only to 720p, a 240p-only rescue through the
/// forced-client recovery). So the question is asked *after* resolution, with
/// the real list.
///
/// **Only a choice downloads anything.** Closing the question any other way —
/// Cancel, a swipe down, the timeout — cancels the job, which then reads
/// Cancelled in the queue and can be started again from there. (It used to
/// mean "best available", so a download you'd backed out of went ahead.)
///
/// It asks **once per download, and every download that asks does**: the
/// same download resolves more than once (YouTubeKit, the default
/// extraction, the forced-client recovery, a mid-download URL refresh), and
/// the answer is kept on the job (`VideoQualityScope`) so the later passes
/// take it rather than asking again. Nothing is remembered between
/// downloads: starting the same video again — Download Again, a second
/// paste — asks again. (A ten-minute memo keyed by URL used to answer those
/// silently, which read as the question not appearing at all.)
@MainActor
final class VideoQualityChooser: ObservableObject {
    static let shared = VideoQualityChooser()

    /// The question on screen, if any. `RootView` presents it, so it reaches
    /// the user whichever tab they're on when the download comes up.
    @Published var pending: PendingVideoQuality?

    /// The last height chosen, as the standing default for everything that
    /// can't stop and ask: bulk downloads, album and playlist children. 0 =
    /// best available.
    static let preferredHeightKey = "preferredVideoHeight"

    /// A question on screen holds a pipeline slot, so it can't wait forever —
    /// but running out of time cancels the download rather than choosing for
    /// you, so it's long enough to switch to another app and come back.
    private static let promptTimeout: TimeInterval = 300
    /// The pause between one sheet closing and the next going up. A sheet
    /// presented while the last is still animating away can be dropped, and a
    /// question nobody can see would just run out its clock.
    private static let handoverDelay: UInt64 = 500_000_000

    private struct Asking {
        let question: PendingVideoQuality
        let continuation: CheckedContinuation<VideoQualityAnswer, Never>
    }
    /// The question on screen.
    private var current: Asking?
    /// Questions waiting their turn, oldest first. Both pipeline slots can be
    /// resolving hand-queued videos at once; the second used to skip its
    /// question and take the standing preference, which downloaded a video
    /// nobody had chosen a stream for. It waits for the first now.
    private var waiting: [Asking] = []
    /// True between one sheet closing and the next going up.
    private var handingOver = false

    /// The height cap this download should run with. Anything but `.ask`
    /// answers from the preference it already carries, without a hop.
    ///
    /// `withheld` is what the source offers that this device can't decode;
    /// it's never offered, only mentioned when it goes taller than the list.
    ///
    /// - Throws: `CancellationError` when the question is closed without a
    ///   choice, or the job is cancelled while it waits. Every layer between
    ///   here and the queue treats that as the user cancelling (see
    ///   `isCancellation`): no fallback, no retry, and the job ends Cancelled.
    func cap(for quality: VideoQuality,
             url: URL,
             title: String,
             renditions: [VideoRendition],
             withheld: [VideoRendition] = []) async throws -> Int? {
        guard quality == .ask else { return quality.maxHeight }
        try Task.checkCancellation()

        // Answered already, by an earlier pass of this same download.
        let scope = VideoQualityScope.current
        if let earlier = scope?.recall() {
            return earlier.cap
        }

        // One row per height, tallest first — two encodings of 720p are one
        // choice as far as anyone looking at this is concerned.
        var seen = Set<Int>()
        let options = renditions
            .filter { $0.height > 0 }
            .sorted { $0.height != $1.height ? $0.height > $1.height : $0.codecRank > $1.codecRank }
            .filter { seen.insert($0.height).inserted }

        let conversionBlocked = quality.allowsConversion ? await VideoConverter.unavailableReason() : nil
        let note = Self.withheldNote(tallestListed: options.first?.height ?? 0, withheld: withheld,
                                     conversionBlocked: conversionBlocked)
        if let note {
            appLog(note, category: "Queue")
        }

        // Nothing here plays or converts: an empty question would only be
        // closed. This pass fails on its own, and the next one — a different
        // client with a fuller list — asks instead.
        guard !options.isEmpty else {
            appLog("Nothing in this list plays on this device — leaving the question to the next attempt.",
                   category: "Queue")
            return nil
        }

        // Why the list stops where it does, for the log: the question a
        // missing 1440p/4K row raises is answered here or nowhere.
        let tallest = options.first?.height ?? 0
        let tallerWithheld = withheld.filter { $0.height > tallest }
        let withheldSummary = Dictionary(grouping: tallerWithheld, by: \.codec)
            .map { "\($0.key) up to \($0.value.map(\.height).max() ?? 0)p" }
            .sorted()
            .joined(separator: ", ")
        if let conversionBlocked {
            appLog("No conversions offered: \(conversionBlocked).", level: .warning, category: "Queue")
        } else if !options.contains(where: \.converts) {
            appLog("No conversions offered: this list has no SDR VP9 stream taller than \(tallest)p\(withheldSummary.isEmpty ? "" : " (above it: \(withheldSummary))").",
                   level: tallerWithheld.isEmpty ? .debug : .info, category: "Queue")
        }

        appLog("Asking which quality to download: \(options.map { $0.converts ? "\($0.label) (converts)" : $0.label }.joined(separator: ", ")).",
               category: "Queue")
        let conversionNote = options.contains(where: \.converts) ? VideoConverter.pickerNote : nil
        switch await ask(title: title, options: options, note: note, conversionNote: conversionNote) {
        case .declined:
            appLog("No quality chosen — cancelling the download.", level: .warning, category: "Queue")
            throw CancellationError()
        case .height(let chosen):
            scope?.record(VideoQualityChoice(cap: chosen))
            rememberPreference(chosen)
            appLog("Downloading at \(chosen.map { "\($0)p or below" } ?? "the best quality available").",
                   category: "Queue")
            return chosen
        }
    }

    /// The standing default: the last height chosen, or nil for best.
    static var preferredHeight: Int? {
        let stored = UserDefaults.standard.integer(forKey: preferredHeightKey)
        return stored > 0 ? stored : nil
    }

    /// Queues the question and waits for its answer. Cancelling the job
    /// while it waits — the queue's own Cancel — withdraws the question,
    /// whether it's on screen or still in line.
    private func ask(title: String, options: [VideoRendition], note: String?,
                     conversionNote: String?) async -> VideoQualityAnswer {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<VideoQualityAnswer, Never>) in
                let question = PendingVideoQuality(id: id, title: title, renditions: options,
                                                   withheldNote: note,
                                                   conversionNote: conversionNote) { [weak self] answer in
                    self?.answer(answer, to: id)
                }
                if current != nil || handingOver {
                    appLog("Another download is already asking which quality to take — this one's question comes next.",
                           category: "Queue")
                }
                waiting.append(Asking(question: question, continuation: continuation))
                presentNext()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.answer(.declined, to: id)
            }
        }
    }

    /// Puts the oldest waiting question on screen, if the screen is free —
    /// and, on iOS, if the app is on it. A download resumed in a background
    /// window can reach its question with nobody there; it waits for the app
    /// to come forward instead of running out its clock unseen and
    /// cancelling.
    private func presentNext() {
        guard current == nil, !handingOver, !waiting.isEmpty else { return }
        #if os(iOS)
        guard UIApplication.shared.applicationState == .active else {
            waitForForeground()
            return
        }
        #endif
        let next = waiting.removeFirst()
        current = next
        pending = next.question
        // The clock starts when the question can be seen, not when it joined
        // the line.
        let id = next.question.id
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.promptTimeout * 1_000_000_000))
            self?.timeOut(id)
        }
    }

    #if os(iOS)
    private var foregroundObserver: NSObjectProtocol?

    /// Presents the waiting question once the app becomes active.
    private func waitForForeground() {
        guard foregroundObserver == nil else { return }
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let observer = self.foregroundObserver {
                    NotificationCenter.default.removeObserver(observer)
                    self.foregroundObserver = nil
                }
                self.presentNext()
            }
        }
    }
    #endif

    /// Resolves question `id`, on screen or waiting. A second answer to the
    /// same question finds nothing and does nothing.
    private func answer(_ answer: VideoQualityAnswer, to id: UUID) {
        if let asking = current, asking.question.id == id {
            current = nil
            pending = nil
            asking.continuation.resume(returning: answer)
            handingOver = true
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: Self.handoverDelay)
                self?.handingOver = false
                self?.presentNext()
            }
        } else if let index = waiting.firstIndex(where: { $0.question.id == id }) {
            waiting.remove(at: index).continuation.resume(returning: answer)
        }
    }

    /// Keeps the answer as the standing preference for the downloads that
    /// don't ask (playlists, albums).
    private func rememberPreference(_ cap: Int?) {
        UserDefaults.standard.set(cap ?? 0, forKey: Self.preferredHeightKey)
    }

    /// Only times out the question it was scheduled for — a later prompt is a
    /// different question with its own clock.
    private func timeOut(_ id: UUID) {
        guard current?.question.id == id else { return }
        appLog("Nobody chose a quality within \(Int(Self.promptTimeout / 60)) minutes — cancelling that download. Start it again from the Download tab to choose.",
               level: .warning, category: "Queue")
        answer(.declined, to: id)
    }

    /// The line under the list when the source goes taller than everything
    /// on it, in codecs this device can't decode. `conversionBlocked` is why
    /// VP9 isn't being offered as a conversion, when that's the reason.
    private static func withheldNote(tallestListed: Int, withheld: [VideoRendition],
                                     conversionBlocked: String?) -> String? {
        let taller = withheld.filter { $0.height > tallestListed }
        guard let top = taller.map(\.height).max() else { return nil }
        let codecs = Set(taller.map(\.codec)).sorted().joined(separator: " and ")
        var note = "This video also comes in up to \(top)p, but only as \(codecs), which this device can't play"
        if let conversionBlocked, taller.contains(where: { $0.codec == "VP9" }) {
            note += " — and \(conversionBlocked)"
        }
        return note + "."
    }
}

/// A Browse preview waiting its turn in the pipeline: extract-only work whose
/// result goes back to the preview modal instead of the library.
private struct PreviewWork {
    let id: UUID
    let url: URL
    /// Audio (the default) or video — the Browse toggle / Download tab mode.
    let mode: DownloadMode
    /// Preferred video resolution (ignored for audio).
    let quality: VideoQuality
    /// Invoked when the pipeline actually picks the preview up (it may sit
    /// behind an in-flight download first).
    let onBegin: @MainActor () -> Void
    let onDownloadStart: @MainActor () -> Void
    let onProgress: @MainActor (Double) -> Void
    let continuation: CheckedContinuation<ExtractedMedia, Error>
}

/// A persisted snapshot of one download — a completed one, so the Download
/// tab's history survives relaunches, **or an unfinished one**, so a queue
/// survives them too.
///
/// Unfinished jobs used to be dropped on quit, which made a long queue a thing
/// you had to babysit: anything the app didn't get through before it was
/// backgrounded, killed or crashed was simply gone, and a twenty-track album
/// had to be started again from the beginning. They're saved as `pending` now
/// and re-queued at launch. A job that was mid-*download* is saved the same
/// way and starts over: the partial file lives in a scratch directory that
/// doesn't survive, and half a track is worth nothing.
private struct DownloadRecord: Codable {
    var url: String
    var modeRaw: String
    var isPlaylist: Bool
    var folderID: UUID?
    var artworkURL: String?
    var title: String
    var artist: String?
    var trackID: UUID?
    /// "finished" | "cancelled" | "failed" | "pending".
    var stateRaw: String
    var failureMessage: String?
    /// The catalogue's own title and artist, when the job carried them (an
    /// album track). Without these a resumed job would land wearing the
    /// YouTube video's name while its siblings wear the record's.
    var knownTitle: String?
    var knownArtist: String?
    /// The release an album download's track belongs to, so a queue resumed
    /// after a relaunch comes back grouped the way it went in. Optional so a
    /// file written by an older build still decodes.
    var albumTitle: String?
    /// Starts this job has had with no verdict (see `DownloadJob.startAttempts`).
    /// Optional so a file written by an older build still decodes.
    var startAttempts: Int?
    /// Whether this video job asks which quality to take, and the answer once
    /// it has one — so a resumed job neither skips its question nor asks one
    /// it already answered. Optional for older files.
    var asksQuality: Bool?
    var qualityChoice: VideoQualityChoice?
    /// The Shared Download List item the job is for (`DownloadJob.sharedItemID`),
    /// so a download resumed after a relaunch still reports back to the list.
    /// Optional for older files.
    var sharedItemID: String?
    /// A browser **Download Album** not yet filed (`DownloadJob.pageAlbum`):
    /// the tracks its page listed, so one resumed or restarted after a
    /// relaunch still goes without credentials. Left off finished rows.
    /// Optional for older files.
    var pageAlbum: PageAlbumRequest?
}

/// What `downloads.json` actually holds: the rows above plus the tracklist
/// orders the unfinished ones need. An album's jobs each know their place in
/// the record (`albumOrders`), and that map is what puts a track back in the
/// right slot however the queue happens to finish — so it has to outlive the
/// session just as the jobs do.
private struct DownloadArchive: Codable {
    var records: [DownloadRecord]
    /// Album folder id (as a string, since JSON keys are strings) → source URL
    /// → position in the tracklist.
    var albumOrders: [String: [String: Int]]
}

/// How far a whole record has got, as the Download tab's album group reads it
/// off its header.
///
/// It lives on the manager rather than being worked out in the view because of
/// how the queue publishes: a `DownloadJob` is an `ObservableObject` of its own
/// precisely so one row can redraw without the other four hundred doing the
/// same — which means a header sitting *above* a dozen jobs would never hear a
/// thing from any of them. The manager watches them all anyway, so it keeps the
/// tally and publishes that.
struct AlbumDownloadProgress: Equatable {
    /// The release's name, as `enqueueAlbum` was given it.
    var title: String
    var total: Int
    /// Tracks that landed in the library.
    var finished: Int
    /// Tracks that gave up (failed, or cancelled by hand). Counted as settled,
    /// so a record with a miss in it still reaches the end of its bar rather
    /// than sitting at 11/12 for good.
    var stopped: Int
    /// 0…1 across the whole record — **quantized to whole percents**, since
    /// every distinct value is a redraw of the queue and the bar it draws is a
    /// couple of hundred points wide.
    var fraction: Double

    var settled: Int { finished + stopped }
    var isComplete: Bool { total > 0 && settled >= total }
}

/// How a Spotify album queued from the built-in browser's **Download Album**
/// stands, for the button on its page (`DownloadManager.pageAlbums`).
struct PageAlbumStatus: Equatable {
    enum Phase: String {
        case finding, downloading, downloaded, failed, cancelled
    }
    var phase: Phase
    /// While finding, the tracks searched for so far; while downloading, the
    /// tracks settled; once downloaded, the tracks that landed.
    var done = 0
    var total = 0
    /// Tracks with no YouTube match, plus downloads that failed or were
    /// cancelled — what tapping the button again tries for.
    var missed = 0
}

/// A Spotify album as the built-in browser's album page offered it: its id,
/// naming and cover, and the tracks the page listed, in album order — what
/// the album is read as when there are no Spotify credentials, or the API
/// can't read it.
struct PageAlbumRequest: Codable {
    let id: String
    let name: String
    let artist: String
    let imageURL: String?
    let tracks: [SpotifyTrack]

    init(_ album: BrowserPageAlbum) {
        id = album.id
        name = album.title
        artist = album.artist
        imageURL = album.imageURL
        tracks = album.tracks.enumerated().map { index, track in
            SpotifyTrack(id: track.link.id, name: track.title,
                         artists: track.artist.isEmpty ? [] : [track.artist],
                         albumName: album.title,
                         durationMS: Int(((track.duration ?? 0) * 1000).rounded()),
                         isrc: nil, trackNumber: index + 1, albumImageURL: album.imageURL)
        }
    }

    var url: String { "https://open.spotify.com/album/\(id)" }
}

/// Owns the download queue and runs up to `maxConcurrent` jobs at once:
/// URL → extract (native / yt-dlp) → convert/save → add to library.
/// Anything that enters the embedded Python interpreter is serialized
/// app-wide through `PythonGate`; the parallelism overlaps the network
/// downloads, never the Python.
@MainActor
final class DownloadManager: ObservableObject {
    /// One track of a release, as `enqueueAlbum` takes them: in the tracklist's
    /// own order, carrying whatever the catalogue already knows about each.
    struct AlbumTrack {
        let url: String
        var title: String? = nil
        var artist: String? = nil
        var artworkURL: String? = nil
    }

    @Published private(set) var jobs: [DownloadJob] = []
    /// Album folder id → how far that record's downloads have got. Rebuilt
    /// whenever the queue moves and republished only when the numbers actually
    /// change (see `AlbumDownloadProgress`).
    @Published private(set) var albumProgress: [UUID: AlbumDownloadProgress] = [:]
    /// Spotify album id → how the browser's **Download Album** for it stands,
    /// for the button on that album's page. In-memory, like the queue's
    /// in-flight jobs.
    @Published private(set) var pageAlbums: [String: PageAlbumStatus] = [:]
    /// Spotify album id → the library folder its tracks were filed into, and
    /// how many of its tracks found no match, once it got that far.
    private var pageAlbumFolders: [String: UUID] = [:]
    private var pageAlbumMisses: [String: Int] = [:]
    /// Spotify album id → the job finding it now; an earlier run's job has no
    /// say on the button.
    private var pageAlbumJobs: [String: UUID] = [:]
    /// A resolved playlist waiting for the user to choose entries (drives the
    /// selection popup). Settable so the popup binding can clear it on dismiss.
    @Published var pendingPlaylist: PendingPlaylist?

    /// Album folder id → source URL → the track's place in the release. An
    /// album's downloads finish in whatever order the network serves them, so
    /// each one is slotted into the folder by this rather than by arrival.
    /// In-memory only, which matches the queue's own lifetime — in-flight jobs
    /// don't survive a quit either.
    private var albumOrders: [UUID: [String: Int]] = [:]

    private let library: LibraryStore
    private let extractor: MediaExtractor
    /// Optional AI organizer; when present and the user has opted in, finished
    /// downloads are classified/cleaned automatically.
    private let aiOrganizer: AIOrganizer?
    /// The Spotify credentials, when configured. Only the Spotify branch reads
    /// them; without it a pasted Spotify link fails pointing at Settings.
    private let spotifySettings: SpotifySettingsStore?
    /// Where shared-list jobs report what became of their item. Set by the
    /// app once both exist; the app owns the store.
    weak var sharedList: SharedDownloadListStore?
    /// The same for jobs started from the built-in browser's **+**, whose
    /// ids start `browser:` (`BrowserListStore.owns`).
    weak var browserList: BrowserListStore?

    /// How many downloads may run at once. Every phase that touches the
    /// embedded Python interpreter is serialized app-wide through
    /// `PythonGate`, so this parallelism overlaps the network downloads (and
    /// native YouTubeKit extractions) — concurrent Python never happens.
    static let maxConcurrent = 2

    /// Work currently holding a pipeline slot (jobs and previews alike),
    /// keyed by the job/preview id so a cancel can find its task.
    private var activeTasks: [UUID: Task<Void, Never>] = [:]
    /// Job ids among `activeTasks`, so the scheduler never picks a queued job
    /// twice (a job stays `.queued` until its slot's task actually starts).
    private var activeJobIDs: Set<UUID> = []
    /// Occupied slots, published so the preview modal's "waiting for the
    /// queue" state updates live.
    @Published private(set) var activeCount = 0

    /// True while at least one slot is working.
    var isProcessing: Bool { activeCount > 0 }

    /// Browse previews waiting for a pipeline slot. They jump ahead of queued
    /// jobs — a preview has the user actively waiting on it.
    private var previewQueue: [PreviewWork] = []

    /// True when every slot is taken — the preview modal shows a "waiting for
    /// the queue" state off this while its preview sits in line.
    var isPipelineBusy: Bool { activeCount >= Self.maxConcurrent }

    init(library: LibraryStore,
         aiOrganizer: AIOrganizer? = nil,
         spotifySettings: SpotifySettingsStore? = nil,
         // Native extractors first, each claiming only the site it knows
         // (`canHandle`), with yt-dlp behind them for everything else — and as
         // the fallback when a native attempt fails. Vimeo leads because its
         // player config is two plain requests, where the yt-dlp path for the
         // same link means minutes inside the embedded interpreter.
         extractor: MediaExtractor = CompositeExtractor(
            primary: VimeoExtractor(), named: "Vimeo",
            fallback: CompositeExtractor(
                primary: YouTubeKitExtractor(), named: "YouTubeKit",
                fallback: DefaultExtractors.ytDlp, named: "yt-dlp"),
            named: "YouTubeKit/yt-dlp")) {
        self.library = library
        self.aiOrganizer = aiOrganizer
        self.spotifySettings = spotifySettings
        self.extractor = extractor
        loadHistory()
    }

    // MARK: - History persistence

    /// The most recent completed downloads to keep on disk. Generous, but
    /// bounded so the file (and launch decode) can't grow without limit.
    private static let historyLimit = 500

    /// Rebuilds the queue from `downloads.json`: the finished/failed/cancelled
    /// rows as display-only history (terminal, so `processNext` never touches
    /// them) and any **pending** rows as queued jobs, ready for
    /// `resumeUnfinished()` to start. Reads the older bare-array format too, so
    /// an install that pre-dates the queue's persistence still finds its
    /// history.
    private func loadHistory() {
        guard let data = try? Data(contentsOf: AppPaths.downloadsHistory) else { return }
        let decoder = JSONDecoder()
        let records: [DownloadRecord]
        if let archive = try? decoder.decode(DownloadArchive.self, from: data) {
            records = archive.records
            albumOrders = archive.albumOrders.reduce(into: [:]) { result, entry in
                guard let id = UUID(uuidString: entry.key) else { return }
                result[id] = entry.value
            }
        } else if let legacy = try? decoder.decode([DownloadRecord].self, from: data) {
            records = legacy
        } else {
            return
        }
        jobs = records.map { record in
            let job = DownloadJob(url: record.url,
                                  mode: DownloadMode(rawValue: record.modeRaw) ?? .audio,
                                  isPlaylist: record.isPlaylist,
                                  // A Spotify link still waiting to be resolved
                                  // needs its reference back, or `run` would
                                  // hand the open.spotify.com URL to the
                                  // playlist resolver, which can't read it.
                                  spotifyRef: record.stateRaw == "pending" && record.isPlaylist
                                      ? SpotifyRef.parse(record.url) : nil,
                                  folderID: record.folderID,
                                  artworkURL: record.artworkURL,
                                  knownTitle: record.knownTitle,
                                  knownArtist: record.knownArtist,
                                  albumTitle: record.albumTitle,
                                  // What the row last read, handed back as the
                                  // display naming so a restarted job doesn't
                                  // fall back to showing its URL.
                                  queuedTitle: record.title,
                                  queuedArtist: record.artist,
                                  // A job that asked keeps asking: with its
                                  // answer (below) it carries on as chosen,
                                  // without one it asks when it comes up. One
                                  // that never asked takes the preference.
                                  quality: Self.quality(asking: record.asksQuality == true,
                                                        mode: DownloadMode(rawValue: record.modeRaw) ?? .audio),
                                  sharedItemID: record.sharedItemID)
            job.qualityChoice = record.qualityChoice
            job.title = record.title
            job.artist = record.artist
            job.trackID = record.trackID
            job.startAttempts = record.startAttempts ?? 0
            switch record.stateRaw {
            case "failed": job.state = .failed(record.failureMessage ?? "Failed")
            case "cancelled": job.state = .cancelled
            case "pending": job.state = .queued
            default: job.state = .finished
            }
            // Watched from here on, not while its restored state was being
            // set: that was reported in the session that reached it.
            watchShared(job)
            if let request = record.pageAlbum {
                job.pageAlbum = request
                if record.stateRaw == "pending" {
                    job.onStateChange = { [weak self] job in self?.pageAlbumJobMoved(job) }
                    pageAlbumJobs[request.id] = job.id
                    pageAlbums[request.id] = PageAlbumStatus(phase: .finding, done: 0, total: request.tracks.count)
                }
            }
            return job
        }
        // A queue restored from disk comes back grouped, so the tally has to be
        // there before the first frame — nothing else will have written it yet.
        refreshAlbumProgress()
    }

    /// How many times the queue may start one job that never reaches a verdict
    /// before it stops starting it on its own.
    ///
    /// A pending job is written to `downloads.json` and started again at the
    /// next launch — which is what makes being suspended cost progress rather
    /// than work, and which is also what makes a job that takes the *process*
    /// down with it unrecoverable: the app relaunches, `resumeUnfinished()`
    /// restarts the same job, and it dies again before anyone can reach the
    /// Download tab to cancel it. That is not hypothetical here — extraction
    /// runs an embedded Python interpreter this project has already watched
    /// fault hard (`docs/JS-RUNTIME-PLAN.md`) and run out of memory on album
    /// downloads, and `enqueueAlbum` is written around "a crash mid-album".
    /// After this many starts with no verdict the job is parked as failed
    /// instead: still in the list, still one tap from Retry, but no longer able
    /// to hold the app hostage at launch.
    private static let maxStartAttempts = 3

    /// Starts whatever the queue still had when the app last quit — called once
    /// the app is up rather than from `init`, so a launch isn't spent resolving
    /// videos before the first screen has drawn.
    func resumeUnfinished() {
        parkJobsThatNeverFinish()
        let pending = jobs.filter { $0.state == .queued }.count
        guard pending > 0 else { return }
        appLog("Resuming \(pending) unfinished download(s) from the last session.",
               level: .warning, category: "Queue")
        processNext()
    }

    /// Takes any job that has been started `maxStartAttempts` times without
    /// ever reaching a verdict out of the queue, before the queue is started.
    /// This is the loop's only exit: everything else about a resumed job is
    /// identical to the run that didn't come back.
    private func parkJobsThatNeverFinish() {
        var parked = 0
        for job in jobs where job.state == .queued && job.startAttempts >= Self.maxStartAttempts {
            appLog("Not resuming \"\(job.title)\": started \(job.startAttempts) times without ever finishing. Retry it by hand from the Download tab.",
                   level: .error, category: "Queue")
            job.state = .failed("Stopped after \(job.startAttempts) attempts that never finished — retry it when you're ready.")
            job.startAttempts = 0
            parked += 1
        }
        guard parked > 0 else { return }
        persistHistory()
    }

    /// True while anything is queued or running — what decides whether the app
    /// asks iOS for background time on its way out.
    var hasUnfinishedWork: Bool {
        jobs.contains { $0.state == .queued || $0.state.isActive }
    }

    /// Recomputes the per-album tally and publishes it if anything moved.
    ///
    /// Called from `persistHistory` (which every queue change already goes
    /// through) and from the download pipeline's own progress and state
    /// updates, which don't. Cheap enough to run on either: it's one pass over
    /// a list capped at a few hundred, and the equality check means a queue
    /// with no album in it never publishes at all.
    func refreshAlbumProgress() {
        var built: [UUID: AlbumDownloadProgress] = [:]
        var weights: [UUID: Double] = [:]
        for job in jobs {
            guard let id = job.folderID, let title = job.albumTitle else { continue }
            var entry = built[id] ?? AlbumDownloadProgress(title: title, total: 0,
                                                           finished: 0, stopped: 0,
                                                           fraction: 0)
            entry.total += 1
            switch job.state {
            case .finished: entry.finished += 1
            case .failed, .cancelled: entry.stopped += 1
            default: break
            }
            built[id] = entry
            weights[id, default: 0] += Self.completionWeight(of: job)
        }
        for (id, weight) in weights {
            guard var entry = built[id], entry.total > 0 else { continue }
            entry.fraction = ((weight / Double(entry.total)) * 100).rounded() / 100
            built[id] = entry
        }
        if built != albumProgress { albumProgress = built }
        refreshPageAlbums()
    }

    /// Carries each browser album's folder tally over to its button. An album
    /// whose folder has nothing in the queue had nothing left to fetch: every
    /// song was already there.
    private func refreshPageAlbums() {
        guard !pageAlbumFolders.isEmpty else { return }
        var next = pageAlbums
        for (albumID, folderID) in pageAlbumFolders {
            let unmatched = pageAlbumMisses[albumID] ?? 0
            guard let tally = albumProgress[folderID] else {
                if next[albumID]?.phase != .downloaded {
                    next[albumID] = PageAlbumStatus(phase: .downloaded, done: 0, total: 0, missed: unmatched)
                }
                continue
            }
            next[albumID] = tally.isComplete
                ? PageAlbumStatus(phase: .downloaded, done: tally.finished,
                                  total: tally.total + unmatched, missed: tally.stopped + unmatched)
                : PageAlbumStatus(phase: .downloading, done: tally.settled,
                                  total: tally.total, missed: tally.stopped + unmatched)
        }
        if next != pageAlbums { pageAlbums = next }
    }

    /// One job's share of its album's bar: a job that has stopped is a whole
    /// track however it stopped, one being written out is as good as done, one
    /// mid-download is worth what it has fetched, and anything still waiting is
    /// worth nothing.
    private static func completionWeight(of job: DownloadJob) -> Double {
        switch job.state {
        case .finished, .failed, .cancelled, .converting: return 1
        case .downloading: return min(max(job.progress, 0), 1)
        default: return 0
        }
    }

    /// Writes the finished/failed/cancelled jobs to disk (newest first, capped).
    /// Each record snapshots the live library track's current title/artist when
    /// it still exists (so post-AI metadata is captured), falling back to the
    /// job's own last-known values. Safe to call after any queue change.
    func persistHistory() {
        refreshAlbumProgress()
        let records: [DownloadRecord] = jobs.compactMap { job in
            let stateRaw: String
            var failure: String? = nil
            switch job.state {
            case .finished: stateRaw = "finished"
            case .cancelled: stateRaw = "cancelled"
            case .failed(let message): stateRaw = "failed"; failure = message
            // Queued and in-flight alike are saved as work still to do. A
            // download interrupted halfway starts again — its partial file was
            // in a scratch directory — but it isn't *lost*, which is the whole
            // point of writing it down.
            default: stateRaw = "pending"
            }
            let track = job.trackID.flatMap { id in library.tracks.first { $0.id == id } }
            let artist: String?
            if let live = track?.artist, !live.isEmpty, live.lowercased() != "unknown" {
                artist = live
            } else {
                artist = job.artist
            }
            return DownloadRecord(url: job.url,
                                  modeRaw: job.mode.rawValue,
                                  isPlaylist: job.isPlaylist,
                                  folderID: job.folderID,
                                  artworkURL: job.artworkURL,
                                  title: track?.title ?? job.title,
                                  artist: artist,
                                  trackID: job.trackID,
                                  stateRaw: stateRaw,
                                  failureMessage: failure,
                                  knownTitle: job.knownTitle,
                                  knownArtist: job.knownArtist,
                                  albumTitle: job.albumTitle,
                                  startAttempts: job.startAttempts,
                                  asksQuality: job.quality == .ask,
                                  qualityChoice: job.qualityChoice,
                                  sharedItemID: job.sharedItemID,
                                  pageAlbum: stateRaw == "finished" ? nil : job.pageAlbum)
        }
        // The cap is on *history*: unfinished work is never dropped to make
        // room for a record of finished work.
        let pending = records.filter { $0.stateRaw == "pending" }
        let history = records.filter { $0.stateRaw != "pending" }.prefix(Self.historyLimit)
        // Only the orders of albums that still have jobs waiting are worth
        // keeping — the rest are a record of downloads that are already filed.
        let liveFolders = Set(pending.compactMap(\.folderID))
        let orders = albumOrders
            .filter { liveFolders.contains($0.key) }
            .reduce(into: [String: [String: Int]]()) { result, entry in
                result[entry.key.uuidString] = entry.value
            }
        let archive = DownloadArchive(records: pending + Array(history), albumOrders: orders)
        do {
            let data = try JSONEncoder().encode(archive)
            try data.write(to: AppPaths.downloadsHistory, options: .atomic)
        } catch {
            appLog("Couldn't save the download queue: \(error.localizedDescription)",
                   level: .warning, category: "Queue")
        }
    }

    /// Enqueues every downloadable link found in `text`, treating whitespace/
    /// newlines as separators (URLs contain no spaces). Anything that isn't an
    /// http(s) URL or a Spotify reference is skipped, so pasting a blob of
    /// prose only queues the links. We accept *any* site (not just YouTube) and
    /// let yt-dlp decide — it supports Vimeo, SoundCloud and ~hundreds of
    /// others.
    /// Every video link queued this way asks which resolution to take —
    /// several links queue their questions one after another. A playlist link
    /// expands into a batch, which takes the standing preference instead.
    func enqueueLinks(from text: String, mode: DownloadMode) {
        let tokens = text.split(whereSeparator: { $0.isWhitespace })
        let asks = mode == .video
        var added = 0
        var skipped = 0
        for token in tokens {
            let link = String(token)
            // Spotify first: an open.spotify.com link is also a well-formed
            // http(s) URL, and yt-dlp can do nothing with one.
            if let ref = SpotifyRef.parse(link) {
                enqueueSpotify(ref: ref, urlString: link, mode: mode)
                added += 1
            } else if Self.isQueueableURL(link) {
                if PlaylistURL.isPlaylistURL(link) {
                    enqueuePlaylist(urlString: link, mode: mode)
                } else {
                    enqueue(urlString: link, mode: mode, asksQuality: asks)
                }
                added += 1
            } else {
                skipped += 1
            }
        }
        if skipped > 0 {
            appLog("Skipped \(skipped) non-URL token(s).", level: .warning, category: "Queue")
        }
        if added == 0 {
            appLog("No links found in input.", level: .warning, category: "Queue")
        }
    }

    /// What a job should carry: the question for a hand-queued video, and the
    /// last-chosen height for everything else (audio ignores it entirely).
    private static func quality(asking: Bool, mode: DownloadMode) -> VideoQuality {
        guard mode == .video else { return .best }
        if asking { return .ask }
        guard let height = VideoQualityChooser.preferredHeight else { return .best }
        // The standing preference is a height, which needn't be one of the
        // tiers — the nearest tier at or above it keeps the same rule the
        // picker applied ("this height or below").
        return VideoQuality.presets
            .filter { ($0.maxHeight ?? .max) >= height }
            .min(by: { ($0.maxHeight ?? .max) < ($1.maxHeight ?? .max) }) ?? .best
    }

    /// Any well-formed http(s) URL with a host is queueable; yt-dlp handles the
    /// site detection. (We don't gate on a host allowlist — yt-dlp's reach is
    /// far wider than anything we'd hard-code.)
    static func isQueueableURL(_ string: String) -> Bool {
        guard let url = URL(string: string), let scheme = url.scheme?.lowercased() else { return false }
        return (scheme == "http" || scheme == "https") && (url.host?.isEmpty == false)
    }

    /// Everything the Download field should treat as a *link* rather than a
    /// search term: an http(s) URL, or a Spotify reference (`spotify:track:…`
    /// isn't a URL at all, and `open.spotify.com/…` needs the Spotify branch).
    ///
    /// Deliberately separate from `isQueueableURL`, which stays the narrow
    /// "real http(s) URL" test `enqueue` gates on — a `spotify:` URI reaching
    /// `enqueue` would be rejected as invalid.
    static func isDownloadableToken(_ string: String) -> Bool {
        isQueueableURL(string) || SpotifyRef.parse(string) != nil
    }

    static func isYouTubeURL(_ string: String) -> Bool {
        guard let url = URL(string: string), let host = url.host?.lowercased() else { return false }
        return host == "youtu.be"
            || host.hasSuffix("youtube.com")
            || host.hasSuffix("youtube-nocookie.com")
    }

    /// Adds a URL to the queue. Newest jobs show at the top; processing is FIFO.
    /// A `folderID` files the finished track into that folder (used for the child
    /// jobs a playlist expands into); `replacesTrackID` marks a format
    /// conversion — the named track leaves the library once this lands.
    /// `asksQuality` puts the resolution question up once the extractor knows
    /// what the source offers. On by default: a single video queued from
    /// anywhere — a paste, a search result, Convert to Video, Find
    /// Alternative, a restart — is one somebody chose and is there to answer
    /// for. The batch paths (playlist children, album tracks, Browse's bulk
    /// download) go through `enqueueBatch`, which doesn't ask. Audio ignores
    /// it.
    func enqueue(urlString: String, mode: DownloadMode, folderID: UUID? = nil,
                 artworkURL: String? = nil, replacesTrackID: UUID? = nil,
                 knownTitle: String? = nil, knownArtist: String? = nil,
                 albumTitle: String? = nil,
                 queuedTitle: String? = nil, queuedArtist: String? = nil,
                 asksQuality: Bool = true,
                 sharedItemID: String? = nil) {
        let job = makeJob(urlString: urlString, mode: mode, folderID: folderID,
                          artworkURL: artworkURL, replacesTrackID: replacesTrackID,
                          knownTitle: knownTitle, knownArtist: knownArtist,
                          albumTitle: albumTitle,
                          queuedTitle: queuedTitle, queuedArtist: queuedArtist,
                          asksQuality: asksQuality, sharedItemID: sharedItemID)
        jobs.insert(job, at: 0)
        reportShared(job)
        if case .failed = job.state {
            appLog("Rejected invalid URL: \(job.url)", level: .error, category: "Queue")
            persistHistory()
            return
        }
        appLog("Queued \(job.mode.displayName) download: \(job.url)", category: "Queue")
        // Written down as soon as it's queued, not when it finishes: a queue
        // that only exists in memory is a queue that a crash or a kill takes
        // with it.
        persistHistory()
        processNext()
    }

    /// One link a batch enqueue puts in the queue, with whatever the caller
    /// already knows about it.
    struct QueuedLink {
        let url: String
        var artworkURL: String? = nil
        var knownTitle: String? = nil
        var knownArtist: String? = nil
        /// What the list this link came from was already showing for it — the
        /// queue row reads that instead of a URL while it waits its turn. See
        /// `DownloadJob.queuedTitle`.
        var queuedTitle: String? = nil
        var queuedArtist: String? = nil
    }

    /// Queues a whole set of links as **one** change to the queue.
    ///
    /// A batch used to go in a link at a time, and every `enqueue` published
    /// its own insert and ran its own scheduler pass: **Download Album** on a
    /// twenty-track record put twenty separate mutations through a single
    /// main-actor turn, on top of whatever the view that pressed the button
    /// was changing in the same turn (its row statuses, the folder the library
    /// just gained). That combination is precisely what the earlier
    /// bulk-download crash came down to — the UIKit diff under a `List`
    /// doesn't survive dozens of mutations landing in one transaction — and
    /// the batch paths never got the treatment the bulk-select path did. One
    /// insert, one scheduler pass, one log line.
    ///
    /// The batch goes in **reversed**, which is what one-at-a-time inserting
    /// at the top amounted to: the queue lists newest-first, and the scheduler
    /// takes the oldest queued job — so the first link handed over is still
    /// the first one downloaded, and a record still arrives in tracklist order.
    func enqueueBatch(_ links: [QueuedLink], mode: DownloadMode, folderID: UUID? = nil,
                      albumTitle: String? = nil) {
        guard !links.isEmpty else { return }
        let built = links.map { link in
            makeJob(urlString: link.url, mode: mode, folderID: folderID,
                    artworkURL: link.artworkURL,
                    knownTitle: link.knownTitle, knownArtist: link.knownArtist,
                    albumTitle: albumTitle,
                    queuedTitle: link.queuedTitle, queuedArtist: link.queuedArtist,
                    asksQuality: false)
        }
        jobs.insert(contentsOf: built.reversed(), at: 0)
        let rejected = built.filter { if case .failed = $0.state { return true } else { return false } }.count
        if rejected > 0 {
            appLog("Rejected \(rejected) invalid URL(s) in the batch.", level: .error, category: "Queue")
        }
        appLog("Queued \(built.count - rejected) \(mode.displayName) download(s).", category: "Queue")
        persistHistory()
        processNext()
    }

    /// Builds one job without touching the queue — the half `enqueue` and
    /// `enqueueBatch` share. A link that isn't a usable http(s) URL comes back
    /// already failed, so it can still be listed as the rejection it is.
    private func makeJob(urlString: String, mode: DownloadMode, folderID: UUID?,
                         artworkURL: String?, replacesTrackID: UUID? = nil,
                         knownTitle: String?, knownArtist: String?,
                         albumTitle: String? = nil,
                         queuedTitle: String? = nil, queuedArtist: String? = nil,
                         asksQuality: Bool, sharedItemID: String? = nil) -> DownloadJob {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        let job = DownloadJob(url: trimmed, mode: mode, folderID: folderID,
                              artworkURL: artworkURL, replacesTrackID: replacesTrackID,
                              knownTitle: knownTitle, knownArtist: knownArtist,
                              albumTitle: albumTitle,
                              queuedTitle: queuedTitle, queuedArtist: queuedArtist,
                              quality: Self.quality(asking: asksQuality, mode: mode),
                              sharedItemID: sharedItemID)
        // A shared-list video is never asked about: it takes what the
        // picker's Best Available would (see `sharedListQuality`).
        if sharedItemID != nil, mode == .video, job.quality == .ask {
            job.qualityChoice = Self.sharedListQuality
        }
        if URL(string: trimmed) == nil || !trimmed.lowercased().hasPrefix("http") {
            job.state = .failed(ExtractorError.invalidURL.localizedDescription)
        }
        watchShared(job)
        return job
    }

    // MARK: - Shared Download List

    /// The quality a shared-list video downloads at: the tallest the source
    /// offers, conversions included — exactly what the picker's **Best
    /// Available** answers, given as the job's answer before it is asked, so
    /// the question never goes up. The job is an `.ask` job underneath, since
    /// only those are offered YouTube's 1440p/4K as VP9 → HEVC conversions
    /// (`VideoQuality.allowsConversion`); a standing `.best` would stop at
    /// 1080p. Unlike a picker answer it isn't remembered as the preference
    /// for later batches.
    static let sharedListQuality = VideoQualityChoice(cap: nil)

    /// Queues the Shared Download List's items as one change to the queue
    /// (see `enqueueBatch` for why that matters). Each job carries its item's
    /// id, so what becomes of it reaches the list's status file. A Spotify
    /// link resolves to a YouTube match first, as a pasted one does; anything
    /// else is downloaded as a single item — the extension only adds single
    /// tracks and videos, and a `watch?v=…&list=…` link is the video, not the
    /// playlist around it. The built-in browser's **+** comes through here
    /// too, one item at a time, with `browser:` ids; `origin` only names the
    /// source in the log.
    func enqueueShared(_ items: [SharedListItem], from origin: String = "the shared list") {
        guard !items.isEmpty else { return }
        let built: [DownloadJob] = items.map { item in
            let url = item.url.trimmingCharacters(in: .whitespacesAndNewlines)
            if let ref = SpotifyRef.parse(url) {
                let job = DownloadJob(url: url, mode: item.downloadMode, isPlaylist: true,
                                      spotifyRef: ref,
                                      queuedTitle: item.title, queuedArtist: item.artist,
                                      queuedDuration: item.duration,
                                      sharedItemID: item.id)
                watchShared(job)
                return job
            }
            return makeJob(urlString: url, mode: item.downloadMode, folderID: nil,
                           artworkURL: nil, knownTitle: nil, knownArtist: nil,
                           queuedTitle: item.title, queuedArtist: item.artist,
                           asksQuality: item.downloadMode == .video, sharedItemID: item.id)
        }
        jobs.insert(contentsOf: built.reversed(), at: 0)
        built.forEach(reportShared)
        let rejected = built.filter { if case .failed = $0.state { return true } else { return false } }.count
        if rejected > 0 {
            appLog("Rejected \(rejected) invalid URL(s) from \(origin).", level: .error, category: "Queue")
        }
        appLog("Queued \(built.count - rejected) download(s) from \(origin).", category: "Queue")
        persistHistory()
        processNext()
    }

    /// Whether a shared-list item already has a job waiting or running —
    /// pressing **Download Shared List** twice doesn't queue it twice.
    func hasUnfinishedJob(forSharedItem itemID: String) -> Bool {
        jobs.contains { $0.sharedItemID == itemID && ($0.state == .queued || $0.state.isActive) }
    }

    /// Has a shared-list job tell the list whenever its state moves.
    private func watchShared(_ job: DownloadJob) {
        guard job.sharedItemID != nil else { return }
        job.onStateChange = { [weak self] job in self?.reportShared(job) }
    }

    /// Passes a shared-list job's state on to the list it came from.
    private func reportShared(_ job: DownloadJob) {
        guard let itemID = job.sharedItemID else { return }
        let recorder: TrackedItemRecorder? = BrowserListStore.owns(itemID) ? browserList : sharedList
        guard let recorder else { return }
        switch job.state {
        case .queued:
            recorder.record(itemID, state: .queued, message: nil, title: nil, artist: nil)
        case .extracting, .downloading, .converting:
            recorder.record(itemID, state: .downloading, message: nil, title: nil, artist: nil)
        case .finished:
            // A Spotify link's own job only finds the video; the download it
            // hands the item on to is the one that finishes it.
            guard !job.isPlaylist else { return }
            recorder.record(itemID, state: .downloaded, message: nil, title: job.title, artist: job.artist)
        case .failed(let message):
            recorder.record(itemID, state: .failed, message: message, title: nil, artist: nil)
        case .cancelled:
            recorder.record(itemID, state: .cancelled, message: nil, title: nil, artist: nil)
        }
    }

    /// Adds a playlist URL to the queue. The job's yt-dlp resolution is
    /// serialized through `PythonGate` (it never overlaps another extraction);
    /// it creates a folder named after the playlist and enqueues one download
    /// per entry.
    func enqueuePlaylist(urlString: String, mode: DownloadMode) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        let job = DownloadJob(url: trimmed, mode: mode, isPlaylist: true)
        jobs.insert(job, at: 0)
        appLog("Queued playlist: \(trimmed)", category: "Queue")
        processNext()
    }

    /// Adds a Spotify reference to the queue. The job resolves Spotify metadata
    /// (plain HTTPS — never the Python gate) and matches each track to a
    /// YouTube video; a single track then enqueues one ordinary download, while
    /// an album/playlist/artist goes through the same selection popup and
    /// folder flow a YouTube playlist does.
    func enqueueSpotify(ref: SpotifyRef, urlString: String, mode: DownloadMode,
                        queuedTitle: String? = nil, queuedArtist: String? = nil,
                        queuedDuration: TimeInterval? = nil,
                        sharedItemID: String? = nil) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        // Collections get the playlist row treatment; a single track expands
        // into exactly one download but is still a resolver job, not a file.
        let job = DownloadJob(url: trimmed, mode: mode, isPlaylist: true, spotifyRef: ref,
                              queuedTitle: queuedTitle, queuedArtist: queuedArtist,
                              queuedDuration: queuedDuration,
                              sharedItemID: sharedItemID)
        watchShared(job)
        jobs.insert(job, at: 0)
        reportShared(job)
        appLog("Queued Spotify reference: \(trimmed)", category: "Queue")
        processNext()
    }

    /// The built-in browser's **Download Album**: one job that reads the
    /// album (through the API with credentials, else from what its page
    /// listed), matches every track to YouTube and files the record whole as
    /// Discography's Download Album does (`fileAlbum`). Ignored while the same
    /// album is already being found or downloaded.
    func enqueuePageAlbum(_ album: BrowserPageAlbum) {
        enqueuePageAlbum(PageAlbumRequest(album))
    }

    private func enqueuePageAlbum(_ request: PageAlbumRequest) {
        if let status = pageAlbums[request.id], status.phase == .finding || status.phase == .downloading {
            appLog("\"\(request.name)\" is already on its way — not queueing it twice.", category: "Queue")
            return
        }
        let job = DownloadJob(url: request.url, mode: .audio, isPlaylist: true,
                              spotifyRef: .direct(kind: .album, id: request.id),
                              queuedTitle: request.name,
                              queuedArtist: request.artist.isEmpty ? nil : request.artist)
        job.pageAlbum = request
        job.onStateChange = { [weak self] job in self?.pageAlbumJobMoved(job) }
        pageAlbumJobs[request.id] = job.id
        pageAlbumFolders[request.id] = nil
        pageAlbumMisses[request.id] = nil
        pageAlbums[request.id] = PageAlbumStatus(phase: .finding, done: 0, total: request.tracks.count)
        jobs.insert(job, at: 0)
        appLog("Queued Spotify album \"\(request.name)\" from the browser (\(request.tracks.count) track(s) listed on its page).",
               category: "Queue")
        persistHistory()
        processNext()
    }

    /// A browser album's own job stopping before its tracks were queued —
    /// failed, or cancelled from the queue, whether or not it had started.
    private func pageAlbumJobMoved(_ job: DownloadJob) {
        guard let albumID = job.pageAlbum?.id, pageAlbumJobs[albumID] == job.id,
              pageAlbumFolders[albumID] == nil else { return }
        switch job.state {
        case .failed: pageAlbums[albumID] = PageAlbumStatus(phase: .failed)
        case .cancelled: pageAlbums[albumID] = PageAlbumStatus(phase: .cancelled)
        default: break
        }
    }

    func clearFinished() {
        jobs.removeAll { $0.state.isFinishedOrStopped }
        persistHistory()
    }

    /// Stops a job. An active download is cancelled mid-flight; a queued job is
    /// marked cancelled so it's skipped.
    func cancel(_ job: DownloadJob) {
        if let task = activeTasks[job.id] {
            appLog("Cancelling: \(job.url)", level: .warning, category: "Queue")
            task.cancel()
        } else if job.state == .queued {
            job.state = .cancelled
            appLog("Cancelled queued: \(job.url)", level: .warning, category: "Queue")
            persistHistory()
        }
    }

    /// Removes a job from the queue list (cancelling it first if it's running).
    func remove(_ job: DownloadJob) {
        // A shared-list item taken out of the queue before it ran would
        // otherwise read "queued" on the list for good.
        if job.sharedItemID != nil, job.state == .queued, activeTasks[job.id] == nil {
            job.state = .cancelled
        }
        // Likewise a browser album taken out before its songs were queued:
        // its page's button offers it again (and Restart can re-queue it)
        // rather than reading "Finding Songs" for good. Anything the old job
        // still reports afterwards is ignored, as it's no longer the album's.
        if let albumID = job.pageAlbum?.id, pageAlbumJobs[albumID] == job.id,
           pageAlbumFolders[albumID] == nil {
            pageAlbumJobs[albumID] = nil
            pageAlbums[albumID] = PageAlbumStatus(phase: .cancelled)
        }
        activeTasks[job.id]?.cancel()
        jobs.removeAll { $0.id == job.id }
        persistHistory()
    }

    /// Re-runs a job by removing it and enqueuing a fresh attempt for the same URL
    /// (keeping its folder, so a restarted Browse download refiles correctly).
    func restart(_ job: DownloadJob) {
        let url = job.url
        let mode = job.mode
        let wasPlaylist = job.isPlaylist
        let folderID = job.folderID
        let artworkURL = job.artworkURL
        // A live failed conversion keeps its replacement intent on retry.
        // (History rows restored from disk carry none — deliberately, so a
        // stale restart after a relaunch can never delete a track.)
        let replacesTrackID = job.replacesTrackID
        // The catalogue's title/artist survive a retry — they were never the
        // reason it failed, and losing them would leave one track of a
        // restarted album reading differently from the rest.
        let knownTitle = job.knownTitle
        let knownArtist = job.knownArtist
        // Same for the display naming and the record it belongs to: a retried
        // track keeps its place in its album's group rather than reappearing
        // on its own as a bare URL.
        let queuedTitle = job.queuedTitle
        let queuedArtist = job.queuedArtist
        let queuedDuration = job.queuedDuration
        let albumTitle = job.albumTitle
        // A shared-list item stays one, so the list hears how the retry went.
        let sharedItemID = job.sharedItemID
        let pageAlbum = job.pageAlbum
        remove(job)
        appLog("Restarting: \(url)", category: "Queue")
        // A browser album is filed whole again, with the tracks its page listed.
        if let pageAlbum {
            enqueuePageAlbum(pageAlbum)
            return
        }
        // Re-read the reference from the URL rather than trusting the job's:
        // a row restored from history carries no live `spotifyRef`.
        if let ref = SpotifyRef.parse(url) {
            // The page's naming rides along: it's what a list item without
            // Spotify credentials is matched by (`DownloadJob.pageTrack`).
            enqueueSpotify(ref: ref, urlString: url, mode: mode,
                           queuedTitle: queuedTitle, queuedArtist: queuedArtist,
                           queuedDuration: queuedDuration, sharedItemID: sharedItemID)
        } else if wasPlaylist {
            enqueuePlaylist(urlString: url, mode: mode)
        } else {
            // A restart is one deliberate video at a time, so it asks which
            // quality again — except a shared-list video, which always takes
            // the best (`sharedListQuality`).
            enqueue(urlString: url, mode: mode, folderID: folderID, artworkURL: artworkURL,
                    replacesTrackID: replacesTrackID,
                    knownTitle: knownTitle, knownArtist: knownArtist,
                    albumTitle: albumTitle,
                    queuedTitle: queuedTitle, queuedArtist: queuedArtist,
                    sharedItemID: sharedItemID)
        }
    }

    /// Fills free pipeline slots: previews first (the user is sitting in the
    /// modal waiting), then queued jobs oldest-first (jobs are inserted at the
    /// front for display). Up to `maxConcurrent` run at once; each completion
    /// frees its slot and refills.
    private func processNext() {
        while activeTasks.count < Self.maxConcurrent {
            if !previewQueue.isEmpty {
                let work = previewQueue.removeFirst()
                startSlot(id: work.id) { await self.runPreview(work) }
            } else if let job = jobs.last(where: { $0.state == .queued && !activeJobIDs.contains($0.id) }) {
                activeJobIDs.insert(job.id)
                startSlot(id: job.id) { await self.run(job) }
            } else {
                break
            }
        }
    }

    /// Spawns one slot's work; when it finishes, the slot frees and the queue
    /// refills. (The dictionary insert below runs before the task body can —
    /// both are on the main actor — so the scheduler never double-books.)
    private func startSlot(id: UUID, work: @escaping () async -> Void) {
        holdBackgroundTime()
        let task = Task {
            await work()
            self.activeTasks[id] = nil
            self.activeJobIDs.remove(id)
            self.activeCount = self.activeTasks.count
            self.processNext()
            self.releaseBackgroundTimeIfIdle()
        }
        activeTasks[id] = task
        activeCount = activeTasks.count
    }

    // MARK: - Keeping going when the screen goes off

    /// The assertion that keeps the queue running after the app leaves the
    /// foreground. Held for as long as anything is downloading, rather than
    /// for one gap in the audio the way `BackgroundActivity` is used in the
    /// player.
    private var queueActivity: BackgroundActivity?

    /// Asks iOS to keep the app running while the queue works. A screen lock
    /// used to stop a long queue where it stood — the app was suspended
    /// between one track and the next, and nothing moved again until it was
    /// reopened. This is what carries it through.
    ///
    /// It is not unlimited, and no API makes it so: iOS grants a background
    /// app a bounded window (tens of seconds, more while audio is actually
    /// playing) and then suspends it regardless. The other two halves of the
    /// answer are the **background processing task** below, which asks the
    /// system for a fresh window later, and the **persisted queue**, which
    /// means being suspended costs progress rather than work.
    private func holdBackgroundTime() {
        guard queueActivity == nil else { return }
        queueActivity = BackgroundActivity("Download queue")
    }

    /// Hands the assertion back once nothing is left — holding one past the
    /// work is how an app gets killed for it.
    private func releaseBackgroundTimeIfIdle() {
        guard activeTasks.isEmpty, previewQueue.isEmpty else { return }
        queueActivity?.end()
        queueActivity = nil
    }

    #if os(iOS)
    /// The background processing task the queue asks for on its way out. Must
    /// match `BGTaskSchedulerPermittedIdentifiers` in Info.plist — registering
    /// an identifier that isn't listed there is a launch-time crash.
    static let backgroundTaskIdentifier = "com.offlinelisten.app.download-queue"

    /// Registers the handler. **Must run before the app finishes launching**,
    /// which is why it's called from the app's `init` rather than from a view.
    func registerBackgroundProcessing() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.backgroundTaskIdentifier,
                                        using: nil) { task in
            Task { @MainActor in self.runBackgroundProcessing(task) }
        }
    }

    /// Asks for a window in which to carry on. Called as the app goes to the
    /// background with work outstanding; the system decides when (and whether)
    /// to grant it — typically on power and Wi-Fi, which is exactly when
    /// finishing a queue of albums is welcome.
    func scheduleBackgroundProcessing() {
        guard hasUnfinishedWork else { return }
        let request = BGProcessingTaskRequest(identifier: Self.backgroundTaskIdentifier)
        request.requiresNetworkConnectivity = true
        // Downloading doesn't need power, and demanding it would mean a queue
        // that only ever runs overnight on a charger.
        request.requiresExternalPower = false
        do {
            try BGTaskScheduler.shared.submit(request)
            appLog("Asked iOS for background time to finish the queue.", level: .debug, category: "Queue")
        } catch {
            // Simulator refuses these outright, and the system caps how many a
            // process may have pending — neither is worth more than a line.
            appLog("Couldn't schedule background downloading: \(error.localizedDescription)",
                   level: .debug, category: "Queue")
        }
    }

    /// One granted window: restart the queue, keep the task alive while it
    /// drains, and hand it back the moment iOS asks for it — having already
    /// queued a request for the next window, since a long queue rarely
    /// finishes inside one.
    private func runBackgroundProcessing(_ task: BGTask) {
        appLog("Background window opened — resuming the download queue.", category: "Queue")
        scheduleBackgroundProcessing()

        // Whichever finishes first — the queue draining or iOS calling time —
        // completes the task; the other must not touch it again.
        let finished = OneShotFlag()
        task.expirationHandler = {
            guard finished.claim() else { return }
            appLog("Background window closed with work outstanding — the queue picks up where it left off.",
                   level: .warning, category: "Queue")
            task.setTaskCompleted(success: false)
        }
        processNext()
        Task { @MainActor in
            while hasUnfinishedWork {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
            guard finished.claim() else { return }
            appLog("Queue finished inside its background window.", level: .success, category: "Queue")
            task.setTaskCompleted(success: true)
        }
    }
    #endif

    // MARK: - Browse previews

    /// Downloads the media for `urlString` through the pipeline (taking the
    /// next free slot, ahead of queued jobs) and returns it *without* adding
    /// it to the library — the Browse preview modal plays it and then saves
    /// or discards it. `mode` picks audio or
    /// video, mirroring the download queue's own modes, and `quality` steers
    /// the video resolution (the preview modal's quality picker). The file
    /// lands in the previews scratch directory; the caller owns it from there.
    /// Honours task cancellation (dismissing the modal cancels the work).
    func downloadPreview(urlString: String,
                         mode: DownloadMode = .audio,
                         quality: VideoQuality = .best,
                         onBegin: @escaping @MainActor () -> Void = {},
                         onDownloadStart: @escaping @MainActor () -> Void = {},
                         onProgress: @escaping @MainActor (Double) -> Void = { _ in }) async throws -> ExtractedMedia {
        guard let url = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw ExtractorError.invalidURL
        }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                previewQueue.append(PreviewWork(id: id,
                                                url: url,
                                                mode: mode,
                                                quality: quality,
                                                onBegin: onBegin,
                                                onDownloadStart: onDownloadStart,
                                                onProgress: onProgress,
                                                continuation: continuation))
                appLog("Preview queued: \(url.absoluteString)", category: "Browse")
                self.processNext()
            }
        } onCancel: {
            Task { @MainActor in self.cancelPreview(id) }
        }
    }

    /// Cancels a preview: still-queued work is resumed as cancelled right away;
    /// an active one has its slot's task cancelled (the extractor throws, and
    /// `runPreview` resumes the continuation with that error).
    private func cancelPreview(_ id: UUID) {
        if let index = previewQueue.firstIndex(where: { $0.id == id }) {
            let work = previewQueue.remove(at: index)
            work.continuation.resume(throwing: CancellationError())
        } else {
            activeTasks[id]?.cancel()
        }
    }

    private func runPreview(_ work: PreviewWork) async {
        work.onBegin()
        appLog("Preview extracting (\(work.mode.displayName)): \(work.url.absoluteString)", category: "Browse")
        do {
            let extracted = try await extractor.extractMedia(
                from: work.url,
                mode: work.mode,
                quality: work.quality,
                onDownloadStart: {
                    Task { @MainActor in work.onDownloadStart() }
                },
                onProgress: { fraction in
                    Task { @MainActor in work.onProgress(fraction) }
                }
            )
            // Move the file out of the shared work dir so the next job can't
            // touch it while the preview is playing.
            let ext = extracted.fileURL.pathExtension.isEmpty
                ? (extracted.isVideo ? "mp4" : "m4a")
                : extracted.fileURL.pathExtension
            let safeURL = AppPaths.previews.appendingPathComponent("\(work.id.uuidString).\(ext)")
            try? FileManager.default.removeItem(at: safeURL)
            try FileManager.default.moveItem(at: extracted.fileURL, to: safeURL)
            let media = ExtractedMedia(fileURL: safeURL,
                                       title: extracted.title,
                                       duration: extracted.duration,
                                       isVideo: extracted.isVideo,
                                       chapters: extracted.chapters)
            appLog("Preview ready: \"\(media.title)\"", level: .success, category: "Browse")
            work.continuation.resume(returning: media)
        } catch {
            if isCancellation(error) {
                appLog("Preview cancelled.", level: .warning, category: "Browse")
            } else {
                appLog("Preview failed: \(error.localizedDescription)", level: .error, category: "Browse")
            }
            work.continuation.resume(throwing: error)
        }
    }

    private func run(_ job: DownloadJob) async {
        // Counted before a single byte of work, and written to disk here rather
        // than at the end, because the case this exists for is the app not
        // coming back at all: a crash records nothing, so an attempt that isn't
        // banked up front is an attempt that never happened. Cleared again the
        // moment the job reaches a verdict — see `maxStartAttempts`.
        job.startAttempts += 1
        persistHistory()
        defer {
            if job.state.isFinishedOrStopped, job.startAttempts != 0 {
                job.startAttempts = 0
                persistHistory()
            }
        }

        // A Spotify job's URL may be a `spotify:` URI, which isn't a URL we can
        // hand to anything else — resolve it before the URL check below.
        if let ref = job.spotifyRef {
            await runSpotify(job, ref: ref)
            return
        }

        guard let url = URL(string: job.url) else {
            job.state = .failed(ExtractorError.invalidURL.localizedDescription)
            return
        }

        if job.isPlaylist {
            await runPlaylist(job, url: url)
            return
        }

        do {
            appLog("Processing: \(job.url)", category: "Queue")
            job.state = .extracting
            // A conversion after the download (VP9 → HEVC, for 1440p/4K)
            // relabels the row while it runs; its progress reuses the bar.
            let showNote: @Sendable (String?) -> Void = { note in
                Task { @MainActor in job.progressNote = note }
            }
            // One quality question per download, however many passes it takes.
            let questionScope = VideoQualityScope(
                recall: { job.qualityChoice },
                record: { [weak self] choice in
                    job.qualityChoice = choice
                    self?.persistHistory()
                })
            let extracted = try await VideoConverter.$statusNote.withValue(showNote) {
                try await VideoQualityScope.$current.withValue(questionScope) {
                    try await extractor.extractMedia(
                        from: url,
                        mode: job.mode,
                        quality: job.quality,
                        onDownloadStart: {
                            Task { @MainActor in
                                job.state = .downloading
                                self.refreshAlbumProgress()
                            }
                        },
                        onProgress: { fraction in
                            Task { @MainActor in
                                job.progress = fraction
                                self.refreshAlbumProgress()
                            }
                        }
                    )
                }
            }

            job.state = .converting
            // The catalogue's own title, where the job carried one, stays up:
            // the row settles on it a moment later anyway, and flickering
            // through the YouTube video's name on the way reads as a mistake.
            job.title = job.knownTitle ?? extracted.title
            refreshAlbumProgress()

            // Move the downloaded file into the library under a title-based name,
            // keeping its real extension (m4a for audio, mp4 for video).
            let ext = extracted.fileURL.pathExtension.isEmpty ? (extracted.isVideo ? "mp4" : "m4a") : extracted.fileURL.pathExtension
            let destinationName = AppPaths.uniqueDocumentName(
                base: extracted.title.sanitizedFileName(),
                ext: ext
            )
            let finalURL = AppPaths.documents.appendingPathComponent(destinationName)
            try? FileManager.default.removeItem(at: finalURL)
            try FileManager.default.moveItem(at: extracted.fileURL, to: finalURL)
            appLog("Saved \(finalURL.lastPathComponent)", level: .success, category: "Queue")

            // Chapter markers the extractor handed over come along for free.
            // Anything else needs a metadata-only yt-dlp lookup, and that runs
            // *after* the add — see `ChapterFetcher.attach` below.
            let chapters = extracted.chapters

            // A job that already knows what it downloaded (a discography pick,
            // whose title and artist come from Spotify) wears that instead of
            // the YouTube video title, and keeps the download title as the
            // "original" so Edit Metadata ▸ Reset still works.
            let track = Track(
                title: job.knownTitle ?? extracted.title,
                artist: job.knownArtist ?? "Unknown",
                fileName: finalURL.lastPathComponent,
                sourceURL: job.url,
                duration: extracted.duration,
                isVideo: extracted.isVideo,
                folderID: job.folderID,
                originalTitle: job.knownTitle == nil ? nil : extracted.title,
                chapters: chapters
            )
            // An album download files its tracks in the release's own order,
            // however the queue happened to finish them.
            if let folderID = job.folderID, let order = albumOrders[folderID] {
                library.add(track, orderedWithin: folderID, by: order)
            } else {
                library.add(track)
            }
            // Album art (best-effort): a Spotify-sourced enqueue carried the
            // cover URL — fetch it and hang it on the track. Never blocks the
            // queue, never fatal.
            ArtworkFetcher.attach(job.artworkURL, to: track.id, library: library)
            // English subtitles (best-effort, video only): captured off the
            // source the same way, after the file has landed, so a caption
            // track that isn't there costs the download nothing.
            SubtitleFetcher.attach(from: url, to: track.id,
                                   isVideo: track.isVideo, library: library)
            // Chapter markers, on the same terms. This used to run *before*
            // the add, which meant its second inside the Python gate was a
            // second the queue slot stayed occupied — every track waiting on
            // the previous one's metadata lookup. It patches the track when it
            // lands instead.
            ChapterFetcher.attach(from: url, to: track.id,
                                  alreadyKnown: !chapters.isEmpty, library: library)
            // A replacement — a format conversion (Library ▸ Convert to
            // Video/Audio) or a Find Alternative pick: only now that it has
            // fully landed does the original — file and all — leave the
            // library, and the replacement takes its name and its place.
            if let replacedID = job.replacesTrackID {
                library.replaceTrack(originalID: replacedID, with: track.id)
            }
            job.trackID = track.id
            job.title = track.title
            job.artist = track.artist.lowercased() == "unknown" ? nil : track.artist
            job.state = .finished
            appLog("Added to library: \"\(track.title)\" (\(track.duration.asPlaybackTime))",
                   level: .success, category: "Queue")
            persistHistory()

            // Best-effort AI organization (music/podcast + clean metadata), only
            // when the user has set up and opted into AI assist. Runs detached so
            // it never holds up the queue; re-snapshots the history once done so
            // the saved row carries the AI's clean title/artist too.
            //
            // Skipped when the job already carried both: guessing a title and
            // artist out of a YouTube video name can only do worse than the
            // catalogue's own, and a track from a discography is music by
            // construction, so there's no classification left to make either.
            let metadataKnown = job.knownTitle != nil && job.knownArtist != nil
            if let aiOrganizer, !metadataKnown {
                let id = track.id
                Task {
                    await aiOrganizer.organizeIfEnabled(id)
                    persistHistory()
                }
            }
        } catch {
            if isCancellation(error) {
                job.state = .cancelled
                appLog("Cancelled: \(job.url)", level: .warning, category: "Queue")
            } else {
                job.state = .failed(error.localizedDescription)
                appLog("Job failed: \(error.localizedDescription)", level: .error, category: "Queue")
                // A single, greppable classification line per failed job, so a
                // week of diagnostics logs can be tallied by failure mode
                // (JS-RUNTIME-PLAN "Testing & metrics").
                appLog("Failure class: \(Self.failureClass(for: error))", level: .warning, category: "Queue")
            }
            persistHistory()
        }
    }

    /// Buckets a job failure into one coarse class for the diagnostics tally.
    /// Pure string matching over the error text (the same signatures
    /// `diagnosticHint` recognises), most-specific first. `other` when nothing
    /// matches — it never guesses.
    static func failureClass(for error: Error) -> String {
        if error is OperationTimeout { return "timeout" }
        if let extractorError = error as? ExtractorError {
            switch extractorError {
            case .hlsOnly: return "hls-only"
            case .unplayableVideoCodec: return "unplayable-codec"
            case .noAudioFormat, .noVideoFormat: return "no-format"
            // Distinct from the generic http-403 below: this one says the URL
            // was rejected on its *opening* chunk, so the player client that
            // minted it is gated rather than the link having expired.
            case .streamRejectedAtStart: return "gated-stream"
            default: break
            }
        }
        let t = "\(error.localizedDescription) \(String(describing: error))".lowercased()
        func has(_ s: String) -> Bool { t.contains(s) }
        if has("sign in to confirm") || has("not a bot") || has("confirm you’re not a bot") { return "bot-check" }
        if has("po token") || has("po_token") || has("missing a po") { return "po-token" }
        if has("nsig") || has("signature extraction failed") || (has("unable to extract") && has("player")) { return "nsig" }
        if has("http 403") || has("403") || has("410") { return "http-403" }
        if has("timed out") || has("timeout") { return "timeout" }
        if has("members-only") || has("private video") || has("age") || has("unavailable") { return "unavailable" }
        if has("network") || has("connection") || has("offline") { return "network" }
        if has("truncat") || has("not playable") || has("corrupt") { return "truncated" }
        return "other"
    }

    /// Expands a playlist job: resolves the entries (running serially in the
    /// queue so its yt-dlp call never overlaps another extraction), asks the user
    /// which entries to download via a selection popup, then creates or reuses a
    /// folder named after the playlist and enqueues one download per chosen entry
    /// filed into that folder. If resolution yields nothing usable, the link
    /// falls back to a single ordinary download.
    private func runPlaylist(_ job: DownloadJob, url: URL) async {
        appLog("Resolving playlist: \(job.url)", category: "Queue")
        job.state = .extracting

        guard let playlist = await PlaylistResolver.resolve(url: url) else {
            // Couldn't resolve as a playlist — treat the link as a single video.
            appLog("Couldn't resolve as a playlist — downloading as a single item.",
                   level: .warning, category: "Queue")
            job.state = .finished
            persistHistory()
            enqueue(urlString: job.url, mode: job.mode)
            return
        }

        if Task.isCancelled {
            job.state = .cancelled
            persistHistory()
            return
        }

        job.title = playlist.title

        // Ask the user which entries to grab. Holds this job's pipeline slot
        // while the popup is open (the other slot keeps working) — the user is
        // right there having just pasted the link.
        let chosen = await requestPlaylistSelection(playlist, mode: job.mode, jobID: job.id)
        if pendingPlaylist?.jobID == job.id { pendingPlaylist = nil }

        guard let chosen, !chosen.isEmpty else {
            job.state = .cancelled
            appLog("Playlist selection cancelled — nothing downloaded.", level: .warning, category: "Queue")
            persistHistory()
            return
        }

        let folder = folder(named: playlist.title, fallback: "Playlist")
        enqueueBatch(chosen.map { QueuedLink(url: $0.url, artworkURL: $0.artworkURL) },
                     mode: job.mode, folderID: folder.id)
        job.state = .finished
        appLog("Playlist \"\(playlist.title)\" → queued \(chosen.count) of \(playlist.entries.count) download(s) into a folder.",
               level: .success, category: "Queue")
        persistHistory()
    }

    /// Expands a Spotify reference: metadata → a YouTube match per track → the
    /// ordinary download path.
    ///
    /// Everything here is plain HTTPS. The Spotify path deliberately never
    /// touches the embedded Python interpreter (no `PythonGate`, no yt-dlp, no
    /// `PlaylistResolver`), so a pasted Spotify link works on a fresh install —
    /// before the yt-dlp module has ever been fetched. Only the per-track
    /// *downloads* it spawns go through the normal extractor.
    ///
    /// With no Spotify credentials saved, a single track is read from its
    /// public page instead (`SpotifyTrackPage`), or failing that by the name
    /// the list it came from gave it (`DownloadJob.pageTrack`); a collection
    /// needs the API.
    ///
    /// A single track enqueues one ordinary download and shows no popup; an
    /// album, playlist or artist reuses the playlist machinery wholesale —
    /// selection popup, `folder(named:fallback:)`, one child job per pick.
    /// A single track's title, artists and length, from the first source that
    /// answers: Spotify's API when credentials are saved, then the track's
    /// public page (`SpotifyTrackPage`), then the name the web player showed
    /// when the item was added (`DownloadJob.pageTrack(id:)`).
    ///
    /// An API failure falls through to the next source rather than failing
    /// the download: a track the API says isn't there (404) can still have a
    /// public page, and a Development Mode app's API access is narrower than
    /// what the page shows. Only a cancellation stops here. When nothing
    /// answers, the API's own error is the one reported, since it's the most
    /// specific.
    private func spotifyTrack(id: String, client: SpotifyClient?, job: DownloadJob) async throws -> SpotifyTrack {
        var apiError: Error?
        if let client {
            do {
                return try await client.track(id: id)
            } catch {
                if isCancellation(error) { throw error }
                apiError = error
                appLog("Spotify's API couldn't read track \(id) (\(error.localizedDescription)) — trying the track's public page instead.",
                       level: .warning, category: "Queue")
            }
        }
        let why = apiError == nil ? "No Spotify credentials" : "The API didn't answer"
        if let read = await SpotifyTrackPage.track(id: id) {
            appLog("\(why) — read \"\(read.displayTitle)\" from the track's page.", category: "Queue")
            return read
        }
        try Task.checkCancellation()
        if let named = job.pageTrack(id: id) {
            // The page didn't answer either; the name the web player showed
            // when the item was added is the next best thing.
            appLog("\(why) and the track's page didn't say — matching \"\(named.displayTitle)\" by the name the web player showed.",
                   category: "Queue")
            return named
        }
        appLog("Nothing named Spotify track \(id): \(apiError == nil ? "no credentials, " : "")its page didn't say and it came with no name.",
               level: .warning, category: "Queue")
        throw apiError ?? SpotifyError.trackPageUnreadable
    }

    /// The rest of a browser **Download Album**: every track matched to
    /// YouTube, then the record queued the way Discography's Download Album
    /// queues one (`enqueueAlbum`) — one folder named after the album,
    /// wearing its cover, tracks slotted in album order, songs already in the
    /// folder skipped, and the misses left out.
    private func fileAlbum(_ collection: SpotifyCollection, from request: PageAlbumRequest,
                           job: DownloadJob) async throws {
        let albumID = request.id
        let resolved = await SpotifyResolver.resolve(collection) { [weak self] done, total in
            job.progressNote = "Finding \(done) of \(total)…"
            guard let self, self.pageAlbumJobs[albumID] == job.id else { return }
            self.pageAlbums[albumID] = PageAlbumStatus(phase: .finding, done: done, total: total)
        }
        job.progressNote = nil
        try Task.checkCancellation()
        // Taken out of the queue while it searched: a newer tap may own the
        // album's button by now.
        guard pageAlbumJobs[albumID] == job.id else { throw CancellationError() }
        guard !resolved.entries.isEmpty else { throw SpotifyError.noMatches(collection.name) }
        let cover = request.imageURL ?? collection.tracks.lazy.compactMap(\.albumImageURL).first
        let picks = resolved.entries.map {
            AlbumTrack(url: $0.url, title: $0.trackName, artist: $0.trackArtist,
                       artworkURL: $0.artworkURL ?? cover)
        }
        let considered = min(collection.tracks.count, SpotifyResolver.maxTracks)
        // The misses count against the album on its button from the first
        // tally on.
        pageAlbumMisses[albumID] = considered - resolved.entries.count
        guard let folder = enqueueAlbum(named: collection.name, tracks: picks, mode: job.mode,
                                        artworkURL: cover) else {
            throw SpotifyError.noMatches(collection.name)
        }
        pageAlbumFolders[albumID] = folder.id
        job.state = .finished
        appLog("Spotify album \"\(collection.name)\" → \(picks.count) of \(considered) track(s) matched, filed into \"\(folder.name)\".",
               level: .success, category: "Queue")
        persistHistory()
    }

    private func runSpotify(_ job: DownloadJob, ref: SpotifyRef) async {
        job.state = .extracting
        defer { job.progressNote = nil }

        // Without credentials a single track still goes on, read from its
        // public page (`SpotifyTrackPage`); an album, playlist or artist
        // stops once the link says which it is.
        let client = spotifySettings?.client

        do {
            let (kind, id) = try await ref.resolved()
            appLog("Resolving Spotify \(kind.rawValue) \(id)…", category: "Queue")
            // The shared list is single tracks only (`SharedListError`).
            if job.sharedItemID != nil, kind != .track {
                throw SharedListError.notASingleTrack
            }

            if kind == .track {
                let track = try await spotifyTrack(id: id, client: client, job: job)
                job.title = track.displayTitle
                job.artist = track.primaryArtist.isEmpty ? nil : track.primaryArtist
                try Task.checkCancellation()
                guard let url = await SpotifyResolver.youTubeURL(for: track) else {
                    throw SpotifyError.noMatches(track.displayTitle)
                }
                try Task.checkCancellation()
                job.state = .finished
                appLog("Spotify track \"\(track.displayTitle)\" → \(url)", level: .success, category: "Queue")
                persistHistory()
                enqueue(urlString: url, mode: job.mode, artworkURL: track.albumImageURL,
                        sharedItemID: job.sharedItemID)
                return
            }

            // A browser album brings the tracks its page listed: they stand
            // in when there are no credentials or the API can't read it.
            let listed = job.pageAlbum.map { SpotifyCollection(name: $0.name, tracks: $0.tracks) }
            let collection: SpotifyCollection
            if let client {
                do {
                    collection = try await client.collection(kind: kind, id: id)
                } catch {
                    guard let listed, !listed.tracks.isEmpty, !isCancellation(error) else { throw error }
                    appLog("Spotify's API couldn't read \"\(listed.name)\" (\(error.localizedDescription)) — using the \(listed.tracks.count) track(s) its page listed.",
                           level: .warning, category: "Queue")
                    collection = listed
                }
            } else if let listed, !listed.tracks.isEmpty {
                appLog("No Spotify credentials — using the \(listed.tracks.count) track(s) \"\(listed.name)\"'s page listed.",
                       category: "Queue")
                collection = listed
            } else {
                throw SpotifyError.collectionNeedsCredentials(kind.rawValue)
            }
            job.title = collection.name
            guard !collection.tracks.isEmpty else { throw SpotifyError.noMatches(collection.name) }
            try Task.checkCancellation()

            if let request = job.pageAlbum {
                try await fileAlbum(collection, from: request, job: job)
                return
            }

            // Each track costs a YouTube search, so this is the slow part —
            // the row counts them off rather than sitting on "Preparing…".
            let playlist = await SpotifyResolver.resolve(collection) { done, total in
                job.progressNote = "Resolving \(done) of \(total)…"
            }
            job.progressNote = nil
            try Task.checkCancellation()
            guard !playlist.entries.isEmpty else { throw SpotifyError.noMatches(collection.name) }

            // From here it's the YouTube playlist flow, unchanged.
            let chosen = await requestPlaylistSelection(playlist, mode: job.mode, jobID: job.id)
            if pendingPlaylist?.jobID == job.id { pendingPlaylist = nil }

            guard let chosen, !chosen.isEmpty else {
                job.state = .cancelled
                appLog("Spotify selection cancelled — nothing downloaded.", level: .warning, category: "Queue")
                persistHistory()
                return
            }

            let folder = folder(named: playlist.title, fallback: kind.rawValue.capitalized)
            enqueueBatch(chosen.map { QueuedLink(url: $0.url, artworkURL: $0.artworkURL) },
                         mode: job.mode, folderID: folder.id)
            job.state = .finished
            appLog("Spotify \(kind.rawValue) \"\(playlist.title)\" → queued \(chosen.count) of \(playlist.entries.count) download(s) into a folder.",
                   level: .success, category: "Queue")
            persistHistory()
        } catch {
            if isCancellation(error) {
                job.state = .cancelled
                appLog("Cancelled Spotify resolution: \(job.url)", level: .warning, category: "Queue")
            } else {
                job.state = .failed(error.localizedDescription)
                appLog("Spotify job failed: \(error.localizedDescription)", level: .error, category: "Queue")
            }
            persistHistory()
        }
    }

    /// Publishes the resolved playlist for the UI to present as a selection popup
    /// and suspends until the user decides. Returns the chosen entries, or nil
    /// when cancelled (popup dismissed, or the job itself cancelled). The
    /// continuation is resumed exactly once via `PlaylistDecisionBox`, whether the
    /// answer arrives from the popup or from task cancellation.
    private func requestPlaylistSelection(_ playlist: ResolvedPlaylist,
                                          mode: DownloadMode,
                                          jobID: UUID) async -> [PlaylistEntry]? {
        let box = PlaylistDecisionBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<[PlaylistEntry]?, Never>) in
                box.attach(cont)
                pendingPlaylist = PendingPlaylist(
                    jobID: jobID,
                    title: playlist.title,
                    entries: playlist.entries,
                    mode: mode
                ) { decision in box.resume(decision) }
                if Task.isCancelled { box.resume(nil) }
            }
        } onCancel: {
            box.resume(nil)
        }
    }

    /// Returns an existing active folder with this name (so re-downloading a
    /// playlist doesn't spawn duplicates),
    /// creating one if none matches. `fallback` names the folder when the name
    /// is blank.
    private func folder(named name: String, fallback: String) -> Folder {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let wanted = trimmed.isEmpty ? fallback : trimmed
        if let existing = library.folders.first(where: {
            !$0.isArchived && $0.name.localizedCaseInsensitiveCompare(wanted) == .orderedSame
        }) {
            return existing
        }
        return library.createFolder(named: wanted) ?? Folder(name: wanted)
    }

    /// The folder a release belongs in: the one the library already has for it,
    /// or a new one.
    ///
    /// Matching used to be name **plus parent**, because two artists can both
    /// have a "Greatest Hits" and each belongs under its own artist folder. But
    /// the same record can legitimately arrive filed in two places (top level,
    /// or nested inside another folder), so the strict test made a second copy
    /// of a record the library already had, which is exactly the wrong answer when a download
    /// is being *resumed* after a crash. A same-named album anywhere in the
    /// library now counts too, provided its tracks agree on the artist this
    /// release names: that's the check the parent was standing in for, and it
    /// answers the "Greatest Hits" case directly rather than by proxy.
    private func albumFolder(named name: String, fallback: String,
                             artist: String?, parent parentID: UUID?) -> Folder {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let wanted = trimmed.isEmpty ? fallback : trimmed
        if let existing = library.folders.first(where: {
            !$0.isArchived && $0.parentID == parentID
                && $0.name.localizedCaseInsensitiveCompare(wanted) == .orderedSame
        }) {
            return existing
        }
        let named = artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !named.isEmpty, let elsewhere = library.folders.first(where: {
            !$0.isArchived
                && $0.name.localizedCaseInsensitiveCompare(wanted) == .orderedSame
                && library.folderArtist(of: $0.id)?.localizedCaseInsensitiveCompare(named) == .orderedSame
        }) {
            appLog("\"\(wanted)\" is already in the library — filing into that folder rather than making a second one.",
                   category: "Queue")
            return elsewhere
        }
        return library.createFolder(named: wanted, parent: parentID)
            ?? Folder(name: wanted, parentID: parentID)
    }

    /// Queues a whole release: one ordinary download per matched track, all
    /// filed into a folder named after the album, with the release's cover
    /// attached to that folder so it shows as a thumbnail in the Library's
    /// folder list. Nested inside `insideFolderNamed` when given; otherwise a
    /// top-level album folder. Re-downloading the same album reuses its folder rather than
    /// spawning a second one.
    @discardableResult
    /// Works out ahead of time which route will serve `url`, so the first
    /// track of a batch doesn't have to discover it mid-download (see
    /// `warmRoute`). Meant for a window where the user is doing something else
    /// — the discography browser's matched tracklist, sitting on screen while
    /// they decide — and deliberately fire-and-forget: it never blocks, never
    /// reports, and does nothing at all once the route is known.
    func warmExtractionRoute(for url: String, mode: DownloadMode) {
        guard let link = URL(string: url) else { return }
        let extractor = self.extractor
        // `warmRoute` is nonisolated and async, so it leaves the main actor
        // the moment it suspends — the same way the queue drives
        // `extractMedia`.
        Task { await extractor.warmRoute(for: link, mode: mode) }
    }

    func enqueueAlbum(named albumName: String,
                      tracks: [AlbumTrack],
                      mode: DownloadMode,
                      insideFolderNamed parentName: String? = nil,
                      artworkURL: String? = nil) -> Folder? {
        guard !tracks.isEmpty else { return nil }
        let parentTrimmed = (parentName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let parent = parentTrimmed.isEmpty ? nil : folder(named: parentTrimmed, fallback: "Browse")
        let album = albumFolder(named: albumName, fallback: "Album",
                                artist: tracks.compactMap(\.artist).first, parent: parent?.id)
        // A release filed whole is an album whether or not a cover comes with
        // it — one that doesn't (the AI catalogue carries no art) wears a
        // colour until the user gives it one.
        library.convertToAlbum(album)
        ArtworkFetcher.attach(artworkURL, toFolder: album.id, library: library)
        // Recorded before anything is queued, so the first track to land
        // already has somewhere to be — and recorded for the **whole**
        // tracklist, including songs already in the folder, since that's what
        // lets a late arrival be slotted between two of them. Merged into any
        // order already there, never replacing it: filling in a couple of
        // tracks that failed the first time must not move the ones that
        // landed.
        var order = albumOrders[album.id] ?? [:]
        for (position, track) in tracks.enumerated() {
            order[track.url] = position
        }
        albumOrders[album.id] = order

        // What the folder is still missing. Pressing Download Album on a
        // record that half-landed — the ordinary way back after a crash mid-
        // album — now finishes it rather than fetching everything again. A
        // song counts as present by its **link or its title**: the YouTube
        // match for a given track can settle on a different video from one
        // session to the next, and re-downloading a song under a second name
        // is the thing to avoid.
        // Only tracks of the *requested* kind count as present: pulling a
        // record down again as video, having had it as audio, is a deliberate
        // thing to ask for and must not be read as "already have it".
        let already = library.tracks(in: album.id).filter { $0.isVideo == (mode == .video) }
        let haveURLs = Set(already.map(\.sourceURL))
        let haveTitles = Set(already.map { $0.title.lowercased() })
        let missing = tracks.filter { track in
            if haveURLs.contains(track.url) { return false }
            let title = (track.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return title.isEmpty || !haveTitles.contains(title)
        }
        guard !missing.isEmpty else {
            appLog("\"\(album.name)\" is already complete in the library (\(already.count) track(s)) — nothing to queue.",
                   level: .success, category: "Queue")
            return album
        }

        enqueueBatch(missing.map {
            QueuedLink(url: $0.url,
                       artworkURL: $0.artworkURL ?? artworkURL,
                       knownTitle: $0.title,
                       knownArtist: $0.artist)
        }, mode: mode, folderID: album.id, albumTitle: album.name)
        let skipped = tracks.count - missing.count
        appLog("Queued \(missing.count) track(s) from \"\(album.name)\" into a library folder\(skipped > 0 ? " — \(skipped) already there" : "").",
               category: "Queue")
        return album
    }

    /// Enqueues a download filed into a folder of the given name (created if
    /// need be). Blank names fall back to a generic "Browse" folder.
    func enqueue(urlString: String, mode: DownloadMode, browseFolderNamed folderName: String,
                 artworkURL: String? = nil,
                 knownTitle: String? = nil, knownArtist: String? = nil,
                 queuedTitle: String? = nil, queuedArtist: String? = nil) {
        let folder = folder(named: folderName, fallback: "Browse")
        enqueue(urlString: urlString, mode: mode, folderID: folder.id, artworkURL: artworkURL,
                knownTitle: knownTitle, knownArtist: knownArtist,
                queuedTitle: queuedTitle, queuedArtist: queuedArtist)
    }
}

/// Fetches a track's album art (best-effort, off the queue) and records it on
/// the track. The image lands in `AppPaths.artwork` as `<track-id>.jpg`; a
/// failed fetch just leaves the placeholder — never an error the user sees.
enum ArtworkFetcher {
    static func attach(_ urlString: String?, to trackID: UUID, library: LibraryStore) {
        fetch(urlString, named: "\(trackID.uuidString).jpg", into: AppPaths.artwork) { fileName in
            // Re-fetches overwrite the same file name; drop the decoded copy
            // so the new cover shows instead of the memoized old one — and the
            // folder-cover verdict with it, since that compares these files.
            TrackArtwork.invalidate(fileName: fileName)
            await MainActor.run {
                FolderCover.invalidate()
                library.setArtwork(for: trackID, fileName: fileName)
            }
        }
    }

    /// The same best-effort fetch for a **folder's** cover — an album
    /// downloaded whole from a discography wears its release art on its
    /// Library row. Kept separate from the track path only by where the file
    /// lands and which store field it records.
    static func attach(_ urlString: String?, toFolder folderID: UUID, library: LibraryStore) {
        fetch(urlString, named: "\(folderID.uuidString).jpg", into: AppPaths.folderArtwork) { fileName in
            FolderArtwork.invalidate(fileName: fileName)
            await MainActor.run { library.setFolderArtwork(for: folderID, fileName: fileName) }
        }
    }

    private static func fetch(_ urlString: String?, named fileName: String, into directory: URL,
                              record: @escaping (String) async -> Void) {
        guard let urlString, let url = URL(string: urlString) else { return }
        Task {
            do {
                var request = URLRequest(url: url)
                request.timeoutInterval = 30
                let (data, response) = try await URLSession.shared.data(for: request)
                if let http = response as? HTTPURLResponse,
                   !(200..<300).contains(http.statusCode) {
                    throw SpotifyError.http(http.statusCode, "artwork fetch")
                }
                guard !data.isEmpty else { return }
                try data.write(to: directory.appendingPathComponent(fileName), options: .atomic)
                await record(fileName)
                appLog("Album art saved (\(data.count / 1024) KB).", level: .debug, category: "Queue")
            } catch {
                if isCancellation(error) { return }
                appLog("Album art fetch failed (kept the placeholder): \(error.localizedDescription)",
                       level: .warning, category: "Queue")
            }
        }
    }
}
