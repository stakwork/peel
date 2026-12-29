import Foundation
import GRDB

/// A tribe this account has joined, created or left. The tribe itself is a
/// contact in core state (its pubkey and route, no contact key); everything
/// here comes from the tribes server's registry or from the join.
public struct Tribe: Codable, Sendable, Identifiable, Equatable, FetchableRecord, PersistableRecord {
    public var pubkey: String
    public var name: String?
    public var photoURL: String?
    public var summary: String?
    /// The tribes server that lists this tribe, as `host[:port]`.
    public var host: String?
    /// Charged by the tribe on every message, in msat.
    public var pricePerMessageMsat: Int64
    /// Staked with every message and paid back later, in msat.
    public var escrowMsat: Int64
    public var isPrivate: Bool
    /// Only the owner can ask the tribes server for the member list.
    public var isOwner: Bool
    /// Leaving does not remove the member on the server, so a left tribe's
    /// messages keep arriving; they are dropped.
    public var left: Bool
    /// Where this account stands in the tribe, as the tribe last told it.
    public var status: Status
    /// The uuid of the message pinned to the tribe, from the registry.
    public var pin: String?
    /// Whether any confirmed member may pin or unpin messages, from the registry.
    public var allowAnyonePin: Bool
    /// The tribe's web app and second brain, from the registry: http or
    /// https only (`WebPage.address`), opened in the web pane.
    public var appURL: String?
    public var secondBrainURL: String?
    /// How this account appears in this tribe, set here only: the name and
    /// the https photo sent with every message to it, in place of the
    /// account's (the Mac app's `my_alias` and `my_photo_url`). Nil is the
    /// account's own.
    public var myAlias: String?
    public var myPhotoURL: String?
    /// When this tribe was created, in milliseconds since 1970: set when
    /// created here so a new tribe with no messages yet sorts at the top of
    /// the chat list.
    public var createdAt: Int64?

    /// Where this account stands in a tribe. The first three are the official
    /// apps' chat statuses; the tribe tells a member each change with a
    /// message (approve 20, reject 21, kick 16, delete 22).
    public enum Status: Int, Codable, Sendable {
        case active = 0
        /// Asked to join a private tribe; the owner has not answered.
        case pending = 1
        /// The owner declined the request to join.
        case rejected = 2
        /// The owner removed this account.
        case removed = 3
        /// The owner deleted the tribe.
        case deleted = 4
    }

    /// Whether this account can post: in the tribe and accepted.
    public var canPost: Bool { !left && status == .active }

    /// Whether this account can run the tribe: its owner, and still in it.
    public var canManage: Bool { isOwner && canPost }

    /// Whether this account can pin or unpin a message in the tribe: the owner,
    /// or any active member when `allowAnyonePin` is enabled.
    public var canPin: Bool { canManage || (canPost && allowAnyonePin) }

    /// How this account can go from a tribe (`Engine.leaveTribe`).
    public enum Exit: Sendable {
        /// Leave a tribe it is in: the tribe is told.
        case leave
        /// Remove from Peel a tribe it can no longer post in (waiting,
        /// declined, removed, deleted): nothing is sent.
        case remove
    }

    /// How this account can go from this tribe; nil for one already left,
    /// and for the owner of a live tribe, who can only delete it.
    public var exit: Exit? {
        guard !left else { return nil }
        if status != .active { return .remove }
        return isOwner ? nil : .leave
    }

    /// The tribe's web pages, the app first as the official apps prefer it,
    /// then the second brain: only those it has, in the one order every
    /// list of them shows.
    public var pages: [TribePage] {
        [(TribePage.Kind.app, appURL), (.secondBrain, secondBrainURL)].compactMap { kind, address in
            address.flatMap(URL.init(string:)).map { TribePage(kind: kind, url: $0) }
        }
    }

    public var id: String { pubkey }

    public var displayName: String {
        if let name, !name.isEmpty { return name }
        return String(pubkey.prefix(12))
    }

    /// What each message costs to send, and why (`TribePrice.message`).
    public var messagePrice: TribePrice {
        .message(pricePerMessage: pricePerMessageMsat, escrow: escrowMsat)
    }

    /// What each message costs to send: the official apps send at least
    /// 3 sats, or the price per message plus the escrow if higher.
    public var messageAmountMsat: UInt64 { messagePrice.msat }

