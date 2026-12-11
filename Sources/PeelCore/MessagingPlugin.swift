import Foundation

/// Identifiers for optional messaging transport plugins (plan.md Contracts §2).
/// Matches the raw values of `MessageTransport` for non-Sphinx transports.
public enum MessagingProtocolID: String, Codable, Sendable, Hashable, CaseIterable, Identifiable, Comparable {
    case signal = "signal"
    case nostr = "nostr"

    public var id: String { rawValue }

    /// The corresponding `MessageTransport` value in core storage and routing.
    public var transport: MessageTransport {
        switch self {
        case .signal: .signal
        case .nostr: .nostr
        }
    }

    /// Maps a core `MessageTransport` to its optional plugin ID, or `nil` for core Sphinx.
    public init?(transport: MessageTransport) {
        switch transport {
        case .sphinx: return nil
        case .signal: self = .signal
        case .nostr: self = .nostr
        }
    }

    public static func < (lhs: MessagingProtocolID, rhs: MessagingProtocolID) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Account-synced set of enabled optional messaging protocols (`peel.enabled_protocols`,
/// plan.md Contracts §1). Empty by default so Peel stays pure-Sphinx until the user
/// opts into a protocol from Profile.
public struct EnabledProtocols: Sendable, Equatable, Codable {
    /// Canonical sorted, deduplicated list of enabled protocol IDs.
    public var protocols: [MessagingProtocolID]
    /// Milliseconds since Unix epoch when this set was last updated.
    public var updatedAt: Int64

    /// Default pure-Sphinx state: no optional protocols enabled.
    public static let empty = EnabledProtocols(protocols: [], updatedAt: 0)

    public init(protocols: [MessagingProtocolID], updatedAt: Int64 = 0) {
        self.protocols = Array(Set(protocols)).sorted()
        self.updatedAt = max(0, updatedAt)
    }

    public var protocolSet: Set<MessagingProtocolID> {
        Set(protocols)
    }

    /// Concrete `MessageTransport`s permitted in active chat lists and search:
    /// always includes core `.sphinx` plus each enabled optional protocol.
    public var allowedTransports: Set<MessageTransport> {
        var result: Set<MessageTransport> = [.sphinx]
        for id in protocols {
            result.insert(id.transport)
        }
        return result
    }

    public var isEmpty: Bool {
        protocols.isEmpty
    }

    public func contains(_ id: MessagingProtocolID) -> Bool {
        protocols.contains(id)
    }

    public func enabling(_ id: MessagingProtocolID, at now: Date = .now) -> EnabledProtocols {
        var next = protocolSet
        next.insert(id)
        return EnabledProtocols(protocols: Array(next), updatedAt: Self.epochMs(now))
    }

    public func disabling(_ id: MessagingProtocolID, at now: Date = .now) -> EnabledProtocols {
        var next = protocolSet
        next.remove(id)
        return EnabledProtocols(protocols: Array(next), updatedAt: Self.epochMs(now))
    }

    private static func epochMs(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    private struct Payload: Codable {
        var protocols: [String]
        var updatedAt: Int64?
    }

    init?(item value: JSONValue) {
        guard case .string(let text) = value,
              let data = text.data(using: .utf8),
              let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            return nil
        }
        // Ignore unknown future protocol IDs so older builds remain forward-compatible.
        let parsed = payload.protocols.compactMap(MessagingProtocolID.init(rawValue:))
        self.init(protocols: parsed, updatedAt: payload.updatedAt ?? 0)
    }

    func item() throws -> JSONValue {
        let payload = Payload(protocols: protocols.map(\.rawValue), updatedAt: updatedAt)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let text = String(decoding: try encoder.encode(payload), as: UTF8.self)
        return .string(text)
    }
}

/// Capabilities declared statically by a messaging protocol plugin.
public struct MessagingPluginCapabilities: OptionSet, Sendable, Hashable, Codable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let directMessages = MessagingPluginCapabilities(rawValue: 1 << 0)
    public static let groupChats     = MessagingPluginCapabilities(rawValue: 1 << 1)
    public static let reactions      = MessagingPluginCapabilities(rawValue: 1 << 2)
    public static let edits          = MessagingPluginCapabilities(rawValue: 1 << 3)
    public static let deletes        = MessagingPluginCapabilities(rawValue: 1 << 4)
    public static let media          = MessagingPluginCapabilities(rawValue: 1 << 5)
    public static let readReceipts   = MessagingPluginCapabilities(rawValue: 1 << 6)
    public static let linkable       = MessagingPluginCapabilities(rawValue: 1 << 7)
}

/// Static catalog metadata for a messaging protocol plugin. Creating descriptors
/// carries zero runtime cost and instantiates no engines, sockets, or sidecars.
public struct MessagingPluginDescriptor: Sendable, Hashable, Identifiable {
    public let id: MessagingProtocolID
    public let displayName: String
    public let subtitle: String
    public let icon: String
    public let capabilities: MessagingPluginCapabilities
    public let requiresSidecar: Bool

