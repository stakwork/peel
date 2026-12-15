import AgentKit
import AppKit
import Foundation
import os
import PeelAgent
import PeelCore
import PeelUI

/// The Mac's side of linked Stadeum servers put on Peel's strut as peers
/// (docs/box-agent-peer.md): their tokens handed to the bridge for its rooms,
/// the "Always allow" rules per server, and the apps read on Peel's local strut.
@MainActor
final class MacPeerHost {
    /// The last sync of strut's peers asked for (`syncPeers`): the next waits for it.
    var peerSync: Task<Void, Never>?
    /// That sync while it waits for the one before it to end, and the strut
    /// it is for: asked again for that strut meanwhile, it is the one.
    var peerSyncWaiting: (id: UUID, server: MemoryServer, task: Task<Void, Never>)?
    /// The linked servers the last sync that went through put on strut: a
    /// hand-off is carded as one's only while it is still that member there
    /// (`askableServers`), and only these go to runner (`handPeersToBridge`).
    var syncedServers: [BoxLink] = []
}

extension AppModel {
    /// Hooks up linked-server peer sync when the agent opens, and silently
    /// revokes any legacy Hive workspace "Always allow" rules kept by earlier
    /// builds.
    func openPeers(_ profile: Profile) {
        boxes.linksChanged = { [weak self] in self?.serversChanged() }
        web.openBoxApp = { [weak self] url in self?.openBoxAppLink(url) ?? false }
        try? revokeLegacyWorkspaceRules()
        revokeServerRules()
    }

    func closePeers() {
        boxes.linksChanged = nil
        web.openBoxApp = nil
        let host = macAgent.peerHost
        // What strut took is the closed account's.
        host.syncedServers = []
        host.peerSync = nil
        host.peerSyncWaiting = nil
    }

    /// The linked servers a hand-off may be carded as (docs/box-agent-peer.md):
    /// those on strut now that the last sync put there as the same member.
    var askableServers: [BoxLink] {
        let synced = macAgent.peerHost.syncedServers
        return serverPeers.filter { link in synced.contains { $0.url == link.url && $0.actor == link.actor } }
    }

    /// The "Always allow" kept for a linked server's Jamie, by its target
    /// (`DeviceActions.serverRuleTarget`); nil while each request asks first.
    func peerRule(_ target: String) -> ApprovalRule? {
        agent?.approvalRules.first { $0.tool == DeviceActions.peerTool && $0.target?.id == target }
    }

    /// Silently revokes any legacy Hive workspace "Always allow" rules kept
    /// by earlier builds; never touches a linked server's rules.
    func revokeLegacyWorkspaceRules() throws {
        // Each is tried: the first that could not be revoked is thrown after the rest.
        var failure: (any Error)?
        for rule in agent?.approvalRules ?? [] {
            guard let peer = DeviceActions.peer(of: rule), !DeviceActions.isServer(peer) else { continue }
            do { try agent?.revoke(rule) } catch { failure = failure ?? error }
        }
        if let failure { throw failure }
    }

    /// The linked servers' "Always allow" rules (their Jamie's, a workflow's
    /// call there) for a server or a member no longer on strut (forgotten,
    /// let go, or linked again as someone else), revoked: as the agent opens,
    /// when a link changes, and after each sync. One that can't be is said
    /// with the servers.
    func revokeServerRules() {
        let kept = Set(serverPeers.map(DeviceActions.serverRuleTarget))
        do {
            for rule in agent?.approvalRules ?? [] {
                guard let peer = DeviceActions.peer(of: rule), DeviceActions.isServer(peer), !kept.contains(peer) else { continue }
                try agent?.revoke(rule)
            }
        } catch {
            boxes.problem = PeelError.noted(error, couldNot: String(localized: "change how a Stadeum server is asked"))
        }
    }

    /// A server linked, renewed, forgotten or let go (`Boxes.linksChanged`):
    /// its "Always allow" follows, and strut's peers while strut runs (it
    /// puts them as it starts otherwise).
    func serversChanged() {
        revokeServerRules()
        if let server = memoryServer { Task { await syncPeers(on: server) } }
    }

    /// Hands the running bridge the person tokens for the linked servers strut
    /// holds (strut never returns one), for its rooms on their struts, so a job
    /// that ends there reaches the DM, each under the member's actor there
    /// (docs/box-agent-peer.md). Only what the last sync that went through
    /// put on strut; none after a failed one. The whole set each time, so one
    /// let go leaves runner too. Said in Account if it fails.
    func handPeersToBridge() async {
        guard let bridge = agentBridge.bridge, bridge.server != nil else { return }
        let servers = macAgent.peerHost.syncedServers
        let records = servers.map(\.strutRecord)
        do {
            try await bridge.usePeers(tokens: Dictionary(records.map { ($0.id, $0.token) }) { _, last in last },
                                      actors: Dictionary(servers.map { ($0.peerID, $0.actor) }) { _, last in last })
        } catch {
            sayPeersProblem(error, servers: servers)
        }
    }

