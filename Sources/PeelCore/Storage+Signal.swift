import Foundation
import GRDB

extension Storage {
    /// Returns all concrete chat IDs belonging to `chat`: for a merged contact
    /// (whether `chat` is the `unifiedId`, `sphinxPubkey`, `signalChatId`, or
    /// `nostrChatId`), returns every linked endpoint; otherwise `[chat]`.
    static func chatIDs(for chat: String, in db: Database) throws -> [String] {
        if let link = try ContactLink.fetchOne(
            db,
            sql: """
                SELECT * FROM contact_link
                WHERE unifiedId = ?1 OR sphinxPubkey = ?1 OR signalChatId = ?1 OR nostrChatId = ?1
                LIMIT 1
                """,
            arguments: [chat]
        ) {
            let ids = link.chatIDs
            return ids.isEmpty ? [chat] : ids
        }
        return [chat]
    }

    // MARK: - Merged contacts (`contact_link` + `peel.contact_links`)

    /// Links any 2 or 3 endpoints across Sphinx (`sphinxPubkey`), Signal 1:1
    /// (`signalChatId`), and Nostr 1:1 (`nostrChatId`) into one unified contact
    /// (`unifiedId = sphinxPubkey ?? signalChatId ?? nostrChatId`), and records
    /// the link in synced preferences (`peel.contact_links`).
    @discardableResult
    public func linkContact(
        sphinxPubkey: String? = nil,
        signalChatId: String? = nil,
        nostrChatId: String? = nil,
        defaultTransport: DefaultTransport = .lastUsed,
        updatedAt: Int64 = Date.now.millisecondsSince1970
    ) throws -> ContactLink {
        let sphinx = sphinxPubkey?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let signal = signalChatId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let nostr = nostrChatId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty

        if let sphinx, SignalChatID.isSignal(sphinx) || NostrChatID.isNostr(sphinx) {
            throw PeelError("invalid Sphinx pubkey for contact merge")
        }
        if let signal, !SignalChatID.isDM(signal) {
            throw PeelError("only Signal 1:1 contacts can be merged")
        }
        if let nostr, !NostrChatID.isDM(nostr) {
            throw PeelError("only Nostr 1:1 contacts can be merged")
        }
        let endpoints = [sphinx, signal, nostr].compactMap { $0 }
        guard endpoints.count >= 2, let unifiedId = endpoints.first else {
            throw PeelError("contact merge requires at least two linked transports")
        }

        let link = ContactLink(
            unifiedId: unifiedId,
            sphinxPubkey: sphinx,
            signalChatId: signal,
            nostrChatId: nostr,
            defaultTransport: defaultTransport,
            updatedAt: updatedAt
        )
        let now = Date(millisecondsSince1970: updatedAt)
        try pool.write { db in
            // Remove any prior links that held any of these endpoints under a different unifiedId.
            let displaced = try Self.displacedUnifiedIDs(for: link, in: db)
            for oldUnified in displaced {
                try db.execute(sql: "DELETE FROM contact_link WHERE unifiedId = ?", arguments: [oldUnified])
                _ = try Self.setPreference(.contactLinks, .unlinked, for: oldUnified, at: now, in: db)
            }
            try db.execute(
                sql: """
                    INSERT INTO contact_link (unifiedId, sphinxPubkey, signalChatId, nostrChatId, defaultTransport, updatedAt)
                    VALUES (?, ?, ?, ?, ?, ?)
                    ON CONFLICT(unifiedId) DO UPDATE SET
                        sphinxPubkey = excluded.sphinxPubkey,
                        signalChatId = excluded.signalChatId,
                        nostrChatId = excluded.nostrChatId,
                        defaultTransport = excluded.defaultTransport,
                        updatedAt = excluded.updatedAt
                    """,
                arguments: [
                    link.unifiedId,
                    link.sphinxPubkey,
                    link.signalChatId,
                    link.nostrChatId,
                    link.defaultTransport.rawValue,
                    link.updatedAt,
                ]
            )
            let entry = SyncedContactLink.Entry(
                sphinxPubkey: link.sphinxPubkey,
                signalChatId: link.signalChatId,
                nostrChatId: link.nostrChatId,
                defaultTransport: link.defaultTransport
            )
            _ = try Self.setPreference(.contactLinks, .linked(entry), for: link.unifiedId, at: now, in: db)
        }
        return link
    }

