import AgentKit
import Foundation
import os
import Testing
@testable import PeelAgent
import PeelCore
@testable import PeelTestSupport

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
        // Peel's own page, whatever way strut has it: only while nobody changed it.
        #expect(try Self.read(here(door: "repo")).installed?.untouched == true && Self.read(here(modified: true)).installed?.untouched == false)
        #expect(try Self.read(here(digest: old.digest)).isHere)
        // A page strut can't vouch for stays when the app goes, and a data type always does.
        func holding(_ item: String) -> String { here().replacing(#"{"modified":false}"#, with: item) }
        #expect(try Self.read(holding(#"{"kind":"concept"}"#)).installed?.replaceable == false)
        #expect(try Self.read(holding(#"{"kind":"concept"}"#)).installed?.untouched == false)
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

    /// A strut with version 0.1.0 in it. `import` and `installs`
    /// are its answers, nil for a failed one, and `after` what the file left there.
    private func replace(import imported: String?, installs: @escaping @Sendable (Int) -> String?, here after: String?, held: Bool = false) async throws -> (error: String?, asked: [String]) {
        let old = #"{"package":"acme/shop","version":"0.1.0","digest":"sha256:00","door":"install","source":{"ref":"file:/x"},"items":[]}"#
        let seen = OSAllocatedUnfairLock(initialState: (here: old as String?, polls: 0))
        let stub = try await HTTPStub { _, request in
            let line = (request.components(separatedBy: "\r\n").first ?? "").dropLast(" HTTP/1.1".count)
            let answer: String? = seen.withLock { now in
                switch line {
                case "DELETE /packages/acme/shop":
                    if held { return #"{"kept":[{"kind":"concept","name":"Shop"}]}"# }
                    now.here = nil
                    return #"{"kept":[]}"#
                case "POST /packages/import?install=true": now.here = after; return imported
                case "POST /packages/install": now.here = old; return #"{"install":{"id":"back"}}"#
                case "GET /packages/installs": now.polls += 1; return installs(now.polls).map { "{\"installs\":[\($0)]}" }
                case "GET /packages?light=1": return "{\"packages\":[\(now.here ?? "")]}"
                default: return nil
                }
            }
            return (answer == nil ? 500 : 200, answer ?? "{}")
        }
        defer { stub.stop() }
        let base = try #require(URL(string: "http://127.0.0.1:\(stub.port)"))
        let server = try #require(MemoryServer(base: base, key: "k"))
        var problem: String?
        do {
            try await AutomationsClient(server: server).addApp(Data("zip".utf8), Self.read("[\(old)]"), patience: .seconds(1))
        } catch { problem = "\(error)" }
        return (problem, stub.requests.compactMap { $0.components(separatedBy: " HTTP/1.1").first })
    }

    private static let new = #"{"package":"acme/shop","digest":"sha256:\#(String(repeating: "0123abcd", count: 8))"}"#

    @Test func aLostAnswerIsNoFailure() async throws {
        let slow: @Sendable (Int) -> String? = { poll in
            switch poll {
            case 1, 3: nil
            case 2: #"{"id":"i","status":"running"}"#
            default: #"{"id":"i","status":"done"}"#
            }
        }
        let polled = try await replace(import: #"{"install":{"id":"i"}}"#, installs: slow, here: Self.new)
        #expect(polled.error == nil && !polled.asked.contains("POST /packages/install"))
        // Not even that it began.
        let begun = try await replace(import: nil, installs: slow, here: Self.new)
        #expect(begun.error == nil && !begun.asked.contains("POST /packages/install"))
    }

    /// Stopped while strut still installs: the old one is not put back over it.
    @Test func stoppedPartwayPutsNothingBack() async throws {
        let old = #"{"package":"acme/shop","version":"0.1.0","digest":"sha256:00","door":"install","source":{"ref":"file:/x"},"items":[]}"#
        let polled = AsyncStream<Void>.makeStream()
        let stub = try await HTTPStub { _, request in
            switch (request.components(separatedBy: "\r\n").first ?? "").dropLast(" HTTP/1.1".count) {
            case "DELETE /packages/acme/shop": return (200, #"{"kept":[]}"#)
            case "POST /packages/import?install=true": return (200, #"{"install":{"id":"i"}}"#)
            case "GET /packages/installs":
                polled.continuation.yield()
                return (200, #"{"installs":[{"id":"i","status":"running"}]}"#)
            // Not in yet.
            case "GET /packages?light=1": return (200, #"{"packages":[]}"#)
            default: return (200, #"{"install":{"id":"back"}}"#)
            }
        }
        defer { stub.stop() }
        let base = try #require(URL(string: "http://127.0.0.1:\(stub.port)"))
        let client = AutomationsClient(server: try #require(MemoryServer(base: base, key: "k")))
        let app = try Self.read("[\(old)]")
        let adding = Task { try await client.addApp(Data("zip".utf8), app) }
        for await _ in polled.stream { break }
        adding.cancel()
        await #expect(throws: AutomationsClient.Unsure.self) { try await adding.value }
        #expect(!stub.requests.contains { $0.hasPrefix("POST /packages/install ") })
    }

    @Test func theOldOneComesBackOnlyWhenTheNewOneFailed() async throws {
        let failed = try await replace(import: #"{"install":{"id":"i"}}"#, installs: { _ in #"{"id":"i","status":"failed","error":"no such step"}"# }, here: nil)
        #expect(failed.error == "no such step" && failed.asked.contains("POST /packages/install"))
        // A page of it stayed, and nothing else: strut lists it still, and the rest is put back.
        let held = try await replace(import: nil, installs: { _ in #"{"id":"back","status":"done"}"# }, here: nil, held: true)
        #expect(held.error?.contains("still in use") == true && held.asked.contains("POST /packages/install"))
        #expect(!held.asked.contains("POST /packages/import?install=true"))
        // strut says nothing more: it may still be at it.
        let unsure = try await replace(import: #"{"install":{"id":"i"}}"#, installs: { _ in nil }, here: nil)
        #expect(unsure.error?.contains("still installing") == true && !unsure.asked.contains("POST /packages/install"))
    }
}
