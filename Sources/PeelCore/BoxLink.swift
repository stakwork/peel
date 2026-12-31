import Foundation

// Peel linked to a strut box (a self-hosted Stadeum box; strut's
// plans/people-and-hosts.md §2.1, specs/API.md §13.6): a member signed in
// there asks for a link challenge naming them (the Jamie app's Connect →
// Link Peel), Peel signs it with the account's own key and posts it, and
// the box links that key to the member and answers a person token for
// seven days. The key is what lasts: Peel renews the token by signing
// again, and removing the link in Connect ends it at once. No device flow,
// no device record.

/// The values of a `peel://<host><path>?…` link that names exactly `names`,
/// each once, and nothing else: no user or fragment, and `path` as given
/// ("" or "/" for none). Nil for any other link. Any page can open one, so
/// every `peel://` link Peel takes is read through here.
public enum PeelLink {
    public static func values(_ link: URL, host: String, path: String = "", names: Set<String>) -> [String: String]? {
        let pathMatches = path.isEmpty ? link.path.isEmpty || link.path == "/" : link.path == path
        guard link.scheme?.lowercased() == "peel", link.host?.lowercased() == host, pathMatches,
              link.user == nil, link.fragment == nil,
              let items = URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems,
              items.count == names.count, Set(items.map(\.name)) == names else { return nil }
        var values: [String: String] = [:]
        for item in items {
            guard let value = item.value else { return nil }
            values[item.name] = value
        }
        return values
    }
}

/// A box's link challenge (strut's `strut-link.<claims>.<hmac>`, claims
/// `{ host, actor?, name?, nonce, exp }`). Read, never verified: the HMAC is
/// the box's to check. What it names is shown to the person before Peel
/// signs it; it is the only thing Peel signs for a box.
public struct BoxChallenge: Sendable, Equatable {
    public static let prefix = "strut-link."
    /// The longest challenge read; strut's are a few hundred characters.
    public static let maxLength = 4_096

    /// The whole challenge, as signed: its UTF-8 bytes.
    public let text: String
    /// The box's host name, lower case, no port: where it may be signed for.
    public let host: String
    /// The person it links; nil for a renewal's, which names nobody.
    public let actor: String?
    /// Their name as the box shows it, for the question.
    public let name: String?
    public let nonce: String
    /// When it ends, unix MILLISECONDS.
    public let expiresAtMs: Int64

    /// Nil for anything that is not a box's link challenge.
    public init?(_ text: String) {
        guard let c = StrutClaims.read(text, prefix: Self.prefix, maxLength: Self.maxLength),
              let host = c["host"]?.string, !host.isEmpty, let nonce = c["nonce"]?.string, !nonce.isEmpty,
              let exp = WalletProtocol.integer(c["exp"]), exp >= 1 else { return nil }
        // As strut reads one: an actor or a name, when there, is a string.
        if let actor = c["actor"], actor.string == nil { return nil }
        if let name = c["name"], name.string == nil { return nil }
        self.text = text
        self.host = host.lowercased()
        self.actor = c["actor"]?.string?.nilIfEmpty
        self.name = c["name"]?.string?.nilIfEmpty
        self.nonce = nonce
        self.expiresAtMs = exp
    }

    /// Who it links, as the person reads it: the name, else the actor.
    public var person: String? { BoxLink.person(name: name, actor: actor) }

    public func expired(at now: Date) -> Bool { expiresAtMs <= Int64(now.timeIntervalSince1970 * 1000) }
}

/// A box's link as Peel takes it, `peel://strut/link?url=<box>&challenge=<…>`
/// (from the box's QR code, or its Open in Peel): the box's address, which
/// may carry a mount path (`/lab`), and the challenge to sign for it.
public struct BoxLinkOffer: Sendable, Equatable, Identifiable {
    /// The box's base URL as strut names one (`Seller.base`): where Peel posts.
    public let box: URL
    public let challenge: BoxChallenge

