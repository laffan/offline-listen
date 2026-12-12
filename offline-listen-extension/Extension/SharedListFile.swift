import Foundation

// The Shared Download List's two files, as this side reads and writes them.
// The Offline Listen app has the same formats in
// `OfflineListen/SharedDownloadList.swift`; change them together.

/// The list file — written only here.
struct SharedListDocument: Codable {
    var format: String = "offline-listen.shared-list"
    var version: Int = 1
    var updatedAt: String
    var items: [SharedListItem]
}

struct SharedListItem: Codable {
    let id: String
    let url: String
    /// "audio" or "video".
    let mode: String
    var source: String?
    var title: String?
    var artist: String?
    var addedAt: String?
}

/// The status file — written only by the Offline Listen app.
struct SharedStatusDocument: Codable {
    var format: String?
    var version: Int?
    var updatedAt: String?
    var items: [String: SharedStatusEntry]
}

struct SharedStatusEntry: Codable {
    var state: String
    var updatedAt: String?
    var message: String?
    var title: String?
    var artist: String?
    var downloadedAt: String?
}

enum SharedListFileError: LocalizedError {
    case notConfigured
    case appGroupMissing
    case outsideCloudFolders(String)
    case unreadable(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "Choose where the shared list is saved — somewhere your iPhone can see, like a folder in iCloud Drive."
        case .appGroupMissing:
            return "The extension and its app aren't sharing an App Group. In Xcode, set the same signing team on both targets and build again."
        case .outsideCloudFolders(let name):
            return "The extension can only save inside iCloud Drive or a cloud drive in ~/Library/CloudStorage, and “\(name)” isn't. Choose another folder."
        case .unreadable(let detail):
            return "The shared list in this folder couldn't be read: \(detail)"
        }
    }
}

/// Reads and writes the files in the chosen folder. Every access is
/// coordinated, so iCloud Drive or a file provider sees each write whole and
/// a read gets the file as it is now rather than half of an upload.
struct SharedListFile {
    let folder: URL

    /// The folder the app chose, checked before anything touches it.
    static func configured() throws -> SharedListFile {
        guard SharedFolderSettings.appGroup != nil else { throw SharedListFileError.appGroupMissing }
        guard let folder = SharedFolderSettings.folderURL else { throw SharedListFileError.notConfigured }
        guard SharedFolderSettings.isWritableByExtension(folder) else {
            throw SharedListFileError.outsideCloudFolders(folder.lastPathComponent)
        }
        return SharedListFile(folder: folder)
    }

    var listURL: URL { folder.appendingPathComponent(SharedFolderSettings.listFileName) }
    var statusURL: URL { folder.appendingPathComponent(SharedFolderSettings.statusFileName) }

    static func timestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: Date())
    }

    // MARK: Reading

    /// The list, or an empty one when the folder has none yet.
    func readList() throws -> SharedListDocument {
        guard let data = try read(listURL) else {
            return SharedListDocument(updatedAt: Self.timestamp(), items: [])
        }
        do {
            return try JSONDecoder().decode(SharedListDocument.self, from: data)
        } catch {
            throw SharedListFileError.unreadable(error.localizedDescription)
        }
    }

    /// The app's statuses, or none when it hasn't written any yet. A status
    /// file that can't be decoded reads as none rather than stopping the list
    /// from showing.
    func readStatus() -> SharedStatusDocument? {
        nudgeDownload(statusURL)
        guard let data = try? read(statusURL) else { return nil }
        return try? JSONDecoder().decode(SharedStatusDocument.self, from: data)
    }

    /// Asks iCloud for the newest copy of a file the other device writes. It
    /// arrives in the background; the popup reads again every few seconds.
    private func nudgeDownload(_ url: URL) {
        try? FileManager.default.startDownloadingUbiquitousItem(at: url)
    }

    /// The file's bytes, nil when it doesn't exist.
    private func read(_ url: URL) throws -> Data? {
        var result: Result<Data?, Error> = .success(nil)
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readURL in
            do {
                result = .success(try Data(contentsOf: readURL))
            } catch let error as NSError where error.domain == NSCocoaErrorDomain
                        && (error.code == NSFileReadNoSuchFileError || error.code == NSFileNoSuchFileError) {
                result = .success(nil)
            } catch {
                result = .failure(error)
            }
        }
        if let coordinationError {
            if coordinationError.domain == NSCocoaErrorDomain,
               coordinationError.code == NSFileReadNoSuchFileError || coordinationError.code == NSFileNoSuchFileError {
                return nil
            }
            throw coordinationError
        }
        return try result.get()
    }

    // MARK: Writing

    /// Puts one item on the list, unless the same link in the same format is
    /// already there. Returns the item as it is on the list.
    @discardableResult
    func add(url: String, mode: String, source: String?, title: String?, artist: String?) throws -> SharedListItem {
        var document = try readList()
        if let existing = document.items.first(where: { $0.url == url && $0.mode == mode }) {
            return existing
        }
        let item = SharedListItem(id: UUID().uuidString, url: url, mode: mode, source: source,
                                  title: title, artist: artist, addedAt: Self.timestamp())
        // Oldest first: the app queues them in this order.
        document.items.append(item)
        try write(document)
        return item
    }

    /// Takes an item off the list. Whatever the app has already downloaded
    /// stays downloaded; it just isn't listed any more.
    func remove(id: String) throws {
        var document = try readList()
        let before = document.items.count
        document.items.removeAll { $0.id == id }
        guard document.items.count != before else { return }
        try write(document)
    }

    private func write(_ document: SharedListDocument) throws {
        var document = document
        document.updatedAt = Self.timestamp()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(document)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var writeError: Error?
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(writingItemAt: listURL, options: .forReplacing,
                                       error: &coordinationError) { writeURL in
            do {
                try data.write(to: writeURL, options: .atomic)
            } catch {
                writeError = error
            }
        }
        if let coordinationError { throw coordinationError }
        if let writeError { throw writeError }
    }
}
