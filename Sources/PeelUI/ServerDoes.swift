import Foundation
import Observation
import PeelCore

/// The assistant asking for something done on the person's private server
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
    private let looks: ServerLooks
    /// Turns the person said no in: the same answer for the rest of each.
    private var refused: Set<String> = []
    /// The last word was no: a turn a job's end wakes does not ask again.
    private var saidNo = false

    init(_ approvals: RunApprovals, _ looks: ServerLooks) { (self.approvals, self.looks) = (approvals, looks) }

    /// Answers what strut's step asked.
    public func answer(_ asked: Data) async -> Data { await reply(asked).data }

    func reply(_ asked: Data) async -> LookReply {
        guard let ask = DoAsk(asked) else { return .failed("bad_input: action is a name, input an object") }
        do {
            guard let store = approvals.reaching?.store, let door = approvals.door else { throw LookProblem.away }
            guard !isRefused(ask) else { return .denied }
            let last = ContinuousClock.now + patience
            // It can be approved until `last`, so it is good for a little longer.
            let draft = try await ask.propose(on: store, until: Date(timeIntervalSinceNow: patience / .seconds(1) + RunReview.margin))
            // One at a time, and never in the place of what is being read.
            while approvals.stage != nil || looks.question != nil {
                guard ContinuousClock.now + patience / 10 < last else { return .unanswered }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard !isRefused(ask) else { return .denied }
            guard approvals.door == door else { throw LookProblem.away }
            let late = Task {
                try await Task.sleep(until: last)
                approvals.giveUp(draft.link)
            }
            defer { late.cancel() }
            switch await approvals.ask(draft) {
            case .sent:
                saidNo = false
                return try await store.outcome(of: draft.link, within: answers) { await self.approvals.door == door }
            case .declined:
                refused.insert(ask.turn)
                saidNo = true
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
    private func isRefused(_ ask: DoAsk) -> Bool { refused.contains(ask.turn) || ask.isWake && saidNo }

    /// The account closed or the server was removed: nothing of it stays.
    public func close() { (refused, saidNo) = ([], false) }
}
