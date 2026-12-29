import AgentKit
import Foundation
import os
import PeelCore

/// strut answered about the proposal: it has none by that id, it is not
/// this Mac's to read, or the answer was not that record. Not worth asking
/// again, where a strut that does not answer is.
public struct ProposalRefused: Error, LocalizedError {
    public let reason: String

    public init(_ reason: String) {
        self.reason = reason
    }

    public var errorDescription: String? { reason }
}

/// How the Mac reads one of Peel's own strut's proposals for its card, and
/// keeps what it read: `read` the record (`AutomationsClient.readProposal`;
/// the watch reads with the same), `peer` the call to a linked server a
/// hand-off proposal is (`AutomationsClient.peerRequest`), `keep` what was read
/// (`ProposalWatch`), from which the card is drawn now and after. For the
/// calls a workflow run waits on, which the bridge never brings
/// (`DeviceActions.answerWaitingCalls`): `waiting` lists them
/// (`AutomationsClient.waitingCalls`) and `decide` answers one on strut,
/// with why when turned down (`AutomationsClient.decideProposal`).
public struct ProposalReader: Sendable {
    public var read: @Sendable (String) async throws -> ProposalRead
    public var peer: @Sendable (ProposalRecord) async throws -> PeerRequest
    public var keep: @Sendable (DeviceRequest, ProposalRecord) async -> Void
    /// How long a read strut does not answer is tried again before the
    /// card is refused: strut may be starting again.
    public var patience: TimeInterval
    public var waiting: @Sendable () async throws -> [String]
    public var decide: @Sendable (_ id: String, _ accept: Bool, _ reason: String?) async throws -> Void

    public init(
        read: @escaping @Sendable (String) async throws -> ProposalRead,
        peer: @escaping @Sendable (ProposalRecord) async throws -> PeerRequest,
        keep: @escaping @Sendable (DeviceRequest, ProposalRecord) async -> Void, patience: TimeInterval = 90,
        waiting: @escaping @Sendable () async throws -> [String] = { [] },
        decide: @escaping @Sendable (String, Bool, String?) async throws -> Void = { _, _, _ in }
    ) {
        self.read = read
        self.peer = peer
        self.keep = keep
        self.patience = patience
        self.waiting = waiting
        self.decide = decide
    }
}

/// The device requests that act as you (docs/agent-on-strut.md, "Sends as
/// you" and "Approvals"), on the Mac: `send`, planned by the send tool
/// and allowed on its card in the agent's DM (or by an "Always allow" rule),
/// or, for an automation, by its send grant; and `approve`, the card alone,
/// which may make a send grant. The card goes through the approval gate and
/// its rules (`ApprovalGate`), and what runs is what it showed. A card past the
/// request's time closes itself as `expired`. Every other kind is a read
/// (`DeviceReads`).
public struct DeviceActions: Sendable {
    /// Puts the card up in the agent's DM and waits for your answer; nil
    /// when it was taken down unanswered (the account closed), so the
    /// request is asked again once it is open. Cancelled, it is taken down.
    public typealias Ask = @Sendable (DeviceRequest, ApprovalRequest) async -> ApprovalDecision?

    let engine: Engine
    let tools: SphinxTools
    let reads: DeviceReads
    let rules: ApprovalRules
    let grants: SendGrants
    /// How one of strut's proposals is read for its card (`ProposalReader`); nil, the bridge's words.
    let proposals: ProposalReader?
    let ask: Ask
    /// A card remembered an "Always allow" or kept a send grant.
    let changed: @Sendable () -> Void

    /// The most a request may say a message pays, or a grant allow.
    static let maxPriceSats = 1_000_000
    /// How far ahead an automation's send may expire: the spec's fire time
    /// plus 10 minutes, with room for the clocks. A send naming an automation
    /// and expiring later is no automation's run.
    static let automationWindow: TimeInterval = 15 * 60
    /// The send tool's name, which the "Always allow" rules are kept under.
    static let sendTool = "send_sphinx_message"
    /// Why no send or grant names the chat that asks: what you write there is
    /// your own word to the agent, so the agent never writes there as you.
    static let ownChat = "That is your own chat with the user, so you may not write there as them: "
        + "your reply, and an automation's result, reach it by themselves."
    /// The most posts one automation run may ask for: a run steered by a
    /// message it read can loop, and each post may pay.
    static let postsPerRun = 5

