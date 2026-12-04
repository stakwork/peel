import Foundation
import Testing
@testable import PeelCore
@testable import PeelUI

/// When a page may ask for camera or microphone access, and how kept
/// per-origin decisions apply to camera, microphone, and combined requests.
struct PageMediaTests {
    let page = URL(string: "https://stakwork.stadeum.ai/?app=strut/worker&public=1")!

    func ask(
        mediaEnabled: Bool = true,
        main: Bool = true,
        frameOrigin: String? = "https://stakwork.stadeum.ai",
        page: URL? = nil,
        visible: Bool = true,
        active: Bool = true
    ) -> String? {
        PageMedia.mayAsk(
            mediaEnabled: mediaEnabled,
            frameIsMain: main,
            frameOrigin: frameOrigin,
            pageURL: page ?? self.page,
            pageVisible: visible,
            appActive: active)
    }

    @Test func originNormalizesSchemeHostAndDefaultPorts() {
        #expect(PageMedia.origin(scheme: "HTTPS", host: "STAKWORK.stadeum.ai", port: 443) == "https://stakwork.stadeum.ai")
        #expect(PageMedia.origin(scheme: "https", host: "stakwork.stadeum.ai", port: 0) == "https://stakwork.stadeum.ai")
        #expect(PageMedia.origin(scheme: "https", host: "stakwork.stadeum.ai", port: 8443) == "https://stakwork.stadeum.ai:8443")
        #expect(PageMedia.origin(scheme: "http", host: "localhost", port: 80) == "http://localhost")
        #expect(PageMedia.origin(scheme: "http", host: "localhost", port: 3000) == "http://localhost:3000")
        // Opaque origins (sandboxed srcdoc frames, null origins) return nil.
        #expect(PageMedia.origin(scheme: "", host: "", port: 0) == nil)
        #expect(PageMedia.origin(scheme: "null", host: "", port: 0) == nil)
        #expect(PageMedia.origin(scheme: "https", host: "", port: 443) == nil)
        #expect(PageMedia.origin(scheme: "", host: "stakwork.stadeum.ai", port: 443) == nil)
    }

    @Test func mainFrameOnPageOriginIsAllowedToAsk() {
        #expect(ask() == "https://stakwork.stadeum.ai")
    }

    @Test func sandboxedIframesAndSubframesAreDenied() {
        // Same-origin subframe is denied.
        #expect(ask(main: false, frameOrigin: "https://stakwork.stadeum.ai") == nil)
        // Sandboxed srcdoc iframe (opaque origin) is denied.
        #expect(ask(main: false, frameOrigin: nil) == nil)
    }

    @Test func anotherOriginOrOpaqueMainFrameIsDenied() {
        #expect(ask(frameOrigin: "https://evil.example.net") == nil)
        #expect(ask(frameOrigin: "https://stakwork.stadeum.ai:8443") == nil)
        #expect(ask(frameOrigin: nil) == nil)
    }

    @Test func mediaDisabledHiddenPageOrBackgroundAppIsDenied() {
        #expect(ask(mediaEnabled: false) == nil)
        #expect(ask(visible: false) == nil)
        #expect(ask(active: false) == nil)
    }

    @Test func plainHTTPOnlyOnThisMachine() throws {
        let remote = try #require(URL(string: "http://stakwork.stadeum.ai/"))
        #expect(ask(frameOrigin: "http://stakwork.stadeum.ai", page: remote) == nil)
        let local = try #require(URL(string: "http://localhost:3000/app"))
        #expect(ask(frameOrigin: "http://localhost:3000", page: local) == "http://localhost:3000")
        let ftp = try #require(URL(string: "ftp://stakwork.stadeum.ai/"))
        #expect(ask(frameOrigin: "ftp://stakwork.stadeum.ai", page: ftp) == nil)
    }

    @Test func cameraAndMicrophoneAreTrackedSeparately() {
        let cameraAllowed: [SitePermission: SitePermissionGrant] = [
            .camera: SitePermissionGrant(origin: "https://a", permission: .camera, allowed: true, decidedAt: 1),
        ]
        #expect(PageMedia.decide(requested: [.camera], stored: cameraAllowed, allowOnce: []) == .allow)
        // Allowing camera must NOT silently allow microphone.
        #expect(PageMedia.decide(requested: [.microphone], stored: cameraAllowed, allowOnce: []) == .ask([.microphone]))
        // Combined request only asks for the undecided microphone.
        #expect(PageMedia.decide(requested: [.camera, .microphone], stored: cameraAllowed, allowOnce: []) == .ask([.microphone]))

        let bothAllowed: [SitePermission: SitePermissionGrant] = [
            .camera: SitePermissionGrant(origin: "https://a", permission: .camera, allowed: true, decidedAt: 1),
            .microphone: SitePermissionGrant(origin: "https://a", permission: .microphone, allowed: true, decidedAt: 2),
        ]
        #expect(PageMedia.decide(requested: [.camera, .microphone], stored: bothAllowed, allowOnce: []) == .allow)
    }

