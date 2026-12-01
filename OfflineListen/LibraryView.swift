import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Identifiable payload so a share sheet can be presented via `.sheet(item:)`.
struct SharePayload: Identifiable {
    let id = UUID()
    let urls: [URL]
}

#if canImport(UIKit)

/// Bridges `UIActivityViewController` (the system share sheet) into SwiftUI so
/// downloaded files can be shared/exported (AirDrop, Files, Messages, …).
struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

#else

/// The Mac's answer to the iOS share sheet.
///
/// `NSSharingServicePicker` is a popover that has to hang off a real view, so it
/// can't simply *be* the sheet the way `UIActivityViewController` can. Instead
/// this presents the small sheet a Mac user expects for "here are some files" —
/// the list, then Reveal in Finder (the thing people actually reach for) and
/// Share…, which anchors the system picker to its own button.
struct ActivityView: View {
    let items: [Any]
    @Environment(\.dismiss) private var dismiss

    private var urls: [URL] { items.compactMap { $0 as? URL } }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(urls.count == 1 ? "Share File" : "Share \(urls.count) Files")
                .font(.headline)

            if !urls.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(urls, id: \.self) { url in
                        Label(url.lastPathComponent, systemImage: "doc")
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .font(.callout)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting(urls)
                    dismiss()
                } label: {
                    Label("Reveal in Finder", systemImage: "folder")
                }
                .disabled(urls.isEmpty)

                SharePickerButton(items: items)
                    .disabled(items.isEmpty)

                Spacer()

                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(minWidth: 380)
    }
}

/// A Share… button that opens `NSSharingServicePicker` anchored to itself.
/// It has to be an AppKit button because the picker needs a concrete view and
/// bounds to point its popover at, which SwiftUI won't hand out.
private struct SharePickerButton: NSViewRepresentable {
    let items: [Any]

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(title: "Share…", target: context.coordinator,
                              action: #selector(Coordinator.present(_:)))
        button.bezelStyle = .rounded
        context.coordinator.items = items
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.items = items
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject {
        var items: [Any] = []

        @objc func present(_ sender: NSButton) {
            guard !items.isEmpty else { return }
            NSSharingServicePicker(items: items)
                .show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        }
    }
}

#endif

/// Manual metadata editor: edit the track title and artist by hand (handy when
/// AI Organize doesn't get it quite right), with a Reset that restores the
/// original download title.
struct EditMetadataView: View {
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.dismiss) private var dismiss

    let track: Track
    @State private var title: String
    @State private var artist: String

    init(track: Track) {
        self.track = track
        _title = State(initialValue: track.title)
        // "Unknown" is the placeholder default; show it as empty so the field
        // invites a real artist rather than reading like a value.
        let current = track.artist
        _artist = State(initialValue: current.lowercased() == "unknown" ? "" : current)
    }

    /// The title to reset to: the recorded download title, or the current one if
    /// it was never changed.
    private var original: String { track.originalTitle ?? track.title }

