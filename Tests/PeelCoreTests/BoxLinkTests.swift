import Foundation
import Sphinxrs
import os
import Testing
@testable import PeelCore
@testable import PeelTestSupport

/// Peel linked to a strut box (strut's plans/people-and-hosts.md §2.1,
/// specs/API.md §13.6): the `peel://strut/link` a box's Connect shows,
/// what Peel will and will not sign, the signature strut checks, the box
/// list as kept, and strut's three routes on a stand-in.
struct BoxLinkTests {
    static let now = BoxFixture.now
    static let nowMs = BoxFixture.nowMs

    static func challenge(host: String, actor: String? = "ada-3f9a", name: String? = "Ada Lovelace",
                          exp: Int64 = nowMs + 600_000) -> String {
        BoxFixture.challenge(host: host, actor: actor, name: name, exp: exp)
    }

    static func link(_ base: String, _ challenge: String) -> URL { BoxFixture.link(base, challenge) }

    // MARK: The link

    /// A box's link reads back as its box, with a mount path or a port, and
    /// the challenge's claims; the question names the box and the person.
    @Test(arguments: [
        ("https://box.example.com", "https://box.example.com", "box.example.com"),
        ("https://box.example.com/lab", "https://box.example.com/lab", "box.example.com"),
        ("https://Box.Example.com:8443/", "https://box.example.com:8443", "box.example.com"),
        // An international name as its challenge has it; the second is a look-alike, its first letter Cyrillic.
        ("https://m\u{FC}ller.example.com", "https://xn--mller-kva.example.com", "xn--mller-kva.example.com"),
        ("https://\u{430}cme.example.com", "https://xn--cme-5cd.example.com", "xn--cme-5cd.example.com"),
    ])
    func aBoxsLinkReadsAsStrutWritesIt(base: String, box: String, host: String) throws {
        let offer = try #require(BoxLinkOffer(peelLink: Self.link(base, Self.challenge(host: host))))
        #expect(offer.box.absoluteString == box)
        #expect(offer.host == host)
        #expect(offer.challenge.actor == "ada-3f9a" && offer.challenge.name == "Ada Lovelace")
        #expect(offer.challenge.expiresAtMs == Self.nowMs + 600_000)
        #expect(offer.challenge.person == "Ada Lovelace")
        #expect(offer.problem(at: Self.now, allowsLoopback: false) == nil)
    }

    /// Whom it links is always shown: a name that shows nothing gives way to
    /// the actor. What only joins letters or picture parts is no such name.
    @Test(arguments: [
        ("\u{3164}", "ada-3f9a"), ("\u{2800} \u{2800}", "ada-3f9a"), (" ", "ada-3f9a"), ("\u{FFFC}\u{F85F}\u{E00}", "ada-3f9a"),
        ("می\u{200C}نا", "می\u{200C}نا"), ("👩\u{200D}🚀", "👩\u{200D}🚀"),
    ])
    func aNameThatShowsNothingGivesWayToTheActor(name: String, person: String) throws {
        #expect(BoxChallenge(Self.challenge(host: "box.example.com", name: name))?.person == person)
    }

    /// Only `peel://strut/link?url=…&challenge=…` is a box's link, and only
    /// with a box Peel would post to and a link challenge to sign.
    @Test(arguments: [
        "peel://open?url=https%3A%2F%2Fbox.example.com&challenge=C",
        "peel://strut/other?url=https%3A%2F%2Fbox.example.com&challenge=C",
        "https://strut/link?url=https%3A%2F%2Fbox.example.com&challenge=C",
        "peel://strut/link?url=https%3A%2F%2Fbox.example.com",
        "peel://strut/link?url=https%3A%2F%2Fbox.example.com&challenge=C&extra=1",
        "peel://strut/link?url=https%3A%2F%2Fbox.example.com&challenge=C#frag",
        "peel://strut/link?url=http%3A%2F%2Fbox.example.com&challenge=C",
        "peel://strut/link?url=https%3A%2F%2Fu%3Ap%40box.example.com&challenge=C",
        "peel://strut/link?url=ftp%3A%2F%2Fbox.example.com&challenge=C",
        "peel://strut/link?url=https%3A%2F%2Fbox.example.com&challenge=strut-visitor.eyJ9.abc",
        "peel://strut/link?url=https%3A%2F%2Fbox.example.com&challenge=strut-link.notbase64!.abc",
    ])
    func whatIsNotABoxsLink(_ text: String) throws {
        let challenge = Self.challenge(host: "box.example.com")
        let encoded = challenge.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_.")))!
        let url = try #require(URL(string: text.replacingOccurrences(of: "challenge=C", with: "challenge=\(encoded)")))
        #expect(BoxLinkOffer(peelLink: url) == nil)
    }

