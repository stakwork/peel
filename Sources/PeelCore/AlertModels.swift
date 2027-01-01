import Foundation

// Peel personal alert data model, notification preferences, availability status,
// and deterministic alert triage engine (Alert System plan, Work Item 3).
//
// Stadeum owns the shared operational alert queue (Neo4j via `stadeum/alerts`);
// Peel owns private personal state (LadybugDB via bundled Strut / Peel Home and
// local Peel Core models): what the user cares about (`AlertInterest`), how and
// when they want to be interrupted (`NotificationPreference`), their own
// availability (`UserStatus`), per-Stadeum pull progress (`StadeumAlertCursor`),
// and their local inbox (`AlertInboxItem`).

/// Severity of an incoming Stadeum alert, ordered from lowest to highest.
public enum AlertSeverity: String, Codable, Sendable, Equatable, Hashable, CaseIterable, Comparable {
    case info
    case warning
    case high
    case critical

    public var rank: Int {
        switch self {
        case .info: 0
        case .warning: 1
        case .high: 2
        case .critical: 3
        }
    }

    public static func < (lhs: AlertSeverity, rhs: AlertSeverity) -> Bool {
        lhs.rank < rhs.rank
    }

    public var displayName: String {
        switch self {
        case .info: "Info"
        case .warning: "Warning"
        case .high: "High"
        case .critical: "Critical"
        }
    }
}

/// Priority assigned by the user to an `AlertInterest`.
public enum AlertPriority: String, Codable, Sendable, Equatable, Hashable, CaseIterable, Comparable {
    case low
    case normal
    case high
    case critical

    public var rank: Int {
        switch self {
        case .low: 0
        case .normal: 1
        case .high: 2
        case .critical: 3
        }
    }

    public static func < (lhs: AlertPriority, rhs: AlertPriority) -> Bool {
        lhs.rank < rhs.rank
    }

    public var displayName: String {
        switch self {
        case .low: "Low"
        case .normal: "Normal"
        case .high: "High"
        case .critical: "Critical"
        }
    }
}

/// Structured verdict posted by the Peel agent or user to `stadeum/alerts/respond`.
public enum AlertVerdict: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case handled
    case acknowledged
    case deferred
    case notRelevant = "not_relevant"
    case escalate

    public var displayName: String {
        switch self {
        case .handled: "Handled"
        case .acknowledged: "Acknowledged"
        case .deferred: "Deferred"
        case .notRelevant: "Not relevant"
        case .escalate: "Escalated"
        }
    }
}

/// Who submitted an `AlertResponse` to Stadeum.
public enum AlertResponder: String, Codable, Sendable, Equatable, Hashable {
    case agent
    case user
}

/// User's local read/acknowledgement state for an `AlertInboxItem`.
public enum AlertUserState: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case unread
    case read
    case acked
    case dismissed
}

/// User's advertised availability state, synced outward to linked Stadeums as `MemberStatus`.
public enum UserAvailability: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case available
    case busy
    case focus
    case dnd
    case ooo

    public var displayName: String {
        switch self {
        case .available: "Available"
        case .busy: "Busy"
        case .focus: "Focus"
        case .dnd: "Do Not Disturb"
        case .ooo: "Out of Office"
        }
    }
}

/// Agent-readable notification delivery style; maps cleanly onto `NotificationPolicy.Style`.
public enum AlertDeliveryStyle: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case bannerAndSound = "banner_sound"
    case banner
    case sound
    case silent

    public var policyStyle: NotificationPolicy.Style {
        switch self {
        case .bannerAndSound: .bannerAndSound
        case .banner: .banner
        case .sound: .soundOnly
        case .silent: .none
        }
    }

    public init(policyStyle: NotificationPolicy.Style) {
        switch policyStyle {
        case .bannerAndSound: self = .bannerAndSound
        case .banner: self = .banner
        case .soundOnly: self = .sound
        case .none: self = .silent
        }
    }

    public var displayName: String {
        switch self {
        case .bannerAndSound: "Banner & Sound"
        case .banner: "Banner"
        case .sound: "Sound"
        case .silent: "Silent"
        }
    }
}

