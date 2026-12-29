import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport

struct StadeumSignInTests {
    static let now = BoxFixture.now
    static let nowMs = BoxFixture.nowMs

    static func visitorChallenge(
        host: String,
        visitorKey: String = "root",
        nonce: String = "n-1234",
        exp: Int64 = nowMs + 600_000,
        name: String? = nil
    ) -> String {
        BoxFixture.signInChallenge(host: host, visitorKey: visitorKey, nonce: nonce, exp: exp, name: name)
    }

    static func link(_ base: String, _ challenge: String) -> URL {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
        func encoded(_ text: String) -> String { text.addingPercentEncoding(withAllowedCharacters: allowed)! }
        return URL(string: "peel://stadeum/signin?url=\(encoded(base))&challenge=\(encoded(challenge))")!
    }

    @Test(arguments: [
        ("https://stadeum.example.com", "https://stadeum.example.com", "stadeum.example.com"),
        ("https://Stadeum.Example.com:8443/", "https://stadeum.example.com:8443", "stadeum.example.com"),
        ("https://box.example.com/sub", "https://box.example.com/sub", "box.example.com"),
    ])
    func parsesValidStadeumSignInLink(base: String, server: String, host: String) throws {
        let challenge = Self.visitorChallenge(host: host)
        let offer = try #require(StadeumSignInOffer(peelLink: Self.link(base, challenge)))
        #expect(offer.server.absoluteString == server)
        #expect(offer.host == host)
        #expect(offer.challenge.text == challenge)
        #expect(offer.challenge.visitorKey == .root)
        #expect(offer.problem(at: Self.now, allowsLoopback: false) == nil)
    }

    @Test(arguments: [
        "https://stadeum/signin?url=https%3A%2F%2Fbox.example.com&challenge=C",
        "peel://stadeum/other?url=https%3A%2F%2Fbox.example.com&challenge=C",
        "peel://strut/link?url=https%3A%2F%2Fbox.example.com&challenge=C",
        "peel://stadeum/signin?url=https%3A%2F%2Fbox.example.com",
        "peel://stadeum/signin?url=https%3A%2F%2Fbox.example.com&challenge=C&extra=1",
        "peel://stadeum/signin?url=https%3A%2F%2Fbox.example.com&challenge=C#frag",
        "peel://stadeum/signin?url=http%3A%2F%2Fbox.example.com&challenge=C",
        "peel://stadeum/signin?url=https%3A%2F%2Fu%3Ap%40box.example.com&challenge=C",
        "peel://stadeum/signin?url=ftp%3A%2F%2Fbox.example.com&challenge=C",
        "peel://stadeum/signin?url=https%3A%2F%2Fbox.example.com&challenge=strut-link.eyJ9.abc",
        "peel://stadeum/signin?url=https%3A%2F%2Fbox.example.com&challenge=strut-visitor.notbase64!.abc",
    ])
    func rejectsInvalidStadeumSignInLink(_ text: String) throws {
        let challenge = Self.visitorChallenge(host: "box.example.com")
        let encoded = challenge.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_.")))!
        let url = try #require(URL(string: text.replacingOccurrences(of: "challenge=C", with: "challenge=\(encoded)")))
        #expect(StadeumSignInOffer(peelLink: url) == nil)
    }

    @Test func rejectsHostMismatchExpiryDomainKeyAndNonDevLoopback() throws {
        func offer(_ base: String, _ challenge: String) throws -> StadeumSignInOffer {
            try #require(StadeumSignInOffer(server: base, challenge: challenge))
        }

        let wrongHost = try offer("https://box.example.com", Self.visitorChallenge(host: "evil.example.com"))
        #expect(wrongHost.problem(at: Self.now, allowsLoopback: true)?.contains("not box.example.com") == true)

        let expired = try offer("https://box.example.com", Self.visitorChallenge(host: "box.example.com", exp: Self.nowMs - 1))
        #expect(expired.problem(at: Self.now, allowsLoopback: true)?.contains("expired") == true)

        let domainKey = try offer("https://box.example.com", Self.visitorChallenge(host: "box.example.com", visitorKey: "domain"))
        #expect(domainKey.problem(at: Self.now, allowsLoopback: true) != nil)

        for local in ["http://127.0.0.1:3000", "http://localhost:3000", "http://[::1]:3000"] {
            let host = try #require(Seller.host(of: URL(string: local)!))
            let localOffer = try offer(local, Self.visitorChallenge(host: host))
            #expect(localOffer.problem(at: Self.now, allowsLoopback: false)?.contains("https") == true)
            #expect(localOffer.problem(at: Self.now, allowsLoopback: true) == nil)
        }
    }

