import CoreLocation
import PeelCore
import PeelUI
import SwiftUI
import UIKit
import WebKit

/// What an `OrgPageSheet` shows: a linked server's page, with the person's
/// token (`OrgPageRequest`), or a stranger's public app Peel loaded itself, with
/// no credential (`PublicPage`).
protocol PhonePage: Identifiable, Equatable {
    /// The address it opens at.
    var url: URL { get }
    /// The request that loads it.
    var request: URLRequest { get }
    /// The request that loads it again where the page went; nil where it
    /// is not loaded that way.
    func request(at current: URL?) -> URLRequest?
    /// Whether the page may go to `other`.
    func serves(_ other: URL) -> Bool
    /// A script run before the page's own, in its main frame; nil for none.
    var script: String? { get }
    /// Where its cookies and storage live.
    var websiteDataStore: WKWebsiteDataStore { get }
    /// Whether `other` is strut's UI page itself, rather than a file it serves.
    func isUIPage(_ other: URL) -> Bool
    /// The app a link names, opened here; nil for none.
    func appLink(_ other: URL, from current: URL?) -> StrutAppLink?
    func request(for link: StrutAppLink) -> URLRequest?
    /// The app the page at `current` shows; nil for none Peel knows of.
    func shownApp(_ current: URL) -> AgentArtifact.Handle?
    /// The sheet's title.
    func title(showingAnotherApp: Bool) -> String
    /// Who the app wallet's messages are from, from Peel's own record, and
    /// where that is as the person reads it.
    var walletScope: WalletScope { get }
    var walletPlace: String { get }
}

extension OrgPageRequest: PhonePage {
    var script: String? { handOver }
    /// Nothing kept: the page is handed the person's token each time it opens.
    var websiteDataStore: WKWebsiteDataStore { .nonPersistent() }
    func isUIPage(_ other: URL) -> Bool { StrutUI.isPage(other, in: folder) }
    // Another app a link opened here is named by its server: its title is not known here.
    func title(showingAnotherApp: Bool) -> String {
        showingAnotherApp ? workspace : title.flatMap { $0.isEmpty ? nil : $0 } ?? workspace
    }
    var walletScope: WalletScope { .org(peer: peer) }
    var walletPlace: String { workspace }
}

/// A stranger's page is no strut UI Peel knows: no app of it is named or
/// opened by Peel. It is pushed in Apps under the app's own title
/// (`openedAppTitle`), never its host, which over the page read as a
/// browser's address bar; untitled until the seller names it.
extension PublicPage: PhonePage {
    var script: String? { nil }
    /// Kept, one store per origin (`storeIdentifier`): a visitor's sign-in
    /// lasts across opens, and no site reads another's.
    var websiteDataStore: WKWebsiteDataStore { WKWebsiteDataStore(forIdentifier: storeIdentifier) }
    func isUIPage(_ other: URL) -> Bool { false }
    func appLink(_ other: URL, from current: URL?) -> StrutAppLink? { nil }
    func request(for link: StrutAppLink) -> URLRequest? { nil }
    func shownApp(_ current: URL) -> AgentArtifact.Handle? { nil }
    func title(showingAnotherApp: Bool) -> String { "" }
    var walletPlace: String { host }
}

/// A linked server's page: its own strut's UI, or a file or an app of it
/// alone (`OrgPageRequest`), with the person's token for the server handed
/// over twice and never in an address: as the first request's bearer, which
/// a swarm's gate wants for the page itself, and in the page's own storage
/// before its script runs, where strut's UI keeps the key it sends on every
/// call. The web view keeps nothing and goes nowhere but that strut's UI
/// (its folder on the host: a swarm's `/lab/`, which shares its host with
/// other services). The Mac's twin is `StrutPage`, on its own strut. Its
/// one message handler is the app wallet's, keyed by the server
/// (`OrgWalletBridge`, docs/app-wallet.md). Or a stranger's public app
/// (`PublicPage`, strut's R7): its own address, no credential, the origin
/// alone, and the app wallet keyed by that origin, which signs the person
/// in only there.
///
/// Shown one of two ways, neither of them a browser: pushed inside Apps
/// (`leave` set, `AppsRoute`), where ‹ steps back through the page's own
/// history and then to the list, and the tab bar steps aside; or full screen
/// over everything (a link or a deliverable from a chat), with ✕ to close.
/// Either way the page's title is the app's, with Refresh in the trailing bar.
/// A page's live web view and its UI state (`OrgPageSheet`), kept across
/// leaves when pushed inside Apps (`PhoneRouter.appPages`), or owned by one
/// full-screen/in-place sheet and torn down when it closes.
@MainActor
final class OrgPageState<Page: PhonePage> {
    let page: Page
    fileprivate let controller = OrgPageController<Page>()
    fileprivate let wallet = PhoneWalletSheets()
    fileprivate let location = PageLocationPrompts()
    fileprivate let mediaPrompts = PageMediaPrompts()
    fileprivate var webView: TouchWebView?
    fileprivate var coordinator: OrgWebView<Page>.Delegate?
    fileprivate var tornDown = false

