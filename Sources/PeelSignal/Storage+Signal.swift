import Foundation
import GRDB
import PeelCore

extension Storage {
    // MARK: - Signal contacts, messages & read state

    /// Signal relay event sequence cursor (`Setting.signalCursor`).
    public func signalCursor() throws -> Int64 {
        try value(for: .signalCursor).flatMap(Int64.init) ?? 0
    }

    public func setSignalCursor(_ seq: Int64) throws {
        try set(String(max(seq, 0)), for: .signalCursor)
    }

    /// Upserts a Signal contact or group (`signal:dm:<aci>` or `signal:group:<id>`)
    /// into `contact` with `transport = 'signal'` and `ready = 1`.
    /// Never mutates a `transport = 'sphinx'` row.
    public func upsertSignalContact(
        chatId: String,
        name: String?,
        photoURL: String? = nil,
        addedAt: Int64? = nil
    ) throws {
        guard SignalChatID.isSignal(chatId) else {
            throw PeelError("invalid Signal chat ID: \(chatId)")
        }
        let cleanName = name?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let photo = photoURL?.httpsOnly
        try writeDatabase { db in
            try Self.upsertSignalContact(db, chatId: chatId, name: cleanName, photoURL: photo, addedAt: addedAt)
        }
    }

    static func upsertSignalContact(
        _ db: Database,
        chatId: String,
        name: String?,
        photoURL: String? = nil,
        addedAt: Int64? = nil
    ) throws {
        try db.execute(
            sql: """
                INSERT INTO contact (pubkey, alias, photoURL, ready, isNew, addedAt, transport)
                VALUES (?, ?, ?, 1, 0, ?, 'signal')
                ON CONFLICT(pubkey) DO UPDATE SET
                    alias = COALESCE(NULLIF(excluded.alias, ''), contact.alias),
                    photoURL = COALESCE(NULLIF(excluded.photoURL, ''), contact.photoURL),
                    ready = 1,
                    addedAt = COALESCE(contact.addedAt, excluded.addedAt)
                WHERE contact.transport = 'signal'
                """,
            arguments: [chatId, name, photoURL, addedAt]
        )
    }

    /// Deterministic UUID for a Signal message so catch-up, live WebSocket frames,
    /// and local send responses deduplicate cleanly.
    public static func signalMessageUUID(chatId: String, timestamp: Int64, fromMe: Bool, sender: String?) -> String {
        let who = fromMe ? "me" : (sender?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "peer")
        return "signal:\(chatId):\(timestamp):\(who)"
    }