    /// The automation sends asked for, by run (a request id is `<run>/<hash>`),
    /// while Peel runs: a run lives minutes, and Peel's restart cuts it short.
    let posts = OSAllocatedUnfairLock(initialState: [Substring: Int]())

    /// Counts one more post for `request`'s run; false once it has had `postsPerRun`.
    func admitPost(_ request: String) -> Bool {
        let run = request.lastIndex(of: "/").map { request[..<$0] } ?? Substring(request)
        return posts.withLock { counts in
            // Only the runs of the last little while matter.
            if counts.count > 1000 { counts.removeAll() }
            guard counts[run, default: 0] < Self.postsPerRun else { return false }
            counts[run, default: 0] += 1
            return true
        }
    }

    /// `proposals`: how a `proposal:` card's record is read from strut and kept.
    public init(
        engine: Engine, rules: ApprovalRules, proposals: ProposalReader? = nil,
        ask: @escaping Ask, changed: @escaping @Sendable () -> Void = {}
    ) {
        self.engine = engine
        tools = SphinxTools(storage: engine.storage)
        reads = DeviceReads(storage: engine.storage, myAlias: { await engine.myAlias }, attachments: AttachmentReader(engine: engine))
        self.rules = rules
        grants = SendGrants(beside: rules)
        self.proposals = proposals
        self.ask = ask
        self.changed = changed
    }

    /// The handler `Engine.answerDeviceRequests` takes.
    public var handler: DeviceRequestHandler {
        { request in await answer(request) }
    }

    func answer(_ request: DeviceRequest) async -> DeviceAnswer? {
        guard ["send", "approve"].contains(request.kind) else { return await reads.answer(request.kind, request.args) }
        guard case .object = request.args, let args = try? AgentKit.JSONValue(encoding: request.args) else {
            return .failed("args must be a JSON object")
        }
        return request.kind == "send" ? await send(request, args) : await approve(request, args)
    }

    // MARK: - send

    /// `chat`, `text`, `thread_uuid?`, `reply_to_uuid?`, `max_price_sats`
    /// (0 when left out: a contact, never a tribe) and `automation?`.
    private func send(_ request: DeviceRequest, _ args: AgentKit.JSONValue) async -> DeviceAnswer? {
        guard let maxPriceSats = Self.sats(args["max_price_sats"]) else {
            return .failed("max_price_sats must be a whole number of sats from 0 to \(Self.maxPriceSats)")
        }
        var input: [String: AgentKit.JSONValue] = [:]
        for key in ["chat", "text", "thread_uuid", "reply_to_uuid"] { input[key] = args[key] }
        let automation = SphinxTools.optional("automation", in: args)
        var cap = maxPriceSats
        if let automation {
            guard request.deadline.timeIntervalSinceNow <= Self.automationWindow else {
                return .denied("A send for an automation expires within \(Int(Self.automationWindow / 60)) minutes of its run; nothing was sent.")
            }
            guard let grant = try? grants.grant(for: automation) else {
                return .denied("No send grant for this automation: it may not post as you. Ask the user to allow it again.")
            }
            guard admitPost(request.id) else {
                return .denied("This run has posted \(Self.postsPerRun) times already, the most one run may; nothing was sent.")
            }
            cap = min(cap, grant.maxPriceSats)
            // Decision 1 of automations-and-jobs.md.
            if let text = SphinxTools.optional("text", in: args), !text.hasPrefix(Message.agentPrefix) {
                input["text"] = .string(Message.agentPrefix + text)
            }
            return await planned(request, .object(input), cap: cap, pricesMsat: grant.pricesMsat) { intent, run in
                guard let chat = intent.target, grant.chats.contains(where: { $0.id == chat.id }) else {
                    return .denied("This automation's grant does not cover \(intent.target?.name ?? "that chat"); nothing was sent.")
                }
                return await sent(request, run)
            }
        }
        return await planned(request, .object(input), cap: cap) { intent, run in
            if let refusal = await decide(request, tool: Self.sendTool, intent: intent) { return refusal.answer }
            return await sent(request, run)
        }
    }

