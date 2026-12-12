import AppKit
import SafariServices
import os

/// The native half of the Safari extension. The web extension can't touch a
/// folder on disk, so its background script sends every list operation here
/// with `browser.runtime.sendNativeMessage`, and this answers with the list
/// as it now stands.
///
/// Messages (`action`):
///  - `read` — the list, the app's statuses, and where they're saved.
///  - `add` (`item`: url, mode, source, title, artist) — puts an item on the
///    list, then answers as `read` does.
///  - `remove` (`id`) — takes one off, then answers as `read` does.
///  - `openApp` — opens the containing app, where the folder is chosen.
final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
    private let log = Logger(subsystem: "com.offlinelisten.safari", category: "Extension")

    func beginRequest(with context: NSExtensionContext) {
        let request = context.inputItems.first as? NSExtensionItem
        let message = request?.userInfo?[SFExtensionMessageKey] as? [String: Any] ?? [:]
        let reply = handle(message)
        let response = NSExtensionItem()
        response.userInfo = [SFExtensionMessageKey: reply]
        context.completeRequest(returningItems: [response], completionHandler: nil)
    }

    private func handle(_ message: [String: Any]) -> [String: Any] {
        let action = message["action"] as? String ?? ""
        switch action {
        case "read":
            return snapshot()
        case "add":
            return change { file in
                guard let item = message["item"] as? [String: Any],
                      let url = Self.normalisedURL(item["url"] as? String) else {
                    throw CocoaError(.featureUnsupported, userInfo: [
                        NSLocalizedDescriptionKey: "Only Spotify track links and YouTube video links can go on the list."
                    ])
                }
                let mode = (item["mode"] as? String) == "video" ? "video" : "audio"
                // Spotify serves no video; a Spotify link is always audio.
                let isSpotify = url.hasPrefix("https://open.spotify.com/")
                try file.add(url: url, mode: isSpotify ? "audio" : mode,
                             source: isSpotify ? "spotify" : "youtube",
                             title: Self.trimmed(item["title"] as? String),
                             artist: Self.trimmed(item["artist"] as? String))
            }
        case "remove":
            return change { file in
                guard let id = message["id"] as? String else { return }
                try file.remove(id: id)
            }
        case "openApp":
            openContainingApp()
            return ["ok": true]
        default:
            return ["ok": false, "error": "Unknown request “\(action)”."]
        }
    }

    /// Runs one change to the list, then answers with the list as it now is.
    private func change(_ work: (SharedListFile) throws -> Void) -> [String: Any] {
        do {
            let file = try SharedListFile.configured()
            try work(file)
        } catch {
            log.error("List change failed: \(error.localizedDescription, privacy: .public)")
            var reply = snapshot()
            reply["ok"] = false
            reply["error"] = Self.describe(error)
            return reply
        }
        return snapshot()
    }

    /// Everything the popup shows: where the list is, what's on it, and what
    /// the app has made of each item.
    private func snapshot() -> [String: Any] {
        var reply: [String: Any] = ["ok": true, "configured": false]
        if let folder = SharedFolderSettings.folderURL {
            reply["folder"] = ["path": folder.path,
                               "display": SharedFolderSettings.displayName(for: folder)]
        }
        let file: SharedListFile
        do {
            file = try SharedListFile.configured()
        } catch {
            reply["error"] = Self.describe(error)
            return reply
        }
        reply["configured"] = true
        do {
            let list = try file.readList()
            reply["items"] = list.items.map(Self.itemDictionary)
        } catch {
            reply["ok"] = false
            reply["items"] = [[String: Any]]()
            reply["error"] = Self.describe(error)
        }
        if let status = file.readStatus() {
            reply["statuses"] = status.items.mapValues(Self.statusDictionary)
            if let updated = status.updatedAt { reply["statusUpdatedAt"] = updated }
        } else {
            reply["statuses"] = [String: Any]()
        }
        return reply
    }

    // MARK: Helpers

    /// Opens the app this extension came in — the extension lives at
    /// `<App>.app/Contents/PlugIns/<Extension>.appex`.
    private func openContainingApp() {
        let appURL = Bundle.main.bundleURL
            .deletingLastPathComponent()   // PlugIns
            .deletingLastPathComponent()   // Contents
            .deletingLastPathComponent()   // <App>.app
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: appURL, configuration: configuration) { [log] _, error in
            if let error {
                log.error("Couldn't open the app: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// The link as the list keeps it: a Spotify track as
    /// `https://open.spotify.com/track/<id>`, a YouTube video as
    /// `https://www.youtube.com/watch?v=<id>`. The content scripts already
    /// send them that way; this makes sure nothing else gets onto the list.
    static func normalisedURL(_ raw: String?) -> String? {
        guard let raw, let components = URLComponents(string: raw.trimmingCharacters(in: .whitespaces)),
              let host = components.host?.lowercased() else { return nil }
        let path = components.path
        if host == "open.spotify.com" {
            let parts = path.split(separator: "/").map(String.init)
            if let index = parts.firstIndex(of: "track"), index + 1 < parts.count,
               parts[index + 1].range(of: "^[A-Za-z0-9]{22}$", options: .regularExpression) != nil {
                return "https://open.spotify.com/track/\(parts[index + 1])"
            }
            return nil
        }
        let isYouTube = host == "youtu.be" || host == "youtube.com" || host.hasSuffix(".youtube.com")
        guard isYouTube else { return nil }
        var id: String?
        if host == "youtu.be" {
            id = path.split(separator: "/").first.map(String.init)
        } else if path == "/watch" {
            id = components.queryItems?.first(where: { $0.name == "v" })?.value
        } else {
            let parts = path.split(separator: "/").map(String.init)
            if parts.count >= 2, ["shorts", "live", "embed"].contains(parts[0]) { id = parts[1] }
        }
        guard let id, id.range(of: "^[A-Za-z0-9_-]{11}$", options: .regularExpression) != nil else { return nil }
        return "https://www.youtube.com/watch?v=\(id)"
    }

    private static func trimmed(_ value: String?) -> String? {
        let text = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : String(text.prefix(300))
    }

    private static func describe(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain,
           ns.code == NSFileWriteNoPermissionError || ns.code == NSFileReadNoPermissionError {
            return "macOS didn't let the extension use this folder. If a prompt asked for access to iCloud Drive or a cloud drive, allow it (System Settings ▸ Privacy & Security ▸ Files and Folders), or choose a folder inside iCloud Drive."
        }
        return error.localizedDescription
    }

    private static func itemDictionary(_ item: SharedListItem) -> [String: Any] {
        var result: [String: Any] = ["id": item.id, "url": item.url, "mode": item.mode]
        if let source = item.source { result["source"] = source }
        if let title = item.title { result["title"] = title }
        if let artist = item.artist { result["artist"] = artist }
        if let addedAt = item.addedAt { result["addedAt"] = addedAt }
        return result
    }

    private static func statusDictionary(_ entry: SharedStatusEntry) -> [String: Any] {
        var result: [String: Any] = ["state": entry.state]
        if let updatedAt = entry.updatedAt { result["updatedAt"] = updatedAt }
        if let message = entry.message { result["message"] = message }
        if let title = entry.title { result["title"] = title }
        if let artist = entry.artist { result["artist"] = artist }
        if let downloadedAt = entry.downloadedAt { result["downloadedAt"] = downloadedAt }
        return result
    }
}
