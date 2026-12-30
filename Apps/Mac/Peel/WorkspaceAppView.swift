import AppKit
import PeelAgent
import PeelCore
import PeelUI
import SwiftUI
import WebKit

/// An app in the detail column, the person's own or a peer's
/// (strut's plans/apps.md §7.4): Peel's own strut's UI showing the app's
/// page and nothing else (`MemoryServer.page(of:)`). strut frames the page in
/// a sandboxed frame and, for a peer's, relays its calls to the peer with
/// the person's token, which Peel never holds. strut's UI is the strut Peel
/// ships; the page in its frame is the app's own.
struct WorkspaceAppView: View {
    @Environment(AppModel.self) private var model
    let app: WorkspaceApp
    /// The person's own app's versions (`AppVersionsControl`); another
    /// strut's are its own to change, so none.
    @State private var versions: AppVersions?
    /// A change of what is live is under way: none other until strut answers.
    @State private var changing = false

    private var place: AppPlace { model.appPlaces[app.id] ?? AppPlace() }

    private var previewingBinding: Binding<String?> {
        Binding(
            get: { model.appPlaces[app.id]?.previewing },
            set: { model.appPlaces[app.id, default: AppPlace()].previewing = $0 }
        )
    }

    var body: some View {
        let place = self.place
        VStack(spacing: 0) {
            DetailHeader(title: app.title, subtitle: subtitle, tag: app.serverTag) {
                WorkspaceApp.headerIcon(app.icon)
            } trailing: {
                // The chip says what the status would, but problems.
                if versions == nil || app.problems > 0 { AppStatus(app: app) }
                if let versions {
                    AppVersionsControl(title: app.title, versions: versions, previewing: previewingBinding, busy: changing,
                                       change: change)
                }
                PublishAppButton(app: app)
                FavoriteButton(app: app)
                IconButton("arrow.up.forward.app", help: String(localized: "Open in new window")) { openInNewWindow() }
                    .disabled(model.memoryServer == nil)
                IconButton("arrow.clockwise", help: String(localized: "Reload")) {
                    model.appPlaces[app.id, default: AppPlace()].loads += 1
                }
                if let menu = model.moreMenu(app) {
                    MenuButton(systemImage: "ellipsis", help: String(localized: "More"), source: "app-more") { menu }
                }
            }
            if let previewing = place.previewing, let versions {
                AppPreviewBar(shown: previewing, live: versions.active) { model.appPlaces[app.id]?.previewing = nil }
            }
            if let server = model.memoryServer, let page = server.page(of: app, version: place.previewing, input: place.input) {
                let id = AppPageID(app: app.id, previewing: place.previewing, server: server, loads: place.loads, opened: place.opened)
                AppPage(page: StrutPage(url: page, server: server, name: app.title), id: id, pages: model.appPages,
                        moved: { [model, app] input in
                            if model.appPlaces[app.id]?.input != input { model.appPlaces[app.id, default: AppPlace()].input = input }
                        },
                        openApp: { [model] in model.open($0) })
                    // Another app, a preview, strut started again (a new port and key), Reload,
                    // a change of what is live made here, or a link opening it at a view: a new
                    // page, at the view the last one had reached; not a publish or a
                    // rename, which would lose what the page holds.
                    .id(id)
            } else {
                EmptyState(String(localized: "Apps open on Peel's own strut, which is not running."))
            }
        }
        // Read again when the listing says something moved (a new version, a new live one or
        // release), and on Reload: what the live release locked moves on without the listing.
        .task(id: VersionsID(app: app.id, live: app.version, newest: app.newest, release: app.release,
                             server: model.memoryServer, loads: place.loads)) {
            await readVersions()
        }
        // Here, not on the button, which is no view at all while there is nothing to publish.
        .task(id: PublishedID(app: app, servers: model.publishServers(app).map(\.url), loads: place.loads)) {
            await model.readPublished(app)
        }
    }