    /// Whether the page is currently showing a load error (evicted on reopen).
    var hasProblem: Bool { controller.problem != nil }

    init(page: Page) {
        self.page = page
    }

    /// Leaving the screen while staying kept: mark invisible, dismiss pending
    /// prompts and resign keyboard focus, keeping the web view alive.
    func pause() {
        coordinator?.visible = false
        wallet.dismiss()
        mediaPrompts.answer(.init())
        location.answer(.init())
        webView?.resignFirstResponder()
    }

    /// The page is gone for good: stop loading, drop scripts, detach wallet,
    /// cancel downloads and release the web view.
    func tearDown() {
        tornDown = true
        if let webView {
            webView.stopLoading()
            webView.navigationDelegate = nil
            webView.uiDelegate = nil
            webView.configuration.userContentController.removeAllUserScripts()
            webView.removeFromSuperview()
        }
        coordinator?.wallet?.detach()
        coordinator?.finish()
        webView = nil
        coordinator = nil
    }
}

struct OrgPageSheet<Page: PhonePage>: View {
    let page: Page
    /// Its title pushed in Apps, when Peel knows the app's own (`openedAppTitle`).
    var appTitle: String? = nil
    /// Pushed inside Apps: how ‹ leaves the page. Nil for full screen.
    var leave: (() -> Void)? = nil
    /// State kept by `PhoneRouter.appPages` across leaves; nil for one-off sheets.
    var kept: OrgPageState<Page>? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var owned: OrgPageState<Page>
    @State private var visible = false

    init(page: Page, appTitle: String? = nil, leave: (() -> Void)? = nil, kept: OrgPageState<Page>? = nil) {
        self.page = page
        self.appTitle = appTitle
        self.leave = leave
        self.kept = kept
        self._owned = State(initialValue: OrgPageState(page: page))
    }

    private var state: OrgPageState<Page> { kept ?? owned }

    var body: some View {
        frame
            .onAppear { visible = true }
            .onDisappear { visible = false }
            .modifier(OrgPagePrompts(controller: state.controller, wallet: state.wallet, location: state.location, mediaPrompts: state.mediaPrompts))
    }

    /// Its own navigation stack full screen; the tab's, pushed in Apps.
    @ViewBuilder private var frame: some View {
        if leave != nil {
            content
        } else {
            NavigationStack { content }
        }
    }

    private var title: String {
        appTitle ?? page.title(showingAnotherApp: state.controller.showsAnotherApp)
    }

    /// Whether the page paints itself dark (`underPageBackgroundColor`).
    private var pageIsDark: Bool {
        var white: CGFloat = 1
        guard let color = state.controller.pageBackground, color.getWhite(&white, alpha: nil) else { return false }
        return white < 0.5
    }

    private var content: some View {
            OrgPageBody(state: state, visible: visible, kept: kept != nil)
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                // The bar reads on the page's own background: a dark page (strut's, with no theme) gets a light title.
                .toolbarColorScheme(pageIsDark ? .dark : nil, for: .navigationBar)
                // Pushed: ‹ is Peel's own, so it can step through the page first.
                .navigationBarBackButtonHidden(leave != nil)
                .toolbar(leave != nil ? .hidden : .automatic, for: .tabBar)
                .toolbar {
                    if let leave {
                        ToolbarItem(placement: .topBarLeading) {
                            Button(state.controller.canGoBack ? String(localized: "Back") : String(localized: "Apps"), systemImage: "chevron.backward") {
                                if state.controller.canGoBack { state.controller.goBack() } else { leave() }
                            }
                        }
                    } else {
                        ToolbarItem(placement: .topBarLeading) {
                            Button("Close", systemImage: "xmark") { dismiss() }
                        }
                        if state.controller.canGoBack {
                            ToolbarItem(placement: .topBarLeading) {
                                Button("Back", systemImage: "chevron.backward") { state.controller.goBack() }
                            }
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Refresh", systemImage: "arrow.clockwise") { state.controller.reload(page) }
                    }
                }
    }
}

/// The page itself, pushed, full screen or in place: the web view, its
/// progress, why it did not open with Try again, and the app wallet's toast,
/// on the page's own background.
private struct OrgPageBody<Page: PhonePage>: View {
    let state: OrgPageState<Page>
    let visible: Bool
    /// The camera, the microphone and sound before a tap (`OrgWebView.media`).
    var media = true
    /// Whether `state` is kept alive in `PhoneRouter.appPages` across leaves.
    var kept = false
    @Environment(AppModel.self) private var model
    /// Authenticator over the page for a tapped `otpauth://` link: closing the page
    /// could make the service start its 2FA setup again with a new key.
    @State private var authenticatorOverPage = false

