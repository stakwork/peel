import Foundation
import os
import Testing
@testable import PeelCore
@testable import PeelTestSupport
@testable import PeelUI

/// The proposals' watch (`ProposalWatch`): what it keeps and draws, how it
/// reads Peel's own strut's records and the boxes' lists, and how it
/// decides a box's as the person.
/// Each test a minute at most: one that stops answering fails by its name
/// rather than holding up the whole run.
@MainActor @Suite(.timeLimit(.minutes(1)))
struct ProposalWatchTests {
    let profile = TempProfile()

    private func record(_ id: String, status: ProposalRecord.Status = .pending, actor: String? = "tom", step: String = "graph/create-node") -> ProposalRecord {
        ProposalRecord(id: id, step: step, title: "Add Concept: \(id)", status: status, createdAt: Date(timeIntervalSince1970: 1_800_000_000),
                       by: .init(workflow: "orchestrator", runId: "r1", actor: actor), input: .object(["name": .string(id)]))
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
}

// MARK: - From a box

/// A box's Jamie's proposals (docs/box-proposals.md): its post's card
/// filled from the box linked here at exactly the post's address, as its
/// member (`Boxes`, a real one on a stand-in strut), only from the record
/// made in the post's conversation; decided on the box by the person that
/// record names; nothing sent to a box not linked here; and on the Mac,
/// the person's own pending ones there at the end of the chat.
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
    /// box with their token; one decided in the Jamie app ended by Jamie's
    /// outcome in the post's thread, never by a stranger's.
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

        // Someone else linked there: the card, no buttons (the post says who).
        let kates = try linkedBoxes([url], actor: "kate-77", folder: "kate")
        defer { kates.close() }
        watch.boxes = kates
        let theirs = watch.tribeDecider(key)
        #expect(theirs == .notHere && !theirs.answers)
        await watch.answerInTribe(key, accept: true)
        #expect(state.decisions.isEmpty, "nothing sent for a card that is not theirs")
        watch.boxes = boxes

        await watch.answerInTribe(key, accept: true)
        #expect(state.decisions == ["p-box-1 accept"] && state.seen.last == "POST /proposals/p-box-1/decide \(token)")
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
    /// admin's (its step gained it since) says the same.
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
        #expect(watch.boxAdmin[source] == false, "older server omitting viewer fails closed")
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
    /// show at the end of the agent chat, under its short name, decided
    /// there; the iPhone reads no list (D6).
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

