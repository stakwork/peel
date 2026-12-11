import CryptoKit
import Foundation
import GRDB

/// Which messaging transport owns a contact, message, or chat state row
/// (plan.md Contracts §1). Existing Sphinx rows default to `.sphinx`.
public enum MessageTransport: String, Codable, Sendable, Hashable, CaseIterable {
    case sphinx
    case signal
    case nostr
}

/// Default send transport for a merged contact (`contact_link.defaultTransport`,
/// plan.md Contracts §2).
public enum DefaultTransport: String, Codable, Sendable, Hashable, CaseIterable {
    case sphinx
    case signal
    case nostr
    case lastUsed = "last_used"

    /// The concrete `MessageTransport` when this default targets a specific app,
    /// or nil for `.lastUsed`.
    public var concreteTransport: MessageTransport? {
        switch self {
        case .sphinx: return .sphinx
        case .signal: return .signal
        case .nostr: return .nostr
        case .lastUsed: return nil
        }
    }
}

/// Canonical Signal chat ID namespacing shared across `peel` and `peel-android`
/// (plan.md Contracts §1):
/// - 1:1 chats:   `signal:dm:<aci-uuid>` (E.164 fallback only before ACI resolution)
/// - Group chats: `signal:group:<base64-group-id>`
public enum SignalChatID {
    public static let dmPrefix = "signal:dm:"
    public static let groupPrefix = "signal:group:"

    public static func dm(_ recipient: String) -> String {
        let trimmed = recipient.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix(dmPrefix) ? trimmed : "\(dmPrefix)\(trimmed)"
    }

    public static func group(_ groupId: String) -> String {
        let trimmed = groupId.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix(groupPrefix) ? trimmed : "\(groupPrefix)\(trimmed)"
    }

    public static func isDM(_ chat: String) -> Bool {
        chat.hasPrefix(dmPrefix) && chat.count > dmPrefix.count
    }

    public static func isGroup(_ chat: String) -> Bool {
        chat.hasPrefix(groupPrefix) && chat.count > groupPrefix.count
    }

    public static func isSignal(_ chat: String) -> Bool {
        isDM(chat) || isGroup(chat)
    }

    /// The underlying recipient (ACI/number) or base64 group ID, or nil if not a Signal chat ID.
    public static func identifier(from chat: String) -> String? {
        if isDM(chat) { return String(chat.dropFirst(dmPrefix.count)) }
        if isGroup(chat) { return String(chat.dropFirst(groupPrefix.count)) }
        return nil
    }
}

/// Canonical Nostr chat ID namespacing shared across `peel`, `peel-android`,
/// and `home/nostr/` (plan.md Contracts §1):
/// - 1:1 DMs:                 `nostr:dm:<64-char-lowercase-hex-pubkey>`
/// - NIP-17 private groups:   `nostr:group:<sha256-of-sorted-participant-pubkeys>`
/// - NIP-29 relay groups:     `nostr:nip29:<relay-host>/<group-id>`
public enum NostrChatID {
    public static let dmPrefix = "nostr:dm:"
    public static let groupPrefix = "nostr:group:"
    public static let nip29Prefix = "nostr:nip29:"

