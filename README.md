# Offline Listen

An iPhone (and Mac) app that downloads the audio or video behind a link, keeps
it on the device, and plays it offline — in the background and from the lock
screen.

> **Personal-use tool.** Downloading from sites like YouTube may conflict with
> their terms of service and with copyright. Only download what you have the
> right to.

## The app

**Search** — the whole [Every Noise at Once](https://everynoise.com) genre map,
bundled and browsable offline. Tap a genre to see its artists laid out by
sound, tap an artist to hear a 30-second sample, and (with Spotify set up) open
their discography to preview or download songs and whole albums. Map, List,
Scan and History modes, plus Find for genres, artists or Spotify.
On iPhone and iPad a **globe** comes before Map: a web browser that opens on
Spotify's web player (house button: Spotify, YouTube, YouTube Music) and keeps
you signed in between launches. Spotify is asked for as a Mac would ask, so it
serves its full desktop web player rather than the mobile page that sends you
to the app; the house menu's **Request Mobile Website** / **Request Desktop
Website** switches the site you're on, and the choice is remembered per site.
Other sites get what Safari would show on the device. On an iPhone a desktop
site is shown at 50% so more of it fits on screen; the house menu's **Zoom
Out** / **Zoom In** change that in steps from 50% to 100%, remembered per site.
The **+** beside the house downloads the page you're on when it's a Spotify
track or a YouTube video (greyed out on any other page; YouTube asks audio or
video), and every row of a Spotify tracklist (playlists, albums and the like)
gets a red **Download Song** button beside its **…** button, which reads
Queued, Downloading… and Downloaded as it goes. On a Spotify album page a red
**Download Album** button sits in the header beside the play button: it finds
every song on YouTube and files them into one album folder in the library,
with the album's cover, as the Map's album download does, and shows how far it
has got (Finding Songs 3/12, Downloading 5/12, Album Downloaded, or Retry 2
Missing when some songs weren't found). Without Spotify credentials in
Settings the album's songs are taken from the page itself.
The sidebar button opens three lists:
**Listened** — anything played there for more than a few seconds, with a
**+** beside each track that downloads it straight away (YouTube's **+** asks
audio or video; videos take the best quality on offer without asking). Spotify's
player doesn't show which track is playing, only its album, so the track is
found in the list on the page you're on or in that album's track list; when
neither names it the track is listed with its **+** greyed out, and the Log tab
says what was tried —
**Added**, with how each of those downloads is going, and the **Shared List**
the Mac's Safari extension keeps, with its own Download Shared List button. Starting the app's player or
a preview pauses the page, and the page starting pauses them. Signing in with
Google (and so to YouTube) may be refused: Google doesn't allow sign-in inside
apps' built-in browsers. Switching a site between desktop and mobile can sign
you out of it.

**Download** — paste a link (YouTube, Vimeo, SoundCloud and anything else
yt-dlp supports, or a Spotify track/album/playlist/artist) or type a search.
A single Spotify track downloads without Spotify credentials (its name and
length are read from the track's public page), and the same page is used when
Spotify's API can't read a track; albums, playlists and artists need
credentials.
Choose audio or video. Every video you start asks which resolution — a pasted
link (several links ask one after another), a search result, Convert to Video,
Find Alternative, a restart — and only a choice downloads: Cancel or swipe the
question away and the download is cancelled. Playlists and albums don't ask;
they use the last resolution you chose.
YouTube serves anything above 1080p only as VP9 or AV1, neither of which an
iPhone 13 Pro or an M1 iPad Pro can play, so 1440p and 4K are offered as
conversions: the picker marks those rows "VP9 → HEVC", and choosing one
downloads the VP9 stream and re-encodes it to HEVC on the device. On iPhone and
iPad the app has to stay open while it converts (it keeps the screen on, and
picks up again if you switch away); on the Mac it needs Homebrew's ffmpeg
(`brew install ffmpeg`). How long a 4K conversion takes on these devices hasn't
been measured yet.
Playlists and albums land in a folder of their own, and the queue keeps going
in the background and across relaunches.
**Download Shared List** (above the queue, once Settings has a Shared Download
List folder) reads the newest copy of the list the Safari extension keeps and
queues everything on it that isn't downloaded or already queued. Videos from
the list take the best quality on offer without asking, 1440p/4K conversions
included. As each item is queued, starts, finishes, fails or is cancelled, the
app writes that to a status file beside the list, and the extension shows it.

**Library** — your downloads, as Folders (a list, or a grid of album covers),
Random (fifty songs, dealt fresh each visit) and All, with search. A separate
video library shows each film at the point you stopped. Folders can become
**albums** (a shared cover, Spotify-sourced running order) or **mixtapes** (a
cover banner and a font of your choosing). Touch and hold a track for edit,
copy, convert, find a better copy, send to Watch and more.
Long-press the Library icon to switch to the **Watch** view: what's been sent
to your Apple Watch.

**Recent** — Pinned tracks, everything you've played, everything you've
**Added** (newest download first), and the songs you've Ignored longest.

**Player** — tap the mini player to open it; swipe down to return to where the
track was started. Scrub anywhere, skip by track or by 15/30 seconds, and tap
the artwork to pin, copy to a mixtape or trim. Videos go full screen and show
captions where available.

**Settings** — AI tidying of titles (Anthropic API key), Spotify credentials,
subtitle style, the lock screen player, local folder sync, the Shared Download
List folder, and the log.

## Also

- **Lock screen player** — extra controls and track names under iOS's own
  Now Playing panel (iOS 17+).
- **Apple Watch app** — listen offline on the watch, or use it as a remote.
- **Home screen widget** — the genres or artists you last browsed beside the
  songs you last played.
- **Share extension** — send a link from any app straight into the download
  queue.
- **Local sync** — mirror part of the library with a folder in Files or a
  cloud drive, albums and mixtapes included.
- **Mac app** — the same app, with yt-dlp built in.
- **Safari extension** (Mac, [offline-listen-extension/](offline-listen-extension/README.md))
  — keeps a history of what you play on the Spotify web player and YouTube,
  with a **+** beside each to put it on the **Shared Download List** (YouTube
  asks audio or video). Click a title to take the current tab back to its
  page, or ⌘-click it to open the page in a new tab. The list is a file in a cloud folder you choose; the
  app downloads it with Download Shared List and reports back, so the
  extension can show what has and hasn't come down.

## Building

Open `OfflineListen.xcodeproj` in Xcode, set your signing team and App Group,
and run. The Safari extension is a separate project,
`offline-listen-extension/OfflineListenSafari.xcodeproj`. Details, architecture and implementation notes are in
[README-TECHNICAL.md](README-TECHNICAL.md).
