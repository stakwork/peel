import AgentKit
import Foundation
import Testing
@testable import PeelAgent
@testable import PeelCore

/// Unit and integration tests for Peel's LadybugDB alert schemas, `AlertGraphStore`,
/// `AlertSyncCoordinator` pull/triage/respond/status loop, and `peel-alert-triage`
/// workflow definition in `Orchestrator`.
struct AlertGraphAndSyncTests {

    /// In-memory stand-in for Strut's `graph/*` steps over LadybugDB.
    actor MockGraphRunner: GraphStepRunner {
        var schemas: Set<String> = []
        var nodes: [String: (type: String, props: [String: AgentKit.JSONValue])] = [:]
        var edges: [(source: String, edgeType: String, target: String)] = []
        private var nextId = 1

        func run(step path: String, _ arguments: AgentKit.JSONValue, slow: Bool) async throws -> AgentKit.JSONValue {
            switch path {
            case "graph/get-ontology-type":
                let type = arguments["type"]?.string ?? ""
                if schemas.contains(type) {
                    return ["type": .string(type)]
                }
                return .object([:])

            case "graph/create-schema":
                let type = arguments["type"]?.string ?? ""
                schemas.insert(type)
                return ["type": .string(type), "created": .bool(true)]

            case "graph/create-node":
                let type = arguments["node_type"]?.string ?? ""
                let data = arguments["node_data"]?.object ?? [:]
                // Upsert by key attribute when matching existing node of same type
                if let keyAttr = Self.keyAttribute(for: type),
                   let keyVal = data[keyAttr]?.string,
                   let existing = nodes.first(where: { $0.value.type == type && $0.value.props[keyAttr]?.string == keyVal }) {
                    nodes[existing.key] = (type, data)
                    return ["ref_id": .string(existing.key)]
                }
                let ref = "ref_\(nextId)"
                nextId += 1
                nodes[ref] = (type, data)
                return ["ref_id": .string(ref)]

            case "graph/edit-node":
                let ref = arguments["ref_id"]?.string ?? ""
                let patch = arguments["node_data"]?.object ?? [:]
                if var entry = nodes[ref] {
                    for (k, v) in patch { entry.props[k] = v }
                    nodes[ref] = entry
                }
                return ["ref_id": .string(ref)]

            case "graph/delete-node":
                let ref = arguments["ref_id"]?.string ?? ""
                nodes.removeValue(forKey: ref)
                return ["deleted": .bool(true)]

            case "graph/find":
                let type = arguments["node_type"]?.string ?? ""
                let filter = arguments["where"]?.object ?? [:]
                let matched = nodes.compactMap { ref, entry -> AgentKit.JSONValue? in
                    guard entry.type == type else { return nil }
                    for (k, v) in filter {
                        if entry.props[k] != v { return nil }
                    }
                    return ["ref_id": .string(ref), "properties": .object(entry.props)]
                }
                return ["nodes": .array(matched)]

            case "graph/create-triplet":
                let src = arguments["source_ref_id"]?.string ?? ""
                let edge = arguments["edge_type"]?.string ?? ""
                let dst = arguments["target_ref_id"]?.string ?? ""
                edges.append((src, edge, dst))
                return ["ok": .bool(true)]

            default:
                return .object([:])
            }
        }

        private static func keyAttribute(for type: String) -> String? {
            switch type {
            case AlertGraphSchemas.alertInterestType: "interest_id"
            case AlertGraphSchemas.notificationPreferenceType: "pref_id"
            case AlertGraphSchemas.userStatusType: "status_id"
            case AlertGraphSchemas.stadeumAlertCursorType: "stadeum_url"
            case AlertGraphSchemas.alertInboxItemType: "inbox_id"
            default: nil
            }
        }
    }

