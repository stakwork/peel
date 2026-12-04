import AgentKit
import Foundation
import PeelAgent
import PeelCore
import PeelUI

/// The Mac's side of Stadeum (PeelUI's `Stadeum`, `AppModel.stadeum`):
/// the workspaces put on Peel's strut as peers
/// (docs/connectors-and-authoring.md, "Peers"), their tokens handed to the
/// bridge for its rooms, the "Always allow" rules per workspace, and the
/// apps read through Peel's strut. Account › Connections shows it
/// (`StadeumSection`); the person knows it as Stadeum.
@MainActor
final class MacStadeumHost: StadeumHost {
    weak var model: AppModel?
    /// The last sync of strut's peers asked for (`syncPeers`): the next waits for it.
    var peerSync: Task<Void, Never>?
    /// That sync while it waits for the one before it to end, and the strut
    /// it is for: asked again for that strut meanwhile, it is the one.
    var peerSyncWaiting: (id: UUID, server: MemoryServer, task: Task<Void, Never>)?
    /// The linked servers the last sync that went through put on strut: a
    /// hand-off is carded as one's only while it is still that member there
    /// (`askableServers`), and only these go to runner (`handPeersToBridge`).
    var syncedServers: [BoxLink] = []
    /// The workspaces that sync put there: runner gets a workspace's token
    /// only while strut holds its record at that address.
    var syncedWorkspaces: [StadeumPeer] = []

    func stadeum(willKeep link: HiveLink, replacing kept: HiveLink?) throws {
        // An Always for a workspace holds only while it is the same account's same org:
        // another account, or a slug no longer among the orgs (later maybe another org's), asks again.
        try model?.revokeWorkspaceRules { peer in
            kept?.actor != link.actor || kept?.hive != link.hive || !link.peers.contains { $0.id == peer }
        }
    }

    /// Speaking for another person, strut starts again (the bridge follows
    /// it, and syncs the peers); a conversation keeps its first turn's
    /// prompt, so the DM knows the orgs after `/new`. Otherwise the orgs,
    /// when they changed, go on strut and runner (`syncPeers`).
    func stadeum(kept link: HiveLink, changed: Bool) {
        guard let model else { return }
        if model.strut?.person != link.actor {
            model.strut?.person = link.actor
            model.restartOwnStrut()
        } else if changed, let server = model.memoryServer {
            Task {
                await model.syncPeers(on: server)
                model.refreshApps()
            }
        }
    }

    /// Revoked in Stadeum: the orgs come off strut and runner (their tokens
    /// may still work for days) and stay listed until paired again.
    func stadeumRevoked() {
        guard let model else { return }
        // With strut away the bridge is stopped too, and its next start hands over the whole set.
        guard let server = model.memoryServer else { return }
        Task {
            await model.syncPeers(on: server)
            model.refreshApps()
        }
    }

    func stadeumDisconnected(actor: String?) throws {
        guard let model else { return }
        Task {
            // Runner lets go of the orgs' rooms and tokens before strut (and it) start again,
            // and the bridge, started again, takes the orgs off strut (each hand-over is the whole set).
            await model.handPeersToBridge()
            model.strut?.person = nil
            model.restartOwnStrut()
        }
        // Its "Always allow" rules go too: a slug Hive gives later may be another org's.
        try model.revokeWorkspaceRules { _ in true }
    }
}

extension AppModel {
    /// Reads what this account kept of Stadeum when its agent opens, tells
    /// Peel's strut whose orgs they are before it starts, and keeps it renewed.
    func openHive(_ profile: Profile) {
        let host = macAgent.stadeumHost
        host.model = self
        stadeum.host = host
        stadeum.open(profile)
        if let actor = stadeum.link?.actor { strut?.person = actor }
        // The linked servers go on strut beside the workspaces (docs/box-agent-peer.md).
        boxes.linksChanged = { [weak self] in self?.serversChanged() }
        revokeServerRules()
    }

    func closeHive() {
        stadeum.close()
        boxes.linksChanged = nil
        let host = macAgent.stadeumHost
        // What strut took is the closed account's.
        host.syncedServers = []
        host.syncedWorkspaces = []
        host.peerSync = nil
        host.peerSyncWaiting = nil
    }

    /// Connect Stadeum: a code to approve there, naming this Mac. The
    /// account's Stadeum is opened first if its agent did not open it.
    func connectHive() {
        if !stadeum.isOpen, let profile { openHive(profile) }
        stadeum.connect(as: Host.current().localizedName ?? "Mac")
    }

