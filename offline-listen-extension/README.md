# Offline Listen for Safari

A Safari extension for the Mac that keeps a history of what you play on the
Spotify web player (open.spotify.com) and YouTube (www, m. and music.), and
lets you put any of it on Offline Listen's **Shared Download List** with a
**+**. The list is a file in a cloud folder you choose; the Offline Listen app
on your iPhone reads it with **Download Shared List** and writes back what it
downloaded, which the extension then shows.

> **Personal-use tool**, like the app: only download what you have the right
> to.

## Using it

1. **Build and run** `OfflineListenSafari.xcodeproj` (see below). A small window
   opens.
2. **Turn the extension on**: *Open Safari Extension Settings…*, tick
   **Offline Listen**, and allow it on open.spotify.com and youtube.com when
   Safari asks (or set it to *Allow* in Safari ▸ Settings ▸ Websites).
3. **Choose where the list is saved**: a folder in **iCloud Drive**, or in a
   cloud drive that lives in `~/Library/CloudStorage` (Dropbox, Google Drive,
   OneDrive, Box…). Those are the only places the extension can write — see
   *Why only cloud folders* below.
4. **On the iPhone**, in Offline Listen: Settings ▸ **Shared Download List** ▸
   choose the same folder.

Then:

- Play something. After about five seconds of playback it appears in the
  extension's popup (the toolbar button), under **Listened**, newest first.
- **+** beside a Spotify track adds it to the list (as audio — Spotify has no
  video). **+** beside a YouTube video opens a little chooser: the note for
  audio, the film for video. Both can be on the list at once.
- A track's title (under either tab) goes back to its page: a click takes the
  current tab there and closes the popup; a ⌘-click, or a middle click, opens
  it in a new tab behind the current one (⌘⇧-click brings it to the front) and
  leaves the popup open. Neither needs the `tabs` permission, which only
  guards reading a tab's address.
- The **Shared List** tab shows everything on the list with what Offline
  Listen has done with it: *On the list* (not picked up yet), *Queued*,
  *Downloading*, *Downloaded*, *Failed* (with the reason) or *Cancelled*. The
  same badges show beside each track under **Listened**. **×** takes an item
  off the list; anything already downloaded stays in the app.
- In the app, **Download Shared List** (Download tab) queues everything not
  yet downloaded. Videos take the best quality on offer without asking —
  including YouTube's 1440p/4K, which the app converts from VP9 to HEVC on the
  device, so the app has to stay open while that runs.

While it's open, the popup re-reads the history and the folder every 15
seconds. A status
change on the phone reaches the Mac as fast as the cloud drive syncs — usually
seconds for iCloud Drive, sometimes longer.

## What it can and can't see

- **Spotify**: the track in the now-playing bar, read from the page. Spotify's
  markup isn't documented and changes. Since late 2026 the now-playing widget
  links only to the album and the artists, not the track, so the script finds
  the track's link in this order: a `/track/<id>` or `spotify:track:<id>` link
  in the widget (older versions had one); the matching row of a tracklist on
  the page (an album, a playlist, the queue); the album's (or playlist's)
  embed page on open.spotify.com, which lists each track's title, length and
  id. The title and artist come from the widget or the browser's Media
  Session. It also reports the playback bar's length ("2:43"), which only the
  iOS app's built-in browser uses. If it can find the title but not the link,
  the track still appears, with the **+** greyed out and a note saying the
  link couldn't be found, and a line beginning `[Offline Listen]` in the
  page's console (Develop › the tab › Console) says what was tried. When a
  link turns up later, it replaces that entry. Podcasts and audiobooks aren't
  recorded.
- **YouTube**: the video on a watch, Shorts or live page, and the song on
  YouTube Music. Ads aren't recorded. Links are stored as
  `https://www.youtube.com/watch?v=<id>`, whatever page they were played on.
- Nothing is recorded from private windows unless you allow the extension
  there, and the history stays in Safari's storage for the extension (up to
  300 entries; **Clear History** empties it).

## The files

Both live in the folder you chose:

| File | Written by | Holds |
|---|---|---|
| `offline-listen-shared-list.json` | this extension | The list: `{ format, version, updatedAt, items: [{ id, url, mode, source, title, artist, addedAt }] }`. `mode` is `audio` or `video`. |
| `offline-listen-shared-status.json` | the Offline Listen app | `{ format, version, updatedAt, items: { <id>: { state, updatedAt, message?, title?, artist?, downloadedAt? } } }`. `state` is `queued`, `downloading`, `downloaded`, `failed` or `cancelled`. |

