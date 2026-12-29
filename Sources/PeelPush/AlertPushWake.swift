import Foundation

/// Minimal push-wake signal emitted by Stadeum (`stadeum/alerts/broadcaster`)
/// whenever a new alert or escalation enters a team's alert queue.
///
/// Intentionally carries no sensitive alert payload (no title, summary, or details):
/// Peel wakes and pulls full alert envelopes from the queue using its durable
/// `StadeumAlertCursor` (`since: lastSeq`).
public struct AlertPushWake: Codable, Equatable, Sendable {
    public static let kind = "stadeum.alert.wake"

    public let stadeumURL: String
    public let seq: Int
    public let severity: String

    enum CodingKeys: String, CodingKey {
        case stadeumURL = "stadeum_url"
        case seq
        case severity
    }

    public init(stadeumURL: String, seq: Int, severity: String) {
        self.stadeumURL = stadeumURL
        self.seq = seq
        self.severity = severity
    }

    /// Parses a minimal Stadeum alert wake signal from a push notification's
    /// `userInfo` (either top-level fields or nested under `aps.custom_data`).
    /// Returns `nil` for unrelated or malformed payloads without throwing.
    public init?(userInfo: [AnyHashable: Any]) {
        if let parsed = Self.parseDictionary(userInfo) {
            self = parsed
            return
        }
        if let aps = userInfo["aps"] as? [AnyHashable: Any],
           let customData = aps["custom_data"] as? [AnyHashable: Any],
           let parsed = Self.parseDictionary(customData) {
            self = parsed
            return
        }
        return nil
    }

    /// Normalizes a Stadeum base URL string for matching against `BoxLink.url`
    /// (lowercases scheme + host and strips trailing slashes).
    public static func normalizedURLString(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if var components = URLComponents(string: trimmed) {
            components.scheme = components.scheme?.lowercased()
            components.host = components.host?.lowercased()
            if let composed = components.string {
                return stripTrailingSlashes(composed)
            }
        }
        return stripTrailingSlashes(trimmed)
    }

    private static func parseDictionary(_ dict: [AnyHashable: Any]) -> AlertPushWake? {
        guard let rawKind = dict["kind"] as? String,
              rawKind.trimmingCharacters(in: .whitespacesAndNewlines) == Self.kind else {
            return nil
        }
        guard let rawURL = dict["stadeum_url"] as? String else { return nil }
        let trimmedURL = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty,
              let parsedURL = URL(string: trimmedURL),
              let scheme = parsedURL.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              parsedURL.host != nil else {
            return nil
        }
        guard let seq = Self.parseSeq(dict["seq"]), seq >= 0 else { return nil }
        guard let rawSeverity = dict["severity"] as? String else { return nil }
        let severity = rawSeverity.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !severity.isEmpty else { return nil }

        return AlertPushWake(stadeumURL: trimmedURL, seq: seq, severity: severity)
    }

    private static func parseSeq(_ value: Any?) -> Int? {
        switch value {
        case let intVal as Int:
            return intVal
        case let strVal as String:
            return Int(strVal.trimmingCharacters(in: .whitespacesAndNewlines))
        case let numVal as NSNumber:
            let int64 = numVal.int64Value
            return Double(int64) == numVal.doubleValue ? Int(int64) : nil
        default:
            return nil
        }
    }

    private static func stripTrailingSlashes(_ value: String) -> String {
        var result = value
        while result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }
}
