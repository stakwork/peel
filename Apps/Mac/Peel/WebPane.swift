import AppKit
import SwiftUI
import WebKit
import PeelAgent
import PeelCore
import PeelUI

/// The web pane: a link from a message, or a tribe's app or second brain,
/// opens beside the chat rather than in the browser, like the browser pane
/// in the Claude desktop app (design README, "Web pane"). One page at a
/// time; the next link replaces it. It stays open across chats until closed,
/// and closing it ends the page.
///
/// A page is only a page: no `sphinx` bridge, no message handlers and no
/// injected scripts. The one exception is Peel's own strut's page of an app,
/// a deliverable: strut's UI may reach the app wallet's handler, answered
/// for its main frame alone (`StrutWalletBridge`, docs/app-wallet.md).
/// Website data lives in one store per profile (`WebPage.storeIdentifier`),
/// never the shared default one.
@MainActor @Observable
final class WebPane: NSObject, Identifiable {
    /// Open, with a page or (from the header's Browser) only its address field.
    private(set) var isOpen = false
    /// Nil until the first page loads; made again after a close, with the
    /// same store, so sign-ins survive.
    private(set) var webView: PaneWebView?
    /// What the toolbar shows, read off the web view as it changes.
    private(set) var page = Page()
    /// Why the last page did not load, until the next one does.
    private(set) var problem: Problem?
    /// The last download, until dismissed.
    var download: Download?

    struct Page: Equatable {
        /// The web address on show; nil for an HTML attachment, which has
        /// none to copy or open elsewhere.
        var url: URL?
        /// An HTML attachment's name, or a deliverable's, shown in the address's place.
        var fileName: String?
        var title = ""
        var canGoBack = false
        var canGoForward = false
        var isLoading = false
        var progress = 0.0
        var hasOnlySecureContent = false

        /// https with nothing on the page fetched over plain http.
        var isSecure: Bool { url?.scheme?.lowercased() == "https" && hasOnlySecureContent }
    }

    struct Problem: Equatable {
        /// The address that failed, which the pane is no longer showing; nil
        /// for an address Peel would not open, which has nothing to try again.
        let url: URL?
        let message: String
    }

    enum Download: Equatable {
        case saving(String)
        case saved(URL)
        case failed(String, reason: String)
    }

    /// Optional hook for intercepting linked-box `?app=` URLs (wired by `AppModel`)
    /// so links routed through `linkAction` (from `WebPane`, `StrutAppWindows`,
    /// `WorkspaceAppView`, etc.) open authenticated in a new Peel window.
    @ObservationIgnored var openBoxApp: ((URL) -> Bool)?

    /// Every link SwiftUI opens in the main window (`opensLinksInWebPane`):
    /// an external-browser link (`WebPage.externalLink(for:)`) opens in the
    /// default browser; an http or https page comes here, or goes to the
    /// default browser with ⌘ held; any other scheme keeps the system's
    /// handling. Made once, so the views that read it are not invalidated by
    /// a new closure.
    @ObservationIgnored private(set) lazy var linkAction = OpenURLAction { [weak self] url in
        if WebPage.isExternalLink(url) {
            if let external = WebPage.externalTarget(from: url) {
                self?.openInBrowser(external)
            }
            return .handled
        }
        guard let self, let page = WebPage.address(url), !NSEvent.modifierFlags.contains(.command) else {
            return .systemAction
        }
        if openBoxApp?(page) == true { return .handled }
        open(page)
        return .handled
    }

    /// Opens `url` in the system's default browser (only what `WebPage.address` accepts).
    func openInBrowser(_ url: URL) {
        guard let page = WebPage.address(url) else { return }
        NSWorkspace.shared.open(page)
    }

    @ObservationIgnored private let profile: Profile?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    /// Downloads in flight: where WebKit writes each, and the name the server gave.
    @ObservationIgnored private var downloads: [ObjectIdentifier: (file: URL, name: String)] = [:]
    /// When the page's web content process last ended under it.
    @ObservationIgnored private var crashes = CrashReload()
    /// The HTML attachment on show (`openDocument`): Peel's copy, removed
    /// with the page, and the name the address field shows.
    @ObservationIgnored private var document: (file: URL, name: String)?
    /// The deliverable on show (`open(_ page:)`): Peel's own strut's page,
    /// whose address carries strut's key, and the name the address field shows.
    @ObservationIgnored private var strut: StrutPage?
    /// Where a link from it to another app goes (`open(_ page:)`).
    @ObservationIgnored private var strutOpensApp: ((StrutAppLink) -> Void)?
    /// The model the deliverable's app wallet answers through (`StrutWalletBridge`).
    @ObservationIgnored private weak var strutModel: AppModel?
    /// The deliverable's app wallet handler, when it shows an app.
    @ObservationIgnored private var strutWallet: StrutWalletBridge?
    /// A linked box's own strut UI on show (`open(box:)`): its member's
    /// token is the first request's bearer and in the page's storage, never
    /// in an address; the address field shows the box's name.
    @ObservationIgnored private var box: OrgPageRequest?

