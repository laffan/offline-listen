import Foundation
import AVFoundation

#if canImport(YouTubeKit)
import YouTubeKit
#endif

/// Native-Swift extractor backed by b5i/YouTubeKit (no Python, no on-device
/// engine download). Resolves the audio-only stream URL via YouTube's internal
/// API and downloads it with the shared chunked downloader.
final class YouTubeKitExtractor: MediaExtractor {
    /// YouTubeKit only speaks to YouTube, so it can handle a URL exactly when we
    /// can pull a video id out of it. Non-YouTube links (Vimeo, SoundCloud, …)
    /// return false so the composite goes straight to the yt-dlp fallback.
    func canHandle(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased()
        let isYouTubeHost = host == "youtu.be"
            || host.hasSuffix("youtube.com")
            || host.hasSuffix("youtube-nocookie.com")
        return isYouTubeHost && Self.videoID(from: url) != nil
    }

    /// Rested after a run of resolves that came back with formats but **no
    /// stream URL on any of them** — YouTube declining to serve this client,
    /// which is a property of the session rather than of the video. The
    /// resolve costs a second and a half and cannot succeed while that holds,
    /// so an album's worth of them is a minute of pure waiting. See
    /// `ExtractionMemory`.
    func skipReason(for _: URL) -> String? {
        ExtractionMemory.shared.nativeSkipReason()
    }

    /// Which stream a (re-)resolution should pick — mirrors the three selection
    /// rules in `extractMedia` so a mid-download refresh re-picks consistently.
    private enum StreamKind {
        case video          // tallest device-playable H.264/HEVC mp4
        case convertedVideo // tallest SDR VP9 webm, converted to HEVC after download
        case audioOnly      // best audio-only (m4a preferred)
        case conversionAudio // audio for a conversion: m4a, else webm/opus
        case muxedSmallest  // smallest muxed mp4 (audio-extraction fallback)
    }

    private static func userAgentRequest(_ u: URL) -> URLRequest {
        var r = URLRequest(url: u)
        r.setValue(
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent"
        )
        return r
    }

    #if canImport(YouTubeKit)
    // MARK: What each format is

    /// YouTube's `itag`s for H.264 video — adaptive (144p–4320p, 60 fps rungs
    /// included) and the legacy muxed mp4s. Each itag names one codec and one
    /// rung of the ladder, and has for years (yt-dlp's `_formats` table).
    private static let h264Itags: Set<Int> = [133, 134, 135, 136, 137, 138, 160, 212, 264, 266, 298, 299,
                                              18, 22, 59, 78]
    /// AV1 (`av01`), every rung.
    private static let av1Itags: Set<Int> = Set(394...402).union([571]).union(Set(694...702))
    /// VP9 profile 2 — 10-bit HDR.
    private static let vp9HDRItags: Set<Int> = Set(330...337)
    /// The muxed (video + audio) ones among them.
    private static let muxedItags: Set<Int> = [17, 18, 22, 36, 43, 59, 78]

    private static func itag(of url: URL?) -> Int? {
        guard let url, let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        return components.queryItems?.first(where: { $0.name == "itag" })?.value.flatMap { Int($0) }
    }

