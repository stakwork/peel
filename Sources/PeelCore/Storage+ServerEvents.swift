import Foundation
import GRDB

// Append-only SQLite log for Stadeum server alerts (`server_event`,
// `server_event_revision`, `server_inbox_cursor`, migration `v49`).
// Every raw event is committed here before any downstream filtering runs.

extension Storage {
    /// Commits one inbound `InboxEnvelope` into `server_event_revision`
    /// (immutable append-only history) and upserts the latest snapshot in
    /// `server_event` for `(origin, id)` in a single transaction.
    ///
    /// Idempotent on duplicate `(origin, id, seq)`: re-receiving the same
    /// sequence number over WebSocket and `/inbox/changes` inserts no duplicate
    /// revision and leaves the snapshot untouched (`isFresh == false`).
    public func ingestServerEvent(
        _ envelope: InboxEnvelope,
        origin: String,
        rawJSON: String,
        receivedAt: Date = Date()
    ) throws -> ServerEventIngestResult {
        try pool.write { db in
            try Self.ingestServerEvent(
                in: db,
                envelope: envelope,
                origin: InboxEnvelope.normalizeOrigin(origin),
                rawJSON: rawJSON,
                receivedAtMs: Self.ms(receivedAt)
            )
        }
    }

    /// Atomically commits a batch of catch-up events and advances
    /// `server_inbox_cursor` for `origin` in a single SQLite transaction.
    /// `backlog`: what the server already held before this device read it
    /// (no cursor yet: a new link, a new install, a restore). Those rows are
    /// kept but filed `silent` in the same transaction, so they are neither
    /// evaluated nor notified.
    public func ingestServerEventsBatch(
        _ items: [(envelope: InboxEnvelope, rawJSON: String)],
        origin: String,
        cursor: String,
        backlog: Bool = false,
        receivedAt: Date = Date()
    ) throws -> [ServerEventIngestResult] {
        let normalizedOrigin = InboxEnvelope.normalizeOrigin(origin)
        let nowMs = Self.ms(receivedAt)
        return try pool.write { db in
            var results: [ServerEventIngestResult] = []
            results.reserveCapacity(items.count)
            for item in items {
                var result = try Self.ingestServerEvent(
                    in: db,
                    envelope: item.envelope,
                    origin: normalizedOrigin,
                    rawJSON: item.rawJSON,
                    receivedAtMs: nowMs
                )
                if backlog, result.isFresh {
                    try db.execute(
                        sql: "UPDATE server_event SET verdict = 'silent', verdict_reason = ? WHERE origin = ? AND id = ?",
                        arguments: [Self.backlogReason, normalizedOrigin, result.event.id]
                    )
                    result.event.verdict = .silent
                    result.event.verdictReason = Self.backlogReason
                }
                results.append(result)
            }
            try Self.writeInboxCursor(cursor, for: normalizedOrigin, atMs: nowMs, in: db)
            return results
        }
    }

    /// `verdict_reason` of a row filed silent as backlog (`ingestServerEventsBatch`).
    public static let backlogReason = "Already on the server when this device started reading it"

    /// Commits a live WebSocket event and, when `advanceCursor` is true (after
    /// initial catch-up has completed for this connection), advances
    /// `server_inbox_cursor` if `envelope.seq` is ahead of the stored numeric cursor.
    public func ingestLiveServerEvent(
        _ envelope: InboxEnvelope,
        origin: String,
        rawJSON: String,
        advanceCursor: Bool,
        receivedAt: Date = Date()
    ) throws -> ServerEventIngestResult {
        let normalizedOrigin = InboxEnvelope.normalizeOrigin(origin)
        let nowMs = Self.ms(receivedAt)
        return try pool.write { db in
            let result = try Self.ingestServerEvent(
                in: db,
                envelope: envelope,
                origin: normalizedOrigin,
                rawJSON: rawJSON,
                receivedAtMs: nowMs
            )
            if advanceCursor {
                let existing = try String.fetchOne(
                    db,
                    sql: "SELECT cursor FROM server_inbox_cursor WHERE origin = ?",
                    arguments: [normalizedOrigin]
                )
                let existingSeq = existing.flatMap(Int64.init) ?? 0
                if envelope.seq > existingSeq {
                    try Self.writeInboxCursor(String(envelope.seq), for: normalizedOrigin, atMs: nowMs, in: db)
                }
            }
            return result
        }
    }

