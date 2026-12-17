import Foundation
import Testing
import UniformTypeIdentifiers
@testable import PeelCore
@testable import PeelTestSupport
@testable import PeelUI

/// Offline tests for `AppModel`'s Authenticator gate, auto-lock, deep-link
/// queueing, and conflict-safe CRUD over a temporary development profile.
@MainActor @Suite(.timeLimit(.minutes(1)))
struct AuthenticatorStoreTests {
    private let temp = TempProfile()

    private struct StubPresence: AppPresence {
        var isFrontmost: Bool { true }
        var postsNotifications: Bool { false }
        var badgeFollowsPushWhileAway: Bool { false }
        func activate() {}
        func showBadge(_ count: Int) {}
        func openNotificationSettings() {}
        func playSound(named name: String) {}
    }

    private struct StubFiles: FilePicking {
        func open(prompt: String?, multiple: Bool, directories: Bool, types: [UTType]) -> [URL]? { nil }
        func saveLocation(named name: String) -> URL? { nil }
        func saveDirectory(prompt: String?) -> URL? { nil }
        func reveal(_ file: URL) {}
    }

    private struct StubPasteboard: Pasteboard {
        func copyImage(at file: URL) -> Bool { false }
        func clearSecret() {}
    }

    private struct StubPlayback: Playback {
        func play(_ id: Int64, file: URL) {}
        func closeFullScreen() {}
        func stop() {}
    }

    private final class StubWeb: WebPresenting {
        func openDocument(_ file: URL, named name: String) async throws {}
        func forgetWebsiteData() async {}
    }

    private struct StubCalls: CallProvider {
        var unavailable: String? { "no calls in test" }
        func join(_ ticket: CallTicket, link: CallLink, chat: String, title: String, camera: Bool, stay: Bool, includePeelWindows: Bool) throws -> any OngoingCall {
            throw PeelError("no calls")
        }
    }

    private func makeModel(suspendsInBackground: Bool = false) async throws -> (AppModel, Engine) {
        try FileManager.default.createDirectory(at: temp.url, withIntermediateDirectories: true)
        let profile = Profile(developmentAt: temp.url)
        let storage = try temp.storage()
        let engine = try testEngine(storage)
        await engine.configureAuthenticator(profile.authenticator)

        let platform = Platform(
            presence: StubPresence(),
            files: StubFiles(),
            pasteboard: StubPasteboard(),
            playback: StubPlayback(),
            web: { _ in StubWeb() },
            calls: StubCalls(),
            agent: nil,
            opensFirstChat: false,
            suspendsInBackground: suspendsInBackground
        )
        let model = AppModel(platform: platform, profile: profile)
        model.phase = .ready
        await model.attach(engine)
        return (model, engine)
    }

    @Test func gateFailsClosedAndUnlockLoadsAndLockWipesMemory() async throws {
        let (model, engine) = try await makeModel()

        let uri = try TOTPUri(issuer: "Stadeum DevOps", account: "tom@stakwork.com", secret: "AAISEM2EKVTHPCEZVK54ZXPO74ABCIRT")
        _ = try await engine.addAuthenticatorEntry(uri)

        // Locked by default: entries are NOT loaded into UI memory.
        #expect(!model.authenticatorUnlocked)
        #expect(model.authenticatorEntries.isEmpty)

        // Failed biometric check leaves Authenticator locked and memory empty.
        model.authenticatorGate = { _ in false }
        #expect(await !model.unlockAuthenticator())
        #expect(!model.authenticatorUnlocked)
        #expect(model.authenticatorEntries.isEmpty)

        // Passing biometric check unlocks and loads entries.
        model.authenticatorGate = { _ in true }
        #expect(await model.unlockAuthenticator())
        #expect(model.authenticatorUnlocked)
        #expect(model.authenticatorEntries.count == 1)
        #expect(model.authenticatorEntries[0].issuer == "Stadeum DevOps")

        // Switching apps on the Mac (no suspension) leaves Authenticator unlocked.
        model.leftForeground()
        #expect(model.authenticatorUnlocked)
        #expect(model.authenticatorEntries.count == 1)
        model.lockAuthenticator()

        // Re-unlock, then verify idle timeout auto-locks and wipes memory.
        #expect(await model.unlockAuthenticator(idleTimeout: .milliseconds(80)))
        #expect(model.authenticatorUnlocked)
        try await Task.sleep(for: .milliseconds(160))
        #expect(!model.authenticatorUnlocked)
        #expect(model.authenticatorEntries.isEmpty)

        // Re-unlock, then system sleep immediately locks.
        #expect(await model.unlockAuthenticator())
        model.systemWillSleep()
        #expect(!model.authenticatorUnlocked)
        #expect(model.authenticatorEntries.isEmpty)

        await engine.close()
    }