    func cancelHivePairing() {
        stadeum.cancelPairing()
    }

    /// Disconnect: the orgs off strut, the credential gone
    /// (`MacStadeumHost.stadeumDisconnected`).
    func disconnectHive() {
        if !stadeum.isOpen, let profile { openHive(profile) }
        stadeum.disconnect()
    }

    /// The linked servers a hand-off may be carded as (docs/box-agent-peer.md):
    /// those on strut now that the last sync put there as the same member.
    var askableServers: [BoxLink] {
        let synced = macAgent.stadeumHost.syncedServers
        return serverPeers.filter { link in synced.contains { $0.url == link.url && $0.actor == link.actor } }
    }

    /// The "Always allow" kept for a workspace's assistant or a linked
    /// server's Jamie, by its target (`DeviceActions.peerRuleTarget`,
    /// `serverRuleTarget`); nil while each request asks first.
    func peerRule(_ target: String) -> ApprovalRule? {
        agent?.approvalRules.first { $0.tool == DeviceActions.peerTool && $0.target?.id == target }
    }

    /// The workspaces' "Always allow" rules for which `dropping` (given the
    /// peer id) is true, revoked; never a linked server's (`revokeServerRules`).
    func revokeWorkspaceRules(_ dropping: (String) -> Bool) throws {
        for rule in agent?.approvalRules ?? [] where rule.tool == DeviceActions.peerTool {
            if let target = rule.target, DeviceActions.isServerRule(target) { continue }
            if dropping(rule.target.flatMap(DeviceActions.peer(ofRule:)) ?? "") { try agent?.revoke(rule) }
        }
    }

