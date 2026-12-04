import Foundation
import PeelCore

/// When a page Peel opened may ask for the camera or microphone, and what
/// kept decisions do. Pure rules; the iPhone's page sheet applies them in
/// `WKUIDelegate`'s `decideMediaCapturePermissionsFor:initiatedBy:type:`.
///
/// The site is always the origin Peel loaded, never an arbitrary frame or
/// sandboxed iframe. Camera and microphone are decided independently so
/// allowing one never silently grants the other.
public enum PageMedia {
    /// What to do with a request once the rules and decisions are known.
    public enum Decision: Equatable, Sendable {
        case allow
        case deny
        /// Ask the person for these undecided capabilities (always non-empty).
        case ask([SitePermission])
    }

    /// Normalizes a WebKit security origin (`protocol`, `host`, `port`: 0 for
    /// default) into `OrgPageRequest.origin`-style `scheme://host[:port]`, or
    /// nil when opaque (`protocol` or `host` empty, or `"null"`).
    public static func origin(scheme: String, host: String, port: Int) -> String? {
        let s = scheme.lowercased()
        let h = host.lowercased()
        guard !s.isEmpty, s != "null", !h.isEmpty else { return nil }
        let explicitPort: Int? = (port <= 0 || (port == 443 && s == "https") || (port == 80 && s == "http")) ? nil : port
        return "\(s)://\(h)" + (explicitPort.map { ":\($0)" } ?? "")
    }

    /// The site to attribute a media capture request to, as `origin` Peel
    /// loaded (`scheme://host[:port]`), or nil to deny with no prompt.
    ///
    /// - `mediaEnabled`: whether this host allows media (false in a call).
    /// - `frameIsMain`: only the page's main frame; sandboxed iframes and
    ///   other subframes are always denied.
    /// - `frameOrigin`: normalized origin of the requesting frame.
    /// - `pageURL`: the address Peel loaded.
    /// - `pageVisible`, `appActive`: the sheet is on screen and the app in front.
    public static func mayAsk(
        mediaEnabled: Bool,
        frameIsMain: Bool,
        frameOrigin: String?,
        pageURL: URL,
        pageVisible: Bool,
        appActive: Bool
    ) -> String? {
        guard mediaEnabled, frameIsMain, pageVisible, appActive,
              PageLocation.isSecure(pageURL),
              let origin = OrgPageRequest.origin(of: pageURL),
              frameOrigin == origin else { return nil }
        return origin
    }

    /// Evaluates one or more requested capabilities against stored grants and
    /// per-sheet `allowOnce` grants.
    ///
    /// - A kept deny for ANY requested capability denies the whole request
    ///   silently (never overridden by `allowOnce`).
    /// - If every requested capability is allowed (stored or `allowOnce`),
    ///   returns `.allow`.
    /// - Otherwise returns `.ask(pending)` containing only the undecided
    ///   capabilities, so allowing camera earlier does not silently allow
    ///   microphone on a combined `.cameraAndMicrophone` request.
    public static func decide(
        requested: [SitePermission],
        stored: [SitePermission: SitePermissionGrant],
        allowOnce: Set<SitePermission>
    ) -> Decision {
        var unique: [SitePermission] = []
        for permission in requested where !unique.contains(permission) {
            unique.append(permission)
        }
        guard !unique.isEmpty else { return .deny }
        if unique.contains(where: { stored[$0]?.allowed == false }) {
            return .deny
        }
        let pending = unique.filter { !(stored[$0]?.allowed == true || allowOnce.contains($0)) }
        return pending.isEmpty ? .allow : .ask(pending)
    }

    /// The sheet title asking the person for `permissions` on `host`.
    public static func promptTitle(host: String, permissions: [SitePermission]) -> String {
        let hasCamera = permissions.contains(.camera)
        let hasMic = permissions.contains(.microphone)
        switch (hasCamera, hasMic) {
        case (true, true):
            return String(localized: "\(host) wants to use your camera and microphone", table: "Shared")
        case (true, false):
            return String(localized: "\(host) wants to use your camera", table: "Shared")
        case (false, true):
            return String(localized: "\(host) wants to use your microphone", table: "Shared")
        case (false, false):
            return String(localized: "\(host) wants media access", table: "Shared")
        }
    }

    /// Human-readable label for a single capability.
    public static func label(for permission: SitePermission) -> String {
        switch permission {
        case .camera: String(localized: "Camera", table: "Shared")
        case .microphone: String(localized: "Microphone", table: "Shared")
        }
    }

    /// A site row's line for its one capability: whole phrases, so each
    /// language agrees "allowed" or "blocked" with the capability's own
    /// gender (Spanish: la cámara, el micrófono).
    static func summary(_ grant: SitePermissionGrant) -> String {
        switch (grant.permission, grant.allowed) {
        case (.camera, true): String(localized: "Camera · Allowed", table: "Shared")
        case (.camera, false): String(localized: "Camera · Blocked", table: "Shared")
        case (.microphone, true): String(localized: "Microphone · Allowed", table: "Shared")
        case (.microphone, false): String(localized: "Microphone · Blocked", table: "Shared")
        }
    }

    /// Concise summary for a site row in You › Site permissions.
    public static func siteSummary(location: SiteLocationGrant?, permissions: [SitePermissionGrant]) -> String {
        let ordered = permissions.sorted { $0.permission.rawValue < $1.permission.rawValue }
        if ordered.isEmpty, let location {
            return location.allowed
                ? (location.precise
                    ? String(localized: "Location · precise", table: "Shared")
                    : String(localized: "Location · approximate", table: "Shared"))
                : String(localized: "Location · Blocked", table: "Shared")
        }
        if location == nil, ordered.count == 1, let only = ordered.first {
            return summary(only)
        }
        var names = ordered.map { label(for: $0.permission) }
        if location != nil {
            names.append(String(localized: "Location", table: "Shared"))
        }
        return names.joined(separator: ", ")
    }
}
