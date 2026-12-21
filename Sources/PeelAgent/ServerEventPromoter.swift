import AgentKit
import Foundation
import PeelCore

/// Minimal seam over `MemoryServer.run(step:_:slow:)` so `StrutServerEventPromoter`
/// can be unit-tested against a stub without launching `BundledStrut`.
public protocol GraphStepRunner: Sendable {
    func run(step path: String, _ arguments: AgentKit.JSONValue, slow: Bool) async throws -> AgentKit.JSONValue
}

extension MemoryServer: GraphStepRunner {}

/// Promotes an interacted `ServerEvent` into the user's local graph DB
/// (`workspace/graph/graph.lbug`) via Peel's bundled Strut (`MemoryServer`):
/// 1. Registers the `ServerAlert` node schema once (`graph/create-schema`, idempotent).
/// 2. Creates the `ServerAlert` node (`graph/create-node`) or updates the existing
///    node (`graph/edit-node`) when `event.graphRefID` is already set.
/// 3. Links the `ServerAlert` node to the user's owner node (`graph/graph-get`
///    with `{ "owner": true }` + `graph/assert`).
public actor StrutServerEventPromoter: ServerEventGraphPromoter {
    private let runner: any GraphStepRunner
    private var schemaEnsured = false

    public init(runner: any GraphStepRunner) {
        self.runner = runner
    }

    public init(server: MemoryServer) {
        self.runner = server
    }

    public func promote(event: ServerEvent, interaction: ServerEventInteraction, at: Date) async throws -> String {
        try await ensureSchema()
        let isoAt = Self.isoString(at)

        var nodeData: [String: AgentKit.JSONValue] = [
            "origin": .string(event.origin),
            "event_id": .string(event.id),
            "kind": .string(event.kind),
            "title": .string(event.title),
            "interaction": .string(interaction.rawValue),
            "at": .string(isoAt),
        ]
        if let summary = event.summary, !summary.isEmpty {
            nodeData["summary"] = .string(summary)
        }

        let alertRefID: String
        if let existingRef = event.graphRefID, !existingRef.isEmpty {
            var editData: [String: AgentKit.JSONValue] = [
                "title": .string(event.title),
                "interaction": .string(interaction.rawValue),
                "at": .string(isoAt),
            ]
            if let summary = event.summary, !summary.isEmpty {
                editData["summary"] = .string(summary)
            }
            _ = try await runner.run(
                step: "graph/edit-node",
                .object([
                    "ref_id": .string(existingRef),
                    "node_data": .object(editData),
                ]),
                slow: false
            )
            alertRefID = existingRef
        } else {
            let created = try await runner.run(
                step: "graph/create-node",
                .object([
                    "node_type": .string("ServerAlert"),
                    "node_data": .object(nodeData),
                ]),
                slow: false
            )
            guard let refID = Self.extractRefID(from: created) else {
                throw PeelError("graph/create-node returned no ref_id for ServerAlert")
            }
            alertRefID = refID
        }

        // Best-effort link to the owner node (`is_owner: true`); if no owner node
        // exists yet in a brand-new graph, the ServerAlert node is still promoted.
        if let owner = try? await fetchOwner() {
            let host = URL(string: event.origin)?.host ?? event.origin
            let actorLabel = owner.name ?? "User"
            let sentence = "\(actorLabel) \(interaction.rawValue) alert \"\(event.title)\" from \(host)"
            _ = try? await runner.run(
                step: "graph/assert",
                .object([
                    "source_ref_id": .string(owner.refID),
                    "edge_type": .string("INTERACTED_WITH_ALERT"),
                    "target_ref_id": .string(alertRefID),
                    "text": .string(sentence),
                    "valid_at": .string(isoAt),
                    "create_schema_if_missing": .bool(true),
                    "cardinality": .string("many"),
                ]),
                slow: false
            )
        }

        return alertRefID
    }

    // MARK: - Private helpers

    private func ensureSchema() async throws {
        guard !schemaEnsured else { return }
        _ = try await runner.run(
            step: "graph/create-schema",
            .object([
                "type": .string("ServerAlert"),
                "type_description": .string("A Stadeum server alert that the user interacted with in Peel."),
                "attributes": .object([
                    "origin": .string("string"),
                    "event_id": .string("string"),
                    "kind": .string("string"),
                    "title": .string("string"),
                    "summary": .string("?string"),
                    "interaction": .string("string"),
                    "at": .string("string"),
                ]),
                "key_spec": .string("origin-event_id"),
                "title_key": .string("title"),
                "description_key": .string("summary"),
                "index": .array([.string("title"), .string("summary"), .string("origin"), .string("kind")]),
                "role": .string("record"),
            ]),
            slow: false
        )
        schemaEnsured = true
    }

    private func fetchOwner() async throws -> (refID: String, name: String?)? {
        let output = try await runner.run(
            step: "graph/graph-get",
            .object(["owner": .bool(true)]),
            slow: false
        )
        guard let refID = Self.extractRefID(from: output) else { return nil }
        let name = output["name"]?.string ?? output["properties"]?["name"]?.string
        return (refID, name)
    }

    private static func extractRefID(from value: AgentKit.JSONValue) -> String? {
        if let direct = value["ref_id"]?.string, !direct.isEmpty { return direct }
        if let nested = value["node"]?["ref_id"]?.string, !nested.isEmpty { return nested }
        return nil
    }

    private static func isoString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}
