import Foundation
import LocalAuthentication
import Security

/// Face ID (or Touch ID) as a check on entering Peel, opt-in on this device.
///
/// It stands in for nothing: the PIN Peel opens with is the one it keeps
/// while the PIN timeout has not run out (`RememberedPIN`), and past it the
/// PIN is typed. On, Face ID is asked for before Peel opens with that kept
/// PIN, at launch and on every return from the background. The twelve words and a PIN change
/// always take the typed PIN.
///
/// Whether it is on is a flag in the Keychain, on this device only, and that
/// alone decides whether Peel asks: a face that can't be asked for now (locked
/// out after failed tries, turned off for Peel in the system's settings) is
/// answered with the device passcode, never with an open Peel. Earlier
/// builds kept the PIN itself behind a face (`legacy`): such an item turns
/// the flag on and is removed, unread.
public struct BiometricUnlock: Sendable {
    let flag: any SecretItem
    let checker: any BiometricChecker
    let legacy: (any BiometricKeeper)?

    init(flag: any SecretItem, checker: any BiometricChecker, legacy: (any BiometricKeeper)? = nil) {
        self.flag = flag
        self.checker = checker
        self.legacy = legacy
    }

    /// Whether Face ID is turned on here (read without asking for a face). A
    /// flag that can't be read counts as on: it is never taken for off.
    public var isOn: Bool {
        if let legacy, legacy.isKept {
            // Until the flag is written, the item is what says it is on.
            if (try? flag.write(Self.on)) != nil { try? legacy.discard() }
            return true
        }
        do { return try flag.read() != nil } catch { return true }
    }

    /// What this device asks for ("Face ID", "Touch ID", "Optic ID"), or nil
    /// when it can't now: none enrolled, turned off for Peel, or locked out.
    public var available: String? { checker.available }

    /// Turns it on once a face matches now; false, and nothing turned on, when
    /// none did (cancelled, no match, no biometrics).
    public func turnOn(reason: String) async -> Bool {
        guard await checker.check(reason: reason) else { return false }
        do { try flag.write(Self.on) } catch { return false }
        return true
    }

    public func turnOff() throws {
        try flag.delete()
        try legacy?.discard()
    }

    /// Whether this device has anything to ask for: false with no passcode set.
    public var canCheck: Bool { checker.canCheck }

    /// Asks for a face, or the device passcode when it fails: whether either matched.
    public func check(reason: String) async -> Bool {
        await checker.check(reason: reason)
    }

    private static let on = Data("1".utf8)

    /// The name of what this device has, also while it can't be asked for.
    public static var name: String {
        let context = LAContext()
        // The type is known only once asked, whatever the answer.
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        return name(of: context.biometryType) ?? "Face ID"
    }

    fileprivate static func name(of type: LABiometryType) -> String? {
        switch type {
        case .faceID: "Face ID"
        case .touchID: "Touch ID"
        case .opticID: "Optic ID"
        default: nil
        }
    }

    /// Whether the device can verify its owner via biometrics or system passcode/password.
    public static var deviceOwnerAuthAvailable: Bool { SystemBiometricChecker().canCheck }

    /// Prompts for a fresh Face ID / Touch ID / device passcode (or Mac system
    /// password) verification independent of Peel's opt-in app-unlock flag.
    public static func checkDeviceOwner(reason: String) async -> Bool {
        await SystemBiometricChecker().check(reason: reason)
    }
}

/// Asks for a face: the system on a device, a fake in tests.
protocol BiometricChecker: Sendable {
    /// What can be asked for now, by name; nil when nothing can.
    var available: String? { get }
    /// Whether `check` has anything to ask for: a face, or the device passcode.
    var canCheck: Bool { get }
    func check(reason: String) async -> Bool
}

/// `LAContext`'s owner policy: a face, and when it fails, the device passcode
/// (the system's own fallback, as other messengers do). The Peel PIN is never
/// what it falls back to.
struct SystemBiometricChecker: BiometricChecker {
    var available: String? {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else { return nil }
        return BiometricUnlock.name(of: context.biometryType)
    }

    var canCheck: Bool { LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) }

    func check(reason: String) async -> Bool {
        let context = LAContext()
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
    }
}

/// The PIN item earlier builds kept behind a face: only found and removed now.
protocol BiometricKeeper: Sendable {
    /// Whether one is kept, found without asking for a face.
    var isKept: Bool { get }
    /// Removes it; nothing kept is not an error.
    func discard() throws
}

/// Earlier builds' item: the PIN in the data-protection Keychain behind
/// `.biometryCurrentSet`. Never read again, only found and removed.
struct KeychainBiometricKeeper: BiometricKeeper {
    let account: String
    private static let service = "dev.peel.biometric"

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    var isKept: Bool {
        // Found but not read: no face is asked for.
        let context = LAContext()
        context.interactionNotAllowed = true
        let status = SecItemCopyMatching(
            query.merging([kSecUseAuthenticationContext as String: context]) { $1 } as CFDictionary, nil
        )
        return status == errSecSuccess || status == errSecInteractionNotAllowed
    }

    func discard() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw PeelError("could not turn off Face ID (\(status))")
        }
    }
}
