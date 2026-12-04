import Foundation
import Observation
import PeelCore

/// The proposals Peel shows cards for (`ProposalRecord`, docs/agent-on-strut.md,
/// "Built: proposal cards"; `AppModel.proposals`): Peel's own strut's, which the
/// bridge brings to the Mac as `approve` device requests and the Mac reads
/// from its strut's record (`readLocal`, kept here by `DeviceActions`
/// through `keep`), and the person's own on each Stadeum workspace's strut
/// and each box linked here (`boxes`, docs/box-proposals.md), read with the
/// person token Peel holds there and decided with it here (`decide`), and
/// those Jamie's posts in a tribe name (`noticed`,
/// docs/hive-tribes.md, "Proposals in a tribe"), whose state comes from the
/// tribe's posts (and, for a post that sent a stub, from the workspace's or
/// the box's strut, read at a few moments: `fillCard`). A workspace's the
/// tribe's owner answers by a reply to the post (`answerInTribe`, through
/// `sendReply`); a box's, the person strut's record names decides on the box
/// itself. Each is kept as last
/// read (`Storage.keepProposal`), so a restart draws the cards as they
/// stood before the next read. No one pushes a change, so this polls: the
/// workspaces' and boxes' pending lists while Peel is in front (the Mac
/// only, `listsPending`: the iPhone draws a tribe's cards alone), every open record
/// after an answer until it is over, and once more when Peel comes to the
/// front or a hand-off to a workspace went through (that is when the
/// workspace is most likely to propose something).
@MainActor @Observable
public final class ProposalWatch {
    /// Every proposal kept, by where it is and its id.
    public private(set) var kept: [ProposalKey: KeptProposal] = [:]
    /// What the last read or decision said that the record does not, one
    /// line a card shows: strut's words on a decision it would not take,
    /// why Peel gave up on one.
    public private(set) var notes: [ProposalKey: String] = [:]
    /// Decisions on a workspace's or a box's strut under way, and which way (true: accept).
    public private(set) var deciding: [ProposalKey: Bool] = [:]
    /// The workspaces and boxes whose strut did not answer the last read.
    public private(set) var unreachable: Set<ProposalSource> = []
    /// Cards on a tribe's post whose stub the workspace's or box's strut did
    /// not fill at the last read: it would not show this person the record
    /// (404, 403), did not answer, or (a box's) gave one its post's
    /// conversation did not make. Each stays the post's title (`tribeNote`).
    private var unreadHere: Set<ProposalKey> = []
    /// The workspaces and boxes whose strut refused the person's token at the
    /// last read, with what to do.
    public private(set) var refused: [ProposalSource: String] = [:]
    /// The cards drawn at the end of the agent chat, oldest first: a paired
    /// workspace's or a linked box's open proposals, and those over for less
    /// than `shownAfterOver`, each with what its card shows beside the record.
    public private(set) var orgCards: [OrgCard] = []

    /// How Peel's own strut's record is read, installed by the Mac
    /// (`DeviceCards`); nil on a device with no strut, whose own cards are
    /// then only as last kept.
    @ObservationIgnored public var readLocal: (@Sendable (String) async throws -> ProposalRead)?
    /// The workspaces and the person's actor on them, from the account's
    /// Stadeum pairing (`AppModel`); a test's or the offscreen driver's stand-in.
    @ObservationIgnored public var orgs: @MainActor () -> (peers: [StadeumPeer], actor: String?) = { ([], nil) }
    /// The boxes linked here (`AppModel.boxes`), whose proposals are read and
    /// decided as their member, only at a kept link's own address.
    @ObservationIgnored public var boxes: Boxes?
    /// Whether this device draws the cards at the end of the agent chat and
    /// so reads the workspaces' and boxes' pending lists: the Mac; the
    /// iPhone has none (docs/box-proposals.md, D6) and keeps a tribe's cards
    /// alone. Set once, as `AppModel` is made.
    @ObservationIgnored public var listsPending = true
    /// How the tribe's owner answers a proposal on Jamie's post: a reply in
    /// the tribe to that post with the card's own word (`text`, then the
    /// tribe and the post's uuid), installed by `AppModel`; nil on a device
    /// that sends none.
    @ObservationIgnored public var sendReply: (@MainActor (String, String, String) async throws -> Void)?
    /// Whether a chat is a tribe, from the account (`AppModel`): strut's
    /// entries count only on a tribe's posts.
    @ObservationIgnored public var isTribe: @MainActor (String) -> Bool = { _ in false }
    /// Whether Peel is in front: the workspaces are listed often then, seldom otherwise.
    @ObservationIgnored var inFront: @MainActor () -> Bool = { true }
    @ObservationIgnored var now: @MainActor () -> Date = { Date() }