    /// The deliverable on show is a Strut app or page: it can have a window of its own.
    var canOpenInNewWindow: Bool { strut != nil }

    func openInNewWindow() {
        guard let strut, let opensApp = strutOpensApp else { return }
        StrutAppWindows.shared.show(StrutPage(url: strut.url(at: webView?.url), server: strut.server, name: strut.name), link: linkAction,
                                    model: strutModel, openApp: opensApp)
    }

    /// An HTML attachment or a deliverable is on show: no web address to
    /// show, copy, or offer to try again.
    private var showsNoAddress: Bool { document != nil || strut != nil || box != nil }

    init(profile: Profile?) {
        self.profile = profile
    }

    // MARK: Opening and closing

    /// Opens `url` in the pane, replacing what it showed. Only what
    /// `WebPage.address` accepts; the caller sends anything else elsewhere.
    func open(_ url: URL) {
        guard let url = WebPage.address(url) else { return }
        // An HTML attachment's or a deliverable's web view is not for the web: a new one replaces it.
        if showsNoAddress { endPage() }
        let view = webView ?? makeWebView()
        isOpen = true
        problem = nil
        view.load(URLRequest(url: url))
    }

    /// Shows an HTML attachment as a page, replacing what the pane showed.
    /// It is someone else's, so it is shown offline: a copy in its own temp
    /// folder that is the only file the page may read, no script, a store
    /// that keeps nothing, and every load but the copy itself blocked
    /// (`offlineRules`), so opening it cannot fetch, track or send anything.
    /// A link clicked in it goes where a message's link goes (`linkAction`).
    /// The address field shows `name`; the copy goes when the page does.
    func openDocument(_ file: URL, named name: String) async throws {
        let rules = try await Self.offlineRules()
        let root = Self.pagesRoot
        let copy = try await Task.detached {
            let copy = try IncomingFiles.newFolder(in: root).appendingPathComponent("page.html")
            do {
                try FileManager.default.copyItem(at: file, to: copy)
            } catch {
                IncomingFiles.discard(copy, root: root)
                throw error
            }
            return copy
        }.value
        endPage()
        document = (copy, name)
        let view = makeWebView(offline: rules)
        isOpen = true
        problem = nil
        view.loadFileURL(copy, allowingReadAccessTo: copy)
    }

    /// Shows a deliverable from the agent's DM, replacing what the pane
    /// showed: Peel's own strut's UI showing it alone (`StrutPage`), in a web
    /// view of its own on a store that keeps nothing, so the key the page is
    /// handed goes when it does. The address field shows its name, never its
    /// address. A link clicked in it opens here as a page of the web, ending
    /// it, and one to another app goes to `openApp`; a download comes only
    /// from strut's own page, never a frame in it. An app's page gets the
    /// app wallet's handler (`StrutWalletBridge`), through `model`.
    func open(_ page: StrutPage, model: AppModel?, openApp: @escaping (StrutAppLink) -> Void) {
        endPage()
        strut = page
        strutOpensApp = openApp
        strutModel = model
        let view = makeWebView(keepsNothing: true, wallet: page)
        isOpen = true
        problem = nil
        view.load(URLRequest(url: page.url))
    }

    /// Shows a linked box's own strut UI as its member, replacing what the
    /// pane showed (`Boxes.page(of:)`): strut's UI there lists the box's apps
    /// and opens them in place. A web view of its own on a store that keeps
    /// nothing, handed the token as the first request's bearer and, before
    /// the page's script runs, in its storage (`OrgPageRequest.handOver`), as
    /// the iPhone opens a server's page. It goes nowhere but that strut's UI;
    /// a link elsewhere opens here as a page of the web, ending it, and only
    /// on the person's own click.
    func open(box page: OrgPageRequest) {
        endPage()
        box = page
        let view = makeWebView(keepsNothing: true, handOver: page.handOver)
        isOpen = true
        problem = nil
        view.load(page.request)
    }

    /// The header's Browser: the page as it is, or the pane with only its
    /// address field, which then has the keyboard.
    func show() {
        isOpen = true
    }

    /// What was typed into the address field and Return pressed: a web
    /// address or a search (`WebPage.typed`); anything else is refused in
    /// the page's place. The page then has the keyboard.
    func go(to typed: String) {
        guard let url = WebPage.typed(typed) else {
            problem = Problem(url: nil, message: String(localized: "Only http and https addresses open here."))
            return
        }
        open(url)
        if let webView { webView.window?.makeFirstResponder(webView) }
    }

    /// Closes the pane and ends its page, media and all.
    func close() {
        isOpen = false
        problem = nil
        download = nil
        endPage()
    }

