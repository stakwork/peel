import Foundation
import Observation
import PeelCore
import PeelPush

/// Personal alert state shared by Peel Mac and Peel iPhone (`AppModel.alerts`):
/// - `AlertInterest`s (what systems/tags/severities the user cares about)
/// - `NotificationPreference`s (quiet hours, critical override, delivery style)
/// - `UserStatus` (availability advertised outward via `stadeum/alerts/set-status`)
/// - `StadeumAlertCursor`s (per-box pull progress)
/// - `AlertInboxItem`s (pulled alerts, triage verdict, and user ack/dismiss state)
///
/// Persists locally under the open profile's directory (`alerts-state.json`) so
/// Mac and iOS both retain state even when bundled Strut is not running, and
/// invokes optional sync hooks so Mac / Peel Home mirrors changes into LadybugDB.
@MainActor @Observable
public final class AlertsStore {
    public private(set) var interests: [AlertInterest] = []
    public private(set) var preferences: [NotificationPreference] = [.defaultGlobal]
    public private(set) var userStatus: UserStatus = UserStatus()
    public private(set) var cursors: [StadeumAlertCursor] = []
    public private(set) var inbox: [AlertInboxItem] = []

    public private(set) var isSyncing = false
    public var lastError: String?
    public private(set) var statusSyncErrors: [String: String] = [:]
    public private(set) var pushRegistrationErrors: [String: String] = [:]

    /// Optional hook called when local state changes so Mac / Peel Home can mirror
    /// writes into LadybugDB (`AlertGraphStore`).
    @ObservationIgnored public var onStateChanged: (@Sendable (Snapshot) async -> Void)?

    @ObservationIgnored private var transport: any BoxAlertsTransport
    @ObservationIgnored private var storageURL: URL?
    @ObservationIgnored private var nowProvider: @Sendable () -> Date

    public struct Snapshot: Codable, Sendable, Equatable {
        public var interests: [AlertInterest]
        public var preferences: [NotificationPreference]
        public var userStatus: UserStatus
        public var cursors: [StadeumAlertCursor]
        public var inbox: [AlertInboxItem]

        public init(
            interests: [AlertInterest] = [],
            preferences: [NotificationPreference] = [.defaultGlobal],
            userStatus: UserStatus = UserStatus(),
            cursors: [StadeumAlertCursor] = [],
            inbox: [AlertInboxItem] = []
        ) {
            self.interests = interests
            self.preferences = preferences.isEmpty ? [.defaultGlobal] : preferences
            self.userStatus = userStatus
            self.cursors = cursors
            self.inbox = inbox
        }
    }

    public init(
        transport: any BoxAlertsTransport = BoxAlertsClient(),
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.transport = transport
        self.nowProvider = nowProvider
    }

    public var globalPreference: NotificationPreference {
        preferences.first(where: { $0.scope == "global" }) ?? .defaultGlobal
    }

    public var unreadCount: Int {
        inbox.filter { $0.userState == .unread && $0.surfacedToUser }.count
    }

    // MARK: - Profile lifecycle

    public func open(_ profile: Profile) {
        let url = profile.directory.appendingPathComponent("alerts-state.json")
        storageURL = url
        lastError = nil
        statusSyncErrors = [:]
        pushRegistrationErrors = [:]
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(Snapshot.self, from: data) {
            interests = decoded.interests
            preferences = decoded.preferences.isEmpty ? [.defaultGlobal] : decoded.preferences
            userStatus = decoded.userStatus
            cursors = decoded.cursors
            inbox = decoded.inbox.sorted { $0.receivedAt > $1.receivedAt }
        } else {
            interests = []
            preferences = [.defaultGlobal]
            userStatus = UserStatus()
            cursors = []
            inbox = []
        }
    }

    public func close() {
        storageURL = nil
        interests = []
        preferences = [.defaultGlobal]
        userStatus = UserStatus()
        cursors = []
        inbox = []
        isSyncing = false
        lastError = nil
        statusSyncErrors = [:]
        pushRegistrationErrors = [:]
    }

    // MARK: - Interests

