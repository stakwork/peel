#if os(macOS)
import Foundation
import Security
import Testing
@testable import PeelCore

/// The Mac download updates itself (`MacUpdate`): only to a newer build of
/// the feed's own repository, only to Peel signed as this one is, checked
/// again in place, and never leaving the person without Peel.
struct MacUpdateTests {
    private static let feed = URL(string: "https://github.com/stakwork/peel/releases/latest/download/latest.json")!

    private static func feed(build: Int = 60, zip: String = "https://github.com/stakwork/peel/releases/download/mac-60/Peel.zip",
                             dmg: String = "https://github.com/stakwork/peel/releases/download/mac-60/Peel.dmg") -> Data {
        Data(#"{"build": \#(build), "zip": "\#(zip)", "dmg": "\#(dmg)"}"#.utf8)
    }

    @Test(arguments: [(59, true), (60, false), (61, false)])
    func onlyANewerBuildIsAnUpdate(current: Int, updates: Bool) throws {
        let release = try MacUpdate.newer(than: current, in: Self.feed(), feed: Self.feed)
        #expect((release != nil) == updates)
        if updates { #expect(release?.build == 60) }
    }

    /// The disk image is opened in the browser unchecked, so the feed may
    /// name only this repository's release assets.
    @Test(arguments: [
        "https://example.com/Peel.dmg",
        "http://github.com/stakwork/peel/releases/download/mac-60/Peel.dmg",
        "https://github.com/stakwork/peel/releases/download/../../../other/repo/releases/download/x/Peel.dmg",
        "file:///Users/someone/Peel.command",
    ])
    func aFeedNamingAnythingElseIsRefused(dmg: String) {
        #expect(throws: PeelError.self) { try MacUpdate.newer(than: 59, in: Self.feed(dmg: dmg), feed: Self.feed) }
    }

    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "mac-update-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A bundle `id` at `dir/Peel.app`, its executable a copy of `true`;
    /// signed ad hoc when `signed`, which returns its designated requirement.
    @discardableResult
    private func bundle(_ id: String, in dir: URL, signed: Bool) throws -> String? {
        let contents = dir.appending(path: "Peel.app/Contents", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: contents.appending(path: "MacOS"), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": id, "CFBundleVersion": "60",
                                                              "CFBundleExecutable": "Peel"], format: .xml, options: 0)
            .write(to: contents.appending(path: "Info.plist"))
        try FileManager.default.copyItem(at: URL(filePath: "/usr/bin/true"), to: contents.appending(path: "MacOS/Peel"))
        guard signed else { return nil }
        let codesign = Process()
        codesign.executableURL = URL(filePath: "/usr/bin/codesign")
        codesign.arguments = ["-s", "-", "--force", dir.appending(path: "Peel.app").path]
        codesign.standardError = FileHandle.nullDevice
        try codesign.run()
        codesign.waitUntilExit()
        var code: SecStaticCode?
        var requirement: SecRequirement?
        var text: CFString?
        #expect(SecStaticCodeCreateWithPath(dir.appending(path: "Peel.app") as CFURL, [], &code) == errSecSuccess)
        #expect(SecCodeCopyDesignatedRequirement(code!, [], &requirement) == errSecSuccess)
        #expect(SecRequirementCopyString(requirement!, [], &text) == errSecSuccess)
        return text as String?
    }

    /// A bundle with the right ID and build but no signature is refused.
    @Test func anUnsignedUpdateIsRefused() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        try bundle("com.sphinx.peel", in: dir, signed: false)
        var requirement: SecRequirement?
        #expect(SecRequirementCreateWithString("anchor apple generic" as CFString, [], &requirement) == errSecSuccess)
        #expect(throws: PeelError.self) {
            try MacUpdate.verify(dir.appending(path: "Peel.app"), build: 60, bundleID: "com.sphinx.peel", requirement: requirement!)
        }
    }

    enum NewApp: CaseIterable { case satisfies, failsTheCheck, missing }

    /// What `replace` leaves at the app's place once the waited-for process
    /// is gone: the new app only when it is there and satisfies the
    /// requirement in place, else the old one, and nothing set aside.
    @Test(arguments: NewApp.allCases)
    func theSwap(new: NewApp) async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        try bundle("test.peel.old", in: dir, signed: false)
        let current = dir.appending(path: "Peel.app"), newDir = dir.appending(path: "new")
        var requirement = "anchor apple generic"
        if new != .missing, let own = try bundle("test.peel.new", in: newDir, signed: true), new == .satisfies {
            requirement = own
        }
        let peel = Process()
        peel.executableURL = URL(filePath: "/bin/sleep")
        peel.arguments = ["0.3"]
        try peel.run()
        let opened = dir.appending(path: "opened")
        let opener = dir.appending(path: "opener.sh")
        try Data("#!/bin/sh\necho \"$1\" > '\(opened.path)'\n".utf8).write(to: opener)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: opener.path)
        try MacUpdate.replace(current, with: newDir.appending(path: "Peel.app"), after: peel.processIdentifier,
                              requirement: requirement, opener: opener.path)
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: opened.path) {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(FileManager.default.fileExists(atPath: opened.path))
        #expect(Bundle(url: current)?.infoDictionary?["CFBundleIdentifier"] as? String == (new == .satisfies ? "test.peel.new" : "test.peel.old"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".app") } == ["Peel.app"])
    }
}
#endif