/// Daily quiet-hours window stored as `quiet_hours_json` on `NotificationPreference`.
/// `startMinute` and `endMinute` are minutes since midnight (0..<1440).
/// Supports overnight wraparound (e.g. 22:00 = 1320 to 07:00 = 420).
public struct QuietHours: Codable, Sendable, Equatable, Hashable {
    public var enabled: Bool
    /// Minutes since midnight (0...1439).
    public var startMinute: Int
    /// Minutes since midnight (0...1439).
    public var endMinute: Int
    /// Optional IANA time zone identifier; defaults to `.current` when nil or unrecognized.
    public var timeZoneIdentifier: String?
    /// Optional Gregorian weekday filter (1 = Sunday ... 7 = Saturday). Nil or empty means every day.
    public var daysOfWeek: [Int]?

    enum CodingKeys: String, CodingKey {
        case enabled
        case startMinute = "start_minute"
        case endMinute = "end_minute"
        case timeZoneIdentifier = "time_zone"
        case daysOfWeek = "days_of_week"
    }

    public init(
        enabled: Bool = false,
        startMinute: Int = 22 * 60,
        endMinute: Int = 7 * 60,
        timeZoneIdentifier: String? = nil,
        daysOfWeek: [Int]? = nil
    ) {
        self.enabled = enabled
        self.startMinute = max(0, min(1439, startMinute))
        self.endMinute = max(0, min(1439, endMinute))
        self.timeZoneIdentifier = timeZoneIdentifier
        self.daysOfWeek = daysOfWeek
    }

    /// Whether `date` falls inside this quiet-hours window.
    public func isActive(at date: Date) -> Bool {
        guard enabled, startMinute != endMinute else { return false }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZoneIdentifier.flatMap(TimeZone.init(identifier:)) ?? .current
        let components = calendar.dateComponents([.hour, .minute, .weekday], from: date)
        guard let hour = components.hour, let minute = components.minute, let weekday = components.weekday else {
            return false
        }
        let minuteOfDay = hour * 60 + minute
        if startMinute < endMinute {
            if let days = daysOfWeek, !days.isEmpty, !days.contains(weekday) { return false }
            return minuteOfDay >= startMinute && minuteOfDay < endMinute
        } else {
            // Overnight window: either late on start day (>= startMinute) or early on the next day (< endMinute).
            if minuteOfDay >= startMinute {
                if let days = daysOfWeek, !days.isEmpty, !days.contains(weekday) { return false }
                return true
            }
            if minuteOfDay < endMinute {
                if let days = daysOfWeek, !days.isEmpty {
                    let previousDay = weekday == 1 ? 7 : weekday - 1
                    if !days.contains(previousDay) { return false }
                }
                return true
            }
            return false
        }
    }

    /// Estimates the next end-of-quiet-hours timestamp from `date` when currently active.
    public func nextEnd(from date: Date) -> Date? {
        guard isActive(at: date) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZoneIdentifier.flatMap(TimeZone.init(identifier:)) ?? .current
        let startOfDay = calendar.startOfDay(for: date)
        let components = calendar.dateComponents([.hour, .minute], from: date)
        let minuteOfDay = (components.hour ?? 0) * 60 + (components.minute ?? 0)
        let dayOffset = (startMinute > endMinute && minuteOfDay >= startMinute) ? 1 : 0
        guard let targetDay = calendar.date(byAdding: .day, value: dayOffset, to: startOfDay) else { return nil }
        return calendar.date(byAdding: .minute, value: endMinute, to: targetDay)
    }

    public var jsonString: String? {
        guard let data = try? JSONEncoder.strut.encode(self) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    public static func fromJSON(_ json: String?) -> QuietHours? {
        guard let json, !json.isEmpty, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder.strut.decode(QuietHours.self, from: data)
    }
}

// MARK: - Stadeum Contract Envelopes

/// One alert entry returned by `stadeum/alerts/pull`.
public struct AlertEnvelope: Codable, Sendable, Equatable, Identifiable {
    public let alertId: String
    public let seq: Int
    public let sourceId: String
    public let system: String
    public let severity: AlertSeverity
    public let title: String
    public let summary: String
    public let detailsJSON: String?
    public let tags: [String]
    public let dedupeKey: String?
    public let state: String
    public let escalationLevel: Int
    public let createdAt: String
    public let nextEscalationAt: String?
    public let resolvedAt: String?