    var body: some View {
        let controller = state.controller
        let wallet = state.wallet
        OrgWebView(
            state: state, model: model, visible: visible, media: media, kept: kept,
            onAuthenticatorLink: { url in
                model.handleAuthenticatorURL(url)
                if model.pendingAuthenticatorURI != nil { authenticatorOverPage = true }
            }
        )
            .id(state.page.id)
            .sheet(isPresented: $authenticatorOverPage) {
                NavigationStack {
                    AuthenticatorScreen()
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Done") { authenticatorOverPage = false }
                            }
                        }
                }
                .environment(model)
            }
            .overlay(alignment: .top) {
                if controller.isLoading {
                    ProgressView(value: controller.progress)
                        .progressViewStyle(.linear)
                        .accessibilityHidden(true)
                }
            }
            .overlay {
                if let problem = controller.problem {
                    ContentUnavailableView {
                        Label("Couldn't open it", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(problem)
                    } actions: {
                        Button("Try again") { controller.retry(state.page) }
                    }
                    .background(Theme.background)
                }
            }
            .overlay(alignment: .bottom) {
                if let toast = wallet.toast {
                    Text(toast)
                        .phoneFont(.secondary)
                        .padding(.horizontal, Theme.Space.lg)
                        .padding(.vertical, Theme.Space.sm)
                        .glassEffect(.regular, in: .capsule)
                        .padding(.bottom, Theme.Space.xl)
                        .transition(.opacity)
                }
            }
            .animation(CopyFeedback.exit, value: wallet.toast)
            .background { Color(uiColor: controller.pageBackground ?? .systemBackground).ignoresSafeArea() }
    }
}

/// A server's page in place, with none of a sheet's chrome: Jamie's screen
/// in a call (`Boxes.screen`, stadeum plans/call-canvas.md §6.5), under the
/// rules a sheet keeps, but no camera or microphone, which the call holds,
/// and no sound before a tap. A page that does not open is told to
/// `failed`, and the call shows the video again.
struct OrgPageInPlace<Page: PhonePage>: View {
    let page: Page
    let failed: () -> Void
    @State private var state: OrgPageState<Page>
    @State private var visible = false

    init(page: Page, failed: @escaping () -> Void) {
        self.page = page
        self.failed = failed
        self._state = State(initialValue: OrgPageState(page: page))
    }

    var body: some View {
        OrgPageBody(state: state, visible: visible, media: false)
            .onAppear { visible = true }
            .onDisappear { visible = false }
            .onChange(of: state.controller.problem != nil) { _, failing in if failing { failed() } }
            .modifier(OrgPagePrompts(controller: state.controller, wallet: state.wallet, location: state.location, mediaPrompts: state.mediaPrompts))
    }
}

/// What a page asks over itself, pushed or full screen: the location
/// question, a download to share, the app wallet's sheets, and a failed save.
private struct OrgPagePrompts<Page: PhonePage>: ViewModifier {
    @Bindable var controller: OrgPageController<Page>
    @Bindable var wallet: PhoneWalletSheets
    @Bindable var location: PageLocationPrompts
    @Bindable var mediaPrompts: PageMediaPrompts

