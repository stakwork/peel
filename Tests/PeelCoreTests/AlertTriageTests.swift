import Foundation
import Testing
@testable import PeelCore

/// Unit tests for Peel's personal alert data model, quiet hours, delivery style
/// mapping, deterministic triage engine, and Stadeum alert contract decoding.
struct AlertTriageTests {
    private static let stadeumURL = "https://team.stadeum.ai"

    private static func makeAlert(
        id: String = "alt_01",
        seq: Int = 1,
        system: String = "mothership-gateway",
        severity: AlertSeverity = .high,
        tags: [String] = ["prod", "gateway"],
        title: String = "Gateway error rate above 5%",
        summary: String = "5xx rate reached 7.2% over the last 3 minutes."
    ) -> AlertEnvelope {
        AlertEnvelope(
            alertId: id,
            seq: seq,
            sourceId: "devops-probes",
            system: system,
            severity: severity,
            title: title,
            summary: summary,
            tags: tags,
            createdAt: "2026-12-29T22:40:00Z"
        )
    }

    private static func utcDate(year: Int = 2026, month: Int = 12, day: Int = 29, hour: Int, minute: Int = 0) -> Date {
        var comps = DateComponents()
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.timeZone = TimeZone(identifier: "UTC")
        return Calendar(identifier: .gregorian).date(from: comps)!
    }

    @Test func severityOrderingAndDeliveryStyleMapping() {
        #expect(AlertSeverity.info < .warning)
        #expect(AlertSeverity.warning < .high)
        #expect(AlertSeverity.high < .critical)

        for style in AlertDeliveryStyle.allCases {
            #expect(AlertDeliveryStyle(policyStyle: style.policyStyle) == style)
        }
        #expect(AlertDeliveryStyle.silent.policyStyle == .none)
        #expect(AlertDeliveryStyle.bannerAndSound.policyStyle == .bannerAndSound)
    }

    @Test func quietHoursHandlesOvernightAndDaytimeWindows() {
        let overnight = QuietHours(enabled: true, startMinute: 22 * 60, endMinute: 7 * 60, timeZoneIdentifier: "UTC")
        #expect(overnight.isActive(at: Self.utcDate(hour: 23, minute: 30)))
        #expect(overnight.isActive(at: Self.utcDate(hour: 3, minute: 15)))
        #expect(!overnight.isActive(at: Self.utcDate(hour: 12, minute: 0)))
        #expect(!overnight.isActive(at: Self.utcDate(hour: 7, minute: 0)))

        let daytime = QuietHours(enabled: true, startMinute: 13 * 60, endMinute: 15 * 60, timeZoneIdentifier: "UTC")
        #expect(daytime.isActive(at: Self.utcDate(hour: 14, minute: 0)))
        #expect(!daytime.isActive(at: Self.utcDate(hour: 15, minute: 0)))
        #expect(daytime.nextEnd(from: Self.utcDate(hour: 14, minute: 0)) == Self.utcDate(hour: 15, minute: 0))
    }

    @Test func nonMatchingInterestReturnsNotRelevantImmediately() {
        let interest = AlertInterest(
            interestId: "int_billing",
            name: "Billing",
            systems: ["payments-api"],
            tags: ["billing"],
            minSeverity: .warning,
            priority: .high
        )
        let decision = AlertTriageEngine.evaluate(
            alert: Self.makeAlert(system: "mothership-gateway", severity: .critical, tags: ["prod"]),
            stadeumURL: Self.stadeumURL,
            interests: [interest],
            preferences: [.defaultGlobal],
            status: UserStatus(state: .available)
        )
        #expect(decision.verdict == .notRelevant)
        #expect(!decision.shouldNotifyUser)
        #expect(decision.matchedInterestIds.isEmpty)
    }

    @Test func matchingInterestAvailableSurfacesAlert() {
        let interest = AlertInterest(
            interestId: "int_gateway",
            name: "Gateway",
            systems: ["mothership-gateway"],
            tags: ["prod"],
            minSeverity: .warning,
            priority: .high
        )
        let decision = AlertTriageEngine.evaluate(
            alert: Self.makeAlert(severity: .high),
            stadeumURL: Self.stadeumURL,
            interests: [interest],
            preferences: [.defaultGlobal],
            status: UserStatus(state: .available)
        )
        #expect(decision.verdict == .acknowledged)
        #expect(decision.shouldNotifyUser)
        #expect(decision.deliveryStyle == .bannerAndSound)
        #expect(decision.matchedInterestIds == ["int_gateway"])
    }

    @Test func outOfOfficeEscalatesImmediately() {
        let interest = AlertInterest(interestId: "int_all", name: "All", minSeverity: .info)
        let decision = AlertTriageEngine.evaluate(
            alert: Self.makeAlert(severity: .critical),
            stadeumURL: Self.stadeumURL,
            interests: [interest],
            preferences: [.defaultGlobal],
            status: UserStatus(state: .ooo, note: "On vacation")
        )
        #expect(decision.verdict == .escalate)
        #expect(!decision.shouldNotifyUser)
        #expect(decision.reason.contains("Out of Office"))
    }

