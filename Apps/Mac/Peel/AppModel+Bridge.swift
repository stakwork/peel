import AgentKit
import Foundation
import PeelAgent
import PeelCore
import PeelUI

/// The agent (docs/agent-on-strut.md, PR 10): its bridge (`BundledBridge`)
/// beside Peel's strut, holding the agent's own account, which this account
/// adds as a contact once, when the person sets it up ("Give your assistant
/// its own account"). Until then nothing of it starts, and nothing is paid.
@MainActor @Observable
final class AgentBridge {
    enum Status: Equatable {
        /// Not on this Mac: no agent, the brain elsewhere, or no strut running.
        case off
        /// The agent's account is not a contact yet: the person's "Set up" starts it.
        case notSetUp
        case starting
        /// The bridge runs and the agent is a contact.
        case running
        case failed(String)
    }

    /// What the bridge is doing, for the agent chat and Account › Peel agent.
    var status = Status.off
    /// The bridge for this launch's profile, made when it first starts.
    @ObservationIgnored var bridge: BundledBridge?
    /// The start in flight, and the strut it started beside.
    @ObservationIgnored var starting: Task<Void, Never>?
    @ObservationIgnored var strut: MemoryServer?
    /// The one announcement of a rename that may still be sent (`AliasAnnouncement`).
    @ObservationIgnored var aliasAnnouncement = AliasAnnouncement()
    /// This start may pair the agent (an invite, a key exchange): it came
    /// from the person's Set up, where the cost was shown. A start on its
    /// own, never; any stop forgets it.
    var pairing = false
    /// A failed local strut run detected while waiting for an agent DM reply.
    struct RunFailure: Equatable {
        /// Plain-language explanation (classified and key-masked).
        var message: String
        /// True on 401/403 or missing model: offers a quick link to Connect a model.
        var needsKeyFix: Bool
    }

    /// Your messages in the agent's DM whose turn Stop ended here: no
    /// "writing…" for them, whether or not the bridge's "Stopped." comes.
    var stopped: Set<String> = []
    /// Local strut error surfaced in the agent DM banner when a run fails
    /// before a bridge reply arrives.
    var runFailure: RunFailure?
    /// The person's automations moving between workflows (`AppModel.moveAutomations`), one move at a time.
    @ObservationIgnored var moving: Task<String?, Never>?

    /// Stopped, and `problem` said with Try again; a failure said already stays.
    func fail(_ problem: String) {
        let said = status
        stop()
        status = if case .failed = said { said } else { .failed(problem) }
    }

    /// Detaches the bridge process for parallel shutdown without waiting.
    func detachForStop() -> Process? {
        starting?.cancel()
        starting = nil
        strut = nil
        pairing = false
        runFailure = nil
        let running = bridge?.detachForStop(quietly: true)
        status = .off
        return running
    }

    func stop() {
        if let running = detachForStop() {
            endProcesses([running], sigtermTimeout: 2, sigkillTimeout: 1)
        }
    }
}

/// Where the agent's own account stands, for the agent chat (in the
/// composer's place until its DM is the chat) and Account › Peel agent.
struct AgentSetUp: Equatable {
    var line: String
    /// Something went wrong: said in the attention colour.
    var problem = false
    /// Under way: a spinner.
    var busy = false
    /// The person's next step: "Set up", or "Try again".
    var action: String?

    /// What the first set-up shows before anything is paid.
    static let offer = AgentSetUp(
        line: String(localized: "Your assistant gets its own Sphinx account, made from your words, and becomes a contact you message from this Mac or your phone. Setting it up costs up to \(Sats.format(msat: BundledBridge.setUpMsat)) from your balance: \(Sats.format(msat: BundledBridge.inviteMsat)) to open its account and \(Sats.format(msat: Engine.keyExchangeMsat + Engine.pingMsat(toTribe: false))) to add it as a contact."),
        action: String(localized: "Set up")
    )
}

extension AppModel {
    var agentBridge: AgentBridge { macAgent.agentBridge }

    /// The agent has its DM here but no model to answer with: the DM's
    /// composer gives way to Connect, and its sidebar row says so.
    var agentNeedsModel: Bool { agentChat != nil && agent?.connection == nil }

