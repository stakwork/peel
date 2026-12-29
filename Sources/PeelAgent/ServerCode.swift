import CryptoKit
import Foundation
import PeelCore

/// The code a person's own server printed for this Mac: how to reach it
/// through a tunnel only the two of them are in, and what strut needs once
/// there (docs/server-tunnel.md). A secret: it holds a token.
public struct ServerCode: Equatable, Sendable {
    /// The server's name.
    public let server: String
    let address: String
    let peer: String
    let endpoint: String
    /// The one place behind the tunnel, `10.77.0.1:8080`.
    let door: String
    let token: String
    private let key: String
    /// What this Mac may approve there, `{ "trust", "permission" }`
    /// (docs/strut-run.md); nil to look only.
    public let approval: String?
    /// The app the server has for this Mac, by its `AppPackage.digest`; nil
    /// when the person gets it as a file. Whoever made the code vouches for it.
    public let app: String?

    private struct Tunnel: Codable {
        let address, peer, endpoint: String
    }

    private struct Wire: Codable {
        let url, token, server, key: String
        var tunnel: Tunnel?
        var approval: String?
        var app: String?
    }

    static let prefix = "srun1_"
    /// The secret strut's apps for a server read it from.
    public static let secret = "RUNNER_CONNECTION"

    /// Nil for anything but a whole code with a tunnel in it.
    public init?(_ text: String) {
        // A terminal may have broken the line where it was copied.
        let text = text.filter { !$0.isWhitespace }
        guard text.hasPrefix(Self.prefix), text.count <= 32768 else { return nil }
        var base64 = String(text.dropFirst(Self.prefix.count)).replacing("-", with: "+").replacing("_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let data = Data(base64Encoded: base64), let wire = try? JSONDecoder().decode(Wire.self, from: data),
              // A name twice in it would be read one way here and another there.
              StrictJSON.isRead(data),
              let tunnel = wire.tunnel,
              let door = wire.url.wholeMatch(of: /http:\/\/([0-9.]+):([0-9]{1,5})/),
              Self.isHost(String(door.1)), Self.isPort(door.2),
              Self.isHost(tunnel.address), tunnel.address != door.1,
              let peer = Data(base64Encoded: tunnel.peer), peer.count == 32, peer.base64EncodedString() == tunnel.peer,
              let endpoint = tunnel.endpoint.wholeMatch(of: /[A-Za-z0-9.\-]{1,253}:([0-9]{1,5})/), Self.isPort(endpoint.1),
              wire.server.wholeMatch(of: /[a-z0-9\-]{1,40}/) != nil,
              wire.token.wholeMatch(of: /[!-~]{1,512}/) != nil,
              wire.key.wholeMatch(of: /[0-9a-f]{64}/) != nil,
              wire.app?.wholeMatch(of: /[0-9a-f]{64}/) != nil || wire.app == nil else { return nil }
        server = wire.server
        address = tunnel.address
        self.peer = tunnel.peer
        self.endpoint = tunnel.endpoint
        self.door = "\(door.1):\(door.2)"
        token = wire.token
        key = wire.key
        approval = wire.approval
        app = wire.app.map { "sha256:\($0)" }
    }

    /// One machine's IPv4 address: not this Mac's own, everybody's or nobody's.
    /// Written the one usual way, as the tunnel, which is stricter, reads it.
    private static func isHost(_ text: String) -> Bool {
        var address = in_addr()
        guard inet_pton(AF_INET, text, &address) == 1, String(cString: inet_ntoa(address)) == text else { return false }
        let first = UInt32(bigEndian: address.s_addr) >> 24
        return first > 0 && first < 224 && first != 127
    }

    private static func isPort(_ text: Substring) -> Bool { UInt16(text).map { $0 > 0 && String($0) == text } ?? false }

    /// Where it says the server is, `example.com:51820`.
    public var place: String { endpoint }
    /// The server's own key: only what it signed is its word.
    public var signKey: String { key }

    /// The server's objects, as `setup` approves them, through the tunnel at `port`.
    func store(for setup: ServerSetup, port: Int) -> RunStore { setup.store(through: door(port: port)) }

    /// The code for another Mac the owner let in: the same server, at an
    /// address of its own. Of no use without that Mac's key.
    func text(for person: ServerPerson) throws -> String {
        try Self.text(Wire(url: "http://\(door)", token: token, server: server, key: key,
                           tunnel: Tunnel(address: person.address, peer: peer, endpoint: endpoint)))
    }

    /// The server through the tunnel's port on this Mac, for its approvals.
    public func door(port: Int) -> RunStore.Door? { RunStore.Door(port: port, token: token, server: server, signKey: key) }

    /// The code strut gets: the same server, at the tunnel's port on this Mac.
    func forStrut(port: Int) throws -> String {
        try Self.text(Wire(url: "http://127.0.0.1:\(port)", token: token, server: server, key: key))
    }

    private static func text(_ wire: Wire) throws -> String {
        prefix + (try JSONEncoder().encode(wire)).base64EncodedString()
            .replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "")
    }
}

/// What Peel keeps of one of the person's servers (`Profile.server(_:)`): this
/// Mac's own WireGuard key, made here, whose public half the person gives the
/// server, and the code that came back. The key is the same for every server,
/// so one that has it once needs no other.
public struct KeptServer: Codable, Equatable, Sendable {
    let privateKey: Data
    public private(set) var code: String?

    /// The one kept, or a new key kept from now on.
    public static func read(in item: any SecretItem) throws -> KeptServer {
        if let data = try item.read(), let kept = try? JSONDecoder().decode(KeptServer.self, from: data) { return kept }
        let new = KeptServer(privateKey: Curve25519.KeyAgreement.PrivateKey().rawRepresentation, code: nil)
        try new.keep(in: item)
        return new
    }

    /// One already there, nil when there is none, without making a key.
    /// Throws for one that can't be read now.
    public static func existing(in item: any SecretItem) throws -> KeptServer? {
        try item.read().map { try JSONDecoder().decode(KeptServer.self, from: $0) }
    }

    /// What there is to connect to.
    public enum Found {
        case nothing
        case server(KeptServer, ServerCode)
        /// Something is kept, but no code: only a new one helps.
        case noCode
        /// It can't be read now, as while the Mac is locked. It may well be there: look again.
        case unread
    }

    public static func find(in item: any SecretItem) -> Found {
        do {
            guard let kept = try existing(in: item), let text = kept.code else { return .nothing }
            return ServerCode(text).map { .server(kept, $0) } ?? .noCode
        } catch is DecodingError {
            return .noCode
        } catch {
            return .unread
        }
    }

    /// This Mac's key, from `first` or whichever of `others` has it, with no code; made
    /// in `first` when none does. Throws while one can't be read: it may have it.
    public static func macKey(in first: any SecretItem, _ others: [any SecretItem] = []) throws -> KeptServer {
        for item in [first] + others {
            // One that holds something else has no key: only a new code helps there.
            do { if let kept = try existing(in: item) { return KeptServer(privateKey: kept.privateKey, code: nil) } } catch is DecodingError {}
        }
        return try read(in: first)
    }

    public func with(code: String) -> KeptServer {
        var kept = self
        kept.code = code
        return kept
    }

    public func keep(in item: any SecretItem) throws {
        try item.write(JSONEncoder().encode(self))
    }

    /// What the person gives their server.
    public func publicKey() throws -> String {
        try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey).publicKey.rawRepresentation.base64EncodedString()
    }
}
