import PeelCore
import PeelUI
import SafariServices
import SwiftUI
import UIKit

/// The tab bar (docs/design/iphone.md, decision 1): Chats, Payments, Apps,
/// You. Search is a button in Chats' bar, not a tab. Each tab is its own `NavigationStack` with
/// large titles; which tab and what each has pushed is `PhoneRouter`'s.
struct MainTabs: View {
    @Environment(AppModel.self) private var model
    @Environment(PhoneRouter.self) private var router

    /// Apart from `body`: with its modifiers on the same expression, the
    /// compiler gives up type-checking it (Xcode 27.3).
    @ViewBuilder private var tabs: some View {
        @Bindable var router = router
        TabView(selection: $router.tab) {
            Tab("Chats", systemImage: "bubble.left.and.bubble.right", value: PhoneTab.chats) {
                ChatsTab()
            }
            // The Dock badge's count; blue (the tab bar appearance, `PeelPhoneApp`).
            .badge(model.unreadCount)
            Tab("Payments", systemImage: "bolt", value: PhoneTab.payments) {
                PaymentsTab(model: model)
            }
            // Sats just received, "+350", as the Mac's Payments row shows them.
            .badge(model.money.recentMsat > 0 ? Text(Sats.signed(msat: model.money.recentMsat, incoming: true)) : nil)
            Tab(String(localized: "Apps"), systemImage: "square.grid.2x2", value: PhoneTab.apps) {
                NavigationStack(path: $router.apps) {
                    AppsScreen()
                        .onCallBannerInset()
                        .navigationDestination(for: AppsRoute.self) { route in
                            switch route {
                            case .org(let page, let key):
                                if let state = router.existingOrgState(for: key) {
                                    OrgPageSheet(page: page, leave: leaveApp, kept: state)
                                        .safeAreaInset(edge: .top, spacing: 0) {
                                            if let preview = page.preview { AppPreviewBanner(preview: preview) }
                                        }
                                }
                            case .visit(let page, let key):
                                if let state = router.existingPublicState(for: key) {
                                    OrgPageSheet(page: page, appTitle: model.openedAppTitle(page.link), leave: leaveApp, kept: state)
                                }
                            }
                        }
                }
            }
            Tab(value: PhoneTab.you) {
                YouTab()
            } label: {
                Label {
                    Text("You")
                } icon: {
                    YouTabIcon(selected: router.tab == .you)
                }
            }
            // Until the twelve words are checked (You's Back up now).
            .badge(model.wordsConfirmed ? nil : Text(verbatim: "!"))
        }
    }

    var body: some View {
        @Bindable var router = router
        tabs
        // A link or a deliverable from a chat: full screen over it, ✕ to close (Apps pushes its own).
        .fullScreenCover(item: $router.orgPage) { page in
            OrgPageSheet(page: page)
        }
        .sheet(item: $router.webSheet) { target in
            SafariSheet(url: target.url)
                .ignoresSafeArea()
        }
        // A long message whole (`AppModel.openReader`): over the chat or thread it is in.
        .sheet(item: Binding(get: { model.reader }, set: { if $0 == nil { model.closeReader() } })) { message in
            SheetStack { MessageReaderSheet(message: message) }
        }
        // The Join sheet a tapped tribe link asked for (`AppModel.openTribeLink`).
        .sheet(isPresented: Binding(
            get: { model.joiningTribeLink != nil },
            set: { if !$0 { model.joiningTribeLink = nil } }
        )) {
            SheetStack { JoinTribeSheet(link: model.joiningTribeLink ?? "") }
        }
        .environment(\.openURL, OpenURLAction { url in
            // External browser button on a link block opens directly in Safari.
            if WebPage.isExternalLink(url) {
                if let target = WebPage.externalTarget(from: url) {
                    UIApplication.shared.open(target)
                }
                return .handled
            }
            // Authenticator setup links open Peel's confirmation sheet directly.
            if let scheme = url.scheme?.lowercased(), scheme == "otpauth" || scheme == "otpauth-migration",
               router.open(peelLink: url) { return .handled }
            // A tribe link opens in Peel: its chat, or the Join sheet filled in; never the system's.
            if model.openTribeLink(url.absoluteString) { return .handled }
            // A public app's link opens in Peel (queued while locked), never in the system's browser.
            if PublicAppLink(peelLink: url) != nil, router.open(peelLink: url) { return .handled }
            // A Stadeum sign-in link opens Peel's confirmation sheet directly.
            if url.scheme?.lowercased() == "peel", url.host?.lowercased() == "stadeum",
               router.open(peelLink: url) { return .handled }
            // A linked box's app link (?app=...) opens authenticated in Peel's OrgPageSheet.
            if let (box, link) = model.boxes.appLink(for: url) {
                Task { if let page = await model.boxes.page(of: box, link: link) { router.orgPage = page } }
                return .handled
            }
            // Regular web links open in Peel's in-app Safari sheet.
            if let web = WebPage.address(url) {
                router.webSheet = WebSheetTarget(url: web)
                return .handled
            }
            return .systemAction
        })
        // Its box no longer linked: the page and its token go.
        .onChange(of: model.boxes.links) { closeGoneOrgPage() }
        // An app no longer listed keeps no page.
        .onChange(of: model.boxes.listedApps.map(\.id)) { _, listed in
            router.evictUnlistedBoxApps(listed: Set(listed))
        }
        // A box's link waiting for the person's yes (`Boxes.asking`): nothing
        // is signed without it. The alert's buttons answer it; no other way shuts it.
        .alert(
            model.boxes.asking.map(BoxWords.title) ?? "",
            isPresented: Binding(get: { model.boxes.asking != nil }, set: { _ in })
        ) {
            Button("Link") { model.boxes.accept() }
            Button("Cancel", role: .cancel) { model.boxes.decline() }
        }
        .sheet(isPresented: Binding(
            get: { model.stadeumSignIn.isPresented },
            set: { if !$0 { model.stadeumSignIn.dismiss() } }
        ), onDismiss: {
            model.stadeumSignIn.askNext()
            // Asked over You, as a scanned box's link is: what came of it shows there.
            if model.boxes.asking != nil {
                router.tab = .you
                router.you = []
            }
        }) {
            StadeumSignInSheet()
                .environment(model)
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
        }
    }