    /// What a message of `type` costs to send: a call only the 3-sat floor,
    /// because the tribes server charges no price for one
    /// (`type_that_need_ppm` in `tribes/src/forward.rs`).
    public func messageAmountMsat(type: Int) -> UInt64 {
        type == MessageType.call ? Self.messageAmount(pricePerMessage: 0, escrow: 0) : messageAmountMsat
    }

    /// What a payment or boost to the tribe pays on top of its own amount:
    /// price plus escrow, with no 3-sat floor (the Mac app's boost).
    public var paymentPriceMsat: UInt64 {
        Self.messageAmount(pricePerMessage: pricePerMessageMsat, escrow: escrowMsat, floor: 0)
    }

    /// What pinning or unpinning a message costs to send (`TribeCmd::Pin`):
    /// the owner is exempt from `price_per_message` and pays only the 1-sat
    /// onion floor; any other member pays at least `pricePerMessageMsat` (and
    /// at least the 1-sat floor), without escrow since the command is settled
    /// directly and never forwarded.
    public var pinAmountMsat: UInt64 {
        let floor = UInt64(TribePrice.joinFloorMsat)
        return isOwner ? floor : max(UInt64(max(pricePerMessageMsat, 0)), floor)
    }

    /// Prices come from the tribes server, so the sum saturates rather than overflows.
    static func messageAmount(pricePerMessage: Int64, escrow: Int64, floor: Int64 = TribePrice.messageFloorMsat) -> UInt64 {
        let (sum, overflow) = max(pricePerMessage, 0).addingReportingOverflow(max(escrow, 0))
        return UInt64(max(overflow ? Int64.max : sum, floor))
    }

    public static let databaseTableName = "tribe"

    public init(
        pubkey: String, name: String? = nil, photoURL: String? = nil, summary: String? = nil, host: String? = nil,
        pricePerMessageMsat: Int64 = 0, escrowMsat: Int64 = 0, isPrivate: Bool = false,
        isOwner: Bool = false, left: Bool = false, status: Status = .active, pin: String? = nil,
        allowAnyonePin: Bool = false, createdAt: Int64? = nil
    ) {
        self.pubkey = pubkey
        self.name = name
        self.photoURL = photoURL
        self.summary = summary
        self.host = host
        self.pricePerMessageMsat = pricePerMessageMsat
        self.escrowMsat = escrowMsat
        self.isPrivate = isPrivate
        self.isOwner = isOwner
        self.left = left
        self.status = status
        self.pin = pin
        self.allowAnyonePin = allowAnyonePin
        self.createdAt = createdAt
    }

    /// A shareable link in the official apps' format.
    public var link: String? {
        host.map { TribeLink.text(pubkey: pubkey, host: $0) }
    }

    /// The alias this account sends here, given the account's name: its
    /// own for this tribe, or the account's, as a tribe alias (as the Mac
    /// app's `sendMessage` picks it).
    func sentAlias(account: String) -> String {
        tribeAlias(myAlias ?? account)
    }

    /// The photo this account sends here: its own for this tribe, or the account's.
    func sentPhoto(account: String) -> String {
        myPhotoURL ?? account
    }
}

/// One of a tribe's web pages (`Tribe.pages`), opened in the web pane.
public struct TribePage: Sendable, Equatable {
    public enum Kind: Sendable { case app, secondBrain }
    public let kind: Kind
    public let url: URL
}

/// A tribe's registry record as its details show it, with the owner's
/// photo from what they posted (the registry has none).
public struct TribeDetails: Sendable, Equatable {
    public let info: TribeInfo
    public let ownerPhotoURL: String?
}

/// Someone in a tribe. Only the owner gets the full list from the tribes
/// server; everyone else sees the people who have posted.
public struct TribeMember: Sendable, Identifiable, Equatable {
    public var alias: String
    public var photoURL: String?
    /// Known only on the owner's list.
    public var pubkey: String?
    /// Waiting for the owner's approval in a private tribe.
    public var pending: Bool
    /// The owner marked them to be told who sent each message (Jamie,
    /// docs/jamie-tribes.md, "Who is asking"): known only on the owner's list.
    public var seesSenders = false

    public var id: String { pubkey ?? alias }
}

public struct TribeMembers: Sendable, Equatable {
    public var members: [TribeMember]
    /// True for the tribes server's list; false when the list is only the
    /// people seen posting.
    public var complete: Bool