    /// Ends the page and its web view; an HTML attachment's copy goes with it.
    /// The web view is let go of first, so nothing it reports while it stops
    /// is read as the next page's (a deliverable's address, with its key).
    private func endPage() {
        if let view = webView {
            observations = []
            view.navigationDelegate = nil
            view.uiDelegate = nil
            view.stopLoading()
            webView = nil
        }
        page = Page()
        if let document { IncomingFiles.discard(document.file, root: Self.pagesRoot) }
        document = nil
        strutWallet?.detach()
        strutWallet = nil
        strut = nil
        strutOpensApp = nil
        strutModel = nil
        box = nil
    }

    /// Peel's strut started again (on another port, with another key) or
    /// stopped: a deliverable from the one before ends, since its address and
    /// the key in it were that strut's, and the pane says so in its place.
    func strutChanged(to server: MemoryServer?) {
        guard let strut, strut.server != server else { return }
        endPage()
        problem = Problem(url: nil, message: String(localized: "Peel's strut started again. Open this from the agent's message again."))
    }

    /// The boxes linked changed: a box's page whose box is no longer linked
    /// (forgotten, or its link removed there) ends, its token with it.
    func boxesChanged(_ boxes: Boxes) {
        guard let box, !boxes.shows(box) else { return }
        endPage()
        problem = Problem(url: nil, message: String(localized: "Peel is no longer linked to \(box.workspace)."))
    }

    func goBack() { webView?.goBack() }
    func goForward() { webView?.goForward() }

    func reloadOrStop() {
        guard let webView else { return }
        if page.isLoading {
            webView.stopLoading()
        } else if let box {
            // A box's page with its bearer again, where it went: a reload of WebKit's own sends none.
            webView.load(box.request(at: webView.url) ?? box.request)
        } else {
            webView.reload()
        }
    }

    /// Loads the address that failed again.
    func retry() {
        guard let failed = problem?.url else { return reloadOrStop() }
        open(failed)
    }

    // MARK: Website data

    /// Signs out of every site opened in the pane on this profile and
    /// clears their cookies, storage and cache. An open page is loaded again.
    func clearWebsiteData() async {
        // The profile's store, not an HTML attachment's, which keeps nothing.
        guard let store = storeID(create: false).map(WKWebsiteDataStore.init) else { return }
        await Self.removeAllData(from: store)
        webView?.reload()
    }

    /// Before the profile itself is removed: closes the pane, clears the
    /// store's data, then removes the store. WebKit refuses the removal
    /// while a web content process still holds the store; its emptied
    /// folder is then left behind, with nothing in it to sign anyone in.
    func forgetWebsiteData() async {
        close()
        guard let id = storeID(create: false) else { return }
        await Self.removeAllData(from: WKWebsiteDataStore(forIdentifier: id))
        try? await WKWebsiteDataStore.remove(forIdentifier: id)
    }

    /// This profile's store identifier; with `create`, made on first use.
    private func storeID(create: Bool) -> UUID? {
        profile.flatMap { try? WebPage.storeIdentifier(in: $0.directory, create: create) }
    }

    private static func removeAllData(from store: WKWebsiteDataStore) async {
        await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    }

