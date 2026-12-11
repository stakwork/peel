import Foundation

/// Pure, side-effect-free send transport resolution for Sphinx, Signal, and
/// merged contacts (plan.md Contracts §2).
public enum TransportRouter {
    /// Resolves which transport sends a message in `chat`:
    /// 1. For an unmerged chat (`link == nil`): `.signal` if `chat` is a Signal
    ///    chat ID, else `.sphinx`.
    /// 2. For a merged contact (`link != nil`):
    ///    a. Explicit per-message override in the composer → use that transport.
    ///    b. `link.defaultTransport` is `.sphinx` or `.signal` → use that transport.
    ///    c. `link.defaultTransport` is `.lastUsed` → use the transport of the
    ///       newest non-control, non-deleted message in the merged timeline,
    ///       falling back to `.sphinx` if none exists.
    public static func resolve(
        chat: String,
        link: ContactLink?,
        latestMessageTransport: MessageTransport?,
        composerOverride: MessageTransport? = nil
    ) -> MessageTransport {
        guard let link else {
            return SignalChatID.isSignal(chat) ? .signal : .sphinx
        }
        if let composerOverride {
            return composerOverride
        }
        switch link.defaultTransport {
        case .sphinx:
            return .sphinx
        case .signal:
            return .signal
        case .lastUsed:
            return latestMessageTransport ?? .sphinx
        }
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
    /// that transport sends to (`sphinxPubkey` or `signalChatId`).
    public static func targetChatId(
        for chat: String,
        link: ContactLink?,
        transport: MessageTransport
    ) -> String {
        guard let link else { return chat }
        switch transport {
        case .sphinx: return link.sphinxPubkey
        case .signal: return link.signalChatId
        }
    }
}
