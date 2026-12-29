import Foundation

/// A Stadeum sign-in request as Peel takes it:
/// `peel://stadeum/signin?url=<stadeumOrigin>&challenge=<strut-visitor.…>`
/// (from Stadeum's QR code or "Open in Peel" button on `/signin`).
///
/// Unlike `BoxLinkOffer`, approving this signs the user into Stadeum once
/// without saving the server as a linked box. One that names a person
/// (`links`) links Peel to them instead, and its answer may name a box to
/// link next (`StadeumSignInClient.verify`).
public struct StadeumSignInOffer: Sendable, Equatable, Identifiable {
    /// The Stadeum server's base URL (`Seller.base`): where Peel posts `/api/signin/peel/verify`.
    public let server: URL
    public let challenge: VisitorChallenge

    public var id: String { challenge.nonce }

    /// The Stadeum server's lowercase host name, no port.
    public var host: String { Seller.host(of: server) ?? "" }

    /// Whether it links Peel to someone there, rather than signing in.
    public var links: Bool { challenge.links }

    /// Who it links Peel to.
    public var person: String? { challenge.person }

    /// `peel://stadeum/signin?url=…&challenge=…` and nothing else.
    public init?(peelLink link: URL) {
        guard let values = PeelLink.values(link, host: "stadeum", path: "/signin", names: ["url", "challenge"]),
              let url = values["url"], let challenge = values["challenge"] else { return nil }
        self.init(server: url, challenge: challenge)
    }

    /// A Stadeum server address (`https://`, or `http://` to loopback) and its `strut-visitor.` challenge.
    public init?(server: String, challenge: String) {
        guard let base = Seller.base(server), let challenge = VisitorChallenge(challenge) else { return nil }
        self.server = base
        self.challenge = challenge
    }

    /// Why Peel will not sign this challenge at `now`, in words; nil when it may ask the user.
    public func problem(at now: Date = Date(), allowsLoopback: Bool) -> String? {
        let host = host
        guard challenge.visitorKey == .root else {
            return String(localized: "This sign-in link requests an unsupported key type for \(host).", table: "Shared")
        }
        guard !links || person != nil else {
            return String(localized: "This link doesn't show who it links Peel to, so Peel won't sign it.", table: "Shared")
        }
        guard challenge.host.lowercased() == host else {
            return String(localized: "This sign-in link is for \(TextLine.clean(challenge.host, max: 80)), not \(host), so Peel won't sign it.", table: "Shared")
        }
        guard challenge.expiresAtMs > Int64(now.timeIntervalSince1970 * 1000) else {
            return String(localized: "This sign-in link has expired. Request a new one on \(host).", table: "Shared")
        }
        guard BoxLink.reachable(server, allowsLoopback: allowsLoopback) else {
            return String(localized: "Peel only signs in to a Stadeum server at an https address, not \(host).", table: "Shared")
        }
        return nil
    }
}

/// JSON body posted to `<server>/api/signin/peel/verify`.
public struct StadeumSignInPayload: Codable, Sendable, Equatable {
    public let challenge: String
    public let key: String
    public let sig: String
    public let name: String?
    public let address: String?
    /// This Peel does the link an answer names next.
    public let follows: Bool

    public init(challenge: VisitorChallenge, signed: VisitorSignature, name: String?) {
        self.challenge = challenge.text
        self.key = signed.key
        self.sig = signed.sig
        self.name = name.map { TextLine.clean($0, max: 80).trimmingCharacters(in: .whitespaces) }?.nilIfEmpty
        self.address = signed.address?.nilIfEmpty
        self.follows = true
    }
}

/// Posts a signed Stadeum sign-in challenge to `<server>/api/signin/peel/verify`.
public struct StadeumSignInClient: Sendable {
    static let limit = 64 * 1024

    public let server: URL

    public init(server: URL) {
        self.server = server
    }

    var host: String { Seller.host(of: server) ?? "Stadeum" }

    /// Verifies the signed challenge with Stadeum (`POST /api/signin/peel/verify`).
    /// Succeeds when Stadeum returns HTTP 200 with `{ "ok": true }`; otherwise throws
    /// a `PeelError` carrying Stadeum's returned `message` when present.
    /// The box to link next, when the answer names one: `next`, a box's
    /// `peel://strut/link?…` as its QR code holds it.
    @discardableResult
    public func verify(_ challenge: VisitorChallenge, signed: VisitorSignature, name: String?) async throws -> BoxLinkOffer? {
        let payload = StadeumSignInPayload(challenge: challenge, signed: signed, name: name)
        let encoded = try JSONEncoder.strut.encode(payload)
        let url = server.appending(path: "api/signin/peel/verify")
        let (status, data) = try await Web.requestStrut("POST", url, json: encoded, limit: Self.limit, what: host, timeout: 30)
        if status == 200 {
            if case .object(let fields)? = JSON.decode(JSONValue.self, from: String(decoding: data, as: UTF8.self)),
               fields["ok"] == .bool(true) {
                guard let next = fields["next"], next != .null else { return nil }
                if let offer = next.string.flatMap(URL.init(string:)).flatMap(BoxLinkOffer.init(peelLink:)) { return offer }
            }
            throw PeelError(String(localized: "\(host) returned an unexpected response.", table: "Shared"))
        }
        throw failure(status, data)
    }

    static func serverMessage(_ data: Data) -> String? {
        guard case .object(let fields)? = JSON.decode(JSONValue.self, from: String(decoding: data, as: UTF8.self)) else {
            return nil
        }
        if let message = fields["message"]?.string?.nilIfEmpty {
            return TextLine.clean(message, max: 240)
        }
        if let error = fields["error"]?.string?.nilIfEmpty {
            return TextLine.clean(error, max: 200)
        }
        return nil
    }

    func failure(_ status: Int, _ data: Data) -> PeelError {
        if let message = Self.serverMessage(data) {
            return PeelError(message)
        }
        return PeelError(String(localized: "Could not sign in to \(host) (HTTP \(status)).", table: "Shared"))
    }
}
