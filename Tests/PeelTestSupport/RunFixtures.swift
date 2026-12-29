import CryptoKit
import Foundation
@testable import PeelCore

/// A strut-run organization as Peel's tests stand one in (strut-run's
/// docs/FORMATS.md): two people, either enough; the permission one gives
/// this Peel's approval key; a signed action; and a store holding them.
struct RunFixture {
    /// 2026-11-18, while `invoice` is good; on the real clock, pass `Date()`.
    static let now = Date(timeIntervalSince1970: 1_795_000_100)
    static let proposal = "00112233445566778899aabbccddeeff"
    /// 2,500 sats on regtest, made and signed outside Peel by a throwaway key.
    static let invoice = "lnbcrt25u1p40mpkqpp5qyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqssp5qgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqdq2vdhkven9v5xqxqqqrss9qrsgq9l9k237gtzc9mmrt9fds0da0lzew3qpcdg3h39n7js9hqes20y8szg3unkm34e57egmfqz4un4d0nkeakg2jnpc8cnnt7ddm0qaygtqqsu3ht4"
    static let invoicePayee = "034f355bdcb7cc0af728ef3cceb9615d90684bb5b2ca5f859ab0f0b704075871aa"
    /// The same key's, naming no amount.
    static let openInvoice = "lnbcrt1p40mpkqpp5qyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqssp5qgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqdqsv9h8jgrpd4hh2mn5xqxqqqrss9qrsgqqu3rjmhlv6eaw699v7he2wule39ue76gf982r7ayap35dun57mazsh0csjppdgfm97jysc0kqnh0c6lykhxghykczhcvdn6a5lzd4xcqr6rpx2"

