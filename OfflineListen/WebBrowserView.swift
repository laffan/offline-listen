#if os(iOS)
import SwiftUI
import WebKit

// MARK: - The browser

/// The Search tab's built-in browser (the globe, before **Map**): a web view
/// that opens on Spotify's web player and keeps its sign-ins, watched by the
/// Safari extension's own content scripts, with the extension popup's lists
/// in a sidebar — **Listened**, **Added** and the Mac's **Shared List**.
///
/// Sign-ins persist because the web view uses the default website data store,
/// which keeps cookies and site storage on disk across launches (a
/// non-persistent store would forget them on quit). The pages are watched
/// from their own JavaScript world (`WKContentWorld`), as an extension's
/// content scripts are, so nothing the page runs can see or tamper with them.
///
/// The model outlives the view: it is owned by the Search screen, and the web
/// view is created on first use and moved into whichever container is on
/// screen, so switching to Map and back neither reloads the page nor stops
/// what it's playing.
@MainActor
final class WebBrowserModel: NSObject, ObservableObject {
    /// Where the browser opens: Spotify's web player.
    static let home = URL(string: "https://open.spotify.com/")!
    static let youTube = URL(string: "https://m.youtube.com/")!
    static let youTubeMusic = URL(string: "https://music.youtube.com/")!

    @Published private(set) var url: URL?
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published private(set) var isLoading = false
    @Published private(set) var progress: Double = 0

    /// A page played a track long enough to count (`content-*.js`).
    var onPlayed: ((BrowserPlayedTrack) -> Void)?
    /// A page's audio or video started playing.
    var onMediaStarted: (() -> Void)?

    private nonisolated static let messageName = "offlineListen"
    private static let world = WKContentWorld.world(name: "OfflineListen")
    /// The only hosts whose reports are believed — the ones the content
    /// scripts run on.
    private static let watchedHosts: Set<String> = [
        "open.spotify.com", "www.youtube.com", "m.youtube.com", "music.youtube.com"
    ]

    private var created: WKWebView?
    private var observations: [NSKeyValueObservation] = []

    /// The web view, made the first time something asks for it.
    var webView: WKWebView {
        if let created { return created }
        let view = makeWebView()
        created = view
        view.load(URLRequest(url: Self.home))
        return view
    }

    private func makeWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        // Persistent: cookies and site storage survive relaunches, so a
        // sign-in sticks.
        configuration.websiteDataStore = .default()
        configuration.allowsInlineMediaPlayback = true
        // A player moving on to its next track starts it without a tap.
        configuration.mediaTypesRequiringUserActionForPlayback = []
        // A plain web view leaves "Safari" out of its user agent, and some
        // sites take that to mean an unsupported browser. Other iOS browsers
        // (Chrome, Firefox) end theirs the same way.
        configuration.applicationNameForUserAgent = "Mobile/15E148 Safari/604.1"

        let controller = configuration.userContentController
        controller.addUserScript(WKUserScript(source: Self.pageScript, injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: true, in: Self.world))
        // The controller keeps its handlers strongly, and the web view keeps
        // the controller: a weak hop keeps the model out of that loop.
        controller.add(WeakScriptMessageHandler(self), contentWorld: Self.world, name: Self.messageName)

