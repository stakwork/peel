import Foundation
import Synchronization

// Graph-native `ServerEventStore` abstraction and implementations:
// - `StrutServerEventStore`: writes, reads, and updates `StrutMessage` nodes in
//   the user's personal Strut (`BundledStrut` on Mac; Peel Home on iOS when linked).
// - `LiveServerEventStore`: zero-SQLite in-memory fallback reading live from each
//   linked Stadeum server's graph-native `GET /inbox` when no personal Strut is
//   connected (`d1 = a`).
// - `ServerInboxCursorStore`: lightweight per-origin catch-up cursor store backed
//   by device-local preferences (`device.server_inbox_cursor`) instead of SQLite
//   alert tables.

// MARK: - Cursor Store

/// Per-origin `GET /inbox/changes` catch-up cursor store (device-local).
public protocol ServerInboxCursorStore: Sendable {
    func serverInboxCursor(origin: String) throws -> String?
    func setServerInboxCursor(_ cursor: String, for origin: String, at: Date) throws
}

extension ServerInboxCursorStore {
    public func setServerInboxCursor(_ cursor: String, for origin: String) throws {
        try setServerInboxCursor(cursor, for: origin, at: Date())
    }
}

/// Thread-safe in-memory cursor store for tests or ephemeral sessions.
public final class InMemoryServerInboxCursorStore: ServerInboxCursorStore, Sendable {
    private let cursors = Mutex<[String: String]>([:])

    public init() {}

    public func serverInboxCursor(origin: String) throws -> String? {
        let normalized = InboxEnvelope.normalizeOrigin(origin)
        return cursors.withLock { $0[normalized] }
    }

    public func setServerInboxCursor(_ cursor: String, for origin: String, at _: Date) throws {
        let normalized = InboxEnvelope.normalizeOrigin(origin)
        cursors.withLock { $0[normalized] = cursor }
    }
}

extension Storage: ServerInboxCursorStore {
    /// Device-local `GET /inbox/changes` cursor for `origin` (`device.server_inbox_cursor`).
    public func serverInboxCursor(origin: String) throws -> String? {
        try preference(.serverInboxCursor, for: InboxEnvelope.normalizeOrigin(origin))
    }

    /// Persists the device-local `GET /inbox/changes` cursor for `origin`.
    public func setServerInboxCursor(_ cursor: String, for origin: String, at: Date = Date()) throws {
        _ = try setPreference(.serverInboxCursor, cursor, for: InboxEnvelope.normalizeOrigin(origin), at: at)
    }
}

// MARK: - ServerEventStore Protocol

/// Persistent or live-fallback store for ingested Stadeum server alerts.
public protocol ServerEventStore: Sendable {
    func ingest(
        _ envelope: InboxEnvelope,
        origin: String,
        rawJSON: String,
        receivedAt: Date
    ) async throws -> ServerEventIngestResult

    func event(origin: String, id: String) async throws -> ServerEvent?

    func events(
        origin: String?,
        verdict: ServerEventVerdict?,
        includeArchived: Bool,
        limit: Int
    ) async throws -> [ServerEvent]

    func summary(origin: String, since: Date) async throws -> ServerEventCounts

    func summaries(since: Date) async throws -> [String: ServerEventCounts]

    func updateVerdict(
        origin: String,
        id: String,
        verdict: ServerEventVerdict,
        reason: String?,
        deliveredVia: String?
    ) async throws

    func setDeliveredVia(origin: String, id: String, deliveredVia: String) async throws

    @discardableResult
    func recordInteraction(
        origin: String,
        id: String,
        interaction: ServerEventInteraction,
        at: Date
    ) async throws -> ServerEvent?

    func archivableSilentEvents(olderThanDays: Int, now: Date) async throws -> [ServerEvent]

    @discardableResult
    func archiveSilentEvents(olderThanDays: Int, now: Date) async throws -> Int
}

// MARK: - Strut Personal Graph Client Seam

/// Minimal HTTP seam over a personal Strut server's `deliver` step, `GET /inbox?full=1`,
/// and `PATCH /inbox/:id` endpoints so `StrutServerEventStore` can be unit-tested cleanly.
public protocol StrutServerEventClient: Sendable {
    func deliver(_ input: [String: JSONValue]) async throws -> JSONValue
    func listMessages(origin: String?, status: String?, limit: Int, beforeSeq: Int64?) async throws -> [JSONValue]
    func patchMessage(id: String, patch: [String: JSONValue]) async throws -> JSONValue
}