    public var id: String { challenge.nonce }

    /// `peel://strut/link?url=…&challenge=…` and nothing else.
    public init?(peelLink link: URL) {
        guard let values = PeelLink.values(link, host: "strut", path: "/link", names: ["url", "challenge"]),
              let url = values["url"], let challenge = values["challenge"] else { return nil }
        self.init(box: url, challenge: challenge)
    }

    /// A box's address (https, or http to this machine) and its challenge.
    public init?(box: String, challenge: String) {
        guard let base = Seller.base(box), let challenge = BoxChallenge(challenge) else { return nil }
        self.box = base
        self.challenge = challenge
    }

    /// The box's host as the person reads it, and as its challenge names it.
    public var host: String { Seller.host(of: box) ?? "" }

    /// Whether a yes to linking `host` is one to this box too: it is that
    /// host, or under it (`strut.acme.com` under `acme.com`).
    public func isCovered(by host: String) -> Bool {
        self.host == host || self.host.hasSuffix(".\(host)")
    }

    /// Why Peel will not sign it at `now`, in words; nil when it may ask.
    /// It must link someone, by a name that shows, be for this box's own host, not have run out,
    /// and be at an address Peel sends a token to (`BoxLink.reachable`).
    public func problem(at now: Date = Date(), allowsLoopback: Bool) -> String? {
        let host = host
        guard challenge.actor != nil, challenge.person != nil else {
            return String(localized: "This link doesn't name anyone to link Peel to. Choose Link Peel in Connect on \(host) again.", table: "Shared")
        }
        guard challenge.host == host else {
            return String(localized: "This link is for \(TextLine.clean(challenge.host, max: 80)), not \(host), so Peel won't sign it.", table: "Shared")
        }
        guard !challenge.expired(at: now) else {
            return String(localized: "This link ran out. Choose Link Peel in Connect on \(host) again.", table: "Shared")
        }
        guard BoxLink.reachable(box, allowsLoopback: allowsLoopback) else {
            return String(localized: "Peel links only to a Stadeum server at an https address, not \(host).", table: "Shared")
        }
        return nil
    }
}

/// A box Peel is linked to, as kept (`Profile.boxes`, the Keychain for an
/// app profile; never in a database, never logged): its address, the
/// member it is linked to, and their token, renewed by signing again. Never
/// described with its token.
public struct BoxLink: Codable, Sendable, Equatable, Identifiable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable {
    /// The box's base URL (`Seller.base`): strut's UI and routes under it.
    public var url: URL
    /// The member, as the box names them.
    public var actor: String
    /// Their name as the box shows it.
    public var name: String?
    /// The person token (`strut-person.…`): a bearer credential.
    public var token: String
    /// When the token ends.
    public var exp: Date
    public var linkedAt: Date
    /// When the token was last made: at linking, or renewed.
    public var renewedAt: Date
    /// Whether this account's profile picture is synced to the box.
    public var syncPhoto: Bool
    /// The last profile picture URL successfully pushed to the box (nil when
    /// none was pushed or the synced picture was cleared).
    public var syncedPhotoURL: String?
    /// This phone as the box was told of it, or may have been; nil with its
    /// notifications off. Kept, so it can be taken off without Apple's answer.
    public var phone: BoxPhone?
    /// Whether this device shows the box's notifications.
    public var notify: Bool { phone != nil }

    public init(url: URL, actor: String, name: String?, token: String, exp: Date, linkedAt: Date, renewedAt: Date,
                syncPhoto: Bool = false, syncedPhotoURL: String? = nil, phone: BoxPhone? = nil) {
        self.url = url
        self.actor = actor
        self.name = name
        self.token = token
        self.exp = exp
        self.linkedAt = linkedAt
        self.renewedAt = renewedAt
        self.syncPhoto = syncPhoto
        self.syncedPhotoURL = syncedPhotoURL
        self.phone = phone
    }