        let view = WKWebView(frame: .zero, configuration: configuration)
        view.allowsBackForwardNavigationGestures = true
        view.navigationDelegate = self
        view.uiDelegate = self
        observations = [
            view.observe(\.url, options: [.initial, .new]) { [weak self] view, _ in
                Task { @MainActor [weak self] in self?.url = view.url }
            },
            view.observe(\.canGoBack, options: [.initial, .new]) { [weak self] view, _ in
                Task { @MainActor [weak self] in self?.canGoBack = view.canGoBack }
            },
            view.observe(\.canGoForward, options: [.initial, .new]) { [weak self] view, _ in
                Task { @MainActor [weak self] in self?.canGoForward = view.canGoForward }
            },
            view.observe(\.isLoading, options: [.initial, .new]) { [weak self] view, _ in
                Task { @MainActor [weak self] in self?.isLoading = view.isLoading }
            },
            view.observe(\.estimatedProgress, options: [.initial, .new]) { [weak self] view, _ in
                Task { @MainActor [weak self] in self?.progress = view.estimatedProgress }
            },
        ]
        return view
    }

    // MARK: Navigation

    func load(_ url: URL) {
        webView.load(URLRequest(url: url))
    }

    /// The address field: a web address goes there, anything else is
    /// searched for.
    func go(to text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        load(Self.destination(for: trimmed))
    }

    static func destination(for text: String) -> URL {
        if let url = URL(string: text), let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https", url.host != nil {
            return url
        }
        if !text.contains(" "), text.contains("."),
           let url = URL(string: "https://" + text), url.host != nil {
            return url
        }
        var components = URLComponents(string: "https://duckduckgo.com/")!
        components.queryItems = [URLQueryItem(name: "q", value: text)]
        return components.url ?? home
    }

    func goBack() { created?.goBack() }
    func goForward() { created?.goForward() }
    func reload() { created?.reload() }
    func stopLoading() { created?.stopLoading() }

    /// Pauses whatever the pages are playing — when the app's own player or
    /// a preview starts, so the two don't play over each other. Nothing to
    /// do before the browser has been opened.
    func pauseMedia() {
        created?.pauseAllMediaPlayback(completionHandler: nil)
    }

    /// The address as the bar shows it while you aren't editing it: the site.
    var displayHost: String {
        guard let host = url?.host else { return "" }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    var isSecure: Bool { url?.scheme == "https" }

    // MARK: Page messages

    fileprivate func receive(_ body: [String: Any], fromHost host: String, mainFrame: Bool) {
        guard mainFrame, let type = body["type"] as? String else { return }
        switch type {
        case "played":
            guard Self.watchedHosts.contains(host),
                  let track = body["track"] as? [String: Any],
                  let played = BrowserPlayedTrack(message: track) else { return }
            onPlayed?(played)
        case "mediaStarted":
            onMediaStarted?()
        default:
            break
        }
    }

    /// What runs in every page, in the browser's own JavaScript world: a
    /// stand-in for the one extension API the content scripts use
    /// (`browser.runtime.sendMessage`), a watch for media starting, and —
    /// on Spotify and YouTube only — the Safari extension's content scripts
    /// themselves, bundled from `offline-listen-extension/` unchanged.
    private nonisolated static let pageScript: String = {
        let bridge = """
        (() => {
            "use strict";
            const post = (message) => {
                try { window.webkit.messageHandlers.\(messageName).postMessage(message); } catch (error) {}
                return Promise.resolve();
            };
            globalThis.browser = { runtime: { sendMessage: post } };

            // Media starting, so the app's own player can step aside. Muted
            // autoplay (YouTube's feed previews) doesn't count.
            let lastStarted = 0;
            const started = () => {
                const now = Date.now();
                if (now - lastStarted < 1000) return;
                lastStarted = now;
                post({ type: "mediaStarted" });
            };
            document.addEventListener("play", (event) => {
                const media = event.target;
                if (media && media.muted === false && media.volume > 0) started();
            }, true);
            // Players that keep their element out of the page still say so
            // through the Media Session.
            let sessionPlaying = false;
            setInterval(() => {
                let playing = false;
                try { playing = !!navigator.mediaSession && navigator.mediaSession.playbackState === "playing"; } catch (error) {}
                if (playing && !sessionPlaying) started();
                sessionPlaying = playing;
            }, 1000);
        })();
        """
        return bridge + """

        if (location.hostname === "open.spotify.com") {
        \(bundledScript("content-spotify"))
        }
        if (/^(www|m|music)\\.youtube\\.com$/.test(location.hostname)) {
        \(bundledScript("content-youtube"))
        }
        """
    }()

    private nonisolated static func bundledScript(_ name: String) -> String {
        guard let url = Bundle.main.url(forResource: name, withExtension: "js"),
              let source = try? String(contentsOf: url, encoding: .utf8) else {
            appLog("\(name).js is missing from the app, so the browser can't see what's playing.",
                   level: .error, category: "Browser")
            return ""
        }
        return source
    }
}

