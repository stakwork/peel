import AgentKit
import Foundation
import PeelCore

// Peel-side LadybugDB graph schemas and CRUD store for the personal alert model
// (Alert System plan, Work Item 3).
//
// Node types (domain: "alerts"):
//   - AlertInterest          (key: interest_id)
//   - NotificationPreference (key: pref_id)
//   - UserStatus             (key: status_id = "self")
//   - StadeumAlertCursor     (key: stadeum_url)
//   - AlertInboxItem         (key: inbox_id = "<stadeum_url>:<alert_id>")
//
// Edges:
//   - (AlertInboxItem)-[:MATCHED_INTEREST]->(AlertInterest)
//   - (AlertInterest)-[:ABOUT_TOPIC]->(Topic)
//   - (AlertInboxItem)-[:FROM_CURSOR]->(StadeumAlertCursor)
//
// Note: Strut reserves `updated_at` as an internal system stamp, so
// `NotificationPreference` and `UserStatus` store `pref_updated_at` and
// `status_updated_at` in LadybugDB and map them to `updatedAt` in Swift.

/// Schema descriptor for one LadybugDB node type created via `graph/create-schema`.
public struct AlertGraphSchemaSpec: Sendable, Equatable {
    public let type: String
    public let keySpec: String
    public let titleKey: String
    public let descriptionKey: String?
    public let domain: String
    public let typeDescription: String
    public let attributes: [String: String]

    public func createSchemaArguments() -> AgentKit.JSONValue {
        var attrs: [String: AgentKit.JSONValue] = [:]
        for (k, v) in attributes {
            attrs[k] = .string(v)
        }
        var args: [String: AgentKit.JSONValue] = [
            "type": .string(type),
            "key_spec": .string(keySpec),
            "title_key": .string(titleKey),
            "domain": .string(domain),
            "type_description": .string(typeDescription),
            "attributes": .object(attrs),
        ]
        if let descriptionKey {
            args["description_key"] = .string(descriptionKey)
        }
        return .object(args)
    }
}

/// Canonical LadybugDB schemas and edge names for Peel's personal alert graph.
public enum AlertGraphSchemas {
    public static let domain = "alerts"

    // Node type names
    public static let alertInterestType = "AlertInterest"
    public static let notificationPreferenceType = "NotificationPreference"
    public static let userStatusType = "UserStatus"
    public static let stadeumAlertCursorType = "StadeumAlertCursor"
    public static let alertInboxItemType = "AlertInboxItem"

    // Edge type names
    public static let matchedInterestEdge = "MATCHED_INTEREST"
    public static let aboutTopicEdge = "ABOUT_TOPIC"
    public static let fromCursorEdge = "FROM_CURSOR"

    public static let alertInterest = AlertGraphSchemaSpec(
        type: alertInterestType,
        keySpec: "interest_id",
        titleKey: "name",
        descriptionKey: "instructions",
        domain: domain,
        typeDescription: "Personal topics, systems, or responsibilities the user cares about for Stadeum alerts.",
        attributes: [
            "interest_id": "string",
            "name": "string",
            "systems": "list",
            "tags": "list",
            "min_severity": "string",
            "priority": "string",
            "instructions": "?string",
            "enabled": "boolean",
        ]
    )

    public static let notificationPreference = AlertGraphSchemaSpec(
        type: notificationPreferenceType,
        keySpec: "pref_id",
        titleKey: "scope",
        descriptionKey: nil,
        domain: domain,
        typeDescription: "Agent-readable personal notification rules (quiet hours, critical override, delivery style).",
        attributes: [
            "pref_id": "string",
            "scope": "string",
            "quiet_hours_json": "?string",
            "allow_critical_override": "boolean",
            "auto_ack_low_severity": "boolean",
            "delivery_style": "string",
            "digest_window_min": "?int",
            "pref_updated_at": "string",
        ]
    )

    public static let userStatus = AlertGraphSchemaSpec(
        type: userStatusType,
        keySpec: "status_id",
        titleKey: "state",
        descriptionKey: "note",
        domain: domain,
        typeDescription: "The user's canonical availability status on Peel, synced outward to chosen linked Stadeums.",
        attributes: [
            "status_id": "string",
            "state": "string",
            "note": "?string",
            "until": "?string",
            "advertise_to": "list",
            "status_updated_at": "string",
        ]
    )

