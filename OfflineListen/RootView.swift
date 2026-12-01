import SwiftUI
#if os(iOS)
import UIKit
#endif

/// The tabs, in the order they sit in the tab bar. The Player isn't one: it's
/// presented over them from the mini player.
enum Tab: Hashable {
    /// The Every Noise genre map.
    case search
    /// The link field and the download queue.
    case download
    /// The library — or, after a long press on its icon, the Watch view.
    case library
    case recent
    case settings
}

struct RootView: View {
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var playback: PlaybackManager
    @EnvironmentObject private var router: AppRouter
    /// The "which resolution?" question a video download raises once it knows
    /// what the source offers. Presented here rather than in the Download tab
    /// because the download that asks may well have been started from a
    /// discography — and a question nobody can see is a download that waits
    /// for nothing.
    @EnvironmentObject private var videoQuality: VideoQualityChooser
    @State private var selection: Tab = .library
    /// Set while the Player's swipe-down is switching tabs, so arriving back in
    /// the Library or Recent reads as going back rather than as a visit (see
    /// `AppRouter.libraryVisits`).
    @State private var returning = false
    /// Whether the Player is up, over the tabs.
    @State private var showingPlayer = false
    /// The Library icon's frame (window coordinates) while the long-press
    /// popup is up over it, and whether the finger is over the popup.
    @State private var libraryPopupAnchor: CGRect?
    @State private var libraryPopupHot = false
    /// The window's size when the press began — which side of the icon the
    /// popup goes, and where its hit area is.
    @State private var libraryPopupWindow: CGSize = .zero

    /// Downloads still working or waiting — the number shown on the Download
    /// tab's badge (finished/failed/cancelled history doesn't count).
    private var pendingDownloads: Int {
        downloads.jobs.filter { $0.state.isActive || $0.state == .queued }.count
    }

    /// The tab bar's selection, with one addition: tapping the Library icon
    /// while the Watch view is showing goes back to the library. (The setter
    /// runs on a re-tap of the selected tab, where `onChange` wouldn't.)
    private var tabSelection: Binding<Tab> {
        Binding(
            get: { selection },
            set: { newValue in
                if newValue == .library, selection == .library, router.libraryShowsWatch {
                    router.libraryShowsWatch = false
                }
                selection = newValue
            }
        )
    }

    var body: some View {
        // Every tab carries the mini player above the tab bar, so a track
        // stays controllable wherever you are, and tapping it opens the
        // Player. It's attached per tab (outside each screen's own
        // NavigationStack) rather than to the TabView, which is what lets a
        // screen's own bottom bar — the Every Noise scan/artist bars — stack
        // neatly above it.
        TabView(selection: tabSelection) {
            SearchView()
                .miniPlayerBar(onOpen: openPlayer)
                .tabItem { Label("Search", systemImage: "magnifyingglass") }
                .tag(Tab.search)

            DownloadView(onPlay: openPlayer, isActive: selection == .download)
                .miniPlayerBar(onOpen: openPlayer)
                .tabItem { Label("Download", systemImage: "arrow.down.circle") }
                .badge(pendingDownloads == 0 ? nil : Text("\(pendingDownloads)"))
                .tag(Tab.download)

            LibraryTabView(onPlay: openPlayer)
                .miniPlayerBar(onOpen: openPlayer)
                .tabItem {
                    // The icon says which view the tab is holding.
                    Label(router.libraryShowsWatch ? "Watch" : "Library",
                          systemImage: router.libraryShowsWatch ? "applewatch" : "music.note.list")
                }
                .tag(Tab.library)

            RecentView(onPlay: openPlayer)
                .miniPlayerBar(onOpen: openPlayer)
                .tabItem { Label("Recent", systemImage: "clock.arrow.circlepath") }
                .tag(Tab.recent)

            SettingsView()
                .miniPlayerBar(onOpen: openPlayer)
                .tabItem { Label("Settings", systemImage: "gearshape") }
                .tag(Tab.settings)
        }
        #if os(iOS)
        // The long press on the Library icon that offers the Watch view.
        .background(
            TabBarLongPress(itemIndex: Self.libraryTabIndex) { event in
                handleLibraryPress(event)
            }
        )
        .overlay { libraryPopup }
        #endif
        .sheet(item: $videoQuality.pending) { pending in
            VideoQualityPickerView(pending: pending)
        }
        #if os(iOS)
        .fullScreenCover(isPresented: $showingPlayer) { playerScreen }
        #else
        .sheet(isPresented: $showingPlayer) {
            playerScreen.frame(minWidth: 520, minHeight: 680)
        }
        #endif
        // A widget tap can land before this view exists (a cold launch from the
        // home screen), in which case the link is already parked and no change
        // fires — so the routes are checked on appear as well.
        .onAppear {
            notePlayStarts()
            routeBrowse()
            routeTrack()
            routeTab()
            routePlayer()
        }
        .onChange(of: selection) { tab in
            if !returning { router.noteVisit(to: tab) }
            returning = false
        }
        .onChange(of: router.pendingBrowse) { _ in routeBrowse() }
        .onChange(of: router.pendingTrackID) { _ in routeTrack() }
        .onChange(of: router.pendingTab) { _ in routeTab() }
        .onChange(of: router.pendingPlayer) { _ in routePlayer() }
    }

