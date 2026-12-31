import AgentKit
import Foundation
import PeelCore

// Linked Stadeum servers put on Peel's local Mac strut as peers
// (`BoxLink.strutRecord`, docs/box-agent-peer.md). The server's Jamie is
// then one `strut/run-workflow` away: with no card for a question asked in the
// Jamie app, else behind a card on the Mac (`PeerRequest`).

/// A call to a linked server's assistant waiting on the person: a
/// `strut/run-workflow` proposal, read from strut's own record.
public struct PeerRequest: Sendable, Equatable {
    public let peer: String
    /// The server as the person knows it: its peer record's label.
    public let name: String
    public let workflow: String
    /// The message the server's assistant is sent.
    public let prompt: String?
    /// Whether the call's input holds anything but the message and its
    /// thread, which the card could not show.
    public var more = false
    /// The thread it names there (`input.session`).
    public var session: String?
    /// The linked Stadeum server it goes to (docs/box-agent-peer.md).
    public var server: BoxLink
    /// The workflow's whole input, as the call gives it: what the card for
    /// a call a workflow run waits on shows (`DeviceActions.workflowCall`).
    public var input: AgentKit.JSONValue?
    /// Whether the call holds anything beside its workflow and input that no
    /// card shows: a `version`, `params` or `job` there, or a workflow or
    /// thread that is not a name.
    public var callMore = false
}

extension AutomationsClient {
    /// Makes strut's peers exactly `kept`: any other taken off first (a
    /// server unlinked, or a peer an earlier build put there; one already
    /// gone is fine), then each put (`PUT /peers/:id` replaces the
    /// record). Taken off first, so a put that fails never leaves a peer
    /// Peel no longer keeps, and its token, on strut. Peel puts no peers
    /// but the linked Stadeum servers (`BoxLink.strutRecord`). The apps here
    /// that keep their data on a server taken off go with it, before another
    /// linked server can come to have its id (docs/box-apps.md): returned.
    /// None goes with `keepingApps`: the links could not be read, so none is
    /// known to be unlinked.
    @discardableResult
    public func syncPeers(_ kept: [StrutPeer], keepingApps: Bool = false) async throws -> [WorkspaceApp] {
        let peers = try await call("GET", "peers", what: "the Stadeum servers")["peers"]?.array ?? []
        let there = peers.compactMap { $0["id"]?.string }
        // An address strut did not say, or Peel can't read, is no other server's.
        let host = { (url: String?) in url.flatMap(URL.init(string:)).flatMap { url in url.host.map { "\($0):\(url.port ?? 0)" } } }
        let off = Set(peers.compactMap { peer -> String? in
            guard let id = peer["id"]?.string else { return nil }
            guard let now = kept.first(where: { $0.id == id }) else { return id }
            guard let before = host(peer["baseUrl"]?.string), let after = host(now.baseUrl) else { return nil }
            return before == after ? nil : id
        })
        let gone = off.isEmpty || keepingApps ? [] : await removeApps(from: off)
        for id in there where !kept.contains(where: { $0.id == id }) {
            let (status, data) = try await request("DELETE", "peers/\(try Self.peerID(id))", nil, what: "the server \(id)")
            if status != 404 { _ = try Self.read(status, data) }
        }
        for peer in kept {
            var body: [String: AgentKit.JSONValue] = ["baseUrl": .string(peer.baseUrl), "token": .string(peer.token)]
            if let label = peer.label { body["label"] = .string(label) }
            if let description = peer.description { body["description"] = .string(description) }
            if let repos = peer.repos { body["repos"] = .array(repos.map(AgentKit.JSONValue.string)) }
            _ = try await call("PUT", "peers/\(try Self.peerID(peer.id))", .object(body), what: "the server \(peer.name)")
        }
        return gone
    }

    /// One of Peel's own strut's proposals, as strut records it: the card
    /// the Mac draws for the bridge's `proposal:<id>` request; gone when
    /// strut has none. Throws when strut does not answer, or answers with
    /// what is not that record.
    public func readProposal(_ id: String) async throws -> ProposalRead {
        guard ProposalRecord.isID(id) else { throw PeelError("That is not a proposal id strut gives.") }
        let (status, data) = try await request("GET", "proposals/\(id)", nil, what: "the proposal")
        switch status {
        case 404: return .gone
        case 403: return .forbidden
        case 200..<300: break
        default: _ = try Self.read(status, data)
        }
        let record = try ProposalRecord(strut: data)
        guard record.id == id else { throw ProposalRefused("strut answered for another proposal.") }
        return .record(record)
    }

