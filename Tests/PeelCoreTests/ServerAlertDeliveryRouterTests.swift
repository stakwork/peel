import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport

@Suite("Server alert delivery router and delivered_via persistence")
struct ServerAlertDeliveryRouterTests {
    private static func utcCalendar() -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private static func utcDate(hour: Int, minute: Int) -> Date {
        let cal = utcCalendar()
        var comps = DateComponents()
        comps.year = 2026
        comps.month = 12
        comps.day = 19
        comps.hour = hour
        comps.minute = minute
        comps.second = 0
        return cal.date(from: comps)!
    }

    private static func sampleEvent(
        id: String = "msg_1",
        verdict: ServerEventVerdict = .alert,
        severity: String = "normal",
        title: String = "Prod deploy waiting",
        summary: String? = "stakwork/strut#1430 passed checks."
    ) -> ServerEvent {
        ServerEvent(
            origin: "https://strut.stakwork.stadeum.ai",
            id: id,
            dedupeKey: "proposal:prop_1",
            seq: 10,
            kind: "proposal",
            severity: severity,
            title: title,
            summary: summary,
            rawJSON: #"{"id":"msg_1","seq":10}"#,
            receivedAt: Date(timeIntervalSince1970: 1_766_100_000),
            verdict: verdict
        )
    }

    @Test("Mode overrides: muted suppresses everything, all promotes silent, agent follows verdict")
    func modeOverrides() {
        let cal = Self.utcCalendar()
        let noon = Self.utcDate(hour: 12, minute: 0)
        let global = GlobalServerAlertPreferences.default

        // Muted suppresses even urgent verdicts.
        let urgentEvent = Self.sampleEvent(verdict: .urgent, severity: "urgent")
        let muted = ServerAlertDeliveryRouter.resolve(
            event: urgentEvent,
            globalPrefs: global,
            serverPrefs: PerServerAlertPreferences(enabled: true, mode: .muted),
            serverTitle: "Stakwork",
            now: noon,
            calendar: cal
        )
        #expect(muted.channel == .silent)
        #expect(muted.deliveredVia == "silent")
        #expect(!muted.postsNotification)
        #expect(!muted.speaksAloud)

        // Disabled server behaves as muted even if mode is `.all`.
        let disabled = ServerAlertDeliveryRouter.resolve(
            event: urgentEvent,
            globalPrefs: global,
            serverPrefs: PerServerAlertPreferences(enabled: false, mode: .all),
            serverTitle: "Stakwork",
            now: noon,
            calendar: cal
        )
        #expect(disabled.channel == .silent)

        // Mode `.all` promotes agent-filtered `.silent` events to `.alert` (banner).
        let silentEvent = Self.sampleEvent(verdict: .silent, severity: "normal")
        let allMode = ServerAlertDeliveryRouter.resolve(
            event: silentEvent,
            globalPrefs: global,
            serverPrefs: PerServerAlertPreferences(enabled: true, mode: .all),
            serverTitle: "Stakwork",
            now: noon,
            calendar: cal
        )
        #expect(allMode.channel == .banner)
        #expect(allMode.postsNotification)
        #expect(allMode.notificationTitle == "[Stakwork] Prod deploy waiting")

        // Mode `.agent` keeps `.silent` silent even when per-server deliveryOverride is set.
        let agentSilent = ServerAlertDeliveryRouter.resolve(
            event: silentEvent,
            globalPrefs: global,
            serverPrefs: PerServerAlertPreferences(enabled: true, mode: .agent, deliveryOverride: .sound),
            serverTitle: "Stakwork",
            now: noon,
            calendar: cal
        )
        #expect(agentSilent.channel == .silent)

        // Mode `.agent` applies per-server deliveryOverride to non-silent verdicts.
        let alertEvent = Self.sampleEvent(verdict: .alert)
        let agentOverride = ServerAlertDeliveryRouter.resolve(
            event: alertEvent,
            globalPrefs: GlobalServerAlertPreferences(sound: "Glass"),
            serverPrefs: PerServerAlertPreferences(enabled: true, mode: .agent, deliveryOverride: .sound),
            serverTitle: "Stakwork",
            now: noon,
            calendar: cal
        )
        #expect(agentOverride.channel == .sound)
        #expect(agentOverride.playsSound)
        #expect(agentOverride.soundName == "Glass")
    }