    private static func displacedUnifiedIDs(for link: ContactLink, in db: Database) throws -> [String] {
        var clauses: [String] = []
        var args: [String] = [link.unifiedId]
        if let sphinx = link.sphinxPubkey {
            clauses.append("sphinxPubkey = ?")
            args.append(sphinx)
        }
        if let signal = link.signalChatId {
            clauses.append("signalChatId = ?")
            args.append(signal)
        }
        if let nostr = link.nostrChatId {
            clauses.append("nostrChatId = ?")
            args.append(nostr)
        }
        guard !clauses.isEmpty else { return [] }
        return try String.fetchAll(
            db,
            sql: "SELECT unifiedId FROM contact_link WHERE unifiedId != ? AND (\(clauses.joined(separator: " OR ")))",
            arguments: StatementArguments(args)
        )
    }

    /// Updates the default send transport for a merged contact and writes it to `peel.contact_links`.
    @discardableResult
    public func setDefaultTransport(
        _ defaultTransport: DefaultTransport,
        for unifiedId: String,
        updatedAt: Int64 = Date.now.millisecondsSince1970
    ) throws -> ContactLink? {
        let now = Date(millisecondsSince1970: updatedAt)
        return try pool.write { db in
            guard var link = try ContactLink.fetchOne(
                db,
                sql: """
                    SELECT * FROM contact_link
                    WHERE unifiedId = ?1 OR sphinxPubkey = ?1 OR signalChatId = ?1 OR nostrChatId = ?1
                    LIMIT 1
                    """,
                arguments: [unifiedId]
            ) else { return nil }
            link.defaultTransport = defaultTransport
            link.updatedAt = updatedAt
            try db.execute(
                sql: "UPDATE contact_link SET defaultTransport = ?, updatedAt = ? WHERE unifiedId = ?",
                arguments: [defaultTransport.rawValue, updatedAt, link.unifiedId]
            )
            let entry = SyncedContactLink.Entry(
                sphinxPubkey: link.sphinxPubkey,
                signalChatId: link.signalChatId,
                nostrChatId: link.nostrChatId,
                defaultTransport: link.defaultTransport
            )
            _ = try Self.setPreference(.contactLinks, .linked(entry), for: link.unifiedId, at: now, in: db)
            return link
        }
    }

    /// Unmerges a linked contact and records a tombstone in `peel.contact_links` so the unlink syncs.
    public func unlinkContact(
        unifiedId: String,
        updatedAt: Int64 = Date.now.millisecondsSince1970
    ) throws {
        let now = Date(millisecondsSince1970: updatedAt)
        try pool.write { db in
            let existingLink = try ContactLink.fetchOne(
                db,
                sql: """
                    SELECT * FROM contact_link
                    WHERE unifiedId = ?1 OR sphinxPubkey = ?1 OR signalChatId = ?1 OR nostrChatId = ?1
                    LIMIT 1
                    """,
                arguments: [unifiedId]
            )
            let canonicalId = existingLink?.unifiedId ?? unifiedId
            try db.execute(
                sql: """
                    DELETE FROM contact_link
                    WHERE unifiedId = ?1 OR sphinxPubkey = ?1 OR signalChatId = ?1 OR nostrChatId = ?1
                    """,
                arguments: [canonicalId]
            )
            let deletedLocal = db.changesCount > 0
            let existingContactPref = try PreferenceRow.fetchOne(db, key: ["key": Preferences.contactLinksKey, "identifier": canonicalId])
            let existingLegacyPref = try PreferenceRow.fetchOne(db, key: ["key": Preferences.signalLinksKey, "identifier": canonicalId])
            guard deletedLocal || existingContactPref != nil || existingLegacyPref != nil else { return }
            _ = try Self.setPreference(.contactLinks, .unlinked, for: canonicalId, at: now, in: db)
            if existingLegacyPref != nil {
                _ = try Self.setPreference(.signalLinks, .unlinked, for: canonicalId, at: now, in: db)
            }
        }
    }

