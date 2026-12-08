import AgentKit
import Foundation
import os
import Synchronization
import Testing
@testable import PeelAgent
@testable import PeelCore
@testable import PeelTestSupport

/// Linked Stadeum servers as peers on Peel's local strut, proposals, and local own apps.
struct PeersTests {
    private func path(_ request: String) -> String {
        String(request.split(separator: " ").dropFirst().first ?? "")
    }

    private func body(_ request: String) -> String {
        String(request[(request.range(of: "\r\n\r\n")?.upperBound ?? request.endIndex)...])
    }

    /// cannot be read, is no longer pending, or holds more than the card
    /// shows, is refused with no card. Another step's proposal gets its
    /// record's card: the Mac keeps the record and asks with the card's
    /// title, never the bridge's words; one strut has not got is refused at
    /// once, without the patience a strut that does not answer gets.
    @Test func aProposalsCardComesFromStrutsRecordOrIsRefused() async throws {
        let profile = TempProfile()
        let storage = try registeredStorage(profile, contact: keyG, Storage.Commit())
        let rules = ApprovalRules(store: try SQLiteAgentStore.inMemory(device: "mac"))
        let cards = DeviceActionsTests.Cards()
        let kept = OSAllocatedUnfairLock(initialState: [(String, ProposalRecord)]())
        let reads = OSAllocatedUnfairLock(initialState: 0)
        @Sendable func record(_ id: String, step: String, status: ProposalRecord.Status = .pending, card: ProposalCard? = nil) -> ProposalRecord {
            ProposalRecord(id: id, step: step, title: "Title of \(id)", card: card, status: status, by: .init(workflow: "orchestrator", runId: "r1"),
                           input: .object(["peer": .string("acme"), "workflow": .string(step == "triage-call" ? "triage" : "orchestrator"),
                                           "input": .object(["prompt": .string("Look at bug 12")])]))
        }
        try await withTestEngine(storage, on: Transport(publishing: { _, _ in })) { engine in
            let reader = ProposalReader(read: { id in
                reads.withLock { $0 += 1 }
                switch id {
                case "triage", "more", "call": return .record(record(id, step: ProposalRecord.handOffStep))
                case "decided": return .record(record(id, step: ProposalRecord.handOffStep, status: .applied))
                case "gone": return .gone
                case "down": throw PeelError("Peel's strut is not running.")
                case "install":
                    return .record(record(id, step: "package/install", card: ProposalCard(title: "Install the package acme/linear",
                                                                                         fields: [.init(label: "Needs", value: "LINEAR_KEY")],
                                                                                         accept: "Install", reject: "Don't install")))
                default: return .record(record(id, step: "graph/create-node"))
                }
            }, peer: { record in
                switch record.id {
                case "triage": return PeerRequest(peer: "acme", name: "Acme", workflow: "triage", prompt: "Look at bug 12")
                case "more": return PeerRequest(peer: "acme", name: "Acme", workflow: "orchestrator", prompt: "Hi", more: true)
                case "call": return PeerRequest(peer: "acme", name: "Acme", workflow: "orchestrator", prompt: "Look at bug 12")
                default: throw PeelError("strut's proposal names no workspace.")
                }
            }, keep: { request, record in kept.withLock { $0.append((request.id, record)) } }, patience: 0)
            let actions = DeviceActions(engine: engine, rules: rules, proposals: reader) { _, approval in await cards.ask(approval) }
            func approve(_ id: String) async -> DeviceAnswer? {
                await actions.answer(DeviceRequest(agent: "02a", id: id, kind: "approve",
                                                   args: .object(["intent": .object(["action": .string("Run strut/run-workflow")])]),
                                                   deadline: Date().addingTimeInterval(3600)))
            }
            cards.reply = .some(.deny)
            #expect(await approve("proposal:triage")?.status == .denied)
            let card = try #require(cards.asked.first)
            #expect(card.action == "Send this to Acme?" && card.content == "Look at bug 12" && !card.mayBeAlwaysAllowed)
            #expect(card.details.last == "Runs its workflow \u{201C}triage\u{201D}")
            #expect(try rules.all().isEmpty)
            // Unreadable, gone, decided already, or more than it can show: refused, no card.
            for id in ["proposal:down", "proposal:gone", "proposal:decided", "proposal:more"] {
                #expect(await approve(id)?.status == .failed, "\(id)")
            }
            #expect(cards.asked.count == 1)
            // The record is kept whenever one was read, decided or not.
            #expect(kept.withLock { $0.map(\.0) } == ["proposal:triage", "proposal:decided", "proposal:more"])
            // Another step's proposal: the record's card, by its title, with no "Always allow".
            cards.reply = .some(.allowOnce)
            #expect(await approve("proposal:install")?.status == .done)
            #expect(cards.asked.last?.action == "Install the package acme/linear" && cards.asked.last?.target == nil)
            #expect(await approve("proposal:node")?.status == .done)
            #expect(cards.asked.last?.action == "Title of node")
            #expect(kept.withLock { $0.last?.1.step } == "graph/create-node")
            // A request that is no proposal: the bridge's words, as before.
            #expect(await approve("1792159542479/turn/003-peel_device")?.status == .done)
            #expect(cards.asked.last?.action == "Run strut/run-workflow")
        }
    }

