import Foundation

/// One row of Messages' `chat.db`, joined to its handle and chat, as read.
public struct RawMessageRow: Sendable, Equatable {
    public var rowID: Int64
    public var guid: String
    public var text: String?
    public var attributedBody: Data?
    /// Apple's date: nanoseconds (modern macOS) or seconds since 2001-01-01.
    public var date: Int64
    public var isFromMe: Bool
    public var service: String?
    /// Non-zero for a reaction (tapback) or sticker.
    public var associatedType: Int64
    public var hasAttachments: Bool
    /// Non-zero for group events (someone joined, a rename) rather than text.
    public var itemType: Int64
    public var handle: String?
    public var chatGUID: String?
    public var chatIdentifier: String?
    public var displayName: String?
    public var chatStyle: Int64?

    public init(
        rowID: Int64, guid: String = "", text: String? = nil, attributedBody: Data? = nil, date: Int64 = 0,
        isFromMe: Bool = false, service: String? = "iMessage", associatedType: Int64 = 0, hasAttachments: Bool = false,
        itemType: Int64 = 0, handle: String? = nil, chatGUID: String? = nil, chatIdentifier: String? = nil,
        displayName: String? = nil, chatStyle: Int64? = nil
    ) {
        self.rowID = rowID; self.guid = guid; self.text = text; self.attributedBody = attributedBody
        self.date = date; self.isFromMe = isFromMe; self.service = service; self.associatedType = associatedType
        self.hasAttachments = hasAttachments; self.itemType = itemType; self.handle = handle
        self.chatGUID = chatGUID; self.chatIdentifier = chatIdentifier; self.displayName = displayName
        self.chatStyle = chatStyle
    }
}

/// An incoming iMessage worth forwarding.
public struct IMessage: Sendable, Equatable {
    public var rowID: Int64
    public var guid: String
    public var text: String
    /// Who wrote it: a phone number or an Apple ID.
    public var sender: String
    public var chatGUID: String
    /// The chat's name: a group's title, else the other person's address.
    public var chatLabel: String
    public var isGroup: Bool
    /// What a reply is sent to: the person's address, or a group's chat guid.
    public var address: String
    public var service: String
    /// Milliseconds since 1970.
    public var sentAt: Int64
}

public enum Classification: Sendable, Equatable {
    case deliver(IMessage)
    /// Not something to forward (our own, a reaction, a group event, empty).
    case skip
    /// Not complete yet (its chat is not linked): look again on the next poll.
    case wait
}

public enum MessageClassifier {
    public static let groupStyle: Int64 = 43
    /// How long a row without a chat is waited for before it is given up on.
    public static let waitSeconds: Double = 60
    public static let attachmentNote = "(attachment, not forwarded)"
    private static let appleEpochMillis: Int64 = 978_307_200_000

    /// Apple's date as milliseconds since 1970.
    public static func unixMillis(appleDate raw: Int64) -> Int64 {
        raw > 10_000_000_000 ? raw / 1_000_000 + appleEpochMillis : raw * 1000 + appleEpochMillis
    }

    public static func classify(_ row: RawMessageRow, now: Date = Date()) -> Classification {
        if row.isFromMe || row.associatedType != 0 || row.itemType != 0 { return .skip }
        let sentAt = unixMillis(appleDate: row.date)
        guard let chat = row.chatGUID, !chat.isEmpty else {
            return now.timeIntervalSince1970 - Double(sentAt) / 1000 < waitSeconds ? .wait : .skip
        }
        var text = row.text.flatMap { $0.isEmpty ? nil : $0 } ?? TypedStream.text(in: row.attributedBody) ?? ""
        text = text.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            guard row.hasAttachments else { return .skip }
            text = attachmentNote
        }
        let isGroup = row.chatStyle == groupStyle
        let other = row.chatIdentifier ?? row.handle
        let named = row.displayName.flatMap { $0.isEmpty ? nil : $0 }
        guard let address = isGroup ? chat : other else { return .skip }
        return .deliver(IMessage(
            rowID: row.rowID, guid: row.guid, text: text, sender: row.handle ?? other ?? "unknown",
            chatGUID: chat, chatLabel: named ?? other ?? "unknown", isGroup: isGroup, address: address,
            service: row.service ?? "iMessage", sentAt: sentAt
        ))
    }
}
