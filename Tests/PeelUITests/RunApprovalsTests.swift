import Foundation
import os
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

        var url: String { "http://127.0.0.1:\(stub.port)" }
        var requests: [String] { objects.withLock { $0.keys.filter { $0.contains("/requests/") } } }
    }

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

    /// The private server is asked through its tunnel, at whatever port that
    /// has now, and nobody at all while there is none.
    @Test func thePrivateServerIsAskedThroughItsTunnel() async throws {
        let (first, second) = (try await Store(), try await Store())
        let fixture = F(date: Date())
        for store in [first, second] { store.objects.withLock { $0 = fixture.objects() } }
        let approvals = RunApprovals()
        approvals.open(kept: kept, keeper: FileApprovalKey(file: F.Item(F.mine.rawRepresentation), checker: presence), allowsLoopback: false)
        #expect(approvals.add(setup: fixture.privateSetup()) && approvals.stores[0].permission?.approves == true)
        #expect(!approvals.add(setup: fixture.privateSetup()))

        approvals.take(F.link(store: "private-server"))
        #expect(try await settled(approvals) == .refused("The server's store didn't answer. Try again."))
        approvals.door = RunStore.Door(port: Int(first.stub.port), token: "store-secret")
        // Its port is nothing a page can name.
        approvals.take(F.link(store: first.url))
        guard case .refused = try await settled(approvals) else { Issue.record("shown"); return }
        #expect(first.stub.requests.isEmpty)

        approvals.take(F.link(store: "private-server"))
        guard case .asking(let review, nil) = try await settled(approvals) else { Issue.record("not asking"); return }
        // The tunnel came back at another port while the person read.
        approvals.door = RunStore.Door(port: Int(second.stub.port), token: "store-secret")
        approvals.approve()
        #expect(try await settled(approvals) == .sent(review))
        #expect(first.requests.isEmpty && second.requests.count == 1)
        // Kept without the port or the token, and approved only once.
        let written = String(decoding: try #require(kept.data), as: UTF8.self)
        #expect(!written.contains("store-secret") && !written.contains("127.0.0.1"))
        approvals.take(F.link(store: "private-server"))
        #expect(try await settled(approvals) == .refused("You already approved this request."))
    }

    /// Its permission has to be for this key, signed by whom it names.
    @Test func aPrivateServersPermissionForAnotherKeyIsNotAdded() throws {
        let approvals = RunApprovals()
        approvals.open(kept: kept, keeper: FileApprovalKey(file: F.Item(F.mine.rawRepresentation), checker: presence), allowsLoopback: false)
        for (fixture, says) in [
            (F(date: Date(), holder: F.pub(F.stranger)), "This permission is for another key."),
            (F(date: Date(), grantSigner: F.stranger), "Your permission isn't signed by this organization."),
        ] {
            #expect(!approvals.add(setup: fixture.privateSetup()) && approvals.problem == says)
        }
        #expect(approvals.stores.isEmpty)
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
}
