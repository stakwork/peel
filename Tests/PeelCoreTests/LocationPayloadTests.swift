import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport

struct LocationPayloadTests {
    private func body(content: String = "Shared location: 37.7749, -122.4194", metadata: String) throws -> String {
        try Engine.json(["content": content, "metadata": metadata])
    }

    @Test func staticRoundTripThroughMetadataAndBody() throws {
        let pin = LocationPayload.staticPin(
            id: "550e8400-e29b-41d4-a716-446655440000",
            lat: 37.774929,
            lng: -122.419416,
            accuracy: 12.5,
            label: "Ferry Building",
            ts: 1_735_000_000_000
        )
        #expect(pin.isValid)
        let metadata = try pin.metadataJSON()
        let decoded = LocationPayload.read(metadata: metadata)
        #expect(decoded == pin)

        let rawBody = try body(content: pin.fallbackText, metadata: metadata)
        #expect(LocationPayload.read(body: rawBody) == pin)
        #expect(ControlMessage.read(rawBody) == nil)
    }

    @Test func coexistsWithTimeZoneInMetadata() throws {
        let pin = LocationPayload.staticPin(
            id: "loc-tz-1",
            lat: 40.7128,
            lng: -74.0060,
            ts: 1_735_000_000_000
        )
        let initialBody = try body(content: pin.fallbackText, metadata: try pin.metadataJSON())
        let withTZ = try TimeZoneOffset.setting("GMT-5", in: initialBody)
        #expect(LocationPayload.read(body: withTZ) == pin)
        let rawMeta = try #require(MessageMetadata.string(in: withTZ))
        if case .object(let fields)? = JSONValue(text: rawMeta) {
            #expect(fields["tz"] == .string("GMT-5"))
        } else {
            Issue.record("expected metadata JSON object")
        }
    }

    @Test func forwardCompatibleLiveKindsDecode() throws {
        let liveJSON = """
        {"peel":{"v":1,"location":{"kind":"live","id":"sess-1","lat":37.7749,"lng":-122.4194,"accuracy":8.0,"ts":1735000000000,"expires_at":1735003600000,"seq":0}}}
        """
        let live = LocationPayload.read(metadata: liveJSON)
        #expect(live?.kind == .live)
        #expect(live?.id == "sess-1")
        #expect(live?.expiresAt == 1_735_003_600_000)
        #expect(live?.seq == 0)

        let updateJSON = """
        {"peel":{"v":1,"location":{"kind":"live_update","id":"sess-1","lat":37.7755,"lng":-122.4180,"ts":1735000030000,"seq":1}}}
        """
        let update = LocationPayload.read(metadata: updateJSON)
        #expect(update?.kind == .liveUpdate)
        #expect(update?.seq == 1)

        let stopJSON = """
        {"peel":{"v":1,"location":{"kind":"live_stop","id":"sess-1","ts":1735000120000,"seq":4}}}
        """
        let stop = LocationPayload.read(metadata: stopJSON)
        #expect(stop?.kind == .liveStop)
        #expect(stop?.lat == nil)
        #expect(stop?.lng == nil)
        #expect(stop?.seq == 4)
    }

    @Test func rejectsOutOfBoundsAndInvalidPayloads() {
        #expect(!LocationPayload.isValidCoordinate(lat: 90.0001, lng: 0))
        #expect(!LocationPayload.isValidCoordinate(lat: -90.0001, lng: 0))
        #expect(!LocationPayload.isValidCoordinate(lat: 0, lng: 180.0001))
        #expect(!LocationPayload.isValidCoordinate(lat: 0, lng: -180.0001))
        #expect(!LocationPayload.isValidCoordinate(lat: .nan, lng: 0))
        #expect(!LocationPayload.isValidCoordinate(lat: 0, lng: .infinity))
        #expect(LocationPayload.isValidCoordinate(lat: 90, lng: 180))
        #expect(LocationPayload.isValidCoordinate(lat: -90, lng: -180))

        // Out-of-range coordinates in JSON
        #expect(LocationPayload.read(metadata: #"{"peel":{"v":1,"location":{"kind":"static","id":"a","lat":91,"lng":0,"ts":1}}}"#) == nil)
        #expect(LocationPayload.read(metadata: #"{"peel":{"v":1,"location":{"kind":"static","id":"a","lat":0,"lng":-181,"ts":1}}}"#) == nil)
        // Missing required fields
        #expect(LocationPayload.read(metadata: #"{"peel":{"v":1,"location":{"kind":"static","id":"  ","lat":10,"lng":20,"ts":1}}}"#) == nil)
        #expect(LocationPayload.read(metadata: #"{"peel":{"v":1,"location":{"kind":"live","id":"a","lat":10,"lng":20,"ts":1,"seq":0}}}"#) == nil)
        #expect(LocationPayload.read(metadata: #"{"peel":{"v":1,"location":{"kind":"live_update","id":"a","lat":10,"lng":20,"ts":1}}}"#) == nil)
        #expect(LocationPayload.read(metadata: #"{"peel":{"v":1,"location":{"kind":"live_stop","id":"a","ts":1}}}"#) == nil)
        // Negative accuracy or seq
        #expect(LocationPayload.read(metadata: #"{"peel":{"v":1,"location":{"kind":"static","id":"a","lat":10,"lng":20,"accuracy":-1,"ts":1}}}"#) == nil)
        #expect(LocationPayload.read(metadata: #"{"peel":{"v":1,"location":{"kind":"live_stop","id":"a","ts":1,"seq":-1}}}"#) == nil)
        // Unsupported version or unknown kind
        #expect(LocationPayload.read(metadata: #"{"peel":{"v":2,"location":{"kind":"static","id":"a","lat":10,"lng":20,"ts":1}}}"#) == nil)
        #expect(LocationPayload.read(metadata: #"{"peel":{"v":1,"location":{"kind":"teleport","id":"a","lat":10,"lng":20,"ts":1}}}"#) == nil)
        // Encoding invalid payload throws
        let invalid = LocationPayload(kind: .static, id: "a", lat: 95, lng: 0, ts: 1)
        #expect(throws: Error.self) { _ = try invalid.metadataJSON() }
    }

    @Test func fallbackTextAndMessagePreview() throws {
        let pin = LocationPayload.staticPin(id: "p1", lat: 37.774929, lng: -122.419416, ts: 1)
        #expect(pin.fallbackText == "Shared location: 37.7749, -122.4194")

        let labeled = LocationPayload.staticPin(id: "p2", lat: 37.774929, lng: -122.419416, label: "Home", ts: 1)
        #expect(labeled.fallbackText == "Shared location (Home): 37.7749, -122.4194")

        let rawBody = try body(content: pin.fallbackText, metadata: try pin.metadataJSON())
        let message = Message.fixture(type: MessageType.text, body: rawBody, content: pin.fallbackText)
        #expect(message.location == pin)
        #expect(message.preview == "Shared location")
        #expect(message.threadReplyPreview == "Shared location")

        var deleted = Message.fixture(type: MessageType.text, body: rawBody, content: pin.fallbackText)
        deleted.deleted = true
        #expect(deleted.location == nil)
        #expect(deleted.preview == "Message deleted")

        let nonText = Message.fixture(type: MessageType.attachment, body: rawBody, content: pin.fallbackText)
        #expect(nonText.location == nil)
    }
}
