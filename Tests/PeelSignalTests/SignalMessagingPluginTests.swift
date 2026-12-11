import Foundation
import GRDB
import Testing
@testable import PeelCore
@testable import PeelSignal
@testable import PeelTestSupport

struct SignalMessagingPluginTests {
    let profile = TempProfile()

    private let sphinxAlice = "02" + String(repeating: "a", count: 64)
    private let signalAlice = "signal:dm:11111111-2222-3333-4444-555555555555"

    @Test func lazyActivationDispatchAndFullWipeOnRemove() async throws {
        let storage = try profile.storage()
        let registry = ProtocolRegistry()
        let counter = CreationCounter()
        let transport = PluginStubSignalTransport()

        await registry.register(descriptor: .signal) {
            counter.increment()
            return SignalMessagingPlugin {
                await transport.recordOnWipe()
            }
        }

        // Disabled by default: plugin is never instantiated.
        try await registry.reconcile(enabled: [], context: MessagingPluginContext(storage: storage))
        #expect(counter.value == 0)
        #expect(await registry.activePlugin(for: .signal) == nil)

        // Enabling lazily instantiates and activates SignalMessagingPlugin.
        try await registry.reconcile(enabled: [.signal], context: MessagingPluginContext(storage: storage))
        #expect(counter.value == 1)
        let plugin = try #require(await registry.activePlugin(for: .signal) as? SignalMessagingPlugin)

        await MainActor.run {
            plugin.connect(client: transport, source: .localMac(URL(string: "http://127.0.0.1:18791")!))
        }

        // Seed a Sphinx contact + message, a Signal contact + message, a merged link, cursor, and cached media.
        _ = try storage.apply(Storage.Commit(
            contacts: [(sphinxAlice, true)],
            messages: [(.fixture(uuid: "sphinx-msg-1", serverIndex: 1, chat: sphinxAlice, fromMe: false, content: "sphinx hello", timestamp: 1_000), false, nil)]
        ))
        try storage.upsertContact(pubkey: sphinxAlice, alias: "Alice")
        try storage.upsertSignalContact(chatId: signalAlice, name: "Alice Signal")
        try await plugin.send(chat: signalAlice, text: "signal secret phrase", replyTo: nil)
        try storage.setSignalCursor(42)
        _ = try storage.linkContact(sphinxPubkey: sphinxAlice, signalChatId: signalAlice, defaultTransport: .signal)

        let mediaDir = storage.storageDirectory.appending(path: "signal_media")
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        try Data("cached-bytes".utf8).write(to: mediaDir.appending(path: "att_12345678"))
        #expect(FileManager.default.fileExists(atPath: mediaDir.path))

        // Verify Signal message is searchable before removal.
        let beforeSearch = try await storage.searchMessages(MessageQuery("secret phrase"), in: nil, limit: 10)
        #expect(beforeSearch.count == 1)
        #expect(await transport.sentTexts == ["signal secret phrase"])

        // Removing the protocol triggers deactivateAndWipe(): unlinks relay, wipes DB rows, links, cursor, media, and sidecar callback.
        try await registry.deactivateAndWipe(.signal)
        #expect(await registry.activePlugin(for: .signal) == nil)
        #expect(await transport.unlinked)
        #expect(await transport.onWipeCalled)

        // All Signal data is gone.
        let remainingSignalMessages = try storage.readDatabase { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message WHERE transport = 'signal'") ?? -1
        }
        let remainingSignalContacts = try storage.readDatabase { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM contact WHERE transport = 'signal'") ?? -1
        }
        #expect(remainingSignalMessages == 0)
        #expect(remainingSignalContacts == 0)
        #expect(try storage.contactLinks().isEmpty)
        #expect(try storage.signalCursor() == 0)
        #expect(!FileManager.default.fileExists(atPath: mediaDir.path))
        #expect(try await storage.searchMessages(MessageQuery("secret phrase"), in: nil, limit: 10).isEmpty)

        // Core Sphinx data is completely untouched.
        let sphinxMessages = try storage.readDatabase { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message WHERE transport = 'sphinx'") ?? 0
        }
        #expect(sphinxMessages == 1)
        let sphinxSearch = try await storage.searchMessages(MessageQuery("sphinx hello"), in: nil, limit: 10)
        #expect(sphinxSearch.count == 1)
    }
}

