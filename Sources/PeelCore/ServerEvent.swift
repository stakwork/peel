import Foundation

// Stadeum server alert inbox models (work item `peel-storage`): wire envelope
// emitted by Strut's `GET /rooms` (`{ event: "inbox.message", message }`) and
// `GET /inbox/changes`, append-only SQLite snapshot + revision records, user
// interaction & graph promotion contract, and retention defaults.

/// Severity of an inbound server alert, matching Strut's `INBOX_SEVERITIES`.
public enum ServerEventSeverity: String, Codable, Sendable, Equatable, CaseIterable {
    case info
    case normal
    case high
    case urgent
}

/// Filter verdict assigned to a logged `server_event` row.
/// Raw events always land as `.pending` and are never deleted on rejection.
public enum ServerEventVerdict: String, Codable, Sendable, Equatable, CaseIterable {
    case pending
    case silent
    case digest
    case alert
    case urgent
}

/// Explicit user feedback recorded on a `server_event` row.
public enum ServerEventFeedback: String, Codable, Sendable, Equatable, CaseIterable {
    case wanted
    case noisy
}

/// User interactions that promote a `server_event` into the user's graph DB
/// (`workspace/graph/graph.lbug` as a `ServerAlert` node).
public enum ServerEventInteraction: String, Codable, Sendable, Equatable, CaseIterable {
    case opened
    case replied
    case approved
    case rejected
    case snoozed
    case wanted
    case noisy
    case askedPeel = "asked_peel"

    /// Feedback value implied by this interaction, if any.
    public var feedback: ServerEventFeedback? {
        switch self {
        case .wanted: .wanted
        case .noisy: .noisy
        default: nil
        }
    }
}

/// Compact wire envelope emitted by Strut's `GET /inbox`, `GET /inbox/changes`,
/// and `GET /rooms` (`{ event: "inbox.message", message }`).
public struct InboxEnvelope: Codable, Sendable, Equatable {
    public var id: String
    public var dedupeKey: String?
    public var origin: String?
    public var seq: Int64
    public var kind: String
    public var severity: String
    public var title: String
    public var summary: String?
    public var pointer: [String: JSONValue]?
    public var sender: String?
    public var createdAt: String
    public var updatedAt: String

    public init(
        id: String,
        dedupeKey: String? = nil,
        origin: String? = nil,
        seq: Int64,
        kind: String,
        severity: String,
        title: String,
        summary: String? = nil,
        pointer: [String: JSONValue]? = nil,
        sender: String? = nil,
        createdAt: String,
        updatedAt: String
    ) {
        self.id = id
        self.dedupeKey = dedupeKey
        self.origin = origin
        self.seq = seq
        self.kind = kind
        self.severity = severity
        self.title = title
        self.summary = summary
        self.pointer = pointer
        self.sender = sender
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// Typed severity with `.normal` fallback for unknown server values.
    public var parsedSeverity: ServerEventSeverity {
        ServerEventSeverity(rawValue: severity) ?? .normal
    }

    /// Proposal lifecycle status from `pointer.status`, when present.
    public var proposalStatus: String? {
        if case .string(let s) = pointer?["status"] { return s }
        return nil
    }

    /// Canonical origin string: uses `origin` when present, falling back to the
    /// linked server's normalized base URL (trailing slashes trimmed).
    public func resolvedOrigin(fallback: URL) -> String {
        if let raw = origin?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return Self.normalizeOrigin(raw)
        }
        return Self.normalizeOrigin(fallback.absoluteString)
    }

    public static func normalizeOrigin(_ raw: String) -> String {
        var result = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while result.hasSuffix("/") { result.removeLast() }
        return result
    }
}

/// Response body of `GET /inbox/changes?cursor=<seq>&limit=<n>`.
public struct InboxChangesResponse: Codable, Sendable, Equatable {
    public var cursor: String
    public var reset: Bool?
    public var more: Bool?
    public var messages: [InboxEnvelope]

    public init(cursor: String, reset: Bool? = nil, more: Bool? = nil, messages: [InboxEnvelope]) {
        self.cursor = cursor
        self.reset = reset
        self.more = more
        self.messages = messages
    }
}

/// Latest snapshot row in `server_event` for `(origin, id)`.
public struct ServerEvent: Sendable, Equatable, Identifiable {
    public var origin: String
    public var id: String
    public var dedupeKey: String?
    public var seq: Int64
    public var kind: String
    public var severity: String
    public var title: String
    public var summary: String?
    public var rawJSON: String
    public var receivedAt: Date
    public var verdict: ServerEventVerdict
    public var verdictReason: String?
    public var deliveredVia: String?
    public var userFeedback: ServerEventFeedback?
    public var interactedAt: Date?
    public var graphRefID: String?