    /// Dismissing a finished box proposal removes its card from the end of the
    /// agent chat immediately and keeps it hidden across polls and restarts;
    /// dismissing a pending proposal does nothing.
    @Test func aDismissedOrgProposalStaysHiddenAcrossPollsAndReopen() async throws {
        let storage = try profile.storage()
        let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
        let (state, stub, url) = try await standInBox()
        defer { stub.stop() }
        state.add("p-dismiss", actor: "ada-3f9a", conversation: "ada-3f9a/chat-7")
        let boxes = try linkedBoxes([url])
        defer { boxes.close() }

        let watch = await makeWatch(storage) { clock.now }
        watch.boxes = boxes
        await watch.tick()
        let key = ProposalKey(source: .box(try #require(URL(string: url))), id: "p-dismiss")
        #expect(watch.orgCards.map(\.key) == [key])

        // Pending: dismiss is ignored.
        watch.dismiss(key)
        #expect(watch.orgCards.map(\.key) == [key] && watch.kept[key]?.isDismissed == false)

        // Rejected: still visible until dismissed.
        await watch.decide(key, accept: false)
        #expect(watch.kept[key]?.record.status == .rejected && watch.kept[key]?.isOver == true)
        #expect(watch.orgCards.map(\.key) == [key])

        // Dismissed: gone immediately, and stays gone across another poll and a reopen.
        clock.advance(5)
        watch.dismiss(key)
        #expect(watch.orgCards.isEmpty && watch.kept[key]?.dismissedAt == clock.now)

        clock.advance(60)
        await watch.tick()
        #expect(watch.orgCards.isEmpty)

        watch.close()
        await watch.open(storage)
        watch.boxes = boxes
        await watch.tick()
        #expect(watch.kept[key]?.isDismissed == true && watch.orgCards.isEmpty)
    }

    /// A live admin (`viewer.admin == true` on `GET /proposals` or `GET /proposals/:id`)
    /// unlocks Accept on both Mac org cards and iPhone/Mac tribe cards, fetches
    /// and signs a fresh proposal-bound challenge on admin-only Accept, and
    /// sends no signature for rejections or non-admin proposals. `close()`
    /// clears `boxAdmin` back to fail-closed until a live read confirms it again.
    @Test func aLiveAdminUnlocksAcceptAndSignsAFreshProposalChallenge() async throws {
        let storage = try profile.storage()
        let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
        let (state, stub, url) = try await standInBox()
        defer { stub.stop() }
        state.setViewerAdmin(true)
        state.add("p-admin-chat", actor: "ada-3f9a", conversation: "ada-3f9a/chat-7", adminOnly: true)
        state.add("p-admin-rej", actor: "ada-3f9a", conversation: "ada-3f9a/chat-7", adminOnly: true)
        state.add("p-regular", actor: "ada-3f9a", conversation: "ada-3f9a/chat-7")
        state.add("p-admin-tribe", actor: "ada-3f9a", conversation: Self.boxConversation, adminOnly: true)

        let signedChallenges = OSAllocatedUnfairLock<[BoxChallenge]>(initialState: [])
        let boxes = try linkedBoxes([url])
        defer { boxes.close() }
        boxes.sign = { challenge in
            signedChallenges.withLock { $0.append(challenge) }
            return VisitorSignature(key: "02ab", sig: "1f")
        }

        let watch = await makeWatch(storage) { clock.now }
        defer { watch.close() }
        watch.boxes = boxes
        let source = ProposalSource.box(try #require(URL(string: url)))
        let adminChat = ProposalKey(source: source, id: "p-admin-chat")
        let adminRej = ProposalKey(source: source, id: "p-admin-rej")
        let regular = ProposalKey(source: source, id: "p-regular")

        // Fail-closed before any live read.
        #expect(watch.boxAdmin[source] == nil)
        await watch.tick()
        #expect(watch.boxAdmin[source] == true)
        #expect(watch.onlyAdminAccepts(adminChat) == nil && watch.onlyAdminAccepts(adminRej) == nil)

        // Accepting an admin-only proposal fetches and signs a proposal-bound challenge.
        await watch.decide(adminChat, accept: true)
        #expect(watch.kept[adminChat]?.record.status == .applied)
        #expect(state.decisions == ["p-admin-chat accept"])
        let signedForChat = signedChallenges.withLock { $0 }
        #expect(signedForChat.count == 1)
        #expect(signedForChat.first?.proposal == "p-admin-chat" && signedForChat.first?.actor == nil && signedForChat.first?.host == "127.0.0.1")
        #expect(state.acceptedChallenges == [signedForChat[0].text])

        // Rejecting an admin-only proposal and accepting a non-admin proposal send no signature.
        await watch.decide(adminRej, accept: false)
        await watch.decide(regular, accept: true)
        #expect(watch.kept[adminRej]?.record.status == .rejected && watch.kept[regular]?.record.status == .applied)
        #expect(signedChallenges.withLock { $0 }.count == 1, "neither reject nor non-admin accept signs a challenge")

        // iPhone path (`listsPending = false`): `GET /proposals/:id` sets `boxAdmin` and unlocks Accept.
        let phoneProfile = TempProfile()
        let phoneStorage = try phoneProfile.storage()
        let phone = await makeWatch(phoneStorage) { clock.now }
        defer { phone.close() }
        phone.boxes = boxes
        phone.listsPending = false
        let adminTribe = ProposalKey(source: source, id: "p-admin-tribe")
        phone.noticed(try Self.boxPost(uuid: uuid(101), in: "02tribe", box: url, proposals: Self.boxStub("p-admin-tribe"), at: 1_800_000_000_000))
        await phone.tick()
        #expect(phone.boxAdmin[source] == true && phone.onlyAdminAccepts(adminTribe) == nil)

        // Close and reopen fails closed until a live read confirms `viewer.admin` again; opening the card triggers that read.
        phone.close()
        #expect(phone.boxAdmin.isEmpty)
        await phone.open(phoneStorage)
        phone.boxes = boxes
        phone.listsPending = false
        #expect(phone.boxAdmin[source] == nil && phone.onlyAdminAccepts(adminTribe) == "Only an admin of 127.0.0.1 can accept this.")
        phone.opened(adminTribe)
        await phone.tick()
        #expect(phone.boxAdmin[source] == true && phone.onlyAdminAccepts(adminTribe) == nil)

        await phone.answerInTribe(adminTribe, accept: true)
        #expect(phone.kept[adminTribe]?.record.status == .applied)
        #expect(signedChallenges.withLock { $0 }.last?.proposal == "p-admin-tribe")
    }

    /// Bad proposal challenges (wrong host, wrong proposal, or naming an actor)
    /// are refused before signing; mid-session demotion (`403 admin_required:`)
    /// flips `boxAdmin` back to `false` and returns the card to reject-only.
    @Test func badProposalChallengesAreNotSignedAndDemotionResetsBoxAdmin() async throws {
        let storage = try profile.storage()
        let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
        let (state, stub, url) = try await standInBox()
        defer { stub.stop() }
        state.setViewerAdmin(true)
        state.add("p-admin-1", actor: "ada-3f9a", conversation: "ada-3f9a/chat-7", adminOnly: true)

        let signedCount = OSAllocatedUnfairLock(initialState: 0)
        let boxes = try linkedBoxes([url])
        defer { boxes.close() }
        boxes.sign = { _ in
            signedCount.withLock { $0 += 1 }
            return VisitorSignature(key: "02ab", sig: "1f")
        }

        let watch = await makeWatch(storage) { clock.now }
        defer { watch.close() }
        watch.boxes = boxes
        await watch.tick()
        let source = ProposalSource.box(try #require(URL(string: url)))
        let key = ProposalKey(source: source, id: "p-admin-1")
        #expect(watch.boxAdmin[source] == true && watch.onlyAdminAccepts(key) == nil)

        // Wrong host, wrong proposal, missing proposal, or actor present: refused before signing.
        for bad in [
            BoxFixture.challenge(host: "evil.example.com", actor: nil, name: nil, proposal: "p-admin-1", exp: BoxFixture.later),
            BoxFixture.challenge(host: "127.0.0.1", actor: nil, name: nil, proposal: "p-other", exp: BoxFixture.later),
            BoxFixture.challenge(host: "127.0.0.1", actor: nil, name: nil, proposal: nil, exp: BoxFixture.later),
            BoxFixture.challenge(host: "127.0.0.1", actor: "ada-3f9a", name: nil, proposal: "p-admin-1", exp: BoxFixture.later),
        ] {
            state.setBadProposalChallenge(bad)
            await watch.decide(key, accept: true)
            #expect(signedCount.withLock { $0 } == 0, "bad challenge must never be signed")
            #expect(state.decisions.isEmpty && watch.kept[key]?.record.status == .pending)
            #expect(watch.notes[key]?.contains("didn't sign it") == true)
        }
        state.setBadProposalChallenge(nil)

        // Mid-session demotion: server returns 403 admin_required:, resetting boxAdmin to false.
        state.setViewerAdmin(false)
        await watch.decide(key, accept: true)
        #expect(signedCount.withLock { $0 } == 1)
        #expect(watch.boxAdmin[source] == false)
        #expect(watch.onlyAdminAccepts(key) == "Only an admin of 127.0.0.1 can accept this.")
        #expect(watch.notes[key] == "Only an admin of 127.0.0.1 can accept this.")
        #expect(watch.kept[key]?.record.status == .pending && state.decisions.isEmpty)

        // Once reset to non-admin, Accept is blocked locally without signing again; Reject still goes unsigned.
        await watch.decide(key, accept: true)
        #expect(signedCount.withLock { $0 } == 1)
        await watch.decide(key, accept: false)
        #expect(signedCount.withLock { $0 } == 1 && state.decisions == ["p-admin-1 reject"] && watch.kept[key]?.record.status == .rejected)

        // A step that gained `approver: "admin"` since the record was read (`admin_signature_required:`):
        // once confirmed admin, an unsigned accept retries once with a fresh signature and succeeds.
        state.setViewerAdmin(true)
        state.add("p-late-admin", actor: "ada-3f9a", conversation: "ada-3f9a/chat-7")
        state.requireAdmin("p-late-admin")
        clock.advance(60)
        await watch.tick()
        let lateKey = ProposalKey(source: source, id: "p-late-admin")
        #expect(watch.boxAdmin[source] == true && watch.onlyAdminAccepts(lateKey) == nil)
        await watch.decide(lateKey, accept: true)
        #expect(signedCount.withLock { $0 } == 2)
        #expect(watch.kept[lateKey]?.record.status == .applied && state.decisions.last == "p-late-admin accept")
    }

    /// When an admin-only Accept hits a 401 expired bearer token, `Boxes.asMember`
    /// renews the token once and retries with a brand-new proposal challenge.
    @Test func anAdminAcceptRenewingAnExpiredTokenRetriesWithAFreshChallenge() async throws {
        let storage = try profile.storage()
        let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
        let (state, stub, url) = try await standInBox()
        defer { stub.stop() }
        state.setViewerAdmin(true)
        state.add("p-admin-renew", actor: "ada-3f9a", conversation: "ada-3f9a/chat-7", adminOnly: true)

        let signedChallenges = OSAllocatedUnfairLock<[BoxChallenge]>(initialState: [])
        let boxes = try linkedBoxes([url])
        defer { boxes.close() }
        boxes.sign = { challenge in
            signedChallenges.withLock { $0.append(challenge) }
            return VisitorSignature(key: "02ab", sig: "1f")
        }

        let watch = await makeWatch(storage) { clock.now }
        defer { watch.close() }
        watch.boxes = boxes
        await watch.tick()
        let source = ProposalSource.box(try #require(URL(string: url)))
        let key = ProposalKey(source: source, id: "p-admin-renew")
        #expect(watch.boxAdmin[source] == true && watch.onlyAdminAccepts(key) == nil)

        // Expire the bearer token before clicking Accept.
        state.take(token: "strut-person.renewed")
        await watch.decide(key, accept: true)
        #expect(watch.kept[key]?.record.status == .applied)
        #expect(state.decisions == ["p-admin-renew accept"])
        #expect(boxes.links.first?.token == "strut-person.renewed")

        let allSigned = signedChallenges.withLock { $0 }
        // 1st: proposal challenge for old token (401), 2nd: renewal challenge (no proposal), 3rd: fresh proposal challenge for renewed token (200).
        #expect(allSigned.count == 3)
        #expect(allSigned[0].proposal == "p-admin-renew")
        #expect(allSigned[1].proposal == nil && allSigned[1].actor == nil)
        #expect(allSigned[2].proposal == "p-admin-renew")
        #expect(allSigned[0].nonce != allSigned[2].nonce, "retry after 401 must sign a fresh challenge")
        #expect(state.acceptedChallenges == [allSigned[2].text])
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
        private var viewerAdmin: Bool?
        private var badProposalChallenge: String?
        private var challengeSeq = 0
        private var issuedChallenges: [String: String] = [:]
        private var spentChallenges: Set<String> = []
        private var acceptedSigs: [String] = []
        private var token = ""
        private var decided: [String] = []
        private var requests: [String] = []
        var decisions: [String] { lock.withLock { decided } }
        var seen: [String] { lock.withLock { requests } }
        var acceptedChallenges: [String] { lock.withLock { acceptedSigs } }

        func take(token: String) { lock.withLock { self.token = token } }
        func setViewerAdmin(_ admin: Bool?) { lock.withLock { self.viewerAdmin = admin } }
        func setBadProposalChallenge(_ challenge: String?) { lock.withLock { self.badProposalChallenge = challenge } }
        func add(_ id: String, actor: String, conversation: String, adminOnly: Bool = false) {
            lock.withLock { proposals[id] = Proposal(status: "pending", actor: actor, conversation: conversation, adminOnly: adminOnly) }
        }
        func set(_ id: String, status: String) { lock.withLock { proposals[id]?.status = status } }
        /// strut refuses an accept of `id` as an admin's, though its record says nothing of it.
        func requireAdmin(_ id: String) { lock.withLock { _ = adminRequired.insert(id) } }

        private func json(_ id: String, _ p: Proposal, includeViewer: Bool = false) -> String {
            let viewer = includeViewer ? (viewerAdmin.map { #","viewer":{"admin":\#($0)}"# } ?? "") : ""
            return """
            {"id":"\(id)","step":"app/grant","title":"Let Board read your calendar","status":"\(p.status)",\(p.adminOnly ? #""approver":"admin","# : "")
             "by":{"workflow":"orchestrator","runId":"r1","actor":"\(p.actor)","conversation":"\(p.conversation)"},"input":{"app":"board"},
             "card":{"v":1,"title":"Let Board read your calendar","fields":[{"label":"Reads","value":"Your calendar","danger":true}],
                     "actions":{"accept":"Grant","reject":"Don't grant"},"full":true}\(viewer)}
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
                    challengeSeq += 1
                    let ch = BoxFixture.challenge(host: "127.0.0.1", actor: nil, name: nil, nonce: "renew-\(challengeSeq)", exp: BoxFixture.later)
                    return (200, #"{"challenge":"\#(ch)","exp":1}"#)
                }
                if parts[1].hasPrefix("/people/challenge?proposal=") {
                    let proposalID = String(parts[1].dropFirst("/people/challenge?proposal=".count))
                    if let bad = badProposalChallenge {
                        return (200, #"{"challenge":"\#(bad)","exp":\#(BoxFixture.later)}"#)
                    }
                    challengeSeq += 1
                    let ch = BoxFixture.challenge(host: "127.0.0.1", actor: nil, name: nil, proposal: proposalID,
                                                  nonce: "prop-\(challengeSeq)", exp: BoxFixture.later)
                    issuedChallenges[ch] = proposalID
                    return (200, #"{"challenge":"\#(ch)","exp":\#(BoxFixture.later)}"#)
                }
                if parts[1] == "/people/token" {
                    token = "strut-person.renewed"
                    return (200, BoxFixture.answer(token: token, exp: BoxFixture.later))
                }
                guard bearer == token else { return (401, #"{"error":"unauthorized"}"#) }
                if parts[0] == "GET", parts[1] == "/proposals?status=pending" {
                    // A person token lists its own threads alone.
                    let own = proposals.filter { $0.value.status == "pending" && !$0.value.conversation.hasPrefix("host/") }
                    let viewer = viewerAdmin.map { #","viewer":{"admin":\#($0)}"# } ?? ""
                    return (200, #"{"proposals":[\#(own.sorted { $0.key < $1.key }.map { json($0.key, $0.value) }.joined(separator: ","))]\#(viewer)}"#)
                }
                let path = parts[1].split(separator: "/").map(String.init)
                guard path.count >= 2, path[0] == "proposals", var p = proposals[path[1]] else { return (404, #"{"error":"No proposal"}"#) }
                if parts[0] == "GET", path.count == 2 { return (200, json(path[1], p, includeViewer: true)) }
                guard parts[0] == "POST", path.count == 3, path[2] == "decide" else { return (404, "{}") }
                let rawBody = request.components(separatedBy: "\r\n\r\n").last ?? ""
                let body = JSONValue(data: Data(rawBody.utf8))
                let accept = body?["action"]?.string == "accept"
                if accept, p.adminOnly || adminRequired.contains(path[1]) {
                    guard viewerAdmin == true else {
                        return (403, #"{"error":"admin_required: only an admin of this strut server accepts \"Let Board read your calendar\" (app/grant) — ask one to accept it. You may still reject it."}"#)
                    }
                    guard let sig = body?["signature"],
                          let ch = sig["challenge"]?.string,
                          let key = sig["key"]?.string, !key.isEmpty,
                          let s = sig["sig"]?.string, !s.isEmpty else {
                        return (403, #"{"error":"admin_signature_required: accepting this admin proposal with a person token requires a fresh Sphinx key signature"}"#)
                    }
                    guard issuedChallenges[ch] == path[1], !spentChallenges.contains(ch) else {
                        return (401, #"{"error":"unauthorized: invalid or already used proposal challenge"}"#)
                    }
                    spentChallenges.insert(ch)
                    acceptedSigs.append(ch)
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
