import Foundation
import Testing
@testable import PeelCore
@testable import PeelSignal
@testable import PeelTestSupport
@testable import PeelUI

/// Unit tests for Item 3 (Mac & iPhone Signal UI model layer in `PeelUI`):
/// - Signal logo visibility on Signal-only contacts and groups vs merged/Sphinx chats
/// - Merged-contact timeline ordering, run splitting across transports, and per-message Signal badges
/// - `last_used` default routing switching automatically as Sphinx vs Signal messages arrive
/// - Per-message composer override and hiding Sphinx-only controls on Signal
/// - QR-linking / unlink lifecycle and all-format MIME resolution
@MainActor
struct SignalUITests {
    private actor MockSignalRelay: SignalRelayTransport {
        var linked = false
        var account: String? = "+15550100"
        var aci: String? = "aci-alice-1"
        var deviceLinkUri = "sgnl://linkdevice?uuid=test-uuid&pub_key=test-key"
        var chats: [SignalChatSummary] = []
        var sentTexts: [(chatId: String, text: String?)] = []
        var unlinkedCount = 0

        func setLinked(_ value: Bool) { linked = value }

        func startLink(deviceName: String?) async throws -> SignalLinkStart {
            SignalLinkStart(deviceLinkUri: deviceLinkUri)
        }

        func linkStatus() async throws -> SignalLinkStatus {
            SignalLinkStatus(linked: linked, account: linked ? account : nil, aci: linked ? aci : nil, error: nil)
        }

        func unlink() async throws {
            linked = false
            unlinkedCount += 1
        }

        func listChats() async throws -> [SignalChatSummary] { chats }

        func fetchEvents(after seq: Int64, limit: Int) async throws -> SignalEventsPage {
            SignalEventsPage(events: [], nextSeq: seq, hasMore: false)
        }

        func sendMessage(
            chatId: String,
            text: String?,
            quote: SignalQuote?,
            attachments: [String],
            sticker: SignalSticker?
        ) async throws -> SignalActionResult {
            sentTexts.append((chatId, text))
            let ts: Int64 = 1_700_000_000_000
            let event = SignalEvent(
                seq: 1,
                receivedAt: ts,
                kind: "message",
                account: account,
                chatId: chatId,
                sender: aci,
                fromMe: true,
                timestamp: ts,
                text: text,
                quote: quote,
                attachments: nil,
                sticker: sticker
            )
            return SignalActionResult(timestamp: ts, seq: 1, event: event)
        }

        func sendReaction(
            chatId: String,
            emoji: String,
            targetAuthor: String,
            targetTimestamp: Int64,
            remove: Bool
        ) async throws -> SignalActionResult {
            let event = SignalEvent(
                seq: 2,
                receivedAt: targetTimestamp + 1,
                kind: "reaction",
                account: account,
                chatId: chatId,
                sender: aci,
                fromMe: true,
                timestamp: targetTimestamp + 1,
                emoji: emoji,
                targetAuthor: targetAuthor,
                targetTimestamp: targetTimestamp,
                isRemove: remove
            )
            return SignalActionResult(timestamp: targetTimestamp + 1, seq: 2, event: event)
        }

        func editMessage(chatId: String, targetTimestamp: Int64, text: String) async throws -> SignalActionResult {
            let event = SignalEvent(
                seq: 3,
                receivedAt: targetTimestamp + 2,
                kind: "edit",
                account: account,
                chatId: chatId,
                sender: aci,
                fromMe: true,
                timestamp: targetTimestamp + 2,
                text: text,
                targetTimestamp: targetTimestamp
            )
            return SignalActionResult(timestamp: targetTimestamp + 2, seq: 3, event: event)
        }

        func deleteMessage(chatId: String, targetTimestamp: Int64) async throws -> SignalActionResult {
            let event = SignalEvent(
                seq: 4,
                receivedAt: targetTimestamp + 3,
                kind: "delete",
                account: account,
                chatId: chatId,
                sender: aci,
                fromMe: true,
                timestamp: targetTimestamp + 3,
                targetTimestamp: targetTimestamp
            )
            return SignalActionResult(timestamp: targetTimestamp + 3, seq: 4, event: event)
        }

        func sendReceipt(chatId: String, type: String, targetTimestamps: [Int64], stop: Bool) async throws {}

        func uploadAttachment(data: Data, mimeType: String, filename: String?) async throws -> SignalUploadedAttachment {
            SignalUploadedAttachment(id: "att_test1234", mimeType: mimeType, filename: filename, size: Int64(data.count), sha256: "abc")
        }

        func downloadAttachment(id: String) async throws -> (data: Data, mimeType: String?, filename: String?) {
            (Data([0x01, 0x02]), "image/jpeg", "photo.jpg")
        }

        func openStream(after seq: Int64) async throws -> AsyncThrowingStream<SignalStreamFrame, any Error> {
            AsyncThrowingStream { continuation in
                continuation.finish()
            }
        }
    }

