#if os(iOS)
import SwiftUI
import WebKit

// MARK: - The browser

/// How a site is asked for: as Safari on a Mac asks for it, or as this
/// device's Safari does.
enum BrowserSiteMode: String {
    case desktop, mobile
}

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
/// **Desktop sites.** Spotify picks its page by user agent on the server: a
/// Mac's Safari gets the full web player, anything else — an iPhone, an iPad,
/// and a Mac user agent that says "Mobile" or leaves out Safari's version —
/// gets the cut-down mobile page that sends you to the app. So every site is
/// loaded either as a Mac or as this device, with the user agent spelled out
/// (`customUserAgent`) rather than left to WebKit, which on an iPad has also
/// sent Spotify an iPhone's. Spotify defaults to desktop everywhere, other
/// sites to what Safari would do (desktop on an iPad, mobile on an iPhone),
/// and the house menu switches the site you're on, remembered per site.
///
/// **Zoom.** On an iPhone a desktop site is shown at 50%: Spotify's web
/// player still asks to be laid out at the device's width, which squeezes
/// its desktop layout into the phone's, so `browser-zoom.js` rewrites the
/// page's viewport to lay it out wider and show it smaller. The house menu
/// zooms in and out in steps (50–100%), remembered per site.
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

    @Published private(set) var url: URL? {
        didSet { pageLink = BrowserLink(url) }
    }
    /// The track or video the page is about, when it's one — what the
    /// toolbar's **+** downloads.
    @Published private(set) var pageLink: BrowserLink?
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published private(set) var isLoading = false
    @Published private(set) var progress: Double = 0
    /// Sites switched away from their default, by site (`site(of:)`).
    @Published private var siteModes: [String: String]
    /// Sites zoomed away from their default, by site: a fraction, 0.5–1.
    @Published private var zooms: [String: Double]

    /// A page played a track long enough to count (`content-*.js`).
    var onPlayed: ((BrowserPlayedTrack) -> Void)?
    /// A page's audio or video started playing.
    var onMediaStarted: (() -> Void)?
    /// The **Download Song** beside a Spotify tracklist row was tapped.
    var onAddFromPage: ((BrowserPageTrack) -> Void)?
    /// An album page's **Download Album** was tapped.
    var onAddAlbumFromPage: ((BrowserPageAlbum) -> Void)?

    private nonisolated static let messageName = "offlineListen"
    private static let world = WKContentWorld.world(name: "OfflineListen")
    /// The only hosts whose reports are believed — the ones the content
    /// scripts run on.
    private static let watchedHosts: Set<String> = [
        "open.spotify.com", "www.youtube.com", "m.youtube.com", "music.youtube.com"
    ]
    private static let siteModesKey = "browserSiteModes"
    private static let zoomsKey = "browserZooms"

    private var created: WKWebView?
    private var observations: [NSKeyValueObservation] = []
    /// What the in-page **+** buttons last heard, sent again to each new page.
    private var pageStates = "{}"
    /// What the album pages' Download Album buttons last heard.
    private var albumStates = "{}"

    override init() {
        siteModes = UserDefaults.standard.dictionary(forKey: Self.siteModesKey) as? [String: String] ?? [:]
        zooms = (UserDefaults.standard.dictionary(forKey: Self.zoomsKey) as? [String: Double] ?? [:])
            .filter { Self.zoomSteps.contains($0.value) }
        super.init()
    }

    /// The web view, made the first time something asks for it.
    var webView: WKWebView {
        if let created { return created }
        let view = makeWebView()
        created = view
        view.customUserAgent = userAgent(for: Self.home)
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

        let controller = configuration.userContentController
        installScripts(in: controller)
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

    /// Loads a page as its site wants to be asked for: the user agent goes
    /// on before the request does, so the first answer is already the right
    /// page.
    func load(_ url: URL) {
        let view = webView
        view.customUserAgent = userAgent(for: url)
        view.load(URLRequest(url: url))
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

    // MARK: Desktop and mobile sites

    /// What a site is keyed by: its registrable domain, near enough — the
    /// last two labels, or three under a country's second level
    /// (`bbc.co.uk`). So `open.spotify.com` and `accounts.spotify.com` are
    /// one site, and so are `m.youtube.com` and `www.youtube.com`.
    nonisolated static func site(of host: String) -> String {
        let labels = host.lowercased().split(separator: ".")
        guard labels.count > 2 else { return labels.joined(separator: ".") }
        let top = labels[labels.count - 1], second = labels[labels.count - 2]
        let keep = top.count == 2 && second.count <= 3 ? 3 : 2
        return labels.suffix(keep).joined(separator: ".")
    }

    /// A site's own default: Spotify's full web player wants a Mac;
    /// everything else gets what Safari would ask for on this device.
    static func defaultMode(forSite site: String) -> BrowserSiteMode {
        site == "spotify.com" ? .desktop : deviceMode
    }

    private static var deviceMode: BrowserSiteMode {
        UIDevice.current.userInterfaceIdiom == .pad ? .desktop : .mobile
    }

    func siteMode(for url: URL?) -> BrowserSiteMode {
        guard let host = url?.host else { return Self.deviceMode }
        return siteMode(forSite: Self.site(of: host))
    }

    private func siteMode(forSite site: String) -> BrowserSiteMode {
        siteModes[site].flatMap(BrowserSiteMode.init(rawValue:)) ?? Self.defaultMode(forSite: site)
    }

    /// How the page on screen was asked for.
    var pageMode: BrowserSiteMode { siteMode(for: url) }

    /// Whether the house menu offers a switch: there's a web page to switch.
    var canSwitchSiteMode: Bool {
        guard let scheme = url?.scheme?.lowercased() else { return false }
        return (scheme == "http" || scheme == "https") && url?.host != nil
    }

    /// Asks for the site on screen the other way from now on, and reloads it
    /// that way. Choosing a site's own default forgets the choice.
    func setSiteMode(_ mode: BrowserSiteMode) {
        guard let url, let host = url.host else { return }
        let site = Self.site(of: host)
        siteModes[site] = mode == Self.defaultMode(forSite: site) ? nil : mode.rawValue
        UserDefaults.standard.set(siteModes, forKey: Self.siteModesKey)
        appLog("Browser: asking for \(site) as \(mode == .desktop ? "a desktop" : "a mobile") site.", category: "Browser")
        // A site's default zoom follows its mode.
        reinstallScripts()
        load(url)
    }

    // MARK: Zoom

    /// The zoom levels the house menu steps through.
    static let zoomSteps: [Double] = [0.5, 0.6, 0.7, 0.8, 0.9, 1.0]

    /// Pages are zoomed on an iPhone only: an iPad shows a desktop site at
    /// a desktop's width already.
    static var zoomsPages: Bool { UIDevice.current.userInterfaceIdiom == .phone }

    /// A site's own default: half size for a desktop site on an iPhone, so
    /// more of its layout fits; full size otherwise.
    private func defaultZoom(forSite site: String) -> Double {
        Self.zoomsPages && siteMode(forSite: site) == .desktop ? 0.5 : 1
    }

    private func zoom(forSite site: String) -> Double {
        zooms[site] ?? defaultZoom(forSite: site)
    }

    /// The zoom of the site on screen, when there's a site and pages zoom.
    var siteZoom: Double? {
        guard Self.zoomsPages, canSwitchSiteMode, let host = url?.host else { return nil }
        return zoom(forSite: Self.site(of: host))
    }

    var canZoomOut: Bool { siteZoom.map { $0 > Self.zoomSteps[0] } ?? false }
    var canZoomIn: Bool { siteZoom.map { $0 < Self.zoomSteps[Self.zoomSteps.count - 1] } ?? false }

    func zoomOut() { stepZoom(by: -1) }
    func zoomIn() { stepZoom(by: 1) }

    private func stepZoom(by step: Int) {
        guard let current = siteZoom, let host = url?.host else { return }
        let index = Self.zoomSteps.firstIndex(of: current)
            ?? Self.zoomSteps.lastIndex(where: { $0 < current }) ?? 0
        let next = Self.zoomSteps[min(max(index + step, 0), Self.zoomSteps.count - 1)]
        guard next != current else { return }
        let site = Self.site(of: host)
        zooms[site] = next == defaultZoom(forSite: site) ? nil : next
        UserDefaults.standard.set(zooms, forKey: Self.zoomsKey)
        appLog("Browser: \(site) at \(Int((next * 100).rounded()))%.", category: "Browser")
        // Pages from now on start at the new zoom; the one on screen changes now.
        reinstallScripts()
        created?.evaluateJavaScript("globalThis.offlineListenZoom && globalThis.offlineListenZoom(\(next));",
                                    in: nil, in: Self.world, completionHandler: nil)
    }

    /// What `browser-zoom.js` is told before it runs: every site whose zoom
    /// isn't the fallback's.
    private func zoomConfiguration() -> String {
        let fallback: Double = Self.zoomsPages && Self.deviceMode == .desktop ? 0.5 : 1
        var sites: [String: Double] = [:]
        for site in Set(siteModes.keys).union(zooms.keys).union(["spotify.com"]) {
            let level = Self.zoomsPages ? zoom(forSite: site) : 1
            if level != fallback { sites[site] = level }
        }
        let plain: [String: Any] = ["fallback": fallback, "sites": sites]
        guard let data = try? JSONSerialization.data(withJSONObject: plain, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return "{\"fallback\":1,\"sites\":{}}" }
        return json
    }

    /// The viewport rewrite first, at document start so the page lays out
    /// at its zoom from the start; then the watching scripts once the page
    /// is there.
    private func installScripts(in controller: WKUserContentController) {
        controller.removeAllUserScripts()
        controller.addUserScript(WKUserScript(source: "globalThis.offlineListenZoomConfig = \(zoomConfiguration());\n" + Self.zoomScript,
                                              injectionTime: .atDocumentStart, forMainFrameOnly: true, in: Self.world))
        controller.addUserScript(WKUserScript(source: Self.pageScript, injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: true, in: Self.world))
    }

    private func reinstallScripts() {
        guard let controller = created?.configuration.userContentController else { return }
        installScripts(in: controller)
    }

    private func userAgent(for url: URL?) -> String {
        Self.userAgent(for: siteMode(for: url))
    }

    /// Safari's own user agents, with this system's version. Desktop is what
    /// Safari on a Mac sends (a Mac's system version is frozen at 10_15_7 in
    /// it); Spotify's server wants exactly that shape — "Version/… Safari/…"
    /// and no "Mobile" — before it serves the full web player.
    static func userAgent(for mode: BrowserSiteMode) -> String {
        let system = ProcessInfo.processInfo.operatingSystemVersion
        let version = "\(system.majorVersion).\(system.minorVersion)"
        switch mode {
        case .desktop:
            return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(version) Safari/605.1.15"
        case .mobile:
            let device = UIDevice.current.userInterfaceIdiom == .pad ? "iPad; CPU OS" : "iPhone; CPU iPhone OS"
            let os = "\(system.majorVersion)_\(system.minorVersion)" + (system.patchVersion > 0 ? "_\(system.patchVersion)" : "")
            return "Mozilla/5.0 (\(device) \(os) like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(version) Mobile/15E148 Safari/604.1"
        }
    }

    // MARK: The page's track

    /// The track or video on screen, named as well as the page can: for the
    /// toolbar's **+**. Nil when the page isn't one.
    func currentPageTrack() async -> BrowserPageTrack? {
        guard let link = pageLink else { return nil }
        var named: [String: Any] = [:]
        // Always an object back: WebKit's Swift wrappers have trapped on a
        // script that answers nothing.
        if let view = created,
           let answer = try? await view.callAsyncJavaScript(
               "return (globalThis.offlineListenPageTrack && globalThis.offlineListenPageTrack()) || {};",
               arguments: [:], in: nil, contentWorld: Self.world) as? [String: Any] {
            named = answer
        }
        // The page may have moved on while it was asked.
        guard pageLink == link else { return nil }
        return BrowserPageTrack(link: link,
                                title: named["title"] as? String ?? "",
                                artist: named["artist"] as? String ?? "",
                                duration: browserDuration(named["duration"]))
    }

    /// Tells the **+** buttons drawn into a Spotify page how each link's
    /// download stands, now and on every page after.
    func showStates(_ states: [String: SharedItemState]) {
        let plain = states.mapValues(\.rawValue)
        guard let data = try? JSONSerialization.data(withJSONObject: plain),
              let json = String(data: data, encoding: .utf8) else { return }
        pageStates = json
        sendStates()
    }

    /// Tells an album page's **Download Album** how each album queued from
    /// the browser stands, now and on every page after.
    func showAlbumStates(_ states: [String: PageAlbumStatus]) {
        let plain = states.mapValues { status -> [String: Any] in
            ["phase": status.phase.rawValue, "done": status.done, "total": status.total, "missed": status.missed]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: plain),
              let json = String(data: data, encoding: .utf8) else { return }
        albumStates = json
        sendAlbumStates()
    }

    private func sendStates() {
        created?.evaluateJavaScript("globalThis.offlineListenStates && globalThis.offlineListenStates(\(pageStates));",
                                    in: nil, in: Self.world, completionHandler: nil)
        sendAlbumStates()
    }

    private func sendAlbumStates() {
        created?.evaluateJavaScript("globalThis.offlineListenAlbumStates && globalThis.offlineListenAlbumStates(\(albumStates));",
                                    in: nil, in: Self.world, completionHandler: nil)
    }

    // MARK: Page messages

    fileprivate func receive(_ body: [String: Any], fromHost host: String, mainFrame: Bool) {
        guard mainFrame, let type = body["type"] as? String else { return }
        switch type {
        case "played":
            guard Self.watchedHosts.contains(host),
                  let track = body["track"] as? [String: Any],
                  let played = BrowserPlayedTrack(message: track) else { return }
            onPlayed?(played)
        case "add":
            // Only Spotify's own page draws these.
            guard host == "open.spotify.com",
                  let track = body["track"] as? [String: Any],
                  let offered = BrowserPageTrack(message: track),
                  offered.link.source == "spotify" else { return }
            onAddFromPage?(offered)
        case "addAlbum":
            guard host == "open.spotify.com",
                  let album = body["album"] as? [String: Any],
                  let offered = BrowserPageAlbum(message: album) else { return }
            let listedBy = (album["listedBy"] as? String) == "embed" ? "its embed page" : "the rows on screen"
            appLog("Browser: Download Album for \"\(offered.title)\" — \(offered.tracks.count) track(s) from \(listedBy).",
                   category: "Browser")
            onAddAlbumFromPage?(offered)
        case "mediaStarted":
            onMediaStarted?()
        case "debug":
            // What the page scripts tried when they couldn't read something
            // (a Spotify track's id), for the Log tab.
            guard Self.watchedHosts.contains(host), let text = body["message"] as? String else { return }
            appLog(String(text.prefix(2000)), level: .debug, category: "Browser")
        default:
            break
        }
    }

    /// What runs in every page, in the browser's own JavaScript world: a
    /// stand-in for the one extension API the content scripts use
    /// (`browser.runtime.sendMessage`), a watch for media starting, and —
    /// on Spotify and YouTube only — the Safari extension's content scripts
    /// themselves, bundled from `offline-listen-extension/` unchanged, then
    /// the browser's own additions: what the toolbar's **+** asks the page,
    /// the **Download Song** beside each row of a Spotify tracklist and the
    /// **Download Album** in an album page's header.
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
        \(bundledScript("browser-page"))
        """
    }()

    private nonisolated static let zoomScript: String = bundledScript("browser-zoom")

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
                 preferences: WKWebpagePreferences,
                 decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        // A link into another app (spotify:, youtube:, itms-apps:) would leave
        // for that app; the page stays put instead.
        let url = navigationAction.request.url
        let scheme = url?.scheme?.lowercased() ?? "about"
        guard ["http", "https", "about", "blob", "data"].contains(scheme) else {
            decisionHandler(.cancel, preferences)
            return
        }
        guard scheme == "http" || scheme == "https", navigationAction.targetFrame?.isMainFrame == true else {
            decisionHandler(.allow, preferences)
            return
        }

        // A page of the site's own kind: desktop or mobile layout, and the
        // user agent to match.
        let mode = siteMode(for: url)
        preferences.preferredContentMode = mode == .desktop ? .desktop : .mobile
        let agent = Self.userAgent(for: mode)
        if webView.customUserAgent != agent {
            webView.customUserAgent = agent
            // The request on its way out was made with the old user agent,
            // and a new one set now only reaches the next request
            // (bugs.webkit.org/show_bug.cgi?id=313542) — while Spotify's
            // server picks its page by exactly that header. So a plain page
            // load starts over with the right one. A form's POST or a step
            // back in history goes ahead as it is: it can't be repeated
            // safely, and the next page is asked for properly anyway.
            let method = navigationAction.request.httpMethod?.uppercased() ?? "GET"
            if method == "GET", navigationAction.navigationType != .backForward {
                decisionHandler(.cancel, preferences)
                webView.load(navigationAction.request)
                return
            }
        }
        decisionHandler(.allow, preferences)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        sendStates()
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
            load(url)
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
    @EnvironmentObject private var downloads: DownloadManager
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
            model.onAddFromPage = { [weak lists = lists, weak downloads = downloads] track in
                guard let lists, let downloads else { return }
                lists.add(track, mode: .audio, using: downloads)
            }
            model.onAddAlbumFromPage = { [weak downloads = downloads] album in
                downloads?.enqueuePageAlbum(album)
            }
            model.onMediaStarted = { [weak playback = playback, weak previewPlayer = previewPlayer] in
                if let playback, playback.isPlaying { playback.togglePlayPause() }
                previewPlayer?.stop()
            }
        }
        // The publisher speaks before the list changes, with the new list.
        .onReceive(lists.$additions) { additions in
            model.showStates(BrowserListStore.states(of: additions))
        }
        .onReceive(downloads.$pageAlbums) { albums in
            model.showAlbumStates(albums)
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

    // MARK: The toolbar's +

    /// **+** beside the house: downloads the track or video the page is
    /// about — straight away for a Spotify track, with an Audio / Video menu
    /// for YouTube. Greyed out on any other page, and once the page's link
    /// has been added (it then shows how that's going).
    @ViewBuilder
    private var addButton: some View {
        let link = model.pageLink
        let remaining = link.map { lists.remainingModes(for: $0) } ?? []
        let symbol = addSymbol(link: link, remaining: remaining)
        if let link, link.modes.count > 1 {
            Menu {
                ForEach(link.modes) { mode in
                    Button { addPage(mode) } label: {
                        Label(mode.displayName, systemImage: mode.icon)
                    }
                    .disabled(!remaining.contains(mode))
                }
            } label: {
                Image(systemName: symbol)
            }
            .disabled(remaining.isEmpty)
            .accessibilityLabel("Download this video")
        } else {
            Button { addPage(.audio) } label: {
                Image(systemName: symbol)
            }
            .disabled(remaining.isEmpty)
            .accessibilityLabel(link == nil ? "Nothing to download on this page" : "Download this track")
        }
    }

    private func addSymbol(link: BrowserLink?, remaining: [DownloadMode]) -> String {
        guard let link, remaining.isEmpty else { return "plus.circle" }
        switch lists.additions(for: link.url).first?.state {
        case .downloaded: return "checkmark.circle"
        case .queued, .downloading: return "arrow.down.circle"
        default: return "plus.circle"
        }
    }

    private func addPage(_ mode: DownloadMode) {
        Task {
            guard let track = await model.currentPageTrack() else { return }
            lists.add(track, mode: mode, using: downloads)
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
                if model.canSwitchSiteMode {
                    Divider()
                    if model.pageMode == .desktop {
                        Button { model.setSiteMode(.mobile) } label: {
                            Label("Request Mobile Website", systemImage: "iphone")
                        }
                    } else {
                        Button { model.setSiteMode(.desktop) } label: {
                            Label("Request Desktop Website", systemImage: "desktopcomputer")
                        }
                    }
                }
                if let zoom = model.siteZoom {
                    Divider()
                    Button { model.zoomOut() } label: {
                        Label("Zoom Out", systemImage: "minus.magnifyingglass")
                    }
                    .disabled(!model.canZoomOut)
                    Button { model.zoomIn() } label: {
                        Label("Zoom In", systemImage: "plus.magnifyingglass")
                    }
                    .disabled(!model.canZoomIn)
                    Text("Zoom \(Int((zoom * 100).rounded()))%")
                }
            } label: {
                Image(systemName: "house")
            }
            .accessibilityLabel("Go to")

            addButton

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