    @ObservationIgnored private var storage: Storage?
    @ObservationIgnored private var byRequest: [String: ProposalKey] = [:]
    /// When each open record is read again by itself; none for one the list covers or that is over.
    @ObservationIgnored private var due: [ProposalKey: Date] = [:]
    /// Reads of a record since its card was answered here, which pace the reads after it.
    @ObservationIgnored private var reads: [ProposalKey: Int] = [:]
    /// Reads of a record that got no answer in a row, for the backoff.
    @ObservationIgnored private var failures: [ProposalKey: Int] = [:]
    /// The writes to the store, off the main actor, each after the one
    /// before (its tail): what is read back is never older than what was
    /// written, and a reopen reads after every write.
    @ObservationIgnored private var writes: Task<Void, Never>?
    @ObservationIgnored private var listedAt = Date.distantPast
    @ObservationIgnored private var listSoon = false
    /// Until when the workspaces are listed often: a hand-off just went through.
    @ObservationIgnored private var burstUntil = Date.distantPast
    /// Workspaces whose strut listed other people's proposals: one from
    /// before strut#404, whose gate refuses a person's decide.
    @ObservationIgnored private var oldStruts: Set<ProposalSource> = []
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var nap: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    /// How often the workspaces' pending lists are read while Peel is in front, and behind.
    static let listEvery: TimeInterval = 45
    static let listEveryBehind: TimeInterval = 300
    /// After a hand-off went through: often, for a while.
    static let listBurst: TimeInterval = 15
    static let burstFor: TimeInterval = 90
    /// An open card not yet answered here: a decision made elsewhere (strut's UI) shows within this.
    static let reReadEvery: TimeInterval = 30
    /// An accepted proposal: its step runs.
    static let runningEvery: TimeInterval = 5
    /// After an answer here, until the bridge's decide lands on the record; then every `reReadAfter`.
    static let answeredSteps: [TimeInterval] = [2, 4, 8, 15, 30]
    static let reReadAfter: TimeInterval = 10
    /// How long a workspace's card stays at the end of the chat once over.
    public static let shownAfterOver: TimeInterval = 10 * 60
    /// How long a workspace's proposal that is over is kept at all.
    static let keptAfterOver: TimeInterval = 7 * 24 * 3600
    /// Reads of a workspace's record with no answer in a row after which Peel gives up on it.
    static let givenUpAfter = 5

    public init() {}

    // MARK: - Open and close

    /// The account opened: what was kept (read after every write still on
    /// its way, so a close and reopen sees the latest), the tribes' posts
    /// that name proposals (taken up as any arrival: a post that came while
    /// nothing watched, to another process on the profile or before this
    /// build, is a card all the same), and the watch. A record kept
    /// meanwhile (a card asked as the account opens) is newer than the
    /// store's and stays.
    public func open(_ storage: Storage) async {
        close()
        self.storage = storage
        let generation = generation
        let now = now()
        let cutoff = now.addingTimeInterval(-Self.keptAfterOver)
        let tail = writes
        let (loaded, posts) = await Task.detached {
            await tail?.value
            try? storage.forgetOrgProposals(endedBefore: cutoff)
            let loaded = (try? storage.proposals()) ?? []
            // The tribes' posts stored since the last look, those naming a proposal.
            var posts: [Message] = []
            if let since = try? storage.proposalPostsScanned(), let scan = try? storage.proposalPosts(after: since) {
                posts = scan.posts.filter { $0.strutProposals != nil }
                try? storage.setProposalPostsScanned(scan.upTo)
            }
            return (loaded, posts)
        }.value
        guard generation == self.generation, self.storage === storage else { return }
        for proposal in loaded where proposal.source == .local || !proposal.fromStrut || (proposal.ending?.at ?? now) >= cutoff {
            guard kept[proposal.key] == nil else { continue }
            kept[proposal.key] = proposal
            if let request = proposal.request { byRequest[request] = proposal.key }
            schedule(proposal, at: now)
        }
        for post in posts { takeUp(post) }
        listSoon = true
        refreshCards(at: now)
        loop = Task { await run(generation) }
    }

    /// The account closed: nothing kept here (the store has it), nothing read.
    public func close() {
        generation += 1
        loop?.cancel()
        loop = nil
        nap?.cancel()
        nap = nil
        storage = nil
        kept = [:]
        byRequest = [:]
        due = [:]
        reads = [:]
        failures = [:]
        notes = [:]
        deciding = [:]
        unreachable = []
        unreadHere = []
        refused = [:]
        oldStruts = []
        orgCards = []
        listedAt = .distantPast
        listSoon = false
        burstUntil = .distantPast
    }

    // MARK: - What is kept

    /// Keeps `record` as read now: Peel's own strut's, for the device
    /// request whose card it is (`request`, running out at `notAfter`), or a
    /// workspace's. A record read before is replaced (`KeptProposal.updated`);
    /// the request and its expiry stay once given.
    public func keep(_ record: ProposalRecord, source: ProposalSource, request: String? = nil, notAfter: Int64? = nil) {
        let now = now()
        let key = ProposalKey(source: source, id: record.id)
        var current = kept[key]
        // One on a tribe's post stands by the tribe's posts alone (`fromStrut`); but
        // a box's post naming one of the person's own (another thread's) gives way to its list.
        if let onPost = current, !onPost.fromStrut {
            guard case .box = source, !onPost.carries(record) else { return }
            current = nil
        }
        var proposal = current?.updated(with: record, at: now)
            ?? KeptProposal(source: source, record: record, request: request, notAfter: notAfter, readAt: now)
        if proposal.request == nil, let request { proposal.request = request }
        if proposal.notAfter == nil, let notAfter { proposal.notAfter = notAfter }
        store(proposal, at: now)
    }

