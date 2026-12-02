import Foundation
import AVFoundation
#if os(iOS)
import UIKit
#endif
#if os(iOS) && canImport(FFmpegSupport)
import FFmpegSupport
#endif

/// Combines a video stream with an audio stream into a single playable MP4 using
/// AVFoundation (no FFmpeg). YouTube increasingly serves video-only and
/// audio-only DASH streams separately, so for video downloads we fetch the best
/// of each and mux them here.
enum VideoMerger {
    /// Ensures `videoFile` has an audio track. If it already does (a progressive
    /// muxed download), it's returned unchanged. Otherwise the audio described by
    /// `audioRequest` is downloaded and muxed in. `audioRefresh`, when provided,
    /// lets the chunked download replace an expired/rejected audio URL and
    /// resume, the same way the main stream download does.
    static func ensureAudio(videoFile: URL,
                            audioRequest: URLRequest?,
                            audioRefresh: AudioStreamDownloader.RequestRefresher? = nil,
                            category: String) async throws -> URL {
        appLog("Checking downloaded video for an embedded audio track…", level: .debug, category: category)
        let videoAsset = AVURLAsset(url: videoFile)
        let existingAudio = (try? await withHeartbeat("Still inspecting video tracks", category: category) {
            try await videoAsset.loadTracks(withMediaType: .audio)
        }) ?? []
        if !existingAudio.isEmpty {
            appLog("Video already contains audio — no merge needed.", level: .debug, category: category)
            return videoFile
        }

        guard let audioRequest else {
            throw ExtractorError.downloadFailed("Video stream has no audio and no separate audio stream was found to merge.")
        }

        appLog("Video stream is video-only — downloading audio to merge…", category: category)
        let audioDest = AppPaths.work.appendingPathComponent("\(UUID().uuidString).m4a")
        try await AudioStreamDownloader.download(
            baseRequest: audioRequest,
            expectedSize: nil,
            to: audioDest,
            category: category,
            refresh: audioRefresh,
            onProgress: { _ in }
        )

        return try await merge(video: videoFile, audio: audioDest, category: category)
    }

    /// Muxes a video file and an audio file into one MP4 (passthrough — no
    /// re-encode). Also used by `HLSDownloader`, whose video variants often
    /// carry no sound of their own and whose audio arrives as its own rendition.
    static func merge(video: URL, audio: URL, category: String) async throws -> URL {
        appLog("Building merge composition…", level: .debug, category: category)
        let composition = AVMutableComposition()
        let videoAsset = AVURLAsset(url: video)
        let audioAsset = AVURLAsset(url: audio)

        guard let videoTrack = try await videoAsset.loadTracks(withMediaType: .video).first else {
            throw ExtractorError.downloadFailed("No video track found to merge.")
        }
        let videoDuration = try await videoAsset.load(.duration)

        if let compVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
            try compVideo.insertTimeRange(CMTimeRange(start: .zero, duration: videoDuration), of: videoTrack, at: .zero)
        }

        if let audioTrack = try await audioAsset.loadTracks(withMediaType: .audio).first,
           let compAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            let audioDuration = try await audioAsset.load(.duration)
            let range = CMTimeRange(start: .zero, duration: min(videoDuration, audioDuration))
            try compAudio.insertTimeRange(range, of: audioTrack, at: .zero)
        }

        let dest = AppPaths.work.appendingPathComponent("\(UUID().uuidString).mp4")
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw ExtractorError.downloadFailed("Could not create the video merge session.")
        }
        export.outputURL = dest
        export.outputFileType = .mp4

        appLog("Muxing video + audio (passthrough export)…", category: category)
        try await withHeartbeat("Still muxing video + audio", category: category,
                                progress: { Double(export.progress) }) {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                export.exportAsynchronously {
                    switch export.status {
                    case .completed:
                        continuation.resume()
                    case .cancelled:
                        continuation.resume(throwing: CancellationError())
                    default:
                        continuation.resume(throwing: ExtractorError.downloadFailed(export.error?.localizedDescription ?? "Video merge failed."))
                    }
                }
            }
        }

        try? FileManager.default.removeItem(at: video)
        try? FileManager.default.removeItem(at: audio)
        appLog("Merged video + audio → \(dest.lastPathComponent)", level: .success, category: category)
        return dest
    }
}

