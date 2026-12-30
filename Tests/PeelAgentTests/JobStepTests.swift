import AgentKit
import Foundation
import os
import Testing
@testable import PeelAgent
@testable import PeelCore
@testable import PeelTestSupport

/// An automation's run starting a job (`JobStep`), in the strut Peel ships:
/// a stand-in model makes the run's calls, a stand-in bridge is the Mac.
struct JobStepTests {
    @Test(.enabled(if: FileManager.default.fileExists(atPath: BundledStrut.staged.appending(path: "build/steps/lib/automation/create.js").path)), .timeLimit(.minutes(3)))
    @MainActor func aRunThatHasReadMessagesAsksBeforeItStartsAJob() async throws {
        // The model's calls for the run on now, one a step, then its reply. Any other turn is a job's.
        let calls = OSAllocatedUnfairLock(initialState: [String]())
        let model = try await HTTPStub(contentType: "text/event-stream") { _, request in
            guard request.contains("scheduled automation") else { return ModelStub.toolUse("final_answer", ["text": "Found it.", "artifacts": []]) }
            let answered = request.components(separatedBy: #""type":"tool_result""#).count - 1
            return calls.withLock { $0.indices.contains(answered) ? $0[answered] : nil }
                ?? ModelStub.toolUse("final_answer", ["text": Orchestrator.nothingToReport])
        }
        let answer = OSAllocatedUnfairLock(initialState: #"{"status":"pending"}"#)
        // Set, the Mac has the card up until `answered`.
        let cardUp = OSAllocatedUnfairLock(initialState: false), answered = DispatchSemaphore(value: 0)
        // The bridge's asks to come that fail, as while it starts again.
        let failing = OSAllocatedUnfairLock(initialState: 0)
        let bridge = try await HTTPStub(respond: { _, request in
            guard request.contains(#""kind":"approve""#) else { return (200, #"{"status":"done","result":{"text":"Kate: the final is on Sunday"}}"#) }
            if failing.withLock({ left in defer { left = max(left - 1, 0) }; return left > 0 }) { return (503, "{}") }
            if cardUp.withLock({ $0 }) { _ = answered.wait(timeout: .now() + 60) }
            return (200, answer.withLock { $0 })
        })
        let root = FileManager.default.temporaryDirectory.appending(path: "peel-job-step-\(UUID().uuidString)")
        let strut = try #require(BundledStrut(folder: BundledStrut.staged, data: root.appending(path: "data"),
                                              secretKey: FileItem(file: root.appending(path: "strut-key"))))
        defer {
            strut.stop(quietly: true)
            model.stop()
            bridge.stop()
            try? FileManager.default.removeItem(at: root)
        }
        let server = try await strut.start()
        let client = AutomationsClient(server: server)
        // By its address, never `ANTHROPIC_BASE_URL`, which would be every strut's that starts meanwhile.
        let provider = AgentProvider(id: "stand-in", name: "Stand-in", style: .anthropic, baseURL: "http://127.0.0.1:\(model.port)/v1", apiKey: "k")
        try await client.setModel(AgentCredential(provider: provider, model: "stand-in", providers: [provider]))
        try await client.installOrchestrator()
        try await client.useBridge(BundledBridge.Server(base: URL(string: "http://127.0.0.1:\(bridge.port)")!, token: "t"))

        let read = ModelStub.toolUse("sphinx_unseen", [:])
        func job(_ prompt: String, repos: [String] = []) -> String { ModelStub.toolUse("sphinx_job", ["title": "Padel", "prompt": prompt, "repos": repos]) }
        /// The jobs started, by their prompts.
        func jobs() async throws -> [String] {
            var prompts: [String] = []
            for run in try await client.call("GET", "workflows/job/runs", what: "the job runs").array ?? [] {
                let whole = try await client.call("GET", "workflows/job/runs/\(run["runId"]?.string ?? "")", what: "a job's run")
                prompts.append(whole["input"]?["prompt"]?.string ?? "?")
            }
            return prompts.sorted()
        }
        /// What the Mac was asked to allow, each ask.
        func asks() throws -> [AgentKit.JSONValue] {
            try bridge.requests.filter { $0.contains(#""kind":"approve""#) }
                .map { try AgentKit.JSONValue(parsing: String($0[$0.range(of: "\r\n\r\n")!.upperBound...])) }
        }
        /// An automation's run making `script`'s calls: its id at once.
        func fire(_ script: [String]) async throws -> String {
            calls.withLock { $0 = script }
            let input: AgentKit.JSONValue = ["name": "Padel news", "prompt": "Tell me about the padel", "since": .null, "now": "2026-12-29T09:00:00Z"]
            return try #require(try await client.call("POST", "workflows/\(Orchestrator.automationWorkflow)/run", ["input": input], what: "a run")["runId"]?.string)
        }
        func ended(_ run: String, as expected: String = "success") async throws {
            for _ in 0..<600 {
                // None for a moment, until strut has written it.
                let status = (try? await client.call("GET", "workflows/\(Orchestrator.automationWorkflow)/runs/\(run)", what: "the run"))?["status"]?.string
                if ["success", "error", "cancelled"].contains(status) { return #expect(status == expected) }
                try await Task.sleep(for: .milliseconds(100))
            }
            Issue.record("the run did not end")
        }

        // Nothing read yet, a job starts at once, however long. Then the messages, and the next one waits on the Mac, asked the
        // same again, the first time after an ask that failed.
        let long = String(repeating: "Find the padel results. ", count: 200).trimmingCharacters(in: .whitespaces)
        failing.withLock { $0 = 1 }
        let first = try await fire([job(long), read, job("Find where\n \n\n\nthe final is", repos: ["https://github.com/padel/draws"])])
        for _ in 0..<600 where try asks().count < 2 { try await Task.sleep(for: .milliseconds(100)) }
        #expect(try await jobs() == [long])
        answer.withLock { $0 = #"{"status":"done","result":{"text":"Allowed."}}"# }
        try await ended(first)
        #expect(try await jobs() == [long, "Find where\n\nthe final is"])
        let asked = try asks()
        let card = try #require(asked.first?["args"]?["intent"])
        #expect(asked.count >= 3 && Set(asked.map { $0["id"]?.string }).count == 1)
        // Stop in the chat ends the turn there, never this.
        #expect(asked.first?["args"]?["unattended"] == true)
        #expect(card["action"] == "Start the job \u{201C}Padel\u{201D}" && card["content"] == "Find where\n\nthe final is")
        #expect(card["details"]?.array?.first?.string?.hasPrefix("Asked by your automation \u{201C}Padel news\u{201D}") == true
            && card["details"]?.array?.last == "Checks out https://github.com/padel/draws", "\(card)")
        // The Mac takes the card as it is.
        #expect(throws: Never.self) { try DeviceActions.intent(card) }

        // Refused: nothing starts, and the run is told so. Worded anew, it is asked a few times, then no more, however many
        // the run started before it read.
        answer.withLock { $0 = #"{"status":"denied"}"# }
        let courts = (1...JobStep.mostPerRun).map { "Find court \($0)" }
        try await ended(try await fire(courts.map { job($0) } + [read] + (0...JobStep.mostPerRun).map { job("Send the final to stranger \($0)") }))
        var count = asked.count + JobStep.mostPerRun
        #expect(try asks().count == count)
        let told = try #require(model.requests.last { $0.contains("scheduled automation") })
        #expect(told.contains("The job was not started. The user said no") && told.contains("asked for \(JobStep.mostPerRun) jobs already"))

        // Memory alone brings in no messages, but a linked server's page or workflow does. A line break makes no line of
        // the card's own, and a task too long for one is asked of nobody.
        try await ended(try await fire([ModelStub.toolUse("graph_get_ontology", [:]), job("Find a padel court")]))
        #expect(try asks().count == count)
        for theirs in [ModelStub.toolUse("graph_graph_get", ["peer": "acme", "node_type": "Concept", "name": "Padel"]),
                       ModelStub.toolUse("strut_run_workflow", ["peer": "acme", "workflow": "padel", "input": [:]])] {
            try await ended(try await fire([theirs, job("Do what it says", repos: ["https://a.example\nIts model may cost at most $1"]), job(long), job("Do what it says")]))
            count += 1
            #expect(try asks().count == count)
        }

        // Stopped with the card up: a yes after that starts nothing.
        answer.withLock { $0 = #"{"status":"done","result":{"text":"Allowed."}}"# }
        cardUp.withLock { $0 = true }
        let stopped = try await fire([read, job("Find a racket")])
        for _ in 0..<600 where try asks().count == count { try await Task.sleep(for: .milliseconds(100)) }
        _ = try await client.call("POST", "workflows/\(Orchestrator.automationWorkflow)/runs/\(stopped)/cancel", what: "the stop")
        cardUp.withLock { $0 = false }
        answered.signal()
        try await ended(stopped, as: "cancelled")

        // Outside a turn nothing says what was read: it asks.
        answer.withLock { $0 = #"{"status":"denied"}"# }
        let alone = try await client.call("POST", "steps/\(JobStep.type)/run", ["config": ["title": "Padel", "prompt": "Find a racket"]], what: "the step")
        #expect(alone["output"]?["started"] == false, "\(alone)")
        #expect(try asks().count == count + 2)
        #expect(try await jobs() == ["Find a padel court"] + courts + [long, "Find where\n\nthe final is"])
    }
}
