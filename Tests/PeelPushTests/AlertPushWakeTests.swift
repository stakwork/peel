import Foundation
import Testing
@testable import PeelPush

struct AlertPushWakeTests {
    @Test func parsesTopLevelWakePayloadWithStringAndIntSeq() {
        let fromString = AlertPushWake(userInfo: [
            "kind": "stadeum.alert.wake",
            "stadeum_url": "https://team.stadeum.ai",
            "seq": "42",
            "severity": "high",
        ])
        #expect(fromString == AlertPushWake(stadeumURL: "https://team.stadeum.ai", seq: 42, severity: "high"))

        let fromInt = AlertPushWake(userInfo: [
            "kind": "stadeum.alert.wake",
            "stadeum_url": "https://team.stadeum.ai/",
            "seq": 43,
            "severity": "CRITICAL",
        ])
        #expect(fromInt == AlertPushWake(stadeumURL: "https://team.stadeum.ai/", seq: 43, severity: "critical"))
    }

    @Test func parsesNestedApsCustomDataPayload() {
        let wake = AlertPushWake(userInfo: [
            "aps": [
                "content-available": 1,
                "custom_data": [
                    "kind": "stadeum.alert.wake",
                    "stadeum_url": "https://ops.stadeum.ai",
                    "seq": "7",
                    "severity": "warning",
                ],
            ],
        ])
        #expect(wake == AlertPushWake(stadeumURL: "https://ops.stadeum.ai", seq: 7, severity: "warning"))
    }

    @Test func ignoresUnrelatedOrMalformedPayloads() {
        // Sphinx chat push
        #expect(AlertPushWake(userInfo: ["aps": ["custom_data": ["child": "enc"]]]) == nil)
        // Wrong kind
        #expect(AlertPushWake(userInfo: [
            "kind": "other.event",
            "stadeum_url": "https://team.stadeum.ai",
            "seq": 1,
            "severity": "high",
        ]) == nil)
        // Non-http(s) URL
        #expect(AlertPushWake(userInfo: [
            "kind": "stadeum.alert.wake",
            "stadeum_url": "javascript:alert(1)",
            "seq": 1,
            "severity": "high",
        ]) == nil)
        // Negative seq
        #expect(AlertPushWake(userInfo: [
            "kind": "stadeum.alert.wake",
            "stadeum_url": "https://team.stadeum.ai",
            "seq": -1,
            "severity": "high",
        ]) == nil)
    }

    @Test func normalizesStadeumURLsForBoxLinkMatching() {
        #expect(
            AlertPushWake.normalizedURLString("https://Team.Stadeum.AI///")
                == AlertPushWake.normalizedURLString("https://team.stadeum.ai")
        )
    }
}