    public static let stadeumAlertCursor = AlertGraphSchemaSpec(
        type: stadeumAlertCursorType,
        keySpec: "stadeum_url",
        titleKey: "stadeum_url",
        descriptionKey: nil,
        domain: domain,
        typeDescription: "Per-Stadeum pull cursor and push-wake registration state.",
        attributes: [
            "stadeum_url": "string",
            "last_seq": "int",
            "last_pulled_at": "?string",
            "push_registered_at": "?string",
            "last_error": "?string",
        ]
    )

    public static let alertInboxItem = AlertGraphSchemaSpec(
        type: alertInboxItemType,
        keySpec: "inbox_id",
        titleKey: "title",
        descriptionKey: "summary",
        domain: domain,
        typeDescription: "Local record of an alert pulled from a linked Stadeum, its triage verdict, and user state.",
        attributes: [
            "inbox_id": "string",
            "stadeum_url": "string",
            "alert_id": "string",
            "seq": "int",
            "system": "string",
            "severity": "string",
            "title": "string",
            "summary": "string",
            "received_at": "string",
            "triage_verdict": "string",
            "triage_reason": "string",
            "surfaced_to_user": "boolean",
            "user_state": "string",
            "response_sent_at": "?string",
        ]
    )

    public static let all: [AlertGraphSchemaSpec] = [
        alertInterest,
        notificationPreference,
        userStatus,
        stadeumAlertCursor,
        alertInboxItem,
    ]
}

/// Minimal abstraction over `MemoryServer.run(step:_:slow:)` so `AlertGraphStore`
/// can run against bundled Strut / Peel Home or an in-memory test double.
public protocol GraphStepRunner: Sendable {
    func run(step path: String, _ arguments: AgentKit.JSONValue, slow: Bool) async throws -> AgentKit.JSONValue
}

extension MemoryServer: GraphStepRunner {}

/// Graph-native persistence for Peel's personal alert model in LadybugDB.
public struct AlertGraphStore: Sendable {
    private let runner: any GraphStepRunner

    public init(runner: any GraphStepRunner) {
        self.runner = runner
    }

    public init(server: MemoryServer) {
        self.runner = server
    }

    // MARK: - Schema Bootstrap

    /// Ensures all 5 Peel alert schemas exist in LadybugDB. Idempotent.
    public func ensureSchemas() async throws {
        for spec in AlertGraphSchemas.all {
            let exists: Bool
            do {
                let res = try await runner.run(step: "graph/get-ontology-type", ["type": .string(spec.type)], slow: false)
                exists = res["type"]?.string == spec.type || res["name"]?.string == spec.type
            } catch {
                exists = false
            }
            if !exists {
                _ = try await runner.run(step: "graph/create-schema", spec.createSchemaArguments(), slow: false)
            }
        }
    }

    // MARK: - AlertInterest

    public func listInterests() async throws -> [AlertInterest] {
        let nodes = try await findNodes(type: AlertGraphSchemas.alertInterestType)
        return nodes.compactMap(Self.decodeInterest)
    }

    @discardableResult
    public func upsertInterest(_ interest: AlertInterest) async throws -> String? {
        var props: [String: AgentKit.JSONValue] = [
            "interest_id": .string(interest.interestId),
            "name": .string(interest.name),
            "systems": .array(interest.systems.map(AgentKit.JSONValue.string)),
            "tags": .array(interest.tags.map(AgentKit.JSONValue.string)),
            "min_severity": .string(interest.minSeverity.rawValue),
            "priority": .string(interest.priority.rawValue),
            "enabled": .bool(interest.enabled),
        ]
        if let instructions = interest.instructions, !instructions.isEmpty {
            props["instructions"] = .string(instructions)
        }
        return try await createNode(type: AlertGraphSchemas.alertInterestType, data: props)
    }

    public func deleteInterest(interestId: String) async throws {
        if let refId = try await refId(type: AlertGraphSchemas.alertInterestType, key: "interest_id", value: interestId) {
            _ = try await runner.run(step: "graph/delete-node", ["ref_id": .string(refId)], slow: false)
        }
    }

    /// Creates `(AlertInterest)-[:ABOUT_TOPIC]->(Topic)` when linking an interest to a personal Topic node.
    public func linkInterestToTopic(interestId: String, topicRefId: String) async throws {
        guard let interestRef = try await refId(type: AlertGraphSchemas.alertInterestType, key: "interest_id", value: interestId) else {
            return
        }
        _ = try await runner.run(step: "graph/create-triplet", [
            "source_ref_id": .string(interestRef),
            "edge_type": .string(AlertGraphSchemas.aboutTopicEdge),
            "target_ref_id": .string(topicRefId),
            "create_schema_if_missing": .bool(true),
        ], slow: false)
    }