    /// Stores (or idempotently updates) a Signal message in `message` with
    /// `transport = 'signal'` and ensures its Signal contact row exists.
    @discardableResult
    public func storeSignalMessage(
        seq: Int64,
        chatId: String,
        sender: String?,
        senderAlias: String? = nil,
        fromMe: Bool,
        timestamp: Int64,
        text: String?,
        quoteTimestamp: Int64? = nil,
        attachments: [SignalAttachmentRef] = [],
        sticker: SignalSticker? = nil,
        localPath: String? = nil
    ) throws -> Message {
        guard SignalChatID.isSignal(chatId) else {
            throw PeelError("invalid Signal chat ID: \(chatId)")
        }
        let uuid = Self.signalMessageUUID(chatId: chatId, timestamp: timestamp, fromMe: fromMe, sender: sender)
        let hasAttachment = !attachments.isEmpty
        let messageType = hasAttachment ? MessageType.attachment : MessageType.text
        let primaryAttachment = attachments.first
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let stickerJSON = try sticker.map { String(decoding: try encoder.encode($0), as: UTF8.self) }
        let attachmentsJSON = hasAttachment
            ? String(decoding: try encoder.encode(attachments), as: UTF8.self)
            : nil
        let senderJSON: String? = {
            var dict: [String: String] = [:]
            if let sender, !sender.isEmpty { dict["pubkey"] = sender }
            if let senderAlias, !senderAlias.isEmpty { dict["alias"] = senderAlias }
            guard !dict.isEmpty, let data = try? encoder.encode(dict) else { return nil }
            return String(decoding: data, as: UTF8.self)
        }()
        let trimmedText = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasVisiblePayload = (trimmedText?.isEmpty == false) || hasAttachment || sticker != nil
        let noWords = !hasVisiblePayload

        return try writeDatabase { db in
            try Self.upsertSignalContact(db, chatId: chatId, name: nil, addedAt: timestamp)
            // Resolve quote target to stored message UUID if present in the same chat.
            var replyUUID: String?
            if let quoteTimestamp {
                replyUUID = try String.fetchOne(
                    db,
                    sql: "SELECT uuid FROM message WHERE chat = ? AND transport = 'signal' AND signalTimestamp = ? LIMIT 1",
                    arguments: [chatId, quoteTimestamp]
                )
            }
            let status: String? = fromMe ? Message.Delivery.delivered.rawValue : nil
            let stored = try Message.fetchOne(
                db,
                sql: """
                    INSERT INTO message
                        (uuid, serverIndex, type, chat, fromMe, sender, content, timestamp, status,
                         replyUUID, mediaType, fileName, fileSize, noWords, isControl,
                         transport, stickerJSON, signalAttachmentsJSON, signalLocalPath, signalTimestamp)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, 'signal', ?, ?, ?, ?)
                    ON CONFLICT(uuid) DO UPDATE SET
                        serverIndex = COALESCE(excluded.serverIndex, message.serverIndex),
                        content = CASE WHEN message.deleted THEN NULL ELSE COALESCE(message.content, excluded.content) END,
                        mediaType = CASE WHEN message.deleted THEN NULL ELSE COALESCE(message.mediaType, excluded.mediaType) END,
                        fileName = CASE WHEN message.deleted THEN NULL ELSE COALESCE(message.fileName, excluded.fileName) END,
                        fileSize = CASE WHEN message.deleted THEN NULL ELSE COALESCE(message.fileSize, excluded.fileSize) END,
                        stickerJSON = CASE WHEN message.deleted THEN NULL ELSE COALESCE(message.stickerJSON, excluded.stickerJSON) END,
                        signalAttachmentsJSON = CASE WHEN message.deleted THEN NULL ELSE COALESCE(message.signalAttachmentsJSON, excluded.signalAttachmentsJSON) END,
                        signalLocalPath = COALESCE(message.signalLocalPath, excluded.signalLocalPath),
                        replyUUID = COALESCE(message.replyUUID, excluded.replyUUID),
                        status = COALESCE(excluded.status, message.status)
                    WHERE message.transport = 'signal' AND message.chat = excluded.chat
                    RETURNING *
                    """,
                arguments: [
                    uuid, seq, messageType, chatId, fromMe, senderJSON, text, timestamp, status,
                    replyUUID, primaryAttachment?.mimeType, primaryAttachment?.filename, primaryAttachment?.size,
                    noWords, stickerJSON, attachmentsJSON, localPath, timestamp,
                ]
            )
            guard let stored else {
                throw PeelError("failed to store Signal message")
            }
            return stored
        }
    }

    /// Adds or removes a Signal reaction on the target message identified by `(chatId, targetTimestamp)`.
    /// Returns the updated reaction list, or nil if the target message is not stored.
    @discardableResult
    public func applySignalReaction(
        chatId: String,
        targetTimestamp: Int64,
        emoji: String,
        sender: String,
        timestamp: Int64,
        isRemove: Bool
    ) throws -> [SignalReaction]? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try writeDatabase { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT id, reactionsJSON FROM message WHERE chat = ? AND transport = 'signal' AND signalTimestamp = ? LIMIT 1",
                arguments: [chatId, targetTimestamp]
            ) else { return nil }
            let id: Int64 = row["id"]
            let existingJSON: String? = row["reactionsJSON"]
            var reactions: [SignalReaction] = existingJSON
                .flatMap { $0.data(using: .utf8) }
                .flatMap { try? JSONDecoder().decode([SignalReaction].self, from: $0) } ?? []