    /// The proposal whose card device request `request` is, as last read.
    public func kept(request: String) -> KeptProposal? {
        byRequest[request].flatMap { kept[$0] }
    }

    /// A workspace or a box by name, for its cards (a box's short name,
    /// `BoxLink.title`); nil for Peel's own strut.
    public func orgName(_ source: ProposalSource) -> String? {
        switch source {
        case .local: nil
        case .org(let id): peer(id)?.name ?? "@" + StadeumPeer.name(label: nil, id: id)
        case .box(let url): boxes?.link(at: url)?.title ?? BoxLink.title(of: url)
        }
    }

    /// The line under a card on a tribe's post: what the last answer said
    /// (`notes`), else, for one still the post's stub that cannot be read
    /// here (this Peel is not paired with the workspace, or its strut would
    /// not show this person the record, or did not answer), that its card
    /// opens for the workspace's members. Never that it is gone: a 404 from
    /// a stub says only who may read it. A box's not linked here says so by
    /// its host (#637's line); one linked but not read stays the post's title.
    public func tribeNote(_ key: ProposalKey) -> String? {
        if let note = notes[key] { return note }
        guard let proposal = kept[key], proposal.cardFromStrut, proposal.record.isStub else { return nil }
        switch key.source {
        case .local:
            return nil
        case .org(let id):
            guard peer(id) == nil || unreadHere.contains(key) else { return nil }
            return String(localized: "This card opens for members of \(orgName(key.source) ?? id).", table: "Shared")
        case .box(let url):
            return boxes?.link(at: url) == nil ? BoxLink.notLinked(url) : nil
        }
    }

    /// Who answers the card on a tribe's post (`KeptProposal.tribeDecider`):
    /// the person strut's record says its turn ran as, by this person's
    /// actor on its workspace; with none read, the tribe's owner. On a box,
    /// only the person whose link there is the record's actor (`boxDecider`).
    public func tribeDecider(_ key: ProposalKey) -> TribeDecider {
        if case .box(let url) = key.source {
            return kept[key]?.boxDecider(actor: boxes?.link(at: url)?.actor) ?? .notHere
        }
        return kept[key]?.tribeDecider(actor: orgs().actor) ?? .owner
    }

    /// Under a card only an admin accepts (`ProposalRecord.onlyAdminAccepts`),
    /// where Peel decides with the person's own token (a workspace's at the
    /// end of the agent chat, a box's anywhere): why it offers Reject alone
    /// (docs/box-proposals.md, D5). Nil for any other card, which a reply,
    /// Hive or Peel's own strut decides.
    public func onlyAdminAccepts(_ key: ProposalKey) -> String? {
        guard let proposal = kept[key], proposal.record.onlyAdminAccepts, decidesWithToken(proposal) else { return nil }
        return Self.adminOnly(orgName(key.source) ?? "")
    }

    /// Where a card is from (`org`, a workspace's or a box's name; none for
    /// Peel's own strut) and its step, under its title: "From peel · app/grant".
    public static func origin(org: String?, step: String) -> String {
        [org.map { String(localized: "From \($0)", table: "Shared") }, step].compactMap { $0 }.joined(separator: " · ")
    }

    static func adminOnly(_ name: String) -> String {
        String(localized: "Only an admin of \(name) can accept this.", table: "Shared")
    }

    /// Whether Peel decides `proposal` with the person's own token (`decide`):
    /// a workspace's from its list, and a box's, on a tribe's post or listed.
    private func decidesWithToken(_ proposal: KeptProposal) -> Bool {
        switch proposal.source {
        case .local: false
        case .org: proposal.fromStrut
        case .box: true
        }
    }

    /// A card on a tribe's post was opened: one still the post's stub is
    /// read from the workspace's strut now (`fillCard`).
    public func opened(_ key: ProposalKey) {
        guard kept[key]?.record.isStub == true else { return }
        readCard(key)
    }

    /// The Mac answered a card of Peel's own strut: the bridge tells strut
    /// within seconds, so the record is read soon and often until it moves.
    public func answered(request: String) {
        guard let key = byRequest[request], var proposal = kept[key], !proposal.isOver else { return }
        let now = now()
        proposal.answeredAt = now
        reads[key] = 0
        store(proposal, at: now)
        due[key] = now.addingTimeInterval(Self.answeredSteps[0])
        wake()
    }

    /// Peel came to the front: the workspaces are listed now.
    public func cameToFront() {
        listSoon = true
        wake()
    }

    // MARK: - In a tribe

    /// A post in a tribe arrived (live, or from history): what it says of
    /// strut's proposals is kept (`Message.strutProposals`). A post that
    /// made one gives the card, dated as the post is, under that post (a
    /// stub's read from the workspace's strut, `fillCard`); a
    /// reply saying how one ended moves it, only from the member who posted
    /// the card, in its thread (any member can write the field, as with a
    /// deliverable: a stranger's word never ends a card, and one that came
    /// before the post gives way to it), and a card that came as a stub is
    /// read again for the decision and the result. Nothing outside a tribe, nothing
    /// from your own posts (your reply is `answered(byOwn:)`).
    public func noticed(_ message: Message) {
        guard isTribe(message.chat) else { return }
        takeUp(message)
    }