    /// The call a hand-off `proposal` (`ProposalRecord.isHandOff`) makes,
    /// worded for its card: the linked server it goes to (docs/box-agent-peer.md).
    /// Carded only as what Peel put there: one of `servers` where strut's
    /// record points at that server. Throws for anything else (a peer strut has
    /// not got, a record left from before, one pointing elsewhere).
    public func peerRequest(from proposal: ProposalRecord, servers: [BoxLink]) async throws -> PeerRequest {
        guard case .object(let call)? = proposal.input, let peer = call["peer"]?.string else {
            throw PeelError("strut's proposal names no server.")
        }
        let peers = try await self.call("GET", "peers", what: "the Stadeum servers")["peers"]?.array ?? []
        guard let record = peers.first(where: { $0["id"]?.string == peer }) else {
            throw PeelError("strut has no server \u{201C}\(TextLine.clean(peer, max: 40))\u{201D}.")
        }
        let base = record["baseUrl"]?.string
        guard let server = servers.first(where: { $0.peerID == peer }) else {
            throw PeelError("strut's record for \u{201C}\(TextLine.clean(peer, max: 40))\u{201D} is not one Peel put there.")
        }
        guard base.flatMap(Seller.base) == server.url else {
            throw PeelError("strut's record for \(server.title) is not the Stadeum server Peel linked.")
        }
        var inputKeys: Set<String> = []
        var prompt: String?
        var session: String?
        if case .object(let input)? = call["input"] {
            inputKeys = Set(input.keys)
            prompt = input["prompt"]?.string
            session = input["session"]?.string
        }
        let callMore = !Set(call.keys).subtracting(Self.peerCallKeys).isEmpty
            // A thread, or a workflow, that is not a name the card could check.
            || (inputKeys.contains("session") && session == nil)
            || (call["workflow"] != nil && call["workflow"]?.string == nil)
        return PeerRequest(peer: peer, name: StrutPeer.name(label: record["label"]?.string, id: peer),
                           workflow: call["workflow"]?.string ?? "orchestrator",
                           prompt: prompt,
                           more: callMore || !inputKeys.subtracting(["prompt", "session"]).isEmpty,
                           session: session, server: server,
                           input: try call["input"].map { try AgentKit.JSONValue(encoding: $0) }, callMore: callMore)
    }

    /// This strut's proposals a workflow run waits on (strut#1054): pending
    /// calls to a peer (`ProposalRecord.handOffStep`) whose run is parked on
    /// them. A parked run sends no `run.end`, so the bridge, which brings a
    /// run's proposals as it ends, never brings these.
    public func waitingCalls() async throws -> [String] {
        // Past strut's default 200: the person's own unanswered cards must not hide a run's.
        let pending = try await call("GET", "proposals?status=pending&limit=1000", what: "the proposals")["proposals"]?.array ?? []
        var waiting: [String] = []
        for proposal in pending where proposal["step"]?.string == ProposalRecord.handOffStep {
            guard let id = proposal["id"]?.string, ProposalRecord.isID(id),
                  let workflow = proposal["by"]?["workflow"]?.string, let run = proposal["by"]?["runId"]?.string else { continue }
            let summary = try? await call("GET", "workflows/\(Self.escaped(path: workflow))/runs/\(Self.escaped(path: run))", what: "the run")
            if summary?["status"]?.string == "waiting", summary?["waitingOn"]?.array?.contains(.string("proposal:\(id)")) == true {
                waiting.append(id)
            }
        }
        return waiting
    }

    /// Decides one of this strut's proposals, with why when it is turned
    /// down: an accept runs its step there and then. One decided already
    /// (strut's 409) is left as it is.
    public func decideProposal(_ id: String, accept: Bool, reason: String? = nil) async throws {
        guard ProposalRecord.isID(id) else { throw PeelError("That is not a proposal id strut gives.") }
        var body: [String: AgentKit.JSONValue] = ["action": .string(accept ? "accept" : "reject")]
        if !accept, let reason { body["reason"] = .string(String(reason.prefix(300))) }
        let (status, data) = try await request("POST", "proposals/\(id)/decide", .object(body), what: "the proposal")
        if status != 409 { _ = try Self.read(status, data) }
    }

    /// What a call to a server may hold beside its message for the card to
    /// show it all: not `params`, `version` or a `job` there.
    static let peerCallKeys: Set<String> = ["peer", "workflow", "input", "wait", "room"]

    /// A peer id as one path segment: strut's own form.
    static func peerID(_ id: String) throws -> String {
        guard AgentArtifact.Handle.isPeerID(id) else {
            throw PeelError("\u{201C}\(TextLine.clean(id, max: 40))\u{201D} is not a peer id Peel can use.")
        }
        return id
    }
}
