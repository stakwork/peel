import AgentKit
import Foundation
import PeelAgent
import PeelCore
import PeelUI

/// The agent's pieces that need PeelAgent, for the model (`AgentHost`):
/// the memory, Peel's strut and the automations. The model reads them
/// through `AppModel.macAgent`.
@MainActor @Observable
final class MacAgent: AgentHost {
    /// The agent's memory: the running strut's address and key (`lookForMemory`).
    var memoryServer: MemoryServer?
    /// The apps' web views kept while another destination shows (`WorkspaceAppView`, `BoxAppView`).
    @ObservationIgnored let appPages = AppPages.make()
    /// Where each app's page is, by its id (`AppPlace`): what a page made
    /// again opens at.
    var appPlaces: [String: AppPlace] = [:]
    /// Where Peel Home is (`Profile.brain`), read when its agent opens;
    /// nil when it could not be read, and then no strut at all.
    var brain: Brain?
    /// A Peel Home link (`HomeLink`) waiting for the person's yes in Account › Peel Home.
    var homeLink: HomeLink?
    /// A Peel Home move under way, or how the last one ended (`AppModel+Home`).
    var homeMove: HomeMoveState?
    @ObservationIgnored var homeMoving: Task<Void, Never>?
    /// Whether this build has a strut of its own, for the open account (`strut(for:)`).
    var hasOwnStrut = false
    /// The strut Peel ships, if this build has one, for this launch's
    /// profile (`strut(for:)`): started when its agent opens, stopped when
    /// Peel quits.
    @ObservationIgnored var strut: BundledStrut?
    /// The Mac's strut while Peel Home is on the box (`HomeClient`), for
    /// dictation only, and what keeps it in step with the box.
    @ObservationIgnored var homeClient: BundledStrut?
    /// Where its sync stands shows in Account › Peel Home.
    var homeSyncer: HomeSyncer?
    @ObservationIgnored var homeSyncTriggers: HomeSyncTriggers?
    /// The agent's bridge beside it (`AppModel+Bridge`).
    let agentBridge = AgentBridge()
    /// The one memory open beside the agent chat (`openMemory`), if any.
    var memoryPanel: MemoryPanel?
    /// The agent chat's tool rows and request details open, kept past its list.
    let openRows = AgentOpenRows()
    /// The Automations view's list, read from strut.
    var automations = AutomationsState()
    /// What strut's secret store was last given (`AppModel.modelChanged`):
    /// which strut, and the connected model, nil for none.
    @ObservationIgnored var strutModel: (server: MemoryServer, credential: AgentCredential?)?
    /// Whether strut has what the person connected or removed, as the last
    /// hand-over left it, for Account › Peel agent; nil with no strut of
    /// Peel's own to hand it to.
    var modelHandOver: ModelHandOver?
    /// The one hand-over to strut in flight, and whether it runs again
    /// after (the model or strut changed while it ran).
    @ObservationIgnored var modelHanding: Task<Void, Never>?
    @ObservationIgnored var modelHandingAgain = false
    /// The automation picked in Automations' column, kept while the view is
    /// away (and set by the offscreen driver's `system-open`).
    var openedAutomation: String?
    /// The device requests' cards and the send grants.
    let deviceCards = DeviceCards()
    /// Account › Connections (`AppModel+Connections`).
    let connections = ConnectionsState()
    /// The person's own server and the tunnel to it (`AppModel+Server`).
    let server = ServerState()
    let addingApp = AddAppState()
    /// The Mac's side of linked Stadeum servers put on Peel's strut as peers (`AppModel+Peers`).
    let peerHost = MacPeerHost()

    func open(_ profile: Profile, engine: Engine, in model: AppModel) {
        model.openAgent(profile, engine: engine)
        deviceCards.model = model
    }

    /// The agent in strut asks this Mac for chat reads, sends and approvals
    /// (reads only if the agent chat did not open); the engine answers only
    /// once its contact is set (`Setting.deviceAgent`).
    func deviceRequests(for engine: Engine) -> DeviceRequestHandler? {
        guard let agent = deviceCards.model?.agent else { return DeviceReads(storage: engine.storage, myAlias: { await engine.myAlias }, attachments: AttachmentReader(engine: engine)).handler }
        return deviceCards.handler(for: engine, agent: agent)
    }

    func close(in model: AppModel) {
        deviceCards.close()
        model.closeAgent()
    }