    /// A video format's codecs string, as near as can be told.
    ///
    /// YouTubeKit (at the revision pinned here) keeps only the part of
    /// YouTube's `mimeType` before the `;`, and of the codecs only a value
    /// with no dot in it: "vp9" survives, but "avc1.640028" and
    /// "av01.0.08M.08" both arrive as a bare `video/mp4` — so the
    /// mime-type check alone took every stream as unplayable, and every video
    /// download went on to yt-dlp. The stream URL's `itag` settles it.
    static func codecs(of format: VideoDownloadFormat) -> String? {
        if let mime = format.mimeType, let range = mime.range(of: "codecs=") {
            return mime[range.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
        }
        if let codec = format.codec, !codec.isEmpty { return codec }
        guard let itag = itag(of: format.url) else { return nil }
        if h264Itags.contains(itag) { return "avc1" }
        if av1Itags.contains(itag) { return "av01" }
        if vp9HDRItags.contains(itag) { return "vp09.02" }
        return nil
    }

    private static func isMP4(_ format: VideoDownloadFormat) -> Bool {
        (format.mimeType ?? "").contains("mp4")
    }

    private static func isMuxed(_ format: VideoDownloadFormat) -> Bool {
        if let mime = format.mimeType, mime.contains(",") { return true }
        return itag(of: format.url).map(muxedItags.contains) ?? false
    }

    // MARK: Choosing

    /// The stream-selection rules, defined once and used by both the initial
    /// pick in `extractMedia` and the mid-download refresher, so the two
    /// can't drift apart. Audio is restricted to mp4/m4a — AVFoundation
    /// can't decode the webm/opus streams YouTube also offers, so a webm pick
    /// would download completely and then fail verification; videos with no
    /// m4a audio route to the muxed-mp4 + extraction fallback instead.
    private static func playableVideos(_ videoFormats: [VideoDownloadFormat]) -> [VideoDownloadFormat] {
        videoFormats.filter {
            $0.url != nil && isMP4($0) && PlayableVideoCodec.isPlayable(codec: codecs(of: $0))
        }
    }

    /// The SDR VP9 renditions taller than anything that plays as served, up
    /// to what `VideoConverter` takes — YouTube's 1440p and 4K, offered as
    /// conversions.
    private static func convertibleVideos(_ videoFormats: [VideoDownloadFormat]) -> [VideoDownloadFormat] {
        let tallestPlayable = playableVideos(videoFormats).compactMap(\.height).max() ?? 0
        return videoFormats.filter {
            guard $0.url != nil, ($0.mimeType ?? "").contains("webm"),
                  VideoConverter.converts(codec: codecs(of: $0)),
                  let height = $0.height else { return false }
            return height > tallestPlayable && height <= VideoConverter.maxHeight
        }
    }

    /// Takes a height cap rather than a `VideoQuality` because the cap may
    /// have come from the user picking off this very list (see
    /// `VideoQualityChooser`), which needn't land on one of the tiers.
    private static func pickBestVideo(_ videoFormats: [VideoDownloadFormat],
                                      maxHeight: Int?) -> VideoDownloadFormat? {
        VideoQuality.pick(from: playableVideos(videoFormats), maxHeight: maxHeight,
                          height: { $0.height ?? 0 })
    }

    /// The tallest conversion within the cap — never one above it, unlike
    /// `pickBestVideo`'s fallback to the lowest on offer: a conversion is only
    /// worth its cost when it's what was asked for.
    private static func pickConvertible(_ videoFormats: [VideoDownloadFormat],
                                        maxHeight: Int?) -> VideoDownloadFormat? {
        convertibleVideos(videoFormats)
            .filter { ($0.height ?? 0) <= (maxHeight ?? .max) }
            .max(by: { ($0.height ?? 0, $0.averageBitrate ?? 0) < ($1.height ?? 0, $1.averageBitrate ?? 0) })
    }

    private static func pickBestAudio(_ audioFormats: [AudioOnlyFormat]) -> AudioOnlyFormat? {
        audioFormats
            .filter { $0.url != nil && ($0.mimeType ?? "").contains("mp4") }
            .max(by: { ($0.averageBitrate ?? 0) < ($1.averageBitrate ?? 0) })
    }

    /// Audio for a conversion: the m4a, copied as it is, or — where a video
    /// has none — the best webm/Opus, which the conversion re-encodes to AAC.
    private static func pickConversionAudio(_ audioFormats: [AudioOnlyFormat]) -> (format: AudioOnlyFormat, isAAC: Bool)? {
        if let m4a = pickBestAudio(audioFormats) { return (m4a, true) }
        let webm = audioFormats
            .filter { $0.url != nil && ($0.mimeType ?? "").contains("webm") }
            .max(by: { ($0.averageBitrate ?? 0) < ($1.averageBitrate ?? 0) })
        return webm.map { ($0, false) }
    }

    private static func pickSmallestMuxed(_ videoFormats: [VideoDownloadFormat]) -> VideoDownloadFormat? {
        videoFormats
            .filter { $0.url != nil && ($0.mimeType ?? "").contains("mp4") }
            .min(by: { ($0.height ?? .max) < ($1.height ?? .max) })
    }

    /// Re-resolves the video and returns a fresh request for the same stream.
    /// Handed to `AudioStreamDownloader` as its refresher, so a stream URL that
    /// expires or gets rejected (403) mid-download is replaced and the download
    /// resumes from its current offset instead of failing.
    ///
    /// Resuming mid-file requires the *same rendition*, not just the same
    /// selection rule — appending bytes from a different-quality stream would
    /// corrupt the file. So when `matchingLength` (the original format's
    /// contentLength) is known, only an exact byte-size match qualifies and a
    /// miss returns nil (a clean "couldn't re-resolve" failure); the selection
    /// rule is used only when the original size was never known, and the
    /// downloader's Content-Range consistency check backstops that case.
    private func freshMediaRequest(videoID: String,
                                   kind: StreamKind,
                                   maxHeight: Int?,
                                   matchingLength: Int?,
                                   category: String) async throws -> URLRequest? {
        appLog("Re-resolving \(videoID) via YouTubeKit for a fresh stream URL…", category: category)
        let response = try await VideoInfosWithDownloadFormatsResponse.sendThrowingRequest(
            youtubeModel: YouTubeModel(),
            data: [.query: videoID],
            useCookies: nil
        )
        let videoFormats = (response.downloadFormats + response.defaultFormats)
            .compactMap { $0 as? VideoDownloadFormat }
        let audioFormats = response.downloadFormats.compactMap { $0 as? AudioOnlyFormat }

        if let matchingLength {
            let exact: URL?
            switch kind {
            case .video, .convertedVideo, .muxedSmallest:
                exact = videoFormats.first { $0.url != nil && $0.contentLength == matchingLength }?.url
            case .audioOnly, .conversionAudio:
                exact = audioFormats.first { $0.url != nil && $0.contentLength == matchingLength }?.url
            }
            guard let exact else {
                appLog("Fresh resolve no longer offers the original rendition (\(matchingLength) bytes) — not resuming into a different one.",
                       level: .warning, category: category)
                return nil
            }
            return Self.userAgentRequest(exact)
        }

        let streamURL: URL?
        switch kind {
        case .video: streamURL = Self.pickBestVideo(videoFormats, maxHeight: maxHeight)?.url
        case .convertedVideo: streamURL = Self.pickConvertible(videoFormats, maxHeight: maxHeight)?.url
        case .muxedSmallest: streamURL = Self.pickSmallestMuxed(videoFormats)?.url
        case .audioOnly: streamURL = Self.pickBestAudio(audioFormats)?.url
        case .conversionAudio: streamURL = Self.pickConversionAudio(audioFormats)?.format.url
        }
        return streamURL.map(Self.userAgentRequest)
    }
    #endif

    func extractMedia(from url: URL,
                      mode: DownloadMode,
                      quality: VideoQuality,
                      onDownloadStart: @escaping () -> Void,
                      onProgress: @escaping (Double) -> Void) async throws -> ExtractedMedia {
        let category = "YouTubeKit"
        #if canImport(YouTubeKit)
        guard let videoID = Self.videoID(from: url) else {
            throw ExtractorError.invalidURL
        }
        appLog("Resolving \(videoID) via YouTubeKit…", category: category)

        // The resolve call is opaque (network + on-device player-JS decoding);
        // a heartbeat keeps a stall visible in the log instead of silent.
        let model = YouTubeModel()
        let response = try await withHeartbeat("Still resolving \(videoID) via YouTubeKit",
                                               category: category) {
            try await VideoInfosWithDownloadFormatsResponse.sendThrowingRequest(
                youtubeModel: model,
                data: [.query: videoID],
                useCookies: nil
            )
        }

        let title = response.videoInfos.title ?? url.absoluteString

        let videoFormats = (response.downloadFormats + response.defaultFormats)
            .compactMap { $0 as? VideoDownloadFormat }
        let audioFormats = response.downloadFormats.compactMap { $0 as? AudioOnlyFormat }

        // Log every discovered format so we can see what's available.
        appLog("Info: \"\(title)\" · \(videoFormats.count) video, \(audioFormats.count) audio", level: .success, category: category)
        for v in videoFormats {
            appLog("· video \(v.quality ?? "?") \(v.mimeType ?? "?") \(Self.codecs(of: v) ?? "codec?") itag=\(Self.itag(of: v.url).map(String.init) ?? "?") len=\(v.contentLength.map(String.init) ?? "?") url=\(v.url != nil)", level: .debug, category: category)
        }
        for a in audioFormats.prefix(20) {
            appLog("· audio \(a.mimeType ?? "?") \(Int(a.averageBitrate ?? 0) / 1000)kbps len=\(a.contentLength.map(String.init) ?? "?") url=\(a.url != nil)", level: .debug, category: category)
        }

        // A resolve that lists formats but carries a URL on none of them is
        // the one failure worth remembering: it says YouTube isn't handing
        // this client playable links *at all*, which will be just as true for
        // the next track in the queue. Every other outcome — a video with only
        // webm audio, an undecodable codec — still comes back with URLs and is
        // genuinely per-video, so it must not rest the extractor.
        let anyStreamURL = videoFormats.contains { $0.url != nil } || audioFormats.contains { $0.url != nil }
        ExtractionMemory.shared.recordNativeResolve(hadStreamURLs: anyStreamURL)
        if !anyStreamURL {
            appLog("No format carries a stream URL — YouTube didn't serve this client any playable links.",
                   level: .warning, category: category)
        }

        // Best decodable audio-only stream (mp4/m4a only — a webm/opus pick
        // would download fully and then fail verification) — used for audio
        // mode and as the merge track when a video stream is video-only.
        let bestAudio = Self.pickBestAudio(audioFormats)

        let mediaURL: URL
        let ext: String
        let expectedSize: Int?
        let chosenKind: StreamKind
        var mergeAudioRequest: URLRequest?
        var extractAudioAfterDownload = false
        /// The height the download settled on, so a mid-download re-resolve
        /// selects by the same rule rather than drifting to a taller stream.
        var videoCap: Int?
        /// Set when the pick is a VP9 rendition to convert after downloading.
        var conversion: (audio: AudioOnlyFormat, audioIsAAC: Bool, height: Int,
                         fps: Double?, kbps: Double?)?

        if mode == .video {
            // Best MP4 with video AVFoundation can decode, honouring the
            // quality preference — or, when the job asked to choose, the
            // resolution picked off this list once it was known (a video-only
            // rendition is downloaded with the best audio and merged, which is
            // what makes the taller ones offerable at all). AV1/VP9 streams
            // play as a blank QuickTime placeholder here, so only H.264/HEVC
            // is taken as served; above that, when the job asked to choose
            // and a converter is there, the SDR VP9 renditions are offered as
            // conversions to HEVC (`VideoConverter`).
            let playable = Self.playableVideos(videoFormats)
            let convertible = await VideoConverter.offered(for: quality) ? Self.convertibleVideos(videoFormats) : []
            func rendition(_ format: VideoDownloadFormat, converts: Bool = false) -> VideoRendition {
                VideoRendition(id: format.url?.absoluteString ?? UUID().uuidString,
                               height: format.height ?? 0,
                               codec: PlayableVideoCodec.name(for: Self.codecs(of: format)),
                               needsMerge: !Self.isMuxed(format),
                               bytes: format.contentLength,
                               converts: converts)
            }
            // A list with one height or none is what a stripped-down response
            // looks like (adaptive streams without URLs, a lone 360p muxed
            // stream). Asking from it would offer one row where yt-dlp, next
            // in line, reads the whole ladder — so unless this download has
            // already been answered, leave the question to it.
            let offeredHeights = Set((playable + convertible).compactMap(\.height))
            if quality == .ask, offeredHeights.count < 2, await VideoQualityScope.current?.recall() == nil {
                appLog("YouTubeKit lists \(offeredHeights.count == 0 ? "no quality" : "one quality") this device can play — leaving the choice to yt-dlp, which reads the full list.",
                       level: .warning, category: category)
                throw ExtractorError.noVideoFormat
            }
            // Throws `CancellationError` when the question is closed without
            // a choice — which the composite passes up without falling back.
            videoCap = try await VideoQualityChooser.shared.cap(
                for: quality, url: url, title: title,
                renditions: playable.map { rendition($0) } + convertible.map { rendition($0, converts: true) },
                withheld: videoFormats
                    .filter { format in
                        !PlayableVideoCodec.isPlayable(codec: Self.codecs(of: format))
                            && !convertible.contains { $0.url == format.url }
                    }
                    .map { rendition($0) })
            let native = Self.pickBestVideo(videoFormats, maxHeight: videoCap)
            // A conversion only when one was on offer and the choice reaches
            // above everything that plays as served.
            let vp9 = convertible.isEmpty ? nil : Self.pickConvertible(videoFormats, maxHeight: videoCap)
                .flatMap { (vp9: VideoDownloadFormat) -> VideoDownloadFormat? in
                    (vp9.height ?? 0) > (native?.height ?? 0) ? vp9 : nil
                }
            let conversionAudio = Self.pickConversionAudio(audioFormats)
            if let vp9, let vp9URL = vp9.url, let conversionAudio, conversionAudio.format.url != nil {
                mediaURL = vp9URL
                ext = "webm"
                expectedSize = vp9.contentLength
                chosenKind = .convertedVideo
                conversion = (conversionAudio.format, conversionAudio.isAAC, vp9.height ?? 0,
                              vp9.fps.map { Double($0) }, vp9.averageBitrate.map { Double($0) / 1000 })
                let sizeHint = vp9.contentLength.map { " · ~\($0 / 1024 / 1024) MB" } ?? " · size unknown"
                appLog("Selected VP9 video (\(vp9.quality ?? "?"))\(sizeHint) + \(conversionAudio.isAAC ? "m4a" : "Opus") audio — converting to HEVC after the download",
                       category: category)
            } else {
                if vp9 != nil {
                    appLog("The VP9 rendition has no audio stream to go with it — taking the tallest that plays as served instead.",
                           level: .warning, category: category)
                }
                guard let video = native, let videoURL = video.url else {
                    let offered = Set(videoFormats.filter { $0.url != nil }.map {
                        "\($0.mimeType ?? "?") \(Self.codecs(of: $0) ?? "?")"
                    }).sorted().joined(separator: " | ")
                    appLog("No device-playable video stream (need H.264/HEVC) — offered: \(offered.isEmpty ? "none" : offered)",
                           level: .error, category: category)
                    throw ExtractorError.unplayableVideoCodec(offered.isEmpty ? "none" : offered)
                }
                mediaURL = videoURL
                ext = "mp4"
                expectedSize = video.contentLength
                chosenKind = .video
                mergeAudioRequest = bestAudio?.url.map(Self.userAgentRequest)
                let sizeHint = video.contentLength.map { " · ~\($0 / 1024 / 1024) MB" } ?? " · size unknown"
                appLog("Selected video (\(video.quality ?? "?")) \(video.mimeType ?? "?") \(Self.codecs(of: video) ?? "")\(sizeHint)\(bestAudio == nil ? " · no audio-only stream found to merge" : "")", category: category)
            }
        } else if let chosen = bestAudio, let chosenURL = chosen.url {
            mediaURL = chosenURL
            ext = "m4a"
            expectedSize = chosen.contentLength
            chosenKind = .audioOnly
            let sizeHint = chosen.contentLength.map { " · ~\($0 / 1024 / 1024) MB" } ?? " · size unknown"
            appLog("Selected audio · \(ext) · \(Int(chosen.averageBitrate ?? 0) / 1000) kbps\(sizeHint)", category: category)
        } else {
            // No decodable dedicated audio stream (none at all, or webm/opus
            // only): grab the smallest muxed MP4 and extract its audio.
            guard let video = Self.pickSmallestMuxed(videoFormats), let videoURL = video.url else {
                throw ExtractorError.noAudioFormat
            }
            mediaURL = videoURL
            ext = "mp4"
            expectedSize = video.contentLength
            chosenKind = .muxedSmallest
            extractAudioAfterDownload = true
            appLog("No audio-only stream — falling back to muxed video (\(video.quality ?? "?")) + audio extraction",
                   level: .warning, category: category)
        }

        let request = Self.userAgentRequest(mediaURL)

        var dest = AppPaths.work.appendingPathComponent("\(UUID().uuidString).\(ext)")
        appLog("Downloading \(mode == .video ? "video" : (extractAudioAfterDownload ? "video" : "audio")) stream in chunks…", category: category)
        onDownloadStart()

        try await AudioStreamDownloader.download(
            baseRequest: request,
            expectedSize: expectedSize,
            to: dest,
            category: category,
            refresh: { [self] in
                try await freshMediaRequest(videoID: videoID, kind: chosenKind, maxHeight: videoCap,
                                            matchingLength: expectedSize, category: category)
            },
            onProgress: onProgress
        )

        if let conversion, let audioURL = conversion.audio.url {
            let audioDest = AppPaths.work.appendingPathComponent(
                "\(UUID().uuidString).\(conversion.audioIsAAC ? "m4a" : "webm")")
            let audioLength = conversion.audio.contentLength
            appLog("Downloading the audio to go with it…", category: category)
            do {
                try await AudioStreamDownloader.download(
                    baseRequest: Self.userAgentRequest(audioURL),
                    expectedSize: audioLength,
                    to: audioDest,
                    category: category,
                    refresh: { [self] in
                        try await freshMediaRequest(videoID: videoID, kind: .conversionAudio, maxHeight: nil,
                                                    matchingLength: audioLength, category: category)
                    },
                    onProgress: { _ in }
                )
            } catch {
                try? FileManager.default.removeItem(at: dest)
                try? FileManager.default.removeItem(at: audioDest)
                throw error
            }
            let seconds = (conversion.audio.contentDuration ?? videoFormats.compactMap(\.contentDuration).first)
                .map { Double($0) / 1000 }
            dest = try await VideoConverter.convertToHEVC(
                video: dest, audio: audioDest, audioIsAAC: conversion.audioIsAAC,
                height: conversion.height, fps: conversion.fps, sourceKbps: conversion.kbps,
                duration: seconds, category: category, onProgress: onProgress)
        } else if mode == .video {
            let mergeAudioLength = bestAudio?.contentLength
            dest = try await VideoMerger.ensureAudio(
                videoFile: dest, audioRequest: mergeAudioRequest,
                audioRefresh: { [self] in
                    try await freshMediaRequest(videoID: videoID, kind: .audioOnly, maxHeight: nil,
                                                matchingLength: mergeAudioLength, category: category)
                },
                category: category)
        } else if extractAudioAfterDownload {
            dest = try await VideoAudioExtractor.extractAudio(fromVideo: dest, category: category)
        }

        // A file that saved but can't be decoded (truncated or token-poisoned
        // stream) must fail here, so the composite falls back to yt-dlp instead
        // of a broken track landing in the library.
        let duration = try await MediaVerifier.verify(dest, isVideo: mode == .video, category: category)
        let size = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? Int) ?? nil
        appLog("Download finished: \(dest.lastPathComponent)\(size.map { " (\($0 / 1024) KB)" } ?? "")",
               level: .success, category: category)

        return ExtractedMedia(fileURL: dest, title: title, duration: duration, isVideo: mode == .video)
        #else
        throw ExtractorError.packageUnavailable
        #endif
    }

    /// Extracts the 11-character video id from common YouTube URL shapes.
    static func videoID(from url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let host = (components.host ?? "").lowercased()

        if host.contains("youtu.be") {
            return components.path.split(separator: "/").first.map(String.init)
        }
        if let v = components.queryItems?.first(where: { $0.name == "v" })?.value, !v.isEmpty {
            return v
        }
        // /shorts/<id>, /embed/<id>, /live/<id>
        let parts = components.path.split(separator: "/").map(String.init)
        if let idx = parts.firstIndex(where: { ["shorts", "embed", "live", "v"].contains($0) }),
           idx + 1 < parts.count {
            return parts[idx + 1]
        }
        return nil
    }
}
