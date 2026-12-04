import Foundation

// Talk to Jamie (strut's plans/private-voice.md, steps 1 and 2; docs/talk.md): a
// live voice call with an org's agent. Peel asks the org's own strut, its
// home, with the person's token (`POST /voice/calls`), and joins the LiveKit
// room the home names. A Stadeum box Peel is linked to is a home too
// (docs/box-talk.md), asked as the box's member (`BoxClient.talk`). Not a
// call link: no call server, no chat message, no `CallLink`, and none of
// `CallServer`'s rule that media sits on the call server's own host, since
// the home named it in answer to the person's own authenticated request.
// The media stays in the apps (`TalkSession`).
//
// Every call is end-to-end encrypted (step 2): Peel makes a fresh key for it,
// sends it to the home with the call, and joins the room with it, as the
// home's agent does. The LiveKit server forwards what it cannot read.

/// Where Talk calls: an org's strut and the person's token for it, or a
/// Stadeum box Peel is linked to, whose token `Boxes` keeps. Never described
/// with its token.
public struct TalkHome: Sendable, Equatable, Identifiable, CustomStringConvertible, CustomReflectable {
    /// The org's peer id (`StadeumPeer.id`), `development` for the dev setting,
    /// or a box's `box:<BoxLink.url>`.
    public let id: String
    /// What the person reads.
    public let name: String
    /// The home's strut: https anywhere, http only on this machine (`Web.isStrut`).
    /// A box's is its `BoxLink.url`.
    public let url: URL
    /// How it is asked for a call.
    let access: Access

    /// How a home is asked for a call: with the person's token for an org's
    /// strut (strut's `peer:person` scope), or as a linked box's member,
    /// whose token `Boxes` keeps and reads at each start (`Boxes.talk`), so
    /// a renewed one is used.
    enum Access: Sendable, Equatable {
        case token(String)
        case box
    }

    /// The dev setting's id, never a peer id strut gives (those are slugs).
    public static let development = "@development"

    init(id: String, name: String, url: URL, access: Access) {
        self.id = id
        self.name = name
        self.url = url
        self.access = access
    }

    /// A paired org's home: its strut and the person's token from Stadeum.
    /// Nil when its address is not one Peel may send the token to.
    public init?(peer: StadeumPeer) {
        guard let url = try? peer.strut, !peer.token.isEmpty else { return nil }
        self.init(id: peer.id, name: peer.name, url: url, access: .token(peer.token))
    }

    /// A linked box's home (docs/box-talk.md), as `name` (`JamieChoices`'
    /// name for it): its address and its id (`BoxLink.peer`), never its
    /// token. Never in `Stadeum.live`: a box is not a Hive org.
    public init(box: BoxLink, name: String) {
        self.init(id: box.peer, name: name, url: box.url, access: .box)
    }

    /// Whether it is a linked box's: started as the box's member (`Boxes.talk`).
    public var isBox: Bool { access == .box }

    /// What a row shows under its name: a box's host, the dev home's
    /// address, else the workspace's `@<id>`.
    public var handle: String {
        if isBox { return BoxLink.host(of: url) }
        return id == Self.development ? url.absoluteString : "@" + id
    }

    /// The dev setting: a local home for a development profile, as
    /// `-hiveURL` is (`-talkHome http://127.0.0.1:3000 -talkHomeToken <token>`,
    /// the token from strut's `POST /peers/tokens`). Nil for the app's own
    /// profile, without both, or for an address that is not https or this
    /// machine's http.
    public static func development(for profile: Profile, defaults: UserDefaults = .standard) -> TalkHome? {
        guard profile.kind == .development else { return nil }
        return development(url: defaults.string(forKey: "talkHome"), token: defaults.string(forKey: "talkHomeToken"))
    }

    static func development(url text: String?, token: String?) -> TalkHome? {
        guard let text, let url = URL(string: text), Web.isStrut(url),
              let token = token?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty
        else { return nil }
        return TalkHome(id: development, name: url.host ?? String(localized: "This Mac", table: "Shared"), url: url, access: .token(token))
    }

    public var description: String { "TalkHome(\(id), \(url.absoluteString), token not shown)" }
    public var customMirror: Mirror { Mirror(self, children: ["id": id, "name": name, "url": url]) }

    /// The most `POST /voice/calls` may answer: a few short strings and a JWT.
    static let replyLimit = 64 * 1024

    /// Starts a call with the home's agent in `voice`: `POST /voice/calls`
    /// with the person's token and a fresh key for the call, answered with
    /// the room to join. A refusal throws `TalkRefusal` in the home's own
    /// words (400 for a voice it does not know). A box's home has no token
    /// here: it starts through `Boxes.talk`.
    public func startCall(voice: TalkVoice? = nil) async throws -> TalkTicket {
        guard case .token(let token) = access else {
            throw PeelError(String(localized: "Peel is no longer linked to \(name).", table: "Shared"))
        }
        return try await Self.call(voice: voice, home: name) { body in
            try await Web.requestStrut("POST", url.appending(path: "voice/calls"), json: body, bearer: token,
                                       limit: Self.replyLimit, what: "\(name)'s answer", timeout: 30)
        }
    }