    private func makeMessage(
        id: Int64,
        chat: String,
        fromMe: Bool,
        timestamp: Int64,
        text: String,
        transport: MessageTransport,
        editedAt: Int64? = nil
    ) -> Message {
        var msg = Message.fixture(
            uuid: "msg-\(id)",
            serverIndex: id,
            chat: chat,
            fromMe: fromMe,
            content: text,
            timestamp: timestamp
        )
        msg.id = id
        msg.transport = transport.rawValue
        msg.editedAt = editedAt
        if transport == .signal {
            msg.signalTimestamp = timestamp
        }
        return msg
    }

    @Test func signalLogoVisibilityOnSignalContactsGroupsAndMergedChats() {
        let sphinxContact = Conversation(
            chat: keyG, alias: "Alice", photoURL: nil, isTribe: false,
            lastContent: "Hi", lastTimestamp: 1000, lastFromMe: false,
            transport: MessageTransport.sphinx.rawValue
        )
        let signalDM = Conversation(
            chat: SignalChatID.dm("aci-bob"), alias: "Bob", photoURL: nil, isTribe: false,
            lastContent: "Hey on Signal", lastTimestamp: 2000, lastFromMe: false,
            transport: MessageTransport.signal.rawValue
        )
        let signalGroup = Conversation(
            chat: SignalChatID.group("grp-123"), alias: "Family", photoURL: nil, isTribe: false,
            lastContent: "Dinner at 7", lastTimestamp: 3000, lastFromMe: false,
            transport: MessageTransport.signal.rawValue
        )
        let merged = Conversation(
            chat: keyG, alias: "Alice", photoURL: nil, isTribe: false,
            lastContent: "Via Signal", lastTimestamp: 4000, lastFromMe: false,
            transport: MessageTransport.sphinx.rawValue,
            linkedSignalChatId: SignalChatID.dm("aci-alice"),
            lastTransport: MessageTransport.signal.rawValue
        )

        #expect(!sphinxContact.isSignal && !sphinxContact.isSignalGroup && !sphinxContact.isMerged)
        #expect(signalDM.isSignal && !signalDM.isSignalGroup && !signalDM.isMerged)
        #expect(signalGroup.isSignal && signalGroup.isSignalGroup && !signalGroup.isMerged)
        #expect(!merged.isSignal && merged.isMerged && merged.lastMessageTransport == .signal)
    }

    @Test func mergedTimelineSplitsRunsAcrossTransportsAndDisablesBoostOnSignal() {
        let signalChat = SignalChatID.dm("aci-alice")
        let me = Sender(alias: "Me", hue: PersonHue(pubkey: "me", alias: "Me", inTribe: false), isMe: true)
        let them = Sender(alias: "Alice", hue: PersonHue(pubkey: keyG, alias: "Alice", inTribe: false))
        let people = ChatRow.People(me: me, contact: them)

        let m1 = makeMessage(id: 1, chat: keyG, fromMe: false, timestamp: 1_000, text: "Sphinx msg", transport: .sphinx)
        let m2 = makeMessage(id: 2, chat: signalChat, fromMe: false, timestamp: 2_000, text: "Signal msg", transport: .signal, editedAt: 2_500)
        let m3 = makeMessage(id: 3, chat: signalChat, fromMe: false, timestamp: 3_000, text: "Second Signal msg", transport: .signal)

        let rows = ChatRow.rows([m1, m2, m3], parents: [:], inTribe: false, people: people)
        #expect(rows.count == 3)

        // Transport switch from Sphinx -> Signal starts a new visual run even within 1 second from the same person.
        #expect(rows[0].startsRun && rows[0].endsRun)
        #expect(rows[1].startsRun && !rows[1].endsRun)
        #expect(!rows[2].startsRun)

        // Per-message Signal & edited indicators, and boosts disabled on Signal rows.
        #expect(!rows[0].isSignal)
        #expect(rows[1].isSignal && rows[1].isEdited)
        #expect(rows[2].isSignal && !rows[2].isEdited)
        #expect(!rows[1].canBoost)
        #expect(!rows[2].canBoost)
    }