    func closeMemory(in model: AppModel) -> Bool {
        guard memoryPanel != nil else { return false }
        model.closeMemory()
        return true
    }

    func stop() {
        appPages.evictAll()
        appPlaces = [:]
        stopMove()
        deviceCards.close()
        addingApp.close()
        homeSyncTriggers = nil
        let processes = [
            agentBridge.detachForStop(),
            server.detachForClose(),
            strut?.detachForStop(quietly: true),
            homeClient?.detachForStop(quietly: true),
        ].compactMap { $0 }
        endProcesses(processes)
    }

    /// Cancels a Peel Home move under way; its mark stays, and the account
    /// reads it again when it opens.
    func stopMove() {
        homeMoving?.cancel()
        homeMoving = nil
    }

    /// The app account's memory is erased even if its strut never started
    /// this launch (forgotten from the lock screen) or this build ships
    /// none; a development profile's is in its folder.
    func forget(_ profile: Profile) throws {
        stop()
        if profile.kind == .app { try BundledStrut.erase() }
        try BundledBridge.erase(data: BundledBridge.dataFolder(for: profile))
        // Peel Home's copies from a move: the agent's key and strut's secrets.
        try PeelHomeMove.eraseCopies(of: BundledStrut.dataFolder(for: profile))
        try PeelHomeMove.eraseCopies(of: BundledBridge.dataFolder(for: profile))
    }
}

extension AppModel {
    /// The Mac's model is always made with a `MacAgent` (`Platform.mac()`).
    var macAgent: MacAgent { agentHost as! MacAgent }

    var appPages: AppPages { macAgent.appPages }

    var appPlaces: [String: AppPlace] {
        get { macAgent.appPlaces }
        set { macAgent.appPlaces = newValue }
    }

    var memoryServer: MemoryServer? {
        get { macAgent.memoryServer }
        set {
            macAgent.memoryServer = newValue
            // A deliverable open in the web pane was the strut before's (its port and key).
            web.strutChanged(to: newValue)
        }
    }

    var strut: BundledStrut? {
        get { macAgent.strut }
        set {
            macAgent.strut = newValue
            strutChanged()
        }
    }

    /// Dictation turns speech into text on this strut, the open account's:
    /// Peel Home's, or the Mac's own while Peel Home is on the box.
    func strutChanged() {
        DictationController.shared.strutChanged(strut?.server ?? macAgent.homeClient?.server)
    }

    var brain: Brain? {
        get { macAgent.brain }
        set { macAgent.brain = newValue }
    }

    var hasOwnStrut: Bool { macAgent.hasOwnStrut }

    var agentOpenRows: AgentOpenRows { macAgent.openRows }

    var memoryPanel: MemoryPanel? {
        get { macAgent.memoryPanel }
        set { macAgent.memoryPanel = newValue }
    }

    var strutModel: (server: MemoryServer, credential: AgentCredential?)? {
        get { macAgent.strutModel }
        set { macAgent.strutModel = newValue }
    }

    var modelHandOver: ModelHandOver? {
        get { macAgent.modelHandOver }
        set { macAgent.modelHandOver = newValue }
    }

    var modelHanding: Task<Void, Never>? {
        get { macAgent.modelHanding }
        set { macAgent.modelHanding = newValue }
    }

    var modelHandingAgain: Bool {
        get { macAgent.modelHandingAgain }
        set { macAgent.modelHandingAgain = newValue }
    }

    var automations: AutomationsState {
        get { macAgent.automations }
        // In place: `automations.runs[id] = …` copies nothing.
        _modify { yield &macAgent.automations }
    }

    var openedAutomation: String? {
        get { macAgent.openedAutomation }
        set { macAgent.openedAutomation = newValue }
    }
}

extension AppModel {
    // MARK: The agent (docs/agent-on-strut.md)

    /// Opens one memory beside the agent chat: a fact or a name a memory
    /// row shows. From the panel itself it goes on from there, with Back.
    func openMemory(_ ref: MemoryRef) {
        guard let server = memoryServer else { return }
        if memoryPanel == nil { memoryPanel = MemoryPanel(server: server) }
        memoryPanel?.open(ref)
    }

    func closeMemory() {
        memoryPanel?.close()
        memoryPanel = nil
    }

