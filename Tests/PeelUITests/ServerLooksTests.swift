import CryptoKit
import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport
@testable import PeelUI

/// An hour of looking, against a store on loopback and a stand-in for the
/// runner behind it (`LookFixture`): one yes covers the looks it named and
/// nothing else, and is over when it says.
@MainActor @Suite(.timeLimit(.minutes(1)))
struct ServerLooksTests {
    typealias F = RunFixture
    typealias L = LookFixture

    private let presence = F.Presence()

    /// This Mac, let in with a code whose permission says `fixture`, and its server.
    private func open(_ change: (inout F) -> Void = { _ in }, actions: [SignedJSON] = L.all) async throws -> (looks: ServerLooks, approvals: RunApprovals, store: RunStoreStub) {
        let store = try await RunStoreStub()
        store.objects.withLock { $0 = L.objects(actions) }
        let approvals = RunApprovals()
        approvals.open(kept: F.Item(), keeper: FileApprovalKey(file: F.Item(F.mine.rawRepresentation), checker: presence))
        approvals.door = store.door
        var fixture = F(date: Date())
        fixture.pass = 1
        change(&fixture)
        try approvals.set(fixture.approval, server: "lsp")
        return (ServerLooks(approvals), approvals, store)
    }

    /// The runner, for as long as `body` goes on.
    private func running<T>(_ store: RunStoreStub, _ body: () async throws -> T) async rethrows -> T {
        let runner = Task.detached {
            while !Task.isCancelled {
                L.run(store)
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        defer { runner.cancel() }
        return try await body()
    }

    private func ask(_ looks: ServerLooks, _ text: String) async -> LookReply { await looks.reply(Data(text.utf8)) }
    private func question(_ looks: ServerLooks) async throws -> ServerLooks.Question {
        while looks.question == nil { try await Task.sleep(for: .milliseconds(5)) }
        return looks.question!
    }

    private static let explain = #"{"look":"explain-bed","input":{"bed":"roses"}}"#
    private static let done = LookReply.done(Data(#"{"dry":true}"#.utf8))

    /// Allows the first look: the hour is on.
    private func begin(_ looks: ServerLooks, _ asked: String = explain) async throws -> LookReply {
        async let first = ask(looks, asked)
        _ = try await question(looks)
        looks.allow()
        return await first
    }

    @Test func listingAsksNobody() async throws {
        let (looks, _, _) = try await open()
        guard case .done(let data) = await ask(looks, "{}"), let list = try? SignedJSON(data) else { Issue.record("no list"); return }
        // Never what changes something, nor what runs by itself.
        let names = list.object?["looks"]?.array?.compactMap { $0.object?["name"]?.string }
        #expect(names == ["explain-bed", "list-beds"])
        let field = list.object?["looks"]?.array?.first?.object?["input"]?.object?["bed"]
        #expect(field == F.json(#"{"label":"Bed","type":"string","pattern":"[a-z]{1,8}"}"#))
        #expect(looks.question == nil && presence.reasons.isEmpty)
    }

    @Test func oneTouchIDCoversTheHour() async throws {
        let (looks, _, store) = try await open()
        try await running(store) {
            async let first = ask(looks, Self.explain)
            async let second = ask(looks, #"{"look":"list-beds"}"#)
            let plan = try await question(looks).plan
            #expect(plan.server == "lsp" && plan.hours == 1 && plan.looks.map(\.title) == ["Look closer at bed …", "List the beds"])
            #expect(store.requests.isEmpty)
            try await Task.sleep(for: .milliseconds(100))
            looks.allow()
            #expect(await [first, second] == [Self.done, Self.done])
            #expect(await ask(looks, Self.explain) == Self.done)
        }
        #expect(presence.reasons == ["let your assistant look at lsp"])
        let hour = try #require(looks.hour)
        #expect((3500...3600).contains(hour.until.timeIntervalSinceNow))
        #expect(hour.permission.terms.last?.levels == [.look] && hour.permission.grant.last.pass == 0)
        #expect(hour.permission.terms.last?.workflows == ["explain-bed", "list-beds"] && hour.permission.terms.last?.servers == ["lsp"])
        #expect(store.requests.count == 3)
    }

    @Test func aServerSetUpFromThisMacNeedsNoPermissionToHandOn() async throws {
        let (looks, approvals, store) = try await open()
        // Alice's key is one the organization signs with.
        let keeper = FileApprovalKey(file: F.Item(F.alice.rawRepresentation), checker: presence)
        let grant = F(date: Date()).grant(levels: ["look", "fix", "author"], servers: ["lsp"], signer: F.alice, holder: F.pub(F.alice), lasts: 86_400)
        approvals.own = RunApprovals.Own(store: RunStore(trustJSON: F.trust.canonical, grantJSON: grant.canonical, approved: []), keeper: keeper) { _ in }
        let begun = try await running(store) { try await begin(looks) }
        #expect(begun == Self.done)
        #expect(looks.hour?.permission.grant.layers.count == 1)
    }

    @Test func noIsNoAndSignsNothing() async throws {
        let (looks, _, store) = try await open()
        async let first = ask(looks, Self.explain)
        _ = try await question(looks)
        looks.decline()
        #expect(await first == .denied)
        #expect(looks.hour == nil && presence.reasons.isEmpty && store.requests.isEmpty)
    }

    @Test func aCancelledTouchIDCanBeTriedAgain() async throws {
        let (looks, _, store) = try await open()
        presence.present = false
        try await running(store) {
            async let first = ask(looks, Self.explain)
            _ = try await question(looks)
            looks.allow()
            while looks.question?.problem == nil { try await Task.sleep(for: .milliseconds(5)) }
            #expect(looks.hour == nil && store.requests.isEmpty)
            presence.present = true
            looks.allow()
            #expect(await first == Self.done)
        }
    }

    @Test func nobodyThere() async throws {
        let (looks, _, _) = try await open()
        looks.patience = .milliseconds(50)
        #expect(await ask(looks, Self.explain) == .unanswered)
        #expect(looks.question == nil)
    }

    /// Refused here, before anyone is asked: a change, one that runs by
    /// itself, one there is none of, and a value outside its limits.
    @Test func whatIsNoLookIsNeverAskedAbout() async throws {
        let (looks, _, store) = try await open()
        for asked in [#"{"look":"open-channel","input":\#(F.openInput)}"#, #"{"look":"watch"}"#, #"{"look":"nope"}"#,
                      #"{"look":"explain-bed"}"#, #"{"look":"explain-bed","input":{"bed":"ROSES 1"}}"#, #"{"look":"list-beds","server":"other"}"#, "no"] {
            guard case .failed = await ask(looks, asked) else { Issue.record("taken: \(asked)"); continue }
        }
        #expect(looks.question == nil && store.requests.isEmpty)
    }

    /// And by the server, whatever Peel makes of it: the hour's own key can't do more.
    @Test func theServerRefusesAChangeALookNotNamedAndAnotherServer() async throws {
        let (looks, _, store) = try await open(actions: [L.explain, F.openChannel, L.watch])
        let begun = try await running(store) { try await begin(looks) }
        #expect(begun == Self.done)
        let hour = try #require(looks.hour), objects = store.objects.withLock { $0 }
        #expect(throws: LookProblem.self) { try hour.request(RunLook(action: RunAction(L.list)), .object([:]), now: Date()) }
        // Signed with the key all the same, as a broken Peel might.
        let forced = { (name: String, body: SignedJSON, at: String) throws -> Data in
            let key = try #require(Mirror(reflecting: hour).descendant("key") as? Curve25519.Signing.PrivateKey)
            let now = Int64(Date().timeIntervalSince1970)
            let content = BaklavaAction.content(under: hour.permission.grant, place: at, type: "request", id: String(repeating: "ef", count: 16),
                                                from: now, until: now + 60, body: .object(["workflow": .string(name), "workflow_hash": .string(try RunAction(body).hash), "input": .object([:])]))
            return BaklavaAction.sent(content, signed: BaklavaSignatures(by: key.publicKey.rawRepresentation, try key.signature(for: Baklava.message("action", content))),
                                      under: hour.permission.grant).canonical
        }
        #expect(try L.refusal(forced("explain-bed", L.explain, "lsp"), objects, now: Date()) == nil)
        #expect(try L.refusal(forced("open-channel", F.openChannel, "lsp"), objects, now: Date()) == "workflow_not_allowed")
        #expect(try L.refusal(forced("watch", L.watch, "lsp"), objects, now: Date()) == "workflow_not_allowed")
        #expect(try L.refusal(forced("explain-bed", L.explain, "other"), objects, now: Date()) == "wrongPlace")
        #expect(try L.refusal(forced("explain-bed", L.explain, "lsp"), objects, now: hour.until.addingTimeInterval(1)) == "expired")
    }

    @Test func afterTheHourItAsksAgain() async throws {
        let (looks, _, store) = try await open()
        let begun = try await running(store) { try await begin(looks) }
        #expect(begun == Self.done)
        let hour = try #require(looks.hour)
        #expect(throws: LookProblem.over) { try hour.request(RunLook(action: RunAction(L.list)), .object([:]), now: hour.until) }
    }

    /// Never past this Mac's own permission.
    @Test func itEndsWithThisMacsOwnPermission() async throws {
        let (looks, _, store) = try await open { $0.grantLasts = 120 }
        let begun = try await running(store) { try await begin(looks) }
        #expect(begun == Self.done)
        #expect(try #require(looks.hour).until.timeIntervalSinceNow < 121)
    }

    @Test func stopTakesItBackHereAndOnTheServer() async throws {
        let (looks, _, store) = try await open()
        let begun = try await running(store) { try await begin(looks) }
        #expect(begun == Self.done)
        let hour = try #require(looks.hour)
        looks.stop()
        #expect(looks.hour == nil)
        let key = "servers/lsp/revokes/\(hour.id).json"
        while store.objects.withLock({ $0[key] }) == nil { try await Task.sleep(for: .milliseconds(5)) }
        // What was signed before it is refused there too.
        let late = try hour.request(RunLook(action: RunAction(L.list)), .object([:]), now: Date())
        #expect(L.refusal(late.signed.data, store.objects.withLock { $0 }, now: Date()) == "revoked")
        // The next look is a new question.
        let asked = store.requests.count
        async let next = ask(looks, Self.explain)
        _ = try await question(looks)
        looks.decline()
        #expect(await next == .denied && store.requests.count == asked)
    }

    /// A look under way when Stop is pressed is not handed over.
    @Test func stopWhileItLooks() async throws {
        let (looks, _, store) = try await open()
        async let first = ask(looks, Self.explain)
        _ = try await question(looks)
        looks.allow()
        while store.requests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        looks.stop()
        L.run(store)
        guard case .failed = await first else { Issue.record("handed over"); return }
    }

    /// Anyone let in can write there: nothing is signed for being in the store.
    @Test func whatIsOnlyWrittenInTheStoreIsNeverSigned() async throws {
        let (looks, _, store) = try await open()
        let draft = F(date: Date()).draft(L.explain, #"{"bed":"roses"}"#)
        try await running(store) {
            let begun = try await begin(looks)
            #expect(begun == Self.done)
            store.objects.withLock { $0["servers/lsp/proposals/\(F.proposal).json"] = draft }
            #expect(await ask(looks, Self.explain) == Self.done)
        }
        #expect(store.objects.withLock { $0["servers/lsp/requests/\(F.proposal).json"] } == nil)
    }

    /// The store swaps a look for another signed one, or answers in the server's place.
    @Test func theStoreIsNotBelieved() async throws {
        let (looks, _, store) = try await open()
        store.objects.withLock { $0["servers/lsp/workflows/list-beds.json"] = $0["servers/lsp/workflows/explain-bed.json"] }
        guard case .done(let data) = await ask(looks, "{}"), let list = try? SignedJSON(data) else { Issue.record("no list"); return }
        #expect(list.object?["looks"]?.array?.count == 1)
        async let first = ask(looks, Self.explain)
        _ = try await question(looks)
        looks.allow()
        while store.requests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let id = String(store.requests[0].split(separator: "/").last!.dropLast(5))
        store.objects.withLock {
            $0["servers/lsp/results/\(id).json"] = L.signed("result", .object(["id": .string(id), "status": .string("done")]), by: F.stranger)
        }
        #expect(await first == .failed("The answer is not signed by the user's server, so it was not used."))
        store.objects.withLock { $0["servers/lsp/info.json"] = L.signed("info", .object(["workflows": .array([])]), by: F.stranger) }
        guard case .failed = await ask(looks, "{}") else { Issue.record("believed"); return }
    }

    /// A Mac whose code lets it hand on nothing, or only fix, needs a new one.
    @Test func aMacThatMayNotHandOnAsksNobody() async throws {
        for change in [{ $0.pass = 0 }, { $0.levels = ["fix"] }] as [(inout F) -> Void] {
            let (looks, _, store) = try await open(change)
            #expect(await ask(looks, Self.explain) == .failed(LookProblem.notAllowed.description))
            #expect(looks.question == nil && store.requests.isEmpty)
        }
        // One that names its actions hands on only the looks among them.
        let (looks, _, _) = try await open { $0.workflows = ["open-channel", "list-beds"] }
        guard case .done(let data) = await ask(looks, "{}"), let list = try? SignedJSON(data) else { Issue.record("no list"); return }
        #expect(list.object?["looks"]?.array?.compactMap { $0.object?["name"]?.string } == ["list-beds"])
    }

    @Test func removingTheServerEndsAllOfIt() async throws {
        let (looks, approvals, store) = try await open()
        async let first = ask(looks, Self.explain)
        _ = try await question(looks)
        looks.close()
        approvals.door = nil
        #expect(await first == .unanswered)
        #expect(await ask(looks, Self.explain) == .failed(LookProblem.away.description))
        #expect(store.requests.isEmpty && looks.hour == nil)
    }
}
