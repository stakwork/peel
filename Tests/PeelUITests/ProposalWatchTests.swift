import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport
@testable import PeelUI

/// The proposals' watch (`ProposalWatch`): what it keeps and draws, how it
/// reads Peel's own strut's records and the workspaces' lists, and how it
/// decides a workspace's as the person.
/// Each test a minute at most: one that stops answering fails by its name
/// rather than holding up the whole run.
@MainActor @Suite(.timeLimit(.minutes(1)))
struct ProposalWatchTests {
    let profile = TempProfile()

    private func record(_ id: String, status: ProposalRecord.Status = .pending, actor: String? = "tom", step: String = "graph/create-node") -> ProposalRecord {
        ProposalRecord(id: id, step: step, title: "Add Concept: \(id)", status: status, createdAt: Date(timeIntervalSince1970: 1_800_000_000),
                       by: .init(workflow: "orchestrator", runId: "r1", actor: actor), input: .object(["name": .string(id)]))
    }

    nonisolated private static func json(_ record: ProposalRecord) -> String {
        """
        {"id":"\(record.id)","step":"\(record.step)","title":"\(record.title)","status":"\(record.status.rawValue)",
         "createdAt":"2026-10-31T10:00:00Z","by":{"workflow":"orchestrator","runId":"r1"\(record.by.actor.map { #","actor":"\#($0)""# } ?? "")},
         "input":{"name":"\(record.id)"}}
        """
    }

    /// A watch over `storage` with a clock of its own, in front. Its
    /// tribes are known only once it is open, as `AppModel` opens it: the
    /// account lists its tribes after.
    private func makeWatch(_ storage: Storage, now: @escaping @MainActor () -> Date = { Date() }) async -> ProposalWatch {
        let watch = ProposalWatch()
        watch.now = now
        await watch.open(storage)
        watch.isTribe = { ["02tribe", "02other"].contains($0) }
        return watch
    }

    /// Peel's own strut's proposal: kept with its request and expiry, found
    /// by its request, read again from strut after the Mac's answer until it
    /// is final, and back as it was after a reopen; a card past its time is
    /// expired here whatever strut says, and never read again.
    @Test func aLocalProposalIsKeptReadAgainAfterTheAnswerAndSurvivesAReopen() async throws {
        let storage = try profile.storage()
        let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
        let watch = await makeWatch(storage) { clock.now }
        let reads = Reads()
        watch.readLocal = { id in await reads.add(id); return try await reads.answer(id) }
        await reads.set("p1", .record(record("p1")))
        watch.keep(record("p1"), source: .local, request: "proposal:p1", notAfter: 1_800_000_000 + 3600)
        let kept = try #require(watch.kept(request: "proposal:p1"))
        #expect(kept.source == .local && kept.record.status == .pending && kept.notAfter == 1_800_000_000 + 3600)
        #expect(watch.orgCards.isEmpty, "Peel's own strut's cards are on their lines, not at the end")
        // Not answered yet: read every half minute at most.
        await watch.tick()
        #expect(await reads.ids.isEmpty)
        clock.advance(31)
        await watch.tick()
        #expect(await reads.ids == ["p1"])
        // Answered: read soon, then once it is applied, no more.
        watch.answered(request: "proposal:p1")
        #expect(watch.kept(request: "proposal:p1")?.answeredAt == clock.now)
        clock.advance(3)
        await watch.tick()
        #expect(await reads.ids == ["p1", "p1"])
        await reads.set("p1", .record(record("p1", status: .applied)))
        clock.advance(5)
        await watch.tick()
        #expect(watch.kept(request: "proposal:p1")?.record.status == .applied)
        #expect(watch.kept(request: "proposal:p1")?.ending == .final(clock.now))
        clock.advance(600)
        await watch.tick()
        #expect(await reads.ids.count == 3, "a final record is not read again")
        // strut not answering keeps what is shown.
        await reads.set("p2", nil)
        watch.keep(record("p2"), source: .local, request: "proposal:p2", notAfter: 1_800_000_000 + 7200)
        watch.answered(request: "proposal:p2")
        clock.advance(3)
        await watch.tick()
        #expect(watch.kept(request: "proposal:p2")?.record.status == .pending && watch.notes.isEmpty)
        // Gone from strut: said, and over.
        await reads.set("p2", .gone)
        clock.advance(10)
        await watch.tick()
        #expect(watch.notes[ProposalKey(source: .local, id: "p2")] == "strut no longer has this proposal.")
        #expect(watch.kept(request: "proposal:p2")?.ending == .gone(clock.now))
        // Closed and opened again (as the account locks and unlocks, on the one
        // watch the app has): as kept, the last writes landed first.
        watch.close()
        #expect(watch.kept(request: "proposal:p1") == nil)
        await watch.open(storage)
        #expect(watch.kept(request: "proposal:p1")?.record.status == .applied)
        #expect(watch.kept(request: "proposal:p2")?.ending == .gone(clock.now))
        // A card past its time, still pending on strut: expired here, read no more.
        await reads.set("p3", .record(record("p3")))
        watch.readLocal = { id in await reads.add(id); return try await reads.answer(id) }
        watch.keep(record("p3"), source: .local, request: "proposal:p3", notAfter: Int64(clock.now.timeIntervalSince1970) + 10)
        clock.advance(11)
        let p3 = try #require(watch.kept(request: "proposal:p3"))
        #expect(p3.isExpired(at: clock.now))
        let before = await reads.ids.count
        clock.advance(60)
        await watch.tick()
        #expect(await reads.ids.count == before)
    }