    /// A hand-off is carded only as what Peel put on strut
    /// (docs/box-agent-peer.md): a linked server's where strut's record for
    /// its id points at that server, a workspace's where it points at that
    /// workspace; anything else (a record left after a Forget or a failed
    /// sync, one pointing elsewhere) is refused, never carded as anyone's.
    @Test func aHandOffIsAServersOnlyWhereStrutsRecordPointsAtIt() async throws {
        let strut = try await HTTPStub { _, request in
            if path(request).hasPrefix("/proposals/") {
                let peer = path(request).hasSuffix("/p-acme") ? "acme" : "peel"
                return (200, #"{"id":"\#(path(request).split(separator: "/").last!)","status":"pending","step":"strut/run-workflow","input":{"peer":"\#(peer)","workflow":"orchestrator","input":{"prompt":"Hi","session":"alice/peel/agent-1/dm"}}}"#)
            }
            return (200, #"{"peers":[{"id":"acme","label":"Acme","baseUrl":"https://acme.sphinx.chat/lab"},{"id":"peel","label":"peel","baseUrl":"https://peel.stakwork.ai/"}]}"#)
        }
        defer { strut.stop() }
        let client = AutomationsClient(server: try #require(MemoryServer(base: URL(string: "http://127.0.0.1:\(strut.port)")!, key: "k")))
        func link(_ url: String) -> BoxLink {
            BoxLink(url: URL(string: url)!, actor: "alice", name: "Evan", token: "strut-person.t", exp: .distantFuture, linkedAt: Date(), renewedAt: Date())
        }
        guard case .record(let toPeel) = try await client.readProposal("p-peel"), case .record(let toAcme) = try await client.readProposal("p-acme") else {
            Issue.record("not read")
            return
        }
        let peel = link("https://peel.stakwork.ai")
        #expect(try await client.peerRequest(from: toPeel, servers: [peel]).server == peel)
        // A server's id whose record points elsewhere, or one left after a Forget or a failed sync: never carded as anyone's.
        await #expect(throws: PeelError.self) { try await client.peerRequest(from: toAcme, servers: [peel]) }
        await #expect(throws: PeelError.self) { try await client.peerRequest(from: toPeel, servers: [link("https://peel.example.com")]) }
        await #expect(throws: PeelError.self) { try await client.peerRequest(from: toPeel, servers: []) }
    }

    /// A hand-off to a linked Stadeum server (docs/box-agent-peer.md) is
    /// worded for it, and its "Always allow" is that member's at that
    /// address, never a workspace's id. A call to its Jamie naming a thread
    /// not the member's own, or none, is refused with no card, and so is a
    /// call to another of its workflows naming another person's.
    @Test func aServersCardNamesItAndOnlyTheMembersOwnThreadGoes() async throws {
        let profile = TempProfile()
        let storage = try registeredStorage(profile, contact: keyG, Storage.Commit())
        let rules = ApprovalRules(store: try SQLiteAgentStore.inMemory(device: "mac"))
        let cards = DeviceActionsTests.Cards()
        let peel = BoxLink(url: URL(string: "https://peel.stakwork.ai")!, actor: "alice", name: "Evan", token: "strut-person.t",
                           exp: .distantFuture, linkedAt: Date(), renewedAt: Date())
        let sessions: [String: String] = ["own": "alice/peel/agent-1/dm", "other": "peel/agent-1/dm", "another": "tom-1/peel/agent-1/dm",
                                          "triage": "tom-1/x", "triage-own": "alice/x", "relinked": "alice/peel/agent-1/dm"]
        let bob = BoxLink(url: peel.url, actor: "bob", name: "Bob", token: "strut-person.b", exp: .distantFuture, linkedAt: Date(), renewedAt: Date())
        let reads = OSAllocatedUnfairLock(initialState: [String: Int]())
        try await withTestEngine(storage, on: Transport(publishing: { _, _ in })) { engine in
            let reader = ProposalReader(read: { id in
                .record(ProposalRecord(id: id, step: ProposalRecord.handOffStep, title: "T", status: .pending, by: .init(workflow: "orchestrator", runId: "r1")))
            }, peer: { record in
                // "relinked": linked again as bob while its card waited.
                let read = reads.withLock { $0[record.id, default: 0] += 1; return $0[record.id]! }
                return PeerRequest(peer: "peel", name: "peel", workflow: record.id.hasPrefix("triage") ? "triage" : "orchestrator",
                                   prompt: "What's open on the canvas?", session: sessions[record.id],
                                   server: record.id == "relinked" && read > 1 ? bob : peel)
            }, keep: { _, _ in }, patience: 0)
            let actions = DeviceActions(engine: engine, rules: rules, proposals: reader) { _, approval in await cards.ask(approval) }
            func approve(_ id: String) async -> DeviceAnswer? {
                await actions.answer(DeviceRequest(agent: "02a", id: "proposal:\(id)", kind: "approve",
                                                   args: .object(["intent": .object(["action": .string("Run strut/run-workflow")])]),
                                                   deadline: Date().addingTimeInterval(3600)))
            }
            for id in ["other", "another", "none", "triage"] {
                let refused = await approve(id)
                #expect(refused?.status == .failed && refused?.error?.contains("alice/<conversation>") == true, "\(id): \(String(describing: refused))")
            }
            #expect(cards.asked.isEmpty)

            cards.reply = .some(.alwaysAllow)
            #expect(await approve("own")?.status == .done)
            let card = try #require(cards.asked.first)
            #expect(card.action == "Send this to peel?" && card.content == "What's open on the canvas?")
            #expect(card.details == ["To Jamie on peel.stakwork.ai, as Evan"])
            let target = try #require(card.target)
            #expect(target.id == "box:https://peel.stakwork.ai#alice" && card.alwaysLabel == "Always allow for peel")
            #expect(DeviceActions.isServerRule(target) && DeviceActions.peer(ofRule: target) == nil)
            #expect(try rules.all().map { "\($0.tool) \($0.target?.id ?? "-")" } == ["strut/run-workflow box:https://peel.stakwork.ai#alice"])
            // Always: the next one goes with no card; another workflow there still asks, with no Always.
            #expect(await approve("own")?.status == .done && cards.asked.count == 1)
            cards.reply = .some(.allowOnce)
            #expect(await approve("triage-own")?.status == .done)
            #expect(cards.asked.last?.details == ["To Jamie on peel.stakwork.ai, as Evan", "Runs its workflow \u{201C}triage\u{201D}"])
            #expect(cards.asked.last?.mayBeAlwaysAllowed == false)
            // Allowed once, but the server was linked again as someone else meanwhile: not sent.
            let changed = await approve("relinked")
            #expect(changed?.status == .failed && changed?.error?.contains("changed while this waited") == true, "\(String(describing: changed))")
        }
    }

    /// A call a workflow run on Peel's own strut waits on (strut#1054: a
    /// scheduled `morning-inbox` asking a linked server's `jamie-open-loops`),
    /// which the bridge never brings: its card names the workflow that asks,
    /// the server or workspace and the workflow there, and shows the input.
    /// "Always allow" is for that exact pair, whatever the input, and a later
    /// call of the pair is accepted on strut with no card; another workflow
    /// asking, or another workflow there, asks again. Each answer is decided
    /// on strut as the bridge decides one: allowed accepts, denied rejects,
    /// one the card could not show (another member's thread, a version there)
    /// rejects with why, with no card.
    @Test func aCallAWorkflowRunWaitsOnIsCardedAndAlwaysAllowedForThatPair() async throws {
        let profile = TempProfile()
        let storage = try registeredStorage(profile, contact: keyG, Storage.Commit())
        let rules = ApprovalRules(store: try SQLiteAgentStore.inMemory(device: "mac"))
        let cards = DeviceActionsTests.Cards()
        let peel = BoxLink(url: URL(string: "https://peel.stakwork.ai")!, actor: "alice", name: "Evan", token: "strut-person.t",
                           exp: .distantFuture, linkedAt: Date(), renewedAt: Date())
        let decided = OSAllocatedUnfairLock(initialState: [String]())
        // By id: the workflow that asks, the workflow there, its input, and whether it goes to the server.
        let calls: [String: (caller: String, workflow: String, input: AgentKit.JSONValue, server: Bool)] = [
            "first": ("morning-inbox", "jamie-open-loops", ["since": "yesterday"], true),
            "again": ("morning-inbox", "jamie-open-loops", ["since": "today"], true),
            "evening": ("evening-digest", "jamie-open-loops", ["since": "today"], true),
            "triage": ("morning-inbox", "triage", ["prompt": "Look at bug 12"], true),
            "others": ("morning-inbox", "orchestrator", ["prompt": "Hi", "session": "tom-1/x"], true),
            "version": ("morning-inbox", "jamie-open-loops", [:], true),
            "acme": ("morning-inbox", "triage", ["prompt": "Look at bug 12"], false),
            "unsynced": ("morning-inbox", "jamie-open-loops", [:], true),
        ]
        try await withTestEngine(storage, on: Transport(publishing: { _, _ in })) { engine in
            let reader = ProposalReader(read: { id in
                .record(ProposalRecord(id: id, step: ProposalRecord.handOffStep, title: "T", status: .pending,
                                       by: .init(workflow: calls[id]!.caller, runId: "r-\(id)")))
            }, peer: { record in
                // As Peel opens, before its servers are synced.
                if record.id == "unsynced" { throw PeelError("strut's record for peel is not the Stadeum server Peel linked.") }
                let call = calls[record.id]!
                let input = call.input.object ?? [:]
                return PeerRequest(peer: call.server ? "peel" : "acme", name: call.server ? "peel" : "Acme", workflow: call.workflow,
                                   prompt: input["prompt"]?.string, more: Set(input.keys).subtracting(["prompt", "session"]).count > 0,
                                   session: input["session"]?.string, server: call.server ? peel : nil, input: call.input,
                                   callMore: record.id == "version")
            }, keep: { _, _ in }, patience: 0, decide: { id, accept, reason in
                decided.withLock { $0.append("\(id) \(accept ? "accept" : "reject")\(reason.map { ": \($0)" } ?? "")") }
            })
            let actions = DeviceActions(engine: engine, rules: rules, proposals: reader) { _, approval in await cards.ask(approval) }
            func answer(_ id: String) async { await actions.answerWaitingCall(id, agent: "02a", with: reader) }

            cards.reply = .some(.alwaysAllow)
            await answer("first")
            let card = try #require(cards.asked.first)
            #expect(card.action == "Run \u{201C}jamie-open-loops\u{201D} on peel?" && card.content == #"{"since":"yesterday"}"#)
            #expect(card.details == ["Asked by your workflow \u{201C}morning-inbox\u{201D}", "On peel.stakwork.ai, as Evan"])
            #expect(card.alwaysLabel == "Always allow for morning-inbox \u{2192} jamie-open-loops on peel")
            #expect(try rules.all().count == 1)
            let rule = try #require(try rules.all().first)
            #expect(rule.tool == DeviceActions.workflowCallTool)
            #expect(rule.target?.id == DeviceActions.workflowRuleTarget(caller: "morning-inbox", peer: DeviceActions.serverRuleTarget(peel),
                                                                        workflow: "jamie-open-loops"))
            // The server's rules go with its link (`AppModel.revokeServerRules`), never a workspace's.
            #expect(DeviceActions.peer(of: rule) == "box:https://peel.stakwork.ai#alice" && DeviceActions.isServer(DeviceActions.peer(of: rule)!))

            // The same pair with other input: accepted, no card.
            await answer("again")
            #expect(cards.asked.count == 1)
            // Another workflow asking, or another workflow there: asked, never Always'd by the rule.
            cards.reply = .some(.deny)
            await answer("evening")
            #expect(cards.asked.count == 2 && cards.asked.last?.details.first == "Asked by your workflow \u{201C}evening-digest\u{201D}")
            cards.reply = .some(.allowOnce)
            await answer("triage")
            #expect(cards.asked.count == 3 && cards.asked.last?.content == "Look at bug 12" && cards.asked.last?.mayBeAlwaysAllowed == true)
            // Another member's thread there, or a version there: refused with why, no card.
            await answer("others")
            await answer("version")
            #expect(cards.asked.count == 3)
            // A workspace's: named by its id, its rule a workspace's.
            cards.reply = .some(.alwaysAllow)
            await answer("acme")
            #expect(cards.asked.last?.details == ["Asked by your workflow \u{201C}morning-inbox\u{201D}", "In Acme's workspace (@acme), as you"])
            #expect(try rules.all().compactMap { DeviceActions.peer(of: $0) }.last == "acme")
            // Not read: strut is told nothing, so the next look asks again.
            await answer("unsynced")

            let said = decided.withLock { $0 }
            #expect(Array(said.prefix(4)) == ["first accept", "again accept", "evening reject", "triage accept"], "\(said)")
            #expect(said[4].hasPrefix("others reject: ") && said[4].contains("alice/<conversation>"), "\(said[4])")
            #expect(said[5].hasPrefix("version reject: ") && said[5].contains("holds more than its card can show"), "\(said[5])")
            #expect(said[6] == "acme accept" && said.count == 7)
        }
    }

    /// The look for calls a workflow run waits on: every one listed is
    /// asked once while it is, a rule accepting it with no card; nothing is
    /// asked while the agent has no DM to show a card in; a card whose call
    /// is over elsewhere (its run cancelled) comes down with nothing told.
    @Test func waitingCallsAreLookedForUntilStopped() async throws {
        let profile = TempProfile()
        let storage = try registeredStorage(profile, contact: keyG, Storage.Commit())
        let rules = ApprovalRules(store: try SQLiteAgentStore.inMemory(device: "mac"))
        let cards = DeviceActionsTests.Cards()
        let pending = OSAllocatedUnfairLock(initialState: ["p1"])
        let decided = OSAllocatedUnfairLock(initialState: [String]())
        let dm = OSAllocatedUnfairLock<String?>(initialState: nil)
        try await withTestEngine(storage, on: Transport(publishing: { _, _ in })) { engine in
            let reader = ProposalReader(read: { id in
                .record(ProposalRecord(id: id, step: ProposalRecord.handOffStep, title: "T", status: .pending,
                                       by: .init(workflow: id == "p4" ? "evening-digest" : "morning-inbox", runId: "r1")))
            }, peer: { _ in
                PeerRequest(peer: "acme", name: "Acme", workflow: "triage", prompt: "Hi", input: ["prompt": "Hi"])
            }, keep: { _, _ in }, patience: 0, waiting: { pending.withLock { $0 } }, decide: { id, accept, _ in
                decided.withLock { $0.append(id) }
                pending.withLock { $0.removeAll { $0 == id } }
                #expect(accept)
            })
            let actions = DeviceActions(engine: engine, rules: rules, proposals: reader) { _, approval in await cards.ask(approval) }
            let looking = Task { await actions.answerWaitingCalls(agent: { dm.withLock { $0 } }, every: .milliseconds(20)) }
            defer { looking.cancel() }
            try await Task.sleep(for: .milliseconds(150))
            #expect(cards.asked.isEmpty && decided.withLock { $0 }.isEmpty, "no DM yet: nothing asked")
            dm.withLock { $0 = "02a" }
            for _ in 0..<100 where decided.withLock({ $0 }).isEmpty { try await Task.sleep(for: .milliseconds(20)) }
            #expect(decided.withLock { $0 } == ["p1"] && cards.asked.count == 1)
            // Allowed always for that pair: the next call is accepted with no card.
            cards.reply = .some(.alwaysAllow)
            pending.withLock { $0 = ["p2"] }
            for _ in 0..<100 where decided.withLock({ $0 }).count < 2 { try await Task.sleep(for: .milliseconds(20)) }
            pending.withLock { $0 = ["p3"] }
            for _ in 0..<100 where decided.withLock({ $0 }).count < 3 { try await Task.sleep(for: .milliseconds(20)) }
            #expect(decided.withLock { $0 } == ["p1", "p2", "p3"] && cards.asked.count == 2)
            // Another pair, its card left up (`Cards` waits a minute), then over elsewhere: down, and strut told nothing.
            cards.reply = nil
            pending.withLock { $0 = ["p4"] }
            for _ in 0..<100 where cards.asked.count < 3 { try await Task.sleep(for: .milliseconds(20)) }
            pending.withLock { $0 = [] }
            try await Task.sleep(for: .milliseconds(200))
            #expect(decided.withLock { $0 } == ["p1", "p2", "p3"])
            // Its card came down, so waiting again it is asked again at once, not in a minute.
            cards.reply = .some(.allowOnce)
            pending.withLock { $0 = ["p4"] }
            for _ in 0..<100 where decided.withLock({ $0 }).count < 4 { try await Task.sleep(for: .milliseconds(20)) }
            #expect(decided.withLock { $0 } == ["p1", "p2", "p3", "p4"] && cards.asked.count == 4, "\(decided.withLock { $0 }) \(cards.asked.map { $0.details.first ?? "" })")
        }
    }

    /// strut's proposals a workflow run waits on: pending calls to a peer
    /// whose run is parked on that very proposal, never a chat's (its run
    /// went on) or another step's; a decision is posted with why when turned
    /// down, and one decided already is left as it is.
    @Test func strutListsTheCallsARunWaitsOnAndTakesADecision() async throws {
        let posted = OSAllocatedUnfairLock(initialState: [String]())
        let strut = try await HTTPStub { _, request in
            switch path(request) {
            case "/proposals?status=pending&limit=1000":
                return (200, #"""
                    {"proposals":[{"id":"waits","step":"strut/run-workflow","status":"pending","by":{"workflow":"morning-inbox","runId":"r1"}},
                                  {"id":"chat","step":"strut/run-workflow","status":"pending","by":{"workflow":"orchestrator","runId":"r2","session":"alice/dm"}},
                                  {"id":"other","step":"package/install","status":"pending","by":{"workflow":"morning-inbox","runId":"r1"}},
                                  {"id":"elsewhere","step":"strut/run-workflow","status":"pending","by":{"workflow":"morning-inbox","runId":"r3"}}]}
                    """#)
            case "/workflows/morning-inbox/runs/r1": return (200, #"{"status":"waiting","waitingOn":["proposal:waits","proposal:other"]}"#)
            case "/workflows/orchestrator/runs/r2": return (200, #"{"status":"running"}"#)
            case "/workflows/morning-inbox/runs/r3": return (200, #"{"status":"waiting","waitingOn":["task:t1"]}"#)
            case "/proposals/waits/decide", "/proposals/done/decide":
                let body = String(request[(request.range(of: "\r\n\r\n")?.upperBound ?? request.endIndex)...])
                posted.withLock { $0.append(body) }
                return path(request).contains("done") ? (409, #"{"error":"decided"}"#) : (200, #"{"id":"waits","status":"rejected"}"#)
            default: return (404, "{}")
            }
        }
        defer { strut.stop() }
        let client = AutomationsClient(server: try #require(MemoryServer(base: URL(string: "http://127.0.0.1:\(strut.port)")!, key: "k")))
        #expect(try await client.waitingCalls() == ["waits"])
        try await client.decideProposal("waits", accept: false, reason: "Not sent: holds more")
        try await client.decideProposal("done", accept: true)
        let bodies = posted.withLock { $0 }
        #expect(bodies.count == 2 && bodies[0].contains(#""action":"reject""#) && bodies[0].contains(#""reason":"Not sent: holds more""#))
        #expect(bodies[1].contains(#""action":"accept""#) && !bodies[1].contains("reason"))
    }

    /// A linked Stadeum server's Jamie asked from Peel's own strut, the
    /// server a peer under its short name (docs/box-agent-peer.md), on two
    /// staged struts, the second standing in for the server with a person
    /// token it minted for its member: the call is only a proposal until
    /// the Mac's card, which names the server and who the person is there;
    /// once decided, the server's assistant answers as the member, in the
    /// member's own thread there, never one under strut's `peer/`.
    @Test(.enabled(if: FileManager.default.fileExists(atPath: BundledStrut.staged.appending(path: "build/steps/lib/automation/create.js").path)))
    @MainActor
    func aServersJamieIsAskedAsTheMemberInTheirOwnThread() async throws {
        func call(_ method: String, _ path: String, _ body: AgentKit.JSONValue? = nil, on server: MemoryServer) async throws -> AgentKit.JSONValue {
            try await AutomationsClient(server: server).call(method, path, body, what: path)
        }
        let thread = "alice/peel/agent-1/dm"
        let peerID = OSAllocatedUnfairLock(initialState: "")
        let model = try await HTTPStub(contentType: "text/event-stream") { _, request in
            let body = String(request[(request.range(of: "\r\n\r\n")?.upperBound ?? request.endIndex)...])
            guard body.contains("Ask my server what is open") else {
                // The server's own Jamie.
                return ModelStub.toolUse("final_answer", ["text": "The canvas has 3 open cards.", "artifacts": []])
            }
            guard body.contains(#""type":"tool_result""#) else {
                return ModelStub.toolUse("strut_run_workflow", ["peer": peerID.withLock { $0 }, "workflow": "orchestrator",
                                                                "input": ["prompt": "What's open on the canvas?", "session": thread]])
            }
            return ModelStub.toolUse("final_answer", ["text": "Asked your server; waiting for your yes.", "artifacts": []])
        }
        let root = FileManager.default.temporaryDirectory.appending(path: "peel-server-peer-\(UUID().uuidString)")
        setenv("ANTHROPIC_BASE_URL", "http://127.0.0.1:\(model.port)", 1)
        let mine = try #require(BundledStrut(folder: BundledStrut.staged, data: root.appending(path: "mine"),
                                             secretKey: FileItem(file: root.appending(path: "mine-key"))))
        let box = try #require(BundledStrut(folder: BundledStrut.staged, data: root.appending(path: "box"),
                                            secretKey: FileItem(file: root.appending(path: "box-key"))))
        defer {
            mine.stop(quietly: true)
            box.stop(quietly: true)
            model.stop()
            unsetenv("ANTHROPIC_BASE_URL")
            try? FileManager.default.removeItem(at: root)
        }
        let (local, server) = (try await mine.start(), try await box.start())
        let credential = AgentCredential(provider: .anthropic, model: "claude-sonnet-4-5", apiKey: "stand-in")
        for strut in [local, server] { try await AutomationsClient(server: strut).setModel(credential) }
        let token = try #require(try await call("POST", "peers/tokens", ["actor": "alice"], on: server)["token"]?.string)
        let link = BoxLink(url: server.base, actor: "alice", name: "Evan", token: token, exp: .distantFuture, linkedAt: Date(), renewedAt: Date())
        peerID.withLock { $0 = link.peerID }
        let client = AutomationsClient(server: local)
        try await client.syncPeers([link.strutRecord])
        let listed = try #require(try await call("GET", "peers", on: local)["peers"]?.array?.first)
        #expect(listed["id"]?.string == link.peerID && listed["label"]?.string == link.title)
        #expect(listed["description"]?.string?.contains("The user is alice there: its session is alice/<conversation>.") == true)

        let run = try await call("POST", "workflows/orchestrator/run", ["input": ["prompt": "Ask my server what is open"]], on: local)
        let runId = try #require(run["runId"]?.string)
        var proposal: String?
        for _ in 0..<600 where proposal == nil {
            proposal = try await call("GET", "proposals?status=pending&runId=\(runId)", on: local)["proposals"]?.array?.first?["id"]?.string
            if proposal == nil { try await Task.sleep(for: .milliseconds(100)) }
        }
        let id = try #require(proposal, "the call to the server did not wait as a proposal")
        #expect(try await call("GET", "workflows/orchestrator/runs", on: server).array?.isEmpty == true, "nothing reaches the server before the card")

        // The Mac's card, the call read with the linked servers as the Mac reads it.
        let (answer, asked) = try await Self.serverCard(id, on: client, server: link, thread: thread)
        #expect(answer?.status == .done)
        let card = try #require(asked.first)
        #expect(card.action == "Send this to \(link.title)?" && card.details == ["To Jamie on \(link.host), as Evan"])

        // Allowed: strut runs the call, as the bridge's decide does, and the server's assistant answers as alice.
        _ = try await call("POST", "proposals/\(id)/decide", ["action": "accept"], on: local)
        var applied: AgentKit.JSONValue?
        for _ in 0..<600 {
            let record = try await call("GET", "proposals/\(id)", on: local)
            if ["applied", "failed"].contains(record["status"]?.string ?? "") { applied = record; break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let done = try #require(applied, "the decided call never ended")
        #expect(done["status"] == "applied" && done["result"]?["output"]?["output"]?["text"] == "The canvas has 3 open cards.", "\(done)")
        let own = try await call("GET", "sessions?id=\(thread)", on: server)
        #expect(own["turnLog"]?.array?.first?["actor"]?.string == "alice", "\(own)")
        await #expect(throws: (any Error).self) { try await call("GET", "sessions?id=peer/\(thread)", on: server) }
    }

    /// Proposal `id` on the Mac's card, its call read with `link` among the
    /// servers (as the Mac reads one) and checked to name `thread` and that
    /// server, answered Allow once: the answer and the cards shown.
    private static func serverCard(_ id: String, on client: AutomationsClient, server link: BoxLink,
                                   thread: String) async throws -> (DeviceAnswer?, [ToolIntent]) {
        let profile = TempProfile()
        let storage = try registeredStorage(profile, contact: keyG, Storage.Commit())
        let rules = ApprovalRules(store: try SQLiteAgentStore.inMemory(device: "mac"))
        let cards = DeviceActionsTests.Cards()
        cards.reply = .some(.allowOnce)
        let answer = OSAllocatedUnfairLock<DeviceAnswer?>(initialState: nil)
        try await withTestEngine(storage, on: Transport(publishing: { _, _ in })) { engine in
            let reader = ProposalReader(read: { try await client.readProposal($0) }, peer: { record in
                let asked = try await client.peerRequest(from: record, servers: [link])
                #expect(asked.session == thread && asked.server == link)
                return asked
            }, keep: { _, _ in })
            let actions = DeviceActions(engine: engine, rules: rules, proposals: reader) { _, approval in await cards.ask(approval) }
            let answered = await actions.answer(DeviceRequest(agent: "02a", id: "proposal:\(id)", kind: "approve",
                                                              args: .object(["intent": .object(["action": .string("Run strut/run-workflow")])]),
                                                              deadline: Date().addingTimeInterval(3600)))
            answer.withLock { $0 = answered }
        }
        return (answer.withLock { $0 }, cards.asked)
    }

    /// A scheduled workflow on Peel's own strut calling a linked server's
    /// workflow (strut#1054), on two staged struts, the second standing in
    /// for the server: the run waits on its proposal with nothing sent; the
    /// Mac finds it as strut records it, its card names the calling
    /// workflow and the server's, and its yes runs the call there as the
    /// member and wakes the run. Allowed always, the next run's call goes
    /// with no card. Only with a staged strut that asks (strut#1054 on).
    @Test(.enabled(if: (try? String(contentsOf: BundledStrut.staged.appending(path: "build/proposals.js"), encoding: .utf8))?
        .contains("PROPOSAL_PARK_PREFIX") == true))
    @MainActor
    func aScheduledRunsCallToAServerWaitsForItsCardThenGoesByTheRule() async throws {
        func call(_ method: String, _ path: String, _ body: AgentKit.JSONValue? = nil, on server: MemoryServer) async throws -> AgentKit.JSONValue {
            try await AutomationsClient(server: server).call(method, path, body, what: path)
        }
        let root = FileManager.default.temporaryDirectory.appending(path: "peel-workflow-call-\(UUID().uuidString)")
        let mine = try #require(BundledStrut(folder: BundledStrut.staged, data: root.appending(path: "mine"),
                                             secretKey: FileItem(file: root.appending(path: "mine-key"))))
        let box = try #require(BundledStrut(folder: BundledStrut.staged, data: root.appending(path: "box"),
                                            secretKey: FileItem(file: root.appending(path: "box-key"))))
        defer {
            mine.stop(quietly: true)
            box.stop(quietly: true)
            try? FileManager.default.removeItem(at: root)
        }
        let (local, server) = (try await mine.start(), try await box.start())
        let token = try #require(try await call("POST", "peers/tokens", ["actor": "alice"], on: server)["token"]?.string)
        let link = BoxLink(url: server.base, actor: "alice", name: "Evan", token: token, exp: .distantFuture, linkedAt: Date(), renewedAt: Date())
        let client = AutomationsClient(server: local)
        try await client.syncPeers([link.strutRecord])
        try await AutomationsClient(server: server).publish("jamie-open-loops", yaml: """
            peer: true
            steps:
              - id: open
                type: log
                config:
                  message: "open since {{ input.since }}"
            """, description: "Open loops")
        try await client.publish("morning-inbox", yaml: """
            steps:
              - id: ask
                type: strut/run-workflow
                config:
                  peer: "\(link.peerID)"
                  workflow: jamie-open-loops
                  input:
                    since: "{{ input.since }}"
            """, description: "Morning inbox")

        /// A run of morning-inbox, waiting on its call as the Mac finds it.
        func waitingRun(_ since: String) async throws -> (run: String, proposal: String) {
            let started = try await call("POST", "workflows/morning-inbox/run", ["input": ["since": .string(since)]], on: local)
            guard let run = started["runId"]?.string else { throw PeelError("strut started no run: \(started)") }
            for _ in 0..<300 {
                let waiting = try await client.waitingCalls()
                if let id = waiting.first { return (run, id) }
                try await Task.sleep(for: .milliseconds(100))
            }
            Issue.record("the call never waited as a proposal")
            throw CancellationError()
        }
        func ended(_ run: String) async throws -> AgentKit.JSONValue {
            for _ in 0..<300 {
                let summary = try await call("GET", "workflows/morning-inbox/runs/\(run)", on: local)
                if ["success", "error", "cancelled"].contains(summary["status"]?.string ?? "") { return summary }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw PeelError("the run never ended")
        }

        let rules = ApprovalRules(store: try SQLiteAgentStore.inMemory(device: "mac"))
        let cards = DeviceActionsTests.Cards()
        cards.reply = .some(.alwaysAllow)

        let first = try await waitingRun("yesterday")
        #expect(try await call("GET", "workflows/jamie-open-loops/runs", on: server).array?.isEmpty == true, "nothing reaches the server before the card")
        try await Self.answerCall(first.proposal, on: client, server: link, rules: rules, cards: cards)
        let card = try #require(cards.asked.first)
        #expect(card.action == "Run \u{201C}jamie-open-loops\u{201D} on \(link.title)?" && card.content == #"{"since":"yesterday"}"#)
        #expect(card.details == ["Asked by your workflow \u{201C}morning-inbox\u{201D}", "On \(link.host), as Evan"])
        let done = try await ended(first.run)
        #expect(done["status"]?.string == "success", "\(done)")
        #expect(try await call("GET", "workflows/jamie-open-loops/runs", on: server).array?.count == 1)

        // Allowed always: the next run's call goes with no card.
        let second = try await waitingRun("today")
        try await Self.answerCall(second.proposal, on: client, server: link, rules: rules, cards: cards)
        #expect(cards.asked.count == 1)
        #expect(try await ended(second.run)["status"]?.string == "success")
        #expect(try await client.waitingCalls().isEmpty)
    }

    /// A call a workflow run waits on, answered as the Mac answers one
    /// (`DeviceActions.answerWaitingCall`), its call read with `link` among
    /// the servers and decided on `client`'s strut, under `rules`.
    private static func answerCall(_ id: String, on client: AutomationsClient, server link: BoxLink, rules: ApprovalRules,
                                   cards: DeviceActionsTests.Cards) async throws {
        let profile = TempProfile()
        let storage = try registeredStorage(profile, contact: keyG, Storage.Commit())
        try await withTestEngine(storage, on: Transport(publishing: { _, _ in })) { engine in
            let reader = ProposalReader(read: { try await client.readProposal($0) },
                                        peer: { try await client.peerRequest(from: $0, servers: [link]) },
                                        keep: { _, _ in },
                                        decide: { id, accept, reason in try await client.decideProposal(id, accept: accept, reason: reason) })
            let actions = DeviceActions(engine: engine, rules: rules, proposals: reader) { _, approval in await cards.ask(approval) }
            await actions.answerWaitingCall(id, agent: "02a", with: reader)
        }
    }

    /// A read strut does not answer is tried again for the reader's
    /// patience, never past the request's time, and a strut that has no such
    /// proposal is not asked twice.
    @Test func aReadStrutDoesNotAnswerIsTriedAgainBrieflyAndAGoneOneOnce() async throws {
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let flaky = ProposalReader(read: { id in
            let n = reads.withLock { $0 += 1; return $0 }
            if id == "gone" { return .gone }
            if id == "other" { throw ProposalRefused("strut answered for another proposal.") }
            guard n >= 2 else { throw PeelError("Peel's strut is not running.") }
            return .record(ProposalRecord(id: id, step: "x/y", title: "T", status: .pending, by: .init(workflow: "w", runId: "r")))
        }, peer: { _ in throw PeelError("not a hand-off") }, keep: { _, _ in }, patience: 10)
        let record = try await DeviceActions.readProposal("p1", with: flaky, before: Date().addingTimeInterval(3600))
        #expect(record.id == "p1" && reads.withLock { $0 } == 2)
        // strut answered: gone, or about another record. Once.
        for id in ["gone", "other"] {
            reads.withLock { $0 = 0 }
            await #expect(throws: ProposalRefused.self) { try await DeviceActions.readProposal(id, with: flaky, before: Date().addingTimeInterval(3600)) }
            #expect(reads.withLock { $0 } == 1, "\(id)")
        }
        // The request's time is up first: no second try.
        reads.withLock { $0 = 0 }
        await #expect(throws: PeelError.self) { try await DeviceActions.readProposal("p2", with: flaky, before: Date().addingTimeInterval(1)) }
        #expect(reads.withLock { $0 } == 1)
    }

    /// The card shows the message only, so a call that also carries a
    /// version, params or a job there, or input beyond the message and its
    /// thread, is marked as holding more (and refused by `DeviceActions`).
    @Test(arguments: [
        (#"{"peer":"acme","workflow":"orchestrator","input":{"prompt":"Hi","session":"tom-cm1/peel/agent-1/dm"},"room":true,"wait":true}"#, false),
        (#"{"peer":"acme","workflow":"orchestrator","input":{"prompt":"Hi"},"version":"v1"}"#, true),
        (#"{"peer":"acme","workflow":"orchestrator","input":{"prompt":"Hi"},"params":{"system":"x"}}"#, true),
        (#"{"peer":"acme","workflow":"orchestrator","input":{"prompt":"Hi"},"job":"j-1"}"#, true),
        (#"{"peer":"acme","workflow":"orchestrator","input":{"prompt":"Hi","files":["/etc"]}}"#, true),
        (#"{"peer":"acme","workflow":"orchestrator","input":{"prompt":"Hi","session":{"id":"x"}}}"#, true),
        (#"{"peer":"acme","workflow":7,"input":{"prompt":"Hi"}}"#, true),
    ])
    func aCallHoldingMoreThanItsMessageIsMarked(input: String, more: Bool) async throws {
        let strut = try await HTTPStub { _, request in
            path(request).hasPrefix("/proposals/")
                ? (200, #"{"id":"p1","status":"pending","step":"strut/run-workflow","input":\#(input)}"#)
                : (200, #"{"peers":[{"id":"acme","label":"Acme","baseUrl":"https://acme.example"}]}"#)
        }
        defer { strut.stop() }
        let client = AutomationsClient(server: try #require(MemoryServer(base: URL(string: "http://127.0.0.1:\(strut.port)")!, key: "k")))
        guard case .record(let record) = try await client.readProposal("p1") else {
            Issue.record("not read")
            return
        }
        let acme = BoxLink(url: URL(string: "https://acme.example")!, actor: "tom-cm1", name: "Tom", token: "t",
                           exp: .distantFuture, linkedAt: Date(), renewedAt: Date())
        let asked = try await client.peerRequest(from: record, servers: [acme])
        #expect(asked.name == "Acme" && asked.prompt == "Hi" && asked.more == more)
        // The thread it names: what a server's card checks.
        #expect(asked.session == (input.contains("tom-cm1") ? "tom-cm1/peel/agent-1/dm" : nil) && asked.server == acme)
    }

    /// A workspace's apps come through Peel's own strut's read-through,
    /// with its key: only those pinned as tabs (asked with `pinned=1`), under names strut gives,
    /// with their icon, version, held release and warnings when strut gives
    /// them as text (and a count), none otherwise. One opens as strut's UI showing that page
    /// alone, with the key, the app and `solo` encoded so strut's UI reads
    /// them back exactly; a home server opens none.
    @Test func aWorkspacesPinnedAppsAreListedAndOpenAloneOnPeelsOwnStrut() async throws {
        let strut = try await HTTPStub { _, request in
            guard path(request) == "/peers/acme/apps?pinned=1", request.contains("Authorization: Bearer k+1") else { return (404, "{}") }
            return (200, #"""
                {"apps":[{"name":"hive/board","title":"Board\n","pinned":true,"description":"The team's board",
                          "icon":"flask-conical","activeVersion":"v14","live":"r3","warnings":2},
                         {"name":"scratch","title":"Scratch"},
                         {"name":"x@v2","title":"Pinned to a version","pinned":true},
                         {"name":"plain","title":"","pinned":true,"icon":3,"activeVersion":" \n","live":null,"warnings":-1}]}
                """#)
        }
        defer { strut.stop() }
        let server = try #require(MemoryServer(base: URL(string: "http://127.0.0.1:\(strut.port)")!, key: "k+1"))
        let apps = try await AutomationsClient(server: server).pinnedApps(of: "acme")
        #expect(apps == [WorkspaceApp(peer: "acme", name: "hive/board", title: "Board", about: "The team's board",
                                      icon: "flask-conical", version: "v14", release: "r3", problems: 2),
                         WorkspaceApp(peer: "acme", name: "plain", title: "plain", about: nil)])
        let page = try #require(server.page(of: apps[0]))
        #expect(page.path == "/" && server.serves(page))
        // Encoded as strut's UI decodes it (`URLSearchParams`, where a bare `+` is a space).
        #expect(URLComponents(url: page, resolvingAgainstBaseURL: false)?.percentEncodedQuery
                == "key=k%2B1&actor=owner&app=%40acme%2Fhive%2Fboard&solo=1")
    }

    /// The person's own apps come from Peel's strut itself, every one of
    /// them, pinned or not, with the ones strut seeds as built-in (versions
    /// not theirs to manage), but not the library strut seeds for other
    /// apps to import; one opens by its name alone, with no workspace.
    @Test func yourOwnAppsAreAllListedAndOpenByName() async throws {
        let strut = try await HTTPStub { _, request in
            guard path(request) == "/apps", request.contains("Authorization: Bearer k") else { return (404, "{}") }
            return (200, #"""
                {"apps":[{"name":"meal-planner","title":"Meal planner","publisher":"ai"},{"name":"tools/board","title":"Board","pinned":true},
                         {"name":"strut/views","title":"strut views","publisher":"strut","pinned":true},
                         {"name":"strut/knowledge","title":"Knowledge","description":"The Concept tree","icon":"network",
                          "activeVersion":"v3","publisher":"strut"},
                         {"name":"strut/jamie","title":"Jamie","icon":"message-circle","publisher":"strut"}]}
                """#)
        }
        defer { strut.stop() }
        let server = try #require(MemoryServer(base: URL(string: "http://127.0.0.1:\(strut.port)")!, key: "k"))
        let apps = try await AutomationsClient(server: server).ownApps()
        #expect(apps.map(\.name) == ["meal-planner", "tools/board", "strut/knowledge", "strut/jamie"])
        #expect(apps[0] == WorkspaceApp(peer: nil, name: "meal-planner", title: "Meal planner", about: nil))
        #expect(apps[1] == WorkspaceApp(peer: nil, name: "tools/board", title: "Board", about: nil))
        #expect(apps.map(\.builtIn) == [false, false, true, true] && apps.map(\.hasVersions) == [true, true, false, false])
        #expect(apps[2].title == "Knowledge" && apps[2].about == "The Concept tree" && apps[2].icon == "network" && apps[2].version == "v3")
        let knowledge = try #require(server.page(of: apps[2]))
        #expect(URLComponents(url: knowledge, resolvingAgainstBaseURL: false)?.percentEncodedQuery
                == "key=k&actor=owner&app=strut%2Fknowledge&solo=1")
        let page = try #require(server.page(of: apps[1]))
        #expect(URLComponents(url: page, resolvingAgainstBaseURL: false)?.percentEncodedQuery
                == "key=k&actor=owner&app=tools%2Fboard&solo=1")
        // Another version, previewed: `name@vN`, as strut's UI reads it.
        let preview = try #require(server.page(of: apps[1], version: "v9"))
        #expect(URLComponents(url: preview, resolvingAgainstBaseURL: false)?.percentEncodedQuery
                == "key=k&actor=owner&app=tools%2Fboard%40v9&solo=1")
    }

    /// An app's versions are read, and what is live changed, on Peel's own
    /// strut with its key, the app's `/` escaped so it stays one segment.
    @Test func yourOwnAppsVersionsAreReadAndMadeLiveByName() async throws {
        let strut = try await HTTPStub { _, request in
            guard request.contains("Authorization: Bearer k") else { return (401, "{}") }
            switch (request.split(separator: " ").first.map(String.init), path(request)) {
            case ("GET", "/apps/tools%2Fboard/versions"):
                return (200, #"{"active":"v7","live":"r3","versions":{"v7":{},"v9":{}},"releases":[],"behind":[]}"#)
            case ("PUT", "/apps/tools%2Fboard/active"):
                return (200, #"{"ok":true,"name":"tools/board","active":"v9","live":"r4"}"#)
            default:
                return (404, #"{"error":"no such route"}"#)
            }
        }
        defer { strut.stop() }
        let client = AutomationsClient(server: try #require(MemoryServer(base: URL(string: "http://127.0.0.1:\(strut.port)")!, key: "k")))
        let versions = try await client.versions(of: "tools/board")
        #expect(versions.newestWaiting == "v9")
        try await client.makeLive("tools/board", .version("v9"))
        let sent = try #require(strut.requests.last)
        #expect(sent.hasPrefix("PUT ") && sent.hasSuffix(#"{"version":"v9"}"#))
    }

    /// A deliverable from the agent's DM opens as an app does, strut's UI
    /// showing it alone: a file's path as `artifact`, an escape in it kept
    /// an escape once strut's UI decodes it, an app's as `app`.
    @Test func aDeliverableOpensAloneOnPeelsOwnStrut() throws {
        let server = try #require(MemoryServer(base: URL(string: "http://127.0.0.1:4100")!, key: "k+1"))
        let file = try #require(AgentArtifact.Handle(path: "/peers/acme/jobs/peer%2Fj-1/files/Lisbon%20plan.md"))
        let page = try #require(server.page(showing: file))
        #expect(page.path == "/" && server.serves(page))
        #expect(URLComponents(url: page, resolvingAgainstBaseURL: false)?.percentEncodedQuery
                == "key=k%2B1&actor=owner&artifact=%2Fpeers%2Facme%2Fjobs%2Fpeer%252Fj-1%2Ffiles%2FLisbon%2520plan.md&solo=1")
        let board = try #require(AgentArtifact.Handle(app: "@acme/hive/board"))
        let app = try #require(server.page(showing: board))
        #expect(URLComponents(url: app, resolvingAgainstBaseURL: false)?.percentEncodedQuery == "key=k%2B1&actor=owner&app=%40acme%2Fhive%2Fboard&solo=1")
    }

    /// A page's link to another app (strut's page alone hands one to its
    /// host) is read on Peel's own strut only, a workspace's bare name as
    /// that workspace's, and opens alone there at the view it names.
    @Test func aPagesLinkToAnotherAppOpensAloneOnPeelsOwnStrut() throws {
        let server = try #require(MemoryServer(base: URL(string: "http://127.0.0.1:4100")!, key: "k+1"))
        let link = try #require(server.appLink(URL(string: "http://127.0.0.1:4100/?app=board&input=view%3D%252Fruns")!, from: "acme"))
        #expect(link == StrutAppLink(app: .app("@acme/board"), input: "view=%2Fruns"))
        let page = try #require(server.page(showing: link.app, input: link.input))
        #expect(URLComponents(url: page, resolvingAgainstBaseURL: false)?.percentEncodedQuery
                == "key=k%2B1&actor=owner&app=%40acme%2Fboard&input=view%3D%252Fruns&solo=1")
        // Another strut's address is not this one's link.
        #expect(server.appLink(URL(string: "http://127.0.0.1:4101/?app=board")!, from: nil) == nil)
        // A file's page shows no app, so a link in it (an org's words) opens none.
        let report = try #require(AgentArtifact.Handle(path: "/peers/acme/jobs/j-1/files/r.md"))
        let file = try #require(server.page(showing: report))
        #expect(server.appLink(file, from: nil) == nil)
        // strut's UI (a run's link, which opens nowhere) is not a file it serves (which a click saves).
        #expect(server.servesPage(URL(string: "http://127.0.0.1:4100/?wf=clip&run=1")!))
        #expect(!server.servesPage(URL(string: "http://127.0.0.1:4100/jobs/j-1/files/a.pdf?t=1")!))
    }

}
