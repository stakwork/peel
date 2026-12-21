import AgentKit
import Foundation
import Synchronization
import Testing
@testable import PeelAgent
@testable import PeelCore

@Suite("StrutServerAlertConceptStore")
struct ServerAlertConceptStoreTests {
    /// Minimal in-memory Concept graph backing `GraphStepRunner` for testing
    /// `Personal` -> `Server Alerts` -> `<server> alerts` reads, creates, and edits.
    final class FakeGraphRunner: GraphStepRunner, @unchecked Sendable {
        struct Node {
            var refID: String
            var name: String
            var description: String?
            var docs: String
        }

        private let state = Mutex<(
            nodesByName: [String: Node],
            nodesByRef: [String: Node],
            children: [String: [String]],
            calls: [(step: String, args: AgentKit.JSONValue)],
            nextID: Int,
            llmOutput: AgentKit.JSONValue?
        )>(([:], [:], [:], [], 1, nil))

        var recordedCalls: [(step: String, args: AgentKit.JSONValue)] {
            state.withLock { $0.calls }
        }

        func setLLMOutput(_ output: AgentKit.JSONValue) {
            state.withLock { $0.llmOutput = output }
        }

        func node(named name: String) -> Node? {
            state.withLock { $0.nodesByName[name.lowercased()] }
        }

        func children(of parentRefID: String) -> [String] {
            state.withLock { $0.children[parentRefID] ?? [] }
        }

        func run(step path: String, _ arguments: AgentKit.JSONValue, slow: Bool) async throws -> AgentKit.JSONValue {
            state.withLock { $0.calls.append((path, arguments)) }
            switch path {
            case "graph/graph-get":
                let name = arguments["name"]?.string ?? ""
                return state.withLock { s in
                    guard let node = s.nodesByName[name.lowercased()] else {
                        return .object(["error": .string("not_found: no Concept named \(name)")])
                    }
                    var out: [String: AgentKit.JSONValue] = [
                        "ref_id": .string(node.refID),
                        "node_type": .string("Concept"),
                        "name": .string(node.name),
                        "properties": .object([
                            "name": .string(node.name),
                            "description": .string(node.description ?? ""),
                            "docs": .string(node.docs),
                        ]),
                    ]
                    if arguments["children"]?.string == "PARENT_OF" {
                        let kids = (s.children[node.refID] ?? []).compactMap { ref -> AgentKit.JSONValue? in
                            guard let child = s.nodesByRef[ref] else { return nil }
                            return .object([
                                "ref_id": .string(child.refID),
                                "node_type": .string("Concept"),
                                "name": .string(child.name),
                                "description": .string(child.description ?? ""),
                            ])
                        }
                        out["children"] = .array(kids)
                    }
                    return .object(out)
                }

            case "graph/create-node":
                let nodeData = arguments["node_data"]
                let name = nodeData?["name"]?.string ?? "Untitled"
                let desc = nodeData?["description"]?.string
                let docs = nodeData?["docs"]?.string ?? ""
                return state.withLock { s in
                    let ref = "concept_\(s.nextID)"
                    s.nextID += 1
                    let node = Node(refID: ref, name: name, description: desc, docs: docs)
                    s.nodesByName[name.lowercased()] = node
                    s.nodesByRef[ref] = node
                    return .object(["ref_id": .string(ref), "name": .string(name)])
                }

            case "graph/create-triplet":
                let sourceRef = arguments["source_ref_id"]?.string ?? ""
                let targetData = arguments["target_data"]
                let name = targetData?["name"]?.string ?? "Untitled"
                let desc = targetData?["description"]?.string
                let docs = targetData?["docs"]?.string ?? ""
                return state.withLock { s in
                    let ref = "concept_\(s.nextID)"
                    s.nextID += 1
                    let node = Node(refID: ref, name: name, description: desc, docs: docs)
                    s.nodesByName[name.lowercased()] = node
                    s.nodesByRef[ref] = node
                    s.children[sourceRef, default: []].append(ref)
                    return .object(["target_ref_id": .string(ref), "ref_id": .string(ref)])
                }

            case "graph/edit-node":
                let ref = arguments["ref_id"]?.string ?? ""
                return try state.withLock { s in
                    guard var node = s.nodesByRef[ref] else {
                        throw PeelError("not_found")
                    }
                    if let newDocs = arguments["node_data"]?["docs"]?.string {
                        if !node.docs.isEmpty {
                            throw PeelError("graph/edit-node refuses node_data.docs when docs already exists")
                        }
                        node.docs = newDocs
                    }
                    if let edits = arguments["edits"]?.array {
                        for edit in edits {
                            guard let old = edit["old"]?.string, let replacement = edit["new"]?.string else { continue }
                            guard node.docs.contains(old) else {
                                throw PeelError("edit old text not found")
                            }
                            node.docs = node.docs.replacingOccurrences(of: old, with: replacement)
                        }
                    }
                    s.nodesByRef[ref] = node
                    s.nodesByName[node.name.lowercased()] = node
                    return .object(["ref_id": .string(ref)])
                }

            case "llm":
                if let out = state.withLock({ $0.llmOutput }) {
                    return out
                }
                return .object(["verdict": .string("digest"), "reason": .string("Default stub")])

            default:
                return .object([:])
            }
        }
    }