/// Passes page messages on without the content controller keeping the model
/// alive.
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WebBrowserModel?

    init(_ target: WebBrowserModel) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        // Read here, on the main thread WebKit calls from, and hand on only
        // the plain values.
        guard let body = message.body as? [String: Any] else { return }
        let host = message.frameInfo.securityOrigin.host
        let mainFrame = message.frameInfo.isMainFrame
        guard let target else { return }
        Task { @MainActor in
            target.receive(body, fromHost: host, mainFrame: mainFrame)
        }
    }
}

extension WebBrowserModel: WKNavigationDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        // A link into another app (spotify:, youtube:, itms-apps:) would leave
        // for that app; the page stays put instead.
        let scheme = navigationAction.request.url?.scheme?.lowercased() ?? "about"
        decisionHandler(["http", "https", "about", "blob", "data"].contains(scheme) ? .allow : .cancel)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        appLog("The browser's page stopped unexpectedly; reloading it.", level: .warning, category: "Browser")
        webView.reload()
    }
}

extension WebBrowserModel: WKUIDelegate {
    /// A link that asks for a new window opens here instead — there's one
    /// page at a time.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
            webView.load(URLRequest(url: url))
        }
        return nil
    }
}

/// Hosts the model's web view. The same web view moves into each new
/// container, so it keeps its page.
private struct BrowserWebView: UIViewRepresentable {
    let model: WebBrowserModel

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = .systemBackground
        attach(to: container)
        return container
    }

    func updateUIView(_ container: UIView, context: Context) {
        if model.webView.superview !== container { attach(to: container) }
    }

    private func attach(to container: UIView) {
        let webView = model.webView
        webView.removeFromSuperview()
        webView.frame = container.bounds
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(webView)
    }
}

// MARK: - The screen

/// The browser as the Search tab shows it: an address bar, the page, and the
/// sidebar — beside the page on an iPad (or any regular-width window), as a
/// sheet on an iPhone.
struct WebBrowserView: View {
    @ObservedObject var model: WebBrowserModel
    /// The Search tab's preview player: a preview starting pauses the page.
    @ObservedObject var previewPlayer: ENPreviewPlayer