    /// A challenge with someone's name or id links Peel to them; any other
    /// signs in. One that doesn't show whom it links is not signed, and never
    /// asked about as a sign-in.
    @Test func aChallengeThatNamesSomeoneLinksThem() throws {
        func offer(_ name: String?, keepFor: String?) throws -> StadeumSignInOffer {
            try #require(StadeumSignInOffer(server: "https://box.example.com", challenge: BoxFixture.signInChallenge(
                host: "box.example.com", exp: Self.nowMs + 600_000, name: name, keepFor: keepFor)))
        }
        let ada = try offer("Ada Lovelace", keepFor: "u1"), signsIn = try offer(nil, keepFor: nil)
        #expect(ada.links && ada.person == "Ada Lovelace" && ada.problem(at: Self.now, allowsLoopback: false) == nil)
        #expect(!signsIn.links && signsIn.problem(at: Self.now, allowsLoopback: false) == nil)
        for (name, keepFor) in [(" ", nil), ("\u{200B}", "u1"), ("\u{2800}", "u1"), (nil, "u1")] as [(String?, String?)] {
            let nobody = try offer(name, keepFor: keepFor)
            #expect(nobody.links && nobody.problem(at: Self.now, allowsLoopback: false)?.contains("doesn't show who") == true)
        }
    }

    /// The box an answer names to link next: read as its QR code is, and
    /// never passed over when it can't be.
    @Test func verifyAnswersTheBoxToLinkNext() async throws {
        let link = BoxFixture.link("https://strut.box.example.com", BoxFixture.challenge(host: "strut.box.example.com"))
        func next(_ body: String) async throws -> BoxLinkOffer? {
            let stub = try await HTTPStub(respond: { _, _ in (200, body) })
            defer { stub.stop() }
            return try await StadeumSignInClient(server: try #require(Seller.base("http://127.0.0.1:\(stub.port)"))).verify(
                try #require(VisitorChallenge(Self.visitorChallenge(host: "127.0.0.1"))), signed: VisitorSignature(key: "02ab", sig: "1f"), name: nil)
        }
        #expect(try await next(#"{"ok":true,"next":"\#(link)"}"#)?.host == "strut.box.example.com")
        #expect(try await next(#"{"ok":true,"next":null}"#) == nil)
        for other in ["peel://open?url=https%3A%2F%2Fbox.example.com", "https://box.example.com", ""] {
            await #expect(throws: PeelError.self) { try await next(#"{"ok":true,"next":"\#(other)"}"#) }
        }
    }

    /// A yes to a host is one to it and what is under it, and nothing else.
    @Test(arguments: [
        ("https://box.example.com:8443", true),
        ("https://strut.box.example.com", true),
        ("https://example.com", false),
        ("https://notbox.example.com", false),
        ("https://strut-box.example.com", false),
        ("https://box.example.com.evil.com", false),
    ])
    func aYesCoversTheHostAndWhatIsUnderIt(box: String, covered: Bool) throws {
        let host = try #require(URL(string: box)?.host)
        let offer = try #require(BoxLinkOffer(box: box, challenge: BoxFixture.challenge(host: host)))
        #expect(offer.isCovered(by: "box.example.com") == covered)
    }

    @Test func serializesVerifyPayloadWithOptionalNameAndAddress() throws {
        let challenge = try #require(VisitorChallenge(Self.visitorChallenge(host: "box.example.com")))
        let key = "02" + String(repeating: "ab", count: 32)
        let sig = String(repeating: "1f", count: 65)
        let addr = "\(key)_03" + String(repeating: "cd", count: 32) + "_42"

        let full = StadeumSignInPayload(challenge: challenge, signed: VisitorSignature(key: key, sig: sig, address: addr), name: "Ada\nLovelace")
        let fullData = try JSONEncoder.strut.encode(full)
        let fullObj = try #require(try JSONSerialization.jsonObject(with: fullData) as? [String: Any])
        #expect(fullObj["challenge"] as? String == challenge.text)
        #expect(fullObj["key"] as? String == key)
        #expect(fullObj["sig"] as? String == sig)
        #expect(fullObj["name"] as? String == "Ada Lovelace")
        #expect(fullObj["address"] as? String == addr)
        #expect(fullObj["follows"] as? Bool == true)

        let minimal = StadeumSignInPayload(challenge: challenge, signed: VisitorSignature(key: key, sig: sig, address: nil), name: "   ")
        let minData = try JSONEncoder.strut.encode(minimal)
        let minObj = try #require(try JSONSerialization.jsonObject(with: minData) as? [String: Any])
        #expect(minObj["challenge"] as? String == challenge.text)
        #expect(minObj["key"] as? String == key)
        #expect(minObj["sig"] as? String == sig)
        #expect(minObj["name"] == nil)
        #expect(minObj["address"] == nil)
    }

    @Test func verifyPostsToApiSigninPeelVerifyAndHandlesResponses() async throws {
        let stub = try await HTTPStub(respond: { _, _ in (200, #"{"ok":true,"ticket":"t_123"}"#) })
        defer { stub.stop() }

        let server = try #require(Seller.base("http://127.0.0.1:\(stub.port)"))
        let challenge = try #require(VisitorChallenge(Self.visitorChallenge(host: "127.0.0.1")))
        let key = "02" + String(repeating: "ab", count: 32)
        let sig = String(repeating: "1f", count: 65)
        let addr = "\(key)_03" + String(repeating: "cd", count: 32) + "_7"

        try await StadeumSignInClient(server: server).verify(
            challenge,
            signed: VisitorSignature(key: key, sig: sig, address: addr),
            name: "Ada"
        )
        let request = try #require(stub.requests.first)
        #expect(request.hasPrefix("POST /api/signin/peel/verify "))
        #expect(HTTPStub.jsonBody(of: request) == [
            "challenge": challenge.text,
            "key": key,
            "sig": sig,
            "name": "Ada",
            "address": addr,
        ])
    }

    @Test(arguments: [
        (403, #"{"error":"not_invited","message":"This Peel account isn't linked or invited here."}"#, "isn't linked or invited"),
        (401, #"{"error":"expired_challenge","message":"This sign-in challenge has expired."}"#, "has expired"),
        (409, #"{"error":"linked_elsewhere","message":"This Peel account is already linked to another person here."}"#, "already linked to another person"),
        (500, #"{"error":"internal_error"}"#, "internal_error"),
        (200, #"{"ok":false}"#, "unexpected response"),
    ])
    func verifySurfacesStadeumErrorMessage(status: Int, body: String, expected: String) async throws {
        let stub = try await HTTPStub(respond: { _, _ in (status, body) })
        defer { stub.stop() }
        let server = try #require(Seller.base("http://127.0.0.1:\(stub.port)"))
        let challenge = try #require(VisitorChallenge(Self.visitorChallenge(host: "127.0.0.1")))
        let signed = VisitorSignature(key: "02" + String(repeating: "ab", count: 32), sig: String(repeating: "1f", count: 65))

        let error = await #expect(throws: PeelError.self) {
            try await StadeumSignInClient(server: server).verify(challenge, signed: signed, name: nil)
        }
        #expect(error?.description.contains(expected) == true, "\(error?.description ?? "")")
    }
}
