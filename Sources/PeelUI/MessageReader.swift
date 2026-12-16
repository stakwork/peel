import Foundation
import PeelCore

/// A long message open whole, outside any list (`AppModel.reader`): what the
/// reader shows. The list only ever draws its bounded preview
/// (`ChatRow.longPreview`); laying the whole text out in a row is what froze
/// it (a 183K-character tribe catalogue, a 258K-character DM).
public struct ReaderMessage: Identifiable, Equatable, Sendable {
    /// The row's id, so opening the same message again keeps the panel.
    public let id: String
    public let chat: String
    /// Who sent it, as the row names them.
    public let sender: String
    public let date: Date
    /// The whole text, as sent.
    public let text: String

    public init(id: String, chat: String, sender: String, date: Date, text: String) {
        self.id = id
        self.chat = chat
        self.sender = sender
        self.date = date
        self.text = text
    }
}

extension AppModel {
    /// Opens `row`'s whole text in the reader. A thread or the chat's details
    /// open in the same side panel on the Mac: the reader covers them until
    /// it closes, and opening either closes it.
    public func openReader(_ row: ChatRow) {
        reader = ReaderMessage(
            id: row.id, chat: row.message.chat, sender: row.sender.label, date: row.date, text: row.message.shownText
        )
    }

    public func closeReader() {
        reader = nil
    }
}