    @Test func backgroundingThePhoneLocksAndWipesMemory() async throws {
        let (model, engine) = try await makeModel(suspendsInBackground: true)
        let uri = try TOTPUri(issuer: "Stadeum DevOps", account: "tom@stakwork.com", secret: "AAISEM2EKVTHPCEZVK54ZXPO74ABCIRT")
        _ = try await engine.addAuthenticatorEntry(uri)

        model.authenticatorGate = { _ in true }
        #expect(await model.unlockAuthenticator())
        model.leftForeground()
        #expect(!model.authenticatorUnlocked)
        #expect(model.authenticatorEntries.isEmpty)

        await engine.close()
    }

    @Test func addingByHandSavesAtOnceUnlessItClashes() async throws {
        let (model, engine) = try await makeModel()
        model.authenticatorGate = { _ in true }
        #expect(await model.unlockAuthenticator())

        let uri = try TOTPUri(issuer: "Docker Hub", account: "tom@stakwork.com", secret: "AAISEM2EKVTHPCEZVK54ZXPO74ABCIRT")
        #expect(try await model.addAuthenticatorEntryUnlessConflict(uri) == .none)
        #expect(model.authenticatorEntries.map(\.issuer) == ["Docker Hub"])

        // Same name, new key: nothing saved, the clash comes back for the person's choice.
        let rekeyed = try TOTPUri(issuer: "Docker Hub", account: "tom@stakwork.com", secret: "JBSWY3DPEHPK3PXP")
        guard case .sameLabelDifferentSecret = try await model.addAuthenticatorEntryUnlessConflict(rekeyed) else {
            Issue.record("expected a same-label clash"); return
        }
        #expect(model.authenticatorEntries.count == 1)

        await engine.close()
    }

    @Test func deepLinksQueueWithoutSavingAndNeverLeakSecretsInNotices() async throws {
        let (model, engine) = try await makeModel()

        let secret = "AAISEM2EKVTHPCEZVK54ZXPO74ABCIRT"
        let validURL = try #require(URL(string: "otpauth://totp/Stadeum%20DevOps:tom%40stakwork.com?secret=\(secret)&issuer=Stadeum%20DevOps"))
        #expect(model.handleAuthenticatorURL(validURL))
        // Queued for explicit confirmation — never saved automatically!
        #expect(model.pendingAuthenticatorURI?.issuer == "Stadeum DevOps")
        #expect(try await engine.authenticatorEntries().isEmpty)
        let taken = model.takePendingAuthenticatorURI()
        #expect(taken?.secret == secret)
        #expect(model.pendingAuthenticatorURI == nil)

        // HOTP shows clear message and never leaks secret.
        let hotpURL = try #require(URL(string: "otpauth://hotp/GitHub:alice?secret=\(secret)&counter=1"))
        #expect(model.handleAuthenticatorURL(hotpURL))
        #expect(model.pendingAuthenticatorURI == nil)
        #expect(model.notice == "Counter-based (HOTP) codes aren't supported yet.")
        #expect(model.notice?.contains(secret) == false)

        // Migration URI refused with clear message and no leak.
        let migURL = try #require(URL(string: "otpauth-migration://offline?data=\(secret)"))
        #expect(model.handleAuthenticatorURL(migURL))
        #expect(model.notice?.contains(secret) == false)

        // Unrelated schemes are ignored.
        let other = try #require(URL(string: "https://example.com"))
        #expect(!model.handleAuthenticatorURL(other))

        await engine.close()
    }

    @Test func addConflictAndDeleteThroughAppModel() async throws {
        let (model, engine) = try await makeModel()
        model.authenticatorGate = { _ in true }
        #expect(await model.unlockAuthenticator())

        let first = try TOTPUri(issuer: "GitHub", account: "tom", secret: "JBSWY3DPEHPK3PXP")
        let added = try await model.addAuthenticatorEntry(first)
        #expect(model.authenticatorEntries.count == 1)

        // Conflict check detects same-label different secret.
        let rotated = try TOTPUri(issuer: "GitHub", account: "tom", secret: "AAISEM2EKVTHPCEZVK54ZXPO74ABCIRT")
        #expect(try await model.checkAuthenticatorConflict(for: rotated) == .sameLabelDifferentSecret(existing: added))

        // Replace updates existing entry in place.
        let replaced = try await model.addAuthenticatorEntry(rotated, resolution: .replace(id: added.id))
        #expect(replaced.id == added.id)
        #expect(model.authenticatorEntries.count == 1)
        #expect(model.authenticatorEntries[0].secret == rotated.secret)

        // Delete removes it cleanly.
        try await model.deleteAuthenticatorEntry(id: added.id)
        #expect(model.authenticatorEntries.isEmpty)

        await engine.close()
    }
}
