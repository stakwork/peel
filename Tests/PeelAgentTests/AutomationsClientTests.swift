import Foundation
import Testing
import AgentKit
import PeelCore
@testable import PeelAgent
@testable import PeelTestSupport

/// strut's automation endpoints as Peel reads them (`AutomationsClient`).
/// The JSON is strut's, as a local strut answered on 2026-10-13.
struct AutomationsClientTests {
    static let listed = #"""
        {"automations":[
          {"id":"a-172f6883","name":"Unread summary","enabled":false,
           "trigger":{"type":"schedule","every":"interval","minutes":1,"anchor":"2026-10-13T12:11:00.000Z","tz":"Europe/London"},
           "input":{"automation":"Unread summary","name":"Unread summary","prompt":"Summarise my unread messages","since":"{{ last.finishedAt }}"},
           "workflow":"peel-automation","summary":"Every minute (London time)","nextRunAt":"2026-10-13T12:12:00.000Z",
           "lastRun":{"runId":"1791894989881","status":"success","startedAt":"2026-10-13T12:36:29.881Z"},"running":false},
          {"id":"a-4f3a06ef","name":"Reminder: unread check","enabled":true,
           "trigger":{"type":"schedule","every":"once","at":"2026-10-13T13:38","tz":"Europe/London"},
           "input":{"prompt":"Tell me which chats have unread messages"},
           "summary":"Once, on Oct 13, 2026 at 1:38 PM (London time)","nextRunAt":null,"lastRun":null,"running":false}
        ]}
        """#

    private func automations() throws -> [Automation] {
        let value = try AgentKit.JSONValue(parsing: Self.listed)
        return (value["automations"]?.array ?? []).compactMap(Automation.init)
    }

    @Test func strutsListReadsAsAutomations() throws {
        let list = try automations()
        #expect(list.map(\.id) == ["a-172f6883", "a-4f3a06ef"])
        let summary = list[0]
        #expect(!summary.enabled && !summary.isOnce && !summary.isDone)
        #expect(summary.prompt == "Summarise my unread messages")
        #expect(summary.summary == "Every minute (London time)")
        #expect(summary.nextRun == Date(timeIntervalSince1970: 1_791_893_520))
        #expect(summary.lastRun?.status == "success")
        let reminder = list[1]
        #expect(reminder.isOnce && reminder.isDone)
        #expect(reminder.lastRun == nil)
    }

    /// A time passed with no run means strut's clock is off; paused or
    /// running ones say nothing about it.
    @Test func anOverdueAutomationMeansTheClockIsOff() throws {
        var due = try automations()[0]
        let next = try #require(due.nextRun)
        #expect(!due.isOverdue(now: next))
        due.enabled = true
        #expect(!due.isOverdue(now: next.addingTimeInterval(60)))
        #expect(due.isOverdue(now: next.addingTimeInterval(120)))
        due.running = true
        #expect(!due.isOverdue(now: next.addingTimeInterval(120)))
    }

    @Test func aRunReadsBackWhatPeelAnswered() throws {
        let delivered = try AgentKit.JSONValue(parsing: #"""
            {"runId":"1","status":"success","startedAt":"2026-10-13T12:38:01.749Z","finishedAt":"2026-10-13T12:38:03.671Z",
             "automation":{"id":"a-4f3a06ef"},"output":{"status":200,"body":{"status":"delivered","text":"No chats have unread messages."}}}
            """#)
        let run = try #require(AutomationRunRecord(delivered))
        #expect(run.reply == AutomationReply(status: .delivered, text: "No chats have unread messages."))
        #expect(run.error == nil)

        let failed = try AgentKit.JSONValue(parsing: #"{"runId":"2","status":"error","error":{"message":"HTTP POST returned 500"}}"#)
        #expect(AutomationRunRecord(failed)?.error == "HTTP POST returned 500")
        #expect(AutomationRunRecord(failed)?.reply == nil)
    }

    /// A system automation's run ends in strut, with its agent's last words
    /// and their cost; not Peel's reply.
    @Test func aSystemRunReadsBackItsTextAndCost() throws {
        let run = try #require(AutomationRunRecord(try AgentKit.JSONValue(parsing: #"""
            {"runId":"3","status":"success","automation":{"id":"tidy"},"output":{"text":"Kate into Katie Moss: same sister","cost":0.0042}}
            """#)))
        #expect(run.text == "Kate into Katie Moss: same sister")
        #expect(run.cost == 0.0042)
        #expect(run.reply == nil)
        let free = try #require(AutomationRunRecord(try AgentKit.JSONValue(parsing: #"{"runId":"4","status":"success","output":{"text":"Nothing to merge"}}"#)))
        #expect(free.text == "Nothing to merge" && free.cost == nil)
        // strut's template may write the cost as text.
        let templated = #"{"runId":"5","status":"success","output":{"text":"Nothing to merge","cost":"0.0013"}}"#
        #expect(AutomationRunRecord(try AgentKit.JSONValue(parsing: templated))?.cost == 0.0013)
        // Nothing said reads as no text, so the row says "Finished".
        let silent = #"{"runId":"7","status":"success","output":{"text":""}}"#
        #expect(AutomationRunRecord(try AgentKit.JSONValue(parsing: silent))?.text == nil)
        // An agent's NOTHING_TO_REPORT, which its workflow writes as blank lines:
        // nothing said, not a failure; on Peel's old workflow, still one.
        let quiet = #"{"runId":"8","status":"success","output":{"text":"\n\n","cost":0.11}}"#
        let said = try #require(AutomationRunRecord(try AgentKit.JSONValue(parsing: quiet), workflow: Orchestrator.automationWorkflow))
        #expect(said.nothing && said.text == nil && said.cost == 0.11)
        #expect(AutomationRunRecord(try AgentKit.JSONValue(parsing: quiet))?.nothing == false)
        // No output at all, or an error beside it: not nothing said.
        for broken in [#"{"runId":"9","status":"success"}"#,
                       #"{"runId":"10","status":"success","output":{"text":""},"error":{"message":"agent: overloaded"}}"#] {
            let record = try #require(AutomationRunRecord(try AgentKit.JSONValue(parsing: broken), workflow: Orchestrator.automationWorkflow))
            #expect(!record.nothing)
        }
    }

    /// A failed run reads as one plain sentence: never strut's step prefix,
    /// a provider's raw reply or an internal name.
    /// Peel's own words from a run on `peel-automation`, kept in its record.
    static let macLocked = "Didn't run: your Mac was locked, so Peel couldn't use your model's key."

    @Test(arguments: [
        // Peel's runs, through strut's step, before strut was the agent.
        ("Peel answered 500: " + AutomationsClientTests.macLocked, AutomationsClientTests.macLocked),
        ("Peel answered 500: " + AutomationFailure.noModel, AutomationFailure.noModel),
        ("Peel answered 500: Peel's account closed during the run.", "Didn't finish: Peel's account closed during the run."),
        ("fetch failed", AutomationFailure.notMoved),
        (#"secrets "PEEL_AUTOMATION_TOKEN" and "PEEL_AUTOMATION_PORT" are not set: Peel stores them when its agent chat opens"#,
         AutomationFailure.notMoved),
        ("step peel failed: Peel answered 500: " + AutomationsClientTests.macLocked, AutomationsClientTests.macLocked),
        // strut's own runs.
        (#"agent failed after 0 step(s): invalid x-api-key (HTTP 401: {"type":"error","error":{"type":"authentication_error"}})"#,
         "Didn't run: Anthropic rejected the key. Replace it in Account."),
        (#"agent failed after 0 step(s) on anthropic/claude-sonnet-4-5: invalid x-api-key (HTTP 401: {"type":"error","error":{"type":"authentication_error"}})"#,
         "Didn't run: Anthropic rejected the key. Replace it in Account."),
        (#"agent failed after 0 step(s): Incorrect API key provided: sk-ab***yz. See https://platform.openai.com/account/api-keys. (HTTP 401: {})"#,
         "Didn't run: OpenAI rejected the key. Replace it in Account."),
        (#"agent failed after 0 step(s) on openai/gpt-4o: Incorrect API key provided: sk-ab***yz. (HTTP 401: {})"#,
         "Didn't run: OpenAI rejected the key. Replace it in Account."),
        (#"agent failed after 0 step(s): User not found. (HTTP 401: {"error":{"code":401}})"#,
         "Didn't run: the model's provider rejected the key. Replace it in Account."),
        ("agent: no model connected (STRUT_DEFAULT_MODEL is not set)", AutomationFailure.noModel),
        (#"agent failed after 2 step(s): Overloaded (HTTP 529: {"type":"error"})"#, "Didn't finish: Overloaded"),
        (#"agent failed after 2 step(s) on anthropic/claude-sonnet-4-5: Overloaded (HTTP 529: {"type":"error"})"#, "Didn't finish: Overloaded"),
        // A refusal that is not about the key keeps the provider's reason.
        (#"agent failed after 0 step(s): Your organization does not have access (HTTP 403: {})"#,
         "Didn't finish: Your organization does not have access"),
        // Another step's 401 is that step's, not the model's key.
        ("git push failed (HTTP 401: Bad credentials)", "Didn't finish: git push failed"),
        (#"agent failed after 0 step(s): max_tokens: 401 is too many (HTTP 400: {})"#,
         "Didn't finish: max_tokens: 401 is too many"),
        // A key someone's words quote is masked, whatever the path.
        ("Peel answered 500: Incorrect API key provided: sk-…****abcd.",
         "Didn't finish: Incorrect API key provided: [key]."),
        ("Peel answered 500: bad sk-ant-api03-abcdef and sk-or-v1-123 and sk-ab***yz", "Didn't finish: bad [key] and [key] and [key]"),
        ("Peel answered 500: key_sk-proj-abcd1234 {\"k\":\"sk-abc\"}", "Didn't finish: key_[key] {\"k\":\"[key]\"}"),
    ])
    func aFailedRunSaysWhyPlainly(message: String, shown: String) throws {
        let json: AgentKit.JSONValue = ["runId": "6", "status": "error", "error": ["message": .string(message)]]
        #expect(try #require(AutomationRunRecord(json)).failure == shown)
    }

    /// A run whose record names no workflow is Peel's (the runs are read per workflow).
    @Test func aRunNamingNoWorkflowIsPeels() throws {
        let json: AgentKit.JSONValue = ["runId": "9", "status": "error", "error": ["message": "fetch failed"]]
        #expect(try #require(AutomationRunRecord(json)).failure == AutomationFailure.notMoved)
    }

    /// Only Peel's workflow reaches Peel: a system run's failed fetch was to somewhere else.
    @Test func aSystemRunsFailedFetchIsNotPeelUnreachable() throws {
        let json: AgentKit.JSONValue = ["runId": "8", "status": "error", "workflow": "tidy-memory",
                                        "error": ["message": "fetch failed"]]
        #expect(try #require(AutomationRunRecord(json)).failure == "Didn't finish: fetch failed")
        // Read from a system workflow's runs, naming none of its own.
        let unnamed: AgentKit.JSONValue = ["runId": "8", "status": "error", "error": ["message": "fetch failed"]]
        #expect(try #require(AutomationRunRecord(unnamed, workflow: "tidy-memory")).failure == "Didn't finish: fetch failed")
    }

    // MARK: System automations

    /// strut's listing across workflows, with each automation's workflow
    /// and its category; the workflow's description and the PATCH's reply
    /// in the same body, since the stub answers every request alike.
    static let everyWorkflow = #"""
        {"automations":[
          {"id":"a-1","name":"Friday list","enabled":true,"trigger":{"every":"week"},"workflow":"peel-automation","category":"peel",
           "input":{"prompt":"Make my list"},"summary":"Every Friday"},
          {"id":"tidy","name":"Tidy memory","enabled":false,"trigger":{"every":"day","at":["12:30"]},"workflow":"tidy-memory",
           "category":"system","summary":"Every day at 12:30 PM"},
          {"id":"done-before","name":"Turned off","enabled":false,"trigger":{"every":"day"},"workflow":"turned-off","category":"system"},
          {"id":"on-already","name":"On","enabled":true,"trigger":{"every":"day"},"workflow":"other-system","category":"system"}
        ],
         "automation":{"id":"tidy","name":"Tidy memory","enabled":true,"workflow":"tidy-memory","category":"system"},
         "active":"s-1","versions":{"s-1":{"description":"Once a day, merges people and things saved twice."}}}
        """#

    private func strut() async throws -> (HTTPStub, AutomationsClient) {
        let stub = try await HTTPStub { _ in Self.everyWorkflow }
        let base = try #require(URL(string: "http://127.0.0.1:\(stub.port)"))
        let server = try #require(MemoryServer(base: base, key: "k"))
        return (stub, AutomationsClient(server: server))
    }

    /// The request lines strut saw: "PATCH /workflows/…".
    private func lines(_ stub: HTTPStub) -> [String] {
        stub.requests.map { String(($0.components(separatedBy: "\r\n").first ?? "").dropLast(" HTTP/1.1".count)) }
    }

    @Test func everyWorkflowsAutomationsAreListedWithTheirWorkflow() async throws {
        let (stub, client) = try await strut()
        defer { stub.stop() }
        let list = try await client.list()
        #expect(list.map(\.workflow) == ["peel-automation", "tidy-memory", "turned-off", "other-system"])
        #expect(list.map(\.isSystem) == [false, true, true, true])
        #expect(list[1].about == "Once a day, merges people and things saved twice.")
        #expect(list[0].about == nil)
        // One read of each system workflow, none of Peel's.
        #expect(Set(lines(stub)) == ["GET /automations", "GET /workflows/tidy-memory", "GET /workflows/turned-off",
                                     "GET /workflows/other-system"])
        // An automation strut lists without one (an older strut) is Peel's.
        let older = try automations()[1]
        #expect(older.workflow == AutomationsClient.legacyWorkflow && !older.isSystem)
    }

    @Test func eachAutomationIsAddressedOnItsOwnWorkflow() async throws {
        let (stub, client) = try await strut()
        defer { stub.stop() }
        let tidy = try await client.list()[1]
        let before = stub.requests.count
        try await client.runNow(tidy)
        _ = try await client.update(tidy, enabled: true)
        _ = try await client.runs(of: tidy)
        try await client.delete(tidy)
        #expect(Set(lines(stub).dropFirst(before)) == [
            "POST /workflows/tidy-memory/automations/tidy/fire", "PATCH /workflows/tidy-memory/automations/tidy",
            "GET /workflows/tidy-memory/runs?limit=500", "DELETE /workflows/tidy-memory/automations/tidy",
        ])
    }

    /// Each system automation is turned on once, by workflow: one strut
    /// lists off and Peel never turned on is turned on, one already on
    /// counts as done, and one done before stays as the person left it.
    @Test func systemAutomationsAreTurnedOnOnce() async throws {
        let (stub, client) = try await strut()
        defer { stub.stop() }
        let list = try await client.list()
        let before = stub.requests.count
        let (turned, now) = await client.turnOnSystem(in: list, done: ["turned-off"])
        #expect(now == ["tidy-memory", "other-system"])
        #expect(turned.map(\.enabled) == [true, true, false, true])
        let sent = Array(stub.requests.dropFirst(before))
        #expect(sent.count == 1)
        #expect(sent.first?.hasPrefix("PATCH /workflows/tidy-memory/automations/tidy ") == true)
        #expect(sent.first?.hasSuffix(#"{"enabled":true}"#) == true)
        // Once all are done, nothing more is sent.
        #expect(await client.turnOnSystem(in: turned, done: now.union(["turned-off"])).done.isEmpty)
        #expect(stub.requests.count == before + 1)
        // Deleted and made again by strut under a new id ("tidy" here), it
        // is the same workflow's: left off.
        #expect(await client.turnOnSystem(in: list, done: ["tidy-memory", "turned-off"]).done == ["other-system"])
        #expect(stub.requests.count == before + 1)
    }

    /// The connected model and its key go to strut's secret store, the other
    /// providers' keys come out; disconnected, the model and every key do.
    /// Read as the store ends up, from one that held every key before.
    @Test(arguments: [
        (AgentProvider.anthropic, "claude-sonnet-5-5", "anthropic/claude-sonnet-5-5", "ANTHROPIC_API_KEY"),
        (.openAI, "gpt-5", "openai/gpt-5", "OPENAI_API_KEY"),
        (.openRouter, "anthropic/claude-sonnet-5.5", "openrouter/anthropic/claude-sonnet-5.5", "OPENROUTER_API_KEY"),
        (.google, "gemini-4-argon", "google/gemini-4-argon", "GOOGLE_API_KEY"),
    ])
    func theConnectedModelIsHandedToStrut(provider: AgentProvider, model: String, named: String, secret: String) async throws {
        let (stub, client) = try await strut()
        defer { stub.stop() }
        let held = ["STRUT_DEFAULT_MODEL": "old/model", "ANTHROPIC_API_KEY": "old", "OPENAI_API_KEY": "old",
                    "OPENROUTER_API_KEY": "old", "GOOGLE_API_KEY": "old", "PEEL_AUTOMATION_TOKEN": "token"]
        try await client.setModel(AgentCredential(provider: provider, model: model, apiKey: "sk-test-1234"))
        // `peel-automation`'s token and port go with any hand-over: nothing listens for them.
        var store = secrets(stub, from: held)
        // A built-in is strut's own provider, never a record: its key goes under its own name.
        let raw = try #require(store["STRUT_PROVIDERS"])
        store["STRUT_PROVIDERS"] = nil
        let records = try JSONDecoder().decode([AutomationsClient.StrutProvider].self, from: Data(raw.utf8))
        #expect(records.isEmpty)
        #expect(store == ["STRUT_DEFAULT_MODEL": named, secret: "sk-test-1234"])
        try await client.setModel(nil)
        #expect(secrets(stub, from: held).isEmpty)
    }

    /// A provider the person added reaches strut as a record: id, style, URL, key and headers,
    /// and is the model's prefix. A local service with no key is told "none".
    @Test func anAddedProviderIsHandedToStrutAsARecord() async throws {
        let (stub, client) = try await strut()
        defer { stub.stop() }
        let mistral = AgentProvider(id: "mistral", name: "Mistral", style: .openai, baseURL: "https://api.mistral.ai/v1", apiKey: "k",
                                    headers: ["x-org": "acme"])
        let ollama = AgentProvider(id: "ollama", name: "Ollama", style: .openai, baseURL: "http://localhost:11434/v1")
        try await client.setModel(AgentCredential(provider: mistral, model: "mistral-large-latest", providers: [mistral, ollama]))
        var store = secrets(stub, from: [:])
        let raw = try #require(store["STRUT_PROVIDERS"])
        store["STRUT_PROVIDERS"] = nil
        let records = try JSONDecoder().decode([AutomationsClient.StrutProvider].self, from: Data(raw.utf8))
        #expect(records == [
            .init(id: "mistral", apiStyle: "openai", baseUrl: "https://api.mistral.ai/v1", apiKey: "k", headers: ["x-org": "acme"]),
            .init(id: "ollama", apiStyle: "openai", baseUrl: "http://localhost:11434/v1", apiKey: "none", headers: nil),
        ])
        #expect(store == ["STRUT_DEFAULT_MODEL": "mistral/mistral-large-latest"])
    }

    /// Every built-in with a key goes under its own name, whichever is
    /// connected, and never as a record: strut refuses a record with a
    /// built-in's id, and with it every record. A built-in without a key, or
    /// removed, has its key taken out.
    @Test func everyBuiltInKeyGoesUnderItsOwnName() async throws {
        let (stub, client) = try await strut()
        defer { stub.stop() }
        var anthropic = AgentProvider.anthropic
        anthropic.apiKey = "sk-ant"
        var google = AgentProvider.google
        google.apiKey = "g-key"
        let mistral = AgentProvider(id: "mistral", name: "Mistral", style: .openai, baseURL: "https://api.mistral.ai/v1", apiKey: "k")
        try await client.setModel(AgentCredential(provider: mistral, model: "m", providers: [anthropic, .openAI, google, mistral]))
        var store = secrets(stub, from: ["OPENAI_API_KEY": "old", "OPENROUTER_API_KEY": "old"])
        let raw = try #require(store["STRUT_PROVIDERS"])
        store["STRUT_PROVIDERS"] = nil
        let records = try JSONDecoder().decode([AutomationsClient.StrutProvider].self, from: Data(raw.utf8))
        #expect(records.map(\.id) == ["mistral"])
        #expect(store == ["STRUT_DEFAULT_MODEL": "mistral/m", "ANTHROPIC_API_KEY": "sk-ant", "GOOGLE_API_KEY": "g-key"])
    }

    /// strut's secret store after the PUTs and DELETEs it saw, from `held`.
    private func secrets(_ stub: HTTPStub, from held: [String: String]) -> [String: String] {
        var store = held
        for request in stub.requests {
            let parts = (request.components(separatedBy: "\r\n").first ?? "").split(separator: " ")
            guard parts.count > 1, parts[1].hasPrefix("/secrets/") else { continue }
            let name = String(parts[1].dropFirst("/secrets/".count))
            switch parts[0] {
            case "PUT":
                let body = request.components(separatedBy: "\r\n\r\n").last ?? ""
                store[name] = (try? AgentKit.JSONValue(parsing: body))?["value"]?.string
            case "DELETE": store[name] = nil
            default: break
            }
        }
        return store
    }

    /// strut's refusals reach the person in strut's words, on one line.
    @Test func strutsRefusalsAreItsOwnWords() throws {
        #expect(throws: PeelError.self) { try AutomationsClient.read(400, Data(#"{"error":"trigger.at: expected HH:MM"}"#.utf8)) }
        do {
            _ = try AutomationsClient.read(400, Data(#"{"error":"trigger.at:\nexpected HH:MM"}"#.utf8))
        } catch {
            #expect("\(error)".contains("strut refused: trigger.at: expected HH:MM"))
        }
        #expect(throws: PeelError.self) { try AutomationsClient.read(200, Data("not json".utf8)) }
        #expect(try AutomationsClient.read(201, Data(#"{"ok":true}"#.utf8))["ok"] == .bool(true))
    }

    /// A strut that answers 500 was reached: the view says its answer,
    /// not that strut is unreachable.
    @Test(arguments: [
        ("Internal Server Error", "strut refused: HTTP 500"),
        (#"{"error":"FTS index is\ninconsistent"}"#, "strut refused: FTS index is inconsistent"),
    ])
    func aStrutThatFailsIsNotUnreachable(reply: String, shown: String) async throws {
        let stub = try await HTTPStub(status: 500) { _ in reply }
        defer { stub.stop() }
        let base = try #require(URL(string: "http://127.0.0.1:\(stub.port)"))
        let client = AutomationsClient(server: try #require(MemoryServer(base: base, key: "k")))
        do {
            _ = try await client.list()
            Issue.record("expected a refusal")
        } catch {
            #expect("\(error)".contains(shown))
            #expect(!"\(error)".contains("Could not reach"))
        }
    }

    @Test func eachRunIsHandedItsPromptAndTheLastRun() {
        let input = AutomationsClient.input(name: "Friday", prompt: "Make my to-do list")
        #expect(input["prompt"]?.string == "Make my to-do list")
        #expect(input["since"]?.string == "{{ last.finishedAt }}")
    }

    /// strut would refuse or fill in `{{ … }}` in the person's words: kept
    /// apart on the way in, joined again on the way out.
    @Test func bracesInAPromptSurviveStrut() {
        for text in ["fix the {{ name }} bug", "{{{x}}}", "a { b } c", "plain", "}}{{", ""] {
            let escaped = AutomationsClient.escaped(text)
            #expect(!escaped.contains("{{") && !escaped.contains("}}"), "\(text)")
            #expect(AutomationsClient.unescaped(escaped) == text, "\(text)")
        }
        #expect(AutomationsClient.input(name: "n", prompt: "say {{ now }}")["prompt"]?.string?.contains("{{") == false)
    }

    /// strut gives a paused automation no next run: a paused reminder that
    /// has not run is still to come, not done.
    @Test func aPausedReminderIsNotDone() throws {
        var reminder = try automations()[1]
        reminder.enabled = false
        #expect(!reminder.isDone)
        reminder.lastRun = Automation.LastRun(runId: "1", status: "success", startedAt: nil)
        #expect(reminder.isDone)
        #expect(!reminder.isMissed)
    }

    /// A one-off whose time passed with no run (the Mac asleep) is missed,
    /// not done as if it ran; one that ran is not.
    @Test func aReminderWhoseTimePassedUnrunIsMissed() throws {
        let reminder = try automations()[1]
        #expect(reminder.isDone && reminder.isMissed)
        var paused = reminder
        paused.enabled = false
        #expect(!paused.isMissed)
    }
}
