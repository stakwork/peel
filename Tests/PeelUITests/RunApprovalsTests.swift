import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport
@testable import PeelUI

/// The approval screen's model against a real store on loopback: only the
/// private server is asked, nothing is sent without the person, and one
/// approval is one request.
@MainActor @Suite(.timeLimit(.minutes(1)))
struct RunApprovalsTests {
    typealias F = RunFixture

    private typealias Store = RunStoreStub

    private let kept = F.Item()
    private let presence = F.Presence()
    private var keeper: FileApprovalKey { FileApprovalKey(file: F.Item(F.mine.rawRepresentation), checker: presence) }

    private func open(_ store: Store) throws -> RunApprovals {
        let approvals = RunApprovals()
        approvals.open(kept: kept, keeper: keeper)
        approvals.door = store.door
        let fixture = F(date: Date())
        try approvals.set(fixture.approval, server: "lsp")
        store.objects.withLock { $0 = fixture.objects() }
        return approvals
    }

    private func settled(_ approvals: RunApprovals) async throws -> RunApprovals.Stage? {
        while true {
            switch approvals.stage {
            case .reading, .approving: try await Task.sleep(for: .milliseconds(5))
            default: return approvals.stage
            }
        }
    }

    private func review(_ approvals: RunApprovals, _ store: Store) async throws -> RunReview {
        approvals.take(F.link())
        guard case .asking(let review, nil) = try await settled(approvals) else { throw PeelError("not asking: \(String(describing: approvals.stage))") }
        return review
    }

    /// An address in a link, the tunnel's own included, is never followed.
    @Test func aLinkToAnAddressIsNeverFollowed() async throws {
        let (mine, theirs) = (try await Store(), try await Store())
        let approvals = try open(mine)
        theirs.objects.withLock { [objects = mine.objects.withLock { $0 }] in $0 = objects }
        for store in [mine, theirs] {
            approvals.take(F.link(store: "http://127.0.0.1:\(store.stub.port)"))
            #expect(try await settled(approvals) == .refused("That approval link doesn't work."))
        }
        #expect(theirs.stub.requests.isEmpty && mine.stub.requests.isEmpty)
    }

    @Test func approvingSendsOneRequestAndNeverASecond() async throws {
        let store = try await Store()
        let approvals = try open(store)
        let review = try await review(approvals, store)
        approvals.approve()
        #expect(try await settled(approvals) == .sent(review))
        #expect(store.requests.count == 1 && presence.reasons.count == 1)

        // The same link again, after a restart too.
        let again = RunApprovals()
        again.open(kept: kept, keeper: keeper)
        again.door = store.door
        for approvals in [approvals, again] {
            approvals.take(F.link())
            #expect(try await settled(approvals) == .refused("You already approved this request."))
        }
        #expect(store.requests.count == 1)
    }

    @Test func aCancelledTouchIDSendsNothingAndCanBeTriedAgain() async throws {
        let store = try await Store()
        let approvals = try open(store)
        let review = try await review(approvals, store)
        presence.present = false
        approvals.approve()
        #expect(try await settled(approvals) == .asking(review, problem: "Not approved."))
        #expect(store.requests.isEmpty && approvals.store?.approved == [])
        presence.present = true
        approvals.approve()
        #expect(try await settled(approvals) == .sent(review))
    }

    /// Declining signs nothing and leaves only the word that it was declined.
    @Test func decliningSaysSoAndSignsNothing() async throws {
        let store = try await Store()
        let approvals = try open(store)
        _ = try await review(approvals, store)
        approvals.decline()
        #expect(approvals.stage == nil)
        let key = "servers/lsp/declined/\(F.proposal).json"
        while store.objects.withLock({ $0[key] }) == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(presence.reasons.isEmpty && store.requests.isEmpty)
        let word = try #require(store.objects.withLock { $0[key] })
        #expect(try SignedJSON(word).object?["id"] == .string(F.proposal))
    }

