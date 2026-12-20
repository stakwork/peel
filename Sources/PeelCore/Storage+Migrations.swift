import Foundation
import GRDB

// Migrations. Real accounts have already run every shipped one, so:
//
// - Append only. Add a new `vN` at the end; never edit, reorder, rename or
//   remove a shipped migration.
// - Literals only. A migration must not read live Swift constants
//   (`MessageType`, `Tribe.Status`, status strings): if one changes, old and
//   new databases would end up with different indexes or backfills. Write the
//   value and name the constant in a comment.
// - One test per data backfill, plus the whole chain in `MigrationTests`.

extension Storage {
    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            // Opaque entries owned by the core; see StateCodec.
            try db.create(table: "coreState") { t in
                t.primaryKey("key", .text)
                t.column("value", .blob).notNull()
            }
            try db.create(table: "setting") { t in
                t.primaryKey("key", .text)
                t.column("value", .text).notNull()
            }
            try db.create(table: "message") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("uuid", .text).unique()
                t.column("serverIndex", .integer).indexed()
                t.column("type", .integer).notNull()
                t.column("chat", .text).notNull()
                t.column("fromMe", .boolean).notNull()
                t.column("sender", .text)
                t.column("body", .text)
                t.column("content", .text)
                t.column("msat", .integer)
                t.column("timestamp", .integer)
                t.column("tag", .text).indexed()
                t.column("paymentHash", .text)
                t.column("status", .text)
            }
            try db.create(index: "message_chat_timestamp", on: "message", columns: ["chat", "timestamp"])
        }
        migrator.registerMigration("v2") { db in
            // Names and photos are not core state; they come with messages and invites.
            try db.create(table: "contact") { t in
                t.primaryKey("pubkey", .text)
                t.column("alias", .text)
                t.column("photoURL", .text)
            }
            try db.execute(sql: """
                INSERT INTO contact (pubkey, alias, photoURL)
                SELECT chat, json_extract(sender, '$.alias'), json_extract(sender, '$.photo_url')
                FROM message
                WHERE fromMe = 0 AND json_valid(sender) AND json_extract(sender, '$.pubkey') = chat
                GROUP BY chat HAVING id = MAX(id)
                """)
        }
        migrator.registerMigration("v3") { db in
            // A contact is ready once the core holds their key; only those are conversations.
            try db.alter(table: "contact") { t in
                t.add(column: "ready", .boolean).notNull().defaults(to: false)
            }
        }
        migrator.registerMigration("v4") { db in
            // Read markers and mute levels, mirrored from the server so other
            // devices agree. `lastRead` is a server message index.
            try db.create(table: "chatState") { t in
                t.primaryKey("chat", .text)
                t.column("lastRead", .integer)
                t.column("muteLevel", .integer).notNull().defaults(to: 0)
            }
        }
        migrator.registerMigration("v5") { db in
            // Unread counts and read markers look up a chat's server indexes.
            try db.create(index: "message_chat_serverIndex", on: "message", columns: ["chat", "serverIndex"])
        }
        migrator.registerMigration("v6") { db in
            // Tribes are core contacts too; this says which, and what the registry says about them.
            try db.create(table: "tribe") { t in
                t.primaryKey("pubkey", .text)
                t.column("name", .text)
                t.column("photoURL", .text)
                t.column("summary", .text)
                t.column("host", .text)
                t.column("pricePerMessageMsat", .integer).notNull().defaults(to: 0)
                t.column("escrowMsat", .integer).notNull().defaults(to: 0)
                t.column("isPrivate", .boolean).notNull().defaults(to: false)
                t.column("isOwner", .boolean).notNull().defaults(to: false)
                t.column("left", .boolean).notNull().defaults(to: false)
            }
            // Unread counts read only the index: a tribe's whole history can be unread.
            try db.create(
                index: "message_unread", on: "message", columns: ["chat", "fromMe", "type", "serverIndex"]
            )
        }
        migrator.registerMigration("v7") { db in
            // Where this account stands in each tribe, and the pinned message.
            try db.alter(table: "tribe") { t in
                t.add(column: "status", .integer).notNull().defaults(to: 0) // Tribe.Status.active
                t.add(column: "pin", .text)
            }
            // Tribe messages that mention this account, for the Mentions list
            // and the unread count of a chat set to mentions only.
            try db.alter(table: "message") { t in
                t.add(column: "mentionsMe", .boolean).notNull().defaults(to: false)
            }
            try db.execute(sql: """
                CREATE INDEX message_mentions ON message (chat, serverIndex) WHERE mentionsMe = 1
                """)
        }
        migrator.registerMigration("v8") { db in
            // Replies and threads: what a message answers and the thread it is in.
            try db.alter(table: "message") { t in
                t.add(column: "replyUUID", .text)
                t.add(column: "threadUUID", .text)
            }
            try db.execute(sql: """
                UPDATE message SET
                    replyUUID = json_extract(body, '$.replyUuid'),
                    threadUUID = json_extract(body, '$.threadUuid')
                WHERE (body LIKE '%replyUuid%' OR body LIKE '%threadUuid%') AND json_valid(body);
                CREATE INDEX message_reply ON message (chat, replyUUID) WHERE replyUUID IS NOT NULL;
                CREATE INDEX message_thread ON message (chat, threadUUID, timestamp) WHERE threadUUID IS NOT NULL;
                """)
        }
        migrator.registerMigration("v9") { db in
            // Attachments: what the message's JSON declares, and for ours,
            // whether the memes server has the file yet.
            try db.alter(table: "message") { t in
                t.add(column: "mediaType", .text)
                t.add(column: "fileName", .text)
                t.add(column: "fileSize", .integer)
                t.add(column: "upload", .text)
            }
            // Only our own attachments have an upload, so this stays tiny.
            try db.execute(sql: "CREATE INDEX message_upload ON message (upload) WHERE upload IS NOT NULL")
        }
        migrator.registerMigration("v10") { db in
            // Messages deleted for everyone keep their row, without content.
            try db.alter(table: "message") { t in
                t.add(column: "deleted", .boolean).notNull().defaults(to: false)
            }
        }
        migrator.registerMigration("v11") { db in
            // Payments and boosts: the msat each stands for. Rows stored
            // before take what reached this account, else what was declared.
            try db.alter(table: "message") { t in
                t.add(column: "amountMsat", .integer)
            }
            // 29 is MessageType.boost; 5, 29 is MessageType.payments.
            try db.execute(sql: """
                UPDATE message SET amountMsat = COALESCE(msat, CASE
                    WHEN json_valid(body) AND json_type(body, '$.amount') = 'integer'
                        AND (fromMe = 1 OR (type = 29 AND chat IN (SELECT pubkey FROM tribe)))
                    THEN json_extract(body, '$.amount') END)
                WHERE type IN (5, 29);
                CREATE INDEX message_payment ON message (timestamp)
                    WHERE type IN (5, 29);
                CREATE INDEX message_pending ON message (id)
                    WHERE fromMe = 1 AND status = 'PENDING' AND tag IS NOT NULL;
                """)
        }
        migrator.registerMigration("v12") { db in
            // A read marker moved here and not yet sent (`ReadPending`).
            try db.alter(table: "chatState") { t in
                t.add(column: "readPending", .integer).notNull().defaults(to: 0)
            }
        }
        migrator.registerMigration("v13") { db in
            // The server's payment history, as `fetch_payments` pages it in.
            try db.create(table: "payment") { t in
                t.column("rhash", .text).notNull()
                t.column("ts", .integer).notNull()
                t.column("amountMsat", .integer).notNull()
                t.column("incoming", .boolean).notNull()
                t.column("msgIndex", .integer)
                t.column("remote", .boolean).notNull().defaults(to: false)
                t.column("error", .text)
                t.primaryKey(["rhash", "incoming", "ts"])
            }
            try db.create(index: "payment_ts", on: "payment", columns: ["ts"])
            // Invoices this account made (to receive, or to request in a
            // chat) and paid; an outgoing one is tracked by its send's tag.
            try db.create(table: "invoice") { t in
                t.column("paymentHash", .text).notNull()
                t.column("incoming", .boolean).notNull()
                t.column("bolt11", .text).notNull()
                t.column("amountMsat", .integer).notNull()
                t.column("memo", .text).notNull().defaults(to: "")
                t.column("payee", .text).notNull()
                t.column("createdAt", .integer).notNull()
                t.column("expiresAt", .integer)
                t.column("status", .text).notNull()
                t.column("paidAt", .integer)
                t.column("paidMsat", .integer)
                t.column("tag", .text)
                t.column("chat", .text)
                t.column("error", .text)
                t.primaryKey(["paymentHash", "incoming"])
            }
            // The 1-sat ping that goes with a payment sent the asynchronous
            // way (`asyncpay`), by its payment hash: part of that payment's
            // cost, not a payment of its own.
            try db.create(table: "paymentPing") { t in
                t.primaryKey("rhash", .text)
                t.column("forHash", .text).notNull()
            }
            // 5, 29, 7, 9, 3 is MessageType.moneySends + [invoicePayment];
            // 7, 8, 9 is purchase, purchaseAccept, purchaseDeny.
            try db.execute(sql: """
                CREATE INDEX invoice_tag ON invoice (tag) WHERE tag IS NOT NULL;
                CREATE INDEX payment_msgIndex ON payment (msgIndex) WHERE msgIndex IS NOT NULL;
                CREATE INDEX message_money ON message (timestamp)
                    WHERE type IN (5, 29, 7, 9, 3);
                CREATE INDEX message_purchase ON message (chat)
                    WHERE type IN (7, 8, 9);
                CREATE INDEX message_paymentHash ON message (paymentHash) WHERE paymentHash IS NOT NULL;
                """)
        }
        migrator.registerMigration("v14") { db in
            // Time zones: the `tz` a message's sender put in its `metadata`,
            // as sent (readers parse it), worked out from the body, so stored
            // history has it and a delete (which empties the body) clears it.
            // `metadata` is whatever the sender wrote, so the guards run in
            // order and a malformed value gives NULL rather than an error.
            try db.execute(sql: """
                ALTER TABLE message ADD COLUMN senderTZ TEXT GENERATED ALWAYS AS (CASE
                    WHEN body IS NULL OR body NOT LIKE '%metadata%' OR NOT json_valid(body) THEN NULL
                    WHEN json_type(body, '$.metadata') IS NOT 'text' THEN NULL
                    WHEN NOT json_valid(json_extract(body, '$.metadata')) THEN NULL
                    WHEN json_type(json_extract(body, '$.metadata'), '$.tz') IS NOT 'text' THEN NULL
                    WHEN length(json_extract(json_extract(body, '$.metadata'), '$.tz')) BETWEEN 1 AND 64
                    THEN json_extract(json_extract(body, '$.metadata'), '$.tz') END) VIRTUAL;
                CREATE INDEX message_senderTZ ON message (chat, timestamp) WHERE senderTZ IS NOT NULL AND fromMe = 0;
                """)
            // Whether this account shares its own in each chat, in the shape
            // of the official apps' preferences item `timezone`.
            try db.create(table: "chatTimeZone") { t in
                t.primaryKey("chat", .text)
                t.column("enabled", .boolean).notNull().defaults(to: false)
                t.column("identifier", .text)
                t.column("updatedAt", .integer).notNull()
            }
        }
        migrator.registerMigration("v15") { db in
            // A tribe's web app and second brain (`app_url`, `second_brain_url`).
            try db.alter(table: "tribe") { t in
                t.add(column: "appURL", .text)
                t.add(column: "secondBrainURL", .text)
            }
        }
        migrator.registerMigration("v16") { db in
            // Invites made here with sats: the core keeps no record of them
            // and the server only the code. `tag` is the funding payment's,
            // which the server confirms; status as `InviteRecord.Status`.
            try db.create(table: "invite") { t in
                t.primaryKey("code", .text)
                t.column("link", .text).notNull()
                t.column("amountMsat", .integer).notNull()
                t.column("nickname", .text)
                t.column("message", .text)
                t.column("tag", .text)
                t.column("status", .text).notNull()
                t.column("createdAt", .integer).notNull()
                t.column("usedBy", .text)
            }
            try db.execute(sql: "CREATE INDEX invite_tag ON invite (tag) WHERE tag IS NOT NULL")
            // Someone who added this account, until their chat is opened here.
            try db.alter(table: "contact") { t in
                t.add(column: "isNew", .boolean).notNull().defaults(to: false)
            }
        }
        migrator.registerMigration("v17") { db in
            // A text or call with no words (`Message.hasNoWords`), which the
            // list hides, so counts and previews leave it out too. Set when
            // stored; `Storage.markNoWords` fills it in for rows stored before.
            // `message_unread` takes the column, so unread counts read it
            // from the index rather than from each row.
            try db.execute(sql: """
                ALTER TABLE message ADD COLUMN noWords BOOLEAN NOT NULL DEFAULT 0;
                DROP INDEX message_unread;
                CREATE INDEX message_unread ON message (chat, fromMe, type, serverIndex, noWords);
                """)
        }
        migrator.registerMigration("v18") { db in
            // A tribe is private only as the account's own tribes host says
            // (`Tribe.update(from:trustingPrivacy:)`; audit C, finding 4): a
            // joined tribe whose flag came from any other host is public
            // from now on, so the time zone stops before the next refresh.
            // 'tribeHost' is `Setting.tribeHost`. Owned tribes are untouched.
            try db.execute(sql: """
                UPDATE tribe SET isPrivate = 0
                WHERE isPrivate = 1 AND isOwner = 0 AND (host IS NULL
                    OR lower(host) IS NOT (SELECT lower(value) FROM setting WHERE key = 'tribeHost'))
                """)
        }
        migrator.registerMigration("v19") { db in
            // Search (`Storage+Search.swift`): the text of messages with a
            // text of their own, 0, 6 being MessageType.content (text, and
            // an attachment's caption). Indexed by runs of three characters
            // (`trigram`), so any part of a word matches, case-insensitive,
            // and from SQLite 3.45 accent-insensitive too. From 3.44 the
            // index deletes for good (`secure-delete`): a message deleted
            // for everyone leaves nothing of its text in the index's pages.
            // Both follow the library this runs on, not a constant.
            // The text stays in `message` (external content); the triggers
            // keep the index in step on every insert, update and delete,
            // indexing the same rows the back-fill does, so a delete always
            // names the text that was indexed. An upsert that leaves the
            // text as it was (most do) leaves the index alone.
            let version = try sqliteVersion(db)
            let tokenizer = version >= 3_045_000 ? "trigram remove_diacritics 1" : "trigram"
            try db.execute(sql: """
                CREATE VIRTUAL TABLE messageText USING fts5(
                    content, content = 'message', content_rowid = 'id', tokenize = '\(tokenizer)');
                """)
            if version >= 3_044_000 {
                try db.execute(sql: "INSERT INTO messageText (messageText, rank) VALUES ('secure-delete', 1)")
            }
            try db.execute(sql: """
                INSERT INTO messageText (rowid, content)
                    SELECT id, content FROM message WHERE type IN (0, 6) AND content IS NOT NULL;
                CREATE TRIGGER messageText_insert AFTER INSERT ON message
                WHEN new.type IN (0, 6) AND new.content IS NOT NULL BEGIN
                    INSERT INTO messageText (rowid, content) VALUES (new.id, new.content);
                END;
                CREATE TRIGGER messageText_delete AFTER DELETE ON message
                WHEN old.type IN (0, 6) AND old.content IS NOT NULL BEGIN
                    INSERT INTO messageText (messageText, rowid, content) VALUES ('delete', old.id, old.content);
                END;
                CREATE TRIGGER messageText_update AFTER UPDATE OF type, content ON message
                WHEN old.type IS NOT new.type OR old.content IS NOT new.content BEGIN
                    INSERT INTO messageText (messageText, rowid, content)
                        SELECT 'delete', old.id, old.content WHERE old.type IN (0, 6) AND old.content IS NOT NULL;
                    INSERT INTO messageText (rowid, content)
                        SELECT new.id, new.content WHERE new.type IN (0, 6) AND new.content IS NOT NULL;
                END;
                """)
        }
        migrator.registerMigration("v20") { db in
            // How this account appears in a tribe (`Tribe.myAlias`,
            // `myPhotoURL`): set here only, as the official apps keep them.
            try db.alter(table: "tribe") { t in
                t.add(column: "myAlias", .text)
                t.add(column: "myPhotoURL", .text)
            }
        }
        migrator.registerMigration("v21") { db in
            // Whether someone else's payment or boost really brought its sats
            // (`Message.arrived`, payments review F2): 1 once the server's
            // history has its incoming row, 0 once a history fetched after
            // it came has none. Rows from before are left unknown.
            try db.alter(table: "message") { t in
                t.add(column: "arrived", .boolean)
            }
            // A history row names its message by index (`Storage.reconcile`).
            try db.execute(sql: "CREATE INDEX message_serverIndex ON message (serverIndex)")
        }
        migrator.registerMigration("v22") { db in
            // A send of ours sent again: when it was first sent (a resend
            // moves `timestamp` to now) and when a reconnect sent it again by
            // itself, which it does once (`Message.isAutoResendable`).
            try db.alter(table: "message") { t in
                t.add(column: "firstSentAt", .integer)
                t.add(column: "autoResentAt", .integer)
            }
        }
        migrator.registerMigration("v23") { db in
            // v21's index repeats v1's `message_on_serverIndex`: every insert
            // kept both.
            try db.execute(sql: "DROP INDEX message_serverIndex")
            // A conversation's preview (`conversationsSQL`), its newest message
            // that has one, without stepping over the joins, boosts and deletes
            // after it. The terms are the query's own, as SQLite needs to use it:
            // 0, 6 is MessageType.content; 5 directPayment, 32 call. The rowid
            // every entry carries orders ties by id.
            try db.execute(sql: """
                CREATE INDEX message_preview ON message (chat, timestamp)
                WHERE noWords = 0 AND (type IN (0, 6) OR (type IN (5, 32) AND deleted = 0))
                """)
        }
        // v24 runs after any v22 and v23 or none: development builds of this
        // work registered it as "v22" or "v23", so on their databases the
        // real v22 or #158's v23 never ran. It puts their effects back (the
        // same literals as v22 and v23, which stay their source).
        migrator.registerMigration("v24") { db in
            // Every user setting in one table, each row the preferences
            // file's item for its key and identifier (`Preferences.swift`,
            // `docs/phases/11-preferences-sync.md`). Settings from before
            // sync get date 0, so the file wins wherever it has the key.
            // The per-chat time zone rows keep their dates. Keys: 'tip_amount'
            // is `Preference.boostAmountMsat` (in sats), 'timezone'
            // `.timeZoneSharing`, 'peel.payment_confirmation_msat',
            // 'peel.time_zone', 'device.pin_timeout_hours' and
            // 'device.notification_text' the others; the old ones are
            // `Setting` cases. A boost amount is whole sats in the file (no
            // input of Peel's makes a part sat): a part sat is dropped, and
            // one under a sat becomes one sat. It
            // was confirmed when it was set here ('device.boost_confirmed_msat',
            // `Preference.boostConfirmedMsat`), and 'device.preferences_since'
            // (`.preferencesSince`) records when this ran.
            //
            // Development builds of this work registered it as "v22" or
            // "v23", so a database may already hold `preference` (and no
            // `chatTimeZone`), may lack the real v22's columns, or may have
            // skipped #158's v23 indexes. Each step here tolerates that, and
            // what those names skipped is put back (the same literals).
            let columns = Set(try db.columns(in: "message").map(\.name))
            if !columns.contains("firstSentAt") || !columns.contains("autoResentAt") {
                try db.alter(table: "message") { t in
                    if !columns.contains("firstSentAt") { t.add(column: "firstSentAt", .integer) }
                    if !columns.contains("autoResentAt") { t.add(column: "autoResentAt", .integer) }
                }
            }
            try db.execute(sql: """
                DROP INDEX IF EXISTS message_serverIndex;
                CREATE INDEX IF NOT EXISTS message_preview ON message (chat, timestamp)
                WHERE noWords = 0 AND (type IN (0, 6) OR (type IN (5, 32) AND deleted = 0));
                CREATE TABLE IF NOT EXISTS preference (
                    key TEXT NOT NULL,
                    identifier TEXT NOT NULL,
                    value TEXT NOT NULL,
                    updatedAt REAL NOT NULL DEFAULT 0,
                    PRIMARY KEY (key, identifier)
                );
                INSERT OR IGNORE INTO preference (key, identifier, value)
                    SELECT 'tip_amount', '0', json_quote(CAST(max(1, CAST(value AS INTEGER) / 1000) AS TEXT))
                    FROM setting WHERE key = 'boostAmountMsat' AND CAST(value AS INTEGER) > 0;
                INSERT OR IGNORE INTO preference (key, identifier, value)
                    SELECT 'device.boost_confirmed_msat', '0',
                        json_quote(CAST(max(1, CAST(value AS INTEGER) / 1000) * 1000 AS TEXT))
                    FROM setting WHERE key = 'boostAmountMsat' AND CAST(value AS INTEGER) > 0;
                INSERT OR IGNORE INTO preference (key, identifier, value)
                    VALUES ('device.preferences_since', '0', json_quote(CAST(CAST(strftime('%s', 'now') AS INTEGER) AS TEXT)));
                INSERT OR IGNORE INTO preference (key, identifier, value)
                    SELECT 'peel.payment_confirmation_msat', '0', json_quote(value)
                    FROM setting WHERE key = 'paymentConfirmationMsat' AND value = CAST(CAST(value AS INTEGER) AS TEXT)
                        AND CAST(value AS INTEGER) >= 0;
                INSERT OR IGNORE INTO preference (key, identifier, value)
                    SELECT 'peel.time_zone', '0', json_quote(value) FROM setting WHERE key = 'timeZone' AND value != '';
                INSERT OR IGNORE INTO preference (key, identifier, value)
                    SELECT 'device.pin_timeout_hours', '0', json_quote(value)
                    FROM setting WHERE key = 'pinTimeoutHours' AND value = CAST(CAST(value AS INTEGER) AS TEXT)
                        AND CAST(value AS INTEGER) >= 0;
                INSERT OR IGNORE INTO preference (key, identifier, value)
                    SELECT 'device.notification_text', '0', json_quote(CASE value WHEN '0' THEN 'false' ELSE 'true' END)
                    FROM setting WHERE key = 'notificationText';
                INSERT OR IGNORE INTO preference (key, identifier, value)
                    SELECT 'device.boost_confirmed_msat', '0',
                        json_quote(CAST(CAST(json_extract(value, '$') AS INTEGER) * 1000 AS TEXT))
                    FROM preference WHERE key = 'tip_amount' AND identifier = '0';
                DELETE FROM setting WHERE key IN
                    ('boostAmountMsat', 'paymentConfirmationMsat', 'timeZone', 'pinTimeoutHours', 'notificationText');
                """)
            if try db.tableExists("chatTimeZone") {
                try db.execute(sql: """
                    INSERT OR IGNORE INTO preference (key, identifier, value, updatedAt)
                        SELECT 'timezone', chat, json_object(
                            'timezone_enabled', CASE WHEN enabled THEN 'true' ELSE 'false' END,
                            'timezone_identifier', coalesce(identifier, '')), updatedAt
                        FROM chatTimeZone;
                    DROP TABLE chatTimeZone;
                    """)
            }
        }
        migrator.registerMigration("v25") { db in
            // The device channel's ledger (`Engine+DeviceRequests`,
            // docs/agent-on-strut.md, "Idempotency"): each request an agent
            // asked this device, stored before it is acked, with its answer
            // once done, so a repeat is answered from here and nothing is done
            // twice. `messages` is the uuids of the copies that asked it (a
            // JSON array: history brings stored copies back), `sent` whether
            // the answer went. `notAfter` is seconds since 1970, `receivedAt` ms.
            try db.execute(sql: """
                CREATE TABLE deviceRequest (
                    agent TEXT NOT NULL,
                    id TEXT NOT NULL,
                    kind TEXT NOT NULL,
                    args TEXT NOT NULL,
                    notAfter INTEGER NOT NULL,
                    state TEXT NOT NULL,
                    status TEXT,
                    result TEXT,
                    error TEXT,
                    messages TEXT NOT NULL,
                    sent BOOLEAN NOT NULL DEFAULT 0,
                    receivedAt INTEGER NOT NULL,
                    PRIMARY KEY (agent, id))
                """)
            try db.execute(sql: """
                CREATE INDEX deviceRequest_owed ON deviceRequest (agent, receivedAt) WHERE state != 'done' OR sent = 0
                """)
        }
        migrator.registerMigration("v26") { db in
            // A send asked by the agent (docs/agent-on-strut.md, "Idempotency"):
            // the uuid of the message it sent, written with state `sending` in
            // the transaction that stores that message, so a request cut short
            // there is never sent again and answers `unknown`.
            try db.execute(sql: "ALTER TABLE deviceRequest ADD COLUMN sentUUID TEXT")
        }
        migrator.registerMigration("v27") { db in
            // A control message in a direct message (`Message.isControl`):
            // drawn as a line or not at all, so never unread. Set when stored;
            // here for the rows stored before, read as `Message.control` reads
            // them (a cheap filter first: the key, or an escape that could
            // spell it). `message_unread` takes the column, as `noWords`.
            try db.execute(sql: """
                ALTER TABLE message ADD COLUMN isControl BOOLEAN NOT NULL DEFAULT 0;
                DROP INDEX message_unread;
                CREATE INDEX message_unread ON message (chat, fromMe, type, serverIndex, noWords, isControl);
                """)
            let rows = try Row.fetchCursor(db, sql: """
                SELECT id, body FROM message
                WHERE type = \(MessageType.text) AND deleted = 0
                    AND (instr(body, '\\"peel\\"') AND instr(body, '\\"op\\"') OR instr(body, '\\u'))
                    AND chat NOT IN (SELECT pubkey FROM tribe)
                """)
            var control: [Int64] = []
            while let row = try rows.next() {
                if ControlMessage.read(row["body"]) != nil { control.append(row["id"]) }
            }
            for id in control {
                try db.cachedStatement(sql: "UPDATE message SET isControl = 1 WHERE id = ?").execute(arguments: [id])
            }
        }
        migrator.registerMigration("v28") { db in
            // Dictation History on the Mac (`DictationRecord`): one row per
            // dictation while history is on, dropped after its keep time.
            try db.execute(sql: """
                CREATE TABLE dictation (
                    id BLOB PRIMARY KEY NOT NULL,
                    startedAt INTEGER NOT NULL,
                    duration DOUBLE NOT NULL,
                    text TEXT,
                    appID TEXT,
                    appName TEXT,
                    outcome TEXT NOT NULL,
                    note TEXT);
                CREATE INDEX dictation_startedAt ON dictation (startedAt);
                """)
        }
        migrator.registerMigration("v29") { db in
            // What dictation heard, when the vocabulary rewrote it
            // (`DictationRecord.heard`): History shows the rewrite.
            try db.execute(sql: "ALTER TABLE dictation ADD COLUMN heard TEXT")
        }
        migrator.registerMigration("v30") { db in
            // A strut proposal as Peel last read it (`KeptProposal`): its
            // record, where it is (source "" for Peel's own strut, else as
            // `ProposalSource` stores it), the device request whose card it is and
            // that card's expiry, when it was read, when its card was
            // answered here (in a tribe, which way), how and when it ended
            // for Peel, and in a tribe the post whose card it is (the
            // tribe, the post's uuid, who posted it).
            try db.execute(sql: """
                CREATE TABLE proposal (
                    source TEXT NOT NULL,
                    id TEXT NOT NULL,
                    request TEXT,
                    notAfter INTEGER,
                    record TEXT NOT NULL,
                    readAt INTEGER NOT NULL,
                    answeredAt INTEGER,
                    ending TEXT,
                    endedAt INTEGER,
                    tribe TEXT,
                    post TEXT,
                    poster TEXT,
                    answer BOOLEAN,
                    PRIMARY KEY (source, id))
                """)
        }
        migrator.registerMigration("v31") { db in
            // In a tribe, the thread the proposal's post is in when it is not
            // its own (`TribePost.thread`): the mention's, where Jamie's
            // outcome comes. NULL: the post's own, as before.
            try db.execute(sql: "ALTER TABLE proposal ADD COLUMN thread TEXT")
        }
        migrator.registerMigration("v32") { db in
            // The PIN timeout becomes the official `pin_timeout`, in the
            // file's form (hours 0 to 25, 25 = never): Peel's -1 (never)
            // becomes 25, hours above 24 stay below never. The row keeps
            // its date: 0 stays 0 (the file wins, nothing goes up), a
            // timeout chosen on this device keeps the day it was chosen.
            try db.execute(sql: """
                INSERT OR IGNORE INTO preference (key, identifier, value, updatedAt)
                    SELECT 'pin_timeout', '0',
                        json_quote(CAST(CASE WHEN hours < 0 THEN 25 WHEN hours > 24 THEN 24 ELSE hours END AS TEXT)),
                        updatedAt
                    FROM (SELECT CAST(json_extract(value, '$') AS INTEGER) AS hours, updatedAt FROM preference
                          WHERE key = 'device.pin_timeout_hours' AND identifier = '0'
                            AND json_extract(value, '$') = CAST(CAST(json_extract(value, '$') AS INTEGER) AS TEXT));
                DELETE FROM preference WHERE key = 'device.pin_timeout_hours';
                """)
        }
        migrator.registerMigration("v33") { db in
            // The app wallet (docs/app-wallet.md). An invoice we pay keeps
            // the preimage the server sent with its COMPLETE, and an invoice
            // made or paid for an app the wallet connection and the app
            // (`<peer>/<name>`) it was made for. A keysend sent for an app
            // (`KeysendRecord`) is tracked by its tag like any send of ours.
            // A connection (`WalletConnection`) is what the person granted an
            // app (or, on the iPhone, a linked server): methods, notification types,
            // budget and its renewal, expiry, what to do over budget; its
            // lists as JSON text, its times in unix seconds.
            try db.execute(sql: """
                ALTER TABLE invoice ADD COLUMN preimage TEXT;
                ALTER TABLE invoice ADD COLUMN connection TEXT;
                ALTER TABLE invoice ADD COLUMN app TEXT;
                CREATE INDEX invoice_connection ON invoice (connection) WHERE connection IS NOT NULL;
                CREATE TABLE keysend (
                    paymentHash TEXT PRIMARY KEY NOT NULL,
                    tag TEXT NOT NULL,
                    pubkey TEXT NOT NULL,
                    routeHint TEXT,
                    async BOOLEAN NOT NULL,
                    amountMsat INTEGER NOT NULL,
                    createdAt INTEGER NOT NULL,
                    status TEXT NOT NULL,
                    paidAt INTEGER,
                    preimage TEXT,
                    error TEXT,
                    connection TEXT,
                    app TEXT);
                CREATE UNIQUE INDEX keysend_tag ON keysend (tag);
                CREATE INDEX keysend_connection ON keysend (connection) WHERE connection IS NOT NULL;
                CREATE TABLE walletConnection (
                    key TEXT PRIMARY KEY NOT NULL,
                    app TEXT NOT NULL,
                    title TEXT NOT NULL,
                    place TEXT NOT NULL,
                    methods TEXT NOT NULL,
                    notificationTypes TEXT NOT NULL,
                    maxAmountMsat INTEGER,
                    renewal TEXT NOT NULL,
                    expiresAt INTEGER,
                    overBudget TEXT NOT NULL,
                    createdAt INTEGER NOT NULL);
                """)
        }
        migrator.registerMigration("v34") { db in
            // Signing a visitor in to a public app rides the wallet
            // connection (strut's plans/app-payments.md §4.4): which key the
            // person let it sign with, 'root' or 'domain'; NULL for none. A
            // connection may hold this alone, with no methods.
            try db.execute(sql: "ALTER TABLE walletConnection ADD COLUMN signIn TEXT")
        }
        migrator.registerMigration("v35") { db in
            // Any boost ends a conversation's preview (`conversationsSQL`):
            // the index holds boosts too (29). The terms are the query's
            // own, as SQLite needs to use it.
            try db.execute(sql: """
                DROP INDEX IF EXISTS message_preview;
                CREATE INDEX message_preview ON message (chat, timestamp)
                WHERE noWords = 0 AND (type IN (0, 6) OR (type IN (5, 29, 32) AND deleted = 0));
                """)
        }
        migrator.registerMigration("v36") { db in
            // What the person decided about a site asking for their
            // location (iPhone's page sheet): by the origin Peel loaded.
            // Never a position: only the decision.
            try db.execute(sql: """
                CREATE TABLE siteLocationGrant (
                    origin TEXT PRIMARY KEY NOT NULL,
                    allowed INTEGER NOT NULL,
                    precise INTEGER NOT NULL,
                    decidedAt INTEGER NOT NULL);
                """)
        }
        migrator.registerMigration("v37") { db in
            // The public apps opened here (a worker's Tasks, a stranger's
            // app): one row per app on a seller ('' for the seller's own
            // page), the address it was last opened at, so Apps can open it
            // again. Not synced; a restore starts with none.
            try db.execute(sql: """
                CREATE TABLE publicApp (
                    seller TEXT NOT NULL,
                    app TEXT NOT NULL,
                    url TEXT NOT NULL,
                    origin TEXT NOT NULL,
                    openedAt INTEGER NOT NULL,
                    PRIMARY KEY (seller, app));
                CREATE INDEX publicApp_origin ON publicApp (origin);
                """)
        }
        migrator.registerMigration("v38") { db in
            // The title the seller's own listing gives an opened public app
            // ("Tasks" for strut/worker), refreshed at each opening.
            try db.execute(sql: "ALTER TABLE publicApp ADD COLUMN title TEXT")
        }
        migrator.registerMigration("v39") { db in
            // The lucide icon the seller's listing names for an opened public
            // app ("list-checks" for strut/worker), refreshed at each opening.
            try db.execute(sql: "ALTER TABLE publicApp ADD COLUMN icon TEXT")
        }
        migrator.registerMigration("v40") { db in
            // Backfill synced preferences ('peel.public_app', `Preferences.publicAppKey`)
            // for public apps opened before sync so they upload on the next sync
            // and survive an account restore. The item is `SyncedPublicApp`'s
            // `.opened` (url, title, icon), dated when the app was last opened.
            struct Payload: Encodable {
                var url: String
                var title: String?
                var icon: String?
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let rows = try Row.fetchAll(db, sql: "SELECT seller, app, url, openedAt, title, icon FROM publicApp")
            for row in rows {
                let seller: String = row["seller"]
                let app: String = row["app"]
                let url: String = row["url"]
                let openedAt: Int64 = row["openedAt"]
                let title: String? = row["title"]
                let icon: String? = row["icon"]
                let payload = Payload(url: url, title: title, icon: icon)
                let inner = String(decoding: try encoder.encode(payload), as: UTF8.self)
                let value = String(decoding: try encoder.encode(inner), as: UTF8.self)
                let identifier = app.isEmpty ? seller : "\(seller) \(app)"
                try db.execute(
                    sql: "INSERT OR IGNORE INTO preference (key, identifier, value, updatedAt) VALUES ('peel.public_app', ?, ?, ?)",
                    arguments: [identifier, value, Double(max(openedAt, 0))]
                )
            }
        }
        migrator.registerMigration("v41") { db in
            // In a tribe, on a box: the host conversation the proposal's post
            // names (`TribePost.conversation`), which strut's record must name
            // for it to be the card (docs/box-proposals.md). NULL: none recorded.
            try db.execute(sql: "ALTER TABLE proposal ADD COLUMN conversation TEXT")
        }
        migrator.registerMigration("v42") { db in
            // What the person decided about a site asking for a capability
            // (camera, microphone, …) by the origin Peel loaded. Kept in the
            // account's database so it goes with the profile on sign-out.
            try db.execute(sql: """
                CREATE TABLE sitePermissionGrant (
                    origin TEXT NOT NULL,
                    permission TEXT NOT NULL,
                    allowed INTEGER NOT NULL,
                    decidedAt INTEGER NOT NULL,
                    PRIMARY KEY (origin, permission));
                """)
        }
        migrator.registerMigration("v43") { db in
            // Times the app was opened while the contact was new, so the
            // label also goes away by itself (`Storage.ageNewContacts`).
            try db.execute(sql: "ALTER TABLE contact ADD COLUMN newOpens INTEGER NOT NULL DEFAULT 0")
        }
        migrator.registerMigration("v44") { db in
            // When a contact was added: the placeholder time a chat with no message sorts by.
            try db.alter(table: "contact") { t in t.add(column: "addedAt", .integer) }
            try db.execute(sql: "UPDATE contact SET addedAt = (SELECT MIN(timestamp) FROM message WHERE chat = contact.pubkey)")
        }
        migrator.registerMigration("v45") { db in
            // When a tribe was created here (`createdAt`), so a new tribe with
            // no messages yet sorts at the top of the chat list; and tribe join
            // requests (19) in `message_preview`, so a request bumps the tribe
            // to the top with a preview line.
            try db.execute(sql: """
                ALTER TABLE tribe ADD COLUMN createdAt INTEGER;
                DROP INDEX IF EXISTS message_preview;
                CREATE INDEX message_preview ON message (chat, timestamp)
                WHERE noWords = 0 AND (type IN (0, 6) OR (type IN (5, 19, 29, 32) AND deleted = 0));
                """)
        }
        migrator.registerMigration("v46") { db in
            // When the person dismissed a finished box proposal card from the
            // end of the agent chat (`KeptProposal.dismissedAt`). NULL: not dismissed.
            try db.execute(sql: "ALTER TABLE proposal ADD COLUMN dismissedAt INTEGER")
        }
        migrator.registerMigration("v47") { db in
            // Contacts created during a restore before this fix had `addedAt`
            // stamped with the restore's wall-clock time instead of their
            // earliest message, putting empty restored chats above recent ones.
            // Pull `addedAt` back whenever an earlier message exists; contacts
            // with no messages at all (including genuinely new live ones) are
            // left untouched.
            try db.execute(sql: """
                UPDATE contact
                SET addedAt = (SELECT MIN(timestamp) FROM message WHERE chat = contact.pubkey)
                WHERE addedAt IS NOT NULL
                  AND (SELECT MIN(timestamp) FROM message WHERE chat = contact.pubkey) < addedAt
                """)
        }
        migrator.registerMigration("v48") { db in
            // Whether any confirmed member of the tribe may pin or unpin a
            // message (`Tribe.allowAnyonePin`), read from the tribes server
            // registry. Default false (owner-only).
            if try !db.columns(in: "tribe").contains(where: { $0.name == "allowAnyonePin" }) {
                try db.execute(sql: "ALTER TABLE tribe ADD COLUMN allowAnyonePin BOOLEAN NOT NULL DEFAULT 0")
            }
        }
        migrator.registerMigration("v49") { db in
            // Append-only Stadeum server alert log (`ServerEvent`, `ServerEventRevision`,
            // `server_inbox_cursor`): every raw event from linked servers is committed
            // here before any local filtering runs, with an immutable revision history
            // for every dedupeKey update and a per-origin monotonic sequence cursor.
            try db.execute(sql: """
                CREATE TABLE server_event (
                    origin TEXT NOT NULL,
                    id TEXT NOT NULL,
                    dedupe_key TEXT,
                    seq INTEGER NOT NULL,
                    kind TEXT NOT NULL,
                    severity TEXT NOT NULL,
                    title TEXT NOT NULL,
                    summary TEXT,
                    raw_json TEXT NOT NULL,
                    received_at INTEGER NOT NULL,
                    verdict TEXT NOT NULL DEFAULT 'pending',
                    verdict_reason TEXT,
                    delivered_via TEXT,
                    user_feedback TEXT,
                    interacted_at INTEGER,
                    graph_ref_id TEXT,
                    PRIMARY KEY (origin, id));
                CREATE INDEX server_event_origin_seq ON server_event (origin, seq);
                CREATE INDEX server_event_received_at ON server_event (received_at DESC);
                CREATE INDEX server_event_origin_dedupe ON server_event (origin, dedupe_key) WHERE dedupe_key IS NOT NULL;
                CREATE INDEX server_event_verdict_received ON server_event (verdict, received_at);

                CREATE TABLE server_event_revision (
                    revision_id INTEGER PRIMARY KEY AUTOINCREMENT,
                    origin TEXT NOT NULL,
                    event_id TEXT NOT NULL,
                    dedupe_key TEXT,
                    seq INTEGER NOT NULL,
                    raw_json TEXT NOT NULL,
                    received_at INTEGER NOT NULL,
                    UNIQUE (origin, event_id, seq));
                CREATE INDEX server_event_revision_event ON server_event_revision (origin, event_id, seq);

                CREATE TABLE server_inbox_cursor (
                    origin TEXT PRIMARY KEY NOT NULL,
                    cursor TEXT NOT NULL,
                    updated_at INTEGER NOT NULL);
                """)
        }
        migrator.registerMigration("v50") { db in
            // Graph-native inbox refactor: server alerts are now stored as
            // `StrutMessage` nodes in the user's personal Strut graph (or read
            // live from linked Stadeum servers when no personal Strut is connected),
            // and per-origin catch-up cursors live in device-local preferences
            // (`device.server_inbox_cursor`). Drop the obsolete SQLite tables.
            try db.execute(sql: """
                DROP TABLE IF EXISTS server_event_revision;
                DROP TABLE IF EXISTS server_event;
                DROP TABLE IF EXISTS server_inbox_cursor;
                """)
        }
        return migrator
    }
}