/// Production `StrutServerEventClient` talking to `BundledStrut` (Mac) or Peel Home
/// Strut (iOS/Mac) via `Web.requestStrut`.
public struct URLSessionStrutServerEventClient: StrutServerEventClient, Sendable {
    private static let responseLimit = 4 * 1024 * 1024

    public let base: URL
    private let bearer: String
    public let actor: String?

    public init(base: URL, bearer: String, actor: String? = nil) {
        self.base = base
        self.bearer = bearer
        self.actor = actor
    }

    private var extraHeaders: [String: String] {
        guard let actor, !actor.isEmpty else { return [:] }
        return ["x-strut-actor": actor]
    }

    public func deliver(_ input: [String: JSONValue]) async throws -> JSONValue {
        let url = base.appending(path: "steps/deliver/run")
        let payload = JSONValue.object([
            "input": .object(input),
            "config": .string("{{ input }}"),
        ])
        let body = try JSONEncoder().encode(payload)
        let (status, data) = try await Web.requestStrut(
            "POST",
            url,
            json: body,
            bearer: bearer,
            headers: extraHeaders,
            limit: Self.responseLimit,
            what: "deliver server alert"
        )
        try Self.checkStatus(status, data: data)
        let decoded = try JSONDecoder().decode(JSONValue.self, from: data)
        guard decoded.field("status")?.string == "success", let output = decoded.field("output") else {
            let msg = decoded.field("error")?.field("message")?.string
            throw ServerInboxError.httpStatus(status, msg ?? "deliver step failed")
        }
        return output
    }

    public func listMessages(origin: String?, status: String?, limit: Int, beforeSeq: Int64?) async throws -> [JSONValue] {
        var components = URLComponents(url: base.appending(path: "inbox"), resolvingAgainstBaseURL: true)
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "full", value: "1"),
            URLQueryItem(name: "limit", value: String(max(1, min(limit, 200)))),
        ]
        if let origin, !origin.isEmpty {
            queryItems.append(URLQueryItem(name: "origin", value: InboxEnvelope.normalizeOrigin(origin)))
        }
        if let status, !status.isEmpty {
            queryItems.append(URLQueryItem(name: "status", value: status))
        }
        if let beforeSeq, beforeSeq > 0 {
            queryItems.append(URLQueryItem(name: "before", value: String(beforeSeq)))
        }
        components?.queryItems = queryItems
        guard let url = components?.url else { throw ServerInboxError.invalidPayload }
        let (httpStatus, data) = try await Web.requestStrut(
            "GET",
            url,
            bearer: bearer,
            headers: extraHeaders,
            limit: Self.responseLimit,
            what: "list inbox messages"
        )
        try Self.checkStatus(httpStatus, data: data)
        let decoded = try JSONDecoder().decode(JSONValue.self, from: data)
        guard let messages = decoded.field("messages")?.arrayValue else {
            throw ServerInboxError.invalidPayload
        }
        return messages
    }

    public func patchMessage(id: String, patch: [String: JSONValue]) async throws -> JSONValue {
        let url = base.appendingPathComponent("inbox").appendingPathComponent(id)
        let body = try JSONEncoder().encode(JSONValue.object(patch))
        let (httpStatus, data) = try await Web.requestStrut(
            "PATCH",
            url,
            json: body,
            bearer: bearer,
            headers: extraHeaders,
            limit: Self.responseLimit,
            what: "update inbox message"
        )
        try Self.checkStatus(httpStatus, data: data)
        let decoded = try JSONDecoder().decode(JSONValue.self, from: data)
        return decoded.field("message") ?? decoded
    }

    private static func checkStatus(_ status: Int, data: Data) throws {
        switch status {
        case 200..<300:
            return
        case 401:
            throw ServerInboxError.unauthorized
        case 403:
            throw ServerInboxError.forbidden(errorMessage(from: data))
        default:
            throw ServerInboxError.httpStatus(status, errorMessage(from: data))
        }
    }

    private static func errorMessage(from data: Data) -> String? {
        (try? JSONDecoder().decode([String: String].self, from: data))?["error"]
    }
}

