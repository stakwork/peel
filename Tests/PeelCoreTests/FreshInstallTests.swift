import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport

/// A deleted app leaves its Keychain behind (`FreshInstall`): a new install
/// clears it, an update never does.
struct FreshInstallTests {
    private final class Wiper: KeychainWiping, @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [[String]] = []
        let fails: Bool
        init(fails: Bool = false) { self.fails = fails }
        var wipes: [[String]] { lock.withLock { calls } }
        func deleteAll(services: [String]) throws {
            lock.withLock { calls.append(services) }
            if fails { throw PeelError("no") }
        }
    }

    private func folder(withDatabase: Bool) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "fresh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        if withDatabase { try Data().write(to: url.appendingPathComponent("peel.sqlite")) }
        return url
    }

    private func defaults() -> UserDefaults {
        let name = "fresh-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func aNewInstallIsWipedAndMarked() throws {
        let dir = try folder(withDatabase: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (store, wiper) = (defaults(), Wiper())
        #expect(FreshInstall.run(directory: dir, defaults: store, wiper: wiper))
        #expect(wiper.wipes.count == 1)
        #expect(store.object(forKey: FreshInstall.markerKey) != nil)
        // An earlier build's Hive pairing and the push key are among what goes.
        #expect(wiper.wipes[0].contains("dev.peel.hive") && wiper.wipes[0].contains("peel-push"))
        #expect(wiper.wipes[0].contains("dev.peel") && wiper.wipes[0].contains("dev.peel.pin"))
    }

    @Test func anUpdateOnlyGetsTheMarker() throws {
        let dir = try folder(withDatabase: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (store, wiper) = (defaults(), Wiper())
        #expect(!FreshInstall.run(directory: dir, defaults: store, wiper: wiper))
        #expect(wiper.wipes.isEmpty)
        #expect(store.object(forKey: FreshInstall.markerKey) != nil)
    }

    @Test func aMarkedInstallIsLeftAlone() throws {
        let dir = try folder(withDatabase: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (store, wiper) = (defaults(), Wiper())
        store.set(true, forKey: FreshInstall.markerKey)
        #expect(!FreshInstall.run(directory: dir, defaults: store, wiper: wiper))
        #expect(wiper.wipes.isEmpty)
    }

    @Test func aFailedWipeLeavesNoMarkerSoItIsTriedAgain() throws {
        let dir = try folder(withDatabase: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (store, wiper) = (defaults(), Wiper(fails: true))
        #expect(!FreshInstall.run(directory: dir, defaults: store, wiper: wiper))
        #expect(store.object(forKey: FreshInstall.markerKey) == nil)
    }

    @Test func aDevelopmentProfileIsNeverWiped() throws {
        let dir = try folder(withDatabase: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (store, wiper) = (defaults(), Wiper())
        #expect(!FreshInstall.run(profile: Profile(developmentAt: dir), defaults: store, wiper: wiper))
        #expect(wiper.wipes.isEmpty && store.object(forKey: FreshInstall.markerKey) == nil)
    }

    #if os(macOS)
    private func homeWithContainerDatabase(bundleID: String) throws -> URL {
        let home = FileManager.default.temporaryDirectory.appending(path: "fresh-home-\(UUID().uuidString)")
        let containerDefault = home.appending(
            path: "Library/Containers/\(bundleID)/Data/Library/Application Support/Peel/default",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: containerDefault, withIntermediateDirectories: true)
        try Data("db".utf8).write(to: containerDefault.appendingPathComponent("peel.sqlite"))
        return home
    }

    @Test func unsandboxedRunRefusesToWipeWhenContainerDatabaseExists() throws {
        let bundleID = "test.peel.fresh-\(UUID().uuidString)"
        let home = try homeWithContainerDatabase(bundleID: bundleID)
        let dir = try folder(withDatabase: false)
        defer {
            try? FileManager.default.removeItem(at: home)
            try? FileManager.default.removeItem(at: dir)
        }
        let (store, wiper) = (defaults(), Wiper())
        #expect(!FreshInstall.run(directory: dir, defaults: store, wiper: wiper, home: home, bundleID: bundleID, sandboxed: false))
        #expect(wiper.wipes.isEmpty)
        #expect(store.object(forKey: FreshInstall.markerKey) == nil)
    }

    @Test func runStillWipesWhenSandboxedOrWithoutContainerDatabase() throws {
        let bundleID = "test.peel.fresh-\(UUID().uuidString)"
        let home = try homeWithContainerDatabase(bundleID: bundleID)
        let emptyHome = FileManager.default.temporaryDirectory.appending(path: "fresh-empty-\(UUID().uuidString)")
        let dir = try folder(withDatabase: false)
        defer {
            try? FileManager.default.removeItem(at: home)
            try? FileManager.default.removeItem(at: emptyHome)
            try? FileManager.default.removeItem(at: dir)
        }
        let (storeSandboxed, wiperSandboxed) = (defaults(), Wiper())
        #expect(FreshInstall.run(directory: dir, defaults: storeSandboxed, wiper: wiperSandboxed, home: home, bundleID: bundleID, sandboxed: true))
        #expect(wiperSandboxed.wipes.count == 1)

        let (storeNoContainer, wiperNoContainer) = (defaults(), Wiper())
        #expect(FreshInstall.run(directory: dir, defaults: storeNoContainer, wiper: wiperNoContainer, home: emptyHome, bundleID: bundleID, sandboxed: false))
        #expect(wiperNoContainer.wipes.count == 1)
    }

    @Test func unsandboxedClearLeftoversRefusesToWipeWhenContainerDatabaseExists() throws {
        let bundleID = "test.peel.fresh-\(UUID().uuidString)"
        let home = try homeWithContainerDatabase(bundleID: bundleID)
        let dir = try folder(withDatabase: false)
        defer {
            try? FileManager.default.removeItem(at: home)
            try? FileManager.default.removeItem(at: dir)
        }
        var deleted = 0
        #expect(!FreshInstall.clearLeftovers(
            kind: .app, hasAccount: true, directory: dir,
            home: home, bundleID: bundleID, sandboxed: false,
            delete: { deleted += 1 }
        ))
        #expect(deleted == 0)
    }

    /// The Mac download moved the folder of a build from the repository aside.
    /// Opened next, that build keeps its words: the backup needs them.
    @Test func wordsWhoseFolderWasSetAsideAreNoLeftovers() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "fresh-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = home.appending(path: "Library/Application Support/Peel/default", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("db".utf8).write(to: folder.appendingPathComponent("peel.sqlite"))
        _ = try SandboxedData.backupOutside(home: home)
        var deleted = 0
        #expect(!FreshInstall.clearLeftovers(
            kind: .app, hasAccount: true, directory: folder,
            home: home, bundleID: "test.peel.fresh", sandboxed: false,
            delete: { deleted += 1 }
        ))
        #expect(deleted == 0)
    }

    @Test func clearLeftoversWipesWhenSandboxedOrWithoutContainerDatabase() throws {
        let bundleID = "test.peel.fresh-\(UUID().uuidString)"
        let home = try homeWithContainerDatabase(bundleID: bundleID)
        let emptyHome = FileManager.default.temporaryDirectory.appending(path: "fresh-empty-\(UUID().uuidString)")
        let dir = try folder(withDatabase: false)
        defer {
            try? FileManager.default.removeItem(at: home)
            try? FileManager.default.removeItem(at: emptyHome)
            try? FileManager.default.removeItem(at: dir)
        }
        var deletedSandboxed = 0
        #expect(FreshInstall.clearLeftovers(
            kind: .app, hasAccount: true, directory: dir,
            home: home, bundleID: bundleID, sandboxed: true,
            delete: { deletedSandboxed += 1 }
        ))
        #expect(deletedSandboxed == 1)

        var deletedNoContainer = 0
        #expect(FreshInstall.clearLeftovers(
            kind: .app, hasAccount: true, directory: dir,
            home: emptyHome, bundleID: bundleID, sandboxed: false,
            delete: { deletedNoContainer += 1 }
        ))
        #expect(deletedNoContainer == 1)
    }
    #endif
}
