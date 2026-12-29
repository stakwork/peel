import Foundation
import Observation
import PeelCore

/// One of the person's private servers (docs/server-tunnel.md), as
/// `RunApprovals` knows it: what this Peel may approve there and the way to
/// it. Each has its own, so nothing given for one is ever used on another.
@MainActor @Observable
public final class RunServer: Identifiable {
    public let id: String
    /// What it is called on this Mac; nil until its code was read.
    public var name: String?
    /// What it may approve; nil for nothing.
    public private(set) var store: RunStore?
    /// The assistant looking closer at it, for as long as the person allowed.
    public let looks = ServerLooks()

    /// The server through its tunnel, while there is one.
    @ObservationIgnored public var door: RunStore.Door?
    /// The server was set up from this Mac; nil for one connected with a code.
    @ObservationIgnored public var own: Own?

    @ObservationIgnored private let kept: any SecretItem
    /// This Peel's approval key, the same for every server that gave a code.
    @ObservationIgnored private let approvalKey: any ApprovalKeeper
    /// What is kept could not be read: only Remove writes over it.
    @ObservationIgnored private var unreadable = false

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

    init(id: String, name: String? = nil, kept: any SecretItem, approvalKey: any ApprovalKeeper) {
        (self.id, self.name, self.kept, self.approvalKey) = (id, name, kept, approvalKey)
        do { store = try RunStore.read(kept) } catch {
            unreadable = true
            _ = PeelError.noted(error)
        }
        looks.server = self
    }

    /// Its objects, through its tunnel.
    var reached: RunStore? { (own?.store ?? store)?.through(door) }
    /// The key this Mac signs for it with.
    var keeper: any ApprovalKeeper { own?.keeper ?? approvalKey }

    /// The same, only while the tunnel is there.
    var reaching: RunStore? { door == nil ? nil : reached }

    /// Whether a request for `server` can be this one's. Its own name counts,
    /// not every name its permission has: what is signed for a server goes
    /// to that server alone.
    func answers(to server: String) -> Bool {
        reached?.covers(server: server) == true && (door == nil || door?.server == server)
    }

    /// Whether what this Mac signs for one of the two would be taken by the
    /// other: they go by one name, and so do the organizations that run them.
    /// Not told by the keys that sign for each: this Mac has one key for all,
    /// and what it signs names the organization, not who signed the permission,
    /// which anyone who read it can sign again as an organization of that name.
    public func isMistakable(for server: String, _ approval: String?) -> Bool {
        guard let approval, let key = try? approvalKey.publicKey(), let mine = own?.store ?? store, mine.covers(server: server),
              let other = try? RunStore(approval, server: server, key: key) else { return false }
        return mine.organization == other.organization
    }

    func noteApproved(_ review: RunReview) {
        if var own {
            own.store.noteApproved(review)
            self.own = own
            own.noteApproved(own.store)
        } else if var noted = store {
            noted.noteApproved(review)
            try? keep(noted)
        }
    }

    /// Keeps what its code says may be approved there. A code that says
    /// nothing leaves what the same server gave before, and only that: a
    /// permission may name several, and `before` is the one it was for.
    public func set(_ permission: String?, server: String, before: String? = nil) throws {
        guard let permission else {
            if store != nil, before != server { try keep(nil) }
            return
        }
        guard let key = try approvalKey.publicKey() else { throw RunProblem.noKey }
        try keep(RunStore(permission, server: server, key: key).replacing(store))
    }

    /// Kept first, shown after: what is on screen is what the next launch reads.
    private func keep(_ new: RunStore?) throws {
        guard !unreadable else { throw PeelError(String(localized: "Peel can't read what it keeps for this server. Remove it first.", table: "Shared")) }
        try RunStore.write(new, to: kept)
        store = new
    }

    func forget() throws {
        try kept.delete()
        (store, unreadable) = (nil, false)
    }

    /// Nothing of it stays in memory, and no one is asked any more.
    func close() {
        looks.close()
        (own, door, store) = (nil, nil, nil)
    }
}
