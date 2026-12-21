import Foundation
import GRDB
import Sphinxrs
import Testing
@testable import PeelCore
@testable import PeelTestSupport

/// The v2 LSP moving to a new key, and its tribes moving to new keys
/// (stakwork/sphinx `docs/lsp-key-migration.md`). The core takes a tribe's
/// move, from Chunk fragments or a registry answer, and reports it
/// (`RunReturn.tribeMoved`); Peel files the chat under the new key.
struct TribeMoveTests {
    let profile = TempProfile()

    // A notice the old tribe key (secret 4) and the tribe-move key (secret 6)
    // signed, moving the tribe to secret 5's key on route `key3G_9`, made
    // with stakwork/sphinx `TribeMoved::sign` (#462).
    static let old = "02e493dbf1c10d80f3581e4904930b1404cc6c13900ee0758474fa94abe8c4cd13"
    static let new = "022f8bde4d1a07209355b4a7250a5c5128e88b84bddc619ab7cba8d569b240efe4"
    static let moveKey = "03fff97bd5755eeea420453a14355235d382f6472f8568a18b2f057a1460297556"
    static let notice = #"{"old_pubkey":"02e493dbf1c10d80f3581e4904930b1404cc6c13900ee0758474fa94abe8c4cd13","record":{"record":"eyJwdWJrZXkiOiIwMjJmOGJkZTRkMWEwNzIwOTM1NWI0YTcyNTBhNWM1MTI4ZTg4Yjg0YmRkYzYxOWFiN2NiYThkNTY5YjI0MGVmZTQiLCJyb3V0ZV9oaW50IjoiMDJmOTMwOGEwMTkyNThjMzEwNDkzNDRmODVmODlkNTIyOWI1MzFjODQ1ODM2Zjk5YjA4NjAxZjExM2JjZTAzNmY5XzkiLCJuYW1lIjoiTW92ZWQifQ==","sig":"1f4a07c59f16ad14dc47e1429b508f80c2731bb9111dfcb7cc3054c5046024c25e6bb459a76e66219db458df703abd4e1a7a679699b0671c9f8671f783e2a2bebc"},"old_sig":"1f36c2c02b67233b294f6737c48869251df88c8c8e30c12cee8308d25229cbf04e473f00220b20fb1a994a18ed9769c5beb6b1a7fc86dffc8bb772b0f86a92c67b","move_sig":"1f5efb4a4408b71301c8bfcf00e0b6fbc63a0b659a9a51160e79c912b8ddf8ae35557879c7c937219f376343b2276757ad060eb62b35f96aa4334d507cff97b6d0"}"#

