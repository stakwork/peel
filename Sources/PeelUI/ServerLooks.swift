import Foundation
import Observation
import PeelCore

/// The assistant looking closer at the person's private server
/// (docs/strut-run.md, "An hour of looking"): the question on screen, the
/// hour while it lasts, and **Stop**. Only this Mac's own strut asks, through
/// a door on this Mac (`LookDoor`): nothing in the server's store is ever
/// signed for being there.
@MainActor @Observable
public final class ServerLooks {
    public struct Question: Equatable {
        public let id = UUID()
        public let plan: LookPlan
        public var problem: String?
        /// Waiting for Touch ID.
        public var approving = false
    }

    private enum Decision { case allowed(LookHour), denied, unanswered }

    /// What the card shows; nil for none.
    public private(set) var question: Question?
    public private(set) var hour: LookHour?

    /// How long the question waits: the step that asks waits under five minutes.
    @ObservationIgnored var patience: Duration = .seconds(230)
    @ObservationIgnored private let approvals: RunApprovals
    /// Everyone waiting for the one question's answer: looks asked at once ask once.
    @ObservationIgnored private var waiting: [CheckedContinuation<Decision, Never>] = []
    @ObservationIgnored private var ending: Task<Void, Never>?

    init(_ approvals: RunApprovals) { self.approvals = approvals }

    /// Answers what strut's step asked.
    public func answer(_ asked: Data) async -> Data { await reply(asked).data }

    func reply(_ asked: Data) async -> LookReply {
        guard let ask = LookAsk(asked) else { return .failed("bad_input: look is a name, input an object, hours a whole number") }
        do {
            guard let (store, keeper) = approvals.reaching else { throw LookProblem.away }
            let look: LookAsk.Ready
            switch try await ask.find(on: store) {
            case .list(let list): return list
            case .look(let ready): look = ready
            }
            var now = current(on: store)
            if now == nil {
                switch await decide(try look.plan(on: store, key: keeper.publicKey())) {
                case .allowed(let hour): now = hour
                case .denied: return .denied
                case .unanswered: return .unanswered
                }
            }
            // The server may have been removed while the question was up.
            guard let now, now == hour, let (store, _) = approvals.reaching else { throw LookProblem.stopped }
            let answer = try await look.take(on: store, in: now)
            guard hour == now else { throw now.until > Date() ? LookProblem.stopped : .over }
            return answer
        } catch let problem as LookProblem {
            return .failed(problem.description)
        } catch {
            return .failed(PeelError.noted(error))
        }
    }

    /// The hour, if it is this server's and not over.
    private func current(on store: RunStore) -> LookHour? {
        guard let hour, hour.until > Date(), hour.server == store.server else { return nil }
        return hour
    }

    private func decide(_ plan: LookPlan) async -> Decision {
        // Another look asked at the same moment may have been allowed meanwhile.
        if let hour, hour.until > Date(), hour.server == plan.server { return .allowed(hour) }
        if question == nil {
            let question = Question(plan: plan)
            self.question = question
            Task { [patience] in
                try? await Task.sleep(for: patience)
                // Touch ID is up: it answers.
                while self.question?.id == question.id, self.question?.approving == true { try? await Task.sleep(for: .milliseconds(200)) }
                if self.question?.id == question.id { settle(.unanswered) }
            }
        }
        // The isolation named, as in `Engine.nextChange`: inferred, an optimized build ran it off the actor.
        return await withCheckedContinuation(isolation: MainActor.shared) { waiting.append($0) }
    }

    private func settle(_ decision: Decision) {
        question = nil
        let all = waiting
        waiting = []
        for one in all { one.resume(returning: decision) }
    }

    /// Allow: Touch ID or the passcode, then the hour begins.
    public func allow() {
        guard let question, !question.approving, let keeper = approvals.reaching?.keeper else { return }
        self.question?.approving = true
        self.question?.problem = nil
        let reason = String(localized: "let your assistant look at \(question.plan.server)", table: "Shared")
        Task {
            do {
                let hour = try await question.plan.open(with: keeper, reason: reason)
                // Locked, or the server removed, meanwhile: allowed for nothing.
                guard self.question?.id == question.id else { return }
                self.hour = hour
                ending?.cancel()
                ending = Task {
                    try? await Task.sleep(for: .seconds(max(0, hour.until.timeIntervalSinceNow)))
                    if !Task.isCancelled, self.hour == hour { self.hour = nil }
                }
                settle(.allowed(hour))
            } catch {
                guard self.question?.id == question.id else { return }
                self.question?.approving = false
                self.question?.problem = PeelError.noted(error)
            }
        }
    }

    public func decline() {
        guard question?.approving == false else { return }
        settle(.denied)
    }

    /// Ends the hour now. Its key goes first, so nothing is asked with it
    /// again whatever the server hears; then the server is told.
    public func stop() {
        guard let hour else { return }
        end()
        guard let store = approvals.reaching?.store, store.server == hour.server, let back = try? hour.revocation() else { return }
        Task {
            for wait in [0, 2, 10] {
                try? await Task.sleep(for: .seconds(wait))
                if (try? await store.send(back)) != nil { return }
            }
        }
    }

    private func end() {
        ending?.cancel()
        ending = nil
        hour = nil
    }

    /// The account closed or the server was removed: nothing of it stays.
    public func close() {
        end()
        settle(.unanswered)
    }
}
