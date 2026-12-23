import Foundation
import os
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

    /// strut-run's store: objects behind a token.
    private final class Store: Sendable {
        let objects = OSAllocatedUnfairLock(initialState: [String: Data]())
        let down = OSAllocatedUnfairLock(initialState: false)
        let stub: HTTPStub

        init() async throws {
            stub = try await HTTPStub { [objects, down] _, request in
                let parts = request.components(separatedBy: "\r\n\r\n")
                let line = parts[0].split(separator: " ")
                guard request.lowercased().contains("authorization: bearer store-secret") else { return (401, "") }
                if down.withLock({ $0 }) { return (503, "") }
                let key = String(line[1].dropFirst("/o/".count))
                if line[0] == "PUT" {
                    objects.withLock { $0[key] = Data(parts[1].utf8) }
                    return (204, "")
                }
                return objects.withLock { $0[key] }.map { (200, String(decoding: $0, as: UTF8.self)) } ?? (404, "")
            }
        }

        /// Peel's tunnel to it.
        var door: RunStore.Door? { RunStore.Door(port: Int(stub.port), token: "store-secret") }
        var requests: [String] { objects.withLock { $0.keys.filter { $0.contains("/requests/") } } }
    }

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
}