    /// The tribes server's answer to `listTribeMembers` (`MemberList` in the core).
    struct List: Decodable {
        struct Entry: Decodable {
            let pubkey: String
            let alias: String
            /// Written only when true (`MemberJson`), so absent, as from a
            /// tribes server before it, is false.
            private let marked: Bool?
            var seesSenders: Bool { marked ?? false }

            private enum CodingKeys: String, CodingKey {
                case pubkey, alias
                case marked = "sees_senders"
            }
        }

        let pubkey: String
        let confirmed: [Entry]
        var pending: [Entry]

        /// `key`'s entry among the confirmed members, matched without case.
        func confirmed(_ key: String) -> Entry? {
            confirmed.first { $0.pubkey.lowercased() == key.lowercased() }
        }
    }

    /// `key`'s entry, confirmed or waiting, matched without case.
    public func member(_ key: String) -> TribeMember? {
        members.first { $0.pubkey?.lowercased() == key.lowercased() }
    }

    /// The members in the tribe that stand as a Jamie beside `jamies`, the
    /// keys of the Jamies the person has there now (docs/jamie-tribes.md,
    /// "One Jamie"). Only the owner's list tells, so none on any other:
    /// - one marked to be told who is speaking (`seesSenders`). The owner's
    ///   Peel marks only a Jamie it put in, so this is one put in earlier
    ///   that never left: its server no longer linked here, or its leave
    ///   never reached the tribe;
    /// - one listed under the name of one of `jamies`. The tribes server
    ///   sets two members of one name apart by posting the second as
    ///   `name_2`, so the tribe reads "Jamie" and "Jamie_2", and both
    ///   answer `@jamie`.
    /// Never one waiting to join (its request is the owner's to answer in
    /// Members), and never `owner`, this account.
    public func otherJamies(besides jamies: some Collection<String>, owner: String?) -> [TribeMember] {
        guard complete else { return [] }
        let mine = Set(jamies.map { $0.lowercased() })
        let names = Set(members.filter { $0.pubkey.map { mine.contains($0.lowercased()) } ?? false }.map { Self.plainAlias($0.alias) })
        return members.filter { member in
            guard !member.pending, let key = member.pubkey?.lowercased(), !mine.contains(key), key != owner?.lowercased() else { return false }
            return member.seesSenders || names.contains(Self.plainAlias(member.alias))
        }
    }

    /// An alias without the `_2` the tribes server adds to the second of two members with one name.
    public static func plainAlias(_ alias: String) -> String {
        alias.hasSuffix("_2") && alias.count > 2 ? String(alias.dropLast(2)) : alias
    }
}

/// What a member pays for a tribe's message or for joining it, and why
/// that is more than the owner's price when it is. The engine sends `msat`
/// (`Tribe.messageAmountMsat`, `TribeInfo.joinAmountMsat` are this), so
/// every price shown to someone who will pay it is one of these; the
/// owner's own setting stays in `pricePerMessageMsat` and `priceToJoin`.
public struct TribePrice: Sendable, Equatable {
    public let msat: UInt64
    /// Why `msat` is not the owner's price alone; nil when it is.
    public let reason: Reason?

    public enum Reason: Sendable, Equatable {
        /// The price is under what the official apps always send.
        case minimum
        /// The escrow staked with each message, in msat, paid back later.
        case escrow(UInt64)
        /// No price, only the escrow.
        case allEscrow
        /// So long that it goes in `count` parts, each paying `each` msat.
        case parts(Int, each: UInt64)
    }

    /// The official apps send a tribe message with at least 3 sats
    /// (`tribeMinSats`) and a join with at least 1 (`nonZeroPriceToJoin`);
    /// the tribes server asks for neither.
    static let messageFloorMsat: Int64 = 3000
    static let joinFloorMsat: Int64 = 1000

    /// The price plus the escrow, or the 3-sat floor if higher.
    static func message(pricePerMessage: Int64, escrow: Int64) -> TribePrice {
        let msat = Tribe.messageAmount(pricePerMessage: pricePerMessage, escrow: escrow)
        let reason: Reason? = if msat > Tribe.messageAmount(pricePerMessage: pricePerMessage, escrow: escrow, floor: 0) {
            .minimum
        } else if escrow > 0 {
            pricePerMessage > 0 ? .escrow(UInt64(escrow)) : .allEscrow
        } else {
            nil
        }
        return TribePrice(msat: msat, reason: reason)
    }