    /// What Peel will not sign, though it reads: another host's challenge, one
    /// run out, one naming nobody (a renewal's) or nobody who shows, and this
    /// machine's address outside a development profile.
    @Test func whatPeelWillNotSign() throws {
        func offer(_ base: String, _ challenge: String) throws -> BoxLinkOffer {
            try #require(BoxLinkOffer(box: base, challenge: challenge))
        }
        let other = try offer("https://box.example.com", Self.challenge(host: "evil.example.com"))
        #expect(other.problem(at: Self.now, allowsLoopback: true)?.contains("not box.example.com") == true)
        let ended = try offer("https://box.example.com", Self.challenge(host: "box.example.com", exp: Self.nowMs - 1))
        #expect(ended.problem(at: Self.now, allowsLoopback: true)?.contains("ran out") == true)
        for (actor, name) in [(nil, nil), ("\u{2800}", "\u{3164}")] as [(String?, String?)] {
            let nobody = try offer("https://box.example.com", Self.challenge(host: "box.example.com", actor: actor, name: name))
            #expect(nobody.problem(at: Self.now, allowsLoopback: true)?.contains("doesn't name anyone") == true)
        }
        for local in ["http://127.0.0.1:3400", "https://localhost:3400", "http://[::1]:3400"] {
            let host = try #require(Seller.host(of: URL(string: local)!))
            let offer = try offer(local, Self.challenge(host: host))
            #expect(offer.problem(at: Self.now, allowsLoopback: false)?.contains("https") == true, "\(local)")
            #expect(offer.problem(at: Self.now, allowsLoopback: true) == nil, "\(local)")
        }
    }

    // MARK: The signature

    /// The engine signs a box's challenge with the account's own key (child
    /// 0), over the challenge's UTF-8 bytes, exactly as a visitor's sign-in
    /// with it is signed: the key and signature strut's `ln-message` check
    /// takes. The vector's signature was made by this core for these words
    /// and checked with strut's own check (`VERIFIERS["ln-message"]`,
    /// src/visitors.ts at strut 35fbefc0, the one `POST /people/link` runs):
    /// it recovers the vector's key, and refuses the text with a byte added.
    @Test func theEngineSignsABoxsChallengeAsStrutChecksIt() async throws {
        let account = TempProfile()
        defer { withExtendedLifetime(account) {} }
        let engine = try testEngine(try account.storage())
        let text = Self.challenge(host: "box.example.com")
        let signed = try await engine.signBoxLink(#require(BoxChallenge(text)))
        let accountKey = await engine.accountKey
        #expect(signed.key == accountKey)
        let seed = try Engine.seed(of: abandon.joined(separator: " "))
        #expect(signed.sig == (try Sphinxrs.signBytes(seed: seed, idx: 0, time: "1", network: "bitcoin", msg: Data(text.utf8))))
        #expect(text == Self.vector.text)
        #expect(signed.key == Self.vector.key)
        #expect(signed.sig == Self.vector.sig)
    }

    /// See `theEngineSignsABoxsChallengeAsStrutChecksIt`.
    static let vector = (
        text: "strut-link.eyJhY3RvciI6ImFkYS0zZjlhIiwiZXhwIjoxNzk1MDAwNjAwMDAwLCJob3N0IjoiYm94LmV4YW1wbGUuY29tIiwibmFtZSI6IkFkYSBMb3ZlbGFjZSIsIm5vbmNlIjoiMDAxMTIyMzM0NDU1NjY3Nzg4OTlhYWJiY2NkZGVlZmYifQ.Xk2bYWJjZGVmZ2hpamtsbW5vcHFyc3R1dnd4eXo",
        key: "03216967587493cc956be284fb14c9a5f102d1030b61694d622f368a554828e766",
        sig: "20e791ec9f2ec2be6dd6ee0d46564ef8ffc522f3917ff9a77633d63172013bde175b254bf01ef70ea4eea4ef84277d8c66434ed6b8cbb7a386c6ffaac9cfaf1f6d"
    )

    // MARK: The box list

    /// The boxes are kept in their own item: stored, read, cleared when
    /// empty, and removed when the account is deleted.
    @Test func theBoxesAreKeptAndRemovedWithTheAccount() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "boxes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let profile = Profile(developmentAt: folder)
        #expect(try BoxLink.read(from: profile.boxes).isEmpty)
        let boxes = [BoxFixture.box("https://one.example.com"), BoxFixture.box("https://two.example.com/lab")]
        try BoxLink.write(boxes, to: profile.boxes)
        #expect(try BoxLink.read(from: profile.boxes) == boxes)
        try BoxLink.write([], to: profile.boxes)
        #expect(try profile.boxes.read() == nil)
        try BoxLink.write(boxes, to: profile.boxes)
        try profile.delete()
        #expect(try profile.boxes.read() == nil)
    }

