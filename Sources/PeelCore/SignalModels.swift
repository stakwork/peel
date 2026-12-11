import Foundation
import GRDB

/// Which messaging transport owns a contact, message, or chat state row
/// (plan.md Contracts §1). Existing Sphinx rows default to `.sphinx`.
public enum MessageTransport: String, Codable, Sendable, Hashable, CaseIterable {
    case sphinx
    case signal
}

/// Default send transport for a merged contact (`contact_link.defaultTransport`,
/// plan.md Contracts §2).
public enum DefaultTransport: String, Codable, Sendable, Hashable, CaseIterable {
    case sphinx
    case signal
    case lastUsed = "last_used"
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

/// Metadata for a Signal attachment stored on the relay (`message.signalAttachmentsJSON`).
public struct SignalAttachmentRef: Codable, Sendable, Equatable, Hashable {
    public var id: String?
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
        case id, mimeType, filename, size, width, height, voiceNote, caption, sha256, localPath
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id)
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

/// A merged Sphinx + Signal contact (`contact_link` table, plan.md Contracts §2).
///
/// `unifiedId` equals `sphinxPubkey` when merged with a Sphinx contact so existing
/// Sphinx deep links keep working. Synced across Mac, iPhone, and Android under
/// `Preference` key `peel.signal_links`.
public struct ContactLink: Codable, Sendable, Identifiable, Equatable, Hashable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "contact_link"

    public var unifiedId: String
    public var sphinxPubkey: String
    public var signalChatId: String
    public var defaultTransport: DefaultTransport
    /// Epoch milliseconds, for last-write-wins preference sync.
    public var updatedAt: Int64

    public var id: String { unifiedId }

    public init(
        unifiedId: String? = nil,
        sphinxPubkey: String,
        signalChatId: String,
        defaultTransport: DefaultTransport = .lastUsed,
        updatedAt: Int64 = Date.now.millisecondsSince1970
    ) {
        self.unifiedId = unifiedId ?? sphinxPubkey
        self.sphinxPubkey = sphinxPubkey
        self.signalChatId = signalChatId
        self.defaultTransport = defaultTransport
        self.updatedAt = updatedAt
    }
}

/// What Peel syncs in the account's encrypted preferences file for each merged
/// contact (`peel.signal_links`, identifier = `unifiedId`), or a tombstone when
/// unmerged so unlinks propagate across Mac, iPhone, and Android.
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