    /// A web view for the web, with `offline` rules for an HTML attachment,
    /// or one that `keepsNothing` for a deliverable on Peel's own strut or a
    /// box's page, which is run `handOver` before its own script.
    private func makeWebView(
        offline rules: WKContentRuleList? = nil, keepsNothing: Bool = false, wallet page: StrutPage? = nil,
        handOver: String? = nil
    ) -> PaneWebView {
        let configuration = WKWebViewConfiguration()
        if let rules {
            // Someone else's page: no script, nothing kept, nothing fetched.
            configuration.websiteDataStore = .nonPersistent()
            configuration.defaultWebpagePreferences.allowsContentJavaScript = false
            configuration.userContentController.add(rules)
        } else if keepsNothing {
            // strut's UI, handed strut's key: it goes with the page.
            configuration.websiteDataStore = .nonPersistent()
        } else {
            // Without a profile folder, a store that keeps nothing: never the
            // default store other apps' pages and other profiles would share.
            configuration.websiteDataStore = storeID(create: true).map(WKWebsiteDataStore.init) ?? .nonPersistent()
        }
        // No user script but a box's token hand-over, and no message handler but
        // the app wallet's on a deliverable that is an app.
        if let handOver {
            configuration.userContentController.addUserScript(
                WKUserScript(source: handOver, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        Self.limit(configuration)
        let wallet = page.flatMap { StrutWalletBridge.install(in: configuration, for: $0, model: strutModel) }
        let view = PaneWebView(frame: .zero, configuration: configuration)
        wallet?.attach(view)
        strutWallet = wallet
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = true
        // A force click's preview would load the link outside the rules.
        view.allowsLinkPreview = rules == nil && !keepsNothing
        view.close = { [weak self] in self?.close() }
        func watch<Value>(_ keyPath: KeyPath<PaneWebView, Value>) -> NSKeyValueObservation {
            view.observe(keyPath) { [weak self] _, _ in MainActor.assumeIsolated { self?.sync() } }
        }
        observations = [
            watch(\.url), watch(\.title), watch(\.canGoBack), watch(\.canGoForward),
            watch(\.isLoading), watch(\.estimatedProgress), watch(\.hasOnlySecureContent),
        ]
        webView = view
        return view
    }

    /// What every web view of Peel's may do, the pane's and an app's
    /// (`WorkspaceAppView`): no window without a click, no sound
    /// until clicked (video plays, as in Safari), and no WebRTC.
    static func limit(_ configuration: WKWebViewConfiguration) {
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.mediaTypesRequiringUserActionForPlayback = .audio
        disableWebRTC(configuration.preferences)
    }

    /// Off: a page's own WebRTC (an ICE-candidate-gathering script for
    /// something like a Spaces embed, or a local-IP-leak fingerprinting
    /// trick) is what prompts macOS for local network access here, on
    /// Peel's behalf, not anything Peel's own code does. Camera and mic
    /// stay denied regardless (`decideMediaCapturePermissionsFor`); this
    /// additionally keeps a page from opening a peer connection at all, so
    /// it can't gather local candidates even without ever asking for a
    /// camera — at the cost of breaking even listen-only participation in
    /// a WebRTC call opened in the pane (e.g. a Google Meet link). No
    /// public WKWebView API for this — `peerConnectionEnabled` is
    /// WebPreferences' own, reached through WKPreferences' KVC bridge to
    /// it, guarded by `responds(to:)` so a future WebKit without it just
    /// leaves WebRTC on instead of crashing.
    private static func disableWebRTC(_ preferences: WKPreferences) {
        let setter = Selector(("setPeerConnectionEnabled:"))
        guard preferences.responds(to: setter) else { return }
        preferences.setValue(false, forKey: "peerConnectionEnabled")
    }

    /// Reads the page's state off the web view; writes only a change.
    /// While a load is under way `webView.url` already names where it is
    /// going, though the old page is still on screen and in use: a page
    /// could start a load that never arrives and wear another site's host.
    /// So the address changes only once the new page commits (`committed`),
    /// or while nothing is loading (a page's own history changes); the
    /// first load, which Peel started, shows where it goes. An HTML
    /// attachment shows its name, never its copy's path, and a deliverable
    /// its name, never its address, which carries strut's key.
    private func sync(committed: Bool = false) {
        guard let webView else { return }
        let url = showsNoAddress ? nil
            : committed || !webView.isLoading || page.url == nil ? webView.url ?? page.url : page.url
        let new = Page(
            url: url, fileName: document?.name ?? strut?.name ?? box?.workspace, title: webView.title ?? "",
            canGoBack: webView.canGoBack, canGoForward: webView.canGoForward,
            isLoading: webView.isLoading, progress: webView.estimatedProgress,
            hasOnlySecureContent: webView.hasOnlySecureContent
        )
        if new != page { page = new }
    }

    /// Where downloads wait until they are finished and put in Downloads.
    private static let downloadsRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("Peel Web Downloads", isDirectory: true)

    /// Where an HTML attachment's copy waits while it is on show.
    private static let pagesRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("Peel Web Pages", isDirectory: true)

    /// Blocks every load but a file's, whatever its kind: images, styles,
    /// fonts, media, frames, pings, preloads and preconnects. With the page
    /// allowed to read only itself, nothing outside it reaches the screen.
    private static let offlineRuleList = """
        [{"trigger": {"url-filter": ".*"}, "action": {"type": "block"}},
         {"trigger": {"url-filter": "^file:"}, "action": {"type": "ignore-previous-rules"}}]
        """

    /// `offlineRuleList`, compiled for each page (milliseconds), so a list
    /// WebKit kept from an older Peel is never the one used.
    private static func offlineRules() async throws -> WKContentRuleList {
        guard let rules = try await WKContentRuleListStore.default()?.compileContentRuleList(
            forIdentifier: "peel-offline", encodedContentRuleList: offlineRuleList
        ) else { throw PeelError(String(localized: "the page could not be made safe to show")) }
        return rules
    }
}

// MARK: - What a page may do

extension WebPane: WKNavigationDelegate, WKUIDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        if let document { return documentPolicy(for: action, file: document.file) }
        // A deliverable's rules are a strut page's, with the pane's downloads.
        if let strut { return strut.policy(for: action, in: webView, open: linkAction, downloads: true) }
        // A box's page keeps to the same rules, on its own strut.
        if let box { return StrutPage.policy(for: action, in: webView, serves: box.serves, open: linkAction, downloads: true) }
        if action.shouldPerformDownload { return .download }
        guard let url = action.request.url, let scheme = url.scheme?.lowercased() else { return .cancel }
        let mainFrame = action.targetFrame?.isMainFrame ?? true
        switch scheme {
        case "http", "https":
            // ⌘-click goes to the browser, as from a message.
            if action.navigationType == .linkActivated, action.modifierFlags.contains(.command) {
                if WebPage.address(url) != nil { NSWorkspace.shared.open(url) }
                return .cancel
            }
            // The page the pane shows names its host plainly: no `user@host`.
            return !mainFrame || WebPage.address(url) != nil ? .allow : .cancel
        case "about":
            return .allow
        case "data", "blob":
            // A whole page from one of these has no host of its own to show.
            return mainFrame ? .cancel : .allow
        default:
            // file:, sphinx.chat:, mailto: and every app's scheme: not from a page.
            return .cancel
        }
    }

    /// An HTML attachment loads only itself (its own `#` links among it)
    /// and its `srcdoc` frames. A web link clicked in it opens as one
    /// clicked in a message would; nothing else it asks for goes anywhere:
    /// no other scheme, no form, no refresh, no download.
    private func documentPolicy(for action: WKNavigationAction, file: URL) -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .cancel }
        if url.isFileURL, url.path == file.path { return .allow }
        if url.scheme?.lowercased() == "about", action.targetFrame?.isMainFrame == false { return .allow }
        if action.navigationType == .linkActivated { follow(url) }
        return .cancel
    }

    /// A web link clicked in an HTML attachment, through the message links'
    /// router once WebKit has its answer, since the page it leaves is ended.
    private func follow(_ url: URL) {
        Self.follow(url, with: linkAction)
    }

    /// A web address through `open` (a pane's `linkAction`) once WebKit has
    /// its answer; anything `WebPage.address` refuses goes nowhere.
    static func follow(_ url: URL, with open: OpenURLAction) {
        guard WebPage.address(url) != nil else { return }
        Task { @MainActor in open(url) }
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        if strut != nil || box != nil { return StrutPage.policy(for: response, downloads: true) }
        let disposition = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")
        let attachment = disposition?.lowercased().hasPrefix("attachment") == true
        return response.isForMainFrame && (attachment || !response.canShowMIMEType) ? .download : .allow
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        problem = nil
        sync(committed: true)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        failed(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        failed(error)
    }

    /// A load that was stopped, or that the policies above refused or made
    /// a download, is not a failure.
    private func failed(_ error: any Error) {
        let error = error as NSError
        if error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled { return }
        if error.domain == WebKitErrorDomain, error.code == WebKitErrorFrameLoadInterruptedByPolicyChange { return }
        // An HTML attachment's copy, or a deliverable's address with strut's key,
        // is never offered to try again as an address.
        let url = showsNoAddress ? nil : error.userInfo[NSURLErrorFailingURLErrorKey] as? URL
        problem = Problem(url: url, message: error.localizedDescription)
    }

    /// Loads the page again, once: a page that brings its process down
    /// again within a minute is left on its problem rather than reloaded
    /// for as long as the pane is open. A deliverable loads its address with
    /// the key again: strut's UI took it out of the one it shows.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard crashes.again() else {
            problem = Problem(url: showsNoAddress ? nil : webView.url ?? page.url, message: String(localized: "The page stopped working."))
            return
        }
        if let strut {
            webView.load(URLRequest(url: strut.url(at: webView.url)))
        } else if let box {
            webView.load(box.request(at: webView.url) ?? box.request)
        } else {
            webView.reload()
        }
    }

    /// `target=_blank` and `window.open`: the pane is the one window.
    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for action: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let strut {
            strut.newWindow(for: action, from: webView, open: linkAction, download: { request in
                webView.startDownload(using: request) { $0.delegate = self }
            }, openApp: { [strutOpensApp] in strutOpensApp?($0) })
            return nil
        }
        if let box {
            StrutPage.newWindow(for: action, from: webView, box: box, open: linkAction)
            return nil
        }
        guard let url = action.request.url, WebPage.address(url) != nil else { return nil }
        if document != nil {
            if action.navigationType == .linkActivated { follow(url) }
        } else {
            webView.load(action.request)
        }
        return nil
    }

    /// No camera or microphone in v1.
    func webView(
        _ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
        initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType
    ) async -> WKPermissionDecision {
        .deny
    }

    /// `<input type=file>`: the person picks, as for an attachment.
    func webView(
        _ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo
    ) async -> [URL]? {
        FilePanels().open(multiple: parameters.allowsMultipleSelection, directories: parameters.allowsDirectories)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }
}