    /// The store was down: the same signed request goes again, with no second Touch ID.
    @Test func sendingAgainSendsTheSameRequest() async throws {
        let store = try await Store()
        let approvals = try open(store)
        let review = try await review(approvals, store)
        store.down.withLock { $0 = true }
        approvals.approve()
        guard case .unsent(_, let request, _) = try await settled(approvals) else { Issue.record("sent"); return }
        store.down.withLock { $0 = false }
        approvals.sendAgain()
        #expect(try await settled(approvals) == .sent(review))
        #expect(presence.reasons.count == 1)
        #expect(store.objects.withLock { $0[request.key] } == request.data)
    }

    /// It ran out while it waited to be sent: the store would take it, and the server never do it.
    /// Asked for again, it is another request: one the server may have had is never just "ran out".
    @Test(arguments: [true, false]) func whatRanOutIsNotSent(asked: Bool) async throws {
        let store = try await Store()
        let approvals = try open(store)
        let review = try await review(approvals, store)
        if asked { store.down.withLock { $0 = true } } else { approvals.door = nil }
        approvals.approve()
        guard case .unsent = try await settled(approvals) else { Issue.record("sent"); return }
        store.down.withLock { $0 = false }
        approvals.door = store.door
        approvals.sendAgain(at: review.expires)
        let words: RunProblem = asked ? .ranOutUnconfirmed : .ranOut
        #expect(try await settled(approvals) == .refused(words.description))
        #expect(store.requests.isEmpty)
        // Its link opened once more says the same.
        store.objects.withLock { $0 = F(date: Date().addingTimeInterval(-601)).objects() }
        approvals.take(F.link())
        #expect(try await settled(approvals) == .refused(words.description))
    }

    /// The link that started Peel comes before the tunnel to a server set up
    /// here: it can be tried again, and no new code is asked for.
    @Test func aLinkBeforeTheTunnelIsToldToTryAgain() async throws {
        let temp = TempProfile()
        let profile = Profile(developmentAt: temp.url)
        var setup = try ServerFixture.setup()
        let offer = try ServerFixture.offer(for: setup)
        let signing = try await setup.approval(server: "garden", signKey: ServerFixture.signKey, now: Date()) { $0.contains("/offers/") ? offer : nil }
        setup.keep(try await signing.sign(with: ServerFixture.keeper(), reason: "look"))
        try FileManager.default.createDirectory(at: temp.url, withIntermediateDirectories: true)
        try setup.write(to: profile.serverSetup)
        try ServerFixture.owner.rawRepresentation.write(to: temp.url.appendingPathComponent("server-owner"))
        let approvals = RunApprovals()
        approvals.take(F.link(server: "garden"))
        approvals.open(profile)
        #expect(try await settled(approvals) == .refused("The server's store didn't answer. Try again."))
    }

    /// Closed before the store ever got it: not lost, the link asks again.
    @Test func anApprovalThatWasNeverSentCanBeGivenAgain() async throws {
        let store = try await Store()
        let approvals = try open(store)
        let first = try await review(approvals, store)
        store.down.withLock { $0 = true }
        approvals.approve()
        guard case .unsent = try await settled(approvals) else { Issue.record("sent"); return }
        approvals.dismiss()
        store.down.withLock { $0 = false }
        let second = try await review(approvals, store)
        #expect(second.link == first.link)
        approvals.approve()
        #expect(try await settled(approvals) == .sent(second))
        #expect(store.requests.count == 1)
    }

    /// The account closes while Touch ID is up: what it signs goes nowhere.
    @Test func lockingDuringTouchIDSendsNothing() async throws {
        let store = try await Store()
        let approvals = try open(store)
        _ = try await review(approvals, store)
        let (asked, answer) = (AsyncStream<Void>.makeStream(), AsyncStream<Void>.makeStream())
        presence.waiting = { asked.continuation.yield(); for await _ in answer.stream { break } }
        approvals.approve()
        for await _ in asked.stream { break }
        approvals.close()
        answer.continuation.yield()
        try await Task.sleep(for: .milliseconds(100))
        #expect(approvals.stage == nil && store.requests.isEmpty)
    }

