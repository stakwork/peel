import Foundation
import Observation
import PeelCore

/// Shared multi-transport UI state owned by `AppModel` (`AppModel.transports`):
/// merged-contact links, per-composer send-transport overrides, message editing
/// state, and cached own sender identifiers for reaction chips.
///
/// Carries zero compile-time coupling to `PeelSignal` or `PeelNostr`.
@MainActor @Observable
public final class TransportStore {
    /// Live-observed merged contacts (`contact_link` table).
    public var contactLinks: [ContactLink] = []

    /// Per-composer explicit transport override (cleared after each send).
    public var composerOverrides: [ComposerID: MessageTransport] = [:]

    /// Message currently being edited in a composer (for transports supporting `.edits`).
    public var editingMessages: [ComposerID: Message] = [:]

    /// Cached local sender identifiers per active protocol (e.g. Signal ACI/phone, Nostr pubkey),
    /// kept on `@MainActor` for synchronous reaction-chip rendering.
    public var ownSenderIDs: [MessagingProtocolID: Set<String>] = [:]

    public init() {}

    public func close() {
        contactLinks = []
        composerOverrides = [:]
        editingMessages = [:]
        ownSenderIDs = [:]
    }

    public func contactLink(for chat: String) -> ContactLink? {
        contactLinks.first { $0.contains(chat) }
    }

    public func isMerged(_ chat: String) -> Bool {
        contactLink(for: chat) != nil
    }

    /// Resolves the active send transport for `chat` in `composer`.
    public func activeTransport(
        for chat: String,
        in composer: ComposerID,
        messages: [Message]
    ) -> MessageTransport {
        TransportRouter.resolve(
            chat: chat,
            link: contactLink(for: chat),
            messages: messages,
            composerOverride: composerOverrides[composer]
        )
    }

    public func setComposerOverride(_ transport: MessageTransport?, for composer: ComposerID) {
        composerOverrides[composer] = transport
    }

    public func clearComposerOverride(for composer: ComposerID) {
        composerOverrides[composer] = nil
    }

    public func startEditing(_ message: Message, in composer: ComposerID) {
        guard message.isSignal, message.fromMe, !message.deleted, message.signalTimestamp != nil else { return }
        editingMessages[composer] = message
    }

    public func cancelEditing(in composer: ComposerID) {
        editingMessages[composer] = nil
    }

    public func ownIDs(for protocolID: MessagingProtocolID) -> Set<String> {
        ownSenderIDs[protocolID] ?? ["me"]
    }
}
