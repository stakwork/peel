import Foundation
import os
import PeelCore

/// Modular Nostr messaging plugin (`MessagingPlugin`, plan.md Contracts §2).
///
/// Instantiated lazily by `ProtocolRegistry` only when `.nostr` is in `peel.enabled_protocols`.
/// Owns `NostrStore` and `NostrEngine`, dispatches all Nostr messaging/media operations,
/// and performs full logout + local data wipe on `deactivateAndWipe()`.
public final class NostrMessagingPlugin: MessagingPlugin, @unchecked Sendable {
    public let descriptor: MessagingPluginDescriptor = .nostr

    private let state = OSAllocatedUnfairLock<Storage?>(initialState: nil)
    private let onWipe: (@Sendable () async -> Void)?

    /// The active `NostrStore` while this plugin is activated; nil before `activate` or after `deactivate`.
    @MainActor public private(set) var store: NostrStore?

    public init(onWipe: (@Sendable () async -> Void)? = nil) {
        self.onWipe = onWipe
    }

    private var storage: Storage? {
        state.withLock { $0 }
    }

    public func activate(context: MessagingPluginContext) async throws {
        state.withLock { $0 = context.storage }
        await MainActor.run {
            if self.store == nil {
                self.store = NostrStore()
            }
        }
    }

    public func deactivate() async {
        await MainActor.run {
            self.store?.close()
            self.store = nil
        }
        state.withLock { $0 = nil }
    }

    public func deactivateAndWipe() async throws {
        let engine = await MainActor.run { self.store?.engine }
        if let engine {
            try? await engine.logout()
        }
        await MainActor.run {
            self.store?.close()
            self.store = nil
        }
        let currentStorage = state.withLock { storage -> Storage? in
            defer { storage = nil }
            return storage
        }
        if let currentStorage {
            _ = try currentStorage.wipeTransportData(for: .nostr)
        }
        if let onWipe {
            await onWipe()
        }
    }

    public func connectHomeBox(url: URL, token: String) async {
        guard let storage else { return }
        guard let endpoint = NostrRelayEndpoint(baseURL: url, token: token) else { return }
        await MainActor.run {
            guard let store = self.store else { return }
            if case .localMac = store.source, store.engine != nil { return }
            store.connect(endpoint: endpoint, source: .home(url), storage: storage)
        }
    }

    /// Attaches a custom `NostrRelayTransport` (used for local Mac sidecars and tests).
    @MainActor
    public func connect(client: any NostrRelayTransport, source: NostrStore.EndpointSource) {
        guard let storage else { return }
        if store == nil {
            store = NostrStore()
        }
        store?.connect(client: client, source: source, storage: storage)
    }

    public var isConnected: Bool {
        get async {
            await MainActor.run { self.store?.engine != nil && self.store?.isConnected == true }
        }
    }

    public var ownSenderIDs: Set<String> {
        get async {
            await MainActor.run {
                guard let status = self.store?.status else { return ["me"] }
                return Set([status.pubkey, "me"].compactMap { $0 })
            }
        }
    }

    // MARK: - MessagingPlugin dispatch

    private func requireEngine() async throws -> NostrEngine {
        guard let engine = await MainActor.run(body: { self.store?.engine }) else {
            throw PeelError("Nostr is not connected. Sign in to Nostr in Connections first.")
        }
        return engine
    }

    public func send(chat: String, text: String, replyTo: String?) async throws {
        let engine = try await requireEngine()
        _ = try await engine.sendText(text, in: chat, replyTo: replyTo)
    }

    public func send(chat: String, text: String, replyToMessage: Message?) async throws {
        let engine = try await requireEngine()
        let replyTo: String? = replyToMessage.flatMap { parent in
            guard parent.isNostr else { return nil }
            return parent.nostrEventId
        }
        _ = try await engine.sendText(text, in: chat, replyTo: replyTo)
    }

    public func sendAttachment(
        chat: String,
        data: Data,
        mimeType: String,
        filename: String,
        caption: String?,
        replyToMessage: Message?
    ) async throws {
        let engine = try await requireEngine()
        let replyTo: String? = replyToMessage.flatMap { parent in
            guard parent.isNostr else { return nil }
            return parent.nostrEventId
        }
        _ = try await engine.sendAttachment(
            data: data,
            mimeType: mimeType,
            filename: filename,
            caption: caption,
            in: chat,
            replyTo: replyTo
        )
    }

    public func react(chat: String, messageId: String, emoji: String, remove: Bool) async throws {
        guard !remove else { return }
        let engine = try await requireEngine()
        try await engine.sendReaction(
            emoji: emoji,
            targetEventId: messageId,
            targetPubkey: NostrChatID.pubkey(from: chat),
            in: chat
        )
    }

    public func react(to message: Message, emoji: String, remove: Bool) async throws {
        guard !remove, message.isNostr, let targetEventId = message.nostrEventId else { return }
        let engine = try await requireEngine()
        let myPubkey = await MainActor.run { self.store?.status.pubkey }
        let targetPubkey: String? = message.fromMe
            ? myPubkey
            : NostrChatID.pubkey(from: message.chat)
        try await engine.sendReaction(
            emoji: emoji,
            targetEventId: targetEventId,
            targetPubkey: targetPubkey,
            in: message.chat
        )
    }

    public func delete(chat: String, messageId: String) async throws {
        let engine = try await requireEngine()
        _ = try await engine.deleteMessage(targetEventId: messageId, in: chat)
    }

    public func delete(message: Message) async throws {
        guard message.isNostr, let targetEventId = message.nostrEventId else { return }
        let engine = try await requireEngine()
        _ = try await engine.deleteMessage(targetEventId: targetEventId, in: message.chat)
    }

    public func markRead(chat: String) async throws {
        guard NostrChatID.isNostr(chat) else { return }
        if let engine = await MainActor.run(body: { self.store?.engine }) {
            try await engine.markRead(chatId: chat)
        } else if let storage {
            try storage.markNostrChatRead(chatId: chat)
        }
    }

    public func downloadMedia(chat: String, attachmentId: String) async throws -> Data {
        let engine = try await requireEngine()
        let url = try await engine.downloadAttachment(id: attachmentId, forMessageID: nil)
        return try Data(contentsOf: url)
    }

    public func downloadAttachment(for message: Message) async throws -> URL {
        guard let attachmentID = message.signalAttachments.first?.id else {
            throw PeelError("Nostr attachment is missing its ID.")
        }
        let engine = try await requireEngine()
        return try await engine.downloadAttachment(id: attachmentID, forMessageID: message.id)
    }

    @discardableResult
    public func leaveNip29Group(chatId: String) async -> Bool {
        guard let store = await MainActor.run(body: { self.store }) else { return false }
        return await store.leaveNip29Group(chatId: chatId)
    }
}
