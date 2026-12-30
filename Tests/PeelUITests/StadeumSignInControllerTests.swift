import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport
@testable import PeelUI

/// A Stadeum server's `peel://stadeum/signin` that names a person: one yes
/// links Peel there and to the box its answer names, when that yes covers
/// it. Each against one stand-in for both servers on this machine.
@MainActor @Suite(.timeLimit(.minutes(1)))
struct StadeumSignInControllerTests {
    private let folder = TempProfile()

    /// The controller and the boxes, wired as `AppModel` wires them, on an account that signs as `02ab`.
    private func models() throws -> (StadeumSignInController, Boxes) {
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        let boxes = Boxes()
        boxes.sign = { _ in VisitorSignature(key: "02ab", sig: "1f") }
        boxes.open(Profile(developmentAt: folder.url))
        let signIn = StadeumSignInController()
        signIn.sign = { _ in VisitorSignature(key: "02ab", sig: "1f") }
        signIn.allowsLoopback = { true }
        signIn.link = { await boxes.link($0) }
        signIn.ask = { boxes.take($0) }
        return (signIn, boxes)
    }

    /// A server whose answer names the box at `boxHost`, which answers a link with `linked`.
    private func server(boxHost: String = "127.0.0.1", challengeFor: String? = nil, linked: (Int, String)? = nil) async throws -> HTTPStub {
        try await HTTPStub(respond: { port, request in
            if request.hasPrefix("POST /people/link ") { return linked ?? (200, BoxFixture.answer(exp: BoxFixture.later)) }
            guard request.hasPrefix("POST /api/signin/peel/verify ") else { return (200, "[]") }
            let next = BoxFixture.link("http://\(boxHost):\(port)", BoxFixture.challenge(host: challengeFor ?? boxHost, exp: BoxFixture.later))
            return (200, #"{"ok":true,"next":"\#(next)"}"#)
        })
    }

    private func offer(_ stub: HTTPStub, name: String?) throws -> StadeumSignInOffer {
        try #require(StadeumSignInOffer(server: "http://127.0.0.1:\(stub.port)",
                                        challenge: BoxFixture.signInChallenge(host: "127.0.0.1", exp: BoxFixture.later, name: name)))
    }

    private func posts(_ stub: HTTPStub, _ path: String) -> Int {
        stub.requests.filter { $0.hasPrefix("POST \(path) ") }.count
    }

    @Test func oneYesLinksTheServerAndItsBox() async throws {
        let stub = try await server()
        defer { stub.stop() }
        let (signIn, boxes) = try models()
        defer { boxes.close() }
        signIn.take(try offer(stub, name: "Ada"))
        #expect(signIn.asking?.question == "Link Peel to 127.0.0.1?" && signIn.asking?.person == "Ada" && stub.requests.isEmpty)
        await signIn.accept()?.value
        #expect(signIn.result == .linked(host: "127.0.0.1"))
        #expect(boxes.links.map(\.actor) == ["ada-3f9a"] && boxes.asking == nil)
        #expect(posts(stub, "/api/signin/peel/verify") == 1 && posts(stub, "/people/link") == 1)
    }

    /// A box on another host, or one named to a person who only signed in,
    /// gets nothing until it is asked about, after the outcome is dismissed.
    @Test(arguments: [("localhost", "Ada"), ("127.0.0.1", nil)] as [(String, String?)])
    func aBoxTheYesDoesNotCoverIsAsked(boxHost: String, name: String?) async throws {
        let stub = try await server(boxHost: boxHost)
        defer { stub.stop() }
        let (signIn, boxes) = try models()
        defer { boxes.close() }
        signIn.take(try offer(stub, name: name))
        await signIn.accept()?.value
        #expect(signIn.result == (name == nil ? .signedIn(host: "127.0.0.1") : .linked(host: "127.0.0.1")))
        signIn.askNext()
        #expect(boxes.asking == nil)
        signIn.dismissResult()
        signIn.askNext()
        #expect(boxes.asking?.host == boxHost)
        #expect(posts(stub, "/people/link") == 0 && boxes.links.isEmpty)
    }

    /// A box the yes doesn't cover, which Peel would not sign for either: said at once, never asked.
    @Test func aBoxPeelWontSignForIsSaid() async throws {
        let stub = try await server(boxHost: "localhost", challengeFor: "other.example.com")
        defer { stub.stop() }
        let (signIn, boxes) = try models()
        defer { boxes.close() }
        signIn.take(try offer(stub, name: "Ada"))
        await signIn.accept()?.value
        #expect(signIn.result?.title == "Couldn't link Peel" && signIn.result?.detail.contains("other.example.com") == true)
        signIn.dismissResult()
        signIn.askNext()
        #expect(boxes.asking == nil && posts(stub, "/people/link") == 0)
    }

    @Test func aBoxThatRefusesIsSaid() async throws {
        let stub = try await server(linked: (409, #"{"error":"linked_elsewhere"}"#))
        defer { stub.stop() }
        let (signIn, boxes) = try models()
        defer { boxes.close() }
        signIn.take(try offer(stub, name: "Ada"))
        await signIn.accept()?.value
        #expect(signIn.result?.title == "Couldn't link Peel" && signIn.result?.detail.contains("already linked to someone else") == true)
        // Said once, where the person is looking: not kept beside the boxes too.
        #expect(boxes.links.isEmpty && boxes.problem == nil)
    }
}