    /// The send tool's plan for `input`, then `act` on its card and run; a
    /// plan with nothing to approve (a name that matches two chats, a price
    /// over `cap` or a tribe's in `pricesMsat`) is the answer, as `failed`.
    private func planned(
        _ request: DeviceRequest, _ input: AgentKit.JSONValue, cap: Int, pricesMsat: [String: UInt64] = [:],
        act: (ToolIntent, @Sendable () async throws -> Tool.Output) async -> DeviceAnswer?
    ) async -> DeviceAnswer? {
        let plan: Tool.Plan
        do {
            plan = try await tools.send(through: engine, for: request, maxPriceSats: cap, pricesMsat: pricesMsat).plan(input)
        } catch {
            return .failed(error.localizedDescription)
        }
        switch plan {
        case .result(let output): return .failed(output.text)
        case .action(let intent, _) where intent.target?.id == request.agent: return .failed(Self.ownChat)
        case .action(let intent, let run): return await act(intent, run)
        }
    }

    /// Runs an allowed send. Past the request's time it was refused before
    /// anything was made: `expired`. A failure once the message was stored
    /// the engine answers `unknown`.
    private func sent(_ request: DeviceRequest, _ run: @Sendable () async throws -> Tool.Output) async -> DeviceAnswer {
        do {
            return .done(try await run().text)
        } catch {
            return Date() > request.deadline ? .expired : .failed(error.localizedDescription)
        }
    }

    // MARK: - approve

    /// `intent` (a `ToolIntent`: `action`, `content?`, `details?`, `cost?`)
    /// and `grant?` (`automation`, `name?`, `chats`, `max_price_sats`). The
    /// intent is the agent's words, shown as they are; a grant's chats and
    /// cap are worded here, from this Mac's chats. "Always allow" is never
    /// offered: the intent names no target.
    private func approve(_ request: DeviceRequest, _ args: AgentKit.JSONValue) async -> DeviceAnswer? {
        // One of strut's proposals, relayed by the bridge as `proposal:<id>`:
        // read from strut's own record, which is kept so the card is drawn
        // from it, now and after. A call to a linked server's Jamie is worded
        // here (`peerCall`); any other step gets the record's card
        // (`proposalCard`). One that cannot be read is refused, never shown
        // in the bridge's words; a proposal takes no send grant.
        let proposal = request.id.hasPrefix(Self.proposalPrefix)
        if proposal, let proposals { return await self.proposal(request, with: proposals, runWaits: false) }
        var intent: ToolIntent
        var grant: SendGrant?
        /// The grant on file for the automation a delete card is for: it goes once allowed.
        var dropped: SendGrant?
        do {
            intent = try Self.intent(args["intent"])
            // A proposal takes no send grant.
            if !proposal, let asked = args["grant"], asked["chats"] != nil {
                grant = try await self.grant(asked, for: request)
            } else if !proposal, let id = args["grant"].flatMap({ SphinxTools.optional("automation", in: $0) }),
                      let kept = try grants.grant(for: id) {
                // The grant it has, named on the card: a changed prompt posts where the
                // old one did. strut words a delete's card "Delete “name”".
                if intent.action.hasPrefix("Delete ") {
                    dropped = kept
                    intent.details.insert("It may no longer post as you to \(kept.summary).", at: 0)
                } else {
                    intent.details.insert("It already posts as you to \(kept.summary) without asking; that stays.", at: 0)
                }
            }
        } catch {
            return .failed(error.localizedDescription)
        }
        // Allowed before, and Peel stopped before it answered: the grant stands.
        if let grant, (try? grants.grant(for: grant.automation))?.request == request.id {
            return .done("Allowed. The automation may post to \(grant.summary).")
        }
        if let grant {
            let who = grant.name.map { String(localized: "the automation \u{201C}\($0)\u{201D}", table: "Shared") } ?? String(localized: "this automation", table: "Shared")
            let names = ListFormatter.localizedString(byJoining: grant.chats.map(\.name))
            let prefix = Message.agentPrefix.trimmingCharacters(in: .whitespaces)
            // The Mac's own words first, before the agent's.
            intent.details.insert(String(localized: "Lets \(who) post as you to \(names) without asking, each message starting with \u{201C}\(prefix)\u{201D}", table: "Shared"), at: 0)
            // Always a cost, so a grant is only made by a click, never by Return.
            intent.cost = if grant.maxPriceSats == 0 {
                String(localized: "No sats: only chats that cost nothing to post in.", table: "Shared")
            } else if let each = grant.pricesMsat.values.max() {
                String(localized: "Up to \(grant.maxPriceSats) sats a message: \(Sats.exact(msat: each)) for a short one, more for a longer one. Paid from your balance.", table: "Shared")
            } else {
                String(localized: "Up to \(grant.maxPriceSats) sats a message, paid from your balance.", table: "Shared")
            }
        }
        if let refusal = await decide(request, tool: "approve", intent: intent) { return refusal.answer }
        if let dropped {
            // Before strut deletes it: an automation whose delete then fails posts nowhere until allowed again.
            do {
                try grants.revoke(automation: dropped.automation)
            } catch {
                return .failed("The automation's send grant could not be revoked: \(error.localizedDescription)")
            }
            changed()
        }
        guard var grant else { return .done("Allowed.") }
        grant.request = request.id
        do {
            try grants.keep(grant)
        } catch {
            return .failed("Allowed, but the send grant could not be kept: \(error.localizedDescription)")
        }
        changed()
        return .done("Allowed. The automation may post to \(grant.summary).")
    }

