import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport
@testable import PeelUI

private let dm = keyG
private let me = Sender(alias: "me", hue: PersonHue(pubkey: "me", alias: "me", inTribe: false), isMe: true)
private let people = ChatRow.People(me: me, contact: Sender(alias: "them", hue: PersonHue(pubkey: dm, alias: "them", inTribe: false)))

private func message(_ n: Int, content: String) -> Message {
    var message = Message.fixture(uuid: uuid(n), serverIndex: Int64(n), chat: dm, content: content, timestamp: Int64(n) * 1_000)
    message.id = Int64(n) + 1
    return message
}

/// A message too long to lay out in a list (a tribe's 183K-character
/// catalogue froze the chat): its row carries a bounded preview, which the
/// row draws with "Show more", and the reader opens the whole text.
struct LongMessageRowTests {
    private static let catalogue = (1...3_446).map { "Item \($0): catalogue description, see sphinx.chat://?action=tribeV2&pubkey=02ab_\($0)" }
        .joined(separator: "\n")

    @Test func aLongMessageRowGetsAPreviewAndNoCard() throws {
        let rows = ChatRow.rows([message(1, content: "short"), message(2, content: Self.catalogue)],
                                parents: [:], inTribe: false, people: people)
        #expect(rows.count == 2)
        #expect(rows[0].longPreview == nil)
        let long = try #require(rows[1].longPreview)
        #expect(long.text.count <= MessageMarkup.LongText.previewCharacters)
        #expect(long.remainingLines > 3_000)
        // Finding a card would read every word on each rebuild; the reader has the links.
        #expect(rows[1].card == nil)
    }
}
