import Foundation

/// Errors surfaced by the Browse fetchers, phrased for display.
enum BrowseFetchError: LocalizedError {
    case badInput(String)
    case network(String)
    case aiNotConfigured

    var errorDescription: String? {
        switch self {
        case .badInput(let message):
            return message
        case .network(let message):
            return "Network error: \(message)"
        case .aiNotConfigured:
            return "This needs an Anthropic API key — add one in Settings."
        }
    }
}

/// Shared HTTP plumbing: a plain GET with a desktop browser user agent (YouTube
/// serves scrapers the same pages it serves Safari) and the YouTube-link
/// patterns the search resolver uses.
enum BrowseHTTP {
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15"

    static func get(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("en", forHTTPHeaderField: "Accept-Language")
        request.timeoutInterval = 30
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            if isCancellation(error) { throw error }
            throw BrowseFetchError.network(error.localizedDescription)
        }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw BrowseFetchError.network("HTTP \(http.statusCode) from \(url.host ?? "server")")
        }
        return data
    }

    /// Like `get`, but hands back non-2xx responses instead of throwing, and
    /// reports the post-redirect URL (how `spotify.link` short links resolve).
    /// Network-level errors still throw.
    static func getRaw(_ url: URL) async throws -> (data: Data, status: Int, finalURL: URL) {
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("en", forHTTPHeaderField: "Accept-Language")
        request.timeoutInterval = 30
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 200
            return (data, status, response.url ?? url)
        } catch {
            if isCancellation(error) { throw error }
            throw BrowseFetchError.network(error.localizedDescription)
        }
    }

    /// Every YouTube video id found in `text` (watch/short/embed/youtu.be
    /// links), in order of appearance, deduplicated.
    static func youTubeVideoIDs(in text: String) -> [String] {
        let pattern = #"(?:youtube(?:-nocookie)?\.com/(?:watch\?[^"'\s<>]*?v=|shorts/|embed/|live/)|youtu\.be/)([0-9A-Za-z_-]{11})"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        var seen = Set<String>()
        var ids: [String] = []
        regex.enumerateMatches(in: text, range: range) { match, _, _ in
            guard let match, match.numberOfRanges > 1,
                  let idRange = Range(match.range(at: 1), in: text) else { return }
            let id = String(text[idRange])
            if seen.insert(id).inserted { ids.append(id) }
        }
        return ids
    }

    static func watchURL(forVideoID id: String) -> String {
        "https://www.youtube.com/watch?v=\(id)"
    }

    /// First match's capture group 1, or nil. (Stops at the first hit, which
    /// matters on the megabyte-scale pages the scrapers read.)
    static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range), match.numberOfRanges > 1,
              let captured = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[captured])
    }
}

extension String {
    /// Decodes the handful of named HTML entities pages actually use, plus
    /// numeric character references (`&#233;`, `&#xE9;`). Used on attribute
    /// values scraped out of HTML (Vimeo's `data-config-url`).
    var decodedHTMLEntities: String {
        guard contains("&") else { return self }
        var result = self
        let named: [String: String] = [
            "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"",
            "&apos;": "'", "&#39;": "'", "&nbsp;": " ",
        ]
        for (entity, character) in named {
            result = result.replacingOccurrences(of: entity, with: character)
        }
        while let range = result.range(of: "&#x?[0-9a-fA-F]+;", options: .regularExpression) {
            let token = String(result[range])
            let digits = token.dropFirst(2).dropLast()
            let scalar: UInt32?
            if digits.hasPrefix("x") || digits.hasPrefix("X") {
                scalar = UInt32(digits.dropFirst(), radix: 16)
            } else {
                scalar = UInt32(digits)
            }
            let replacement = scalar.flatMap(Unicode.Scalar.init).map { String(Character($0)) } ?? ""
            result = result.replacingCharacters(in: range, with: replacement)
        }
        return result
    }
}

/// One organic result scraped off a YouTube search page: enough to show a
/// pickable row (title + channel) and to build the watch URL.
struct YouTubeSearchResult: Identifiable, Hashable {
    let videoID: String
    let title: String
    /// The uploading channel's name — usually the artist for music results.
    let channel: String
    /// The video's length in seconds when the results page exposed one (it's
    /// absent on live streams, and on any page shape the parse doesn't
    /// recognise). Used by the Spotify matcher to reject a result that's
    /// plainly a different recording; nothing else reads it.
    var durationSeconds: Double? = nil
    /// YouTube's relative publish label ("3 weeks ago") when the renderer
    /// carried one — the only date a results page exposes.
    var publishedText: String? = nil

    var id: String { videoID }
    var url: String { BrowseHTTP.watchURL(forVideoID: videoID) }
}