    /// The agent's own account, as the person sees it (`AgentSetUp`).
    var agentSetUp: AgentSetUp {
        // Needed first only to set it up: an account it has already stays.
        guard agent?.connection != nil || agentContact != nil else {
            return AgentSetUp(line: String(localized: "Connect a model first: your assistant answers with it."))
        }
        if brain?.moved != nil {
            return AgentSetUp(line: String(localized: "Your assistant runs on your home server. Message it in Direct messages."))
        }
        guard brain == .thisMac else {
            return AgentSetUp(line: String(localized: "Peel couldn't tell where your assistant runs. Choose Use this Mac under Always on to use it."))
        }
        guard hasOwnStrut else {
            return AgentSetUp(line: profile?.kind == .development
                ? String(localized: "This development profile runs your assistant only when Peel is started with -strut YES.")
                : String(localized: "This copy of Peel has no memory of its own to run your assistant."))
        }
        switch agentBridge.status {
        case .off: return AgentSetUp(line: String(localized: "Starting Peel's memory…"), busy: true)
        case .notSetUp: return .offer
        case .starting:
            return AgentSetUp(line: agentBridge.pairing ? String(localized: "Setting up your assistant's account. This can take a minute.") : String(localized: "Starting your assistant…"),
                              busy: true)
        case .running:
            return AgentSetUp(line: agent?.connection == nil
                ? String(localized: "Your assistant is a contact in Direct messages. It answers once you connect a model.")
                : String(localized: "Your assistant is a contact in Direct messages."))
        case .failed(let problem): return AgentSetUp(line: problem, problem: true, action: String(localized: "Try again"))
        }
    }

    // MARK: The agent chat as the agent's DM (docs/agent-on-strut.md, "One conversation")

    /// The agent row's unread count: its DM's.
    var agentUnread: Int {
        agentChat.flatMap { readStates[$0]?.sidebarCount } ?? 0
    }

    /// Your message the agent is answering in its open DM
    /// (`agentUnanswered`), unless Stop ended it here.
    var agentAnswering: Message? {
        guard let agentChat, loadedChat == agentChat, let message = agentUnanswered,
              !(message.uuid.map(agentBridge.stopped.contains) ?? true) else { return nil }
        return message
    }

    /// A card waiting on you in the agent's DM.
    var agentWaiting: Bool {
        agentChat.map { waitingCards[$0] != nil } == true
    }

    /// Polls local `BundledStrut` while `message` is waiting for an agent DM
    /// reply. If the newest `orchestrator` run since `message.date` ended with
    /// `status == "error"`, clears `"writing…"` and surfaces a clear banner.
    /// Without strut yet it returns; the chat starts it again once
    /// `memoryServer` is set (`AgentRunWatch`). Stop is kept in memory only,
    /// so after a relaunch a turn that failed reads as waiting until this
    /// finds its run again.
    func watchAgentRun(for message: Message) async {
        agentBridge.runFailure = nil
        guard brain == .thisMac,
              let server = strut?.server ?? memoryServer,
              let uuid = message.uuid else { return }
        let client = AutomationsClient(server: server)
        // Small clock-skew buffer between the Sphinx message timestamp and strut's `startedAt`.
        let cutoff = message.date.addingTimeInterval(-5)
        try? await Task.sleep(for: .seconds(2))
        while !Task.isCancelled, agentAnswering?.uuid == uuid {
            if let runs = try? await client.workflowRuns(of: "orchestrator", limit: 5),
               let newest = runs.first(where: { ($0.startedAt ?? .distantPast) >= cutoff }) {
                if newest.status == "error" {
                    let raw = newest.errorMessage ?? ""
                    agentBridge.stopped.insert(uuid)
                    agentBridge.runFailure = AgentBridge.RunFailure(
                        message: AgentErrorClassifier.agentDMMessage(for: raw),
                        needsKeyFix: AgentErrorClassifier.isAuthError(raw) || AgentErrorClassifier.isNoModel(raw)
                    )
                    return
                }
            }
            try? await Task.sleep(for: .seconds(3))
        }
    }

    /// Stop in the agent's DM: a `cancel` for the turn in flight, which the
    /// bridge passes to strut, and the cards that turn put up (requests
    /// since your message) come down as Deny; an automation's stay.
    /// "writing…" goes now, so a bridge that never answers leaves nothing
    /// running here.
    func stopAgentTurn() {
        guard let engine, let agentChat, let answering = agentAnswering, let uuid = answering.uuid else { return }
        agentBridge.stopped.insert(uuid)
        let asked = Set(timeline.messages.lazy.filter { !$0.fromMe && $0.date >= answering.date }.compactMap { message in
            if case .envelope(let request)? = message.control, request.op == .request { request.id } else { nil }
        })
        for id in (waitingCards[agentChat] ?? [:]).keys where asked.contains(id) { macAgent.deviceCards.answer(id, .deny) }
        Task {
            do {
                _ = try await engine.sendControl(ControlEnvelope(op: .cancel), text: "Stop", to: agentChat)
            } catch {
                conversationNotices[agentChat] = PeelError.noted(error, couldNot: String(localized: "stop the agent"))
            }
        }
    }

