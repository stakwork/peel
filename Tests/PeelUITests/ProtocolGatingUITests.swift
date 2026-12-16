import Foundation
import Testing
@testable import PeelCore
@testable import PeelNostr
@testable import PeelSignal
@testable import PeelTestSupport
@testable import PeelUI

/// Unit tests for Item 3 (Mac & iPhone Profile "Messaging Protocols" catalog
/// and zero-clutter UI gating in `PeelUI`):
/// - Default zero-protocol state hides Signal/Nostr UI (Connections, Contact Details,
///   Composer transport pill), skips home-box connections, and keeps chat lists pure Sphinx
/// - Adding Signal and/or Nostr enables catalog state, Contact Details merge/default-app
///   controls, Composer transport pill, and full 2-way/3-way unified messaging
/// - Removing a protocol unlinks & wipes local protocol data (`d3 = b`), downgrades or
///   removes merged links, and restores pure-Sphinx zero-clutter gating
@MainActor
struct ProtocolGatingUITests {
    private actor SpyPlugin: MessagingPlugin {
        nonisolated let descriptor: MessagingPluginDescriptor
        private var storage: Storage?
        var activatedCount = 0
        var homeBoxConnectCount = 0
        var wipedCount = 0

        init(descriptor: MessagingPluginDescriptor) {
            self.descriptor = descriptor
        }

        func activate(context: MessagingPluginContext) async throws {
            storage = context.storage
            activatedCount += 1
        }

        func connectHomeBox(url: URL, token: String) async {
            homeBoxConnectCount += 1
        }

        func deactivateAndWipe() async throws {
            wipedCount += 1
            if let storage {
                _ = try storage.wipeTransportData(for: descriptor.id)
            }
        }
    }

    private func makeTempStorage() throws -> (Storage, URL) {
        let dir = FileManager.default.temporaryDirectory.appending(path: "protocol-gating-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (try Storage(directory: dir), dir)
    }

    private func makeMessage(
        id: Int64,
        chat: String,
        fromMe: Bool,
        timestamp: Int64,
        text: String,
        transport: MessageTransport
    ) -> Message {
        var msg = Message.fixture(
            uuid: "msg-\(id)",
            serverIndex: id,
            chat: chat,
            fromMe: fromMe,
            content: text,
            timestamp: timestamp
        )
        msg.transport = transport.rawValue
        return msg
    }

    @Test func defaultZeroProtocolStateIsPureSphinxWithZeroClutter() async throws {
        let (storage, dir) = try makeTempStorage()
        defer { try? FileManager.default.removeItem(at: dir) }

        let enabled = EnabledProtocols.empty
        #expect(TransportStore.protocolCatalog.map(\.id) == [.signal, .nostr])
        #expect(TransportStore.protocolsSummary(for: enabled) == "None")

        let sphinxKey = String(repeating: "a", count: 66)
        let signalChat = SignalChatID.dm("aci-alice")
        let nostrChat = NostrChatID.dm(String(repeating: "1", count: 64))
        let nip29Chat = NostrChatID.nip29(relayHost: "groups.example.com", groupId: "devs")
        let agentKey = String(repeating: "f", count: 66)

        let sphinxConv = Conversation(chat: sphinxKey, alias: "Alice", photoURL: nil, isTribe: false)
        let signalConv = Conversation(chat: signalChat, alias: "Alice Signal", photoURL: nil, isTribe: false)
        let nostrConv = Conversation(chat: nostrChat, alias: "Alice Nostr", photoURL: nil, isTribe: false)
        let nip29Conv = Conversation(chat: nip29Chat, alias: "Devs", photoURL: nil, isTribe: false, lastContent: nil, lastTimestamp: nil, lastFromMe: nil, transport: "nostr")
        let agentConv = Conversation(chat: agentKey, alias: "Jamie", photoURL: nil, isTribe: false)

        // Contact Details hides Merge / Default-app / NIP-29 controls for every chat when no protocols are enabled.
        #expect(!TransportStore.showsContactTransportControls(for: sphinxConv, enabled: enabled, agentChat: agentKey))
        #expect(!TransportStore.showsContactTransportControls(for: signalConv, enabled: enabled, agentChat: agentKey))
        #expect(!TransportStore.showsContactTransportControls(for: nostrConv, enabled: enabled, agentChat: agentKey))
        #expect(!TransportStore.showsContactTransportControls(for: nip29Conv, enabled: enabled, agentChat: agentKey))
        #expect(!TransportStore.showsContactTransportControls(for: agentConv, enabled: enabled, agentChat: agentKey))

        // Composer hides transport pill even if a stale link exists in memory.
        let store = TransportStore()
        store.contactLinks = [
            ContactLink(
                unifiedId: sphinxKey,
                sphinxPubkey: sphinxKey,
                signalChatId: signalChat,
                nostrChatId: nostrChat,
                defaultTransport: .lastUsed,
                updatedAt: 1
            )
        ]
        #expect(!store.showsComposerTransportPill(for: sphinxKey, enabled: enabled))
        #expect(!store.showsComposerTransportPill(for: signalChat, enabled: enabled))
        #expect(!store.showsComposerTransportPill(for: nostrChat, enabled: enabled))
        #expect(store.availableContactsToMerge(
            for: sphinxKey,
            conversations: [sphinxConv, signalConv, nostrConv],
            enabled: enabled,
            agentChat: agentKey
        ).isEmpty)