    /// Why the linked servers could not reach the agent, said with the servers
    /// when there are any.
    func sayPeersProblem(_ error: any Error, servers: [BoxLink]) {
        guard !servers.isEmpty else { return }
        boxes.problem = PeelError.noted(error, couldNot: String(localized: "give the agent your Stadeum servers"))
    }

    /// Seconds before each further try of a failed peer sync.
    static let peerSyncDelays = [15, 60, 180, 600]

    /// Strut's peers made the linked servers (`serverPeers`,
    /// docs/box-agent-peer.md): each put on, any other taken off. One at a
    /// time, each reading what is kept as it starts, so the last asked is what
    /// strut keeps; asked again for the same strut while one waits to start,
    /// it waits for that one, and only on the strut it was asked for; runner
    /// is handed the result (`handPeersToBridge`). Called as the bridge starts
    /// and when links change; a failure is said in Account › Connections, not
    /// the agent chat.
    func syncPeers(on server: MemoryServer, attempt: Int = 0) async {
        let host = macAgent.peerHost
        if let waiting = host.peerSyncWaiting, waiting.server == server { return await waiting.task.value }
        let before = host.peerSync
        let id = UUID()
        let sync = Task { @MainActor [weak self] in
            await before?.value
            if host.peerSyncWaiting?.id == id { host.peerSyncWaiting = nil }
            // Strut started again, or another account opened, meanwhile: not this one's to change.
            guard let self, memoryServer == server else { return }
            let servers = serverPeers
            let failure: (any Error)?
            do {
                try await AutomationsClient(server: server).syncPeers(servers.map(\.strutRecord))
                failure = nil
            } catch {
                failure = error
            }
            // Closed, or strut started again, while it ran: what it did is not this strut's.
            guard memoryServer == server else { return }
            if let failure {
                // Some records may be from before: until one goes through, none is carded or handed to runner.
                host.syncedServers = []
                sayPeersProblem(failure, servers: servers)
                // Tried again a minute on, then every few: one miss (strut still starting, a
                // restart) must not leave the agent with no peers for the whole session.
                if attempt < Self.peerSyncDelays.count {
                    let delay = Self.peerSyncDelays[attempt]
                    Task {
                        try? await Task.sleep(for: .seconds(delay))
                        await self.syncPeers(on: server, attempt: attempt + 1)
                    }
                }
            } else {
                host.syncedServers = servers
                revokeServerRules()
            }
            // Runner's rooms follow what strut holds now.
            await handPeersToBridge()
        }
        host.peerSync = sync
        host.peerSyncWaiting = (id, server, sync)
        await sync.value
    }

    /// Reads the person's own apps on Peel's local strut
    /// (`AutomationsClient.ownApps`), and each linked Stadeum server's apps
    /// directly (`Boxes.readApps`), whatever Peel's strut is doing. None from
    /// local strut when Peel Home is moved, whose strut this Mac doesn't reach.
    func refreshApps(force: Bool = false) {
        // The linked Stadeum servers', read directly: never waiting on Peel's strut (docs/box-apps.md).
        boxes.readApps()
        // Peel Home moved: its strut is not this Mac's to read.
        guard brain?.moved == nil else {
            localApps.stopReading()
            if !localApps.apps.isEmpty { localApps.apps = [] }
            return
        }
        // Strut away (starting again): what is read stays as it is.
        guard let server = memoryServer else { return }
        let client = AutomationsClient(server: server)
        let key = force ? nil : server.base.absoluteString
        localApps.read(own: { try await client.ownApps() }, key: key,
                       still: { [weak self] in self?.memoryServer == server })
    }

    /// Changes what everyone who opens one of the person's own apps gets,
    /// on Peel's strut, then reads the apps again so every card, row and
    /// open page follows; `done` or the problem shows at the window's foot.
    /// Whether strut made the change.
    @discardableResult
    func makeLive(_ app: WorkspaceApp, _ target: AppLiveTarget, done: String) async -> Bool {
        guard app.hasVersions, let server = memoryServer else { return false }
        let presenter = mainPresenter as? MenuPresenter
        do {
            try await AutomationsClient(server: server).makeLive(app.name, target)
            presenter?.showToast(done)
            refreshApps()
            return true
        } catch {
            presenter?.showToast(PeelError.problem(error, couldNot: String(localized: "change the live version")))
            return false
        }
    }

    /// The listed app a destination opens.
    func app(peer: String?, name: String) -> WorkspaceApp? {
        localApps.apps.first { $0.peer == peer && $0.name == name }
    }

    /// Opens an app a deliverable names, as its page was left. `title` is
    /// its name in the web pane. False while Peel's own strut is not running.
    @discardableResult
    func open(_ app: AgentArtifact.Handle, title: String) -> Bool {
        open(app, title: title, link: nil)
    }

    /// Opens a deliverable on the box linked here that its post named, as
    /// that box's member, in the web pane (`Boxes.page(showing:title:)`),
    /// once the box takes the token. False for one on no linked box.
    @discardableResult
    func openOnBox(_ handle: AgentArtifact.Handle, title: String) -> Bool {
        guard handle.link(in: boxes.links) != nil else { return false }
        Task { if let page = await boxes.page(showing: handle, title: title) { web.open(box: page) } }
        return true
    }

