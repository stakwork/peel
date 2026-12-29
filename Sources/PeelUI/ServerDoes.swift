import Foundation
import Observation
import PeelCore

/// The assistant asking for something done on one of the person's private servers
/// (docs/strut-run.md, "The assistant asks for a change"): its request goes on
/// screen as one from a link does (`RunApprovals`), and it is told how it ended.
/// Nothing is done that the person did not read and sign, each time.
@MainActor
public final class ServerDoes {
    /// How long the person has: the step that asks waits under five minutes, for this and the server's answer.
    var patience: Duration = .seconds(210)
    /// How long the server has, once it is approved.
    var answers: Duration = .seconds(60)
    private let approvals: RunApprovals
    /// Turns the person said no in, by server: the same answer for the rest of each.
    private var refused: Set<String> = []
    /// Servers the last word on was no: a turn a job's end wakes does not ask again.
    private var saidNo: Set<String> = []

    init(_ approvals: RunApprovals) { self.approvals = approvals }

    /// Answers what strut's step asked.
    public func answer(_ asked: Data) async -> Data { await reply(asked).data }

    func reply(_ asked: Data) async -> LookReply {
        guard let ask = DoAsk(asked) else { return .failed("bad_input: action is a name, input an object") }
        do {
            let server = try approvals.theOne(meantBy: ask.server)
            guard let store = server.reaching?.store, let door = server.door else { throw LookProblem.away }
            guard !isRefused(ask, on: server) else { return .denied }
            let last = ContinuousClock.now + patience
            // It can be approved until `last`, so it is good for a little longer.
            let draft = try await ask.propose(on: store, until: Date(timeIntervalSinceNow: patience / .seconds(1) + RunReview.margin))
            // One at a time, and never in the place of what is being read.
            while approvals.stage != nil || approvals.look != nil {
                guard ContinuousClock.now + patience / 10 < last else { return .unanswered }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard !isRefused(ask, on: server) else { return .denied }
            guard server.door == door else { throw LookProblem.away }
            let late = Task {
                try await Task.sleep(until: last)
                approvals.giveUp(draft.link)
            }
            defer { late.cancel() }
            switch await approvals.ask(draft, on: server) {
            case .sent:
                saidNo.remove(server.id)
                return try await store.outcome(of: draft.link, within: answers) { await server.door == door }
            case .declined:
                refused.insert("\(server.id)/\(ask.turn)")
                saidNo.insert(server.id)
                return .denied
            case .unanswered: return .unanswered
            case .unsure: throw LookProblem.unsure
            case .refused(let why): return .failed(why)
            }
        } catch let problem as LookProblem {
            return .failed(problem.description)
        } catch {
            return .failed(PeelError.noted(error))
        }
    }

    /// No holds for the turn it was said in, and for one a job's end wakes.
    private func isRefused(_ ask: DoAsk, on server: RunServer) -> Bool {
        refused.contains("\(server.id)/\(ask.turn)") || ask.isWake && saidNo.contains(server.id)
    }

    /// The account closed: nothing of it stays.
    public func close() { (refused, saidNo) = ([], []) }
}