    @Test("Creates Personal -> Server Alerts -> <server> alerts hierarchy on first feedback and edits with exact edits afterwards")
    func hierarchyCreateAndEdit() async throws {
        let runner = FakeGraphRunner()
        let store = StrutServerAlertConceptStore(runner: runner, cacheTTL: 60)
        let at = Date(timeIntervalSince1970: 1_766_140_800)

        let event1 = ServerEvent(
            origin: "https://strut.stakwork.stadeum.ai",
            id: "msg_10",
            seq: 10,
            kind: "run",
            severity: "normal",
            title: "Routine CI green",
            rawJSON: "{}",
            receivedAt: at
        )

        // First feedback bootstraps Personal -> Server Alerts -> stakwork alerts.
        let page1 = try await store.recordFeedback(
            event: event1,
            feedback: .noisy,
            serverTitle: "stakwork",
            note: "ignore routine CI",
            at: at
        )
        #expect(page1.name == "stakwork alerts")
        #expect(page1.docs.contains("Show less like this (noisy)"))
        #expect(page1.docs.contains("Routine CI green"))

        let personal = try #require(runner.node(named: "Personal"))
        let serverAlerts = try #require(runner.node(named: "Server Alerts"))
        let stakworkAlerts = try #require(runner.node(named: "stakwork alerts"))
        #expect(runner.children(of: personal.refID).contains(serverAlerts.refID))
        #expect(runner.children(of: serverAlerts.refID).contains(stakworkAlerts.refID))

        // Second feedback on another event updates existing Concept using `edits` (not `node_data.docs`).
        let event2 = ServerEvent(
            origin: "https://strut.stakwork.stadeum.ai",
            id: "msg_11",
            seq: 11,
            kind: "proposal",
            severity: "high",
            title: "Prod deploy waiting",
            rawJSON: "{}",
            receivedAt: at
        )
        let page2 = try await store.recordFeedback(
            event: event2,
            feedback: .wanted,
            serverTitle: "stakwork",
            note: nil,
            at: at
        )
        #expect(page2.docs.contains("Routine CI green"))
        #expect(page2.docs.contains("Prod deploy waiting"))
        #expect(page2.docs.contains("Always alert me for this (wanted)"))

        // Verify edit-node used `edits` array.
        let editCalls = runner.recordedCalls.filter { $0.step == "graph/edit-node" }
        #expect(editCalls.count == 1)
        #expect(editCalls[0].args["edits"]?.array?.count == 1)
        #expect(editCalls[0].args["node_data"] == nil)

        // Appending a global rule updates `Server Alerts` and invalidates read cache.
        _ = try await store.appendRule("Only wake me for prod incidents", serverTitle: nil, origin: nil)
        let rules = try await store.readRules(serverTitle: "stakwork", origin: event1.origin)
        #expect(rules.globalPage?.docs.contains("Only wake me for prod incidents") == true)
        #expect(rules.serverPage?.docs.contains("Prod deploy waiting") == true)
        #expect(rules.childNames == ["stakwork alerts"])
    }

    @Test("StrutLlmAlertClassifier invokes llm step with structured schema and parses response")
    func llmClassifier() async throws {
        let runner = FakeGraphRunner()
        runner.setLLMOutput(.object([
            "verdict": .string("urgent"),
            "reason": .string("Matches prod security incident rule"),
        ]))
        let classifier = StrutLlmAlertClassifier(runner: runner)

        let event = ServerEvent(
            origin: "https://infosec.stadeum.ai",
            id: "sec_9",
            seq: 9,
            kind: "alert",
            severity: "high",
            title: "CVE-2026-9999 detected in prod",
            summary: "Needs immediate triage",
            rawJSON: "{}",
            receivedAt: Date(timeIntervalSince1970: 1_766_140_800)
        )
        let rules = ServerAlertRules(
            globalPage: ServerAlertConceptPage(refID: "g1", name: "Server Alerts", docs: "## Rules\n- Security CVEs in prod are urgent"),
            serverPage: ServerAlertConceptPage(refID: "s1", name: "infosec alerts", docs: "## Rules\n- Always escalate prod CVEs"),
            serverConceptName: "infosec alerts"
        )

        let evaluation = try await classifier.classify(event: event, serverTitle: "infosec", rules: rules)
        #expect(evaluation.verdict == .urgent)
        #expect(evaluation.reason == "Matches prod security incident rule")
        #expect(evaluation.usedModel)

        let llmCall = try #require(runner.recordedCalls.last)
        #expect(llmCall.step == "llm")
        let prompt = llmCall.args["prompt"]?.string ?? ""
        #expect(prompt.contains("Security CVEs in prod are urgent"))
        #expect(prompt.contains("Always escalate prod CVEs"))
        #expect(prompt.contains("CVE-2026-9999 detected in prod"))
    }
}