    /// Posts that came while nothing watched (to the CLI on the profile,
    /// or before this build): taken up from the store as the watch opens,
    /// in a tribe only, so the owner's card has its buttons all the same;
    /// before the account has listed its tribes.
    @Test func aTribesPostsFromBeforeTheWatchAreTakenUpAsItOpens() async throws {
        let storage = try profile.storage()
        let (post1, reply1, dmPost) = (uuid(31), uuid(32), uuid(33))
        let t0 = Int64(1_800_000_000_000)
        var inDM = try Self.tribePost(uuid: dmPost, in: "02dm", proposals: Self.nodeEntries, at: t0)
        inDM.chat = "02dm"
        _ = try storage.apply(Storage.Commit(
            contacts: [(pubkey: "02tribe", ready: true), (pubkey: "02dm", ready: true)],
            messages: [
                (try Self.tribePost(uuid: post1, in: "02tribe", proposals: Self.proposedEntries, at: t0), false, nil),
                (try Self.tribePost(uuid: reply1, in: "02tribe", proposals: Self.outcomeEntries, replyTo: post1, at: t0 + 5_000), false, nil),
                (inDM, false, nil),
            ],
            tribes: [Tribe(pubkey: "02tribe", name: "jamie", isOwner: true)]
        ))
        let watch = await makeWatch(storage)
        let key = ProposalKey(source: .org("acme"), id: "p-install-1")
        #expect(watch.kept[key]?.post == TribePost(tribe: "02tribe", uuid: post1, poster: "Jamie"))
        #expect(watch.kept[key]?.record.status == .failed && watch.kept[key]?.record.card?.accept == "Install")
        #expect(watch.kept[ProposalKey(source: .org("acme"), id: "p-node-2")] == nil, "a direct message's is no tribe post")
        #expect(watch.kept.count == 1)
    }

    /// A tribe as the daemon threads it: Jamie's post replies to the
    /// member's mention, and so does Jamie's outcome, so the card's post,
    /// the owner's answer to it and the outcome are all in the mention's
    /// thread, not the post's. The answer and the outcome still reach the
    /// card, across a restart; a card kept before its thread was (v30) ends
    /// once its stored posts are read again.
    @Test func aCardOnAPostInTheMentionsThreadIsAnsweredAndEnded() async throws {
        let storage = try profile.storage()
        let tribe = "02tribe"
        let key = ProposalKey(source: .org("acme"), id: "p-install-1")
        let (mention, post, answer, outcome) = (uuid(41), uuid(42), uuid(43), uuid(44))
        let t0 = Int64(1_800_000_000_000)
        let rejected = #"[{"id":"p-install-1","status":"rejected","title":"Install the package acme/linear","step":"package/install"}]"#
        let watch = await makeWatch(storage)

        watch.noticed(try Self.tribePost(uuid: post, in: tribe, proposals: Self.proposedEntries, replyTo: mention, at: t0))
        #expect(watch.kept[key]?.post == TribePost(tribe: tribe, uuid: post, poster: "Jamie", thread: mention))
        watch.answered(byOwn: Self.ownReply("Don't install", uuid: answer, in: tribe, replyTo: post, thread: mention, at: t0 + 1_000))
        #expect(watch.kept[key]?.answer == false && watch.kept[key]?.answeredAt == Date(millisecondsSince1970: t0 + 1_000))
        await watch.open(storage)
        watch.noticed(try Self.tribePost(uuid: outcome, in: tribe, proposals: rejected, replyTo: mention, at: t0 + 2_000))
        let ended = try #require(watch.kept[key])
        #expect(ended.record.status == .rejected && ended.ending == .final(Date(millisecondsSince1970: t0 + 2_000)))
        #expect(ended.post?.uuid == post && ended.answer == false)

        // Kept with no thread, its post and outcome stored meanwhile: read again as the watch opens.
        let node = ProposalKey(source: .org("acme"), id: "p-node-2")
        let (mention2, post2, outcome2) = (uuid(45), uuid(46), uuid(47))
        let applied = #"[{"id":"p-node-2","status":"applied","title":"Create a node","step":"graph/create-node"}]"#
        let carried = try #require(try Self.tribePost(uuid: post2, in: tribe, proposals: Self.nodeEntries, at: t0).strutProposals?.proposed.first)
        try storage.keepProposal(KeptProposal(source: .org("acme"), record: carried, readAt: Date(millisecondsSince1970: t0 + 3_000),
                                              post: TribePost(tribe: tribe, uuid: post2, poster: "Jamie")))
        _ = try storage.apply(Storage.Commit(
            contacts: [(pubkey: tribe, ready: true)],
            messages: [
                (try Self.tribePost(uuid: post2, in: tribe, proposals: Self.nodeEntries, replyTo: mention2, at: t0 + 3_000), false, nil),
                (try Self.tribePost(uuid: outcome2, in: tribe, proposals: applied, replyTo: mention2, at: t0 + 4_000), false, nil),
            ],
            tribes: [Tribe(pubkey: tribe, name: "jamie", isOwner: true)]
        ))
        await watch.open(storage)
        #expect(watch.kept[node]?.post == TribePost(tribe: tribe, uuid: post2, poster: "Jamie", thread: mention2))
        #expect(watch.kept[node]?.record.status == .applied && watch.kept[node]?.isOver == true)
    }





