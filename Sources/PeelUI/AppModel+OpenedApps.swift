import Foundation
import PeelCore

/// The public apps opened here stay in Apps (docs/phases/13-worker-invite-iphone.md):
/// a worker's Tasks, opened from an invite, is found again under "Apps you
/// opened" with no Stadeum server linked, until Disconnect in You › Connected apps
/// forgets it with its connection.
extension AppModel {
    /// Follows the stored list for the account's life (started with the wallet).
    func openedAppsTask(_ storage: Storage) -> Task<Void, Never> {
        let engine = engine
        return Task { [weak self] in
            do {
                for try await apps in storage.openedPublicAppUpdates() {
                    guard let self, self.engine === engine else { return }
                    // An address today's rules refuse is left out.
                    self.openedApps = apps.filter { $0.link != nil }
                }
            } catch {}
        }
    }

    /// A public app is about to come on screen, whichever way it was reached:
    /// kept for Apps, and, when a worker's invite link named it (`invited`)
    /// during new-account onboarding, its sign-in granted as you before it
    /// loads (`WalletHost.grantInvitePage`), so its sign-in asks nothing. Only
    /// that link on a newly created account is granted: never a `peel://open`
    /// link, an open from Apps, or a link tapped on an existing account.
    public func openingPublicApp(_ link: PublicAppLink, invited: Bool) {
        guard let engine else { return }
        let storage = engine.storage
        let grantInvite = invited && onboardingInviteOrigin == link.origin
        if invited { onboardingInviteOrigin = nil }
        do {
            let synced = try storage.rememberPublicApp(link, at: Int64(Date().timeIntervalSince1970))
            if grantInvite {
                try WalletHost.grantInvitePage(
                    link,
                    forNewAccount: true,
                    storage: storage,
                    now: Int64(Date().timeIntervalSince1970)
                )
            }
            if synced { Task { await engine.publicAppsChanged() } }
        } catch {
            notice = PeelError.noted(error, couldNot: String(localized: "keep the app", table: "Shared"))
        }
        refreshTitle(of: link, engine: engine)
    }

    /// Asks the seller for the app's title and icon at every opening, so rows
    /// made before it (and sessions that never sign in again) are named and
    /// drawn. Failures are silent: the old title and icon stay.
    private func refreshTitle(of link: PublicAppLink, engine: Engine) {
        let storage = engine.storage
        Task {
            guard let listing = try? await link.appListing() else { return }
            let seller = link.seller.absoluteString
            let app = link.app ?? ""
            var changed = false
            if (try? storage.setPublicAppIcon(seller: seller, app: app, icon: listing.icon)) == true { changed = true }
            if let title = listing.title {
                if (try? storage.setPublicAppTitle(seller: seller, app: app, title: title)) == true { changed = true }
                // An invite's placeholder connection (titled by its place) is named as a first sign-in would.
                let key = WalletScope.origin(link.origin).key
                if var held = try? storage.walletConnection(key: key), held.title == held.place, held.title != title {
                    held.title = title
                    try? storage.saveWalletConnection(held)
                }
            }
            if changed { await engine.publicAppsChanged() }
        }
    }

    /// What an app pushed in Apps is called in its bar: its row's title, never
    /// its host (a host over the page reads as a browser's address bar); nil
    /// until the seller has named it.
    public func openedAppTitle(_ link: PublicAppLink) -> String? {
        guard let app = openedApps.first(where: { $0.seller == link.seller.absoluteString && $0.app == (link.app ?? "") }) else { return nil }
        return app.title == link.host ? nil : app.title
    }

    /// Takes one app off Apps' list; its connection stays.
    public func forgetOpenedApp(_ app: OpenedPublicApp) {
        guard let engine else { return }
        do {
            try engine.storage.forgetPublicApp(seller: app.seller, app: app.app)
            Task { await engine.publicAppsChanged() }
        } catch {
            notice = PeelError.noted(error, couldNot: String(localized: "remove the app", table: "Shared"))
        }
    }
}