    @Test func dndAndQuietHoursDeferNonCriticalAndAllowCriticalOverride() {
        let interest = AlertInterest(interestId: "int_all", name: "All", minSeverity: .info)
        let quiet = QuietHours(enabled: true, startMinute: 22 * 60, endMinute: 7 * 60, timeZoneIdentifier: "UTC")
        let pref = NotificationPreference(
            quietHours: quiet,
            allowCriticalOverride: true,
            autoAckLowSeverity: false,
            deliveryStyle: .bannerAndSound
        )

        // High alert during quiet hours -> deferred
        let highDecision = AlertTriageEngine.evaluate(
            alert: Self.makeAlert(severity: .high),
            stadeumURL: Self.stadeumURL,
            interests: [interest],
            preferences: [pref],
            status: UserStatus(state: .available),
            now: Self.utcDate(hour: 23, minute: 0)
        )
        #expect(highDecision.verdict == .deferred)
        #expect(!highDecision.shouldNotifyUser)
        #expect(highDecision.deferUntil != nil)

        // Critical alert during quiet hours with allowCriticalOverride -> surfaces
        let criticalDecision = AlertTriageEngine.evaluate(
            alert: Self.makeAlert(severity: .critical),
            stadeumURL: Self.stadeumURL,
            interests: [interest],
            preferences: [pref],
            status: UserStatus(state: .dnd),
            now: Self.utcDate(hour: 23, minute: 0)
        )
        #expect(criticalDecision.verdict == .acknowledged)
        #expect(criticalDecision.shouldNotifyUser)
    }

    @Test func focusDefersWarningButSurfacesHigh() {
        let interest = AlertInterest(interestId: "int_all", name: "All", minSeverity: .info)
        let warningDecision = AlertTriageEngine.evaluate(
            alert: Self.makeAlert(severity: .warning),
            stadeumURL: Self.stadeumURL,
            interests: [interest],
            preferences: [.defaultGlobal],
            status: UserStatus(state: .focus)
        )
        #expect(warningDecision.verdict == .deferred)
        #expect(!warningDecision.shouldNotifyUser)

        let highDecision = AlertTriageEngine.evaluate(
            alert: Self.makeAlert(severity: .high),
            stadeumURL: Self.stadeumURL,
            interests: [interest],
            preferences: [.defaultGlobal],
            status: UserStatus(state: .focus)
        )
        #expect(highDecision.verdict == .acknowledged)
        #expect(highDecision.shouldNotifyUser)
    }

    @Test func autoAckLowSeverityHandlesInfoSilently() {
        let interest = AlertInterest(interestId: "int_all", name: "All", minSeverity: .info)
        let pref = NotificationPreference(autoAckLowSeverity: true, deliveryStyle: .bannerAndSound)
        let decision = AlertTriageEngine.evaluate(
            alert: Self.makeAlert(severity: .info),
            stadeumURL: Self.stadeumURL,
            interests: [interest],
            preferences: [pref],
            status: UserStatus(state: .available)
        )
        #expect(decision.verdict == .acknowledged)
        #expect(!decision.shouldNotifyUser)
    }

    @Test func expiredUserStatusFallsBackToAvailable() {
        let now = Self.utcDate(hour: 16, minute: 0)
        let expired = UserStatus(state: .ooo, until: Self.utcDate(hour: 15, minute: 0))
        #expect(expired.effectiveState(at: now) == .available)
    }

    @Test func alertPullResultDecodesStadeumContract() throws {
        let json = """
        {
          "actor": "ada-123",
          "cursor": 42,
          "has_more": false,
          "alerts": [
            {
              "alert_id": "alt_01J",
              "seq": 42,
              "source_id": "devops-probes",
              "system": "mothership-gateway",
              "severity": "high",
              "title": "Gateway error rate above 5%",
              "summary": "5xx rate reached 7.2%",
              "tags": ["prod", "gateway"],
              "dedupe_key": "mothership-gateway:5xx-spike",
              "state": "open",
              "escalation_level": 0,
              "created_at": "2026-12-29T22:40:00Z",
              "next_escalation_at": "2026-12-29T22:45:00Z"
            }
          ]
        }
        """
        let result = try JSONDecoder.strut.decode(AlertPullResult.self, from: Data(json.utf8))
        #expect(result.cursor == 42)
        #expect(result.hasMore == false)
        #expect(result.actor == "ada-123")
        #expect(result.alerts.count == 1)
        #expect(result.alerts[0].alertId == "alt_01J")
        #expect(result.alerts[0].severity == .high)
        #expect(result.alerts[0].tags == ["prod", "gateway"])
    }
}
