import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport

@Suite("Server alert preferences sync, legacy compatibility, and per-server summaries")
struct ServerAlertPreferencesTests {
    @Test("peel.alert_prefs global and per-server JSON-string round-trip & officialReads compatibility")
    func jsonStringRoundTripAndLegacyCompatibility() throws {
        let global = GlobalServerAlertPreferences(
            silentDelivery: .silent,
            digestDelivery: .badge,
            alertDelivery: .sound,
            urgentDelivery: .voice,
            quietHoursEnabled: true,
            quietStart: "22:30",
            quietEnd: "06:45",
            sound: "Glass",
            lockscreenPreview: false
        )
        let globalJSON = try ServerAlertPreferenceItem.global(global).item()
        guard case .string(let globalText) = globalJSON else {
            Issue.record("peel.alert_prefs must serialize as a JSON string for legacy Sphinx apps")
            return
        }
        #expect(PreferencesFile.officialReads(globalJSON))
        #expect(Preferences.isOfficialFixedPoint(globalJSON))
        #expect(globalText.contains("\"scope\":\"global\""))
        #expect(ServerAlertPreferenceItem(item: globalJSON) == .global(global))

        let server = PerServerAlertPreferences(
            enabled: true,
            mode: .agent,
            deliveryOverride: .urgent
        )
        let serverJSON = try ServerAlertPreferenceItem.server(server).item()
        guard case .string(let serverText) = serverJSON else {
            Issue.record("per-server peel.alert_prefs must serialize as a JSON string")
            return
        }
        #expect(PreferencesFile.officialReads(serverJSON))
        #expect(Preferences.isOfficialFixedPoint(serverJSON))
        #expect(serverText.contains("\"scope\":\"server\""))
        #expect(ServerAlertPreferenceItem(item: serverJSON) == .server(server))
    }

    @Test("PreferencesFile last-write-wins merge for peel.alert_prefs global and per-server identifiers")
    func preferencesFileLastWriteWinsMerge() throws {
        let oldGlobal = GlobalServerAlertPreferences(alertDelivery: .banner, quietHoursEnabled: false)
        let newGlobal = GlobalServerAlertPreferences(alertDelivery: .voice, quietHoursEnabled: true, quietStart: "21:00", quietEnd: "08:00")
        let oldServer = PerServerAlertPreferences(enabled: true, mode: .agent, deliveryOverride: nil)
        let newServer = PerServerAlertPreferences(enabled: false, mode: .muted, deliveryOverride: .silent)

        let host = ServerAlertPreferenceItem.serverIdentifier(for: "https://strut.stakwork.stadeum.ai/")
        #expect(host == "strut.stakwork.stadeum.ai")

        var file = PreferencesFile()
        file.items = [
            [
                "key": .string("peel.alert_prefs"),
                "identifier": .string(Preferences.accountWide),
                "date": .string("1000"),
                "value": try ServerAlertPreferenceItem.global(oldGlobal).item()
            ],
            [
                "key": .string("peel.alert_prefs"),
                "identifier": .string(host),
                "date": .string("2000"),
                "value": try ServerAlertPreferenceItem.server(newServer).item()
            ],
            // Unknown legacy key must remain intact.
            [
                "key": .string("legacy_unknown_key"),
                "identifier": .string("0"),
                "date": .string("500"),
                "value": .string("keep-me")
            ]
        ]

        // Local has a newer global preference (t=1500 > 1000) and an older server preference (t=1200 < 2000).
        let localRows = [
            PreferenceRow(
                key: Preferences.alertPrefsKey,
                identifier: Preferences.accountWide,
                value: try ServerAlertPreferenceItem.global(newGlobal).item().text,
                updatedAt: 1500
            ),
            PreferenceRow(
                key: Preferences.alertPrefsKey,
                identifier: host,
                value: try ServerAlertPreferenceItem.server(oldServer).item().text,
                updatedAt: 1200
            )
        ]

        let merge = file.merged(with: localRows, now: Date(timeIntervalSince1970: 2500))
        // Newer local global pref uploads.
        #expect(merge.uploads == [PreferenceID(key: Preferences.alertPrefsKey, identifier: Preferences.accountWide)])
        // Newer remote server pref applies locally.
        #expect(merge.apply.count == 1)
        #expect(merge.apply[0].row.identifier == host)
        #expect(merge.apply[0].row.updatedAt == 2000)
        let appliedVal = JSONValue(text: merge.apply[0].row.value).flatMap(ServerAlertPreferenceItem.init(item:))
        #expect(appliedVal == .server(newServer))

        // Resulting file round-trips through PreferencesFile(text:) cleanly and keeps legacy items.
        let serialized = try merge.file.text
        let reparsed = try PreferencesFile(text: serialized)
        #expect(reparsed.items.contains(where: { $0["key"]?.string == "legacy_unknown_key" }))
        let uploadedGlobalItem = reparsed.items.last(where: {
            $0["key"]?.string == Preferences.alertPrefsKey && $0["identifier"]?.string == Preferences.accountWide
        })
        let uploadedGlobal = uploadedGlobalItem?["value"].flatMap(ServerAlertPreferenceItem.init(item:))
        #expect(uploadedGlobal == .global(newGlobal))
    }