    /// This price for a message that goes in `count` parts, each paying it.
    func paid(times count: Int) -> TribePrice {
        guard count > 1 else { return self }
        let (total, overflow) = msat.multipliedReportingOverflow(by: UInt64(count))
        return TribePrice(msat: overflow ? .max : total, reason: .parts(count, each: msat))
    }

    /// The price to join, or 1 sat when there is none.
    static func join(priceToJoin: Int64) -> TribePrice {
        priceToJoin > 0
            ? TribePrice(msat: UInt64(priceToJoin), reason: nil)
            : TribePrice(msat: UInt64(joinFloorMsat), reason: .minimum)
    }

    /// What one part pays, in msat: the price of a message that goes in one.
    public var eachMsat: UInt64 {
        if case .parts(_, let each) = reason { each } else { msat }
    }

    /// "3 sats", "3.5 sats": exact, as sent.
    public var text: String { Sats.exact(msat: msat) }

    /// "the minimum", "including 5 sats escrow", "all of it escrow", "3 sats
    /// for each of its 2 parts"; nil for the owner's price.
    public var note: String? {
        switch reason {
        case .minimum: String(localized: "the minimum", table: "Shared")
        case .escrow(let msat): String(localized: "including \(Sats.exact(msat: msat)) escrow", table: "Shared")
        case .allEscrow: String(localized: "all of it escrow", table: "Shared")
        case .parts(let count, let each): String(localized: "\(Sats.exact(msat: each)) for each of its \(count) parts", table: "Shared")
        case nil: nil
        }
    }

    /// "3 sats, the minimum": the amount, and why when it is not the price.
    public var described: String { note.map { "\(text), \($0)" } ?? text }
}

/// What a tribe is created or edited with, as the official apps send it
/// (`getNewGroupParams` in the Mac app). Prices are in msat and the escrow
/// time in milliseconds, as the tribes server keeps them.
public struct TribeSettings: Codable, Sendable, Equatable {
    public var name: String
    public var summary: String?
    /// An https image URL.
    public var photoURL: String?
    public var pricePerMessageMsat: UInt64
    public var priceToJoinMsat: UInt64
    /// Staked with every message and paid back after `escrowMillis`.
    public var escrowMsat: UInt64
    public var escrowMillis: UInt64
    /// Members need the owner's approval.
    public var isPrivate: Bool
    /// Not shown in the tribes server's public listing.
    public var unlisted: Bool
    /// Any confirmed member can pin or unpin messages.
    public var allowAnyonePin: Bool

    public init(
        name: String, summary: String? = nil, photoURL: String? = nil, pricePerMessageMsat: UInt64 = 0,
        priceToJoinMsat: UInt64 = 0, escrowMsat: UInt64 = 0, escrowMillis: UInt64 = 0,
        isPrivate: Bool = false, unlisted: Bool = false, allowAnyonePin: Bool = false
    ) {
        self.name = name
        self.summary = summary
        self.photoURL = photoURL
        self.pricePerMessageMsat = pricePerMessageMsat
        self.priceToJoinMsat = priceToJoinMsat
        self.escrowMsat = escrowMsat
        self.escrowMillis = escrowMillis
        self.isPrivate = isPrivate
        self.unlisted = unlisted
        self.allowAnyonePin = allowAnyonePin
    }

    /// What members will pay to join and for each message with these
    /// settings, for the owner's form.
    public var joinPrice: TribePrice { .join(priceToJoin: Int64(clamping: priceToJoinMsat)) }
    public var messagePrice: TribePrice {
        .message(pricePerMessage: Int64(clamping: pricePerMessageMsat), escrow: Int64(clamping: escrowMsat))
    }

    /// Trimmed, with a name, an https image or none, and amounts the tribes
    /// server can hold (it keeps them as signed 64-bit numbers). An image
    /// the tribe already has (`currentImage`) is kept whatever its scheme, so
    /// a tribe another client gave an http image can still be edited.
    func validated(currentImage: String? = nil) throws -> TribeSettings {
        var settings = self
        settings.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.summary = summary?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        settings.photoURL = photoURL?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        guard !settings.name.isEmpty else { throw Engine.Failure.tribeNeedsName }
        if let photo = settings.photoURL, photo != currentImage, photo.httpsOnly == nil {
            throw Engine.Failure.tribeImageNotHTTPS
        }
        guard [pricePerMessageMsat, priceToJoinMsat, escrowMsat, escrowMillis].allSatisfy({ $0 <= UInt64(Int64.max) })
        else { throw Engine.Failure.amountTooLarge }
        return settings
    }