    public init(
        id: MessagingProtocolID,
        displayName: String,
        subtitle: String,
        icon: String,
        capabilities: MessagingPluginCapabilities,
        requiresSidecar: Bool = true
    ) {
        self.id = id
        self.displayName = displayName
        self.subtitle = subtitle
        self.icon = icon
        self.capabilities = capabilities
        self.requiresSidecar = requiresSidecar
    }

    /// Standard descriptor for the Signal plugin.
    public static let signal = MessagingPluginDescriptor(
        id: .signal,
        displayName: "Signal",
        subtitle: "Link your Signal account for end-to-end encrypted chats",
        icon: "bubble.left.and.text.bubble.right",
        capabilities: [.directMessages, .groupChats, .reactions, .edits, .deletes, .media, .readReceipts, .linkable],
        requiresSidecar: true
    )

    /// Standard descriptor for the Nostr plugin.
    public static let nostr = MessagingPluginDescriptor(
        id: .nostr,
        displayName: "Nostr",
        subtitle: "Direct messages and relay groups with your Nostr key or bunker",
        icon: "bolt.horizontal.circle",
        capabilities: [.directMessages, .groupChats, .reactions, .deletes, .media, .linkable],
        requiresSidecar: true
    )
}

/// Summary of local data deleted when a messaging protocol is removed and wiped (`d3 = b`).
public struct TransportWipeReport: Sendable, Equatable {
    public var deletedMessages: Int
    public var deletedContacts: Int
    public var deletedChatStates: Int
    public var removedLinks: Int
    public var downgradedLinks: Int
    public var removedMediaDirectory: Bool

    public init(
        deletedMessages: Int = 0,
        deletedContacts: Int = 0,
        deletedChatStates: Int = 0,
        removedLinks: Int = 0,
        downgradedLinks: Int = 0,
        removedMediaDirectory: Bool = false
    ) {
        self.deletedMessages = deletedMessages
        self.deletedContacts = deletedContacts
        self.deletedChatStates = deletedChatStates
        self.removedLinks = removedLinks
        self.downgradedLinks = downgradedLinks
        self.removedMediaDirectory = removedMediaDirectory
    }
}

/// Runtime context passed when activating an enabled messaging plugin.
public struct MessagingPluginContext: Sendable {
    public let storage: Storage
    public let dataDirectory: URL?

    public init(storage: Storage, dataDirectory: URL? = nil) {
        self.storage = storage
        self.dataDirectory = dataDirectory
    }

    /// Returns true when `url` is `https://` or an exact loopback `http://` address
    /// (`127.0.0.1`, `localhost`, `::1`). Shared by `PeelSignal` and `PeelNostr`.
    public static func isAllowedRelayURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty else {
            return false
        }
        if scheme == "https" { return true }
        if scheme == "http" {
            return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
        }
        return false
    }

    /// Validates a relay attachment ID against the safe character set (no path traversal).
    public static func isValidAttachmentID(_ id: String) -> Bool {
        guard (8...128).contains(id.count) else { return false }
        return id.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (48...57).contains(v) || (65...90).contains(v) || (97...122).contains(v) || v == 95 || v == 45
        }
    }
}

