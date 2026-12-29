import AgentKit
import Foundation
import os
@testable import PeelAgent
@testable import PeelTestSupport
import Testing
@testable import PeelCore
@testable import PeelUI

extension Journeys {
    /// What strut's look step tells Peel of who asks (docs/strut-run.md, "An
    /// hour of looking"): the turn a job's end wakes in the agent's DM, which the
    /// bridge launches as any other, and a turn with a model picked for it.
    @Suite struct ServerLook {
        @Test @MainActor func theStepSaysWhichTurnAndModelAsk() async throws {
            let (alice, other) = try await Journeys.Payments.pair()
            let model = try await HTTPStub(contentType: "text/event-stream") { _, request in
                let body = String(request[(request.range(of: "\r\n\r\n")?.upperBound ?? request.endIndex)...])
                let last = String(body.suffix(6000))
                if body.contains("JOB_MARK") && !body.contains("You are Peel's agent") { return ModelStub.toolUse("final_answer", ["text": "JOB_DONE", "artifacts": []]) }
                if last.contains("not allow looking") { return ModelStub.toolUse("final_answer", ["text": "Ok.", "artifacts": []]) }
                if body.contains("JOB_DONE") || body.contains("PICKED") {
                    return last.contains(#""type":"tool_result""#) && last.contains("denied") ? ModelStub.toolUse("final_answer", ["text": "Ok.", "artifacts": []])
                        : ModelStub.toolUse("server_ask", ["question": "list-payments"])
                }
                return body.contains(#""type":"tool_result""#) ? ModelStub.toolUse("final_answer", ["text": "Started.", "artifacts": []])
                    : ModelStub.toolUse("job_start", ["title": "Work", "prompt": "JOB_MARK do it"])
            }
            let root = FileManager.default.temporaryDirectory.appending(path: "peel-server-look-\(UUID().uuidString)")
            setenv("ANTHROPIC_BASE_URL", "http://127.0.0.1:\(model.port)", 1)
            let strut = try #require(BundledStrut(folder: BundledStrut.staged, data: root.appending(path: "strut"), secretKey: FileItem(file: root.appending(path: "strut-key"))))
            let bridge = try #require(BundledBridge(executable: BundledBridge.staged, data: root.appending(path: "bridge")))
            defer { bridge.stop(quietly: true); strut.stop(quietly: true); model.stop(); unsetenv("ANTHROPIC_BASE_URL"); try? FileManager.default.removeItem(at: root) }
            let server = try await strut.start()
            let client = AutomationsClient(server: server)
            try await client.setModel(AgentCredential(provider: .anthropic, model: "claude-opus-4-1", apiKey: "stand-in"))
            try await client.installOrchestrator()
            let asked = OSAllocatedUnfairLock(initialState: [String]())
            let door = try await LookDoor { data in
                asked.withLock { $0.append(String(decoding: data, as: UTF8.self)) }
                return Data(#"{"status":"denied"}"#.utf8)
            }
            try await client.useLookDoor(door)
            let agent = try await bridge.setUp(on: alice.engine, beside: server, alias: "Agent", pair: true)
            try await client.useBridge(try #require(bridge.server))
            await alice.engine.answerDeviceRequests(with: DeviceReads(storage: alice.storage, myAlias: { nil }).handler)
            try await alice.engine.setDeviceAgent(agent.pubkey)
            try await alice.engine.sendText("Start the work", to: agent.pubkey)
            for _ in 0..<300 where asked.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(200)) }
            let woken = try AgentKit.JSONValue(parsing: #require(asked.withLock { $0.first }))
            #expect(woken["question"] == "list-payments" && woken["wake"] == true && woken["model"] == nil && woken["agent"] == nil)
            let had = asked.withLock { $0.count }
            _ = try await client.call("POST", "workflows/orchestrator/run",
                                      ["input": ["prompt": "PICKED look at my node"], "params": ["model": "claude-haiku-4-5"]], what: "the turn")
            for _ in 0..<300 where asked.withLock({ $0.count }) == had { try await Task.sleep(for: .milliseconds(200)) }
            let picked = try AgentKit.JSONValue(parsing: #require(asked.withLock { $0.dropFirst(had).first }))
            #expect(picked["wake"] == false && picked["model"] == "claude-haiku-4-5" && picked["turn"] != woken["turn"])
            for person in [alice, other] { await person.close() }
        }
    }
}