// MARK: - Graph-Backed Personal Strut Store

/// Graph-backed `ServerEventStore` storing ingested Stadeum alerts as `StrutMessage`
/// nodes in the user's personal Strut graph (`BundledStrut` on Mac; Peel Home on iOS).
///
/// - Upserts with `origin`, `originId`, and `dedupeKey: "remote:<origin>:<id>"`
///   (latest state only, no revision table per `d2 = a`).
/// - Stores local filter `verdict`, `verdictReason`, `deliveredVia`, `userFeedback`,
///   `interactedAt`, `remoteSeq`, and `rawEnvelope` in `StrutMessage.meta`.
/// - Updates the existing `StrutMessage` node directly on user interactions
///   (`readAt`, `resolvedAt`, `status`, `meta`) — no separate `ServerAlert` node.
/// - Archives silent un-interacted alerts older than 30 days by setting
///   `status = "archived"` in place.
public actor StrutServerEventStore: ServerEventStore {
    private let client: any StrutServerEventClient
    private let actor: String?
    private var cache: [String: ServerEvent] = [:]
    private var hydratedOrigins: Set<String> = []
    private var hydratedAll = false

    public init(client: any StrutServerEventClient, actor: String? = nil) {
        self.client = client
        self.actor = actor
    }

    public init(base: URL, bearer: String, actor: String? = nil) {
        self.client = URLSessionStrutServerEventClient(base: base, bearer: bearer, actor: actor)
        self.actor = actor
    }

    public func ingest(
        _ envelope: InboxEnvelope,
        origin: String,
        rawJSON: String,
        receivedAt: Date = Date()
    ) async throws -> ServerEventIngestResult {
        let normalizedOrigin = InboxEnvelope.normalizeOrigin(origin)
        await hydrateIfNeeded(origin: normalizedOrigin)
        let key = "\(normalizedOrigin)#\(envelope.id)"
        let existing = cache[key]

        // Idempotent on duplicate or older (origin, id, seq).
        if let existing, envelope.seq <= existing.seq {
            return ServerEventIngestResult(event: existing, created: false, updated: false)
        }

        let isoReceived = ServerEventMapping.isoString(receivedAt)
        var meta: [String: JSONValue] = [
            "remoteSeq": .int(envelope.seq),
            "severity": .string(envelope.severity),
            "verdict": .string(ServerEventVerdict.pending.rawValue),
            "verdictReason": .null,
            "receivedAt": .string(isoReceived),
            "rawEnvelope": .string(rawJSON),
        ]
        if let dedupeKey = envelope.dedupeKey {
            meta["remoteDedupeKey"] = .string(dedupeKey)
        }
        if let sender = envelope.sender {
            meta["remoteSender"] = .string(sender)
        }

        var deliverInput: [String: JSONValue] = [
            "title": .string(envelope.title),
            "kind": .string(envelope.kind),
            "severity": .string(ServerEventMapping.validWireSeverity(envelope.severity)),
            "dedupeKey": .string(ServerEvent.remoteDedupeKey(origin: normalizedOrigin, id: envelope.id)),
            "origin": .string(normalizedOrigin),
            "originId": .string(envelope.id),
            "status": .string("open"),
            "meta": .object(meta),
        ]
        if let actor, !actor.isEmpty {
            deliverInput["to"] = .string(actor)
        }
        if let summary = envelope.summary {
            deliverInput["summary"] = .string(summary)
        }
        if let pointer = envelope.pointer {
            deliverInput["pointer"] = .object(pointer)
        }

        let output = try await client.deliver(deliverInput)
        let refID = output.field("id")?.string
            ?? output.field("message")?.field("id")?.string
            ?? existing?.graphRefID
        let createdFlag = output.field("created")?.boolValue ?? (existing == nil)

        let event = ServerEvent(
            origin: normalizedOrigin,
            id: envelope.id,
            dedupeKey: envelope.dedupeKey,
            seq: envelope.seq,
            kind: envelope.kind,
            severity: envelope.severity,
            title: envelope.title,
            summary: envelope.summary,
            rawJSON: rawJSON,
            receivedAt: receivedAt,
            verdict: .pending,
            verdictReason: nil,
            deliveredVia: existing?.deliveredVia,
            userFeedback: existing?.userFeedback,
            interactedAt: existing?.interactedAt,
            graphRefID: refID,
            status: "open",
            readAt: existing?.readAt,
            resolvedAt: existing?.resolvedAt
        )
        cache[key] = event
        let created = existing == nil && createdFlag
        return ServerEventIngestResult(event: event, created: created, updated: !created)
    }

    public func event(origin: String, id: String) async throws -> ServerEvent? {
        let normalizedOrigin = InboxEnvelope.normalizeOrigin(origin)
        let key = "\(normalizedOrigin)#\(id)"
        if let cached = cache[key] {
            return cached
        }
        try await refresh(origin: normalizedOrigin, limit: 200)
        return cache[key]
    }

    public func events(
        origin: String? = nil,
        verdict: ServerEventVerdict? = nil,
        includeArchived: Bool = false,
        limit: Int = 100
    ) async throws -> [ServerEvent] {
        let normalizedOrigin = origin.map(InboxEnvelope.normalizeOrigin)
        do {
            try await refresh(origin: normalizedOrigin, limit: max(limit, 200))
        } catch {
            if cache.isEmpty { throw error }
        }
        return Self.filterAndSort(
            Array(cache.values),
            origin: normalizedOrigin,
            verdict: verdict,
            includeArchived: includeArchived,
            limit: limit
        )
    }

    public func summary(origin: String, since: Date) async throws -> ServerEventCounts {
        let normalizedOrigin = InboxEnvelope.normalizeOrigin(origin)
        let list = try await events(origin: normalizedOrigin, verdict: nil, includeArchived: false, limit: 200)
        return ServerEventMapping.counts(from: list, since: since)
    }

    public func summaries(since: Date) async throws -> [String: ServerEventCounts] {
        let list = try await events(origin: nil, verdict: nil, includeArchived: false, limit: 200)
        return ServerEventMapping.groupedCounts(from: list, since: since)
    }

    public func updateVerdict(
        origin: String,
        id: String,
        verdict: ServerEventVerdict,
        reason: String? = nil,
        deliveredVia: String? = nil
    ) async throws {
        guard var current = try await event(origin: origin, id: id) else { return }
        var meta: [String: JSONValue] = [
            "verdict": .string(verdict.rawValue),
            "verdictReason": reason.map(JSONValue.string) ?? .null,
        ]
        if let deliveredVia {
            meta["deliveredVia"] = .string(deliveredVia)
        }
        if let refID = current.graphRefID, !refID.isEmpty {
            _ = try await client.patchMessage(id: refID, patch: ["meta": .object(meta)])
        }
        current.verdict = verdict
        current.verdictReason = reason
        if let deliveredVia {
            current.deliveredVia = deliveredVia
        }
        cache[current.storageKey] = current
    }

    public func setDeliveredVia(origin: String, id: String, deliveredVia: String) async throws {
        guard var current = try await event(origin: origin, id: id) else { return }
        if let refID = current.graphRefID, !refID.isEmpty {
            _ = try await client.patchMessage(
                id: refID,
                patch: ["meta": .object(["deliveredVia": .string(deliveredVia)])]
            )
        }
        current.deliveredVia = deliveredVia
        cache[current.storageKey] = current
    }

    @discardableResult
    public func recordInteraction(
        origin: String,
        id: String,
        interaction: ServerEventInteraction,
        at: Date = Date()
    ) async throws -> ServerEvent? {
        guard var current = try await event(origin: origin, id: id) else { return nil }
        let isoAt = ServerEventMapping.isoString(at)
        let patch = ServerEventMapping.interactionPatch(interaction: interaction, isoAt: isoAt)
        if let refID = current.graphRefID, !refID.isEmpty {
            _ = try await client.patchMessage(id: refID, patch: patch)
        }
        ServerEventMapping.applyInteraction(interaction, at: at, to: &current)
        cache[current.storageKey] = current
        return current
    }

    public func archivableSilentEvents(
        olderThanDays: Int = ServerEventRetention.defaultSilentRetentionDays,
        now: Date = Date()
    ) async throws -> [ServerEvent] {
        guard let cutoff = ServerEventRetention.cutoffDate(days: olderThanDays, now: now) else { return [] }
        let all = try await events(origin: nil, verdict: .silent, includeArchived: false, limit: 200)
        return all
            .filter { $0.verdict == .silent && $0.interactedAt == nil && $0.status != "archived" && $0.receivedAt < cutoff }
            .sorted { $0.receivedAt < $1.receivedAt }
    }

    @discardableResult
    public func archiveSilentEvents(
        olderThanDays: Int = ServerEventRetention.defaultSilentRetentionDays,
        now: Date = Date()
    ) async throws -> Int {
        let eligible = try await archivableSilentEvents(olderThanDays: olderThanDays, now: now)
        var archived = 0
        for item in eligible {
            if let refID = item.graphRefID, !refID.isEmpty {
                _ = try await client.patchMessage(id: refID, patch: ["status": .string("archived")])
            }
            var updated = item
            updated.status = "archived"
            cache[updated.storageKey] = updated
            archived += 1
        }
        return archived
    }

    // MARK: - Private helpers

    private func hydrateIfNeeded(origin: String) async {
        guard !hydratedAll, !hydratedOrigins.contains(origin) else { return }
        try? await refresh(origin: origin, limit: 200)
    }

    private func refresh(origin: String?, limit: Int) async throws {
        let records = try await client.listMessages(origin: origin, status: nil, limit: limit, beforeSeq: nil)
        for record in records {
            if let event = ServerEventMapping.serverEvent(fromMessageRecord: record) {
                cache[event.storageKey] = event
            }
        }
        if let origin {
            hydratedOrigins.insert(origin)
        } else {
            hydratedAll = true
        }
    }

    fileprivate static func filterAndSort(
        _ all: [ServerEvent],
        origin: String?,
        verdict: ServerEventVerdict?,
        includeArchived: Bool,
        limit: Int
    ) -> [ServerEvent] {
        var filtered = all
        if !includeArchived {
            filtered = filtered.filter { $0.status != "archived" }
        }
        if let origin {
            let normalized = InboxEnvelope.normalizeOrigin(origin)
            filtered = filtered.filter { $0.origin == normalized }
        }
        if let verdict {
            filtered = filtered.filter { $0.verdict == verdict }
        }
        filtered.sort { lhs, rhs in
            if lhs.receivedAt != rhs.receivedAt { return lhs.receivedAt > rhs.receivedAt }
            return lhs.seq > rhs.seq
        }
        return Array(filtered.prefix(max(1, limit)))
    }
}

