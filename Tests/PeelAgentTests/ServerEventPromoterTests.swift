import AgentKit
import Foundation
import Synchronization
import Testing
@testable import PeelAgent
@testable import PeelCore

@Suite("StrutServerEventPromoter")
struct ServerEventPromoterTests {
    final class StubRunner: GraphStepRunner, @unchecked Sendable {
        let calls = Mutex<[(step: String, args: AgentKit.JSONValue)]>([])
        func run(step path: String, _ arguments: AgentKit.JSONValue, slow: Bool) async throws -> AgentKit.JSONValue {
            calls.withLock { $0.append((path, arguments)) }
            switch path {
            case "graph/create-schema":
                return .object(["status": .string("ok")])
            case "graph/create-node":
                return .object(["ref_id": .string("alert_ref_100")])
            case "graph/edit-node":
                return .object(["ref_id": .string("alert_ref_100")])
            case "graph/graph-get":
                return .object(["ref_id": .string("owner_ref_1"), "name": .string("Paul")])
            case "graph/assert":
                return .object(["edge_ref_id": .string("edge_ref_1")])
            default:
                return .object([:])
            }
        }
    }

    @Test("Promotes new alert via create-schema, create-node, owner lookup, and graph/assert; updates existing via edit-node")
    func promoteAndEdit() async throws {
        let runner = StubRunner()
        let promoter = StrutServerEventPromoter(runner: runner)
        let at = Date(timeIntervalSince1970: 1_766_140_800)

        var event = ServerEvent(
            origin: "https://strut.stakwork.stadeum.ai",
            id: "msg_01",
            dedupeKey: "proposal:prop_123",
            seq: 5,
            kind: "proposal",
            severity: "high",
            title: "Prod deploy waiting",
            summary: "PR #1430 passed checks",
            rawJSON: "{}",
            receivedAt: at
        )

        let refID = try await promoter.promote(event: event, interaction: .opened, at: at)
        #expect(refID == "alert_ref_100")

        let firstCalls = runner.calls.withLock { $0 }
        #expect(firstCalls.map(\.step) == [
            "graph/create-schema",
            "graph/create-node",
            "graph/graph-get",
            "graph/assert",
        ])
        #expect(firstCalls[1].args["node_type"]?.string == "ServerAlert")
        #expect(firstCalls[3].args["source_ref_id"]?.string == "owner_ref_1")
        #expect(firstCalls[3].args["target_ref_id"]?.string == "alert_ref_100")
        #expect(firstCalls[3].args["edge_type"]?.string == "INTERACTED_WITH_ALERT")

        // Second interaction on already-promoted event uses graph/edit-node and skips create-schema.
        event.graphRefID = refID
        let refID2 = try await promoter.promote(event: event, interaction: .approved, at: at.addingTimeInterval(60))
        #expect(refID2 == "alert_ref_100")

        let allCalls = runner.calls.withLock { $0 }
        let secondCalls = Array(allCalls.dropFirst(4))
        #expect(secondCalls.map(\.step) == [
            "graph/edit-node",
            "graph/graph-get",
            "graph/assert",
        ])
        #expect(secondCalls[0].args["ref_id"]?.string == "alert_ref_100")
    }
}
