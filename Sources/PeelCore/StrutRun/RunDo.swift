import Foundation

// The assistant asking for something done on the person's server
// (docs/strut-run.md, "The assistant asks for a change"). It gets no permission,
// not for a minute: each one is a request the person reads and signs as any other.

extension RunStore {
    /// Whether `action` changes something, and this Mac's permission lets the person approve it.
    func mayApprove(_ action: RunAction) -> Bool {
        guard action.level != .look, let mine = runPermission else { return false }
        return isOwner || mine.allows(action.level) && mine.covers(workflow: action.name)
    }

    /// Waits for the server's own signed answer to the request `link` names,
    /// once approved. No answer, for whatever reason, is never a no.
    public func outcome(of link: RunApprovalLink, within: Duration, while goOn: @Sendable () async -> Bool) async throws -> LookReply {
        let end = ContinuousClock.now + within
        while ContinuousClock.now < end, !Task.isCancelled, await goOn() {
            // Not reached this once: it is asked again.
            guard let body = try? await answer(to: link.proposal, on: link.server, within: end - ContinuousClock.now, while: goOn) else { continue }
            // Begun and not ended well, which is not the same as not done.
            if ["failed", "unknown"].contains(body["status"]?.string) {
                throw LookProblem("It did not end well, and part of it may have been done: look first, before you ask for it again. \(Self.why(body))")
            }
            return .done(try Self.output(of: body).canonical)
        }
        throw LookProblem.unsure
    }
}

extension LookProblem {
    /// Approved, and nobody knows yet whether it was done: asked for again, it could be done twice.
    public static let unsure = LookProblem("""
        The user approved it, but the server's answer has not come. It may have been done, or still be: look first, before you ask for it again.
        """)
}

/// What the assistant's step `server/do` asks (`ServerStep`), as JSON.
public struct DoAsk: Sendable {
    private let action: String
    private let input: SignedJSON
    /// The server it is for, by its name on this Mac; nil when none was named.
    public let server: String?
    /// The turn that asks, so that a no holds for all of it.
    public let turn: String
    /// The turn is strut's own, a job having ended: the person said nothing.
    public let isWake: Bool

    /// Nil for anything else.
    public init?(_ data: Data) {
        guard var fields = try? SignedFields(SignedJSON(data)), let action = try? fields.string("action") else { return nil }
        let (input, server, turn, wake) = (fields.optional("input"), fields.optional("server"), fields.optional("turn"), fields.optional("wake"))
        // Which model reads the answer: of use for a look, which shows it.
        for name in ["agent", "model"] { _ = fields.optional(name) }
        guard (try? fields.done()) != nil, [server, turn].allSatisfy({ $0 == nil || $0?.string != nil }) else { return nil }
        (self.action, self.input) = (action, input ?? .object([:]))
        (self.server, self.turn, isWake) = (server?.string, turn?.string ?? "", wake == .bool(true))
    }

    /// A request nobody signed, good until `until`, left on `store`'s server for
    /// its app to show. Throws before that for an action there is
    /// none of, one the person can't approve, or a value outside its limits:
    /// the assistant hears of those, and the person is not asked.
    public func propose(on store: RunStore, until: Date, now: Date = Date()) async throws -> RunDraft {
        guard let server = store.server else { throw LookProblem.away }
        let all = try await store.authored(now: now).filter { $0.level != .look }
        guard let one = all.first(where: { $0.name == action }) else {
            throw LookProblem(all.isEmpty ? "There is nothing the server does when asked."
                : "There is no action \(TextLine.clean(action, max: 60)). There are: \(all.map(\.name).joined(separator: ", ")).")
        }
        guard store.mayApprove(one) else {
            throw LookProblem("The user's code does not let them approve \(one.name). They need a new one from whoever runs the server.")
        }
        _ = try one.values(input)
        let id = LookHour.nonce(), start = Int64(now.timeIntervalSince1970)
        guard let link = RunApprovalLink(server: server, proposal: id) else { throw LookProblem.away }
        // A little before: the server's clock may be behind.
        let draft = RunDraft(link: link, data: SignedJSON.object([
            "id": .string(id), "workflow": .string(one.name), "workflow_hash": .string(one.hash), "input": input,
            "from": .int(start - 30), "until": .int(Int64(until.timeIntervalSince1970)),
        ]).canonical)
        try await store.put(link.key, draft.data)
        return draft
    }
}

/// A request the assistant made here. What the person is shown and signs is
/// this, and not what the server's store has of it by then: anyone let in there
/// can write another in its place.
public struct RunDraft: Sendable, Equatable {
    public let link: RunApprovalLink
    let data: Data
}
