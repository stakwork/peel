import Foundation
@testable import PeelCore
import os

/// strut-run's store: objects behind a token.
final class RunStoreStub: Sendable {
    let objects = OSAllocatedUnfairLock(initialState: [String: Data]())
    let down = OSAllocatedUnfairLock(initialState: false)
    let stub: HTTPStub

    init() async throws {
        stub = try await HTTPStub { [objects, down] _, request in
            let parts = request.components(separatedBy: "\r\n\r\n")
            let line = parts[0].split(separator: " ")
            guard request.lowercased().contains("authorization: bearer store-secret") else { return (401, "") }
            if down.withLock({ $0 }) { return (503, "") }
            let key = String(line[1].dropFirst("/o/".count))
            if line[0] == "PUT" {
                objects.withLock { $0[key] = Data(parts[1].utf8) }
                return (204, "")
            }
            return objects.withLock { $0[key] }.map { (200, String(decoding: $0, as: UTF8.self)) } ?? (404, "")
        }
    }

    var url: String { "http://127.0.0.1:\(stub.port)" }
    /// Peel's tunnel to it.
    var door: RunStore.Door? { door(to: "lsp") }
    func door(to server: String) -> RunStore.Door? {
        RunStore.Door(port: Int(stub.port), token: "store-secret", server: server, signKey: RunFixture.key(20).publicKey.rawRepresentation.hex)
    }
    var requests: [String] { objects.withLock { $0.keys.filter { $0.contains("/requests/") } } }
}
