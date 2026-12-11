import Foundation
import GRDB
import Testing
@testable import PeelCore
@testable import PeelNostr
@testable import PeelTestSupport

struct NostrMessagingPluginTests {
    let profile = TempProfile()

    private let sphinxAlice = "02" + String(repeating: "a", count: 64)
    private let nostrAliceHex = String(repeating: "b", count: 64)
    private var nostrAlice: String { NostrChatID.dm(nostrAliceHex) }

    @Test func lazyActivationDispatchAndFullWipeOnRemove() async throws {
        let storage = try profile.storage()
        let registry = ProtocolRegistry()
        let counter = CreationCounter()
        let transport = PluginStubNostrTransport()

        await registry.register(descriptor: .nostr) {
            counter.increment()
            return NostrMessagingPlugin {
                await transport.recordOnWipe()
            }
        }

        // Disabled by default: plugin is never instantiated.
        try await registry.reconcile(enabled: [], context: MessagingPluginContext(storage: storage))
        #expect(counter.value == 0)
        #expect(await registry.activePlugin(for: .nostr) == nil)

        // Enabling lazily instantiates and activates NostrMessagingPlugin.
        try await registry.reconcile(enabled: [.nostr], context: MessagingPluginContext(storage: storage))
        #expect(counter.value == 1)
        let plugin = try #require(await registry.activePlugin(for: .nostr) as? NostrMessagingPlugin)

        await MainActor.run {
            plugin.connect(client: transport, source: .localMac(URL(string: "http://127.0.0.1:18792")!))
        }

        // Seed Sphinx + Nostr data, merged link, cursor, and cached media.
        _ = try storage.apply(Storage.Commit(
            contacts: [(sphinxAlice, true)],
            messages: [(.fixture(uuid: "sphinx-msg-1", serverIndex: 1, chat: sphinxAlice, fromMe: false, content: "sphinx intact", timestamp: 1_000), false, nil)]
        ))
        try storage.upsertContact(pubkey: sphinxAlice, alias: "Alice")
        try storage.upsertNostrContact(chatId: nostrAlice, name: "Alice Nostr")
        try await plugin.send(chat: nostrAlice, text: "nostr ephemeral note", replyTo: nil)
        try storage.setNostrCursor(77)
        _ = try storage.linkContact(sphinxPubkey: sphinxAlice, nostrChatId: nostrAlice, defaultTransport: .nostr)

        let mediaDir = storage.storageDirectory.appending(path: "nostr_media")
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        try Data("cached-nostr".utf8).write(to: mediaDir.appending(path: "att_87654321"))
        #expect(FileManager.default.fileExists(atPath: mediaDir.path))

        let beforeSearch = try await storage.searchMessages(MessageQuery("ephemeral note"), in: nil, limit: 10)
        #expect(beforeSearch.count == 1)
        #expect(await transport.sentTexts == ["nostr ephemeral note"])

        // Removing the protocol triggers deactivateAndWipe(): logs out relay, wipes DB rows, links, cursor, media, and sidecar callback.
        try await registry.deactivateAndWipe(.nostr)
        #expect(await registry.activePlugin(for: .nostr) == nil)
        #expect(await transport.loggedOut)
        #expect(await transport.onWipeCalled)

        let remainingNostrMessages = try storage.readDatabase { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message WHERE transport = 'nostr'") ?? -1
        }
        let remainingNostrContacts = try storage.readDatabase { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM contact WHERE transport = 'nostr'") ?? -1
        }
        #expect(remainingNostrMessages == 0)
        #expect(remainingNostrContacts == 0)
        #expect(try storage.contactLinks().isEmpty)
        #expect(try storage.nostrCursor() == 0)
        #expect(!FileManager.default.fileExists(atPath: mediaDir.path))
        #expect(try await storage.searchMessages(MessageQuery("ephemeral note"), in: nil, limit: 10).isEmpty)

        // Core Sphinx data is completely untouched.
        let sphinxMessages = try storage.readDatabase { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message WHERE transport = 'sphinx'") ?? 0
        }
        #expect(sphinxMessages == 1)
        let sphinxSearch = try await storage.searchMessages(MessageQuery("sphinx intact"), in: nil, limit: 10)
        #expect(sphinxSearch.count == 1)
    }
}