    public var id: String { alertId }

    enum CodingKeys: String, CodingKey {
        case alertId = "alert_id"
        case seq
        case sourceId = "source_id"
        case system
        case severity
        case title
        case summary
        case detailsJSON = "details_json"
        case tags
        case dedupeKey = "dedupe_key"
        case state
        case escalationLevel = "escalation_level"
        case createdAt = "created_at"
        case nextEscalationAt = "next_escalation_at"
        case resolvedAt = "resolved_at"
    }

    public init(
        alertId: String,
        seq: Int,
        sourceId: String,
        system: String,
        severity: AlertSeverity,
        title: String,
        summary: String,
        detailsJSON: String? = nil,
        tags: [String] = [],
        dedupeKey: String? = nil,
        state: String = "open",
        escalationLevel: Int = 0,
        createdAt: String,
        nextEscalationAt: String? = nil,
        resolvedAt: String? = nil
    ) {
        self.alertId = alertId
        self.seq = seq
        self.sourceId = sourceId
        self.system = system
        self.severity = severity
        self.title = title
        self.summary = summary
        self.detailsJSON = detailsJSON
        self.tags = tags
        self.dedupeKey = dedupeKey
        self.state = state
        self.escalationLevel = escalationLevel
        self.createdAt = createdAt
        self.nextEscalationAt = nextEscalationAt
        self.resolvedAt = resolvedAt
    }
}

/// Response from `stadeum/alerts/pull`.
public struct AlertPullResult: Codable, Sendable, Equatable {
    public let cursor: Int
    public let alerts: [AlertEnvelope]
    public let hasMore: Bool
    public let actor: String?

    enum CodingKeys: String, CodingKey {
        case cursor
        case alerts
        case hasMore = "has_more"
        case actor
    }

    public init(cursor: Int, alerts: [AlertEnvelope], hasMore: Bool, actor: String? = nil) {
        self.cursor = cursor
        self.alerts = alerts
        self.hasMore = hasMore
        self.actor = actor
    }
}

/// Request payload for `stadeum/alerts/respond`.
public struct AlertResponsePayload: Codable, Sendable, Equatable {
    public let alertId: String
    public let verdict: AlertVerdict
    public let reason: String?
    public let deferUntil: String?
    public let by: AlertResponder

    enum CodingKeys: String, CodingKey {
        case alertId = "alert_id"
        case verdict
        case reason
        case deferUntil = "defer_until"
        case by
    }

    public init(
        alertId: String,
        verdict: AlertVerdict,
        reason: String? = nil,
        deferUntil: String? = nil,
        by: AlertResponder = .agent
    ) {
        self.alertId = alertId
        self.verdict = verdict
        self.reason = reason
        self.deferUntil = deferUntil
        self.by = by
    }
}

/// Response from `stadeum/alerts/set-status`.
public struct MemberStatusResponse: Codable, Sendable, Equatable {
    public let actor: String
    public let state: UserAvailability
    public let note: String?
    public let until: String?
    public let updatedAt: String

    enum CodingKeys: String, CodingKey {
        case actor
        case state
        case note
        case until
        case updatedAt = "updated_at"
    }

    public init(actor: String, state: UserAvailability, note: String? = nil, until: String? = nil, updatedAt: String) {
        self.actor = actor
        self.state = state
        self.note = note
        self.until = until
        self.updatedAt = updatedAt
    }
}

/// Response from `stadeum/alerts/register-push`.
public struct PushWakeRegistrationResponse: Codable, Sendable, Equatable {
    public let actor: String
    public let token: String
    public let platform: String
    public let topic: String
    public let registeredAt: String
    public let unregistered: Bool

