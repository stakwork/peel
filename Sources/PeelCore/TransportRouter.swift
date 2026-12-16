import Foundation

/// Pure, side-effect-free send transport resolution for Sphinx, Signal, Nostr,
/// and multi-transport merged contacts (plan.md Contracts §2).
public enum TransportRouter {
    /// Resolves which transport sends a message in `chat`:
    /// 1. For an unmerged chat (`link == nil`): `.signal` if `signal:*`,
    ///    `.nostr` if `nostr:*`, else `.sphinx`.
    /// 2. For a merged contact (`link != nil`):
    ///    a. Explicit per-message override in the composer (if linked) → use it.
    ///    b. `link.defaultTransport` is a specific linked transport → use it.
    ///    c. `link.defaultTransport` is `.lastUsed` (or unlinked) → use the transport
    ///       of the newest non-control, non-deleted message in the merged timeline
    ///       (if linked), falling back to `.sphinx` if linked, else the first linked
    ///       transport.
    public static func resolve(
        chat: String,
        link: ContactLink?,
        latestMessageTransport: MessageTransport?,
        composerOverride: MessageTransport? = nil
    ) -> MessageTransport {
        guard let link else {
            return unmergedTransport(for: chat)
        }
        let fallback = link.supports(.sphinx)
            ? .sphinx
            : (link.linkedTransports.first ?? unmergedTransport(for: chat))

        if let composerOverride, link.supports(composerOverride) {
            return composerOverride
        }
        if let specific = link.defaultTransport.concreteTransport, link.supports(specific) {
            return specific
        }
        if let latestMessageTransport, link.supports(latestMessageTransport) {
            return latestMessageTransport
        }
        return fallback
    }

    /// The transport implied by a standalone chat ID.
    public static func unmergedTransport(for chat: String) -> MessageTransport {
        if SignalChatID.isSignal(chat) { return .signal }
        if NostrChatID.isNostr(chat) { return .nostr }
        return .sphinx
    }

    /// Convenience overload that inspects `messages` (in any order) to find the
    /// newest non-control, non-deleted message in the merged timeline.
    public static func resolve(
        chat: String,
        link: ContactLink?,
        messages: [Message],
        composerOverride: MessageTransport? = nil
    ) -> MessageTransport {
        let latest = newestRoutableMessage(in: messages)?.messageTransport
        return resolve(
            chat: chat,
            link: link,
            latestMessageTransport: latest,
            composerOverride: composerOverride
        )
    }

    /// The newest message that counts for `last_used` routing: not deleted and
    /// not a control message (`isControl != true && control == nil`).
    public static func newestRoutableMessage(in messages: [Message]) -> Message? {
        messages
            .filter { !$0.deleted && $0.isControl != true && $0.control == nil }
            .max { lhs, rhs in
                let lt = lhs.timestamp ?? 0
                let rt = rhs.timestamp ?? 0
                if lt != rt { return lt < rt }
                return (lhs.id ?? 0) < (rhs.id ?? 0)
            }
    }

    /// Maps a unified chat ID and resolved transport to the concrete chat ID
    /// that transport sends to (`sphinxPubkey`, `signalChatId`, or `nostrChatId`).
    public static func targetChatId(
        for chat: String,
        link: ContactLink?,
        transport: MessageTransport
    ) -> String {
        guard let link else { return chat }
        return link.chatId(for: transport) ?? chat
    }
}