/// Contract implemented by each modular messaging transport plugin (`PeelSignal`, `PeelNostr`).
/// Plugins are never instantiated until their `MessagingProtocolID` is enabled by the user.
public protocol MessagingPlugin: AnyObject, Sendable {
    var descriptor: MessagingPluginDescriptor { get }

    /// Activates the plugin: initializes its engine/relay connection and begins live sync.
    func activate(context: MessagingPluginContext) async throws

    /// Stops live sync and sidecars without deleting user data (e.g. app quit or account lock).
    func deactivate() async

    /// Stops live sync and sidecars immediately, unlinks/logs out on the relay, and wipes
    /// all local protocol contacts, messages, `contact_link` entries, cursors, credentials,
    /// and cached media (plan.md `d3 = b`).
    func deactivateAndWipe() async throws

    /// Connects the plugin to a Peel Home box relay endpoint (no-op if already attached to a local sidecar).
    func connectHomeBox(url: URL, token: String) async

    /// Whether the plugin currently has a connected/linked transport engine ready to send.
    var isConnected: Bool { get async }

    /// Local sender identifiers representing "me" on this transport (used for reaction highlights).
    var ownSenderIDs: Set<String> { get async }

    func send(chat: String, text: String, replyTo: String?) async throws
    func send(chat: String, text: String, replyToMessage: Message?) async throws
    func sendAttachment(
        chat: String,
        data: Data,
        mimeType: String,
        filename: String,
        caption: String?,
        replyToMessage: Message?
    ) async throws
    func edit(message: Message, text: String) async throws
    func react(chat: String, messageId: String, emoji: String, remove: Bool) async throws
    func react(to message: Message, emoji: String, remove: Bool) async throws
    func delete(chat: String, messageId: String) async throws
    func delete(message: Message) async throws
    func markRead(chat: String) async throws
    func downloadMedia(chat: String, attachmentId: String) async throws -> Data
    func downloadAttachment(for message: Message) async throws -> URL
}

public extension MessagingPlugin {
    func deactivate() async {}

    func connectHomeBox(url: URL, token: String) async {}

    var isConnected: Bool {
        get async { false }
    }

    var ownSenderIDs: Set<String> {
        get async { [] }
    }

    func send(chat: String, text: String, replyTo: String?) async throws {
        throw PeelError("\(descriptor.displayName) does not support sending messages.")
    }

    func send(chat: String, text: String, replyToMessage: Message?) async throws {
        try await send(chat: chat, text: text, replyTo: replyToMessage?.uuid)
    }

    func sendAttachment(
        chat: String,
        data: Data,
        mimeType: String,
        filename: String,
        caption: String?,
        replyToMessage: Message?
    ) async throws {
        throw PeelError("\(descriptor.displayName) does not support sending attachments.")
    }

    func edit(message: Message, text: String) async throws {
        throw PeelError("\(descriptor.displayName) does not support editing messages.")
    }

    func react(chat: String, messageId: String, emoji: String, remove: Bool) async throws {
        throw PeelError("\(descriptor.displayName) does not support reactions.")
    }

    func react(to message: Message, emoji: String, remove: Bool) async throws {
        guard let messageId = message.nostrEventId ?? message.signalTimestamp.map(String.init) ?? message.uuid else {
            throw PeelError("\(descriptor.displayName) message is missing an identifier.")
        }
        try await react(chat: message.chat, messageId: messageId, emoji: emoji, remove: remove)
    }

    func delete(chat: String, messageId: String) async throws {
        throw PeelError("\(descriptor.displayName) does not support deleting messages.")
    }

    func delete(message: Message) async throws {
        guard let messageId = message.nostrEventId ?? message.signalTimestamp.map(String.init) ?? message.uuid else {
            throw PeelError("\(descriptor.displayName) message is missing an identifier.")
        }
        try await delete(chat: message.chat, messageId: messageId)
    }

    func markRead(chat: String) async throws {}

    func downloadMedia(chat: String, attachmentId: String) async throws -> Data {
        throw PeelError("\(descriptor.displayName) does not support downloading media.")
    }

