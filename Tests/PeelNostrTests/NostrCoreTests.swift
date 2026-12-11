import Foundation
import GRDB
import Testing
@testable import PeelCore
@testable import PeelNostr
@testable import PeelTestSupport

struct NostrCoreTests {
    let profile = TempProfile()

    private let sphinxAlice = "02" + String(repeating: "a", count: 64)
    private let signalAlice = "signal:dm:11111111-2222-3333-4444-555555555555"
    private let nostrAliceHex = String(repeating: "b", count: 64)
    private let nostrBobHex = String(repeating: "c", count: 64)
    private var nostrAlice: String { NostrChatID.dm(nostrAliceHex) }
    private var nostrBob: String { NostrChatID.dm(nostrBobHex) }
    private let nostrNip29 = NostrChatID.nip29(relayHost: "groups.example.com", groupId: "builders")

    private func firstValue<S: AsyncSequence>(_ sequence: S) async throws -> S.Element? {
        for try await value in sequence { return value }
        return nil
    }

    // MARK: - 1. Migration `v47` from `v46`

    @Test func v47MigratesV46ContactLinksLosslesslyAndAddsNostrEventId() throws {
        let queue = try profile.queue()
        try Storage.migrator.migrate(queue, upTo: "v46")
        try queue.write { db in
            try db.execute(
                sql: """
                    INSERT INTO contact_link (unifiedId, sphinxPubkey, signalChatId, defaultTransport, updatedAt)
                    VALUES (?, ?, ?, 'signal', 1700000000000)
                    """,
                arguments: [sphinxAlice, sphinxAlice, signalAlice]
            )
            try db.execute(
                sql: "INSERT INTO message (uuid, serverIndex, type, chat, fromMe, content, timestamp, transport) VALUES ('u-sphinx', 1, 0, ?, 0, 'hi', 1000, 'sphinx')",
                arguments: [sphinxAlice]
            )
        }

        try Storage.migrator.migrate(queue)

        try queue.read { db in
            let link = try ContactLink.fetchOne(db, key: sphinxAlice)
            #expect(link?.sphinxPubkey == sphinxAlice)
            #expect(link?.signalChatId == signalAlice)
            #expect(link?.nostrChatId == nil)
            #expect(link?.defaultTransport == .signal)
            #expect(link?.updatedAt == 1_700_000_000_000)

            let columns = try db.columns(in: "message").map(\.name)
            #expect(columns.contains("nostrEventId"))
        }

        // CHECK constraint rejects a contact_link with fewer than 2 endpoints.
        #expect(throws: Error.self) {
            try queue.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO contact_link (unifiedId, sphinxPubkey, signalChatId, nostrChatId, defaultTransport, updatedAt)
                        VALUES (?, ?, NULL, NULL, 'last_used', 1)
                        """,
                    arguments: [sphinxAlice + "x", sphinxAlice + "x"]
                )
            }
        }
        try queue.close()
    }

    // MARK: - 2. NostrChatID Parsing & Formatting

    @Test func nostrChatIDFormatsAndParsesAllKinds() {
        #expect(NostrChatID.isDM(nostrAlice))
        #expect(NostrChatID.isNostr(nostrAlice))
        #expect(!NostrChatID.isGroup(nostrAlice))
        #expect(NostrChatID.pubkey(from: nostrAlice) == nostrAliceHex)
        #expect(!NostrChatID.isDM("nostr:dm:not-hex"))

        let groupA = NostrChatID.privateGroup(participants: [nostrBobHex.uppercased(), nostrAliceHex])
        let groupB = NostrChatID.privateGroup(participants: [nostrAliceHex, nostrBobHex, nostrAliceHex])
        #expect(groupA != nil)
        #expect(groupA == groupB)
        #expect(groupA.map(NostrChatID.isPrivateGroup) == true)
        #expect(groupA.map(NostrChatID.isGroup) == true)

        #expect(nostrNip29 == "nostr:nip29:groups.example.com/builders")
        #expect(NostrChatID.isNip29(nostrNip29))
        #expect(NostrChatID.isGroup(nostrNip29))
        let parts = NostrChatID.nip29Parts(from: nostrNip29)
        #expect(parts?.relayHost == "groups.example.com")
        #expect(parts?.groupId == "builders")
        #expect(NostrChatID.nip29Parts(from: "nostr:nip29:host/bad/id") == nil)
    }

    // MARK: - 3. 2-Way & 3-Way Contact Merging

    @Test func twoWayAndThreeWayMergesFoldChatsAndCombineTimelines() async throws {
        let storage = try profile.storage()
        _ = try storage.apply(Storage.Commit(
            contacts: [(sphinxAlice, true)],
            messages: [(.fixture(uuid: uuid(1), serverIndex: 1, chat: sphinxAlice, fromMe: false, content: "from sphinx", timestamp: 1_000), false, nil)]
        ))
        try storage.upsertContact(pubkey: sphinxAlice, alias: "Alice")
        try storage.writeDatabase { db in
            try db.execute(
                sql: "INSERT INTO contact (pubkey, alias, ready, isNew, transport) VALUES (?, 'Alice Signal', 1, 0, 'signal')",
                arguments: [signalAlice]
            )
            try db.execute(
                sql: """
                    INSERT INTO message (uuid, serverIndex, type, chat, fromMe, content, timestamp, noWords, isControl, transport, signalTimestamp)
                    VALUES ('signal:test:2000', 1, ?, ?, 0, 'from signal', 2000, 0, 0, 'signal', 2000)
                    """,
                arguments: [MessageType.text, signalAlice]
            )
        }
        try storage.upsertNostrContact(chatId: nostrAlice, name: "Alice Nostr")
        _ = try storage.storeNostrMessage(
            seq: 1,
            chatId: nostrAlice,
            nostrEventId: String(repeating: "1", count: 64),
            senderPubkey: nostrAliceHex,
            fromMe: false,
            timestamp: 3_000,
            text: "from nostr"
        )

        // 2-way merge: Signal + Nostr (no Sphinx).
        let sigNostr = try storage.linkContact(signalChatId: signalAlice, nostrChatId: nostrAlice)
        #expect(sigNostr.unifiedId == signalAlice)
        let convsSigNostr = try #require(try await firstValue(storage.conversations()))
        #expect(convsSigNostr.contains { $0.chat == sphinxAlice })
        #expect(convsSigNostr.contains { $0.chat == signalAlice && $0.linkedNostrChatId == nostrAlice && $0.linkedSignalChatId == nil })
        #expect(!convsSigNostr.contains { $0.chat == nostrAlice })

        // Upgrade to 3-way merge: Sphinx + Signal + Nostr (displaces the Signal+Nostr link).
        let threeWay = try storage.linkContact(sphinxPubkey: sphinxAlice, signalChatId: signalAlice, nostrChatId: nostrAlice)
        #expect(threeWay.unifiedId == sphinxAlice)
        #expect(threeWay.linkedTransports == [.sphinx, .signal, .nostr])

        let convs3 = try #require(try await firstValue(storage.conversations()))
        #expect(convs3.count == 1)
        let merged = try #require(convs3.first)
        #expect(merged.chat == sphinxAlice)
        #expect(merged.linkedSignalChatId == signalAlice)
        #expect(merged.linkedNostrChatId == nostrAlice)
        #expect(merged.isMerged)
        #expect(merged.lastMessageTransport == .nostr)
        #expect(merged.lastContent == "from nostr")

        // Unified timeline includes all 3 messages in chronological order.
        let timeline = try #require(try await firstValue(storage.timeline(in: sphinxAlice)))
        #expect(timeline.messages.map(\.content) == ["from sphinx", "from signal", "from nostr"])
        #expect(timeline.messages.map(\.messageTransport) == [.sphinx, .signal, .nostr])

        // Combined unread count covers all 3 transports.
        let states = try #require(try await firstValue(storage.readStates()))
        #expect(states[sphinxAlice]?.unread == 3)

        // Sphinx-only unread count excludes Signal and Nostr.
        #expect(try storage.sphinxUnreadCount() == 1)
    }

    // MARK: - 4. TransportRouter Across 3 Transports & `last_used`

    @Test func transportRouterResolvesAllThreeTransportsAndValidatesLinkedEndpoints() {
        // Unmerged chats
        #expect(TransportRouter.resolve(chat: sphinxAlice, link: nil, latestMessageTransport: nil) == .sphinx)
        #expect(TransportRouter.resolve(chat: signalAlice, link: nil, latestMessageTransport: nil) == .signal)
        #expect(TransportRouter.resolve(chat: nostrAlice, link: nil, latestMessageTransport: nil) == .nostr)
        #expect(TransportRouter.resolve(chat: nostrNip29, link: nil, latestMessageTransport: nil) == .nostr)

        // 2-way Sphinx + Nostr link: composer override to unlinked .signal is ignored.
        let sphinxNostr = ContactLink(sphinxPubkey: sphinxAlice, nostrChatId: nostrAlice, defaultTransport: .lastUsed)
        #expect(TransportRouter.resolve(chat: sphinxAlice, link: sphinxNostr, latestMessageTransport: .nostr) == .nostr)
        #expect(TransportRouter.resolve(chat: sphinxAlice, link: sphinxNostr, latestMessageTransport: .signal) == .sphinx)
        #expect(TransportRouter.resolve(chat: sphinxAlice, link: sphinxNostr, latestMessageTransport: .nostr, composerOverride: .signal) == .nostr)
        #expect(TransportRouter.resolve(chat: sphinxAlice, link: sphinxNostr, latestMessageTransport: .sphinx, composerOverride: .nostr) == .nostr)

        // 2-way Signal + Nostr link (no Sphinx): empty history falls back to first linked (.signal).
        let signalNostr = ContactLink(signalChatId: signalAlice, nostrChatId: nostrAlice, defaultTransport: .lastUsed)
        #expect(TransportRouter.resolve(chat: signalAlice, link: signalNostr, latestMessageTransport: nil) == .signal)
        #expect(TransportRouter.resolve(chat: signalAlice, link: signalNostr, latestMessageTransport: .nostr) == .nostr)
        #expect(TransportRouter.targetChatId(for: signalAlice, link: signalNostr, transport: .nostr) == nostrAlice)

        // 3-way link with explicit defaultTransport = .nostr and composer override to .signal.
        let allThree = ContactLink(sphinxPubkey: sphinxAlice, signalChatId: signalAlice, nostrChatId: nostrAlice, defaultTransport: .nostr)
        #expect(TransportRouter.resolve(chat: sphinxAlice, link: allThree, latestMessageTransport: .sphinx) == .nostr)
        #expect(TransportRouter.resolve(chat: sphinxAlice, link: allThree, latestMessageTransport: .sphinx, composerOverride: .signal) == .signal)
        #expect(TransportRouter.targetChatId(for: sphinxAlice, link: allThree, transport: .nostr) == nostrAlice)
    }

    // MARK: - 5. Preferences Sync (`peel.contact_links` + Legacy `peel.signal_links`)

    @Test func contactLinksSyncRoundTripAndLegacySignalLinksCompatibility() throws {
        let profileA = TempProfile()
        let profileB = TempProfile()
        let deviceA = try profileA.storage()
        let deviceB = try profileB.storage()

        // 1. Device A creates a 3-way merge -> syncs via peel.contact_links to Device B.
        try deviceA.linkContact(
            sphinxPubkey: sphinxAlice,
            signalChatId: signalAlice,
            nostrChatId: nostrAlice,
            defaultTransport: .nostr,
            updatedAt: 1_700_000_000_000
        )
        let mergeA = PreferencesFile().merged(with: try deviceA.preferenceRows(), keys: Preferences.synced)
        let file1 = try PreferencesFile(text: try mergeA.file.text)
        let mergeB = file1.merged(with: try deviceB.preferenceRows(), keys: Preferences.synced)
        _ = try deviceB.applyPreferences(mergeB.apply)

        let linkOnB = try #require(try deviceB.contactLink(for: nostrAlice))
        #expect(linkOnB.unifiedId == sphinxAlice)
        #expect(linkOnB.signalChatId == signalAlice)
        #expect(linkOnB.nostrChatId == nostrAlice)
        #expect(linkOnB.defaultTransport == .nostr)

        // 2. Device B unlinks -> tombstone deletes link on Device A.
        try deviceB.unlinkContact(unifiedId: nostrAlice, updatedAt: 1_700_000_010_000)
        let mergeB2 = file1.merged(with: try deviceB.preferenceRows(), keys: Preferences.synced)
        let file2 = try PreferencesFile(text: try mergeB2.file.text)
        let mergeA2 = file2.merged(with: try deviceA.preferenceRows(), keys: Preferences.synced)
        _ = try deviceA.applyPreferences(mergeA2.apply)
        #expect(try deviceA.contactLink(for: sphinxAlice) == nil)

        // 3. Backward compatibility: a legacy `peel.signal_links` item from an older device
        //    materializes cleanly into `contact_link` on a fresh v47 device.
        let profileC = TempProfile()
        let deviceC = try profileC.storage()
        let legacyEntry = SyncedSignalLink.Entry(sphinxPubkey: sphinxAlice, signalChatId: signalAlice, defaultTransport: .signal)
        let legacyJSON = try Preference.signalLinks.write(.linked(legacyEntry)).text
        let legacyRow = PreferenceRow(key: Preferences.signalLinksKey, identifier: sphinxAlice, value: legacyJSON, updatedAt: 1_700_000_020)
        let legacyFile = try PreferencesFile(text: try PreferencesFile().merged(with: [legacyRow], keys: Preferences.synced).file.text)
        let mergeC = legacyFile.merged(with: try deviceC.preferenceRows(), keys: Preferences.synced)
        _ = try deviceC.applyPreferences(mergeC.apply)

        let migratedLink = try #require(try deviceC.contactLink(for: sphinxAlice))
        #expect(migratedLink.sphinxPubkey == sphinxAlice)
        #expect(migratedLink.signalChatId == signalAlice)
        #expect(migratedLink.nostrChatId == nil)
        #expect(migratedLink.defaultTransport == .signal)
    }

    // MARK: - 6. Strict Sphinx Isolation & Cross-Transport FTS5 Search

    @Test func sphinxIsolationAndCrossTransportSearch() async throws {
        let storage = try profile.storage()
        _ = try storage.apply(Storage.Commit(
            contacts: [(sphinxAlice, true)],
            messages: [(.fixture(uuid: uuid(1), serverIndex: 10, chat: sphinxAlice, fromMe: false, content: "sphinx aurora", timestamp: 1_000), false, nil)]
        ))
        try storage.upsertNostrContact(chatId: nostrAlice, name: "Alice Nostr")
        _ = try storage.storeNostrMessage(
            seq: 9_999,
            chatId: nostrAlice,
            nostrEventId: String(repeating: "2", count: 64),
            senderPubkey: nostrAliceHex,
            fromMe: false,
            timestamp: 2_000,
            text: "nostr nebula"
        )
        // Even if chatState has readPending = 1 on Nostr, pendingReads() must ignore it.
        let nostrAliceChat = nostrAlice
        try await storage.pool.write { db in
            try db.execute(
                sql: "INSERT INTO chatState (chat, lastRead, readPending, transport) VALUES (?, 9999, 1, 'nostr')",
                arguments: [nostrAliceChat]
            )
        }
        #expect(try storage.highestServerIndex() == 10)
        #expect(try storage.pendingReads().isEmpty)
        #expect(try storage.sphinxUnreadCount() == 1)

        // Merge Sphinx + Nostr and verify FTS5 search finds both under the unified chat.
        try storage.linkContact(sphinxPubkey: sphinxAlice, nostrChatId: nostrAlice)
        let nostrHits = try await storage.searchMessages(MessageQuery("nebula"), in: sphinxAlice, limit: 20)
        #expect(nostrHits.count == 1)
        #expect(nostrHits.first?.messageTransport == .nostr)
        let sphinxHits = try await storage.searchMessages(MessageQuery("aurora"), in: sphinxAlice, limit: 20)
        #expect(sphinxHits.count == 1)
        #expect(sphinxHits.first?.messageTransport == .sphinx)
    }

    // MARK: - 7. NostrRelayEndpoint Security & NostrEngine Actor

    @Test func nostrRelayEndpointEnforcesTLSOrLoopbackAndHidesToken() {
        #expect(NostrRelayEndpoint(baseURL: URL(string: "http://127.0.0.1:8096")!, token: "tok") != nil)
        #expect(NostrRelayEndpoint(baseURL: URL(string: "https://home.example.com:8443")!, token: "tok") != nil)
        #expect(NostrRelayEndpoint(baseURL: URL(string: "http://home.example.com:8096")!, token: "tok") == nil)
        #expect(NostrRelayEndpoint(baseURL: URL(string: "https://home.example.com:8443")!, token: " ") == nil)

        let endpoint = NostrRelayEndpoint(baseURL: URL(string: "https://home.example.com:8443")!, token: "secret-nostr-tok")!
        #expect(!endpoint.description.contains("secret-nostr-tok"))
        #expect(!String(reflecting: endpoint).contains("secret-nostr-tok"))
    }

    @Test func nostrEngineAuthSyncCatchUpMediaAndNip29Groups() async throws {
        let storage = try profile.storage()
        let mock = MockNostrRelayTransport()
        let ev1 = String(repeating: "a", count: 64)
        let ev2 = String(repeating: "b", count: 64)
        let ev3 = String(repeating: "c", count: 64)
        let ev4 = String(repeating: "d", count: 64)
        let ev5 = String(repeating: "e", count: 64)

        await mock.seed(
            chats: [
                NostrChatSummary(
                    chatId: nostrAlice,
                    kind: "dm",
                    pubkey: nostrAliceHex,
                    name: "Alice",
                    picture: "https://example.com/alice.png",
                    nip05: "alice@example.com"
                ),
            ],
            events: [
                NostrEvent(
                    seq: 1, type: "message", protocol: "nip17", chatId: nostrAlice, nostrEventId: ev1,
                    senderPubkey: nostrAliceHex, fromMe: false, timestamp: 10_000, text: "hello :wave:",
                    customEmojis: [NostrCustomEmoji(shortcode: "wave", url: "https://example.com/wave.png")]
                ),
                NostrEvent(
                    seq: 2, type: "message", protocol: "nip17", chatId: nostrAlice, nostrEventId: ev2,
                    senderPubkey: nostrAliceHex, fromMe: false, timestamp: 11_000, text: "reply text",
                    replyTo: ev1
                ),
                NostrEvent(
                    seq: 3, type: "reaction", protocol: "nip17", chatId: nostrAlice, nostrEventId: ev3,
                    senderPubkey: nostrBobHex, fromMe: false, timestamp: 12_000, targetEventId: ev1, emoji: "💜"
                ),
                NostrEvent(
                    seq: 4, type: "message", protocol: "nip17", chatId: nostrAlice, nostrEventId: ev4,
                    senderPubkey: nostrAliceHex, fromMe: false, timestamp: 13_000, text: "",
                    attachments: [SignalAttachmentRef(id: "nostr_att_01", url: "https://blossom.example/blob", mimeType: "image/png", filename: "shot.png", size: 4)]
                ),
                NostrEvent(
                    seq: 5, type: "delete", protocol: "nip17", chatId: nostrAlice, nostrEventId: ev5,
                    senderPubkey: nostrAliceHex, fromMe: false, timestamp: 14_000, targetEventId: ev2
                ),
            ],
            attachments: ["nostr_att_01": Data([0x89, 0x50, 0x4E, 0x47])],
            nip29Groups: [
                NostrNip29Group(
                    chatId: nostrNip29,
                    groupId: "builders",
                    relay: "wss://groups.example.com",
                    relayHost: "groups.example.com",
                    name: "Builders",
                    about: "NIP-29 test group"
                ),
            ]
        )

        let engine = NostrEngine(storage: storage, client: mock)

        // Auth & config
        let auth = try await engine.signInWithKey(generate: true)
        #expect(auth.connected == true)
        let qr = try await engine.startBunkerQR()
        #expect(qr.hasPrefix("nostrconnect://"))

        // Sync chats & catch up in pages of 2
        let chats = try await engine.syncChats()
        #expect(chats.count == 1)
        let processed = try await engine.catchUp(limit: 2)
        #expect(processed == 5)
        #expect(try storage.nostrCursor() == 5)

        // Verify stored timeline
        let timeline = try #require(try await firstValue(storage.timeline(in: nostrAlice)))
        #expect(timeline.messages.count == 3)

        let first = timeline.messages[0]
        #expect(first.nostrEventId == ev1)
        #expect(first.nostrCustomEmojis == [NostrCustomEmoji(shortcode: "wave", url: "https://example.com/wave.png")])
        #expect(first.signalReactions.map(\.emoji) == ["💜"])

        let deleted = timeline.messages[1]
        #expect(deleted.deleted == true)
        #expect(deleted.replyUUID == first.uuid)

        let media = timeline.messages[2]
        #expect(media.type == MessageType.attachment)
        #expect(media.signalAttachments.first?.id == "nostr_att_01")

        // Download attachment caches in nostr_media/ and updates signalLocalPath
        let cachedURL = try await engine.downloadAttachment(id: "nostr_att_01", forMessageID: media.id)
        #expect(cachedURL.path.contains("nostr_media"))
        #expect(try Data(contentsOf: cachedURL) == Data([0x89, 0x50, 0x4E, 0x47]))
        let mediaID = try #require(media.id)
        let reloadedMedia = try #require(try storage.message(id: mediaID))
        #expect(reloadedMedia.signalLocalPath == cachedURL.path)

        // NIP-29 list, join, send, leave
        let discovered = try await engine.listNip29Groups(relay: "wss://groups.example.com")
        #expect(discovered.count == 1)
        let joined = try await engine.joinNip29Group(relay: "wss://groups.example.com", groupId: "builders")
        #expect(joined.chatId == nostrNip29)

        let sent = try await engine.sendText("gm builders", in: nostrNip29)
        #expect(sent.fromMe == true)
        #expect(sent.messageTransport == .nostr)
        #expect(sent.content == "gm builders")

        try await engine.leaveNip29Group(chatId: nostrNip29)
        try await engine.markRead(chatId: nostrAlice)
        await engine.close()
    }
}

// MARK: - In-Memory Mock Nostr Relay Transport

private actor MockNostrRelayTransport: NostrRelayTransport {
    private var chats: [NostrChatSummary] = []
    private var events: [NostrEvent] = []
    private var attachments: [String: Data] = [:]
    private var nip29Groups: [NostrNip29Group] = []
    private var nextSeq: Int64 = 100
    private var connected = false
    private let myPubkey = String(repeating: "f", count: 64)

    func seed(
        chats: [NostrChatSummary],
        events: [NostrEvent],
        attachments: [String: Data] = [:],
        nip29Groups: [NostrNip29Group] = []
    ) {
        self.chats = chats
        self.events = events
        self.attachments = attachments
        self.nip29Groups = nip29Groups
        self.nextSeq = (events.map(\.seq).max() ?? 0) + 1
    }

    func authWithKey(nsec: String?, hex: String?, mnemonic: String?, generate: Bool) async throws -> NostrKeyAuthResult {
        connected = true
        return NostrKeyAuthResult(connected: true, pubkey: myPubkey, npub: "npub1mock", mode: "local")
    }

    func authWithBunker(uri: String?, startQr: Bool, relays: [String]?, name: String?) async throws -> NostrBunkerAuthResult {
        if startQr {
            return NostrBunkerAuthResult(connected: false, nostrConnectUri: "nostrconnect://mock?relay=wss://relay.example.com", mode: "nip46")
        }
        connected = true
        return NostrBunkerAuthResult(connected: true, pubkey: myPubkey, npub: "npub1mock", mode: "nip46")
    }

    func authStatus() async throws -> NostrAuthStatus {
        NostrAuthStatus(
            connected: connected,
            pubkey: connected ? myPubkey : nil,
            npub: connected ? "npub1mock" : nil,
            mode: connected ? "local" : nil,
            relays: ["wss://relay.example.com"],
            blossomServers: ["https://blossom.example.com"]
        )
    }

    func logout() async throws {
        connected = false
    }

    func updateConfig(relays: [String]?, blossomServers: [String]?) async throws -> NostrConfigResult {
        NostrConfigResult(relays: relays ?? [], blossomServers: blossomServers ?? [])
    }

    func listChats() async throws -> [NostrChatSummary] {
        chats
    }

    func fetchEvents(after seq: Int64, limit: Int) async throws -> NostrEventsPage {
        let filtered = events.filter { $0.seq > seq }
        let slice = Array(filtered.prefix(limit))
        let hasMore = filtered.count > slice.count
        let next = slice.last?.seq ?? seq
        return NostrEventsPage(events: slice, nextSeq: next, hasMore: hasMore)
    }

    func listNip29Groups(relay: String) async throws -> NostrNip29GroupList {
        NostrNip29GroupList(relay: relay, relayHost: NostrChatID.normalizeRelayHost(relay) ?? relay, groups: nip29Groups)
    }

    func joinNip29Group(relay: String, groupId: String, inviteCode: String?, name: String?) async throws -> NostrNip29JoinResult {
        let chatId = NostrChatID.nip29(relayHost: relay, groupId: groupId)
        let group = nip29Groups.first { $0.chatId == chatId } ?? NostrNip29Group(
            chatId: chatId,
            groupId: groupId,
            relay: relay,
            relayHost: NostrChatID.normalizeRelayHost(relay) ?? relay,
            name: name ?? groupId
        )
        return NostrNip29JoinResult(ok: true, chatId: chatId, group: group, eventId: String(repeating: "9", count: 64))
    }

    func leaveNip29Group(chatId: String) async throws -> NostrNip29LeaveResult {
        NostrNip29LeaveResult(ok: true, chatId: chatId, eventId: String(repeating: "8", count: 64))
    }

    func sendMessage(
        chatId: String?,
        participants: [String]?,
        subject: String?,
        text: String?,
        replyTo: String?,
        attachments: [String],
        customEmojis: [NostrCustomEmoji],
        legacyNip04Fallback: Bool
    ) async throws -> NostrSendResult {
        let seq = nextSeq
        nextSeq += 1
        let resolvedChat = chatId ?? ""
        let proto = NostrChatID.isNip29(resolvedChat) ? "nip29" : (legacyNip04Fallback ? "nip04" : "nip17")
        let evId = String(format: "%064x", seq)
        return NostrSendResult(ok: true, eventId: evId, chatId: resolvedChat, protocol: proto, seq: seq)
    }

    func sendReaction(chatId: String, targetEventId: String, emoji: String, targetPubkey: String?) async throws -> NostrActionResult {
        let seq = nextSeq
        nextSeq += 1
        return NostrActionResult(ok: true, eventId: String(format: "%064x", seq), seq: seq)
    }

    func deleteMessage(chatId: String, targetEventId: String) async throws -> NostrActionResult {
        let seq = nextSeq
        nextSeq += 1
        return NostrActionResult(ok: true, eventId: String(format: "%064x", seq), seq: seq)
    }

    func uploadAttachment(data: Data, mimeType: String, filename: String?) async throws -> NostrUploadedAttachment {
        let id = "nostr_up_\(nextSeq)"
        nextSeq += 1
        attachments[id] = data
        return NostrUploadedAttachment(
            id: id,
            url: "https://blossom.example.com/\(id)",
            mimeType: mimeType,
            size: Int64(data.count),
            sha256: String(repeating: "0", count: 64),
            filename: filename
        )
    }

    func downloadAttachment(id: String) async throws -> (data: Data, mimeType: String?, filename: String?) {
        guard let data = attachments[id] else { throw PeelError("not found") }
        return (data, "application/octet-stream", nil)
    }

    func openStream(after seq: Int64) async throws -> AsyncThrowingStream<NostrStreamFrame, any Error> {
        AsyncThrowingStream { continuation in
            continuation.finish()
        }
    }
}
