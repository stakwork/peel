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

        let live = LocationPayload.liveStart(
            id: "live-1", lat: 37.7749, lng: -122.4194, ts: 1_735_000_000_000, expiresAt: 1_735_003_600_000
        )
        let liveBody = try body(content: live.fallbackText, metadata: try live.metadataJSON())
        let liveMessage = Message.fixture(type: MessageType.text, body: liveBody, content: live.fallbackText)
        #expect(liveMessage.preview == "Live location")
        #expect(liveMessage.threadReplyPreview == "Live location")
        #expect(!liveMessage.isHiddenLocationUpdate)
    }

    private func locationMessage(
        uuid: String,
        chat: String = "02aa",
        fromMe: Bool = false,
        senderAlias: String? = nil,
        serverIndex: Int64? = nil,
        payload: LocationPayload,
        status: Message.Delivery? = nil
    ) throws -> Message {
        let rawBody = try body(content: payload.fallbackText, metadata: try payload.metadataJSON())
        let sender = senderAlias.map { #"{"pubkey":"\#(chat)","alias":"\#($0)"}"# }
        return Message.fixture(
            uuid: uuid,
            serverIndex: serverIndex,
            type: MessageType.text,
            chat: chat,
            fromMe: fromMe,
            sender: sender,
            body: rawBody,
            content: payload.fallbackText,
            timestamp: payload.ts,
            tag: fromMe ? "tag-\(uuid)" : nil,
            status: status?.rawValue
        )
    }

    @Test func foldsLiveUpdatesAndStopInDM() throws {
        let t0: Int64 = 1_735_000_000_000
        let expires: Int64 = t0 + 3_600_000
        let start = try locationMessage(
            uuid: "u0", serverIndex: 1,
            payload: .liveStart(id: "s1", lat: 37.7749, lng: -122.4194, accuracy: 15, ts: t0, expiresAt: expires, seq: 0)
        )
        let u1 = try locationMessage(
            uuid: "u1", serverIndex: 2,
            payload: .liveUpdate(id: "s1", lat: 37.7755, lng: -122.4180, accuracy: 10, ts: t0 + 30_000, seq: 1)
        )
        let u2 = try locationMessage(
            uuid: "u2", serverIndex: 3,
            payload: .liveUpdate(id: "s1", lat: 37.7760, lng: -122.4170, accuracy: 8, ts: t0 + 60_000, seq: 2)
        )
        let stop = try locationMessage(
            uuid: "u3", serverIndex: 4,
            payload: .liveStop(id: "s1", ts: t0 + 90_000, seq: 3)
        )

        let active = LiveLocationState.fold(from: [start, u2, u1], inTribe: false)
        let sActive = try #require(active["s1"])
        #expect(sActive.lat == 37.7760)
        #expect(sActive.lng == -122.4170)
        #expect(sActive.latestSeq == 2)
        #expect(!sActive.stopped)
        #expect(sActive.isActive(at: Date(millisecondsSince1970: t0 + 120_000)))
        #expect(sActive.statusText(at: Date(millisecondsSince1970: t0 + 1_800_000)) == "Live · 30 min left")

        let ended = LiveLocationState.fold(from: [start, u1, u2, stop], inTribe: false)
        let sEnded = try #require(ended["s1"])
        #expect(sEnded.lat == 37.7760)
        #expect(sEnded.latestSeq == 3)
        #expect(sEnded.stopped)
        #expect(!sEnded.isActive(at: Date(millisecondsSince1970: t0 + 120_000)))
        #expect(sEnded.statusText(at: Date(millisecondsSince1970: t0 + 120_000)) == "Live location ended")
    }

    @Test func rejectsSenderSpoofingOutOfOrderSeqAndExpiredUpdates() throws {
        let t0: Int64 = 1_735_000_000_000
        let expires: Int64 = t0 + 900_000 // 15 min

        // Tribe session started by Alice
        let startPayload = LocationPayload.liveStart(
            id: "tribe-sess", lat: 37.77, lng: -122.41, ts: t0, expiresAt: expires, seq: 0
        )
        let startMsg = try locationMessage(
            uuid: "t0", chat: "02tribe", fromMe: false, senderAlias: "Alice", payload: startPayload
        )
        var state = try #require(LiveLocationState(start: startPayload, message: startMsg, inTribe: true))

        // Spoofed update from Bob in the same tribe -> rejected
        let spoofTribe = LocationPayload.liveUpdate(id: "tribe-sess", lat: 10, lng: 20, ts: t0 + 30_000, seq: 1)
        let spoofTribeMsg = try locationMessage(
            uuid: "t1", chat: "02tribe", fromMe: false, senderAlias: "Bob", payload: spoofTribe
        )
        let acceptedSpoofTribe = state.apply(spoofTribeMsg, payload: spoofTribe, inTribe: true)
        #expect(!acceptedSpoofTribe)
        #expect(state.latestSeq == 0)

        // Spoofed update with fromMe flipped -> rejected
        let spoofFromMeMsg = try locationMessage(
            uuid: "t2", chat: "02tribe", fromMe: true, senderAlias: "Alice", payload: spoofTribe
        )
        let acceptedSpoofFromMe = state.apply(spoofFromMeMsg, payload: spoofTribe, inTribe: true)
        #expect(!acceptedSpoofFromMe)

        // Spoofed update from a different chat -> rejected
        let spoofChatMsg = try locationMessage(
            uuid: "t3", chat: "02other", fromMe: false, senderAlias: "Alice", payload: spoofTribe
        )
        let acceptedSpoofChat = state.apply(spoofChatMsg, payload: spoofTribe, inTribe: true)
        #expect(!acceptedSpoofChat)

        // Valid update from Alice at seq 2 -> accepted
        let valid2 = LocationPayload.liveUpdate(id: "tribe-sess", lat: 37.78, lng: -122.42, ts: t0 + 60_000, seq: 2)
        let valid2Msg = try locationMessage(
            uuid: "t4", chat: "02tribe", fromMe: false, senderAlias: "Alice", payload: valid2
        )
        let acceptedValid2 = state.apply(valid2Msg, payload: valid2, inTribe: true)
        #expect(acceptedValid2)
        #expect(state.latestSeq == 2 && state.lat == 37.78)

        // Out-of-order seq 1 and duplicate seq 2 -> rejected
        let stale1 = LocationPayload.liveUpdate(id: "tribe-sess", lat: 37.70, lng: -122.40, ts: t0 + 30_000, seq: 1)
        let stale1Msg = try locationMessage(
            uuid: "t5", chat: "02tribe", fromMe: false, senderAlias: "Alice", payload: stale1
        )
        let acceptedStale1 = state.apply(stale1Msg, payload: stale1, inTribe: true)
        let acceptedDup2 = state.apply(valid2Msg, payload: valid2, inTribe: true)
        #expect(!acceptedStale1)
        #expect(!acceptedDup2)

        // Within 60s clock-skew grace past expires_at -> accepted
        let withinGrace = LocationPayload.liveUpdate(
            id: "tribe-sess", lat: 37.79, lng: -122.43, ts: expires + 59_000, seq: 3
        )
        let graceMsg = try locationMessage(
            uuid: "t6", chat: "02tribe", fromMe: false, senderAlias: "Alice", payload: withinGrace
        )
        let acceptedGrace = state.apply(graceMsg, payload: withinGrace, inTribe: true)
        #expect(acceptedGrace)
        #expect(state.latestSeq == 3)

        // Beyond 60s grace past expires_at -> rejected
        let expired = LocationPayload.liveUpdate(
            id: "tribe-sess", lat: 37.80, lng: -122.44, ts: expires + 61_000, seq: 4
        )
        let expiredMsg = try locationMessage(
            uuid: "t7", chat: "02tribe", fromMe: false, senderAlias: "Alice", payload: expired
        )
        let acceptedExpired = state.apply(expiredMsg, payload: expired, inTribe: true)
        #expect(!acceptedExpired)
        #expect(state.latestSeq == 3)
        #expect(!state.isActive(at: Date(millisecondsSince1970: expires)))
    }

    @Test func hiddenLiveEventsDoNotNotifyCountUnreadPollutePreviewOrAutoResend() async throws {
        let profile = TempProfile()
        let storage = try profile.storage()
        let dm = "02dm"
        let tribe = "02tribe"
        let t0: Int64 = 1_735_000_000_000
        let expires: Int64 = t0 + 3_600_000

        let liveStart = try locationMessage(
            uuid: "dm-live", chat: dm, fromMe: false, serverIndex: 10,
            payload: .liveStart(id: "dm-s1", lat: 37.7749, lng: -122.4194, ts: t0, expiresAt: expires, seq: 0)
        )
        let dmUpdate = try locationMessage(
            uuid: "dm-u1", chat: dm, fromMe: false, serverIndex: 11,
            payload: .liveUpdate(id: "dm-s1", lat: 37.7759, lng: -122.4184, ts: t0 + 30_000, seq: 1)
        )
        let dmStop = try locationMessage(
            uuid: "dm-stop", chat: dm, fromMe: false, serverIndex: 12,
            payload: .liveStop(id: "dm-s1", ts: t0 + 60_000, seq: 2)
        )

        let tribeStart = try locationMessage(
            uuid: "tr-live", chat: tribe, fromMe: false, senderAlias: "Alice", serverIndex: 20,
            payload: .liveStart(id: "tr-s1", lat: 40.7128, lng: -74.0060, ts: t0, expiresAt: expires, seq: 0)
        )
        let tribeUpdate = try locationMessage(
            uuid: "tr-u1", chat: tribe, fromMe: false, senderAlias: "Alice", serverIndex: 21,
            payload: .liveUpdate(id: "tr-s1", lat: 40.7138, lng: -74.0050, ts: t0 + 60_000, seq: 1)
        )

        _ = try storage.apply(Storage.Commit(
            contacts: [(dm, true)],
            messages: [
                (liveStart, false, nil),
                (dmUpdate, false, nil),
                (dmStop, false, nil),
                (tribeStart, false, nil),
                (tribeUpdate, false, nil),
            ],
            tribes: [Tribe(pubkey: tribe, name: "Builders")]
        ))

        // Unread counts: only the `live` start counts (1 each), never `live_update` or `live_stop`.
        let states = try #require(try await first(storage.readStates()))
        #expect(states[dm]?.unread == 1)
        #expect(states[tribe]?.unread == 1)

        // Notifications: `live` notifies; `live_update` and `live_stop` never notify.
        #expect(NotificationPolicy.kind(of: liveStart, callServer: nil) == .message)
        #expect(NotificationPolicy.kind(of: dmUpdate, callServer: nil) == nil)
        #expect(NotificationPolicy.kind(of: dmStop, callServer: nil) == nil)
        #expect(NotificationPolicy.kind(of: tribeUpdate, callServer: nil) == nil)

        // Conversation previews: `live_update` and `live_stop` are skipped; preview stays "Live location".
        let conversations = try #require(try await first(storage.conversations()))
        let dmConv = try #require(conversations.first { $0.chat == dm })
        let tribeConv = try #require(conversations.first { $0.chat == tribe })
        #expect(dmConv.previewLine == "Live location")
        #expect(tribeConv.previewLine == "Alice: Live location")

        // Timeline hides `live_update`/`live_stop` rows while folding them into `liveLocations`.
        let dmTimeline = try #require(try await first(storage.timeline(in: dm)))
        #expect(dmTimeline.messages.map(\.uuid) == ["dm-live"])
        let foldedDM = try #require(dmTimeline.liveLocations["dm-s1"])
        #expect(foldedDM.lat == 37.7759 && foldedDM.stopped && foldedDM.latestSeq == 2)

        let tribeTimeline = try #require(try await first(storage.timeline(in: tribe)))
        #expect(tribeTimeline.messages.map(\.uuid) == ["tr-live"])
        let foldedTribe = try #require(tribeTimeline.liveLocations["tr-s1"])
        #expect(foldedTribe.lat == 40.7138 && !foldedTribe.stopped && foldedTribe.latestSeq == 1)

        // Stale `live_update` messages are never auto-resent on reconnect.
        let now = Date(millisecondsSince1970: t0 + 90_000)
        let failedUpdate = try locationMessage(
            uuid: "own-u1", chat: dm, fromMe: true,
            payload: .liveUpdate(id: "own-s1", lat: 37.77, lng: -122.41, ts: t0 + 30_000, seq: 1),
            status: .failed
        )
        let failedStart = try locationMessage(
            uuid: "own-s1", chat: dm, fromMe: true,
            payload: .liveStart(id: "own-s1", lat: 37.77, lng: -122.41, ts: t0 + 30_000, expiresAt: expires, seq: 0),
            status: .failed
        )
        #expect(!failedUpdate.isAutoResendable(now: now))
        #expect(failedStart.isAutoResendable(now: now))
    }

    @Test func liveLocationThrottleCadenceForDMAndTribe() {
        let dm = LiveLocationThrottle.forChat(isTribe: false)
        #expect(!dm.shouldSend(elapsedSeconds: 29, distanceMeters: 50))
        #expect(!dm.shouldSend(elapsedSeconds: 30, distanceMeters: 19))
        #expect(dm.shouldSend(elapsedSeconds: 30, distanceMeters: 20))
        #expect(dm.shouldSend(elapsedSeconds: 120, distanceMeters: 0))
        #expect(!dm.shouldSend(elapsedSeconds: 119, distanceMeters: 0))

        let tribe = LiveLocationThrottle.forChat(isTribe: true)
        #expect(!tribe.shouldSend(elapsedSeconds: 59, distanceMeters: 100))
        #expect(!tribe.shouldSend(elapsedSeconds: 60, distanceMeters: 24))
        #expect(tribe.shouldSend(elapsedSeconds: 60, distanceMeters: 25))
        #expect(tribe.shouldSend(elapsedSeconds: 180, distanceMeters: 0))
        #expect(!tribe.shouldSend(elapsedSeconds: 179, distanceMeters: 0))
    }

    @Test func tribeLiveLocationCostEstimateMatchesThrottle() {
        let floorMsat: UInt64 = 3_000
        let free = TribeLiveLocationCost(durationMinutes: 60, messageAmountMsat: Tribe(pubkey: "02free").messageAmountMsat)
        #expect(free.pricePerMessageSats == 0 && free.minSats == 0 && free.maxSats == 0)
        let ownerPaid = TribeLiveLocationCost(durationMinutes: 60, messageAmountMsat: Tribe(pubkey: "02paid", pricePerMessageMsat: 10_000, isOwner: true).messageAmountMsat)
        #expect(ownerPaid.pricePerMessageSats == 0 && ownerPaid.minSats == 0 && ownerPaid.maxSats == 0)

        let m15 = TribeLiveLocationCost(durationMinutes: 15, messageAmountMsat: floorMsat)
        #expect(m15.pricePerMessageSats == 3)
        #expect(m15.minMessages == 7 && m15.maxMessages == 17)
        #expect(m15.minSats == 21 && m15.maxSats == 51)

        let h1 = TribeLiveLocationCost(durationMinutes: 60, messageAmountMsat: floorMsat)
        #expect(h1.pricePerMessageSats == 3)
        #expect(h1.minMessages == 22 && h1.maxMessages == 62)
        #expect(h1.minSats == 66 && h1.maxSats == 186)

        let h8 = TribeLiveLocationCost(durationMinutes: 480, messageAmountMsat: floorMsat)
        #expect(h8.minMessages == 162 && h8.maxMessages == 482)
        #expect(h8.minSats == 486 && h8.maxSats == 1_446)

        let paidTribe = Tribe(pubkey: "02paid", pricePerMessageMsat: 10_000)
        let paid1h = TribeLiveLocationCost(durationMinutes: 60, messageAmountMsat: paidTribe.messageAmountMsat)
        #expect(paid1h.pricePerMessageSats == 10)
        #expect(paid1h.minSats == 220 && paid1h.maxSats == 620)
    }
}
