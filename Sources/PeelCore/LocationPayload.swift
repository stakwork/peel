import Foundation

/// A location shared in a Sphinx text message under `metadata.peel.location`.
///
/// Envelope wire shape:
/// ```json
/// {
///   "peel": {
///     "v": 1,
///     "location": {
///       "kind": "static",
///       "id": "550e8400-e29b-41d4-a716-446655440000",
///       "lat": 37.774929,
///       "lng": -122.419416,
///       "accuracy": 12.5,
///       "ts": 1735000000000
///     }
///   }
/// }
/// ```
///
/// The message's `content` carries a short human-readable fallback (`fallbackText`)
/// so older Peel builds and official Sphinx clients show a readable line instead
/// of raw JSON.
public struct LocationPayload: Codable, Sendable, Equatable, Hashable {
    /// The `metadata.peel.v` version this Peel reads and writes.
    public static let version = 1

    public enum Kind: String, Codable, Sendable, Equatable, Hashable {
        case `static` = "static"
        case live = "live"
        case liveUpdate = "live_update"
        case liveStop = "live_stop"
    }

    public var kind: Kind
    public var id: String
    public var lat: Double?
    public var lng: Double?
    public var accuracy: Double?
    public var label: String?
    public var ts: Int64
    public var expiresAt: Int64?
    public var seq: Int?

    enum CodingKeys: String, CodingKey {
        case kind, id, lat, lng, accuracy, label, ts, seq
        case expiresAt = "expires_at"
    }

    public init(
        kind: Kind,
        id: String = UUID().uuidString.lowercased(),
        lat: Double? = nil,
        lng: Double? = nil,
        accuracy: Double? = nil,
        label: String? = nil,
        ts: Int64 = Date.now.millisecondsSince1970,
        expiresAt: Int64? = nil,
        seq: Int? = nil
    ) {
        self.kind = kind
        self.id = id
        self.lat = lat
        self.lng = lng
        self.accuracy = accuracy
        self.label = label
        self.ts = ts
        self.expiresAt = expiresAt
        self.seq = seq
    }

    /// Clock-skew grace window (60 seconds) past `expires_at` when accepting `live_update` events.
    public static let expiryGraceMs: Int64 = 60_000

    /// Convenience factory for a Phase 1 one-time location pin.
    public static func staticPin(
        id: String = UUID().uuidString.lowercased(),
        lat: Double,
        lng: Double,
        accuracy: Double? = nil,
        label: String? = nil,
        ts: Int64 = Date.now.millisecondsSince1970
    ) -> LocationPayload {
        LocationPayload(
            kind: .static,
            id: id,
            lat: lat,
            lng: lng,
            accuracy: accuracy,
            label: label,
            ts: ts
        )
    }

    /// Convenience factory for starting a Phase 2 live-location session (`seq: 0`).
    public static func liveStart(
        id: String = UUID().uuidString.lowercased(),
        lat: Double,
        lng: Double,
        accuracy: Double? = nil,
        ts: Int64 = Date.now.millisecondsSince1970,
        expiresAt: Int64,
        seq: Int = 0
    ) -> LocationPayload {
        LocationPayload(
            kind: .live,
            id: id,
            lat: lat,
            lng: lng,
            accuracy: accuracy,
            ts: ts,
            expiresAt: expiresAt,
            seq: seq
        )
    }

    /// Convenience factory for a periodic Phase 2 live-location coordinate update.
    public static func liveUpdate(
        id: String,
        lat: Double,
        lng: Double,
        accuracy: Double? = nil,
        ts: Int64 = Date.now.millisecondsSince1970,
        seq: Int
    ) -> LocationPayload {
        LocationPayload(
            kind: .liveUpdate,
            id: id,
            lat: lat,
            lng: lng,
            accuracy: accuracy,
            ts: ts,
            seq: seq
        )
    }

    /// Convenience factory for explicitly stopping a Phase 2 live-location session.
    public static func liveStop(
        id: String,
        ts: Int64 = Date.now.millisecondsSince1970,
        seq: Int
    ) -> LocationPayload {
        LocationPayload(
            kind: .liveStop,
            id: id,
            ts: ts,
            seq: seq
        )
    }