    /// Your own reply to a post, in its thread (`thread`, when the post is in another's).
    nonisolated private static func ownReply(_ text: String, uuid: String, in tribe: String, replyTo: String, thread: String? = nil,
                                             at timestamp: Int64) -> Message {
        Message.fixture(uuid: uuid, chat: tribe, fromMe: true, content: text, timestamp: timestamp, replyUUID: replyTo, threadUUID: thread ?? replyTo)
    }

    /// Jamie's post in a tribe, or a reply of Jamie's (or `alias`'s) in a thread.
    nonisolated private static func tribePost(uuid: String, in tribe: String, proposals: String, replyTo: String? = nil,
                                              alias: String = "Jamie", at timestamp: Int64) throws -> Message {
        let metadata = #"{"strut":{"workspace":"acme","artifacts":[],"proposals":\#(proposals)}}"#
        return Message.fixture(uuid: uuid, chat: tribe, fromMe: false, sender: sender(alias: alias),
                               body: try Engine.json(["content": "Waiting for Tom to approve", "metadata": metadata]),
                               content: "Waiting for Tom to approve", timestamp: timestamp, replyUUID: replyTo, threadUUID: replyTo)
    }

    nonisolated private static let proposedEntries = #"""
        [{"id":"p-install-1","step":"package/install","title":"Install the package acme/linear",
          "card":{"v":1,"title":"Install the package acme/linear","fields":[{"label":"Runs code","value":"Yes","danger":true}],
                  "actions":{"accept":"Install","reject":"Don't install"},"full":true},
          "status":"pending","url":"/proposals/p-install-1","rationale":"You asked for Linear."}]
        """#

    nonisolated private static let nodeEntries = #"""
        [{"id":"p-node-2","step":"graph/create-node","title":"Create a node","status":"pending","url":"/proposals/p-node-2"}]
        """#

    nonisolated private static let outcomeEntries = #"""
        [{"id":"p-install-1","status":"failed","title":"Install the package acme/linear","step":"package/install","error":"npm said no"}]
        """#

    /// Hive's stub for proposal `id` (strut's plans/proposal-links.md): the reference alone.
    nonisolated private static func stub(_ id: String) -> String {
        #"[{"id":"\#(id)","step":"package/install","title":"Install the package acme/linear","status":"pending","url":"/proposals/\#(id)"}]"#
    }

    /// `record` as strut serves it by id since #404: its card, the model's
    /// reason, who proposed it, and once applied the decision and the result.
    nonisolated private static func strutsRecord(_ record: ProposalRecord) -> String {
        let ended = record.status == .applied
            ? #","decision":{"action":"accept","by":"tom","at":"2026-10-31T10:05:00Z"},"result":{"at":"2026-10-31T10:05:03Z"}"# : ""
        return """
        {"id":"\(record.id)","step":"\(record.step)","title":"Install the package acme/linear","status":"\(record.status.rawValue)",
         "by":{"workflow":"orchestrator","runId":"r1"\(record.by.actor.map { #","actor":"\#($0)""# } ?? "")},"input":{"name":"\(record.id)"},"rationale":"You asked for Linear.",
         "card":{"v":1,"title":"Install the package acme/linear","fields":[{"label":"Runs code","value":"Yes","danger":true}],
                 "actions":{"accept":"Install","reject":"Don't install"},"full":true}\(ended)}
        """
    }

    /// The owner's replies in the tribe, as the watch asks for them.
    private actor Replies {
        private(set) var sent: [[String]] = []
        private var failing = false
        func fail(_ failing: Bool) { self.failing = failing }
        func send(_ text: String, _ tribe: String, _ post: String) throws {
            if failing { throw PeelError("the tribe is not reachable") }
            sent.append([text, tribe, post])
        }
    }

    /// The clock a test moves.
    @MainActor private final class Clock {
        var now: Date
        init(_ now: Date) { self.now = now }
        func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
    }

    /// Peel's own strut as the watch reads it: each id's answer, and the reads made.
    private actor Reads {
        private(set) var ids: [String] = []
        private var answers: [String: ProposalRead?] = [:]
        func add(_ id: String) { ids.append(id) }
        func set(_ id: String, _ read: ProposalRead?) { answers[id] = .some(read) }
        func answer(_ id: String) throws -> ProposalRead {
            guard let read = answers[id] ?? nil else { throw PeelError("strut is not running") }
            return read
        }
    }

    /// A workspace's strut: its records, who may not decide or read one, the
    /// decisions taken, and the records read by id.
    private final class StrutState: @unchecked Sendable {
        private let lock = NSLock()
        private var records: [String: ProposalRecord] = [:]
        private var forbidden: Set<String> = []
        private var hidden: [String: Int] = [:]
        private var held: Set<String> = []
        private var refusing = false
        private var silent = false
        private var decided: [String] = []
        private var read: [String] = []
        var decisions: [String] { lock.withLock { decided } }
        /// The ids read by themselves (`GET /proposals/:id`), in order.
        var reads: [String] { lock.withLock { read } }
        func keep(_ record: ProposalRecord) { lock.withLock { records[record.id] = record } }
        func remove(_ id: String) { lock.withLock { records[id] = nil } }
        func forbid(_ id: String) { lock.withLock { forbidden.insert(id) } }
        /// `id` read by itself answers `status` (404, 403) until `show`.
        func hide(_ id: String, _ status: Int) { lock.withLock { hidden[id] = status } }
        func show(_ id: String) { lock.withLock { hidden[id] = nil } }
        /// `id` applies after another proposal, still pending.
        func hold(_ id: String) { lock.withLock { held.insert(id) } }
        func refuseToken() { lock.withLock { refusing = true } }
        /// Every request answered 503 from now on, as a strut that is down
        /// behind its gateway: no answer the watch can use.
        func silence() { lock.withLock { silent = true } }
        func takeToken() { lock.withLock { refusing = false } }

        func answer(_ line: String, body: String, json: (ProposalRecord) -> String) -> (Int, String) {
            lock.withLock {
                if silent { return (503, #"{"error":"unavailable"}"#) }
                if refusing { return (401, #"{"error":"unauthorized"}"#) }
                if line.hasPrefix("GET /proposals?status=pending ") {
                    // As a strut from before #404 answers: everyone's.
                    let pending = records.values.filter { $0.status == .pending }.sorted { $0.id < $1.id }.map(json)
                    return (200, #"{"proposals":[\#(pending.joined(separator: ","))]}"#)
                }
                let parts = line.split(separator: " ")
                guard parts.count >= 2 else { return (400, "{}") }
                let path = parts[1].split(separator: "/").map(String.init)
                if parts[0] == "GET", path.count == 2, path[0] == "proposals" {
                    read.append(path[1])
                    if let status = hidden[path[1]] { return (status, #"{"error":"No proposal"}"#) }
                }
                guard path.count >= 2, path[0] == "proposals", let record = records[path[1]] else { return (404, #"{"error":"No proposal"}"#) }
                if parts[0] == "GET" { return (200, json(record)) }
                guard parts[0] == "POST", path.count == 3, path[2] == "decide" else { return (404, "{}") }
                if forbidden.contains(record.id) { return (403, #"{"error":"forbidden: not yours"}"#) }
                if held.contains(record.id) {
                    return (409, #"{"error":"Proposal \"\#(record.id)\" applies after \"a0\": decide that one first.","proposal":\#(json(record))}"#)
                }
                guard record.status == .pending else { return (409, #"{"error":"decided","proposal":\#(json(record))}"#) }
                let accept = body.contains(#""action":"accept""#)
                decided.append("\(record.id) \(accept ? "accept" : "reject")")
                var after = record
                after.status = accept ? .applied : .rejected
                records[record.id] = after
                return (200, json(after))
            }
        }
    }
}

// MARK: - From a box

/// A box's Jamie's proposals (docs/box-proposals.md): its post's card
/// filled from the box linked here at exactly the post's address, as its
/// member (`Boxes`, a real one on a stand-in strut), only from the record
/// made in the post's conversation; decided on the box by the person that
/// record names, never by a reply; nothing sent to a box not linked here;
/// and on the Mac, the person's own pending ones there at the end of the chat.
extension ProposalWatchTests {
    nonisolated static let boxConversation = "host/sphinx/3f9a0c21b7e4"

    /// Boxes linked at `urls` as `actor`, in a profile folder of their own (`folder`).
    private func linkedBoxes(_ urls: [String], actor: String = "ada-3f9a", folder: String = "boxes") throws -> Boxes {
        let url = profile.url.appending(path: folder)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let account = Profile(developmentAt: url)
        try BoxLink.write(urls.map {
            var link = BoxFixture.box($0, renewedAt: Date(), exp: Date().addingTimeInterval(7 * 86_400))
            link.actor = actor
            return link
        }, to: account.boxes)
        let boxes = Boxes()
        boxes.sign = { _ in VisitorSignature(key: "02ab", sig: "1f") }
        boxes.open(account)
        return boxes
    }

    /// A stand-in box at a port of its own, taking `BoxFixture.box`'s token for its address.
    private func standInBox() async throws -> (BoxState, HTTPStub, String) {
        let state = BoxState()
        let stub = try await HTTPStub(respond: { _, request in state.answer(request) })
        let url = "http://127.0.0.1:\(stub.port)"
        state.take(token: BoxFixture.box(url).token)
        return (state, stub, url)
    }

    /// A box's Jamie's post (`box`, `conversation`), or its reply in a thread.
    nonisolated private static func boxPost(uuid: String, in tribe: String, box: String, proposals: String,
                                            conversation: String = boxConversation, replyTo: String? = nil,
                                            alias: String = "Jamie", at timestamp: Int64) throws -> Message {
        let metadata = #"{"strut":{"box":"\#(box)","conversation":"\#(conversation)","proposals":\#(proposals)}}"#
        return Message.fixture(uuid: uuid, chat: tribe, fromMe: false, sender: sender(alias: alias),
                               body: try Engine.json(["content": "Waiting for Ada to approve in Peel or the Jamie app", "metadata": metadata]),
                               content: "Waiting for Ada to approve in Peel or the Jamie app", timestamp: timestamp,
                               replyUUID: replyTo, threadUUID: replyTo)
    }

    nonisolated private static func boxStub(_ id: String) -> String {
        #"[{"id":"\#(id)","step":"app/grant","title":"Let Board read your calendar","status":"pending","url":"/proposals/\#(id)"}]"#
    }

    /// Filled from the box as its member when the post comes, its buttons
    /// only for the person the record names (no owner's), accepted on the
    /// box with their token and never by a reply; one decided in the Jamie
    /// app ended by Jamie's outcome in the post's thread, never by a
    /// stranger's.
    @Test func aBoxsCardIsFilledAndDecidedOnTheBoxAsItsMember() async throws {
        let storage = try profile.storage()
        let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
        let (state, stub, url) = try await standInBox()
        defer { stub.stop() }
        state.add("p-box-1", actor: "ada-3f9a", conversation: Self.boxConversation)
        state.add("p-box-2", actor: "ada-3f9a", conversation: Self.boxConversation)
        let boxes = try linkedBoxes([url])
        defer { boxes.close() }
        let watch = await makeWatch(storage) { clock.now }
        watch.boxes = boxes
        // No list to read, so the reads below are the cards' alone.
        watch.listsPending = false
        let replies = Replies()
        watch.sendReply = { text, tribe, post in try await replies.send(text, tribe, post) }
        let token = BoxFixture.box(url).token
        let key = ProposalKey(source: .box(try #require(URL(string: url))), id: "p-box-1")
        let t0 = Int64(1_800_000_000_000)

        watch.noticed(try Self.boxPost(uuid: uuid(71), in: "02tribe", box: url, proposals: Self.boxStub("p-box-1"), at: t0))
        #expect(watch.kept[key]?.record.isStub == true && watch.tribeDecider(key) == .notHere, "not read yet: no one's, not the owner's")
        await watch.tick()
        let filled = try #require(watch.kept[key])
        #expect(filled.record.card?.accept == "Grant" && filled.record.by.actor == "ada-3f9a" && !filled.isOver)
        #expect(filled.post?.conversation == Self.boxConversation)
        #expect(watch.tribeDecider(key) == .you && watch.tribeNote(key) == nil && watch.orgName(key.source) == "127.0.0.1")
        #expect(state.seen == ["GET /proposals/p-box-1 \(token)"])
        #expect(watch.orgCards.isEmpty, "a tribe's card is under its post")

        // Someone else linked there: the card, no buttons, no line (the post says who).
        let kates = try linkedBoxes([url], actor: "kate-77", folder: "kate")
        defer { kates.close() }
        watch.boxes = kates
        let theirs = watch.tribeDecider(key)
        #expect(theirs == .notHere && !theirs.answers(isOwner: true) && theirs.line == nil)
        await watch.answerInTribe(key, accept: true)
        #expect(state.decisions.isEmpty, "nothing sent for a card that is not theirs")
        watch.boxes = boxes

        await watch.answerInTribe(key, accept: true)
        #expect(state.decisions == ["p-box-1 accept"] && state.seen.last == "POST /proposals/p-box-1/decide \(token)")
        #expect(await replies.sent.isEmpty, "never a reply")
        #expect(watch.kept[key]?.record.status == .applied && watch.kept[key]?.isOver == true && watch.deciding.isEmpty)

        // Decided in the Jamie app: Jamie's outcome in the post's thread ends it; a stranger's does not.
        let key2 = ProposalKey(source: key.source, id: "p-box-2")
        watch.noticed(try Self.boxPost(uuid: uuid(72), in: "02tribe", box: url, proposals: Self.boxStub("p-box-2"), at: t0 + 1_000))
        await watch.tick()
        state.set("p-box-2", status: "rejected")
        let outcome = #"[{"id":"p-box-2","step":"app/grant","title":"Let Board read your calendar","status":"rejected"}]"#
        watch.noticed(try Self.boxPost(uuid: uuid(73), in: "02tribe", box: url, proposals: outcome, replyTo: uuid(72), alias: "Mallory", at: t0 + 2_000))
        #expect(watch.kept[key2]?.record.status == .pending)
        watch.noticed(try Self.boxPost(uuid: uuid(74), in: "02tribe", box: url, proposals: outcome, replyTo: uuid(72), at: t0 + 3_000))
        #expect(watch.kept[key2]?.record.status == .rejected && watch.kept[key2]?.ending == .final(Date(millisecondsSince1970: t0 + 3_000)))
    }

    /// A post naming a proposal the person may read on the box, but made in
    /// another thread (their own Jamie app chat): its card stays the post's
    /// title and decides nothing; one the box listed at the end of the chat
    /// is never taken by such a post.
    @Test func aBoxsRecordFromAnotherThreadIsNeverItsPostsCard() async throws {
        let storage = try profile.storage()
        let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
        let (state, stub, url) = try await standInBox()
        defer { stub.stop() }
        state.add("p-own", actor: "ada-3f9a", conversation: "ada-3f9a/chat-7")
        let boxes = try linkedBoxes([url])
        defer { boxes.close() }
        let watch = await makeWatch(storage) { clock.now }
        watch.boxes = boxes
        let key = ProposalKey(source: .box(try #require(URL(string: url))), id: "p-own")

        // Listed first, as the person's own, at the end of the agent chat.
        await watch.tick()
        #expect(watch.orgCards.map(\.kept.record.id) == ["p-own"] && watch.orgCards.first?.org == "127.0.0.1")
        watch.noticed(try Self.boxPost(uuid: uuid(81), in: "02tribe", box: url, proposals: Self.boxStub("p-own"), at: 1_800_000_000_000))
        #expect(watch.kept[key]?.post == nil && watch.orgCards.map(\.kept.record.id) == ["p-own"], "the list's card stays the list's")

        // Not listed (as on the iPhone): the post's card is read, and stays its title.
        watch.close()
        let phone = TempProfile()
        let other = await makeWatch(try phone.storage()) { clock.now }
        other.boxes = boxes
        other.listsPending = false
        other.noticed(try Self.boxPost(uuid: uuid(82), in: "02tribe", box: url, proposals: Self.boxStub("p-own"), at: 1_800_000_000_000))
        await other.tick()
        #expect(state.seen.last?.hasPrefix("GET /proposals/p-own ") == true)
        #expect(other.kept[key]?.record.isStub == true && other.tribeDecider(key) == .notHere && other.tribeNote(key) == nil)
        await other.answerInTribe(key, accept: true)
        #expect(state.decisions.isEmpty)

        // The post first, then the Mac's list: the list's card takes its place, never under the post.
        other.close()
        let mac = TempProfile()
        let third = await makeWatch(try mac.storage()) { clock.now }
        third.boxes = boxes
        third.noticed(try Self.boxPost(uuid: uuid(83), in: "02tribe", box: url, proposals: Self.boxStub("p-own"), at: 1_800_000_000_000))
        #expect(third.kept[key]?.post != nil)
        await third.tick()
        #expect(third.kept[key]?.post == nil && third.orgCards.map(\.kept.record.id) == ["p-own"])
    }

    /// A post naming a box not linked here: its title and "<host> isn't
    /// linked here", and nothing sent there, read or decided, whatever is asked.
    @Test func nothingGoesToABoxNotLinkedHere() async throws {
        let storage = try profile.storage()
        let (state, stub, url) = try await standInBox()
        defer { stub.stop() }
        state.add("p-far", actor: "ada-3f9a", conversation: Self.boxConversation)
        let boxes = try linkedBoxes([])
        defer { boxes.close() }
        let watch = await makeWatch(storage)
        watch.boxes = boxes
        let key = ProposalKey(source: .box(try #require(URL(string: url))), id: "p-far")
        watch.noticed(try Self.boxPost(uuid: uuid(91), in: "02tribe", box: url, proposals: Self.boxStub("p-far"), at: 1_800_000_000_000))
        await watch.tick()
        watch.opened(key)
        await watch.tick()
        await watch.answerInTribe(key, accept: true)
        await watch.decide(key, accept: true)
        #expect(stub.requests.isEmpty)
        #expect(watch.kept[key]?.record.isStub == true && watch.tribeNote(key) == "127.0.0.1 isn't linked here")
        #expect(watch.tribeDecider(key) == .notHere && watch.orgName(key.source) == "127.0.0.1")
    }

    /// A box that no longer takes the token kept (401): renewed once, by
    /// signing again, and the card read and decided with the new one.
    @Test func aRefusedTokenIsRenewedOnceAndTheCardFills() async throws {
        let storage = try profile.storage()
        let (state, stub, url) = try await standInBox()
        defer { stub.stop() }
        state.add("p-box-1", actor: "ada-3f9a", conversation: Self.boxConversation)
        state.take(token: "strut-person.renewed")
        let boxes = try linkedBoxes([url])
        defer { boxes.close() }
        let watch = await makeWatch(storage)
        watch.boxes = boxes
        watch.listsPending = false
        let key = ProposalKey(source: .box(try #require(URL(string: url))), id: "p-box-1")
        watch.noticed(try Self.boxPost(uuid: uuid(95), in: "02tribe", box: url, proposals: Self.boxStub("p-box-1"), at: 1_800_000_000_000))
        await watch.tick()
        #expect(state.seen == ["GET /proposals/p-box-1 \(BoxFixture.box(url).token)", "GET /people/challenge -", "POST /people/token -",
                               "GET /proposals/p-box-1 strut-person.renewed"], "\(state.seen)")
        #expect(watch.kept[key]?.record.isStrutsRecord == true && boxes.links.first?.token == "strut-person.renewed")
        await watch.answerInTribe(key, accept: false)
        #expect(state.decisions == ["p-box-1 reject"] && state.seen.filter { $0.hasPrefix("POST /people/token") }.count == 1)
    }

    /// One only an admin accepts (`approver: "admin"`): Reject alone, and
    /// why (D5); an accept is never sent, and one strut refuses as an
    /// admin's (its step gained it since) says the same. A workspace's
    /// card at the end of the chat says it too.
    @Test func anAdminOnlyCardOffersRejectAloneAndNeverSendsAnAccept() async throws {
        let storage = try profile.storage()
        let (state, stub, url) = try await standInBox()
        defer { stub.stop() }
        state.add("p-admin", actor: "ada-3f9a", conversation: Self.boxConversation, adminOnly: true)
        state.add("p-late", actor: "ada-3f9a", conversation: Self.boxConversation)
        state.requireAdmin("p-late")
        let boxes = try linkedBoxes([url])
        defer { boxes.close() }
        let watch = await makeWatch(storage)
        watch.boxes = boxes
        watch.listsPending = false
        let source = ProposalSource.box(try #require(URL(string: url)))
        let admin = ProposalKey(source: source, id: "p-admin"), late = ProposalKey(source: source, id: "p-late")
        watch.noticed(try Self.boxPost(uuid: uuid(97), in: "02tribe", box: url,
                                       proposals: "[" + Self.boxStub("p-admin").dropFirst().dropLast() + "," + Self.boxStub("p-late").dropFirst(), at: 1_800_000_000_000))
        await watch.tick()
        #expect(watch.onlyAdminAccepts(admin) == "Only an admin of 127.0.0.1 can accept this." && watch.onlyAdminAccepts(late) == nil)
        // A copy of the post coming round again (another device's, a scan read again) keeps strut's word.
        watch.noticed(try Self.boxPost(uuid: uuid(97), in: "02tribe", box: url,
                                       proposals: "[" + Self.boxStub("p-admin").dropFirst().dropLast() + "," + Self.boxStub("p-late").dropFirst(), at: 1_800_000_000_000))
        #expect(watch.onlyAdminAccepts(admin) != nil, "the post never says who may accept it")
        let words = #"[{"id":"p-admin","step":"other/step","title":"Something else","status":"pending","url":"/proposals/p-admin"}]"#
        watch.noticed(try Self.boxPost(uuid: uuid(97), in: "02tribe", box: url, proposals: words, at: 1_800_000_000_000))
        #expect(watch.kept[admin]?.record.title == "Let Board read your calendar" && watch.kept[admin]?.record.step == "app/grant",
                "strut's title and step stand over the post's")
        await watch.decide(admin, accept: true)
        #expect(state.decisions.isEmpty && watch.notes[admin] == "Only an admin of 127.0.0.1 can accept this.")
        await watch.decide(admin, accept: false)
        #expect(state.decisions == ["p-admin reject"] && watch.kept[admin]?.record.status == .rejected)
        await watch.decide(late, accept: true)
        #expect(watch.notes[late] == "Only an admin of 127.0.0.1 can accept this." && watch.kept[late]?.record.status == .pending)
    }

    /// On the Mac, the person's own pending proposals on each linked box
    /// join the workspaces' at the end of the agent chat, under its short
    /// name, decided there; the iPhone reads no list (D6).
    @Test func aBoxsPendingProposalsJoinTheEndOfTheChatOnTheMacOnly() async throws {
        let storage = try profile.storage()
        let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
        let (state, stub, url) = try await standInBox()
        defer { stub.stop() }
        state.add("p-mine", actor: "ada-3f9a", conversation: "ada-3f9a/chat-7")
        let boxes = try linkedBoxes([url])
        defer { boxes.close() }
        let phoneProfile = TempProfile()
        let phone = await makeWatch(try phoneProfile.storage()) { clock.now }
        phone.boxes = boxes
        phone.listsPending = false
        await phone.tick()
        #expect(state.seen.isEmpty && phone.orgCards.isEmpty)
        phone.close()

        let watch = await makeWatch(storage) { clock.now }
        watch.boxes = boxes
        await watch.tick()
        let key = ProposalKey(source: .box(try #require(URL(string: url))), id: "p-mine")
        #expect(state.seen == ["GET /proposals?status=pending \(BoxFixture.box(url).token)"])
        #expect(watch.orgCards.map(\.key) == [key] && watch.orgCards.first?.org == "127.0.0.1")
        await watch.decide(key, accept: true)
        #expect(state.decisions == ["p-mine accept"] && watch.kept[key]?.record.status == .applied)
    }

    /// A box as the watch reads it: its proposals by id, the token it takes
    /// (a renewal makes another), the decisions taken, and every request
    /// as "<method> <path> <bearer>" ("-" for none).
    private final class BoxState: @unchecked Sendable {
        private struct Proposal {
            var status: String
            var actor: String
            var conversation: String
            var adminOnly: Bool
        }

        private let lock = NSLock()
        private var proposals: [String: Proposal] = [:]
        private var adminRequired: Set<String> = []
        private var token = ""
        private var decided: [String] = []
        private var requests: [String] = []
        var decisions: [String] { lock.withLock { decided } }
        var seen: [String] { lock.withLock { requests } }

        func take(token: String) { lock.withLock { self.token = token } }
        func add(_ id: String, actor: String, conversation: String, adminOnly: Bool = false) {
            lock.withLock { proposals[id] = Proposal(status: "pending", actor: actor, conversation: conversation, adminOnly: adminOnly) }
        }
        func set(_ id: String, status: String) { lock.withLock { proposals[id]?.status = status } }
        /// strut refuses an accept of `id` as an admin's, though its record says nothing of it.
        func requireAdmin(_ id: String) { lock.withLock { _ = adminRequired.insert(id) } }

        private func json(_ id: String, _ p: Proposal) -> String {
            """
            {"id":"\(id)","step":"app/grant","title":"Let Board read your calendar","status":"\(p.status)",\(p.adminOnly ? #""approver":"admin","# : "")
             "by":{"workflow":"orchestrator","runId":"r1","actor":"\(p.actor)","conversation":"\(p.conversation)"},"input":{"app":"board"},
             "card":{"v":1,"title":"Let Board read your calendar","fields":[{"label":"Reads","value":"Your calendar","danger":true}],
                     "actions":{"accept":"Grant","reject":"Don't grant"},"full":true}}
            """
        }

        func answer(_ request: String) -> (Int, String) {
            lock.withLock {
                let lines = request.components(separatedBy: "\r\n")
                let parts = (lines.first ?? "").split(separator: " ").map(String.init)
                guard parts.count >= 2 else { return (400, "{}") }
                let bearer = lines.first { $0.hasPrefix("Authorization: Bearer ") }.map { String($0.dropFirst("Authorization: Bearer ".count)) }
                requests.append("\(parts[0]) \(parts[1]) \(bearer ?? "-")")
                if parts[1] == "/people/challenge" {
                    return (200, #"{"challenge":"\#(BoxFixture.challenge(host: "127.0.0.1", actor: nil, name: nil, exp: BoxFixture.later))","exp":1}"#)
                }
                if parts[1] == "/people/token" {
                    token = "strut-person.renewed"
                    return (200, BoxFixture.answer(token: token, exp: BoxFixture.later))
                }
                guard bearer == token else { return (401, #"{"error":"unauthorized"}"#) }
                if parts[0] == "GET", parts[1] == "/proposals?status=pending" {
                    // A person token lists its own threads alone.
                    let own = proposals.filter { $0.value.status == "pending" && !$0.value.conversation.hasPrefix("host/") }
                    return (200, #"{"proposals":[\#(own.sorted { $0.key < $1.key }.map { json($0.key, $0.value) }.joined(separator: ","))]}"#)
                }
                let path = parts[1].split(separator: "/").map(String.init)
                guard path.count >= 2, path[0] == "proposals", var p = proposals[path[1]] else { return (404, #"{"error":"No proposal"}"#) }
                if parts[0] == "GET", path.count == 2 { return (200, json(path[1], p)) }
                guard parts[0] == "POST", path.count == 3, path[2] == "decide" else { return (404, "{}") }
                let accept = request.contains(#""action":"accept""#)
                if accept, p.adminOnly || adminRequired.contains(path[1]) {
                    return (403, #"{"error":"admin_required: only an admin of this strut server accepts \"Let Board read your calendar\" (app/grant) — ask one to accept it. You may still reject it."}"#)
                }
                guard p.status == "pending" else { return (409, #"{"error":"decided","proposal":\#(json(path[1], p))}"#) }
                decided.append("\(path[1]) \(accept ? "accept" : "reject")")
                p.status = accept ? "applied" : "rejected"
                proposals[path[1]] = p
                return (200, json(path[1], p))
            }
        }
    }
}
