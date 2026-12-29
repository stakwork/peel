import Foundation
import Observation
import PeelCore

/// Approving what a server is asked to do (docs/strut-run.md), one model
/// for the Mac and the iPhone (`AppModel.runApprovals`): what this Peel may
/// approve on the person's private server, its approval key, and the one
/// request on screen.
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
    /// What it may approve; nil for nothing.
    public private(set) var store: RunStore?
    /// This Peel's approval key, as whoever runs the server needs it; nil until made.
    private(set) var publicKey: Data?

    /// The person's private server through its tunnel, while there is one.
    @ObservationIgnored public var door: RunStore.Door?

    /// A link opened before the account was.
    @ObservationIgnored private var waiting: URL?
    @ObservationIgnored private var kept: (any SecretItem)?
    @ObservationIgnored private var keeper: (any ApprovalKeeper)?
    /// What is kept could not be read: only Remove writes over it.
    @ObservationIgnored private var unreadable = false
    @ObservationIgnored private var work: Task<Void, Never>?
    /// The assistant, waiting for the request it put on screen (`ask`).
    private var asker: CheckedContinuation<Ending, Never>?
    /// The request on screen is there because the assistant asked, and not for a link the person opened.
    public var isAssistants: Bool { asker != nil }
    /// Counts what is on screen: an answer for one that is gone is dropped.
    @ObservationIgnored private var turn = 0

    /// Approved and sent, with no answer yet: the server may have done them. By
    /// id alone, so they outlast a lock; not a quit.
    @ObservationIgnored private var unconfirmed: Set<String> = []

    /// The server set up from this Mac; nil for one connected with a code, or none.
    @ObservationIgnored public var own: Own?

    public init() {}

    /// A server set up from this Mac (docs/server-setup.md): what is approved
    /// there, the key it obeys, and who keeps what was. In place of `store`,
    /// which came with a code. Only Peel itself puts one here.
    public struct Own {
        var store: RunStore
        let keeper: any ApprovalKeeper
        let noteApproved: @MainActor (RunStore) -> Void

        public init(store: RunStore, keeper: any ApprovalKeeper, noteApproved: @escaping @MainActor (RunStore) -> Void) {
            (self.store, self.keeper, self.noteApproved) = (store, keeper, noteApproved)
        }
    }

    /// The one server's objects, through its tunnel.
    private var reached: RunStore? { (own?.store ?? store)?.through(door) }

    /// The server while its tunnel is there, and the key this Mac signs for it with.
    var reaching: (store: RunStore, keeper: any ApprovalKeeper)? {
        guard door != nil, let store = reached, let keeper = own?.keeper ?? keeper else { return nil }
        return (store, keeper)
    }

    func open(_ profile: Profile) {
        // A link may be waiting already: a server set up here is known before
        // the tunnel to it is there, which brings its owner's own.
        if let setup = try? ServerSetup.read(profile.serverSetup), setup.ends != nil {
            own = Own(store: setup.store(through: nil), keeper: profile.serverOwner) { _ in }
        }
        open(kept: profile.runStores, keeper: profile.approvalKey)
    }

    func open(kept: any SecretItem, keeper: any ApprovalKeeper) {
        self.kept = kept
        self.keeper = keeper
        unreadable = false
        do { publicKey = try keeper.publicKey() } catch { _ = PeelError.noted(error) }
        do { store = try RunStore.read(kept) } catch {
            unreadable = true
            _ = PeelError.noted(error)
        }
        if let link = waiting {
            waiting = nil
            take(link)
        }
    }

    /// The account closed: nothing of it stays on screen or in memory.
    func close() {
        leave(nil)
        own = nil
        (store, publicKey) = (nil, nil)
        (kept, keeper) = (nil, nil)
        door = nil
    }

    // MARK: The request

    /// A `peel://strut-run/…` link. Any page can open one, so while a
    /// request is on screen another never takes its place under the pointer.
    public func take(_ url: URL) {
        guard kept != nil else { waiting = url; return }
        switch stage {
        case nil, .sent, .refused: break
        default: return
        }
        guard let link = RunApprovalLink(peelLink: url) else {
            return leave(.refused(String(localized: "That approval link doesn't work.", table: "Shared")))
        }
        read(link)
    }

    /// Puts the assistant's request on screen as `take` does one of a link, and
    /// says how it ended. Only its caller sees to it that nothing else is there.
    func ask(_ draft: RunDraft) async -> Ending {
        guard kept != nil, stage == nil else { return .unanswered }
        // The isolation named, as in `ServerLooks.decide`.
        return await withCheckedContinuation(isolation: MainActor.shared) {
            asker = $0
            read(draft.link, draft)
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

    private func read(_ link: RunApprovalLink, _ draft: RunDraft? = nil) {
        guard let store = reached else { return refuse(RunProblem.noPermission.description) }
        show(.reading(link))
        let (turn, key) = (turn, own == nil ? publicKey : try? own?.keeper.publicKey())
        work = Task {
            do {
                let review = try await store.review(link, key: key, draft: draft)
                if turn == self.turn { stage = .asking(review, problem: nil) }
            } catch {
                if turn == self.turn { refuse(PeelError.noted(error as? RunProblem == .ranOut ? ranOut(link) : error)) }
            }
        }
    }

    /// Approve: Touch ID or the passcode, the signature, then the store.
    public func approve() {
        guard case .asking(let review, _) = stage else { return }
        guard let keeper = own?.keeper ?? keeper else { return }
        stage = .approving(review)
        let turn = turn
        work = Task {
            do {
                let request = try await review.sign(with: keeper)
                // The account was locked meanwhile: what was signed goes nowhere.
                guard turn == self.turn else { return }
                await send(request, for: review)
            } catch {
                guard turn == self.turn else { return }
                // A key the device let go of shows as none, so it can be made again.
                publicKey = try? self.keeper?.publicKey()
                stage = .asking(review, problem: PeelError.noted(error as? RunProblem == .ranOut ? ranOut(review.link) : error))
            }
        }
    }

    /// The same signed request once more.
    public func sendAgain(at now: Date = Date()) {
        guard case .unsent(let review, let request, _) = stage else { return }
        // The store would take it, and the server never do it.
        guard review.expires > now else { return refuse(ranOut(review.link).description) }
        stage = .approving(review)
        work = Task { await send(request, for: review) }
    }

    /// Why the request of `link` can't be approved or sent any more, once its time ended.
    public func ranOut(_ link: RunApprovalLink) -> RunProblem {
        unconfirmed.contains("\(link.server)/\(link.proposal)") ? .ranOutUnconfirmed : .ranOut
    }

    private func send(_ request: SignedRequest, for review: RunReview) async {
        let turn = turn
        guard let store = reached else { return refuse(RunProblem.noPermission.description) }
        // From here only its answer says it never got there, and that may be what is lost.
        if door != nil { unconfirmed.insert(review.id) }
        do {
            try await store.send(request)
            unconfirmed.remove(review.id)
            // Only once the store has it: one that never got there can be
            // approved again, and the runner runs an id at most once.
            if own != nil {
                own?.store.noteApproved(review)
                if let own { own.noteApproved(own.store) }
            } else if var noted = self.store {
                noted.noteApproved(review)
                try? keep(noted)
            }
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
        guard case .asking(let review, _) = stage, let store = reached else { return }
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

    /// Keeps what `server`'s code says may be approved there. A code that says
    /// nothing leaves what that server gave before, and only that.
    public func set(_ permission: String?, server: String) throws {
        guard let permission else {
            if let store, !store.covers(server: server) { try keep(nil) }
            return
        }
        guard let publicKey else { throw RunProblem.noKey }
        try keep(RunStore(permission, server: server, key: publicKey).replacing(store))
    }

    /// Forgets the permission and the key it was for.
    public func remove() throws {
        guard let kept, let keeper else { return }
        try kept.delete()
        try keeper.delete()
        (store, publicKey, unreadable) = (nil, nil, false)
    }

    /// Kept first, shown after: what is on screen is what the next launch reads.
    private func keep(_ new: RunStore?) throws {
        guard let kept, !unreadable else { throw PeelError(String(localized: "Peel can't read what it keeps for this server. Remove it first.", table: "Shared")) }
        try RunStore.write(new, to: kept)
        store = new
    }
}