    /// The id the bridge gives a card for one of strut's proposals.
    public static let proposalPrefix = "proposal:"
    /// The tool a linked server's "Always allow" is kept under: the step that hands a request to one.
    public static let peerTool = ProposalRecord.handOffStep
    /// The tool a workflow call's "Always allow" is kept under (`workflowCall`).
    public static let workflowCallTool = "workflow-call"
    /// How long a card for a call a workflow run waits on stays up before
    /// it is asked again, as long as the bridge's last.
    static let waitingCardTime: TimeInterval = 24 * 3600

    /// One of strut's proposals on its card: read from strut's own record,
    /// which is kept so the card is drawn from it, now and after. A call to
    /// a linked server's Jamie is worded here (`peerCall`), or, when a workflow
    /// run waits on it, as that workflow's call (`workflowCall`); any other
    /// step gets the record's card (`proposalCard`). One that cannot be read
    /// is refused, never shown in the bridge's words; a proposal takes no
    /// send grant.
    private func proposal(_ request: DeviceRequest, with proposals: ProposalReader, runWaits: Bool) async -> DeviceAnswer? {
        do {
            let record = try await Self.readProposal(String(request.id.dropFirst(Self.proposalPrefix.count)), with: proposals,
                                                     before: request.deadline)
            await proposals.keep(request, record)
            guard record.status == .pending else { return .failed("strut's proposal is no longer waiting.") }
            guard record.isHandOff else { return await proposalCard(request, record) }
            let asked = try await proposals.peer(record)
            let again: @Sendable () async throws -> PeerRequest = { try await proposals.peer(record) }
            return runWaits
                ? await workflowCall(request, asked, from: record.by.workflow, again: again)
                : await peerCall(request, asked, again: again)
        } catch {
            // Cut short (the account closing): asked again once it is open, never turned down for it. A
            // workflow run's, at the next look: as the account opens, its servers may not be synced yet.
            if runWaits || Task.isCancelled || error is CancellationError { return nil }
            return .failed("Peel could not read this request from strut, so it was not shown: \(error.localizedDescription)")
        }
    }

    // MARK: - Calls a workflow run waits on