    /// Whether this payload starts a live-location session.
    public var isLive: Bool { kind == .live }

    /// Whether this payload is a hidden live-location control event (`live_update` or `live_stop`)
    /// that folds into its matching `live` session instead of appearing in the timeline,
    /// unread counts, conversation previews, or notifications.
    public var isHiddenLiveEvent: Bool { kind == .liveUpdate || kind == .liveStop }

    /// Whether `(lat, lng)` are finite WGS-84 coordinates within valid bounds.
    public static func isValidCoordinate(lat: Double, lng: Double) -> Bool {
        lat.isFinite && lng.isFinite && lat >= -90 && lat <= 90 && lng >= -180 && lng <= 180
    }

    /// Whether this payload satisfies all wire-format invariants for its `kind`.
    public var isValid: Bool {
        guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if let accuracy {
            guard accuracy.isFinite && accuracy >= 0 else { return false }
        }
        switch kind {
        case .static:
            guard let lat, let lng, Self.isValidCoordinate(lat: lat, lng: lng) else { return false }
            return true
        case .live:
            guard let lat, let lng, Self.isValidCoordinate(lat: lat, lng: lng),
                  expiresAt != nil, let seq, seq >= 0 else { return false }
            return true
        case .liveUpdate:
            guard let lat, let lng, Self.isValidCoordinate(lat: lat, lng: lng),
                  let seq, seq >= 0 else { return false }
            return true
        case .liveStop:
            guard let seq, seq >= 0 else { return false }
            if lat != nil || lng != nil {
                guard let lat, let lng, Self.isValidCoordinate(lat: lat, lng: lng) else { return false }
            }
            return true
        }
    }

    /// Validated coordinate pair, if present.
    public var coordinates: (lat: Double, lng: Double)? {
        guard let lat, let lng, Self.isValidCoordinate(lat: lat, lng: lng) else { return nil }
        return (lat, lng)
    }

    /// Coordinates formatted for display (`"37.7749, -122.4194"`).
    public var formattedCoordinates: String? {
        guard let (lat, lng) = coordinates else { return nil }
        return String(format: "%.4f, %.4f", locale: Locale(identifier: "en_US_POSIX"), lat, lng)
    }

