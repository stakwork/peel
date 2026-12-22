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
    private struct Trust: Decodable { let now, org_id, server: String }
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

    private let trust: Trust
    private let policy: RunPolicy
    private let now: Date

    init() throws {
        trust = try Self.decoded("trust")
        policy = try RunPolicy(#require(SignedJSON(Self.data("trust")).object?["policy"]))
        now = try #require(Date(iso8601: trust.now))
    }

    private func envelope(_ name: String) throws -> RunEnvelope {
        let found = try #require(Self.list("envelopes").first { $0["name"] == .string(name) })
        return try RunEnvelope(#require(found["envelope"]).canonical)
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

    /// Every chain's bytes are the same; those through a secp256k1 key are
    /// refused here, since Peel cannot check one.
    @Test func readsTheSameChains() throws {
        var held = 0
        for each in try Self.list("chains") {
            let name = try #require(each["name"]?.string)
            let chain = try RunChain(#require(each["chain"]))
            #expect(each["hash"] == .string(SHA256.hash(data: chain.json.canonical).hex), "\(name)")
            var previous: SignedJSON?
            for (block, expected) in zip(chain.blocks, try #require(each["blocks"]?.array)) {
                let bytes = RunChain.signingBytes(
                    organization: chain.organization, previous: previous, caveats: try #require(block.json.object?["caveats"]),
                    nextKey: try #require(block.json.object?["next_key"]))
                #expect(expected.object?["signing_text"] == .string(String(decoding: bytes, as: UTF8.self)), "\(name)")
                previous = block.json
            }
            let checkable = chain.blocks.dropLast().allSatisfy { $0.nextKey.alg == RunKey.ed25519 }
            let verified = (try? chain.verify(organization: trust.org_id, policy: policy, now: now)) != nil
            #expect(verified == checkable, "\(name)")
            held += verified ? 1 : 0
        }
        #expect(held >= 4)
    }

    @Test func readsTheSameEnvelopes() throws {
        for each in try Self.list("envelopes") {
            let name = try #require(each["name"]?.string)
            let read = try RunEnvelope(#require(each["envelope"]).canonical)
            let bytes = RunEnvelope.signingBytes(kind: read.kind, server: read.server, payload: read.payload, chain: read.chain.json)
            #expect(each["signing_text"] == .string(String(decoding: bytes, as: UTF8.self)), "\(name)")
            #expect(each["payload_hash"] == .string(SHA256.hash(data: read.payload.canonical).hex), "\(name)")
            #expect(read.isSigned, "\(name)")
            if read.kind == "workflow" { #expect(try each["payload_hash"] == .string(RunAction(read.payload).hash), "\(name)") }
        }
    }

    /// From the stored proposal and workflow to the request the runner
    /// takes: the same payload under the same signature text.
    @Test func approvesAFixAsTheTestSignerDoes() async throws {
        let theirs = try envelope("a person asks for a fix")
        let payload = try #require(theirs.payload.object), id = try #require(payload["id"]?.string)
        let issued = try #require(Date(iso8601: payload["iat"]?.string ?? ""))
        let alice = try #require(SignedJSON(Self.data("keys")).object?["alice"]?.object)
        let secret = try #require(Data(hex: alice["private"]?.string ?? "")), key = try #require(Data(hex: alice["public"]?.string ?? ""))
        let setup = SignedJSON.object([
            "store": .string(RunFixture.storeURL), "token": .string("t"), "org_id": .string(trust.org_id),
            "policy": try #require(SignedJSON(Self.data("trust")).object?["policy"]),
        ])
        var store = try #require(RunStore(setup: String(decoding: setup.canonical, as: UTF8.self), allowsLoopback: false))
        try store.add(permission: String(decoding: theirs.chain.json.canonical, as: UTF8.self), key: key, now: now)
        let objects = [
            "servers/lsp/proposals/\(id).json": theirs.payload.canonical,
            "servers/lsp/workflows/open-channel.json": try envelope("a fix workflow").data,
        ]
        let link = try #require(RunApprovalLink(peelLink: RunFixture.link(proposal: id)))
        let review = try await RunReview.load(link, store: store, key: key, now: { issued }) { objects[$0] }
        let sent = try await review.sign(with: FileApprovalKey(file: RunFixture.Item(secret), checker: RunFixture.Presence()), now: { issued })

        let mine = try RunEnvelope(sent.data)
        #expect(sent.key == "servers/lsp/requests/\(id).json" && mine.isSigned && mine.chain == theirs.chain)
        #expect(mine.payload == theirs.payload)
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

    /// Everything the runner refuses in a chain, an envelope or a value, Peel
    /// refuses too. The rest is the runner's alone: Peel never reads someone
    /// else's request, a secret or a list of what was revoked.
    @Test func refusesWhatTheRunnerRefuses() throws {
        let runnersOwn: Set = ["revoked", "expired", "not_yet_valid", "lives_too_long", "wrong_name", "workflow_changed", "unknown_workflow"]
        let action = try RunAction(envelope("a fix workflow").payload)
        let refused: Refused = try Self.decoded("refused")
        let cases = refused.cases.filter {
            !runnersOwn.contains($0.code) && ["request", "workflow"].contains($0.kind)
                // Of a request's own times, which Peel writes and never reads.
                && !["ends before it starts", "a time in another zone"].contains($0.name)
        }
        #expect(cases.count > 40)
        for each in cases {
            #expect(throws: (any Error).self, "\(each.name)") {
                let read = try RunEnvelope(Data(each.json.utf8))
                try read.chain.verify(organization: trust.org_id, policy: policy, now: now)
                let level: RunLevel = read.kind == "workflow" ? .author : action.level
                let named = read.payload.object?[read.kind == "workflow" ? "name" : "workflow"]?.string ?? ""
                guard read.kind == each.kind, read.server == trust.server, read.isSigned, read.chain.covers(server: trust.server),
                      read.chain.allows(level), read.chain.covers(workflow: named) else { throw SignedJSON.Unreadable() }
                if read.kind == "request" {
                    guard Set(try #require(read.payload.object).keys) == ["id", "workflow", "workflow_hash", "input", "iat", "exp"] else {
                        throw SignedJSON.Unreadable()
                    }
                    _ = try action.values(#require(read.payload.object?["input"]))
                }
            }
        }
    }
}