    /// `noticed` for a post known to be a tribe's: the look as the watch
    /// opens reads only the tribes' rows (`Storage.proposalPosts(after:)`),
    /// before the account has listed its tribes.
    private func takeUp(_ message: Message) {
        guard storage != nil, !message.fromMe, !message.deleted, let uuid = message.uuid,
              let proposals = message.strutProposals else { return }
        let now = now()
        let date = message.date
        let source = proposals.source
        let poster = message.senderAlias
        let thread = message.threadRoot
        for record in proposals.proposed {
            let key = ProposalKey(source: source, id: record.id)
            let post = TribePost(tribe: message.chat, uuid: uuid, poster: poster, thread: thread == uuid ? nil : thread,
                                 conversation: proposals.conversation)
            let current = kept[key]
            // Another post claiming the same proposal is not its card: the first keeps it.
            if let on = current?.post, on.uuid != uuid { continue }
            // One a box listed (the person's own threads there) is no post's card but the one its conversation made.
            if let current, current.fromStrut, !post.carries(current.record, from: source) { continue }
            var proposal: KeptProposal
            if let current, current.post?.poster ?? poster == poster {
                // strut's listing of it (the owner's), or this post again.
                proposal = current
                proposal.take(carrier: record, on: post, at: date)
            } else {
                // New; or known only by someone else's reply in its thread, which was not its member's word.
                proposal = KeptProposal(source: source, record: record, readAt: date, post: post)
            }
            store(proposal, at: now)
            // A copy of the post coming round again reads nothing strut already answered here.
            if proposal.record.isStub, !proposal.isOver, !unreadHere.contains(key), failures[key] == nil { readCard(key) }
        }
        // Only a reply by the member who posted the card (by alias, which the tribes
        // server keeps unique while they are in the tribe), in that post's thread, ends it:
        // the mention's, when the post replies to one (Jamie's outcome replies to the mention too).
        guard thread != uuid, let poster else { return }
        for record in proposals.outcomes {
            let key = ProposalKey(source: source, id: record.id)
            var proposal: KeptProposal
            if let current = kept[key] {
                guard let post = current.post, post.tribe == message.chat, post.threadRoot == thread, post.poster == poster else { continue }
                proposal = current
                proposal.take(outcome: record, at: date)
                store(proposal, at: now)
                readCard(key)
            } else {
                // Before its post: whether that sends a stub is not known yet.
                proposal = KeptProposal(source: source, record: record, readAt: date,
                                        post: TribePost(tribe: message.chat, uuid: thread, poster: poster))
                store(proposal, at: now)
            }
        }
    }

    /// Your own reply to a post, or in the thread it starts, as any message
    /// of yours arrives (sent here, or from your other device): with a
    /// card's own word on an open proposal of that post, it is your answer
    /// to it, dated as the reply is. A post in the mention's thread is
    /// answered by a reply to it alone, as Hive decides the post a reply
    /// names: the thread holds the turn's other posts and their proposals.
    public func answered(byOwn message: Message) {
        guard storage != nil, message.fromMe, !message.deleted, message.type == MessageType.text, let uuid = message.uuid,
              isTribe(message.chat) else { return }
        let thread = message.threadRoot
        let word = message.content?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard thread != uuid, !word.isEmpty else { return }
        let now = now()
        for proposal in kept.values
        where proposal.post.map({ $0.tribe == message.chat && (message.replyUUID == $0.uuid || thread == $0.uuid) }) == true
            && !proposal.isOver && proposal.record.status == .pending {
            let card = proposal.record.shownCard
            let accept: Bool
            if word == card.accept { accept = true } else if word == card.reject { accept = false } else { continue }
            guard proposal.answeredAt.map({ message.date > $0 }) ?? true else { continue }
            var answered = proposal
            answered.answeredAt = message.date
            answered.answer = accept
            store(answered, at: now)
        }
    }

    /// The tribe's owner answers the proposal on Jamie's post: a reply to
    /// that post with the card's own word (Hive reads it and decides on the
    /// workspace's strut as the owner; the outcome comes back as a reply
    /// for everyone). A box's is decided on the box instead (`decide`). The reply, arriving like any message of yours, is the
    /// answer (`answered(byOwn:)`), so the card says so until Jamie's word,
    /// or offers the buttons again after a while
    /// (`KeptProposal.answerPatience`). One at a time per card; a reply
    /// that could not go is said on the card. `message`, the post, is taken
    /// up first when the watch has not got it.
    public func answerInTribe(_ key: ProposalKey, accept: Bool, on message: Message? = nil) async {
        if kept[key] == nil, let message { noticed(message) }
        guard let proposal = kept[key], let post = proposal.post, !proposal.isOver, proposal.record.status == .pending else { return }
        // A box's: decided on the box with the person's own token, in every
        // tribe, never by a reply (docs/box-proposals.md, D1).
        if case .box = key.source { return await decide(key, accept: accept) }
        guard let sendReply else { return }
        let card = proposal.record.shownCard
        await deciding(key, accept: accept) {
            try await sendReply(accept ? card.accept : card.reject, post.tribe, post.uuid)
        } failed: { error in
            PeelError.noted(error, couldNot: String(localized: "send your answer", table: "Shared"))
        }
    }