// MARK: - Live In-Memory Fallback Store (`d1 = a`)

/// Zero-SQLite in-memory `ServerEventStore` used when no personal Strut is connected
/// (e.g. standalone iOS without Peel Home, or Mac before `BundledStrut` starts).
/// Reads live from each linked Stadeum server's graph-native `GET /inbox` when a
/// transport and links provider are supplied, keeping alert state strictly in memory.
public actor LiveServerEventStore: ServerEventStore {
    private let transport: (any ServerInboxTransport)?
    private let linksProvider: (@Sendable () async -> [BoxLink])?
    private var store: [String: ServerEvent] = [:]

    public init(
        transport: (any ServerInboxTransport)? = nil,
        linksProvider: (@Sendable () async -> [BoxLink])? = nil
    ) {
        self.transport = transport
        self.linksProvider = linksProvider
    }

    public func ingest(
        _ envelope: InboxEnvelope,
        origin: String,
        rawJSON: String,
        receivedAt: Date = Date()
    ) async throws -> ServerEventIngestResult {
        let normalizedOrigin = InboxEnvelope.normalizeOrigin(origin)
        let key = "\(normalizedOrigin)#\(envelope.id)"
        if let existing = store[key] {
            guard envelope.seq > existing.seq else {
                return ServerEventIngestResult(event: existing, created: false, updated: false)
            }
            let updated = ServerEvent(
                origin: normalizedOrigin,
                id: envelope.id,
                dedupeKey: envelope.dedupeKey,
                seq: envelope.seq,
                kind: envelope.kind,
                severity: envelope.severity,
                title: envelope.title,
                summary: envelope.summary,
                rawJSON: rawJSON,
                receivedAt: receivedAt,
                verdict: .pending,
                verdictReason: nil,
                deliveredVia: existing.deliveredVia,
                userFeedback: existing.userFeedback,
                interactedAt: existing.interactedAt,
                graphRefID: existing.graphRefID,
                status: "open",
                readAt: existing.readAt,
                resolvedAt: existing.resolvedAt
            )
            store[key] = updated
            return ServerEventIngestResult(event: updated, created: false, updated: true)
        }
        let created = ServerEvent(
            origin: normalizedOrigin,
            id: envelope.id,
            dedupeKey: envelope.dedupeKey,
            seq: envelope.seq,
            kind: envelope.kind,
            severity: envelope.severity,
            title: envelope.title,
            summary: envelope.summary,
            rawJSON: rawJSON,
            receivedAt: receivedAt,
            verdict: .pending,
            status: "open"
        )
        store[key] = created
        return ServerEventIngestResult(event: created, created: true, updated: false)
    }

    public func event(origin: String, id: String) async throws -> ServerEvent? {
        let normalizedOrigin = InboxEnvelope.normalizeOrigin(origin)
        return store["\(normalizedOrigin)#\(id)"]
    }

    public func events(
        origin: String? = nil,
        verdict: ServerEventVerdict? = nil,
        includeArchived: Bool = false,
        limit: Int = 100
    ) async throws -> [ServerEvent] {
        await refreshLiveFromServers(origin: origin, limit: limit)
        return StrutServerEventStore.filterAndSort(
            Array(store.values),
            origin: origin,
            verdict: verdict,
            includeArchived: includeArchived,
            limit: limit
        )
    }

    public func summary(origin: String, since: Date) async throws -> ServerEventCounts {
        let normalizedOrigin = InboxEnvelope.normalizeOrigin(origin)
        let list = try await events(origin: normalizedOrigin, verdict: nil, includeArchived: false, limit: 200)
        return ServerEventMapping.counts(from: list, since: since)
    }

    public func summaries(since: Date) async throws -> [String: ServerEventCounts] {
        let list = try await events(origin: nil, verdict: nil, includeArchived: false, limit: 200)
        return ServerEventMapping.groupedCounts(from: list, since: since)
    }

    public func updateVerdict(
        origin: String,
        id: String,
        verdict: ServerEventVerdict,
        reason: String? = nil,
        deliveredVia: String? = nil
    ) async throws {
        let key = "\(InboxEnvelope.normalizeOrigin(origin))#\(id)"
        guard var current = store[key] else { return }
        current.verdict = verdict
        current.verdictReason = reason
        if let deliveredVia {
            current.deliveredVia = deliveredVia
        }
        store[key] = current
    }

    public func setDeliveredVia(origin: String, id: String, deliveredVia: String) async throws {
        let key = "\(InboxEnvelope.normalizeOrigin(origin))#\(id)"
        guard var current = store[key] else { return }
        current.deliveredVia = deliveredVia
        store[key] = current
    }

    @discardableResult
    public func recordInteraction(
        origin: String,
        id: String,
        interaction: ServerEventInteraction,
        at: Date = Date()
    ) async throws -> ServerEvent? {
        let normalizedOrigin = InboxEnvelope.normalizeOrigin(origin)
        let key = "\(normalizedOrigin)#\(id)"
        guard var current = store[key] else { return nil }
        ServerEventMapping.applyInteraction(interaction, at: at, to: &current)
        store[key] = current

        // Best-effort PATCH back to the origin Stadeum server's graph-native /inbox/:id.
        if let transport, let box = await matchingBox(for: normalizedOrigin) {
            let isoAt = ServerEventMapping.isoString(at)
            let patch = ServerEventMapping.interactionPatch(interaction: interaction, isoAt: isoAt)
            try? await transport.patchInboxMessage(box: box, id: id, patch: patch)
        }
        return current
    }

    public func archivableSilentEvents(
        olderThanDays: Int = ServerEventRetention.defaultSilentRetentionDays,
        now: Date = Date()
    ) async throws -> [ServerEvent] {
        guard let cutoff = ServerEventRetention.cutoffDate(days: olderThanDays, now: now) else { return [] }
        return store.values
            .filter { $0.verdict == .silent && $0.interactedAt == nil && $0.status != "archived" && $0.receivedAt < cutoff }
            .sorted { $0.receivedAt < $1.receivedAt }
    }

    @discardableResult
    public func archiveSilentEvents(
        olderThanDays: Int = ServerEventRetention.defaultSilentRetentionDays,
        now: Date = Date()
    ) async throws -> Int {
        let eligible = try await archivableSilentEvents(olderThanDays: olderThanDays, now: now)
        for item in eligible {
            var updated = item
            updated.status = "archived"
            store[updated.storageKey] = updated
        }
        return eligible.count
    }

    // MARK: - Private helpers

    private func matchingBox(for normalizedOrigin: String) async -> BoxLink? {
        guard let links = await linksProvider?() else { return nil }
        return links.first {
            InboxEnvelope.normalizeOrigin($0.url.absoluteString) == normalizedOrigin
        }
    }

    private func refreshLiveFromServers(origin: String?, limit: Int) async {
        guard let transport, let links = await linksProvider?(), !links.isEmpty else { return }
        let normalizedFilter = origin.map(InboxEnvelope.normalizeOrigin)
        for box in links {
            let boxOrigin = InboxEnvelope.normalizeOrigin(box.url.absoluteString)
            if let normalizedFilter, boxOrigin != normalizedFilter { continue }
            guard let data = try? await transport.fetchInbox(box: box, limit: max(limit, 100)),
                  let decoded = try? JSONDecoder().decode(JSONValue.self, from: data),
                  let messages = decoded.field("messages")?.arrayValue else {
                continue
            }
            for record in messages {
                guard let liveEvent = ServerEventMapping.serverEvent(
                    fromMessageRecord: record,
                    fallbackOrigin: boxOrigin
                ) else { continue }
                let key = liveEvent.storageKey
                if let existing = store[key], existing.seq >= liveEvent.seq {
                    continue
                }
                if let existing = store[key] {
                    // Preserve any local verdict/delivery/interaction metadata when remote seq advances.
                    var merged = liveEvent
                    if merged.verdict == .pending && existing.verdict != .pending {
                        merged.verdict = existing.verdict
                        merged.verdictReason = existing.verdictReason
                    }
                    if merged.deliveredVia == nil { merged.deliveredVia = existing.deliveredVia }
                    if merged.userFeedback == nil { merged.userFeedback = existing.userFeedback }
                    if merged.interactedAt == nil { merged.interactedAt = existing.interactedAt }
                    store[key] = merged
                } else {
                    store[key] = liveEvent
                }
            }
        }
    }
}

