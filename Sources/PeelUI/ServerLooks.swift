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
        /// Which model reads the answers.
        public let reader: String?
        public var problem: String?
        /// Waiting for Touch ID.
        public var approving = false
    }

    private enum Decision { case allowed, denied, unanswered }

    /// What the card shows; nil for none.
    public private(set) var question: Question?
    public private(set) var hour: LookHour?

    /// Names what would read the answer to an ask: the app knows the models.
    @ObservationIgnored public var reader: (LookAsk) -> String? = { _ in nil }
    /// How long the question waits: the step that asks waits under five minutes.
    @ObservationIgnored var patience: Duration = .seconds(230)
    /// How long after a try that failed the server is told of a Stop again; the last one from then on.
    @ObservationIgnored var retries: [Duration] = [.seconds(2), .seconds(10), .seconds(30)]
    @ObservationIgnored private let approvals: RunApprovals
    /// Everyone waiting for the one question's answer: looks asked at once ask once.
    @ObservationIgnored private var waiting: [(turn: String, CheckedContinuation<Decision, Never>)] = []
    @ObservationIgnored private var ending: Task<Void, Never>?
    /// What the hour's question named, and the turns that looked in it.
    @ObservationIgnored private var hourReader: String?
    @ObservationIgnored private var hourTurns: Set<String> = []
    /// Turns the person said no to, or stopped: the same answer for the rest of each.
    @ObservationIgnored private var refused: [String: LookReply] = [:]
    /// The last word was no: a turn strut wakes by itself does not ask again.
    @ObservationIgnored private var saidNo = false
    /// Hours the server is still to be told are over, by id.
    @ObservationIgnored private var telling: [String: Task<Void, Never>] = [:]

    init(_ approvals: RunApprovals) { self.approvals = approvals }

    /// Answers what strut's step asked.
    public func answer(_ asked: Data) async -> Data { await reply(asked).data }

    func reply(_ asked: Data) async -> LookReply {
        guard let ask = LookAsk(asked) else { return .failed("bad_input: look is a name, input an object, hours a whole number") }
        let turn = ask.turn ?? ""
        do {
            guard let store = approvals.reaching?.store, let door = approvals.door else { throw LookProblem.away }
            let look: LookAsk.Ready
            switch try await ask.find(on: store) {
            case .list(let list): return list
            case .look(let ready): look = ready
            }
            let reader = reader(ask)
            var open: LookHour?
            while open == nil {
                if let no = refusal(turn, ask) { return no }
                // The server may have gone, or been removed, while the question was up.
                guard approvals.door == door, let keeper = approvals.reaching?.keeper else { throw LookProblem.away }
                // An hour for another model, or from before this look was signed, is not this one's.
                if let hour, hour.until > Date(), hour.server == store.server, hourReader == reader, look.isCovered(by: hour) {
                    open = hour
                    break
                }
                switch await decide(try look.plan(on: store, key: keeper.publicKey()), reader, turn) {
                case .allowed: continue
                case .denied: return .denied
                case .unanswered: return .unanswered
                }
            }
            guard let now = open else { throw LookProblem.away }
            hourTurns.insert(turn)
            let answer: Result<LookReply, any Error>
            do {
                answer = .success(try await look.take(on: store, in: now) { await self.lasts(now, through: door) })
            } catch { answer = .failure(error) }
            if let no = refused[turn] { return no }
            guard hour == now else { throw LookProblem.over }
            return try answer.get()
        } catch let problem as LookProblem {
            return .failed(problem.description)
        } catch {
            return .failed(PeelError.noted(error))
        }
    }

    private func lasts(_ hour: LookHour, through door: RunStore.Door) -> Bool { self.hour == hour && approvals.door == door }

    private func refusal(_ turn: String, _ ask: LookAsk) -> LookReply? { refused[turn] ?? (ask.isWake && saidNo ? .denied : nil) }

    private func decide(_ plan: LookPlan, _ reader: String?, _ turn: String) async -> Decision {
        if question == nil {
            let question = Question(plan: plan, reader: reader)
            self.question = question
            Task { [patience] in
                try? await Task.sleep(for: patience)
                // Touch ID is up: it answers.
                while self.question?.id == question.id, self.question?.approving == true { try? await Task.sleep(for: .milliseconds(200)) }
                if self.question?.id == question.id { settle(.unanswered) }
            }
        }
        // The isolation named, as in `Engine.nextChange`: inferred, an optimized build ran it off the actor.
        return await withCheckedContinuation(isolation: MainActor.shared) { waiting.append((turn, $0)) }
    }

    private func settle(_ decision: Decision) {
        question = nil
        let all = waiting
        waiting = []
        switch decision {
        case .allowed: hourTurns = Set(all.map(\.turn))
        case .denied: for one in all { refused[one.turn] = .denied }
        case .unanswered: break
        }
        if decision != .unanswered { saidNo = decision == .denied }
        for one in all { one.1.resume(returning: decision) }
    }

    /// Allow: Touch ID or the passcode, then the hour begins.
    public func allow() {
        guard let question, !question.approving else { return }
        guard let keeper = approvals.reaching?.keeper else {
            self.question?.problem = String(localized: "Your server isn't connected now. Try again in a moment.", table: "Shared")
            return
        }
        self.question?.approving = true
        self.question?.problem = nil
        let reason = String(localized: "let your assistant look at \(question.plan.server)", table: "Shared")
        Task {
            do {
                let hour = try await question.plan.open(with: keeper, reason: reason)
                // Locked, or the server removed, meanwhile: allowed for nothing.
                guard self.question?.id == question.id else { return }
                if let old = self.hour { takeBack(old) }
                self.hour = hour
                hourReader = question.reader
                ending?.cancel()
                ending = Task {
                    try? await Task.sleep(for: .seconds(max(0, hour.until.timeIntervalSinceNow)))
                    if !Task.isCancelled, self.hour == hour { end() }
                }
                settle(.allowed)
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
        for turn in hourTurns { refused[turn] = .stopped }
        saidNo = true
        end()
        takeBack(hour)
    }

    /// Tells the server the hour is over: again and again while it can't be
    /// reached, until the hour would have ended by itself.
    private func takeBack(_ hour: LookHour) {
        guard let back = try? hour.revocation() else { return }
        telling[hour.id] = Task {
            var waits = retries
            while !Task.isCancelled, hour.until > Date() {
                if let store = approvals.reaching?.store, store.server == hour.server, (try? await store.send(back)) != nil { break }
                try? await Task.sleep(for: waits.count > 1 ? waits.removeFirst() : waits[0])
            }
            if !Task.isCancelled { telling[hour.id] = nil }
        }
    }

    private func end() {
        ending?.cancel()
        ending = nil
        hour = nil
        hourReader = nil
        hourTurns = []
    }

    /// The server is about to be removed: it is told first, if it answers within `seconds`.
    public func leave(within seconds: Double = 5) async {
        stop()
        let last = Date(timeIntervalSinceNow: seconds)
        while !telling.isEmpty, Date() < last { try? await Task.sleep(for: .milliseconds(50)) }
        close()
    }

    /// The account closed or the server was removed: nothing of it stays.
    public func close() {
        end()
        settle(.unanswered)
        for one in telling.values { one.cancel() }
        telling = [:]
        refused = [:]
        saidNo = false
    }
}