    /// Where the Library sits among the tabs, counted the way the tab bar
    /// lays them out.
    private static let libraryTabIndex = 2

    /// The Player, as presented over the tabs. The resolution question is
    /// attached here too: while the Player is up, the root can't present it.
    private var playerScreen: some View {
        PlayerView(onSwipeDown: returnToPlayContext)
            .sheet(item: $videoQuality.pending) { pending in
                VideoQualityPickerView(pending: pending)
            }
    }

    private func openPlayer() {
        showingPlayer = true
    }

    /// Has every track that starts note the tab it was started on. `play` is
    /// called from the screen being looked at, before that screen opens the
    /// Player — so at that moment the selected tab *is* where the track came
    /// from, whichever shared screen (a discography, the preview modal) did
    /// the starting. A start from inside the Player (a chapter) leaves the
    /// mark where it was.
    private func notePlayStarts() {
        let router = self.router
        let tab = $selection
        let playerUp = $showingPlayer
        playback.onStart = {
            guard !playerUp.wrappedValue else { return }
            router.notePlayStarted(on: tab.wrappedValue)
        }
    }

    /// The Player's swipe-down: closes it, back on the screen the playing
    /// track was started from — the album, the Recent tab's list, the Random
    /// hand it was dealt from — rather than wherever the Player was opened.
    private func returnToPlayContext() {
        showingPlayer = false
        let target: Tab
        switch router.playContext {
        case .search?:
            target = .search
        case .download?:
            target = .download
        case .library(let place)?:
            router.libraryShowsWatch = false
            router.pendingLibraryPlace = place
            target = .library
        case .watch?:
            router.libraryShowsWatch = true
            target = .library
        case .recent(let tab)?:
            router.pendingRecentTab = tab
            target = .recent
        case nil:
            // Nothing started this session — the track restored at launch.
            // Stay where the Player was opened from.
            return
        }
        // Only a real switch is "returning": with no change there's no
        // `onChange` to consume the flag, and it would swallow the next visit.
        if selection != target {
            returning = true
            selection = target
        }
    }

    /// The tab is all this level does for a browse row — resolving it against
    /// the genre index and pushing it belongs to the browser, which owns the
    /// navigation stack and knows when that index has finished loading.
    private func routeBrowse() {
        guard router.pendingBrowse != nil else { return }
        showingPlayer = false
        selection = .search
    }

    /// Starts a track tapped in the widget, with the Recent list as its queue —
    /// the same queue tapping that row inside the app would have given it.
    private func routeTrack() {
        guard let id = router.pendingTrackID else { return }
        router.pendingTrackID = nil
        guard let track = library.track(withID: id) else {
            appLog("Widget asked for a track that's no longer in the library.",
                   level: .warning, category: "Widget")
            return
        }
        playback.play(track, in: library.recentTracks)
        router.notePlayStarted(in: .recent(.recent))
        showingPlayer = true
    }

    /// Recent, from the lock screen player's Recent button. Nothing is
    /// started — the tap is "show me". Arriving on Recent this way is a
    /// visit, like picking it from the tab bar.
    private func routeTab() {
        guard let tab = router.pendingTab else { return }
        router.pendingTab = nil
        showingPlayer = false
        selection = tab
    }

    /// A tap anywhere else on the lock screen player: the Player.
    private func routePlayer() {
        guard router.pendingPlayer else { return }
        router.pendingPlayer = false
        showingPlayer = true
    }

    // MARK: - The Library icon's long press

