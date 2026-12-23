import Foundation
import Testing
@testable import PeelCore

/// Baklava's own samples, the ones every implementation is held to. They are
/// not copied here: run with `BAKLAVA_SAMPLES=<folder>`.
///
/// The usual organization there has a secp256k1 key, which refuses nearly
/// everything in Peel before its own rule is reached. So make them anew first,
/// in a copy of baklava whose `tests/samples/make.rs` gives "carol", "tool" and
/// "carried 3" P-256 keys: `UPDATE=1 cargo test --test samples the_committed`.
struct BaklavaSampleTests {
    private static let folder = ProcessInfo.processInfo.environment["BAKLAVA_SAMPLES"].map(URL.init(fileURLWithPath:))

    /// The samples' app: three terms, none of which has to be there.
    private struct Terms {
        let sats: Int64?
        let servers: [String]?
        init(_ json: SignedJSON) throws {
            var fields = try SignedFields(json)
            if let who = fields.optional("who"), who.string == nil { throw SignedJSON.Unreadable() }
            sats = try fields.optional("sats").map { guard let most = $0.int, most >= 0 else { throw SignedJSON.Unreadable() }; return most }
            servers = try fields.optional("servers").map { json in
                guard let list = json.array, list.allSatisfy({ $0.string != nil }) else { throw SignedJSON.Unreadable() }
                return list.compactMap(\.string)
            }
            try fields.done()
        }
    }

    @Test(.enabled(if: folder != nil)) func agreesOnEverySampleItReads() throws {
        let folder = try #require(Self.folder)
        func read(_ name: String) throws -> [String: Any] {
            try #require(JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent(name))) as? [String: Any])
        }
        func json(_ value: Any) throws -> SignedJSON { try SignedJSON(JSONSerialization.data(withJSONObject: value)) }
        let usual = try #require(read("setup.json")["given"] as? [String: Any])
        var good = 0, refused = 0, secp256k1 = 0, offCurve = false
        for file in ["actions", "encoding", "grants", "keys", "large", "signers"] {
            // The text itself by Peel's own reader: the system's drops a byte order mark.
            let texts = try #require(SignedJSON(Data(contentsOf: folder.appendingPathComponent("\(file).json"))).object?["samples"]?.array)
            for (sample, text) in zip(try #require(read("\(file).json")["samples"] as? [[String: Any]]), texts) {
                guard let check = sample["check"] as? String, ["grant", "action"].contains(check) else { continue }
                let name = try #require(sample["name"] as? String), expect = try #require(sample["expect"] as? String)
                // Peel's part ends before these: it is told of no revocation
                // and keeps no list of what was used.
                if ["revoked", "already_used", "list_too_old"].contains(expect) { continue }
                // An app that takes fewer kinds of key than Peel does.
                if expect == "unknown_alg", (sample["given"] as? [String: Any])?["algs"] != nil { continue }
                let given = usual.merging(sample["given"] as? [String: Any] ?? [:]) { $1 }
                let sent = text.object?["sent"]?.string.map { Data($0.utf8) } ?? (sample["sent_hex"] as? String).flatMap { Data(hex: $0) }
                let data = try #require(sent)
                let names = try #require(given["names"] as? [String])
                let now = Date(timeIntervalSince1970: try #require(given["now"] as? Double))
                let outcome = Result {
                    let trust = try BaklavaTrust(json(#require(given["trust"])))
                    let message = try SignedJSON(message: data)
                    let grant = try BaklavaGrant(check == "grant" ? message : message.object?["grant"] ?? .object([:]))
                    let terms = try grant.layers.map { try Terms($0.terms) }
                    try grant.check(trust, app: "demo", now: now)
                    guard check == "action" else { return }
                    let action = try BaklavaAction(message.object?["action"] ?? .object([:]))
                    guard message.object?.count == 2, names.contains(action.place) else { throw SignedJSON.Unreadable() }
                    let most: Int64 = ["pay": 86_400, "publish": 31_536_000][action.type] ?? 0
                    guard most > 0 else { throw SignedJSON.Unreadable() }
                    try action.check(under: grant, place: action.place, type: action.type, most: most, now: now)
                    let asked = action.type == "pay" ? action.body.object?["sats"]?.int : 0
                    guard let asked, terms.allSatisfy({ asked <= $0.sats ?? .max && $0.servers?.contains(names[0]) ?? true })
                    else { throw SignedJSON.Unreadable() }
                }
                switch (outcome, expect) {
                case (.success, "ok"): good += 1
                case (.failure, "ok"):
                    if String(decoding: data, as: UTF8.self).contains("secp256k1") { secp256k1 += 1 } else {
                        Issue.record("\(name): refused, and is good")
                    }
                case (.failure, _): refused += 1
                // The system tells a P-256 key off its curve, and not an Ed25519
                // one. Nobody can sign with such a key, and the runner refuses it.
                case (.success, _) where name == "an ed25519 key that is not on the curve": offCurve = true
                case (.success, _): Issue.record("\(name): taken, and is \(expect)")
                }
            }
        }
        print("samples: \(good) good, \(refused) refused, \(secp256k1) good ones with a secp256k1 key")
        #expect(good > 40 && refused > 200 && offCurve)
    }
}
