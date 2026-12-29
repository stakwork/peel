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
        try RunStore(fixture.approval, server: "lsp", key: mine, now: fixture.date)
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

    /// What is signed has one spelling, plain keys, and is no larger or deeper
    /// than any server reads.
    @Test func whatIsSignedHasOneForm() throws {
        let nested = { (deep: Int) in String(repeating: "[", count: deep) + String(repeating: "]", count: deep) }
        for good in [#"{"a":1,"b":"é"}"#, nested(16)] { _ = try SignedJSON(message: Data(good.utf8)) }
        for bad in [#"{"b":1,"a":1}"#, #"{"a": 1}"#, #"{"a":"\u0061"}"#, #"{"é":1}"#, #"{"":1}"#, nested(17), "\u{FEFF}{}",
                    "\"" + String(repeating: "a", count: 65_535) + "\""] {
            #expect(throws: (any Error).self, "\(bad.prefix(40))") { try SignedJSON(message: Data(bad.utf8)) }
        }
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
        let read = try #require(try SignedJSON(sent.data).object)
        #expect(Set(read.keys) == ["action", "grant"] && read["grant"]?.canonical == store.grantJSON)
        var action = try #require(read["action"]?.object)
        let sigs = try #require(action.removeValue(forKey: "sigs")?.array)
        #expect(Set(action.keys) == ["v", "grant", "at", "type", "id", "from", "until", "body"])
        #expect(action["v"] == .int(1) && action["at"] == .string("lsp") && action["type"] == .string("request"))
        #expect(action["body"] == .object([
            "workflow": .string("open-channel"), "workflow_hash": .string(SHA256.hash(data: F.openChannel.canonical).hex),
            "input": F.json(F.openInput),
        ]))
        // The proposal's own id and times, never ones of this Peel's.
        #expect(action["id"] == .string(F.proposal) && sent.key == "servers/lsp/requests/\(F.proposal).json")
        #expect(action["from"] == .int(1_795_000_100) && action["until"] == .int(1_795_000_700))
        let signature = try #require(Data(hex: sigs.first?.object?["sig"]?.string ?? ""))
        #expect(sigs.count == 1 && sigs[0].object?["by"] == .string(mine.hex))
        #expect(F.mine.publicKey.isValidSignature(signature, for: Data("baklava/v1/action\n".utf8) + SignedJSON.object(action).canonical))
        try RunSigned(sent.data).check(.request, server: "lsp", trust: #require(store.trust), now: F.now)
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
        objects[path] = F().signed(F.openChannel, type: "request")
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

    /// Two records are one organization's by who signs, or by the record each
    /// names before it: never by a name alone, which anyone may pick.
    @Test func organizationsAreToldApartByTheirKeys() throws {
        func trust(_ people: [Curve25519.Signing.PrivateKey], need: Int64 = 1, seq: Int64 = 1, prev: String = "", org: String = "demo") throws -> BaklavaTrust {
            try BaklavaTrust(F.trust(org, people, need: need, seq: seq, prev: prev))
        }
        let mine = try trust([F.alice, F.bob]), theirs = try trust([F.stranger])
        let cases: [(BaklavaTrust, Bool, String)] = [
            (mine, true, "itself"),
            (theirs, false, "one name, other keys"),
            (try trust([F.alice, F.bob], org: "garden"), false, "the same keys under another name"),
            (try trust([F.bob, F.stranger]), true, "one who signs for both"),
            (try trust([F.bob, F.stranger], need: 2), false, "one of two who must sign together"),
            (try trust([F.stranger], seq: 2, prev: mine.id), true, "its next record, every key changed"),
            (try trust([F.stranger], seq: 2, prev: theirs.id), false, "another's next record"),
            (try trust([F.stranger], seq: 3, prev: theirs.id), true, "too far on to tell"),
        ]
        for (other, same, what) in cases {
            #expect(mine.isMistakable(for: other) == same && other.isMistakable(for: mine) == same, "\(what)")
        }
    }

    @Test func onlyAPermissionForThisKeyFromThisOrganizationIsAdded() throws {
        func add(_ change: (inout F) -> Void) -> RunProblem? {
            var fixture = F()
            change(&fixture)
            do { _ = try RunStore(fixture.approval, server: "lsp", key: mine, now: F.now) } catch { return error }
            return nil
        }
        #expect(add { _ in } == nil)
        #expect(add { $0.holder = F.pub(F.stranger) } == .permissionForOtherKey)
        // A key of this Peel's that is shown and not signed with, or that is
        // not enough by itself. One of several devices is.
        #expect(add { $0.proof = "carry" } == .permissionForOtherKey)
        let group = { (need: Int64) in SignedJSON.object(["need": .int(need), "of": .array([F.pub(F.mine), F.pub(F.stranger)])]) }
        #expect(add { $0.holder = group(2) } == .permissionForOtherKey)
        #expect(add { $0.holder = group(1) } == nil)
        #expect(add { $0.grantSigner = F.stranger } == .permissionNotTrusted)
        #expect(add { $0.grantLasts = -1 } == .permissionExpired)
        #expect(add { $0.levels = ["look", "root"] } == .permissionNotTrusted)
        #expect(throws: RunProblem.permissionForOtherServer) { try RunStore(F().approval, server: "other", key: mine, now: F.now) }
    }

    @Test func aRequestThatRanOutOrIsNotItsOwnIsRefused() async {
        let path = "servers/lsp/proposals/\(F.proposal).json"
        var objects = F().objects()
        #expect(await refusal(objects, at: F.now.addingTimeInterval(601)) == .ranOut)
        // What is signed never outlives what was asked.
        let late = try? await load(objects, store: store(), at: F.now.addingTimeInterval(500))
        #expect(late?.expires == F.now.addingTimeInterval(600))
        // Longer than a request may last, or not begun: no server would run it.
        objects[path] = F().draft(F.openChannel, F.openInput, lasts: 601)
        #expect(await refusal(objects) == .unreadable)
        objects = F().objects()
        #expect(await refusal(objects, at: F.now.addingTimeInterval(-61)) == .unreadable)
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
        "peel://strut-run/approve?store=private-server&server=lsp",
        "peel://strut-run/approve?store=private-server&server=lsp&proposal=00112233445566778899aabbccddeeff&title=Safe",
        "peel://strut-run/approve?store=private-server&server=..%2Fother&proposal=00112233445566778899aabbccddeeff",
        "peel://strut-run/approve?store=private-server&server=lsp&proposal=..%2F..%2Fx",
        "peel://strut-run/approve?store=https%3A%2F%2Fstore.example.com&server=lsp&proposal=00112233445566778899aabbccddeeff",
        "peel://strut-run/approve?store=http%3A%2F%2F127.0.0.1%3A8080&server=lsp&proposal=00112233445566778899aabbccddeeff",
        "peel://strut-run/sign?store=private-server&server=lsp&proposal=00112233445566778899aabbccddeeff",
    ])
    func aHostileLinkIsNone(text: String) throws {
        #expect(RunApprovalLink(peelLink: try #require(URL(string: text))) == nil)
    }

    /// An organization Peel can't hold anyone to, or text that is no permission.
    @Test func whatCannotBeTrustedIsRefused() throws {
        let good = F().approval
        // The same person twice is not two people.
        let twice = good.replacing(F.bob.publicKey.rawRepresentation.hex, with: F.alice.publicKey.rawRepresentation.hex)
        for text in [twice, "", "{}", String(good.dropLast()), good.replacing("{\"permission\"", with: "{\"extra\":1,\"permission\"")] {
            #expect(throws: RunProblem.permissionNotTrusted) { try RunStore(text, server: "lsp", key: mine, now: F.now) }
        }
    }

    /// What a Peel that kept several stores left: a list, with an address in it.
    @Test func whatAnEarlierPeelKeptIsStillRead() throws {
        var store = try store()
        store.approved = ["lsp/1"]
        var row = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(store)) as? [String: Any])
        row.merge(["url": "peel://private-server", "token": "", "organization": "stakwork"]) { $1 }
        let item = F.Item(try JSONSerialization.data(withJSONObject: [row]))
        #expect(try RunStore.read(item) == store)
        try RunStore.write(store, to: item)
        #expect(try RunStore.read(item) == store)
        try RunStore.write(nil, to: item)
        #expect(try item.read() == nil && RunStore.read(item) == nil)
    }
}