    actor MockBoxAlertsTransport: BoxAlertsTransport {
        var queuedAlerts: [String: [AlertEnvelope]] = [:]
        var submittedResponses: [(url: String, payload: AlertResponsePayload)] = []
        var advertisedStatuses: [(url: String, state: UserAvailability, note: String?, device: String?)] = []

        func setAlerts(_ alerts: [AlertEnvelope], for url: String) {
            queuedAlerts[url] = alerts
        }

        func pullAlerts(_ link: BoxLink, since: Int, limit: Int, recordDelivery: Bool) async throws -> AlertPullResult {
            let all = queuedAlerts[link.url.absoluteString] ?? []
            let filtered = all.filter { $0.seq > since }.sorted { $0.seq < $1.seq }
            let page = Array(filtered.prefix(limit))
            let cursor = page.last?.seq ?? since
            return AlertPullResult(
                cursor: cursor,
                alerts: page,
                hasMore: filtered.count > page.count,
                actor: link.actor
            )
        }

        func respondToAlert(_ link: BoxLink, payload: AlertResponsePayload) async throws -> String {
            submittedResponses.append((link.url.absoluteString, payload))
            return payload.verdict == .acknowledged ? "acknowledged" : "open"
        }

        func setMemberStatus(
            _ link: BoxLink,
            state: UserAvailability,
            note: String?,
            until: Date?,
            sourceDevice: String?
        ) async throws -> MemberStatusResponse {
            advertisedStatuses.append((link.url.absoluteString, state, note, sourceDevice))
            return MemberStatusResponse(
                actor: link.actor,
                state: state,
                note: note,
                until: nil,
                updatedAt: "2026-12-29T23:00:00Z"
            )
        }
    }

    private static func makeLink(url: String = "https://team.stadeum.ai", actor: String = "ada-123") -> BoxLink {
        let now = Date()
        return BoxLink(
            url: URL(string: url)!,
            actor: actor,
            name: "Ada",
            token: "strut-person.test-token",
            exp: now.addingTimeInterval(86_400),
            linkedAt: now,
            renewedAt: now
        )
    }

    @Test func graphStoreBootstrapsAllFiveSchemasAndLinksEdges() async throws {
        let runner = MockGraphRunner()
        let store = AlertGraphStore(runner: runner)

        try await store.ensureSchemas()
        let schemas = await runner.schemas
        #expect(schemas.count == 5)
        #expect(schemas.contains("AlertInterest"))
        #expect(schemas.contains("NotificationPreference"))
        #expect(schemas.contains("UserStatus"))
        #expect(schemas.contains("StadeumAlertCursor"))
        #expect(schemas.contains("AlertInboxItem"))

        let interest = AlertInterest(
            interestId: "int_gateway",
            name: "Gateway Reliability",
            systems: ["mothership-gateway"],
            tags: ["prod"],
            minSeverity: .warning,
            priority: .high
        )
        _ = try await store.upsertInterest(interest)
        _ = try await store.upsertCursor(StadeumAlertCursor(stadeumURL: "https://team.stadeum.ai", lastSeq: 10))
        _ = try await store.upsertInboxItem(AlertInboxItem(
            stadeumURL: "https://team.stadeum.ai",
            alertId: "alt_1",
            seq: 10,
            system: "mothership-gateway",
            severity: .high,
            title: "5xx spike",
            summary: "Rate > 5%",
            triageVerdict: .acknowledged,
            triageReason: "Matched Gateway Reliability",
            surfacedToUser: true,
            matchedInterestIds: ["int_gateway"]
        ))

        let edges = await runner.edges
        #expect(edges.contains { $0.edgeType == AlertGraphSchemas.fromCursorEdge })
        #expect(edges.contains { $0.edgeType == AlertGraphSchemas.matchedInterestEdge })

        let loadedInterests = try await store.listInterests()
        #expect(loadedInterests.count == 1)
        #expect(loadedInterests[0].name == "Gateway Reliability")
    }