    /// A call asked of a home named `home` through `post`, which sends
    /// `POST /voice/calls`'s body and answers its status and reply: a fresh
    /// key, the body, and the answer checked. An org's home and a box's
    /// (`BoxClient.talk`) both ask through here, so neither drifts.
    static func call(voice: TalkVoice?, home: String, post: (Data) async throws -> (Int, Data)) async throws -> TalkTicket {
        let key = newKey()
        let (status, data) = try await post(try callBody(key: key, voice: voice))
        guard status == 200 else { throw TalkRefusal(status: status, reply: data, home: home) }
        return try TalkTicket(reply: data, home: home, key: key)
    }

    /// A call's key (`CallLink.newKey`), made for one call and never kept.
    static func newKey() -> String {
        CallLink.newKey()
    }

    /// `POST /voice/calls`'s body:
    /// `{ "key": "<base64>", "voice": "am_michael", "artifacts": true }`. `artifacts`
    /// says this Peel shows a turn's artifact cards (`TalkArtifacts`).
    static func callBody(key: String, voice: TalkVoice?) throws -> Data {
        struct Body: Encodable { let key: String; let voice: String?; let artifacts: Bool }
        return try JSONEncoder().encode(Body(key: key, voice: voice?.rawValue, artifacts: true))
    }
}

/// Jamie's voice on a Talk call (docs/talk.md): one of the voice service's,
/// female `af_heart` (the default) or male `am_michael`. The member picks it
/// on the call screen; it is kept on this device (`UserDefaults`, `talkVoice`),
/// asked for in `POST /voice/calls`, and switched mid-call by the member's
/// participant attribute `voice`, from the agent's next sentence.
public enum TalkVoice: String, Sendable, CaseIterable {
    case female = "af_heart"
    case male = "am_michael"

    /// Where the choice is kept, per device.
    public static let defaultsKey = "talkVoice"
    /// The member's participant attribute that switches it mid-call.
    public static let attribute = "voice"

    /// The voice kept on this device: female when none is, or one this Peel
    /// does not know.
    public static func stored(in defaults: UserDefaults = .standard) -> TalkVoice {
        defaults.string(forKey: defaultsKey).flatMap(TalkVoice.init(rawValue:)) ?? .female
    }

    public func store(in defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.defaultsKey)
    }

    /// The other voice: what the toggle switches to.
    public var flipped: TalkVoice { self == .female ? .male : .female }

    /// The toggle's face: ♀ or ♂, with the text variation selector (U+FE0E)
    /// so it never shows as an emoji.
    public var glyph: String { self == .female ? "\u{2640}\u{FE0E}" : "\u{2642}\u{FE0E}" }

    /// What VoiceOver says of the toggle.
    public var accessibilityLabel: String {
        self == .female ? String(localized: "Jamie's voice: female", table: "Shared") : String(localized: "Jamie's voice: male", table: "Shared")
    }
}

/// What a home answers to `POST /voice/calls`: the LiveKit room to join and
/// the person's token for it, with the call's key. In memory for one join,
/// never stored, logged or described with its token or key.
public struct TalkTicket: Sendable, Equatable, CustomStringConvertible, CustomReflectable {
    /// The LiveKit server: `wss://`, or `ws://` on this machine.
    public let url: URL
    public let room: String
    /// The LiveKit access token (a JWT) for `room`.
    public let token: String
    /// The person's identity in the room, random per call.
    public let identity: String
    /// The agent's identity in the room, random per call.
    public let agent: String
    /// The voice in effect, as the home answered; nil when it named none, or
    /// one this Peel does not know.
    public let voice: TalkVoice?
    /// The call's end-to-end encryption key, as sent to the home: the room's
    /// shared key.
    public let key: String

    public var description: String { "TalkTicket(\(url.absoluteString), room \(room), token and key not shown)" }
    public var customMirror: Mirror { Mirror(self, children: ["url": url, "room": room, "identity": identity, "agent": agent, "voice": voice as Any]) }