    private enum CodingKeys: String, CodingKey {
        case url, actor, name, token, exp, linkedAt, renewedAt, syncPhoto, syncedPhotoURL, phone
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        url = try c.decode(URL.self, forKey: .url)
        actor = try c.decode(String.self, forKey: .actor)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        token = try c.decode(String.self, forKey: .token)
        exp = try c.decode(Date.self, forKey: .exp)
        linkedAt = try c.decode(Date.self, forKey: .linkedAt)
        renewedAt = try c.decode(Date.self, forKey: .renewedAt)
        syncPhoto = try c.decodeIfPresent(Bool.self, forKey: .syncPhoto) ?? false
        syncedPhotoURL = try c.decodeIfPresent(String.self, forKey: .syncedPhotoURL)
        phone = try c.decodeIfPresent(BoxPhone.self, forKey: .phone)
    }

    /// A profile picture URL as strut accepts it: an `https://` URL of at most
    /// 2048 characters; nil for anything else.
    public static func validPhotoURL(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
              trimmed.count <= 2048,
              let https = trimmed.httpsOnly,
              let parsed = URL(string: https),
              let host = parsed.host, !host.isEmpty else { return nil }
        return https
    }

    /// How often the token is renewed: it lasts a week.
    public static let renewEvery: TimeInterval = 24 * 3600

    public var id: URL { url }
    /// The box's host: its whole address, as its row in Stadeum servers
    /// shows it under its name (`title`).
    public var host: String { Self.host(of: url) }
    /// The host of the box at `url`, as its rows show it under its name
    /// (here and a Talk row's, `TalkHome.handle`).
    public static func host(of url: URL) -> String { Seller.host(of: url) ?? url.absoluteString }
    /// The box's id, `box:<url>` (`JamieSource`), as its pages
    /// (`OrgPageRequest.peer`), its Talk home and a tribe's Jamie row name it.
    public var peer: String { JamieSource(self).id }
    /// The server's name as the person reads it everywhere else (`title(of:)`).
    public var title: String { Self.title(of: url) }

    /// A Stadeum server's short name: its address's first label, past
    /// strut's own `strut.` (`strut.stadeum.stakwork.ai` is "stadeum",
    /// `lab.example.com` "lab"). An IP address or a one-label host stays
    /// whole, as does an address with no host.
    public static func title(of url: URL) -> String {
        guard let host = Seller.host(of: url) else { return url.absoluteString }
        if host.contains(":") || host.allSatisfy({ $0.isNumber || $0 == "." }) { return host }
        var labels = host.split(separator: ".", omittingEmptySubsequences: true)
        if labels.count > 1, labels.first == "strut" { labels.removeFirst() }
        return labels.first.map(String.init) ?? host
    }
    /// What a card from the box at `url`, not linked here, says by its
    /// host (a deliverable's, a proposal's): "strut.acme.com isn't linked here".
    public static func notLinked(_ url: URL) -> String {
        let host = TextLine.clean(Seller.host(of: url) ?? url.absoluteString, max: 80)
        return String(localized: "\(host) isn't linked here", table: "Shared")
    }
    /// Who Peel is linked as there: their name, else their actor.
    public var person: String { Self.person(name: name, actor: actor) ?? "" }

    /// A member as the person reads them: their name, else (none, or one
    /// that shows nothing) their actor, cleaned. Nil when neither shows.
    static func person(name: String?, actor: String?) -> String? {
        [name, actor].compactMap { $0.map { TextLine.clean($0, max: TextLine.maxName) } }.first { !TextLine.isBlank($0) }
    }