    static func key(_ byte: UInt8) -> Curve25519.Signing.PrivateKey {
        try! Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: byte, count: 32))
    }

    static let alice = key(1), bob = key(2), stranger = key(9)
    /// This Peel's approval key.
    static let mine = key(3)

    var date = Self.now
    /// Who runs the server, and its name.
    var org = "stakwork", server = "lsp"
    /// Who signs for it, any one enough.
    var people = [Self.alice, Self.bob]
    /// Every server the permission names; nil for that one.
    var servers: [String]?
    var levels = ["look", "fix"]
    var workflows: [String]?
    var limits: [String: Int64] = [:]
    var grantLasts: TimeInterval = 86_400
    var grantSigner = Self.bob
    var holder = Self.pub(Self.mine)
    var proof = "sign"
    /// How many more layers this Peel may put on top.
    var pass: Int64 = 0

    static func json(_ text: String) -> SignedJSON { try! SignedJSON(Data(text.utf8)) }

    static func pub(_ key: Curve25519.Signing.PrivateKey) -> SignedJSON {
        .object(["alg": .string("ed25519"), "key": .string(key.publicKey.rawRepresentation.hex)])
    }

    /// The organization's record: Alice or Bob signs for it.
    static let trust = trust("stakwork")
    static func trust(_ org: String, _ people: [Curve25519.Signing.PrivateKey] = [alice, bob]) -> SignedJSON {
        let people = SignedJSON.object(["need": .int(1), "of": .array(people.map(pub))])
        return .object(["v": .int(1), "org": .string(org), "seq": .int(1), "prev": .string(""),
                        "grants": people, "changes": people])
    }

    /// What a server's code says this Mac may approve.
    var approval: String {
        String(decoding: SignedJSON.object(["trust": Self.trust(org, people), "permission": Self.json(permission)]).canonical, as: UTF8.self)
    }

    static func seconds(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970) }

    /// `content` signed by each of `signers`, as `sigs`.
    static func sigs(_ kind: String, _ content: SignedJSON, _ signers: [Curve25519.Signing.PrivateKey]) -> SignedJSON {
        let message = Baklava.message(kind, content)
        return .array(signers.map { ($0.publicKey.rawRepresentation.hex, try! $0.signature(for: message).hex) }.sorted { $0.0 < $1.0 }
            .map { .object(["by": .string($0.0), "sig": .string($0.1)]) })
    }

    /// A grant of one layer, signed by `signer` alone for the organization.
    /// `holder` is a key, or whatever a test puts there.
    func grant(levels: [String], servers: [String], signer: Curve25519.Signing.PrivateKey,
               holder: SignedJSON, lasts: TimeInterval, limits: [String: Int64] = [:],
               workflows: [String]? = nil, proof: String = "sign", pass: Int64 = 0) -> SignedJSON {
        var terms: [String: SignedJSON] = [
            "who": .string("Alice"), "servers": .array(servers.map(SignedJSON.string)), "levels": .array(levels.map(SignedJSON.string)),
        ]
        if !limits.isEmpty { terms["limits"] = .object(limits.mapValues(SignedJSON.int)) }
        if let workflows { terms["workflows"] = .array(workflows.map(SignedJSON.string)) }
        var layer: [String: SignedJSON] = [
            "nonce": .string(String(repeating: "ab", count: 16)), "from": .int(Self.seconds(date.addingTimeInterval(-86_400))),
            "until": .int(Self.seconds(date.addingTimeInterval(lasts))), "holder": holder,
            "proof": .string(proof), "pass": .int(pass), "terms": .object(terms),
        ]
        layer["sigs"] = Self.sigs("layer", .object([
            "v": .int(1), "org": .string(org), "app": .string("strut-run"), "prev": .string(""), "layer": .object(layer),
        ]), [signer])
        return .object(["v": .int(1), "org": .string(org), "app": .string("strut-run"), "layers": .array([.object(layer)])])
    }

    /// The permission given to this Peel.
    var permission: String {
        String(decoding: grant(levels: levels, servers: servers ?? [server], signer: grantSigner, holder: holder, lasts: grantLasts,
                               limits: limits, workflows: workflows, proof: proof, pass: pass).canonical, as: UTF8.self)
    }

    static func action(_ name: String, title: String, steps: String, input: String, level: String = "fix", does: String = "{}") -> SignedJSON {
        json(#"{"name":"\#(name)","version":3,"yaml":"steps: []\n","manifest":{"level":"\#(level)","steps":["\#(steps)"],"does":\#(does),"secrets":["channels"],"title":"\#(title)","input":\#(input)}}"#)
    }

    static let openChannel = action(
        "open-channel", title: "Open a channel of {sats} sats", steps: "cln/open",
        input: #"{"id":{"type":"string","pattern":"[0-9a-f]{6}","label":"Node"},"sats":{"type":"int","min":20000,"max":5000000,"label":"Size in sats"},"feerate":{"type":"string","enum":["normal","urgent"],"label":"Speed"}}"#,
        does: #"{"cln/open":"Opens a channel"}"#)
    static let openInput = #"{"id":"02abcd","sats":100000,"feerate":"normal"}"#
    static let payInvoice = action(
        "pay-invoice", title: "Pay an invoice", steps: "cln/pay",
        input: #"{"invoice":{"type":"string","pattern":"lnbcrt[0-9a-z]+","label":"Invoice"},"max_fee_sats":{"type":"int","min":0,"max":1000,"label":"Most in fees"}}"#)

    static func payInput(_ invoice: String) -> String { #"{"invoice":"\#(invoice)","max_fee_sats":10}"# }

    /// `action` signed for `server` by an author the organization trusts.
    func signed(_ action: SignedJSON, server: String = "lsp", type: String = "workflow", lasts: TimeInterval = 86_400,
                signer: Curve25519.Signing.PrivateKey = alice, levels: [String] = ["author"],
                servers: [String] = ["lsp", "other"], workflows: [String]? = nil) -> Data {
        let author = Self.key(5)
        let grant = try! BaklavaGrant(grant(levels: levels, servers: servers, signer: signer, holder: Self.pub(author), lasts: lasts, workflows: workflows))
        let content = BaklavaAction.content(
            under: grant, place: server, type: type, id: String(repeating: "cd", count: 16),
            from: Self.seconds(date.addingTimeInterval(-60)), until: Self.seconds(date.addingTimeInterval(86_400)), body: action)
        return BaklavaAction.sent(content, signed: try! BaklavaSignatures(Self.sigs("action", content, [author])), under: grant).canonical
    }

    func draft(_ action: SignedJSON, _ input: String, id: String = proposal, lasts: TimeInterval = 600) -> Data {
        let action = try! RunAction(action)
        return SignedJSON.object([
            "id": .string(id), "workflow": .string(action.name), "workflow_hash": .string(action.hash), "input": Self.json(input),
            "from": .int(Self.seconds(date)), "until": .int(Self.seconds(date.addingTimeInterval(lasts))),
        ]).canonical
    }

    /// What the store holds for one proposal of `action`.
    func objects(_ action: SignedJSON = openChannel, _ input: String = openInput) -> [String: Data] {
        let name = try! RunAction(action).name
        return ["servers/\(server)/proposals/\(Self.proposal).json": draft(action, input),
                "servers/\(server)/workflows/\(name).json": signed(action, server: server, signer: people[0], servers: [server])]
    }

    static func link(store: String = "private-server", server: String = "lsp", proposal: String = proposal) -> URL {
        var parts = URLComponents(string: "peel://strut-run/approve")!
        parts.queryItems = [.init(name: "store", value: store), .init(name: "server", value: server),
                            .init(name: "proposal", value: proposal)]
        return parts.url!
    }

    /// Asks for the person as the test says: `present` false is a cancel.
    final class Presence: BiometricChecker, @unchecked Sendable {
        /// No face to ask for: the check is the device passcode's.
        let available: String? = nil
        /// False on a device with no passcode either.
        var canCheck = true
        var present = true
        private(set) var reasons: [String] = []
        /// What happens while the person is being asked.
        var waiting: (@Sendable () async -> Void)?
        func check(reason: String) async -> Bool {
            reasons.append(reason)
            await waiting?()
            return present
        }
    }

    /// A secret in memory.
    final class Item: SecretItem, @unchecked Sendable {
        var data: Data?
        init(_ data: Data? = nil) { self.data = data }
        func read() throws -> Data? { data }
        func write(_ data: Data) throws { self.data = data }
        func delete() throws { data = nil }
    }
}
