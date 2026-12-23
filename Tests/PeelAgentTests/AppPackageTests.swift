import AgentKit
import Foundation
import Testing
@testable import PeelAgent

/// Add app: what a file's preview says, and what may be replaced.
struct AppPackageTests {
    private static let preview = """
    {"package":"acme/shop","version":"0.2.0","digest":"sha256:\(String(repeating: "0123abcd", count: 8))","description":"Sells\\nthings",
     "items":[{"kind":"app","name":"shop"},{"kind":"step","name":"a"},{"kind":"step","name":"b"}],
     "requires":{"secrets":["RUNNER_CONNECTION"],"optional":["SHOP_KEY"],"git":true,"pay":false}}
    """

    private static func read(_ installed: String = "[]") throws -> AppPackage {
        let here = try AgentKit.JSONValue(parsing: installed).array ?? []
        return try #require(AppPackage(try AgentKit.JSONValue(parsing: preview), installed: here))
    }

    @Test func thePreviewSaysWhatTheFileHoldsAndAsksFor() throws {
        let app = try Self.read()
        #expect(app.maker == "acme" && app.name == "shop" && app.version == "0.2.0")
        #expect(app.about?.contains("\n") == false)
        #expect(app.holds == ["app": 1, "step": 2])
        #expect(app.secrets == ["RUNNER_CONNECTION", "SHOP_KEY"] && app.asks == ["git"])
        #expect(app.installed == nil && !app.isHere)
        #expect(app.fingerprint.hasPrefix("0123 abcd 0123") && app.fingerprint.replacing(" ", with: "") == app.digest.dropFirst(7))
    }

    @Test func onlyAnUntouchedAppAPersonAddedIsReplaced() throws {
        func here(door: String = "install", modified: Bool = false, digest: String = "sha256:00") -> String {
            #"[{"package":"acme/other"},{"package":"acme/shop","version":"0.1.0","digest":"\#(digest)","door":"\#(door)","source":{"ref":"file:/x"},"items":[{"modified":\#(modified)}]}]"#
        }
        let old = try Self.read(here())
        #expect(old.installed?.version == "0.1.0" && old.installed?.replaceable == true && !old.isHere)
        #expect(try Self.read(here(door: "distro")).installed?.replaceable == false)
        #expect(try Self.read(here(door: "repo")).installed?.replaceable == false)
        #expect(try Self.read(here(modified: true)).installed?.replaceable == false)
        #expect(try Self.read(here(digest: old.digest)).isHere)
        // A page strut can't vouch for stays when the app goes, and a data type always does.
        func holding(_ item: String) -> String { here().replacing(#"{"modified":false}"#, with: item) }
        #expect(try Self.read(holding(#"{"kind":"concept"}"#)).installed?.replaceable == false)
        #expect(try Self.read(holding(#"{"kind":"concept","modified":false},{"kind":"type"}"#)).installed?.replaceable == true)
    }

    @Test func aFileThatBringsOtherAppsIsKnown() throws {
        func needs(_ packages: String) throws -> Bool {
            let text = Self.preview.replacing(#""git":true"#, with: #""packages":\#(packages)"#)
            return try #require(AppPackage(try AgentKit.JSONValue(parsing: text), installed: [])).needsOthers
        }
        #expect(try !Self.read().needsOthers && !needs("[]"))
        #expect(try needs(#"[{"package":"acme/more","digest":"sha256:00"}]"#) && needs(#"{"a":1}"#))
    }
}