    /// A box link is never described with its token.
    @Test func aBoxLinkIsNeverDescribedWithItsToken() {
        let box = BoxFixture.box("https://one.example.com")
        for text in ["\(box)", String(reflecting: box), String(describing: Mirror(reflecting: box).children.map(\.value))] {
            #expect(!text.contains(box.token), "\(text)")
        }
    }

    /// A server reads by its short name: its address's first label, past
    /// strut's own `strut.`, whatever its case, port or mount path; an IP
    /// address or a one-label host whole. Its whole address stays `host`.
    @Test(arguments: [
        ("https://strut.stadeum.stakwork.ai", "stadeum"),
        ("https://strut.stadeum1.sphinx.chat/", "stadeum1"),
        ("https://STRUT.Stadeum2.sphinx.chat:8443/lab", "stadeum2"),
        ("https://lab.example.com/jamie", "lab"),
        ("https://strut", "strut"),
        ("http://localhost:3000", "localhost"),
        ("http://127.0.0.1:3000", "127.0.0.1"),
        ("http://[::1]:3000", "::1"),
    ])
    func aServerReadsByItsShortName(address: String, title: String) throws {
        let box = BoxFixture.box(address)
        #expect(box.title == title)
        #expect(BoxClient(box: box.url).title == title)
        #expect(box.host == Seller.host(of: box.url))
    }

    /// Due a day after the last renewal, or within a day of the token's end.
    @Test func aBoxIsDueDailyAndBeforeItsTokenEnds() {
        #expect(!BoxFixture.box("https://a.example.com").due(at: Self.now.addingTimeInterval(3600)))
        #expect(BoxFixture.box("https://a.example.com").due(at: Self.now.addingTimeInterval(86_400)))
        #expect(BoxFixture.box("https://a.example.com", exp: Self.now.addingTimeInterval(80_000)).due(at: Self.now.addingTimeInterval(60)))
    }

    // MARK: strut's routes, on a stand-in

