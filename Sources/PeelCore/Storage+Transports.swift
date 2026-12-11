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

    // MARK: - Wipe on protocol removal (plan.md `d3 = b`)

    /// Deletes all local data belonging to `protocolID`:
    /// - `message` rows with `transport = <id>` (FTS5 `messageText` cleaned by SQLite trigger)
    /// - `contact` rows with `transport = <id>`
    /// - `chatState` rows with `transport = <id>`
    /// - `contact_link` references (downgrading 3-way links to 2-way, or deleting 2-way links + syncing tombstones)
    /// - the protocol's sequence cursor in `setting` (`signalCursor` or `nostrCursor`)
    /// - the protocol's cached media directory (`signal_media/` or `nostr_media/`)
    ///
    /// Core Sphinx rows (`transport = 'sphinx'`) and other enabled protocols are never modified.
    @discardableResult
    public func wipeTransportData(
        for protocolID: MessagingProtocolID,
        updatedAt: Int64 = Date.now.millisecondsSince1970
    ) throws -> TransportWipeReport {
        let transportRaw = protocolID.transport.rawValue
        let cursorSetting: Setting = switch protocolID {
        case .signal: .signalCursor
        case .nostr: .nostrCursor
        }
        let mediaFolderName: String = switch protocolID {
        case .signal: "signal_media"
        case .nostr: "nostr_media"
        }
        let now = Date(millisecondsSince1970: updatedAt)

        var report = try pool.write { db -> TransportWipeReport in
            var result = TransportWipeReport()

            try db.execute(sql: "DELETE FROM message WHERE transport = ?", arguments: [transportRaw])
            result.deletedMessages = db.changesCount

            try db.execute(sql: "DELETE FROM contact WHERE transport = ?", arguments: [transportRaw])
            result.deletedContacts = db.changesCount

            try db.execute(sql: "DELETE FROM chatState WHERE transport = ?", arguments: [transportRaw])
            result.deletedChatStates = db.changesCount

            let linkColumn: String = switch protocolID {
            case .signal: "signalChatId"
            case .nostr: "nostrChatId"
            }
            let affectedLinks = try ContactLink.fetchAll(
                db,
                sql: "SELECT * FROM contact_link WHERE \(linkColumn) IS NOT NULL"
            )
            for link in affectedLinks {
                let nextSphinx = link.sphinxPubkey
                let nextSignal = protocolID == .signal ? nil : link.signalChatId
                let nextNostr = protocolID == .nostr ? nil : link.nostrChatId
                let remaining = [nextSphinx, nextSignal, nextNostr].compactMap { $0 }

                if remaining.count >= 2, let nextUnified = remaining.first {
                    let nextDefault: DefaultTransport = link.defaultTransport.concreteTransport == protocolID.transport
                        ? .lastUsed
                        : link.defaultTransport
                    if nextUnified != link.unifiedId {
                        try db.execute(sql: "DELETE FROM contact_link WHERE unifiedId = ?", arguments: [link.unifiedId])
                        _ = try Self.setPreference(.contactLinks, .unlinked, for: link.unifiedId, at: now, in: db)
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
                        arguments: [nextUnified, nextSphinx, nextSignal, nextNostr, nextDefault.rawValue, updatedAt]
                    )
                    let entry = SyncedContactLink.Entry(
                        sphinxPubkey: nextSphinx,
                        signalChatId: nextSignal,
                        nostrChatId: nextNostr,
                        defaultTransport: nextDefault
                    )
                    _ = try Self.setPreference(.contactLinks, .linked(entry), for: nextUnified, at: now, in: db)
                    result.downgradedLinks += 1
                } else {
                    try db.execute(sql: "DELETE FROM contact_link WHERE unifiedId = ?", arguments: [link.unifiedId])
                    _ = try Self.setPreference(.contactLinks, .unlinked, for: link.unifiedId, at: now, in: db)
                    if let _ = try PreferenceRow.fetchOne(db, key: ["key": Preferences.signalLinksKey, "identifier": link.unifiedId]) {
                        _ = try Self.setPreference(.signalLinks, .unlinked, for: link.unifiedId, at: now, in: db)
                    }
                    result.removedLinks += 1
                }
            }

            try db.execute(sql: "DELETE FROM setting WHERE key = ?", arguments: [cursorSetting.rawValue])
            return result
        }

        let mediaDir = directory.appending(path: mediaFolderName)
        if FileManager.default.fileExists(atPath: mediaDir.path) {
            try FileManager.default.removeItem(at: mediaDir)
            report.removedMediaDirectory = true
        }
        return report
    }

    // MARK: - Cross-transport routing & unread helpers

    /// The newest non-control, non-deleted message in `chat` (across all linked transports
    /// when `chat` is merged), used by `TransportRouter` for `last_used` routing.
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
    /// so Sphinx `readAll` never considers Signal or Nostr unread counts.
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