    // MARK: - NotificationPreference

    public func listPreferences() async throws -> [NotificationPreference] {
        let nodes = try await findNodes(type: AlertGraphSchemas.notificationPreferenceType)
        return nodes.compactMap(Self.decodePreference)
    }

    @discardableResult
    public func upsertPreference(_ pref: NotificationPreference) async throws -> String? {
        var props: [String: AgentKit.JSONValue] = [
            "pref_id": .string(pref.prefId),
            "scope": .string(pref.scope),
            "allow_critical_override": .bool(pref.allowCriticalOverride),
            "auto_ack_low_severity": .bool(pref.autoAckLowSeverity),
            "delivery_style": .string(pref.deliveryStyle.rawValue),
            "pref_updated_at": .string(Self.isoString(pref.updatedAt)),
        ]
        if let quietJSON = pref.quietHours?.jsonString {
            props["quiet_hours_json"] = .string(quietJSON)
        }
        if let digest = pref.digestWindowMin {
            props["digest_window_min"] = .number(Double(digest))
        }
        return try await createNode(type: AlertGraphSchemas.notificationPreferenceType, data: props)
    }

    // MARK: - UserStatus

    public func getUserStatus() async throws -> UserStatus {
        let nodes = try await findNodes(type: AlertGraphSchemas.userStatusType, filter: ["status_id": .string(UserStatus.selfID)])
        return nodes.compactMap(Self.decodeUserStatus).first ?? UserStatus()
    }

    @discardableResult
    public func upsertUserStatus(_ status: UserStatus) async throws -> String? {
        var props: [String: AgentKit.JSONValue] = [
            "status_id": .string(status.statusId),
            "state": .string(status.state.rawValue),
            "advertise_to": .array(status.advertiseTo.map(AgentKit.JSONValue.string)),
            "status_updated_at": .string(Self.isoString(status.updatedAt)),
        ]
        if let note = status.note, !note.isEmpty {
            props["note"] = .string(note)
        }
        if let until = status.until {
            props["until"] = .string(Self.isoString(until))
        }
        return try await createNode(type: AlertGraphSchemas.userStatusType, data: props)
    }

    // MARK: - StadeumAlertCursor

    public func listCursors() async throws -> [StadeumAlertCursor] {
        let nodes = try await findNodes(type: AlertGraphSchemas.stadeumAlertCursorType)
        return nodes.compactMap(Self.decodeCursor)
    }

    public func getCursor(stadeumURL: String) async throws -> StadeumAlertCursor {
        let nodes = try await findNodes(type: AlertGraphSchemas.stadeumAlertCursorType, filter: ["stadeum_url": .string(stadeumURL)])
        return nodes.compactMap(Self.decodeCursor).first ?? StadeumAlertCursor(stadeumURL: stadeumURL)
    }

    @discardableResult
    public func upsertCursor(_ cursor: StadeumAlertCursor) async throws -> String? {
        var props: [String: AgentKit.JSONValue] = [
            "stadeum_url": .string(cursor.stadeumURL),
            "last_seq": .number(Double(cursor.lastSeq)),
        ]
        if let pulled = cursor.lastPulledAt {
            props["last_pulled_at"] = .string(Self.isoString(pulled))
        }
        if let pushReg = cursor.pushRegisteredAt {
            props["push_registered_at"] = .string(Self.isoString(pushReg))
        }
        if let err = cursor.lastError, !err.isEmpty {
            props["last_error"] = .string(err)
        }
        return try await createNode(type: AlertGraphSchemas.stadeumAlertCursorType, data: props)
    }

    // MARK: - AlertInboxItem + Edges

    public func listInbox() async throws -> [AlertInboxItem] {
        let nodes = try await findNodes(type: AlertGraphSchemas.alertInboxItemType)
        return nodes.compactMap(Self.decodeInboxItem).sorted { $0.receivedAt > $1.receivedAt }
    }

