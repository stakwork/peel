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
    /// All the servers there are, the one place the steps ask.
    private let approvals = RunApprovals()

    /// This Mac, let in with a code whose permission says `fixture`, and its
    /// server; called again, one more with the same key.
    private func open(_ name: String = "lsp", _ change: (inout F) -> Void = { _ in }, actions: [SignedJSON] = L.all) async throws -> (looks: ServerLooks, server: RunServer, store: RunStoreStub) {
        let store = try await RunStoreStub()
        store.objects.withLock { $0 = L.objects(actions) }
        let keeper = FileApprovalKey(file: F.Item(F.mine.rawRepresentation), checker: presence)
        let server = approvals.add(RunServer(id: name, name: name, kept: F.Item(), approvalKey: keeper))
        approvals.open(keeper: keeper)
        server.door = store.door
        var fixture = F(date: Date())
        fixture.pass = 1
        change(&fixture)
        try server.set(fixture.approval, server: "lsp")
        let looks = server.looks
        looks.reader = { $0.agent ?? "The connected model" }
        looks.retries = [.milliseconds(50)]
        return (looks, server, store)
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

    /// As the step asks, in a turn of its own unless `turn` names one.
    private func ask(_ looks: ServerLooks, _ text: String, turn: String = UUID().uuidString, more: String = "") async -> LookReply {
        let which = approvals.servers.count > 1 ? #","server":"\#(looks.name)""# : ""
        return await approvals.reply(Data((text == "{}" ? text : text.dropLast() + #","turn":"\#(turn)"\#(more)\#(which)}"#).utf8))
    }
    private func question(_ looks: ServerLooks) async throws -> ServerLooks.Question {
        while looks.question == nil { try await Task.sleep(for: .milliseconds(5)) }
        return looks.question!
    }

    private static let explain = #"{"question":"explain-bed","input":{"bed":"roses"}}"#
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
        let names = list.object?["servers"]?.array?.last?.object?["questions"]?.array?.compactMap { $0.object?["name"]?.string }
        #expect(names == ["explain-bed", "list-beds"])
        let field = list.object?["servers"]?.array?.last?.object?["questions"]?.array?.first?.object?["input"]?.object?["bed"]
        #expect(field == F.json(#"{"label":"Bed","type":"string","pattern":"[a-z]{1,8}"}"#))
        #expect(looks.question == nil && presence.reasons.isEmpty)
    }

    @Test func oneTouchIDCoversTheHour() async throws {
        let (looks, _, store) = try await open()
        try await running(store) {
            async let first = ask(looks, Self.explain)
            async let second = ask(looks, #"{"question":"list-beds"}"#)
            let plan = try await question(looks).plan
            #expect(plan.server == "lsp" && plan.minutes == 60 && plan.looks.map(\.title) == ["Look closer at bed …", "List the beds"])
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
        let (looks, server, store) = try await open()
        // Alice's key is one the organization signs with.
        let keeper = FileApprovalKey(file: F.Item(F.alice.rawRepresentation), checker: presence)
        let grant = F(date: Date()).grant(levels: ["look", "fix", "author"], servers: ["lsp"], signer: F.alice, holder: F.pub(F.alice), lasts: 86_400)
        server.own = RunServer.Own(store: RunStore(trustJSON: F.trust.canonical, grantJSON: grant.canonical, approved: []), keeper: keeper) { _ in }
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
        for asked in [#"{"question":"open-channel","input":\#(F.openInput)}"#, #"{"question":"watch"}"#, #"{"question":"nope"}"#,
                      #"{"question":"explain-bed"}"#, #"{"question":"explain-bed","input":{"bed":"ROSES 1"}}"#, #"{"question":"list-beds","server":"other"}"#, "no"] {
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
        let (looks, _, store) = try await open("lsp") { $0.grantLasts = 120 }
        try await running(store) {
            async let first = ask(looks, #"{"question":"list-beds","hours":8}"#)
            // And the question says so.
            let minutes = try await question(looks).plan.minutes
            #expect((1...2).contains(minutes))
            looks.allow()
            #expect(await first == Self.done)
        }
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
        #expect(await first == .stopped)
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
        #expect(list.object?["servers"]?.array?.last?.object?["questions"]?.array?.count == 1)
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
        guard case .done(let none) = await ask(looks, "{}"), let one = try? SignedJSON(none).object?["servers"]?.array?.first?.object else { Issue.record("no list"); return }
        #expect(one["questions"] == nil && one["error"] != nil)
    }

    /// A Mac whose code lets it hand on nothing, or only fix, needs a new one.
    @Test func aMacThatMayNotHandOnAsksNobody() async throws {
        for (name, change) in [("one", { $0.pass = 0 }), ("two", { $0.levels = ["fix"] })] as [(String, (inout F) -> Void)] {
            let (looks, _, store) = try await open(name, change)
            #expect(await ask(looks, Self.explain) == .failed(LookProblem.notAllowed.description))
            #expect(looks.question == nil && store.requests.isEmpty)
        }
        // One that names its actions hands on only the looks among them.
        let (looks, _, _) = try await open("three") { $0.workflows = ["open-channel", "list-beds"] }
        guard case .done(let data) = await ask(looks, "{}"), let list = try? SignedJSON(data) else { Issue.record("no list"); return }
        #expect(list.object?["servers"]?.array?.last?.object?["questions"]?.array?.compactMap { $0.object?["name"]?.string } == ["list-beds"])
    }

    @Test func removingTheServerEndsAllOfIt() async throws {
        let (looks, server, store) = try await open()
        async let first = ask(looks, Self.explain)
        _ = try await question(looks)
        looks.close()
        server.door = nil
        #expect(await first == .unanswered)
        #expect(await ask(looks, Self.explain) == .failed(LookProblem.away.description))
        #expect(store.requests.isEmpty && looks.hour == nil)
    }

    private func revokes(_ store: RunStoreStub) -> Int { store.objects.withLock { $0.keys.count { $0.contains("/revokes/") } } }

    /// Asked again in the same turn, or in one strut wakes by itself, the
    /// person is not: only once they have written again.
    @Test func aNoHoldsForTheTurn() async throws {
        let (looks, _, store) = try await open()
        async let first = ask(looks, Self.explain, turn: "a")
        _ = try await question(looks)
        looks.decline()
        #expect(await first == .denied)
        #expect(await ask(looks, Self.explain, turn: "a") == .denied)
        #expect(await ask(looks, Self.explain, turn: "b", more: #","wake":true"#) == .denied)
        #expect(looks.question == nil && store.requests.isEmpty)
        let begun = try await running(store) { try await begin(looks) }
        #expect(begun == Self.done)
    }

    @Test func aStopHoldsForTheTurn() async throws {
        let (looks, _, store) = try await open()
        try await running(store) {
            let begun = try await begin(looks)
            #expect(begun == Self.done)
            #expect(await ask(looks, Self.explain, turn: "a") == Self.done)
        }
        looks.stop()
        #expect(await ask(looks, Self.explain, turn: "a") == .stopped)
        #expect(await ask(looks, Self.explain, turn: "b", more: #","wake":true"#) == .denied)
        #expect(looks.question == nil)
    }

    private static let codex = #","agent":"codex""#

    /// The question named one model: another is a new question, and has an hour of its own.
    @Test func eachModelHasItsOwnHour() async throws {
        let (looks, _, store) = try await open()
        try await running(store) {
            async let one = ask(looks, Self.explain)
            async let other = ask(looks, Self.explain, more: Self.codex)
            let first = try await question(looks)
            try await Task.sleep(for: .milliseconds(100))
            looks.allow()
            while looks.question == nil || looks.question?.id == first.id { try await Task.sleep(for: .milliseconds(5)) }
            #expect(Set([first.reader, looks.question?.reader]) == ["codex", "The connected model"])
            looks.allow()
            // The one under way while the other was allowed, too.
            #expect(await [one, other] == [Self.done, Self.done])
            for more in ["", Self.codex, "", Self.codex] { #expect(await ask(looks, Self.explain, more: more) == Self.done) }
        }
        #expect(presence.reasons.count == 2)
        // Stop is for both.
        looks.stop()
        #expect(looks.hour == nil)
        while revokes(store) < 2 { try await Task.sleep(for: .milliseconds(5)) }
    }

    /// A no is to the model the question named.
    @Test func aNoToOneModelLeavesTheOther() async throws {
        let (looks, _, store) = try await open()
        try await running(store) {
            let begun = try await begin(looks)
            #expect(begun == Self.done)
            async let other = ask(looks, Self.explain, more: Self.codex)
            _ = try await question(looks)
            looks.decline()
            #expect(await other == .denied)
            #expect(await ask(looks, Self.explain, more: #","wake":true"#) == Self.done)
            #expect(await ask(looks, Self.explain, more: #","wake":true"# + Self.codex) == .denied)
            // Nor does a yes to one undo a no to another.
            async let third = ask(looks, Self.explain, more: #","agent":"goose""#)
            _ = try await question(looks)
            looks.allow()
            #expect(await third == Self.done)
            #expect(await ask(looks, Self.explain, more: #","wake":true"# + Self.codex) == .denied)
        }
        #expect(looks.question == nil)
    }

    /// The last word counts.
    @Test func allowedAfterAStop() async throws {
        let (looks, _, store) = try await open()
        try await running(store) {
            let begun = try await begin(looks)
            #expect(begun == Self.done)
            #expect(await ask(looks, Self.explain, turn: "b") == Self.done)
            async let other = ask(looks, Self.explain, turn: "b", more: Self.codex)
            _ = try await question(looks)
            looks.stop()
            looks.allow()
            #expect(await other == Self.done)
            #expect(await ask(looks, Self.explain, turn: "b", more: Self.codex) == Self.done)
        }
    }

    @Test func anotherCodeTakesTheQuestionDown() async throws {
        let (looks, _, store) = try await open()
        async let first = ask(looks, Self.explain)
        _ = try await question(looks)
        looks.change()
        #expect(await first == .unanswered)
        #expect(looks.question == nil && looks.hour == nil && store.requests.isEmpty)
    }

    /// Built anew within the hour, under the same name and with the same permission: it signs with another key, and is asked about anew.
    @Test func anHourIsNotForAServerBuiltAnew() async throws {
        let (looks, server, store) = try await open()
        let begun = try await running(store) { try await begin(looks) }
        #expect(begun == Self.done && looks.hour != nil)
        let asked = store.requests.count, old = try #require(store.door), new = RunFixture.key(21)
        server.door = RunStore.Door(port: Int(try #require(old.url.port)), token: "store-secret", server: "lsp", signKey: new.publicKey.rawRepresentation.hex)
        let info = L.signed("info", try #require(try SignedJSON(L.info()).object?["body"]), by: new)
        store.objects.withLock { $0["servers/lsp/info.json"] = info }
        async let next = ask(looks, Self.explain)
        _ = try await question(looks)
        #expect(store.requests.count == asked)
        looks.decline()
        #expect(await next == .denied && store.requests.count == asked)
    }

    /// However many questions come first, the step has given up by then: the time
    /// a question has is counted from the asking, not from when it is shown.
    @Test func noQuestionOutlivesWhoAsked() async throws {
        let (looks, _, store) = try await open()
        async let first = ask(looks, Self.explain)
        let shown = try await question(looks)
        async let other = ask(looks, Self.explain, more: Self.codex)
        while looks.askers < 2 { try await Task.sleep(for: .milliseconds(5)) }
        let latest = ContinuousClock.now + looks.patience
        try await Task.sleep(for: .milliseconds(20))
        looks.allow()
        while looks.question == nil || looks.question?.id == shown.id { try await Task.sleep(for: .milliseconds(5)) }
        #expect(try await question(looks).last <= latest)
        looks.decline()
        #expect(await other == .denied)
        L.run(store)
        _ = await first
    }

    /// A look signed again since, under the same name, was not what they saw.
    @Test func aLookThatChangedIsANewQuestion() async throws {
        let (looks, _, store) = try await open()
        try await running(store) {
            let begun = try await begin(looks)
            #expect(begun == Self.done)
            let changed = F.action("explain-bed", title: "Read the gardener's notes on {bed}", steps: "garden/notes",
                                   input: #"{"bed":{"type":"string","pattern":"[a-z]{1,8}","label":"Bed"}}"#, level: "look")
            store.objects.withLock { for (key, data) in L.objects([changed, L.list]) { $0[key] = data } }
            async let next = ask(looks, Self.explain)
            let title = try await question(looks).plan.looks.first?.title
            #expect(title == "Read the gardener's notes on …")
            looks.decline()
            #expect(await next == .denied)
            // One that did not change is still allowed.
            #expect(await ask(looks, #"{"question":"list-beds"}"#) == Self.done)
        }
    }

    @Test func stopReachesTheServerOnceItIsBack() async throws {
        let (looks, server, store) = try await open()
        let begun = try await running(store) { try await begin(looks) }
        #expect(begun == Self.done)
        server.door = nil
        looks.stop()
        try await Task.sleep(for: .milliseconds(120))
        #expect(looks.hour == nil && revokes(store) == 0)
        server.door = store.door
        while revokes(store) == 0 { try await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func removingTellsTheServerFirst() async throws {
        let (looks, server, store) = try await open()
        let begun = try await running(store) { try await begin(looks) }
        #expect(begun == Self.done)
        await looks.leave()
        #expect(revokes(store) == 1 && looks.hour == nil)
        // Until it is gone nobody is asked.
        #expect(await ask(looks, Self.explain) == .failed(LookProblem.away.description))
        #expect(looks.question == nil)
        looks.close()
        // And does not wait for one that is away.
        let again = try await running(store) { try await begin(looks) }
        #expect(again == Self.done)
        server.door = nil
        await looks.leave(within: 0.2)
        #expect(revokes(store) == 1 && looks.hour == nil)
    }

    @Test func allowWithNoConnectionSaysSo() async throws {
        let (looks, server, store) = try await open()
        async let first = ask(looks, Self.explain)
        _ = try await question(looks)
        server.door = nil
        looks.allow()
        #expect(looks.question?.problem == "Your server isn't connected now. Try again in a moment." && looks.question?.approving == false)
        #expect(presence.reasons.isEmpty)
        // Lost while Touch ID is up: said as it is, not as a Stop.
        server.door = store.door
        looks.allow()
        server.door = nil
        #expect(await first == .failed(LookProblem.away.description))
    }

    /// Its port may be another program's once the tunnel ends: nothing more goes there.
    @Test func aLookEndsWithTheTunnel() async throws {
        let (looks, server, store) = try await open()
        async let first = ask(looks, Self.explain)
        _ = try await question(looks)
        looks.allow()
        while store.requests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        server.door = nil
        L.run(store)
        #expect(await first == .failed(LookProblem.away.description))
    }

    // MARK: Several servers

    private func reply(_ text: String) async -> LookReply { await approvals.reply(Data(text.utf8)) }

    /// Each has its own questions, and one that can't be asked says so beside the other.
    @Test func eachServerListsItsOwn() async throws {
        let (_, _, _) = try await open("Node")
        let (_, away, _) = try await open("Shop") { $0.workflows = ["list-beds"] }
        func servers(_ text: String) async throws -> [[String: SignedJSON]] {
            guard case .done(let data) = await reply(text) else { throw PeelError("no list") }
            return try SignedJSON(data).object?["servers"]?.array?.compactMap(\.object) ?? []
        }
        let names = { (one: [String: SignedJSON]) in one["questions"]?.array?.compactMap { $0.object?["name"]?.string } }
        let both = try await servers("{}")
        #expect(both.map { $0["server"]?.string } == ["Node", "Shop"] && both.map(names) == [["explain-bed", "list-beds"], ["list-beds"]])
        away.door = nil
        let one = try await servers("{}")
        #expect(one.map(names) == [["explain-bed", "list-beds"], nil] && one[1]["error"] != nil)
        #expect(try await servers(#"{"server":"Shop"}"#).count == 1)
        #expect(await reply(#"{"server":"other"}"#) == .failed("There is no server other. There are: Node, Shop."))
    }

    /// With several it is never guessed which one was meant, not even while the other is away.
    @Test func aQuestionNamesItsServer() async throws {
        let (node, _, first) = try await open("Node")
        #expect(await reply(#"{"question":"list-beds","server":"other"}"#) == .failed("There is no server other. There are: Node."))
        let (shop, server, second) = try await open("Shop")
        server.door = nil
        #expect(await reply(Self.explain) == .failed("Say which server: Node, Shop."))
        #expect(node.question == nil && shop.question == nil && first.requests.isEmpty && second.requests.isEmpty)
    }

    /// The hour, its key and Stop are one server's: the other is a question of its own.
    @Test func anHourIsForOneServer() async throws {
        let (node, _, first) = try await open("Node"), (shop, _, second) = try await open("Shop")
        try await running(first) {
            async let one = ask(node, Self.explain)
            async let other = ask(shop, Self.explain)
            while node.question == nil || shop.question == nil { try await Task.sleep(for: .milliseconds(5)) }
            // The one asked first stays on screen until it has its answer.
            let shown = try #require(approvals.look), next = shown === node ? shop : node
            #expect(shown.question?.server == shown.name)
            shown.decline()
            #expect(approvals.look === next)
            next.decline()
            #expect(await [one, other] == [.denied, .denied])

            let begun = try await begin(node)
            #expect(begun == Self.done)
        }
        #expect(presence.reasons == ["let your assistant look at Node"])
        #expect(node.hour != nil && shop.hour == nil && second.requests.isEmpty)
        async let again = ask(shop, Self.explain)
        _ = try await question(shop)
        shop.decline()
        #expect(await again == .denied && node.hour != nil)
        node.stop()
        #expect(node.hour == nil && revokes(second) == 0)
    }
}