    public var description: String { "box link to \(host)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["url": url, "actor": actor]) }

    /// Due for renewal: a day since the last, or the token within a day of ending.
    public func due(at now: Date = Date()) -> Bool {
        now.timeIntervalSince(renewedAt) >= Self.renewEvery || exp.timeIntervalSince(now) < Self.renewEvery
    }

    /// Whether Peel sends a token to the box at `url`: https off this
    /// machine; this machine (http or https) only with `allowsLoopback`, a
    /// development profile's local strut.
    public static func reachable(_ url: URL, allowsLoopback: Bool) -> Bool {
        guard url.user == nil, url.password == nil, let host = url.host, !host.isEmpty else { return false }
        if Seller.isLoopback(host) { return allowsLoopback && ["http", "https"].contains(url.scheme?.lowercased()) }
        return url.scheme?.lowercased() == "https"
    }

    /// The links kept in `item`, none when nothing is.
    public static func read(from item: any SecretItem) throws -> [BoxLink] {
        guard let data = try item.read() else { return [] }
        return try JSONDecoder.strut.decode(Kept.self, from: data).boxes
    }

    /// Keeps `links` in `item`; none deletes it.
    public static func write(_ links: [BoxLink], to item: any SecretItem) throws {
        if links.isEmpty { return try item.delete() }
        try item.write(try JSONEncoder.strut.encode(Kept(boxes: links)))
    }

    /// What `Profile.boxes` holds.
    private struct Kept: Codable {
        var boxes: [BoxLink]
    }
}

/// strut's three routes for Peel on a box (strut's specs/API.md §13.6),
/// none with a credential but the signature, and a token's check on use.
public struct BoxClient: Sendable {
    /// The most an answer may be.
    static let limit = 64 * 1024

    public let box: URL

    public init(box: URL) {
        self.box = box
    }

    /// The box's host, which a challenge must name; also how linking's own
    /// words name it, where the person decides which address to trust.
    var host: String { Seller.host(of: box) ?? "the Stadeum server" }
    /// The box as its words to the person name it once linked (`BoxLink.title(of:)`).
    var title: String { BoxLink.title(of: box) }

    /// What a link or a renewal answers: the member and their token.
    public struct Answer: Sendable, Equatable {
        public let actor: String
        public let name: String?
        public let token: String
        public let exp: Date
    }

    /// Links this account's key to the member `challenge` names
    /// (`POST /people/link`), with the account's `signed` signature over it,
    /// its `name` (its alias), its Sphinx address, and optionally its
    /// `photoURL` when `syncPhoto` is enabled. Answers the link to keep.
    public func link(
        _ challenge: BoxChallenge, signed: VisitorSignature, name: String?,
        photoURL: String? = nil, syncPhoto: Bool = false, now: Date = Date()
    ) async throws -> BoxLink {
        var body: [String: String] = ["challenge": challenge.text, "key": signed.key, "sig": signed.sig]
        // One line of at most 80 characters, as strut keeps a name.
        if let name = name.map({ TextLine.clean($0, max: 80).trimmingCharacters(in: .whitespaces) })?.nilIfEmpty {
            body["name"] = name
        }
        if let address = signed.address { body["address"] = address }
        var sentPhoto = syncPhoto ? BoxLink.validPhotoURL(photoURL) : nil
        if let sentPhoto { body["photoUrl"] = sentPhoto }
        var (status, data) = try await request("POST", "people/link", body, naming: host)
        // A picture the box won't take (not a host it allows) never stops the link: strut checks it before the
        // signature, so the challenge is unspent and goes again without it; the picture stays unsynced.
        if status == 400, sentPhoto != nil, Self.refusesPhoto(data) {
            body["photoUrl"] = nil
            sentPhoto = nil
            (status, data) = try await request("POST", "people/link", body, naming: host)
        }
        guard status == 200 else { throw failure(status, data, linking: true) }
        let answer = try Self.answer(data, now: now, host: host)
        return BoxLink(url: box, actor: answer.actor, name: answer.name, token: answer.token, exp: answer.exp,
                       linkedAt: now, renewedAt: now, syncPhoto: syncPhoto, syncedPhotoURL: sentPhoto)
    }