    @EnvironmentObject private var lists: BrowserListStore
    @EnvironmentObject private var playback: PlaybackManager
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.miniPlayerHeight) private var miniPlayerHeight

    @State private var address = ""
    @FocusState private var addressFocused: Bool
    @State private var showsSidebar = false
    @State private var sidebarTab: BrowserSidebarTab = .listened

    private var sideBySide: Bool { sizeClass == .regular }

    var body: some View {
        VStack(spacing: 0) {
            addressBar
            ZStack(alignment: .top) {
                HStack(spacing: 0) {
                    BrowserWebView(model: model)
                    if sideBySide && showsSidebar {
                        Divider()
                        BrowserSidebar(tab: $sidebarTab) {
                            withAnimation { showsSidebar = false }
                        }
                        .frame(width: 340)
                        .transition(.move(edge: .trailing))
                    }
                }
                if model.isLoading {
                    ProgressView(value: model.progress)
                        .progressViewStyle(.linear)
                        .frame(height: 2)
                }
            }
            // UIKit content inside the tab's stack doesn't see the mini
            // player's inset (see `miniPlayerClearance`), and a page's own
            // bottom bar — Spotify's player — must stay above it.
            .padding(.bottom, miniPlayerHeight)
        }
        .sheet(isPresented: compactSidebar) {
            BrowserSidebar(tab: $sidebarTab, onClose: nil)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .onAppear {
            address = model.displayHost
            model.onPlayed = { [weak lists = lists] track in lists?.recordPlay(track) }
            model.onMediaStarted = { [weak playback = playback, weak previewPlayer = previewPlayer] in
                if let playback, playback.isPlaying { playback.togglePlayPause() }
                previewPlayer?.stop()
            }
        }
        .onChange(of: model.url) { _ in
            if !addressFocused { address = model.displayHost }
        }
        .onChange(of: addressFocused) { focused in
            address = focused ? (model.url?.absoluteString ?? "") : model.displayHost
        }
        .onChange(of: playback.isPlaying) { playing in
            if playing { model.pauseMedia() }
        }
        .onChange(of: previewPlayer.isPlaying) { playing in
            if playing { model.pauseMedia() }
        }
    }

    private var compactSidebar: Binding<Bool> {
        Binding(get: { showsSidebar && !sideBySide },
                set: { if !$0 { showsSidebar = false } })
    }

    private var addressBar: some View {
        HStack(spacing: 10) {
            Button { model.goBack() } label: {
                Image(systemName: "chevron.backward")
            }
            .disabled(!model.canGoBack)
            .accessibilityLabel("Back")
            Button { model.goForward() } label: {
                Image(systemName: "chevron.forward")
            }
            .disabled(!model.canGoForward)
            .accessibilityLabel("Forward")

            HStack(spacing: 6) {
                if !addressFocused {
                    Image(systemName: model.isSecure ? "lock.fill" : "globe")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                TextField("Search or enter address", text: $address)
                    .keyboardType(.webSearch)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .focused($addressFocused)
                    .multilineTextAlignment(addressFocused ? .leading : .center)
                    .onSubmit {
                        model.go(to: address)
                        addressFocused = false
                    }
                if !addressFocused {
                    Button {
                        if model.isLoading { model.stopLoading() } else { model.reload() }
                    } label: {
                        Image(systemName: model.isLoading ? "xmark" : "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                    }
                    .accessibilityLabel(model.isLoading ? "Stop" : "Reload")
                }
            }
            .padding(8)
            .background(Color.appSecondaryBackground, in: RoundedRectangle(cornerRadius: 10))

            Menu {
                Button { model.load(WebBrowserModel.home) } label: {
                    Label("Spotify", systemImage: "music.note")
                }
                Button { model.load(WebBrowserModel.youTube) } label: {
                    Label("YouTube", systemImage: "play.rectangle")
                }
                Button { model.load(WebBrowserModel.youTubeMusic) } label: {
                    Label("YouTube Music", systemImage: "music.note.tv")
                }
            } label: {
                Image(systemName: "house")
            }
            .accessibilityLabel("Go to")

            Button {
                withAnimation { showsSidebar.toggle() }
            } label: {
                Image(systemName: "sidebar.right")
                    .symbolVariant(showsSidebar && sideBySide ? .fill : .none)
            }
            .accessibilityLabel(showsSidebar ? "Hide Listened" : "Show Listened")
        }
        .padding(.horizontal)
        .padding(.bottom, 8)
    }
}

// MARK: - The sidebar

enum BrowserSidebarTab: String, CaseIterable, Identifiable {
    case listened, added, shared
    var id: String { rawValue }
    var title: String {
        switch self {
        case .listened: return "Listened"
        case .added: return "Added"
        case .shared: return "Shared List"
        }
    }
}

/// The Safari extension's popup, as a panel: what the pages played with a
/// **+** beside each, what was downloaded from here and how it's going, and
/// the Mac's Shared Download List.
struct BrowserSidebar: View {
    @EnvironmentObject private var lists: BrowserListStore
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var sharedList: SharedDownloadListStore

    @Binding var tab: BrowserSidebarTab
    /// Shown as a close button when set (the side panel; a sheet is swiped).
    var onClose: (() -> Void)?

    @State private var confirmClear = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("Show", selection: $tab) {
                    ForEach(BrowserSidebarTab.allCases) { tab in
                        Text(tab.title).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                if let onClose {
                    Button(action: onClose) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("Close")
                }
            }
            .padding(12)
            Divider()
            switch tab {
            case .listened: listened
            case .added: added
            case .shared: shared
            }
        }
        .background(Color.appBackground)
    }

    // MARK: Listened

    @ViewBuilder
    private var listened: some View {
        if lists.history.isEmpty {
            ContentUnavailableViewCompat(
                title: "Nothing yet",
                systemImage: "music.note.list",
                description: "Play something on Spotify or YouTube here and it shows up after a few seconds."
            )
            .frame(maxHeight: .infinity)
        } else {
            List {
                ForEach(lists.history) { entry in
                    BrowserHistoryRow(entry: entry)
                        .swipeActions {
                            Button(role: .destructive) { lists.forget(entry) } label: {
                                Label("Forget", systemImage: "trash")
                            }
                        }
                }
            }
            .listStyle(.plain)
            footer {
                Text("\(lists.history.count) played")
                Spacer()
                Button("Clear History") { confirmClear = true }
            }
            .confirmationDialog("Clear the browser's listening history?", isPresented: $confirmClear,
                                titleVisibility: .visible) {
                Button("Clear History", role: .destructive) { lists.clearHistory() }
            } message: {
                Text("What you've downloaded stays in the library and under Added.")
            }
        }
    }

    // MARK: Added

    @ViewBuilder
    private var added: some View {
        if lists.additions.isEmpty {
            ContentUnavailableViewCompat(
                title: "Nothing added yet",
                systemImage: "plus.circle",
                description: "Tap + beside a track under Listened to download it. On YouTube, + asks whether you want the audio or the video."
            )
            .frame(maxHeight: .infinity)
        } else {
            List {
                ForEach(lists.additions) { addition in
                    BrowserAdditionRow(addition: addition)
                        .swipeActions {
                            Button(role: .destructive) { lists.remove(addition) } label: {
                                Label("Remove", systemImage: "minus.circle")
                            }
                        }
                }
            }
            .listStyle(.plain)
            footer {
                Text(addedSummary)
                Spacer()
                if lists.additions.contains(where: { $0.state == .downloaded }) {
                    Button("Clear Downloaded") { lists.clearFinished() }
                }
            }
        }
    }

    private var addedSummary: String {
        var done = 0, coming = 0, failed = 0
        for addition in lists.additions {
            switch addition.state {
            case .downloaded: done += 1
            case .queued, .downloading: coming += 1
            case .failed, .cancelled: failed += 1
            }
        }
        var parts: [String] = []
        if done > 0 { parts.append("\(done) downloaded") }
        if coming > 0 { parts.append("\(coming) to come") }
        if failed > 0 { parts.append("\(failed) not downloaded") }
        return parts.joined(separator: " · ")
    }

    // MARK: Shared List

    @ViewBuilder
    private var shared: some View {
        if !sharedList.isConfigured {
            ContentUnavailableViewCompat(
                title: "No shared list folder",
                systemImage: "list.bullet.rectangle",
                description: "Choose the folder the Safari extension saves its list to in Settings ▸ Shared Download List, and the list it keeps on your Mac shows here."
            )
            .frame(maxHeight: .infinity)
        } else {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label(sharedList.folderName ?? "", systemImage: "folder")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                        if sharedList.isReading { ProgressView().controlSize(.small) }
                    }
                    Button {
                        sharedList.downloadList(using: downloads, inline: true)
                    } label: {
                        HStack(spacing: 6) {
                            if sharedList.isFetching {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "list.bullet.rectangle")
                            }
                            Text("Download Shared List")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(sharedList.isFetching)
                    if let outcome = sharedList.inlineOutcome {
                        Text(outcome.message)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else if let problem = sharedList.readProblem {
                        Text(problem.message)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                }
                .padding(12)
                Divider()
                if sharedList.items.isEmpty {
                    ContentUnavailableViewCompat(
                        title: "The list is empty",
                        systemImage: "tray",
                        description: "Use + in the Safari extension on your Mac to add to it."
                    )
                    .frame(maxHeight: .infinity)
                } else {
                    List {
                        ForEach(sharedList.items.reversed()) { item in
                            SharedListRow(item: item, status: sharedList.status(for: item.id))
                        }
                    }
                    .listStyle(.plain)
                    .refreshable { await sharedList.refresh() }
                }
            }
            .task {
                sharedList.inlineOutcome = nil
                await sharedList.refresh()
            }
        }
    }

    private func footer<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 0) {
            Divider()
            HStack { content() }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
        }
    }
}