    @Test func coordinatorPullsTriagesRespondsAdvancesCursorAndNotifies() async throws {
        let runner = MockGraphRunner()
        let store = AlertGraphStore(runner: runner)
        let transport = MockBoxAlertsTransport()
        let link = Self.makeLink()
        let urlStr = link.url.absoluteString

        try await store.ensureSchemas()
        _ = try await store.upsertInterest(AlertInterest(
            interestId: "int_gw",
            name: "Gateway",
            systems: ["mothership-gateway"],
            tags: ["prod"],
            minSeverity: .warning,
            priority: .high
        ))
        _ = try await store.upsertUserStatus(UserStatus(state: .available))

        await transport.setAlerts([
            AlertEnvelope(
                alertId: "alt_10",
                seq: 10,
                sourceId: "probes",
                system: "mothership-gateway",
                severity: .high,
                title: "Gateway 5xx spike",
                summary: "7.2% 5xx on prod-us-east",
                tags: ["prod", "gateway"],
                createdAt: "2026-12-29T22:40:00Z"
            ),
            AlertEnvelope(
                alertId: "alt_11",
                seq: 11,
                sourceId: "probes",
                system: "marketing-site",
                severity: .warning,
                title: "Blog slow",
                summary: "TTFB > 2s",
                tags: ["marketing"],
                createdAt: "2026-12-29T22:41:00Z"
            ),
        ], for: urlStr)

        actor NotifyCapture {
            var items: [AlertInboxItem] = []
            func record(_ item: AlertInboxItem) { items.append(item) }
        }
        let capture = NotifyCapture()
        let coordinator = AlertSyncCoordinator(
            store: store,
            transport: transport,
            mode: .local,
            onNotify: { item, _ in await capture.record(item) }
        )

        let summaries = await coordinator.pullAll(links: [link])
        #expect(summaries.count == 1)
        #expect(summaries[0].pulledCount == 2)
        #expect(summaries[0].surfacedCount == 1)
        #expect(summaries[0].newCursor == 11)
        #expect(summaries[0].error == nil)

        // Verify structured responses posted to stadeum/alerts/respond
        let responses = await transport.submittedResponses
        #expect(responses.count == 2)
        #expect(responses[0].payload.alertId == "alt_10")
        #expect(responses[0].payload.verdict == .acknowledged)
        #expect(responses[1].payload.alertId == "alt_11")
        #expect(responses[1].payload.verdict == .notRelevant)

        // Only the matched alert notified the user
        let notified = await capture.items
        #expect(notified.count == 1)
        #expect(notified[0].alertId == "alt_10")

        // Second pull with no new alerts does not re-process seq <= 11
        let second = await coordinator.pullAll(links: [link])
        #expect(second[0].pulledCount == 0)
        #expect(second[0].newCursor == 11)
        #expect(await transport.submittedResponses.count == 2)
    }

    @Test func peelHomeManagedModeSkipsAutomaticLocalPullAndAdvertisesStatus() async throws {
        let runner = MockGraphRunner()
        let store = AlertGraphStore(runner: runner)
        let transport = MockBoxAlertsTransport()
        let linkA = Self.makeLink(url: "https://team-a.stadeum.ai")
        let linkB = Self.makeLink(url: "https://team-b.stadeum.ai")

        let coordinator = AlertSyncCoordinator(
            store: store,
            transport: transport,
            mode: .peelHomeManaged
        )

        // Non-forced pull skips when Peel Home owns background polling
        let skipped = await coordinator.pullAll(links: [linkA], force: false)
        #expect(skipped.isEmpty)

        // Status advertisement only sends to boxes allowed by advertiseTo
        let status = UserStatus(
            state: .focus,
            note: "Deep work",
            advertiseTo: [linkA.url.absoluteString]
        )
        let result = try await coordinator.advertiseStatus(status, links: [linkA, linkB], sourceDevice: "peel-mac")
        #expect(result.succeededURLs == [linkA.url.absoluteString])
        #expect(result.failedByURL.isEmpty)

        let sent = await transport.advertisedStatuses
        #expect(sent.count == 1)
        #expect(sent[0].url == linkA.url.absoluteString)
        #expect(sent[0].state == .focus)
        #expect(sent[0].note == "Deep work")
    }

    @Test func orchestratorDefinesPeelAlertTriageWorkflow() {
        #expect(Orchestrator.alertTriageWorkflow == "peel-alert-triage")
        #expect(Orchestrator.assistantWorkflows.contains(Orchestrator.alertTriageWorkflow))
        #expect(Orchestrator.dmSystemWorkflows.contains(Orchestrator.alertTriageWorkflow))

        let yaml = Orchestrator.alertTriageWorkflowYAML()
        #expect(yaml.contains("name: peel-alert-triage"))
        #expect(yaml.contains("stadeum/alerts/pull"))
        #expect(yaml.contains("stadeum/alerts/respond"))
        #expect(yaml.contains("AlertInterest"))
        #expect(yaml.contains("NotificationPreference"))
        #expect(yaml.contains("UserStatus"))
        #expect(yaml.contains("StadeumAlertCursor"))
        #expect(yaml.contains("AlertInboxItem"))
        #expect(yaml.contains("MATCHED_INTEREST"))
        #expect(yaml.contains("FROM_CURSOR"))
    }
}
