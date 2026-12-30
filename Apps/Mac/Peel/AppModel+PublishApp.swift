import Foundation
import PeelAgent
import PeelCore
import PeelUI

/// Publishing one of the person's own apps to a linked Stadeum server
/// (docs/box-apps.md, "Publish"): the app whose panel shows, the server, and
/// what it would do there. One at a time.
@MainActor @Observable
final class PublishAppState {
    /// The app whose panel shows.
    var app: WorkspaceApp?
    var link: BoxLink?
    var plan: AppPublishPlan?
    var working = false
    var problem: String?
    /// What is left to publish of an app that is on a server already, or
    /// waits there, by its id, as last read: whether its button shows, and
    /// what it says.
    fileprivate(set) var known: [String: Known] = [:]

    struct Known {
        let server: URL
        let state: AppPublishPlan.State
    }

    func close() {
        (app, link, plan, problem) = (nil, nil, nil, nil)
    }
}

extension AppModel {
    var publishing: PublishAppState { macAgent.publishing }

    /// The linked servers `app` can be published to: the one it came from or
    /// was published to, else every one Peel's strut reaches. None for an app
    /// strut ships or one installed from anywhere else.
    func publishServers(_ app: WorkspaceApp) -> [BoxLink] {
        guard takesApps, app.isOwn, !app.builtIn else { return [] }
        let servers = macAgent.peerHost.syncedServers
        if let home = app.home { return servers.filter { $0.peerID == home } }
        return app.isInstalled ? [] : servers
    }

    /// Reads what is left to publish of `app`, on the first of its servers
    /// that knows it. Only an app with a server's name can be on one.
    func readPublished(_ app: WorkspaceApp) async {
        guard app.package != nil, let strut = memoryServer else { return }
        var known: PublishAppState.Known?
        for link in publishServers(app) where known == nil {
            known = try? await .init(server: link.url, state: AutomationsClient(server: strut).publishPlan(of: app.name, to: link.peerID).state)
        }
        guard !Task.isCancelled else { return }
        publishing.known[app.id] = known
    }

    /// Opens `app`'s panel, and reads what publishing it to `link` would do.
    func readPublish(_ app: WorkspaceApp, to link: BoxLink) async {
        guard let strut = memoryServer, !publishing.working else { return }
        let publishing = publishing
        (publishing.app, publishing.link, publishing.plan, publishing.problem) = (app, link, nil, nil)
        do {
            let plan = try await AutomationsClient(server: strut).publishPlan(of: app.name, to: link.peerID)
            // Closed, or another server picked, meanwhile.
            guard publishing.app == app, publishing.link == link else { return }
            publishing.plan = plan
        } catch {
            guard publishing.app == app, publishing.link == link else { return }
            publishing.problem = PeelError.noted(error, couldNot: String(localized: "reach \(link.title)"))
        }
    }

    /// Publishes the app in the panel. It has the server's name for it from
    /// then on, so its star, its place in Recent and its open page go to that
    /// one, and what its pages could spend is asked again.
    func publishApp() async {
        let publishing = publishing
        guard let strut = memoryServer, let app = publishing.app, let link = publishing.link, !publishing.working else { return }
        publishing.working = true
        publishing.problem = nil
        defer { publishing.working = false }
        let done: AppPublished
        do {
            done = try await AutomationsClient(server: strut).publish(app.name, to: link.peerID)
        } catch {
            publishing.problem = PeelError.noted(error, couldNot: String(localized: "publish \(app.title)"))
            return
        }
        publishing.known[app.id] = nil
        await refreshApps(force: true)?.value
        if done.name != app.name, let new = self.app(peer: nil, name: done.name) {
            revokeWalletConnection(WalletScope.app(peer: nil, name: app.name).key)
            appPlaces[new.id] = appPlaces.removeValue(forKey: app.id)
            move(app, to: new)
        }
        if let now = self.app(peer: nil, name: done.name) { await readPublished(now) }
        publishing.close()
        let said = switch done.outcome {
        case .live: String(localized: "\(app.title) is on \(link.title)")
        case .waiting: String(localized: "Sent. An admin of \(link.title) accepts it first.")
        case .needsAdmin: String(localized: "\(app.title) is on \(link.title). An admin there has to turn it on.")
        case .failed(let why): PeelError.problem(why, couldNot: String(localized: "open \(app.title) on \(link.title)"))
        }
        (mainPresenter as? MenuPresenter)?.showToast(said)
    }
}
