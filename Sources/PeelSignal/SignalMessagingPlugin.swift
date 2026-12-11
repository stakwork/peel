import Foundation
import os
import PeelCore

/// Modular Signal messaging plugin (`MessagingPlugin`, plan.md Contracts §2).
///
/// Instantiated lazily by `ProtocolRegistry` only when `.signal` is in `peel.enabled_protocols`.
/// Owns `SignalStore` and `SignalEngine`, dispatches all Signal messaging/media operations,
/// and performs full unlink + local data wipe on `deactivateAndWipe()`.
public final class SignalMessagingPlugin: MessagingPlugin, @unchecked Sendable {
    public let descriptor: MessagingPluginDescriptor = .signal

    private let state = OSAllocatedUnfairLock<Storage?>(initialState: nil)
    private let onWipe: (@Sendable () async -> Void)?

    /// The active `SignalStore` while this plugin is activated; nil before `activate` or after `deactivate`.
    @MainActor public private(set) var store: SignalStore?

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
                self.store = SignalStore()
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
            try? await engine.unlink()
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
            _ = try currentStorage.wipeTransportData(for: .signal)
        }
        if let onWipe {
            await onWipe()
        }
    }

    public func connectHomeBox(url: URL, token: String) async {
        guard let storage else { return }
        guard let endpoint = SignalRelayEndpoint(baseURL: url, token: token) else { return }
        await MainActor.run {
            guard let store = self.store else { return }
            if case .localMac = store.source, store.engine != nil { return }
            store.connect(endpoint: endpoint, source: .home(url), storage: storage)
        }
    }

    /// Attaches a custom `SignalRelayTransport` (used for local Mac sidecars and tests).
    @MainActor
    public func connect(client: any SignalRelayTransport, source: SignalStore.EndpointSource) {
        guard let storage else { return }
        if store == nil {
            store = SignalStore()
        }
        store?.connect(client: client, source: source, storage: storage)
    }

    public var isConnected: Bool {
        get async {
            await MainActor.run { self.store?.engine != nil && self.store?.isLinked == true }
        }
    }

    public var ownSenderIDs: Set<String> {
        get async {
            await MainActor.run {
                guard let status = self.store?.status else { return ["me"] }
                return Set([status.aci, status.account, "me"].compactMap { $0 })
            }
        }
    }

    // MARK: - MessagingPlugin dispatch

    private func requireEngine() async throws -> SignalEngine {
        guard let engine = await MainActor.run(body: { self.store?.engine }) else {
            throw PeelError("Signal is not connected. Link Signal in Connections first.")
        }
        return engine
    }

    public func send(chat: String, text: String, replyTo: String?) async throws {
        let engine = try await requireEngine()
        let quote: SignalQuote? = replyTo.flatMap(Int64.init).map { SignalQuote(id: $0) }
        _ = try await engine.sendText(text, in: chat, quote: quote)
    }

    public func send(chat: String, text: String, replyToMessage: Message?) async throws {
        let engine = try await requireEngine()
        let myAccount = await MainActor.run { self.store?.status.account }
        let quote: SignalQuote? = replyToMessage.flatMap { parent in
            guard parent.isSignal, let ts = parent.signalTimestamp else { return nil }
            let author = parent.fromMe ? myAccount : (parent.senderDetails.alias ?? SignalChatID.identifier(from: parent.chat))
            return SignalQuote(id: ts, author: author, text: parent.content)
        }
        _ = try await engine.sendText(text, in: chat, quote: quote)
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
        let myAccount = await MainActor.run { self.store?.status.account }
        let quote: SignalQuote? = replyToMessage.flatMap { parent in
            guard parent.isSignal, let ts = parent.signalTimestamp else { return nil }
            let author = parent.fromMe ? myAccount : (parent.senderDetails.alias ?? SignalChatID.identifier(from: parent.chat))
            return SignalQuote(id: ts, author: author, text: parent.content)
        }
        _ = try await engine.sendAttachment(
            data: data,
            mimeType: mimeType,
            filename: filename,
            caption: caption,
            in: chat,
            quote: quote
        )
    }

    public func sendSticker(_ sticker: SignalSticker, in chat: String) async throws {
        let engine = try await requireEngine()
        _ = try await engine.sendSticker(sticker, in: chat)
    }

    public func edit(message: Message, text: String) async throws {
        guard message.isSignal, let targetTimestamp = message.signalTimestamp else {
            throw PeelError("Message cannot be edited via Signal.")
        }
        let engine = try await requireEngine()
        _ = try await engine.editMessage(targetTimestamp: targetTimestamp, text: text, in: message.chat)
    }

    public func react(chat: String, messageId: String, emoji: String, remove: Bool) async throws {
        guard let targetTimestamp = Int64(messageId) else {
            throw PeelError("Invalid Signal message timestamp: \(messageId)")
        }
        let engine = try await requireEngine()
        let targetAuthor = SignalChatID.identifier(from: chat) ?? "me"
        try await engine.sendReaction(
            emoji: emoji,
            targetAuthor: targetAuthor,
            targetTimestamp: targetTimestamp,
            remove: remove,
            in: chat
        )
    }

    public func react(to message: Message, emoji: String, remove: Bool) async throws {
        guard message.isSignal, let targetTimestamp = message.signalTimestamp else { return }
        let engine = try await requireEngine()
        let targetAuthor: String
        if message.fromMe {
            let status = await MainActor.run { self.store?.status }
            targetAuthor = status?.aci ?? status?.account ?? "me"
        } else {
            targetAuthor = SignalChatID.identifier(from: message.chat) ?? message.senderDetails.alias ?? ""
        }
        try await engine.sendReaction(
            emoji: emoji,
            targetAuthor: targetAuthor,
            targetTimestamp: targetTimestamp,
            remove: remove,
            in: message.chat
        )
    }

    public func delete(chat: String, messageId: String) async throws {
        guard let targetTimestamp = Int64(messageId) else {
            throw PeelError("Invalid Signal message timestamp: \(messageId)")
        }
        let engine = try await requireEngine()
        _ = try await engine.deleteMessage(targetTimestamp: targetTimestamp, in: chat)
    }

    public func delete(message: Message) async throws {
        guard message.isSignal, let targetTimestamp = message.signalTimestamp else { return }
        let engine = try await requireEngine()
        _ = try await engine.deleteMessage(targetTimestamp: targetTimestamp, in: message.chat)
    }

    public func markRead(chat: String) async throws {
        guard SignalChatID.isSignal(chat) else { return }
        if let engine = await MainActor.run(body: { self.store?.engine }) {
            try await engine.markRead(chatId: chat)
        } else if let storage {
            _ = try storage.markSignalChatRead(chatId: chat)
        }
    }

    public func downloadMedia(chat: String, attachmentId: String) async throws -> Data {
        let engine = try await requireEngine()
        let url = try await engine.downloadAttachment(id: attachmentId, forMessageID: nil)
        return try Data(contentsOf: url)
    }

    public func downloadAttachment(for message: Message) async throws -> URL {
        guard let attachmentID = message.signalAttachments.first?.id else {
            throw PeelError("Signal attachment is missing its ID.")
        }
        let engine = try await requireEngine()
        return try await engine.downloadAttachment(id: attachmentID, forMessageID: message.id)
    }
}
