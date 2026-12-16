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

    // MARK: - Messaging protocol catalog & zero-clutter UI gating

    /// Canonical static catalog of optional messaging protocol plugins shown in Profile.
    /// Zero runtime cost: descriptors carry only static metadata.
    public static let protocolCatalog: [MessagingPluginDescriptor] = [.signal, .nostr]

    /// Summary label for Profile › Messaging Protocols ("None" when empty, or active count).
    public static func protocolsSummary(for enabled: EnabledProtocols) -> String {
        enabled.isEmpty ? String(localized: "None") : "\(enabled.protocols.count)"
    }

    /// Whether Contact Details should show multi-transport merge / default-app / NIP-29 controls.
    /// Hidden completely when no optional protocols are enabled (zero-clutter pure Sphinx).
    public static func showsContactTransportControls(
        for conversation: Conversation,
        enabled: EnabledProtocols,
        agentChat: String?
    ) -> Bool {
        guard !enabled.isEmpty else { return false }
        if conversation.isNostrNip29 {
            return enabled.contains(.nostr)
        }
        return !conversation.isTribe
            && !conversation.isSignalGroup
            && !conversation.isNostrGroup
            && conversation.chat != agentChat
    }

    /// Whether the composer should show the transport selector / indicator pill for `chat`.
    /// Hidden completely when no optional protocols are enabled.
    public func showsComposerTransportPill(for chat: String, enabled: EnabledProtocols) -> Bool {
        guard !enabled.isEmpty else { return false }
        let allowed = enabled.allowedTransports
        if let link = contactLink(for: chat) {
            return link.linkedTransports.filter { allowed.contains($0) }.count >= 2
        }
        if SignalChatID.isSignal(chat) {
            return enabled.contains(.signal)
        }
        if NostrChatID.isNostr(chat) {
            return enabled.contains(.nostr)
        }
        return false
    }

    /// Unmerged 1:1 contacts on enabled transports not yet linked to `chat`.
    public func availableContactsToMerge(
        for chat: String,
        conversations: [Conversation],
        enabled: EnabledProtocols,
        agentChat: String?
    ) -> [Conversation] {
        guard !enabled.isEmpty else { return [] }
        let allowed = enabled.allowedTransports
        let existing = contactLink(for: chat)
        var present: Set<MessageTransport> = []
        if let existing {
            present = Set(existing.linkedTransports)
        } else {
            present.insert(TransportRouter.unmergedTransport(for: chat))
        }

        let linkedChats = Set(contactLinks.flatMap(\.chatIDs))
        return conversations.filter { conversation in
            guard conversation.chat != chat,
                  conversation.chat != agentChat,
                  !conversation.isTribe,
                  !conversation.isSignalGroup,
                  !conversation.isNostrGroup,
                  !linkedChats.contains(conversation.chat) else {
                return false
            }
            let transport = conversation.messageTransport
            guard allowed.contains(transport), !present.contains(transport) else { return false }
            switch transport {
            case .sphinx: return true
            case .signal: return SignalChatID.isDM(conversation.chat)
            case .nostr: return NostrChatID.isDM(conversation.chat)
            }
        }
    }

    /// Default app choices valid for `link`: each linked enabled transport plus `Reply via last app`.
    public static func availableDefaultTransports(
        for link: ContactLink,
        enabled: EnabledProtocols
    ) -> [DefaultTransport] {
        var modes: [DefaultTransport] = []
        if link.supports(.sphinx) { modes.append(.sphinx) }
        if link.supports(.nostr), enabled.contains(.nostr) { modes.append(.nostr) }
        if link.supports(.signal), enabled.contains(.signal) { modes.append(.signal) }
        modes.append(.lastUsed)
        return modes
    }
}
