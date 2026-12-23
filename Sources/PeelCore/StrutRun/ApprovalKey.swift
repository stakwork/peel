import CryptoKit
import Foundation
import LocalAuthentication
import Security

/// The Ed25519 key a person approves a server's requests with
/// (docs/strut-run.md). Made at random on this device and kept on it: never
/// from the twelve words, never the wallet's, never synced or backed up.
/// Each signature asks for the person anew, and the private half never
/// leaves the keeper.
public protocol ApprovalKeeper: Sendable {
    /// The public key, read without asking for anyone; nil when none was made.
    func publicKey() throws -> Data?
    /// Makes the key and answers its public half; the one kept, if there is one.
    func make() throws -> Data
    /// Signs each of `messages` once the person is there, asked for once: a
    /// permission and what is signed under it. `check` is given the public
    /// key after they are, and its throw stops every signature.
    /// `RunProblem.notConfirmed` when they cancel or do not match.
    func sign(_ messages: [Data], reason: String, check: @escaping @Sendable (Data) throws -> Void) async throws -> [Data]
    func delete() throws
}

extension ApprovalKeeper {
    func sign(_ message: Data, reason: String, check: @escaping @Sendable (Data) throws -> Void) async throws -> Data {
        try await sign([message], reason: reason, check: check)[0]
    }
}

/// The app's: the private key in the data-protection Keychain behind
/// `.userPresence`, so the Keychain itself gives it only after Touch ID,
/// Face ID or the device's passcode, asked each time (a new `LAContext`
/// with no reuse). `WhenPasscodeSet…ThisDeviceOnly`: gone if the passcode is
/// taken off. The public key is an item of its own, read freely.
struct KeychainApprovalKey: ApprovalKeeper {
    /// This Peel's approval key, `approval`, or the key of the person's own
    /// server, `server-owner`. Its public half is beside it, at `<service>-public`.
    let service: String
    let account: String
    private var shown: KeychainItem { KeychainItem(service: service + "-public", account: account) }
    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    func publicKey() throws -> Data? { try shown.read() }

    func make() throws -> Data {
        if let key = try publicKey() { return key }
        // A private half with no public one was never given to anyone.
        try delete()
        guard let access = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .userPresence, nil
        ) else { throw PeelError(String(localized: "the Keychain can't protect a key here", table: "Shared")) }
        let key = Curve25519.Signing.PrivateKey()
        let status = SecItemAdd(query.merging([
            kSecValueData as String: key.rawRepresentation,
            kSecAttrLabel as String: "Peel approval key",
            kSecAttrAccessControl as String: access,
        ]) { $1 } as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw PeelError(String(localized: "the Keychain refused the key (\(String(status))); this device needs a passcode", table: "Shared"))
        }
        do {
            try shown.write(key.publicKey.rawRepresentation)
        } catch {
            try? delete()
            throw error
        }
        return key.publicKey.rawRepresentation
    }

    func sign(_ messages: [Data], reason: String, check: @escaping @Sendable (Data) throws -> Void) async throws -> [Data] {
        // The Keychain asks on the calling thread and holds it until answered.
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result {
                    let key = try privateKey(reason: reason)
                    try check(key.publicKey.rawRepresentation)
                    return try messages.map { try key.signature(for: $0) }
                })
            }
        }
    }

    private func privateKey(reason: String) throws -> Curve25519.Signing.PrivateKey {
        let context = LAContext()
        context.localizedReason = reason
        context.touchIDAuthenticationAllowableReuseDuration = 0
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query.merging([
            kSecReturnData as String: true, kSecUseAuthenticationContext as String: context,
        ]) { $1 } as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data else { throw RunProblem.noKey }
            return try Curve25519.Signing.PrivateKey(rawRepresentation: data)
        case errSecItemNotFound:
            // Gone with the device's passcode: its public half goes too, or
            // no new key could be made.
            try? shown.delete()
            throw RunProblem.noKey
        // Cancelled, no match, or no way to ask: all of them no.
        default: throw RunProblem.notConfirmed
        }
    }

    func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw PeelError("could not remove the approval key (\(status))")
        }
        try shown.delete()
    }
}

/// A development profile's, in an owner-only file as its words are. It asks
/// for the person the same way, but only by Peel's own check: the file is
/// not behind it.
struct FileApprovalKey: ApprovalKeeper {
    let file: any SecretItem
    let checker: any BiometricChecker

    private func key() throws -> Curve25519.Signing.PrivateKey? {
        try file.read().map { try Curve25519.Signing.PrivateKey(rawRepresentation: $0) }
    }

    func publicKey() throws -> Data? { try key()?.publicKey.rawRepresentation }

    func make() throws -> Data {
        if let key = try publicKey() { return key }
        let key = Curve25519.Signing.PrivateKey()
        try file.write(key.rawRepresentation)
        return key.publicKey.rawRepresentation
    }

    func sign(_ messages: [Data], reason: String, check: @escaping @Sendable (Data) throws -> Void) async throws -> [Data] {
        guard await checker.check(reason: reason) else { throw RunProblem.notConfirmed }
        guard let key = try key() else { throw RunProblem.noKey }
        try check(key.publicKey.rawRepresentation)
        return try messages.map { try key.signature(for: $0) }
    }

    func delete() throws { try file.delete() }
}
