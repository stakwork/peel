import AgentKit
import Foundation
import PeelCore

extension AutomationsClient {
    /// Whether a page of the person's own hangs under one of those named
    /// `pages`, an app's. (strut never changes the text of a page an app
    /// brought, so what is added goes on one under it.) strut would then take
    /// the rest of the app away and no newer one, so this is asked first.
    func holdsOthers(under pages: [String]) async throws -> Bool {
        guard !pages.isEmpty else { return false }
        let found = try await server.run(step: "graph/find", [
            "node_type": "Concept", "limit": 500, "where": ["name": ["in": .array(pages.map { .string($0) })]]])
        // A step that failed answers in words.
        guard let nodes = found["nodes"]?.array else { throw PeelError("strut's reply was unreadable.") }
        for ref in nodes.compactMap({ $0["ref_id"]?.string }) {
            let under = try await server.run(step: "graph/graph-neighbors", ["ref_id": .string(ref), "edge_type": ["PARENT_OF"], "direction": "forward"])
            guard let list = under.array else { throw PeelError("strut's reply was unreadable.") }
            if list.contains(where: { !pages.contains($0["name"]?.string ?? "") }) { return true }
        }
        return false
    }
}
