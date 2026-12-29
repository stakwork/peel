import Foundation
import PeelCore

// BoxLink-authenticated pull sync loop and status advertisement coordinator
// for Peel's personal alert system (Alert System plan, Work Item 3).
//
// Execution placement (per plan decision `d3: a`):
// - When Peel Home is configured and active (`mode == .peelHomeManaged`), the
//   scheduled `peel-alert-triage` automation on Peel Home runs the background
//   pull-and-triage loop, and local Mac/iPhone skips duplicate background polls.
// - When Peel Home is not set up (`mode == .local`), this coordinator runs the
//   pull loop locally on Mac/iPhone using `BoxLink.token`.

/// Where background alert polling runs.
public enum AlertSyncMode: Sendable, Equatable {
    /// Local Mac/iPhone runs the pull-and-triage loop directly.
    case local
    /// Peel Home owns background polling; local device only pulls on explicit user refresh.
    case peelHomeManaged
}

/// Summary of one pull cycle for a single linked Stadeum box.
public struct AlertPullCycleSummary: Sendable, Equatable {
    public let stadeumURL: String
    public let pulledCount: Int
    public let surfacedCount: Int
    public let newCursor: Int
    public let error: String?

    public init(stadeumURL: String, pulledCount: Int, surfacedCount: Int, newCursor: Int, error: String? = nil) {
        self.stadeumURL = stadeumURL
        self.pulledCount = pulledCount
        self.surfacedCount = surfacedCount
        self.newCursor = newCursor
        self.error = error
    }
}

/// Result of advertising `UserStatus` across linked Stadeums.
public struct StatusAdvertisementResult: Sendable, Equatable {
    public let succeededURLs: [String]
    public let failedByURL: [String: String]

    public init(succeededURLs: [String] = [], failedByURL: [String: String] = [:]) {
        self.succeededURLs = succeededURLs
        self.failedByURL = failedByURL
    }
}

