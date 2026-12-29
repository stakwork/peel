import Foundation
import Observation
import PeelCore

/// Approving what a server is asked to do (docs/strut-run.md), one model
/// for the Mac and the iPhone (`AppModel.runApprovals`): the person's private
/// servers (`RunServer`), this Peel's approval key, and the one request on
/// screen, whichever server it is for.
///
/// A link only says where to look (`take`). The request is read and checked
/// by `RunStore.review`, shown from that alone, and signed only by `approve`,
/// after Touch ID or the passcode.
@MainActor @Observable
public final class RunApprovals {
    public enum Stage: Equatable {
        case reading(RunApprovalLink)
        case asking(RunReview, problem: String?)
        /// Waiting for Touch ID, then sending.
        case approving(RunReview)
        /// Approved and signed, but the store did not take it yet.
        case unsent(RunReview, SignedRequest, problem: String)
        case sent(RunReview)
        case refused(String)
    }

    /// How a request the assistant put on screen ended there.
    enum Ending: Equatable {
        case sent, declined, unanswered
        /// Approved, and it may or may not have reached the server.
        case unsure
        case refused(String)
    }

    /// What the screen shows; nil for no screen.
    public private(set) var stage: Stage?
    public private(set) var servers: [RunServer] = []
    /// This Peel's approval key, as whoever runs the server needs it; nil until made.
    private(set) var publicKey: Data?

    /// The server whose request is on screen.
    @ObservationIgnored private var asking: RunServer?
    /// A link opened before the account was.
    @ObservationIgnored private var waiting: URL?
    @ObservationIgnored private var keeper: (any ApprovalKeeper)?
    @ObservationIgnored private var work: Task<Void, Never>?
    /// The assistant, waiting for the request it put on screen (`ask`).
    private var asker: CheckedContinuation<Ending, Never>?
    /// The request on screen is there because the assistant asked, and not for a link the person opened.
    public var isAssistants: Bool { asker != nil }
    /// Counts what is on screen: an answer for one that is gone is dropped.
    @ObservationIgnored private var turn = 0

    /// Approved and sent, with no answer yet: the server may have done them. By
    /// server and id alone, so they outlast a lock; not a quit.
    @ObservationIgnored private var unconfirmed: Set<String> = []

    public init() {}

    func open(_ profile: Profile) {
        do {
            for server in try ServerList.read(profile.servers).servers {
                let one = self.server(server.id, in: profile)
                one.name = server.name
                // A link may be waiting already: a server set up here is known before
                // the tunnel to it is there, which brings its owner's own.
                if let setup = try? ServerSetup.read(profile.serverSetup(server.id)), setup.ends != nil {
                    one.own = RunServer.Own(store: setup.store(through: nil), keeper: profile.serverOwner(server.id)) { _ in }
                }
            }
        } catch { _ = PeelError.noted(error) }
        open(keeper: profile.approvalKey)
    }

    /// The servers are there already (`add`).
    func open(keeper: any ApprovalKeeper) {
        self.keeper = keeper
        do { publicKey = try keeper.publicKey() } catch { _ = PeelError.noted(error) }
        if let link = waiting {
            waiting = nil
            take(link)
        }
    }

    /// The server `id` keeps its part under, there from now on.
    public func server(_ id: String, in profile: Profile) -> RunServer {
        servers.first { $0.id == id } ?? add(RunServer(id: id, kept: profile.runStores(id), approvalKey: profile.approvalKey))
    }

    @discardableResult func add(_ server: RunServer) -> RunServer {
        servers.append(server)
        return server
    }

    /// The account closed: nothing of it stays on screen or in memory.
    func close() {
        leave(nil)
        servers.forEach { $0.close() }
        servers = []
        publicKey = nil
        keeper = nil
    }

    // MARK: The request

    /// A `peel://strut-run/…` link. Any page can open one, so while a
    /// request is on screen another never takes its place under the pointer.
    public func take(_ url: URL) {
        guard keeper != nil else { waiting = url; return }
        switch stage {
        case nil, .sent, .refused: break
        default: return
        }
        guard let link = RunApprovalLink(peelLink: url) else {
            return leave(.refused(String(localized: "That approval link doesn't work.", table: "Shared")))
        }
        let named = servers.filter { $0.answers(to: link.server) }
        guard !named.isEmpty else {
            let problem: RunProblem = servers.contains { $0.reached != nil } ? .permissionForOtherServer : .noPermission
            return leave(.refused(problem.description))
        }
        read(link, on: named)
    }