    /// What updating the synced profile picture (`PUT /people/photo`) comes to.
    public enum PhotoUpdate: Sendable, Equatable {
        /// The box accepted the new picture (or cleared it).
        case updated
        /// The box is an older strut without `PUT /people/photo` (404, or
        /// the 403 it answers a person's token on a route it doesn't take).
        case unsupported
        /// The member removed the link (403 `not_linked:`): the box is let go.
        case unlinked
    }

    private struct PhotoBody: Encodable {
        let photoUrl: String?
        enum CodingKeys: String, CodingKey { case photoUrl }
        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(photoUrl, forKey: .photoUrl)
        }
    }

    /// Updates or clears the synced profile picture on `link`'s box
    /// (`PUT /people/photo`). Sends `{"photoUrl":"https://…"}` or
    /// `{"photoUrl":null}`. A 401 throws `TokenRefused`.
    public func setPhoto(_ link: BoxLink, photoUrl: String?) async throws -> PhotoUpdate {
        let normalized = BoxLink.validPhotoURL(photoUrl)
        let body = try JSONEncoder.strut.encode(PhotoBody(photoUrl: normalized))
        let (status, data) = try await asPerson("PUT", "people/photo", link, body)
        switch status {
        case 200: return .updated
        // Only strut's `not_linked:` lets the box go: any other 403 is a strut
        // from before the route, where a person's token may not PUT there.
        case 403: return Self.saysNotLinked(data) ? .unlinked : .unsupported
        case 404: return .unsupported
        case 429: throw busy
        default:
            let said = Self.said(data)
            throw PeelError("\(title) could not update your profile picture: \(said ?? "HTTP \(status)").")
        }
    }

    /// What a renewal comes to.
    public enum Renewal: Sendable, Equatable {
        case renewed(BoxLink)
        /// The member removed the link (`403 not_linked`): the box is let go.
        case unlinked
    }

    /// A new token for `link`: a fresh challenge from the box
    /// (`GET /people/challenge`), for its own host, signed with `sign` (the
    /// account's key) and posted (`POST /people/token`). Its end is the box's
    /// to check: it lives a minute, and this device's clock may be off by more.
    public func renew(
        _ link: BoxLink, now: Date = Date(), sign: @Sendable (BoxChallenge) async throws -> VisitorSignature
    ) async throws -> Renewal {
        let (status, data) = try await request("GET", "people/challenge", nil, naming: title)
        guard status == 200 else { throw failure(status, data, linking: false) }
        guard case .object(let fields)? = JSON.decode(JSONValue.self, from: String(decoding: data, as: UTF8.self)),
              let text = fields["challenge"]?.string, let challenge = BoxChallenge(text) else {
            throw PeelError(String(localized: "\(title)'s answer for renewing Peel's link could not be read.", table: "Shared"))
        }
        guard challenge.host == host else {
            throw PeelError(String(localized: "\(host) gave a challenge for \(TextLine.clean(challenge.host, max: 80)), so Peel didn't sign it.", table: "Shared"))
        }
        let signed = try await sign(challenge)
        let (renewedStatus, renewed) = try await request("POST", "people/token",
                                                         ["challenge": challenge.text, "key": signed.key, "sig": signed.sig], naming: title)
        if renewedStatus == 403 { return .unlinked }
        guard renewedStatus == 200 else { throw failure(renewedStatus, renewed, linking: false) }
        let answer = try Self.answer(renewed, now: now, host: title)
        var link = link
        link.actor = answer.actor
        link.name = answer.name
        link.token = answer.token
        link.exp = answer.exp
        link.renewedAt = now
        return .renewed(link)
    }

    /// Whether the box takes `link`'s token: a read any member may make
    /// (`GET /apps`). False for a 401, which is the token no longer held
    /// (expired, or the link removed); throws for anything else.
    public func accepts(_ link: BoxLink) async throws -> Bool {
        let (status, data) = try await appList(link)
        if status == 401 { return false }
        guard status == 200 else { throw failure(status, data, linking: false) }
        return true
    }