Each file has exactly one writer. A single file written by both the Mac and the
phone would be edited on two machines with a sync service in between, and
cloud drives settle that by keeping one side's version (iCloud) or both as a
"conflicted copy" (Dropbox) — an addition or a confirmation could be lost.

## Why only cloud folders

The extension's native half (the app extension Safari runs) is sandboxed and
has no window to show a folder picker. A sandboxed app normally keeps access
to a chosen folder with a security-scoped bookmark, but an app-scoped bookmark
only resolves in the process that made it, so the bookmark the app makes when
you choose the folder is no use to the extension. Instead, the app stores the
folder's path in an App Group the two share, and the extension's entitlements
carry a sandbox exception for `~/Library/Mobile Documents/` (iCloud Drive) and
`~/Library/CloudStorage/` (other cloud drives). That's fine for a build you
sign yourself; the Mac App Store would likely refuse the exception.

macOS may ask the first time the extension writes there ("would like to access
files in your iCloud Drive" or in a cloud provider's folder). If the popup says
macOS didn't let it use the folder, check System Settings ▸ Privacy & Security
▸ Files and Folders.

## Building

1. Open `OfflineListenSafari.xcodeproj` in Xcode 15 or later (macOS 13+).
2. Both targets are set to the same team as the main Offline Listen project.
   If you build under another team, change it on **both** targets — the App
   Group (`$(TeamIdentifierPrefix)com.offlinelisten.safari`) is derived from
   it, and the folder setting only reaches the extension through that group.
3. Run the **Offline Listen for Safari** scheme. Safari picks the extension up
   from the built app; keep the app somewhere it stays (Xcode's build folder is
   fine while developing).

A build signed with a development certificate loads in Safari as is. An
unsigned build ("Sign to Run Locally") needs Safari ▸ Settings ▸ Advanced ▸
*Show features for web developers*, then Develop ▸ *Allow Unsigned
Extensions*, which Safari forgets every time it quits.

### Layout

```
OfflineListenSafari.xcodeproj
App/                          the containing app (SwiftUI): turn on, choose folder
  SharedFolderSettings.swift  the folder path in the App Group (also in the extension)
Extension/
  SafariWebExtensionHandler.swift   native messaging: read / add / remove / openApp
  SharedListFile.swift              the two files' formats, coordinated reads and writes
  Resources/                        the web extension
    manifest.json
    background.js                   listening history (storage.local), native bridge
    content-spotify.js              now-playing detection on open.spotify.com
    content-youtube.js              now-playing detection on YouTube / YouTube Music
                                    (both also run in the iOS app's built-in browser)
    popup.html, popup.css, popup.js the toolbar popup
    images/                         icons (generated from the app's icon)
```

The two content scripts are also bundled into the Offline Listen iOS app,
whose Search tab has a built-in browser with the same lists. There they run
with a stand-in for `browser.runtime.sendMessage`, the only extension API they
use; keep it that way, or give the stand-in in
`OfflineListen/WebBrowserView.swift` whatever else they come to need.

The project file is written by hand, like the main one. Adding a source file
means its `PBXFileReference`, a `PBXBuildFile` per target that compiles it,
the group's `children`, and the target's Sources (or Resources) phase.

## Not verified

None of this has been built or run on a Mac yet — it was written in an
environment without Xcode. What was checked there: the scripts parse; the
content scripts, run against hand-made copies of the YouTube, YouTube Music
and Spotify now-playing markup in jsdom, record after five seconds of play and
not during ads, while paused or for shorter plays; the popup and background
script, run together with a stand-in for the native handler, add, show
statuses and remove as described above, and the title links call
`tabs.update` / `tabs.create` as described (against a stand-in `tabs` API —
whether Safari honours `tabs.update` on any page without a host permission
is unverified); `SharedListFile.swift` and
`SharedFolderSettings.swift` compile and round-trip the files with the app's
`SharedDownloadList.swift` under Swift on Linux (with the Apple-only calls
stubbed). The handler, the app's window and the Xcode project have only been
read. The parts most likely to need adjusting:

- **Spotify's markup**: the now-playing selectors were written without a
  logged-in web player to test against, from third-party reports of the late
  2026 markup, and the embed page's track list as other projects read it. If
  tracks show up with the **+** greyed out, the `[Offline Listen]` console
  line says which lookup failed; the track-link lookup in `content-spotify.js`
  is the place to look.
- **The sandbox exception and macOS privacy prompts** for iCloud Drive and
  `~/Library/CloudStorage`.
- `$(TeamIdentifierPrefix)` being expanded in the Info.plists (it is in the
  entitlements). If it isn't, the app says the build has no App Group.