    private static let boxLinkLog = Logger(subsystem: "dev.peel.mac", category: "box-link")

    /// Opens a linked box's, Peel Home's, or local strut's app URL
    /// (`https://<box>/?app=<name>&input=…`) authenticated in a new Peel window
    /// (`StrutAppWindows`), unless ⌘ is held (which lets the default browser open
    /// it, as other links do). Returns false if `url` does not match any linked
    /// box, Peel Home, or installed local app.
    @discardableResult
    func openBoxAppLink(_ url: URL) -> Bool {
        guard !NSEvent.modifierFlags.contains(.command) else { return false }
        // 1. Linked Stadeum servers (`model.boxes.links`).
        if let (box, link) = boxes.appLink(for: url) {
            let appName = link.app.app?.name ?? "-"
            Self.boxLinkLog.info("matched box=\(box.url.absoluteString, privacy: .public) app=\(appName, privacy: .public) hasInput=\(link.input != nil)")
            Task {
                if let page = await boxes.page(of: box, link: link) {
                    StrutAppWindows.shared.show(page, link: web.linkAction)
                } else if let problem = boxes.problem ?? boxes.notice {
                    notice = problem
                }
            }
            return true
        }
        // 2. Peel Home (`Profile.homePeer`) when the agent runs on a home server.
        if brain?.moved != nil, let homeBox = profile.flatMap({ HomePeer.read($0.homePeer) })?.asBoxLink,
           let link = homeBox.appLink(from: url), var page = homeBox.home.showing(link) {
            page.title = link.app.app?.name
            let appName = link.app.app?.name ?? "-"
            Self.boxLinkLog.info("matched homePeer=\(homeBox.url.absoluteString, privacy: .public) app=\(appName, privacy: .public) hasInput=\(link.input != nil)")
            StrutAppWindows.shared.show(page, link: web.linkAction)
            return true
        }
        // 3. Peel's own local strut (`memoryServer` / `localApps`), matching either
        //    `memoryServer.base` directly or an app installed in `localApps.apps`.
        if let server = memoryServer {
            if let link = server.appLink(url, from: nil), let page = server.page(showing: link.app, input: link.input) {
                let title = link.app.app.flatMap { self.app(peer: link.app.peer, name: $0.name)?.title ?? $0.name } ?? String(localized: "App")
                Self.boxLinkLog.info("matched memoryServer app=\(title, privacy: .public) hasInput=\(link.input != nil)")
                StrutAppWindows.shared.show(StrutPage(url: page, server: server, name: StrutPage.name(title, on: link.app.peer)),
                                            link: web.linkAction, model: self, openApp: { [weak self] in self?.open($0) })
                return true
            }
            if let (listed, link) = localApps.appLink(for: url),
               let page = server.page(of: listed, version: link.app.app?.version, input: link.input) {
                Self.boxLinkLog.info("matched localApp=\(listed.name, privacy: .public) hasInput=\(link.input != nil)")
                StrutAppWindows.shared.show(StrutPage(url: page, server: server, name: listed.title),
                                            link: web.linkAction, model: self, openApp: { [weak self] in self?.open($0) })
                return true
            }
        }
        if URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "app" }) == true {
            let host = url.host() ?? "-"
            let linked = boxes.links.map(\.url.absoluteString).joined(separator: ", ")
            let local = localApps.apps.map(\.name).joined(separator: ", ")
            Self.boxLinkLog.info("unmatched ?app= link host=\(host, privacy: .public) path=\(url.path, privacy: .public) linkedBoxes=[\(linked, privacy: .public)] localApps=[\(local, privacy: .public)]")
        }
        return false
    }

    /// Opens the app a page links to, at the view the link names (its first
    /// with none).
    @discardableResult
    func open(_ link: StrutAppLink) -> Bool {
        open(link.app, title: link.app.app?.name ?? String(localized: "App"), link: link)
    }

    /// One the Apps list has opens where Apps' column opens it, when the
    /// list shows what it names (no version, or the live one); any other,
    /// its page alone in the web pane beside the chat. With `link`, at the
    /// view it names, its page made again there; else as it was left.
    private func open(_ app: AgentArtifact.Handle, title: String, link: StrutAppLink?) -> Bool {
        if let named = app.app, let listed = self.app(peer: app.peer, name: named.name),
           named.version == nil || named.version == listed.version {
            if let link { appPlaces[listed.id, default: AppPlace()].open(at: link.input) }
            destination = .app(peer: listed.peer, name: listed.name)
            return true
        }
        guard let server = memoryServer, let url = server.page(showing: app, input: link?.input) else { return false }
        web.open(StrutPage(url: url, server: server, name: StrutPage.name(title, on: app.peer)), model: self) { [weak self] in
            self?.open($0)
        }
        return true
    }

    /// Where the listed apps come from, as the person reads them
    /// (`WorkspaceApp.sources`).
    var appSources: [String] { WorkspaceApp.sources(of: apps) }
}
