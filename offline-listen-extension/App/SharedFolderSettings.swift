import Foundation

/// Where the Shared Download List lives on this Mac: one folder, chosen in the
/// app and used by the Safari extension. Compiled into both targets.
///
/// **Why a path and not a bookmark.** The usual way for a sandboxed app to
/// keep hold of a folder the user picked is a security-scoped bookmark, but an
/// app-scoped bookmark resolves only in the process that made it — the
/// extension can't use one the app made, and the extension has no window to
/// show a folder picker of its own. So the app stores the chosen folder's
/// path in the App Group the two share, and the extension's sandbox carries a
/// standing exception for the places a cloud drive keeps its files
/// (`~/Library/Mobile Documents/` for iCloud Drive, `~/Library/CloudStorage/`
/// for Dropbox, Google Drive, OneDrive and the rest). The app only accepts a
/// folder inside one of those, since the extension couldn't write anywhere
/// else.
enum SharedFolderSettings {
    /// The list, written only by the extension.
    static let listFileName = "offline-listen-shared-list.json"
    /// What the Offline Listen app did with each item, written only by it.
    static let statusFileName = "offline-listen-shared-status.json"

    private static let folderPathKey = "sharedListFolderPath"

    /// The App Group both targets belong to, as built: `$(TeamIdentifierPrefix)`
    /// plus a fixed name, filled in from Info.plist so it follows the signing
    /// team. Nil when signing didn't fill it in.
    static var appGroup: String? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "OLAppGroup") as? String,
              !value.isEmpty, !value.contains("$("), !value.hasPrefix(".") else { return nil }
        return value
    }

    private static var defaults: UserDefaults? {
        appGroup.flatMap { UserDefaults(suiteName: $0) }
    }

    /// The chosen folder, or nil when none has been chosen yet.
    static var folderURL: URL? {
        get {
            guard let path = defaults?.string(forKey: folderPathKey), !path.isEmpty else { return nil }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        set {
            if let newValue {
                defaults?.set(newValue.path, forKey: folderPathKey)
            } else {
                defaults?.removeObject(forKey: folderPathKey)
            }
        }
    }

    /// The real home folder. Inside the sandbox `NSHomeDirectory()` is the
    /// container; the sandbox exception is relative to the real one.
    static var realHome: URL {
        if let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: dir), isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    /// iCloud Drive's own folder, where the folder picker starts.
    static var iCloudDrive: URL {
        realHome.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
    }

    /// The folders the extension's sandbox exception covers.
    static var writableRoots: [(name: String, url: URL)] {
        [("iCloud", realHome.appendingPathComponent("Library/Mobile Documents", isDirectory: true)),
         ("Cloud", realHome.appendingPathComponent("Library/CloudStorage", isDirectory: true))]
    }

    /// Whether the extension can write in `folder`.
    static func isWritableByExtension(_ folder: URL) -> Bool {
        let path = folder.resolvingSymlinksInPath().standardizedFileURL.path
        return writableRoots.contains { root in
            let rootPath = root.url.standardizedFileURL.path
            return path.hasPrefix(rootPath + "/")
        }
    }

    /// The folder as a person would name it: "iCloud Drive › Offline
    /// Listen", "Dropbox › Music", or the path with `~` for anything else.
    static func displayName(for folder: URL) -> String {
        let path = folder.resolvingSymlinksInPath().standardizedFileURL.path
        let iCloud = iCloudDrive.standardizedFileURL.path
        if path == iCloud { return "iCloud Drive" }
        if path.hasPrefix(iCloud + "/") {
            return (["iCloud Drive"] + path.dropFirst(iCloud.count + 1).split(separator: "/").map(String.init))
                .joined(separator: " › ")
        }
        let cloud = realHome.appendingPathComponent("Library/CloudStorage").standardizedFileURL.path
        if path.hasPrefix(cloud + "/") {
            var parts = path.dropFirst(cloud.count + 1).split(separator: "/").map(String.init)
            // "GoogleDrive-name@example.com" → "GoogleDrive"; "Dropbox" stays.
            if let provider = parts.first, let dash = provider.firstIndex(of: "-") {
                parts[0] = String(provider[..<dash])
            }
            return parts.joined(separator: " › ")
        }
        let home = realHome.standardizedFileURL.path
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}