    /// Looks up a merged contact link by `unifiedId`, `sphinxPubkey`, `signalChatId`, or `nostrChatId`.
    public func contactLink(for chat: String) throws -> ContactLink? {
        try pool.read { db in
            try ContactLink.fetchOne(
                db,
                sql: """
                    SELECT * FROM contact_link
                    WHERE unifiedId = ?1 OR sphinxPubkey = ?1 OR signalChatId = ?1 OR nostrChatId = ?1
                    LIMIT 1
                    """,
                arguments: [chat]
            )
        }
    }

    /// Every merged contact link.
    public func contactLinks() throws -> [ContactLink] {
        try pool.read { db in
            try ContactLink.fetchAll(db, sql: "SELECT * FROM contact_link ORDER BY updatedAt DESC, unifiedId ASC")
        }
    }

    /// Live updates of merged contact links.
    public func contactLinkUpdates() -> some AsyncSequence<[ContactLink], any Error> {
        ValueObservation
            .trackingConstantRegion { db in
                try ContactLink.fetchAll(db, sql: "SELECT * FROM contact_link ORDER BY updatedAt DESC, unifiedId ASC")
            }
            .removeDuplicates()
            .values(in: pool)
    }

    /// Materializes a synced `peel.contact_links` preference row into `contact_link`
    /// (upsert on `.linked`, delete on `.unlinked`).
    static func applySyncedContactLink(identifier: String, value: String, date: Double, in db: Database) throws {
        guard let json = JSONValue(text: value),
              let synced = Preference<SyncedContactLink>.contactLinks.read(json) else { return }
        switch synced {
        case .linked(let entry):
            guard entry.canonicalUnifiedId == identifier else { return }
            let updatedAt = Int64(max(date, 0) * 1000)
            let link = ContactLink(
                unifiedId: identifier,
                sphinxPubkey: entry.sphinxPubkey,
                signalChatId: entry.signalChatId,
                nostrChatId: entry.nostrChatId,
                defaultTransport: entry.defaultTransport,
                updatedAt: updatedAt
            )
            let displaced = try displacedUnifiedIDs(for: link, in: db)
            for oldUnified in displaced {
                try db.execute(sql: "DELETE FROM contact_link WHERE unifiedId = ?", arguments: [oldUnified])
            }
            try db.execute(
                sql: """
                    INSERT INTO contact_link (unifiedId, sphinxPubkey, signalChatId, nostrChatId, defaultTransport, updatedAt)
                    VALUES (?, ?, ?, ?, ?, ?)
                    ON CONFLICT(unifiedId) DO UPDATE SET
                        sphinxPubkey = excluded.sphinxPubkey,
                        signalChatId = excluded.signalChatId,
                        nostrChatId = excluded.nostrChatId,
                        defaultTransport = excluded.defaultTransport,
                        updatedAt = excluded.updatedAt
                    """,
                arguments: [
                    link.unifiedId,
                    link.sphinxPubkey,
                    link.signalChatId,
                    link.nostrChatId,
                    link.defaultTransport.rawValue,
                    link.updatedAt,
                ]
            )
        case .unlinked:
            try db.execute(sql: "DELETE FROM contact_link WHERE unifiedId = ?", arguments: [identifier])
        }
    }

