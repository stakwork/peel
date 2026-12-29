import Foundation
#if os(macOS)
import os
#endif
#if canImport(Security)
import Security
#endif

/// Removes Keychain items by service, for whatever the app's access groups hold.
public protocol KeychainWiping: Sendable {
    /// Deletes every generic-password item of each service, whatever its account
    /// or access group. An item that is not there is not a failure.
    func deleteAll(services: [String]) throws
}

#if canImport(Security)
/// The data-protection Keychain's wiper. No `kSecAttrAccessGroup` is given, so
/// the delete reaches every group the app belongs to: the default group the
/// words are kept in and the shared one the push key is kept in.
public struct SystemKeychainWiper: KeychainWiping {
    public init() {}

    public func deleteAll(services: [String]) throws {
        for service in services {
            let status = SecItemDelete([
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecUseDataProtectionKeychain as String: true,
                kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            ] as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw PeelError("could not remove Keychain item \(service): \(status)")
            }
        }
    }
}
#endif

/// A Keychain outlives the app that wrote to it: on iOS, deleting Peel leaves
/// the words, the PIN and the boxes' links behind, and a reinstall would open
/// the old account against an empty database. `FreshInstall` tells a first
/// launch of a new install from an update and clears what a deleted app left.
public enum FreshInstall {
    /// The `UserDefaults` key set once an install has been looked at. User
    /// defaults are removed with the app, the Keychain is not.
    public static let markerKey = "dev.peel.installed"

    /// Every service Peel keeps Keychain items under.
    public static let services = [
        "dev.peel", "dev.peel.pin", "dev.peel.biometric", "dev.peel.biometric-check",
        "dev.peel.agent", "dev.peel.strut", "dev.peel.brain", "dev.peel.home-peer",
        "dev.peel.boxes", "dev.peel.authenticator", "dev.peel.run-stores",
        "dev.peel.approval", "dev.peel.approval-public", "dev.peel.server", "dev.peel.servers", "dev.peel.server-setup",
        "dev.peel.server-owner", "dev.peel.server-owner-public", "dev.peel.hive", "dev.peel.memory", "dev.peel.automations",
        "dev.peel.outside-sandbox", pushKeyService,
    ]

    /// The push key's service (`KeychainPushKeyStore.service`), kept in a group
    /// of its own.
    public static let pushKeyService = "peel-push"

    #if os(macOS)
    private static let log = Logger(subsystem: "dev.peel.mac", category: "migration")

    /// Whether an unsandboxed macOS launch still has a sandboxed container's
    /// database (`~/Library/Containers/<bundleID>/Data/Library/Application Support/Peel/default/peel.sqlite`).
    /// While that database exists, wiping the shared Keychain would destroy
    /// the account it belongs to.
    static func hasSandboxedDatabase(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        bundleID: String? = Bundle.main.bundleIdentifier,
        sandboxed: Bool = MacUpdate.isSandboxed
    ) -> Bool {
        guard !sandboxed, let bundleID, !bundleID.isEmpty else { return false }
        let containerDefault = home.appending(
            path: "Library/Containers/\(bundleID)/Data/Library/Application Support/Peel/default",
            directoryHint: .isDirectory
        )
        return Storage.exists(in: containerDefault)
    }
    #endif

    /// Looks at a launch of an app profile before the profile is used. With no
    /// marker and no database it is a new install, so everything the Keychain
    /// holds for Peel is removed and then the marker is set; with no marker but
    /// a database it is an update from a build that set none, so only the
    /// marker is set. The marker is set only once a wipe has succeeded, so a
    /// failed one is tried again at the next launch. Returns whether it wiped.
    @discardableResult
    public static func run(
        profile: Profile, defaults: UserDefaults = .standard, wiper: any KeychainWiping
    ) -> Bool {
        guard profile.kind == .app else { return false }
        return run(directory: profile.directory, defaults: defaults, wiper: wiper)
    }

