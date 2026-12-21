import Foundation
import Synchronization
import Testing
@testable import PeelCore
@testable import PeelTestSupport

@Suite("ServerEvent storage, push/catch-up client, and graph promotion")
struct ServerEventTests {
    private func makeBox(
        url: String = "https://strut.stakwork.stadeum.ai",
        token: String = "strut-person.tok1"
    ) -> BoxLink {
        let now = Date(timeIntervalSince1970: 1_766_140_800)
        return BoxLink(
            url: URL(string: url)!,
            actor: "alice",
            name: "Alice",
            token: token,
            exp: now.addingTimeInterval(7 * 24 * 3600),
            linkedAt: now,
            renewedAt: now
        )
    }

    private func makeEnvelope(
        id: String = "msg_01",
        dedupeKey: String? = "proposal:prop_123",
        origin: String? = "https://strut.stakwork.stadeum.ai",
        seq: Int64 = 1,
        kind: String = "proposal",
        severity: String = "high",
        title: String = "Prod deploy waiting for approval",
        summary: String? = "stakwork/strut#1430 passed checks.",
        pointer: [String: JSONValue]? = ["proposalId": .string("prop_123"), "status": .string("pending")],
        sender: String? = "paulitoi-1",
        createdAt: String = "2026-12-19T10:15:00Z",
        updatedAt: String = "2026-12-19T10:15:00Z"
    ) -> InboxEnvelope {
        InboxEnvelope(
            id: id,
            dedupeKey: dedupeKey,
            origin: origin,
            seq: seq,
            kind: kind,
            severity: severity,
            title: title,
            summary: summary,
            pointer: pointer,
            sender: sender,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
    }

    private func rawJSON(_ envelope: InboxEnvelope) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(envelope), as: UTF8.self)
    }

    @Test("Append-only SQLite log keeps latest snapshot and immutable revision history on dedupeKey updates")
    func appendOnlyAndRevisions() throws {
        let profile = TempProfile()
        let storage = try profile.storage()
        let origin = "https://strut.stakwork.stadeum.ai"
        let t1 = Date(timeIntervalSince1970: 1_766_140_800)
        let t2 = Date(timeIntervalSince1970: 1_766_141_400)

        let pending = makeEnvelope(seq: 10, severity: "high", title: "Deploy waiting", pointer: ["proposalId": .string("prop_123"), "status": .string("pending")])
        let r1 = try storage.ingestServerEvent(pending, origin: origin, rawJSON: try rawJSON(pending), receivedAt: t1)
        #expect(r1.created == true)
        #expect(r1.updated == false)
        #expect(r1.revisionInserted == true)
        #expect(r1.event.verdict == .pending)
        #expect(r1.event.seq == 10)

        // Duplicate delivery of the exact same (origin, id, seq) is idempotent.
        let dup = try storage.ingestServerEvent(pending, origin: origin, rawJSON: try rawJSON(pending), receivedAt: t1)
        #expect(dup.created == false)
        #expect(dup.updated == false)
        #expect(dup.revisionInserted == false)
        #expect(dup.isFresh == false)

        // Record a user interaction and graph_ref_id before the server updates the proposal.
        _ = try storage.recordServerEventInteraction(origin: origin, id: "msg_01", interaction: .wanted, at: t1)
        try storage.setServerEventGraphRef(origin: origin, id: "msg_01", graphRefID: "node_alert_1")
        try storage.updateServerEventVerdict(origin: origin, id: "msg_01", verdict: .alert, reason: "Important deploy", deliveredVia: "banner")

        // An update with the same dedupeKey arrives with higher seq: snapshot advances while preserving user interaction & graph_ref_id.
        let approved = makeEnvelope(seq: 12, severity: "normal", title: "Deploy approved", pointer: ["proposalId": .string("prop_123"), "status": .string("approved")])
        let r2 = try storage.ingestServerEvent(approved, origin: origin, rawJSON: try rawJSON(approved), receivedAt: t2)
        #expect(r2.created == false)
        #expect(r2.updated == true)
        #expect(r2.revisionInserted == true)
        #expect(r2.event.title == "Deploy approved")
        #expect(r2.event.seq == 12)
        #expect(r2.event.verdict == .pending)
        #expect(r2.event.userFeedback == .wanted)
        #expect(r2.event.graphRefID == "node_alert_1")
        #expect(r2.event.deliveredVia == "banner")
        #expect(r2.event.decodedEnvelope()?.sender == "paulitoi-1")

        // Both raw payloads are preserved immutably in server_event_revision.
        let revisions = try storage.serverEventRevisions(origin: origin, eventID: "msg_01")
        #expect(revisions.count == 2)
        #expect(revisions.map(\.seq) == [10, 12])
        #expect(revisions[0].rawJSON.contains("Deploy waiting"))
        #expect(revisions[1].rawJSON.contains("Deploy approved"))
    }

    @Test("Room frame parser extracts inbox.message with sender and pointer.status and ignores other room events")
    func roomFrameParsing() throws {
        let inboxFrame = Data("""
        {
          "event": "inbox.message",
          "message": {
            "id": "msg_42",
            "dedupeKey": "proposal:p_9",
            "origin": "https://strut.stakwork.stadeum.ai",
            "seq": 42,
            "kind": "proposal",
            "severity": "high",
            "title": "Approve release",
            "sender": "tom-1",
            "pointer": { "proposalId": "p_9", "status": "pending" },
            "createdAt": "2026-12-19T10:15:00Z",
            "updatedAt": "2026-12-19T10:15:00Z"
          }
        }
        """.utf8)
        let parsed = try #require(try ServerInboxParser.parseRoomFrame(inboxFrame))
        #expect(parsed.envelope.id == "msg_42")
        #expect(parsed.envelope.sender == "tom-1")
        #expect(parsed.envelope.pointer?["status"] == .string("pending"))
        #expect(parsed.rawJSON.contains("Approve release"))

        let runEndFrame = Data(#"{"event":"run.end","runId":"r1","status":"success"}"#.utf8)
        #expect(try ServerInboxParser.parseRoomFrame(runEndFrame) == nil)
    }

    @Test("Catch-up paginates, commits to SQLite before firing onEvent, and auto-renews token once on 401")
    func catchUpAndTokenRenewal() async throws {
        let profile = TempProfile()
        let storage = try profile.storage()
        let box = makeBox(token: "expired-token")
        let renewedBox = makeBox(token: "fresh-token")

        final class StubTransport: ServerInboxTransport, @unchecked Sendable {
            let calls = Mutex<[(token: String, cursor: String?)]>([])
            let pages: [String?: Data]
            init(pages: [String?: Data]) { self.pages = pages }
            func fetchChanges(box: BoxLink, cursor: String?, limit: Int) async throws -> Data {
                calls.withLock { $0.append((box.token, cursor)) }
                if box.token == "expired-token" { throw ServerInboxError.unauthorized }
                return pages[cursor]!
            }
            func openRoom(box: BoxLink) async throws -> AsyncThrowingStream<Data, any Error> {
                AsyncThrowingStream { $0.finish() }
            }
        }

        let page1 = Data("""
        {
          "cursor": "1",
          "more": true,
          "messages": [{
            "id": "msg_1",
            "origin": "https://strut.stakwork.stadeum.ai",
            "seq": 1,
            "kind": "alert",
            "severity": "normal",
            "title": "First",
            "createdAt": "2026-12-19T10:00:00Z",
            "updatedAt": "2026-12-19T10:00:00Z"
          }]
        }
        """.utf8)
        let page2 = Data("""
        {
          "cursor": "2",
          "messages": [{
            "id": "msg_2",
            "origin": "https://strut.stakwork.stadeum.ai",
            "seq": 2,
            "kind": "job",
            "severity": "urgent",
            "title": "Second",
            "createdAt": "2026-12-19T10:01:00Z",
            "updatedAt": "2026-12-19T10:01:00Z"
          }]
        }
        """.utf8)

        // A box this device has read before: its cursor is saved.
        try storage.setServerInboxCursor("0", for: box.url.absoluteString)
        let transport = StubTransport(pages: ["0": page1, "1": page2])
        let seenInCallback = Mutex<[String]>([])
        let alreadyPersistedInCallback = Mutex<Bool>(true)

        let watcher = ServerInboxWatcher(
            storage: storage,
            transport: transport,
            renewLink: { _ in renewedBox },
            onEvent: { result in
                // Verify raw event was ALREADY committed to SQLite before downstream callback ran.
                let row = try? storage.serverEvent(origin: result.event.origin, id: result.event.id)
                if row == nil {
                    alreadyPersistedInCallback.withLock { $0 = false }
                }
                seenInCallback.withLock { $0.append(result.event.id) }
            }
        )

        let results = try await watcher.catchUp(box: box)
        #expect(results.map(\.event.id) == ["msg_1", "msg_2"])
        #expect(seenInCallback.withLock { $0 } == ["msg_1", "msg_2"])
        #expect(alreadyPersistedInCallback.withLock { $0 } == true)
        #expect(try storage.serverInboxCursor(origin: box.url.absoluteString) == "2")

        let recordedCalls = transport.calls.withLock { $0 }
        #expect(recordedCalls.count == 3)
        #expect(recordedCalls[0].token == "expired-token")
        #expect(recordedCalls[1].token == "fresh-token")
        #expect(recordedCalls[2].cursor == "1")
    }

    @Test("Interaction hook promotes alert to graph DB and saves graph_ref_id without duplicating")
    func interactionPromotesToGraph() async throws {
        let profile = TempProfile()
        let storage = try profile.storage()
        let origin = "https://strut.stakwork.stadeum.ai"
        let env = makeEnvelope(id: "msg_promote", seq: 7)
        _ = try storage.ingestServerEvent(env, origin: origin, rawJSON: try rawJSON(env))

        final class RecordingPromoter: ServerEventGraphPromoter, @unchecked Sendable {
            let calls = Mutex<[(eventID: String, existingRef: String?, interaction: ServerEventInteraction)]>([])
            func promote(event: ServerEvent, interaction: ServerEventInteraction, at: Date) async throws -> String {
                calls.withLock { $0.append((event.id, event.graphRefID, interaction)) }
                return event.graphRefID ?? "graph_ref_42"
            }
        }

        let promoter = RecordingPromoter()
        let watcher = ServerInboxWatcher(storage: storage, promoter: promoter)

        // First interaction promotes and stores graph_ref_id.
        let first = try await watcher.recordInteraction(origin: origin, id: "msg_promote", interaction: .opened)
        #expect(first?.graphRefID == "graph_ref_42")
        #expect(first?.interactedAt != nil)

        // Second interaction sees graph_ref_id already saved on server_event so it updates instead of duplicating.
        let second = try await watcher.recordInteraction(origin: origin, id: "msg_promote", interaction: .wanted)
        #expect(second?.graphRefID == "graph_ref_42")
        #expect(second?.userFeedback == .wanted)

        let recorded = promoter.calls.withLock { $0 }
        #expect(recorded.count == 2)
        #expect(recorded[0].existingRef == nil)
        #expect(recorded[1].existingRef == "graph_ref_42")
        #expect(recorded[1].interaction == .wanted)
    }

    @Test("30-day silent retention archives only old un-interacted silent events")
    func silentRetention30Days() throws {
        let profile = TempProfile()
        let storage = try profile.storage()
        let origin = "https://strut.stakwork.stadeum.ai"
        let now = Date(timeIntervalSince1970: 1_766_140_800)
        let oldDate = now.addingTimeInterval(-35 * 24 * 3600)
        let recentDate = now.addingTimeInterval(-5 * 24 * 3600)

        // 1. Old silent, un-interacted -> archivable
        let e1 = makeEnvelope(id: "old_silent", seq: 1)
        _ = try storage.ingestServerEvent(e1, origin: origin, rawJSON: try rawJSON(e1), receivedAt: oldDate)
        try storage.updateServerEventVerdict(origin: origin, id: "old_silent", verdict: .silent)

        // 2. Old silent, interacted -> MUST NOT be archived
        let e2 = makeEnvelope(id: "old_interacted", seq: 2)
        _ = try storage.ingestServerEvent(e2, origin: origin, rawJSON: try rawJSON(e2), receivedAt: oldDate)
        try storage.updateServerEventVerdict(origin: origin, id: "old_interacted", verdict: .silent)
        _ = try storage.recordServerEventInteraction(origin: origin, id: "old_interacted", interaction: .opened, at: oldDate)

        // 3. Recent silent -> MUST NOT be archived
        let e3 = makeEnvelope(id: "recent_silent", seq: 3)
        _ = try storage.ingestServerEvent(e3, origin: origin, rawJSON: try rawJSON(e3), receivedAt: recentDate)
        try storage.updateServerEventVerdict(origin: origin, id: "recent_silent", verdict: .silent)

        let archivable = try storage.archivableSilentServerEvents(olderThanDays: 30, now: now)
        #expect(archivable.map(\.id) == ["old_silent"])

        let archivedCount = try storage.archiveSilentServerEvents(olderThanDays: 30, now: now)
        #expect(archivedCount == 1)
        #expect(try storage.serverEvent(origin: origin, id: "old_silent") == nil)
        #expect(try storage.serverEventRevisions(origin: origin, eventID: "old_silent").isEmpty)
        #expect(try storage.serverEvent(origin: origin, id: "old_interacted") != nil)
        #expect(try storage.serverEvent(origin: origin, id: "recent_silent") != nil)
    }

    /// One page of `/inbox/changes` holding `messages`, each `(id, seq, severity)`.
    private func changesPage(cursor: String, _ messages: [(id: String, seq: Int64, severity: String)]) -> Data {
        let items = messages.map { m in
            """
            {"id":"\(m.id)","origin":"https://strut.stakwork.stadeum.ai","seq":\(m.seq),"kind":"job",\
            "severity":"\(m.severity)","title":"T \(m.id)","createdAt":"2026-12-19T10:00:00Z","updatedAt":"2026-12-19T10:00:00Z"}
            """
        }
        return Data(#"{"cursor":"\#(cursor)","messages":[\#(items.joined(separator: ","))]}"#.utf8)
    }

    private final class PagedTransport: ServerInboxTransport, @unchecked Sendable {
        let pages: [String?: Data]
        init(_ pages: [String?: Data]) { self.pages = pages }
        func fetchChanges(box: BoxLink, cursor: String?, limit: Int) async throws -> Data {
            guard let page = pages[cursor] else { throw ServerInboxError.httpStatus(500, nil) }
            return page
        }
        func openRoom(box: BoxLink) async throws -> AsyncThrowingStream<Data, any Error> {
            AsyncThrowingStream { $0.finish() }
        }
    }

    private final class CountingEvaluator: ServerAlertEvaluator, @unchecked Sendable {
        let calls = Mutex(0)
        func evaluate(event: ServerEvent, serverTitle: String?) async -> ServerAlertEvaluation {
            calls.withLock { $0 += 1 }
            return ServerAlertEvaluation(verdict: .urgent, reason: "test", usedModel: false)
        }
    }

    @Test("The first read of a box keeps its backlog silent; what comes after is evaluated and notified")
    func firstReadIsBacklog() async throws {
        let profile = TempProfile()
        let storage = try profile.storage()
        let box = makeBox()
        let transport = PagedTransport([
            nil: changesPage(cursor: "2", [("old_1", 1, "urgent"), ("old_2", 2, "high")]),
            "2": changesPage(cursor: "3", [("new_3", 3, "urgent")]),
        ])
        let evaluator = CountingEvaluator()
        let notified = Mutex<[String]>([])
        let watcher = ServerInboxWatcher(
            storage: storage, transport: transport, evaluator: evaluator,
            onEvent: { result in notified.withLock { $0.append(result.event.id) } }
        )

        try await watcher.catchUp(box: box)
        #expect(notified.withLock { $0 }.isEmpty)
        #expect(evaluator.calls.withLock { $0 } == 0)
        let old = try storage.serverEvent(origin: box.url.absoluteString, id: "old_1")
        #expect(old?.verdict == .silent)
        #expect(old?.verdictReason == Storage.backlogReason)
        #expect(try storage.serverInboxCursor(origin: box.url.absoluteString) == "2")

        try await watcher.catchUp(box: box)
        #expect(notified.withLock { $0 } == ["new_3"])
        #expect(evaluator.calls.withLock { $0 } == 1)
        #expect(try storage.serverEvent(origin: box.url.absoluteString, id: "new_3")?.verdict == .urgent)
    }

    @Test("A live frame is filed under the box it came on, whatever origin it names, so catch-up finds it")
    func liveFrameIsFiledUnderItsBox() async throws {
        let profile = TempProfile()
        let storage = try profile.storage()
        let box = makeBox(url: "https://box-a.example")
        try storage.setServerInboxCursor("4", for: box.url.absoluteString)
        let frame = Data("""
        {"event":"inbox.message","message":{"id":"msg_5","origin":"https://box-b.example","seq":5,"kind":"job",\
        "severity":"urgent","title":"Deploy failed","createdAt":"2026-12-19T10:00:00Z","updatedAt":"2026-12-19T10:00:00Z"}}
        """.utf8)
        let page = Data("""
        {"cursor":"5","messages":[{"id":"msg_5","origin":"https://box-b.example","seq":5,"kind":"job",\
        "severity":"urgent","title":"Deploy failed","createdAt":"2026-12-19T10:00:00Z","updatedAt":"2026-12-19T10:00:00Z"}]}
        """.utf8)
        let notified = Mutex(0)
        let watcher = ServerInboxWatcher(
            storage: storage, transport: PagedTransport(["4": page]),
            onEvent: { _ in notified.withLock { $0 += 1 } }
        )

        // Arriving while catch-up still runs, so the cursor stays at 4 and
        // catch-up then returns the same message.
        let live = try await watcher.handleRoomFrame(frame, box: box, caughtUp: false)
        #expect(live?.event.origin == "https://box-a.example")
        #expect(try storage.serverEvent(origin: "https://box-b.example", id: "msg_5") == nil)
        // The same message from catch-up is not new.
        try await watcher.catchUp(box: box)
        #expect(notified.withLock { $0 } == 1)
        #expect(try storage.serverEvents().count == 1)
    }

    @Test("A box whose strut has no inbox yet (404) is tried again in an hour, not every 30 seconds")
    func noInboxWaitsAnHour() async throws {
        let profile = TempProfile()
        let storage = try profile.storage()
        let box = makeBox()
        final class NoInbox: ServerInboxTransport, @unchecked Sendable {
            func fetchChanges(box: BoxLink, cursor: String?, limit: Int) async throws -> Data {
                throw ServerInboxError.httpStatus(404, "not found")
            }
            func openRoom(box: BoxLink) async throws -> AsyncThrowingStream<Data, any Error> {
                AsyncThrowingStream { $0.finish() }
            }
        }
        let waits = Mutex<[TimeInterval]>([])
        let watcher = ServerInboxWatcher(
            storage: storage, transport: NoInbox(),
            sleep: { seconds in
                waits.withLock { $0.append(seconds) }
                try await Task.sleep(for: .seconds(3600))
            }
        )

        await watcher.sync(links: [box])
        for _ in 0..<200 where waits.withLock({ $0.isEmpty }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        await watcher.stopAll()
        #expect(waits.withLock { $0 } == [ServerInboxWatcher.noInboxRetry])
    }
}