    /// Linking posts the challenge, the account's key and signature, its
    /// name and address, with no other credential, under the box's mount
    /// path; the answer is the link kept.
    @Test func linkingPostsTheSignedChallengeAndKeepsTheAnswer() async throws {
        let stub = try await HTTPStub(reply: { _, _ in BoxFixture.answer() })
        defer { stub.stop() }
        let base = try #require(Seller.base("http://127.0.0.1:\(stub.port)/lab"))
        let challenge = try #require(BoxChallenge(Self.challenge(host: "127.0.0.1")))
        let signed = VisitorSignature(key: "02" + String(repeating: "ab", count: 32), sig: String(repeating: "1f", count: 65),
                                      address: "02" + String(repeating: "ab", count: 32) + "_03" + String(repeating: "cd", count: 32) + "_7")
        let link = try await BoxClient(box: base).link(challenge, signed: signed, name: "Ada\non Sphinx", now: Self.now)
        #expect(link.url == base && link.actor == "ada-3f9a" && link.name == "Ada Lovelace")
        #expect(link.token == "strut-person.eyJ.abc" && link.exp == Self.now.addingTimeInterval(7 * 86_400))
        #expect(link.linkedAt == Self.now && link.renewedAt == Self.now)
        #expect(!link.syncPhoto && link.syncedPhotoURL == nil)
        let request = try #require(stub.requests.first)
        #expect(request.hasPrefix("POST /lab/people/link "))
        #expect(!request.lowercased().contains("authorization:"))
        #expect(HTTPStub.jsonBody(of: request) == ["challenge": challenge.text, "key": signed.key, "sig": signed.sig,
                                                   "name": "Ada on Sphinx", "address": signed.address!])
    }

    /// Existing links stored before profile picture sync decode with
    /// `syncPhoto == false` and `syncedPhotoURL == nil`; new fields round-trip.
    @Test func boxLinkPersistsAndMigratesPhotoSyncFields() throws {
        let legacy = """
        {"boxes":[{"url":"https://one.example.com","actor":"ada-3f9a","name":"Ada","token":"strut-person.abc","exp":"2026-11-25T00:00:00Z","linkedAt":"2026-11-18T00:00:00Z","renewedAt":"2026-11-18T00:00:00Z"}]}
        """
        let folder = FileManager.default.temporaryDirectory.appending(path: "boxes-photo-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let profile = Profile(developmentAt: folder)
        try profile.boxes.write(Data(legacy.utf8))
        let migrated = try BoxLink.read(from: profile.boxes)
        #expect(migrated.count == 1 && !migrated[0].syncPhoto && migrated[0].syncedPhotoURL == nil)

        var updated = migrated[0]
        updated.syncPhoto = true
        updated.syncedPhotoURL = "https://memes.example.com/public/ada.jpg"
        try BoxLink.write([updated], to: profile.boxes)
        let reread = try BoxLink.read(from: profile.boxes)
        #expect(reread == [updated])
        #expect(reread.first?.syncPhoto == true)
        #expect(reread.first?.syncedPhotoURL == "https://memes.example.com/public/ada.jpg")
    }

    /// Linking sends `photoUrl` only when `syncPhoto` is enabled and the URL is
    /// HTTPS; `PUT /people/photo` sets or clears the picture and reports 200,
    /// 401 (`TokenRefused`), 403 `not_linked:` (`.unlinked`), and 404 or
    /// any other 403 (`.unsupported`: a strut from before the route, which
    /// refuses a person's token there, must never let the box go).
    @Test func linkingAndSetPhotoRespectSyncPhotoAndServerResponses() async throws {
        let photoStatus = OSAllocatedUnfairLock(initialState: 200)
        let photoError = OSAllocatedUnfairLock(initialState: "")
        let stub = try await HTTPStub(respond: { _, request in
            if request.hasPrefix("POST /lab/people/link ") {
                return (200, BoxFixture.answer())
            }
            if request.hasPrefix("PUT /lab/people/photo ") {
                let status = photoStatus.withLock { $0 }
                let error = photoError.withLock { $0 }
                return (status, status == 200 ? #"{"ok":true,"photoUrl":null}"# : #"{"error":"\#(error.isEmpty ? "status \(status)" : error)"}"#)
            }
            return (404, #"{"error":"not found"}"#)
        })
        defer { stub.stop() }
        let base = try #require(Seller.base("http://127.0.0.1:\(stub.port)/lab"))
        let client = BoxClient(box: base)
        let challenge = try #require(BoxChallenge(Self.challenge(host: "127.0.0.1")))
        let signed = VisitorSignature(key: "02ab", sig: "1f")
        let photo = "https://memes.example.com/public/avatar.jpg"

        let synced = try await client.link(challenge, signed: signed, name: "Ada", photoURL: photo, syncPhoto: true, now: Self.now)
        #expect(synced.syncPhoto && synced.syncedPhotoURL == photo)
        #expect(HTTPStub.jsonBody(of: try #require(stub.requests.last))?["photoUrl"] == photo)

        let unsynced = try await client.link(challenge, signed: signed, name: "Ada", photoURL: photo, syncPhoto: false, now: Self.now)
        #expect(!unsynced.syncPhoto && unsynced.syncedPhotoURL == nil)
        #expect(HTTPStub.jsonBody(of: try #require(stub.requests.last))?["photoUrl"] == nil)

        let insecure = try await client.link(challenge, signed: signed, name: "Ada", photoURL: "http://memes.example.com/a.jpg", syncPhoto: true, now: Self.now)
        #expect(insecure.syncPhoto && insecure.syncedPhotoURL == nil)
        #expect(HTTPStub.jsonBody(of: try #require(stub.requests.last))?["photoUrl"] == nil)

        #expect(try await client.setPhoto(synced, photoUrl: photo) == .updated)
        let setReq = try #require(stub.requests.last)
        #expect(setReq.hasPrefix("PUT /lab/people/photo ") && setReq.contains("Bearer \(synced.token)"))
        #expect(setReq.contains(#""photoUrl":"https:\/\/memes.example.com\/public\/avatar.jpg""#) || setReq.contains(#""photoUrl":"\#(photo)""#))

        #expect(try await client.setPhoto(synced, photoUrl: nil) == .updated)
        let clearReq = try #require(stub.requests.last)
        #expect(clearReq.contains(#""photoUrl":null"#))

        photoStatus.withLock { $0 = 401 }
        await #expect(throws: BoxClient.TokenRefused.self) {
            _ = try await client.setPhoto(synced, photoUrl: photo)
        }

        photoStatus.withLock { $0 = 403 }
        photoError.withLock { $0 = "not_linked: sphinx:02ab is no longer linked to ada-3f9a here" }
        #expect(try await client.setPhoto(synced, photoUrl: photo) == .unlinked)
        // Today's strut, without the route: its scope check refuses a person's token.
        photoError.withLock { $0 = "forbidden: a peer may read, launch a run" }
        #expect(try await client.setPhoto(synced, photoUrl: photo) == .unsupported)
        photoError.withLock { $0 = "" }

        photoStatus.withLock { $0 = 404 }
        #expect(try await client.setPhoto(synced, photoUrl: photo) == .unsupported)

        photoStatus.withLock { $0 = 500 }
        await #expect(throws: PeelError.self) {
            _ = try await client.setPhoto(synced, photoUrl: photo)
        }
    }

    /// A picture the box won't take (its host not allowed there) never stops
    /// the link: the same signed challenge goes again without it, and the
    /// link is kept with the picture unsynced. Any other 400 is the link's.
    @Test func aPictureTheBoxRefusesNeverStopsTheLink() async throws {
        let stub = try await HTTPStub(respond: { _, request in
            guard request.hasPrefix("POST /lab/people/link ") else { return (404, #"{"error":"not found"}"#) }
            if HTTPStub.jsonBody(of: request)?["photoUrl"] != nil {
                return (400, #"{"error":"photoUrl must be an allowed https:// URL of at most 2048 characters"}"#)
            }
            if HTTPStub.jsonBody(of: request)?["name"] == "Bad" {
                return (400, #"{"error":"name must be a string"}"#)
            }
            return (200, BoxFixture.answer())
        })
        defer { stub.stop() }
        let base = try #require(Seller.base("http://127.0.0.1:\(stub.port)/lab"))
        let client = BoxClient(box: base)
        let challenge = try #require(BoxChallenge(Self.challenge(host: "127.0.0.1")))
        let signed = VisitorSignature(key: "02ab", sig: "1f")
        let photo = "https://elsewhere.example.com/avatar.jpg"

        let link = try await client.link(challenge, signed: signed, name: "Ada", photoURL: photo, syncPhoto: true, now: Self.now)
        #expect(link.syncPhoto && link.syncedPhotoURL == nil)
        #expect(stub.requests.count == 2)
        let lastRequest = try #require(stub.requests.last)
        let retry = try #require(HTTPStub.jsonBody(of: lastRequest))
        #expect(retry["photoUrl"] == nil && retry["sig"] == "1f" && retry["challenge"] == challenge.text)

        await #expect(throws: PeelError.self) {
            _ = try await client.link(challenge, signed: signed, name: "Bad", photoURL: nil, syncPhoto: true, now: Self.now)
        }
        #expect(stub.requests.count == 3, "a 400 not about the picture is not sent again")
    }

    /// strut's refusals of a link, in words the person can act on; an
    /// answer that is not a person token is not kept.
    @Test(arguments: [
        (401, #"{"error":"unauthorized: the challenge was already used"}"#, "ran out or was already used"),
        (409, #"{"error":"linked_elsewhere: sphinx:02ab is linked to another person here"}"#, "linked to someone else"),
        (413, #"{"error":"too large"}"#, "too large"),
        (429, #"{"error":"slow down"}"#, "busy"),
        (400, #"{"error":"name is one line of at most 80 characters"}"#, "name is one line"),
        (200, #"{"actor":"ada","token":"strut-visitor.x.y","exp":1795600000000}"#, "could not be read"),
        (200, #"{"actor":"ada","token":"strut-person.x.y","exp":1}"#, "already run out"),
    ])
    func aRefusedLinkIsSaidPlainly(status: Int, body: String, words: String) async throws {
        let stub = try await HTTPStub(respond: { _, _ in (status, body) })
        defer { stub.stop() }
        let challenge = try #require(BoxChallenge(Self.challenge(host: "127.0.0.1")))
        let signed = VisitorSignature(key: "02ab", sig: "1f")
        let error = await #expect(throws: PeelError.self) {
            _ = try await BoxClient(box: URL(string: "http://127.0.0.1:\(stub.port)")!).link(challenge, signed: signed, name: nil, now: Self.now)
        }
        #expect(error?.description.contains(words) == true, "\(error?.description ?? "")")
    }

    /// Renewing asks the box for a fresh challenge, signs it only when it is
    /// for the box's own host, and keeps the new token; a key the member
    /// unlinked is `.unlinked`.
    @Test func renewingSignsAFreshChallengeForTheBoxAlone() async throws {
        let fresh = Self.challenge(host: "127.0.0.1", actor: nil, name: nil)
        let unlinked = OSAllocatedUnfairLock(initialState: false)
        let stub = try await HTTPStub(respond: { _, request in
            if request.hasPrefix("GET /people/challenge ") { return (200, #"{"challenge":"\#(fresh)","exp":\#(Self.nowMs + 60_000)}"#) }
            if unlinked.withLock({ $0 }) { return (403, #"{"error":"not_linked: sphinx:02ab is not linked to a person here"}"#) }
            return (200, BoxFixture.answer(token: "strut-person.renewed"))
        })
        defer { stub.stop() }
        let box = BoxFixture.box("http://127.0.0.1:\(stub.port)", renewedAt: Self.now.addingTimeInterval(-90_000))
        let signedFor = OSAllocatedUnfairLock<[String]>(initialState: [])
        let sign: @Sendable (BoxChallenge) async throws -> VisitorSignature = { challenge in
            signedFor.withLock { $0.append(challenge.text) }
            return VisitorSignature(key: "02ab", sig: "1f")
        }
        let later = Self.now.addingTimeInterval(10)
        guard case .renewed(let renewed) = try await BoxClient(box: box.url).renew(box, now: later, sign: sign) else {
            Issue.record("not renewed")
            return
        }
        #expect(renewed.token == "strut-person.renewed" && renewed.renewedAt == later && renewed.linkedAt == box.linkedAt)
        #expect(signedFor.withLock { $0 } == [fresh])
        let posted = try #require(stub.requests.last)
        #expect(posted.hasPrefix("POST /people/token "))
        #expect(HTTPStub.jsonBody(of: posted) == ["challenge": fresh, "key": "02ab", "sig": "1f"])
        unlinked.withLock { $0 = true }
        #expect(try await BoxClient(box: box.url).renew(box, now: later, sign: sign) == .unlinked)
    }

    /// A renewal challenge for another host is never signed.
    @Test func aRenewalChallengeForAnotherHostIsNeverSigned() async throws {
        let challenge = Self.challenge(host: "evil.example.com", actor: nil, name: nil)
        let stub = try await HTTPStub(reply: { _, _ in #"{"challenge":"\#(challenge)","exp":1}"# })
        defer { stub.stop() }
        let signed = OSAllocatedUnfairLock(initialState: 0)
        await #expect(throws: PeelError.self) {
            _ = try await BoxClient(box: URL(string: "http://127.0.0.1:\(stub.port)")!)
                .renew(BoxFixture.box("http://127.0.0.1:\(stub.port)"), now: Self.now) { _ in
                    signed.withLock { $0 += 1 }
                    return VisitorSignature(key: "02ab", sig: "1f")
                }
        }
        #expect(signed.withLock { $0 } == 0)
        #expect(stub.requests.count == 1)
    }

    /// A linked server goes on Peel's own strut as a peer under its short
    /// name (docs/box-agent-peer.md): only one Peel sends a token to, whose
    /// short name is a peer id no server linked before it has, and whose
    /// member can begin a thread there. Its record tells the model who the
    /// person is there, and only that member's own thread is theirs.
    @Test func aServerGoesOnPeelsStrutUnderItsShortName() {
        func link(_ url: String, actor: String = "alice") -> BoxLink {
            BoxLink(url: URL(string: url)!, actor: actor, name: "Evan", token: "strut-person.\(url.count)",
                    exp: .distantFuture, linkedAt: Date(), renewedAt: Date())
        }
        let peel = link("https://peel.stakwork.ai")
        let links = [peel, link("https://peel.example.com"), link("https://strut.lab.example.com/strut"), link("http://plain.example.com"),
                     link("https://acme.example.com"), link("https://odd.example.com", actor: "Evan F"),
                     link("https://deep.example.com", actor: "alice/x"), link("https://nl.example.com", actor: "alice\n"),
                     link("http://127.0.0.1:3410")]
        #expect(BoxLink.peers(of: links, allowsLoopback: false).map(\.peerID) == ["peel", "lab", "acme"])
        #expect(BoxLink.peers(of: links, allowsLoopback: true).map(\.peerID) == ["peel", "lab", "acme", "127.0.0.1"])
        // Its own server keeps its short name once the one before it goes.
        #expect(BoxLink.peers(of: Array(links.dropFirst()), allowsLoopback: false).map(\.url.host) == ["peel.example.com", "strut.lab.example.com", "acme.example.com"])

        let record = peel.strutRecord
        #expect(record.id == "peel" && record.label == "peel" && record.baseUrl == "https://peel.stakwork.ai" && record.token == peel.token)
        #expect(record.description == "Jamie on the Stadeum server peel.stakwork.ai. The user is alice there: its session is alice/<conversation>.")
        for own in ["alice", "alice/peel/agent-1/dm", "alice/peel/agent-1/dm-2"] {
            #expect(peel.ownsSession(own), Comment(rawValue: own))
        }
        for other in ["", "peel/agent-1/dm", "alicex/dm", "tom-1/peel/agent-1/dm", "alice/", "alice//dm", "alice/../dm", "alice/dm-", "alice/dm\n",
                      "alice/" + String(repeating: "a", count: 120)] {
            #expect(!peel.ownsSession(other), Comment(rawValue: other))
        }
    }
}
