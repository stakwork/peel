import AppKit
import PeelCore
import PeelUI
import SwiftUI

/// A linked Stadeum server's app in the detail column, opened from Apps
/// (docs/box-apps.md): that server's own strut UI showing the app alone, as
/// its member (`Boxes.page(of:app:title:)`, the token checked first), in
/// `KeptBoxPage` (sharing `BoxPageView`'s web view and rules, kept alive in
/// `AppModel.appPages` while another destination shows so switching to Chats
/// and back never reloads the page). Its title, where it comes from, the star,
/// Reload, and Run on this Mac for one that keeps its data there; no versions,
/// Share or window of its own, and no app wallet (the Mac's is for Peel's own
/// strut's pages).
struct BoxAppView: View {
    @Environment(AppModel.self) private var model
    let app: WorkspaceApp
    let link: BoxLink
    @State private var page: OrgPageRequest?
    /// Why it did not open, in words.
    @State private var problem: String?

    private var boxID: BoxPageID {
        BoxPageID(app: app.id, box: link.url, loads: model.appPlaces[app.id]?.loads ?? 0)
    }

    var body: some View {
        let id = boxID
        let key = AppPageKey.box(id)
        let hasKept = model.appPages.contains(key)
        VStack(spacing: 0) {
            DetailHeader(title: app.title, subtitle: app.version, tag: app.serverTag) {
                WorkspaceApp.headerIcon(app.icon)
            } trailing: {
                if model.offersToRunHere(app, on: link) { RunHereButton(app: app, link: link) }
                FavoriteButton(app: app)
                IconButton("arrow.clockwise", help: String(localized: "Reload")) { reload() }
            }
            if let problem {
                EmptyState(problem)
            } else if hasKept || page != nil {
                KeptBoxPage(page: page, id: id, pages: model.appPages) {
                    problem = String(localized: "\(app.title) didn't load.")
                }
                .id(id)
            } else {
                EmptyState(String(localized: "Loading…"))
            }
        }
        .task(id: id) {
            guard !model.appPages.contains(AppPageKey.box(id)) else { return }
            page = nil
            problem = nil
            do {
                page = try await model.boxes.page(of: link, app: app.name, title: app.title)
            } catch is CancellationError {
            } catch {
                problem = PeelError.noted(error, couldNot: String(localized: "open \(app.title)"))
            }
        }
    }

    private func reload() {
        problem = nil
        page = nil
        model.appPages.evict(owners: { $0 == app.id })
        model.appPlaces[app.id, default: AppPlace()].loads += 1
    }
}

/// The web view under a linked Stadeum server's app (`BoxAppView`), kept in
/// `AppModel.appPages` across section switches so returning to Apps restores
/// the live web view right where the person left it.
private struct KeptBoxPage: NSViewRepresentable {
    /// Needed only when creating the web view; nil when re-attaching a kept one.
    let page: OrgPageRequest?
    let id: BoxPageID
    let pages: AppPages
    let failed: () -> Void
    @Environment(\.openURL) private var openURL

    @MainActor
    final class Holder {
        var coordinator: BoxPageView.Coordinator?
        var key: AppPageKey?
        weak var pages: AppPages?

        func attach(_ coordinator: BoxPageView.Coordinator, key: AppPageKey, pages: AppPages) {
            self.coordinator = coordinator
            self.key = key
            self.pages = pages
        }
    }

    func makeCoordinator() -> Holder { Holder() }

    func makeNSView(context: Context) -> KeyedWebView {
        let key = AppPageKey.box(id)
        let onFailure: () -> Void = { [weak pages, failed] in
            pages?.evict(where: { $0 == key })
            failed()
        }
        if case .box(let view, let coordinator)? = pages.existing(for: key) {
            // Touch recency in KeepAlive without recreating.
            _ = pages.value(for: key, owner: id.app) { .box(view: view, coordinator: coordinator) }
            coordinator.failed = onFailure
            context.coordinator.attach(coordinator, key: key, pages: pages)
            view.removeFromSuperview()
            return view
        }
        guard let page else { return KeyedWebView(frame: .zero) }
        let kept = pages.value(for: key, owner: id.app) {
            let coordinator = BoxPageView.Coordinator(page: page, open: openURL, failed: onFailure)
            let view = BoxPageView.makeWebView(page: page, coordinator: coordinator, keys: { _ in })
            return .box(view: view, coordinator: coordinator)
        }
        guard case .box(let view, let coordinator) = kept else { preconditionFailure("box key held non-box page") }
        coordinator.failed = onFailure
        context.coordinator.attach(coordinator, key: key, pages: pages)
        view.removeFromSuperview()
        return view
    }

    func updateNSView(_ view: KeyedWebView, context: Context) {
        let key = AppPageKey.box(id)
        context.coordinator.coordinator?.failed = { [weak pages, failed] in
            pages?.evict(where: { $0 == key })
            failed()
        }
    }

    /// The view stays in `pages`, which closes it when it is no longer wanted.
    static func dismantleNSView(_ view: KeyedWebView, coordinator: Holder) {
        let key = coordinator.key
        let pages = coordinator.pages
        coordinator.coordinator?.failed = { [weak pages] in
            if let key { pages?.evict(where: { $0 == key }) }
        }
    }
}