    /// One decision under way on `key`, which way, with its note cleared
    /// first and the cards refreshed around it; what `work` throws is said
    /// on the card in `failed`'s words. Returns whether it went, on this
    /// account still.
    @discardableResult
    private func deciding(_ key: ProposalKey, accept: Bool, _ work: () async throws -> Void,
                          failed: (any Error) -> String) async -> Bool {
        guard deciding[key] == nil else { return false }
        deciding[key] = accept
        if notes[key] != nil { notes[key] = nil }
        refreshCards(at: now())
        let generation = generation
        defer {
            deciding[key] = nil
            refreshCards(at: now())
        }
        do {
            try await work()
        } catch {
            if generation == self.generation { notes[key] = failed(error) }
            return false
        }
        return generation == self.generation
    }

    private func peer(_ id: String) -> StadeumPeer? {
        orgs().peers.first { $0.id == id }
    }

    /// strut's proposals on `source` as the person, with their token where it
    /// is: a paired workspace's, or a box linked here (at the kept link's own
    /// address, `Boxes.proposals(on:_:)`); nil for Peel's own strut, a
    /// workspace not paired and a box not linked, which are never asked.
    private func remote(_ source: ProposalSource) -> Remote? {
        switch source {
        case .local: nil
        case .org(let id): peer(id).map(Remote.org)
        case .box(let url): boxes.flatMap { $0.link(at: url) == nil ? nil : .box(url, $0) }
        }
    }

    /// How a record of `source` is read now: Peel's own strut's
    /// (`readLocal`), else on its `remote`; nil where this Peel reads none.
    private func reader(_ source: ProposalSource) -> (@MainActor (String) async throws -> ProposalRead)? {
        if source == .local { return readLocal }
        guard let remote = remote(source) else { return nil }
        return { id in try await remote.call { try await $0.proposal(id) } }
    }

    /// Keeps `proposal` in memory and, off the main actor, in the store;
    /// sets its next read; and, for a hand-off just gone through, lists the
    /// workspaces often for a while. One read again and the same but for
    /// when is only given its next read.
    private func store(_ proposal: KeptProposal, at now: Date) {
        let key = proposal.key
        let before = kept[key]
        var unchanged = false
        if var same = before {
            same.readAt = proposal.readAt
            unchanged = same == proposal
        }
        if !unchanged { kept[key] = proposal }
        if let request = proposal.request { byRequest[request] = key }
        schedule(proposal, at: now)
        guard !unchanged else { return }
        if proposal.source == .local, proposal.record.isHandOff, proposal.record.status == .applied, before?.record.status != .applied {
            burstUntil = now.addingTimeInterval(Self.burstFor)
            listSoon = true
        }
        write(proposal)
        refreshCards(at: now)
        wake()
    }

    /// Writes `proposal` off the main actor (the engine may hold the
    /// database for a commit), after every write before it.
    private func write(_ proposal: KeptProposal) {
        guard let storage else { return }
        let previous = writes
        writes = Task.detached {
            await previous?.value
            do {
                try storage.keepProposal(proposal)
            } catch {
                Diagnostics.note(error: error)
            }
        }
    }

    /// When `proposal` is read again by itself: soon and often after an
    /// answer here, every few seconds while its step runs, every half
    /// minute while its card waits on this Mac, never once it is over or
    /// its card has run out, nor for a workspace's pending one, which its
    /// list covers.
    private func schedule(_ proposal: KeptProposal, at now: Date) {
        let key = proposal.key
        // One on a tribe's post stands by its posts (`fromStrut`), read from the
        // workspace's strut only when asked (`readCard`): a read asked stays due.
        guard proposal.fromStrut else { return }
        guard !proposal.isOver, !proposal.isExpired(at: now) else {
            due[key] = nil
            return
        }
        let interval: TimeInterval?
        if proposal.record.status == .accepted {
            interval = Self.runningEvery
        } else if proposal.answeredAt != nil {
            let read = reads[key, default: 0]
            interval = read < Self.answeredSteps.count ? Self.answeredSteps[read] : Self.reReadAfter
        } else if proposal.source == .local {
            interval = Self.reReadEvery
        } else {
            interval = nil
        }
        due[key] = interval.map { now.addingTimeInterval($0) }
    }

    /// `key` read from strut as soon as the watch turns, where its truth is strut's.
    private func readNow(_ key: ProposalKey) {
        guard let proposal = kept[key], proposal.fromStrut else { return }
        due[key] = now()
        wake()
    }

    /// A card on a tribe's post that came as a stub (`cardFromStrut`) read
    /// from the workspace's or box's strut as soon as the watch turns
    /// (`fillCard`), when this Peel is paired with that workspace or linked
    /// to that box; else nothing is read (and no token goes anywhere), and
    /// the card stays the post's title (`tribeNote`).
    private func readCard(_ key: ProposalKey) {
        guard let proposal = kept[key], proposal.cardFromStrut, remote(key.source) != nil else { return }
        failures[key] = nil
        due[key] = now()
        wake()
    }

