import AgentKit
import Foundation
import PeelCore

/// The person's own pages hung under an app's (strut never changes the text
/// of a page an app brought, so what is added goes on one under it). strut
/// won't replace an app with such a page, so an update takes them off, and
/// hangs them again under the page of the same name.
struct PageUnder: Equatable {
    let parent: String
    let page: String
}

extension AutomationsClient {
    /// Takes off every page under those named `pages` that is not one of them.
    func takeOffPages(under pages: [String]) async throws -> [PageUnder] {
        var off: [PageUnder] = []
        do {
            for (name, ref) in try await refs(of: pages).sorted(by: { $0.key < $1.key }) {
                let under = try await server.run(step: "graph/graph-neighbors", ["ref_id": .string(ref), "edge_type": ["PARENT_OF"], "direction": "forward"])
                guard let list = under.array else { throw PeelError("strut's reply was unreadable.") }
                for page in list {
                    guard let id = page["ref_id"]?.string, !pages.contains(page["name"]?.string ?? "") else { continue }
                    // Noted first: a lost answer may have done it.
                    off.append(PageUnder(parent: name, page: id))
                    _ = try await server.run(step: "graph/delete-edge", ["source_ref_id": .string(ref), "edge_type": "PARENT_OF", "target_ref_id": .string(id)])
                }
            }
        } catch {
            await hang(off)
            throw error
        }
        return off
    }

    /// Hangs them again. One whose parent the new version dropped stays, under none.
    func hang(_ pages: [PageUnder]) async {
        guard !pages.isEmpty, let refs = try? await refs(of: Array(Set(pages.map(\.parent)))) else { return }
        for page in pages {
            guard let parent = refs[page.parent] else { continue }
            _ = try? await server.run(step: "graph/create-triplet", ["source_ref_id": .string(parent), "edge_type": "PARENT_OF", "target_ref_id": .string(page.page)])
        }
    }

    private func refs(of pages: [String]) async throws -> [String: String] {
        guard !pages.isEmpty else { return [:] }
        let found = try await server.run(step: "graph/find", [
            "node_type": "Concept", "limit": 500, "where": ["name": ["in": .array(pages.map { .string($0) })]]])
        guard let nodes = found["nodes"]?.array else { throw PeelError("strut's reply was unreadable.") }
        return Dictionary(nodes.compactMap { node in
            guard let name = (node["name"] ?? node["properties"]?["name"])?.string, let ref = node["ref_id"]?.string else { return nil }
            return (name, ref)
        }, uniquingKeysWith: { first, _ in first })
    }
}
