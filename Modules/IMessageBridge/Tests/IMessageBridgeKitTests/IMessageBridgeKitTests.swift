import Foundation
import GRDB
import Testing
@testable import IMessageBridgeKit

private let nowDate = Date(timeIntervalSince1970: 1_800_000_000)
private let nowApple = Int64((1_800_000_000 - 978_307_200) * 1_000_000_000)

private func row(_ id: Int64, text: String? = "hi", chat: String? = "iMessage;-;+1555", style: Int64? = 45,
                 handle: String? = "+1555", name: String? = nil, from me: Bool = false) -> RawMessageRow {
    RawMessageRow(rowID: id, guid: "g\(id)", text: text, date: nowApple, isFromMe: me, handle: handle, chatGUID: chat,
                  chatIdentifier: "+1555", displayName: name, chatStyle: style)
}

@Suite struct ParsingTests {
    @Test func directMessage() {
        guard case .deliver(let m) = MessageClassifier.classify(row(1), now: nowDate) else { return Issue.record("not delivered") }
        #expect(m.text == "hi" && m.sender == "+1555" && !m.isGroup && m.address == "+1555" && m.chatLabel == "+1555")
        #expect(m.sentAt == 1_800_000_000_000)
    }

    @Test func groupUsesChatGuidAndTitle() {
        guard case .deliver(let m) = MessageClassifier.classify(
            row(2, chat: "iMessage;+;chat9", style: 43, handle: "a@b.c", name: "Team"), now: nowDate) else { return Issue.record("not delivered") }
        #expect(m.isGroup && m.address == "iMessage;+;chat9" && m.chatLabel == "Team" && m.sender == "a@b.c")
    }

    @Test func skipsOwnReactionsEventsAndEmpty() {
        #expect(MessageClassifier.classify(row(1, from: true), now: nowDate) == .skip)
        var reaction = row(2); reaction.associatedType = 2000
        #expect(MessageClassifier.classify(reaction, now: nowDate) == .skip)
        var event = row(3); event.itemType = 1
        #expect(MessageClassifier.classify(event, now: nowDate) == .skip)
        #expect(MessageClassifier.classify(row(4, text: "\u{FFFC} "), now: nowDate) == .skip)
    }

    @Test func attachmentOnlyGetsANote() {
        var r = row(5, text: nil); r.hasAttachments = true
        guard case .deliver(let m) = MessageClassifier.classify(r, now: nowDate) else { return Issue.record("not delivered") }
        #expect(m.text == MessageClassifier.attachmentNote)
    }

    @Test func rowWithoutChatWaitsThenIsDropped() {
        #expect(MessageClassifier.classify(row(6, chat: nil), now: nowDate) == .wait)
        #expect(MessageClassifier.classify(row(6, chat: nil), now: nowDate.addingTimeInterval(120)) == .skip)
    }

    @Test func dates() {
        #expect(MessageClassifier.unixMillis(appleDate: 0) == 978_307_200_000)
        #expect(MessageClassifier.unixMillis(appleDate: 1_000_000_000) == 978_307_200_000 + 1_000_000_000_000)
        #expect(MessageClassifier.unixMillis(appleDate: 1_000_000_000_000_000_000) == 978_307_200_000 + 1_000_000_000_000)
    }

    private func archive(_ text: String, lengthBytes: [UInt8]) -> Data {
        Data([0x04, 0x0b] + Array("streamtyped".utf8) + Array("NSAttributedString".utf8) + [0x00, 0x84, 0x01]
             + Array("NSString".utf8) + [0x01, 0x94, 0x84, 0x01, 0x2b] + lengthBytes + Array(text.utf8) + [0x86, 0x84])
    }

    @Test func attributedBody() {
        #expect(TypedStream.text(in: archive("héllo", lengthBytes: [6])) == "héllo")
        let long = String(repeating: "a", count: 300)
        #expect(TypedStream.text(in: archive(long, lengthBytes: [0x81, 0x2c, 0x01])) == long)
        #expect(TypedStream.text(in: archive("x", lengthBytes: [50])) == nil)
        #expect(TypedStream.text(in: Data([1, 2, 3])) == nil)
        var r = row(7, text: nil); r.attributedBody = archive("from body", lengthBytes: [9])
        guard case .deliver(let m) = MessageClassifier.classify(r, now: nowDate) else { return Issue.record("not delivered") }
        #expect(m.text == "from body")
    }
}

@Suite struct StateTests {
    @Test func cursorOnlyMovesForward() {
        var c = ReadCursor()
        c.start(at: 10); c.start(at: 99); #expect(c.lastRowID == 10)
        c.advance(to: 12); c.advance(to: 11); #expect(c.lastRowID == 12)
    }

