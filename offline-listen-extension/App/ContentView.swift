import AppKit
import SafariServices
import SwiftUI

/// The app's one window: three steps, top to bottom — turn the extension on,
/// choose where the list is saved, point the phone at the same folder.
struct ContentView: View {
    /// Nil while Safari hasn't answered yet.
    @State private var extensionEnabled: Bool?
    @State private var folder: URL? = SharedFolderSettings.folderURL
    @State private var folderProblem: String?

    private static var extensionIdentifier: String {
        Bundle.main.object(forInfoDictionaryKey: "OLExtensionBundleIdentifier") as? String
            ?? "com.offlinelisten.safari.Extension"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Offline Listen for Safari")
                        .font(.title2.weight(.semibold))
                    Text("Keeps track of what you play on the Spotify web player and YouTube, and puts what you pick on a list Offline Listen downloads.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    Label(enabledText, systemImage: extensionEnabled == true ? "checkmark.circle.fill" : "puzzlepiece.extension")
                        .foregroundStyle(extensionEnabled == true ? Color.green : Color.primary)
                    Text("Turn it on in Safari ▸ Settings ▸ Extensions, and allow it on open.spotify.com and youtube.com when Safari asks.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Open Safari Extension Settings…", action: openSafariSettings)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
            } label: {
                Text("1 · Turn on the extension").font(.headline)
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    if let folder {
                        LabeledContent("Saving to") {
                            Text(SharedFolderSettings.displayName(for: folder))
                                .textSelection(.enabled)
                        }
                    } else {
                        Label("Not chosen yet", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                    if let folderProblem {
                        Text(folderProblem)
                            .font(.callout)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text("Pick a folder in iCloud Drive — or in another cloud drive that lives in ~/Library/CloudStorage, like Dropbox or Google Drive — so your iPhone can open it too. The extension keeps the list there, and Offline Listen writes back what it has downloaded.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button(folder == nil ? "Choose Folder…" : "Choose Another Folder…", action: chooseFolder)
                        if folder != nil {
                            Button("Show in Finder") {
                                if let folder { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
            } label: {
                Text("2 · Choose where the list is saved").font(.headline)
            }

            GroupBox {
                Text("In Offline Listen on your iPhone, open Settings ▸ Shared Download List and choose the same folder. The Download tab then has a Download Shared List button.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
            } label: {
                Text("3 · On your iPhone").font(.headline)
            }
        }
        .padding(22)
        .frame(width: 520)
        .onAppear(perform: refreshExtensionState)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshExtensionState()
            folder = SharedFolderSettings.folderURL
        }
    }

    private var enabledText: String {
        switch extensionEnabled {
        case .some(true): return "The extension is on."
        case .some(false): return "The extension is off."
        case .none: return "Checking whether the extension is on…"
        }
    }

    private func refreshExtensionState() {
        SFSafariExtensionManager.getStateOfSafariExtension(withIdentifier: Self.extensionIdentifier) { state, _ in
            DispatchQueue.main.async {
                extensionEnabled = state?.isEnabled ?? false
            }
        }
    }

    private func openSafariSettings() {
        SFSafariApplication.showPreferencesForExtension(withIdentifier: Self.extensionIdentifier) { _ in }
    }

    private func chooseFolder() {
        folderProblem = nil
        guard SharedFolderSettings.appGroup != nil else {
            folderProblem = "This build has no App Group, so the extension couldn't see the folder. In Xcode, set the same signing team on both targets and build again."
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Use This Folder"
        panel.message = "Choose a folder in iCloud Drive (or another cloud drive) that your iPhone can also open."
        panel.directoryURL = folder ?? SharedFolderSettings.iCloudDrive
        guard panel.runModal() == .OK, let picked = panel.url else { return }
        let chosen = picked.resolvingSymlinksInPath().standardizedFileURL
        guard SharedFolderSettings.isWritableByExtension(chosen) else {
            folderProblem = "“\(chosen.lastPathComponent)” isn't in iCloud Drive or ~/Library/CloudStorage, and those are the only places the extension is allowed to save. Choose a folder inside one of them."
            return
        }
        SharedFolderSettings.folderURL = chosen
        folder = chosen
    }
}
