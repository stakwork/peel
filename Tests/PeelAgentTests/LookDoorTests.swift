import Foundation
import Testing
@testable import PeelAgent
@testable import PeelCore

/// The door strut's steps ask through: one route, one token, one Mac.
@Suite(.timeLimit(.minutes(1)))
struct LookDoorTests {
    private func call(_ door: LookDoor, token: String?, path: String = "look", method: String = "POST", body: Data = Data("{}".utf8)) async throws -> (Int, Data) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(door.port)/\(path)")!)
        request.httpMethod = method
        if method == "POST" { request.httpBody = body }
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        return ((response as! HTTPURLResponse).statusCode, data)
    }

    @Test func onlyWithItsTokenAndOnlyThatOneThing() async throws {
        let door = try await LookDoor { Data("got ".utf8) + $0 }
        defer { door.close() }
        let big = Data(#"{"look":"\#(String(repeating: "a", count: 40_000))"}"#.utf8)
        for body in [Data("{}".utf8), big] {
            let (status, data) = try await call(door, token: door.token, body: body)
            #expect(status == 200 && data == Data("got ".utf8) + body)
        }
        #expect(try await call(door, token: nil).0 == 403)
        #expect(try await call(door, token: "wrong").0 == 403)
        #expect(try await call(door, token: door.token, path: "other").0 == 403)
        #expect(try await call(door, token: door.token, method: "GET").0 == 403)
        // Too big to be a question: hung up on.
        await #expect(throws: (any Error).self) { try await call(door, token: door.token, body: Data(count: 100_000)) }
    }

    @Test func eachIsAnotherDoor() async throws {
        let (one, two) = (try await LookDoor { $0 }, try await LookDoor { $0 })
        defer { one.close(); two.close() }
        #expect(one.token != two.token && one.token.count == 64)
        #expect(try await call(two, token: one.token).0 == 403)
    }

    @Test func theStepsAreForTheAssistantAndItsJobs() throws {
        let config = try #require(try? JSONSerialization.jsonObject(with: Orchestrator.hostConfig()) as? [String: Any])
        let tools = { (agent: String) in (config[agent] as? [String: Any])?["tools"] as? [String] ?? [] }
        for agent in ["orchestrator", "job"] {
            #expect(Set(["server/questions", "server/ask"]).isSubset(of: tools(agent)))
            // Told to use them, too: a job with the steps alone read the app's and stopped there.
            let told = (config[agent] as? [String: Any])?["system"] as? String
            #expect(told?.contains(ServerPage.asking) == true)
        }
        #expect(!Orchestrator.automationRunTools.contains { $0.hasPrefix("server/") })
        #expect(!Orchestrator.commitmentsTools.contains { $0.hasPrefix("server/") })
        // No word of any one kind of server.
        for step in ServerStep.all { #expect(!step.source.lowercased().contains("lightning") && step.source.contains("sealed: true")) }
    }
}