    /// Trimmed non-empty place label, if any.
    public var displayLabel: String? {
        label?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    /// Human-readable `content` fallback for older Peel builds and official Sphinx apps.
    public var fallbackText: String {
        switch kind {
        case .static:
            if let coords = formattedCoordinates {
                if let name = displayLabel {
                    return "Shared location (\(name)): \(coords)"
                }
                return "Shared location: \(coords)"
            }
            return "Shared location"
        case .live:
            if let coords = formattedCoordinates {
                return "Live location: \(coords)"
            }
            return "Live location"
        case .liveUpdate:
            if let coords = formattedCoordinates {
                return "Live location update: \(coords)"
            }
            return "Live location update"
        case .liveStop:
            return "Live location ended"
        }
    }

    /// One-line conversation / quote preview string.
    public var previewText: String {
        switch kind {
        case .static: String(localized: "Shared location", table: "Shared")
        case .live, .liveUpdate: String(localized: "Live location", table: "Shared")
        case .liveStop: String(localized: "Live location ended", table: "Shared")
        }
    }

    /// Encodes this payload as the JSON string for the message's `metadata` field:
    /// `{"peel":{"v":1,"location":{...}}}`.
    public func metadataJSON() throws -> String {
        guard isValid else { throw PeelError("invalid location payload") }
        let wrapper = MetadataWrapper(peel: PeelEnvelope(v: Self.version, location: self))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(wrapper)
        guard let text = String(data: data, encoding: .utf8) else {
            throw PeelError("could not encode location metadata")
        }
        return text
    }

    /// Reads a validated `LocationPayload` from a message's raw `body` JSON string.
    public static func read(body: String?) -> LocationPayload? {
        guard let body,
              (body.contains(#"\"peel\""#) && body.contains(#"\"location\""#)) || body.contains(#"\u"#) else {
            return nil
        }
        return read(metadata: MessageMetadata.string(in: body))
    }

    /// Reads a validated `LocationPayload` from a message's `metadata` JSON string.
    public static func read(metadata: String?) -> LocationPayload? {
        guard let metadata,
              metadata.utf8.count <= MessageMetadata.maxLength,
              let data = metadata.data(using: .utf8),
              let wrapper = try? JSONDecoder().decode(MetadataWrapper.self, from: data),
              wrapper.peel.v == Self.version,
              let location = wrapper.peel.location,
              location.isValid else {
            return nil
        }
        return location
    }

    private struct MetadataWrapper: Codable {
        let peel: PeelEnvelope
    }

    private struct PeelEnvelope: Codable {
        let v: Int
        let location: LocationPayload?
    }
}

extension Message {
    /// The location carried in `metadata.peel.location`, if this is a non-deleted text message with one.
    public var location: LocationPayload? {
        type == MessageType.text && !deleted ? LocationPayload.read(body: body) : nil
    }

    /// Whether this message is a hidden live-location update or stop event (`live_update` / `live_stop`).
    public var isHiddenLocationUpdate: Bool {
        location?.isHiddenLiveEvent == true
    }
}

/// Folded state of a live-location sharing session (`kind: "live"` plus
/// accepted `live_update` and `live_stop` messages from the same sender).
public struct LiveLocationState: Codable, Sendable, Equatable, Hashable {
    public var id: String
    public var lat: Double
    public var lng: Double
    public var accuracy: Double?
    /// Epoch milliseconds when the `live` start payload was sent.
    public var startedAt: Int64
    /// Epoch milliseconds of the latest accepted payload (`live`, `live_update`, or `live_stop`).
    public var updatedAt: Int64
    /// Epoch milliseconds when the session expires.
    public var expiresAt: Int64
    /// Monotonic sequence number of the latest accepted event.
    public var latestSeq: Int
    /// True once a valid `live_stop` from the session's sender has been applied.
    public var stopped: Bool
    /// Whether this account started the session.
    public var fromMe: Bool
    /// Conversation pubkey (contact pubkey in a DM, tribe pubkey in a tribe).
    public var chat: String
    /// In a tribe, the sender alias that started the session (nil for our own or in a DM).
    public var senderAlias: String?

    public init(
        id: String,
        lat: Double,
        lng: Double,
        accuracy: Double? = nil,
        startedAt: Int64,
        updatedAt: Int64,
        expiresAt: Int64,
        latestSeq: Int,
        stopped: Bool = false,
        fromMe: Bool,
        chat: String,
        senderAlias: String? = nil
    ) {
        self.id = id
        self.lat = lat
        self.lng = lng
        self.accuracy = accuracy
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.expiresAt = expiresAt
        self.latestSeq = latestSeq
        self.stopped = stopped
        self.fromMe = fromMe
        self.chat = chat
        self.senderAlias = senderAlias
    }

    /// Initializes a live session from its starting `kind: "live"` message.
    public init?(start payload: LocationPayload, message: Message, inTribe: Bool) {
        guard !message.deleted,
              payload.kind == .live,
              payload.isValid,
              let lat = payload.lat,
              let lng = payload.lng,
              let expiresAt = payload.expiresAt,
              let seq = payload.seq else {
            return nil
        }
        self.init(
            id: payload.id,
            lat: lat,
            lng: lng,
            accuracy: payload.accuracy,
            startedAt: payload.ts,
            updatedAt: payload.ts,
            expiresAt: expiresAt,
            latestSeq: seq,
            stopped: false,
            fromMe: message.fromMe,
            chat: message.chat,
            senderAlias: (!message.fromMe && inTribe) ? message.senderAlias : nil
        )
    }

    /// Latest validated coordinates for this session.
    public var coordinates: (lat: Double, lng: Double) { (lat, lng) }

    /// Latest coordinates formatted for display (`"37.7749, -122.4194"`).
    public var formattedCoordinates: String {
        String(format: "%.4f, %.4f", locale: Locale(identifier: "en_US_POSIX"), lat, lng)
    }

    /// Date of the latest accepted coordinate or stop event.
    public var updatedDate: Date { Date(millisecondsSince1970: updatedAt) }

    /// Expiry date of this session.
    public var expiresDate: Date { Date(millisecondsSince1970: expiresAt) }

    /// Whether the session is still live at `now` (not explicitly stopped and before `expiresAt`).
    public func isActive(at now: Date = .now) -> Bool {
        !stopped && now.millisecondsSince1970 < expiresAt
    }

    /// Seconds remaining until `expiresAt`, clamped to `0`.
    public func remainingSeconds(at now: Date = .now) -> TimeInterval {
        guard isActive(at: now) else { return 0 }
        return max(0, TimeInterval(expiresAt - now.millisecondsSince1970) / 1000.0)
    }

    /// Short live status text for cards and viewers (`"Live · X min left"` or `"Live location ended"`).
    public func statusText(at now: Date = .now) -> String {
        guard isActive(at: now) else {
            return String(localized: "Live location ended", table: "Shared")
        }
        return Self.liveBadgeText(remainingSeconds: remainingSeconds(at: now))
    }

    /// Formats a remaining duration for the live status badge (`"Live · X min left"`).
    public static func liveBadgeText(remainingSeconds: TimeInterval) -> String {
        guard remainingSeconds > 0 else {
            return String(localized: "Live location ended", table: "Shared")
        }
        if remainingSeconds < 60 {
            return String(localized: "Live · <1 min left", table: "Shared")
        }
        let totalMinutes = Int(ceil(remainingSeconds / 60.0))
        if totalMinutes < 60 {
            return String(localized: "Live · \(totalMinutes) min left", table: "Shared")
        }
        let hours = totalMinutes / 60
        let mins = totalMinutes % 60
        if mins == 0 {
            return String(localized: "Live · \(hours) hr left", table: "Shared")
        }
        return String(localized: "Live · \(hours)h \(mins)m left", table: "Shared")
    }

    /// Whether `message` comes from the exact same sender who started this session.
    public func matchesSender(of message: Message, inTribe: Bool) -> Bool {
        guard message.chat == chat, message.fromMe == fromMe else { return false }
        if fromMe || !inTribe { return true }
        guard let expected = senderAlias, !expected.isEmpty else { return false }
        return message.senderAlias == expected
    }

    /// Attempts to fold a `live_update` or `live_stop` message into this session.
    ///
    /// Rejects updates from a different sender, with `seq <= latestSeq`, after
    /// the session was stopped, or with `ts > expiresAt + 60s` clock-skew grace.
    @discardableResult
    public mutating func apply(_ message: Message, payload: LocationPayload, inTribe: Bool) -> Bool {
        guard !message.deleted,
              payload.id == id,
              payload.isValid,
              matchesSender(of: message, inTribe: inTribe),
              let seq = payload.seq,
              seq > latestSeq else {
            return false
        }
        switch payload.kind {
        case .liveUpdate:
            guard !stopped,
                  let lat = payload.lat,
                  let lng = payload.lng,
                  payload.ts <= expiresAt + LocationPayload.expiryGraceMs else {
                return false
            }
            self.lat = lat
            self.lng = lng
            self.accuracy = payload.accuracy
            self.updatedAt = payload.ts
            self.latestSeq = seq
            return true
        case .liveStop:
            if let lat = payload.lat, let lng = payload.lng, LocationPayload.isValidCoordinate(lat: lat, lng: lng) {
                self.lat = lat
                self.lng = lng
                self.accuracy = payload.accuracy
            }
            self.updatedAt = payload.ts
            self.latestSeq = seq
            self.stopped = true
            return true
        case .static, .live:
            return false
        }
    }

    /// Folds a sequence of messages (containing `live` starts and any `live_update` / `live_stop`
    /// events) into the latest `LiveLocationState` per session `id`.
    public static func fold(from messages: [Message], inTribe: Bool) -> [String: LiveLocationState] {
        var sessions: [String: (state: LiveLocationState, order: (Int64, Int64))] = [:]
        var events: [(message: Message, payload: LocationPayload, order: (Int, Int64, Int64))] = []

        for message in messages {
            guard let payload = message.location else { continue }
            let ts = message.timestamp ?? payload.ts
            let rowID = message.id ?? 0
            switch payload.kind {
            case .live:
                guard let state = LiveLocationState(start: payload, message: message, inTribe: inTribe) else { continue }
                let order = (ts, rowID)
                if let existing = sessions[payload.id], existing.order <= order {
                    continue
                }
                sessions[payload.id] = (state, order)
            case .liveUpdate, .liveStop:
                events.append((message, payload, (payload.seq ?? 0, ts, rowID)))
            case .static:
                continue
            }
        }

        guard !sessions.isEmpty else { return [:] }
        var folded = sessions.mapValues(\.state)

        events.sort { $0.order < $1.order }
        for event in events {
            guard var state = folded[event.payload.id] else { continue }
            if state.apply(event.message, payload: event.payload, inTribe: inTribe) {
                folded[event.payload.id] = state
            }
        }
        return folded
    }
}

/// Cadence and distance throttling policy for sending live-location updates.
public struct LiveLocationThrottle: Sendable, Equatable {
    /// Minimum seconds between moving updates.
    public let movingInterval: TimeInterval
    /// Minimum displacement (meters) required to send on the moving cadence.
    public let minDistanceMeters: Double
    /// Maximum seconds between updates when stationary (heartbeat).
    public let heartbeatInterval: TimeInterval

    /// Direct messages: every 30 s when moved >= 20 m, or every 2 min stationary.
    public static let directMessage = LiveLocationThrottle(
        movingInterval: 30,
        minDistanceMeters: 20,
        heartbeatInterval: 120
    )

    /// Tribes: every 60 s when moved >= 25 m, or every 3 min stationary.
    public static let tribe = LiveLocationThrottle(
        movingInterval: 60,
        minDistanceMeters: 25,
        heartbeatInterval: 180
    )

    public static func forChat(isTribe: Bool) -> LiveLocationThrottle {
        isTribe ? .tribe : .directMessage
    }

    public init(movingInterval: TimeInterval, minDistanceMeters: Double, heartbeatInterval: TimeInterval) {
        self.movingInterval = movingInterval
        self.minDistanceMeters = minDistanceMeters
        self.heartbeatInterval = heartbeatInterval
    }

    /// Whether a new coordinate fix should be sent given elapsed time and distance since the last sent fix.
    public func shouldSend(elapsedSeconds: TimeInterval, distanceMeters: Double) -> Bool {
        if elapsedSeconds >= heartbeatInterval { return true }
        return elapsedSeconds >= movingInterval && distanceMeters >= minDistanceMeters
    }
}

/// Estimated message count and sat spend for sharing live location in a tribe,
/// matching `LiveLocationThrottle.tribe` (60s moving, 3 min stationary, plus start and stop).
public struct TribeLiveLocationCost: Sendable, Equatable {
    /// Price per message in sats, as the tribe requires it (0 in a free tribe).
    public let pricePerMessageSats: Int
    /// Stationary cadence (every 3 min) + 1 start + 1 stop.
    public let minMessages: Int
    /// Moving cadence (every 60s) + 1 start + 1 stop.
    public let maxMessages: Int
    public let minSats: Int
    public let maxSats: Int

    public init(durationMinutes: Int, messageAmountMsat: UInt64) {
        let perMsg = messageAmountMsat == 0 ? 0 : Int((messageAmountMsat - 1) / 1000 + 1)
        let mins = max(0, durationMinutes)
        let minMsgs = (mins / 3) + 2
        let maxMsgs = mins + 2
        self.pricePerMessageSats = perMsg
        self.minMessages = minMsgs
        self.maxMessages = maxMsgs
        self.minSats = minMsgs * perMsg
        self.maxSats = maxMsgs * perMsg
    }
}