    /// Whether the agent's bridge belongs on this Mac: the agent open and
    /// this Mac its brain.
    private var bridgeRunsHere: Bool { agent != nil && brain == .thisMac }

    /// Whether the agent's DM is the agent chat: its bridge here, or in
    /// Peel Home on the home server, which still asks this Mac for reads and sends.
    private var agentDMHere: Bool { bridgeRunsHere || agent != nil && brain?.moved != nil }

    /// The agent's contact for the agent chat while its DM is here: the one the bridge last set up (`Setting.deviceAgent`),
    /// read now so its DM is the chat before the bridge is back up.
    private func lookForAgentContact() {
        guard agentDMHere, let engine else {
            agentContact = nil
            return
        }
        guard agentContact == nil else { return }
        Task {
            let contact = await engine.deviceAgent
            guard self.engine === engine, agentDMHere, agentContact == nil else { return }
            agentContact = contact
        }
    }

    /// The person's "Set up" (or "Try again"): Peel's strut started again
    /// if it stopped, and a fresh start of the bridge, which pairs the agent
    /// (`BundledBridge.setUp`) only where the cost was on the screen: the
    /// offer, or a Try again after a set-up that failed.
    func setUpAgent() {
        let bridge = agentBridge
        let pair = bridge.status == .notSetUp || bridge.pairing
        bridge.stop()
        lookForMemory(reporting: true)
        lookForBridge(pairing: pair)
    }

    /// The agent was renamed here. The name is the agent's account's nickname:
    /// runner takes it at launch (`RUNNER_ALIAS`) and live after
    /// (`PUT /alias`, `BundledBridge.setAlias`). A running bridge is told at
    /// once, with no restart, and the agent's next message carries the name to
    /// every device and back here (`AgentNameFollow`); the agent sends nothing
    /// extra. Only when that fails (a bundled runner older than the route, the
    /// account not registered yet, no answer) is the bridge started again
    /// with the new name, as before. A bridge that is off or failed is left alone.
    /// `old` is the name before the rename, nil if there was none: the
    /// bridge announces the new name (one note from the agent) only for a
    /// real change (`AliasAnnouncement.shouldAnnounce`). When the bridge had
    /// to start again, the note is tried once it runs, a few times, and only
    /// while this is still the latest rename.
    func agentRenamed(from old: String?, to name: String) {
        agentWasRenamed(to: name)
        let bridge = agentBridge
        let announce = AliasAnnouncement.shouldAnnounce(old: old, new: name)
        let token = bridge.aliasAnnouncement.begin()
        if !announce { bridge.aliasAnnouncement.finish(token) }
        switch bridge.status {
        case .running:
            guard let running = bridge.bridge else { return }
            Task {
                if await running.setAlias(name, announce: announce) {
                    bridge.aliasAnnouncement.finish(token)
                    return
                }
                // The name may have changed again, or the bridge gone, meanwhile.
                guard agent?.name == name, bridge.status == .running else { return }
                restartBridgeForAlias()
                if announce { await announceAfterRestart(name, token: token) }
            }
        case .starting:
            // It reads the name the agent has when it launches, which may be the old one.
            restartBridgeForAlias()
            if announce { Task { await announceAfterRestart(name, token: token) } }
        default: break
        }
    }

    /// Once the restarted bridge runs, asks it to announce `name`: up to
    /// `AliasAnnouncement.tries` times, for an account not registered yet
    /// (503). Stops on a 404 (no such route: nothing can be announced, and
    /// the bridge's first message carries the alias anyway), or when a newer
    /// rename or a change of name has superseded this one.
    private func announceAfterRestart(_ name: String, token: Int) async {
        let bridge = agentBridge
        defer { bridge.aliasAnnouncement.finish(token) }
        func wanted() -> Bool { bridge.aliasAnnouncement.isCurrent(token) && agent?.name == name }
        // Until it runs again; a start that fails or is stopped ends the wait.
        var waited = 0
        while bridge.status != .running {
            guard wanted(), bridge.status == .starting || waited == 0, waited < 60 else { return }
            try? await Task.sleep(for: .seconds(1))
            waited += 1
        }
        for attempt in 0..<AliasAnnouncement.tries {
            guard wanted(), bridge.status == .running, let running = bridge.bridge else { return }
            let status = await running.aliasStatus(name, announce: true)
            switch AliasAnnouncement.step(afterStatus: status) {
            case .done, .stop: return
            case .retry:
                if attempt + 1 < AliasAnnouncement.tries { try? await Task.sleep(for: AliasAnnouncement.wait) }
            }
        }
    }