    func body(content: Content) -> some View {
        content
        .sheet(item: $location.asking) { ask in
            PageLocationPromptSheet(host: ask.host) { location.answer($0) }
        }
        .sheet(item: $mediaPrompts.asking) { ask in
            PageMediaPromptSheet(host: ask.host, permissions: ask.permissions) { mediaPrompts.answer($0) }
        }
        .alert("Location is off for Peel", isPresented: Binding(
            get: { location.deniedBySystem != nil }, set: { if !$0 { location.deniedBySystem = nil } }
        )) {
            Button("Settings") { PageLocationAuthorizer.openSettings() }
            Button("Not now", role: .cancel) {}
        } message: {
            Text(location.deniedBySystem.map { String(localized: "\($0) can't get your location until you turn it on for Peel in Settings.") }
                ?? String(localized: "The site can't get your location until you turn it on for Peel in Settings."))
        }
        .sheet(item: $controller.shared) { file in
            ShareSheet(url: file.url).ignoresSafeArea()
        }
        .sheet(item: $wallet.shown) { shown in
            switch shown {
            case .connect(let sheet):
                WalletConnectPhoneSheet(sheet: sheet) { wallet.answer(.init(connect: $0)) }
            case .payment(let sheet):
                WalletPaymentPhoneSheet(sheet: sheet) { wallet.answer(.init(paid: $0)) }
            case .credit(let sheet):
                WalletCreditPhoneSheet(sheet: sheet) { wallet.answer(.init(paid: $0)) }
            }
        }
        .alert("Couldn't save it", isPresented: Binding(
            get: { controller.notice != nil }, set: { if !$0 { controller.notice = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(controller.notice ?? "")
        }
    }
}

/// A file a page's own download saved, to hand to the share sheet.
fileprivate struct OrgPageSharedFile: Identifiable {
    let id = UUID()
    let url: URL
}

/// The iOS share sheet for one file.
private struct ShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// Where a page's downloads wait, each in a folder of its own.
private let orgDownloadsRoot = FileManager.default.temporaryDirectory
    .appendingPathComponent("Peel Org Downloads", isDirectory: true)

/// What the sheet shows of its web view: whether it can go back, is loading
/// (and how far), why a page did not open, and a download to share. Holds the
/// web view weakly and sees it by KVO; owns the temporary folders downloads
/// are saved in and removes them with the sheet.
@MainActor @Observable
fileprivate final class OrgPageController<Page: PhonePage> {
    var canGoBack = false
    var isLoading = false
    var progress = 0.0
    /// Why the page did not open, in the person's words; nil when it did.
    var problem: String?
    /// A download that finished, for the share sheet.
    var shared: OrgPageSharedFile?
    /// A download that failed.
    var notice: String?
    /// The page shows an app other than the one it opened with: a link in
    /// it opened that one here.
    var showsAnotherApp = false
    /// The page's own background (`underPageBackgroundColor`), drawn behind
    /// the web view, into the home-indicator strip below it.
    var pageBackground: UIColor?

    @ObservationIgnored private var page: Page?
    /// The address the last failure was at (`failed`), for Try again.
    @ObservationIgnored private var failedURL: URL?
    @ObservationIgnored private weak var webView: WKWebView?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private var folders: [URL] = []

    /// Where downloads wait, each in a folder of its own.
    static var downloadsRoot: URL { orgDownloadsRoot }

    func attach(_ webView: WKWebView, showing page: Page) {
        self.webView = webView
        self.page = page
        observations = [
            webView.observe(\.url, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.sync() }
            },
            webView.observe(\.canGoBack, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.sync() }
            },
            webView.observe(\.isLoading, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.sync() }
            },
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.sync() }
            },
            webView.observe(\.underPageBackgroundColor, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.sync() }
            },
        ]
    }

    private func sync() {
        guard let webView else { return }
        canGoBack = webView.canGoBack
        isLoading = webView.isLoading
        progress = webView.estimatedProgress
        pageBackground = webView.underPageBackgroundColor
        let shown = webView.url.flatMap { page?.shownApp($0) }
        showsAnotherApp = shown != nil && shown != page.flatMap { $0.shownApp($0.url) }
    }

    func goBack() { webView?.goBack() }

    /// Loads it again where the person went: strut's UI with the page's
    /// bearer (an app at the view it moved to, or another app a link opened),
    /// a file opened in place as it is, and the page's own request with no
    /// address yet.
    func reload(_ page: Page) {
        guard let webView else { return }
        problem = nil
        if let again = page.request(at: webView.url) {
            webView.load(again)
        } else if webView.url != nil {
            webView.reload()
        } else {
            webView.load(page.request)
        }
    }

    /// The page did not open: why, and the address that failed.
    func failed(_ problem: String, at url: URL?) {
        self.problem = problem
        failedURL = url
    }

    /// Loads again what failed, with the page's bearer, when that was strut's
    /// UI (another app a link opened); else where the page is, or its own
    /// request.
    func retry(_ page: Page) {
        problem = nil
        webView?.load(page.request(at: failedURL) ?? page.request(at: webView?.url) ?? page.request)
    }

    /// A folder for one download, readable only by this user.
    func newFolder() -> URL? {
        guard let folder = try? IncomingFiles.newFolder(in: Self.downloadsRoot) else { return nil }
        folders.append(folder)
        return folder
    }

    func remove(_ folder: URL) {
        folders.removeAll { $0 == folder }
        try? FileManager.default.removeItem(at: folder)
    }

    /// The sheet is gone: nothing is kept.
    func cleanUp() {
        observations = []
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders = []
    }
}