    #if os(macOS)
    /// The rule of `run(profile:…)` for the folder an app profile's database
    /// lives in. Refuses to wipe when unsandboxed and the sandboxed container
    /// still holds `default/peel.sqlite`.
    @discardableResult
    static func run(
        directory: URL,
        defaults: UserDefaults,
        wiper: any KeychainWiping,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        bundleID: String? = Bundle.main.bundleIdentifier,
        sandboxed: Bool = MacUpdate.isSandboxed
    ) -> Bool {
        run(
            directory: directory,
            defaults: defaults,
            wiper: wiper,
            sandboxedDatabasePresent: hasSandboxedDatabase(home: home, bundleID: bundleID, sandboxed: sandboxed)
        )
    }
    #else
    /// The rule of `run(profile:…)` for the folder an app profile's database
    /// lives in.
    @discardableResult
    static func run(directory: URL, defaults: UserDefaults, wiper: any KeychainWiping) -> Bool {
        run(directory: directory, defaults: defaults, wiper: wiper, sandboxedDatabasePresent: false)
    }
    #endif

    @discardableResult
    static func run(
        directory: URL,
        defaults: UserDefaults,
        wiper: any KeychainWiping,
        sandboxedDatabasePresent: Bool
    ) -> Bool {
        guard defaults.object(forKey: markerKey) == nil else { return false }
        if Storage.exists(in: directory) {
            defaults.set(true, forKey: markerKey)
            return false
        }
        if sandboxedDatabasePresent {
            #if os(macOS)
            log.warning("FreshInstall.run: refusing to wipe Keychain while sandboxed container database exists")
            #endif
            return false
        }
        do {
            try wiper.deleteAll(services: services)
        } catch {
            return false
        }
        defaults.set(true, forKey: markerKey)
        return true
    }

    /// Words, PIN and links with no database beside them are what a deleted
    /// app left (or a removal that stopped half way): removes them all. False
    /// when there was nothing of the kind, the removal failed, or (unsandboxed
    /// on macOS) their database is elsewhere: in the sandboxed container, or
    /// set aside by the Mac download (`SandboxedData.isSetAside`).
    public static func clearLeftovers(of profile: Profile) -> Bool {
        #if os(macOS)
        return clearLeftovers(
            kind: profile.kind,
            hasAccount: profile.hasAccount,
            directory: profile.directory,
            home: FileManager.default.homeDirectoryForCurrentUser,
            bundleID: Bundle.main.bundleIdentifier,
            sandboxed: MacUpdate.isSandboxed,
            delete: { try profile.delete() }
        )
        #else
        return clearLeftovers(
            kind: profile.kind,
            hasAccount: profile.hasAccount,
            directory: profile.directory,
            databaseElsewhere: false,
            delete: { try profile.delete() }
        )
        #endif
    }

    #if os(macOS)
    static func clearLeftovers(
        kind: Profile.Kind,
        hasAccount: Bool,
        directory: URL,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        bundleID: String? = Bundle.main.bundleIdentifier,
        sandboxed: Bool = MacUpdate.isSandboxed,
        delete: () throws -> Void
    ) -> Bool {
        clearLeftovers(
            kind: kind,
            hasAccount: hasAccount,
            directory: directory,
            databaseElsewhere: hasSandboxedDatabase(home: home, bundleID: bundleID, sandboxed: sandboxed)
                || SandboxedData.isSetAside(directory),
            delete: delete
        )
    }
    #endif

    static func clearLeftovers(
        kind: Profile.Kind,
        hasAccount: Bool,
        directory: URL,
        databaseElsewhere: Bool,
        delete: () throws -> Void
    ) -> Bool {
        guard kind == .app, hasAccount, !Storage.exists(in: directory) else { return false }
        if databaseElsewhere {
            #if os(macOS)
            log.warning("FreshInstall.clearLeftovers: refusing to wipe Keychain while its database is in the container or set aside")
            #endif
            return false
        }
        return (try? delete()) != nil
    }
}