    @Test("Quiet hours suppress non-urgent alerts across overnight windows while urgent bypasses")
    func quietHoursAndUrgentBypass() {
        let cal = Self.utcCalendar()
        let global = GlobalServerAlertPreferences(
            digestDelivery: .badge,
            alertDelivery: .sound,
            urgentDelivery: .urgent,
            quietHoursEnabled: true,
            quietStart: "22:00",
            quietEnd: "07:00",
            sound: "Glass"
        )
        let server = PerServerAlertPreferences(enabled: true, mode: .agent)

        // Overnight window checks.
        #expect(ServerAlertDeliveryRouter.isWithinQuietHours(date: Self.utcDate(hour: 23, minute: 30), start: "22:00", end: "07:00", calendar: cal))
        #expect(ServerAlertDeliveryRouter.isWithinQuietHours(date: Self.utcDate(hour: 6, minute: 59), start: "22:00", end: "07:00", calendar: cal))
        #expect(!ServerAlertDeliveryRouter.isWithinQuietHours(date: Self.utcDate(hour: 7, minute: 0), start: "22:00", end: "07:00", calendar: cal))
        #expect(!ServerAlertDeliveryRouter.isWithinQuietHours(date: Self.utcDate(hour: 15, minute: 0), start: "22:00", end: "07:00", calendar: cal))

        // Same-day window checks.
        #expect(ServerAlertDeliveryRouter.isWithinQuietHours(date: Self.utcDate(hour: 14, minute: 0), start: "13:00", end: "17:00", calendar: cal))
        #expect(!ServerAlertDeliveryRouter.isWithinQuietHours(date: Self.utcDate(hour: 17, minute: 0), start: "13:00", end: "17:00", calendar: cal))

        // Non-urgent alert at 23:30 is suppressed to silent.
        let suppressed = ServerAlertDeliveryRouter.resolve(
            event: Self.sampleEvent(verdict: .alert),
            globalPrefs: global,
            serverPrefs: server,
            serverTitle: "Stakwork",
            now: Self.utcDate(hour: 23, minute: 30),
            calendar: cal
        )
        #expect(suppressed.channel == .silent)
        #expect(suppressed.suppressedByQuietHours)
        #expect(!suppressed.postsNotification)
        #expect(!suppressed.playsSound)

        // Urgent alert at 23:30 bypasses quiet hours.
        let urgent = ServerAlertDeliveryRouter.resolve(
            event: Self.sampleEvent(verdict: .urgent, severity: "urgent"),
            globalPrefs: global,
            serverPrefs: server,
            serverTitle: "Stakwork",
            now: Self.utcDate(hour: 23, minute: 30),
            calendar: cal
        )
        #expect(urgent.channel == .urgent)
        #expect(!urgent.suppressedByQuietHours)
        #expect(urgent.isTimeSensitive)
        #expect(urgent.playsSound)
        #expect(urgent.postsNotification)

        // Wave-one `.call` falls back to `.urgent` and still bypasses quiet hours.
        let callFallback = ServerAlertDeliveryRouter.resolve(
            event: Self.sampleEvent(verdict: .urgent, severity: "urgent"),
            globalPrefs: GlobalServerAlertPreferences(
                urgentDelivery: .call,
                quietHoursEnabled: true,
                quietStart: "22:00",
                quietEnd: "07:00"
            ),
            serverPrefs: server,
            serverTitle: "Stakwork",
            now: Self.utcDate(hour: 23, minute: 30),
            calendar: cal
        )
        #expect(callFallback.channel == .urgent)
        #expect(callFallback.deliveredVia == "urgent")
        #expect(callFallback.isTimeSensitive)
    }

