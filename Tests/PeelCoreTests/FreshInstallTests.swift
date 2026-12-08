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
}