    /// The reply read and checked: a LiveKit server Peel may connect to,
    /// a token for the room named, two identities, and the home's word that
    /// its agent joined with `key`.
    init(reply data: Data, home: String, key: String) throws {
        struct Reply: Decodable {
            let url: String
            let room: String
            let token: String
            let identity: String
            let agent: String
            let encrypted: Bool?
            let voice: String?
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else {
            throw PeelError(String(localized: "\(home)'s answer could not be read.", table: "Shared"))
        }
        guard let url = Self.mediaURL(reply.url) else {
            throw PeelError(String(localized: "\(home) named a call server Peel can't use: only wss://, or ws:// on this device.", table: "Shared"))
        }
        // A home whose agent did not take the key (a voice service from
        // before step 2) answers without `encrypted: true`. Never a call in
        // the clear: refused.
        guard reply.encrypted == true else {
            throw PeelError(String(localized: "\(home) can't make an encrypted call yet: its voice service needs an update.", table: "Shared"))
        }
        guard [reply.room, reply.identity, reply.agent].allSatisfy(CallServer.isIdentity) else {
            throw PeelError(String(localized: "\(home)'s answer could not be read.", table: "Shared"))
        }
        guard (try? CallServer.claims(of: reply.token))?.video?.room == reply.room else {
            throw PeelError(String(localized: "\(home)'s call token is not for the room it named.", table: "Shared"))
        }
        self.url = url
        room = reply.room
        token = reply.token
        identity = reply.identity
        agent = reply.agent
        voice = reply.voice.flatMap(TalkVoice.init(rawValue:))
        self.key = key
    }

    /// The LiveKit server, as LiveKit takes it: `wss://`, or `ws://` only on
    /// this machine (LiveKit reads `https://` and `http://` as those). No
    /// user, query or fragment. Nil for anything else.
    static func mediaURL(_ text: String) -> URL? {
        guard text.utf8.count <= 2048, var parts = URLComponents(string: text),
              let given = parts.scheme?.lowercased(), let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil
        else { return nil }
        let scheme = ["https": "wss", "http": "ws"][given] ?? given
        // An IPv6 host comes bracketed ("[::1]").
        let loopback = ServerAddress.isLoopback(host: host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")))
        guard scheme == "wss" || (scheme == "ws" && loopback) else { return nil }
        parts.scheme = scheme
        return parts.url
    }
}

/// A home's refusal of a call (`POST /voice/calls`), in its own words.
public enum TalkRefusal: Error, Equatable, CustomStringConvertible, LocalizedError {
    /// 402 (step 3 on): the person's balance is below the call's minimum, in sats.
    case balanceTooLow(balance: Int, minimum: Int)
    /// Any other status, with the home's `error` cleaned, if it gave one.
    case refused(status: Int, words: String?, home: String)

    init(status: Int, reply data: Data, home: String) {
        struct Reply: Decodable {
            let error: String?
            let balance: Int?
            let minimum: Int?
        }
        let reply = try? JSONDecoder().decode(Reply.self, from: data)
        if status == 402, let balance = reply?.balance, let minimum = reply?.minimum {
            self = .balanceTooLow(balance: balance, minimum: minimum)
            return
        }
        let words = reply?.error.map { TextLine.clean($0, max: 300) }
        self = .refused(status: status, words: words?.isEmpty == false ? words : nil, home: home)
    }

    public var description: String {
        switch self {
        case .balanceTooLow(let balance, let minimum):
            let sats = { (sats: Int) in Sats.format(msat: min(UInt64(clamping: sats), UInt64.max / 1000) * 1000) }
            return String(localized: "Not enough sats to talk: you have \(sats(balance)), and a call needs \(sats(minimum)).", table: "Shared")
        case .refused(let status, let words, let home):
            let lead = switch status {
            case 400: String(localized: "\(home) could not start the call", table: "Shared")
            case 401: String(localized: "\(home) did not accept your sign-in", table: "Shared")
            case 403: String(localized: "\(home) takes calls only from a person's sign-in", table: "Shared")
            case 503: String(localized: "Jamie can't take calls on \(home) right now", table: "Shared")
            default: String(localized: "\(home) could not start the call (HTTP \(status))", table: "Shared")
            }
            return words.map { "\(lead): \($0)" } ?? "\(lead)."
        }
    }

    public var errorDescription: String? { description }
}

/// What Jamie made or found in a turn of a Talk call, as the voice agent
/// sends it to the member alone: one text stream on `topic` (in the room's
/// end-to-end encryption, as the transcript is) whose text is
/// `{ "id", "timestamp" (epoch ms), "artifacts": [strut's ArtifactRef…] }`.
/// Each entry is resolved against the call's home, never anything the
/// payload names: the org's strut (`AgentArtifact(strutEntry:workspace:)`),
/// or the box Peel called (`AgentArtifact(strutEntry:box:)`), whose own
/// files and apps alone it opens. Anyone with the LiveKit server's key can
/// join a room and send one.
public enum TalkArtifacts {
    public static let topic = "sphinx.artifacts"

    /// A stream's payload: its id and its entries, capped.
    public struct Batch: Equatable, Sendable {
        public let id: String
        public let artifacts: [AgentArtifact]
    }

    private struct Payload: Decodable {
        var id: String?
        var artifacts: [JSONValue]?
    }

    /// The payload in `text`, at most `AgentArtifact.most` of its entries,
    /// each resolved against `home`: a workspace's by its id, a box's on its
    /// address. Nil for malformed JSON or a payload with no id.
    public static func batch(_ text: String, on home: TalkHome) -> Batch? {
        guard let payload = try? JSONDecoder().decode(Payload.self, from: Data(text.utf8)),
              let id = payload.id, !id.isEmpty, let entries = payload.artifacts else { return nil }
        let artifacts = entries.prefix(AgentArtifact.most).compactMap {
            home.isBox ? AgentArtifact(strutEntry: $0, box: home.url) : AgentArtifact(strutEntry: $0, workspace: home.id)
        }
        return Batch(id: id, artifacts: artifacts)
    }
}
extension TalkHome: Hashable {
    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}