    var body: some View {
        NavigationStack {
            Form {
                Section("Title") {
                    TextField("Title", text: $title, axis: .vertical)
                }
                Section("Artist") {
                    TextField("Artist", text: $artist)
                        .textInputAutocapitalization(.words)
                }
                Section {
                    Button("Reset to Original Title") { title = original }
                        .disabled(title == original)
                } footer: {
                    Text("Original: \(original)")
                }
            }
            .navigationTitle("Edit Metadata")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        library.editMetadata(track, title: title, artist: artist)
                        dismiss()
                    }
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

/// Presents the metadata editor for the bound track via `.sheet(item:)`.
struct EditMetadataSheet: ViewModifier {
    @Binding var track: Track?

    func body(content: Content) -> some View {
        content.sheet(item: $track) { track in
            EditMetadataView(track: track)
        }
    }
}

extension View {
    func editMetadataSheet(for track: Binding<Track?>) -> some View {
        modifier(EditMetadataSheet(track: track))
    }
}

/// Shared confirmation for "Break Chapters into Playlist": lets the user choose
/// whether to delete the original track once the per-chapter slices are made.
struct BreakChaptersConfirm: ViewModifier {
    @EnvironmentObject private var library: LibraryStore
    @Binding var track: Track?

    func body(content: Content) -> some View {
        content.confirmationDialog(
            "Break into Playlist",
            isPresented: isPresented,
            titleVisibility: .visible,
            presenting: track
        ) { track in
            Button("Split & Delete Original", role: .destructive) {
                library.breakChaptersIntoPlaylist(track, deleteOriginal: true)
            }
            Button("Split & Keep Original") {
                library.breakChaptersIntoPlaylist(track, deleteOriginal: false)
            }
            Button("Cancel", role: .cancel) {}
        } message: { track in
            Text("Splits “\(track.title)” into \(track.chapters.count) chapter tracks in a new playlist folder.")
        }
    }

    private var isPresented: Binding<Bool> {
        Binding(
            get: { track != nil },
            set: { if !$0 { track = nil } }
        )
    }
}

/// Shared confirmation for deleting a folder. A folder has always been just a
/// grouping — deleting one left its tracks in the library — but a folder that
/// *is* an album is usually meant to go with its songs, and quietly picking
/// either reading is wrong half the time. So it asks, naming the count, and
/// the destructive option is never the one you get by accident.
struct DeleteFolderConfirm: ViewModifier {
    @EnvironmentObject private var library: LibraryStore
    @Binding var folder: Folder?

    func body(content: Content) -> some View {
        content.confirmationDialog(
            "Delete Folder",
            isPresented: isPresented,
            titleVisibility: .visible,
            presenting: folder
        ) { folder in
            let count = library.containedTrackCount(of: folder.id)
            if count > 0 {
                // Only this one is red: it's the one that loses files.
                Button("Delete Folder & \(count) Track\(count == 1 ? "" : "s")", role: .destructive) {
                    library.deleteFolder(folder, deletingTracks: true)
                }
                Button("Delete Folder Only") {
                    library.deleteFolder(folder)
                }
            } else {
                Button("Delete Folder", role: .destructive) {
                    library.deleteFolder(folder)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { folder in
            let count = library.containedTrackCount(of: folder.id)
            if count == 0 {
                Text("“\(folder.name)” is empty.")
            } else {
                Text("“\(folder.name)” holds \(count) track\(count == 1 ? "" : "s"). Deleting the folder on its own leaves them in your library; deleting them too removes the files for good.")
            }
        }
    }

    private var isPresented: Binding<Bool> {
        Binding(
            get: { folder != nil },
            set: { if !$0 { folder = nil } }
        )
    }
}

extension View {
    func breakChaptersConfirm(for track: Binding<Track?>) -> some View {
        modifier(BreakChaptersConfirm(track: track))
    }

    func deleteFolderConfirm(for folder: Binding<Folder?>) -> some View {
        modifier(DeleteFolderConfirm(folder: folder))
    }
}

/// Navigation targets reachable from the library list.
enum LibraryRoute: Hashable {
    case folder(UUID)
    /// The optional "Synced" grouping row (Settings ▸ Local Sync): every
    /// folder mirroring a sync folder, collected in one place.
    case synced
    case archived
    /// An album's artist, as their live discography — the button at the foot
    /// of an album folder. Carries the name because that's all a library
    /// folder knows about them; Spotify resolves it.
    case discography(String)
}

/// The Library's top-level sections, in the order their tabs sit across the
/// top of the screen. Each one used to be a row you pushed into (or, for
/// **All**, the flat list that sat under the folders) — as tabs they're all
/// one tap from each other instead of one tap and a back button.
///
/// **Recent** used to be one of them; it's a tab of the app's own now, beside
/// the Library. **Watch** is a view of its own, behind a long press on the
/// Library's tab-bar icon (see `RootView`).
enum LibraryTab: String, CaseIterable, Identifiable {
    case folders
    /// Fifty songs picked at random, dealt afresh each time you come to it.
    case random
    /// Every active track, filed or not — the full flat view of the library.
    case all

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .folders: return "Folders"
        case .random: return "Random"
        case .all: return "All"
        }
    }
}

struct LibraryView: View {
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var playback: PlaybackManager
    /// Told where the Library is as that changes, so a track starting here
    /// can be traced back to it — and asks the Library to go back there when
    /// the Player is swiped away.
    @EnvironmentObject private var router: AppRouter

    /// Called after a track starts playing so the parent can open the Player.
    let onPlay: () -> Void

    @State private var editMode: EditMode = .inactive
    @State private var selection = Set<Track.ID>()
    @State private var share: SharePayload?
    @State private var filter: LibraryFilter = .all
    @State private var path: [LibraryRoute] = []
    /// Which section is showing. **Folders** leads: the library's own shape is
    /// what you come to it for — the records and mixtapes you filed — and what
    /// you were just listening to is one tab away (and already on the mini
    /// player).
    @State private var tab: LibraryTab = .folders
    /// Which library is showing — audio (the tabs) or video (the thumbnail
    /// grid). Kept between launches: someone who comes here for films comes
    /// back for them.
    @AppStorage("libraryMedia") private var media: LibraryMedia = .audio
    /// The **Random** tab's hand, by track id. Held here rather than in the
    /// tab's own view so that it survives the tab being switched away from —
    /// it is dealt again on each *visit*, not each time SwiftUI rebuilds it.
    @State private var randomPicks: [UUID] = []
    /// Set when going back to the Random tab from the Player, so arriving on
    /// it doesn't deal a new hand over the one that's playing.
    @State private var keepRandomPicks = false

    @State private var showNewFolder = false
    @State private var newFolderName = ""
    @State private var renamingFolder: Folder?
    @State private var renameText = ""
    /// The folder a swipe-Delete is asking about (see `DeleteFolderConfirm`).
    @State private var deletingFolder: Folder?
    @State private var editingTrack: Track?
    @State private var chapterContext: ChapterContext?
    @State private var splittingTrack: Track?
    /// The artist a track's **View Discography** asked for.
    @State private var discographyRequest: DiscographyRequest?
    /// The track **Find Alternative** was asked for.
    @State private var alternativeRequest: AlternativeRequest?

    /// What's in the search field.
    @State private var searchText = ""
    /// What the list is actually showing results for — `searchText` after a
    /// short debounce, so a burst of typing rebuilds the list once instead of
    /// once per keystroke.
    @State private var query = ""

    /// The **All** tab shows every active audio track, filed or not — the
    /// Folders tab is one way in, this list is the full flat view. Videos are
    /// the video library's.
    private var filteredTracks: [Track] {
        library.activeTracks.filter { !$0.isVideo && filter.matches($0) }
    }

    private var isSearching: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Nothing downloaded and nothing filed: the one state that replaces the
    /// tabs with a welcome rather than showing five empty sections.
    private var isEmptyLibrary: Bool {
        library.tracks.isEmpty && library.folders.isEmpty
    }

    /// Search answers inside the library showing — the videos in the video
    /// library, and in the audio one the media-type filter too, so a search
    /// inside "Podcasts" stays inside podcasts.
    private var trackResults: [Track] {
        library.searchTracks(matching: query).filter { track in
            media == .video ? track.isVideo : (!track.isVideo && filter.matches(track))
        }
    }

    /// Folders belong to the audio library's tabs, so only it finds them.
    private var folderResults: [Folder] {
        media == .video ? [] : library.searchFolders(matching: query)
    }

    /// Wraps `path` to reject a consecutive-duplicate push synchronously, before
    /// the stack animates a second copy of the same screen. (Some destinations
    /// trigger a spurious double-append; none of these routes is ever
    /// legitimately pushed twice in a row.)
    private var dedupedPath: Binding<[LibraryRoute]> {
        Binding(
            get: { path },
            set: { newValue in
                if newValue.count >= 2, newValue[newValue.count - 1] == newValue[newValue.count - 2] {
                    path = Array(newValue.dropLast())
                } else {
                    path = newValue
                }
            }
        )
    }

    var body: some View {
        NavigationStack(path: dedupedPath) {
            VStack(spacing: 0) {
                if isEmptyLibrary {
                    ContentUnavailableViewCompat(
                        title: "Your library is empty",
                        systemImage: "music.note.list",
                        description: "Downloaded tracks appear here, ready to play offline."
                    )
                    .frame(maxHeight: .infinity)
                } else if isSearching {
                    // Search answers across the whole library, so the tabs step
                    // aside rather than claim the results belong to one of them.
                    searchList
                } else if media == .video {
                    VideoLibraryView(onPlay: onPlay)
                } else {
                    tabBar
                    // Greedy so an empty section's placeholder centers in the
                    // room below the tabs rather than clinging to them.
                    tabContent
                        .frame(maxHeight: .infinity)
                }
            }
            // No title — the tabs say where you are, and the height they'd
            // otherwise share goes to the list.
            .navigationBarTitleDisplayMode(.inline)
            #if os(macOS)
            .searchable(text: $searchText, prompt: "Search titles and artists")
            #else
            .searchable(text: $searchText,
                        placement: .navigationBarDrawer(displayMode: .automatic),
                        prompt: "Search titles and artists")
            #endif
            // Debounce: each keystroke cancels the pending pass, so the list is
            // rebuilt once the typing pauses rather than mid-word. Clearing the
            // field takes effect at once — there's nothing to wait for.
            .task(id: searchText) {
                if !searchText.isEmpty {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    guard !Task.isCancelled else { return }
                }
                query = searchText
            }
            .toolbar { toolbarContent }
            .editModeEnvironment($editMode)
            // Selection belongs to the tracks in All (and in a search's
            // results); carrying it anywhere else would leave a Done button
            // over a list it can't act on — or no Done button at all.
            .onChange(of: tab) { newTab in
                if editMode.isEditing { endEditing() }
                if newTab == .random {
                    if keepRandomPicks { keepRandomPicks = false } else { dealRandom() }
                }
                notePlace()
            }
            .onChange(of: path) { _ in notePlace() }
            .onChange(of: media) { _ in
                if editMode.isEditing { endEditing() }
                notePlace()
            }
            .onChange(of: query) { _ in notePlace() }
            .onChange(of: randomPicks) { _ in notePlace() }
            // A visit — the Library picked from the tab bar — deals the Random
            // tab a new hand. Going back to it from the Player isn't one.
            .onChange(of: router.libraryVisits) { _ in
                if tab == .random { dealRandom() }
            }
            .onChange(of: router.pendingLibraryPlace) { _ in goBackToPendingPlace() }
            .onAppear {
                notePlace()
                goBackToPendingPlace()
            }
            .onChange(of: isSearching) { _ in
                if editMode.isEditing { endEditing() }
            }
            .sheet(item: $share) { payload in
                ActivityView(items: payload.urls)
            }
            .sheet(item: $chapterContext) { context in
                ChapterListView(track: context.track, queue: context.queue, onPlay: onPlay)
            }
            .navigationDestination(for: LibraryRoute.self) { route in
                switch route {
                case .folder(let id):
                    FolderDetailView(folderID: id, onPlay: onPlay, share: $share)
                case .synced:
                    SyncedFoldersView()
                case .archived:
                    ArchivedTracksView(onPlay: onPlay, share: $share)
                case .discography(let artist):
                    LibraryDiscographyView(artistName: artist)
                }
            }
            .alert("New Folder", isPresented: $showNewFolder) {
                TextField("Folder name", text: $newFolderName)
                Button("Create") {
                    library.createFolder(named: newFolderName)
                    newFolderName = ""
                }
                Button("Cancel", role: .cancel) { newFolderName = "" }
            }
            .alert("Rename Folder", isPresented: renameAlertPresented, presenting: renamingFolder) { folder in
                TextField("Folder name", text: $renameText)
                Button("Rename") { library.renameFolder(folder, to: renameText) }
                Button("Cancel", role: .cancel) {}
            }
            .editMetadataSheet(for: $editingTrack)
            .breakChaptersConfirm(for: $splittingTrack)
            .deleteFolderConfirm(for: $deletingFolder)
            .discographySheet(for: $discographyRequest)
            .findAlternativeSheet(for: $alternativeRequest)
        }
    }

    private var renameAlertPresented: Binding<Bool> {
        Binding(
            get: { renamingFolder != nil },
            set: { if !$0 { renamingFolder = nil } }
        )
    }

    /// Search replaces the whole list rather than filtering it in place, so
    /// matching *folders* can lead the results before the matching tracks.
    private var searchList: some View {
        // Resolved once per render pass, not once per row: `row(for:in:)` takes
        // the whole result list as the playback queue, and recomputing the
        // search for every row it built made the list quadratic in its own size.
        let matchedTracks = trackResults
        let matchedFolders = folderResults
        return List(selection: $selection) {
            if !matchedFolders.isEmpty && !editMode.isEditing {
                Section {
                    ForEach(matchedFolders) { folder in
                        folderRow(folder)
                    }
                } header: {
                    Text("Folders")
                }
            }
            Section {
                ForEach(matchedTracks) { track in
                    // Results wear their covers, where the flat list doesn't: a
                    // list you scroll for a title reads fastest as text, but a
                    // handful of answers to "where is that record?" is picked
                    // out fastest by the sleeve — the same reason Recent shows
                    // them.
                    row(for: track, in: matchedTracks, showsArtwork: true)
                }
                if matchedTracks.isEmpty {
                    Text("No tracks match “\(query)”")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Tracks")
            }
        }
        .listStyle(.plain)
        .miniPlayerClearance()
    }

    /// The section tabs across the top. Shown only while the Library is a list:
    /// the Folders tab in its **covers** view gives the grid the whole screen,
    /// and switching the view back to the list brings the tabs back. Hidden
    /// too while selecting tracks for bulk actions — that's a mode you leave by
    /// finishing it, not by wandering off into another section.
    private var showsTabBar: Bool {
        !editMode.isEditing && !(tab == .folders && library.folderViewMode == .cover)
    }

    @ViewBuilder
    private var tabBar: some View {
        if showsTabBar {
            Picker("Section", selection: $tab) {
                ForEach(LibraryTab.allCases) { section in
                    Text(section.displayName).tag(section)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.top, 4)
            .padding(.bottom, 6)
        }
    }

    @ViewBuilder
    private var tabContent: some View {
        switch tab {
        case .folders:
            folderList
        case .random:
            RandomTracksView(picks: randomPicks, onDeal: dealRandom,
                             onPlay: onPlay, share: $share)
        case .all:
            trackList
        }
    }

    /// The **Folders** tab: user folders, then the optional "Synced" grouping
    /// and the Archive pinned beneath them — as one list, or as covers (see
    /// `folderCoverList`), whichever the tab's view picker is set to.
    @ViewBuilder
    private var folderList: some View {
        let showsSynced = library.groupSyncedFolders && !library.syncedRootFolders.isEmpty
        let showsArchive = !library.archivedTracks.isEmpty || !library.archivedFolders.isEmpty
        if library.displayedFolders.isEmpty && !showsSynced && !showsArchive {
            ContentUnavailableViewCompat(
                title: "No folders yet",
                systemImage: "folder",
                description: "Make one with the folder button above, then touch and hold a track and choose Move to Folder."
            )
            .frame(maxHeight: .infinity)
        } else if library.folderViewMode == .cover {
            folderCoverList(showsSynced: showsSynced, showsArchive: showsArchive)
        } else {
            List {
                // Drag-to-reorder (touch and hold a row) only makes sense in
                // User Order; by-name order is computed and can't be permuted.
                if library.folderSort == .userOrder {
                    ForEach(library.displayedFolders) { folder in
                        folderRow(folder)
                    }
                    .onMove { source, destination in
                        library.moveFolders(fromOffsets: source, toOffset: destination)
                    }
                } else {
                    ForEach(library.displayedFolders) { folder in
                        folderRow(folder)
                    }
                }
                // With the grouping on, the synced folders come out of the
                // list above and live behind this one row instead.
                if showsSynced {
                    syncedRow
                }
                if showsArchive {
                    archiveRow
                }
            }
            .listStyle(.plain)
            .miniPlayerClearance()
        }
    }

    /// Cover view: three groups stacked down the screen — the **albums** as a
    /// grid of their sleeves, the **mixtapes** in their banner rows, then the
    /// **plain folders** — each in the sort the tab is set to. It's the same
    /// set of folders the list shows, sorted the same way; only the shape
    /// changes, and the Synced/Archive rows stay pinned beneath it all.
    ///
    /// Drag-to-reorder isn't offered here: User Order is one sequence over all
    /// the folders, and three separate groups can't express a move between
    /// them. Switch back to the list to set the order.
    ///
    /// It is a **`ScrollView`, not a `List`**, and that's what makes the grid
    /// behave. A list's unit of interaction is the *row*: it elects one primary
    /// action per row and owns the long press. A dozen covers inside one row
    /// therefore behaved as one thing — a tap could fire the elected cell as
    /// well as the one you hit (Back landed on album one), and a long press
    /// highlighted the whole row and offered no menu at all. Outside a list,
    /// each cover is its own control again, with its own tap and its own
    /// touch-and-hold menu. The cost is swipe actions, which are a list's to
    /// give — so the rows here carry Rename, Archive and Delete **in the menu**
    /// instead, and nothing is out of reach.
    private func folderCoverList(showsSynced: Bool, showsArchive: Bool) -> some View {
        let folders = library.displayedFolders
        let albums = folders.filter { library.isAlbumFolder($0) }
        let mixtapes = folders.filter { $0.isMixtape }
        let plain = folders.filter { !$0.isMixtape && !library.isAlbumFolder($0) }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                if !albums.isEmpty {
                    coverSection("Albums") { albumGrid(albums) }
                }
                if !mixtapes.isEmpty {
                    coverSection("Mixtapes") {
                        VStack(spacing: 4) {
                            ForEach(mixtapes) { folder in
                                coverFolderRow(folder)
                            }
                        }
                    }
                }
                if !plain.isEmpty {
                    coverSection("Folders") {
                        VStack(spacing: 0) {
                            ForEach(plain) { folder in
                                coverFolderRow(folder)
                            }
                        }
                    }
                }
                if showsSynced || showsArchive {
                    VStack(spacing: 0) {
                        if showsSynced {
                            coverPinnedRow(icon: "arrow.triangle.2.circlepath",
                                           title: "Synced",
                                           count: library.syncedRootFolders.count,
                                           route: .synced)
                        }
                        if showsArchive {
                            coverPinnedRow(icon: "archivebox.fill",
                                           title: "Archive",
                                           count: library.archivedTracks.count + library.archivedFolders.count,
                                           route: .archived)
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 6)
            .padding(.bottom, 12)
        }
        .miniPlayerClearance()
    }

    /// One titled group of the cover view.
    private func coverSection<Content: View>(_ title: String,
                                             @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            content()
        }
    }

    /// The albums, as covers — each its own button, with its own menu.
    private func albumGrid(_ albums: [Folder]) -> some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 104, maximum: 180), spacing: 12, alignment: .top)],
            alignment: .leading,
            spacing: 14
        ) {
            ForEach(albums) { folder in
                Button {
                    open(.folder(folder.id))
                } label: {
                    AlbumCoverCell(folder: folder, playingHere: isPlaying(in: folder))
                }
                .buttonStyle(.plain)
                .contextMenu {
                    FolderContextMenu(folder: folder, rowActions: rowActions(for: folder))
                }
            }
        }
    }

