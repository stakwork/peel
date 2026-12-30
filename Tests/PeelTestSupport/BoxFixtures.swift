import Foundation
@testable import PeelCore

/// A strut box as Peel's tests stand one in (strut's specs/API.md §13.6):
/// its link challenges and its answers, for the PeelCore and PeelUI tests.
enum BoxFixture {
    /// 2026-11-18, before every challenge here ends.
    static let now = Date(timeIntervalSince1970: 1_795_000_000)
    static let nowMs: Int64 = 1_795_000_000_000
    /// An end long after any test runs (2096), for tests on the real clock.
    static let later: Int64 = 4_000_000_000_000

    /// A challenge as strut's `linkChallenge` writes one: base64url JSON
    /// claims, then its HMAC (a stand-in: Peel never checks it).
    static func challenge(host: String, actor: String? = "ada-3f9a", name: String? = "Ada Lovelace",
                          exp: Int64 = nowMs + 600_000) -> String {
        var claims: [String: JSONValue] = ["host": .string(host), "nonce": .string("00112233445566778899aabbccddeeff"),
                                           "exp": .int(exp)]
        if let actor { claims["actor"] = .string(actor) }
        if let name { claims["name"] = .string(name) }
        return text(BoxChallenge.prefix, claims, hmac: "Xk2bYWJjZGVmZ2hpamtsbW5vcHFyc3R1dnd4eXo")
    }

    /// A Stadeum server's sign-in challenge, which links Peel to someone when it has their `name` or their id, `keepFor`.
    static func signInChallenge(host: String, visitorKey: String = "root", nonce: String = "n-1234", exp: Int64,
                                name: String? = nil, keepFor: String? = nil) -> String {
        var claims: [String: JSONValue] = ["host": .string(host), "visitorKey": .string(visitorKey), "nonce": .string(nonce),
                                           "exp": .int(exp)]
        if let name { claims["name"] = .string(name) }
        if let keepFor { claims["keepFor"] = .string(keepFor) }
        return text(VisitorChallenge.prefix, claims, hmac: "dGVzdGhtYWM")
    }

    /// Keys in order: the same text every run, so a signature over it is a vector.
    private static func text(_ prefix: String, _ claims: [String: JSONValue], hmac: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = try! encoder.encode(JSONValue.object(claims))
        return "\(prefix)\(AuthenticatorCrypto.base64URLEncodeNoPad(json)).\(hmac)"
    }

    /// The link strut's `accountsCapability` makes: both values with
    /// `encodeURIComponent`, which leaves `-_.!~*'()` as they are.
    static func link(_ base: String, _ challenge: String) -> URL {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
        func encoded(_ text: String) -> String { text.addingPercentEncoding(withAllowedCharacters: allowed)! }
        return URL(string: "peel://strut/link?url=\(encoded(base))&challenge=\(encoded(challenge))")!
    }

    /// What strut answers a link or a renewal with.
    static func answer(actor: String = "ada-3f9a", name: String? = "Ada Lovelace", token: String = "strut-person.eyJ.abc",
                       exp: Int64 = nowMs + 7 * 86_400_000) -> String {
        #"{"actor":"\#(actor)",\#(name.map { #""name":"\#($0)","# } ?? "")"token":"\#(token)","exp":\#(exp)}"#
    }

    /// A box kept as linked, its token named by its address.
    static func box(_ url: String, renewedAt: Date = now, exp: Date = now.addingTimeInterval(7 * 86_400)) -> BoxLink {
        BoxLink(url: URL(string: url)!, actor: "ada-3f9a", name: "Ada", token: "strut-person.secret-\(url.count)",
                exp: exp, linkedAt: renewedAt, renewedAt: renewedAt)
    }
}
