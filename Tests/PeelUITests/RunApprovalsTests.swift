import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport
@testable import PeelUI

/// The approval screen's model against a real store on loopback: only a
/// store set up here is asked, nothing is sent without the person, and one
/// approval is one request.
@MainActor @Suite(.timeLimit(.minutes(1)))
struct RunApprovalsTests {
    typealias F = RunFixture

    private typealias Store = RunStoreStub

    private let kept = F.Item()
    private let presence = F.Presence()

    private func open(_ store: Store) throws -> RunApprovals {
        let approvals = RunApprovals()
        approvals.open(kept: kept, keeper: FileApprovalKey(file: F.Item(F.mine.rawRepresentation), checker: presence), allowsLoopback: true)
        #expect(approvals.add(setup: F.setup(store.url)))
        let fixture = F(date: Date())
        #expect(approvals.add(permission: fixture.permission, to: approvals.stores[0]))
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
        approvals.take(F.link(store: store.url))
        guard case .asking(let review, nil) = try await settled(approvals) else { throw PeelError("not asking: \(String(describing: approvals.stage))") }
        return review
    }

    @Test func aLinkToAStoreNotSetUpHereIsNeverFollowed() async throws {
        let (mine, theirs) = (try await Store(), try await Store())
        let approvals = try open(mine)
        theirs.objects.withLock { [objects = mine.objects.withLock { $0 }] in $0 = objects }
        approvals.take(F.link(store: theirs.url))
        guard case .refused = try await settled(approvals) else { Issue.record("shown"); return }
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
        again.open(kept: kept, keeper: FileApprovalKey(file: F.Item(F.mine.rawRepresentation), checker: presence), allowsLoopback: true)
        for approvals in [approvals, again] {
            approvals.take(F.link(store: store.url))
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
        #expect(store.requests.isEmpty && approvals.stores[0].approved.isEmpty)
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

    /// A list that can't be read now is not replaced by a new one.
    @Test func storesThatCannotBeReadAreNotWrittenOver() {
        let kept = F.Item(Data("not a list".utf8))
        let approvals = RunApprovals()
        approvals.open(kept: kept, keeper: FileApprovalKey(file: F.Item(F.mine.rawRepresentation), checker: presence), allowsLoopback: false)
        #expect(approvals.publicKey == F.mine.publicKey.rawRepresentation)
        #expect(!approvals.add(setup: F.setup()) && kept.data == Data("not a list".utf8))
    }

    /// A page can open links as fast as it likes: the request being read stays.
    @Test func anotherLinkNeverReplacesTheRequestOnScreen() async throws {
        let store = try await Store()
        let approvals = try open(store)
        let review = try await review(approvals, store)
        let other = String(repeating: "1", count: 32)
        store.objects.withLock { $0["servers/lsp/proposals/\(other).json"] = F().draft(F.openChannel, F.openInput, id: other) }
        approvals.take(F.link(store: store.url, proposal: other))
        #expect(approvals.stage == .asking(review, problem: nil))
    }

    /// A link opened while Peel is locked waits; locking takes the screen away.
    @Test func aLinkWaitsForTheAccount() async throws {
        let store = try await Store()
        _ = try open(store)
        let approvals = RunApprovals()
        approvals.take(F.link(store: store.url))
        #expect(approvals.stage == nil)
        approvals.open(kept: kept, keeper: FileApprovalKey(file: F.Item(F.mine.rawRepresentation), checker: presence), allowsLoopback: true)
        guard case .asking = try await settled(approvals) else { Issue.record("not asking"); return }
        approvals.close()
        #expect(approvals.stage == nil && approvals.stores.isEmpty && approvals.publicKey == nil)
    }

    /// The server set up from this Mac: picked by the port Peel's own tunnel
    /// has, approved with that server's key, and sent through a later tunnel.
    @Test func approvesForTheServerSetUpHereWhileItsTunnelRuns() async throws {
        let (first, second) = (try await Store(), try await Store())
        var setup = try ServerFixture.setup()
        let offer = try ServerFixture.offer(for: setup)
        setup.keep(try await setup.approval(server: "garden", signKey: ServerFixture.signKey, now: Date()) { _ in offer }.sign(with: ServerFixture.keeper(), reason: ""))
        let trust = try #require(setup.store(port: 1, token: "t")?.trust), id = F.proposal
        var signed = try ServerFixture.setup(ServerFixture.file(workflows: "[\(ServerFixture.water)]"))
        signed.keep(try await signed.approval(server: "garden", signKey: ServerFixture.signKey, now: Date()) { _ in offer }.sign(with: ServerFixture.keeper(), reason: ""))
        let workflow = try #require(signed.unsent["servers/garden/workflows/water.json"])
        let water = try RunSigned(workflow).action.body
        let objects = ["servers/garden/proposals/\(id).json": F(date: Date()).draft(water, "{}"),
                       "servers/garden/workflows/water.json": workflow]
        first.objects.withLock { $0 = objects }

        let approvals = RunApprovals()
        approvals.open(kept: kept, keeper: FileApprovalKey(file: F.Item(F.mine.rawRepresentation), checker: presence), allowsLoopback: false)
        let link = F.link(store: first.url, server: "garden")
        approvals.take(link)
        guard case .refused = try await settled(approvals) else { Issue.record("shown with no tunnel"); return }
        #expect(first.stub.requests.isEmpty)

        var noted: [RunStore] = []
        func own(_ store: Store) throws -> RunApprovals.Own {
            RunApprovals.Own(store: try #require(setup.store(port: Int(store.stub.port), token: "store-secret")),
                             keeper: ServerFixture.keeper(presence)) { noted.append($0) }
        }
        approvals.use(own: try own(first))
        approvals.take(link)
        guard case .asking(let review, nil) = try await settled(approvals) else { Issue.record("\(String(describing: approvals.stage))"); return }
        #expect(review.title == "Water the garden")
        first.down.withLock { $0 = true }
        approvals.approve()
        guard case .unsent = try await settled(approvals) else { Issue.record("sent"); return }
        approvals.use(own: try own(second))
        approvals.sendAgain()
        #expect(try await settled(approvals) == .sent(review))
        let sent = try #require(second.objects.withLock { $0["servers/garden/requests/\(id).json"] })
        try RunSigned(sent).check(.request, server: "garden", trust: trust, now: Date())
        #expect(presence.reasons.count == 1 && noted.count == 1 && approvals.stores.isEmpty)
        #expect(noted.first?.hasApproved("garden", id) == true)
    }
}