    public static func isValidHex64(_ value: String) -> Bool {
        guard value.count == 64 else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (48...57).contains(v) || (97...102).contains(v)
        }
    }

    /// Normalizes a 64-char hex pubkey (case-insensitive) to lowercase hex, or returns nil.
    public static func normalizeHexPubkey(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return isValidHex64(trimmed) ? trimmed : nil
    }

    public static func dm(_ pubkey: String) -> String {
        let trimmed = pubkey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasPrefix(dmPrefix) {
            return trimmed
        }
        return "\(dmPrefix)\(trimmed)"
    }

    /// Computes the deterministic NIP-17 private group chat ID by hashing
    /// sorted unique lowercase hex participant pubkeys joined by `,`
    /// (matching `home/nostr/normalize.mjs:chatIdForPrivateGroup`).
    public static func privateGroup(participants: [String]) -> String? {
        let unique = Array(Set(participants.compactMap(normalizeHexPubkey))).sorted()
        guard unique.count >= 2 else { return nil }
        let digest = SHA256.hash(data: Data(unique.joined(separator: ",").utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "\(groupPrefix)\(hex)"
    }

    public static func group(_ hash: String) -> String {
        let trimmed = hash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.hasPrefix(groupPrefix) ? trimmed : "\(groupPrefix)\(trimmed)"
    }

    public static func nip29(relayHost: String, groupId: String) -> String {
        let host = normalizeRelayHost(relayHost) ?? relayHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let gid = groupId.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(nip29Prefix)\(host)/\(gid)"
    }

    public static func normalizeRelayHost(_ relayUrlOrHost: String) -> String? {
        let trimmed = relayUrlOrHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withScheme = trimmed.contains("://") ? trimmed : "wss://\(trimmed)"
        guard let components = URLComponents(string: withScheme),
              let host = components.host?.lowercased(), !host.isEmpty else { return nil }
        if let port = components.port {
            return "\(host):\(port)"
        }
        return host
    }

    public static func isDM(_ chat: String) -> Bool {
        guard chat.hasPrefix(dmPrefix) else { return false }
        return isValidHex64(String(chat.dropFirst(dmPrefix.count)))
    }

    public static func isPrivateGroup(_ chat: String) -> Bool {
        guard chat.hasPrefix(groupPrefix) else { return false }
        return isValidHex64(String(chat.dropFirst(groupPrefix.count)))
    }

    public static func isNip29(_ chat: String) -> Bool {
        nip29Parts(from: chat) != nil
    }

    public static func isGroup(_ chat: String) -> Bool {
        isPrivateGroup(chat) || isNip29(chat)
    }

    public static func isNostr(_ chat: String) -> Bool {
        isDM(chat) || isPrivateGroup(chat) || isNip29(chat)
    }

    /// Returns the 64-char lowercase hex pubkey for a `nostr:dm:` chat ID.
    public static func pubkey(from chat: String) -> String? {
        guard isDM(chat) else { return nil }
        return String(chat.dropFirst(dmPrefix.count))
    }

    /// Returns the 64-char lowercase hex hash for a `nostr:group:` chat ID.
    public static func privateGroupHash(from chat: String) -> String? {
        guard isPrivateGroup(chat) else { return nil }
        return String(chat.dropFirst(groupPrefix.count))
    }

    /// Returns `(relayHost, groupId)` for a `nostr:nip29:` chat ID.
    public static func nip29Parts(from chat: String) -> (relayHost: String, groupId: String)? {
        guard chat.hasPrefix(nip29Prefix) else { return nil }
        let rest = String(chat.dropFirst(nip29Prefix.count))
        guard let slash = rest.firstIndex(of: "/") else { return nil }
        let host = String(rest[..<slash])
        let groupId = String(rest[rest.index(after: slash)...])
        guard !host.isEmpty, !groupId.isEmpty, !groupId.contains("/") else { return nil }
        return (host.lowercased(), groupId)
    }
}

/// A NIP-30 custom emoji tag (`["emoji", shortcode, url]`), stored in `message.stickerJSON`
/// on Nostr messages.
public struct NostrCustomEmoji: Codable, Sendable, Equatable, Hashable {
    public var shortcode: String
    public var url: String

    public init(shortcode: String, url: String) {
        self.shortcode = shortcode
        self.url = url
    }
}

/// A single emoji reaction on a Signal message (`message.reactionsJSON`).
public struct SignalReaction: Codable, Sendable, Equatable, Hashable {
    public var emoji: String
    public var sender: String
    public var timestamp: Int64

    public init(emoji: String, sender: String, timestamp: Int64) {
        self.emoji = emoji
        self.sender = sender
        self.timestamp = timestamp
    }
}

/// Metadata for a Signal sticker message (`message.stickerJSON`).
public struct SignalSticker: Codable, Sendable, Equatable, Hashable {
    public var packId: String
    public var stickerId: Int

    public init(packId: String, stickerId: Int) {
        self.packId = packId
        self.stickerId = stickerId
    }
}

/// Metadata for a Signal or Nostr attachment stored on the relay (`message.signalAttachmentsJSON`).
public struct SignalAttachmentRef: Codable, Sendable, Equatable, Hashable {
    public var id: String?
    public var url: String?
    public var mimeType: String
    public var filename: String?
    public var size: Int64?
    public var width: Int?
    public var height: Int?
    public var voiceNote: Bool
    public var caption: String?
    public var sha256: String?
    public var localPath: String?

    public init(
        id: String?,
        url: String? = nil,
        mimeType: String = "application/octet-stream",
        filename: String? = nil,
        size: Int64? = nil,
        width: Int? = nil,
        height: Int? = nil,
        voiceNote: Bool = false,
        caption: String? = nil,
        sha256: String? = nil,
        localPath: String? = nil
    ) {
        self.id = id
        self.url = url
        self.mimeType = mimeType
        self.filename = filename
        self.size = size
        self.width = width
        self.height = height
        self.voiceNote = voiceNote
        self.caption = caption
        self.sha256 = sha256
        self.localPath = localPath
    }

    enum CodingKeys: String, CodingKey {
        case id, url, mimeType, filename, size, width, height, voiceNote, caption, sha256, localPath
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id)
        url = try c.decodeIfPresent(String.self, forKey: .url)
        mimeType = try c.decodeIfPresent(String.self, forKey: .mimeType) ?? "application/octet-stream"
        filename = try c.decodeIfPresent(String.self, forKey: .filename)
        size = try c.decodeIfPresent(Int64.self, forKey: .size)
        width = try c.decodeIfPresent(Int.self, forKey: .width)
        height = try c.decodeIfPresent(Int.self, forKey: .height)
        voiceNote = try c.decodeIfPresent(Bool.self, forKey: .voiceNote) ?? false
        caption = try c.decodeIfPresent(String.self, forKey: .caption)
        sha256 = try c.decodeIfPresent(String.self, forKey: .sha256)
        localPath = try c.decodeIfPresent(String.self, forKey: .localPath)
    }
}

