import Foundation
import Observation
import PeelCore

/// Approving what a server is asked to do (docs/strut-run.md), one model
/// for the Mac and the iPhone (`AppModel.runApprovals`): the stores this
/// Peel was set up with, its approval key, and the one request on screen.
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

    /// What the screen shows; nil for no screen.
    public private(set) var stage: Stage?
    public private(set) var stores: [RunStore] = []
    /// This Peel's approval key, as whoever runs a server needs it; nil until made.
    public private(set) var publicKey: Data?
    /// The last thing that went wrong in the settings, in words.
    public private(set) var problem: String?

    /// A link opened before the account was.
    @ObservationIgnored private var waiting: URL?
    @ObservationIgnored private var kept: (any SecretItem)?
    @ObservationIgnored private var keeper: (any ApprovalKeeper)?
    @ObservationIgnored private var allowsLoopback = false
    /// The kept stores could not be read: never written over by a new list.
    @ObservationIgnored private var unreadable = false
    @ObservationIgnored private var work: Task<Void, Never>?
    /// Counts what is on screen: an answer for one that is gone is dropped.
    @ObservationIgnored private var turn = 0

    /// The server set up from this Mac, while Peel's own tunnel to it runs.
    private var own: Own?
    /// The request on screen is that server's: found again by this, since the
    /// tunnel's port is another one each time.
    @ObservationIgnored private var isOwn = false

    public init() {}

    /// The person's own server (docs/server-setup.md): its objects through the
    /// tunnel, the key it obeys, and who keeps what was approved. Only Peel
    /// itself puts one here; a link that names its port picks it, as it does any other.
    public struct Own {
        var store: RunStore
        let keeper: any ApprovalKeeper
        let noteApproved: @MainActor (RunStore) -> Void

        public init(store: RunStore, keeper: any ApprovalKeeper, noteApproved: @escaping @MainActor (RunStore) -> Void) {
            (self.store, self.keeper, self.noteApproved) = (store, keeper, noteApproved)
        }
    }

    /// The tunnel to it opened, with what is approved there; nil once it closed.
    public func use(own: Own?) { self.own = own }

    /// What may be approved on it, for Account › Approvals.
    public var ownPermission: RunStore.Permission? { own?.store.permission }

    /// The store the request on screen came from, as it is reached now.
    private func store(of review: RunReview) -> RunStore? {
        isOwn ? own?.store : stores.first { $0.url == review.link.store }
    }

    func open(_ profile: Profile) {
        open(kept: profile.runStores, keeper: profile.approvalKey, allowsLoopback: profile.kind == .development)
    }

    func open(kept: any SecretItem, keeper: any ApprovalKeeper, allowsLoopback: Bool) {
        self.kept = kept
        self.keeper = keeper
        self.allowsLoopback = allowsLoopback
        let couldNot = String(localized: "read your approvals", table: "Shared")
        unreadable = false
        do { publicKey = try keeper.publicKey() } catch { problem = PeelError.noted(error, couldNot: couldNot) }
        do { stores = try RunStore.read(kept) } catch {
            unreadable = true
            problem = PeelError.noted(error, couldNot: couldNot)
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
        (stores, publicKey, problem) = ([], nil, nil)
        (kept, keeper) = (nil, nil)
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
        // A store that was not set up here is never asked anything.
        let mine = own.flatMap { $0.store.url == link.store ? $0 : nil }
        guard let store = mine?.store ?? stores.first(where: { $0.url == link.store }) else {
            let host = TextLine.clean(Seller.host(of: link.store) ?? "", max: 80)
            return leave(.refused(RunProblem.unknownStore(host).description))
        }
        leave(.reading(link))
        isOwn = mine != nil
        let (turn, key) = (turn, mine == nil ? publicKey : try? mine?.keeper.publicKey())
        work = Task {
            do {
                let review = try await store.review(link, key: key)
                if turn == self.turn { stage = .asking(review, problem: nil) }
            } catch {
                if turn == self.turn { stage = .refused(PeelError.noted(error)) }
            }
        }
    }

    /// Approve: Touch ID or the passcode, the signature, then the store.
    public func approve() {
        guard case .asking(let review, _) = stage else { return }
        guard let keeper = isOwn ? own?.keeper : keeper else {
            // The tunnel to the server is away for now.
            if isOwn { stage = .asking(review, problem: ServerProblem.failed.description) }
            return
        }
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
                stage = .asking(review, problem: PeelError.noted(error))
            }
        }
    }

    /// The same signed request once more.
    public func sendAgain() {
        guard case .unsent(let review, let request, _) = stage else { return }
        stage = .approving(review)
        work = Task { await send(request, for: review) }
    }

    private func send(_ request: SignedRequest, for review: RunReview) async {
        let turn = turn
        guard let store = store(of: review) else {
            // Its tunnel is away for a moment.
            if isOwn {
                stage = .unsent(review, request, problem: ServerProblem.failed.description)
                return
            }
            return leave(.refused(RunProblem.noPermission.description))
        }
        do {
            try await store.send(request)
            // Only once the store has it: one that never got there can be
            // approved again, and the runner runs an id at most once.
            if isOwn {
                own?.store.noteApproved(review)
                if let own { own.noteApproved(own.store) }
            } else {
                try? change { stores in
                    if let index = stores.firstIndex(where: { $0.url == store.url }) { stores[index].noteApproved(review) }
                }
            }
            if turn == self.turn { stage = .sent(review) }
        } catch {
            if turn == self.turn { stage = .unsent(review, request, problem: PeelError.noted(error)) }
        }
    }

    /// Decline: nothing is signed, and the store is told so.
    public func decline() {
        guard case .asking(let review, _) = stage, let store = store(of: review) else { return leave(nil) }
        leave(nil)
        Task { await store.decline(review) }
    }

    /// Close. Not while Touch ID is asking or it is being sent.
    public func dismiss() {
        if case .approving = stage { return }
        leave(nil)
    }

    private func leave(_ next: Stage?) {
        turn += 1
        work?.cancel()
        work = nil
        stage = next
    }

    // MARK: Setting up

    /// A form was left: what went wrong in it goes with it.
    public func clearProblem() { problem = nil }

    public func makeKey() {
        guard let keeper else { return }
        attempt(String(localized: "create your approval key", table: "Shared")) { publicKey = try keeper.make() }
    }

    /// Adds the server whoever runs it described in `text`. False, with
    /// `problem`, when it does not read as one.
    public func add(setup text: String) -> Bool {
        guard let store = RunStore(setup: text, allowsLoopback: allowsLoopback) else {
            problem = String(localized: "Peel can't use that setup. Copy all of it, as it was given to you.", table: "Shared")
            return false
        }
        guard !stores.contains(where: { $0.url == store.url }) else {
            problem = String(localized: "\(store.host) is already here. Remove it first to set it up again.", table: "Shared")
            return false
        }
        return attempt(String(localized: "add the server", table: "Shared")) { try change { $0.append(store) } }
    }

    /// Adds the permission in `text` to `store`. False, with `problem`, when it does not hold.
    public func add(permission text: String, to store: RunStore) -> Bool {
        do {
            guard let publicKey else { throw RunProblem.noKey }
            try change { stores in
                guard let index = stores.firstIndex(where: { $0.url == store.url }) else { return }
                try stores[index].add(permission: text, key: publicKey)
            }
            problem = nil
            return true
        } catch {
            problem = PeelError.noted(error)
            return false
        }
    }

    public func remove(_ store: RunStore) {
        attempt(String(localized: "remove the server", table: "Shared")) { try change { $0.removeAll { $0.url == store.url } } }
    }

    @discardableResult private func attempt(_ what: String, _ body: () throws -> Void) -> Bool {
        do {
            try body()
            problem = nil
            return true
        } catch {
            problem = PeelError.noted(error, couldNot: what)
            return false
        }
    }

    /// Kept first, shown after: what is on screen is what the next launch reads.
    private func change(_ body: (inout [RunStore]) throws -> Void) throws {
        guard let kept, !unreadable else { throw PeelError(String(localized: "Peel can't read the servers it keeps.", table: "Shared")) }
        var changed = stores
        try body(&changed)
        try RunStore.write(changed, to: kept)
        stores = changed
    }
}
