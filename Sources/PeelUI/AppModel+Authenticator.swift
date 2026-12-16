import Foundation
import PeelCore

/// Two-factor authenticator state and operations on `AppModel`.
///
/// Secrets stay in `Profile.authenticator` (hardware-backed Keychain item) and
/// are loaded into `authenticatorEntries` only after a fresh biometric or
/// device-passcode check (`unlockAuthenticator`). Leaving the screen,
/// backgrounding the iPhone app, sleeping, locking Peel, or 60 seconds of
/// inactivity calls `lockAuthenticator`, which immediately wipes
/// `authenticatorEntries` from memory. Switching apps on the Mac does not lock.
extension AppModel {
    /// Auto-lock timeout while the Authenticator screen stays open without interaction.
    public static let authenticatorIdleTimeout: Duration = .seconds(60)

    /// Prompts for a fresh Face ID / Touch ID / device passcode (or Mac system
    /// password) check, then loads the account's live 2FA entries and starts
    /// the 60-second idle auto-lock timer.
    @discardableResult
    public func unlockAuthenticator(idleTimeout: Duration = AppModel.authenticatorIdleTimeout) async -> Bool {
        guard phase == .ready, let engine, !authenticatorAuthenticating else { return false }
        authenticatorAuthenticating = true
        defer { authenticatorAuthenticating = false }

        let reason = String(localized: "Unlock Peel Authenticator", table: "Shared")
        let passed: Bool
        if let gate = authenticatorGate {
            passed = await gate(reason)
        } else if let biometrics = profile?.biometrics {
            passed = await biometrics.check(reason: reason)
        } else {
            passed = await BiometricUnlock.checkDeviceOwner(reason: reason)
        }

        guard passed, phase == .ready, self.engine === engine else { return false }
        do {
            let entries = try await engine.authenticatorEntries()
            let skew = await engine.authenticatorClockSkewSeconds()
            guard phase == .ready, self.engine === engine else { return false }
            authenticatorEntries = entries
            authenticatorClockSkew = skew
            authenticatorUnlocked = true
            noteAuthenticatorActivity(idleTimeout: idleTimeout)
            Task { await engine.refreshPreferences() }
            return true
        } catch {
            notice = PeelError.noted(error, couldNot: String(localized: "load your authenticator codes", table: "Shared"))
            return false
        }
    }

    /// Immediately locks Authenticator and clears all secrets from UI memory.
    public func lockAuthenticator() {
        authenticatorIdleTask?.cancel()
        authenticatorIdleTask = nil
        authenticatorUnlocked = false
        authenticatorEntries = []
    }

    /// Resets the 60-second idle auto-lock countdown after user interaction.
    public func noteAuthenticatorActivity(idleTimeout: Duration = AppModel.authenticatorIdleTimeout) {
        guard authenticatorUnlocked else { return }
        authenticatorIdleTask?.cancel()
        authenticatorIdleTask = Task { [weak self] in
            try? await Task.sleep(for: idleTimeout)
            guard !Task.isCancelled else { return }
            self?.lockAuthenticator()
        }
    }

    /// Reloads entries when preferences sync completes while Authenticator is unlocked,
    /// and keeps clock skew up to date regardless of lock state.
    func refreshAuthenticatorIfUnlocked(_ engine: Engine) async {
        let skew = await engine.authenticatorClockSkewSeconds()
        guard self.engine === engine else { return }
        authenticatorClockSkew = skew
        guard authenticatorUnlocked else { return }
        if let entries = try? await engine.authenticatorEntries(), self.engine === engine, authenticatorUnlocked {
            authenticatorEntries = entries
        }
    }

    /// Checks whether adding `uri` would be an exact duplicate or same-label conflict.
    public func checkAuthenticatorConflict(for uri: TOTPUri) async throws -> AuthenticatorConflict {
        let engine = try signedIn()
        return try await engine.checkAuthenticatorConflict(for: uri)
    }

    /// Adds or replaces an authenticator entry and reloads the unlocked list.
    @discardableResult
    public func addAuthenticatorEntry(
        _ uri: TOTPUri,
        resolution: AuthenticatorConflictResolution = .rejectOnConflict,
        at now: Date = .now
    ) async throws -> AuthenticatorEntry {
        let engine = try signedIn()
        let entry = try await engine.addAuthenticatorEntry(uri, resolution: resolution, at: now)
        if authenticatorUnlocked, self.engine === engine {
            authenticatorEntries = (try? await engine.authenticatorEntries()) ?? authenticatorEntries
            noteAuthenticatorActivity()
        }
        return entry
    }

    /// Saves an account the person added themselves (scanned, typed or pasted), as
    /// other authenticators do: straight away unless it clashes with a saved one.
    /// Returns `.none` once saved, or the clash that needs their choice (nothing saved).
    public func addAuthenticatorEntryUnlessConflict(_ uri: TOTPUri) async throws -> AuthenticatorConflict {
        let conflict = try await checkAuthenticatorConflict(for: uri)
        guard conflict == .none else { return conflict }
        try await addAuthenticatorEntry(uri)
        return .none
    }

    /// Deletes an authenticator entry (recording a tombstone for sync) and reloads the unlocked list.
    public func deleteAuthenticatorEntry(id: String, at now: Date = .now) async throws {
        let engine = try signedIn()
        try await engine.deleteAuthenticatorEntry(id: id, at: now)
        if authenticatorUnlocked, self.engine === engine {
            authenticatorEntries = (try? await engine.authenticatorEntries()) ?? authenticatorEntries
            noteAuthenticatorActivity()
        }
    }

    /// Handles an incoming `otpauth://` or `otpauth-migration://` URL.
    /// Valid URIs are queued in memory as `pendingAuthenticatorURI` so the user
    /// always goes through the biometric gate and explicit confirmation sheet
    /// before anything is saved. Returns true if the URL's scheme was handled.
    @discardableResult
    public func handleAuthenticatorURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        if scheme == "otpauth-migration" {
            notice = String(
                localized: "Google Authenticator bulk export isn't supported yet. Scan each setup QR code or enter its setup key instead.",
                table: "Shared"
            )
            return true
        }
        guard scheme == "otpauth" else { return false }
        do {
            let parsed = try TOTPUri.parse(url.absoluteString)
            pendingAuthenticatorURI = parsed
        } catch let error as TOTPUriError {
            notice = error.description
        } catch {
            notice = TOTPUriError.invalidURI.description
        }
        return true
    }

    /// Takes and clears a queued `otpauth://` URI once the Authenticator screen
    /// is unlocked and ready to present its confirmation sheet.
    public func takePendingAuthenticatorURI() -> TOTPUri? {
        defer { pendingAuthenticatorURI = nil }
        return pendingAuthenticatorURI
    }
}