    enum CodingKeys: String, CodingKey {
        case actor
        case token
        case platform
        case topic
        case registeredAt = "registered_at"
        case unregistered
    }

    public init(
        actor: String,
        token: String,
        platform: String,
        topic: String,
        registeredAt: String,
        unregistered: Bool = false
    ) {
        self.actor = actor
        self.token = token
        self.platform = platform
        self.topic = topic
        self.registeredAt = registeredAt
        self.unregistered = unregistered
    }
}

// MARK: - Peel Personal Data Model (LadybugDB + Local Store)

/// Personal topic, system, or responsibility the user cares about.
/// LadybugDB node type: `AlertInterest` (key: `interest_id`).
public struct AlertInterest: Codable, Sendable, Equatable, Identifiable {
    public var interestId: String
    public var name: String
    public var systems: [String]
    public var tags: [String]
    public var minSeverity: AlertSeverity
    public var priority: AlertPriority
    public var instructions: String?
    public var enabled: Bool

    public var id: String { interestId }

    enum CodingKeys: String, CodingKey {
        case interestId = "interest_id"
        case name
        case systems
        case tags
        case minSeverity = "min_severity"
        case priority
        case instructions
        case enabled
    }

    public init(
        interestId: String = "int_\(UUID().uuidString.lowercased())",
        name: String,
        systems: [String] = [],
        tags: [String] = [],
        minSeverity: AlertSeverity = .warning,
        priority: AlertPriority = .normal,
        instructions: String? = nil,
        enabled: Bool = true
    ) {
        self.interestId = interestId
        self.name = name
        self.systems = systems
        self.tags = tags
        self.minSeverity = minSeverity
        self.priority = priority
        self.instructions = instructions
        self.enabled = enabled
    }

