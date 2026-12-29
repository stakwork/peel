import AgentKit
import Foundation
import os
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

    /// A look can't come out as a change, nor the other way.
    @Test func whatIsAskedForAndWhatIsLookedAtKeepApart() async throws {
        let door = try await LookDoor(does: { _ in Data("does".utf8) }) { _ in Data("looks".utf8) }
        defer { door.close() }
        #expect(try await call(door, token: door.token).1 == Data("looks".utf8))
        #expect(try await call(door, token: door.token, path: "do").1 == Data("does".utf8))
        #expect(try await call(door, token: "wrong", path: "do").0 == 403)
        for step in ServerStep.all {
            #expect(step.source.contains(step.type == "server/do" ? "${port}/do`" : "${port}/look`"))
            #expect(step.source.contains(step.type == "server/do" ? #"effect: "write""# : #"effect: "read""#))
        }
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
            #expect(Set(["server/questions", "server/ask", "server/do"]).isSubset(of: tools(agent)))
            // Told to use them, too: a job with the steps alone read the app's and stopped there.
            let told = (config[agent] as? [String: Any])?["system"] as? String
            #expect(told?.contains(ServerPage.asking) == true)
        }
        #expect(!Orchestrator.automationRunTools.contains { $0.hasPrefix("server/") })
        #expect(!Orchestrator.commitmentsTools.contains { $0.hasPrefix("server/") })
        // No word of any one kind of server.
        for step in ServerStep.all { #expect(!step.source.lowercased().contains("lightning") && step.source.contains("sealed: true")) }
    }

    /// In the strut Peel ships: the step for a change comes through the door, and says what the person said.
    @Test(.enabled(if: FileManager.default.fileExists(atPath: BundledStrut.staged.appending(path: "build/steps/lib/automation/create.js").path)), .timeLimit(.minutes(2)))
    @MainActor func theStepReadsBackWhatThePersonSaid() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "peel-do-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let strut = try #require(BundledStrut(folder: BundledStrut.staged, data: root.appending(path: "data"), secretKey: FileItem(file: root.appending(path: "strut-key"))))
        defer { strut.stop(quietly: true) }
        let server = try await strut.start()
        let client = AutomationsClient(server: server)
        try await client.installOrchestrator()
        let change: AgentKit.JSONValue = ["action": "open-channel", "input": ["sats": 100_000]]
        func problem() async -> String {
            do { return "none: \(try await server.run(step: "server/do", change))" } catch { return "\(error)" }
        }
        #expect(await problem().hasPrefix("not_connected"))

        let asked = OSAllocatedUnfairLock(initialState: [Data]())
        let door = try await LookDoor(does: { data in
            asked.withLock { $0.append(data) }
            return Data([#"{"status":"done","result":{"txid":"f00d"}}"#, #"{"status":"denied"}"#, #"{"status":"unanswered"}"#, #"{"status":"failed","error":"no_peer"}"#][asked.withLock { $0.count } - 1].utf8)
        }) { _ in Data() }
        defer { door.close() }
        try await client.useLookDoor(door)
        let done = try await server.run(step: "server/do", change)
        #expect(done["data"] == ["txid": "f00d"] && done["about"]?.string?.isEmpty == false)
        for (status, says) in [("denied", "The user declined it, so nothing was done."), ("unanswered", "Nobody answered on the user's Mac, so nothing was done.")] {
            let told = try await server.run(step: "server/do", change)
            #expect(told["status"]?.string == status && told["note"]?.string?.hasPrefix(says) == true, "\(told)")
        }
        #expect(await problem() == "no_peer")
        let first = try AgentKit.JSONValue(parsing: String(decoding: try #require(asked.withLock { $0.first }), as: UTF8.self))
        #expect(first["action"] == "open-channel" && first["input"] == ["sats": 100_000] && first["wake"] == false)
    }
}