    /// Opens the message an agent's link names (`AgentMessageLink`), as a
    /// jump to it from a quote does (`focus(on:)`); says so in the chat when
    /// it is not here. False for any other link.
    func openAgentLink(_ url: URL) -> Bool {
        guard let link = AgentMessageLink(url) else { return false }
        guard let message = try? engine?.storage.message(uuid: link.uuid, in: link.chat) else {
            agent?.notice = String(localized: "That message is not on this Mac.")
            return true
        }
        focus(on: message)
        return true
    }

    /// Opens the account's agent: `agent.sqlite` beside its database (its
    /// name, rules and the earlier local chat), the connected model's key
    /// from this device's Keychain (a file on a development profile), and
    /// Peel Home: the strut Peel ships, started here if it is not running
    /// (`strut(for:)`), with the agent's bridge beside it, unless Peel Home
    /// moved to a home server.
    func openAgent(_ profile: Profile, engine: Engine) {
        do {
            let store = try SQLiteAgentStore.open(for: profile, storage: engine.storage)
            do {
                let (kept, oldHomeServer) = try Brain.read(profile.brain)
                brain = kept
                // A home server kept the old way, by address and key: Peel Home is on this Mac now, said once.
                if oldHomeServer, (try? profile.brain.delete()) != nil {
                    notice = String(localized: "Peel no longer connects to a home server by address. Your assistant runs on this Mac; to keep it answering while this Mac sleeps, turn on Always on in Account.")
                }
            } catch {
                // Not taken for "this Mac": no strut is started until it is set again.
                brain = nil
                notice = PeelError.noted(error, couldNot: String(localized: "read where your assistant runs"))
            }
            let agent = AgentSession(store: store, credentials: KeptCredential(item: profile.agentCredential))
            agent.credentialChanged = { [weak self] in self?.modelChanged() }
            self.agent = agent
            macAgent.hasOwnStrut = Self.strut(for: profile) != nil
            if brain == .thisMac { useOwnStrut(profile) }
            if brain?.moved != nil { useHomeClient(profile) }
            openPeers(profile)
            lookForMemory(reporting: true)
            lookForBridge()
            // A Peel Home link that came while the account was locked.
            if homeLink != nil { openAccount(.brain) }
        } catch {
            notice = PeelError.noted(error, couldNot: String(localized: "open the agent chat"))
        }
    }

    /// Gives the open agent Peel's strut while it is running, or takes it
    /// away once it is not: its memory, model and automations. Looked at when
    /// the agent opens, when the strut starts or stops, and on Set up, which
    /// starts it again if it stopped (its port may now be anyone's, so the
    /// key is never sent to it). A failed start is said when `reporting`.
    /// With Peel Home moved, none: the agent is reached over Sphinx.
    func lookForMemory(reporting: Bool = false, restarting: Bool = true) {
        guard agent != nil else { return }
        let memory = brain == .thisMac ? strut?.server : nil
        // Not running yet, or stopped since: started, and here once ready.
        if brain == .thisMac, memory == nil, restarting, let strut { startStrut(strut, reporting: reporting) }
        guard memory != memoryServer else { return }
        memoryServer = memory
        // A page of the strut that was running has no strut to talk to now.
        appPages.evict(where: {
            if case .local(let id) = $0 { id.server != memory } else { false }
        })
        closeMemory()
        automations = AutomationsState()
        modelChanged()
        connectServer()
    }

    // MARK: Peel Home's place (`Brain`)

    /// "Use this Mac" when where Peel Home is could not be read: kept as this
    /// Mac, and its strut and bridge started. Never while it moved, or is moving.
    func useThisMac() throws {
        guard let profile else { throw PeelError(String(localized: "Peel's account is not open.")) }
        // Its mark is all that keeps this Mac's bridge stopped while the box's runs.
        guard brain?.moved == nil, macAgent.homeMove?.isRunning != true else {
            throw PeelError(String(localized: "Your assistant is on your home server, or moving. Turn off Always on first."))
        }
        try Brain.thisMac.keep(in: profile.brain)
        brain = .thisMac
        useOwnStrut(profile)
        lookForMemory(reporting: true)
        lookForBridge()
    }