// MARK: - StrutMessage <-> ServerEvent Mapping Helpers

enum ServerEventMapping {
    private static let validSeverities: Set<String> = ["info", "normal", "high", "urgent"]

    static func validWireSeverity(_ raw: String) -> String {
        validSeverities.contains(raw) ? raw : "normal"
    }

    static func isoString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    static func parseISO(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFractional.date(from: raw) { return d }
        let basic = ISO8601DateFormatter()
        basic.formatOptions = [.withInternetDateTime]
        return basic.date(from: raw)
    }

    static func interactionPatch(interaction: ServerEventInteraction, isoAt: String) -> [String: JSONValue] {
        var meta: [String: JSONValue] = [
            "interactedAt": .string(isoAt),
            "lastInteraction": .string(interaction.rawValue),
        ]
        if let feedback = interaction.feedback {
            meta["userFeedback"] = .string(feedback.rawValue)
        }
        var patch: [String: JSONValue] = [
            "readAt": .string(isoAt),
            "meta": .object(meta),
        ]
        switch interaction {
        case .approved, .rejected, .replied, .noisy:
            patch["resolvedAt"] = .string(isoAt)
            patch["status"] = .string("done")
        case .snoozed:
            patch["status"] = .string("snoozed")
        case .opened, .wanted, .askedPeel:
            break
        }
        return patch
    }

