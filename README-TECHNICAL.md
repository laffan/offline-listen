# Offline Listen — technical reference

For developers and coding agents. What the app does for a person is in
[README.md](README.md); this file covers how it is built, the invariants that
keep it working, and the traps that have already been hit. Code comments carry
the long-form reasoning; this is the map.

## Read first

- **No Xcode toolchain in cloud sessions.** The project has been authored on
  Linux and cannot be compiled or run there. Verify changes by reading and
  grepping: check every call site of anything renamed or removed, and keep the
  `#if os(macOS)` / `#if os(iOS)` branches compiling on both sides.
- **`project.pbxproj` is edited by hand.** Adding or removing a source file
  means touching four places: the `PBXBuildFile` entry, the `PBXFileReference`,
  the group's `children`, and the target's Sources build phase. IDs are fixed
  24-hex strings (`1A…` file refs, `1B…` build files). Prefer adding code to an
  existing file when it belongs there.
- **Deployment targets:** iOS app 16.0, widget extension 17.0, native macOS
  14.0, watchOS app. Code uses iOS 16 APIs, e.g. the single-argument
  `.onChange(of:) { new in }`.
- **Tab roots have no navigation bar** (`.toolbar(.hidden, for: .navigationBar)`);
  a screen names itself in its own content where needed (Recent and Watch use a
  large-title `Text`). Pushed screens bring their own bar.
- **Keep both READMEs current** when a feature changes: user-facing behaviour
  in `README.md`, mechanics here.
- Commit messages are a plain-sentence title plus prose body; see `git log`.

## Targets

| Target | Folder | Notes |
|---|---|---|
| OfflineListen (iOS 16 + native macOS 14) | `OfflineListen/` | One multiplatform target. Mac is **not** Catalyst and **not** sandboxed. |
| OfflineListenWidget (iOS 17) | `OfflineListenWidget/` | Home-screen widget **and** the lock-screen Live Activity views. |
| ShareExtension | `ShareExtension/` | Stashes a shared URL in the App Group and opens `offlinelisten://import`. |
| OfflineListenWatch | `OfflineListenWatch/` | Offline audio player + remote for the phone. |