    /// The apps the box lists to `link`'s member (`GET /apps`, the read
    /// `accepts` makes), for Apps (docs/box-apps.md): every one strut shows a
    /// member, pinned as a tab or not, but a library. A 401 is
    /// `TokenRefused`; any other refusal an `AppsReadFailure` with its status.
    public func apps(_ link: BoxLink) async throws -> [WorkspaceApp] {
        let (status, data) = try await appList(link)
        if status == 401 { throw TokenRefused() }
        guard status == 200 else { throw AppsReadFailure(status: status) }
        return try WorkspaceApp.listing(data, box: box)
    }

    /// The package `name` as the server keeps it now, a `.zip`: what its
    /// catalog holds as the latest (`main`). Nil when it keeps none. A 401
    /// is `TokenRefused`.
    public func package(_ name: String, _ link: BoxLink) async throws -> Data? {
        func read(_ path: String, _ query: [URLQueryItem] = [], limit: Int) async throws -> Data? {
            var url = box.appending(path: path)
            if !query.isEmpty { url.append(queryItems: query) }
            let (status, data) = try await Web.requestStrut("GET", url, bearer: link.token, limit: limit, what: title, timeout: 60)
            if status == 401 { throw TokenRefused() }
            if status == 404 { return nil }
            guard status == 200 else {
                throw PeelError(String(localized: "\(title) could not send the app: \(Self.said(data) ?? "HTTP \(status)").", table: "Shared"))
            }
            return data
        }
        guard let catalog = try await read("packages/catalog", limit: 16 << 20),
              case .object(let card)? = JSON.decode(JSONValue.self, from: String(decoding: catalog, as: UTF8.self)),
              case .object(let channels)? = card["channels"], case .object(let latest)? = channels["main"],
              let digest = latest[name]?.string else { return nil }
        // strut holds a package's zip to 64 MB.
        return try await read("packages/\(name)/archive", [URLQueryItem(name: "digest", value: digest), URLQueryItem(name: "format", value: "zip")],
                              limit: 64 << 20)
    }

    private func appList(_ link: BoxLink) async throws -> (Int, Data) {
        try await Web.requestStrut("GET", box.appending(path: "apps"), bearer: link.token,
                                   limit: 4 * 1024 * 1024, what: title, timeout: 20)
    }

    private func request(_ method: String, _ path: String, _ body: [String: String]?, naming what: String) async throws -> (Int, Data) {
        try await Web.requestStrut(method, box.appending(path: path), json: try body.map { try JSONEncoder.strut.encode($0) },
                                   limit: Self.limit, what: what, timeout: 30)
    }

    /// `{ actor, name?, token, exp }`, checked: a person token, an actor to
    /// show, and an end still ahead.
    static func answer(_ data: Data, now: Date, host: String) throws -> Answer {
        guard case .object(let a)? = JSON.decode(JSONValue.self, from: String(decoding: data, as: UTF8.self)),
              let actor = a["actor"]?.string, (1...200).contains(actor.count),
              let token = a["token"]?.string, token.hasPrefix("strut-person."), token.utf8.count <= 4_096,
              !token.contains(where: { $0.isWhitespace || $0.isNewline }),
              let ms = WalletProtocol.integer(a["exp"]) else {
            throw PeelError(String(localized: "\(host)'s answer could not be read.", table: "Shared"))
        }
        let exp = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        guard exp > now else { throw PeelError(String(localized: "\(host) answered a token that had already run out.", table: "Shared")) }
        return Answer(actor: actor, name: a["name"]?.string?.nilIfEmpty, token: token, exp: exp)
    }