    @Test("Device-local alert hardware toggles never sync to PreferencesFile")
    func deviceLocalHardwareTogglesStayLocal() throws {
        #expect(!Preferences.synced.contains("device.alert_voice_in_car"))
        #expect(!Preferences.synced.contains("device.alert_call_ring"))
        #expect(Preferences.synced.contains("peel.alert_prefs"))
    }

    @Test("Per-server summary counts and status line formatting")
    func perServerSummaryAndStatusLine() throws {
        let profile = TempProfile()
        let storage = try profile.storage()
        let origin = "https://strut.stakwork.stadeum.ai"
        let now = Date(timeIntervalSince1970: 1_766_200_000)
        let startOfToday = now.addingTimeInterval(-3600)
        let yesterday = now.addingTimeInterval(-90_000)

        let e1 = InboxEnvelope(
            id: "msg_1", seq: 1, kind: "proposal", severity: "high",
            title: "Deploy prod", createdAt: "2026-12-19T10:00:00Z", updatedAt: "2026-12-19T10:00:00Z"
        )
        let e2 = InboxEnvelope(
            id: "msg_2", seq: 2, kind: "run", severity: "info",
            title: "CI passed", createdAt: "2026-12-19T10:05:00Z", updatedAt: "2026-12-19T10:05:00Z"
        )
        let e3 = InboxEnvelope(
            id: "msg_3", seq: 3, kind: "alert", severity: "urgent",
            title: "Yesterday urgent", createdAt: "2026-12-18T10:00:00Z", updatedAt: "2026-12-18T10:00:00Z"
        )

        _ = try storage.ingestServerEvent(e1, origin: origin, rawJSON: "{}", receivedAt: now)
        _ = try storage.ingestServerEvent(e2, origin: origin, rawJSON: "{}", receivedAt: now)
        _ = try storage.ingestServerEvent(e3, origin: origin, rawJSON: "{}", receivedAt: yesterday)

        try storage.updateServerEventVerdict(origin: origin, id: "msg_1", verdict: .alert, reason: "Needs approval")
        try storage.updateServerEventVerdict(origin: origin, id: "msg_2", verdict: .silent, reason: "Routine CI")
        try storage.updateServerEventVerdict(origin: origin, id: "msg_3", verdict: .urgent, reason: "Outage")

        let counts = try storage.serverEventSummary(origin: origin, since: startOfToday)
        #expect(counts.allowedToday == 1)
        #expect(counts.totalSaved == 3)
        #expect(counts.silentSaved == 1)

        let grouped = try storage.serverEventSummaries(since: startOfToday)
        #expect(grouped[origin] == counts)

        #expect(
            ServerAlertSummary.statusLine(prefs: PerServerAlertPreferences(enabled: true, mode: .agent), counts: counts)
                == "Filtered by your agent · 1 allowed today, 3 saved"
        )
        #expect(
            ServerAlertSummary.statusLine(prefs: PerServerAlertPreferences(enabled: true, mode: .all), counts: counts)
                == "All alerts enabled · 1 allowed today, 3 saved"
        )
        #expect(
            ServerAlertSummary.statusLine(prefs: PerServerAlertPreferences(enabled: false, mode: .agent), counts: counts)
                == "Muted · 1 allowed today, 3 saved"
        )
        #expect(
            ServerAlertSummary.statusLine(prefs: PerServerAlertPreferences(), counts: .zero)
                == "Filtered by your agent · No events yet"
        )
    }
}
