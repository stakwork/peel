import Foundation
import GRDB
import Synchronization
import Testing
@testable import PeelCore
@testable import PeelTestSupport

@Suite("Graph-native ServerEventStore, live fallback, migration v50, and push/catch-up client")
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

    /// In-memory stub implementing `StrutServerEventClient` (simulating Strut's
    /// graph-backed `StrutMessage` upsert, `GET /inbox?full=1`, and `PATCH /inbox/:id`).
    private final class StubStrutClient: StrutServerEventClient, @unchecked Sendable {
        struct State {
            var nextSeq: Int64 = 1
            var byDedupeKey: [String: String] = [:]
            var messages: [String: [String: JSONValue]] = [:]
            var deliverCalls: [[String: JSONValue]] = []
            var patchCalls: [(id: String, patch: [String: JSONValue])] = []
        }

        let state = Mutex(State())

        func deliver(_ input: [String: JSONValue]) async throws -> JSONValue {
            state.withLock { s in
                s.deliverCalls.append(input)
                let dedupeKey = input["dedupeKey"]?.string
                let existingID = dedupeKey.flatMap { s.byDedupeKey[$0] }
                let id = existingID ?? "sm_\(s.nextSeq)"
                let created = existingID == nil
                let seq = s.nextSeq
                s.nextSeq += 1

                var existingMeta = existingID.flatMap { s.messages[$0]?["meta"]?.objectValue } ?? [:]
                if let incomingMeta = input["meta"]?.objectValue {
                    for (k, v) in incomingMeta {
                        if v == .null {
                            existingMeta.removeValue(forKey: k)
                        } else {
                            existingMeta[k] = v
                        }
                    }
                }

                var record = existingID.flatMap { s.messages[$0] } ?? [:]
                record["id"] = .string(id)
                record["seq"] = .int(seq)
                record["title"] = input["title"] ?? .string("")
                record["kind"] = input["kind"] ?? .string("alert")
                record["severity"] = input["severity"] ?? .string("normal")
                record["status"] = input["status"] ?? .string("open")
                if let summary = input["summary"] { record["summary"] = summary }
                if let origin = input["origin"] { record["origin"] = origin }
                if let originId = input["originId"] { record["originId"] = originId }
                if let dedupeKey {
                    record["dedupeKey"] = .string(dedupeKey)
                    s.byDedupeKey[dedupeKey] = id
                }
                record["meta"] = .object(existingMeta)
                s.messages[id] = record

                return .object([
                    "id": .string(id),
                    "seq": .int(seq),
                    "created": .bool(created),
                    "message": .object(record),
                ])
            }
        }

        func listMessages(origin: String?, status: String?, limit: Int, beforeSeq _: Int64?) async throws -> [JSONValue] {
            state.withLock { s in
                let filtered = s.messages.values.filter { msg in
                    if let origin, msg["origin"]?.string != origin { return false }
                    if let status, msg["status"]?.string != status { return false }
                    return true
                }
                return Array(filtered.prefix(limit)).map { .object($0) }
            }
        }

        func patchMessage(id: String, patch: [String: JSONValue]) async throws -> JSONValue {
            state.withLock { s in
                s.patchCalls.append((id, patch))
                guard var record = s.messages[id] else {
                    return .object(["id": .string(id)])
                }
                for (k, v) in patch {
                    if k == "meta", case .object(let metaPatch) = v {
                        var existingMeta = record["meta"]?.objectValue ?? [:]
                        for (mk, mv) in metaPatch {
                            if mv == .null {
                                existingMeta.removeValue(forKey: mk)
                            } else {
                                existingMeta[mk] = mv
                            }
                        }
                        record["meta"] = .object(existingMeta)
                    } else if v == .null {
                        record.removeValue(forKey: k)
                    } else {
                        record[k] = v
                    }
                }
                s.messages[id] = record
                return .object(record)
            }
        }
    }

    @Test("StrutServerEventStore upserts StrutMessage with remote dedupeKey, preserves metadata on updates, and updates in place on interaction")
    func strutStoreUpsertAndDirectInteraction() async throws {
        let client = StubStrutClient()
        let store = StrutServerEventStore(client: client, actor: "owner")
        let origin = "https://strut.stakwork.stadeum.ai"
        let t1 = Date(timeIntervalSince1970: 1_766_140_800)
        let t2 = Date(timeIntervalSince1970: 1_766_141_400)

        let pending = makeEnvelope(
            seq: 10,
            severity: "high",
            title: "Deploy waiting",
            pointer: ["proposalId": .string("prop_123"), "status": .string("pending")]
        )
        let r1 = try await store.ingest(pending, origin: origin, rawJSON: try rawJSON(pending), receivedAt: t1)
        #expect(r1.created == true)
        #expect(r1.updated == false)
        #expect(r1.event.verdict == .pending)
        #expect(r1.event.seq == 10)
        #expect(r1.event.graphRefID == "sm_1")

        // Verify deliver payload uses remote:<origin>:<id>, originId, and meta.
        let deliver1 = try #require(client.state.withLock { $0.deliverCalls.first })
        #expect(deliver1["dedupeKey"] == .string("remote:\(origin):msg_01"))
        #expect(deliver1["origin"] == .string(origin))
        #expect(deliver1["originId"] == .string("msg_01"))
        #expect(deliver1["meta"]?.field("remoteSeq") == .int(10))
        #expect(deliver1["meta"]?.field("verdict") == .string("pending"))

        // Duplicate delivery of the exact same (origin, id, seq) is idempotent with no extra deliver call.
        let dup = try await store.ingest(pending, origin: origin, rawJSON: try rawJSON(pending), receivedAt: t1)
        #expect(dup.created == false)
        #expect(dup.updated == false)
        #expect(dup.isFresh == false)
        #expect(client.state.withLock { $0.deliverCalls.count } == 1)

        // Update verdict, delivery channel, and user interaction directly on the StrutMessage node.
        try await store.updateVerdict(origin: origin, id: "msg_01", verdict: .alert, reason: "Important deploy", deliveredVia: "banner")
        let interacted = try await store.recordInteraction(origin: origin, id: "msg_01", interaction: .wanted, at: t1)
        #expect(interacted?.graphRefID == "sm_1")
        #expect(interacted?.userFeedback == .wanted)
        #expect(interacted?.interactedAt == t1)
        #expect(interacted?.readAt == t1)

        // Higher seq upserts latest state only (d2 = a), preserving userFeedback, interactedAt, deliveredVia, and graphRefID.
        let approved = makeEnvelope(
            seq: 12,
            severity: "normal",
            title: "Deploy approved",
            pointer: ["proposalId": .string("prop_123"), "status": .string("approved")]
        )
        let r2 = try await store.ingest(approved, origin: origin, rawJSON: try rawJSON(approved), receivedAt: t2)
        #expect(r2.created == false)
        #expect(r2.updated == true)
        #expect(r2.event.title == "Deploy approved")
        #expect(r2.event.seq == 12)
        #expect(r2.event.verdict == .pending)
        #expect(r2.event.userFeedback == .wanted)
        #expect(r2.event.deliveredVia == "banner")
        #expect(r2.event.graphRefID == "sm_1")
        #expect(r2.event.decodedEnvelope()?.sender == "paulitoi-1")

        // A fresh StrutServerEventStore instance hydrates the same state from StrutMessage nodes.
        let reloadedStore = StrutServerEventStore(client: client, actor: "owner")
        let reloaded = try await reloadedStore.event(origin: origin, id: "msg_01")
        #expect(reloaded?.title == "Deploy approved")
        #expect(reloaded?.seq == 12)
        #expect(reloaded?.userFeedback == .wanted)
        #expect(reloaded?.deliveredVia == "banner")
        #expect(reloaded?.graphRefID == "sm_1")
    }

    @Test("30-day silent retention archives silent un-interacted StrutMessage nodes in place (status: archived)")
    func silentRetentionArchivesInPlace() async throws {
        let client = StubStrutClient()
        let store = StrutServerEventStore(client: client, actor: "owner")
        let origin = "https://strut.stakwork.stadeum.ai"
        let now = Date(timeIntervalSince1970: 1_766_140_800)
        let oldDate = now.addingTimeInterval(-35 * 24 * 3600)
        let recentDate = now.addingTimeInterval(-5 * 24 * 3600)

        // 1. Old silent, un-interacted -> archivable
        let e1 = makeEnvelope(id: "old_silent", seq: 1)
        _ = try await store.ingest(e1, origin: origin, rawJSON: try rawJSON(e1), receivedAt: oldDate)
        try await store.updateVerdict(origin: origin, id: "old_silent", verdict: .silent)

        // 2. Old silent, interacted -> MUST NOT be archived
        let e2 = makeEnvelope(id: "old_interacted", seq: 2)
        _ = try await store.ingest(e2, origin: origin, rawJSON: try rawJSON(e2), receivedAt: oldDate)
        try await store.updateVerdict(origin: origin, id: "old_interacted", verdict: .silent)
        _ = try await store.recordInteraction(origin: origin, id: "old_interacted", interaction: .opened, at: oldDate)

        // 3. Recent silent -> MUST NOT be archived
        let e3 = makeEnvelope(id: "recent_silent", seq: 3)
        _ = try await store.ingest(e3, origin: origin, rawJSON: try rawJSON(e3), receivedAt: recentDate)
        try await store.updateVerdict(origin: origin, id: "recent_silent", verdict: .silent)

        let archivable = try await store.archivableSilentEvents(olderThanDays: 30, now: now)
        #expect(archivable.map(\.id) == ["old_silent"])

        let archivedCount = try await store.archiveSilentEvents(olderThanDays: 30, now: now)
        #expect(archivedCount == 1)

        // Active listing excludes archived items, while the StrutMessage node itself is archived in place.
        let active = try await store.events(origin: origin, includeArchived: false, limit: 50)
        #expect(Set(active.map(\.id)) == ["old_interacted", "recent_silent"])

        let allIncludingArchived = try await store.events(origin: origin, includeArchived: true, limit: 50)
        let archivedItem = allIncludingArchived.first { $0.id == "old_silent" }
        #expect(archivedItem?.status == "archived")
    }

    @Test("GRDB migration v50 drops SQLite alert tables and keeps catch-up cursors in device-local preferences")
    func migrationV50DropsTablesAndUsesDeviceCursor() throws {
        let profile = TempProfile()
        let storage = try profile.storage()

        let droppedTables = try storage.pool.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name IN ('server_event', 'server_event_revision', 'server_inbox_cursor')"
            )
        }
        #expect(droppedTables.isEmpty)

        let origin = "https://strut.stakwork.stadeum.ai/"
        #expect(try storage.serverInboxCursor(origin: origin) == nil)
        try storage.setServerInboxCursor("42", for: origin)
        #expect(try storage.serverInboxCursor(origin: "https://strut.stakwork.stadeum.ai") == "42")
        #expect(!Preferences.synced.contains("device.server_inbox_cursor"))
    }

    @Test("LiveServerEventStore fallback reads live from linked Stadeum GET /inbox with zero SQLite storage")
    func liveFallbackReadsFromLinkedServer() async throws {
        let box = makeBox()
        final class LiveStubTransport: ServerInboxTransport, @unchecked Sendable {
            let patched = Mutex<[(id: String, patch: [String: JSONValue])]>([])
            func fetchChanges(box _: BoxLink, cursor _: String?, limit _: Int) async throws -> Data {
                Data(#"{"cursor":"0","messages":[]}"#.utf8)
            }
            func openRoom(box _: BoxLink) async throws -> AsyncThrowingStream<Data, any Error> {
                AsyncThrowingStream { $0.finish() }
            }
            func fetchInbox(box _: BoxLink, limit _: Int) async throws -> Data {
                Data("""
                {
                  "cursor": "9",
                  "messages": [{
                    "id": "remote_9",
                    "origin": "https://strut.stakwork.stadeum.ai",
                    "seq": 9,
                    "kind": "alert",
                    "severity": "urgent",
                    "status": "open",
                    "title": "Build server unreachable",
                    "createdAt": "2026-12-20T10:00:00Z",
                    "updatedAt": "2026-12-20T10:00:00Z"
                  }]
                }
                """.utf8)
            }
            func patchInboxMessage(box _: BoxLink, id: String, patch: [String: JSONValue]) async throws {
                patched.withLock { $0.append((id, patch)) }
            }
        }

        let transport = LiveStubTransport()
        let liveStore = LiveServerEventStore(transport: transport, linksProvider: { [box] })

        let listed = try await liveStore.events(limit: 50)
        #expect(listed.count == 1)
        #expect(listed[0].id == "remote_9")
        #expect(listed[0].title == "Build server unreachable")
        #expect(listed[0].graphRefID == nil)

        let updated = try await liveStore.recordInteraction(
            origin: box.url.absoluteString,
            id: "remote_9",
            interaction: .approved
        )
        #expect(updated?.status == "done")
        #expect(updated?.resolvedAt != nil)
        #expect(transport.patched.withLock { $0.first?.id } == "remote_9")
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

    @Test("Catch-up paginates, writes to ServerEventStore before firing onEvent, persists device cursor, and auto-renews token once on 401")
    func catchUpAndTokenRenewal() async throws {
        let profile = TempProfile()
        let storage = try profile.storage()
        let client = StubStrutClient()
        let eventStore = StrutServerEventStore(client: client, actor: "owner")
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
            store: eventStore,
            cursorStore: storage,
            transport: transport,
            renewLink: { _ in renewedBox },
            onEvent: { result in
                // Verify raw event was ALREADY persisted in ServerEventStore before downstream callback ran.
                let stored = try? await eventStore.event(origin: result.event.origin, id: result.event.id)
                if stored == nil {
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
        let box = makeBox()
        let store = LiveServerEventStore()
        let cursors = InMemoryServerInboxCursorStore()
        let evaluator = CountingEvaluator()
        let notified = Mutex<[String]>([])
        let watcher = ServerInboxWatcher(
            store: store,
            cursorStore: cursors,
            transport: PagedTransport([
                nil: changesPage(cursor: "2", [("old_1", 1, "urgent"), ("old_2", 2, "high")]),
                "2": changesPage(cursor: "3", [("new_3", 3, "urgent")]),
            ]),
            evaluator: evaluator,
            onEvent: { result in notified.withLock { $0.append(result.event.id) } }
        )

        try await watcher.catchUp(box: box)
        #expect(notified.withLock { $0 }.isEmpty)
        #expect(evaluator.calls.withLock { $0 } == 0)
        let old = try await store.event(origin: box.url.absoluteString, id: "old_1")
        #expect(old?.verdict == .silent)
        #expect(old?.verdictReason == ServerInboxWatcher.backlogReason)
        #expect(try cursors.serverInboxCursor(origin: box.url.absoluteString) == "2")

        try await watcher.catchUp(box: box)
        #expect(notified.withLock { $0 } == ["new_3"])
        #expect(evaluator.calls.withLock { $0 } == 1)
    }

    @Test("A live frame is filed under the box it came on, whatever origin it names, so catch-up finds it")
    func liveFrameIsFiledUnderItsBox() async throws {
        let box = makeBox(url: "https://box-a.example")
        let store = LiveServerEventStore()
        let cursors = InMemoryServerInboxCursorStore()
        try cursors.setServerInboxCursor("4", for: box.url.absoluteString)
        let message = """
        {"id":"msg_5","origin":"https://box-b.example","seq":5,"kind":"job",\
        "severity":"urgent","title":"Deploy failed","createdAt":"2026-12-19T10:00:00Z","updatedAt":"2026-12-19T10:00:00Z"}
        """
        let notified = Mutex(0)
        let watcher = ServerInboxWatcher(
            store: store,
            cursorStore: cursors,
            transport: PagedTransport(["4": Data(#"{"cursor":"5","messages":[\#(message)]}"#.utf8)]),
            onEvent: { _ in notified.withLock { $0 += 1 } }
        )

        // Arriving while catch-up still runs, so the cursor stays at 4 and
        // catch-up then returns the same message.
        let frame = Data(#"{"event":"inbox.message","message":\#(message)}"#.utf8)
        let live = try await watcher.handleRoomFrame(frame, box: box, caughtUp: false)
        #expect(live?.event.origin == "https://box-a.example")
        #expect(try await store.event(origin: "https://box-b.example", id: "msg_5") == nil)
        // The same message from catch-up is not new.
        try await watcher.catchUp(box: box)
        #expect(notified.withLock { $0 } == 1)
    }

    @Test("A box whose strut has no inbox yet (404) is tried again in an hour, not every 30 seconds")
    func noInboxWaitsAnHour() async throws {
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
            store: LiveServerEventStore(),
            transport: NoInbox(),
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