    /// `key` read again soon from where its truth is: strut's record for a
    /// card of a list (`readNow`), a tribe card's on its strut (`readCard`).
    private func readAgain(_ key: ProposalKey) {
        guard let proposal = kept[key] else { return }
        if proposal.fromStrut { readNow(key) } else { readCard(key) }
    }

    /// Peel is done with `proposal` though strut never said it was final:
    /// gone, not this person's, or never readable. Its card goes as a final one does.
    private func finish(_ proposal: KeptProposal, _ ending: KeptProposal.Ending, at now: Date) {
        var proposal = proposal
        proposal.ending = ending
        store(proposal, at: now)
    }

    private func refreshCards(at now: Date) {
        guard listsPending else { return }
        // A tribe's card is under its post, never here too: one place to decide it.
        let cards = kept.values.filter { proposal in
            proposal.fromStrut && remote(proposal.source) != nil
                && (proposal.ending.map { now.timeIntervalSince($0.at) < Self.shownAfterOver } ?? true)
        }.sorted { ($0.record.createdAt ?? $0.readAt, $0.record.id) < ($1.record.createdAt ?? $1.readAt, $1.record.id) }
            .map { proposal in
                let name = orgName(proposal.source) ?? ""
                let silent = unreachable.contains(proposal.source)
                    ? String(localized: "\(name) is not answering; shown as last read.", table: "Shared") : nil
                return OrgCard(kept: proposal, org: name, deciding: deciding[proposal.key],
                               note: notes[proposal.key] ?? refused[proposal.source] ?? silent)
            }
        if cards != orgCards { orgCards = cards }
    }

    // MARK: - Deciding with the person's token

    /// Decides a workspace's or a box's proposal as the person, with their
    /// token (a box's at its kept link's own address, as its member: one it
    /// no longer takes renewed once): an accept runs the step there and then,
    /// and the record after is kept. A box's card on a tribe's post too
    /// (docs/box-proposals.md), whose record then moves on at once, never
    /// back behind the posts. Decided already (in Stadeum, the Jamie app):
    /// its state as it stands. Not to be decided yet, only an admin's to
    /// accept, not this person's, gone, or a workspace whose strut is from
    /// before a person could: said on the card, nothing else.
    public func decide(_ key: ProposalKey, accept: Bool) async {
        guard let proposal = kept[key], decidesWithToken(proposal), let remote = remote(key.source) else { return }
        // A box's card on a tribe's post: only by the person its record, read and carried, names.
        if proposal.post != nil, tribeDecider(key) != .you { return }
        let name = orgName(key.source) ?? ""
        // strut refuses a person token's accept of one only an admin accepts: never sent (D5).
        if accept, proposal.record.onlyAdminAccepts {
            notes[key] = Self.adminOnly(name)
            refreshCards(at: now())
            return
        }
        var outcome: ProposalDecided?
        let went = await deciding(key, accept: accept) {
            outcome = try await remote.call { try await $0.decide(key.id, accept: accept) }
        } failed: { error in
            // The box's own words (no longer linked, the sign-in refused); else no answer.
            (error as? PeelError).map { PeelError.problem($0) }
                ?? String(localized: "\(name) could not be reached, so nothing was decided. Try again in a moment.", table: "Shared")
        }
        // No answer: an accept may have run all the same, so the record is read again.
        guard went, let outcome, let proposal = kept[key] else { return readAgain(key) }
        let now = now()
        switch outcome {
        case .decided(let record):
            took(record, for: key)
        case .alreadyDecided(let record?, let words):
            // Still open (it waits on another proposal first): strut's words say why.
            if record.isOpen { notes[key] = words }
            took(record, for: key)
        case .alreadyDecided(nil, _):
            readAgain(key)
        case .adminOnly:
            notes[key] = Self.adminOnly(name)
        case .notYours:
            notes[key] = key.source.peer != nil && oldStruts.contains(key.source)
                ? String(localized: "You can't decide this one here: \(name)'s workspace runs an older strut, which needs an update first.", table: "Shared")
                : String(localized: "You can't decide this one here.", table: "Shared")
        case .invalid(let words):
            notes[key] = "\(name) refused: \(words)"
        case .gone:
            notes[key] = String(localized: "\(name) no longer has this proposal.", table: "Shared")
            finish(proposal, .gone(now), at: now)
        }
        refreshCards(at: now)
    }

    /// strut's record after a decision here: kept as read for a card of a
    /// list; on a tribe's post, taken in place of what the posts say
    /// (`KeptProposal.take(read:)`), only when it is the proposal that post's
    /// conversation made (`TribePost.carries`).
    private func took(_ record: ProposalRecord, for key: ProposalKey) {
        guard var proposal = kept[key] else { return }
        guard !proposal.fromStrut else { return keep(record, source: key.source) }
        guard proposal.carries(record) else { return }
        proposal.take(read: record)
        store(proposal, at: now())
    }

    // MARK: - The watch