    /// Materializes a legacy synced `peel.signal_links` preference row into `contact_link`
    /// for backward compatibility with older devices. Skipped if a newer `peel.contact_links`
    /// preference row already exists for `identifier`.
    static func applySyncedSignalLink(identifier: String, value: String, date: Double, in db: Database) throws {
        if let newer = try PreferenceRow.fetchOne(db, key: ["key": Preferences.contactLinksKey, "identifier": identifier]),
           newer.updatedAt >= date {
            return
        }
        guard let json = JSONValue(text: value),
              let synced = Preference<SyncedSignalLink>.signalLinks.read(json) else { return }
        switch synced {
        case .linked(let entry):
            guard entry.sphinxPubkey == identifier else { return }
            let updatedAt = Int64(max(date, 0) * 1000)
            try db.execute(
                sql: "DELETE FROM contact_link WHERE signalChatId = ? AND unifiedId != ?",
                arguments: [entry.signalChatId, identifier]
            )
            try db.execute(
                sql: """
                    INSERT INTO contact_link (unifiedId, sphinxPubkey, signalChatId, nostrChatId, defaultTransport, updatedAt)
                    VALUES (?, ?, ?, NULL, ?, ?)
                    ON CONFLICT(unifiedId) DO UPDATE SET
                        sphinxPubkey = excluded.sphinxPubkey,
                        signalChatId = excluded.signalChatId,
                        defaultTransport = excluded.defaultTransport,
                        updatedAt = excluded.updatedAt
                    """,
                arguments: [identifier, entry.sphinxPubkey, entry.signalChatId, entry.defaultTransport.rawValue, updatedAt]
            )
        case .unlinked:
            try db.execute(sql: "DELETE FROM contact_link WHERE unifiedId = ?", arguments: [identifier])
        }
    }

    // MARK: - Signal contacts, messages & read state

    /// Signal relay event sequence cursor (`Setting.signalCursor`).
    public func signalCursor() throws -> Int64 {
        try value(for: .signalCursor).flatMap(Int64.init) ?? 0
    }

    func setSignalCursor(_ seq: Int64) throws {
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
        try pool.write { db in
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

        return try pool.write { db in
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
        return try pool.write { db in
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
        return try pool.write { db in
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
        try pool.write { db in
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
        try pool.write { db in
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
        return try pool.write { db in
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

    /// The newest non-control, non-deleted message in `chat` (across both Sphinx and
    /// Signal when `chat` is merged), used by `TransportRouter` for `last_used` routing.
    public func latestRoutableMessage(in chat: String) throws -> Message? {
        try pool.read { db in
            let chats = try Self.chatIDs(for: chat, in: db)
            let placeholders = databaseQuestionMarks(count: chats.count)
            return try Message.fetchOne(
                db,
                sql: """
                    SELECT * FROM message
                    WHERE chat IN (\(placeholders)) AND deleted = 0 AND isControl = 0
                    ORDER BY timestamp DESC, id DESC LIMIT 1
                    """,
                arguments: StatementArguments(chats)
            )
        }
    }

    /// Total unread count across Sphinx contacts and tribes ONLY (`transport = 'sphinx'`),
    /// so Sphinx `readAll` never considers Signal unread counts.
    public func sphinxUnreadCount() throws -> Int {
        try pool.read { db in
            try Int.fetchOne(
                db,
                sql: """
                    SELECT IFNULL(SUM((
                        SELECT COUNT(*) FROM message m
                        WHERE m.chat = c.chat AND m.transport = 'sphinx' AND \(Self.countsAsUnreadSQL)
                            AND m.serverIndex > COALESCE(s.lastRead, -1)
                    )), 0)
                    FROM (
                        SELECT pubkey AS chat FROM contact WHERE ready = 1 AND transport = 'sphinx'
                        UNION ALL
                        SELECT pubkey AS chat FROM tribe WHERE left = 0
                    ) c
                    LEFT JOIN chatState s ON s.chat = c.chat
                    """
            ) ?? 0
        }
    }
}