    #if os(iOS)
    /// Where the popup's button sits: above the icon when the tab bar is at
    /// the foot of the window, below it when it's at the head (iPad).
    private func popupCenter(for anchor: CGRect, in size: CGSize) -> CGPoint {
        let offset: CGFloat = 52
        let above = anchor.midY > size.height / 2
        return CGPoint(x: anchor.midX, y: above ? anchor.minY - offset : anchor.maxY + offset)
    }

    /// Generous: a finger sliding up from the icon shouldn't have to land on
    /// the circle's exact edge.
    private func popupHitRect(for anchor: CGRect, in size: CGSize) -> CGRect {
        let center = popupCenter(for: anchor, in: size)
        return CGRect(x: center.x - 44, y: center.y - 44, width: 88, height: 88)
    }

    private func handleLibraryPress(_ event: TabBarPressEvent) {
        let size = libraryPopupWindow
        switch event {
        case .began(let itemFrame, let windowSize):
            libraryPopupHot = false
            libraryPopupWindow = windowSize
            withAnimation(.spring(response: 0.28, dampingFraction: 0.7)) {
                libraryPopupAnchor = itemFrame
            }
        case .moved(let point):
            guard let anchor = libraryPopupAnchor else { return }
            let hot = popupHitRect(for: anchor, in: size).contains(point)
            if hot != libraryPopupHot {
                if hot { UISelectionFeedbackGenerator().selectionChanged() }
                withAnimation(.easeOut(duration: 0.12)) { libraryPopupHot = hot }
            }
        case .ended(let point):
            // Released over the popup: that's the choice. Released anywhere
            // else, it stays up to be tapped, and a tap elsewhere puts it away.
            guard let anchor = libraryPopupAnchor else { return }
            if popupHitRect(for: anchor, in: size).contains(point) {
                chooseLibraryPopup()
            } else {
                withAnimation(.easeOut(duration: 0.12)) { libraryPopupHot = false }
            }
        case .cancelled:
            dismissLibraryPopup()
        }
    }

    /// Switches the Library tab to the other view — Watch from the library,
    /// the library from Watch — and shows it.
    private func chooseLibraryPopup() {
        let showWatch = !router.libraryShowsWatch
        dismissLibraryPopup()
        router.libraryShowsWatch = showWatch
        selection = .library
    }

    private func dismissLibraryPopup() {
        withAnimation(.easeOut(duration: 0.15)) {
            libraryPopupAnchor = nil
            libraryPopupHot = false
        }
    }

    /// The button the long press brings up over the Library icon, offering
    /// the view the tab isn't showing.
    @ViewBuilder
    private var libraryPopup: some View {
        if let anchor = libraryPopupAnchor {
            GeometryReader { proxy in
                ZStack(alignment: .topLeading) {
                    // A tap anywhere else puts it away.
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { dismissLibraryPopup() }
                    let watch = !router.libraryShowsWatch
                    Button(action: chooseLibraryPopup) {
                        VStack(spacing: 3) {
                            Image(systemName: watch ? "applewatch" : "music.note.list")
                                .font(.system(size: 22, weight: .semibold))
                            Text(watch ? "Watch" : "Library")
                                .font(.caption2.weight(.semibold))
                        }
                        .foregroundStyle(libraryPopupHot ? Color.white : Color.accentColor)
                        .frame(width: 66, height: 66)
                        .background {
                            Circle().fill(libraryPopupHot ? AnyShapeStyle(Color.accentColor)
                                                          : AnyShapeStyle(Material.regularMaterial))
                        }
                        .shadow(color: .black.opacity(0.25), radius: 10, y: 4)
                        .scaleEffect(libraryPopupHot ? 1.12 : 1)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(watch ? "Show Watch" : "Show Library")
                    .position(popupCenter(for: anchor, in: proxy.size))
                }
            }
            .ignoresSafeArea()
            .transition(.opacity)
        }
    }
    #endif
}

/// The Library tab: the library itself or, after a long press on the tab's
/// icon, the **Watch** view — what's been sent to the Apple Watch. The library
/// is kept alive behind Watch rather than rebuilt, so going back finds it
/// where it was (its section, its pushed folders, its search).
struct LibraryTabView: View {
    @EnvironmentObject private var router: AppRouter
    let onPlay: () -> Void