The **Safari extension** (`offline-listen-extension/`) is a separate project,
`OfflineListenSafari.xcodeproj` (macOS 13: a SwiftUI containing app plus the
web extension's app extension). It shares no Swift with this project, only the
two JSON files of the Shared Download List; its own README covers it.

Shared wire-format files compiled into more than one target so the two sides
can't drift: `WatchManifest.swift` (phone + watch), `WidgetShared.swift` and
`LockScreenPlayerShared.swift` (app + widget), `SharedInbox.swift` (app +
share extension). App Group: `group.com.offlinelisten.app`.

Swift packages: **YouTubeKit** (`b5i/YouTubeKit`, from 2.8.0) — native YouTube
extractor; **YoutubeDL-iOS** (`kewlbear/YoutubeDL-iOS`, `main`) — embedded
Python + yt-dlp for iOS (no macOS slice; every `canImport(YoutubeDL)` /
`canImport(PythonKit)` branch compiles out on the Mac). PythonKit is a
transitive dependency; the forced-client recovery needs it importable.
**FFmpeg-iOS-Support** (`kewlbear/FFmpeg-iOS-Support`, from 0.0.2, iOS only)
— the in-process `ffmpeg(_:)` used for VP9 → HEVC conversion; it is already in
the graph through YoutubeDL-iOS and is listed explicitly so the app can import
it.

## UI structure

`RootView.swift` owns the `TabView`: **Search, Download, Library, Recent,
Settings**. There is no Player tab.

- **Player** — `PlayerView`, presented as a `fullScreenCover` (a `.sheet` on
  macOS) by tapping the mini player, by a lock-screen tap
  (`AppRouter.pendingPlayer`), or after a track starts from a list (`onPlay`).
  Swipe-down or the top chevron calls `returnToPlayContext()`.
- **Mini player** — `MiniPlayerBar`, attached per tab with `.miniPlayerBar`
  as a bottom safe-area inset *outside* each tab's `NavigationStack`. UIKit
  containers inside the stack don't see that inset, so every scrollable screen
  must apply `.miniPlayerClearance()`; screens that ignore the bottom safe area
  (the noise maps) read `\.miniPlayerHeight` and pad themselves.
- **Search** — `SearchView` (`BrowseView.swift`) is just the Every Noise
  browser (`EveryNoiseView`) in its own stack. On iOS its top-level mode bar
  leads with a globe (`ENBrowseMode.web`, `rootModes`): the built-in web
  browser, `WebBrowserView` — see *Built-in browser* below.
- **Download** — `DownloadView`: link/search field, Audio/Video toggle, queue
  (album jobs fold into one group). The tab badge counts active + queued jobs.
- **Library** — `LibraryTabView` (in `RootView.swift`) holds `LibraryView`
  (kept alive in a `ZStack`) and, when `AppRouter.libraryShowsWatch` is set,
  `WatchLibraryView`. `LibraryView` has the audio/video toggle
  (`@AppStorage("libraryMedia")`), the Folders/Random/All strip (hidden while
  Folders is in cover view or bulk-selecting), search, and pushes
  `LibraryRoute`s. Video is `VideoLibraryView`.
- **Watch view** — reached by long-pressing the Library tab icon.
  `TabBarLongPress` (iOS only) finds the `UITabBarController` under the window
  and adds a `UILongPressGestureRecognizer` to its `UITabBar` that only begins
  over item index `RootView.libraryTabIndex` (**2 — update it if tabs are
  reordered**). The item frame comes from the bar's `*TabBarButton` controls,
  falling back to dividing the bar evenly. A SwiftUI overlay draws the popup;
  releasing on it or tapping it switches views. Re-tapping the selected Library
  tab returns to the library (custom selection `Binding`; the setter fires on
  re-taps). Not available on macOS.
- **Recent** — `RecentView` / `RecentTracksView` (`FolderView.swift`):
  Pinned, Recent (play log), Added (`LibraryStore.addedTracks`: active
  non-video tracks by `dateAdded` desc), Ignored (snapshot per visit).
- **Settings** — `SettingsView`, with the Log (`LogView`) pushed from it.

### Where a track was started (Player swipe-down)

`playback.onStart` fires inside `PlaybackManager.play` before the calling
screen opens the Player; `RootView` uses it to stamp `AppRouter.playContext`
from the selected tab (`.search`, `.download`, `.library(LibraryPlace)`,
`.watch`, `.recent(RecentTab)`). Starts made while the Player is up don't
re-stamp. `LibraryView` and `RecentView` keep `router.libraryPlace` /
`router.recentTab` current. On swipe-down the root sets
`pendingLibraryPlace` / `pendingRecentTab` and switches tab, marking it a
*return* so `router.noteVisit` doesn't count it: a *visit* deals Random a new
hand and retakes the Ignored snapshot; a return keeps the one playing. Only
flag `returning` when the selection actually changes.

### Deep links

`WidgetDeepLink` (`WidgetShared.swift`) builds/parses `offlinelisten://`
`genre?key=`, `artist?genre=&id=` (or `?spotify=&name=`), `track?id=`,
`player`, `recent`. `AppRouter.handle` parks them; `RootView` switches tab /
plays / opens the Player, and the Every Noise browser opens a browse target
once its genre index has loaded. Anything unrecognised (`import`) falls
through to draining `SharedInbox`.

## Source map (`OfflineListen/`)

| Area | Files |
|---|---|
| App + routing | `OfflineListenApp.swift` (stores, env objects, scene phase), `RootView.swift` (tabs, Player cover, long press, `LibraryTabView`), `WidgetBridge.swift` (widget snapshot writer, `AppRouter`, `PlayContext`, `LibraryPlace`) |
| Models + library | `Models.swift` (`Track`, `Folder`, enums, `AppPaths`, `VideoQualityChooser`), `LibraryStore.swift` (library/folders persistence, memoized derived lists, recents/pins/last-played, albums/mixtapes, trim, watch flags) |
| Library UI | `LibraryView.swift` (library screen, shared track-row menus, Find Alternative), `FolderView.swift` (folder detail, Random, Recent), `VideoLibraryView.swift`, `WatchFolderView.swift` (`WatchFolderView`, `WatchLibraryView`), `AlbumViews.swift`, `MixtapeViews.swift` |
| Player | `PlaybackManager.swift` (AVPlayer engine, audio session, now-playing, remote commands, watchdog), `PlayerView.swift` (Player, mini player, scrubber, sleeve actions, captions overlay, `TrackArtwork`/`FolderArtwork` loaders), `TrimEditor.swift`, `Subtitles.swift`, `ChapterSplitter.swift` |
| Lock screen | `LockScreenPlayer.swift` (app side), `LockScreenPlayerShared.swift`, `OfflineListenWidget/LockScreenPlayerActivity.swift` (views) |
| Downloads | `DownloadManager.swift` (queue, `DownloadJob`, album enqueue/progress, `ArtworkFetcher`, `VideoQualityChooser` use, background tasks, `enqueueShared`), `DownloadView.swift`, `SharedDownloadList.swift` (the shared list's file formats, `SharedDownloadListStore`) |
| Built-in browser | `WebBrowserView.swift` (iOS: `WebBrowserModel`, desktop/mobile per site, the page script, address bar and toolbar **+**, `BrowserSidebar`), `browser-page.js` (the app's own page script: `offlineListenPageTrack`, the tracklist **Download Song** and album **Download Album** buttons), `browser-zoom.js` (the iPhone viewport zoom), `BrowserLists.swift` (both platforms: `BrowserLink`, `BrowserPageTrack`, `BrowserListStore`, `TrackedItemRecorder`); the content scripts are bundled from `offline-listen-extension/Extension/Resources/` |
| Extraction | `CompositeExtractor.swift`, `VimeoExtractor.swift`, `YouTubeKitExtractor.swift`, `YouTubeExtractor.swift` (`MediaExtractor`, yt-dlp extractor + forced-client recovery, `MediaVerifier`, `MediaDuration`), `ExtractionMemory.swift`, `AudioStreamDownloader.swift`, `HLSDownloader.swift`, `VideoMerger.swift`, `VideoAudioExtractor.swift`, `PlaylistResolver.swift`, `ChapterFetcher.swift` |
| Python / JS | `PythonGate.swift`, `PythonBridge.swift`, `JSChallengeSolver.swift`, `POTokenMinter.swift`, `ytdlp/` (bundled solver scripts + yt-dlp plugin; see `ytdlp/scripts/README.md`), `MacYtDlp.swift` (Mac subprocess yt-dlp) |
| Spotify | `SpotifyClient.swift` (client, rate limiter, usage meter, metadata cache), `SpotifyRef.swift`, `SpotifyResolver.swift` (YouTube matching, `AlbumConversion`), `SpotifySettings.swift` |
| AI | `AnthropicClient.swift`, `AISettings.swift` (Keychain), `AIOrganizer.swift` (music/podcast + clean title/artist), `DiscographyAgent.swift` (Top 10 names) |
| Every Noise | `EveryNoiseData.swift` (dataset store, shard LRU, `ENArtistIndex`, preview player), `EveryNoiseView.swift` (browser, genre page, artist bar, `ENDiscographyView`), `NoiseMapView.swift` / `NoiseMapViewMac.swift`, `EveryNoiseUpdates.swift` (opt-in harvest), `EveryNoiseData/` (bundled data) |
| Discography + preview | `DiscographyBrowserView.swift` (album-first catalogue browser, Spotify provider, song search, artist bio), `BrowsePreviewView.swift` (listen-first modal + `BrowsePreviewModel`), `BrowseModels.swift` (`BrowseItem`), `BrowseFetchers.swift` (`BrowseHTTP`, `YouTubeSearchResolver`), `BrowseTrackStatusButton.swift` |
| Sync + watch | `LocalSync.swift`, `WatchSync.swift`, `WatchManifest.swift` |
| Misc | `SettingsView.swift`, `LogView.swift`, `Logger.swift` (`LogStore`, `DiagnosticLogFile`), `SharedInbox.swift`, `WidgetShared.swift`, `Platform.swift` (UIKit/AppKit shims, `ImageCache`, `BackgroundActivity`) |

## Persistence

All app data is local; the iOS app uses `Documents/` (`AppPaths`).

| File / dir | Holds |
|---|---|
| `library.json`, `folders.json` | Tracks and folders (folder style, `isAlbum`, user order). |
| `downloads.json` | Queue history (500 most recent) **and** unfinished jobs, written at enqueue. |
| `recents.json`, `recent-pins.json`, `last-played.json` | Play log (200), pins, per-track last-played date (Ignored list). |
| `watched-videos.json` | Videos played to the end. |
| `everynoise-history.json` | Browser visit log (200). |
| `spotify-catalogue.json` | Spotify metadata cache — kept indefinitely. |
| `sync-roots.json`, `sync-manifest.json`, `sync-pending.json`, `Synced/<root>/` | Local sync roots, import stamps, export journal, replica copies. |
| `shared-list-status.json` | The app's own copy of every Shared Download List status it has reported (the folder may be unreachable when a job changes). The folder's bookmark is `UserDefaults` `sharedListFolderBookmark`. |
| `browser-history.json`, `browser-added.json` | The built-in browser's Listened (300 newest) and Added lists. Sign-ins live in WebKit's default website data store, not here. |
| `Artwork/`, `FolderArtwork/`, `MixtapeCovers/`, `Subtitles/` | Per-track/folder art, mixtape covers, `.vtt` captions. |
| `EveryNoiseUpdates/` | Harvested dataset additions (JSONL). |
| `diagnostics.log`, `diagnostics-previous.log` | Synchronous mirror of the Log, rolled at launch. |

Older builds may have left `browse.json`, `Discographies/` and
`saved-for-later.json` (removed features); nothing reads them.

## Download pipeline

```
link ─► CompositeExtractor (Vimeo → YouTubeKit → yt-dlp) ─► AudioStreamDownloader / HLSDownloader
     ─► (VideoMerger | VideoAudioExtractor) ─► MediaVerifier ─► library ─► art / chapters / subtitles / AI (best-effort)
```

- **Queue** (`DownloadManager`): two concurrent slots; newest-first list,
  oldest-first execution. Multi-link actions use `enqueueBatch` (one mutation
  — a per-link loop crashed `List` diffing). Unfinished jobs persist and
  resume at launch; each start is counted *before* work begins and a job is
  failed after three starts with no verdict (crash-loop guard). A background
  assertion runs while working and a `BGProcessingTask` is scheduled on
  backgrounding. `enqueueAlbum` files a release into one folder in tracklist
  order with catalogue titles/artists/cover, reuses an existing same-named
  album, and queues only missing tracks.
- **Extractors** sit behind `MediaExtractor`; `canHandle` lets the composite
  skip ones that don't apply; cancellation never triggers a fallback.
  yt-dlp canonicalises YouTube URLs, gives the default path 60 s (90 s off
  YouTube), then `extractViaForcedClients` tries player clients one by one
  (audio leads with `android_vr`, video with `tv` for higher-resolution H.264;
  `ios` is last — its formats need a PO token this app can't mint). A gated audio stream falls back to the same
  client's muxed mp4 first.
- **`ExtractionMemory`** (session-only, never persisted): rests YouTubeKit
  after repeated URL-less responses, re-sorts clients by what has worked,
  skips the default yt-dlp resolve after repeated opening-chunk rejections
  (re-probing every eighth job). `warmExtractionRoute` learns the route with
  two-byte range requests while a discography is on screen.
- **`PythonGate`** serialises *every* interpreter call app-wide (concurrent
  calls crash). It is release-on-completion, so a timed-out extraction still
  holds it. Errors leaving the gate are flattened to `InterpreterError` strings
  while it is held (`PythonError` touches the interpreter). Never use
  PythonKit's trapping APIs on the download path (`Python.import` is `try!`;
  use `attemptImport` / `.throwing`). Call
  `PythonBridge.ensurePythonRunning()` before any code that might be the first
  to touch Python (chapters, playlists) — an uninitialised interpreter kills
  the process. Each attempt closes its `YoutubeDL`, clears the log buffer and
  runs a GC pass (`PythonBridge.Memory`); log entries are clipped to 2,000
  chars.
- **JS runtime**: `JSChallengeSolver` (yt-dlp-ejs scripts in JavaScriptCore)
  and `POTokenMinter` (BotGuard in a hidden `WKWebView`) register as yt-dlp
  providers lazily, once Python has been bootstrapped and is idle. Both are
  best-effort. Plan: `docs/JS-RUNTIME-PLAN.md`.
- **`AudioStreamDownloader`**: 5 MB byte ranges with backoff; on 403/410/416
  the URL is re-resolved via the job's refresher and resumed at its offset; a
  rejection before the first byte gets one refresh then fails as
  `streamRejectedAtStart` (moves to the next client); short bodies are
  retried, never saved truncated.
- **Formats**: audio is `.m4a` (or a raw mp3/aac/wav/aiff), else extracted
  from the smallest muxed mp4. Video plays as served only when it is
  H.264/HEVC (`PlayableVideoCodec`), muxed with `VideoMerger`. HLS-only
  sources are joined as fMP4 by `HLSDownloader` (no MPEG-TS, no segmented
  DASH, no live). YouTube's H.264 stops at 1080p and everything taller is
  VP9 or AV1. The target devices (iPhone 13 Pro / A15, iPad Pro M1) decode
  neither — no AV1 hardware decoder, and iOS gives apps no VP9 decoder — so
  1440p/4K come down as **conversions**:
  - `VideoConverter` (in `VideoMerger.swift`) takes SDR VP9 (`vp9`,
    `vp09.00.*`) up to 2160p; HDR VP9 (`vp09.02`, itags 330–337) and AV1
    are never offered. FFmpeg decodes VP9 in software and encodes with
    `hevc_videotoolbox` (`-tag:v hvc1`), copying AAC or re-encoding Opus to
    AAC 192k, into a `.mp4` in `AppPaths.work`. Bitrate: 1.25× the
    source's `tbr`, floored at 20/30 Mbps (≥1800p, ≤30/>30 fps), 10/15
    (≥1300p) or 6/9, capped at 60 Mbps. Progress comes from `-progress
    <file>` (`out_time_us`); the job row reads "Converting to HEVC" through
    the task-local `VideoConverter.statusNote`. The result must have a
    video and an audio track and not fall short of the source duration by
    more than max(2 s, 2%).
  - **iOS**: in-process FFmpeg 6 from `kewlbear/FFmpeg-iOS-Support`
    (`ffmpeg(_:)`, now an explicit package dependency; the libraries come
    from `FFmpeg-iOS-Lame` via YoutubeDL-iOS). That entry point keeps global
    state behind a `setjmp`, so runs are serialized on a private
    `PythonGate`, on their own 8 MB-stack thread, and yt-dlp's subprocess
    shim is re-installed first (`PythonBridge.refuseSubprocesses`) so
    YoutubeDL-iOS can't call into it concurrently. Cancel truncates the
    inputs (FFmpeg's signal flags persist across runs, so no signal is
    sent). VideoToolbox sessions are invalidated in the background, so the
    idle timer is disabled for the run, and a run that saw the app
    backgrounded is retried (≤3 attempts) once the app is on screen again.
  - **Mac**: a system `ffmpeg` (Homebrew paths, as for yt-dlp) that lists
    `hevc_videotoolbox` in `-encoders`; checked once per session.
    `MacYtDlp.videoChoice` reads the format list, offers native H.264
    (direct, or video-only when ffmpeg can merge) plus VP9 webm conversions,
    and downloads `video_id,audio_id` before converting.
  - Conversions are offered only to jobs that ask (`VideoQuality.allowsConversion`
    is `.ask` only) — a batch or a standing preference never starts one.
    A failed conversion withdraws them for the session
    (`VideoConverter.withdraw`), and the picker's footer says why.
  - Both extractors offer them: YouTubeKit (`StreamKind.convertedVideo` /
    `.conversionAudio`) and yt-dlp's forced-client path
    (`downloadPlayable` → `downloadConverted`); the yt-dlp default path
    always reads the full ladder for an `.ask` job when conversions are on
    offer, since its default selection holds no VP9. YouTubeKit's
    `mimeType` carries no codecs (and `codec` only when it has no dot), so
    its streams are classified by the `itag` in their URL
    (`YouTubeKitExtractor.codecs(of:)`).
  - When a capped job's default extraction settled on nothing within the
    cap, the full ladder is read rather than "degrading" upward.
- **Resolution picker**: every single video job asks (`enqueue`'s
  `asksQuality` defaults to true; `enqueueLinks` asks for each video link;
  only `enqueueBatch` — playlist children, album tracks, Browse's bulk
  download — takes the standing preference). It asks *after* extraction, from
  the renditions actually offered (`VideoQualityChooser`), once per job: the
  answer lives on the job (`DownloadJob.qualityChoice`, reached through the
  task-local `VideoQualityScope` that `run` sets) so the later passes of the
  same download (YouTubeKit, yt-dlp default, each forced client, HLS) reuse
  it, and it's saved in `downloads.json` so a relaunch-resumed job neither
  re-asks nor loses a conversion choice. Nothing carries between jobs: the
  same URL queued again asks again. A one-row list still asks; an empty one
  doesn't (that pass fails and the next asks). YouTubeKit hands a list with
  fewer than two heights to yt-dlp unasked, since that's what a stripped
  response looks like. Vimeo's progressive files and HLS masters (Vimeo's
  and yt-dlp's) ask too. On iOS a question waits for the app to be active
  before it's shown (a background-window resume can reach one). **Only a
  choice downloads**: Cancel, a swipe down, `onDisappear`, the 5-minute
  timeout, or the job's own Cancel answer `.declined`, and `cap(...)` throws
  `CancellationError` — every layer passes that up via `isCancellation`
  (yt-dlp's outer catch rethrows it unwrapped) and the job ends Cancelled.
  Questions queue one at a time (FIFO, half-second hand-over between
  sheets). Each question logs why it has no conversion rows (`Queue`:
  "No conversions offered: …"). Conversion rows read
  "VP9 → HEVC · size · converted on this device" and sort below a native row
  of the same height; the footer explains what a conversion costs
  (`VideoConverter.pickerNote`), names taller renditions withheld for codec
  (`withheld:`), and, when conversions are unavailable, why. The sheet is
  presented from `RootView` (and from inside the Player cover while it is up).
- **`MediaDuration`** reads a file's length twice (container and decoded
  frames) to catch AVFoundation's HE-AAC/SBR ~2× over-read; the recorded
  duration wins over a container that claims far more.
- **Diagnostics**: categories (`Queue`, `Browse`, `Player`, `Subtitles`,
  `Widget`, …), `diagnosticHint(for:)` lines, one `Failure class:` line per
  failed job, captured yt-dlp logger output, auto-refresh of a stale yt-dlp
  module once per session.
- **Mac**: `MacYtDlp` runs a real `yt-dlp` binary (Application Support copy →
  Homebrew/system → bundled `Contents/Helpers/yt-dlp` from
  `tools/embed-ytdlp.sh`). Needs the non-sandboxed target. `tools/install-macos.sh`
  builds and installs the Mac app.

Post-download extras are best-effort and never fail a job: `ArtworkFetcher`
(cover URL carried on the job), `ChapterFetcher`, `SubtitleFetcher` (watch
page `captionTracks` first, yt-dlp second; only if the module is already
present), `AIOrganizer` (skipped when the catalogue already named the track).

## Shared Download List

The Safari extension and the app meet in a folder the user picks on both sides
(iCloud Drive or another cloud drive). Two files, **one writer each**, because
a cloud drive settles a file edited on two machines by keeping one side's copy
(iCloud) or both as a conflicted copy (Dropbox):

- `offline-listen-shared-list.json` — written only by the extension:
  `{ format: "offline-listen.shared-list", version: 1, updatedAt, items: [{ id, url, mode, source?, title?, artist?, addedAt? }] }`.
  `id` is a UUID; `url` is normalised by the extension (`open.spotify.com/track/<id>`,
  `www.youtube.com/watch?v=<id>`); `mode` is `audio` or `video`.
- `offline-listen-shared-status.json` — written only by the app:
  `{ format: "offline-listen.shared-status", version: 1, updatedAt, items: { <id>: { state, updatedAt, message?, title?, artist?, downloadedAt? } } }`,
  `state` ∈ `queued`, `downloading`, `downloaded`, `failed`, `cancelled`.

App side (`SharedDownloadList.swift`, `SharedDownloadListStore`, an
environment object created in `OfflineListenApp` and held weakly by
`DownloadManager.sharedList`):

- The folder is a security-scoped bookmark, chosen in Settings ▸ Shared
  Download List with the same `fileImporter` as Local Sync
  (`FolderPurpose.sharedList`). `startAccessingSecurityScopedResource`
  returning false isn't treated as fatal (the unsandboxed Mac app gets false).
- **Download Shared List** (`downloadList(using:)`) reads both files off the
  main actor: `startDownloadingUbiquitousItem`, then up to 10 s (20 × 0.5 s)
  waiting for `ubiquitousItemDownloadingStatus == .current`, then a coordinated
  read — so it gets the newest version iCloud has, not a stale local copy.
  Remote statuses are merged into the local ones (another device may have done
  the work), then every item not `downloaded` and without an unfinished job
  (`hasUnfinishedJob(forSharedItem:)`) goes to `enqueueShared`. The result is a
  `SharedListOutcome`; everything but a plain "queued" is shown as an alert.
- `enqueueShared`: a Spotify link becomes a resolver job (`isPlaylist`,
  `spotifyRef`, the list's title/artist as `queuedTitle`/`queuedArtist`, and
  its `duration` as `queuedDuration`), which
  must resolve to **one track** (`SharedListError.notASingleTrack` otherwise —
  the extension only adds track links); its child carries the same
  `sharedItemID`. Anything else goes through `makeJob`, with
  `asksQuality: true` for video so the job is an `.ask` job (conversions are
  only offered to those) and `qualityChoice` pre-set to
  `DownloadManager.sharedListQuality` (`VideoQualityChoice(cap: nil)`: the
  best rendition, conversions included) so nothing is asked.
- **Reporting**: `DownloadJob.sharedItemID` (saved in `downloads.json`, so a
  resumed job still reports) and `onStateChange`, fired from `state`'s
  `didSet`. `watchShared` hooks it to `reportShared`: queued → `queued`;
  extracting/downloading/converting → `downloading`; finished → `downloaded`
  (not for the Spotify resolver row, whose child reports); failed (with the
  error) and cancelled as themselves. Removing a still-queued shared job
  records `cancelled`.
- `record` keeps `downloaded` sticky (a later cancel/fail of a duplicate
  doesn't undo it), saves the local copy, and writes the status file after a
  2 s debounce (immediately after Download Shared List). The write reads the
  remote file, merges (`downloaded` wins, otherwise the newer `updatedAt`),
  and writes with `NSFileCoordinator`, pretty-printed with sorted keys.
- Also fixed in passing: a relaunch-resumed Spotify resolver job
  (`stateRaw == "pending"`, `isPlaylist`) gets its `spotifyRef` back from the
  URL in `loadHistory`; before, `run` handed the open.spotify.com URL to the
  playlist resolver, which can't read it.

Extension side, in brief (details in its README): content scripts record a
track after ~5 s of playback (ads and paused players excluded) into
`storage.local`; the popup's **+** goes background script →
`browser.runtime.sendNativeMessage` → `SafariWebExtensionHandler`, which reads
and writes the list with coordinated I/O. The extension's app extension can't
use the containing app's app-scoped bookmark, so the app stores the folder's
**path** in an App Group (`$(TeamIdentifierPrefix)com.offlinelisten.safari`)
and the extension carries sandbox read-write exceptions for
`~/Library/Mobile Documents/` and `~/Library/CloudStorage/` — which limits the
folder to those two places.

## Built-in browser

iOS only (the Mac has Safari and the extension). The globe mode in
`EveryNoiseView` mounts `WebBrowserView` the first time it's chosen and then
keeps it mounted, hidden (`opacity 0`, no hit testing) under the other modes,
so the page isn't reloaded and keeps playing. `WebBrowserModel` is a
`@StateObject` of `EveryNoiseView`; its `WKWebView` is created on first use
and re-parented into each container (`BrowserWebView`).

- **Sign-ins persist**: `websiteDataStore = .default()` (on disk). Google
  refuses its sign-in in embedded web views (`disallowed_useragent`, enforced
  since 2021); nothing here tries to get round that.
- **Desktop or mobile, per site** (`BrowserSiteMode`): open.spotify.com picks
  its page on the server by `User-Agent`. Checked with curl (December 2026):
  Mac Safari's exact shape (`… (KHTML, like Gecko) Version/x Safari/605.1.15`)
  gets the desktop web player; an iPhone UA, an iPad UA, a Mac UA ending
  `Mobile/15E148 Safari/604.1` (what the first build sent on an iPad, where
  WebKit's desktop UA appends the app name) and a Mac UA with no Safari
  version all get `mobile-web-player`. So the user agent is always set
  explicitly (`customUserAgent`, `WebBrowserModel.userAgent(for:)`), with
  `WKWebpagePreferences.preferredContentMode` to match, in
  `decidePolicyFor:preferences:` for main-frame http(s) navigations. WebKit
  also carried a site quirk that sent iPads an iPhone UA for spotify.com in
  mobile mode (removed upstream in May 2026, bugs.webkit.org 315333); asking
  for desktop mode keeps that path out of it. A `customUserAgent` set while a
  navigation is being decided only reaches the next request (bugs.webkit.org
  313542), so a main-frame GET whose site needs the other UA is cancelled and
  loaded again with it; a POST or back/forward goes ahead as is. `load(_:)`
  sets the UA before loading. Defaults: spotify.com desktop, else desktop on
  iPad and mobile on iPhone; the house menu's Request Desktop/Mobile Website
  stores an override per site (`site(of:)`: last two labels, three under a
  two-letter TLD with a short second level) in `UserDefaults`
  (`browserSiteModes`) and reloads.
- **Zoom** (iPhone only, `browser-zoom.js`): Spotify's desktop page still says
  `width=device-width, initial-scale=1, maximum-scale=1`, so on an iPhone its
  desktop layout is laid out 390 points wide. A document-start user script
  rewrites any viewport that follows the device's width (`width=device-width`,
  or no width with a scale) to `width=device-width, initial-scale=z,
  minimum-scale=z`; WebKit's `ViewportConfiguration::layoutWidth()` then
  widens the layout to view width ÷ z when the stated width doesn't fill the
  view at that scale, so 50% lays the page out 780 wide at half size. The
  page's own content is kept on the tag (`data-offline-listen-original`) and
  put back at 100%; a `MutationObserver` catches tags added or changed later,
  and fixed-width or missing viewports are left alone. `WKWebView.pageZoom`
  wasn't used: on iPhone it has been reported to misbehave
  (bugs.webkit.org 213603). Defaults: 0.5 for a site in desktop mode, 1
  otherwise; Zoom Out/In in the house menu steps through 0.5–1.0, stored per
  site in `UserDefaults` (`browserZooms`), reinstalls the user scripts with
  the new per-site map (`globalThis.offlineListenZoomConfig`) and applies it
  to the page on screen (`offlineListenZoom(z)`).
- **Page script** (`WebBrowserModel.pageScript`): a `WKUserScript` at
  document end (after the zoom script at document start), main frame only, in
  a named `WKContentWorld`, so the page's own JavaScript can't see it. It defines `browser.runtime.sendMessage` as a
  post to the `offlineListen` message handler, watches for unmuted media
  starting (`play` events in capture, plus Media Session `playbackState`),
  and runs `content-spotify.js` / `content-youtube.js` — the extension's
  files, bundled as app resources by `SOURCE_ROOT` paths in the pbxproj, so
  there is one copy — only on their hosts, then the app's own
  `browser-page.js`. `played` messages are accepted
  only from those hosts and only with a link of the two normalised shapes
  (`BrowserPlayedTrack`). `debug` messages from those hosts go to the Log tab
  (category Browser). The handler is held through a weak proxy (the content
  controller retains handlers).
- **Spotify track id** (`content-spotify.js`, shared with the extension): in
  late 2026 Spotify renamed `now-playing-widget` to `now-playing-widget-v2`
  (matched as `[data-testid^="now-playing-widget"]`), and its title links to
  `/album/<id>`, its artists to `/artist/<id>`, with no track id. The id comes
  from, in order: a `/track/` or `spotify:track:` link in the widget (older
  markup); a `tracklist-row` on the page whose `internal-track-link` text and
  `/artist/` links match the widget's title and artists (one id only); the
  same-origin embed page of the album (or playlist) the widget links to,
  `/embed/album/<id>`, whose `__NEXT_DATA__` JSON lists
  `props.pageProps.state.data.entity.trackList[]` with `uri`, `title` and
  `duration` (ms), matched by title (case, spacing and curly quotes folded;
  nearest length breaks a tie), fetched once per album. With no widget, only
  the title's link is read, not the whole footer, so another track's link
  can't be taken. The play is reported once the lookup settles; one that
  failed is retried after 45 s while it plays, and a linked report carries
  `replaces: "spotify-title:…"` so both histories (`recordPlay` in
  `BrowserLists.swift` and `background.js`) drop the name-only entry. A play
  reported without a link sends a `debug` message with what was tried and
  the widget's links.
- **Toolbar +**: `BrowserLink` parses the address (Spotify `/track/<id>`,
  also under `/intl-xx/` or `/embed/`; YouTube `watch?v=`, `/shorts/`,
  `/live/`, `/embed/`, `youtu.be`) into the normalised link; the button is
  disabled unless it parses and `remainingModes(for:)` isn't empty, and shows
  a check or an arrow once added. Tapping it asks the page
  (`callAsyncJavaScript` in the content world →
  `offlineListenPageTrack()`) for title, artist and length: the now-playing
  widget when it links to that track or shows the page's `h1` title, the meta tags of Spotify's phone page, the
  English `document.title` ("… - song and lyrics by … | Spotify"), then the
  header's `h1` and `creator-link`s; YouTube uses the title, owner link and
  `<video>` length. The call always returns an object (WebKit's Swift
  result wrappers have trapped on a nil result).
- **Download Song** (`browser-page.js`, open.spotify.com only): every
  `[data-testid="tracklist-row"]` with a `/track/` link gets a
  `button.offline-listen-add` inserted before its `more-button`, re-read on
  each pass (a `MutationObserver` on child lists and `href`, debounced, plus a
  2 s sweep) because rows are virtualised and recycled. The button stops
  pointer, mouse, touch, key and double-click events so the row neither
  selects nor plays, and posts `{type: "add", track: {url, title, artist,
  duration}}` — artist from the row's `/artist/` links, length from its
  `m:ss` cell. The app accepts it only from open.spotify.com and only if
  `BrowserPageTrack` parses the link, and queues it as audio. The app pushes
  each link's newest state (`BrowserListStore.states(of:)`) into the world
  with `offlineListenStates(map)` whenever `additions` changes and after
  each page load; a failed or cancelled track can be tapped again. The
  button is a filled red (`#e22134`) pill whose text is the state (Download
  Song, Queued, Downloading…, Downloaded, Retry Download), set with
  `textContent` rather than `innerHTML` in case the page's content policy
  refuses markup; its styles live in one injected `<style
  id="offline-listen-style">`.
- **Download Album** (`browser-page.js`, open.spotify.com `/album/<id>`,
  also under `/intl-xx/`): one `button.offline-listen-album` in the same
  style, larger, appended to the header's `action-bar-row` (play, save, …),
  or placed after the `h1` when there is none; it is moved back if React
  re-renders the header and removed off album pages. A tap fetches the
  album's same-origin embed page (`/embed/album/<id>`, no cookies, 10 s
  timeout) for `entity.trackList[]` (`uri`, `title`, `subtitle`,
  `duration` in ms), the widest https `coverArt` source and the artist; if
  that fails it uses the tracklist rows on screen and the header's `h1`,
  `creator-link` and cover image (or `document.title`), and posts
  `{type: "addAlbum", album: {id, title, artist, imageURL, tracks}}`. The
  app accepts it only from open.spotify.com and only if
  `BrowserPageAlbum(message:)` parses (22-character id; Spotify track links
  only, deduplicated, at most 200; https cover only) and calls
  `DownloadManager.enqueuePageAlbum`, which ignores an album already finding
  or downloading and otherwise queues one album job (`isPlaylist`,
  `spotifyRef .direct(.album, id)`, the request kept on
  `DownloadJob.pageAlbum`). `runSpotify` lists its tracks from the Web API
  when a client exists, falling back to the page's list on any error but
  cancellation, and from the page's list without credentials; then
  `fileAlbum` matches them with `SpotifyResolver.resolve` (as Discography's
  Download Album does, five at a time) and hands the matches, in album order
  with the catalogue titles and artists (`PlaylistEntry.trackName` /
  `trackArtist`) and the cover, to `enqueueAlbum` — so the songs land in one
  library album folder, an existing same-named album is reused and songs
  already there are skipped. The album job then finishes; the songs are
  ordinary audio jobs. `pageAlbums` (`PageAlbumStatus`: finding,
  downloading, downloaded, failed, cancelled; done/total/missed) is
  rebuilt from `albumProgress` in `refreshAlbumProgress` and pushed to the
  page with `offlineListenAlbumStates(map)`, which labels the button
  (Getting Album… until the app answers, Finding Songs d/t, Downloading d/t,
  Album Downloaded, Retry N Missing, Retry Album). Clearing or restarting
  the album job before its songs are queued puts the button back
  (cancelled), and anything the old job reports afterwards is ignored
  (`pageAlbumJobs` names each album's current job; `fileAlbum` stops after
  its search if it is no longer that job); Restart then queues a fresh one.
  A tap on Retry N Missing queues the album again and `enqueueAlbum` skips
  the songs already downloaded. While an album's songs are still
  downloading a second request for it is refused with a Log line. The
  request (`PageAlbumRequest`, Codable) is saved on the job's
  `DownloadRecord` unless it finished, so an album still waiting at a
  relaunch resumes with its page's tracks and button state.
- **Audio hand-off**: page media starting pauses `PlaybackManager` and stops
  `ENPreviewPlayer`; either of them starting calls
  `pauseAllMediaPlayback`. Non-HTTP(S) navigations (app links such as
  `spotify:`) are cancelled; `target=_blank` loads in place.
- **Sidebar** (`BrowserSidebar`): beside the page at regular width, a sheet
  (medium/large detents) at compact width. **+** calls
  `BrowserListStore.add`, which records a `BrowserAddition` and queues it
  through `DownloadManager.enqueueShared` with an id `browser:<UUID>` — so it
  gets everything a Shared List item gets (single-track Spotify resolution,
  `sharedListQuality`, resume, restart). The page's length rides along as
  `SharedListItem.duration` → `DownloadJob.queuedDuration` (live jobs only). `reportShared` sends a job's states
  to `browserList` when `BrowserListStore.owns(id)`, else to `sharedList`
  (both are `TrackedItemRecorder`s). Downloaded is sticky. A failed or
  cancelled item offers **+** / retry again; removing an item from Added
  doesn't touch its download. The Shared List tab uses
  `SharedDownloadListStore.refresh()` (read-only) and
  `downloadList(using:inline: true)`, whose outcome goes to `inlineOutcome`
  rather than the Download tab's alert.

## Playback

- `PlaybackManager.play(_:in:restrictToCategory:)`: aggregated lists keep
  autoplay within the started media category; curated lists (folders, pins,
  Random, Added, Ignored) pass `false` and play straight through.
- **Autoplay robustness**: items are swapped in without a nil gap; audio
  session interruptions and route changes are handled; rate and item status
  are observed; a watchdog on a `.common`-mode timer treats a frozen playhead
  as the end (by either duration) or a stall, but stands down until the item
  is `.readyToPlay`. The advance is claimed once per track. Track changes run
  under a `BackgroundActivity`. Reasons are logged under `Player`.
- **Lock screen**: songs/videos get next/previous; podcasts get ±15/30 (iOS
  shows one pair). A `RemoteAudioSource` (the preview modal) can borrow
  now-playing and the remote commands; all external transports (lock screen,
  watch, Live Activity) go through the `remote…` methods so they drive
  whatever is audible.
- **Live Activity** (iOS 17): back 15 / forward 30, previous/next names,
  Recent, Close while paused. Buttons are `AudioPlaybackIntent`s running in
  the app. iOS is reported to drop updates from an app whose only background
  work is audio, so the content state carries the track after next and a
  stale date at track end, letting the view shift names without an update.
  Ended on `willTerminate` and at every launch. Unverified on a device.
- **Video**: `AVPlayerViewController` for the picture, the app's own
  transport. Captions are drawn by the app (`SubtitleOverlay`, 5 Hz clock with
  the 2 Hz ticker as fallback; its container must be a `ZStack`, not a
  `Group`, or the clock oscillates).

## Spotify

Client Credentials only (public metadata). Credentials in the Keychain.

- `SpotifyRateLimiter`: every request claims a slot in a rolling 30 s window
  (cap 30). A 429's `Retry-After` is recorded globally, persisted per client
  id, and honoured before sending; repeated 429s back off exponentially. A
  `Retry-After` over 15 minutes is an **endpoint daily cap** (seen on
  `/artists/{id}/albums`) and is recorded against that endpoint only; new
  credentials don't clear it.
- `SpotifyMetadataCache` keeps artist lookups, release lists and tracklists
  forever; only the artist page's Refresh and Settings' Clear Artist Cache
  read past it.
- The release list is walked in two budgeted passes
  (`SpotifyClient.catalogueGroups`: albums 100, singles + compilations 60),
  and the page says when a catalogue was cut short; `limit=50` is tried once
  per client id and dropped if refused; tracklists use `/albums?ids=` (20 per request) and ISRCs one
  `/tracks?ids=` sweep. `SpotifyUsageMeter` counts the day's requests.
- Matching (`SpotifyResolver`): ISRC search first, then `"artist - title"`
  with a ±15 s duration gate; at most 200 tracks per paste.
- **One track, many sources** (`DownloadManager.spotifyTrack(id:client:job:)`):
  with credentials, `GET /tracks/<id>`; if that fails for any reason but
  cancellation (a 404 included), the track's public page, then the name the
  item came with; the API's error is reported only when nothing answers.
- **No credentials** (`runSpotify`): a single track is still resolved.
  `SpotifyTrackPage` fetches `open.spotify.com/track/<id>` as an iPhone
  (Safari on a Mac gets the web player's empty shell) and reads `og:title`,
  `music:musician_description` (split on ", " only when that gives as many
  names as there are `music:musician` tags — "Tyler, The Creator" stays
  whole), `music:duration`, the album from `og:description` and `og:image`;
  it refuses a page whose `og:url` names another track. No ISRC, so the match
  is the title search with the duration gate. If the page can't be read, a
  list item falls back to the name it came with (`DownloadJob.pageTrack`,
  using `queuedDuration` when the browser supplied one); otherwise
  `SpotifyError.trackPageUnreadable`. Albums, playlists and artists throw
  `collectionNeedsCredentials`.

## Every Noise browser

- Data in `OfflineListen/EveryNoiseData/` (folder reference): `genres.json`
  index, `genres/<key>.z` raw-DEFLATE JSON shards (inflated on demand, small
  LRU), `artists.idx.z` (flat, case-folded, popularity-ordered; inflated once
  to Caches and memory-mapped by `ENArtistIndex` for byte-scan search). Built
  by `tools/everynoise/` — see its README.
- `NoiseMapView` is a virtualised `UIScrollView` with a spatial grid and
  recycled labels; the site's y axis is flipped once at layout.
- **Sharp edge**: `navigationDestination` content is hosted by the stack, so
  pushed screens don't inherit environment objects injected inside the
  browser — pass `store` / `player` explicitly.
- Bottom bars (scan transport, artist bar) measure themselves and pad by
  `\.miniPlayerHeight`; the maps inset by the larger of the two.
- The artist bar's **+** and the scan's **+** open `ENDiscographyView`
  (Spotify) and only appear with credentials.
- `ENUpdateStore` (opt-in): one Spotify request per genre visit, max 150/day,
  ≥20 s apart, 30-day per-genre cooldown, dropped during any 429 window.
  Harvested artists are drawn immediately, underlined, at positions hashed the
  same way `merge_updates.py` does.

## Library internals

- `LibraryStore` memoizes derived state (active tracks, archived-folder
  closure, per-folder counts/lists, search keys, `addedTracks`, …); caches are
  dropped by `didSet` on `tracks` / `folders`. Search compares pre-folded keys
  (case/diacritic-insensitive); typing is debounced 150 ms. Views bind a
  computed list to a local before `ForEach` (rows receive the whole list as
  their queue).
- Covers are decoded to row size through `TrackArtwork.thumbnail` /
  `FolderArtwork.thumbnail` into a bounded `ImageCache`.
- Folders nest; **albums** (`isAlbum`, square cover copied onto every song,
  `commonArtist` credit-splitting rule drives the artist line and
  Discography row) and **mixtapes** (non-destructive crop + font/colour/tape
  style; childless only) are folder flavours. Delete asks folder-only vs
  folder-and-tracks.
- **Local sync** (`LocalSync.swift`): several roots via security-scoped
  bookmarks, one marked as upload location. Files are copied into
  `Documents/Synced/<root>/` (never played in place). The importer compares
  size/mtime stamps against the manifest using coordinated reads; the exporter
  drains the journal, and reconciliation waits while exports are pending.
  Albums/mixtapes round-trip through `tracks.json` + `cover.jpg` (+ hidden
  `.mixtapedata/` for mixtape style); records are adopted only when they
  changed remotely. Only playable types import.

## Watch app

Phone → watch over WatchConnectivity: the manifest via
`updateApplicationContext`; files via `transferFile` or, when reachable, a
resumable chunked stream (whichever finishes first wins). The watch prunes
what the manifest drops and sends `clearAll`. While the phone plays and the
watch doesn't, the watch's Listen pane is a remote (`RemoteNowPlaying` /
`RemoteCommand`). Phone UI: the Library's Watch view.

## Widget and share extension

The widget reads only `widget-snapshot.json` in the App Group, written by
`WidgetBridge` (songs from the play log, genres/artists from the visit log,
four of each, deduplicated, reload only on change; timeline policy `.never`).
Small and lock-screen sizes have one tap target (the song). The share
extension only stashes URLs; the app drains them with `enqueueLinks`.

## Building

1. Open `OfflineListen.xcodeproj`; Xcode resolves the two packages.
2. Set the Team on every target. The app, widget and share extension need the
   App Group `group.com.offlinelisten.app` (change it in all three
   entitlements and `SharedInbox.appGroup` together). Bundle ids default to
   `com.offlinelisten.app` and children; keep the watch's
   `WKCompanionAppBundleIdentifier` equal to the app's id.
3. iOS: the first yt-dlp download fetches the Python module (tens of MB).
   Mac: run `tools/install-macos.sh`, or the OfflineListen scheme with the My
   Mac destination.

## Unverified or fragile

- Live Activity updates while locked and its buttons on a locked phone.
- `TabBarLongPress` depends on UIKit's tab-bar view tree; on an unrecognised
  layout it falls back to equal-width items (exact for the centre item).
- VP9 → HEVC conversion: not yet built with the Apple SDKs or run on a
  device. Unmeasured: how long a 4K conversion takes on an A15 or M1, its
  battery and heat cost, and whether `hevc_videotoolbox` from the bundled
  FFmpeg 6 opens at 2160p60 on an A15. If a non-YouTube yt-dlp extraction is
  the first Python use of the session and starts while a conversion runs,
  YoutubeDL-iOS's own ffmpeg shim could still be called concurrently. The
  YouTubeKit video route had never matched a stream before the itag
  classification, so it is newly live (403s fall through to yt-dlp as
  before).
- YouTube gating changes frequently: client order, PO tokens and the JS
  solver scripts (`ytdlp/scripts/VERSION`) are the usual places to look.
- Built-in browser: the first build has run on a device, where Spotify
  served it the mobile page; the desktop-mode build has not yet been built
  with the Apple SDKs or run. `BrowserLists.swift` and `SpotifyTrackPage`
  were compiled and exercised on Linux (the page reader against Spotify's
  real phone page, and live for two tracks); the page script and
  `browser-page.js` were run in jsdom, the tracklist + against a row copied
  from the web player; `WebBrowserView.swift` and the `DownloadManager`
  changes have only been read. Unverified: that the desktop web player
  *plays* in a `WKWebView` — on an iPhone especially, where WebKit offers
  `ManagedMediaSource` but not `MediaSource`; whether Spotify keeps you
  signed in across the user-agent change; that the `decidePolicyFor:
  preferences:` cancel-and-reload doesn't fight a sign-in redirect; the
  desktop layout's usability at iPhone width; and whether audio keeps playing
  with the app in the background. If the desktop player won't play on a
  device, Request Mobile Website on spotify.com goes back to the first
  build's behaviour. The Spotify id lookup was tested in jsdom against
  hand-made widget markup taken from third-party reports (lyrics-everywhere
  PR 41, Lumen issue 181) and an embed page shaped as `spotify-url-info`
  reads it; Spotify's real embed page wasn't fetched for this, so its
  `__NEXT_DATA__` shape is unconfirmed — the Log tab's `Spotify page:` lines
  say which step failed. The zoom script was run in jsdom only; WebKit's
  handling of a rewritten viewport is taken from its source, not a device.
  Download Album was run in jsdom against hand-made album-page markup and an
  embed page of the same assumed shape, and the `DownloadManager` side as
  stubbed slices on Linux (the restore at launch only by reading); that the
  header's `action-bar-row` testid exists on a real album page is
  unconfirmed (it falls back to under the title), and the Log tab says
  whether the songs came from the embed page or the rows on screen.
- Shared Download List: not yet built with the Apple SDKs. The store's file
  logic was compiled and exercised on Linux against stubbed Apple APIs; the
  `DownloadManager` hooks, the Download button and the Settings section were
  checked only by reading. Unverified on a device: iCloud's
  `startDownloadingUbiquitousItem` wait from a sandboxed iOS app, and how long a
  status change takes to reach the Mac. A shared 4K video still converts on
  the device, so the app has to stay open for it like any other conversion.