    private func openInNewWindow() {
        let place = self.place
        guard let server = model.memoryServer,
              let page = server.page(of: app, version: place.previewing, input: place.input) else { return }
        StrutAppWindows.shared.show(StrutPage(url: page, server: server, name: app.title), link: model.web.linkAction,
                                    model: model, openApp: { [model] in model.open($0) })
    }

    /// The version, when the chip does not show it; the source is the tag's.
    private var subtitle: String? {
        versions == nil ? app.version : nil
    }

    private func readVersions() async {
        guard app.hasVersions, let server = model.memoryServer else {
            versions = nil
            return
        }
        // A read that fails keeps what was read: the chip stays as it was.
        guard let read = try? await AutomationsClient(server: server).versions(of: app.name), !Task.isCancelled else { return }
        versions = read
        // The version shown here went live elsewhere: it is everyone's page now.
        if model.appPlaces[app.id]?.previewing == read.active { model.appPlaces[app.id]?.previewing = nil }
    }

    /// Asks strut to change what everyone opens; once it has, the live page
    /// and its versions, read here rather than waiting for the listing.
    private func change(_ target: AppLiveTarget, done: String) {
        guard !changing else { return }
        changing = true
        Task {
            if await model.makeLive(app, target, done: done) {
                var place = model.appPlaces[app.id, default: AppPlace()]
                place.previewing = nil
                place.loads += 1
                model.appPlaces[app.id] = place
            }
            changing = false
        }
    }

    private struct PublishedID: Hashable {
        let app: WorkspaceApp
        let servers: [URL]
        let loads: Int
    }

    private struct VersionsID: Hashable {
        let app: String
        let live: String?
        let newest: String?
        let release: String?
        let server: MemoryServer?
        let loads: Int
    }
}

/// Which page of an app a web view shows: another of any of these is another page.
struct AppPageID: Hashable {
    let app: String
    let previewing: String?
    let server: MemoryServer
    let loads: Int
    /// `AppPlace.opened`.
    let opened: Int
}

/// Which page of a linked Stadeum server's app a web view shows (`BoxAppView`):
/// another of any of these is another page.
struct BoxPageID: Hashable {
    let app: String
    let box: URL
    let loads: Int
}

/// Key for a kept app web view on the Mac (`AppModel.appPages`): either Peel's
/// own strut's app (`WorkspaceAppView`) or a linked Stadeum server's app (`BoxAppView`).
enum AppPageKey: Hashable {
    case local(AppPageID)
    case box(BoxPageID)
}

/// A kept app web view and its coordinator (held weakly by `WKWebView`).
enum KeptAppPage {
    case local(view: InputWebView, coordinator: AppPage.Coordinator)
    case box(view: KeyedWebView, coordinator: BoxPageView.Coordinator)
}

/// Where an app's page is (`AppModel.appPlaces`): the view it shows, as
/// strut keeps it in the page's address (`?input=`, strut's plans/apps.md
/// §7.1), which a page made again (Reload, a closed one shown again, a
/// preview) opens at; how many times a link has opened the app at a view,
/// each a new page there; and the reload count / previewed version so
/// switching sections keeps the same `KeepAlive` key instead of reloading.
struct AppPlace: Hashable {
    var input: String?
    var opened = 0
    var loads = 0
    var previewing: String?

    mutating func open(at input: String?) {
        self.input = input
        opened += 1
    }
}

/// The web views of the apps shown lately, kept while the person is in
/// another destination so the page keeps what it holds (`AppModel.appPages`).
/// A view's coordinator is its delegate, which a web view holds weakly, so
/// it is kept with it.
typealias AppPages = KeepAlive<AppPageKey, KeptAppPage>

extension AppPages {
    /// Three apps at most: the one shown longest ago is closed.
    static func make() -> AppPages {
        KeepAlive(limit: 3) { kept in
            switch kept {
            case .local(let view, let coordinator):
                coordinator.wallet?.detach()
                view.stopLoading()
                view.navigationDelegate = nil
                view.uiDelegate = nil
            case .box(let view, _):
                view.keys = nil
                view.stopLoading()
                view.navigationDelegate = nil
                view.uiDelegate = nil
                view.configuration.userContentController.removeAllUserScripts()
            }
        }
    }
}

