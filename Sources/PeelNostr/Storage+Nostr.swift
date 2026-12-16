import Foundation
import GRDB
import PeelCore

extension Storage {
    // MARK: - Nostr contacts, messages & read state

    /// Nostr relay event sequence cursor (`Setting.nostrCursor`).
    public func nostrCursor() throws -> Int64 {
        try value(for: .nostrCursor).flatMap(Int64.init) ?? 0
    }

    public func setNostrCursor(_ seq: Int64) throws {
        try set(String(max(seq, 0)), for: .nostrCursor)
    }

    /// Upserts a Nostr contact, NIP-17 private group DM, or NIP-29 relay group
    /// (`nostr:dm:`, `nostr:group:`, `nostr:nip29:`) into `contact` with
    /// `transport = 'nostr'` and `ready = 1`.
    /// Never mutates a `transport = 'sphinx'` or `transport = 'signal'` row.
    public func upsertNostrContact(
        chatId: String,
        name: String?,
        photoURL: String? = nil,
        addedAt: Int64? = nil
    ) throws {
        guard NostrChatID.isNostr(chatId) else {
            throw PeelError("invalid Nostr chat ID: \(chatId)")
        }
        let cleanName = name?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let photo = photoURL?.httpsOnly
        try writeDatabase { db in
            try Self.upsertNostrContact(db, chatId: chatId, name: cleanName, photoURL: photo, addedAt: addedAt)
        }
    }

    static func upsertNostrContact(
        _ db: Database,
        chatId: String,
        name: String?,
        photoURL: String? = nil,
        addedAt: Int64? = nil
    ) throws {
        try db.execute(
            sql: """
                INSERT INTO contact (pubkey, alias, photoURL, ready, isNew, addedAt, transport)
                VALUES (?, ?, ?, 1, 0, ?, 'nostr')
                ON CONFLICT(pubkey) DO UPDATE SET
                    alias = COALESCE(NULLIF(excluded.alias, ''), contact.alias),
                    photoURL = COALESCE(NULLIF(excluded.photoURL, ''), contact.photoURL),
                    ready = 1,
                    addedAt = COALESCE(contact.addedAt, excluded.addedAt)
                WHERE contact.transport = 'nostr'
                """,
            arguments: [chatId, name, photoURL, addedAt]
        )
    }