    @Test func allowList() {
        var a = AllowList()
        #expect(!a.permits("ab") && a.recipient == nil)
        a.pair(" AB12 ")
        #expect(a.permits("ab12") && a.permits("AB12") && !a.permits("cd") && a.recipient == "ab12")
        a.pair("cd"); #expect(!a.permits("ab12"))
        a.unpair(); #expect(a.recipient == nil)
    }

    @Test func threadsResolveInEitherOrder() {
        var t = ThreadBook()
        t.forwarded(tag: "t1", chat: "A"); t.sent(tag: "t1", uuid: "u1")   // send returned first
        t.sent(tag: "t2", uuid: "u2"); t.forwarded(tag: "t2", chat: "A")   // event came first
        t.sent(tag: "t3", uuid: "u3"); t.forwarded(tag: "t3", chat: "B")
        #expect(t.root(for: "A") == "u1" && t.root(for: "B") == "u3")
        #expect(t.chat(thread: "u1", reply: nil) == "A")
        #expect(t.chat(thread: nil, reply: "u2") == "A")
        #expect(t.chat(thread: "zzz", reply: "u3") == "B")
        #expect(t.chat(thread: "zzz", reply: nil) == nil)
    }

    @Test func stateSurvivesAFileRoundTrip() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "bridge-\(UUID().uuidString)/state.json")
        let store = StateStore(url: url)
        #expect(try store.load() == BridgeState())
        var s = BridgeState()
        s.cursor.start(at: 5); s.allow.pair("ab")
        s.threads.update(ChatInfo(address: "+1", isGroup: false, label: "x"), for: "A")
        s.threads.forwarded(tag: "t", chat: "A"); s.threads.sent(tag: "t", uuid: "u")
        try store.save(s)
        #expect(try store.load() == s)
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }
}

@Suite struct ScriptTests {
    @Test func textGoesAsAnArgumentNeverIntoTheScript() {
        let nasty = "\" & do shell script \"x"
        let args = OsascriptMessenger.arguments(for: nasty, to: Destination(address: "+1555", isGroup: false))
        #expect(args.suffix(2) == ["+1555", nasty])
        #expect(!args.dropLast().contains { $0.contains("do shell script") })
        let group = OsascriptMessenger.arguments(for: "t", to: Destination(address: "iMessage;+;chat1", isGroup: true))
        #expect(group.contains { $0.contains("chat id") } && !group.contains { $0.contains("participant") })
    }
}