    /// What can't be read now is not written over, until it is removed.
    @Test func whatCannotBeReadIsNotWrittenOver() throws {
        let kept = F.Item(Data("not a list".utf8))
        let approvals = RunApprovals()
        approvals.open(kept: kept, keeper: keeper)
        #expect(approvals.publicKey == F.mine.publicKey.rawRepresentation)
        #expect(throws: PeelError.self) { try approvals.set(F(date: Date()).approval, server: "lsp") }
        #expect(kept.data == Data("not a list".utf8))
        try approvals.remove()
        #expect(kept.data == nil && approvals.publicKey == nil)
    }

    /// The server is asked through its tunnel, at whatever port that has now,
    /// and nobody at all while there is none.
    @Test func theServerIsAskedThroughItsTunnel() async throws {
        let (first, second) = (try await Store(), try await Store())
        let approvals = try open(first)
        second.objects.withLock { [objects = first.objects.withLock { $0 }] in $0 = objects }
        approvals.door = nil
        approvals.take(F.link())
        #expect(try await settled(approvals) == .refused("The server's store didn't answer. Try again."))

        approvals.door = first.door
        let review = try await review(approvals, first)
        // The tunnel came back at another port while the person read.
        approvals.door = second.door
        approvals.approve()
        #expect(try await settled(approvals) == .sent(review))
        #expect(first.requests.isEmpty && second.requests.count == 1)
        // Kept without the port or the token.
        let written = String(decoding: try #require(kept.data), as: UTF8.self)
        #expect(!written.contains("store-secret") && !written.contains("127.0.0.1"))
    }

    /// Its permission has to be for this key, signed by whom it names.
    @Test func aPermissionThatDoesNotHoldIsNotKept() throws {
        let approvals = RunApprovals()
        approvals.open(kept: kept, keeper: keeper)
        for (fixture, server, problem) in [
            (F(date: Date(), holder: F.pub(F.stranger)), "lsp", RunProblem.permissionForOtherKey),
            (F(date: Date(), grantSigner: F.stranger), "lsp", .permissionNotTrusted),
            (F(date: Date()), "other", .permissionForOtherServer),
        ] {
            #expect(throws: problem) { try approvals.set(fixture.approval, server: server) }
        }
        #expect(approvals.store == nil && kept.data == nil)
        approvals.take(F.link())
        #expect(approvals.stage == .refused("You can't approve anything here yet. Ask for a new code."))
    }

    /// A new code takes the place of the last. One that says nothing of
    /// approving leaves what the same server gave, and nothing of another's.
    @Test func aNewCodeChangesWhatMayBeApproved() async throws {
        let store = try await Store()
        let approvals = try open(store)
        _ = try await review(approvals, store)
        approvals.approve()
        _ = try await settled(approvals)
        var fixture = F(date: Date())
        fixture.workflows = ["open-channel", "pay-invoice"]
        try approvals.set(fixture.approval, server: "lsp")
        #expect(approvals.store?.permission?.workflows == ["open-channel", "pay-invoice"])
        // Still never the same request twice.
        #expect(approvals.store?.approved == ["lsp/\(F.proposal)"])
        try approvals.set(nil, server: "lsp")
        #expect(approvals.store?.permission?.approves == true)
        try approvals.set(nil, server: "other")
        #expect(approvals.store == nil && kept.data == nil)
    }

    /// Removing the server forgets the key: the next one gets another.
    @Test func removingForgetsTheKey() throws {
        let approvals = RunApprovals()
        approvals.open(kept: kept, keeper: FileApprovalKey(file: F.Item(), checker: presence))
        let key = try approvals.makeKey()
        #expect(try approvals.makeKey() == key && approvals.publicKey == key)
        try approvals.remove()
        #expect(try approvals.makeKey() != key)
    }

    /// A page can open links as fast as it likes: the request being read stays.
    @Test func anotherLinkNeverReplacesTheRequestOnScreen() async throws {
        let store = try await Store()
        let approvals = try open(store)
        let review = try await review(approvals, store)
        let other = String(repeating: "1", count: 32)
        store.objects.withLock { $0["servers/lsp/proposals/\(other).json"] = F().draft(F.openChannel, F.openInput, id: other) }
        approvals.take(F.link(proposal: other))
        #expect(approvals.stage == .asking(review, problem: nil))
    }

    /// A link opened while Peel is locked waits; locking takes the screen away.
    @Test func aLinkWaitsForTheAccount() async throws {
        let store = try await Store()
        _ = try open(store)
        let approvals = RunApprovals()
        approvals.door = store.door
        approvals.take(F.link())
        #expect(approvals.stage == nil)
        approvals.open(kept: kept, keeper: keeper)
        guard case .asking = try await settled(approvals) else { Issue.record("not asking"); return }
        approvals.close()
        #expect(approvals.stage == nil && approvals.store == nil && approvals.publicKey == nil)
    }

    /// The server set up from this Mac: approved with that server's key, not
    /// the one for codes, and sent through a later tunnel.
    @Test func approvesForTheServerSetUpHereWhileItsTunnelRuns() async throws {
        let (first, second) = (try await Store(), try await Store())
        var setup = try ServerFixture.setup()
        let offer = try ServerFixture.offer(for: setup)
        setup.keep(try await setup.approval(server: "garden", signKey: ServerFixture.signKey, now: Date()) { _ in offer }.sign(with: ServerFixture.keeper(), reason: ""))
        let trust = try #require(setup.store(through: nil).trust), id = F.proposal
        var signed = try ServerFixture.setup(ServerFixture.file(workflows: "[\(ServerFixture.water)]"))
        signed.keep(try await signed.approval(server: "garden", signKey: ServerFixture.signKey, now: Date()) { _ in offer }.sign(with: ServerFixture.keeper(), reason: ""))
        let workflow = try #require(signed.unsent["servers/garden/workflows/water.json"])
        let water = try RunSigned(workflow).action.body
        let objects = ["servers/garden/proposals/\(id).json": F(date: Date()).draft(water, "{}"),
                       "servers/garden/workflows/water.json": workflow]
        first.objects.withLock { $0 = objects }

        let approvals = RunApprovals()
        approvals.open(kept: kept, keeper: keeper)
        let link = F.link(server: "garden")
        approvals.take(link)
        guard case .refused = try await settled(approvals) else { Issue.record("shown with no server"); return }
        #expect(first.stub.requests.isEmpty)

        var noted: [RunStore] = []
        approvals.own = RunApprovals.Own(store: setup.store(through: nil), keeper: ServerFixture.keeper(presence)) { noted.append($0) }
        // No tunnel yet: nobody is asked.
        approvals.take(link)
        guard case .refused = try await settled(approvals) else { Issue.record("shown with no tunnel"); return }
        approvals.door = first.door
        approvals.take(link)
        guard case .asking(let review, nil) = try await settled(approvals) else { Issue.record("\(String(describing: approvals.stage))"); return }
        #expect(review.title == "Water the garden")
        first.down.withLock { $0 = true }
        approvals.approve()
        guard case .unsent = try await settled(approvals) else { Issue.record("sent"); return }
        // Between two tunnels it waits, and is not lost.
        approvals.door = nil
        approvals.sendAgain()
        guard case .unsent = try await settled(approvals) else { Issue.record("lost: \(String(describing: approvals.stage))"); return }
        approvals.door = second.door
        approvals.sendAgain()
        #expect(try await settled(approvals) == .sent(review))
        let sent = try #require(second.objects.withLock { $0["servers/garden/requests/\(id).json"] })
        try RunSigned(sent).check(.request, server: "garden", trust: trust, now: Date())
        #expect(presence.reasons.count == 1 && noted.count == 1 && approvals.store == nil)
        #expect(noted.first?.hasApproved("garden", id) == true)
    }
}
