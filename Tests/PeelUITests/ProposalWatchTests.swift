import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport
@testable import PeelUI

/// The proposals' watch (`ProposalWatch`): what it keeps and re-reads for
/// Peel's own local strut proposals, and that server-originated proposals are
/// purged on open and ignored.
/// Each test a minute at most: one that stops answering fails by its name
/// rather than holding up the whole run.
@MainActor @Suite(.timeLimit(.minutes(1)))
struct ProposalWatchTests {
    let profile = TempProfile()

    private func record(_ id: String, status: ProposalRecord.Status = .pending, actor: String? = "tom", step: String = "graph/create-node") -> ProposalRecord {
        ProposalRecord(id: id, step: step, title: "Add Concept: \(id)", status: status, createdAt: Date(timeIntervalSince1970: 1_800_000_000),
                       by: .init(workflow: "orchestrator", runId: "r1", actor: actor), input: .object(["name": .string(id)]))
    }

    /// A watch over `storage` with a clock of its own.
    private func makeWatch(_ storage: Storage, now: @escaping @MainActor () -> Date = { Date() }) async -> ProposalWatch {
        let watch = ProposalWatch()
        watch.now = now
        await watch.open(storage)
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

    /// Opening the watch purges any previously cached server-originated proposals
    /// from SQLite while keeping local proposals intact, and `keep` ignores
    /// non-local proposals.
    @Test func serverProposalsArePurgedOnOpenAndIgnored() async throws {
        let storage = try profile.storage()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let box = ProposalSource.box(try #require(URL(string: "https://acme.example.com")))
        try storage.keepProposal(KeptProposal(source: .local, record: record("p-local"), request: "proposal:p-local", readAt: t0))
        try storage.keepProposal(KeptProposal(source: box, record: record("p-org"), readAt: t0))
        try storage.keepProposal(KeptProposal(source: box, record: record("p-tribe"), readAt: t0,
                                              post: TribePost(tribe: "02tribe", uuid: uuid(1), poster: "Jamie")))

        let watch = await makeWatch(storage) { t0 }
        #expect(Set(watch.kept.keys) == [ProposalKey(source: .local, id: "p-local")])
        #expect(try storage.proposals().map(\.key) == [ProposalKey(source: .local, id: "p-local")])

        watch.keep(record("p-org-new"), source: box)
        #expect(watch.kept[ProposalKey(source: box, id: "p-org-new")] == nil)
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