private final class CreationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

private actor PluginStubSignalTransport: SignalRelayTransport {
    var sentTexts: [String] = []
    var unlinked = false
    var onWipeCalled = false
    private var nextSeq: Int64 = 10

    func recordOnWipe() { onWipeCalled = true }

    func startLink(deviceName: String?) async throws -> SignalLinkStart {
        SignalLinkStart(deviceLinkUri: "sgnl://linkdevice?uuid=test")
    }
    func linkStatus() async throws -> SignalLinkStatus {
        SignalLinkStatus(linked: true, account: "+15551234567", aci: "my-aci")
    }
    func unlink() async throws {
        unlinked = true
    }
    func listChats() async throws -> [SignalChatSummary] { [] }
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
        if let text { sentTexts.append(text) }
        nextSeq += 1
        let ts = 10_000 + nextSeq
        let event = SignalEvent(
            seq: nextSeq,
            receivedAt: ts,
            kind: "message",
            account: "+15551234567",
            chatId: chatId,
            sender: "my-aci",
            fromMe: true,
            timestamp: ts,
            text: text,
            quote: quote,
            attachments: nil,
            sticker: sticker
        )
        return SignalActionResult(timestamp: ts, seq: nextSeq, event: event)
    }
    func sendReaction(chatId: String, emoji: String, targetAuthor: String, targetTimestamp: Int64, remove: Bool) async throws -> SignalActionResult {
        nextSeq += 1
        let ts = 10_000 + nextSeq
        let event = SignalEvent(
            seq: nextSeq,
            receivedAt: ts,
            kind: "reaction",
            account: "+15551234567",
            chatId: chatId,
            sender: "my-aci",
            fromMe: true,
            timestamp: ts,
            emoji: emoji,
            targetAuthor: targetAuthor,
            targetTimestamp: targetTimestamp,
            isRemove: remove
        )
        return SignalActionResult(timestamp: ts, seq: nextSeq, event: event)
    }
    func editMessage(chatId: String, targetTimestamp: Int64, text: String) async throws -> SignalActionResult {
        nextSeq += 1
        let ts = 10_000 + nextSeq
        let event = SignalEvent(
            seq: nextSeq,
            receivedAt: ts,
            kind: "edit",
            account: "+15551234567",
            chatId: chatId,
            sender: "my-aci",
            fromMe: true,
            timestamp: ts,
            text: text,
            targetTimestamp: targetTimestamp
        )
        return SignalActionResult(timestamp: ts, seq: nextSeq, event: event)
    }
    func deleteMessage(chatId: String, targetTimestamp: Int64) async throws -> SignalActionResult {
        nextSeq += 1
        let ts = 10_000 + nextSeq
        let event = SignalEvent(
            seq: nextSeq,
            receivedAt: ts,
            kind: "delete",
            account: "+15551234567",
            chatId: chatId,
            sender: "my-aci",
            fromMe: true,
            timestamp: ts,
            targetTimestamp: targetTimestamp
        )
        return SignalActionResult(timestamp: ts, seq: nextSeq, event: event)
    }
    func sendReceipt(chatId: String, type: String, targetTimestamps: [Int64], stop: Bool) async throws {}
    func uploadAttachment(data: Data, mimeType: String, filename: String?) async throws -> SignalUploadedAttachment {
        SignalUploadedAttachment(id: "att_12345678", mimeType: mimeType, filename: filename, size: Int64(data.count), sha256: "abc")
    }
    func downloadAttachment(id: String) async throws -> (data: Data, mimeType: String?, filename: String?) {
        (Data("file".utf8), "text/plain", "a.txt")
    }
    func openStream(after seq: Int64) async throws -> AsyncThrowingStream<SignalStreamFrame, any Error> {
        AsyncThrowingStream { $0.finish() }
    }
}