    @Test func keptDenyWinsOverAllowOnceAndBlocksCombinedRequests() {
        let cameraBlocked: [SitePermission: SitePermissionGrant] = [
            .camera: SitePermissionGrant(origin: "https://a", permission: .camera, allowed: false, decidedAt: 1),
        ]
        #expect(PageMedia.decide(requested: [.camera], stored: cameraBlocked, allowOnce: []) == .deny)
        #expect(PageMedia.decide(requested: [.camera], stored: cameraBlocked, allowOnce: [.camera]) == .deny)
        // Microphone is still independent when requested alone.
        #expect(PageMedia.decide(requested: [.microphone], stored: cameraBlocked, allowOnce: []) == .ask([.microphone]))
        // Combined request is denied when either capability is blocked.
        let micAllowedCameraBlocked: [SitePermission: SitePermissionGrant] = [
            .camera: SitePermissionGrant(origin: "https://a", permission: .camera, allowed: false, decidedAt: 1),
            .microphone: SitePermissionGrant(origin: "https://a", permission: .microphone, allowed: true, decidedAt: 2),
        ]
        #expect(PageMedia.decide(requested: [.camera, .microphone], stored: micAllowedCameraBlocked, allowOnce: []) == .deny)
    }

    @Test func allowOnceOnlyCountsForUndecidedCapabilities() {
        #expect(PageMedia.decide(requested: [.camera], stored: [:], allowOnce: [.camera]) == .allow)
        #expect(PageMedia.decide(requested: [.microphone], stored: [:], allowOnce: [.camera]) == .ask([.microphone]))
        #expect(PageMedia.decide(requested: [.camera, .microphone], stored: [:], allowOnce: [.camera]) == .ask([.microphone]))
        #expect(PageMedia.decide(requested: [.camera, .microphone], stored: [:], allowOnce: []) == .ask([.camera, .microphone]))
        #expect(PageMedia.decide(requested: [], stored: [:], allowOnce: []) == .deny)
    }

    @Test func promptTitlesAndSummaries() {
        #expect(PageMedia.promptTitle(host: "stakwork.stadeum.ai", permissions: [.camera]) == "stakwork.stadeum.ai wants to use your camera")
        #expect(PageMedia.promptTitle(host: "stakwork.stadeum.ai", permissions: [.microphone]) == "stakwork.stadeum.ai wants to use your microphone")
        #expect(PageMedia.promptTitle(host: "stakwork.stadeum.ai", permissions: [.camera, .microphone]) == "stakwork.stadeum.ai wants to use your camera and microphone")

        let camAllowed = SitePermissionGrant(origin: "o", permission: .camera, allowed: true, decidedAt: 0)
        let micBlocked = SitePermissionGrant(origin: "o", permission: .microphone, allowed: false, decidedAt: 0)
        let locPrecise = SiteLocationGrant(origin: "o", allowed: true, precise: true, decidedAt: 0)
        let locBlocked = SiteLocationGrant(origin: "o", allowed: false, decidedAt: 0)

        #expect(PageMedia.siteSummary(location: nil, permissions: [camAllowed]) == "Camera · Allowed")
        #expect(PageMedia.siteSummary(location: nil, permissions: [micBlocked]) == "Microphone · Blocked")
        // Whole phrases, so a language agrees the word with the capability (Spanish: cámara permitida, micrófono bloqueado).
        #expect(PageMedia.siteSummary(location: nil, permissions: [.init(origin: "o", permission: .camera, allowed: false, decidedAt: 0)]) == "Camera · Blocked")
        #expect(PageMedia.siteSummary(location: nil, permissions: [.init(origin: "o", permission: .microphone, allowed: true, decidedAt: 0)]) == "Microphone · Allowed")
        #expect(PageMedia.siteSummary(location: locPrecise, permissions: []) == "Location · precise")
        #expect(PageMedia.siteSummary(location: locBlocked, permissions: []) == "Location · Blocked")
        #expect(PageMedia.siteSummary(location: nil, permissions: [micBlocked, camAllowed]) == "Camera, Microphone")
        #expect(PageMedia.siteSummary(location: locPrecise, permissions: [camAllowed]) == "Camera, Location")
    }
}
