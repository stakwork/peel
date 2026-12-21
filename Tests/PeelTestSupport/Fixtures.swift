import Foundation
import GRDB
@testable import PeelCore
import Sphinxrs

// Fixtures shared by the PeelCore and PeelAgent tests; each test target
// imports this module @testable. The PeelCore tests keep their own in
// Tests/PeelCoreTests/TestSupport.swift.

/// A fresh profile directory per test, removed afterwards.
final class TempProfile {
    let url: URL

    init() {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("PeelTests-\(UUID().uuidString)", isDirectory: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }

    func storage(readOnly: Bool = false) throws -> Storage {
        try Storage(directory: url, readOnly: readOnly)
    }

    /// The database file, opened directly, bypassing Storage.
    func queue() throws -> DatabaseQueue {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return try DatabaseQueue(path: url.appendingPathComponent("peel.sqlite").path)
    }
}

/// Reads rows straight from the database file, bypassing Storage.
func rows(_ profile: TempProfile, _ sql: String) throws -> [Row] {
    try profile.queue().read { try Row.fetchAll($0, sql: sql) }
}

/// A uuid as the core issues them: 64 hex characters.
func uuid(_ n: Int) -> String { String(format: "%064x", n) }

/// A LiveKit-shaped token with `claims` and a signature no one checks: Peel
/// reads a token's claims and never its signature.
func unsignedJWT(_ claims: [String: Any]) -> String {
    let body = MediaToken.base64URLEncode(try! JSONSerialization.data(withJSONObject: claims)).replacingOccurrences(of: "=", with: "")
    return "eyJhbGciOiJIUzI1NiJ9.\(body).c2lnbmF0dXJl"
}

/// The room a Talk home's answer names (`talkAnswer`).
let talkRoom = "sphinx.call.voice.0123456789abcdef0123456789abcdef"

/// What a Talk home answers to `POST /voice/calls` (strut's
/// plans/private-voice.md §4.1): a ticket for `talkRoom`, its token for
/// `tokenRoom`.
func talkAnswer(url: String = "ws://127.0.0.1:7880", tokenRoom: String = talkRoom, encrypted: Bool = true,
                voice: String? = nil) -> String {
    let token = unsignedJWT(["sub": "m-1", "exp": Date.now.timeIntervalSince1970 + 600, "video": ["room": tokenRoom, "roomJoin": true]])
    let voice = voice.map { #","voice":"\#($0)""# } ?? ""
    return #"{"url":"\#(url)","room":"\#(talkRoom)","token":"\#(token)","identity":"m-1","agent":"a-1","encrypted":\#(encrypted)\#(voice)}"#
}

/// A direct-message chat for tests.
let dm = "02aa"

extension Message {
    static func fixture(
        uuid: String? = "uuid-1",
        serverIndex: Int64? = nil,
        type: Int = MessageType.text,
        chat: String = "02aa",
        fromMe: Bool = false,
        sender: String? = nil,
        body: String? = nil,
        content: String? = "hi",
        msat: Int64? = nil,
        timestamp: Int64? = 1_000,
        tag: String? = nil,
        paymentHash: String? = nil,
        status: String? = nil,
        replyUUID: String? = nil,
        threadUUID: String? = nil,
        amountMsat: Int64? = nil
    ) -> Message {
        Message(
            id: nil, uuid: uuid, serverIndex: serverIndex, type: type, chat: chat, fromMe: fromMe,
            sender: sender, body: body, content: content, msat: msat, timestamp: timestamp, tag: tag,
            paymentHash: paymentHash, status: status, replyUUID: replyUUID, threadUUID: threadUUID,
            amountMsat: amountMsat
        )
    }
}

/// Sender details as the core and a tribes server put them on a message.
func sender(
    _ pubkey: String = "02cc", alias: String? = nil, photo: String? = nil, host: String? = nil, role: Int? = nil
) -> String {
    struct Fields: Encodable {
        let pubkey: String
        let alias: String?
        let photo_url: String?
        let host: String?
        let role: Int?
    }
    let fields = Fields(pubkey: pubkey, alias: alias, photo_url: photo, host: host, role: role)
    return String(decoding: try! JSONEncoder().encode(fields), as: UTF8.self)
}

let abandon = Array(repeating: "abandon", count: 11) + ["about"]

/// An engine for the "abandon ... about" words on `storage`.
func testEngine(_ storage: Storage) throws -> Engine {
    try Engine(mnemonic: abandon.joined(separator: " "), storage: storage)
}

func hex(_ text: String) -> Data {
    var data = Data()
    var index = text.startIndex
    while index < text.endIndex {
        let next = text.index(index, offsetBy: 2)
        data.append(UInt8(text[index..<next], radix: 16)!)
        index = next
    }
    return data
}

/// A number as the core's state stores it: eight bytes, big-endian.
func be64(_ n: UInt64) -> Data { withUnsafeBytes(of: n.bigEndian) { Data($0) } }

/// Real curve points (G, 2G, 3G), for the keys the core parses.
let keyG = "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
let key2G = "02c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5"
let key3G = "02f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f9"
/// A well-formed key no fixture puts in the core's state.
let strangerKey = "03c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5"

/// A contact record as the core stores it (`rmp_utils::serialize_contact`):
/// version, child index, LSP key, scid and, once the key exchange is done,
/// the contact key. A person has one; a tribe never does.
func coreContact(_ pubkey: String, contactKey: String?, lsp: String = key3G, index: UInt64 = 1) -> [String: Data] {
    ["c/\(pubkey)": Data([0]) + be64(index) + hex(lsp) + be64(0) + (contactKey.map(hex) ?? Data())]
}

/// What the core needs in its state to make payments and invites with no
/// server: the account's short channel id, the server's key (`key3G`), a
/// block height and the device id its topics carry.
let registeredState: [String: Data] = [
    "my_scid": be64(1), "server_pubkey": hex(key3G), "blockheight": be64(800_000), "device": Data("dev".utf8),
]

/// A file of `size` zero bytes at `url`, sparse, so a large one costs no disk.
@discardableResult
func sparseFile(_ url: URL, size: Int) throws -> URL {
    FileManager.default.createFile(atPath: url.path, contents: nil)
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.truncate(atOffset: UInt64(size))
    return url
}

/// A registered account (`registeredState`) on a server nothing dials, with
/// `contact` as a ready contact at child index 1, and what else `commit` holds.
func registeredStorage(
    _ profile: TempProfile, contact: String? = nil, _ commit: Storage.Commit = Storage.Commit()
) throws -> Storage {
    let storage = try profile.storage()
    var commit = commit
    commit.state = registeredState.merging(contact.map { coreContact($0, contactKey: key3G) } ?? [:]) { $1 }
    commit.settings[.server] = "mqtt://127.0.0.1:1"
    commit.contacts = contact.map { [($0, true)] }
    _ = try storage.apply(commit)
    return storage
}

/// Runs `body` on an engine for `storage` on `transport`, and disconnects
/// after, even when it throws: that shuts the transport's client down,
/// which mqtt-nio requires before one is freed.
func withTestEngine(_ storage: Storage, on transport: Transport, _ body: (Engine) async throws -> Void) async throws {
    let engine = try testEngine(storage)
    await engine.useTransportForTesting(transport)
    do {
        try await body(engine)
    } catch {
        await engine.disconnect()
        throw error
    }
    await engine.disconnect()
}

/// A core result with only the publish fields, the messages (with a total,
/// a page of history), a page of payment history, the server's records, a
/// tribes server's member list or tribe, a send's status, an error, state set
/// and deleted, and the tribes that moved to a new key.
func coreResult(
    settle: String? = nil, register: String? = nil, newChildIdx: UInt64? = nil,
    asyncpay: String? = nil, topics: [String] = [], asyncpayTag: String? = nil, payments: String? = nil,
    tags: String? = nil, msgs: [Msg] = [], msgsTotal: UInt64? = nil, state: [String: Data]? = nil,
    stateToDelete: [String] = [], tribeMembers: String? = nil, newTribe: String? = nil,
    sentStatus: String? = nil, error: String? = nil, tribeMoved: [TribeMove] = []
) -> RunReturn {
    RunReturn(
        msgs: msgs, msgsTotal: msgsTotal, msgsCounts: nil, subscriptionTopics: [],
        settleTopic: settle, settlePayload: settle.map { _ in Data([1]) },
        asyncpayTopic: asyncpay, asyncpayPayload: asyncpay.map { _ in Data([2]) },
        registerTopic: register, registerPayload: register.map { _ in Data() },
        topics: topics, payloads: topics.map { _ in Data([3]) },
        stateMp: state.map(StateCodec.encode), stateToDelete: stateToDelete, newBalance: nil, myContactInfo: nil, sentStatus: sentStatus,
        settledStatus: nil, registerResponse: nil, asyncpayTag: asyncpayTag, error: error, newTribe: newTribe,
        tribeMembers: tribeMembers, newInvite: nil, inviterContactInfo: nil, inviterAlias: nil, initialTribe: nil,
        lspHost: nil, invoice: nil, route: nil, node: nil, lastRead: nil, muteLevels: nil, payments: payments,
        paymentsTotal: nil, tags: tags, deletedMsgs: nil, newChildIdx: newChildIdx, ping: nil,
        tribeMoved: tribeMoved
    )
}

/// A registered account owning `tribe` on its tribes host `host`, its
/// tribes server (`key2G`) known: what an owner's commands need.
func ownedTribeStorage(_ profile: TempProfile, tribe: String, host: String = "tribes.test") throws -> Storage {
    let storage = try registeredStorage(profile)
    _ = try storage.apply(Storage.Commit(state: ["default_tribe_server": hex(key2G)]))
    try storage.save([Tribe(pubkey: tribe, host: host, isOwner: true)])
    return storage
}

/// A tribes server on the transport (`transport`), for the owner's
/// commands to one tribe: each as it gets it ("ListMembers", "ShowSenders
/// on|off", "Update"), answered as the engine hears the real one's answers
/// (`tribe_members`, `new_tribe`). Jamie (`jamie`) is listed as `listed`
/// says at each list asked for (the last one stays), marked once a
/// `ShowSenders` came. One from before the command (`knowsShowSenders`
/// false) does not know it and answers nothing; the first `silentLists`
/// lists asked for get no answer either, as from a slow server.
final class TribesServer: @unchecked Sendable {
    enum Listed: Sendable { case absent, pending, confirmed }

    private let lock = NSLock()
    private var heard: [String] = []
    private var lists: [Listed]
    private var marked: Bool
    private var knows: Bool
    private var silentLists: Int
    /// The answers on their way into the engine (`settled`).
    private var replies: [Task<Void, Never>] = []
    private let tribe: String, jamie: String
    var engine: Engine?

    init(tribe: String, jamie: String, listed: [Listed], marked: Bool = false, knowsShowSenders: Bool = true,
         silentLists: Int = 0) {
        self.tribe = tribe
        self.jamie = jamie
        lists = listed
        self.marked = marked
        knows = knowsShowSenders
        self.silentLists = silentLists
    }

    var commands: [String] { lock.withLock { heard } }
    func upgrade() { lock.withLock { knows = true } }
    func list(_ listed: Listed) { lock.withLock { lists = [listed] } }
    /// Jamie left and joined again: the server keeps no record of a leaver
    /// (stakwork/sphinx#420), so its new one carries no mark.
    func rejoin() { lock.withLock { marked = false } }

    /// Every answer sent so far is in the engine: a command the engine does
    /// not wait on (`stopShowingSenders`) has its answer in before the next step.
    func settled() async {
        for reply in lock.withLock({ replies }) { await reply.value }
    }

    var transport: Transport {
        Transport(publishing: { [self] topic, payload in answer(topic, payload) })
    }

    private func answer(_ topic: String, _ payload: Data) {
        guard topic.hasPrefix("tribe/"), let command = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { return }
        // As words: a core result is not Sendable.
        let reply: (members: String?, tribe: String?)? = lock.withLock {
            if command["ListMembers"] != nil {
                heard.append("ListMembers")
                let listed = lists.count > 1 ? lists.removeFirst() : lists.first ?? .absent
                guard silentLists == 0 else {
                    silentLists -= 1
                    return nil
                }
                return (members(listed), nil)
            }
            if command["Update"] != nil {
                heard.append("Update")
                return (nil, #"{"pubkey":"\#(tribe)","name":"Club"}"#)
            }
            guard let args = command["ShowSenders"] as? [Any], args.count == 3, let on = args[2] as? Bool else { return nil }
            heard.append("ShowSenders \(on ? "on" : "off")")
            let listed = lists.first ?? .absent
            guard knows, listed == .confirmed, args[1] as? String == jamie else { return nil }
            marked = on
            return (members(listed), nil)
        }
        guard let reply else { return }
        let task = Task { [engine] in
            _ = try? await engine?.commit(coreResult(tribeMembers: reply.members, newTribe: reply.tribe), time: "1", expectedSender: nil)
        }
        lock.withLock { replies.append(task) }
    }

    private func members(_ listed: Listed) -> String {
        let owner = #"{"pubkey":"\#(keyG)","route_hint":"x","contact_key":"y","alias":"Owner"}"#
        let jamie = #"{"pubkey":"\#(jamie)","route_hint":"x","contact_key":"y","alias":"Jamie"\#(marked ? #","sees_senders":true"# : "")}"#
        let confirmed = listed == .confirmed ? [owner, jamie] : [owner]
        return #"{"pubkey":"\#(tribe)","confirmed":[\#(confirmed.joined(separator: ","))],"pending":[\#(listed == .pending ? jamie : "")]}"#
    }
}