    @Test func lastUsedRoutingSwitchesAutomaticallyAndRespectsComposerOverride() {
        let store = TransportStore()
        let signalChat = SignalChatID.dm("aci-alice")
        let link = ContactLink(sphinxPubkey: keyG, signalChatId: signalChat, defaultTransport: .lastUsed)
        store.contactLinks = [link]
        let composer = ComposerID.chat(keyG)

        let sphinxMsg = makeMessage(id: 1, chat: keyG, fromMe: false, timestamp: 1_000, text: "On Peel", transport: .sphinx)
        #expect(store.activeTransport(for: keyG, in: composer, messages: [sphinxMsg]) == .sphinx)

        // Newer Signal message arrives -> last_used automatically switches to Signal.
        let signalMsg = makeMessage(id: 2, chat: signalChat, fromMe: false, timestamp: 2_000, text: "On Signal", transport: .signal)
        #expect(store.activeTransport(for: keyG, in: composer, messages: [sphinxMsg, signalMsg]) == .signal)

        // Per-message composer override flips back to Sphinx until cleared.
        store.setComposerOverride(.sphinx, for: composer)
        #expect(store.activeTransport(for: keyG, in: composer, messages: [sphinxMsg, signalMsg]) == .sphinx)

        store.clearComposerOverride(for: composer)
        #expect(store.activeTransport(for: keyG, in: composer, messages: [sphinxMsg, signalMsg]) == .signal)

        // Explicit default transport overrides last_used.
        store.contactLinks = [ContactLink(sphinxPubkey: keyG, signalChatId: signalChat, defaultTransport: .sphinx)]
        #expect(store.activeTransport(for: keyG, in: composer, messages: [sphinxMsg, signalMsg]) == .sphinx)
    }

    @Test func mergeCandidateFilteringExcludesLinkedGroupsAndAgent() {
        let store = TransportStore()
        let linkedSignal = SignalChatID.dm("aci-linked")
        let freeSignal = SignalChatID.dm("aci-free")
        let signalGroup = SignalChatID.group("grp-1")
        let agentKey = "03agent"
        store.contactLinks = [ContactLink(sphinxPubkey: keyG, signalChatId: linkedSignal)]

        let conversations = [
            Conversation(chat: keyG, alias: "Alice", photoURL: nil, isTribe: false, lastContent: nil, lastTimestamp: nil, lastFromMe: nil, transport: "sphinx"),
            Conversation(chat: key2G, alias: "Carol", photoURL: nil, isTribe: false, lastContent: nil, lastTimestamp: nil, lastFromMe: nil, transport: "sphinx"),
            Conversation(chat: agentKey, alias: "Jamie", photoURL: nil, isTribe: false, lastContent: nil, lastTimestamp: nil, lastFromMe: nil, transport: "sphinx"),
            Conversation(chat: linkedSignal, alias: "Alice Signal", photoURL: nil, isTribe: false, lastContent: nil, lastTimestamp: nil, lastFromMe: nil, transport: "signal"),
            Conversation(chat: freeSignal, alias: "Bob Signal", photoURL: nil, isTribe: false, lastContent: nil, lastTimestamp: nil, lastFromMe: nil, transport: "signal"),
            Conversation(chat: signalGroup, alias: "Team", photoURL: nil, isTribe: false, lastContent: nil, lastTimestamp: nil, lastFromMe: nil, transport: "signal"),
        ]

        let linkedChats = Set(store.contactLinks.flatMap(\.chatIDs))
        let signalCandidates = conversations.filter { conversation in
            conversation.isSignal
                && !conversation.isSignalGroup
                && SignalChatID.isDM(conversation.chat)
                && !linkedChats.contains(conversation.chat)
        }
        #expect(signalCandidates.map(\.chat) == [freeSignal])

        let sphinxCandidates = conversations.filter { conversation in
            !conversation.isTribe
                && !conversation.isSignal
                && !conversation.isNostr
                && conversation.chat != agentKey
                && !linkedChats.contains(conversation.chat)
        }
        #expect(sphinxCandidates.map(\.chat) == [key2G])
    }

