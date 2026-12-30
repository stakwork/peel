import Foundation

/// The highest `chat.db` row already handled, so a restart neither resends nor skips.
public struct ReadCursor: Codable, Equatable, Sendable {
    public private(set) var lastRowID: Int64?
    public init(lastRowID: Int64? = nil) { self.lastRowID = lastRowID }

    /// Sets the starting point once: the first run forwards nothing from before it.
    public mutating func start(at rowID: Int64) {
        if lastRowID == nil { lastRowID = rowID }
    }

    /// Only ever forward.
    public mutating func advance(to rowID: Int64) {
        if let last = lastRowID, rowID <= last { return }
        lastRowID = rowID
    }
}

/// Which Sphinx accounts may send through the bridge, and where messages go.
/// This version pairs one account: `pair` replaces it.
public struct AllowList: Codable, Equatable, Sendable {
    public private(set) var pubkeys: [String] = []
    public init() {}

    private static func normal(_ key: String) -> String { key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    public var recipient: String? { pubkeys.first }
    public func permits(_ pubkey: String) -> Bool { pubkeys.contains(Self.normal(pubkey)) }
    public mutating func pair(_ pubkey: String) {
        let key = Self.normal(pubkey)
        pubkeys = key.isEmpty ? [] : [key]
    }
    public mutating func unpair() { pubkeys = [] }
}

/// What a reply needs to know about an iMessage chat.
public struct ChatInfo: Codable, Equatable, Sendable {
    public var address: String
    public var isGroup: Bool
    public var label: String
}

/// The map between Sphinx threads and iMessage chats. Each chat gets one
/// thread in the DM: its first forwarded message is the thread's root, the
/// rest go in it. A reply is matched by its thread (or the message it
/// answers) to the chat. A sent message's uuid is only known from the
/// engine's own event, which may come before or after the send returns, so
/// both orders resolve (`forwarded` and `sent`).
public struct ThreadBook: Codable, Equatable, Sendable {
    public private(set) var rootByChat: [String: String] = [:]
    public private(set) var chatByMessage: [String: String] = [:]
    public private(set) var chats: [String: ChatInfo] = [:]
    private var pending: [String: String] = [:]
    private var seen: [String: String] = [:]

    enum CodingKeys: String, CodingKey { case rootByChat, chatByMessage, chats }

    public init() {}

    public func root(for chat: String) -> String? { rootByChat[chat] }
    public func info(for chat: String) -> ChatInfo? { chats[chat] }
    public mutating func update(_ info: ChatInfo, for chat: String) { chats[chat] = info }

    /// The chat a Sphinx message in `thread`, or answering `reply`, belongs to.
    public func chat(thread: String?, reply: String?) -> String? {
        if let thread, let chat = chatByMessage[thread] { return chat }
        if let reply, let chat = chatByMessage[reply] { return chat }
        return nil
    }

    /// A message of `chat` went out under `tag`.
    public mutating func forwarded(tag: String?, chat: String) {
        guard let tag else { return }
        if let uuid = seen.removeValue(forKey: tag) { link(uuid, chat) } else { pending[tag] = chat }
    }

    /// The engine reported one of its own messages.
    public mutating func sent(tag: String?, uuid: String?) {
        guard let tag, let uuid else { return }
        if let chat = pending.removeValue(forKey: tag) {
            link(uuid, chat)
        } else {
            if seen.count > 1000 { seen.removeAll() }
            seen[tag] = uuid
        }
    }

    private mutating func link(_ uuid: String, _ chat: String) {
        chatByMessage[uuid] = chat
        if rootByChat[chat] == nil { rootByChat[chat] = uuid }
    }
}

public struct BridgeState: Codable, Equatable, Sendable {
    public var version = 1
    public var cursor = ReadCursor()
    public var allow = AllowList()
    public var threads = ThreadBook()
    public init() {}
}

/// The state as an owner-only JSON file.
public struct StateStore: Sendable {
    public let url: URL
    public init(url: URL) { self.url = url }

    public func load() throws -> BridgeState {
        guard FileManager.default.fileExists(atPath: url.path) else { return BridgeState() }
        return try JSONDecoder().decode(BridgeState.self, from: Data(contentsOf: url))
    }

    public func save(_ state: BridgeState) throws {
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(state).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