    /// Back from an app pushed in Apps, to the list.
    private func leaveApp() {
        if !router.apps.isEmpty { router.apps.removeLast() }
    }

    private func closeGoneOrgPage() {
        let gone = { (page: OrgPageRequest) in !model.stillShows(page) }
        if let page = router.orgPage, gone(page) { router.orgPage = nil }
        // One pushed in Apps leaves the stack the same way.
        if router.apps.contains(where: { if case .org(let page, _) = $0 { gone(page) } else { false } }) {
            router.apps.removeAll { if case .org(let page, _) = $0 { gone(page) } else { false } }
        }
        router.evictUnlinkedBoxes(linked: Set(model.boxes.links.map(\.url)))
    }
}

/// Your photo at 30 pt as the You tab's icon, larger than a glyph (Tom);
/// your initial on your colour without a photo. Selected, a 2 pt accent
/// ring and a thin gap are drawn inside its edge, not outside it, where
/// they ran into the tab's label. A tab bar draws only images, so it is
/// rendered to one.
private struct YouTabIcon: View {
    @Environment(AppModel.self) private var model
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var colorScheme
    let selected: Bool
    @State private var image: UIImage?

    private static let side: CGFloat = 30
    private static let ring: CGFloat = 2

    /// What the image is drawn from: drawn again only when one changes.
    private struct Key: Hashable {
        let name: String
        let photo: String?
        let hue: PersonHue
        let selected: Bool
        let scale: CGFloat
        let scheme: ColorScheme
    }

    var body: some View {
        let key = Key(name: model.me.avatarName, photo: model.myPhotoURL, hue: model.myHue,
                      selected: selected, scale: displayScale, scheme: colorScheme)
        Image(uiImage: image ?? UIImage())
            .renderingMode(.original)
            .accessibilityHidden(true)
            .task(id: key) {
                // Initials (or the cached photo) at once, as the fallback.
                image = Self.render(key)
                // `Avatar` draws a photo only once it is in the cache, and a
                // fetch at launch can fail: try again, a few times, slower.
                guard let photo = key.photo?.httpsOnly.flatMap(URL.init),
                      ImageCache.photos.cached(photo: photo) == nil else { return }
                var delay: UInt64 = 1
                for _ in 0..<5 {
                    if Task.isCancelled { return }
                    _ = await ImageCache.photos.image(photo: photo)
                    if ImageCache.photos.cached(photo: photo) != nil { break }
                    try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                    delay *= 2
                }
                if Task.isCancelled { return }
                if ImageCache.photos.cached(photo: photo) != nil { image = Self.render(key) }
            }
    }

    private static func render(_ key: Key) -> UIImage? {
        let icon = Avatar(name: key.name, url: key.photo, size: side, hue: key.hue)
            .overlay {
                if key.selected {
                    // Inside the photo's edge, so the icon stays 30 pt and
                    // clear of the label: the ring, then a gap in the page's colour.
                    Circle().strokeBorder(Theme.accent, lineWidth: ring)
                    Circle().inset(by: ring).strokeBorder(Theme.background, lineWidth: 1.5)
                }
            }
        let renderer = ImageRenderer(content: icon.environment(\.colorScheme, key.scheme))
        renderer.scale = key.scale
        return renderer.uiImage?.withRenderingMode(.alwaysOriginal)
    }
}

/// In-app web sheet presented when opening a message link block's sidebar/in-app action on iOS.
private struct SafariSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