    @Test("Lockscreen redaction routes banner to lockscreen channel and hides sensitive text")
    func lockscreenRedaction() {
        let cal = Self.utcCalendar()
        let noon = Self.utcDate(hour: 12, minute: 0)
        let event = Self.sampleEvent(verdict: .alert)

        // lockscreenPreview = false redacts body and routes banner -> lockscreen.
        let hiddenPreview = ServerAlertDeliveryRouter.resolve(
            event: event,
            globalPrefs: GlobalServerAlertPreferences(alertDelivery: .banner, lockscreenPreview: false),
            serverPrefs: .default,
            serverTitle: "Stakwork",
            showsText: true,
            isLocked: false,
            now: noon,
            calendar: cal
        )
        #expect(hiddenPreview.channel == .lockscreen)
        #expect(hiddenPreview.deliveredVia == "lockscreen")
        #expect(hiddenPreview.redactBody)
        #expect(hiddenPreview.postsNotification)
        #expect(hiddenPreview.notificationTitle == "Stakwork")
        #expect(hiddenPreview.notificationBody == ServerAlertDeliveryRouter.defaultRedactedBody)

        // Locked Peel hides even the server name in notificationTitle.
        let locked = ServerAlertDeliveryRouter.resolve(
            event: event,
            globalPrefs: GlobalServerAlertPreferences(alertDelivery: .banner, lockscreenPreview: true),
            serverPrefs: .default,
            serverTitle: "Stakwork",
            showsText: true,
            isLocked: true,
            now: noon,
            calendar: cal
        )
        #expect(locked.channel == .lockscreen)
        #expect(locked.redactBody)
        #expect(locked.notificationTitle == "Peel")
        #expect(locked.notificationBody == ServerAlertDeliveryRouter.defaultRedactedBody)
    }

    @Test("Voice readout routing and badge-only delivery")
    func voiceReadoutAndBadge() {
        let cal = Self.utcCalendar()
        let noon = Self.utcDate(hour: 12, minute: 0)
        let event = Self.sampleEvent(verdict: .alert)

        let voice = ServerAlertDeliveryRouter.resolve(
            event: event,
            globalPrefs: GlobalServerAlertPreferences(alertDelivery: .voice),
            serverPrefs: .default,
            serverTitle: "Stakwork",
            now: noon,
            calendar: cal
        )
        #expect(voice.channel == .voice)
        #expect(voice.deliveredVia == "voice")
        #expect(voice.speaksAloud)
        #expect(voice.postsNotification)
        #expect(!voice.playsSound)
        #expect(voice.spokenText == "Stakwork: Prod deploy waiting. stakwork/strut#1430 passed checks.")

        // Badge-only digest updates badge without posting a banner or speaking.
        let badge = ServerAlertDeliveryRouter.resolve(
            event: Self.sampleEvent(verdict: .digest),
            globalPrefs: GlobalServerAlertPreferences(digestDelivery: .badge),
            serverPrefs: .default,
            serverTitle: "Stakwork",
            now: noon,
            calendar: cal
        )
        #expect(badge.channel == .badge)
        #expect(badge.deliveredVia == "badge")
        #expect(badge.updatesBadge)
        #expect(!badge.postsNotification)
        #expect(!badge.speaksAloud)
    }

    @Test("delivered_via persists on server_event via Storage and ServerInboxWatcher")
    func deliveredViaPersistence() async throws {
        let profile = TempProfile()
        let storage = try profile.storage()
        let origin = "https://strut.stakwork.stadeum.ai"
        let envelope = InboxEnvelope(
            id: "msg_delivery_1",
            dedupeKey: "proposal:prop_99",
            origin: origin,
            seq: 1,
            kind: "proposal",
            severity: "high",
            title: "Approve release",
            summary: "v2.1 ready",
            createdAt: "2026-12-19T12:00:00Z",
            updatedAt: "2026-12-19T12:00:00Z"
        )
        _ = try storage.ingestServerEvent(envelope, origin: origin, rawJSON: #"{"id":"msg_delivery_1","seq":1}"#)
        try storage.updateServerEventVerdict(origin: origin, id: "msg_delivery_1", verdict: .alert, reason: "rule match")

        let watcher = ServerInboxWatcher(storage: storage)
        try await watcher.recordDelivery(origin: origin, id: "msg_delivery_1", deliveredVia: ServerAlertDeliveryChannel.voice.rawValue)

        let stored = try storage.serverEvent(origin: origin, id: "msg_delivery_1")
        #expect(stored?.deliveredVia == "voice")
        #expect(stored?.verdict == .alert)
    }
}