    /// These settings as JSON fields, laid over `record`. The tribes server
    /// replaces a tribe's whole record on an update, so whatever Peel does
    /// not edit (feeds, the pin, the owner's alias, the member count) must go back as it
    /// was. A cleared description or image is sent as null.
    func fields(over record: [String: Any] = [:]) throws -> [String: Any] {
        let data = try JSONEncoder().encode(self)
        guard var fields = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PeelError("could not encode the tribe")
        }
        for key in [CodingKeys.summary, .photoURL] where fields[key.rawValue] == nil {
            fields[key.rawValue] = NSNull()
        }
        return record.merging(fields) { _, new in new }
    }

    enum CodingKeys: String, CodingKey {
        case name, unlisted
        case summary = "description"
        case photoURL = "img"
        case pricePerMessageMsat = "price_per_message"
        case priceToJoinMsat = "price_to_join"
        case escrowMsat = "escrow_amount"
        case escrowMillis = "escrow_millis"
        case isPrivate = "private"
        case allowAnyonePin = "allow_anyone_pin"
    }
}

/// A tribe link: `peel://tribe?pubkey=<pubkey>&host=<host>`. Peel registers
/// only its own scheme, so this is the link it writes; the official apps'
/// `sphinx.chat://?action=tribeV2&pubkey=<pubkey>&host=<host>` is still read.
/// Either needs a 66-hex pubkey and a plain host (`isPlainHost`). Peel's own
/// is read strictly (`PeelLink.values`); the official form ignores any other
/// parameter.
public struct TribeLink: Sendable, Hashable {
    public let pubkey: String
    public let host: String

    public init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let pubkey: String?
        let host: String?
        if trimmed.lowercased().hasPrefix("peel://") {
            guard let url = URL(string: trimmed),
                  let values = PeelLink.values(url, host: "tribe", names: ["pubkey", "host"]) else { return nil }
            pubkey = values["pubkey"]
            host = values["host"]
        } else {
            guard let components = URLComponents(string: trimmed), components.scheme?.lowercased() == "sphinx.chat" else { return nil }
            let items = components.queryItems ?? []
            func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
            guard value("action") == "tribeV2" else { return nil }
            pubkey = value("pubkey")
            host = value("host")
        }
        guard let pubkey, pubkey.isPubkey, let host, TribeLink.isPlainHost(host) else { return nil }
        self.pubkey = pubkey.lowercased()
        self.host = host
    }

    /// The same tribe host, another tribe on it.
    init(pubkey: String, host: String) {
        self.pubkey = pubkey
        self.host = host
    }

    /// A `peel://tribe?…` link Peel was opened with: that form only.
    public init?(peelLink url: URL) {
        guard url.scheme?.lowercased() == "peel", url.host?.lowercased() == "tribe" else { return nil }
        self.init(url.absoluteString)
    }

    /// The link as Peel writes it, and nothing else it came with.
    public var text: String { Self.text(pubkey: pubkey, host: host) }

    static func text(pubkey: String, host: String) -> String {
        "peel://tribe?pubkey=\(pubkey)&host=\(host)"
    }

    /// `name[:port]` and nothing else, so a link cannot smuggle a path or
    /// credentials. ASCII only (an international name in its `xn--` form):
    /// `URL` maps other letters and digits onto ASCII ones, so a full-width
    /// `１２７.０.０.１` would pass here as a name and be fetched as 127.0.0.1.
    static func isPlainHost(_ host: String) -> Bool {
        !host.isEmpty && host.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || ".-:".utf8.contains(byte)
        }
    }

    /// Where to reach a plain `host[:port]`: http for this machine, https for
    /// everything else. Nil for anything that is not a plain host.
    static func baseURL(_ host: String) -> URL? {
        guard isPlainHost(host) else { return nil }
        return URL(string: "\(isLoopback(host) ? "http" : "https")://\(host)")
    }

    /// Whether a plain `host[:port]` is this machine.
    static func isLoopback(_ host: String) -> Bool {
        ServerAddress.isLoopback(host: host.split(separator: ":").first.map(String.init) ?? host)
    }
}

