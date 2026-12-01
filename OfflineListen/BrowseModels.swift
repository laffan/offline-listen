import Foundation

/// A track a list offers to preview or download, before it's in the library:
/// a YouTube link plus what the list knew about it. Built on the fly by the
/// discography browser, the Download tab's search results and Find
/// Alternative, and walked by the preview modal (`BrowsePreviewView`).
struct BrowseItem: Identifiable, Hashable {
    let id: UUID
    var title: String
    /// Description when the list provides one (a channel name, the release it
    /// came from). Empty when there isn't any.
    var detail: String
    /// The YouTube watch link the Download/Preview actions act on.
    var url: String
    /// The 11-character YouTube video id when known.
    var videoID: String?
    /// Album-art URL for a save/download of this item to wear, when the list
    /// that built it knew one (the discography browser's matched tracks).
    var artworkURL: String?

    init(id: UUID = UUID(),
         title: String,
         detail: String = "",
         url: String,
         videoID: String? = nil,
         artworkURL: String? = nil) {
        self.id = id
        self.title = title
        self.detail = detail
        self.url = url
        self.videoID = videoID
        self.artworkURL = artworkURL
    }

    /// Song and artist out of the item's single title string — what the row
    /// prints, what the preview modal hands the lock screen, and what rides
    /// along to the download queue so a queued row reads as a track instead of
    /// a URL.
    ///
    /// The lists that *know* the artist spell it "Artist — Song" (the
    /// discography browser's matched tracks, the AI song lists), which is the
    /// split. Anything else is a video title and goes up whole, with the item's
    /// own detail line — a channel name, the release it came from — standing in
    /// for the artist when it's short enough to read as one; a feed's paragraph
    /// of description isn't.
    var naming: (title: String, artist: String?) {
        if let range = title.range(of: " — ") {
            let named = title[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
            let song = title[range.upperBound...].trimmingCharacters(in: .whitespaces)
            if !named.isEmpty, !song.isEmpty { return (title: song, artist: named) }
        }
        let line = detail
            .split(separator: "\n").first
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        let standIn: String? = (line.isEmpty || line.count > 60) ? nil : line
        return (title: title, artist: standIn)
    }
}

extension AppPaths {
    /// Scratch directory for preview downloads (separate from the download
    /// queue's work dir so an in-flight job can't clobber a playing preview).
    static var previews: URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("previews", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
