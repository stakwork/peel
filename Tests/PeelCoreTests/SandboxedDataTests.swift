#if os(macOS)
import Foundation
import Testing
@testable import PeelCore

/// The Mac download replaces a sandboxed Peel with the same bundle ID
/// (`SandboxedData`): it must open that Peel's account, and nothing it does,
/// or fails to do, may leave the shared Keychain to `FreshInstall`'s wipe.
struct SandboxedDataTests {
    private final class Wiper: KeychainWiping, @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var wipes: Int { lock.withLock { count } }
        func deleteAll(services: [String]) throws { lock.withLock { count += 1 } }
    }

    /// A home with a sandboxed Peel's container: one account's database,
    /// its settings with the install marker, and the web pane's store.
    private struct Home {
        let url = FileManager.default.temporaryDirectory.appending(path: "sandboxed-\(UUID().uuidString)")
        let bundleID = "test.peel.sandboxed-\(UUID().uuidString)"
        var container: URL { url.appending(path: "Library/Containers/\(bundleID)/Data/Library") }
        var outside: URL { url.appending(path: "Library/Application Support/Peel") }
        let defaults: UserDefaults

        init() throws {
            defaults = UserDefaults(suiteName: bundleID)!
            let fm = FileManager.default
            let peel = container.appending(path: "Application Support/Peel")
            try fm.createDirectory(at: peel.appending(path: "default"), withIntermediateDirectories: true)
            try Data("db".utf8).write(to: peel.appending(path: "default/peel.sqlite"))
            try fm.createDirectory(at: container.appending(path: "WebKit/WebsiteData"), withIntermediateDirectories: true)
            try Data("cookie".utf8).write(to: container.appending(path: "WebKit/WebsiteData/store"))
            let prefs = container.appending(path: "Preferences")
            try fm.createDirectory(at: prefs, withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: [FreshInstall.markerKey: true, "pin": 4], format: .binary, options: 0)
                .write(to: prefs.appending(path: "\(bundleID).plist"))
        }

        /// What another build's Talk kept, beside its folder.
        var talk: URL { url.appending(path: "Library/Application Support/talk_history") }

        /// Another build's account outside, and a conversation of it.
        func holdOtherData() throws {
            for folder in [outside.appending(path: "default"), talk] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            try Data("other-db".utf8).write(to: outside.appending(path: "default/peel.sqlite"))
            try Data("said".utf8).write(to: talk.appending(path: "one.json"))
        }

        func bringOut(othersRunning: Bool = false, hasAccount: Bool = false) throws -> Bool {
            try SandboxedData.bringOut(
                home: url, bundleID: bundleID, defaults: defaults,
                othersRunning: othersRunning, hasAccount: { hasAccount }
            )
        }

        func remove() {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: container.appending(path: "Application Support").path)
            defaults.removePersistentDomain(forName: bundleID)
            try? FileManager.default.removeItem(at: url)
        }
    }

    @Test func theAccountComesOutAndTheKeychainIsNeverWiped() throws {
        let home = try Home()
        defer { home.remove() }
        #expect(try home.bringOut())
        #expect(FileManager.default.contents(atPath: home.outside.appending(path: "default/peel.sqlite").path) == Data("db".utf8))
        #expect(home.defaults.integer(forKey: "pin") == 4)
        // A sandboxed WebKit's stores are at the container's WebKit; outside, under the bundle ID.
        #expect(FileManager.default.fileExists(atPath: home.url.appending(path: "Library/WebKit/\(home.bundleID)/WebsiteData/store").path))
        // The container keeps its copy: the sandboxed Peel still opens.
        #expect(FileManager.default.fileExists(atPath: home.container.appending(path: "Application Support/Peel/default/peel.sqlite").path))
        let wiper = Wiper()
        #expect(!FreshInstall.run(directory: home.outside.appending(path: "default"), defaults: home.defaults, wiper: wiper))
        #expect(wiper.wipes == 0)
    }

    /// A container it may not read must stop the launch, never pass for
    /// "nothing to bring out" (after which the wipes would run).
    @Test func anUnreadableContainerStopsTheLaunch() throws {
        let home = try Home()
        defer { home.remove() }
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: home.container.appending(path: "Application Support").path)
        #expect(throws: PeelError.self) { try home.bringOut() }
        #expect(!home.defaults.bool(forKey: SandboxedData.doneKey))
    }

    /// Stops with something the person can act on, copying nothing: another
    /// build's account database where Peel's folder goes, or the sandboxed Peel
    /// still running (its database mid-write).
    @Test(arguments: [SandboxedData.Stop.otherDataOutside, .otherPeelRunning])
    func stops(_ stop: SandboxedData.Stop) throws {
        let home = try Home()
        defer { home.remove() }
        if stop == .otherDataOutside {
            try FileManager.default.createDirectory(at: home.outside.appending(path: "default"), withIntermediateDirectories: true)
            try Data("other-db".utf8).write(to: home.outside.appending(path: "default/peel.sqlite"))
        }
        #expect(throws: stop) { try home.bringOut(othersRunning: stop == .otherPeelRunning) }
        if stop == .otherDataOutside {
            #expect(FileManager.default.contents(atPath: home.outside.appending(path: "default/peel.sqlite").path) == Data("other-db".utf8))
        } else {
            #expect(!FileManager.default.fileExists(atPath: home.outside.appending(path: "default/peel.sqlite").path))
        }
        #expect(!home.defaults.bool(forKey: SandboxedData.doneKey))
    }

    /// TestFlight Peel on a Mac where the download holds the account stops
    /// before `FreshInstall` could wipe the words they share; the download
    /// never stops on its own marker; an erased account leaves none.
    @Test(arguments: [(true, true, true), (false, true, false), (true, false, false)])
    func aSandboxedPeelStopsWhereTheDownloadHoldsTheAccount(sandboxed: Bool, marked: Bool, stops: Bool) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "held-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let profile = Profile(developmentAt: dir)
        if marked { try profile.heldOutsideSandbox.write(Data("1".utf8)) }
        #expect(SandboxedData.heldOutside(profile, sandboxed: sandboxed) == stops)
        try profile.delete()
        #expect(!SandboxedData.heldOutside(profile, sandboxed: true))
    }

    /// An account erased in the download does not come back from the
    /// container, and a launch that stopped after the copy landed but
    /// before it was recorded knows the copy for its own.
    @Test func itRunsOnce() throws {
        let home = try Home()
        defer { home.remove() }
        #expect(try home.bringOut())
        home.defaults.removeObject(forKey: SandboxedData.doneKey)
        #expect(try !home.bringOut())
        #expect(home.defaults.bool(forKey: SandboxedData.doneKey))
        try FileManager.default.removeItem(at: home.outside)
        #expect(try !home.bringOut())
        #expect(!FileManager.default.fileExists(atPath: home.outside.path))
    }

    /// A stale `doneKey` (cached in `cfprefsd` after an earlier switch) must
    /// not skip migration when the container still holds `default/peel.sqlite`,
    /// the outside folder has none, and the shared Keychain still holds the account.
    @Test func staleDoneKeyStillMigratesWhenKeychainHasAccount() throws {
        let home = try Home()
        defer { home.remove() }
        home.defaults.set(true, forKey: SandboxedData.doneKey)
        #expect(try home.bringOut(hasAccount: true))
        #expect(FileManager.default.contents(atPath: home.outside.appending(path: "default/peel.sqlite").path) == Data("db".utf8))
        #expect(FileManager.default.fileExists(atPath: home.outside.appending(path: SandboxedData.markerFile).path))
        #expect(home.defaults.bool(forKey: SandboxedData.doneKey))
    }

    /// Intentional account deletion (`Profile.delete()`) clears the Keychain
    /// mnemonic while leaving the container untouched; a stale `doneKey` must
    /// not bring the deleted account back.
    @Test func staleDoneKeyRespectsIntentionalAccountDeletion() throws {
        let home = try Home()
        defer { home.remove() }
        #expect(try home.bringOut(hasAccount: true))
        // `Profile.delete()` removes `outside/default` and deletes the Keychain mnemonic.
        try FileManager.default.removeItem(at: home.outside.appending(path: "default"))
        #expect(try !home.bringOut(hasAccount: false))
        #expect(!FileManager.default.fileExists(atPath: home.outside.appending(path: "default/peel.sqlite").path))
    }

    /// If `~/Library/Application Support/Peel` already exists without the
    /// marker but contains only `Diagnostics/` (created by `CrashRecorder.install()`),
    /// migration merges the container's items in and preserves `Diagnostics/`.
    @Test func diagnosticsOnlyOutsideFolderAllowsMigration() throws {
        let home = try Home()
        defer { home.remove() }
        let outsideDiagnostics = home.outside.appending(path: "Diagnostics", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: outsideDiagnostics, withIntermediateDirectories: true)
        try Data("new-ring".utf8).write(to: outsideDiagnostics.appending(path: "ring.log"))

        #expect(try home.bringOut())
        #expect(FileManager.default.contents(atPath: home.outside.appending(path: "default/peel.sqlite").path) == Data("db".utf8))
        #expect(FileManager.default.contents(atPath: outsideDiagnostics.appending(path: "ring.log").path) == Data("new-ring".utf8))
        #expect(FileManager.default.fileExists(atPath: home.outside.appending(path: SandboxedData.markerFile).path))
        #expect(home.defaults.bool(forKey: SandboxedData.doneKey))
    }

    /// An empty outside folder without the marker also allows migration.
    @Test func emptyOutsideFolderAllowsMigration() throws {
        let home = try Home()
        defer { home.remove() }
        try FileManager.default.createDirectory(at: home.outside, withIntermediateDirectories: true)

        #expect(try home.bringOut())
        #expect(FileManager.default.contents(atPath: home.outside.appending(path: "default/peel.sqlite").path) == Data("db".utf8))
        #expect(FileManager.default.fileExists(atPath: home.outside.appending(path: SandboxedData.markerFile).path))
    }

    /// Combined regression: stale `doneKey` with a `Diagnostics/`-only outside
    /// folder and an active Keychain account still migrates safely.
    @Test func staleDoneKeyWithDiagnosticsOnlyOutsideFolderMigrates() throws {
        let home = try Home()
        defer { home.remove() }
        home.defaults.set(true, forKey: SandboxedData.doneKey)
        let outsideDiagnostics = home.outside.appending(path: "Diagnostics", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: outsideDiagnostics, withIntermediateDirectories: true)
        try Data("diag".utf8).write(to: outsideDiagnostics.appending(path: "ring.log"))

        #expect(try home.bringOut(hasAccount: true))
        #expect(FileManager.default.contents(atPath: home.outside.appending(path: "default/peel.sqlite").path) == Data("db".utf8))
        #expect(FileManager.default.contents(atPath: outsideDiagnostics.appending(path: "ring.log").path) == Data("diag".utf8))
        #expect(FileManager.default.fileExists(atPath: home.outside.appending(path: SandboxedData.markerFile).path))
    }

    /// A developer Mac with `dev/` or `Bridge/` in `~/Library/Application Support/Peel`
    /// but no `default/peel.sqlite` auto-migrates TestFlight's `default/` cleanly
    /// and preserves all existing folders untouched.
    @Test func outsideWithDevFolderAndNoDefaultDatabaseMigratesAndPreservesDev() throws {
        let home = try Home()
        defer { home.remove() }
        let devProfile = home.outside.appending(path: "dev/local", directoryHint: .isDirectory)
        let bridgeDir = home.outside.appending(path: "Bridge", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: devProfile, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bridgeDir, withIntermediateDirectories: true)
        try Data("dev-db".utf8).write(to: devProfile.appending(path: "peel.sqlite"))
        try Data("bridge-state".utf8).write(to: bridgeDir.appending(path: "state.json"))

        #expect(try home.bringOut())
        #expect(FileManager.default.contents(atPath: home.outside.appending(path: "default/peel.sqlite").path) == Data("db".utf8))
        #expect(FileManager.default.contents(atPath: devProfile.appending(path: "peel.sqlite").path) == Data("dev-db".utf8))
        #expect(FileManager.default.contents(atPath: bridgeDir.appending(path: "state.json").path) == Data("bridge-state".utf8))
        #expect(FileManager.default.fileExists(atPath: home.outside.appending(path: SandboxedData.markerFile).path))
        #expect(home.defaults.bool(forKey: SandboxedData.doneKey))
    }

    /// A container left with no account has nothing to choose: the shared
    /// Keychain's words are the outside account's, and it stays. With no words
    /// either, whose data that is stays a question.
    @Test func theOnlyAccountStaysWhereItIs() throws {
        let home = try Home()
        defer { home.remove() }
        try FileManager.default.removeItem(at: home.container.appending(path: "Application Support/Peel/default/peel.sqlite"))
        try FileManager.default.createDirectory(at: home.outside.appending(path: "default"), withIntermediateDirectories: true)
        try Data("other-db".utf8).write(to: home.outside.appending(path: "default/peel.sqlite"))

        #expect(throws: SandboxedData.Stop.otherDataOutside) { try home.bringOut(hasAccount: false) }
        #expect(try !home.bringOut(hasAccount: true))
        #expect(FileManager.default.contents(atPath: home.outside.appending(path: "default/peel.sqlite").path) == Data("other-db".utf8))
        #expect(home.defaults.bool(forKey: SandboxedData.doneKey))
    }

    /// "Use TestFlight data" backs up the conflicting outside folder to a
    /// timestamped sibling, with the conversations its Talk kept beside it,
    /// migrates TestFlight's data cleanly, and marks done.
    @Test func useTestFlightDataBacksUpOutsideAndMigrates() throws {
        let home = try Home()
        defer { home.remove() }
        try home.holdOtherData()

        let backup = try SandboxedData.useTestFlightData(
            home: home.url, bundleID: home.bundleID, defaults: home.defaults, othersRunning: false
        )
        #expect(backup.lastPathComponent.hasPrefix("Peel.backup-"))
        #expect(FileManager.default.contents(atPath: backup.appending(path: "default/peel.sqlite").path) == Data("other-db".utf8))
        #expect(FileManager.default.contents(atPath: backup.appending(path: "talk_history/one.json").path) == Data("said".utf8))
        #expect(!FileManager.default.fileExists(atPath: home.talk.path))
        #expect(FileManager.default.contents(atPath: home.outside.appending(path: "default/peel.sqlite").path) == Data("db".utf8))
        #expect(FileManager.default.fileExists(atPath: home.outside.appending(path: SandboxedData.markerFile).path))
        #expect(home.defaults.bool(forKey: SandboxedData.doneKey))
    }

    /// "Sign up or restore" backs up the conflicting outside folder, wipes the
    /// Keychain via the wiper, creates a marked empty outside folder, and sets
    /// `doneKey` and `FreshInstall.markerKey` so Peel opens to Sign Up / Restore.
    @Test func startFreshBacksUpOutsideClearsKeychainAndMarksDone() throws {
        let home = try Home()
        defer { home.remove() }
        try home.holdOtherData()
        let wiper = Wiper()

        let backup = try SandboxedData.startFresh(home: home.url, defaults: home.defaults, wiper: wiper)
        #expect(backup.lastPathComponent.hasPrefix("Peel.backup-"))
        #expect(FileManager.default.contents(atPath: backup.appending(path: "default/peel.sqlite").path) == Data("other-db".utf8))
        #expect(FileManager.default.contents(atPath: backup.appending(path: "talk_history/one.json").path) == Data("said".utf8))
        #expect(!FileManager.default.fileExists(atPath: home.talk.path))
        #expect(wiper.wipes == 1)
        #expect(FileManager.default.fileExists(atPath: home.outside.appending(path: SandboxedData.markerFile).path))
        #expect(!FileManager.default.fileExists(atPath: home.outside.appending(path: "default/peel.sqlite").path))
        #expect(home.defaults.bool(forKey: SandboxedData.doneKey))
        #expect(home.defaults.object(forKey: FreshInstall.markerKey) != nil)
    }
}
#endif
