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

    /// The person's one server, kept where `kept` is, with nothing said of approving yet.
    private func one(_ keeper: (any ApprovalKeeper)? = nil, kept: F.Item? = nil) -> (approvals: RunApprovals, server: RunServer) {
        let approvals = RunApprovals(), keeper = keeper ?? self.keeper
        let server = approvals.add(RunServer(id: "", name: "lsp", kept: kept ?? self.kept, approvalKey: keeper))
        approvals.open(keeper: keeper)
        return (approvals, server)
    }

    private func open(_ store: Store) throws -> (approvals: RunApprovals, server: RunServer) {
        let (approvals, server) = one()
        server.door = store.door
        let fixture = F(date: Date())
        try server.set(fixture.approval, server: "lsp")
        store.objects.withLock { $0 = fixture.objects() }
        return (approvals, server)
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
        let (approvals, _) = try open(mine)
        theirs.objects.withLock { [objects = mine.objects.withLock { $0 }] in $0 = objects }
        for store in [mine, theirs] {
            approvals.take(F.link(store: "http://127.0.0.1:\(store.stub.port)"))
            #expect(try await settled(approvals) == .refused("That approval link doesn't work."))
        }
        #expect(theirs.stub.requests.isEmpty && mine.stub.requests.isEmpty)
    }

    @Test func approvingSendsOneRequestAndNeverASecond() async throws {
        let store = try await Store()
        let (approvals, _) = try open(store)
        let review = try await review(approvals, store)
        approvals.approve()
        #expect(try await settled(approvals) == .sent(review))
        #expect(store.requests.count == 1 && presence.reasons.count == 1)

        // The same link again, after a restart too.
        let (again, same) = one()
        same.door = store.door
        for approvals in [approvals, again] {
            approvals.take(F.link())
            #expect(try await settled(approvals) == .refused("You already approved this request."))
        }
        #expect(store.requests.count == 1)
    }

    @Test func aCancelledTouchIDSendsNothingAndCanBeTriedAgain() async throws {
        let store = try await Store()
        let (approvals, server) = try open(store)
        let review = try await review(approvals, store)
        presence.present = false
        approvals.approve()
        #expect(try await settled(approvals) == .asking(review, problem: "Not approved."))
        #expect(store.requests.isEmpty && server.store?.approved == [])
        presence.present = true
        approvals.approve()
        #expect(try await settled(approvals) == .sent(review))
    }

    /// Declining signs nothing and leaves only the word that it was declined.
    @Test func decliningSaysSoAndSignsNothing() async throws {
        let store = try await Store()
        let (approvals, _) = try open(store)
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
        let (approvals, _) = try open(store)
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
        let (approvals, server) = try open(store)
        let review = try await review(approvals, store)
        if asked { store.down.withLock { $0 = true } } else { server.door = nil }
        approvals.approve()
        guard case .unsent = try await settled(approvals) else { Issue.record("sent"); return }
        store.down.withLock { $0 = false }
        server.door = store.door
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
        try setup.write(to: profile.serverSetup(""))
        try ServerFixture.owner.rawRepresentation.write(to: temp.url.appendingPathComponent("server-owner"))
        let approvals = RunApprovals()
        approvals.take(F.link(server: "garden"))
        approvals.open(profile)
        #expect(try await settled(approvals) == .refused("The server's store didn't answer. Try again."))
    }

    /// Closed before the store ever got it: not lost, the link asks again.
    @Test func anApprovalThatWasNeverSentCanBeGivenAgain() async throws {
        let store = try await Store()
        let (approvals, _) = try open(store)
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
        let (approvals, _) = try open(store)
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
        let (approvals, server) = one(kept: kept)
        #expect(approvals.publicKey == F.mine.publicKey.rawRepresentation)
        #expect(throws: PeelError.self) { try server.set(F(date: Date()).approval, server: "lsp") }
        #expect(kept.data == Data("not a list".utf8))
        try approvals.remove("", andKey: true)
        #expect(kept.data == nil && approvals.publicKey == nil)
    }

    /// The server is asked through its tunnel, at whatever port that has now,
    /// and nobody at all while there is none.
    @Test func theServerIsAskedThroughItsTunnel() async throws {
        let (first, second) = (try await Store(), try await Store())
        let (approvals, server) = try open(first)
        second.objects.withLock { [objects = first.objects.withLock { $0 }] in $0 = objects }
        server.door = nil
        approvals.take(F.link())
        #expect(try await settled(approvals) == .refused("The server's store didn't answer. Try again."))

        server.door = first.door
        let review = try await review(approvals, first)
        // The tunnel came back at another port while the person read.
        server.door = second.door
        approvals.approve()
        #expect(try await settled(approvals) == .sent(review))
        #expect(first.requests.isEmpty && second.requests.count == 1)
        // Kept without the port or the token.
        let written = String(decoding: try #require(kept.data), as: UTF8.self)
        #expect(!written.contains("store-secret") && !written.contains("127.0.0.1"))
    }

    /// Its permission has to be for this key, signed by whom it names.
    @Test func aPermissionThatDoesNotHoldIsNotKept() throws {
        let (approvals, server) = one()
        for (fixture, name, problem) in [
            (F(date: Date(), holder: F.pub(F.stranger)), "lsp", RunProblem.permissionForOtherKey),
            (F(date: Date(), grantSigner: F.stranger), "lsp", .permissionNotTrusted),
            (F(date: Date()), "other", .permissionForOtherServer),
        ] {
            #expect(throws: problem) { try server.set(fixture.approval, server: name) }
        }
        #expect(server.store == nil && kept.data == nil)
        approvals.take(F.link())
        #expect(approvals.stage == .refused("You can't approve anything here yet. Ask for a new code."))
    }

    /// A new code takes the place of the last. One that says nothing of
    /// approving leaves what the same server gave, and nothing of another's.
    @Test func aNewCodeChangesWhatMayBeApproved() async throws {
        let store = try await Store()
        let (approvals, server) = try open(store)
        _ = try await review(approvals, store)
        approvals.approve()
        _ = try await settled(approvals)
        var fixture = F(date: Date())
        fixture.workflows = ["open-channel", "pay-invoice"]
        // A permission for both is given for the one whose code it came with.
        fixture.servers = ["lsp", "other"]
        try server.set(fixture.approval, server: "lsp")
        #expect(server.store?.permission?.workflows == ["open-channel", "pay-invoice"])
        // Still never the same request twice.
        #expect(server.store?.approved == ["lsp/\(F.proposal)"])
        try server.set(nil, server: "lsp", before: "lsp")
        #expect(server.store?.permission?.approves == true)
        try server.set(nil, server: "other", before: "lsp")
        #expect(server.store == nil && kept.data == nil)
    }

    /// Removing the server forgets the key: the next one gets another.
    @Test func removingForgetsTheKey() throws {
        let (approvals, _) = one(FileApprovalKey(file: F.Item(), checker: presence))
        let key = try approvals.makeKey()
        #expect(try approvals.makeKey() == key && approvals.publicKey == key)
        try approvals.remove("", andKey: true)
        #expect(try approvals.makeKey() != key)
    }

    /// A page can open links as fast as it likes: the request being read stays.
    @Test func anotherLinkNeverReplacesTheRequestOnScreen() async throws {
        let store = try await Store()
        let (approvals, _) = try open(store)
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
        let server = approvals.add(RunServer(id: "", name: "lsp", kept: kept, approvalKey: keeper))
        server.door = store.door
        approvals.take(F.link())
        #expect(approvals.stage == nil)
        approvals.open(keeper: keeper)
        guard case .asking = try await settled(approvals) else { Issue.record("not asking"); return }
        approvals.close()
        #expect(approvals.stage == nil && server.store == nil && approvals.publicKey == nil)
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

        let (approvals, server) = one()
        let link = F.link(server: "garden")
        approvals.take(link)
        guard case .refused = try await settled(approvals) else { Issue.record("shown with no server"); return }
        #expect(first.stub.requests.isEmpty)

        var noted: [RunStore] = []
        server.own = RunServer.Own(store: setup.store(through: nil), keeper: ServerFixture.keeper(presence)) { noted.append($0) }
        // No tunnel yet: nobody is asked.
        approvals.take(link)
        guard case .refused = try await settled(approvals) else { Issue.record("shown with no tunnel"); return }
        server.door = first.door(to: "garden")
        approvals.take(link)
        guard case .asking(let review, nil) = try await settled(approvals) else { Issue.record("\(String(describing: approvals.stage))"); return }
        #expect(review.title == "Water the garden")
        first.down.withLock { $0 = true }
        approvals.approve()
        guard case .unsent = try await settled(approvals) else { Issue.record("sent"); return }
        // Between two tunnels it waits, and is not lost.
        server.door = nil
        approvals.sendAgain()
        guard case .unsent = try await settled(approvals) else { Issue.record("lost: \(String(describing: approvals.stage))"); return }
        server.door = second.door(to: "garden")
        approvals.sendAgain()
        #expect(try await settled(approvals) == .sent(review))
        let sent = try #require(second.objects.withLock { $0["servers/garden/requests/\(id).json"] })
        try RunSigned(sent).check(.request, server: "garden", trust: trust, now: Date())
        #expect(presence.reasons.count == 1 && noted.count == 1 && server.store == nil)
        #expect(noted.first?.hasApproved("garden", id) == true)
    }

    // MARK: Several servers

    /// One more server: `name` is what this Mac calls it, `fixture` what its code says.
    private func join(_ approvals: RunApprovals, _ name: String, _ fixture: F) async throws -> (server: RunServer, store: Store) {
        let store = try await Store()
        let server = approvals.add(RunServer(id: name, name: name, kept: F.Item(), approvalKey: keeper))
        server.door = store.door(to: fixture.server)
        try server.set(fixture.approval, server: fixture.server)
        return (server, store)
    }

    /// The request of one is shown, signed and sent for that one alone; the
    /// other, run by the same people, refuses what was signed.
    @Test func anApprovalForOneServerIsRefusedByAnother() async throws {
        let approvals = RunApprovals()
        approvals.open(keeper: keeper)
        let one = F(date: Date()), other = F(date: Date(), server: "shop")
        let (lsp, first) = try await join(approvals, "Node", one), (shop, second) = try await join(approvals, "shop", other)
        first.objects.withLock { $0 = one.objects() }
        second.objects.withLock { $0 = other.objects() }

        approvals.take(F.link())
        guard case .asking(let review, nil) = try await settled(approvals) else { Issue.record("\(String(describing: approvals.stage))"); return }
        #expect(review.shownServer == "Node (lsp)" && review.server == "lsp")
        approvals.approve()
        #expect(try await settled(approvals) == .sent(review))
        #expect(presence.reasons == ["approve “\(review.title)” on Node (lsp)"])
        #expect(first.requests.count == 1 && second.requests.isEmpty)
        #expect(lsp.store?.approved == ["lsp/\(F.proposal)"] && shop.store?.approved == [])

        let sent = try RunSigned(try #require(first.objects.withLock { objects in objects.first { $0.key.contains("/requests/") }?.value }))
        try sent.check(.request, server: "lsp", trust: #require(lsp.store?.trust), now: Date())
        #expect(throws: (any Error).self) { try sent.check(.request, server: "shop", trust: #require(shop.store?.trust), now: Date()) }

        // The same id asked for by the other is a request of its own.
        approvals.take(F.link(server: "shop"))
        guard case .asking(let next, nil) = try await settled(approvals) else { Issue.record("\(String(describing: approvals.stage))"); return }
        #expect(next.shownServer == "shop")
    }

    /// Two that go by one name, run by two organizations, which may share a
    /// name too: the link names no more than that, so the one that has the
    /// request is found, and what is signed for it holds only there.
    @Test(arguments: [F(org: "garden"), F(people: [F.stranger], grantSigner: F.stranger)])
    func ofTwoServersByOneNameTheOneThatAskedIsFound(_ theirs: F) async throws {
        let approvals = RunApprovals()
        approvals.open(keeper: keeper)
        let one = F(date: Date()), other = F(date: Date(), org: theirs.org, people: theirs.people, grantSigner: theirs.grantSigner)
        let (mine, first) = try await join(approvals, "lsp", one), (_, second) = try await join(approvals, "Theirs", other)
        approvals.take(F.link())
        #expect(try await settled(approvals) == .refused(RunProblem.noRequest.description))
        second.objects.withLock { $0 = other.objects() }
        approvals.take(F.link())
        guard case .asking(let review, nil) = try await settled(approvals) else { Issue.record("\(String(describing: approvals.stage))"); return }
        #expect(review.shownServer == "Theirs (lsp)")
        approvals.approve()
        #expect(try await settled(approvals) == .sent(review))
        #expect(first.requests.isEmpty && second.requests.count == 1)
        let sent = try RunSigned(try #require(second.objects.withLock { objects in objects.first { $0.key.contains("/requests/") }?.value }))
        #expect(throws: (any Error).self) { try sent.check(.request, server: "lsp", trust: #require(mine.store?.trust), now: Date()) }

        // Which is why one more by that name, of an organization that is here, is none Peel adds.
        #expect(mine.isMistakable(for: "lsp", one.approval) && !mine.isMistakable(for: "lsp", other.approval))
        #expect(!mine.isMistakable(for: "shop", F(date: Date(), server: "shop").approval))
    }

    /// One organization stays one when its keys changed since the first code,
    /// though neither permission counts under the other's record, and when what
    /// this Mac may approve there ended.
    @Test func aServerOfAnOrganizationThatIsHereIsKnownLater() throws {
        let key = F.mine.publicKey.rawRepresentation, before = F(date: Date())
        let first = try BaklavaTrust(F.trust(before.org))
        let after = F(date: Date(), people: [F.stranger], seq: 2, prev: first.id, grantSigner: F.stranger)
        let (old, new) = (try RunStore(before.approval, server: "lsp", key: key), try RunStore(after.approval, server: "lsp", key: key))
        #expect(throws: BaklavaRefusal.badSignature) { try #require(old.runPermission).check(#require(new.trust), now: Date()) }
        #expect(throws: BaklavaRefusal.badSignature) { try #require(new.runPermission).check(#require(old.trust), now: Date()) }
        #expect(old.isMistakable(for: new) && new.isMistakable(for: old))

        // Its permission is over: made two days ago, for one.
        let long = Date(timeIntervalSinceNow: -2 * 86_400), item = F.Item()
        try RunStore.write(RunStore(F(date: long).approval, server: "lsp", key: key, now: long), to: item)
        let (_, server) = one(kept: item)
        #expect(try #require(server.store?.permission).expires < Date())
        #expect(server.isMistakable(for: "lsp", before.approval) && server.isMistakable(for: "lsp", after.approval))
    }

    /// A permission may name more servers than the one it came with: what is
    /// signed for another is never sent through this one's tunnel.
    @Test func aServerIsAskedOnlyForItself() async throws {
        let approvals = RunApprovals()
        approvals.open(keeper: keeper)
        let (server, store) = try await join(approvals, "shop", F(date: Date(), server: "shop"))
        server.door = store.door(to: "lsp")
        approvals.take(F.link(server: "shop"))
        #expect(approvals.stage == .refused(RunProblem.permissionForOtherServer.description))
        #expect(store.stub.requests.isEmpty)
    }

    /// Removing one takes its request off the screen, and leaves the other
    /// and the key both know this Mac by.
    @Test func removingOneServerLeavesTheOther() async throws {
        let approvals = RunApprovals()
        approvals.open(keeper: keeper)
        let one = F(date: Date()), other = F(date: Date(), server: "shop")
        let (_, first) = try await join(approvals, "lsp", one), (shop, second) = try await join(approvals, "shop", other)
        first.objects.withLock { $0 = one.objects() }
        second.objects.withLock { $0 = other.objects() }
        approvals.take(F.link())
        _ = try await settled(approvals)
        try approvals.remove("lsp", andKey: false)
        #expect(approvals.stage == nil && approvals.servers.map(\.id) == ["shop"])
        #expect(approvals.publicKey == F.mine.publicKey.rawRepresentation && shop.store?.permission != nil)
        approvals.take(F.link(server: "shop"))
        guard case .asking = try await settled(approvals) else { Issue.record("\(String(describing: approvals.stage))"); return }
        try approvals.remove("lsp", andKey: false)
        guard case .asking = approvals.stage else { Issue.record("another's removal took it away"); return }
    }

    /// A Peel that knew one server: what it kept is that server's still, where it was.
    @Test func theOneServerOfBeforeIsCarriedOver() throws {
        let temp = TempProfile(), profile = Profile(developmentAt: temp.url), fixture = F(date: Date())
        try FileManager.default.createDirectory(at: temp.url, withIntermediateDirectories: true)
        let before = try RunStore(fixture.approval, server: "lsp", key: F.mine.publicKey.rawRepresentation)
        try RunStore.write(before, to: FileItem(file: temp.url.appendingPathComponent("run-stores")))
        try F.mine.rawRepresentation.write(to: temp.url.appendingPathComponent("approval-key"))
        let approvals = RunApprovals()
        approvals.open(profile)
        #expect(approvals.servers.map(\.id) == [""] && approvals.servers.first?.store?.trust == before.trust)
        #expect(approvals.publicKey == F.mine.publicKey.rawRepresentation)
    }
}
