import Foundation
import Testing
@testable import PeelCore

struct InviteCheckTests {
    private let code = String(repeating: "ab", count: 32)

    @Test func brokerHostMapsToMixer() {
        #expect(InviteCheck.checkURL(forServer: "mqtt-broker.v2.sphinx.chat:8883")?.absoluteString
            == "https://mixer.v2.sphinx.chat/api/invite/check")
        #expect(InviteCheck.checkURL(forServer: "mqtt-broker.v2two.sphinx.chat:8883")?.absoluteString
            == "https://mixer.v2two.sphinx.chat/api/invite/check")
        #expect(InviteCheck.checkURL(forServer: "MQTT-Broker.v2.sphinx.chat")?.host == "mixer.v2.sphinx.chat")
    }

    @Test func otherHostsHaveNoURL() {
        for server in ["127.0.0.1:1883", "localhost:8883", "broker.example.com:8883", "mqtt-broker.",
                       "mqtt-broker", "mqttbroker.v2.sphinx.chat", ""] {
            #expect(InviteCheck.checkURL(forServer: server) == nil)
        }
        #expect(InviteCheck.checkURL(forServer: "127.0.0.1:1883") == nil)
        #expect(InviteCheck.checkURL(forServer: "10.0.0.5:8883") == nil)
        #expect(InviteCheck.checkURL(forServer: "mqtt-broker.") == nil)
    }

    private func outcome(_ status: Int, _ body: String = "") async -> InviteCheck.Outcome {
        await InviteCheck.check(code: code, server: "mqtt-broker.v2.sphinx.chat:8883") { _, _ in (status, Data(body.utf8)) }
    }

    @Test func answersMapToOutcomes() async {
        #expect(await outcome(200, #"{"valid":true}"#) == .valid)
        #expect(await outcome(200, #"{"valid":false}"#) == .invalid)
        #expect(await outcome(429) == .rateLimited)
        #expect(await outcome(404) == .unavailable("no route"))
        #expect(await outcome(405) == .unavailable("no route"))
        #expect(await outcome(500) == .unavailable("status 500"))
        #expect(await outcome(200, "<html>") == .unavailable("unreadable answer"))
        #expect(await outcome(200, #"{"valid":"yes"}"#) == .unavailable("unreadable answer"))
    }

    @Test func requestIsAPostOfTheCodeInTheBodyOnly() async {
        let seen = Box()
        _ = await InviteCheck.check(code: code, server: "mqtt-broker.v2.sphinx.chat:8883") { url, body in
            seen.set(url, body)
            return (200, Data(#"{"valid":true}"#.utf8))
        }
        #expect(seen.url?.absoluteString.contains(code) == false)
        #expect(seen.body == Data(#"{"code":"\#(code)"}"#.utf8))
    }

    @Test func transportFailures() async {
        func run(_ code: URLError.Code) async -> InviteCheck.Outcome {
            await InviteCheck.check(code: self.code, server: "mqtt-broker.v2.sphinx.chat:8883") { _, _ in throw URLError(code) }
        }
        #expect(await run(.notConnectedToInternet) == .offline)
        #expect(await run(.networkConnectionLost) == .offline)
        #expect(await run(.dataNotAllowed) == .offline)
        #expect(await run(.timedOut) == .unavailable("timeout"))
        #expect(await run(.cannotFindHost) == .unavailable("dns"))
        #expect(await run(.secureConnectionFailed) == .unavailable("tls"))
    }

    @Test func noMixerOrBadCodeSendsNothing() async {
        let result = await InviteCheck.check(code: code, server: "127.0.0.1:1883") { _, _ in
            Issue.record("must not be called")
            return (200, Data())
        }
        #expect(result == .unavailable("no mixer for this server"))
        let bad = await InviteCheck.check(code: "nothex", server: "mqtt-broker.v2.sphinx.chat:8883") { _, _ in
            Issue.record("must not be called")
            return (200, Data())
        }
        #expect(bad == .unavailable("code format"))
    }

    @Test func acceptKeepsUserOnlyForTheRightOutcomes() throws {
        try InviteCheck.accept(.valid)
        try InviteCheck.accept(.unavailable("timeout"))
        #expect(throws: PeelError.self) { try InviteCheck.accept(.invalid) }
        #expect(throws: PeelError.self) { try InviteCheck.accept(.rateLimited) }
        #expect(throws: PeelError.self) { try InviteCheck.accept(.offline) }
    }

    @Test func logLinesHoldNoCode() {
        #expect(InviteCheck.Outcome.valid.logLine == "invite check: valid")
        #expect(InviteCheck.Outcome.invalid.logLine == "invite check: invalid")
        #expect(InviteCheck.Outcome.unavailable("no route").logLine == "invite check: unavailable(no route)")
    }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var _url: URL?, _body: Data?
        var url: URL? { lock.withLock { _url } }
        var body: Data? { lock.withLock { _body } }
        func set(_ url: URL, _ body: Data) { lock.withLock { _url = url; _body = body } }
    }
}
