import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport

/// What the person decided about a site asking for camera or microphone access.
struct SitePermissionTests {
    @Test func putReplacesAndKeepsCameraAndMicrophoneSeparate() throws {
        let profile = TempProfile()
        let storage = try profile.storage()
        #expect(try storage.sitePermissionGrant(origin: "https://a.example", permission: .camera) == nil)
        #expect(try storage.sitePermissionGrant(origin: "https://a.example", permission: .microphone) == nil)

        // Allowing camera does not touch microphone or other origins.
        try storage.putSitePermissionGrant(.init(origin: "https://a.example", permission: .camera, allowed: true, decidedAt: 1))
        #expect(try storage.sitePermissionGrant(origin: "https://a.example", permission: .camera)?.allowed == true)
        #expect(try storage.sitePermissionGrant(origin: "https://a.example", permission: .microphone) == nil)
        #expect(try storage.sitePermissionGrant(origin: "https://b.example", permission: .camera) == nil)

        // Microphone is tracked independently on the same origin.
        try storage.putSitePermissionGrant(.init(origin: "https://a.example", permission: .microphone, allowed: false, decidedAt: 2))
        try storage.putSitePermissionGrant(.init(origin: "https://b.example", permission: .camera, allowed: true, decidedAt: 3))
        // Replacing one capability leaves the other intact.
        try storage.putSitePermissionGrant(.init(origin: "https://a.example", permission: .camera, allowed: false, decidedAt: 4))

        let forA = try storage.sitePermissionGrants(origin: "https://a.example")
        #expect(forA.map(\.permission) == [.camera, .microphone])
        #expect(forA[0].allowed == false && forA[0].decidedAt == 4)
        #expect(forA[1].allowed == false && forA[1].decidedAt == 2)

        // Removing one capability leaves the other and other origins intact.
        try storage.removeSitePermissionGrant(origin: "https://a.example", permission: .camera)
        #expect(try storage.sitePermissionGrants(origin: "https://a.example").map(\.permission) == [.microphone])
        #expect(try storage.sitePermissionGrants(origin: "https://b.example").map(\.permission) == [.camera])

        // Removing an origin leaves other origins intact.
        try storage.removeSitePermissionGrants(origin: "https://a.example")
        #expect(try storage.sitePermissionGrants(origin: "https://a.example").isEmpty)
        #expect(try storage.sitePermissionGrants().map(\.origin) == ["https://b.example"])
    }

    @Test func clearAllForgetsEverySite() throws {
        let profile = TempProfile()
        let storage = try profile.storage()
        defer { withExtendedLifetime(profile) {} }
        try storage.putSitePermissionGrant(.init(origin: "https://a.example", permission: .camera, allowed: true, decidedAt: 1))
        try storage.putSitePermissionGrant(.init(origin: "https://a.example", permission: .microphone, allowed: false, decidedAt: 1))
        try storage.putSitePermissionGrant(.init(origin: "https://b.example", permission: .camera, allowed: true, decidedAt: 1))
        try storage.clearSitePermissionGrants()
        #expect(try storage.sitePermissionGrants().isEmpty)
    }

    @Test func decisionsAreKeptOnlyInTheProfileDirectory() throws {
        let profile = TempProfile()
        do {
            let storage = try profile.storage()
            try storage.putSitePermissionGrant(.init(origin: "https://a.example", permission: .camera, allowed: true, decidedAt: 1))
        }
        // Reopened: kept; the profile directory removed (as sign-out does): gone.
        #expect(try profile.storage().sitePermissionGrants().count == 1)
        try FileManager.default.removeItem(at: profile.url)
        #expect(try profile.storage().sitePermissionGrants().isEmpty)
    }
}