/// The web view under an app: strut's UI from Peel's own strut, on a store
/// that keeps nothing (the key it is handed lives in the tab's session
/// storage, and goes with the view), limited as the web pane is
/// (`WebPane.limit`), and kept to `StrutPage`'s rules: a link out of the page
/// opens beside it as a message's link does, and one to another app goes to
/// `openApp`, only right after the person clicked or typed in it, since the
/// page's scripts are the app's own. Where the page moves to in place is
/// told to `moved`. No download, camera or microphone. Its one message
/// handler is the app wallet's (`StrutWalletBridge`).
struct AppPage: NSViewRepresentable {
    let page: StrutPage
    let id: AppPageID
    let pages: AppPages
    /// The view the page moved to (its `?input=`; nil for its first).
    let moved: (String?) -> Void
    let openApp: (StrutAppLink) -> Void
    @Environment(\.openURL) private var openURL
    @Environment(AppModel.self) private var model

    func makeCoordinator() -> Coordinator {
        Coordinator(page: page, open: openURL, moved: moved, openApp: openApp)
    }

    func makeNSView(context: Context) -> InputWebView {
        let kept = pages.value(for: .local(id), owner: id.app) {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            WebPane.limit(configuration)
            let wallet = StrutWalletBridge.install(in: configuration, for: page, model: model)
            let view = InputWebView(frame: .zero, configuration: configuration)
            wallet?.attach(view)
            context.coordinator.wallet = wallet
            view.navigationDelegate = context.coordinator
            view.uiDelegate = context.coordinator
            // A force click's preview would load a link outside these rules.
            view.allowsLinkPreview = false
            context.coordinator.watch(view)
            view.load(URLRequest(url: page.url))
            return .local(view: view, coordinator: context.coordinator)
        }
        guard case .local(let view, _) = kept else { preconditionFailure("local key held non-local page") }
        // Kept from a time it was shown before: it is put in the new place.
        view.removeFromSuperview()
        return view
    }

    func updateNSView(_ view: InputWebView, context: Context) {}

    /// The view stays in `pages`, which closes it when it is no longer wanted.
    static func dismantleNSView(_ view: InputWebView, coordinator: Coordinator) {}

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        private let page: StrutPage
        private let open: OpenURLAction
        private let moved: (String?) -> Void
        private let openApp: (StrutAppLink) -> Void
        private var crashes = CrashReload()
        private var moves: NSKeyValueObservation?
        /// The app wallet's handler on this page, if it shows an app.
        var wallet: StrutWalletBridge?

        init(page: StrutPage, open: OpenURLAction, moved: @escaping (String?) -> Void,
             openApp: @escaping (StrutAppLink) -> Void) {
            self.page = page
            self.open = open
            self.moved = moved
            self.openApp = openApp
        }

        /// strut's page moves within the app in place, the view in its
        /// address (`?input=`): each one is where the app is now.
        func watch(_ view: WKWebView) {
            moves = view.observe(\.url, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.pageMoved(to: view.url) }
            }
        }

        private func pageMoved(to url: URL?) {
            guard let url, let shown = page.shownApp, let here = page.server.appLink(url, from: nil), here.app == shown else { return }
            moved(here.input)
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            page.policy(for: action, in: webView, open: open, downloads: false)
        }

        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
            StrutPage.policy(for: response, downloads: false)
        }

        func webView(
            _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
            for action: WKNavigationAction, windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            page.newWindow(for: action, from: webView, open: open, download: nil, openApp: openApp)
            return nil
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            // With the key, which strut's UI took out of the address it shows, at the view it was on.
            if crashes.again() { webView.load(URLRequest(url: page.url(at: webView.url))) }
        }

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
    }
}