    /// Upserts an `AlertInboxItem` and creates:
    /// - `(AlertInboxItem)-[:FROM_CURSOR]->(StadeumAlertCursor)`
    /// - `(AlertInboxItem)-[:MATCHED_INTEREST]->(AlertInterest)` for each matched interest id.
    @discardableResult
    public func upsertInboxItem(_ item: AlertInboxItem) async throws -> String? {
        var props: [String: AgentKit.JSONValue] = [
            "inbox_id": .string(item.inboxId),
            "stadeum_url": .string(item.stadeumURL),
            "alert_id": .string(item.alertId),
            "seq": .number(Double(item.seq)),
            "system": .string(item.system),
            "severity": .string(item.severity.rawValue),
            "title": .string(item.title),
            "summary": .string(item.summary),
            "received_at": .string(Self.isoString(item.receivedAt)),
            "triage_verdict": .string(item.triageVerdict.rawValue),
            "triage_reason": .string(item.triageReason),
            "surfaced_to_user": .bool(item.surfacedToUser),
            "user_state": .string(item.userState.rawValue),
        ]
        if let sent = item.responseSentAt {
            props["response_sent_at"] = .string(Self.isoString(sent))
        }
        let inboxRef = try await createNode(type: AlertGraphSchemas.alertInboxItemType, data: props)

        if let inboxRef {
            // Link FROM_CURSOR
            if let cursorRef = try await refId(type: AlertGraphSchemas.stadeumAlertCursorType, key: "stadeum_url", value: item.stadeumURL) {
                _ = try await runner.run(step: "graph/create-triplet", [
                    "source_ref_id": .string(inboxRef),
                    "edge_type": .string(AlertGraphSchemas.fromCursorEdge),
                    "target_ref_id": .string(cursorRef),
                    "create_schema_if_missing": .bool(true),
                ], slow: false)
            }
            // Link MATCHED_INTEREST for each matched interest
            for interestId in item.matchedInterestIds {
                if let interestRef = try await refId(type: AlertGraphSchemas.alertInterestType, key: "interest_id", value: interestId) {
                    _ = try await runner.run(step: "graph/create-triplet", [
                        "source_ref_id": .string(inboxRef),
                        "edge_type": .string(AlertGraphSchemas.matchedInterestEdge),
                        "target_ref_id": .string(interestRef),
                        "create_schema_if_missing": .bool(true),
                    ], slow: false)
                }
            }
        }
        return inboxRef
    }

    public func updateInboxUserState(inboxId: String, userState: AlertUserState, responseSentAt: Date? = nil) async throws {
        guard let ref = try await refId(type: AlertGraphSchemas.alertInboxItemType, key: "inbox_id", value: inboxId) else {
            return
        }
        var patch: [String: AgentKit.JSONValue] = [
            "user_state": .string(userState.rawValue),
        ]
        if let responseSentAt {
            patch["response_sent_at"] = .string(Self.isoString(responseSentAt))
        }
        _ = try await runner.run(step: "graph/edit-node", [
            "ref_id": .string(ref),
            "node_data": .object(patch),
        ], slow: false)
    }

    // MARK: - Graph Helpers

    private func createNode(type: String, data: [String: AgentKit.JSONValue]) async throws -> String? {
        let out = try await runner.run(step: "graph/create-node", [
            "node_type": .string(type),
            "node_data": .object(data),
        ], slow: false)
        return out["ref_id"]?.string ?? out["node"]?["ref_id"]?.string
    }

    private func findNodes(type: String, filter: [String: AgentKit.JSONValue]? = nil) async throws -> [AgentKit.JSONValue] {
        var args: [String: AgentKit.JSONValue] = [
            "node_type": .string(type),
            "limit": .number(500),
        ]
        if let filter, !filter.isEmpty {
            args["where"] = .object(filter)
        }
        let out = try await runner.run(step: "graph/find", .object(args), slow: false)
        return out["nodes"]?.array ?? out.array ?? []
    }

    private func refId(type: String, key: String, value: String) async throws -> String? {
        let nodes = try await findNodes(type: type, filter: [key: .string(value)])
        return nodes.first?["ref_id"]?.string
    }

    // MARK: - Decoding Helpers

    private static func props(of node: AgentKit.JSONValue) -> [String: AgentKit.JSONValue] {
        node["properties"]?.object ?? node.object ?? [:]
    }

    private static func boolVal(_ v: AgentKit.JSONValue?, default fallback: Bool) -> Bool {
        if case .bool(let b)? = v { return b }
        return fallback
    }

    private static func stringList(_ v: AgentKit.JSONValue?) -> [String] {
        v?.array?.compactMap(\.string) ?? []
    }

