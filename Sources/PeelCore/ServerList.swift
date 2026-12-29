import Foundation

/// The person's private servers on this Mac (docs/server-tunnel.md), and
/// which of them each app reaches. No secret in it: each server's own items
/// are kept under its id (`Profile.server(_:)` and the rest beside it).
public struct ServerList: Codable, Equatable, Sendable {
    public struct Server: Codable, Equatable, Sendable, Identifiable {
        /// Empty for the first, whose items are where a Peel that knew one server kept them.
        public let id: String
        /// What the person calls it here, when another had its own name first.
        public var name: String?
        /// The apps added for it, by package; one of them may reach another server now.
        public fileprivate(set) var apps: [String] = []
    }

    public private(set) var servers: [Server]
    /// The one server each app reaches, by package. An app keeps the id of a
    /// server that was removed, so that no other gets it without the person.
    private var reaches: [String: String] = [:]
    /// The Peel before this knew one server, and every app had it: those there are its own (`adopt`).
    private var adopts = false

    private enum CodingKeys: CodingKey { case servers, reaches }

    /// A Peel that knew one server kept no list.
    static let one = ServerList(servers: [Server(id: "")], adopts: true)

    private init(servers: [Server], adopts: Bool) { (self.servers, self.adopts) = (servers, adopts) }
    public init() { servers = [] }

    public static func read(_ item: any SecretItem) throws -> ServerList {
        try item.read().map { try JSONDecoder().decode(ServerList.self, from: $0) } ?? one
    }

    /// None left is as before the first.
    public func write(to item: any SecretItem) throws {
        if servers.isEmpty { try item.delete() } else { try item.write(JSONEncoder().encode(self)) }
    }

    public subscript(id: String) -> Server? { servers.first { $0.id == id } }

    /// A place for one more. An id is never used again while there are others.
    public mutating func add() -> String {
        let id = servers.isEmpty ? "" : MediaCrypto.randomBytes(8).hex
        servers.append(Server(id: id))
        return id
    }

    public mutating func rename(_ id: String, _ name: String?) {
        guard let index = servers.firstIndex(where: { $0.id == id }) else { return }
        servers[index].name = name
    }

    public mutating func remove(_ id: String) {
        servers.removeAll { $0.id == id }
        // The next one may be anyone's, under the first one's id.
        if servers.isEmpty { (reaches, adopts) = ([:], false) }
    }

    // MARK: Apps

    /// The apps that reach `id`'s server.
    public func apps(of id: String) -> [String] { reaches.filter { $0.value == id }.keys.sorted() }

    /// The server `package` reaches, if it is still here.
    public func server(of package: String) -> Server? { reaches[package].flatMap { self[$0] } }

    /// The apps that were there with the one server of an earlier Peel are its
    /// own. Once: any other app gets a server from the person alone.
    public mutating func adopt(_ packages: [String]) {
        guard adopts, let only = servers.first else { return }
        packages.forEach { use($0, on: only.id) }
        adopts = false
    }

    /// `package` reaches none, until the person says which.
    public mutating func leave(_ package: String) { reaches[package] = nil }

    /// `package` is `id`'s app, and no other's from now on.
    public mutating func use(_ package: String, on id: String) {
        note(package, for: id)
        if self[id] != nil { reaches[package] = id }
    }

    /// `package` is for `id` too, while it reaches another.
    public mutating func note(_ package: String, for id: String) {
        guard let index = servers.firstIndex(where: { $0.id == id }), !servers[index].apps.contains(package) else { return }
        servers[index].apps.append(package)
    }
}