    /// The linked servers' "Always allow" rules for a server or a member no
    /// longer on strut (forgotten, let go, linked again as someone else, or
    /// its short name now a workspace's), revoked: as the agent opens, when
    /// a link changes, and after each sync. One that can't be is said with
    /// the servers.
    func revokeServerRules() {
        let kept = Set(serverPeers.map(DeviceActions.serverRuleTarget))
        do {
            for rule in agent?.approvalRules ?? [] where rule.tool == DeviceActions.peerTool {
                guard let target = rule.target, DeviceActions.isServerRule(target), !kept.contains(target.id) else { continue }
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

    /// Hands the running bridge the person tokens for the peers strut holds
    /// (strut never returns one), for its rooms on their struts, so a job
    /// that ends there reaches the DM: the workspaces' under the Hive actor,
    /// and the linked servers', each under the member's actor there
    /// (docs/box-agent-peer.md). Only what the last sync that went through
    /// put on strut, at the same address, so a token never meets a record
    /// strut holds for another peer under that id; none after a failed one.
    /// The whole set each time, so one let go leaves runner too. Said in
    /// Account if it fails.
    func handPeersToBridge() async {
        guard let bridge = agentBridge.bridge, bridge.server != nil else { return }
        let host = macAgent.stadeumHost
        let workspaces = stadeum.live.filter { live in host.syncedWorkspaces.contains { $0.id == live.id && $0.baseUrl == live.baseUrl } }
        // Never a server under an id a workspace now has: the workspace's record is strut's.
        let servers = host.syncedServers.filter { server in !workspaces.contains { $0.id == server.peerID } }
        // The same records strut was given, by id.
        let records = workspaces + servers.map(\.strutRecord)
        do {
            try await bridge.usePeers(actor: stadeum.link?.actor,
                                      tokens: Dictionary(records.map { ($0.id, $0.token) }) { _, last in last },
                                      actors: Dictionary(servers.map { ($0.peerID, $0.actor) }) { _, last in last })
        } catch {
            sayPeersProblem(error, servers: servers)
        }
    }

    /// Why the workspaces and servers could not reach the agent, said with
    /// the workspaces, and with the servers when there are any.
    func sayPeersProblem(_ error: any Error, servers: [BoxLink]) {
        let problem = PeelError.noted(error, couldNot: String(localized: "give the agent your Hive workspaces and Stadeum servers"))
        stadeum.problem = problem
        if !servers.isEmpty { boxes.problem = problem }
    }

    /// Seconds before each further try of a failed peer sync.
    static let peerSyncDelays = [15, 60, 180, 600]

    /// Strut's peers made the kept workspaces and the linked servers that go
    /// beside them (`serverPeers`, docs/box-agent-peer.md): each put on, any
    /// other taken off. One at a time, each reading what is kept as it
    /// starts, so the last asked is what strut keeps; asked again for the
    /// same strut while one waits to start, it waits for that one, and only
    /// on the strut it was asked for; runner is handed the result
    /// (`handPeersToBridge`). Called as the bridge starts and
    /// when either changes; a failure is said in Account › Connections, not
    /// the agent chat.
    func syncPeers(on server: MemoryServer, attempt: Int = 0) async {
        let host = macAgent.stadeumHost
        if let waiting = host.peerSyncWaiting, waiting.server == server { return await waiting.task.value }
        let before = host.peerSync
        let id = UUID()
        let sync = Task { @MainActor [weak self] in
            await before?.value
            if host.peerSyncWaiting?.id == id { host.peerSyncWaiting = nil }
            // Strut started again, or another account opened, meanwhile: not this one's to change.
            guard let self, memoryServer == server else { return }
            let workspaces = stadeum.live
            let servers = serverPeers
            let failure: (any Error)?
            do {
                try await AutomationsClient(server: server).syncPeers(workspaces + servers.map(\.strutRecord))
                failure = nil
            } catch {
                failure = error
            }
            // Closed, or strut started again, while it ran: what it did is not this strut's.
            guard memoryServer == server else { return }
            if let failure {
                // Some records may be from before: until one goes through, none is carded or handed to runner.
                host.syncedWorkspaces = []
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
                host.syncedWorkspaces = workspaces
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

    /// Reads the apps through Peel's own strut: the person's own on it
    /// (`AutomationsClient.ownApps`) and those each workspace pinned as a
    /// tab (`pinnedApps`), all at once; a newer read replaces one under
    /// way. Each linked Stadeum server's too, on that server as its member
    /// (`Boxes.readApps`), whatever Peel's strut is doing. None with Peel Home moved, whose strut this Mac doesn't reach.
    /// While Peel's strut is away (starting again) the list stays as it was,
    /// and a list that cannot be read keeps what it last listed. Without `workspaces`, only the person's own are read
    /// (Apps opening: one just built shows), the workspaces' kept as they are.
    ///
    /// Asked again for the same strut and workspaces while a read of them is
    /// under way, it joins that read (the rail's refresh, `syncPeers` and Apps
    /// opening all ask at launch); `force`, the Refresh button's, starts a new one.
    func refreshApps(workspaces: Bool = true, force: Bool = false) {
        // The linked Stadeum servers', read directly: never waiting on Peel's strut (docs/box-apps.md).
        boxes.readApps()
        // A read under way reads the person's own too: not cut short for less.
        guard workspaces || !stadeum.readingApps else { return }
        // Peel Home moved: its strut is not this Mac's to read.
        guard brain?.moved == nil else {
            stadeum.stopReadingApps()
            if !stadeum.apps.isEmpty { stadeum.apps = [] }
            return
        }
        // Strut away (starting again): what is read stays as it is.
        guard let server = memoryServer else { return }
        let client = AutomationsClient(server: server)
        let key = force ? nil : server.base.absoluteString + "|" + stadeum.live.map(\.id).sorted().joined(separator: ",")
        stadeum.readApps(own: { try await client.ownApps() }, workspaces: workspaces, key: key,
                         pinned: { try await client.pinnedApps(of: $0.id) },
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
            refreshApps(workspaces: false)
            return true
        } catch {
            presenter?.showToast(PeelError.problem(error, couldNot: String(localized: "change the live version")))
            return false
        }
    }

    /// The listed app a destination opens.
    func app(peer: String?, name: String) -> WorkspaceApp? {
        stadeum.apps.first { $0.peer == peer && $0.name == name }
    }

    /// A tapped Hive link to an app (`WorkspaceApp.shareLink`): opens it
    /// as its card does when that workspace is paired here and lists it.
    /// False when the link is not one, or the app is not listed, and the
    /// caller opens it in the browser as any link. For a workspace not
    /// paired here it also says to connect it first, then the browser
    /// still gets it, so Hive shows its own sign-in or not-found.
    func openHiveAppLink(_ url: URL) -> Bool {
        switch stadeum.tap(url) {
        case .notOurs:
            return false
        case .open(let page, _):
            guard let listed = app(peer: page.peer, name: page.value) else { return false }
            destination = .app(peer: listed.peer, name: listed.name)
            return true
        case .connectFirst(let slug):
            notice = String(localized: "Connect @\(slug) first")
            return false
        }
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

    /// Whether an app's source shows (a card in a search's list, an app's header):
    /// only when the apps come from several (Tom, 2026-10-26).
    var showsAppSources: Bool {
        appSources.count > 1
    }
}