/// The tribes server's public registry: `GET /tribes/<pubkey>`.
public struct TribeInfo: Decodable, Sendable, Equatable {
    public let pubkey: String
    public let routeHint: String?
    public let name: String
    public let summary: String?
    public let img: String?
    public let pricePerMessage: Int64?
    public let priceToJoin: Int64?
    public let escrowAmount: Int64?
    public let isPrivate: Bool?
    public let deleted: Bool?
    public let escrowMillis: Int64?
    public let unlisted: Bool?
    /// The uuid of the message pinned to the tribe.
    public let pin: String?
    /// Whether any confirmed member can pin or unpin messages.
    public let allowAnyonePin: Bool?
    /// The tribe's web app and second brain, as the owner typed them. Only
    /// read: an edit sends back the record as the server had it
    /// (`TribeSettings.fields(over:)`).
    public let appURL: String?
    public let secondBrainURL: String?
    /// How many members the tribes server counts. Not kept up (an edit
    /// from the official apps drops it, a leave never counts down), so the
    /// app counts the member list instead (`TribeMembers.countLabel`).
    public let memberCount: Int64?
    /// The owner's alias in the tribe, as the owner's app sent it.
    public let ownerAlias: String?
    /// When the tribes server made the tribe, in milliseconds.
    public let createdMillis: Int64?

    enum CodingKeys: String, CodingKey {
        case pubkey, name, img, deleted, unlisted, pin
        case ownerAlias = "owner_alias"
        case createdMillis = "created"
        case memberCount = "member_count"
        case appURL = "app_url"
        case secondBrainURL = "second_brain_url"
        case routeHint = "route_hint"
        case escrowMillis = "escrow_millis"
        case summary = "description"
        case pricePerMessage = "price_per_message"
        case priceToJoin = "price_to_join"
        case escrowAmount = "escrow_amount"
        case isPrivate = "private"
        case allowAnyonePin = "allow_anyone_pin"
    }

    /// What joining costs, and why (`TribePrice.join`).
    public var joinPrice: TribePrice { .join(priceToJoin: priceToJoin ?? 0) }

    /// What joining costs: the price to join, or 1 sat as the official apps send.
    public var joinAmountMsat: UInt64 { joinPrice.msat }

    /// What each message will cost once joined; see `Tribe.messagePrice`.
    public var messagePrice: TribePrice {
        .message(pricePerMessage: pricePerMessage ?? 0, escrow: escrowAmount ?? 0)
    }

    public var messageAmountMsat: UInt64 { messagePrice.msat }

    /// What the tribe is set to, to start an edit from.
    public var settings: TribeSettings {
        func amount(_ value: Int64?) -> UInt64 { UInt64(max(value ?? 0, 0)) }
        return TribeSettings(
            name: name, summary: summary?.nilIfEmpty, photoURL: img?.nilIfEmpty,
            pricePerMessageMsat: amount(pricePerMessage), priceToJoinMsat: amount(priceToJoin),
            escrowMsat: amount(escrowAmount), escrowMillis: amount(escrowMillis),
            isPrivate: isPrivate ?? false, unlisted: unlisted ?? false, allowAnyonePin: allowAnyonePin ?? false
        )
    }

    /// When the tribe was made, if the server says.
    public var created: Date? {
        createdMillis.flatMap { $0 > 0 ? Date(timeIntervalSince1970: Double($0) / 1000) : nil }
    }

    public static func fetch(pubkey: String, host: String) async throws -> TribeInfo {
        let data = try await record(pubkey: pubkey, host: host)
        if let moved = Moved(data, from: pubkey) { throw moved }
        let info = try JSONDecoder().decode(TribeInfo.self, from: data)
        guard info.pubkey == pubkey else { throw Engine.Failure.tribeServerMismatch }
        return info
    }

    /// The registry's answer for a tribe's old key once it moved to a new
    /// one (stakwork/sphinx `docs/lsp-key-migration.md` item 5): the notice
    /// of the move, which only the core checks (`Sphinxrs.moveTribe` for a
    /// tribe this account is in, `tribeMoveTo` for one it is not).
    public struct Moved: Error, LocalizedError {
        public let notice: String

        public var errorDescription: String? { String(localized: "This tribe moved to a new address.", table: "Shared") }