    private static func isoString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private static func decodeInterest(_ node: AgentKit.JSONValue) -> AlertInterest? {
        let p = props(of: node)
        guard let id = p["interest_id"]?.string, let name = p["name"]?.string else { return nil }
        return AlertInterest(
            interestId: id,
            name: name,
            systems: stringList(p["systems"]),
            tags: stringList(p["tags"]),
            minSeverity: p["min_severity"]?.string.flatMap(AlertSeverity.init(rawValue:)) ?? .warning,
            priority: p["priority"]?.string.flatMap(AlertPriority.init(rawValue:)) ?? .normal,
            instructions: p["instructions"]?.string,
            enabled: boolVal(p["enabled"], default: true)
        )
    }

    private static func decodePreference(_ node: AgentKit.JSONValue) -> NotificationPreference? {
        let p = props(of: node)
        guard let id = p["pref_id"]?.string, let scope = p["scope"]?.string else { return nil }
        let updatedStr = p["pref_updated_at"]?.string ?? p["updated_at"]?.string
        return NotificationPreference(
            prefId: id,
            scope: scope,
            quietHours: QuietHours.fromJSON(p["quiet_hours_json"]?.string),
            allowCriticalOverride: boolVal(p["allow_critical_override"], default: true),
            autoAckLowSeverity: boolVal(p["auto_ack_low_severity"], default: false),
            deliveryStyle: p["delivery_style"]?.string.flatMap(AlertDeliveryStyle.init(rawValue:)) ?? .bannerAndSound,
            digestWindowMin: p["digest_window_min"]?.int,
            updatedAt: updatedStr.flatMap(Date.init(iso8601:)) ?? Date()
        )
    }

    private static func decodeUserStatus(_ node: AgentKit.JSONValue) -> UserStatus? {
        let p = props(of: node)
        guard let state = p["state"]?.string.flatMap(UserAvailability.init(rawValue:)) else { return nil }
        let updatedStr = p["status_updated_at"]?.string ?? p["updated_at"]?.string
        let advertise = stringList(p["advertise_to"])
        return UserStatus(
            statusId: p["status_id"]?.string ?? UserStatus.selfID,
            state: state,
            note: p["note"]?.string,
            until: p["until"]?.string.flatMap(Date.init(iso8601:)),
            advertiseTo: advertise.isEmpty ? [UserStatus.allStadeums] : advertise,
            updatedAt: updatedStr.flatMap(Date.init(iso8601:)) ?? Date()
        )
    }

    private static func decodeCursor(_ node: AgentKit.JSONValue) -> StadeumAlertCursor? {
        let p = props(of: node)
        guard let url = p["stadeum_url"]?.string else { return nil }
        return StadeumAlertCursor(
            stadeumURL: url,
            lastSeq: p["last_seq"]?.int ?? 0,
            lastPulledAt: p["last_pulled_at"]?.string.flatMap(Date.init(iso8601:)),
            pushRegisteredAt: p["push_registered_at"]?.string.flatMap(Date.init(iso8601:)),
            lastError: p["last_error"]?.string
        )
    }

    private static func decodeInboxItem(_ node: AgentKit.JSONValue) -> AlertInboxItem? {
        let p = props(of: node)
        guard let stadeumURL = p["stadeum_url"]?.string,
              let alertId = p["alert_id"]?.string,
              let seq = p["seq"]?.int,
              let system = p["system"]?.string,
              let title = p["title"]?.string,
              let summary = p["summary"]?.string else { return nil }
        return AlertInboxItem(
            stadeumURL: stadeumURL,
            alertId: alertId,
            seq: seq,
            system: system,
            severity: p["severity"]?.string.flatMap(AlertSeverity.init(rawValue:)) ?? .info,
            title: title,
            summary: summary,
            receivedAt: p["received_at"]?.string.flatMap(Date.init(iso8601:)) ?? Date(),
            triageVerdict: p["triage_verdict"]?.string.flatMap(AlertVerdict.init(rawValue:)) ?? .acknowledged,
            triageReason: p["triage_reason"]?.string ?? "",
            surfacedToUser: boolVal(p["surfaced_to_user"], default: false),
            userState: p["user_state"]?.string.flatMap(AlertUserState.init(rawValue:)) ?? .unread,
            responseSentAt: p["response_sent_at"]?.string.flatMap(Date.init(iso8601:))
        )
    }
}
