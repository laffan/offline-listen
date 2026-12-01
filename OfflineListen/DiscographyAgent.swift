import Foundation

/// The AI half of the discography page's pinned **Top 10**: given an artist's
/// name, the model names their ten best-known songs. Names only — the model is
/// never trusted to produce YouTube links (it hallucinates video ids), so
/// matching stays the browser's on-demand search step.
enum DiscographyAgent {
    /// The pinned **Top 10** as an agent call: the model lists the artist's
    /// ten most popular tracks, names only — YouTube matching stays the
    /// browser's on-demand search step, exactly like an album's tracks.
    ///
    /// An **empty answer is a legitimate one**, not an error: the prompt
    /// forbids inventing tracks, so the model answers `[]` for any artist it
    /// doesn't know — which is most of the Every Noise map's long tail. The
    /// caller (`SpotifyDiscographyProvider`) treats empty as "ask the
    /// catalogue instead", never as something to show the user.
    static func topTracks(artist rawArtist: String, settings: AISettingsStore) async throws -> [String] {
        guard await settings.isAuthenticated else { throw BrowseFetchError.aiNotConfigured }

        let artist = rawArtist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !artist.isEmpty else { throw BrowseFetchError.badInput("Enter an artist's name.") }

        let client = await AnthropicClient(apiKey: settings.apiKey, model: settings.model)
        appLog("AI prompt → Top 10 \"\(artist)\":\n--- system ---\n\(topTracksSystemPrompt)\n--- user ---\nArtist: \(artist)",
               level: .debug, category: "Browse")
        let raw = try await client.complete(
            system: topTracksSystemPrompt,
            userText: "Artist: \(artist)",
            maxTokens: 1000
        )
        appLog("Top 10 response for \"\(artist)\":\n\(raw.prefix(600))",
               level: .debug, category: "Browse")

        let titles = parseTitles(raw)
        appLog("Top 10 for \"\(artist)\": model returned \(titles.count) track(s).",
               level: titles.isEmpty ? .warning : .info, category: "Browse")
        return Array(titles.prefix(10))
    }

    // MARK: - Prompt

    private static let topTracksSystemPrompt = """
    You are a music encyclopedia. Given an artist, list that artist's 10 most \
    popular, best-known songs, ranked from most to least popular.

    Respond with ONLY a JSON array of song-title strings and nothing else — \
    no markdown, no commentary:
    ["Song", ...]

    Rules:
    - Real song titles only — never invent tracks.
    - Song titles only — no "Artist -" prefix and no "(feat. ...)" credits.
    - If you don't recognize the artist, return [].
    """

    // MARK: - Parsing

    /// Parses a bare array of song titles (the Top 10 answer). The straight
    /// path is the requested JSON array (tolerating surrounding text by
    /// extracting the outermost `[ … ]` span); an answer that sampled as
    /// prose instead — a numbered list, quoted titles in running text, or a
    /// token-capped array missing its `]` — is **salvaged** rather than
    /// failed, because "couldn't parse the shape" must never read as
    /// "doesn't know the artist".
    static func parseTitles(_ raw: String) -> [String] {
        if let start = raw.firstIndex(of: "["),
           let end = raw.lastIndex(of: "]"), start < end,
           let data = String(raw[start...end]).data(using: .utf8),
           let array = try? JSONSerialization.jsonObject(with: data) {
            let titles = stringList(array)
            if !titles.isEmpty { return titles }
        }

        // Salvage 1: numbered-list lines — `1. Song` / `2) "Song"`.
        let numbered = raw.split(separator: "\n").compactMap { line -> String? in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let match = trimmed.range(of: #"^\d{1,2}[.)]\s+"#, options: .regularExpression) else {
                return nil
            }
            let title = trimmed[match.upperBound...]
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"“”'").union(.whitespaces))
            return title.isEmpty ? nil : title
        }
        if !numbered.isEmpty { return numbered }

        // Salvage 2: double-quoted titles anywhere — running prose, or a
        // truncated JSON array whose closing bracket the token cap ate.
        guard let quoteFinder = try? NSRegularExpression(pattern: "\"([^\"\\n]{1,80})\"") else {
            return []
        }
        let range = NSRange(raw.startIndex..., in: raw)
        return quoteFinder.matches(in: raw, range: range).compactMap { match in
            guard let titleRange = Range(match.range(at: 1), in: raw) else { return nil }
            let title = raw[titleRange].trimmingCharacters(in: .whitespaces)
            return title.isEmpty ? nil : title
        }
    }

    /// Reads a list of song titles, accepting `"Song"` or `{"title": "Song"}`
    /// (some models wrap them), trimmed and empties dropped.
    private static func stringList(_ value: Any?) -> [String] {
        guard let array = value as? [Any] else { return [] }
        return array.compactMap { element -> String? in
            let raw: String?
            if let string = element as? String {
                raw = string
            } else if let dict = element as? [String: Any] {
                raw = (dict["title"] as? String) ?? (dict["name"] as? String) ?? (dict["song"] as? String)
            } else {
                raw = nil
            }
            let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (trimmed?.isEmpty ?? true) ? nil : trimmed
        }
    }
}