// MARK: - Converting what the device can't decode

/// Re-encodes a VP9 stream as HEVC — the only way past 1080p on YouTube for a
/// device without an AV1 decoder.
///
/// YouTube serves H.264 up to 1080p and everything taller only as VP9 or AV1.
/// AVPlayer plays neither on an A15 iPhone or an M1 iPad or Mac: AV1 needs
/// A17 Pro / M3 hardware, and VP9 has no decoder third-party iOS apps can use
/// (nor does AVFoundation read the WebM it comes in, on either platform).
/// So 1440p and 2160p come down as VP9 (plus the audio) and are converted
/// here: FFmpeg decodes the VP9 in software and the hardware HEVC encoder
/// (VideoToolbox, through FFmpeg's `hevc_videotoolbox`) writes an MP4 that
/// AVPlayer plays everywhere. AAC audio is copied as it is; Opus is
/// re-encoded to AAC, since AVFoundation won't play it from an MP4.
///
/// - **iOS** runs FFmpeg's command-line tool inside the app. YoutubeDL-iOS
///   already links it (`FFmpeg-iOS-Lame`, FFmpeg 6 with the VP9 decoder and the
///   VideoToolbox encoders), and `FFmpeg-iOS-Support` exposes its `main` as
///   `ffmpeg(_:)`.
/// - **macOS** runs the machine's own `ffmpeg` (Homebrew's, or one placed in
///   `Contents/Helpers`), the one `MacYtDlp` already points yt-dlp at.
///
/// Only SDR VP9 (profile 0) up to 2160p is taken. YouTube serves an SDR VP9
/// beside every HDR one, so passing over profile 2 loses the HDR grade and
/// nothing else; 4320p would mean decoding 8K VP9 in software, too slow to be
/// worth offering.
///
/// It costs time and battery — software VP9 decoding at 4K is the slow half —
/// and on iOS it needs the app on screen (see `waitUntilOnScreen`).
enum VideoConverter {
    static let category = "Convert"

    /// The tallest rendition worth converting.
    static let maxHeight = 2160

    /// Lets a conversion say so in its download's row ("Converting to HEVC")
    /// instead of sitting on "Downloading". `DownloadManager` binds it around
    /// each job's extraction; elsewhere (a Browse preview) it's nil.
    @TaskLocal static var statusNote: (@Sendable (String?) -> Void)? = nil

    // MARK: What it takes

    /// Whether a codecs string is VP9 this converter takes: SDR, profile 0 —
    /// "vp9" (how YouTube's mime types and yt-dlp spell it) or "vp09.00.…".
    static func converts(codec: String?) -> Bool {
        let c = (codec ?? "").lowercased().trimmingCharacters(in: .whitespaces)
        return c == "vp9" || c.hasPrefix("vp09.00")
    }