    /// The calls a workflow run on Peel's own strut waits on (a scheduled
    /// run asking a linked server's workflow, strut#1054): strut parks the
    /// run on its proposal and sends no `run.end`, so the bridge never brings
    /// these. Every `every`, they are listed (`ProposalReader.waiting`) and
    /// each new one is asked on its card here, as `agent`'s (the agent's DM,
    /// nil while it has none: none is asked), and decided on strut with the
    /// answer as the bridge decides one it brought: allowed accepts, denied
    /// rejects, one its card could not show rejects with why. One that could
    /// not be read, or whose card ran out or came down unanswered, is asked
    /// again at a later look. Until cancelled.
    public func answerWaitingCalls(agent: @escaping @Sendable () async -> String?, every: Duration = .seconds(30)) async {
        guard let proposals else { return }
        // The calls asked now, by id: the task of each whose card is up; nil once strut is being told,
        // kept until a look no longer lists it, so a list read just before the decision asks nothing again.
        let asking = OSAllocatedUnfairLock(initialState: [String: Task<Void, Never>?]())
        await withTaskCancellationHandler {
            while !Task.isCancelled {
                if let agent = await agent(), let ids = try? await proposals.waiting() {
                    asking.withLock { calls in
                        for (id, task) in calls where !ids.contains(id) {
                            // Over elsewhere (decided on strut's page, its run cancelled): its card comes down.
                            if let task { task.cancel() } else { calls.removeValue(forKey: id) }
                        }
                        for id in ids where ProposalRecord.isID(id) && calls[id] == nil {
                            calls[id] = Task {
                                if let decision = await waitingAnswer(id, agent: agent, with: proposals) {
                                    // Never cut short once strut is being told: an accept runs the call there.
                                    asking.withLock { $0[id] = .some(nil) }
                                    if (try? await proposals.decide(id, decision.accept, decision.reason)) != nil { return }
                                }
                                // Strut told nothing: asked again at the next look that lists it.
                                asking.withLock { _ = $0.removeValue(forKey: id) }
                            }
                        }
                    }
                }
                try? await Task.sleep(for: every)
            }
        } onCancel: {
            asking.withLock { for task in $0.values { task?.cancel() } }
        }
    }

    /// Asks about one call a workflow run waits on and decides it on strut.
    func answerWaitingCall(_ id: String, agent: String, with proposals: ProposalReader) async {
        guard let decision = await waitingAnswer(id, agent: agent, with: proposals) else { return }
        // Not told (strut stopped meanwhile): still pending there, so asked again at the next look.
        try? await proposals.decide(id, decision.accept, decision.reason)
    }

    /// The answer to one call a workflow run waits on, as strut takes it:
    /// accept, or reject with why when its card could not be shown. Nil
    /// when strut is to be told nothing: not read, its card ran out, or
    /// stopped (the account closing, or the call over elsewhere, takes its
    /// card down as a Deny), so it is asked again if it still waits.
    func waitingAnswer(_ id: String, agent: String, with proposals: ProposalReader) async -> (accept: Bool, reason: String?)? {
        let request = DeviceRequest(agent: agent, id: Self.proposalPrefix + id, kind: "approve", args: .object([:]),
                                    deadline: Date().addingTimeInterval(Self.waitingCardTime))
        guard let answer = await proposal(request, with: proposals, runWaits: true), !Task.isCancelled else { return nil }
        switch answer.status {
        case .done: return (true, nil)
        case .denied: return (false, nil)
        case .failed: return (false, answer.error ?? "Peel could not show the card.")
        case .expired, .unknown: return nil
        }
    }

    /// A call a workflow run on Peel's own strut waits on, on a card naming
    /// the workflow that asks, the linked server and the workflow there, and
    /// showing all it sends: refused if it holds more than the card can
    /// show, or names a thread not the member's own. "Always allow" is for
    /// that exact pair (`workflowRuleTarget`), whatever input the call later
    /// sends.
    /// `again` reads the call once more: it is sent only if it still goes
    /// to the same member there once allowed.
    private func workflowCall(_ request: DeviceRequest, _ asked: PeerRequest, from caller: String,
                              again: @Sendable () async throws -> PeerRequest) async -> DeviceAnswer? {
        // A message alone as its text, as a call from a chat shows it; else the whole input.
        let shown: String? = asked.input.flatMap { input in
            if input == .null || input == .object([:]) { return nil }
            if let prompt = asked.prompt, !asked.more { return prompt }
            return input.jsonString
        }
        guard !asked.callMore, !caller.isEmpty, ToolIntent.isShowable(caller),
              shown.map({ $0.count <= SphinxTools.maxMessage && ToolIntent.isShowable($0) }) ?? true else {
            return .failed("This request to \(asked.name) holds more than its card can show, so it was not sent.")
        }
        let workflow = TextLine.clean(asked.workflow, max: ChatData.maxName)
        let server = asked.server
        // Its Jamie only in the member's own thread there, as from a chat.
        guard asked.session.map(server.ownsSession) ?? (asked.workflow != "orchestrator") else {
            return .failed("Not sent: a request to \(asked.name) must name the session \(server.actor)/<conversation>, the user's own thread there.")
        }
        let details = ["Asked by your workflow \u{201C}\(caller)\u{201D}", "On \(server.host), as \(server.person)"]
        let peer = Self.serverRuleTarget(server)
        let card = ToolIntent(action: "Run \u{201C}\(workflow)\u{201D} on \(asked.name)?", content: shown, details: details,
                              target: ToolIntent.Target(id: Self.workflowRuleTarget(caller: caller, peer: peer, workflow: asked.workflow),
                                                        name: "\(caller) \u{2192} \(workflow) on \(asked.name)"))
        if let refusal = await decide(request, tool: Self.workflowCallTool, intent: card) { return refusal.answer }
        // Forgotten, or linked again as someone else, while the card waited: strut now holds another token.
        guard let now = (try? await again())?.server, now.url == server.url, now.actor == server.actor else {
            return .failed("Not sent: \(asked.name) changed while this waited. Ask again.")
        }
        return .done("Allowed.")
    }

