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
        String(localized: "Shared location", table: "Shared")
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
}