    private func restartBridgeForAlias() {
        // `lookForBridge` starts again only for a strut it has not started on.
        agentBridge.strut = nil
        lookForBridge()
    }

    /// Starts the bridge when the agent is open here and Peel's own strut
    /// runs, and stops it when either is no longer so. Looked at when the agent
    /// opens and whenever strut starts or stops; a strut started again
    /// (a new key and port) gets a new bridge.
    func lookForBridge(pairing: Bool = false) {
        lookForAgentContact()
        let bridge = agentBridge
        guard bridgeRunsHere, let profile, let engine,
              let server = strut?.server else {
            // Peel's strut stopped under it: said, with Try again, since nothing else starts it again now.
            if bridgeRunsHere, bridge.status != .off {
                bridge.fail(String(localized: "Peel's memory on this Mac stopped."))
            } else if bridge.status != .off {
                bridge.stop()
            }
            return
        }
        guard bridge.strut != server else { return }
        // A start still running (a key exchange cannot be cut short) ends first.
        let previous = bridge.starting
        bridge.stop()
        bridge.strut = server
        bridge.pairing = pairing
        bridge.status = .starting
        bridge.starting = Task {
            await previous?.value
            do {
                try await startBridge(bridge, for: profile, engine: engine, beside: server)
            } catch is CancellationError {
            } catch is BundledBridge.NotSetUp {
                bridge.status = .notSetUp
            } catch {
                guard !Task.isCancelled else { return }
                bridge.bridge?.stop(quietly: true)
                bridge.status = .failed(PeelError.noted(error, couldNot: String(localized: "start the agent's bridge")))
            }
        }
    }

    /// The bridge for `profile`, set up for the agent's account (`BundledBridge.setUp`).
    private func startBridge(_ bridge: AgentBridge, for profile: Profile, engine: Engine, beside server: MemoryServer) async throws {
        guard let running = bridge.bridge ?? BundledBridge(data: BundledBridge.dataFolder(for: profile)) else {
            throw PeelError(String(localized: "This build of Peel has no bridge (scripts/stage-bridge.sh)."))
        }
        bridge.bridge = running
        running.onChange = { [weak bridge, weak running] in
            // Runner stopped by itself: tried again only when strut starts again or on the person's Try again.
            guard let bridge, let running, running.server == nil, bridge.bridge === running,
                  bridge.status != .off else { return }
            bridge.strut = nil
            bridge.status = .failed(String(localized: "The agent's bridge stopped."))
            // No step posts to its port again.
            Task { try? await AutomationsClient(server: server).forgetBridge() }
        }
        // The steps the orchestrator's turns ask this Mac through, before the bridge runs a turn.
        let client = AutomationsClient(server: server)
        try await client.installOrchestrator()
        // Its page about a server of the person's own, not waited for: a turn without it still answers.
        Task {
            do { try await client.installServerPage() } catch { Diagnostics.note(error: error) }
        }
        // Its linked servers, before a turn can name one; the apps read again, not waited for.
        await syncPeers(on: server)
        refreshApps()
        let account = try await running.setUp(on: engine, beside: server, alias: agent?.name ?? String(localized: "Agent"), pair: bridge.pairing)
        try Task.checkCancellation()
        // Only now does this Mac answer the agent's requests: its reads and cards.
        try await engine.setDeviceAgent(account.pubkey)
        agentContact = account.pubkey
        // Where the steps reach the bridge now.
        guard let reached = running.server else { throw PeelError(String(localized: "The agent's bridge stopped.")) }
        try await client.useBridge(reached)
        try Task.checkCancellation()
        bridge.status = .running
        // The linked servers' tokens, for runner's rooms on their struts.
        await handPeersToBridge()
        // The person's automations run here now, their reports to the DM.
        await moveAutomations(on: server, to: Orchestrator.automationWorkflow, callback: reached.runEnds)
    }
}
