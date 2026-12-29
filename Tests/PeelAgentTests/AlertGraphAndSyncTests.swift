import AgentKit
import Foundation
import PeelPush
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
        var registeredPushDevices: [(url: String, token: String, platform: String, topic: String, unregister: Bool)] = []
        var pullCallCount = 0
        var failPushRegistrationForURLs: Set<String> = []
        var pullDelay: Duration?

        func setAlerts(_ alerts: [AlertEnvelope], for url: String) {
            queuedAlerts[url] = alerts
        }

        func setFailPushRegistration(_ urls: Set<String>) {
            failPushRegistrationForURLs = urls
        }

        func setPullDelay(_ delay: Duration?) {
            pullDelay = delay
        }

        func pullAlerts(_ link: BoxLink, since: Int, limit: Int, recordDelivery: Bool) async throws -> AlertPullResult {
            pullCallCount += 1
            if let pullDelay {
                try? await Task.sleep(for: pullDelay)
            }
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

        func registerPushDevice(
            _ link: BoxLink,
            token: String,
            platform: String,
            topic: String,
            unregister: Bool
        ) async throws -> PushWakeRegistrationResponse {
            if failPushRegistrationForURLs.contains(link.url.absoluteString) {
                throw BoxAlertsError.unsupported(boxTitle: link.title)
            }
            registeredPushDevices.append((link.url.absoluteString, token, platform, topic, unregister))
            return PushWakeRegistrationResponse(
                actor: link.actor,
                token: token,
                platform: platform,
                topic: topic,
                registeredAt: "2026-12-29T23:30:00Z",
                unregistered: unregister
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

    @Test func pushRegistrationWakeTriggeredPullDeduplicationAndFallback() async throws {
        let runner = MockGraphRunner()
        let store = AlertGraphStore(runner: runner)
        let transport = MockBoxAlertsTransport()
        let linkA = Self.makeLink(url: "https://team-a.stadeum.ai")
        let linkB = Self.makeLink(url: "https://team-b.stadeum.ai")

        try await store.ensureSchemas()
        _ = try await store.upsertInterest(AlertInterest(
            interestId: "int_gw",
            name: "Gateway",
            systems: ["mothership-gateway"],
            tags: ["prod"],
            minSeverity: .warning,
            priority: .high
        ))

        let coordinator = AlertSyncCoordinator(store: store, transport: transport, mode: .local)
        let registration = PushRegistration(
            token: String(repeating: "ab", count: 32),
            appID: "com.sphinx.peel",
            environment: .production
        )

        // Box B does not support push registration -> Box A succeeds, Box B fails cleanly without throwing
        await transport.setFailPushRegistration([linkB.url.absoluteString])
        let regSummary = await coordinator.registerPushDevice(registration, platform: "ios", links: [linkA, linkB])
        #expect(regSummary.succeededURLs == [linkA.url.absoluteString])
        #expect(regSummary.failedByURL[linkB.url.absoluteString] != nil)

        let cursorA = try await store.getCursor(stadeumURL: linkA.url.absoluteString)
        #expect(cursorA?.pushRegisteredAt != nil)

        // Queue alert seq=42 on Box A and send minimal push wake (with trailing slash & uppercase host)
        await transport.setAlerts([
            AlertEnvelope(
                alertId: "alt_wake_42",
                seq: 42,
                sourceId: "devops",
                system: "mothership-gateway",
                severity: .high,
                title: "Gateway 5xx spike",
                summary: "5xx rate 6.5%",
                tags: ["prod"],
                createdAt: "2026-12-29T23:31:00Z"
            ),
        ], for: linkA.url.absoluteString)

        let wake = AlertPushWake(stadeumURL: "https://Team-A.Stadeum.AI/", seq: 42, severity: "high")
        let wakeSummary = await coordinator.handlePushWake(wake, links: [linkA, linkB])
        #expect(wakeSummary?.pulledCount == 1)
        #expect(wakeSummary?.surfacedCount == 1)
        #expect(wakeSummary?.newCursor == 42)
        #expect(await transport.pullCallCount == 1)

        // Duplicate wake for seq <= 42 is deduplicated with zero extra network pulls
        let dupWake = await coordinator.handlePushWake(wake, links: [linkA, linkB])
        #expect(dupWake?.pulledCount == 0)
        #expect(dupWake?.newCursor == 42)
        #expect(await transport.pullCallCount == 1)

        // Unrelated box wake returns nil
        let unknownWake = AlertPushWake(stadeumURL: "https://unknown.stadeum.ai", seq: 1, severity: "high")
        #expect(await coordinator.handlePushWake(unknownWake, links: [linkA, linkB]) == nil)

        // Fallback to pull on Box B (where push registration failed) still delivers alerts cleanly
        await transport.setAlerts([
            AlertEnvelope(
                alertId: "alt_fallback_1",
                seq: 1,
                sourceId: "devops",
                system: "mothership-gateway",
                severity: .warning,
                title: "Fallback pull alert",
                summary: "Delivered via scheduled pull",
                tags: ["prod"],
                createdAt: "2026-12-29T23:32:00Z"
            ),
        ], for: linkB.url.absoluteString)
        let pullSummaries = await coordinator.pullAll(links: [linkB])
        #expect(pullSummaries.count == 1)
        #expect(pullSummaries[0].pulledCount == 1)
        #expect(pullSummaries[0].newCursor == 1)

        // Unregister clears pushRegisteredAt on cursor
        let unregSummary = await coordinator.registerPushDevice(
            registration,
            platform: "ios",
            links: [linkA],
            unregister: true
        )
        #expect(unregSummary.succeededURLs == [linkA.url.absoluteString])
        let cursorAfterUnreg = try await store.getCursor(stadeumURL: linkA.url.absoluteString)
        #expect(cursorAfterUnreg?.pushRegisteredAt == nil)
    }

    @Test func concurrentPullAndPushWakeCoalesceWithoutDuplicateResponses() async throws {
        let runner = MockGraphRunner()
        let store = AlertGraphStore(runner: runner)
        let transport = MockBoxAlertsTransport()
        let link = Self.makeLink(url: "https://team.stadeum.ai")

        try await store.ensureSchemas()
        _ = try await store.upsertInterest(AlertInterest(
            interestId: "int_all",
            name: "All Prod",
            systems: [],
            tags: ["prod"],
            minSeverity: .info,
            priority: .normal
        ))

        await transport.setPullDelay(.milliseconds(50))
        await transport.setAlerts([
            AlertEnvelope(
                alertId: "alt_race_5",
                seq: 5,
                sourceId: "probes",
                system: "api",
                severity: .high,
                title: "Race test alert",
                summary: "Should only be triaged once",
                tags: ["prod"],
                createdAt: "2026-12-29T23:35:00Z"
            ),
        ], for: link.url.absoluteString)

        let coordinator = AlertSyncCoordinator(store: store, transport: transport, mode: .local)
        let wake = AlertPushWake(stadeumURL: link.url.absoluteString, seq: 5, severity: "high")

        async let scheduledPull = coordinator.pullAll(links: [link])
        async let pushWake = coordinator.handlePushWake(wake, links: [link])
        _ = await (scheduledPull, pushWake)

        // Only one network pull and one AlertResponse despite concurrent scheduled pull + push wake
        #expect(await transport.pullCallCount == 1)
        #expect(await transport.submittedResponses.count == 1)
    }
}