    /// The same, read out of a `video/webm; codecs="vp9"` mime type.
    static func converts(mimeType: String?) -> Bool {
        guard let mt = mimeType, mt.lowercased().contains("webm"),
              let range = mt.range(of: "codecs=") else { return false }
        return converts(codec: mt[range.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: "\"' ")))
    }

    /// Whether a download at `quality` gets conversions offered: it asked to
    /// choose (`VideoQuality.allowsConversion`), and there's a converter.
    static func offered(for quality: VideoQuality) async -> Bool {
        guard quality.allowsConversion else { return false }
        return await unavailableReason() == nil
    }

    /// Said under the quality list when some of its rows are conversions.
    static var pickerNote: String {
        #if os(iOS)
        return "Rows marked → HEVC come from YouTube as VP9, which this device can't play, and are converted after they download. That takes a while — for a 4K video, likely longer than the download — and works the phone hard. Keep the app open until it's done; the screen stays on meanwhile."
        #else
        return "Rows marked → HEVC come from YouTube as VP9 and are converted with ffmpeg after they download, which for a 4K video can take longer than the download itself."
        #endif
    }

    /// Set when a conversion failed this session (`withdraw`).
    @MainActor private static var withdrawnBecause: String?

    /// Stops offering conversions until the app is relaunched. A conversion
    /// that failed for any reason but the app leaving the screen or the job
    /// being cancelled would most likely fail again — and the next extractor
    /// in line, handed the same chosen height, would download the whole VP9
    /// stream again to find out. With conversions withdrawn it takes the
    /// tallest rendition that plays as served instead.
    @MainActor
    private static func withdraw(_ reason: String, category: String) {
        guard withdrawnBecause == nil else { return }
        withdrawnBecause = reason
        appLog("Not offering conversions again until the app restarts: \(reason). Video falls back to what plays as served (1080p at most on YouTube).",
               level: .warning, category: category)
    }

    /// Why conversion isn't on offer here, or nil when it is — said in the
    /// quality picker when the source goes taller than what's listed.
    @MainActor
    static func unavailableReason() async -> String? {
        if let reason = withdrawnBecause {
            return "converting failed earlier (\(reason)), so it isn't offered again until the app restarts"
        }
        #if os(iOS)
        #if canImport(FFmpegSupport)
        return nil
        #else
        return "this build doesn't include FFmpeg to convert them"
        #endif
        #elseif os(macOS)
        return await macEncoderCheck()
        #else
        return "this platform has nothing to convert them with"
        #endif
    }

    /// The HEVC bitrate to ask for, in bits per second: the source's own plus a
    /// quarter — a second generation of lossy coding needs the headroom, and a
    /// hardware encoder is less efficient than YouTube's — floored by height
    /// and frame rate so a source that reports no bitrate still comes out well.
    static func targetBitrate(sourceKbps: Double?, height: Int, fps: Double?) -> Int {
        let highFrameRate = (fps ?? 30) > 31
        let floorKbps: Double
        switch height {
        case 1800...: floorKbps = highFrameRate ? 30_000 : 20_000
        case 1300...: floorKbps = highFrameRate ? 15_000 : 10_000
        default: floorKbps = highFrameRate ? 9_000 : 6_000
        }
        let wanted = max(floorKbps, (sourceKbps ?? 0) * 1.25)
        return Int(min(wanted, 60_000)) * 1000
    }

    // MARK: Converting

    /// Converts a downloaded VP9 stream, with its audio, into one HEVC MP4 in
    /// `AppPaths.work`.
    ///
    /// - Parameters:
    ///   - audio: the separate audio file, or nil when `video` already carries
    ///     the sound (the Mac's yt-dlp route hands over one merged file).
    ///   - audioIsAAC: copy the audio as it is; otherwise re-encode it to AAC.
    ///   - duration: the source's length in seconds, for progress and for
    ///     telling a finished file from one cut short.
    /// - Returns: the MP4. The inputs are deleted whichever way it ends.
    /// - Throws: `CancellationError` when the job is cancelled mid-conversion.
    static func convertToHEVC(video: URL,
                              audio: URL?,
                              audioIsAAC: Bool,
                              height: Int,
                              fps: Double?,
                              sourceKbps: Double?,
                              duration: Double?,
                              category: String,
                              onProgress: @escaping (Double) -> Void) async throws -> URL {
        let note = statusNote
        let bitrate = targetBitrate(sourceKbps: sourceKbps, height: height, fps: fps)
        let output = AppPaths.work.appendingPathComponent("\(UUID().uuidString).mp4")
        let progressFile = AppPaths.work.appendingPathComponent("\(UUID().uuidString).progress")
        let inputs = [video] + (audio.map { [$0] } ?? [])
        defer {
            note?(nil)
            try? FileManager.default.removeItem(at: progressFile)
            for input in inputs { try? FileManager.default.removeItem(at: input) }
        }
        let arguments = Self.arguments(video: video, audio: audio, audioIsAAC: audioIsAAC,
                                       bitrate: bitrate, progress: progressFile, output: output)
        appLog("Converting \(height)p VP9 to HEVC at \(bitrate / 1_000_000) Mbit/s\(audioIsAAC ? ", audio copied" : ", audio to AAC")…",
               category: category)

        #if os(iOS)
        // An attempt the app's trip to the background broke is run again once
        // it's back; anything else fails the first time.
        let attempts = 3
        #else
        let attempts = 1
        #endif
        let started = Date()
        var lastProblem = ""
        for attempt in 1...attempts {
            #if os(iOS)
            try await waitUntilOnScreen(note: note, category: category)
            let tally = await BackgroundTally()
            #endif
            try? FileManager.default.removeItem(at: output)
            try? FileManager.default.removeItem(at: progressFile)
            if attempt > 1 {
                appLog("Converting again (attempt \(attempt) of \(attempts))…", category: category)
            }
            note?("Converting to HEVC")
            onProgress(0)

            let poller = Task.detached {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    if let fraction = Self.fraction(in: progressFile, duration: duration) {
                        onProgress(fraction)
                    }
                }
            }
            let result: (status: Int, detail: String?)
            do {
                result = try await withHeartbeat("Still converting to HEVC", category: category,
                                                 progress: { Self.fraction(in: progressFile, duration: duration) }) {
                    try await run(arguments, inputs: inputs)
                }
            } catch {
                poller.cancel()
                #if os(iOS)
                await tally.stop()
                #endif
                try? FileManager.default.removeItem(at: output)
                throw error
            }
            poller.cancel()
            #if os(iOS)
            let wentToBackground = await tally.stop()
            #endif

            if Task.isCancelled {
                try? FileManager.default.removeItem(at: output)
                appLog("Conversion cancelled.", level: .warning, category: category)
                throw CancellationError()
            }

            // A clean exit is the expected signal, but FFmpeg's command-line
            // tool keeps its state in globals that aren't all reset between
            // runs in one process, so its exit code isn't trusted alone: a run
            // that reported its own end on the progress channel counts too.
            // Either way the file has to stand up on its own.
            let reportedEnd = Self.progressEnded(progressFile)
            let problem = await Self.problem(with: output, duration: duration)
            if (result.status == 0 || reportedEnd), problem == nil {
                onProgress(1)
                let size = (try? FileManager.default.attributesOfItem(atPath: output.path)[.size] as? Int) ?? nil
                appLog("Converted to HEVC in \(Int(Date().timeIntervalSince(started)))s\(size.map { " (\($0 / 1024 / 1024) MB)" } ?? "")\(result.status == 0 ? "" : " (FFmpeg reported \(result.status), but the file is complete)").",
                       level: .success, category: category)
                return output
            }

            lastProblem = problem ?? "FFmpeg stopped with status \(result.status)"
            if let detail = result.detail {
                lastProblem += " — \(detail.split(separator: "\n").suffix(2).joined(separator: " "))"
            }
            try? FileManager.default.removeItem(at: output)
            #if os(iOS)
            if wentToBackground, attempt < attempts {
                appLog("The conversion broke off when the app left the screen (\(lastProblem)) — starting it again once the app is back.",
                       level: .warning, category: category)
                continue
            }
            #endif
            break
        }

        appLog("Converting to HEVC failed: \(lastProblem).", level: .error, category: category)
        await withdraw(lastProblem, category: category)
        throw ExtractorError.downloadFailed("Couldn't convert the \(height)p video for this device: \(lastProblem).")
    }

    /// The command line, minus the program name.
    private static func arguments(video: URL, audio: URL?, audioIsAAC: Bool, bitrate: Int,
                                  progress: URL, output: URL) -> [String] {
        var arguments = ["-nostdin", "-hide_banner", "-nostats", "-loglevel", "error", "-y",
                         // key=value blocks twice a second, read by `fraction(in:duration:)`.
                         "-progress", progress.path,
                         "-i", video.path]
        if let audio { arguments += ["-i", audio.path] }
        arguments += [
            "-map", "0:v:0",
            "-map", audio == nil ? "0:a:0" : "1:a:0",
            "-c:v", "hevc_videotoolbox",
            "-b:v", "\(bitrate / 1000)k",
            // Apple's players take HEVC in MP4 only under the `hvc1` sample
            // entry; FFmpeg's default is `hev1`.
            "-tag:v", "hvc1",
        ]
        arguments += audioIsAAC ? ["-c:a", "copy"] : ["-c:a", "aac", "-b:a", "192k"]
        // The encoder's start-up delay holds video back while audio packets
        // queue; the default queue can be too short for that.
        arguments += ["-max_muxing_queue_size", "4096", "-f", "mp4", output.path]
        return arguments
    }

    /// Why a converted file can't be kept, or nil when it can.
    private static func problem(with output: URL, duration: Double?) async -> String? {
        guard FileManager.default.fileExists(atPath: output.path) else { return "no file was written" }
        let asset = AVURLAsset(url: output)
        guard let video = try? await asset.loadTracks(withMediaType: .video), !video.isEmpty else {
            return "the file has no video track"
        }
        guard let audio = try? await asset.loadTracks(withMediaType: .audio), !audio.isEmpty else {
            return "the file has no audio track"
        }
        let seconds = (try? await asset.load(.duration)).map(CMTimeGetSeconds) ?? 0
        guard seconds.isFinite, seconds > 0 else { return "the file has no length" }
        if let duration, duration > 0, duration - seconds > max(2, duration * 0.02) {
            return "the file stops at \(Int(seconds))s of \(Int(duration))s"
        }
        return nil
    }

    // MARK: Progress

    /// The last couple of kilobytes of FFmpeg's `-progress` file — enough for
    /// the latest block, without reading a long run's whole history.
    private static func progressTail(_ file: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        try? handle.seek(toOffset: size > 2048 ? size - 2048 : 0)
        guard let data = try? handle.readToEnd() else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// How far the conversion has got: the latest `out_time_us` (microseconds
    /// of output written) over the source's length.
    static func fraction(in file: URL, duration: Double?) -> Double? {
        guard let duration, duration > 0, let tail = progressTail(file) else { return nil }
        let key = "out_time_us="
        guard let line = tail.split(whereSeparator: \.isNewline).last(where: { $0.hasPrefix(key) }),
              let micros = Double(line.dropFirst(key.count)), micros >= 0 else { return nil }
        return min(1, micros / 1_000_000 / duration)
    }

    /// Whether FFmpeg wrote its closing `progress=end` — it does only when the
    /// whole input went through, not when it bails out on an error.
    private static func progressEnded(_ file: URL) -> Bool {
        progressTail(file)?.contains("progress=end") ?? false
    }

    // MARK: Running FFmpeg

    /// Runs FFmpeg to the end and returns its exit status, with whatever it
    /// printed when that can be had (the Mac's subprocess; in-process FFmpeg
    /// on iOS writes to the app's own stderr).
    private static func run(_ arguments: [String], inputs: [URL]) async throws -> (status: Int, detail: String?) {
        #if os(iOS) && canImport(FFmpegSupport)
        return (try await runInProcess(arguments, inputs: inputs), nil)
        #elseif os(macOS)
        guard let ffmpeg = await MacYtDlp.ffmpegURL() else {
            throw ExtractorError.downloadFailed("There's no ffmpeg on this Mac to convert the video with.")
        }
        return try await runProcess(ffmpeg, arguments)
        #else
        throw ExtractorError.downloadFailed("This build can't convert video.")
        #endif
    }

    #if os(iOS) && canImport(FFmpegSupport)
    /// One FFmpeg at a time. Its command-line tool keeps its state in globals,
    /// and `FFmpeg-iOS-Support` returns from it by `longjmp` through a single
    /// shared `jmp_buf`, so two runs at once would wreck each other. The
    /// interpreter's gate type is reused as a plain FIFO lock.
    private static let gate = PythonGate()

    private static func runInProcess(_ arguments: [String], inputs: [URL]) async throws -> Int {
        try await gate.acquire()
        defer { gate.release() }
        await keepYtDlpOffFFmpeg()
        await MainActor.run { UIApplication.shared.isIdleTimerDisabled = true }
        let status = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Int, Never>) in
                // Its own thread, with a main thread's stack: this is a whole
                // program's `main`, and it blocks for as long as the
                // conversion takes.
                let thread = Thread {
                    continuation.resume(returning: FFmpegSupport.ffmpeg(["ffmpeg"] + arguments))
                }
                thread.name = "FFmpeg"
                thread.stackSize = 8 << 20
                thread.qualityOfService = .userInitiated
                thread.start()
            }
        } onCancel: {
            // FFmpeg's own stop is a signal handler whose "received a signal"
            // flag is never reset in-process, so every later run would stop at
            // once. Ending its input instead makes it finish what it has and
            // return; the caller sees the cancellation and drops the file.
            for input in inputs { truncate(input.path, 0) }
        }
        await MainActor.run { UIApplication.shared.isIdleTimerDisabled = false }
        return status
    }

    /// yt-dlp asks for `ffmpeg -version` through `subprocess.Popen`, and the
    /// YoutubeDL-iOS wrapper's own Popen shim answers by running FFmpeg in this
    /// process — which, alongside a conversion, would be a second FFmpeg on the
    /// same globals. The app's reject-all shim is the one meant to be in place
    /// (`PythonBridge`), and it is unless the session's first yt-dlp use went
    /// through the wrapper's extraction (a non-YouTube link), so it's put back
    /// before every conversion, under the interpreter's gate.
    private static func keepYtDlpOffFFmpeg() async {
        _ = try? await PythonGate.shared.run { PythonBridge.refuseSubprocesses() }
    }
    #endif

    #if os(iOS)
    @MainActor private static func isOnScreen() -> Bool {
        UIApplication.shared.applicationState == .active
    }

    /// Holds a conversion until the app is in the foreground. iOS takes the
    /// hardware encoder's session away from an app that goes to the background
    /// (FFmpeg's VideoToolbox encoder carries a workaround for the session it
    /// finds invalidated on return), so a conversion is started only on
    /// screen — and `runInProcess` keeps the screen from locking while it
    /// runs, since a lock sends the app to the background.
    private static func waitUntilOnScreen(note: (@Sendable (String?) -> Void)?, category: String) async throws {
        if await isOnScreen() { return }
        appLog("Waiting for the app to be open to convert the video — iOS doesn't run the hardware encoder for an app in the background.",
               level: .warning, category: category)
        note?("Open the app to convert")
        while await !isOnScreen() {
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    /// Counts trips to the background while a conversion runs, so a failure
    /// that coincides with one is retried rather than reported.
    @MainActor
    private final class BackgroundTally {
        private var trips = 0
        private var observer: NSObjectProtocol?

        init() {
            observer = NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.trips += 1 }
            }
        }

        /// Stops counting; true when the app went to the background at least once.
        @discardableResult
        func stop() -> Bool {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            return trips > 0 || UIApplication.shared.applicationState == .background
        }
    }
    #endif

    #if os(macOS)
    @MainActor private static var macCheck: (path: String, reason: String?)?

    /// Whether the Mac's ffmpeg is there and has the VideoToolbox HEVC
    /// encoder (Homebrew's does). Asked once per ffmpeg found.
    @MainActor
    private static func macEncoderCheck() async -> String? {
        guard let ffmpeg = MacYtDlp.ffmpegURL() else {
            return "this Mac has no ffmpeg to convert them with (brew install ffmpeg)"
        }
        if let cached = macCheck, cached.path == ffmpeg.path { return cached.reason }
        let encoders = (try? await runProcess(ffmpeg, ["-hide_banner", "-encoders"]))?.detail ?? ""
        let reason: String? = encoders.contains("hevc_videotoolbox")
            ? nil : "the ffmpeg at \(ffmpeg.path) has no hevc_videotoolbox encoder to convert them with"
        macCheck = (ffmpeg.path, reason)
        return reason
    }

    /// Runs ffmpeg as a subprocess and returns its status and everything it
    /// printed (stdout and stderr together, through a file so a chatty run
    /// can't fill a pipe and stall). Cancelling the task stops it.
    private static func runProcess(_ executable: URL, _ arguments: [String]) async throws -> (status: Int, detail: String?) {
        let log = AppPaths.work.appendingPathComponent("\(UUID().uuidString).ffmpeg.log")
        _ = FileManager.default.createFile(atPath: log.path, contents: nil)
        let logHandle = try FileHandle(forWritingTo: log)
        defer {
            try? logHandle.close()
            try? FileManager.default.removeItem(at: log)
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = logHandle
        process.standardError = logHandle

        let status: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int32, Error>) in
                process.terminationHandler = { finished in
                    continuation.resume(returning: finished.terminationStatus)
                }
                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            // `terminate()` on a process that hasn't launched raises; one
            // cancelled that early runs out and the caller drops its file.
            if process.isRunning { process.terminate() }
        }
        let text = (try? String(contentsOf: log, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (Int(status), text?.isEmpty == false ? text : nil)
    }
    #endif
}