@Suite struct DatabaseTests {
    @Test func readsTheChatDbShape() throws {
        let path = FileManager.default.temporaryDirectory.appending(path: "chat-\(UUID().uuidString).db").path
        let queue = try DatabaseQueue(path: path)
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT);
                CREATE TABLE chat (ROWID INTEGER PRIMARY KEY, guid TEXT, chat_identifier TEXT, display_name TEXT, style INTEGER);
                CREATE TABLE message (ROWID INTEGER PRIMARY KEY, guid TEXT, text TEXT, attributedBody BLOB, date INTEGER,
                  is_from_me INTEGER, service TEXT, associated_message_type INTEGER DEFAULT 0,
                  cache_has_attachments INTEGER DEFAULT 0, item_type INTEGER DEFAULT 0, handle_id INTEGER);
                CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER);
                INSERT INTO handle VALUES (1, '+1555');
                INSERT INTO chat VALUES (1, 'iMessage;-;+1555', '+1555', NULL, 45);
                INSERT INTO message (ROWID, guid, text, date, is_from_me, service, handle_id) VALUES (1, 'a', 'one', 5, 0, 'iMessage', 1);
                INSERT INTO message (ROWID, guid, text, date, is_from_me, service, handle_id) VALUES (2, 'b', 'two', 6, 1, 'iMessage', 1);
                INSERT INTO chat_message_join VALUES (1, 1), (1, 2);
                """)
        }
        let db = try ChatDatabase(path: path)
        #expect(try db.maxRowID() == 2)
        let rows = try db.messages(after: 1, limit: 10)
        #expect(rows.count == 1 && rows[0].isFromMe && rows[0].text == "two" && rows[0].chatGUID == "iMessage;-;+1555")
        #expect(try db.messages(after: 0, limit: 1).map(\.rowID) == [1])
    }
}

// MARK: The bridge, with both ends faked

private final class Fakes: @unchecked Sendable, ChatSource, SphinxSender, Messenger {
    let lock = NSLock()
    var rows: [RawMessageRow] = []
    var sphinx: [(text: String, to: String, thread: String?, metadata: String?)] = []
    var imessages: [(String, Destination)] = []
    var failSphinx = false
    var tags = 0
    func maxRowID() throws -> Int64 { lock.withLock { rows.map(\.rowID).max() ?? 0 } }
    func messages(after id: Int64, limit: Int) throws -> [RawMessageRow] {
        lock.withLock { Array(rows.filter { $0.rowID > id }.sorted { $0.rowID < $1.rowID }.prefix(limit)) }
    }
    func send(_ text: String, to pubkey: String, inThread: String?, metadata: String?) async throws -> String? {
        try lock.withLock {
            if failSphinx { throw ScriptFailed(description: "offline") }
            tags += 1
            sphinx.append((text, pubkey, inThread, metadata))
            return "tag\(tags)"
        }
    }
    func send(_ text: String, to destination: Destination) async throws { lock.withLock { imessages.append((text, destination)) } }
}

@Suite struct BridgeTests {
    private func make(_ f: Fakes, group: Bool = false, saved: Box = Box()) -> Bridge {
        var state = BridgeState(); state.allow.pair("peel")
        var options = Bridge.Options(); options.allowGroupReplies = group
        return Bridge(state: state, source: f, sphinx: f, messenger: f, options: options, persist: { saved.state = $0 })
    }
    final class Box: @unchecked Sendable { var state = BridgeState() }

    @Test func firstRunForwardsNothingOld_thenForwardsNew_inOneThread() async throws {
        let f = Fakes(); f.rows = [row(1)]
        let saved = Box(); let bridge = make(f, saved: saved)
        try await bridge.pollOnce(now: nowDate)
        #expect(f.sphinx.isEmpty && saved.state.cursor.lastRowID == 1)
        f.rows += [row(2, text: "a"), row(3, text: "b")]
        try await bridge.pollOnce(now: nowDate)
        #expect(f.sphinx.map(\.text) == ["[iMessage · +1555]\na", "b"])
        #expect(f.sphinx[0].to == "peel" && f.sphinx[0].metadata?.contains("\"kind\":\"imessage\"") == true)
        #expect(saved.state.cursor.lastRowID == 3)
        try await bridge.pollOnce(now: nowDate)
        #expect(f.sphinx.count == 2)
    }

    @Test func failedSendIsRetriedNotSkipped() async throws {
        let f = Fakes(); let bridge = make(f)
        try await bridge.pollOnce(now: nowDate)
        f.rows = [row(1, text: "a")]; f.failSphinx = true
        await #expect(throws: ScriptFailed.self) { try await bridge.pollOnce(now: nowDate) }
        f.failSphinx = false
        try await bridge.pollOnce(now: nowDate)
        #expect(f.sphinx.map(\.text) == ["[iMessage · +1555]\na"])
    }

    @Test func replyInThreadGoesBackAsIMessage_othersAreIgnored() async throws {
        let f = Fakes(); let bridge = make(f)
        try await bridge.pollOnce(now: nowDate)
        f.rows = [row(1, text: "a")]
        try await bridge.pollOnce(now: nowDate)
        await bridge.handle(SphinxInbound(chat: "peel", fromMe: true, tag: "tag1", uuid: "root"))
        await bridge.handle(SphinxInbound(chat: "peel", fromMe: false, uuid: "r1", threadUUID: "root", content: "yo"))
        #expect(f.imessages.count == 1 && f.imessages[0].0 == "yo" && f.imessages[0].1 == Destination(address: "+1555", isGroup: false))
        await bridge.handle(SphinxInbound(chat: "stranger", fromMe: false, uuid: "r2", threadUUID: "root", content: "no"))
        await bridge.handle(SphinxInbound(chat: "peel", fromMe: false, uuid: "r1", threadUUID: "root", content: "yo"))
        #expect(f.imessages.count == 1)
        let before = f.sphinx.count
        await bridge.handle(SphinxInbound(chat: "peel", fromMe: false, uuid: "r3", content: "loose"))
        #expect(f.imessages.count == 1 && f.sphinx.count == before + 1)
    }

    @Test func groupRepliesAreOffUnlessAsked() async throws {
        for allowed in [false, true] {
            let f = Fakes(); let bridge = make(f, group: allowed)
            try await bridge.pollOnce(now: nowDate)
            f.rows = [row(1, chat: "iMessage;+;c1", style: 43, name: "Team")]
            try await bridge.pollOnce(now: nowDate)
            #expect(f.sphinx[0].text == "[iMessage · Team]\n+1555: hi")
            await bridge.handle(SphinxInbound(chat: "peel", fromMe: true, tag: "tag1", uuid: "root"))
            await bridge.handle(SphinxInbound(chat: "peel", fromMe: false, uuid: "r", threadUUID: "root", content: "x"))
            #expect(f.imessages.count == (allowed ? 1 : 0))
        }
    }
}