/// The web view of an `OrgPageSheet`: a store that keeps nothing, the
/// token's hand-over script, and a navigation policy that keeps it on the
/// server's strut (`Delegate`). The `Coordinator` is what `dismantleUIView`
/// gets: the state and whether it is kept.
fileprivate struct OrgWebView<Page: PhonePage>: UIViewRepresentable {
    let state: OrgPageState<Page>
    let model: AppModel
    /// Whether the sheet is on screen (a page asks only then).
    let visible: Bool
    /// The camera and microphone for strut's own page, and sound without a
    /// tap; none in a call, which holds them.
    let media: Bool
    /// Whether `state` is kept in `PhoneRouter.appPages` across leaves rather
    /// than torn down on dismantle.
    let kept: Bool
    /// Invoked when the person taps an `otpauth://` link inside an embedded app (e.g. Stadeum DevOps).
    /// Handed to the delegate on every update: a kept page's delegate outlives the view that made it.
    let onAuthenticatorLink: (URL) -> Void

    @MainActor final class Coordinator {
        let state: OrgPageState<Page>
        let kept: Bool

        init(state: OrgPageState<Page>, kept: Bool) {
            self.state = state
            self.kept = kept
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(state: state, kept: kept)
    }

    func makeUIView(context: Context) -> TouchWebView {
        if let existing = state.webView {
            existing.removeFromSuperview()
            state.coordinator?.visible = visible
            state.coordinator?.onAuthenticatorLink = onAuthenticatorLink
            return existing
        }
        if state.tornDown { return TouchWebView(frame: .zero) }
        let page = state.page
        let coordinator = Delegate(
            page: page, controller: state.controller, model: model,
            location: state.location, mediaPrompts: state.mediaPrompts, media: media
        )
        coordinator.visible = visible
        coordinator.onAuthenticatorLink = onAuthenticatorLink
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = page.websiteDataStore
        // A page's own `<video playsinline>` (strut's camera sheet's
        // viewfinder) plays in place, not in the system's full-screen player.
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = media ? [] : .audio
        if let script = page.script {
            configuration.userContentController.addUserScript(
                WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        // The one message handler: the app wallet's, for the main frame at the origin Peel loaded.
        let bridge = OrgWalletBridge(
            scope: page.walletScope, place: page.walletPlace, origin: page.url, serves: page.serves, model: model, sheets: state.wallet
        )
        bridge.install(in: configuration)
        let webView = TouchWebView(frame: .zero, configuration: configuration)
        bridge.attach(webView) { [weak webView] in webView?.acted(within: StrutWallet.gestureWindow) ?? false }
        coordinator.wallet = bridge
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        webView.allowsLinkPreview = false
        // The web view ends at the bottom safe area and carries no inset of its
        // own, so the page's viewport is exactly what is visible.
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        // Back from a file strut's viewer opened in place (`createWebViewWith`).
        webView.allowsBackForwardNavigationGestures = true
        state.controller.attach(webView, showing: page)
        state.webView = webView
        state.coordinator = coordinator
        webView.load(page.request)
        return webView
    }

    func updateUIView(_ webView: TouchWebView, context: Context) {
        state.coordinator?.visible = visible
        state.coordinator?.onAuthenticatorLink = onAuthenticatorLink
    }

    static func dismantleUIView(_ webView: TouchWebView, coordinator: Coordinator) {
        if coordinator.kept {
            coordinator.state.pause()
        } else {
            coordinator.state.tearDown()
        }
    }

    /// Where the page may go: anywhere in the server's strut's UI; its own
    /// frames (`srcdoc`, and a data or blob frame, never as the whole page);
    /// a page of the web in a frame strut's own page puts up (its side
    /// panel), which then goes where it likes in that frame but never to
    /// strut, where the person is signed in; any other link elsewhere out to
    /// the system, only from strut's own page or that page of the web (never
    /// from any other frame, which is the server's or an agent's) and only on
    /// the person's own tap; a download only of strut's own page, never of a
    /// frame in it (`OrgPageRules.mayDownload`), saved in a folder of its own
    /// and handed to the share sheet; and no other scheme.
    @MainActor final class Delegate: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
        let page: Page
        private let controller: OrgPageController<Page>
        /// The app wallet's handler on this page.
        var wallet: OrgWalletBridge?
        /// Downloads under way and the folder each saves in.
        private var downloads: [ObjectIdentifier: (download: WKDownload, folder: URL, file: URL?)] = [:]

        private let model: AppModel
        private let location: PageLocationPrompts
        private let mediaPrompts: PageMediaPrompts
        private let authorizer = PageLocationAuthorizer()
        /// The sheet is on screen.
        var visible = false
        private let media: Bool
        /// Where a tapped `otpauth://` link goes (`OrgWebView.onAuthenticatorLink`).
        var onAuthenticatorLink: (URL) -> Void = { _ in }

        init(
            page: Page, controller: OrgPageController<Page>, model: AppModel,
            location: PageLocationPrompts, mediaPrompts: PageMediaPrompts, media: Bool
        ) {
            self.page = page
            self.controller = controller
            self.model = model
            self.location = location
            self.mediaPrompts = mediaPrompts
            self.media = media
        }

        /// The sheet is going: downloads stop and their folders go.
        func finish() {
            // Gone: a question on screen, and any request waiting its turn, end in no.
            visible = false
            mediaPrompts.answer(.init())
            location.answer(.init())
            for entry in downloads.values { entry.download.cancel(nil) }
            downloads = [:]
            controller.cleanUp()
        }

        func webView(
            _ webView: WKWebView, decidePolicyFor action: WKNavigationAction, preferences: WKWebpagePreferences
        ) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
            (policy(for: action, in: webView), preferences)
        }

        private func policy(for action: WKNavigationAction, in webView: WKWebView) -> WKNavigationActionPolicy {
            guard let url = action.request.url, let scheme = url.scheme?.lowercased() else { return .cancel }
            if action.shouldPerformDownload {
                return OrgPageRules.mayDownload(
                    isMainFrame: action.targetFrame?.isMainFrame ?? false,
                    sourceIsMainFrame: action.sourceFrame.isMainFrame,
                    served: page.serves(url)) ? .download : .cancel
            }
            let mainFrame = action.targetFrame?.isMainFrame ?? true
            let fromWeb = !mainFrame && action.isFromWeb(in: webView)
            if page.serves(url) { return fromWeb ? .cancel : .allow }
            switch scheme {
            case "about":
                // The page's own frame (`srcdoc`).
                return .allow
            case "data", "blob":
                return mainFrame ? .cancel : .allow
            case "http", "https":
                // Never an app's own frame: an address can carry what the app read.
                if !mainFrame, fromWeb || action.sourceFrame.isMainFrame { return .allow }
                if action.navigationType == .linkActivated { follow(url, from: action, in: webView) }
                return .cancel
            case "otpauth", "otpauth-migration":
                if action.navigationType == .linkActivated, (webView as? TouchWebView)?.personActed == true {
                    onAuthenticatorLink(url)
                }
                return .cancel
            default:
                return .cancel
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
            let http = response.response as? HTTPURLResponse
            if response.isForMainFrame, let problem = http.flatMap({ OrgPageRules.failure(status: $0.statusCode) }) {
                controller.failed(problem, at: response.response.url)
                return .cancel
            }
            let attachment = http?.value(forHTTPHeaderField: "Content-Disposition")?
                .trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("attachment") == true
            if attachment || !response.canShowMIMEType {
                // The response carries no source frame: a main-frame response
                // is strut's own page's, whose navigation was allowed above.
                let served = response.response.url.map(page.serves) ?? false
                return OrgPageRules.mayDownload(
                    isMainFrame: response.isForMainFrame, sourceIsMainFrame: response.isForMainFrame, served: served)
                    ? .download : .cancel
            }
            return .allow
        }

        func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
            download.delegate = self
        }

        func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
            download.delegate = self
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            controller.problem = nil
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            failed(error)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            failed(error)
        }

        private func failed(_ error: Error) {
            let error = error as NSError
            // A load we cancelled, or turned into a download or a refusal.
            if error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled { return }
            if error.domain == "WebKitErrorDomain" && error.code == 102 { return }
            controller.failed(error.localizedDescription, at: error.userInfo[NSURLErrorFailingURLErrorKey] as? URL)
        }

        // MARK: Downloads

        func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
            guard let folder = controller.newFolder() else {
                controller.notice = String(localized: "There was no room to keep it.")
                return nil
            }
            let file = folder.appendingPathComponent(OrgPageRules.filename(suggestedFilename), isDirectory: false)
            downloads[ObjectIdentifier(download)] = (download, folder, file)
            return file
        }

        func downloadDidFinish(_ download: WKDownload) {
            guard let entry = downloads.removeValue(forKey: ObjectIdentifier(download)), let file = entry.file else { return }
            controller.shared = OrgPageSharedFile(url: file)
        }

        func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
            if let entry = downloads.removeValue(forKey: ObjectIdentifier(download)) { controller.remove(entry.folder) }
            if (error as NSError).code == NSURLErrorCancelled { return }
            controller.notice = String(localized: "The download did not finish.")
        }

        /// `target=_blank` and `window.open`: never a window. One on the server's
        /// strut opens here, Back returning: a link to another app (strut's
        /// page alone hands one to its host) as that app's page alone, with
        /// the token, and only on the person's own tap, since the app is the
        /// server's; a file (its viewer's "open in a new tab", for a file it has
        /// no view of) as it is; anything else of strut's UI (a run, a job)
        /// nowhere. A link elsewhere goes out as a link does.
        func webView(
            _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
            for action: WKNavigationAction, windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            guard let url = action.request.url else { return nil }
            if let scheme = url.scheme?.lowercased(), scheme == "otpauth" || scheme == "otpauth-migration" {
                if (webView as? TouchWebView)?.personActed == true { onAuthenticatorLink(url) }
                return nil
            }
            if page.serves(url) {
                guard action.sourceFrame.isMainFrame else { return nil }
                if page.isUIPage(url) {
                    if (webView as? TouchWebView)?.personActed == true, let link = page.appLink(url, from: webView.url),
                       let there = page.request(for: link) { webView.load(there) }
                } else {
                    webView.load(URLRequest(url: url))
                }
            } else {
                follow(url, from: action, in: webView)
            }
            return nil
        }

        /// The camera or microphone (strut's camera sheet, voice tasks, …):
        /// decided per origin (`PageMedia`), with camera and microphone tracked
        /// separately. Prompts once per origin (Allow / Allow once / Don't
        /// allow), requires the sheet to be visible and Peel active, and keeps
        /// sandboxed iframes and subframes denied.
        func webView(
            _ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
            initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType
        ) async -> WKPermissionDecision {
            let log = PageMediaPrompts.log
            let requestOrigin = PageMedia.origin(scheme: origin.protocol, host: origin.host, port: origin.port)
            let frameOrigin = PageMedia.origin(
                scheme: frame.securityOrigin.protocol, host: frame.securityOrigin.host, port: frame.securityOrigin.port)
            let active = UIApplication.shared.applicationState == .active
            guard requestOrigin == frameOrigin,
                  let siteOrigin = PageMedia.mayAsk(
                      mediaEnabled: media, frameIsMain: frame.isMainFrame, frameOrigin: frameOrigin,
                      pageURL: page.url, pageVisible: visible, appActive: active),
                  let host = page.url.host() else {
                log.info("media denied: not allowed to ask")
                return .deny
            }
            let requested = Self.permissions(for: type)
            // One question at a time: another request waits for the one on screen, then is decided with its answer.
            await mediaPrompts.waitForTurn()
            guard visible, UIApplication.shared.applicationState == .active else {
                log.info("media \(siteOrigin, privacy: .public) denied: sheet no longer active")
                return .deny
            }
            let stored = Dictionary(uniqueKeysWithValues: model.sitePermissions(for: siteOrigin).map { ($0.permission, $0) })
            let once = mediaPrompts.allowedOnce[siteOrigin] ?? []
            switch PageMedia.decide(requested: requested, stored: stored, allowOnce: once) {
            case .deny:
                log.info("media \(siteOrigin, privacy: .public) denied: kept no")
                return .deny
            case .allow:
                log.info("media \(siteOrigin, privacy: .public) granted: kept yes")
                return .grant
            case .ask(let pending):
                let answer = await mediaPrompts.ask(host: host, permissions: pending)
                // The sheet may have gone, or Peel left the front, while it was asked.
                guard visible, UIApplication.shared.applicationState == .active else {
                    log.info("media \(siteOrigin, privacy: .public) denied: sheet no longer active")
                    return .deny
                }
                if answer.remember {
                    for permission in pending {
                        model.decideSitePermission(origin: siteOrigin, permission: permission, allowed: answer.allowed)
                    }
                }
                guard answer.allowed else {
                    log.info("media \(siteOrigin, privacy: .public) denied: person said no")
                    return .deny
                }
                if !answer.remember {
                    mediaPrompts.allowedOnce[siteOrigin, default: []].formUnion(pending)
                }
                log.info("media \(siteOrigin, privacy: .public) granted")
                return .grant
            }
        }

        private static func permissions(for type: WKMediaCaptureType) -> [SitePermission] {
            switch type {
            case .camera: [.camera]
            case .microphone: [.microphone]
            case .cameraAndMicrophone: [.camera, .microphone]
            @unknown default: []
            }
        }

        /// The page asks for the person's location (public from iOS 27; on iOS 26
        /// WebKit asks with the system's own prompts and this is not called).
        /// Peel decides by `PageLocation`: the site is the one Peel loaded,
        /// never what WebKit names (needs the iOS 27 SDK to be the delegate's
        /// witness; an older SDK builds it as a plain method that is never called); a kept no is silent; nothing is asked of
        /// the system until the person said yes. Peel never reads a position.
        @available(iOS 27.0, *)
        func webView(
            _ webView: WKWebView, requestGeolocationPermissionFor origin: WKSecurityOrigin,
            initiatedBy frame: WKFrameInfo
        ) async -> WKPermissionDecision {
            // An opaque origin (a sandboxed srcdoc frame) has no scheme or host to name.
            let opaque = origin.protocol.isEmpty || origin.protocol == "null" || origin.host.isEmpty
            return await geolocationDecision(frameIsMain: frame.isMainFrame, frameURL: frame.request.url, opaque: opaque)
        }

        private func geolocationDecision(frameIsMain: Bool, frameURL: URL?, opaque: Bool) async -> WKPermissionDecision {
            let log = PageLocationAuthorizer.log
            let kind = frameIsMain ? "main" : "frame"
            let active = UIApplication.shared.applicationState == .active
            guard let origin = PageLocation.mayAsk(
                frameIsMain: frameIsMain, frameURL: frameURL, frameOriginIsOpaque: opaque, pageURL: page.url,
                pageVisible: visible, appActive: active),
                let host = page.url.host() else {
                log.info("location \(kind, privacy: .public) denied: not allowed to ask")
                return .deny
            }
            let stored = model.siteLocation(for: origin)
            var precise = stored?.precise ?? false
            switch PageLocation.decide(stored: stored, allowOnce: location.allowedOnce.contains(origin)) {
            case .deny:
                log.info("location \(origin, privacy: .public) \(kind, privacy: .public) denied: kept no")
                return .deny
            case .allow:
                break
            case .ask:
                let answer = await location.ask(host: host)
                // The sheet may have gone, or Peel left the front, while it was asked.
                guard visible, UIApplication.shared.applicationState == .active else { return .deny }
                if answer.remember { model.decideSiteLocation(origin: origin, allowed: answer.allowed, precise: answer.precise) }
                guard answer.allowed else {
                    log.info("location \(origin, privacy: .public) \(kind, privacy: .public) denied: person said no")
                    return .deny
                }
                if !answer.remember { location.allowedOnce.insert(origin) }
                precise = answer.precise
            }
            switch await authorizer.authorize(precise: precise) {
            case .granted:
                log.info("location \(origin, privacy: .public) \(kind, privacy: .public) granted")
                return .grant
            case .denied:
                log.info("location \(origin, privacy: .public) \(kind, privacy: .public) denied: system")
                location.deniedBySystem = host
                return .deny
            }
        }

        /// The page's process ended (memory, a crash): loaded again, with its
        /// token, where it was when that is strut's UI (an app at its view).
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            webView.load(page.request(at: webView.url) ?? page.request)
        }

        /// Only from strut's own page, or a page of the web in its side panel,
        /// and on the person's own tap: a script's `click()` is `linkActivated`
        /// too, and any other frame holds what the server or an agent wrote.
        private func follow(_ url: URL, from action: WKNavigationAction, in webView: WKWebView) {
            guard action.sourceFrame.isMainFrame || action.isFromWeb(in: webView),
                  (webView as? TouchWebView)?.personActed == true, url.scheme == "https" || url.scheme == "http" else { return }
            UIApplication.shared.open(url)
        }
    }
}

/// A web view that knows when the person last touched it: touches UIKit
/// delivers, which no script on the page can make.
fileprivate final class TouchWebView: WKWebView {
    private var lastTouch: ContinuousClock.Instant?

    /// The person touched it within the last second.
    var personActed: Bool { acted(within: .seconds(1)) }

    /// The person touched it within `window`: the app wallet's sheets open
    /// only then (`OrgWalletBridge`).
    func acted(within window: Duration) -> Bool { lastTouch.map { .now - $0 < window } ?? false }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if event?.type == .touches { lastTouch = .now }
        return super.hitTest(point, with: event)
    }
}
