import Foundation
import PeelCore

/// The person's favorite apps, starred on the Mac (Tom, 2026-11-27: the
/// Apps column's Favorites; pins are the rail's, for pages): one list, kept
/// with the account's sidebar layout as `ChatSections.Layout.pinnedApps`,
/// so the apps pinned before, the iPhone's and the Mac's sidebar's, come
/// back as favorites. Only the ids are kept: the person's own are read
/// from Peel's strut and a linked Stadeum server's from that server, so a
/// favorite shows once its strut answers, and one no longer listed does
/// not show.
extension AppModel {
    /// Whether `app` is one of the person's favorites.
    public func isPinned(_ app: WorkspaceApp) -> Bool {
        sidebarLayout.isPinned(app.id)
    }

    /// Makes `app` a favorite (last) or takes it out, kept with the
    /// account's sidebar layout.
    public func setPinned(_ app: WorkspaceApp, _ pinned: Bool) {
        var layout = sidebarLayout
        layout.setPinned(app.id, pinned)
        if layout != sidebarLayout { sidebarLayout = layout }
    }

    /// The favorites still listed, A–Z by title, as the lists beside them
    /// are (Tom, 2026-11-27).
    public var favoriteApps: [WorkspaceApp] {
        WorkspaceApp.byTitle(sidebarLayout.pinned(apps))
    }

    /// Every app listed: the person's own (`localApps.apps`),
    /// then the linked Stadeum servers' (`boxes`, docs/box-apps.md), each A–Z.
    /// A server's app that runs on this Mac is listed once, as the Mac's.
    public var apps: [WorkspaceApp] {
        WorkspaceApp.ownFirst(localApps.apps + boxes.listedApps.filter { copy(of: $0) == nil })
    }

    /// The copy on this Mac of `app`, a linked server's that shares its data:
    /// one app, listed once. One that doesn't is two, each with its own.
    public func copy(of app: WorkspaceApp) -> WorkspaceApp? {
        app.shared ? here(app) : nil
    }

    /// A linked server's `app` as it runs on this Mac, whatever it shares.
    public func here(_ app: WorkspaceApp) -> WorkspaceApp? {
        guard let box = app.box else { return nil }
        return localApps.apps.first { $0.name == app.name && server(of: $0)?.url == box }
    }

    /// The linked server `app`, on this Mac, was added from; nil once unlinked.
    public func server(of app: WorkspaceApp) -> BoxLink? {
        app.home.flatMap { home in boxes.links.first { $0.peerID == home } }
    }

    /// Every linked server's app that runs on this Mac, its copy in its
    /// place: whoever added it, Peel or the agent.
    public func moveToCopies() {
        for app in boxes.listedApps { if let here = copy(of: app) { move(app, to: here) } }
    }

    /// Puts `new` where `old` was a favorite, was opened lately or is open:
    /// one app, run somewhere else.
    public func move(_ old: WorkspaceApp, to new: WorkspaceApp) {
        var layout = sidebarLayout
        if layout.isPinned(old.id) {
            layout.setPinned(old.id, false)
            layout.setPinned(new.id, true)
        }
        if layout.recentApps.contains(old.id) {
            layout.recentApps = layout.recentApps.filter { $0 != new.id }.map { $0 == old.id ? new.id : $0 }
        }
        if layout != sidebarLayout { sidebarLayout = layout }
        if destination == .showing(old) { destination = .showing(new) }
    }
}

/// The apps opened last (Recent in Apps' column) and the pages pinned
/// above the chats, kept with the account's sidebar layout.
extension AppModel {
    /// The apps opened last that are still listed, newest first: Recent in
    /// Apps' column.
    public var recentApps: [WorkspaceApp] {
        let listed = Dictionary(apps.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return sidebarLayout.recentApps.compactMap { listed[$0] }
    }

    /// The app with key `id` (`WorkspaceApp.id`) was opened, kept with the
    /// account's sidebar layout for Recent.
    public func noteOpenedApp(_ id: String) {
        var layout = sidebarLayout
        layout.noteOpened(id)
        if layout != sidebarLayout { sidebarLayout = layout }
    }

    /// Whether the page `key` (threads, mentions) is pinned above the chats.
    public func isPagePinned(_ key: String) -> Bool {
        sidebarLayout.pinnedPages.contains(key)
    }

    /// Pins the page `key` or takes it off, kept with the account's sidebar
    /// layout.
    public func setPagePinned(_ key: String, _ pinned: Bool) {
        var layout = sidebarLayout
        layout.setPagePinned(key, pinned)
        if layout != sidebarLayout { sidebarLayout = layout }
    }
}

/// The iPhone's Recent row. The iPhone no longer pins apps (Tom,
/// 2026-11-26): Apps and its Recent row are the way in.
extension AppModel {
    /// The apps opened last that are still listed, newest first, at most
    /// `limit`: Recent in the iPhone's Apps.
    public func recentApps(limit: Int = 5) -> [WorkspaceApp] {
        Array(recentApps.prefix(limit))
    }
}
