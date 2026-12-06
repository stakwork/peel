import Foundation
import Testing
@testable import PeelCore

/// Silent cleanup of legacy Hive credentials kept by earlier builds (`Profile.deleteLegacyHive`).
struct LegacyHiveCleanupTests {
    @Test func deleteLegacyHiveRemovesHiveFileWithoutTouchingBoxes() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "legacy-hive-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let profile = Profile(developmentAt: folder)
        let hiveFile = folder.appendingPathComponent("hive")
        try Data("legacy-hive-token".utf8).write(to: hiveFile)
        try profile.boxes.write(Data("kept-boxes".utf8))

        profile.deleteLegacyHive()

        #expect(!FileManager.default.fileExists(atPath: hiveFile.path))
        #expect(try profile.boxes.read() == Data("kept-boxes".utf8))
    }

    @Test func removingTheAccountRemovesLegacyHiveFile() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "legacy-hive-delete-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let hiveFile = folder.appendingPathComponent("hive")
        try Data("legacy-hive-token".utf8).write(to: hiveFile)

        try Profile(developmentAt: folder).delete()

        #expect(!FileManager.default.fileExists(atPath: hiveFile.path))
    }
}