/// A merged multi-transport contact (`contact_link` table, v47, plan.md Contracts §2).
///
/// Holds any 2 or 3 linked endpoints across Sphinx, Signal, and Nostr.
/// `unifiedId` equals `sphinxPubkey` when Sphinx is linked so existing Sphinx
/// deep links keep working, otherwise the primary linked chat ID (`signalChatId`,
/// else `nostrChatId`). Synced across Mac, iPhone, and Android under `Preference`
/// key `peel.contact_links` (with backward-compatible reads from `peel.signal_links`).
public struct ContactLink: Codable, Sendable, Identifiable, Equatable, Hashable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "contact_link"

    public var unifiedId: String
    public var sphinxPubkey: String?
    public var signalChatId: String?
    public var nostrChatId: String?
    public var defaultTransport: DefaultTransport
    /// Epoch milliseconds, for last-write-wins preference sync.
    public var updatedAt: Int64

    public var id: String { unifiedId }

    /// The concrete transports linked on this contact, in canonical priority order.
    public var linkedTransports: [MessageTransport] {
        var result: [MessageTransport] = []
        if sphinxPubkey != nil { result.append(.sphinx) }
        if signalChatId != nil { result.append(.signal) }
        if nostrChatId != nil { result.append(.nostr) }
        return result
    }

    /// All concrete chat IDs linked on this contact, in canonical priority order.
    public var chatIDs: [String] {
        [sphinxPubkey, signalChatId, nostrChatId].compactMap { $0 }
    }

    public func supports(_ transport: MessageTransport) -> Bool {
        chatId(for: transport) != nil
    }

    public func chatId(for transport: MessageTransport) -> String? {
        switch transport {
        case .sphinx: return sphinxPubkey
        case .signal: return signalChatId
        case .nostr: return nostrChatId
        }
    }

    public func contains(_ chat: String) -> Bool {
        unifiedId == chat || sphinxPubkey == chat || signalChatId == chat || nostrChatId == chat
    }

    public init(
        unifiedId: String? = nil,
        sphinxPubkey: String? = nil,
        signalChatId: String? = nil,
        nostrChatId: String? = nil,
        defaultTransport: DefaultTransport = .lastUsed,
        updatedAt: Int64 = Date.now.millisecondsSince1970
    ) {
        self.unifiedId = unifiedId ?? sphinxPubkey ?? signalChatId ?? nostrChatId ?? ""
        self.sphinxPubkey = sphinxPubkey
        self.signalChatId = signalChatId
        self.nostrChatId = nostrChatId
        self.defaultTransport = defaultTransport
        self.updatedAt = updatedAt
    }
}

/// What Peel syncs in the account's encrypted preferences file for each merged
/// multi-transport contact (`peel.contact_links`, identifier = `unifiedId`),
/// or a tombstone when unmerged so unlinks propagate across Mac, iPhone, and Android.
public enum SyncedContactLink: Sendable, Equatable {
    public struct Entry: Sendable, Equatable {
        public var sphinxPubkey: String?
        public var signalChatId: String?
        public var nostrChatId: String?
        public var defaultTransport: DefaultTransport

        public init(
            sphinxPubkey: String? = nil,
            signalChatId: String? = nil,
            nostrChatId: String? = nil,
            defaultTransport: DefaultTransport = .lastUsed
        ) {
            self.sphinxPubkey = sphinxPubkey
            self.signalChatId = signalChatId
            self.nostrChatId = nostrChatId
            self.defaultTransport = defaultTransport
        }

        public var endpointCount: Int {
            (sphinxPubkey != nil ? 1 : 0) + (signalChatId != nil ? 1 : 0) + (nostrChatId != nil ? 1 : 0)
        }

        public var canonicalUnifiedId: String? {
            sphinxPubkey ?? signalChatId ?? nostrChatId
        }
    }

    case linked(Entry)
    case unlinked