    /// A member's text in the tribe, as the core hands one over: signed by the tribe.
    private func msg(_ n: Int, type: Int = MessageType.text) -> Msg {
        .fixture(type: UInt8(type), message: #"{"content":"hi \#(n)"}"#, uuid: uuid(n), index: String(n),
                 sender: #"{"pubkey":"\#(Self.old)","alias":"Ann"}"#, timestamp: UInt64(n) * 1_000)
    }

    /// A registered account in the tribe on its old key, on the tribes host
    /// `tribes.test`, with `state` beside it in the core.
    private func inTheTribe(_ state: [String: Data] = [:]) throws -> Storage {
        let storage = try profile.storage()
        try storage.save([Tribe(pubkey: Self.old, host: "tribes.test")])
        _ = try storage.apply(Storage.Commit(
            state: registeredState.merging(coreContact(Self.old, contactKey: nil)) { $1 }.merging(state) { $1 },
            contacts: [(Self.old, false)]
        ))
        return storage
    }

    /// Everything filed under the old key goes with the chat: its messages,
    /// the last ones the old key sent in the same page among them, its read
    /// marker and mute, its row, its time zone and call options. A notice
    /// that reaches the engine as a message (type 39) is no message.
    @Test func aMovedTribeTakesItsChatWithIt() async throws {
        let (old, new) = (Self.old, Self.new)
        let storage = try inTheTribe()
        let engine = try testEngine(storage)
        _ = try await engine.commit(coreResult(msgs: [msg(1)], msgsTotal: 1), time: "1", expectedSender: nil)
        _ = try storage.apply(Storage.Commit(reads: [old: 1], mutes: [old: 1]))
        try await profile.queue().write { db in
            try db.execute(sql: "INSERT INTO preference (key, identifier, value) VALUES ('timezone', ?, '{}')", arguments: [old])
            try db.execute(sql: "INSERT INTO setting (key, value) VALUES ('callStartSettings', ?)",
                           arguments: [#"{"\#(old)":{"jamie":""},"\#(dm)":{"jamie":""}}"#])
        }

        // The core took the move in this page: the old contact goes, the new one comes.
        _ = try await engine.commit(
            coreResult(msgs: [msg(2), msg(3, type: MessageType.tribeMoved)], msgsTotal: 3,
                       state: coreContact(new, contactKey: nil), stateToDelete: ["c/\(old)"],
                       tribeMoved: [TribeMove(from: old, to: new)]),
            time: "2", expectedSender: nil
        )

        #expect(try rows(profile, "SELECT chat, uuid FROM message ORDER BY serverIndex").map { [$0["chat"] as String, $0["uuid"] as String] }
            == [[new, uuid(1)], [new, uuid(2)]])
        #expect(try rows(profile, "SELECT json_extract(sender, '$.pubkey') AS p FROM message").map { $0["p"] as String } == [new, new])
        #expect(try rows(profile, "SELECT pubkey FROM tribe").map { $0["pubkey"] as String } == [new])
        #expect(try rows(profile, "SELECT pubkey FROM contact").map { $0["pubkey"] as String } == [new])
        let chat = try rows(profile, "SELECT chat, lastRead, muteLevel FROM chatState")
        #expect(chat.map { $0["chat"] as String } == [new])
        #expect(chat.first?["lastRead"] as Int64? == 1 && chat.first?["muteLevel"] as Int? == 1)
        #expect(try rows(profile, "SELECT identifier FROM preference WHERE key = 'timezone'").map { $0["identifier"] as String } == [new])
        let calls = try #require(try storage.value(for: .callStartSettings))
        #expect(calls.contains(new) && !calls.contains(old) && calls.contains(dm))
        #expect(await engine.tribes[new]?.host == "tribes.test")
        #expect(await engine.tribes[old] == nil)
        #expect(try await first(storage.timeline(in: new))?.messages.map(\.uuid) == [uuid(1), uuid(2)])
    }

    /// After the cutoff, a member whose app missed the notices finds the
    /// move at the registry: it answers for the old key with the notice,
    /// which the core takes only when the tribe-move key the server named
    /// signed it, and only once history is caught up: the core then drops
    /// what the old key sent, and history still to come has the tribe's
    /// messages from before the move.
    @Test(arguments: [true, false])
    func aRegistryThatAnswersWithAMoveHandsItToTheCore(moveKeyNamed: Bool) async throws {
        let (old, new) = (Self.old, Self.new)
        let storage = try inTheTribe(moveKeyNamed ? ["tribe_move_pubkey": hex(Self.moveKey)] : [:])
        let engine = try testEngine(storage)
        let moved = try #require(TribeInfo.Moved(Data(Self.notice.utf8), from: old))
        await engine.refreshTribes([old]) { pubkey, _ in
            guard pubkey == old else { throw TribeInfo.NotServed(status: 404) }
            throw moved
        }
        #expect(try rows(profile, "SELECT pubkey FROM tribe").map { $0["pubkey"] as String } == [old], "waits for history")
        await engine.takeWaitingMoves()
        let state = try storage.loadCoreState()
        let tribes = try rows(profile, "SELECT pubkey FROM tribe").map { $0["pubkey"] as String }
        if moveKeyNamed {
            #expect(tribes == [new])
            #expect(state["c/\(new)"] != nil && state["c/\(old)"] == nil && state["moved/\(old)"] != nil)
        } else {
            #expect(tribes == [old])
            #expect(state["c/\(old)"] != nil && state["c/\(new)"] == nil)
        }
    }

    /// What a registry answer is: a move only for the key asked about.
    @Test func onlyANoticeForTheKeyAskedIsAMove() {
        #expect(TribeInfo.Moved(Data(Self.notice.utf8), from: Self.new) == nil)
        #expect(TribeInfo.Moved(Data(#"{"pubkey":"\#(Self.old)","name":"Club"}"#.utf8), from: Self.old) == nil)
    }

    /// Once the LSP moves, the core swaps its saved key and the server's
    /// new node makes the invoices, while this account's own route hint
    /// names the old key until the cutoff: the server's invoice is the
    /// server's by the core's key, not the contact info's.
    @Test func theServersInvoicesFollowTheLSPsNewKey() async throws {
        let storage = try registeredStorage(profile)
        let engine = try testEngine(storage)
        let answer = #"{"scid":"5","server_pubkey":"\#(coffeePayee)","blockheight":800000,"child_idx":0,"previous_server_pubkeys":["\#(key3G)"],"route_hint_pubkey":"\#(key3G)"}"#
        let result = try Sphinxrs.handle(
            topic: "x/\(keyG)/0/res/dev/register", payload: Data(answer.utf8), seed: String(repeating: "11", count: 32),
            uniqueTime: "1", state: StateCodec.encode(try storage.loadCoreState()), myAlias: "", myImg: ""
        )
        _ = try await engine.commit(result, time: "1", expectedSender: nil)
        #expect(try storage.lspKey() == coffeePayee)
        let contactInfo = try #require(try storage.value(for: .contactInfo))
        #expect(Engine.contactInfoParts(contactInfo)?[1] == key3G)
        let issued = Date(timeIntervalSince1970: 1_496_314_658)
        let server = try #require(try storage.lspKey())
        let invoice = try Engine.checkServerInvoice(coffee, amountMsat: 250_000_000, memo: "1 cup coffee", server: server, now: issued)
        #expect(invoice.payee == coffeePayee)
    }
}