        /// `{"old_pubkey", "record", "old_sig", "move_sig"}` for `pubkey`; nil
        /// for anything else.
        init?(_ data: Data, from pubkey: String) {
            struct Notice: Decodable {
                let old_pubkey: String
                let old_sig: String
                let move_sig: String
            }
            guard let notice = try? JSONDecoder().decode(Notice.self, from: data),
                  notice.old_pubkey.lowercased() == pubkey.lowercased() else { return nil }
            self.notice = String(decoding: data, as: UTF8.self)
        }
    }

    /// `GET /tribes/<pubkey>`, as the server sent it. Plain http only for a
    /// loopback host, as for the MQTT server; otherwise a public host, as the
    /// host comes from a link someone else may have sent.
    static func record(pubkey: String, host: String) async throws -> Data {
        guard let url = TribeLink.baseURL(host)?.appendingPathComponent("tribes/\(pubkey)") else {
            throw Engine.Failure.unreadableTribeHost(host)
        }
        do {
            return try await Web.get(url, limit: 1_000_000, what: "the tribe")
        } catch Web.Failure.refused(_, let status) {
            throw NotServed(status: status)
        }
    }

    /// The registry answered without the tribe. A deleted or unknown tribe
    /// is answered with 404, or 500 by the current tribes server (its
    /// "not found" has no handler).
    struct NotServed: Error, CustomStringConvertible {
        let status: Int
        var isGone: Bool { status == 404 || status == 500 }
        var description: String { "the tribes server does not know this tribe" }
    }
}

extension Tribe {
    /// Takes what the registry says, keeping what only this account knows.
    /// Private only when `trustingPrivacy`: the record came from the
    /// account's own tribes host (`Engine.isOwnTribeHost`). Any other host
    /// could mark a public tribe private and have Peel send the time zone to
    /// its members, so a tribe read there counts as public (audit C, finding
    /// 4; Tom, 2026-10-09).
    mutating func update(from info: TribeInfo, trustingPrivacy: Bool) {
        name = info.name
        photoURL = info.img?.httpsOnly
        summary = info.summary
        pricePerMessageMsat = max(info.pricePerMessage ?? 0, 0)
        escrowMsat = max(info.escrowAmount ?? 0, 0)
        isPrivate = trustingPrivacy && info.isPrivate == true
        pin = info.pin?.nilIfEmpty
        allowAnyonePin = info.allowAnyonePin == true
        appURL = WebPage.address(info.appURL)?.absoluteString
        secondBrainURL = WebPage.address(info.secondBrainURL)?.absoluteString
    }
}

/// A mention is `@alias` in a tribe message's text; no other field marks it.
/// The official apps insert `@alias ` from their autocomplete, and they and
/// the tribes server disagree on how strictly to read it: the server pushes
/// only for an exact word between spaces, the Mac app's badge is any
/// case-insensitive `@alias` in the text. Peel reads it as people write it:
/// any case, after a space or the start, and ended by anything an alias
/// cannot contain (so "@Tom_Smith," and "@tom_smith:" count, "@Tom_Smith_2"
/// and "mail@Tom_Smith" do not).
public func mentions(_ text: String, aliases: some Collection<String>) -> Bool {
    guard text.contains("@") else { return false }
    let words = aliases.filter { !$0.isEmpty }.map { "@" + $0.lowercased() }
    let lower = text.lowercased()
    for word in words {
        var from = lower.startIndex
        while let found = lower.range(of: word, range: from..<lower.endIndex) {
            let before = found.lowerBound == lower.startIndex || !isAliasCharacter(lower[lower.index(before: found.lowerBound)])
            let after = found.upperBound == lower.endIndex || !isAliasCharacter(lower[found.upperBound])
            if before && after { return true }
            from = found.upperBound
        }
    }
    return false
}

/// What a mention of this account looks like in one tribe, for its chip: the
/// aliases the mention scan reads (`ownTribeAliases` of its name and what the
/// tribe echoed back), and "all". @all is styled as a mention of you but, as
/// in the official apps, not counted as one (`mentionsMe` leaves it out).
public func ownMentionAliases(name: String, echoed: Set<String>) -> Set<String> {
    ownTribeAliases(sent: tribeAlias(name), echoed: echoed).union(["all"])
}

private func isAliasCharacter(_ c: Character) -> Bool {
    c.isASCII && (c.isLetter || c.isNumber || c == "_")
}