/// A Listened row: what played, how what was added from it is going, and
/// the **+** — straight to the queue for Spotify, a small Audio / Video menu
/// for YouTube.
private struct BrowserHistoryRow: View {
    @EnvironmentObject private var lists: BrowserListStore
    @EnvironmentObject private var downloads: DownloadManager
    let entry: BrowserHistoryEntry

    var body: some View {
        let remaining = entry.modes.filter { lists.canAdd(entry.url, mode: $0) }
        HStack(spacing: 10) {
            BrowserSourceBadge(source: entry.source)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Text([entry.artist, BrowserTime.relative(entry.lastPlayed)]
                        .filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            ForEach(lists.additions(for: entry.url)) { addition in
                BrowserStatusChip(mode: addition.mode, state: addition.state, compact: true)
            }
            if entry.url == nil {
                Image(systemName: "plus.circle")
                    .foregroundStyle(.tertiary)
                    .accessibilityLabel("Can't add: the page didn't show this track's link")
            } else if !remaining.isEmpty {
                addControl(remaining: remaining)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func addControl(remaining: [DownloadMode]) -> some View {
        let plus = Image(systemName: "plus.circle.fill").font(.title3)
        if entry.modes.count == 1 {
            Button { lists.add(entry, mode: .audio, using: downloads) } label: { plus }
                .buttonStyle(.borderless)
                .accessibilityLabel("Download")
        } else {
            Menu {
                ForEach(entry.modes) { mode in
                    Button { lists.add(entry, mode: mode, using: downloads) } label: {
                        Label(mode.displayName, systemImage: mode.icon)
                    }
                    .disabled(!remaining.contains(mode))
                }
            } label: {
                plus
            }
            .accessibilityLabel("Download audio or video")
        }
    }
}

/// An Added row: what was downloaded from the browser and how it went, with
/// a retry for one that didn't make it.
private struct BrowserAdditionRow: View {
    @EnvironmentObject private var lists: BrowserListStore
    @EnvironmentObject private var downloads: DownloadManager
    let addition: BrowserAddition

    var body: some View {
        HStack(spacing: 10) {
            BrowserSourceBadge(source: addition.source)
            VStack(alignment: .leading, spacing: 2) {
                Text(addition.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(addition.state == .failed ? Color.red : Color.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 6)
            BrowserStatusChip(mode: addition.mode, state: addition.state)
            if addition.state == .failed || addition.state == .cancelled {
                Button { lists.retry(addition, using: downloads) } label: {
                    Image(systemName: "arrow.clockwise.circle.fill").font(.title3)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Try again")
            }
        }
        .padding(.vertical, 2)
    }

    private var detail: String {
        switch addition.state {
        case .failed:
            return "Failed" + (addition.message.map { ": \($0)" } ?? "")
        case .downloaded:
            return [addition.artist, "Downloaded \(BrowserTime.relative(addition.downloadedAt ?? addition.updatedAt))"]
                .filter { !$0.isEmpty }.joined(separator: " · ")
        case .cancelled:
            return "Cancelled in the Download tab"
        case .queued, .downloading:
            return [addition.artist, "Added \(BrowserTime.relative(addition.addedAt))"]
                .filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }
}

/// A Shared List row, as the extension's Shared List tab draws it.
private struct SharedListRow: View {
    let item: SharedListItem
    let status: SharedStatusEntry?

    var body: some View {
        HStack(spacing: 10) {
            BrowserSourceBadge(source: item.source ?? (item.url.contains("spotify") ? "spotify" : "youtube"))
            VStack(alignment: .leading, spacing: 2) {
                Text(status?.title ?? item.title ?? item.url)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(status?.itemState == .failed ? Color.red : Color.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 6)
            BrowserStatusChip(mode: item.downloadMode, state: status?.itemState)
        }
        .padding(.vertical, 2)
    }

    private var detail: String {
        let artist = status?.artist ?? item.artist ?? ""
        switch status?.itemState {
        case .failed:
            return "Failed" + (status?.message.map { ": \($0)" } ?? "")
        case .downloaded:
            let when = BrowserTime.date(fromISO: status?.downloadedAt ?? status?.updatedAt)
            return [artist, "Downloaded" + (when.map { " \(BrowserTime.relative($0))" } ?? "")]
                .filter { !$0.isEmpty }.joined(separator: " · ")
        case .none:
            let when = BrowserTime.date(fromISO: item.addedAt)
            return [artist, "Added" + (when.map { " \(BrowserTime.relative($0))" } ?? "") + " on the Mac"]
                .filter { !$0.isEmpty }.joined(separator: " · ")
        case .some(let state):
            return [artist, BrowserStatusChip.label(for: state)].filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }
}

/// The small capsule beside a row: audio or video, and how its download is
/// going. With no state, the item is on the list and not picked up yet.
struct BrowserStatusChip: View {
    let mode: DownloadMode
    let state: SharedItemState?
    var compact = false

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: mode.icon)
            Image(systemName: icon)
            if !compact { Text(Self.label(for: state)) }
        }
        .font(.caption2.weight(.semibold))
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .foregroundStyle(tint)
        .background(tint.opacity(0.14), in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(mode.displayName), \(Self.label(for: state))")
    }

    static func label(for state: SharedItemState?) -> String {
        switch state {
        case .none: return "On the list"
        case .queued: return "Queued"
        case .downloading: return "Downloading"
        case .downloaded: return "Downloaded"
        case .failed: return "Failed"
        case .cancelled: return "Cancelled"
        }
    }

    private var icon: String {
        switch state {
        case .none, .queued: return "clock"
        case .downloading: return "arrow.down"
        case .downloaded: return "checkmark"
        case .failed: return "exclamationmark.triangle.fill"
        case .cancelled: return "stop.circle"
        }
    }

    private var tint: Color {
        switch state {
        case .none, .cancelled: return .gray
        case .queued, .downloading: return .blue
        case .downloaded: return .green
        case .failed: return .red
        }
    }
}

/// Which site a row came from.
private struct BrowserSourceBadge: View {
    let source: String

    var body: some View {
        Group {
            if source == "spotify" {
                Image(systemName: "waveform")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.black)
                    .frame(width: 22, height: 22)
                    .background(Color(red: 0.12, green: 0.84, blue: 0.38), in: Circle())
            } else {
                Image(systemName: "play.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(.white)
                    .frame(width: 24, height: 17)
                    .background(Color(red: 1, green: 0, blue: 0.2), in: RoundedRectangle(cornerRadius: 5))
                    .frame(width: 24, height: 22)
            }
        }
        .accessibilityLabel(source == "spotify" ? "Spotify" : "YouTube")
    }
}

enum BrowserTime {
    static func relative(_ date: Date) -> String {
        if Date().timeIntervalSince(date) < 60 { return "just now" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    static func date(fromISO string: String?) -> Date? {
        guard let string else { return nil }
        return ISO8601DateFormatter().date(from: string)
    }
}
#endif