        // Lazy registry: zero plugins instantiated and zero home-box connections when disabled.
        let registry = ProtocolRegistry()
        let signalSpy = SpyPlugin(descriptor: .signal)
        let nostrSpy = SpyPlugin(descriptor: .nostr)
        await registry.register(descriptor: .signal) { signalSpy }
        await registry.register(descriptor: .nostr) { nostrSpy }

        try await registry.reconcile(enabled: enabled.protocolSet, context: MessagingPluginContext(storage: storage))
        #expect(await registry.isActive(.signal) == false)
        #expect(await registry.isActive(.nostr) == false)
        #expect(await signalSpy.activatedCount == 0)
        #expect(await nostrSpy.activatedCount == 0)
        #expect(await signalSpy.homeBoxConnectCount == 0)
        #expect(await nostrSpy.homeBoxConnectCount == 0)
    }

    @Test func addingSingleProtocolGatesOnlyThatProtocol() async throws {
        let (storage, dir) = try makeTempStorage()
        defer { try? FileManager.default.removeItem(at: dir) }

        let enabled = EnabledProtocols.empty.enabling(.signal)
        #expect(TransportStore.protocolsSummary(for: enabled) == "1")

        let sphinxKey = String(repeating: "a", count: 66)
        let signalChat = SignalChatID.dm("aci-bob")
        let signalGroup = SignalChatID.group("grp-team")
        let nostrChat = NostrChatID.dm(String(repeating: "2", count: 64))
        let nip29Chat = NostrChatID.nip29(relayHost: "groups.example.com", groupId: "devs")
        let agentKey = String(repeating: "f", count: 66)

        let sphinxConv = Conversation(chat: sphinxKey, alias: "Bob", photoURL: nil, isTribe: false)
        let signalConv = Conversation(chat: signalChat, alias: "Bob Signal", photoURL: nil, isTribe: false, lastContent: nil, lastTimestamp: nil, lastFromMe: nil, transport: "signal")
        let signalGroupConv = Conversation(chat: signalGroup, alias: "Team", photoURL: nil, isTribe: false, lastContent: nil, lastTimestamp: nil, lastFromMe: nil, transport: "signal")
        let nostrConv = Conversation(chat: nostrChat, alias: "Bob Nostr", photoURL: nil, isTribe: false, lastContent: nil, lastTimestamp: nil, lastFromMe: nil, transport: "nostr")
        let nip29Conv = Conversation(chat: nip29Chat, alias: "Devs", photoURL: nil, isTribe: false, lastContent: nil, lastTimestamp: nil, lastFromMe: nil, transport: "nostr")
        let tribeConv = Conversation(chat: String(repeating: "b", count: 66), alias: "Tribe", photoURL: nil, isTribe: true)
        let agentConv = Conversation(chat: agentKey, alias: "Jamie", photoURL: nil, isTribe: false)

        // Contact Details controls appear for 1:1 DMs, remain hidden for tribes, Signal groups, agent, and disabled NIP-29.
        #expect(TransportStore.showsContactTransportControls(for: sphinxConv, enabled: enabled, agentChat: agentKey))
        #expect(TransportStore.showsContactTransportControls(for: signalConv, enabled: enabled, agentChat: agentKey))
        #expect(!TransportStore.showsContactTransportControls(for: signalGroupConv, enabled: enabled, agentChat: agentKey))
        #expect(!TransportStore.showsContactTransportControls(for: tribeConv, enabled: enabled, agentChat: agentKey))
        #expect(!TransportStore.showsContactTransportControls(for: agentConv, enabled: enabled, agentChat: agentKey))
        #expect(!TransportStore.showsContactTransportControls(for: nip29Conv, enabled: enabled, agentChat: agentKey))

        let store = TransportStore()
        // Unmerged Sphinx DM still has no composer pill; Signal-only DM shows it; Nostr-only DM stays hidden.
        #expect(!store.showsComposerTransportPill(for: sphinxKey, enabled: enabled))
        #expect(store.showsComposerTransportPill(for: signalChat, enabled: enabled))
        #expect(!store.showsComposerTransportPill(for: nostrChat, enabled: enabled))

        // Merge candidates only include enabled transports (Signal, not Nostr).
        let candidates = store.availableContactsToMerge(
            for: sphinxKey,
            conversations: [sphinxConv, signalConv, nostrConv, signalGroupConv, tribeConv, agentConv],
            enabled: enabled,
            agentChat: agentKey
        )
        #expect(candidates.map(\.chat) == [signalChat])

        // Only Signal is instantiated in ProtocolRegistry; Nostr stays unloaded.
        let registry = ProtocolRegistry()
        let signalSpy = SpyPlugin(descriptor: .signal)
        let nostrSpy = SpyPlugin(descriptor: .nostr)
        await registry.register(descriptor: .signal) { signalSpy }
        await registry.register(descriptor: .nostr) { nostrSpy }

        try await registry.reconcile(enabled: enabled.protocolSet, context: MessagingPluginContext(storage: storage))
        #expect(await registry.isActive(.signal) == true)
        #expect(await registry.isActive(.nostr) == false)
        #expect(await signalSpy.activatedCount == 1)
        #expect(await nostrSpy.activatedCount == 0)
    }

    @Test func enablingBothProtocolsSupportsFullUnifiedMessagingAndRemovingWipesCleanly() async throws {
        let (storage, dir) = try makeTempStorage()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sphinxKey = String(repeating: "c", count: 66)
        let signalChat = SignalChatID.dm("aci-carol")
        let nostrChat = NostrChatID.dm(String(repeating: "3", count: 64))
        let nip29Chat = NostrChatID.nip29(relayHost: "groups.example.com", groupId: "core")

        // Seed contacts across all 3 transports in Storage.
        try storage.upsertContact(pubkey: sphinxKey, alias: "Carol")
        try storage.upsertSignalContact(chatId: signalChat, name: "Carol Signal")
        try storage.upsertNostrContact(chatId: nostrChat, name: "Carol Nostr")
        let link = try storage.linkContact(
            sphinxPubkey: sphinxKey,
            signalChatId: signalChat,
            nostrChatId: nostrChat,
            defaultTransport: .lastUsed
        )

        // Enable both Signal and Nostr.
        let both = EnabledProtocols.empty.enabling(.signal).enabling(.nostr)
        #expect(TransportStore.protocolsSummary(for: both) == "2")

        let registry = ProtocolRegistry()
        let signalSpy = SpyPlugin(descriptor: .signal)
        let nostrSpy = SpyPlugin(descriptor: .nostr)
        await registry.register(descriptor: .signal) { signalSpy }
        await registry.register(descriptor: .nostr) { nostrSpy }
        try await registry.reconcile(enabled: both.protocolSet, context: MessagingPluginContext(storage: storage))
        #expect(await registry.isActive(.signal) == true)
        #expect(await registry.isActive(.nostr) == true)

        // Full 3-way unified messaging: composer pill, default app choices, last-used routing, per-message override, NIP-29 controls.
        let store = TransportStore()
        store.contactLinks = [link]
        let composer = ComposerID.chat(sphinxKey)
        #expect(store.showsComposerTransportPill(for: sphinxKey, enabled: both))
        #expect(TransportStore.availableDefaultTransports(for: link, enabled: both) == [.sphinx, .nostr, .signal, .lastUsed])

        let messages = [
            makeMessage(id: 1, chat: sphinxKey, fromMe: false, timestamp: 1_000, text: "hi on sphinx", transport: .sphinx),
            makeMessage(id: 2, chat: signalChat, fromMe: false, timestamp: 2_000, text: "hi on signal", transport: .signal),
            makeMessage(id: 3, chat: nostrChat, fromMe: false, timestamp: 3_000, text: "hi on nostr", transport: .nostr),
        ]
        #expect(store.activeTransport(for: sphinxKey, in: composer, messages: messages) == .nostr)
        store.setComposerOverride(.signal, for: composer)
        #expect(store.activeTransport(for: sphinxKey, in: composer, messages: messages) == .signal)
        store.clearComposerOverride(for: composer)
        #expect(store.activeTransport(for: sphinxKey, in: composer, messages: messages) == .nostr)

        let nip29Conv = Conversation(chat: nip29Chat, alias: "Core", photoURL: nil, isTribe: false, lastContent: nil, lastTimestamp: nil, lastFromMe: nil, transport: "nostr")
        #expect(TransportStore.showsContactTransportControls(for: nip29Conv, enabled: both, agentChat: nil))

        // Remove Signal (d3 = b): unlinks & wipes Signal data, downgrades 3-way link to 2-way Sphinx + Nostr.
        let nostrOnly = both.disabling(.signal)
        try await registry.deactivateAndWipe(.signal)
        #expect(await signalSpy.wipedCount == 1)
        #expect(await registry.isActive(.signal) == false)
        #expect(await registry.isActive(.nostr) == true)
        #expect(TransportStore.protocolsSummary(for: nostrOnly) == "1")

        let downgradedLinks = try storage.contactLinks()
        #expect(downgradedLinks.count == 1)
        #expect(downgradedLinks[0].sphinxPubkey == sphinxKey)
        #expect(downgradedLinks[0].nostrChatId == nostrChat)
        #expect(downgradedLinks[0].signalChatId == nil)
        store.contactLinks = downgradedLinks
        #expect(TransportStore.availableDefaultTransports(for: downgradedLinks[0], enabled: nostrOnly) == [.sphinx, .nostr, .lastUsed])
        #expect(store.showsComposerTransportPill(for: sphinxKey, enabled: nostrOnly))

        // Remove Nostr as well: wipes Nostr data, removes remaining link, restores pure Sphinx zero-clutter state.
        let none = nostrOnly.disabling(.nostr)
        try await registry.deactivateAndWipe(.nostr)
        #expect(await nostrSpy.wipedCount == 1)
        #expect(await registry.isActive(.nostr) == false)
        #expect(TransportStore.protocolsSummary(for: none) == "None")
        #expect(try storage.contactLinks().isEmpty)

        store.contactLinks = try storage.contactLinks()
        #expect(!store.showsComposerTransportPill(for: sphinxKey, enabled: none))
        #expect(!TransportStore.showsContactTransportControls(
            for: Conversation(chat: sphinxKey, alias: "Carol", photoURL: nil, isTribe: false),
            enabled: none,
            agentChat: nil
        ))
        #expect(!TransportStore.showsContactTransportControls(for: nip29Conv, enabled: none, agentChat: nil))

        var remainingIterator = storage.conversations(enabledTransports: none.allowedTransports).makeAsyncIterator()
        let remainingChats = try await remainingIterator.next() ?? []
        #expect(remainingChats.allSatisfy { !$0.isSignal && !$0.isNostr })
    }
}