/// The aliases that name this account in one tribe. Members know it by what
/// the tribe forwarded, and the tribe echoes that back on this account's own
/// messages: the alias it was sent with, or `name_2` when the tribes server
/// made it unique because another member already had the name (who then owns
/// the plain one; the server only ever appends `_2`), or an earlier name
/// (kept on purpose: older messages name it), or one sent from another
/// device. And the alias it sends now (`sent`, `tribeAlias` of its name),
/// unless the tribe has already made that one unique.
func ownTribeAliases(sent: String, echoed: Set<String>) -> Set<String> {
    echoed.contains(sent + "_2") ? echoed : echoed.union([sent])
}

/// Whether the owner's approval of `alias` is this account's: one of its
/// aliases, or the one it sends made unique, which an approval can carry
/// before anything has echoed it.
func approvalNamesUs(_ alias: String, sent: String, echoed: Set<String>) -> Bool {
    alias == sent + "_2" || ownTribeAliases(sent: sent, echoed: echoed).contains(alias)
}

/// What stored tribe messages were last checked for mentions with
/// (`Setting.mentionScan`): the account's tribe alias (`sent`), the
/// aliases each tribe echoed back, and the alias sent in each tribe that
/// has its own (`own`, `Tribe.myAlias`; nil for none, as scans stored
/// before it have).
struct MentionScan: Codable, Equatable, Sendable {
    var sent: String
    var echoed: [String: Set<String>]
    var own: [String: String]?

    init(sent: String, echoed: [String: Set<String>], own: [String: String] = [:]) {
        self.sent = sent
        self.echoed = echoed
        self.own = own.isEmpty ? nil : own
    }

    var stored: String? {
        (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) }
    }

    /// The tribes whose messages need checking again since `last`: all of
    /// them (nil) when there was none or the account's alias changed, else
    /// those whose echoed aliases or own alias changed.
    func chats(changedSince last: MentionScan?) -> Set<String>? {
        guard let last, last.sent == sent else { return nil }
        let own = own ?? [:], lastOwn = last.own ?? [:]
        return Set(echoed.keys).union(last.echoed.keys).filter { echoed[$0] != last.echoed[$0] }
            .union(Set(own.keys).union(lastOwn.keys).filter { own[$0] != lastOwn[$0] })
    }
}

extension String {
    /// A compressed public key in hex, as Sphinx names accounts and tribes.
    /// ASCII only: `isHexDigit` also takes fullwidth digits and letters.
    public var isPubkey: Bool { count == 66 && allSatisfy { $0.isASCII && $0.isHexDigit } }
}

/// Aliases in tribes: letters, digits and underscores, spaces as underscores,
/// as the official apps send them.
public func tribeAlias(_ alias: String) -> String {
    let fixed = String(alias.replacingOccurrences(of: " ", with: "_").filter(isAliasCharacter))
    return fixed.isEmpty ? String(localized: "Unknown", table: "Shared") : fixed
}

extension MentionScan {
    init?(stored: String) {
        guard let scan = JSON.decode(Self.self, from: stored) else { return nil }
        self = scan
    }
}

/// What a tribe link does inside Peel, wherever it came from (a tapped link in a message, a tribe card,
/// an opened `peel://tribe` link): the tribe's chat when this account is in it, else the Join form with
/// the link filled in. Opening a link joins and pays nothing: Join looks up the price and waits for the tap.
public enum TribeRoute: Equatable, Sendable {
    /// The tribe's chat, by its pubkey.
    case open(String)
    /// The Join form, with this link (in the form Peel shares) filled in.
    case join(String)

    /// Whether this account is in the tribe: not left, and let in or asking (a pending request has a chat too).
    public static func isMember(_ tribe: Tribe?) -> Bool {
        tribe.map { !$0.left && ($0.status == .active || $0.status == .pending) } ?? false
    }

    /// Where `link` goes, given the tribes this account has (`AppModel.tribes`, by pubkey).
    public static func decide(_ link: TribeLink, tribes: [String: Tribe]) -> TribeRoute {
        isMember(tribes[link.pubkey]) ? .open(link.pubkey) : .join(link.text)
    }

    /// Where the tribe link in `text` goes; nil when `text` is not a tribe link.
    public static func decide(_ text: String, tribes: [String: Tribe]) -> TribeRoute? {
        TribeLink(text).map { decide($0, tribes: tribes) }
    }
}