    private func run(_ generation: Int) async {
        while !Task.isCancelled, generation == self.generation {
            await tick()
            guard !Task.isCancelled, generation == self.generation else { return }
            let delay = nextDelay()
            let nap = Task<Void, Never> { try? await Task.sleep(for: .seconds(delay)) }
            self.nap = nap
            await nap.value
            if self.nap == nap { self.nap = nil }
        }
    }

    /// The watch goes on now rather than after its nap.
    private func wake() {
        nap?.cancel()
    }

    /// Seconds until something is due: a list, or a record's read; an hour
    /// at most, a second at least.
    private func nextDelay() -> TimeInterval {
        let now = now()
        var next = due.values.min() ?? .distantFuture
        if hasLists { next = min(next, listedAt.addingTimeInterval(listInterval(at: now))) }
        if listSoon { next = now }
        return min(max(next.timeIntervalSince(now), 1), 3600)
    }

    private func listInterval(at now: Date) -> TimeInterval {
        if now < burstUntil { return Self.listBurst }
        return inFront() ? Self.listEvery : Self.listEveryBehind
    }

    /// One pass: the pending lists when due, then every record due a read.
    /// A read is claimed before it starts, so two passes never read one
    /// record at once.
    func tick() async {
        let generation = generation
        var now = now()
        let lists = lists()
        // With nothing to list there is no list to read: nothing to do soon.
        if lists.isEmpty { listSoon = false }
        if !lists.isEmpty, listSoon || now.timeIntervalSince(listedAt) >= listInterval(at: now) {
            listSoon = false
            listedAt = now
            await listPending(lists)
            guard generation == self.generation else { return }
            now = self.now()
        }
        for key in due.filter({ $0.value <= now }).keys.sorted(by: { $0.id < $1.id }) {
            due[key] = nil
            // A card whose time ran out meanwhile is over here, whatever strut would say.
            guard let proposal = kept[key], !proposal.isExpired(at: now) else { continue }
            if proposal.fromStrut { await reRead(key) } else { await fillCard(key) }
            guard generation == self.generation else { return }
        }
        refreshCards(at: self.now())
    }

    /// One pending list: where it is, and the person's actor there.
    private typealias PendingList = (source: ProposalSource, remote: Remote, actor: String)

    /// The lists read for the cards at the end of the agent chat (`listsPending`):
    /// each paired workspace's, as the person's actor there, and each box's
    /// linked here, as its member; a box that refused even a renewed token
    /// only when Peel comes to the front, so it is not signed for every 45 s.
    private func lists() -> [PendingList] {
        guard listsPending else { return [] }
        let (peers, actor) = orgs()
        let orgs = actor.map { actor in peers.map { (ProposalSource.org($0.id), Remote.org($0), actor) } } ?? []
        let boxes = boxes.map { boxes in
            boxes.links.filter { listSoon || refused[.box($0.url)] == nil }
                .map { (ProposalSource.box($0.url), Remote.box($0.url, boxes), $0.actor) }
        } ?? []
        return orgs + boxes
    }

    /// Whether there is a list to read.
    private var hasLists: Bool { !lists().isEmpty }

    /// Each workspace's and box's pending proposals of the person, read at
    /// once; one that does not answer keeps what was shown, its records' own
    /// reads put off, and is asked again next time; one that refuses the
    /// token says so. A pending one no longer listed was decided elsewhere:
    /// read by itself now.
    private func listPending(_ lists: [PendingList]) async {
        let generation = generation
        let results = await withTaskGroup(of: (ProposalSource, Result<(mine: [ProposalRecord], others: Int), Error>).self) { group in
            for (source, remote, actor) in lists {
                group.addTask {
                    do { return (source, .success(try await remote.call { try await $0.pending(actor: actor) })) } catch { return (source, .failure(error)) }
                }
            }
            var results: [(ProposalSource, Result<(mine: [ProposalRecord], others: Int), Error>)] = []
            for await result in group { results.append(result) }
            return results
        }
        guard generation == self.generation else { return }
        let now = now()
        for (source, result) in results {
            let listed: (mine: [ProposalRecord], others: Int)
            switch result {
            case .success(let read):
                listed = read
                if unreachable.contains(source) { unreachable.remove(source) }
                if refused[source] != nil { refused[source] = nil }
            case .failure(let refusal as StrutRefusal) where refusal.isAuth:
                refused[source] = source.box == nil
                    ? String(localized: "\(refusal.name) no longer takes this device's token; Hive renews it, or connect again.", table: "Shared")
                    : String(localized: "\(refusal.name) did not accept your sign-in.", table: "Shared")
                if unreachable.contains(source) { unreachable.remove(source) }
                continue
            case .failure(let refusal as PeelError) where source.box != nil:
                // The box's own words: a token refused even renewed, a box let go.
                if let box = source.box, boxes?.link(at: box) == nil { continue }
                refused[source] = PeelError.problem(refusal)
                if unreachable.contains(source) { unreachable.remove(source) }
                continue
            case .failure:
                // A box let go meanwhile (its member removed the link) is not said to be silent.
                if let box = source.box, boxes?.link(at: box) == nil { continue }
                unreachable.insert(source)
                // Its records' own reads would wait on the same silence: put off.
                for proposal in kept.values where proposal.source == source && due[proposal.key] != nil {
                    due[proposal.key] = now.addingTimeInterval(60)
                }
                continue
            }
            if listed.others > 0 { oldStruts.insert(source) } else { oldStruts.remove(source) }
            var ids: Set<String> = []
            for record in listed.mine {
                ids.insert(record.id)
                keep(record, source: source)
            }
            for proposal in kept.values where proposal.source == source && !proposal.isOver && !ids.contains(proposal.record.id) {
                readNow(proposal.key)
            }
        }
    }

