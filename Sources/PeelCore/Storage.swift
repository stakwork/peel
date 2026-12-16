import Foundation
import GRDB

/// Everything Peel keeps on disk for one account.
///
/// A writable Storage holds an exclusive lock on the profile directory, because
/// two processes running core calls against their own copies of the core state
/// would corrupt the account.
public final class Storage: Sendable {
    /// Internal so the payments history (`PaymentHistory.swift`) can read it.
    let pool: DatabasePool
    private let lock: Int32?
    /// The profile directory; attachments and protocol media caches live under here.
    let directory: URL

    /// Public accessor for modular transport plugins (`PeelSignal`, `PeelNostr`) to store
    /// protocol-specific media caches inside the profile directory.
    public var storageDirectory: URL { directory }

    /// Runs a synchronous read transaction against the account database.
    /// Exposed for modular transport plugins (`PeelSignal`, `PeelNostr`).
    public func readDatabase<T>(_ body: (Database) throws -> T) throws -> T {
        try pool.read(body)
    }

    /// Runs a synchronous write transaction against the account database.
    /// Exposed for modular transport plugins (`PeelSignal`, `PeelNostr`).
    public func writeDatabase<T>(_ body: (Database) throws -> T) throws -> T {
        try pool.write(body)
    }

    public init(directory: URL, readOnly: Bool = false) throws {
        self.directory = directory
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        lock = readOnly ? nil : try Self.lock(directory)
        var configuration = Configuration()
        configuration.readonly = readOnly
        pool = try DatabasePool(path: Self.database(in: directory).path, configuration: configuration)
        if !readOnly {
            try Self.migrator.migrate(pool)
            try markNoWords()
        }
    }

    deinit {
        if let lock { close(lock) }
    }

    /// Whether a profile directory holds a database to open, for a read-only
    /// open that must not create one.
    public static func exists(in directory: URL) -> Bool {
        FileManager.default.fileExists(atPath: database(in: directory).path)
    }

    private static func database(in directory: URL) -> URL {
        directory.appendingPathComponent("peel.sqlite")
    }

    private static func lock(_ directory: URL) throws -> Int32 {
        let path = directory.appendingPathComponent("lock").path
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw PeelError("could not open \(path)") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw PeelError("another Peel process is using \(directory.path)")
        }
        return fd
    }
}

// MARK: - Rows

struct SettingRow: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "setting"
    var key: String
    var value: String
}

// MARK: - Settings and core state

extension Storage {
    func loadCoreState() throws -> [String: Data] {
        try pool.read { db in
            var state: [String: Data] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT key, value FROM coreState") {
                state[row["key"]] = row["value"]
            }
            return state
        }
    }

    public func value(for setting: Setting) throws -> String? {
        try pool.read { db in try SettingRow.fetchOne(db, key: setting.rawValue)?.value }
    }

    /// The balance the server last reported, in msat; nil until it has.
    public func balanceMsat() throws -> UInt64? {
        try value(for: .balanceMsat).flatMap { UInt64($0) }
    }

    /// Persists a setting value. Exposed for `Engine` and modular transport plugins.
    public func set(_ value: String, for setting: Setting) throws {
        try pool.write { db in try SettingRow(key: setting.rawValue, value: value).upsert(db) }
    }

    /// Deletes a persisted setting key (used when wiping a removed transport's cursor).
    public func removeSetting(_ setting: Setting) throws {
        try pool.write { db in
            try db.execute(sql: "DELETE FROM setting WHERE key = ?", arguments: [setting.rawValue])
        }
    }
}