    /// What a workflow call's "Always allow" names: the workflow that asks,
    /// the linked server (`serverRuleTarget`), and the workflow there,
    /// exactly.
    public static func workflowRuleTarget(caller: String, peer: String, workflow: String) -> String {
        AgentKit.JSONValue.array([.string(caller), .string(peer), .string(workflow)]).jsonString
    }

    /// The linked server (`serverRuleTarget`) a workflow call's "Always
    /// allow" is for, or the workspace id in one an earlier build kept; nil
    /// for any other rule.
    public static func peer(ofWorkflowRule target: ToolIntent.Target) -> String? {
        guard let parts = (try? AgentKit.JSONValue(parsing: target.id))?.array, parts.count == 3 else { return nil }
        return parts[1].string
    }

    /// The card for any other proposal: drawn by the Mac from the record it
    /// kept (`ProposalReader.keep`), with the card's own buttons; here only
    /// its title marks what waits, and the gate keeps its time. Never
    /// "Always allow": a rule would cover any input of the step.
    private func proposalCard(_ request: DeviceRequest, _ record: ProposalRecord) async -> DeviceAnswer? {
        let intent = ToolIntent(action: record.card?.title ?? record.title)
        if let refusal = await decide(request, tool: record.step, intent: intent) { return refusal.answer }
        return .done("Accepted.")
    }

    /// Reads proposal `id` from strut, trying again while strut does not
    /// answer (it may be starting again) for `reader.patience` at most, and
    /// never past the request's time; one strut says it has not got is not
    /// asked for again.
    static func readProposal(_ id: String, with reader: ProposalReader, before deadline: Date) async throws -> ProposalRecord {
        let giveUp = min(deadline, Date().addingTimeInterval(reader.patience))
        var wait: TimeInterval = 2
        while true {
            do {
                switch try await reader.read(id) {
                case .record(let record, _): return record
                case .gone: throw ProposalRefused("strut has no proposal \(id).")
                case .forbidden: throw ProposalRefused("strut's proposal \(id) is not this Mac's to read.")
                }
            } catch let refused as ProposalRefused {
                throw refused
            } catch {
                guard !Task.isCancelled, Date().addingTimeInterval(wait) < giveUp else { throw error }
                try await Task.sleep(for: .seconds(wait))
                wait = min(wait * 2, 30)
            }
        }
    }

    /// The workspace an "Always allow" an earlier build kept under `peerTool`
    /// is for; nil for a server's (`isServerRule`), which never ends in
    /// `/orchestrator`.
    public static func peer(ofRule target: ToolIntent.Target) -> String? {
        target.id.hasSuffix("/orchestrator") ? String(target.id.dropLast("/orchestrator".count)) : nil
    }

    /// What a linked server's "Always allow" names (docs/box-agent-peer.md):
    /// its Jamie, for that member, at that address, so it never covers
    /// another server that later has its short name, or another member.
    public static func serverRuleTarget(_ server: BoxLink) -> String {
        "box:\(server.url.absoluteString)#\(server.actor)"
    }

    /// Whether an "Always allow" under `peerTool` is a linked server's.
    public static func isServerRule(_ target: ToolIntent.Target) -> Bool {
        isServer(target.id)
    }

    /// Whether `peer` (of `peer(of:)`) is a linked server's (`serverRuleTarget`).
    public static func isServer(_ peer: String) -> Bool {
        peer.hasPrefix("box:")
    }

