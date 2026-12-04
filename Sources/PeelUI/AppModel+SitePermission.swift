import Foundation
import PeelCore

/// Sites' capability decisions (camera, microphone, …) in the model
/// (`PageMedia`): read for the page sheet's delegate and You › Site permissions.
extension AppModel {
    func observeSitePermissions(_ storage: Storage) async {
        do {
            for try await grants in storage.sitePermissionGrantUpdates() {
                sitePermissions = grants
            }
        } catch {}
    }

    /// Every capability decision kept for `origin`.
    public func sitePermissions(for origin: String) -> [SitePermissionGrant] {
        (try? engine?.storage.sitePermissionGrants(origin: origin)) ?? []
    }

    /// What the person decided for `permission` on `origin`; nil if never asked.
    public func sitePermission(for origin: String, permission: SitePermission) -> SitePermissionGrant? {
        try? engine?.storage.sitePermissionGrant(origin: origin, permission: permission)
    }

    /// Distinct origins with any saved permission (camera, microphone, or location), sorted.
    public var sitePermissionOrigins: [String] {
        var origins = Set(siteLocations.map(\.origin))
        for grant in sitePermissions { origins.insert(grant.origin) }
        return origins.sorted()
    }

    /// Keeps the decision for `(origin, permission)`, allowed or not.
    public func decideSitePermission(origin: String, permission: SitePermission, allowed: Bool) {
        saveSitePermission(SitePermissionGrant(
            origin: origin, permission: permission, allowed: allowed, decidedAt: Int64(Date().timeIntervalSince1970)))
    }

    /// Changes a kept capability decision in place (Allow, Block).
    public func updateSitePermission(_ grant: SitePermissionGrant, allowed: Bool) {
        var next = grant
        next.allowed = allowed
        next.decidedAt = Int64(Date().timeIntervalSince1970)
        saveSitePermission(next)
    }

    /// Forgets one capability for a site: it is asked again next time.
    public func removeSitePermission(origin: String, permission: SitePermission) {
        do { try engine?.storage.removeSitePermissionGrant(origin: origin, permission: permission) } catch {
            notice = PeelError.noted(error, couldNot: String(localized: "forget the site", table: "Shared"))
        }
    }

    /// Forgets every saved permission (media + location) for one site.
    public func removeAllPermissions(for origin: String) {
        do {
            try engine?.storage.removeSitePermissionGrants(origin: origin)
            try engine?.storage.removeSiteLocationGrant(origin: origin)
        } catch {
            notice = PeelError.noted(error, couldNot: String(localized: "forget the site", table: "Shared"))
        }
    }

    /// Forgets every saved permission (media + location) across all sites.
    public func forgetAllSitePermissions() {
        do {
            try engine?.storage.clearSitePermissionGrants()
            try engine?.storage.clearSiteLocationGrants()
        } catch {
            notice = PeelError.noted(error, couldNot: String(localized: "forget the sites", table: "Shared"))
        }
    }

    private func saveSitePermission(_ grant: SitePermissionGrant) {
        do { try engine?.storage.putSitePermissionGrant(grant) } catch {
            notice = PeelError.noted(error, couldNot: String(localized: "keep the choice", table: "Shared"))
        }
    }
}