    /// A mixtape or plain folder in the cover view: the same label the list
    /// draws, as a button, with the swipe actions folded into its menu.
    private func coverFolderRow(_ folder: Folder) -> some View {
        VStack(spacing: 0) {
            Button {
                open(.folder(folder.id))
            } label: {
                HStack(spacing: 8) {
                    FolderRowLabel(folder: folder,
                                   count: library.trackCount(in: folder.id),
                                   playingHere: isPlaying(in: folder))
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                // A `List` insets its own rows; a `VStack` of rows inside a
                // `ScrollView` insets nothing, so a plain folder row stood at
                // just the 4 points its label carries — squeezed between its
                // dividers, while the albums and mixtapes either side of it
                // bring their own height. This is what the Synced and Archive
                // rows below already stand at (their 10, less the label's 4),
                // so all three read as the same row. A mixtape's banner sets
                // its own height and takes none of it.
                .padding(.vertical, folder.isMixtape ? 0 : 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contextMenu {
                FolderContextMenu(folder: folder, rowActions: rowActions(for: folder))
            }
            if !folder.isMixtape {
                Divider()
            }
        }
    }

    /// The Synced / Archive rows at the foot of the cover view — the same two
    /// the list pins beneath its folders.
    private func coverPinnedRow(icon: String, title: String,
                                count: Int, route: LibraryRoute) -> some View {
        VStack(spacing: 0) {
            Divider()
            Button {
                open(route)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: icon)
                        .foregroundStyle(.secondary)
                        .frame(width: 24)
                    Text(title)
                        .font(.body)
                    Spacer()
                    Text("\(count)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    /// What a swipe would have offered, for the views that have no swipe.
    private func rowActions(for folder: Folder) -> FolderRowActions {
        FolderRowActions(
            rename: {
                renameText = folder.name
                renamingFolder = folder
            },
            archive: { library.setFolderArchived(folder, true) },
            delete: { deletingFolder = folder }
        )
    }

    /// Pushes one destination, and refuses to push what's already on top.
    ///
    /// The backstop for the class of bug above: a tap that arrives twice can
    /// only ever land one screen, whatever the list underneath decides to do
    /// with it. (`dedupedPath` catches the same thing on the way *out* of the
    /// navigation stack; this catches it on the way in, where a hand-made push
    /// never passes through that binding.) The line it logs names the stack's
    /// depth, so a Back button that goes somewhere unexpected can be read off
    /// the log rather than guessed at.
    private func open(_ route: LibraryRoute) {
        guard path.last != route else {
            appLog("Library: ignored a repeat push of the same destination.",
                   level: .debug, category: "Library")
            return
        }
        path.append(route)
        appLog("Library: pushed \(route) — the stack is now \(path.count) deep.",
               level: .debug, category: "Library")
    }

    /// The **All** tab: every active track, filed or not — the full flat view
    /// of the library, with the media-type filter pinned above it.
    @ViewBuilder
    private var trackList: some View {
        if library.activeTracks.isEmpty {
            ContentUnavailableViewCompat(
                title: "No tracks yet",
                systemImage: "music.note",
                description: "Everything you download lands here, whether or not it's filed in a folder."
            )
            .frame(maxHeight: .infinity)
        } else {
            // Same reason as `searchList`: one evaluation, shared by every row.
            let listed = filteredTracks
            List(selection: $selection) {
                Section {
                    ForEach(listed) { track in
                        row(for: track, in: listed)
                    }
                    if listed.isEmpty {
                        Text("Nothing in \(filter.displayName)")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    if !editMode.isEditing {
                        filterHeader
                    }
                }
            }
            .listStyle(.plain)
            .miniPlayerClearance()
        }
    }

    /// The media-type filter, sitting where the "Tracks" header used to.
    private var filterHeader: some View {
        Picker("Filter", selection: $filter) {
            ForEach(LibraryFilter.audioCases) { f in
                Text(f.displayName).tag(f)
            }
        }
        .pickerStyle(.segmented)
        .textCase(nil)
        .padding(.vertical, 4)
    }

    /// The audio/video toggle: the Library's music and film glyphs as two
    /// segments, the library showing on a tinted pill in the accent colour.
    ///
    /// Each glyph sits in a fixed segment with room around it, and the pair is
    /// inset from its own edges. Packed tight, as it first was, the music note
    /// ran into the edge of the capsule the toolbar draws around its items.
    /// The pill is tinted rather than solid and the control carries no
    /// background of its own, for the reason `folderViewMenu` gives: the
    /// toolbar already wraps the item in chrome, and a second box would stack
    /// inside it.
    private var mediaToggle: some View {
        HStack(spacing: 2) {
            ForEach(LibraryMedia.allCases) { candidate in
                let selected = media == candidate
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { media = candidate }
                } label: {
                    Image(systemName: candidate.icon)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                        .frame(width: 38, height: 30)
                        .background {
                            if selected {
                                Capsule().fill(Color.accentColor.opacity(0.16))
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(candidate.displayName) library")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(.horizontal, 4)
    }

    /// List or covers: the Folders tab's own view switch, beside the sort and
    /// New Folder buttons.
    ///
    /// A **menu**, like the sort control it faces — not the segmented picker it
    /// started as. A picker brings its own background, and a toolbar wraps its
    /// item in a button of its own, so the two chromes stacked and the corner
    /// showed a control inside a control. One glyph, one border, and the mode
    /// you're in is the one wearing a checkmark.
    private var folderViewMenu: some View {
        Menu {
            Picker("Folder View", selection: $library.folderViewMode) {
                ForEach(FolderViewMode.allCases) { mode in
                    Label(mode.displayName, systemImage: mode.icon).tag(mode)
                }
            }
        } label: {
            Image(systemName: library.folderViewMode.icon)
        }
        .accessibilityLabel("Folder view — \(library.folderViewMode.displayName)")
    }

    /// Sort the folder list by name or by User Order — the control the
    /// "Folders" header used to carry, now in the toolbar beside New Folder.
    private var folderSortMenu: some View {
        Menu {
            Picker("Sort Folders", selection: $library.folderSort) {
                ForEach(FolderSort.allCases) { sort in
                    Text(sort.displayName).tag(sort)
                }
            }
        } label: {
            Image(systemName: "arrow.up.arrow.down")
        }
        .accessibilityLabel("Sort folders — \(library.folderSort.displayName)")
    }

    /// The optional "Synced" grouping row: a tidier home for the folders that
    /// mirror a sync folder, sitting just above the Archive. Purely visual —
    /// the folders behave exactly as they do when listed inline.
    private var syncedRow: some View {
        NavigationLink(value: LibraryRoute.synced) {
            HStack(spacing: 12) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .foregroundStyle(.secondary)
                    .frame(width: 24)
                Text("Synced")
                    .font(.body)
                Spacer()
                Text("\(library.syncedRootFolders.count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .padding(.vertical, 4)
        }
    }

    /// The Archive: pinned to the bottom of the folder list, with its own icon.
    /// Holds both individually-archived tracks and archived folders.
    private var archiveRow: some View {
        let count = library.archivedTracks.count + library.archivedFolders.count
        return NavigationLink(value: LibraryRoute.archived) {
            HStack(spacing: 12) {
                Image(systemName: "archivebox.fill")
                    .foregroundStyle(.secondary)
                    .frame(width: 24)
                Text("Archive")
                    .font(.body)
                Spacer()
                Text("\(count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .padding(.vertical, 4)
        }
    }

    // MARK: - Folder rows

    /// True when the currently-playing track lives in this folder, so its row
    /// can light up red like the playing track itself.
    private func isPlaying(in folder: Folder) -> Bool {
        guard let id = playback.currentTrack?.id else { return false }
        return library.folder(folder.id, contains: id)
    }

    private func folderRow(_ folder: Folder) -> some View {
        NavigationLink(value: LibraryRoute.folder(folder.id)) {
            FolderRowLabel(folder: folder,
                           count: library.trackCount(in: folder.id),
                           playingHere: isPlaying(in: folder))
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                deletingFolder = folder
            } label: {
                Label("Delete", systemImage: "trash")
            }
            Button {
                renameText = folder.name
                renamingFolder = folder
            } label: {
                Label("Rename", systemImage: "pencil")
            }
            .tint(.orange)
            Button {
                library.setFolderArchived(folder, true)
            } label: {
                Label("Archive", systemImage: "archivebox")
            }
            .tint(.indigo)
        }
        .contextMenu {
            FolderContextMenu(folder: folder)
        }
    }

    // MARK: - Track rows

    /// One track row. `queue` is the list the row belongs to — what playback
    /// continues through after it, and what the chapter sheet advances within.
    @ViewBuilder
    private func row(for track: Track, in queue: [Track],
                     showsArtwork: Bool = true) -> some View {
        let base = TrackRow(
            track: track,
            isCurrent: playback.currentTrack?.id == track.id,
            onShowChapters: { chapterContext = ChapterContext(track: track, queue: queue) },
            showsArtwork: showsArtwork
        )
            .contentShape(Rectangle())
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button(role: .destructive) {
                    library.delete(track)
                } label: {
                    Label("Delete", systemImage: "trash")
                }
                Button {
                    share = SharePayload(urls: [track.fileURL])
                } label: {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
                .tint(.blue)
                Button {
                    library.setArchived(track, true)
                } label: {
                    Label("Archive", systemImage: "archivebox")
                }
                .tint(.indigo)
            }
            .swipeActions(edge: .leading, allowsFullSwipe: false) {
                // Song/podcast classification only applies to audio tracks.
                if !track.isVideo {
                    Button {
                        library.setKind(track, .song)
                    } label: {
                        Label("Song", systemImage: "music.note")
                    }
                    .tint(.gray)
                    Button {
                        library.setKind(track, .podcast)
                    } label: {
                        Label("Podcast", systemImage: "mic.fill")
                    }
                    .tint(.purple)
                }
            }
            .contextMenu {
                Button {
                    editingTrack = track
                } label: {
                    Label("Edit Metadata", systemImage: "pencil")
                }
                Menu {
                    if track.folderID != nil {
                        Button(role: .destructive) {
                            library.removeFromFolder(track)
                        } label: {
                            Label("Remove from Folder", systemImage: "folder.badge.minus")
                        }
                    }
                    ForEach(library.activeFolders) { folder in
                        Button {
                            library.setFolder(track, folder.id)
                        } label: {
                            Label(folder.name, systemImage: "folder")
                        }
                    }
                } label: {
                    Label("Move to Folder", systemImage: "folder")
                }
                CopyToFolderMenu(track: track)
                SyncToLocalButton(track: track)
                SendToWatchButton(track: track)
                ViewDiscographyButton(track: track, request: $discographyRequest)
                FindAlternativeButton(track: track, request: $alternativeRequest)
                AIOrganizeButton(track: track)
                GetAlbumArtButton(track: track)
                GetSubtitlesButton(track: track)
                ConvertFormatButton(track: track)
                if track.hasChapters {
                    Button {
                        splittingTrack = track
                    } label: {
                        Label("Break Chapters into Playlist", systemImage: "list.bullet.indent")
                    }
                }
                TrackSourceButtons(track: track)
            }

        if editMode.isEditing {
            base
        } else {
            base.onTapGesture {
                playback.play(track, in: queue)
                onPlay()
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        if editMode.isEditing {
            ToolbarItem(placement: .navigationBarLeading) {
                Menu {
                    Button {
                        shareSelected()
                    } label: {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                    Button {
                        archiveSelected()
                    } label: {
                        Label("Archive", systemImage: "archivebox")
                    }
                    Menu {
                        Button(role: .destructive) {
                            removeSelectedFromFolders()
                        } label: {
                            Label("Remove from Folder", systemImage: "folder.badge.minus")
                        }
                        ForEach(library.activeFolders) { folder in
                            Button(folder.name) {
                                moveSelected(to: folder.id)
                            }
                        }
                    } label: {
                        Label("Move to Folder", systemImage: "folder")
                    }
                    Button(role: .destructive) {
                        deleteSelected()
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                } label: {
                    Label("Actions", systemImage: "ellipsis.circle")
                }
                .disabled(selection.isEmpty)
            }
        }

        // Audio or video, in the top-left corner — which library this is,
        // and so the first thing on the screen. Nothing to switch between on
        // an empty library.
        if !isEmptyLibrary && !editMode.isEditing {
            ToolbarItem(placement: .navigationBarLeading) {
                mediaToggle
            }
        }

        // Each tab brings its own actions: the folder controls where the folders
        // are, Select where the tracks are — in the All tab, and in a search's
        // results, which are tracks too. (Random carries its own — Shuffle —
        // from the view itself.)
        ToolbarItemGroup(placement: .navigationBarTrailing) {
            // New Folder also has to survive the empty-library welcome, which
            // stands in for the tabs — otherwise a fresh install has no way to
            // make its first folder at all.
            if (isEmptyLibrary || (media == .audio && tab == .folders)) && !isSearching && !editMode.isEditing {
                if !isEmptyLibrary {
                    // The view switch sat in the top-left corner until the
                    // audio/video toggle took it; it joins the other folder
                    // controls here.
                    folderViewMenu
                    folderSortMenu
                }
                Button {
                    newFolderName = ""
                    showNewFolder = true
                } label: {
                    Label("New Folder", systemImage: "folder.badge.plus")
                }
            }
            // `editMode.isEditing` is in the condition rather than implied by
            // the other two: leaving All (or clearing a search) drops Done for
            // the render before `onChange` closes edit mode, and a Done button
            // that blinks out is worse than one that lingers a frame.
            if (media == .audio && tab == .all) || isSearching || editMode.isEditing {
                Button(editMode.isEditing ? "Done" : "Select") {
                    withAnimation {
                        if editMode.isEditing {
                            editMode = .inactive
                            selection.removeAll()
                        } else {
                            editMode = .active
                        }
                    }
                }
                .disabled(library.activeTracks.isEmpty && !editMode.isEditing)
            }
        }
    }

    private func selectedTracks() -> [Track] {
        library.tracks.filter { selection.contains($0.id) }
    }

    private func shareSelected() {
        let urls = selectedTracks().map { $0.fileURL }
        guard !urls.isEmpty else { return }
        share = SharePayload(urls: urls)
    }

    private func archiveSelected() {
        for track in selectedTracks() {
            library.setArchived(track, true)
        }
        endEditing()
    }

    private func moveSelected(to folderID: UUID) {
        for track in selectedTracks() {
            library.setFolder(track, folderID)
        }
        endEditing()
    }

    private func removeSelectedFromFolders() {
        for track in selectedTracks() {
            library.removeFromFolder(track)
        }
        endEditing()
    }

    private func deleteSelected() {
        for track in selectedTracks() {
            library.delete(track)
        }
        endEditing()
    }

    private func endEditing() {
        selection.removeAll()
        withAnimation { editMode = .inactive }
    }

    /// Deals the Random tab a fresh hand.
    private func dealRandom() {
        randomPicks = library.randomSongs(count: LibraryStore.randomListSize).map(\.id)
    }

    /// Tells the router where the Library is, for a track that starts here to
    /// remember. Cheap — the router holds it in a plain property.
    private func notePlace() {
        router.libraryPlace = LibraryPlace(media: media, tab: tab, path: path, query: query,
                                           randomPicks: tab == .random ? randomPicks : [])
    }

    /// Goes back to where the playing track was started, when the Player asks:
    /// the section, the screens that were pushed over it, the search it was
    /// answering — and, for the Random tab, the hand it was dealt from, which
    /// a visit since may have replaced.
    private func goBackToPendingPlace() {
        guard let place = router.pendingLibraryPlace else { return }
        router.pendingLibraryPlace = nil
        if editMode.isEditing { endEditing() }
        if place.tab == .random {
            if tab != .random { keepRandomPicks = true }
            if !place.randomPicks.isEmpty { randomPicks = place.randomPicks }
        }
        media = place.media
        tab = place.tab
        searchText = place.query
        query = place.query
        // A folder deleted since is no longer anywhere to go back to; the
        // screens above it went with it.
        let folderIDs = Set(library.folders.map(\.id))
        path = Array(place.path.prefix(while: { route in
            if case .folder(let id) = route { return folderIDs.contains(id) }
            return true
        }))
    }
}

/// The "Synced" grouping screen (Settings ▸ Local Sync ▸ Group synced folders):
/// the folders that mirror a sync folder, gathered out of the main folder list
/// so it reads as the user's own. Nothing here is a different kind of folder —
/// the rows carry the same swipe actions and touch-and-hold menu they'd have
/// inline — and turning the grouping off puts them straight back.
struct SyncedFoldersView: View {
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var playback: PlaybackManager

    @State private var renamingFolder: Folder?
    @State private var renameText = ""
    /// The folder a swipe-Delete is asking about (see `DeleteFolderConfirm`).
    @State private var deletingFolder: Folder?

    private var folders: [Folder] { library.syncedRootFolders }

    var body: some View {
        Group {
            if folders.isEmpty {
                ContentUnavailableViewCompat(
                    title: "Nothing synced",
                    systemImage: "arrow.triangle.2.circlepath",
                    description: "Folders that mirror a sync folder appear here. Touch and hold a folder and choose Sync to Local to add one."
                )
            } else {
                List {
                    ForEach(folders) { folder in
                        folderRow(folder)
                    }
                }
                .listStyle(.plain)
                .miniPlayerClearance()
            }
        }
        .navigationTitle("Synced")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Rename Folder", isPresented: renameAlertPresented, presenting: renamingFolder) { folder in
            TextField("Folder name", text: $renameText)
            Button("Rename") { library.renameFolder(folder, to: renameText) }
            Button("Cancel", role: .cancel) {}
        }
        .deleteFolderConfirm(for: $deletingFolder)
    }

    private var renameAlertPresented: Binding<Bool> {
        Binding(
            get: { renamingFolder != nil },
            set: { if !$0 { renamingFolder = nil } }
        )
    }

    private func isPlaying(in folder: Folder) -> Bool {
        guard let id = playback.currentTrack?.id else { return false }
        return library.folder(folder.id, contains: id)
    }

    private func folderRow(_ folder: Folder) -> some View {
        NavigationLink(value: LibraryRoute.folder(folder.id)) {
            FolderRowLabel(folder: folder,
                           count: library.trackCount(in: folder.id),
                           playingHere: isPlaying(in: folder))
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                deletingFolder = folder
            } label: {
                Label("Delete", systemImage: "trash")
            }
            Button {
                renameText = folder.name
                renamingFolder = folder
            } label: {
                Label("Rename", systemImage: "pencil")
            }
            .tint(.orange)
            Button {
                library.setFolderArchived(folder, true)
            } label: {
                Label("Archive", systemImage: "archivebox")
            }
            .tint(.indigo)
        }
        .contextMenu {
            FolderContextMenu(folder: folder)
        }
    }
}

/// The Archive: archived folders (each openable to play its tracks) above
/// individually-archived tracks. Swipe to unarchive, share, or delete.
struct ArchivedTracksView: View {
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var playback: PlaybackManager

    let onPlay: () -> Void
    @Binding var share: SharePayload?

    @State private var chapterContext: ChapterContext?
    /// The folder a swipe-Delete is asking about (see `DeleteFolderConfirm`).
    @State private var deletingFolder: Folder?

    private var isEmpty: Bool {
        library.archivedTracks.isEmpty && library.archivedFolders.isEmpty
    }

    var body: some View {
        Group {
            if isEmpty {
                ContentUnavailableViewCompat(
                    title: "Nothing archived",
                    systemImage: "archivebox",
                    description: "Swipe a track or folder in your library and tap Archive to move it here."
                )
            } else {
                List {
                    if !library.archivedFolders.isEmpty {
                        Section("Folders") {
                            ForEach(library.archivedFolders) { folder in
                                archivedFolderRow(folder)
                            }
                        }
                    }
                    if !library.archivedTracks.isEmpty {
                        Section("Tracks") {
                            ForEach(library.archivedTracks) { track in
                                trackRow(track)
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .miniPlayerClearance()
            }
        }
        .navigationTitle("Archive")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $chapterContext) { context in
            ChapterListView(track: context.track, queue: context.queue, onPlay: onPlay)
        }
        .deleteFolderConfirm(for: $deletingFolder)
    }

    private func archivedFolderRow(_ folder: Folder) -> some View {
        NavigationLink(value: LibraryRoute.folder(folder.id)) {
            FolderRowLabel(folder: folder, count: library.trackCount(in: folder.id))
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                deletingFolder = folder
            } label: {
                Label("Delete", systemImage: "trash")
            }
            Button {
                library.setFolderArchived(folder, false)
            } label: {
                Label("Unarchive", systemImage: "tray.and.arrow.up")
            }
            .tint(.indigo)
        }
    }

    private func trackRow(_ track: Track) -> some View {
        TrackRow(
            track: track,
            isCurrent: playback.currentTrack?.id == track.id,
            onShowChapters: { chapterContext = ChapterContext(track: track, queue: library.archivedTracks) }
        )
            .contentShape(Rectangle())
            .onTapGesture {
                playback.play(track, in: library.archivedTracks)
                onPlay()
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button(role: .destructive) {
                    library.delete(track)
                } label: {
                    Label("Delete", systemImage: "trash")
                }
                Button {
                    share = SharePayload(urls: [track.fileURL])
                } label: {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
                .tint(.blue)
                Button {
                    library.setArchived(track, false)
                } label: {
                    Label("Unarchive", systemImage: "tray.and.arrow.up")
                }
                .tint(.indigo)
            }
    }
}

struct TrackRow: View {
    let track: Track
    let isCurrent: Bool
    /// When set and the track has chapters, a tappable arrow appears after the
    /// title that opens the chapter list (instead of playing the track).
    var onShowChapters: (() -> Void)? = nil
    /// Replaces the trailing duration with something list-specific — the
    /// Recent folder shows when the track was played there instead.
    var trailingDetail: String? = nil
    /// Draws the track's **album art** in the glyph's place when it has any.
    /// On by default — every list: All, Random, a folder, the Archive, as well
    /// as Recent and search results, which had it first. It used to be opt-in,
    /// on the theory that a list scanned for a title reads fastest as text; in
    /// practice a sleeve is what a track is recognised by wherever it's
    /// listed, and a row without one keeps its glyph in the same 38-point
    /// slot, so the titles still line up. Drawn from `TrackArtwork.thumbnail`,
    /// never the full decode — a cover is stored at the size it arrived and
    /// this slot is 38 points wide.
    var showsArtwork: Bool = true

    private var progress: Double {
        track.duration > 0 ? min(track.lastPosition / track.duration, 1) : 0
    }

    private var iconName: String {
        if track.isVideo { return "film" }
        return track.kind == .podcast ? "mic.fill" : "music.note"
    }

    /// Red marks the currently-playing track; everything else is neutral.
    ///
    /// A green glyph used to flag a track nobody had listened to yet, which
    /// was the Inbox's set. That list is now a log of what was recently
    /// *added* and keeps its tracks after they're played, so the colour had
    /// nothing left to pick out.
    private var iconColor: Color {
        isCurrent ? .accentColor : .secondary
    }

    /// Podcasts and videos resume, so they show a progress bar; songs don't.
    private var showsProgress: Bool {
        track.remembersPosition
    }

    var body: some View {
        HStack(spacing: 12) {
            leading

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(track.title)
                        .font(.body)
                        .lineLimit(1)
                    // Synced tracks live in the local sync folder; the badge
                    // marks them wherever they're listed.
                    if track.isSynced {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }

                if showsProgress {
                    ProgressView(value: progress)
                        .tint(.accentColor)
                    if track.duration > 0 {
                        Text("\(track.lastPosition.asPlaybackTime) / \(track.duration.asPlaybackTime)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                } else if let artist = track.namedArtist {
                    Text(artist)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            if let onShowChapters, track.hasChapters {
                chapterButton(onShowChapters)
            }

            Spacer()

            if let trailingDetail {
                Text(trailingDetail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if !showsProgress, track.duration > 0 {
                Text(track.duration.asPlaybackTime)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .padding(.vertical, 4)
    }

    /// The row's leading mark: the cover, where one is asked for and there is
    /// one, otherwise the media glyph. The artwork takes the same slot at a
    /// size that reads as a sleeve, and the playing colour the glyph carries
    /// moves to a small dot on its corner, so nothing is lost by showing a
    /// picture instead.
    @ViewBuilder
    private var leading: some View {
        if showsArtwork, let cover = TrackArtwork.thumbnail(for: track) {
            Image(platformImage: cover)
                .resizable()
                .scaledToFill()
                .frame(width: 38, height: 38)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                .overlay(alignment: .bottomTrailing) {
                    if isCurrent {
                        Circle()
                            .fill(iconColor)
                            .frame(width: 9, height: 9)
                            .overlay(Circle().strokeBorder(.background, lineWidth: 1.5))
                            .offset(x: 3, y: 3)
                    }
                }
        } else {
            Image(systemName: iconName)
                .foregroundStyle(iconColor)
                .frame(width: showsArtwork ? 38 : 24)
        }
    }

    /// The chapter-list affordance: a chevron set off by a left border so it
    /// reads as a button distinct from the row's tap-to-play, echoing the
    /// disclosure arrow folders show.
    private func chapterButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .padding(.leading, 12)
                .padding(.vertical, 2)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(Color.secondary.opacity(0.3))
                        .frame(width: 1)
                        .padding(.vertical, 2)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// A sheet listing a track's chapters; tapping one starts the track at that
/// marker. Carries the queue the track would normally play within so autoplay
/// continues correctly afterwards.
struct ChapterListView: View {
    @EnvironmentObject private var playback: PlaybackManager
    @Environment(\.dismiss) private var dismiss

    let track: Track
    let queue: [Track]
    let onPlay: () -> Void

    private var isCurrentTrack: Bool {
        playback.currentTrack?.id == track.id
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(Array(track.chapters.enumerated()), id: \.element.id) { index, chapter in
                    ChapterRow(
                        progress: playback.progress,
                        chapter: chapter,
                        chapters: track.chapters,
                        index: index,
                        isCurrentTrack: isCurrentTrack
                    ) {
                        playback.play(track, in: queue, startAt: chapter.start)
                        dismiss()
                        onPlay()
                    }
                }
            }
            .listStyle(.plain)
            .navigationTitle(track.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

/// A row in the chapter list. Observes the playback ticker so the chapter the
/// playhead is currently in lights up red (and only while *this* track plays).
private struct ChapterRow: View {
    @ObservedObject var progress: PlaybackProgress
    let chapter: Chapter
    let chapters: [Chapter]
    let index: Int
    let isCurrentTrack: Bool
    let action: () -> Void

    private var isCurrentChapter: Bool {
        isCurrentTrack && chapters.index(at: progress.currentTime) == index
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: isCurrentChapter ? "speaker.wave.2.fill" : "play.circle")
                    .font(.callout)
                    .foregroundStyle(isCurrentChapter ? Color.accentColor : .secondary)
                    .frame(width: 22)
                Text(chapter.title)
                    .font(.body)
                    .foregroundStyle(isCurrentChapter ? Color.accentColor : .primary)
                    .lineLimit(2)
                Spacer()
                Text(chapter.start.asPlaybackTime)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Identifiable bundle so a chapter sheet can be presented via `.sheet(item:)`,
/// carrying both the track and the queue it should play within.
struct ChapterContext: Identifiable {
    let id = UUID()
    let track: Track
    let queue: [Track]
}

/// The three things a folder row offers by **swiping** in a list. A grid has
/// no swipe and neither does the cover view's stack of rows, so those hand
/// them to the touch-and-hold menu instead; the lists pass nothing and keep
/// the menu they always had.
struct FolderRowActions {
    var rename: () -> Void
    var archive: () -> Void
    var delete: () -> Void
}

/// The shared touch-and-hold menu for a folder row: Send to Watch, Sync to
/// Local (when a sync folder is configured), and the conversions — a folder is
/// either plain, a **mixtape** or an **album**, so it offers the two it isn't
/// and Convert to Folder is the way back from either.
struct FolderContextMenu: View {
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var localSync: LocalSyncStore
    @EnvironmentObject private var spotifySettings: SpotifySettingsStore

    let folder: Folder
    /// Supplied by a view with nowhere to swipe (see `FolderRowActions`).
    var rowActions: FolderRowActions? = nil

    var body: some View {
        Button {
            library.sendFolderToWatch(folder)
        } label: {
            Label("Send to Watch", systemImage: "applewatch")
        }
        if !folder.isSynced {
            SyncToLocalMenu { rootID in
                library.syncToLocal(folder, rootID: rootID)
            }
        }
        if folder.isMixtape {
            Button {
                library.convertToFolder(folder)
            } label: {
                Label("Convert to Folder", systemImage: "folder")
            }
        } else if library.isAlbumFolder(folder) {
            Button {
                library.convertAlbumToFolder(folder)
            } label: {
                Label("Convert to Folder", systemImage: "folder")
            }
        } else {
            if !library.hasSubfolders(folder.id) {
                // Mixtapes can't contain folders, so only childless folders convert.
                Button {
                    library.convertToMixtape(folder)
                } label: {
                    Label("Convert to Mixtape", systemImage: "recordingtape")
                }
            }
            // An album takes a square cover and its songs wear it. With
            // Spotify configured the folder is also *identified*: its files'
            // names give the artist and title, and the catalogue gives the
            // running order and the sleeve — two requests, and only for a
            // folder whose name it recognises as a record.
            Button {
                // Both read on the main actor, before the task starts.
                let target = folder
                let client = spotifySettings.client
                let store = library
                Task { await AlbumConversion.convert(target, library: store, client: client) }
            } label: {
                Label("Convert to Album", systemImage: "square.stack")
            }
        }
        if let rowActions {
            Divider()
            Button {
                rowActions.rename()
            } label: {
                Label("Rename", systemImage: "pencil")
            }
            Button {
                rowActions.archive()
            } label: {
                Label("Archive", systemImage: "archivebox")
            }
            Button(role: .destructive) {
                rowActions.delete()
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }
}

/// The "Sync to Local" context-menu entry, root-aware.
///
/// With an **upload location** set (Settings ▸ Local Sync, touch and hold a
/// folder) it is a plain button that sends there — "which of my sync folders?"
/// is a question with the same answer every time, and asking it on every use
/// was the gap that made a designated destination worth having. Only when
/// nothing is designated, and more than one folder is reachable, does it
/// become a submenu; the other folders stay reachable there.
struct SyncToLocalMenu: View {
    @EnvironmentObject private var localSync: LocalSyncStore

    let action: (UUID) -> Void

    var body: some View {
        let roots = localSync.resolvedRoots
        if let upload = localSync.uploadRoot {
            if roots.count == 1 {
                Button {
                    action(upload.id)
                } label: {
                    Label("Sync to Local", systemImage: "arrow.triangle.2.circlepath")
                }
            } else {
                // The upload location leads and is the whole-row tap; the
                // others are still there, one level in.
                Menu {
                    Button("\(upload.name) (Uploads)") { action(upload.id) }
                    Divider()
                    ForEach(roots.filter { $0.id != upload.id }) { root in
                        Button(root.name) { action(root.id) }
                    }
                } label: {
                    Label("Sync to Local", systemImage: "arrow.triangle.2.circlepath")
                }
            }
        } else if roots.count == 1, let only = roots.first {
            Button {
                action(only.id)
            } label: {
                Label("Sync to Local", systemImage: "arrow.triangle.2.circlepath")
            }
        } else if roots.count > 1 {
            Menu {
                ForEach(roots) { root in
                    Button(root.name) { action(root.id) }
                }
            } label: {
                Label("Sync to Local", systemImage: "arrow.triangle.2.circlepath")
            }
        }
    }
}

/// A context-menu entry that moves a track's file into a sync folder. Shows
/// itself only when a sync folder is reachable and the track isn't already
/// synced. Safe to drop into any track's `contextMenu`.
struct SyncToLocalButton: View {
    @EnvironmentObject private var library: LibraryStore

    let track: Track

    var body: some View {
        if !track.isSynced {
            SyncToLocalMenu { rootID in
                library.syncToLocal(track, rootID: rootID)
            }
        }
    }
}

/// A context-menu button that pushes a track to (or pulls it from) the Apple
/// Watch. Audio only — video isn't supported on the watch. The label toggles
/// with the track's current state. Safe to drop into any track's `contextMenu`.
struct SendToWatchButton: View {
    @EnvironmentObject private var library: LibraryStore
    let track: Track

    var body: some View {
        if !track.isVideo {
            if library.isOnWatch(track) {
                Button {
                    library.removeFromWatch(track)
                } label: {
                    Label("Remove from Watch", systemImage: "applewatch.slash")
                }
            } else {
                Button {
                    library.sendToWatch(track)
                } label: {
                    Label("Send to Watch", systemImage: "applewatch")
                }
            }
        }
    }
}

/// An artist whose discography a screen has been asked to show, so it can be
/// presented via `.sheet(item:)`.
struct DiscographyRequest: Identifiable {
    let id = UUID()
    let artist: String
}

/// Presents the artist's catalogue for the bound request. A sheet rather than
/// a push, because every list that offers it (the Inbox, Recent, a folder, a
/// search) is somewhere different in the navigation stack — and looking an
/// artist up from a song is a lookaside, not a place you were heading.
struct DiscographySheet: ViewModifier {
    @Binding var request: DiscographyRequest?

    func body(content: Content) -> some View {
        content.sheet(item: $request) { asked in
            NavigationStack {
                LibraryDiscographyView(artistName: asked.artist)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { request = nil }
                        }
                    }
            }
        }
    }
}

extension View {
    func discographySheet(for request: Binding<DiscographyRequest?>) -> some View {
        modifier(DiscographySheet(request: request))
    }
}

/// A context-menu entry that opens the track's artist's discography — the
/// same live Spotify catalogue an album folder's Discography button opens.
/// Shows itself only for a track that actually names an artist ("Unknown" is
/// the placeholder a download starts with, and there's nothing to look up).
/// Safe to drop into any track's `contextMenu`, given somewhere to present.
struct ViewDiscographyButton: View {
    let track: Track
    @Binding var request: DiscographyRequest?

    var body: some View {
        if let artist = track.namedArtist {
            Button {
                request = DiscographyRequest(artist: artist)
            } label: {
                Label("View Discography", systemImage: "square.stack")
            }
        }
    }
}

/// The pair of context-menu entries a track's **source link** offers: copy it
/// (to paste into the Download field, a message, a browser) or open it. Both
/// need a real link, so a local-sync import — which has none — shows neither.
/// Safe to drop into any track's `contextMenu`.
struct TrackSourceButtons: View {
    @Environment(\.openURL) private var openURL
    let track: Track

    var body: some View {
        if track.sourceURL.lowercased().hasPrefix("http"), let url = URL(string: track.sourceURL) {
            Button {
                Pasteboard.copy(track.sourceURL)
            } label: {
                Label("Copy URL", systemImage: "doc.on.doc")
            }
            Button {
                openURL(url)
            } label: {
                Label("View Original", systemImage: "safari")
            }
        }
    }
}

/// A context-menu button that re-runs AI organization on a single track. Shows
/// itself only when AI has been set up in Settings; for audio tracks only
/// (videos aren't music/podcasts). Safe to drop into any track's `contextMenu`.
struct AIOrganizeButton: View {
    @EnvironmentObject private var ai: AIOrganizer
    let track: Track

    var body: some View {
        if ai.isAvailable, !track.isVideo {
            Button {
                let id = track.id
                Task { await ai.organize(id) }
            } label: {
                Label("AI Organize", systemImage: "sparkles")
            }
            .disabled(ai.inFlight.contains(track.id))
        }
    }
}

/// A context-menu button that re-downloads a track from its source in the
/// **other** format — audio becomes video, video becomes audio. The fresh
/// download files into the same folder, and the original is replaced only
/// once it has fully landed (a failed conversion costs nothing — check the
/// Download tab's row). Needs the original's source link, so tracks without
/// one (local-sync imports) don't offer it. Safe to drop into any track's
/// `contextMenu`.
struct ConvertFormatButton: View {
    @EnvironmentObject private var downloads: DownloadManager
    let track: Track

    var body: some View {
        if track.sourceURL.lowercased().hasPrefix("http") {
            Button {
                downloads.enqueue(urlString: track.sourceURL,
                                  mode: track.isVideo ? .audio : .video,
                                  folderID: track.folderID,
                                  replacesTrackID: track.id)
            } label: {
                Label(track.isVideo ? "Convert to Audio" : "Convert to Video",
                      systemImage: track.isVideo ? "music.note" : "film")
            }
        }
    }
}

/// A context-menu button that finds a track's album cover on Spotify and
/// attaches it — the same app-local artwork every Spotify-sourced download
/// wears (Player, lock screen, mini player). Shows itself only when Spotify
/// credentials are saved; best-effort like every artwork fetch, so a miss
/// logs and changes nothing. Safe to drop into any track's `contextMenu`.
/// **Get Subtitles** for a video already in the library — the same best-effort
/// capture a video download makes, on demand. It's the way back for everything
/// downloaded before captions existed, for a video whose captions were
/// published after you saved it, and for a capture that came back empty
/// because the source was being difficult that day. The Log (category
/// `Subtitles`) says which route answered and what it found.
struct GetSubtitlesButton: View {
    @EnvironmentObject private var library: LibraryStore
    let track: Track

    var body: some View {
        // Nothing to caption without a picture, and nothing to ask without a
        // source link (a local-sync import has none).
        if track.isVideo, let url = URL(string: track.sourceURL), !track.sourceURL.isEmpty {
            Button {
                appLog("Get Subtitles: asking for English captions for \"\(track.title)\"…",
                       category: SubtitleFetcher.category)
                SubtitleFetcher.attach(from: url, to: track.id, isVideo: true,
                                       library: library, requested: true)
            } label: {
                Label(track.subtitleFileName == nil ? "Get Subtitles" : "Refresh Subtitles",
                      systemImage: "captions.bubble")
            }
        }
    }
}

struct GetAlbumArtButton: View {
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var spotifySettings: SpotifySettingsStore
    let track: Track

    var body: some View {
        if let client = spotifySettings.client {
            Button {
                fetch(with: client)
            } label: {
                Label("Get Album Art", systemImage: "photo.on.rectangle")
            }
        }
    }

    /// Search Spotify by the track's (AI-cleaned when available) artist +
    /// title, take the first hit that carries a cover, and hang it on the
    /// track through the same fetcher downloads use.
    private func fetch(with client: SpotifyClient) {
        let query = track.namedArtist.map { "\($0) \(track.title)" } ?? track.title
        let trackID = track.id
        let library = library
        Task {
            do {
                let hits = try await client.searchTracks(query: query)
                guard let cover = hits.first(where: { $0.albumImageURL != nil })?.albumImageURL else {
                    appLog("Get Album Art: Spotify found no match for \"\(query)\".",
                           level: .warning, category: "Spotify")
                    return
                }
                await MainActor.run {
                    ArtworkFetcher.attach(cover, to: trackID, library: library)
                }
            } catch {
                if isCancellation(error) { return }
                appLog("Get Album Art failed for \"\(query)\": \(error.localizedDescription)",
                       level: .warning, category: "Spotify")
            }
        }
    }
}

// MARK: - Copying a track into a folder

/// A context-menu entry that puts a **second copy** of a track into another
/// folder — the way a song joins a mixtape without leaving the record it came
/// from. Distinct from Move to Folder above it, which relocates the one copy
/// there is. Renders nothing when there is nowhere to copy to. Safe to drop
/// into any track's `contextMenu`.
struct CopyToFolderMenu: View {
    @EnvironmentObject private var library: LibraryStore

    let track: Track

    /// Everywhere the track isn't already: copying a song into the folder it
    /// is currently in would make two identical rows side by side, which is
    /// never what somebody meant by "copy".
    private var destinations: [Folder] {
        library.activeFolders.filter { $0.id != track.folderID }
    }

    var body: some View {
        if !destinations.isEmpty {
            Menu {
                ForEach(destinations) { folder in
                    Button {
                        library.copy(track, toFolder: folder.id)
                    } label: {
                        Label(folder.name, systemImage: folder.isMixtape ? "recordingtape" : "folder")
                    }
                }
            } label: {
                Label("Copy to Folder", systemImage: "plus.rectangle.on.folder")
            }
        }
    }
}

// MARK: - Find Alternative

/// A track whose replacement is being looked for, so the screen showing it can
/// present the search via `.sheet(item:)`.
struct AlternativeRequest: Identifiable {
    let id = UUID()
    let track: Track
}

/// Presents the Find Alternative search for the bound request. A sheet for the
/// same reason the discography one is: every list that offers it sits somewhere
/// different in the navigation stack, and looking for a better copy of a song
/// is a lookaside, not a place you were heading.
struct FindAlternativeSheet: ViewModifier {
    @Binding var request: AlternativeRequest?

    func body(content: Content) -> some View {
        content.sheet(item: $request) { asked in
            FindAlternativeView(track: asked.track)
        }
    }
}

extension View {
    func findAlternativeSheet(for request: Binding<AlternativeRequest?>) -> some View {
        modifier(FindAlternativeSheet(request: request))
    }
}

/// A context-menu entry that goes looking for a **different recording of the
/// same song** on YouTube — the way out of a copy that turned out to be a live
/// version, a lyric video with an intro, or eight minutes of hiss.
///
/// Offered only for a track that came from a link, which is every download and
/// every Browse save. A local-sync import has no source and, more to the
/// point, is somebody's own file: replacing it would delete it from their sync
/// folder, which is not what "find another version" should ever mean.
struct FindAlternativeButton: View {
    let track: Track
    @Binding var request: AlternativeRequest?

    var body: some View {
        if track.sourceURL.lowercased().hasPrefix("http") {
            Button {
                request = AlternativeRequest(track: track)
            } label: {
                Label("Find Alternative", systemImage: "arrow.triangle.2.circlepath")
            }
        }
    }
}

/// **Find Alternative**: search YouTube for other copies of a song already in
/// the library, listen to them, and swap one in.
///
/// The search opens on the track's own artist and title and can be edited —
/// the library's name for a song is usually the best query there is, and when
/// it isn't, the person looking knows what to type instead. Each hit offers
/// **Preview**, which is the Browse preview modal (it downloads the file once
/// and plays it, so auditioning costs the same as a download and no more), and
/// **Use This**, which queues it.
///
/// Either route ends the same way, in `LibraryStore.replaceTrack`: the
/// replacement inherits the original's name, artist and classification, takes
/// its place in whatever folder it was in, and only then does the original —
/// file and all — go. A failed download costs nothing; the original is still
/// there.
struct FindAlternativeView: View {
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.dismiss) private var dismiss

    let track: Track

    @State private var query = ""
    @State private var results: [YouTubeSearchResult] = []
    @State private var searching = false
    /// The query the results on screen belong to, and the "have we searched
    /// yet" flag the opening search checks so a redraw can't re-run it.
    @State private var answered: String?
    /// The hit being auditioned, and the whole result set as the preview's
    /// queue — so previewing the first can run down the rest.
    @State private var previewItem: BrowseItem?
    @State private var previewQueue: [BrowseItem] = []
    /// The hit sent to the download queue, if any: the row says so, and the
    /// rest stop offering to be picked, because only one of them can win.
    @State private var picked: String?

    /// Audio for an audio track, video for a video one — a replacement that
    /// changed format would be a conversion, which is its own menu item.
    private var mode: DownloadMode { track.isVideo ? .video : .audio }

    private var trimmed: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// What the search opens on: the artist and title the library shows, which
    /// is what somebody would have typed anyway.
    private var suggestion: String {
        track.namedArtist.map { "\($0) \(track.title)" } ?? track.title
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    searchField
                } footer: {
                    Text("Replaces “\(track.title)” with the copy you pick — same place in the library, same name. The original goes only once the new one has landed.")
                }
                resultsSection
            }
            .listStyle(.plain)
            .navigationTitle("Find Alternative")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .sheet(item: $previewItem) { item in
            BrowsePreviewView(item: item, mode: mode, queue: previewQueue, replaces: track)
        }
        .task {
            guard answered == nil else { return }
            query = suggestion
            await search(suggestion.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        // The swap has happened — from the preview, or from a queued pick that
        // has since landed. There is nothing left on this screen to replace,
        // and a second pick would quietly become an ordinary download.
        .onChange(of: library.track(withID: track.id) == nil) { gone in
            if gone { dismiss() }
        }
    }

    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search YouTube", text: $query)
                .submitLabel(.search)
                .onSubmit { let wanted = trimmed; Task { await search(wanted) } }
            if searching {
                ProgressView()
            } else {
                Button("Search") { let wanted = trimmed; Task { await search(wanted) } }
                    .buttonStyle(.borderless)
                    .disabled(trimmed.isEmpty || trimmed == answered)
            }
        }
    }

    @ViewBuilder
    private var resultsSection: some View {
        if !results.isEmpty {
            Section {
                ForEach(results) { result in
                    AlternativeResultRow(result: result,
                                         picked: picked == result.videoID,
                                         disabled: picked != nil && picked != result.videoID,
                                         onUse: { use(result) },
                                         onPreview: { preview(result) })
                }
            } header: {
                Text("\(results.count) result(s) · \(mode.displayName)")
            }
        } else if let answered, !searching {
            Section {
                Text("Nothing came back for “\(answered)”. Try a different wording.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @MainActor
    private func search(_ wanted: String) async {
        guard !wanted.isEmpty, !searching else { return }
        searching = true
        defer { searching = false }
        // Ten rather than the Download tab's five: the whole point here is
        // that the obvious copy was the wrong one.
        let found = await YouTubeSearchResolver.topVideos(matching: wanted, limit: 10)
        results = found
        answered = wanted
        previewQueue = found.map(browseItem(for:))
    }

    /// Queues the pick as a replacement. The swap itself happens in the
    /// download pipeline, once the file is actually on disk.
    private func use(_ result: YouTubeSearchResult) {
        downloads.enqueue(urlString: result.url, mode: mode,
                          folderID: track.folderID,
                          replacesTrackID: track.id,
                          queuedTitle: result.title,
                          queuedArtist: result.channel.isEmpty ? nil : result.channel)
        picked = result.videoID
    }

    /// Opens the preview on this result with the rest of the hits behind it.
    /// The queue's own entry is used where there is one, so the tapped row
    /// keeps its place in the walk (a freshly minted item carries a new id).
    private func preview(_ result: YouTubeSearchResult) {
        previewItem = previewQueue.first { $0.url == result.url } ?? browseItem(for: result)
    }

    /// Wraps a search result as a transient `BrowseItem` so the shared preview
    /// modal can play it.
    private func browseItem(for result: YouTubeSearchResult) -> BrowseItem {
        BrowseItem(title: result.title,
                   detail: result.channel,
                   url: result.url,
                   videoID: result.videoID)
    }
}

/// One candidate replacement: title, channel, length, and the Preview / Use
/// This pair. Once one has been picked the others stop offering themselves —
/// two replacements for one track would leave a duplicate behind.
private struct AlternativeResultRow: View {
    let result: YouTubeSearchResult
    let picked: Bool
    let disabled: Bool
    let onUse: () -> Void
    let onPreview: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(result.title)
                .font(.subheadline.weight(.medium))
                .lineLimit(2)

            HStack(spacing: 6) {
                if !result.channel.isEmpty {
                    Text(result.channel)
                        .lineLimit(1)
                }
                if let seconds = result.durationSeconds {
                    if !result.channel.isEmpty {
                        Text("·")
                    }
                    Text(seconds.asPlaybackTime)
                        .monospacedDigit()
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            if picked {
                Label("Downloading the replacement…", systemImage: "arrow.down.circle")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            } else {
                HStack(spacing: 10) {
                    Button(action: onUse) {
                        Label("Use This", systemImage: "arrow.triangle.2.circlepath")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button(action: onPreview) {
                        Label("Preview", systemImage: "play.circle")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .disabled(disabled)
            }
        }
        .padding(.vertical, 4)
    }
}
