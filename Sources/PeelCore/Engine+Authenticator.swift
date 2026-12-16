import CryptoKit
import Foundation

extension Engine {
    /// Sets the hardware-backed `SecretItem` (`Profile.authenticator`) where
    /// this account's 2FA entries live locally. Plaintext secrets are never
    /// written to SQLite.
    public func configureAuthenticator(_ store: (any SecretItem)?) {
        authenticatorStore = store
    }

    /// Live 2FA entries from the local hardware-backed vault, sorted for display.
    public func authenticatorEntries() throws -> [AuthenticatorEntry] {
        guard let store = resolvedAuthenticatorStore else {
            throw AuthenticatorVaultError.noStoreConfigured
        }
        return try AuthenticatorVaultData.load(from: store).sortedEntries
    }

    /// Checks whether adding `uri` would be an exact duplicate or a same-label
    /// conflict against existing live entries.
    public func checkAuthenticatorConflict(for uri: TOTPUri) throws -> AuthenticatorConflict {
        guard let store = resolvedAuthenticatorStore else {
            throw AuthenticatorVaultError.noStoreConfigured
        }
        return try AuthenticatorVaultData.load(from: store).conflict(for: uri)
    }

    /// Adds or replaces an authenticator entry in the hardware-backed vault and
    /// schedules an encrypted preferences sync (`peel.totp`).
    @discardableResult
    public func addAuthenticatorEntry(
        _ uri: TOTPUri,
        resolution: AuthenticatorConflictResolution = .rejectOnConflict,
        at now: Date = .now
    ) throws -> AuthenticatorEntry {
        guard let store = resolvedAuthenticatorStore else {
            throw AuthenticatorVaultError.noStoreConfigured
        }
        var vault = try AuthenticatorVaultData.load(from: store)
        let entry = try vault.add(uri, resolution: resolution, at: now)
        try vault.save(to: store)
        schedulePreferencesSync(after: Self.preferencesDebounce)
        return entry
    }

    /// Deletes an authenticator entry from the hardware-backed vault, records a
    /// secret-free tombstone, and schedules an encrypted preferences sync.
    public func deleteAuthenticatorEntry(id: String, at now: Date = .now) throws {
        guard let store = resolvedAuthenticatorStore else {
            throw AuthenticatorVaultError.noStoreConfigured
        }
        var vault = try AuthenticatorVaultData.load(from: store)
        try vault.delete(id: id, at: now)
        try vault.save(to: store)
        schedulePreferencesSync(after: Self.preferencesDebounce)
    }

    /// Latest observed clock drift (`deviceTime - serverTime`) in seconds from
    /// server HTTP `Date` headers, or nil if no server time has been observed yet.
    public func authenticatorClockSkewSeconds() -> TimeInterval? {
        serverClockSkew
    }

    /// Derives this account's domain-separated 256-bit Authenticator vault key
    /// from `Engine.seed` (never exposed outside `PeelCore`).
    func authenticatorVaultKey() -> SymmetricKey {
        AuthenticatorCrypto.vaultKey(seed: seed)
    }

    /// The configured local vault store, from `PreferenceCapabilities.authenticator`
    /// or `configureAuthenticator`.
    var resolvedAuthenticatorStore: (any SecretItem)? {
        preferencesWork.capabilities.authenticator ?? authenticatorStore
    }

    /// Records the difference between local clock and a server `Date` header.
    func noteServerDate(_ serverDate: Date?, now: Date = .now) {
        guard let serverDate else { return }
        serverClockSkew = TOTPGenerator.clockSkew(deviceDate: now, serverDate: serverDate)
    }

    /// Merges the local authenticator vault against `peel.totp` items in `file`.
    /// When no vault store is configured or the Keychain is locked, leaves
    /// `peel.totp` items untouched in `file` as pass-through.
    func mergeAuthenticator(into file: inout PreferencesFile) -> AuthenticatorVaultData.SyncMerge? {
        guard let store = resolvedAuthenticatorStore else { return nil }
        guard let vault = try? AuthenticatorVaultData.load(from: store) else { return nil }
        return vault.merged(into: &file, using: authenticatorVaultKey())
    }

    /// Persists the merged authenticator vault after a sync fetch completes.
    func saveMergedAuthenticator(_ merge: AuthenticatorVaultData.SyncMerge) throws {
        guard merge.vaultChanged, let store = resolvedAuthenticatorStore else { return }
        try merge.vault.save(to: store)
    }
}
