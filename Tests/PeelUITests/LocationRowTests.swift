import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport
@testable import PeelUI

private let dm = keyG
private let me = Sender(alias: "me", hue: PersonHue(pubkey: "me", alias: "me", inTribe: false), isMe: true)
private let people = ChatRow.People(me: me, contact: Sender(alias: "them", hue: PersonHue(pubkey: dm, alias: "them", inTribe: false)))

struct LocationRowTests {
    private func locationMessage(_ n: Int, payload: LocationPayload, fromMe: Bool = false) throws -> Message {
        let body = try Engine.json(["content": payload.fallbackText, "metadata": try payload.metadataJSON()])
        var message = Message.fixture(
            uuid: uuid(n),
            serverIndex: Int64(n),
            type: MessageType.text,
            chat: dm,
            fromMe: fromMe,
            body: body,
            content: payload.fallbackText,
            timestamp: payload.ts
        )
        message.id = Int64(n) + 1
        return message
    }

    @Test func hidesLiveUpdatesAndFoldsIntoLiveRow() throws {
        let t0: Int64 = 1_735_000_000_000
        let expires: Int64 = t0 + 3_600_000
        let start = try locationMessage(
            1,
            payload: .liveStart(id: "sess-1", lat: 37.7749, lng: -122.4194, ts: t0, expiresAt: expires, seq: 0)
        )
        let update = try locationMessage(
            2,
            payload: .liveUpdate(id: "sess-1", lat: 37.7800, lng: -122.4100, ts: t0 + 30_000, seq: 1)
        )
        let stop = try locationMessage(
            3,
            payload: .liveStop(id: "sess-1", ts: t0 + 60_000, seq: 2)
        )

        let rows = ChatRow.rows([start, update, stop], parents: [:], inTribe: false, people: people)
        #expect(rows.count == 1)
        #expect(rows[0].location?.id == "sess-1")
        let folded = try #require(rows[0].liveLocation)
        #expect(folded.lat == 37.7800)
        #expect(folded.lng == -122.4100)
        #expect(folded.latestSeq == 2)
        #expect(folded.stopped)
    }
}
