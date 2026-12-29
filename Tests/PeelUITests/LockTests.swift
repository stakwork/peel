import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport
@testable import PeelUI

/// The lock within the PIN timeout, on an account sealed under a PIN, its
/// Keychain items in memory.
@MainActor @Suite(.timeLimit(.minutes(1)))
struct LockTests {
    private let temp = TempProfile()
    private let owner = RunFixture.Presence()

    /// Peel launched with the PIN still kept, Face ID on unless said: no face
    /// can be asked for (locked out after failed tries, or turned off for Peel
    /// in the system's settings), only the device passcode.
    private func launched(faceID: Bool = true) async throws -> AppModel {
        let biometrics = BiometricUnlock(flag: RunFixture.Item(), checker: owner)
        let remembered = RememberedPIN(item: RunFixture.Item())
        if faceID { #expect(await biometrics.turnOn(reason: "")) }
        remembered.keep(Words.pin, activeAt: .now, timeoutHours: 24)
        let model = AppModel(platform: .stub(suspendsInBackground: true), profile: Profile(
            developmentAt: temp.url, words: Words(), biometrics: biometrics, rememberedPIN: remembered))
        await model.start()
        return model
    }

    @Test func faceIDKeepsPeelLockedWhileNoFaceCanBeAskedFor() async throws {
        let model = try await launched()
        #expect(model.phase == .locked)
        #expect(model.engine == nil)
        #expect(await model.biometricsSwitchName() != nil)
        owner.present = false
        #expect(try await !model.unlockWithBiometrics())
        #expect(model.phase == .locked)
        owner.present = true
        #expect(try await model.unlockWithBiometrics())
        #expect(model.phase == .ready)

        // Back from the background.
        model.leftForeground()
        model.becameActive()
        #expect(model.phase == .locked)
        await model.engine?.close()
    }

    @Test func withFaceIDOffPeelOpensUnasked() async throws {
        let model = try await launched(faceID: false)
        #expect(model.phase == .ready)
        model.leftForeground()
        model.becameActive()
        #expect(model.phase == .ready)
        #expect(owner.reasons.isEmpty)
        #expect(await model.biometricsSwitchName() == nil)
        await model.engine?.close()
    }

    @Test func withNothingToAskForThePINIsTyped() async throws {
        let model = try await launched()
        (owner.present, owner.canCheck) = (false, false)
        #expect(try await !model.unlockWithBiometrics())
        #expect(!model.lockOffersBiometrics)
        #expect(model.phase == .locked)
    }

    @Test(arguments: [true, false])
    func aCheckLeftWaitingPastThePINTimeoutAsksForThePIN(awayMeanwhile: Bool) async throws {
        let model = try await launched()
        #expect(try await model.unlockWithBiometrics())
        model.leftForeground()
        model.becameActive()
        #expect(model.lockOffersBiometrics)

        if awayMeanwhile { model.leftForeground() }
        model.lastActiveAt = .now - 25 * 3600
        if awayMeanwhile { model.becameActive() }
        #expect(try await !model.unlockWithBiometrics())
        #expect(model.phase == .locked)
        #expect(!model.lockOffersBiometrics)
        try await model.unlock(pin: Words.pin)
        #expect(model.phase == .ready)
        await model.engine?.close()
    }

    private struct Words: SecretStore {
        static let pin = "123456"
        let hasMnemonic = true
        let requiresPIN = true
        func loadMnemonic(pin: String) throws -> String {
            guard pin == Self.pin else { throw SecretStoreFailure.wrongPIN }
            return abandon.joined(separator: " ")
        }
        func save(mnemonic: String, pin: String) throws {}
        func changePIN(from oldPIN: String, to newPIN: String) throws {}
        func deleteMnemonic() throws {}
    }
}
