import Foundation
import GRDB

public protocol ChatSource: Sendable {
    func maxRowID() throws -> Int64
    func messages(after rowID: Int64, limit: Int) throws -> [RawMessageRow]
}

/// Messages' `chat.db`, opened read-only (the process needs Full Disk Access).
public struct ChatDatabase: ChatSource {
    public static let defaultPath = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Library/Messages/chat.db").path
    private let queue: DatabaseQueue

    public init(path: String = ChatDatabase.defaultPath) throws {
        var configuration = Configuration()
        configuration.readonly = true
        queue = try DatabaseQueue(path: path, configuration: configuration)
    }

    public func maxRowID() throws -> Int64 {
        try queue.read { try Int64.fetchOne($0, sql: "SELECT COALESCE(MAX(ROWID), 0) FROM message") ?? 0 }
    }

    public func messages(after rowID: Int64, limit: Int) throws -> [RawMessageRow] {
        try queue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT m.ROWID AS rowid, m.guid, m.text, m.attributedBody, m.date, m.is_from_me, m.service,
                       m.associated_message_type AS assoc, m.cache_has_attachments AS attach, m.item_type,
                       h.id AS handle, c.guid AS chat_guid, c.chat_identifier, c.display_name, c.style
                FROM message m
                LEFT JOIN handle h ON h.ROWID = m.handle_id
                LEFT JOIN chat c ON c.ROWID = (SELECT chat_id FROM chat_message_join WHERE message_id = m.ROWID LIMIT 1)
                WHERE m.ROWID > ? ORDER BY m.ROWID LIMIT ?
                """, arguments: [rowID, limit]).map { row in
                RawMessageRow(
                    rowID: row["rowid"], guid: row["guid"] ?? "", text: row["text"], attributedBody: row["attributedBody"],
                    date: row["date"] ?? 0, isFromMe: (row["is_from_me"] as Int64? ?? 0) != 0, service: row["service"],
                    associatedType: row["assoc"] ?? 0, hasAttachments: (row["attach"] as Int64? ?? 0) != 0,
                    itemType: row["item_type"] ?? 0, handle: row["handle"], chatGUID: row["chat_guid"],
                    chatIdentifier: row["chat_identifier"], displayName: row["display_name"], chatStyle: row["style"]
                )
            }
        }
    }
}