    /// Whether this interest matches an incoming `AlertEnvelope`.
    public func matches(_ alert: AlertEnvelope) -> Bool {
        guard enabled, alert.severity >= minSeverity else { return false }
        let normalizedSystems = Set(systems.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
        let normalizedTags = Set(tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
        let systemOK = normalizedSystems.isEmpty || normalizedSystems.contains(alert.system.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        let alertTags = Set(alert.tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let tagsOK = normalizedTags.isEmpty || !normalizedTags.isDisjoint(with: alertTags)
        return systemOK && tagsOK
    }
}

/// Agent-readable notification rules.
/// LadybugDB node type: `NotificationPreference` (key: `pref_id`).
public struct NotificationPreference: Codable, Sendable, Equatable, Identifiable {
    public var prefId: String
    /// `"global"`, `"stadeum:<url>"`, or `"interest:<id>"`.
    public var scope: String
    public var quietHours: QuietHours?
    public var allowCriticalOverride: Bool
    public var autoAckLowSeverity: Bool
    public var deliveryStyle: AlertDeliveryStyle
    public var digestWindowMin: Int?
    public var updatedAt: Date

    public var id: String { prefId }

    enum CodingKeys: String, CodingKey {
        case prefId = "pref_id"
        case scope
        case quietHours = "quiet_hours"
        case allowCriticalOverride = "allow_critical_override"
        case autoAckLowSeverity = "auto_ack_low_severity"
        case deliveryStyle = "delivery_style"
        case digestWindowMin = "digest_window_min"
        case updatedAt = "updated_at"
    }

    public init(
        prefId: String = "pref_global",
        scope: String = "global",
        quietHours: QuietHours? = nil,
        allowCriticalOverride: Bool = true,
        autoAckLowSeverity: Bool = false,
        deliveryStyle: AlertDeliveryStyle = .bannerAndSound,
        digestWindowMin: Int? = nil,
        updatedAt: Date = Date()
    ) {
        self.prefId = prefId
        self.scope = scope
        self.quietHours = quietHours
        self.allowCriticalOverride = allowCriticalOverride
        self.autoAckLowSeverity = autoAckLowSeverity
        self.deliveryStyle = deliveryStyle
        self.digestWindowMin = digestWindowMin
        self.updatedAt = updatedAt
    }

    public static let defaultGlobal = NotificationPreference()
}

/// The user's own canonical status on Peel, synced outward to chosen linked Stadeums.
/// LadybugDB node type: `UserStatus` (key: `status_id`, always `"self"`).
public struct UserStatus: Codable, Sendable, Equatable, Identifiable {
    public static let selfID = "self"
    public static let allStadeums = "all"

    public var statusId: String
    public var state: UserAvailability
    public var note: String?
    public var until: Date?
    /// List of linked Stadeum URLs or `["all"]`.
    public var advertiseTo: [String]
    public var updatedAt: Date

    public var id: String { statusId }

    enum CodingKeys: String, CodingKey {
        case statusId = "status_id"
        case state
        case note
        case until
        case advertiseTo = "advertise_to"
        case updatedAt = "updated_at"
    }

    public init(
        statusId: String = UserStatus.selfID,
        state: UserAvailability = .available,
        note: String? = nil,
        until: Date? = nil,
        advertiseTo: [String] = [UserStatus.allStadeums],
        updatedAt: Date = Date()
    ) {
        self.statusId = statusId
        self.state = state
        self.note = note
        self.until = until
        self.advertiseTo = advertiseTo
        self.updatedAt = updatedAt
    }

    /// Effective availability at `now` (falls back to `.available` once `until` has passed).
    public func effectiveState(at now: Date) -> UserAvailability {
        if let until, until <= now { return .available }
        return state
    }

    /// Whether this status should be advertised to `stadeumURL`.
    public func advertises(to stadeumURL: URL) -> Bool {
        let target = stadeumURL.absoluteString.lowercased()
        return advertiseTo.contains { entry in
            let normalized = entry.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return normalized == Self.allStadeums || normalized == target
        }
    }
}

/// Tracks pull progress and push-wake registration for each linked Stadeum box.
/// LadybugDB node type: `StadeumAlertCursor` (key: `stadeum_url`).
public struct StadeumAlertCursor: Codable, Sendable, Equatable, Identifiable {
    public var stadeumURL: String
    public var lastSeq: Int
    public var lastPulledAt: Date?
    public var pushRegisteredAt: Date?
    public var lastError: String?

    public var id: String { stadeumURL }

    enum CodingKeys: String, CodingKey {
        case stadeumURL = "stadeum_url"
        case lastSeq = "last_seq"
        case lastPulledAt = "last_pulled_at"
        case pushRegisteredAt = "push_registered_at"
        case lastError = "last_error"
    }

    public init(
        stadeumURL: String,
        lastSeq: Int = 0,
        lastPulledAt: Date? = nil,
        pushRegisteredAt: Date? = nil,
        lastError: String? = nil
    ) {
        self.stadeumURL = stadeumURL
        self.lastSeq = lastSeq
        self.lastPulledAt = lastPulledAt
        self.pushRegisteredAt = pushRegisteredAt
        self.lastError = lastError
    }
}

/// Local record of an alert pulled from a Stadeum, how Peel triaged it, and what the user did.
/// LadybugDB node type: `AlertInboxItem` (key: `inbox_id` = `stadeum_url:alert_id`).
public struct AlertInboxItem: Codable, Sendable, Equatable, Identifiable {
    public var inboxId: String
    public var stadeumURL: String
    public var alertId: String
    public var seq: Int
    public var system: String
    public var severity: AlertSeverity
    public var title: String
    public var summary: String
    public var receivedAt: Date
    public var triageVerdict: AlertVerdict
    public var triageReason: String
    public var surfacedToUser: Bool
    public var userState: AlertUserState
    public var responseSentAt: Date?
    public var matchedInterestIds: [String]

    public var id: String { inboxId }

    public static func makeID(stadeumURL: String, alertId: String) -> String {
        "\(stadeumURL):\(alertId)"
    }

    enum CodingKeys: String, CodingKey {
        case inboxId = "inbox_id"
        case stadeumURL = "stadeum_url"
        case alertId = "alert_id"
        case seq
        case system
        case severity
        case title
        case summary
        case receivedAt = "received_at"
        case triageVerdict = "triage_verdict"
        case triageReason = "triage_reason"
        case surfacedToUser = "surfaced_to_user"
        case userState = "user_state"
        case responseSentAt = "response_sent_at"
        case matchedInterestIds = "matched_interest_ids"
    }

    public init(
        stadeumURL: String,
        alertId: String,
        seq: Int,
        system: String,
        severity: AlertSeverity,
        title: String,
        summary: String,
        receivedAt: Date = Date(),
        triageVerdict: AlertVerdict,
        triageReason: String,
        surfacedToUser: Bool,
        userState: AlertUserState = .unread,
        responseSentAt: Date? = nil,
        matchedInterestIds: [String] = []
    ) {
        self.inboxId = Self.makeID(stadeumURL: stadeumURL, alertId: alertId)
        self.stadeumURL = stadeumURL
        self.alertId = alertId
        self.seq = seq
        self.system = system
        self.severity = severity
        self.title = title
        self.summary = summary
        self.receivedAt = receivedAt
        self.triageVerdict = triageVerdict
        self.triageReason = triageReason
        self.surfacedToUser = surfacedToUser
        self.userState = userState
        self.responseSentAt = responseSentAt
        self.matchedInterestIds = matchedInterestIds
    }
}

// MARK: - Deterministic Alert Triage Engine

/// Outcome of evaluating an incoming `AlertEnvelope` against personal interests,
/// notification preferences, and availability status.
public struct AlertTriageDecision: Sendable, Equatable {
    public let verdict: AlertVerdict
    public let reason: String
    public let shouldNotifyUser: Bool
    public let deliveryStyle: AlertDeliveryStyle
    public let deferUntil: Date?
    public let matchedInterestIds: [String]

    public init(
        verdict: AlertVerdict,
        reason: String,
        shouldNotifyUser: Bool,
        deliveryStyle: AlertDeliveryStyle,
        deferUntil: Date? = nil,
        matchedInterestIds: [String] = []
    ) {
        self.verdict = verdict
        self.reason = reason
        self.shouldNotifyUser = shouldNotifyUser
        self.deliveryStyle = deliveryStyle
        self.deferUntil = deferUntil
        self.matchedInterestIds = matchedInterestIds
    }
}

/// Evaluates an incoming Stadeum alert against the user's private `AlertInterest`s,
/// `NotificationPreference`s, and `UserStatus`.
public enum AlertTriageEngine {
    /// Resolves the most specific preference: `interest:<id>` > `stadeum:<url>` > `global` > default.
    public static func effectivePreference(
        from preferences: [NotificationPreference],
        stadeumURL: String,
        matchedInterests: [AlertInterest]
    ) -> NotificationPreference {
        // Prefer the highest-priority matched interest that has a scoped preference.
        let orderedInterests = matchedInterests.sorted { $0.priority > $1.priority }
        for interest in orderedInterests {
            if let match = preferences.first(where: { $0.scope == "interest:\(interest.interestId)" }) {
                return match
            }
        }
        let stadeumScope = "stadeum:\(stadeumURL)"
        if let match = preferences.first(where: { $0.scope.caseInsensitiveCompare(stadeumScope) == .orderedSame }) {
            return match
        }
        if let global = preferences.first(where: { $0.scope == "global" }) {
            return global
        }
        return .defaultGlobal
    }

    public static func evaluate(
        alert: AlertEnvelope,
        stadeumURL: String,
        interests: [AlertInterest],
        preferences: [NotificationPreference],
        status: UserStatus,
        now: Date = Date()
    ) -> AlertTriageDecision {
        let enabledInterests = interests.filter(\.enabled)
        let matched = enabledInterests.filter { $0.matches(alert) }
        let matchedIds = matched.map(\.interestId)

        // When the user has configured explicit alert interests and none match, tell Stadeum
        // immediately so the broadcaster can route to another responder without waiting for timeout.
        if !enabledInterests.isEmpty && matched.isEmpty {
            return AlertTriageDecision(
                verdict: .notRelevant,
                reason: "Alert from \(alert.system) (\(alert.severity.rawValue)) does not match configured alert interests.",
                shouldNotifyUser: false,
                deliveryStyle: .silent,
                matchedInterestIds: []
            )
        }

        let pref = effectivePreference(from: preferences, stadeumURL: stadeumURL, matchedInterests: matched)
        let highestInterestPriority = matched.map(\.priority).max() ?? .normal
        let availability = status.effectiveState(at: now)
        let inQuietHours = pref.quietHours?.isActive(at: now) == true
        let activeUntil = (status.until.map { $0 > now ? $0 : nil }) ?? nil

        // Out of office: escalate immediately so the team broadcaster moves to the next tier.
        if availability == .ooo {
            let noteSuffix = status.note.flatMap { $0.isEmpty ? nil : " (\($0))" } ?? ""
            return AlertTriageDecision(
                verdict: .escalate,
                reason: "User is Out of Office\(noteSuffix); escalating to next responder.",
                shouldNotifyUser: false,
                deliveryStyle: .silent,
                matchedInterestIds: matchedIds
            )
        }

        // Do Not Disturb or Quiet Hours: only critical alerts with allowCriticalOverride break through.
        if availability == .dnd || inQuietHours {
            if alert.severity == .critical && pref.allowCriticalOverride {
                let style: AlertDeliveryStyle = pref.deliveryStyle == .silent ? .bannerAndSound : pref.deliveryStyle
                return AlertTriageDecision(
                    verdict: .acknowledged,
                    reason: "Critical alert overrode \(availability == .dnd ? "Do Not Disturb" : "quiet hours").",
                    shouldNotifyUser: true,
                    deliveryStyle: style,
                    matchedInterestIds: matchedIds
                )
            }
            let quietEnd = inQuietHours ? pref.quietHours?.nextEnd(from: now) : nil
            let deferUntil = activeUntil ?? quietEnd
            return AlertTriageDecision(
                verdict: .deferred,
                reason: availability == .dnd
                    ? "User is in Do Not Disturb mode; deferring \(alert.severity.rawValue) alert."
                    : "User is in quiet hours; deferring \(alert.severity.rawValue) alert.",
                shouldNotifyUser: false,
                deliveryStyle: .silent,
                deferUntil: deferUntil,
                matchedInterestIds: matchedIds
            )
        }

        // Focus or Busy: interrupt only for high/critical alerts or critical-priority interests.
        if availability == .focus || availability == .busy {
            if alert.severity >= .high || highestInterestPriority == .critical {
                return AlertTriageDecision(
                    verdict: .acknowledged,
                    reason: "Surfaced \(alert.severity.rawValue) alert while user is in \(availability.displayName) mode.",
                    shouldNotifyUser: pref.deliveryStyle != .silent,
                    deliveryStyle: pref.deliveryStyle,
                    matchedInterestIds: matchedIds
                )
            }
            return AlertTriageDecision(
                verdict: .deferred,
                reason: "User is in \(availability.displayName) mode; deferring \(alert.severity.rawValue) alert.",
                shouldNotifyUser: false,
                deliveryStyle: .silent,
                deferUntil: activeUntil,
                matchedInterestIds: matchedIds
            )
        }

        // Available: honor auto-ack for low-severity (info) alerts.
        if alert.severity == .info && pref.autoAckLowSeverity {
            return AlertTriageDecision(
                verdict: .acknowledged,
                reason: "Auto-acknowledged low-severity info alert per user preference.",
                shouldNotifyUser: false,
                deliveryStyle: .silent,
                matchedInterestIds: matchedIds
            )
        }

        let matchedNames = matched.map(\.name).joined(separator: ", ")
        let reason = matchedNames.isEmpty
            ? "Surfaced \(alert.severity.rawValue) alert from \(alert.system)."
            : "Matched interest(s) [\(matchedNames)]; surfaced \(alert.severity.rawValue) alert."
        return AlertTriageDecision(
            verdict: .acknowledged,
            reason: reason,
            shouldNotifyUser: pref.deliveryStyle != .silent,
            deliveryStyle: pref.deliveryStyle,
            matchedInterestIds: matchedIds
        )
    }
}