            reactions.removeAll { $0.sender == sender && $0.emoji == emoji }
            if !isRemove {
                // Signal allows one reaction per sender per message; replace any prior emoji from same sender.
                reactions.removeAll { $0.sender == sender }
                reactions.append(SignalReaction(emoji: emoji, sender: sender, timestamp: timestamp))
            }
            let updatedJSON: String? = reactions.isEmpty
                ? nil
                : String(decoding: try encoder.encode(reactions), as: UTF8.self)
            try db.execute(
                sql: "UPDATE message SET reactionsJSON = ? WHERE id = ?",
                arguments: [updatedJSON, id]
            )
            return reactions
        }
    }

    /// Applies a Signal message edit to `(chatId, targetTimestamp)`.
    /// Updating `content` automatically refreshes the FTS5 `messageText` search index via SQLite triggers.
    @discardableResult
    public func applySignalEdit(
        chatId: String,
        targetTimestamp: Int64,
        text: String,
        editedAt: Int64
    ) throws -> Message? {
        let noWords = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return try writeDatabase { db in
            try Message.fetchOne(
                db,
                sql: """
                    UPDATE message SET content = ?, editedAt = ?, noWords = ?
                    WHERE chat = ? AND transport = 'signal' AND signalTimestamp = ? AND deleted = 0
                    RETURNING *
                    """,
                arguments: [text, editedAt, noWords, chatId, targetTimestamp]
            )
        }
    }

    /// Applies a Signal remote delete to `(chatId, targetTimestamp)`.
    @discardableResult
    public func applySignalDelete(chatId: String, targetTimestamp: Int64) throws -> Message? {
        try writeDatabase { db in
            try Message.fetchOne(
                db,
                sql: """
                    UPDATE message SET
                        deleted = 1, content = NULL, body = NULL, mediaType = NULL,
                        fileName = NULL, fileSize = NULL, stickerJSON = NULL,
                        signalAttachmentsJSON = NULL, signalLocalPath = NULL
                    WHERE chat = ? AND transport = 'signal' AND signalTimestamp = ?
                    RETURNING *
                    """,
                arguments: [chatId, targetTimestamp]
            )
        }
    }

    /// Records the local cached file path for a downloaded Signal attachment on a stored message.
    public func setSignalAttachmentLocalPath(messageID: Int64, attachmentID: String, localPath: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try writeDatabase { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT signalAttachmentsJSON FROM message WHERE id = ? AND transport = 'signal'",
                arguments: [messageID]
            ) else { return }
            let raw: String? = row["signalAttachmentsJSON"]
            var updatedJSON = raw
            if let data = raw?.data(using: .utf8),
               var list = try? JSONDecoder().decode([SignalAttachmentRef].self, from: data) {
                for i in list.indices where list[i].id == attachmentID {
                    list[i].localPath = localPath
                }
                updatedJSON = String(decoding: try encoder.encode(list), as: UTF8.self)
            }
            try db.execute(
                sql: "UPDATE message SET signalLocalPath = ?, signalAttachmentsJSON = ? WHERE id = ?",
                arguments: [localPath, updatedJSON, messageID]
            )
        }
    }

    /// Marks a Signal chat as read up to `upToSeq` (or its newest stored Signal `seq`),
    /// writing `chatState` with `transport = 'signal'` and `readPending = 0` so Sphinx
    /// `Engine.pendingReads()` never touches it.
    /// Returns the `signalTimestamp`s of incoming messages that just became read.
    @discardableResult
    public func markSignalChatRead(chatId: String, upToSeq: Int64? = nil) throws -> [Int64] {
        guard SignalChatID.isSignal(chatId) else { return [] }
        return try writeDatabase { db in
            let previous = try Int64.fetchOne(
                db,
                sql: "SELECT lastRead FROM chatState WHERE chat = ?",
                arguments: [chatId]
            ) ?? -1
            let target = try upToSeq ?? Int64.fetchOne(
                db,
                sql: "SELECT MAX(serverIndex) FROM message WHERE chat = ? AND transport = 'signal'",
                arguments: [chatId]
            )
            guard let target, target > previous else { return [] }
            let newlyRead = try Int64.fetchAll(
                db,
                sql: """
                    SELECT signalTimestamp FROM message
                    WHERE chat = ? AND transport = 'signal' AND fromMe = 0
                      AND serverIndex > ? AND serverIndex <= ?
                      AND signalTimestamp IS NOT NULL
                    ORDER BY serverIndex ASC
                    """,
                arguments: [chatId, previous, target]
            )
            try db.execute(
                sql: """
                    INSERT INTO chatState (chat, lastRead, readPending, transport)
                    VALUES (?, ?, 0, 'signal')
                    ON CONFLICT(chat) DO UPDATE SET
                        lastRead = MAX(COALESCE(chatState.lastRead, -1), excluded.lastRead),
                        readPending = 0,
                        transport = 'signal'
                    """,
                arguments: [chatId, target]
            )
            return newlyRead
        }
    }
}