    private struct Payload: Codable {
        var unlinked: Bool?
        var sphinxPubkey: String?
        var signalChatId: String?
        var nostrChatId: String?
        var defaultTransport: String?
    }

    init?(item value: JSONValue) {
        guard case .string(let text) = value,
              let data = text.data(using: .utf8),
              let payload = try? JSONDecoder().decode(Payload.self, from: data) else { return nil }
        if payload.unlinked == true {
            self = .unlinked
            return
        }
        let sphinx = payload.sphinxPubkey?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        if let sphinx, SignalChatID.isSignal(sphinx) || NostrChatID.isNostr(sphinx) { return nil }

        let signal = payload.signalChatId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        if let signal, !SignalChatID.isDM(signal) { return nil }

        let nostr = payload.nostrChatId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        if let nostr, !NostrChatID.isDM(nostr) { return nil }

        let entry = Entry(
            sphinxPubkey: sphinx,
            signalChatId: signal,
            nostrChatId: nostr,
            defaultTransport: payload.defaultTransport.flatMap(DefaultTransport.init(rawValue:)) ?? .lastUsed
        )
        guard entry.endpointCount >= 2 else { return nil }
        self = .linked(entry)
    }

    func item() throws -> JSONValue {
        let payload: Payload
        switch self {
        case .unlinked:
            payload = Payload(unlinked: true)
        case .linked(let entry):
            if let sphinx = entry.sphinxPubkey, sphinx.isEmpty || SignalChatID.isSignal(sphinx) || NostrChatID.isNostr(sphinx) {
                throw UnwritablePreference(key: Preferences.contactLinksKey)
            }
            if let signal = entry.signalChatId, !SignalChatID.isDM(signal) {
                throw UnwritablePreference(key: Preferences.contactLinksKey)
            }
            if let nostr = entry.nostrChatId, !NostrChatID.isDM(nostr) {
                throw UnwritablePreference(key: Preferences.contactLinksKey)
            }
            guard entry.endpointCount >= 2 else {
                throw UnwritablePreference(key: Preferences.contactLinksKey)
            }
            payload = Payload(
                sphinxPubkey: entry.sphinxPubkey,
                signalChatId: entry.signalChatId,
                nostrChatId: entry.nostrChatId,
                defaultTransport: entry.defaultTransport.rawValue
            )
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let text = String(decoding: try encoder.encode(payload), as: UTF8.self)
        return .string(text)
    }
}

/// Legacy v46 preference encoding (`peel.signal_links`), kept for backward-compatible
/// reading from older devices during upgrade to `peel.contact_links`.
public enum SyncedSignalLink: Sendable, Equatable {
    public struct Entry: Sendable, Equatable {
        public var sphinxPubkey: String
        public var signalChatId: String
        public var defaultTransport: DefaultTransport

        public init(sphinxPubkey: String, signalChatId: String, defaultTransport: DefaultTransport = .lastUsed) {
            self.sphinxPubkey = sphinxPubkey
            self.signalChatId = signalChatId
            self.defaultTransport = defaultTransport
        }
    }

    case linked(Entry)
    case unlinked

    private struct Payload: Codable {
        var unlinked: Bool?
        var sphinxPubkey: String?
        var signalChatId: String?
        var defaultTransport: String?
    }

    init?(item value: JSONValue) {
        guard case .string(let text) = value,
              let data = text.data(using: .utf8),
              let payload = try? JSONDecoder().decode(Payload.self, from: data) else { return nil }
        if payload.unlinked == true {
            self = .unlinked
            return
        }
        guard let sphinxPubkey = payload.sphinxPubkey?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sphinxPubkey.isEmpty,
              let signalChatId = payload.signalChatId?.trimmingCharacters(in: .whitespacesAndNewlines),
              SignalChatID.isDM(signalChatId) else { return nil }
        let mode = payload.defaultTransport.flatMap(DefaultTransport.init(rawValue:)) ?? .lastUsed
        self = .linked(Entry(sphinxPubkey: sphinxPubkey, signalChatId: signalChatId, defaultTransport: mode))
    }

    func item() throws -> JSONValue {
        let payload: Payload
        switch self {
        case .unlinked:
            payload = Payload(unlinked: true)
        case .linked(let entry):
            guard !entry.sphinxPubkey.isEmpty, SignalChatID.isDM(entry.signalChatId) else {
                throw UnwritablePreference(key: Preferences.signalLinksKey)
            }
            payload = Payload(
                sphinxPubkey: entry.sphinxPubkey,
                signalChatId: entry.signalChatId,
                defaultTransport: entry.defaultTransport.rawValue
            )
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let text = String(decoding: try encoder.encode(payload), as: UTF8.self)
        return .string(text)
    }
}