/// Resolves a free-text query ("Ali Farka Touré Savane") to YouTube search
/// results by scraping the results page's initial data blob. Best-effort:
/// returns nil/empty rather than throwing when the page shape changes.
enum YouTubeSearchResolver {
    static func firstVideoID(matching query: String) async -> String? {
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        guard let url = URL(string: "https://www.youtube.com/results?search_query=\(encoded)") else { return nil }
        do {
            let data = try await BrowseHTTP.get(url)
            let html = String(decoding: data, as: UTF8.self)
            // The first videoRenderer in ytInitialData is the top organic result.
            if let id = BrowseHTTP.firstMatch(#""videoRenderer":\{"videoId":"([0-9A-Za-z_-]{11})""#, in: html) {
                return id
            }
            // Page shape fallback: any watch link in the markup.
            return BrowseHTTP.youTubeVideoIDs(in: html).first
        } catch {
            appLog("YouTube search failed for \"\(query)\": \(error.localizedDescription)",
                   level: .warning, category: "Browse")
            return nil
        }
    }

    /// The top organic video results for a query, with titles — what the
    /// Download tab's search shows for picking. Empty on failure.
    static func topVideos(matching query: String, limit: Int = 5) async -> [YouTubeSearchResult] {
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        guard let url = URL(string: "https://www.youtube.com/results?search_query=\(encoded)") else { return [] }
        do {
            let data = try await BrowseHTTP.get(url)
            let html = String(decoding: data, as: UTF8.self)
            return parseResults(in: html, limit: limit)
        } catch {
            appLog("YouTube search failed for \"\(query)\": \(error.localizedDescription)",
                   level: .warning, category: "Browse")
            return []
        }
    }

    /// Walks each `"videoRenderer":{"videoId":"…"` occurrence in the page's
    /// ytInitialData and reads the title/channel out of the JSON that follows
    /// it (the renderer's own fields sit within a few KB of its opening).
    static func parseResults(in html: String, limit: Int) -> [YouTubeSearchResult] {
        guard limit > 0,
              let regex = try? NSRegularExpression(pattern: #""videoRenderer":\{"videoId":"([0-9A-Za-z_-]{11})""#) else {
            return []
        }
        let ns = html as NSString
        var seen = Set<String>()
        var results: [YouTubeSearchResult] = []
        for match in regex.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            guard results.count < limit else { break }
            guard match.numberOfRanges > 1 else { continue }
            let videoID = ns.substring(with: match.range(at: 1))
            guard seen.insert(videoID).inserted else { continue }

            let start = match.range.location
            let window = ns.substring(with: NSRange(location: start, length: min(8000, ns.length - start)))
            let stringBody = #"((?:[^"\\]|\\.)*)"#
            guard let rawTitle = BrowseHTTP.firstMatch(#""title":\{"runs":\[\{"text":""# + stringBody + #"""#, in: window) else {
                continue
            }
            let rawChannel = BrowseHTTP.firstMatch(#""ownerText":\{"runs":\[\{"text":""# + stringBody + #"""#, in: window)
                ?? BrowseHTTP.firstMatch(#""longBylineText":\{"runs":\[\{"text":""# + stringBody + #"""#, in: window)
            let title = decodeJSONStringBody(rawTitle)
            guard !title.isEmpty else { continue }
            results.append(YouTubeSearchResult(videoID: videoID,
                                               title: title,
                                               channel: decodeJSONStringBody(rawChannel ?? ""),
                                               durationSeconds: duration(inRenderer: window),
                                               publishedText: BrowseHTTP.firstMatch(
                                                #""publishedTimeText":\{"simpleText":"([^"]+)""#, in: window)))
        }
        return results
    }

    /// The renderer's `lengthText` ("3:45" / "1:02:11") as seconds. The bounded
    /// `.{0,300}?` hop is what makes it tolerant of the accessibility label
    /// YouTube nests between the key and the value; a live stream carries no
    /// `lengthText` at all, which is why the result is optional.
    private static func duration(inRenderer window: String) -> Double? {
        guard let text = BrowseHTTP.firstMatch(#""lengthText":.{0,300}?"simpleText":"(\d{1,2}(?::\d{2}){1,2})""#,
                                               in: window) else { return nil }
        let parts = text.split(separator: ":").compactMap { Double($0) }
        guard !parts.isEmpty else { return nil }
        return parts.reduce(0) { $0 * 60 + $1 }
    }

    /// Un-escapes the body of a JSON string literal ("Beyoncé & JAY-Z").
    private static func decodeJSONStringBody(_ raw: String) -> String {
        guard raw.contains("\\") else { return raw }
        let data = Data("\"\(raw)\"".utf8)
        return (try? JSONDecoder().decode(String.self, from: data)) ?? raw
    }
}
