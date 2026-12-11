import Foundation
import PeelCore
import PeelNostr
import PeelSignal
import PeelUI

extension AppModel {
    /// Registers the modular `PeelSignal` and `PeelNostr` plugin factories with `protocols`.
    /// Zero runtime cost: neither plugin is instantiated until its ID is in `peel.enabled_protocols`.
    func registerMessagingPlugins() async {
        await protocols.register(descriptor: .signal) {
            SignalMessagingPlugin()
        }
        await protocols.register(descriptor: .nostr) {
            NostrMessagingPlugin()
        }
    }

    /// The active `SignalStore` when the Signal plugin is enabled, or `nil` when disabled.
    func activeSignalStore() async -> SignalStore? {
        guard let plugin = await protocols.activePlugin(for: .signal) as? SignalMessagingPlugin else {
            return nil
        }
        return plugin.store
    }

    /// The active `NostrStore` when the Nostr plugin is enabled, or `nil` when disabled.
    func activeNostrStore() async -> NostrStore? {
        guard let plugin = await protocols.activePlugin(for: .nostr) as? NostrMessagingPlugin else {
            return nil
        }
        return plugin.store
    }

    @discardableResult
    func leaveNostrGroup(_ chatId: String) async -> Bool {
        guard NostrChatID.isNip29(chatId),
              let plugin = await protocols.activePlugin(for: .nostr) as? NostrMessagingPlugin else {
            return false
        }
        let ok = await plugin.leaveNip29Group(chatId: chatId)
        if !ok, let problem = plugin.store?.problem {
            conversationNotices[chatId] = problem
        }
        return ok
    }
}
