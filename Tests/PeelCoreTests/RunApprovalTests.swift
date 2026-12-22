import CryptoKit
import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport

/// Approving a server's requests (docs/strut-run.md; strut-run's
/// docs/FORMATS.md): what is read is what is signed, and anything that does
/// not hold is refused before the person is asked.
struct RunApprovalTests {
    typealias F = RunFixture
    private let mine = F.mine.publicKey.rawRepresentation

    private func store(_ fixture: F = F()) throws -> RunStore {
        var store = try #require(RunStore(setup: F.setup(), allowsLoopback: false))
        try store.add(permission: fixture.permission, key: mine, now: fixture.date)
        return store
    }

    private func load(_ objects: [String: Data], store: RunStore, link: URL = F.link(), at now: Date = F.now) async throws -> RunReview {
        try await RunReview.load(try #require(RunApprovalLink(peelLink: link)), store: store, key: mine, now: { now }) { objects[$0] }
    }

    private func refusal(_ objects: [String: Data], _ fixture: F = F(), link: URL = F.link(), at now: Date = F.now) async -> RunProblem? {
        do {
            _ = try await load(objects, store: store(fixture), link: link, at: now)
            return nil
        } catch { return error as? RunProblem }
    }

    // MARK: The bytes

    /// RFC 8785 as strut-run needs it: keys by UTF-16 unit, its escapes, and
    /// whole numbers as they are.
    @Test func canonicalJSON() throws {
        let read = try SignedJSON(Data(#" { "\uD83D\uDE00":1, "\uFB33":-2, "a":["\u000F\n\/\"\\é",true], "":{} } "#.utf8))
        #expect(String(decoding: read.canonical, as: UTF8.self) == #"{"":{},"a":["\u000f\n/\"\\é",true],"😀":1,""# + "\u{fb33}\":-2}")
    }

    /// Text two readers could take two ways, or that no signature may be over.
    /// (`RunFixtureTests` has strut-run's own.)
    @Test(arguments: ["\"a\nb\"", "", #"{a:1}"#, "truex", #"{"a":1,}"#, String(repeating: "[", count: 5000)])
    func refusesLooseJSON(text: String) {
        #expect(throws: (any Error).self) { try SignedJSON(Data(text.utf8)) }
    }

    /// gatekey's own fixture (Mothership's auth/fixtures/05): Peel signs over
    /// the same bytes, the block before hashed among them, and takes the
    /// signature gatekey made.
    @Test func blocksAreGatekeysByteForByte() throws {
        let first = F.json(##"""
        {"caveats":{"agents":["coder","repair-agent"],"exp":"2026-06-14T09:00:00Z","iat":"2026-05-14T09:00:00Z","nonce":"5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a","run_id":"ua_01h8multisiggrant000000000","user_id":"u_alice"},"next_key":{"alg":"ed25519","key":"d04ab232742bb4ab3a1368bd4615e4e6d0224ab71a016baf8520a332c9778737"},"sig":{"alg":"multisig-v1","sigs":[{"alg":"ecdsa-secp256k1-sha256","key_index":0,"sig":"6cb44d418911acad0a97d189975f5e2ba815bc2919e38518211fae27aac45aa6231cf7ca53e921d84786be3b3811aede6e1dd0322bc62c4d926465bf93af7b92"},{"alg":"ecdsa-secp256k1-sha256","key_index":2,"sig":"b144828db1bdbdfc8298651b99544e50d3ebb9ac3b30d23b475b1c3fc55c842c7fc374e0ed911ee3048fcef941b39b08f97621617f0e9bf82d65b92663e13991"}]}}
        """##), second = F.json(##"""
        {"caveats":{"agent":"coder","exp":"2026-05-14T10:10:00Z","iat":"2026-05-14T10:00:00Z","max_cost_usd":5,"max_steps":100,"nonce":"6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b","run_id":"r_01h8multisigrun00000000000"},"next_key":{"alg":"ed25519","key":"884b8857f4eaa1613c61504db34d4beaf346517a0e31de3cddd4d9b4201d9d0b"},"sig":{"alg":"ed25519","sig":"b897a79c385392911cc9ce640e653849460bb548740af577f179dc546883c2de99413c4407466957f6876e06fb59f378944c6ff97085976369bf0d006cb8900c"}}
        """##)
        let caveats = try #require(second.object?["caveats"]), next = try #require(second.object?["next_key"])
        let bytes = RunChain.signingBytes(organization: "org_acme", previous: first, caveats: caveats, nextKey: next)
        #expect(String(decoding: bytes, as: UTF8.self) == ##"""
        {"caveats":{"agent":"coder","exp":"2026-05-14T10:10:00Z","iat":"2026-05-14T10:00:00Z","max_cost_usd":5,"max_steps":100,"nonce":"6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b","run_id":"r_01h8multisigrun00000000000"},"next_key":{"alg":"ed25519","key":"884b8857f4eaa1613c61504db34d4beaf346517a0e31de3cddd4d9b4201d9d0b"},"org_id":"org_acme","prev":"33bea1818ae652860cc1315f3d823c03db7c6f4cd7acb9c2def05b714cca4b8b"}
        """##)
        let key = try RunKey(#require(first.object?["next_key"]))
        let signature = try #require(second.object?["sig"]?.object?["sig"]?.string)
        #expect(key.signed(bytes, Data(hex: signature)))
        #expect(!key.signed(bytes + [0], Data(hex: signature)))
    }

    /// The system's reader takes these for other days; the runner refuses them.
    @Test(arguments: ["2026-02-30T09:30:00Z", "2026-01-31T24:00:00Z", "2026-01-31T09:30:60Z", "2026-01-31T09:30:00+01:00"])
    func refusesATimeThatIsNone(text: String) throws {
        var fields = try SignedFields(.object(["at": .string(text)]))
        #expect(throws: (any Error).self) { try fields.date("at") }
    }

    // MARK: What is shown and signed

    @Test func showsTheActionAndSignsExactlyThat() async throws {
        let store = try store()
        let review = try await load(F().objects(), store: store)
        #expect(review.server == "lsp" && review.title == "Open a channel of \(100_000.formatted()) sats")
        #expect(review.values.map(\.label) == ["Size in sats", "Speed", "Node"])
        #expect(review.values.map(\.text) == [100_000.formatted(), "normal", "02abcd"])
        #expect(review.payment == nil && review.expires == F.now.addingTimeInterval(600))
        // The author's words, and beside them the step the runner will run.
        #expect(review.effects == ["Opens a channel (cln/open)"] && review.signer == "Alice")

        let presence = F.Presence()
        let keeper = FileApprovalKey(file: F.Item(F.mine.rawRepresentation), checker: presence)
        let sent = try await review.sign(with: keeper, now: { F.now.addingTimeInterval(5) })
        #expect(presence.reasons.count == 1 && presence.reasons[0].contains("lsp"))

        // Read back as the server does, from the bytes alone.
        let envelope = try #require(try SignedJSON(sent.data).object)
        #expect(Set(envelope.keys) == ["v", "kind", "server", "payload", "chain", "sig"])
        #expect(envelope["v"] == .int(1) && envelope["kind"] == .string("request") && envelope["server"] == .string("lsp"))
        let payload = try #require(envelope["payload"]?.object)
        #expect(payload["workflow"] == .string("open-channel") && payload["input"] == F.json(F.openInput))
        #expect(payload["workflow_hash"] == .string(SHA256.hash(data: F.openChannel.canonical).hex))
        #expect(payload["iat"] == .string("2026-11-18T11:08:25Z") && payload["exp"] == .string("2026-11-18T11:18:20Z"))
        // The proposal's own id, where its request and result are looked for.
        #expect(payload["id"] == .string(F.proposal) && sent.key == "servers/lsp/requests/\(F.proposal).json")
        let chain = SHA256.hash(data: try #require(store.chainJSON)).hex
        let body = "{\"chain\":\"\(chain)\",\"payload\":" + String(decoding: SignedJSON.object(payload).canonical, as: UTF8.self) + ",\"server\":\"lsp\"}"
        let signature = try #require(Data(hex: envelope["sig"]?.string ?? ""))
        #expect(F.mine.publicKey.isValidSignature(signature, for: Data("strut-run/v1/request\n".utf8) + Data(body.utf8)))
    }

    /// A payment's amount and payee are the invoice's own, whatever the action says.
    @Test func aPaymentIsReadFromItsInvoice() async throws {
        let review = try await load(F().objects(F.payInvoice, F.payInput(F.invoice)), store: store())
        #expect(review.payment == RunReview.Payment(amountMsat: 2_500_000, payee: F.invoicePayee))
        #expect(review.values.contains { $0.text == F.invoice })
    }

    @Test func aPaymentThatCannotBeReadOrIsTooMuchIsRefused() async {
        #expect(await refusal(F().objects(F.payInvoice, F.payInput(F.openInvoice))) == .badInvoice)
        #expect(await refusal(F().objects(F.payInvoice, F.payInput("lnbcrt1qqqq"))) == .badInvoice)
        var late = F()
        late.date = F.now.addingTimeInterval(7200)
        #expect(await refusal(late.objects(F.payInvoice, F.payInput(F.invoice)), late, at: late.date) == .badInvoice)
        var small = F()
        small.limits = ["sats": 2_499]
        #expect(await refusal(small.objects(F.payInvoice, F.payInput(F.invoice)), small) == .tooMuch)
        small.limits = ["sats": 2_500, "servers": 1]
        #expect(await refusal(small.objects(F.payInvoice, F.payInput(F.invoice)), small) == nil)
    }

    /// A kind of server Peel has never heard of: nothing here knows of AWS.
    @Test func anActionOfAnyKindIsShownAndHeldToItsLimits() async throws {
        var fixture = F()
        fixture.limits = ["servers": 1]
        let input = #"{"name":{"type":"string","enum":["web-1","web-2"],"label":"Server"}}"#
        let restart = F.action("restart", title: "Restart {name}", steps: "aws/restart-server", input: input,
                               does: #"{"aws/restart-server":"Restarts a server"}"#)
        let store = try store(fixture)
        let review = try await load(fixture.objects(restart, #"{"name":"web-1"}"#), store: store)
        #expect(review.title == "Restart web-1" && review.payment == nil)
        #expect(review.effects == ["Restarts a server (aws/restart-server)"])
        // No words from the author: the step still shows. Words for another are refused.
        let silent = F.action("restart", title: "Look at {name}", steps: "aws/restart-server", input: input)
        #expect(try await load(fixture.objects(silent, #"{"name":"web-1"}"#), store: store).effects == ["aws/restart-server"])
        #expect(throws: (any Error).self) {
            try RunAction(F.action("restart", title: "Restart", steps: "aws/restart-server", input: "{}", does: #"{"aws/other":"Looks"}"#))
        }
    }

    // MARK: Refused

    @Test func aChangedActionIsRefused() async throws {
        let path = "servers/lsp/workflows/open-channel.json"
        var objects = F().objects()
        // Another action, properly signed, under the same name.
        let other = F.action("open-channel", title: "Open a channel", steps: "cln/open", input: #"{"id":{"type":"string","pattern":".*","label":"Node"}}"#)
        objects[path] = F().signed(other)
        #expect(await refusal(objects) == .actionChanged)
        // Changed after it was signed.
        let text = String(decoding: F().signed(F.openChannel), as: UTF8.self)
        objects[path] = Data(text.replacing("5000000", with: "9000000").utf8)
        #expect(await refusal(objects) == .actionNotTrusted)
        // Signed by nobody the organization knows, or by someone who may not write actions.
        objects[path] = F().signed(F.openChannel, signer: F.stranger)
        #expect(await refusal(objects) == .actionNotTrusted)
        objects[path] = F().signed(F.openChannel, levels: ["look", "fix"])
        #expect(await refusal(objects) == .actionNotTrusted)
        // By an author for other servers, or other actions.
        objects[path] = F().signed(F.openChannel, servers: ["other"])
        #expect(await refusal(objects) == .actionNotTrusted)
        objects[path] = F().signed(F.openChannel, workflows: ["pay-invoice"])
        #expect(await refusal(objects) == .actionNotTrusted)
        objects[path] = F().signed(F.openChannel, lasts: -1)
        #expect(await refusal(objects) == .actionExpired)
    }

    @Test func anotherServerIsRefused() async throws {
        var objects = F().objects()
        objects["servers/lsp/workflows/open-channel.json"] = F().signed(F.openChannel, server: "other")
        #expect(await refusal(objects) == .actionForOtherServer)
        #expect(await refusal(objects, link: F.link(server: "other")) == .permissionForOtherServer)
    }

    @Test(arguments: [
        (#"{"id":"02abcd","sats":19999,"feerate":"normal"}"#, "Size in sats"),
        (#"{"id":"02abcd","sats":5000001,"feerate":"normal"}"#, "Size in sats"),
        (#"{"id":"02abcd","sats":"100000","feerate":"normal"}"#, "Size in sats"),
        (#"{"id":"02abcd","sats":100000,"feerate":"Normal"}"#, "Speed"),
        (#"{"id":"x02abcd","sats":100000,"feerate":"normal"}"#, "Node"),
        (#"{"id":"02abcd\n","sats":100000,"feerate":"normal"}"#, "Node"),
        (#"{"id":"02abcd","sats":100000}"#, "Speed"),
        (#"{"id":"02abcd","sats":100000,"feerate":"normal","close_to":"bc1q"}"#, "close_to"),
    ])
    func aValueOutsideItsLimitsIsRefused(input: String, label: String) async {
        #expect(await refusal(F().objects(F.openChannel, input)) == .badValue(label))
    }

    /// Text that would read as something else on screen.
    @Test func aValueWithHiddenCharactersIsRefused() async {
        let note = F.action("note", title: "Say {text}", steps: "log", input: #"{"text":{"type":"string","pattern":".*","label":"Text"}}"#)
        #expect(await refusal(F().objects(note, #"{"text":"pay \u202E001"}"#)) == .badValue("Text"))
        for hidden in ["\\u200d", "\\u3164", "\\u2800", "\\ufe0f"] {
            #expect(await refusal(F().objects(note, #"{"text":"a\#(hidden)b"}"#)) == .badValue("Text"), "\(hidden)")
        }
        #expect(await refusal(F().objects(note, #"{"text":"{text} is fine, señor"}"#)) == nil)
    }

    /// A signed pattern that backtracks for hours on the wrong value.
    @Test(.timeLimit(.minutes(1))) func aSlowPatternDoesNotHoldPeel() async {
        let slow = F.action("note", title: "Say it", steps: "log", input: #"{"text":{"type":"string","pattern":"([a-z]+-?)+","label":"Text"}}"#)
        #expect(await refusal(F().objects(slow, #"{"text":"\#(String(repeating: "a", count: 60))!"}"#)) == .badValue("Text"))
    }

    @Test func aPermissionThatDoesNotCoverItIsRefused() async throws {
        var fixture = F()
        fixture.levels = ["look"]
        #expect(await refusal(fixture.objects(), fixture) == .onlyLook)
        fixture = F()
        fixture.workflows = ["pay-invoice"]
        #expect(await refusal(fixture.objects(), fixture) == .actionNotAllowed)
        // It ran out since it was added.
        fixture = F()
        #expect(await refusal(fixture.objects(), fixture, at: F.now.addingTimeInterval(86_401)) == .permissionExpired)
    }

    @Test func onlyAPermissionForThisKeyFromThisOrganizationIsAdded() throws {
        func add(_ change: (inout F) -> Void) -> RunProblem? {
            var fixture = F()
            change(&fixture)
            var store = RunStore(setup: F.setup(), allowsLoopback: false)!
            do { try store.add(permission: fixture.permission, key: mine, now: F.now) } catch { return error }
            return store.permission == nil ? .noPermission : nil
        }
        #expect(add { _ in } == nil)
        #expect(add { $0.holder = F.stranger } == .permissionForOtherKey)
        #expect(add { $0.chainSigner = F.stranger } == .permissionNotTrusted)
        #expect(add { $0.chainLasts = -1 } == .permissionExpired)
        #expect(add { $0.levels = ["look", "root"] } == .permissionNotTrusted)
    }

    @Test func aRequestThatRanOutOrIsNotItsOwnIsRefused() async {
        let path = "servers/lsp/proposals/\(F.proposal).json"
        var objects = F().objects()
        #expect(await refusal(objects, at: F.now.addingTimeInterval(601)) == .ranOut)
        // What is signed never outlives what was asked.
        let late = try? await load(objects, store: store(), at: F.now.addingTimeInterval(500))
        #expect(late?.expires == F.now.addingTimeInterval(600))
        objects[path] = F().draft(F.openChannel, F.openInput, id: String(repeating: "0", count: 32))
        #expect(await refusal(objects) == .unreadable)
        objects[path] = nil
        #expect(await refusal(objects) == .noRequest)
    }

    // MARK: Signing

    @Test func aCancelledOrLateApprovalSignsNothing() async throws {
        let review = try await load(F().objects(), store: store())
        let presence = F.Presence()
        let keeper = FileApprovalKey(file: F.Item(F.mine.rawRepresentation), checker: presence)
        presence.present = false
        await #expect(throws: RunProblem.notConfirmed) { try await review.sign(with: keeper, now: { F.now }) }
        presence.present = true
        await #expect(throws: RunProblem.ranOut) { try await review.sign(with: keeper, now: { F.now.addingTimeInterval(580) }) }
        // A key made again since: not the one the permission names.
        let other = FileApprovalKey(file: F.Item(F.stranger.rawRepresentation), checker: presence)
        await #expect(throws: RunProblem.permissionForOtherKey) { try await review.sign(with: other, now: { F.now }) }
    }

    // MARK: Links

    @Test(arguments: [
        "peel://strut-run/approve?store=https%3A%2F%2Fstore.example.com%2Frun&server=lsp",
        "peel://strut-run/approve?store=https%3A%2F%2Fstore.example.com%2Frun&server=lsp&proposal=00112233445566778899aabbccddeeff&title=Safe",
        "peel://strut-run/approve?store=https%3A%2F%2Fstore.example.com%2Frun&server=..%2Fother&proposal=00112233445566778899aabbccddeeff",
        "peel://strut-run/approve?store=https%3A%2F%2Fstore.example.com%2Frun&server=lsp&proposal=..%2F..%2Fx",
        "peel://strut-run/approve?store=https%3A%2F%2Fu%3Ap%40store.example.com&server=lsp&proposal=00112233445566778899aabbccddeeff",
        "peel://strut-run/approve?store=http%3A%2F%2Fstore.example.com&server=lsp&proposal=00112233445566778899aabbccddeeff",
        "peel://strut-run/sign?store=https%3A%2F%2Fstore.example.com%2Frun&server=lsp&proposal=00112233445566778899aabbccddeeff",
    ])
    func aHostileLinkIsNone(text: String) throws {
        #expect(RunApprovalLink(peelLink: try #require(URL(string: text))) == nil)
    }

    /// A setup Peel can't hold anyone to, or an address it sends no token to.
    @Test func aSetupThatCannotBeTrustedIsRefused() {
        #expect(RunStore(setup: F.setup("http://store.example.com"), allowsLoopback: true) == nil)
        #expect(RunStore(setup: F.setup("http://127.0.0.1:8080"), allowsLoopback: false) == nil)
        #expect(RunStore(setup: F.setup("http://127.0.0.1:8080"), allowsLoopback: true) != nil)
        // The same person twice is not two people.
        let twice = F.setup().replacing(F.bob.publicKey.rawRepresentation.hex, with: F.alice.publicKey.rawRepresentation.hex)
        #expect(RunStore(setup: twice, allowsLoopback: false) == nil)
        let secret = RunStore(setup: F.setup(), allowsLoopback: false)!
        #expect(!"\(secret) \(String(reflecting: secret))".contains("store-secret"))
        var dumped = ""
        dump(secret, to: &dumped)
        #expect(!dumped.contains("store-secret"))
    }
}
