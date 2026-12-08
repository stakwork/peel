import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport

/// What an earlier build kept of Hive is removed unsaid: its pairing's
/// credential (`Profile.deleteLegacyHive`), what the wallet granted its
/// workspaces (`Engine.forgetWalletConnections(ofWorkspaces:)`, named by
/// the pairing before it goes) and the apps pinned from them
/// (`Engine.forgetPinnedAppRecords`).
struct LegacyHiveCleanupTests {
    @Test func deleteLegacyHiveRemovesHiveFileWithoutTouchingBoxes() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "legacy-hive-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let profile = Profile(developmentAt: folder)
        let hiveFile = folder.appendingPathComponent("hive")
        try Data("legacy-hive-token".utf8).write(to: hiveFile)
        try profile.boxes.write(Data("kept-boxes".utf8))

        try profile.deleteLegacyHive()
        // Again, with nothing kept: none to remove is no failure.
        try profile.deleteLegacyHive()

        #expect(!FileManager.default.fileExists(atPath: hiveFile.path))
        #expect(try profile.boxes.read() == Data("kept-boxes".utf8))
    }

    /// What an earlier build kept of the apps pinned from Hive's workspaces
    /// (their names, titles and icons, in the account's settings) is
    /// cleared: disconnecting Hive wiped it, and there is no disconnect now.
    @Test func thePinnedWorkspaceAppsAnEarlierBuildKeptAreCleared() async throws {
        let profile = TempProfile()
        let storage = try registeredStorage(profile)
        try storage.set(#"[{"id":"@acme/board","peer":"acme","name":"board","title":"Board"}]"#, for: .pinnedAppRecords)
        let engine = try testEngine(storage)
        try await engine.forgetPinnedAppRecords()
        #expect(try storage.value(for: .pinnedAppRecords) == "")
        // Nothing kept: nothing written.
        let fresh = TempProfile()
        let empty = try registeredStorage(fresh)
        try await testEngine(empty).forgetPinnedAppRecords()
        #expect(try empty.value(for: .pinnedAppRecords) == nil)
    }

    /// The workspaces the kept pairing names, as an earlier build wrote
    /// it: their ids, the only thing read of it. Nothing kept, or
    /// something that is not a pairing, names none.
    @Test func theKeptPairingNamesItsWorkspaces() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "legacy-hive-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let profile = Profile(developmentAt: folder)
        #expect(profile.legacyHiveWorkspaces().isEmpty)
        let kept = #"{"actor":"tom-1","credential":"hivedev_x","deviceID":"d","deviceName":"Mac","errors":[],"hive":"https://hive.example","#
            + #""peers":[{"baseUrl":"https://acme.example/lab","id":"acme","token":"lab-peer.t"},{"baseUrl":"https://globex.example/lab","id":"globex","token":"t"}],"#
            + #""renewedAt":"2026-11-30T10:00:00Z"}"#
        try Data(kept.utf8).write(to: folder.appendingPathComponent("hive"))
        #expect(profile.legacyHiveWorkspaces() == ["acme", "globex"])
        try Data("not json".utf8).write(to: folder.appendingPathComponent("hive"))
        #expect(profile.legacyHiveWorkspaces().isEmpty)
    }

    /// A wallet connection is found by its key alone, and a linked Stadeum
    /// server goes on Peel's strut under its short name. So what was
    /// granted to a Hive workspace's apps (the Mac) and pages (the iPhone)
    /// goes with the pairing: left, a server that happens to be named as
    /// the workspace was would spend within that grant unasked. A linked
    /// server's, the person's own apps', and another peer whose id only
    /// starts the same stay.
    @Test func whatTheWalletGrantedAWorkspaceGoesWithThePairing() async throws {
        let profile = TempProfile()
        let storage = try registeredStorage(profile)
        func grant(_ scope: WalletScope) throws {
            try storage.saveWalletConnection(WalletConnection(
                key: scope.key, app: "board", title: "Board", place: "acme", methods: [], notificationTypes: [],
                maxAmountMsat: 50_000, renewal: .never, expiresAt: nil, overBudget: .ask, createdAt: 1))
        }
        let box = WalletScope.org(peer: "box:https://acme.example.com")
        let kept: [WalletScope] = [box, .app(peer: nil, name: "board"), .app(peer: "acme2", name: "board"), .org(peer: "globex")]
        for scope in [WalletScope.app(peer: "acme", name: "board"), .app(peer: "acme", name: "tools/ledger"), .org(peer: "acme")] + kept {
            try grant(scope)
        }
        let engine = try testEngine(storage)
        // An id that is no peer id names no workspace: nothing is matched by a prefix someone else chose.
        try await engine.forgetWalletConnections(ofWorkspaces: ["acme", "", "box:https://acme.example.com", "ac/me"])
        #expect(Set(try storage.walletConnections().map(\.key)) == Set(kept.map(\.key)))
    }
}
