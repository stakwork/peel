import Foundation
import Testing
@testable import PeelCore

struct ConversationPreviewTests {
    private func line(_ type: Int, _ content: String? = nil, media: String? = nil, me: Bool = false,
                      deleted: Bool = false, tribe: Bool = false, from: String? = nil, body: String? = nil) -> String? {
        Conversation(chat: "c", alias: "c", isTribe: tribe, lastContent: content, lastTimestamp: 1,
                     lastFromMe: me, lastType: type, lastMediaType: media, lastDeleted: deleted,
                     lastSenderAlias: from, lastBody: body).previewLine
    }

    @Test func textAndOwnPrefix() {
        #expect(line(MessageType.text, "hello **you**") == "hello you")
        #expect(line(MessageType.text, "hi", me: true) == "You: hi")
    }

    @Test func wordlessMessagesSayWhatTheyAre() {
        #expect(line(MessageType.attachment, nil, media: "image/png") == "Photo")
        #expect(line(MessageType.attachment, nil, media: "video/mp4") == "Video")
        #expect(line(MessageType.attachment, nil, media: "audio/wav") == "Voice message")
        #expect(line(MessageType.attachment, nil, media: "application/zip") == "File")
        #expect(line(MessageType.directPayment) == "Payment")
        #expect(line(MessageType.call) == "Call")
        #expect(line(MessageType.text, deleted: true) == "Message deleted")
    }

    @Test func tribeNamesTheSender() {
        #expect(line(MessageType.text, "this is a test", tribe: true, from: "Paul") == "Paul: this is a test")
        #expect(line(MessageType.attachment, nil, media: "image/png", tribe: true, from: "Paul") == "Paul: Photo")
        #expect(line(MessageType.text, "hi", me: true, tribe: true, from: "Paul") == "You: hi")
        #expect(line(MessageType.text, "hi", tribe: true, from: nil) == "hi")
        #expect(line(MessageType.text, "hi", tribe: true, from: "  ") == "hi")
        #expect(line(MessageType.text, "hi", tribe: false, from: "Paul") == "hi")
    }

    @Test func boostsNameTheBoosterAndAmount() {
        func boost(me: Bool = false, onMine: Bool = true, tribe: Bool = false, from: String? = nil,
                   msat: Int64? = 5_000, deleted: Bool = false) -> String? {
            Conversation(chat: "c", alias: "Nina", isTribe: tribe, lastTimestamp: 1, lastFromMe: me,
                         lastType: MessageType.boost, lastDeleted: deleted, lastSenderAlias: from, lastMsat: msat,
                         lastBoostOnMine: onMine).previewLine
        }
        // Someone's boost on our message.
        #expect(boost(tribe: true, from: "Paul") == "Paul boosted your message: 5 sats")
        #expect(boost(tribe: true) == "Someone boosted your message: 5 sats")
        #expect(boost() == "Nina boosted your message: 5 sats")
        #expect(boost(from: "Nin") == "Nin boosted your message: 5 sats")
        #expect(boost(msat: 1_000) == "Nina boosted your message: 1 sat")
        #expect(boost(msat: nil) == "Nina boosted your message")
        // Someone's boost on another's message.
        #expect(boost(onMine: false, tribe: true, from: "Paul") == "Paul boosted a message: 5 sats")
        #expect(boost(onMine: false, tribe: true) == "Someone boosted a message: 5 sats")
        #expect(boost(onMine: false) == "Nina boosted a message: 5 sats")
        // Ours, whatever it boosts, with no "You: " in front.
        #expect(boost(me: true, onMine: false, tribe: true, from: "Paul") == "You boosted a message: 5 sats")
        #expect(boost(me: true, onMine: true) == "You boosted a message: 5 sats")
        // A deleted one, with no name in front of it.
        #expect(boost(tribe: true, from: "Paul", deleted: true) == "Message deleted")
        #expect(boost(me: true, deleted: true) == "Message deleted")
    }

    @Test func memberRequestsNameTheRequester() {
        #expect(line(MessageType.memberRequest, tribe: true, from: "Paul") == "Paul wants to join")
        #expect(line(MessageType.memberRequest, tribe: true, from: nil) == "Someone wants to join")
        #expect(line(MessageType.memberRequest, tribe: true, from: "  ") == "Someone wants to join")
        #expect(line(MessageType.memberRequest, me: true, tribe: true) == "You asked to join")
        #expect(line(MessageType.memberRequest, deleted: true, tribe: true, from: "Paul") == "Message deleted")
    }

    @Test func noMessageNoLine() {
        #expect(Conversation(chat: "c", alias: nil, isTribe: true).previewLine == nil)
    }

    @Test func locationMessagesShowSharedLocation() throws {
        let pin = LocationPayload.staticPin(id: "loc-preview-1", lat: 37.7749, lng: -122.4194, ts: 1)
        let body = try Engine.json(["content": pin.fallbackText, "metadata": try pin.metadataJSON()])
        #expect(line(MessageType.text, pin.fallbackText, body: body) == "Shared location")
        #expect(line(MessageType.text, pin.fallbackText, me: true, body: body) == "You: Shared location")
        #expect(line(MessageType.text, pin.fallbackText, tribe: true, from: "Paul", body: body) == "Paul: Shared location")
        #expect(line(MessageType.text, pin.fallbackText, deleted: true, body: body) == "Message deleted")

        let live = LocationPayload.liveStart(
            id: "loc-live-1", lat: 37.7749, lng: -122.4194, ts: 1, expiresAt: 3_600_001
        )
        let liveBody = try Engine.json(["content": live.fallbackText, "metadata": try live.metadataJSON()])
        #expect(line(MessageType.text, live.fallbackText, body: liveBody) == "Live location")
        #expect(line(MessageType.text, live.fallbackText, me: true, body: liveBody) == "You: Live location")
        #expect(line(MessageType.text, live.fallbackText, tribe: true, from: "Paul", body: liveBody) == "Paul: Live location")
        #expect(line(MessageType.text, live.fallbackText, deleted: true, body: liveBody) == "Message deleted")
    }

    private func label(_ ms: Int64?, type: Int? = MessageType.text, now: Date) -> String? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return Conversation(chat: "c", alias: "c", isTribe: false, lastContent: "hi", lastTimestamp: ms,
                            lastType: type)
            .dateLabel(now: now, calendar: calendar, locale: Locale(identifier: "en_US"))
    }

    @Test func dateLabelIsTimeToday() {
        let sent: Int64 = 1_699_456_140_000 // 2023-11-08 15:09 UTC
        let now = Date(timeIntervalSince1970: 1_699_470_000) // same day, 19:00 UTC
        let text = label(sent, now: now)
        #expect(text?.contains("3:09") == true)
        #expect(text?.contains("PM") == true)
    }

    @Test func dateLabelIsDateOtherDays() {
        let sent: Int64 = 1_699_456_140_000
        let now = Date(timeIntervalSince1970: 1_699_456_140 + 3 * 86_400)
        #expect(label(sent, now: now) == "Nov 8")
    }

    @Test func dateLabelNilWithoutMessage() {
        #expect(label(nil, now: .now) == nil)
        #expect(label(1_699_456_140_000, type: nil, now: .now) == nil)
    }
}