    /// The linked server (`serverRuleTarget`) an "Always allow" for a call to
    /// one is for, the server's own (`peerTool`) or a workflow's call there
    /// (`workflowCallTool`), or the workspace id in one an earlier build kept
    /// ("" when the rule names none); nil for any other rule.
    public static func peer(of rule: ApprovalRule) -> String? {
        switch rule.tool {
        case peerTool: rule.target.map { isServerRule($0) ? $0.id : peer(ofRule: $0) ?? "" } ?? ""
        case workflowCallTool: rule.target.flatMap(peer(ofWorkflowRule:)) ?? ""
        default: nil
        }
    }

    /// A call to a linked server's Jamie on a card that shows all it sends:
    /// refused if it holds more than the card can show, or names a thread
    /// not the member's own. "Always allow" is for that server's Jamie only,
    /// never another workflow there.
    /// `again` reads the call once more: it is sent only if it still goes
    /// to the same member there once allowed.
    private func peerCall(_ request: DeviceRequest, _ asked: PeerRequest,
                          again: @Sendable () async throws -> PeerRequest) async -> DeviceAnswer? {
        guard let prompt = asked.prompt, prompt.count <= SphinxTools.maxMessage, ToolIntent.isShowable(prompt), !asked.more else {
            return .failed("This request to \(asked.name) holds more than its card can show, so it was not sent.")
        }
        let assistant = asked.workflow == "orchestrator"
        let server = asked.server
        // Only the member's own thread there (its Jamie needs one): any other id is strut's `peer/<id>`, shared by whoever names it.
        guard asked.session.map(server.ownsSession) ?? !assistant else {
            return .failed("Not sent: a request to \(asked.name) must name the session \(server.actor)/<conversation>, the user's own thread there.")
        }
        var details = ["To Jamie on \(server.host), as \(server.person)"]
        let rule = Self.serverRuleTarget(server)
        if !assistant { details.append("Runs its workflow \u{201C}\(TextLine.clean(asked.workflow, max: ChatData.maxName))\u{201D}") }
        let card = ToolIntent(action: "Send this to \(asked.name)?", content: prompt, details: details,
                              target: assistant ? ToolIntent.Target(id: rule, name: asked.name) : nil)
        if let refusal = await decide(request, tool: Self.peerTool, intent: card) { return refusal.answer }
        // Forgotten, or linked again as someone else, while the card waited: strut now holds another token.
        guard let now = (try? await again())?.server, now.url == server.url, now.actor == server.actor else {
            return .failed("Not sent: \(asked.name) changed while this waited. Ask again.")
        }
        return .done("Allowed.")
    }

    /// The card's words from the request, each one shown in full: the action
    /// and each detail on one line, since a line of its own is Peel's to add.
    static func intent(_ value: AgentKit.JSONValue?) throws -> ToolIntent {
        func text(_ key: String, max: Int, in value: AgentKit.JSONValue) throws -> String? {
            guard let field = value[key] else { return nil }
            guard let text = field.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
                  text.count <= max, ToolIntent.isShowable(text) else {
                throw ToolFailure(errorDescription: "intent.\(key) must be showable text of at most \(max) characters")
            }
            return text
        }
        func line(_ key: String, max: Int, in value: AgentKit.JSONValue) throws -> String? {
            try text(key, max: max, in: value)?.split(whereSeparator: \.isNewline).joined(separator: " ")
        }
        guard let value, case .object = value, let action = try line("action", max: 200, in: value) else {
            throw ToolFailure(errorDescription: "intent is required, with an action")
        }
        let details = value["details"]?.array ?? []
        guard details.count <= 10 else { throw ToolFailure(errorDescription: "intent.details takes at most 10 lines") }
        return ToolIntent(
            action: action, content: try text("content", max: SphinxTools.maxMessage, in: value),
            details: try details.map { try line("line", max: 300, in: ["line": $0]) ?? "" },
            cost: try line("cost", max: 200, in: value)
        )
    }

