import Foundation
import GRDB
import Testing
@testable import PeelCore
@testable import PeelTestSupport

struct SignalCoreTests {
    let profile = TempProfile()

    private let sphinxAlice = "02" + String(repeating: "a", count: 64)
    private let signalAlice = "signal:dm:11111111-2222-3333-4444-555555555555"
    private let signalBob = "signal:dm:aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
    private let signalGroup = "signal:group:Z3JvdXAtMTIzNA=="

    // MARK: - Helper

    private func firstValue<S: AsyncSequence>(_ sequence: S) async throws -> S.Element? {
        for try await value in sequence { return value }
        return nil
    }

    // MARK: - 1. Migrations (`v46`)

    @Test func v46MigratesExistingSphinxRowsAndCreatesContactLink() throws {
        let queue = try profile.queue()
        try Storage.migrator.migrate(queue, upTo: "v45")
        try queue.write { db in
            try db.execute(
                sql: "INSERT INTO contact (pubkey, alias, ready) VALUES (?, 'Alice', 1)",
                arguments: [sphinxAlice]
            )
            try db.execute(
                sql: "INSERT INTO message (uuid, serverIndex, type, chat, fromMe, content, timestamp) VALUES ('u1', 7, 0, ?, 0, 'hello', 1000)",
                arguments: [sphinxAlice]
            )
            try db.execute(
                sql: "INSERT INTO chatState (chat, lastRead, muteLevel, readPending) VALUES (?, 5, 0, 0)",
                arguments: [sphinxAlice]
            )
        }

        try Storage.migrator.migrate(queue)

        try queue.read { db in
            let contactTransport = try String.fetchOne(db, sql: "SELECT transport FROM contact WHERE pubkey = ?", arguments: [sphinxAlice])
            let msgTransport = try String.fetchOne(db, sql: "SELECT transport FROM message WHERE uuid = 'u1'")
            let stateTransport = try String.fetchOne(db, sql: "SELECT transport FROM chatState WHERE chat = ?", arguments: [sphinxAlice])
            #expect(contactTransport == "sphinx")
            #expect(msgTransport == "sphinx")
            #expect(stateTransport == "sphinx")

            let linkTable = try String.fetchOne(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'contact_link'")
            #expect(linkTable == "contact_link")
        }
        try queue.close()
    }

    // MARK: - 2. Strict Sphinx / Signal Isolation

    @Test func sphinxQueriesNeverSeeSignalRows() throws {
        let storage = try profile.storage()
        _ = try storage.apply(Storage.Commit(
            contacts: [(sphinxAlice, true)],
            messages: [(.fixture(uuid: uuid(1), serverIndex: 10, chat: sphinxAlice, fromMe: false, content: "sphinx hi", timestamp: 1_000), false, nil)]
        ))
        try storage.upsertContact(pubkey: sphinxAlice, alias: "Alice")

        // Insert Signal contact, Signal messages with higher seq/serverIndex, and Signal chatState.
        try storage.upsertSignalContact(chatId: signalBob, name: "Bob on Signal")
        _ = try storage.storeSignalMessage(
            seq: 9_999,
            chatId: signalBob,
            sender: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
            fromMe: false,
            timestamp: 2_000,
            text: "signal hi"
        )
        _ = try storage.storeSignalMessage(
            seq: 10_000,
            chatId: signalBob,
            sender: "me",
            fromMe: true,
            timestamp: 3_000,
            text: "signal reply"
        )
        // Even if someone manually marks a Signal chatState row as readPending = 1, pendingReads() must ignore it.
        try storage.pool.write { db in
            try db.execute(
                sql: "INSERT INTO chatState (chat, lastRead, readPending, transport) VALUES (?, 9999, 1, 'signal')",
                arguments: [signalBob]
            )
        }

        // Sphinx highestServerIndex must stay 10, never 10_000.
        #expect(try storage.highestServerIndex() == 10)
        #expect(try storage.highestServerIndex(in: signalBob) == nil)
        #expect(try storage.pendingReads().isEmpty)
        #expect(try storage.newestIncomingIndex(in: signalBob) == nil)
        // Sphinx unread count counts only Sphinx (1 from Alice), not Signal Bob.
        #expect(try storage.sphinxUnreadCount() == 1)
    }

    // MARK: - 3. Merged Contacts: Conversations, Unread Counts & Unified Timeline

    @Test func mergedContactFoldsSidebarPreviewUnreadCountsAndTimeline() async throws {
        let storage = try profile.storage()
        _ = try storage.apply(Storage.Commit(
            contacts: [(sphinxAlice, true)],
            messages: [
                (.fixture(uuid: uuid(1), serverIndex: 1, chat: sphinxAlice, fromMe: false, content: "sphinx msg 1", timestamp: 1_000), false, nil),
                (.fixture(uuid: uuid(2), serverIndex: 2, chat: sphinxAlice, fromMe: true, content: "sphinx reply", timestamp: 3_000), false, nil),
            ]
        ))
        try storage.upsertContact(pubkey: sphinxAlice, alias: "Alice")
        try storage.upsertSignalContact(chatId: signalAlice, name: "Alice Signal")
        try storage.upsertSignalContact(chatId: signalGroup, name: "Family Group")

        let sigMsg = try storage.storeSignalMessage(
            seq: 10,
            chatId: signalAlice,
            sender: "11111111-2222-3333-4444-555555555555",
            fromMe: false,
            timestamp: 2_000,
            text: "signal msg 2"
        )
        _ = try storage.storeSignalMessage(
            seq: 11,
            chatId: signalAlice,
            sender: "11111111-2222-3333-4444-555555555555",
            fromMe: false,
            timestamp: 4_000,
            text: "signal newest"
        )
        _ = try storage.storeSignalMessage(
            seq: 12,
            chatId: signalGroup,
            sender: "peer-1",
            fromMe: false,
            timestamp: 1_500,
            text: "group hello"
        )

        // Before merge: 3 conversations (sphinxAlice, signalAlice, signalGroup).
        let beforeMerge = try await firstValue(storage.conversations()) ?? []
        #expect(beforeMerge.count == 3)
        #expect(beforeMerge.first(where: { $0.chat == signalGroup })?.isSignalGroup == true)

        // Merge Alice Sphinx + Alice Signal.
        let link = try storage.linkContact(sphinxPubkey: sphinxAlice, signalChatId: signalAlice, defaultTransport: .lastUsed, updatedAt: 5_000)
        #expect(link.unifiedId == sphinxAlice)

        // After merge: standalone signalAlice is hidden; sphinxAlice carries linkedSignalChatId and newest Signal preview.
        let afterMerge = try await firstValue(storage.conversations()) ?? []
        #expect(afterMerge.count == 2)
        #expect(afterMerge.contains(where: { $0.chat == signalAlice }) == false)
        let mergedConv = try #require(afterMerge.first(where: { $0.chat == sphinxAlice }))
        #expect(mergedConv.isMerged)
        #expect(mergedConv.linkedSignalChatId == signalAlice)
        #expect(mergedConv.lastContent == "signal newest")
        #expect(mergedConv.lastTimestamp == 4_000)
        #expect(mergedConv.lastMessageTransport == .signal)

        // Unread counts combine Sphinx (1) + Signal (2) = 3.
        let reads = try await firstValue(storage.readStates()) ?? [:]
        #expect(reads[sphinxAlice]?.unread == 3)
        #expect(reads[signalGroup]?.unread == 1)

        // Mark Signal half read: unread drops to 1 (Sphinx only).
        let newlyRead = try storage.markSignalChatRead(chatId: signalAlice)
        #expect(newlyRead == [2_000, 4_000])
        let readsAfterSignalRead = try await firstValue(storage.readStates()) ?? [:]
        #expect(readsAfterSignalRead[sphinxAlice]?.unread == 1)

        // Unified timeline merges both transports chronologically: 1000 (sphinx), 2000 (signal), 3000 (sphinx), 4000 (signal).
        let timeline = try #require(try await firstValue(storage.timeline(in: sphinxAlice)))
        #expect(timeline.messages.map(\.content) == ["sphinx msg 1", "signal msg 2", "sphinx reply", "signal newest"])
        #expect(timeline.messages.map(\.messageTransport) == [.sphinx, .signal, .sphinx, .signal])
        #expect(timeline.messages[1].id == sigMsg.id)

        // Unmerge restores standalone Signal chat.
        try storage.unlinkContact(unifiedId: sphinxAlice, updatedAt: 6_000)
        let afterUnmerge = try await firstValue(storage.conversations()) ?? []
        #expect(afterUnmerge.count == 3)
        #expect(afterUnmerge.contains(where: { $0.chat == signalAlice }))
    }

    // MARK: - 4. TransportRouter

    @Test func transportRouterRespectsOverrideDefaultAndLastUsed() {
        let linkLastUsed = ContactLink(sphinxPubkey: sphinxAlice, signalChatId: signalAlice, defaultTransport: .lastUsed, updatedAt: 1)
        let linkSphinx = ContactLink(sphinxPubkey: sphinxAlice, signalChatId: signalAlice, defaultTransport: .sphinx, updatedAt: 1)
        let linkSignal = ContactLink(sphinxPubkey: sphinxAlice, signalChatId: signalAlice, defaultTransport: .signal, updatedAt: 1)

        // Unmerged chats route to their own transport.
        #expect(TransportRouter.resolve(chat: sphinxAlice, link: nil, messages: []) == .sphinx)
        #expect(TransportRouter.resolve(chat: signalAlice, link: nil, messages: []) == .signal)
        #expect(TransportRouter.resolve(chat: signalGroup, link: nil, messages: []) == .signal)

        // Explicit defaults.
        #expect(TransportRouter.resolve(chat: sphinxAlice, link: linkSphinx, messages: []) == .sphinx)
        #expect(TransportRouter.resolve(chat: sphinxAlice, link: linkSignal, messages: []) == .signal)

        // Composer override wins over defaultTransport and lastUsed.
        #expect(TransportRouter.resolve(chat: sphinxAlice, link: linkSphinx, messages: [], composerOverride: .signal) == .signal)
        #expect(TransportRouter.resolve(chat: sphinxAlice, link: linkSignal, messages: [], composerOverride: .sphinx) == .sphinx)

        // last_used with empty timeline falls back to Sphinx.
        #expect(TransportRouter.resolve(chat: sphinxAlice, link: linkLastUsed, messages: []) == .sphinx)

        // last_used inspects newest non-control, non-deleted message.
        var sphinxOld = Message.fixture(uuid: uuid(1), chat: sphinxAlice, content: "old", timestamp: 1_000)
        sphinxOld.transport = "sphinx"
        var signalMid = Message.fixture(uuid: uuid(2), chat: signalAlice, content: "mid", timestamp: 2_000)
        signalMid.transport = "signal"
        var deletedSphinxNew = Message.fixture(uuid: uuid(3), chat: sphinxAlice, content: nil, timestamp: 3_000)
        deletedSphinxNew.transport = "sphinx"
        deletedSphinxNew.deleted = true
        var controlSphinxNewer = Message.fixture(uuid: uuid(4), chat: sphinxAlice, content: nil, timestamp: 4_000)
        controlSphinxNewer.transport = "sphinx"
        controlSphinxNewer.isControl = true

        let messages = [sphinxOld, signalMid, deletedSphinxNew, controlSphinxNewer]
        #expect(TransportRouter.resolve(chat: sphinxAlice, link: linkLastUsed, messages: messages) == .signal)

        var sphinxNewest = Message.fixture(uuid: uuid(5), chat: sphinxAlice, content: "back on sphinx", timestamp: 5_000)
        sphinxNewest.transport = "sphinx"
        #expect(TransportRouter.resolve(chat: sphinxAlice, link: linkLastUsed, messages: messages + [sphinxNewest]) == .sphinx)

        // Target chat resolution.
        #expect(TransportRouter.targetChatId(for: sphinxAlice, link: linkLastUsed, transport: .sphinx) == sphinxAlice)
        #expect(TransportRouter.targetChatId(for: sphinxAlice, link: linkLastUsed, transport: .signal) == signalAlice)
    }

    // MARK: - 5. Preferences Sync Round-Trip (`peel.signal_links`)

    @Test func contactLinkSyncsAcrossDevicesViaPreferencesFile() throws {
        let profileA = try TempProfile()
        let profileB = try TempProfile()
        let deviceA = try profileA.storage()
        let deviceB = try profileB.storage()
        defer {
            _ = profileA
            _ = profileB
        }

        // Device A links Alice and sets defaultTransport = .signal.
        try deviceA.linkContact(sphinxPubkey: sphinxAlice, signalChatId: signalAlice, defaultTransport: .signal, updatedAt: 1_700_000_000_000)

        // Sync Device A -> file -> Device B.
        let mergeA = PreferencesFile().merged(with: try deviceA.preferenceRows(), keys: Preferences.synced)
        let syncedFile = try PreferencesFile(text: try mergeA.file.text)
        let mergeB = syncedFile.merged(with: try deviceB.preferenceRows(), keys: Preferences.synced)
        let appliedB = try deviceB.applyPreferences(mergeB.apply)
        #expect(appliedB == 1)

        let linkOnB = try #require(try deviceB.contactLink(for: sphinxAlice))
        #expect(linkOnB.signalChatId == signalAlice)
        #expect(linkOnB.defaultTransport == .signal)

        // Device B changes defaultTransport to .lastUsed at a newer timestamp -> syncs back to Device A.
        _ = try deviceB.setDefaultTransport(.lastUsed, for: sphinxAlice, updatedAt: 1_700_000_010_000)
        let mergeB2 = syncedFile.merged(with: try deviceB.preferenceRows(), keys: Preferences.synced)
        let syncedFile2 = try PreferencesFile(text: try mergeB2.file.text)
        let mergeA2 = syncedFile2.merged(with: try deviceA.preferenceRows(), keys: Preferences.synced)
        _ = try deviceA.applyPreferences(mergeA2.apply)
        #expect(try deviceA.contactLink(for: sphinxAlice)?.defaultTransport == .lastUsed)

        // Device A unlinks -> tombstone syncs to Device B and deletes contact_link.
        try deviceA.unlinkContact(unifiedId: sphinxAlice, updatedAt: 1_700_000_020_000)
        let mergeA3 = syncedFile2.merged(with: try deviceA.preferenceRows(), keys: Preferences.synced)
        let syncedFile3 = try PreferencesFile(text: try mergeA3.file.text)
        let mergeB3 = syncedFile3.merged(with: try deviceB.preferenceRows(), keys: Preferences.synced)
        _ = try deviceB.applyPreferences(mergeB3.apply)
        #expect(try deviceB.contactLink(for: sphinxAlice) == nil)
    }

    // MARK: - 6. FTS5 Search Across Both Transports

    @Test func searchMessagesCoversSphinxSignalMergedAndEdited() async throws {
        let storage = try profile.storage()
        _ = try storage.apply(Storage.Commit(
            contacts: [(sphinxAlice, true)],
            messages: [(.fixture(uuid: uuid(1), serverIndex: 1, chat: sphinxAlice, fromMe: false, content: "sphinx quantum coffee", timestamp: 1_000), false, nil)]
        ))
        try storage.upsertSignalContact(chatId: signalAlice, name: "Alice Signal")
        _ = try storage.storeSignalMessage(
            seq: 1,
            chatId: signalAlice,
            sender: "11111111-2222-3333-4444-555555555555",
            fromMe: false,
            timestamp: 2_000,
            text: "signal quantum espresso"
        )
        try storage.linkContact(sphinxPubkey: sphinxAlice, signalChatId: signalAlice)

        // Global search finds both transports.
        let globalHits = try await storage.searchMessages(MessageQuery("quantum"), in: nil, limit: 20)
        #expect(globalHits.count == 2)
        #expect(Set(globalHits.map(\.messageTransport)) == [.sphinx, .signal])

        // Scoped search on merged contact finds both transports.
        let mergedHits = try await storage.searchMessages(MessageQuery("quantum"), in: sphinxAlice, limit: 20)
        #expect(mergedHits.count == 2)

        // Editing Signal message refreshes FTS5 index.
        _ = try storage.applySignalEdit(chatId: signalAlice, targetTimestamp: 2_000, text: "signal matcha latte", editedAt: 2_500)
        let oldHits = try await storage.searchMessages(MessageQuery("espresso"), in: nil, limit: 20)
        #expect(oldHits.isEmpty)
        let newHits = try await storage.searchMessages(MessageQuery("matcha"), in: sphinxAlice, limit: 20)
        #expect(newHits.count == 1)
        #expect(newHits.first?.editedAt == 2_500)
    }

    // MARK: - 7. SignalRelayEndpoint Security & SignalEngine Actor

    @Test func relayEndpointEnforcesTLSOrLoopbackAndHidesToken() {
        #expect(SignalRelayEndpoint(baseURL: URL(string: "http://127.0.0.1:8095")!, token: "secret-tok") != nil)
        #expect(SignalRelayEndpoint(baseURL: URL(string: "https://home.example.com:8443")!, token: "secret-tok") != nil)
        #expect(SignalRelayEndpoint(baseURL: URL(string: "http://home.example.com:8095")!, token: "secret-tok") == nil)
        #expect(SignalRelayEndpoint(baseURL: URL(string: "https://home.example.com:8443")!, token: "   ") == nil)

        let endpoint = SignalRelayEndpoint(baseURL: URL(string: "https://home.example.com:8443")!, token: "super-secret-token")!
        #expect(!endpoint.description.contains("super-secret-token"))
        #expect(!String(reflecting: endpoint).contains("super-secret-token"))
    }

    @Test func signalEngineSyncsChatsCatchesUpAllFormatsAndHandlesActions() async throws {
        let storage = try profile.storage()
        let mock = MockSignalRelayTransport()
        await mock.seed(
            chats: [
                SignalChatSummary(id: signalAlice, kind: "dm", name: "Alice Signal", aci: "11111111-2222-3333-4444-555555555555"),
                SignalChatSummary(id: signalGroup, kind: "group", name: "Team Signal", groupId: "Z3JvdXAtMTIzNA=="),
            ],
            events: [
                SignalEvent(seq: 1, kind: "message", chatId: signalAlice, sender: "alice-aci", fromMe: false, timestamp: 10_000, text: "original text"),
                SignalEvent(
                    seq: 2, kind: "message", chatId: signalAlice, sender: "alice-aci", fromMe: false, timestamp: 11_000,
                    text: "replying to you", quote: SignalQuote(id: 10_000, author: "alice-aci", text: "original text")
                ),
                SignalEvent(
                    seq: 3, kind: "reaction", chatId: signalAlice, sender: "bob-aci", fromMe: false, timestamp: 12_000,
                    emoji: "🔥", targetAuthor: "alice-aci", targetTimestamp: 10_000, isRemove: false
                ),
                SignalEvent(
                    seq: 4, kind: "edit", chatId: signalAlice, sender: "alice-aci", fromMe: false, timestamp: 13_000,
                    text: "edited text", targetTimestamp: 10_000
                ),
                SignalEvent(
                    seq: 5, kind: "message", chatId: signalGroup, sender: "alice-aci", fromMe: false, timestamp: 14_000,
                    text: nil, sticker: SignalSticker(packId: "pack-1", stickerId: 7)
                ),
                SignalEvent(
                    seq: 6, kind: "message", chatId: signalAlice, sender: "alice-aci", fromMe: false, timestamp: 15_000,
                    text: "photo caption",
                    attachments: [SignalAttachmentRef(id: "att_12345678", mimeType: "image/jpeg", filename: "pic.jpg", size: 4)]
                ),
                SignalEvent(
                    seq: 7, kind: "delete", chatId: signalAlice, sender: "alice-aci", fromMe: false, timestamp: 16_000,
                    targetTimestamp: 11_000
                ),
            ],
            attachments: ["att_12345678": Data([0xFF, 0xD8, 0xFF, 0xE0])]
        )

        let engine = SignalEngine(storage: storage, client: mock)

        // Provisioning
        let uri = try await engine.startLink(deviceName: "Peel Test")
        #expect(uri.hasPrefix("sgnl://linkdevice"))
        let status = try await engine.refreshLinkStatus()
        #expect(status.linked == true)

        // Sync chats & catch up in small pages (limit: 3)
        let chats = try await engine.syncChats()
        #expect(chats.count == 2)
        let count = try await engine.catchUp(limit: 3)
        #expect(count == 7)
        #expect(try storage.signalCursor() == 7)

        // Verify stored timeline for signalAlice
        let timeline = try #require(try await firstValue(storage.timeline(in: signalAlice)))
        #expect(timeline.messages.count == 3)

        let editedMsg = timeline.messages[0]
        #expect(editedMsg.content == "edited text")
        #expect(editedMsg.editedAt == 13_000)
        #expect(editedMsg.signalReactions.map(\.emoji) == ["🔥"])

        let deletedMsg = timeline.messages[1]
        #expect(deletedMsg.deleted == true)
        #expect(deletedMsg.content == nil)
        #expect(deletedMsg.replyUUID == editedMsg.uuid)

        let attachmentMsg = timeline.messages[2]
        #expect(attachmentMsg.type == MessageType.attachment)
        #expect(attachmentMsg.mediaType == "image/jpeg")
        #expect(attachmentMsg.signalAttachments.first?.id == "att_12345678")

        // Download attachment caches locally and updates signalLocalPath
        let cachedURL = try await engine.downloadAttachment(id: "att_12345678", forMessageID: attachmentMsg.id)
        #expect(try Data(contentsOf: cachedURL) == Data([0xFF, 0xD8, 0xFF, 0xE0]))
        let attachmentMsgID = try #require(attachmentMsg.id)
        let reloadedAtt = try #require(try storage.message(id: attachmentMsgID))
        #expect(reloadedAtt.signalLocalPath == cachedURL.path)

        // Verify sticker in group
        let groupTimeline = try #require(try await firstValue(storage.timeline(in: signalGroup)))
        #expect(groupTimeline.messages.count == 1)
        #expect(groupTimeline.messages.first?.signalSticker == SignalSticker(packId: "pack-1", stickerId: 7))

        // Send text + upload attachment + markRead
        let sent = try await engine.sendText("hello from peel", in: signalAlice)
        #expect(sent.fromMe == true)
        #expect(sent.messageTransport == .signal)
        #expect(sent.content == "hello from peel")

        let sentMedia = try await engine.sendAttachment(
            data: Data("voice-bytes".utf8),
            mimeType: "audio/aac",
            filename: "voice.m4a",
            caption: nil,
            in: signalAlice
        )
        #expect(sentMedia.type == MessageType.attachment)
        #expect(sentMedia.signalLocalPath != nil)

        try await engine.markRead(chatId: signalAlice)
        let receipts = await mock.sentReceipts
        #expect(receipts.count == 1)
        #expect(receipts[0].chatId == signalAlice)
        #expect(receipts[0].type == "read")

        await engine.close()
    }
}

// MARK: - In-Memory Mock Relay Transport

private actor MockSignalRelayTransport: SignalRelayTransport {
    struct ReceiptCall: Sendable {
        var chatId: String
        var type: String
        var targetTimestamps: [Int64]
        var stop: Bool
    }

    private var chats: [SignalChatSummary] = []
    private var events: [SignalEvent] = []
    private var attachments: [String: Data] = [:]
    private var nextSeq: Int64 = 100
    var sentReceipts: [ReceiptCall] = []

    func seed(chats: [SignalChatSummary], events: [SignalEvent], attachments: [String: Data] = [:]) {
        self.chats = chats
        self.events = events
        self.attachments = attachments
        self.nextSeq = (events.map(\.seq).max() ?? 0) + 1
    }

    func startLink(deviceName: String?) async throws -> SignalLinkStart {
        SignalLinkStart(deviceLinkUri: "sgnl://linkdevice?uuid=test&pub_key=abc")
    }

    func linkStatus() async throws -> SignalLinkStatus {
        SignalLinkStatus(linked: true, account: "+15551234567", aci: "my-aci-uuid")
    }

    func unlink() async throws {}

    func listChats() async throws -> [SignalChatSummary] { chats }

    func fetchEvents(after seq: Int64, limit: Int) async throws -> SignalEventsPage {
        let filtered = events.filter { $0.seq > seq }
        let page = Array(filtered.prefix(limit))
        let hasMore = filtered.count > page.count
        let next = page.last?.seq ?? seq
        return SignalEventsPage(events: page, nextSeq: next, hasMore: hasMore)
    }

    func sendMessage(
        chatId: String,
        text: String?,
        quote: SignalQuote?,
        attachments attIds: [String],
        sticker: SignalSticker?
    ) async throws -> SignalActionResult {
        let seq = nextSeq
        nextSeq += 1
        let ts = 20_000 + seq
        let refs = attIds.map { id in
            SignalAttachmentRef(id: id, mimeType: "application/octet-stream", size: Int64(attachments[id]?.count ?? 0))
        }
        let ev = SignalEvent(
            seq: seq, kind: "message", chatId: chatId, sender: "my-aci-uuid", fromMe: true,
            timestamp: ts, text: text, quote: quote, attachments: refs, sticker: sticker
        )
        events.append(ev)
        return SignalActionResult(timestamp: ts, seq: seq, event: ev)
    }

    func sendReaction(
        chatId: String,
        emoji: String,
        targetAuthor: String,
        targetTimestamp: Int64,
        remove: Bool
    ) async throws -> SignalActionResult {
        let seq = nextSeq
        nextSeq += 1
        let ts = 20_000 + seq
        let ev = SignalEvent(
            seq: seq, kind: "reaction", chatId: chatId, sender: "my-aci-uuid", fromMe: true,
            timestamp: ts, emoji: emoji, targetAuthor: targetAuthor, targetTimestamp: targetTimestamp, isRemove: remove
        )
        events.append(ev)
        return SignalActionResult(timestamp: ts, seq: seq, event: ev)
    }

    func editMessage(chatId: String, targetTimestamp: Int64, text: String) async throws -> SignalActionResult {
        let seq = nextSeq
        nextSeq += 1
        let ts = 20_000 + seq
        let ev = SignalEvent(
            seq: seq, kind: "edit", chatId: chatId, sender: "my-aci-uuid", fromMe: true,
            timestamp: ts, text: text, targetTimestamp: targetTimestamp
        )
        events.append(ev)
        return SignalActionResult(timestamp: ts, seq: seq, event: ev)
    }

    func deleteMessage(chatId: String, targetTimestamp: Int64) async throws -> SignalActionResult {
        let seq = nextSeq
        nextSeq += 1
        let ts = 20_000 + seq
        let ev = SignalEvent(
            seq: seq, kind: "delete", chatId: chatId, sender: "my-aci-uuid", fromMe: true,
            timestamp: ts, targetTimestamp: targetTimestamp
        )
        events.append(ev)
        return SignalActionResult(timestamp: ts, seq: seq, event: ev)
    }

    func sendReceipt(chatId: String, type: String, targetTimestamps: [Int64], stop: Bool) async throws {
        sentReceipts.append(ReceiptCall(chatId: chatId, type: type, targetTimestamps: targetTimestamps, stop: stop))
    }

    func uploadAttachment(data: Data, mimeType: String, filename: String?) async throws -> SignalUploadedAttachment {
        let id = "att_upload_\(nextSeq)"
        attachments[id] = data
        return SignalUploadedAttachment(id: id, mimeType: mimeType, filename: filename, size: Int64(data.count), sha256: "deadbeef")
    }

    func downloadAttachment(id: String) async throws -> (data: Data, mimeType: String?, filename: String?) {
        guard let data = attachments[id] else { throw PeelError("missing attachment") }
        return (data, "application/octet-stream", nil)
    }

    func openStream(after seq: Int64) async throws -> AsyncThrowingStream<SignalStreamFrame, any Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.ready(lastSeq: seq, linked: true))
            continuation.finish()
        }
    }
}