    /// Puts the assistant's request on `server` on screen as `take` does one of a link, and
    /// says how it ended. Only its caller sees to it that nothing else is there.
    func ask(_ draft: RunDraft, on server: RunServer) async -> Ending {
        guard servers.contains(where: { $0 === server }), stage == nil else { return .unanswered }
        // The isolation named, as in `ServerLooks.decide`.
        return await withCheckedContinuation(isolation: MainActor.shared) {
            asker = $0
            read(draft.link, on: [server], draft)
        }
    }

    /// Nobody answered the assistant's request in time: it goes. One being
    /// approved or sent stays, and the assistant is told that nobody knows.
    func giveUp(_ link: RunApprovalLink) {
        switch stage {
        case .reading(link): leave(nil)
        case .asking(let review, _) where review.link == link: leave(nil)
        case .approving(let review) where review.link == link: end(.unsure)
        case .unsent(let review, _, _) where review.link == link: end(.unsure)
        default: break
        }
    }

    private func end(_ ending: Ending) {
        asker?.resume(returning: ending)
        asker = nil
    }

    private func read(_ link: RunApprovalLink, on named: [RunServer], _ draft: RunDraft? = nil) {
        show(.reading(link))
        // Removed meanwhile, it goes too.
        if named.count == 1 { asking = named[0] }
        let turn = turn
        work = Task {
            let (server, found) = await find(link, on: named, draft)
            guard turn == self.turn else { return }
            switch found {
            case .success(var review):
                review.name = server.name
                asking = server
                stage = .asking(review, problem: nil)
            case .failure(let problem):
                refuse(PeelError.noted(problem == .ranOut ? ranOut(link, on: server) : problem))
            }
        }
    }

    /// Two servers may go by one name, and the link says no more: the one that
    /// has the request. When none can show it, the one that says most of why.
    private func find(_ link: RunApprovalLink, on named: [RunServer], _ draft: RunDraft?) async -> (RunServer, Result<RunReview, RunProblem>) {
        let asked = named.map { ($0.reached, try? $0.keeper.publicKey()) }
        return await withTaskGroup(of: (Int, Result<RunReview, RunProblem>).self) { group in
            for (place, (store, key)) in asked.enumerated() {
                group.addTask {
                    guard let store else { return (place, .failure(.noPermission)) }
                    do throws(RunProblem) { return (place, .success(try await store.review(link, key: key, draft: draft))) } catch { return (place, .failure(error)) }
                }
            }
            func weight(_ problem: RunProblem) -> Int {
                switch problem {
                case .noRequest: 0
                case .storeFailed: 1
                default: 2
                }
            }
            var best = (0, Result<RunReview, RunProblem>.failure(.noRequest))
            for await (place, result) in group {
                guard case .failure(let problem) = result else {
                    group.cancelAll()
                    return (named[place], result)
                }
                if case .failure(let before) = best.1, weight(problem) > weight(before) { best = (place, result) }
            }
            return (named[best.0], best.1)
        }
    }

    /// Approve: Touch ID or the passcode, the signature, then the store.
    public func approve() {
        guard case .asking(let review, _) = stage, let server = asking else { return }
        stage = .approving(review)
        let turn = turn
        work = Task {
            do {
                let request = try await review.sign(with: server.keeper)
                // The account was locked meanwhile: what was signed goes nowhere.
                guard turn == self.turn else { return }
                await send(request, for: review, on: server)
            } catch {
                guard turn == self.turn else { return }
                // A key the device let go of shows as none, so it can be made again.
                publicKey = try? self.keeper?.publicKey()
                stage = .asking(review, problem: PeelError.noted(error as? RunProblem == .ranOut ? ranOut(review.link, on: server) : error))
            }
        }
    }

    /// The same signed request once more.
    public func sendAgain(at now: Date = Date()) {
        guard case .unsent(let review, let request, _) = stage, let server = asking else { return }
        // The store would take it, and the server never do it.
        guard review.expires > now else { return refuse(ranOut(review.link, on: server).description) }
        stage = .approving(review)
        work = Task { await send(request, for: review, on: server) }
    }

    /// Why the request on screen can't be approved or sent any more, once its time ended.
    public func ranOut(_ link: RunApprovalLink) -> RunProblem { asking.map { ranOut(link, on: $0) } ?? .ranOut }

    private func ranOut(_ link: RunApprovalLink, on server: RunServer) -> RunProblem {
        unconfirmed.contains("\(server.id)/\(link.server)/\(link.proposal)") ? .ranOutUnconfirmed : .ranOut
    }