// MARK: - Downloads

/// WebKit writes a download into a private folder of Peel's; once finished
/// it goes into Downloads like a saved attachment (`UserFiles.save`:
/// a clean name, quarantined) and the folder is removed.
extension WebPane: WKDownloadDelegate {
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        guard let folder = try? IncomingFiles.newFolder(in: Self.downloadsRoot) else {
            self.download = .failed(suggestedFilename, reason: String(localized: "Could not make a folder for it"))
            return nil
        }
        let file = folder.appendingPathComponent("download", isDirectory: false)
        downloads[ObjectIdentifier(download)] = (file, suggestedFilename)
        self.download = .saving(suggestedFilename)
        return file
    }

    func downloadDidFinish(_ download: WKDownload) {
        take(download) { file, name in
            do {
                self.download = .saved(try await UserFiles.saveToDownloads(file, named: name))
            } catch {
                self.download = .failed(name, reason: PeelError.problem(error))
            }
        }
    }

    func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
        take(download) { _, name in self.download = .failed(name, reason: PeelError.problem(error)) }
    }

    /// The download's entry, removed; its private copy goes once `body` is
    /// done (the copy into Downloads runs off the main thread).
    private func take(_ download: WKDownload, _ body: @escaping (_ file: URL, _ name: String) async -> Void) {
        guard let (file, name) = downloads.removeValue(forKey: ObjectIdentifier(download)) else { return }
        Task {
            await body(file, name)
            IncomingFiles.discard(file, root: Self.downloadsRoot)
        }
    }
}

