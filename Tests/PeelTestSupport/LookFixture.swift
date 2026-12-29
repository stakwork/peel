import CryptoKit
import Foundation
@testable import PeelCore

/// A server that takes looks (`RunLooks`), run as strut-run's runner would:
/// it reads a request off the store, holds it to the grant, the time, the
/// level and what was taken back, and answers signed.
struct LookFixture {
    typealias F = RunFixture

    static let runner = F.key(20)
    static var signKey: String { runner.publicKey.rawRepresentation.hex }
    static let explain = F.action("explain-bed", title: "Look closer at bed {bed}", steps: "garden/bed",
                                  input: #"{"bed":{"type":"string","pattern":"[a-z]{1,8}","label":"Bed"}}"#, level: "look")
    static let list = F.action("list-beds", title: "List the beds", steps: "garden/beds", input: "{}", level: "look")
    static let watch = F.json(#"{"name":"watch","version":3,"yaml":"steps: []\n","manifest":{"level":"look","every":60,"steps":["garden/look"],"secrets":[],"title":"Watch","input":{}}}"#)
    static let all = [explain, list, watch, F.openChannel]

    static func signed(_ kind: String, _ body: SignedJSON, by key: Curve25519.Signing.PrivateKey = runner, server: String = "lsp") -> Data {
        let message = Data("strut-run/v1/\(kind)\n".utf8) + SignedJSON.object(["server": .string(server), "body": body]).canonical
        return SignedJSON.object(["v": .int(1), "kind": .string(kind), "server": .string(server), "body": body,
                                  "sig": .string(try! key.signature(for: message).hex)]).canonical
    }

    static func info(_ actions: [SignedJSON] = all) -> Data {
        signed("info", .object(["workflows": .array(actions.map { body in
            let action = try! RunAction(body)
            return .object(["name": .string(action.name), "version": .int(3), "hash": .string(action.hash), "level": .string(action.level.rawValue)])
        })]))
    }

    static func objects(_ actions: [SignedJSON] = all) -> [String: Data] {
        let f = F(date: Date())
        var objects = ["servers/lsp/info.json": info(actions)]
        for body in actions { objects["servers/lsp/workflows/\(try! RunAction(body).name).json"] = f.signed(body) }
        return objects
    }

    /// Answers every request on `store` that is owed one.
    static func run(_ store: RunStoreStub, at now: Date = Date()) {
        store.objects.withLock { objects in
            for (key, data) in objects where key.hasPrefix("servers/lsp/requests/") {
                let result = key.replacing("/requests/", with: "/results/")
                guard objects[result] == nil else { continue }
                let id = String(key.split(separator: "/").last!.dropLast(".json".count))
                let why = refusal(data, objects, now: now)
                var body: [String: SignedJSON] = ["id": .string(id), "status": .string(why == nil ? "done" : "refused"), "at": .string("2026-12-23T12:00:00Z")]
                if let why { body["error"] = .object(["code": .string(why), "message": .string("No.")]) } else { body["output"] = .object(["dry": .bool(true)]) }
                objects[result] = signed("result", .object(body))
            }
        }
    }

    /// Why the runner would not do it; nil when it would.
    static func refusal(_ data: Data, _ objects: [String: Data], now: Date) -> String? {
        do {
            let asked = try RunSigned(data), trust = try BaklavaTrust(F.trust)
            for layer in asked.permission.grant.layers where objects["servers/lsp/revokes/\(layer.id).json"] != nil { return "revoked" }
            try asked.check(.request, server: "lsp", trust: trust, now: now)
            guard let name = asked.action.body.object?["workflow"]?.string, let stored = objects["servers/lsp/workflows/\(name).json"] else { return "no_workflow" }
            let action = try RunAction(RunSigned(stored).action.body)
            guard asked.permission.covers(server: "lsp"), asked.permission.covers(workflow: name) else { return "workflow_not_allowed" }
            guard asked.permission.allows(action.level) else { return "level_not_allowed" }
            return nil
        } catch let refusal as BaklavaRefusal { return "\(refusal)" } catch { return "malformed" }
    }
}