private final class CreationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

private actor PluginStubNostrTransport: NostrRelayTransport {
    var sentTexts: [String] = []
    var loggedOut = false
    var onWipeCalled = false
    private var nextSeq: Int64 = 10

    func recordOnWipe() { onWipeCalled = true }

    func authWithKey(nsec: String?, hex: String?, mnemonic: String?, generate: Bool) async throws -> NostrKeyAuthResult {
        NostrKeyAuthResult(connected: true, pubkey: String(repeating: "f", count: 64), npub: "npub1test", mode: "local")
    }
    func authWithBunker(uri: String?, startQr: Bool, relays: [String]?, name: String?) async throws -> NostrBunkerAuthResult {
        NostrBunkerAuthResult(connected: true, pubkey: String(repeating: "f", count: 64), npub: "npub1test", mode: "nip46")
    }
    func authStatus() async throws -> NostrAuthStatus {
        NostrAuthStatus(connected: true, pubkey: String(repeating: "f", count: 64), npub: "npub1test", mode: "local")
    }
    func logout() async throws {
        loggedOut = true
    }
    func updateConfig(relays: [String]?, blossomServers: [String]?) async throws -> NostrConfigResult {
        NostrConfigResult(relays: relays ?? [], blossomServers: blossomServers ?? [])
    }
    func listChats() async throws -> [NostrChatSummary] { [] }
    func fetchEvents(after seq: Int64, limit: Int) async throws -> NostrEventsPage {
        NostrEventsPage(events: [], nextSeq: seq, hasMore: false)
    }
    func listNip29Groups(relay: String) async throws -> NostrNip29GroupList {
        NostrNip29GroupList(relay: relay, relayHost: NostrChatID.normalizeRelayHost(relay) ?? relay, groups: [])
    }
    func joinNip29Group(relay: String, groupId: String, inviteCode: String?, name: String?) async throws -> NostrNip29JoinResult {
        let host = NostrChatID.normalizeRelayHost(relay) ?? relay
        let chatId = NostrChatID.nip29(relayHost: host, groupId: groupId)
        let group = NostrNip29Group(chatId: chatId, groupId: groupId, relay: relay, relayHost: host, name: name ?? groupId)
        return NostrNip29JoinResult(ok: true, chatId: chatId, group: group, eventId: String(repeating: "1", count: 64))
    }
    func leaveNip29Group(chatId: String) async throws -> NostrNip29LeaveResult {
        NostrNip29LeaveResult(ok: true, chatId: chatId, eventId: String(repeating: "2", count: 64))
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
        if let text { sentTexts.append(text) }
        nextSeq += 1
        let eventId = String(format: "%064llx", nextSeq)
        return NostrSendResult(ok: true, eventId: eventId, chatId: chatId ?? "", protocol: "nip17", seq: nextSeq)
    }
    func sendReaction(chatId: String, targetEventId: String, emoji: String, targetPubkey: String?) async throws -> NostrActionResult {
        nextSeq += 1
        return NostrActionResult(ok: true, eventId: String(format: "%064llx", nextSeq), seq: nextSeq)
    }
    func deleteMessage(chatId: String, targetEventId: String) async throws -> NostrActionResult {
        nextSeq += 1
        return NostrActionResult(ok: true, eventId: String(format: "%064llx", nextSeq), seq: nextSeq)
    }
    func uploadAttachment(data: Data, mimeType: String, filename: String?) async throws -> NostrUploadedAttachment {
        NostrUploadedAttachment(
            id: "att_87654321",
            url: "https://blossom.primal.net/att_87654321",
            mimeType: mimeType,
            size: Int64(data.count),
            sha256: String(repeating: "9", count: 64),
            filename: filename
        )
    }
    func downloadAttachment(id: String) async throws -> (data: Data, mimeType: String?, filename: String?) {
        (Data("file".utf8), "text/plain", "a.txt")
    }
    func openStream(after seq: Int64) async throws -> AsyncThrowingStream<NostrStreamFrame, any Error> {
        AsyncThrowingStream { $0.finish() }
    }
}