    /// A grant's automation, name, chats (each found on this Mac) and cap.
    /// With no cap asked, what 4,000 plain letters to the dearest of its
    /// chats cost now, all their parts (a contact costs nothing), and what
    /// each tribe charges for one, which a send is then held to as well: the
    /// card shows both, and a tribe that raises its price needs a new yes.
    private func grant(_ value: AgentKit.JSONValue, for request: DeviceRequest) async throws -> SendGrant {
        guard let automation = SphinxTools.optional("automation", in: value), automation.count <= 128 else {
            throw ToolFailure(errorDescription: "grant.automation is required")
        }
        let name = SphinxTools.optional("name", in: value)
        guard name.map({ $0.count <= 200 && !$0.contains(where: \.isNewline) && ToolIntent.isShowable($0) }) != false else {
            throw ToolFailure(errorDescription: "grant.name must be one showable line of at most 200 characters")
        }
        guard let asked = value["chats"]?.array?.compactMap(\.string), (1...20).contains(asked.count) else {
            throw ToolFailure(errorDescription: "grant.chats must name 1 to 20 chats")
        }
        guard var cap = Self.sats(value["max_price_sats"]) else {
            throw ToolFailure(errorDescription: "grant.max_price_sats must be a whole number of sats from 0 to \(Self.maxPriceSats)")
        }
        let priced = value["max_price_sats"] == nil
        var pricesMsat: [String: UInt64] = [:]
        let all = try await tools.chats()
        var chats: [ToolIntent.Target] = []
        for query in asked {
            let chat: Conversation
            do {
                chat = try tools.resolve(query, among: all)
            } catch let notFound as SphinxTools.NotFound {
                throw ToolFailure(errorDescription: notFound.text)
            }
            guard chat.chat != request.agent else { throw ToolFailure(errorDescription: Self.ownChat) }
            if !chats.contains(where: { $0.id == chat.chat }) {
                chats.append(ToolIntent.Target(id: chat.chat, name: TextLine.clean(chat.name, max: ChatData.maxName)))
                if priced, chat.isTribe {
                    let long = String(repeating: "x", count: SphinxTools.maxMessage)
                    guard let price = try await engine.messagePrice(of: long, to: chat.chat) else {
                        throw ToolFailure(errorDescription: "\(ChatData.quoted(chat))'s price is not known on this Mac yet; name grant.max_price_sats")
                    }
                    // Whole sats, rounded up, at most the Mac's most: a tribe's price is the network's word.
                    let sats = price.msat / Sats.msatPerSat + (price.msat % Sats.msatPerSat > 0 ? 1 : 0)
                    cap = max(cap, Int(min(sats, UInt64(Self.maxPriceSats))))
                    pricesMsat[chat.chat] = price.eachMsat
                }
            }
        }
        return SendGrant(automation: automation, name: name, chats: chats, maxPriceSats: cap, pricesMsat: pricesMsat)
    }

    /// Whole sats from 0 to `maxPriceSats`; nil (left out) is 0.
    static func sats(_ value: AgentKit.JSONValue?) -> Int? {
        guard let value else { return 0 }
        guard case .number(let number) = value, number == number.rounded(), (0...Double(maxPriceSats)).contains(number) else {
            return nil
        }
        return Int(number)
    }

    // MARK: - The card

    /// Why a card did not allow: its answer, nil when it was taken down
    /// unanswered (asked again once the account is open).
    struct Refusal {
        let answer: DeviceAnswer?
    }

    /// Asks through the gate (an "Always allow" rule, or the card), until
    /// the request's time: a card still up then closes itself, and a click
    /// after it does nothing. Nil when allowed.
    private func decide(_ request: DeviceRequest, tool: String, intent: ToolIntent) async -> Refusal? {
        let gate = ApprovalGate(rules: rules) { approval in await ask(request, approval) }
        let approval = ApprovalRequest(callID: request.id, tool: tool, intent: intent)
        let outcome = await withTaskGroup(of: ApprovalOutcome?.self) { group in
            group.addTask { await gate.approve(approval) }
            group.addTask {
                try? await Task.sleep(for: .seconds(max(request.deadline.timeIntervalSinceNow, 0)))
                return nil
            }
            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
        guard let outcome, Date() <= request.deadline else {
            // Cancelled before its time (the work stopped): asked again later.
            return Refusal(answer: Task.isCancelled ? nil : .expired)
        }
        if outcome == .alwaysAllowed { changed() }
        switch outcome {
        case .allowedOnce, .alwaysAllowed, .allowedByRule: return nil
        case .denied: return Refusal(answer: .denied())
        case .stopped: return Refusal(answer: nil)
        }
    }
}