/// Coordinates `BoxLink`-authenticated alert pulling, deterministic triage,
/// LadybugDB persistence (`AlertGraphStore`), `stadeum/alerts/respond` replies,
/// and `stadeum/alerts/set-status` advertisement.
public actor AlertSyncCoordinator {
    public typealias NotifyHandler = @Sendable (AlertInboxItem, AlertDeliveryStyle) async -> Void
    public typealias LinksProvider = @Sendable () async -> [BoxLink]

    private let store: AlertGraphStore
    private let transport: any BoxAlertsTransport
    private let onNotify: NotifyHandler?
    private let nowProvider: @Sendable () -> Date

    private var mode: AlertSyncMode
    private var pollTask: Task<Void, Never>?
    private var schemasEnsured = false

    /// Max pages fetched from one box in a single sync cycle.
    private static let maxPagesPerCycle = 10
    private static let defaultPageLimit = 50

    public init(
        store: AlertGraphStore,
        transport: any BoxAlertsTransport = BoxAlertsClient(),
        mode: AlertSyncMode = .local,
        onNotify: NotifyHandler? = nil,
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store
        self.transport = transport
        self.mode = mode
        self.onNotify = onNotify
        self.nowProvider = nowProvider
    }

    public func setMode(_ newMode: AlertSyncMode) {
        mode = newMode
    }

    public func currentMode() -> AlertSyncMode {
        mode
    }

    /// Starts the periodic pull loop. When `mode == .peelHomeManaged`, ticks are no-ops
    /// so Peel Home owns background polling without duplicate responses.
    public func startLoop(
        interval: Duration = .seconds(60),
        linksProvider: @escaping LinksProvider
    ) {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                if let self {
                    let current = await self.currentMode()
                    if current == .local {
                        let links = await linksProvider()
                        _ = await self.pullAll(links: links, force: false)
                    }
                }
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    break
                }
            }
        }
    }

    public func stopLoop() {
        pollTask?.cancel()
        pollTask = nil
    }

    /// Pulls and triages new alerts for every linked Stadeum box.
    /// If `mode == .peelHomeManaged` and `force == false`, returns immediately with no pulls.
    @discardableResult
    public func pullAll(links: [BoxLink], force: Bool = false) async -> [AlertPullCycleSummary] {
        if mode == .peelHomeManaged && !force {
            return []
        }
        guard !links.isEmpty else { return [] }

        do {
            try await ensureSchemasIfNeeded()
        } catch {
            return links.map {
                AlertPullCycleSummary(
                    stadeumURL: $0.url.absoluteString,
                    pulledCount: 0,
                    surfacedCount: 0,
                    newCursor: 0,
                    error: "Failed to prepare alert graph schemas: \(error.localizedDescription)"
                )
            }
        }

        let interests = (try? await store.listInterests()) ?? []
        let preferences = (try? await store.listPreferences()) ?? []
        let status = (try? await store.getUserStatus()) ?? UserStatus()

        var summaries: [AlertPullCycleSummary] = []
        for link in links {
            let summary = await pullOne(
                link: link,
                interests: interests,
                preferences: preferences,
                status: status
            )
            summaries.append(summary)
        }
        return summaries
    }

    /// Pulls new alerts from one linked Stadeum box, triages each, writes to LadybugDB,
    /// posts `AlertResponse` back to Stadeum, and advances `StadeumAlertCursor`.
    public func pullOne(
        link: BoxLink,
        interests: [AlertInterest],
        preferences: [NotificationPreference],
        status: UserStatus
    ) async -> AlertPullCycleSummary {
        let stadeumURL = link.url.absoluteString
        var cursor = (try? await store.getCursor(stadeumURL: stadeumURL)) ?? StadeumAlertCursor(stadeumURL: stadeumURL)
        var totalPulled = 0
        var totalSurfaced = 0

        // Ensure cursor node exists before inbox items link FROM_CURSOR to it.
        _ = try? await store.upsertCursor(cursor)

        for _ in 0..<Self.maxPagesPerCycle {
            let pullResult: AlertPullResult
            do {
                pullResult = try await transport.pullAlerts(
                    link,
                    since: cursor.lastSeq,
                    limit: Self.defaultPageLimit,
                    recordDelivery: true
                )
            } catch {
                let errText = error.localizedDescription
                cursor.lastError = errText
                _ = try? await store.upsertCursor(cursor)
                return AlertPullCycleSummary(
                    stadeumURL: stadeumURL,
                    pulledCount: totalPulled,
                    surfacedCount: totalSurfaced,
                    newCursor: cursor.lastSeq,
                    error: errText
                )
            }

            let now = nowProvider()
            for alert in pullResult.alerts {
                let decision = AlertTriageEngine.evaluate(
                    alert: alert,
                    stadeumURL: stadeumURL,
                    interests: interests,
                    preferences: preferences,
                    status: status,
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

                _ = try? await store.upsertInboxItem(item)
                totalPulled += 1

                if decision.shouldNotifyUser {
                    totalSurfaced += 1
                    await onNotify?(item, decision.deliveryStyle)
                }
            }

            cursor.lastSeq = max(cursor.lastSeq, pullResult.cursor)
            cursor.lastPulledAt = nowProvider()
            cursor.lastError = nil
            _ = try? await store.upsertCursor(cursor)

            if !pullResult.hasMore || pullResult.alerts.isEmpty {
                break
            }
        }

        return AlertPullCycleSummary(
            stadeumURL: stadeumURL,
            pulledCount: totalPulled,
            surfacedCount: totalSurfaced,
            newCursor: cursor.lastSeq,
            error: nil
        )
    }

    /// Saves `UserStatus` in LadybugDB and advertises it to every linked Stadeum
    /// matched by `status.advertiseTo` via `stadeum/alerts/set-status`.
    public func advertiseStatus(
        _ status: UserStatus,
        links: [BoxLink],
        sourceDevice: String
    ) async throws -> StatusAdvertisementResult {
        try await ensureSchemasIfNeeded()
        _ = try await store.upsertUserStatus(status)

        var succeeded: [String] = []
        var failed: [String: String] = [:]

        for link in links where status.advertises(to: link.url) {
            do {
                _ = try await transport.setMemberStatus(
                    link,
                    state: status.state,
                    note: status.note,
                    until: status.until,
                    sourceDevice: sourceDevice
                )
                succeeded.append(link.url.absoluteString)
            } catch {
                failed[link.url.absoluteString] = error.localizedDescription
            }
        }
        return StatusAdvertisementResult(succeededURLs: succeeded, failedByURL: failed)
    }

    /// Marks an `AlertInboxItem` as acknowledged by the user and sends a `by: .user`
    /// acknowledgement to `stadeum/alerts/respond`.
    public func acknowledgeInboxItem(_ item: AlertInboxItem, link: BoxLink) async throws {
        try await ensureSchemasIfNeeded()
        let payload = AlertResponsePayload(
            alertId: item.alertId,
            verdict: .acknowledged,
            reason: "Acknowledged by user in Peel.",
            by: .user
        )
        _ = try await transport.respondToAlert(link, payload: payload)
        try await store.updateInboxUserState(
            inboxId: item.inboxId,
            userState: .acked,
            responseSentAt: nowProvider()
        )
    }

    private func ensureSchemasIfNeeded() async throws {
        guard !schemasEnsured else { return }
        try await store.ensureSchemas()
        schemasEnsured = true
    }

    private static func isoString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}