    // MARK: - Cursor

    /// Persistent `GET /inbox/changes` cursor for `origin`, or nil before first sync.
    public func serverInboxCursor(origin: String) throws -> String? {
        let normalizedOrigin = InboxEnvelope.normalizeOrigin(origin)
        return try pool.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT cursor FROM server_inbox_cursor WHERE origin = ?",
                arguments: [normalizedOrigin]
            )
        }
    }

    /// Persists the `GET /inbox/changes` cursor for `origin`.
    public func setServerInboxCursor(_ cursor: String, for origin: String, at: Date = Date()) throws {
        let normalizedOrigin = InboxEnvelope.normalizeOrigin(origin)
        let atMs = Self.ms(at)
        try pool.write { db in
            try Self.writeInboxCursor(cursor, for: normalizedOrigin, atMs: atMs, in: db)
        }
    }

    // MARK: - Reads

    public func serverEvent(origin: String, id: String) throws -> ServerEvent? {
        let normalizedOrigin = InboxEnvelope.normalizeOrigin(origin)
        return try pool.read { db in
            try Row.fetchOne(
                db,
                sql: "SELECT * FROM server_event WHERE origin = ? AND id = ?",
                arguments: [normalizedOrigin, id]
            ).map(Self.serverEvent(from:))
        }
    }

    public func serverEvent(origin: String, dedupeKey: String) throws -> ServerEvent? {
        let normalizedOrigin = InboxEnvelope.normalizeOrigin(origin)
        return try pool.read { db in
            try Row.fetchOne(
                db,
                sql: "SELECT * FROM server_event WHERE origin = ? AND dedupe_key = ? ORDER BY seq DESC LIMIT 1",
                arguments: [normalizedOrigin, dedupeKey]
            ).map(Self.serverEvent(from:))
        }
    }

    /// Lists stored server events newest first (`received_at DESC, seq DESC`),
    /// optionally filtered by `origin` and/or `verdict`.
    public func serverEvents(
        origin: String? = nil,
        verdict: ServerEventVerdict? = nil,
        limit: Int = 100,
        beforeReceivedAt: Date? = nil
    ) throws -> [ServerEvent] {
        var clauses: [String] = []
        var arguments: StatementArguments = []
        if let origin {
            clauses.append("origin = ?")
            arguments += [InboxEnvelope.normalizeOrigin(origin)]
        }
        if let verdict {
            clauses.append("verdict = ?")
            arguments += [verdict.rawValue]
        }
        if let beforeReceivedAt {
            clauses.append("received_at < ?")
            arguments += [Self.ms(beforeReceivedAt)]
        }
        let whereSQL = clauses.isEmpty ? "" : " WHERE " + clauses.joined(separator: " AND ")
        arguments += [max(1, limit)]
        return try pool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT * FROM server_event\(whereSQL) ORDER BY received_at DESC, seq DESC LIMIT ?",
                arguments: arguments
            )
            return rows.map(Self.serverEvent(from:))
        }
    }

    /// Returns the immutable revision history for `(origin, eventID)` ordered
    /// oldest to newest (`seq ASC, revision_id ASC`).
    public func serverEventRevisions(origin: String, eventID: String) throws -> [ServerEventRevision] {
        let normalizedOrigin = InboxEnvelope.normalizeOrigin(origin)
        return try pool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT revision_id, origin, event_id, dedupe_key, seq, raw_json, received_at
                    FROM server_event_revision
                    WHERE origin = ? AND event_id = ?
                    ORDER BY seq ASC, revision_id ASC
                    """,
                arguments: [normalizedOrigin, eventID]
            )
            return rows.map { row in
                ServerEventRevision(
                    revisionID: row["revision_id"],
                    origin: row["origin"],
                    eventID: row["event_id"],
                    dedupeKey: row["dedupe_key"],
                    seq: row["seq"],
                    rawJSON: row["raw_json"],
                    receivedAt: Self.date(ms: row["received_at"])
                )
            }
        }
    }

    // MARK: - Filtering & Interactions

    /// Returns event counts for one server origin since `since` (typically start of today):
    /// `allowedToday` counts rows received at or after `since` with verdict `alert` or `urgent`;
    /// `totalSaved` counts all rows stored for that origin; `silentSaved` counts rows with verdict `silent`.
    public func serverEventSummary(origin: String, since: Date) throws -> ServerEventCounts {
        let normalizedOrigin = InboxEnvelope.normalizeOrigin(origin)
        let sinceMs = Self.ms(since)
        return try pool.read { db in
            let row = try Row.fetchOne(
                db,
                sql: """
                    SELECT
                        COUNT(*) AS total_saved,
                        SUM(CASE WHEN received_at >= ? AND verdict IN ('alert', 'urgent') THEN 1 ELSE 0 END) AS allowed_today,
                        SUM(CASE WHEN verdict = 'silent' THEN 1 ELSE 0 END) AS silent_saved
                    FROM server_event
                    WHERE origin = ?
                    """,
                arguments: [sinceMs, normalizedOrigin]
            )
            return ServerEventCounts(
                allowedToday: row?["allowed_today"] ?? 0,
                totalSaved: row?["total_saved"] ?? 0,
                silentSaved: row?["silent_saved"] ?? 0
            )
        }
    }

    /// Returns event counts grouped by normalized origin across all linked servers.
    public func serverEventSummaries(since: Date) throws -> [String: ServerEventCounts] {
        let sinceMs = Self.ms(since)
        return try pool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT
                        origin,
                        COUNT(*) AS total_saved,
                        SUM(CASE WHEN received_at >= ? AND verdict IN ('alert', 'urgent') THEN 1 ELSE 0 END) AS allowed_today,
                        SUM(CASE WHEN verdict = 'silent' THEN 1 ELSE 0 END) AS silent_saved
                    FROM server_event
                    GROUP BY origin
                    """,
                arguments: [sinceMs]
            )
            var result: [String: ServerEventCounts] = [:]
            for row in rows {
                let origin: String = row["origin"]
                result[origin] = ServerEventCounts(
                    allowedToday: row["allowed_today"] ?? 0,
                    totalSaved: row["total_saved"] ?? 0,
                    silentSaved: row["silent_saved"] ?? 0
                )
            }
            return result
        }
    }

    /// Updates the filter verdict (and optional reason / delivery channel) on a
    /// logged `server_event` row without touching its raw payload or revision log.
    public func updateServerEventVerdict(
        origin: String,
        id: String,
        verdict: ServerEventVerdict,
        reason: String? = nil,
        deliveredVia: String? = nil
    ) throws {
        let normalizedOrigin = InboxEnvelope.normalizeOrigin(origin)
        try pool.write { db in
            if let deliveredVia {
                try db.execute(
                    sql: """
                        UPDATE server_event
                        SET verdict = ?, verdict_reason = ?, delivered_via = ?
                        WHERE origin = ? AND id = ?
                        """,
                    arguments: [verdict.rawValue, reason, deliveredVia, normalizedOrigin, id]
                )
            } else {
                try db.execute(
                    sql: """
                        UPDATE server_event
                        SET verdict = ?, verdict_reason = ?
                        WHERE origin = ? AND id = ?
                        """,
                    arguments: [verdict.rawValue, reason, normalizedOrigin, id]
                )
            }
        }
    }

    /// Records the resolved delivery channel (`silent | badge | banner | sound |
    /// lockscreen | urgent | voice`) on a logged `server_event` row.
    public func setServerEventDeliveredVia(
        origin: String,
        id: String,
        deliveredVia: String
    ) throws {
        let normalizedOrigin = InboxEnvelope.normalizeOrigin(origin)
        try pool.write { db in
            try db.execute(
                sql: """
                    UPDATE server_event
                    SET delivered_via = ?
                    WHERE origin = ? AND id = ?
                    """,
                arguments: [deliveredVia, normalizedOrigin, id]
            )
        }
    }

    /// Records that the user interacted with `(origin, id)` (opened, replied,
    /// approved, rejected, snoozed, marked wanted/noisy, or asked Peel).
    /// Returns the updated `ServerEvent`, or nil if `(origin, id)` does not exist.
    @discardableResult
    public func recordServerEventInteraction(
        origin: String,
        id: String,
        interaction: ServerEventInteraction,
        at: Date = Date()
    ) throws -> ServerEvent? {
        let normalizedOrigin = InboxEnvelope.normalizeOrigin(origin)
        let atMs = Self.ms(at)
        return try pool.write { db in
            if let feedback = interaction.feedback {
                try db.execute(
                    sql: """
                        UPDATE server_event
                        SET interacted_at = ?, user_feedback = ?
                        WHERE origin = ? AND id = ?
                        """,
                    arguments: [atMs, feedback.rawValue, normalizedOrigin, id]
                )
            } else {
                try db.execute(
                    sql: """
                        UPDATE server_event
                        SET interacted_at = ?
                        WHERE origin = ? AND id = ?
                        """,
                    arguments: [atMs, normalizedOrigin, id]
                )
            }
            return try Row.fetchOne(
                db,
                sql: "SELECT * FROM server_event WHERE origin = ? AND id = ?",
                arguments: [normalizedOrigin, id]
            ).map(Self.serverEvent(from:))
        }
    }

    /// Saves the graph DB node `ref_id` back onto `server_event` once promoted
    /// so subsequent interactions update the same node rather than duplicating it.
    public func setServerEventGraphRef(origin: String, id: String, graphRefID: String) throws {
        let normalizedOrigin = InboxEnvelope.normalizeOrigin(origin)
        try pool.write { db in
            try db.execute(
                sql: "UPDATE server_event SET graph_ref_id = ? WHERE origin = ? AND id = ?",
                arguments: [graphRefID, normalizedOrigin, id]
            )
        }
    }

    /// Returns interacted events that have not yet been promoted to the graph DB
    /// (`interacted_at IS NOT NULL AND graph_ref_id IS NULL`), oldest first.
    public func unpromotedInteractedServerEvents(limit: Int = 50) throws -> [ServerEvent] {
        try pool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT * FROM server_event
                    WHERE interacted_at IS NOT NULL AND graph_ref_id IS NULL
                    ORDER BY interacted_at ASC
                    LIMIT ?
                    """,
                arguments: [max(1, limit)]
            )
            return rows.map(Self.serverEvent(from:))
        }
    }

    // MARK: - 30-day Silent Retention (`q1 = 30`)

    /// Silently filtered, un-interacted events older than `olderThanDays`
    /// eligible for optional archiving. Never includes interacted or graph-promoted rows.
    public func archivableSilentServerEvents(
        olderThanDays: Int = ServerEventRetention.defaultSilentRetentionDays,
        now: Date = Date()
    ) throws -> [ServerEvent] {
        guard let cutoff = ServerEventRetention.cutoffDate(days: olderThanDays, now: now) else { return [] }
        let cutoffMs = Self.ms(cutoff)
        return try pool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT * FROM server_event
                    WHERE verdict = 'silent'
                      AND interacted_at IS NULL
                      AND graph_ref_id IS NULL
                      AND received_at < ?
                    ORDER BY received_at ASC
                    """,
                arguments: [cutoffMs]
            )
            return rows.map(Self.serverEvent(from:))
        }
    }

    /// Explicitly archives (prunes) silently filtered, un-interacted raw events
    /// older than `olderThanDays` (default 30 days) along with their revisions.
    /// Never removes interacted or graph-promoted events. Returns count removed.
    @discardableResult
    public func archiveSilentServerEvents(
        olderThanDays: Int = ServerEventRetention.defaultSilentRetentionDays,
        now: Date = Date()
    ) throws -> Int {
        guard let cutoff = ServerEventRetention.cutoffDate(days: olderThanDays, now: now) else { return 0 }
        let cutoffMs = Self.ms(cutoff)
        return try pool.write { db in
            let doomed = try Row.fetchAll(
                db,
                sql: """
                    SELECT origin, id FROM server_event
                    WHERE verdict = 'silent'
                      AND interacted_at IS NULL
                      AND graph_ref_id IS NULL
                      AND received_at < ?
                    """,
                arguments: [cutoffMs]
            )
            for row in doomed {
                let origin: String = row["origin"]
                let id: String = row["id"]
                try db.execute(
                    sql: "DELETE FROM server_event_revision WHERE origin = ? AND event_id = ?",
                    arguments: [origin, id]
                )
                try db.execute(
                    sql: "DELETE FROM server_event WHERE origin = ? AND id = ?",
                    arguments: [origin, id]
                )
            }
            return doomed.count
        }
    }

    // MARK: - Private helpers

    private static func ingestServerEvent(
        in db: Database,
        envelope: InboxEnvelope,
        origin: String,
        rawJSON: String,
        receivedAtMs: Int64
    ) throws -> ServerEventIngestResult {
        try db.execute(
            sql: """
                INSERT OR IGNORE INTO server_event_revision
                    (origin, event_id, dedupe_key, seq, raw_json, received_at)
                VALUES (?, ?, ?, ?, ?, ?)
                """,
            arguments: [origin, envelope.id, envelope.dedupeKey, envelope.seq, rawJSON, receivedAtMs]
        )
        let revisionInserted = db.changesCount > 0

        let existingRow = try Row.fetchOne(
            db,
            sql: "SELECT * FROM server_event WHERE origin = ? AND id = ?",
            arguments: [origin, envelope.id]
        )

        let created: Bool
        let updated: Bool
        if let existingRow {
            let existingSeq: Int64 = existingRow["seq"]
            if envelope.seq > existingSeq {
                try db.execute(
                    sql: """
                        UPDATE server_event
                        SET dedupe_key = ?,
                            seq = ?,
                            kind = ?,
                            severity = ?,
                            title = ?,
                            summary = ?,
                            raw_json = ?,
                            received_at = ?,
                            verdict = 'pending',
                            verdict_reason = NULL
                        WHERE origin = ? AND id = ?
                        """,
                    arguments: [
                        envelope.dedupeKey,
                        envelope.seq,
                        envelope.kind,
                        envelope.severity,
                        envelope.title,
                        envelope.summary,
                        rawJSON,
                        receivedAtMs,
                        origin,
                        envelope.id,
                    ]
                )
                created = false
                updated = true
            } else {
                created = false
                updated = false
            }
        } else {
            try db.execute(
                sql: """
                    INSERT INTO server_event (
                        origin, id, dedupe_key, seq, kind, severity, title, summary,
                        raw_json, received_at, verdict
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'pending')
                    """,
                arguments: [
                    origin,
                    envelope.id,
                    envelope.dedupeKey,
                    envelope.seq,
                    envelope.kind,
                    envelope.severity,
                    envelope.title,
                    envelope.summary,
                    rawJSON,
                    receivedAtMs,
                ]
            )
            created = true
            updated = false
        }

        let currentRow = try Row.fetchOne(
            db,
            sql: "SELECT * FROM server_event WHERE origin = ? AND id = ?",
            arguments: [origin, envelope.id]
        )!
        return ServerEventIngestResult(
            event: serverEvent(from: currentRow),
            created: created,
            updated: updated,
            revisionInserted: revisionInserted
        )
    }

    private static func writeInboxCursor(_ cursor: String, for origin: String, atMs: Int64, in db: Database) throws {
        try db.execute(
            sql: """
                INSERT INTO server_inbox_cursor (origin, cursor, updated_at)
                VALUES (?, ?, ?)
                ON CONFLICT(origin) DO UPDATE SET cursor = excluded.cursor, updated_at = excluded.updated_at
                """,
            arguments: [origin, cursor, atMs]
        )
    }

    private static func serverEvent(from row: Row) -> ServerEvent {
        let verdictRaw: String = row["verdict"]
        let feedbackRaw: String? = row["user_feedback"]
        let interactedMs: Int64? = row["interacted_at"]
        return ServerEvent(
            origin: row["origin"],
            id: row["id"],
            dedupeKey: row["dedupe_key"],
            seq: row["seq"],
            kind: row["kind"],
            severity: row["severity"],
            title: row["title"],
            summary: row["summary"],
            rawJSON: row["raw_json"],
            receivedAt: date(ms: row["received_at"]),
            verdict: ServerEventVerdict(rawValue: verdictRaw) ?? .pending,
            verdictReason: row["verdict_reason"],
            deliveredVia: row["delivered_via"],
            userFeedback: feedbackRaw.flatMap(ServerEventFeedback.init(rawValue:)),
            interactedAt: interactedMs.map(date(ms:)),
            graphRefID: row["graph_ref_id"]
        )
    }

    private static func ms(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    private static func date(ms: Int64) -> Date {
        Date(timeIntervalSince1970: Double(ms) / 1000)
    }
}
