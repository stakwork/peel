import Foundation

// Cross-device synced notification preferences for Stadeum server alerts
// (`peel.alert_prefs` in `PreferencesFile`, work item `peel-ui`):
// - `identifier = "0"` holds global defaults (per-verdict delivery method,
//   quiet hours, sound, lockscreen preview).
// - `identifier = "<server-host>"` holds per-server overrides (enabled,
//   mode `agent | all | muted`, optional delivery override).
// Serialized as a compact JSON string so legacy Sphinx clients keep and pass
// the item through untouched (`PreferencesFile.officialReads`).

/// How a Stadeum server alert is delivered once evaluated.
public enum ServerAlertDeliveryMethod: String, Codable, Sendable, Equatable, CaseIterable, Identifiable {
    case silent
    case badge
    case banner
    case sound
    case urgent
    case voice
    case call

    public var id: String { rawValue }
}

/// Filtering mode for one linked Stadeum server.
public enum ServerAlertMode: String, Codable, Sendable, Equatable, CaseIterable, Identifiable {
    case agent
    case all
    case muted

    public var id: String { rawValue }
}

/// Account-wide default delivery settings (`peel.alert_prefs`, identifier `"0"`).
public struct GlobalServerAlertPreferences: Codable, Sendable, Equatable {
    public var silentDelivery: ServerAlertDeliveryMethod
    public var digestDelivery: ServerAlertDeliveryMethod
    public var alertDelivery: ServerAlertDeliveryMethod
    public var urgentDelivery: ServerAlertDeliveryMethod
    public var quietHoursEnabled: Bool
    /// Local 24-hour `"HH:mm"` start time for quiet hours (e.g. `"22:00"`).
    public var quietStart: String
    /// Local 24-hour `"HH:mm"` end time for quiet hours (e.g. `"07:00"`).
    public var quietEnd: String
    /// Notification sound name; empty string means the platform default.
    public var sound: String
    /// Whether alert text is shown on the lock screen.
    public var lockscreenPreview: Bool

    public static let `default` = GlobalServerAlertPreferences()

    public init(
        silentDelivery: ServerAlertDeliveryMethod = .silent,
        digestDelivery: ServerAlertDeliveryMethod = .badge,
        alertDelivery: ServerAlertDeliveryMethod = .banner,
        urgentDelivery: ServerAlertDeliveryMethod = .urgent,
        quietHoursEnabled: Bool = false,
        quietStart: String = "22:00",
        quietEnd: String = "07:00",
        sound: String = "",
        lockscreenPreview: Bool = true
    ) {
        self.silentDelivery = silentDelivery
        self.digestDelivery = digestDelivery
        self.alertDelivery = alertDelivery
        self.urgentDelivery = urgentDelivery
        self.quietHoursEnabled = quietHoursEnabled
        self.quietStart = Self.normalizeClock(quietStart, fallback: "22:00")
        self.quietEnd = Self.normalizeClock(quietEnd, fallback: "07:00")
        self.sound = sound.trimmingCharacters(in: .whitespacesAndNewlines)
        self.lockscreenPreview = lockscreenPreview
    }

    public func deliveryMethod(for verdict: ServerEventVerdict) -> ServerAlertDeliveryMethod {
        switch verdict {
        case .pending, .silent: silentDelivery
        case .digest: digestDelivery
        case .alert: alertDelivery
        case .urgent: urgentDelivery
        }
    }

    /// Validates `"HH:mm"` (00:00–23:59), returning `fallback` for malformed strings.
    public static func normalizeClock(_ raw: String, fallback: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ":")
        guard parts.count == 2,
              let hour = Int(parts[0]), (0...23).contains(hour),
              let minute = Int(parts[1]), (0...59).contains(minute) else {
            return fallback
        }
        return String(format: "%02d:%02d", hour, minute)
    }
}

/// Per-server override settings (`peel.alert_prefs`, identifier `"<server-host>"`).
public struct PerServerAlertPreferences: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var mode: ServerAlertMode
    /// Optional delivery override; nil defers to the global per-verdict default.
    public var deliveryOverride: ServerAlertDeliveryMethod?

    public static let `default` = PerServerAlertPreferences()

    public init(
        enabled: Bool = true,
        mode: ServerAlertMode = .agent,
        deliveryOverride: ServerAlertDeliveryMethod? = nil
    ) {
        self.enabled = enabled
        self.mode = mode
        self.deliveryOverride = deliveryOverride
    }

    /// Effective mode taking `enabled` into account.
    public var effectiveMode: ServerAlertMode {
        enabled ? mode : .muted
    }
}

/// One `peel.alert_prefs` entry stored as a JSON string in `PreferencesFile`.
public enum ServerAlertPreferenceItem: Sendable, Equatable {
    case global(GlobalServerAlertPreferences)
    case server(PerServerAlertPreferences)

    private struct GlobalPayload: Codable {
        var scope: String
        var silentDelivery: ServerAlertDeliveryMethod
        var digestDelivery: ServerAlertDeliveryMethod
        var alertDelivery: ServerAlertDeliveryMethod
        var urgentDelivery: ServerAlertDeliveryMethod
        var quietHoursEnabled: Bool
        var quietStart: String
        var quietEnd: String
        var sound: String
        var lockscreenPreview: Bool
    }