    /// Reads one record again: by Peel's own strut, or by the workspace's or
    /// box's with the person's token. Not answered: what is shown stays, and
    /// the next try waits longer; a workspace's or box's that never answers
    /// is given up on. Gone, or not this person's: said, and over.
    private func reRead(_ key: ProposalKey) async {
        guard kept[key] != nil, let read = reader(key.source) else { return }
        let generation = generation
        let answer = try? await read(key.id)
        guard generation == self.generation, let current = kept[key] else { return }
        let now = now()
        reads[key, default: 0] += 1
        switch answer {
        case .record(let record)?:
            if unreachable.contains(key.source) { unreachable.remove(key.source) }
            failures[key] = nil
            if notes[key] != nil { notes[key] = nil }
            keep(record, source: key.source)
        case .gone?:
            notes[key] = String(localized: "\(orgName(key.source) ?? "strut") no longer has this proposal.", table: "Shared")
            finish(current, .gone(now), at: now)
        case .forbidden?:
            notes[key] = String(localized: "You can't see this one here.", table: "Shared")
            finish(current, .forbidden(now), at: now)
        case nil:
            let failed = failures[key, default: 0] + 1
            failures[key] = failed
            if let name = orgName(key.source) {
                unreachable.insert(key.source)
                // A workspace's record its list no longer shows and that never reads (a shape this Peel does not know).
                if failed >= Self.givenUpAfter {
                    notes[key] = String(localized: "\(name)'s record of this could not be read.", table: "Shared")
                    finish(current, .unreadable(now), at: now)
                    return
                }
            }
            due[key] = now.addingTimeInterval(Self.backoff(after: failed))
        }
    }

    /// Reads a tribe card that came as a stub from the workspace's strut, or
    /// the box's, with the person's token (strut lets a person token read
    /// any proposal on it by id, strut#407): strut's record fills the card
    /// and says how it stands (`KeptProposal.take(read:)`). A box's record
    /// fills it only when it is the one its post's conversation made
    /// (`TribePost.carries`). A 404 or 403 says only that this person may
    /// not read it here, never that it is gone: the card stays the post's
    /// title, open to its owner's answer (`tribeNote`). Not answered: tried
    /// again a few times, longer apart, then left so until the next moment
    /// that reads it; never given up on.
    private func fillCard(_ key: ProposalKey) async {
        guard kept[key]?.cardFromStrut == true, let remote = remote(key.source) else { return }
        let generation = generation
        let answer = try? await remote.call { try await $0.proposal(key.id) }
        guard generation == self.generation, var proposal = kept[key] else { return }
        let now = now()
        switch answer {
        case .record(let record)? where proposal.carries(record):
            if unreachable.contains(key.source) { unreachable.remove(key.source) }
            failures[key] = nil
            if unreadHere.contains(key) { unreadHere.remove(key) }
            proposal.take(read: record)
            store(proposal, at: now)
        case .record?, .gone?, .forbidden?:
            failures[key] = nil
            if !unreadHere.contains(key) { unreadHere.insert(key) }
        case nil:
            let failed = failures[key, default: 0] + 1
            failures[key] = failed
            unreachable.insert(key.source)
            if !unreadHere.contains(key) { unreadHere.insert(key) }
            if failed < Self.givenUpAfter { due[key] = now.addingTimeInterval(Self.backoff(after: failed)) }
        }
    }

    /// How long a record's read waits after `failed` reads in a row got no answer.
    private static func backoff(after failed: Int) -> TimeInterval {
        min(60, 5 * pow(2, Double(failed - 1)))
    }
}

/// One workspace's or box's proposal as its card at the end of the agent
/// chat draws it: the record as kept, the workspace or box by name, whether
/// it is being decided (and which way), and the one line the record does not say.
public struct OrgCard: Equatable, Sendable {
    public let kept: KeptProposal
    public let org: String
    public let deciding: Bool?
    public let note: String?

    public init(kept: KeptProposal, org: String, deciding: Bool? = nil, note: String? = nil) {
        self.kept = kept
        self.org = org
        self.deciding = deciding
        self.note = note
    }

    public var key: ProposalKey { kept.key }
}

/// Where the watch asks strut with the person's token (`ProposalWatch.remote`):
/// a paired workspace, with its token from the pairing, or a box linked here,
/// as its member through `Boxes` (a refused token renewed once).
private enum Remote: Sendable {
    case org(StadeumPeer)
    case box(URL, Boxes)

    func call<T: Sendable>(_ body: @Sendable (StrutProposalClient) async throws -> T) async throws -> T {
        switch self {
        case .org(let peer): try await body(try peer.proposals)
        case .box(let url, let boxes): try await boxes.proposals(on: url, body)
        }
    }
}
