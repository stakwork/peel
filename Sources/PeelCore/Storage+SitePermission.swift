import Foundation
import GRDB

/// A capability a web page Peel opened may ask for, tracked separately per
/// origin (`PublicPage.origin`). Adding a new boolean site permission needs
/// only a new case here, with no schema migration.
public enum SitePermission: String, Codable, Sendable, Equatable, Hashable, CaseIterable, DatabaseValueConvertible {
    case camera
    case microphone
}

/// What the person decided when a web page Peel opened asked for a capability
/// (`SitePermission`), by the origin Peel loaded (`PublicPage.origin`). Kept
/// in the account's database, so it goes with the profile on sign-out.
public struct SitePermissionGrant: Codable, Sendable, Equatable, Identifiable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "sitePermissionGrant"

    public var origin: String
    public var permission: SitePermission
    public var allowed: Bool
    /// Unix seconds.
    public var decidedAt: Int64

    public var id: String { "\(origin)#\(permission.rawValue)" }

    public init(origin: String, permission: SitePermission, allowed: Bool, decidedAt: Int64) {
        self.origin = origin
        self.permission = permission
        self.allowed = allowed
        self.decidedAt = decidedAt
    }
}

extension Storage {
    public func sitePermissionGrant(origin: String, permission: SitePermission) throws -> SitePermissionGrant? {
        try pool.read { db in
            try SitePermissionGrant
                .filter(Column("origin") == origin && Column("permission") == permission.rawValue)
                .fetchOne(db)
        }
    }

    /// Every decision kept for one origin, ordered by permission name.
    public func sitePermissionGrants(origin: String) throws -> [SitePermissionGrant] {
        try pool.read { db in
            try SitePermissionGrant
                .filter(Column("origin") == origin)
                .order(Column("permission"))
                .fetchAll(db)
        }
    }

    /// Every decision, by origin then permission.
    public func sitePermissionGrants() throws -> [SitePermissionGrant] {
        try pool.read { db in
            try SitePermissionGrant.order(Column("origin"), Column("permission")).fetchAll(db)
        }
    }

    /// Every decision, re-emitted whenever one changes: You › Site permissions.
    public func sitePermissionGrantUpdates() -> some AsyncSequence<[SitePermissionGrant], any Error> {
        ValueObservation
            .tracking { db in try SitePermissionGrant.order(Column("origin"), Column("permission")).fetchAll(db) }
            .removeDuplicates()
            .values(in: pool)
    }

    /// Writes (or replaces) the decision for its `(origin, permission)`.
    public func putSitePermissionGrant(_ grant: SitePermissionGrant) throws {
        try pool.write { db in try grant.save(db) }
    }

    /// Forgets one capability for a site: it is asked again next time.
    public func removeSitePermissionGrant(origin: String, permission: SitePermission) throws {
        _ = try pool.write { db in
            try SitePermissionGrant
                .filter(Column("origin") == origin && Column("permission") == permission.rawValue)
                .deleteAll(db)
        }
    }

    /// Forgets every capability for one site.
    public func removeSitePermissionGrants(origin: String) throws {
        _ = try pool.write { db in
            try SitePermissionGrant
                .filter(Column("origin") == origin)
                .deleteAll(db)
        }
    }

    /// Forgets every site's capability decisions.
    public func clearSitePermissionGrants() throws {
        _ = try pool.write { db in try SitePermissionGrant.deleteAll(db) }
    }
}
