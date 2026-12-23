import CryptoKit
import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport

/// strut-run's own fixtures (`StrutRunVectors`, copied from its
/// docs/fixtures): the bytes its runner signs and hashes, and what it
/// refuses. Peel must agree on both, or it signs what nobody runs or shows
/// what the runner reads differently.
struct RunFixtureTests {
    private struct Setting: Decodable { let now: Int64, server: String }
    private struct Texts: Decodable {
        struct Good: Decodable { let name, json, canonical, sha256: String }
        struct Bad: Decodable { let name, json: String }
        let canonical: [Good], refused: [Bad]
    }
    private struct Refused: Decodable {
        struct Case: Decodable { let name, code, kind, key, json: String }
        let cases: [Case]
    }

    private static func data(_ name: String) throws -> Data {
        try Data(contentsOf: #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "StrutRunVectors")))
    }
    private static func list(_ name: String) throws -> [[String: SignedJSON]] {
        try #require(SignedJSON(data(name)).array).map { try #require($0.object) }
    }
    private static func decoded<T: Decodable>(_ name: String) throws -> T { try JSONDecoder().decode(T.self, from: data(name)) }

    private let server: String
    private let trust: BaklavaTrust
    private let now: Date

    init() throws {
        let setting: Setting = try Self.decoded("trust")
        server = setting.server
        now = Date(timeIntervalSince1970: TimeInterval(setting.now))
        trust = try BaklavaTrust(#require(SignedJSON(Self.data("trust")).object?["trust"]))
    }

    private static func signed() throws -> [[String: SignedJSON]] {
        try #require(SignedJSON(data("signed")).object?["signed"]?.array).map { try #require($0.object) }
    }
    private func message(_ name: String) throws -> SignedJSON {
        try #require(Self.signed().first { $0["name"] == .string(name) }?["message"])
    }

    @Test func readsAndWritesTheSameJSON() throws {
        let texts: Texts = try Self.decoded("json")
        for good in texts.canonical {
            let read = try SignedJSON(Data(good.json.utf8)).canonical
            #expect(read == Data(good.canonical.utf8) && SHA256.hash(data: read).hex == good.sha256, "\(good.name)")
        }
        for bad in texts.refused {
            #expect(throws: (any Error).self, "\(bad.name)") { try SignedJSON(Data(bad.json.utf8)) }
        }
        #expect(!texts.canonical.isEmpty && !texts.refused.isEmpty)
    }

    /// Every grant's layers have the same bytes and ids; those that name a
    /// secp256k1 key are refused whole, since Peel cannot check one.
    @Test func readsTheSameGrants() throws {
        var held = 0
        for each in try Self.list("grants") {
            let name = try #require(each["name"]?.string), json = try #require(each["grant"])
            if String(decoding: json.canonical, as: UTF8.self).contains("secp256k1") {
                #expect(throws: (any Error).self, "\(name)") { try RunPermission(json) }
                continue
            }
            let permission = try RunPermission(json)
            #expect(permission.grant.layers.map(\.id) == each["layers"]?.array?.compactMap { $0.object?["id"]?.string }, "\(name)")
            try permission.check(trust, now: now)
            held += 1
        }
        #expect(held == 5)
    }

    @Test func readsWhatPeopleSigned() throws {
        var held = 0
        for each in try Self.signed() {
            guard let kind = RunSigned.Kind(rawValue: each["kind"]?.string ?? "") else { continue }
            let name = try #require(each["name"]?.string), json = try #require(each["message"])
            // By a group with a secp256k1 key in it.
            if String(decoding: json.canonical, as: UTF8.self).contains("secp256k1") { continue }
            let read = try RunSigned(json.canonical)
            var content = try #require(json.object?["action"]?.object)
            content["sigs"] = nil
            let message = Baklava.message("action", .object(content))
            #expect(each["signing_text"] == .string(String(decoding: message, as: UTF8.self)), "\(name)")
            #expect(each["id"] == .string(Baklava.id(message)), "\(name)")
            try read.check(kind, server: server, trust: trust, now: now)
            held += 1
        }
        #expect(held >= 8)
    }

    /// What a server signs about itself, and whom it says it obeys.
    @Test func readsWhatARunnerSigned() throws {
        let all = try #require(SignedJSON(Self.data("runner")).object)
        let key = try #require(all["sign_key"]?.string)
        func open(_ each: SignedJSON) throws -> SignedJSON {
            let object = try #require(each.object?["object"]), kind = try #require(each.object?["kind"]?.string)
            return try RunnerSigned.open(object.canonical, kind: kind, server: server, signKey: key)
        }
        let objects = try #require(all["objects"]?.array), refused = try #require(all["refused"]?.array)
        #expect(objects.count >= 6 && refused.count >= 9)
        for each in objects { #expect(try open(each) == each.object?["object"]?.object?["body"]) }
        for each in refused { #expect(throws: SignedJSON.Unreadable.self, "\(each)") { try open(each) } }
        let offer = try #require(objects.first { $0.object?["kind"] == .string("offer") })
        #expect(try open(offer).object?["trust"] == .string(trust.id))
    }

    /// From the stored proposal and workflow to the request the runner takes:
    /// the same content under the same permission.
    @Test func approvesAFixAsTheTestSignerDoes() async throws {
        let theirs = try message("a person asks for a fix"), id = String(repeating: "a1", count: 16)
        let proposal = try #require(SignedJSON(Self.data("signed")).object?["proposals"]?.array?.first { $0.object?["id"] == .string(id) })
        let alice = try #require(SignedJSON(Self.data("keys")).object?["alice"]?.object)
        let secret = try #require(Data(hex: alice["private"]?.string ?? "")), key = try #require(Data(hex: alice["public"]?.string ?? ""))
        let setup = SignedJSON.object([
            "store": .string(RunFixture.storeURL), "token": .string("t"),
            "trust": try #require(SignedJSON(Self.data("trust")).object?["trust"]),
        ])
        var store = try #require(RunStore(setup: String(decoding: setup.canonical, as: UTF8.self), allowsLoopback: false))
        let grant = try #require(theirs.object?["grant"])
        try store.add(permission: String(decoding: grant.canonical, as: UTF8.self), key: key, now: now)
        let objects = [
            "servers/lsp/proposals/\(id).json": proposal.canonical,
            "servers/lsp/workflows/open-channel.json": try message("a fix workflow").canonical,
        ]
        let link = try #require(RunApprovalLink(peelLink: RunFixture.link(proposal: id)))
        let review = try await RunReview.load(link, store: store, key: key, now: { [now] in now }) { objects[$0] }
        let sent = try await review.sign(with: FileApprovalKey(file: RunFixture.Item(secret), checker: RunFixture.Presence()), now: { [now] in now })

        #expect(sent.key == "servers/lsp/requests/\(id).json")
        try RunSigned(sent.data).check(.request, server: server, trust: trust, now: now)
        // All the same but the signature: Apple's Ed25519 makes a new one each time.
        func unsigned(_ json: SignedJSON) throws -> SignedJSON {
            var fields = try #require(json.object), action = try #require(fields["action"]?.object)
            action["sigs"] = nil
            fields["action"] = .object(action)
            return .object(fields)
        }
        #expect(try unsigned(SignedJSON(sent.data)) == unsigned(theirs))
    }

    @Test func refusesTheSameManifests() throws {
        let inputs = try #require(SignedJSON(Self.data("inputs")).object)
        func action(_ manifest: SignedJSON) throws -> RunAction {
            try RunAction(.object(["name": .string("x"), "version": .int(1), "yaml": .string("steps: []"), "manifest": manifest]))
        }
        let good = try action(#require(inputs["manifest"]))
        for title in try #require(inputs["titles"]?.array) {
            let input = try #require(title.object?["input"])
            // The same title, but for the reader's own thousands separator.
            let plain = good.title(with: try good.values(input)).replacing(100_000.formatted(), with: "100000")
            #expect(title.object?["title"] == .string(plain))
        }
        let refused = try #require(inputs["manifests_refused"]?.array)
        #expect(!refused.isEmpty)
        for bad in refused {
            let name = try #require(bad.object?["name"]?.string), manifest = try #require(bad.object?["manifest"])
            #expect(throws: (any Error).self, "\(name)") { try action(manifest) }
        }
    }

    /// What a value may hold: nothing a person would not see.
    @Test func takesAndRefusesTheSameText() throws {
        let inputs = try #require(SignedJSON(Self.data("inputs")).object)
        let taken = try #require(inputs["values"]?.array), refused = try #require(inputs["values_refused"]?.array)
        #expect(!taken.isEmpty && !refused.isEmpty)
        for value in taken { #expect(RunNames.isInput(try #require(value.string)), "\(value)") }
        for bad in refused {
            let name = try #require(bad.object?["name"]?.string), value = try #require(bad.object?["value"]?.string)
            #expect(!RunNames.isInput(value), "\(name)")
        }
    }

    /// Everything the runner refuses in what it is sent, Peel refuses too. The
    /// rest is the runner's alone: what was revoked, and what it holds itself.
    @Test func refusesWhatTheRunnerRefuses() throws {
        let runnersOwn: Set = ["revoked", "wrong_name", "workflow_changed", "unknown_workflow"]
        let action = try RunAction(#require(message("a fix workflow").object?["action"]?.object?["body"]))
        let refused: Refused = try Self.decoded("refused")
        let cases = refused.cases.filter { !runnersOwn.contains($0.code) && ["request", "workflow"].contains($0.kind) }
        #expect(cases.count > 60)
        for each in cases {
            let kind = try #require(RunSigned.Kind(rawValue: each.kind))
            #expect(throws: (any Error).self, "\(each.name)") {
                let read = try RunSigned(Data(each.json.utf8))
                try read.check(kind, server: server, trust: trust, now: now)
                let body = try #require(read.action.body.object)
                let named = body[kind == .workflow ? "name" : "workflow"]?.string ?? ""
                guard read.permission.covers(server: server), read.permission.allows(kind == .workflow ? .author : action.level),
                      read.permission.covers(workflow: named) else { throw SignedJSON.Unreadable() }
                if kind == .request {
                    guard Set(body.keys) == ["workflow", "workflow_hash", "input"] else { throw SignedJSON.Unreadable() }
                    _ = try action.values(#require(body["input"]))
                }
            }
        }
    }
}