    @Test func qrLinkAndUnlinkLifecycleThroughSignalStore() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "signal-ui-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let storage = try Storage(directory: dir)
        let mock = MockSignalRelay()
        let store = SignalStore()

        store.connect(client: mock, source: .localMac(URL(string: "http://127.0.0.1:4199")!), storage: storage)
        #expect(store.source.isConnected)
        #expect(!store.isLinked)

        await store.startLinking(deviceName: "Peel Mac")
        #expect(store.linking)
        #expect(store.linkingURI == "sgnl://linkdevice?uuid=test-uuid&pub_key=test-key")

        await mock.setLinked(true)
        await store.refreshStatus()
        #expect(store.isLinked)
        #expect(store.status.account == "+15550100")
        #expect(!store.linking)
        #expect(store.linkingURI == nil)

        await store.unlink()
        #expect(!store.isLinked)
        #expect(await mock.unlinkedCount == 1)

        store.close()
        #expect(!store.source.isConnected)
    }

    @Test func allFormatSignalMimeTypesAndEditState() {
        #expect(AppModel.transportMimeType(for: URL(fileURLWithPath: "/tmp/photo.jpg")) == "image/jpeg")
        #expect(AppModel.transportMimeType(for: URL(fileURLWithPath: "/tmp/clip.mp4")) == "video/mp4")
        #expect(AppModel.transportMimeType(for: URL(fileURLWithPath: "/tmp/voice.m4a")) == "audio/mp4")
        #expect(AppModel.transportMimeType(for: URL(fileURLWithPath: "/tmp/report.pdf")) == "application/pdf")

        let store = TransportStore()
        let signalChat = SignalChatID.dm("aci-alice")
        let composer = ComposerID.chat(signalChat)
        let ownMsg = makeMessage(id: 10, chat: signalChat, fromMe: true, timestamp: 5_000, text: "Original", transport: .signal)
        let peerMsg = makeMessage(id: 11, chat: signalChat, fromMe: false, timestamp: 6_000, text: "From peer", transport: .signal)

        store.startEditing(peerMsg, in: composer)
        #expect(store.editingMessages[composer] == nil)

        store.startEditing(ownMsg, in: composer)
        #expect(store.editingMessages[composer]?.id == ownMsg.id)

        store.cancelEditing(in: composer)
        #expect(store.editingMessages[composer] == nil)
    }

    @Test func protocolRegistryDispatchesSignalPluginAndWipesOnRemove() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "signal-dispatch-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let storage = try Storage(directory: dir)
        let mock = MockSignalRelay()
        await mock.setLinked(true)
        let registry = ProtocolRegistry()
        await registry.register(descriptor: .signal) { SignalMessagingPlugin() }

        let signalChat = SignalChatID.dm("aci-bob")
        // Before activating: plugin is not instantiated.
        #expect(await registry.isActive(.signal) == false)
        #expect(await registry.activePlugin(for: .signal) == nil)

        // Activate via ProtocolRegistry and attach mock transport.
        let plugin = try await registry.activate(.signal, context: MessagingPluginContext(storage: storage)) as! SignalMessagingPlugin
        plugin.connect(client: mock, source: .localMac(URL(string: "http://127.0.0.1:4199")!))

        try await plugin.send(chat: signalChat, text: "hello via plugin", replyToMessage: nil)
        let sentTexts = await mock.sentTexts
        #expect(sentTexts.count == 1)
        #expect(sentTexts[0].chatId == signalChat)
        #expect(sentTexts[0].text == "hello via plugin")

        try await registry.deactivateAndWipe(.signal)
        #expect(await registry.isActive(.signal) == false)
        #expect(await mock.unlinkedCount == 1)
    }
}
