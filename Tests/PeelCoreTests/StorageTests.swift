import Foundation
import GRDB
import Testing
@testable import PeelCore
@testable import PeelTestSupport

func first<S: AsyncSequence>(_ sequence: S) async throws -> S.Element? {
    var iterator = sequence.makeAsyncIterator()
    return try await iterator.next()
}

struct StorageTests {
    let profile = TempProfile()

    // MARK: State and settings

    @Test func commitWritesStateAndSettings() throws {
        let storage = try profile.storage()
        _ = try storage.apply(Storage.Commit(
            state: ["a": Data([1]), "b": Data([2])],
            settings: [.alias: "Ann", .network: "regtest"]
        ))
        #expect(try storage.loadCoreState() == ["a": Data([1]), "b": Data([2])])
        #expect(try storage.value(for: .alias) == "Ann")
        #expect(try storage.value(for: .network) == "regtest")

        _ = try storage.apply(Storage.Commit(state: ["a": Data([3])], deleteState: ["b"]))
        #expect(try storage.loadCoreState() == ["a": Data([3])])
    }

    @Test func commitIsOneTransaction() throws {
        let storage = try profile.storage()
        _ = try storage.apply(Storage.Commit(state: ["a": Data([1])]))
        // Make one message insert fail; the state and setting written earlier in
        // the same commit must roll back with it.
        let queue = try profile.queue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail BEFORE INSERT ON message WHEN NEW.content = 'boom'
                BEGIN SELECT RAISE(ABORT, 'boom'); END
                """)
        }
        #expect(throws: (any Error).self) {
            try storage.apply(Storage.Commit(
                state: ["a": Data([2])],
                settings: [.alias: "Bob"],
                messages: [(.fixture(content: "boom"), false, nil)]
            ))
        }
        #expect(try storage.loadCoreState() == ["a": Data([1])])
        #expect(try storage.value(for: .alias) == nil)
    }

    @Test func settingsPersistAcrossReopen() throws {
        do {
            let storage = try profile.storage()
            try storage.set("mqtts://broker.example.com:8883", for: .server)
        }
        let reopened = try profile.storage()
        #expect(try reopened.value(for: .server) == "mqtts://broker.example.com:8883")
    }

    /// The lock screen's Forget says whether the account holds sats before
    /// the PIN opens it: read without the words, and with no writable
    /// Storage open, as at launch.
    @Test func storedBalanceIsReadWithoutTheAccount() throws {
        let local = Profile(developmentAt: profile.url)
        #expect(local.storedBalanceMsat() == nil)
        #expect(!FileManager.default.fileExists(atPath: profile.url.path))
        do {
            let storage = try profile.storage()
            #expect(local.storedBalanceMsat() == nil)
            try storage.set("5000000", for: .balanceMsat)
        }
        #expect(local.storedBalanceMsat() == 5_000_000)
    }

    // MARK: Messages

    @Test func upsertDedupesOnUUIDAndFillsServerFields() throws {
        let storage = try profile.storage()
        let first = Message.fixture(
            uuid: "u1", fromMe: true, body: #"{"content":"original"}"#, content: "original",
            timestamp: 1_000, tag: "tag-1", status: "PENDING"
        )
        let echo = Message.fixture(
            uuid: "u1", serverIndex: 42, fromMe: true, body: #"{"content":"changed"}"#, content: "changed",
            msat: 3_000, timestamp: 2_000, tag: "tag-2", paymentHash: "hash"
        )
        let stored = try storage.apply(Storage.Commit(messages: [(first, false, nil)])).stored
        #expect(stored.count == 1)
        let updated = try #require(try storage.apply(Storage.Commit(messages: [(echo, false, nil)])).stored.first)

        #expect(updated.id == stored.first?.id)
        #expect(updated.serverIndex == 42)
        #expect(updated.timestamp == 2_000)
        #expect(updated.msat == 3_000)
        #expect(updated.paymentHash == "hash")
        // What the message says, and our own tag, come from the first copy.
        #expect(updated.content == "original")
        #expect(updated.body == #"{"content":"original"}"#)
        #expect(updated.tag == "tag-1")
        // Our own copy coming back with an index: the server took it.
        #expect(updated.status == "COMPLETE")
        #expect(try rows(profile, "SELECT * FROM message").count == 1)
        #expect(try storage.highestServerIndex() == 42)
    }

    /// `Message(row:)` is written by hand: a property it misses would read as
    /// nil or false, where the `Decodable` reading it replaced would fail.
    @Test func everyStoredPropertyIsReadBack() throws {
        let storage = try profile.storage()
        _ = try storage.apply(Storage.Commit(messages: [(.fixture(uuid: "u1"), false, nil)]))
        // Each text column holds its own name and each number a value of its
        // own, so a property read from the wrong column shows.
        try storage.pool.write { db in
            try db.execute(sql: """
                UPDATE message SET uuid = 'uuid', serverIndex = 10, fromMe = 1, sender = 'sender', body = ?,
                    content = 'content', msat = 11, timestamp = 12, tag = 'tag', paymentHash = 'paymentHash',
                    status = 'status', mentionsMe = 1, replyUUID = 'replyUUID', threadUUID = 'threadUUID',
                    mediaType = 'mediaType', fileName = 'fileName', fileSize = 13, upload = 'upload', deleted = 1,
                    amountMsat = 14, arrived = 1, firstSentAt = 15, autoResentAt = 16, isControl = 1
                """, arguments: [#"{"metadata":"{\"tz\":\"Europe/London\"}"}"#])
        }
        let message = try #require(try storage.message(uuid: "uuid", in: Message.fixture().chat))
        var numbers: [Int64] = []
        for child in Mirror(reflecting: message).children {
            let label = child.label ?? "?"
            // Every flag is set, and every optional is filled.
            if let flag = child.value as? Bool { #expect(flag, "\(label) not read") }
            let value = Mirror(reflecting: child.value)
            #expect(value.displayStyle != .optional || !value.children.isEmpty, "\(label) not read")
            switch value.children.first?.value ?? child.value {
            case let text as String where !["chat", "body", "senderTZ"].contains(label):
                #expect(text == label, "\(label) read from \(text)")
            case let number as Int64: numbers.append(number)
            default: break
            }
        }
        #expect(Set(numbers).count == numbers.count, "a number read from another column: \(numbers)")
        #expect(message.senderTZ == "Europe/London")
    }

    @Test func laterCopyFillsMissingBodyFields() throws {
        let storage = try profile.storage()
        _ = try storage.apply(Storage.Commit(messages: [(.fixture(uuid: "u1", content: nil), false, nil)]))
        let row = try #require(try storage.apply(Storage.Commit(messages: [(.fixture(uuid: "u1", content: "late"), false, nil)])).stored.first)
        #expect(row.content == "late")
    }

    @Test func uuidFromAnotherChatIsRejected() throws {
        let storage = try profile.storage()
        _ = try storage.apply(Storage.Commit(messages: [(.fixture(uuid: "u1", chat: "02aa", content: "mine"), false, nil)]))
        let stored = try storage.apply(Storage.Commit(messages: [
            (.fixture(uuid: "u1", serverIndex: 9, chat: "02bb", content: "hijack"), false, nil),
            (.fixture(uuid: "u2", chat: "02bb", content: "fine"), false, nil),
        ])).stored
        #expect(stored.map(\.uuid) == ["u2"])
        let original = try rows(profile, "SELECT chat, content, serverIndex FROM message WHERE uuid = 'u1'")
        #expect(original.count == 1)
        #expect(original[0]["chat"] == "02aa")
        #expect(original[0]["content"] == "mine")
        #expect((original[0]["serverIndex"] as Int64?) == nil)
    }

    @Test func uuidReusedWithOtherDirectionIsRejected() throws {
        let storage = try profile.storage()
        _ = try storage.apply(Storage.Commit(messages: [(.fixture(uuid: "u1", fromMe: true), false, nil)]))
        let stored = try storage.apply(Storage.Commit(messages: [(.fixture(uuid: "u1", fromMe: false, content: "x"), false, nil)])).stored
        #expect(stored.isEmpty)
    }

    @Test func statusUpdatesByTag() throws {
        let storage = try profile.storage()
        _ = try storage.apply(Storage.Commit(messages: [
            (.fixture(uuid: "u1", fromMe: true, tag: "t1", status: "PENDING"), false, nil),
            (.fixture(uuid: "u2", fromMe: true, tag: "t2", status: "PENDING"), false, nil),
        ]))
        _ = try storage.apply(Storage.Commit(statuses: [(tag: "t1", status: "COMPLETE"), (tag: "unknown", status: "FAILED")]))
        let statuses = try rows(profile, "SELECT uuid, status FROM message ORDER BY uuid")
            .map { ($0["uuid"] as String, $0["status"] as String) }
        #expect(statuses.map(\.0) == ["u1", "u2"])
        #expect(statuses.map(\.1) == ["COMPLETE", "PENDING"])
    }

    // MARK: Contacts

    private func contact(_ pubkey: String) throws -> Row? {
        try rows(profile, "SELECT * FROM contact WHERE pubkey = '\(pubkey)'").first
    }

    @Test func trustedSenderFillsContact() throws {
        let storage = try profile.storage()
        let message = Message.fixture(uuid: "u1", chat: "02aa", sender: sender("02aa", alias: "Ann", photo: "https://img/a.png"))
        _ = try storage.apply(Storage.Commit(messages: [(message, true, nil)]))
        let row = try #require(try contact("02aa"))
        #expect(row["alias"] == "Ann")
        #expect(row["photoURL"] == "https://img/a.png")
    }

    /// An agent renamed on the Mac speaks under its new alias after its
    /// bridge starts again: the next message it signs renames the contact,
    /// and one that is not the contact's own does not.
    @Test func aRenamedAgentsNextMessageRenamesItsContact() throws {
        let storage = try profile.storage()
        _ = try storage.apply(Storage.Commit(messages: [(.fixture(uuid: "u1", chat: "02aa", sender: sender("02aa", alias: "Peel")), true, nil)]))
        _ = try storage.apply(Storage.Commit(messages: [(.fixture(uuid: "u2", chat: "02aa", sender: sender("02aa", alias: "Scout")), false, nil)]))
        #expect(try contact("02aa")?["alias"] == "Peel")
        _ = try storage.apply(Storage.Commit(messages: [(.fixture(uuid: "u3", chat: "02aa", sender: sender("02aa", alias: "Scout")), true, nil)]))
        #expect(try contact("02aa")?["alias"] == "Scout")
    }

    @Test func untrustedSenderIsIgnored() throws {
        let storage = try profile.storage()
        let message = Message.fixture(uuid: "u1", chat: "02aa", sender: sender("02aa", alias: "Ann", photo: nil))
        _ = try storage.apply(Storage.Commit(messages: [(message, false, nil)]))
        #expect(try contact("02aa") == nil)
    }

    /// `http` is recovered (upgraded to `https`), not dropped; only a link
    /// `recoverablePhotoURL` cannot make anything of.
    @Test(arguments: ["javascript:alert(1)", "file:///etc/passwd", "not a url"])
    func unrecoverablePhotoIsDropped(photo: String) throws {
        let storage = try profile.storage()
        let message = Message.fixture(uuid: "u1", chat: "02aa", sender: sender("02aa", alias: "Ann", photo: photo))
        _ = try storage.apply(Storage.Commit(messages: [(message, true, nil)]))
        let row = try #require(try contact("02aa"))
        #expect(row["alias"] == "Ann")
        #expect((row["photoURL"] as String?) == nil)
    }

    @Test func emptyOrMissingFieldsKeepWhatIsKnown() throws {
        let storage = try profile.storage()
        _ = try storage.apply(Storage.Commit(messages: [
            (.fixture(uuid: "u1", chat: "02aa", sender: sender("02aa", alias: "Ann", photo: "https://img/a.png")), true, nil),
        ]))
        _ = try storage.apply(Storage.Commit(messages: [
            (.fixture(uuid: "u2", chat: "02aa", sender: sender("02aa", alias: "", photo: "")), true, nil),
        ]))
        try storage.upsertContact(pubkey: "02aa", alias: nil)
        let row = try #require(try contact("02aa"))
        #expect(row["alias"] == "Ann")
        #expect(row["photoURL"] == "https://img/a.png")

        try storage.upsertContact(pubkey: "02aa", alias: "Annie")
        #expect(try contact("02aa")?["alias"] == "Annie")
    }

    /// A payment or boost may go without the photo; a restore looks past it.
    @Test func ourPhotoIsNotTakenFromAPayment() throws {
        let storage = try profile.storage()
        try storage.upsertContact(pubkey: "02aa", alias: "Ann")
        let me = sender("02bb", alias: "Me", photo: "https://img/me.png")
        let noPhoto = sender("02bb", alias: "Me", photo: "")
        _ = try storage.apply(Storage.Commit(messages: [
            (.fixture(uuid: "u1", serverIndex: 1, chat: "02aa", fromMe: true, sender: me), false, nil),
            (.fixture(uuid: "u2", serverIndex: 2, type: MessageType.boost, chat: "02aa", fromMe: true, sender: noPhoto), false, nil),
            (.fixture(uuid: "u3", serverIndex: 3, type: MessageType.directPayment, chat: "02aa", fromMe: true, sender: noPhoto),
             false, nil),
        ]))
        #expect(try storage.newestOwnPhotoURL() == "https://img/me.png")
        _ = try storage.apply(Storage.Commit(messages: [
            (.fixture(uuid: "u4", serverIndex: 4, chat: "02aa", fromMe: true, sender: noPhoto), false, nil),
        ]))
        // An empty photo is skipped: the older usable one still wins.
        #expect(try storage.newestOwnPhotoURL() == "https://img/me.png")
    }

    @Test func recoveredPhotoLinkIsNormalised() {
        #expect("  https://img/a.png \n".recoverablePhotoURL == "https://img/a.png")
        #expect("http://img/a.png".recoverablePhotoURL == "https://img/a.png")
        #expect("HTTP://img/a.png".recoverablePhotoURL == "https://img/a.png")
        #expect("https://img/a b.png".recoverablePhotoURL?.hasPrefix("https://img/a") == true)
        #expect("https://img/a%20b/é.png".recoverablePhotoURL?.contains("%2520") == false)
        #expect("".recoverablePhotoURL == nil)
        #expect("   ".recoverablePhotoURL == nil)
        #expect("ftp://img/a.png".recoverablePhotoURL == nil)
        #expect("http://img/a.png".httpsOnly == nil)
    }

    @Test(arguments: [
        ("https://memes.sphinx.chat/public/a", "https://memes.sphinx.chat/public/a"),
        ("http://memes.sphinx.chat/public/a", "https://memes.sphinx.chat/public/a"),
        ("memes.sphinx.chat/public/a", "https://memes.sphinx.chat/public/a"),
        ("//memes.sphinx.chat/public/a", "https://memes.sphinx.chat/public/a"),
        ("https://https://memes.sphinx.chat/public/a", "https://memes.sphinx.chat/public/a"),
        ("http://https://memes.sphinx.chat/public/a", "https://memes.sphinx.chat/public/a"),
        ("https://http://memes.sphinx.chat/public/a", "https://memes.sphinx.chat/public/a"),
        ("  \nmemes.sphinx.chat/public/a\t ", "https://memes.sphinx.chat/public/a"),
        ("https://img.example/a%20b.png", "https://img.example/a%20b.png"),
    ])
    func photoLinkFormsAreNormalised(raw: String, expected: String) {
        #expect(raw.recoverablePhotoURL == expected)
    }

    @Test func photoLinkWithSpacesAndNonASCIIIsEncoded() throws {
        let spaced = try #require("memes.sphinx.chat/public/a b.png".recoverablePhotoURL)
        #expect(spaced == "https://memes.sphinx.chat/public/a%20b.png")
        let accented = try #require("https://img.example/é.png".recoverablePhotoURL)
        #expect(accented.hasPrefix("https://img.example/%C3%A9"))
    }

    @Test(arguments: ["", "  ", "garbage", "not a url", "ftp://memes.sphinx.chat/a", "//", "/public/a", ".x/a"])
    func photoLinkThatIsNotAURLIsNil(raw: String) {
        #expect(raw.recoverablePhotoURL == nil)
    }

    /// A tribe member list and a thread's participants show the normalised photo.
    @Test func memberPhotosAreNormalised() throws {
        let storage = try profile.storage()
        _ = try storage.apply(Storage.Commit(messages: [
            (.fixture(uuid: "u1", serverIndex: 1, chat: "tribe", fromMe: false,
                      sender: sender("02aa", alias: "Ann", photo: "memes.sphinx.chat/public/abc")), false, nil),
            (.fixture(uuid: "u2", serverIndex: 2, chat: "tribe", fromMe: false,
                      sender: sender("02bb", alias: "Bob", photo: "http://memes.sphinx.chat/public/def")), false, nil),
        ]))
        let members = try storage.tribeSenders("tribe")
        #expect(members.first { $0.alias == "Ann" }?.photoURL == "https://memes.sphinx.chat/public/abc")
        #expect(members.first { $0.alias == "Bob" }?.photoURL == "https://memes.sphinx.chat/public/def")
    }

    @Test func ourPhotoIsRecoveredFromASchemeLessLink() throws {
        let storage = try profile.storage()
        try storage.upsertContact(pubkey: "02aa", alias: "Ann")
        _ = try storage.apply(Storage.Commit(messages: [
            (.fixture(uuid: "u1", serverIndex: 1, chat: "02aa", fromMe: true,
                      sender: sender("02bb", alias: "Me", photo: "memes.sphinx.chat/public/me")), false, nil),
        ]))
        #expect(try storage.newestOwnPhotoURL() == "https://memes.sphinx.chat/public/me")
    }

    @Test func ourPhotoIsUpgradedFromHTTPAndTrimmed() throws {
        let storage = try profile.storage()
        try storage.upsertContact(pubkey: "02aa", alias: "Ann")
        _ = try storage.apply(Storage.Commit(messages: [
            (.fixture(uuid: "u1", serverIndex: 1, chat: "02aa", fromMe: true,
                      sender: sender("02bb", alias: "Me", photo: " http://img/me.png ")), false, nil),
        ]))
        #expect(try storage.newestOwnPhotoURL() == "https://img/me.png")
    }

    @Test func ourPhotoFallsBackToTribeMessages() throws {
        let storage = try profile.storage()
        try storage.upsertContact(pubkey: "02aa", alias: "Ann")
        let privateTribe = "02dd"
        try storage.save([Tribe(pubkey: privateTribe)])
        let tribe = sender("02bb", alias: "Tribe Me", photo: "https://img/tribe.png")
        let noPhoto = sender("02bb", alias: "Me", photo: "")
        _ = try storage.apply(Storage.Commit(messages: [
            (.fixture(uuid: "u1", serverIndex: 1, chat: "02aa", fromMe: true, sender: noPhoto), false, nil),
            (.fixture(uuid: "u2", serverIndex: 2, chat: privateTribe, fromMe: true, sender: tribe), false, nil),
        ]))
        #expect(try storage.newestOwnPhotoURL() == "https://img/tribe.png")
        // A direct message's photo wins over a newer tribe one.
        _ = try storage.apply(Storage.Commit(messages: [
            (.fixture(uuid: "u3", serverIndex: 3, chat: "02aa", fromMe: true,
                      sender: sender("02bb", alias: "Me", photo: "https://img/direct.png")), false, nil),
            (.fixture(uuid: "u4", serverIndex: 4, chat: privateTribe, fromMe: true, sender: tribe), false, nil),
        ]))
        #expect(try storage.newestOwnPhotoURL() == "https://img/direct.png")
    }

    /// While a restore runs, a tribe's rewritten copy of our message sits in a chat that is no contact yet.
    @Test func ourPhotoIgnoresChatsThatAreNotContacts() throws {
        let storage = try profile.storage()
        try storage.upsertContact(pubkey: "02aa", alias: "Ann")
        let me = sender("02bb", alias: "Me", photo: "https://img/me.png")
        let noPhoto = sender("02bb", alias: "Me", photo: "")
        _ = try storage.apply(Storage.Commit(messages: [
            (.fixture(uuid: "u1", serverIndex: 1, chat: "02aa", fromMe: true, sender: me), false, nil),
            (.fixture(uuid: "u2", serverIndex: 10, chat: "02cc", fromMe: true, sender: noPhoto), false, nil),
        ]))
        #expect(try storage.newestOwnPhotoURL() == "https://img/me.png")
    }

    @Test func ourAliasIsFromTheNewestSentMessageThatNamesOne() throws {
        let storage = try profile.storage()
        #expect(try storage.newestOwnAlias() == nil)
        try storage.upsertContact(pubkey: "02aa", alias: "Ann")
        _ = try storage.apply(Storage.Commit(messages: [
            (.fixture(uuid: "u1", serverIndex: 1, chat: "02aa", fromMe: true, sender: sender("02bb", alias: "Old")), false, nil),
            (.fixture(uuid: "u2", serverIndex: 2, chat: "02aa", fromMe: true, sender: sender("02bb", alias: " Me ")), false, nil),
            // Others' messages and ones without an index say nothing about us.
            (.fixture(uuid: "u3", serverIndex: 3, chat: "02aa", fromMe: false, sender: sender("02aa", alias: "Ann")), false, nil),
            (.fixture(uuid: "u4", chat: "02aa", fromMe: true, sender: sender("02bb", alias: "Unindexed")), false, nil),
        ]))
        #expect(try storage.newestOwnAlias() == "Me")
    }

    /// Payments and boosts keep the alias when they drop the photo.
    @Test func ourAliasIsTakenFromAPayment() throws {
        let storage = try profile.storage()
        try storage.upsertContact(pubkey: "02aa", alias: "Ann")
        _ = try storage.apply(Storage.Commit(messages: [
            (.fixture(uuid: "u1", serverIndex: 1, chat: "02aa", fromMe: true, sender: sender("02bb", alias: "Old")), false, nil),
            (.fixture(uuid: "u2", serverIndex: 2, type: MessageType.directPayment, chat: "02aa", fromMe: true,
                      sender: sender("02bb", alias: "Me", photo: "")), false, nil),
        ]))
        #expect(try storage.newestOwnAlias() == "Me")
    }

    @Test func ourAliasSkipsEmptyAndMissingOnes() throws {
        let storage = try profile.storage()
        try storage.upsertContact(pubkey: "02aa", alias: "Ann")
        _ = try storage.apply(Storage.Commit(messages: [
            (.fixture(uuid: "u1", serverIndex: 1, chat: "02aa", fromMe: true, sender: sender("02bb", alias: "Me")), false, nil),
            (.fixture(uuid: "u2", serverIndex: 2, chat: "02aa", fromMe: true, sender: sender("02bb", alias: "  ")), false, nil),
            (.fixture(uuid: "u3", serverIndex: 3, chat: "02aa", fromMe: true, sender: sender("02bb", alias: nil)), false, nil),
            (.fixture(uuid: "u4", serverIndex: 4, chat: "02aa", fromMe: true, sender: nil), false, nil),
        ]))
        #expect(try storage.newestOwnAlias() == "Me")
    }

    @Test func ourAliasIgnoresChatsThatAreNotContacts() throws {
        let storage = try profile.storage()
        try storage.upsertContact(pubkey: "02aa", alias: "Ann")
        _ = try storage.apply(Storage.Commit(messages: [
            (.fixture(uuid: "u1", serverIndex: 1, chat: "02aa", fromMe: true, sender: sender("02bb", alias: "Me")), false, nil),
            (.fixture(uuid: "u2", serverIndex: 10, chat: "02cc", fromMe: true, sender: sender("02bb", alias: "Rewritten")), false, nil),
        ]))
        #expect(try storage.newestOwnAlias() == "Me")
    }

    @Test func contactReadinessUpdatesWithoutTouchingAlias() throws {
        let storage = try profile.storage()
        try storage.upsertContact(pubkey: "02aa", alias: "Ann")
        _ = try storage.apply(Storage.Commit(contacts: [(pubkey: "02aa", ready: true), (pubkey: "02bb", ready: false)]))
        let aa = try #require(try contact("02aa"))
        #expect(aa["alias"] == "Ann")
        #expect(aa["ready"] == true)
        #expect(try contact("02bb")?["ready"] == false)
    }

    // MARK: Live queries

    @Test func conversationsOrderAndReadiness() async throws {
        let storage = try profile.storage()
        _ = try storage.apply(Storage.Commit(
            contacts: [
                (pubkey: "02old", ready: true),
                (pubkey: "02new", ready: true),
                (pubkey: "02quiet", ready: true),
                (pubkey: "02pending", ready: false),
            ],
            messages: [
                (.fixture(uuid: "u1", chat: "02old", content: "old", timestamp: 1_000), false, nil),
                (.fixture(uuid: "u2", chat: "02new", fromMe: true, content: "older", timestamp: 1_500), false, nil),
                (.fixture(uuid: "u3", chat: "02new", fromMe: true, content: "newest", timestamp: 3_000), false, nil),
                // Not text: never the preview.
                (.fixture(uuid: "u4", type: MessageType.contactKeyRecord, chat: "02old", content: "record", timestamp: 9_000), false, nil),
                (.fixture(uuid: "u5", chat: "02pending", content: "hidden", timestamp: 5_000), false, nil),
            ]
        ))
        try storage.upsertContact(pubkey: "02new", alias: "Nina")

        let conversations = try #require(try await first(storage.conversations()))
        // A chat with no message sorts by when it was added (just now), not last.
        #expect(conversations.map(\.chat) == ["02quiet", "02new", "02old"])
        #expect(conversations[0].lastContent == nil)
        #expect(conversations[1].name == "Nina")
        #expect(conversations[1].lastContent == "newest")
        #expect(conversations[1].lastFromMe == true)
        #expect(conversations[1].lastDate == Date(millisecondsSince1970: 3_000))
        #expect(conversations[2].lastContent == "old")
        #expect(conversations[2].name == "02old")
    }

    /// A contact with no message keeps its place by when it was added, whether or not it is still NEW.
    @Test func aContactWithNoMessageKeepsItsPlaceWhenNoLongerNew() async throws {
        let storage = try profile.storage()
        _ = try storage.apply(Storage.Commit(
            contacts: [(pubkey: "02quiet", ready: true), (pubkey: "02old", ready: true)],
            messages: [(.fixture(uuid: "u1", chat: "02old", content: "old", timestamp: 1_000), false, nil)]
        ))
        try await storage.pool.write { db in
            try db.execute(sql: "UPDATE contact SET isNew = 1 WHERE pubkey = '02quiet'")
        }
        let before = try #require(try await first(storage.conversations())).map(\.chat)
        _ = try storage.clearNewContact("02quiet")
        let after = try #require(try await first(storage.conversations())).map(\.chat)
        #expect(before == ["02quiet", "02old"])
        #expect(after == before)
    }

    /// Each start commits every contact again: one that was already ready
    /// with no `addedAt` (v44 leaves one with no message at all without it)
    /// stays in the tail, while one that becomes ready now is stamped.
    @Test func aStartDoesNotStampContactsThatWereAlreadyReady() async throws {
        let storage = try profile.storage()
        _ = try storage.apply(Storage.Commit(
            contacts: [(pubkey: "02quiet", ready: true), (pubkey: "02pending", ready: false), (pubkey: "02old", ready: true)],
            messages: [(.fixture(uuid: "u1", chat: "02old", content: "old", timestamp: 1_000), false, nil)]
        ))
        try await storage.pool.write { db in
            try db.execute(sql: "UPDATE contact SET addedAt = NULL WHERE pubkey IN ('02quiet', '02pending')")
        }
        _ = try storage.apply(Storage.Commit(
            contacts: [(pubkey: "02quiet", ready: true), (pubkey: "02pending", ready: true), (pubkey: "02old", ready: true)]
        ))
        let added = try await storage.pool.read { db in
            try Dictionary(uniqueKeysWithValues: Row.fetchAll(db, sql: "SELECT pubkey, addedAt FROM contact").map {
                ($0["pubkey"] as String, $0["addedAt"] as Int64?)
            })
        }
        #expect(added["02quiet"] == .some(nil))
        #expect((added["02pending"] ?? nil) != nil)
        let chats = try #require(try await first(storage.conversations())).map(\.chat)
        #expect(chats == ["02pending", "02old", "02quiet"])
    }

    /// Restored contacts do not get wall-clock `addedAt`, so empty restored
    /// chats never jump above chats with recent messages; backfilling at the
    /// end of restore places contacts with only non-preview messages (such as
    /// key exchanges) at their earliest message while leaving contacts with no
    /// messages at all in the alphabetical tail and live additions untouched.
    @Test func restoreDoesNotStampAddedAtAndBackfillsFromEarliestMessage() async throws {
        let storage = try profile.storage()
        _ = try storage.apply(Storage.Commit(
            contacts: [
                (pubkey: "02active", ready: true),
                (pubkey: "02oldkey", ready: false),
                (pubkey: "02empty", ready: true),
            ],
            stampsContactAddedAt: false
        ))
        _ = try storage.apply(Storage.Commit(
            contacts: [(pubkey: "02oldkey", ready: true)],
            messages: [
                (.fixture(uuid: "u-active", chat: "02active", content: "recent", timestamp: 5_000), false, nil),
                (.fixture(uuid: "u-key", type: MessageType.contactKey, chat: "02oldkey", content: "", timestamp: 2_000), false, nil),
            ],
            stampsContactAddedAt: false
        ))
        _ = try storage.apply(Storage.Commit(
            contacts: [(pubkey: "02live", ready: true)]
        ))
        try storage.backfillRestoredContactAddedAt()

        let added = try await storage.pool.read { db in
            try Dictionary(uniqueKeysWithValues: Row.fetchAll(db, sql: "SELECT pubkey, addedAt FROM contact").map {
                ($0["pubkey"] as String, $0["addedAt"] as Int64?)
            })
        }
        #expect(added["02active"] == .some(5_000))
        #expect(added["02oldkey"] == .some(2_000))
        #expect(added["02empty"] == .some(nil))
        #expect((added["02live"] ?? nil) != nil)

        let chats = try #require(try await first(storage.conversations())).map(\.chat)
        #expect(chats == ["02live", "02active", "02oldkey", "02empty"])
    }

    /// A message deleted for everyone stays empty whatever copy of it comes
    /// again (a history replay), stays out of search, and an attachment's
    /// body is handed back so its decrypted file can be removed.
    @Test func aDeletedMessageStaysDeletedWhenItsCopyComesAgain() async throws {
        let storage = try profile.storage()
        let note = Message.fixture(
            uuid: uuid(1), serverIndex: 1, body: #"{"content":"secret plan"}"#, content: "secret plan", timestamp: 1_000
        )
        var file = Message.fixture(
            uuid: uuid(2), serverIndex: 2, type: MessageType.attachment, body: #"{"mediaToken":"tok"}"#, content: nil,
            timestamp: 2_000
        )
        file.mediaType = "image/png"
        func delete(_ n: Int, of target: Int) -> (Message, Bool, String?) {
            (Message.fixture(uuid: uuid(n), serverIndex: Int64(n), type: MessageType.delete, content: "",
                             timestamp: Int64(n) * 1_000, replyUUID: uuid(target)), false, nil)
        }
        _ = try storage.apply(Storage.Commit(contacts: [(dm, true)], messages: [(note, false, nil), (file, false, nil)]))
        let applied = try storage.apply(Storage.Commit(messages: [delete(3, of: 1), delete(4, of: 2)]))
        #expect(applied.purged == [#"{"mediaToken":"tok"}"#])

        _ = try storage.apply(Storage.Commit(messages: [(note, false, nil), (file, false, nil)]))
        let text = try #require(try storage.message(uuid: uuid(1), in: dm))
        #expect(text.deleted && text.content == nil && text.body == nil)
        let image = try #require(try storage.message(uuid: uuid(2), in: dm))
        #expect(image.deleted && image.body == nil && image.mediaType == nil)
        #expect(try await storage.searchMessages(MessageQuery("secret"), in: dm, limit: 10).isEmpty)
    }

    @Test func timelineFirstEmission() async throws {
        let storage = try profile.storage()
        _ = try storage.apply(Storage.Commit(messages: [
            (.fixture(uuid: "u2", chat: "02aa", content: "second", timestamp: 2_000), false, nil),
            (.fixture(uuid: "u1", chat: "02aa", content: "first", timestamp: 1_000), false, nil),
            (.fixture(uuid: "u3", chat: "02bb", content: "other chat", timestamp: 1_500), false, nil),
            (.fixture(uuid: "u4", type: MessageType.contactKeyRecord, chat: "02aa", content: "record", timestamp: 1_200), false, nil),
        ]))
        let messages = try #require(try await first(storage.timeline(in: "02aa"))).messages
        #expect(messages.map(\.content) == ["first", "second"])
    }

    // MARK: Messages with no words

    private func noWords(_ uuid: String) throws -> Bool? {
        try rows(profile, "SELECT noWords FROM message WHERE uuid = '\(uuid)'").first?["noWords"]
    }

    /// Stored with the message, filled in by a later copy that brings the
    /// content, and kept through a delete: what was not news stays so.
    @Test func noWordsGoesWithTheContentKept() async throws {
        let storage = try profile.storage()
        _ = try storage.apply(Storage.Commit(contacts: [(pubkey: dm, ready: true)], messages: [
            (.fixture(uuid: "u1", content: nil), false, nil),
            (.fixture(uuid: "u2", serverIndex: 2, content: " \u{200B}"), false, nil),
            (.fixture(uuid: "u3", content: "hi"), false, nil),
        ]))
        #expect(try [noWords("u1"), noWords("u2"), noWords("u3")] == [true, true, false])
        _ = try storage.apply(Storage.Commit(messages: [
            (.fixture(uuid: "u1", content: "late"), false, nil),
            (.fixture(uuid: "u3", content: ""), false, nil),
        ]))
        #expect(try [noWords("u1"), noWords("u3")] == [false, false])
        _ = try storage.apply(Storage.Commit(messages: [
            (.fixture(uuid: "d1", serverIndex: 9, type: MessageType.delete, content: "", replyUUID: "u2"), false, nil),
        ]))
        #expect(try rows(profile, "SELECT deleted FROM message WHERE uuid = 'u2'").first?["deleted"] == true)
        #expect(try noWords("u2") == true)
        let states = try #require(try await first(storage.readStates()))
        #expect(states[dm]?.unread ?? 0 == 0)
    }

    /// Unread counts, Mark as unread and the sidebar's preview pass over
    /// messages with no words.
    @Test func messagesWithNoWordsAreNotUnreadOrPreviewed() async throws {
        let storage = try profile.storage()
        _ = try storage.apply(Storage.Commit(
            contacts: [(pubkey: dm, ready: true)],
            messages: [
                (.fixture(uuid: "u1", serverIndex: 1, content: "words", timestamp: 1_000), false, nil),
                (.fixture(uuid: "u2", serverIndex: 2, content: " ", timestamp: 2_000), false, nil),
                (.fixture(uuid: "u3", serverIndex: 3, type: MessageType.call, content: "\u{FEFF}", timestamp: 3_000), false, nil),
            ]
        ))
        let states = try #require(try await first(storage.readStates()))
        #expect(states[dm]?.unread == 1)
        #expect(try storage.newestIncomingIndex(in: dm) == 1)
        let conversations = try #require(try await first(storage.conversations()))
        #expect(conversations.first?.lastContent == "words")
        #expect(conversations.first?.lastTimestamp == 1_000)
    }

    /// Any boost ends a row's preview (Tom, 2026-11-17): someone's on our
    /// message, someone's on another's, and ours. Every boost from others is
    /// unread (ours never is), and a deleted boost never previews.
    @Test func anyBoostEndsThePreview() async throws {
        let storage = try profile.storage()
        func boost(_ n: Int, on parent: Int, fromMe: Bool = false, chat: String = dm) -> Message {
            Message.fixture(
                uuid: uuid(n), serverIndex: Int64(n), type: MessageType.boost, chat: chat, fromMe: fromMe,
                sender: sender(alias: "Paul"), content: "", msat: fromMe ? nil : 5_000,
                timestamp: Int64(n) * 1_000, replyUUID: uuid(parent), amountMsat: 5_000)
        }
        func preview() async throws -> Conversation {
            try #require(try await first(storage.conversations())?.first { $0.chat == dm })
        }
        func unread() async throws -> Int? { try #require(try await first(storage.readStates()))[dm]?.unread }
        _ = try storage.apply(Storage.Commit(
            contacts: [(dm, true), ("02bb", true)],
            messages: [
                (.fixture(uuid: uuid(1), serverIndex: 1, fromMe: true, content: "mine", timestamp: 1_000), false, nil),
                (.fixture(uuid: uuid(2), serverIndex: 2, content: "theirs", timestamp: 2_000), false, nil),
            ]
        ))

        // Their boost on theirs: the row's last message, said as "a message", and unread too.
        _ = try storage.apply(Storage.Commit(messages: [(boost(3, on: 2), false, nil)]))
        var row = try await preview()
        #expect(row.lastType == MessageType.boost && row.lastTimestamp == 3_000)
        #expect(row.previewLine == "Paul boosted a message: 5 sats")
        #expect(try await unread() == 2) // "theirs" and the boost on it

        // Their boost on ours: "your message", and unread.
        _ = try storage.apply(Storage.Commit(messages: [(boost(4, on: 1), false, nil)]))
        row = try await preview()
        #expect(row.lastType == MessageType.boost && row.lastMsat == 5_000 && row.lastTimestamp == 4_000)
        #expect(row.previewLine == "Paul boosted your message: 5 sats")
        #expect(try await unread() == 3) // and the boost on ours

        // Ours, on theirs or ours: "You boosted a message", never unread.
        _ = try storage.apply(Storage.Commit(messages: [(boost(5, on: 2, fromMe: true), false, nil)]))
        row = try await preview()
        #expect(row.previewLine == "You boosted a message: 5 sats")
        #expect(try await unread() == 3) // ours adds none

        // A deleted boost never previews: the row keeps the one before it. A
        // write never stores `deleted` (a delete message only empties text and
        // attachments), so the column is set as the other tests do.
        _ = try storage.apply(Storage.Commit(messages: [(boost(6, on: 1), false, nil)]))
        row = try await preview()
        #expect(row.lastTimestamp == 6_000)
        try await storage.pool.write { db in
            try db.execute(sql: "UPDATE message SET deleted = 1 WHERE uuid = ?", arguments: [uuid(6)])
        }
        row = try await preview()
        #expect(row.lastTimestamp == 5_000 && row.previewLine == "You boosted a message: 5 sats")
    }

    /// The badge counts every boost from others, on any message; our own none.
    @Test func everyBoostFromOthersIsUnread() async throws {
        let storage = try profile.storage()
        func boost(_ n: Int, on parent: Int, fromMe: Bool = false) -> Message {
            Message.fixture(
                uuid: uuid(n), serverIndex: Int64(n), type: MessageType.boost, fromMe: fromMe, content: "",
                msat: fromMe ? nil : 1_000, timestamp: Int64(n) * 1_000, replyUUID: uuid(parent), amountMsat: 1_000)
        }
        _ = try storage.apply(Storage.Commit(
            contacts: [(dm, true)],
            messages: [
                (.fixture(uuid: uuid(1), serverIndex: 1, fromMe: true, content: "mine", timestamp: 1_000), false, nil),
                (.fixture(uuid: uuid(2), serverIndex: 2, content: "theirs", timestamp: 2_000), false, nil),
            ],
            reads: [dm: 2]
        ))
        func unread() async throws -> Int? { try #require(try await first(storage.readStates()))[dm]?.unread }
        #expect(try await unread() == 0)
        _ = try storage.apply(Storage.Commit(messages: [(boost(3, on: 2), false, nil)]))
        #expect(try await unread() == 1) // on their message
        _ = try storage.apply(Storage.Commit(messages: [(boost(4, on: 1), false, nil)]))
        #expect(try await unread() == 2) // on ours
        _ = try storage.apply(Storage.Commit(messages: [(boost(5, on: 1, fromMe: true), false, nil)]))
        #expect(try await unread() == 2) // our own never
    }

    /// A boost moves its chat up the sidebar like a message, even one on a
    /// message of someone else's, and the other chat stays below it.
    @Test func aBoostMovesItsConversationUp() async throws {
        let storage = try profile.storage()
        _ = try storage.apply(Storage.Commit(
            contacts: [(dm, true), ("02bb", true)],
            messages: [
                (.fixture(uuid: uuid(1), serverIndex: 1, content: "first", timestamp: 1_000), false, nil),
                (.fixture(uuid: uuid(2), serverIndex: 2, chat: "02bb", content: "second", timestamp: 2_000), false, nil),
                (.fixture(uuid: uuid(3), serverIndex: 3, type: MessageType.boost, fromMe: true, content: "",
                          timestamp: 3_000, replyUUID: uuid(99), amountMsat: 1_000), false, nil),
            ]
        ))
        let rows = try #require(try await first(storage.conversations()))
        #expect(rows.map(\.chat) == [dm, "02bb"])
        #expect(rows.first?.previewLine == "You boosted a message: 1 sat")
    }

    /// A newly created tribe with no messages yet sorts by `createdAt` above
    /// older chats, and no-message chats sort case-insensitively by alias.
    @Test func newTribeSortsAtTopAndNoMessageTailIsCaseInsensitive() async throws {
        let storage = try profile.storage()
        let newTribe = "02newtribe"
        let oldTribe = "02oldtribe"
        _ = try storage.apply(Storage.Commit(
            contacts: [(dm, true), ("02andy", true), ("02zope", true), ("02untreu", true)],
            messages: [
                (.fixture(uuid: uuid(1), serverIndex: 1, content: "earlier", timestamp: 2_000), false, nil),
            ],
            tribes: [
                Tribe(pubkey: newTribe, name: "stakwork tasks", isOwner: true, createdAt: 5_000),
                Tribe(pubkey: oldTribe, name: "stakwork archive", isOwner: true),
            ]
        ))
        try storage.upsertContact(pubkey: dm, alias: "Active")
        try storage.upsertContact(pubkey: "02andy", alias: "Andy")
        try storage.upsertContact(pubkey: "02zope", alias: "Zopedope")
        try storage.upsertContact(pubkey: "02untreu", alias: "untreu")
        // Contacts are stamped `addedAt` when stored; clear it so these sit in the unplaced, alphabetical tail.
        try await storage.pool.write { db in try db.execute(sql: "UPDATE contact SET addedAt = NULL WHERE pubkey != ?", arguments: [dm]) }

        let rows = try #require(try await first(storage.conversations()))
        #expect(rows.map(\.chat) == [newTribe, dm, "02andy", oldTribe, "02untreu", "02zope"])
        #expect(rows[0].lastTimestamp == nil)  // createdAt only places it; never shown as a time
        #expect(rows[0].previewLine == nil)
        #expect(rows[0].dateLabel() == nil)
    }

    /// A tribe join request bumps the tribe to the top of the chat list with
    /// its timestamp and preview line; a deleted one does not preview.
    @Test func aTribeJoinRequestMovesItsConversationUp() async throws {
        let storage = try profile.storage()
        let tribe = "02tribe"
        _ = try storage.apply(Storage.Commit(
            contacts: [(dm, true)],
            messages: [
                (.fixture(uuid: uuid(1), serverIndex: 1, content: "older", timestamp: 2_000), false, nil),
                (.fixture(uuid: uuid(2), serverIndex: 2, type: MessageType.memberRequest, chat: tribe, fromMe: false,
                          sender: sender(alias: "Paul"), content: "", timestamp: 4_000), false, nil),
            ],
            tribes: [Tribe(pubkey: tribe, name: "stakwork tasks", isPrivate: true, isOwner: true)]
        ))
        let rows = try #require(try await first(storage.conversations()))
        #expect(rows.map(\.chat) == [tribe, dm])
        #expect(rows.first?.lastType == MessageType.memberRequest)
        #expect(rows.first?.lastTimestamp == 4_000)
        #expect(rows.first?.previewLine == "Paul wants to join")

        try await storage.pool.write { db in
            try db.execute(sql: "UPDATE message SET deleted = 1 WHERE uuid = ?", arguments: [uuid(2)])
        }
        let after = try #require(try await first(storage.conversations()))
        #expect(after.map(\.chat) == [dm, tribe])
    }

    // MARK: Profile lock

    @Test func secondWritableStorageIsRejected() throws {
        let storage = try profile.storage()
        #expect(throws: PeelError.self) { try profile.storage() }
        // A read-only Storage does not take the lock.
        _ = try profile.storage(readOnly: true)
        withExtendedLifetime(storage) {}
    }

    @Test func lockIsReleasedWhenStorageGoesAway() throws {
        do { _ = try profile.storage() }
        _ = try profile.storage()
    }
}