    /// A `peel://` link Peel takes: a Peel Home link (`HomeLink`), which waits
    /// in Account › Peel Home for the person's yes, a box's link
    /// (`BoxLinkOffer`), whose question waits over the main window, or a
    /// stranger's public app to open (`PublicAppLink`), a server's request to approve (`RunApprovals`), the screen for the person's own server (`ServerScreenLink`), a tribe (`TribeLink`), or an invite (`InviteLink`), held for onboarding. False for any other scheme.
    func openPeelLink(_ url: URL) -> Bool {
        if let scheme = url.scheme?.lowercased(), scheme == "otpauth" || scheme == "otpauth-migration" {
            handleAuthenticatorURL(url)
            if phase == .ready, pendingAuthenticatorURI != nil {
                destination = .authenticator
            }
            return true
        }
        guard url.scheme?.lowercased() == "peel" else { return false }
        if url.host?.lowercased() == "home-setup", let link = HomeLink(url) {
            openHomeLink(link)
        } else if url.host?.lowercased() == "strut" {
            if let offer = BoxLinkOffer(peelLink: url) {
                boxes.take(offer)
                // Why Peel won't sign it, beside the boxes.
                if boxes.asking == nil, phase == .ready { openAccount(.connections) }
            } else {
                notice = String(localized: "That link to a Stadeum server doesn't work. Choose Link Peel in Connect on the server again.")
            }
        } else if ServerScreenLink.isOne(url) {
            if phase == .ready { openAccount(.connections) }
        } else if RunApprovalLink.isMeant(by: url) {
            runApprovals.take(url)
        } else if url.host?.lowercased() == "stadeum" {
            if let offer = StadeumSignInOffer(peelLink: url) {
                stadeumSignIn.take(offer)
            } else {
                stadeumSignIn.takeInvalidLink()
            }
        } else if url.host?.lowercased() == "open" {
            if let link = PublicAppLink(peelLink: url) {
                openPublicApp(link)
            } else {
                notice = String(localized: "That link doesn't name an app Peel can open: only https addresses open.")
            }
        } else if url.host?.lowercased() == "tribe" {
            // A tribe's link: its chat when this account is in it, else the Join form filled in (`TribeRoute`).
            if TribeLink(peelLink: url) == nil {
                notice = String(localized: "That tribe link doesn't work: it needs the tribe's key and its tribes server.")
            } else if phase == .ready {
                openTribeLink(url.absoluteString)
            } else {
                notice = String(localized: "Open Peel's account first, then open the tribe link again.")
            }
        } else if url.host?.lowercased() == "join" {
            // An invite, as its `peel://join?…` link (`InviteLink`): held for the
            // invite step, which Mac has no deep link into. Strict: one `action=i` and a `d=`, no path.
            if let invite = InviteLink.fromPeelLink(url) {
                take(invite: invite)
            } else {
                notice = String(localized: "That invite link doesn't work. Ask for a new one.")
            }
        } else if url.host?.lowercased() == "brain" {
            notice = String(localized: "That link is for the old home server, which Peel no longer uses. Set up Always on again and open the new link.")
        } else {
            notice = String(localized: "That home server link doesn't work. Open it again from your home server.")
        }
        return true
    }

    /// Peel's own strut for `profile`, made if there is none, and looked at
    /// again when it starts or stops. A strut that stopped is not started
    /// again from here, only by the person's Set up or Try again: no crash loop.
    func useOwnStrut(_ profile: Profile) {
        if strut == nil { strut = Self.strut(for: profile) }
        strut?.onChange = { [weak self] in
            self?.lookForMemory(restarting: false)
            self?.lookForBridge()
            self?.restartIfGrantsChanged()
            self?.strutChanged()
        }
    }

    private func startStrut(_ strut: BundledStrut, reporting: Bool) {
        Task {
            do { _ = try await strut.start() } catch {
                // Not said once the agent has closed (its account locked or
                // forgotten), or Peel Home moved while it started.
                if reporting, agent != nil, self.strut === strut { notice = PeelError.noted(error, couldNot: String(localized: "start the agent's memory")) }
                // The agent needs it: said in the agent chat, with Try again.
                if agent != nil, self.strut === strut, strut.server == nil {
                    agentBridge.fail(PeelError.noted(error, couldNot: String(localized: "start Peel's memory")))
                }
            }
        }
    }

    /// The strut `profile`'s agent uses, if this build ships one: the app
    /// account's in Peel's folder; a development profile's only with
    /// `-strut YES` (its agent needs it), its data inside the profile's own
    /// folder, so a test account never writes to the real memory.
    static func strut(for profile: Profile) -> BundledStrut? {
        switch profile.kind {
        case .app: BundledStrut(secretKey: profile.strutKey)
        case .development:
            UserDefaults.standard.bool(forKey: "strut") ? {
                let strut = BundledStrut(data: BundledStrut.dataFolder(for: profile), secretKey: profile.strutKey)
                // A test MCP server on this Mac, for a development profile only.
                strut?.allowsLocalMCP = true
                return strut
            }() : nil
        }
    }