    private struct ServerPayload: Codable {
        var scope: String
        var enabled: Bool
        var mode: ServerAlertMode
        var deliveryOverride: ServerAlertDeliveryMethod?
    }

    private struct ScopeProbe: Codable {
        var scope: String?
        var mode: String?
        var alertDelivery: String?
    }

    /// Normalizes a server URL or host string into the canonical `peel.alert_prefs`
    /// identifier (lowercase host, e.g. `"strut.stakwork.stadeum.ai"`).
    public static func serverIdentifier(for originOrHost: String) -> String {
        let trimmed = originOrHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmed), let host = url.host?.lowercased(), !host.isEmpty {
            return host
        }
        if let url = URL(string: "https://\(trimmed)"), let host = url.host?.lowercased(), !host.isEmpty {
            return host
        }
        return trimmed.lowercased()
    }

    public init?(item value: JSONValue) {
        guard case .string(let text) = value,
              let data = text.data(using: .utf8),
              let probe = try? JSONDecoder().decode(ScopeProbe.self, from: data) else {
            return nil
        }
        let decoder = JSONDecoder()
        if probe.scope == "global" || (probe.scope == nil && probe.alertDelivery != nil) {
            guard let payload = try? decoder.decode(GlobalPayload.self, from: data) else {
                // Fall back to decoding without `scope` if a peer omitted it.
                guard let prefs = try? decoder.decode(GlobalServerAlertPreferences.self, from: data) else {
                    return nil
                }
                self = .global(prefs)
                return
            }
            self = .global(GlobalServerAlertPreferences(
                silentDelivery: payload.silentDelivery,
                digestDelivery: payload.digestDelivery,
                alertDelivery: payload.alertDelivery,
                urgentDelivery: payload.urgentDelivery,
                quietHoursEnabled: payload.quietHoursEnabled,
                quietStart: payload.quietStart,
                quietEnd: payload.quietEnd,
                sound: payload.sound,
                lockscreenPreview: payload.lockscreenPreview
            ))
            return
        }
        if probe.scope == "server" || (probe.scope == nil && probe.mode != nil) {
            guard let payload = try? decoder.decode(ServerPayload.self, from: data) else {
                guard let prefs = try? decoder.decode(PerServerAlertPreferences.self, from: data) else {
                    return nil
                }
                self = .server(prefs)
                return
            }
            self = .server(PerServerAlertPreferences(
                enabled: payload.enabled,
                mode: payload.mode,
                deliveryOverride: payload.deliveryOverride
            ))
            return
        }
        return nil
    }

    public func item() throws -> JSONValue {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data: Data
        switch self {
        case .global(let prefs):
            let payload = GlobalPayload(
                scope: "global",
                silentDelivery: prefs.silentDelivery,
                digestDelivery: prefs.digestDelivery,
                alertDelivery: prefs.alertDelivery,
                urgentDelivery: prefs.urgentDelivery,
                quietHoursEnabled: prefs.quietHoursEnabled,
                quietStart: GlobalServerAlertPreferences.normalizeClock(prefs.quietStart, fallback: "22:00"),
                quietEnd: GlobalServerAlertPreferences.normalizeClock(prefs.quietEnd, fallback: "07:00"),
                sound: prefs.sound.trimmingCharacters(in: .whitespacesAndNewlines),
                lockscreenPreview: prefs.lockscreenPreview
            )
            data = try encoder.encode(payload)
        case .server(let prefs):
            let payload = ServerPayload(
                scope: "server",
                enabled: prefs.enabled,
                mode: prefs.mode,
                deliveryOverride: prefs.deliveryOverride
            )
            data = try encoder.encode(payload)
        }
        return .string(String(decoding: data, as: UTF8.self))
    }
}

/// Counts computed from SQLite `server_event` rows for one linked server.
public struct ServerEventCounts: Sendable, Equatable {
    public var allowedToday: Int
    public var totalSaved: Int
    public var silentSaved: Int

    public static let zero = ServerEventCounts(allowedToday: 0, totalSaved: 0, silentSaved: 0)

    public init(allowedToday: Int, totalSaved: Int, silentSaved: Int = 0) {
        self.allowedToday = allowedToday
        self.totalSaved = totalSaved
        self.silentSaved = silentSaved
    }
}

/// Formatting helper for the one-line per-server status summary shown under Stadeum servers.
public enum ServerAlertSummary {
    public static func statusLine(
        prefs: PerServerAlertPreferences,
        counts: ServerEventCounts
    ) -> String {
        let modeText: String = switch prefs.effectiveMode {
        case .agent: "Filtered by your agent"
        case .all: "All alerts enabled"
        case .muted: "Muted"
        }
        if counts.totalSaved == 0 {
            return "\(modeText) · No events yet"
        }
        return "\(modeText) · \(counts.allowedToday) allowed today, \(counts.totalSaved) saved"
    }
}
