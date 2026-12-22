import Foundation

// Pure wave-one delivery router for Stadeum server alerts (`delivery-methods`,
// locked decision `d3 = a`): maps an evaluated `ServerEvent`, synced global +
// per-server `peel.alert_prefs`, privacy settings, and current local time into
// a concrete delivery decision (`silent | badge | banner | sound | lockscreen |
// urgent | voice`) and records `delivered_via` on `server_event`.
// CallKit/Telecom incoming call rings and GrapheneOS context hooks are deferred
// to wave two (`graphene-context`); `.call` degrades gracefully to `.urgent`.

/// Concrete wave-one delivery channel recorded in `server_event.delivered_via`.
public enum ServerAlertDeliveryChannel: String, Codable, Sendable, Equatable, CaseIterable {
    case silent
    case badge
    case banner
    case sound
    case lockscreen
    case urgent
    case voice
}

/// Concrete delivery instructions produced by `ServerAlertDeliveryRouter`.
public struct ServerAlertDeliveryDecision: Sendable, Equatable {
    public var channel: ServerAlertDeliveryChannel
    public var postsNotification: Bool
    public var updatesBadge: Bool
    public var playsSound: Bool
    public var soundName: String
    public var isTimeSensitive: Bool
    public var speaksAloud: Bool
    public var redactBody: Bool
    public var suppressedByQuietHours: Bool
    public var notificationTitle: String
    public var notificationBody: String
    public var spokenText: String

    /// Wire value stored in `server_event.delivered_via`.
    public var deliveredVia: String { channel.rawValue }

    public init(
        channel: ServerAlertDeliveryChannel,
        postsNotification: Bool = false,
        updatesBadge: Bool = false,
        playsSound: Bool = false,
        soundName: String = "",
        isTimeSensitive: Bool = false,
        speaksAloud: Bool = false,
        redactBody: Bool = false,
        suppressedByQuietHours: Bool = false,
        notificationTitle: String = "",
        notificationBody: String = "",
        spokenText: String = ""
    ) {
        self.channel = channel
        self.postsNotification = postsNotification
        self.updatesBadge = updatesBadge
        self.playsSound = playsSound
        self.soundName = soundName
        self.isTimeSensitive = isTimeSensitive
        self.speaksAloud = speaksAloud
        self.redactBody = redactBody
        self.suppressedByQuietHours = suppressedByQuietHours
        self.notificationTitle = notificationTitle
        self.notificationBody = notificationBody
        self.spokenText = spokenText
    }
}

/// Pure, unit-tested delivery policy resolver for evaluated Stadeum server alerts.
public enum ServerAlertDeliveryRouter {
    public static let defaultRedactedBody = "New server alert"
    private static let maxBodyChars = 400

