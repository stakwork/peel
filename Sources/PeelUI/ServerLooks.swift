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
        /// The key of the server it is about: one set up again has another, whatever its name.
        let signKey: String?
        /// When who asked has given up.
        let last: ContinuousClock.Instant
        public var problem: String?
        /// Waiting for Touch ID.
        public var approving = false
    }

    /// `settled`: look again, as the question was allowed or was another model's.
    private enum Decision { case settled, denied, unanswered }

    /// An hour, for the one model and the one server its question was about.
    private struct Open {
        let hour: LookHour
        let reader: String?
        let signKey: String?
    }

    private struct Waiting {
        let turn: String
        let reader: String?
        let answer: CheckedContinuation<Decision, Never>
    }

    /// What the card shows; nil for none.
    public private(set) var question: Question?
    /// The hours open now: one, unless conversations use different models.
    private var open: [Open] = []
    /// The one that ends last, for the bar; Stop ends them all.
    public var hour: LookHour? { open.map(\.hour).max { $0.until < $1.until } }

    /// Names what would read the answer to an ask: the app knows the models.
    @ObservationIgnored public var reader: (LookAsk) -> String? = { _ in nil }
    /// How long the question waits: the step that asks waits under five minutes.
    @ObservationIgnored var patience: Duration = .seconds(230)
    /// How long after a try that failed the server is told of a Stop again; the last one from then on.
    @ObservationIgnored var retries: [Duration] = [.seconds(2), .seconds(10), .seconds(30)]
    @ObservationIgnored private let approvals: RunApprovals
    /// Everyone waiting for the one question's answer: looks asked at once ask once.
    @ObservationIgnored private var waiting: [Waiting] = []
    /// The turns that looked, or were just allowed to.
    @ObservationIgnored private var lookers: Set<String> = []
    /// Turns the person said no to, or stopped: the same answer for the rest of each.
    @ObservationIgnored private var refused: [String: LookReply] = [:]
    /// Models the last word on was no: a turn a job's end wakes does not ask again.
    @ObservationIgnored private var saidNo: Set<String?> = []
    /// The server is being removed: nothing is asked of it any more.
    @ObservationIgnored private var isLeaving = false
    /// Hours the server is still to be told are over, by id.
    @ObservationIgnored private var telling: [String: Task<Void, Never>] = [:]

    /// How many wait for an answer.
    var askers: Int { waiting.count }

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
            // However many questions come before its own: the step gives up after this.
            let last = ContinuousClock.now + patience
            while true {
                if let no = refused[turn] { return no }
                // The server may have gone, or be going, since.
                guard !isLeaving, approvals.door == door, let keeper = approvals.reaching?.keeper else { throw LookProblem.away }
                // An hour for another model or server, or from before this look was signed, is not this one's.
                if let hour = open.last(where: { $0.reader == reader && $0.signKey == door.signKey && $0.hour.until > Date() && $0.hour.server == store.server && look.isCovered(by: $0.hour) })?.hour {
                    return try await take(look, in: hour, on: store, through: door, turn)
                }
                if ask.isWake, saidNo.contains(reader) { return .denied }
                // Nor a question that would be gone before it is read.
                guard ContinuousClock.now + patience / 10 < last else { return .unanswered }
                switch await decide(try look.plan(on: store, key: keeper.publicKey()), reader, door.signKey, turn, until: last) {
                case .settled: continue
                case .denied: return .denied
                case .unanswered: return .unanswered
                }
            }
        } catch let problem as LookProblem {
            return .failed(problem.description)
        } catch {
            return .failed(PeelError.noted(error))
        }
    }

    private func take(_ look: LookAsk.Ready, in hour: LookHour, on store: RunStore, through door: RunStore.Door, _ turn: String) async throws -> LookReply {
        lookers.insert(turn)
        let answer: Result<LookReply, any Error>
        do {
            answer = .success(try await look.take(on: store, in: hour) { await self.goesOn(hour, through: door) })
        } catch { answer = .failure(error) }
        if let no = refused[turn] { return no }
        guard isOpen(hour) else { throw hour.until > Date() ? LookProblem.away : .over }
        return try answer.get()
    }

    private func isOpen(_ hour: LookHour) -> Bool { open.contains { $0.hour == hour } }
    private func goesOn(_ hour: LookHour, through door: RunStore.Door) -> Bool { isOpen(hour) && approvals.door == door }

    /// Waits for the question on screen, or puts up this one.
    private func decide(_ plan: LookPlan, _ reader: String?, _ signKey: String?, _ turn: String, until last: ContinuousClock.Instant) async -> Decision {
        if question == nil {
            let question = Question(plan: plan, reader: reader, signKey: signKey, last: last)
            self.question = question
            Task {
                try? await Task.sleep(until: last)
                // Touch ID is up: it answers.
                while self.question?.id == question.id, self.question?.approving == true { try? await Task.sleep(for: .milliseconds(200)) }
                if self.question?.id == question.id { settle(.unanswered) }
            }
        }
        // The isolation named, as in `Engine.nextChange`: inferred, an optimized build ran it off the actor.
        return await withCheckedContinuation(isolation: MainActor.shared) { waiting.append(Waiting(turn: turn, reader: reader, answer: $0)) }
    }

    /// The question's answer is for those of the model it named; the others ask their own.
    private func settle(_ decision: Decision) {
        guard let question else { return }
        self.question = nil
        let all = waiting
        waiting = []
        switch decision {
        case .settled: saidNo.remove(question.reader)
        case .denied: saidNo.insert(question.reader)
        case .unanswered: break
        }
        for one in all {
            guard one.reader == question.reader else { one.answer.resume(returning: .settled); continue }
            switch decision {
            case .settled:
                // Allowed after a Stop, too: the last word counts.
                refused[one.turn] = nil
                lookers.insert(one.turn)
            case .denied: refused[one.turn] = .denied
            case .unanswered: break
            }
            one.answer.resume(returning: decision)
        }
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
                open.append(Open(hour: hour, reader: question.reader, signKey: question.signKey))
                Task {
                    try? await Task.sleep(for: .seconds(max(0, hour.until.timeIntervalSinceNow)))
                    open.removeAll { $0.hour == hour }
                }
                settle(.settled)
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

    /// Ends every hour now. Their keys go first, so nothing is asked with
    /// them again whatever the server hears; then the server is told.
    public func stop() {
        guard !open.isEmpty else { return }
        for turn in lookers { refused[turn] = .stopped }
        saidNo.formUnion(open.map(\.reader))
        let over = open.map(\.hour)
        open = []
        lookers = []
        over.forEach(takeBack)
    }

    /// Another server's code: nothing asked or allowed was for that one.
    public func change() {
        settle(.unanswered)
        stop()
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

    /// The server is about to be removed: it is told first, if it answers within `seconds`.
    /// Nothing is asked from here until `close`.
    public func leave(within seconds: Double = 5) async {
        isLeaving = true
        change()
        let last = Date(timeIntervalSinceNow: seconds)
        while !telling.isEmpty, Date() < last { try? await Task.sleep(for: .milliseconds(50)) }
    }

    /// The account closed or the server was removed: nothing of it stays.
    public func close() {
        settle(.unanswered)
        open = []
        lookers = []
        for one in telling.values { one.cancel() }
        telling = [:]
        refused = [:]
        saidNo = []
        isLeaving = false
    }
}