    public func addInterest(
        name: String,
        systems: [String],
        tags: [String],
        minSeverity: AlertSeverity,
        priority: AlertPriority,
        instructions: String? = nil
    ) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let interest = AlertInterest(
            name: trimmed,
            systems: Self.cleanList(systems),
            tags: Self.cleanList(tags),
            minSeverity: minSeverity,
            priority: priority,
            instructions: instructions?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            enabled: true
        )
        interests.append(interest)
        persistAndNotifyGraph()
    }

    public func toggleInterest(id: String) {
        guard let idx = interests.firstIndex(where: { $0.interestId == id }) else { return }
        interests[idx].enabled.toggle()
        persistAndNotifyGraph()
    }

    public func deleteInterest(id: String) {
        interests.removeAll { $0.interestId == id }
        persistAndNotifyGraph()
    }

    // MARK: - Notification Preferences

    public func saveGlobalPreference(
        deliveryStyle: AlertDeliveryStyle,
        allowCriticalOverride: Bool,
        autoAckLowSeverity: Bool,
        quietHours: QuietHours?,
        digestWindowMin: Int? = nil
    ) {
        let updated = NotificationPreference(
            prefId: "pref_global",
            scope: "global",
            quietHours: quietHours,
            allowCriticalOverride: allowCriticalOverride,
            autoAckLowSeverity: autoAckLowSeverity,
            deliveryStyle: deliveryStyle,
            digestWindowMin: digestWindowMin,
            updatedAt: nowProvider()
        )
        if let idx = preferences.firstIndex(where: { $0.scope == "global" }) {
            preferences[idx] = updated
        } else {
            preferences.insert(updated, at: 0)
        }
        persistAndNotifyGraph()
    }

    // MARK: - Status Advertisement

    public func setStatus(
        state: UserAvailability,
        note: String?,
        until: Date?,
        advertiseTo: [String],
        links: [BoxLink],
        sourceDevice: String
    ) async {
        let cleanNote = note?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let updated = UserStatus(
            statusId: UserStatus.selfID,
            state: state,
            note: cleanNote,
            until: until,
            advertiseTo: advertiseTo.isEmpty ? [UserStatus.allStadeums] : advertiseTo,
            updatedAt: nowProvider()
        )
        userStatus = updated
        statusSyncErrors = [:]
        persistAndNotifyGraph()

        for link in links where updated.advertises(to: link.url) {
            do {
                _ = try await transport.setMemberStatus(
                    link,
                    state: updated.state,
                    note: updated.note,
                    until: updated.until,
                    sourceDevice: sourceDevice
                )
            } catch {
                statusSyncErrors[link.url.absoluteString] = error.localizedDescription
            }
        }
    }

    // MARK: - Pull & Triage

    /// Pulls new alerts from all linked Stadeum boxes, evaluates each via `AlertTriageEngine`,
    /// posts structured verdicts to `stadeum/alerts/respond`, updates cursors and inbox, and
    /// surfaces local notifications via `notifier` when appropriate.
    public func pullNow(links: [BoxLink], notifier: Notifier? = nil) async {
        guard !isSyncing else { return }
        isSyncing = true
        lastError = nil
        defer { isSyncing = false }

        var errors: [String] = []
        for link in links {
            if let err = await pullLink(link, notifier: notifier).error {
                errors.append("\(link.title): \(err)")
            }
        }
        if !errors.isEmpty {
            lastError = errors.joined(separator: " ")
        }
        persistAndNotifyGraph()
    }

    // MARK: - Push Wake Registration & Handling

    /// Registers (or unregisters) this device's push-wake target on every linked Stadeum
    /// via `stadeum/alerts/register-push`, updating `StadeumAlertCursor.pushRegisteredAt`.
    /// Failures are recorded in `pushRegistrationErrors` without blocking pull fallback.
    public func registerPushDevice(
        _ registration: PushRegistration,
        platform: String = "ios",
        links: [BoxLink],
        unregister: Bool = false
    ) async {
        pushRegistrationErrors = [:]
        guard !links.isEmpty else { return }

        for link in links {
            let stadeumURL = link.url.absoluteString
            do {
                _ = try await transport.registerPushDevice(
                    link,
                    token: registration.token,
                    platform: platform,
                    topic: registration.appID,
                    unregister: unregister
                )
                var cursor = cursors.first(where: { $0.stadeumURL == stadeumURL }) ?? StadeumAlertCursor(stadeumURL: stadeumURL)
                cursor.pushRegisteredAt = unregister ? nil : nowProvider()
                upsertCursor(cursor)
            } catch {
                pushRegistrationErrors[stadeumURL] = error.localizedDescription
            }
        }
        persistAndNotifyGraph()
    }

    /// Handles a minimal push-wake signal (`stadeum.alert.wake`) by triggering an immediate
    /// cursor-deduplicated pull against the matching linked Stadeum box.
    /// Returns `true` when one or more new alerts were pulled.
    @discardableResult
    public func handlePushWake(
        _ wake: AlertPushWake,
        links: [BoxLink],
        notifier: Notifier? = nil
    ) async -> Bool {
        let targetKey = AlertPushWake.normalizedURLString(wake.stadeumURL)
        guard let link = links.first(where: {
            AlertPushWake.normalizedURLString($0.url.absoluteString) == targetKey
        }) else {
            return false
        }

        let stadeumURL = link.url.absoluteString
        let currentSeq = cursors.first(where: { $0.stadeumURL == stadeumURL })?.lastSeq ?? 0
        if currentSeq >= wake.seq {
            return false
        }

        guard !isSyncing else { return false }
        isSyncing = true
        lastError = nil
        defer { isSyncing = false }

        // Re-check cursor after acquiring sync guard in case a concurrent pull finished first.
        let freshSeq = cursors.first(where: { $0.stadeumURL == stadeumURL })?.lastSeq ?? 0
        if freshSeq >= wake.seq {
            return false
        }

        let outcome = await pullLink(link, notifier: notifier)
        if let err = outcome.error {
            lastError = "\(link.title): \(err)"
        }
        persistAndNotifyGraph()
        return outcome.pulledCount > 0
    }

    private func pullLink(_ link: BoxLink, notifier: Notifier?) async -> (pulledCount: Int, error: String?) {
        let stadeumURL = link.url.absoluteString
        var cursor = cursors.first(where: { $0.stadeumURL == stadeumURL }) ?? StadeumAlertCursor(stadeumURL: stadeumURL)

        do {
            let result = try await transport.pullAlerts(
                link,
                since: cursor.lastSeq,
                limit: 50,
                recordDelivery: true
            )
            let now = nowProvider()
            for alert in result.alerts {
                let decision = AlertTriageEngine.evaluate(
                    alert: alert,
                    stadeumURL: stadeumURL,
                    interests: interests,
                    preferences: preferences,
                    status: userStatus,
                    now: now
                )
                var item = AlertInboxItem(
                    stadeumURL: stadeumURL,
                    alertId: alert.alertId,
                    seq: alert.seq,
                    system: alert.system,
                    severity: alert.severity,
                    title: alert.title,
                    summary: alert.summary,
                    receivedAt: now,
                    triageVerdict: decision.verdict,
                    triageReason: decision.reason,
                    surfacedToUser: decision.shouldNotifyUser,
                    userState: decision.shouldNotifyUser ? .unread : .read,
                    responseSentAt: nil,
                    matchedInterestIds: decision.matchedInterestIds
                )
                let payload = AlertResponsePayload(
                    alertId: alert.alertId,
                    verdict: decision.verdict,
                    reason: decision.reason,
                    deferUntil: decision.deferUntil.map(Self.isoString),
                    by: .agent
                )
                if (try? await transport.respondToAlert(link, payload: payload)) != nil {
                    item.responseSentAt = nowProvider()
                }
                upsertInbox(item)
                if decision.shouldNotifyUser {
                    notifier?.alertReceived(item, deliveryStyle: decision.deliveryStyle)
                }
            }
            cursor.lastSeq = max(cursor.lastSeq, result.cursor)
            cursor.lastPulledAt = nowProvider()
            cursor.lastError = nil
            upsertCursor(cursor)
            return (result.alerts.count, nil)
        } catch {
            cursor.lastError = error.localizedDescription
            upsertCursor(cursor)
            return (0, error.localizedDescription)
        }
    }

    // MARK: - Inbox Actions

    public func acknowledge(_ item: AlertInboxItem, links: [BoxLink]) async {
        if let idx = inbox.firstIndex(where: { $0.inboxId == item.inboxId }) {
            inbox[idx].userState = .acked
            inbox[idx].triageVerdict = .acknowledged
        }
        if let link = links.first(where: { $0.url.absoluteString == item.stadeumURL }) {
            let payload = AlertResponsePayload(
                alertId: item.alertId,
                verdict: .acknowledged,
                reason: "Acknowledged by user in Peel.",
                by: .user
            )
            if (try? await transport.respondToAlert(link, payload: payload)) != nil,
               let idx = inbox.firstIndex(where: { $0.inboxId == item.inboxId }) {
                inbox[idx].responseSentAt = nowProvider()
            }
        }
        persistAndNotifyGraph()
    }

    public func dismiss(_ item: AlertInboxItem) {
        if let idx = inbox.firstIndex(where: { $0.inboxId == item.inboxId }) {
            inbox[idx].userState = .dismissed
        }
        persistAndNotifyGraph()
    }

    // MARK: - Helpers

    private func upsertInbox(_ item: AlertInboxItem) {
        if let idx = inbox.firstIndex(where: { $0.inboxId == item.inboxId }) {
            inbox[idx] = item
        } else {
            inbox.insert(item, at: 0)
        }
        inbox.sort { $0.receivedAt > $1.receivedAt }
    }

    private func upsertCursor(_ cursor: StadeumAlertCursor) {
        if let idx = cursors.firstIndex(where: { $0.stadeumURL == cursor.stadeumURL }) {
            cursors[idx] = cursor
        } else {
            cursors.append(cursor)
        }
    }

    private func persistAndNotifyGraph() {
        let snapshot = Snapshot(
            interests: interests,
            preferences: preferences,
            userStatus: userStatus,
            cursors: cursors,
            inbox: inbox
        )
        if let storageURL, let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: storageURL, options: .atomic)
        }
        if let hook = onStateChanged {
            Task { await hook(snapshot) }
        }
    }

    private static func cleanList(_ items: [String]) -> [String] {
        items.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private static func isoString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}