    /// Parses `"HH:mm"` (00:00–23:59) into minutes since midnight (`0..<1440`).
    public static func parseMinutesOfDay(_ clock: String) -> Int? {
        let parts = clock.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":")
        guard parts.count == 2,
              let hour = Int(parts[0]), (0...23).contains(hour),
              let minute = Int(parts[1]), (0...59).contains(minute) else {
            return nil
        }
        return hour * 60 + minute
    }

    /// Returns true when `minutesOfDay` falls inside `[start, end)`, supporting
    /// overnight windows where `start > end` (e.g. `"22:00"` to `"07:00"`).
    public static func isWithinQuietHours(minutesOfDay: Int, start: String, end: String) -> Bool {
        guard let startMin = parseMinutesOfDay(start),
              let endMin = parseMinutesOfDay(end),
              startMin != endMin else {
            return false
        }
        let normalized = ((minutesOfDay % 1440) + 1440) % 1440
        if startMin < endMin {
            return normalized >= startMin && normalized < endMin
        }
        return normalized >= startMin || normalized < endMin
    }

    /// Convenience overload taking a `Date` and `Calendar` (defaults to local time).
    public static func isWithinQuietHours(
        date: Date,
        start: String,
        end: String,
        calendar: Calendar = .current
    ) -> Bool {
        let components = calendar.dateComponents([.hour, .minute], from: date)
        guard let hour = components.hour, let minute = components.minute else { return false }
        return isWithinQuietHours(minutesOfDay: hour * 60 + minute, start: start, end: end)
    }

    /// Resolves an evaluated `ServerEvent` against global + per-server `peel.alert_prefs`,
    /// privacy flags, and the current local time.
    public static func resolve(
        event: ServerEvent,
        globalPrefs: GlobalServerAlertPreferences,
        serverPrefs: PerServerAlertPreferences,
        serverTitle: String? = nil,
        showsText: Bool = true,
        isLocked: Bool = false,
        now: Date = Date(),
        calendar: Calendar = .current,
        redactedBodyPlaceholder: String = defaultRedactedBody
    ) -> ServerAlertDeliveryDecision {
        let displayServer = resolvedServerLabel(serverTitle: serverTitle, origin: event.origin)
        let redactBody = !globalPrefs.lockscreenPreview || !showsText || isLocked
        let title = resolvedNotificationTitle(
            displayServer: displayServer,
            eventTitle: event.title,
            redactBody: redactBody,
            isLocked: isLocked
        )
        let body = resolvedNotificationBody(
            event: event,
            redactBody: redactBody,
            placeholder: redactedBodyPlaceholder
        )
        let spoken = resolvedSpokenText(
            displayServer: displayServer,
            event: event,
            redactBody: redactBody,
            isLocked: isLocked
        )

        // 1. Per-server mode resolution (`muted` / `all` / `agent`).
        let configuredMethod: ServerAlertDeliveryMethod
        switch serverPrefs.effectiveMode {
        case .muted:
            return ServerAlertDeliveryDecision(
                channel: .silent,
                redactBody: redactBody,
                notificationTitle: title,
                notificationBody: body,
                spokenText: spoken
            )
        case .all:
            if let override = serverPrefs.deliveryOverride {
                configuredMethod = override
            } else {
                let promotedVerdict: ServerEventVerdict = switch event.verdict {
                case .pending, .silent:
                    event.severity == ServerEventSeverity.urgent.rawValue ? .urgent : .alert
                case .digest, .alert, .urgent:
                    event.verdict
                }
                configuredMethod = globalPrefs.deliveryMethod(for: promotedVerdict)
            }
        case .agent:
            switch event.verdict {
            case .pending, .silent:
                configuredMethod = globalPrefs.silentDelivery
            case .digest, .alert, .urgent:
                configuredMethod = serverPrefs.deliveryOverride ?? globalPrefs.deliveryMethod(for: event.verdict)
            }
        }

        // 2. Wave-one normalization: `.call` degrades to `.urgent` until wave two (`graphene-context`).
        let effectiveMethod: ServerAlertDeliveryMethod = configuredMethod == .call ? .urgent : configuredMethod

        // 3. Quiet hours suppression (except urgent overrides).
        let inQuietHours = globalPrefs.quietHoursEnabled
            && isWithinQuietHours(date: now, start: globalPrefs.quietStart, end: globalPrefs.quietEnd, calendar: calendar)
        let urgentOverride = effectiveMethod == .urgent || event.verdict == .urgent
        if inQuietHours && !urgentOverride && effectiveMethod != .silent {
            return ServerAlertDeliveryDecision(
                channel: .silent,
                redactBody: redactBody,
                suppressedByQuietHours: true,
                notificationTitle: title,
                notificationBody: body,
                spokenText: spoken
            )
        }

        // 4. Map to concrete wave-one channel & delivery actions.
        let soundName = globalPrefs.sound.trimmingCharacters(in: .whitespacesAndNewlines)
        switch effectiveMethod {
        case .silent:
            return ServerAlertDeliveryDecision(
                channel: .silent,
                redactBody: redactBody,
                notificationTitle: title,
                notificationBody: body,
                spokenText: spoken
            )
        case .badge:
            return ServerAlertDeliveryDecision(
                channel: .badge,
                updatesBadge: true,
                redactBody: redactBody,
                notificationTitle: title,
                notificationBody: body,
                spokenText: spoken
            )
        case .banner:
            return ServerAlertDeliveryDecision(
                channel: redactBody ? .lockscreen : .banner,
                postsNotification: true,
                updatesBadge: true,
                playsSound: false,
                redactBody: redactBody,
                notificationTitle: title,
                notificationBody: body,
                spokenText: spoken
            )
        case .sound:
            return ServerAlertDeliveryDecision(
                channel: .sound,
                postsNotification: true,
                updatesBadge: true,
                playsSound: true,
                soundName: soundName,
                redactBody: redactBody,
                notificationTitle: title,
                notificationBody: body,
                spokenText: spoken
            )
        case .urgent, .call:
            return ServerAlertDeliveryDecision(
                channel: .urgent,
                postsNotification: true,
                updatesBadge: true,
                playsSound: true,
                soundName: soundName,
                isTimeSensitive: true,
                redactBody: redactBody,
                notificationTitle: title,
                notificationBody: body,
                spokenText: spoken
            )
        case .voice:
            return ServerAlertDeliveryDecision(
                channel: .voice,
                postsNotification: true,
                updatesBadge: true,
                playsSound: false,
                speaksAloud: true,
                redactBody: redactBody,
                notificationTitle: title,
                notificationBody: body,
                spokenText: spoken
            )
        }
    }

    private static func resolvedServerLabel(serverTitle: String?, origin: String) -> String {
        if let title = serverTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        let host = ServerAlertPreferenceItem.serverIdentifier(for: origin)
        return host.isEmpty ? "Stadeum" : host
    }

    private static func resolvedNotificationTitle(
        displayServer: String,
        eventTitle: String,
        redactBody: Bool,
        isLocked: Bool
    ) -> String {
        if isLocked { return "Peel" }
        if redactBody { return displayServer }
        let trimmed = eventTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return displayServer }
        return "[\(displayServer)] \(trimmed)"
    }

    private static func resolvedNotificationBody(
        event: ServerEvent,
        redactBody: Bool,
        placeholder: String
    ) -> String {
        if redactBody { return placeholder }
        let raw = event.summary?.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = (raw?.isEmpty == false ? raw! : event.title.trimmingCharacters(in: .whitespacesAndNewlines))
        return String(text.prefix(maxBodyChars))
    }

    private static func resolvedSpokenText(
        displayServer: String,
        event: ServerEvent,
        redactBody: Bool,
        isLocked: Bool
    ) -> String {
        if isLocked && redactBody {
            return "New alert from \(displayServer)"
        }
        let title = event.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = event.summary?.trimmingCharacters(in: .whitespacesAndNewlines)
        let combined: String
        if let summary, !summary.isEmpty, summary != title {
            combined = title.isEmpty ? "\(displayServer): \(summary)" : "\(displayServer): \(title). \(summary)"
        } else if !title.isEmpty {
            combined = "\(displayServer): \(title)"
        } else {
            combined = "New alert from \(displayServer)"
        }
        return String(combined.prefix(maxBodyChars))
    }
}