    static func applyInteraction(_ interaction: ServerEventInteraction, at: Date, to event: inout ServerEvent) {
        event.interactedAt = at
        event.readAt = at
        if let feedback = interaction.feedback {
            event.userFeedback = feedback
        }
        switch interaction {
        case .approved, .rejected, .replied, .noisy:
            event.resolvedAt = at
            event.status = "done"
        case .snoozed:
            event.status = "snoozed"
        case .opened, .wanted, .askedPeel:
            break
        }
    }

    static func serverEvent(fromMessageRecord record: JSONValue, fallbackOrigin: String? = nil) -> ServerEvent? {
        guard let nodeID = record.field("id")?.string, !nodeID.isEmpty else { return nil }
        let meta = record.field("meta")?.objectValue ?? [:]
        let rawOrigin = record.field("origin")?.string ?? fallbackOrigin ?? ""
        let origin = InboxEnvelope.normalizeOrigin(rawOrigin)
        guard !origin.isEmpty else { return nil }

        // Remote alert id is stored in `originId` on the personal Strut graph,
        // or equals `id` when read directly from the origin Stadeum server.
        let remoteID = record.field("originId")?.string ?? nodeID
        let seq = meta["remoteSeq"]?.intValue ?? record.field("seq")?.intValue ?? 0
        let kind = record.field("kind")?.string ?? "alert"
        let severity = meta["severity"]?.string ?? record.field("severity")?.string ?? "normal"
        let title = record.field("title")?.string ?? ""
        let summary = record.field("summary")?.string
        let dedupeKey = meta["remoteDedupeKey"]?.string ?? record.field("dedupeKey")?.string
        let rawJSON: String
        if let rawStr = meta["rawEnvelope"]?.string, !rawStr.isEmpty {
            rawJSON = rawStr
        } else if let encoded = try? record.text {
            rawJSON = encoded
        } else {
            rawJSON = "{}"
        }
        let receivedAt = parseISO(meta["receivedAt"]?.string)
            ?? parseISO(record.field("updatedAt")?.string)
            ?? parseISO(record.field("createdAt")?.string)
            ?? Date()
        let verdict = meta["verdict"]?.string.flatMap(ServerEventVerdict.init(rawValue:)) ?? .pending
        let verdictReason = meta["verdictReason"]?.string
        let deliveredVia = meta["deliveredVia"]?.string
        let userFeedback = meta["userFeedback"]?.string.flatMap(ServerEventFeedback.init(rawValue:))
        let interactedAt = parseISO(meta["interactedAt"]?.string)
        let status = record.field("status")?.string ?? "open"
        let readAt = parseISO(record.field("readAt")?.string)
        let resolvedAt = parseISO(record.field("resolvedAt")?.string)

        // graphRefID is the personal Strut `StrutMessage.ref_id` (nil when read live
        // from an origin Stadeum server with no personal Strut).
        let graphRefID: String? = fallbackOrigin == nil ? nodeID : nil

        return ServerEvent(
            origin: origin,
            id: remoteID,
            dedupeKey: dedupeKey,
            seq: seq,
            kind: kind,
            severity: severity,
            title: title,
            summary: summary,
            rawJSON: rawJSON,
            receivedAt: receivedAt,
            verdict: verdict,
            verdictReason: verdictReason,
            deliveredVia: deliveredVia,
            userFeedback: userFeedback,
            interactedAt: interactedAt,
            graphRefID: graphRefID,
            status: status,
            readAt: readAt,
            resolvedAt: resolvedAt
        )
    }