    /// To `server` alone, the one it was read from.
    private func send(_ request: SignedRequest, for review: RunReview, on server: RunServer) async {
        let turn = turn, id = "\(server.id)/\(review.id)"
        guard let store = server.reached else { return refuse(RunProblem.noPermission.description) }
        // From here only its answer says it never got there, and that may be what is lost.
        if server.door != nil { unconfirmed.insert(id) }
        do {
            try await store.send(request)
            unconfirmed.remove(id)
            // Only once the store has it: one that never got there can be
            // approved again, and the runner runs an id at most once.
            server.noteApproved(review)
            guard turn == self.turn else { return }
            // The assistant says how it went: nothing left to read here.
            guard isAssistants else { stage = .sent(review); return }
            end(.sent)
            leave(nil)
        } catch {
            if turn == self.turn { stage = .unsent(review, request, problem: PeelError.noted(error)) }
        }
    }

    /// Decline: nothing is signed, and the store is told so.
    public func decline() {
        guard case .asking(let review, _) = stage, let store = asking?.reached else { return }
        end(.declined)
        leave(nil)
        Task { await store.decline(review) }
    }

    /// Close. Not while Touch ID is asking or it is being sent.
    public func dismiss() {
        switch stage {
        case .approving: return
        // Cancelled before it could be read: a no.
        case .reading: end(.declined)
        default: break
        }
        leave(nil)
    }

    /// Why it can't be approved: on screen for a link the person opened, and
    /// for the assistant to tell when it asked.
    private func refuse(_ why: String) {
        guard isAssistants else { return show(.refused(why)) }
        end(.refused(why))
        leave(nil)
    }

    private func leave(_ next: Stage?) {
        switch stage {
        // Signed, or about to be, when the account closed or the person closed it unsent.
        case .approving, .unsent: end(.unsure)
        default: end(.unanswered)
        }
        show(next)
    }

    private func show(_ next: Stage?) {
        turn += 1
        work?.cancel()
        work = nil
        asking = nil
        stage = next
    }

    // MARK: Setting up, with the private server's code

    /// This Peel's approval key, made the first time.
    public func makeKey() throws -> Data {
        guard let keeper else { throw RunProblem.noKey }
        let key = try keeper.make()
        publicKey = key
        return key
    }

    /// Forgets the server `id` and what it let this Peel approve; with
    /// `andKey`, this Peel's approval key too, as no server is left.
    public func remove(_ id: String, andKey: Bool) throws {
        if let server = servers.first(where: { $0.id == id }) {
            try server.forget()
            if asking === server { leave(nil) }
            server.close()
            servers.removeAll { $0 === server }
        }
        guard andKey else { return }
        try keeper?.delete()
        publicKey = nil
    }

    // MARK: Looking closer

    /// The one question on screen, of those the servers have: the one asked
    /// first, so that none takes another's place under the pointer.
    public var look: ServerLooks? {
        servers.map(\.looks).filter { $0.question != nil }.min { $0.question!.shown < $1.question!.shown }
    }

    /// Names what would read the answer to an ask: the app knows the models.
    @ObservationIgnored public var reader: ((LookAsk) -> String?)?

    /// Answers what strut's step asked, of the server it names (`LookDoor`).
    public func answer(_ asked: Data) async -> Data { await reply(asked).data }

    func reply(_ asked: Data) async -> LookReply {
        guard let ask = LookAsk(asked) else { return .failed("bad_input: look is a name, input an object, hours a whole number") }
        do throws(LookProblem) {
            if ask.isList { return await .questions(of: try meant(by: ask.server).map { ($0.name ?? "", $0.reaching) }) }
            return try await theOne(meantBy: ask.server).looks.reply(ask, reader: reader?(ask))
        } catch { return .failed(error.description) }
    }

    /// The servers the assistant means: those that go by `name`, or all when it says none.
    private func meant(by name: String?) throws(LookProblem) -> [RunServer] {
        let all = servers.filter { $0.name != nil }
        guard !all.isEmpty else { throw .away }
        guard let name else { return all }
        let meant = all.filter { $0.name == name }
        guard !meant.isEmpty else { throw LookProblem("There is no server \(TextLine.clean(name, max: 60)). There are: \(names(all)).") }
        return meant
    }

    /// Never a guess: one that is away now may be the one that was meant.
    func theOne(meantBy name: String?) throws(LookProblem) -> RunServer {
        let all = try meant(by: name)
        guard all.count == 1 else { throw LookProblem("Say which server: \(names(all)).") }
        return all[0]
    }

    private func names(_ all: [RunServer]) -> String { all.compactMap(\.name).joined(separator: ", ") }
}
