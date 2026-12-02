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

**Download** — paste a link (YouTube, Vimeo, SoundCloud and anything else
yt-dlp supports, or a Spotify track/album/playlist/artist) or type a search.
Choose audio or video; video asks which resolution, and only a choice
downloads — Cancel or swipe the question away and the download is cancelled.
YouTube serves anything above 1080p only as VP9 or AV1, so 4K is offered on
devices that decode AV1 (A17 Pro / M3 and later — iPhone 15 Pro onward) and the
picker says when a taller version exists that this device can't play.
Playlists and albums land in a folder of their own, and the queue keeps going
in the background and across relaunches.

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
subtitle style, the lock screen player, local folder sync, and the log.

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

## Building

Open `OfflineListen.xcodeproj` in Xcode, set your signing team and App Group,
and run. Details, architecture and implementation notes are in
[README-TECHNICAL.md](README-TECHNICAL.md).