    func downloadAttachment(for message: Message) async throws -> URL {
        throw PeelError("\(descriptor.displayName) does not support downloading attachments.")
    }
}

/// Manages registered messaging protocol plugin factories and active plugin instances.
///
/// Zero-overhead invariant: registering a factory stores only its static descriptor and
/// closure. No plugin is instantiated or activated until its `MessagingProtocolID` is
/// explicitly enabled. Removing a protocol tears down the active instance via
/// `deactivateAndWipe()`.
public actor ProtocolRegistry {
    private struct Registration: Sendable {
        let descriptor: MessagingPluginDescriptor
        let factory: @Sendable () -> any MessagingPlugin
    }

    private var registrations: [MessagingProtocolID: Registration] = [:]
    private var activePlugins: [MessagingProtocolID: any MessagingPlugin] = [:]

    public init() {}

    /// Registers a plugin factory under its descriptor's ID without instantiating it.
    public func register(
        descriptor: MessagingPluginDescriptor,
        factory: @escaping @Sendable () -> any MessagingPlugin
    ) {
        registrations[descriptor.id] = Registration(descriptor: descriptor, factory: factory)
    }

    /// All registered plugin descriptors, sorted by protocol ID. Does not instantiate any plugin.
    public var availableDescriptors: [MessagingPluginDescriptor] {
        registrations.values
            .map(\.descriptor)
            .sorted { $0.id < $1.id }
    }

    /// The static descriptor for `id`, if registered.
    public func descriptor(for id: MessagingProtocolID) -> MessagingPluginDescriptor? {
        registrations[id]?.descriptor
    }

    /// The set of currently active protocol IDs.
    public var activeProtocolIDs: Set<MessagingProtocolID> {
        Set(activePlugins.keys)
    }

    /// Whether `id` currently has an active plugin instance.
    public func isActive(_ id: MessagingProtocolID) -> Bool {
        activePlugins[id] != nil
    }

    /// Returns the active plugin instance for `id`, or `nil` if disabled/not yet activated.
    public func activePlugin(for id: MessagingProtocolID) -> (any MessagingPlugin)? {
        activePlugins[id]
    }

    /// Lazily instantiates and activates the plugin for `id` if not already active.
    /// If `activate(context:)` throws, the failed instance is not retained.
    @discardableResult
    public func activate(_ id: MessagingProtocolID, context: MessagingPluginContext) async throws -> any MessagingPlugin {
        if let existing = activePlugins[id] {
            return existing
        }
        guard let registration = registrations[id] else {
            throw PeelError("Messaging protocol '\(id.rawValue)' is not registered.")
        }
        let plugin = registration.factory()
        try await plugin.activate(context: context)
        activePlugins[id] = plugin
        return plugin
    }

    /// Deactivates and wipes the plugin for `id` (unlinking and deleting local protocol data).
    /// No-op if `id` is not currently active.
    public func deactivateAndWipe(_ id: MessagingProtocolID) async throws {
        guard let plugin = activePlugins.removeValue(forKey: id) else { return }
        try await plugin.deactivateAndWipe()
    }

    /// Reconciles active plugins against `enabled`:
    /// - Deactivates and wipes any active plugin no longer in `enabled`.
    /// - Lazily instantiates and activates any registered plugin in `enabled` not yet active.
    /// - Never instantiates plugins that are not in `enabled`.
    public func reconcile(enabled: Set<MessagingProtocolID>, context: MessagingPluginContext) async throws {
        let toRemove = activePlugins.keys.filter { !enabled.contains($0) }.sorted()
        for id in toRemove {
            try await deactivateAndWipe(id)
        }
        let toActivate = enabled.filter { registrations[$0] != nil && activePlugins[$0] == nil }.sorted()
        for id in toActivate {
            _ = try await activate(id, context: context)
        }
    }

    /// Stops all active plugins without wiping user data (for account close / app shutdown).
    public func deactivateAll() async {
        let plugins = activePlugins.values
        activePlugins.removeAll()
        for plugin in plugins {
            await plugin.deactivate()
        }
    }
}