    func closeAgent() {
        // A Peel Home move under way is this account's alone.
        macAgent.stopMove()
        homeMove = nil
        automations = AutomationsState()
        agentBridge.stop()
        connections.reset()
        server.close()
        addingApp.close()
        closePeers()
        agent = nil
        closeMemory()
        memoryServer = nil
        appPages.evictAll()
        appPlaces = [:]
        agentConnectFrom = nil
    }
}

/// The credential as JSON in one `SecretItem`: the Keychain in the app.
struct KeptCredential: AgentCredentialStore {
    let item: any SecretItem

    func read() throws -> AgentCredential? {
        try item.read().map { try JSONDecoder().decode(AgentCredential.self, from: $0) }
    }

    func write(_ credential: AgentCredential) throws {
        try item.write(JSONEncoder().encode(credential))
    }

    func delete() throws {
        try item.delete()
    }
}

extension AgentToolTitle {
    /// How a tool that acts was answered: "Allowed once", "Declined".
    static func outcome(_ outcome: ApprovalOutcome, target: String?) -> String {
        switch outcome {
        case .allowedOnce: String(localized: "Allowed once")
        case .alwaysAllowed: target.map { String(localized: "Always allowed for \($0)") } ?? String(localized: "Always allowed")
        case .allowedByRule: target.map { String(localized: "Allowed, always for \($0)") } ?? String(localized: "Allowed, always")
        case .denied: String(localized: "Declined")
        case .stopped: String(localized: "Stopped")
        }
    }

    /// "0.1 s", "12 s".
    static func duration(_ duration: Duration) -> String {
        let seconds = duration / .seconds(1)
        if seconds < 0.05 { return "<0.1 s" }
        return seconds < 10 ? String(format: "%.1f s", seconds) : "\(Int(seconds.rounded())) s"
    }
}

/// One memory beside the agent chat, read from strut when it opens
/// (`MemoryServer.node`), so it shows what memory holds now. A fact or a
/// name in it opens that one in its place; Back goes to the one before.
@MainActor @Observable
final class MemoryPanel: Identifiable {
    let server: MemoryServer
    /// What was opened, the newest last.
    private(set) var trail: [MemoryRef] = []
    /// What each memory read as, so Back shows it again without a call.
    private var read: [String: MemoryNode] = [:]
    /// Why the newest could not be read.
    private(set) var problem: String?
    private var loading: Task<Void, Never>?

    init(server: MemoryServer) {
        self.server = server
    }

    var current: MemoryRef? { trail.last }
    var node: MemoryNode? { current.flatMap { read[$0.id] } }
    var canGoBack: Bool { trail.count > 1 }

    /// The one showing again is read again: after a failure, or to see it as it is now.
    func open(_ ref: MemoryRef) {
        if ref.id == current?.id {
            read[ref.id] = nil
        } else {
            trail.append(ref)
        }
        load()
    }

    func back() {
        guard canGoBack else { return }
        trail.removeLast()
        load()
    }

    func close() {
        loading?.cancel()
    }

    private func load() {
        loading?.cancel()
        problem = nil
        guard let ref = current, read[ref.id] == nil else { return }
        // A row from before memory moved to the graph names the old database's nodes, which are gone.
        guard ref.graph else {
            problem = String(localized: "This is no longer in memory.")
            return
        }
        loading = Task {
            do {
                // A fact is read with its node ("<node>#<fact>"): reading one again reads the node.
                let node = String(ref.id.split(separator: "#", maxSplits: 1).first ?? "")
                let got = try await server.graphNode(node)
                guard !Task.isCancelled else { return }
                if let got {
                    read[node] = got.node
                    for fact in got.facts { read[fact.ref.id] = fact }
                }
                // A fact a search found or a remember wrote opens the node it is about.
                if read[ref.id] == nil, let got, ref.id != node { read[ref.id] = got.node }
                if read[ref.id] == nil { problem = String(localized: "This is no longer in memory.") }
            } catch {
                guard !Task.isCancelled else { return }
                problem = PeelError.noted(error, couldNot: String(localized: "read this memory"))
            }
        }
    }
}