/// The pane's web view: ⌘W closes the pane, not the window, while the page
/// has the keyboard.
/// A page whose web content process ended under it is loaded again, once:
/// one that brings its process down again within a minute is not (the pane,
/// an app).
struct CrashReload {
    private var last: ContinuousClock.Instant?

    /// Whether to load the page again after this end.
    mutating func again() -> Bool {
        let now = ContinuousClock.now
        defer { last = now }
        return last.map { now - $0 >= .seconds(60) } ?? true
    }
}

final class PaneWebView: InputWebView {
    var close: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
           event.charactersIgnoringModifiers == "w",
           let focused = window?.firstResponder as? NSView, focused.isDescendant(of: self) {
            close?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - Routing links

extension View {
    /// Every link SwiftUI opens below this view goes through the pane's
    /// router (`WebPane.linkAction`).
    func opensLinksInWebPane(_ pane: WebPane) -> some View {
        environment(\.openURL, pane.linkAction)
    }
}

/// The first items of a chat header's More menu: Browser, which shows the
/// pane (its page, or an empty address field), then the tribe's pages
/// (`Tribe.pages`, in their one order), each opened in the pane.
@MainActor
enum WebMenuEntries {
    static func entries(for tribe: Tribe?, pane: WebPane) -> [MenuEntry] {
        let browser = MenuEntry.button("Browser", systemImage: "globe") {
            pane.show()
        }
        return [browser] + (tribe?.pages ?? []).map { page in
            .item(MenuItem(title: page.title, systemImage: page.systemImage, detailSystemImage: "arrow.up.right") {
                pane.open(page)
                return true
            })
        }
    }
}

/// How a tribe's page is named and drawn, in the More menu and its details.
extension TribePage {
    var title: String {
        switch kind {
        case .app: String(localized: "Tribe app")
        case .secondBrain: String(localized: "Second brain")
        }
    }

    var systemImage: String {
        switch kind {
        case .app: "square.grid.2x2"
        case .secondBrain: "brain"
        }
    }
}

extension WebPane {
    /// Opens a tribe's page beside the chat: the one way the menu and the
    /// details open one.
    func open(_ page: TribePage) {
        open(page.url)
    }
}

// MARK: - Layout

extension View {
    /// This view (the detail column) with the web pane beside it while open.
    func webPaneBeside(_ pane: WebPane) -> some View {
        modifier(WebSplit(pane: pane))
    }
}

/// The detail column with the web pane beside it, resizable on its
/// divider. On a window too narrow for both, the pane covers the column
/// (`SidePanelSplit`). The pane lives as long as the main
/// window shows the account: closing the window or locking Peel (which
/// replaces this view) ends the page.
private struct WebSplit: ViewModifier {
    @Environment(AppModel.self) private var model
    let pane: WebPane
    /// Dragged on its divider; remembered on this Mac (a convenience).
    @AppStorage("webPaneWidth") private var paneWidth: Double = WebPaneView.width

    private static var paneRange: ClosedRange<Double> { 360...1100 }

    /// The narrowest the detail column gets beside the pane: a chat, or
    /// Payments with its own pane open beside its list.
    private var minimumDetail: CGFloat { model.destination == .payments ? 760 : 400 }

    func body(content detail: Content) -> some View {
        SidePanelSplit(item: pane.isOpen ? pane : nil, width: $paneWidth, range: Self.paneRange,
                       standard: WebPaneView.width, minimumMain: minimumDetail) {
            detail
        } panel: { pane, _ in
            WebPaneView(pane: pane)
        }
        .onDisappear { pane.close() }
    }
}

// MARK: - The pane

struct WebPaneView: View {
    static let width = 560.0
    let pane: WebPane

    var body: some View {
        VStack(spacing: 0) {
            WebToolbar(pane: pane)
            ZStack {
                Theme.background
                if let webView = pane.webView {
                    WebViewHost(webView: webView)
                }
                if let problem = pane.problem {
                    EmptyState(problem.message, title: String(localized: "Could not open \(problem.url?.host ?? String(localized: "that address"))")) {
                        // An address Peel would not open has nothing to try again.
                        if problem.url != nil {
                            Button("Try again") { pane.retry() }
                                .buttonStyle(.peel(.outline, size: .sm))
                        }
                    }
                    .background(Theme.background)
                }
            }
            if let download = pane.download {
                DownloadBar(download: download) { pane.download = nil }
            }
        }
        .background(Theme.background)
    }
}

private struct WebViewHost: NSViewRepresentable {
    let webView: PaneWebView

    func makeNSView(context: Context) -> PaneWebView { webView }
    func updateNSView(_ view: PaneWebView, context: Context) {}
}

/// Back, forward, reload; the address field; then Open in default browser,
/// More (⋮) and close.
private struct WebToolbar: View {
    let pane: WebPane

    var body: some View {
        let page = pane.page
        HStack(spacing: 2) {
            IconButton("arrow.left", help: String(localized: "Back")) { pane.goBack() }
                .disabled(!page.canGoBack)
            IconButton("arrow.right", help: String(localized: "Forward")) { pane.goForward() }
                .disabled(!page.canGoForward)
            IconButton(page.isLoading ? "xmark" : "arrow.clockwise", help: page.isLoading ? String(localized: "Stop") : String(localized: "Reload")) {
                pane.reloadOrStop()
            }
            .disabled(pane.webView == nil)
            AddressField(pane: pane)
                .padding(.horizontal, 6)
            IconButton("arrow.up.right.square", help: String(localized: "Open in default browser")) {
                if let url = page.url { pane.openInBrowser(url) }
            }
            .disabled(page.url == nil)
            if pane.canOpenInNewWindow {
                IconButton("arrow.up.forward.app", help: String(localized: "Open in new window")) { pane.openInNewWindow() }
            }
            MoreMenu(pane: pane, url: page.url)
            IconButton("xmark", help: String(localized: "Close (⌘W)")) {
                pane.close()
            }
        }
        .padding(.leading, Theme.Space.sm)
        .padding(.trailing, 10)
        // The header band's height and colour, level with the page's header beside it.
        .frame(height: HeaderBand.height)
        .background(Theme.rail)
        .overlay(alignment: .bottom) {
            ZStack(alignment: .leading) {
                Theme.divider.frame(height: 1)
                if page.isLoading {
                    GeometryReader { geometry in
                        Theme.accent
                            .frame(width: geometry.size.width * max(0.05, page.progress), height: 2)
                    }
                    .frame(height: 2)
                    .animation(.linear(duration: 0.2), value: page.progress)
                }
            }
        }
    }
}

/// The full address of the page on screen: the lock, or "Not secure", then
/// the address with its host (in its `xn--` form) in full colour. The
/// address changes when the next page arrives, not when it is asked for
/// (`WebPane.sync`). A click edits it; Return loads what was typed, Escape
/// puts the address back, ⌘W closes the pane; with no page the field has
/// the keyboard. An HTML attachment shows a page's mark and its name, and a
/// click starts a new address.
private struct AddressField: View {
    let pane: WebPane

    @FocusState private var focused: Bool
    @State private var draft = ""
    @State private var hovering = false

    var body: some View {
        let page = pane.page
        HStack(spacing: 6) {
            if !focused, page.fileName != nil {
                Image(systemName: "doc.richtext")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.secondaryText)
                    .accessibilityHidden(true)
            } else if !focused, page.url != nil {
                SecurityMark(isSecure: page.isSecure)
            }
            ZStack(alignment: .leading) {
                let empty = page.url == nil && page.fileName == nil
                TextField("", text: $draft, prompt: empty ? Text("Type a URL").foregroundStyle(Theme.tertiaryText) : nil)
                    .textFieldStyle(.plain)
                    .font(Theme.font(13))
                    .focused($focused)
                    .accessibilityLabel("Address")
                    .onSubmit {
                        pane.go(to: draft)
                        if pane.problem == nil { focused = false }
                    }
                    .onExitCommand { draft = page.url?.absoluteString ?? "" }
                if !focused, let name = page.fileName {
                    Text(name)
                        .font(Theme.font(13))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .allowsHitTesting(false)
                } else if !focused, let url = page.url {
                    AddressText(url: url)
                        .allowsHitTesting(false)
                }
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .modifier(FieldChrome(focused: focused, hovering: hovering))
        .onHover { hovering = $0 }
        .help(page.url?.absoluteString ?? page.fileName ?? "")
        // ⌘W in the field closes the pane, as from the page.
        .hiddenShortcut(KeyboardShortcut("w", modifiers: .command), enabled: focused) { pane.close() }
        .onChange(of: focused) { _, now in
            guard now else { return draft = "" }
            draft = pane.page.url?.absoluteString ?? ""
            // As in a browser, the whole address is selected to type over.
            DispatchQueue.main.async { NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil) }
        }
        .task {
            // Opened from Browser with no page: straight to typing.
            if pane.webView == nil { focused = true }
        }
    }
}

/// A small lock for https with nothing insecure on the page; "Not secure"
/// in amber otherwise (attention, not red: nothing is broken).
private struct SecurityMark: View {
    let isSecure: Bool

    var body: some View {
        if isSecure {
            Image(systemName: "lock.fill")
                .font(.system(size: 10))
                .foregroundStyle(Theme.secondaryText)
                .accessibilityLabel("Secure")
        } else {
            HStack(spacing: 6) {
                Text("Not secure")
                    .font(Theme.font(12, .medium))
                    .foregroundStyle(Theme.attention)
                    .fixedSize()
                Theme.divider.frame(width: 1, height: 14)
            }
        }
    }
}

/// The address with its host in full colour and the rest quieter, so the
/// site is the part that reads first. The path gives way first; a host too
/// long for the field loses its start, never its end, so
/// `google.com.sign-in.evil.example` cannot hide `evil.example`.
private struct AddressText: View {
    let url: URL

    var body: some View {
        let parts = Self.parts(of: url.absoluteString)
        HStack(spacing: 0) {
            Text(parts.lead)
                .foregroundStyle(Theme.secondaryText)
                .fixedSize()
            Text(parts.host)
                .truncationMode(.head)
                .layoutPriority(1)
            Text(parts.rest)
                .foregroundStyle(Theme.secondaryText)
                .truncationMode(.tail)
        }
        .font(Theme.font(13))
        .lineLimit(1)
    }

    /// `https://`, `host:port`, then the path, query and fragment; an
    /// address without `://` (`about:blank`) is all `rest`.
    static func parts(of address: String) -> (lead: Substring, host: Substring, rest: Substring) {
        guard let scheme = address.range(of: "://") else { return ("", "", address[...]) }
        let after = address[scheme.upperBound...]
        let end = after.firstIndex { "/?#".contains($0) } ?? after.endIndex
        return (address[..<scheme.upperBound], after[..<end], after[end...])
    }
}

/// ⋮: Copy link and Open in default browser for the page, and Clear
/// website data (asked once more in place).
private struct MoreMenu: View {
    let pane: WebPane
    let url: URL?

    var body: some View {
        MenuButton(help: String(localized: "More"), source: "web-more", entries: entries) {
            Image(systemName: "ellipsis").rotationEffect(.degrees(90))
        }
    }

    private func entries() -> [MenuEntry] {
        let page: [MenuEntry] = url.map { url in
            [.copy("Copy link", text: url.absoluteString, systemImage: "link"),
             .button("Open in default browser", systemImage: "arrow.up.right.square") { NSWorkspace.shared.open(url) }]
        } ?? []
        let pane = pane
        return .sections(
            page,
            [.destructive("Clear website data", systemImage: "trash", confirm: "Sign out of every site?") {
                Task {
                    await pane.clearWebsiteData()
                    CopyFeedback.announce(String(localized: "Website data cleared"))
                }
            }]
        )
    }
}

/// A download under way, saved or failed: a callout in a strip along the
/// pane's foot.
private struct DownloadBar: View {
    @Environment(AppModel.self) private var model
    let download: WebPane.Download
    let dismiss: () -> Void

    var body: some View {
        Group {
            switch download {
            case .saving(let name):
                Callout(detail: String(localized: "Downloading \(name)…"), icon: .progress, oneLine: true, dismiss: dismiss)
            case .saved(let file):
                Callout(
                    detail: String(localized: "Saved \(file.lastPathComponent) to Downloads"),
                    icon: .symbol("arrow.down.circle", Theme.confirmed), oneLine: true, dismiss: dismiss
                ) {
                    Button("Show in Finder") { model.showInFinder(file) }
                        .buttonStyle(.peel(.outline, size: .sm))
                }
            case .failed(let name, let reason):
                Callout(detail: PeelError.problem(reason, couldNot: String(localized: "download \(name)")), icon: .problem, dismiss: dismiss)
            }
        }
        .padding(.horizontal, Theme.Space.md)
        .padding(.vertical, Theme.Space.sm)
        .background(Theme.panel)
        .overlay(alignment: .top) { Theme.divider.frame(height: 1) }
    }
}