    static func counts(from events: [ServerEvent], since: Date) -> ServerEventCounts {
        var allowedToday = 0
        var silentSaved = 0
        for event in events {
            if event.receivedAt >= since && (event.verdict == .alert || event.verdict == .urgent) {
                allowedToday += 1
            }
            if event.verdict == .silent {
                silentSaved += 1
            }
        }
        return ServerEventCounts(
            allowedToday: allowedToday,
            totalSaved: events.count,
            silentSaved: silentSaved
        )
    }

    static func groupedCounts(from events: [ServerEvent], since: Date) -> [String: ServerEventCounts] {
        var byOrigin: [String: [ServerEvent]] = [:]
        for event in events {
            byOrigin[event.origin, default: []].append(event)
        }
        return byOrigin.mapValues { counts(from: $0, since: since) }
    }
}

// MARK: - JSONValue Helpers

extension JSONValue {
    func field(_ key: String) -> JSONValue? {
        guard case .object(let dict) = self else { return nil }
        return dict[key]
    }

    var objectValue: [String: JSONValue]? {
        if case .object(let dict) = self { return dict }
        return nil
    }

    var arrayValue: [JSONValue]? {
        if case .array(let array) = self { return array }
        return nil
    }

    var intValue: Int64? {
        switch self {
        case .int(let value): return value
        case .double(let value): return Int64(value)
        case .string(let text): return Int64(text)
        default: return nil
        }
    }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }
}