    /// Deterministic UUID for a Nostr message so catch-up, live WebSocket frames,
    /// and local send responses deduplicate cleanly.
    public static func nostrMessageUUID(
        chatId: String,
        nostrEventId: String?,
        timestamp: Int64,
        fromMe: Bool,
        sender: String?
    ) -> String {
        if let eventId = nostrEventId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            return "nostr:\(eventId)"
        }
        let who = fromMe ? "me" : (sender?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "peer")
        return "nostr:\(chatId):\(timestamp):\(who)"
    }

    /// Stores (or idempotently updates) a Nostr message in `message` with
    /// `transport = 'nostr'` and ensures its Nostr contact row exists.
    @discardableResult
    public func storeNostrMessage(
        seq: Int64,
        chatId: String,
        nostrEventId: String?,
        senderPubkey: String?,
        senderAlias: String? = nil,
        fromMe: Bool,
        timestamp: Int64,
        text: String?,
        replyToEventId: String? = nil,
        attachments: [SignalAttachmentRef] = [],
        customEmojis: [NostrCustomEmoji] = [],
        localPath: String? = nil
    ) throws -> Message {
        guard NostrChatID.isNostr(chatId) else {
            throw PeelError("invalid Nostr chat ID: \(chatId)")
        }
        let cleanEventId = nostrEventId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let uuid = Self.nostrMessageUUID(
            chatId: chatId,
            nostrEventId: cleanEventId,
            timestamp: timestamp,
            fromMe: fromMe,
            sender: senderPubkey
        )
        let hasAttachment = !attachments.isEmpty
        let messageType = hasAttachment ? MessageType.attachment : MessageType.text
        let primaryAttachment = attachments.first
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let stickerJSON = customEmojis.isEmpty
            ? nil
            : String(decoding: try encoder.encode(customEmojis), as: UTF8.self)
        let attachmentsJSON = hasAttachment
            ? String(decoding: try encoder.encode(attachments), as: UTF8.self)
            : nil
        let senderJSON: String? = {
            var dict: [String: String] = [:]
            if let senderPubkey, !senderPubkey.isEmpty { dict["pubkey"] = senderPubkey }
            if let senderAlias, !senderAlias.isEmpty { dict["alias"] = senderAlias }
            guard !dict.isEmpty, let data = try? encoder.encode(dict) else { return nil }
            return String(decoding: data, as: UTF8.self)
        }()
        let trimmedText = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasVisiblePayload = (trimmedText?.isEmpty == false) || hasAttachment || !customEmojis.isEmpty
        let noWords = !hasVisiblePayload

        return try writeDatabase { db in
            try Self.upsertNostrContact(db, chatId: chatId, name: nil, addedAt: timestamp)
            var replyUUID: String?
            if let replyToEventId = replyToEventId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                replyUUID = try String.fetchOne(
                    db,
                    sql: "SELECT uuid FROM message WHERE chat = ? AND transport = 'nostr' AND nostrEventId = ? LIMIT 1",
                    arguments: [chatId, replyToEventId]
                )
            }
            let status: String? = fromMe ? Message.Delivery.delivered.rawValue : nil
            let stored = try Message.fetchOne(
                db,
                sql: """
                    INSERT INTO message
                        (uuid, serverIndex, type, chat, fromMe, sender, content, timestamp, status,
                         replyUUID, mediaType, fileName, fileSize, noWords, isControl,
                         transport, stickerJSON, signalAttachmentsJSON, signalLocalPath, nostrEventId)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, 'nostr', ?, ?, ?, ?)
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
                        nostrEventId = COALESCE(message.nostrEventId, excluded.nostrEventId),
                        status = COALESCE(excluded.status, message.status)
                    WHERE message.transport = 'nostr' AND message.chat = excluded.chat
                    RETURNING *
                    """,
                arguments: [
                    uuid, seq, messageType, chatId, fromMe, senderJSON, text, timestamp, status,
                    replyUUID, primaryAttachment?.mimeType, primaryAttachment?.filename, primaryAttachment?.size,
                    noWords, stickerJSON, attachmentsJSON, localPath, cleanEventId,
                ]
            )
            guard let stored else {
                throw PeelError("failed to store Nostr message")
            }
            return stored
        }
    }

    /// Adds a NIP-25 reaction on the target message identified by `(chatId, targetEventId)`.
    /// Returns the updated reaction list, or nil if the target message is not stored.
    @discardableResult
    public func applyNostrReaction(
        chatId: String,
        targetEventId: String,
        emoji: String,
        sender: String,
        timestamp: Int64
    ) throws -> [SignalReaction]? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try writeDatabase { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT id, reactionsJSON FROM message WHERE chat = ? AND transport = 'nostr' AND nostrEventId = ? LIMIT 1",
                arguments: [chatId, targetEventId]
            ) else { return nil }
            let id: Int64 = row["id"]
            let existingJSON: String? = row["reactionsJSON"]
            var reactions: [SignalReaction] = existingJSON
                .flatMap { $0.data(using: .utf8) }
                .flatMap { try? JSONDecoder().decode([SignalReaction].self, from: $0) } ?? []

            reactions.removeAll { $0.sender == sender && $0.emoji == emoji }
            reactions.append(SignalReaction(emoji: emoji, sender: sender, timestamp: timestamp))
            let updatedJSON = String(decoding: try encoder.encode(reactions), as: UTF8.self)
            try db.execute(
                sql: "UPDATE message SET reactionsJSON = ? WHERE id = ?",
                arguments: [updatedJSON, id]
            )
            return reactions
        }
    }

    /// Applies a NIP-09 remote delete to `(chatId, targetEventId)`.
    @discardableResult
    public func applyNostrDelete(chatId: String, targetEventId: String) throws -> Message? {
        try writeDatabase { db in
            try Message.fetchOne(
                db,
                sql: """
                    UPDATE message SET
                        deleted = 1, content = NULL, body = NULL, mediaType = NULL,
                        fileName = NULL, fileSize = NULL, stickerJSON = NULL,
                        signalAttachmentsJSON = NULL, signalLocalPath = NULL
                    WHERE chat = ? AND transport = 'nostr' AND nostrEventId = ?
                    RETURNING *
                    """,
                arguments: [chatId, targetEventId]
            )
        }
    }

    /// Records the local cached file path for a downloaded Nostr attachment on a stored message.
    public func setNostrAttachmentLocalPath(messageID: Int64, attachmentID: String, localPath: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try writeDatabase { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT signalAttachmentsJSON FROM message WHERE id = ? AND transport = 'nostr'",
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

    /// Marks a Nostr chat as read up to `upToSeq` (or its newest stored Nostr `seq`),
    /// writing `chatState` with `transport = 'nostr'` and `readPending = 0` so Sphinx
    /// `Engine.pendingReads()` never touches it.
    public func markNostrChatRead(chatId: String, upToSeq: Int64? = nil) throws {
        guard NostrChatID.isNostr(chatId) else { return }
        try writeDatabase { db in
            let previous = try Int64.fetchOne(
                db,
                sql: "SELECT lastRead FROM chatState WHERE chat = ?",
                arguments: [chatId]
            ) ?? -1
            let target = try upToSeq ?? Int64.fetchOne(
                db,
                sql: "SELECT MAX(serverIndex) FROM message WHERE chat = ? AND transport = 'nostr'",
                arguments: [chatId]
            )
            guard let target, target > previous else { return }
            try db.execute(
                sql: """
                    INSERT INTO chatState (chat, lastRead, readPending, transport)
                    VALUES (?, ?, 0, 'nostr')
                    ON CONFLICT(chat) DO UPDATE SET
                        lastRead = MAX(COALESCE(chatState.lastRead, -1), excluded.lastRead),
                        readPending = 0,
                        transport = 'nostr'
                    """,
                arguments: [chatId, target]
            )
        }
    }

    /// Fetches a stored Nostr message by `(chatId, nostrEventId)`.
    public func nostrMessage(in chatId: String, nostrEventId: String) throws -> Message? {
        try readDatabase { db in
            try Message.fetchOne(
                db,
                sql: "SELECT * FROM message WHERE chat = ? AND transport = 'nostr' AND nostrEventId = ? LIMIT 1",
                arguments: [chatId, nostrEventId]
            )
        }
    }
}
