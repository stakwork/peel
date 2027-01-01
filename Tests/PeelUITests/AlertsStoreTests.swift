import Foundation
import PeelPush
import Testing
@testable import PeelCore
@testable import PeelUI

/// Unit tests for `AlertsStore` (UI state for alert interests, notification
/// preferences, status advertisement, pull-and-triage, push-wake handling, and inbox actions).
@MainActor
struct AlertsStoreTests {
    actor FakeTransport: BoxAlertsTransport {
        var alerts: [AlertEnvelope] = []
        var responses: [AlertResponsePayload] = []
        var statuses: [(url: String, state: UserAvailability, note: String?)] = []
        var registeredPush: [(url: String, token: String, platform: String, topic: String, unregister: Bool)] = []
        var pullCount = 0
        var failPushRegistration = false

        func setAlerts(_ list: [AlertEnvelope]) { alerts = list }
        func setFailPushRegistration(_ fail: Bool) { failPushRegistration = fail }

        func pullAlerts(_ link: BoxLink, since: Int, limit: Int, recordDelivery: Bool) async throws -> AlertPullResult {
            pullCount += 1
            let new = alerts.filter { $0.seq > since }
            return AlertPullResult(cursor: new.last?.seq ?? since, alerts: new, hasMore: false, actor: link.actor)
        }

        func respondToAlert(_ link: BoxLink, payload: AlertResponsePayload) async throws -> String {
            responses.append(payload)
            return "acknowledged"
        }

        func setMemberStatus(
            _ link: BoxLink,
            state: UserAvailability,
            note: String?,
            until: Date?,
            sourceDevice: String?
        ) async throws -> MemberStatusResponse {
            statuses.append((link.url.absoluteString, state, note))
            return MemberStatusResponse(actor: link.actor, state: state, note: note, until: nil, updatedAt: "2026-12-29T23:00:00Z")
        }

        func registerPushDevice(
            _ link: BoxLink,
            token: String,
            platform: String,
            topic: String,
            unregister: Bool
        ) async throws -> PushWakeRegistrationResponse {
            if failPushRegistration {
                throw BoxAlertsError.unsupported(boxTitle: link.title)
            }
            registeredPush.append((link.url.absoluteString, token, platform, topic, unregister))
            return PushWakeRegistrationResponse(
                actor: link.actor,
                token: token,
                platform: platform,
                topic: topic,
                registeredAt: "2026-12-29T23:30:00Z",
                unregistered: unregister
            )
        }
    }

    private static func makeLink() -> BoxLink {
        let now = Date()
        return BoxLink(
            url: URL(string: "https://team.stadeum.ai")!,
            actor: "ada-123",
            name: "Ada",
            token: "strut-person.tok",
            exp: now.addingTimeInterval(3600),
            linkedAt: now,
            renewedAt: now
        )
    }

    @Test func interestCrudPreferenceUpdateAndStatusAdvertisement() async {
        let transport = FakeTransport()
        let store = AlertsStore(transport: transport)
        let link = Self.makeLink()

        store.addInterest(
            name: "Prod DB",
            systems: ["postgres-primary"],
            tags: ["prod", "db"],
            minSeverity: .high,
            priority: .critical
        )
        #expect(store.interests.count == 1)
        let id = store.interests[0].interestId

        store.toggleInterest(id: id)
        #expect(store.interests[0].enabled == false)
        store.toggleInterest(id: id)
        #expect(store.interests[0].enabled == true)

        let qh = QuietHours(enabled: true, startMinute: 22 * 60, endMinute: 7 * 60, timeZoneIdentifier: "UTC")
        store.saveGlobalPreference(
            deliveryStyle: .banner,
            allowCriticalOverride: true,
            autoAckLowSeverity: true,
            quietHours: qh
        )
        #expect(store.globalPreference.deliveryStyle == .banner)
        #expect(store.globalPreference.autoAckLowSeverity == true)
        #expect(store.globalPreference.quietHours?.enabled == true)

        await store.setStatus(
            state: .dnd,
            note: "In meeting",
            until: nil,
            advertiseTo: [UserStatus.allStadeums],
            links: [link],
            sourceDevice: "peel-mac"
        )
        #expect(store.userStatus.state == .dnd)
        #expect(store.statusSyncErrors.isEmpty)
        let sentStatuses = await transport.statuses
        #expect(sentStatuses.count == 1)
        #expect(sentStatuses[0].state == .dnd)
        #expect(sentStatuses[0].note == "In meeting")

        store.deleteInterest(id: id)
        #expect(store.interests.isEmpty)
    }

