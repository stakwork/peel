import CryptoKit
import Foundation
import os
@testable import PeelCore

/// A person's own server as strut-rs sets one up: an app's `server.json`, the
/// key in its code, and what it puts in its store. A made-up kind.
struct ServerFixture: Sendable {
    typealias Objects = OSAllocatedUnfairLock<[String: Data]>

    static let runner = RunFixture.key(20), owner = RunFixture.key(21)
    static var signKey: String { runner.publicKey.rawRepresentation.hex }
    static let mac = Data(repeating: 7, count: 32).base64EncodedString()
    static let limits = #"[["only=look"],["rate=10"]]"#
    static let watch = #"{"name":"watch","yaml":"steps: []\n","manifest":{"level":"look","steps":["garden/look","report"],"every":60,"secrets":["read"],"title":"Watch the garden","input":{}}}"#
    static let water = #"{"name":"water","yaml":"steps: []\n","manifest":{"level":"fix","steps":["garden/water"],"does":{"garden/water":"Opens the tap"},"secrets":[],"title":"Water the garden","input":{}}}"#

    static func file(url: String = "https://example.com/files/garden.tar.gz", sha256: String = String(repeating: "ab", count: 32),
                     workflows: String = "[\(watch)]", limits: String = limits, name: String = "read",
                     can: String = "Can see the beds. Can't water.", more: String = "") -> String {
        #"{"url":"\#(url)","sha256":"\#(sha256)","workflows":\#(workflows),"passes":[{"name":"\#(name)","steps":["garden/look"],"limits":\#(limits),"can":"\#(can)"}]\#(more)}"#
    }

    static func serverFile(_ text: String = file()) throws -> ServerFile { try ServerFile(SignedJSON(Data(text.utf8))) }

    /// Set up to where the code came back.
    static func setup(_ text: String = file()) throws -> ServerSetup {
        var setup = ServerSetup(package: "acme/garden", file: try serverFile(text), place: ServerPlace("garden.example.com")!,
                                owner: owner.publicKey.rawRepresentation, mac: mac)
        try setup.take(codeFor: "garden.example.com:51820")
        return setup
    }

    static let secret = #"{"name":"read","version":4,"steps":["garden/look"],"binding":{"at":"shed:1"},"sealed":"c2VhbGVk"}"#

    /// What the server offers, signed by `runner`.
    static func offer(for setup: ServerSetup, secret: String = secret, limits: String = limits, trust: String? = nil, server: String = "garden",
                      kind: String = "offer", signer: Curve25519.Signing.PrivateKey = runner) throws -> Data {
        let body = SignedJSON.object([
            "secret": RunFixture.json(secret), "limits": RunFixture.json(limits), "at": .string("2026-12-21T12:00:00Z"),
            "trust": .string(try trust ?? BaklavaTrust(SignedJSON(setup.trust)).id),
        ])
        return try signed(body, server: server, kind: kind, signer: signer)
    }

    /// What the server says of itself at `at`: which list of people it has.
    static func info(macs: Int64, at: Date = Date(), signer: Curve25519.Signing.PrivateKey = runner) throws -> Data {
        try signed(.object(["macs": .int(macs), "at": .string(RunReview.text(at))]), server: "garden", kind: "info", signer: signer)
    }

    private static func signed(_ body: SignedJSON, server: String, kind: String, signer: Curve25519.Signing.PrivateKey) throws -> Data {
        let message = Data("strut-run/v1/\(kind)\n".utf8) + SignedJSON.object(["server": .string(server), "body": body]).canonical
        return SignedJSON.object(["v": .int(1), "kind": .string(kind), "server": .string(server), "body": body,
                                  "sig": .string(try signer.signature(for: message).hex)]).canonical
    }

    static func keeper(_ presence: RunFixture.Presence = .init()) -> FileApprovalKey {
        FileApprovalKey(file: RunFixture.Item(owner.rawRepresentation), checker: presence)
    }
}