    public init(
        origin: String,
        id: String,
        dedupeKey: String? = nil,
        seq: Int64,
        kind: String,
        severity: String,
        title: String,
        summary: String? = nil,
        rawJSON: String,
        receivedAt: Date,
        verdict: ServerEventVerdict = .pending,
        verdictReason: String? = nil,
        deliveredVia: String? = nil,
        userFeedback: ServerEventFeedback? = nil,
        interactedAt: Date? = nil,
        graphRefID: String? = nil
    ) {
        self.origin = origin
        self.id = id
        self.dedupeKey = dedupeKey
        self.seq = seq
        self.kind = kind
        self.severity = severity
        self.title = title
        self.summary = summary
        self.rawJSON = rawJSON
        self.receivedAt = receivedAt
        self.verdict = verdict
        self.verdictReason = verdictReason
        self.deliveredVia = deliveredVia
        self.userFeedback = userFeedback
        self.interactedAt = interactedAt
        self.graphRefID = graphRefID
    }

    /// Stable composite key across multiple linked Stadeum servers.
    public var storageKey: String { "\(origin)#\(id)" }

    /// Decodes the untouched `rawJSON` back into an `InboxEnvelope`, when valid.
    public func decodedEnvelope() -> InboxEnvelope? {
        guard let data = rawJSON.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(InboxEnvelope.self, from: data)
    }
}

/// Immutable append-only revision row in `server_event_revision`.
/// Every raw payload update from the server creates a new revision so zero
/// server data is ever lost on `dedupeKey` updates (`d1 = a`).
public struct ServerEventRevision: Sendable, Equatable, Identifiable {
    public var revisionID: Int64
    public var origin: String
    public var eventID: String
    public var dedupeKey: String?
    public var seq: Int64
    public var rawJSON: String
    public var receivedAt: Date

    public var id: Int64 { revisionID }

    public init(
        revisionID: Int64,
        origin: String,
        eventID: String,
        dedupeKey: String? = nil,
        seq: Int64,
        rawJSON: String,
        receivedAt: Date
    ) {
        self.revisionID = revisionID
        self.origin = origin
        self.eventID = eventID
        self.dedupeKey = dedupeKey
        self.seq = seq
        self.rawJSON = rawJSON
        self.receivedAt = receivedAt
    }
}

/// Outcome of committing an inbound server event to SQLite.
public struct ServerEventIngestResult: Sendable, Equatable {
    public var event: ServerEvent
    /// True when `(origin, id)` was newly inserted into `server_event`.
    public var created: Bool
    /// True when an existing `(origin, id)` snapshot was advanced to a newer `seq`.
    public var updated: Bool
    /// True when a new immutable row was appended to `server_event_revision`.
    public var revisionInserted: Bool

    public init(event: ServerEvent, created: Bool, updated: Bool, revisionInserted: Bool) {
        self.event = event
        self.created = created
        self.updated = updated
        self.revisionInserted = revisionInserted
    }

    /// True when this event is new or advanced to a newer sequence number and
    /// should be handed to downstream filtering.
    public var isFresh: Bool { created || updated }
}

/// Promotes an interacted `ServerEvent` into the user's graph DB
/// (`workspace/graph/graph.lbug` as a `ServerAlert` node linked to the owner).
/// Implemented in `PeelAgent` (`StrutServerEventPromoter`) over `MemoryServer`.
public protocol ServerEventGraphPromoter: Sendable {
    /// Creates or updates the `ServerAlert` node for `event` and links it to the
    /// owner node, returning the graph node's `ref_id`.
    func promote(event: ServerEvent, interaction: ServerEventInteraction, at: Date) async throws -> String
}

/// Retention defaults for silently filtered, un-interacted raw events (`q1 = 30`).
public enum ServerEventRetention {
    /// Days to keep silently filtered, un-interacted raw events before offering
    /// optional archiving (`0` means keep forever).
    public static let defaultSilentRetentionDays = 30

    public static func cutoffDate(days: Int = defaultSilentRetentionDays, now: Date = Date()) -> Date? {
        guard days > 0 else { return nil }
        return now.addingTimeInterval(-Double(days) * 24 * 3600)
    }
}