    /// strut's own words for a refusal (its `error`), cleaned to a line.
    /// Whether strut's 400 is about the picture (`photoUrl must be …`).
    static func refusesPhoto(_ data: Data) -> Bool {
        rawError(data)?.hasPrefix("photoUrl") == true
    }

    /// Whether strut's 403 says the account is no longer linked (`not_linked: …`).
    static func saysNotLinked(_ data: Data) -> Bool {
        rawError(data)?.hasPrefix("not_linked:") == true
    }

    private static func rawError(_ data: Data) -> String? {
        (try? JSONDecoder.strut.decode([String: String].self, from: data))?["error"]
    }

    static func said(_ data: Data) -> String? {
        (try? JSONDecoder.strut.decode([String: String].self, from: data))?["error"].map { TextLine.clean($0, max: 200) }
    }

    /// strut's 429.
    var busy: PeelError { busy(title) }

    func busy(_ who: String) -> PeelError {
        PeelError(String(localized: "\(who) is busy. Try again in a minute.", table: "Shared"))
    }

    /// strut's refusal, in words the person can act on (strut's words
    /// beside them only where they say more).
    func failure(_ status: Int, _ data: Data, linking: Bool) -> PeelError {
        let said = Self.said(data)
        let who = linking ? host : title
        switch status {
        case 401 where linking:
            return PeelError(String(localized: "\(who) didn't take the link: it ran out or was already used. Choose Link Peel in Connect there again.", table: "Shared"))
        case 401:
            return PeelError(String(localized: "\(who) didn't take Peel's signature.", table: "Shared"))
        case 409:
            return PeelError(String(localized: "Your Sphinx account is already linked to someone else on \(who). They remove it in Connect there first.", table: "Shared"))
        case 413:
            return PeelError(String(localized: "\(who) refused the link as too large.", table: "Shared"))
        case 429:
            return busy(who)
        default:
            return PeelError("\(who) could not \(linking ? "link Peel" : "renew Peel's link"): \(said ?? "HTTP \(status)").")
        }
    }
}

// MARK: - A server as a peer of Peel's own strut

/// A linked server on Peel's own strut (docs/box-agent-peer.md): the
/// agent's `＠<short name>` hands a turn to its Jamie with
/// `strut/run-workflow`, as the member, in the member's own thread there.
extension BoxLink {
    /// Its id on Peel's strut, and what `＠` names it by: its short name.
    public var peerID: String { title }

    /// Its record on Peel's strut (`PUT /peers/:id`). The description tells
    /// the model who the person is there, which a hand-off's thread is under
    /// (`ownsSession`).
    public var strutRecord: StrutPeer {
        StrutPeer(id: peerID, baseUrl: url.absoluteString, token: token, label: title,
                  description: "Jamie on the Stadeum server \(host). The user is \(actor) there: its session is \(actor)/<conversation>.")
    }

    /// Whether `session` is the member's own thread on the server: their
    /// actor, or a thread under it, an id strut takes (`Handle.isID`). A
    /// person token's run opens only those as they are; any other id goes
    /// under strut's `peer/`, which is keyed by the id, not the person.
    public func ownsSession(_ session: String) -> Bool {
        (session == actor || session.hasPrefix(actor + "/")) && AgentArtifact.Handle.isID(session)
    }

    /// The servers of `links` that go on Peel's strut, in the order linked:
    /// each one Peel sends a token to (`reachable`), whose short name is a
    /// peer id that no server linked before it has (it waits off strut until
    /// the other goes), and whose member's actor can begin a thread there.
    public static func peers(of links: [BoxLink], allowsLoopback: Bool) -> [BoxLink] {
        var taken = Set<String>()
        return links.filter { link in
            reachable(link.url, allowsLoopback: allowsLoopback) && AgentArtifact.Handle.isPeerID(link.peerID)
                && AgentArtifact.Handle.isID(link.actor) && !link.actor.contains("/") && taken.insert(link.peerID).inserted
        }
    }
}