    var body: some View {
        ZStack {
            LibraryView(onPlay: onPlay)
                .opacity(router.libraryShowsWatch ? 0 : 1)
                .allowsHitTesting(!router.libraryShowsWatch)
                .accessibilityHidden(router.libraryShowsWatch)
            if router.libraryShowsWatch {
                WatchLibraryView(onPlay: onPlay)
            }
        }
    }
}

#if os(iOS)

/// What the Library icon's long press reports, in window coordinates.
enum TabBarPressEvent {
    /// The press has held long enough; the pressed item's frame, and the
    /// window's size.
    case began(itemFrame: CGRect, windowSize: CGSize)
    case moved(to: CGPoint)
    case ended(at: CGPoint)
    case cancelled
}

/// A long press on one item of the tab bar. SwiftUI's `TabView` offers no
/// gesture on its items, so this finds the `UITabBarController` it's built on
/// and adds a `UILongPressGestureRecognizer` to its tab bar — one that only
/// begins over the item at `itemIndex`, and recognises alongside the bar's
/// own gestures so an ordinary tap still selects the tab.
struct TabBarLongPress: UIViewRepresentable {
    let itemIndex: Int
    let onEvent: (TabBarPressEvent) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.coordinator = context.coordinator
        return view
    }

    func updateUIView(_ view: ProbeView, context: Context) {
        context.coordinator.itemIndex = itemIndex
        context.coordinator.onEvent = onEvent
        view.install()
    }

    /// An invisible view whose only job is to find the window's tab bar once
    /// it's in one.
    final class ProbeView: UIView {
        weak var coordinator: Coordinator?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            install()
        }

        /// Deferred a turn: on the first pass the tab bar controller may not
        /// be in the window yet.
        func install() {
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, let root = self.window?.rootViewController,
                      let tabs = Self.tabBarController(in: root) else { return }
                self.coordinator?.attach(to: tabs.tabBar)
            }
        }

        private static func tabBarController(in controller: UIViewController) -> UITabBarController? {
            if let tabs = controller as? UITabBarController { return tabs }
            for child in controller.children {
                if let found = tabBarController(in: child) { return found }
            }
            return nil
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var itemIndex = 0
        var onEvent: (TabBarPressEvent) -> Void = { _ in }
        private weak var tabBar: UITabBar?
        private var recognizer: UILongPressGestureRecognizer?

        func attach(to bar: UITabBar) {
            guard bar !== tabBar else { return }
            if let recognizer { recognizer.view?.removeGestureRecognizer(recognizer) }
            let press = UILongPressGestureRecognizer(target: self, action: #selector(handle(_:)))
            press.minimumPressDuration = 0.45
            press.delegate = self
            bar.addGestureRecognizer(press)
            recognizer = press
            tabBar = bar
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            true
        }

        /// Only a press on the one item counts.
        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let bar = tabBar, let frame = itemFrame(in: bar) else { return false }
            return frame.contains(gestureRecognizer.location(in: bar))
        }

        @objc private func handle(_ press: UILongPressGestureRecognizer) {
            guard let bar = tabBar, let window = bar.window else { return }
            let point = press.location(in: window)
            switch press.state {
            case .began:
                guard let frame = itemFrame(in: bar) else { return }
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                onEvent(.began(itemFrame: bar.convert(frame, to: window),
                               windowSize: window.bounds.size))
            case .changed:
                onEvent(.moved(to: point))
            case .ended:
                onEvent(.ended(at: point))
            default:
                onEvent(.cancelled)
            }
        }

        /// The item's frame in the bar's coordinates. Read off the bar's own
        /// button views where it has one per item; failing that (a layout this
        /// doesn't recognise), the bar divided evenly — which still finds the
        /// middle item exactly, and that's where the Library sits.
        private func itemFrame(in bar: UITabBar) -> CGRect? {
            let count = bar.items?.count ?? 0
            guard count > 0, itemIndex < count else { return nil }
            let buttons = Self.itemButtons(in: bar)
                .map { $0.convert($0.bounds, to: bar) }
                .sorted { $0.minX < $1.minX }
            if buttons.count == count {
                return buttons[itemIndex]
            }
            let width = bar.bounds.width / CGFloat(count)
            let height = bar.bounds.height - bar.safeAreaInsets.bottom
            return CGRect(x: width * CGFloat(itemIndex), y: 0, width: width, height: max(height, 44))
        }

        private static func itemButtons(in view: UIView) -> [UIView] {
            var found: [UIView] = []
            for sub in view.subviews where !sub.isHidden && sub.alpha > 0.01 {
                if sub is UIControl, String(describing: type(of: sub)).contains("TabBarButton") {
                    found.append(sub)
                } else {
                    found += itemButtons(in: sub)
                }
            }
            return found
        }
    }
}

#endif