    @Test func pullTriageAndUserAcknowledgeFlow() async {
        let transport = FakeTransport()
        let store = AlertsStore(transport: transport)
        let link = Self.makeLink()

        store.addInterest(name: "Gateway", systems: ["gateway"], tags: [], minSeverity: .warning, priority: .high)
        await transport.setAlerts([
            AlertEnvelope(
                alertId: "alt_99",
                seq: 99,
                sourceId: "probes",
                system: "gateway",
                severity: .high,
                title: "High latency",
                summary: "p95 > 2s",
                tags: ["prod"],
                createdAt: "2026-12-29T23:00:00Z"
            ),
        ])

        await store.pullNow(links: [link])
        #expect(store.inbox.count == 1)
        #expect(store.unreadCount == 1)
        #expect(store.cursors.first?.lastSeq == 99)

        let item = store.inbox[0]
        await store.acknowledge(item, links: [link])
        #expect(store.inbox[0].userState == .acked)
        #expect(store.unreadCount == 0)

        let responses = await transport.responses
        #expect(responses.count == 2)
        #expect(responses[0].by == .agent)
        #expect(responses[1].by == .user)
        #expect(responses[1].verdict == .acknowledged)

        store.dismiss(store.inbox[0])
        #expect(store.inbox[0].userState == .dismissed)
    }

    @Test func pushRegistrationWakePullDeduplicationAndFallback() async {
        let transport = FakeTransport()
        let store = AlertsStore(transport: transport)
        let link = Self.makeLink()
        let registration = PushRegistration(
            token: String(repeating: "cd", count: 32),
            appID: "com.sphinx.peel",
            environment: .production
        )

        store.addInterest(name: "Gateway", systems: ["gateway"], tags: [], minSeverity: .warning, priority: .high)

        // Register push device
        await store.registerPushDevice(registration, platform: "ios", links: [link])
        #expect(store.pushRegistrationErrors.isEmpty)
        #expect(store.cursors.first?.pushRegisteredAt != nil)
        #expect(await transport.registeredPush.count == 1)

        // Push wake triggers immediate pull
        await transport.setAlerts([
            AlertEnvelope(
                alertId: "alt_wake_12",
                seq: 12,
                sourceId: "probes",
                system: "gateway",
                severity: .critical,
                title: "Gateway outage",
                summary: "503 across us-east",
                tags: ["prod"],
                createdAt: "2026-12-29T23:40:00Z"
            ),
        ])
        let wake = AlertPushWake(stadeumURL: "https://team.stadeum.ai/", seq: 12, severity: "critical")
        let pulled = await store.handlePushWake(wake, links: [link])
        #expect(pulled == true)
        #expect(store.inbox.count == 1)
        #expect(store.cursors.first?.lastSeq == 12)
        #expect(await transport.pullCount == 1)

        // Duplicate wake for seq <= 12 is deduplicated
        let dup = await store.handlePushWake(wake, links: [link])
        #expect(dup == false)
        #expect(await transport.pullCount == 1)

        // Push registration error records cleanly and does not block pull fallback
        await transport.setFailPushRegistration(true)
        await store.registerPushDevice(registration, platform: "ios", links: [link])
        #expect(store.pushRegistrationErrors[link.url.absoluteString] != nil)

        await transport.setAlerts([
            AlertEnvelope(
                alertId: "alt_fallback_13",
                seq: 13,
                sourceId: "probes",
                system: "gateway",
                severity: .high,
                title: "Fallback alert",
                summary: "Pulled without push",
                tags: ["prod"],
                createdAt: "2026-12-29T23:41:00Z"
            ),
        ])
        await store.pullNow(links: [link])
        #expect(store.cursors.first?.lastSeq == 13)
        #expect(store.inbox.contains(where: { $0.alertId == "alt_fallback_13" }))
    }
}
